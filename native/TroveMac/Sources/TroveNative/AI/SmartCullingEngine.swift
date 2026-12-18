import Accelerate
import Combine
import CoreGraphics
import Foundation
@preconcurrency import Vision

struct SmartCullingMetrics: Codable, Hashable, Sendable {
    let itemId: String
    let stamp: String
    let aestheticOverallScore: Float  // Vision raw overallScore (~ -1.0 ... 1.0)
    let aestheticNormalized: Float    // [0.0 ... 1.0]
    let isUtility: Bool               // Screenshots, documents, receipts, junk
    let sharpnessScore: Float         // Laplacian + gradient high-freq energy [0.0 ... 1.0]
    let isBlurry: Bool
    let hasFace: Bool
    let minEyeAspectRatio: Float?
    let isEyesClosed: Bool
    let compositeScore: Float         // Overall culling score [0.0 ... 1.0]
    let updatedAt: TimeInterval

    var alertBadges: [String] {
        var out: [String] = []
        if isEyesClosed { out.append("闭眼") }
        if isBlurry { out.append("模糊") }
        if isUtility { out.append("截图/实用图") }
        return out
    }

    /// Maps Smart Culling metrics onto the v0.9.5 `asset_quality.batch_upsert` bridge DTO.
    var blurScoreNormalized: Float {
        let raw = 1.0 - sharpnessScore
        return max(0.0, min(1.0, (raw * 1000).rounded() / 1000))
    }

    func toAssetQualityInput() -> AssetQualityUpsertInput {
        AssetQualityUpsertInput(
            assetId: itemId,
            aestheticScore: aestheticNormalized,
            isUtility: isUtility,
            blurScore: blurScoreNormalized,
            eyesClosed: isEyesClosed,
            sharpScore: sharpnessScore
        )
    }
}

struct SmartBurstGroup: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let itemIds: [String]
    let bestItemId: String
    let startTimestampSec: Double
    let endTimestampSec: Double
    let averageSimilarity: Float
    let blurryItemIds: [String]
    let closedEyeItemIds: [String]
}

enum SmartCullingFilterBucket: String, CaseIterable, Identifiable, Sendable {
    case bestShots
    case blurry
    case closedEyes
    case utility

    var id: String { rawValue }

    var label: String {
        switch self {
        case .bestShots: return TroveL10n.t("aistudio.cull.best_shots", fallback: "连拍最佳帧")
        case .blurry: return TroveL10n.t("aistudio.cull.blur", fallback: "模糊预警")
        case .closedEyes: return TroveL10n.t("aistudio.cull.eyes_closed", fallback: "闭眼预警")
        case .utility: return TroveL10n.t("aistudio.cull.utility", fallback: "截图 / 实用图")
        }
    }
}

private struct SmartCullingCacheDoc: Codable, Sendable {
    var version: Int = 1
    var items: [String: SmartCullingMetrics]
    var bursts: [SmartBurstGroup]
    var updatedAt: TimeInterval
}

/// Zero-download (0 MB weights) AI Smart Culling Engine powered by Apple Vision
/// (macOS 15+ `CalculateImageAestheticsScoresRequest` + Rev 3 Face Eye-Aspect-Ratio blink detection,
/// with calibrated sharpness + EAR fallback on macOS 13–14) and Accelerate Laplacian/high-frequency
/// blur scoring + burst group Best Shot selection.
@MainActor
final class SmartCullingEngine: ObservableObject {
    static let shared = SmartCullingEngine()

