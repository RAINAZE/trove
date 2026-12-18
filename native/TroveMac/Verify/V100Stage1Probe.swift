#if TROVE_VERIFY
import AppKit
import CommonCrypto
import CTroveFFI
import Foundation
import Metal
import SQLite3
import UniformTypeIdentifiers

// MARK: - Suite: v100_s1 (Trove v1.0.0 Stage 1 Integration & Regression Probes)

@MainActor
func runV100Stage1RegressionSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runV100S1AllStageMetalPSOCompile(tempRoot: tempRoot),
        await runV100S1SchemaV4TablesCheckAndForwardReadonly(tempRoot: tempRoot),
        await runV100S1CABIV1Slots757677(tempRoot: tempRoot),
        await runV100S1ExternalEditPreCoWAndSha256Refresh(tempRoot: tempRoot),
        await runV100S1C2PATamperedShellDetection(tempRoot: tempRoot),
        await runV100S1CliDefaultVaultZeroLeak(tempRoot: tempRoot),
    ]
}

// MARK: - Private Helpers

private func v100LocateRepoRoot() -> URL? {
    let fm = FileManager.default
    let candidates: [URL] = [
        URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true),
        URL(fileURLWithPath: CommandLine.arguments.first ?? "", isDirectory: false).deletingLastPathComponent(),
    ]
    for start in candidates {
        var cur = start.standardizedFileURL
        for _ in 0..<8 {
            if fm.fileExists(atPath: cur.appendingPathComponent("trove-rs/Cargo.toml").path)
                && fm.fileExists(atPath: cur.appendingPathComponent("native/TroveMac/Resources").path)
            {
                return cur
            }
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path { break }
            cur = parent
        }
    }
    return nil
}

private func v100LocateTroveCliBinary() -> URL? {
    let fm = FileManager.default
    if let envPath = ProcessInfo.processInfo.environment["TROVE_CLI_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !envPath.isEmpty,
       fm.isExecutableFile(atPath: envPath)
    {
        return URL(fileURLWithPath: envPath)
    }
    #if arch(x86_64)
    let archTriple = "x86_64-apple-darwin"
    #elseif arch(arm64)
    let archTriple = "aarch64-apple-darwin"
    #else
    let archTriple = ""
    #endif
    var candidates: [URL] = []
    if let root = v100LocateRepoRoot() {
        candidates.append(root.appendingPathComponent("dist/TroveNative.app/Contents/MacOS/trove"))
        candidates.append(root.appendingPathComponent("dist/Trove.app/Contents/MacOS/trove"))
        if !archTriple.isEmpty {
            candidates.append(root.appendingPathComponent("trove-rs/target/\(archTriple)/release/trove"))
        }
        candidates.append(root.appendingPathComponent("trove-rs/target/release/trove"))
        if !archTriple.isEmpty {
            candidates.append(root.appendingPathComponent("trove-rs/target/\(archTriple)/debug/trove"))
        }
        candidates.append(root.appendingPathComponent("trove-rs/target/debug/trove"))
    }
    if let exe = CommandLine.arguments.first, !exe.isEmpty {
        let dir = URL(fileURLWithPath: exe, isDirectory: false).deletingLastPathComponent()
        candidates.append(dir.appendingPathComponent("trove"))
    }
    for u in candidates where fm.isExecutableFile(atPath: u.path) {
        return u
    }
    return nil
}

private func v100RunSubprocess(
    executable: URL,
    arguments: [String],
    env: [String: String]? = nil
) -> (exitCode: Int32, stdout: String, stderr: String) {
    let proc = Process()
    proc.executableURL = executable
    proc.arguments = arguments
    if let env {
        var merged = ProcessInfo.processInfo.environment
        for (k, v) in env { merged[k] = v }
        proc.environment = merged
    }
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    do {
        try proc.run()
    } catch {
        return (-1, "", "spawn failed: \(error.localizedDescription)")
    }
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    return (
        proc.terminationStatus,
        String(data: outData, encoding: .utf8) ?? "",
        String(data: errData, encoding: .utf8) ?? ""
    )
}

private func v100ParseJSONDict(_ text: String) -> [String: Any]? {
    text.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
}

private func v100SQLiteStringColumn(dbPath: String, sql: String) -> [String] {
    var db: OpaquePointer?
    guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        return []
    }
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }
    var out: [String] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
        if let ptr = sqlite3_column_text(stmt, 0) {
            out.append(String(cString: ptr))
        }
    }
    return out
}

private func v100SHA256(_ data: Data) -> Data {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    data.withUnsafeBytes { raw in
        _ = CC_SHA256(raw.baseAddress, CC_LONG(data.count), &digest)
    }
    return Data(digest)
}

private func v100Hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

private func v100NormalizedVec(_ seed: [Float], dim: Int) -> [Float] {
    var v = [Float](repeating: 0, count: dim)
    for i in 0..<min(seed.count, dim) { v[i] = seed[i] }
    let norm = sqrt(v.reduce(Float(0)) { $0 + $1 * $1 })
    if norm > 1e-6 {
        for i in 0..<dim { v[i] /= norm }
    }
    return v
}

private func v100Dot(_ a: [Float], _ b: [Float]) -> Float {
    zip(a, b).reduce(Float(0)) { $0 + $1.0 * $1.1 }
}

// MARK: - Minimal CBOR / JUMBF / PNG C2PA Builder (for Hard Binding Tamper Probe)

private func v100CborHdr(_ major: UInt8, _ val: UInt64, into out: inout Data) {
    let hi = major << 5
    if val < 24 {
        out.append(hi | UInt8(val))
    } else if val <= 0xFF {
        out.append(hi | 24)
        out.append(UInt8(val))
    } else if val <= 0xFFFF {
        out.append(hi | 25)
        out.appendBE(UInt16(val))
    } else if val <= 0xFFFF_FFFF {
        out.append(hi | 26)
        out.appendBE(UInt32(val))
    } else {
        out.append(hi | 27)
        out.appendBE(val)
    }
}

private func v100CborText(_ s: String, into out: inout Data) {
    let utf8 = Data(s.utf8)
    v100CborHdr(3, UInt64(utf8.count), into: &out)
    out.append(utf8)
}

private func v100CborBytes(_ b: Data, into out: inout Data) {
    v100CborHdr(2, UInt64(b.count), into: &out)
    out.append(b)
}

private func v100JumbfBox(_ fourCC: String, body: Data) -> Data {
    var d = Data()
    d.appendBE(UInt32(8 + body.count))
    d.append(Data(fourCC.utf8.prefix(4)))
    d.append(body)
    return d
}

private func v100JumdBox(uuid: [UInt8], label: String) -> Data {
    var body = Data(uuid)
    body.append(0x03) // Requestable + Label present
    body.append(Data(label.utf8))
    body.append(0x00)
    return v100JumbfBox("jumd", body: body)
}

