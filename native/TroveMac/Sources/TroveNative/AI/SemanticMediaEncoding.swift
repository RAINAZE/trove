import Accelerate
import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation

extension SemanticSearchEngine {
    // MARK: - Multimodal Spatial Context Resolution (PBR / HDRI / 3D)

    private nonisolated static let spatialCandidateExts: Set<String> = [
        "hdr", "exr", "pic", "rgbe",
        "sbsar", "sbs", "mtlx", "mtl", "mat",
        "usdz", "usd", "usda", "usdc", "glb", "gltf", "obj", "stl", "dae", "fbx",
        "ply", "abc", "blend", "c4d", "max", "ma", "mb", "zpr", "ztl", "splat", "vdb",
        "3dm", "skp", "step", "stp", "iges", "igs",
    ]

    /// Resolves real `AssetTraits` and compound `AssetMemberRecord`s for `encodeAssetSync`.
    /// Uses `cardMeta` (from batch `trove_items_card_meta_slab`) + extension gating so ordinary
    /// 2D raster assets incur zero extra `itemDetailDict` calls on 500k libraries, while 100% of
    /// PBR material bundles, HDRI 360° environments, and 3D scenes activate multi-view pooling.
    nonisolated static func resolveMultimodalContext(
        lib: TroveLibraryHandle?,
        itemIdx: UInt32,
        ext: String,
        cardMeta: WallCardMeta? = nil,
        checkCardMetaSlabIfNil: Bool = false
    ) -> (traits: AssetTraits, members: [AssetMemberRecord]) {
        guard let lib else { return ([], []) }
        let normExt = AICoreMLSupport.normalizedExtension(ext)
        let resolvedCardMeta: WallCardMeta? = {
            if let cardMeta { return cardMeta }
            guard checkCardMetaSlabIfNil else { return nil }
            return lib.itemsCardMetaSlab(itemIndices: [itemIdx], fieldsMask: CardMetaSlabMask.compound).first ?? nil
        }()

        let isCompoundSpatial = (resolvedCardMeta?.compoundKind == .pbrMaterialSet)
            || (resolvedCardMeta?.compoundKind == .model3dBundle)
            || ((resolvedCardMeta?.memberCount ?? 0) > 1 && spatialCandidateExts.contains(normExt))
        let isPotentialSpatial = isCompoundSpatial
            || spatialCandidateExts.contains(normExt)
            || LightboxMediaKind.isInteractiveModel3DExt(normExt)

        guard isPotentialSpatial else {
            return ([], [])
        }

        guard let detail = lib.itemDetailDict(itemIdx: itemIdx) else {
            var fallbackTraits: AssetTraits = []
            if resolvedCardMeta?.compoundKind == .pbrMaterialSet {
                fallbackTraits.insert(.pbrMaterial)
            } else if resolvedCardMeta?.compoundKind == .model3dBundle {
                fallbackTraits.insert(.scene3D)
            }
            return (fallbackTraits, [])
        }

        var traits = TroveLibraryHandle.parseTraits(from: detail)
        let ckind = TroveLibraryHandle.parseCompoundKind(from: detail)
        if ckind == .pbrMaterialSet || resolvedCardMeta?.compoundKind == .pbrMaterialSet {
            traits.insert(.pbrMaterial)
        }
        if ckind == .model3dBundle || resolvedCardMeta?.compoundKind == .model3dBundle {
            traits.insert(.scene3D)
        }
        let members = TroveLibraryHandle.parseMembers(from: detail)
        return (traits, members)
    }

    // MARK: - Multimodal Asset Encoding (Video Multi-Keyframe Mean + PDF Page 1 + QuickLook)

