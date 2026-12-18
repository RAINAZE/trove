import CoreGraphics
import Foundation
import Metal

struct L1SlotInfo {
    let slotIndex: Int
    let sliceIndex: UInt16
    let contentW: UInt16
    let contentH: UInt16
    let boxX: UInt16
    let boxY: UInt16
    let hasAlpha: Bool
    let uvRect: SIMD4<Float>
    let aspect: Float
    let generation: UInt64
}

/// Manages bounded GPU-resident Display P3 `type2DArray` pages of `256x256` mipmapped tiles (`2048x2048` per slice, 64 slots/slice)
/// with first-upload allocation (`2–4` slices = `42–84 MiB`), O(1) free-list / clock-LRU reclamation,
/// frame-fenced safety, and memory-pressure shrinkage.
/// Tiles are rasterized in Display P3 (sRGB transfer curve) and sampled via `.bgra8Unorm_srgb` straight into Linear Display P3.
final class L1PageArrayPool {
    private static let bytesPerTile = (256 * 256 + 128 * 128 + 64 * 64) * 4
    static let bytesPerSlice = bytesPerTile * 64
    let device: MTLDevice
    let pageSize: Int = 2048
    let cellPx: Int = 256
    let contentMaxPx: Int = 244
    let borderPx: Int = 6
    let mipCount: Int = 3 // 256, 128, 64 (lodMaxClamp = 2.0 => >= 1.5 texels border -> 0 bleed)
    let tilesPerSide: Int = 8
    let tilesPerSlice: Int = 64
    let isDisplayP3: Bool = true

    private let minSlices: Int
    private let maxSlices: Int
    private let lock = NSLock()
    private(set) var arrayTexture: MTLTexture?
    private var sliceCapacity: Int = 0
    private var retiredTextures: [(tex: MTLTexture, expireAfterFrame: UInt64)] = []

    private struct SlotRecord {
        var itemId: String?
        var info: L1SlotInfo?
        var lastUsedFrame: UInt64 = 0
        var generation: UInt64 = 0
    }
    private var slots: [SlotRecord] = []
    private var freeSlots: [Int] = []
    private var lruCursor: Int = 0
    private var itemIdToSlot: [String: Int] = [:]
    private var generationCounter: UInt64 = 1

    struct PendingL1Tile {
        let itemId: String
        let cw: Int
        let ch: Int
        let boxX: Int
        let boxY: Int
        let hasAlpha: Bool
        let mipData: [Data] // mip 0 (256x256), mip 1 (128x128), mip 2 (64x64)
    }
    private var pendingUploads: [PendingL1Tile] = []
    private var pendingIndexByItemId: [String: Int] = [:]

    private var stagingBuffers: [MTLBuffer?] = [nil, nil, nil]
    private var stagingCapacities: [Int] = [0, 0, 0]
    private var retiredStagingBuffers: [(buf: MTLBuffer, expireAfterFrame: UInt64)] = []
    private var pendingStagingTrim: Bool = false

    init(device: MTLDevice, initialSlices: Int = 4, maxSlices: Int = 48) {
        self.device = device
        let safeInit = max(2, min(16, initialSlices))
        self.minSlices = safeInit
        self.maxSlices = max(safeInit, min(256, maxSlices))
    }

    private func makeArrayTexture(slices: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type2DArray
        // `.bgra8Unorm_srgb` hardware sRGB EOTF matches Display P3's exact transfer curve -> decodes to Linear Display P3.
        desc.pixelFormat = .bgra8Unorm_srgb
        desc.width = pageSize
        desc.height = pageSize
        desc.arrayLength = slices
        desc.mipmapLevelCount = mipCount
        desc.storageMode = .private
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.label = "L1_P3_256_\(slices)slices"
        return tex
    }

    private func growTextureLocked(toSlices newSlices: Int, currentFrame: UInt64 = 0) {
        let clamped = min(maxSlices, max(1, newSlices))
        guard clamped > sliceCapacity || arrayTexture == nil else { return }
        guard let tex = makeArrayTexture(slices: clamped) else { return }
        if let old = arrayTexture {
            retiredTextures.append((tex: old, expireAfterFrame: currentFrame + 4))
        }
        self.arrayTexture = tex
        let oldSlots = slots.count
        let totalSlots = clamped * tilesPerSlice
        if totalSlots > oldSlots {
            slots.append(contentsOf: repeatElement(SlotRecord(), count: totalSlots - oldSlots))
            freeSlots.reserveCapacity(freeSlots.count + (totalSlots - oldSlots))
            for idx in stride(from: totalSlots - 1, through: oldSlots, by: -1) {
                freeSlots.append(idx)
            }
        }
        self.sliceCapacity = clamped
    }

