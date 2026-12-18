import AppKit
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import QuartzCore

// MARK: - Gigapixel Multi-Level Mip & HDR (.rgba16Float) Tiled Pyramid Cache (>8192 px, 1024x1024 On-Demand Regions)

final class StageTiledPyramid: @unchecked Sendable {
    struct TileKey: Hashable {
        let level: Int
        let col: Int
        let row: Int
    }

    struct TileEntry {
        let key: TileKey
        let texture: MTLTexture
        let uvSubRect: SIMD4<Float> // u0, v0, uSpan, vSpan in full image space
        let contentPixelWidth: Int
        let apronInsetU: Float      // apron / texWidth
        let apronInsetV: Float      // apron / texHeight
        let uploadedAt: CFTimeInterval
        let isHDR: Bool
        let byteCost: Int
        var lastTick: UInt64
    }

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue?
    /// Interior content size (1020) + 2px apron on each side = 1024x1024 GPU texture.
    let tileContentSize: Int = 1020
    let tileApron: Int = 2
    let tileSize: Int = 1024
    let maxResidentTiles: Int = 64
    let maxResidentBytes: Int = 256 * 1024 * 1024
    let fullPixelWidth: Int
    let fullPixelHeight: Int
    let maxMipLevel: Int
    let isHDR: Bool

    private let sourceURL: URL?
    private let isRawLinear16: Bool
    private let rawExposureEV: Float
    private let ciContext: CIContext

    private let lock = NSLock()
    private var lazyBaseCI: CIImage?
    private var didAttemptBaseCILoad: Bool = false
    private var fallbackCGImage: CGImage?
    private var tiles: [TileKey: TileEntry] = [:]
    private var residentBytes: Int = 0
    private var inFlight: Set<TileKey> = []
    private var tick: UInt64 = 0
    private var cancelled: Bool = false
    private let decodeQueue = DispatchQueue(label: "com.trove.stage.tiles", qos: .userInitiated, attributes: .concurrent)
    private var colorSpaceP3: CGColorSpace { RenderColorSpace.displayP3 }
    private var colorSpaceExtendedLinearP3: CGColorSpace { RenderColorSpace.extendedLinearDisplayP3 }

    /// Region-on-demand disk-backed pyramid (never keeps a 100MP `CGImage` resident in RAM).
    init(
        device: MTLDevice,
        commandQueue: MTLCommandQueue?,
        sourceURL: URL,
        fullPixelSize: CGSize,
        isHDR: Bool,
        isRawLinear16: Bool = false,
        rawExposureEV: Float = 0.0
    ) {
        self.device = device
        self.commandQueue = commandQueue
        self.sourceURL = sourceURL
        self.isRawLinear16 = isRawLinear16
        self.rawExposureEV = rawExposureEV
        self.fallbackCGImage = nil
        self.fullPixelWidth = max(1, Int(fullPixelSize.width.rounded()))
        self.fullPixelHeight = max(1, Int(fullPixelSize.height.rounded()))
        self.isHDR = isHDR
        self.maxMipLevel = Self.computeMaxMipLevel(width: self.fullPixelWidth, height: self.fullPixelHeight)
        self.ciContext = Self.makeCIContext(device: device)
    }

    /// Fallback initializer for non-file sources (e.g. Apple Photos URI) with multi-level mip & HDR support.
    init(device: MTLDevice, commandQueue: MTLCommandQueue?, fullCGImage: CGImage, isHDR: Bool = false) {
        self.device = device
        self.commandQueue = commandQueue
        self.sourceURL = nil
        self.isRawLinear16 = false
        self.rawExposureEV = 0.0
        self.fallbackCGImage = fullCGImage
        self.fullPixelWidth = max(1, fullCGImage.width)
        self.fullPixelHeight = max(1, fullCGImage.height)
        self.isHDR = isHDR
        self.maxMipLevel = Self.computeMaxMipLevel(width: self.fullPixelWidth, height: self.fullPixelHeight)
        self.ciContext = Self.makeCIContext(device: device)
    }

    private static func computeMaxMipLevel(width: Int, height: Int) -> Int {
        var longEdge = max(width, height)
        var lvl = 0
        while longEdge > 4096 && lvl < 4 {
            longEdge = (longEdge + 1) / 2
            lvl += 1
        }
        return lvl
    }

    private static func makeCIContext(device: MTLDevice) -> CIContext {
        CIContext(
            mtlDevice: device,
            options: [
                .workingColorSpace: RenderColorSpace.extendedLinearDisplayP3,
                .workingFormat: CIFormat.RGBAh,
                .cacheIntermediates: false,
            ]
        )
    }

