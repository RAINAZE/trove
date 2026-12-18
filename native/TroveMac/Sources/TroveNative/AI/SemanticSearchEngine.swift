import Accelerate
import AVFoundation
import Combine
import CoreGraphics
import CoreMedia
import Foundation

enum SemanticSensitivity: String, CaseIterable, Identifiable, Codable {
    case strict
    case balanced
    case broad

    var id: String { rawValue }

    var label: String {
        switch self {
        case .strict: return TroveL10n.t("ai.sensitivity.strict", fallback: "精准")
        case .balanced: return TroveL10n.t("ai.sensitivity.balanced", fallback: "平衡")
        case .broad: return TroveL10n.t("ai.sensitivity.broad", fallback: "广泛")
        }
    }

    var textMinCosine: Float {
        switch self {
        case .strict: return 0.125
        case .balanced: return 0.095
        case .broad: return 0.065
        }
    }

    var textMarginFromTop: Float {
        switch self {
        case .strict: return 0.045
        case .balanced: return 0.065
        case .broad: return 0.110
        }
    }

    /// Unified high safety cap shared across `.strict`, `.balanced`, and `.broad`.
    /// Sensitivity governs similarity precision (`textMinCosine`, `textMarginFromTop`, `minImgCos`),
    /// not an artificial 120/240/450 count truncation.
    static let safetyCap: Int = 10_000

    var maxResults: Int {
        Self.safetyCap
    }
}

/// Result of library-wide or scoped semantic negative exclusion (`findExcludedIds`).
struct SemanticExclusionOutput: Sendable {
    let excludedIds: Set<String>
    let isTruncated: Bool
    let termCount: Int
}

struct TagSuggestion: Identifiable, Hashable, Sendable {
    var id: String { tag }
    let tag: String
    let confidence: Float
}

struct SemanticIndexEntry: Codable, Sendable {
    let size: Int64
    let mtime: Int64
    var row: Int
    // Absent for standard embeddings, including indexes built before quick fill.
    var quick: Bool? = nil
}

enum SemanticIndexMode: String, Codable, Sendable {
    case update, quickFill, refine
}

struct SemanticIndexMeta: Codable, Sendable {
    var version: Int = 2
    var libraryPath: String
    var modelId: String
    var dim: Int
    var logitScale: Double
    var logitBias: Double
    var items: [String: SemanticIndexEntry]
    var updatedAt: TimeInterval
}

struct VideoKeyframeRecord: Codable, Hashable, Sendable {
    let itemId: String
    let timestampSeconds: Double
    var row: Int
    var frameIdx: Int? = nil
    var isShotCut: Bool? = nil
    // Replacements get fresh vector IDs until the new manifest is published.
    // Existing manifests continue to resolve the original deterministic key.
    var storageUid: UInt64? = nil

    var resolvedFrameIdx: Int { frameIdx ?? row }

    var vecUid: UInt64 {
        storageUid ?? TroveVecIndexHandle.keyframeUid(assetId: itemId, frameIdx: resolvedFrameIdx)
    }
}

struct VideoKeyframeIndexMeta: Codable, Sendable {
    var version: Int = 2
    var modelId: String
    var dim: Int
    var frames: [VideoKeyframeRecord]
    var indexedVideoStamps: [String: String] // itemId -> "mtime:size"
    var updatedAt: TimeInterval
}

struct VideoKeyframeHit: Identifiable, Hashable, Sendable {
    var id: String { "\(itemId)@\(Int((timestampSeconds * 10).rounded()))" }
    let itemId: String
    let timestampSeconds: Double
    let cosine: Float
    let probability: Float
}

/// Interactive reference term for positive/negative visual recipe retrieval (`w₁·A + w₂·B - w₃·C`).
struct SemanticNearDuplicateCluster: Identifiable, Hashable, Sendable {
    var id: String { itemIds.joined(separator: "|") }
    let itemIds: [String]
    let minPairwiseCosine: Float
    let avgCosine: Float
}

@MainActor
final class SemanticSearchEngine: ObservableObject {
    @Published var indexedCount: Int = 0
    var quickCount = 0
    @Published var totalCandidates: Int = 0
    @Published var buildProcessed = 0
    @Published var indexFailures: [String: String] = [:]
    @Published var recovery: AIIndexReceipt?
    @Published private(set) var isLoadingIndex = false

    func scopeEntries() -> [String: SemanticIndexEntry] {
        storeLock.withLock { itemEntries }
    }
    @Published var isBuilding: Bool = false
    @Published var buildProgress: Double = 0.0
    @Published var itemsPerSec: Double = 0.0
    @Published var etaSeconds: Double = 0.0
    @Published var modelId: String = AIModelManager.selectedSemanticId
    @Published var dim: Int = 768
    @Published var lastBuiltAt: TimeInterval? = nil
    @Published var indexedVideoKeyframeCount: Int = 0
    @Published var videoRecovery: AIIndexReceipt?
    @Published var isIndexingVideoKeyframes: Bool = false
    @Published var isRustVecIndexActive: Bool = false
    @Published var isRustKeyframeVecIndexActive: Bool = false
    @Published var lastMatchedTimestampById: [String: Double] = [:]

    let runtime = SemanticCoreMLRuntime()
    let storeLock = NSLock()
    private let silentPersistQueue = DispatchQueue(label: "com.trove.semantic.persist", qos: .utility)
    var cacheDir: URL?
    var cacheGeneration: UInt64 = 0
    var libraryPath: String = ""
    var itemEntries: [String: SemanticIndexEntry] = [:]
    var rowIds: [String] = []
    var embMatrix: [Float] = []
    var vecIndex: TroveVecIndexHandle?
    var uidToItemId: [UInt64: String] = [:]
    var embDim: Int = 768
    var logitScale: Double = 112.90117645263672
    var logitBias: Double = -16.77180290222168
    var buildTask: Task<Void, Never>?
    private var silentSaveWork: DispatchWorkItem?
    private var silentDirtyDir: URL?
    private var silentVideoDirtyDir: URL?

    // Video keyframe semantic vectors migrated to partitioned Rust mmap VecIndex
    // (`STATE_DIR/semantic/<libKey>/keyframes/`, UID = `keyframeUid(assetId:frameIdx:)`)
    // so Swift never holds a resident float32 `videoFrameMatrix` in heap RAM.
    var videoFrames: [VideoKeyframeRecord] = []
    var videoFramesByItemId: [String: [VideoKeyframeRecord]] = [:]
    var keyframeUidToRecord: [UInt64: VideoKeyframeRecord] = [:]
    var keyframeVecIndex: TroveVecIndexHandle?
    var videoFrameMatrix: [Float] = [] // empty whenever `keyframeVecIndex != nil`
    var videoIndexedStamps: [String: String] = [:]
    var videoTask: Task<Void, Never>?
    var silentVideoActive = false

    nonisolated static func keyframesDirectory(for semanticDir: URL) -> URL {
        AIIndexStore(semanticDir).root.appendingPathComponent("keyframes", isDirectory: true)
    }

    nonisolated static var supportedVideoExts: Set<String> {
        AssetTaxonomy.videoExts
    }

    private static let seedConcepts: [String] = [
        "人像 Portrait", "风景 Landscape", "建筑 Architecture", "街拍 Street",
        "室内设计 Interior", "产品摄影 Product", "美食 Food", "动物 Animal",
        "植物花卉 Plants", "夜景 Night", "日落 Sunset", "海洋 Beach",
        "山脉 Mountains", "极简 Minimalist", "黑白 Monochrome", "复古 Vintage",
        "赛博朋克 Cyberpunk", "二次元 Anime", "插画 Illustration", "3D渲染 3D Render",
        "UI界面 UI Design", "图标 Icon", "海报排版 Typography", "LOGO品牌 Branding",
        "纹理材质 Texture", "科技 Futuristic", "水彩 Watercolor", "电影感 Cinematic",
    ]

    nonisolated static func cacheDirectory(for libraryURL: URL, packId: String = AIModelManager.selectedSemanticId) -> URL {
        let key = TrovePaths.libraryKey(for: libraryURL)
        let root = TrovePaths.semanticDir().appendingPathComponent(key, isDirectory: true)
        let base = AIModelManager.spec(for: packId)?.isWeMM == true ? root.appendingPathComponent(packId, isDirectory: true) : root
        return AIIndexStore(base).current
    }

    func invalidateRuntime() {
        runtime.reset()
    }

    func isModelMismatch(activePackId: String) -> Bool {
        indexedCount > 0 && !modelId.isEmpty && modelId != activePackId
    }

