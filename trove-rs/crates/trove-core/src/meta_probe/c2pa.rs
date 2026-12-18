//! Pure-Rust C2PA Content Credentials parser, streaming Hard Binding verifier
//! (`c2pa.hash.data` & `c2pa.hash.bmff[.v2/.v3]`), Ingredient lineage extractor,
//! and RFC 8152 COSE_Sign1 / X.509 verification-material builder.
//!
//! Security & honesty guarantees (P0-02):
//! - Zero third-party C++ / CBOR crates; uses only stdlib + `serde_json` + `sha2`.
//! - Strict bounds checks (`.get(..)` + `checked_add`/`checked_sub`), capped byte budget
//!   (`MAX_C2PA_BYTES = 2 MiB`), capped JUMBF/CBOR/BMFF recursion depth and node counts.
//! - Honest 5-state `trust_status`:
//!   `"verified" | "valid_untrusted_root" | "tampered" | "unverified" | "none"`.
//! - NEVER sets `verified_chain = true` without true cryptographic signature verification +
//!   trusted root anchor + intact Hard Binding (`finalize_c2pa_trust_with_verifier`).
//! - Any Hard Binding hash mismatch (transplanted JUMBF shell or tampered file bytes),
//!   claim assertion hash mismatch, or corrupt/broken COSE/X.509 structure yields `"tampered"`.

use sha2::{Digest, Sha256, Sha384, Sha512};
use std::collections::{BTreeMap, HashMap};

use super::io::ByteSource;
use super::{C2paCoseSummary, C2paIngredient, C2paProbeMeta};

pub(crate) const MAX_C2PA_BYTES: usize = 2 * 1024 * 1024;
const MAX_JUMBF_DEPTH: usize = 16;
const MAX_JUMBF_BOXES: usize = 512;
const MAX_CBOR_DEPTH: usize = 24;
const MAX_CBOR_ITEMS: usize = 4096;
const MAX_ACTIONS: usize = 32;
const MAX_INGREDIENTS: usize = 64;
const MAX_EXCLUSIONS: usize = 256;
const MAX_BMFF_BOXES: usize = 4096;
const HASH_STREAM_CHUNK: u64 = 64 * 1024;

/// Honest C2PA trust state (P0-02).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum C2paTrustStatus {
    None,
    Unverified,
    ValidUntrustedRoot,
    Tampered,
    Verified,
}

impl C2paTrustStatus {
    #[inline]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Unverified => "unverified",
            Self::ValidUntrustedRoot => "valid_untrusted_root",
            Self::Tampered => "tampered",
            Self::Verified => "verified",
        }
    }
}

/// Cryptographic verification outcome returned by an upper-layer verifier
/// (e.g. macOS `Security.framework` / `CryptoKit` evaluating `C2paVerificationMaterial`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum C2paCryptoOutcome {
    /// COSE_Sign1 signature + full X.509 chain verified cryptographically against a trusted C2PA root CA.
    VerifiedTrustedRoot,
    /// COSE_Sign1 signature + X.509 chain verified cryptographically, but root is self-signed / untrusted.
    ValidUntrustedRoot,
    /// Cryptographic signature or X.509 chain verification explicitly failed (forged / tampered).
    InvalidSignature,
    /// Verifier could not evaluate (unsupported algorithm or missing material).
    Unverified,
}

/// Raw RFC 8152 COSE_Sign1 + X.509 DER material exported for upper-layer `Security`/`CryptoKit` verification.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct C2paVerificationMaterial {
    pub alg_id: i64,
    pub alg_name: String,
    /// Exact RFC 8152 `Sig_structure = ["Signature1", protected_headers, b"", claim_bytes]`.
    pub sig_structure_tbs: Vec<u8>,
    pub signature: Vec<u8>,
    pub cert_chain_der: Vec<Vec<u8>>,
    pub signed_at: Option<String>,
}

/// Pluggable cryptographic verifier trait for macOS `Security.framework` / `CryptoKit` or unit tests.
pub trait C2paCryptoVerifier {
    fn verify_cose_and_chain(&self, material: &C2paVerificationMaterial) -> C2paCryptoOutcome;
}

/// Apply an upper-layer cryptographic verification result to a probed [`C2paProbeMeta`].
/// `verified_chain` becomes `true` ONLY when Hard Binding matched AND cryptographic verification
/// confirmed a trusted C2PA root CA.
pub fn finalize_c2pa_trust_with_verifier(
    meta: &mut C2paProbeMeta,
    material: &C2paVerificationMaterial,
    verifier: &dyn C2paCryptoVerifier,
) {
    if !meta.has_c2pa {
        meta.trust_status = C2paTrustStatus::None.as_str().to_string();
        meta.verified_chain = false;
        return;
    }
    // Hard Binding mismatch or prior tampering can NEVER be upgraded.
    if meta.trust_status == C2paTrustStatus::Tampered.as_str()
        || meta.hard_binding_status.as_deref() == Some("mismatch")
    {
        meta.trust_status = C2paTrustStatus::Tampered.as_str().to_string();
        meta.verified_chain = false;
        return;
    }
    let hb_matched = meta.hard_binding_status.as_deref() == Some("matched");
    match verifier.verify_cose_and_chain(material) {
        C2paCryptoOutcome::InvalidSignature => {
            meta.trust_status = C2paTrustStatus::Tampered.as_str().to_string();
            meta.verified_chain = false;
        }
        C2paCryptoOutcome::VerifiedTrustedRoot => {
            if hb_matched {
                meta.trust_status = C2paTrustStatus::Verified.as_str().to_string();
                meta.verified_chain = true;
            } else {
                // Without verified Hard Binding against the backing asset bytes, we refuse to claim Verified.
                meta.trust_status = C2paTrustStatus::Unverified.as_str().to_string();
                meta.verified_chain = false;
            }
        }
        C2paCryptoOutcome::ValidUntrustedRoot => {
            meta.trust_status = if hb_matched {
                C2paTrustStatus::ValidUntrustedRoot.as_str().to_string()
            } else {
                C2paTrustStatus::Unverified.as_str().to_string()
            };
            meta.verified_chain = false;
        }
        C2paCryptoOutcome::Unverified => {
            meta.trust_status = C2paTrustStatus::Unverified.as_str().to_string();
            meta.verified_chain = false;
        }
    }
}

/// Well-known C2PA JUMBF type UUIDs (ISO 19566-5 / C2PA Spec v1 & v2).
/// `c2cl` (Claim): 6332636c-0011-0010-8000-00aa00389b71
const UUID_C2PA_CLAIM: [u8; 16] = [
    0x63, 0x32, 0x63, 0x6c, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
];
/// `c2cs` (Claim Signature): 63326373-0011-0010-8000-00aa00389b71
const UUID_C2PA_SIGNATURE: [u8; 16] = [
    0x63, 0x32, 0x63, 0x73, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
];
/// `c2ma` (Active/Standard Manifest): 63326d61-0011-0010-8000-00aa00389b71
const UUID_C2PA_MANIFEST: [u8; 16] = [
    0x63, 0x32, 0x6d, 0x61, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
];

/// Reassemble JPEG APP11 (`0xFF 0xEB`) JPEG XT / ISO 19566-5 packets into contiguous JUMBF boxes.
/// Also preserves non-`JP` raw APP11 segments that directly contain `jumb` / `c2pa`.
pub(crate) fn reassemble_jpeg_app11_jumbf(segments: &[Vec<u8>]) -> Vec<Vec<u8>> {
    let mut grouped: BTreeMap<u16, Vec<(u32, &[u8])>> = BTreeMap::new();
    let mut raw_fallback: Vec<Vec<u8>> = Vec::new();

    for seg in segments {
        if seg.len() >= 16 && &seg[0..2] == b"JP" {
            let en = u16::from_be_bytes([seg[2], seg[3]]);
            let z = u32::from_be_bytes([seg[4], seg[5], seg[6], seg[7]]);
            grouped.entry(en).or_default().push((z, &seg[8..]));
        } else if seg.windows(4).any(|w| w == b"jumb" || w == b"c2pa") {
            raw_fallback.push(seg.clone());
        }
    }

    let mut out = Vec::new();
    for (_en, mut packets) in grouped {
        packets.sort_by_key(|(z, _)| *z);
        let mut combined = Vec::new();
        let mut first = true;
        for (_z, chunk) in packets {
            let slice = if first {
                first = false;
                chunk
            } else {
                // Continuation packets repeat the 8-byte (or 16-byte XLBox) LBox/TBox header.
                let skip = if chunk.len() >= 16
                    && u32::from_be_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]) == 1
                {
                    16
                } else if chunk.len() >= 8 {
                    8
                } else {
                    0
                };
                &chunk[skip..]
            };
            if combined.len().saturating_add(slice.len()) > MAX_C2PA_BYTES {
                let rem = MAX_C2PA_BYTES.saturating_sub(combined.len());
                combined.extend_from_slice(&slice[..rem]);
                break;
            }
            combined.extend_from_slice(slice);
        }
        if !combined.is_empty() {
            out.push(combined);
        }
    }
    out.extend(raw_fallback);
    out
}

/// Locate the starting byte offset of a `jumb` superbox within a container payload
/// (e.g., ISO BMFF `uuid` box body after the 16-byte `C2PA_JUMBF_UUID` + optional FullBox/purpose).
pub(crate) fn slice_from_jumb_start(buf: &[u8]) -> &[u8] {
    if buf.len() >= 8 && &buf[4..8] == b"jumb" {
        return buf;
    }
    let scan_lim = buf.len().min(128);
    if scan_lim >= 8 {
        for off in 0..=(scan_lim - 8) {
            if &buf[off + 4..off + 8] == b"jumb" {
                let lbox = u32::from_be_bytes([buf[off], buf[off + 1], buf[off + 2], buf[off + 3]])
                    as usize;
                if lbox == 0 || lbox == 1 || (lbox >= 8 && off.saturating_add(lbox) <= buf.len()) {
                    return &buf[off..];
                }
            }
        }
    }
    buf
}

/// Parse a raw C2PA JUMBF superbox payload without backing asset bytes.
/// Because Hard Binding cannot be checked against the backing file here, `verified_chain` is
/// ALWAYS `false` and `trust_status` will be `"unverified"` (or `"tampered"` if internal
/// COSE/X.509/assertion hashes are malformed or mismatched).
pub fn parse_c2pa_jumbf(raw: &[u8]) -> Option<C2paProbeMeta> {
    parse_c2pa_internal::<SliceByteSource>(raw, None)
}

/// Parse a C2PA JUMBF superbox AND perform streaming Hard Binding byte-range / BMFF hash
/// verification against the full backing asset `src`.
pub(crate) fn verify_c2pa_with_source<S: ByteSource>(
    raw: &[u8],
    src: &mut S,
) -> Option<C2paProbeMeta> {
    parse_c2pa_internal(raw, Some(src))
}

/// Convenience helper for verifying C2PA JUMBF embedded inside an in-memory byte slice
/// (JPEG/PNG/WebP/MP4/HEIC bytes) with full streaming Hard Binding checks.
pub fn verify_c2pa_in_bytes(file_bytes: &[u8], jumbf_raw: &[u8]) -> Option<C2paProbeMeta> {
    let mut src = SliceByteSource { buf: file_bytes };
    parse_c2pa_internal(jumbf_raw, Some(&mut src))
}

