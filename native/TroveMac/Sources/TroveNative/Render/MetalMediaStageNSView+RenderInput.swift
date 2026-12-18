import AppKit
import CoreGraphics
import Foundation
import Metal
import QuartzCore

extension MetalMediaStageNSView {
    // MARK: - 120Hz Stage Camera Physics API & Throttled Controller Sync

    private var currentImagePixelSize: CGSize {
        if let size = controller?.imagePixelSize, size.width > 0, size.height > 0 {
            return size
        }
        guard let texture = primaryTexture else { return CGSize(width: 1, height: 1) }
        return CGSize(width: texture.width, height: texture.height)
    }

    func currentScaleMetrics() -> LightboxScaleMetrics {
        MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: currentImagePixelSize,
            viewportSize: bounds.size,
            backingScaleFactor: effectiveBackingScale,
            rotationDegrees: controller?.rotationDegrees ?? 0.0
        )
    }

    func legalZoomRange(metrics: LightboxScaleMetrics) -> (minZ: Double, maxZ: Double) {
        let minZ = Double(min(0.25, max(0.08, metrics.oneToOneZoomScale * 0.5)))
        let maxZ = Double(max(16.0, metrics.oneToOneZoomScale * 8.0))
        return (minZ, maxZ)
    }

    func panLimits(forZoom z: Double, metrics: LightboxScaleMetrics) -> (maxX: Double, maxY: Double) {
        let visW = Double(metrics.fittedPointSize.width) * z
        let visH = Double(metrics.fittedPointSize.height) * z
        if visW <= Double(bounds.width) + 2.0 && visH <= Double(bounds.height) + 2.0 {
            return (0.0, 0.0)
        }
        return (
            max(0.0, (visW - Double(bounds.width)) * 0.5 + 36.0),
            max(0.0, (visH - Double(bounds.height)) * 0.5 + 36.0)
        )
    }

    private func clampedPanPoint(_ raw: CGPoint, forZoom z: Double, metrics: LightboxScaleMetrics) -> CGPoint {
        let lim = panLimits(forZoom: z, metrics: metrics)
        if lim.maxX <= 0.001 && lim.maxY <= 0.001 { return .zero }
        return CGPoint(
            x: max(-lim.maxX, min(lim.maxX, Double(raw.x))),
            y: max(-lim.maxY, min(lim.maxY, Double(raw.y)))
        )
    }

    func resetCameraPhysicsToFit() {
        physics.resetToFit()
        isPyramidEngaged = false
        lastDisplayTickTime = 0
        requestRender()
    }

    func syncCameraPhysicsFromController() {
        guard let ctrl = controller else { return }
        physics.syncImmediate(zoom: ctrl.zoomScale, pan: ctrl.panOffset)
        requestRender()
    }

    func syncCameraPhysicsPanFromController() {
        guard let ctrl = controller else { return }
        physics.syncImmediatePan(ctrl.panOffset)
        requestRender()
    }

    /// Mirrors live 120 Hz camera state from a peer synchronized Compare pane without re-emitting
    /// `onLiveCameraChanged`, avoiding feedback loops and SwiftUI rebuilds.
    func applySynchronizedExternalCamera(zoom: CGFloat, pan: CGSize, isOneToOne: Bool) {
        guard let ctrl = controller else { return }
        let metrics = currentScaleMetrics()
        let range = legalZoomRange(metrics: metrics)
        let clampedZ = max(range.minZ, min(range.maxZ, Double(zoom)))
        let clampedPan = clampedPanPoint(CGPoint(x: pan.width, y: pan.height), forZoom: clampedZ, metrics: metrics)
        physics.syncImmediate(zoom: CGFloat(clampedZ), pan: CGSize(width: clampedPan.x, height: clampedPan.y))
        if clampedZ > 1.05 {
            ensureFullResolutionLoaded(priority: .userInitiated)
        }
        let now = CACurrentMediaTime()
        if now - lastControllerSyncTime >= 0.05 || !physics.isAnimating {
            lastControllerSyncTime = now
            ctrl.applyPhysicsPublishedSync(
                zoom: CGFloat(clampedZ),
                pan: CGSize(width: clampedPan.x, height: clampedPan.y),
                isOneToOne: isOneToOne
            )
        }
        requestRender()
    }

    func animateCameraToFit() {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        physics.panInertiaActive = false
        physics.scrollZoomSettleDeadline = 0
        physics.springAnchorCenterOffset = nil
        physics.springAnchorImageOffset = nil
        physics.springMarkOneToOne = false
        if reduceMotion {
            physics.resetToFit()
            syncControllerCamera(force: true, markOneToOne: false)
            scheduleDynamicSVGAndTileRefresh()
            return
        }
        physics.springTargetLogZoom = 0.0
        physics.springTargetPan = .zero
        physics.springOmega = 24.0
        lastDisplayTickTime = CACurrentMediaTime()
        requestRender()
    }

    func animateCameraZoom(toScale nextRaw: CGFloat, anchorInView anchor: CGPoint?, markOneToOne: Bool?) {
        let metrics = currentScaleMetrics()
        let range = legalZoomRange(metrics: metrics)
        let targetZ = max(range.minZ, min(range.maxZ, Double(nextRaw)))
        let targetLog = log(targetZ)
        let curZ = max(0.001, exp(physics.liveLogZoom))
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        physics.panInertiaActive = false
        physics.scrollZoomSettleDeadline = 0
        physics.springMarkOneToOne = markOneToOne

        let anchorCenter: CGPoint?
        let anchorImgOff: CGPoint?
        let targetPan: CGPoint
        if let anchor, bounds.width > 1, bounds.height > 1 {
            let cx = Double(anchor.x - bounds.width * 0.5)
            let cy = Double(anchor.y - bounds.height * 0.5)
            let imgOffX = (cx - Double(physics.livePan.x)) / curZ
            let imgOffY = (cy - Double(physics.livePan.y)) / curZ
            let rawPan = CGPoint(x: cx - imgOffX * targetZ, y: cy - imgOffY * targetZ)
            targetPan = clampedPanPoint(rawPan, forZoom: targetZ, metrics: metrics)
            let fitsBounds = abs(rawPan.x - targetPan.x) < 0.5 && abs(rawPan.y - targetPan.y) < 0.5
            anchorCenter = fitsBounds ? CGPoint(x: cx, y: cy) : nil
            anchorImgOff = fitsBounds ? CGPoint(x: imgOffX, y: imgOffY) : nil
        } else {
            let ratio = targetZ / curZ
            let rawPan = CGPoint(x: Double(physics.livePan.x) * ratio, y: Double(physics.livePan.y) * ratio)
            targetPan = clampedPanPoint(rawPan, forZoom: targetZ, metrics: metrics)
            anchorCenter = nil
            anchorImgOff = nil
        }

        if targetZ > 1.05 || markOneToOne == true {
            ensureFullResolutionLoaded(priority: .userInitiated)
        }

        if reduceMotion {
            physics.syncImmediate(zoom: CGFloat(targetZ), pan: CGSize(width: targetPan.x, height: targetPan.y))
            let isOne = markOneToOne ?? (abs(targetZ - Double(metrics.oneToOneZoomScale)) <= 0.025)
            syncControllerCamera(force: true, markOneToOne: isOne)
            scheduleDynamicSVGAndTileRefresh()
            return
        }

        physics.springTargetLogZoom = targetLog
        physics.springTargetPan = targetPan
        physics.springAnchorCenterOffset = anchorCenter
        physics.springAnchorImageOffset = anchorImgOff
        physics.springOmega = 24.0
        lastDisplayTickTime = CACurrentMediaTime()
        requestRender()
    }

    /// Synchronizes live physics state back to `controller` (throttled to 20 Hz during active gestures
    /// to prevent 120 Hz SwiftUI overlay rebuild storms; forced exact sync upon settle).
    private func syncControllerCamera(force: Bool, markOneToOne: Bool? = nil) {
        guard let ctrl = controller else { return }
        let now = CACurrentMediaTime()
        let liveZ = physics.liveZoom
        let liveP = physics.livePanSize
        let metrics = currentScaleMetrics()
        let resolvedOneToOne = markOneToOne
            ?? physics.springMarkOneToOne
            ?? (abs(liveZ - metrics.oneToOneZoomScale) <= 0.025 && abs(liveZ - 1.0) > 0.015)

        ctrl.onLiveCameraChanged?(liveZ, liveP, resolvedOneToOne)

        guard force || ctrl.needsPerFrameCameraSync || (now - lastControllerSyncTime) >= 0.05 else {
            return
        }
        lastControllerSyncTime = now
        ctrl.applyPhysicsPublishedSync(zoom: liveZ, pan: liveP, isOneToOne: resolvedOneToOne)
    }

    /// Applies a subtle ±2.2% magnetic detent at Fit (1.0) and 1:1 with a restrained haptic pulse.
    /// Strictly NEVER alters `panOffset`!
    func applyMagneticDetent(rawZoom: Double, metrics: LightboxScaleMetrics) -> Double {
        let oneToOne = Double(metrics.oneToOneZoomScale)
        let fitDelta = abs(rawZoom - 1.0)
        if fitDelta <= 0.022 {
            if physics.lastDetentBand != 1 {
                physics.lastDetentBand = 1
                TroveHaptics.perform(.zoomDetent)
            }
            // Gentle 65% magnetic pull inside ±2.2% slot
            return 1.0 + (rawZoom - 1.0) * 0.35
        }
        if oneToOne > 1.08 {
            let rel = abs(rawZoom - oneToOne) / oneToOne
            if rel <= 0.022 {
                if physics.lastDetentBand != 2 {
                    physics.lastDetentBand = 2
                    TroveHaptics.perform(.zoomDetent)
                }
                return oneToOne + (rawZoom - oneToOne) * 0.35
            }
        }
        if fitDelta > 0.032 && (oneToOne <= 1.08 || abs(rawZoom - oneToOne) / oneToOne > 0.032) {
            physics.lastDetentBand = 0
        }
        return rawZoom
    }

    func settleAfterZoomGesture() {
        let metrics = currentScaleMetrics()
        let range = legalZoomRange(metrics: metrics)
        let curZ = exp(physics.liveLogZoom)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        // 1. Explicit Pixel-Art mode snaps cleanly to nearest integer multiple (1x/2x/3x/4x/6x/8x/12x/16x)
        if controller?.pixelArtNearest == true {
            let oneX = max(0.01, Double(metrics.oneToOneZoomScale))
            let curMult = curZ / oneX
            let steps: [Double] = [1, 2, 3, 4, 6, 8, 12, 16]
            let nearest = steps.min(by: { abs($0 - curMult) < abs($1 - curMult) }) ?? 2
            animateCameraZoom(toScale: CGFloat(oneX * nearest), anchorInView: nil, markOneToOne: nearest == 1)
            return
        }

        // 2. Soft ±3.5% Fit snap-back on gesture release (smooth 180ms spring, zero sudden jump!)
        if abs(curZ - 1.0) <= 0.035 {
            if reduceMotion {
                physics.resetToFit()
                syncControllerCamera(force: true, markOneToOne: false)
                scheduleDynamicSVGAndTileRefresh()
            } else {
                physics.springTargetLogZoom = 0.0
                physics.springTargetPan = .zero
                physics.springAnchorCenterOffset = nil
                physics.springAnchorImageOffset = nil
                physics.springMarkOneToOne = false
                physics.springOmega = 26.0
                lastDisplayTickTime = CACurrentMediaTime()
                requestRender()
            }
            return
        }

        // 3. Rebound out-of-bounds rubber-banded zoom or pan smoothly back into legal range
        let clampedZ = max(range.minZ, min(range.maxZ, curZ))
        let clampedP = clampedPanPoint(physics.livePan, forZoom: clampedZ, metrics: metrics)
        let needsZoomRebound = abs(clampedZ - curZ) > 0.002
        let needsPanRebound = abs(clampedP.x - physics.livePan.x) > 0.5 || abs(clampedP.y - physics.livePan.y) > 0.5

        if needsZoomRebound || needsPanRebound {
            if reduceMotion {
                physics.syncImmediate(zoom: CGFloat(clampedZ), pan: CGSize(width: clampedP.x, height: clampedP.y))
                syncControllerCamera(force: true)
                scheduleDynamicSVGAndTileRefresh()
            } else {
                physics.springTargetLogZoom = needsZoomRebound ? log(clampedZ) : nil
                physics.springTargetPan = clampedP
                physics.springAnchorCenterOffset = nil
                physics.springAnchorImageOffset = nil
                physics.springOmega = 24.0
                lastDisplayTickTime = CACurrentMediaTime()
                requestRender()
            }
        } else {
            syncControllerCamera(force: true)
            scheduleDynamicSVGAndTileRefresh()
        }
    }

    // MARK: - 120Hz Metal Stage Render Pass

    func onDisplayLinkTick() {
        let now = CACurrentMediaTime()
        let dt = lastDisplayTickTime > 0 ? min(1.0 / 30.0, max(1.0 / 240.0, now - lastDisplayTickTime)) : (1.0 / 120.0)
        lastDisplayTickTime = now

        // Check deferred scroll-wheel zoom settle deadline
        if physics.scrollZoomSettleDeadline > 0 && now >= physics.scrollZoomSettleDeadline {
            physics.scrollZoomSettleDeadline = 0
            settleAfterZoomGesture()
        }

        let wasAnimating = physics.isAnimating
        var physicsMoved = false
        if wasAnimating {
            let metrics = currentScaleMetrics()
            let range = legalZoomRange(metrics: metrics)
            physicsMoved = physics.step(
                dt: dt,
                boundsMaxPan: { [weak self] z in
                    guard let self else { return (0, 0) }
                    return self.panLimits(forZoom: z, metrics: metrics)
                },
                legalZoomRange: range
            )
            if physicsMoved {
                needsRender = true
                let settled = !physics.isAnimating
                syncControllerCamera(force: settled)
                if settled {
                    physics.springMarkOneToOne = nil
                    scheduleDynamicSVGAndTileRefresh()
                }
            }
        }

        let zebrasActive = (controller?.showZebras == true)
        let scrollSettlePending = (physics.scrollZoomSettleDeadline > 0)
        guard needsRender || physicsMoved || hasActiveTileFade || zebrasActive || scrollSettlePending else {
            lastDisplayTickTime = 0
            displayLink?.isPaused = true
            return
        }

        if needsRender || physicsMoved || hasActiveTileFade || zebrasActive {
            renderStageFrame()
        }
        needsRender = zebrasActive || physics.isAnimating || hasActiveTileFade
        if !needsRender && !scrollSettlePending {
            lastDisplayTickTime = 0
            displayLink?.isPaused = true
        }
    }

    func renderStageFrame() {
        guard let queue = commandQueue,
              bounds.width >= 2, bounds.height >= 2,
              let drawable = metalLayer.nextDrawable(),
              let cb = queue.makeCommandBuffer()
        else { return }

        let style = controller?.backdropStyle ?? .black
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        switch style {
        case .black, .checkerboard:
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.006, green: 0.006, blue: 0.008, alpha: 1.0)
        case .midGray:
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.214, green: 0.214, blue: 0.214, alpha: 1.0)
        case .lightGray:
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.74, green: 0.74, blue: 0.75, alpha: 1.0)
        case .lightCanvas, .lightCheckerboard:
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.8963, green: 0.8963, blue: 0.8963, alpha: 1.0)
        }

        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }

        let useEDR = (drawable.texture.pixelFormat == .rgba16Float)
        if useEDR && (edrBackdropPSO == nil || edrImagePSO == nil) {
            ensureEDRPipelinesIfNeeded()
        }
        // NEVER bind an SDR `.bgra8Unorm*` PSO onto an `.rgba16Float` EDR drawable (triggers Metal validation crash).
        let bgPSO = useEDR ? edrBackdropPSO : sdrBackdropPSO
        let imgPSO = useEDR ? edrImagePSO : sdrImagePSO
        if useEDR && bgPSO == nil && imgPSO == nil {
            enc.endEncoding()
            return
        }

        let scale = effectiveBackingScale
        let vw = Float(bounds.width)
        let vh = Float(bounds.height)
        let ctrl = controller
        let pxSize = currentImagePixelSize
        let rotDeg = ctrl?.rotationDegrees ?? 0.0
        let zoom = physics.liveZoom
        let pan = physics.livePanSize
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: pxSize,
            viewportSize: bounds.size,
            backingScaleFactor: scale,
            rotationDegrees: rotDeg
        )
        let drawW = Float(max(1.0, metrics.unrotatedFittedPointSize.width * zoom))
        let drawH = Float(max(1.0, metrics.unrotatedFittedPointSize.height * zoom))
        var centerX = vw * 0.5 + Float(pan.width)
        var centerY = vh * 0.5 + Float(pan.height)

        let pTexWidth = Float(max(1, primaryTexture?.width ?? Int(max(1, pxSize.width))))
        let physicalMagRatio = (drawW * Float(scale)) / pTexWidth

        // Exact 1:1 physical pixel grid alignment (0.98 <= m <= 1.02 & axis-aligned) eliminates pixel crawl on pan
        let isAxisAligned = abs(rotDeg.truncatingRemainder(dividingBy: 90.0)) < 0.01
        if isAxisAligned && physicalMagRatio >= 0.98 && physicalMagRatio <= 1.02 {
            let sD = Double(scale)
            let isQuarterTurn = abs((rotDeg / 90.0).rounded().truncatingRemainder(dividingBy: 2.0)) > 0.5
            let visPxW = Int(((isQuarterTurn ? Double(drawH) : Double(drawW)) * sD).rounded())
            let visPxH = Int(((isQuarterTurn ? Double(drawW) : Double(drawH)) * sD).rounded())
            let halfOffX = (visPxW % 2 == 1) ? 0.5 : 0.0
            let halfOffY = (visPxH % 2 == 1) ? 0.5 : 0.0
            centerX = Float(((Double(centerX) * sD - halfOffX).rounded() + halfOffX) / sD)
            centerY = Float(((Double(centerY) * sD - halfOffY).rounded() + halfOffY) / sD)
        }

        let bgKind: Float = {
            switch ctrl?.backdropStyle ?? .black {
            case .black: return 0
            case .midGray: return 1
            case .lightGray: return 2
            case .checkerboard: return 3
            case .lightCanvas: return 4
            case .lightCheckerboard: return 5
            }
        }()
        let cmpKind: Float = {
            switch ctrl?.compareMode ?? .single {
            case .single: return 0
            case .splitWipe: return 1
            case .onionSkin: return 2
            case .difference: return 3
            }
        }()

        let isTile3x3 = ctrl?.tileMode3x3 == true
        let isPixelNearest = ctrl?.pixelArtNearest == true
        // 3-zone adaptive optical filtering (NEVER snaps photography to jagged nearestSampler at 1.95x!):
        // 0 = 4x anisotropic trilinear mipmap (minification & exact 1:1),
        // 1 = 5-tap Catmull-Rom bicubic -> fwidth AA pixel-box blend at 4.5x..6.5x,
        // 2 = fwidth AA sharp pixel-box (explicit pixel-art mode).
        let primaryFilterMode: Float = {
            if isPixelNearest { return 2.0 }
            if physicalMagRatio > 1.02 { return 1.0 }
            return 0.0
        }()
        let showGridFlag: Float = (ctrl?.showMacroPixelGrid ?? true) ? 1.0 : 0.0
        let tileOffset = ctrl?.tileOffset ?? .zero
        let diffMetricVal = Float(ctrl?.differenceMetric.rawValue ?? 0)
        let elZoneFlag: Float = (ctrl?.elZoneEnabled == true) ? 1.0 : 0.0
        let activeProofTex: MTLTexture? = (ctrl?.softProofEnabled == true) ? bakedSoftProofLUT?.texture3D : nil
        let proofActiveFlag: Float = (activeProofTex != nil) ? 1.0 : 0.0
        let showOOGFlag: Float = (ctrl?.showOutOfGamut == true) ? 1.0 : 0.0
        let gamutThreshDE: Float = ctrl?.gamutThresholdDE ?? 2.3
        let nowMediaTime = CACurrentMediaTime()

        var uniforms = StageUniformsGPU(
            viewportAndScale: SIMD4<Float>(vw, vh, Float(scale), Float(nowMediaTime.truncatingRemainder(dividingBy: 3600.0))),
            imageRect: SIMD4<Float>(centerX, centerY, drawW, drawH),
            uvSubRect: SIMD4<Float>(0, 0, 1, 1),
            colorParams: SIMD4<Float>(primaryIsSRGB ? 1 : 0, primaryIsHDR ? 1 : 0, secondaryIsSRGB ? 1 : 0, secondaryIsHDR ? 1 : 0),
            compareParams: SIMD4<Float>(cmpKind, ctrl?.splitPosition ?? 0.5, ctrl?.onionOpacity ?? 0.5, secondaryTexture != nil ? 1 : 0),
            toolParams: SIMD4<Float>(
                ctrl?.showZebras == true ? 1 : 0,
                ctrl?.showFocusPeaking == true ? 1 : 0,
                ctrl?.focusPeakingSensitivity ?? 0.45,
                bgKind
            ),
            edrParams: SIMD4<Float>(Float(currentEDRHeadroom), useEDR ? 1 : 0, Float(rotDeg * .pi / 180.0), 0),
            inspectParams: SIMD4<Float>(
                Float(ctrl?.channelMode.rawValue ?? 0),
                isTile3x3 ? 1 : 0,
                (ctrl?.showTileSeamCrosshair ?? true) ? 1 : 0,
                primaryFilterMode
            ),
            tileParams: SIMD4<Float>(tileOffset.x, tileOffset.y, diffMetricVal, elZoneFlag),
            proofParams: SIMD4<Float>(proofActiveFlag, showOOGFlag, gamutThreshDE, 1.0),
            opticalParams: SIMD4<Float>(physicalMagRatio, 0.0, 0.0, showGridFlag)
        )

        if let bgPSO {
            enc.setRenderPipelineState(bgPSO)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<StageUniformsGPU>.stride, index: 0)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<StageUniformsGPU>.stride, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        hasActiveTileFade = false
        if let imgPSO, let pTex = primaryTexture {
            // Always bind 4x anisotropic trilinear sampler — Catmull-Rom 5-Tap & AA Sharp Pixel Box
            // both execute on top of hardware linear filtering without jagged nearest-neighbor artifacts.
            let activeSamp: MTLSamplerState? = isTile3x3
                ? (repeatLinearSampler ?? linearSampler)
                : linearSampler
            enc.setRenderPipelineState(imgPSO)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<StageUniformsGPU>.stride, index: 0)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<StageUniformsGPU>.stride, index: 0)
            enc.setFragmentTexture(pTex, index: 0)
            enc.setFragmentTexture(secondaryTexture ?? fallbackTex ?? pTex, index: 1)
            if let lutTex = activeProofTex ?? fallbackLUT3D {
                enc.setFragmentTexture(lutTex, index: 2)
            }
            if let s = activeSamp { enc.setFragmentSamplerState(s, index: 0) }
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

            // Gigapixel >8192px multi-level mip & HDR (.rgba16Float) tiled detail overlay with hysteresis
            // (engage > 1.08x, disengage < 0.96x), 2px overlap apron, hardware mipmaps, and 120ms crossfade.
            if let pyramid = tiledPyramid, !isTile3x3 {
                let baseRatio = (max(drawW, drawH) * Float(scale)) / Float(max(1, max(pTex.width, pTex.height)))
                if !isPyramidEngaged && baseRatio > 1.08 {
                    isPyramidEngaged = true
                } else if isPyramidEngaged && baseRatio < 0.96 {
                    isPyramidEngaged = false
                }
                if isPyramidEngaged {
                    let rad = -Float(rotDeg * .pi / 180.0)
                    let cs = cos(rad)
                    let sn = sin(rad)
                    let corners: [(Float, Float)] = [(0, 0), (vw, 0), (0, vh), (vw, vh)]
                    var minU = Double.greatestFiniteMagnitude
                    var maxU = -Double.greatestFiniteMagnitude
                    var minV = Double.greatestFiniteMagnitude
                    var maxV = -Double.greatestFiniteMagnitude
                    for (sx, sy) in corners {
                        let dx = sx - centerX
                        let dy = sy - centerY
                        let lx = dx * cs - dy * sn
                        let ly = dx * sn + dy * cs
                        let u = Double(lx / max(1.0, drawW) + 0.5)
                        let v = Double(ly / max(1.0, drawH) + 0.5)
                        minU = min(minU, u)
                        maxU = max(maxU, u)
                        minV = min(minV, v)
                        maxV = max(maxV, v)
                    }
                    let visNorm = CGRect(
                        x: minU,
                        y: minV,
                        width: max(0.001, maxU - minU),
                        height: max(0.001, maxV - minV)
                    )
                    let drawPxSize = CGSize(width: CGFloat(drawW) * scale, height: CGFloat(drawH) * scale)
                    let readyTiles = pyramid.visibleTiles(forNormalizedRect: visNorm, drawPixelSize: drawPxSize) { [weak self] in
                        DispatchQueue.main.async {
                            self?.requestRender()
                        }
                    }
                    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                    for tile in readyTiles {
                        let elapsed = nowMediaTime - tile.uploadedAt
                        let fadeAlpha: Float = reduceMotion
                            ? 1.0
                            : Float(StageCameraPhysics.smoothstep01(elapsed / 0.12))
                        if fadeAlpha < 0.999 {
                            hasActiveTileFade = true
                        }
                        let tileDrawPxW = drawW * tile.uvSubRect.z * Float(scale)
                        let tileMagRatio = tileDrawPxW / Float(max(1, tile.contentPixelWidth))
                        let tileFilterMode: Float = isPixelNearest ? 2.0 : (tileMagRatio > 1.02 ? 1.0 : 0.0)

                        var tu = uniforms
                        tu.uvSubRect = tile.uvSubRect
                        tu.colorParams.x = 0.0 // tiles are always Display P3 / Extended Linear P3
                        tu.colorParams.y = tile.isHDR ? 1.0 : 0.0
                        tu.edrParams.w = 1.0 // tile overlay mode
                        tu.inspectParams.w = tileFilterMode
                        tu.proofParams.w = fadeAlpha
                        tu.opticalParams = SIMD4<Float>(tileMagRatio, tile.apronInsetU, tile.apronInsetV, showGridFlag)
                        enc.setVertexBytes(&tu, length: MemoryLayout<StageUniformsGPU>.stride, index: 0)
                        enc.setFragmentBytes(&tu, length: MemoryLayout<StageUniformsGPU>.stride, index: 0)
                        enc.setFragmentTexture(tile.texture, index: 0)
                        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                    }
                }
            } else {
                isPyramidEngaged = false
            }
        }

        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
    }

    // MARK: - Cursor-Anchored 120Hz Mouse / Trackpad / Split-Wipe Interactions

    override func magnify(with event: NSEvent) {
        guard let ctrl = controller else { return }
        ctrl.onInteractionBegan?()
        let pt = convert(event.locationInWindow, from: nil)
        let metrics = currentScaleMetrics()
        let range = legalZoomRange(metrics: metrics)
        let minLog = log(range.minZ)
        let maxLog = log(range.maxZ)

        if event.phase == .began || !physics.isPinching {
            physics.isPinching = true
            physics.springTargetLogZoom = nil
            physics.springTargetPan = nil
            physics.springAnchorCenterOffset = nil
            physics.springAnchorImageOffset = nil
            physics.panInertiaActive = false
            physics.scrollZoomSettleDeadline = 0
            physics.rawPinchLogZoom = physics.liveLogZoom
        }

        // True symmetric logarithmic pinch delta (eliminates 1+m drift on back-and-forth pinches)
        let deltaLog = max(-0.35, min(0.35, Double(event.magnification)))
        if abs(deltaLog) > 1e-6 {
            physics.rawPinchLogZoom += deltaLog
            let rubberLog = StageCameraPhysics.rubberBand(physics.rawPinchLogZoom, min: minLog, max: maxLog, maxGive: 0.24)
            let targetZ = applyMagneticDetent(rawZoom: exp(rubberLog), metrics: metrics)
            let oldZ = max(0.001, exp(physics.liveLogZoom))
            let ratio = targetZ / oldZ
            let cx = Double(pt.x - bounds.width * 0.5)
            let cy = Double(pt.y - bounds.height * 0.5)
            let rawPan = CGPoint(
                x: cx - (cx - Double(physics.livePan.x)) * ratio,
                y: cy - (cy - Double(physics.livePan.y)) * ratio
            )
            physics.liveLogZoom = log(max(0.04, targetZ))
            // Soft pan clamp only when zoomed beyond Fit; never violently resets panOffset near 1.0!
            let lim = panLimits(forZoom: targetZ, metrics: metrics)
            if lim.maxX > 0.001 || lim.maxY > 0.001 {
                physics.livePan = CGPoint(
                    x: StageCameraPhysics.rubberBand(Double(rawPan.x), min: -lim.maxX, max: lim.maxX, maxGive: 48.0),
                    y: StageCameraPhysics.rubberBand(Double(rawPan.y), min: -lim.maxY, max: lim.maxY, maxGive: 48.0)
                )
            } else {
                physics.livePan = CGPoint(
                    x: StageCameraPhysics.rubberBand(Double(rawPan.x), min: 0.0, max: 0.0, maxGive: 48.0),
                    y: StageCameraPhysics.rubberBand(Double(rawPan.y), min: 0.0, max: 0.0, maxGive: 48.0)
                )
            }
            if targetZ > 1.05 {
                ensureFullResolutionLoaded(priority: .userInitiated)
            }
            syncControllerCamera(force: false)
            requestRender()
        }

        if event.phase == .ended || event.phase == .cancelled {
            physics.isPinching = false
            settleAfterZoomGesture()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard let ctrl = controller else { return }
        let mods = event.modifierFlags
        if mods.contains(.command) || mods.contains(.option) {
            ctrl.onInteractionBegan?()
            let pt = convert(event.locationInWindow, from: nil)
            let metrics = currentScaleMetrics()
            let range = legalZoomRange(metrics: metrics)
            if !event.hasPreciseScrollingDeltas {
                // Discrete mouse wheel -> smooth 120 Hz spring step anchored at cursor
                guard abs(event.scrollingDeltaY) > 0.001 else { return }
                let step = pow(2.0, 1.0 / 3.0)
                let dir = event.scrollingDeltaY > 0 ? 1.0 : -1.0
                let base = Double(physics.activeTargetOrLiveZoom)
                let nextZ = max(range.minZ, min(range.maxZ, base * pow(step, dir)))
                animateCameraZoom(toScale: CGFloat(nextZ), anchorInView: pt, markOneToOne: nil)
                return
            }
            // High-precision trackpad modifier scroll -> continuous cursor-anchored log zoom + settle
            physics.springTargetLogZoom = nil
            physics.springTargetPan = nil
            physics.springAnchorCenterOffset = nil
            physics.springAnchorImageOffset = nil
            physics.panInertiaActive = false
            let deltaLog = max(-0.25, min(0.25, Double(event.scrollingDeltaY) * 0.0085))
            let minLog = log(range.minZ)
            let maxLog = log(range.maxZ)
            let nextLog = StageCameraPhysics.rubberBand(physics.liveLogZoom + deltaLog, min: minLog, max: maxLog, maxGive: 0.20)
            let targetZ = applyMagneticDetent(rawZoom: exp(nextLog), metrics: metrics)
            let oldZ = max(0.001, exp(physics.liveLogZoom))
            let ratio = targetZ / oldZ
            let cx = Double(pt.x - bounds.width * 0.5)
            let cy = Double(pt.y - bounds.height * 0.5)
            let rawPan = CGPoint(
                x: cx - (cx - Double(physics.livePan.x)) * ratio,
                y: cy - (cy - Double(physics.livePan.y)) * ratio
            )
            physics.liveLogZoom = log(max(0.04, targetZ))
            physics.livePan = clampedPanPoint(rawPan, forZoom: targetZ, metrics: metrics)
            if targetZ > 1.05 {
                ensureFullResolutionLoaded(priority: .userInitiated)
            }
            physics.scrollZoomSettleDeadline = CACurrentMediaTime() + 0.16
            syncControllerCamera(force: false)
            requestRender()
            return
        }

        let liveZ = Double(physics.liveZoom)
        if liveZ > 1.02 {
            physics.springTargetPan = nil
            physics.panInertiaActive = false
            let metrics = currentScaleMetrics()
            let lim = panLimits(forZoom: liveZ, metrics: metrics)
            let nextRawX = Double(physics.livePan.x) + Double(event.scrollingDeltaX)
            let nextRawY = Double(physics.livePan.y) + Double(event.scrollingDeltaY)
            if event.phase == .changed || event.phase == .began {
                physics.livePan = CGPoint(
                    x: StageCameraPhysics.rubberBand(nextRawX, min: -lim.maxX, max: lim.maxX, maxGive: 48.0),
                    y: StageCameraPhysics.rubberBand(nextRawY, min: -lim.maxY, max: lim.maxY, maxGive: 48.0)
                )
            } else {
                physics.livePan = CGPoint(
                    x: max(-lim.maxX, min(lim.maxX, nextRawX)),
                    y: max(-lim.maxY, min(lim.maxY, nextRawY))
                )
            }
            syncControllerCamera(force: false)
            requestRender()

            if event.phase == .ended || event.phase == .cancelled || event.momentumPhase == .ended {
                let clamped = clampedPanPoint(physics.livePan, forZoom: liveZ, metrics: metrics)
                if abs(clamped.x - physics.livePan.x) > 0.5 || abs(clamped.y - physics.livePan.y) > 0.5 {
                    physics.springTargetPan = clamped
                    physics.springOmega = 24.0
                    lastDisplayTickTime = CACurrentMediaTime()
                    requestRender()
                } else {
                    syncControllerCamera(force: true)
                    scheduleDynamicSVGAndTileRefresh()
                }
            }
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        controller?.contextMenuBuilder?(event, self)
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        controller?.onInteractionBegan?()
        super.rightMouseDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let ctrl = controller else { return }
        ctrl.onInteractionBegan?()
        let coreMods = event.modifierFlags.intersection([.control, .command, .option, .shift])
        if coreMods == .control && event.clickCount == 1 {
            if let contextMenu = menu(for: event) {
                NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
            }
            return
        }
        let pt = convert(event.locationInWindow, from: nil)

        if event.clickCount == 2 {
            ctrl.toggleOneToOne(anchorInView: pt, animated: true)
            return
        }

        if ctrl.compareMode == .splitWipe {
            let splitX = CGFloat(ctrl.splitPosition) * bounds.width
            if abs(pt.x - splitX) <= 22.0 {
                isDraggingSplitHandle = true
                return
            }
        }

        isDraggingSplitHandle = false
        physics.panInertiaActive = false
        physics.springTargetPan = nil
        physics.isDraggingPan = true
        physics.rawDragPan = physics.livePan
        physics.lastDragPoint = pt
        physics.lastDragTime = CACurrentMediaTime()
        physics.velPan = .zero
        dragStartPoint = pt
        dragStartPan = physics.livePanSize
    }

    override func mouseDragged(with event: NSEvent) {
        guard let ctrl = controller else { return }
        let pt = convert(event.locationInWindow, from: nil)

        if isDraggingSplitHandle {
            let frac = Float(max(0.02, min(0.98, pt.x / max(1.0, bounds.width))))
            ctrl.splitPosition = frac
            requestRender()
            return
        }

        if ctrl.tileMode3x3 && (physics.liveZoom <= 1.05 || event.modifierFlags.contains(.option)) {
            let dx = Float(pt.x - dragStartPoint.x)
            let dy = Float(pt.y - dragStartPoint.y)
            dragStartPoint = pt
            let scaleDenom = max(120.0, Float(min(bounds.width, bounds.height)) / 3.0)
            ctrl.adjustTileOffset(deltaU: -dx / scaleDenom, deltaV: -dy / scaleDenom)
            return
        }

        let now = CACurrentMediaTime()
        let dt = max(0.002, now - physics.lastDragTime)
        let stepX = pt.x - physics.lastDragPoint.x
        let stepY = pt.y - physics.lastDragPoint.y
        physics.lastDragPoint = pt
        physics.lastDragTime = now
        let instVx = stepX / CGFloat(dt)
        let instVy = stepY / CGFloat(dt)
        physics.velPan = CGPoint(
            x: physics.velPan.x * 0.55 + instVx * 0.45,
            y: physics.velPan.y * 0.55 + instVy * 0.45
        )

        let metrics = currentScaleMetrics()
        let liveZ = Double(physics.liveZoom)
        let lim = panLimits(forZoom: liveZ, metrics: metrics)
        let rawX = Double(dragStartPan.width + (pt.x - dragStartPoint.x))
        let rawY = Double(dragStartPan.height + (pt.y - dragStartPoint.y))
        physics.rawDragPan = CGPoint(x: rawX, y: rawY)
        if lim.maxX <= 0.001 && lim.maxY <= 0.001 {
            physics.livePan = CGPoint(
                x: StageCameraPhysics.rubberBand(rawX, min: 0.0, max: 0.0, maxGive: 56.0),
                y: StageCameraPhysics.rubberBand(rawY, min: 0.0, max: 0.0, maxGive: 56.0)
            )
        } else {
            physics.livePan = CGPoint(
                x: StageCameraPhysics.rubberBand(rawX, min: -lim.maxX, max: lim.maxX, maxGive: 72.0),
                y: StageCameraPhysics.rubberBand(rawY, min: -lim.maxY, max: lim.maxY, maxGive: 72.0)
            )
        }
        syncControllerCamera(force: false)
        requestRender()
    }

    override func mouseUp(with event: NSEvent) {
        if isDraggingSplitHandle {
            isDraggingSplitHandle = false
            return
        }
        guard physics.isDraggingPan else { return }
        physics.isDraggingPan = false

        let metrics = currentScaleMetrics()
        let liveZ = Double(physics.liveZoom)
        let clamped = clampedPanPoint(physics.livePan, forZoom: liveZ, metrics: metrics)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let outOfBounds = abs(clamped.x - physics.livePan.x) > 0.5 || abs(clamped.y - physics.livePan.y) > 0.5
        let ageSinceMove = CACurrentMediaTime() - physics.lastDragTime

        if outOfBounds {
            if reduceMotion {
                physics.livePan = clamped
                physics.velPan = .zero
                syncControllerCamera(force: true)
                scheduleDynamicSVGAndTileRefresh()
            } else {
                physics.springTargetPan = clamped
                physics.springOmega = 24.0
                lastDisplayTickTime = CACurrentMediaTime()
                requestRender()
            }
        } else if !reduceMotion && ageSinceMove < 0.065 && hypot(Double(physics.velPan.x), Double(physics.velPan.y)) > 60.0 {
            // Smooth short pan inertia (τ = 0.12s)
            physics.velPan = CGPoint(
                x: max(-2400, min(2400, physics.velPan.x)),
                y: max(-2400, min(2400, physics.velPan.y))
            )
            physics.panInertiaActive = true
            lastDisplayTickTime = CACurrentMediaTime()
            requestRender()
        } else {
            physics.velPan = .zero
            syncControllerCamera(force: true)
            scheduleDynamicSVGAndTileRefresh()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        guard let ctrl = controller, ctrl.showOpticalProbe else { return }
        let pt = convert(event.locationInWindow, from: nil)
        sampleOpticalProbe(atViewPoint: pt)
    }

    override func mouseExited(with event: NSEvent) {
        if controller?.opticalProbeReadout != nil {
            controller?.opticalProbeReadout = nil
        }
    }

    private func sampleOpticalProbe(atViewPoint pt: CGPoint) {
        guard let ctrl = controller,
              ctrl.showOpticalProbe,
              let pTex = primaryTexture,
              let dev = device,
              let queue = commandQueue
        else { return }

        let now = CFAbsoluteTimeGetCurrent()
        guard !opticalProbeInFlight, (now - lastOpticalProbeTime) >= 0.032 else { return }

        let pxSize = currentImagePixelSize
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: pxSize,
            viewportSize: bounds.size,
            backingScaleFactor: effectiveBackingScale,
            rotationDegrees: ctrl.rotationDegrees
        )
        let drawW = max(1.0, metrics.unrotatedFittedPointSize.width * physics.liveZoom)
        let drawH = max(1.0, metrics.unrotatedFittedPointSize.height * physics.liveZoom)
        let centerX = bounds.width * 0.5 + physics.livePanSize.width
        let centerY = bounds.height * 0.5 + physics.livePanSize.height

        let dx = Double(pt.x - centerX)
        let dy = Double(pt.y - centerY)
        let rad = -ctrl.rotationDegrees * .pi / 180.0
        let cs = cos(rad)
        let sn = sin(rad)
        let lx = dx * cs - dy * sn
        let ly = dx * sn + dy * cs
        let u = Float(lx / Double(drawW) + 0.5)
        let v = Float(ly / Double(drawH) + 0.5)

        guard u >= 0.0 && u <= 1.0 && v >= 0.0 && v <= 1.0 else {
            if ctrl.opticalProbeReadout != nil { ctrl.opticalProbeReadout = nil }
            return
        }

        if opticalProbeComputePSO == nil {
            opticalProbeComputePSO = MetalStagePipelineCache.shared.opticalProbePipeline(for: dev)
        }
        if opticalProbeBuffer == nil {
            opticalProbeBuffer = dev.makeBuffer(length: MemoryLayout<SIMD4<Float>>.stride * 2, options: [.storageModeShared])
            opticalProbeBuffer?.label = "TroveOpticalProbe32B"
        }
        guard let pso = opticalProbeComputePSO,
              let outBuf = opticalProbeBuffer,
              let cb = queue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder()
        else { return }

        opticalProbeInFlight = true
        lastOpticalProbeTime = now

        let hasSec = (secondaryTexture != nil && ctrl.compareMode != .single)
        var probeUV = SIMD4<Float>(u, v, primaryIsSRGB ? 1 : 0, secondaryIsSRGB ? 1 : 0)
        var probeFlags = SIMD4<Float>(hasSec ? 1 : 0, primaryIsHDR ? 1 : 0, secondaryIsHDR ? 1 : 0, Float(max(1.0, currentEDRHeadroom)))

        enc.label = "StageOpticalProbe1x1"
        enc.setComputePipelineState(pso)
        enc.setTexture(pTex, index: 0)
        enc.setTexture(secondaryTexture ?? fallbackTex ?? pTex, index: 1)
        enc.setBuffer(outBuf, offset: 0, index: 0)
        enc.setBytes(&probeUV, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
        enc.setBytes(&probeFlags, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
        enc.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        enc.endEncoding()

        let coordX = max(0, min(Int(pxSize.width) - 1, Int(Double(u) * Double(pxSize.width))))
        let coordY = max(0, min(Int(pxSize.height) - 1, Int(Double(v) * Double(pxSize.height))))
        cb.addCompletedHandler { [weak self] _ in
            let ptr = outBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: 2)
            let pRGBA = ptr[0]
            let sRGBA = ptr[1]
            let readout = ColorSyncSoftProofEngine.makeOpticalProbeReadout(
                pixelCoord: SIMD2<Int>(coordX, coordY),
                primaryLinearP3: SIMD3<Float>(pRGBA.x, pRGBA.y, pRGBA.z),
                secondaryLinearP3: hasSec ? SIMD3<Float>(sRGBA.x, sRGBA.y, sRGBA.z) : nil
            )
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.opticalProbeInFlight = false
                if self.controller?.showOpticalProbe == true {
                    self.controller?.opticalProbeReadout = readout
                }
            }
        }
        cb.commit()
    }
}