    func loadForLibrary(_ libraryURL: URL?, packId: String = AIModelManager.selectedSemanticId) {
        flushSilentPersistenceIfNeeded()
        indexFailures = [:]
        recovery = nil
        isLoadingIndex = libraryURL != nil
        silentSaveWork?.cancel()
        silentSaveWork = nil
        silentDirtyDir = nil
        silentVideoDirtyDir = nil
        buildTask?.cancel()
        buildTask = nil
        isBuilding = false
        videoRecovery = nil
        silentVideoActive = false
        videoTask?.cancel()
        videoTask = nil
        isIndexingVideoKeyframes = false
        TroveBackgroundScheduler.shared.finishTask(id: "ai.semantic.index")
        TroveBackgroundScheduler.shared.finishTask(id: "ai.semantic.video")

        // Clear the previous library before asynchronously opening the next one.
        storeLock.withLock {
            cacheGeneration &+= 1
            cacheDir = nil
            libraryPath = ""
            itemEntries = [:]
            quickCount = 0
            rowIds = []
            embMatrix = []
            vecIndex = nil
            uidToItemId = [:]
            videoFrames = []
            videoFramesByItemId = [:]
            keyframeUidToRecord = [:]
            keyframeVecIndex = nil
            videoFrameMatrix = []
            videoIndexedStamps = [:]
        }
        indexedCount = 0
        totalCandidates = 0
        lastBuiltAt = nil
        indexedVideoKeyframeCount = 0
        isRustVecIndexActive = false
        isRustKeyframeVecIndexActive = false
        lastMatchedTimestampById.removeAll()
        guard let libraryURL else { return }

        let dir = TrovePaths.ensureDirectory(Self.cacheDirectory(for: libraryURL, packId: packId))
        modelId = packId
        // The selected directory also governs read-only MCP vector queries.
        do {
            try packId.write(to: TrovePaths.semanticDir().appendingPathComponent("active-model"),
                             atomically: true, encoding: .utf8)
        } catch {
            NSLog("Trove: failed to publish semantic model selection: %@", error.localizedDescription)
        }
        let spec = AIModelManager.spec(for: packId)
        dim = spec?.dim ?? 768
        let loadGen: UInt64 = storeLock.withLock {
            cacheDir = dir
            embDim = dim
            logitScale = spec?.isWeMM == true ? 0 : 112.90117645263672
            logitBias = spec?.isWeMM == true ? 0 : -16.77180290222168
            libraryPath = libraryURL.path
            return cacheGeneration
        }

        Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .utility) {
                (Self.loadOrMigrateStore(dir: dir), Self.loadOrMigrateVideoKeyframes(dir: AIIndexStore(dir).root, model: packId, dimension: spec?.dim ?? 768),
                 AIIndexStore(dir).load(), AIIndexStore(dir).video.load())
            }.value
            guard let self else { return }

            let matchedDir: Bool = self.storeLock.withLock {
                guard self.cacheDir == dir && self.cacheGeneration == loadGen else { return false }
                if let main = loaded.0 {
                    self.itemEntries = main.meta.items
                    self.quickCount = main.meta.items.values.count { $0.quick == true }
                    self.rowIds = main.rowIds
                    self.embMatrix = main.matrix
                    self.vecIndex = main.vecIndex
                    self.uidToItemId = main.uidToItemId
                    self.embDim = main.meta.dim
                    self.logitScale = main.meta.logitScale
                    self.logitBias = main.meta.logitBias
                }
                if let vid = loaded.1 {
                    self.videoFrames = vid.meta.frames
                    self.videoFramesByItemId = vid.byItem
                    self.keyframeUidToRecord = vid.uidMap
                    self.keyframeVecIndex = vid.vecIndex
                    self.videoFrameMatrix = vid.matrix
                    self.videoIndexedStamps = vid.meta.indexedVideoStamps
                }
                return true
            }
            guard matchedDir else { return }
            self.videoRecovery = loaded.3
            self.recovery = loaded.2
            self.indexFailures = loaded.2?.failures ?? [:]
            self.isLoadingIndex = false

