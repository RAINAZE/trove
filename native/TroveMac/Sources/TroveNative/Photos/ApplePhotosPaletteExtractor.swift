import CoreGraphics
import Foundation

/// Single extracted dominant color swatch matching Trove's Rust `palettes_json` schema
/// (`{"color": [r, g, b], "ratio": f64}` with `ratio ∈ 0.0...100.0`).
struct ApplePhotosPaletteSwatch: Equatable, Hashable, Sendable {
    let r: UInt8
    let g: UInt8
    let b: UInt8
    let ratio: Double

    func toJSONDict() -> [String: Any] {
        [
            "color": [Int(r), Int(g), Int(b)],
            "ratio": ratio,
        ]
    }
}

/// Extracted dominant color payload for a single Apple Photos asset ready for
/// `workflowMutate(op: "apple_photos.set_palettes", payload: ...)`.
struct ApplePhotosExtractedPalette: Sendable {
    let itemId: String
    let dominantRgb: Int64
    let swatches: [ApplePhotosPaletteSwatch]

    func toJSONDict() -> [String: Any] {
        [
            "id": itemId,
            "dominantRgb": dominantRgb,
            "palettes": swatches.map { $0.toJSONDict() },
        ]
    }
}

/// Pure-Swift 1:1 port of `trove-core/src/asset.rs::extract_palette_from_rgba` (4096-bin 4-bit RGB
/// histogram + deterministic farthest-point OKLab k-means, up to 5 swatches).
///
/// Samples any `CGImage` down to a `<= 64×64` sRGB RGBA8888 bitmap (`< 0.1 ms` per image),
/// ensuring Display P3 Apple Photos thumbnails yield exact sRGB hex values matching Rust ImageIO.
enum ApplePhotosPaletteExtractor {
    private static let srgbToLinearLUT: [Float] = {
        var lut = [Float](repeating: 0, count: 256)
        for i in 0..<256 {
            let s = Double(i) / 255.0
            let lin = s <= 0.04045 ? (s / 12.92) : pow((s + 0.055) / 1.055, 2.4)
            lut[i] = Float(lin)
        }
        return lut
    }()

    private static let srgbColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    @inline(__always)
    private static func rgbToOKLab(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> SIMD3<Float> {
        let lr = srgbToLinearLUT[Int(r)]
        let lg = srgbToLinearLUT[Int(g)]
        let lb = srgbToLinearLUT[Int(b)]

        let l = 0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb
        let m = 0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb
        let s = 0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb

        let l_ = cbrtf(l)
        let m_ = cbrtf(m)
        let s_ = cbrtf(s)

        return SIMD3<Float>(
            0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_,
            1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_,
            0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_
        )
    }

    @inline(__always)
    private static func oklabDistSq(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        let d = a - b
        return d.x * d.x + d.y * d.y + d.z * d.z
    }

    /// Downsamples `cgImage` into a `<= 64×64` sRGB RGBA8888 bitmap and extracts up to `maxColors`
    /// (1...5) representative swatches sorted descending by coverage percentage.
    static func extractPalette(
        from cgImage: CGImage,
        maxSide: Int = 64,
        maxColors: Int = 5
    ) -> [ApplePhotosPaletteSwatch] {
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW > 0, srcH > 0 else { return [] }

        let limit = max(8, min(128, maxSide))
        let scale = min(1.0, Double(limit) / Double(max(srcW, srcH)))
        let dstW = max(1, Int((Double(srcW) * scale).rounded()))
        let dstH = max(1, Int((Double(srcH) * scale).rounded()))

        var rgba = [UInt8](repeating: 0, count: dstW * dstH * 4)
        let rendered: Bool = rgba.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: dstW,
                      height: dstH,
                      bitsPerComponent: 8,
                      bytesPerRow: dstW * 4,
                      space: srgbColorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  )
            else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
            return true
        }
        guard rendered else { return [] }

