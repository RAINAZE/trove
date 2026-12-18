#if TROVE_VERIFY
import AppKit
import CommonCrypto
import CTroveFFI
import Foundation
import Metal
import QuartzCore
import SQLite3
import UniformTypeIdentifiers

// MARK: - Suite: v100_s2 (Trove v1.0.0 Stage 2 Core Engines, Graph, BagIt, Metal Optics & Crypto Probes)

@MainActor
func runV100Stage2RegressionSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runV100S2VecIndexV2RaBitQDPPAndVaultIsolation(tempRoot: tempRoot),
        await runV100S2ColorOTAndNeuroSymbolicMUS(tempRoot: tempRoot),
        await runV100S2GraphTrailsRefsAndFormatAging(tempRoot: tempRoot),
        await runV100S2BagItEscapeHatchRoundtrip(tempRoot: tempRoot),
        await runV100S2MetalAtlasAndScopesVRAMBudget(tempRoot: tempRoot),
        await runV100S2AudioMIRWoff2AndC2PACrypto(tempRoot: tempRoot),
    ]
}

// MARK: - Private Deterministic Helpers

private func v100s2SHA256Hex(_ data: Data) -> String {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    data.withUnsafeBytes { raw in
        _ = CC_SHA256(raw.baseAddress, CC_LONG(data.count), &digest)
    }
    return digest.map { String(format: "%02x", $0) }.joined()
}

private func v100s2Normalize(_ v: [Float]) -> [Float] {
    let norm = sqrt(v.reduce(Float(0)) { $0 + $1 * $1 })
    guard norm > 1e-7 else { return v }
    return v.map { $0 / norm }
}

private func v100s2Dot(_ a: [Float], _ b: [Float]) -> Float {
    zip(a, b).reduce(Float(0)) { $0 + $1.0 * $1.1 }
}

private struct V100S2SplitMix64 {
    var state: UInt64
    mutating func nextU64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func nextUnitFloat() -> Float {
        let u = Double(nextU64() >> 40) / Double(1 << 24)
        return Float(u * 2.0 - 1.0)
    }
}

private func v100s2MakeClusteredVec(center: [Float], noise: Float, rng: inout V100S2SplitMix64) -> [Float] {
    var out = [Float](repeating: 0, count: center.count)
    for i in 0..<center.count {
        out[i] = center[i] + noise * rng.nextUnitFloat()
    }
    return v100s2Normalize(out)
}

private func v100s2WriteV1VecIndexFixture(at dir: URL, dim: Int, entries: [(uid: UInt64, vec: [Float])]) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let wordsPerBin = (dim + 63) / 64

    // 32-byte v1 header: magic(8) + ver(4) + dim(4) + words(4) + count(8) + reserved(4)
    var hdr = Data()
    hdr.append(Data("TRV_VEC1".utf8))
    var verLE = UInt32(1).littleEndian
    var dimLE = UInt32(dim).littleEndian
    var wpbLE = UInt32(wordsPerBin).littleEndian
    var cntLE = UInt64(entries.count).littleEndian
    var padLE = UInt32(0).littleEndian
    withUnsafeBytes(of: &verLE) { hdr.append(contentsOf: $0) }
    withUnsafeBytes(of: &dimLE) { hdr.append(contentsOf: $0) }
    withUnsafeBytes(of: &wpbLE) { hdr.append(contentsOf: $0) }
    withUnsafeBytes(of: &cntLE) { hdr.append(contentsOf: $0) }
    withUnsafeBytes(of: &padLE) { hdr.append(contentsOf: $0) }
    try hdr.write(to: dir.appendingPathComponent("header.bin"), options: .atomic)

    var uidsData = Data()
    var bitsData = Data()
    var scalesData = Data()
    var int8Data = Data()

    for (uid, rawVec) in entries {
        let v = v100s2Normalize(rawVec)
        var uLE = uid.littleEndian
        withUnsafeBytes(of: &uLE) { uidsData.append(contentsOf: $0) }

        var maxAbs: Float = 0
        for x in v { maxAbs = max(maxAbs, abs(x)) }
        let scale: Float = maxAbs > 1e-7 ? (maxAbs / 127.0) : (1.0 / 127.0)
        var sBits = scale.bitPattern.littleEndian
        withUnsafeBytes(of: &sBits) { scalesData.append(contentsOf: $0) }

        var words = [UInt64](repeating: 0, count: wordsPerBin)
        for (i, x) in v.enumerated() {
            if x >= 0 {
                words[i / 64] |= (UInt64(1) << (i % 64))
            }
            let q = Int8(max(-127, min(127, Int((x / scale).rounded()))))
            int8Data.append(UInt8(bitPattern: q))
        }
        for w in words {
            var wLE = w.littleEndian
            withUnsafeBytes(of: &wLE) { bitsData.append(contentsOf: $0) }
        }
    }

    try uidsData.write(to: dir.appendingPathComponent("uids.bin"), options: .atomic)
    try bitsData.write(to: dir.appendingPathComponent("bits.bin"), options: .atomic)
    try scalesData.write(to: dir.appendingPathComponent("scales.bin"), options: .atomic)
    try int8Data.write(to: dir.appendingPathComponent("int8.bin"), options: .atomic)
}

private func v100s2VecSearchJSON(
    ptr: OpaquePointer,
    dim: UInt32,
    queryVec: [Float]? = nil,
    reqObj: [String: Any]
) -> [String: Any]? {
    guard let data = try? JSONSerialization.data(withJSONObject: reqObj),
          let reqStr = String(data: data, encoding: .utf8)
    else { return nil }
    let raw: UnsafeMutablePointer<CChar>? = reqStr.withCString { rPtr in
        if let queryVec {
            return queryVec.withUnsafeBufferPointer { qBuf in
                trove_vec_search_scoped_rrf(ptr, qBuf.baseAddress, dim, rPtr)
            }
        }
        return trove_vec_search_scoped_rrf(ptr, nil, dim, rPtr)
    }
    return FFIJSON.decodeDict(raw)
}

private func v100s2SQLiteInt(dbPath: String, sql: String) -> Int {
    var db: OpaquePointer?
    guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        return -1
    }
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return -1 }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
    return Int(sqlite3_column_int64(stmt, 0))
}

// MARK: - Case 1: VecIndex v2 (v1->v2 Migration, RaBitQ/IVF, Vault Centroid Isolation, #77 DPP & Leiden)

