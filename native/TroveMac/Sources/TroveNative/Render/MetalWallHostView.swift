import AppKit
import CTroveFFI
import Foundation
import Metal
import Quartz
import QuartzCore
import SwiftUI

// MARK: - Bounded LRU Text Cache (`WallHDRDisplayMode` relocated to `Core/WorkspaceModels.swift`)

final class BoundedWallTextCache {
    private let lru: BoundedLRUCache<UInt64, String>
    var maxEntries: Int { lru.maxCount }

    init(maxEntries: Int = 4096) {
        self.lru = BoundedLRUCache<UInt64, String>(maxCount: max(256, maxEntries))
    }

    func get(_ key: UInt64) -> String? {
        lru.get(key)
    }

    func set(_ key: UInt64, value: String) {
        lru.set(key, value: value)
    }

    func removeAll(keepingCapacity: Bool = true) {
        lru.removeAll(keepingCapacity: keepingCapacity)
    }
}

// MARK: - Lightweight Backing Views

final class MetalCanvasView: NSView {
    private let metalDevice: MTLDevice?
    private(set) var isEDRActive: Bool = false

    var metalLayer: CAMetalLayer {
        layer as! CAMetalLayer
    }

    init(frame frameRect: NSRect, device: MTLDevice?) {
        self.metalDevice = device
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        let ml = CAMetalLayer()
        ml.device = metalDevice ?? TroveMetalCapabilities.sharedDevice
        ml.pixelFormat = .bgra8Unorm_srgb
        ml.colorspace = RenderColorSpace.displayP3
        ml.wantsExtendedDynamicRangeContent = false
        ml.isOpaque = true
        ml.backgroundColor = nil
        ml.framebufferOnly = true
        ml.contentsGravity = .topLeft
        ml.displaySyncEnabled = true
        ml.maximumDrawableCount = 3
        ml.allowsNextDrawableTimeout = false
        ml.presentsWithTransaction = false
        return ml
    }

    /// Configures `CAMetalLayer` dynamically between Display P3 SDR (`.bgra8Unorm_srgb`)
    /// and Extended Linear Display P3 HDR/EDR (`.rgba16Float` + `wantsExtendedDynamicRangeContent = true`).
    @discardableResult
    func configureDynamicRange(mode: WallHDRDisplayMode, screen: NSScreen?) -> (isEDR: Bool, headroom: CGFloat) {
        let headroom = MetalWallHostView.screenEDRHeadroom(for: screen)
        let screenSupportsEDR = max(headroom.current, headroom.potential) > 1.05
        let shouldEnableEDR: Bool
        switch mode {
        case .sdrReference:
            shouldEnableEDR = false
        case .auto:
            shouldEnableEDR = screenSupportsEDR
        case .edr:
            shouldEnableEDR = true
        }

        let ml = metalLayer
        if shouldEnableEDR, let extP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) {
            if ml.pixelFormat != .rgba16Float {
                ml.pixelFormat = .rgba16Float
            }
            if ml.colorspace?.name != CGColorSpace.extendedLinearDisplayP3 {
                ml.colorspace = extP3
            }
            if !ml.wantsExtendedDynamicRangeContent {
                ml.wantsExtendedDynamicRangeContent = true
            }
            isEDRActive = true
        } else {
            if ml.wantsExtendedDynamicRangeContent {
                ml.wantsExtendedDynamicRangeContent = false
            }
            if ml.pixelFormat != .bgra8Unorm_srgb {
                ml.pixelFormat = .bgra8Unorm_srgb
            }
            if ml.colorspace?.name != CGColorSpace.displayP3 {
                ml.colorspace = RenderColorSpace.displayP3
            }
            isEDRActive = false
        }
        return (isEDRActive, max(1.0, headroom.current))
    }

    override var isOpaque: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

final class WallVerticalScroller: NSScroller {
    var isSuppressedByTerrainRail: Bool = false {
        didSet {
            guard oldValue != isSuppressedByTerrainRail else { return }
            alphaValue = isSuppressedByTerrainRail ? 0.0 : 1.0
            needsDisplay = true
        }
    }

    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard !isSuppressedByTerrainRail else { return }
        super.draw(dirtyRect)
    }

    override func drawKnob() {
        guard !isSuppressedByTerrainRail else { return }
        super.drawKnob()
    }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        guard !isSuppressedByTerrainRail else { return }
        super.drawKnobSlot(in: slotRect, highlight: flag)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isSuppressedByTerrainRail else { return nil }
        return super.hitTest(point)
    }
}

final class WallScrollView: NSScrollView {
    weak var hostView: MetalWallHostView?

    override func magnify(with event: NSEvent) {
        hostView?.handleMagnify(event)
    }

    override func scrollWheel(with event: NSEvent) {
        if hostView?.handleModifierScrollZoom(event) == true {
            return
        }
        if hostView?.handleScrollWheelEvent(event) == true {
            return
        }
        super.scrollWheel(with: event)
    }
}

final class WallDocumentView: NSView, NSUserInterfaceValidations {
    weak var hostView: MetalWallHostView?
    private var trackingAreaRef: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        // GPU rendering happens in MetalCanvasView underneath.
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingAreaRef {
            removeTrackingArea(old)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseMoved(with event: NSEvent) {
        hostView?.handleMouseMoved(event, in: self)
    }

    override func mouseExited(with event: NSEvent) {
        hostView?.handleMouseExited()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let coreMods = event.modifierFlags.intersection([.control, .command, .option, .shift])
        if coreMods == .control && event.clickCount == 1 {
            hostView?.handleRightMouseDown(event, in: self)
            if let contextMenu = menu(for: event) {
                NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
            }
            return
        }
        hostView?.handleMouseDown(event, in: self)
    }

    override func mouseDragged(with event: NSEvent) {
        hostView?.handleMouseDragged(event, in: self)
    }

    override func mouseUp(with event: NSEvent) {
        hostView?.handleMouseUp(event, in: self)
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        hostView?.handleRightMouseDown(event, in: self)
        super.rightMouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        hostView?.buildContextMenu(for: event, in: self)
    }

    override func keyDown(with event: NSEvent) {
        if hostView?.handleKeyDown(event) == true {
            return
        }
        super.keyDown(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        hostView?.handleFlagsChanged(event)
        super.flagsChanged(with: event)
    }

    @objc func copy(_ sender: Any?) {
        hostView?.handleCopy(sender)
    }

    @objc func paste(_ sender: Any?) {
        hostView?.handlePaste(sender)
    }

    override func selectAll(_ sender: Any?) {
        hostView?.appState?.selectAll()
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard let action = item.action else { return false }
        if action == #selector(copy(_:)) {
            return hostView?.canCopySelection() ?? false
        }
        if action == #selector(paste(_:)) {
            return hostView?.canPasteFromClipboard() ?? false
        }
        if action == #selector(selectAll(_:)) {
            return (hostView?.appState?.matchedTotal ?? 0) > 0
        }
        return true
    }
}

// MARK: - MetalWallHostView

final class MetalWallHostView: NSView, NSDraggingSource {
    struct ZoomFocalAnchor {
        let itemIdx: UInt32
        let normX: Float
        let normY: Float
        var targetScreenX: Float
        var targetScreenY: Float
        var position: Int? = nil

        func rect(in layout: TroveLayoutHandle) -> TroveCardRectV4? {
            if let position, let card = layout.rectV4(at: position), card.item_idx == itemIdx { return card }
            return layout.rectV4(for: itemIdx)
        }
    }

    struct ZoomCardResidual {
        var delta: SIMD4<Float>            // (dx, dy, dw, dh) in screen pt; R_draw = T_target + delta
        var vel: SIMD4<Float>              // screen-space residual velocity (pt/s)
        var enterAlphaStart: CFTimeInterval // >0 only for newly visible cards doing 95ms smoothstep reveal
        var lastSeenGen: UInt32
    }

    struct ZoomLayerProjection {
        let scale: Float
        let anchorScreenX: Float
        let anchorContentX: Float
        let anchorScreenY: Float
        let anchorContentY64: Double
        let scrollY64: Double
    }

    struct ZoomSession {
        enum Source {
            case pinch
            case slider
            case scrollWheel
            case animatedStep
        }
        var source: Source
        var anchor: ZoomFocalAnchor
        var pinnedToTop: Bool = false
        var minCols: Int
        var maxCols: Int

        // Pure log-space zoom coordinates: u = ln(cols) (smaller u = zoomed in / fewer cols)
        var rawTargetLogCols: Float
        var targetLogCols: Float
        var renderedLogCols: Float
        var springTargetLogCols: Float?
        var logVelocity: Float = 0.0
        var lastInputLogCols: Float = 0.0
        var lastInputTime: CFTimeInterval = 0.0
        var gestureLogVelEMA: Float = 0.0

        var renderedFloatCols: Float { expf(renderedLogCols) }
        var targetFloatCols: Float { expf(targetLogCols) }
        var floatCols: Float { renderedFloatCols }
        var springTargetCols: Float? { springTargetLogCols.map { expf($0) } }