    /// Encodes a single asset into a unit-length SigLIP 2 vector.
    /// - Videos: extracts up to 3 keyframes (15% / 45% / 75%), encodes each frame, and L2-normalizes
    ///   their arithmetic mean vector; falls back to thumbnail if decoding fails.
    /// - PDFs: renders cover page via `PDFKit` (through `AICoreMLSupport.loadCGImage`).
    /// - Non-bitmap design/vector/3D/RAW: uses pre-rendered thumbnail when present or falls back to
    ///   ImageIO + `QuickLookThumbnailing`.
    nonisolated static func encodeAssetSync(
        runtime: SemanticCoreMLRuntime,
        originalPath: String?,
        thumbPath: String?,
        ext: String,
        packId: String,
        traits: AssetTraits = [],
        members: [AssetMemberRecord] = [],
        quickFill: Bool = false
    ) throws -> (vector: [Float], quick: Bool) {
        let normExt = AICoreMLSupport.normalizedExtension(ext)
        let skipDataless = TroveBackgroundScheduler.shouldSkipCloudOnlyAssets

        if AICoreMLSupport.isVideoExtension(normExt),
           let orig = originalPath, !orig.isEmpty,
           !(skipDataless && ICloudPlatformService.isDataless(path: orig))
        {
            let frames: [CGImage]
            if ApplePhotosURI.isApplePhotosPath(orig) {
                frames = Self.extractApplePhotosVideoKeyframesSync(
                    path: orig,
                    maxCount: 3,
                    maxDimension: 768,
                    timeoutSeconds: 4.0
                )
            } else if FileManager.default.fileExists(atPath: orig) {
                frames = AICoreMLSupport.extractVideoKeyframes(
                    url: URL(fileURLWithPath: orig),
                    maxCount: 3,
                    maxDimension: 768
                )
            } else {
                frames = []
            }
            if !frames.isEmpty {
                var vecs: [[Float]] = []
                vecs.reserveCapacity(frames.count)
                var lastErr: Error? = nil
                for frame in frames {
                    do {
                        let v = try runtime.encodeImage(cgImage: frame, packId: packId)
                        if !v.isEmpty {
                            vecs.append(v)
                        }
                    } catch {
                        lastErr = error
                    }
                }
                if let meanVec = AICoreMLSupport.meanNormalizedVector(vecs) {
                    return (meanVec, false)
                }
                if thumbPath == nil, let lastErr {
                    throw lastErr
                }
            }
        }

        // Phase 3 multimodal multi-view pooling (3D 4-view / PBR 2-view / 360° HDRI 2-view) -> single 768d vector.
        if let orig = originalPath, !orig.isEmpty,
           !(skipDataless && ICloudPlatformService.isDataless(path: orig)),
           FileManager.default.fileExists(atPath: orig)
        {
            var effectiveTraits = traits
            if !effectiveTraits.contains(.hdri360), (normExt == "hdr" || normExt == "exr") {
                let lowerName = URL(fileURLWithPath: orig).lastPathComponent.lowercased()
                if lowerName.contains("hdri") || lowerName.contains("env")
                    || lowerName.contains("sky") || lowerName.contains("studio")
                    || lowerName.contains("360") || lowerName.contains("equirect")
                    || lowerName.contains("latlong")
                {
                    effectiveTraits.insert(.hdri360)
                }
            }
            let isSpatialCandidate = effectiveTraits.contains(.hdri360)
                || effectiveTraits.contains(.pbrMaterial)
                || effectiveTraits.contains(.scene3D)
                || LightboxMediaKind.isInteractiveModel3DExt(normExt)
            if isSpatialCandidate {
                let snapshots = AICoreMLSupport.renderMultimodalSnapshots(
                    url: URL(fileURLWithPath: orig),
                    traits: effectiveTraits,
                    members: members,
                    size: 384,
                    aiIndexingAllowed: true
                )
                if !snapshots.isEmpty,
                   let pooled = try? AICoreMLSupport.poolMultiviewEmbedding(
                       images: snapshots,
                       aiIndexingAllowed: true,
                       encode: { cg in
                           try runtime.encodeImage(cgImage: cg, packId: packId)
                       }
                   )
                {
                    return (pooled, false)
                }
            }
        }

        let orderedCandidates: [String]
        if AICoreMLSupport.isPDFExtension(normExt) {
            orderedCandidates = [originalPath, thumbPath].compactMap { p in
                guard let p, !p.isEmpty, !(skipDataless && ICloudPlatformService.isDataless(path: p)) else { return nil }
                return p
            }
        } else {
            orderedCandidates = [thumbPath, originalPath].compactMap { p in
                guard let p, !p.isEmpty, !(skipDataless && ICloudPlatformService.isDataless(path: p)) else { return nil }
                return p
            }
        }

        var lastError: Error? = nil
        var seen = Set<String>()
        for path in orderedCandidates where seen.insert(path).inserted {
            do {
                let quick = quickFill && (AssetTaxonomy.imageExts.contains(normExt) || AICoreMLSupport.rawExts.contains(normExt))
                return try runtime.encodeImage(path: path, packId: packId, quickFill: quick)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? NSError(
            domain: "SemanticSearchEngine",
            code: 12,
            userInfo: [NSLocalizedDescriptionKey: "无法解码素材画面"]
        )
    }

    // MARK: - Video Keyframe Semantic Encoding (8–16 Keyframes)

    /// Resolves a local file path or `apple-photos://` asset URI to an `AVAsset` without triggering iCloud download storms.
    nonisolated static func resolveAVAsset(for path: String) async -> AVAsset? {
        if ApplePhotosURI.isApplePhotosPath(path) {
            guard let localId = ApplePhotosURI.localIdentifier(from: path) else { return nil }
            let result = await ApplePhotosBridge.shared.requestAVAsset(
                localIdentifier: localId,
                version: .edited,
                allowNetwork: false
            )
            return result.avAsset
        }
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return AVURLAsset(url: URL(fileURLWithPath: path), options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
    }

    nonisolated private static func extractApplePhotosVideoKeyframesSync(
        path: String,
        maxCount: Int,
        maxDimension: Int,
        timeoutSeconds: TimeInterval
    ) -> [CGImage] {
        let sem = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var frames: [CGImage] = []
        }
        let box = Box()
        let task = Task.detached(priority: .utility) {
            defer { sem.signal() }
            guard let asset = await Self.resolveAVAsset(for: path) else { return }
            let durCM = (try? await asset.load(.duration)) ?? .zero
            let duration = CMTimeGetSeconds(durCM)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: maxDimension, height: maxDimension)
            let targetCount = max(1, min(maxCount, 8))
            let times: [CMTime]
            if !duration.isFinite || duration <= 0.12 {
                times = [.zero]
                gen.requestedTimeToleranceBefore = .positiveInfinity
                gen.requestedTimeToleranceAfter = .positiveInfinity
            } else {
                let fracs: [Double] = targetCount == 3 ? [0.15, 0.45, 0.75] : (0..<targetCount).map { (Double($0) + 0.5) / Double(targetCount) }
                times = fracs.map { CMTime(seconds: max(0.05, min(duration - 0.05, duration * $0)), preferredTimescale: 600) }
                let tol = CMTime(seconds: min(0.5, duration / Double(targetCount * 2)), preferredTimescale: 600)
                gen.requestedTimeToleranceBefore = tol
                gen.requestedTimeToleranceAfter = tol
            }
            var extracted: [CGImage] = []
            for await res in gen.images(for: times) {
                if Task.isCancelled { break }
                if case .success(_, let cg, _) = res {
                    extracted.append(cg)
                }
            }
            box.lock.withLock { box.frames = extracted }
        }
        if sem.wait(timeout: .now() + max(0.3, timeoutSeconds)) == .timedOut {
            task.cancel()
            return []
        }
        return box.lock.withLock { box.frames }
    }

    /// Downsamples a `CGImage` into a compact 32×32 normalized luminance vector for ultra-fast
    /// frame-difference shot-cut detection (`vDSP` L1 MAD).
    nonisolated private static func lumaFingerprint32x32(_ cgImage: CGImage) -> [Float]? {
        let side = 32
        var gray = [UInt8](repeating: 0, count: side * side)
        let cs = CGColorSpaceCreateDeviceGray()
        let ok: Bool = gray.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: side,
                      height: side,
                      bitsPerComponent: 8,
                      bytesPerRow: side,
                      space: cs,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  )
            else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard ok else { return nil }
        var out = [Float](repeating: 0, count: side * side)
        vDSP_vfltu8(gray, 1, &out, 1, vDSP_Length(out.count))
        var inv255: Float = 1.0 / 255.0
        vDSP_vsmul(out, 1, &inv255, &out, 1, vDSP_Length(out.count))
        return out
    }