    private func levelDimensions(for level: Int) -> (width: Int, height: Int, cols: Int, rows: Int, scaleFactor: Int) {
        let clamped = max(0, min(maxMipLevel, level))
        let scaleFactor = 1 << clamped
        let lw = max(1, (fullPixelWidth + scaleFactor - 1) / scaleFactor)
        let lh = max(1, (fullPixelHeight + scaleFactor - 1) / scaleFactor)
        let c = (lw + tileContentSize - 1) / tileContentSize
        let r = (lh + tileContentSize - 1) / tileContentSize
        return (lw, lh, c, r, scaleFactor)
    }

    func invalidate() {
        lock.lock()
        cancelled = true
        lazyBaseCI = nil
        fallbackCGImage = nil
        tiles.removeAll()
        residentBytes = 0
        inFlight.removeAll()
        lock.unlock()
    }

    func visibleTiles(
        forNormalizedRect normRect: CGRect,
        drawPixelSize: CGSize,
        onTileReady: @escaping @Sendable () -> Void
    ) -> [TileEntry] {
        let clampedMinX = max(0.0, min(1.0, normRect.minX))
        let clampedMaxX = max(0.0, min(1.0, normRect.maxX))
        let clampedMinY = max(0.0, min(1.0, normRect.minY))
        let clampedMaxY = max(0.0, min(1.0, normRect.maxY))
        guard clampedMaxX > clampedMinX && clampedMaxY > clampedMinY else { return [] }

        let ratio = max(
            Double(fullPixelWidth) / max(1.0, Double(drawPixelSize.width)),
            Double(fullPixelHeight) / max(1.0, Double(drawPixelSize.height))
        )
        let targetLevel: Int
        if ratio <= 1.35 {
            targetLevel = 0
        } else {
            targetLevel = min(maxMipLevel, max(0, Int(floor(log2(ratio)))))
        }

        let dims = levelDimensions(for: targetLevel)
        let c0 = max(0, min(dims.cols - 1, Int(floor(clampedMinX * Double(dims.width) / Double(tileContentSize)))))
        let c1 = max(c0, min(dims.cols - 1, Int(floor(clampedMaxX * Double(dims.width) / Double(tileContentSize)))))
        let r0 = max(0, min(dims.rows - 1, Int(floor(clampedMinY * Double(dims.height) / Double(tileContentSize)))))
        let r1 = max(r0, min(dims.rows - 1, Int(floor(clampedMaxY * Double(dims.height) / Double(tileContentSize)))))

        var readyCoarse: [TileEntry] = []
        var seenCoarse = Set<TileKey>()
        var readyFine: [TileEntry] = []
        var missing: [TileKey] = []

        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return []
        }
        tick &+= 1
        let curTick = tick
        for row in r0...r1 {
            for col in c0...c1 {
                let k = TileKey(level: targetLevel, col: col, row: row)
                if var hit = tiles[k] {
                    hit.lastTick = curTick
                    tiles[k] = hit
                    readyFine.append(hit)
                } else {
                    // Paint any resident coarser ancestor tile underneath while this fine tile decodes.
                    if targetLevel < maxMipLevel {
                        for parentLvl in (targetLevel + 1)...maxMipLevel {
                            let shift = parentLvl - targetLevel
                            let pk = TileKey(level: parentLvl, col: col >> shift, row: row >> shift)
                            if var pHit = tiles[pk], seenCoarse.insert(pk).inserted {
                                pHit.lastTick = curTick
                                tiles[pk] = pHit
                                readyCoarse.append(pHit)
                                break
                            }
                        }
                    }
                    if !inFlight.contains(k) {
                        missing.append(k)
                    }
                }
            }
        }
        let canDecode = (sourceURL != nil || fallbackCGImage != nil)
        var toDispatch: [TileKey] = []
        if canDecode, !missing.isEmpty {
            // Prioritize tiles closest to viewport center for snappy panning
            let midCol = Double(c0 + c1) * 0.5
            let midRow = Double(r0 + r1) * 0.5
            missing.sort { lhs, rhs in
                let dl = hypot(Double(lhs.col) - midCol, Double(lhs.row) - midRow)
                let dr = hypot(Double(rhs.col) - midCol, Double(rhs.row) - midRow)
                return dl < dr
            }
            toDispatch = Array(missing.prefix(8))
            for key in toDispatch {
                inFlight.insert(key)
            }
        }
        lock.unlock()