        return extractPaletteFromRGBA(
            rgba: rgba,
            width: dstW,
            height: dstH,
            premultiplied: true,
            maxColors: maxColors
        )
    }

    static func makeExtractedPayload(
        itemId: String,
        cgImage: CGImage,
        maxColors: Int = 5
    ) -> ApplePhotosExtractedPalette? {
        let swatches = extractPalette(from: cgImage, maxSide: 64, maxColors: maxColors)
        guard let first = swatches.first else { return nil }
        let domRgb = (Int64(first.r) << 16) | (Int64(first.g) << 8) | Int64(first.b)
        return ApplePhotosExtractedPalette(itemId: itemId, dominantRgb: domRgb, swatches: swatches)
    }

    static func extractPaletteFromRGBA(
        rgba: [UInt8],
        width: Int,
        height: Int,
        premultiplied: Bool,
        maxColors: Int = 5
    ) -> [ApplePhotosPaletteSwatch] {
        let maxK = max(1, min(5, maxColors))
        let pxCount = width * height
        guard pxCount > 0, rgba.count >= pxCount * 4 else { return [] }

        var binSumR = [UInt64](repeating: 0, count: 4096)
        var binSumG = [UInt64](repeating: 0, count: 4096)
        var binSumB = [UInt64](repeating: 0, count: 4096)
        var binCount = [UInt32](repeating: 0, count: 4096)
        var opaqueTotal: UInt64 = 0

        rgba.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            var off = 0
            let end = pxCount * 4
            while off < end {
                let a = base[off + 3]
                if a >= 128 {
                    let r: UInt8
                    let g: UInt8
                    let b: UInt8
                    if premultiplied && a < 255 {
                        let af = UInt32(a)
                        let half = af >> 1
                        r = UInt8(min(255, (UInt32(base[off]) * 255 + half) / af))
                        g = UInt8(min(255, (UInt32(base[off + 1]) * 255 + half) / af))
                        b = UInt8(min(255, (UInt32(base[off + 2]) * 255 + half) / af))
                    } else {
                        r = base[off]
                        g = base[off + 1]
                        b = base[off + 2]
                    }
                    let idx = ((Int(r) >> 4) << 8) | ((Int(g) >> 4) << 4) | (Int(b) >> 4)
                    binSumR[idx] &+= UInt64(r)
                    binSumG[idx] &+= UInt64(g)
                    binSumB[idx] &+= UInt64(b)
                    binCount[idx] &+= 1
                    opaqueTotal &+= 1
                }
                off += 4
            }
        }

        guard opaqueTotal > 0 else { return [] }

        struct WeightedPoint {
            let r: Double
            let g: Double
            let b: Double
            let lab: SIMD3<Float>
            let weight: UInt64
        }

        var points: [WeightedPoint] = []
        points.reserveCapacity(256)
        for idx in 0..<4096 {
            let c = binCount[idx]
            if c == 0 { continue }
            let cf = Double(c)
            let r = Double(binSumR[idx]) / cf
            let g = Double(binSumG[idx]) / cf
            let b = Double(binSumB[idx]) / cf
            let ru = UInt8(max(0, min(255, Int(r.rounded()))))
            let gu = UInt8(max(0, min(255, Int(g.rounded()))))
            let bu = UInt8(max(0, min(255, Int(b.rounded()))))
            points.append(WeightedPoint(
                r: r, g: g, b: b,
                lab: rgbToOKLab(ru, gu, bu),
                weight: UInt64(c)
            ))
        }
        guard !points.isEmpty else { return [] }

        let k = min(maxK, points.count)
        var seeds: [SIMD3<Float>] = []
        seeds.reserveCapacity(k)

        var firstIdx = 0
        var bestFirstW: UInt64 = 0
        for i in 0..<points.count {
            if points[i].weight > bestFirstW {
                bestFirstW = points[i].weight
                firstIdx = i
            }
        }
        seeds.append(points[firstIdx].lab)

        let minSeedWeight = max(1, opaqueTotal / 250)
        if k > 1 {
            for _ in 1..<k {
                var bestIdx: Int? = nil
                var bestScore: Double = -1.0
                for i in 0..<points.count {
                    let pt = points[i]
                    if pt.weight < minSeedWeight { continue }
                    var minD2 = Float.greatestFiniteMagnitude
                    for s in seeds {
                        let d2 = oklabDistSq(pt.lab, s)
                        if d2 < minD2 { minD2 = d2 }
                    }
                    if minD2 < 0.0020 { continue }
                    let score = sqrt(Double(pt.weight)) * Double(minD2)
                    if score > bestScore {
                        bestScore = score
                        bestIdx = i
                    }
                }
                guard let chosen = bestIdx else { break }
                seeds.append(points[chosen].lab)
            }
        }

        let kEff = seeds.count
        var assign = [Int](repeating: 0, count: points.count)
        var centers = seeds

        for _ in 0..<6 {
            var sumL = [Double](repeating: 0, count: kEff)
            var sumA = [Double](repeating: 0, count: kEff)
            var sumB = [Double](repeating: 0, count: kEff)
            var sumW = [UInt64](repeating: 0, count: kEff)

            for pi in 0..<points.count {
                let pt = points[pi]
                var bestC = 0
                var bestD = Float.greatestFiniteMagnitude
                for ci in 0..<kEff {
                    let d = oklabDistSq(pt.lab, centers[ci])
                    if d < bestD {
                        bestD = d
                        bestC = ci
                    }
                }
                assign[pi] = bestC
                let w = Double(pt.weight)
                sumL[bestC] += Double(pt.lab.x) * w
                sumA[bestC] += Double(pt.lab.y) * w
                sumB[bestC] += Double(pt.lab.z) * w
                sumW[bestC] &+= pt.weight
            }
            for ci in 0..<kEff where sumW[ci] > 0 {
                let wf = Double(sumW[ci])
                centers[ci] = SIMD3<Float>(
                    Float(sumL[ci] / wf),
                    Float(sumA[ci] / wf),
                    Float(sumB[ci] / wf)
                )
            }
        }

        var clR = [Double](repeating: 0, count: kEff)
        var clG = [Double](repeating: 0, count: kEff)
        var clB = [Double](repeating: 0, count: kEff)
        var clW = [UInt64](repeating: 0, count: kEff)
        for pi in 0..<points.count {
            let ci = assign[pi]
            let pt = points[pi]
            let w = Double(pt.weight)
            clR[ci] += pt.r * w
            clG[ci] += pt.g * w
            clB[ci] += pt.b * w
            clW[ci] &+= pt.weight
        }

        struct Cluster {
            var sumR: Double
            var sumG: Double
            var sumB: Double
            var weight: UInt64
            var r: UInt8
            var g: UInt8
            var b: UInt8
            var lab: SIMD3<Float>
        }

        var clusters: [Cluster] = []
        clusters.reserveCapacity(kEff)
        for ci in 0..<kEff where clW[ci] > 0 {
            let wf = Double(clW[ci])
            let ru = UInt8(max(0, min(255, Int((clR[ci] / wf).rounded()))))
            let gu = UInt8(max(0, min(255, Int((clG[ci] / wf).rounded()))))
            let bu = UInt8(max(0, min(255, Int((clB[ci] / wf).rounded()))))
            clusters.append(Cluster(
                sumR: clR[ci], sumG: clG[ci], sumB: clB[ci],
                weight: clW[ci],
                r: ru, g: gu, b: bu,
                lab: rgbToOKLab(ru, gu, bu)
            ))
        }

        clusters.sort { $0.weight > $1.weight }
        var merged: [Cluster] = []
        merged.reserveCapacity(clusters.count)
        for cl in clusters {
            if let idx = merged.firstIndex(where: { oklabDistSq($0.lab, cl.lab) < 0.0025 }) {
                merged[idx].sumR += cl.sumR
                merged[idx].sumG += cl.sumG
                merged[idx].sumB += cl.sumB
                merged[idx].weight &+= cl.weight
                let wf = Double(merged[idx].weight)
                let ru = UInt8(max(0, min(255, Int((merged[idx].sumR / wf).rounded()))))
                let gu = UInt8(max(0, min(255, Int((merged[idx].sumG / wf).rounded()))))
                let bu = UInt8(max(0, min(255, Int((merged[idx].sumB / wf).rounded()))))
                merged[idx].r = ru
                merged[idx].g = gu
                merged[idx].b = bu
                merged[idx].lab = rgbToOKLab(ru, gu, bu)
            } else {
                merged.append(cl)
            }
        }
        merged.sort { $0.weight > $1.weight }
        if merged.count > maxK {
            merged.removeSubrange(maxK..<merged.count)
        }

        let keptTotal = merged.reduce(UInt64(0)) { $0 &+ $1.weight }
        guard keptTotal > 0 else { return [] }

        var finalClusters: [Cluster] = []
        finalClusters.reserveCapacity(merged.count)
        for (idx, cl) in merged.enumerated() {
            let pct = (Double(cl.weight) * 100.0) / Double(keptTotal)
            if idx == 0 || pct >= 1.0 {
                finalClusters.append(cl)
            }
        }
        let normTotal = finalClusters.reduce(UInt64(0)) { $0 &+ $1.weight }
        guard normTotal > 0 else { return [] }

        return finalClusters.map { cl in
            let ratio = ((Double(cl.weight) * 10000.0) / Double(normTotal)).rounded() / 100.0
            return ApplePhotosPaletteSwatch(r: cl.r, g: cl.g, b: cl.b, ratio: ratio)
        }
    }
}

