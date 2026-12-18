import Accelerate
import Foundation
@preconcurrency import Vision

/// Partitioned out-of-library Rust mmap `VecIndex` store for Apple Vision image FeaturePrint vectors:
/// - macOS 14+: `VNGenerateImageFeaturePrintRequestRevision2` (768-d)
/// - macOS 13:  `VNGenerateImageFeaturePrintRequestRevision1` (2048-d)
///
/// P0-08 & P0-03 invariants:
/// - **Zero resident Swift `[Float]` matrix**: eliminates the 1.54 GiB (Rev 2) / 4.10 GiB (Rev 1)
///   500k heap matrix by storing and searching quantized vectors strictly in Rust mmap `VecIndex`
///   under `STATE_DIR/vision/<libKey>/vec/` (`TroveVecIndexHandle`), with only a bounded write-batch
///   buffer (`<= 64` vectors ≈ 192 KiB) in Swift RAM.
/// - **Seamless zero-spike migration**: streams legacy `prints_v8_rev*.bin` (2048-row chunks ≈ 6 MiB peak)
///   and `prints_v7.archive` directly into `vec/` and removes obsolete monolithic files after verification.
/// - **Private Vault zero-leak gate**: refuses to persist or return Private Vault assets via
///   `VaultCacheGate.shared` and supports immediate RAM + `VecIndex` + metadata purge on lock.
final class FeaturePrintBinaryStore: @unchecked Sendable {
    static let vecDirectoryName = "vec"
    static let vecMetaFilename = "vec_meta.json"
    static let rev2BinaryFilename = "prints_v8_rev2.bin"
    static let rev1BinaryFilename = "prints_v8_rev1.bin"
    static let legacyArchiveFilename = "prints_v7.archive"