        if !toDispatch.isEmpty {
            for key in toDispatch {
                decodeQueue.async { [weak self] in
                    self?.buildTile(key: key, onReady: onTileReady)
                }
            }
        }
        // Coarser ancestor tiles paint first (descending level), then crisp target-level tiles on top.
        if readyCoarse.count > 1 {
            readyCoarse.sort { $0.key.level > $1.key.level }
        }
        return readyCoarse + readyFine
    }

    private func resolveBaseCIImage() -> CIImage? {
        lock.lock()
        if cancelled {
            lock.unlock()
            return nil
        }
        if didAttemptBaseCILoad {
            let cached = lazyBaseCI
            lock.unlock()
            return cached
        }
        lock.unlock()

        var built: CIImage?
        if let url = sourceURL, !ICloudPlatformService.isDataless(path: url.path) {
            if isRawLinear16, let filter = CIRAWFilter(imageURL: url) {
                filter.exposure = rawExposureEV
                filter.boostAmount = 1.0
                filter.isDraftModeEnabled = false
                filter.extendedDynamicRangeAmount = 1.0
                built = filter.outputImage
            } else {
                var opts: [CIImageOption: Any] = [.applyOrientationProperty: true]
                if isHDR {
                    if #available(macOS 14.0, *) {
                        opts[.expandToHDR] = true
                    }
                }
                built = CIImage(contentsOf: url, options: opts)
                    ?? CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
            }
        }

        if var ci = built, !ci.extent.isEmpty {
            if ci.extent.origin.x != 0 || ci.extent.origin.y != 0 {
                ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.origin.x, y: -ci.extent.origin.y))
            }
            let sx = Double(fullPixelWidth) / max(1.0, Double(ci.extent.width))
            let sy = Double(fullPixelHeight) / max(1.0, Double(ci.extent.height))
            if abs(sx - 1.0) > 0.002 || abs(sy - 1.0) > 0.002 {
                ci = ci.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            }
            built = ci
        }

        lock.lock()
        if !cancelled && !didAttemptBaseCILoad {
            didAttemptBaseCILoad = true
            lazyBaseCI = built
        }
        let resolved = cancelled ? nil : lazyBaseCI
        lock.unlock()
        return resolved
    }

    private func renderTileCGImage(
        key: TileKey,
        lx0: Int,
        ly0: Int,
        lw: Int,
        lh: Int,
        apron: Int,
        levelW: Int,
        levelH: Int,
        scaleFactor: Int
    ) -> CGImage? {
        let texW = lw + apron * 2
        let texH = lh + apron * 2
        // 1. Primary path: CoreImage lazy region-on-demand decode with 2px clamped overlap apron
        // (eliminates 1px tile seams for 5-tap Catmull-Rom & Sobel Focus Peaking).
        if let baseCI = resolveBaseCIImage() {
            let levelCI: CIImage
            if scaleFactor > 1 {
                let s = 1.0 / Double(scaleFactor)
                levelCI = baseCI.clampedToExtent().transformed(by: CGAffineTransform(scaleX: s, y: s))
            } else {
                levelCI = baseCI.clampedToExtent()
            }
            // CoreImage uses bottom-left origin; Metal tile rows run top-down (v=0 at top).
            let ciY = Double(levelH - (ly0 + lh) - apron)
            let ciRect = CGRect(x: Double(lx0 - apron), y: ciY, width: Double(texW), height: Double(texH))
            let fmt: CIFormat = isHDR ? .RGBAh : .BGRA8
            let cs: CGColorSpace = isHDR ? colorSpaceExtendedLinearP3 : colorSpaceP3
            if let tileCG = ciContext.createCGImage(levelCI, from: ciRect, format: fmt, colorSpace: cs, deferred: false) {
                return tileCG
            }
        }

        // 2. Fallback path: non-file CGImage source (e.g. Apple Photos URI) with clamped apron crop
        let fbCG: CGImage? = lock.withLock { cancelled ? nil : fallbackCGImage }
        if let fbCG {
            let rawX0 = (lx0 - apron) * scaleFactor
            let rawY0 = (ly0 - apron) * scaleFactor
            let fx0 = max(0, min(fullPixelWidth - 1, rawX0))
            let fy0 = max(0, min(fullPixelHeight - 1, rawY0))
            let fx1 = max(fx0 + 1, min(fullPixelWidth, rawX0 + texW * scaleFactor))
            let fy1 = max(fy0 + 1, min(fullPixelHeight, rawY0 + texH * scaleFactor))
            let fw = fx1 - fx0
            let fh = fy1 - fy0
            guard fw > 0, fh > 0 else { return nil }
            return fbCG.cropping(to: CGRect(x: fx0, y: fy0, width: fw, height: fh))
        }
        return nil
    }

    private func buildTile(key: TileKey, onReady: @escaping @Sendable () -> Void) {
        let dims = levelDimensions(for: key.level)
        let lx0 = key.col * tileContentSize
        let ly0 = key.row * tileContentSize
        let contentW = min(tileContentSize, dims.width - lx0)
        let contentH = min(tileContentSize, dims.height - ly0)
        let apron = tileApron
        let texW = contentW + apron * 2
        let texH = contentH + apron * 2
        guard contentW > 0, contentH > 0,
              let tileCG = renderTileCGImage(
                  key: key,
                  lx0: lx0,
                  ly0: ly0,
                  lw: contentW,
                  lh: contentH,
                  apron: apron,
                  levelW: dims.width,
                  levelH: dims.height,
                  scaleFactor: dims.scaleFactor
              )
        else {
            lock.withLock { _ = inFlight.remove(key) }
            return
        }

        let uploadedTex: MTLTexture?
        let tileIsHDR: Bool
        let tileByteCost: Int

        if isHDR {
            let bpr = texW * 8
            var bytes = Data(count: texH * bpr)
            let drew: Bool = bytes.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: texW,
                          height: texH,
                          bitsPerComponent: 16,
                          bytesPerRow: bpr,
                          space: colorSpaceExtendedLinearP3,
                          bitmapInfo: RenderColorSpace.rgba16FloatBitmapInfo
                      )
                else { return false }
                ctx.interpolationQuality = .high
                ctx.draw(tileCG, in: CGRect(x: 0, y: 0, width: texW, height: texH))
                return true
            }
            if drew {
                let td = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba16Float,
                    width: texW,
                    height: texH,
                    mipmapped: true
                )
                td.usage = [.shaderRead]
                td.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
                if let tex = device.makeTexture(descriptor: td) {
                    bytes.withUnsafeBytes { ptr in
                        if let base = ptr.baseAddress {
                            tex.replace(
                                region: MTLRegionMake2D(0, 0, texW, texH),
                                mipmapLevel: 0,
                                withBytes: base,
                                bytesPerRow: bpr
                            )
                        }
                    }
                    if tex.mipmapLevelCount > 1,
                       let q = commandQueue ?? device.makeCommandQueue(),
                       let cb = q.makeCommandBuffer(),
                       let blit = cb.makeBlitCommandEncoder()
                    {
                        blit.generateMipmaps(for: tex)
                        blit.endEncoding()
                        cb.commit()
                    }
                    uploadedTex = tex
                    tileIsHDR = true
                    tileByteCost = (texH * bpr * 4) / 3
                } else {
                    uploadedTex = nil
                    tileIsHDR = false
                    tileByteCost = 0
                }
            } else {
                uploadedTex = nil
                tileIsHDR = false
                tileByteCost = 0
            }
        } else {
            let bpr = texW * 4
            var bytes = Data(count: texH * bpr)
            let drew: Bool = bytes.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress,
                      let ctx = RenderColorSpace.makeP3BGRAContext(
                          data: base,
                          width: texW,
                          height: texH,
                          bytesPerRow: bpr
                      )
                else { return false }
                ctx.interpolationQuality = .high
                ctx.draw(tileCG, in: CGRect(x: 0, y: 0, width: texW, height: texH))
                return true
            }
            if drew {
                let td = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm_srgb,
                    width: texW,
                    height: texH,
                    mipmapped: true
                )
                td.usage = [.shaderRead]
                td.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
                if let tex = device.makeTexture(descriptor: td) {
                    bytes.withUnsafeBytes { ptr in
                        if let base = ptr.baseAddress {
                            tex.replace(
                                region: MTLRegionMake2D(0, 0, texW, texH),
                                mipmapLevel: 0,
                                withBytes: base,
                                bytesPerRow: bpr
                            )
                        }
                    }
                    if tex.mipmapLevelCount > 1,
                       let q = commandQueue ?? device.makeCommandQueue(),
                       let cb = q.makeCommandBuffer(),
                       let blit = cb.makeBlitCommandEncoder()
                    {
                        blit.generateMipmaps(for: tex)
                        blit.endEncoding()
                        cb.commit()
                    }
                    uploadedTex = tex
                    tileIsHDR = false
                    tileByteCost = (texH * bpr * 4) / 3
                } else {
                    uploadedTex = nil
                    tileIsHDR = false
                    tileByteCost = 0
                }
            } else {
                uploadedTex = nil
                tileIsHDR = false
                tileByteCost = 0
            }
        }

        guard let tex = uploadedTex else {
            lock.withLock { _ = inFlight.remove(key) }
            return
        }

        let fullX0 = lx0 * dims.scaleFactor
        let fullY0 = ly0 * dims.scaleFactor
        let fullSpanW = min(contentW * dims.scaleFactor, fullPixelWidth - fullX0)
        let fullSpanH = min(contentH * dims.scaleFactor, fullPixelHeight - fullY0)
        let uvRect = SIMD4<Float>(
            Float(fullX0) / Float(fullPixelWidth),
            Float(fullY0) / Float(fullPixelHeight),
            Float(fullSpanW) / Float(fullPixelWidth),
            Float(fullSpanH) / Float(fullPixelHeight)
        )
        let apronInsetU = Float(apron) / Float(max(1, texW))
        let apronInsetV = Float(apron) / Float(max(1, texH))
        let uploadTime = CACurrentMediaTime()

        var shouldNotify = false
        lock.lock()
        inFlight.remove(key)
        if !cancelled {
            tick &+= 1
            if let old = tiles.removeValue(forKey: key) {
                residentBytes = max(0, residentBytes - old.byteCost)
            }
            tiles[key] = TileEntry(
                key: key,
                texture: tex,
                uvSubRect: uvRect,
                contentPixelWidth: contentW,
                apronInsetU: apronInsetU,
                apronInsetV: apronInsetV,
                uploadedAt: uploadTime,
                isHDR: tileIsHDR,
                byteCost: tileByteCost,
                lastTick: tick
            )
            residentBytes += tileByteCost
            // Pin coarsest `maxMipLevel` root tiles against eviction so zooming back out on 6K displays
            // never flashes coarse gaps.
            while tiles.count > maxResidentTiles || residentBytes > maxResidentBytes {
                let evictable = tiles.filter { $0.key.level < maxMipLevel }
                let pool = evictable.isEmpty ? tiles : evictable
                if let victim = pool.min(by: { $0.value.lastTick < $1.value.lastTick }) {
                    tiles.removeValue(forKey: victim.key)
                    residentBytes = max(0, residentBytes - victim.value.byteCost)
                } else { break }
            }
            shouldNotify = true
        }
        lock.unlock()

        if shouldNotify {
            DispatchQueue.main.async { onReady() }
        }
    }
}