    nonisolated private static func meanAbsDiff(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var diff = [Float](repeating: 0, count: a.count)
        vDSP_vsub(b, 1, a, 1, &diff, 1, vDSP_Length(a.count))
        vDSP_vabs(diff, 1, &diff, 1, vDSP_Length(a.count))
        var mean: Float = 0
        vDSP_meanv(diff, 1, &mean, vDSP_Length(a.count))
        return mean.isFinite ? mean : 0
    }

    /// Lightweight two-pass shot-cut keyframe extractor:
    /// Pass 1 probes dense 96×96 luma frames and detects scene-cut peaks via 32×32 `vDSP` frame difference.
    /// Pass 2 decodes ONLY the winning `targetCount` timestamps (shot cuts + uniform coverage fill) at `maxDimension`.
    nonisolated static func extractShotCutKeyframeImages(
        videoPath: String,
        targetCount: Int = 10,
        maxDimension: Int = 512
    ) async throws -> [(timestampSeconds: Double, image: CGImage, isShotCut: Bool)] {
        if TroveBackgroundScheduler.shouldSkipCloudOnlyAssets && ICloudPlatformService.isDataless(path: videoPath) {
            return []
        }
        let count = max(1, min(16, targetCount))
        guard let asset = await Self.resolveAVAsset(for: videoPath) else { return [] }
        let durCM = try await asset.load(.duration)
        let duration = CMTimeGetSeconds(durCM)
        guard duration.isFinite, duration > 0.25 else { return [] }

        let selected: [(ts: Double, isShotCut: Bool)]
        if count <= 2 || duration < 1.8 {
            selected = (0..<count).map { k in
                let frac = (Double(k) + 0.5) / Double(count)
                let sec = max(0.05, min(duration - 0.05, duration * frac))
                return (sec, false)
            }
        } else {
            // Pass 1: Fast low-res luma scan for shot-boundary detection
            let probeCount = min(48, max(count * 3, 18))
            let probeGen = AVAssetImageGenerator(asset: asset)
            probeGen.appliesPreferredTrackTransform = true
            probeGen.maximumSize = CGSize(width: 96, height: 96)
            let probeTol = CMTime(seconds: min(0.45, duration / Double(probeCount * 2)), preferredTimescale: 600)
            probeGen.requestedTimeToleranceBefore = probeTol
            probeGen.requestedTimeToleranceAfter = probeTol

            let probeTimes: [CMTime] = (0..<probeCount).map { k in
                let frac = 0.02 + 0.96 * (Double(k) / Double(max(1, probeCount - 1)))
                return CMTime(seconds: max(0.04, min(duration - 0.04, duration * frac)), preferredTimescale: 600)
            }

            var probes: [(ts: Double, luma: [Float])] = []
            probes.reserveCapacity(probeCount)
            try await withTaskCancellationHandler {
                for await item in probeGen.images(for: probeTimes) {
                    try Task.checkCancellation()
                    if case .success(requestedTime: let reqTime, image: let cgImg, actualTime: let actTime) = item,
                       let fp = lumaFingerprint32x32(cgImg)
                    {
                        let rawSec = CMTimeGetSeconds(actTime)
                        let fallbackSec = CMTimeGetSeconds(reqTime)
                        let sec = rawSec.isFinite && rawSec >= 0 ? rawSec : (fallbackSec.isFinite ? fallbackSec : 0.0)
                        probes.append((sec, fp))
                    }
                }
            } onCancel: {
                probeGen.cancelAllCGImageGeneration()
            }
            probes.sort { $0.ts < $1.ts }

            if probes.count >= 4 {
                var diffs: [(index: Int, ts: Double, score: Float)] = []
                diffs.reserveCapacity(probes.count - 1)
                var sum: Double = 0
                var sumSq: Double = 0
                for i in 1..<probes.count {
                    let d = meanAbsDiff(probes[i - 1].luma, probes[i].luma)
                    diffs.append((i, probes[i].ts, d))
                    sum += Double(d)
                    sumSq += Double(d * d)
                }
                let mean = sum / Double(max(1, diffs.count))
                let variance = max(0.0, (sumSq / Double(max(1, diffs.count))) - mean * mean)
                let threshold = Float(max(0.08, mean + 0.75 * sqrt(variance)))
                let minGap = max(0.35, duration / Double(count * 2))

                // Pick strongest scene-cut boundaries (local maxima above adaptive threshold)
                let cutCap = max(1, min(count - 2, (count * 2) / 3))
                var chosen: [(ts: Double, isShotCut: Bool)] = []
                let rankedCuts = diffs
                    .enumerated()
                    .filter { (offset, entry) in
                        guard entry.score >= threshold else { return false }
                        let prevScore = offset > 0 ? diffs[offset - 1].score : 0
                        let nextScore = offset + 1 < diffs.count ? diffs[offset + 1].score : 0
                        return entry.score >= prevScore && entry.score >= nextScore
                    }
                    .map(\.element)
                    .sorted { $0.score > $1.score }

                for cut in rankedCuts {
                    if chosen.count >= cutCap { break }
                    if chosen.allSatisfy({ abs($0.ts - cut.ts) >= minGap }) {
                        chosen.append((cut.ts, true))
                    }
                }

                // Fill remaining slots using farthest-point temporal coverage over uniform anchors
                let anchorCount = max(count * 2, 16)
                let anchors: [Double] = (0..<anchorCount).map { k in
                    let frac = (Double(k) + 0.5) / Double(anchorCount)
                    return max(0.05, min(duration - 0.05, duration * frac))
                }
                while chosen.count < count {
                    var bestAnchor: Double? = nil
                    var bestDist: Double = -1
                    for a in anchors {
                        let minD = chosen.isEmpty ? Double.greatestFiniteMagnitude : chosen.map { abs($0.ts - a) }.min()!
                        if minD > bestDist {
                            bestDist = minD
                            bestAnchor = a
                        }
                    }
                    guard let picked = bestAnchor else { break }
                    chosen.append((picked, false))
                }
                selected = chosen.sorted { $0.ts < $1.ts }
            } else {
                selected = (0..<count).map { k in
                    let frac = (Double(k) + 0.5) / Double(count)
                    let sec = max(0.05, min(duration - 0.05, duration * frac))
                    return (sec, false)
                }
            }
        }

        // Pass 2: Decode only the winning keyframes at full target resolution
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: max(128, maxDimension), height: max(128, maxDimension))
        let tol = CMTime(seconds: min(0.35, duration / Double(max(1, selected.count) * 3)), preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol

        let times = selected.map { CMTime(seconds: $0.ts, preferredTimescale: 600) }
        var isCutByKey: [Int: Bool] = [:]
        for s in selected {
            isCutByKey[Int((s.ts * 100.0).rounded())] = s.isShotCut
        }

        var framesOut: [(timestampSeconds: Double, image: CGImage, isShotCut: Bool)] = []
        framesOut.reserveCapacity(selected.count)
        try await withTaskCancellationHandler {
            for await item in gen.images(for: times) {
                try Task.checkCancellation()
                if case .success(requestedTime: let reqTime, image: let cgImg, actualTime: _) = item {
                    let sec = CMTimeGetSeconds(reqTime)
                    let cleanSec = sec.isFinite ? sec : 0.0
                    let key = Int((cleanSec * 100.0).rounded())
                    let isCut = isCutByKey[key] ?? false
                    framesOut.append((cleanSec, cgImg, isCut))
                }
            }
        } onCancel: {
            gen.cancelAllCGImageGeneration()
        }
        return framesOut
    }

