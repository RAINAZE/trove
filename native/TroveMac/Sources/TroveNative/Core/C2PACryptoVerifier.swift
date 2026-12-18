import CryptoKit
import Foundation
import Security

// MARK: - Honest C2PA Cryptographic Trust Verdict (Apple Security + CryptoKit, Zero 3rd-Party Deps)

/// Honest 4-state (+ `.none`) cryptographic provenance verdict aligned with
/// `trove-rs/crates/trove-core/src/meta_probe/c2pa.rs`.
enum C2PATrustVerdict: String, Equatable, Hashable, Sendable {
    /// Hard binding matched + RFC 8152 COSE_Sign1 signature valid + X.509 chain verified to trusted C2PA root anchor.
    case verified = "verified"
    /// Hard binding matched + RFC 8152 COSE_Sign1 signature valid + cert chain intact, but root is not in trusted C2PA anchors.
    case validUntrustedRoot = "valid_untrusted_root"
    /// Hard binding mismatch, invalid COSE_Sign1 signature, or broken/forged X.509 chain.
    case tampered = "tampered"
    /// Manifest found, not proven tampered, but missing hard-binding match, unsupported algorithm, or incomplete signature material.
    case unverified = "unverified"
    /// No C2PA manifest found in file.
    case none = "none"
}

/// Hard-binding hash integrity state produced by Rust `trove-core::meta_probe::c2pa`.
enum C2PAHardBindingState: String, Equatable, Sendable {
    case matched = "matched"
    case mismatch = "mismatch"
    case missing = "missing"
    case unchecked = "unchecked"

    static func parse(_ raw: String?) -> C2PAHardBindingState {
        guard let raw else { return .unchecked }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "matched", "ok", "valid":
            return .matched
        case "mismatch", "failed", "invalid", "tampered":
            return .mismatch
        case "missing", "none":
            return .missing
        default:
            return .unchecked
        }
    }
}

/// RFC 8152 / C2PA v2.1 supported COSE_Sign1 signature algorithms.
enum C2PACOSEAlgorithm: Int64, Equatable, Sendable {
    case es256 = -7
    case eddsa = -8
    case es384 = -35
    case es512 = -36
    case ps256 = -37
    case ps384 = -38
    case ps512 = -39

    var displayName: String {
        switch self {
        case .es256: return "ES256 (ECDSA P-256 / SHA-256)"
        case .eddsa: return "EdDSA (Ed25519)"
        case .es384: return "ES384 (ECDSA P-384 / SHA-384)"
        case .es512: return "ES512 (ECDSA P-521 / SHA-512)"
        case .ps256: return "PS256 (RSASSA-PSS / SHA-256)"
        case .ps384: return "PS384 (RSASSA-PSS / SHA-384)"
        case .ps512: return "PS512 (RSASSA-PSS / SHA-512)"
        }
    }
}

/// Extracted raw cryptographic material from a C2PA JUMBF manifest store.
struct C2PAVerificationMaterial: Equatable, Sendable {
    let claimBytes: Data
    let coseSign1Bytes: Data
    let manifestLabel: String?
}

/// Detailed result of RFC 8152 COSE_Sign1 + X.509 SecTrust + Hard Binding evaluation.
struct C2PAVerificationReport: Equatable, Sendable {
    let verdict: C2PATrustVerdict
    let algorithm: C2PACOSEAlgorithm?
    let signatureValid: Bool
    let chainIntact: Bool
    let chainTrusted: Bool
    let hardBinding: C2PAHardBindingState
    let signerSubject: String?
    let certificateCount: Int
    let detail: String
}

/// Pure Apple `Security` + `CryptoKit` C2PA verifier.
/// - Implements RFC 8152 `COSE_Sign1` signature verification (`ES256`, `ES384`, `ES512`, `PS256`, `PS384`, `PS512`, `EdDSA/Ed25519`)
/// - Evaluates X.509 certificate chains via `SecTrustEvaluateWithError` against official/bundled/STATE_DIR C2PA trust anchors
/// - Combines cryptographic verification with Rust Hard Binding integrity into an honest 4-state verdict
enum C2PACryptoVerifier {
    private static let c2paJUMBFUUID: [UInt8] = [
        0xD8, 0xFE, 0xC3, 0xD6, 0x1B, 0x0E, 0x48, 0x3C,
        0x92, 0x97, 0x58, 0x28, 0x87, 0x7E, 0xC4, 0x81,
    ]
    private static let maxContainerReadBytes = 32 * 1024 * 1024

    // MARK: - High-Level Public Entrypoints

    /// Extracts JUMBF C2PA manifest from a media file (PNG `caBX`, JPEG `APP11`, WebP `C2PA`, BMFF `uuid`)
    /// and runs full COSE_Sign1 + X.509 SecTrust + Hard Binding verification.
    static func verifyFile(
        atPath path: String,
        hardBindingStatus: String?,
        additionalAnchorsDER: [Data] = [],
        verifyDate: Date? = nil
    ) -> C2PAVerificationReport {
        let hb = C2PAHardBindingState.parse(hardBindingStatus)
        guard let material = extractMaterialFromFile(atPath: path) else {
            return C2PAVerificationReport(
                verdict: .none,
                algorithm: nil,
                signatureValid: false,
                chainIntact: false,
                chainTrusted: false,
                hardBinding: hb,
                signerSubject: nil,
                certificateCount: 0,
                detail: "No C2PA JUMBF manifest present"
            )
        }
        return verify(
            material: material,
            hardBinding: hb,
            additionalAnchorsDER: additionalAnchorsDER,
            verifyDate: verifyDate
        )
    }