@MainActor
private func runV100S2VecIndexV2RaBitQDPPAndVaultIsolation(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s2", name: "v100_s2_vec_index_v2_rabitq_dpp_and_vault_isolation") {
        let caseDir = try E2EProbeUtil.makeTempDir("v100_s2_vec_v2", under: tempRoot)
        let vecDir = caseDir.appendingPathComponent("vec_v2_idx", isDirectory: true)
        let dim = 64
        var rng = V100S2SplitMix64(state: 0x51A2_2026_0001)

        // 4 mutually orthogonal cluster centers (3 public + 1 extreme Private Vault direction)
        var c0 = [Float](repeating: 0, count: dim)
        var c1 = [Float](repeating: 0, count: dim)
        var c2 = [Float](repeating: 0, count: dim)
        var cVault = [Float](repeating: 0, count: dim)
        for i in 0..<16 { c0[i] = 1.0 }
        for i in 16..<32 { c1[i] = 1.0 }
        for i in 32..<48 { c2[i] = 1.0 }
        for i in 48..<64 { cVault[i] = 1.0 }
        c0 = v100s2Normalize(c0)
        c1 = v100s2Normalize(c1)
        c2 = v100s2Normalize(c2)
        cVault = v100s2Normalize(cVault)

        // 1. Write legacy v1 fixture (8 vectors) & open with trove_vec_open to verify seamless v1 -> v2 migration
        var v1Entries: [(uid: UInt64, vec: [Float])] = []
        for i in 0..<8 {
            let center = (i < 4) ? c0 : c1
            v1Entries.append((uid: UInt64(10_000 + i), vec: v100s2MakeClusteredVec(center: center, noise: 0.03, rng: &rng)))
        }
        try v100s2WriteV1VecIndexFixture(at: vecDir, dim: dim, entries: v1Entries)

        let rawPtr = try E2EProbeUtil.unwrap(
            vecDir.path.withCString { trove_vec_open($0, UInt32(dim)) },
            "trove_vec_open failed to open & migrate v1 fixture"
        )
        defer { trove_vec_free(rawPtr) }

        let hdrSize = (try? FileManager.default.attributesOfItem(atPath: vecDir.appendingPathComponent("header.bin").path)[.size] as? Int) ?? 0
        let hasRabitq = FileManager.default.fileExists(atPath: vecDir.appendingPathComponent("rabitq.bin").path)
        let statsAfterMig = try E2EProbeUtil.unwrap(
            v100s2VecSearchJSON(ptr: rawPtr, dim: UInt32(dim), reqObj: ["mode": "stats"]),
            "vec stats after v1->v2 migration failed"
        )
        let migData = FFIJSON.unwrapData(statsAfterMig)
        let fmtVer = FFIJSON.int(migData, "formatVersion") ?? 0
        let aliveAfterMig = FFIJSON.int(migData, "aliveCount") ?? 0
        try E2EProbeUtil.expect(
            fmtVer == 2 && hdrSize == 64 && hasRabitq && aliveAfterMig == 8,
            "v1->v2 migration invariant mismatch: ver=\(fmtVer) hdr=\(hdrSize)B rabitq=\(hasRabitq) alive=\(aliveAfterMig)"
        )

        // Check migrated vector cosine fidelity via #77 GET_F32_BATCH
        let checkUids: [UInt64] = [10_000, 10_005]
        var outF32 = [Float](repeating: 0, count: 2 * dim)
        var foundMask = [UInt8](repeating: 0, count: 2)
        let batchFound: Int32 = checkUids.withUnsafeBufferPointer { uBuf in
            outF32.withUnsafeMutableBufferPointer { fBuf in
                foundMask.withUnsafeMutableBufferPointer { mBuf in
                    var req = TroveVecBinaryReq()
                    req.op = TROVE_VEC_BIN_GET_F32_BATCH.rawValue
                    req.dim = UInt32(dim)
                    req.uids_ptr = uBuf.baseAddress
                    req.uids_len = uBuf.count
                    req.out_f32_ptr = fBuf.baseAddress
                    req.out_found_mask = mBuf.baseAddress
                    return trove_vec_transfer_binary(rawPtr, &req)
                }
            }
        }
        let cosMig0 = v100s2Dot(Array(outF32[0..<dim]), v1Entries[0].vec)
        let cosMig5 = v100s2Dot(Array(outF32[dim..<(2 * dim)]), v1Entries[5].vec)
        try E2EProbeUtil.expect(
            batchFound == 2 && foundMask == [1, 1] && cosMig0 > 0.98 && cosMig5 > 0.98,
            "v1->v2 vector fidelity degraded: found=\(batchFound) cos0=\(cosMig0) cos5=\(cosMig5)"
        )

        // 2. Seed 2,100 public vectors (3 clusters x 700, with dense burst near c0) + 40 extreme Private Vault vectors
        var pubUids: [UInt64] = []
        var pubFlat: [Float] = []
        pubUids.reserveCapacity(2100)
        pubFlat.reserveCapacity(2100 * dim)
        let centers = [c0, c1, c2]
        for ci in 0..<3 {
            for j in 0..<700 {
                let uid = UInt64(100_000 + ci * 10_000 + j)
                let noise: Float = (ci == 0 && j < 20) ? 0.004 : 0.06
                let v = v100s2MakeClusteredVec(center: centers[ci], noise: noise, rng: &rng)
                pubUids.append(uid)
                pubFlat.append(contentsOf: v)
            }
        }
        var vaultUids: [UInt64] = []
        var vaultFlat: [Float] = []
        for j in 0..<40 {
            vaultUids.append(UInt64(900_000 + j))
            vaultFlat.append(contentsOf: v100s2MakeClusteredVec(center: cVault, noise: 0.02, rng: &rng))
        }

        let allUpsertUids = pubUids + vaultUids
        let allUpsertFlat = pubFlat + vaultFlat
        let upCount: Int32 = allUpsertUids.withUnsafeBufferPointer { uBuf in
            allUpsertFlat.withUnsafeBufferPointer { vBuf in
                trove_vec_upsert_batch(rawPtr, uBuf.baseAddress, vBuf.baseAddress, allUpsertUids.count, UInt32(dim))
            }
        }
        try E2EProbeUtil.expect(upCount == Int32(allUpsertUids.count), "upsert expected \(allUpsertUids.count), got \(upCount)")

        // 3. Mark Private Vault UIDs excluded from IVF centroids + compact via #77 op=5 (SET_CENTROID_EXCLUDED)
        let exclRet: Int32 = vaultUids.withUnsafeBufferPointer { uBuf in
            var req = TroveVecBinaryReq()
            req.op = TROVE_VEC_BIN_SET_CENTROID_EXCLUDED.rawValue
            req.dim = UInt32(dim)
            req.uids_ptr = uBuf.baseAddress
            req.uids_len = uBuf.count
            req.top_k = 2 // replace
            req.coarse_k = 1 // trigger compact + IVF build
            return trove_vec_transfer_binary(rawPtr, &req)
        }
        try E2EProbeUtil.expect(exclRet == 40, "#77 SET_CENTROID_EXCLUDED expected 40, got \(exclRet)")

        let statsIVF = try E2EProbeUtil.unwrap(
            v100s2VecSearchJSON(ptr: rawPtr, dim: UInt32(dim), reqObj: ["mode": "stats"]),
            "vec stats after IVF compact failed"
        )
        let ivfData = FFIJSON.unwrapData(statsIVF)
        let ivfBuckets = FFIJSON.int(ivfData, "ivfBuckets") ?? 0
        let ivfBucketedSlots = FFIJSON.int(ivfData, "ivfBucketedSlots") ?? 0
        let centroidExcluded = FFIJSON.int(ivfData, "centroidExcludedCount") ?? 0
        let hasVaultExclFile = FileManager.default.fileExists(atPath: vecDir.appendingPathComponent("vault_excl.bin").path)
        let expectedPublicSlots = 8 + 2100
        try E2EProbeUtil.expect(
            ivfBuckets > 0
                && centroidExcluded == 40
                && ivfBucketedSlots == expectedPublicSlots
                && hasVaultExclFile,
            "IVF/Vault isolation mismatch: buckets=\(ivfBuckets) bucketed=\(ivfBucketedSlots)/\(expectedPublicSlots) excl=\(centroidExcluded) file=\(hasVaultExclFile)"
        )

        // 4. Verify Vault 0-leak retrieval when querying directly along Vault center with excludeUids
        let vaultSet = Set(vaultUids)
        let lockedSearch = try E2EProbeUtil.unwrap(
            v100s2VecSearchJSON(
                ptr: rawPtr,
                dim: UInt32(dim),
                queryVec: cVault,
                reqObj: [
                    "topK": 30,
                    "coarseK": 256,
                    "excludeUids": vaultUids,
                ]
            ),
            "locked vault search failed"
        )
        let lockedHits = FFIJSON.dictArray(FFIJSON.unwrapData(lockedSearch), "hits") ?? []
        let vaultLeaks = lockedHits.compactMap { FFIJSON.uint64($0, "itemUid", "uid") }.filter { vaultSet.contains($0) }.count
        try E2EProbeUtil.expect(vaultLeaks == 0, "Vault centroid/search isolation leaked \(vaultLeaks) vault UIDs")

        // Verify IVF retrieval accuracy along c0 (top hit must come from cluster 0)
        let c0Search = try E2EProbeUtil.unwrap(
            v100s2VecSearchJSON(ptr: rawPtr, dim: UInt32(dim), queryVec: c0, reqObj: ["topK": 10, "excludeUids": vaultUids]),
            "c0 IVF search failed"
        )
        let c0Hits = FFIJSON.dictArray(FFIJSON.unwrapData(c0Search), "hits") ?? []
        let c0TopUid = c0Hits.first.flatMap { FFIJSON.uint64($0, "itemUid", "uid") } ?? 0
        let c0TopCos = c0Hits.first.flatMap { FFIJSON.float($0, "cosine") } ?? 0
        try E2EProbeUtil.expect(
            c0Hits.count == 10 && c0TopCos > 0.90 && (c0TopUid >= 100_000 && c0TopUid < 110_000 || c0TopUid >= 10_000 && c0TopUid < 10_004),
            "IVF c0 search accuracy failed: count=\(c0Hits.count) topUid=\(c0TopUid) topCos=\(c0TopCos)"
        )

        // 5. Verify #77 op=4 (TROVE_VEC_BIN_SEARCH_DPP) in Diversify & Warburg modes
        var dppHits = [TroveVecBinaryHit](repeating: TroveVecBinaryHit(), count: 16)
        let dppCount: Int32 = c0.withUnsafeBufferPointer { qBuf in
            pubUids.withUnsafeBufferPointer { sBuf in
                dppHits.withUnsafeMutableBufferPointer { outBuf in
                    var req = TroveVecBinaryReq()
                    req.op = TROVE_VEC_BIN_SEARCH_DPP.rawValue
                    req.dim = UInt32(dim)
                    req.query_vec_f32 = qBuf.baseAddress
                    req.scope_uids_ptr = sBuf.baseAddress
                    req.scope_uids_len = sBuf.count
                    req.top_k = 12
                    req.coarse_k = 256
                    req.min_score = -.infinity
                    req.vec_weight = 2.0 // beta
                    req.lex_weight = 1.0 // Warburg resonance mode (neighbors + antithesis)
                    req.out_hits_ptr = outBuf.baseAddress
                    req.out_hits_cap = outBuf.count
                    return trove_vec_transfer_binary(rawPtr, &req)
                }
            }
        }
        let activeDppHits = Array(dppHits.prefix(max(0, Int(dppCount))))
        let hasNeighborRole = activeDppHits.contains(where: { $0.fts_rank == 2 })
        let hasAntithesisRole = activeDppHits.contains(where: { $0.fts_rank == 3 })
        let dppVaultLeaks = activeDppHits.filter { vaultSet.contains($0.item_uid) }.count
        try E2EProbeUtil.expect(
            dppCount == 12 && hasNeighborRole && hasAntithesisRole && dppVaultLeaks == 0,
            "#77 SEARCH_DPP Warburg failed: count=\(dppCount) neighbor=\(hasNeighborRole) antithesis=\(hasAntithesisRole) vaultLeaks=\(dppVaultLeaks)"
        )

        // 6. Verify #77 op=3 (TROVE_VEC_BIN_CLUSTER_GRAPH) SNN + Leiden on 60 vectors (20 from each of 3 clusters)
        var clusterInput: [UInt64] = []
        for ci in 0..<3 {
            for j in 0..<20 {
                clusterInput.append(UInt64(100_000 + ci * 10_000 + j))
            }
        }
        var clusterOut = [TroveVecBinaryHit](repeating: TroveVecBinaryHit(), count: clusterInput.count)
        let clWritten: Int32 = clusterInput.withUnsafeBufferPointer { uBuf in
            clusterOut.withUnsafeMutableBufferPointer { outBuf in
                var req = TroveVecBinaryReq()
                req.op = TROVE_VEC_BIN_CLUSTER_GRAPH.rawValue
                req.dim = UInt32(dim)
                req.uids_ptr = uBuf.baseAddress
                req.uids_len = uBuf.count
                req.top_k = 12 // knn_k
                req.coarse_k = 16 // max_clusters
                req.min_score = 0.50 // min_cosine
                req.vec_weight = 1.0 // resolution
                req.out_hits_ptr = outBuf.baseAddress
                req.out_hits_cap = outBuf.count
                return trove_vec_transfer_binary(rawPtr, &req)
            }
        }
        let clAssigned = Array(clusterOut.prefix(max(0, Int(clWritten))))
        let distinctClusters = Set(clAssigned.map(\.vec_rank).filter { $0 > 0 })
        let medoidCount = clAssigned.filter { $0.fts_rank == 1 }.count
        try E2EProbeUtil.expect(
            clWritten >= 45 && distinctClusters.count >= 3 && medoidCount == distinctClusters.count,
            "#77 CLUSTER_GRAPH Leiden failed: written=\(clWritten)/60 clusters=\(distinctClusters.count) medoids=\(medoidCount)"
        )

        return ProbeCaseOutcome(
            detail: "VecIndex v2 PASS: v1->v2(hdr=64B,cos=\(String(format: "%.3f", cosMig0))), IVF(buckets=\(ivfBuckets),pub=\(ivfBucketedSlots),vaultExcl=40,leaks=0), #77 DPP(warburg=\(dppCount)), Leiden(clusters=\(distinctClusters.count),assigned=\(clWritten)/60)",
            metrics: [
                "format_version": fmtVer,
                "v1_mig_cos": Double(cosMig0),
                "ivf_buckets": ivfBuckets,
                "ivf_bucketed_slots": ivfBucketedSlots,
                "vault_centroid_excluded": centroidExcluded,
                "vault_leaks": vaultLeaks + dppVaultLeaks,
                "dpp_warburg_hits": Int(dppCount),
                "leiden_clusters": distinctClusters.count,
                "leiden_assigned": Int(clWritten),
            ]
        )
    }
}