    /// Extracts `frameCount` (clamped to 8...16) shot-cut + coverage keyframes from a local video file
    /// or Apple Photos asset and encodes each frame via SigLIP 2 ANE.
    nonisolated static func extractAndEncodeShotCutKeyframes(
        videoPath: String,
        frameCount: Int = 10,
        runtime: SemanticCoreMLRuntime,
        packId: String = AIModelManager.selectedSemanticId
    ) async throws -> [(timestampSeconds: Double, vector: [Float], isShotCut: Bool)] {
        let count = max(8, min(16, frameCount))
        let decoded = try await extractShotCutKeyframeImages(
            videoPath: videoPath,
            targetCount: count,
            maxDimension: 512
        )
        var results: [(timestampSeconds: Double, vector: [Float], isShotCut: Bool)] = []
        results.reserveCapacity(decoded.count)
        for frame in decoded {
            try Task.checkCancellation()
            if let vec = try? runtime.encodeImage(cgImage: frame.image, packId: packId), !vec.isEmpty {
                results.append((frame.timestampSeconds, vec, frame.isShotCut))
            }
        }
        return results
    }

    /// Backward-compatible wrapper returning `(timestampSeconds, vector)` tuples.
    nonisolated static func extractAndEncodeVideoKeyframes(
        videoPath: String,
        frameCount: Int = 10,
        runtime: SemanticCoreMLRuntime,
        packId: String = AIModelManager.selectedSemanticId
    ) async throws -> [(timestampSeconds: Double, vector: [Float])] {
        let detailed = try await extractAndEncodeShotCutKeyframes(
            videoPath: videoPath,
            frameCount: frameCount,
            runtime: runtime,
            packId: packId
        )
        return detailed.map { ($0.timestampSeconds, $0.vector) }
    }

    /// Syncs extracted shot-cut keyframes into SQLite `video_keyframes` via `video_keyframes.replace`.
    nonisolated static func syncVideoKeyframesToSQLite(
        assetId: String,
        records: [VideoKeyframeRecord],
        modelId: String,
        lib: TroveLibraryHandle,
        isSQLiteLibrary: Bool
    ) -> UInt64? {
        guard isSQLiteLibrary, lib.isWritable else { return lib.rev }
        guard !assetId.isEmpty else { return nil }
        struct Receipt: Decodable { let libRev: UInt64 }
        let keyframesPayload: [[String: Any]] = records.map { rec in
            [
                "frameIdx": rec.resolvedFrameIdx,
                "tsSec": rec.timestampSeconds,
                "extra": [
                    "shotCut": rec.isShotCut ?? false,
                    "modelId": modelId,
                ],
            ]
        }
        return lib.workflowMutateCodable(
            op: "video_keyframes.replace",
            payload: [
                "assetId": assetId,
                "keyframes": keyframesPayload,
            ], as: Receipt.self
        )?.libRev
    }
}