/// Extract raw RFC 8152 `COSE_Sign1` `Sig_structure` TBS bytes, signature bytes, and DER
/// certificate chain from a C2PA JUMBF payload so upper-layer macOS `Security`/`CryptoKit`
/// can execute cryptographic verification and call [`finalize_c2pa_trust_with_verifier`].
pub fn extract_c2pa_verification_material(raw: &[u8]) -> Option<C2paVerificationMaterial> {
    if raw.is_empty() {
        return None;
    }
    let bounded = &raw[..raw.len().min(MAX_C2PA_BYTES)];
    let data = slice_from_jumb_start(bounded);
    let mut acc = C2paExtractAcc::default();
    let mut visited = 0usize;
    walk_jumbf_boxes(data, None, 0, &mut visited, &mut acc);
    let cose = acc.cose_raw?;
    let claim_bytes = acc.claim_raw_bytes.unwrap_or_default();
    let tbs = encode_cose_sig_structure(&cose.protected_bytes, &claim_bytes);
    Some(C2paVerificationMaterial {
        alg_id: cose.alg_id,
        alg_name: cose_alg_name(cose.alg_id).to_string(),
        sig_structure_tbs: tbs,
        signature: cose.sig_bytes,
        cert_chain_der: cose.cert_chain_der,
        signed_at: acc.signed_at,
    })
}

struct SliceByteSource<'a> {
    buf: &'a [u8],
}

impl ByteSource for SliceByteSource<'_> {
    fn total_len(&self) -> u64 {
        self.buf.len() as u64
    }

    fn read_range(&mut self, start: u64, end: u64) -> Option<Vec<u8>> {
        let s = usize::try_from(start).ok()?;
        let e = usize::try_from(end).ok()?;
        if e <= s || e > self.buf.len() {
            return None;
        }
        Some(self.buf[s..e].to_vec())
    }
}

fn parse_c2pa_internal<S: ByteSource>(
    raw: &[u8],
    src_opt: Option<&mut S>,
) -> Option<C2paProbeMeta> {
    if raw.is_empty() {
        return None;
    }
    let bounded = &raw[..raw.len().min(MAX_C2PA_BYTES)];
    let data = slice_from_jumb_start(bounded);

    let mut acc = C2paExtractAcc::default();
    let mut visited = 0usize;
    walk_jumbf_boxes(data, None, 0, &mut visited, &mut acc);

    // Fallback check when bytes declare C2PA/JUMBF markers even if box framing was truncated/minimal.
    let raw_has_marker = acc.saw_c2pa_box
        || data
            .windows(4)
            .any(|w| w == b"jumb" || w == b"jumd" || w == b"c2pa");
    if !raw_has_marker {
        return None;
    }

    // Raw text fallback hints for IPTC digitalSourceType URIs if CBOR actions were absent/truncated.
    if acc.raw_source_uris.is_empty() {
        scan_raw_iptc_source_hints(data, &mut acc.raw_source_uris);
    }

    // Resolve ingredient `claim_generator` from prior manifests in the same C2PA store.
    for ing in &mut acc.ingredients {
        if ing.claim_generator.is_none() {
            if let Some(ref mref) = ing.manifest_ref {
                let target_label = extract_manifest_label_from_uri(mref);
                if let Some(prev) = acc.prior_manifests.get(target_label) {
                    ing.claim_generator = prev.claim_generator.clone();
                }
            }
        }
    }

    // 1. Verify internal claim -> assertion hashes if declared in `c2pa.claim`.
    let assertion_hashes_tampered = verify_claim_assertion_hashes(&acc);

    // 2. Verify streaming Hard Binding (`c2pa.hash.data` or `c2pa.hash.bmff[.v2/.v3]`) against `src`.
    let hard_binding_outcome = match (&acc.hard_binding, src_opt) {
        (Some(hb), Some(src)) => verify_hard_binding(hb, src),
        (Some(_), None) => HardBindingOutcome::Unchecked,
        (None, Some(_)) => HardBindingOutcome::Missing,
        (None, None) => HardBindingOutcome::Unchecked,
    };

    // 3. Finalize COSE summary with exact RFC 8152 `Sig_structure` & `c2pa.claim` SHA-256 digests,
    //    plus `signed_at` cross-check against leaf certificate validity window.
    let mut cose_tampered = acc.cose_tampered;
    let mut cose_summary = acc.cose_summary.take();
    if let (Some(ref mut cs), Some(ref raw_cose)) = (&mut cose_summary, &acc.cose_raw) {
        if let Some(ref claim_bytes) = acc.claim_raw_bytes {
            cs.claim_sha256 = Some(hex_sha256(claim_bytes));
            let tbs = encode_cose_sig_structure(&raw_cose.protected_bytes, claim_bytes);
            cs.sig_structure_sha256 = Some(hex_sha256(&tbs));
        }
        if let (Some(sa), Some(nb), Some(na)) = (
            acc.signed_at.as_deref(),
            cs.leaf_not_before.as_deref(),
            cs.leaf_not_after.as_deref(),
        ) {
            // Normalize ISO timestamp prefix for lexicographical UTC comparison (YYYY-MM-DDTHH:MM:SSZ).
            if sa.len() >= 19 && nb.len() >= 19 && na.len() >= 19 {
                let sa_k = &sa[..19];
                let nb_k = &nb[..19];
                let na_k = &na[..19];
                if sa_k < nb_k || sa_k > na_k {
                    cs.chain_structurally_valid = false;
                    cose_tampered = true;
                }
            }
        }
    }

    // 4. Honest 5-state `trust_status` determination (NEVER sets `verified_chain = true` offline!).
    let chain_structurally_ok = cose_summary
        .as_ref()
        .is_some_and(|cs| cs.chain_structurally_valid);

    let trust_status = if hard_binding_outcome == HardBindingOutcome::Mismatch
        || assertion_hashes_tampered
        || cose_tampered
    {
        C2paTrustStatus::Tampered
    } else if hard_binding_outcome == HardBindingOutcome::Matched && chain_structurally_ok {
        // Hard Binding intact + COSE/X.509 structure valid, awaiting trusted-root crypto check.
        C2paTrustStatus::ValidUntrustedRoot
    } else {
        C2paTrustStatus::Unverified
    };

    let digital_source_type = classify_digital_source_type(
        &acc.raw_source_uris,
        &acc.actions,
        acc.claim_generator.as_deref(),
    );

    Some(C2paProbeMeta {
        has_c2pa: true,
        issuer: acc.issuer,
        digital_source_type: digital_source_type.to_string(),
        claim_generator: acc.claim_generator,
        actions: acc.actions,
        signed_at: acc.signed_at,
        // P0-02 security invariant: NEVER `true` until true cryptographic verification + trusted root!
        verified_chain: false,
        trust_status: trust_status.as_str().to_string(),
        hard_binding_status: Some(hard_binding_outcome.as_str().to_string()),
        ingredients: acc.ingredients,
        cose_summary,
    })
}