        var displayedCols: Int
        var useResidualMorph: Bool = true
        var residualsActive: Bool = false
        var lastResidualTime: CFTimeInterval = 0.0
        var lastMorphRungChangeTime: CFTimeInterval = 0.0

        // Macro-density fallback (>14 cols or >450 visible cards): bidirectional optical dissolve (no 1.0x freeze)
        var handoffFromCols: Int? = nil
        var handoffStart: CFTimeInterval = 0.0
        var handoffDuration: CFTimeInterval = 0.105
        var handoffReverseTopAlpha: Float? = nil

        var layoutsByCols: [Int: TroveLayoutHandle]
        var scrollYByCols: [Int: Double] // Full 64-bit f64 scrollY (zero 500k Float32 jitter cliff)
    }

    struct ResizeCardSpring {
        var rect: SIMD4<Float>          // screen-space (x, screenY, w, h)
        var vel: SIMD4<Float>           // screen-space velocity (vx, vy, vw, vh)
        var enterStart: CFTimeInterval  // 0.0 if already present at resize start, else timestamp for 75ms alpha reveal
        var lastSeenGen: UInt32
    }

    struct ResizeSession {
        var focalAnchor: ZoomFocalAnchor?
        var pinnedToTop: Bool
        var currentLayout: TroveLayoutHandle
        var renderedWidth: Float
        var renderedAvailWidth: Float
        var latestViewportWidth: Float
        var liveScrollY: Float
        var lastLayoutMs: Double = 0.0
        var lastLayoutChangeTime: CFTimeInterval = 0.0
        var skipNextLayout: Bool = false
        var settleWork: DispatchWorkItem?
        var settleRequested: Bool = false
        var useSpringMorph: Bool = true
        var springsActive: Bool = false
        var lastSpringTime: CFTimeInterval = 0.0

        var isColFading: Bool { false }
    }

    weak var appState: AppState?
    let renderer: MetalWallRenderer?
    let mediaPipeline: MediaDecodePipeline?

    let canvasView: MetalCanvasView
    let textAtlas: WallGpuTextAtlas?
    let scrollView = WallScrollView(frame: .zero)
    let documentView = WallDocumentView(frame: .zero)
    let dropBorderLayer = CALayer()

    var displayLink: TroveDisplayLink?
    private weak var observedWindow: NSWindow?
    var needsRender = true
    var lastScrollY: Float = 0.0
    var lastScrollDirection: Float = 1.0 // +1 down, -1 up
    var lastScrollTime: CFTimeInterval = 0.0
    var scrollVelocity: Float = 0.0
    var scrollSignedVelocity: Float = 0.0
    var isScrollMomentumActive: Bool = false
    var isTrackpadScrollPhaseActive: Bool = false
    var hoveredIdx: UInt32?
    var hoveredSectionKey: String?

    // 120Hz smooth interaction interpolation (active-only maps: empty at steady state!)
    var lastAnimTime: CFTimeInterval = 0.0
    var displayLinkWasPaused: Bool = true
    var prevHoveredIdx: UInt32?
    var prevSelectedSnapshot: Set<UInt32> = []
    var prevSelectedCount: Int = 0
    var prevSelectedPrimary: UInt32?
    var hoverAnim: [UInt32: Float] = [:]
    var selectAnim: [UInt32: Float] = [:]
    var overlayChromeAlpha: Float = 1.0
    var wasOccludedByModalStage: Bool = false

