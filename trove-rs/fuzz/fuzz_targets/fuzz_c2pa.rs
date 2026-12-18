#![no_main]

use libfuzzer_sys::fuzz_target;
use trove_core::meta_probe::{
    c2pa_meta_to_json_value, extract_c2pa_verification_material, finalize_c2pa_trust_with_verifier,
    parse_c2pa_jumbf, verify_c2pa_in_bytes, C2paCryptoOutcome, C2paCryptoVerifier,
    C2paVerificationMaterial,
};

struct RejectingVerifier;
impl C2paCryptoVerifier for RejectingVerifier {
    fn verify_cose_and_chain(&self, _material: &C2paVerificationMaterial) -> C2paCryptoOutcome {
        C2paCryptoOutcome::InvalidSignature
    }
}

struct ApprovingVerifier;
impl C2paCryptoVerifier for ApprovingVerifier {
    fn verify_cose_and_chain(&self, _material: &C2paVerificationMaterial) -> C2paCryptoOutcome {
        C2paCryptoOutcome::VerifiedTrustedRoot
    }
}

fuzz_target!(|data: &[u8]| {
    // 1. Standalone JUMBF / CBOR / COSE_Sign1 / X.509 parser (never claims verified_chain without crypto).
    if let Some(meta) = parse_c2pa_jumbf(data) {
        assert!(!meta.verified_chain, "parse_c2pa_jumbf must never set verified_chain=true");
        assert_ne!(
            meta.trust_status, "verified",
            "parse_c2pa_jumbf must never claim trust_status=verified without crypto verification"
        );
        let _ = c2pa_meta_to_json_value(&meta);
    }

    // 2. Verification material extractor (RFC 8152 Sig_structure + DER cert chain).
    let material_opt = extract_c2pa_verification_material(data);

    // 3. Split fuzz input into (backing file bytes, embedded JUMBF) for streaming Hard Binding checks.
    if data.len() >= 4 {
        let split = (u16::from_le_bytes([data[0], data[1]]) as usize) % (data.len() - 2);
        let body = &data[2..];
        let (file_bytes, jumbf_bytes) = body.split_at(split);
        if let Some(mut meta) = verify_c2pa_in_bytes(file_bytes, jumbf_bytes) {
            assert!(!meta.verified_chain);
            if let Some(ref mat) = material_opt {
                let mut m_reject = meta.clone();
                finalize_c2pa_trust_with_verifier(&mut m_reject, mat, &RejectingVerifier);
                assert!(!m_reject.verified_chain);
                if m_reject.has_c2pa {
                    assert_eq!(m_reject.trust_status, "tampered");
                }
                if meta.hard_binding_status.as_deref() == Some("mismatch") {
                    finalize_c2pa_trust_with_verifier(&mut meta, mat, &ApprovingVerifier);
                    assert_eq!(meta.trust_status, "tampered");
                    assert!(!meta.verified_chain);
                }
            }
        }
    }
});