private func v100PNGChunk(type: String, payload: Data) -> Data {
    var chunk = Data()
    let typeBytes = Data(type.utf8.prefix(4))
    chunk.appendBE(UInt32(payload.count))
    chunk.append(typeBytes)
    chunk.append(payload)
    var crcInput = Data()
    crcInput.append(typeBytes)
    crcInput.append(payload)
    chunk.appendBE(E2EProbeUtil.crc32(crcInput))
    return chunk
}

private func v100BuildSyntheticC2PAPNG(
    basePNG: Data,
    exclStart: UInt64,
    exclLen: UInt64,
    hashDigest: Data
) -> (png: Data, jumbf: Data, cabxStart: UInt64, cabxLen: UInt64) {
    let uuidStore: [UInt8] = [0x63, 0x32, 0x70, 0x61, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71]
    let uuidManifest: [UInt8] = [0x63, 0x32, 0x6d, 0x61, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71]
    let uuidClaim: [UInt8] = [0x63, 0x32, 0x63, 0x6c, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71]
    let uuidSig: [UInt8] = [0x63, 0x32, 0x63, 0x73, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71]
    let uuidCbor: [UInt8] = [0x63, 0x62, 0x6f, 0x72, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71]

    // c2pa.hash.data assertion CBOR
    var dh = Data()
    v100CborHdr(5, 3, into: &dh)
    v100CborText("alg", into: &dh)
    v100CborText("sha256", into: &dh)
    v100CborText("exclusions", into: &dh)
    v100CborHdr(4, 1, into: &dh)
    v100CborHdr(5, 2, into: &dh)
    v100CborText("start", into: &dh)
    v100CborHdr(0, exclStart, into: &dh)
    v100CborText("length", into: &dh)
    v100CborHdr(0, exclLen, into: &dh)
    v100CborText("hash", into: &dh)
    v100CborBytes(hashDigest, into: &dh)
    var dhSuper = v100JumdBox(uuid: uuidCbor, label: "c2pa.hash.data")
    dhSuper.append(v100JumbfBox("cbor", body: dh))
    let dhBox = v100JumbfBox("jumb", body: dhSuper)

    // c2pa.claim CBOR
    var claim = Data()
    v100CborHdr(5, 1, into: &claim)
    v100CborText("claim_generator", into: &claim)
    v100CborText("TroveVerifyCamera/1.0", into: &claim)
    var claimSuper = v100JumdBox(uuid: uuidClaim, label: "c2pa.claim")
    claimSuper.append(v100JumbfBox("cbor", body: claim))
    let claimBox = v100JumbfBox("jumb", body: claimSuper)

    // c2pa.signature COSE_Sign1 CBOR
    var prot = Data()
    v100CborHdr(5, 1, into: &prot)
    v100CborHdr(0, 1, into: &prot)
    v100CborHdr(1, 6, into: &prot) // -7 (ES256)
    var cose = Data()
    v100CborHdr(6, 18, into: &cose)
    v100CborHdr(4, 4, into: &cose)
    v100CborBytes(prot, into: &cose)
    v100CborHdr(5, 0, into: &cose)
    cose.append(0xF6) // null payload
    v100CborBytes(Data(repeating: 0x55, count: 64), into: &cose)
    var sigSuper = v100JumdBox(uuid: uuidSig, label: "c2pa.signature")
    sigSuper.append(v100JumbfBox("cbor", body: cose))
    let sigBox = v100JumbfBox("jumb", body: sigSuper)

    var mBody = v100JumdBox(uuid: uuidManifest, label: "urn:uuid:trove-s1-c2pa-probe")
    mBody.append(dhBox)
    mBody.append(claimBox)
    mBody.append(sigBox)
    let manifestBox = v100JumbfBox("jumb", body: mBody)

    var storeBody = v100JumdBox(uuid: uuidStore, label: "c2pa")
    storeBody.append(manifestBox)
    let jumbf = v100JumbfBox("jumb", body: storeBody)

    // Insert caBX chunk immediately after PNG signature (8B) + IHDR chunk (25B) = offset 33
    let cabxStart: UInt64 = 33
    let cabxChunk = v100PNGChunk(type: "caBX", payload: jumbf)
    let cabxLen = UInt64(cabxChunk.count)
    var outPNG = Data()
    outPNG.append(basePNG.prefix(Int(cabxStart)))
    outPNG.append(cabxChunk)
    outPNG.append(basePNG.dropFirst(Int(cabxStart)))
    return (outPNG, jumbf, cabxStart, cabxLen)
}

// MARK: - Case 1: All-Stage Metal PSO Non-Nil Compilation Gate

