import CTroveFFI
import Foundation

struct TroveVecStats: Sendable, Equatable {
    let dim: Int
    let totalSlots: Int
    let aliveCount: Int
    let tombstones: Int
    let walPending: Int
    let binaryBytes: Int
    let mmapBytes: Int
}

struct TroveVecSearchHit: Sendable, Equatable {
    let itemUid: UInt64
    let score: Float
    let cosine: Float?
    let vecRank: Int?
    let ftsRank: Int?
}

struct SemanticHit: Identifiable, Hashable, Sendable {
    let id: String
    let cosine: Float
    let probability: Float
    let matchedTimestampSeconds: Double?

    init(id: String, cosine: Float, probability: Float, matchedTimestampSeconds: Double? = nil) {
        self.id = id
        self.cosine = cosine
        self.probability = probability
        self.matchedTimestampSeconds = matchedTimestampSeconds
    }
}

struct TroveVecNearDuplicateGroup: Sendable, Equatable {
    let uids: [UInt64]
    let avgScore: Float
    let minScore: Float
}

struct TroveVecRecipeTerm: Sendable, Equatable, Hashable {
    let itemUid: UInt64
    let weight: Float

    init(itemUid: UInt64, weight: Float = 1.0) {
        self.itemUid = itemUid
        self.weight = weight
    }
}

struct TroveVecRecipeSearchResult: Sendable, Equatable {
    let hits: [TroveVecSearchHit]
    let missingUids: [UInt64]
}

struct TroveVecCluster: Sendable, Equatable {
    let uids: [UInt64]
    let centroidUid: UInt64
    let avgScore: Float
}

struct TroveVecClusterResult: Sendable, Equatable {
    let clusters: [TroveVecCluster]
    let unclusteredUids: [UInt64]
}

// MARK: - Pure-Rust mmap Vector Engine Handle (v0.8.0: 4 C-ABI Functions)