// MARK: - Process-Wide Cached Metal Stage Pipelines & Bounded GPU Texture Cache

final class MetalStagePipelineCache: @unchecked Sendable {
    static let shared = MetalStagePipelineCache()

    final class DeviceBundle {
        let device: MTLDevice
        let commandQueue: MTLCommandQueue?
        let library: MTLLibrary?
        let sdrBackdropPSO: MTLRenderPipelineState?
        let sdrImagePSO: MTLRenderPipelineState?
        let linearSampler: MTLSamplerState?
        let nearestSampler: MTLSamplerState?
        let repeatLinearSampler: MTLSamplerState?
        let repeatNearestSampler: MTLSamplerState?
        let fallbackTex: MTLTexture?
        let fallbackLUT3D: MTLTexture?

        var edrCompiled: Bool = false
        var edrBackdropPSO: MTLRenderPipelineState?
        var edrImagePSO: MTLRenderPipelineState?

        var histogramCompiled: Bool = false
        var histogramComputePSO: MTLComputePipelineState?

        var opticalProbeCompiled: Bool = false
        var opticalProbeComputePSO: MTLComputePipelineState?

        init(device: MTLDevice) {
            self.device = device
            self.commandQueue = device.makeCommandQueue()

            let opts = MTLCompileOptions()
            opts.languageVersion = .version2_4
            let lib: MTLLibrary?
            do {
                lib = try device.makeLibrary(source: kMetalMediaStageShaderSource, options: opts)
            } catch {
                let msg = "[MetalMediaStageView] Metal shader compile failed: \(error.localizedDescription)"
                fputs("\(msg)\n", stderr)
                TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
                lib = nil
            }
            self.library = lib

            self.sdrBackdropPSO = Self.buildPSO(
                device: device, library: lib,
                v: "troveStageBackdropVertex", f: "troveStageBackdropFragment",
                fmt: .bgra8Unorm_srgb, blend: false
            )
            self.sdrImagePSO = Self.buildPSO(
                device: device, library: lib,
                v: "troveStageImageVertex", f: "troveStageImageFragment",
                fmt: .bgra8Unorm_srgb, blend: true
            )

            let linDesc = MTLSamplerDescriptor()
            linDesc.minFilter = .linear
            linDesc.magFilter = .linear
            linDesc.mipFilter = .linear
            linDesc.maxAnisotropy = 4
            linDesc.sAddressMode = .clampToEdge
            linDesc.tAddressMode = .clampToEdge
            self.linearSampler = device.makeSamplerState(descriptor: linDesc)

            let nearDesc = MTLSamplerDescriptor()
            nearDesc.minFilter = .nearest
            nearDesc.magFilter = .nearest
            nearDesc.mipFilter = .notMipmapped
            nearDesc.sAddressMode = .clampToEdge
            nearDesc.tAddressMode = .clampToEdge
            self.nearestSampler = device.makeSamplerState(descriptor: nearDesc)

            let repLinDesc = MTLSamplerDescriptor()
            repLinDesc.minFilter = .linear
            repLinDesc.magFilter = .linear
            repLinDesc.mipFilter = .linear
            repLinDesc.maxAnisotropy = 4
            repLinDesc.sAddressMode = .repeat
            repLinDesc.tAddressMode = .repeat
            self.repeatLinearSampler = device.makeSamplerState(descriptor: repLinDesc)

            let repNearDesc = MTLSamplerDescriptor()
            repNearDesc.minFilter = .nearest
            repNearDesc.magFilter = .nearest
            repNearDesc.mipFilter = .notMipmapped
            repNearDesc.sAddressMode = .repeat
            repNearDesc.tAddressMode = .repeat
            self.repeatNearestSampler = device.makeSamplerState(descriptor: repNearDesc)

            let fDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: 1, height: 1, mipmapped: false)
            fDesc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
            if let fb = device.makeTexture(descriptor: fDesc) {
                var px: [UInt8] = [0, 0, 0, 0]
                fb.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
                self.fallbackTex = fb
            } else {
                self.fallbackTex = nil
            }