// MARK: - Case 2: Sliced-W2 + OKLab OT, Dynamic `conditions_schema` & MUS Counterfactual Relaxation

@MainActor
private func runV100S2ColorOTAndNeuroSymbolicMUS(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s2", name: "v100_s2_color_ot_and_neuro_symbolic_mus") {
        let caseDir = try E2EProbeUtil.makeTempDir("v100_s2_color_mus", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "ColorOTMUS")

        struct ColorSpec {
            let name: String
            let w: Int
            let h: Int
            let r: UInt8
            let g: UInt8
            let b: UInt8
            let star: Int
        }
        let specs: [ColorSpec] = [
            ColorSpec(name: "crimson_hero_a.png", w: 256, h: 192, r: 220, g: 32, b: 36, star: 5),
            ColorSpec(name: "crimson_hero_b.png", w: 320, h: 240, r: 214, g: 40, b: 42, star: 5),
            ColorSpec(name: "cobalt_night_a.png", w: 256, h: 192, r: 26, g: 68, b: 224, star: 5),
            ColorSpec(name: "cobalt_night_b.png", w: 320, h: 240, r: 34, g: 76, b: 218, star: 4),
            ColorSpec(name: "emerald_leaf_a.png", w: 240, h: 240, r: 28, g: 186, b: 72, star: 3),
            ColorSpec(name: "emerald_leaf_b.png", w: 200, h: 200, r: 36, g: 178, b: 80, star: 3),
            ColorSpec(name: "amber_glow_a.png", w: 180, h: 120, r: 238, g: 174, b: 24, star: 2),
            ColorSpec(name: "amber_glow_b.png", w: 180, h: 120, r: 232, g: 164, b: 32, star: 2),
        ]

        var paths: [String] = []
        for sp in specs {
            let url = caseDir.appendingPathComponent(sp.name)
            try E2EProbeUtil.expect(
                E2EProbeUtil.writeSyntheticImage(to: url, width: sp.w, height: sp.h, r: sp.r, g: sp.g, b: sp.b, type: .png),
                "failed writing \(sp.name)"
            )
            paths.append(url.path)
        }

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }
        let imported = E2EProbeUtil.importFiles(paths, into: appState)
        try E2EProbeUtil.expect(imported.count == specs.count, "expected \(specs.count) imported images, got \(imported.count)")

        // Assign star ratings by name
        var idByName: [String: String] = [:]
        for idx in 0..<lib.itemCount {
            if let brief = lib.itemBrief(itemIdx: UInt32(idx)) {
                idByName[brief.name] = brief.id
            }
        }
        for sp in specs {
            let stem = (sp.name as NSString).deletingPathExtension
            if let aid = idByName[stem] ?? idByName[sp.name] {
                _ = lib.runActionOK(name: "item.batch_update", params: ["ids": [aid], "star": sp.star])
            }
        }
        lib.reload()

        let redA = try E2EProbeUtil.unwrap(idByName["crimson_hero_a"] ?? idByName["crimson_hero_a.png"], "missing crimson_hero_a")
        let redB = try E2EProbeUtil.unwrap(idByName["crimson_hero_b"] ?? idByName["crimson_hero_b.png"], "missing crimson_hero_b")
        let blueA = try E2EProbeUtil.unwrap(idByName["cobalt_night_a"] ?? idByName["cobalt_night_a.png"], "missing cobalt_night_a")

        // 1. Sliced-W2 + OKLab OT Similar & Barycenter via zero-slot `sort == "__oklab_ot__"`
        let simReq = try E2EProbeUtil.unwrap(
            FFIJSON.encode(["op": "similar", "itemId": redA, "limit": 6], context: "ot.sim"),
            "encode ot.sim failed"
        )
        let simQ = try E2EProbeUtil.unwrap(
            lib.runQueryV2(sort: "__oklab_ot__", conditionsJSON: simReq),
            "runQueryV2(__oklab_ot__ similar) failed"
        )
        let simFacets = try E2EProbeUtil.unwrap(lib.queryFacetsDict(query: simQ), "ot.sim facets nil")
        let simHits = FFIJSON.dictArray(simFacets, "hits") ?? []
        let topSimId = simHits.first.flatMap { FFIJSON.str($0, "itemId") } ?? ""
        let topSimDist = simHits.first.flatMap { FFIJSON.double($0, "otDistSq") } ?? 99.0
        try E2EProbeUtil.expect(
            simHits.count >= 4 && topSimId == redB && topSimDist < 0.02,
            "OKLab OT similar failed: top=\(topSimId) expected=\(redB) distSq=\(topSimDist)"
        )

        let baryReq = try E2EProbeUtil.unwrap(
            FFIJSON.encode(["op": "barycenter", "itemIds": [redA, blueA], "k": 4, "searchLimit": 4], context: "ot.bary"),
            "encode ot.bary failed"
        )
        let baryQ = try E2EProbeUtil.unwrap(
            lib.runQueryV2(sort: "__oklab_ot__", conditionsJSON: baryReq),
            "runQueryV2(__oklab_ot__ barycenter) failed"
        )
        let baryFacets = try E2EProbeUtil.unwrap(lib.queryFacetsDict(query: baryQ), "ot.bary facets nil")
        let barySwatches = FFIJSON.dictArray(baryFacets, "swatches", "palette") ?? []
        let barySig = FFIJSON.numArray(baryFacets, "signature128", "slicedW2Signature", "vector") ?? []
        let baryHits = FFIJSON.dictArray(baryFacets, "hits") ?? []
        try E2EProbeUtil.expect(
            !barySwatches.isEmpty && barySig.count == 128 && !baryHits.isEmpty,
            "OKLab OT barycenter failed: swatches=\(barySwatches.count) sig128=\(barySig.count) hits=\(baryHits.count)"
        )

        // 2. Dynamic `conditions_schema` via BOTH `workflowGet("conditions_schema")` and `sort == "__conditions_schema__"`
        let wfSchema = try E2EProbeUtil.unwrap(
            lib.workflowGet(section: "conditions_schema"),
            "workflowGet(conditions_schema) returned nil"
        )
        try E2EProbeUtil.expect(FFIJSON.isSuccess(wfSchema), "workflowGet(conditions_schema) not success")
        let wfData = FFIJSON.unwrapData(wfSchema)
        let wfPropCount = FFIJSON.int(wfData, "propertyCount") ?? 0
        let wfCatalog = FFIJSON.dictArray(wfData, "catalog") ?? []
        let wfDraft = (wfData["schema"] as? [String: Any])?["$schema"] as? String ?? ""
        let qSchema = try E2EProbeUtil.unwrap(
            lib.runQueryV2(sort: "__conditions_schema__"), "conditions query unavailable"
        )
        let facets = try E2EProbeUtil.unwrap(lib.queryFacetsDict(query: qSchema), "conditions catalog unavailable")
        let queryCatalog = FFIJSON.dictArray(facets, "catalog") ?? []
        let vlmCatalog = VLMCopilotEngine.syncDynamicConditionsSchema(from: lib)
        let fields = Set(wfCatalog.compactMap { $0["property"] as? String })
        try E2EProbeUtil.expect(
            !fields.isEmpty && fields.count == wfCatalog.count && wfPropCount == fields.count
                && wfDraft.contains("2020-12") && VLMCopilotEngine.activeSchemaSourceLabel == "rust.conditions_schema",
            "Invalid workflow catalog or VLM source: \(wfPropCount) fields, \(fields.count) unique, \(wfDraft)"
        )
        for (channel, names) in [
            ("query", queryCatalog.compactMap { $0["property"] as? String }),
            ("VLM", vlmCatalog.map(\.name)),
        ] {
            let diff = fields.symmetricDifference(names)
            try E2EProbeUtil.expect(
                diff.isEmpty && names.count == fields.count,
                "\(channel) catalog mismatch: \(diff.sorted()), \(names.count) entries, \(fields.count) expected"
            )
        }
        try E2EProbeUtil.expect(
            Int(qSchema.total) == fields.count && queryCatalog.count == fields.count
                && FFIJSON.int(facets, "propertyCount") == fields.count,
            "Inconsistent conditions totals: query=\(qSchema.total), catalog=\(queryCatalog.count)"
        )
        for (property, method) in [("rating", "equal"), ("sharpScore", ">="), ("toneClass", "equal")] {
            let entry = vlmCatalog.first { $0.name == property }
            try E2EProbeUtil.expect(
                entry?.allowedMethods.contains(method) == true, "Missing VLM filter: \(property) \(method)"
            )
        }

        // 3. MUS Counterfactual Relaxation recovering real hits from 0-hit query
        let overConstrained: [[String: Any]] = [[
            "match": "AND",
            "rules": [
                ["property": "rating", "method": "gte", "value": 5],
                ["property": "ext", "method": "equal", "value": "png"],
                ["property": "width", "method": "gte", "value": 4096],
            ],
        ]]
        let overJSON = try E2EProbeUtil.unwrap(
            FFIJSON.encode(overConstrained, context: "mus.over"),
            "encode MUS conditions failed"
        )
        let baseCnt = lib.queryMatchCount(conditionsJSON: overJSON) ?? -1
        try E2EProbeUtil.expect(baseCnt == 0, "expected 0 base hits for over-constrained query, got \(baseCnt)")

        let musQ = try E2EProbeUtil.unwrap(
            lib.runQueryV2(sort: "__mus_relax__", conditionsJSON: overJSON),
            "runQueryV2(__mus_relax__) returned nil"
        )
        let musDict = try E2EProbeUtil.unwrap(lib.queryFacetsDict(query: musQ), "MUS facets nil")
        let isZeroHit = FFIJSON.bool(musDict, "isZeroHit") ?? false
        let elapsedUs = FFIJSON.int64(musDict, "elapsedUs") ?? -1
        let suggestions = FFIJSON.dictArray(musDict, "suggestions") ?? []
        try E2EProbeUtil.expect(
            isZeroHit && !suggestions.isEmpty && elapsedUs >= 0,
            "MUS diagnosis failed: isZeroHit=\(isZeroHit) suggestions=\(suggestions.count) elapsedUs=\(elapsedUs)"
        )

        // Apply the top suggestion's `relaxedConditions` and confirm it recovers real hits matching `recoveredCount`
        let topSug = try E2EProbeUtil.unwrap(suggestions.first, "missing top MUS suggestion")
        let expectedRecovered = FFIJSON.int(topSug, "recoveredCount") ?? 0
        let relaxedObj = try E2EProbeUtil.unwrap(topSug["relaxedConditions"], "missing relaxedConditions in MUS suggestion")
        let relaxedData = try JSONSerialization.data(withJSONObject: relaxedObj)
        let relaxedJSON = try E2EProbeUtil.unwrap(String(data: relaxedData, encoding: .utf8), "relaxed JSON utf8 failed")
        let actualRecovered = lib.queryMatchCount(conditionsJSON: relaxedJSON) ?? 0
        try E2EProbeUtil.expect(
            expectedRecovered > 0 && actualRecovered == expectedRecovered,
            "MUS relaxedConditions replay mismatch: expected=\(expectedRecovered) actual=\(actualRecovered)"
        )

        // Compare every batched swatch against a regular query, including a
        // selected exclusion. A slightly lower rating must outrank dropping shape.
        let bar = FilterScentAndMUSStore()
        appState.filters.excludedColorHexes = [PaletteFilterPreset.presets[0].hex.lowercased()]
        appState.runQueryAndLayout()
        bar.refreshScentIfNeeded(appState: appState)
        let ready = await E2EProbeUtil.waitUntil(timeout: 3) {
            bar.colorCounts.count == PaletteFilterPreset.presets.count
        }
        try E2EProbeUtil.expect(ready, "missing palette counts: \(bar.colorCounts)")
        for color in PaletteFilterPreset.presets {
            var filters = appState.filters
            filters.colorHex = color.hex
            filters.excludedColorHexes.removeAll { $0.caseInsensitiveCompare(color.hex) == .orderedSame }
            let expected = lib.queryMatchCount(conditionsJSON: filters.buildConditionsJSON())
            try E2EProbeUtil.expect(bar.colorCounts[color.hex] == expected, "wrong count for \(color.hex)")
        }
        appState.filters.clear()
        appState.filters.minRating = 4
        appState.filters.shape = .square
        appState.runQueryAndLayout()
        try E2EProbeUtil.expect(appState.matchedTotal == 0, "expected zero four-star squares")
        bar.refreshMUSIfNeeded(appState: appState)
        _ = await E2EProbeUtil.waitUntil(timeout: 3) { !bar.isProbingMUS }
        let top = try E2EProbeUtil.unwrap(bar.musSuggestions.first, "no filter suggestions")
        try E2EProbeUtil.expect(top.id == "relax.rating.3" && top.projectedCount == 2,
                                "wrong first suggestion \(top.id) -> \(top.projectedCount)")
        bar.apply(top, appState: appState)
        try E2EProbeUtil.expect(appState.matchedTotal == top.projectedCount, "suggestion replay count mismatch")

        appState.filters.clear()
        appState.filters.shape = .landscape
        appState.searchText = "star>=4 -star:5"
        appState.runQueryAndLayout()
        @MainActor func matchedIds() -> Set<String> {
            guard let q = appState.queryHandle else { return [] }
            return Set((0..<q.total).compactMap { pos in
                q.itemIdx(at: pos).flatMap { lib.itemId(itemIdx: $0) }
            })
        }
        let beforeSave = matchedIds()
        let blueB = try E2EProbeUtil.unwrap(idByName["cobalt_night_b"] ?? idByName["cobalt_night_b.png"], "missing four-star photo")
        try E2EProbeUtil.expect(beforeSave == [blueB], "unexpected star query hits \(beforeSave)")
        let created = await appState.saveCurrentFilterAsSmartFolder(name: "FourStarLandscapes")
        try E2EProbeUtil.expect(created && appState.smartFolders.contains { $0.name == "FourStarLandscapes" },
                                "smart folder missing from sidebar immediately after save")
        appState.searchText = ""
        appState.filters.clear()
        lib.reload()
        appState.refreshSummary()
        let saved = try E2EProbeUtil.unwrap(appState.smartFolders.first { $0.name == "FourStarLandscapes" }, "saved folder not found")
        appState.setScope(.smartFolder(saved.id))
        try E2EProbeUtil.expect(matchedIds() == beforeSave, "saved folder replay mismatch \(saved.conditions)")

        return ProbeCaseOutcome(
            detail: "Color OT + Dynamic Schema + MUS PASS: OT top=\(topSimId)(d2=\(String(format: "%.5f", topSimDist)))/bary128=OK, schema=\(fields.count)(\(VLMCopilotEngine.activeSchemaSourceLabel)), MUS=\(elapsedUs)us recovered=\(actualRecovered) hits",
            metrics: [
                "ot_top_dist_sq": topSimDist,
                "ot_bary_swatches": barySwatches.count,
                "ot_bary_sig_dim": barySig.count,
                "schema_property_count": wfPropCount,
                "mus_elapsed_us": Int(elapsedUs),
                "mus_suggestions": suggestions.count,
                "mus_recovered_hits": actualRecovered,
                "swatches_verified": bar.colorCounts.count,
                "relaxed_square_hits": top.projectedCount,
                "saved_folder_hits": beforeSave.count,
            ]
        )
    }
}