@MainActor
private func runV100S1AllStageMetalPSOCompile(tempRoot _: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s1", name: "v100_s1_all_stage_metal_pso_compile") {
        let dev = try E2EProbeUtil.unwrap(
            MTLCreateSystemDefaultDevice(),
            "MTLCreateSystemDefaultDevice() returned nil"
        )

        // 1. LUTGradeStageView (`lut_fs`)
        let lutBundle = LUTGradePipelineCache.shared.bundle(for: dev, mslSource: LUTGradeMetalNSView.mslSource)
        try E2EProbeUtil.expect(
            lutBundle.pipelineState != nil && lutBundle.compileError == nil,
            "LUTGradeStageView Metal PSO nil: \(lutBundle.compileError ?? "unknown")"
        )

        // 2. DualLUTCompareStageView (`dual_lut_fs`)
        let dualLutBundle = DualLUTMetalPipelineCache.shared.bundle(for: dev, mslSource: DualLUTMetalNSView.mslSource)
        try E2EProbeUtil.expect(
            dualLutBundle.pipelineState != nil && dualLutBundle.compileError == nil,
            "DualLUTCompareStageView Metal PSO nil: \(dualLutBundle.compileError ?? "unknown")"
        )

        // 3. MotionVideoStageView (`motion_fs` SDR + EDR)
        let motionBundle = MotionMetalPipelineCache.shared.bundle(for: dev, mslSource: MotionMetalPreviewNSView.mslSource)
        let motionEDR = MotionMetalPipelineCache.shared.edrPipeline(for: dev, mslSource: MotionMetalPreviewNSView.mslSource)
        try E2EProbeUtil.expect(
            motionBundle.pipelineStateSDR != nil && motionEDR != nil,
            "MotionVideoStageView Metal PSO nil (sdr=\(motionBundle.pipelineStateSDR != nil), edr=\(motionEDR != nil))"
        )

        // 4. Spatial3DMetalRenderers (PBR + HDRI 360 + Gaussian Splat)
        let pbr = Spatial3DMetalPipelineCache.shared.pbrResources(
            for: dev,
            colorPixelFormat: .bgra8Unorm,
            depthStencilPixelFormat: .depth32Float
        )
        let hdri = Spatial3DMetalPipelineCache.shared.hdriResources(
            for: dev,
            colorPixelFormat: .bgra8Unorm
        )
        let splat = Spatial3DMetalPipelineCache.shared.splatResources(
            for: dev,
            colorPixelFormat: .bgra8Unorm,
            depthStencilPixelFormat: .depth32Float
        )
        try E2EProbeUtil.expect(
            pbr.pipeline != nil && hdri.pipeline != nil && splat.pipeline != nil,
            "Spatial3D Metal PSO nil (pbr=\(pbr.pipeline != nil), hdri=\(hdri.pipeline != nil), splat=\(splat.pipeline != nil))"
        )

        // 5. MetalMediaStageView (SDR backdrop/image + EDR backdrop/image + histogram compute)
        let mediaBundle = MetalStagePipelineCache.shared.bundle(for: dev)
        let mediaEDR = MetalStagePipelineCache.shared.edrPipelines(for: dev)
        let mediaHist = MetalStagePipelineCache.shared.histogramPipeline(for: dev)
        try E2EProbeUtil.expect(
            mediaBundle.sdrBackdropPSO != nil
                && mediaBundle.sdrImagePSO != nil
                && mediaEDR.backdrop != nil
                && mediaEDR.image != nil
                && mediaHist != nil,
            "MetalMediaStageView PSO nil (sdrBg=\(mediaBundle.sdrBackdropPSO != nil), sdrImg=\(mediaBundle.sdrImagePSO != nil), edrBg=\(mediaEDR.backdrop != nil), edrImg=\(mediaEDR.image != nil), hist=\(mediaHist != nil))"
        )

        // 6. LutWallRenderer offscreen P3 + sRGB export PSOs
        let lutWall = LutWallRenderer(device: dev)
        let lutWallPipes = lutWall.ensureOffscreenPipelines()
        try E2EProbeUtil.expect(
            lutWallPipes != nil,
            "LutWallRenderer ensureOffscreenPipelines() returned nil"
        )

        // 7. MetalWallRenderer (main asset wall pipelines)
        let wallRenderer = try E2EProbeUtil.unwrap(
            MetalWallRenderer(device: dev),
            "MetalWallRenderer(device:) returned nil"
        )
        try E2EProbeUtil.expect(
            wallRenderer.instancedPipeline != nil,
            "MetalWallRenderer.instancedPipeline is nil"
        )

        // 8. MetalShaderSandboxView canary shader compilation & execution
        let wrappedRes = ShaderSandboxGuard.preprocessAndValidate(
            "float4 mainImage(float2 uv, float time, float2 resolution, float2 mouse, texture2d<float> tex0, sampler samp) { return float4(uv.x, uv.y, 0.5, 1.0); }"
        )
        guard case .success(let wrappedMSL) = wrappedRes else {
            throw ProbeFailure("ShaderSandboxGuard.preprocessAndValidate failed: \(wrappedRes)")
        }
        let canaryRes = ShaderSandboxGuard.runCanaryProbe(mslSource: wrappedMSL, device: dev)
        guard case .success(let canary) = canaryRes else {
            throw ProbeFailure("ShaderSandboxGuard.runCanaryProbe failed: \(canaryRes)")
        }

        return ProbeCaseOutcome(
            detail: "All 8 Metal stage families compiled non-nil PSOs on \(dev.name) (sandbox canary \(String(format: "%.2f", canary.gpuDurationMs)) ms)",
            metrics: [
                "device": dev.name,
                "lut_grade_pso": true,
                "dual_lut_pso": true,
                "motion_sdr_edr_pso": true,
                "spatial_3d_pbr_hdri_splat_pso": true,
                "media_stage_sdr_edr_hist_pso": true,
                "lut_wall_p3_srgb_pso": true,
                "metal_wall_renderer_pso": true,
                "shader_sandbox_canary_ms": canary.gpuDurationMs,
            ]
        )
    }
}

// MARK: - Case 2: Schema v4 5 New Tables + Relaxed CHECK + Forward Read-Only Downgrade