final class TroveVecIndexHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var ptr: OpaquePointer?
    let dim: UInt32
    let indexDir: String

    init?(indexDir: String, dim: UInt32) {
        guard dim > 0 && dim <= 4096 else { return nil }
        guard let valid = indexDir.withCString({ trove_vec_open($0, dim) }) else { return nil }
        self.ptr = valid
        self.dim = dim
        self.indexDir = indexDir
    }

    deinit {
        close()
    }

    func close() {
        let toFree: OpaquePointer? = lock.withLock {
            let p = ptr
            ptr = nil
            return p
        }
        if let toFree { trove_vec_free(toFree) }
    }

    @discardableResult
    func upsertBatch(itemUids: [UInt64], vectorsFlat: [Float]) -> Int32 {
        let count = itemUids.count
        guard count > 0, vectorsFlat.count == count * Int(dim) else { return 0 }
        return lock.withLock {
            guard let ptr else { return -1 }
            return itemUids.withUnsafeBufferPointer { uBuf in
                vectorsFlat.withUnsafeBufferPointer { vBuf in
                    trove_vec_upsert_batch(ptr, uBuf.baseAddress, vBuf.baseAddress, count, dim)
                }
            }
        }
    }

    @discardableResult
    func removeBatch(itemUids: [UInt64]) -> Int32 {
        guard !itemUids.isEmpty else { return 0 }
        return lock.withLock {
            guard let ptr else { return -1 }
            return itemUids.withUnsafeBufferPointer { uBuf in
                trove_vec_upsert_batch(ptr, uBuf.baseAddress, nil, uBuf.count, dim)
            }
        }
    }

    @discardableResult
    func compact() -> Int32 {
        lock.withLock {
            guard let ptr else { return -1 }
            return trove_vec_upsert_batch(ptr, nil, nil, 0, dim)
        }
    }

    /// End of an incremental scan only. Explicit rebuilds and vault changes still use compact().
    func compactIfPending() {
        if let state = stats(), state.walPending == 0, state.tombstones == 0 { return }
        compact()
    }

    private func vecQueryData(
        queryVec: [Float]? = nil,
        reqObj: [String: Any],
        context: String
    ) -> [String: Any]? {
        guard let reqStr = FFIJSON.encode(reqObj, context: context) else { return nil }
        let dict: [String: Any]? = lock.withLock {
            guard let ptr else { return nil }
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
        guard FFIJSON.isSuccess(dict), let data = dict?["data"] as? [String: Any] else { return nil }
        return data
    }

    func stats() -> TroveVecStats? {
        guard let d = vecQueryData(reqObj: ["mode": "stats"], context: "vec.stats") else { return nil }
        return TroveVecStats(
            dim: FFIJSON.int(d, "dim") ?? Int(dim),
            totalSlots: FFIJSON.int(d, "totalSlots") ?? 0,
            aliveCount: FFIJSON.int(d, "aliveCount") ?? 0,
            tombstones: FFIJSON.int(d, "tombstones") ?? 0,
            walPending: FFIJSON.int(d, "walPending") ?? 0,
            binaryBytes: FFIJSON.int(d, "binaryBytes") ?? 0,
            mmapBytes: FFIJSON.int(d, "mmapBytes") ?? 0
        )
    }

    func searchScopedRRF(
        queryVec: [Float],
        topK: Int = 10_000,
        coarseK: Int = 2048,
        minScore: Float? = nil,
        allowedUids: [UInt64]? = nil,
        lexicalUids: [UInt64]? = nil,
        rrfK: Float = 60.0,
        vecWeight: Float = 1.15,
        lexWeight: Float = 0.85
    ) -> [TroveVecSearchHit] {
        guard queryVec.count == Int(dim) else { return [] }
        var reqObj: [String: Any] = [
            "topK": max(1, min(20_000, topK)),
            "coarseK": max(64, min(100_000, coarseK)),
            "rrfK": max(1.0, rrfK),
            "vecWeight": max(0.0, vecWeight),
            "lexWeight": max(0.0, lexWeight),
        ]
        if let minScore, minScore.isFinite { reqObj["minScore"] = minScore }
        if let allowedUids { reqObj["allowedUids"] = allowedUids }
        if let lexicalUids, !lexicalUids.isEmpty { reqObj["lexicalUids"] = lexicalUids }
        guard let data = vecQueryData(queryVec: queryVec, reqObj: reqObj, context: "vec.searchScopedRRF"),
              let hitsArr = FFIJSON.dictArray(data, "hits")
        else { return [] }

        return Self.parseSearchHits(hitsArr)
    }

    private static func parseSearchHits(_ hitsArr: [[String: Any]]) -> [TroveVecSearchHit] {
        hitsArr.compactMap { h in
            guard let uid = FFIJSON.uint64(h, "itemUid", "uid") else { return nil }
            return TroveVecSearchHit(
                itemUid: uid,
                score: FFIJSON.float(h, "score") ?? 0,
                cosine: FFIJSON.float(h, "cosine"),
                vecRank: FFIJSON.int(h, "vecRank", "vec_rank"),
                ftsRank: FFIJSON.int(h, "ftsRank", "fts_rank")
            )
        }
    }

    /// Deterministic non-zero 64-bit UID for partitioned video keyframe vector indices (`kf:<assetId>:<frameIdx>`).
    @inline(__always)
    static func keyframeUid(assetId: String, frameIdx: Int) -> UInt64 {
        TroveLibraryHandle.itemUid(forId: "kf:\(assetId):\(frameIdx)")
    }

    /// Deterministic non-zero 64-bit UID for partitioned face vector indices (`face:<faceId>`).
    @inline(__always)
    static func faceUid(faceId: String) -> UInt64 {
        TroveLibraryHandle.itemUid(forId: "face:\(faceId)")
    }

    func getVector(itemUid: UInt64) -> [Float]? {
        guard let data = vecQueryData(
            reqObj: ["mode": "get_vector", "itemUid": itemUid],
            context: "vec.getVector"
        ),
              FFIJSON.bool(data, "found") == true,
              let rawVec = FFIJSON.numArray(data, "vector"),
              rawVec.count == Int(dim)
        else { return nil }
        return rawVec.map(\.floatValue)
    }

    /// Zero-JSON binary batch dequantized f32 vector lookup via `#77 trove_vec_transfer_binary`,
    /// automatically chunked into `<= 4096` UID requests per C-ABI call (eliminating 10–20 MB JSON).
    func getVectorsBatch(uids: [UInt64]) -> [UInt64: [Float]] {
        guard !uids.isEmpty else { return [:] }
        var seen = Set<UInt64>(minimumCapacity: uids.count)
        var unique: [UInt64] = []
        unique.reserveCapacity(uids.count)
        for u in uids where seen.insert(u).inserted {
            unique.append(u)
        }

        let maxBatch = 4096
        let expectedDim = Int(dim)
        var result: [UInt64: [Float]] = [:]
        result.reserveCapacity(unique.count)

        var start = 0
        while start < unique.count {
            let end = min(start + maxBatch, unique.count)
            let chunk = Array(unique[start..<end])
            start = end

            var outF32 = [Float](repeating: 0, count: chunk.count * expectedDim)
            var foundMask = [UInt8](repeating: 0, count: chunk.count)
            let foundCount: Int32 = lock.withLock {
                guard let ptr else { return -1 }
                return chunk.withUnsafeBufferPointer { uBuf in
                    outF32.withUnsafeMutableBufferPointer { fBuf in
                        foundMask.withUnsafeMutableBufferPointer { mBuf in
                            var req = TroveVecBinaryReq()
                            req.op = TROVE_VEC_BIN_GET_F32_BATCH.rawValue
                            req.dim = dim
                            req.uids_ptr = uBuf.baseAddress
                            req.uids_len = uBuf.count
                            req.out_f32_ptr = fBuf.baseAddress
                            req.out_found_mask = mBuf.baseAddress
                            return trove_vec_transfer_binary(ptr, &req)
                        }
                    }
                }
            }
            guard foundCount > 0 else { continue }
            for i in 0..<chunk.count where foundMask[i] != 0 {
                let base = i * expectedDim
                result[chunk[i]] = Array(outF32[base..<(base + expectedDim)])
            }
        }
        return result
    }

    /// Combines two already ranked lists without accessing an index. Source
    /// ranks point back to the original probability and video timestamp.
    static func fuseRankedHits(keywords: [String], semantic: [SemanticHit], limit: Int) throws -> [SemanticHit] {
        let lexicalIds = keywords.map { $0.isEmpty ? 0 : TroveLibraryHandle.itemUid(forId: $0) }
        let semanticIds = semantic.map { $0.id.isEmpty ? 0 : TroveLibraryHandle.itemUid(forId: $0.id) }
        let cosines = semantic.map(\.cosine)
        let capacity = min(limit, keywords.count + semantic.count)
        var output = [TroveVecBinaryHit](repeating: TroveVecBinaryHit(), count: capacity)
        let written = lexicalIds.withUnsafeBufferPointer { lex in
            semanticIds.withUnsafeBufferPointer { ids in
                cosines.withUnsafeBufferPointer { scores in
                    output.withUnsafeMutableBufferPointer { out in
                        var req = TroveVecBinaryReq()
                        req.op = TROVE_VEC_BIN_FUSE_RANKED.rawValue
                        req.lexical_uids_ptr = lex.baseAddress
                        req.lexical_uids_len = lex.count
                        req.uids_ptr = ids.baseAddress
                        req.uids_len = ids.count
                        req.query_vec_f32 = scores.baseAddress
                        req.dim = UInt32(scores.count)
                        req.out_hits_ptr = out.baseAddress
                        req.out_hits_cap = out.count
                        return trove_vec_transfer_binary(nil, &req)
                    }
                }
            }
        }
        if written < 0 {
            throw NSError(domain: "TroveFFI", code: Int(written), userInfo: [
                NSLocalizedDescriptionKey: TroveLibraryHandle.lastError()?.displayText ?? "FUSE_RANKED"
            ])
        }
        return output.prefix(Int(written)).map { hit in
            if hit.vec_rank > 0 { return semantic[Int(hit.vec_rank) - 1] }
            return SemanticHit(id: keywords[Int(hit.fts_rank) - 1], cosine: hit.cosine,
                               probability: min(0.95, hit.score * 32))
        }
    }

    /// Zero-JSON binary scoped RRF search via `#77 trove_vec_transfer_binary` supporting compact
    /// 62.5 KiB LSB-first scope bitmaps (over `library` item indices or `scopeUids`) and binary
    /// lexical RRF UIDs.
    func searchScopedBitmap(
        queryVec: [Float],
        library: TroveLibraryHandle? = nil,
        scopeBitmap: [UInt8]? = nil,
        scopeBitmapBits: Int = 0,
        scopeUids: [UInt64]? = nil,
        lexicalUids: [UInt64]? = nil,
        topK: Int = 10_000,
        coarseK: Int = 2048,
        minScore: Float? = nil,
        rrfK: Float = 60.0,
        vecWeight: Float = 1.15,
        lexWeight: Float = 0.85
    ) -> [TroveVecSearchHit] {
        guard queryVec.count == Int(dim) else { return [] }
        let effTopK = max(1, min(20_000, topK))
        var rawHits = [TroveVecBinaryHit](repeating: TroveVecBinaryHit(), count: effTopK)

        let written: Int32 = lock.withLock {
            guard let ptr else { return -1 }
            return queryVec.withUnsafeBufferPointer { qBuf in
                let bm = scopeBitmap ?? []
                let su = scopeUids ?? []
                let lu = lexicalUids ?? []
                return bm.withUnsafeBufferPointer { bmBuf in
                    su.withUnsafeBufferPointer { suBuf in
                        lu.withUnsafeBufferPointer { luBuf in
                            rawHits.withUnsafeMutableBufferPointer { outBuf in
                                var req = TroveVecBinaryReq()
                                req.op = TROVE_VEC_BIN_SEARCH_SCOPED_BITMAP.rawValue
                                req.dim = dim
                                req.query_vec_f32 = qBuf.baseAddress
                                req.lib = library?.ptr
                                req.scope_bitmap_ptr = bm.isEmpty ? nil : bmBuf.baseAddress
                                req.scope_bitmap_bits = bm.isEmpty ? 0 : (scopeBitmapBits > 0 ? scopeBitmapBits : bm.count * 8)
                                req.scope_uids_ptr = su.isEmpty ? nil : suBuf.baseAddress
                                req.scope_uids_len = su.count
                                req.lexical_uids_ptr = lu.isEmpty ? nil : luBuf.baseAddress
                                req.lexical_uids_len = lu.count
                                req.top_k = UInt32(effTopK)
                                req.coarse_k = UInt32(max(64, min(100_000, coarseK)))
                                req.min_score = minScore ?? -.infinity
                                req.rrf_k = max(1.0, rrfK)
                                req.vec_weight = max(0.0, vecWeight)
                                req.lex_weight = max(0.0, lexWeight)
                                req.out_hits_ptr = outBuf.baseAddress
                                req.out_hits_cap = outBuf.count
                                return trove_vec_transfer_binary(ptr, &req)
                            }
                        }
                    }
                }
            }
        }
        guard written > 0 else { return [] }
        let n = min(Int(written), rawHits.count)
        var out: [TroveVecSearchHit] = []
        out.reserveCapacity(n)
        for i in 0..<n {
            let h = rawHits[i]
            out.append(TroveVecSearchHit(
                itemUid: h.item_uid,
                score: h.score,
                cosine: h.vec_rank > 0 ? h.cosine : nil,
                vecRank: h.vec_rank > 0 ? Int(h.vec_rank) : nil,
                ftsRank: h.fts_rank > 0 ? Int(h.fts_rank) : nil
            ))
        }
        return out
    }

    /// Positive/negative visual recipe search (`w₁·A + w₂·B - w₃·C`) and moodboard centroid retrieval
    /// (`mode = "recipe_search"`), with optional normalized text-vector overlay and Hybrid RRF.
    func recipeSearch(
        terms: [TroveVecRecipeTerm],
        textVec: [Float]? = nil,
        textWeight: Float = 1.0,
        excludeTermUids: Bool = true,
        topK: Int = 10_000,
        coarseK: Int = 2048,
        minScore: Float? = nil,
        allowedUids: [UInt64]? = nil,
        lexicalUids: [UInt64]? = nil,
        rrfK: Float = 60.0,
        vecWeight: Float = 1.15,
        lexWeight: Float = 0.85
    ) -> TroveVecRecipeSearchResult {
        if let textVec, textVec.count != Int(dim) {
            return TroveVecRecipeSearchResult(hits: [], missingUids: [])
        }
        let termsJSON: [[String: Any]] = terms.map { term in
            [
                "itemUid": term.itemUid,
                "weight": term.weight.isFinite ? Double(term.weight) : 0.0,
            ]
        }
        var reqObj: [String: Any] = [
            "mode": "recipe_search",
            "terms": termsJSON,
            "excludeTermUids": excludeTermUids,
            "topK": max(1, min(20_000, topK)),
            "coarseK": max(64, min(100_000, coarseK)),
            "rrfK": rrfK.isFinite ? max(1.0, Double(rrfK)) : 60.0,
            "vecWeight": vecWeight.isFinite ? max(0.0, Double(vecWeight)) : 1.15,
            "lexWeight": lexWeight.isFinite ? max(0.0, Double(lexWeight)) : 0.85,
        ]
        if textWeight.isFinite {
            reqObj["textWeight"] = Double(textWeight)
        }
        if let minScore, minScore.isFinite { reqObj["minScore"] = Double(minScore) }
        if let allowedUids { reqObj["allowedUids"] = allowedUids }
        if let lexicalUids, !lexicalUids.isEmpty { reqObj["lexicalUids"] = lexicalUids }

        guard let data = vecQueryData(queryVec: textVec, reqObj: reqObj, context: "vec.recipeSearch") else {
            return TroveVecRecipeSearchResult(hits: [], missingUids: [])
        }
        let hits = Self.parseSearchHits(FFIJSON.dictArray(data, "hits") ?? [])
        let missing = (FFIJSON.numArray(data, "missingUids", "missing_uids") ?? []).map(\.uint64Value)
        return TroveVecRecipeSearchResult(hits: hits, missingUids: missing)
    }

    /// Deterministic greedy semantic clustering of a UID subset into Moodboard frames (`mode = "cluster_uids"`).
    func clusterUids(
        _ itemUids: [UInt64],
        threshold: Float = 0.72,
        maxClusters: Int = 12
    ) -> TroveVecClusterResult {
        guard !itemUids.isEmpty else {
            return TroveVecClusterResult(clusters: [], unclusteredUids: [])
        }
        let safeThreshold: Double = threshold.isFinite ? Double(max(0.0, min(1.0, threshold))) : 0.72
        let reqObj: [String: Any] = [
            "mode": "cluster_uids",
            "itemUids": itemUids,
            "threshold": safeThreshold,
            "maxClusters": max(0, min(512, maxClusters)),
        ]
        guard let data = vecQueryData(reqObj: reqObj, context: "vec.clusterUids") else {
            return TroveVecClusterResult(clusters: [], unclusteredUids: itemUids)
        }
        let rawClusters = FFIJSON.dictArray(data, "clusters") ?? []
        let clusters: [TroveVecCluster] = rawClusters.compactMap { c in
            guard let rawUids = FFIJSON.numArray(c, "uids"), rawUids.count >= 2 else { return nil }
            let uids = rawUids.map(\.uint64Value)
            let centroid = FFIJSON.uint64(c, "centroidUid", "centroid_uid") ?? uids[0]
            let avgScore = FFIJSON.float(c, "avgScore", "avg_score") ?? 0
            return TroveVecCluster(uids: uids, centroidUid: centroid, avgScore: avgScore)
        }
        let unclustered = (FFIJSON.numArray(data, "unclusteredUids", "unclustered_uids") ?? []).map(\.uint64Value)
        return TroveVecClusterResult(clusters: clusters, unclusteredUids: unclustered)
    }

    func findNearDuplicates(
        threshold: Float = 0.93,
        maxGroups: Int = 200,
        allowedUids: [UInt64]? = nil
    ) -> [TroveVecNearDuplicateGroup] {
        var reqObj: [String: Any] = [
            "mode": "near_duplicates",
            "threshold": max(0.0, min(1.0, threshold)),
            "maxGroups": max(1, min(5000, maxGroups)),
        ]
        if let allowedUids { reqObj["allowedUids"] = allowedUids }
        guard let data = vecQueryData(reqObj: reqObj, context: "vec.findNearDuplicates"),
              let groupsArr = FFIJSON.dictArray(data, "groups")
        else { return [] }

        return groupsArr.compactMap { g in
            guard let rawUids = FFIJSON.numArray(g, "uids"), rawUids.count >= 2 else { return nil }
            let avgScore = FFIJSON.float(g, "avgScore") ?? 0
            return TroveVecNearDuplicateGroup(
                uids: rawUids.map(\.uint64Value),
                avgScore: avgScore,
                minScore: FFIJSON.float(g, "minScore") ?? avgScore
            )
        }
    }
}