// MARK: - Case 3: Schema v4 Graph, Trails, Refs, Appearances (Vault 0-Leak) & Format Aging Radar

@MainActor
private func runV100S2GraphTrailsRefsAndFormatAging(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s2", name: "v100_s2_graph_trails_refs_and_format_aging") {
        let caseDir = try E2EProbeUtil.makeTempDir("v100_s2_graph_trails", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "GraphTrailsAging")

        // 3 public assets across Low (png), High (psd), Legacy (flv) format obsolescence tiers + 1 Private Vault asset
        let pngURL = caseDir.appendingPathComponent("archival_safe.png")
        let psdURL = caseDir.appendingPathComponent("layered_comp.psd")
        let legacyURL = caseDir.appendingPathComponent("legacy_clip.flv")
        let vaultURL = caseDir.appendingPathComponent("vault_private_ref.png")

        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: pngURL, width: 128, height: 128, r: 80, g: 160, b: 220, type: .png),
            "failed writing archival_safe.png"
        )
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: vaultURL, width: 96, height: 96, r: 190, g: 40, b: 140, type: .png),
            "failed writing vault_private_ref.png"
        )
        // Minimal valid PSD header ("8BPS" + v1 + 3ch + 16x16 + 8bpc + RGB)
        var psdData = Data("8BPS".utf8)
        psdData.append(contentsOf: [0x00, 0x01, 0, 0, 0, 0, 0, 0, 0x00, 0x03, 0, 0, 0, 16, 0, 0, 0, 16, 0, 8, 0, 3])
        psdData.append(Data(repeating: 0, count: 64))
        try psdData.write(to: psdURL, options: .atomic)
        // Minimal valid FLV header ("FLV" v1 flags=0x05 headerSize=9 + prevTagSize=0)
        var flvData = Data("FLV".utf8)
        flvData.append(contentsOf: [0x01, 0x05, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0x00])
        try flvData.write(to: legacyURL, options: .atomic)

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }
        // Create Private Vault folder, import public & vault assets cleanly, and register vault_folders
        let vaultFolderId = try E2EProbeUtil.unwrap(
            E2EProbeUtil.createFolder(name: "SecretVault", in: appState),
            "failed to create SecretVault folder"
        )
        let impPub = E2EProbeUtil.importFiles([pngURL.path, psdURL.path, legacyURL.path], into: appState)
        let impVault = E2EProbeUtil.importFiles([vaultURL.path], into: appState, folderId: vaultFolderId)
        try E2EProbeUtil.expect(impPub.count == 3 && impVault.count == 1, "expected 3 public + 1 vault assets, got pub=\(impPub.count) vault=\(impVault.count)")

        var idByStem: [String: String] = [:]
        for idx in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(idx)) {
                idByStem[b.name] = b.id
            }
        }
        let pngId = try E2EProbeUtil.unwrap(idByStem["archival_safe"], "missing archival_safe")
        let psdId = try E2EProbeUtil.unwrap(idByStem["layered_comp"], "missing layered_comp")
        let legacyId = try E2EProbeUtil.unwrap(idByStem["legacy_clip"], "missing legacy_clip")
        let vaultId = impVault[0]

        let vfSet = lib.workflowMutate(op: "vault_folders.set", payload: ["folderIds": [vaultFolderId]])
        try E2EProbeUtil.expect(FFIJSON.isSuccess(vfSet), "vault_folders.set failed")
        lib.reload()

        // 1. Moodboard + `moodboard_edges` + `asset_links` sync + tombstone on delete
        let mbRes = lib.workflowMutate(
            op: "moodboard.upsert",
            payload: [
                "id": "MB_S2",
                "name": "Stage2 Atlas",
                "nodes": [
                    ["id": "N_PNG", "assetId": pngId, "x": 0.0, "y": 0.0, "w": 200.0, "h": 200.0],
                    ["id": "N_PSD", "assetId": psdId, "x": 320.0, "y": 0.0, "w": 200.0, "h": 200.0],
                    ["id": "N_VLT", "assetId": vaultId, "x": 640.0, "y": 0.0, "w": 200.0, "h": 200.0],
                ],
            ]
        )
        try E2EProbeUtil.expect(FFIJSON.isSuccess(mbRes), "moodboard.upsert MB_S2 failed")

        let edgeUp = try E2EProbeUtil.unwrap(
            lib.upsertMoodboardEdge(MoodboardEdgeRecord(
                id: "EDGE_1",
                boardId: "MB_S2",
                fromNodeId: "N_PNG",
                toNodeId: "N_PSD",
                relationKind: "derived",
                label: "Source Comp",
                colorHex: "#38BDF8",
                syncAssetLink: true
            )),
            "upsertMoodboardEdge EDGE_1 failed"
        )
        try E2EProbeUtil.expect(edgeUp.syncedAssetLink, "expected syncAssetLink == true")

        let edgesAfterAdd = lib.getMoodboardEdges(boardId: "MB_S2") ?? []
        let linksRaw = lib.workflowGet(section: "asset_links:\(pngId)")
        let linksArr = linksRaw.flatMap { FFIJSON.dictArray(FFIJSON.unwrapData($0), "links") } ?? []
        try E2EProbeUtil.expect(
            edgesAfterAdd.count == 1 && linksArr.contains(where: { FFIJSON.str($0, "dstAssetId", "dst_asset_id") == psdId }),
            "moodboard_edges -> asset_links sync missing: edges=\(edgesAfterAdd.count) links=\(linksArr.count)"
        )

        // Delete edge -> verify tombstones recorded in `sync_tombstones` (`edge:moodboard_edge` + `edge:asset_link`)
        let delOK = lib.deleteMoodboardEdge(id: "EDGE_1")
        _ = lib.checkpoint(truncate: false)
        let edgesAfterDel = lib.getMoodboardEdges(boardId: "MB_S2") ?? []
        let catPath = libURL.appendingPathComponent("catalog.sqlite").path
        let tombCount = v100s2SQLiteInt(
            dbPath: catPath,
            sql: "SELECT COUNT(*) FROM sync_tombstones WHERE entity_type = 'edge:moodboard_edge' AND entity_id = 'MB_S2' AND edge_key = 'EDGE_1';"
        )
        let linkTombCount = v100s2SQLiteInt(
            dbPath: catPath,
            sql: "SELECT COUNT(*) FROM sync_tombstones WHERE entity_type = 'edge:asset_link';"
        )
        try E2EProbeUtil.expect(
            delOK && edgesAfterDel.isEmpty && tombCount >= 1 && linkTombCount >= 1,
            "moodboard_edge.delete tombstone check failed: delOK=\(delOK) edges=\(edgesAfterDel.count) edgeTomb=\(tombCount) linkTomb=\(linkTombCount)"
        )

        // Re-create edge for appearance aggregation
        _ = lib.upsertMoodboardEdge(MoodboardEdgeRecord(
            id: "EDGE_2",
            boardId: "MB_S2",
            fromNodeId: "N_PNG",
            toNodeId: "N_PSD",
            relationKind: "related",
            label: "Active Link",
            colorHex: "#38BDF8",
            syncAssetLink: true
        ))

        // 2. `asset_refs` CRUD + Vault filtering on `asset_refs_by_uri`
        let sharedUri = "obsidian://open?vault=Studio&file=MoodBrief.md"
        let pubRef = try E2EProbeUtil.unwrap(
            lib.upsertAssetRef(AssetRefRecord(
                id: "REF_PUB",
                assetId: pngId,
                refKind: "obsidian_note",
                targetUri: sharedUri,
                title: "Mood Brief",
                note: "Hero reference"
            )),
            "upsertAssetRef REF_PUB failed"
        )
        _ = lib.upsertAssetRef(AssetRefRecord(
            id: "REF_VLT",
            assetId: vaultId,
            refKind: "obsidian_note",
            targetUri: sharedUri,
            title: "Secret Note"
        ))
        let refsByUri = lib.getAssetRefsByUri(sharedUri) ?? []
        try E2EProbeUtil.expect(
            pubRef.id == "REF_PUB"
                && refsByUri.count == 1
                && refsByUri[0].assetId == pngId
                && !refsByUri.contains(where: { $0.assetId == vaultId }),
            "asset_refs_by_uri Vault isolation failed: count=\(refsByUri.count)"
        )

        // 3. Branchable `visual_trails` / `trail_steps` tree
        let trail = try E2EProbeUtil.unwrap(
            lib.createVisualTrail(id: "TRAIL_S2", name: "Optical Lineage", description: "Stage 2 branch check"),
            "createVisualTrail failed"
        )
        let s1 = try E2EProbeUtil.unwrap(
            lib.addTrailStep(id: "STEP_1", trailId: trail.id, assetId: pngId, note: "Root safe PNG"),
            "addTrailStep STEP_1 failed"
        )
        let s2a = try E2EProbeUtil.unwrap(
            lib.addTrailStep(id: "STEP_2A", trailId: trail.id, parentStepId: s1.id, assetId: psdId, note: "Branch A: PSD"),
            "addTrailStep STEP_2A failed"
        )
        let s2b = try E2EProbeUtil.unwrap(
            lib.addTrailStep(id: "STEP_2B", trailId: trail.id, parentStepId: s1.id, assetId: legacyId, note: "Branch B: FLV"),
            "addTrailStep STEP_2B failed"
        )
        let trailsList = lib.listVisualTrails() ?? []
        let trailDetail = try E2EProbeUtil.unwrap(lib.getVisualTrail(id: trail.id), "getVisualTrail failed")
        let rootChildren = trailDetail.tree.first?.children.count ?? 0
        try E2EProbeUtil.expect(
            trailsList.contains(where: { $0.id == trail.id && $0.stepCount == 3 && $0.branchCount >= 1 })
                && trailDetail.steps.count == 3
                && rootChildren == 2
                && s2a.parentStepId == s1.id && s2b.parentStepId == s1.id,
            "visual_trails branch tree mismatch: steps=\(trailDetail.steps.count) rootChildren=\(rootChildren)"
        )

        // 4. `asset_appearances` aggregation & Vault 0-leak
        let pubApp = try E2EProbeUtil.unwrap(lib.getAssetAppearances(assetId: pngId), "getAssetAppearances(pngId) failed")
        try E2EProbeUtil.expect(
            !pubApp.filtered
                && !pubApp.moodboards.isEmpty
                && !pubApp.visualTrails.isEmpty
                && !pubApp.assetRefs.isEmpty
                && !pubApp.assetLinks.isEmpty,
            "public asset_appearances incomplete: mb=\(pubApp.moodboards.count) tr=\(pubApp.visualTrails.count) refs=\(pubApp.assetRefs.count) links=\(pubApp.assetLinks.count)"
        )
        let vaultApp = try E2EProbeUtil.unwrap(lib.getAssetAppearances(assetId: vaultId), "getAssetAppearances(vaultId) failed")
        try E2EProbeUtil.expect(
            vaultApp.filtered
                && vaultApp.moodboards.isEmpty
                && vaultApp.visualTrails.isEmpty
                && vaultApp.assetRefs.isEmpty
                && vaultApp.assetLinks.isEmpty,
            "Vault asset_appearances leaked metadata: filtered=\(vaultApp.filtered) mb=\(vaultApp.moodboards.count) refs=\(vaultApp.assetRefs.count)"
        )

        // 5. `preservation_summary` & Format Obsolescence Radar (Low + High + Legacy)
        let scrubRep = lib.runPreservationScrub()
        let presSum = try E2EProbeUtil.unwrap(lib.getPreservationSummary(), "getPreservationSummary failed")
        let psdDetail = try E2EProbeUtil.unwrap(lib.getAssetPreservation(assetId: psdId), "getAssetPreservation(psd) failed")
        let legacyDetail = try E2EProbeUtil.unwrap(lib.getAssetPreservation(assetId: legacyId), "getAssetPreservation(flv) failed")
        try E2EProbeUtil.expect(
            presSum.formatLow.assetCount >= 1
                && presSum.formatHigh.assetCount >= 1
                && presSum.formatLegacy.assetCount >= 1
                && psdDetail.formatObsolescence.risk == .high
                && legacyDetail.formatObsolescence.risk == .legacy
                && presSum.archivalHealthScore >= 0 && presSum.archivalHealthScore <= 100,
            "Format Obsolescence Radar mismatch: low=\(presSum.formatLow.assetCount) high=\(presSum.formatHigh.assetCount) legacy=\(presSum.formatLegacy.assetCount) psd=\(psdDetail.formatObsolescence.risk) flv=\(legacyDetail.formatObsolescence.risk)"
        )

        return ProbeCaseOutcome(
            detail: "Graph/Trails/Refs/Aging PASS: edgeSync+tomb=\(tombCount), refsVaultLeak=0, trailTree=3(branches=\(rootChildren)), appearances=OK(vaultFiltered=true), aging(low=\(presSum.formatLow.assetCount),high=\(presSum.formatHigh.assetCount),legacy=\(presSum.formatLegacy.assetCount),score=\(presSum.archivalHealthScore),scrub=\(scrubRep?.okCount ?? 0))",
            metrics: [
                "edge_tombstones": tombCount,
                "refs_by_uri_public_only": refsByUri.count,
                "trail_steps": trailDetail.steps.count,
                "trail_root_branches": rootChildren,
                "vault_appearances_filtered": vaultApp.filtered,
                "format_low": presSum.formatLow.assetCount,
                "format_high": presSum.formatHigh.assetCount,
                "format_legacy": presSum.formatLegacy.assetCount,
                "archival_health_score": presSum.archivalHealthScore,
            ]
        )
    }
}