    /// Active Vision FeaturePrint revision: Rev 2 (768-d) on macOS 14+, Rev 1 (2048-d) on macOS 13.
    static var targetRevision: Int {
        if #available(macOS 14.0, *) {
            return VNGenerateImageFeaturePrintRequestRevision2
        }
        return VNGenerateImageFeaturePrintRequestRevision1
    }

    /// Revision-keyed legacy cache filename so Rev 1 (2048-d) and Rev 2 (768-d) files never collide.
    static var binaryFilename: String {
        binaryFilename(forRevision: targetRevision)
    }

    static func binaryFilename(forRevision revision: Int) -> String {
        if #available(macOS 14.0, *), revision == VNGenerateImageFeaturePrintRequestRevision2 {
            return rev2BinaryFilename
        }
        if revision == VNGenerateImageFeaturePrintRequestRevision1 {
            return rev1BinaryFilename
        }
        return "prints_v8_rev\(revision).bin"
    }

    /// Expected vector dimensionality for `targetRevision` (`768` for Rev 2, `2048` for Rev 1).
    static var expectedVectorDimension: Int {
        expectedVectorDimension(forRevision: targetRevision)
    }

    static func expectedVectorDimension(forRevision revision: Int) -> Int {
        if #available(macOS 14.0, *), revision == VNGenerateImageFeaturePrintRequestRevision2 {
            return 768
        }
        if revision == VNGenerateImageFeaturePrintRequestRevision1 {
            return 2048
        }
        return 0
    }

    static func isValidDimension(_ dim: Int, forRevision revision: Int) -> Bool {
        guard dim > 0, dim <= 8192 else { return false }
        let expected = expectedVectorDimension(forRevision: revision)
        return expected > 0 && dim == expected
    }

    static var revisionDisplayLabel: String {
        if #available(macOS 14.0, *) {
            return "Rev 2"
        }
        return "Rev 1"
    }

    private struct VecMetaDoc: Codable {
        var version: Int
        var revision: Int
        var dim: Int
        var itemIds: [String]
        var updatedAt: Double
    }

    private static let vecMetaVersion = 1
    private static let magic: [UInt8] = [0x54, 0x56, 0x46, 0x50] // "TVFP"
    private static let formatVersion: UInt32 = 2
    private static let maxPendingUpserts = 64
    private static let vecIndexFileNames = [
        "header.bin", "uids.bin", "bits.bin", "int8.bin", "scales.bin", "tombstones.bin", "wal.bin",
    ]

    private let lock = NSLock()
    private var vecIndex: TroveVecIndexHandle?
    private var indexedIds: Set<String> = []
    private var uidToItemId: [UInt64: String] = [:]
    /// Bounded write-coalescing buffer (`<= 64` vectors ≈ 192 KiB) flushed into Rust mmap `VecIndex`.
    private var pendingUpserts: [String: [Float]] = [:]
    private var upsertsSinceCompact: Int = 0
    private var metaDirty: Bool = false
    private var dim: Int = 0
    private var storedRevision: Int = FeaturePrintBinaryStore.targetRevision
    private var loadedDir: URL?
    private var generation: UInt64 = 0

    func currentGeneration() -> UInt64 {
        lock.withLock { generation }
    }

    func count() -> Int {
        lock.withLock { indexedIds.count }
    }

    func dimension() -> Int {
        lock.withLock { dim }
    }

    func revision() -> Int {
        lock.withLock { storedRevision }
    }

    func contains(_ itemId: String) -> Bool {
        guard !itemId.isEmpty else { return false }
        if VaultCacheGate.shared.isVaultAsset(itemId: itemId) {
            return false
        }
        return lock.withLock { indexedIds.contains(itemId) }
    }

    func vector(for itemId: String) -> [Float]? {
        guard !itemId.isEmpty, !VaultCacheGate.shared.isLockedVaultAsset(itemId: itemId) else {
            return nil
        }
        let (pending, handle, hasId): ([Float]?, TroveVecIndexHandle?, Bool) = lock.withLock {
            if let p = pendingUpserts[itemId] {
                return (p, nil, true)
            }
            return (nil, vecIndex, indexedIds.contains(itemId))
        }
        if let pending { return pending }
        guard hasId, let handle else { return nil }
        return handle.getVector(itemUid: TroveLibraryHandle.itemUid(forId: itemId))
    }

    /// Bounded O(|itemIds| * dim) batch vector fetch directly from Rust mmap `VecIndex`
    /// (used by `SmartCullingEngine` burst clustering without materializing a full-library matrix).
    func vectorMatrix(for itemIds: [String]) -> (ids: [String], matrix: [Float], dim: Int) {
        guard !itemIds.isEmpty else { return ([], [], dimension()) }
        flushPendingUpserts()

        let (handle, activeDim, validIds): (TroveVecIndexHandle?, Int, [String]) = lock.withLock {
            guard dim > 0 else { return (nil, 0, []) }
            var seen = Set<String>(minimumCapacity: itemIds.count)
            var out: [String] = []
            out.reserveCapacity(itemIds.count)
            for iid in itemIds where !iid.isEmpty && seen.insert(iid).inserted {
                guard indexedIds.contains(iid),
                      !VaultCacheGate.shared.isVaultAsset(itemId: iid)
                else { continue }
                out.append(iid)
            }
            return (vecIndex, dim, out)
        }
        guard activeDim > 0, !validIds.isEmpty, let handle else {
            return ([], [], activeDim)
        }

        let uids = validIds.map { TroveLibraryHandle.itemUid(forId: $0) }
        let fetched = handle.getVectorsBatch(uids: uids)
        guard !fetched.isEmpty else { return ([], [], activeDim) }

        var outIds: [String] = []
        var outMat: [Float] = []
        outIds.reserveCapacity(fetched.count)
        outMat.reserveCapacity(fetched.count * activeDim)
        for (idx, iid) in validIds.enumerated() {
            if let vec = fetched[uids[idx]], vec.count == activeDim {
                outIds.append(iid)
                outMat.append(contentsOf: vec)
            }
        }
        return (outIds, outMat, activeDim)
    }

    /// Bounded compatibility snapshot capped at `maxItems` so callers can never materialize a multi-GB matrix.
    func matrixSnapshot(maxItems: Int = 4096) -> (ids: [String], matrix: [Float], dim: Int) {
        let subsetIds: [String] = lock.withLock {
            guard dim > 0, !indexedIds.isEmpty else { return [] }
            let cap = max(0, maxItems)
            if indexedIds.count <= cap {
                return Array(indexedIds)
            }
            return Array(indexedIds.prefix(cap))
        }
        guard !subsetIds.isEmpty else { return ([], [], dimension()) }
        return vectorMatrix(for: subsetIds)
    }

    func setVector(
        _ rawVec: [Float],
        for itemId: String,
        expectedDir: URL?,
        expectedGen: UInt64? = nil,
        revision: Int = FeaturePrintBinaryStore.targetRevision
    ) {
        guard !rawVec.isEmpty,
              !itemId.isEmpty,
              revision == Self.targetRevision,
              Self.isValidDimension(rawVec.count, forRevision: revision),
              !VaultCacheGate.shared.shouldBlockDiskWrite(itemId: itemId)
        else { return }

        let vec = AICoreMLSupport.l2Normalize(rawVec)
        let uid = TroveLibraryHandle.itemUid(forId: itemId)

        var batchToFlush: (handle: TroveVecIndexHandle?, dir: URL?, dim: Int, uids: [UInt64], flat: [Float])? = nil

        lock.withLock {
            if let expectedDir, loadedDir != expectedDir { return }
            if let expectedGen, generation != expectedGen { return }
            guard storedRevision == revision else { return }
            if dim == 0 {
                dim = vec.count
            } else if vec.count != dim {
                return
            }

            indexedIds.insert(itemId)
            uidToItemId[uid] = itemId
            pendingUpserts[itemId] = vec
            metaDirty = true

            if pendingUpserts.count >= Self.maxPendingUpserts {
                var uids: [UInt64] = []
                var flat: [Float] = []
                uids.reserveCapacity(pendingUpserts.count)
                flat.reserveCapacity(pendingUpserts.count * dim)
                for (pid, pvec) in pendingUpserts {
                    guard pvec.count == dim, !VaultCacheGate.shared.shouldBlockDiskWrite(itemId: pid) else { continue }
                    uids.append(TroveLibraryHandle.itemUid(forId: pid))
                    flat.append(contentsOf: pvec)
                }
                pendingUpserts.removeAll(keepingCapacity: true)
                batchToFlush = (vecIndex, loadedDir, dim, uids, flat)
            }
        }

        if let batch = batchToFlush, !batch.uids.isEmpty {
            let activeHandle = batch.handle ?? ensureVecHandle(forDir: batch.dir, dim: batch.dim)
            if let activeHandle {
                _ = activeHandle.upsertBatch(itemUids: batch.uids, vectorsFlat: batch.flat)
                lock.withLock {
                    upsertsSinceCompact += batch.uids.count
                }
            }
        }
    }

    func clear() {
        let oldHandle: TroveVecIndexHandle? = lock.withLock {
            generation &+= 1
            let h = vecIndex
            vecIndex = nil
            loadedDir = nil
            indexedIds.removeAll()
            uidToItemId.removeAll()
            pendingUpserts.removeAll()
            upsertsSinceCompact = 0
            metaDirty = false
            dim = 0
            storedRevision = Self.targetRevision
            return h
        }
        oldHandle?.close()
    }

    func clearPrints(for dir: URL?) {
        let oldHandle: TroveVecIndexHandle? = lock.withLock {
            generation &+= 1
            let h = vecIndex
            vecIndex = nil
            loadedDir = dir
            indexedIds.removeAll()
            uidToItemId.removeAll()
            pendingUpserts.removeAll()
            upsertsSinceCompact = 0
            metaDirty = false
            dim = 0
            storedRevision = Self.targetRevision
            return h
        }
        oldHandle?.close()
    }

    /// P0-03: Immediately purges any Private Vault FeaturePrint vectors from RAM, Rust mmap `VecIndex`, and metadata.
    @discardableResult
    func purgeVaultAssets(itemIds: Set<String>) -> Int {
        guard !itemIds.isEmpty else { return count() }

        let work: (
            handle: TroveVecIndexHandle?,
            dir: URL?,
            removedUids: [UInt64],
            remainingIds: [String],
            activeDim: Int,
            activeRev: Int,
            remainingCount: Int
        ) = lock.withLock {
            var removedUids: [UInt64] = []
            removedUids.reserveCapacity(itemIds.count)
            for iid in itemIds {
                let hadPending = pendingUpserts.removeValue(forKey: iid) != nil
                let hadIndexed = indexedIds.remove(iid) != nil
                let uid = TroveLibraryHandle.itemUid(forId: iid)
                uidToItemId.removeValue(forKey: uid)
                if hadPending || hadIndexed {
                    removedUids.append(uid)
                }
            }
            if !removedUids.isEmpty {
                metaDirty = true
            }
            return (
                vecIndex,
                loadedDir,
                removedUids,
                Array(indexedIds),
                dim,
                storedRevision,
                indexedIds.count
            )
        }

        if !work.removedUids.isEmpty {
            if let handle = work.handle {
                _ = handle.removeBatch(itemUids: work.removedUids)
                _ = handle.compact()
            }
            if let dir = work.dir, work.activeDim > 0 {
                let doc = VecMetaDoc(
                    version: Self.vecMetaVersion,
                    revision: work.activeRev,
                    dim: work.activeDim,
                    itemIds: work.remainingIds,
                    updatedAt: Date().timeIntervalSince1970
                )
                try? Self.writeVecMeta(doc, to: dir.appendingPathComponent(Self.vecMetaFilename))
                lock.withLock {
                    if loadedDir == dir {
                        metaDirty = false
                    }
                }
            }
        }
        return work.remainingCount
    }

    /// Computes a Vision FeaturePrint (Rev 2 on macOS 14+, Rev 1 on macOS 13) L2-normalized Float vector.
    static func computeFeaturePrintVectorSync(imagePath: String) -> [Float]? {
        guard let cgImg = AICoreMLSupport.loadCGImage(path: imagePath, maxSide: 512) else { return nil }
        return computeFeaturePrintVectorSync(cgImage: cgImg)
    }

    static func computeFeaturePrintVectorSync(cgImage: CGImage) -> [Float]? {
        let req = VNGenerateImageFeaturePrintRequest()
        let rev = targetRevision
        req.revision = rev
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([req])
        } catch {
            fputs("[FeaturePrintBinaryStore] Vision \(revisionDisplayLabel) feature print failed: \(error.localizedDescription)\n", stderr)
            return nil
        }
        guard let obs = req.results?.first as? VNFeaturePrintObservation,
              obs.requestRevision == rev,
              let vec = extractNormalizedFloatVector(from: obs),
              isValidDimension(vec.count, forRevision: rev)
        else { return nil }
        return vec
    }

    /// Extracts raw float features directly from `VNFeaturePrintObservation.data` (no NSKeyedArchiver bloat).
    static func extractNormalizedFloatVector(from obs: VNFeaturePrintObservation) -> [Float]? {
        let count = obs.elementCount
        guard count > 0 else { return nil }
        let data = obs.data
        var vec = [Float](repeating: 0, count: count)
        switch obs.elementType {
        case .float:
            let byteCount = count * MemoryLayout<Float>.size
            guard data.count >= byteCount else { return nil }
            data.withUnsafeBytes { raw in
                guard let srcBase = raw.baseAddress else { return }
                vec.withUnsafeMutableBytes { dst in
                    dst.copyBytes(from: UnsafeRawBufferPointer(start: srcBase, count: byteCount))
                }
            }
        case .double:
            let byteCount = count * MemoryLayout<Double>.size
            guard data.count >= byteCount else { return nil }
            data.withUnsafeBytes { raw in
                for i in 0..<count {
                    let val = raw.loadUnaligned(fromByteOffset: i * MemoryLayout<Double>.size, as: Double.self)
                    vec[i] = Float(val)
                }
            }
        default:
            return nil
        }
        return AICoreMLSupport.l2Normalize(vec)
    }

    /// Loads the partitioned out-of-library Rust mmap `VecIndex` (`STATE_DIR/vision/<libKey>/vec/`),
    /// or seamlessly stream-migrates legacy `prints_v8_rev*.bin` / `prints_v7.archive` with zero multi-GB RAM spikes.
    func load(from dir: URL) -> Int? {
        let activeRev = Self.targetRevision
        let expectedDim = Self.expectedVectorDimension(forRevision: activeRev)
        guard expectedDim > 0 else { return nil }

        let (alreadyLoaded, prevHandle, loadGen): (Int?, TroveVecIndexHandle?, UInt64) = lock.withLock {
            if loadedDir == dir && storedRevision == activeRev && (vecIndex != nil || !indexedIds.isEmpty) {
                return (indexedIds.count, nil, generation)
            }
            generation &+= 1
            let oldH = vecIndex
            vecIndex = nil
            loadedDir = dir
            storedRevision = activeRev
            indexedIds.removeAll()
            uidToItemId.removeAll()
            pendingUpserts.removeAll()
            upsertsSinceCompact = 0
            metaDirty = false
            dim = expectedDim
            return (nil, oldH, generation)
        }
        prevHandle?.close()
        if let c = alreadyLoaded { return c }

        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let vecDir = dir.appendingPathComponent(Self.vecDirectoryName, isDirectory: true)
        let metaURL = dir.appendingPathComponent(Self.vecMetaFilename)
        let existingMeta = Self.readVecMeta(at: metaURL)

        // Reset stale VecIndex if OS Vision revision / vector dimensionality changed (e.g., Rev 1 -> Rev 2).
        if let existingMeta, (existingMeta.revision != activeRev || existingMeta.dim != expectedDim) {
            Self.wipeVecIndexFiles(in: vecDir)
            try? fm.removeItem(at: metaURL)
        }

        guard let handle = Self.openOrResetVecIndex(at: vecDir, dim: expectedDim) else {
            fputs("[FeaturePrintBinaryStore] failed opening mmap VecIndex at \(vecDir.path)\n", stderr)
            return lock.withLock { (loadedDir == dir && generation == loadGen) ? 0 : nil }
        }

        // Fast path: partitioned mmap VecIndex + matching metadata sidecar already populated (0 float32 RAM!).
        if let meta = existingMeta,
           meta.revision == activeRev,
           meta.dim == expectedDim,
           !meta.itemIds.isEmpty,
           (handle.stats()?.aliveCount ?? 0) > 0
        {
            var cleanIds: [String] = []
            cleanIds.reserveCapacity(meta.itemIds.count)
            var vaultUidsToPurge: [UInt64] = []
            for iid in meta.itemIds where !iid.isEmpty {
                if VaultCacheGate.shared.isVaultAsset(itemId: iid) {
                    vaultUidsToPurge.append(TroveLibraryHandle.itemUid(forId: iid))
                } else {
                    cleanIds.append(iid)
                }
            }
            if !vaultUidsToPurge.isEmpty {
                _ = handle.removeBatch(itemUids: vaultUidsToPurge)
                _ = handle.compact()
                let updatedDoc = VecMetaDoc(
                    version: Self.vecMetaVersion,
                    revision: activeRev,
                    dim: expectedDim,
                    itemIds: cleanIds,
                    updatedAt: Date().timeIntervalSince1970
                )
                try? Self.writeVecMeta(updatedDoc, to: metaURL)
            }
            return commitLoadedHandle(
                handle: handle,
                ids: cleanIds,
                dim: expectedDim,
                revision: activeRev,
                expectedDir: dir,
                expectedGen: loadGen
            )
        }

        // Migration path 1: stream-migrate legacy monolithic `prints_v8_rev*.bin` in bounded 2048-row chunks (~6 MiB peak).
        let binURL = dir.appendingPathComponent(Self.binaryFilename(forRevision: activeRev))
        if fm.fileExists(atPath: binURL.path),
           let migratedIds = Self.streamMigrateLegacyBinary(
               from: binURL,
               expectedRevision: activeRev,
               expectedDim: expectedDim,
               into: handle
           )
        {
            if !migratedIds.isEmpty {
                _ = handle.compact()
            }
            let doc = VecMetaDoc(
                version: Self.vecMetaVersion,
                revision: activeRev,
                dim: expectedDim,
                itemIds: migratedIds,
                updatedAt: Date().timeIntervalSince1970
            )
            try? Self.writeVecMeta(doc, to: metaURL)
            if migratedIds.isEmpty || (handle.stats()?.aliveCount ?? 0) > 0 {
                try? fm.removeItem(at: binURL)
            }
            return commitLoadedHandle(
                handle: handle,
                ids: migratedIds,
                dim: expectedDim,
                revision: activeRev,
                expectedDir: dir,
                expectedGen: loadGen
            )
        }

        // Migration path 2: legacy JSON+Base64 `prints_v7.archive`.
        let legacyURL = dir.appendingPathComponent(Self.legacyArchiveFilename)
        if fm.fileExists(atPath: legacyURL.path),
           let migratedIds = Self.streamMigrateLegacyArchive(
               from: legacyURL,
               expectedRevision: activeRev,
               expectedDim: expectedDim,
               into: handle
           )
        {
            if !migratedIds.isEmpty {
                _ = handle.compact()
            }
            let doc = VecMetaDoc(
                version: Self.vecMetaVersion,
                revision: activeRev,
                dim: expectedDim,
                itemIds: migratedIds,
                updatedAt: Date().timeIntervalSince1970
            )
            try? Self.writeVecMeta(doc, to: metaURL)
            if !migratedIds.isEmpty || Self.targetRevision >= 2 {
                try? fm.removeItem(at: legacyURL)
            }
            return commitLoadedHandle(
                handle: handle,
                ids: migratedIds,
                dim: expectedDim,
                revision: activeRev,
                expectedDir: dir,
                expectedGen: loadGen
            )
        }

        // Fresh empty library store: bind open handle ready for incremental upserts.
        return commitLoadedHandle(
            handle: handle,
            ids: [],
            dim: expectedDim,
            revision: activeRev,
            expectedDir: dir,
            expectedGen: loadGen
        )
    }

    private func commitLoadedHandle(
        handle: TroveVecIndexHandle,
        ids: [String],
        dim loadedDim: Int,
        revision loadedRev: Int,
        expectedDir: URL,
        expectedGen: UInt64
    ) -> Int? {
        let shouldCloseHandle: Bool = lock.withLock {
            guard loadedDir == expectedDir, generation == expectedGen else {
                return true
            }
            guard loadedRev == Self.targetRevision,
                  storedRevision == loadedRev,
                  Self.isValidDimension(loadedDim, forRevision: loadedRev)
            else {
                return true
            }
            self.vecIndex = handle
            self.dim = loadedDim
            if !ids.isEmpty {
                self.indexedIds.reserveCapacity(self.indexedIds.count + ids.count)
                self.uidToItemId.reserveCapacity(self.uidToItemId.count + ids.count)
                for iid in ids where !iid.isEmpty {
                    self.indexedIds.insert(iid)
                    self.uidToItemId[TroveLibraryHandle.itemUid(forId: iid)] = iid
                }
            }
            return false
        }
        if shouldCloseHandle {
            handle.close()
            return nil
        }
        return lock.withLock { (loadedDir == expectedDir && generation == expectedGen) ? indexedIds.count : nil }
    }

    func save(to dir: URL, expectedGen: UInt64? = nil) {
        flushPendingUpserts(expectedDir: dir, expectedGen: expectedGen)

        let snap: (
            handle: TroveVecIndexHandle?,
            ids: [String],
            dim: Int,
            revision: Int,
            shouldCompact: Bool,
            shouldWriteMeta: Bool
        )? = lock.withLock {
            guard loadedDir == dir else { return nil }
            if let expectedGen, generation != expectedGen { return nil }
            guard Self.isValidDimension(dim, forRevision: storedRevision) else { return nil }
            let compact = upsertsSinceCompact > 0
            let writeMeta = metaDirty
            upsertsSinceCompact = 0
            metaDirty = false
            return (vecIndex, Array(indexedIds), dim, storedRevision, compact, writeMeta)
        }
        guard let snap else { return }

        if snap.shouldCompact, let handle = snap.handle {
            _ = handle.compact()
        }
        if snap.shouldWriteMeta {
            let doc = VecMetaDoc(
                version: Self.vecMetaVersion,
                revision: snap.revision,
                dim: snap.dim,
                itemIds: snap.ids,
                updatedAt: Date().timeIntervalSince1970
            )
            let metaURL = dir.appendingPathComponent(Self.vecMetaFilename)
            do {
                try Self.writeVecMeta(doc, to: metaURL)
            } catch {
                fputs("[FeaturePrintBinaryStore] failed saving vec metadata to \(metaURL.path): \(error.localizedDescription)\n", stderr)
            }
        }
    }

    /// Blazing-fast Rust mmap `VecIndex` cosine/L2 similarity search (zero Swift float32 heap matrix).
    /// Returns ascending Euclidean distance (`sqrt(max(0, 2 - 2*cos))`, comparable to Vision's distance).
    func searchNearest(
        queryVector: [Float],
        excludeItemId: String? = nil,
        allowedIds: Set<String>? = nil,
        limit: Int = 48
    ) -> [(id: String, distance: Float, cosine: Float)] {
        guard limit > 0, !queryVector.isEmpty else { return [] }
        if let allowedIds, allowedIds.isEmpty { return [] }

        flushPendingUpserts()

        let (handle, activeDim, uidMap): (TroveVecIndexHandle?, Int, [UInt64: String]) = lock.withLock {
            guard dim == queryVector.count, !indexedIds.isEmpty else {
                return (nil, 0, [:])
            }
            return (vecIndex, dim, uidToItemId)
        }
        guard activeDim == queryVector.count, let handle else { return [] }

        let q = AICoreMLSupport.l2Normalize(queryVector)
        var allowedUids: [UInt64]? = nil
        if let allowedIds {
            var uids: [UInt64] = []
            uids.reserveCapacity(allowedIds.count)
            for iid in allowedIds where !iid.isEmpty && iid != excludeItemId {
                guard !VaultCacheGate.shared.isVaultAsset(itemId: iid) else { continue }
                uids.append(TroveLibraryHandle.itemUid(forId: iid))
            }
            guard !uids.isEmpty else { return [] }
            allowedUids = uids
        }

        let fetchK = min(5000, max(limit + 32, limit * 2))
        let hits = handle.searchScopedRRF(
            queryVec: q,
            topK: fetchK,
            coarseK: max(fetchK * 4, 1024),
            allowedUids: allowedUids
        )
        guard !hits.isEmpty else { return [] }

        var scored: [(id: String, distance: Float, cosine: Float)] = []
        scored.reserveCapacity(min(limit, hits.count))
        for hit in hits {
            guard let iid = uidMap[hit.itemUid], !iid.isEmpty else { continue }
            if iid == excludeItemId { continue }
            if let allowedIds, !allowedIds.contains(iid) { continue }
            if VaultCacheGate.shared.isVaultAsset(itemId: iid) { continue }
            let rawCos = hit.cosine ?? hit.score
            let cosVal = max(-1.0, min(1.0, rawCos))
            let l2Dist = sqrt(max(0.0, 2.0 - 2.0 * cosVal))
            scored.append((iid, l2Dist, cosVal))
        }
        scored.sort { $0.distance < $1.distance }
        if scored.count > limit {
            return Array(scored.prefix(limit))
        }
        return scored
    }

    /// Zero-matrix near-duplicate clustering directly inside Rust mmap `VecIndex` (`mode: "near_duplicates"`).
    func findNearDuplicates(
        minCosine: Float = 0.90,
        allowedIds: Set<String>? = nil,
        maxGroups: Int = 200
    ) -> [SemanticNearDuplicateCluster] {
        guard maxGroups > 0 else { return [] }
        if let allowedIds, allowedIds.count < 2 { return [] }

        flushPendingUpserts()

        let (handle, uidMap, totalCount): (TroveVecIndexHandle?, [UInt64: String], Int) = lock.withLock {
            (vecIndex, uidToItemId, indexedIds.count)
        }
        guard totalCount >= 2, let handle else { return [] }

        var allowedUids: [UInt64]? = nil
        if let allowedIds {
            var uids: [UInt64] = []
            uids.reserveCapacity(allowedIds.count)
            for iid in allowedIds where !iid.isEmpty && !VaultCacheGate.shared.isVaultAsset(itemId: iid) {
                uids.append(TroveLibraryHandle.itemUid(forId: iid))
            }
            guard uids.count >= 2 else { return [] }
            allowedUids = uids
        }

        let groups = handle.findNearDuplicates(
            threshold: max(0.0, min(1.0, minCosine)),
            maxGroups: maxGroups,
            allowedUids: allowedUids
        )
        guard !groups.isEmpty else { return [] }

        var clusters: [SemanticNearDuplicateCluster] = []
        clusters.reserveCapacity(groups.count)
        for g in groups {
            var ids: [String] = []
            ids.reserveCapacity(g.uids.count)
            for u in g.uids {
                guard let iid = uidMap[u],
                      !iid.isEmpty,
                      !VaultCacheGate.shared.isVaultAsset(itemId: iid)
                else { continue }
                if let allowedIds, !allowedIds.contains(iid) { continue }
                ids.append(iid)
            }
            guard ids.count >= 2 else { continue }
            clusters.append(SemanticNearDuplicateCluster(
                itemIds: ids,
                minPairwiseCosine: g.minScore,
                avgCosine: g.avgScore
            ))
        }
        clusters.sort { $0.avgCosine > $1.avgCosine }
        return clusters
    }

    // MARK: - Internal VecIndex Flush & Handle Management

    private func flushPendingUpserts(expectedDir: URL? = nil, expectedGen: UInt64? = nil) {
        let batch: (handle: TroveVecIndexHandle?, dir: URL?, dim: Int, uids: [UInt64], flat: [Float])? = lock.withLock {
            if let expectedDir, loadedDir != expectedDir { return nil }
            if let expectedGen, generation != expectedGen { return nil }
            guard !pendingUpserts.isEmpty, dim > 0 else { return nil }

            var uids: [UInt64] = []
            var flat: [Float] = []
            uids.reserveCapacity(pendingUpserts.count)
            flat.reserveCapacity(pendingUpserts.count * dim)
            for (pid, pvec) in pendingUpserts {
                guard pvec.count == dim, !VaultCacheGate.shared.shouldBlockDiskWrite(itemId: pid) else { continue }
                uids.append(TroveLibraryHandle.itemUid(forId: pid))
                flat.append(contentsOf: pvec)
            }
            pendingUpserts.removeAll(keepingCapacity: true)
            return (vecIndex, loadedDir, dim, uids, flat)
        }
        guard let batch, !batch.uids.isEmpty else { return }
        if let activeHandle = batch.handle ?? ensureVecHandle(forDir: batch.dir, dim: batch.dim) {
            _ = activeHandle.upsertBatch(itemUids: batch.uids, vectorsFlat: batch.flat)
            lock.withLock {
                upsertsSinceCompact += batch.uids.count
            }
        }
    }

    private func ensureVecHandle(forDir dir: URL?, dim expectedDim: Int) -> TroveVecIndexHandle? {
        guard let dir, expectedDim > 0 else { return nil }
        if let existing = lock.withLock({ loadedDir == dir ? vecIndex : nil }) {
            return existing
        }
        let vecDir = dir.appendingPathComponent(Self.vecDirectoryName, isDirectory: true)
        guard let opened = Self.openOrResetVecIndex(at: vecDir, dim: expectedDim) else {
            return nil
        }
        let adopted: TroveVecIndexHandle? = lock.withLock {
            guard loadedDir == dir else { return nil }
            if let already = vecIndex {
                return already
            }
            vecIndex = opened
            return opened
        }
        if adopted !== opened {
            opened.close()
        }
        return adopted
    }

    private static func openOrResetVecIndex(at vecDir: URL, dim: Int) -> TroveVecIndexHandle? {
        guard dim > 0 else { return nil }
        try? FileManager.default.createDirectory(at: vecDir, withIntermediateDirectories: true)
        if let h = TroveVecIndexHandle(indexDir: vecDir.path, dim: UInt32(dim)) {
            return h
        }
        // Recover cleanly from dimension mismatch (Rev 1 <-> Rev 2) or truncated index files.
        wipeVecIndexFiles(in: vecDir)
        try? FileManager.default.createDirectory(at: vecDir, withIntermediateDirectories: true)
        return TroveVecIndexHandle(indexDir: vecDir.path, dim: UInt32(dim))
    }

    private static func wipeVecIndexFiles(in vecDir: URL) {
        let fm = FileManager.default
        for name in vecIndexFileNames {
            try? fm.removeItem(at: vecDir.appendingPathComponent(name))
        }
    }

    // MARK: - Metadata Sidecar & Streaming Legacy Migration

    private static func readVecMeta(at url: URL) -> VecMetaDoc? {
        guard let data = try? Data(contentsOf: url),
              let doc = try? JSONDecoder().decode(VecMetaDoc.self, from: data),
              doc.version == vecMetaVersion
        else { return nil }
        return doc
    }

    private static func writeVecMeta(_ doc: VecMetaDoc, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(doc)
        try data.write(to: url, options: .atomic)
    }

    /// Streams legacy `prints_v8_rev*.bin` directly from mmap into Rust `VecIndex` in bounded 2048-vector
    /// chunks (~6 MiB peak RAM instead of materializing a 1.54 GiB Swift `[Float]` array).
    private static func streamMigrateLegacyBinary(
        from url: URL,
        expectedRevision: Int,
        expectedDim: Int,
        into handle: TroveVecIndexHandle
    ) -> [String]? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count >= 20
        else { return nil }

        return data.withUnsafeBytes { raw -> [String]? in
            guard let base = raw.baseAddress else { return nil }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            for i in 0..<4 where bytes[i] != magic[i] { return nil }

            func readU32(_ offset: Int) -> UInt32 {
                var v: UInt32 = 0
                withUnsafeMutableBytes(of: &v) { dst in
                    dst.copyBytes(from: UnsafeRawBufferPointer(start: base.advanced(by: offset), count: 4))
                }
                return UInt32(littleEndian: v)
            }
            func readU16(_ offset: Int) -> UInt16 {
                var v: UInt16 = 0
                withUnsafeMutableBytes(of: &v) { dst in
                    dst.copyBytes(from: UnsafeRawBufferPointer(start: base.advanced(by: offset), count: 2))
                }
                return UInt16(littleEndian: v)
            }

            let ver = readU32(4)
            let rev = readU32(8)
            let d = Int(readU32(12))
            let count = Int(readU32(16))
            guard ver == formatVersion,
                  rev == UInt32(expectedRevision),
                  d == expectedDim,
                  isValidDimension(d, forRevision: expectedRevision),
                  count >= 0
            else {
                return nil
            }
            if count == 0 {
                return []
            }

            // Overflow-safe upper bound check BEFORE allocating ID array.
            let (vecBytesPerRow, ov1) = d.multipliedReportingOverflow(by: MemoryLayout<Float>.size)
            let (minBytesPerEntry, ov2) = vecBytesPerRow.addingReportingOverflow(2)
            let (minPayloadBytes, ov3) = count.multipliedReportingOverflow(by: minBytesPerEntry)
            let (minTotalBytes, ov4) = minPayloadBytes.addingReportingOverflow(20)
            guard !ov1, !ov2, !ov3, !ov4, minTotalBytes <= data.count else {
                return nil
            }

            var cursor = 20
            var rawIds: [String] = []
            rawIds.reserveCapacity(count)
            for _ in 0..<count {
                guard cursor + 2 <= data.count else { return nil }
                let idLen = Int(readU16(cursor))
                cursor += 2
                guard cursor + idLen <= data.count else { return nil }
                let strData = Data(bytes: base.advanced(by: cursor), count: idLen)
                guard let idStr = String(data: strData, encoding: .utf8) else { return nil }
                rawIds.append(idStr)
                cursor += idLen
            }

            let (floatCount, ovF) = count.multipliedReportingOverflow(by: d)
            let (matrixBytes, ovM) = floatCount.multipliedReportingOverflow(by: MemoryLayout<Float>.size)
            let (endCursor, ovE) = cursor.addingReportingOverflow(matrixBytes)
            guard !ovF, !ovM, !ovE, endCursor <= data.count else { return nil }

            let matrixBase = base.advanced(by: cursor)
            let chunkRows = 2048
            var keptIds: [String] = []
            keptIds.reserveCapacity(count)
            var chunkUids: [UInt64] = []
            var chunkVecs: [Float] = []
            var rowScratch = [Float](repeating: 0, count: d)
            chunkUids.reserveCapacity(chunkRows)
            chunkVecs.reserveCapacity(chunkRows * d)

            var offset = 0
            while offset < count {
                let end = min(count, offset + chunkRows)
                chunkUids.removeAll(keepingCapacity: true)
                chunkVecs.removeAll(keepingCapacity: true)

                for row in offset..<end {
                    let iid = rawIds[row]
                    guard !iid.isEmpty, !VaultCacheGate.shared.isVaultAsset(itemId: iid) else { continue }
                    let rowPtr = matrixBase.advanced(by: row * vecBytesPerRow)
                    rowScratch.withUnsafeMutableBytes { dst in
                        dst.copyBytes(from: UnsafeRawBufferPointer(start: rowPtr, count: vecBytesPerRow))
                    }
                    keptIds.append(iid)
                    chunkUids.append(TroveLibraryHandle.itemUid(forId: iid))
                    chunkVecs.append(contentsOf: rowScratch)
                }

                if !chunkUids.isEmpty {
                    _ = handle.upsertBatch(itemUids: chunkUids, vectorsFlat: chunkVecs)
                }
                offset = end
            }

            return keptIds
        }
    }

    private static func streamMigrateLegacyArchive(
        from url: URL,
        expectedRevision: Int,
        expectedDim: Int,
        into handle: TroveVecIndexHandle
    ) -> [String]? {
        guard let data = try? Data(contentsOf: url),
              let rawDict = try? JSONDecoder().decode([String: Data].self, from: data)
        else { return nil }

        let chunkRows = 512
        var keptIds: [String] = []
        keptIds.reserveCapacity(rawDict.count)
        var chunkUids: [UInt64] = []
        var chunkVecs: [Float] = []
        chunkUids.reserveCapacity(chunkRows)
        chunkVecs.reserveCapacity(chunkRows * expectedDim)

        for (iid, blob) in rawDict {
            guard !iid.isEmpty,
                  !VaultCacheGate.shared.isVaultAsset(itemId: iid),
                  let obs = try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: blob),
                  obs.requestRevision == expectedRevision,
                  let vec = extractNormalizedFloatVector(from: obs),
                  vec.count == expectedDim
            else { continue }

            keptIds.append(iid)
            chunkUids.append(TroveLibraryHandle.itemUid(forId: iid))
            chunkVecs.append(contentsOf: vec)

            if chunkUids.count >= chunkRows {
                _ = handle.upsertBatch(itemUids: chunkUids, vectorsFlat: chunkVecs)
                chunkUids.removeAll(keepingCapacity: true)
                chunkVecs.removeAll(keepingCapacity: true)
            }
        }

        if !chunkUids.isEmpty {
            _ = handle.upsertBatch(itemUids: chunkUids, vectorsFlat: chunkVecs)
        }
        return keptIds
    }
}