    // Transitions & video skim state
    var liveCardWidth: Float = 216.0
    var workspaceColumns: UInt8 = 0
    var workspaceFocalAnchor: ZoomFocalAnchor?
    var smoothScrollTargetY: Float?
    var isProgrammaticScroll: Bool = false
    var zoomSession: ZoomSession? {
        didSet {
            if zoomSession == nil && oldValue != nil {
                modifierScrollZoomSettleWork?.cancel()
                modifierScrollZoomSettleWork = nil
                zoomRungBuildEpoch &+= 1
                zoomRungInFlightCols.removeAll(keepingCapacity: true)
                clearZoomResiduals()
                clearLiveZoomHudState()
                renderer?.releaseZoomCompositeTexture()
                zoomOldOverlayShapeRange = 0..<0
                zoomOldOverlayTextRange = 0..<0
                zoomNewOverlayShapeRange = 0..<0
                zoomNewOverlayTextRange = 0..<0
            }
        }
    }
    var zoomOldOverlayShapeRange: Range<Int> = 0..<0
    var zoomOldOverlayTextRange: Range<Int> = 0..<0
    var zoomNewOverlayShapeRange: Range<Int> = 0..<0
    var zoomNewOverlayTextRange: Range<Int> = 0..<0
    var zoomCardResiduals: [UInt32: ZoomCardResidual] = [:]
    var zoomScreenRectOverridesScratch: [UInt32: SIMD4<Float>] = [:]
    var zoomPrevScreenRectsScratch: [UInt32: SIMD4<Float>] = [:]
    var zoomCardAlphaScratch: [UInt32: Float] = [:]
    var zoomResidualSeenGen: UInt32 = 0
    var zoomResidualPruneScratch: [UInt32] = []
    var zoomResidualUnseenScratch: [UInt32] = []
    var zoomOverlayItemsScratch: [(rect: TroveCardRectV4, screenX: Float, screenY: Float, width: Float, height: Float, cardAlpha: Float)] = []
    var lastHudZoomNormSyncTime: CFTimeInterval = 0.0
    var pendingCommittedScrollY64: Double? = nil
    var modifierScrollZoomSettleWork: DispatchWorkItem?
    var zoomRungBuildEpoch: UInt64 = 0
    var zoomRungInFlightCols: Set<Int> = []
    let zoomRungQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.trove.wall.zoom.rungs"
        q.qualityOfService = .userInteractive
        q.maxConcurrentOperationCount = 3
        return q
    }()
    var resizeSession: ResizeSession? {
        didSet {
            if resizeSession == nil && oldValue != nil {
                oldValue?.settleWork?.cancel()
                workspaceColumns = 0
                if appState?.workbench.panelChangePending == true {
                    DispatchQueue.main.async { [weak appState] in appState?.finishWorkspacePanelChange() }
                }
                clearResizeSprings()
                renderedInLayoutPass = false
                if canvasView.metalLayer.presentsWithTransaction {
                    canvasView.metalLayer.presentsWithTransaction = false
                }
            }
        }
    }
    var animatedRects: [UInt32: SIMD4<Float>] = [:]
    var rectOverridesScratch: [UInt32: SIMD4<Float>] = [:]
    var resizeSprings: [UInt32: ResizeCardSpring] = [:]
    var resizeSpringAlphaScratch: [UInt32: Float] = [:]
    var resizeSpringSeenGen: UInt32 = 0
    var resizeSpringPruneKeysScratch: [UInt32] = []
    var resizeSpringUnseenKeysScratch: [UInt32] = []
    var renderedInLayoutPass: Bool = false
    var lastSyncLayoutRenderTime: CFTimeInterval = 0.0
    var skimCache: VideoSkimCache?
    var videoFilmstripCache: VideoFilmstripCache?
    var fontLiveWallCache: FontLiveWallCache?
    var hoveredSkim: (itemIdx: UInt32, progress: Float)?
    var hoveredAnimItemIdx: UInt32? = nil
    var lastAudioHoverRenderRequestTime: CFTimeInterval = 0.0
    var lastAudioHoverPlayingFlag: Bool = false
    var lastAudioHoverItemIdx: Int? = nil
    var cachedAccentLinear = SIMD4<Float>(0.0, 0.48, 1.0, 1.0)

    // Wave 2 public wiring hooks: HDR/EDR display mode, hover live playback, and interaction activity callback
    var hdrDisplayMode: WallHDRDisplayMode = .auto {
        didSet {
            if hdrDisplayMode != oldValue {
                updateDynamicRangeConfiguration()
                requestRender()
            }
        }
    }
    private(set) var isEDRActive: Bool = false
    private(set) var currentScreenEDRHeadroom: CGFloat = 1.0
    var enableHoverLivePlayback: Bool = true {
        didSet {
            skimCache?.setLivePlaybackEnabled(enableHoverLivePlayback)
        }
    }
    var onInteractionActivityChanged: ((Bool) -> Void)?
    private(set) var isInteractionActive: Bool = false
    private var interactionCooldownWork: DispatchWorkItem?

    // Smart zero-jump floating top/bottom headroom insets
    var floatingTopExtra: CGFloat = 0.0
    var floatingBottomExtra: CGFloat = 0.0
    var displayedTopExtra: CGFloat = 0.0
    var displayedBottomExtra: CGFloat = 0.0
    var lockTopDuringHeadroomAnim: Bool = false
    var lockBottomDuringHeadroomAnim: Bool = false

    #if TROVE_VERIFY
    var liveFrameTelemetryHook: ((_ dtMs: Double, _ isZooming: Bool, _ isResizing: Bool) -> Void)?
    var displayLinkPauseCountDuringSession: Int = 0
    var lastFrameTickTime: CFTimeInterval = 0.0
    var forceAsyncZoomRungPrebuild: Bool = false
    var suppressAutoDisplayLink: Bool = false
    #endif

    // Interaction state
    struct ItemPress {
        let origin: NSPoint
        let index: UInt32
        let selectionVersion: UInt64
        let deferredClick: NSEvent.ModifierFlags?
    }
    var itemPress: ItemPress?
    var marqueeStartContentPoint: NSPoint?
    var marqueeCurrentContentRect: CGRect?
    var marqueePreSelection: Set<UInt32> = []
    var marqueeLastAppliedSelection: Set<UInt32> = []
    var marqueeLastAppliedPrimary: UInt32?
    var batchDrag: AssetBatchDrag?

    // Caches per layout/render pass (bounded smooth-eviction LRU — zero 4096/8192 removeAll spikes!)
    var mainItemIdCache: [UInt32: String] = [:]
    var fontPathCache: [UInt32: String] = [:]
    var captionCache = BoundedWallTextCache(maxEntries: 4096)
    var cardMetaCache = BoundedWallCardMetaCache(maxEntries: 4096)
    var animatedProbeCache: [UInt32: Bool] = [:]
    var animatedProbeInFlight: Set<UInt32> = []
    var lastRenderedRev: UInt64 = UInt64.max
    var lastLayoutIdentity: ObjectIdentifier?
    var lastReportedViewportWidth: Float = 0.0
    var lastLayoutBoundsHeight: CGFloat = 0.0
    var pendingDecodeVisible: [DecodeRequest] = []
    var pendingDecodePrefetch: [DecodeRequest] = []
    var prefetchSeen = Set<UInt32>()
    var overlayItemsScratch: [(rect: TroveCardRectV4, screenX: Float, screenY: Float, width: Float, height: Float)] = []
    var missingCaptionIndicesScratch: [UInt32] = []
    var cardMetaCandidatesScratch: [UInt32] = []
    var missingCardMetaIndicesScratch: [UInt32] = []
    let reusableRenderPass: MTLRenderPassDescriptor = {
        let p = MTLRenderPassDescriptor()
        p.colorAttachments[0].loadAction = .clear
        p.colorAttachments[0].storeAction = .store
        return p
    }()
    var cachedReduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    var cachedIncreaseContrast: Bool = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast

    var lastFrameVisualAudit: FrameVisualAudit? {
        renderer?.lastFrameAudit
    }

    var activeLayout: TroveLayoutHandle? {
        if let rs = resizeSession {
            return rs.currentLayout
        }
        if let zs = zoomSession {
            return zs.layoutsByCols[zs.displayedCols] ?? zs.layoutsByCols.values.first ?? appState?.layoutHandle
        }
        return appState?.layoutHandle
    }

    var effectiveVisibleWidth: Float {
        let modelW = max(240.0, Float(bounds.width))
        if let lay = layer,
           let keys = lay.animationKeys(), !keys.isEmpty,
           let pres = lay.presentation(),
           pres.bounds.width > 20.0
        {
            return max(240.0, Float(pres.bounds.width))
        }
        return modelW
    }

    var hasActiveCABoundsAnimation: Bool {
        guard let lay = layer,
              let keys = lay.animationKeys(), !keys.isEmpty,
              let pres = lay.presentation()
        else { return false }
        return abs(Float(pres.bounds.width) - Float(bounds.width)) > 0.5
    }

    func clearZoomResiduals() {
        zoomCardResiduals.removeAll(keepingCapacity: true)
        zoomScreenRectOverridesScratch.removeAll(keepingCapacity: true)
        zoomPrevScreenRectsScratch.removeAll(keepingCapacity: true)
        zoomCardAlphaScratch.removeAll(keepingCapacity: true)
        zoomResidualPruneScratch.removeAll(keepingCapacity: true)
        zoomResidualUnseenScratch.removeAll(keepingCapacity: true)
        zoomOverlayItemsScratch.removeAll(keepingCapacity: true)
    }

    func clearResizeSprings() {
        resizeSprings.removeAll(keepingCapacity: true)
        resizeSpringAlphaScratch.removeAll(keepingCapacity: true)
        resizeSpringPruneKeysScratch.removeAll(keepingCapacity: true)
        resizeSpringUnseenKeysScratch.removeAll(keepingCapacity: true)
        if animatedRects.isEmpty {
            rectOverridesScratch.removeAll(keepingCapacity: true)
        }
    }

    func shiftResizeSpringsY(by deltaY: Float) {
        guard !resizeSprings.isEmpty else { return }
        var idx = resizeSprings.startIndex
        while idx != resizeSprings.endIndex {
            resizeSprings.values[idx].rect.y += deltaY
            resizeSprings.formIndex(after: &idx)
        }
    }

    var topContentInset: CGFloat = 58.0 {
        didSet {
            if abs(topContentInset - oldValue) > 0.5 {
                let oldTotalTop = oldValue + displayedTopExtra
                let newTotalTop = topContentInset + displayedTopExtra
                let wasAtTop = currentScrollY <= -Float(oldTotalTop) + 8.0
                applyScrollContentInsets(targetScrollY: wasAtTop ? nil : currentScrollY)
                if wasAtTop {
                    let target = -Float(newTotalTop)
                    if abs(topContentInset - oldValue) <= 2.0 {
                        smoothScrollTargetY = nil
                        setScrollY(target)
                    } else if appState?.displayOptions.enableAnimations == true && window != nil && bounds.width > 20 {
                        smoothScrollTargetY = target
                    } else {
                        smoothScrollTargetY = nil
                        setScrollY(target)
                    }
                } else {
                    smoothScrollTargetY = nil
                    clampScroll()
                }
                requestRender()
            }
        }
    }

    func applyScrollContentInsets(targetScrollY: Float?) {
        let topIns = topContentInset + displayedTopExtra
        let botIns = 72.0 + displayedBottomExtra
        isProgrammaticScroll = true
        scrollView.contentInsets = NSEdgeInsets(top: topIns, left: 0, bottom: botIns, right: 0)
        scrollView.scrollerInsets = NSEdgeInsets(top: topContentInset, left: 0, bottom: 16, right: 0)
        if let targetY = targetScrollY {
            let minY = -Float(topIns)
            let maxY = max(minY, Float(documentView.frame.height + botIns - bounds.height))
            let clamped = min(maxY, max(minY, targetY))
            scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: CGFloat(clamped)))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            lastScrollY = clamped
        }
        isProgrammaticScroll = false
    }

    func finalizeHeadroomInsetsImmediately() {
        let changed = abs(displayedTopExtra - floatingTopExtra) > 0.01
            || abs(displayedBottomExtra - floatingBottomExtra) > 0.01
            || lockTopDuringHeadroomAnim
            || lockBottomDuringHeadroomAnim
        guard changed else { return }
        let savedY = currentScrollY
        displayedTopExtra = floatingTopExtra
        displayedBottomExtra = floatingBottomExtra
        lockTopDuringHeadroomAnim = false
        lockBottomDuringHeadroomAnim = false
        applyScrollContentInsets(targetScrollY: savedY)
    }

    func setFloatingInsets(topExtra: CGFloat, bottomExtra: CGFloat) {
        let clampedTop = max(0.0, topExtra)
        let clampedBot = max(0.0, bottomExtra)
        let topChanged = abs(clampedTop - floatingTopExtra) > 0.5
        let botChanged = abs(clampedBot - floatingBottomExtra) > 0.5
        guard topChanged || botChanged else { return }

        let animate = (appState?.displayOptions.enableAnimations == true) && window != nil && bounds.width > 20.0
        let curY = currentScrollY
        let docH = Float(documentView.frame.height)
        let vh = Float(bounds.height)

        var instantInsetsChanged = false
        var instantTargetScrollY: Float = curY

        if topChanged {
            let oldMinY = -Float(topContentInset + displayedTopExtra)
            let newMinY = -Float(topContentInset + clampedTop)
            floatingTopExtra = clampedTop

            if curY > oldMinY + 6.0 && curY >= newMinY {
                displayedTopExtra = clampedTop
                lockTopDuringHeadroomAnim = false
                instantInsetsChanged = true
            } else if !animate {
                displayedTopExtra = clampedTop
                lockTopDuringHeadroomAnim = false
                instantInsetsChanged = true
                instantTargetScrollY = (curY <= oldMinY + 6.0) ? newMinY : max(newMinY, curY)
            } else {
                if curY > oldMinY + 6.0 && curY < newMinY {
                    let visibleExtra = max(clampedTop, min(displayedTopExtra, CGFloat(-curY) - topContentInset))
                    if abs(displayedTopExtra - visibleExtra) > 0.25 {
                        displayedTopExtra = visibleExtra
                        instantInsetsChanged = true
                    }
                }
                smoothScrollTargetY = nil
                lockTopDuringHeadroomAnim = true
            }
        }

        if botChanged {
            let effectiveMinY = -Float(topContentInset + displayedTopExtra)
            let oldMaxY = max(effectiveMinY, docH + Float(72.0 + displayedBottomExtra) - vh)
            let newMaxY = max(effectiveMinY, docH + Float(72.0 + clampedBot) - vh)
            floatingBottomExtra = clampedBot

            let isAtVeryBottom = docH > vh && curY >= oldMaxY - 6.0
            let isInExtraBottomHeadroom = curY > newMaxY

            if !isAtVeryBottom && !isInExtraBottomHeadroom {
                displayedBottomExtra = clampedBot
                lockBottomDuringHeadroomAnim = false
                instantInsetsChanged = true
            } else if !animate {
                displayedBottomExtra = clampedBot
                lockBottomDuringHeadroomAnim = false
                instantInsetsChanged = true
                if !topChanged || !lockTopDuringHeadroomAnim {
                    instantTargetScrollY = isAtVeryBottom ? newMaxY : min(newMaxY, curY)
                }
            } else {
                if !isAtVeryBottom && isInExtraBottomHeadroom {
                    let visibleBotExtra = max(clampedBot, min(displayedBottomExtra, CGFloat(curY + vh - docH) - 72.0))
                    if abs(displayedBottomExtra - visibleBotExtra) > 0.25 {
                        displayedBottomExtra = visibleBotExtra
                        instantInsetsChanged = true
                    }
                }
                smoothScrollTargetY = nil
                lockBottomDuringHeadroomAnim = true
            }
        }

        if instantInsetsChanged {
            applyScrollContentInsets(targetScrollY: instantTargetScrollY)
        }
        requestRender()
    }

    init(appState: AppState, pipeline: MediaDecodePipeline?) {
        self.appState = appState
        let resolvedDevice: MTLDevice?
        if let pipeline {
            self.mediaPipeline = pipeline
            self.renderer = MetalWallRenderer(device: pipeline.device)
            resolvedDevice = pipeline.device
        } else if let dev = TroveMetalCapabilities.sharedDevice {
            self.mediaPipeline = MediaDecodePipeline(device: dev)
            self.renderer = MetalWallRenderer(device: dev)
            resolvedDevice = dev
        } else {
            self.mediaPipeline = nil
            self.renderer = nil
            resolvedDevice = nil
        }
        self.canvasView = MetalCanvasView(frame: .zero, device: self.renderer?.device ?? resolvedDevice)
        if let dev = self.renderer?.device ?? resolvedDevice {
            self.textAtlas = WallGpuTextAtlas(device: dev)
            self.skimCache = VideoSkimCache(device: dev)
        } else {
            self.textAtlas = nil
        }
        self.liveCardWidth = appState.cardWidth
        self.hdrDisplayMode = appState.displayOptions.hdrDisplayMode

        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layerContentsRedrawPolicy = .never
        canvasView.metalLayer.device = self.renderer?.device ?? resolvedDevice
        self.skimCache?.setOnFrameReady { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.requestRender()
            }
        }

        addSubview(canvasView)

        scrollView.hostView = self
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: topContentInset + displayedTopExtra, left: 0, bottom: 72.0 + displayedBottomExtra, right: 0)
        scrollView.verticalScroller = WallVerticalScroller()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.scrollerInsets = NSEdgeInsets(top: topContentInset, left: 0, bottom: 16, right: 0)
        // [P2-04] Suppress AppKit outer focus ring on Metal wall scroll/canvas hierarchy (cards own their own focus ring).
        scrollView.focusRingType = .none
        scrollView.contentView.focusRingType = .none
        documentView.focusRingType = .none
        canvasView.focusRingType = .none

        documentView.hostView = self
        scrollView.documentView = documentView
        addSubview(scrollView)

        dropBorderLayer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
        dropBorderLayer.borderWidth = 3.0
        dropBorderLayer.cornerRadius = 14.0
        dropBorderLayer.isHidden = true
        layer?.addSublayer(dropBorderLayer)

        registerForDraggedTypes([.fileURL])

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSystemColorsChanged(_:)),
            name: NSColor.systemColorsDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppOrWindowResigned(_:)),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowOrAppActivated(_:)),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleStopWallHoverMedia(_:)),
            name: .troveStopWallHoverMedia,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleAccessibilityDisplayOptionsChanged(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )

        AudioHoverPreviewController.shared.addVisualStateListener(id: ObjectIdentifier(self)) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let vis = AudioHoverPreviewController.shared.visualState
                let now = CACurrentMediaTime()
                let stateChanged = (vis?.itemIdx != self.lastAudioHoverItemIdx)
                    || ((vis?.isPlaying ?? false) != self.lastAudioHoverPlayingFlag)
                    || (vis == nil)
                self.lastAudioHoverItemIdx = vis?.itemIdx
                self.lastAudioHoverPlayingFlag = vis?.isPlaying ?? false
                // Immediate render on start/stop/card-change; throttled ~30Hz during steady playback (0% GPU at rest).
                if stateChanged || (now - self.lastAudioHoverRenderRequestTime) >= 0.032 {
                    self.lastAudioHoverRenderRequestTime = now
                    self.requestRender()
                }
            }
        }

        mediaPipeline?.setOnReady { [weak self] in
            guard let self else { return }
            self.requestRender()
        }

        syncAppearanceColors()
        updateDynamicRangeConfiguration()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        interactionCooldownWork?.cancel()
        modifierScrollZoomSettleWork?.cancel()
        zoomRungQueue.cancelAllOperations()
        teardownDisplayLink()
        renderer?.drainInFlightFrames()
        resizeSession?.settleWork?.cancel()
        videoFilmstripCache?.releaseAll()
        videoFilmstripCache = nil
        fontLiveWallCache?.releaseAll()
        fontLiveWallCache = nil
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        let listenerId = ObjectIdentifier(self)
        Task { @MainActor in
            AudioHoverPreviewController.shared.removeVisualStateListener(id: listenerId)
        }
    }

    @objc private func handleAccessibilityDisplayOptionsChanged(_ note: Notification) {
        cachedReduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        cachedIncreaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        requestRender()
    }

    /// True when Lightbox, Compare, or Survey completely covers the Metal wall canvas.
    var isOccludedByModalStage: Bool {
        guard let st = appState else { return false }
        return st.lightboxItemIdx != nil
            || st.compareItemIndices != nil
            || st.surveyItemIndices != nil
    }

    /// True when any live hover stream (video skim, animated image, or audio hover) needs suspension.
    var hasActiveHoverStreams: Bool {
        hoveredSkim != nil
            || hoveredAnimItemIdx != nil
            || AudioHoverPreviewController.shared.visualState != nil
            || (skimCache?.hasActiveHoverWork ?? false)
    }

    func snapInFlightAnimationsForOcclusion() {
        hoverAnim.removeAll(keepingCapacity: true)
        prevHoveredIdx = hoveredIdx
        selectAnim.removeAll(keepingCapacity: true)
        if let st = appState {
            prevSelectedSnapshot = st.selectedItemIndices
            prevSelectedCount = st.selectedItemIndices.count
            prevSelectedPrimary = st.primarySelectedIndex
        }
        if let targetY = smoothScrollTargetY {
            smoothScrollTargetY = nil
            setScrollY(targetY, resetVelocity: true)
        }
        finalizeHeadroomInsetsImmediately()
        animatedRects.removeAll(keepingCapacity: true)
        rectOverridesScratch.removeAll(keepingCapacity: true)
    }

    func syncModalOcclusionState() {
        let occluded = isOccludedByModalStage
        if occluded {
            if !wasOccludedByModalStage {
                wasOccludedByModalStage = true
                endInteraction()
                if hasActiveHoverStreams {
                    suspendWallHoverStreams(fadeOutAudio: false, resumePausedAmbientAudio: false)
                }
                snapInFlightAnimationsForOcclusion()
            }
            needsRender = false
            if let dl = displayLink, !dl.isPaused {
                dl.isPaused = true
                displayLinkWasPaused = true
            }
        } else if wasOccludedByModalStage {
            wasOccludedByModalStage = false
            requestRender()
        }
    }

    func matchesRenderedSelection(_ selection: Set<UInt32>, primary: UInt32?) -> Bool {
        prevSelectedCount == selection.count
            && prevSelectedPrimary == primary
            && prevSelectedSnapshot == selection
    }

    /// True ONLY when the wall window is active/key and no modal inspection overlay or QuickLook panel covers the wall.
    var isWallHoverEligible: Bool {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return false }
        guard let win = window, win.isKeyWindow, NSApp.isActive else { return false }
        if let st = appState {
            if st.lightboxItemIdx != nil
                || st.compareItemIndices != nil
                || st.surveyItemIndices != nil
                || st.contactPeekTarget != nil
                || st.showQuickJump
                || st.activeBatchSheet != nil
            {
                return false
            }
        }
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared()?.isVisible == true {
            return false
        }
        return true
    }

    /// Lazily instantiates the bounded `<= 64 MiB` 5-frame Video Filmstrip cache strictly while Filmstrip mode is active.
    /// Zero VRAM allocated in all other lenses / display modes.
    func ensureVideoFilmstripCache() -> VideoFilmstripCache? {
        if let existing = videoFilmstripCache {
            return existing
        }
        guard let dev = renderer?.device ?? mediaPipeline?.device else { return nil }
        let cache = VideoFilmstripCache(device: dev)
        cache.setOnTextureReady { [weak self] in
            Task { @MainActor in
                self?.requestRender()
            }
        }
        videoFilmstripCache = cache
        return cache
    }

    /// Releases all Video Filmstrip Metal textures back to `0 B` VRAM immediately on leaving Filmstrip mode.
    func releaseVideoFilmstripCache() {
        videoFilmstripCache?.setOnTextureReady(nil)
        videoFilmstripCache?.releaseAll()
        videoFilmstripCache = nil
    }

    /// P0-7 unified lifecycle guard: immediately stops active wall hover audio, live hover video, and animated hover streams
    /// on focus loss, scroll, zoom, drag, modal overlays, library switches, or view teardown.
    func suspendWallHoverStreams(fadeOutAudio: Bool = false, resumePausedAmbientAudio: Bool? = nil) {
        let shouldResumeAmbient: Bool = {
            if let explicit = resumePausedAmbientAudio { return explicit }
            if PrivacyVaultController.shared.isPrivacyShieldActive { return false }
            if let st = appState, st.lightboxItemIdx != nil || st.compareItemIndices != nil { return false }
            return true
        }()
        let hadVisualHover = (hoveredSkim != nil || hoveredAnimItemIdx != nil)
        hoveredSkim = nil
        hoveredAnimItemIdx = nil
        skimCache?.updateHoverAudioPolicy(
            lensAudioEnabled: false,
            optionKeyDown: false,
            volume: 0.0,
            canPlay: false,
            resumePausedAmbientAudio: shouldResumeAmbient
        )
        skimCache?.stopLiveVideoHover(resumePausedAmbientAudio: shouldResumeAmbient)
        skimCache?.stopAnimatedImageHover()
        if fadeOutAudio {
            AudioHoverPreviewController.shared.cancelHover(fadeOut: true)
        } else {
            AudioHoverPreviewController.shared.stopImmediately()
        }
        if hadVisualHover {
            requestRender()
        }
    }

    @objc private func handleStopWallHoverMedia(_ note: Notification) {
        hoveredIdx = nil
        _ = updateHoveredSection(nil)
        suspendWallHoverStreams(fadeOutAudio: false, resumePausedAmbientAudio: false)
        requestRender()
    }

    @objc private func handleAppOrWindowResigned(_ note: Notification) {
        hoveredIdx = nil
        _ = updateHoveredSection(nil)
        if hasActiveHoverStreams {
            suspendWallHoverStreams(fadeOutAudio: false)
        }
        requestRender()
    }

    @objc private func handleWindowOrAppActivated(_ note: Notification) {
        requestRender()
    }

    /// Lazily instantiates the viewport-scoped Display P3 live font tryout cache (<= 32 MiB)
    /// strictly while `.fontTryoutWall` is active. Zero VRAM allocated in all other lenses.
    func ensureFontLiveWallCache() -> FontLiveWallCache? {
        if let existing = fontLiveWallCache {
            return existing
        }
        guard let dev = renderer?.device ?? mediaPipeline?.device else { return nil }
        let cache = FontLiveWallCache(device: dev) { [weak self] in
            self?.requestRender()
        }
        fontLiveWallCache = cache
        return cache
    }

    /// Releases all live font tryout Metal textures back to 0 B VRAM immediately on leaving `.fontTryoutWall`.
    func releaseFontLiveWallCache() {
        fontLiveWallCache?.onTextureReady = nil
        fontLiveWallCache?.releaseAll()
        fontLiveWallCache = nil
        fontPathCache.removeAll(keepingCapacity: false)
    }

    /// Explicitly breaks the `CADisplayLink -> self` retain cycle and tears down observers/caches
    /// when dismantled from SwiftUI (e.g. switching Masonry <-> List / People / Moodboard).
    func teardownForRemoval() {
        endInteraction()
        teardownDisplayLink()
        renderer?.drainInFlightFrames()
        resizeSession?.settleWork?.cancel()
        resizeSession = nil
        zoomSession = nil
        zoomRungQueue.cancelAllOperations()
        updateHoveredSection(nil)
        suspendWallHoverStreams(fadeOutAudio: false, resumePausedAmbientAudio: false)
        AudioHoverPreviewController.shared.removeVisualStateListener(id: ObjectIdentifier(self))
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        observedWindow = nil
        mediaPipeline?.setOnReady(nil)
        mediaPipeline?.setInteractionActive(false)
        skimCache?.setOnFrameReady(nil)
        skimCache?.clear(resumePausedAmbientAudio: false)
        releaseVideoFilmstripCache()
        releaseFontLiveWallCache()
        batchDrag = nil
        QuickLookPresenter.shared.detachIfOwner(self)
        unregisterMacroTerrainSnapshot()
    }

    func syncNativeVerticalScrollerSuppression(terrainRailActive: Bool) {
        if let scroller = scrollView.verticalScroller as? WallVerticalScroller {
            scroller.isSuppressedByTerrainRail = terrainRailActive
        }
    }

    static func screenEDRHeadroom(for screen: NSScreen?) -> (current: CGFloat, potential: CGFloat) {
        guard let s = screen ?? NSScreen.main else { return (1.0, 1.0) }
        return (
            max(1.0, s.maximumExtendedDynamicRangeColorComponentValue),
            max(1.0, s.maximumPotentialExtendedDynamicRangeColorComponentValue)
        )
    }

    var screenMaxEDRHeadroom: CGFloat {
        let h = Self.screenEDRHeadroom(for: window?.screen ?? NSScreen.main)
        return max(h.current, h.potential)
    }

    func updateDynamicRangeConfiguration() {
        let screen = window?.screen ?? NSScreen.main
        let headroom = Self.screenEDRHeadroom(for: screen)
        currentScreenEDRHeadroom = max(1.0, headroom.current)

        let screenSupportsEDR = max(headroom.current, headroom.potential) > 1.05
        let wantEDR: Bool
        switch hdrDisplayMode {
        case .sdrReference:
            wantEDR = false
        case .auto:
            wantEDR = screenSupportsEDR
        case .edr:
            wantEDR = true
        }

        let ml = canvasView.metalLayer
        let targetPixelFormat: MTLPixelFormat = wantEDR ? .rgba16Float : .bgra8Unorm_srgb
        let needsSwitch = (wantEDR != isEDRActive)
            || (ml.pixelFormat != targetPixelFormat)
            || (renderer?.isHDRPipelineActive != wantEDR)

        guard needsSwitch else {
            mediaPipeline?.setHDRDecodeEnabled(isEDRActive)
            return
        }

        // Drain all in-flight command buffers BEFORE mutating `CAMetalLayer.pixelFormat` or PSO bundle
        // so no active render encoder mismatches the live drawable format.
        renderer?.drainInFlightFrames()

        let effectiveMode: WallHDRDisplayMode
        if wantEDR {
            if let rend = renderer {
                effectiveMode = rend.setHDRMode(true) ? hdrDisplayMode : .sdrReference
            } else {
                effectiveMode = hdrDisplayMode
            }
        } else {
            _ = renderer?.setHDRMode(false)
            effectiveMode = .sdrReference
        }

        let res = canvasView.configureDynamicRange(mode: effectiveMode, screen: screen)
        isEDRActive = res.isEDR
        currentScreenEDRHeadroom = res.headroom
        if !res.isEDR {
            _ = renderer?.setHDRMode(false)
        }
        mediaPipeline?.setHDRDecodeEnabled(isEDRActive)
    }

    /// Dynamically toggles `CAMetalLayer`, `MetalWallRenderer`, and `MediaDecodePipeline` between
    /// SDR Display P3 (`.bgra8Unorm_srgb`) and 16-bit float EDR/HDR (`extendedLinearDisplayP3`, `.rgba16Float`).
    /// Bridges boolean HDR toggles (`enabled == true` -> `.auto` gated by `screenSupportsEDR`, `false` -> `.sdrReference`)
    /// onto `hdrDisplayMode`. Safe to invoke offscreen or without an attached window.
    func syncHDRMode(enabled: Bool? = nil) {
        if let enabled {
            let nextMode: WallHDRDisplayMode = enabled ? .auto : .sdrReference
            if hdrDisplayMode != nextMode {
                hdrDisplayMode = nextMode
                return
            }
        } else if let st = appState {
            let nextMode = st.displayOptions.hdrDisplayMode
            if hdrDisplayMode != nextMode {
                hdrDisplayMode = nextMode
                return
            }
        }
        updateDynamicRangeConfiguration()
        requestRender()
    }

    func notifyInteractionActivity(_ active: Bool) {
        if active {
            interactionCooldownWork?.cancel()
            interactionCooldownWork = nil
            guard !isInteractionActive else { return }
            AudioHoverPreviewController.shared.stopImmediately()
            isInteractionActive = true
            mediaPipeline?.setInteractionActive(true)
            skimCache?.setInteractionActive(true)
            onInteractionActivityChanged?(true)
        } else if isInteractionActive && interactionCooldownWork == nil {
            // Only new input should restart the cooldown. Texture uploads and
            // hover animations can keep the display link running indefinitely.
            let wi = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.interactionCooldownWork = nil
                if self.zoomSession == nil && self.resizeSession == nil && self.scrollVelocity < 60.0 {
                    self.endInteraction()
                }
            }
            interactionCooldownWork = wi
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: wi)
        }
    }

    private func endInteraction() {
        interactionCooldownWork?.cancel()
        interactionCooldownWork = nil
        guard isInteractionActive else { return }
        isInteractionActive = false
        mediaPipeline?.setInteractionActive(false)
        skimCache?.setInteractionActive(false)
        onInteractionActivityChanged?(false)
    }

    @objc private func handleScreenParametersChanged(_ note: Notification) {
        updateDynamicRangeConfiguration()
        updateDrawableSize()
        requestRender()
    }

    func teardownDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkWasPaused = true
        #if TROVE_VERIFY
        lastFrameTickTime = 0.0
        #endif
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let oldWin = observedWindow, oldWin !== window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: oldWin)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: oldWin)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: oldWin)
            observedWindow = nil
        }
        if let win = window {
            if observedWindow !== win {
                NotificationCenter.default.addObserver(
                    self,
                    selector: #selector(handleWindowDidChangeScreen(_:)),
                    name: NSWindow.didChangeScreenNotification,
                    object: win
                )
                NotificationCenter.default.addObserver(
                    self,
                    selector: #selector(handleAppOrWindowResigned(_:)),
                    name: NSWindow.didResignKeyNotification,
                    object: win
                )
                NotificationCenter.default.addObserver(
                    self,
                    selector: #selector(handleWindowOrAppActivated(_:)),
                    name: NSWindow.didBecomeKeyNotification,
                    object: win
                )
                observedWindow = win
            }
            rebuildDisplayLink()
            updateDynamicRangeConfiguration()
            syncSubViewFramesAndDrawable()
            syncAppearanceColors()
            requestRender()
        } else {
            // CRITICAL: invalidate CADisplayLink and stop all hover streams/resize/zoom on detach
            // so target-retaining link never leaks `self` and no ghost audio/video survives detach.
            suspendWallHoverStreams(fadeOutAudio: false)
            resizeSession?.settleWork?.cancel()
            resizeSession = nil
            zoomSession = nil
            if canvasView.metalLayer.presentsWithTransaction {
                canvasView.metalLayer.presentsWithTransaction = false
            }
            teardownDisplayLink()
        }
    }

    @objc private func handleWindowDidChangeScreen(_ note: Notification) {
        if let dl = displayLink {
            dl.updateDisplay(for: self)
        } else {
            setupDisplayLinkIfNeeded()
        }
        updateDynamicRangeConfiguration()
        updateDrawableSize()
        requestRender()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        requestRender()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncAppearanceColors()
        requestRender()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncSubViewFramesAndDrawable()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        // Wait for the enclosing split-view layout to unwind before publishing its width.
        if let settle = resizeSession?.settleWork {
            DispatchQueue.main.async(execute: settle)
        }
    }

    var stableCanvasBackingWidth: CGFloat {
        let winW = window?.contentView?.bounds.width ?? bounds.width
        let raw = max(240.0, max(bounds.width, winW))
        return ceil(raw / 64.0) * 64.0
    }

    func syncSubViewFramesAndDrawable() {
        if !clipsToBounds { clipsToBounds = true }
        if let lay = layer, !lay.masksToBounds { lay.masksToBounds = true }
        let targetCanvasFrame = CGRect(x: 0.0, y: 0.0, width: stableCanvasBackingWidth, height: bounds.height)
        let targetDropFrame = bounds.insetBy(dx: 8, dy: 8)
        if canvasView.frame != targetCanvasFrame || dropBorderLayer.frame != targetDropFrame {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if canvasView.frame != targetCanvasFrame {
                canvasView.frame = targetCanvasFrame
            }
            if dropBorderLayer.frame != targetDropFrame {
                dropBorderLayer.frame = targetDropFrame
            }
            CATransaction.commit()
        }
        updateDrawableSize()
        if scrollView.frame != bounds {
            let prevProg = isProgrammaticScroll
            isProgrammaticScroll = true
            scrollView.frame = bounds
            isProgrammaticScroll = prevProg
        }
    }

    private func rebuildDisplayLink() {
        teardownDisplayLink()
        setupDisplayLinkIfNeeded()
    }

    func setupDisplayLinkIfNeeded() {
        guard displayLink == nil, window != nil else { return }
        displayLink = TroveDisplayLink(view: self, paused: false) { [weak self] in
            self?.onDisplayLinkTick()
        }
    }

    func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        if canvasView.metalLayer.device == nil {
            canvasView.metalLayer.device = renderer?.device ?? TroveMetalCapabilities.sharedDevice
        }
        if canvasView.metalLayer.maximumDrawableCount != 3 {
            canvasView.metalLayer.maximumDrawableCount = 3
        }
        let targetSize = (canvasView.bounds.width >= 2.0 && canvasView.bounds.height >= 2.0)
            ? canvasView.bounds.size
            : CGSize(width: stableCanvasBackingWidth, height: bounds.height)
        let nextW = max(1.0, targetSize.width * scale)
        let nextH = max(1.0, targetSize.height * scale)
        let curSize = canvasView.metalLayer.drawableSize
        if abs(curSize.width - nextW) > 1.0 || abs(curSize.height - nextH) > 1.0 || canvasView.metalLayer.contentsScale != scale {
            canvasView.metalLayer.contentsScale = scale
            canvasView.metalLayer.drawableSize = CGSize(width: nextW, height: nextH)
        }
    }

    var isDarkAppearance: Bool {
        let match = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        return match == .darkAqua
    }

    @objc private func handleSystemColorsChanged(_ note: Notification) {
        syncAppearanceColors()
        requestRender()
    }

    func syncAppearanceColors() {
        canvasView.metalLayer.backgroundColor = nil
        dropBorderLayer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
        var resolvedAccent = NSColor.systemBlue
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedAccent = NSColor.controlAccentColor
        }
        cachedAccentLinear = MetalWallRenderer.accentLinearVector(from: resolvedAccent)
    }

    func requestRender() {
        if isOccludedByModalStage {
            syncModalOcclusionState()
            return
        }
        if wasOccludedByModalStage {
            wasOccludedByModalStage = false
        }
        needsRender = true
        #if TROVE_VERIFY
        if suppressAutoDisplayLink {
            return
        }
        #endif
        if displayLink == nil && window != nil {
            setupDisplayLinkIfNeeded()
        }
        if let dl = displayLink, dl.isPaused {
            displayLinkWasPaused = true
            dl.isPaused = false
        }
    }

    /// Immediately freezes Metal rendering when leaving an asset-wall scope for a non-wall view
    /// (`.people` / `.moodboards`) so the 120Hz CADisplayLink cannot present a stale or
    /// intermediate drawable before SwiftUI dismantles this host view.
    func pauseForScopeExit() {
        endInteraction()
        needsRender = false
        smoothScrollTargetY = nil
        zoomSession = nil
        resizeSession?.settleWork?.cancel()
        resizeSession = nil
        if let dl = displayLink, !dl.isPaused {
            dl.isPaused = true
            displayLinkWasPaused = true
        }
        suspendWallHoverStreams(fadeOutAudio: false)
    }

    func syncLayoutAndDocument(anchor: (itemIdx: UInt32, offsetY: Float)?) {
        let curId = appState?.layoutHandle.map(ObjectIdentifier.init)
        if curId != lastLayoutIdentity {
            let wasNilLayout = (lastLayoutIdentity == nil)
            lastLayoutIdentity = curId
            zoomSession = nil
            resizeSession?.settleWork?.cancel()
            resizeSession = nil
            smoothScrollTargetY = nil
            syncSubViewFramesAndDrawable()
            if bounds.width > 20.0 {
                lastReportedViewportWidth = Float(bounds.width)
            }
            if let cw = appState?.cardWidth {
                liveCardWidth = cw
            }
            syncDocumentSize()
            let topMinY = -Double(topContentInset + displayedTopExtra)
            if let anchor, let lay = activeLayout, let r = lay.rectV4(for: anchor.itemIdx) {
                let targetY = max(topMinY, r.y + Double(anchor.offsetY))
                setScrollY64(targetY)
            } else if wasNilLayout {
                setScrollY64(topMinY)
            } else {
                clampScroll()
            }
        }
        if let rev = appState?.libHandle?.rev, rev != lastRenderedRev {
            lastRenderedRev = rev
            mainItemIdCache.removeAll(keepingCapacity: true)
            fontPathCache.removeAll(keepingCapacity: true)
            captionCache.removeAll(keepingCapacity: true)
            cardMetaCache.resetIfNeeded(rev: rev)
            animatedProbeCache.removeAll(keepingCapacity: true)
            animatedProbeInFlight.removeAll(keepingCapacity: true)
            if let lib = appState?.libHandle {
                mediaPipeline?.rebindDelta(lib: lib)
            }
        }
        requestRender()
    }

    func resetForLibraryChange() {
        workspaceColumns = 0
        workspaceFocalAnchor = nil
        hoveredIdx = nil
        prevHoveredIdx = nil
        updateHoveredSection(nil)
        hoveredSkim = nil
        hoveredAnimItemIdx = nil
        itemPress = nil
        batchDrag = nil
        marqueeStartContentPoint = nil
        marqueeCurrentContentRect = nil
        marqueeLastAppliedSelection.removeAll(keepingCapacity: true)
        marqueeLastAppliedPrimary = nil
        hoverAnim.removeAll(keepingCapacity: true)
        selectAnim.removeAll(keepingCapacity: true)
        prevSelectedSnapshot.removeAll(keepingCapacity: true)
        prevSelectedCount = 0
        prevSelectedPrimary = nil
        animatedRects.removeAll(keepingCapacity: true)
        rectOverridesScratch.removeAll(keepingCapacity: true)
        clearResizeSprings()
        overlayChromeAlpha = 1.0
        lockTopDuringHeadroomAnim = false
        lockBottomDuringHeadroomAnim = false
        zoomSession = nil
        resizeSession?.settleWork?.cancel()
        resizeSession = nil
        smoothScrollTargetY = nil
        syncSubViewFramesAndDrawable()
        mainItemIdCache.removeAll(keepingCapacity: true)
        captionCache.removeAll(keepingCapacity: true)
        cardMetaCache.clear()
        animatedProbeCache.removeAll(keepingCapacity: true)
        animatedProbeInFlight.removeAll(keepingCapacity: true)
        lastRenderedRev = UInt64.max
        suspendWallHoverStreams(fadeOutAudio: false)
        skimCache?.clear()
        releaseVideoFilmstripCache()
        releaseFontLiveWallCache()
        renderer?.beginOverlayChromeCollection()
        renderer?.resetFadeBackTracker()
        mediaPipeline?.clear(includeL0: false)
        setScrollY(-Float(topContentInset + displayedTopExtra))
        syncDocumentSize()
        requestRender()
    }

    func scrollToTop(animated: Bool = false) {
        let targetY = -Float(topContentInset + displayedTopExtra)
        scrollToY(targetY, smooth: animated)
    }

    func scrollToY(_ targetY: Float, smooth: Bool) {
        // The clip view can still be at the pre-resize position. Don't start
        // a second animation from that position while the panel is moving.
        if resizeSession != nil {
            smoothScrollTargetY = nil
            setScrollY(targetY)
            return
        }
        let minY = -Float(scrollView.contentInsets.top)
        let maxY = max(minY, Float(documentView.frame.height + scrollView.contentInsets.bottom - bounds.height))
        let clamped = min(maxY, max(minY, targetY))
        if smooth && !isOccludedByModalStage && appState?.displayOptions.enableAnimations == true && !cachedReduceMotion && window != nil && bounds.width > 20.0 {
            if abs(clamped - currentScrollY) <= 0.5 {
                smoothScrollTargetY = nil
                setScrollY(clamped, resetVelocity: false)
            } else {
                smoothScrollTargetY = clamped
                requestRender()
            }
        } else {
            smoothScrollTargetY = nil
            setScrollY(clamped)
        }
    }

    @discardableResult
    func updateHoveredSection(_ nextKey: String?) -> Bool {
        guard hoveredSectionKey != nextKey else { return false }
        let wasHovering = (hoveredSectionKey != nil)
        hoveredSectionKey = nextKey
        let isHovering = (nextKey != nil)
        if isHovering && !wasHovering {
            NSCursor.pointingHand.set()
        } else if !isHovering && wasHovering {
            NSCursor.arrow.set()
        }
        return true
    }

    func captureScrollAnchor() -> (itemIdx: UInt32, offsetY: Float)? {
        guard let lay = activeLayout else { return nil }
        let sy64 = resizeSession.map { Double($0.liveScrollY) } ?? currentScrollY64
        let targetY = sy64 + Double(topContentInset + displayedTopExtra)
        var bestIdx: UInt32?
        var bestY: Double = Double.greatestFiniteMagnitude
        lay.forEachVisibleRectV4(minY: targetY - 40.0, maxY: targetY + 400.0) { _, r in
            if r.y + Double(r.h) >= targetY && r.y < bestY {
                bestY = r.y
                bestIdx = r.item_idx
            }
        }
        guard let idx = bestIdx else { return nil }
        return (idx, Float(sy64 - bestY))
    }

    var currentScrollY64: Double {
        Double(scrollView.contentView.bounds.origin.y)
    }

    var currentScrollY: Float {
        Float(currentScrollY64)
    }

    func setScrollY64(_ y: Double, resetVelocity: Bool = true) {
        if resizeSession != nil { syncDocumentSize() }
        let minY = -Double(scrollView.contentInsets.top)
        let maxY = max(minY, Double(documentView.frame.height + scrollView.contentInsets.bottom - bounds.height))
        let clamped = min(maxY, max(minY, y))
        isProgrammaticScroll = true
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: CGFloat(clamped)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        isProgrammaticScroll = false
        lastScrollY = Float(clamped)
        // Programmatic jumps bypass scrollBoundsDidChange. The final resize
        // commit must use the new absolute position, including a jump to top.
        if let session = resizeSession { updateResizeScroll(session, to: lastScrollY) }
        if resetVelocity {
            scrollVelocity = 0.0
            lastScrollTime = CACurrentMediaTime()
        }
        requestRender()
    }

    func scrollYBounds64(forContentHeight64 contentH64: Double) -> (minY: Double, maxY: Double) {
        let topIns = Double(topContentInset + displayedTopExtra)
        let botIns = Double(72.0 + displayedBottomExtra)
        let minY = -topIns
        let docH = max(max(1.0, Double(bounds.height - topContentInset)), contentH64)
        let maxY = max(minY, docH + botIns - Double(bounds.height))
        return (minY, maxY)
    }

    func scrollYBounds(forContentHeight contentH: Float) -> (minY: Float, maxY: Float) {
        let b = scrollYBounds64(forContentHeight64: Double(contentH))
        return (Float(b.minY), Float(b.maxY))
    }

    func setScrollY(_ y: Float, resetVelocity: Bool = true) {
        setScrollY64(Double(y), resetVelocity: resetVelocity)
    }

    func clampScroll() {
        let minY = -Double(scrollView.contentInsets.top)
        let maxY = max(minY, Double(documentView.frame.height + scrollView.contentInsets.bottom - bounds.height))
        let cur = currentScrollY64
        if cur < minY || cur > maxY {
            setScrollY64(min(maxY, max(minY, cur)))
        }
    }

    func syncDocumentSize(forContentHeight contentH: Float? = nil, viewportWidth: CGFloat? = nil) {
        let totalH: CGFloat = contentH.map { CGFloat($0) } ?? CGFloat(activeLayout?.totalHeight64 ?? 0.0)
        let targetH = max(max(1.0, bounds.height - topContentInset), totalH)
        let targetW = max(200.0, viewportWidth ?? bounds.width)
        if abs(documentView.frame.height - targetH) > 0.5 || abs(documentView.frame.width - targetW) > 0.5 {
            let prevProg = isProgrammaticScroll
            isProgrammaticScroll = true
            documentView.frame = NSRect(x: 0, y: 0, width: targetW, height: targetH)
            isProgrammaticScroll = prevProg
        }
    }

    func handleScrollWheelEvent(_ event: NSEvent) -> Bool {
        let p = event.phase
        let m = event.momentumPhase
        let absDY = abs(event.scrollingDeltaY)

        // 1. User released `⌘/⌥` key before lifting fingers during `⌘+scroll` zoom:
        //    immediately start the gentle WYSIWYG settle spring onto `displayedCols` and swallow
        //    the trailing transition scroll so the wall neither scrolls underneath zoom nor teleports 400ms later!
        if var zs = zoomSession, zs.source == .scrollWheel, zs.springTargetLogCols == nil {
            modifierScrollZoomSettleWork?.cancel()
            modifierScrollZoomSettleWork = nil
            let snapCols = Self.resolveReleaseSnapCols(for: zs)
            let snapLog = logf(Float(max(1, snapCols)))
            let shouldAnimate = (appState?.displayOptions.enableAnimations == true) && !cachedReduceMotion
            if !shouldAnimate || (abs(snapLog - zs.renderedLogCols) < 0.0005 && zs.handoffFromCols == nil) {
                commitZoomSession(cols: snapCols, session: zs)
            } else {
                zs.rawTargetLogCols = snapLog
                zs.targetLogCols = snapLog
                zs.springTargetLogCols = snapLog
                zs.logVelocity = Self.clampedZoomReleaseVelocity(
                    rawVel: zs.logVelocity,
                    renderedLogCols: zs.renderedLogCols,
                    snapLog: snapLog
                )
                zs.lastMorphRungChangeTime = 0.0
                if let st = appState {
                    scheduleZoomRungPrebuild(in: &zs, st: st, priorityCols: [snapCols])
                }
                zoomSession = zs
                syncLiveZoomHudState(for: zs)
            }
            requestRender()
            return true
        }

        // 2. While a zoom release spring is smoothly settling (`springTargetLogCols != nil`):
        //    ignore trackpad momentum tails and tiny post-lift finger jitter (preventing 1-frame hard cuts!).
        //    Only commit early on a deliberate new vertical scroll, strictly keeping `displayedCols`.
        if let zs = zoomSession, zs.springTargetLogCols != nil {
            if m != [] || absDY <= 1.5 {
                return true
            }
            let snapCols = min(zs.maxCols, max(zs.minCols, zs.displayedCols))
            commitZoomSession(cols: snapCols, session: zs)
        }

        if absDY > 0.2 || p == .began {
            smoothScrollTargetY = nil
            finalizeHeadroomInsetsImmediately()
        }
        if p == .began || p == .changed {
            isTrackpadScrollPhaseActive = true
        } else if p == .ended || p == .cancelled {
            isTrackpadScrollPhaseActive = false
        }
        if m == .began || m == .changed {
            isScrollMomentumActive = true
        } else if m == .ended || m == .cancelled || (p == .ended && m == []) {
            isScrollMomentumActive = false
            scrollVelocity *= 0.25
            scrollSignedVelocity *= 0.25
        }
        scheduleTerrainScrollSettlePublish()
        return false
    }

    private func updateResizeScroll(_ session: ResizeSession, to y: Float) {
        var rs = session
        let limits = scrollYBounds(forContentHeight: rs.currentLayout.totalHeight)
        rs.liveScrollY = min(limits.maxY, max(limits.minY, y))
        rs.pinnedToTop = rs.liveScrollY <= -Float(topContentInset + displayedTopExtra) + 6.0
        rs.focalAnchor = rs.pinnedToTop ? nil : captureViewportFocalAnchor(
            layout: rs.currentLayout, scrollY: rs.liveScrollY, preferSelected: false, extraOffsetX: 0.0
        )
        let delta = rs.liveScrollY - session.liveScrollY
        if rs.useSpringMorph && abs(delta) > 0.01 { shiftResizeSpringsY(by: -delta) }
        resizeSession = rs
    }

    @objc func scrollBoundsDidChange(_ note: Notification) {
        let sy = currentScrollY
        if isProgrammaticScroll {
            lastScrollY = sy
            requestRender()
            return
        }

        smoothScrollTargetY = nil
        finalizeHeadroomInsetsImmediately()
        notifyInteractionActivity(true)

        let now = CACurrentMediaTime()
        let delta = sy - lastScrollY
        if abs(delta) > 0.5 {
            lastScrollDirection = delta >= 0 ? 1.0 : -1.0
        }
        let dt = now - lastScrollTime
        if dt > 0.001 && dt < 0.2 {
            let signedInst = delta / Float(dt)
            scrollSignedVelocity = scrollSignedVelocity * 0.55 + signedInst * 0.45
            scrollVelocity = abs(scrollSignedVelocity)
        } else {
            scrollSignedVelocity = 0.0
            scrollVelocity = 0.0
        }
        lastScrollTime = now
        lastScrollY = sy
        scheduleTerrainScrollSettlePublish()

        if let session = resizeSession {
            updateResizeScroll(session, to: session.liveScrollY + delta)
        } else if zoomSession == nil {
            // P0-7: Stop live hover audio/video/animated streams cleanly during scrolling;
            // also abort queued filmstrip extraction on ballistic scrolls.
            if hoveredSkim != nil || hoveredAnimItemIdx != nil || AudioHoverPreviewController.shared.visualState != nil {
                suspendWallHoverStreams(fadeOutAudio: false)
            }
            if scrollVelocity > 1800.0 {
                videoFilmstripCache?.cancelPendingOnFastScroll()
            }
            if let win = window, win.isKeyWindow, let lay = activeLayout {
                let winPt = win.mouseLocationOutsideOfEventStream
                let viewPt = convert(winPt, from: nil)
                if bounds.contains(viewPt) {
                    let docPt = documentView.convert(winPt, from: nil)
                    let secHit = lay.section(at: docPt.y)?.key
                    updateHoveredSection(secHit)
                    hoveredIdx = secHit != nil ? nil : lay.hitTestItem(x: Float(docPt.x), y: docPt.y)
                } else {
                    hoveredIdx = nil
                    updateHoveredSection(nil)
                }
            }
        }

        requestRender()
    }
}

