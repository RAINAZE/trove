//! Trove v1.0.0 Stage 4: Deterministic Mutation Fuzzing Corpora & Property Invariants for `trove-core`.
//!
//! Covers:
//! 1. `meta_probe::c2pa` (JUMBF / CBOR / COSE_Sign1 / X.509 / Hard Binding honest trust invariants)
//! 2. `query` DSL + `trove-conditions` + MUS solver (0 panics, `query_count_only == query_v2`, AND monotonicity)
//! 3. `platform` / `record` / `zip_probe` path boundaries (traversal, sibling-prefix, symlinks, dangling symlinks, NFC/NFD)
//! 4. Private Vault & `PRIVACY_NO_MCP` filtering monotonicity across Query Engine & `VecIndex v2` IVF centroids
//! 5. `VecIndex v2` binary segment / WAL / IVF / `vault_excl` corruption fuzzing & WAL truncation self-healing

use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use trove_conditions::{
    compile_aspect_ratio, compile_conditions, describe_conditions, detect_static_contradictions,
    diagnose_and_relax, validate_conditions, EvalContext, JsonEvalItem,
};
use trove_core::meta_probe::{
    c2pa_meta_to_json_value, extract_c2pa_verification_material, finalize_c2pa_trust_with_verifier,
    parse_c2pa_jumbf, verify_c2pa_in_bytes, C2paCryptoOutcome, C2paCryptoVerifier,
    C2paVerificationMaterial,
};
use trove_core::platform::{canonicalize_best_effort, path_is_inside, same_path};
use trove_core::query::{
    parse_date_value, parse_random_seed, parse_sort, query_count_only, query_v2, query_v2_ranked,
    split_query, QueryParams,
};
use trove_core::record::{resolve_child, valid_id, PRIVACY_NO_MCP};
use trove_core::vec_dpp::{DppConfig, DppMode};
use trove_core::vec_index::{VecIndex, VecSearchOptions, VecSearchV2Options};
use trove_core::zip_probe::{normalize_safe_zip_path, ZipArchiveIndex};
use trove_core::Library;
use trove_store::{AssetRow, AssetUpsert, FolderCreate, Store};

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

struct TempDirGuard(PathBuf);

