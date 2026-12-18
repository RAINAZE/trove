import Accelerate
import AppKit
import Combine
import Foundation

enum PeopleFilterTab: String, CaseIterable, Identifiable {
    case all
    case favorite
    case named
    case unnamed
    case single
    case hidden

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("people.tab.all", fallback: "全部")
        case .favorite: return TroveL10n.t("people.tab.favorite", fallback: "收藏")
        case .named: return TroveL10n.t("people.tab.named", fallback: "已命名")
        case .unnamed: return TroveL10n.t("people.tab.unnamed", fallback: "未命名")
        case .single: return TroveL10n.t("people.tab.single", fallback: "单张脸")
        case .hidden: return TroveL10n.t("people.tab.hidden", fallback: "已隐藏")
        }
    }
}

enum PeopleSortMode: String, CaseIterable, Identifiable {
    case count
    case name
    case seq

    var id: String { rawValue }

    var label: String {
        switch self {
        case .count: return TroveL10n.t("people.sort.face_count", fallback: "人脸数量")
        case .name: return TroveL10n.t("people.sort.name", fallback: "人物姓名")
        case .seq: return TroveL10n.t("people.sort.seq", fallback: "发现顺序")
        }
    }
}

enum PersonFacesSortMode: String, CaseIterable, Identifiable {
    case quality
    case outlier

    var id: String { rawValue }

    var label: String {
        switch self {
        case .quality: return TroveL10n.t("people.faces.sort.quality", fallback: "清晰度优先")
        case .outlier: return TroveL10n.t("people.faces.sort.outlier", fallback: "异类度优先（快速剔错）")
        }
    }
}

struct FaceItemRecord: Codable, Sendable {
    var m: Int64
    var s: Int64
    var r: [Int]
}

struct FaceRecord: Codable, Hashable, Sendable {
    var i: String            // itemId
    var b: [Float]           // pixel box [x1, y1, x2, y2] in detection frame
    var bn: [Float]?         // normalized top-left [x, y, w, h] in [0, 1]
    var q: Float             // quality [0, 1]
    var w: Float             // pixel width
    var yaw: Float?          // radians
    var p: String            // personId
    var pinned: Bool?
    var ignored: Bool?
    var cover: Bool?
    var fid: String? = nil   // stable face identifier for partitioned Rust mmap VecIndex

    func resolvedFaceId(row: Int) -> String {
        if let fid, !fid.isEmpty { return fid }
        return "legacy:\(i):\(row)"
    }

    func vecUid(row: Int) -> UInt64 {
        TroveVecIndexHandle.faceUid(faceId: resolvedFaceId(row: row))
    }
}

struct FacePersonRecord: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var seq: Int
    var n: Int
    var row: Int
    var cover: Int
    var favorite: Bool?
    var hidden: Bool?

    var isNamed: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var displayLabel: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "人物 \(seq)" : trimmed
    }
}

struct FaceIndexMeta: Codable, Sendable {
    var v: Int = 2
    var cropVersion: Int? = nil
    var library: String
    var modelId: String
    var dim: Int
    var clusterThreshold: Float
    var minQuality: Float
    var minWidth: Float
    var items: [String: FaceItemRecord]
    var faces: [FaceRecord]
    var people: [FacePersonRecord]
    var assign: [String: [String]]
    var dismissedMerges: [String]?
    var updatedAt: TimeInterval
}

struct FaceMergeSuggestion: Identifiable, Hashable, Sendable {
    var id: String { "\(pidA)|\(pidB)" }
    let pidA: String
    let pidB: String
    let similarity: Float
}

enum FaceRenameOutcome: Equatable, Sendable {
    case renamed(pid: String, name: String)
    case mergedInto(targetPid: String, name: String)
    case nameCollision(existingPid: String, existingName: String, existingFaceCount: Int)
    case cleared(pid: String, fallbackLabel: String)
    case unchanged
}

struct FaceOverlayInfo: Identifiable, Hashable, Sendable {
    var id: Int { row }
    let stableID: String
    let row: Int
    let itemId: String
    let normRect: CGRect // top-left normalized [0..1]
    let personId: String
    let personLabel: String
    let isNamed: Bool
    let quality: Float
    let ignored: Bool
    let pinned: Bool
    let cropPath: String?
    let centroidSimilarity: Float?

    init(
        row: Int,
        itemId: String,
        normRect: CGRect,
        personId: String,
        personLabel: String,
        isNamed: Bool,
        quality: Float,
        ignored: Bool,
        pinned: Bool,
        cropPath: String?,
        stableID: String? = nil,
        centroidSimilarity: Float? = nil
    ) {
        self.stableID = stableID ?? "legacy:\(itemId):\(row)"
        self.row = row
        self.itemId = itemId
        self.normRect = normRect
        self.personId = personId
        self.personLabel = personLabel
        self.isNamed = isNamed
        self.quality = quality
        self.ignored = ignored
        self.pinned = pinned
        self.cropPath = cropPath
        self.centroidSimilarity = centroidSimilarity
    }
}

@MainActor
final class FaceRecognitionEngine: ObservableObject {
    @Published private(set) var catalogRevision: UInt64 = 0
    @Published var people: [FacePersonRecord] = []
    @Published var totalFaces: Int = 0
    @Published var ignoredFacesCount: Int = 0
    @Published var imagesWithFace: Int = 0
    @Published var scannedItemsCount: Int = 0
    @Published var lastScannedAt: TimeInterval? = nil
    @Published var mergeSuggestions: [FaceMergeSuggestion] = []
    @Published var isScanning: Bool = false
    @Published var scanProgress: Double = 0.0
    @Published var scannedCount: Int = 0
    @Published var totalCandidates: Int = 0
    @Published var activeModelId: String = AIModelManager.faceAuraFaceId
    @Published var clusterThreshold: Float = 0.48
    @Published var minQuality: Float = 0.28
    @Published var isLoaded: Bool = false
    @Published var isRustFaceVecIndexActive: Bool = false

    @Published var recentEdits: [FaceEditRecord] = []
    @Published var correctionLog: FaceCorrectionLog?
    @Published var recovery: AIIndexReceipt?
    var undoableMerge: FaceMergeSnapshot?
    var editingDirectory: URL? { lock.withLock { cacheDir } }
    func withFaceMetadata<T>(_ read: (FaceIndexMeta?) -> T) -> T { lock.withLock { read(meta) } }

    let runtime = FaceCoreMLRuntime()
    let lock = NSLock()
    private let persistQueue = DispatchQueue(label: "com.trove.face.persist", qos: .utility)
    var cacheDir: URL?
    var cacheGeneration: UInt64 = 0
    var libraryPath: String = ""
    var meta: FaceIndexMeta? {
        didSet {
            cachedPeopleById.removeAll(keepingCapacity: true)
            cachedCropExistsByRow.removeAll(keepingCapacity: true)
        }
    }
    private var cachedPeopleById: [String: FacePersonRecord] = [:]
    private var cachedCropExistsByRow: [Int: Bool] = [:]
    /// Partitioned Rust mmap `VecIndex` (`STATE_DIR/facecache/<libKey>/vec/`, UID = `TroveVecIndexHandle.faceUid`).
    /// When active, `embsMatrix` stays empty (`[]`) to eliminate 500k Swift heap RAM pressure.
    var faceVecIndex: TroveVecIndexHandle?
    var embsMatrix: [Float] = [] // legacy fallback only when `faceVecIndex == nil`
    var scanTask: Task<Void, Never>?
    var cropRefreshTask: Task<Void, Never>?
    private var mergeSuggestionTask: Task<Void, Never>?
    private var mergeSuggestionGeneration: UInt64 = 0

    // Incremental single-item scaling & debounced persistence state.
    private static let incrementalReclusterThreshold: Int = 24
    private static let incrementalPersistBatchSize: Int = 16
    private static let incrementalPersistDebounceNs: UInt64 = 2_500_000_000
    private var pendingUnmatchedIncrementalFaces: Int = 0
    private var pendingIncrementalPersistCount: Int = 0
    private var pendingIncrementalPersistNeedsEmbs: Bool = false
    private var pendingIncrementalPersistDir: URL? = nil
    private var pendingIncrementalPersistTask: Task<Void, Never>? = nil
    private var terminateCancellable: AnyCancellable? = nil