            // Tiny 2x2x2 fallback 3D LUT (64 B) so texture(2) binding is always valid with 0 VRAM overhead when soft-proofing is off.
            let lutDesc = MTLTextureDescriptor()
            lutDesc.textureType = .type3D
            lutDesc.pixelFormat = .rgba16Float
            lutDesc.width = 2
            lutDesc.height = 2
            lutDesc.depth = 2
            lutDesc.usage = [.shaderRead]
            lutDesc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
            if let fb3D = device.makeTexture(descriptor: lutDesc) {
                var voxels = [UInt16](repeating: 0, count: 2 * 2 * 2 * 4)
                fb3D.replace(
                    region: MTLRegionMake3D(0, 0, 0, 2, 2, 2),
                    mipmapLevel: 0,
                    slice: 0,
                    withBytes: &voxels,
                    bytesPerRow: 2 * 8,
                    bytesPerImage: 2 * 2 * 8
                )
                self.fallbackLUT3D = fb3D
            } else {
                self.fallbackLUT3D = nil
            }
        }

        static func buildPSO(
            device: MTLDevice,
            library: MTLLibrary?,
            v: String,
            f: String,
            fmt: MTLPixelFormat,
            blend: Bool
        ) -> MTLRenderPipelineState? {
            guard let lib = library, let vf = lib.makeFunction(name: v), let ff = lib.makeFunction(name: f) else {
                return nil
            }
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = vf
            d.fragmentFunction = ff
            d.colorAttachments[0].pixelFormat = fmt
            d.colorAttachments[0].isBlendingEnabled = blend
            if blend {
                d.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                d.colorAttachments[0].sourceAlphaBlendFactor = .one
                d.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try? device.makeRenderPipelineState(descriptor: d)
        }
    }