/// Per-window Apple Photos dominant-color coordinator.
///
/// Supports three strictly zero-download (`allowNetwork = false`) paths writing only to
/// `STATE_DIR/inplace/<library_id>/catalog.sqlite` via `workflowMutate(op: "apple_photos.set_palettes")`:
/// 1. Zero-extra-decode piggyback from `L0AstcAtlasStore.bakeSingleTile` (debounced 200 items / 1.5s).
/// 2. Automatic & user-triggered thermal/120Hz-throttled background backfill for missing palettes.
/// 3. Immediate single-item extraction after explicit on-demand `hydrateApplePhotosItem`.
@MainActor
final class ApplePhotosPaletteCoordinator {
    private final class WeakEntry {
        weak var appState: AppState?
        let coordinator: ApplePhotosPaletteCoordinator
        init(appState: AppState, coordinator: ApplePhotosPaletteCoordinator) {
            self.appState = appState
            self.coordinator = coordinator
        }
    }

    private static var registry: [ObjectIdentifier: WeakEntry] = [:]

    static func coordinator(for appState: AppState) -> ApplePhotosPaletteCoordinator {
        registry = registry.filter { $0.value.appState != nil }
        let key = ObjectIdentifier(appState)
        if let existing = registry[key] {
            return existing.coordinator
        }
        let created = ApplePhotosPaletteCoordinator(sessionId: appState.windowSessionId)
        registry[key] = WeakEntry(appState: appState, coordinator: created)
        return created
    }

