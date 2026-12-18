import Foundation

extension FaceRecognitionEngine {
    /// Reads face + person centroid vectors into a flat `[(F + P) * dim]` matrix on demand from
    /// partitioned Rust `mmap VecIndex` (used only transiently off-MainActor during full reclustering).
    nonisolated static func materializeMatrixFromVecIndex(
        meta: FaceIndexMeta,
        vecIndex: TroveVecIndexHandle,
        includeCentroids: Bool = true
    ) -> [Float] {
        let dim = meta.dim
        let fCount = meta.faces.count
        let pCount = includeCentroids ? meta.people.count : 0
        guard dim > 0, (fCount + pCount) > 0 else { return [] }

        var uids: [UInt64] = []
        uids.reserveCapacity(fCount + pCount)
        for (r, f) in meta.faces.enumerated() {
            uids.append(f.vecUid(row: r))
        }
        if includeCentroids {
            for p in meta.people {
                uids.append(Self.centroidUid(forPersonId: p.id))
            }
        }
        let fetched = vecIndex.getVectorsBatch(uids: uids)
        var out = [Float](repeating: 0, count: (fCount + pCount) * dim)
        for (r, f) in meta.faces.enumerated() {
            if let v = fetched[f.vecUid(row: r)], v.count == dim {
                let dst = r * dim
                for k in 0..<dim { out[dst + k] = v[k] }
            }
        }
        if includeCentroids {
            for (pi, p) in meta.people.enumerated() {
                if let v = fetched[Self.centroidUid(forPersonId: p.id)], v.count == dim {
                    let dst = (fCount + pi) * dim
                    for k in 0..<dim { out[dst + k] = v[k] }
                }
            }
        }
        return out
    }

    /// Batch-upserts all face vectors and person centroid vectors from `matrix` into partitioned `vecIndex`.
    @discardableResult
    nonisolated static func upsertFullMatrixToVecIndex(
        meta: FaceIndexMeta,
        matrix: [Float],
        vecIndex: TroveVecIndexHandle,
        compact: Bool = true,
        retainedFaceCount: Int = 0
    ) -> Bool {
        let dim = meta.dim
        guard dim > 0 else { return false }
        let chunkSize = 2048

        let fCount = meta.faces.count
        var offset = retainedFaceCount
        while offset < fCount {
            let end = min(fCount, offset + chunkSize)
            var uids: [UInt64] = []
            var flat: [Float] = []
            uids.reserveCapacity(end - offset)
            flat.reserveCapacity((end - offset) * dim)
            for r in offset..<end {
                let s = r * dim
                guard s + dim <= matrix.count else { return false }
                uids.append(meta.faces[r].vecUid(row: r))
                flat.append(contentsOf: matrix[s..<(s + dim)])
            }
            if !uids.isEmpty {
                guard vecIndex.upsertBatch(itemUids: uids, vectorsFlat: flat) == uids.count else { return false }
            }
            offset = end
        }

        let pCount = meta.people.count
        if pCount > 0 {
            var pOffset = 0
            while pOffset < pCount {
                let end = min(pCount, pOffset + chunkSize)
                var uids: [UInt64] = []
                var flat: [Float] = []
                uids.reserveCapacity(end - pOffset)
                flat.reserveCapacity((end - pOffset) * dim)
                for pi in pOffset..<end {
                    let p = meta.people[pi]
                    let s = p.row * dim
                    guard s >= 0, s + dim <= matrix.count else { return false }
                    uids.append(Self.centroidUid(forPersonId: p.id))
                    flat.append(contentsOf: matrix[s..<(s + dim)])
                }
                if !uids.isEmpty {
                    guard vecIndex.upsertBatch(itemUids: uids, vectorsFlat: flat) == uids.count else { return false }
                }
                pOffset = end
            }
        }

        return !compact || vecIndex.compact() >= 0
    }