    private let lock = NSLock()
    private var bundles: [ObjectIdentifier: DeviceBundle] = [:]

    func bundle(for device: MTLDevice) -> DeviceBundle {
        let key = ObjectIdentifier(device)
        lock.lock()
        if let existing = bundles[key] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let created = DeviceBundle(device: device)
        lock.lock()
        if let raced = bundles[key] {
            lock.unlock()
            return raced
        }
        bundles[key] = created
        lock.unlock()
        return created
    }

    func edrPipelines(for device: MTLDevice) -> (backdrop: MTLRenderPipelineState?, image: MTLRenderPipelineState?) {
        let b = bundle(for: device)
        lock.lock()
        if b.edrCompiled {
            let res = (b.edrBackdropPSO, b.edrImagePSO)
            lock.unlock()
            return res
        }
        lock.unlock()

        let bg = DeviceBundle.buildPSO(
            device: device, library: b.library,
            v: "troveStageBackdropVertex", f: "troveStageBackdropFragment",
            fmt: .rgba16Float, blend: false
        )
        let img = DeviceBundle.buildPSO(
            device: device, library: b.library,
            v: "troveStageImageVertex", f: "troveStageImageFragment",
            fmt: .rgba16Float, blend: true
        )
        lock.lock()
        if !b.edrCompiled {
            b.edrBackdropPSO = bg
            b.edrImagePSO = img
            b.edrCompiled = true
        }
        let res = (b.edrBackdropPSO, b.edrImagePSO)
        lock.unlock()
        return res
    }

    func histogramPipeline(for device: MTLDevice) -> MTLComputePipelineState? {
        let b = bundle(for: device)
        lock.lock()
        if b.histogramCompiled {
            let pso = b.histogramComputePSO
            lock.unlock()
            return pso
        }
        lock.unlock()

        let pso: MTLComputePipelineState?
        if let histFn = b.library?.makeFunction(name: "troveStageHistogramKernel") {
            pso = try? device.makeComputePipelineState(function: histFn)
        } else {
            pso = nil
        }
        lock.lock()
        if !b.histogramCompiled {
            b.histogramComputePSO = pso
            b.histogramCompiled = true
        }
        let result = b.histogramComputePSO
        lock.unlock()
        return result
    }