@MainActor
private func runV100S1SchemaV4TablesCheckAndForwardReadonly(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s1", name: "v100_s1_schema_v4_tables_check_and_forward_readonly") {
        let caseDir = try E2EProbeUtil.makeTempDir("v100_s1_schema_v4", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "SchemaV4")
        let img1 = caseDir.appendingPathComponent("s1_v4_a.png")
        let img2 = caseDir.appendingPathComponent("s1_v4_b.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: img1, width: 64, height: 64, r: 40, g: 120, b: 220, type: .png),
            "failed to write img1"
        )
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: img2, width: 64, height: 64, r: 220, g: 120, b: 40, type: .png),
            "failed to write img2"
        )

        let dbPath = libURL.appendingPathComponent("catalog.sqlite").path
        let manifestURL = libURL.appendingPathComponent("manifest.json")

        let id1: String
        let id2: String
        do {
            let (appState, _) = try await E2EProbeUtil.openManagedAppState(at: libURL)
            defer {
                appState.ingestManager.shutdown()
                appState.libraryWatcher?.stop()
            }
            let imported = E2EProbeUtil.importFiles([img1.path, img2.path], into: appState)
            try E2EProbeUtil.expect(imported.count == 2, "expected 2 imported items, got \(imported.count)")
            id1 = imported[0]
            id2 = imported[1]
        }

        // 1. PRAGMA user_version == 4 & manifest schema/min_reader_schema == 4
        let userVer = E2EProbeUtil.sqliteScalarInt64(dbPath: dbPath, sql: "PRAGMA user_version;")
        try E2EProbeUtil.expect(userVer == 4, "expected PRAGMA user_version == 4, got \(String(describing: userVer))")

        let manifestRaw = try Data(contentsOf: manifestURL)
        let manifestDict = try E2EProbeUtil.unwrap(
            (try? JSONSerialization.jsonObject(with: manifestRaw)) as? [String: Any],
            "invalid manifest.json"
        )
        let manifestFormatVer = (manifestDict["format_version"] as? NSNumber)?.intValue ?? -1
        let manifestMinReader = (manifestDict["min_reader_schema"] as? NSNumber)?.intValue ?? -1
        try E2EProbeUtil.expect(
            manifestFormatVer == 4 && manifestMinReader == 4,
            "manifest schema mismatch: format_version=\(manifestFormatVer), min_reader_schema=\(manifestMinReader)"
        )

        // 2. All 5 Schema v4 table groups (6 tables) + assets.traits_ext column
        let existingTables = Set(v100SQLiteStringColumn(
            dbPath: dbPath,
            sql: "SELECT name FROM sqlite_master WHERE type='table';"
        ))
        let requiredV4Tables = [
            "moodboard_edges",
            "asset_refs",
            "visual_trails",
            "trail_steps",
            "asset_preservation",
            "sync_tombstones",
        ]
        for t in requiredV4Tables {
            try E2EProbeUtil.expect(
                existingTables.contains(t),
                "Schema v4 missing required table '\(t)'"
            )
        }
        let assetCols = Set(v100SQLiteStringColumn(
            dbPath: dbPath,
            sql: "SELECT name FROM pragma_table_info('assets');"
        ))
        try E2EProbeUtil.expect(assetCols.contains("traits_ext"), "assets.traits_ext column missing")

        // 3. Relaxed CHECK open-enum inserts succeed across payloads, text_content, links, refs & preservation
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let openEnumOk = E2EProbeUtil.sqliteExecBatch(
            dbPath: dbPath,
            statements: [
                (
                    sql: "INSERT INTO asset_payloads (asset_id, payload_kind, body_text, updated_at_ms) VALUES (?1, 'v2_future_custom_payload', 'future payload', ?2);",
                    bindings: [.text(id1), .int64(nowMs)]
                ),
                (
                    sql: "INSERT INTO asset_text_content (asset_id, source_kind, chunk_index, text, updated_at_ms) VALUES (?1, 'v2_future_asr_diarized', 0, 'speaker transcript', ?2);",
                    bindings: [.text(id1), .int64(nowMs)]
                ),
                (
                    sql: "INSERT INTO asset_links (src_asset_id, dst_asset_id, link_kind, created_at_ms) VALUES (?1, ?2, 'v2_future_inspired_by', ?3);",
                    bindings: [.text(id1), .text(id2), .int64(nowMs)]
                ),
                (
                    sql: "INSERT INTO asset_refs (id, asset_id, ref_kind, target_uri, title, updated_at_ms) VALUES ('REF_V4_1', ?1, 'v2_future_obsidian_note', 'obsidian://open?vault=studio&file=lookdev', 'LookDev Note', ?2);",
                    bindings: [.text(id1), .int64(nowMs)]
                ),
                (
                    sql: "INSERT INTO asset_preservation (asset_id, member_id, preservation_tier, last_scrub_status, c2pa_trust_status) VALUES (?1, '', 2, 'ok', 'valid_untrusted_root');",
                    bindings: [.text(id1)]
                ),
                (
                    sql: "INSERT INTO sync_tombstones (entity_type, entity_id, edge_key, hlc) VALUES ('asset_tag', ?1, 'tag_removed', '2026-12-07T00:00:00.000Z-0001-nodeA');",
                    bindings: [.text(id1)]
                ),
                (
                    sql: "INSERT INTO workflow_kv (section, key, value_json, updated_at_ms) VALUES ('watch_stats', ?1, '{\"plays\":3}', ?2);",
                    bindings: [.text(id2), .int64(nowMs)]
                ),
            ]
        )
        try E2EProbeUtil.expect(openEnumOk, "Schema v4 relaxed CHECK open-enum inserts failed")

        // Verify DELETE FROM assets cascade-cleans workflow_kv trigger
        try E2EProbeUtil.expect(
            E2EProbeUtil.sqliteExec(dbPath: dbPath, sql: "PRAGMA foreign_keys=ON; DELETE FROM assets WHERE id = '\(id2)';"),
            "failed to delete id2 for workflow_kv cascade test"
        )
        let leftoverKv = E2EProbeUtil.sqliteScalarInt64(
            dbPath: dbPath,
            sql: "SELECT COUNT(*) FROM workflow_kv WHERE section='watch_stats' AND key=?1;",
            bindText: id2
        ) ?? -1
        try E2EProbeUtil.expect(leftoverKv == 0, "workflow_kv delete cascade trigger left \(leftoverKv) orphan rows")

        // 4. Forward-compat read-only downgrade: user_version=5, min_reader_schema=4 -> opens read-only!
        try E2EProbeUtil.expect(
            E2EProbeUtil.sqliteExec(
                dbPath: dbPath,
                sql: "PRAGMA user_version = 5; INSERT OR REPLACE INTO library_meta (key, value) VALUES ('schema_version', '5'); INSERT OR REPLACE INTO library_meta (key, value) VALUES ('min_reader_schema', '4');"
            ),
            "failed to bump user_version=5 for forward-compat test"
        )
        var futureManifest = manifestDict
        futureManifest["format_version"] = 5
        futureManifest["min_reader_schema"] = 4
        try JSONSerialization.data(withJSONObject: futureManifest, options: [.prettyPrinted, .sortedKeys])
            .write(to: manifestURL, options: .atomic)

        let roLib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle(path: libURL.path, cacheDir: nil),
            "forward-compat v5 (min_reader_schema=4) library failed to open in read-only mode"
        )
        let roWritable = roLib.isWritable
        let roCount = roLib.itemCount
        let writeDenied = (roLib.runActionOK(name: "item.update", params: ["iid": id1, "star": 5]) == nil)
        try E2EProbeUtil.expect(
            !roWritable && roCount == 1 && writeDenied,
            "forward-compat v5 downgrade contract violated: isWritable=\(roWritable), itemCount=\(roCount), writeDenied=\(writeDenied)"
        )

        // 5. Incompatible breaking future schema: min_reader_schema=5 -> MUST fail closed!
        var breakingManifest = futureManifest
        breakingManifest["min_reader_schema"] = 5
        try JSONSerialization.data(withJSONObject: breakingManifest, options: [.prettyPrinted, .sortedKeys])
            .write(to: manifestURL, options: .atomic)
        let breakingLib = TroveLibraryHandle(path: libURL.path, cacheDir: nil)
        try E2EProbeUtil.expect(
            breakingLib == nil,
            "incompatible future schema (min_reader_schema=5) unexpectedly opened instead of failing closed"
        )

        return ProbeCaseOutcome(
            detail: "Schema v4 verified: 6 new tables + traits_ext + relaxed CHECK + workflow_kv trigger + v5 forward read-only downgrade + breaking v5 fail-closed",
            metrics: [
                "user_version": 4,
                "v4_tables_verified": requiredV4Tables.count,
                "forward_ro_items": roCount,
                "breaking_v5_rejected": true,
            ]
        )
    }
}

// MARK: - Case 3: C-ABI v1 Smoke (#75 trove_abi_info + #76 layout_v4_ex + #77 vec_transfer_binary)

