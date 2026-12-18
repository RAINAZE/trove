import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

// MARK: - Shared Atlas UV & Blit Helpers

enum AtlasSlotUV {
    @inline(__always)
    static func compute(
        slot: Int,
        tilesPerSide: Int,
        tilesPerSlice: Int,
        cellPx: Int,
        pageSize: Int,
        cw: Int,
        ch: Int,
        boxX: Int,
        boxY: Int
    ) -> (slice: UInt16, uvRect: SIMD4<Float>, aspect: Float) {
        let slice = slot / tilesPerSlice
        let inSlice = slot % tilesPerSlice
        let col = inSlice % tilesPerSide
        let row = inSlice / tilesPerSide
        let ox = Float(col * cellPx)
        let oy = Float(row * cellPx)
        let invPage = 1.0 / Float(pageSize)
        let u0 = (ox + Float(boxX) + 0.5) * invPage
        let v0 = (oy + Float(boxY) + 0.5) * invPage
        let uSpan = Float(max(0, cw - 1)) * invPage
        let vSpan = Float(max(0, ch - 1)) * invPage
        return (
            UInt16(slice),
            SIMD4<Float>(u0, v0, uSpan, vSpan),
            Float(cw) / Float(max(1, ch))
        )
    }
}

enum AtlasBlitHelper {
    static func copySlices(
        blit: MTLBlitCommandEncoder,
        from oldTex: MTLTexture,
        to dstTex: MTLTexture,
        sliceCount: Int,
        mipCount: Int,
        pageSize: Int,
        minMipDim: Int = 4
    ) {
        let copySlices = min(sliceCount, min(oldTex.arrayLength, dstTex.arrayLength))
        guard copySlices > 0 else { return }
        let safeMips = min(mipCount, min(oldTex.mipmapLevelCount, dstTex.mipmapLevelCount))
        for mip in 0..<safeMips {
            let dim = max(minMipDim, pageSize >> mip)
            for s in 0..<copySlices {
                blit.copy(
                    from: oldTex,
                    sourceSlice: s,
                    sourceLevel: mip,
                    sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                    sourceSize: MTLSize(width: dim, height: dim, depth: 1),
                    to: dstTex,
                    destinationSlice: s,
                    destinationLevel: mip,
                    destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
                )
            }
        }
    }
}

/// Shared image loading + Lanczos3 edge-extruded BGRA tile builder for L0 ASTC and L1 Array Atlases.
/// Unifies L0/L1 rasterization in Display P3 to match L2 and `CAMetalLayer` with zero gamut shift on tier promotion.
enum AtlasTileRasterizer {
    static let rasterColorSpaceName: CFString = CGColorSpace.displayP3
    private static var srgbSpace: CGColorSpace { RenderColorSpace.sRGB }
    static var displayP3Space: CGColorSpace { RenderColorSpace.displayP3 }
    private static let astcUTType: CFString = "org.khronos.astc" as CFString

    static let rawImageExts: Set<String> = [
        "raw", "cr2", "cr3", "nef", "arw", "dng", "orf", "rw2", "raf", "pef",
        "iiq", "3fr", "srw", "gpr", "x3f",
    ]

    static func isRAWURL(_ url: URL) -> Bool {
        rawImageExts.contains(url.pathExtension.lowercased())
    }

    /// Shared `CGImageSource` decode helper with RAW embedded-JPEG fast path and EXIF transform.
    private static func decodeImageFromSource(
        _ src: CGImageSource,
        contentMaxPx: Int,
        isRaw: Bool,
        allowOriginalFallback: Bool
    ) -> CGImage? {
        let decodeMax = max(contentMaxPx * 2, 256)
        let rawMinAcceptable = min(decodeMax, max(240, (contentMaxPx * 110) / 100))
        var cgImg: CGImage?
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let orientation = MediaImageDecoder.extractOrientation(from: props)

        if isRaw {
            // Fast path: extract embedded JPEG preview inside camera RAW container without full demosaicing,
            // rejecting tiny DCF 160x120 EXIF thumbnails that blur L1 256px tiles.
            let embeddedOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: decodeMax,
                kCGImageSourceShouldCache: false,
            ]
            if let embedded = CGImageSourceCreateThumbnailAtIndex(src, 0, embeddedOpts as CFDictionary),
               max(embedded.width, embedded.height) >= rawMinAcceptable
            {
                cgImg = embedded
            }
        } else if let props,
                  let pw = props[kCGImagePropertyPixelWidth] as? Int,
                  let ph = props[kCGImagePropertyPixelHeight] as? Int,
                  max(pw, ph) > 0,
                  max(pw, ph) <= decodeMax,
                  orientation == 1
        {
            // Fast path strictly for already-upright images (EXIF orientation == 1); rotated images
            // fall through to `CreateThumbnailWithTransform: true` so L0/L1 always match L2 orientation.
            cgImg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        }