    func opticalProbePipeline(for device: MTLDevice) -> MTLComputePipelineState? {
        let b = bundle(for: device)
        lock.lock()
        if b.opticalProbeCompiled {
            let pso = b.opticalProbeComputePSO
            lock.unlock()
            return pso
        }
        lock.unlock()

        let pso: MTLComputePipelineState?
        if let fn = b.library?.makeFunction(name: "troveOpticalProbeKernel") {
            pso = try? device.makeComputePipelineState(function: fn)
        } else {
            pso = nil
        }
        lock.lock()
        if !b.opticalProbeCompiled {
            b.opticalProbeComputePSO = pso
            b.opticalProbeCompiled = true
        }
        let result = b.opticalProbeComputePSO
        lock.unlock()
        return result
    }
}

/// Bounded LRU GPU texture cache shared across Lightbox reopen and `←`/`→` neighbor navigation.
/// Strictly memory-bounded (max 5 textures / 192 MiB) and auto-trimmed on macOS memory pressure.
final class MetalStageTextureCache: @unchecked Sendable {
    static let shared = MetalStageTextureCache()

    struct CacheKey: Hashable, Sendable {
        let path: String
        let mtimeNs: Int64
        let rawMode: StageRAWDecodeMode
        let rawExposureBucket: Int
        let svgRecolor: SVGRecolorMode
        let applePhotosVersion: ApplePhotosVersionMode
        let allowHDR: Bool
    }

    struct Entry {
        let texture: MTLTexture
        let pixelSize: CGSize
        let isSRGB: Bool
        let isHDR: Bool
        let isFullRes: Bool
        let byteCost: Int
        var lastTick: UInt64
    }

    private let lock = NSLock()
    private var entries: [CacheKey: Entry] = [:]
    private var totalBytes: Int = 0
    private var tick: UInt64 = 0
    private var inFlightPreloads: Set<CacheKey> = []
    private let maxEntries: Int = 5
    private let maxBytes: Int = 192 * 1024 * 1024
    private let preloadQueue = DispatchQueue(label: "com.trove.stage.preload", qos: .utility, attributes: .concurrent)
    private var pressureSource: DispatchSourceMemoryPressure?

