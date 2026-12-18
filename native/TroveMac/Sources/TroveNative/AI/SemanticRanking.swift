import Accelerate
import Foundation

extension SemanticSearchEngine {
    struct KeyframeSearchSnapshot: Sendable {
        let vecIndex: TroveVecIndexHandle?
        let uidToRecord: [UInt64: VideoKeyframeRecord]
        let byItemId: [String: [VideoKeyframeRecord]]
        let frames: [VideoKeyframeRecord]
        let legacyMatrix: [Float]

        var isEmpty: Bool {
            frames.isEmpty && vecIndex == nil
        }
    }

    /// Executes 2-stage mmap Binary Hamming + Int8 SIMD cosine + Scope-Aware RRF directly inside Rust `trove-vec`.
    nonisolated static func scoreViaRustVecIndex(
        vecIndex: TroveVecIndexHandle,
        uidToItemId: [UInt64: String],
        queryVec: [Float],
        kfSnap: KeyframeSearchSnapshot,
        dim d: Int,
        scale: Double,
        bias: Double,
        isImageQuery: Bool,
        negScaleFactor: Float,
        allowedIds: Set<String>?,
        lexicalRankedIds: [String]?,
        sensitivity: SemanticSensitivity
    ) -> [SemanticHit] {
        if let allowedIds, allowedIds.isEmpty {
            return []
        }
        let cap = sensitivity.maxResults
        let allowedUids: [UInt64]? = allowedIds.map { set in
            var out: [UInt64] = []
            out.reserveCapacity(set.count)
            for iid in set where !iid.isEmpty {
                out.append(TroveLibraryHandle.itemUid(forId: iid))
            }
            return out
        }
        if let allowedUids, allowedUids.isEmpty {
            return []
        }
        var lexIdByUid: [UInt64: String] = [:]
        let lexUids: [UInt64]? = lexicalRankedIds.flatMap { ids in
            guard !ids.isEmpty else { return nil }
            var out: [UInt64] = []
            out.reserveCapacity(ids.count)
            lexIdByUid.reserveCapacity(ids.count)
            for iid in ids where !iid.isEmpty {
                let u = TroveLibraryHandle.itemUid(forId: iid)
                out.append(u)
                lexIdByUid[u] = iid
            }
            return out.isEmpty ? nil : out
        }

        let coarseK = min(max(2048, cap * 2), 100_000)
        let floorCos = sensitivity.textMinCosine * negScaleFactor
        let rustMinScore: Float? = {
            guard !isImageQuery && lexUids == nil else { return nil }
            if sensitivity == .broad {
                return min(floorCos, 0.045)
            }
            return min(floorCos, 0.075)
        }()
        let rustHits = vecIndex.searchScopedBitmap(
            queryVec: queryVec,
            scopeUids: allowedUids,
            lexicalUids: lexUids,
            topK: cap,
            coarseK: coarseK,
            minScore: rustMinScore,
            rrfK: 60.0,
            vecWeight: 1.15,
            lexWeight: 0.85
        )

        // Optional video keyframe timestamp enrichment via partitioned Rust mmap VecIndex
        let bestVideoById = Self.bestVideoKeyframeScores(
            queryVec: queryVec,
            kfSnap: kfSnap,
            dim: d,
            allowedIds: allowedIds,
            limit: min(256, cap)
        )

        let hasLexical = (lexUids != nil)
        let topCosine = rustHits.compactMap { $0.vecRank != nil ? $0.cosine : nil }.max()
            ?? bestVideoById.values.map(\.cosine).max()
            ?? 0

        var out: [SemanticHit] = []
        out.reserveCapacity(min(cap, rustHits.count + 8))
        var seenIds = Set<String>()
        seenIds.reserveCapacity(rustHits.count + 8)

        let minImgCos: Float = sensitivity == .strict ? 0.55 : (sensitivity == .balanced ? 0.42 : 0.25)
        let relFloor = topCosine - sensitivity.textMarginFromTop
        let textThreshold = max(floorCos, relFloor)

        for rh in rustHits {
            guard let iid = uidToItemId[rh.itemUid] ?? lexIdByUid[rh.itemUid], !iid.isEmpty else { continue }
            if VaultCacheGate.shared.isLockedVaultAsset(itemId: iid) { continue }
            if let allowedIds, !allowedIds.contains(iid) { continue }
            guard seenIds.insert(iid).inserted else { continue }

            let vid = bestVideoById[iid]
            let cos = max(rh.cosine ?? -1.0, vid?.cosine ?? -1.0)
            let isLexHit = (rh.ftsRank != nil)

            if !isLexHit {
                if isImageQuery {
                    if cos < minImgCos && out.count >= 12 { continue }
                } else if cos < textThreshold {
                    if !(sensitivity == .broad && out.count < 24 && cos > 0.045) {
                        continue
                    }
                }
            }

            let prob: Float
            if isImageQuery {
                prob = max(0, min(1, (cos - 0.30) / 0.70))
            } else if rh.vecRank != nil {
                prob = SemanticCoreMLRuntime.relevance(cos, scale: scale, bias: bias)
            } else if hasLexical {
                // Pure lexical FTS5/OCR/Prompt hit boosted via RRF
                prob = min(0.95, max(0.35, rh.score * 32.0))
            } else {
                prob = SemanticCoreMLRuntime.relevance(cos, scale: scale, bias: bias)
            }
            out.append(SemanticHit(id: iid, cosine: cos, probability: prob, matchedTimestampSeconds: vid?.ts))
            if out.count >= cap { break }
        }

        // Fold any strong video-keyframe-only hits not already present
        if !bestVideoById.isEmpty {
            let vidOnly = bestVideoById
                .filter { !seenIds.contains($0.key) && $0.value.cosine >= (isImageQuery ? minImgCos : textThreshold) }
                .sorted { $0.value.cosine > $1.value.cosine }
            var addedVideoHits = false
            for (iid, v) in vidOnly {
                let prob = isImageQuery
                    ? max(0, min(1, (v.cosine - 0.30) / 0.70))
                    : SemanticCoreMLRuntime.relevance(v.cosine, scale: scale, bias: bias)
                out.append(SemanticHit(id: iid, cosine: v.cosine, probability: prob, matchedTimestampSeconds: v.ts))
                seenIds.insert(iid)
                addedVideoHits = true
            }
            if addedVideoHits && out.count > cap {
                out.sort { $0.probability > $1.probability }
                out = Array(out.prefix(cap))
            }
        }

        // Fallback recall for pure text queries if threshold was too strict
        if out.isEmpty && !isImageQuery && topCosine >= 0.075 {
            for rh in rustHits.prefix(16) {
                guard let c = rh.cosine, c >= 0.075 else { continue }
                guard let iid = uidToItemId[rh.itemUid], !iid.isEmpty else { continue }
                if let allowedIds, !allowedIds.contains(iid) { continue }
                let prob = SemanticCoreMLRuntime.relevance(c, scale: scale, bias: bias)
                out.append(SemanticHit(id: iid, cosine: c, probability: prob, matchedTimestampSeconds: bestVideoById[iid]?.ts))
            }
        }

        return out
    }