            if let main = loaded.0 {
                self.modelId = main.meta.modelId
                self.dim = main.meta.dim
                self.lastBuiltAt = main.meta.updatedAt
                self.indexedCount = main.rowIds.count
                self.isRustVecIndexActive = main.vecIndex != nil
            }
            self.indexedVideoKeyframeCount = loaded.1?.meta.frames.count ?? 0
            self.isRustKeyframeVecIndexActive = loaded.1?.vecIndex != nil
        }
    }

    func embedding(for itemId: String) -> [Float]? {
        let (entry, d, inMem, activeVec, dir) = storeLock.withLock {
            (itemEntries[itemId], embDim, embMatrix, vecIndex, cacheDir)
        }
        guard d > 0 else { return nil }
        if let entry {
            let start = entry.row * d
            let end = start + d
            if start >= 0 && end <= inMem.count {
                return Array(inMem[start..<end])
            }
        }
        // Zero-RAM lookup directly from quantized Rust mmap/WAL VecIndex when active.
        if let activeVec, !itemId.isEmpty {
            let uid = TroveLibraryHandle.itemUid(forId: itemId)
            if let vec = activeVec.getVector(itemUid: uid), vec.count == d {
                return vec
            }
        }
        // Fallback single-row lazy read from legacy embs.bin if present on disk (zero full-matrix RAM pin).
        guard let entry, let dir else { return nil }
        let binURL = dir.appendingPathComponent("embs.bin")
        guard let fh = try? FileHandle(forReadingFrom: binURL) else { return nil }
        defer { try? fh.close() }
        let byteOffset = UInt64(entry.row) * UInt64(d) * 4
        let byteCount = d * 4
        guard (try? fh.seek(toOffset: byteOffset)) != nil,
              let data = try? fh.read(upToCount: byteCount),
              data.count == byteCount
        else { return nil }
        var out = [Float](repeating: 0, count: d)
        out.withUnsafeMutableBytes { dst in
            _ = data.copyBytes(to: dst)
        }
        return out
    }

    /// Thread-safe read-only handle used off-MainActor (e.g. `SmartCullingEngine` burst clustering)
    /// to fetch SigLIP 2 vectors transparently from in-memory RAM, Rust mmap/WAL `VecIndex`, or
    /// legacy `embs.bin` while keeping memory strictly `O(|itemIds| * dim)`.
    struct VectorReadSnapshot: Sendable {
        let dim: Int
        fileprivate let itemEntries: [String: SemanticIndexEntry]
        fileprivate let embMatrix: [Float]
        fileprivate let vecIndex: TroveVecIndexHandle?
        fileprivate let cacheDir: URL?

        var isEmpty: Bool {
            dim <= 0 || (itemEntries.isEmpty && vecIndex == nil)
        }

        func vectorMatrix(for itemIds: [String]) -> (ids: [String], matrix: [Float], dim: Int) {
            guard dim > 0, !itemIds.isEmpty else { return ([], [], dim) }
            var outIds: [String] = []
            var outMat: [Float] = []
            outIds.reserveCapacity(itemIds.count)
            outMat.reserveCapacity(itemIds.count * dim)

            var seen = Set<String>()
            seen.reserveCapacity(itemIds.count)
            var uniqueIds: [String] = []
            uniqueIds.reserveCapacity(itemIds.count)
            for iid in itemIds where !iid.isEmpty && seen.insert(iid).inserted {
                uniqueIds.append(iid)
            }

            // Batch dequantize from Rust mmap VecIndex in 1 C-ABI roundtrip per 2048 UIDs.
            var vecBatchByUid: [UInt64: [Float]] = [:]
            if let activeVec = vecIndex {
                var needBatchUids: [UInt64] = []
                needBatchUids.reserveCapacity(uniqueIds.count)
                for iid in uniqueIds {
                    if let entry = itemEntries[iid] {
                        let start = entry.row * dim
                        let end = start + dim
                        if start >= 0 && end <= embMatrix.count {
                            continue
                        }
                    }
                    needBatchUids.append(TroveLibraryHandle.itemUid(forId: iid))
                }
                if !needBatchUids.isEmpty {
                    vecBatchByUid = activeVec.getVectorsBatch(uids: needBatchUids)
                }
            }

            var legacyFile: FileHandle? = nil
            var legacyFileTried = false
            defer { try? legacyFile?.close() }

            for iid in uniqueIds {
                if let entry = itemEntries[iid] {
                    let start = entry.row * dim
                    let end = start + dim
                    if start >= 0 && end <= embMatrix.count {
                        outIds.append(iid)
                        outMat.append(contentsOf: embMatrix[start..<end])
                        continue
                    }
                }
                if !vecBatchByUid.isEmpty {
                    let uid = TroveLibraryHandle.itemUid(forId: iid)
                    if let vec = vecBatchByUid[uid], vec.count == dim {
                        outIds.append(iid)
                        outMat.append(contentsOf: vec)
                        continue
                    }
                }
                if let entry = itemEntries[iid], let dir = cacheDir {
                    if !legacyFileTried {
                        legacyFileTried = true
                        legacyFile = try? FileHandle(forReadingFrom: dir.appendingPathComponent("embs.bin"))
                    }
                    if let fh = legacyFile {
                        let byteOffset = UInt64(entry.row) * UInt64(dim) * 4
                        let byteCount = dim * 4
                        if (try? fh.seek(toOffset: byteOffset)) != nil,
                           let data = try? fh.read(upToCount: byteCount),
                           data.count == byteCount
                        {
                            var rowVec = [Float](repeating: 0, count: dim)
                            rowVec.withUnsafeMutableBytes { dst in
                                _ = data.copyBytes(to: dst)
                            }
                            outIds.append(iid)
                            outMat.append(contentsOf: rowVec)
                        }
                    }
                }
            }
            return (outIds, outMat, dim)
        }
    }

    func vectorReadSnapshot() -> VectorReadSnapshot {
        storeLock.withLock {
            VectorReadSnapshot(
                dim: embDim,
                itemEntries: itemEntries,
                embMatrix: embMatrix,
                vecIndex: vecIndex,
                cacheDir: cacheDir
            )
        }
    }

    func matrixSnapshot() -> (ids: [String], matrix: [Float], dim: Int) {
        let (ids, mat, d, dir) = storeLock.withLock { (rowIds, embMatrix, embDim, cacheDir) }
        if !mat.isEmpty || ids.isEmpty || d <= 0 {
            return (ids, mat, d)
        }
        if let dir, ids.count <= 25_000,
           let disk = AICoreMLSupport.readEmbeddingMatrix(
               from: dir.appendingPathComponent("embs.bin"),
               expectedFloats: ids.count * d
           )
        {
            return (ids, disk, d)
        }
        return (ids, mat, d)
    }

    private func makeKeyframeSnapshotLocked() -> KeyframeSearchSnapshot {
        KeyframeSearchSnapshot(
            vecIndex: keyframeVecIndex,
            uidToRecord: keyframeUidToRecord,
            byItemId: videoFramesByItemId,
            frames: videoFrames,
            legacyMatrix: videoFrameMatrix
        )
    }

    // MARK: - Scope-Aware Semantic Search, RoI Crop Search, Recipe Search & Video Keyframe Search

    func search(
        query: String,
        negativeQuery: String = "",
        referenceItemIdx: UInt32? = nil,
        allowedIds: Set<String>? = nil,
        lexicalRankedIds: [String]? = nil,
        lib: TroveLibraryHandle?,
        sensitivity: SemanticSensitivity = .balanced,
        packId: String = AIModelManager.selectedSemanticId,
        restrictedFolderIds: Set<String> = []
    ) async throws -> [SemanticHit] {
        let posText = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let negText = negativeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !posText.isEmpty || referenceItemIdx != nil else { return [] }

        let (snapshotMatrix, snapshotIds, activeVec, uidMap, d, scale, bias, kfSnap) = storeLock.withLock {
            (embMatrix, rowIds, vecIndex, uidToItemId, embDim, logitScale, logitBias, makeKeyframeSnapshotLocked())
        }
        guard (!snapshotIds.isEmpty || activeVec != nil || !kfSnap.isEmpty), d > 0 else {
            return []
        }

        var refOrigPath: String? = nil
        var refThumbPath: String? = nil
        var refExt: String = ""
        var refId: String? = nil
        if let rIdx = referenceItemIdx, let lib {
            let brief = lib.itemBrief(itemIdx: rIdx)
            let folderBlocked = !restrictedFolderIds.isEmpty && (brief?.folders.contains(where: { restrictedFolderIds.contains($0) }) ?? false)
            if lib.itemPrivacyFlags(itemIdx: rIdx).aiIndexingAllowed && !folderBlocked {
                refId = lib.itemId(itemIdx: rIdx)
                refOrigPath = lib.originalPath(itemIdx: rIdx)
                refThumbPath = lib.thumbPath(itemIdx: rIdx)
                refExt = brief?.ext ?? ""
            }
        }

        let rt = self.runtime
        let existingRefVec = refId.flatMap { self.embedding(for: $0) }
        let lexSnap = lexicalRankedIds

        return try await Task.detached(priority: .userInitiated) {
            var qVec: [Float]? = nil
            var isImageQuery = false

            if refId != nil {
                var imgVec = existingRefVec
                if imgVec == nil, (refOrigPath != nil || refThumbPath != nil) {
                    let multimodal = referenceItemIdx.map { rIdx in
                        Self.resolveMultimodalContext(
                            lib: lib,
                            itemIdx: rIdx,
                            ext: refExt,
                            checkCardMetaSlabIfNil: true
                        )
                    } ?? (traits: [], members: [])
                    imgVec = try Self.encodeAssetSync(
                        runtime: rt,
                        originalPath: refOrigPath,
                        thumbPath: refThumbPath,
                        ext: refExt,
                        packId: packId,
                        traits: multimodal.traits,
                        members: multimodal.members
                    ).vector
                }
                if let iv = imgVec {
                    isImageQuery = true
                    qVec = iv
                }
            }

            let baseVec: [Float]
            let posTextWeight: Float
            if let existing = qVec {
                baseVec = existing
                posTextWeight = 0.35
            } else if !posText.isEmpty {
                baseVec = try rt.encodeQueryText(posText, packId: packId)
                posTextWeight = 0.0
            } else {
                return []
            }
            guard baseVec.count == d else { return [] }

            let (finalQ, negScaleFactor) = try Self.blendQueryVector(
                base: baseVec,
                positiveText: posTextWeight > 0 ? posText : "",
                positiveWeight: posTextWeight,
                negativeText: negText,
                dim: d,
                runtime: rt,
                packId: packId
            )

            if let activeVec, !uidMap.isEmpty {
                return Self.scoreViaRustVecIndex(
                    vecIndex: activeVec,
                    uidToItemId: uidMap,
                    queryVec: finalQ,
                    kfSnap: kfSnap,
                    dim: d,
                    scale: scale,
                    bias: bias,
                    isImageQuery: isImageQuery,
                    negScaleFactor: negScaleFactor,
                    allowedIds: allowedIds,
                    lexicalRankedIds: lexSnap,
                    sensitivity: sensitivity
                )
            }

            return Self.scoreAndFilterMatrix(
                queryVec: finalQ,
                snapshotIds: snapshotIds,
                snapshotMatrix: snapshotMatrix,
                kfSnap: kfSnap,
                dim: d,
                scale: scale,
                bias: bias,
                isImageQuery: isImageQuery,
                negScaleFactor: negScaleFactor,
                allowedIds: allowedIds,
                sensitivity: sensitivity
            )
        }.value
    }

    /// Positive/negative visual recipe search (`w₁·A + w₂·B - w₃·C` + optional normalized text overlay)
    /// powered directly by Rust `TroveVecIndexHandle.recipeSearch` (zero Swift matrix allocation).
    func recipeSearch(
        terms: [(itemId: String, weight: Float)],
        textQuery: String = "",
        textWeight: Float = 0.35,
        excludeTermIds: Bool = true,
        allowedIds: Set<String>? = nil,
        lexicalRankedIds: [String]? = nil,
        sensitivity: SemanticSensitivity = .balanced,
        packId: String = AIModelManager.selectedSemanticId
    ) async throws -> VisualRecipeSearchOutput {
        let cleanTerms = terms.filter { !$0.itemId.isEmpty && $0.weight.isFinite && abs($0.weight) > 1e-4 }
        let cleanText = textQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTerms.isEmpty || !cleanText.isEmpty else {
            return VisualRecipeSearchOutput(hits: [], missingItemIds: [])
        }

        let (snapshotMatrix, snapshotIds, itemEntriesSnap, activeVec, uidMap, d, scale, bias, kfSnap) = storeLock.withLock {
            (embMatrix, rowIds, itemEntries, vecIndex, uidToItemId, embDim, logitScale, logitBias, makeKeyframeSnapshotLocked())
        }
        guard (!snapshotIds.isEmpty || activeVec != nil), d > 0 else {
            return VisualRecipeSearchOutput(hits: [], missingItemIds: cleanTerms.map(\.itemId))
        }

        let rt = self.runtime
        let cap = sensitivity.maxResults

        return try await Task.detached(priority: .userInitiated) {
            var textVec: [Float]? = nil
            if !cleanText.isEmpty && textWeight.isFinite && abs(textWeight) > 1e-4 {
                let encoded = try rt.encodeQueryText(cleanText, packId: packId)
                if encoded.count == d {
                    textVec = encoded
                }
            }

            var inputIdByUid: [UInt64: String] = [:]
            inputIdByUid.reserveCapacity(cleanTerms.count)
            var recipeTerms: [TroveVecRecipeTerm] = []
            recipeTerms.reserveCapacity(cleanTerms.count)
            for t in cleanTerms {
                let uid = TroveLibraryHandle.itemUid(forId: t.itemId)
                inputIdByUid[uid] = t.itemId
                recipeTerms.append(TroveVecRecipeTerm(itemUid: uid, weight: t.weight))
            }

            if let activeVec, !uidMap.isEmpty {
                let allowedUids: [UInt64]? = allowedIds.map { set in
                    set.compactMap { $0.isEmpty ? nil : TroveLibraryHandle.itemUid(forId: $0) }
                }
                var lexIdByUid: [UInt64: String] = [:]
                let lexUids: [UInt64]? = lexicalRankedIds.flatMap { ids in
                    guard !ids.isEmpty else { return nil }
                    var out: [UInt64] = []
                    out.reserveCapacity(ids.count)
                    for iid in ids where !iid.isEmpty {
                        let u = TroveLibraryHandle.itemUid(forId: iid)
                        out.append(u)
                        lexIdByUid[u] = iid
                    }
                    return out.isEmpty ? nil : out
                }

                let res = activeVec.recipeSearch(
                    terms: recipeTerms,
                    textVec: textVec,
                    textWeight: textVec != nil ? textWeight : 0.0,
                    excludeTermUids: excludeTermIds,
                    topK: cap,
                    coarseK: min(max(2048, cap * 2), 100_000),
                    minScore: nil,
                    allowedUids: allowedUids,
                    lexicalUids: lexUids,
                    rrfK: 60.0,
                    vecWeight: 1.15,
                    lexWeight: 0.85
                )

                let missingIds: [String] = res.missingUids.compactMap { inputIdByUid[$0] }
                let hasImageTerms = cleanTerms.count > missingIds.count
                let minImgCos: Float = sensitivity == .strict ? 0.45 : (sensitivity == .balanced ? 0.30 : 0.16)

                var outHits: [SemanticHit] = []
                outHits.reserveCapacity(min(cap, res.hits.count))
                var seen = Set<String>()
                for rh in res.hits {
                    guard let iid = uidMap[rh.itemUid] ?? lexIdByUid[rh.itemUid], !iid.isEmpty else { continue }
                    if let allowedIds, !allowedIds.contains(iid) { continue }
                    guard seen.insert(iid).inserted else { continue }
                    let cos = rh.cosine ?? rh.score
                    if hasImageTerms && cos < minImgCos && outHits.count >= 16 {
                        continue
                    }
                    let prob: Float = hasImageTerms
                        ? max(0, min(1, (cos - 0.15) / 0.85))
                        : SemanticCoreMLRuntime.relevance(cos, scale: scale, bias: bias)
                    outHits.append(SemanticHit(id: iid, cosine: cos, probability: prob))
                    if outHits.count >= cap { break }
                }
                return VisualRecipeSearchOutput(hits: outHits, missingItemIds: missingIds)
            }

            // Legacy float32 fallback when Rust VecIndex is unavailable.
            var acc = [Double](repeating: 0, count: d)
            var missingIds: [String] = []
            var usedAny = false
            for t in cleanTerms {
                guard let entry = itemEntriesSnap[t.itemId],
                      entry.row >= 0,
                      (entry.row + 1) * d <= snapshotMatrix.count
                else {
                    missingIds.append(t.itemId)
                    continue
                }
                let start = entry.row * d
                let w = Double(t.weight)
                for i in 0..<d {
                    acc[i] += w * Double(snapshotMatrix[start + i])
                }
                usedAny = true
            }
            if let tv = textVec {
                let tw = Double(textWeight)
                for i in 0..<d {
                    acc[i] += tw * Double(tv[i])
                }
                usedAny = true
            }
            guard usedAny else {
                return VisualRecipeSearchOutput(hits: [], missingItemIds: missingIds)
            }
            var normSq: Double = 0
            for v in acc { normSq += v * v }
            guard normSq > 1e-12 else {
                return VisualRecipeSearchOutput(hits: [], missingItemIds: missingIds)
            }
            let invNorm = 1.0 / sqrt(normSq)
            let qVec = acc.map { Float($0 * invNorm) }

            let excluded = excludeTermIds ? Set(cleanTerms.map(\.itemId)) : Set<String>()
            let effectiveAllowed: Set<String>? = {
                if excluded.isEmpty { return allowedIds }
                if let allowedIds { return allowedIds.subtracting(excluded) }
                return Set(snapshotIds).subtracting(excluded)
            }()

            let hits = Self.scoreAndFilterMatrix(
                queryVec: qVec,
                snapshotIds: snapshotIds,
                snapshotMatrix: snapshotMatrix,
                kfSnap: kfSnap,
                dim: d,
                scale: scale,
                bias: bias,
                isImageQuery: cleanTerms.count > missingIds.count,
                negScaleFactor: 0.85,
                allowedIds: effectiveAllowed,
                sensitivity: sensitivity
            )
            return VisualRecipeSearchOutput(hits: hits, missingItemIds: missingIds)
        }.value
    }

    /// Region-of-Interest (RoI) cropped semantic search (e.g. searching for a specific texture/object
    /// drawn in the Lightbox). `normalizedRect` is in top-left `[0, 1]` coordinates.
    func searchByRegion(
        itemIdx: UInt32,
        normalizedRect: CGRect,
        query: String = "",
        negativeQuery: String = "",
        allowedIds: Set<String>? = nil,
        lib: TroveLibraryHandle,
        sensitivity: SemanticSensitivity = .balanced,
        packId: String = AIModelManager.selectedSemanticId
    ) async throws -> [SemanticHit] {
        guard lib.itemPrivacyFlags(itemIdx: itemIdx).aiIndexingAllowed,
              let path = lib.originalPath(itemIdx: itemIdx) ?? lib.thumbPath(itemIdx: itemIdx)
        else { return [] }

        let (snapshotMatrix, snapshotIds, activeVec, uidMap, d, scale, bias, kfSnap) = storeLock.withLock {
            (embMatrix, rowIds, vecIndex, uidToItemId, embDim, logitScale, logitBias, makeKeyframeSnapshotLocked())
        }
        guard (!snapshotIds.isEmpty || activeVec != nil), d > 0 else { return [] }

        let posText = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let negText = negativeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let rt = self.runtime

        return try await Task.detached(priority: .userInitiated) {
            let regionVec = try rt.encodeImageRegion(path: path, normalizedRect: normalizedRect, packId: packId)
            guard regionVec.count == d else { return [] }
            let (qVec, negScaleFactor) = try Self.blendQueryVector(
                base: regionVec,
                positiveText: posText,
                positiveWeight: 0.28,
                negativeText: negText,
                dim: d,
                runtime: rt,
                packId: packId
            )

            if let activeVec, !uidMap.isEmpty {
                return Self.scoreViaRustVecIndex(
                    vecIndex: activeVec,
                    uidToItemId: uidMap,
                    queryVec: qVec,
                    kfSnap: kfSnap,
                    dim: d,
                    scale: scale,
                    bias: bias,
                    isImageQuery: true,
                    negScaleFactor: negScaleFactor,
                    allowedIds: allowedIds,
                    lexicalRankedIds: nil,
                    sensitivity: sensitivity
                )
            }

            return Self.scoreAndFilterMatrix(
                queryVec: qVec,
                snapshotIds: snapshotIds,
                snapshotMatrix: snapshotMatrix,
                kfSnap: kfSnap,
                dim: d,
                scale: scale,
                bias: bias,
                isImageQuery: true,
                negScaleFactor: negScaleFactor,
                allowedIds: allowedIds,
                sensitivity: sensitivity
            )
        }.value
    }

    // MARK: - Library-Wide & Scoped Semantic Exclusion

    /// Splits a raw negative semantic query (e.g. `"文字、黑白、水印"` or `"watermark, text"`)
    /// into up to 8 deduplicated individual visual concepts.
    nonisolated static func parseNegativeTerms(_ raw: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",，、;；\n\r")
        var out: [String] = []
        var seen = Set<String>()
        for piece in raw.components(separatedBy: separators) {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let low = trimmed.lowercased()
            if seen.insert(low).inserted {
                out.append(trimmed)
                if out.count >= 8 { break }
            }
        }
        return out
    }

    /// Computes item IDs that visually match ANY concept in `negativeQuery` across the entire
    /// indexed library (or optional `allowedIds` scope) using calibrated SigLIP 2 thresholds +
    /// video keyframes. Unindexed assets are never falsely excluded; if no indexed asset exceeds
    /// the calibrated cosine floor for a term, 0 items are excluded for that term.
    func findExcludedIds(
        negativeQuery: String,
        allowedIds: Set<String>? = nil,
        sensitivity: SemanticSensitivity = .balanced,
        packId: String = AIModelManager.selectedSemanticId
    ) async throws -> SemanticExclusionOutput {
        let terms = Self.parseNegativeTerms(negativeQuery)
        guard !terms.isEmpty else {
            return SemanticExclusionOutput(excludedIds: [], isTruncated: false, termCount: 0)
        }
        if let allowedIds, allowedIds.isEmpty {
            return SemanticExclusionOutput(excludedIds: [], isTruncated: false, termCount: terms.count)
        }

        let (snapshotMatrix, snapshotIds, activeVec, uidMap, d, kfSnap) = storeLock.withLock {
            (embMatrix, rowIds, vecIndex, uidToItemId, embDim, makeKeyframeSnapshotLocked())
        }
        guard (!snapshotIds.isEmpty || activeVec != nil || !kfSnap.isEmpty), d > 0 else {
            return SemanticExclusionOutput(excludedIds: [], isTruncated: false, termCount: terms.count)
        }

        let rt = self.runtime
        let maxExcludePerTerm = 20_000

        return try await Task.detached(priority: .userInitiated) {
            let allowedUids: [UInt64]? = allowedIds.map { set in
                var out: [UInt64] = []
                out.reserveCapacity(set.count)
                for iid in set where !iid.isEmpty {
                    out.append(TroveLibraryHandle.itemUid(forId: iid))
                }
                return out
            }
            if let allowedUids, allowedUids.isEmpty {
                return SemanticExclusionOutput(excludedIds: [], isTruncated: false, termCount: terms.count)
            }

            let floorCos = sensitivity.textMinCosine
            var excluded = Set<String>()
            var anyTruncated = false

            for term in terms {
                if Task.isCancelled { break }
                let termVec = try rt.encodeQueryText(term, packId: packId)
                guard termVec.count == d else { continue }

                var bestCosById: [String: Float] = [:]
                if let activeVec, !uidMap.isEmpty {
                    let rustHits = activeVec.searchScopedBitmap(
                        queryVec: termVec,
                        scopeUids: allowedUids,
                        lexicalUids: nil,
                        topK: maxExcludePerTerm,
                        coarseK: min(max(4096, maxExcludePerTerm * 2), 100_000),
                        minScore: floorCos,
                        rrfK: 60.0,
                        vecWeight: 1.0,
                        lexWeight: 0.0
                    )
                    if rustHits.count >= maxExcludePerTerm {
                        anyTruncated = true
                    }
                    bestCosById.reserveCapacity(rustHits.count)
                    for rh in rustHits {
                        guard let cos = rh.cosine, cos >= floorCos else { continue }
                        guard let iid = uidMap[rh.itemUid], !iid.isEmpty else { continue }
                        if VaultCacheGate.shared.isLockedVaultAsset(itemId: iid) { continue }
                        if let allowedIds, !allowedIds.contains(iid) { continue }
                        if let prev = bestCosById[iid] {
                            if cos > prev { bestCosById[iid] = cos }
                        } else {
                            bestCosById[iid] = cos
                        }
                    }
                } else if !snapshotIds.isEmpty && snapshotMatrix.count == snapshotIds.count * d {
                    let n = snapshotIds.count
                    var scores = [Float](repeating: 0, count: n)
                    snapshotMatrix.withUnsafeBufferPointer { mPtr in
                        termVec.withUnsafeBufferPointer { qPtr in
                            scores.withUnsafeMutableBufferPointer { oPtr in
                                guard let mp = mPtr.baseAddress, let qp = qPtr.baseAddress, let op = oPtr.baseAddress else { return }
                                vDSP_mmul(mp, 1, qp, 1, op, 1, vDSP_Length(n), 1, vDSP_Length(d))
                            }
                        }
                    }
                    for i in 0..<n {
                        let cos = scores[i]
                        guard cos >= floorCos else { continue }
                        let iid = snapshotIds[i]
                        if VaultCacheGate.shared.isLockedVaultAsset(itemId: iid) { continue }
                        if let allowedIds, !allowedIds.contains(iid) { continue }
                        if let prev = bestCosById[iid] {
                            if cos > prev { bestCosById[iid] = cos }
                        } else {
                            bestCosById[iid] = cos
                        }
                    }
                }

                // Fold video keyframes so videos containing the excluded scene are also excluded.
                if !kfSnap.isEmpty {
                    let kfHits = Self.bestVideoKeyframeScores(
                        queryVec: termVec,
                        kfSnap: kfSnap,
                        dim: d,
                        allowedIds: allowedIds,
                        limit: 2048
                    )
                    for (iid, entry) in kfHits where entry.cosine >= floorCos {
                        if VaultCacheGate.shared.isLockedVaultAsset(itemId: iid) { continue }
                        if let prev = bestCosById[iid] {
                            if entry.cosine > prev { bestCosById[iid] = entry.cosine }
                        } else {
                            bestCosById[iid] = entry.cosine
                        }
                    }
                }

                guard let topCosine = bestCosById.values.max(), topCosine >= floorCos else {
                    continue
                }
                // Outlier-capped relative floor: prevents one extreme match from raising the cutoff
                // so high that genuine matches are missed, while keeping SigLIP's absolute floor.
                let cappedRel = min(floorCos + 0.025, topCosine - sensitivity.textMarginFromTop)
                let threshold = max(floorCos, cappedRel)
                for (iid, cos) in bestCosById where cos >= threshold {
                    excluded.insert(iid)
                }
            }

            return SemanticExclusionOutput(
                excludedIds: excluded,
                isTruncated: anyTruncated,
                termCount: terms.count
            )
        }.value
    }

    /// Searches indexed video keyframes directly via partitioned Rust `mmap VecIndex`
    /// and returns per-hit `timestampSeconds` for lightbox `seek`.
    func searchVideoKeyframes(
        query: String,
        allowedIds: Set<String>? = nil,
        limit: Int = 36,
        packId: String = AIModelManager.selectedSemanticId
    ) async throws -> [VideoKeyframeHit] {
        let cleaned = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }
        let (kfSnap, d, scale, bias) = storeLock.withLock {
            (makeKeyframeSnapshotLocked(), embDim, logitScale, logitBias)
        }
        guard !kfSnap.isEmpty, d > 0 else { return [] }
        let rt = self.runtime
        return try await Task.detached(priority: .userInitiated) {
            let qVec = try rt.encodeQueryText(cleaned, packId: packId)
            guard qVec.count == d else { return [] }
            let bestPerVideo = Self.bestVideoKeyframeScores(
                queryVec: qVec,
                kfSnap: kfSnap,
                dim: d,
                allowedIds: allowedIds,
                limit: limit
            )
            var hits: [VideoKeyframeHit] = bestPerVideo.map { iid, val in
                let prob = SemanticCoreMLRuntime.relevance(val.cosine, scale: scale, bias: bias)
                return VideoKeyframeHit(itemId: iid, timestampSeconds: val.ts, cosine: val.cosine, probability: prob)
            }
            hits.sort { $0.cosine > $1.cosine }
            return Array(hits.prefix(limit))
        }.value
    }

    // MARK: - Visual Near-Duplicate Detection (SigLIP 2 Cosine + Clique Diameter Guard)

    /// Clusters semantically near-duplicate images using Rust mmap `VecIndex` (when active)
    /// or chunked BLAS cosine similarity fallback with strict clique-diameter validation.
    func findSemanticNearDuplicates(
        minCosine: Float = 0.93,
        allowedIds: Set<String>? = nil,
        maxGroups: Int = 200
    ) async -> [SemanticNearDuplicateCluster] {
        let (activeVec, uidMap) = storeLock.withLock { (vecIndex, uidToItemId) }
        if let activeVec, !uidMap.isEmpty {
            return await Task.detached(priority: .userInitiated) {
                if Task.isCancelled { return [] }
                let allowedUids: [UInt64]? = allowedIds.map { set in
                    var out: [UInt64] = []
                    out.reserveCapacity(set.count)
                    for iid in set where !iid.isEmpty {
                        out.append(TroveLibraryHandle.itemUid(forId: iid))
                    }
                    return out
                }
                if let allowedUids, allowedUids.count < 2 {
                    return []
                }
                let groups = activeVec.findNearDuplicates(
                    threshold: minCosine,
                    maxGroups: maxGroups,
                    allowedUids: allowedUids
                )
                var clusters: [SemanticNearDuplicateCluster] = []
                clusters.reserveCapacity(groups.count)
                for g in groups {
                    var itemIds: [String] = []
                    itemIds.reserveCapacity(g.uids.count)
                    var seen = Set<String>()
                    for uid in g.uids {
                        guard let iid = uidMap[uid], !iid.isEmpty else { continue }
                        if let allowedIds, !allowedIds.contains(iid) { continue }
                        if seen.insert(iid).inserted {
                            itemIds.append(iid)
                        }
                    }
                    if itemIds.count >= 2 {
                        clusters.append(SemanticNearDuplicateCluster(
                            itemIds: itemIds,
                            minPairwiseCosine: g.minScore,
                            avgCosine: g.avgScore
                        ))
                    }
                }
                clusters.sort {
                    if abs($0.avgCosine - $1.avgCosine) > 0.005 { return $0.avgCosine > $1.avgCosine }
                    return $0.itemIds.count > $1.itemIds.count
                }
                return clusters
            }.value
        }

        let (allIds, allMat, d) = matrixSnapshot()
        guard allIds.count >= 2, d > 0, allMat.count == allIds.count * d else { return [] }

        return await Task.detached(priority: .userInitiated) {
            var ids: [String] = []
            var mat: [Float] = []
            if let allowedIds {
                ids.reserveCapacity(min(allIds.count, allowedIds.count))
                for (row, iid) in allIds.enumerated() where allowedIds.contains(iid) {
                    ids.append(iid)
                    let s = row * d
                    mat.append(contentsOf: allMat[s..<(s + d)])
                }
            } else {
                ids = allIds
                mat = allMat
            }

            let n = ids.count
            guard n >= 2 else { return [] }

            // Cap pairwise scan safely on huge libraries while scanning in 512-row BLAS blocks.
            let scanN = min(n, 25_000)
            var matT = [Float](repeating: 0, count: d * scanN)
            mat.withUnsafeBufferPointer { src in
                matT.withUnsafeMutableBufferPointer { dst in
                    guard let sp = src.baseAddress, let dp = dst.baseAddress else { return }
                    vDSP_mtrans(sp, 1, dp, 1, vDSP_Length(d), vDSP_Length(scanN))
                }
            }

            var adj = [[(Int, Float)]](repeating: [], count: scanN)
            let blockRows = 512
            var simBlock = [Float](repeating: 0, count: min(blockRows, scanN) * scanN)
            var rowBlock = 0
            while rowBlock < scanN {
                if Task.isCancelled { return [] }
                let bLen = min(blockRows, scanN - rowBlock)
                mat.withUnsafeBufferPointer { aPtr in
                    matT.withUnsafeBufferPointer { bPtr in
                        simBlock.withUnsafeMutableBufferPointer { cPtr in
                            vDSP_mmul(
                                aPtr.baseAddress!.advanced(by: rowBlock * d),
                                1,
                                bPtr.baseAddress!,
                                1,
                                cPtr.baseAddress!,
                                1,
                                vDSP_Length(bLen),
                                vDSP_Length(scanN),
                                vDSP_Length(d)
                            )
                        }
                    }
                }
                for li in 0..<bLen {
                    let i = rowBlock + li
                    let base = li * scanN
                    for j in (i + 1)..<scanN {
                        let c = simBlock[base + j]
                        if c >= minCosine {
                            adj[i].append((j, c))
                            adj[j].append((i, c))
                        }
                    }
                }
                rowBlock += bLen
            }

            // Greedy clique-diameter verified grouping (every member must be >= minCosine - 0.03 to seed & group).
            let diameterFloor = max(0.80, minCosine - 0.03)
            var visited = [Bool](repeating: false, count: scanN)
            let degreeOrder = (0..<scanN).filter { !adj[$0].isEmpty }.sorted { adj[$0].count > adj[$1].count }
            var clusters: [SemanticNearDuplicateCluster] = []

            for seed in degreeOrder {
                if visited[seed] { continue }
                visited[seed] = true
                var members = [seed]
                let sortedNbrs = adj[seed].sorted { $0.1 > $1.1 }
                for (cand, _) in sortedNbrs {
                    if visited[cand] { continue }
                    // Verify clique diameter against all already-accepted members.
                    var fitsAll = true
                    for m in members {
                        var dot: Float = 0
                        mat.withUnsafeBufferPointer { mp in
                            vDSP_dotpr(mp.baseAddress!.advanced(by: cand * d), 1, mp.baseAddress!.advanced(by: m * d), 1, &dot, vDSP_Length(d))
                        }
                        if dot < diameterFloor {
                            fitsAll = false
                            break
                        }
                    }
                    if fitsAll {
                        visited[cand] = true
                        members.append(cand)
                        if members.count >= 24 { break }
                    }
                }

                if members.count >= 2 {
                    var minSim: Float = 1.0
                    var sumSim: Float = 0
                    var pairCount = 0
                    for a in 0..<members.count {
                        for b in (a + 1)..<members.count {
                            var dot: Float = 0
                            mat.withUnsafeBufferPointer { mp in
                                vDSP_dotpr(
                                    mp.baseAddress!.advanced(by: members[a] * d),
                                    1,
                                    mp.baseAddress!.advanced(by: members[b] * d),
                                    1,
                                    &dot,
                                    vDSP_Length(d)
                                )
                            }
                            minSim = min(minSim, dot)
                            sumSim += dot
                            pairCount += 1
                        }
                    }
                    let avgSim = pairCount > 0 ? sumSim / Float(pairCount) : minSim
                    clusters.append(SemanticNearDuplicateCluster(
                        itemIds: members.map { ids[$0] },
                        minPairwiseCosine: minSim,
                        avgCosine: avgSim
                    ))
                    if clusters.count >= maxGroups { break }
                }
            }

            clusters.sort {
                if abs($0.avgCosine - $1.avgCosine) > 0.005 { return $0.avgCosine > $1.avgCosine }
                return $0.itemIds.count > $1.itemIds.count
            }
            return clusters
        }.value
    }

    func suggestTags(
        itemIdx: UInt32,
        lib: TroveLibraryHandle,
        existingTags: [String],
        libraryTopTags: [String],
        packId: String = AIModelManager.selectedSemanticId,
        topK: Int = 8,
        restrictedFolderIds: Set<String> = []
    ) async -> [TagSuggestion] {
        guard AIModelManager.isPackReady(packId),
              lib.itemPrivacyFlags(itemIdx: itemIdx).aiIndexingAllowed,
              let iid = lib.itemId(itemIdx: itemIdx)
        else { return [] }
        let brief = lib.itemBrief(itemIdx: itemIdx)
        if !restrictedFolderIds.isEmpty,
           brief?.folders.contains(where: { restrictedFolderIds.contains($0) }) == true
        {
            return []
        }
        let origPath = lib.originalPath(itemIdx: itemIdx)
        let thumbPath = lib.thumbPath(itemIdx: itemIdx)
        let ext = brief?.ext ?? ""
        let cachedVec = embedding(for: iid)
        let ownLower = Set(existingTags.map { $0.lowercased() })

        var candidates: [String] = []
        var seen = Set<String>()
        for t in libraryTopTags.prefix(150) {
            let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !ownLower.contains(clean.lowercased()) && seen.insert(clean.lowercased()).inserted {
                candidates.append(clean)
            }
        }
        for c in Self.seedConcepts {
            let clean = c.split(separator: " ").first.map(String.init) ?? c
            if !ownLower.contains(clean.lowercased()) && seen.insert(clean.lowercased()).inserted {
                candidates.append(clean)
            }
        }
        guard !candidates.isEmpty else { return [] }

        let rt = self.runtime
        return await Task.detached(priority: .userInitiated) {
            let vec: [Float]? = {
                if let cachedVec { return cachedVec }
                let multimodal = Self.resolveMultimodalContext(
                    lib: lib,
                    itemIdx: itemIdx,
                    ext: ext,
                    checkCardMetaSlabIfNil: true
                )
                return try? Self.encodeAssetSync(
                    runtime: rt,
                    originalPath: origPath,
                    thumbPath: thumbPath,
                    ext: ext,
                    packId: packId,
                    traits: multimodal.traits,
                    members: multimodal.members
                ).vector
            }()
            guard let vec,
                  let scored = try? rt.scoreTagCandidates(imageVec: vec, candidates: candidates, packId: packId)
            else { return [] }
            return Array(scored.prefix(topK))
        }.value
    }

    // MARK: - MCP Local Loopback Semantic Bridge

    /// Structured payload matching the Rust `POST /api/ai/semantic-search` bridge contract.
    /// Reuses the Rust `VecIndex`-accelerated `search(...)` pipeline, performs defense-in-depth
    /// privacy filtering (`aiIndexingAllowed && mcpVisible`) in Swift before Rust's secondary
    /// `mcp_context = true` guard, and NEVER triggers model download UI.
    func searchBridgePayload(
        query: String,
        negativeQuery: String = "",
        limit: Int = 20,
        appState: AppState
    ) async -> [String: Any] {
        let packId = appState.aiModels.activeSemanticPackId
        let modelReady = AIModelManager.isPackReady(packId)
        guard let lib = appState.libHandle else {
            return [
                "ok": false,
                "code": "no_library",
                "message": "Trove 当前未打开任何资源库",
                "model": packId,
                "modelReady": modelReady,
                "indexedCount": 0,
                "items": [[String: Any]](),
            ]
        }
        guard modelReady else {
            return [
                "ok": false,
                "code": "model_not_installed",
                "message": "尚未安装本地语义模型，请在 Trove「智能中心 → 本地模型」手动安装后重试",
                "model": packId,
                "modelReady": false,
                "indexedCount": indexedCount,
                "items": [[String: Any]](),
            ]
        }
        guard indexedCount > 0 || indexedVideoKeyframeCount > 0 else {
            return [
                "ok": false,
                "code": "index_empty",
                "message": "当前资源库尚未建立语义索引，请在 Trove「智能中心」建立索引或等待后台静默索引完成",
                "model": packId,
                "modelReady": true,
                "indexedCount": 0,
                "items": [[String: Any]](),
            ]
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return [
                "ok": true,
                "code": "ok",
                "message": "",
                "model": packId,
                "modelReady": true,
                "indexedCount": indexedCount,
                "items": [[String: Any]](),
            ]
        }

        let cap = max(1, min(200, limit))
        do {
            let hits = try await search(
                query: trimmed,
                negativeQuery: negativeQuery,
                referenceItemIdx: nil,
                allowedIds: nil,
                lexicalRankedIds: nil,
                lib: lib,
                sensitivity: .broad,
                packId: packId
            )
            guard appState.libHandle === lib else {
                return [
                    "ok": false,
                    "code": "no_library",
                    "message": "资源库已切换，请重试",
                    "model": packId,
                    "modelReady": true,
                    "indexedCount": indexedCount,
                    "items": [[String: Any]](),
                ]
            }

            var items: [[String: Any]] = []
            items.reserveCapacity(min(cap, hits.count))
            for h in hits {
                guard let idx = appState.itemIndex(forItemId: h.id),
                      appState.isAIIndexingAllowed(itemIdx: idx),
                      appState.isMCPVisible(itemIdx: idx),
                      let brief = lib.itemBrief(itemIdx: idx),
                      brief.isDeleted != true
                else { continue }
                var entry: [String: Any] = [
                    "id": h.id,
                    "score": Double(h.probability),
                    "cosine": Double(h.cosine),
                    "name": brief.name,
                    "ext": brief.ext,
                ]
                if let ts = h.matchedTimestampSeconds {
                    entry["timestampSeconds"] = ts
                }
                items.append(entry)
                if items.count >= cap { break }
            }

            return [
                "ok": true,
                "code": "ok",
                "message": "",
                "model": packId,
                "modelReady": true,
                "indexedCount": indexedCount,
                "items": items,
            ]
        } catch {
            return [
                "ok": false,
                "code": "search_failed",
                "message": error.localizedDescription,
                "model": packId,
                "modelReady": true,
                "indexedCount": indexedCount,
                "items": [[String: Any]](),
            ]
        }
    }

    /// Convenience MCP bridge entry point returning filtered hit dictionaries (`id`, `score`, `cosine`, `name`, `ext`).
    func searchForBridge(
        query: String,
        negativeQuery: String = "",
        limit: Int = 20,
        appState: AppState
    ) async -> [[String: Any]] {
        let payload = await searchBridgePayload(
            query: query,
            negativeQuery: negativeQuery,
            limit: limit,
            appState: appState
        )
        return (payload["items"] as? [[String: Any]]) ?? []
    }

    // MARK: - Silent Single-Item Incremental Indexing (BackgroundAIQueue + Rust VecIndex Sync)

    func hasUpToDateEmbedding(for itemId: String, size: Int64, mtime: Int64, packId: String) -> Bool {
        storeLock.withLock {
            guard !rowIds.isEmpty,
                  modelId == packId,
                  let entry = itemEntries[itemId],
                  entry.size == size,
                  entry.mtime == mtime,
                  entry.row >= 0
            else { return false }
            if vecIndex != nil {
                let uid = TroveLibraryHandle.itemUid(forId: itemId)
                return uidToItemId[uid] == itemId
            }
            return (entry.row + 1) * embDim <= embMatrix.count
        }
    }

    enum SilentIndexOutcome: Equatable, Sendable {
        case indexed
        case skipped
        case deferredNotReady
    }

    /// Silently embeds a single item into the active semantic index when the model pack is
    /// already installed, synchronously upserting into Rust `VecIndex` + `uidToItemId` so
    /// 500k mmap vector search stays 100% consistent. Never shows toasts, sheets, or download prompts.
    func indexSingleItemSilently(
        itemIdx: UInt32,
        appState: AppState,
        packId: String? = nil
    ) async -> Bool {
        await indexSingleItemSilentlyWithOutcome(itemIdx: itemIdx, appState: appState, packId: packId) == .indexed
    }

    func indexSingleItemSilentlyWithOutcome(
        itemIdx: UInt32,
        appState: AppState,
        packId: String? = nil
    ) async -> SilentIndexOutcome {
        let targetPackId = packId ?? appState.aiModels.activeSemanticPackId
        let generation = cacheGeneration
        guard !isBuilding, !isLoadingIndex,
              targetPackId == appState.aiModels.activeSemanticPackId,
              AIModelManager.isPackReady(targetPackId),
              let lib = appState.libHandle,
              let dir = storeLock.withLock({ cacheDir })
        else { return .skipped }

        guard appState.isAIIndexingAllowed(itemIdx: itemIdx),
              let brief = lib.itemBrief(itemIdx: itemIdx),
              brief.isDeleted != true,
              !brief.id.isEmpty,
              !VaultCacheGate.shared.isVaultAsset(itemIdx: itemIdx, itemId: brief.id, lib: lib, libraryPath: appState.libraryPath)
        else { return .skipped }

        let size = brief.size ?? 0
        let mtime = lib.itemMediaInfo(itemIdx: itemIdx)?.mtimeNs ?? (brief.mtime ?? 0)

        let (modelCompatible, needOpenVec): (Bool, Bool) = storeLock.withLock {
            let compat = rowIds.isEmpty || modelId.isEmpty || modelId == targetPackId
            let needOpen = (vecIndex == nil && rowIds.isEmpty)
            return (compat, needOpen)
        }
        guard modelCompatible else { return .skipped }

        if hasUpToDateEmbedding(for: brief.id, size: size, mtime: mtime, packId: targetPackId) {
            return .skipped
        }

        let origPath = lib.originalPath(itemIdx: itemIdx)
        let thumbPath = lib.thumbPath(itemIdx: itemIdx)
        guard origPath != nil || thumbPath != nil else { return .skipped }
        let isApplePhotosItem = ApplePhotosURI.isApplePhotosPath(origPath) || ApplePhotosURI.isApplePhotosPath(thumbPath)

        let ext = brief.ext
        let rt = self.runtime
        let worker = Task.detached(priority: .background) { () -> (vec: [Float], dim: Int, scale: Double, bias: Double, openedVec: TroveVecIndexHandle?)? in
            if Task.isCancelled { return nil }
            let cal = rt.calibrationParams(packId: targetPackId)
            let multimodal = Self.resolveMultimodalContext(
                lib: lib,
                itemIdx: itemIdx,
                ext: ext,
                checkCardMetaSlabIfNil: true
            )
            guard let vec = try? Self.encodeAssetSync(
                runtime: rt,
                originalPath: origPath,
                thumbPath: thumbPath,
                ext: ext,
                packId: targetPackId,
                traits: multimodal.traits,
                members: multimodal.members
            ).vector, vec.count == cal.dim else {
                return nil
            }
            let openedVec = needOpenVec ? TroveVecIndexHandle(indexDir: dir.path, dim: UInt32(cal.dim)) : nil
            return (vec, cal.dim, cal.scale, cal.bias, openedVec)
        }
        let encoded = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }

        guard !Task.isCancelled,
              !isBuilding,
              appState.libHandle === lib,
              appState.isAIIndexingAllowed(itemIdx: itemIdx)
        else { return .skipped }

        guard let encoded else {
            return isApplePhotosItem ? .deferredNotReady : .skipped
        }

        let uid = TroveLibraryHandle.itemUid(forId: brief.id)
        let nowTs = Date().timeIntervalSince1970
        let commit: (count: Int, activeVec: TroveVecIndexHandle?)? = storeLock.withLock {
            guard self.cacheDir == dir, generation == cacheGeneration, !isBuilding else { return nil }
            if self.rowIds.isEmpty {
                self.embDim = encoded.dim
                self.logitScale = encoded.scale
                self.logitBias = encoded.bias
                if self.vecIndex == nil, let opened = encoded.openedVec {
                    self.vecIndex = opened
                }
            } else if self.embDim != encoded.dim {
                return nil
            }

            let targetVec = self.vecIndex
            self.uidToItemId[uid] = brief.id
            if self.itemEntries[brief.id]?.quick == true { self.quickCount -= 1 }

            if targetVec != nil {
                if let old = self.itemEntries[brief.id] {
                    self.itemEntries[brief.id] = SemanticIndexEntry(size: size, mtime: mtime, row: old.row)
                    if !self.embMatrix.isEmpty, old.row >= 0, (old.row + 1) * self.embDim <= self.embMatrix.count {
                        let start = old.row * self.embDim
                        self.embMatrix.replaceSubrange(start..<(start + self.embDim), with: encoded.vec)
                    }
                } else {
                    let newRow = self.rowIds.count
                    self.rowIds.append(brief.id)
                    self.itemEntries[brief.id] = SemanticIndexEntry(size: size, mtime: mtime, row: newRow)
                    if !self.embMatrix.isEmpty && self.embMatrix.count == newRow * self.embDim {
                        self.embMatrix.append(contentsOf: encoded.vec)
                    }
                }
            } else {
                if let old = self.itemEntries[brief.id],
                   old.row >= 0,
                   (old.row + 1) * self.embDim <= self.embMatrix.count
                {
                    let start = old.row * self.embDim
                    self.embMatrix.replaceSubrange(start..<(start + self.embDim), with: encoded.vec)
                    self.itemEntries[brief.id] = SemanticIndexEntry(size: size, mtime: mtime, row: old.row)
                } else {
                    let newRow = self.rowIds.count
                    self.rowIds.append(brief.id)
                    self.embMatrix.append(contentsOf: encoded.vec)
                    self.itemEntries[brief.id] = SemanticIndexEntry(size: size, mtime: mtime, row: newRow)
                }
            }
            return (self.rowIds.count, targetVec)
        }
        guard let commit else { return .skipped }

        if let activeVec = commit.activeVec {
            guard !VaultCacheGate.shared.isVaultAsset(itemId: brief.id, libraryPath: appState.libraryPath) else {
                return .skipped
            }
            let vecToUpsert = encoded.vec
            await Task.detached(priority: .utility) {
                _ = activeVec.upsertBatch(itemUids: [uid], vectorsFlat: vecToUpsert)
            }.value
        }

        guard appState.libHandle === lib, self.cacheDir == dir, generation == cacheGeneration, targetPackId == appState.aiModels.activeSemanticPackId else { return .skipped }
        indexFailures.removeValue(forKey: brief.id)
        self.modelId = targetPackId
        self.dim = encoded.dim
        self.indexedCount = commit.count
        self.lastBuiltAt = nowTs
        self.isRustVecIndexActive = (commit.activeVec != nil)
        scheduleSilentDiskFlush(dir: dir)
        return .indexed
    }

    private func scheduleSilentDiskFlush(dir: URL) {
        silentDirtyDir = dir
        rescheduleSilentFlushTimer()
    }

    nonisolated func awaitPriorVideoWrites() {
        silentPersistQueue.sync {}
    }

    func scheduleSilentVideoDiskFlush(dir: URL) {
        silentVideoDirtyDir = dir
        rescheduleSilentFlushTimer()
    }

    private func rescheduleSilentFlushTimer() {
        silentSaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.flushSilentPersistenceIfNeeded()
            }
        }
        silentSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    func flushSilentPersistenceIfNeeded() {
        silentSaveWork?.cancel()
        silentSaveWork = nil
        let targetDir = silentDirtyDir
        let targetVideoDir = silentVideoDirtyDir
        silentDirtyDir = nil
        silentVideoDirtyDir = nil

        let packSnap = modelId
        if let targetDir {
            let snap: (dir: URL, meta: SemanticIndexMeta, matrix: [Float], hasVecIndex: Bool)? = storeLock.withLock {
                guard cacheDir == targetDir, !rowIds.isEmpty, embDim > 0 else { return nil }
                let meta = SemanticIndexMeta(
                    version: 2,
                    libraryPath: libraryPath,
                    modelId: packSnap,
                    dim: embDim,
                    logitScale: logitScale,
                    logitBias: logitBias,
                    items: itemEntries,
                    updatedAt: Date().timeIntervalSince1970
                )
                return (targetDir, meta, embMatrix, vecIndex != nil)
            }
            if let snap {
                silentPersistQueue.async {
                    do {
                        if snap.hasVecIndex {
                            try AICoreMLSupport.writeAtomicJSON(snap.meta, to: snap.dir.appendingPathComponent("index.json"))
                        } else {
                            try Self.writeToDisk(dir: snap.dir, meta: snap.meta, matrix: snap.matrix)
                        }
                    } catch {
                        fputs("[SemanticSearchEngine] silent flush failed: \(error.localizedDescription)\n", stderr)
                    }
                }
            }
        }

        if let targetVideoDir {
            let videoSnap: (dir: URL, meta: VideoKeyframeIndexMeta, matrix: [Float], hasVecIndex: Bool)? = storeLock.withLock {
                guard cacheDir.map({ AIIndexStore($0).root }) == AIIndexStore(targetVideoDir).root, embDim > 0 else { return nil }
                let meta = VideoKeyframeIndexMeta(
                    version: 2,
                    modelId: packSnap,
                    dim: embDim,
                    frames: videoFrames,
                    indexedVideoStamps: videoIndexedStamps,
                    updatedAt: Date().timeIntervalSince1970
                )
                return (AIIndexStore(targetVideoDir).root, meta, videoFrameMatrix, keyframeVecIndex != nil)
            }
            if let videoSnap {
                silentPersistQueue.async {
                    do {
                        if videoSnap.meta.frames.isEmpty {
                            for filename in ["video_keyframes.json", "video_keyframes.bin"] {
                                let file = videoSnap.dir.appendingPathComponent(filename)
                                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
                            }
                        } else if videoSnap.hasVecIndex {
                            try AICoreMLSupport.writeAtomicJSON(videoSnap.meta, to: videoSnap.dir.appendingPathComponent("video_keyframes.json"))
                        } else {
                            try Self.writeVideoKeyframesToDisk(dir: videoSnap.dir, meta: videoSnap.meta, matrix: videoSnap.matrix)
                        }
                    } catch {
                        fputs("[SemanticSearchEngine] silent video keyframe flush failed: \(error.localizedDescription)\n", stderr)
                    }
                }
            }
        }
    }

    /// P0-03: Immediately removes Private Vault assets from semantic & video-keyframe RAM caches and
    /// partitioned Rust `VecIndex` so locked vault vectors never linger or pollute global centroids.
    func purgeVaultAssets(itemIds: Set<String>) {
        guard !itemIds.isEmpty else { return }

        if isBuilding || isIndexingVideoKeyframes || silentVideoActive {
            silentVideoActive = false
            cacheGeneration &+= 1
            cancelBuild()
            cancelVideoKeyframeIndexing()
            isBuilding = false
            isIndexingVideoKeyframes = false
            TroveBackgroundScheduler.shared.finishTask(id: "ai.semantic.index")
            TroveBackgroundScheduler.shared.finishTask(id: "ai.semantic.video")
        }
        if let cacheDir {
            AIIndexStore(cacheDir).discard(recovery)
            AIIndexStore(cacheDir).video.discard(videoRecovery)
            videoRecovery = nil
            recovery = nil
        }
        for iid in itemIds {
            lastMatchedTimestampById.removeValue(forKey: iid)
            indexFailures.removeValue(forKey: iid)
        }

        let work: (
            dir: URL?,
            vec: TroveVecIndexHandle?,
            kfVec: TroveVecIndexHandle?,
            removedUids: [UInt64],
            removedKfUids: [UInt64],
            nextCount: Int,
            nextKfCount: Int,
            dirtyItems: Bool,
            dirtyVideo: Bool
        ) = storeLock.withLock {
            var removedUids: [UInt64] = []
            var removedKfUids: [UInt64] = []
            var dirtyItems = false
            var dirtyVideo = false

            for iid in itemIds {
                if let removed = itemEntries.removeValue(forKey: iid) {
                    if removed.quick == true { quickCount -= 1 }
                    dirtyItems = true
                    let uid = TroveLibraryHandle.itemUid(forId: iid)
                    uidToItemId.removeValue(forKey: uid)
                    removedUids.append(uid)
                }
                if let kfRecs = videoFramesByItemId.removeValue(forKey: iid), !kfRecs.isEmpty {
                    dirtyVideo = true
                    for r in kfRecs {
                        let ku = r.vecUid
                        keyframeUidToRecord.removeValue(forKey: ku)
                        removedKfUids.append(ku)
                    }
                }
                if videoIndexedStamps.removeValue(forKey: iid) != nil {
                    dirtyVideo = true
                }
            }

            if dirtyItems {
                let d = embDim
                let hasMatrix = (!embMatrix.isEmpty && d > 0 && embMatrix.count == rowIds.count * d)
                var nextIds: [String] = []
                nextIds.reserveCapacity(rowIds.count)
                var nextMat: [Float] = []
                if hasMatrix { nextMat.reserveCapacity(embMatrix.count) }
                for (oldRow, iid) in rowIds.enumerated() where !itemIds.contains(iid) {
                    if var prev = itemEntries[iid] {
                        let newRow = nextIds.count
                        nextIds.append(iid)
                        prev.row = newRow
                        itemEntries[iid] = prev
                        if hasMatrix {
                            let s = oldRow * d
                            nextMat.append(contentsOf: embMatrix[s..<(s + d)])
                        }
                    }
                }
                rowIds = nextIds
                if hasMatrix {
                    embMatrix = nextMat
                }
            }

            if dirtyVideo {
                let d = embDim
                let hasKfMat = (!videoFrameMatrix.isEmpty && d > 0 && videoFrameMatrix.count == videoFrames.count * d)
                var nextFrames: [VideoKeyframeRecord] = []
                nextFrames.reserveCapacity(videoFrames.count)
                var nextKfMat: [Float] = []
                if hasKfMat { nextKfMat.reserveCapacity(videoFrameMatrix.count) }
                for (oldRow, rec) in videoFrames.enumerated() where !itemIds.contains(rec.itemId) {
                    let newRow = nextFrames.count
                    let updated = VideoKeyframeRecord(
                        itemId: rec.itemId,
                        timestampSeconds: rec.timestampSeconds,
                        row: newRow,
                        frameIdx: rec.resolvedFrameIdx,
                        isShotCut: rec.isShotCut,
                        storageUid: rec.storageUid
                    )
                    nextFrames.append(updated)
                    if hasKfMat {
                        let s = oldRow * d
                        nextKfMat.append(contentsOf: videoFrameMatrix[s..<(s + d)])
                    }
                }
                videoFrames = nextFrames
                videoFramesByItemId = Dictionary(grouping: nextFrames, by: \.itemId)
                keyframeUidToRecord = Dictionary(uniqueKeysWithValues: nextFrames.map { ($0.vecUid, $0) })
                if hasKfMat {
                    videoFrameMatrix = nextKfMat
                }
            }

            return (
                cacheDir,
                vecIndex,
                keyframeVecIndex,
                removedUids,
                removedKfUids,
                rowIds.count,
                videoFrames.count,
                dirtyItems,
                dirtyVideo
            )
        }

        guard work.dirtyItems || work.dirtyVideo else { return }
        self.indexedCount = work.nextCount
        self.indexedVideoKeyframeCount = work.nextKfCount

        if !work.removedUids.isEmpty, let vec = work.vec {
            let uids = work.removedUids
            silentPersistQueue.async {
                _ = vec.removeBatch(itemUids: uids)
            }
        }
        if !work.removedKfUids.isEmpty, let kfVec = work.kfVec {
            let kfUids = work.removedKfUids
            silentPersistQueue.async {
                _ = kfVec.removeBatch(itemUids: kfUids)
            }
        }
        if let dir = work.dir {
            if work.dirtyItems { scheduleSilentDiskFlush(dir: dir) }
            if work.dirtyVideo { scheduleSilentVideoDiskFlush(dir: dir) }
            flushSilentPersistenceIfNeeded()
        }
    }

    func clearIndex() {
        if let cacheDir { AIIndexStore(cacheDir).discard(recovery) }
        recovery = nil
        indexFailures.removeAll()
        isLoadingIndex = false
        silentSaveWork?.cancel()
        silentSaveWork = nil
        silentDirtyDir = nil
        silentVideoDirtyDir = nil
        buildTask?.cancel()
        buildTask = nil
        isBuilding = false
        videoRecovery = nil
        silentVideoActive = false
        videoTask?.cancel()
        videoTask = nil
        isIndexingVideoKeyframes = false
        TroveBackgroundScheduler.shared.finishTask(id: "ai.semantic.index")
        TroveBackgroundScheduler.shared.finishTask(id: "ai.semantic.video")
        let dir = storeLock.withLock { () -> URL? in
            cacheGeneration &+= 1
            itemEntries = [:]
            quickCount = 0
            rowIds = []
            embMatrix = []
            vecIndex = nil
            uidToItemId = [:]
            videoFrames = []
            videoFramesByItemId = [:]
            keyframeUidToRecord = [:]
            keyframeVecIndex?.close()
            keyframeVecIndex = nil
            videoFrameMatrix = []
            videoIndexedStamps = [:]
            return cacheDir
        }
        if let dir {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("index.json"))
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("embs.bin"))
            Self.removeVecIndexFiles(in: dir)
            try? FileManager.default.removeItem(at: AIIndexStore(dir).root.appendingPathComponent("video_keyframes.json"))
            try? FileManager.default.removeItem(at: AIIndexStore(dir).root.appendingPathComponent("video_keyframes.bin"))
            try? FileManager.default.removeItem(at: Self.keyframesDirectory(for: dir))
        }
        indexedCount = 0
        indexedVideoKeyframeCount = 0
        lastBuiltAt = nil
        isRustVecIndexActive = false
        isRustKeyframeVecIndexActive = false
        lastMatchedTimestampById.removeAll()
    }

    func diskUsageBytes() -> Int64 {
        guard let dir = storeLock.withLock({ cacheDir }) else { return 0 }
        return AIModelManager.directorySize(dir)
    }

    // MARK: - Internal Disk Persistence (also used by Verify)

    func replaceInMemoryState(dir: URL, libraryPath: String, meta: SemanticIndexMeta, ids: [String], matrix: [Float]) {
        var uidMap: [UInt64: String] = [:]
        uidMap.reserveCapacity(ids.count)
        var uids: [UInt64] = []
        uids.reserveCapacity(ids.count)
        for iid in ids {
            let u = TroveLibraryHandle.itemUid(forId: iid)
            uids.append(u)
            if !iid.isEmpty { uidMap[u] = iid }
        }
        var openedVec: TroveVecIndexHandle? = nil
        if meta.dim > 0 && !ids.isEmpty && matrix.count == ids.count * meta.dim {
            Self.removeVecIndexFiles(in: dir)
            if let vh = TroveVecIndexHandle(indexDir: dir.path, dim: UInt32(meta.dim)) {
                _ = vh.upsertBatch(itemUids: uids, vectorsFlat: matrix)
                _ = vh.compact()
                openedVec = vh
            }
        }
        storeLock.withLock {
            self.cacheDir = dir
            self.libraryPath = libraryPath
            self.itemEntries = meta.items
            self.quickCount = meta.items.values.count { $0.quick == true }
            self.rowIds = ids
            self.embMatrix = matrix
            self.vecIndex = openedVec
            self.uidToItemId = uidMap
            self.embDim = meta.dim
            self.logitScale = meta.logitScale
            self.logitBias = meta.logitBias
        }
        self.isRustVecIndexActive = openedVec != nil
    }

}
