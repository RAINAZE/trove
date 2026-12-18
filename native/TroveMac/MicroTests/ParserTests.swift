import Compression
import Foundation

// MARK: - Helper: Minimal Valid / Malicious ZIP Builder for Pure-Swift Tests

private func appendLE16(_ data: inout Data, _ value: UInt16) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
}

private func appendLE32(_ data: inout Data, _ value: UInt32) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 24) & 0xFF))
}

private struct SyntheticZipEntry {
    let name: String
    let payload: Data
    let crcOverride: UInt32?
    let externalAttrs: UInt32

    init(name: String, payload: Data, crcOverride: UInt32? = nil, externalAttrs: UInt32 = 0) {
        self.name = name
        self.payload = payload
        self.crcOverride = crcOverride
        self.externalAttrs = externalAttrs
    }
}

private func buildSyntheticZip(_ entries: [SyntheticZipEntry]) -> Data {
    var out = Data()
    var centralDir = Data()

    for entry in entries {
        let nameData = Data(entry.name.utf8)
        let localOffset = UInt32(out.count)
        let crc = entry.crcOverride ?? ZipEmbeddedDecoder.computeCRC32(entry.payload)
        let size = UInt32(entry.payload.count)

        // Local File Header (PK\x03\x04)
        appendLE32(&out, 0x0403_4B50)
        appendLE16(&out, 20) // version needed
        appendLE16(&out, 0x0800) // UTF-8 flag
        appendLE16(&out, 0) // method = STORE
        appendLE16(&out, 0) // mod time
        appendLE16(&out, 0) // mod date
        appendLE32(&out, crc)
        appendLE32(&out, size)
        appendLE32(&out, size)
        appendLE16(&out, UInt16(nameData.count))
        appendLE16(&out, 0) // extra len
        out.append(nameData)
        out.append(entry.payload)

        // Central Directory Header (PK\x01\x02)
        appendLE32(&centralDir, 0x0201_4B50)
        appendLE16(&centralDir, 0x031E) // Unix creator (3) + v3.0
        appendLE16(&centralDir, 20)
        appendLE16(&centralDir, 0x0800)
        appendLE16(&centralDir, 0) // STORE
        appendLE16(&centralDir, 0)
        appendLE16(&centralDir, 0)
        appendLE32(&centralDir, crc)
        appendLE32(&centralDir, size)
        appendLE32(&centralDir, size)
        appendLE16(&centralDir, UInt16(nameData.count))
        appendLE16(&centralDir, 0)
        appendLE16(&centralDir, 0)
        appendLE16(&centralDir, 0)
        appendLE16(&centralDir, 0)
        appendLE32(&centralDir, entry.externalAttrs)
        appendLE32(&centralDir, localOffset)
        centralDir.append(nameData)
    }

    let cdOffset = UInt32(out.count)
    out.append(centralDir)

    // EOCD (PK\x05\x06)
    appendLE32(&out, 0x0605_4B50)
    appendLE16(&out, 0)
    appendLE16(&out, 0)
    appendLE16(&out, UInt16(entries.count))
    appendLE16(&out, UInt16(entries.count))
    appendLE32(&out, UInt32(centralDir.count))
    appendLE32(&out, cdOffset)
    appendLE16(&out, 0)
    return out
}

// MARK: - Entry Point