@MainActor
private func runV100S1CABIV1Slots757677(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s1", name: "v100_s1_c_abi_v1_slots_75_76_77") {
        let caseDir = try E2EProbeUtil.makeTempDir("v100_s1_c_abi", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "CABIV1")

        // #75 trove_abi_info
        let info = try E2EProbeUtil.unwrap(
            TroveLibraryHandle.abiInfo(),
            "#75 trove_abi_info returned nil"
        )
        try E2EProbeUtil.expect(
            info.abi_major == 1
                && info.schema_version == 4
                && info.struct_size == UInt32(MemoryLayout<TroveAbiInfo>.size)
                && info.rect_v4_size == UInt32(MemoryLayout<TroveCardRectV4>.size)
                && info.params_v3_size == UInt32(MemoryLayout<TroveLayoutParamsV3>.size)
                && info.summary_v4_size == UInt32(MemoryLayout<TroveLayoutSummaryV4>.size),
            "#75 trove_abi_info invariant mismatch: major=\(info.abi_major) schema=\(info.schema_version) struct=\(info.struct_size)/\(MemoryLayout<TroveAbiInfo>.size) rectV4=\(info.rect_v4_size)/\(MemoryLayout<TroveCardRectV4>.size)"
        )

        // Seed 6 images across 2 formats (png + jpg) so #76 returns grouped sections & terrain buckets
        var filePaths: [String] = []
        for i in 0..<6 {
            let isJpg = (i % 2 == 1)
            let p = caseDir.appendingPathComponent("abi_item_\(i).\(isJpg ? "jpg" : "png")")
            try E2EProbeUtil.expect(
                E2EProbeUtil.writeSyntheticImage(
                    to: p,
                    width: 96 + i * 16,
                    height: 96,
                    r: UInt8(40 + i * 30),
                    g: UInt8(180 - i * 20),
                    b: UInt8(100 + i * 15),
                    type: isJpg ? .jpeg : .png
                ),
                "failed to write abi_item_\(i)"
            )
            filePaths.append(p.path)
        }

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }
        let imported = E2EProbeUtil.importFiles(filePaths, into: appState)
        try E2EProbeUtil.expect(imported.count == 6, "expected 6 imported items, got \(imported.count)")

        // Assign distinct ratings so `groupBy: .rating` guarantees >= 2 sections in #76 layout_v4_ex
        let r5 = lib.runActionOK(name: "item.batch_update", params: ["ids": Array(imported.prefix(3)), "star": 5])
        let r2 = lib.runActionOK(name: "item.batch_update", params: ["ids": Array(imported.suffix(3)), "star": 2])
        try E2EProbeUtil.expect(r5 != nil && r2 != nil, "item.batch_update star ratings failed")
        lib.reload()

        // #76 trove_layout_compute_v4_ex (rects + sections + 64-bucket terrain in one TLS-free call)
        let q = try E2EProbeUtil.unwrap(
            lib.runQueryV2(sort: "star_desc"),
            "runQueryV2 failed"
        )
        let layout = try E2EProbeUtil.unwrap(
            lib.computeLayoutV4(
                query: q,
                viewportWidth: 1024,
                cardWidth: 200,
                gapX: 14,
                gapY: 14,
                captionHeight: 36,
                padX: 16,
                padTop: 16,
                padBottom: 16,
                mode: .masonry,
                groupBy: .rating,
                terrainBucketCount: 64
            ),
            "#76 trove_layout_compute_v4_ex returned nil"
        )
        let terrainSum = layout.terrainBuckets.reduce(UInt32(0)) { $0 + $1.count }
        try E2EProbeUtil.expect(
            layout.count == 6
                && layout.totalHeight64 > 0
                && layout.sections.count >= 2
                && !layout.terrainBuckets.isEmpty
                && terrainSum == 6,
            "#76 layout_v4_ex mismatch: rects=\(layout.count), h=\(layout.totalHeight64), sections=\(layout.sections.count), terrainBuckets=\(layout.terrainBuckets.count), terrainSum=\(terrainSum)"
        )

        // #77 trove_vec_transfer_binary (GET_F32_BATCH + SEARCH_SCOPED_BITMAP)
        let vecDir = try E2EProbeUtil.makeTempDir("vec_bin_test", under: caseDir)
        let dim = 16
        let vecIdx = try E2EProbeUtil.unwrap(
            TroveVecIndexHandle(indexDir: vecDir.path, dim: UInt32(dim)),
            "TroveVecIndexHandle init failed"
        )
        let v0 = v100NormalizedVec([1.0, 0.0, 0.0, 0.0], dim: dim)
        let v1 = v100NormalizedVec([0.92, 0.39, 0.0, 0.0], dim: dim)
        let v2 = v100NormalizedVec([0.0, 1.0, 0.0, 0.0], dim: dim)
        let v3 = v100NormalizedVec([0.65, 0.76, 0.0, 0.0], dim: dim)

        let uids: [UInt64] = [101, 102, 103, 104]
        let flat = v0 + v1 + v2 + v3
        let upserted = vecIdx.upsertBatch(itemUids: uids, vectorsFlat: flat)
        try E2EProbeUtil.expect(upserted == 4, "vec upsertBatch expected 4, got \(upserted)")

        let fetched = vecIdx.getVectorsBatch(uids: [101, 103, 99999])
        try E2EProbeUtil.expect(
            fetched.count == 2 && fetched[99999] == nil,
            "#77 GET_F32_BATCH count mismatch: \(fetched.count)"
        )
        let cos101 = v100Dot(try E2EProbeUtil.unwrap(fetched[101], "missing uid 101"), v0)
        let cos103 = v100Dot(try E2EProbeUtil.unwrap(fetched[103], "missing uid 103"), v2)
        try E2EProbeUtil.expect(
            cos101 > 0.98 && cos103 > 0.98,
            "#77 GET_F32_BATCH dequant accuracy too low: cos101=\(cos101), cos103=\(cos103)"
        )

        // Scoped binary search: restrict to {102, 104} (excluding closest uid 101!) + lexical RRF boost on 104
        let scopedHits = vecIdx.searchScopedBitmap(
            queryVec: v0,
            scopeUids: [102, 104],
            lexicalUids: [104],
            topK: 4
        )
        let hitUids = Set(scopedHits.map(\.itemUid))
        try E2EProbeUtil.expect(
            hitUids == Set([102, 104]) && !hitUids.contains(101) && !hitUids.contains(103),
            "#77 SEARCH_SCOPED_BITMAP leaked out-of-scope uids: \(hitUids)"
        )
        let hit104 = scopedHits.first(where: { $0.itemUid == 104 })
        try E2EProbeUtil.expect(
            hit104?.ftsRank == 1 && (hit104?.vecRank ?? 0) > 0,
            "#77 SEARCH_SCOPED_BITMAP RRF fusion missing ranks for uid 104: \(String(describing: hit104))"
        )

        return ProbeCaseOutcome(
            detail: "C-ABI v1 smoke PASS: #75 abi_major=\(info.abi_major)/schema=\(info.schema_version), #76 rects=\(layout.count)/sections=\(layout.sections.count)/terrain=\(layout.terrainBuckets.count), #77 batchCos=\(String(format: "%.3f", cos101))/scopedHits=\(scopedHits.count)",
            metrics: [
                "abi_major": Int(info.abi_major),
                "abi_minor": Int(info.abi_minor),
                "schema_version": Int(info.schema_version),
                "layout_sections": layout.sections.count,
                "terrain_buckets": layout.terrainBuckets.count,
                "vec_batch_cos": Double(cos101),
                "vec_scoped_hits": scopedHits.count,
            ]
        )
    }
}

