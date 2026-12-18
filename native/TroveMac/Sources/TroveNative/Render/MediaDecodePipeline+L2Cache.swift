import Accelerate
import CoreGraphics
import Foundation
import Metal
import QuartzCore

// MARK: - L2 Segmented Private Heap Upload, HDR Extraction & LRU

extension MediaDecodePipeline {
    private static let hdrCandidateExts: Set<String> = [
        "exr", "hdr", "heic", "heif", "jpg", "jpeg", "avif", "jxl", "png", "tif", "tiff", "dng",
    ]

    static func isCandidateHDRPath(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return hdrCandidateExts.contains(ext)
    }

    static func isHDRCGImage(_ image: CGImage) -> Bool {
        if #available(macOS 15.0, *) {
            if image.contentHeadroom > 1.01 {
                return true
            }
        }
        if (image.bitmapInfo.rawValue & CGBitmapInfo.floatComponents.rawValue) != 0 {
            return true
        }
        if let cs = image.colorSpace {
            if CGColorSpaceUsesITUR_2100TF(cs) || CGColorSpaceUsesExtendedRange(cs) {
                return true
            }
        }
        return false
    }

    func rebuildPendingL2IndexLocked() {
        pendingL2IndexByKey.removeAll(keepingCapacity: true)
        for (i, u) in pendingL2Uploads.enumerated() {
            pendingL2IndexByKey[u.key] = i
        }
    }

    func allocateL2TextureFromSegmentedHeaps(descriptor desc: MTLTextureDescriptor) -> MTLTexture? {
        lock.lock()
        defer { lock.unlock() }
        for heap in l2Heaps {
            if let tex = heap.makeTexture(descriptor: desc) {
                return tex
            }
        }
        if l2Heaps.count < maxL2HeapSegments {
            let heapDesc = MTLHeapDescriptor()
            heapDesc.storageMode = .private
            heapDesc.cpuCacheMode = .defaultCache
            heapDesc.size = l2HeapSegmentBytes
            heapDesc.hazardTrackingMode = .tracked
            if let newHeap = device.makeHeap(descriptor: heapDesc) {
                newHeap.label = "L2_Private_Texture_Heap_\(l2Heaps.count)"
                l2Heaps.append(newHeap)
                if let tex = newHeap.makeTexture(descriptor: desc) {
                    return tex
                }
            }
        }
        return nil
    }

    func encodePendingL2Uploads(
        commandBuffer: MTLCommandBuffer,
        ringSlot: Int,
        currentFrame: UInt64,
        completedFrame: UInt64,
        maxUploadsPerFrame: Int
    ) -> [L2Node] {
        lock.lock()
        retiredL2Textures.removeAll { completedFrame >= $0.expireAfterFrame }
        retiredL2Heaps.removeAll { completedFrame >= $0.expireAfterFrame }
        retiredStagingBuffers.removeAll { completedFrame >= $0.expireAfterFrame }
        let shouldTrimStaging = pendingStagingTrim
        if shouldTrimStaging {
            pendingStagingTrim = false
        }
        if let first = pendingL2Uploads.first, first.gen != generation {
            pendingL2Uploads.removeAll { $0.gen != generation }
            rebuildPendingL2IndexLocked()
        }
        let firstSize = pendingL2Uploads.first?.bytes.count
        lock.unlock()

        if shouldTrimStaging {
            let expireFrame = currentFrame + 3
            var toRetire: [MTLBuffer] = []
            for i in 0..<l2StagingBuffers.count {
                if let buf = l2StagingBuffers[i] {
                    toRetire.append(buf)
                    l2StagingBuffers[i] = nil
                    l2StagingCapacities[i] = 0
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

        guard let firstSize else { return [] }
        // Keep each burst within the usual staging allocation. One larger
        // texture (e.g. RGBA16F) can use a frame on its own without downsampling.
        let frameBudget = max(16 * 1024 * 1024, (firstSize + 255) & ~255)

        // Acquire staging buffer and blit encoder BEFORE popping pending uploads!
        let sSlot = ((ringSlot % 3) + 3) % 3
        if l2StagingBuffers[sSlot] == nil || l2StagingCapacities[sSlot] < frameBudget {
            guard let buf = device.makeBuffer(length: frameBudget, options: .storageModeShared) else {
                return []
            }
            buf.label = "L2_Staging_\(sSlot)"
            l2StagingBuffers[sSlot] = buf
            l2StagingCapacities[sSlot] = frameBudget
        }
        guard let stg = l2StagingBuffers[sSlot],
              let blit = commandBuffer.makeBlitCommandEncoder()
        else { return [] }
        blit.label = "L2PrivateUploadAndMipBlit"

        lock.lock()
        // A decode may have replaced an entry during buffer allocation. Only
        // dequeue the prefix that actually fits, leaving the rest indexed.
        var take = 0
        var used = 0
        for item in pendingL2Uploads.prefix(maxUploadsPerFrame) {
            if item.gen == generation {
                let aligned = (item.bytes.count + 255) & ~255
                guard used + aligned <= frameBudget else { break }
                used += aligned
            }
            take += 1
        }
        let batch = Array(pendingL2Uploads.prefix(take))
        if take > 0 {
            pendingL2Uploads.removeFirst(take)
            rebuildPendingL2IndexLocked()
        }
        let activeGen = generation
        lock.unlock()

        let now = CACurrentMediaTime()
        let basePtr = stg.contents()
        var cursor = 0
        var createdNodes: [L2Node] = []
        createdNodes.reserveCapacity(batch.count)
        var mipTextures: [MTLTexture] = []
        mipTextures.reserveCapacity(batch.count)

        for item in batch where item.gen == activeGen {
            let byteLen = item.bytes.count
            cursor = (cursor + 255) & ~255

            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: item.pixelFormat,
                width: item.width,
                height: item.height,
                mipmapped: true
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .private

            var tex: MTLTexture? = allocateL2TextureFromSegmentedHeaps(descriptor: desc)
            if tex == nil {
                lock.lock()
                evictSafeL2NodesLocked(targetFreeBytes: byteLen * 2, completedFrame: completedFrame, currentFrame: currentFrame)
                lock.unlock()
                tex = allocateL2TextureFromSegmentedHeaps(descriptor: desc) ?? device.makeTexture(descriptor: desc)
            }
            guard let dstTex = tex else { continue }
            dstTex.label = item.isHDR ? "L2_HDR_\(item.itemId)_\(item.key.bucketPx)" : "L2_\(item.itemId)_\(item.key.bucketPx)"

            item.bytes.withUnsafeBytes { raw in
                if let srcPtr = raw.baseAddress {
                    memcpy(basePtr.advanced(by: cursor), srcPtr, byteLen)
                }
            }
            blit.copy(
                from: stg,
                sourceOffset: cursor,
                sourceBytesPerRow: item.bpr,
                sourceBytesPerImage: byteLen,
                sourceSize: MTLSize(width: item.width, height: item.height, depth: 1),
                to: dstTex,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
            )
            if dstTex.mipmapLevelCount > 1 {
                mipTextures.append(dstTex)
            }
            cursor += byteLen

            let node = L2Node(
                key: item.key,
                texture: dstTex,
                pixelWidth: item.width,
                pixelHeight: item.height,
                byteCost: dstTex.allocatedSize,
                isSRGBSource: item.isSRGBSource,
                isHDR: item.isHDR,
                uploadedAt: now,
                lastUsedFrame: currentFrame
            )
            createdNodes.append(node)
        }

        for t in mipTextures {
            blit.generateMipmaps(for: t)
        }
        blit.endEncoding()

        if !createdNodes.isEmpty {
            lock.lock()
            for node in createdNodes {
                insertL2NodeLocked(node, currentFrame: currentFrame, completedFrame: completedFrame)
            }
            lock.unlock()
        }
        return createdNodes
    }

    /// Extracts extended-linear Display P3 IEEE-754 float16 (`rgba16Float`) upload bytes for HDR images
    /// decoded via `kCGImageSourceDecodeToHDR` (preserving Apple/ISO 21496-1 Gain Map highlights > 1.0).
    func extractHDRUploadBytes(
        from image: CGImage,
        maxSide: Int
    ) -> (width: Int, height: Int, bytesPerRow: Int, data: Data)? {
        let srcW = max(1, image.width)
        let srcH = max(1, image.height)
        var w = srcW
        var h = srcH
        if maxSide > 0 && max(srcW, srcH) > maxSide {
            if srcW >= srcH {
                w = maxSide
                h = max(1, Int((Double(srcH) * Double(maxSide) / Double(srcW)).rounded()))
            } else {
                h = maxSide
                w = max(1, Int((Double(srcW) * Double(maxSide) / Double(srcH)).rounded()))
            }
        }
        let bpr = w * 8 // 4 x float16 = 8 bytes/pixel
        var data = Data(count: h * bpr)
        let bitmapInfo = CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder16Little.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue
        let ok: Bool = data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: w,
                    height: h,
                    bitsPerComponent: 16,
                    bytesPerRow: bpr,
                    space: colorSpaceExtendedLinearP3,
                    bitmapInfo: bitmapInfo
                  )
            else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? (w, h, bpr, data) : nil
    }

    /// Zero-copy fast path for Display P3 & sRGB; direct-to-`Data` rendering & vImage Lanczos3 downscale.
    func extractUploadBytes(
        from image: CGImage,
        maxSide: Int
    ) -> (width: Int, height: Int, bytesPerRow: Int, data: Data, isSRGBSource: Bool)? {
        let srcW = max(1, image.width)
        let srcH = max(1, image.height)
        var w = srcW
        var h = srcH
        if maxSide > 0 && max(srcW, srcH) > maxSide {
            if srcW >= srcH {
                w = maxSide
                h = max(1, Int((Double(srcH) * Double(maxSide) / Double(srcW)).rounded()))
            } else {
                h = maxSide
                w = max(1, Int((Double(srcW) * Double(maxSide) / Double(srcH)).rounded()))
            }
        }

        let csName = image.colorSpace?.name
        let isSRGB = (csName == CGColorSpace.sRGB)
        let isP3 = (csName == CGColorSpace.displayP3)

        if w == srcW && h == srcH,
           image.bitsPerComponent == 8,
           image.bitsPerPixel == 32,
           (image.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue) == CGBitmapInfo.byteOrder32Little.rawValue,
           (image.alphaInfo == .premultipliedFirst || image.alphaInfo == .noneSkipFirst),
           (isP3 || isSRGB),
           let provider = image.dataProvider,
           let cfData = provider.data,
           CFDataGetLength(cfData) >= image.bytesPerRow * h
        {
            return (w, h, image.bytesPerRow, cfData as Data, isSRGB)
        }

        // Always normalize non-zero-copy SDR uploads directly into Display P3 to match L0/L1 with zero shader matrix work.
        let outIsSRGB = false

        if w == srcW && h == srcH {
            let bpr = w * 4
            var data = Data(count: h * bpr)
            let ok: Bool = data.withUnsafeMutableBytes { raw in
                guard let ptr = raw.baseAddress,
                      let ctx = RenderColorSpace.makeP3BGRAContext(data: ptr, width: w, height: h, bytesPerRow: bpr)
                else { return false }
                ctx.interpolationQuality = .high
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            return ok ? (w, h, bpr, data, outIsSRGB) : nil
        }

        let srcBpr = srcW * 4
        var srcBuf = [UInt8](repeating: 0, count: srcH * srcBpr)
        let drewSrc: Bool = srcBuf.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress,
                  let ctx = RenderColorSpace.makeP3BGRAContext(data: ptr, width: srcW, height: srcH, bytesPerRow: srcBpr)
            else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
            return true
        }
        guard drewSrc else { return nil }

        let dstBpr = w * 4
        var dstData = Data(count: h * dstBpr)
        let vErr = srcBuf.withUnsafeBytes { sRaw in
            dstData.withUnsafeMutableBytes { dRaw in
                var vs = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: sRaw.baseAddress),
                    height: vImagePixelCount(srcH),
                    width: vImagePixelCount(srcW),
                    rowBytes: srcBpr
                )
                var vd = vImage_Buffer(
                    data: dRaw.baseAddress,
                    height: vImagePixelCount(h),
                    width: vImagePixelCount(w),
                    rowBytes: dstBpr
                )
                return vImageScale_ARGB8888(&vs, &vd, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        guard vErr == kvImageNoError else { return nil }
        return (w, h, dstBpr, dstData, outIsSRGB)
    }

    // MARK: - L2 LRU Bookkeeping (Lock Held)

    func pickBestL2NodeLocked(_ map: [Int: L2Node], desiredBucket: Int) -> L2Node? {
        var bestGe: L2Node? = nil
        var bestLt: L2Node? = nil
        for (b, n) in map {
            if b >= desiredBucket {
                if bestGe == nil || b < bestGe!.key.bucketPx {
                    bestGe = n
                }
            } else {
                if bestLt == nil || b > bestLt!.key.bucketPx {
                    bestLt = n
                }
            }
        }
        return bestGe ?? bestLt
    }

    func detachL2SecondaryIndexLocked(_ node: L2Node) {
        dirtyL2SlotItemIds.insert(node.key.itemId)
        if var dict = l2ByItemId[node.key.itemId] {
            dict.removeValue(forKey: node.key.bucketPx)
            if dict.isEmpty {
                l2ByItemId.removeValue(forKey: node.key.itemId)
            } else {
                l2ByItemId[node.key.itemId] = dict
            }
        }
    }

    func removeL2NodeLocked(_ node: L2Node) {
        l2Cache.remove(node.key)
        detachL2SecondaryIndexLocked(node)
    }

    func evictSafeL2NodesLocked(targetFreeBytes: Int, completedFrame: UInt64, currentFrame: UInt64) {
        l2Cache.evictUntilFreed(
            targetFreeBytes: targetFreeBytes,
            shouldEvict: { currentFrame > $0.value.lastUsedFrame + 2 },
            onEvict: { _, v, _ in
                self.retiredL2Textures.append((v.texture, currentFrame + 2))
                self.detachL2SecondaryIndexLocked(v)
            }
        )
        retiredL2Textures.removeAll { completedFrame >= $0.expireAfterFrame }
    }

    func insertL2NodeLocked(_ node: L2Node, currentFrame: UInt64, completedFrame: UInt64) {
        let (_, replaced) = l2Cache.insertWithoutAutoEvict(node.key, value: node, cost: node.byteCost)
        if let (old, _) = replaced {
            retiredL2Textures.append((old.texture, currentFrame + 2))
            dirtyL2SlotItemIds.insert(old.key.itemId)
        }
        var dict = l2ByItemId[node.key.itemId] ?? [:]
        dict[node.key.bucketPx] = node
        l2ByItemId[node.key.itemId] = dict

        l2Cache.evict(
            maxSteps: 64,
            stopOnBlocked: true,
            shouldEvict: { currentFrame > $0.value.lastUsedFrame + 2 },
            onEvict: { _, victim, _ in
                self.retiredL2Textures.append((victim.texture, currentFrame + 2))
                self.detachL2SecondaryIndexLocked(victim)
            }
        )
        retiredL2Textures.removeAll { completedFrame >= $0.expireAfterFrame }
    }
}