// MARK: - Case 4: RFC 8493 BagIt Escape Hatch Roundtrip (SHA-256 Manifests, Offline HTML 0 External URLs, Vault 0-Byte Leak)

@MainActor
private func runV100S2BagItEscapeHatchRoundtrip(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s2", name: "v100_s2_bagit_escape_hatch_roundtrip") {
        let caseDir = try E2EProbeUtil.makeTempDir("v100_s2_bagit", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "BagItEscape")

        let pub1URL = caseDir.appendingPathComponent("public_alpine_poster.png")
        let pub2URL = caseDir.appendingPathComponent("public_studio_study.png")
        let secretToken = "VAULT_SECRET_TOKEN_9941"
        let vaultURL = caseDir.appendingPathComponent("\(secretToken).png")

        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: pub1URL, width: 128, height: 96, r: 42, g: 132, b: 224, type: .png),
            "write pub1 failed"
        )
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: pub2URL, width: 96, height: 128, r: 210, g: 120, b: 48, type: .png),
            "write pub2 failed"
        )
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: vaultURL, width: 80, height: 80, r: 160, g: 24, b: 120, type: .png),
            "write vault img failed"
        )

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }
        // Create Private Vault folder, import public & vault assets cleanly, and tag vault asset with secret token
        let vfId = try E2EProbeUtil.unwrap(
            E2EProbeUtil.createFolder(name: "BagItVaultSecret", in: appState),
            "create vault folder failed"
        )
        let impPub = E2EProbeUtil.importFiles([pub1URL.path, pub2URL.path], into: appState)
        let impVault = E2EProbeUtil.importFiles([vaultURL.path], into: appState, folderId: vfId)
        try E2EProbeUtil.expect(impPub.count == 2 && impVault.count == 1, "expected 2 public + 1 vault items, got pub=\(impPub.count) vault=\(impVault.count)")

        var idByStem: [String: String] = [:]
        for idx in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(idx)) {
                idByStem[b.name] = b.id
            }
        }
        let pub1Id = try E2EProbeUtil.unwrap(idByStem["public_alpine_poster"], "missing pub1")
        let pub2Id = try E2EProbeUtil.unwrap(idByStem["public_studio_study"], "missing pub2")
        let vaultId = impVault[0]

        _ = lib.runActionOK(name: "item.batch_update", params: [
            "ids": [vaultId],
            "tags_add": [secretToken],
        ])
        let vfSet = lib.workflowMutate(op: "vault_folders.set", payload: ["folderIds": [vfId]])
        try E2EProbeUtil.expect(FFIJSON.isSuccess(vfSet), "vault_folders.set failed")

        // Create a real revision snapshot on pub1 + external ref + trail so BagIt includes rich archive artifacts
        let rev = lib.createRevision(assetId: pub1Id, label: "Pre-Grade Master", source: .manual)
        try E2EProbeUtil.expect(rev != nil, "createRevision on pub1 failed")
        _ = lib.upsertAssetRef(AssetRefRecord(
            id: "BAG_REF_1",
            assetId: pub1Id,
            refKind: "external_project",
            targetUri: "figma://file/AlpineCampaign",
            title: "Alpine Campaign"
        ))
        if let tr = lib.createVisualTrail(id: "BAG_TR_1", name: "Campaign Arc") {
            _ = lib.addTrailStep(id: "BAG_ST_1", trailId: tr.id, assetId: pub1Id, note: "Key visual")
            _ = lib.addTrailStep(id: "BAG_ST_2", trailId: tr.id, parentStepId: "BAG_ST_1", assetId: pub2Id, note: "Study")
        }
        lib.reload()

        // Export RFC 8493 BagIt package with default includeVault = false
        let bagDir = caseDir.appendingPathComponent("trove_escape_bag", isDirectory: true)
        let report = try E2EProbeUtil.unwrap(
            lib.exportBagIt(BagItExportRequest(
                outDir: bagDir.path,
                fileMode: .copy,
                includeVault: false,
                includeDeleted: false,
                includeRevisions: true,
                sourceOrganization: "TroveVerify"
            )),
            "exportBagIt returned nil"
        )
        try E2EProbeUtil.expect(
            report.ok
                && report.vaultExcluded
                && report.vaultSkippedAssets >= 1
                && report.exportedAssets == 2
                && report.exportedRevisions >= 1
                && !report.merkleRoot.isEmpty,
            "BagIt report mismatch: ok=\(report.ok) vaultExcl=\(report.vaultExcluded) skipped=\(report.vaultSkippedAssets) assets=\(report.exportedAssets) revs=\(report.exportedRevisions)"
        )

        let fm = FileManager.default
        let bagitTxt = try String(contentsOf: bagDir.appendingPathComponent("bagit.txt"), encoding: .utf8)
        let bagInfoTxt = try String(contentsOf: bagDir.appendingPathComponent("bag-info.txt"), encoding: .utf8)
        try E2EProbeUtil.expect(
            bagitTxt.contains("BagIt-Version: 1.0")
                && bagInfoTxt.contains("Payload-Oxum: \(report.payloadOxum)")
                && bagInfoTxt.contains("Trove-Merkle-Root: \(report.merkleRoot)"),
            "bagit.txt / bag-info.txt header mismatch"
        )

        // Verify EVERY entry in manifest-sha256.txt and tagmanifest-sha256.txt against actual on-disk SHA-256
        func verifyManifest(_ fileName: String) throws -> Int {
            let txt = try String(contentsOf: bagDir.appendingPathComponent(fileName), encoding: .utf8)
            var verified = 0
            for rawLine in txt.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty { continue }
                guard let spaceIdx = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
                    throw ProbeFailure("malformed line in \(fileName): \(line)")
                }
                let expectedHash = String(line[..<spaceIdx]).lowercased()
                let relPath = line[spaceIdx...].trimmingCharacters(in: .whitespaces)
                let fileURL = bagDir.appendingPathComponent(relPath)
                guard fm.fileExists(atPath: fileURL.path) else {
                    throw ProbeFailure("missing file referenced by \(fileName): \(relPath)")
                }
                let data = try Data(contentsOf: fileURL)
                let actualHash = v100s2SHA256Hex(data)
                if actualHash != expectedHash {
                    throw ProbeFailure("SHA-256 mismatch in \(fileName) for \(relPath): expected=\(expectedHash) actual=\(actualHash)")
                }
                verified += 1
            }
            return verified
        }
        let payloadChecked = try verifyManifest("manifest-sha256.txt")
        let tagChecked = try verifyManifest("tagmanifest-sha256.txt")
        try E2EProbeUtil.expect(
            payloadChecked >= 5 && tagChecked >= 3,
            "manifest entry counts too low: payload=\(payloadChecked) tag=\(tagChecked)"
        )

        // Verify offline data/index.html has ZERO external URLs/CDN links
        let indexHTML = try String(contentsOf: bagDir.appendingPathComponent("data/index.html"), encoding: .utf8)
        let lowerHTML = indexHTML.lowercased()
        let hasExternalURL = lowerHTML.contains("http://")
            || lowerHTML.contains("https://")
            || lowerHTML.contains("src=\"//")
            || lowerHTML.contains("href=\"//")
        try E2EProbeUtil.expect(
            !indexHTML.isEmpty && !hasExternalURL,
            "offline data/index.html violated zero-external-URL invariant (len=\(indexHTML.count), external=\(hasExternalURL))"
        )

        // Walk EVERY file in the BagIt directory to prove 0 bytes / 0 mentions of Vault asset ID or secret token
        var vaultLeakFiles: [String] = []
        if let en = fm.enumerator(at: bagDir, includingPropertiesForKeys: [.isRegularFileKey]) {
            while let url = en.nextObject() as? URL {
                let rel = url.path.replacingOccurrences(of: bagDir.path, with: "")
                if rel.contains(vaultId) || rel.contains(secretToken) {
                    vaultLeakFiles.append("name:\(rel)")
                    continue
                }
                let isFile = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                guard isFile else { continue }
                if let content = try? Data(contentsOf: url) {
                    if let s = String(data: content, encoding: .utf8),
                       (s.contains(vaultId) || s.contains(secretToken))
                    {
                        vaultLeakFiles.append("content:\(rel)")
                    }
                }
            }
        }
        try E2EProbeUtil.expect(
            vaultLeakFiles.isEmpty,
            "BagIt package leaked Vault data in \(vaultLeakFiles.count) locations: \(vaultLeakFiles.prefix(5).joined(separator: ", "))"
        )

        return ProbeCaseOutcome(
            detail: "RFC 8493 BagIt PASS: assets=\(report.exportedAssets), revs=\(report.exportedRevisions), manifest=\(payloadChecked)+tag=\(tagChecked) SHA-256 OK, index.html externalURLs=0, vaultSkipped=\(report.vaultSkippedAssets), vaultLeaks=0",
            metrics: [
                "exported_assets": report.exportedAssets,
                "exported_revisions": report.exportedRevisions,
                "vault_skipped": report.vaultSkippedAssets,
                "manifest_files_verified": payloadChecked,
                "tagmanifest_files_verified": tagChecked,
                "index_html_bytes": indexHTML.utf8.count,
                "vault_leaks": vaultLeakFiles.count,
            ]
        )
    }
}