    /// Thread-safe lock-protected buffer shared with off-main `L0AstcAtlasStore` bake workers.
    private final class PiggybackBuffer: @unchecked Sendable {
        let lock = NSLock()
        var pending: [String: ApplePhotosExtractedPalette] = [:]
        var knownPopulatedIds: Set<String> = []
        var isFlushing: Bool = false
        var generation: UInt64 = 0
    }

    private let sessionId: UUID
    private let buffer = PiggybackBuffer()
    private var debounceTask: Task<Void, Never>?
    private var backfillTask: Task<Void, Never>?
    private var unextractableThisSession: Set<String> = []
    private weak var boundLib: TroveLibraryHandle?
    private var lastBoundPath: String = ""

    private static let flushBatchThreshold = 200
    private static let flushDebounceNs: UInt64 = 1_500_000_000

    private var schedulerTaskId: String {
        "apple_photos.palette_backfill.\(sessionId.uuidString.prefix(8))"
    }

    init(sessionId: UUID) {
        self.sessionId = sessionId
    }

    /// Binds this coordinator to the currently open Apple Photos library and attaches the zero-extra-decode
    /// piggyback hook onto `mediaPipeline?.l0Store`.
    func bindIfNeeded(appState: AppState, lib: TroveLibraryHandle) {
        let curPath = appState.libraryPath
        if boundLib === lib && lastBoundPath == curPath {
            attachL0PiggybackHook(appState: appState, lib: lib)
            return
        }
        cancelAll(appState: appState)
        boundLib = lib
        lastBoundPath = curPath
        unextractableThisSession.removeAll()
        buffer.lock.withLock {
            buffer.generation &+= 1
            buffer.pending.removeAll()
            buffer.knownPopulatedIds.removeAll()
            buffer.isFlushing = false
        }
        attachL0PiggybackHook(appState: appState, lib: lib)
    }

    func cancelAll(appState: AppState? = nil) {
        debounceTask?.cancel()
        debounceTask = nil
        backfillTask?.cancel()
        backfillTask = nil
        buffer.lock.withLock {
            buffer.generation &+= 1
            buffer.pending.removeAll()
            buffer.isFlushing = false
        }
        TroveBackgroundScheduler.shared.finishTask(id: schedulerTaskId)
        if let appState {
            appState.isApplePhotosPaletteBackfilling = false
            appState.applePhotosPaletteBackfillStatus = ""
        }
    }

    /// Marks edited/updated item IDs as needing fresh palette extraction (clearing local caches).
    func invalidateItems(_ itemIds: [String]) {
        guard !itemIds.isEmpty else { return }
        for iid in itemIds {
            unextractableThisSession.remove(iid)
        }
        buffer.lock.withLock {
            for iid in itemIds {
                buffer.knownPopulatedIds.remove(iid)
                buffer.pending.removeValue(forKey: iid)
            }
        }
    }