    func preparePendingTile(url: URL, itemId: String) -> PendingL1Tile? {
        guard let raster = AtlasTileRasterizer.rasterizeExtrudedBGRA(
            url: url,
            cellPx: cellPx,
            contentMaxPx: contentMaxPx,
            allowOriginalFallback: true,
            useDisplayP3: isDisplayP3
        ) else { return nil }
        return buildMipTile(
            itemId: itemId,
            bgra: raster.bgra,
            cw: raster.contentW,
            ch: raster.contentH,
            boxX: raster.boxX,
            boxY: raster.boxY,
            hasAlpha: raster.hasAlpha
        )
    }

    func preparePendingTile(cgImage: CGImage, itemId: String) -> PendingL1Tile? {
        guard let raster = AtlasTileRasterizer.rasterizeExtrudedBGRA(
            cgImage: cgImage,
            cellPx: cellPx,
            contentMaxPx: contentMaxPx,
            useDisplayP3: isDisplayP3
        ) else { return nil }
        return buildMipTile(
            itemId: itemId,
            bgra: raster.bgra,
            cw: raster.contentW,
            ch: raster.contentH,
            boxX: raster.boxX,
            boxY: raster.boxY,
            hasAlpha: raster.hasAlpha
        )
    }

    func buildMipTile(itemId: String, bgra: [UInt8], cw: Int, ch: Int, boxX: Int, boxY: Int, hasAlpha: Bool) -> PendingL1Tile? {
        var mips: [Data] = []
        mips.reserveCapacity(mipCount)
        var cur = bgra
        var dim = cellPx
        for m in 0..<mipCount {
            mips.append(Data(cur))
            if m + 1 < mipCount {
                guard let next = AtlasTileRasterizer.downsampleHalfBGRA(cur, width: dim, height: dim) else {
                    return nil
                }
                cur = next
                dim /= 2
            }
        }
        return PendingL1Tile(itemId: itemId, cw: cw, ch: ch, boxX: boxX, boxY: boxY, hasAlpha: hasAlpha, mipData: mips)
    }

    func enqueue(_ tile: PendingL1Tile) {
        lock.lock()
        if let idx = pendingIndexByItemId[tile.itemId], idx < pendingUploads.count {
            pendingUploads[idx] = tile
        } else {
            pendingIndexByItemId[tile.itemId] = pendingUploads.count
            pendingUploads.append(tile)
        }
        lock.unlock()
    }

    /// Read once per batch while the decode pipeline holds its worker lock.
    var pendingItemIndices: [String: Int] {
        lock.withLock { pendingIndexByItemId }
    }

    func touch(_ touches: [(slot: Int, generation: UInt64)], currentFrame: UInt64) {
        guard !touches.isEmpty else { return }
        lock.lock()
        for (slot, generation) in touches where slot < slots.count && slots[slot].generation == generation {
            slots[slot].lastUsedFrame = currentFrame
        }
        lock.unlock()
    }

    /// Trims idle L1 slots and shrinks backing VRAM texture under macOS memory pressure.
    /// Returns evicted itemIds so `MediaDecodePipeline` updates `mainSlotArray` cleanly.
    func trimMemory(targetFraction: Double, currentFrame: UInt64) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let clamped = max(0.10, min(1.0, targetFraction))

        // Defer staging buffer retirement to the render thread to avoid racing `encodePendingUploads`
        pendingStagingTrim = true

        let targetSlices = max(minSlices, Int((Double(sliceCapacity) * clamped).rounded(.up)))
        let targetSlots = targetSlices * tilesPerSlice
        var evicted: [String] = []

        if itemIdToSlot.count > targetSlots {
            var cold: [(slot: Int, lastUsed: UInt64, itemId: String)] = []
            cold.reserveCapacity(itemIdToSlot.count)
            for (iid, s) in itemIdToSlot where s < slots.count {
                let lf = slots[s].lastUsedFrame
                if currentFrame > lf + 3 {
                    cold.append((s, lf, iid))
                }
            }
            cold.sort { $0.lastUsed < $1.lastUsed }
            let toDrop = max(0, itemIdToSlot.count - targetSlots)
            for c in cold.prefix(toDrop) {
                itemIdToSlot.removeValue(forKey: c.itemId)
                slots[c.slot].itemId = nil
                slots[c.slot].info = nil
                slots[c.slot].lastUsedFrame = 0
                freeSlots.append(c.slot)
                evicted.append(c.itemId)
            }
        }