    nonisolated static func scoreAndFilterMatrix(
        queryVec: [Float],
        snapshotIds: [String],
        snapshotMatrix: [Float],
        kfSnap: KeyframeSearchSnapshot,
        dim d: Int,
        scale: Double,
        bias: Double,
        isImageQuery: Bool,
        negScaleFactor: Float,
        allowedIds: Set<String>?,
        sensitivity: SemanticSensitivity
    ) -> [SemanticHit] {
        // Compute item-level best cosine + optional video keyframe best timestamp.
        var bestById: [String: (cosine: Float, ts: Double?)] = [:]
        bestById.reserveCapacity(min(snapshotIds.count, allowedIds?.count ?? snapshotIds.count))

        let n = snapshotIds.count
        if n > 0 && snapshotMatrix.count == n * d {
            var scores = [Float](repeating: 0, count: n)
            snapshotMatrix.withUnsafeBufferPointer { mPtr in
                queryVec.withUnsafeBufferPointer { qPtr in
                    scores.withUnsafeMutableBufferPointer { oPtr in
                        guard let mp = mPtr.baseAddress, let qp = qPtr.baseAddress, let op = oPtr.baseAddress else { return }
                        vDSP_mmul(mp, 1, qp, 1, op, 1, vDSP_Length(n), 1, vDSP_Length(d))
                    }
                }
            }
            for i in 0..<n {
                let iid = snapshotIds[i]
                if VaultCacheGate.shared.isLockedVaultAsset(itemId: iid) { continue }
                if let allowedIds, !allowedIds.contains(iid) { continue }
                bestById[iid] = (scores[i], nil)
            }
        }

        // Fold video keyframe hits (retaining highest-scoring frame's timestampSeconds per video).
        for (iid, v) in Self.bestVideoKeyframeScores(
            queryVec: queryVec,
            kfSnap: kfSnap,
            dim: d,
            allowedIds: allowedIds,
            limit: max(64, sensitivity.maxResults)
        ) {
            if let prev = bestById[iid] {
                if v.cosine > prev.cosine {
                    bestById[iid] = (v.cosine, v.ts)
                }
            } else {
                bestById[iid] = (v.cosine, v.ts)
            }
        }

        guard !bestById.isEmpty else { return [] }
        let sorted = bestById.sorted { $0.value.cosine > $1.value.cosine }
        guard let topScore = sorted.first?.value.cosine else { return [] }

        let cap = sensitivity.maxResults
        var hits: [SemanticHit] = []
        hits.reserveCapacity(min(cap, sorted.count))

        if isImageQuery {
            let minImgCos: Float = sensitivity == .strict ? 0.55 : (sensitivity == .balanced ? 0.42 : 0.25)
            for (iid, entry) in sorted.prefix(cap) {
                let c = entry.cosine
                if c < minImgCos && hits.count >= 12 { break }
                let prob = max(0, min(1, (c - 0.30) / 0.70))
                hits.append(SemanticHit(id: iid, cosine: c, probability: prob, matchedTimestampSeconds: entry.ts))
            }
        } else {
            let floorCos = sensitivity.textMinCosine * negScaleFactor
            let relFloor = topScore - sensitivity.textMarginFromTop
            let threshold = max(floorCos, relFloor)
            for (iid, entry) in sorted.prefix(cap) {
                let c = entry.cosine
                if c < threshold {
                    if sensitivity == .broad && hits.count < 24 && c > 0.045 {
                        // Keep minimal recall in broad mode
                    } else {
                        break
                    }
                }
                let prob = SemanticCoreMLRuntime.relevance(c, scale: scale, bias: bias)
                hits.append(SemanticHit(id: iid, cosine: c, probability: prob, matchedTimestampSeconds: entry.ts))
            }
            if hits.isEmpty && topScore >= 0.075 {
                for (iid, entry) in sorted.prefix(16) where entry.cosine >= 0.075 {
                    let c = entry.cosine
                    let prob = SemanticCoreMLRuntime.relevance(c, scale: scale, bias: bias)
                    hits.append(SemanticHit(id: iid, cosine: c, probability: prob, matchedTimestampSeconds: entry.ts))
                }
            }
        }

        return hits
    }