    private init() {
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: preloadQueue)
        src.setEventHandler { [weak self, weak src] in
            guard let self, let src else { return }
            if src.data.contains(.critical) {
                self.clear()
            } else {
                self.trim(maxTargetBytes: self.maxBytes / 3)
            }
        }
        src.resume()
        self.pressureSource = src
    }

    static func fileMtimeNs(path: String) -> Int64 {
        guard !path.isEmpty, !ApplePhotosURI.isApplePhotosPath(path) else { return 0 }
        var st = stat()
        guard lstat(path, &st) == 0 else { return 0 }
        return Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec)
    }

    static func makeKey(
        path: String,
        rawMode: StageRAWDecodeMode = .embeddedPreview,
        rawExposureEV: Float = 0.0,
        svgRecolor: SVGRecolorMode = .original,
        applePhotosVersion: ApplePhotosVersionMode = .edited,
        allowHDR: Bool = true
    ) -> CacheKey {
        CacheKey(
            path: path,
            mtimeNs: fileMtimeNs(path: path),
            rawMode: rawMode,
            rawExposureBucket: Int((rawExposureEV * 10.0).rounded()),
            svgRecolor: svgRecolor,
            applePhotosVersion: applePhotosVersion,
            allowHDR: allowHDR
        )
    }

    static func estimatedByteCost(for texture: MTLTexture) -> Int {
        let bpp = (texture.pixelFormat == .rgba16Float) ? 8 : 4
        let base = max(1, texture.width * texture.height * bpp)
        return texture.mipmapLevelCount > 1 ? ((base * 4) / 3) : base
    }

    func lookup(key: CacheKey) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard var hit = entries[key] else { return nil }
        tick &+= 1
        hit.lastTick = tick
        entries[key] = hit
        return hit
    }

    func store(
        key: CacheKey,
        texture: MTLTexture,
        pixelSize: CGSize,
        isSRGB: Bool,
        isHDR: Bool,
        isFullRes: Bool
    ) {
        let cost = Self.estimatedByteCost(for: texture)
        guard cost <= maxBytes else { return }
        lock.lock()
        defer { lock.unlock() }
        if let existing = entries[key] {
            // Never overwrite a full-res cached texture with a smaller Stage-1 preview of the same key.
            if existing.isFullRes && !isFullRes {
                return
            }
            totalBytes -= existing.byteCost
        }
        tick &+= 1
        entries[key] = Entry(
            texture: texture,
            pixelSize: pixelSize,
            isSRGB: isSRGB,
            isHDR: isHDR,
            isFullRes: isFullRes,
            byteCost: cost,
            lastTick: tick
        )
        totalBytes += cost
        evictLocked(maxTargetEntries: maxEntries, maxTargetBytes: maxBytes)
    }

    func trim(maxTargetBytes: Int) {
        lock.lock()
        evictLocked(maxTargetEntries: maxEntries, maxTargetBytes: max(0, maxTargetBytes))
        lock.unlock()
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        totalBytes = 0
        inFlightPreloads.removeAll()
        lock.unlock()
    }

    private func evictLocked(maxTargetEntries: Int, maxTargetBytes: Int) {
        while entries.count > maxTargetEntries || totalBytes > maxTargetBytes {
            guard let victim = entries.min(by: { $0.value.lastTick < $1.value.lastTick })?.key else {
                break
            }
            if let removed = entries.removeValue(forKey: victim) {
                totalBytes = max(0, totalBytes - removed.byteCost)
            }
        }
    }

    /// Warms a viewport-sized GPU texture for a neighbor static image off-main at `.utility` priority.
    func preloadStaticImage(
        path: String,
        viewportMaxPx: Int,
        allowHDR: Bool
    ) {
        guard !path.isEmpty,
              !ApplePhotosURI.isApplePhotosPath(path),
              !ICloudPlatformService.isDataless(path: path),
              let dev = TroveMetalCapabilities.sharedDevice
        else { return }

        let key = Self.makeKey(path: path, allowHDR: allowHDR)
        lock.lock()
        if entries[key] != nil || !inFlightPreloads.insert(key).inserted {
            lock.unlock()
            return
        }
        lock.unlock()

        let targetPx = min(4096, max(2048, viewportMaxPx))
        preloadQueue.async { [weak self] in
            defer {
                self?.lock.withLock { _ = self?.inFlightPreloads.remove(key) }
            }
            guard let self, !ICloudPlatformService.isDataless(path: path) else { return }
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            let isSvg = (ext == "svg")
            let isRaw = MediaImageDecoder.isRAWExt(ext)
            let bundle = MetalStagePipelineCache.shared.bundle(for: dev)

            var decodedCG: CGImage?
            var isHDR = false
            var nativePx: CGSize?
            var isFullRes = false

            if isSvg {
                decodedCG = MediaImageDecoder.rasterizeSVG(atPath: path, targetPixelSize: targetPx)
                if let cg = decodedCG {
                    nativePx = CGSize(width: cg.width, height: cg.height)
                    isFullRes = true
                }
            } else if isRaw {
                nativePx = MediaImageDecoder.probeOrientedPixelSize(atPath: path)
                decodedCG = MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: targetPx)
                if let cg = decodedCG {
                    let nat = nativePx ?? CGSize(width: cg.width, height: cg.height)
                    nativePx = nat
                    isFullRes = (nat.width <= CGFloat(cg.width) + 2 && nat.height <= CGFloat(cg.height) + 2)
                }
            } else {
                nativePx = MediaImageDecoder.probeOrientedPixelSize(atPath: path)
                let natMax = max(nativePx?.width ?? 0, nativePx?.height ?? 0)
                let wantsHDR = allowHDR && MediaImageDecoder.isHDRImage(atPath: path)
                if natMax > 0 && natMax <= CGFloat(targetPx) {
                    if wantsHDR, let hcg = MediaImageDecoder.decodeFullResolutionHDRCGImage(atPath: path) {
                        decodedCG = hcg
                        isHDR = true
                    } else {
                        decodedCG = MediaImageDecoder.decodeFullResolutionCGImage(atPath: path)
                    }
                    isFullRes = true
                } else {
                    if wantsHDR, let hcg = MediaImageDecoder.loadHDRCGImage(atPath: path, maxPixelSize: targetPx) {
                        decodedCG = hcg
                        isHDR = true
                    } else {
                        decodedCG = MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: targetPx)
                    }
                    if let cg = decodedCG {
                        let nat = nativePx ?? CGSize(width: cg.width, height: cg.height)
                        nativePx = nat
                        isFullRes = (nat.width <= CGFloat(cg.width) + 2 && nat.height <= CGFloat(cg.height) + 2)
                    }
                }
            }

            guard let cg = decodedCG else { return }
            let finalPx = (nativePx != nil && nativePx!.width > 0 && nativePx!.height > 0)
                ? nativePx!
                : CGSize(width: cg.width, height: cg.height)
            let maxGPU = min(4096, max(cg.width, cg.height))
            guard let tex = MetalMediaStageNSView.makeMetalTexture(
                device: dev,
                commandQueue: bundle.commandQueue,
                from: cg,
                maxDimension: maxGPU,
                asHDR: isHDR
            ) else { return }

            self.store(
                key: key,
                texture: tex,
                pixelSize: finalPx,
                isSRGB: false,
                isHDR: isHDR && (tex.pixelFormat == .rgba16Float),
                isFullRes: isFullRes
            )
        }
    }
}