    init() {
        terminateCancellable = NotificationCenter.default
            .publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.flushPendingIncrementalPersistence(sync: true)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.flushPendingIncrementalPersistence(sync: true)
                    }
                }
            }
    }

    /// Standard raster + PSD/PSB + Apple ImageIO RAW formats supported for face scanning.
    nonisolated static let standardImageExts: Set<String> = [
        "jpg", "jpeg", "png", "webp", "bmp", "tif", "tiff", "avif", "heic", "heif",
        "psd", "psb",
    ]

    nonisolated static let rawImageExts: Set<String> = AICoreMLSupport.rawExts

    nonisolated static let supportedFaceImageExts: Set<String> = standardImageExts.union(rawImageExts)

    nonisolated static let supportedFaceExts: Set<String> = supportedFaceImageExts

    nonisolated static func isFaceSupportedExtension(_ ext: String) -> Bool {
        supportedFaceExts.contains(AICoreMLSupport.normalizedExtension(ext))
    }

    var visiblePeopleCount: Int {
        people.filter { !($0.hidden ?? false) && $0.n > 0 }.count
    }

    var namedPeopleCount: Int {
        people.filter { !($0.hidden ?? false) && $0.isNamed }.count
    }

    nonisolated static func cacheDirectory(for libraryURL: URL, packId: String = AIModelManager.selectedFaceId) -> URL {
        let key = TrovePaths.libraryKey(for: libraryURL)
        let root = TrovePaths.faceCacheDir().appendingPathComponent(key, isDirectory: true)
        let base = packId == AIModelManager.faceKPRPEId ? root.appendingPathComponent(packId, isDirectory: true) : root
        return AIIndexStore(base).current
    }

    nonisolated static func vecDirectory(for faceCacheDir: URL) -> URL {
        faceCacheDir.appendingPathComponent("vec", isDirectory: true)
    }

    @inline(__always)
    nonisolated static func centroidUid(forPersonId pid: String) -> UInt64 {
        TroveVecIndexHandle.faceUid(faceId: "centroid:\(pid)")
    }

    nonisolated static func makeStableFaceId(itemId: String) -> String {
        "\(itemId)_\(UUID().uuidString.prefix(8))"
    }

    func invalidateRuntime() {
        runtime.reset()
    }

    func isModelMismatch(activePackId: String) -> Bool {
        let hasScannedData = scannedItemsCount > 0 || totalFaces > 0
        return hasScannedData && !activeModelId.isEmpty && activeModelId != activePackId
    }

    func loadForLibrary(_ libraryURL: URL?, appState: AppState? = nil) {
        undoableMerge = nil
        correctionLog = nil
        recovery = nil
        recentEdits = []
        flushPendingIncrementalPersistence(sync: false)
        resetIncrementalTracking()
        scanTask?.cancel()
        scanTask = nil
        cropRefreshTask?.cancel()
        cropRefreshTask = nil
        mergeSuggestionTask?.cancel()
        mergeSuggestionTask = nil
        isScanning = false
        TroveBackgroundScheduler.shared.finishTask(id: "ai.face.scan")

        // Drop the previous catalog before crossing an async boundary. Person IDs can
        // be reused by a different library or face model.
        let packId = appState?.aiModels.activeFacePackId ?? AIModelManager.selectedFaceId
        let primary = libraryURL.map { Self.cacheDirectory(for: $0, packId: packId) }
        let loadGen = lock.withLock {
            cacheGeneration &+= 1
            cacheDir = primary
            libraryPath = libraryURL?.path ?? ""
            meta = nil
            faceVecIndex?.close()
            faceVecIndex = nil
            embsMatrix = []
            return cacheGeneration
        }
        catalogRevision &+= 1
        people = []
        totalFaces = 0
        ignoredFacesCount = 0
        imagesWithFace = 0
        scannedItemsCount = 0
        lastScannedAt = nil
        mergeSuggestions = []
        isLoaded = false
        isRustFaceVecIndexActive = false
        guard let primaryDir = primary else { return }
        activeModelId = packId
        if let appState, appState.filters.peopleQuery != nil {
            appState.runQueryAndLayout()
        }

        Task { @MainActor [weak self, weak appState] in
            let loaded = await Task.detached(priority: .userInitiated) {
                let index = Self.loadOrMigrateV2FromDisk(dir: primaryDir)
                let history = index.map { FaceCorrectionLog.load(primaryDir, stamp: $0.meta.updatedAt) }
                return (index, history, AIIndexStore(primaryDir).load())
            }.value
            guard let self else { return }
            let isStillCurrent = self.lock.withLock { self.cacheDir == primaryDir && self.cacheGeneration == loadGen }
            guard isStillCurrent else { return }

            self.recovery = loaded.2
            self.correctionLog = loaded.1
            if let resolved = loaded.0 {
                self.lock.withLock {
                    self.meta = resolved.meta
                    self.faceVecIndex = resolved.vecIndex
                    self.embsMatrix = resolved.matrix
                }
                self.isRustFaceVecIndexActive = (resolved.vecIndex != nil)
                self.publishMeta(resolved.meta, appState: appState)
                if let appState, let history = loaded.1, !appState.visiblePeopleCatalog.locked {
                    self.recentEdits = history.changes.reversed().map {
                        FaceEditRecord(date: $0.date, kind: $0.kind, revision: self.catalogRevision, vault: appState.privacyVault.stateRevision)
                    }
                }
                self.schedulePortraitCropMigrationIfNeeded(appState: appState)
            } else {
                self.isLoaded = true
            }
        }
    }

    /// Retries pending portrait crop migration if an earlier launch skipped it (for example while
    /// waiting for macOS Photos TCC authorization or initial library hydration).
    func retryPendingPortraitCropMigrationIfNeeded(appState: AppState) {
        schedulePortraitCropMigrationIfNeeded(appState: appState)
    }

    /// Seamlessly upgrades legacy edge-stretched portrait crops (`cropVersion < portraitCropVersion`)
    /// in the background using stored face bounding boxes — no Vision/CoreML re-inference needed.
    func schedulePortraitCropMigrationIfNeeded(appState: AppState?) {
        guard !isScanning, cropRefreshTask == nil, let appState, let lib = appState.libHandle else { return }

        // For Apple Photos libraries, wait until Photos TCC read access is granted;
        // otherwise PhotoKit decodes return nil and would stall or prematurely stamp cropVersion.
        if appState.isApplePhotosLibrary && !ApplePhotosBridge.shared.currentAuthState(forceRefresh: true).canReadLibrary {
            return
        }

        let snapshot: (dir: URL, gen: UInt64, libPath: String, meta: FaceIndexMeta)? = lock.withLock {
            guard let dir = cacheDir,
                  let m = meta,
                  (m.cropVersion ?? 1) < FaceDetectionAligner.portraitCropVersion
            else { return nil }
            return (dir, cacheGeneration, libraryPath, m)
        }
        guard let snapshot else { return }

        func stampCurrentCropVersion() {
            let updated: (dir: URL, meta: FaceIndexMeta, matrix: [Float])? = lock.withLock {
                guard self.cacheDir == snapshot.dir,
                      self.cacheGeneration == snapshot.gen,
                      var cur = self.meta
                else { return nil }
                cur.cropVersion = FaceDetectionAligner.portraitCropVersion
                self.meta = cur
                return (snapshot.dir, cur, self.embsMatrix)
            }
            if let updated {
                enqueuePersist(
                    dir: updated.dir,
                    meta: updated.meta,
                    matrix: updated.matrix,
                    writeEmbeddings: false
                )
            }
        }

        if snapshot.meta.faces.isEmpty {
            stampCurrentCropVersion()
            return
        }

        // Wait until the library catalog actually has items loaded before attempting migration.
        guard lib.itemCount > 0 else { return }

        struct CropRefreshFace: Sendable {
            let row: Int
            let fid: String
            let bn: [Float]?
            let b: [Float]
        }

        var coverRowToPids: [Int: [String]] = [:]
        for p in snapshot.meta.people {
            if p.cover >= 0 && p.cover < snapshot.meta.faces.count {
                coverRowToPids[p.cover, default: []].append(p.id)
            }
        }

        var facesByItem: [String: [CropRefreshFace]] = [:]
        var priorityItems: Set<String> = []
        for (row, face) in snapshot.meta.faces.enumerated() {
            guard FaceDetectionAligner.legacyPortraitCropMayExceedBounds(face: face) else { continue }
            let entry = CropRefreshFace(
                row: row,
                fid: face.resolvedFaceId(row: row),
                bn: face.bn,
                b: face.b
            )
            facesByItem[face.i, default: []].append(entry)
            if coverRowToPids[row] != nil {
                priorityItems.insert(face.i)
            }
        }

        if facesByItem.isEmpty {
            stampCurrentCropVersion()
            return
        }

        let rawExts = Self.rawImageExts
        let targetItemIds = Set(facesByItem.keys)
        let dir = snapshot.dir
        let gen = snapshot.gen
        let libPathSnap = snapshot.libPath
        let coverLookup = coverRowToPids
        let facesMap = facesByItem
        let prioritySet = priorityItems

        struct CropMigrationOutcome: Sendable {
            let completed: Bool
            let jobsCount: Int
            let vaultSkippedItems: Int
            let decodedJobs: Int
            let writtenFaces: Int
            let writtenCovers: Int
            let failedDecodeJobs: Int
        }

        cropRefreshTask = Task { @MainActor [weak self, weak appState] in
            defer {
                if let self {
                    self.cropRefreshTask = nil
                }
            }

            let worker = Task.detached(priority: .utility) { () -> CropMigrationOutcome in
                let cropsDir = TrovePaths.ensureDirectory(dir.appendingPathComponent("crops", isDirectory: true))
                let faceCropsDir = TrovePaths.ensureDirectory(dir.appendingPathComponent("face_crops", isDirectory: true))

                struct RefreshJob: Sendable {
                    let itemId: String
                    let path: String
                    let faces: [CropRefreshFace]
                    let isPriority: Bool
                }

                var jobs: [RefreshJob] = []
                var vaultSkippedItems = 0
                jobs.reserveCapacity(targetItemIds.count)
                let totalItems = lib.itemCount
                for i in 0..<totalItems {
                    if Task.isCancelled {
                        return CropMigrationOutcome(
                            completed: false, jobsCount: jobs.count, vaultSkippedItems: vaultSkippedItems,
                            decodedJobs: 0, writtenFaces: 0, writtenCovers: 0, failedDecodeJobs: 0
                        )
                    }
                    let idx = UInt32(i)
                    guard let id = lib.itemId(itemIdx: idx), targetItemIds.contains(id),
                          let targetFaces = facesMap[id], !targetFaces.isEmpty
                    else { continue }
                    if VaultCacheGate.shared.isVaultAsset(itemIdx: idx, itemId: id, lib: lib, libraryPath: libPathSnap) {
                        vaultSkippedItems += 1
                        continue
                    }
                    let extLower = AICoreMLSupport.normalizedExtension(lib.itemBrief(itemIdx: idx)?.ext ?? "")
                    let path: String? = rawExts.contains(extLower)
                        ? AICoreMLSupport.preferredLocalAssetPath(primary: lib.thumbPath(itemIdx: idx), fallback: lib.originalPath(itemIdx: idx))
                        : AICoreMLSupport.preferredLocalAssetPath(primary: lib.originalPath(itemIdx: idx), fallback: lib.thumbPath(itemIdx: idx))
                    guard let path else { continue }
                    jobs.append(RefreshJob(
                        itemId: id,
                        path: path,
                        faces: targetFaces,
                        isPriority: prioritySet.contains(id)
                    ))
                    if jobs.count + vaultSkippedItems >= targetItemIds.count { break }
                }

                // Regenerate person cover portraits first so the People grid updates almost immediately.
                jobs.sort { a, b in
                    if a.isPriority != b.isPriority { return a.isPriority }
                    return a.itemId < b.itemId
                }

                var pendingInvalidations: Set<String> = []
                var coversUpdatedSinceFlush = 0
                var decodedJobs = 0
                var writtenFaces = 0
                var writtenCovers = 0
                var failedDecodeJobs = 0

                func flushInvalidations() {
                    guard !pendingInvalidations.isEmpty else { return }
                    let batch = pendingInvalidations
                    pendingInvalidations.removeAll(keepingCapacity: true)
                    coversUpdatedSinceFlush = 0
                    PersonAvatarCache.shared.invalidateBatch(paths: batch)
                }

                for job in jobs {
                    if Task.isCancelled {
                        flushInvalidations()
                        return CropMigrationOutcome(
                            completed: false, jobsCount: jobs.count, vaultSkippedItems: vaultSkippedItems,
                            decodedJobs: decodedJobs, writtenFaces: writtenFaces,
                            writtenCovers: writtenCovers, failedDecodeJobs: failedDecodeJobs
                        )
                    }
                    let rendered = FaceDetectionAligner.regeneratePortraitCropsSync(
                        imagePath: job.path,
                        faces: job.faces.map { ($0.row, $0.bn, $0.b) }
                    )
                    guard !rendered.isEmpty else {
                        failedDecodeJobs += 1
                        continue
                    }
                    decodedJobs += 1

                    let fidByRow = Dictionary(uniqueKeysWithValues: job.faces.map { ($0.row, $0.fid) })
                    let verifiedTargets: [Int: [String]]? = await MainActor.run { [weak self] () -> [Int: [String]]? in
                        guard let self else { return nil }
                        return self.lock.withLock {
                            guard self.cacheDir == dir,
                                  self.cacheGeneration == gen,
                                  let cur = self.meta
                            else { return nil }
                            var allowed: [Int: [String]] = [:]
                            for (row, _) in rendered {
                                guard row >= 0, row < cur.faces.count,
                                      cur.faces[row].resolvedFaceId(row: row) == fidByRow[row]
                                else { continue }
                                if let candidatePids = coverLookup[row], !candidatePids.isEmpty {
                                    allowed[row] = candidatePids.filter { pid in
                                        cur.people.first(where: { $0.id == pid })?.cover == row
                                    }
                                } else {
                                    allowed[row] = []
                                }
                            }
                            return allowed
                        }
                    }
                    guard let verifiedTargets else {
                        flushInvalidations()
                        return CropMigrationOutcome(
                            completed: false, jobsCount: jobs.count, vaultSkippedItems: vaultSkippedItems,
                            decodedJobs: decodedJobs, writtenFaces: writtenFaces,
                            writtenCovers: writtenCovers, failedDecodeJobs: failedDecodeJobs
                        )
                    }

                    for (row, jpegData) in rendered {
                        if Task.isCancelled {
                            flushInvalidations()
                            return CropMigrationOutcome(
                                completed: false, jobsCount: jobs.count, vaultSkippedItems: vaultSkippedItems,
                                decodedJobs: decodedJobs, writtenFaces: writtenFaces,
                                writtenCovers: writtenCovers, failedDecodeJobs: failedDecodeJobs
                            )
                        }
                        guard let coverPids = verifiedTargets[row] else { continue }

                        let faceCropURL = faceCropsDir.appendingPathComponent("\(row).jpg")
                        if (try? jpegData.write(to: faceCropURL, options: .atomic)) != nil {
                            pendingInvalidations.insert(faceCropURL.path)
                            writtenFaces += 1
                        }
                        for pid in coverPids {
                            let coverURL = cropsDir.appendingPathComponent("\(pid).jpg")
                            if (try? jpegData.write(to: coverURL, options: .atomic)) != nil {
                                pendingInvalidations.insert(coverURL.path)
                                coversUpdatedSinceFlush += 1
                                writtenCovers += 1
                            }
                        }
                    }

                    if coversUpdatedSinceFlush >= 8 {
                        flushInvalidations()
                    }
                }

                flushInvalidations()
                return CropMigrationOutcome(
                    completed: !Task.isCancelled,
                    jobsCount: jobs.count,
                    vaultSkippedItems: vaultSkippedItems,
                    decodedJobs: decodedJobs,
                    writtenFaces: writtenFaces,
                    writtenCovers: writtenCovers,
                    failedDecodeJobs: failedDecodeJobs
                )
            }

            let outcome = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard let self, !self.isScanning, appState?.libHandle === lib else { return }
            let allVaultOnly = (outcome.jobsCount == 0 && outcome.vaultSkippedItems >= targetItemIds.count)
            let materiallySucceeded = (outcome.jobsCount > 0 && outcome.decodedJobs > 0 && outcome.writtenFaces > 0)
            let shouldStamp = outcome.completed && (allVaultOnly || materiallySucceeded)
            fputs(
                "[FaceRecognitionEngine] portrait crop migration v\(FaceDetectionAligner.portraitCropVersion): targets=\(targetItemIds.count) jobs=\(outcome.jobsCount) vaultSkipped=\(outcome.vaultSkippedItems) decoded=\(outcome.decodedJobs) failed=\(outcome.failedDecodeJobs) writtenFaces=\(outcome.writtenFaces) writtenCovers=\(outcome.writtenCovers) stamped=\(shouldStamp)\n",
                stderr
            )
            if shouldStamp {
                stampCurrentCropVersion()
            }
        }
    }

    // MARK: - Queries for UI

    func person(matchingDisplayLabel label: String) -> FacePersonRecord? {
        if let exact = people.first(where: { $0.displayLabel == label }) {
            return exact
        }
        return people.first(where: {
            $0.displayLabel.caseInsensitiveCompare(label) == .orderedSame
                || (!$0.name.isEmpty && $0.name.caseInsensitiveCompare(label) == .orderedSame)
        })
    }

    func coverImagePath(for personId: String) -> String? {
        guard let dir = lock.withLock({ cacheDir }) else { return nil }
        for ext in ["jpg", "webp", "png"] {
            let p = dir.appendingPathComponent("crops/\(personId).\(ext)").path
            if FileManager.default.fileExists(atPath: p) {
                return p
            }
        }
        return nil
    }

    /// Vault-safe person cover path: if the person's cover face belongs to a locked Private Vault asset,
    /// NEVER returns `crops/<personId>.jpg`; instead selects the highest-quality non-hidden face crop (or `nil`).
    func safeCoverImagePath(for personId: String, excludingHiddenItem isHidden: (String) -> Bool) -> String? {
        let snapshot: (coverItemId: String?, fallbackRow: Int?, dir: URL?) = lock.withLock {
            guard let m = meta, let p = m.people.first(where: { $0.id == personId }) else {
                return (nil, nil, cacheDir)
            }
            let coverItem: String? = (p.cover >= 0 && p.cover < m.faces.count) ? m.faces[p.cover].i : nil
            if let coverItem, !isHidden(coverItem) {
                return (coverItem, nil, cacheDir)
            }
            var bestRow: Int? = nil
            var bestQ: Float = -1
            for (r, f) in m.faces.enumerated() where f.p == personId && !(f.ignored ?? false) {
                guard !isHidden(f.i) else { continue }
                if f.q > bestQ {
                    bestQ = f.q
                    bestRow = r
                }
            }
            return (coverItem, bestRow, cacheDir)
        }
        if let coverItem = snapshot.coverItemId, !isHidden(coverItem) {
            return coverImagePath(for: personId)
        }
        if let row = snapshot.fallbackRow {
            return resolveCachedCropPath(row: row, dir: snapshot.dir)
        }
        return nil
    }

    /// Returns a vault-filtered copy of `people` where faces belonging to locked Private Vault items are excluded.
    /// People whose faces are ALL inside locked vault folders are omitted completely, and remaining people
    /// have their face counts (`n`) and cover row adjusted so locked vault crops are never leaked.
    func visiblePeople(excludingHiddenItem isHidden: (String) -> Bool) -> [FacePersonRecord] {
        let mOpt = lock.withLock { meta }
        guard let m = mOpt else { return people }
        var visibleRowsByPid: [String: [(row: Int, quality: Float)]] = [:]
        for (r, f) in m.faces.enumerated() where !(f.ignored ?? false) && !f.p.isEmpty {
            guard !isHidden(f.i) else { continue }
            visibleRowsByPid[f.p, default: []].append((r, f.q))
        }
        var out: [FacePersonRecord] = []
        out.reserveCapacity(people.count)
        for var p in people {
            guard let rows = visibleRowsByPid[p.id], !rows.isEmpty else { continue }
            p.n = rows.count
            if p.cover >= 0 && p.cover < m.faces.count && isHidden(m.faces[p.cover].i) {
                if let best = rows.max(by: { $0.quality < $1.quality }) {
                    p.cover = best.row
                }
            }
            out.append(p)
        }
        return out
    }

    func itemIds(forPersonId pid: String) -> [String] {
        lock.withLock {
            guard let m = meta else { return [] }
            return m.assign.compactMap { $0.value.contains(pid) ? $0.key : nil }
        }
    }

    private func resolveCachedCropPath(row: Int, dir: URL?) -> String? {
        guard let dir else { return nil }
        let cp = dir.appendingPathComponent("face_crops/\(row).jpg").path
        if let cached = lock.withLock({ cachedCropExistsByRow[row] }) {
            return cached ? cp : nil
        }
        let exists = FileManager.default.fileExists(atPath: cp)
        lock.withLock {
            cachedCropExistsByRow[row] = exists
        }
        return exists ? cp : nil
    }

    func itemFaces(itemId: String, isHiddenInVault: Bool = false) -> [FaceOverlayInfo] {
        guard !isHiddenInVault else { return [] }
        let snapshot: (rows: [(Int, FaceRecord, FacePersonRecord?)], dir: URL?) = lock.withLock {
            guard let m = meta, let rec = m.items[itemId] else { return ([], nil) }
            if cachedPeopleById.isEmpty && !m.people.isEmpty {
                cachedPeopleById = Dictionary(uniqueKeysWithValues: m.people.map { ($0.id, $0) })
            }
            let items: [(Int, FaceRecord, FacePersonRecord?)] = rec.r.compactMap { r in
                guard r >= 0 && r < m.faces.count else { return nil }
                let f = m.faces[r]
                return (r, f, cachedPeopleById[f.p])
            }
            return (items, cacheDir)
        }
        return snapshot.rows.map { (r, f, p) in
            let rect: CGRect
            if let bn = f.bn, bn.count == 4 {
                rect = CGRect(x: CGFloat(bn[0]), y: CGFloat(bn[1]), width: CGFloat(bn[2]), height: CGFloat(bn[3]))
            } else {
                rect = CGRect(x: 0.3, y: 0.25, width: 0.4, height: 0.4)
            }
            let crop = resolveCachedCropPath(row: r, dir: snapshot.dir)
            return FaceOverlayInfo(
                row: r,
                itemId: f.i,
                normRect: rect,
                personId: f.p,
                personLabel: p?.displayLabel ?? TroveL10n.t("people.tab.unnamed", fallback: "未命名"),
                isNamed: p?.isNamed ?? false,
                quality: f.q,
                ignored: f.ignored ?? false,
                pinned: f.pinned ?? false,
                cropPath: crop
            )
        }
    }

    func faces(
        forPersonId pid: String,
        sortMode: PersonFacesSortMode = .quality,
        excludingHiddenItem isHidden: ((String) -> Bool)? = nil
    ) -> [FaceOverlayInfo] {
        let snapshot: (rows: [(Int, FaceRecord)], person: FacePersonRecord?, sims: [Int: Float], dir: URL?) = lock.withLock {
            guard let m = meta else { return ([], nil, [:], nil) }
            let p = m.people.first { $0.id == pid }
            var matched: [(Int, FaceRecord)] = []
            for (r, f) in m.faces.enumerated() where f.p == pid && !(f.ignored ?? false) {
                matched.append((r, f))
            }
            let sims: [Int: Float]
            if let vh = faceVecIndex {
                sims = FaceClustering.centroidSimilarities(forPersonId: pid, meta: m, vecIndex: vh)
            } else {
                sims = FaceClustering.centroidSimilarities(forPersonId: pid, meta: m, embs: embsMatrix)
            }
            return (matched, p, sims, cacheDir)
        }
        let fm = FileManager.default
        let visibleRows: [(Int, FaceRecord)] = {
            guard let isHidden else { return snapshot.rows }
            return snapshot.rows.filter { !isHidden($0.1.i) }
        }()
        var out: [FaceOverlayInfo] = visibleRows.map { (r, f) in
            let rect: CGRect
            if let bn = f.bn, bn.count == 4 {
                rect = CGRect(x: CGFloat(bn[0]), y: CGFloat(bn[1]), width: CGFloat(bn[2]), height: CGFloat(bn[3]))
            } else {
                rect = CGRect(x: 0.3, y: 0.25, width: 0.4, height: 0.4)
            }
            let crop = snapshot.dir.flatMap { d -> String? in
                let cp = d.appendingPathComponent("face_crops/\(r).jpg").path
                return fm.fileExists(atPath: cp) ? cp : nil
            }
            return FaceOverlayInfo(
                row: r,
                itemId: f.i,
                normRect: rect,
                personId: pid,
                personLabel: snapshot.person?.displayLabel ?? pid,
                isNamed: snapshot.person?.isNamed ?? false,
                quality: f.q,
                ignored: false,
                pinned: f.pinned ?? false,
                cropPath: crop,
                stableID: f.resolvedFaceId(row: r),
                centroidSimilarity: snapshot.sims[r]
            )
        }
        switch sortMode {
        case .quality:
            out.sort { $0.quality > $1.quality }
        case .outlier:
            out.sort { a, b in
                let sa = a.centroidSimilarity ?? 1.0
                let sb = b.centroidSimilarity ?? 1.0
                if abs(sa - sb) > 1e-4 { return sa < sb }
                return a.quality < b.quality
            }
        }
        return out
    }

    /// Returns all faces previously marked as ignored (misdetections), enabling full trash recovery.
    func ignoredFaces(excludingHiddenItem isHidden: ((String) -> Bool)? = nil) -> [FaceOverlayInfo] {
        let snapshot: (rows: [(Int, FaceRecord)], dir: URL?) = lock.withLock {
            guard let m = meta else { return ([], nil) }
            var list: [(Int, FaceRecord)] = []
            for (r, f) in m.faces.enumerated() where f.ignored ?? false {
                list.append((r, f))
            }
            return (list, cacheDir)
        }
        let fm = FileManager.default
        let visibleRows: [(Int, FaceRecord)] = {
            guard let isHidden else { return snapshot.rows }
            return snapshot.rows.filter { !isHidden($0.1.i) }
        }()
        var out: [FaceOverlayInfo] = visibleRows.map { (r, f) in
            let rect: CGRect
            if let bn = f.bn, bn.count == 4 {
                rect = CGRect(x: CGFloat(bn[0]), y: CGFloat(bn[1]), width: CGFloat(bn[2]), height: CGFloat(bn[3]))
            } else {
                rect = CGRect(x: 0.3, y: 0.25, width: 0.4, height: 0.4)
            }
            let crop = snapshot.dir.flatMap { d -> String? in
                let cp = d.appendingPathComponent("face_crops/\(r).jpg").path
                return fm.fileExists(atPath: cp) ? cp : nil
            }
            return FaceOverlayInfo(
                row: r,
                itemId: f.i,
                normRect: rect,
                personId: "",
                personLabel: TroveL10n.t("people.face.ignored", fallback: "已忽略"),
                isNamed: false,
                quality: f.q,
                ignored: true,
                pinned: false,
                cropPath: crop
            )
        }
        out.sort { $0.quality > $1.quality }
        return out
    }

    enum SilentIndexOutcome: Equatable, Sendable {
        case indexed
        case skipped
        case deferredNotReady
    }

    private final class DeferFlagBox {
        var isDeferred: Bool = false
    }

    /// Silently scans and incrementally integrates a single asset into the face index when the
    /// active face model pack is already installed. Never prompts downloads or toasts (Anti-Goal #4).
    ///
    /// Scaling design:
    /// - For newly imported photos with faces, matches detected embeddings incrementally against
    ///   existing person centroids in O(P * dim) without reclustering the entire library.
    /// - Coalesces `embs.bin` + `index.json` disk writes across rapid import bursts via debounced
    ///   batching, and only triggers a throttled full recluster once `>= 24` unmatched new faces accumulate.
    func indexSingleItemSilently(itemIdx: UInt32, appState: AppState) async -> Bool {
        await indexSingleItemSilentlyWithOutcome(itemIdx: itemIdx, appState: appState) == .indexed
    }

    func indexSingleItemSilentlyWithOutcome(itemIdx: UInt32, appState: AppState) async -> SilentIndexOutcome {
        let box = DeferFlagBox()
        let ok = await indexSingleItemSilentlyImpl(itemIdx: itemIdx, appState: appState, deferFlag: box)
        if box.isDeferred {
            return .deferredNotReady
        }
        return ok ? .indexed : .skipped
    }

    private func indexSingleItemSilentlyImpl(
        itemIdx: UInt32,
        appState: AppState,
        deferFlag: DeferFlagBox
    ) async -> Bool {
        guard !isScanning,
              let lib = appState.libHandle,
              let dir = lock.withLock({ cacheDir })
        else { return false }

        let generation = cacheGeneration
        let packSpec = appState.aiModels.activeFaceSpec
        guard AIModelManager.isPackReady(packSpec.id) else { return false }
        guard appState.isAIIndexingAllowed(itemIdx: itemIdx),
              let brief = lib.itemBrief(itemIdx: itemIdx),
              brief.isDeleted != true,
              !brief.id.isEmpty,
              !VaultCacheGate.shared.isVaultAsset(itemIdx: itemIdx, itemId: brief.id, lib: lib, libraryPath: appState.libraryPath),
              Self.isFaceSupportedExtension(brief.ext)
        else { return false }

        let extLower = AICoreMLSupport.normalizedExtension(brief.ext)
        let path: String? = Self.rawImageExts.contains(extLower)
            ? AICoreMLSupport.preferredLocalAssetPath(primary: lib.thumbPath(itemIdx: itemIdx), fallback: lib.originalPath(itemIdx: itemIdx))
            : AICoreMLSupport.preferredLocalAssetPath(primary: lib.originalPath(itemIdx: itemIdx), fallback: lib.thumbPath(itemIdx: itemIdx))
        guard let path else { return false }

        let size = brief.size ?? 0
        let mtime = lib.itemMediaInfo(itemIdx: itemIdx)?.mtimeNs ?? (brief.mtime ?? 0)
        let (libPathSnap, initialMeta) = lock.withLock { (libraryPath, meta) }

        if let pm = initialMeta {
            if pm.modelId != packSpec.id || pm.dim != packSpec.dim {
                return false
            }
            if let existing = pm.items[brief.id], existing.s == size, existing.m == mtime {
                return false
            }
        }

        let th = clusterThreshold
        let minQ = minQuality
        let minW: Float = 32.0
        let rt = self.runtime
        let itemId = brief.id

        // Step 1: Run face detection + embedding purely off-main without copying the library embedding matrix.
        let detectWorker = Task.detached(priority: .background) { () -> FaceDetectionAligner.DetectOutcome? in
            if Task.isCancelled { return nil }
            let outcome = FaceDetectionAligner.detectAlignAndEmbedSync(
                itemId: itemId,
                imagePath: path,
                minQuality: minQ,
                minWidth: minW,
                runtime: rt,
                spec: packSpec
            )
            return Task.isCancelled ? nil : outcome
        }

        let outcome = await withTaskCancellationHandler {
            await detectWorker.value
        } onCancel: {
            detectWorker.cancel()
        }

        guard !Task.isCancelled,
              let outcome,
              !isScanning,
              appState.libHandle === lib, self.cacheGeneration == generation,
              appState.isAIIndexingAllowed(itemIdx: itemIdx),
              !VaultCacheGate.shared.isVaultAsset(itemIdx: itemIdx, itemId: itemId, lib: lib, libraryPath: appState.libraryPath)
        else { return false }

        // Prevent cache poisoning on newly synced iCloud/PhotoKit photos whose local preview
        // is not ready yet or returned only a degraded low-res placeholder with 0 faces.
        if !outcome.canIndex {
            if outcome.embedError == nil && ApplePhotosURI.isApplePhotosPath(path) {
                deferFlag.isDeferred = true
            }
            return false
        }

        let dim = packSpec.dim
        // Capture user edits after detection. Planning reads vectors but does not
        // replace rows, thumbnails or centroids until the revision is checked.
        let revision = catalogRevision
        let (previous, matrix, currentIndex) = lock.withLock { (meta, embsMatrix, faceVecIndex) }
        let source = previous ?? FaceIndexMeta(
            cropVersion: FaceDetectionAligner.portraitCropVersion,
            library: libPathSnap, modelId: packSpec.id, dim: dim, clusterThreshold: th,
            minQuality: minQ, minWidth: minW, items: [:], faces: [], people: [],
            assign: [:], dismissedMerges: nil, updatedAt: 0)
        guard source.modelId == packSpec.id, source.dim == dim else { return false }
        if let old = source.items[itemId], old.m == mtime && old.s == size { return false }

        if outcome.faces.isEmpty && (source.items[itemId]?.r.isEmpty ?? true) {
            // A negative detection changes coverage only. Avoid refreshing all
            // people, facets and merge suggestions for an unchanged assignment.
            lock.withLock {
                if meta == nil { meta = source }
                meta?.items[itemId] = FaceItemRecord(m: mtime, s: size, r: [])
                meta?.updatedAt = Date().timeIntervalSince1970
            }
            scannedItemsCount = meta?.items.count ?? 0
            lastScannedAt = meta?.updatedAt
            scheduleDebouncedIncrementalPersist(dir: dir, writeEmbeddings: false)
            return true
        }

        let prepared = await Task.detached(priority: .background) {
            var index = currentIndex
            if index == nil && source.faces.isEmpty {
                let vecDir = TrovePaths.ensureDirectory(Self.vecDirectory(for: dir))
                index = TroveVecIndexHandle(indexDir: vecDir.path, dim: UInt32(dim))
            }
            let update = FaceIncrementalUpdate.prepare(
                previous: source, matrix: matrix, index: index, dir: dir, itemID: itemId,
                mtime: mtime, size: size, detections: outcome.faces, threshold: th)
            return (update, index)
        }.value

        guard let update = prepared.0, !Task.isCancelled, !isScanning,
              generation == cacheGeneration, revision == catalogRevision,
              appState.libHandle === lib, lib.itemId(itemIdx: itemIdx) == itemId,
              appState.isAIIndexingAllowed(itemIdx: itemIdx),
              !VaultCacheGate.shared.isVaultAsset(itemIdx: itemIdx, itemId: itemId, lib: lib, libraryPath: appState.libraryPath)
        else { return false }
        if update.stampOnly {
            lock.withLock { meta = update.meta }
            lastScannedAt = update.meta.updatedAt
            scheduleDebouncedIncrementalPersist(dir: dir, writeEmbeddings: false)
            return true
        }
        let index = prepared.1
        if let index {
            let written = await Task.detached(priority: .background) { update.writeVectors(to: index) }.value
            guard generation == cacheGeneration, revision == catalogRevision,
                  appState.libHandle === lib, !isScanning else { return false }
            guard written else {
                appState.showToast(TroveL10n.t("people.index.write_failed", fallback: "未能保存人脸向量，请检查可用磁盘空间。"), severity: .warning)
                return false
            }
        }
        await applySilentUpdate(update, dir: dir, index: index, appState: appState, itemID: itemId,
                                assignmentsChanged: source.assign[itemId] != update.meta.assign[itemId])
        return true
    }

    private func applySilentUpdate(_ update: FaceIncrementalUpdate, dir: URL, index: TroveVecIndexHandle?,
                                   appState: AppState, itemID: String?, assignmentsChanged: Bool) async {
        let generation = cacheGeneration
        lock.withLock {
            meta = update.meta
            faceVecIndex = index
            embsMatrix = update.matrix
        }
        if isRustFaceVecIndexActive != (index != nil) { isRustFaceVecIndexActive = index != nil }
        pendingUnmatchedIncrementalFaces += update.unmatched
        // Serialize row reuse with the preceding crop writes. The main actor
        // stays free while the worker waits for the small file delta.
        let failure: String? = await withCheckedContinuation { done in
            persistQueue.async {
                do {
                    try update.finish(in: dir, index: index)
                    done.resume(returning: nil)
                } catch { done.resume(returning: error.localizedDescription) }
            }
            if itemID != nil {
                scheduleDebouncedIncrementalPersist(dir: dir, writeEmbeddings: index == nil)
            } else {
                enqueuePersist(dir: dir, meta: update.meta, matrix: [], writeEmbeddings: false, reportingTo: appState)
            }
            publishMeta(update.meta, appState: appState, incrementalItemID: itemID, assignmentsChanged: assignmentsChanged)
        }
        if let failure, generation == cacheGeneration {
            appState.showToast(TroveL10n.f("people.save.error", fallback: "人物更改未能保存到磁盘。%@", failure), severity: .warning)
        }
    }

    /// Reconsider new groups once per drained queue, not once per re-indexed
    /// photograph. Rust handles WAL compaction between these consolidation passes.
    func finishSilentIndexing(appState: AppState) async {
        flushPendingIncrementalPersistence()
        guard pendingUnmatchedIncrementalFaces >= Self.incrementalReclusterThreshold,
              !isScanning, let lib = appState.libHandle, let dir = cacheDir,
              let snapshot = meta, !snapshot.faces.isEmpty, let index = faceVecIndex else { return }
        let generation = cacheGeneration, revision = catalogRevision
        do { try await TroveBackgroundScheduler.shared.waitForComputeSlot(kind: .silentIncremental) }
        catch { return }
        guard generation == cacheGeneration, revision == catalogRevision,
              !isScanning, appState.libHandle === lib, !appState.isSafeModeActive else { return }
        let rebuilt = await Task.detached(priority: .background) {
            let full = Self.materializeMatrixFromVecIndex(meta: snapshot, vecIndex: index, includeCentroids: true)
            return FaceClustering.clusterAndBuildMeta(
                libraryPath: snapshot.library, modelId: snapshot.modelId, dim: snapshot.dim,
                threshold: snapshot.clusterThreshold, minQuality: snapshot.minQuality, minWidth: snapshot.minWidth,
                items: snapshot.items, faces: snapshot.faces,
                faceEmbs: Array(full.prefix(snapshot.faces.count * snapshot.dim)),
                prevMeta: snapshot, prevEmbs: full, cropsDir: dir.appendingPathComponent("crops"),
                faceCropsDir: dir.appendingPathComponent("face_crops"), writeCovers: false)
        }.value
        guard !Task.isCancelled, generation == cacheGeneration, revision == catalogRevision,
              !isScanning, appState.libHandle === lib else { return }
        let update = await Task.detached(priority: .background) { () -> FaceIncrementalUpdate? in
            guard Self.upsertFullMatrixToVecIndex(meta: rebuilt.meta, matrix: rebuilt.matrix, vecIndex: index,
                                                  compact: false, retainedFaceCount: snapshot.faces.count) else { return nil }
            return .reclustered(previous: snapshot, current: rebuilt.meta)
        }.value
        guard generation == cacheGeneration, revision == catalogRevision,
              !isScanning, appState.libHandle === lib else { return }
        guard let update else {
            appState.showToast(TroveL10n.t("people.index.write_failed", fallback: "未能保存人脸向量，请检查可用磁盘空间。"), severity: .warning)
            return
        }
        pendingUnmatchedIncrementalFaces = 0
        await applySilentUpdate(update, dir: dir, index: index, appState: appState, itemID: nil, assignmentsChanged: true)
    }

    // MARK: - Recluster (Zero Re-scan, Transient VecIndex Materialization)

    func recluster(threshold: Float, appState: AppState) {
        guard !isScanning else { return }
        let generation = cacheGeneration
        let revision = catalogRevision
        clusterThreshold = threshold
        let snap: (dir: URL, curMeta: FaceIndexMeta, prevEmbs: [Float], vecIndex: TroveVecIndexHandle?)? = lock.withLock {
            guard let d = cacheDir, let m = meta, (!embsMatrix.isEmpty || faceVecIndex != nil) else { return nil }
            return (d, m, embsMatrix, faceVecIndex)
        }
        guard let (dir, curMeta, prevEmbs, vecIndex) = snap else { return }

        let faceCount = curMeta.faces.count
        let dim = curMeta.dim
        guard faceCount > 0, dim > 0 else { return }
        if vecIndex == nil && prevEmbs.count < faceCount * dim { return }
        let cropsDir = dir.appendingPathComponent("crops", isDirectory: true)
        let faceCropsDir = dir.appendingPathComponent("face_crops", isDirectory: true)

        var resetFaces = curMeta.faces
        for idx in resetFaces.indices {
            if !(resetFaces[idx].pinned ?? false) && !(resetFaces[idx].ignored ?? false) {
                resetFaces[idx].p = ""
            }
            resetFaces[idx].cover = nil
        }

        Task { @MainActor [weak self, weak appState] in
            let rebuilt = await Task.detached(priority: .userInitiated) { () -> (meta: FaceIndexMeta, matrix: [Float]) in
                let fullEmbs: [Float]
                if !prevEmbs.isEmpty && prevEmbs.count >= faceCount * dim {
                    fullEmbs = prevEmbs
                } else if let vecIndex {
                    fullEmbs = Self.materializeMatrixFromVecIndex(meta: curMeta, vecIndex: vecIndex, includeCentroids: true)
                } else {
                    fullEmbs = []
                }
                let faceEmbs = Array(fullEmbs.prefix(faceCount * dim))
                let res = FaceClustering.clusterAndBuildMeta(
                    libraryPath: curMeta.library,
                    modelId: curMeta.modelId,
                    dim: dim,
                    threshold: threshold,
                    minQuality: curMeta.minQuality,
                    minWidth: curMeta.minWidth,
                    items: curMeta.items,
                    faces: resetFaces,
                    faceEmbs: faceEmbs,
                    prevMeta: curMeta,
                    prevEmbs: fullEmbs,
                    cropsDir: cropsDir,
                    faceCropsDir: faceCropsDir
                )
                Self.cleanupOrphanFaceCrops(in: faceCropsDir, validFaceCount: res.meta.faces.count)
                Self.cleanupOrphanPersonCrops(in: cropsDir, validPersonIds: Set(res.meta.people.map(\.id)))
                if let vecIndex {
                    let oldCentUids = Set(curMeta.people.map { Self.centroidUid(forPersonId: $0.id) })
                    let newCentUids = Set(res.meta.people.map { Self.centroidUid(forPersonId: $0.id) })
                    let stale = Array(oldCentUids.subtracting(newCentUids))
                    if !stale.isEmpty { _ = vecIndex.removeBatch(itemUids: stale) }
                    Self.upsertFullMatrixToVecIndex(meta: res.meta, matrix: res.matrix, vecIndex: vecIndex, compact: true)
                    return (res.meta, [])
                }
                return res
            }.value
            guard let self, self.cacheGeneration == generation, self.catalogRevision == revision, !self.isScanning else { return }
            let stillCurrent: Bool = self.lock.withLock {
                guard self.cacheDir == dir else { return false }
                self.meta = rebuilt.meta
                self.embsMatrix = rebuilt.matrix
                return true
            }
            guard stillCurrent else { return }
            self.resetIncrementalTracking()
            self.enqueuePersist(dir: dir, meta: rebuilt.meta, matrix: rebuilt.matrix, writeEmbeddings: vecIndex == nil)
            let validLabels = Set(rebuilt.meta.people.map(\.displayLabel))
            appState?.fallbackFromRemovedPersonScope(validLabels: validLabels)
            self.publishMeta(rebuilt.meta, appState: appState)
            appState?.showToast(
                TroveL10n.f("people.toast.reclustered", fallback: "已按阈值 %.2f 重新聚类：%d 位人物", threshold, rebuilt.meta.people.count)
            )
        }
    }

    /// P0-03: Immediately purges any Private Vault faces, crops, and vectors from RAM, `faceVecIndex`, and disk.
    func purgeVaultAssets(itemIds: Set<String>) {
        guard !itemIds.isEmpty else { return }
        if let dir = cacheDir {
            if isScanning {
                cacheGeneration &+= 1
                isScanning = false
                TroveBackgroundScheduler.shared.finishTask(id: "ai.face.scan")
            }
            cancelScan()
            correctionLog = nil
            let old = recovery
            recovery = nil
            persistQueue.async {
                AIIndexStore(dir).discard(old)
                try? FileManager.default.removeItem(at: FaceCorrectionLog.file(dir))
                try? FileManager.default.removeItem(at: FaceManualArchive.file(dir))
            }
        }
        undoableMerge = nil
        recentEdits = []
        cropRefreshTask?.cancel()
        cropRefreshTask = nil
        let work: (
            dir: URL?,
            updatedMeta: FaceIndexMeta?,
            updatedEmbs: [Float],
            vec: TroveVecIndexHandle?,
            removedUids: [UInt64],
            oldToNewRow: [Int: Int]
        ) = lock.withLock {
            guard var cur = meta else {
                return (nil, nil, [], nil, [], [:])
            }
            let hasAny = cur.items.keys.contains(where: { itemIds.contains($0) })
                || cur.faces.contains(where: { itemIds.contains($0.i) })
            guard hasAny else {
                return (nil, nil, [], nil, [], [:])
            }

            let d = cur.dim
            let hasLegacyEmbs = (!embsMatrix.isEmpty && d > 0 && embsMatrix.count >= cur.faces.count * d)
            var removedUids: [UInt64] = []
            var nextFaces: [FaceRecord] = []
            var nextEmbs: [Float] = []
            var oldToNewRow: [Int: Int] = [:]
            nextFaces.reserveCapacity(cur.faces.count)
            if hasLegacyEmbs { nextEmbs.reserveCapacity(embsMatrix.count) }

            for (oldRow, face) in cur.faces.enumerated() {
                if itemIds.contains(face.i) {
                    removedUids.append(face.vecUid(row: oldRow))
                    continue
                }
                let newRow = nextFaces.count
                oldToNewRow[oldRow] = newRow
                nextFaces.append(face)
                if hasLegacyEmbs {
                    let s = oldRow * d
                    nextEmbs.append(contentsOf: embsMatrix[s..<(s + d)])
                }
            }

            var nextItems: [String: FaceItemRecord] = [:]
            nextItems.reserveCapacity(cur.items.count)
            for (iid, rec) in cur.items where !itemIds.contains(iid) {
                let mappedRows = rec.r.compactMap { oldToNewRow[$0] }
                nextItems[iid] = FaceItemRecord(m: rec.m, s: rec.s, r: mappedRows)
            }

            var rowsByPerson: [String: [Int]] = [:]
            for (newRow, f) in nextFaces.enumerated() where f.ignored != true && !f.p.isEmpty {
                rowsByPerson[f.p, default: []].append(newRow)
            }

            var nextPeople: [FacePersonRecord] = []
            for p in cur.people {
                guard let rows = rowsByPerson[p.id], !rows.isEmpty else {
                    removedUids.append(Self.centroidUid(forPersonId: p.id))
                    continue
                }
                let nextCover = oldToNewRow[p.cover] ?? rows[0]
                let nextRow = nextPeople.count
                var copy = p
                copy.n = rows.count
                copy.cover = nextCover
                copy.row = nextRow
                nextPeople.append(copy)
            }

            var nextAssign: [String: [String]] = [:]
            for (iid, pids) in cur.assign where !itemIds.contains(iid) {
                let live = pids.filter { rowsByPerson[$0] != nil }
                if !live.isEmpty { nextAssign[iid] = live }
            }

            cur.items = nextItems
            cur.faces = nextFaces
            cur.people = nextPeople
            cur.assign = nextAssign
            cur.updatedAt = Date().timeIntervalSince1970

            self.meta = cur
            if hasLegacyEmbs {
                self.embsMatrix = nextEmbs
            }
            return (cacheDir, cur, nextEmbs, faceVecIndex, removedUids, oldToNewRow)
        }

        guard let updatedMeta = work.updatedMeta else { return }
        catalogRevision &+= 1
        self.people = updatedMeta.people
        self.totalFaces = updatedMeta.faces.filter { $0.ignored != true }.count
        self.ignoredFacesCount = updatedMeta.faces.filter { $0.ignored == true }.count
        self.imagesWithFace = updatedMeta.assign.count
        self.scannedItemsCount = updatedMeta.items.count

        if !work.removedUids.isEmpty, let vec = work.vec {
            let uids = work.removedUids
            persistQueue.async {
                _ = vec.removeBatch(itemUids: uids)
            }
        }
        if let dir = work.dir {
            let cropsDir = dir.appendingPathComponent("crops", isDirectory: true)
            let faceCropsDir = dir.appendingPathComponent("face_crops", isDirectory: true)
            let rowMap = work.oldToNewRow
            let nextPeopleSnap = updatedMeta.people
            let validFaceCount = updatedMeta.faces.count
            persistQueue.async {
                let fm = FileManager.default
                // Remap kept face crops in ascending new-row order so no vault crop file survives on disk.
                var keptBytes: [(Int, Data)] = []
                keptBytes.reserveCapacity(rowMap.count)
                for (oldRow, newRow) in rowMap {
                    let src = faceCropsDir.appendingPathComponent("\(oldRow).jpg")
                    if let data = try? Data(contentsOf: src) {
                        keptBytes.append((newRow, data))
                    }
                }
                if let existing = try? fm.contentsOfDirectory(at: faceCropsDir, includingPropertiesForKeys: nil) {
                    for f in existing where f.pathExtension.lowercased() == "jpg" {
                        try? fm.removeItem(at: f)
                    }
                }
                for (newRow, data) in keptBytes {
                    try? data.write(to: faceCropsDir.appendingPathComponent("\(newRow).jpg"), options: .atomic)
                }
                Self.cleanupOrphanFaceCrops(in: faceCropsDir, validFaceCount: validFaceCount)
                for p in nextPeopleSnap {
                    let coverSrc = faceCropsDir.appendingPathComponent("\(p.cover).jpg")
                    if let d = try? Data(contentsOf: coverSrc) {
                        try? d.write(to: cropsDir.appendingPathComponent("\(p.id).jpg"), options: .atomic)
                    }
                }
                Self.cleanupOrphanPersonCrops(in: cropsDir, validPersonIds: Set(nextPeopleSnap.map(\.id)))
            }
            enqueuePersist(dir: dir, meta: updatedMeta, matrix: work.updatedEmbs, writeEmbeddings: work.vec == nil)
        }
    }

    func clearCache(appState: AppState) {
        if let cacheDir { AIIndexStore(cacheDir).discard(recovery) }
        correctionLog = nil
        recovery = nil
        undoableMerge = nil
        recentEdits = []
        resetIncrementalTracking()
        scanTask?.cancel()
        scanTask = nil
        cropRefreshTask?.cancel()
        cropRefreshTask = nil
        mergeSuggestionTask?.cancel()
        mergeSuggestionTask = nil
        isScanning = false
        TroveBackgroundScheduler.shared.finishTask(id: "ai.face.scan")
        let dir = lock.withLock { () -> URL? in
            cacheGeneration &+= 1
            meta = nil
            faceVecIndex?.close()
            faceVecIndex = nil
            embsMatrix = []
            return cacheDir
        }
        if let dir {
            persistQueue.async {
                let fm = FileManager.default
                try? fm.removeItem(at: dir.appendingPathComponent("index.json"))
                try? fm.removeItem(at: dir.appendingPathComponent("embs.bin"))
                try? fm.removeItem(at: Self.vecDirectory(for: dir))
                try? fm.removeItem(at: dir.appendingPathComponent("crops"))
                try? fm.removeItem(at: dir.appendingPathComponent("face_crops"))
                try? fm.removeItem(at: FaceCorrectionLog.file(dir))
                try? fm.removeItem(at: FaceManualArchive.file(dir))
            }
        }
        catalogRevision &+= 1
        people = []
        totalFaces = 0
        ignoredFacesCount = 0
        imagesWithFace = 0
        scannedItemsCount = 0
        lastScannedAt = nil
        mergeSuggestions = []
        isRustFaceVecIndexActive = false
        _ = appState.libHandle?.replacePeopleMap([:])
        appState.fallbackFromRemovedPersonScope(validLabels: [])
        if appState.scope == .people {
            appState.objectWillChange.send()
        } else {
            appState.runQueryAndLayout()
        }
    }

    func syncPeopleMapToLibrary(_ lib: TroveLibraryHandle) {
        let mOpt = lock.withLock { meta }
        if let m = mOpt {
            _ = lib.replacePeopleMap(FaceClustering.buildLibraryPeopleMap(meta: m))
        }
    }

    func diskUsageBytes() -> Int64 {
        guard let dir = lock.withLock({ cacheDir }) else { return 0 }
        return AIModelManager.directorySize(dir)
    }

    // MARK: - Internal Mutation & Serialized Persistence

    func replaceInMemoryState(dir: URL, libraryPath: String, meta: FaceIndexMeta, matrix: [Float]) {
        var normMeta = meta
        for idx in normMeta.faces.indices {
            if normMeta.faces[idx].fid == nil || normMeta.faces[idx].fid?.isEmpty == true {
                normMeta.faces[idx].fid = normMeta.faces[idx].resolvedFaceId(row: idx)
            }
        }
        var openedVec: TroveVecIndexHandle? = nil
        if normMeta.dim > 0 && !matrix.isEmpty {
            let vecDir = Self.vecDirectory(for: dir)
            try? FileManager.default.removeItem(at: vecDir)
            _ = TrovePaths.ensureDirectory(vecDir)
            if let vh = TroveVecIndexHandle(indexDir: vecDir.path, dim: UInt32(normMeta.dim)) {
                Self.upsertFullMatrixToVecIndex(meta: normMeta, matrix: matrix, vecIndex: vh, compact: true)
                openedVec = vh
            }
        }
        lock.withLock {
            self.cacheDir = dir
            self.libraryPath = libraryPath
            self.meta = normMeta
            self.faceVecIndex = openedVec
            self.embsMatrix = openedVec != nil ? [] : matrix
        }
        self.isRustFaceVecIndexActive = (openedVec != nil)
    }

    func mutateAndPersist(
        appState: AppState,
        writeEmbeddings: Bool,
        scopeRemap: [String: String] = [:],
        fallbackRemovedPersonScope: Bool = false,
        edit: FaceEditKind? = nil,
        merge: FaceMergeSnapshot? = nil,
        _ transform: (inout FaceIndexMeta, inout [Float]) -> Void
    ) {
        mutateAndPersist(
            appState: appState,
            writeEmbeddings: writeEmbeddings,
            scopeRemap: scopeRemap,
            fallbackRemovedPersonScope: fallbackRemovedPersonScope,
            edit: edit, merge: merge
        ) { m, embs, _ in
            transform(&m, &embs)
        }
    }

    func mutateAndPersist(
        appState: AppState,
        writeEmbeddings: Bool,
        scopeRemap: [String: String] = [:],
        fallbackRemovedPersonScope: Bool = false,
        edit: FaceEditKind? = nil,
        merge: FaceMergeSnapshot? = nil,
        afterSave: (@MainActor @Sendable (AppState) -> Void)? = nil,
        _ transform: (inout FaceIndexMeta, inout [Float], TroveVecIndexHandle?) -> Void
    ) {
        guard let dir = lock.withLock({ cacheDir }) else { return }
        let prior = edit == nil ? nil : withFaceMetadata { $0 }
        let effectiveWriteEmbeddings = writeEmbeddings || pendingIncrementalPersistNeedsEmbs
        cancelPendingIncrementalPersistTimer()
        var didChange = false
        var snapMeta: FaceIndexMeta?
        var snapMatrix: [Float] = []
        var hasVecIndex = false

        lock.withLock {
            guard var m = meta else { return }
            var em = embsMatrix
            let vh = faceVecIndex
            hasVecIndex = (vh != nil)
            transform(&m, &em, vh)
            m.updatedAt = Date().timeIntervalSince1970
            meta = m
            embsMatrix = hasVecIndex ? [] : em
            snapMeta = m
            if effectiveWriteEmbeddings && !hasVecIndex {
                snapMatrix = em
            }
            didChange = true
        }

        guard didChange, let finalMeta = snapMeta else { return }
        if !scopeRemap.isEmpty {
            appState.syncPersonScopeLabels(scopeRemap)
        }
        if fallbackRemovedPersonScope {
            let validLabels = Set(finalMeta.people.map(\.displayLabel))
            appState.fallbackFromRemovedPersonScope(validLabels: validLabels)
        }
        publishMeta(finalMeta, appState: appState)
        let record = edit.map { FaceEditRecord(kind: $0, revision: catalogRevision, vault: appState.privacyVault.stateRevision) }
        enqueuePersist(dir: dir, meta: finalMeta, matrix: snapMatrix, writeEmbeddings: effectiveWriteEmbeddings && !hasVecIndex,
                       reportingTo: appState, edit: record, merge: merge, prior: prior, afterSave: afterSave)
    }

    func resetIncrementalTracking() {
        pendingUnmatchedIncrementalFaces = 0
        cancelPendingIncrementalPersistTimer()
    }

    private func cancelPendingIncrementalPersistTimer() {
        pendingIncrementalPersistTask?.cancel()
        pendingIncrementalPersistTask = nil
        pendingIncrementalPersistCount = 0
        pendingIncrementalPersistNeedsEmbs = false
        pendingIncrementalPersistDir = nil
    }

    /// Coalesces frequent incremental single-item persistence so rapid multi-photo imports do not
    /// rewrite the entire `embs.bin` matrix on every individual photo.
    private func scheduleDebouncedIncrementalPersist(dir: URL, writeEmbeddings: Bool) {
        pendingIncrementalPersistDir = dir
        pendingIncrementalPersistCount += 1
        if writeEmbeddings {
            pendingIncrementalPersistNeedsEmbs = true
        }
        if pendingIncrementalPersistCount >= Self.incrementalPersistBatchSize {
            flushPendingIncrementalPersistence(sync: false)
            return
        }
        pendingIncrementalPersistTask?.cancel()
        let debounceNs = Self.incrementalPersistDebounceNs
        pendingIncrementalPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: debounceNs)
            guard !Task.isCancelled, let self else { return }
            self.flushPendingIncrementalPersistence(sync: false)
        }
    }

    func flushPendingIncrementalPersistence(sync: Bool = false) {
        guard pendingIncrementalPersistCount > 0, let targetDir = pendingIncrementalPersistDir else {
            cancelPendingIncrementalPersistTimer()
            return
        }
        let needsEmbs = pendingIncrementalPersistNeedsEmbs
        cancelPendingIncrementalPersistTimer()

        let snap: (meta: FaceIndexMeta, matrix: [Float])? = lock.withLock {
            guard self.cacheDir == targetDir, let m = self.meta else { return nil }
            return (m, needsEmbs ? self.embsMatrix : [])
        }
        guard let snap else { return }

        if sync {
            persistQueue.sync {
                do {
                    if needsEmbs {
                        try Self.writeFullToDisk(dir: targetDir, meta: snap.meta, matrix: snap.matrix)
                    } else {
                        try Self.writeMetaOnlyToDisk(dir: targetDir, meta: snap.meta)
                    }
                } catch {
                    fputs("[FaceRecognitionEngine] sync flush failed: \(error.localizedDescription)\n", stderr)
                }
            }
        } else {
            enqueuePersist(dir: targetDir, meta: snap.meta, matrix: snap.matrix, writeEmbeddings: needsEmbs)
        }
    }

    /// Removes orphaned `face_crops/<row>.jpg` thumbnails left behind after row compaction or deletion.
    private func enqueuePersist(dir: URL, meta: FaceIndexMeta, matrix: [Float], writeEmbeddings: Bool,
                                reportingTo state: AppState? = nil, edit: FaceEditRecord? = nil, merge: FaceMergeSnapshot? = nil,
                                prior: FaceIndexMeta? = nil,
                                afterSave: (@MainActor @Sendable (AppState) -> Void)? = nil) {
        let generation = cacheGeneration
        persistQueue.async { [weak self, weak state] in
            do {
                if writeEmbeddings {
                    try Self.writeFullToDisk(dir: dir, meta: meta, matrix: matrix)
                } else {
                    try Self.writeMetaOnlyToDisk(dir: dir, meta: meta)
                }
                if let edit, let prior {
                    try FaceManualArchive(meta).save(dir)
                    let history = try FaceCorrectionLog.record(dir: dir, old: prior, new: meta, edit: edit)
                    Task { @MainActor [weak self, weak state] in
                        guard let self, let state, self.cacheGeneration == generation,
                              state.privacyVault.stateRevision == edit.vault else { return }
                        self.correctionLog = history
                        self.didSaveFaceEdit(edit, merge: merge, appState: state)
                        if self.catalogRevision == edit.revision { afterSave?(state) }
                    }
                }
            } catch {
                let reason = error.localizedDescription
                fputs("[FaceRecognitionEngine] persist failed: \(reason)\n", stderr)
                Task { @MainActor [weak self, weak state] in
                    guard let self, let state, self.cacheGeneration == generation else { return }
                    state.showToast(TroveL10n.f("people.save.error", fallback: "人物更改未能保存到磁盘。%@", reason), severity: .warning)
                }
            }
        }
    }

    func publishMeta(_ m: FaceIndexMeta, appState: AppState?, incrementalItemID: String? = nil,
                     assignmentsChanged: Bool = true) {
        undoableMerge = nil
        catalogRevision &+= 1
        people = m.people.sorted {
            if $0.n != $1.n { return $0.n > $1.n }
            return $0.seq < $1.seq
        }
        var activeFaces = 0
        var ignored = 0
        for f in m.faces {
            if f.ignored ?? false { ignored += 1 } else { activeFaces += 1 }
        }
        totalFaces = activeFaces
        ignoredFacesCount = ignored
        imagesWithFace = m.assign.values.filter { !$0.isEmpty }.count
        scannedItemsCount = m.items.count
        lastScannedAt = m.updatedAt > 0 ? m.updatedAt : nil
        activeModelId = m.modelId
        clusterThreshold = m.clusterThreshold
        minQuality = m.minQuality
        isLoaded = true

        // Offload merge-suggestion similarity computation off @MainActor so UI never stalls.
        mergeSuggestionGeneration &+= 1
        let gen = mergeSuggestionGeneration
        let (em, vh) = lock.withLock { (embsMatrix, faceVecIndex) }
        mergeSuggestionTask?.cancel()
        mergeSuggestionTask = Task { @MainActor [weak self, weak appState] in
            if incrementalItemID != nil {
                do {
                    try await Task.sleep(nanoseconds: Self.incrementalPersistDebounceNs)
                    try await TroveBackgroundScheduler.shared.waitForComputeSlot(kind: .silentIncremental)
                } catch { return }
            }
            let computed = await Task.detached(priority: .background) { () -> [FaceMergeSuggestion] in
                if let vh {
                    return FaceClustering.computeMergeSuggestions(meta: m, vecIndex: vh)
                }
                return FaceClustering.computeMergeSuggestions(meta: m, embs: em)
            }.value
            guard !Task.isCancelled, let self, self.mergeSuggestionGeneration == gen else { return }
            if let appState {
                let visiblePersonIds = appState.visiblePeopleCatalog.byID.keys
                self.mergeSuggestions = computed.filter {
                    visiblePersonIds.contains($0.pidA) && visiblePersonIds.contains($0.pidB)
                }
            } else {
                self.mergeSuggestions = computed
            }
        }

        if assignmentsChanged, let appState, let lib = appState.libHandle {
            let rawMap = FaceClustering.buildLibraryPeopleMap(meta: m, itemID: incrementalItemID)
            if let incrementalItemID {
                lib.updatePeopleMap(appState.isItemHiddenInLockedVault(itemId: incrementalItemID)
                    ? [incrementalItemID: []] : rawMap)
            } else {
                let locked = appState.privacyVault.hiddenFolderIds(folderTree: appState.folderTree,
                                                                  libraryKey: appState.currentVaultLibraryKey)
                lib.replacePeopleMap(locked.isEmpty ? rawMap : rawMap.filter { !appState.isItemHiddenInLockedVault(itemId: $0.key) })
            }
            if let qh = appState.queryHandle, let fDict = lib.queryFacetsDict(query: qh) {
                appState.currentFacets = QueryFacets(dict: fDict)
            }
            if case .person = appState.scope {
                appState.runQueryAndLayout()
            } else if appState.scope == .people {
                appState.objectWillChange.send()
            } else if appState.filters.peopleQuery != nil {
                appState.runQueryAndLayout()
            }
        }
    }

    func ensureCoverCrop(pid: String, dir: URL) {
        let p = lock.withLock { meta?.people.first { $0.id == pid } }
        guard let p else { return }
        let cropsDir = dir.appendingPathComponent("crops", isDirectory: true)
        _ = TrovePaths.ensureDirectory(cropsDir)
        let src = dir.appendingPathComponent("face_crops/\(p.cover).jpg")
        let dst = cropsDir.appendingPathComponent("\(pid).jpg")
        if let data = try? Data(contentsOf: src) {
            try? data.write(to: dst, options: .atomic)
            PersonAvatarCache.shared.invalidate(path: dst.path)
        }
    }


}