    /// True on macOS 15+ where Apple Vision's native `CalculateImageAestheticsScoresRequest` is available.
    nonisolated static var supportsNativeAesthetics: Bool {
        if #available(macOS 15.0, *) {
            return true
        }
        return false
    }

    @Published private(set) var metricsByItemId: [String: SmartCullingMetrics] = [:]
    @Published private(set) var burstGroups: [SmartBurstGroup] = []
    @Published private(set) var isAnalyzing: Bool = false
    @Published private(set) var progress: Double = 0.0
    @Published private(set) var processedCount: Int = 0
    @Published private(set) var totalCandidates: Int = 0
    @Published private(set) var truncatedCandidateCount: Int = 0
    @Published private(set) var lastAnalyzedAt: TimeInterval? = nil

    private static let burstWindowKey = "trove.smartCulling.burstWindowSeconds"
    private static let blurThresholdKey = "trove.smartCulling.blurThreshold"
    private static let closedEyeEARKey = "trove.smartCulling.closedEyeEARThreshold"
    private static let minQualityKey = "trove.smartCulling.minQuality"

    @Published var burstWindowSeconds: Double = 5.0 {
        didSet { UserDefaults.standard.set(burstWindowSeconds, forKey: Self.burstWindowKey) }
    }
    @Published var blurThreshold: Float = 0.23 {
        didSet { UserDefaults.standard.set(Double(blurThreshold), forKey: Self.blurThresholdKey) }
    }
    @Published var closedEyeEARThreshold: Float = 0.165 {
        didSet { UserDefaults.standard.set(Double(closedEyeEARThreshold), forKey: Self.closedEyeEARKey) }
    }
    @Published var minQuality: Float = 0.45 {
        didSet { UserDefaults.standard.set(Double(minQuality), forKey: Self.minQualityKey) }
    }

    private init() {
        let ud = UserDefaults.standard
        if ud.object(forKey: Self.burstWindowKey) != nil {
            let v = ud.double(forKey: Self.burstWindowKey)
            if v.isFinite && v >= 0.5 && v <= 60.0 { burstWindowSeconds = v }
        }
        if ud.object(forKey: Self.blurThresholdKey) != nil {
            let v = Float(ud.double(forKey: Self.blurThresholdKey))
            if v.isFinite && v >= 0.05 && v <= 0.90 { blurThreshold = v }
        }
        if ud.object(forKey: Self.closedEyeEARKey) != nil {
            let v = Float(ud.double(forKey: Self.closedEyeEARKey))
            if v.isFinite && v >= 0.05 && v <= 0.40 { closedEyeEARThreshold = v }
        }
        if ud.object(forKey: Self.minQualityKey) != nil {
            let v = Float(ud.double(forKey: Self.minQualityKey))
            if v.isFinite && v >= 0.0 && v <= 1.0 { minQuality = v }
        }
    }

    private let lock = NSLock()
    private var loadedLibraryPath: String = ""
    private var cacheFileURL: URL?
    private var analyzeTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var isCacheLoadedForCurrentLibrary: Bool = false

    nonisolated static let supportedImageExts: Set<String> = [
        "jpg", "jpeg", "png", "webp", "bmp", "tif", "tiff", "avif", "heic", "heif",
        "dng", "cr2", "cr3", "nef", "nrw", "arw", "raf", "orf", "rw2", "pef", "srw",
    ]

    var analyzedCount: Int { metricsByItemId.count }
    var blurryCount: Int { metricsByItemId.values.filter(\.isBlurry).count }
    var closedEyesCount: Int { metricsByItemId.values.filter(\.isEyesClosed).count }
    var utilityCount: Int { metricsByItemId.values.filter(\.isUtility).count }
    var bestShotIds: [String] { burstGroups.map(\.bestItemId) }

    nonisolated static func cacheDirectory(for libraryURL: URL) -> URL {
        let key = TrovePaths.libraryKey(for: libraryURL)
        return TrovePaths.ensureDirectory(
            TrovePaths.stateRoot()
                .appendingPathComponent("smart_culling", isDirectory: true)
                .appendingPathComponent(key, isDirectory: true)
        )
    }

    func ensureLoaded(for libraryPath: String) {
        let clean = libraryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean == loadedLibraryPath && (clean.isEmpty || cacheFileURL != nil) {
            return
        }
        loadForLibrary(clean.isEmpty ? nil : URL(fileURLWithPath: clean))
    }

    func loadForLibrary(_ libraryURL: URL?) {
        generation &+= 1
        analyzeTask?.cancel()
        analyzeTask = nil
        isAnalyzing = false
        progress = 0
        processedCount = 0
        totalCandidates = 0
        truncatedCandidateCount = 0
        TroveBackgroundScheduler.shared.finishTask(id: "ai.smart.culling")

        guard let libraryURL else {
            loadedLibraryPath = ""
            cacheFileURL = nil
            isCacheLoadedForCurrentLibrary = false
            metricsByItemId = [:]
            burstGroups = []
            lastAnalyzedAt = nil
            return
        }

        let path = libraryURL.path
        loadedLibraryPath = path
        let fileURL = Self.cacheDirectory(for: libraryURL).appendingPathComponent("culling_v1.json")
        cacheFileURL = fileURL
        isCacheLoadedForCurrentLibrary = false
        let gen = generation

        Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .utility) { () -> SmartCullingCacheDoc? in
                guard let data = try? Data(contentsOf: fileURL) else { return nil }
                return try? JSONDecoder().decode(SmartCullingCacheDoc.self, from: data)
            }.value
            guard let self, self.generation == gen, self.cacheFileURL == fileURL else { return }
            if let loaded {
                // Merge any metrics computed before disk load finished so single-item analyses are preserved.
                var merged = loaded.items
                for (k, v) in self.metricsByItemId {
                    merged[k] = v
                }
                self.metricsByItemId = merged
                self.burstGroups = loaded.bursts
                self.lastAnalyzedAt = max(loaded.updatedAt, self.lastAnalyzedAt ?? 0)
            }
            self.isCacheLoadedForCurrentLibrary = true
        }
    }

    func metrics(for itemId: String) -> SmartCullingMetrics? {
        metricsByItemId[itemId]
    }

    func isBestShot(_ itemId: String) -> Bool {
        burstGroups.contains { $0.bestItemId == itemId }
    }

    /// Persists quality metrics into SQLite `asset_quality` (+ sparse RAM `#78 bit 7` index) in bounded chunks.
    /// Silently no-ops on Eagle Legacy or read-only libraries.
    @discardableResult
    nonisolated static func persistQualityBatchToSQLite(
        _ metrics: [SmartCullingMetrics],
        lib: TroveLibraryHandle,
        isSQLiteLibrary: Bool
    ) -> Int {
        guard isSQLiteLibrary, lib.isWritable, !metrics.isEmpty else { return 0 }
        let chunkSize = 256
        var totalUpserted = 0
        var offset = 0
        while offset < metrics.count {
            let end = min(metrics.count, offset + chunkSize)
            let batch = metrics[offset..<end].map { $0.toAssetQualityInput() }
            if let n = lib.batchUpsertAssetQuality(batch) {
                totalUpserted += n
            }
            offset = end
        }
        return totalUpserted
    }

    /// Backfills all cached quality metrics for the currently open library into SQLite `asset_quality`.
    func syncCachedMetricsToLibrary(appState: AppState) {
        guard let lib = appState.libHandle,
              appState.libraryKind != .eagleLegacy,
              lib.isWritable,
              !metricsByItemId.isEmpty
        else { return }
        let snapshot = Array(metricsByItemId.values)
        Task.detached(priority: .utility) {
            _ = Self.persistQualityBatchToSQLite(snapshot, lib: lib, isSQLiteLibrary: true)
        }
    }

    func diskUsageBytes() -> Int64 {
        guard let dir = cacheFileURL?.deletingLastPathComponent() else { return 0 }
        return AIModelManager.directorySize(dir)
    }

    func clearCache() {
        generation &+= 1
        analyzeTask?.cancel()
        analyzeTask = nil
        isAnalyzing = false
        progress = 0
        processedCount = 0
        totalCandidates = 0
        truncatedCandidateCount = 0
        TroveBackgroundScheduler.shared.finishTask(id: "ai.smart.culling")
        if let fileURL = cacheFileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
        metricsByItemId = [:]
        burstGroups = []
        lastAnalyzedAt = nil
        isCacheLoadedForCurrentLibrary = true
    }

    func cancelAnalysis() {
        analyzeTask?.cancel()
        analyzeTask = nil
    }

    /// Evaluates a single image immediately (e.g. from Inspector) and persists to the library's culling cache.
    @discardableResult
    func analyzeSingleItem(itemIdx: UInt32, appState: AppState) async -> SmartCullingMetrics? {
        guard let lib = appState.libHandle else { return nil }
        guard appState.isAIIndexingAllowed(itemIdx: itemIdx) else {
            appState.showToast("该素材受隐私规则保护，未执行 AI 审片分析", severity: .warning)
            return nil
        }
        guard let brief = lib.itemBrief(itemIdx: itemIdx),
              Self.supportedImageExts.contains(brief.ext.lowercased()),
              let path = AICoreMLSupport.preferredLocalAssetPath(
                  primary: lib.originalPath(itemIdx: itemIdx),
                  fallback: lib.thumbPath(itemIdx: itemIdx),
                  skipDataless: true
              )
        else { return nil }

        ensureLoaded(for: appState.libraryPath)
        let capturedGen = generation
        let mtime = lib.itemMediaInfo(itemIdx: itemIdx)?.mtimeNs ?? (brief.mtime ?? 0)
        let stamp = "\(mtime):\(brief.size ?? 0)"
        let blurTh = blurThreshold
        let earTh = closedEyeEARThreshold
        let targetFile = cacheFileURL
        let isSQLiteLib = (appState.libraryKind != .eagleLegacy)
        let isVault = VaultCacheGate.shared.isVaultAsset(
            itemIdx: itemIdx,
            itemId: brief.id,
            lib: lib,
            libraryPath: appState.libraryPath
        )

        let outcome = await Task.detached(priority: .userInitiated) { () -> (metrics: SmartCullingMetrics, focal: VisualFocalPoint?)? in
            await Self.evaluateImageWithFocal(
                itemId: brief.id,
                stamp: stamp,
                imagePath: path,
                blurThreshold: blurTh,
                earThreshold: earTh,
                computeFocal: isSQLiteLib && lib.isWritable && !isVault
            )
        }.value

        guard let result = outcome?.metrics, appState.libHandle === lib, generation == capturedGen else { return nil }
        metricsByItemId[brief.id] = result
        lastAnalyzedAt = Date().timeIntervalSince1970
        if isSQLiteLib && lib.isWritable {
            let metricToSync = result
            let computedFocal = outcome?.focal
            let itemId = brief.id
            Task { @MainActor [weak appState] in
                let updatedFocal = await Task.detached(priority: .utility) { () -> Bool in
                    _ = Self.persistQualityBatchToSQLite([metricToSync], lib: lib, isSQLiteLibrary: true)
                    guard let focal = computedFocal,
                          !isVault,
                          !VisionIntelligence.existingFocalItemIds(lib: lib).contains(itemId)
                    else { return false }
                    return VisionIntelligence.persistFocalPoint(itemId: itemId, focal: focal, lib: lib)
                }.value
                if updatedFocal, appState?.libHandle === lib {
                    appState?.recomputeLayoutOnly(animateTransition: false)
                }
            }
        }
        if let targetFile, isCacheLoadedForCurrentLibrary {
            let doc = SmartCullingCacheDoc(
                version: 1,
                items: metricsByItemId,
                bursts: burstGroups,
                updatedAt: lastAnalyzedAt ?? Date().timeIntervalSince1970
            )
            Task.detached(priority: .utility) {
                if let data = try? JSONEncoder().encode(doc) {
                    try? data.write(to: targetFile, options: .atomic)
                }
            }
        } else if let targetFile {
            // Merge with existing on-disk cache instead of clobbering it with 1 entry before `ensureLoaded` completes.
            let singleItem = result
            let nowTs = lastAnalyzedAt ?? Date().timeIntervalSince1970
            Task.detached(priority: .utility) {
                var mergedItems: [String: SmartCullingMetrics] = [:]
                var existingBursts: [SmartBurstGroup] = []
                if let existingData = try? Data(contentsOf: targetFile),
                   let existingDoc = try? JSONDecoder().decode(SmartCullingCacheDoc.self, from: existingData)
                {
                    mergedItems = existingDoc.items
                    existingBursts = existingDoc.bursts
                }
                mergedItems[singleItem.itemId] = singleItem
                let doc = SmartCullingCacheDoc(
                    version: 1,
                    items: mergedItems,
                    bursts: existingBursts,
                    updatedAt: nowTs
                )
                if let data = try? JSONEncoder().encode(doc) {
                    try? data.write(to: targetFile, options: .atomic)
                }
            }
        }
        return result
    }

    // MARK: - Single-Image Zero-Download Scoring Pipeline

    nonisolated static func evaluateImage(
        itemId: String,
        stamp: String,
        imagePath: String,
        blurThreshold: Float = 0.23,
        earThreshold: Float = 0.165
    ) async -> SmartCullingMetrics? {
        await evaluateImageWithFocal(
            itemId: itemId,
            stamp: stamp,
            imagePath: imagePath,
            blurThreshold: blurThreshold,
            earThreshold: earThreshold,
            computeFocal: false
        )?.metrics
    }

    nonisolated static func evaluateImageWithFocal(
        itemId: String,
        stamp: String,
        imagePath: String,
        blurThreshold: Float = 0.23,
        earThreshold: Float = 0.165,
        computeFocal: Bool = true
    ) async -> (metrics: SmartCullingMetrics, focal: VisualFocalPoint?)? {
        guard let cg = AICoreMLSupport.loadCGImage(path: imagePath, maxSide: 1024) else { return nil }

        // 1. Native macOS 15+ Apple Vision Aesthetics & Utility Classifier (0 MB weights).
        // On macOS 13–14, skip gracefully and re-weight sharpness + eye EAR in step 4.
        var overallScore: Float = 0.0
        var isUtility = false
        if #available(macOS 15.0, *) {
            do {
                let aesReq = CalculateImageAestheticsScoresRequest()
                let obs = try await aesReq.perform(on: cg)
                overallScore = obs.overallScore
                isUtility = obs.isUtility
            } catch {
                // Non-fatal fallback: keep neutral aesthetics score and still compute blur + blink.
            }
        }
        let aestheticNorm = max(0.0, min(1.0, (overallScore + 1.0) * 0.5))

        // 2. Apple Vision Rev 3 Face Landmarks -> Eye Aspect Ratio (EAR) Blink Detection
        let eyeEval = detectFaceEyesSync(cgImage: cg, earThreshold: earThreshold)

        // 3. Accelerate High-Frequency Laplacian + Tenengrad Sharpness Scoring (focus-weighted on faces if present)
        let sharpness = computeSharpnessScoreSync(cgImage: cg, focusRects: eyeEval.faceNormRects)
        let isBlurry = sharpness < blurThreshold

        // 3b. P0-09 Attention-Based Saliency focal point (reuses already-decoded CGImage & face rects)
        let focal: VisualFocalPoint? = computeFocal
            ? VisionIntelligence.computeAttentionFocalPointSync(cgImage: cg, faceNormRects: eyeEval.faceNormRects)
            : nil

        // 4. Composite Culling Score
        let eyeFactor: Float = {
            if !eyeEval.hasFace { return 0.75 }
            if eyeEval.isEyesClosed { return 0.05 }
            if let ear = eyeEval.minEAR {
                return min(1.0, max(0.4, (ear - 0.14) / 0.18))
            }
            return 0.85
        }()
        var composite: Float
        if #available(macOS 15.0, *) {
            // Preserve exact macOS 15+ composite calibration (0.48 aesthetics + 0.37 sharpness + 0.15 eyeFactor).
            composite = 0.48 * aestheticNorm + 0.37 * sharpness + 0.15 * eyeFactor
        } else {
            // macOS 13–14 fallback: re-normalize sharpness & eye EAR weights (0.37/0.52 ≈ 0.71, 0.15/0.52 ≈ 0.29)
            // so burst Best Shot selection stays well-calibrated without native Vision Aesthetics.
            composite = 0.71 * sharpness + 0.29 * eyeFactor
        }
        if eyeEval.isEyesClosed { composite -= 0.32 }
        if isBlurry { composite -= 0.22 }
        if isUtility { composite -= 0.20 }
        composite = max(0.0, min(1.0, composite))

        let metrics = SmartCullingMetrics(
            itemId: itemId,
            stamp: stamp,
            aestheticOverallScore: (overallScore * 1000).rounded() / 1000,
            aestheticNormalized: (aestheticNorm * 1000).rounded() / 1000,
            isUtility: isUtility,
            sharpnessScore: (sharpness * 1000).rounded() / 1000,
            isBlurry: isBlurry,
            hasFace: eyeEval.hasFace,
            minEyeAspectRatio: eyeEval.minEAR.map { ($0 * 1000).rounded() / 1000 },
            isEyesClosed: eyeEval.isEyesClosed,
            compositeScore: (composite * 1000).rounded() / 1000,
            updatedAt: Date().timeIntervalSince1970
        )
        return (metrics, focal)
    }

    private struct FaceEyeEvaluation: Sendable {
        let hasFace: Bool
        let minEAR: Float?
        let isEyesClosed: Bool
        let faceNormRects: [CGRect] // Vision bottom-left normalized rects
    }

    nonisolated private static func detectFaceEyesSync(cgImage: CGImage, earThreshold: Float) -> FaceEyeEvaluation {
        let lmReq = VNDetectFaceLandmarksRequest()
        lmReq.revision = VNDetectFaceLandmarksRequestRevision3
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([lmReq])
        } catch {
            return FaceEyeEvaluation(hasFace: false, minEAR: nil, isEyesClosed: false, faceNormRects: [])
        }
        guard let obsList = lmReq.results, !obsList.isEmpty else {
            return FaceEyeEvaluation(hasFace: false, minEAR: nil, isEyesClosed: false, faceNormRects: [])
        }

        let imgSize = CGSize(width: cgImage.width, height: cgImage.height)
        var faceRects: [CGRect] = []
        var minEAR: Float? = nil
        var anyClosed = false

        for obs in obsList {
            // Skip tiny distant background faces (< 4% of image width) for blink alarms.
            guard obs.boundingBox.width >= 0.04, obs.boundingBox.height >= 0.04 else { continue }
            faceRects.append(obs.boundingBox)

            // Steep side profiles cannot reliably estimate both eyes' EAR.
            let yawAbs = abs(obs.yaw?.floatValue ?? 0)
            guard yawAbs < 0.62, let lm = obs.landmarks else { continue }

            let leftEAR = computeEyeAspectRatio(region: lm.leftEye, imageSize: imgSize)
            let rightEAR = computeEyeAspectRatio(region: lm.rightEye, imageSize: imgSize)
            let validEARs = [leftEAR, rightEAR].compactMap { $0 }
            guard !validEARs.isEmpty else { continue }

            let faceMinEAR = validEARs.min()!
            let faceAvgEAR = validEARs.reduce(0, +) / Float(validEARs.count)
            if let cur = minEAR {
                minEAR = min(cur, faceMinEAR)
            } else {
                minEAR = faceMinEAR
            }
            if faceAvgEAR < earThreshold || faceMinEAR < (earThreshold * 0.85) {
                anyClosed = true
            }
        }

        return FaceEyeEvaluation(
            hasFace: !faceRects.isEmpty,
            minEAR: minEAR,
            isEyesClosed: anyClosed,
            faceNormRects: faceRects
        )
    }

    /// Computes rotation-invariant Eye Aspect Ratio (height / width) by projecting the Vision eye
    /// contour onto the principal axis between its left-most and right-most corner points.
    nonisolated private static func computeEyeAspectRatio(region: VNFaceLandmarkRegion2D?, imageSize: CGSize) -> Float? {
        guard let region, region.pointCount >= 4 else { return nil }
        let pts = region.pointsInImage(imageSize: imageSize)
        guard let pMinX = pts.min(by: { $0.x < $1.x }),
              let pMaxX = pts.max(by: { $0.x < $1.x })
        else { return nil }

        let dx = Double(pMaxX.x - pMinX.x)
        let dy = Double(pMaxX.y - pMinX.y)
        let width = hypot(dx, dy)
        guard width > 2.5 else { return nil }

        // Unit normal perpendicular to eye horizontal axis
        let nx = -dy / width
        let ny = dx / width
        var minProj = Double.greatestFiniteMagnitude
        var maxProj = -Double.greatestFiniteMagnitude
        for p in pts {
            let rx = Double(p.x - pMinX.x)
            let ry = Double(p.y - pMinX.y)
            let proj = rx * nx + ry * ny
            if proj < minProj { minProj = proj }
            if proj > maxProj { maxProj = proj }
        }
        let height = max(0.0, maxProj - minProj)
        return Float(height / width)
    }

    /// Computes sharpness score `[0...1]` via Laplacian variance + high-frequency gradient energy
    /// using Accelerate `vDSP` on an <= 1024 px luminance buffer.
    nonisolated private static func computeSharpnessScoreSync(cgImage: CGImage, focusRects: [CGRect]) -> Float {
        let maxDim = 1024
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW >= 16, srcH >= 16 else { return 0.5 }
        let scale = min(1.0, Double(maxDim) / Double(max(srcW, srcH)))
        let w = max(16, Int((Double(srcW) * scale).rounded()))
        let h = max(16, Int((Double(srcH) * scale).rounded()))

        var gray = [UInt8](repeating: 0, count: w * h)
        let cs = CGColorSpaceCreateDeviceGray()
        let ok: Bool = gray.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w,
                      space: cs,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  )
            else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return 0.5 }

        var lum = [Float](repeating: 0, count: w * h)
        vDSP_vfltu8(gray, 1, &lum, 1, vDSP_Length(w * h))
        var inv255: Float = 1.0 / 255.0
        vDSP_vsmul(lum, 1, &inv255, &lum, 1, vDSP_Length(w * h))

        // Focus region: union of detected faces if available, otherwise central 70% frame.
        let x0: Int
        let x1: Int
        let y0: Int
        let y1: Int
        if let firstFace = focusRects.first {
            var u = firstFace
            for r in focusRects.dropFirst() { u = u.union(r) }
            // Vision rects are bottom-left origin; convert to top-left pixel rows.
            x0 = max(1, min(w - 2, Int(floor(u.minX * CGFloat(w)))))
            x1 = max(x0 + 2, min(w - 1, Int(ceil(u.maxX * CGFloat(w)))))
            y0 = max(1, min(h - 2, Int(floor((1.0 - u.maxY) * CGFloat(h)))))
            y1 = max(y0 + 2, min(h - 1, Int(ceil((1.0 - u.minY) * CGFloat(h)))))
        } else {
            x0 = max(1, Int(Double(w) * 0.15))
            x1 = min(w - 1, Int(Double(w) * 0.85))
            y0 = max(1, Int(Double(h) * 0.15))
            y1 = min(h - 1, Int(Double(h) * 0.85))
        }

        let roiW = x1 - x0
        let roiH = y1 - y0
        guard roiW >= 4, roiH >= 4 else { return 0.5 }

        var lapBuf = [Float](repeating: 0, count: roiW * roiH)
        var gradSqSum: Double = 0
        var outIdx = 0
        for y in y0..<y1 {
            let rowUp = (y - 1) * w
            let rowCur = y * w
            let rowDn = (y + 1) * w
            for x in x0..<x1 {
                let c = lum[rowCur + x]
                let up = lum[rowUp + x]
                let dn = lum[rowDn + x]
                let lf = lum[rowCur + x - 1]
                let rt = lum[rowCur + x + 1]
                let lap = (up + dn + lf + rt) - 4.0 * c
                lapBuf[outIdx] = lap
                outIdx += 1
                let gx = rt - lf
                let gy = dn - up
                gradSqSum += Double(gx * gx + gy * gy)
            }
        }

        var meanLap: Float = 0
        var meanSqLap: Float = 0
        vDSP_meanv(lapBuf, 1, &meanLap, vDSP_Length(lapBuf.count))
        vDSP_measqv(lapBuf, 1, &meanSqLap, vDSP_Length(lapBuf.count))
        let lapVar = max(0.0, Double(meanSqLap - meanLap * meanLap))
        let gradEnergy = gradSqSum / Double(max(1, lapBuf.count))

        // Combined high-frequency energy mapped smoothly into [0..1]
        let combined = lapVar * 420.0 + gradEnergy * 110.0
        let score = log1p(combined) / log1p(18.0)
        return Float(max(0.0, min(1.0, score)))
    }

    // MARK: - Batch Library / View Analysis + Burst Best Shot Detection

    func analyzeLibrary(appState: AppState, allLibrary: Bool = false, limit: Int = 600) {
        guard !isAnalyzing, let lib = appState.libHandle else { return }
        ensureLoaded(for: appState.libraryPath)
        let qh = appState.queryHandle
        if !allLibrary && qh == nil { return }

        generation &+= 1
        let gen = generation
        let saveURL = cacheFileURL
        let existingMetrics = metricsByItemId
        let restrictedAIFolders = appState.restrictedAIFolderIds()
        let isSQLiteLib = (appState.libraryKind != .eagleLegacy)
        let libPathSnap = appState.libraryPath
        let blurTh = blurThreshold
        let earTh = closedEyeEARThreshold
        let burstWin = burstWindowSeconds
        let semReader = appState.semanticEngine.vectorReadSnapshot()
        let fpStore = appState.vision.featurePrintStoreHandle()

        isAnalyzing = true
        progress = 0
        processedCount = 0
        totalCandidates = 0
        truncatedCandidateCount = 0

        let taskId = "ai.smart.culling"
        let scheduler = TroveBackgroundScheduler.shared
        scheduler.registerTask(
            id: taskId,
            kind: .smartCulling,
            title: TroveL10n.t("aistudio.sched.opt_cull", fallback: "AI 辅助审片"),
            detail: TroveL10n.t("ai.task.cull_detail", fallback: "正在评估美学、清晰度与闭眼状态…"),
            total: 0
        ) { [weak self] in
            self?.cancelAnalysis()
        }

        struct CandidateItem: Sendable {
            let id: String
            let path: String
            let stamp: String
            let timestampSec: Double
            let aspectRatio: Float
        }

        analyzeTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }

            let worker = Task.detached(priority: .utility) { () -> ([String: SmartCullingMetrics], [SmartBurstGroup], Int, Int, Int, Int, Bool) in
                let canPersistFocals = isSQLiteLib && lib.isWritable
                let existingFocals = canPersistFocals ? VisionIntelligence.existingFocalItemIds(lib: lib) : []
                var candidates: [CandidateItem] = []
                var eligibleTotal = 0
                var skippedPrivacy = 0

                func collectItem(idx: UInt32, cap: Int) {
                    guard let brief = lib.itemBrief(itemIdx: idx), brief.isDeleted != true else { return }
                    guard Self.supportedImageExts.contains(brief.ext.lowercased()) else { return }
                    guard AppState.isAIIndexingAllowed(brief: brief, restrictedAIFolderIds: restrictedAIFolders),
                          !VaultCacheGate.shared.isVaultAsset(itemIdx: idx, itemId: brief.id, lib: lib, libraryPath: libPathSnap)
                    else {
                        skippedPrivacy += 1
                        return
                    }
                    guard !brief.id.isEmpty,
                          let path = AICoreMLSupport.preferredLocalAssetPath(
                              primary: lib.originalPath(itemIdx: idx),
                              fallback: lib.thumbPath(itemIdx: idx),
                              skipDataless: true
                          )
                    else { return }
                    eligibleTotal += 1
                    if limit > 0 && candidates.count >= cap {
                        return
                    }
                    // Prefer EXIF capture timestamp (`taken_at_ms`) for true camera burst clustering,
                    // falling back to library birth/modification time when EXIF capture time is absent.
                    let exifTakenAtMs = lib.itemExif(itemIdx: idx)?.takenAtMs
                    let rawTime: Int64 = {
                        if let taken = exifTakenAtMs, taken > 0 {
                            return taken
                        }
                        return brief.btime ?? brief.mtime ?? 0
                    }()
                    // Normalize ms/ns epoch timestamps into seconds.
                    let tsSec: Double = {
                        if rawTime > 1_000_000_000_000_000 { return Double(rawTime) / 1_000_000_000.0 }
                        if rawTime > 1_000_000_000_000 { return Double(rawTime) / 1_000.0 }
                        return Double(rawTime)
                    }()
                    let w = Float(max(1.0, brief.width ?? 1))
                    let h = Float(max(1.0, brief.height ?? 1))
                    let stamp = VisionIntelligence.ocrItemStamp(lib: lib, itemIdx: idx, brief: brief)
                    candidates.append(CandidateItem(
                        id: brief.id,
                        path: path,
                        stamp: stamp,
                        timestampSec: tsSec,
                        aspectRatio: w / h
                    ))
                }

                if allLibrary {
                    let cap = limit > 0 ? min(limit, lib.itemCount) : lib.itemCount
                    for i in 0..<lib.itemCount {
                        if Task.isCancelled { break }
                        collectItem(idx: UInt32(i), cap: cap)
                    }
                } else if let qh {
                    let cap = limit > 0 ? min(limit, qh.total) : qh.total
                    for p in 0..<qh.total {
                        if Task.isCancelled { break }
                        if let idx = qh.itemIdx(at: p) {
                            collectItem(idx: idx, cap: cap)
                        }
                    }
                }
                let truncatedCount = max(0, eligibleTotal - candidates.count)

                var merged = existingMetrics
                var todo: [CandidateItem] = []
                for c in candidates {
                    if let old = merged[c.id], old.stamp == c.stamp {
                        continue
                    }
                    todo.append(c)
                }

                let total = candidates.count
                var done = total - todo.count
                let initialDone = done
                var newlyEvaluated = 0
                var focalsUpdated = 0
                var pendingSQLiteBatch: [SmartCullingMetrics] = []
                pendingSQLiteBatch.reserveCapacity(64)

                await MainActor.run { [weak self] in
                    guard let self, self.generation == gen else { return }
                    self.totalCandidates = total
                    self.processedCount = initialDone
                    self.progress = total > 0 ? Double(initialDone) / Double(total) : 1.0
                    TroveBackgroundScheduler.shared.updateTask(
                        id: taskId,
                        detail: TroveL10n.f("ai.task.item_progress", fallback: "%d / %d 项", initialDone, total),
                        processed: initialDone,
                        total: total,
                        progress: self.progress
                    )
                }

                await scheduler.runAdaptiveBatch(
                    items: todo,
                    baseConcurrency: 3,
                    kind: .smartCulling,
                    work: { item -> (metrics: SmartCullingMetrics, focal: VisualFocalPoint?)? in
                        let needFocal = canPersistFocals && !existingFocals.contains(item.id)
                        return await Self.evaluateImageWithFocal(
                            itemId: item.id,
                            stamp: item.stamp,
                            imagePath: item.path,
                            blurThreshold: blurTh,
                            earThreshold: earTh,
                            computeFocal: needFocal
                        )
                    },
                    onResult: { _, outcome in
                        if let outcome {
                            let m = outcome.metrics
                            merged[m.itemId] = m
                            newlyEvaluated += 1
                            if isSQLiteLib && lib.isWritable {
                                pendingSQLiteBatch.append(m)
                                if pendingSQLiteBatch.count >= 64 {
                                    _ = Self.persistQualityBatchToSQLite(pendingSQLiteBatch, lib: lib, isSQLiteLibrary: true)
                                    pendingSQLiteBatch.removeAll(keepingCapacity: true)
                                }
                                if let focal = outcome.focal,
                                   VisionIntelligence.persistFocalPoint(itemId: m.itemId, focal: focal, lib: lib)
                                {
                                    focalsUpdated += 1
                                }
                            }
                        }
                        done += 1

                        if done % 8 == 0 || done == total {
                            let dSnap = done
                            let prog = total > 0 ? Double(dSnap) / Double(total) : 1.0
                            await MainActor.run { [weak self] in
                                guard let self, self.generation == gen else { return }
                                self.processedCount = dSnap
                                self.progress = prog
                                TroveBackgroundScheduler.shared.updateTask(
                                    id: taskId,
                                    detail: TroveL10n.f("ai.task.item_progress", fallback: "%d / %d 项", dSnap, total),
                                    processed: dSnap,
                                    total: total,
                                    progress: prog
                                )
                            }
                        }
                    }
                )

                if isSQLiteLib && lib.isWritable {
                    if !pendingSQLiteBatch.isEmpty {
                        _ = Self.persistQualityBatchToSQLite(pendingSQLiteBatch, lib: lib, isSQLiteLibrary: true)
                        pendingSQLiteBatch.removeAll(keepingCapacity: false)
                    } else if newlyEvaluated == 0 && !candidates.isEmpty {
                        // Backfill previously cached JSON-only metrics into SQLite `asset_quality` on re-run.
                        let reused = candidates.compactMap { merged[$0.id] }
                        _ = Self.persistQualityBatchToSQLite(reused, lib: lib, isSQLiteLibrary: true)
                    }
                }

                // Detect Burst Groups & Best Shots across analyzed candidates.
                // Fetch SigLIP 2 & FeaturePrint vectors strictly for `candidates` from Rust mmap `VecIndex`
                // so burst clustering stays O(|candidates| * dim) with zero multi-GB RAM bloat.
                let candidateIds = candidates.map(\.id)
                let semSnap = semReader.vectorMatrix(for: candidateIds)
                let fpSnap = fpStore.vectorMatrix(for: candidateIds)
                let bursts = Self.detectBurstGroups(
                    candidates: candidates.map { ($0.id, $0.timestampSec, $0.aspectRatio) },
                    metrics: merged,
                    windowSeconds: burstWin,
                    semanticMatrix: semSnap,
                    featurePrintMatrix: fpSnap
                )

                if let saveURL {
                    let doc = SmartCullingCacheDoc(
                        version: 1,
                        items: merged,
                        bursts: bursts,
                        updatedAt: Date().timeIntervalSince1970
                    )
                    try? AICoreMLSupport.writeAtomicJSON(doc, to: saveURL)
                }

                return (merged, bursts, newlyEvaluated, focalsUpdated, skippedPrivacy, truncatedCount, Task.isCancelled)
            }

            let (merged, bursts, newlyEvaluated, focalsUpdated, skippedPrivacy, truncatedCount, cancelled) = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard let self, self.generation == gen else { return }
            self.isAnalyzing = false
            self.analyzeTask = nil
            self.metricsByItemId = merged
            self.burstGroups = bursts
            self.truncatedCandidateCount = truncatedCount
            self.lastAnalyzedAt = Date().timeIntervalSince1970
            self.progress = cancelled ? self.progress : 1.0

            if focalsUpdated > 0, let appState, appState.libHandle === lib {
                appState.recomputeLayoutOnly(animateTransition: false)
            }

            if let appState, appState.libHandle === lib {
                let privNote = skippedPrivacy > 0 ? "（已跳过隐私保护 \(skippedPrivacy) 项）" : ""
                let truncNote = truncatedCount > 0 ? " · 另有 \(truncatedCount) 项超出单批上限未评估" : ""
                if cancelled {
                    appState.showToast("已暂停 AI 辅助审片（已保存 \(merged.count) 项评估）\(privNote)")
                } else {
                    appState.showToast(
                        "AI 辅助审片完成：新增 \(newlyEvaluated) 项 · 发现 \(bursts.count) 个连拍组 · 模糊 \(self.blurryCount) · 闭眼 \(self.closedEyesCount)\(truncNote)\(privNote)",
                        severity: truncatedCount > 0 ? .warning : .info
                    )
                }
            }
        }
    }

    // MARK: - Burst Group Clustering & Best Shot Selection

    nonisolated private static func detectBurstGroups(
        candidates: [(id: String, timestampSec: Double, aspectRatio: Float)],
        metrics: [String: SmartCullingMetrics],
        windowSeconds: Double,
        semanticMatrix: (ids: [String], matrix: [Float], dim: Int),
        featurePrintMatrix: (ids: [String], matrix: [Float], dim: Int)
    ) -> [SmartBurstGroup] {
        let valid = candidates.filter { $0.timestampSec > 0 && metrics[$0.id] != nil }
        guard valid.count >= 2 else { return [] }
        let sorted = valid.sorted { a, b in
            if abs(a.timestampSec - b.timestampSec) > 0.001 { return a.timestampSec < b.timestampSec }
            return a.id < b.id
        }

        var semRowById: [String: Int] = [:]
        if semanticMatrix.dim > 0,
           !semanticMatrix.ids.isEmpty,
           semanticMatrix.matrix.count == semanticMatrix.ids.count * semanticMatrix.dim
        {
            semRowById.reserveCapacity(semanticMatrix.ids.count)
            for (r, iid) in semanticMatrix.ids.enumerated() { semRowById[iid] = r }
        }
        var fpRowById: [String: Int] = [:]
        if featurePrintMatrix.dim > 0,
           !featurePrintMatrix.ids.isEmpty,
           featurePrintMatrix.matrix.count == featurePrintMatrix.ids.count * featurePrintMatrix.dim
        {
            fpRowById.reserveCapacity(featurePrintMatrix.ids.count)
            for (r, iid) in featurePrintMatrix.ids.enumerated() { fpRowById[iid] = r }
        }

        func visualSimilarity(_ idA: String, _ idB: String, arA: Float, arB: Float, dt: Double) -> (isSimilar: Bool, score: Float) {
            if let rA = semRowById[idA], let rB = semRowById[idB], semanticMatrix.dim > 0 {
                let d = semanticMatrix.dim
                var dot: Float = 0
                let validDot: Bool = semanticMatrix.matrix.withUnsafeBufferPointer { mp in
                    guard let base = mp.baseAddress,
                          (rA + 1) * d <= mp.count,
                          (rB + 1) * d <= mp.count
                    else { return false }
                    vDSP_dotpr(base.advanced(by: rA * d), 1, base.advanced(by: rB * d), 1, &dot, vDSP_Length(d))
                    return dot.isFinite
                }
                if validDot {
                    return (dot >= 0.78, dot)
                }
            }
            if let rA = fpRowById[idA], let rB = fpRowById[idB], featurePrintMatrix.dim > 0 {
                let d = featurePrintMatrix.dim
                var dot: Float = 0
                let validDot: Bool = featurePrintMatrix.matrix.withUnsafeBufferPointer { mp in
                    guard let base = mp.baseAddress,
                          (rA + 1) * d <= mp.count,
                          (rB + 1) * d <= mp.count
                    else { return false }
                    vDSP_dotpr(base.advanced(by: rA * d), 1, base.advanced(by: rB * d), 1, &dot, vDSP_Length(d))
                    return dot.isFinite
                }
                if validDot {
                    return (dot >= 0.72, dot)
                }
            }
            // Pure timestamp + aspect-ratio burst heuristic when no vector indices are built yet.
            let aspectClose = abs(arA - arB) <= 0.05
            let tightWindow = dt <= min(windowSeconds, 2.5)
            return (aspectClose && tightWindow, aspectClose && tightWindow ? 0.80 : 0.0)
        }

        var groups: [SmartBurstGroup] = []
        var curItems: [(id: String, timestampSec: Double, aspectRatio: Float)] = [sorted[0]]
        var curSims: [Float] = []

        func flushGroup() {
            guard curItems.count >= 2 else { return }
            let ids = curItems.map(\.id)
            let ranked = ids.sorted { a, b in
                let ma = metrics[a]
                let mb = metrics[b]
                let sa = ma?.compositeScore ?? 0
                let sb = mb?.compositeScore ?? 0
                if abs(sa - sb) > 1e-4 { return sa > sb }
                return (ma?.sharpnessScore ?? 0) > (mb?.sharpnessScore ?? 0)
            }
            let bestId = ranked[0]
            let blurryIds = ids.filter { metrics[$0]?.isBlurry == true }
            let closedIds = ids.filter { metrics[$0]?.isEyesClosed == true }
            let avgSim = curSims.isEmpty ? 0.80 : (curSims.reduce(0, +) / Float(curSims.count))
            groups.append(SmartBurstGroup(
                id: "burst_\(ids.first ?? "")_\(ids.count)",
                itemIds: ids,
                bestItemId: bestId,
                startTimestampSec: curItems.first?.timestampSec ?? 0,
                endTimestampSec: curItems.last?.timestampSec ?? 0,
                averageSimilarity: avgSim,
                blurryItemIds: blurryIds,
                closedEyeItemIds: closedIds
            ))
        }

        for idx in 1..<sorted.count {
            let prev = curItems[curItems.count - 1]
            let cand = sorted[idx]
            let dt = cand.timestampSec - prev.timestampSec
            if dt <= windowSeconds {
                let sim = visualSimilarity(prev.id, cand.id, arA: prev.aspectRatio, arB: cand.aspectRatio, dt: dt)
                if sim.isSimilar {
                    curItems.append(cand)
                    curSims.append(sim.score)
                    continue
                }
            }
            flushGroup()
            curItems = [cand]
            curSims = []
        }
        flushGroup()
        return groups
    }

    // MARK: - One-Click Culling Workflow Actions

    private func isItemVisibleAndAIAllowed(_ itemId: String, appState: AppState) -> Bool {
        guard !appState.isItemHiddenInLockedVault(itemId: itemId) else { return false }
        guard let idx = appState.itemIndex(forItemId: itemId) else { return false }
        return appState.isAIIndexingAllowed(itemIdx: idx)
    }

    func filterWall(bucket: SmartCullingFilterBucket, appState: AppState) {
        let rawIds: [String]
        switch bucket {
        case .bestShots:
            rawIds = burstGroups.map(\.bestItemId)
        case .blurry:
            rawIds = metricsByItemId.values
                .filter(\.isBlurry)
                .sorted { $0.sharpnessScore < $1.sharpnessScore }
                .map(\.itemId)
        case .closedEyes:
            rawIds = metricsByItemId.values
                .filter(\.isEyesClosed)
                .sorted { ($0.minEyeAspectRatio ?? 1) < ($1.minEyeAspectRatio ?? 1) }
                .map(\.itemId)
        case .utility:
            rawIds = metricsByItemId.values
                .filter(\.isUtility)
                .sorted { $0.aestheticNormalized < $1.aestheticNormalized }
                .map(\.itemId)
        }
        let ids = rawIds.filter { isItemVisibleAndAIAllowed($0, appState: appState) }
        guard !ids.isEmpty else {
            appState.showToast("当前没有命中「\(bucket.label)」的素材")
            return
        }
        let banner = TroveL10n.f("aistudio.cull.banner", fallback: "AI 审片 · %@（共 %d 项）", bucket.label, ids.count)
        appState.activeWhitelistIds = ids
        appState.activeSimilarityBanner = banner
        appState.activateRelevanceSort()
        appState.runQueryAndLayout()
    }

    /// Applies Best Shot picks and blurry/closed-eye sibling rejects to Trove's Triage workflow (non-destructive).
    func applyRecommendedTriage(appState: AppState) {
        var pickIds: [String] = []
        var rejectIds: [String] = []
        var bestSet = Set<String>()
        for grp in burstGroups {
            if isItemVisibleAndAIAllowed(grp.bestItemId, appState: appState) {
                pickIds.append(grp.bestItemId)
                bestSet.insert(grp.bestItemId)
            }
            for id in grp.blurryItemIds where !bestSet.contains(id) && isItemVisibleAndAIAllowed(id, appState: appState) {
                rejectIds.append(id)
            }
            for id in grp.closedEyeItemIds where !bestSet.contains(id) && !rejectIds.contains(id) && isItemVisibleAndAIAllowed(id, appState: appState) {
                rejectIds.append(id)
            }
        }
        if !pickIds.isEmpty {
            appState.extendedMeta.setTriage(.pick, for: pickIds)
        }
        if !rejectIds.isEmpty {
            appState.extendedMeta.setTriage(.reject, for: rejectIds)
        }
        appState.recomputeInboxCount()
        appState.recomputeLayoutOnly()
        if pickIds.isEmpty && rejectIds.isEmpty {
            appState.showToast("暂无可应用的连拍审片建议")
        } else {
            appState.showToast("已应用 AI 审片建议：精选 \(pickIds.count) 项最佳帧，标记淘汰 \(rejectIds.count) 项模糊/闭眼帧")
        }
    }

    /// Converts all detected burst groups into Trove Stacks with each group's Best Shot set as cover lead.
    func createStacksFromBurstGroups(appState: AppState) {
        guard !burstGroups.isEmpty else {
            appState.showToast("尚未检测到连拍组")
            return
        }
        var created = 0
        for (idx, grp) in burstGroups.enumerated() {
            let visibleMembers = grp.itemIds.filter { isItemVisibleAndAIAllowed($0, appState: appState) }
            guard visibleMembers.count >= 2 else { continue }
            let leadId = visibleMembers.contains(grp.bestItemId) ? grp.bestItemId : visibleMembers[0]
            if appState.extendedMeta.createStack(
                name: "连拍组 #\(idx + 1)",
                memberIds: visibleMembers,
                leadItemId: leadId
            ) != nil {
                created += 1
            }
        }
        appState.recomputeLayoutOnly()
        appState.showToast("已将 \(created) 个连拍组转为叠放组（封面已自动设为 AI 最佳帧）")
    }
}