    private func attachL0PiggybackHook(appState: AppState, lib: TroveLibraryHandle) {
        guard let store = appState.mediaPipeline?.l0Store else { return }
        let buf = self.buffer
        let capturedGen = buf.lock.withLock { buf.generation }
        store.onApplePhotosImageDecoded = { [weak self, weak appState, weak lib] itemId, cgImage in
            guard let self, let appState, let lib else { return }

            // Opportunistically notify BackgroundAIQueue so any deferred iCloud item retries immediately.
            Task { @MainActor [weak appState] in
                guard let appState, appState.libHandle === lib else { return }
                appState.backgroundAIQueue.notifyItemDecodedOpportunistically(itemId: itemId, appState: appState)
            }

            let skip: Bool = buf.lock.withLock {
                guard buf.generation == capturedGen else { return true }
                return buf.knownPopulatedIds.contains(itemId) || buf.pending[itemId] != nil
            }
            guard !skip else { return }

            guard let extracted = ApplePhotosPaletteExtractor.makeExtractedPayload(
                itemId: itemId,
                cgImage: cgImage,
                maxColors: 5
            ) else { return }

            let shouldFlushImmediately: Bool = buf.lock.withLock {
                guard buf.generation == capturedGen else { return false }
                buf.pending[itemId] = extracted
                return buf.pending.count >= Self.flushBatchThreshold
            }

            Task { @MainActor [weak self, weak appState, weak lib] in
                guard let self, let appState, let lib, appState.libHandle === lib else { return }
                self.unextractableThisSession.remove(itemId)
                if shouldFlushImmediately {
                    await self.flushPiggybackBatch(appState: appState, lib: lib, expectedGen: capturedGen)
                } else {
                    self.schedulePiggybackDebounce(appState: appState, lib: lib, expectedGen: capturedGen)
                }
            }
        }
    }