// MARK: - Case 4: External Edit `external_edit_pre` CoW Snapshot + SHA-256 Refresh (0 Bit-Rot False Positives)

@MainActor
private func runV100S1ExternalEditPreCoWAndSha256Refresh(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s1", name: "v100_s1_external_edit_pre_cow_and_sha256_refresh") {
        let caseDir = try E2EProbeUtil.makeTempDir("v100_s1_ext_edit", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "ExtEditCoW")
        let srcPNG = caseDir.appendingPathComponent("hero_original.png")
        let origData = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 96, height: 96, r: 20, g: 140, b: 240, type: .png),
            "encode original PNG failed"
        )
        try origData.write(to: srcPNG, options: .atomic)
        let origShaHex = v100Hex(v100SHA256(origData))

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let imported = E2EProbeUtil.importFiles([srcPNG.path], into: appState)
        try E2EProbeUtil.expect(imported.count == 1, "expected 1 imported asset, got \(imported.count)")
        let assetId = imported[0]

        let itemIdx: UInt32 = try {
            for idx in 0..<UInt32(lib.itemCount) {
                if lib.itemId(itemIdx: idx) == assetId { return idx }
            }
            throw ProbeFailure("imported asset \(assetId) not found in lib")
        }()
        let mediaPath = try E2EProbeUtil.unwrap(
            lib.originalPath(itemIdx: itemIdx),
            "originalPath nil for \(assetId)"
        )

        // 1. Trigger ExternalEditWatcher pre-edit CoW snapshot (`source: "external_edit_pre"`)
        let prevEnabled = ExternalEditWatcher.shared.isEnabled
        let prevLiveTest = appState.isLiveUITestMode
        appState.isLiveUITestMode = false
        ExternalEditWatcher.shared.isEnabled = true
        defer {
            ExternalEditWatcher.shared.isEnabled = prevEnabled
            appState.isLiveUITestMode = prevLiveTest
        }

        let preSnap = try E2EProbeUtil.unwrap(
            await ExternalEditWatcher.shared.capturePreEditSnapshotIfNeeded(
                appState: appState,
                itemIdx: itemIdx,
                lib: lib,
                editorAppName: "VerifyStudio"
            ),
            "capturePreEditSnapshotIfNeeded returned nil"
        )
        try E2EProbeUtil.expect(
            preSnap.revNum == 1 && preSnap.sha256Hex == origShaHex,
            "pre-edit CoW snapshot mismatch: rev=\(preSnap.revNum) sha=\(preSnap.sha256Hex ?? "nil") expected=\(origShaHex)"
        )

        // Confirm SQLite recorded `external_edit_pre` source in asset_members.meta_json
        let dbPath = libURL.appendingPathComponent("catalog.sqlite").path
        let rawMeta = E2EProbeUtil.sqliteScalarString(
            dbPath: dbPath,
            sql: "SELECT meta_json FROM asset_members WHERE parent_asset_id = ?1 AND role = 'revision' ORDER BY sort_order ASC LIMIT 1;",
            bindText: assetId
        ) ?? ""
        try E2EProbeUtil.expect(
            rawMeta.contains("external_edit_pre"),
            "expected 'external_edit_pre' in revision meta_json, got: \(rawMeta)"
        )

        // 2. Simulate external editor modifying the managed file in-place on disk
        let editedData = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 128, height: 128, r: 245, g: 80, b: 35, type: .png),
            "encode edited PNG failed"
        )
        let editedShaHex = v100Hex(v100SHA256(editedData))
        try E2EProbeUtil.expect(editedShaHex != origShaHex, "edited PNG hash unexpectedly matched original")
        try editedData.write(to: URL(fileURLWithPath: mediaPath), options: .atomic)

        // 3. Record post-edit revision (refreshes main table `assets.content_sha256` + `size_bytes`)
        let postSnap = try E2EProbeUtil.unwrap(
            lib.createRevision(assetId: assetId, label: "External edit saved", source: .externalEdit),
            "post-edit createRevision returned nil"
        )
        try E2EProbeUtil.expect(
            postSnap.revNum == 2 && postSnap.sha256Hex == editedShaHex,
            "post-edit revision mismatch: rev=\(postSnap.revNum) sha=\(postSnap.sha256Hex ?? "nil")"
        )

        // Verify main table `assets.content_sha256` matches editedShaHex
        let dbShaBlob = try E2EProbeUtil.unwrap(
            E2EProbeUtil.sqliteScalarBlob(
                dbPath: dbPath,
                sql: "SELECT content_sha256 FROM assets WHERE id = ?1;",
                bindText: assetId
            ),
            "assets.content_sha256 is nil after external edit revision"
        )
        try E2EProbeUtil.expect(
            v100Hex(dbShaBlob) == editedShaHex,
            "assets.content_sha256 not refreshed: db=\(v100Hex(dbShaBlob)) expected=\(editedShaHex)"
        )

        // 4. Run `library.health_check(verify_sha256: true)` -> MUST report 0 bit-rot false positives!
        let healthData = try E2EProbeUtil.unwrap(
            lib.runActionOK(name: "library.health_check", params: ["verify_sha256": true]),
            "library.health_check(verify_sha256: true) failed"
        )
        let bitRot = FFIJSON.dict(healthData, "bit_rot", "bitRot")
        let corrupted = bitRot.flatMap { FFIJSON.dictArray($0, "corrupted") }?.count ?? -1
        let checked = bitRot.flatMap { FFIJSON.int($0, "checked") } ?? 0
        try E2EProbeUtil.expect(
            corrupted == 0 && checked >= 1,
            "verify_sha256 false positive after external edit: checked=\(checked), corrupted=\(corrupted), bitRot=\(String(describing: bitRot))"
        )

        let revisions = lib.listRevisions(assetId: assetId) ?? []
        try E2EProbeUtil.expect(revisions.count == 2, "expected 2 revisions (pre+post), got \(revisions.count)")

        return ProbeCaseOutcome(
            detail: "Pre-edit CoW snapshot (external_edit_pre v1) + post-edit SHA-256 refresh (v2) verified with 0 verify_sha256 false positives (checked=\(checked))",
            metrics: [
                "revisions": revisions.count,
                "sha256_checked": checked,
                "sha256_corrupted": corrupted,
            ]
        )
    }
}

