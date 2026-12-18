import AppKit
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import QuartzCore
import SwiftUI

// MARK: - Native AppKit + Metal Stage NSView

final class MetalMediaStageNSView: NSView {
    struct StageUniformsGPU {
        var viewportAndScale: SIMD4<Float>
        var imageRect: SIMD4<Float>
        var uvSubRect: SIMD4<Float>
        var colorParams: SIMD4<Float>
        var compareParams: SIMD4<Float>
        var toolParams: SIMD4<Float>
        var edrParams: SIMD4<Float>
        var inspectParams: SIMD4<Float>
        var tileParams: SIMD4<Float>
        var proofParams: SIMD4<Float>
        var opticalParams: SIMD4<Float>
    }

    weak var controller: MetalMediaStageController?
    var onHostWindowChanged: ((NSWindow?) -> Void)?
    let device: MTLDevice?
    let commandQueue: MTLCommandQueue?
    private(set) var sdrBackdropPSO: MTLRenderPipelineState?
    private(set) var sdrImagePSO: MTLRenderPipelineState?
    private(set) var edrBackdropPSO: MTLRenderPipelineState?
    private(set) var edrImagePSO: MTLRenderPipelineState?
    var histogramComputePSO: MTLComputePipelineState?
    var opticalProbeComputePSO: MTLComputePipelineState?
    var linearSampler: MTLSamplerState?
    var nearestSampler: MTLSamplerState?
    var repeatLinearSampler: MTLSamplerState?
    private var repeatNearestSampler: MTLSamplerState?
    var fallbackTex: MTLTexture?
    var fallbackLUT3D: MTLTexture?
    var bakedSoftProofLUT: SoftProofBakedLUT?
    private var softProofBakeKey: String = ""
    private var softProofBakeTask: Task<Void, Never>?
    var opticalProbeBuffer: MTLBuffer?
    var opticalProbeInFlight: Bool = false
    var lastOpticalProbeTime: CFAbsoluteTime = 0
    private var hoverTrackingArea: NSTrackingArea?
    var histogramBuffers: [MTLBuffer?] = [nil, nil, nil]
    var histogramSlotBusy: [Bool] = [false, false, false]
    var histogramRingCursor: Int = 0
    var histogramRequestSeq: UInt64 = 0

    var primaryTexture: MTLTexture?
    var primaryIsSRGB: Bool = false
    var primaryIsHDR: Bool = false
    var primaryPathLoaded: String?
    var primaryIsFullRes: Bool = false
    var primaryCanUpgradeFullRes: Bool = false
    var primaryUpgradeIsHighPriority: Bool = false
    var primaryNativePixelSize: CGSize = .zero
    var primaryRawMode: StageRAWDecodeMode = .embeddedPreview
    var primaryRawExposureEV: Float = 0.0
    var primaryApplePhotosVersion: ApplePhotosVersionMode = .edited
    var primaryAllowHDR: Bool = true

    var secondaryTexture: MTLTexture?
    var secondaryIsSRGB: Bool = false
    var secondaryIsHDR: Bool = false
    var tiledPyramid: StageTiledPyramid?
    var lastSVGRasterTargetPx: Int = 0
    var svgDebounceWork: DispatchWorkItem?

    var primaryDecodeTask: Task<Void, Never>?
    var primaryUpgradeTask: Task<Void, Never>?
    var secondaryDecodeTask: Task<Void, Never>?
    var displayLink: TroveDisplayLink?
    var needsRender: Bool = true
    var isDraggingSplitHandle: Bool = false
    private var isDraggingLoupe: Bool = false
    var dragStartPoint: CGPoint = .zero
    var dragStartPan: CGSize = .zero

    var physics = StageCameraPhysics()
    var lastDisplayTickTime: CFTimeInterval = 0
    var lastControllerSyncTime: CFTimeInterval = 0
    var isPyramidEngaged: Bool = false
    var hasActiveTileFade: Bool = false

    var liveZoomScale: CGFloat { physics.liveZoom }
    var livePanOffset: CGSize { physics.livePanSize }
    var activeTargetOrLiveZoomScale: CGFloat { physics.activeTargetOrLiveZoom }