// MARK: - Case 5: Metal Atlas Ribbon, Optical Scopes VRAM Lifecycle (0 -> <=1.28 MiB -> 0), ColorSync 33³ Soft Proof & Optical Stages

@MainActor
private func runV100S2MetalAtlasAndScopesVRAMBudget(tempRoot _: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s2", name: "v100_s2_metal_atlas_and_scopes_vram_budget") {
        let dev = try E2EProbeUtil.unwrap(
            MTLCreateSystemDefaultDevice(),
            "MTLCreateSystemDefaultDevice() returned nil"
        )

        // 1. MetalAtlasHostView Bezier ribbon pipeline compilation
        let atlasRibbonOK = MetalAtlasHostView.verifyRibbonPipelineCompiles(device: dev)
        try E2EProbeUtil.expect(atlasRibbonOK, "MetalAtlasHostView.verifyRibbonPipelineCompiles failed")

        // 2. MetalScopeEngine PSO compilation + real VRAM lifecycle check: 0 -> <= 1.28 MiB -> 0
        let scopePSO = MetalScopeEngine.verifyMetalPipelines(device: dev)
        try E2EProbeUtil.expect(scopePSO.ok, "MetalScopeEngine.verifyMetalPipelines failed: \(scopePSO.error ?? "unknown")")

        let session = MetalScopeSession(device: dev)
        let vramBefore = session.allocatedVRAMBytes
        try E2EProbeUtil.expect(vramBefore == 0, "MetalScopeSession initial VRAM expected 0 B, got \(vramBefore)")

        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: 64,
            height: 64,
            mipmapped: false
        )
        srcDesc.usage = [.shaderRead]
        let srcTex = try E2EProbeUtil.unwrap(dev.makeTexture(descriptor: srcDesc), "failed allocating synthetic scope source texture")

        let metalLayer = CAMetalLayer()
        metalLayer.device = dev
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = false
        metalLayer.drawableSize = CGSize(width: 128, height: 96)
        let rendered = session.renderScope(
            into: metalLayer,
            sourceTexture: srcTex,
            mode: .lumaWaveform,
            inputEncoding: .linearDisplayP3,
            isHDR: false
        )
        let vramActive = session.allocatedVRAMBytes
        let scopeMaxBudget = 1_342_177 // 1.28 MiB
        try E2EProbeUtil.expect(
            rendered && vramActive > 0 && vramActive <= scopeMaxBudget,
            "MetalScopeSession active VRAM budget violation: rendered=\(rendered) vram=\(vramActive)B max=\(scopeMaxBudget)B"
        )
        session.releaseGPU()
        let vramAfter = session.allocatedVRAMBytes
        try E2EProbeUtil.expect(vramAfter == 0, "MetalScopeSession failed to release VRAM back to 0 B: got \(vramAfter)B")

        // 3. ColorSync 33³ float16 3D LUT soft proof bake (<= 288 KiB) + CIEDE2000 reference
        let softProofRes = ColorSyncSoftProofEngine.verifySoftProofBake(device: dev)
        let lutMaxBudget = 288 * 1024 // 294,912 B
        try E2EProbeUtil.expect(
            softProofRes.ok && SoftProofBakedLUT.expectedVRAMBytes <= lutMaxBudget,
            "ColorSyncSoftProofEngine.verifySoftProofBake failed: ok=\(softProofRes.ok) detail=\(softProofRes.detail) vram=\(SoftProofBakedLUT.expectedVRAMBytes)B"
        )

        // 4. All optical stage shaders (MetalMediaStageView, LUTGradeStageView, DualLUTCompareStageView, MotionVideoStageView)
        let mediaStage = MetalMediaStageController.verifyMetalPipelines(device: dev)
        try E2EProbeUtil.expect(mediaStage.ok, "MetalMediaStageController.verifyMetalPipelines failed: \(mediaStage.error ?? "unknown")")

        let lutStage = LUTGradeStageView.verifyMetalPipeline(device: dev)
        try E2EProbeUtil.expect(lutStage.ok, "LUTGradeStageView.verifyMetalPipeline failed: \(lutStage.error ?? "unknown")")

        let dualLutStage = DualLUTCompareStageView.verifyMetalPipeline(device: dev)
        try E2EProbeUtil.expect(dualLutStage.ok, "DualLUTCompareStageView.verifyMetalPipeline failed: \(dualLutStage.error ?? "unknown")")

        let motionBundle = MotionMetalPipelineCache.shared.bundle(for: dev, mslSource: MotionMetalPreviewNSView.mslSource)
        let motionEDR = MotionMetalPipelineCache.shared.edrPipeline(for: dev, mslSource: MotionMetalPreviewNSView.mslSource)
        try E2EProbeUtil.expect(
            motionBundle.pipelineStateSDR != nil && motionEDR != nil,
            "MotionVideoStageView SDR/EDR Metal pipelines nil"
        )

        return ProbeCaseOutcome(
            detail: "Metal Atlas + Scopes + SoftProof PASS on \(dev.name): atlasRibbon=OK, scopeVRAM=\(vramBefore)->\(vramActive)->\(vramAfter)B, softProof(\(softProofRes.detail)), stages=4/4 OK",
            metrics: [
                "device": dev.name,
                "atlas_ribbon_pso": atlasRibbonOK,
                "scope_vram_before_bytes": vramBefore,
                "scope_vram_active_bytes": vramActive,
                "scope_vram_after_bytes": vramAfter,
                "soft_proof_vram_bytes": SoftProofBakedLUT.expectedVRAMBytes,
                "optical_stages_compiled": 4,
            ]
        )
    }
}