// MARK: - Case 5: C2PA Hard Binding Tampered Shell MUST Report `tampered`

@MainActor
private func runV100S1C2PATamperedShellDetection(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s1", name: "v100_s1_c2pa_tampered_shell_detection") {
        let caseDir = try E2EProbeUtil.makeTempDir("v100_s1_c2pa_tamper", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "C2PATamper")

        let basePNG = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 64, height: 64, r: 90, g: 180, b: 120, type: .png),
            "encode base PNG failed"
        )
        // Two-pass sizing so exclusion length CBOR encoding is exact
        let (_, _, s1, l1) = v100BuildSyntheticC2PAPNG(
            basePNG: basePNG, exclStart: 33, exclLen: 512, hashDigest: Data(repeating: 0, count: 32)
        )
        let (sizedPNG, _, s2, l2) = v100BuildSyntheticC2PAPNG(
            basePNG: basePNG, exclStart: s1, exclLen: l1, hashDigest: Data(repeating: 0, count: 32)
        )
        try E2EProbeUtil.expect(s1 == s2 && l1 == l2, "C2PA caBX sizing did not converge")

        var hashedInput = Data()
        hashedInput.append(sizedPNG.prefix(Int(s2)))
        hashedInput.append(sizedPNG.dropFirst(Int(s2 + l2)))
        let exactDigest = v100SHA256(hashedInput)

        let (validPNG, validJumbf, _, _) = v100BuildSyntheticC2PAPNG(
            basePNG: basePNG, exclStart: s2, exclLen: l2, hashDigest: exactDigest
        )

        // Tamper 1: flip 1 byte after caBX chunk inside image payload
        var flippedPNG = validPNG
        let tamperIdx = Int(s2 + l2) + 12
        try E2EProbeUtil.expect(tamperIdx < flippedPNG.count, "tamper offset out of bounds")
        flippedPNG[tamperIdx] ^= 0x01

        // Tamper 2: transplant intact C2PA caBX shell onto a completely different PNG
        let otherPNG = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 64, height: 64, r: 230, g: 40, b: 50, type: .png),
            "encode transplant target PNG failed"
        )
        var transplantedPNG = Data()
        transplantedPNG.append(otherPNG.prefix(33))
        transplantedPNG.append(v100PNGChunk(type: "caBX", payload: validJumbf))
        transplantedPNG.append(otherPNG.dropFirst(33))

        let validURL = caseDir.appendingPathComponent("c2pa_intact.png")
        let flippedURL = caseDir.appendingPathComponent("c2pa_flipped.png")
        let transplantURL = caseDir.appendingPathComponent("c2pa_transplanted.png")
        try validPNG.write(to: validURL, options: .atomic)
        try flippedPNG.write(to: flippedURL, options: .atomic)
        try transplantedPNG.write(to: transplantURL, options: .atomic)

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }
        let imported = E2EProbeUtil.importFiles([validURL.path, flippedURL.path, transplantURL.path], into: appState)
        try E2EProbeUtil.expect(imported.count == 3, "expected 3 imported C2PA PNGs, got \(imported.count)")

        let infoIntact = try E2EProbeUtil.unwrap(lib.getC2PA(assetId: imported[0]), "getC2PA nil for intact")
        let infoFlipped = try E2EProbeUtil.unwrap(lib.getC2PA(assetId: imported[1]), "getC2PA nil for flipped")
        let infoTransplant = try E2EProbeUtil.unwrap(lib.getC2PA(assetId: imported[2]), "getC2PA nil for transplant")

        try E2EProbeUtil.expect(
            infoIntact.hasC2PA
                && infoIntact.hardBinding == "matched"
                && !infoIntact.verifiedChain
                && infoIntact.trustStatus != "tampered",
            "intact C2PA probe unexpected: trust=\(infoIntact.trustStatus), hb=\(infoIntact.hardBinding ?? "nil"), verified=\(infoIntact.verifiedChain)"
        )
        try E2EProbeUtil.expect(
            infoFlipped.hasC2PA
                && infoFlipped.trustStatus == "tampered"
                && infoFlipped.hardBinding == "mismatch"
                && !infoFlipped.verifiedChain,
            "flipped-byte C2PA MUST be tampered: trust=\(infoFlipped.trustStatus), hb=\(infoFlipped.hardBinding ?? "nil"), verified=\(infoFlipped.verifiedChain)"
        )
        try E2EProbeUtil.expect(
            infoTransplant.hasC2PA
                && infoTransplant.trustStatus == "tampered"
                && infoTransplant.hardBinding == "mismatch"
                && !infoTransplant.verifiedChain,
            "transplanted C2PA shell MUST be tampered: trust=\(infoTransplant.trustStatus), hb=\(infoTransplant.hardBinding ?? "nil"), verified=\(infoTransplant.verifiedChain)"
        )

        return ProbeCaseOutcome(
            detail: "C2PA Hard Binding verified: intact=(\(infoIntact.trustStatus)/matched, verifiedChain=false), flipped=tampered/mismatch, transplanted=tampered/mismatch",
            metrics: [
                "intact_trust": infoIntact.trustStatus,
                "flipped_trust": infoFlipped.trustStatus,
                "transplanted_trust": infoTransplant.trustStatus,
            ]
        )
    }
}

// MARK: - Case 6: `trove` CLI Default Vault Filtering Zero Leak