/// Serialize [`C2paProbeMeta`] to the #24 contract JSON object stored in
/// `asset_domain_meta.meta_json["c2pa"]`.
pub fn c2pa_meta_to_json_value(meta: &C2paProbeMeta) -> serde_json::Value {
    let mut obj = serde_json::Map::new();
    obj.insert("hasC2pa".into(), serde_json::json!(meta.has_c2pa));
    if let Some(ref iss) = meta.issuer {
        if !iss.trim().is_empty() {
            obj.insert("issuer".into(), serde_json::json!(iss.trim()));
        }
    }
    let dst = if meta.digital_source_type.is_empty() {
        "unknown"
    } else {
        meta.digital_source_type.as_str()
    };
    obj.insert("digitalSourceType".into(), serde_json::json!(dst));
    if let Some(ref cg) = meta.claim_generator {
        if !cg.trim().is_empty() {
            obj.insert("claimGenerator".into(), serde_json::json!(cg.trim()));
        }
    }
    obj.insert("actions".into(), serde_json::json!(meta.actions));
    if let Some(ref sa) = meta.signed_at {
        if !sa.trim().is_empty() {
            obj.insert("signedAt".into(), serde_json::json!(sa.trim()));
        }
    }
    let eff_trust = if !meta.trust_status.is_empty() {
        meta.trust_status.as_str()
    } else if !meta.has_c2pa {
        C2paTrustStatus::None.as_str()
    } else if meta.verified_chain {
        C2paTrustStatus::Verified.as_str()
    } else {
        C2paTrustStatus::Unverified.as_str()
    };
    let eff_verified = meta.verified_chain && eff_trust == C2paTrustStatus::Verified.as_str();
    obj.insert("verifiedChain".into(), serde_json::json!(eff_verified));
    obj.insert("trustStatus".into(), serde_json::json!(eff_trust));
    if let Some(ref hb) = meta.hard_binding_status {
        obj.insert("hardBinding".into(), serde_json::json!(hb));
    }
    if !meta.ingredients.is_empty() {
        obj.insert("ingredients".into(), serde_json::json!(meta.ingredients));
    }
    if let Some(ref cs) = meta.cose_summary {
        obj.insert("coseSummary".into(), serde_json::json!(cs));
    }
    serde_json::Value::Object(obj)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HashAlg {
    Sha256,
    Sha384,
    Sha512,
}

impl HashAlg {
    fn parse(raw: Option<&str>) -> Option<Self> {
        match raw.map(|s| s.trim().to_ascii_lowercase()).as_deref() {
            None | Some("") | Some("sha256") | Some("sha-256") => Some(Self::Sha256),
            Some("sha384") | Some("sha-384") => Some(Self::Sha384),
            Some("sha512") | Some("sha-512") => Some(Self::Sha512),
            _ => None,
        }
    }

    fn digest_len(self) -> usize {
        match self {
            Self::Sha256 => 32,
            Self::Sha384 => 48,
            Self::Sha512 => 64,
        }
    }
}

#[derive(Debug, Clone)]
struct DataHashExclusion {
    start: u64,
    length: u64,
}

#[derive(Debug, Clone)]
struct BmffDataMatch {
    offset: u64,
    value: Vec<u8>,
}

#[derive(Debug, Clone)]
struct BmffSubsetRange {
    offset: u64,
    length: u64,
}

#[derive(Debug, Clone)]
struct BmffExclusion {
    xpath: String,
    length: Option<u64>,
    data: Vec<BmffDataMatch>,
    subset: Vec<BmffSubsetRange>,
    version: Option<u8>,
    flags: Option<Vec<u8>>,
}

#[derive(Debug, Clone)]
enum HardBindingSpec {
    DataHash {
        alg: Option<HashAlg>,
        expected_hash: Vec<u8>,
        exclusions: Vec<DataHashExclusion>,
        malformed: bool,
    },
    BmffHash {
        version: u8, // 1 = bmff, 2 = bmff.v2, 3 = bmff.v3
        alg: Option<HashAlg>,
        expected_hash: Vec<u8>,
        exclusions: Vec<BmffExclusion>,
        malformed: bool,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HardBindingOutcome {
    Matched,
    Mismatch,
    Missing,
    Unchecked,
}

impl HardBindingOutcome {
    const fn as_str(self) -> &'static str {
        match self {
            Self::Matched => "matched",
            Self::Mismatch => "mismatch",
            Self::Missing => "missing",
            Self::Unchecked => "unchecked",
        }
    }
}

#[derive(Debug, Clone)]
struct ClaimAssertionHashRef {
    url: String,
    alg: Option<HashAlg>,
    hash: Vec<u8>,
}

#[derive(Debug, Clone)]
struct CoseRawMaterial {
    alg_id: i64,
    protected_bytes: Vec<u8>,
    sig_bytes: Vec<u8>,
    cert_chain_der: Vec<Vec<u8>>,
}

#[derive(Debug, Clone, Default)]
struct PriorManifestInfo {
    claim_generator: Option<String>,
    #[allow(dead_code)]
    issuer: Option<String>,
}

#[derive(Default)]
struct C2paExtractAcc {
    saw_c2pa_box: bool,
    active_manifest_label: Option<String>,
    prior_manifests: HashMap<String, PriorManifestInfo>,
    issuer: Option<String>,
    claim_generator: Option<String>,
    actions: Vec<String>,
    raw_source_uris: Vec<String>,
    signed_at: Option<String>,
    ingredients: Vec<C2paIngredient>,
    hard_binding: Option<HardBindingSpec>,
    claim_raw_bytes: Option<Vec<u8>>,
    claim_assertion_refs: Vec<ClaimAssertionHashRef>,
    /// Active manifest assertion boxes mapped by JUMBF label -> `(full_superbox_bytes, content_bytes)`.
    assertion_boxes: HashMap<String, (Vec<u8>, Vec<u8>)>,
    cose_summary: Option<C2paCoseSummary>,
    cose_raw: Option<CoseRawMaterial>,
    cose_tampered: bool,
}

impl C2paExtractAcc {
    fn reset_active_manifest(&mut self, next_label: Option<String>) {
        // Archive previous manifest's metadata so active manifest's Ingredient references can resolve it.
        if let Some(prev_label) = self.active_manifest_label.take() {
            self.prior_manifests.insert(
                prev_label,
                PriorManifestInfo {
                    claim_generator: self.claim_generator.clone(),
                    issuer: self.issuer.clone(),
                },
            );
        }
        self.active_manifest_label = next_label;
        self.issuer = None;
        self.claim_generator = None;
        self.actions.clear();
        self.raw_source_uris.clear();
        self.signed_at = None;
        self.ingredients.clear();
        self.hard_binding = None;
        self.claim_raw_bytes = None;
        self.claim_assertion_refs.clear();
        self.assertion_boxes.clear();
        self.cose_summary = None;
        self.cose_raw = None;
        self.cose_tampered = false;
    }

    fn push_action(&mut self, act: &str) {
        let trimmed = act.trim();
        if trimmed.is_empty() || self.actions.len() >= MAX_ACTIONS {
            return;
        }
        if !self.actions.iter().any(|a| a == trimmed) {
            self.actions.push(trimmed.to_string());
        }
    }

    fn push_ingredient(&mut self, ing: C2paIngredient) {
        if self.ingredients.len() >= MAX_INGREDIENTS {
            return;
        }
        // Avoid exact duplicates if both CBOR & JSON mirrors appear.
        if !self.ingredients.iter().any(|existing| {
            existing.instance_id.is_some() && existing.instance_id == ing.instance_id
                || (existing.title == ing.title
                    && existing.manifest_ref == ing.manifest_ref
                    && existing.relationship == ing.relationship)
        }) {
            self.ingredients.push(ing);
        }
    }
}

#[derive(Clone, Debug)]
struct JumdDesc {
    uuid: [u8; 16],
    label: Option<String>,
}

fn parse_jumd_box(body: &[u8]) -> Option<JumdDesc> {
    if body.len() < 17 {
        return None;
    }
    let mut uuid = [0u8; 16];
    uuid.copy_from_slice(&body[0..16]);
    let toggles = body[16];
    let label = if (toggles & 0x02) != 0 && body.len() > 17 {
        let rest = &body[17..];
        let end = rest.iter().position(|&b| b == 0).unwrap_or(rest.len());
        let s = std::str::from_utf8(&rest[..end]).ok()?.trim();
        (!s.is_empty()).then(|| s.to_string())
    } else {
        None
    };
    Some(JumdDesc { uuid, label })
}

fn walk_jumbf_boxes(
    buf: &[u8],
    parent_desc: Option<&JumdDesc>,
    depth: usize,
    visited: &mut usize,
    acc: &mut C2paExtractAcc,
) {
    if depth >= MAX_JUMBF_DEPTH || buf.len() < 8 {
        return;
    }
    let mut pos = 0usize;
    let mut current_desc: Option<JumdDesc> = parent_desc.cloned();
    let mut manifest_count = 0usize;

    while pos.saturating_add(8) <= buf.len() && *visited < MAX_JUMBF_BOXES {
        *visited += 1;
        let lbox = u32::from_be_bytes([buf[pos], buf[pos + 1], buf[pos + 2], buf[pos + 3]]);
        let tbox = [buf[pos + 4], buf[pos + 5], buf[pos + 6], buf[pos + 7]];

        let (hdr_len, box_end) = if lbox == 0 {
            (8usize, buf.len())
        } else if lbox == 1 {
            if pos.saturating_add(16) > buf.len() {
                break;
            }
            let xl = u64::from_be_bytes([
                buf[pos + 8],
                buf[pos + 9],
                buf[pos + 10],
                buf[pos + 11],
                buf[pos + 12],
                buf[pos + 13],
                buf[pos + 14],
                buf[pos + 15],
            ]);
            if xl < 16 {
                break;
            }
            let Ok(xl_usize) = usize::try_from(xl) else {
                break;
            };
            let Some(end) = pos.checked_add(xl_usize) else {
                break;
            };
            (16usize, end.min(buf.len()))
        } else {
            let sz = lbox as usize;
            if sz < 8 {
                break;
            }
            let Some(end) = pos.checked_add(sz) else {
                break;
            };
            (8usize, end.min(buf.len()))
        };

        if box_end <= pos || pos + hdr_len > box_end {
            break;
        }
        let body = &buf[pos + hdr_len..box_end];

        match &tbox {
            b"jumd" => {
                if let Some(desc) = parse_jumd_box(body) {
                    if desc.uuid == UUID_C2PA_CLAIM
                        || desc.uuid == UUID_C2PA_SIGNATURE
                        || desc.uuid == UUID_C2PA_MANIFEST
                        || desc
                            .label
                            .as_deref()
                            .is_some_and(|l| l.starts_with("c2pa") || l.contains("c2pa"))
                    {
                        acc.saw_c2pa_box = true;
                    }
                    current_desc = Some(desc);
                }
            }
            b"jumb" => {
                acc.saw_c2pa_box = true;
                let full_box = &buf[pos..box_end];
                // Peek if this child superbox is a C2PA manifest (`c2ma`), so when a store
                // contains multiple manifests we archive prior manifests for ingredient lookup
                // and track the last (active) manifest cleanly.
                if let Some(mlabel) = manifest_superbox_label(body) {
                    manifest_count += 1;
                    if manifest_count == 1 {
                        acc.active_manifest_label = mlabel;
                    } else {
                        acc.reset_active_manifest(mlabel);
                    }
                } else if let Some((lbl, content_bytes)) = extract_assertion_box_bytes(body) {
                    acc.assertion_boxes
                        .entry(lbl)
                        .or_insert_with(|| (full_box.to_vec(), content_bytes.to_vec()));
                }
                walk_jumbf_boxes(body, None, depth + 1, visited, acc);
            }
            b"cbor" => {
                handle_cbor_box(body, current_desc.as_ref(), acc);
            }
            b"json" => {
                handle_json_box(body, current_desc.as_ref(), acc);
            }
            _ => {}
        }

        pos = box_end;
    }
}

fn manifest_superbox_label(body: &[u8]) -> Option<Option<String>> {
    if body.len() < 25 || &body[4..8] != b"jumd" {
        return None;
    }
    let lbox = u32::from_be_bytes([body[0], body[1], body[2], body[3]]) as usize;
    if lbox < 25 || lbox > body.len() {
        return None;
    }
    if &body[8..24] != UUID_C2PA_MANIFEST {
        return None;
    }
    let desc = parse_jumd_box(&body[8..lbox])?;
    Some(desc.label)
}

/// If a `jumb` superbox contains a labeled `jumd` followed by a `cbor` or `json` content box,
/// return `(label, content_payload)` for claim assertion-hash verification.
fn extract_assertion_box_bytes(body: &[u8]) -> Option<(String, &[u8])> {
    if body.len() < 25 || &body[4..8] != b"jumd" {
        return None;
    }
    let lbox = u32::from_be_bytes([body[0], body[1], body[2], body[3]]) as usize;
    if lbox < 25 || lbox > body.len() {
        return None;
    }
    let desc = parse_jumd_box(&body[8..lbox])?;
    let label = desc.label?;
    if label.is_empty() || label == "c2pa.claim" || label == "c2pa.signature" {
        return None;
    }
    let rest = &body[lbox..];
    if rest.len() < 8 {
        return None;
    }
    let clen = u32::from_be_bytes([rest[0], rest[1], rest[2], rest[3]]) as usize;
    let ctyp = &rest[4..8];
    if ctyp != b"cbor" && ctyp != b"json" {
        return None;
    }
    let cend = if clen == 0 {
        rest.len()
    } else if clen >= 8 {
        clen.min(rest.len())
    } else {
        return None;
    };
    Some((label, &rest[8..cend]))
}

fn handle_cbor_box(body: &[u8], desc: Option<&JumdDesc>, acc: &mut C2paExtractAcc) {
    let Some(val) = decode_cbor(body) else {
        return;
    };
    let label = desc.and_then(|d| d.label.as_deref()).unwrap_or("");
    let uuid = desc.map(|d| d.uuid);

    if uuid == Some(UUID_C2PA_SIGNATURE) || label == "c2pa.signature" {
        acc.saw_c2pa_box = true;
        extract_cose_signature(&val, acc);
        return;
    }

    if uuid == Some(UUID_C2PA_CLAIM)
        || label == "c2pa.claim"
        || label.starts_with("c2pa.claim.")
    {
        acc.saw_c2pa_box = true;
        acc.claim_raw_bytes = Some(body.to_vec());
        extract_c2pa_claim(&val, acc);
        return;
    }

    if label == "c2pa.hash.data" || label.starts_with("c2pa.hash.data__") {
        acc.saw_c2pa_box = true;
        acc.hard_binding = Some(parse_data_hash_assertion(&val));
        return;
    }

    if label == "c2pa.hash.bmff"
        || label == "c2pa.hash.bmff.v2"
        || label == "c2pa.hash.bmff.v3"
        || label.starts_with("c2pa.hash.bmff.")
    {
        acc.saw_c2pa_box = true;
        let ver = if label.contains(".v3") {
            3
        } else if label.contains(".v2") {
            2
        } else {
            1
        };
        acc.hard_binding = Some(parse_bmff_hash_assertion(&val, ver));
        return;
    }

    if label == "c2pa.ingredient"
        || label.starts_with("c2pa.ingredient.")
        || label.starts_with("c2pa.ingredient__")
    {
        acc.saw_c2pa_box = true;
        if let Some(ing) = extract_c2pa_ingredient_cbor(&val) {
            acc.push_ingredient(ing);
        }
        return;
    }

    if label.starts_with("c2pa.actions") {
        acc.saw_c2pa_box = true;
        extract_c2pa_actions_cbor(&val, acc);
        return;
    }

    // Heuristic fallback if JUMBF description box label was absent or custom:
    if let CborVal::Map(entries) = &val {
        let has_claim_gen = entries
            .iter()
            .any(|(k, _)| matches!(k.as_str(), Some("claim_generator" | "claim_generator_info")));
        let has_actions = entries.iter().any(|(k, _)| k.as_str() == Some("actions"));
        let has_exclusions_and_hash = entries.iter().any(|(k, _)| k.as_str() == Some("exclusions"))
            && entries.iter().any(|(k, _)| k.as_str() == Some("hash"));
        if has_claim_gen {
            acc.saw_c2pa_box = true;
            if acc.claim_raw_bytes.is_none() {
                acc.claim_raw_bytes = Some(body.to_vec());
            }
            extract_c2pa_claim(&val, acc);
        }
        if has_actions {
            acc.saw_c2pa_box = true;
            extract_c2pa_actions_cbor(&val, acc);
        }
        if has_exclusions_and_hash && acc.hard_binding.is_none() {
            // Distinguish BMFF vs data hash by checking whether exclusion entries carry `xpath`.
            let is_bmff = cbor_map_get_str(entries, "exclusions")
                .and_then(|v| v.unwrap_tag().as_array())
                .is_some_and(|arr| {
                    arr.iter().any(|e| {
                        e.unwrap_tag()
                            .as_map()
                            .is_some_and(|m| cbor_map_get_str(m, "xpath").is_some())
                    })
                });
            acc.saw_c2pa_box = true;
            acc.hard_binding = Some(if is_bmff {
                parse_bmff_hash_assertion(&val, 2)
            } else {
                parse_data_hash_assertion(&val)
            });
        }
    } else if is_cose_sign1_val(&val) {
        acc.saw_c2pa_box = true;
        extract_cose_signature(&val, acc);
    }
}

fn handle_json_box(body: &[u8], desc: Option<&JumdDesc>, acc: &mut C2paExtractAcc) {
    let Ok(val) = serde_json::from_slice::<serde_json::Value>(body) else {
        return;
    };
    let label = desc.and_then(|d| d.label.as_deref()).unwrap_or("");
    if label == "c2pa.ingredient"
        || label.starts_with("c2pa.ingredient.")
        || label.starts_with("c2pa.ingredient__")
    {
        acc.saw_c2pa_box = true;
        if let Some(ing) = extract_c2pa_ingredient_json(&val) {
            acc.push_ingredient(ing);
        }
        return;
    }
    if label.starts_with("c2pa.actions") || val.get("actions").is_some() {
        if let Some(arr) = val.get("actions").and_then(|v| v.as_array()) {
            acc.saw_c2pa_box = true;
            for item in arr {
                if let Some(a) = item.get("action").and_then(|v| v.as_str()) {
                    acc.push_action(a);
                }
                if let Some(src) = item.get("digitalSourceType").and_then(|v| v.as_str()) {
                    acc.raw_source_uris.push(src.to_string());
                }
                if acc.signed_at.is_none() {
                    if let Some(w) = item.get("when").and_then(|v| v.as_str()) {
                        if let Some(ts) = clean_iso_timestamp(w) {
                            acc.signed_at = Some(ts);
                        }
                    }
                }
            }
        }
    }
}

fn extract_c2pa_claim(val: &CborVal, acc: &mut C2paExtractAcc) {
    let Some(map) = val.unwrap_tag().as_map() else {
        return;
    };
    // Prefer structured `claim_generator_info` (C2PA v1.3+ / v2) over legacy `claim_generator`.
    if let Some(cgi) = cbor_map_get_str(map, "claim_generator_info") {
        let first_info = match cgi.unwrap_tag() {
            CborVal::Array(arr) => arr.first(),
            other => Some(other),
        };
        if let Some(info_map) = first_info.and_then(|v| v.unwrap_tag().as_map()) {
            let name = cbor_map_get_str(info_map, "name")
                .and_then(CborVal::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let ver = cbor_map_get_str(info_map, "version")
                .and_then(CborVal::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty());
            if let Some(n) = name {
                acc.claim_generator = Some(match ver {
                    Some(v) => format!("{n} {v}"),
                    None => n.to_string(),
                });
            }
        }
    }
    if acc.claim_generator.is_none() {
        if let Some(cg) = cbor_map_get_str(map, "claim_generator")
            .and_then(CborVal::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            acc.claim_generator = Some(cg.to_string());
        }
    }
    if acc.issuer.is_none() {
        if let Some(creator) = cbor_map_get_str(map, "dc:creator")
            .or_else(|| cbor_map_get_str(map, "issuer"))
            .and_then(CborVal::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            acc.issuer = Some(creator.to_string());
        }
    }
    if acc.signed_at.is_none() {
        if let Some(ts_val) = cbor_map_get_str(map, "when")
            .or_else(|| cbor_map_get_str(map, "signed_at"))
            .or_else(|| cbor_map_get_str(map, "dc:date"))
        {
            if let Some(ts) = ts_val.as_str().and_then(clean_iso_timestamp) {
                acc.signed_at = Some(ts);
            }
        }
    }
    // Extract declared assertion hash references (`assertions` in C2PA v1, `created_assertions` / `gathered_assertions` in v2).
    let default_alg = HashAlg::parse(cbor_map_get_str(map, "alg").and_then(CborVal::as_str));
    for key in ["assertions", "created_assertions", "gathered_assertions"] {
        if let Some(arr) = cbor_map_get_str(map, key).and_then(|v| v.unwrap_tag().as_array()) {
            for entry in arr.iter().take(128) {
                let Some(emap) = entry.unwrap_tag().as_map() else {
                    continue;
                };
                let Some(url) = cbor_map_get_str(emap, "url").and_then(CborVal::as_str) else {
                    continue;
                };
                let Some(hash) = cbor_map_get_str(emap, "hash").and_then(CborVal::as_bytes) else {
                    continue;
                };
                if hash.is_empty() {
                    continue;
                }
                let alg = match cbor_map_get_str(emap, "alg").and_then(CborVal::as_str) {
                    Some(a) => HashAlg::parse(Some(a)),
                    None => default_alg,
                };
                acc.claim_assertion_refs.push(ClaimAssertionHashRef {
                    url: url.to_string(),
                    alg,
                    hash: hash.to_vec(),
                });
            }
        }
    }
}

fn parse_data_hash_assertion(val: &CborVal) -> HardBindingSpec {
    let Some(map) = val.unwrap_tag().as_map() else {
        return HardBindingSpec::DataHash {
            alg: None,
            expected_hash: Vec::new(),
            exclusions: Vec::new(),
            malformed: true,
        };
    };
    let alg = HashAlg::parse(cbor_map_get_str(map, "alg").and_then(CborVal::as_str));
    let expected_hash = cbor_map_get_str(map, "hash")
        .and_then(CborVal::as_bytes)
        .map(|b| b.to_vec())
        .unwrap_or_default();
    let mut exclusions = Vec::new();
    let mut malformed = expected_hash.is_empty() || alg.is_none();
    if let Some(a) = alg {
        if expected_hash.len() != a.digest_len() {
            malformed = true;
        }
    }
    if let Some(excl_val) = cbor_map_get_str(map, "exclusions") {
        if let Some(arr) = excl_val.unwrap_tag().as_array() {
            if arr.len() > MAX_EXCLUSIONS {
                malformed = true;
            }
            for item in arr.iter().take(MAX_EXCLUSIONS) {
                let Some(em) = item.unwrap_tag().as_map() else {
                    malformed = true;
                    continue;
                };
                let start = cbor_map_get_str(em, "start").and_then(CborVal::as_u64);
                let length = cbor_map_get_str(em, "length").and_then(CborVal::as_u64);
                match (start, length) {
                    (Some(s), Some(l)) => exclusions.push(DataHashExclusion { start: s, length: l }),
                    _ => malformed = true,
                }
            }
        } else {
            malformed = true;
        }
    }
    HardBindingSpec::DataHash {
        alg,
        expected_hash,
        exclusions,
        malformed,
    }
}

fn parse_bmff_hash_assertion(val: &CborVal, version: u8) -> HardBindingSpec {
    let Some(map) = val.unwrap_tag().as_map() else {
        return HardBindingSpec::BmffHash {
            version,
            alg: None,
            expected_hash: Vec::new(),
            exclusions: Vec::new(),
            malformed: true,
        };
    };
    let alg = HashAlg::parse(cbor_map_get_str(map, "alg").and_then(CborVal::as_str));
    let expected_hash = cbor_map_get_str(map, "hash")
        .and_then(CborVal::as_bytes)
        .map(|b| b.to_vec())
        .unwrap_or_default();
    let mut malformed = alg.is_none();
    if !expected_hash.is_empty() {
        if let Some(a) = alg {
            if expected_hash.len() != a.digest_len() {
                malformed = true;
            }
        }
    } else if cbor_map_get_str(map, "merkle").is_none() {
        malformed = true;
    }

    let mut exclusions = Vec::new();
    if let Some(excl_val) = cbor_map_get_str(map, "exclusions") {
        if let Some(arr) = excl_val.unwrap_tag().as_array() {
            if arr.len() > MAX_EXCLUSIONS {
                malformed = true;
            }
            for item in arr.iter().take(MAX_EXCLUSIONS) {
                let Some(em) = item.unwrap_tag().as_map() else {
                    malformed = true;
                    continue;
                };
                let Some(xpath) = cbor_map_get_str(em, "xpath").and_then(CborVal::as_str) else {
                    malformed = true;
                    continue;
                };
                let length = cbor_map_get_str(em, "length").and_then(CborVal::as_u64);
                let version_f = cbor_map_get_str(em, "version")
                    .and_then(CborVal::as_u64)
                    .and_then(|v| u8::try_from(v).ok());
                let flags = cbor_map_get_str(em, "flags")
                    .and_then(CborVal::as_bytes)
                    .map(|b| b.to_vec());
                let mut data_matches = Vec::new();
                if let Some(darr) =
                    cbor_map_get_str(em, "data").and_then(|v| v.unwrap_tag().as_array())
                {
                    for d in darr.iter().take(32) {
                        if let Some(dm) = d.unwrap_tag().as_map() {
                            if let (Some(off), Some(val_b)) = (
                                cbor_map_get_str(dm, "offset").and_then(CborVal::as_u64),
                                cbor_map_get_str(dm, "value").and_then(CborVal::as_bytes),
                            ) {
                                data_matches.push(BmffDataMatch {
                                    offset: off,
                                    value: val_b.to_vec(),
                                });
                            }
                        }
                    }
                }
                let mut subsets = Vec::new();
                if let Some(sarr) =
                    cbor_map_get_str(em, "subset").and_then(|v| v.unwrap_tag().as_array())
                {
                    for s in sarr.iter().take(64) {
                        if let Some(sm) = s.unwrap_tag().as_map() {
                            if let (Some(off), Some(len)) = (
                                cbor_map_get_str(sm, "offset").and_then(CborVal::as_u64),
                                cbor_map_get_str(sm, "length").and_then(CborVal::as_u64),
                            ) {
                                subsets.push(BmffSubsetRange { offset: off, length: len });
                            }
                        }
                    }
                }
                exclusions.push(BmffExclusion {
                    xpath: xpath.to_string(),
                    length,
                    data: data_matches,
                    subset: subsets,
                    version: version_f,
                    flags,
                });
            }
        } else {
            malformed = true;
        }
    }

    HardBindingSpec::BmffHash {
        version,
        alg,
        expected_hash,
        exclusions,
        malformed,
    }
}

fn extract_c2pa_ingredient_cbor(val: &CborVal) -> Option<C2paIngredient> {
    let map = val.unwrap_tag().as_map()?;
    let title = cbor_map_get_str(map, "dc:title")
        .or_else(|| cbor_map_get_str(map, "title"))
        .and_then(CborVal::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let format = cbor_map_get_str(map, "dc:format")
        .or_else(|| cbor_map_get_str(map, "format"))
        .and_then(CborVal::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let relationship = cbor_map_get_str(map, "relationship")
        .and_then(CborVal::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("componentOf")
        .to_string();
    let instance_id = cbor_map_get_str(map, "instanceID")
        .or_else(|| cbor_map_get_str(map, "instance_id"))
        .and_then(CborVal::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let document_id = cbor_map_get_str(map, "documentID")
        .or_else(|| cbor_map_get_str(map, "document_id"))
        .and_then(CborVal::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let manifest_ref = cbor_map_get_str(map, "c2pa_manifest")
        .or_else(|| cbor_map_get_str(map, "active_manifest"))
        .and_then(|v| match v.unwrap_tag() {
            CborVal::Text(s) => {
                let t = s.trim();
                (!t.is_empty()).then(|| t.to_string())
            }
            CborVal::Map(m) => cbor_map_get_str(m, "url")
                .and_then(CborVal::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string),
            _ => None,
        });
    if title.is_none() && instance_id.is_none() && document_id.is_none() && manifest_ref.is_none() {
        return None;
    }
    Some(C2paIngredient {
        title,
        format,
        relationship,
        instance_id,
        document_id,
        manifest_ref,
        claim_generator: None,
    })
}

fn extract_c2pa_ingredient_json(val: &serde_json::Value) -> Option<C2paIngredient> {
    let obj = val.as_object()?;
    let get_s = |keys: &[&str]| -> Option<String> {
        for &k in keys {
            if let Some(s) = obj.get(k).and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                return Some(s.to_string());
            }
        }
        None
    };
    let title = get_s(&["dc:title", "title"]);
    let format = get_s(&["dc:format", "format"]);
    let relationship = get_s(&["relationship"]).unwrap_or_else(|| "componentOf".to_string());
    let instance_id = get_s(&["instanceID", "instance_id"]);
    let document_id = get_s(&["documentID", "document_id"]);
    let manifest_ref = obj
        .get("c2pa_manifest")
        .or_else(|| obj.get("active_manifest"))
        .and_then(|v| {
            v.as_str()
                .or_else(|| v.get("url").and_then(|u| u.as_str()))
        })
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    if title.is_none() && instance_id.is_none() && document_id.is_none() && manifest_ref.is_none() {
        return None;
    }
    Some(C2paIngredient {
        title,
        format,
        relationship,
        instance_id,
        document_id,
        manifest_ref,
        claim_generator: None,
    })
}

fn extract_manifest_label_from_uri(uri: &str) -> &str {
    // Handles `self#jumbf=/c2pa/<label>`, `self#jumbf=c2pa/<label>`, or bare `<label>`.
    let after_hash = uri.split('#').next_back().unwrap_or(uri);
    let after_eq = after_hash.strip_prefix("jumbf=").unwrap_or(after_hash);
    let trimmed = after_eq.trim_start_matches('/');
    let trimmed = trimmed.strip_prefix("c2pa/").unwrap_or(trimmed);
    trimmed.split('/').next().unwrap_or(trimmed)
}

fn extract_c2pa_actions_cbor(val: &CborVal, acc: &mut C2paExtractAcc) {
    let Some(map) = val.unwrap_tag().as_map() else {
        return;
    };
    let Some(actions_arr) = cbor_map_get_str(map, "actions").and_then(|v| v.unwrap_tag().as_array())
    else {
        return;
    };
    for entry in actions_arr {
        let Some(amap) = entry.unwrap_tag().as_map() else {
            continue;
        };
        if let Some(act) = cbor_map_get_str(amap, "action").and_then(CborVal::as_str) {
            acc.push_action(act);
        }
        if let Some(src) = cbor_map_get_str(amap, "digitalSourceType")
            .or_else(|| cbor_map_get_str(amap, "digital_source_type"))
            .and_then(CborVal::as_str)
        {
            acc.raw_source_uris.push(src.to_string());
        }
        if acc.claim_generator.is_none() {
            if let Some(sa) = cbor_map_get_str(amap, "softwareAgent") {
                match sa.unwrap_tag() {
                    CborVal::Text(s) if !s.trim().is_empty() => {
                        acc.claim_generator = Some(s.trim().to_string());
                    }
                    CborVal::Map(m) => {
                        if let Some(n) = cbor_map_get_str(m, "name").and_then(CborVal::as_str) {
                            let n = n.trim();
                            if !n.is_empty() {
                                acc.claim_generator = Some(n.to_string());
                            }
                        }
                    }
                    _ => {}
                }
            }
        }
        if acc.signed_at.is_none() {
            if let Some(w) = cbor_map_get_str(amap, "when").and_then(CborVal::as_str) {
                if let Some(ts) = clean_iso_timestamp(w) {
                    acc.signed_at = Some(ts);
                }
            }
        }
    }
}

fn is_cose_sign1_val(val: &CborVal) -> bool {
    match val {
        CborVal::Tag(18, inner) => inner.as_array().is_some_and(|a| a.len() == 4),
        CborVal::Array(a) => a.len() == 4 && a[0].as_bytes().is_some() && a[3].as_bytes().is_some(),
        _ => false,
    }
}

fn cose_alg_name(alg: i64) -> &'static str {
    match alg {
        -7 => "ES256",
        -8 => "EdDSA",
        -35 => "ES384",
        -36 => "ES512",
        -37 => "PS256",
        -38 => "PS384",
        -39 => "PS512",
        _ => "UNKNOWN",
    }
}

fn cose_sig_len_valid(alg: i64, sig_len: usize) -> bool {
    match alg {
        -7 => sig_len == 64 || (56..=72).contains(&sig_len),
        -35 => sig_len == 96 || (88..=104).contains(&sig_len),
        -36 => sig_len == 132 || (120..=142).contains(&sig_len),
        -8 => sig_len == 64,
        -37 | -38 | -39 => (256..=1024).contains(&sig_len),
        _ => false,
    }
}

/// Inspect a RFC 8152 `COSE_Sign1` structure (`Tag(18, [protected, unprotected, payload, sig])`),
/// extracting `x5chain` certificate issuer, RFC 3161 `sigTst` timestamp, COSE digest summary,
/// and raw verification material for upper-layer `Security`/`CryptoKit` verification.
///
/// SECURITY (P0-02): NEVER sets `verified_chain = true` here — only checks structural integrity
/// and detects explicit corruption/malformed signatures or broken chain linkage as tampered.
fn extract_cose_signature(val: &CborVal, acc: &mut C2paExtractAcc) {
    let arr = match val {
        CborVal::Tag(18, inner) => inner.as_array(),
        CborVal::Array(a) => Some(a.as_slice()),
        _ => None,
    };
    let Some(elems) = arr else {
        acc.cose_tampered = true;
        return;
    };
    if elems.len() != 4 {
        acc.cose_tampered = true;
        return;
    }
    let Some(protected_bytes) = elems[0].as_bytes() else {
        acc.cose_tampered = true;
        return;
    };
    let unprotected_map = elems[1].unwrap_tag().as_map();
    let Some(sig_bytes) = elems[3].as_bytes() else {
        acc.cose_tampered = true;
        return;
    };

    let protected_val = if !protected_bytes.is_empty() {
        decode_cbor(protected_bytes)
    } else {
        None
    };
    let protected_map = protected_val.as_ref().and_then(|v| v.unwrap_tag().as_map());

    // COSE header label 1 = alg (ES256=-7, ES384=-35, ES512=-36, PS256=-37, PS384=-38, PS512=-39, EdDSA=-8)
    let alg_id_opt = protected_map
        .and_then(|m| cbor_map_get_int(m, 1))
        .and_then(CborVal::as_i64);
    let alg_id = alg_id_opt.unwrap_or(0);
    let alg_valid = matches!(alg_id, -7 | -8 | -35 | -36 | -37 | -38 | -39);
    let sig_len_ok = alg_valid && cose_sig_len_valid(alg_id, sig_bytes.len());

    // COSE header label 33 = x5chain (single DER cert bstr OR array of DER cert bstrs)
    let x5chain_val = protected_map
        .and_then(|m| cbor_map_get_int(m, 33))
        .or_else(|| unprotected_map.and_then(|m| cbor_map_get_int(m, 33)));

    let mut cert_ders: Vec<&[u8]> = Vec::new();
    if let Some(xc) = x5chain_val {
        match xc.unwrap_tag() {
            CborVal::Bytes(b) if !b.is_empty() => cert_ders.push(b.as_slice()),
            CborVal::Array(list) => {
                for item in list.iter().take(16) {
                    if let Some(b) = item.as_bytes().filter(|b| !b.is_empty()) {
                        cert_ders.push(b);
                    }
                }
            }
            _ => {}
        }
    }

    // Parse X.509 DER certificate chain
    let mut parsed_certs: Vec<X509Minimal> = Vec::with_capacity(cert_ders.len());
    let mut all_certs_valid = !cert_ders.is_empty();
    for der in &cert_ders {
        if let Some(cert) = parse_x509_minimal(der) {
            parsed_certs.push(cert);
        } else {
            all_certs_valid = false;
            break;
        }
    }

    if let Some(leaf) = parsed_certs.first() {
        let best_issuer = leaf
            .subject_org
            .as_deref()
            .or(leaf.subject_cn.as_deref())
            .or(leaf.issuer_org.as_deref())
            .or(leaf.issuer_cn.as_deref())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        if best_issuer.is_some() {
            acc.issuer = best_issuer;
        }
    }

    let root_is_self_signed = parsed_certs
        .last()
        .is_some_and(|c| !c.issuer_raw.is_empty() && c.issuer_raw == c.subject_raw);
    let validity_all_ok = !parsed_certs.is_empty() && parsed_certs.iter().all(|c| c.validity_ok);
    let links_ok = parsed_certs
        .windows(2)
        .all(|w| !w[0].issuer_raw.is_empty() && w[0].issuer_raw == w[1].subject_raw);
    let single_self_signed = parsed_certs.len() == 1 && root_is_self_signed;
    let chain_structurally_valid = alg_valid
        && sig_len_ok
        && all_certs_valid
        && validity_all_ok
        && ((parsed_certs.len() >= 2 && links_ok) || single_self_signed);

    // Explicit structural corruption flags tampering:
    // - invalid/missing COSE alg or signature length mismatch for declared alg
    // - malformed DER certificate in x5chain
    // - inverted validity window (notBefore > notAfter)
    // - broken DN chain linkage in multi-cert chain
    if !alg_valid
        || !sig_len_ok
        || (!cert_ders.is_empty() && !all_certs_valid)
        || (!parsed_certs.is_empty() && !validity_all_ok)
        || (parsed_certs.len() >= 2 && !links_ok)
    {
        acc.cose_tampered = true;
    }

    let leaf_cert_sha256 = cert_ders.first().map(|d| hex_sha256(d));
    let root_cert_sha256 = cert_ders.last().map(|d| hex_sha256(d));
    let leaf_not_before = parsed_certs.first().and_then(|c| c.not_before.clone());
    let leaf_not_after = parsed_certs.first().and_then(|c| c.not_after.clone());

    acc.cose_summary = Some(C2paCoseSummary {
        alg_id,
        alg_name: cose_alg_name(alg_id).to_string(),
        sig_len: sig_bytes.len(),
        cert_count: cert_ders.len(),
        claim_sha256: None,
        sig_structure_sha256: None,
        leaf_cert_sha256,
        root_cert_sha256,
        root_is_self_signed,
        chain_structurally_valid,
        leaf_not_before,
        leaf_not_after,
    });
    acc.cose_raw = Some(CoseRawMaterial {
        alg_id,
        protected_bytes: protected_bytes.to_vec(),
        sig_bytes: sig_bytes.to_vec(),
        cert_chain_der: cert_ders.iter().map(|b| b.to_vec()).collect(),
    });

    // Extract timestamp from unprotected `sigTst` / `sigTst2` (RFC 3161 TSTInfo) or `"time"`
    if let Some(umap) = unprotected_map {
        if let Some(ts) = extract_cose_timestamp(umap) {
            acc.signed_at = Some(ts);
        }
    }
}

// ============================================================================
// Pure-Rust Streaming Hard Binding Verifier (`c2pa.hash.data` & `c2pa.hash.bmff`)
// + Claim Assertion Hash Verification + RFC 8152 `Sig_structure` Encoder
// ============================================================================

enum StreamHasher {
    Sha256(Sha256),
    Sha384(Sha384),
    Sha512(Sha512),
}

impl StreamHasher {
    fn new(alg: HashAlg) -> Self {
        match alg {
            HashAlg::Sha256 => Self::Sha256(Sha256::new()),
            HashAlg::Sha384 => Self::Sha384(Sha384::new()),
            HashAlg::Sha512 => Self::Sha512(Sha512::new()),
        }
    }

    fn update(&mut self, bytes: &[u8]) {
        match self {
            Self::Sha256(h) => h.update(bytes),
            Self::Sha384(h) => h.update(bytes),
            Self::Sha512(h) => h.update(bytes),
        }
    }

    fn finalize(self) -> Vec<u8> {
        match self {
            Self::Sha256(h) => h.finalize().to_vec(),
            Self::Sha384(h) => h.finalize().to_vec(),
            Self::Sha512(h) => h.finalize().to_vec(),
        }
    }
}

fn digest_bytes(alg: HashAlg, data: &[u8]) -> Vec<u8> {
    let mut h = StreamHasher::new(alg);
    h.update(data);
    h.finalize()
}

fn hex_sha256(data: &[u8]) -> String {
    let digest = Sha256::digest(data);
    let mut out = String::with_capacity(64);
    for b in digest {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

#[inline]
fn ct_bytes_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Encode RFC 8152 `Sig_structure = ["Signature1", body_protected, b"", external_payload]` in CBOR.
fn encode_cose_sig_structure(protected: &[u8], payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(32 + protected.len() + payload.len());
    out.push(0x84); // 4-element CBOR array
    cbor_write_text("Signature1", &mut out);
    cbor_write_bytes(protected, &mut out);
    cbor_write_bytes(&[], &mut out); // external_aad = b""
    cbor_write_bytes(payload, &mut out);
    out
}

fn cbor_write_head(major: u8, n: u64, out: &mut Vec<u8>) {
    let m = major << 5;
    if n < 24 {
        out.push(m | (n as u8));
    } else if n <= u8::MAX as u64 {
        out.push(m | 24);
        out.push(n as u8);
    } else if n <= u16::MAX as u64 {
        out.push(m | 25);
        out.extend_from_slice(&(n as u16).to_be_bytes());
    } else if n <= u32::MAX as u64 {
        out.push(m | 26);
        out.extend_from_slice(&(n as u32).to_be_bytes());
    } else {
        out.push(m | 27);
        out.extend_from_slice(&n.to_be_bytes());
    }
}

fn cbor_write_bytes(b: &[u8], out: &mut Vec<u8>) {
    cbor_write_head(2, b.len() as u64, out);
    out.extend_from_slice(b);
}

fn cbor_write_text(s: &str, out: &mut Vec<u8>) {
    cbor_write_head(3, s.len() as u64, out);
    out.extend_from_slice(s.as_bytes());
}

fn verify_claim_assertion_hashes(acc: &C2paExtractAcc) -> bool {
    if acc.claim_assertion_refs.is_empty() || acc.assertion_boxes.is_empty() {
        return false;
    }
    for aref in &acc.claim_assertion_refs {
        let label = aref.url.rsplit('/').next().unwrap_or(aref.url.as_str());
        let Some((full_box, content_bytes)) = acc.assertion_boxes.get(label) else {
            continue;
        };
        let Some(alg) = aref.alg else {
            return true;
        };
        if aref.hash.len() != alg.digest_len() {
            return true;
        }
        // C2PA v1 hashes the content box payload; C2PA v2 hashes the full JUMBF assertion box.
        let d_content = digest_bytes(alg, content_bytes);
        let d_box = digest_bytes(alg, full_box);
        if !ct_bytes_eq(&d_content, &aref.hash) && !ct_bytes_eq(&d_box, &aref.hash) {
            return true;
        }
    }
    false
}

fn stream_range_into_hasher<S: ByteSource>(
    src: &mut S,
    mut start: u64,
    end: u64,
    hasher: &mut StreamHasher,
) -> Option<u64> {
    let mut hashed = 0u64;
    while start < end {
        let chunk_end = start.saturating_add(HASH_STREAM_CHUNK).min(end);
        let buf = src.read_range(start, chunk_end)?;
        if buf.len() as u64 != chunk_end - start {
            return None;
        }
        hasher.update(&buf);
        hashed = hashed.saturating_add(buf.len() as u64);
        start = chunk_end;
    }
    Some(hashed)
}

fn merge_exclusions(raw: &[(u64, u64)], total_len: u64) -> Option<Vec<(u64, u64)>> {
    let mut spans: Vec<(u64, u64)> = Vec::with_capacity(raw.len());
    for &(s, len) in raw {
        if len == 0 {
            continue;
        }
        let e = s.checked_add(len)?;
        if s > total_len {
            return None;
        }
        spans.push((s, e.min(total_len)));
    }
    spans.sort_unstable();
    let mut merged: Vec<(u64, u64)> = Vec::with_capacity(spans.len());
    for (s, e) in spans {
        if let Some(last) = merged.last_mut() {
            if s <= last.1 {
                if e > last.1 {
                    last.1 = e;
                }
                continue;
            }
        }
        merged.push((s, e));
    }
    Some(merged)
}

fn verify_hard_binding<S: ByteSource>(hb: &HardBindingSpec, src: &mut S) -> HardBindingOutcome {
    match hb {
        HardBindingSpec::DataHash {
            alg,
            expected_hash,
            exclusions,
            malformed,
        } => {
            if *malformed {
                return HardBindingOutcome::Mismatch;
            }
            let Some(alg) = *alg else {
                return HardBindingOutcome::Mismatch;
            };
            let total_len = src.total_len();
            if total_len == 0 {
                return HardBindingOutcome::Mismatch;
            }
            let raw_spans: Vec<(u64, u64)> =
                exclusions.iter().map(|e| (e.start, e.length)).collect();
            let Some(merged) = merge_exclusions(&raw_spans, total_len) else {
                return HardBindingOutcome::Mismatch;
            };

            let mut hasher = StreamHasher::new(alg);
            let mut pos = 0u64;
            let mut total_hashed = 0u64;
            for (es, ee) in merged {
                if es > pos {
                    let Some(n) = stream_range_into_hasher(src, pos, es, &mut hasher) else {
                        return HardBindingOutcome::Mismatch;
                    };
                    total_hashed = total_hashed.saturating_add(n);
                }
                pos = pos.max(ee);
            }
            if pos < total_len {
                let Some(n) = stream_range_into_hasher(src, pos, total_len, &mut hasher) else {
                    return HardBindingOutcome::Mismatch;
                };
                total_hashed = total_hashed.saturating_add(n);
            }
            // Reject degenerate exclusions that skip the entire file.
            if total_hashed == 0 {
                return HardBindingOutcome::Mismatch;
            }
            let actual = hasher.finalize();
            if ct_bytes_eq(&actual, expected_hash) {
                HardBindingOutcome::Matched
            } else {
                HardBindingOutcome::Mismatch
            }
        }
        HardBindingSpec::BmffHash {
            version,
            alg,
            expected_hash,
            exclusions,
            malformed,
        } => {
            if *malformed {
                return HardBindingOutcome::Mismatch;
            }
            let Some(alg) = *alg else {
                return HardBindingOutcome::Mismatch;
            };
            if expected_hash.is_empty() {
                // Merkle-only BMFF hash without top-level `hash` cannot be fully checked here.
                return HardBindingOutcome::Unchecked;
            }
            verify_bmff_hard_binding(src, *version, alg, expected_hash, exclusions)
        }
    }
}

#[derive(Debug, Clone)]
struct BmffBoxInfo {
    start: u64,
    hdr_len: u64,
    end: u64,
    typ: [u8; 4],
    xpath: String,
}

fn read_bmff_children<S: ByteSource>(
    src: &mut S,
    start: u64,
    end: u64,
    parent_xpath: &str,
    visited: &mut usize,
) -> Option<Vec<BmffBoxInfo>> {
    let mut boxes = Vec::new();
    let mut pos = start;
    while pos.saturating_add(8) <= end && *visited < MAX_BMFF_BOXES {
        *visited += 1;
        let hdr = src.read_range(pos, pos + 8)?;
        let sz32 = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]);
        let typ = [hdr[4], hdr[5], hdr[6], hdr[7]];
        let (hdr_len, box_end) = if sz32 == 0 {
            (8u64, end)
        } else if sz32 == 1 {
            if pos.saturating_add(16) > end {
                return None;
            }
            let ext = src.read_range(pos + 8, pos + 16)?;
            let sz64 = u64::from_be_bytes([
                ext[0], ext[1], ext[2], ext[3], ext[4], ext[5], ext[6], ext[7],
            ]);
            if sz64 < 16 {
                return None;
            }
            let e = pos.checked_add(sz64)?;
            if e > end {
                return None;
            }
            (16u64, e)
        } else {
            let sz = sz32 as u64;
            if sz < 8 {
                return None;
            }
            let e = pos.checked_add(sz)?;
            if e > end {
                return None;
            }
            (8u64, e)
        };
        let t_str: String = typ
            .iter()
            .map(|&b| if b.is_ascii_graphic() { b as char } else { '?' })
            .collect();
        let xpath = if parent_xpath.is_empty() {
            format!("/{t_str}")
        } else {
            format!("{parent_xpath}/{t_str}")
        };
        boxes.push(BmffBoxInfo {
            start: pos,
            hdr_len,
            end: box_end,
            typ,
            xpath,
        });
        pos = box_end;
    }
    Some(boxes)
}

fn bmff_box_matches_exclusion<S: ByteSource>(
    src: &mut S,
    b: &BmffBoxInfo,
    ex: &BmffExclusion,
) -> bool {
    if b.xpath != ex.xpath {
        return false;
    }
    let box_len = b.end.saturating_sub(b.start);
    if let Some(want_len) = ex.length {
        if box_len != want_len {
            return false;
        }
    }
    if ex.version.is_some() || ex.flags.is_some() {
        let fb_start = b.start.saturating_add(b.hdr_len);
        let Some(fb) = src.read_range(fb_start, fb_start.saturating_add(4)) else {
            return false;
        };
        if let Some(v) = ex.version {
            if fb[0] != v {
                return false;
            }
        }
        if let Some(ref f) = ex.flags {
            if f.len() == 3 && &fb[1..4] != f.as_slice() {
                return false;
            }
        }
    }
    for dm in &ex.data {
        if dm.value.is_empty() {
            continue;
        }
        let Some(abs_start) = b.start.checked_add(dm.offset) else {
            return false;
        };
        let Some(abs_end) = abs_start.checked_add(dm.value.len() as u64) else {
            return false;
        };
        if abs_end > b.end {
            return false;
        }
        let Some(got) = src.read_range(abs_start, abs_end) else {
            return false;
        };
        if got != dm.value {
            return false;
        }
    }
    true
}

fn collect_bmff_excluded_spans<S: ByteSource>(
    src: &mut S,
    boxes: &[BmffBoxInfo],
    exclusions: &[BmffExclusion],
    visited: &mut usize,
    out_spans: &mut Vec<(u64, u64)>,
) -> Option<()> {
    for b in boxes {
        let mut whole_excluded = false;
        for ex in exclusions {
            if bmff_box_matches_exclusion(src, b, ex) {
                if ex.subset.is_empty() {
                    out_spans.push((b.start, b.end - b.start));
                    whole_excluded = true;
                    break;
                } else {
                    for sub in &ex.subset {
                        let abs_s = b.start.checked_add(sub.offset)?;
                        let len = sub.length.min(b.end.saturating_sub(abs_s));
                        if len > 0 {
                            out_spans.push((abs_s, len));
                        }
                    }
                }
            }
        }
        if whole_excluded {
            continue;
        }
        // Only recurse into container boxes if any exclusion xpath targets a child underneath `b.xpath`.
        let child_prefix = format!("{}/", b.xpath);
        let need_recurse = exclusions
            .iter()
            .any(|ex| ex.xpath.starts_with(&child_prefix));
        if need_recurse {
            // `meta` is a FullBox (4-byte version+flags header before child boxes).
            let body_start = if &b.typ == b"meta" {
                b.start.saturating_add(b.hdr_len).saturating_add(4)
            } else {
                b.start.saturating_add(b.hdr_len)
            };
            if body_start + 8 <= b.end {
                if let Some(children) = read_bmff_children(src, body_start, b.end, &b.xpath, visited)
                {
                    collect_bmff_excluded_spans(src, &children, exclusions, visited, out_spans)?;
                }
            }
        }
    }
    Some(())
}

fn verify_bmff_hard_binding<S: ByteSource>(
    src: &mut S,
    version: u8,
    alg: HashAlg,
    expected_hash: &[u8],
    exclusions: &[BmffExclusion],
) -> HardBindingOutcome {
    let total_len = src.total_len();
    if total_len < 8 {
        return HardBindingOutcome::Mismatch;
    }
    let mut visited = 0usize;
    let Some(top_boxes) = read_bmff_children(src, 0, total_len, "", &mut visited) else {
        return HardBindingOutcome::Mismatch;
    };
    if top_boxes.is_empty() {
        return HardBindingOutcome::Mismatch;
    }
    let mut raw_excl: Vec<(u64, u64)> = Vec::new();
    if collect_bmff_excluded_spans(src, &top_boxes, exclusions, &mut visited, &mut raw_excl)
        .is_none()
    {
        return HardBindingOutcome::Mismatch;
    }
    let Some(merged_excl) = merge_exclusions(&raw_excl, total_len) else {
        return HardBindingOutcome::Mismatch;
    };

    // Helper: hash all non-excluded bytes across `top_boxes`, with optional 8-byte BE box-offset prefix.
    let mut run_pass = |include_offset: bool, skip_mdat_offset: bool| -> Option<Vec<u8>> {
        let mut hasher = StreamHasher::new(alg);
        let mut total_hashed = 0u64;
        for b in &top_boxes {
            // Collect non-excluded sub-ranges within `[b.start, b.end)`.
            let mut sub_ranges: Vec<(u64, u64)> = Vec::new();
            let mut cur = b.start;
            for &(es, ee) in &merged_excl {
                if ee <= cur || es >= b.end {
                    continue;
                }
                let cs = es.max(b.start);
                let ce = ee.min(b.end);
                if cs > cur {
                    sub_ranges.push((cur, cs));
                }
                cur = cur.max(ce);
            }
            if cur < b.end {
                sub_ranges.push((cur, b.end));
            }
            if sub_ranges.is_empty() {
                continue;
            }
            if include_offset && !(skip_mdat_offset && &b.typ == b"mdat") {
                hasher.update(&b.start.to_be_bytes());
            }
            for (rs, re) in sub_ranges {
                let n = stream_range_into_hasher(src, rs, re, &mut hasher)?;
                total_hashed = total_hashed.saturating_add(n);
            }
        }
        if total_hashed == 0 {
            return None;
        }
        Some(hasher.finalize())
    };

    let matched = match version {
        1 => run_pass(false, false).is_some_and(|d| ct_bytes_eq(&d, expected_hash)),
        2 => {
            // C2PA bmff.v2: prepends 8-byte BE box offset for every included top-level box.
            run_pass(true, false).is_some_and(|d| ct_bytes_eq(&d, expected_hash))
                || run_pass(true, true).is_some_and(|d| ct_bytes_eq(&d, expected_hash))
        }
        _ => {
            // C2PA bmff.v3: prepends 8-byte BE box offset for non-mdat boxes (or all included boxes).
            run_pass(true, true).is_some_and(|d| ct_bytes_eq(&d, expected_hash))
                || run_pass(true, false).is_some_and(|d| ct_bytes_eq(&d, expected_hash))
        }
    };
    if matched {
        HardBindingOutcome::Matched
    } else {
        HardBindingOutcome::Mismatch
    }
}

fn extract_cose_timestamp(umap: &[(CborVal, CborVal)]) -> Option<String> {
    if let Some(sig_tst) =
        cbor_map_get_str(umap, "sigTst").or_else(|| cbor_map_get_str(umap, "sigTst2"))
    {
        if let Some(tmap) = sig_tst.unwrap_tag().as_map() {
            if let Some(tokens) =
                cbor_map_get_str(tmap, "tstTokens").and_then(|v| v.unwrap_tag().as_array())
            {
                for tok in tokens {
                    if let Some(tentry) = tok.unwrap_tag().as_map() {
                        if let Some(der) = cbor_map_get_str(tentry, "val").and_then(CborVal::as_bytes)
                        {
                            if let Some(ts) = find_der_generalized_time_iso(der) {
                                return Some(ts);
                            }
                        }
                    }
                }
            }
        }
    }
    for key in ["time", "signedAt", "signed_at", "timestamp"] {
        if let Some(v) = cbor_map_get_str(umap, key) {
            if let Some(ts) = v.as_str().and_then(clean_iso_timestamp) {
                return Some(ts);
            }
        }
    }
    None
}

fn scan_raw_iptc_source_hints(data: &[u8], out: &mut Vec<String>) {
    const MARKERS: &[(&[u8], &str)] = &[
        (b"compositeWithTrainedAlgorithmicMedia", "compositeWithTrainedAlgorithmicMedia"),
        (b"trainedAlgorithmicMedia", "trainedAlgorithmicMedia"),
        (b"trainedAlgorithmicData", "trainedAlgorithmicData"),
        (b"algorithmicMedia", "algorithmicMedia"),
        (b"digitalCapture", "digitalCapture"),
        (b"negativeFilm", "negativeFilm"),
        (b"positiveFilm", "positiveFilm"),
    ];
    for &(needle, label) in MARKERS {
        if data.windows(needle.len()).any(|w| w == needle) {
            out.push(label.to_string());
        }
    }
}

fn classify_digital_source_type(
    source_uris: &[String],
    actions: &[String],
    claim_generator: Option<&str>,
) -> &'static str {
    let has_ai_uri = source_uris.iter().any(|u| {
        let low = u.to_ascii_lowercase();
        low.contains("trainedalgorithmicmedia")
            || low.contains("trainedalgorithmicdata")
            || low.contains("algorithmicmedia")
            || low.contains("compositesynthetic")
            || low.contains("ai_generated")
    });
    if has_ai_uri {
        return "ai_generated";
    }

    let has_edit_action = actions.iter().any(|a| {
        let low = a.to_ascii_lowercase();
        matches!(
            low.as_str(),
            "c2pa.edited"
                | "c2pa.cropped"
                | "c2pa.color_adjustments"
                | "c2pa.filtered"
                | "c2pa.drawing"
                | "c2pa.inpainted"
                | "c2pa.placed"
                | "c2pa.resized"
                | "c2pa.retouched"
                | "c2pa.transcoded"
        )
    });
    if has_edit_action {
        return "edited";
    }

    let has_camera_uri = source_uris.iter().any(|u| {
        let low = u.to_ascii_lowercase();
        low.contains("digitalcapture")
            || low.contains("negativefilm")
            || low.contains("positivefilm")
    });
    if has_camera_uri {
        return "camera";
    }

    if let Some(cg) = claim_generator {
        let low = cg.to_ascii_lowercase();
        if low.contains("openai")
            || low.contains("dall-e")
            || low.contains("dall·e")
            || low.contains("sora")
            || low.contains("firefly")
            || low.contains("midjourney")
            || low.contains("stable diffusion")
            || low.contains("comfyui")
            || low.contains("imagen")
            || low.contains("ideogram")
        {
            return "ai_generated";
        }
    }

    "unknown"
}

fn clean_iso_timestamp(raw: &str) -> Option<String> {
    let s = raw.trim();
    if s.len() >= 10
        && s.as_bytes()[0..4].iter().all(u8::is_ascii_digit)
        && s.as_bytes()[4] == b'-'
    {
        Some(s.to_string())
    } else {
        None
    }
}

// ============================================================================
// Pure-Rust RFC 8949 CBOR Decoder (Strict Bounds / Recursion / Node Cap)
// ============================================================================

#[derive(Debug, Clone)]
enum CborVal {
    Uint(u64),
    NegInt(i128),
    Bytes(Vec<u8>),
    Text(String),
    Array(Vec<CborVal>),
    Map(Vec<(CborVal, CborVal)>),
    Tag(u64, Box<CborVal>),
    Simple,
}

impl CborVal {
    fn unwrap_tag(&self) -> &CborVal {
        let mut cur = self;
        let mut hops = 0usize;
        while let CborVal::Tag(_, inner) = cur {
            cur = inner;
            hops += 1;
            if hops >= MAX_CBOR_DEPTH {
                break;
            }
        }
        cur
    }

    fn as_str(&self) -> Option<&str> {
        match self.unwrap_tag() {
            CborVal::Text(s) => Some(s.as_str()),
            _ => None,
        }
    }

    fn as_bytes(&self) -> Option<&[u8]> {
        match self.unwrap_tag() {
            CborVal::Bytes(b) => Some(b.as_slice()),
            _ => None,
        }
    }

    fn as_array(&self) -> Option<&[CborVal]> {
        match self.unwrap_tag() {
            CborVal::Array(a) => Some(a.as_slice()),
            _ => None,
        }
    }

    fn as_map(&self) -> Option<&[(CborVal, CborVal)]> {
        match self.unwrap_tag() {
            CborVal::Map(m) => Some(m.as_slice()),
            _ => None,
        }
    }

    fn as_i64(&self) -> Option<i64> {
        match self.unwrap_tag() {
            CborVal::Uint(u) => i64::try_from(*u).ok(),
            CborVal::NegInt(n) => i64::try_from(*n).ok(),
            _ => None,
        }
    }

    fn as_u64(&self) -> Option<u64> {
        match self.unwrap_tag() {
            CborVal::Uint(u) => Some(*u),
            _ => None,
        }
    }
}

fn cbor_map_get_str<'a>(map: &'a [(CborVal, CborVal)], key: &str) -> Option<&'a CborVal> {
    map.iter()
        .find(|(k, _)| k.as_str() == Some(key))
        .map(|(_, v)| v)
}

fn cbor_map_get_int<'a>(map: &'a [(CborVal, CborVal)], key: i64) -> Option<&'a CborVal> {
    map.iter()
        .find(|(k, _)| k.as_i64() == Some(key))
        .map(|(_, v)| v)
}

struct CborCursor<'a> {
    buf: &'a [u8],
    pos: usize,
    items: usize,
}