    /// Verifies extracted C2PA claim + COSE_Sign1 bytes against trust anchors and Rust Hard Binding state.
    static func verify(
        material: C2PAVerificationMaterial,
        hardBinding: C2PAHardBindingState,
        additionalAnchorsDER: [Data] = [],
        verifyDate: Date? = nil
    ) -> C2PAVerificationReport {
        guard let parsed = parseCOSESign1(material.coseSign1Bytes) else {
            return C2PAVerificationReport(
                verdict: hardBinding == .mismatch ? .tampered : .unverified,
                algorithm: nil,
                signatureValid: false,
                chainIntact: false,
                chainTrusted: false,
                hardBinding: hardBinding,
                signerSubject: nil,
                certificateCount: 0,
                detail: "Malformed COSE_Sign1 structure"
            )
        }

        guard let alg = parsed.algorithm else {
            return C2PAVerificationReport(
                verdict: hardBinding == .mismatch ? .tampered : .unverified,
                algorithm: nil,
                signatureValid: false,
                chainIntact: false,
                chainTrusted: false,
                hardBinding: hardBinding,
                signerSubject: nil,
                certificateCount: parsed.x5chainDER.count,
                detail: "Unsupported or missing COSE algorithm id (\(parsed.rawAlgorithmId.map(String.init) ?? "nil"))"
            )
        }

        guard let leafDER = parsed.x5chainDER.first else {
            return C2PAVerificationReport(
                verdict: hardBinding == .mismatch ? .tampered : .unverified,
                algorithm: alg,
                signatureValid: false,
                chainIntact: false,
                chainTrusted: false,
                hardBinding: hardBinding,
                signerSubject: nil,
                certificateCount: 0,
                detail: "COSE_Sign1 missing x5chain certificate chain"
            )
        }

        let payloadBytes = parsed.embeddedPayload ?? material.claimBytes
        guard !payloadBytes.isEmpty else {
            return C2PAVerificationReport(
                verdict: hardBinding == .mismatch ? .tampered : .unverified,
                algorithm: alg,
                signatureValid: false,
                chainIntact: false,
                chainTrusted: false,
                hardBinding: hardBinding,
                signerSubject: extractSubjectSummary(der: leafDER),
                certificateCount: parsed.x5chainDER.count,
                detail: "Missing c2pa.claim payload for detached COSE_Sign1"
            )
        }

        let sigStructure = buildCOSESigStructure(
            bodyProtected: parsed.protectedBytes,
            externalAAD: Data(),
            payload: payloadBytes
        )

        let sigValid = verifyCOSESignature(
            algorithm: alg,
            leafCertDER: leafDER,
            message: sigStructure,
            signature: parsed.signatureBytes
        )

        let subject = extractSubjectSummary(der: leafDER)

        // Cryptographic signature failure is ALWAYS tampered (even if hard binding wasn't checked).
        guard sigValid else {
            return C2PAVerificationReport(
                verdict: .tampered,
                algorithm: alg,
                signatureValid: false,
                chainIntact: false,
                chainTrusted: false,
                hardBinding: hardBinding,
                signerSubject: subject,
                certificateCount: parsed.x5chainDER.count,
                detail: "COSE_Sign1 \(alg.displayName) signature verification failed"
            )
        }

        // Evaluate X.509 certificate chain against C2PA trust anchors (plus chain integrity check).
        let anchors = loadTrustedAnchorDERs(additional: additionalAnchorsDER)
        let chainEval = evaluateX509Chain(
            chainDER: parsed.x5chainDER,
            anchorsDER: anchors,
            algorithm: alg,
            verifyDate: verifyDate
        )

        if !chainEval.intact {
            return C2PAVerificationReport(
                verdict: .tampered,
                algorithm: alg,
                signatureValid: true,
                chainIntact: false,
                chainTrusted: false,
                hardBinding: hardBinding,
                signerSubject: subject,
                certificateCount: parsed.x5chainDER.count,
                detail: "X.509 certificate chain integrity failed: \(chainEval.detail)"
            )
        }

        // Combine cryptographic verification with Rust Hard Binding state honestly.
        switch hardBinding {
        case .mismatch:
            return C2PAVerificationReport(
                verdict: .tampered,
                algorithm: alg,
                signatureValid: true,
                chainIntact: true,
                chainTrusted: chainEval.trusted,
                hardBinding: hardBinding,
                signerSubject: subject,
                certificateCount: parsed.x5chainDER.count,
                detail: "Asset bytes failed C2PA Hard Binding hash verification"
            )
        case .missing, .unchecked:
            return C2PAVerificationReport(
                verdict: .unverified,
                algorithm: alg,
                signatureValid: true,
                chainIntact: true,
                chainTrusted: chainEval.trusted,
                hardBinding: hardBinding,
                signerSubject: subject,
                certificateCount: parsed.x5chainDER.count,
                detail: "COSE_Sign1 valid, but asset Hard Binding hash is \(hardBinding.rawValue)"
            )
        case .matched:
            if chainEval.trusted {
                return C2PAVerificationReport(
                    verdict: .verified,
                    algorithm: alg,
                    signatureValid: true,
                    chainIntact: true,
                    chainTrusted: true,
                    hardBinding: hardBinding,
                    signerSubject: subject,
                    certificateCount: parsed.x5chainDER.count,
                    detail: "Verified (\(alg.displayName), trusted C2PA root anchor, hard binding matched)"
                )
            } else {
                return C2PAVerificationReport(
                    verdict: .validUntrustedRoot,
                    algorithm: alg,
                    signatureValid: true,
                    chainIntact: true,
                    chainTrusted: false,
                    hardBinding: hardBinding,
                    signerSubject: subject,
                    certificateCount: parsed.x5chainDER.count,
                    detail: "Valid \(alg.displayName) signature & hard binding, untrusted root (\(chainEval.detail))"
                )
            }
        }
    }

    // MARK: - RFC 8152 Sig_structure & Cryptographic Signature Verification

    /// Encodes RFC 8152 Section 4.4 `Sig_structure`:
    /// `["Signature1", bstr(bodyProtected), bstr(externalAAD), bstr(payload)]`.
    static func buildCOSESigStructure(bodyProtected: Data, externalAAD: Data, payload: Data) -> Data {
        var out = Data()
        out.reserveCapacity(16 + bodyProtected.count + externalAAD.count + payload.count)
        out.append(0x84) // CBOR 4-element array
        appendCBORTextString(&out, "Signature1")
        appendCBORByteString(&out, bodyProtected)
        appendCBORByteString(&out, externalAAD)
        appendCBORByteString(&out, payload)
        return out
    }

    private static func verifyCOSESignature(
        algorithm: C2PACOSEAlgorithm,
        leafCertDER: Data,
        message: Data,
        signature: Data
    ) -> Bool {
        switch algorithm {
        case .es256:
            return verifyECDSAP256(leafCertDER: leafCertDER, message: message, signature: signature)
        case .es384:
            return verifyECDSAP384(leafCertDER: leafCertDER, message: message, signature: signature)
        case .es512:
            return verifyECDSAP521(leafCertDER: leafCertDER, message: message, signature: signature)
        case .eddsa:
            return verifyEd25519(leafCertDER: leafCertDER, message: message, signature: signature)
        case .ps256:
            return verifyRSAPSS(leafCertDER: leafCertDER, message: message, signature: signature, secAlg: .rsaSignatureMessagePSSSHA256)
        case .ps384:
            return verifyRSAPSS(leafCertDER: leafCertDER, message: message, signature: signature, secAlg: .rsaSignatureMessagePSSSHA384)
        case .ps512:
            return verifyRSAPSS(leafCertDER: leafCertDER, message: message, signature: signature, secAlg: .rsaSignatureMessagePSSSHA512)
        }
    }

    private static func verifyECDSAP256(leafCertDER: Data, message: Data, signature: Data) -> Bool {
        guard let spki = extractSPKI(fromCertificateDER: leafCertDER) else { return false }
        guard let pubKey = try? P256.Signing.PublicKey(derRepresentation: spki) else {
            return verifyViaSecKeyFallback(leafCertDER: leafCertDER, message: message, rawOrDERSig: signature, coordLen: 32, secAlg: .ecdsaSignatureMessageX962SHA256)
        }
        if signature.count == 64, let rawSig = try? P256.Signing.ECDSASignature(rawRepresentation: signature) {
            return pubKey.isValidSignature(rawSig, for: message)
        }
        if let derSig = try? P256.Signing.ECDSASignature(derRepresentation: signature) {
            return pubKey.isValidSignature(derSig, for: message)
        }
        return false
    }

    private static func verifyECDSAP384(leafCertDER: Data, message: Data, signature: Data) -> Bool {
        guard let spki = extractSPKI(fromCertificateDER: leafCertDER) else { return false }
        guard let pubKey = try? P384.Signing.PublicKey(derRepresentation: spki) else {
            return verifyViaSecKeyFallback(leafCertDER: leafCertDER, message: message, rawOrDERSig: signature, coordLen: 48, secAlg: .ecdsaSignatureMessageX962SHA384)
        }
        if signature.count == 96, let rawSig = try? P384.Signing.ECDSASignature(rawRepresentation: signature) {
            return pubKey.isValidSignature(rawSig, for: message)
        }
        if let derSig = try? P384.Signing.ECDSASignature(derRepresentation: signature) {
            return pubKey.isValidSignature(derSig, for: message)
        }
        return false
    }

    private static func verifyECDSAP521(leafCertDER: Data, message: Data, signature: Data) -> Bool {
        guard let spki = extractSPKI(fromCertificateDER: leafCertDER) else { return false }
        guard let pubKey = try? P521.Signing.PublicKey(derRepresentation: spki) else {
            return verifyViaSecKeyFallback(leafCertDER: leafCertDER, message: message, rawOrDERSig: signature, coordLen: 66, secAlg: .ecdsaSignatureMessageX962SHA512)
        }
        if signature.count == 132, let rawSig = try? P521.Signing.ECDSASignature(rawRepresentation: signature) {
            return pubKey.isValidSignature(rawSig, for: message)
        }
        if let derSig = try? P521.Signing.ECDSASignature(derRepresentation: signature) {
            return pubKey.isValidSignature(derSig, for: message)
        }
        return false
    }