@MainActor
private func runV100S1CliDefaultVaultZeroLeak(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s1", name: "v100_s1_cli_default_vault_zero_leak") {
        let cliBin = try E2EProbeUtil.unwrap(
            v100LocateTroveCliBinary(),
            "trove CLI binary not found (build with cargo or ./tools/build_native_mac_app.sh)"
        )
        let caseDir = try E2EProbeUtil.makeTempDir("v100_s1_cli_vault", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "CliVaultZeroLeak")
        let cliStateDir = try E2EProbeUtil.makeTempDir("cli_state", under: caseDir)

        let pubPNG = caseDir.appendingPathComponent("PUBLIC_STAGE1_VISIBLE.png")
        let vaultRootPNG = caseDir.appendingPathComponent("VAULT_STAGE1_ROOT_SECRET_98765.png")
        let vaultSubPNG = caseDir.appendingPathComponent("VAULT_STAGE1_NESTED_SECRET_54321.png")
        for (idx, url) in [pubPNG, vaultRootPNG, vaultSubPNG].enumerated() {
            try E2EProbeUtil.expect(
                E2EProbeUtil.writeSyntheticImage(to: url, width: 48, height: 48, r: UInt8(60 + idx * 60), g: 110, b: 190, type: .png),
                "failed to write \(url.lastPathComponent)"
            )
        }

        let pubId: String
        let vaultRootId: String
        let vaultSubId: String
        let vaultFolderId: String
        let vaultChildFolderId: String
        do {
            let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL)
            defer {
                appState.ingestManager.shutdown()
                appState.libraryWatcher?.stop()
            }
            let pubFolderId = try E2EProbeUtil.unwrap(
                E2EProbeUtil.createFolder(name: "PublicStudio", in: appState),
                "failed to create PublicStudio folder"
            )
            vaultFolderId = try E2EProbeUtil.unwrap(
                E2EProbeUtil.createFolder(name: "PrivateVaultRoot", in: appState),
                "failed to create PrivateVaultRoot folder"
            )
            vaultChildFolderId = try E2EProbeUtil.unwrap(
                E2EProbeUtil.createFolder(name: "PrivateVaultNested", parentId: vaultFolderId, in: appState),
                "failed to create PrivateVaultNested folder"
            )

            let impPub = E2EProbeUtil.importFiles([pubPNG.path], into: appState, folderId: pubFolderId)
            let impVRoot = E2EProbeUtil.importFiles([vaultRootPNG.path], into: appState, folderId: vaultFolderId)
            let impVSub = E2EProbeUtil.importFiles([vaultSubPNG.path], into: appState, folderId: vaultChildFolderId)
            try E2EProbeUtil.expect(
                impPub.count == 1 && impVRoot.count == 1 && impVSub.count == 1,
                "import failed: pub=\(impPub.count) vroot=\(impVRoot.count) vsub=\(impVSub.count)"
            )
            pubId = impPub[0]
            vaultRootId = impVRoot[0]
            vaultSubId = impVSub[0]

            let vaultSet = lib.workflowMutate(op: "vault_folders.set", payload: ["folderIds": [vaultFolderId]])
            try E2EProbeUtil.expect(vaultSet != nil, "vault_folders.set failed")
        }

        let cliEnv = ["TROVE_STATE_DIR": cliStateDir.path]
        let secretNeedles = [
            vaultRootId,
            vaultSubId,
            vaultFolderId,
            vaultChildFolderId,
            "VAULT_STAGE1_ROOT_SECRET_98765",
            "VAULT_STAGE1_NESTED_SECRET_54321",
            "PrivateVaultRoot",
            "PrivateVaultNested",
        ]

        func assertZeroLeak(_ output: String, context: String) throws {
            for needle in secretNeedles {
                try E2EProbeUtil.expect(
                    !output.contains(needle),
                    "\(context) leaked vault token '\(needle)'"
                )
            }
        }

        // 1. Default `trove search` (no flags) -> returns only public asset, 0 vault leak
        let rSearch = v100RunSubprocess(executable: cliBin, arguments: ["search", libURL.path, "--json"], env: cliEnv)
        try E2EProbeUtil.expect(rSearch.exitCode == 0, "trove search failed (\(rSearch.exitCode)): \(rSearch.stderr)")
        let searchJSON = try E2EProbeUtil.unwrap(v100ParseJSONDict(rSearch.stdout), "trove search invalid JSON")
        try E2EProbeUtil.expect(
            (searchJSON["total"] as? NSNumber)?.intValue == 1
                && (searchJSON["privacySafe"] as? Bool) == true,
            "trove search expected total=1 & privacySafe=true, got: \(rSearch.stdout)"
        )
        try assertZeroLeak(rSearch.stdout + "\n" + rSearch.stderr, context: "trove search")

        // 2. Default `trove list` and `trove list --folders` -> 0 vault leak
        let rList = v100RunSubprocess(executable: cliBin, arguments: ["list", libURL.path, "--json"], env: cliEnv)
        try E2EProbeUtil.expect(rList.exitCode == 0, "trove list failed (\(rList.exitCode)): \(rList.stderr)")
        let listJSON = try E2EProbeUtil.unwrap(v100ParseJSONDict(rList.stdout), "trove list invalid JSON")
        try E2EProbeUtil.expect((listJSON["total"] as? NSNumber)?.intValue == 1, "trove list expected total=1")
        try assertZeroLeak(rList.stdout + "\n" + rList.stderr, context: "trove list")

        let rFolders = v100RunSubprocess(executable: cliBin, arguments: ["list", libURL.path, "--folders", "--json"], env: cliEnv)
        try E2EProbeUtil.expect(rFolders.exitCode == 0, "trove list --folders failed (\(rFolders.exitCode)): \(rFolders.stderr)")
        let foldersJSON = try E2EProbeUtil.unwrap(v100ParseJSONDict(rFolders.stdout), "trove list --folders invalid JSON")
        try E2EProbeUtil.expect((foldersJSON["total"] as? NSNumber)?.intValue == 1, "trove list --folders expected total=1")
        try assertZeroLeak(rFolders.stdout + "\n" + rFolders.stderr, context: "trove list --folders")

        // 3. `trove info` isolates totals AND refuses direct vault ID lookup
        let rInfo = v100RunSubprocess(executable: cliBin, arguments: ["info", libURL.path, "--json"], env: cliEnv)
        try E2EProbeUtil.expect(rInfo.exitCode == 0, "trove info failed (\(rInfo.exitCode)): \(rInfo.stderr)")
        let infoJSON = try E2EProbeUtil.unwrap(v100ParseJSONDict(rInfo.stdout), "trove info invalid JSON")
        try E2EProbeUtil.expect(
            (infoJSON["activeItems"] as? NSNumber)?.intValue == 1
                && (infoJSON["folderCount"] as? NSNumber)?.intValue == 1,
            "trove info leaked vault counts: \(rInfo.stdout)"
        )
        try assertZeroLeak(rInfo.stdout + "\n" + rInfo.stderr, context: "trove info")

        let rDirectSecret = v100RunSubprocess(executable: cliBin, arguments: ["info", libURL.path, vaultSubId, "--json"], env: cliEnv)
        try E2EProbeUtil.expect(
            rDirectSecret.exitCode != 0 && !rDirectSecret.stdout.contains("VAULT_STAGE1_NESTED_SECRET_54321"),
            "trove info <vaultSubId> must fail-closed (exit=\(rDirectSecret.exitCode))"
        )

        // 4. `trove info <pubId>` still succeeds cleanly
        let rDirectPub = v100RunSubprocess(executable: cliBin, arguments: ["info", libURL.path, pubId, "--json"], env: cliEnv)
        try E2EProbeUtil.expect(rDirectPub.exitCode == 0, "trove info <pubId> failed (\(rDirectPub.exitCode))")

        return ProbeCaseOutcome(
            detail: "trove CLI (\(cliBin.lastPathComponent)) default Vault isolation PASS: search/list/folders/info/direct-lookup all 0 leak across root & nested Vault folders",
            metrics: [
                "cli_path": cliBin.path,
                "public_items_visible": 1,
                "vault_items_leaked": 0,
            ]
        )
    }
}
#endif