fn decode_cbor(buf: &[u8]) -> Option<CborVal> {
    let mut cur = CborCursor {
        buf,
        pos: 0,
        items: 0,
    };
    cur.read_value(0)
}

impl<'a> CborCursor<'a> {
    fn read_u8(&mut self) -> Option<u8> {
        let b = *self.buf.get(self.pos)?;
        self.pos += 1;
        Some(b)
    }

    fn read_slice(&mut self, len: usize) -> Option<&'a [u8]> {
        let end = self.pos.checked_add(len)?;
        let sl = self.buf.get(self.pos..end)?;
        self.pos = end;
        Some(sl)
    }

    fn read_arg(&mut self, ai: u8) -> Option<u64> {
        match ai {
            0..=23 => Some(ai as u64),
            24 => Some(self.read_u8()? as u64),
            25 => {
                let s = self.read_slice(2)?;
                Some(u16::from_be_bytes([s[0], s[1]]) as u64)
            }
            26 => {
                let s = self.read_slice(4)?;
                Some(u32::from_be_bytes([s[0], s[1], s[2], s[3]]) as u64)
            }
            27 => {
                let s = self.read_slice(8)?;
                Some(u64::from_be_bytes([
                    s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7],
                ]))
            }
            _ => None,
        }
    }

    fn read_value(&mut self, depth: usize) -> Option<CborVal> {
        if depth >= MAX_CBOR_DEPTH || self.items >= MAX_CBOR_ITEMS {
            return None;
        }
        self.items += 1;
        let ib = self.read_u8()?;
        let major = ib >> 5;
        let ai = ib & 0x1F;

        match major {
            0 => Some(CborVal::Uint(self.read_arg(ai)?)),
            1 => {
                let n = self.read_arg(ai)?;
                Some(CborVal::NegInt(-1i128 - (n as i128)))
            }
            2 => {
                if ai == 31 {
                    let mut out = Vec::new();
                    while *self.buf.get(self.pos)? != 0xFF {
                        let chunk = self.read_value(depth + 1)?;
                        let CborVal::Bytes(b) = chunk else {
                            return None;
                        };
                        if out.len().saturating_add(b.len()) > MAX_C2PA_BYTES {
                            return None;
                        }
                        out.extend_from_slice(&b);
                    }
                    self.pos += 1;
                    Some(CborVal::Bytes(out))
                } else {
                    let len = usize::try_from(self.read_arg(ai)?).ok()?;
                    if len > MAX_C2PA_BYTES {
                        return None;
                    }
                    Some(CborVal::Bytes(self.read_slice(len)?.to_vec()))
                }
            }
            3 => {
                if ai == 31 {
                    let mut out = String::new();
                    while *self.buf.get(self.pos)? != 0xFF {
                        let chunk = self.read_value(depth + 1)?;
                        let CborVal::Text(s) = chunk else {
                            return None;
                        };
                        if out.len().saturating_add(s.len()) > MAX_C2PA_BYTES {
                            return None;
                        }
                        out.push_str(&s);
                    }
                    self.pos += 1;
                    Some(CborVal::Text(out))
                } else {
                    let len = usize::try_from(self.read_arg(ai)?).ok()?;
                    if len > MAX_C2PA_BYTES {
                        return None;
                    }
                    let bytes = self.read_slice(len)?;
                    Some(CborVal::Text(String::from_utf8_lossy(bytes).into_owned()))
                }
            }
            4 => {
                let mut arr = Vec::new();
                if ai == 31 {
                    while *self.buf.get(self.pos)? != 0xFF {
                        if arr.len() >= MAX_CBOR_ITEMS {
                            return None;
                        }
                        arr.push(self.read_value(depth + 1)?);
                    }
                    self.pos += 1;
                } else {
                    let count = usize::try_from(self.read_arg(ai)?).ok()?;
                    if count > MAX_CBOR_ITEMS {
                        return None;
                    }
                    arr.reserve(count.min(256));
                    for _ in 0..count {
                        arr.push(self.read_value(depth + 1)?);
                    }
                }
                Some(CborVal::Array(arr))
            }
            5 => {
                let mut map = Vec::new();
                if ai == 31 {
                    while *self.buf.get(self.pos)? != 0xFF {
                        if map.len() >= MAX_CBOR_ITEMS {
                            return None;
                        }
                        let k = self.read_value(depth + 1)?;
                        let v = self.read_value(depth + 1)?;
                        map.push((k, v));
                    }
                    self.pos += 1;
                } else {
                    let count = usize::try_from(self.read_arg(ai)?).ok()?;
                    if count > MAX_CBOR_ITEMS {
                        return None;
                    }
                    map.reserve(count.min(256));
                    for _ in 0..count {
                        let k = self.read_value(depth + 1)?;
                        let v = self.read_value(depth + 1)?;
                        map.push((k, v));
                    }
                }
                Some(CborVal::Map(map))
            }
            6 => {
                let tag = self.read_arg(ai)?;
                let inner = self.read_value(depth + 1)?;
                Some(CborVal::Tag(tag, Box::new(inner)))
            }
            7 => match ai {
                0..=23 => Some(CborVal::Simple),
                24 => {
                    let _ = self.read_u8()?;
                    Some(CborVal::Simple)
                }
                25 => {
                    let _ = self.read_slice(2)?;
                    Some(CborVal::Simple)
                }
                26 => {
                    let _ = self.read_slice(4)?;
                    Some(CborVal::Simple)
                }
                27 => {
                    let _ = self.read_slice(8)?;
                    Some(CborVal::Simple)
                }
                _ => None,
            },
            _ => None,
        }
    }
}