    // MARK: - Shared Vector Blending & Video Keyframe Scoring Helpers

    nonisolated static func blendQueryVector(
        base: [Float],
        positiveText: String,
        positiveWeight: Float,
        negativeText: String,
        dim d: Int,
        runtime: SemanticCoreMLRuntime,
        packId: String
    ) throws -> (vector: [Float], negScaleFactor: Float) {
        var qVec = base
        if !positiveText.isEmpty && positiveWeight > 0 {
            let tv = try runtime.encodeQueryText(positiveText, packId: packId)
            if tv.count == d {
                let baseW = 1.0 - positiveWeight
                var combined = [Float](repeating: 0, count: d)
                for i in 0..<d {
                    combined[i] = baseW * qVec[i] + positiveWeight * tv[i]
                }
                qVec = AICoreMLSupport.l2Normalize(combined)
            }
        }
        var negScaleFactor: Float = 1.0
        let negTerms = Self.parseNegativeTerms(negativeText)
        if !negTerms.isEmpty {
            var negAcc = [Float](repeating: 0, count: d)
            var encodedCount = 0
            for nt in negTerms {
                let nv = try runtime.encodeQueryText(nt, packId: packId)
                if nv.count == d {
                    for i in 0..<d { negAcc[i] += nv[i] }
                    encodedCount += 1
                }
            }
            if encodedCount > 0 {
                let negVec = AICoreMLSupport.l2Normalize(negAcc)
                let origQ = qVec
                var diff = [Float](repeating: 0, count: d)
                for i in 0..<d {
                    diff[i] = origQ[i] - 0.45 * negVec[i]
                }
                qVec = AICoreMLSupport.l2Normalize(diff)
                var dotOrig: Float = 0
                vDSP_dotpr(origQ, 1, qVec, 1, &dotOrig, vDSP_Length(d))
                negScaleFactor = max(0.65, min(1.0, dotOrig))
            }
        }
        return (qVec, negScaleFactor)
    }