impl TempDirGuard {
    fn new(tag: &str) -> Self {
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "trove_s4_core_{tag}_{}_{}",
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

/// Deterministic zero-dependency SplitMix64 PRNG for reproducible fuzz mutation & property generation.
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

    fn next_f32_unit(&mut self) -> f32 {
        let bits = (self.next_u64() >> 40) as u32;
        (bits as f32 / ((1u32 << 24) as f32)) * 2.0 - 1.0
    }

    fn mutate_bytes(&mut self, seed: &[u8], max_len: usize) -> Vec<u8> {
        let mut buf = seed.to_vec();
        let ops = 1 + self.next_usize(6);
        const INTERESTING_U32: [u32; 8] = [
            0,
            1,
            7,
            8,
            16,
            0x7FFF_FFFF,
            0x8000_0000,
            0xFFFF_FFFF,
        ];
        for _ in 0..ops {
            match self.next_usize(7) {
                0 if !buf.is_empty() => {
                    // Single bit flip
                    let idx = self.next_usize(buf.len());
                    let bit = 1u8 << self.next_usize(8);
                    buf[idx] ^= bit;
                }
                1 if !buf.is_empty() => {
                    // Byte overwrite
                    let idx = self.next_usize(buf.len());
                    buf[idx] = (self.next_u64() & 0xFF) as u8;
                }
                2 if buf.len() > 1 => {
                    // Truncate at random boundary
                    let new_len = self.next_usize(buf.len());
                    buf.truncate(new_len);
                }
                3 if buf.len() < max_len => {
                    // Insert interesting 32-bit boundary integer (BE or LE)
                    let v = INTERESTING_U32[self.next_usize(INTERESTING_U32.len())];
                    let bytes = if self.next_usize(2) == 0 {
                        v.to_be_bytes()
                    } else {
                        v.to_le_bytes()
                    };
                    let pos = self.next_usize(buf.len() + 1);
                    if pos + 4 <= buf.len() {
                        buf[pos..pos + 4].copy_from_slice(&bytes);
                    } else {
                        buf.extend_from_slice(&bytes);
                    }
                }
                4 if !buf.is_empty() && buf.len() < max_len => {
                    // Duplicate a slice (tests repetition / nesting limits)
                    let start = self.next_usize(buf.len());
                    let span = (1 + self.next_usize(16)).min(buf.len() - start);
                    let chunk = buf[start..start + span].to_vec();
                    let reps = 1 + self.next_usize(4);
                    for _ in 0..reps {
                        if buf.len() + chunk.len() > max_len {
                            break;
                        }
                        buf.extend_from_slice(&chunk);
                    }
                }
                5 if buf.len() >= 2 => {
                    // Delete random slice
                    let start = self.next_usize(buf.len());
                    let end = (start + 1 + self.next_usize(16)).min(buf.len());
                    buf.drain(start..end);
                }
                _ => {
                    // Append random bytes
                    let n = 1 + self.next_usize(24);
                    for _ in 0..n {
                        if buf.len() >= max_len {
                            break;
                        }
                        buf.push((self.next_u64() & 0xFF) as u8);
                    }
                }
            }
        }
        buf
    }
}

fn load_disk_corpus(sub: &str) -> Vec<Vec<u8>> {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../fuzz/corpus")
        .join(sub);
    let mut out = Vec::new();
    if let Ok(rd) = fs::read_dir(&dir) {
        let mut paths: Vec<PathBuf> = rd.flatten().map(|e| e.path()).collect();
        paths.sort();
        for p in paths {
            if p.is_file() {
                if let Ok(bytes) = fs::read(&p) {
                    out.push(bytes);
                }
            }
        }
    }
    out
}

fn build_jbox(btype: &[u8; 4], payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(8 + payload.len());
    out.extend_from_slice(&((8 + payload.len()) as u32).to_be_bytes());
    out.extend_from_slice(btype);
    out.extend_from_slice(payload);
    out
}

fn make_asset_row(
    id: &str,
    rel_path: &str,
    name: &str,
    ext: &str,
    star: i64,
    ai_privacy: i64,
    btime_ms: i64,
) -> AssetRow {
    AssetRow {
        id: id.to_string(),
        root_id: "managed".to_string(),
        rel_path: rel_path.to_string(),
        fs_dev: None,
        fs_ino: None,
        content_prefix_sha1: None,
        content_sha256: None,
        name: name.to_string(),
        ext: ext.to_string(),
        mime: Some("image/png".to_string()),
        width: Some(1920.0),
        height: Some(1080.0),
        size_bytes: 2048,
        duration_sec: None,
        btime_ms,
        mtime_ms: btime_ms,
        file_mtime_ns: 0,
        star,
        triage: 0,
        is_deleted: false,
        deleted_at_ms: None,
        is_missing: false,
        url: format!("https://example.com/{id}"),
        annotation: format!("note for {name}"),
        dominant_rgb: Some(0x38BDF8),
        palettes_json: Some(r#"[{"color":[56,189,248],"ratio":70}]"#.to_string()),
        thumb_rel_path: None,
        thumb_max_dim: 0,
        ai_privacy,
        extra_json: None,
    }
}

fn make_folder(id: &str, parent_id: Option<&str>, name: &str) -> FolderCreate {
    FolderCreate {
        id: id.to_string(),
        parent_id: parent_id.map(str::to_string),
        name: name.to_string(),
        description: String::new(),
        icon: String::new(),
        icon_color: String::new(),
        source: "virtual".to_string(),
        fs_rel_dir: None,
        sort_order: 0,
        order_by: "GLOBAL".to_string(),
        sort_increase: true,
        ai_indexing_allowed: true,
        mcp_visible: true,
        cloud_ai_allowed: false,
        blueprint_json: None,
        extra_json: None,
    }
}

fn build_rich_managed_library(root: &Path) -> Library {
    let lib_dir = root.join("rich_fuzz.trovelib");
    let mut store = Store::create_managed(&lib_dir, "FuzzLib").expect("create managed store");

    let folders = vec![
        make_folder("F_PUB", None, "Public"),
        make_folder("F_PUB_SUB", Some("F_PUB"), "PublicChild"),
        make_folder("F_VAULT", None, "SecretVault"),
        make_folder("F_VAULT_SUB", Some("F_VAULT"), "SecretVaultNested"),
        make_folder("F_EXTRA", None, "Extra"),
    ];
    store
        .create_folders_batch(&folders, "seed folders")
        .expect("create folders");
    store
        .workflow_mutate_json("vault_folders.set", r#"{"folderIds":["F_VAULT"]}"#)
        .expect("set vault root");

    let mut upserts = Vec::new();
    let specs: &[(&str, &str, &str, i64, i64, &[&str], &[&str])] = &[
        ("PUB000000001", "Hero Banner", "png", 5, 0, &["F_PUB"], &["ui", "hero", "design"]),
        ("PUB000000002", "Editorial Shot", "jpg", 4, 0, &["F_PUB_SUB"], &["photo", "editorial"]),
        ("PUB000000003", "Loop Clip", "mp4", 3, 0, &["F_EXTRA"], &["video", "motion"]),
        ("PUB000000004", "Type Specimen", "otf", 2, 0, &[], &["font"]),
        ("PUB000000005", "Unfiled Draft", "webp", 1, 0, &[], &[]),
        ("SEC000000001", "Vault Root Secret", "png", 5, 0, &["F_VAULT"], &["ui", "hero", "secret"]),
        ("SEC000000002", "Vault Child Secret", "jpg", 5, 0, &["F_VAULT_SUB"], &["photo", "secret"]),
        ("SEC000000003", "NoMcp Private Asset", "png", 5, PRIVACY_NO_MCP as i64, &["F_PUB"], &["ui", "nomcp"]),
        ("SEC000000004", "Dual Vault And Public", "png", 4, 0, &["F_PUB", "F_VAULT_SUB"], &["ui", "dual"]),
    ];

    for (idx, &(id, name, ext, star, priv_bits, fids, tags)) in specs.iter().enumerate() {
        let rel = format!("0{}/{}.{}", idx % 4, id, ext);
        let abs = lib_dir.join("media").join(&rel);
        fs::create_dir_all(abs.parent().unwrap()).unwrap();
        fs::write(&abs, format!("payload-{id}").as_bytes()).unwrap();
        upserts.push(AssetUpsert {
            asset: make_asset_row(
                id,
                &rel,
                name,
                ext,
                star,
                priv_bits,
                1_700_000_000_000 + (idx as i64) * 86_400_000,
            ),
            folder_ids: fids.iter().map(|s| (*s).to_string()).collect(),
            tags: tags.iter().map(|s| (*s).to_string()).collect(),
            shadow_tags: Vec::new(),
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: Vec::new(),
        });
    }
    store
        .upsert_assets_batch(&upserts, "seed assets")
        .expect("upsert assets");
    drop(store);

    Library::open_managed_v1(&lib_dir).expect("open managed library")
}

struct MockVerifier(C2paCryptoOutcome);
impl C2paCryptoVerifier for MockVerifier {
    fn verify_cose_and_chain(&self, _material: &C2paVerificationMaterial) -> C2paCryptoOutcome {
        self.0
    }
}

#[test]
fn c2pa_deterministic_fuzz_corpus_and_honest_trust_invariants() {
    let mut seeds = load_disk_corpus("fuzz_c2pa");
    assert!(
        !seeds.is_empty(),
        "expected seeded C2PA corpus under trove-rs/fuzz/corpus/fuzz_c2pa"
    );

    // Programmatic edge-case seeds: XLBox u64::MAX, nested JUMBF, CBOR negative/indefinite, BMFF boxes
    let uuid_c2cl: [u8; 16] = [
        0x63, 0x32, 0x63, 0x6c, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b,
        0x71,
    ];
    let mut jumd = uuid_c2cl.to_vec();
    jumd.push(0x03);
    jumd.extend_from_slice(b"c2pa.claim\0");
    seeds.push(build_jbox(b"jumb", &build_jbox(b"jumd", &jumd)));
    seeds.push(vec![]);
    seeds.push(vec![0xFF; 64]);
    let mut xl_overflow = Vec::new();
    xl_overflow.extend_from_slice(&1u32.to_be_bytes());
    xl_overflow.extend_from_slice(b"jumb");
    xl_overflow.extend_from_slice(&u64::MAX.to_be_bytes());
    xl_overflow.extend_from_slice(b"c2pa.claim");
    seeds.push(xl_overflow);

    let mut rng = DetRng::new(0xC2FA_2026_0001);
    let reject_v = MockVerifier(C2paCryptoOutcome::InvalidSignature);
    let untrusted_v = MockVerifier(C2paCryptoOutcome::ValidUntrustedRoot);
    let trusted_v = MockVerifier(C2paCryptoOutcome::VerifiedTrustedRoot);

    let mut total_cases = 0usize;
    for seed in &seeds {
        // Test raw seed + 60 deterministic mutations per seed
        for iter in 0..61 {
            let payload = if iter == 0 {
                seed.clone()
            } else {
                rng.mutate_bytes(seed, 16 * 1024)
            };
            total_cases += 1;

            if let Some(meta) = parse_c2pa_jumbf(&payload) {
                // Invariant 1: Standalone parse NEVER claims verified_chain or "verified"
                assert!(
                    !meta.verified_chain,
                    "parse_c2pa_jumbf must never set verified_chain=true (case {total_cases})"
                );
                assert_ne!(
                    meta.trust_status, "verified",
                    "parse_c2pa_jumbf must never set trust_status=verified (case {total_cases})"
                );
                let _ = c2pa_meta_to_json_value(&meta);
            }

            let mat_opt = extract_c2pa_verification_material(&payload);

            // Exercise streaming Hard Binding verification on split slices
            let split = if payload.is_empty() {
                0
            } else {
                rng.next_usize(payload.len())
            };
            let (file_part, jumbf_part) = payload.split_at(split);
            if let Some(meta) = verify_c2pa_in_bytes(file_part, jumbf_part) {
                assert!(!meta.verified_chain);
                if let Some(ref mat) = mat_opt {
                    let mut m_rej = meta.clone();
                    finalize_c2pa_trust_with_verifier(&mut m_rej, mat, &reject_v);
                    assert!(!m_rej.verified_chain);
                    if m_rej.has_c2pa {
                        assert_eq!(m_rej.trust_status, "tampered");
                    }

                    let mut m_untrusted = meta.clone();
                    finalize_c2pa_trust_with_verifier(&mut m_untrusted, mat, &untrusted_v);
                    assert!(!m_untrusted.verified_chain);

                    if meta.hard_binding_status.as_deref() == Some("mismatch")
                        || meta.trust_status == "tampered"
                    {
                        let mut m_trust = meta.clone();
                        finalize_c2pa_trust_with_verifier(&mut m_trust, mat, &trusted_v);
                        assert_eq!(
                            m_trust.trust_status, "tampered",
                            "Hard Binding mismatch must NEVER upgrade to verified"
                        );
                        assert!(!m_trust.verified_chain);
                    }
                }
            }
        }
    }
    assert!(total_cases >= 500, "expected >= 500 C2PA fuzz cases, ran {total_cases}");
}

#[test]
fn query_dsl_deterministic_fuzz_zero_panic_and_count_consistency() {
    let tmp = TempDirGuard::new("query_dsl");
    let lib = build_rich_managed_library(tmp.path());

    let mut dsl_seeds: Vec<String> = load_disk_corpus("fuzz_query_conditions")
        .into_iter()
        .map(|b| String::from_utf8_lossy(&b).into_owned())
        .collect();
    dsl_seeds.extend(
        [
            "",
            "   ",
            "tag:ui AND -ext:mp4",
            "(tag:ui OR tag:photo) AND star>=3",
            "-(-(tag:hero))",
            "(((())))",
            "\"unterminated quote (tag:ui",
            "btime:9999-12-31 taken:1970-01-01 mtime:0000-00-00",
            "taken:9999y btime:last_9999d mtime:最近9999年 btime:昨天",
            "size:0..999999gb w>NaN h<inf px:100-500 duration:10ms..99h",
            "color:#ff00aa ratio:16:9 res:4k bpm:120..140 lufs:-14 key:8A",
            "c2pa:verified has:ai is:hdr trait:animated domain:image",
            "a\0b tag:\u{202E}evil name:caf\u{00E9} cafe\u{0301}",
            "OR AND NOT - () : >= <= != > < =",
        ]
        .into_iter()
        .map(str::to_string),
    );

    let tokens = [
        "tag:ui",
        "-tag:secret",
        "ext:png",
        "ext:jpg",
        "star>=4",
        "star<2",
        "w>100",
        "size>=1kb",
        "btime:2023",
        "taken:7d",
        "ratio:16:9",
        "color:#38bdf8",
        "OR",
        "AND",
        "(",
        ")",
        "-(",
        "\"hero banner\"",
        "\"unclosed",
        "设计",
        "café",
        "NaN",
        "-999999999999",
    ];
    let sorts = [
        "btime_desc",
        "btime_asc",
        "name_asc",
        "size_desc",
        "star_desc",
        "random_seed_42",
        "bm25",
        "relevance",
        "__count_only__",
        "unknown_sort_!@#",
    ];

    let mut rng = DetRng::new(0xD510_2026_0002);
    let mut executed = 0usize;

    // 1. Seed + byte-mutated DSL strings (500+ cases)
    for seed in &dsl_seeds {
        let seed_bytes = seed.as_bytes();
        for iter in 0..30 {
            let q_str = if iter == 0 {
                seed.clone()
            } else {
                let mutated = rng.mutate_bytes(seed_bytes, 512);
                String::from_utf8_lossy(&mutated).into_owned()
            };
            let _ = split_query(&q_str);
            let _ = parse_date_value(&q_str);
            let _ = parse_sort(&q_str);
            let _ = parse_random_seed(&q_str);
            let _ = compile_aspect_ratio(&q_str);

            let sort = sorts[rng.next_usize(sorts.len())];
            let mcp = (iter % 2) == 0;
            let params = QueryParams {
                q: Some(&q_str),
                sort,
                mcp_context: mcp,
                ..Default::default()
            };
            let count_only = query_count_only(&lib, &params);
            let (rows, total, _) = query_v2(&lib, &params, None, 0);
            assert_eq!(
                count_only, total,
                "query_count_only ({count_only}) != query_v2 total ({total}) for q={q_str:?} sort={sort} mcp={mcp}"
            );
            if sort != "__count_only__" {
                assert_eq!(rows.len(), total);
            }
            let _ = query_v2_ranked(&lib, &params, None, None, 0);
            executed += 1;
        }
    }

    // 2. Grammar-composed adversarial queries (300 cases)
    for _ in 0..300 {
        let n_tok = 1 + rng.next_usize(12);
        let mut q = String::new();
        for i in 0..n_tok {
            if i > 0 {
                q.push(' ');
            }
            q.push_str(tokens[rng.next_usize(tokens.len())]);
        }
        let params = QueryParams {
            q: Some(&q),
            sort: sorts[rng.next_usize(sorts.len())],
            mcp_context: rng.next_usize(2) == 0,
            ..Default::default()
        };
        let c = query_count_only(&lib, &params);
        let (_, total, _) = query_v2(&lib, &params, None, 0);
        assert_eq!(c, total, "grammar query count mismatch for {q:?}");
        executed += 1;
    }
    assert!(executed >= 800, "expected >= 800 DSL queries, ran {executed}");
}

#[test]
fn conditions_and_mus_deterministic_fuzz_and_conjunction_monotonicity() {
    let mut rng = DetRng::new(0xC0AD_2026_0003);
    let folders: HashMap<String, String> = [
        ("F_PUB".to_string(), "Public".to_string()),
        ("F_VAULT".to_string(), "SecretVault".to_string()),
    ]
    .into_iter()
    .collect();
    let ctx = EvalContext::simple(&folders);

    let raw_items: Vec<Value> = (0..12)
        .map(|i| {
            json!({
                "id": format!("CONDITEM{i:04}"),
                "name": format!("asset_{i}"),
                "ext": if i % 3 == 0 { "png" } else if i % 3 == 1 { "jpg" } else { "mp4" },
                "size": (i + 1) * 1024 * 50,
                "width": 640 + i * 320,
                "height": 480 + i * 180,
                "star": i % 6,
                "tags": if i % 2 == 0 { vec!["ui", "hero"] } else { vec!["photo"] },
                "folders": if i % 2 == 0 { vec!["F_PUB"] } else { vec!["F_VAULT"] },
                "btime": 1_700_000_000_000i64 + (i as i64) * 86_400_000,
                "mtime": 1_700_000_000_000i64 + (i as i64) * 86_400_000,
            })
        })
        .collect();
    let items: Vec<JsonEvalItem<'_>> = raw_items.iter().map(JsonEvalItem::wrap).collect();

    let props = [
        "name", "ext", "star", "width", "height", "size", "tags", "folders", "btime", "ratio",
        "color", "url", "annotation", "unknown_prop_xyz",
    ];
    let methods = [
        "equal", "notEqual", "contain", "notContain", "gt", "gte", "lt", "lte", "between",
        "empty", "notEmpty", "union", "intersection", "bogus_method",
    ];

    let mut fuzz_trees = 0usize;
    for _ in 0..500 {
        let n_rules = rng.next_usize(6);
        let mut rules = Vec::with_capacity(n_rules);
        for _ in 0..n_rules {
            let p = props[rng.next_usize(props.len())];
            let m = methods[rng.next_usize(methods.len())];
            let v: Value = match rng.next_usize(7) {
                0 => json!(["png", "jpg"][rng.next_usize(2)]),
                1 => json!((rng.next_u64() % 10) as i64 - 2),
                2 => json!([100, 4000]),
                3 => json!(["ui", "hero"]),
                4 => json!(null),
                5 => json!(true),
                _ => json!({"nested": [1, "x"]}),
            };
            rules.push(json!({"property": p, "method": m, "value": v}));
        }
        let match_op = ["AND", "OR", "INVALID"][rng.next_usize(3)];
        let cond = json!([{"match": match_op, "rules": rules}]);

        let _ = validate_conditions(&cond);
        let _ = describe_conditions(&cond);
        let _ = detect_static_contradictions(&cond);
        let compiled = compile_conditions(&cond, &ctx);
        let base_count = items.iter().filter(|it| compiled.matches(*it)).count();
        if base_count == 0 {
            let _ = diagnose_and_relax(
                &cond,
                0,
                |cand| {
                    let c = compile_conditions(cand, &ctx);
                    items.iter().filter(|it| c.matches(*it)).count()
                },
                None::<fn(&str, &Value) -> Vec<f64>>,
                3,
            );
        }

        // Property invariant: adding another rule to an AND group can ONLY shrink or preserve the match set!
        if match_op == "AND" {
            let mut stricter_rules = rules.clone();
            stricter_rules.push(json!({"property": "star", "method": "gte", "value": 3}));
            let stricter = json!([{"match": "AND", "rules": stricter_rules}]);
            let c_strict = compile_conditions(&stricter, &ctx);
            for it in &items {
                if c_strict.matches(it) {
                    assert!(
                        compiled.matches(it),
                        "AND monotonicity violated: stricter condition matched item rejected by weaker condition"
                    );
                }
            }
        }
        fuzz_trees += 1;
    }
    assert_eq!(fuzz_trees, 500);
}

#[test]
fn path_boundary_property_never_escapes_across_traversal_symlinks_and_nfc_nfd() {
    let tmp = TempDirGuard::new("path_boundary");
    let root = tmp.path().join("lib_root");
    let sibling = tmp.path().join("lib_root_evil");
    let outside = tmp.path().join("outside_secret");
    fs::create_dir_all(root.join("media/01")).unwrap();
    fs::create_dir_all(&sibling).unwrap();
    fs::create_dir_all(&outside).unwrap();
    fs::write(outside.join("secret.txt"), b"TOP_SECRET").unwrap();
    fs::write(sibling.join("trap.txt"), b"SIBLING_TRAP").unwrap();

    // NFC vs NFD inside root
    let nfc_file = root.join("media/01/caf\u{00E9}_海报.png");
    let nfd_file = root.join("media/01/cafe\u{0301}_海报.png");
    fs::write(&nfc_file, b"PNG_NFC").unwrap();
    assert!(path_is_inside(&nfc_file, &root));
    assert!(path_is_inside(&nfd_file, &root));
    assert!(same_path(&nfc_file, &nfd_file));

    // Sibling prefix trap (`/tmp/.../lib_root_evil` MUST NEVER be inside `/tmp/.../lib_root`)
    assert!(!path_is_inside(&sibling, &root));
    assert!(!path_is_inside(&sibling.join("trap.txt"), &root));
    assert!(!path_is_inside(&outside.join("secret.txt"), &root));

    // Symlink escape & dangling symlink escape & symlink loop
    #[cfg(unix)]
    {
        use std::os::unix::fs::symlink;
        let sym_out = root.join("media/01/escape_link");
        symlink(&outside, &sym_out).unwrap();
        assert!(
            !path_is_inside(&sym_out, &root),
            "symlink to outside dir must fail path_is_inside"
        );
        assert!(
            !path_is_inside(&sym_out.join("secret.txt"), &root),
            "file through symlink escaping root must fail path_is_inside"
        );

        let dangling_target = outside.join("nonexistent_future_write.png");
        let sym_dangling = root.join("media/01/dangling_escape.png");
        symlink(&dangling_target, &sym_dangling).unwrap();
        assert!(
            !path_is_inside(&sym_dangling, &root),
            "dangling symlink targeting outside path must fail path_is_inside"
        );

        // Chained relative symlink escape
        let sym_rel = root.join("media/01/rel_escape");
        symlink("../../../outside_secret", &sym_rel).unwrap();
        assert!(!path_is_inside(&sym_rel.join("secret.txt"), &root));

        // Symlink loop must terminate cleanly (bounded MAX_SYMLINK_HOPS, zero hang/panic)
        let loop_a = root.join("media/01/loop_a");
        let loop_b = root.join("media/01/loop_b");
        symlink(&loop_b, &loop_a).unwrap();
        symlink(&loop_a, &loop_b).unwrap();
        let _ = canonicalize_best_effort(&loop_a);
        let _ = path_is_inside(&loop_a, &root);
    }

    // 400+ deterministic traversal / malformed segment fuzz inputs
    let mut rng = DetRng::new(0x9A74_2026_0004);
    let segments = [
        "..",
        ".",
        "media",
        "01",
        "lib_root_evil",
        "outside_secret",
        "caf\u{00E9}",
        "cafe\u{0301}",
        "Shot 16:9.png",
        "a\\..\\..\\evil",
        "C:evil.txt",
        "/etc/passwd",
        "foo\0bar",
        "",
    ];

    for _ in 0..400 {
        let depth = 1 + rng.next_usize(7);
        let mut rel = String::new();
        for i in 0..depth {
            if i > 0 {
                rel.push('/');
            }
            rel.push_str(segments[rng.next_usize(segments.len())]);
        }
        // 1. `path_is_inside` consistency with canonical prefix
        let joined = root.join(&rel);
        if !rel.contains('\0') {
            let inside = path_is_inside(&joined, &root);
            let canon_root = canonicalize_best_effort(&root);
            let canon_child = canonicalize_best_effort(&joined);
            if inside {
                assert!(
                    canon_child == canon_root || canon_child.starts_with(&canon_root),
                    "path_is_inside returned true for escaping path: rel={rel:?} child={canon_child:?} root={canon_root:?}"
                );
            }
        }
        // 2. `resolve_child` rejects traversal / separators / NUL
        if let Some(child) = resolve_child(&root, &rel, None) {
            assert!(
                path_is_inside(&child, &root),
                "resolve_child escaped root for {rel:?}"
            );
        }
        // 3. `valid_id` rejects slashes, `..`, NUL
        if rel.contains('/') || rel.contains('\\') || rel.contains("..") || rel.contains('\0') {
            assert!(!valid_id(&rel), "valid_id accepted unsafe id {rel:?}");
        }
        // 4. `normalize_safe_zip_path` never returns absolute, `..`, drive prefix, or NUL
        if let Ok((norm, _)) = normalize_safe_zip_path(&rel) {
            assert!(!norm.starts_with('/'));
            assert!(!norm.contains('\0'));
            assert!(!norm.split('/').any(|s| s == ".."));
        }
    }
    // Zip probe sanity on raw garbage
    assert!(ZipArchiveIndex::from_bytes(b"not a zip").is_err());
}

#[test]
fn vault_filtering_monotonicity_property_across_queries_and_vec_index() {
    let tmp = TempDirGuard::new("vault_mono");
    let mut lib = build_rich_managed_library(tmp.path());

    let secret_ids: HashSet<&str> = [
        "SEC000000001",
        "SEC000000002",
        "SEC000000003",
        "SEC000000004",
    ]
    .into_iter()
    .collect();
    let all_ids: Vec<String> = lib.records.iter().map(|r| r.id.clone()).collect();

    let folders: [Option<&str>; 6] = [
        None,
        Some("F_PUB"),
        Some("F_PUB_SUB"),
        Some("F_VAULT"),
        Some("F_VAULT_SUB"),
        Some("F_EXTRA"),
    ];
    let tags: [Option<&str>; 5] = [None, Some("ui"), Some("hero"), Some("secret"), Some("photo")];
    let exts: [Option<&str>; 4] = [None, Some("png"), Some("jpg"), Some("mp4")];
    let queries: [Option<&str>; 6] = [
        None,
        Some("Secret"),
        Some("tag:ui"),
        Some("star>=4"),
        Some("Vault OR Hero"),
        Some("ext:png -star<3"),
    ];

    let mut rng = DetRng::new(0x7A01_2026_0005);
    for _ in 0..220 {
        let folder = folders[rng.next_usize(folders.len())];
        let tag = tags[rng.next_usize(tags.len())];
        let ext = exts[rng.next_usize(exts.len())];
        let q = queries[rng.next_usize(queries.len())];
        let pass_explicit_ids = rng.next_usize(4) == 0;
        let ids_slice = if pass_explicit_ids {
            Some(all_ids.as_slice())
        } else {
            None
        };

        let p_full = QueryParams {
            folder,
            tag,
            ext,
            q,
            ids: ids_slice,
            mcp_context: false,
            ..Default::default()
        };
        let p_mcp = QueryParams {
            mcp_context: true,
            ..p_full.clone()
        };

        let (rows_full, tot_full, _) = query_v2(&lib, &p_full, None, 0);
        let (rows_mcp, tot_mcp, _) = query_v2(&lib, &p_mcp, None, 0);
        assert_eq!(rows_full.len(), tot_full);
        assert_eq!(rows_mcp.len(), tot_mcp);

        let set_full: HashSet<&str> = rows_full.iter().map(|r| r.id.as_str()).collect();
        let set_mcp: HashSet<&str> = rows_mcp.iter().map(|r| r.id.as_str()).collect();

        // Monotonicity 1: mcp_context=true is strictly a subset of mcp_context=false
        assert!(
            set_mcp.is_subset(&set_full),
            "Vault/MCP filter broke subset monotonicity: mcp={set_mcp:?} full={set_full:?}"
        );
        // Monotonicity 2: ZERO vault / vault-descendant / PRIVACY_NO_MCP items ever leak!
        for leaked in set_mcp.intersection(&secret_ids) {
            panic!(
                "Vault/NO_MCP item {leaked} leaked under mcp_context=true (folder={folder:?}, tag={tag:?}, q={q:?}, ids={pass_explicit_ids})"
            );
        }
    }

    // Monotonicity 3: Adding another folder (`F_PUB`) to `vault_folder_ids` strictly shrinks mcp results
    let (before_rows, _, _) = query_v2(
        &lib,
        &QueryParams {
            mcp_context: true,
            ..Default::default()
        },
        None,
        0,
    );
    let before_set: HashSet<String> = before_rows.iter().map(|r| r.id.clone()).collect();
    assert!(before_set.contains("PUB000000001"));
    assert!(before_set.contains("PUB000000002"));

    lib.vault_folder_ids.insert("F_PUB".to_string());
    lib.rebuild_folder_caches();
    let (after_rows, _, _) = query_v2(
        &lib,
        &QueryParams {
            mcp_context: true,
            ..Default::default()
        },
        None,
        0,
    );
    let after_set: HashSet<String> = after_rows.iter().map(|r| r.id.clone()).collect();
    assert!(after_set.is_subset(&before_set));
    assert!(!after_set.contains("PUB000000001"), "new vault root item must be masked");
    assert!(!after_set.contains("PUB000000002"), "new vault descendant item must be masked");

    // Monotonicity 4: `VecIndex v2` IVF centroid zero-leakage & strict `exclude_uids`
    let dim = 16usize;
    let dir_pub_only = tmp.path().join("vec_pub_only");
    let dir_with_vault = tmp.path().join("vec_with_vault");
    let mut idx_pub = VecIndex::open(&dir_pub_only, dim).unwrap();
    let mut idx_mix = VecIndex::open(&dir_with_vault, dim).unwrap();
    idx_pub.set_ivf_min_build(16);
    idx_mix.set_ivf_min_build(16);

    let mut pub_uids = Vec::new();
    let mut pub_vecs = Vec::new();
    for i in 1u64..=64 {
        pub_uids.push(i);
        for _ in 0..dim {
            pub_vecs.push(rng.next_f32_unit());
        }
    }
    let mut vault_uids = Vec::new();
    let mut vault_vecs = Vec::new();
    for i in 10_001u64..=10_032 {
        vault_uids.push(i);
        // Strongly biased vectors that would visibly pull centroids if leaked
        for d in 0..dim {
            vault_vecs.push(if d == 0 { 100.0 } else { 0.0 });
        }
    }

    idx_pub.upsert_batch(&pub_uids, &pub_vecs).unwrap();
    idx_pub.compact().unwrap();

    idx_mix.upsert_batch(&pub_uids, &pub_vecs).unwrap();
    idx_mix
        .upsert_batch_with_options(&vault_uids, &vault_vecs, true)
        .unwrap();
    idx_mix.compact().unwrap();

    // Centroids MUST be bit-identical despite 32 extreme vault vectors!
    assert_eq!(idx_pub.ivf_k(), idx_mix.ivf_k());
    assert!(idx_pub.ivf_k() > 0, "IVF should have built");
    assert_eq!(
        idx_pub.ivf_centroids(),
        idx_mix.ivf_centroids(),
        "Private Vault vectors contaminated global IVF centroids!"
    );

    // Search with `exclude_uids = vault_uids` MUST NEVER return any vault UID even when querying exact vault vector!
    let vault_set: HashSet<u64> = vault_uids.iter().copied().collect();
    let vault_query: Vec<f32> = (0..dim).map(|d| if d == 0 { 1.0 } else { 0.0 }).collect();
    let lexical: Vec<(u64, f32)> = vault_uids.iter().map(|&u| (u, 999.0f32)).collect();
    let opts = VecSearchV2Options {
        base: VecSearchOptions {
            top_k: 32,
            coarse_k: 64,
            ..Default::default()
        },
        exclude_uids: Some(&vault_set),
        lexical_scores: Some(&lexical),
        dpp: Some(DppConfig {
            mode: DppMode::SearchDiversify,
            k: 16,
            ..Default::default()
        }),
        ..Default::default()
    };
    let hits = idx_mix.search_v2(&vault_query, &opts).expect("search_v2");
    assert!(!hits.is_empty());
    for h in &hits {
        assert!(
            !vault_set.contains(&h.item_uid),
            "VecIndex search_v2 leaked excluded Private Vault uid {}",
            h.item_uid
        );
    }
}

#[test]
fn vec_index_deterministic_fuzz_corruption_and_wal_self_healing() {
    let tmp = TempDirGuard::new("vec_fuzz");
    let dim = 16usize;

    // 1. Seed a clean index and capture real valid files for mutation
    let seed_dir = tmp.path().join("seed_idx");
    {
        let mut idx = VecIndex::open(&seed_dir, dim).unwrap();
        idx.set_ivf_min_build(8);
        let mut rng = DetRng::new(0x5EED_1234);
        let uids: Vec<u64> = (1..=24).collect();
        let vecs: Vec<f32> = (0..(24 * dim)).map(|_| rng.next_f32_unit()).collect();
        idx.upsert_batch(&uids, &vecs).unwrap();
        idx.compact().unwrap();
        let wal_vecs: Vec<f32> = (0..(4 * dim)).map(|_| rng.next_f32_unit()).collect();
        idx.upsert_batch(&[101, 102, 103, 104], &wal_vecs).unwrap();
    }

    let seed_hdr = fs::read(seed_dir.join("header.bin")).unwrap();
    let seed_wal = fs::read(seed_dir.join("wal.bin")).unwrap();
    let seed_ivf = fs::read(seed_dir.join("ivf.bin")).unwrap_or_default();
    let disk_seeds = load_disk_corpus("fuzz_vec_index");
    assert!(!disk_seeds.is_empty());

    let mut rng = DetRng::new(0x7EC1_2026_0006);
    let fuzz_dir = tmp.path().join("fuzz_work");

    // 250 deterministic corruption/truncation/bitflip cases across all segment files
    for case_idx in 0..250 {
        let _ = fs::remove_dir_all(&fuzz_dir);
        fs::create_dir_all(&fuzz_dir).unwrap();
        for fname in ["header.bin", "uids.bin", "bits.bin", "scales.bin", "rabitq.bin", "int8.bin", "ivf.bin", "wal.bin"] {
            let src = seed_dir.join(fname);
            if src.is_file() {
                let _ = fs::copy(&src, fuzz_dir.join(fname));
            }
        }

        match case_idx % 5 {
            0 => {
                let mut_hdr = rng.mutate_bytes(&seed_hdr, 256);
                fs::write(fuzz_dir.join("header.bin"), mut_hdr).unwrap();
            }
            1 => {
                let mut_wal = rng.mutate_bytes(&seed_wal, 8192);
                fs::write(fuzz_dir.join("wal.bin"), mut_wal).unwrap();
            }
            2 => {
                let mut_ivf = rng.mutate_bytes(&seed_ivf, 8192);
                fs::write(fuzz_dir.join("ivf.bin"), mut_ivf).unwrap();
            }
            3 => {
                // Truncate backing arrays independently
                for fname in ["uids.bin", "bits.bin", "scales.bin", "int8.bin"] {
                    let p = fuzz_dir.join(fname);
                    if let Ok(mut b) = fs::read(&p) {
                        let cut = rng.next_usize(b.len().max(1));
                        b.truncate(cut);
                        let _ = fs::write(&p, b);
                    }
                }
            }
            _ => {
                let ds = &disk_seeds[case_idx % disk_seeds.len()];
                let m = rng.mutate_bytes(ds, 1024);
                fs::write(fuzz_dir.join("wal.bin"), &m).unwrap();
                fs::write(fuzz_dir.join("vault_excl.bin"), &m).unwrap();
            }
        }

        if let Ok(mut idx) = VecIndex::open(&fuzz_dir, dim) {
            let q: Vec<f32> = (0..dim).map(|_| rng.next_f32_unit()).collect();
            let _ = idx.search_v2(&q, &VecSearchV2Options::default());
            let _ = idx.get_vector_f32(1);
            let _ = idx.stats();
            let _ = idx.compact();
        }
    }

    // 2. Verify WAL self-healing durability: torn tail -> reopen -> append new vectors -> reopen again!
    let heal_dir = tmp.path().join("wal_heal");
    let mut rng2 = DetRng::new(0x4EA1_9999);
    {
        let mut idx = VecIndex::open(&heal_dir, dim).unwrap();
        let v1: Vec<f32> = (0..(5 * dim)).map(|_| rng2.next_f32_unit()).collect();
        idx.upsert_batch(&[1, 2, 3, 4, 5], &v1).unwrap();
    }
    let wal_path = heal_dir.join("wal.bin");
    let good_len = fs::metadata(&wal_path).unwrap().len();
    // Append torn half-written VWL2 record simulating mid-write SIGKILL
    {
        let mut raw = fs::read(&wal_path).unwrap();
        raw.extend_from_slice(b"VWL2\x99\x00\x00\x00\xDE\xAD\xBE\xEF");
        fs::write(&wal_path, raw).unwrap();
    }
    {
        let mut idx = VecIndex::open(&heal_dir, dim).unwrap();
        assert_eq!(idx.stats().alive_count, 5, "all 5 valid WAL vectors must survive torn tail");
        assert_eq!(
            fs::metadata(&wal_path).unwrap().len(),
            good_len,
            "replay_wal must self-heal (truncate) torn tail before new appends"
        );
        // Append 3 new vectors WITHOUT compacting
        let v2: Vec<f32> = (0..(3 * dim)).map(|_| rng2.next_f32_unit()).collect();
        idx.upsert_batch(&[6, 7, 8], &v2).unwrap();
    }
    {
        let idx = VecIndex::open(&heal_dir, dim).unwrap();
        assert_eq!(
            idx.stats().alive_count,
            8,
            "post-recovery appended vectors [6,7,8] must survive next restart!"
        );
        for uid in 1..=8u64 {
            assert!(
                idx.get_vector_f32(uid).is_some(),
                "vector uid={uid} missing after WAL self-heal + append + reopen"
            );
        }
    }
}