// MARK: - SwiftUI Bridge

struct MetalWallRepresentable: NSViewRepresentable {
    let appState: AppState
    var topContentInset: CGFloat
    var floatingTopExtra: CGFloat = 0.0
    var floatingBottomExtra: CGFloat = 0.0
    let layoutRevision: UInt64
    let selection: Set<UInt32>
    let primarySelectedIndex: UInt32?
    let displayOptions: CanvasDisplayOptions
    let appearanceMode: AppearanceMode
    let collapsedGroupKeys: Set<String>

    final class Coordinator {
        var lastLayoutRevision: UInt64 = UInt64.max
        var lastSelection: Set<UInt32> = []
        var lastSelectionCount: Int = 0
        var lastPrimaryIdx: UInt32?
        var lastDisplayOptions: CanvasDisplayOptions = CanvasDisplayOptions()
        var lastAppearanceMode: AppearanceMode = .system
        var lastCollapsedGroups: Set<String> = []
        var lastTopInset: CGFloat = -1.0
        var lastFloatingTopExtra: CGFloat = -1.0
        var lastFloatingBottomExtra: CGFloat = -1.0
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MetalWallHostView {
        let view = MetalWallHostView(appState: appState, pipeline: appState.mediaPipeline)
        view.topContentInset = topContentInset
        view.floatingTopExtra = max(0.0, floatingTopExtra)
        view.displayedTopExtra = max(0.0, floatingTopExtra)
        view.floatingBottomExtra = max(0.0, floatingBottomExtra)
        view.displayedBottomExtra = max(0.0, floatingBottomExtra)
        view.hdrDisplayMode = displayOptions.hdrDisplayMode
        view.enableHoverLivePlayback = displayOptions.enableHoverLivePlayback
        view.onInteractionActivityChanged = { active in
            TroveBackgroundScheduler.notifyUserInteracting(active)
        }
        view.applyScrollContentInsets(targetScrollY: nil)
        appState.wallView = view
        return view
    }

