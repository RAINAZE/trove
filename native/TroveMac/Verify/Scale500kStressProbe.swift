#if TROVE_VERIFY
import AppKit
import CTroveFFI
import Foundation
import Metal
import QuartzCore
import SQLite3

private let scaleSqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Real 500,000-item end-to-end scale & stress probe verifying:
/// 1) V4 `f64` Y coordinate precision beyond the 16.77M Float32 cliff (`2^24`), camera-relative rendering, `item_uid`, `ext_code`, `focal_x/y`;
/// 2) O(Δ) `< 1.0 ms` `MediaDecodePipeline.rebindDelta` via `trove_lib_delta_since_rev`;
/// 3) Single-call viewport `trove_items_captions_slab` batch fetch;
/// 4) Pure-Rust mmap `TroveVecIndexHandle` (`trove_vec_*`) Scope-Aware RRF with 0 out-of-scope leaks;
/// 5) Paged L0 ASTC 8x8 / L1 / L2 GPU memory budget governance (`<= 512 MiB` L0 cap);
/// 6) 120Hz (`< 8.33 ms`) offscreen Metal render frame timing across top / mid / >20M deep-bottom scroll positions.
func runScale500kStressProbe(itemCount: Int = 500_000, outPath: String?, profileWall: Bool = false) -> Int32 {
    let targetCount = max(10_000, itemCount)
    let fm = FileManager.default
    let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("trove_scale500k_\(ProcessInfo.processInfo.processIdentifier)_\(UUID().uuidString.prefix(8))", isDirectory: true)
    let stateDir = tmpRoot.appendingPathComponent("state", isDirectory: true)
    let cacheDir = tmpRoot.appendingPathComponent("libindex", isDirectory: true)
    let thumbDir = tmpRoot.appendingPathComponent("thumbcache", isDirectory: true)
    let vecDir = tmpRoot.appendingPathComponent("vecindex", isDirectory: true)
    let libURL = tmpRoot.appendingPathComponent("Scale500k.trovelib", isDirectory: true)

    try? fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
    try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    try? fm.createDirectory(at: thumbDir, withIntermediateDirectories: true)
    try? fm.createDirectory(at: vecDir, withIntermediateDirectories: true)
    setenv("TROVE_STATE_DIR", stateDir.path, 1)
    defer { try? fm.removeItem(at: tmpRoot) }

    func emitAndExit(report: [String: Any], passed: Bool) -> Int32 {
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8)
        {
            if let outPath, !outPath.isEmpty {
                let outURL = URL(fileURLWithPath: outPath)
                try? fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: outURL, options: .atomic)
            }
            print(text)
            fflush(stdout)
        }
        return passed ? 0 : 1
    }

    // --- 1. Create real managed .trovelib (Schema v2) & bulk-seed 500,000 rows ---
    let tSeed0 = CFAbsoluteTimeGetCurrent()
    guard let created = TroveLibraryHandle.createManagedLibrary(path: libURL.path, name: "Scale500k"),
          (created["status"] as? String) == "success"
    else {
        return emitAndExit(report: ["passed": false, "error": "createManagedLibrary failed"], passed: false)
    }

    let catalogPath = libURL.appendingPathComponent("catalog.sqlite").path
    let expectedHeroCount = targetCount / 50
    let seededOk: Bool = {
        var db: OpaquePointer?
        guard sqlite3_open_v2(catalogPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            return false
        }
        defer { sqlite3_close(db) }

        func execSQL(_ sql: String) -> Bool {
            sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
        }

        guard execSQL("PRAGMA synchronous = OFF; PRAGMA journal_mode = MEMORY; PRAGMA temp_store = MEMORY; PRAGMA foreign_keys = OFF;"),
              execSQL("BEGIN TRANSACTION;")
        else { return false }

        // Seed 2 tags (`hero`, `landscape`) for filtered & __count_only__ tests
        guard execSQL("INSERT INTO tags(id, name, name_lower, is_starred, in_history, updated_at_ms) VALUES (1, 'hero', 'hero', 1, 1, 1700000000000), (2, 'landscape', 'landscape', 0, 1, 1700000000000);")
        else { return false }

        let insertAssetSQL = """
        INSERT INTO assets(
            id, root_id, rel_path, name, ext, width, height, size_bytes,
            btime_ms, mtime_ms, file_mtime_ns, star, triage, is_deleted, is_missing,
            url, annotation, dominant_rgb, media_flags, focal_x, focal_y
        ) VALUES (?1, 'managed', ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?8, ?9, ?10, 0, 0, 0, '', '', ?11, ?12, ?13, ?14);
        """
        let insertTagSQL = "INSERT INTO asset_tags(asset_id, tag_id, is_shadow) VALUES (?1, 1, 0);"

        var assetStmt: OpaquePointer?
        var tagStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, insertAssetSQL, -1, &assetStmt, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, insertTagSQL, -1, &tagStmt, nil) == SQLITE_OK,
              let assetStmt, let tagStmt
        else {
            if let assetStmt { sqlite3_finalize(assetStmt) }
            if let tagStmt { sqlite3_finalize(tagStmt) }
            return false
        }
        defer {
            sqlite3_finalize(assetStmt)
            sqlite3_finalize(tagStmt)
        }

        let exts = ["jpg", "png", "webp", "heic", "raf", "mp4", "glb", "ttf", "wav"]
        let widths: [Double] = [1600, 1200, 1440, 1080, 1920, 1280]
        let heights: [Double] = [2000, 1800, 1600, 1920, 1440, 1760]
        let rgbs: [Int64] = [0xDC323C, 0x28AA5A, 0x3C5ADC, 0xB450C8, 0xE6A832, 0x32B4C8]
        let baseTs: Int64 = 1_700_000_000_000

        for i in 0..<targetCount {
            let id = String(format: "S%07d", i)
            let shard = String(format: "%02x", i & 0xFF)
            let ext = exts[i % exts.count]
            let name = "asset_\(i)"
            let rel = "\(shard)/\(id)_\(name).\(ext)"
            let w = widths[i % widths.count]
            let h = heights[(i / 3) % heights.count]
            let sz = Int64(120_000 + (i % 500) * 1024)
            let ts = baseTs + Int64(i) * 1000
            let star = Int64(i % 6)
            let rgb = rgbs[i % rgbs.count]
            let mflags: Int64 = (ext == "raf") ? 8 : ((ext == "heic") ? 2 : 0)
            let fx = (i % 4 == 0) ? 0.35 : 0.50
            let fy = (i % 4 == 0) ? 0.25 : 0.50

            sqlite3_reset(assetStmt)
            sqlite3_bind_text(assetStmt, 1, id, -1, scaleSqliteTransient)
            sqlite3_bind_text(assetStmt, 2, rel, -1, scaleSqliteTransient)
            sqlite3_bind_text(assetStmt, 3, name, -1, scaleSqliteTransient)
            sqlite3_bind_text(assetStmt, 4, ext, -1, scaleSqliteTransient)
            sqlite3_bind_double(assetStmt, 5, w)
            sqlite3_bind_double(assetStmt, 6, h)
            sqlite3_bind_int64(assetStmt, 7, sz)
            sqlite3_bind_int64(assetStmt, 8, ts)
            sqlite3_bind_int64(assetStmt, 9, ts * 1_000_000)
            sqlite3_bind_int64(assetStmt, 10, star)
            sqlite3_bind_int64(assetStmt, 11, rgb)
            sqlite3_bind_int64(assetStmt, 12, mflags)
            sqlite3_bind_double(assetStmt, 13, fx)
            sqlite3_bind_double(assetStmt, 14, fy)
            if sqlite3_step(assetStmt) != SQLITE_DONE {
                return false
            }

            if i % 50 == 0 {
                sqlite3_reset(tagStmt)
                sqlite3_bind_text(tagStmt, 1, id, -1, scaleSqliteTransient)
                if sqlite3_step(tagStmt) != SQLITE_DONE {
                    return false
                }
            }
        }

        guard execSQL("COMMIT;"),
              execSQL("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA fullfsync = OFF; PRAGMA checkpoint_fullfsync = OFF; PRAGMA foreign_keys = ON;")
        else { return false }
        return true
    }()
    let seedMs = (CFAbsoluteTimeGetCurrent() - tSeed0) * 1000.0
    guard seededOk else {
        return emitAndExit(report: ["passed": false, "error": "SQLite 500k bulk seed failed"], passed: false)
    }

    // --- 2. Open 500k .trovelib + Query + Zero-Alloc __count_only__ ---
    let tOpen0 = CFAbsoluteTimeGetCurrent()
    guard let lib = TroveLibraryHandle(path: libURL.path, cacheDir: cacheDir.path) else {
        let err = TroveLibraryHandle.lastError()?.displayText ?? "unknown"
        return emitAndExit(report: ["passed": false, "error": "open 500k library failed: \(err)"], passed: false)
    }
    let openMs = (CFAbsoluteTimeGetCurrent() - tOpen0) * 1000.0

    let tQuery0 = CFAbsoluteTimeGetCurrent()
    guard let qh = lib.runQueryV2(sort: "btime_desc") else {
        return emitAndExit(report: ["passed": false, "error": "runQueryV2 failed"], passed: false)
    }
    let queryAllMs = (CFAbsoluteTimeGetCurrent() - tQuery0) * 1000.0

    let tCnt0 = CFAbsoluteTimeGetCurrent()
    let heroCount = lib.queryMatchCount(tag: "hero") ?? -1
    let countOnlyMs = (CFAbsoluteTimeGetCurrent() - tCnt0) * 1000.0

    // --- 3. V4 f64 Y Large-Coordinate Precision (> 16.77M Float32 cliff) ---
    let offW = 1440
    let offH = 900
    let beforeLayoutMB = profileWall ? verifyCurrentProcessRssMb() : 0
    let tLay0 = CFAbsoluteTimeGetCurrent()
    guard let layV4 = lib.computeLayoutV4(
        query: qh,
        viewportWidth: Float(offW),
        cardWidth: 220,
        gapX: 12,
        gapY: 14,
        captionHeight: 28,
        padX: 16,
        padTop: 14,
        padBottom: 24,
        sectionHeaderHeight: 34,
        mode: .masonry,
        groupBy: .none
    ) else {
        return emitAndExit(report: ["passed": false, "error": "computeLayoutV4 failed"], passed: false)
    }
    let layoutV4Ms = (CFAbsoluteTimeGetCurrent() - tLay0) * 1000.0

    let afterLayoutMB = profileWall ? verifyCurrentProcessRssMb() : 0
    let totalHeight64 = layV4.totalHeight64
    let float32Cliff: Double = 16_777_216.0 // 2^24
    let exceedsF32Cliff = totalHeight64 > float32Cliff
    let deepScrollY64 = max(0.0, totalHeight64 - Double(offH))

    var deepVisibleIndices: [UInt32] = []
    var nonZeroUidCount = 0
    var validExtCodeCount = 0
    var validDomainCount = 0
    var maxF32QuantError: Double = 0.0
    var maxCameraRelativeError: Double = 0.0
    var tailHasSubPtPrecision = false

    let abiLayoutSizesOk = MemoryLayout<TroveCardRectV4>.size == 72
        && MemoryLayout<TroveCardRect>.size == 52
        && MemoryLayout<TroveLayoutParamsV3>.size == 40
        && MediaKind.model3d.rawValue == 8

    var seenModel3d = false
    var seenTypography = false
    var seenAudio = false
    layV4.withRectsV4 { buf in
        let sampleN = min(buf.count, 32)
        for i in 0..<sampleN {
            let r = buf[i]
            if r.media_kind == MediaKind.model3d.rawValue && r.assetDomain == .spatial3d {
                seenModel3d = true
            }
            if r.assetDomain == .typography && r.cardGrammar == .fontSpecimen {
                seenTypography = true
            }
            if r.assetDomain == .audioSound && r.cardGrammar == .audioWaveform {
                seenAudio = true
            }
        }
    }

    let tVis0 = CFAbsoluteTimeGetCurrent()
    layV4.forEachVisibleRectV4(
        minY: deepScrollY64,
        maxY: deepScrollY64 + Double(offH)
    ) { _, r in
        deepVisibleIndices.append(r.item_idx)
        if r.item_uid != 0 { nonZeroUidCount += 1 }
        if TroveExtCodeTable.uppercasedExt(for: r.ext_code) != nil { validExtCodeCount += 1 }
        if r.assetDomain != .unknown { validDomainCount += 1 }
        let f32Err = abs(Double(Float(r.y)) - r.y)
        if f32Err > maxF32QuantError { maxF32QuantError = f32Err }
        let camRelExact = r.y - deepScrollY64
        let camRelF32 = Double(Float(camRelExact))
        let camErr = abs(camRelF32 - camRelExact)
        if camErr > maxCameraRelativeError { maxCameraRelativeError = camErr }
        if r.y > float32Cliff && abs(r.y - r.y.rounded()) > 1e-4 {
            tailHasSubPtPrecision = true
        }
    }
    let deepSpatialQueryMs = (CFAbsoluteTimeGetCurrent() - tVis0) * 1000.0
    let taxonomyV4Ok = abiLayoutSizesOk && seenModel3d && seenTypography && seenAudio
        && validDomainCount == deepVisibleIndices.count
    let f64PrecisionOk = layV4.isV4
        && layV4.count == targetCount
        && !deepVisibleIndices.isEmpty
        && nonZeroUidCount == deepVisibleIndices.count
        && validExtCodeCount == deepVisibleIndices.count
        && taxonomyV4Ok
        && maxCameraRelativeError < 0.001
        && (!exceedsF32Cliff || tailHasSubPtPrecision || maxF32QuantError > 0.0)

    // --- 4. Single-Call Viewport captions_slab & #78 card_meta_slab Benchmark ---
    let slabSampleIndices = Array(deepVisibleIndices.prefix(48))
    var slabTimes: [Double] = []
    slabTimes.reserveCapacity(100)
    var slabOutputCount = 0
    var slabNonEmpty = false
    for _ in 0..<100 {
        let t0 = CFAbsoluteTimeGetCurrent()
        let caps = lib.itemCaptionsSlab(itemIndices: slabSampleIndices, includeName: true, includeDims: true, includeSize: true)
        slabTimes.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        slabOutputCount = caps.count
        slabNonEmpty = caps.allSatisfy { !$0.isEmpty }
    }
    slabTimes.sort()
    let captionsSlabP50Ms = verifyPercentile(slabTimes, 0.50)
    let captionsSlabP99Ms = verifyPercentile(slabTimes, 0.99)

    var cardMetaTimes: [Double] = []
    cardMetaTimes.reserveCapacity(20)
    var cardMetaOutCount = 0
    for _ in 0..<20 {
        let t0 = CFAbsoluteTimeGetCurrent()
        let metas = lib.itemsCardMetaSlab(itemIndices: slabSampleIndices, fieldsMask: CardMetaSlabMask.all)
        cardMetaTimes.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        cardMetaOutCount = metas.count
    }
    cardMetaTimes.sort()
    let cardMetaSlabP50Ms = verifyPercentile(cardMetaTimes, 0.50)
    let cardMetaSlabP99Ms = verifyPercentile(cardMetaTimes, 0.99)

    // --- 5. MediaDecodePipeline Bind + O(Δ) < 1.0 ms rebindDelta ---
    guard let dev = TroveMetalCapabilities.sharedDevice,
          let renderer = MetalWallRenderer(device: dev)
    else {
        return emitAndExit(report: ["passed": false, "error": "Metal device unavailable"], passed: false)
    }
    renderer.enableVisualAudit = true
    defer { renderer.drainInFlightFrames() }

    let pipeline = MediaDecodePipeline(device: dev, diskCacheDir: thumbDir)
    let tBind0 = CFAbsoluteTimeGetCurrent()
    pipeline.bindLibrary(lib, libPath: libURL.path, clearDiskCache: true)
    let bind500kMs = (CFAbsoluteTimeGetCurrent() - tBind0) * 1000.0

    guard let pinning = verifyInboxBatchIDs(lib: lib, query: qh, pipeline: pipeline) else {
        return emitAndExit(report: ["passed": false, "error": "Inbox IDs unavailable or reordered"], passed: false)
    }

    var rebindTimes: [Double] = []
    var deltaNonResetCount = 0
    var deltaMaxChangedIndices = 0
    for step in 0..<10 {
        let targetIdx = UInt32(step * 1000)
        guard let targetId = lib.itemId(itemIdx: targetIdx) else { continue }
        let revBefore = lib.rev
        _ = lib.updateItems(ids: [targetId], spec: ["star": (step % 5) + 1], journalDir: nil)
        if let delta = lib.deltaSinceRev(revBefore), !delta.fullReset {
            deltaNonResetCount += 1
            deltaMaxChangedIndices = max(deltaMaxChangedIndices, delta.changedIndices.count)
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        pipeline.rebindDelta(lib: lib, sinceRev: revBefore)
        rebindTimes.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
    }
    rebindTimes.sort()
    let rebindDeltaP50Ms = verifyPercentile(rebindTimes, 0.50)
    let rebindDeltaP95Ms = verifyPercentile(rebindTimes, 0.95)

    let beforeVectorsMB = profileWall ? verifyCurrentProcessRssMb() : 0

    // --- 6. Pure-Rust mmap VecIndex Scope-Aware RRF Benchmark ---
    let vecCount = min(50_000, targetCount)
    let vecDim = 768
    guard let vecIdx = TroveVecIndexHandle(indexDir: vecDir.path, dim: UInt32(vecDim)) else {
        return emitAndExit(report: ["passed": false, "error": "TroveVecIndexHandle init failed"], passed: false)
    }
    defer { vecIdx.close() }

    let tVecBuild0 = CFAbsoluteTimeGetCurrent()
    var plantedUid: UInt64 = 0
    var plantedVec = [Float](repeating: 0, count: vecDim)
    var scopedUids: [UInt64] = []
    scopedUids.reserveCapacity(5000)

    let batchSz = 5000
    var batchUids = [UInt64]()
    batchUids.reserveCapacity(batchSz)
    var batchVecs = [Float](repeating: 0, count: batchSz * vecDim)

    for base in stride(from: 0, to: vecCount, by: batchSz) {
        let curN = min(batchSz, vecCount - base)
        batchUids.removeAll(keepingCapacity: true)
        if batchVecs.count != curN * vecDim {
            batchVecs = [Float](repeating: 0, count: curN * vecDim)
        }
        for j in 0..<curN {
            let idx = base + j
            let uid = TroveLibraryHandle.itemUid(forId: String(format: "S%07d", idx))
            batchUids.append(uid)
            if idx % 10 == 0 && scopedUids.count < 5000 {
                scopedUids.append(uid)
            }
            // Deterministic pseudo-random unit-norm vector
            let rowOff = j * vecDim
            var normSq: Float = 0
            var state = uid ^ 0x9E37_79B9_7F4A_7C15
            for d in 0..<vecDim {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                let v = Float(Int32(bitPattern: UInt32(truncatingIfNeeded: state >> 32))) / Float(Int32.max)
                batchVecs[rowOff + d] = v
                normSq += v * v
            }
            let invNorm = 1.0 / max(1e-6, sqrt(normSq))
            for d in 0..<vecDim {
                batchVecs[rowOff + d] *= invNorm
            }
            if idx == 12340 {
                plantedUid = uid
                plantedVec = Array(batchVecs[rowOff..<(rowOff + vecDim)])
            }
        }
        _ = vecIdx.upsertBatch(itemUids: batchUids, vectorsFlat: batchVecs)
    }
    _ = vecIdx.compact()
    let vecBuildMs = (CFAbsoluteTimeGetCurrent() - tVecBuild0) * 1000.0
    let vecStats = vecIdx.stats()

    let allowedSet = Set(scopedUids)
    // Pure scoped vector query: plantedUid MUST rank #1 with cosine > 0.99 and 0 scope leaks.
    let pureVecHits = vecIdx.searchScopedRRF(
        queryVec: plantedVec,
        topK: 30,
        coarseK: 1024,
        minScore: nil,
        allowedUids: scopedUids,
        lexicalUids: nil
    )
    let pureVecTop1Ok = (pureVecHits.first?.itemUid == plantedUid) && ((pureVecHits.first?.cosine ?? 0) > 0.99)
    var vecScopeLeaks = pureVecHits.filter { !allowedSet.contains($0.itemUid) }.count

    // Hybrid RRF query: plantedUid is in both vector top-1 and lexical hits -> MUST rank #1 with 0 scope leaks.
    var lexicalUids = Array(scopedUids.prefix(19))
    lexicalUids.append(plantedUid)
    var vecTimes: [Double] = []
    vecTimes.reserveCapacity(20)
    var vecPlantedHitTop1 = false
    for _ in 0..<20 {
        let t0 = CFAbsoluteTimeGetCurrent()
        let hits = vecIdx.searchScopedRRF(
            queryVec: plantedVec,
            topK: 60,
            coarseK: 1024,
            minScore: nil,
            allowedUids: scopedUids,
            lexicalUids: lexicalUids
        )
        vecTimes.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        for h in hits where !allowedSet.contains(h.itemUid) {
            vecScopeLeaks += 1
        }
        if pureVecTop1Ok && hits.first?.itemUid == plantedUid {
            vecPlantedHitTop1 = true
        }
    }
    vecTimes.sort()
    let vecRrfP50Ms = verifyPercentile(vecTimes, 0.50)
    let vecRrfP99Ms = verifyPercentile(vecTimes, 0.99)

    // --- 7. Paged L0/L1/L2 GPU Memory Budget Governance & 120Hz Offscreen Metal Render ---
    let l0Store = pipeline.l0Store
    let l0IsBC7 = l0Store?.isBC7Backend ?? false
    let l0BlockSize = l0Store?.blockSize ?? 0
    let l0CellPx = l0Store?.cellPx ?? 0
    let l0TileBytes = l0Store?.tileBytes ?? 0
    let l0MaxSlices = l0Store?.maxGpuSlices ?? 0
    let l0GpuBytes = l0Store?.gpuBytes ?? 0
    let l1GpuBytes = pipeline.l1Pool.gpuBytes
    let l2HeapBytes = pipeline.l2Heaps.reduce(0) { $0 + $1.size }
    let totalGpuMb = Double(l0GpuBytes + l1GpuBytes + l2HeapBytes) / (1024.0 * 1024.0)
    let l0MaxBudgetMb = Double(l0MaxSlices * 256 * l0TileBytes) / (1024.0 * 1024.0)
    let l0BackendGeometryOk: Bool = l0IsBC7
        ? (l0BlockSize == 4 && l0CellPx == 64 && l0TileBytes == 5440)
        : (l0BlockSize == 8 && l0CellPx == 128 && l0TileBytes == 5440)
    let memoryBudgetOk = l0BackendGeometryOk
        && (l0MaxBudgetMb <= 512.0)
        && (l2HeapBytes <= pipeline.l2HeapSegmentBytes * pipeline.maxL2HeapSegments)

    let tDesc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm_srgb, width: offW, height: offH, mipmapped: false
    )
    tDesc.usage = [.renderTarget, .shaderRead]
    tDesc.storageMode = .private
    guard let offTarget = dev.makeTexture(descriptor: tDesc) else {
        return emitAndExit(report: ["passed": false, "error": "offscreen render target creation failed"], passed: false)
    }
    defer { _ = offTarget.setPurgeableState(.empty) }

    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = offTarget
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MetalWallRenderer.linearClearColor(isDark: true)
    let accentVec = MetalWallRenderer.accentLinearVector(from: .controlAccentColor)

    var frameTimes: [Double] = []
    let frameCount = profileWall ? 600 : 60
    frameTimes.reserveCapacity(frameCount)
    var encodeTimes: [Double] = []
    var gpuTimes: [Double] = []
    encodeTimes.reserveCapacity(frameCount)
    gpuTimes.reserveCapacity(frameCount)
    var deepBottomCardsRendered = 0
    let baseT = CACurrentMediaTime()

    for frame in 0..<frameCount {
        let f = frame % 60
        let sy64: Double
        if f < 20 {
            sy64 = Double(f) * 240.0
        } else if f < 40 {
            sy64 = (totalHeight64 * 0.5) + Double(f - 20) * 240.0
        } else {
            sy64 = max(0.0, deepScrollY64 - Double(59 - f) * 180.0)
        }
        let t0 = CACurrentMediaTime()
        autoreleasepool {
            renderer.beginFrameWait()
            guard let cb = renderer.commandQueue.makeCommandBuffer() else {
                renderer.cancelFrameWait()
                return
            }
            let fSeq = renderer.nextFrameNumber()
            pipeline.encodeFrameUploadsAndSync(
                commandBuffer: cb,
                ringSlot: renderer.activeRingSlot,
                currentFrame: fSeq,
                completedFrame: renderer.completedFrameNumber
            )
            guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else {
                renderer.signalFrameCompletion(commandBuffer: cb, frameNumber: fSeq)
                cb.commit()
                return
            }
            renderer.signalFrameCompletion(commandBuffer: cb, frameNumber: fSeq)
            let l0Tex = pipeline.l0ArrayTexture
            let l1Tex = pipeline.l1ArrayTexture
            _ = pipeline.beginFrameIndexLookup { lookupByIdx in
                renderer.encodePass(
                    encoder: enc,
                    viewportSize: CGSize(width: offW, height: offH),
                    backingScale: 2.0,
                    scrollY: Float(sy64),
                    scrollY64: sy64,
                    layout: layV4,
                    mode: .masonry,
                    gridFitMode: .fit,
                    isDark: true,
                    accentLinear: accentVec,
                    selected: [],
                    hovered: nil,
                    marqueeViewportRect: nil,
                    nowTime: baseT + Double(frame) * 0.00833,
                    l0ArrayTexture: l0Tex,
                    l1ArrayTexture: l1Tex,
                    textureForCard: { rect, bucket in
                        lookupByIdx(rect.item_idx, bucket)?.binding
                    }
                )
            }
            enc.endEncoding()
            if profileWall {
                encodeTimes.append((CACurrentMediaTime() - t0) * 1000)
            }
            cb.commit()
            cb.waitUntilCompleted()
            if profileWall, cb.gpuEndTime > cb.gpuStartTime {
                gpuTimes.append((cb.gpuEndTime - cb.gpuStartTime) * 1000)
            }
        }
        let dtMs = (CACurrentMediaTime() - t0) * 1000.0
        frameTimes.append(dtMs)
        if f >= 40 {
            deepBottomCardsRendered = max(deepBottomCardsRendered, renderer.lastFrameAudit.totalCards)
        }
    }
    frameTimes.sort()
    let renderP50Ms = verifyPercentile(frameTimes, 0.50)
    let renderP99Ms = verifyPercentile(frameTimes, 0.99)
    let rssMb = (verifyCurrentProcessRssMb() * 100.0).rounded() / 100.0

    let passed = (lib.itemCount == targetCount)
        && (qh.total == targetCount)
        && (heroCount == expectedHeroCount)
        && f64PrecisionOk
        && (targetCount < 500_000 || exceedsF32Cliff)
        && (deltaNonResetCount == 10)
        && (deltaMaxChangedIndices <= 4)
        && (rebindDeltaP50Ms < 1.0)
        && (slabOutputCount == slabSampleIndices.count && slabNonEmpty)
        && (cardMetaOutCount == slabSampleIndices.count && cardMetaSlabP50Ms < 0.5)
        && (vecStats?.aliveCount == vecCount)
        && (vecScopeLeaks == 0)
        && vecPlantedHitTop1
        && memoryBudgetOk
        && (deepBottomCardsRendered > 0)
        && (renderP50Ms < 8.33)
        && (renderP99Ms < 16.67)

    let v4LayoutReport: [String: Any] = [
        "compute_ms": (layoutV4Ms * 100.0).rounded() / 100.0,
        "total_height_f64": (totalHeight64 * 100.0).rounded() / 100.0,
        "exceeds_f32_16_77m_cliff": exceedsF32Cliff,
        "deep_scroll_y64": (deepScrollY64 * 100.0).rounded() / 100.0,
        "deep_spatial_query_ms": (deepSpatialQueryMs * 1000.0).rounded() / 1000.0,
        "deep_visible_cards": deepVisibleIndices.count,
        "max_f32_quant_error_pt": (maxF32QuantError * 10000.0).rounded() / 10000.0,
        "max_camera_relative_error_pt": (maxCameraRelativeError * 100000.0).rounded() / 100000.0,
        "precision_ok": f64PrecisionOk,
    ]
    let rebindDeltaReport: [String: Any] = [
        "bind_500k_ms": (bind500kMs * 100.0).rounded() / 100.0,
        "non_reset_count": deltaNonResetCount,
        "max_changed_indices": deltaMaxChangedIndices,
        "p50_ms": rebindDeltaP50Ms,
        "p95_ms": rebindDeltaP95Ms,
    ]
    let captionsSlabReport: [String: Any] = [
        "batch_size": slabSampleIndices.count,
        "output_count": slabOutputCount,
        "all_non_empty": slabNonEmpty,
        "p50_ms": captionsSlabP50Ms,
        "p99_ms": captionsSlabP99Ms,
    ]
    let cardMetaSlabReport: [String: Any] = [
        "batch_size": slabSampleIndices.count,
        "output_count": cardMetaOutCount,
        "p50_ms": cardMetaSlabP50Ms,
        "p99_ms": cardMetaSlabP99Ms,
    ]
    let taxonomyV4Report: [String: Any] = [
        "v4_rect_bytes": MemoryLayout<TroveCardRectV4>.size,
        "v3_rect_bytes": MemoryLayout<TroveCardRect>.size,
        "model3d_raw": Int(MediaKind.model3d.rawValue),
        "seen_model3d": seenModel3d,
        "seen_typography": seenTypography,
        "seen_audio": seenAudio,
        "valid_domains": validDomainCount,
        "ok": taxonomyV4Ok,
    ]
    let vecIndexReport: [String: Any] = [
        "indexed_vectors": vecStats?.aliveCount ?? 0,
        "dim": vecDim,
        "build_and_compact_ms": (vecBuildMs * 100.0).rounded() / 100.0,
        "binary_bytes": vecStats?.binaryBytes ?? 0,
        "mmap_bytes": vecStats?.mmapBytes ?? 0,
        "scope_size": scopedUids.count,
        "scope_leaks": vecScopeLeaks,
        "planted_top1_hit": vecPlantedHitTop1,
        "rrf_p50_ms": vecRrfP50Ms,
        "rrf_p99_ms": vecRrfP99Ms,
    ]
    let gpuMemoryReport: [String: Any] = [
        "l0_backend": l0IsBC7 ? "bc7" : "astc",
        "l0_astc_block_size": l0BlockSize,
        "l0_cell_px": l0CellPx,
        "l0_tile_bytes": l0TileBytes,
        "l0_max_gpu_slices": l0MaxSlices,
        "l0_max_budget_mb": (l0MaxBudgetMb * 100.0).rounded() / 100.0,
        "l0_gpu_mb": ((Double(l0GpuBytes) / (1024.0 * 1024.0)) * 100.0).rounded() / 100.0,
        "l1_gpu_mb": ((Double(l1GpuBytes) / (1024.0 * 1024.0)) * 100.0).rounded() / 100.0,
        "l2_heap_mb": ((Double(l2HeapBytes) / (1024.0 * 1024.0)) * 100.0).rounded() / 100.0,
        "total_gpu_mb": (totalGpuMb * 100.0).rounded() / 100.0,
        "process_phys_footprint_mb": rssMb,
        "budget_ok": memoryBudgetOk,
    ]
    let render120HzReport: [String: Any] = [
        "frames": frameTimes.count,
        "deep_bottom_cards_rendered": deepBottomCardsRendered,
        "p50_ms": renderP50Ms,
        "p99_ms": renderP99Ms,
        "within_120hz_budget_p50": renderP50Ms < 8.33,
    ]
    var report: [String: Any] = [
        "passed": passed,
        "item_count": lib.itemCount,
        "seed_ms": (seedMs * 100.0).rounded() / 100.0,
        "open_500k_ms": (openMs * 100.0).rounded() / 100.0,
        "query_all_500k_ms": (queryAllMs * 100.0).rounded() / 100.0,
        "count_only_hero_count": heroCount,
        "count_only_ms": (countOnlyMs * 1000.0).rounded() / 1000.0,
        "v4_layout": v4LayoutReport,
        "rebind_delta": rebindDeltaReport,
        "inbox_batch_p50_ms": pinning,
        "captions_slab": captionsSlabReport,
        "card_meta_slab": cardMetaSlabReport,
        "taxonomy_v4": taxonomyV4Report,
        "vec_index": vecIndexReport,
        "gpu_memory_governance": gpuMemoryReport,
        "render_120hz": render120HzReport,
    ]
    if profileWall {
        // Keep these additional allocations outside the standard footprint and frame samples.
        var timings: [String: Any] = [
            "before_layout_mb": beforeLayoutMB, "after_layout_mb": afterLayoutMB,
            "layout_delta_mb": afterLayoutMB - beforeLayoutMB, "before_vectors_mb": beforeVectorsMB,
        ]
        func summarize(_ samples: [Double]) -> [String: Double] {
            // Preserve sub-microsecond lookups when verifyPercentile rounds to three decimals.
            let us = samples.map { $0 * 1000 }.sorted()
            return ["p50_ms": verifyPercentile(us, 0.50) / 1000, "p99_ms": verifyPercentile(us, 0.99) / 1000]
        }
        timings["cpu_encode"] = summarize(encodeTimes)
        timings["gpu_execution"] = summarize(gpuTimes)
        timings["gpu_samples"] = gpuTimes.count
        for mode in [WallLayoutMode.masonry, .grid, .justified] {
            var layoutTimes: [Double] = []
            var viewportTimes: [Double] = []
            var visited = 0
            var checksum: UInt64 = 0
            let widths: [Float] = [1440, 1100, 1760]
            for width in widths {
                let start = CACurrentMediaTime()
                guard let layout = lib.computeLayoutV4(
                    query: qh, viewportWidth: width, cardWidth: 220, gapX: 12, gapY: 14, captionHeight: 28,
                    padX: 16, padTop: 14, padBottom: 24, mode: mode
                ), layout.count == qh.total else {
                    return emitAndExit(report: ["passed": false, "error": "Incomplete \(mode) layout"], passed: false)
                }
                layoutTimes.append((CACurrentMediaTime() - start) * 1000)
                let maxY = max(0, layout.totalHeight64 - Double(offH))
                for step in 0..<1024 {
                    // Include deep jumps and the exact first and last viewport.
                    let y = maxY * Double(step * 383 % 1024) / 1023
                    let t = CACurrentMediaTime()
                    layout.forEachVisibleRectV4(minY: y, maxY: y + Double(offH)) { pos, rect in
                        visited += 1
                        checksum &+= UInt64(pos) &* (1 &+ UInt64(rect.item_idx))
                    }
                    viewportTimes.append((CACurrentMediaTime() - t) * 1000)
                }
            }
            timings[String(describing: mode)] = [
                "layout_ms": layoutTimes, "lookup": summarize(viewportTimes), "visited": visited, "checksum": checksum,
            ] as [String: Any]
        }
        report["wall_profile"] = timings
    }
    return emitAndExit(report: report, passed: passed)
}

/// Compare the renderer index with the revision-checked Rust path at the former
/// 1024-item boundary and across a page. Report the cost of creating the pinned set.
private func verifyInboxBatchIDs(
    lib: TroveLibraryHandle, query: TroveQueryHandle, pipeline: MediaDecodePipeline
) -> [String: Double]? {
    let cached = OrderedItemIDs(library: lib, hidden: [], pipeline: pipeline)
    let uncached = OrderedItemIDs(library: lib, hidden: [])
    var timings: [String: Double] = [:]
    for count in [1024, 1025, SelectionPageRequest.pageSize + 1] {
        guard let expected = uncached.read(query, limit: count), expected.count == count else { return nil }
        var samples: [Double] = []
        for _ in 0..<20 {
            let start = CACurrentMediaTime()
            guard let ids = cached.read(query, limit: count) else { return nil }
            let pinned = Set(ids)
            samples.append((CACurrentMediaTime() - start) * 1000)
            guard pinned.count == count, ids == expected else { return nil }
        }
        timings[String(count)] = verifyPercentile(samples.sorted(), 0.50)
    }
    return timings
}
#endif