    private func schedulePiggybackDebounce(appState: AppState, lib: TroveLibraryHandle, expectedGen: UInt64) {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self, weak appState, weak lib] in
            try? await Task.sleep(nanoseconds: Self.flushDebounceNs)
            guard !Task.isCancelled, let self, let appState, let lib, appState.libHandle === lib else { return }
            await self.flushPiggybackBatch(appState: appState, lib: lib, expectedGen: expectedGen)
        }
    }

    private func flushPiggybackBatch(appState: AppState, lib: TroveLibraryHandle, expectedGen: UInt64) async {
        debounceTask?.cancel()
        debounceTask = nil

        let batch: [ApplePhotosExtractedPalette] = buffer.lock.withLock {
            guard buffer.generation == expectedGen, !buffer.isFlushing, !buffer.pending.isEmpty else {
                return []
            }
            buffer.isFlushing = true
            let vals = Array(buffer.pending.values)
            buffer.pending.removeAll(keepingCapacity: true)
            return vals
        }
        guard !batch.isEmpty else { return }

        let payloads = batch.map { $0.toJSONDict() }
        let wq = appState.writeQueue
        let updatedCount: Int = await withCheckedContinuation { cont in
            wq.async {
                let res = lib.workflowMutate(
                    op: "apple_photos.set_palettes",
                    payload: ["items": payloads]
                )
                let ok = (res?["status"] as? String) == "success"
                let data = res?["data"] as? [String: Any]
                let n = (data?["updated"] as? NSNumber)?.intValue ?? (ok ? batch.count : 0)
                cont.resume(returning: ok ? n : 0)
            }
        }

        let hasMorePending: Bool = buffer.lock.withLock {
            buffer.isFlushing = false
            if updatedCount > 0 {
                for item in batch {
                    buffer.knownPopulatedIds.insert(item.itemId)
                }
            }
            return buffer.generation == expectedGen && !buffer.pending.isEmpty
        }

        guard appState.libHandle === lib else { return }
        if updatedCount > 0 {
            appState.applePhotosMissingPaletteCount = max(0, appState.applePhotosMissingPaletteCount - updatedCount)
            appState.refreshSummary()
            if appState.filters.colorHex != nil {
                appState.runQueryAndLayout()
            }
            appState.loadPrimaryInspector()
        }
        if hasMorePending {
            schedulePiggybackDebounce(appState: appState, lib: lib, expectedGen: expectedGen)
        }
    }

    /// Queries missing palette count from SQLite without starting backfill work.
    func refreshMissingCountOnly(appState: AppState, lib: TroveLibraryHandle) async -> Int {
        let count: Int = await Task.detached(priority: .utility) {
            let res = lib.workflowGet(section: "apple_photos_missing_palettes:1")
            let data = res?["data"] as? [String: Any]
            return (data?["missingCount"] as? NSNumber)?.intValue ?? 0
        }.value
        guard appState.libHandle === lib else { return count }
        appState.applePhotosMissingPaletteCount = count
        return count
    }

    private struct PaletteBackfillJob: Sendable {
        let itemId: String
        let localId: String
    }

    @MainActor
    private final class BackfillState {
        var pendingFlush: [ApplePhotosExtractedPalette] = []
        var totalExtracted: Int = 0
        var totalSkippedUnready: Int = 0
    }

    private func handleBackfillResult(
        job: PaletteBackfillJob,
        extracted: ApplePhotosExtractedPalette?,
        state: BackfillState,
        lib: TroveLibraryHandle,
        writeQueue: DispatchQueue,
        appState: AppState,
        taskId: String,
        initialTotal: Int
    ) async {
        guard !Task.isCancelled, appState.libHandle === lib else { return }
        if let extracted {
            state.pendingFlush.append(extracted)
            if state.pendingFlush.count >= Self.flushBatchThreshold {
                let chunk = state.pendingFlush
                state.pendingFlush.removeAll(keepingCapacity: true)
                await persistPaletteChunk(
                    chunk,
                    state: state,
                    lib: lib,
                    writeQueue: writeQueue,
                    appState: appState,
                    taskId: taskId,
                    initialTotal: initialTotal
                )
            }
        } else {
            // Leave NULL in SQLite; never poison offline iCloud-only assets without local preview.
            unextractableThisSession.insert(job.itemId)
            state.totalSkippedUnready += 1
        }
    }

    private func persistPaletteChunk(
        _ chunk: [ApplePhotosExtractedPalette],
        state: BackfillState,
        lib: TroveLibraryHandle,
        writeQueue: DispatchQueue,
        appState: AppState,
        taskId: String,
        initialTotal: Int
    ) async {
        guard !chunk.isEmpty else { return }
        let payloads = chunk.map { $0.toJSONDict() }
        let updated: Int = await withCheckedContinuation { cont in
            writeQueue.async {
                let res = lib.workflowMutate(
                    op: "apple_photos.set_palettes",
                    payload: ["items": payloads]
                )
                let ok = (res?["status"] as? String) == "success"
                let data = res?["data"] as? [String: Any]
                let n = (data?["updated"] as? NSNumber)?.intValue ?? (ok ? chunk.count : 0)
                cont.resume(returning: ok ? n : 0)
            }
        }
        guard updated > 0 else { return }
        buffer.lock.withLock {
            for item in chunk {
                buffer.knownPopulatedIds.insert(item.itemId)
            }
        }
        state.totalExtracted += updated
        if appState.libHandle === lib {
            let rem = max(0, appState.applePhotosMissingPaletteCount - updated)
            appState.applePhotosMissingPaletteCount = rem
            let processed = state.totalExtracted + state.totalSkippedUnready
            let detail = "\(processed) / \(initialTotal)"
            appState.applePhotosPaletteBackfillStatus = detail
            TroveBackgroundScheduler.shared.updateTask(
                id: taskId,
                detail: detail,
                processed: processed,
                total: initialTotal
            )
            if appState.filters.colorHex != nil {
                appState.runQueryAndLayout()
            }
        }
    }

    /// Starts (or resumes) thermal- & 120Hz-throttled background palette backfill for Apple Photos
    /// items lacking `dominant_rgb` / `palettes_json`, strictly with `allowNetwork = false`.
    func startBackfillIfNeeded(appState: AppState, userInitiated: Bool) {
        guard let lib = appState.libHandle,
              appState.isApplePhotosLibrary,
              appState.applePhotosAuthState.canReadLibrary,
              !appState.isSafeModeActive
        else { return }

        bindIfNeeded(appState: appState, lib: lib)

        if userInitiated {
            unextractableThisSession.removeAll()
        }
        if backfillTask != nil {
            if userInitiated {
                appState.showToast(
                    TroveL10n.t("apple_photos.palette.already_running", fallback: "正在后台提取 Apple 照片主色调…")
                )
            }
            return
        }

        let capturedGen = buffer.lock.withLock { buffer.generation }
        let taskId = schedulerTaskId
        let wq = appState.writeQueue

        backfillTask = Task { @MainActor [weak self, weak appState, weak lib] in
            guard let self, let appState, let lib else { return }
            defer {
                if self.buffer.lock.withLock({ self.buffer.generation == capturedGen }) {
                    self.backfillTask = nil
                    appState.isApplePhotosPaletteBackfilling = false
                    appState.applePhotosPaletteBackfillStatus = ""
                    TroveBackgroundScheduler.shared.finishTask(id: taskId)
                }
            }

            let initialLimit = min(10_000, max(1000, self.unextractableThisSession.count + 1000))
            let initialProbe: (missingCount: Int, itemIds: [String]) = await Task.detached(priority: .utility) {
                Self.fetchMissingPalettePage(lib: lib, limit: initialLimit)
            }.value
            guard !Task.isCancelled, appState.libHandle === lib else { return }

            appState.applePhotosMissingPaletteCount = initialProbe.missingCount
            guard initialProbe.missingCount > 0, !initialProbe.itemIds.isEmpty else {
                if userInitiated {
                    appState.showToast(
                        TroveL10n.t("apple_photos.palette.all_ready", fallback: "当前 Apple 照片库色彩索引已全部就绪")
                    )
                }
                return
            }

            let initialTotal = initialProbe.missingCount
            appState.isApplePhotosPaletteBackfilling = true
            appState.applePhotosPaletteBackfillStatus = "0 / \(initialTotal)"
            TroveBackgroundScheduler.shared.registerTask(
                id: taskId,
                kind: .custom,
                title: TroveL10n.t("task.apple_photos_palette", fallback: "提取 Apple 照片主色调"),
                detail: "0 / \(initialTotal)",
                total: initialTotal,
                canCancel: true
            ) { [weak self, weak appState] in
                self?.cancelAll(appState: appState)
            }

            let state = BackfillState()
            var currentPageIds = initialProbe.itemIds

            while !Task.isCancelled && appState.libHandle === lib && !appState.isSafeModeActive {
                let candidateIds = currentPageIds.filter { !self.unextractableThisSession.contains($0) }
                guard !candidateIds.isEmpty else { break }

                // Resolve (itemId, localId) pairs off-main using item indices.
                let jobs: [PaletteBackfillJob] = await Task.detached(priority: .utility) {
                    let allIds = lib.allItemIds()
                    var idxById: [String: UInt32] = [:]
                    idxById.reserveCapacity(allIds.count)
                    for (i, iid) in allIds.enumerated() where !iid.isEmpty {
                        idxById[iid] = UInt32(i)
                    }
                    var out: [PaletteBackfillJob] = []
                    out.reserveCapacity(candidateIds.count)
                    for iid in candidateIds {
                        guard let idx = idxById[iid],
                              let origPath = lib.originalPath(itemIdx: idx),
                              let localId = ApplePhotosURI.localIdentifier(from: origPath)
                        else { continue }
                        out.append(PaletteBackfillJob(itemId: iid, localId: localId))
                    }
                    return out
                }.value

                guard !Task.isCancelled, appState.libHandle === lib else { break }
                if jobs.isEmpty { break }

                state.pendingFlush.reserveCapacity(Self.flushBatchThreshold)

                await TroveBackgroundScheduler.shared.runAdaptiveBatch(
                    items: jobs,
                    baseConcurrency: 4,
                    kind: .l0Bake,
                    work: { job -> ApplePhotosExtractedPalette? in
                        guard ApplePhotosBridge.shared.currentAuthState().canReadLibrary else { return nil }
                        let res = ApplePhotosBridge.shared.requestCGImageSync(
                            localIdentifier: job.localId,
                            maxPixelSize: 64,
                            version: .edited,
                            allowNetwork: false
                        )
                        guard let cg = res.image else { return nil }
                        return ApplePhotosPaletteExtractor.makeExtractedPayload(
                            itemId: job.itemId,
                            cgImage: cg,
                            maxColors: 5
                        )
                    },
                    onResult: { job, extracted in
                        await self.handleBackfillResult(
                            job: job,
                            extracted: extracted,
                            state: state,
                            lib: lib,
                            writeQueue: wq,
                            appState: appState,
                            taskId: taskId,
                            initialTotal: initialTotal
                        )
                    }
                )

                if !state.pendingFlush.isEmpty {
                    let remainder = state.pendingFlush
                    state.pendingFlush.removeAll(keepingCapacity: true)
                    await self.persistPaletteChunk(
                        remainder,
                        state: state,
                        lib: lib,
                        writeQueue: wq,
                        appState: appState,
                        taskId: taskId,
                        initialTotal: initialTotal
                    )
                }
                guard !Task.isCancelled, appState.libHandle === lib else { break }

                // Fetch next page of remaining missing palettes (scaling limit past already-seen unextractable cloud-only IDs).
                let nextLimit = min(10_000, max(1000, self.unextractableThisSession.count + 1000))
                let nextProbe: (missingCount: Int, itemIds: [String]) = await Task.detached(priority: .utility) {
                    Self.fetchMissingPalettePage(lib: lib, limit: nextLimit)
                }.value
                guard !Task.isCancelled, appState.libHandle === lib else { break }
                appState.applePhotosMissingPaletteCount = nextProbe.missingCount
                if nextProbe.missingCount == 0 {
                    break
                }
                let nextFiltered = nextProbe.itemIds.filter { !self.unextractableThisSession.contains($0) }
                if nextFiltered.isEmpty {
                    break
                }
                currentPageIds = nextFiltered
            }

            guard !Task.isCancelled, appState.libHandle === lib else { return }
            let totalExtracted = state.totalExtracted
            if totalExtracted > 0 {
                appState.refreshSummary()
                if appState.filters.colorHex != nil {
                    appState.runQueryAndLayout()
                }
                appState.loadPrimaryInspector()
            }
            if userInitiated {
                let rem = appState.applePhotosMissingPaletteCount
                if totalExtracted > 0 && rem == 0 {
                    appState.showToast(
                        String(
                            format: TroveL10n.t("apple_photos.palette.done_all", fallback: "已完成 %d 项 Apple 照片色彩索引，现在可按颜色检索"),
                            totalExtracted
                        ),
                        severity: .success
                    )
                } else if totalExtracted > 0 {
                    appState.showToast(
                        String(
                            format: TroveL10n.t("apple_photos.palette.done_partial", fallback: "已提取 %d 项主色调（另有 %d 项仅云端暂无本地缩略图）"),
                            totalExtracted,
                            rem
                        )
                    )
                } else if rem > 0 {
                    appState.showToast(
                        String(
                            format: TroveL10n.t("apple_photos.palette.cloud_skipped", fallback: "剩余 %d 项照片暂无本地缩略图，待系统生成预览或下载原片后将自动补全"),
                            rem
                        ),
                        severity: .info
                    )
                }
            }
        }
    }

    /// Immediately extracts and persists a single item's dominant color palette after explicit hydration.
    func extractAndPersistSingleItem(
        itemId: String,
        localId: String,
        lib: TroveLibraryHandle,
        writeQueue: DispatchQueue,
        appState: AppState
    ) async {
        unextractableThisSession.remove(itemId)
        let extracted: ApplePhotosExtractedPalette? = await Task.detached(priority: .utility) {
            let res = ApplePhotosBridge.shared.requestCGImageSync(
                localIdentifier: localId,
                maxPixelSize: 64,
                version: .edited,
                allowNetwork: false
            )
            guard let cg = res.image else { return nil }
            return ApplePhotosPaletteExtractor.makeExtractedPayload(
                itemId: itemId,
                cgImage: cg,
                maxColors: 5
            )
        }.value

        guard let extracted, appState.libHandle === lib else { return }
        let payload = extracted.toJSONDict()
        let ok: Bool = await withCheckedContinuation { cont in
            writeQueue.async {
                let res = lib.workflowMutate(
                    op: "apple_photos.set_palettes",
                    payload: ["items": [payload]]
                )
                cont.resume(returning: (res?["status"] as? String) == "success")
            }
        }
        guard ok, appState.libHandle === lib else { return }
        buffer.lock.withLock {
            _ = buffer.knownPopulatedIds.insert(itemId)
        }
        _ = await refreshMissingCountOnly(appState: appState, lib: lib)
        appState.refreshSummary()
        if appState.filters.colorHex != nil {
            appState.runQueryAndLayout()
        }
    }

    private nonisolated static func fetchMissingPalettePage(
        lib: TroveLibraryHandle,
        limit: Int
    ) -> (missingCount: Int, itemIds: [String]) {
        let clamped = max(1, min(10_000, limit))
        let res = lib.workflowGet(section: "apple_photos_missing_palettes:\(clamped)")
        let data = res?["data"] as? [String: Any]
        let count = (data?["missingCount"] as? NSNumber)?.intValue ?? 0
        let ids = (data?["itemIds"] as? [String]) ?? []
        return (count, ids)
    }
}
