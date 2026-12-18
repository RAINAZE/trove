# Trove v1.0.0 Fuzzing Harnesses & Deterministic Corpora

Covers all **6 hand-rolled binary/DSL parsers** across Rust and Swift:

| # | Parser | Language | libFuzzer Target / Probe | Seed Corpus |
| :-: | --- | --- | --- | --- |
| 1 | C2PA JUMBF / CBOR / COSE_Sign1 / X.509 (`meta_probe/c2pa.rs` & `C2PACryptoVerifier.swift`) | Rust + Swift | `fuzz_c2pa` + `v100_fuzz_corpus_and_invariants` + `TroveVerify --suite v100_s4` | `corpus/fuzz_c2pa/` |
| 2 | ZIP / ZIP64 / `.trovepack` / `.eaglepack` (`zip_probe.rs` & `zip_io.rs`) | Rust | `fuzz_zip` + `v100_zip_fuzz_corpus` | `corpus/fuzz_zip/` |
| 3 | Query DSL & Condition Evaluator / MUS (`query.rs` & `trove-conditions`) | Rust | `fuzz_query_conditions` + `v100_fuzz_corpus_and_invariants` | `corpus/fuzz_query_conditions/` |
| 4 | `VecIndex v2` Binary Segments / IVF / RaBitQ WAL (`vec_index.rs`) | Rust | `fuzz_vec_index` + `v100_fuzz_corpus_and_invariants` + `v100_crash_and_lock_stress` | `corpus/fuzz_vec_index/` |
| 5 | Matroska / WebM EBML Demuxer (`MatroskaWebMDecoder.swift`) | Swift | `TroveVerify --e2e-suite --suite v100_s4` | Built-in deterministic seed generator |
| 6 | glTF 2.0 / GLB, SVG Sanitizer & WOFF2 SFNT (`GlbModelLoader.swift`, `SVGSanitizer.swift`, `Woff2FontDecoder.swift`) | Swift | `TroveVerify --e2e-suite --suite v100_s4` | Built-in deterministic seed generator |

## Running Offline Deterministic Fuzz & Property Suites (CI / Stable Rust)

Zero third-party fuzzer toolchain or network access required:

```bash
# Rust deterministic fuzz corpora + property invariants + golden upgrade canaries + crash/lock recovery
cargo test --manifest-path trove-rs/Cargo.toml --workspace

# Targeted Stage 4 suites
cargo test --manifest-path trove-rs/Cargo.toml -p trove-core --test v100_fuzz_corpus_and_invariants
cargo test --manifest-path trove-rs/Cargo.toml -p trove-migrate --test v100_zip_fuzz_corpus
cargo test --manifest-path trove-rs/Cargo.toml -p trove-store --test v100_golden_upgrade_canary
cargo test --manifest-path trove-rs/Cargo.toml -p trove-write --test v100_crash_and_lock_stress

# Swift hand-rolled parsers (200+ deterministic malformed/truncated/OOB/bomb cases)
dist/TroveVerify --e2e-suite --suite v100_s4
```

## Running Continuous Coverage-Guided `cargo-fuzz` (Nightly Rust)

```bash
cd trove-rs/fuzz
cargo +nightly fuzz run fuzz_c2pa corpus/fuzz_c2pa -- -max_total_time=60
cargo +nightly fuzz run fuzz_zip corpus/fuzz_zip -- -max_total_time=60
cargo +nightly fuzz run fuzz_query_conditions corpus/fuzz_query_conditions -- -max_total_time=60
cargo +nightly fuzz run fuzz_vec_index corpus/fuzz_vec_index -- -max_total_time=60
```

## Security & Robustness Invariants Enforced

1. **Zero Panics / Zero Integer Overflow Traps / Zero OOM**: Bounded allocations, checked arithmetic, capped recursion depth across all 6 parsers.
2. **Honest C2PA Provenance**: Unverified JUMBF never claims `verified_chain == true` or `trust_status == "verified"`; Hard Binding mismatch is irreversibly `"tampered"`.
3. **Fail-Closed Archive Extraction**: Zip-slip (`..`, absolute, Windows drive prefix, NUL), Unix/Darwin symlinks, decompression bombs, and truncated/overflowing ZIP64 headers fail closed with zero files written outside the target root.
4. **Path Boundary & Vault Monotonicity**: Normalized NFC/NFD + symlink-resolved paths never escape library roots; Private Vault & `PRIVACY_NO_MCP` filtering is strictly monotonic across Query DSL, Conditions, and `VecIndex v2` IVF centroids/search.
