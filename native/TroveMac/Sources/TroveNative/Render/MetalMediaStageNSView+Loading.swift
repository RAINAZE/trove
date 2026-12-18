import AppKit
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import QuartzCore
import UniformTypeIdentifiers

extension MetalMediaStageNSView {
    // MARK: - Asset Loading, Zero-Flash Cache/L2 Handoff & 2-Stage Progressive Decode

    func loadPrimaryAsset(
        path: String,
        handoffTexture: MTLTexture?,
        handoffIsSRGB: Bool,
        handoffIsHDR: Bool,
        rawMode: StageRAWDecodeMode,
        rawExposureEV: Float
    ) {
        primaryDecodeTask?.cancel()
        primaryUpgradeTask?.cancel()
        primaryUpgradeTask = nil
        primaryUpgradeIsHighPriority = false
        svgDebounceWork?.cancel()
        tiledPyramid?.invalidate()
        tiledPyramid = nil
        primaryPathLoaded = path
        primaryIsFullRes = false
        primaryCanUpgradeFullRes = false
        primaryNativePixelSize = .zero
        lastSVGRasterTargetPx = 0

        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        let apLocalId = ApplePhotosURI.localIdentifier(from: path)
        let apVersion = controller?.applePhotosVersion ?? .edited
        let isRaw = (apLocalId == nil) && MediaImageDecoder.isRAWExt(ext)
        let isSvg = (apLocalId == nil) && (ext == "svg")
        let svgRecolor = isSvg ? (controller?.svgRecolorMode ?? .original) : .original
        let allowHDR = (controller?.hdrDisplayMode != .sdrReference)

        primaryRawMode = rawMode
        primaryRawExposureEV = rawExposureEV
        primaryApplePhotosVersion = apVersion
        primaryAllowHDR = allowHDR

        let cacheKey = MetalStageTextureCache.makeKey(
            path: path,
            rawMode: isRaw ? rawMode : .embeddedPreview,
            rawExposureEV: (isRaw && rawMode == .linear16BitFull) ? rawExposureEV : 0.0,
            svgRecolor: svgRecolor,
            applePhotosVersion: apVersion,
            allowHDR: allowHDR
        )

        if let cached = MetalStageTextureCache.shared.lookup(key: cacheKey) {
            primaryTexture = cached.texture
            primaryIsSRGB = cached.isSRGB
            primaryIsHDR = cached.isHDR
            primaryIsFullRes = cached.isFullRes
            primaryNativePixelSize = cached.pixelSize
            let canUpgrade = !cached.isFullRes
                && !isSvg
                && !(isRaw && rawMode == .embeddedPreview)
                && max(cached.pixelSize.width, cached.pixelSize.height) > CGFloat(max(cached.texture.width, cached.texture.height)) + 4
            primaryCanUpgradeFullRes = canUpgrade
            lastSVGRasterTargetPx = isSvg ? max(cached.texture.width, cached.texture.height) : 0
            if controller?.isAwaitingCloudHydration == true { controller?.isAwaitingCloudHydration = false }
            if controller?.isDecodingFullRes == true { controller?.isDecodingFullRes = false }
            if controller?.isTiledPyramidActive == true { controller?.isTiledPyramidActive = false }
            if controller?.imagePixelSize != cached.pixelSize { controller?.imagePixelSize = cached.pixelSize }
            if controller?.isHDRAsset != cached.isHDR { controller?.isHDRAsset = cached.isHDR }
            pushFrameToScopeIfActive()
            renderStageFrameImmediately()
            if controller?.showHistogram == true {
                requestHistogramCompute()
            }
            controller?.onPrimaryPresented?(path)
            if canUpgrade {
                if (controller?.zoomScale ?? 1.0) > 1.05 || (controller?.isOneToOneMode == true) {
                    ensureFullResolutionLoaded(priority: .userInitiated)
                } else {
                    scheduleIdleFullResUpgradeIfNeeded()
                }
            }
            return
        }

        // The previous asset's native size must not override the incoming preview's aspect ratio.
        // Leave the native size unknown until decode so the HUD can use the new item's metadata.
        if controller?.imagePixelSize != .zero { controller?.imagePixelSize = .zero }
        if let handoffTexture, let dev = device, handoffTexture.device === dev {
            // Frame-0 zero-flash handoff straight from the wall's resident L2 GPU texture!
            primaryTexture = handoffTexture
            primaryIsSRGB = handoffIsSRGB
            primaryIsHDR = handoffIsHDR
            renderStageFrameImmediately()
        } else {
            // Clear any stale texture from a previously viewed asset so aspect ratios never ghost-stretch.
            primaryTexture = nil
            primaryIsSRGB = false
            primaryIsHDR = false
            renderStageFrameImmediately()
        }

        guard let dev = device else { return }
        // Download-storm Gate 5: keep handoff preview visible and notify Lightbox to hydrate on demand
        // instead of synchronously blocking decode threads on an SF_DATALESS iCloud stub.
        if ICloudPlatformService.isDataless(path: path) {
            controller?.isDecodingFullRes = false
            controller?.isAwaitingCloudHydration = true
            controller?.isTiledPyramidActive = false
            controller?.onDatalessAssetEncountered?(path, controller?.primaryItemId)
            return
        }
        if controller?.isAwaitingCloudHydration == true { controller?.isAwaitingCloudHydration = false }
        if controller?.isTiledPyramidActive == true { controller?.isTiledPyramidActive = false }
        controller?.isDecodingFullRes = (primaryTexture == nil)

        let screenMaxPx = Int(max(
            max(bounds.width, bounds.height),
            max(NSScreen.main?.frame.width ?? 1440, NSScreen.main?.frame.height ?? 900) * 0.85
        ) * effectiveBackingScale)
        let initViewportPx = bounds.width > 10 && bounds.height > 10
            ? max(1024, Int(max(bounds.width, bounds.height) * effectiveBackingScale))
            : max(1536, screenMaxPx)
        let stage1TargetPx = min(4096, max(2048, initViewportPx))
        let mipQueue = self.commandQueue

        primaryDecodeTask = Task.detached(priority: .userInitiated) { [weak self] in
            var decodedCG: CGImage?
            var isHDR = false
            var apNeedsHydration = false
            var nativePixelSize: CGSize?
            var decodedIsFullRes = true

            if let apLocalId {
                nativePixelSize = ApplePhotosBridge.shared.probePixelSize(forPath: path)
                let apRes = ApplePhotosBridge.shared.requestCGImageSync(
                    localIdentifier: apLocalId,
                    maxPixelSize: stage1TargetPx,
                    version: apVersion,
                    allowNetwork: false
                )
                decodedCG = apRes.image
                apNeedsHydration = apRes.isInCloud
                if allowHDR, let cg = decodedCG {
                    isHDR = MediaDecodePipeline.isHDRCGImage(cg)
                }
                if let cg = decodedCG {
                    let nat = nativePixelSize ?? CGSize(width: cg.width, height: cg.height)
                    nativePixelSize = nat
                    decodedIsFullRes = (nat.width <= CGFloat(cg.width) + 4 && nat.height <= CGFloat(cg.height) + 4)
                }
            } else if isSvg {
                let targetPx = min(4096, max(1024, initViewportPx))
                if svgRecolor != .original,
                   let recoloredData = SVGOutboundExporter.recoloredSVGData(fromPath: path, recolor: svgRecolor)
                {
                    decodedCG = MediaImageDecoder.rasterizeSVG(data: recoloredData, targetPixelSize: targetPx)
                } else {
                    decodedCG = MediaImageDecoder.rasterizeSVG(atPath: path, targetPixelSize: targetPx)
                }
                decodedIsFullRes = true
            } else if isRaw && rawMode == .linear16BitFull {
                nativePixelSize = MediaImageDecoder.probeOrientedPixelSize(atPath: path)
                let natMax = max(nativePixelSize?.width ?? 0, nativePixelSize?.height ?? 0)
                if natMax > 8192 {
                    decodedCG = MediaImageDecoder.loadHDRCGImage(atPath: path, maxPixelSize: stage1TargetPx)
                        ?? MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: stage1TargetPx)
                        ?? MediaImageDecoder.decodeRAWLinear16Bit(atPath: path, exposureEV: rawExposureEV, draftMode: true)
                    isHDR = (decodedCG != nil)
                    decodedIsFullRes = true
                } else {
                    decodedCG = MediaImageDecoder.decodeRAWLinear16Bit(
                        atPath: path,
                        exposureEV: rawExposureEV
                    )
                    isHDR = (decodedCG != nil)
                    decodedIsFullRes = true
                }
            } else if isRaw {
                nativePixelSize = MediaImageDecoder.probeOrientedPixelSize(atPath: path)
                decodedCG = MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: stage1TargetPx)
                    ?? MediaImageDecoder.decodeFullResolutionCGImage(atPath: path)
                decodedIsFullRes = true
            } else {
                // Progressive 2-stage raster path: fast viewport-sized Stage 1, lazy full-res Stage 2.
                // Gigapixel (>8192px) disk images bind directly to the on-demand multi-level StageTiledPyramid
                // without ever materializing a 100MP CGImage in RAM.
                nativePixelSize = MediaImageDecoder.probeOrientedPixelSize(atPath: path)
                let natMax = max(nativePixelSize?.width ?? 0, nativePixelSize?.height ?? 0)
                let wantsHDR = allowHDR && MediaImageDecoder.isHDRImage(atPath: path)

                if natMax > 0 && natMax <= CGFloat(stage1TargetPx) {
                    if wantsHDR, let hdrCG = MediaImageDecoder.decodeFullResolutionHDRCGImage(atPath: path) {
                        decodedCG = hdrCG
                        isHDR = true
                    } else {
                        decodedCG = MediaImageDecoder.decodeFullResolutionCGImage(atPath: path)
                    }
                    decodedIsFullRes = true
                } else {
                    if wantsHDR, let hdrThumb = MediaImageDecoder.loadHDRCGImage(atPath: path, maxPixelSize: stage1TargetPx) {
                        decodedCG = hdrThumb
                        isHDR = true
                    } else {
                        decodedCG = MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: stage1TargetPx)
                            ?? MediaImageDecoder.decodeFullResolutionCGImage(atPath: path)
                    }
                    if let cg = decodedCG {
                        let nat = nativePixelSize ?? CGSize(width: cg.width, height: cg.height)
                        nativePixelSize = nat
                        if max(nat.width, nat.height) > 8192 {
                            decodedIsFullRes = true
                        } else {
                            decodedIsFullRes = (nat.width <= CGFloat(cg.width) + 4 && nat.height <= CGFloat(cg.height) + 4)
                        }
                    }
                }
            }

            guard !Task.isCancelled, let cg = decodedCG else {
                let needsHydrationFail = apNeedsHydration
                await MainActor.run { [weak self] in
                    self?.controller?.isDecodingFullRes = false
                    if needsHydrationFail {
                        self?.controller?.isAwaitingCloudHydration = true
                        self?.controller?.onDatalessAssetEncountered?(path, self?.controller?.primaryItemId)
                    }
                }
                return
            }

            let resolvedPx: CGSize = {
                if let nat = nativePixelSize, nat.width > 0, nat.height > 0 {
                    return nat
                }
                return CGSize(width: cg.width, height: cg.height)
            }()

            let resolvedMax = max(resolvedPx.width, resolvedPx.height)
            let canDiskPyramid = (apLocalId == nil) && !isSvg && !(isRaw && rawMode == .embeddedPreview)
            let needsDiskPyramid = canDiskPyramid && resolvedMax > 8192
            let needsMemoryPyramid = !needsDiskPyramid && decodedIsFullRes && max(cg.width, cg.height) > 8192
            let baseTexture: MTLTexture?
            let outIsSRGB = false
            let outIsHDR: Bool
            let pyramid: StageTiledPyramid?

            if needsDiskPyramid {
                baseTexture = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: 4096, asHDR: isHDR)
                let hdrActive = isHDR && (baseTexture?.pixelFormat == .rgba16Float || allowHDR)
                outIsHDR = hdrActive
                pyramid = StageTiledPyramid(
                    device: dev,
                    commandQueue: mipQueue,
                    sourceURL: URL(fileURLWithPath: path),
                    fullPixelSize: resolvedPx,
                    isHDR: hdrActive,
                    isRawLinear16: isRaw && rawMode == .linear16BitFull,
                    rawExposureEV: rawExposureEV
                )
            } else if needsMemoryPyramid {
                baseTexture = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: 4096, asHDR: isHDR)
                let hdrActive = isHDR && (baseTexture?.pixelFormat == .rgba16Float)
                outIsHDR = hdrActive
                pyramid = StageTiledPyramid(device: dev, commandQueue: mipQueue, fullCGImage: cg, isHDR: hdrActive)
            } else {
                let maxGPU = min(16384, max(cg.width, cg.height))
                baseTexture = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: maxGPU, asHDR: isHDR)
                outIsHDR = isHDR && (baseTexture?.pixelFormat == .rgba16Float)
                pyramid = nil
            }

            guard !Task.isCancelled else {
                pyramid?.invalidate()
                return
            }

            if let tex = baseTexture, pyramid == nil {
                MetalStageTextureCache.shared.store(
                    key: cacheKey,
                    texture: tex,
                    pixelSize: resolvedPx,
                    isSRGB: outIsSRGB,
                    isHDR: outIsHDR,
                    isFullRes: decodedIsFullRes
                )
            }

            let needsHydrationSnap = apNeedsHydration
            let finalIsFullRes = decodedIsFullRes
            await MainActor.run { [weak self] in
                guard let self, self.primaryPathLoaded == path else {
                    pyramid?.invalidate()
                    return
                }
                if let tex = baseTexture {
                    self.primaryTexture = tex
                    self.primaryIsSRGB = outIsSRGB
                    self.primaryIsHDR = outIsHDR
                }
                self.tiledPyramid = pyramid
                self.primaryIsFullRes = finalIsFullRes
                self.primaryNativePixelSize = resolvedPx
                let canUpgrade = !finalIsFullRes
                    && !isSvg
                    && !(isRaw && rawMode == .embeddedPreview)
                    && max(resolvedPx.width, resolvedPx.height) > CGFloat(max(baseTexture?.width ?? 0, baseTexture?.height ?? 0)) + 4
                self.primaryCanUpgradeFullRes = canUpgrade
                self.lastSVGRasterTargetPx = isSvg ? max(cg.width, cg.height) : 0
                if self.controller?.imagePixelSize != resolvedPx {
                    self.controller?.imagePixelSize = resolvedPx
                }
                if self.controller?.isHDRAsset != outIsHDR {
                    self.controller?.isHDRAsset = outIsHDR
                }
                let hasPyr = (pyramid != nil)
                if self.controller?.isTiledPyramidActive != hasPyr {
                    self.controller?.isTiledPyramidActive = hasPyr
                }
                if self.controller?.isDecodingFullRes == true {
                    self.controller?.isDecodingFullRes = false
                }
                if needsHydrationSnap {
                    self.controller?.isAwaitingCloudHydration = true
                    self.controller?.onDatalessAssetEncountered?(path, self.controller?.primaryItemId)
                }
                self.pushFrameToScopeIfActive()
                self.requestRender()
                if self.controller?.showHistogram == true {
                    self.requestHistogramCompute()
                }
                self.controller?.onPrimaryPresented?(path)
                if canUpgrade {
                    if (self.controller?.zoomScale ?? 1.0) > 1.05 || (self.controller?.isOneToOneMode == true) {
                        self.ensureFullResolutionLoaded(priority: .userInitiated)
                    } else {
                        self.scheduleIdleFullResUpgradeIfNeeded()
                    }
                }
            }
        }
    }

    /// Schedules a gentle background Stage-2 full-res upgrade after initial Fit paint settles.
    /// Gigapixel (>8192px) images stay on their crisp Stage-1 overview until the user zooms in.
    private func scheduleIdleFullResUpgradeIfNeeded() {
        guard primaryCanUpgradeFullRes, !primaryIsFullRes, primaryUpgradeTask == nil else { return }
        let natMax = max(primaryNativePixelSize.width, primaryNativePixelSize.height)
        guard natMax <= 8192 else { return }
        ensureFullResolutionLoaded(priority: .utility, delayNanoseconds: 420_000_000)
    }

    /// Upgrades the current Stage-1 viewport texture to true native full resolution (or gigapixel pyramid).
    func ensureFullResolutionLoaded(priority: TaskPriority = .userInitiated, delayNanoseconds: UInt64 = 0) {
        guard primaryCanUpgradeFullRes, !primaryIsFullRes,
              let path = primaryPathLoaded, !path.isEmpty,
              let dev = device
        else { return }

        let wantsHigh = (priority == .userInitiated)
        if primaryUpgradeTask != nil {
            if primaryUpgradeIsHighPriority || !wantsHigh {
                return
            }
            primaryUpgradeTask?.cancel()
            primaryUpgradeTask = nil
        }

        primaryUpgradeIsHighPriority = wantsHigh
        if wantsHigh {
            controller?.isDecodingFullRes = true
        }

        let apLocalId = ApplePhotosURI.localIdentifier(from: path)
        let apVersion = primaryApplePhotosVersion
        let allowHDR = primaryAllowHDR
        let rawMode = primaryRawMode
        let rawEV = primaryRawExposureEV
        let mipQueue = self.commandQueue
        let cacheKey = MetalStageTextureCache.makeKey(
            path: path,
            rawMode: rawMode,
            rawExposureEV: rawMode == .linear16BitFull ? rawEV : 0.0,
            svgRecolor: .original,
            applePhotosVersion: apVersion,
            allowHDR: allowHDR
        )

        primaryUpgradeTask = Task.detached(priority: priority) { [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
                if Task.isCancelled { return }
            }
            guard !Task.isCancelled else { return }

            var decodedCG: CGImage?
            var isHDR = false
            if let apLocalId {
                let apRes = ApplePhotosBridge.shared.requestCGImageSync(
                    localIdentifier: apLocalId,
                    maxPixelSize: 0,
                    version: apVersion,
                    allowNetwork: false
                )
                decodedCG = apRes.image
                if allowHDR, let cg = decodedCG {
                    isHDR = MediaDecodePipeline.isHDRCGImage(cg)
                }
            } else if allowHDR && MediaImageDecoder.isHDRImage(atPath: path),
                      let hdrCG = MediaImageDecoder.decodeFullResolutionHDRCGImage(atPath: path)
            {
                decodedCG = hdrCG
                isHDR = true
            } else {
                decodedCG = MediaImageDecoder.decodeFullResolutionCGImage(atPath: path)
            }

            guard !Task.isCancelled, let cg = decodedCG else {
                await MainActor.run { [weak self] in
                    guard let self, self.primaryPathLoaded == path else { return }
                    self.primaryUpgradeTask = nil
                    self.primaryUpgradeIsHighPriority = false
                    if self.controller?.isDecodingFullRes == true {
                        self.controller?.isDecodingFullRes = false
                    }
                }
                return
            }

            let fullW = cg.width
            let fullH = cg.height
            let fullPx = CGSize(width: fullW, height: fullH)
            let needsTiling = max(fullW, fullH) > 8192

            let baseTexture: MTLTexture?
            let outIsHDR: Bool
            let pyramid: StageTiledPyramid?
            if needsTiling {
                baseTexture = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: 4096, asHDR: isHDR)
                let hdrActive = isHDR && (baseTexture?.pixelFormat == .rgba16Float)
                outIsHDR = hdrActive
                if apLocalId == nil {
                    pyramid = StageTiledPyramid(
                        device: dev,
                        commandQueue: mipQueue,
                        sourceURL: URL(fileURLWithPath: path),
                        fullPixelSize: fullPx,
                        isHDR: hdrActive
                    )
                } else {
                    pyramid = StageTiledPyramid(device: dev, commandQueue: mipQueue, fullCGImage: cg, isHDR: hdrActive)
                }
            } else {
                let maxGPU = min(16384, max(fullW, fullH))
                baseTexture = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: maxGPU, asHDR: isHDR)
                outIsHDR = isHDR && (baseTexture?.pixelFormat == .rgba16Float)
                pyramid = nil
            }

            guard !Task.isCancelled else {
                pyramid?.invalidate()
                return
            }

            if let tex = baseTexture, pyramid == nil {
                MetalStageTextureCache.shared.store(
                    key: cacheKey,
                    texture: tex,
                    pixelSize: fullPx,
                    isSRGB: false,
                    isHDR: outIsHDR,
                    isFullRes: true
                )
            }

            await MainActor.run { [weak self] in
                guard let self, self.primaryPathLoaded == path else {
                    pyramid?.invalidate()
                    return
                }
                self.primaryUpgradeTask = nil
                self.primaryUpgradeIsHighPriority = false
                if let tex = baseTexture {
                    self.primaryTexture = tex
                    self.primaryIsSRGB = false
                    self.primaryIsHDR = outIsHDR
                }
                self.tiledPyramid = pyramid
                self.primaryIsFullRes = true
                self.primaryCanUpgradeFullRes = false
                self.primaryNativePixelSize = fullPx
                if self.controller?.imagePixelSize != fullPx {
                    self.controller?.imagePixelSize = fullPx
                }
                if self.controller?.isHDRAsset != outIsHDR {
                    self.controller?.isHDRAsset = outIsHDR
                }
                let hasPyr = (pyramid != nil)
                if self.controller?.isTiledPyramidActive != hasPyr {
                    self.controller?.isTiledPyramidActive = hasPyr
                }
                if self.controller?.isDecodingFullRes == true {
                    self.controller?.isDecodingFullRes = false
                }
                self.pushFrameToScopeIfActive()
                self.requestRender()
                if self.controller?.showHistogram == true {
                    self.requestHistogramCompute()
                }
            }
        }
    }

    func loadSecondaryAsset(
        path: String,
        handoffTexture: MTLTexture?,
        handoffIsSRGB: Bool,
        handoffIsHDR: Bool
    ) {
        secondaryDecodeTask?.cancel()
        if let handoffTexture, let dev = device, handoffTexture.device === dev {
            secondaryTexture = handoffTexture
            secondaryIsSRGB = handoffIsSRGB
            secondaryIsHDR = handoffIsHDR
            requestRender()
        }
        guard let dev = device else { return }
        if ICloudPlatformService.isDataless(path: path) {
            controller?.onDatalessAssetEncountered?(path, controller?.secondaryItemId)
            return
        }
        let allowHDR = (controller?.hdrDisplayMode != .sdrReference)
        let mipQueue = self.commandQueue
        secondaryDecodeTask = Task.detached(priority: .userInitiated) { [weak self] in
            let isHDR = allowHDR && MediaImageDecoder.isHDRImage(atPath: path)
            let probed = MediaImageDecoder.probeOrientedPixelSize(atPath: path)
            let isOversized = max(probed?.width ?? 0, probed?.height ?? 0) > 8192
            let cg: CGImage?
            if isOversized {
                cg = isHDR
                    ? (MediaImageDecoder.loadHDRCGImage(atPath: path, maxPixelSize: 8192) ?? MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: 8192))
                    : MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: 8192)
            } else {
                cg = isHDR
                    ? (MediaImageDecoder.decodeFullResolutionHDRCGImage(atPath: path) ?? MediaImageDecoder.decodeFullResolutionCGImage(atPath: path))
                    : MediaImageDecoder.decodeFullResolutionCGImage(atPath: path)
            }
            guard !Task.isCancelled, let cg else { return }
            let tex = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: 8192, asHDR: isHDR)
            guard !Task.isCancelled, let tex else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.secondaryTexture = tex
                self.secondaryIsSRGB = false
                self.secondaryIsHDR = (tex.pixelFormat == .rgba16Float)
                self.requestRender()
            }
        }
    }

    func clearSecondaryAsset() {
        secondaryDecodeTask?.cancel()
        secondaryTexture = nil
        secondaryIsSRGB = false
        secondaryIsHDR = false
        requestRender()
    }

    /// Re-rasterizes the currently loaded SVG immediately with `recolor` applied in memory
    /// at the current viewport + zoom pixel density without disturbing zoom/pan.
    func reloadSVGWithRecolor(path: String, recolor: SVGRecolorMode) {
        guard primaryPathLoaded == path, let dev = device else { return }
        svgDebounceWork?.cancel()
        primaryDecodeTask?.cancel()
        let zoom = controller?.zoomScale ?? 1.0
        let desiredPx = min(8192, max(1024, Int((max(bounds.width, bounds.height) * zoom * effectiveBackingScale).rounded())))
        let mipQueue = self.commandQueue
        primaryDecodeTask = Task.detached(priority: .userInitiated) { [weak self] in
            let cg: CGImage?
            if recolor != .original,
               let recoloredData = SVGOutboundExporter.recoloredSVGData(fromPath: path, recolor: recolor)
            {
                cg = MediaImageDecoder.rasterizeSVG(data: recoloredData, targetPixelSize: desiredPx)
            } else {
                cg = MediaImageDecoder.rasterizeSVG(atPath: path, targetPixelSize: desiredPx)
            }
            guard !Task.isCancelled, let cg,
                  let tex = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: desiredPx, asHDR: false)
            else { return }
            await MainActor.run { [weak self] in
                guard let self, self.primaryPathLoaded == path, self.controller?.svgRecolorMode == recolor else { return }
                self.primaryTexture = tex
                self.primaryIsSRGB = false
                self.primaryIsHDR = false
                self.lastSVGRasterTargetPx = max(cg.width, cg.height)
                self.controller?.imagePixelSize = CGSize(width: cg.width, height: cg.height)
                self.requestRender()
                if self.controller?.showHistogram == true {
                    self.requestHistogramCompute()
                }
            }
        }
    }

    /// Re-rasterizes SVG at crisp `zoomScale * backingScale` resolution when zoomed in,
    /// and wakes tile pyramid rendering when zoomed on >8192px gigapixel images.
    func scheduleDynamicSVGAndTileRefresh() {
        requestRender()
        guard let ctrl = controller, ctrl.isSVGAsset, let path = primaryPathLoaded, let dev = device else { return }
        let desiredPx = min(8192, max(1024, Int((max(bounds.width, bounds.height) * ctrl.zoomScale * effectiveBackingScale).rounded())))
        guard abs(desiredPx - lastSVGRasterTargetPx) > max(256, lastSVGRasterTargetPx / 4) else { return }

        let recolor = ctrl.svgRecolorMode
        let mipQueue = self.commandQueue
        svgDebounceWork?.cancel()
        let wi = DispatchWorkItem { [weak self] in
            Task.detached(priority: .userInitiated) {
                let cg: CGImage?
                if recolor != .original,
                   let recoloredData = SVGOutboundExporter.recoloredSVGData(fromPath: path, recolor: recolor)
                {
                    cg = MediaImageDecoder.rasterizeSVG(data: recoloredData, targetPixelSize: desiredPx)
                } else {
                    cg = MediaImageDecoder.rasterizeSVG(atPath: path, targetPixelSize: desiredPx)
                }
                guard let cg,
                      let tex = Self.makeMetalTexture(device: dev, commandQueue: mipQueue, from: cg, maxDimension: desiredPx, asHDR: false)
                else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.primaryPathLoaded == path, self.controller?.svgRecolorMode == recolor else { return }
                    self.primaryTexture = tex
                    self.lastSVGRasterTargetPx = desiredPx
                    self.requestRender()
                }
            }
        }
        svgDebounceWork = wi
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: wi)
    }

    nonisolated static func makeMetalTexture(
        device: MTLDevice,
        commandQueue: MTLCommandQueue?,
        from cgImage: CGImage,
        maxDimension: Int,
        asHDR: Bool
    ) -> MTLTexture? {
        let srcW = max(1, cgImage.width)
        let srcH = max(1, cgImage.height)
        var w = srcW
        var h = srcH
        if maxDimension > 0 && max(srcW, srcH) > maxDimension {
            let ratio = Double(maxDimension) / Double(max(srcW, srcH))
            w = max(1, Int((Double(srcW) * ratio).rounded()))
            h = max(1, Int((Double(srcH) * ratio).rounded()))
        }

        if asHDR {
            let extP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? CGColorSpaceCreateDeviceRGB()
            let bpr = w * 8
            var data = Data(count: h * bpr)
            let bi = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            let drew: Bool = data.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress,
                      let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 16, bytesPerRow: bpr, space: extP3, bitmapInfo: bi)
                else { return false }
                ctx.interpolationQuality = .high
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            if drew {
                let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: true)
                td.usage = [.shaderRead]
                td.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
                if let tex = device.makeTexture(descriptor: td) {
                    data.withUnsafeBytes { ptr in
                        if let base = ptr.baseAddress {
                            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bpr)
                        }
                    }
                    if tex.mipmapLevelCount > 1, let q = commandQueue ?? device.makeCommandQueue(), let cb = q.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() {
                        blit.generateMipmaps(for: tex)
                        blit.endEncoding()
                        cb.commit()
                    }
                    return tex
                }
            }
        }

        let bpr = w * 4
        var data = Data(count: h * bpr)
        let drew: Bool = data.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = RenderColorSpace.makeP3BGRAContext(data: base, width: w, height: h, bytesPerRow: bpr)
            else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drew else { return nil }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: w, height: h, mipmapped: true)
        td.usage = [.shaderRead]
        td.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        guard let tex = device.makeTexture(descriptor: td) else { return nil }
        data.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bpr)
            }
        }
        if tex.mipmapLevelCount > 1, let q = commandQueue ?? device.makeCommandQueue(), let cb = q.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: tex)
            blit.endEncoding()
            cb.commit()
        }
        return tex
    }

    // MARK: - GPU Metal Compute Real-Time RGB + Luma Histogram

    func requestHistogramCompute() {
        guard let tex = primaryTexture,
              let dev = device,
              let queue = commandQueue
        else { return }

        if histogramComputePSO == nil {
            histogramComputePSO = MetalStagePipelineCache.shared.histogramPipeline(for: dev)
        }
        var chosenSlot: Int? = nil
        for offset in 0..<histogramBuffers.count {
            let idx = (histogramRingCursor + offset) % histogramBuffers.count
            if !histogramSlotBusy[idx] {
                chosenSlot = idx
                break
            }
        }
        guard let slotIdx = chosenSlot else { return }
        if histogramBuffers[slotIdx] == nil {
            histogramBuffers[slotIdx] = dev.makeBuffer(
                length: 1024 * MemoryLayout<UInt32>.stride,
                options: [.storageModeShared]
            )
        }
        guard let pso = histogramComputePSO,
              let buf = histogramBuffers[slotIdx],
              let cb = queue.makeCommandBuffer()
        else { return }

        histogramSlotBusy[slotIdx] = true
        histogramRingCursor = (slotIdx + 1) % histogramBuffers.count
        histogramRequestSeq &+= 1
        let reqSeq = histogramRequestSeq

        memset(buf.contents(), 0, 1024 * MemoryLayout<UInt32>.stride)
        guard let enc = cb.makeComputeCommandEncoder() else {
            histogramSlotBusy[slotIdx] = false
            return
        }
        enc.label = "StageHistogramCompute"
        enc.setComputePipelineState(pso)
        enc.setTexture(tex, index: 0)
        enc.setBuffer(buf, offset: 0, index: 0)

        let strideVal = max(1, max(tex.width, tex.height) / 512)
        let normHeadroom: Float = primaryIsHDR ? Float(max(1.0, currentEDRHeadroom)) : 1.0
        var p = SIMD4<Float>(Float(strideVal), normHeadroom, 0, 0)
        enc.setBytes(&p, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)

        let gridW = max(1, (tex.width + strideVal - 1) / strideVal)
        let gridH = max(1, (tex.height + strideVal - 1) / strideVal)
        let tgW = min(16, pso.threadExecutionWidth)
        let tgH = max(1, min(16, pso.maxTotalThreadsPerThreadgroup / tgW))
        let groupsW = max(1, (gridW + tgW - 1) / tgW)
        let groupsH = max(1, (gridH + tgH - 1) / tgH)
        enc.dispatchThreadgroups(
            MTLSize(width: groupsW, height: groupsH, depth: 1),
            threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1)
        )
        enc.endEncoding()

        let isHDRFlag = primaryIsHDR
        cb.addCompletedHandler { [weak self] _ in
            let ptr = buf.contents().bindMemory(to: UInt32.self, capacity: 1024)
            var r = [Float](repeating: 0, count: 256)
            var g = [Float](repeating: 0, count: 256)
            var b = [Float](repeating: 0, count: 256)
            var y = [Float](repeating: 0, count: 256)
            var peak: UInt32 = 1
            var totalSamples: UInt64 = 0
            for i in 0..<256 {
                let rv = ptr[i], gv = ptr[256 + i], bv = ptr[512 + i], yv = ptr[768 + i]
                totalSamples += UInt64(yv)
                // Ignore extreme 0 / 255 spikes when normalizing curve height so midtones remain readable
                if i > 2 && i < 253 {
                    peak = max(peak, max(max(rv, gv), max(bv, yv)))
                }
            }
            let invPeak = 1.0 / Float(max(1, peak))
            for i in 0..<256 {
                r[i] = min(1.0, Float(ptr[i]) * invPeak)
                g[i] = min(1.0, Float(ptr[256 + i]) * invPeak)
                b[i] = min(1.0, Float(ptr[512 + i]) * invPeak)
                y[i] = min(1.0, Float(ptr[768 + i]) * invPeak)
            }
            let hiClip = totalSamples > 0 ? Float(ptr[768 + 255]) / Float(totalSamples) : 0
            let shClip = totalSamples > 0 ? Float(ptr[768 + 0]) / Float(totalSamples) : 0
            let result = StageHistogramData(
                red: r, green: g, blue: b, luma: y,
                clippedHighlightsRatio: hiClip,
                clippedShadowsRatio: shClip,
                isHDR: isHDRFlag
            )
            DispatchQueue.main.async {
                guard let self else { return }
                if slotIdx < self.histogramSlotBusy.count {
                    self.histogramSlotBusy[slotIdx] = false
                }
                if reqSeq == self.histogramRequestSeq {
                    self.controller?.histogram = result
                }
            }
        }
        cb.commit()
    }
}