@main
enum ParserMicroTests {
    static func main() {
        let runner = MicroTestRunner(suite: "parsers")

        // MARK: - 1. SVGSanitizer Tests

runner.test("svg_valid_passthrough_and_xss_stripping") {
    let dirtySVG = """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100" onload="alert(1)">
      <script>alert('xss')</script>
      <foreignObject width="100" height="100"><body xmlns="http://www.w3.org/1999/xhtml"><img src="x" onerror="alert(2)"/></body></foreignObject>
      <a href="javascript:alert(3)"><rect x="10" y="10" width="80" height="80" fill="#ff5500" onclick="evil()"/></a>
    </svg>
    """
    guard let cleaned = SVGSanitizer.sanitize(Data(dirtySVG.utf8)),
          let text = String(data: cleaned, encoding: .utf8)
    else {
        throw MicroAssertionError(message: "SVGSanitizer returned nil on sanitizable SVG", file: #filePath, line: #line)
    }
    let lower = text.lowercased()
    try expect(lower.contains("<rect"), "safe <rect> geometry must be preserved")
    try expect(!lower.contains("<script"), "<script> must be stripped")
    try expect(!lower.contains("foreignobject"), "<foreignObject> must be stripped")
    try expect(!lower.contains("onload"), "onload handler must be stripped")
    try expect(!lower.contains("onclick"), "onclick handler must be stripped")
    try expect(!lower.contains("javascript:"), "javascript: URI must be stripped")
}

runner.test("svg_malformed_empty_oversize_and_depth_bomb_rejected") {
    try expect(SVGSanitizer.sanitize(Data()) == nil, "empty data rejected")
    try expect(SVGSanitizer.sanitize(Data("not svg at all".utf8)) == nil, "non-SVG rejected")

    // Oversize input guard
    let small = Data("<svg xmlns=\"http://www.w3.org/2000/svg\"><rect width=\"1\" height=\"1\"/></svg>".utf8)
    try expect(SVGSanitizer.sanitize(small, maxBytes: 16) == nil, "input exceeding maxBytes must fail closed")

    // Deep nesting bomb (> maxElementDepth = 256)
    var deep = "<svg xmlns=\"http://www.w3.org/2000/svg\">"
    for _ in 0..<300 { deep += "<g>" }
    deep += "<rect width=\"1\" height=\"1\"/>"
    for _ in 0..<300 { deep += "</g>" }
    deep += "</svg>"
    try expect(SVGSanitizer.sanitize(Data(deep.utf8)) == nil, "element depth > 256 must fail closed")
}

// MARK: - 2. C2PACryptoVerifier Tests

runner.test("c2pa_crypto_self_test_and_malformed_fail_closed") {
    let selfTest = C2PACryptoVerifier.verifyCryptoSelfTest()
    try expect(selfTest.ok, "C2PACryptoVerifier.verifyCryptoSelfTest failed: \(selfTest.detail)")

    // Garbage / truncated container inputs must fail closed (nil material, no crash)
    let samples: [Data] = [
        Data(),
        Data([0x00, 0x01, 0x02, 0x03]),
        Data("jumb\0\0\0\0invalid".utf8),
        Data(repeating: 0xFF, count: 256),
    ]
    for sample in samples {
        try expect(C2PACryptoVerifier.extractMaterial(fromContainerData: sample) == nil, "malformed container must return nil")
    }
    try expect(C2PACryptoVerifier.parsePEMCertificates(Data("not a pem".utf8)).isEmpty, "invalid PEM returns empty")
    try expectEqual(C2PAHardBindingState.parse(nil), .unchecked)
    try expectEqual(C2PAHardBindingState.parse("matched"), .matched)
    try expectEqual(C2PAHardBindingState.parse("tampered"), .mismatch)
}

// MARK: - 3. Woff2FontDecoder Tests

runner.test("woff2_roundtrip_and_malformed_edge_cases") {
    let selfTest = Woff2FontDecoder.verifyRoundTripSelfTest()
    try expect(selfTest.ok, "Woff2FontDecoder.verifyRoundTripSelfTest failed: \(selfTest.detail)")

    // Malformed / truncated / bad-magic WOFF2 & WOFF1 payloads must return nil
    try expect(!Woff2FontDecoder.isWoff2(Data()))
    try expect(!Woff2FontDecoder.isWoff2(Data("wOF2short".utf8)))
    try expect(Woff2FontDecoder.decodeWOFF2(Data()) == nil)
    try expect(Woff2FontDecoder.decodeWOFF2(Data(repeating: 0, count: 64)) == nil)

    // Header with "wOF2" magic but reserved != 0 and numTables == 0
    var badWoff2 = Data(count: 64)
    badWoff2[0] = 0x77; badWoff2[1] = 0x4F; badWoff2[2] = 0x46; badWoff2[3] = 0x32 // wOF2
    try expect(Woff2FontDecoder.isWoff2(badWoff2))
    try expect(Woff2FontDecoder.decodeWOFF2(badWoff2) == nil, "zero-table WOFF2 must fail closed")

    // Truncated WOFF1 must return nil via built-in pure-Swift decodeWOFF1 (no MediaImageDecoder dependency)
    var badWoff1 = Data(count: 48)
    badWoff1[0] = 0x77; badWoff1[1] = 0x4F; badWoff1[2] = 0x46; badWoff1[3] = 0x46 // wOFF
    try expect(Woff2FontDecoder.decodeToSFNTIfNeeded(badWoff1) == nil, "malformed WOFF1 must return nil")

    // Non-WOFF SFNT bytes pass through untouched
    let rawSFNT = Data([0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x10])
    try expectEqual(Woff2FontDecoder.decodeToSFNTIfNeeded(rawSFNT), rawSFNT)

    // Injected `isDataless` closure blocks file reads without touching disk
    let fakeURL = URL(fileURLWithPath: "/nonexistent/cloud_font.woff2")
    var hookCalled = false
    let res = Woff2FontDecoder.createFontDescriptors(fromURL: fakeURL) { path in
        hookCalled = (path == fakeURL.path)
        return true
    }
    try expect(hookCalled, "injected isDataless closure must be invoked")
    try expect(res == nil, "dataless font must return nil")
}

// MARK: - 4. ZipEmbeddedDecoder Tests

runner.test("zip_valid_roundtrip_crc_and_security_hardening") {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("trove-micro-zip-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    // 4a. Clean valid archive roundtrip + ZipArchiveReader
    let payload = Data("Hello Trove pure-Swift ZIP micro-test!".utf8)
    let cleanZip = buildSyntheticZip([
        SyntheticZipEntry(name: "docs/readme.txt", payload: payload),
        SyntheticZipEntry(name: "images/cover.png", payload: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])),
    ])
    let cleanURL = tmpDir.appendingPathComponent("clean.zip")
    try cleanZip.write(to: cleanURL)

    try expect(ZipEmbeddedDecoder.hasZipMagic(url: cleanURL))
    let entries = ZipEmbeddedDecoder.listEntries(atPath: cleanURL.path)
    try expectEqual(entries.count, 2, "clean ZIP has 2 entries")
    let extracted = ZipEmbeddedDecoder.extractEntryData(atPath: cleanURL.path, entryName: "docs/readme.txt")
    try expectEqual(extracted, payload, "extracted payload matches exact bytes")

    let reader = try ZipArchiveReader(url: cleanURL)
    try expectEqual(reader.entries.count, 2)
    try expectEqual(try reader.extract(named: "docs/readme.txt", maxBytes: 4096), payload)

    // 4b. Injected `isDataless` closure throws `.datalessCloudFile`
    do {
        _ = try ZipArchiveReader(url: cleanURL, isDataless: { _ in true })
        throw MicroAssertionError(message: "Expected ZipDecoderError.datalessCloudFile", file: #filePath, line: #line)
    } catch ZipDecoderError.datalessCloudFile {
        // expected
    }

    // 4c. Zip-slip (`../escape.txt`) & absolute path (`/etc/passwd`) rejected fail-closed
    let slipZip = buildSyntheticZip([
        SyntheticZipEntry(name: "../escape.txt", payload: Data("pwn".utf8)),
        SyntheticZipEntry(name: "/etc/passwd", payload: Data("root".utf8)),
    ])
    let slipURL = tmpDir.appendingPathComponent("slip.zip")
    try slipZip.write(to: slipURL)
    try expect(ZipEmbeddedDecoder.listEntries(atPath: slipURL.path).isEmpty, "zip-slip & absolute paths must be rejected")
    try expect(ZipEmbeddedDecoder.extractEntryData(atPath: slipURL.path, entryName: "../escape.txt") == nil)

    // 4d. Symlink entry (`S_IFLNK = 0o120000 << 16`) blocked fail-closed
    let symlinkZip = buildSyntheticZip([
        SyntheticZipEntry(name: "evil_link", payload: Data("/etc/hosts".utf8), externalAttrs: UInt32(0o120777) << 16),
    ])
    let symURL = tmpDir.appendingPathComponent("symlink.zip")
    try symlinkZip.write(to: symURL)
    try expect(ZipEmbeddedDecoder.listEntries(atPath: symURL.path).isEmpty, "symlink entry must be omitted from listEntries")
    try expect(ZipEmbeddedDecoder.extractEntryData(atPath: symURL.path, entryName: "evil_link") == nil)

    // 4e. CRC32 mismatch fails closed
    let badCRCZip = buildSyntheticZip([
        SyntheticZipEntry(name: "corrupt.txt", payload: Data("original".utf8), crcOverride: 0xDEAD_BEEF),
    ])
    let badCRCURL = tmpDir.appendingPathComponent("badcrc.zip")
    try badCRCZip.write(to: badCRCURL)
    try expect(ZipEmbeddedDecoder.extractEntryData(atPath: badCRCURL.path, entryName: "corrupt.txt") == nil, "CRC32 mismatch must fail closed")

    // 4f. Byte limit formatting parity check
    try expectEqual(ZipEmbeddedDecoder.formatByteLimit(512), "512 B")
    try expectEqual(ZipEmbeddedDecoder.formatByteLimit(16_000_000), "16.0 MB")
}

        runner.finishAndExit()
    }
}