        if cgImg == nil {
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: decodeMax,
                kCGImageSourceShouldCache: false,
            ]
            cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary)
        }
        if cgImg == nil, allowOriginalFallback,
           let rawImg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        {
            cgImg = orientation == 1 ? rawImg : MediaImageDecoder.applyEXIFOrientation(rawImg, orientation: orientation)
        }
        guard let image = cgImg, image.width > 0, image.height > 0 else { return nil }
        return image
    }

    /// Decode an image URL into a premultiplied BGRA8 (Display P3 by default) `cellPx x cellPx` canvas
    /// with aspect-preserved Lanczos3-scaled content centered inside `contentMaxPx`
    /// and edge pixels extruded to the full `cellPx x cellPx` boundary.
    /// RAW camera files prioritize embedded JPEG preview extraction (`CreateThumbnailFromImageIfAbsent`)
    /// for 10–30× faster wall decoding.
    static func rasterizeExtrudedBGRA(
        url: URL,
        cellPx: Int,
        contentMaxPx: Int,
        allowOriginalFallback: Bool = true,
        useDisplayP3: Bool = true
    ) -> (bgra: [UInt8], contentW: Int, contentH: Int, boxX: Int, boxY: Int, hasAlpha: Bool)? {
        guard cellPx > 0, contentMaxPx > 0, contentMaxPx <= cellPx else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary),
              let image = decodeImageFromSource(
                src,
                contentMaxPx: contentMaxPx,
                isRaw: isRAWURL(url),
                allowOriginalFallback: allowOriginalFallback
              )
        else { return nil }
        return rasterizeExtrudedBGRA(
            cgImage: image,
            cellPx: cellPx,
            contentMaxPx: contentMaxPx,
            useDisplayP3: useDisplayP3
        )
    }

    /// Decode in-memory image bytes (e.g. embedded PSD/Procreate/Sketch JPEG/PNG previews or extracted
    /// container thumbnails) directly into a Display P3 edge-extruded BGRA8 tile buffer with zero disk I/O.
    static func rasterizeExtrudedBGRA(
        data: Data,
        cellPx: Int,
        contentMaxPx: Int,
        allowOriginalFallback: Bool = true,
        useDisplayP3: Bool = true
    ) -> (bgra: [UInt8], contentW: Int, contentH: Int, boxX: Int, boxY: Int, hasAlpha: Bool)? {
        guard !data.isEmpty, cellPx > 0, contentMaxPx > 0, contentMaxPx <= cellPx else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let src = CGImageSourceCreateWithData(data as CFData, opts as CFDictionary),
              let image = decodeImageFromSource(
                src,
                contentMaxPx: contentMaxPx,
                isRaw: false,
                allowOriginalFallback: allowOriginalFallback
              )
        else { return nil }
        return rasterizeExtrudedBGRA(
            cgImage: image,
            cellPx: cellPx,
            contentMaxPx: contentMaxPx,
            useDisplayP3: useDisplayP3
        )
    }

    /// Decode an embedded preview slice (`EmbeddedPreviewLoc`, e.g. PSD `8BIM` JPEG or RAW embedded IFD)
    /// directly into a Display P3 edge-extruded BGRA8 tile buffer without loading the entire host file.
    static func rasterizeExtrudedBGRA(
        url: URL,
        embeddedPreview loc: EmbeddedPreviewLoc,
        cellPx: Int,
        contentMaxPx: Int,
        maxPreviewBytes: UInt64 = MediaImageDecoder.maxEmbeddedPreviewBytes,
        useDisplayP3: Bool = true
    ) -> (bgra: [UInt8], contentW: Int, contentH: Int, boxX: Int, boxY: Int, hasAlpha: Bool)? {
        guard cellPx > 0, contentMaxPx > 0, contentMaxPx <= cellPx else { return nil }
        let decodeMax = max(contentMaxPx * 2, 256)
        guard let image = MediaImageDecoder.loadEmbeddedPreviewCGImage(
            at: url,
            loc: loc,
            maxPixelSize: decodeMax,
            maxPreviewBytes: maxPreviewBytes
        ) else { return nil }
        return rasterizeExtrudedBGRA(
            cgImage: image,
            cellPx: cellPx,
            contentMaxPx: contentMaxPx,
            useDisplayP3: useDisplayP3
        )
    }

    /// Fast-path rasterizer for RAW+JPEG/HEIC compound pairs: prefers the lightweight companion preview URL
    /// when present on disk (avoiding full RAW demosaic), falling back cleanly to `primaryURL`.
    static func rasterizeExtrudedBGRA(
        primaryURL: URL,
        companionPreviewURL: URL?,
        cellPx: Int,
        contentMaxPx: Int,
        allowOriginalFallback: Bool = true,
        useDisplayP3: Bool = true
    ) -> (bgra: [UInt8], contentW: Int, contentH: Int, boxX: Int, boxY: Int, hasAlpha: Bool)? {
        if let companion = companionPreviewURL,
           companion.standardizedFileURL.path != primaryURL.standardizedFileURL.path,
           FileManager.default.fileExists(atPath: companion.path),
           let tile = rasterizeExtrudedBGRA(
               url: companion,
               cellPx: cellPx,
               contentMaxPx: contentMaxPx,
               allowOriginalFallback: allowOriginalFallback,
               useDisplayP3: useDisplayP3
           )
        {
            return tile
        }
        return rasterizeExtrudedBGRA(
            url: primaryURL,
            cellPx: cellPx,
            contentMaxPx: contentMaxPx,
            allowOriginalFallback: allowOriginalFallback,
            useDisplayP3: useDisplayP3
        )
    }

    /// Rasterize an already-decoded `CGImage` (e.g. video poster, PDF page, SVG, 3D, or font specimen)
    /// into a premultiplied BGRA8 (Display P3 by default) `cellPx x cellPx` edge-extruded tile buffer.
    static func rasterizeExtrudedBGRA(
        cgImage image: CGImage,
        cellPx: Int,
        contentMaxPx: Int,
        useDisplayP3: Bool = true
    ) -> (bgra: [UInt8], contentW: Int, contentH: Int, boxX: Int, boxY: Int, hasAlpha: Bool)? {
        let srcW = image.width
        let srcH = image.height
        guard srcW > 0, srcH > 0 else { return nil }

        let alphaInfo = image.alphaInfo
        let sourceMayHaveAlpha = alphaInfo != .none && alphaInfo != .noneSkipFirst && alphaInfo != .noneSkipLast
        let targetSpace = useDisplayP3 ? displayP3Space : srgbSpace

        // Step 1: Convert source CGImage to canonical premultiplied BGRA8888 (Display P3 unified for L0 & L1).
        let srcBPR = srcW * 4
        var srcBuf = [UInt8](repeating: 0, count: srcH * srcBPR)
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let drewSrc: Bool = srcBuf.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: srcW,
                    height: srcH,
                    bitsPerComponent: 8,
                    bytesPerRow: srcBPR,
                    space: targetSpace,
                    bitmapInfo: bitmapInfo
                  )
            else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
            return true
        }
        guard drewSrc else { return nil }

        let scale = min(Double(contentMaxPx) / Double(srcW), Double(contentMaxPx) / Double(srcH))
        let dstW = max(1, min(contentMaxPx, Int((Double(srcW) * scale).rounded())))
        let dstH = max(1, min(contentMaxPx, Int((Double(srcH) * scale).rounded())))

        let scaledBPR = dstW * 4
        let scaledBuf: [UInt8]
        if dstW == srcW && dstH == srcH {
            scaledBuf = srcBuf
        } else {
            var dst = [UInt8](repeating: 0, count: dstH * scaledBPR)
            let err = srcBuf.withUnsafeBytes { sRaw in
                dst.withUnsafeMutableBytes { dRaw in
                    var vSrc = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: sRaw.baseAddress),
                        height: vImagePixelCount(srcH),
                        width: vImagePixelCount(srcW),
                        rowBytes: srcBPR
                    )
                    var vDst = vImage_Buffer(
                        data: dRaw.baseAddress,
                        height: vImagePixelCount(dstH),
                        width: vImagePixelCount(dstW),
                        rowBytes: scaledBPR
                    )
                    return vImageScale_ARGB8888(&vSrc, &vDst, nil, vImage_Flags(kvImageHighQualityResampling))
                }
            }
            guard err == kvImageNoError else { return nil }
            scaledBuf = dst
        }

        var hasAlpha = false
        if sourceMayHaveAlpha {
            var i = 3
            while i < scaledBuf.count {
                if scaledBuf[i] < 252 {
                    hasAlpha = true
                    break
                }
                i += 4
            }
        }

        // Step 2: Center inside cellPx x cellPx and extrude edge pixels to tile boundaries.
        let boxX = (cellPx - dstW) / 2
        let boxY = (cellPx - dstH) / 2
        let cellBPR = cellPx * 4
        var cellBuf = [UInt8](repeating: 0, count: cellPx * cellBPR)

        cellBuf.withUnsafeMutableBytes { dRaw in
            scaledBuf.withUnsafeBytes { sRaw in
                guard let dstBase = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let srcBase = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return }
                let copyRowBytes = dstW * 4
                for y in 0..<dstH {
                    let sRow = srcBase + y * scaledBPR
                    let dRow = dstBase + (boxY + y) * cellBPR + boxX * 4
                    memcpy(dRow, sRow, copyRowBytes)

                    let leftPixel = UnsafeRawPointer(sRow).load(as: UInt32.self)
                    let rightPixel = UnsafeRawPointer(sRow + (dstW - 1) * 4).load(as: UInt32.self)
                    let dRowFull = UnsafeMutableRawPointer(dstBase + (boxY + y) * cellBPR)
                        .assumingMemoryBound(to: UInt32.self)
                    for x in 0..<boxX {
                        dRowFull[x] = leftPixel
                    }
                    for x in (boxX + dstW)..<cellPx {
                        dRowFull[x] = rightPixel
                    }
                }
                let topRow = dstBase + boxY * cellBPR
                for y in 0..<boxY {
                    memcpy(dstBase + y * cellBPR, topRow, cellBPR)
                }
                let botRow = dstBase + (boxY + dstH - 1) * cellBPR
                for y in (boxY + dstH)..<cellPx {
                    memcpy(dstBase + y * cellBPR, botRow, cellBPR)
                }
            }
        }

        return (cellBuf, dstW, dstH, boxX, boxY, hasAlpha)
    }

    /// Downsample `w x h` BGRA8888 by 2x into `w/2 x h/2` using Lanczos3/high-quality vImage resampling.
    static func downsampleHalfBGRA(_ src: [UInt8], width: Int, height: Int) -> [UInt8]? {
        let nw = max(4, width / 2)
        let nh = max(4, height / 2)
        var dst = [UInt8](repeating: 0, count: nh * nw * 4)
        let err = src.withUnsafeBytes { sRaw in
            dst.withUnsafeMutableBytes { dRaw in
                var vSrc = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: sRaw.baseAddress),
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: width * 4
                )
                var vDst = vImage_Buffer(
                    data: dRaw.baseAddress,
                    height: vImagePixelCount(nh),
                    width: vImagePixelCount(nw),
                    rowBytes: nw * 4
                )
                return vImageScale_ARGB8888(&vSrc, &vDst, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        return err == kvImageNoError ? dst : nil
    }

    /// Encode a premultiplied BGRA8 buffer (Display P3 by default) into raw ASTC payload bytes (without 16-byte header).
    /// Supports hardware-accelerated `blockSize = 8` (ASTC 8×8, 75% VRAM reduction) and `blockSize = 4` (ASTC 4×4).
    static func encodeASTCPayload(
        bgra: [UInt8],
        width: Int,
        height: Int,
        blockSize: Int,
        colorSpace: CGColorSpace = displayP3Space
    ) -> Data? {
        let effBlock = (blockSize == 8) ? 8 : 4
        let bpr = width * 4
        guard width > 0, height > 0, bgra.count >= height * bpr else { return nil }

        // Khronos `.astc` stores blocks bottom-to-top (OpenGL origin), so Apple ImageIO's
        // `org.khronos.astc` encoder vertically flips the input CGImage rows. Pre-flip rows
        // here so the stripped raw ASTC payload uploads upright into Metal's top-left MTLTexture.
        var flippedData = Data(count: height * bpr)
        bgra.withUnsafeBytes { sRaw in
            flippedData.withUnsafeMutableBytes { dRaw in
                guard let sBase = sRaw.baseAddress, let dBase = dRaw.baseAddress else { return }
                for y in 0..<height {
                    memcpy(dBase.advanced(by: y * bpr), sBase.advanced(by: (height - 1 - y) * bpr), bpr)
                }
            }
        }

        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        guard let provider = CGDataProvider(data: flippedData as CFData),
              let cgImg = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bpr,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              )
        else { return nil }

        guard let out = CFDataCreateMutable(nil, 0),
              let dest = CGImageDestinationCreateWithData(out, astcUTType, 1, nil)
        else { return nil }
        // Use string literal matching ImageIO's `kCGImagePropertyASTCBlockSize` CFString value
        // so Xcode 16.4 / macOS 15.5 SDKs (which do not expose the symbol in headers) compile cleanly.
        let astcBlockSizeKey = "kCGImagePropertyASTCBlockSize" as CFString
        let encOpts: [CFString: Any]? = effBlock == 8
            ? [astcBlockSizeKey: NSNumber(value: 0x88)]
            : nil
        CGImageDestinationAddImage(dest, cgImg, encOpts as CFDictionary?)
        guard CGImageDestinationFinalize(dest) else { return nil }

        let nsData = out as Data
        let blocksX = (width + effBlock - 1) / effBlock
        let blocksY = (height + effBlock - 1) / effBlock
        let expectedPayload = blocksX * blocksY * 16
        guard nsData.count >= 16 + expectedPayload else { return nil }
        return nsData.subdata(in: 16..<(16 + expectedPayload))
    }

    /// Encode a premultiplied BGRA8 Display P3 buffer (dimensions multiple of 4) into raw ASTC 4x4 payload bytes.
    static func encodeASTC4x4Payload(
        bgra: [UInt8],
        width: Int,
        height: Int,
        colorSpace: CGColorSpace = displayP3Space
    ) -> Data? {
        encodeASTCPayload(bgra: bgra, width: width, height: height, blockSize: 4, colorSpace: colorSpace)
    }

    /// Encode a premultiplied BGRA8 Display P3 buffer (dimensions multiple of 8) into raw ASTC 8x8 payload bytes.
    static func encodeASTC8x8Payload(
        bgra: [UInt8],
        width: Int,
        height: Int,
        colorSpace: CGColorSpace = displayP3Space
    ) -> Data? {
        encodeASTCPayload(bgra: bgra, width: width, height: height, blockSize: 8, colorSpace: colorSpace)
    }

    /// Generate ASTC mip chain payloads concatenated (mip 0 ..< mipCount) for a `cellPx x cellPx` extruded BGRA buffer.
    /// Defaults to `L0AstcAtlasStore.defaultAstcBlockSize` (8×8) and Display P3 for 4× VRAM & disk reduction with zero gamut shift.
    static func encodeASTCMipChain(
        bgra: [UInt8],
        cellPx: Int,
        mipCount: Int,
        blockSize: Int = L0AstcAtlasStore.defaultAstcBlockSize,
        colorSpace: CGColorSpace = displayP3Space
    ) -> Data? {
        let effBlock = (blockSize == 8) ? 8 : 4
        var combined = Data(capacity: expectedTotalAstcBytes(cellPx: cellPx, mipCount: mipCount, blockSize: effBlock))
        var curBuf = bgra
        var curDim = cellPx
        for mip in 0..<mipCount {
            guard let payload = encodeASTCPayload(bgra: curBuf, width: curDim, height: curDim, blockSize: effBlock, colorSpace: colorSpace) else {
                return nil
            }
            combined.append(payload)
            if mip + 1 < mipCount {
                guard let next = downsampleHalfBGRA(curBuf, width: curDim, height: curDim) else {
                    return nil
                }
                curBuf = next
                curDim /= 2
            }
        }
        return combined
    }

    static func expectedTotalAstcBytes(
        cellPx: Int,
        mipCount: Int,
        blockSize: Int = L0AstcAtlasStore.defaultAstcBlockSize
    ) -> Int {
        let effBlock = (blockSize == 8) ? 8 : 4
        var total = 0
        var dim = cellPx
        for _ in 0..<mipCount {
            let bx = (dim + effBlock - 1) / effBlock
            let by = (dim + effBlock - 1) / effBlock
            total += bx * by * 16
            dim = max(effBlock, dim / 2)
        }
        return total
    }

    // MARK: - Pure-Swift BC7 Mode 6 (`bc7_rgbaUnorm_srgb`) Encoder for Intel / AMD GPUs

    /// Khronos BC7 4-bit interpolation weight table (`aWeight4`, denominator 64).
    @inline(__always)
    private static func bc7Weight(at index: Int) -> Int32 {
        switch index {
        case 0: return 0
        case 1: return 4
        case 2: return 9
        case 3: return 13
        case 4: return 17
        case 5: return 21
        case 6: return 26
        case 7: return 30
        case 8: return 34
        case 9: return 38
        case 10: return 43
        case 11: return 47
        case 12: return 51
        case 13: return 55
        case 14: return 60
        default: return 64
        }
    }

    /// Quantize a single RGBA endpoint in `[0, 255]` to 7-bit components + shared 1-bit P-bit (`(q << 1) | p`).
    @inline(__always)
    private static func quantizeBC7Mode6Endpoint(
        _ ep: SIMD4<Float>
    ) -> (q: SIMD4<Int32>, p: UInt64, recon: SIMD4<Int32>) {
        let alphaWeight: Float = (ep.w >= 254.5 || ep.w <= 0.5) ? 4.0 : 1.0
        var bestQ = SIMD4<Int32>.zero
        var bestP: UInt64 = 0
        var bestRecon = SIMD4<Int32>.zero
        var bestErr: Float = .greatestFiniteMagnitude

        for pBit: Int32 in 0...1 {
            let pf = Float(pBit)
            let qr = Int32(max(0, min(127, Int(((ep.x - pf) * 0.5).rounded()))))
            let qg = Int32(max(0, min(127, Int(((ep.y - pf) * 0.5).rounded()))))
            let qb = Int32(max(0, min(127, Int(((ep.z - pf) * 0.5).rounded()))))
            let qa = Int32(max(0, min(127, Int(((ep.w - pf) * 0.5).rounded()))))

            let rr = (qr << 1) | pBit
            let rg = (qg << 1) | pBit
            let rb = (qb << 1) | pBit
            let ra = (qa << 1) | pBit

            let dr = Float(rr) - ep.x
            let dg = Float(rg) - ep.y
            let db = Float(rb) - ep.z
            let da = Float(ra) - ep.w
            let err = dr * dr + dg * dg + db * db + (da * da) * alphaWeight
            if err < bestErr {
                bestErr = err
                bestQ = SIMD4<Int32>(qr, qg, qb, qa)
                bestP = UInt64(pBit)
                bestRecon = SIMD4<Int32>(rr, rg, rb, ra)
            }
        }
        return (bestQ, bestP, bestRecon)
    }

    /// Encode a single 4×4 RGBA8 block (16 pixels in top-left row-major order, each `[r, g, b, a]` in `0...255`)
    /// into a 16-byte Khronos BC7 Mode 6 block (`bc7_rgbaUnorm_srgb` / `bc7_rgbaUnorm`).
    static func encodeBC7Mode6Block(
        rgba16: UnsafeBufferPointer<SIMD4<Float>>,
        into dst: UnsafeMutableRawPointer
    ) {
        var bbMin = rgba16[0]
        var bbMax = rgba16[0]
        var sum = SIMD4<Float>.zero
        for i in 0..<16 {
            let p = rgba16[i]
            bbMin = simd_min(bbMin, p)
            bbMax = simd_max(bbMax, p)
            sum += p
        }

        // Fast path for uniform / solid 4×4 blocks (extruded borders, flat UI regions).
        let span = bbMax - bbMin
        if span.x <= 0.001 && span.y <= 0.001 && span.z <= 0.001 && span.w <= 0.001 {
            let q = quantizeBC7Mode6Endpoint(rgba16[0])
            let lo: UInt64 = 0x40
                | (UInt64(q.q.x) << 7)  | (UInt64(q.q.x) << 14)
                | (UInt64(q.q.y) << 21) | (UInt64(q.q.y) << 28)
                | (UInt64(q.q.z) << 35) | (UInt64(q.q.z) << 42)
                | (UInt64(q.q.w) << 49) | (UInt64(q.q.w) << 56)
                | (q.p << 63)
            let hi: UInt64 = q.p // P1 at bit 0, all 16 indices = 0
            dst.storeBytes(of: lo.littleEndian, toByteOffset: 0, as: UInt64.self)
            dst.storeBytes(of: hi.littleEndian, toByteOffset: 8, as: UInt64.self)
            return
        }

        // Principal-axis estimation (bounding-box diagonal + 2 covariance power iterations).
        let avg = sum * (1.0 / 16.0)
        var axis = span
        for _ in 0..<2 {
            var nextAxis = SIMD4<Float>.zero
            for i in 0..<16 {
                let d = rgba16[i] - avg
                let dot = d.x * axis.x + d.y * axis.y + d.z * axis.z + d.w * axis.w
                nextAxis += d * dot
            }
            let lenSq = nextAxis.x * nextAxis.x + nextAxis.y * nextAxis.y + nextAxis.z * nextAxis.z + nextAxis.w * nextAxis.w
            if lenSq > 1e-6 {
                axis = nextAxis * (1.0 / sqrt(lenSq))
            }
        }

        var minProj: Float = .greatestFiniteMagnitude
        var maxProj: Float = -.greatestFiniteMagnitude
        var ep0 = bbMin
        var ep1 = bbMax
        for i in 0..<16 {
            let p = rgba16[i]
            let proj = p.x * axis.x + p.y * axis.y + p.z * axis.z + p.w * axis.w
            if proj < minProj {
                minProj = proj
                ep0 = p
            }
            if proj > maxProj {
                maxProj = proj
                ep1 = p
            }
        }

        // Initial projection + 1-pass least-squares endpoint refinement using exact BC7 weights.
        let dir = ep1 - ep0
        let dirLenSq = dir.x * dir.x + dir.y * dir.y + dir.z * dir.z + dir.w * dir.w
        if dirLenSq > 1e-4 {
            let invDirLenSq = 1.0 / dirLenSq
            var a00: Float = 0
            var a01: Float = 0
            var a11: Float = 0
            var b0 = SIMD4<Float>.zero
            var b1 = SIMD4<Float>.zero
            for i in 0..<16 {
                let p = rgba16[i]
                let d = p - ep0
                let t = max(0.0, min(1.0, (d.x * dir.x + d.y * dir.y + d.z * dir.z + d.w * dir.w) * invDirLenSq))
                let idx = max(0, min(15, Int((t * 15.0).rounded())))
                let w = Float(bc7Weight(at: idx)) * (1.0 / 64.0)
                let omw = 1.0 - w
                a00 += omw * omw
                a01 += omw * w
                a11 += w * w
                b0 += p * omw
                b1 += p * w
            }
            let det = a00 * a11 - a01 * a01
            if det > 1e-4 {
                let invDet = 1.0 / det
                let ref0 = (b0 * a11 - b1 * a01) * invDet
                let ref1 = (b1 * a00 - b0 * a01) * invDet
                ep0 = simd_clamp(ref0, SIMD4<Float>(repeating: 0.0), SIMD4<Float>(repeating: 255.0))
                ep1 = simd_clamp(ref1, SIMD4<Float>(repeating: 0.0), SIMD4<Float>(repeating: 255.0))
            }
        }

        var q0 = quantizeBC7Mode6Endpoint(ep0)
        var q1 = quantizeBC7Mode6Endpoint(ep1)

        // Assign exact optimal 4-bit indices against reconstructed 8-bit hardware endpoints.
        let r0f = SIMD4<Float>(Float(q0.recon.x), Float(q0.recon.y), Float(q0.recon.z), Float(q0.recon.w))
        let r1f = SIMD4<Float>(Float(q1.recon.x), Float(q1.recon.y), Float(q1.recon.z), Float(q1.recon.w))
        let rDir = r1f - r0f
        let rLenSq = rDir.x * rDir.x + rDir.y * rDir.y + rDir.z * rDir.z + rDir.w * rDir.w
        let invRLenSq = rLenSq > 1e-4 ? (1.0 / rLenSq) : 0.0

        var idxBuf = SIMD16<UInt8>(repeating: 0)
        for i in 0..<16 {
            let p: SIMD4<Float> = rgba16[i]
            let approx: Int
            if invRLenSq > 0 {
                let d: SIMD4<Float> = p - r0f
                let dot: Float = d.x * rDir.x + d.y * rDir.y + d.z * rDir.z + d.w * rDir.w
                let t: Float = max(0.0, min(1.0, dot * invRLenSq))
                approx = max(0, min(15, Int((t * 15.0).rounded())))
            } else {
                approx = 0
            }
            let loCand = max(0, approx - 1)
            let hiCand = min(15, approx + 1)
            var bestIdx = approx
            var bestErr: Float = .greatestFiniteMagnitude
            for c in loCand...hiCand {
                let w = bc7Weight(at: c)
                let omw = 64 - w
                let cr = Float((omw * q0.recon.x + w * q1.recon.x + 32) >> 6) - p.x
                let cg = Float((omw * q0.recon.y + w * q1.recon.y + 32) >> 6) - p.y
                let cb = Float((omw * q0.recon.z + w * q1.recon.z + 32) >> 6) - p.z
                let ca = Float((omw * q0.recon.w + w * q1.recon.w + 32) >> 6) - p.w
                let err: Float = cr * cr + cg * cg + cb * cb + ca * ca
                if err < bestErr {
                    bestErr = err
                    bestIdx = c
                }
            }
            idxBuf[i] = UInt8(bestIdx)
        }

        // BC7 Mode 6 anchor constraint: MSB of index[0] MUST be 0 (`idx[0] < 8`).
        if idxBuf[0] >= 8 {
            swap(&q0, &q1)
            for i in 0..<16 {
                idxBuf[i] = 15 - idxBuf[i]
            }
        }

        // Pack 128-bit Mode 6 block:
        // lo [0..63]: mode(7)=0x40, R0(7), R1(7), G0(7), G1(7), B0(7), B1(7), A0(7), A1(7), P0(1)
        // hi [0..63]: P1(1), idx0(3), idx1..idx15(4 each)
        var lo: UInt64 = 0x40
        lo |= UInt64(q0.q.x) << 7
        lo |= UInt64(q1.q.x) << 14
        lo |= UInt64(q0.q.y) << 21
        lo |= UInt64(q1.q.y) << 28
        lo |= UInt64(q0.q.z) << 35
        lo |= UInt64(q1.q.z) << 42
        lo |= UInt64(q0.q.w) << 49
        lo |= UInt64(q1.q.w) << 56
        lo |= q0.p << 63

        var hi: UInt64 = q1.p | ((UInt64(idxBuf[0]) & 0x7) << 1)
        for i in 1..<16 {
            hi |= (UInt64(idxBuf[i]) & 0xF) << UInt64(i * 4)
        }

        dst.storeBytes(of: lo.littleEndian, toByteOffset: 0, as: UInt64.self)
        dst.storeBytes(of: hi.littleEndian, toByteOffset: 8, as: UInt64.self)
    }

    @inline(__always)
    private static func simd_min(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> SIMD4<Float> {
        SIMD4<Float>(min(a.x, b.x), min(a.y, b.y), min(a.z, b.z), min(a.w, b.w))
    }

    @inline(__always)
    private static func simd_max(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> SIMD4<Float> {
        SIMD4<Float>(max(a.x, b.x), max(a.y, b.y), max(a.z, b.z), max(a.w, b.w))
    }

    @inline(__always)
    private static func simd_clamp(_ v: SIMD4<Float>, _ lo: SIMD4<Float>, _ hi: SIMD4<Float>) -> SIMD4<Float> {
        SIMD4<Float>(
            max(lo.x, min(hi.x, v.x)),
            max(lo.y, min(hi.y, v.y)),
            max(lo.z, min(hi.z, v.z)),
            max(lo.w, min(hi.w, v.w))
        )
    }

    /// Encode a top-left premultiplied BGRA8 buffer (Display P3) into raw BC7 Mode 6 payload bytes
    /// suitable for direct upload into `MTLPixelFormat.bc7_rgbaUnorm_srgb`.
    static func encodeBC7Payload(
        bgra: [UInt8],
        width: Int,
        height: Int
    ) -> Data? {
        let bpr = width * 4
        guard width > 0, height > 0, bgra.count >= height * bpr else { return nil }
        let blocksX = (width + 3) / 4
        let blocksY = (height + 3) / 4
        var out = Data(count: blocksX * blocksY * 16)

        var blockPixels = (
            SIMD4<Float>.zero, SIMD4<Float>.zero, SIMD4<Float>.zero, SIMD4<Float>.zero,
            SIMD4<Float>.zero, SIMD4<Float>.zero, SIMD4<Float>.zero, SIMD4<Float>.zero,
            SIMD4<Float>.zero, SIMD4<Float>.zero, SIMD4<Float>.zero, SIMD4<Float>.zero,
            SIMD4<Float>.zero, SIMD4<Float>.zero, SIMD4<Float>.zero, SIMD4<Float>.zero
        )

        bgra.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress,
                      let dstBase = dstRaw.baseAddress
                else { return }
                withUnsafeMutablePointer(to: &blockPixels) { tupPtr in
                    tupPtr.withMemoryRebound(to: SIMD4<Float>.self, capacity: 16) { pixPtr in
                        let pixBuf = UnsafeBufferPointer(start: pixPtr, count: 16)
                        var blockIdx = 0
                        for by in 0..<blocksY {
                            let y0 = by * 4
                            for bx in 0..<blocksX {
                                let x0 = bx * 4
                                var k = 0
                                for dy in 0..<4 {
                                    let py = min(height - 1, y0 + dy)
                                    let rowOff = py * bpr
                                    for dx in 0..<4 {
                                        let px = min(width - 1, x0 + dx)
                                        let o = rowOff + px * 4
                                        // BGRA8 input -> RGBA order required by `bc7_rgbaUnorm_srgb`
                                        pixPtr[k] = SIMD4<Float>(
                                            Float(srcBase[o + 2]),
                                            Float(srcBase[o + 1]),
                                            Float(srcBase[o]),
                                            Float(srcBase[o + 3])
                                        )
                                        k += 1
                                    }
                                }
                                encodeBC7Mode6Block(rgba16: pixBuf, into: dstBase.advanced(by: blockIdx * 16))
                                blockIdx += 1
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    /// Generate BC7 Mode 6 mip chain payloads concatenated (`mip 0 ..< mipCount`) for a `cellPx x cellPx`
    /// extruded premultiplied Display P3 BGRA8 buffer (`64x64` × 4 mips = `5,440 B`).
    static func encodeBC7MipChain(
        bgra: [UInt8],
        cellPx: Int,
        mipCount: Int
    ) -> Data? {
        var combined = Data(capacity: expectedTotalBC7Bytes(cellPx: cellPx, mipCount: mipCount))
        var curBuf = bgra
        var curDim = cellPx
        for mip in 0..<mipCount {
            guard let payload = encodeBC7Payload(bgra: curBuf, width: curDim, height: curDim) else {
                return nil
            }
            combined.append(payload)
            if mip + 1 < mipCount {
                guard let next = downsampleHalfBGRA(curBuf, width: curDim, height: curDim) else {
                    return nil
                }
                curBuf = next
                curDim /= 2
            }
        }
        return combined
    }

    static func expectedTotalBC7Bytes(
        cellPx: Int,
        mipCount: Int
    ) -> Int {
        var total = 0
        var dim = cellPx
        for _ in 0..<mipCount {
            let bx = (dim + 3) / 4
            let by = (dim + 3) / 4
            total += bx * by * 16
            dim = max(4, dim / 2)
        }
        return total
    }
}
