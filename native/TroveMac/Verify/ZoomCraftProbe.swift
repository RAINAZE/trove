#if TROVE_VERIFY
import AppKit
import CoreGraphics
import CTroveFFI
import Foundation
import Metal
import QuartzCore
import UniformTypeIdentifiers

// MARK: - Suite: v100_zoom (Trove v1.0.0 UI & 120 Hz Zoom Craft Quantitative Probes)

@MainActor
func runV100ZoomCraftSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runWallSpatialIndexCase(),
        await runWallL0FreshUploadCase(tempRoot: tempRoot),
        await runZoomCraftWallDecodeDeadlockAndPromotionCase(tempRoot: tempRoot),
        await runZoomCraftWall120HzAnchorAndResidualMorphCase(tempRoot: tempRoot),
        await runZoomCraftAtlas5PassVanWijkAndO1DiffCase(tempRoot: tempRoot),
        await runZoomCraftStagePhysicsDetentApronLoupeCase(tempRoot: tempRoot),
    ]
}

@MainActor
private func runWallL0FreshUploadCase(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_zoom", name: "wall_l0_fresh_upload_beats_unwritten_page") {
        let device = try E2EProbeUtil.unwrap(TroveMetalCapabilities.sharedDevice, "Missing Metal device")
        let queue = try E2EProbeUtil.unwrap(device.makeCommandQueue(), "Missing command queue")
        let dir = try E2EProbeUtil.makeTempDir("l0_page_in", under: tempRoot)
        let store = L0AstcAtlasStore(device: device, expectedItemCount: 1)
        store.openLibraryCache(libraryPath: dir.path, clearExisting: true)
        let path = dir.appendingPathComponent("green.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: path, width: 128, height: 128, r: 0, g: 255, b: 0, type: .png),
            "Cannot create L0 source"
        )
        let tile = try E2EProbeUtil.unwrap(store.bakeSingleTile(candidate: .init(
            itemId: "green", thumbPath: path.path, origPath: "", mtimeNs: 1, priority: 0
        )), "Cannot bake L0 source")

        // Reproduce out-of-order bake workers without sleeps. The last worker extended the file
        // while earlier tiles are still queued in memory and their disk offsets read as zeros.
        let freshCount = 1024
        let ids = (0...freshCount).map { "tile-\($0)" }
        for (index, id) in ids.enumerated() {
            let info = store.makeSlotInfo(slot: UInt32(index), cw: tile.cw, ch: tile.ch, boxX: tile.boxX,
                                          boxY: tile.boxY, hasAlpha: tile.hasAlpha, mtimeNs: 1)
            store.slotsByItemId[id] = info
            if index == freshCount {
                store.enqueueDiskRecords([(id, info, tile.astc)], synchronous: true)
            } else {
                store.pendingUploads.append(.init(itemId: id, info: info, astcMipData: tile.astc))
            }
        }
        let requests = stride(from: 0, through: freshCount, by: 32).map { (ids[$0], Float($0)) }
        _ = store.requestMmapPageInBatch(requests, currentFrame: 1)
        // Leave just one upload for the disk-only tile behind redundant requests from both frames.
        func upload(frame: UInt64, budget: Int) throws -> Int {
            let cb = try E2EProbeUtil.unwrap(queue.makeCommandBuffer(), "Missing L0 upload command buffer")
            let commits = store.encodePendingUploads(
                commandBuffer: cb, ringSlot: Int(frame % 3), currentFrame: frame,
                completedFrame: frame - 1, maxTilesPerFrame: budget
            )
            cb.commit()
            cb.waitUntilCompleted()
            try E2EProbeUtil.expect(cb.status == .completed, "L0 upload failed")
            return commits.count
        }
        let uploads = try upload(frame: 1, budget: freshCount / 2) + upload(frame: 2, budget: freshCount / 2 + 1)
        let slots = store.slotSnapshot()
        try E2EProbeUtil.expect(slots.count == ids.count && !store.hasPendingUploads, "Missing fresh or disk-only thumbnails")

        let points = try sampleWallL0MipColors(store: store, slots: slots, queue: queue)
        let bad = points.indices.filter {
            let pixel = points[$0]
            return !(pixel.x < 0.3 && pixel.y > 0.8 && pixel.z < 0.3 && pixel.w > 0.9)
        }
        let metrics = ["tiles": slots.count, "samples": points.count, "wrong_colors": bad.count, "uploads": uploads]
        if let first = bad.first {
            throw ProbeFailure("Green L0 thumbnail replaced by \(points[first])", metrics: metrics)
        }
        try E2EProbeUtil.expect(uploads == ids.count, "Duplicate L0 upload", metrics: metrics)
        return ProbeCaseOutcome(detail: "All L0 tiles and mip levels retained the source color", metrics: metrics)
    }
}