    func updateNSView(_ nsView: MetalWallHostView, context: Context) {
        if appState.scope.isNonWallScope {
            nsView.pauseForScopeExit()
            return
        }
        nsView.syncModalOcclusionState()

        let c = context.coordinator
        var changed = false

        if abs(c.lastTopInset - topContentInset) > 0.5 {
            c.lastTopInset = topContentInset
            nsView.topContentInset = topContentInset
            changed = true
        }
        if abs(c.lastFloatingTopExtra - floatingTopExtra) > 0.5
            || abs(c.lastFloatingBottomExtra - floatingBottomExtra) > 0.5 {
            c.lastFloatingTopExtra = floatingTopExtra
            c.lastFloatingBottomExtra = floatingBottomExtra
            nsView.setFloatingInsets(topExtra: floatingTopExtra, bottomExtra: floatingBottomExtra)
            changed = true
        }
        if c.lastLayoutRevision != layoutRevision {
            c.lastLayoutRevision = layoutRevision
            nsView.syncLayoutAndDocument(anchor: appState.pendingScrollAnchor)
            appState.pendingScrollAnchor = nil
            changed = true
        }
        if nsView.hdrDisplayMode != displayOptions.hdrDisplayMode {
            nsView.hdrDisplayMode = displayOptions.hdrDisplayMode
            changed = true
        }
        if nsView.enableHoverLivePlayback != displayOptions.enableHoverLivePlayback {
            nsView.enableHoverLivePlayback = displayOptions.enableHoverLivePlayback
            changed = true
        }
        if nsView.hasActiveHoverStreams && !nsView.isWallHoverEligible {
            nsView.suspendWallHoverStreams(fadeOutAudio: false)
        }

        let nonSelectionChanged = (c.lastAppearanceMode != appearanceMode)
            || (c.lastDisplayOptions != displayOptions)
            || (c.lastCollapsedGroups != collapsedGroupKeys)
        let selectionChanged = (c.lastSelectionCount != selection.count)
            || (c.lastPrimaryIdx != primarySelectedIndex)
            || (c.lastSelection != selection)

        if nonSelectionChanged {
            let terrainToggleChanged = (c.lastDisplayOptions.showTerrainScrollbar != displayOptions.showTerrainScrollbar)
            c.lastAppearanceMode = appearanceMode
            c.lastDisplayOptions = displayOptions
            c.lastCollapsedGroups = collapsedGroupKeys
            if terrainToggleChanged {
                nsView.syncTerrainScrollerSuppressionIfNeeded()
            }
            changed = true
        }
        if selectionChanged {
            c.lastSelection = selection
            c.lastSelectionCount = selection.count
            c.lastPrimaryIdx = primarySelectedIndex
            if !nsView.matchesRenderedSelection(selection, primary: primarySelectedIndex) {
                changed = true
            }
        }

        if changed && !nsView.isOccludedByModalStage {
            nsView.requestRender()
        }
    }

    static func dismantleNSView(_ nsView: MetalWallHostView, coordinator: Coordinator) {
        if nsView.appState?.wallView === nsView {
            nsView.appState?.wallView = nil
        }
        nsView.teardownForRemoval()
    }
}