// ============================================================================
// Pure-Rust Minimal ASN.1 DER X.509 Certificate & GeneralizedTime Parser
// ============================================================================

struct DerElem<'a> {
    tag: u8,
    raw: &'a [u8],
    content: &'a [u8],
    rest: &'a [u8],
}

fn read_der_tlv(buf: &[u8]) -> Option<DerElem<'_>> {
    let tag = *buf.first()?;
    let len_byte = *buf.get(1)?;
    let (hdr_len, content_len) = if (len_byte & 0x80) == 0 {
        (2usize, len_byte as usize)
    } else {
        let num_octets = (len_byte & 0x7F) as usize;
        if num_octets == 0 || num_octets > 4 {
            return None;
        }
        let len_slice = buf.get(2..2 + num_octets)?;
        let mut v = 0usize;
        for &b in len_slice {
            v = (v << 8) | (b as usize);
        }
        (2 + num_octets, v)
    };
    let end = hdr_len.checked_add(content_len)?;
    let raw = buf.get(..end)?;
    let content = buf.get(hdr_len..end)?;
    let rest = buf.get(end..)?;
    Some(DerElem {
        tag,
        raw,
        content,
        rest,
    })
}

struct X509Minimal<'a> {
    issuer_raw: &'a [u8],
    subject_raw: &'a [u8],
    issuer_org: Option<String>,
    issuer_cn: Option<String>,
    subject_org: Option<String>,
    subject_cn: Option<String>,
    not_before: Option<String>,
    not_after: Option<String>,
    validity_ok: bool,
}

