import Foundation

extension SemanticSearchEngine {
    private nonisolated static let vecIndexFileNames: [String] = [
        "header.bin", "uids.bin", "bits.bin", "scales.bin", "int8.bin", "wal.bin",
    ]

    nonisolated static func removeVecIndexFiles(in dir: URL) {
        let fm = FileManager.default
        for name in vecIndexFileNames {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// Loads `index.json` + Rust mmap `TroveVecIndexHandle`, seamlessly migrating legacy `embs.bin`
    /// on first open and dropping multi-GB float32 RAM matrices once quantized mmap slabs are active.
    nonisolated static func loadOrMigrateStore(
        dir: URL
    ) -> (meta: SemanticIndexMeta, rowIds: [String], matrix: [Float], vecIndex: TroveVecIndexHandle?, uidToItemId: [UInt64: String])? {
        let idxURL = dir.appendingPathComponent("index.json")
        guard let idxData = try? Data(contentsOf: idxURL),
              let meta = try? JSONDecoder().decode(SemanticIndexMeta.self, from: idxData),
              meta.version == 2,
              meta.dim > 0,
              !meta.items.isEmpty
        else { return nil }

        let rowCount = meta.items.count
        var ids = [String](repeating: "", count: rowCount)
        var uidMap: [UInt64: String] = [:]
        uidMap.reserveCapacity(rowCount)
        for (iid, e) in meta.items {
            if e.row >= 0 && e.row < rowCount {
                ids[e.row] = iid
            }
            if !iid.isEmpty {
                uidMap[TroveLibraryHandle.itemUid(forId: iid)] = iid
            }
        }

        if let vec = TroveVecIndexHandle(indexDir: dir.path, dim: UInt32(meta.dim)) {
            if let st = vec.stats(), st.aliveCount > 0 {
                // Pure Rust mmap VecIndex already active — zero Swift float32 RAM allocation!
                return (meta, ids, [], vec, uidMap)
            }
            // One-time smooth migration from legacy `embs.bin` into quantized Rust mmap VecIndex.
            let binURL = dir.appendingPathComponent("embs.bin")
            if let mat = AICoreMLSupport.readEmbeddingMatrix(from: binURL, expectedFloats: rowCount * meta.dim) {
                let chunkSize = 2048
                var offset = 0
                while offset < rowCount {
                    let end = min(rowCount, offset + chunkSize)
                    var chunkUids: [UInt64] = []
                    var chunkVecs: [Float] = []
                    chunkUids.reserveCapacity(end - offset)
                    chunkVecs.reserveCapacity((end - offset) * meta.dim)
                    for r in offset..<end {
                        let iid = ids[r]
                        guard !iid.isEmpty else { continue }
                        chunkUids.append(TroveLibraryHandle.itemUid(forId: iid))
                        let s = r * meta.dim
                        chunkVecs.append(contentsOf: mat[s..<(s + meta.dim)])
                    }
                    if !chunkUids.isEmpty {
                        _ = vec.upsertBatch(itemUids: chunkUids, vectorsFlat: chunkVecs)
                    }
                    offset = end
                }
                _ = vec.compact()
                if (vec.stats()?.aliveCount ?? 0) > 0 {
                    return (meta, ids, [], vec, uidMap)
                }
                return (meta, ids, mat, nil, uidMap)
            }
            return nil
        }

        // Fallback to legacy float32 embs.bin if Rust VecIndex could not be opened.
        guard let legacy = readFromDisk(dir: dir) else { return nil }
        return (legacy.meta, legacy.rowIds, legacy.matrix, nil, uidMap)
    }

    nonisolated static func readFromDisk(dir: URL) -> (meta: SemanticIndexMeta, rowIds: [String], matrix: [Float])? {
        let idxURL = dir.appendingPathComponent("index.json")
        let binURL = dir.appendingPathComponent("embs.bin")
        guard let idxData = try? Data(contentsOf: idxURL),
              let meta = try? JSONDecoder().decode(SemanticIndexMeta.self, from: idxData),
              meta.version == 2,
              meta.dim > 0
        else { return nil }

        let rowCount = meta.items.count
        guard rowCount > 0,
              let mat = AICoreMLSupport.readEmbeddingMatrix(from: binURL, expectedFloats: rowCount * meta.dim)
        else { return nil }

        var ids = [String](repeating: "", count: rowCount)
        for (iid, e) in meta.items where e.row >= 0 && e.row < rowCount {
            ids[e.row] = iid
        }
        return (meta, ids, mat)
    }

    nonisolated static func writeToDisk(dir: URL, meta: SemanticIndexMeta, matrix: [Float]) throws {
        try AICoreMLSupport.writeEmbeddingMatrix(matrix, to: dir.appendingPathComponent("embs.bin"))
        try AICoreMLSupport.writeAtomicJSON(meta, to: dir.appendingPathComponent("index.json"))
    }

    /// Loads `video_keyframes.json` + partitioned Rust mmap `TroveVecIndexHandle` (`keyframes/`),
    /// seamlessly migrating legacy float32 `video_keyframes.bin` on first open and dropping resident Swift heap RAM.
    nonisolated static func loadOrMigrateVideoKeyframes(
        dir: URL, model: String, dimension: Int
    ) -> (
        meta: VideoKeyframeIndexMeta,
        matrix: [Float],
        vecIndex: TroveVecIndexHandle?,
        uidMap: [UInt64: VideoKeyframeRecord],
        byItem: [String: [VideoKeyframeRecord]]
    )? {
        let idxURL = dir.appendingPathComponent("video_keyframes.json")
        guard let idxData = try? Data(contentsOf: idxURL),
              let rawMeta = try? JSONDecoder().decode(VideoKeyframeIndexMeta.self, from: idxData),
              rawMeta.version >= 1,
              rawMeta.dim > 0, rawMeta.dim == dimension, rawMeta.modelId == model
        else { return nil }

        // Normalize deterministic per-video frameIdx (0, 1, 2...) so keyframeUid is stable across reloads.
        var perItemCounter: [String: Int] = [:]
        var normalizedFrames: [VideoKeyframeRecord] = []
        var byItem: [String: [VideoKeyframeRecord]] = [:]
        var uidMap: [UInt64: VideoKeyframeRecord] = [:]
        normalizedFrames.reserveCapacity(rawMeta.frames.count)
        uidMap.reserveCapacity(rawMeta.frames.count)

        for f in rawMeta.frames {
            let fIdx: Int
            if let existing = f.frameIdx {
                fIdx = existing
                perItemCounter[f.itemId] = max(perItemCounter[f.itemId] ?? 0, existing + 1)
            } else {
                let c = perItemCounter[f.itemId] ?? 0
                perItemCounter[f.itemId] = c + 1
                fIdx = c
            }
            let rec = VideoKeyframeRecord(
                itemId: f.itemId,
                timestampSeconds: f.timestampSeconds,
                row: f.row,
                frameIdx: fIdx,
                isShotCut: f.isShotCut,
                storageUid: f.storageUid
            )
            normalizedFrames.append(rec)
            byItem[rec.itemId, default: []].append(rec)
            uidMap[rec.vecUid] = rec
        }

        let normMeta = VideoKeyframeIndexMeta(
            version: 2,
            modelId: rawMeta.modelId,
            dim: rawMeta.dim,
            frames: normalizedFrames,
            indexedVideoStamps: rawMeta.indexedVideoStamps,
            updatedAt: rawMeta.updatedAt
        )

        let kfDir = TrovePaths.ensureDirectory(Self.keyframesDirectory(for: dir))
        if let kfVec = TroveVecIndexHandle(indexDir: kfDir.path, dim: UInt32(normMeta.dim)) {
            if let st = kfVec.stats(), st.aliveCount >= normalizedFrames.count {
                // Partitioned Rust mmap keyframe VecIndex active -> zero resident Swift float32 matrix!
                return (normMeta, [], kfVec, uidMap, byItem)
            }
            // Smooth one-time migration from legacy `video_keyframes.bin` into `keyframes/` VecIndex.
            let binURL = dir.appendingPathComponent("video_keyframes.bin")
            if let mat = AICoreMLSupport.readEmbeddingMatrix(from: binURL, expectedFloats: normalizedFrames.count * normMeta.dim) {
                let chunkSize = 2048
                var offset = 0
                while offset < normalizedFrames.count {
                    let end = min(normalizedFrames.count, offset + chunkSize)
                    var chunkUids: [UInt64] = []
                    var chunkVecs: [Float] = []
                    chunkUids.reserveCapacity(end - offset)
                    chunkVecs.reserveCapacity((end - offset) * normMeta.dim)
                    for r in offset..<end {
                        let rec = normalizedFrames[r]
                        let srcRow = (rec.row >= 0 && (rec.row + 1) * normMeta.dim <= mat.count) ? rec.row : r
                        let s = srcRow * normMeta.dim
                        guard s + normMeta.dim <= mat.count else { continue }
                        chunkUids.append(rec.vecUid)
                        chunkVecs.append(contentsOf: mat[s..<(s + normMeta.dim)])
                    }
                    if !chunkUids.isEmpty {
                        guard kfVec.upsertBatch(itemUids: chunkUids, vectorsFlat: chunkVecs) == chunkUids.count else {
                            return (normMeta, mat, nil, uidMap, byItem)
                        }
                    }
                    offset = end
                }
                if kfVec.compact() >= 0, (kfVec.stats()?.aliveCount ?? 0) >= normalizedFrames.count {
                    do { try AICoreMLSupport.writeAtomicJSON(normMeta, to: idxURL) }
                    catch { return (normMeta, mat, nil, uidMap, byItem) }
                    try? FileManager.default.removeItem(at: binURL)
                    return (normMeta, [], kfVec, uidMap, byItem)
                }
                return (normMeta, mat, nil, uidMap, byItem)
            }
            return nil
        }

        // Legacy fallback when Rust VecIndex cannot be opened.
        guard let legacy = readVideoKeyframesFromDisk(dir: dir) else { return nil }
        return (normMeta, legacy.matrix, nil, uidMap, byItem)
    }

    nonisolated static func readVideoKeyframesFromDisk(dir: URL) -> (meta: VideoKeyframeIndexMeta, matrix: [Float])? {
        let idxURL = dir.appendingPathComponent("video_keyframes.json")
        let binURL = dir.appendingPathComponent("video_keyframes.bin")
        guard let idxData = try? Data(contentsOf: idxURL),
              let meta = try? JSONDecoder().decode(VideoKeyframeIndexMeta.self, from: idxData),
              meta.version >= 1,
              meta.dim > 0,
              !meta.frames.isEmpty,
              let mat = AICoreMLSupport.readEmbeddingMatrix(from: binURL, expectedFloats: meta.frames.count * meta.dim)
        else { return nil }
        return (meta, mat)
    }

    nonisolated static func writeVideoKeyframesToDisk(dir: URL, meta: VideoKeyframeIndexMeta, matrix: [Float]) throws {
        try AICoreMLSupport.writeEmbeddingMatrix(matrix, to: dir.appendingPathComponent("video_keyframes.bin"))
        try AICoreMLSupport.writeAtomicJSON(meta, to: dir.appendingPathComponent("video_keyframes.json"))
    }
}