    nonisolated static func bestVideoKeyframeScores(
        queryVec: [Float],
        kfSnap: KeyframeSearchSnapshot,
        dim d: Int,
        allowedIds: Set<String>?,
        limit: Int = 128
    ) -> [String: (cosine: Float, ts: Double)] {
        guard d > 0, queryVec.count == d, !kfSnap.isEmpty else { return [:] }

        // Primary path: partitioned Rust mmap VecIndex (`STATE_DIR/semantic/<libKey>/keyframes/`)
        // — zero Swift float32 matrix resident in RAM.
        if let kfVec = kfSnap.vecIndex, !kfSnap.uidToRecord.isEmpty {
            let allowedKfUids: [UInt64]? = allowedIds.map { set in
                var out: [UInt64] = []
                for (iid, recs) in kfSnap.byItemId where set.contains(iid) {
                    for rec in recs {
                        out.append(rec.vecUid)
                    }
                }
                return out
            }
            if let allowedKfUids, allowedKfUids.isEmpty {
                return [:]
            }
            let topK = min(10_000, max(256, limit * 4))
            let coarseK = min(50_000, max(1024, topK * 2))
            let hits = kfVec.searchScopedBitmap(
                queryVec: queryVec,
                scopeUids: allowedKfUids,
                lexicalUids: nil,
                topK: topK,
                coarseK: coarseK,
                minScore: nil,
                rrfK: 60.0,
                vecWeight: 1.0,
                lexWeight: 0.0
            )
            var bestById: [String: (cosine: Float, ts: Double)] = [:]
            for h in hits {
                guard let rec = kfSnap.uidToRecord[h.itemUid] else { continue }
                if let allowedIds, !allowedIds.contains(rec.itemId) { continue }
                let sc = h.cosine ?? h.score
                if let prev = bestById[rec.itemId] {
                    if sc > prev.cosine { bestById[rec.itemId] = (sc, rec.timestampSeconds) }
                } else {
                    bestById[rec.itemId] = (sc, rec.timestampSeconds)
                }
            }
            return bestById
        }

        // Legacy fallback when Rust keyframe VecIndex is unavailable.
        let vn = kfSnap.frames.count
        guard vn > 0, kfSnap.legacyMatrix.count == vn * d else { return [:] }
        var vScores = [Float](repeating: 0, count: vn)
        kfSnap.legacyMatrix.withUnsafeBufferPointer { mPtr in
            queryVec.withUnsafeBufferPointer { qPtr in
                vScores.withUnsafeMutableBufferPointer { oPtr in
                    guard let mp = mPtr.baseAddress, let qp = qPtr.baseAddress, let op = oPtr.baseAddress else { return }
                    vDSP_mmul(mp, 1, qp, 1, op, 1, vDSP_Length(vn), 1, vDSP_Length(d))
                }
            }
        }
        var bestById: [String: (cosine: Float, ts: Double)] = [:]
        for i in 0..<vn {
            let rec = kfSnap.frames[i]
            if let allowedIds, !allowedIds.contains(rec.itemId) { continue }
            let sc = vScores[i]
            if let prev = bestById[rec.itemId] {
                if sc > prev.cosine { bestById[rec.itemId] = (sc, rec.timestampSeconds) }
            } else {
                bestById[rec.itemId] = (sc, rec.timestampSeconds)
            }
        }
        return bestById
    }
}