        // Under strong pressure, shrink backing texture back down to `targetSlices`
        if clamped <= 0.40 && sliceCapacity > max(minSlices, targetSlices + 2) {
            if let old = arrayTexture {
                retiredTextures.append((tex: old, expireAfterFrame: currentFrame + 3))
            }
            if let shrunk = makeArrayTexture(slices: targetSlices) {
                arrayTexture = shrunk
                sliceCapacity = targetSlices
                for (iid, _) in itemIdToSlot {
                    evicted.append(iid)
                }
                itemIdToSlot.removeAll(keepingCapacity: true)
                pendingUploads.removeAll(keepingCapacity: true)
                pendingIndexByItemId.removeAll(keepingCapacity: true)
                slots = Array(repeating: SlotRecord(), count: targetSlices * tilesPerSlice)
                freeSlots = Array((0..<(targetSlices * tilesPerSlice)).reversed())
                lruCursor = 0
            }
        }
        return evicted
    }

    func clear() {
        lock.lock()
        pendingUploads.removeAll(keepingCapacity: true)
        pendingIndexByItemId.removeAll(keepingCapacity: true)
        itemIdToSlot.removeAll(keepingCapacity: true)
        freeSlots.removeAll()
        slots.removeAll()
        arrayTexture = nil
        sliceCapacity = 0
        retiredTextures.removeAll()
        stagingBuffers = [nil, nil, nil]
        stagingCapacities = [0, 0, 0]
        retiredStagingBuffers.removeAll()
        pendingStagingTrim = false
        lruCursor = 0
        lock.unlock()
    }

    /// P0-03: Evicts Private Vault items from the volatile L1 GPU pool and scrubs the backing texture if any matched.
    func evictItems(_ itemIds: Set<String>, currentFrame: UInt64 = 0) -> [String] {
        guard !itemIds.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }

        var evicted: [String] = []
        var anyResident = false
        for iid in itemIds {
            if let slot = itemIdToSlot.removeValue(forKey: iid), slot < slots.count {
                slots[slot].itemId = nil
                slots[slot].info = nil
                slots[slot].lastUsedFrame = 0
                freeSlots.append(slot)
                evicted.append(iid)
                anyResident = true
            }
        }
        if !pendingUploads.isEmpty {
            let prevCount = pendingUploads.count
            pendingUploads.removeAll { itemIds.contains($0.itemId) }
            if pendingUploads.count != prevCount {
                pendingIndexByItemId.removeAll(keepingCapacity: true)
                for (idx, tile) in pendingUploads.enumerated() {
                    pendingIndexByItemId[tile.itemId] = idx
                }
            }
        }
        if anyResident, let old = arrayTexture {
            retiredTextures.append((tex: old, expireAfterFrame: currentFrame + 2))
            let targetSlices = max(minSlices, sliceCapacity)
            if let fresh = makeArrayTexture(slices: targetSlices) {
                arrayTexture = fresh
                for (iid, _) in itemIdToSlot {
                    evicted.append(iid)
                }
                itemIdToSlot.removeAll(keepingCapacity: true)
                slots = Array(repeating: SlotRecord(), count: targetSlices * tilesPerSlice)
                freeSlots = Array((0..<(targetSlices * tilesPerSlice)).reversed())
                lruCursor = 0
            }
        }
        return evicted
    }

    private func makeL1SlotInfo(slot: Int, cw: Int, ch: Int, boxX: Int, boxY: Int, hasAlpha: Bool, gen: UInt64) -> L1SlotInfo {
        let uv = AtlasSlotUV.compute(
            slot: slot,
            tilesPerSide: tilesPerSide,
            tilesPerSlice: tilesPerSlice,
            cellPx: cellPx,
            pageSize: pageSize,
            cw: cw,
            ch: ch,
            boxX: boxX,
            boxY: boxY
        )
        return L1SlotInfo(
            slotIndex: slot,
            sliceIndex: uv.slice,
            contentW: UInt16(cw),
            contentH: UInt16(ch),
            boxX: UInt16(boxX),
            boxY: UInt16(boxY),
            hasAlpha: hasAlpha,
            uvRect: uv.uvRect,
            aspect: uv.aspect,
            generation: gen
        )
    }

    /// O(1)-amortized victim selection using clock sweep over a bounded window (with full fallback only if needed).
    /// Prioritizes orphaned/unowned safe slots before evicting oldest LRU safe slots.
    private func pickSafeVictimLocked(currentFrame: UInt64) -> Int? {
        let n = slots.count
        guard n > 0 else { return nil }
        let start = lruCursor % n
        let quickWindow = min(n, 64)

        var bestIdx = -1
        var bestFrame: UInt64 = .max

        for step in 0..<quickWindow {
            let idx = (start + step) % n
            let lf = slots[idx].lastUsedFrame
            guard currentFrame > lf + 2 else { continue }
            if slots[idx].itemId == nil {
                lruCursor = (idx + 1) % n
                return idx
            }
            if lf < bestFrame {
                bestFrame = lf
                bestIdx = idx
            }
        }
        if bestIdx >= 0 {
            lruCursor = (bestIdx + 1) % n
            return bestIdx
        }

        if quickWindow < n {
            for step in quickWindow..<n {
                let idx = (start + step) % n
                let lf = slots[idx].lastUsedFrame
                guard currentFrame > lf + 2 else { continue }
                if slots[idx].itemId == nil {
                    lruCursor = (idx + 1) % n
                    return idx
                }
                if lf < bestFrame {
                    bestFrame = lf
                    bestIdx = idx
                }
            }
            if bestIdx >= 0 {
                lruCursor = (bestIdx + 1) % n
                return bestIdx
            }
        }
        return nil
    }

    private func rebuildPendingIndexLocked() {
        pendingIndexByItemId.removeAll(keepingCapacity: true)
        for (i, t) in pendingUploads.enumerated() {
            pendingIndexByItemId[t.itemId] = i
        }
    }

    /// Upload pending L1 tiles using a single shared staging buffer and `MTLBlitCommandEncoder`.
    /// Never evicts a slot used within `< 2` frames; returns `committed` pairs and any `evicted` itemIds.
    func encodePendingUploads(
        commandBuffer: MTLCommandBuffer,
        ringSlot: Int,
        currentFrame: UInt64,
        completedFrame: UInt64,
        maxTilesPerFrame: Int = 96
    ) -> (committed: [(String, L1SlotInfo)], evicted: [String]) {
        lock.lock()
        retiredTextures.removeAll { completedFrame >= $0.expireAfterFrame }
        retiredStagingBuffers.removeAll { completedFrame >= $0.expireAfterFrame }
        let shouldTrimStaging = pendingStagingTrim
        if shouldTrimStaging {
            pendingStagingTrim = false
        }
        let pendingCount = pendingUploads.count
        lock.unlock()

        if shouldTrimStaging {
            let expireFrame = currentFrame + 3
            var toRetire: [MTLBuffer] = []
            for i in 0..<stagingBuffers.count {
                if let buf = stagingBuffers[i] {
                    toRetire.append(buf)
                    stagingBuffers[i] = nil
                    stagingCapacities[i] = 0
                }
            }
            if !toRetire.isEmpty {
                lock.lock()
                for buf in toRetire {
                    retiredStagingBuffers.append((buf, expireFrame))
                }
                lock.unlock()
            }
        }

        let expectedCount = min(maxTilesPerFrame, pendingCount)
        guard expectedCount > 0 else { return ([], []) }

        // Acquire staging buffer and blit encoder BEFORE mutating slot/LRU tables!
        let slotRing = ((ringSlot % 3) + 3) % 3
        let neededBytes = expectedCount * Self.bytesPerTile
        if stagingBuffers[slotRing] == nil || stagingCapacities[slotRing] < neededBytes {
            let allocBytes = max(neededBytes, 8 * 1024 * 1024)
            guard let buf = device.makeBuffer(length: allocBytes, options: .storageModeShared) else {
                return ([], [])
            }
            buf.label = "L1_Staging_\(slotRing)"
            stagingBuffers[slotRing] = buf
            stagingCapacities[slotRing] = allocBytes
        }
        guard let stg = stagingBuffers[slotRing],
              let blit = commandBuffer.makeBlitCommandEncoder()
        else { return ([], []) }
        blit.label = "L1PageArrayUploadBlit"

        lock.lock()
        let takeCount = min(expectedCount, pendingUploads.count)
        let batch = Array(pendingUploads.prefix(takeCount))
        if takeCount > 0 {
            pendingUploads.removeFirst(takeCount)
            rebuildPendingIndexLocked()
        }

        var oldTexToPreserve: MTLTexture?
        var oldSlicesToPreserve = 0
        var chosenSlots: [(tile: PendingL1Tile, slot: Int, info: L1SlotInfo)] = []
        chosenSlots.reserveCapacity(batch.count)
        var deferred: [PendingL1Tile] = []
        var evicted: [String] = []

        for tile in batch {
            var targetSlot: Int?
            var orphanOldSlot: Int?

            if let existing = itemIdToSlot[tile.itemId], existing < slots.count {
                if currentFrame > slots[existing].lastUsedFrame + 2 {
                    targetSlot = existing
                } else {
                    orphanOldSlot = existing
                }
            }

            if targetSlot == nil {
                if let freeIdx = freeSlots.popLast() {
                    targetSlot = freeIdx
                } else if sliceCapacity < maxSlices {
                    // Allocate the first pages only when a tile is ready for this blit.
                    let oldTex = arrayTexture
                    let oldSlices = sliceCapacity
                    growTextureLocked(toSlices: oldSlices == 0 ? minSlices : oldSlices + 4, currentFrame: currentFrame)
                    if oldTex !== arrayTexture {
                        oldTexToPreserve = oldTexToPreserve ?? oldTex
                        oldSlicesToPreserve = oldSlicesToPreserve == 0 ? oldSlices : oldSlicesToPreserve
                    }
                    targetSlot = freeSlots.popLast()
                }
                if targetSlot == nil, let victim = pickSafeVictimLocked(currentFrame: currentFrame) {
                    targetSlot = victim
                }
            }

            guard let s = targetSlot else {
                deferred.append(tile)
                continue
            }

            if let old = orphanOldSlot, old != s {
                slots[old].itemId = nil
                slots[old].info = nil
            }

            if let prevId = slots[s].itemId, prevId != tile.itemId {
                if itemIdToSlot[prevId] == s {
                    itemIdToSlot.removeValue(forKey: prevId)
                    evicted.append(prevId)
                }
            }
            generationCounter += 1
            let gen = generationCounter
            let info = makeL1SlotInfo(
                slot: s,
                cw: tile.cw,
                ch: tile.ch,
                boxX: tile.boxX,
                boxY: tile.boxY,
                hasAlpha: tile.hasAlpha,
                gen: gen
            )
            slots[s].itemId = tile.itemId
            slots[s].info = info
            slots[s].lastUsedFrame = currentFrame
            slots[s].generation = gen
            itemIdToSlot[tile.itemId] = s
            chosenSlots.append((tile, s, info))
        }

        if !deferred.isEmpty {
            pendingUploads.insert(contentsOf: deferred, at: 0)
            rebuildPendingIndexLocked()
        }

        guard let dstTex = arrayTexture, (!chosenSlots.isEmpty || oldTexToPreserve != nil) else {
            lock.unlock()
            blit.endEncoding()
            return ([], evicted)
        }
        lock.unlock()

        if let oldTex = oldTexToPreserve, oldSlicesToPreserve > 0 {
            AtlasBlitHelper.copySlices(
                blit: blit,
                from: oldTex,
                to: dstTex,
                sliceCount: oldSlicesToPreserve,
                mipCount: mipCount,
                pageSize: pageSize
            )
        }

        var committed: [(String, L1SlotInfo)] = []
        committed.reserveCapacity(chosenSlots.count)

        let basePtr = stg.contents()
        var cursor = 0
        for item in chosenSlots {
            let slice = item.slot / tilesPerSlice
            guard slice < dstTex.arrayLength else { continue }
            let inSlice = item.slot % tilesPerSlice
            let col = inSlice % tilesPerSide
            let row = inSlice / tilesPerSide

            for mip in 0..<min(mipCount, item.tile.mipData.count) {
                let mipDim = cellPx >> mip
                let bpr = mipDim * 4
                let byteCount = mipDim * bpr
                let mipData = item.tile.mipData[mip]
                guard mipData.count >= byteCount else { continue }
                mipData.withUnsafeBytes { raw in
                    if let ptr = raw.baseAddress {
                        memcpy(basePtr.advanced(by: cursor), ptr, byteCount)
                    }
                }
                blit.copy(
                    from: stg,
                    sourceOffset: cursor,
                    sourceBytesPerRow: bpr,
                    sourceBytesPerImage: byteCount,
                    sourceSize: MTLSize(width: mipDim, height: mipDim, depth: 1),
                    to: dstTex,
                    destinationSlice: slice,
                    destinationLevel: mip,
                    destinationOrigin: MTLOrigin(x: (col * cellPx) >> mip, y: (row * cellPx) >> mip, z: 0)
                )
                cursor += byteCount
            }
            committed.append((item.tile.itemId, item.info))
        }

        blit.endEncoding()
        return (committed, evicted)
    }

    var gpuBytes: Int {
        lock.withLock { arrayTexture?.allocatedSize ?? 0 }
    }

    var hasPendingUploads: Bool {
        lock.lock()
        let v = !pendingUploads.isEmpty
        lock.unlock()
        return v
    }

    var occupiedSlotCount: Int {
        lock.lock()
        let v = itemIdToSlot.count
        lock.unlock()
        return v
    }
}