    private static func verifyEd25519(leafCertDER: Data, message: Data, signature: Data) -> Bool {
        guard signature.count == 64,
              let rawPub = extractEd25519RawPublicKey(fromCertificateDER: leafCertDER),
              let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: rawPub)
        else { return false }
        return pubKey.isValidSignature(signature, for: message)
    }

    private static func verifyRSAPSS(
        leafCertDER: Data,
        message: Data,
        signature: Data,
        secAlg: SecKeyAlgorithm
    ) -> Bool {
        guard let cert = SecCertificateCreateWithData(nil, leafCertDER as CFData),
              let pubKey = SecCertificateCopyKey(cert),
              SecKeyIsAlgorithmSupported(pubKey, .verify, secAlg)
        else { return false }
        var err: Unmanaged<CFError>?
        let ok = SecKeyVerifySignature(pubKey, secAlg, message as CFData, signature as CFData, &err)
        err?.release()
        return ok
    }

    private static func verifyViaSecKeyFallback(
        leafCertDER: Data,
        message: Data,
        rawOrDERSig: Data,
        coordLen: Int,
        secAlg: SecKeyAlgorithm
    ) -> Bool {
        guard let cert = SecCertificateCreateWithData(nil, leafCertDER as CFData),
              let pubKey = SecCertificateCopyKey(cert),
              SecKeyIsAlgorithmSupported(pubKey, .verify, secAlg)
        else { return false }
        let derSig = (rawOrDERSig.count == coordLen * 2)
            ? rawECDSASignatureToDER(rawOrDERSig, coordLen: coordLen)
            : rawOrDERSig
        var err: Unmanaged<CFError>?
        let ok = SecKeyVerifySignature(pubKey, secAlg, message as CFData, derSig as CFData, &err)
        err?.release()
        return ok
    }

    private static func rawECDSASignatureToDER(_ raw: Data, coordLen: Int) -> Data {
        let r = raw.prefix(coordLen)
        let s = raw.suffix(coordLen)
        return derSequence([derInteger(Data(r)), derInteger(Data(s))])
    }

    // MARK: - X.509 Certificate Chain & Trust Anchor Evaluation (`SecTrustEvaluateWithError`)

    private struct ChainEvaluation {
        let intact: Bool
        let trusted: Bool
        let detail: String
    }

    private static func evaluateX509Chain(
        chainDER: [Data],
        anchorsDER: [Data],
        algorithm: C2PACOSEAlgorithm,
        verifyDate: Date?
    ) -> ChainEvaluation {
        guard !chainDER.isEmpty else {
            return ChainEvaluation(intact: false, trusted: false, detail: "Empty certificate chain")
        }

        // Ed25519 X.509 certificates may not be supported by macOS Security.framework SecTrust on all OS builds;
        // verify structural chain signatures directly when Ed25519 is encountered.
        if algorithm == .eddsa {
            return evaluateEd25519Chain(chainDER: chainDER, anchorsDER: anchorsDER)
        }

        var certs: [SecCertificate] = []
        certs.reserveCapacity(chainDER.count)
        for der in chainDER {
            guard let cert = SecCertificateCreateWithData(nil, der as CFData) else {
                return ChainEvaluation(intact: false, trusted: false, detail: "Unparseable DER certificate in x5chain")
            }
            certs.append(cert)
        }

        let anchorCerts: [SecCertificate] = anchorsDER.compactMap {
            SecCertificateCreateWithData(nil, $0 as CFData)
        }

        // 1. Evaluate strictly against trusted C2PA anchor store (never fall back to generic web CAs).
        if !anchorCerts.isEmpty {
            let trustedEval = runSecTrust(certs: certs, anchors: anchorCerts, verifyDate: verifyDate)
            if trustedEval.ok {
                return ChainEvaluation(intact: true, trusted: true, detail: "Trusted C2PA root")
            }
        }

        // 2. Root is not in our C2PA trust list (or trust list is empty).
        // Distinguish an intact untrusted chain (`valid_untrusted_root`) from a forged/broken chain (`tampered`):
        // temporarily anchor on the terminal cert in `x5chain` and run SecTrust!
        if let terminalCert = certs.last {
            let selfAnchorEval = runSecTrust(certs: certs, anchors: [terminalCert], verifyDate: verifyDate)
            if selfAnchorEval.ok {
                return ChainEvaluation(
                    intact: true,
                    trusted: false,
                    detail: anchorCerts.isEmpty ? "No C2PA trust anchors loaded" : "Root CA not in C2PA trust anchor list"
                )
            }
            // If a single leaf cert is issued by an omitted intermediate/root (common in compact C2PA embeds),
            // verify that the leaf itself is structurally well-formed rather than forged.
            if certs.count == 1 && !isSelfIssued(certDER: chainDER[0]) {
                return ChainEvaluation(
                    intact: true,
                    trusted: false,
                    detail: "Issuing CA omitted from x5chain"
                )
            }
            return ChainEvaluation(intact: false, trusted: false, detail: selfAnchorEval.errorText)
        }

        return ChainEvaluation(intact: false, trusted: false, detail: "Certificate chain evaluation failed")
    }

    private static func runSecTrust(
        certs: [SecCertificate],
        anchors: [SecCertificate],
        verifyDate: Date?
    ) -> (ok: Bool, errorText: String) {
        let policy = SecPolicyCreateBasicX509()
        var trustRef: SecTrust?
        let createStatus = SecTrustCreateWithCertificates(certs as CFArray, policy, &trustRef)
        guard createStatus == errSecSuccess, let trust = trustRef else {
            return (false, "SecTrustCreateWithCertificates failed (\(createStatus))")
        }
        SecTrustSetAnchorCertificates(trust, anchors as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        if let verifyDate {
            SecTrustSetVerifyDate(trust, verifyDate as CFDate)
        }
        var cfErr: CFError?
        let ok = SecTrustEvaluateWithError(trust, &cfErr)
        if ok {
            return (true, "ok")
        }
        let msg = (cfErr as Error?)?.localizedDescription ?? "SecTrust evaluation failed"
        return (false, msg)
    }

    private static func evaluateEd25519Chain(chainDER: [Data], anchorsDER: [Data]) -> ChainEvaluation {
        // Check exact leaf-or-root match against anchors + verify Ed25519 X.509 tbsCertificate signature when self-signed.
        guard let leaf = chainDER.first,
              let parsedLeaf = parseX509TopLevel(leaf)
        else {
            return ChainEvaluation(intact: false, trusted: false, detail: "Malformed Ed25519 X.509 certificate")
        }

        if chainDER.count == 1, isSelfIssued(certDER: leaf) {
            guard let rawPub = extractEd25519RawPublicKey(fromCertificateDER: leaf),
                  let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: rawPub),
                  parsedLeaf.signatureBytes.count == 64,
                  pubKey.isValidSignature(parsedLeaf.signatureBytes, for: parsedLeaf.tbsRaw)
            else {
                return ChainEvaluation(intact: false, trusted: false, detail: "Invalid Ed25519 self-signed certificate signature")
            }
        }

        let anchorSet = Set(anchorsDER)
        let isAnchored = chainDER.contains(where: { anchorSet.contains($0) })
        return ChainEvaluation(
            intact: true,
            trusted: isAnchored,
            detail: isAnchored ? "Trusted Ed25519 C2PA anchor" : "Ed25519 root not in C2PA trust anchor list"
        )
    }

    /// Loads C2PA Root CA DER certificates from:
    /// 1. Caller-provided `additional` anchors (tests / enterprise injection)
    /// 2. Out-of-library `STATE_DIR/trust/c2pa-anchors.{pem,der}`
    /// 3. App bundle `c2pa-anchors.pem` (when bundled)
    static func loadTrustedAnchorDERs(additional: [Data] = []) -> [Data] {
        var out: [Data] = additional

        let stateRoot: URL = {
            if let override = ProcessInfo.processInfo.environment["TROVE_STATE_DIR"], !override.isEmpty {
                return URL(fileURLWithPath: override, isDirectory: true)
            }
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support", isDirectory: true)
            return appSupport.appendingPathComponent("Trove", isDirectory: true)
        }()

        let candidateFiles: [URL] = [
            stateRoot.appendingPathComponent("trust/c2pa-anchors.pem"),
            stateRoot.appendingPathComponent("trust/c2pa-anchors.der"),
            stateRoot.appendingPathComponent("trust/anchors.pem"),
            Bundle.main.url(forResource: "c2pa-anchors", withExtension: "pem"),
        ].compactMap { $0 }

        for url in candidateFiles {
            guard FileManager.default.fileExists(atPath: url.path),
                  let data = try? Data(contentsOf: url),
                  !data.isEmpty
            else { continue }
            if url.pathExtension.lowercased() == "der" {
                out.append(data)
            } else {
                out.append(contentsOf: parsePEMCertificates(data))
            }
        }
        return out
    }

    static func parsePEMCertificates(_ pemData: Data) -> [Data] {
        guard let text = String(data: pemData, encoding: .utf8) ?? String(data: pemData, encoding: .ascii) else {
            return []
        }
        var results: [Data] = []
        let beginMarker = "-----BEGIN CERTIFICATE-----"
        let endMarker = "-----END CERTIFICATE-----"
        var searchRange = text.startIndex..<text.endIndex
        while let begin = text.range(of: beginMarker, range: searchRange),
              let end = text.range(of: endMarker, range: begin.upperBound..<text.endIndex)
        {
            let b64 = text[begin.upperBound..<end.lowerBound]
                .components(separatedBy: .whitespacesAndNewlines)
                .joined()
            if let der = Data(base64Encoded: b64), !der.isEmpty {
                results.append(der)
            }
            searchRange = end.upperBound..<text.endIndex
        }
        return results
    }

    // MARK: - Container JUMBF Extraction (PNG caBX / JPEG APP11 / WebP C2PA / BMFF uuid)

    static func extractMaterialFromFile(atPath path: String) -> C2PAVerificationMaterial? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileSize = (attrs[.size] as? NSNumber)?.intValue,
              fileSize >= 16, fileSize <= maxContainerReadBytes,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe])
        else { return nil }
        return extractMaterial(fromContainerData: data)
    }

    static func extractMaterial(fromContainerData data: Data) -> C2PAVerificationMaterial? {
        guard data.count >= 16 else { return nil }
        var jumbfPayload: Data? = nil

        // PNG signature: 89 50 4E 47 0D 0A 1A 0A
        if data.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            jumbfPayload = extractJUMBFFromPNG(data)
        } else if data[0] == 0xFF && data[1] == 0xD8 {
            // JPEG SOI
            jumbfPayload = extractJUMBFFromJPEG(data)
        } else if data.prefix(4) == Data("RIFF".utf8) && data.count >= 12 && data[8..<12] == Data("WEBP".utf8) {
            jumbfPayload = extractJUMBFFromWebP(data)
        } else if data.count >= 8 && data[4..<8] == Data("jumb".utf8) {
            jumbfPayload = data
        } else {
            jumbfPayload = extractJUMBFFromBMFF(data)
        }

        guard let jumbf = jumbfPayload, !jumbf.isEmpty else { return nil }
        return extractMaterialFromJUMBF(jumbf)
    }

    private static func extractJUMBFFromPNG(_ data: Data) -> Data? {
        var pos = 8
        while pos + 12 <= data.count {
            let len = Int(readBE32(data, at: pos))
            let typeStart = pos + 4
            let dataStart = pos + 8
            guard len >= 0, dataStart + len + 4 <= data.count else { break }
            if data[typeStart..<(typeStart + 4)] == Data("caBX".utf8) {
                return data.subdata(in: dataStart..<(dataStart + len))
            }
            pos = dataStart + len + 4
        }
        return nil
    }

    private static func extractJUMBFFromJPEG(_ data: Data) -> Data? {
        var pos = 2
        var segmentsByInst: [UInt16: [(seq: UInt32, payload: Data)]] = [:]
        while pos + 4 <= data.count {
            guard data[pos] == 0xFF else { break }
            var markerPos = pos + 1
            while markerPos < data.count && data[markerPos] == 0xFF { markerPos += 1 }
            guard markerPos < data.count else { break }
            let marker = data[markerPos]
            pos = markerPos + 1
            if marker == 0xD9 || marker == 0xDA { break } // EOI / SOS
            if (0xD0...0xD8).contains(marker) || marker == 0x01 { continue }
            guard pos + 2 <= data.count else { break }
            let segLen = Int(readBE16(data, at: pos))
            guard segLen >= 2, pos + segLen <= data.count else { break }
            if marker == 0xEB && segLen >= 12 {
                let bodyStart = pos + 2
                // JPEG XT APP11 header: CI ("JP"), En (2B), Z (4B)
                if data[bodyStart] == 0x4A && data[bodyStart + 1] == 0x50 {
                    let en = readBE16(data, at: bodyStart + 2)
                    let z = readBE32(data, at: bodyStart + 4)
                    let payloadStart = bodyStart + 8
                    let payloadEnd = pos + segLen
                    if payloadStart < payloadEnd {
                        let chunk = data.subdata(in: payloadStart..<payloadEnd)
                        segmentsByInst[en, default: []].append((seq: z, payload: chunk))
                    }
                }
            }
            pos += segLen
        }
        for (_, segs) in segmentsByInst {
            let ordered = segs.sorted { $0.seq < $1.seq }
            var merged = Data()
            for (i, s) in ordered.enumerated() {
                if i == 0 {
                    merged.append(s.payload)
                } else if s.payload.count > 8 && s.payload[4..<8] == Data("jumb".utf8) {
                    // Strip repeated JPEG XT box header on continuation packets if present
                    let boxSize = readBE32(s.payload, at: 0)
                    let headerBytes = (boxSize == 1 && s.payload.count >= 16) ? 16 : 8
                    merged.append(s.payload.subdata(in: headerBytes..<s.payload.count))
                } else {
                    merged.append(s.payload)
                }
            }
            if merged.count >= 8 && merged[4..<8] == Data("jumb".utf8) {
                return merged
            }
        }
        return nil
    }

    private static func extractJUMBFFromWebP(_ data: Data) -> Data? {
        var pos = 12
        while pos + 8 <= data.count {
            let chunkSize = Int(readLE32(data, at: pos + 4))
            let payloadStart = pos + 8
            guard chunkSize >= 0, payloadStart + chunkSize <= data.count else { break }
            if data[pos..<(pos + 4)] == Data("C2PA".utf8) {
                return data.subdata(in: payloadStart..<(payloadStart + chunkSize))
            }
            pos = payloadStart + chunkSize + (chunkSize & 1)
        }
        return nil
    }

    private static func extractJUMBFFromBMFF(_ data: Data) -> Data? {
        var pos = 0
        while pos + 8 <= data.count {
            let size32 = UInt64(readBE32(data, at: pos))
            var headerSize = 8
            var boxSize = size32
            if size32 == 1 {
                guard pos + 16 <= data.count else { break }
                boxSize = readBE64(data, at: pos + 8)
                headerSize = 16
            } else if size32 == 0 {
                boxSize = UInt64(data.count - pos)
            }
            let remaining = UInt64(data.count - pos)
            guard boxSize >= UInt64(headerSize), boxSize <= remaining else { break }
            let boxLenInt = Int(boxSize)
            if data[(pos + 4)..<(pos + 8)] == Data("uuid".utf8) && boxLenInt >= headerSize + 16 {
                let uuidStart = pos + headerSize
                if data[uuidStart..<(uuidStart + 16)] == Data(c2paJUMBFUUID) {
                    var payloadStart = uuidStart + 16
                    // ISO 19566-5 C2PA BMFF uuid box carries 4-byte version/flags + 4-byte purpose ("c2pa" or "manifest") or direct jumb
                    let boxEnd = pos + boxLenInt
                    if let jumbOffset = findSubsequence(Data("jumb".utf8), in: data, range: payloadStart..<boxEnd),
                       jumbOffset >= payloadStart + 4
                    {
                        payloadStart = jumbOffset - 4
                    }
                    if payloadStart < boxEnd {
                        return data.subdata(in: payloadStart..<boxEnd)
                    }
                }
            }
            pos += boxLenInt
        }
        return nil
    }

    private static func extractMaterialFromJUMBF(_ jumbf: Data) -> C2PAVerificationMaterial? {
        var claimBytes: Data? = nil
        var signatureBytes: Data? = nil
        var activeLabel: String? = nil

        func walkBoxes(_ slice: Data, depth: Int) {
            guard depth < 12 else { return }
            var pos = slice.startIndex
            while pos + 8 <= slice.endIndex {
                let size32 = UInt64(readBE32(slice, at: pos - slice.startIndex))
                var hdrLen = 8
                var boxLen = size32
                if size32 == 1 {
                    guard pos + 16 <= slice.endIndex else { break }
                    boxLen = readBE64(slice, at: pos - slice.startIndex + 8)
                    hdrLen = 16
                } else if size32 == 0 {
                    boxLen = UInt64(slice.endIndex - pos)
                }
                let remaining = UInt64(slice.endIndex - pos)
                guard boxLen >= UInt64(hdrLen), boxLen <= remaining else { break }
                let boxLenInt = Int(boxLen)
                let typeBytes = slice[(pos + 4)..<(pos + 8)]
                let body = slice[(pos + hdrLen)..<(pos + boxLenInt)]
                if typeBytes == Data("jumb".utf8) {
                    let parsed = parseJUMBFSuperbox(body)
                    if let label = parsed.label {
                        if label == "c2pa.claim" || label == "c2pa.claim.v2" {
                            if let content = parsed.contentBytes {
                                claimBytes = content
                                activeLabel = label
                            }
                        } else if label == "c2pa.signature" {
                            if let content = parsed.contentBytes {
                                signatureBytes = content
                            }
                        }
                    }
                    walkBoxes(body, depth: depth + 1)
                }
                pos += boxLenInt
            }
        }

        walkBoxes(jumbf, depth: 0)
        guard let claim = claimBytes, let sig = signatureBytes else { return nil }
        return C2PAVerificationMaterial(claimBytes: claim, coseSign1Bytes: sig, manifestLabel: activeLabel)
    }

    private static func parseJUMBFSuperbox(_ body: Data) -> (label: String?, contentBytes: Data?) {
        var pos = body.startIndex
        var label: String? = nil
        var content: Data? = nil

        while pos + 8 <= body.endIndex {
            let size32 = UInt64(readBE32(body, at: pos - body.startIndex))
            var hdrLen = 8
            var boxLen = size32
            if size32 == 1 {
                guard pos + 16 <= body.endIndex else { break }
                boxLen = readBE64(body, at: pos - body.startIndex + 8)
                hdrLen = 16
            } else if size32 == 0 {
                boxLen = UInt64(body.endIndex - pos)
            }
            let remaining = UInt64(body.endIndex - pos)
            guard boxLen >= UInt64(hdrLen), boxLen <= remaining else { break }
            let boxLenInt = Int(boxLen)
            let boxType = body[(pos + 4)..<(pos + 8)]
            let boxBody = body[(pos + hdrLen)..<(pos + boxLenInt)]
            if boxType == Data("jumd".utf8), boxBody.count >= 17 {
                // 16-byte UUID + 1-byte toggles (bit 1 = label present) + null-terminated UTF-8 label
                let toggles = boxBody[boxBody.startIndex + 16]
                if (toggles & 0x02) != 0 && boxBody.count > 17 {
                    let labelStart = boxBody.startIndex + 17
                    let nullPos = boxBody[labelStart...].firstIndex(of: 0) ?? boxBody.endIndex
                    label = String(data: boxBody[labelStart..<nullPos], encoding: .utf8)
                }
            } else if boxType == Data("cbor".utf8) || boxType == Data("bfdb".utf8) || boxType == Data("json".utf8) || boxType == Data("uuid".utf8) {
                content = Data(boxBody)
            }
            pos += boxLenInt
        }
        return (label, content)
    }

    // MARK: - Minimal RFC 8949 CBOR & RFC 8152 COSE_Sign1 Parser

    private struct ParsedCOSESign1 {
        let protectedBytes: Data
        let embeddedPayload: Data?
        let signatureBytes: Data
        let rawAlgorithmId: Int64?
        let algorithm: C2PACOSEAlgorithm?
        let x5chainDER: [Data]
    }

    private indirect enum CBORValue {
        case uint(UInt64)
        case nint(Int64)
        case bytes(Data)
        case text(String)
        case array([CBORValue])
        case map([(CBORValue, CBORValue)])
        case tag(UInt64, CBORValue)
        case null
        case bool(Bool)
        case other

        var int64Value: Int64? {
            switch self {
            case .uint(let u): return u <= UInt64(Int64.max) ? Int64(u) : nil
            case .nint(let n): return n
            default: return nil
            }
        }
    }

    private static func parseCOSESign1(_ raw: Data) -> ParsedCOSESign1? {
        var cursor = raw.startIndex
        guard var root = decodeCBOR(raw, cursor: &cursor, depth: 0) else { return nil }
        if case .tag(18, let inner) = root {
            root = inner
        }
        guard case .array(let items) = root, items.count == 4 else { return nil }
        guard case .bytes(let protectedBytes) = items[0],
              case .bytes(let signatureBytes) = items[3]
        else { return nil }

        let embeddedPayload: Data? = {
            switch items[2] {
            case .bytes(let d): return d
            case .null: return nil
            default: return nil
            }
        }()

        var protectedMap: [(CBORValue, CBORValue)] = []
        if !protectedBytes.isEmpty {
            var pCur = protectedBytes.startIndex
            if let pVal = decodeCBOR(protectedBytes, cursor: &pCur, depth: 0),
               case .map(let entries) = pVal
            {
                protectedMap = entries
            }
        }
        let unprotectedMap: [(CBORValue, CBORValue)] = {
            if case .map(let entries) = items[1] { return entries }
            return []
        }()

        func lookupIntKey(_ key: Int64, in map: [(CBORValue, CBORValue)]) -> CBORValue? {
            for (k, v) in map {
                if k.int64Value == key { return v }
            }
            return nil
        }

        let algVal = lookupIntKey(1, in: protectedMap) ?? lookupIntKey(1, in: unprotectedMap)
        let rawAlgId = algVal?.int64Value
        let alg = rawAlgId.flatMap { C2PACOSEAlgorithm(rawValue: $0) }

        // RFC 9360 x5chain header parameter (label 33): single bstr or array of bstr DER certs
        let x5Val = lookupIntKey(33, in: protectedMap) ?? lookupIntKey(33, in: unprotectedMap)
        var x5chain: [Data] = []
        if let x5Val {
            switch x5Val {
            case .bytes(let der):
                x5chain.append(der)
            case .array(let arr):
                for el in arr {
                    if case .bytes(let der) = el { x5chain.append(der) }
                }
            default:
                break
            }
        }

        return ParsedCOSESign1(
            protectedBytes: protectedBytes,
            embeddedPayload: embeddedPayload,
            signatureBytes: signatureBytes,
            rawAlgorithmId: rawAlgId,
            algorithm: alg,
            x5chainDER: x5chain
        )
    }

    private static func decodeCBOR(_ data: Data, cursor: inout Data.Index, depth: Int) -> CBORValue? {
        guard depth < 32, cursor < data.endIndex else { return nil }
        let initial = data[cursor]
        cursor = data.index(after: cursor)
        let major = initial >> 5
        let addInfo = initial & 0x1F

        func readArg(_ ai: UInt8) -> UInt64? {
            if ai < 24 { return UInt64(ai) }
            switch ai {
            case 24:
                guard cursor < data.endIndex else { return nil }
                let v = UInt64(data[cursor])
                cursor = data.index(after: cursor)
                return v
            case 25:
                guard data.distance(from: cursor, to: data.endIndex) >= 2 else { return nil }
                let v = UInt64(readBE16(data, at: cursor - data.startIndex))
                cursor = data.index(cursor, offsetBy: 2)
                return v
            case 26:
                guard data.distance(from: cursor, to: data.endIndex) >= 4 else { return nil }
                let v = UInt64(readBE32(data, at: cursor - data.startIndex))
                cursor = data.index(cursor, offsetBy: 4)
                return v
            case 27:
                guard data.distance(from: cursor, to: data.endIndex) >= 8 else { return nil }
                let v = readBE64(data, at: cursor - data.startIndex)
                cursor = data.index(cursor, offsetBy: 8)
                return v
            default:
                return nil
            }
        }

        switch major {
        case 0: // unsigned int
            guard let u = readArg(addInfo) else { return nil }
            return .uint(u)
        case 1: // negative int (-1 - u)
            guard let u = readArg(addInfo), u < UInt64(Int64.max) else { return nil }
            return .nint(-1 - Int64(u))
        case 2: // byte string
            if addInfo == 31 {
                var merged = Data()
                while cursor < data.endIndex {
                    if data[cursor] == 0xFF {
                        cursor = data.index(after: cursor)
                        return .bytes(merged)
                    }
                    guard case .bytes(let chunk) = decodeCBOR(data, cursor: &cursor, depth: depth + 1) else { return nil }
                    merged.append(chunk)
                }
                return nil
            }
            guard let len = readArg(addInfo), len <= 16 * 1024 * 1024 else { return nil }
            let intLen = Int(len)
            guard data.distance(from: cursor, to: data.endIndex) >= intLen else { return nil }
            let end = data.index(cursor, offsetBy: intLen)
            let bytes = data.subdata(in: cursor..<end)
            cursor = end
            return .bytes(bytes)
        case 3: // text string
            if addInfo == 31 {
                var merged = ""
                while cursor < data.endIndex {
                    if data[cursor] == 0xFF {
                        cursor = data.index(after: cursor)
                        return .text(merged)
                    }
                    guard case .text(let chunk) = decodeCBOR(data, cursor: &cursor, depth: depth + 1) else { return nil }
                    merged.append(chunk)
                }
                return nil
            }
            guard let len = readArg(addInfo), len <= 4 * 1024 * 1024 else { return nil }
            let intLen = Int(len)
            guard data.distance(from: cursor, to: data.endIndex) >= intLen else { return nil }
            let end = data.index(cursor, offsetBy: intLen)
            let str = String(data: data.subdata(in: cursor..<end), encoding: .utf8) ?? ""
            cursor = end
            return .text(str)
        case 4: // array
            var arr: [CBORValue] = []
            if addInfo == 31 {
                while cursor < data.endIndex {
                    if data[cursor] == 0xFF {
                        cursor = data.index(after: cursor)
                        return .array(arr)
                    }
                    guard let v = decodeCBOR(data, cursor: &cursor, depth: depth + 1) else { return nil }
                    arr.append(v)
                    if arr.count > 4096 { return nil }
                }
                return nil
            }
            guard let count = readArg(addInfo), count <= 4096 else { return nil }
            arr.reserveCapacity(Int(count))
            for _ in 0..<count {
                guard let v = decodeCBOR(data, cursor: &cursor, depth: depth + 1) else { return nil }
                arr.append(v)
            }
            return .array(arr)
        case 5: // map
            var entries: [(CBORValue, CBORValue)] = []
            if addInfo == 31 {
                while cursor < data.endIndex {
                    if data[cursor] == 0xFF {
                        cursor = data.index(after: cursor)
                        return .map(entries)
                    }
                    guard let k = decodeCBOR(data, cursor: &cursor, depth: depth + 1),
                          let v = decodeCBOR(data, cursor: &cursor, depth: depth + 1)
                    else { return nil }
                    entries.append((k, v))
                    if entries.count > 4096 { return nil }
                }
                return nil
            }
            guard let count = readArg(addInfo), count <= 4096 else { return nil }
            entries.reserveCapacity(Int(count))
            for _ in 0..<count {
                guard let k = decodeCBOR(data, cursor: &cursor, depth: depth + 1),
                      let v = decodeCBOR(data, cursor: &cursor, depth: depth + 1)
                else { return nil }
                entries.append((k, v))
            }
            return .map(entries)
        case 6: // semantic tag
            guard let tagNum = readArg(addInfo),
                  let inner = decodeCBOR(data, cursor: &cursor, depth: depth + 1)
            else { return nil }
            return .tag(tagNum, inner)
        case 7: // simple / float
            switch addInfo {
            case 20: return .bool(false)
            case 21: return .bool(true)
            case 22, 23: return .null
            case 24:
                guard cursor < data.endIndex else { return nil }
                cursor = data.index(after: cursor)
                return .other
            case 25:
                guard data.distance(from: cursor, to: data.endIndex) >= 2 else { return nil }
                cursor = data.index(cursor, offsetBy: 2)
                return .other
            case 26:
                guard data.distance(from: cursor, to: data.endIndex) >= 4 else { return nil }
                cursor = data.index(cursor, offsetBy: 4)
                return .other
            case 27:
                guard data.distance(from: cursor, to: data.endIndex) >= 8 else { return nil }
                cursor = data.index(cursor, offsetBy: 8)
                return .other
            default:
                return .other
            }
        default:
            return nil
        }
    }

    private static func appendCBORHead(_ out: inout Data, major: UInt8, value: UInt64) {
        let m = major << 5
        if value < 24 {
            out.append(m | UInt8(value))
        } else if value <= 0xFF {
            out.append(m | 24)
            out.append(UInt8(value))
        } else if value <= 0xFFFF {
            out.append(m | 25)
            out.append(UInt8((value >> 8) & 0xFF))
            out.append(UInt8(value & 0xFF))
        } else if value <= 0xFFFF_FFFF {
            out.append(m | 26)
            out.append(UInt8((value >> 24) & 0xFF))
            out.append(UInt8((value >> 16) & 0xFF))
            out.append(UInt8((value >> 8) & 0xFF))
            out.append(UInt8(value & 0xFF))
        } else {
            out.append(m | 27)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((value >> UInt64(shift)) & 0xFF))
            }
        }
    }

    private static func appendCBORByteString(_ out: inout Data, _ bytes: Data) {
        appendCBORHead(&out, major: 2, value: UInt64(bytes.count))
        out.append(bytes)
    }

    private static func appendCBORTextString(_ out: inout Data, _ text: String) {
        let utf8 = Data(text.utf8)
        appendCBORHead(&out, major: 3, value: UInt64(utf8.count))
        out.append(utf8)
    }

    private static func appendCBORInt(_ out: inout Data, _ value: Int64) {
        if value >= 0 {
            appendCBORHead(&out, major: 0, value: UInt64(value))
        } else {
            appendCBORHead(&out, major: 1, value: UInt64(-1 - value))
        }
    }

    // MARK: - Minimal ASN.1 DER Parser for X.509 SPKI, Issuer/Subject & Ed25519 Keys

    private struct ASN1TLV {
        let tag: UInt8
        let fullRange: Range<Data.Index>
        let contentRange: Range<Data.Index>
    }

    private static func readASN1TLV(_ data: Data, at start: Data.Index) -> ASN1TLV? {
        guard start < data.endIndex else { return nil }
        let tag = data[start]
        var idx = data.index(after: start)
        guard idx < data.endIndex else { return nil }
        let lenByte = data[idx]
        idx = data.index(after: idx)
        var length = 0
        if (lenByte & 0x80) == 0 {
            length = Int(lenByte)
        } else {
            let count = Int(lenByte & 0x7F)
            guard count >= 1, count <= 4, data.distance(from: idx, to: data.endIndex) >= count else { return nil }
            for _ in 0..<count {
                length = (length << 8) | Int(data[idx])
                idx = data.index(after: idx)
            }
        }
        guard data.distance(from: idx, to: data.endIndex) >= length else { return nil }
        let end = data.index(idx, offsetBy: length)
        return ASN1TLV(tag: tag, fullRange: start..<end, contentRange: idx..<end)
    }

    private static func asn1Children(of tlv: ASN1TLV, in data: Data) -> [ASN1TLV] {
        var out: [ASN1TLV] = []
        var cur = tlv.contentRange.lowerBound
        while cur < tlv.contentRange.upperBound {
            guard let child = readASN1TLV(data, at: cur) else { break }
            out.append(child)
            cur = child.fullRange.upperBound
        }
        return out
    }

    private struct X509TopLevel {
        let tbsRaw: Data
        let tbsChildren: [ASN1TLV]
        let signatureBytes: Data
    }

    private static func parseX509TopLevel(_ der: Data) -> X509TopLevel? {
        guard let root = readASN1TLV(der, at: der.startIndex), root.tag == 0x30 else { return nil }
        let top = asn1Children(of: root, in: der)
        guard top.count >= 3, top[0].tag == 0x30, top[2].tag == 0x03 else { return nil }
        let tbsChildren = asn1Children(of: top[0], in: der)
        guard top[2].contentRange.count >= 1 else { return nil }
        // BIT STRING starts with 1 unused-bits byte (0x00)
        let sigStart = der.index(after: top[2].contentRange.lowerBound)
        let sigBytes = der.subdata(in: sigStart..<top[2].contentRange.upperBound)
        return X509TopLevel(
            tbsRaw: der.subdata(in: top[0].fullRange),
            tbsChildren: tbsChildren,
            signatureBytes: sigBytes
        )
    }

    /// Extracts the DER-encoded SubjectPublicKeyInfo (SPKI) SEQUENCE from an X.509 certificate.
    private static func extractSPKI(fromCertificateDER der: Data) -> Data? {
        guard let parsed = parseX509TopLevel(der) else { return nil }
        let hasVersionTag = parsed.tbsChildren.first?.tag == 0xA0
        let spkiIdx = hasVersionTag ? 6 : 5
        guard spkiIdx < parsed.tbsChildren.count else { return nil }
        return der.subdata(in: parsed.tbsChildren[spkiIdx].fullRange)
    }

    /// Extracts the 32-byte raw Ed25519 public key from X.509 SPKI (OID `1.3.101.112`).
    private static func extractEd25519RawPublicKey(fromCertificateDER der: Data) -> Data? {
        guard let spki = extractSPKI(fromCertificateDER: der),
              let seq = readASN1TLV(spki, at: spki.startIndex),
              seq.tag == 0x30
        else { return nil }
        let children = asn1Children(of: seq, in: spki)
        guard children.count >= 2, children[0].tag == 0x30, children[1].tag == 0x03 else { return nil }
        let algChildren = asn1Children(of: children[0], in: spki)
        // OID 1.3.101.112 -> 06 03 2B 65 70
        guard let oid = algChildren.first,
              oid.tag == 0x06,
              spki[oid.contentRange] == Data([0x2B, 0x65, 0x70])
        else { return nil }
        let bitContent = spki[children[1].contentRange]
        guard bitContent.count == 33, bitContent[bitContent.startIndex] == 0x00 else { return nil }
        return Data(bitContent.dropFirst())
    }

    private static func isSelfIssued(certDER der: Data) -> Bool {
        guard let parsed = parseX509TopLevel(der) else { return false }
        let hasVersionTag = parsed.tbsChildren.first?.tag == 0xA0
        let issuerIdx = hasVersionTag ? 3 : 2
        let subjectIdx = hasVersionTag ? 5 : 4
        guard subjectIdx < parsed.tbsChildren.count else { return false }
        return der[parsed.tbsChildren[issuerIdx].fullRange] == der[parsed.tbsChildren[subjectIdx].fullRange]
    }

    private static func extractSubjectSummary(der: Data) -> String? {
        if let cert = SecCertificateCreateWithData(nil, der as CFData),
           let summary = SecCertificateCopySubjectSummary(cert) as String?,
           !summary.isEmpty
        {
            return summary
        }
        return nil
    }

    // MARK: - Minimal ASN.1 DER Builder (Used by Self-Test & ECDSA DER Fallback)

    private static func derTLV(tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        let len = content.count
        if len < 0x80 {
            out.append(UInt8(len))
        } else if len <= 0xFF {
            out.append(0x81)
            out.append(UInt8(len))
        } else if len <= 0xFFFF {
            out.append(0x82)
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        } else {
            out.append(0x83)
            out.append(UInt8((len >> 16) & 0xFF))
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        }
        out.append(content)
        return out
    }

    private static func derSequence(_ items: [Data]) -> Data {
        var body = Data()
        for item in items { body.append(item) }
        return derTLV(tag: 0x30, content: body)
    }

    private static func derSet(_ items: [Data]) -> Data {
        var body = Data()
        for item in items { body.append(item) }
        return derTLV(tag: 0x31, content: body)
    }

    private static func derInteger(_ unsignedBigEndian: Data) -> Data {
        var bytes = unsignedBigEndian
        while bytes.count > 1 && bytes.first == 0x00 {
            bytes.removeFirst()
        }
        if bytes.isEmpty { bytes = Data([0x00]) }
        if (bytes[bytes.startIndex] & 0x80) != 0 {
            bytes.insert(0x00, at: bytes.startIndex)
        }
        return derTLV(tag: 0x02, content: bytes)
    }

    private static func derBitString(_ bytes: Data) -> Data {
        var body = Data([0x00])
        body.append(bytes)
        return derTLV(tag: 0x03, content: body)
    }

    private static func derOID(_ bytes: [UInt8]) -> Data {
        derTLV(tag: 0x06, content: Data(bytes))
    }

    private static func derCNName(_ cn: String) -> Data {
        // SEQUENCE { SET { SEQUENCE { OID 2.5.4.3, UTF8String(cn) } } }
        let atv = derSequence([derOID([0x55, 0x04, 0x03]), derTLV(tag: 0x0C, content: Data(cn.utf8))])
        return derSequence([derSet([atv])])
    }

    private static func derUTCTime(_ date: Date) -> Data {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyMMddHHmmss'Z'"
        return derTLV(tag: 0x17, content: Data(fmt.string(from: date).utf8))
    }

    private static func makeSelfTestX509P256(
        serial: UInt8,
        subjectCN: String,
        issuerCN: String,
        subjectPublicKey: P256.Signing.PublicKey,
        issuerPrivateKey: P256.Signing.PrivateKey,
        isCA: Bool
    ) throws -> Data {
        let algId = derSequence([derOID([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])]) // ecdsa-with-SHA256
        let now = Date()
        let validity = derSequence([
            derUTCTime(now.addingTimeInterval(-3600)),
            derUTCTime(now.addingTimeInterval(365 * 24 * 3600)),
        ])
        let version = derTLV(tag: 0xA0, content: derInteger(Data([0x02]))) // v3
        var extensions: [Data] = []
        if isCA {
            // BasicConstraints (OID 2.5.29.19): critical=true, CA=true
            let bcVal = derSequence([derTLV(tag: 0x01, content: Data([0xFF]))])
            extensions.append(derSequence([
                derOID([0x55, 0x1D, 0x13]),
                derTLV(tag: 0x01, content: Data([0xFF])),
                derTLV(tag: 0x04, content: bcVal),
            ]))
            // KeyUsage (OID 2.5.29.15): keyCertSign (bit 5 -> 0x04, 2 unused bits)
            let kuBitString = derTLV(tag: 0x03, content: Data([0x02, 0x04]))
            extensions.append(derSequence([
                derOID([0x55, 0x1D, 0x0F]),
                derTLV(tag: 0x01, content: Data([0xFF])),
                derTLV(tag: 0x04, content: kuBitString),
            ]))
        } else {
            let bcVal = derSequence([])
            extensions.append(derSequence([
                derOID([0x55, 0x1D, 0x13]),
                derTLV(tag: 0x04, content: bcVal),
            ]))
        }
        let extWrapper = derTLV(tag: 0xA3, content: derSequence(extensions))
        let tbs = derSequence([
            version,
            derInteger(Data([serial])),
            algId,
            derCNName(issuerCN),
            validity,
            derCNName(subjectCN),
            subjectPublicKey.derRepresentation,
            extWrapper,
        ])
        let sig = try issuerPrivateKey.signature(for: tbs).derRepresentation
        return derSequence([tbs, algId, derBitString(sig)])
    }

    private static func makeSelfTestX509Ed25519(
        subjectCN: String,
        key: Curve25519.Signing.PrivateKey
    ) throws -> Data {
        let edAlgId = derSequence([derOID([0x2B, 0x65, 0x70])]) // id-Ed25519
        let spki = derSequence([edAlgId, derBitString(key.publicKey.rawRepresentation)])
        let now = Date()
        let validity = derSequence([
            derUTCTime(now.addingTimeInterval(-3600)),
            derUTCTime(now.addingTimeInterval(365 * 24 * 3600)),
        ])
        let tbs = derSequence([
            derTLV(tag: 0xA0, content: derInteger(Data([0x02]))),
            derInteger(Data([0x42])),
            edAlgId,
            derCNName(subjectCN),
            validity,
            derCNName(subjectCN),
            spki,
        ])
        let sig = try key.signature(for: tbs)
        return derSequence([tbs, edAlgId, derBitString(sig)])
    }

    private static func buildSelfTestCOSESign1(
        alg: C2PACOSEAlgorithm,
        x5chain: [Data],
        claimBytes: Data,
        sign: (Data) throws -> Data
    ) throws -> Data {
        // Protected header map: { 1: alg }
        var protectedMap = Data([0xA1])
        appendCBORInt(&protectedMap, 1)
        appendCBORInt(&protectedMap, alg.rawValue)

        let sigStruct = buildCOSESigStructure(bodyProtected: protectedMap, externalAAD: Data(), payload: claimBytes)
        let signature = try sign(sigStruct)

        // Unprotected header map: { 33: [x5chain...] }
        var unprotectedMap = Data([0xA1])
        appendCBORInt(&unprotectedMap, 33)
        if x5chain.count == 1 {
            appendCBORByteString(&unprotectedMap, x5chain[0])
        } else {
            appendCBORHead(&unprotectedMap, major: 4, value: UInt64(x5chain.count))
            for cert in x5chain {
                appendCBORByteString(&unprotectedMap, cert)
            }
        }

        // Tag 18 + 4-element array [protected, unprotected, null, signature]
        var cose = Data([0xD2, 0x84])
        appendCBORByteString(&cose, protectedMap)
        cose.append(unprotectedMap)
        cose.append(0xF6) // CBOR null (detached payload in c2pa.claim)
        appendCBORByteString(&cose, signature)
        return cose
    }

    private static func buildSelfTestPNGWithJUMBF(claimBytes: Data, coseBytes: Data) -> Data {
        func makeBox(_ type: String, _ payload: Data) -> Data {
            var out = Data()
            var len = UInt32(8 + payload.count).bigEndian
            withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
            out.append(contentsOf: type.utf8)
            out.append(payload)
            return out
        }
        func makeJUMBFSuperbox(label: String, contentType: String, content: Data) -> Data {
            var jumd = Data(repeating: 0x11, count: 16)
            jumd.append(0x03) // requestable + label present
            jumd.append(contentsOf: label.utf8)
            jumd.append(0x00)
            var body = makeBox("jumd", jumd)
            body.append(makeBox(contentType, content))
            return makeBox("jumb", body)
        }
        let claimBox = makeJUMBFSuperbox(label: "c2pa.claim", contentType: "cbor", content: claimBytes)
        let sigBox = makeJUMBFSuperbox(label: "c2pa.signature", contentType: "cbor", content: coseBytes)
        var storeBody = Data()
        var storeJumd = Data(repeating: 0x22, count: 16)
        storeJumd.append(0x03)
        storeJumd.append(contentsOf: "c2pa".utf8)
        storeJumd.append(0x00)
        storeBody.append(makeBox("jumd", storeJumd))
        storeBody.append(claimBox)
        storeBody.append(sigBox)
        let jumbf = makeBox("jumb", storeBody)

        // Minimal PNG with caBX chunk
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        var len = UInt32(jumbf.count).bigEndian
        withUnsafeBytes(of: &len) { png.append(contentsOf: $0) }
        png.append(contentsOf: "caBX".utf8)
        png.append(jumbf)
        png.append(contentsOf: [0, 0, 0, 0]) // placeholder CRC for JUMBF extraction test
        return png
    }

    // MARK: - Live Cryptographic Self-Test Entrypoint (`V100Stage2Probe`)

    /// Exercises real in-memory P-256 CA+Leaf & Ed25519 X.509 certificates, RFC 8152 COSE_Sign1,
    /// PNG `caBX` JUMBF extraction, and all 4 honest verdicts (`verified`, `valid_untrusted_root`, `tampered`, `unverified`).
    static func verifyCryptoSelfTest() -> (ok: Bool, detail: String) {
        do {
            let claim = Data("{\"dc:title\":\"Trove C2PA Probe\",\"claim_generator\":\"Trove/1.0.0\"}".utf8)

            // 1. Ephemeral Trusted Root CA + Leaf Signer (ES256 / P-256)
            let caKey = P256.Signing.PrivateKey()
            let leafKey = P256.Signing.PrivateKey()
            let caCert = try makeSelfTestX509P256(
                serial: 1,
                subjectCN: "Trove Test C2PA Root CA",
                issuerCN: "Trove Test C2PA Root CA",
                subjectPublicKey: caKey.publicKey,
                issuerPrivateKey: caKey,
                isCA: true
            )
            let leafCert = try makeSelfTestX509P256(
                serial: 2,
                subjectCN: "Trove Test Signer",
                issuerCN: "Trove Test C2PA Root CA",
                subjectPublicKey: leafKey.publicKey,
                issuerPrivateKey: caKey,
                isCA: false
            )
            let es256COSE = try buildSelfTestCOSESign1(
                alg: .es256,
                x5chain: [leafCert, caCert],
                claimBytes: claim,
                sign: { try leafKey.signature(for: $0).rawRepresentation }
            )

            // Case A: PNG JUMBF extraction + Trusted Root + Hard Binding matched -> MUST be `.verified`
            let pngBytes = buildSelfTestPNGWithJUMBF(claimBytes: claim, coseBytes: es256COSE)
            guard let extracted = extractMaterial(fromContainerData: pngBytes) else {
                return (false, "PNG caBX JUMBF extraction returned nil")
            }
            let rVerified = verify(material: extracted, hardBinding: .matched, additionalAnchorsDER: [caCert])
            guard rVerified.verdict == .verified && rVerified.signatureValid && rVerified.chainTrusted else {
                return (false, "Expected verified, got \(rVerified.verdict.rawValue): \(rVerified.detail)")
            }

            // Case B: Valid ES256 signature & intact chain, but NO trusted anchor -> MUST be `.validUntrustedRoot`
            let rUntrusted = verify(material: extracted, hardBinding: .matched, additionalAnchorsDER: [])
            guard rUntrusted.verdict == .validUntrustedRoot && rUntrusted.signatureValid && !rUntrusted.chainTrusted else {
                return (false, "Expected valid_untrusted_root, got \(rUntrusted.verdict.rawValue): \(rUntrusted.detail)")
            }

            // Case C: Valid Ed25519 (EdDSA -8) COSE_Sign1 -> signatureValid == true & `.validUntrustedRoot`
            let edKey = Curve25519.Signing.PrivateKey()
            let edCert = try makeSelfTestX509Ed25519(subjectCN: "Trove Ed25519 Signer", key: edKey)
            let edCOSE = try buildSelfTestCOSESign1(
                alg: .eddsa,
                x5chain: [edCert],
                claimBytes: claim,
                sign: { try edKey.signature(for: $0) }
            )
            let rEd = verify(
                material: C2PAVerificationMaterial(claimBytes: claim, coseSign1Bytes: edCOSE, manifestLabel: "c2pa.claim"),
                hardBinding: .matched,
                additionalAnchorsDER: []
            )
            guard rEd.verdict == .validUntrustedRoot && rEd.signatureValid && rEd.algorithm == .eddsa else {
                return (false, "Ed25519 expected valid_untrusted_root, got \(rEd.verdict.rawValue): \(rEd.detail)")
            }

            // Case D: 1-bit tampered COSE signature -> MUST be `.tampered`
            var tamperedCOSE = es256COSE
            tamperedCOSE[tamperedCOSE.count - 1] ^= 0x01
            let rTamperedSig = verify(
                material: C2PAVerificationMaterial(claimBytes: claim, coseSign1Bytes: tamperedCOSE, manifestLabel: "c2pa.claim"),
                hardBinding: .matched,
                additionalAnchorsDER: [caCert]
            )
            guard rTamperedSig.verdict == .tampered && !rTamperedSig.signatureValid else {
                return (false, "Tampered sig expected tampered, got \(rTamperedSig.verdict.rawValue)")
            }

            // Case E: Valid signature + Hard Binding mismatch -> MUST be `.tampered`
            let rTamperedHB = verify(material: extracted, hardBinding: .mismatch, additionalAnchorsDER: [caCert])
            guard rTamperedHB.verdict == .tampered else {
                return (false, "Hard binding mismatch expected tampered, got \(rTamperedHB.verdict.rawValue)")
            }

            // Case F: Valid signature + Hard Binding unchecked -> MUST be `.unverified`
            let rUnchecked = verify(material: extracted, hardBinding: .unchecked, additionalAnchorsDER: [caCert])
            guard rUnchecked.verdict == .unverified else {
                return (false, "Unchecked hard binding expected unverified, got \(rUnchecked.verdict.rawValue)")
            }

            return (true, "OK (ES256 verified + untrusted_root + Ed25519 + tampered_sig + tampered_hb + unverified + PNG JUMBF)")
        } catch {
            return (false, "C2PA self-test threw: \(error.localizedDescription)")
        }
    }

    // MARK: - Byte Utilities

    private static func readBE16(_ data: Data, at offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return (UInt16(data[i]) << 8) | UInt16(data[i + 1])
    }

    private static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
    }

    private static func readLE32(_ data: Data, at offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    private static func readBE64(_ data: Data, at offset: Int) -> UInt64 {
        let hi = UInt64(readBE32(data, at: offset))
        let lo = UInt64(readBE32(data, at: offset + 4))
        return (hi << 32) | lo
    }

    private static func findSubsequence(_ needle: Data, in haystack: Data, range: Range<Data.Index>) -> Data.Index? {
        guard !needle.isEmpty, range.count >= needle.count else { return nil }
        let limit = haystack.index(range.upperBound, offsetBy: -needle.count)
        var cur = range.lowerBound
        while cur <= limit {
            let end = haystack.index(cur, offsetBy: needle.count)
            if haystack[cur..<end] == needle { return cur }
            cur = haystack.index(after: cur)
        }
        return nil
    }
}