// MARK: - Case 6: Pure vDSP Audio MIR (TWF3), WOFF2 Memory Decoder & CryptoKit/Security C2PA Verifier

@MainActor
private func runV100S2AudioMIRWoff2AndC2PACrypto(tempRoot _: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s2", name: "v100_s2_audio_mir_woff2_and_c2pa_crypto") {
        // 1. Pure vDSP tag-free Audio MIR (CQT Chromagram -> Camelot key, SuperFlux BPM, stereo rho)
        let mir = AudioMIREngine.verifySyntheticMIRSelfTest()
        try E2EProbeUtil.expect(mir.ok, "AudioMIREngine.verifySyntheticMIRSelfTest failed: \(mir.detail)")

        // 2. WOFF2 -> SFNT Brotli + transformed glyf/loca roundtrip & CoreText memory descriptor
        let woff2 = Woff2FontDecoder.verifyRoundTripSelfTest()
        try E2EProbeUtil.expect(woff2.ok, "Woff2FontDecoder.verifyRoundTripSelfTest failed: \(woff2.detail)")

        // 3. Real RFC 8152 COSE_Sign1 + SecTrust C2PA cryptographic verifier (4 honest states)
        let c2pa = C2PACryptoVerifier.verifyCryptoSelfTest()
        try E2EProbeUtil.expect(c2pa.ok, "C2PACryptoVerifier.verifyCryptoSelfTest failed: \(c2pa.detail)")

        return ProbeCaseOutcome(
            detail: "Audio MIR + WOFF2 + C2PA Crypto PASS: MIR(\(mir.detail)) | WOFF2(\(woff2.detail)) | C2PA(\(c2pa.detail))",
            metrics: [
                "audio_mir_ok": mir.ok,
                "woff2_ok": woff2.ok,
                "c2pa_crypto_ok": c2pa.ok,
            ]
        )
    }
}
#endif