fn parse_x509_minimal(der: &[u8]) -> Option<X509Minimal<'_>> {
    // Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signatureValue }
    let cert = read_der_tlv(der)?;
    if cert.tag != 0x30 {
        return None;
    }
    let tbs = read_der_tlv(cert.content)?;
    if tbs.tag != 0x30 {
        return None;
    }
    let sig_alg = read_der_tlv(tbs.rest)?;
    if sig_alg.tag != 0x30 {
        return None;
    }
    let sig_val = read_der_tlv(sig_alg.rest)?;
    if sig_val.tag != 0x03 || sig_val.content.is_empty() {
        return None;
    }

    // TBSCertificate ::= SEQUENCE {
    //   [0] EXPLICIT version DEFAULT v1,
    //   serialNumber INTEGER,
    //   signature AlgorithmIdentifier,
    //   issuer Name,
    //   validity Validity,
    //   subject Name,
    //   subjectPublicKeyInfo SubjectPublicKeyInfo, ...
    // }
    let mut cur = tbs.content;
    let first = read_der_tlv(cur)?;
    if first.tag == 0xA0 {
        // Explicit [0] version
        cur = first.rest;
    }
    let serial = read_der_tlv(cur)?;
    if serial.tag != 0x02 {
        return None;
    }
    let tbs_sig = read_der_tlv(serial.rest)?;
    if tbs_sig.tag != 0x30 {
        return None;
    }
    let issuer = read_der_tlv(tbs_sig.rest)?;
    if issuer.tag != 0x30 {
        return None;
    }
    let validity = read_der_tlv(issuer.rest)?;
    if validity.tag != 0x30 {
        return None;
    }
    let subject = read_der_tlv(validity.rest)?;
    if subject.tag != 0x30 {
        return None;
    }
    let spki = read_der_tlv(subject.rest)?;
    if spki.tag != 0x30 {
        return None;
    }

    let (issuer_org, issuer_cn) = extract_x509_name_org_cn(issuer.content);
    let (subject_org, subject_cn) = extract_x509_name_org_cn(subject.content);
    let (not_before, not_after, validity_ok) = parse_x509_validity(validity.content);

    Some(X509Minimal {
        issuer_raw: issuer.raw,
        subject_raw: subject.raw,
        issuer_org,
        issuer_cn,
        subject_org,
        subject_cn,
        not_before,
        not_after,
        validity_ok,
    })
}