    nonisolated static func cleanupOrphanFaceCrops(in faceCropsDir: URL, validFaceCount: Int) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: faceCropsDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for url in urls where url.pathExtension.lowercased() == "jpg" {
            let stem = url.deletingPathExtension().lastPathComponent
            if let rowIdx = Int(stem), rowIdx < 0 || rowIdx >= validFaceCount {
                try? fm.removeItem(at: url)
            }
        }
    }

    /// Removes orphaned `crops/<pid>.jpg` person cover thumbnails for person IDs no longer in `meta.people`.
    nonisolated static func cleanupOrphanPersonCrops(in cropsDir: URL, validPersonIds: Set<String>) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cropsDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for url in urls {
            let ext = url.pathExtension.lowercased()
            guard ext == "jpg" || ext == "webp" || ext == "png" else { continue }
            let pid = url.deletingPathExtension().lastPathComponent
            if !validPersonIds.contains(pid) {
                try? fm.removeItem(at: url)
            }
        }
    }

    // MARK: - Disk I/O & Smooth Rust mmap VecIndex Migration

    /// Loads `index.json` + partitioned Rust mmap `TroveVecIndexHandle` (`STATE_DIR/facecache/<libKey>/vec/`),
    /// seamlessly migrating legacy float32 `embs.bin` on first open and dropping 500k Swift heap matrices.
    nonisolated static func loadOrMigrateV2FromDisk(
        dir: URL
    ) -> (meta: FaceIndexMeta, matrix: [Float], vecIndex: TroveVecIndexHandle?)? {
        let idxURL = dir.appendingPathComponent("index.json")
        let binURL = dir.appendingPathComponent("embs.bin")
        guard let data = try? Data(contentsOf: idxURL),
              var meta = try? JSONDecoder().decode(FaceIndexMeta.self, from: data),
              meta.v >= 2,
              meta.dim > 0
        else { return nil }

        var assignedMissingFids = false
        for idx in meta.faces.indices {
            if meta.faces[idx].fid == nil || meta.faces[idx].fid?.isEmpty == true {
                meta.faces[idx].fid = meta.faces[idx].resolvedFaceId(row: idx)
                assignedMissingFids = true
            }
        }

        let vecDir = TrovePaths.ensureDirectory(Self.vecDirectory(for: dir))
        if let vh = TroveVecIndexHandle(indexDir: vecDir.path, dim: UInt32(meta.dim)) {
            let alive = vh.stats()?.aliveCount ?? 0
            if alive > 0 || meta.faces.isEmpty {
                if assignedMissingFids {
                    try? Self.writeMetaOnlyToDisk(dir: dir, meta: meta)
                }
                return (meta, [], vh)
            }
            // One-time smooth migration from legacy float32 `embs.bin` into partitioned Rust mmap VecIndex.
            let totalRows = meta.faces.count + meta.people.count
            if totalRows > 0,
               let legacyMat = AICoreMLSupport.readEmbeddingMatrix(from: binURL, expectedFloats: totalRows * meta.dim)
            {
                if Self.upsertFullMatrixToVecIndex(meta: meta, matrix: legacyMat, vecIndex: vh, compact: true),
                   (vh.stats()?.aliveCount ?? 0) >= totalRows {
                    try? Self.writeMetaOnlyToDisk(dir: dir, meta: meta)
                    try? FileManager.default.removeItem(at: binURL)
                    return (meta, [], vh)
                }
                return (meta, legacyMat, nil)
            }
            return (meta, [], vh)
        }

        // Legacy fallback when Rust VecIndex cannot be opened.
        guard let legacy = readV2FromDisk(dir: dir) else { return nil }
        return (legacy.meta, legacy.matrix, nil)
    }

    nonisolated static func readV2FromDisk(dir: URL) -> (meta: FaceIndexMeta, matrix: [Float])? {
        let idxURL = dir.appendingPathComponent("index.json")
        let binURL = dir.appendingPathComponent("embs.bin")
        guard let data = try? Data(contentsOf: idxURL),
              let meta = try? JSONDecoder().decode(FaceIndexMeta.self, from: data),
              meta.v >= 2,
              meta.dim > 0
        else { return nil }

        let totalRows = meta.faces.count + meta.people.count
        let mat: [Float]
        if totalRows > 0 {
            mat = AICoreMLSupport.readEmbeddingMatrix(from: binURL, expectedFloats: totalRows * meta.dim) ?? []
        } else {
            mat = []
        }
        return (meta, mat)
    }

    nonisolated static func writeMetaOnlyToDisk(dir: URL, meta: FaceIndexMeta) throws {
        try AICoreMLSupport.writeAtomicJSON(meta, to: dir.appendingPathComponent("index.json"))
    }

    nonisolated static func writeFullToDisk(dir: URL, meta: FaceIndexMeta, matrix: [Float]) throws {
        try AICoreMLSupport.writeEmbeddingMatrix(matrix, to: dir.appendingPathComponent("embs.bin"))
        try AICoreMLSupport.writeAtomicJSON(meta, to: dir.appendingPathComponent("index.json"))
    }
}