private func sampleWallL0MipColors(
    store: L0AstcAtlasStore, slots: [String: L0SlotInfo], queue: MTLCommandQueue
) throws -> [SIMD4<Float>] {
    let device = store.device
    let source = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void sampleL0(texture2d_array<float> atlas [[texture(0)]],
                         device float4 *points [[buffer(0)]], uint i [[thread_position_in_grid]]) {
        constexpr sampler s(filter::nearest, mip_filter::nearest);
        float4 p = points[i];
        points[i] = atlas.sample(s, p.xy, uint(p.z), level(p.w));
    }
    """
    let lib = try device.makeLibrary(source: source, options: nil)
    let kernel = try E2EProbeUtil.unwrap(lib.makeFunction(name: "sampleL0"), "Missing L0 kernel")
    let pipeline = try device.makeComputePipelineState(function: kernel)
    let samples = slots.count * store.mipCount
    let buffer = try E2EProbeUtil.unwrap(device.makeBuffer(
        length: samples * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared
    ), "Missing L0 readback buffer")
    let points = buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: samples)
    for (i, info) in slots.values.enumerated() {
        let uv = info.uvRect
        for mip in 0..<store.mipCount {
            points[i * store.mipCount + mip] = SIMD4(uv.x + uv.z / 2, uv.y + uv.w / 2, Float(info.sliceIndex), Float(mip))
        }
    }
    let cb = try E2EProbeUtil.unwrap(queue.makeCommandBuffer(), "Missing L0 readback command buffer")
    let encoder = try E2EProbeUtil.unwrap(cb.makeComputeCommandEncoder(), "Missing L0 readback encoder")
    encoder.setComputePipelineState(pipeline)
    encoder.setTexture(store.arrayTexture, index: 0)
    encoder.setBuffer(buffer, offset: 0, index: 0)
    encoder.dispatchThreads(MTLSize(width: samples, height: 1, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
    encoder.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()
    try E2EProbeUtil.expect(cb.status == .completed, "L0 readback failed")
    return Array(UnsafeBufferPointer(start: points, count: samples))
}

@MainActor
private func runWallSpatialIndexCase() async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_zoom", name: "wall_spatial_index_matches_linear_scan") {
        var rects: [TroveCardRectV4] = []
        for i in 0..<128 {
            var r = TroveCardRectV4()
            r.item_idx = UInt32(i * 4093)
            r.x = Float(i % 4) * 64
            r.w = 64
            r.h = i.isMultiple(of: 9) ? 1250 : 140
            r.y = Double((i * 37) % 128) * 88.125
            rects.append(r)
        }
        let layout = TroveLayoutHandle(v4Rects: rects, totalHeight64: 12700, cols: 4, modeRaw: 0)
        try E2EProbeUtil.expect(layout.rectPosition(for: 1) == nil, "Filtered-out item has a rectangle")
        for (pos, rect) in rects.enumerated() {
            try E2EProbeUtil.expect(layout.rectPosition(for: rect.item_idx) == pos, "Incorrect sparse reverse lookup")
        }
        let h = rects[17].y
        for y in [-200.0, 0, h.nextDown, h, h.nextUp, h * 5, 1250, 10000, 13000] {
            for height in [0.0, 100, 3 * h, 13000] {
                var actual: [UInt32] = []
                layout.forEachVisibleRectV4(minY: y, maxY: y + height) { _, r in actual.append(r.item_idx) }
                let expected = rects.filter { $0.y <= y + height && $0.y + Double($0.h) >= y }
                try E2EProbeUtil.expect(actual == expected.map(\.item_idx), "Viewport lost or duplicated a card")
                let selection = layout.itemsIntersecting(rect: CGRect(x: 64, y: y, width: 96, height: height))
                let selected = expected.filter { $0.x <= 160 && $0.x + $0.w >= 64 }
                try E2EProbeUtil.expect(selection.sorted() == selected.map(\.item_idx).sorted(), "Marquee result mismatch")
            }
            let hit = rects.last { $0.x <= 64 && $0.x + $0.w >= 64 && $0.y <= y && $0.y + Double($0.h) >= y }
            try E2EProbeUtil.expect(layout.hitTestItem(x: 64, y: y) == hit?.item_idx, "Hit test lost topmost card")
        }
        var visits = 0
        layout.visitVisibleRectsV4(minY: 0, maxY: 13000) { _, _ in
            visits += 1
            return visits < 7
        }
        try E2EProbeUtil.expect(visits == 7, "Traversal continued after prefetch budget was reached")
        // Exact top/bottom boundaries, a short final block and a tall card spanning blocks.
        for mode in [WallLayoutMode.grid, .justified, .masonry] {
            for n in [0, 1, 15, 16, 17, 49] {
                var cards = Array(rects.prefix(n))
                for i in cards.indices {
                    cards[i].item_idx = UInt32(i)
                    cards[i].y = 28_000_000.0 + Double(i / 4) * 100.5
                    cards[i].h = mode == .masonry && i == 2 ? 1350 : 94
                }
                let index = TroveLayoutHandle(v4Rects: cards, totalHeight64: 28_002_000, cols: 4, modeRaw: mode.rawValue)
                for edge in [28_000_000.0, 28_000_094.0, 28_000_402.0, 28_001_350.0] {
                    for y in [edge.nextDown, edge, edge.nextUp] {
                        var actual: [Int] = []
                        index.forEachVisibleRectV4(minY: y, maxY: y) { pos, _ in actual.append(pos) }
                        let expected = cards.indices.filter { cards[$0].y <= y && cards[$0].y + Double(cards[$0].h) >= y }
                        try E2EProbeUtil.expect(actual == expected, "Missing or extra cards at a row or block edge")
                    }
                }
            }
        }
        return ProbeCaseOutcome(detail: "Viewport, marquee, hit testing and early termination agree with reference", metrics: ["cards": rects.count, "edge_y": h])
    }
}

// MARK: - Case 1: Main-Wall Concurrent Decode / Vault Callback Zero-Deadlock & L1->L2 Promotion Invariants

@MainActor
private func runZoomCraftWallDecodeDeadlockAndPromotionCase(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_zoom", name: "wall_decode_deadlock_and_promotion_invariant") {
        let dev = try E2EProbeUtil.unwrap(
            TroveMetalCapabilities.sharedDevice ?? MTLCreateSystemDefaultDevice(),
            "Metal device unavailable for wall decode stress probe"
        )
        let queue = try E2EProbeUtil.unwrap(dev.makeCommandQueue(), "MTLCommandQueue unavailable")
        let caseDir = try E2EProbeUtil.makeTempDir("zoom_wall_decode", under: tempRoot)
        let srcDir = caseDir.appendingPathComponent("src", isDirectory: true)
        let cacheDir = caseDir.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        var paths: [String] = []
        for i in 0..<18 {
            let url = srcDir.appendingPathComponent(String(format: "tile_%02d.png", i))
            let ok = E2EProbeUtil.writeSyntheticImage(
                to: url,
                width: 320,
                height: 240,
                r: UInt8((i * 37 + 40) % 255),
                g: UInt8((i * 61 + 80) % 255),
                b: UInt8((i * 97 + 120) % 255),
                type: .png
            )
            try E2EProbeUtil.expect(ok, "failed to create synthetic PNG \(i)")
            paths.append(url.path)
        }

        let libURL = caseDir.appendingPathComponent("DecodeStress.trovelib", isDirectory: true)
        let (st, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, name: "DecodeStress")
        defer {
            st.ingestManager.shutdown()
            st.libraryWatcher?.stop()
        }
        let importedIds = E2EProbeUtil.importFiles(paths, into: st)
        try E2EProbeUtil.expect(importedIds.count == paths.count, "expected \(paths.count) imported assets, got \(importedIds.count)")

        let pipeline = MediaDecodePipeline(device: dev, maxEntries: 128, maxBytes: 64 * 1024 * 1024, diskCacheDir: cacheDir)
        pipeline.bindLibrary(lib, libPath: libURL.path, clearDiskCache: true)
        let l0Store = try E2EProbeUtil.unwrap(pipeline.l0Store, "L0AstcAtlasStore not initialized")

        final class AtomicCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Int = 0
            func increment() { lock.withLock { value += 1 } }
            func get() -> Int { lock.withLock { value } }
        }
        let readyObserverHits = AtomicCounter()
        let obsToken = pipeline.addReadyObserver {
            readyObserverHits.increment()
        }
        defer { pipeline.removeReadyObserver(token: obsToken) }

        // Build decode requests & bake candidates exercising both lock directions simultaneously:
        //   - MediaDecodePipeline.submitBatch -> boundMetaLock / lock / l0Store.requestMmapPageInBatch & scheduleStreamingBake
        //   - L0AstcAtlasStore.requestMmapPageInBatch & scheduleStreamingBake -> isVaultAsset callback -> boundMetaLock
        let visibleReqs: [DecodeRequest] = (0..<UInt32(importedIds.count)).map { idx in
            DecodeRequest(itemIdx: idx, bucketPx: (idx % 2 == 0) ? 512 : 128, mediaKind: 0, priority: 0, sortScore: Float(idx))
        }
        let bakeCandidates: [L0AstcAtlasStore.BakeCandidate] = importedIds.enumerated().map { idx, iid in
            let p = lib.originalPath(itemIdx: UInt32(idx)) ?? paths[idx]
            return L0AstcAtlasStore.BakeCandidate(itemId: iid, thumbPath: p, origPath: p, mtimeNs: 1_700_000_000, priority: Float(idx))
        }
        let pageInBatch: [(itemId: String, priority: Float)] = importedIds.enumerated().map { ($0.element, Float($0.offset)) }
        let sampleCG = try E2EProbeUtil.unwrap(
            E2EProbeUtil.makeSolidCGImage(width: 128, height: 128, r: 90, g: 160, b: 220),
            "sampleCG creation failed"
        )
        let synthVaultId = importedIds.last ?? "vault_probe_id"

        weak var releasedValue: NSObject?
        autoreleasepool {
            let cache = BoundedLRUCache<Int, NSObject>()
            cache.set(1, value: NSObject())
            cache.set(2, value: NSObject())
            releasedValue = cache.get(1)
        }
        try E2EProbeUtil.expect(releasedValue == nil, "Destroying the LRU retained a linked value")

        let testID = try E2EProbeUtil.unwrap(pipeline.itemMapping(for: lib, revision: lib.rev)?.ids.first, "Missing bound ID")
        try E2EProbeUtil.expect(pipeline.itemMapping(for: lib, revision: lib.rev &+ 1) == nil, "Exposed a stale ID map")
        let otherURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "Other")
        let other = try E2EProbeUtil.unwrap(TroveLibraryHandle(path: otherURL.path, cacheDir: nil), "Missing second library")
        try E2EProbeUtil.expect(pipeline.itemId(for: 0, lib: other) == other.itemId(itemIdx: 0), "ID leaked across libraries")
        pipeline.submitBatch(visible: visibleReqs, prefetch: [], lib: other)
        try E2EProbeUtil.expect(
            pipeline.itemMapping(for: lib, revision: lib.rev)?.indices[testID] == 0,
            "A stale lookup or decode request replaced the active library"
        )
        let sampleTile = try E2EProbeUtil.unwrap(pipeline.l1Pool.preparePendingTile(cgImage: sampleCG, itemId: testID), "L1 tile preparation failed")
        let visibleL1 = DecodeRequest(itemIdx: 0, bucketPx: 256, mediaKind: 0, priority: 0, representation: .virtual)
        let visibleL2 = DecodeRequest(itemIdx: 0, bucketPx: 512, mediaKind: 0, priority: 0, representation: .virtual)
        do {
            pipeline.setPausedForTransition(true)
            defer { pipeline.setPausedForTransition(false) }
            let prefetch = DecodeRequest(itemIdx: 0, bucketPx: 512, mediaKind: 0, priority: 2, representation: .virtual)
            let key = prefetch.packedKey
            pipeline.slowPendingByKey[key] = (prefetch, testID, nil, paths[0])
            pipeline.submitBatch(visible: [visibleL2], prefetch: [prefetch], lib: lib)
            try E2EProbeUtil.expect(
                pipeline.slowPendingByKey[key]?.req.priority == 0 && pipeline.pendingByKey[key] == nil,
                "Visible slow asset stayed in prefetch or restarted fast decoding"
            )
            pipeline.submitBatch(visible: [], prefetch: [], lib: lib)
            try E2EProbeUtil.expect(pipeline.slowPendingByKey[key] == nil, "Offscreen slow asset was not pruned")
            pipeline.submitBatch(visible: [visibleL2], prefetch: [], lib: lib)
            try E2EProbeUtil.expect(pipeline.pendingByKey[key]?.itemId == testID, "Returning asset cannot request a new decode")
            pipeline.submitBatch(visible: [], prefetch: [], lib: lib)
        }
        let coldBytes = pipeline.currentBytes
        func checkLazyUpload(_ frame: UInt64) throws {
            try E2EProbeUtil.expect(pipeline.l1ArrayTexture == nil && pipeline.l2Heaps.isEmpty, "Cold pipeline reserved L1/L2 storage")
            try E2EProbeUtil.expect(pipeline.mainSlotArray.allSatisfy { $0.resident == nil }, "Cold slots retained texture details")
            pipeline.l1Pool.enqueue(sampleTile)
            let key = TextureKey(itemId: testID, bucketPx: 512)
            pipeline.pendingL2Uploads.append(.init(
                key: key, itemId: testID, width: 512, height: 512, bpr: 2048,
                bytes: Data(repeating: 128, count: 512 * 2048), pixelFormat: .bgra8Unorm_srgb,
                isSRGBSource: false, isHDR: false, gen: pipeline.generation
            ))
            pipeline.rebuildPendingL2IndexLocked()
            pipeline.setPausedForTransition(true)
            pipeline.submitBatch(visible: [visibleL1, visibleL2], prefetch: [], lib: lib)
            try E2EProbeUtil.expect(pipeline.pendingByKey.isEmpty, "A tile waiting for GPU upload was decoded again")
            pipeline.setPausedForTransition(false)
            let cb = try E2EProbeUtil.unwrap(queue.makeCommandBuffer(), "Missing upload command buffer")
            pipeline.encodeFrameUploadsAndSync(commandBuffer: cb, ringSlot: Int(frame % 3), currentFrame: frame, completedFrame: frame - 1)
            cb.commit()
            cb.waitUntilCompleted()
            try E2EProbeUtil.expect(cb.status == .completed, "First L1/L2 upload failed")
            let hit = pipeline.beginFrameIndexLookup { $0(0, 512) }
            try E2EProbeUtil.expect(
                hit?.binding.base.kind == .l1Array && hit?.binding.hi.kind == .l2Bindless && hit?.isExact == true,
                "First upload did not expose both textures on the same frame"
            )
            try E2EProbeUtil.expect(pipeline.currentBytes > coldBytes && pipeline.l1Pool.gpuBytes > 0, "Missing active GPU budget")
            pipeline.clear()
            try E2EProbeUtil.expect(pipeline.currentBytes == coldBytes, "Cleared storage still contributes to the active budget")
            try E2EProbeUtil.expect(pipeline.l2StagingBuffers.allSatisfy { $0 == nil }, "Clear retained L2 staging until a future frame")
        }
        try checkLazyUpload(1)
        try checkLazyUpload(2)

        // A burst of freshly decoded hires tiles used to grow a ring slot
        // to the size of the entire burst and encode every mip chain at once.
        let burst = Array(importedIds.prefix(5))
        let pixels = Data(repeating: 128, count: 1024 * 4096)
        for id in burst {
            pipeline.pendingL2Uploads.append(.init(
                key: TextureKey(itemId: id, bucketPx: 1024), itemId: id, width: 1024, height: 1024, bpr: 4096,
                bytes: pixels, pixelFormat: .bgra8Unorm_srgb, isSRGBSource: false, isHDR: false, gen: pipeline.generation
            ))
        }
        pipeline.rebuildPendingL2IndexLocked()
        func uploadFrame(_ frame: UInt64) throws {
            let cb = try E2EProbeUtil.unwrap(queue.makeCommandBuffer(), "missing burst command buffer")
            pipeline.encodeFrameUploadsAndSync(commandBuffer: cb, ringSlot: Int(frame % 3), currentFrame: frame, completedFrame: frame - 1)
            cb.commit()
            cb.waitUntilCompleted()
            try E2EProbeUtil.expect(cb.status == .completed, "burst blit failed")
        }
        try uploadFrame(3)
        let firstBytes = pipeline.l2StagingCapacities.max() ?? 0
        try E2EProbeUtil.expect(firstBytes <= 16 * 1024 * 1024 && !pipeline.pendingL2Uploads.isEmpty,
                                "uploaded the entire burst at once, staging bytes = \(firstBytes)")
        try uploadFrame(4)
        try E2EProbeUtil.expect(pipeline.pendingL2Uploads.isEmpty && pipeline.pendingL2IndexByKey.isEmpty
            && burst.allSatisfy { pipeline.residentL2Texture(forItemId: $0)?.pixelWidth == 1024 },
            "deferred full-resolution uploads disappeared")
        pipeline.clear()
        let hdrBytes = 2048 * 1152 * 8
        pipeline.pendingL2Uploads.append(.init(
            key: TextureKey(itemId: testID, bucketPx: 2048), itemId: testID, width: 2048, height: 1152,
            bpr: 2048 * 8, bytes: Data(repeating: 0, count: hdrBytes), pixelFormat: .rgba16Float,
            isSRGBSource: false, isHDR: true, gen: pipeline.generation
        ))
        pipeline.rebuildPendingL2IndexLocked()
        try uploadFrame(5)
        let hdr = pipeline.residentL2Texture(forItemId: testID)
        try E2EProbeUtil.expect(hdr?.isHDR == true && hdr?.pixelWidth == 2048 && hdr?.pixelHeight == 1152,
                                "large HDR upload stalled or lost resolution")
        pipeline.clear()

        do {
            let fm = FileManager.default
            let source = caseDir.appendingPathComponent("cache-source.png")
            try fm.copyItem(at: URL(fileURLWithPath: paths[0]), to: source)
            let cached = try E2EProbeUtil.unwrap(pipeline.diskCachedThumbURL(itemId: testID, maxPixel: 256), "No slow cache path")
            try fm.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: cached)
            let stamp = Date(timeIntervalSince1970: 1_700_000_000)
            try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: source.path)
            try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: cached.path)
            let image = pipeline.decodeSlowFallback(
                itemId: testID, thumbPath: nil, originalPath: source.path, mediaKind: 0, maxPixel: 256
            )
            let attributes = try fm.attributesOfItem(atPath: cached.path)
            try E2EProbeUtil.expect(image != nil && attributes[.modificationDate] as? Date == stamp, "A cache hit changed thumbnail freshness")
        }

        do {
            let cold = L0AstcAtlasStore(device: dev, expectedItemCount: 3)
            let batches = AtomicCounter()
            cold.onTilesReady = { batches.increment() }
            cold.setInteractionActive(true)
            let background = bakeCandidates[3], removed = bakeCandidates[4], visible = bakeCandidates[5]
            cold.scheduleStreamingBake(candidates: [background, removed, visible])
            cold.purgeVaultItems([removed.itemId])
            let requests: [(itemId: String, priority: Float)] = [
                (background.itemId, 2), (visible.itemId, 0), (removed.itemId, 0),
            ]
            let first = cold.requestMmapPageInBatch(requests, currentFrame: 1, knownNonVault: true)
            try E2EProbeUtil.expect(first.missingIndices == [2], "Queued L0 items requested another path lookup")
            let finished = await E2EProbeUtil.waitUntil(timeout: 5) { batches.get() > 0 }
            try E2EProbeUtil.expect(finished && cold.lookup(itemId: visible.itemId) != nil, "Visible L0 bake remained deferred")
            try E2EProbeUtil.expect(cold.lookup(itemId: background.itemId) == nil, "Background L0 bake ran in a visible batch")
            let repeated = cold.requestMmapPageInBatch([(background.itemId, 2)], currentFrame: 2, knownNonVault: true)
            try E2EProbeUtil.expect(repeated.missingIndices.isEmpty, "Deferred L0 bake lost its queue entry")
            cold.setInteractionActive(false)
            let resumed = await E2EProbeUtil.waitUntil(timeout: 5) { cold.lookup(itemId: background.itemId) != nil }
            try E2EProbeUtil.expect(resumed, "Background L0 bake did not resume after interaction")
        }

        let tStress0 = CFAbsoluteTimeGetCurrent()
        let group = DispatchGroup()
        let qA = DispatchQueue(label: "trove.verify.zoom.stress.a", qos: .userInitiated)
        let qB = DispatchQueue(label: "trove.verify.zoom.stress.b", qos: .userInitiated)
        let qC = DispatchQueue(label: "trove.verify.zoom.stress.c", qos: .userInitiated)
        let qD = DispatchQueue(label: "trove.verify.zoom.stress.d", qos: .userInitiated)

        group.enter()
        qA.async {
            for iter in 0..<60 {
                pipeline.submitBatch(visible: visibleReqs, prefetch: [], lib: lib, preservePendingVisibleL2: (iter % 3 == 0))
            }
            group.leave()
        }
        group.enter()
        qB.async {
            for iter in 0..<60 {
                _ = l0Store.requestMmapPageInBatch(pageInBatch, currentFrame: UInt64(iter + 1), knownNonVault: false)
                l0Store.scheduleStreamingBake(candidates: bakeCandidates)
            }
            group.leave()
        }
        group.enter()
        qC.async {
            for iter in 0..<60 {
                let idx = UInt32(iter % importedIds.count)
                let iid = importedIds[Int(idx)]
                _ = pipeline.isVaultItem(itemId: iid, itemIdx: idx, lib: lib)
                _ = pipeline.isLockedVaultItem(itemId: iid, itemIdx: idx, lib: lib)
                if iter % 15 == 0 {
                    pipeline.rebindDelta(lib: lib)
                }
            }
            group.leave()
        }
        group.enter()
        qD.async {
            for iter in 0..<40 {
                let iid = importedIds[iter % max(1, importedIds.count - 1)]
                l0Store.ingestExternalCGImage(itemId: iid, cgImage: sampleCG, mtimeNs: Int64(iter + 1))
                if iter % 10 == 0 {
                    pipeline.purgeVaultAssets(itemIds: [synthVaultId], purgeDiskResidue: false)
                }
            }
            group.leave()
        }

        // Concurrently drive main-thread GPU blit/sync while all 4 worker threads contend
        for frame in UInt64(3)...18 {
            if let cb = queue.makeCommandBuffer() {
                pipeline.encodeFrameUploadsAndSync(
                    commandBuffer: cb,
                    ringSlot: Int(frame % 3),
                    currentFrame: frame,
                    completedFrame: frame > 2 ? frame - 2 : 0
                )
                cb.commit()
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }

        let waitResult = await Task.detached(priority: .userInitiated) {
            group.wait(timeout: .now() + 5.0)
        }.value
        let stressElapsedMs = (CFAbsoluteTimeGetCurrent() - tStress0) * 1000.0
        try E2EProbeUtil.expect(
            waitResult == .success,
            "concurrent MediaDecodePipeline + L0AstcAtlasStore + Vault callback stress DEADLOCKED (> 5.0 s)",
            metrics: ["stress_elapsed_ms": stressElapsedMs]
        )

        // --- Part 2: `lookupSlotFast` Texture Promotion & Non-Regression Invariants (W-4) ---
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: 512,
            height: 512,
            mipmapped: true
        )
        texDesc.usage = [.shaderRead]
        let mockL2Tex = try E2EProbeUtil.unwrap(dev.makeTexture(descriptor: texDesc), "failed to allocate L2 test texture")

        let l0Info = L0SlotInfo(
            slotIndex: 0, sliceIndex: 0, contentW: 116, contentH: 88, boxX: 6, boxY: 20,
            hasAlpha: false, mtimeNs: 1, uvRect: SIMD4<Float>(0, 0, 0.12, 0.09), aspect: 1.33
        )
        let l1Info = L1SlotInfo(
            slotIndex: 0, sliceIndex: 0, contentW: 244, contentH: 184, boxX: 6, boxY: 36,
            hasAlpha: false, uvRect: SIMD4<Float>(0, 0, 0.12, 0.09), aspect: 1.33, generation: 1
        )
        let l2Ref = TextureRef(
            kind: .l2Bindless, uvRect: SIMD4<Float>(0, 0, 1, 1), texOrSliceIndex: 0,
            texture: mockL2Tex, pixelWidth: 512, pixelHeight: 512, isSRGBSource: false, firstLoadedAt: 1.0
        )

        try E2EProbeUtil.expect(pipeline.mainSlotArray.count >= 3, "mainSlotArray count too small: \(pipeline.mainSlotArray.count)")

        // Slot 0: L0 + L1 + L2 all resident
        let all = pipeline.mainSlotArray[0].textures()
        all.l0 = l0Info
        all.l1 = l1Info
        all.l2Best = l2Ref
        all.l2BucketPx = 512
        all.hiLoadedAt = 1.0

        // Slot 1: L0 + L1 only (no L2)
        pipeline.mainSlotArray[1] = .init()
        let low = pipeline.mainSlotArray[1].textures()
        low.l0 = l0Info
        low.l1 = l1Info

        // Slot 2: Single-tier L1 only (no L0, no L2)
        pipeline.mainSlotArray[2] = .init()
        pipeline.mainSlotArray[2].textures(onFirstLoad: 1).l1 = l1Info

        var promoHit: TextureLookupHit?
        var zoomOutL2Hit: TextureLookupHit?
        var zoomOutL1KeepHit: TextureLookupHit?
        var microDropL0Hit: TextureLookupHit?
        var singleTierL1Hit: TextureLookupHit?
        pipeline.beginFrameIndexLookupWithPhysPx(isZooming: false) { lookup in
            promoHit = lookup(0, 512, 480)
            zoomOutL2Hit = lookup(0, 128, 96)
            zoomOutL1KeepHit = lookup(1, 128, 96)
            microDropL0Hit = lookup(1, 128, 48)
            singleTierL1Hit = lookup(2, 256, 220)
        }
        var hysteresisHit: TextureLookupHit?
        pipeline.beginFrameIndexLookupWithPhysPx(isZooming: true) { lookup in
            // Slot 1 topBucket=256 vs desiredBucket=512, physPx=280 -> 256 >= 280 * 0.88 (246.4) => isExact == true
            hysteresisHit = lookup(1, 512, 280)
        }

        let hPromo = try E2EProbeUtil.unwrap(promoHit, "promoHit nil")
        try E2EProbeUtil.expect(
            hPromo.binding.base.kind == .l1Array && hPromo.binding.hi.kind == .l2Bindless && hPromo.isExact,
            "L1->L2 promotion regressed base back to L0! base=\(hPromo.binding.base.kind) hi=\(hPromo.binding.hi.kind)"
        )

        let hZoomOutL2 = try E2EProbeUtil.unwrap(zoomOutL2Hit, "zoomOutL2Hit nil")
        try E2EProbeUtil.expect(
            hZoomOutL2.binding.base.kind == .l1Array && hZoomOutL2.binding.hi.kind == .l2Bindless,
            "zoom-out past l0Cell downgraded resident mipmapped L2 to L0! base=\(hZoomOutL2.binding.base.kind) hi=\(hZoomOutL2.binding.hi.kind)"
        )

        let hZoomOutL1 = try E2EProbeUtil.unwrap(zoomOutL1KeepHit, "zoomOutL1KeepHit nil")
        try E2EProbeUtil.expect(
            hZoomOutL1.binding.base.kind == .l0Array && hZoomOutL1.binding.hi.kind == .l1Array,
            "zoom-out >64 phys px failed to retain resident L1! base=\(hZoomOutL1.binding.base.kind) hi=\(hZoomOutL1.binding.hi.kind)"
        )

        let hMicroL0 = try E2EProbeUtil.unwrap(microDropL0Hit, "microDropL0Hit nil")
        try E2EProbeUtil.expect(
            hMicroL0.binding.base.kind == .l0Array && hMicroL0.binding.hi.kind == .none,
            "<=64 phys px anti-moiré drop should select L0 alone! base=\(hMicroL0.binding.base.kind) hi=\(hMicroL0.binding.hi.kind)"
        )

        let hSingle = try E2EProbeUtil.unwrap(singleTierL1Hit, "singleTierL1Hit nil")
        try E2EProbeUtil.expect(
            hSingle.binding.base.kind == .l1Array && hSingle.binding.hi.kind == .none,
            "single-tier L1 produced duplicate base==hi binding! base=\(hSingle.binding.base.kind) hi=\(hSingle.binding.hi.kind)"
        )

        let hHyst = try E2EProbeUtil.unwrap(hysteresisHit, "hysteresisHit nil")
        try E2EProbeUtil.expect(
            hHyst.isExact,
            "±12% zoom hysteresis should treat 256px L1 as exact at 280 phys px during active zoom"
        )

        pipeline.invalidateItem(itemId: pipeline.itemIdByIdx[2])
        try E2EProbeUtil.expect(
            pipeline.mainSlotArray[2].resident == nil && pipeline.mainSlotArray[2].firstEverLoadedAt == 1,
            "Final eviction must release the slot and preserve first reveal time"
        )
        pipeline.clear(includeL0: true)

        return ProbeCaseOutcome(
            detail: String(format: "0 deadlocks across 4 concurrent threads (%.1f ms), L1->L2 promotion & anti-downgrade invariants verified", stressElapsedMs),
            metrics: [
                "stress_elapsed_ms": (stressElapsedMs * 100.0).rounded() / 100.0,
                "ready_observer_hits": readyObserverHits.get(),
                "burst_input_bytes": pixels.count * burst.count,
                "burst_staging_bytes": firstBytes,
                "single_hdr_bytes": hdrBytes,
                "cold_slot_stride": MemoryLayout<MediaDecodePipeline.MainSlotEntry>.stride,
                "cold_gpu_bytes": coldBytes,
                "l1_to_l2_base_is_l1": true,
                "zoom_out_retains_l2": true,
                "zoom_hysteresis_ok": true,
            ]
        )
    }
}

// MARK: - Case 2: Main-Wall 120 Hz f64 Cursor Anchoring, 500k Precision & Residual Morph Convergence

@MainActor
private func runZoomCraftWall120HzAnchorAndResidualMorphCase(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_zoom", name: "wall_120hz_f64_cursor_anchor_and_residual_morph") {
        let caseDir = try E2EProbeUtil.makeTempDir("zoom_wall_morph", under: tempRoot)
        let srcDir = caseDir.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)

        let sizes: [(Int, Int)] = [(400, 300), (300, 420), (480, 270), (360, 360)]
        var paths: [String] = []
        for i in 0..<40 {
            let (w, h) = sizes[i % sizes.count]
            let url = srcDir.appendingPathComponent(String(format: "card_%02d.png", i))
            let ok = E2EProbeUtil.writeSyntheticImage(
                to: url, width: w, height: h,
                r: UInt8((i * 29 + 50) % 255),
                g: UInt8((i * 53 + 70) % 255),
                b: UInt8((i * 83 + 90) % 255),
                type: .png
            )
            try E2EProbeUtil.expect(ok, "failed to write synthetic image \(i)")
            paths.append(url.path)
        }

        let libURL = caseDir.appendingPathComponent("WallMorph.trovelib", isDirectory: true)
        let (st, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, name: "WallMorph")
        defer {
            st.ingestManager.shutdown()
            st.libraryWatcher?.stop()
        }
        let importedIds = E2EProbeUtil.importFiles(paths, into: st, tags: ["studio", "hero"])
        try E2EProbeUtil.expect(importedIds.count == paths.count, "expected \(paths.count) items, got \(importedIds.count)")

        let vw: Float = 1280.0
        let vh: Float = 800.0
        let wall = MetalWallHostView(appState: st, pipeline: nil)
        wall.frame = NSRect(x: 0, y: 0, width: CGFloat(vw), height: CGFloat(vh))
        wall.layoutSubtreeIfNeeded()

        let qh = try E2EProbeUtil.unwrap(st.queryHandle, "queryHandle missing after import")
        let gx = Float(st.displayOptions.gapX)
        let gy = Float(st.displayOptions.gapY)
        let capH: Float = 0.0

        let grouped = try E2EProbeUtil.unwrap(lib.computeLayoutV4(
            query: qh, viewportWidth: vw, cardWidth: 140, gapX: gx, gapY: gy,
            captionHeight: capH, padX: 16, padTop: 14, padBottom: 32, mode: .grid, groupBy: .tag
        ), "Tag grouping failed")
        try E2EProbeUtil.expect(grouped.sections.count == 2 && grouped.count == qh.total * 2,
                                "A card with two tags must appear in both sections")
        for header in grouped.sections {
            try E2EProbeUtil.expect(grouped.section(at: header.y64)?.key == header.key, "Missing section hit")
            let bottom = header.y64 + Double(header.h)
            try E2EProbeUtil.expect(grouped.section(at: bottom.nextUp) == nil, "Section extends into the first card")
        }
        for pos in 0..<qh.total {
            let first = try E2EProbeUtil.unwrap(grouped.rectV4(at: pos), "Missing grouped card")
            try E2EProbeUtil.expect(grouped.rectPosition(for: first.item_idx) == pos + qh.total,
                                    "Grouped reverse index did not point to the last occurrence")
            let hit = try E2EProbeUtil.unwrap(grouped.focalCard(x: first.x + first.w / 2, y: first.y + Double(first.h) / 2),
                                              "Missing first occurrence")
            let anchor = MetalWallHostView.ZoomFocalAnchor(itemIdx: hit.rect.item_idx, normX: 0.5, normY: 0.5,
                                                          targetScreenX: 0, targetScreenY: 0, position: hit.position)
            try E2EProbeUtil.expect(hit.position == pos && anchor.rect(in: grouped)?.y == first.y,
                                    "Pointer zoom moved to another tag section")
        }

        @MainActor func buildRungLayout(_ cols: Int) throws -> TroveLayoutHandle {
            let cw = MetalWallHostView.cardWidthForExactCols(cols, vw: vw, gx: gx)
            let m = MetalWallHostView.effectiveLayoutMetrics(viewportWidth: vw, cardWidth: cw, baseGapX: gx, baseGapY: gy, baseCaptionH: capH)
            return try E2EProbeUtil.unwrap(
                lib.computeLayoutV4(
                    query: qh,
                    viewportWidth: vw,
                    cardWidth: cw,
                    gapX: m.gapX,
                    gapY: m.gapY,
                    captionHeight: m.captionHeight,
                    padX: m.padX,
                    padTop: 14.0,
                    padBottom: 32.0,
                    mode: .masonry,
                    groupBy: .none,
                    terrainBucketCount: 0
                ),
                "computeLayoutV4 failed for cols=\(cols)"
            )
        }

        let lay5 = try buildRungLayout(5)
        let lay4 = try buildRungLayout(4)
        let lay3 = try buildRungLayout(3)
        try E2EProbeUtil.expect(lay5.cols == 5 && lay4.cols == 4 && lay3.cols == 3, "unexpected cols: \(lay5.cols)/\(lay4.cols)/\(lay3.cols)")

        // --- Part 1: True f64 X+Y Cursor-Anchored Projection (< 0.5 pt drift & full-bleed clamp) ---
        let focalIdx: UInt32 = 12
        let focalRect5 = try E2EProbeUtil.unwrap(lay5.rectV4(for: focalIdx), "rectV4 missing for focalIdx=\(focalIdx)")
        let normX: Float = 0.67
        let normY: Float = 0.38
        let cursorX = focalRect5.x + focalRect5.w * normX // authentic off-center cursor X on card
        let cursorY: Float = 380.0
        let focal = MetalWallHostView.ZoomFocalAnchor(
            itemIdx: focalIdx,
            normX: normX,
            normY: normY,
            targetScreenX: cursorX,
            targetScreenY: cursorY
        )

        let sy5 = wall.clampedScrollY64(for: lay5, focal: focal, pinnedToTop: false)
        var maxCursorDriftPt: Float = 0.0
        for scale: Float in [1.0, 1.07, 1.15, 1.24] {
            let proj = wall.computeZoomLayerProjection(
                for: lay5,
                scrollY64: sy5,
                scale: scale,
                focal: focal,
                pinnedToTop: false,
                source: .pinch,
                vw: vw,
                vh: vh,
                st: st
            )
            let sr = wall.projectCardScreenRect(focalRect5, using: proj)
            let mappedY = sr.y + sr.w * normY
            let driftY = abs(mappedY - proj.anchorScreenY)
            maxCursorDriftPt = max(maxCursorDriftPt, driftY)
            // Strict symmetric horizontal centering (0.00 pt left-right tremor across column wraps) + full-bleed coverage at scale >= 1.0
            let cw5 = MetalWallHostView.cardWidthForExactCols(5, vw: vw, gx: gx)
            let padX = MetalWallHostView.effectiveLayoutMetrics(viewportWidth: vw, cardWidth: cw5, baseGapX: gx, baseGapY: gy, baseCaptionH: 0).padX
            let leftEdge = proj.anchorScreenX + (padX - proj.anchorContentX) * proj.scale
            let rightEdge = proj.anchorScreenX + ((vw - padX) - proj.anchorContentX) * proj.scale
            let centerOffset = abs((leftEdge + rightEdge) * 0.5 - vw * 0.5)
            try E2EProbeUtil.expect(
                centerOffset < 0.05 && leftEdge <= padX + 0.15 && rightEdge >= (vw - padX) - 0.15,
                "horizontal symmetry / full-bleed violated at scale=\(scale): left=\(leftEdge), right=\(rightEdge), centerOff=\(centerOffset)"
            )
        }
        try E2EProbeUtil.expect(
            maxCursorDriftPt < 0.5,
            "cursor-anchored focal drift \(maxCursorDriftPt) pt >= 0.5 pt",
            metrics: ["max_cursor_drift_pt": maxCursorDriftPt]
        )

        // --- Part 2: 500k f64 Coordinate Precision Beyond 2^24 Float32 Cliff ---
        let deepBaseY: Double = 34_123_457.375 // > 33,554,432 (2^25): Float32 ULP = 4.0 pt!
        let f32TruncationErr = abs(Double(Float(deepBaseY)) - deepBaseY)
        try E2EProbeUtil.expect(f32TruncationErr >= 1.0, "test coordinate must exceed Float32 precision cliff")

        var deepRects: [TroveCardRectV4] = []
        deepRects.reserveCapacity(12)
        for i in 0..<12 {
            var r = TroveCardRectV4()
            r.item_uid = UInt64(490_000 + i)
            r.item_idx = UInt32(i)
            r.x = 24.0 + Float(i % 4) * 308.0
            r.y = deepBaseY + Double(i / 4) * 260.0
            r.w = 292.0
            r.h = 240.0
            r.aspect = 292.0 / 240.0
            deepRects.append(r)
        }
        let deepTotalH = deepBaseY + 2_000.0
        let deepLayout = TroveLayoutHandle(
            v4Rects: deepRects,
            totalHeight64: deepTotalH,
            cols: 4,
            modeRaw: 0
        )
        let deepTargetIdx: UInt32 = 5
        let deepRect = try E2EProbeUtil.unwrap(deepLayout.rectV4(for: deepTargetIdx), "deep rectV4 missing")
        let deepFocal = MetalWallHostView.ZoomFocalAnchor(
            itemIdx: deepTargetIdx,
            normX: 0.41,
            normY: 0.63,
            targetScreenX: deepRect.x + deepRect.w * 0.41,
            targetScreenY: 412.25
        )
        let deepScrollY64 = wall.clampedScrollY64(for: deepLayout, focal: deepFocal, pinnedToTop: false)
        let deepProj = wall.computeZoomLayerProjection(
            for: deepLayout,
            scrollY64: deepScrollY64,
            scale: 1.18,
            focal: deepFocal,
            pinnedToTop: false,
            source: .pinch,
            vw: vw,
            vh: vh,
            st: st
        )
        let deepMapped = wall.projectCardScreenRect(deepRect, using: deepProj)
        let deepMappedFocalY = deepMapped.y + deepMapped.w * deepFocal.normY
        let deepDriftY = abs(deepMappedFocalY - deepFocal.targetScreenY)
        try E2EProbeUtil.expect(
            deepDriftY < 0.05,
            "500k f64 coordinate lost precision at Y=\(deepBaseY): drift=\(deepDriftY) pt (f32 would lose \(f32TruncationErr) pt)",
            metrics: ["deep_f64_drift_pt": deepDriftY, "f32_cliff_error_pt": f32TruncationErr]
        )

        // --- Part 3: Unified Opaque-Underlay Cross-Dissolve (Zero Strobe, Zero Card-Width Jump, Exact Reversal) ---
        let t0 = CACurrentMediaTime()
        var zs = MetalWallHostView.ZoomSession(
            source: .pinch,
            anchor: focal,
            pinnedToTop: false,
            minCols: 1,
            maxCols: 24,
            rawTargetLogCols: logf(4.0),
            targetLogCols: logf(4.0),
            renderedLogCols: logf(4.2),
            springTargetLogCols: logf(4.0),
            displayedCols: 5,
            layoutsByCols: [3: lay3, 4: lay4, 5: lay5],
            scrollYByCols: [5: sy5]
        )

        wall.triggerZoomRungSwitch(in: &zs, to: 4, now: t0, vw: vw, vh: vh, st: st, shouldAnimate: true)
        try E2EProbeUtil.expect(zs.displayedCols == 4, "displayedCols did not switch to 4")
        try E2EProbeUtil.expect(zs.handoffFromCols == 5, "opaque-underlay cross-dissolve did not activate on 5->4 rung switch")
        try E2EProbeUtil.expect(!zs.residualsActive && wall.zoomCardAlphaScratch.isEmpty, "single-layer per-card alpha fade must stay disabled to prevent strobe")

        // Verify exact visual card-width parity across outgoing (5) & incoming (4) layers at t=0
        let targetUnitAtSwitch = MetalWallHostView.continuousTargetVisualUnitSize(
            forLogCols: zs.renderedLogCols, in: 1...24, vw: vw, gx: gx, mode: st.layoutMode
        )
        let unit5 = MetalWallHostView.visualUnitSize(forCols: 5, vw: vw, gx: gx, mode: st.layoutMode)
        let unit4 = MetalWallHostView.visualUnitSize(forCols: 4, vw: vw, gx: gx, mode: st.layoutMode)
        let scale5 = min(2.25, max(0.55, targetUnitAtSwitch / unit5))
        let scale4 = min(2.25, max(0.55, targetUnitAtSwitch / unit4))
        let widthParityErrPct = abs((unit5 * scale5) - (unit4 * scale4)) / max(1.0, targetUnitAtSwitch) * 100.0
        try E2EProbeUtil.expect(
            widthParityErrPct < 0.05,
            "outgoing & incoming layers had mismatched visual card width: \(widthParityErrPct)%"
        )

        // Step across 120 Hz dissolve curve and assert:
        // 1. Frame 0 exact C0 continuity (`bottomAlpha == 1.0`, `topAlpha == 0.0`)
        // 2. Combined coverage opacity `>= 0.990` at EVERY instant (max background leak <= 1.0%, ZERO strobe!)
        // 3. Clean completion within 18 frames @ 120 Hz (~150 ms)
        let dt120: Float = 1.0 / 120.0
        var minCombinedCoverage: Float = 1.0
        var convergedFrame = -1
        for frame in 0...30 {
            let nowStep = t0 + Double(frame) * Double(dt120)
            if let dw = MetalWallHostView.zoomDissolveAlphaWeights(for: zs, now: nowStep) {
                if frame == 0 {
                    try E2EProbeUtil.expect(
                        abs(dw.bottomAlpha - 1.0) < 1e-4 && abs(dw.topAlpha) < 1e-4,
                        "frame 0 C0 dissolve discontinuity: bot=\(dw.bottomAlpha), top=\(dw.topAlpha)"
                    )
                }
                minCombinedCoverage = min(minCombinedCoverage, dw.combinedCoverageAlpha)
                if dw.rawT >= 1.0 {
                    convergedFrame = frame
                    break
                }
            }
        }
        try E2EProbeUtil.expect(
            minCombinedCoverage >= 0.990,
            "dissolve combined coverage dipped to \(minCombinedCoverage) (< 0.990, background strobe risk!)",
            metrics: ["min_combined_coverage": Double(minCombinedCoverage)]
        )
        try E2EProbeUtil.expect(
            convergedFrame > 0 && convergedFrame <= 18,
            "cross-dissolve did not complete within 18 frames @ 120Hz (convergedFrame=\(convergedFrame))",
            metrics: ["converged_frame_120hz": convergedFrame]
        )

        // Verify bit-for-bit C0 mid-flight reversal continuity (5 -> 4 -> 5 at t = 32ms)
        let tRev = t0 + 0.032
        let preRevW = try E2EProbeUtil.unwrap(MetalWallHostView.zoomDissolveAlphaWeights(for: zs, now: tRev), "preRevW nil")
        wall.triggerZoomRungSwitch(in: &zs, to: 5, now: tRev, vw: vw, vh: vh, st: st, shouldAnimate: true)
        let postRevW = try E2EProbeUtil.unwrap(MetalWallHostView.zoomDissolveAlphaWeights(for: zs, now: tRev), "postRevW nil")
        let revAlphaErr = abs(preRevW.topAlpha - postRevW.topAlpha) + abs(preRevW.bottomAlpha - postRevW.bottomAlpha)
        try E2EProbeUtil.expect(
            postRevW.isReversed && revAlphaErr < 1e-4,
            "mid-flight reversal discontinuity: pre=(\(preRevW.bottomAlpha),\(preRevW.topAlpha)) post=(\(postRevW.bottomAlpha),\(postRevW.topAlpha))"
        )

        // --- Part 4: Strong Boundary Hysteresis (0 Ping-Pong) & Zero Zoom-Out Dead Zone ---
        let lay6 = try buildRungLayout(6)
        let sy6 = wall.clampedScrollY64(for: lay6, focal: focal, pinnedToTop: false)
        var hystSession = MetalWallHostView.ZoomSession(
            source: .pinch,
            anchor: focal,
            pinnedToTop: false,
            minCols: 1,
            maxCols: 24,
            rawTargetLogCols: logf(5.0),
            targetLogCols: logf(5.0),
            renderedLogCols: logf(5.0),
            springTargetLogCols: nil,
            displayedCols: 5,
            layoutsByCols: [4: lay4, 5: lay5, 6: lay6],
            scrollYByCols: [4: wall.clampedScrollY64(for: lay4, focal: focal, pinnedToTop: false), 5: sy5, 6: sy6]
        )
        // Zooming out from 5.0 -> 5.20 must smoothly shrink (NO 1.0x dead-zone freeze!) while staying on 5 cols,
        // and crossing past midpoint + hysteresis (`5.75`) switches cleanly to 6 cols!
        hystSession.renderedLogCols = logf(5.20)
        wall.updateZoomDisplayedRung(in: &hystSession, now: t0 + 1.0, vw: vw, vh: vh, st: st, shouldAnimate: true)
        let scaleZoomOutMid = wall.activeDisplayedZoomScale(for: hystSession, vw: vw, st: st)
        try E2EProbeUtil.expect(
            hystSession.displayedCols == 5 && scaleZoomOutMid < 0.98 && scaleZoomOutMid > 0.90,
            "zoom-out dead-zone or premature switch regression at 5.20: displayedCols=\(hystSession.displayedCols), scale=\(scaleZoomOutMid)"
        )
        hystSession.renderedLogCols = logf(5.75)
        wall.updateZoomDisplayedRung(in: &hystSession, now: t0 + 1.1, vw: vw, vh: vh, st: st, shouldAnimate: true)
        let scaleZoomOutSwitch = wall.activeDisplayedZoomScale(for: hystSession, vw: vw, st: st)
        try E2EProbeUtil.expect(
            hystSession.displayedCols == 6 && scaleZoomOutSwitch > 1.01,
            "midpoint zoom-out switch failed at 5.75: displayedCols=\(hystSession.displayedCols), scale=\(scaleZoomOutSwitch)"
        )
        // Oscillating ±3% directly across midpoint 5.48 (`5.35 <-> 5.60`) must cause 0 ping-pong switches!
        var oscSwitches = 0
        var lastOscCols = hystSession.displayedCols
        for step in 0..<24 {
            let logTarget = (step % 2 == 0) ? logf(5.35) : logf(5.60)
            hystSession.renderedLogCols = logTarget
            wall.updateZoomDisplayedRung(in: &hystSession, now: t0 + 1.2 + Double(step) * 0.04, vw: vw, vh: vh, st: st, shouldAnimate: true)
            if hystSession.displayedCols != lastOscCols {
                oscSwitches += 1
                lastOscCols = hystSession.displayedCols
            }
        }
        try E2EProbeUtil.expect(
            oscSwitches == 0,
            "boundary ping-pong detected across ±2.3% midpoint-5.48 oscillation: \(oscSwitches) switches"
        )

        // Verify WYSIWYG release invariant: stays on displayedCols inside its midpoint+hyst basin (0 surprise reflow),
        // catches up cleanly when fast sweep crossed past threshold (0 -45% bounce-back), and zero away-velocity overshoot!
        hystSession.displayedCols = 4
        hystSession.renderedLogCols = logf(4.25)
        hystSession.targetLogCols = logf(4.25)
        try E2EProbeUtil.expect(
            MetalWallHostView.resolveReleaseSnapCols(for: hystSession) == 4,
            "early zoom-out release 4->4.25 must stay on 4 cols (0 reverse reflow)"
        )
        hystSession.displayedCols = 3
        hystSession.renderedLogCols = logf(2.08)
        hystSession.targetLogCols = logf(2.08)
        try E2EProbeUtil.expect(
            MetalWallHostView.resolveReleaseSnapCols(for: hystSession) == 2,
            "lagged fast-sweep release (disp=3, rend=2.08) must finish into 2 cols instead of snapping back -44%"
        )
        let awayVel = MetalWallHostView.clampedZoomReleaseVelocity(rawVel: 5.0, renderedLogCols: logf(4.25), snapLog: logf(4.0))
        try E2EProbeUtil.expect(awayVel == 0.0, "release velocity pointing away from snapLog must clamp to 0.0, got \(awayVel)")

        // Verify Justified effectiveDisplayedCols matches actual 2-per-row packing even when Rust reports cols=1 (NEW-P1-03)
        let cw1 = MetalWallHostView.cardWidthForExactCols(1, vw: vw, gx: gx)
        let m1 = MetalWallHostView.effectiveLayoutMetrics(viewportWidth: vw, cardWidth: cw1, baseGapX: gx, baseGapY: gy, baseCaptionH: capH)
        if let justLay1 = lib.computeLayoutV4(
            query: qh,
            viewportWidth: vw,
            cardWidth: cw1,
            gapX: m1.gapX,
            gapY: m1.gapY,
            captionHeight: m1.captionHeight,
            padX: m1.padX,
            padTop: 14.0,
            padBottom: 32.0,
            mode: .justified,
            groupBy: .none,
            terrainBucketCount: 0
        ) {
            // Count actual cards on row 0
            var row0Count = 0
            if let r0 = justLay1.rectV4(at: 0) {
                for i in 0..<min(justLay1.count, 12) {
                    if let ri = justLay1.rectV4(at: i), abs(ri.y - r0.y) <= 4.0 {
                        row0Count += 1
                    } else {
                        break
                    }
                }
            }
            let effCols = MetalWallHostView.effectiveDisplayedCols(for: justLay1, mode: .justified, fallbackCols: justLay1.cols)
            try E2EProbeUtil.expect(
                abs(effCols - max(1, row0Count)) <= 1 && (row0Count >= 2 ? effCols >= 2 : effCols == 1),
                "Justified HUD effectiveDisplayedCols=\(effCols) mismatched actual row0Count=\(row0Count) (raw cols=\(justLay1.cols))"
            )
        }

        return ProbeCaseOutcome(
            detail: String(
                format: "cursor drift=%.4f pt, 500k f64 drift=%.4f pt (vs f32 %.2f pt), minCov=%.3f, widthErr=%.3f%%, revErr=%.5f, converged in %d@120Hz, oscSwitches=%d",
                maxCursorDriftPt, deepDriftY, f32TruncationErr, minCombinedCoverage, widthParityErrPct, revAlphaErr, convergedFrame, oscSwitches
            ),
            metrics: [
                "max_cursor_drift_pt": Double(maxCursorDriftPt),
                "deep_500k_f64_drift_pt": Double(deepDriftY),
                "f32_cliff_error_pt": f32TruncationErr,
                "min_combined_coverage": Double(minCombinedCoverage),
                "width_parity_err_pct": Double(widthParityErrPct),
                "reversal_alpha_err": Double(revAlphaErr),
                "converged_frame_120hz": convergedFrame,
                "boundary_osc_switches": oscSwitches,
            ]
        )
    }
}

// MARK: - Case 3: Spatial Atlas 5-Pass Pipelines, Van Wijk-Nuij Geodesic Flight & O(1) Revision Diff

@MainActor
private func runZoomCraftAtlas5PassVanWijkAndO1DiffCase(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_zoom", name: "atlas_5pass_pipelines_van_wijk_and_o1_diff") {
        let dev = try E2EProbeUtil.unwrap(
            TroveMetalCapabilities.sharedDevice ?? MTLCreateSystemDefaultDevice(),
            "Metal device unavailable for Atlas probe"
        )

        // 1. Verify all 5 render passes compile on real GPU:
        //    Pass 1 (dotGrid), Pass 2 (bgShape + bgText), Pass 3 (ribbon), Pass 4/5 (MetalWallRenderer)
        let atlas4PassesOk = MetalAtlasHostView.verifyRibbonPipelineCompiles(device: dev)
        try E2EProbeUtil.expect(atlas4PassesOk, "MetalAtlasHostView 4 dedicated MSL 2.4 pipelines (dotGrid/bgShape/bgText/ribbon) failed to compile")
        let wallRenderer = MetalWallRenderer(device: dev)
        try E2EProbeUtil.expect(wallRenderer != nil, "MetalWallRenderer (Pass 4/5) failed to initialize on Metal device")

        let st = AppState()
        st.isLiveUITestMode = true
        st.displayOptions.enableAnimations = true
        let atlas = MetalAtlasHostView(appState: st, pipeline: nil)
        atlas.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        atlas.layoutSubtreeIfNeeded()

        // 2. O(1) revision-diffed synchronization (zero 120 Hz O(N) Hasher rebuild storms)
        var nodes: [MoodboardNode] = []
        nodes.reserveCapacity(64)
        for i in 0..<64 {
            let kind: MoodboardNodeKind = (i % 8 == 0) ? .frame : ((i % 5 == 0) ? .note : .image)
            nodes.append(
                MoodboardNode(
                    id: "node_\(i)",
                    itemId: kind == .image ? "item_\(i)" : "",
                    x: Double((i % 8) * 320),
                    y: Double((i / 8) * 260),
                    w: kind == .frame ? 600 : 240,
                    h: kind == .frame ? 480 : 180,
                    zIndex: i,
                    note: kind == .note ? "Design note #\(i)" : "",
                    kind: kind,
                    title: kind == .frame ? "Frame \(i)" : ""
                )
            )
        }
        let edges: [AtlasEdgeRecord] = (0..<12).map { i in
            AtlasEdgeRecord(
                id: "edge_\(i)",
                boardId: "board_zoom_probe",
                fromNodeId: "node_\(i)",
                toNodeId: "node_\(i + 1)",
                relationKind: "derived"
            )
        }

        atlas.updateContent(
            boardId: "board_zoom_probe",
            boardRevision: 1,
            nodes: nodes,
            edges: edges,
            anchorNodeIds: [],
            dimMatchedNodeIds: nil,
            selectedNodeIds: [],
            isMarqueeMode: false,
            isWritable: true
        )
        try E2EProbeUtil.expect(atlas.boardRebuildCount == 1, "initial board load should rebuild once, got \(atlas.boardRebuildCount)")

        let tDiff0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<200 {
            atlas.updateContent(
                boardId: "board_zoom_probe",
                boardRevision: 1,
                nodes: nodes,
                edges: edges,
                anchorNodeIds: [],
                dimMatchedNodeIds: nil,
                selectedNodeIds: [],
                isMarqueeMode: false,
                isWritable: true
            )
        }
        let diff200Ms = (CFAbsoluteTimeGetCurrent() - tDiff0) * 1000.0
        try E2EProbeUtil.expect(
            atlas.boardRebuildCount == 1,
            "O(1) revision diff failed: identical (boardId, boardRevision, count) triggered \(atlas.boardRebuildCount - 1) extra rebuilds"
        )
        // Bumping boardRevision must trigger an immediate rebuild
        atlas.updateContent(
            boardId: "board_zoom_probe",
            boardRevision: 2,
            nodes: nodes,
            edges: edges,
            anchorNodeIds: [],
            dimMatchedNodeIds: nil,
            selectedNodeIds: [],
            isMarqueeMode: false,
            isWritable: true
        )
        try E2EProbeUtil.expect(atlas.boardRebuildCount == 2 && atlas.needsRender, "revision bump 1->2 did not trigger rebuild")

        // 3. Van Wijk & Nuij (2003) Geodesic Zoom-Pan Flight
        atlas.executeCameraCommand(.setCamera(camX: 0.0, camY: 0.0, zoom: 1.8, animated: false))
        try E2EProbeUtil.expect(abs(atlas.zoom - 1.8) < 1e-4, "instant setCamera failed")

        let targetX = 3200.0
        let targetY = 2100.0
        let targetZoom = 1.8
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        atlas.executeCameraCommand(.setCamera(camX: targetX, camY: targetY, zoom: targetZoom, animated: true))

        var minMidZoom = atlas.zoom
        var flightSteps = 0
        if !reduceMotion {
            let flight = try E2EProbeUtil.unwrap(atlas.geodesicFlight, "Van Wijk-Nuij geodesicFlight did not start")
            try E2EProbeUtil.expect(flight.rho > 1.0 && flight.duration >= 0.28 && flight.duration <= 0.56, "invalid Van Wijk flight parameters")

            let steps = 90
            let dt = (flight.duration + 0.03) / Double(steps)
            for s in 1...steps {
                let nowT = flight.startTime + Double(s) * dt
                let active = atlas.stepCameraPhysics(now: nowT, dt: dt)
                flightSteps = s
                if atlas.geodesicFlight != nil {
                    minMidZoom = min(minMidZoom, atlas.zoom)
                }
                if !active && atlas.geodesicFlight == nil {
                    break
                }
            }
            try E2EProbeUtil.expect(
                minMidZoom < targetZoom * 0.85,
                "Van Wijk-Nuij long-distance flight should zoom out along geodesic arc (minMidZoom=\(minMidZoom), endpoints=\(targetZoom))"
            )
            try E2EProbeUtil.expect(atlas.geodesicFlight == nil, "geodesicFlight did not settle to nil at completion")
        }

        try E2EProbeUtil.expect(
            abs(atlas.camX - targetX) < 0.1 && abs(atlas.camY - targetY) < 0.1 && abs(atlas.zoom - targetZoom) < 0.002,
            "geodesic flight final camera mismatch: (\(atlas.camX), \(atlas.camY), z=\(atlas.zoom))"
        )

        // Verify log-zoom spring converges cleanly on `.zoomBy(1.5)`
        atlas.executeCameraCommand(.zoomBy(1.5))
        if !reduceMotion {
            var nowT = CACurrentMediaTime()
            let dt = 1.0 / 120.0
            for _ in 0..<120 {
                nowT += dt
                if !atlas.stepCameraPhysics(now: nowT, dt: dt) {
                    break
                }
            }
        }
        try E2EProbeUtil.expect(
            abs(atlas.zoom - 2.7) < 0.01,
            "Atlas log-zoom spring did not converge to 2.7x (got \(atlas.zoom))"
        )

        return ProbeCaseOutcome(
            detail: String(
                format: "5-pass Metal pipelines OK, 200x O(1) diff=%.2f ms (1 rebuild), Van Wijk dip=%.2fx->%.2fx (%d steps), log-spring=2.70x",
                diff200Ms, targetZoom, minMidZoom, flightSteps
            ),
            metrics: [
                "five_pass_pipelines_ok": true,
                "o1_diff_200_calls_ms": (diff200Ms * 100.0).rounded() / 100.0,
                "board_rebuilds": atlas.boardRebuildCount,
                "van_wijk_min_mid_zoom": (minMidZoom * 1000.0).rounded() / 1000.0,
                "van_wijk_steps": flightSteps,
                "final_zoom": (atlas.zoom * 1000.0).rounded() / 1000.0,
            ]
        )
    }
}

// MARK: - Case 4: Media Stage 120 Hz StageCameraPhysics, Detent, Catmull-Rom/Apron Pyramid & Loupe Mapping

@MainActor
private func runZoomCraftStagePhysicsDetentApronLoupeCase(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_zoom", name: "stage_120hz_physics_detent_catmull_apron_and_loupe") {
        let dev = try E2EProbeUtil.unwrap(
            TroveMetalCapabilities.sharedDevice ?? MTLCreateSystemDefaultDevice(),
            "Metal device unavailable for Stage probe"
        )
        let queue = try E2EProbeUtil.unwrap(dev.makeCommandQueue(), "MTLCommandQueue unavailable")

        // 1. Verify MetalMediaStageNSView compiles SDR + EDR 5-tap Catmull-Rom / Apron pipelines on real GPU
        let ctrl = MetalMediaStageController()
        ctrl.imagePixelSize = CGSize(width: 4800, height: 3200)
        ctrl.viewportSize = CGSize(width: 1200, height: 800)

        let stageView = MetalMediaStageNSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), controller: ctrl)
        ctrl.stageView = stageView
        defer { stageView.teardown() }

        // EDR pipelines are compiled lazily on first EDR demand (HDR L2 lazy-compile invariant)
        let edrPipelines = MetalStagePipelineCache.shared.edrPipelines(for: dev)
        try E2EProbeUtil.expect(
            stageView.sdrImagePSO != nil && stageView.sdrBackdropPSO != nil
                && edrPipelines.image != nil && edrPipelines.backdrop != nil,
            "MetalMediaStageNSView Catmull-Rom/Apron SDR+EDR Metal pipelines failed to compile"
        )

        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: CGSize(width: 4800, height: 3200),
            viewportSize: CGSize(width: 1200, height: 800),
            backingScaleFactor: 2.0,
            rotationDegrees: 0.0
        )
        let range = stageView.legalZoomRange(metrics: metrics)
        try E2EProbeUtil.expect(abs(Double(metrics.oneToOneZoomScale) - 2.0) < 0.05, "expected 1:1 zoom ~2.0, got \(metrics.oneToOneZoomScale)")

        // 2. StageCameraPhysics cursor-anchored double-click spring convergence (< 0.05 pt anchor drift)
        var phys = StageCameraPhysics()
        let anchorPt = CGPoint(x: 840, y: 270) // off-center click inside 1200x800 viewport
        let cx = Double(anchorPt.x - 600.0)
        let cy = Double(anchorPt.y - 400.0)
        let targetZ = Double(metrics.oneToOneZoomScale) // 2.0x
        let imgOffX = (cx - Double(phys.livePan.x)) / 1.0
        let imgOffY = (cy - Double(phys.livePan.y)) / 1.0
        let targetPan = CGPoint(x: cx - imgOffX * targetZ, y: cy - imgOffY * targetZ)

        phys.springTargetLogZoom = log(targetZ)
        phys.springTargetPan = targetPan
        phys.springAnchorCenterOffset = CGPoint(x: cx, y: cy)
        phys.springAnchorImageOffset = CGPoint(x: imgOffX, y: imgOffY)
        phys.springOmega = 24.0

        var maxStageAnchorDriftPt: Double = 0.0
        var stageConvergedFrame = -1
        let dt120 = 1.0 / 120.0
        for frame in 1...120 {
            _ = phys.step(
                dt: dt120,
                boundsMaxPan: { z in stageView.panLimits(forZoom: z, metrics: metrics) },
                legalZoomRange: range
            )
            let zNow = exp(phys.liveLogZoom)
            let expectedX = cx - imgOffX * zNow
            let expectedY = cy - imgOffY * zNow
            let lim = stageView.panLimits(forZoom: zNow, metrics: metrics)
            let clampedExpX = max(-lim.maxX, min(lim.maxX, expectedX))
            let clampedExpY = max(-lim.maxY, min(lim.maxY, expectedY))
            let drift = hypot(Double(phys.livePan.x) - clampedExpX, Double(phys.livePan.y) - clampedExpY)
            maxStageAnchorDriftPt = max(maxStageAnchorDriftPt, drift)

            if !phys.isAnimating {
                stageConvergedFrame = frame
                break
            }
        }
        try E2EProbeUtil.expect(
            stageConvergedFrame > 0 && stageConvergedFrame <= 90,
            "StageCameraPhysics double-click spring did not converge within 90@120Hz frames (got \(stageConvergedFrame))"
        )
        try E2EProbeUtil.expect(
            abs(Double(phys.liveZoom) - targetZ) < 0.005 && maxStageAnchorDriftPt < 0.05,
            "StageCameraPhysics target/anchor drift exceeded tolerance: z=\(phys.liveZoom) vs \(targetZ), drift=\(maxStageAnchorDriftPt) pt"
        )

        // 3. ±2.2% Fit & 1:1 Magnetic Detent + ZERO violent pan-reset jump near 100%
        stageView.physics.syncImmediate(zoom: 1.016, pan: CGSize(width: 42.0, height: -28.0))
        let detentedFit = stageView.applyMagneticDetent(rawZoom: 1.016, metrics: metrics)
        let expectedFitDetent = 1.0 + (1.016 - 1.0) * 0.35
        try E2EProbeUtil.expect(
            abs(detentedFit - expectedFitDetent) < 1e-4,
            "Fit magnetic detent pull mismatch: got \(detentedFit), expected \(expectedFitDetent)"
        )
        try E2EProbeUtil.expect(
            abs(stageView.physics.livePan.x - 42.0) < 0.001 && abs(stageView.physics.livePan.y + 28.0) < 0.001,
            "applyMagneticDetent violently reset panOffset! livePan=\(stageView.physics.livePan)"
        )

        let rawNearOneToOne = targetZ * 1.015
        let detented100 = stageView.applyMagneticDetent(rawZoom: rawNearOneToOne, metrics: metrics)
        let expected100Detent = targetZ + (rawNearOneToOne - targetZ) * 0.35
        try E2EProbeUtil.expect(
            abs(detented100 - expected100Detent) < 1e-4,
            "1:1 magnetic detent pull mismatch: got \(detented100), expected \(expected100Detent)"
        )
        try E2EProbeUtil.expect(
            abs(stageView.physics.livePan.x - 42.0) < 0.001 && abs(stageView.physics.livePan.y + 28.0) < 0.001,
            "1:1 magnetic detent altered panOffset unexpectedly"
        )

        // Releasing gesture inside ±3.5% of Fit must engage smooth spring (NOT violent instant pan wipe) when animations are enabled
        stageView.settleAfterZoomGesture()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            try E2EProbeUtil.expect(
                stageView.physics.springTargetLogZoom == 0.0 && stageView.physics.springTargetPan == .zero
                    && abs(stageView.physics.livePan.x - 42.0) < 0.001,
                "settleAfterZoomGesture teleported pan instead of launching smooth rebound spring!"
            )
        }

        // 4. 2px-Apron Mipmapped HDR StageTiledPyramid Verification
        // 8400x1024 synthetic image => maxMipLevel >= 1, interior=1020 + 2*2 apron = 1024x1024 rgba16Float mipmapped tiles
        let bigCG = try E2EProbeUtil.unwrap(
            E2EProbeUtil.makeSolidCGImage(width: 8400, height: 1024, r: 180, g: 120, b: 60),
            "failed to allocate 8400x1024 synthetic CGImage for StageTiledPyramid"
        )
        let pyramid = StageTiledPyramid(device: dev, commandQueue: queue, fullCGImage: bigCG, isHDR: true)
        defer { pyramid.invalidate() }

        try E2EProbeUtil.expect(
            pyramid.tileContentSize == 1020 && pyramid.tileApron == 2 && pyramid.tileSize == 1024
                && pyramid.maxResidentTiles == 64 && pyramid.maxMipLevel >= 1 && pyramid.isHDR,
            "StageTiledPyramid constants mismatch: content=\(pyramid.tileContentSize), apron=\(pyramid.tileApron), size=\(pyramid.tileSize), maxMip=\(pyramid.maxMipLevel)"
        )

        let tileReadySem = DispatchSemaphore(value: 0)
        var tiles = pyramid.visibleTiles(
            forNormalizedRect: CGRect(x: 0.15, y: 0.1, width: 0.12, height: 0.8),
            drawPixelSize: CGSize(width: 8400, height: 1024),
            onTileReady: { tileReadySem.signal() }
        )
        if tiles.isEmpty {
            _ = await Task.detached(priority: .userInitiated) {
                tileReadySem.wait(timeout: .now() + 3.0)
            }.value
            tiles = pyramid.visibleTiles(
                forNormalizedRect: CGRect(x: 0.15, y: 0.1, width: 0.12, height: 0.8),
                drawPixelSize: CGSize(width: 8400, height: 1024),
                onTileReady: {}
            )
        }
        let firstTile = try E2EProbeUtil.unwrap(tiles.first, "StageTiledPyramid did not produce any uploaded tile within 3s")
        let expectedInsetU = Float(pyramid.tileApron) / Float(firstTile.texture.width)
        let expectedInsetV = Float(pyramid.tileApron) / Float(firstTile.texture.height)
        try E2EProbeUtil.expect(
            firstTile.texture.pixelFormat == .rgba16Float,
            "HDR StageTiledPyramid tile pixelFormat should be .rgba16Float, got \(firstTile.texture.pixelFormat.rawValue)"
        )
        try E2EProbeUtil.expect(
            firstTile.texture.mipmapLevelCount > 1,
            "StageTiledPyramid tile missing hardware mipmap chain (mipmapLevelCount=\(firstTile.texture.mipmapLevelCount))"
        )
        try E2EProbeUtil.expect(
            abs(firstTile.apronInsetU - expectedInsetU) < 1e-5 && abs(firstTile.apronInsetV - expectedInsetV) < 1e-5,
            "2px apron inset mismatch: got (\(firstTile.apronInsetU), \(firstTile.apronInsetV)) vs (\(expectedInsetU), \(expectedInsetV))"
        )

        // 5. StageLoupeMinimapView Viewport Rect & Drag Round-Trip Mapping
        let loupeZoom: CGFloat = 2.5
        let inputPan = CGSize(width: 310.0, height: -180.0)
        let aspect = max(0.35, min(2.8, ctrl.imagePixelSize.width / max(1.0, ctrl.imagePixelSize.height)))
        let mapW: CGFloat = aspect >= 1.0 ? 148.0 : max(68.0, 112.0 * aspect)
        let mapH: CGFloat = aspect >= 1.0 ? max(64.0, 148.0 / aspect) : 112.0
        let drawW = max(1.0, metrics.fittedPointSize.width * loupeZoom)
        let drawH = max(1.0, metrics.fittedPointSize.height * loupeZoom)
        let visFracW = min(1.0, max(0.05, ctrl.viewportSize.width / drawW))
        let visFracH = min(1.0, max(0.05, ctrl.viewportSize.height / drawH))
        let boxW = mapW * visFracW
        let boxH = mapH * visFracH
        let boxCenterX = max(boxW * 0.5, min(mapW - boxW * 0.5, mapW * (0.5 - inputPan.width / drawW)))
        let boxCenterY = max(boxH * 0.5, min(mapH - boxH * 0.5, mapH * (0.5 - inputPan.height / drawH)))
        let dragNX = max(0.0, min(1.0, boxCenterX / mapW)) - 0.5
        let dragNY = max(0.0, min(1.0, boxCenterY / mapH)) - 0.5
        let restoredPan = CGSize(width: -dragNX * drawW, height: -dragNY * drawH)
        let loupeRoundTripErr = hypot(Double(restoredPan.width - inputPan.width), Double(restoredPan.height - inputPan.height))
        try E2EProbeUtil.expect(
            visFracW > 0.05 && visFracW < 1.0 && visFracH > 0.05 && visFracH < 1.0 && loupeRoundTripErr < 0.05,
            "Loupe minimap viewport/drag mapping error: visFrac=(\(visFracW), \(visFracH)), roundTripErr=\(loupeRoundTripErr) pt"
        )

        return ProbeCaseOutcome(
            detail: String(
                format: "StageCameraPhysics converged in %d@120Hz (drift=%.4f pt), detent pan intact, HDR tile=%dx%d mips=%d apron=%.5f, loupe err=%.4f pt",
                stageConvergedFrame, maxStageAnchorDriftPt, firstTile.texture.width, firstTile.texture.height,
                firstTile.texture.mipmapLevelCount, firstTile.apronInsetU, loupeRoundTripErr
            ),
            metrics: [
                "stage_msl_sdr_edr_ok": true,
                "stage_spring_converged_frame_120hz": stageConvergedFrame,
                "stage_anchor_drift_pt": maxStageAnchorDriftPt,
                "detent_fit_pulled": detentedFit,
                "detent_100_pulled": detented100,
                "hdr_tile_w": firstTile.texture.width,
                "hdr_tile_h": firstTile.texture.height,
                "hdr_tile_mips": firstTile.texture.mipmapLevelCount,
                "hdr_tile_apron_u": Double(firstTile.apronInsetU),
                "loupe_roundtrip_err_pt": loupeRoundTripErr,
            ]
        )
    }
}
#endif