fn extract_x509_name_org_cn(mut name_content: &[u8]) -> (Option<String>, Option<String>) {
    // OID 2.5.4.10 (organizationName) = 55 04 0A
    // OID 2.5.4.3  (commonName)       = 55 04 03
    const OID_O: [u8; 3] = [0x55, 0x04, 0x0A];
    const OID_CN: [u8; 3] = [0x55, 0x04, 0x03];

    let mut org = None;
    let mut cn = None;
    let mut steps = 0usize;
    while !name_content.is_empty() && steps < 64 {
        steps += 1;
        let Some(rdn_set) = read_der_tlv(name_content) else {
            break;
        };
        name_content = rdn_set.rest;
        if rdn_set.tag != 0x31 {
            continue;
        }
        let mut set_cur = rdn_set.content;
        while !set_cur.is_empty() {
            let Some(atv) = read_der_tlv(set_cur) else {
                break;
            };
            set_cur = atv.rest;
            if atv.tag != 0x30 {
                continue;
            }
            let Some(oid) = read_der_tlv(atv.content) else {
                continue;
            };
            if oid.tag != 0x06 {
                continue;
            }
            let Some(val) = read_der_tlv(oid.rest) else {
                continue;
            };
            // UTF8String (0x0C), PrintableString (0x13), IA5String (0x16), TeletexString (0x14)
            if matches!(val.tag, 0x0C | 0x13 | 0x14 | 0x16) {
                let s = String::from_utf8_lossy(val.content).trim().to_string();
                if s.is_empty() {
                    continue;
                }
                if oid.content == OID_O && org.is_none() {
                    org = Some(s);
                } else if oid.content == OID_CN && cn.is_none() {
                    cn = Some(s);
                }
            }
        }
    }
    (org, cn)
}