    private var isEDRActive: Bool = false
    var currentEDRHeadroom: CGFloat = 1.0
    private var lastAppliedBackdropStyle: StageBackdropStyle? = nil
    private var lastAppliedHDRMode: WallHDRDisplayMode? = nil
    private weak var lastAppliedScreen: NSScreen? = nil

    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    var effectiveBackingScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0 }

    init(frame frameRect: NSRect, controller: MetalMediaStageController) {
        self.controller = controller
        let dev = TroveMetalCapabilities.sharedDevice
        self.device = dev
        if let dev {
            let cached = MetalStagePipelineCache.shared.bundle(for: dev)
            self.commandQueue = cached.commandQueue
            self.sdrBackdropPSO = cached.sdrBackdropPSO
            self.sdrImagePSO = cached.sdrImagePSO
            self.linearSampler = cached.linearSampler
            self.nearestSampler = cached.nearestSampler
            self.repeatLinearSampler = cached.repeatLinearSampler
            self.repeatNearestSampler = cached.repeatNearestSampler
            self.fallbackTex = cached.fallbackTex
            self.fallbackLUT3D = cached.fallbackLUT3D
        } else {
            self.commandQueue = nil
        }
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        syncLayerBackdropColor()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        teardown()
    }

    func teardown() {
        NotificationCenter.default.removeObserver(self)
        svgDebounceWork?.cancel()
        primaryDecodeTask?.cancel()
        primaryUpgradeTask?.cancel()
        secondaryDecodeTask?.cancel()
        releaseSoftProofLUT()
        if let buf = opticalProbeBuffer {
            _ = buf.setPurgeableState(.empty)
            opticalProbeBuffer = nil
        }
        controller?.scopeController.releaseGPU()
        if let ta = hoverTrackingArea {
            removeTrackingArea(ta)
            hoverTrackingArea = nil
        }
        tiledPyramid?.invalidate()
        displayLink?.invalidate()
        displayLink = nil
    }

    func releaseSoftProofLUT() {
        softProofBakeTask?.cancel()
        softProofBakeTask = nil
        bakedSoftProofLUT?.releaseGPU()
        bakedSoftProofLUT = nil
        softProofBakeKey = ""
    }

    func pushFrameToScopeIfActive() {
        guard let ctrl = controller, ctrl.scopeController.mode != .off, let tex = primaryTexture else { return }
        ctrl.scopeController.updateFrameSource(
            texture: tex,
            encoding: .linearDisplayP3,
            isHDR: primaryIsHDR,
            headroom: Float(max(1.0, currentEDRHeadroom))
        )
    }

    private func syncSoftProofLUTIfNeeded() {
        guard let ctrl = controller else { return }
        guard ctrl.softProofEnabled, let profile = ctrl.softProofProfile, let dev = device else {
            if bakedSoftProofLUT != nil || softProofBakeTask != nil {
                releaseSoftProofLUT()
            }
            return
        }
        let intent = ctrl.softProofIntent
        let paperWhite = ctrl.softProofSimulatePaperWhite
        let key = "\(profile.path)|\(intent.rawValue)|\(paperWhite ? 1 : 0)"
        guard key != softProofBakeKey else { return }
        softProofBakeKey = key
        softProofBakeTask?.cancel()
        softProofBakeTask = Task.detached(priority: .userInitiated) { [weak self] in
            let baked = ColorSyncSoftProofEngine.shared.bakeSoftProofLUT(
                profile: profile,
                intent: intent,
                blackPointCompensation: !paperWhite,
                simulatePaperWhite: paperWhite,
                device: dev
            )
            guard !Task.isCancelled else {
                baked?.releaseGPU()
                return
            }
            await MainActor.run { [weak self] in
                guard let self, self.softProofBakeKey == key, self.controller?.softProofEnabled == true else {
                    baked?.releaseGPU()
                    return
                }
                self.bakedSoftProofLUT?.releaseGPU()
                self.bakedSoftProofLUT = baked
                if baked == nil {
                    self.controller?.softProofError = TroveL10n.t("softproof.err.bake_failed", fallback: "无法解析该 ICC 配置文件")
                } else {
                    self.controller?.softProofError = nil
                }
                self.requestRender()
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = hoverTrackingArea {
            removeTrackingArea(ta)
        }
        let ta = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        hoverTrackingArea = ta
    }

    override func makeBackingLayer() -> CALayer {
        let ml = CAMetalLayer()
        ml.device = device ?? TroveMetalCapabilities.sharedDevice
        ml.pixelFormat = .bgra8Unorm_srgb
        ml.colorspace = RenderColorSpace.displayP3
        ml.isOpaque = true
        ml.framebufferOnly = true
        ml.maximumDrawableCount = 3
        ml.allowsNextDrawableTimeout = false
        let style = controller?.backdropStyle ?? .black
        ml.backgroundColor = Self.layerBackdropCGColor(for: style)
        lastAppliedBackdropStyle = style
        return ml
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onHostWindowChanged?(window)
        if window != nil {
            lastAppliedScreen = nil
            updateDynamicRange()
            updateDrawableSize()
            setupDisplayLinkIfNeeded()
            renderStageFrameImmediately()
        } else {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
        if let ctrl = controller,
           abs(ctrl.viewportSize.width - newSize.width) > 0.5 || abs(ctrl.viewportSize.height - newSize.height) > 0.5
        {
            DispatchQueue.main.async { [weak ctrl] in
                guard let ctrl else { return }
                if abs(ctrl.viewportSize.width - newSize.width) > 0.5 || abs(ctrl.viewportSize.height - newSize.height) > 0.5 {
                    ctrl.viewportSize = newSize
                }
            }
        }
        renderStageFrameImmediately()
    }

    @objc private func handleScreenChange() {
        lastAppliedScreen = nil
        displayLink?.updateDisplay(for: self)
        updateDynamicRange()
        updateDrawableSize()
        requestRender()
    }

    func ensureEDRPipelinesIfNeeded() {
        guard edrBackdropPSO == nil || edrImagePSO == nil, let dev = device else { return }
        let edr = MetalStagePipelineCache.shared.edrPipelines(for: dev)
        edrBackdropPSO = edr.backdrop
        edrImagePSO = edr.image
    }

    func updateDynamicRange() {
        let mode = controller?.hdrDisplayMode ?? .auto
        let screen = window?.screen ?? NSScreen.main
        let potential = screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0
        let current = screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0
        let enableEDR = (mode == .edr) || (mode == .auto && potential > 1.05)

        if lastAppliedHDRMode == mode && lastAppliedScreen === screen && isEDRActive == enableEDR {
            currentEDRHeadroom = max(1.0, current)
            return
        }
        lastAppliedHDRMode = mode
        lastAppliedScreen = screen

        let ml = metalLayer
        if enableEDR {
            ensureEDRPipelinesIfNeeded()
            if ml.pixelFormat != .rgba16Float { ml.pixelFormat = .rgba16Float }
            if let ext = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
               ml.colorspace?.name != CGColorSpace.extendedLinearDisplayP3
            {
                ml.colorspace = ext
            }
            if !ml.wantsExtendedDynamicRangeContent {
                ml.wantsExtendedDynamicRangeContent = true
            }
        } else {
            if ml.pixelFormat != .bgra8Unorm_srgb { ml.pixelFormat = .bgra8Unorm_srgb }
            if ml.colorspace?.name != CGColorSpace.displayP3 {
                ml.colorspace = RenderColorSpace.displayP3
            }
            if ml.wantsExtendedDynamicRangeContent {
                ml.wantsExtendedDynamicRangeContent = false
            }
        }
        isEDRActive = enableEDR
        currentEDRHeadroom = max(1.0, current)
    }

    private func updateDrawableSize() {
        let scale = effectiveBackingScale
        if metalLayer.contentsScale != scale {
            metalLayer.contentsScale = scale
        }
        let w = max(2.0, bounds.width * scale)
        let h = max(2.0, bounds.height * scale)
        if abs(metalLayer.drawableSize.width - w) > 1.0 || abs(metalLayer.drawableSize.height - h) > 1.0 {
            metalLayer.drawableSize = CGSize(width: w, height: h)
        }
    }

    private func setupDisplayLinkIfNeeded() {
        guard displayLink == nil, window != nil else { return }
        displayLink = TroveDisplayLink(view: self, paused: false) { [weak self] in
            self?.onDisplayLinkTick()
        }
    }

    func requestRender() {
        needsRender = true
        displayLink?.isPaused = false
    }

    /// Synchronously presents a Metal frame when attached to a window with valid bounds so newly
    /// mounted/resized/unhidden `CAMetalLayer`s never flash an unrendered blank surface for 1–2 frames.
    func renderStageFrameImmediately() {
        needsRender = true
        guard window != nil, bounds.width >= 2, bounds.height >= 2 else {
            displayLink?.isPaused = false
            return
        }
        updateDrawableSize()
        renderStageFrame()
        let keepRunning = physics.isAnimating || hasActiveTileFade || (controller?.showZebras == true)
        needsRender = keepRunning
        if keepRunning {
            displayLink?.isPaused = false
        }
    }

    /// Suspends GPU decode/render activity while another inspection stage (e.g. Video) is active,
    /// releasing active textures/pyramids while keeping the `CAMetalLayer` and bounds warm to
    /// eliminate cold-mount white flashes when stepping back to a static image.
    func suspendForBackgroundStage() {
        primaryDecodeTask?.cancel()
        primaryDecodeTask = nil
        primaryUpgradeTask?.cancel()
        primaryUpgradeTask = nil
        svgDebounceWork?.cancel()
        svgDebounceWork = nil
        tiledPyramid?.invalidate()
        tiledPyramid = nil
        primaryTexture = nil
        primaryIsSRGB = false
        primaryIsHDR = false
        primaryPathLoaded = nil
        primaryIsFullRes = false
        primaryCanUpgradeFullRes = false
        needsRender = false
        displayLink?.isPaused = true
    }

    static func layerBackdropCGColor(for style: StageBackdropStyle) -> CGColor {
        switch style {
        case .black, .checkerboard:
            return NSColor(srgbRed: 16.0 / 255.0, green: 16.0 / 255.0, blue: 16.0 / 255.0, alpha: 1.0).cgColor
        case .midGray:
            return NSColor(white: 0.50, alpha: 1.0).cgColor
        case .lightGray:
            return NSColor(white: 0.88, alpha: 1.0).cgColor
        case .lightCanvas, .lightCheckerboard:
            return NSColor(srgbRed: 243.0 / 255.0, green: 243.0 / 255.0, blue: 243.0 / 255.0, alpha: 1.0).cgColor
        }
    }

    private func syncLayerBackdropColor() {
        let style = controller?.backdropStyle ?? .black
        guard lastAppliedBackdropStyle != style else { return }
        lastAppliedBackdropStyle = style
        metalLayer.backgroundColor = Self.layerBackdropCGColor(for: style)
    }

    func syncFromController() {
        syncLayerBackdropColor()
        updateDynamicRange()
        syncSoftProofLUTIfNeeded()
        pushFrameToScopeIfActive()
        requestRender()
    }
}