fn parse_asn1_time_key(elem: &DerElem<'_>) -> Option<String> {
    let s = std::str::from_utf8(elem.content).ok()?;
    match elem.tag {
        0x17 if s.len() >= 12 && s.as_bytes()[0..12].iter().all(u8::is_ascii_digit) => {
            // UTCTime YYMMDDHHMMSSZ (RFC 5280: >=50 => 19YY, <50 => 20YY)
            let yy: u16 = s[0..2].parse().ok()?;
            let year = if yy >= 50 { 1900 + yy } else { 2000 + yy };
            Some(format!(
                "{year:04}-{}-{}T{}:{}:{}Z",
                &s[2..4],
                &s[4..6],
                &s[6..8],
                &s[8..10],
                &s[10..12]
            ))
        }
        0x18 if s.len() >= 14 && s.as_bytes()[0..14].iter().all(u8::is_ascii_digit) => {
            // GeneralizedTime YYYYMMDDHHMMSSZ
            Some(format!(
                "{}-{}-{}T{}:{}:{}Z",
                &s[0..4],
                &s[4..6],
                &s[6..8],
                &s[8..10],
                &s[10..12],
                &s[12..14]
            ))
        }
        _ => None,
    }
}

fn parse_x509_validity(validity_content: &[u8]) -> (Option<String>, Option<String>, bool) {
    let Some(not_before) = read_der_tlv(validity_content) else {
        return (None, None, false);
    };
    let Some(not_after) = read_der_tlv(not_before.rest) else {
        return (None, None, false);
    };
    let Some(nb) = parse_asn1_time_key(&not_before) else {
        return (None, None, false);
    };
    let Some(na) = parse_asn1_time_key(&not_after) else {
        return (Some(nb), None, false);
    };
    let ok = nb <= na;
    (Some(nb), Some(na), ok)
}

/// Scan DER bytes (e.g., RFC 3161 TSTInfo inside `sigTst`) for an ASN.1 GeneralizedTime (tag `0x18`).
fn find_der_generalized_time_iso(der: &[u8]) -> Option<String> {
    let lim = der.len().min(65_536);
    for i in 0..lim.saturating_sub(16) {
        if der[i] == 0x18 {
            let len = der[i + 1] as usize;
            if (15..=24).contains(&len) && i + 2 + len <= lim {
                let slice = &der[i + 2..i + 2 + len];
                if slice.ends_with(b"Z")
                    && slice.len() >= 15
                    && slice[0..14].iter().all(u8::is_ascii_digit)
                {
                    if let Ok(s) = std::str::from_utf8(slice) {
                        return Some(format!(
                            "{}-{}-{}T{}:{}:{}Z",
                            &s[0..4],
                            &s[4..6],
                            &s[6..8],
                            &s[8..10],
                            &s[10..12],
                            &s[12..14]
                        ));
                    }
                }
            }
        }
    }
    None
}
