import AppKit
import CoreGraphics
import Foundation
import Metal
import SwiftUI

// MARK: - Unified Metal Media Stage Public Types (Shared by Lightbox & Compare 2.0)

enum StageBackdropStyle: String, CaseIterable, Sendable {
    case black
    case midGray
    case lightGray
    case checkerboard
    case lightCanvas
    case lightCheckerboard
}

enum StageCompareMode: String, CaseIterable, Sendable {
    case single
    case splitWipe
    case onionSkin
    case difference
}

enum StageDifferenceMetric: Int, CaseIterable, Identifiable, Sendable {
    case ciede2000 = 0
    case absoluteRGB = 1

    var id: Int { rawValue }

    var shortLabel: String {
        switch self {
        case .ciede2000: return TroveL10n.t("compare.diff.ciede2000", fallback: "CIEDE2000 ΔE00")
        case .absoluteRGB: return TroveL10n.t("compare.diff.abs_rgb", fallback: "RGB 绝对差 ×3")
        }
    }
}

enum StageRAWDecodeMode: String, CaseIterable, Sendable {
    case embeddedPreview
    case linear16BitFull
}

enum StageChannelMode: Int, CaseIterable, Identifiable, Sendable {
    case rgb = 0
    case red = 1
    case green = 2
    case blue = 3
    case alpha = 4
    case luma = 5

    var id: Int { rawValue }

    var shortLabel: String {
        switch self {
        case .rgb: return TroveL10n.t("stage.2d.channel_rgb", fallback: "RGB")
        case .red: return "R"
        case .green: return "G"
        case .blue: return "B"
        case .alpha: return TroveL10n.t("stage.2d.channel_alpha", fallback: "Alpha")
        case .luma: return TroveL10n.t("stage.2d.channel_luma", fallback: "Luma")
        }
    }

    var shortcutHint: String? {
        switch self {
        case .red: return "⇧R"
        case .green: return "⇧G"
        case .blue: return "⇧B"
        case .alpha: return "⇧A"
        default: return nil
        }
    }
}

struct StageHistogramData: Equatable, Sendable {
    let red: [Float]      // 256 normalized bins [0...1]
    let green: [Float]    // 256 normalized bins [0...1]
    let blue: [Float]     // 256 normalized bins [0...1]
    let luma: [Float]     // 256 normalized bins [0...1]
    let clippedHighlightsRatio: Float
    let clippedShadowsRatio: Float
    let isHDR: Bool

    static let empty = StageHistogramData(
        red: [Float](repeating: 0, count: 256),
        green: [Float](repeating: 0, count: 256),
        blue: [Float](repeating: 0, count: 256),
        luma: [Float](repeating: 0, count: 256),
        clippedHighlightsRatio: 0,
        clippedShadowsRatio: 0,
        isHDR: false
    )
}

// MARK: - Metal Media Stage Controller (`ObservableObject` + `@Published`)

@MainActor
final class MetalMediaStageController: ObservableObject {
    @Published var zoomScale: CGFloat = 1.0
    @Published var panOffset: CGSize = .zero // in AppKit points relative to centered Fit
    @Published var isOneToOneMode: Bool = false
    @Published var rotationDegrees: Double = 0.0

    @Published var backdropStyle: StageBackdropStyle = .black
    @Published var hdrDisplayMode: WallHDRDisplayMode = .auto
    @Published var compareMode: StageCompareMode = .single
    @Published var splitPosition: Float = 0.5
    @Published var onionOpacity: Float = 0.5

    @Published var rawDecodeMode: StageRAWDecodeMode = .embeddedPreview
    @Published var rawExposureEV: Float = 0.0
    @Published var isRAWAsset: Bool = false
    @Published var isSVGAsset: Bool = false
    @Published var svgRecolorMode: SVGRecolorMode = .original
    @Published var isHDRAsset: Bool = false
    @Published var isTiledPyramidActive: Bool = false

    @Published var showLoupe: Bool = true
    @Published var showHistogram: Bool = false
    @Published var showZebras: Bool = false
    @Published var showFocusPeaking: Bool = false
    @Published var focusPeakingSensitivity: Float = 0.45

    // Phase 1 D1 Visual Depth Inspection Modes
    @Published var channelMode: StageChannelMode = .rgb
    @Published var pixelArtNearest: Bool = false
    @Published var tileMode3x3: Bool = false
    @Published var tileOffset: SIMD2<Float> = .zero
    @Published var showTileSeamCrosshair: Bool = true
    @Published var companionPreviewPath: String? = nil
    @Published var showingCompanionPreview: Bool = false
    @Published var rawPrimaryPath: String? = nil

    @Published var imagePixelSize: CGSize = .zero
    @Published var viewportSize: CGSize = .zero
    @Published var isDecodingFullRes: Bool = false
    @Published var isAwaitingCloudHydration: Bool = false
    @Published var applePhotosVersion: ApplePhotosVersionMode = .edited
    @Published var histogram: StageHistogramData = .empty

    // Stage 2 Calibrated Optical Instruments (0 Default Chrome, 0 B Default VRAM, Purged On Close/Exit)
    let scopeController = MetalScopeSurfaceController()
    @Published var differenceMetric: StageDifferenceMetric = .ciede2000
    @Published var elZoneEnabled: Bool = false
    @Published var softProofEnabled: Bool = false
    @Published var softProofProfile: SoftProofProfileDescriptor? = nil
    @Published var softProofIntent: SoftProofRenderingIntent = .relativeColorimetric
    @Published var softProofSimulatePaperWhite: Bool = false
    @Published var showOutOfGamut: Bool = false
    @Published var gamutThresholdDE: Float = 2.3
    @Published var showOpticalProbe: Bool = false
    @Published var opticalProbeReadout: StageOpticalProbeReadout? = nil
    @Published var softProofError: String? = nil

    init() {
        scopeController.onStateChanged = { [weak self] in
            guard let self else { return }
            if self.elZoneEnabled != self.scopeController.elZoneEnabled {
                self.elZoneEnabled = self.scopeController.elZoneEnabled
            }
            self.stageView?.pushFrameToScopeIfActive()
            self.stageView?.syncFromController()
        }
    }

    /// Optional callback notifying parent SwiftUI views whenever scale/pan/viewport metrics change.
    var onMetricsChanged: ((CGSize, CGSize, CGFloat, CGSize, Bool) -> Void)?
    /// Optional high-frequency callback fired directly from 120 Hz stage physics (0 `@Published` storm).
    var onLiveCameraChanged: ((CGFloat, CGSize, Bool) -> Void)?
    /// Optional callback invoked whenever the user clicks, pinches, or scrolls this stage (e.g. to focus active Compare pane).
    var onInteractionBegan: (() -> Void)?
    /// Set `true` only when SwiftUI overlays need exact per-frame camera tracking (e.g. face boxes).
    var needsPerFrameCameraSync: Bool = false
    /// Enables subtle adaptive 0.5px pixel grid lines when magnified past 6.5× physical pixels.
    var showMacroPixelGrid: Bool = true
    /// Optional callback fired when Lightbox encounters an evicted iCloud (`SF_DATALESS`) asset
    /// so the UI can trigger explicit on-demand hydration without blocking the Metal stage.
    var onDatalessAssetEncountered: ((String, String?) -> Void)?
    /// Optional callback fired once the primary image has presented (cache hit or Stage-1 decode)
    /// so Lightbox can safely kick off `.utility` neighbor preloading without startup contention.
    var onPrimaryPresented: ((String) -> Void)?
    /// Optional native AppKit context menu builder invoked on right-click or Control-click.
    var contextMenuBuilder: ((NSEvent, NSView) -> NSMenu?)?

    weak var stageView: MetalMediaStageNSView?

    var primaryPath: String?
    var primaryItemId: String?
    var secondaryPath: String?
    var secondaryItemId: String?
    var pendingPrimaryHandoff: (tex: MTLTexture, isSRGB: Bool, isHDR: Bool)?
    var pendingSecondaryHandoff: (tex: MTLTexture, isSRGB: Bool, isHDR: Bool)?

    func attachStageView(_ view: MetalMediaStageNSView) {
        let isNew = (stageView !== view)
        stageView = view
        guard isNew else { return }
        if let p = primaryPath, !p.isEmpty {
            let h = pendingPrimaryHandoff
            pendingPrimaryHandoff = nil
            view.loadPrimaryAsset(
                path: p,
                handoffTexture: h?.tex,
                handoffIsSRGB: h?.isSRGB ?? false,
                handoffIsHDR: h?.isHDR ?? false,
                rawMode: rawDecodeMode,
                rawExposureEV: rawExposureEV
            )
        }
        if let s = secondaryPath, !s.isEmpty {
            let h = pendingSecondaryHandoff
            pendingSecondaryHandoff = nil
            view.loadSecondaryAsset(
                path: s,
                handoffTexture: h?.tex,
                handoffIsSRGB: h?.isSRGB ?? false,
                handoffIsHDR: h?.isHDR ?? false
            )
        }
        view.syncFromController()
    }

    func loadPrimary(
        path: String,
        itemId: String? = nil,
        mediaPipeline: MediaDecodePipeline? = nil,
        initialTexture: MTLTexture? = nil,
        resetView: Bool = true
    ) {
        primaryPath = path
        primaryItemId = itemId
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        let nextRaw = MediaImageDecoder.isRAWExt(ext)
        let nextSvg = (ext == "svg")
        if isRAWAsset != nextRaw { isRAWAsset = nextRaw }
        if isSVGAsset != nextSvg { isSVGAsset = nextSvg }
        if resetView {
            if zoomScale != 1.0 { zoomScale = 1.0 }
            if panOffset != .zero { panOffset = .zero }
            if isOneToOneMode { isOneToOneMode = false }
            if svgRecolorMode != .original { svgRecolorMode = .original }
            stageView?.resetCameraPhysicsToFit()
        }
        let targetDevice = stageView?.device ?? TroveMetalCapabilities.sharedDevice
        let handoffTex: (tex: MTLTexture, isSRGB: Bool, isHDR: Bool)?
        if let initTex = initialTexture, targetDevice == nil || initTex.device === targetDevice {
            handoffTex = (initTex, false, initTex.pixelFormat == .rgba16Float)
        } else if let iid = itemId,
                  let res = mediaPipeline?.residentL2Texture(forItemId: iid),
                  targetDevice == nil || res.texture.device === targetDevice
        {
            handoffTex = (res.texture, res.isSRGBSource, res.isHDR)
        } else {
            handoffTex = nil
        }
        if let view = stageView {
            pendingPrimaryHandoff = nil
            view.loadPrimaryAsset(
                path: path,
                handoffTexture: handoffTex?.tex,
                handoffIsSRGB: handoffTex?.isSRGB ?? false,
                handoffIsHDR: handoffTex?.isHDR ?? false,
                rawMode: rawDecodeMode,
                rawExposureEV: rawExposureEV
            )
        } else {
            pendingPrimaryHandoff = handoffTex
        }
    }

    func suspendForBackgroundStage() {
        primaryPath = nil
        primaryItemId = nil
        pendingPrimaryHandoff = nil
        if isDecodingFullRes { isDecodingFullRes = false }
        if isTiledPyramidActive { isTiledPyramidActive = false }
        stageView?.suspendForBackgroundStage()
    }

    func preloadStaticNeighbor(path: String, viewportMaxPx: Int) {
        let allowHDR = (hdrDisplayMode != .sdrReference)
        MetalStageTextureCache.shared.preloadStaticImage(
            path: path,
            viewportMaxPx: viewportMaxPx,
            allowHDR: allowHDR
        )
    }

    func loadSecondary(
        path: String?,
        itemId: String? = nil,
        mediaPipeline: MediaDecodePipeline? = nil,
        initialTexture: MTLTexture? = nil
    ) {
        secondaryPath = path
        secondaryItemId = itemId
        guard let path, !path.isEmpty else {
            pendingSecondaryHandoff = nil
            stageView?.clearSecondaryAsset()
            if compareMode != .single { compareMode = .single }
            return
        }
        let targetDevice = stageView?.device ?? TroveMetalCapabilities.sharedDevice
        let handoffTex: (tex: MTLTexture, isSRGB: Bool, isHDR: Bool)?
        if let initTex = initialTexture, targetDevice == nil || initTex.device === targetDevice {
            handoffTex = (initTex, false, initTex.pixelFormat == .rgba16Float)
        } else if let iid = itemId,
                  let res = mediaPipeline?.residentL2Texture(forItemId: iid),
                  targetDevice == nil || res.texture.device === targetDevice
        {
            handoffTex = (res.texture, res.isSRGBSource, res.isHDR)
        } else {
            handoffTex = nil
        }
        if let view = stageView {
            pendingSecondaryHandoff = nil
            view.loadSecondaryAsset(
                path: path,
                handoffTexture: handoffTex?.tex,
                handoffIsSRGB: handoffTex?.isSRGB ?? false,
                handoffIsHDR: handoffTex?.isHDR ?? false
            )
        } else {
            pendingSecondaryHandoff = handoffTex
        }
    }

    func reloadPrimaryWithRAWSettings() {
        guard let path = primaryPath else { return }
        stageView?.loadPrimaryAsset(
            path: path,
            handoffTexture: nil,
            handoffIsSRGB: false,
            handoffIsHDR: isHDRAsset,
            rawMode: rawDecodeMode,
            rawExposureEV: rawExposureEV
        )
    }

    func setApplePhotosVersion(_ version: ApplePhotosVersionMode) {
        guard applePhotosVersion != version else { return }
        applePhotosVersion = version
        guard let path = primaryPath, ApplePhotosURI.isApplePhotosPath(path) else { return }
        stageView?.loadPrimaryAsset(
            path: path,
            handoffTexture: nil,
            handoffIsSRGB: false,
            handoffIsHDR: false,
            rawMode: rawDecodeMode,
            rawExposureEV: rawExposureEV
        )
    }

    /// Updates live SVG canvas recolor mode and re-rasterizes the active SVG in memory
    /// without mutating the source file on disk or resetting zoom/pan.
    func setSVGRecolorMode(_ mode: SVGRecolorMode) {
        guard svgRecolorMode != mode else { return }
        svgRecolorMode = mode
        guard isSVGAsset, let path = primaryPath, !path.isEmpty else { return }
        stageView?.reloadSVGWithRecolor(path: path, recolor: mode)
    }

    func reloadPrimaryAfterHydration() {
        guard let path = primaryPath, !path.isEmpty else { return }
        isAwaitingCloudHydration = false
        stageView?.loadPrimaryAsset(
            path: path,
            handoffTexture: nil,
            handoffIsSRGB: false,
            handoffIsHDR: isHDRAsset,
            rawMode: rawDecodeMode,
            rawExposureEV: rawExposureEV
        )
    }

    func zoomToFit(animated: Bool = true) {
        if animated, let view = stageView {
            view.animateCameraToFit()
            return
        }
        zoomScale = 1.0
        panOffset = .zero
        isOneToOneMode = false
        stageView?.syncCameraPhysicsFromController()
        stageView?.requestRender()
        onMetricsChanged?(viewportSize, imagePixelSize, zoomScale, panOffset, isOneToOneMode)
    }

    func zoomToOneToOne(anchorInView anchor: CGPoint? = nil, animated: Bool = true) {
        let scale = stageView?.effectiveBackingScale ?? 2.0
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: imagePixelSize,
            viewportSize: viewportSize,
            backingScaleFactor: scale,
            rotationDegrees: rotationDegrees
        )
        zoom(toScale: metrics.oneToOneZoomScale, anchorInView: anchor, markOneToOne: true, animated: animated)
    }

    /// Smart Fit <-> 100% / 200% toggle (Apple Photos / Lightroom semantics):
    /// - When at Fit (<= 1.04x): zooms to 1:1 (100%) if image exceeds viewport, else 200%,
    ///   strictly anchored at `anchorInView` (< 0.5 pt drift).
    /// - When already zoomed (> 1.04x): smoothly springs back to Fit.
    func toggleOneToOne(anchorInView anchor: CGPoint? = nil, animated: Bool = true) {
        let liveZoom = stageView?.liveZoomScale ?? zoomScale
        if isOneToOneMode || liveZoom > 1.04 {
            zoomToFit(animated: animated)
        } else {
            let scale = stageView?.effectiveBackingScale ?? 2.0
            let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
                imagePixelSize: imagePixelSize,
                viewportSize: viewportSize,
                backingScaleFactor: scale,
                rotationDegrees: rotationDegrees
            )
            if metrics.oneToOneZoomScale > 1.15 {
                zoom(toScale: metrics.oneToOneZoomScale, anchorInView: anchor, markOneToOne: true, animated: animated)
            } else {
                let target200 = max(2.0, metrics.oneToOneZoomScale * 2.0)
                zoom(toScale: target200, anchorInView: anchor, markOneToOne: false, animated: animated)
            }
        }
    }

    /// Perceptually uniform 2^(1/3) (~1.2599x) zoom step so 3 presses equal exact 200%.
    func zoomByStep(direction: Int, anchorInView anchor: CGPoint? = nil, animated: Bool = true) {
        let step = CGFloat(pow(2.0, 1.0 / 3.0))
        let base = stageView?.activeTargetOrLiveZoomScale ?? zoomScale
        let next = direction > 0 ? (base * step) : (base / step)
        zoom(toScale: next, anchorInView: anchor, animated: animated)
    }

    /// Mathematically pins the exact image pixel under `anchorInView` (error < 0.5 px) while zooming.
    func zoom(
        toScale nextRaw: CGFloat,
        anchorInView anchor: CGPoint? = nil,
        markOneToOne: Bool? = nil,
        animated: Bool = false
    ) {
        let scale = stageView?.effectiveBackingScale ?? 2.0
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: imagePixelSize,
            viewportSize: viewportSize,
            backingScaleFactor: scale,
            rotationDegrees: rotationDegrees
        )
        let minZoom = min(0.25, max(0.08, metrics.oneToOneZoomScale * 0.5))
        let maxZoom = max(16.0, metrics.oneToOneZoomScale * 8.0)
        let nextZoom = min(maxZoom, max(minZoom, nextRaw))

        if animated, let view = stageView {
            view.animateCameraZoom(toScale: nextZoom, anchorInView: anchor, markOneToOne: markOneToOne)
            return
        }

        let oldZoom = max(0.001, stageView?.liveZoomScale ?? zoomScale)
        let curPan = stageView?.livePanOffset ?? panOffset

        var nextPan = curPan
        if let anchor, viewportSize.width > 1, viewportSize.height > 1 {
            // Cursor offset from viewport center (flipped Y down matches panOffset sign)
            let cx = anchor.x - viewportSize.width * 0.5
            let cy = anchor.y - viewportSize.height * 0.5
            let ratio = nextZoom / oldZoom
            nextPan = CGSize(
                width: cx - (cx - curPan.width) * ratio,
                height: cy - (cy - curPan.height) * ratio
            )
        } else {
            let ratio = nextZoom / oldZoom
            nextPan = CGSize(width: curPan.width * ratio, height: curPan.height * ratio)
        }

        zoomScale = nextZoom
        panOffset = clampPan(nextPan, forZoom: nextZoom, metrics: metrics)
        isOneToOneMode = markOneToOne ?? (abs(nextZoom - metrics.oneToOneZoomScale) <= 0.025)
        stageView?.syncCameraPhysicsFromController()
        if zoomScale > 1.05 || isOneToOneMode {
            stageView?.ensureFullResolutionLoaded(priority: .userInitiated)
        }
        stageView?.scheduleDynamicSVGAndTileRefresh()
        onMetricsChanged?(viewportSize, imagePixelSize, zoomScale, panOffset, isOneToOneMode)
    }

    func clampPan(_ raw: CGSize, forZoom z: CGFloat, metrics: LightboxScaleMetrics) -> CGSize {
        let visW = metrics.fittedPointSize.width * z
        let visH = metrics.fittedPointSize.height * z
        let maxX = max(0.0, (visW - viewportSize.width) * 0.5 + 36.0)
        let maxY = max(0.0, (visH - viewportSize.height) * 0.5 + 36.0)
        if visW <= viewportSize.width + 2 && visH <= viewportSize.height + 2 {
            return .zero
        }
        return CGSize(
            width: min(maxX, max(-maxX, raw.width)),
            height: min(maxY, max(-maxY, raw.height))
        )
    }

    func setPan(_ raw: CGSize) {
        let scale = stageView?.effectiveBackingScale ?? 2.0
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: imagePixelSize,
            viewportSize: viewportSize,
            backingScaleFactor: scale,
            rotationDegrees: rotationDegrees
        )
        let liveZ = stageView?.liveZoomScale ?? zoomScale
        panOffset = clampPan(raw, forZoom: liveZ, metrics: metrics)
        stageView?.syncCameraPhysicsPanFromController()
        stageView?.scheduleDynamicSVGAndTileRefresh()
        onMetricsChanged?(viewportSize, imagePixelSize, liveZ, panOffset, isOneToOneMode)
    }

    /// Throttled / settled sync written by `MetalMediaStageNSView`'s 120 Hz physics engine.
    func applyPhysicsPublishedSync(zoom: CGFloat, pan: CGSize, isOneToOne: Bool) {
        if abs(zoomScale - zoom) > 0.0005 {
            zoomScale = zoom
        }
        if abs(panOffset.width - pan.width) > 0.25 || abs(panOffset.height - pan.height) > 0.25 {
            panOffset = pan
        }
        if isOneToOneMode != isOneToOne {
            isOneToOneMode = isOneToOne
        }
        onMetricsChanged?(viewportSize, imagePixelSize, zoom, pan, isOneToOne)
    }

    func requestHistogramUpdate() {
        stageView?.requestHistogramCompute()
    }

    // MARK: - Phase 1 D1 Inspection Actions (Channel Isolation, Pixel-Art Integer Zoom, 3x3 Tile, RAW+JPG Companion)

    func resetInspectModes(pixelArtHint: Bool = false) {
        if channelMode != .rgb { channelMode = .rgb }
        if pixelArtNearest != pixelArtHint { pixelArtNearest = pixelArtHint }
        if tileMode3x3 { tileMode3x3 = false }
        if tileOffset != .zero { tileOffset = .zero }
        if !showTileSeamCrosshair { showTileSeamCrosshair = true }
        if companionPreviewPath != nil { companionPreviewPath = nil }
        if showingCompanionPreview { showingCompanionPreview = false }
        if rawPrimaryPath != nil { rawPrimaryPath = nil }
        if compareMode != .single {
            compareMode = .single
        }
        stageView?.clearSecondaryAsset()
        stageView?.syncFromController()
    }

    func toggleChannel(_ target: StageChannelMode) {
        channelMode = (channelMode == target) ? .rgb : target
        stageView?.syncFromController()
    }

    func togglePixelArtNearest() {
        pixelArtNearest.toggle()
        if pixelArtNearest {
            snapToNearestIntegerZoom()
        } else {
            stageView?.syncFromController()
        }
    }

    func snapToNearestIntegerZoom(animated: Bool = true) {
        let scale = stageView?.effectiveBackingScale ?? 2.0
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: imagePixelSize,
            viewportSize: viewportSize,
            backingScaleFactor: scale,
            rotationDegrees: rotationDegrees
        )
        let oneX = max(0.01, metrics.oneToOneZoomScale)
        let curMultiple = (stageView?.liveZoomScale ?? zoomScale) / oneX
        let steps: [CGFloat] = [1, 2, 3, 4, 6, 8, 12, 16]
        let nearest = steps.min(by: { abs($0 - curMultiple) < abs($1 - curMultiple) }) ?? 2
        zoom(toScale: oneX * nearest, markOneToOne: nearest == 1, animated: animated)
    }

    func stepIntegerZoom(direction: Int, animated: Bool = true) {
        let scale = stageView?.effectiveBackingScale ?? 2.0
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: imagePixelSize,
            viewportSize: viewportSize,
            backingScaleFactor: scale,
            rotationDegrees: rotationDegrees
        )
        let oneX = max(0.01, metrics.oneToOneZoomScale)
        let steps: [CGFloat] = [1, 2, 3, 4, 6, 8, 12, 16]
        let curMult = (stageView?.activeTargetOrLiveZoomScale ?? zoomScale) / oneX
        let nextMult: CGFloat
        if direction > 0 {
            nextMult = steps.first(where: { $0 > curMult + 0.08 }) ?? steps.last ?? 16
        } else {
            nextMult = steps.last(where: { $0 < curMult - 0.08 }) ?? steps.first ?? 1
        }
        zoom(toScale: oneX * nextMult, markOneToOne: nextMult == 1, animated: animated)
    }

    func toggleTileMode3x3() {
        tileMode3x3.toggle()
        tileOffset = .zero
        if tileMode3x3 {
            zoomScale = 1.0
            panOffset = .zero
            isOneToOneMode = false
            stageView?.resetCameraPhysicsToFit()
        }
        stageView?.syncFromController()
    }

    func adjustTileOffset(deltaU: Float, deltaV: Float) {
        let nu = (tileOffset.x + deltaU).truncatingRemainder(dividingBy: 1.0)
        let nv = (tileOffset.y + deltaV).truncatingRemainder(dividingBy: 1.0)
        tileOffset = SIMD2<Float>(nu < 0 ? nu + 1.0 : nu, nv < 0 ? nv + 1.0 : nv)
        stageView?.requestRender()
    }

    func configureRAWCompanion(
        rawPath: String,
        companionJpgPath: String?,
        itemId: String?,
        mediaPipeline: MediaDecodePipeline?
    ) {
        rawPrimaryPath = rawPath
        companionPreviewPath = companionJpgPath
        showingCompanionPreview = false
        if let jpg = companionJpgPath, !jpg.isEmpty {
            loadSecondary(path: jpg, itemId: itemId, mediaPipeline: mediaPipeline)
        } else {
            loadSecondary(path: nil)
        }
    }

    func switchRAWCompanionSource(showCompanion: Bool, itemId: String? = nil, mediaPipeline: MediaDecodePipeline? = nil) {
        guard let rawP = rawPrimaryPath, let jpgP = companionPreviewPath, !jpgP.isEmpty else { return }
        showingCompanionPreview = showCompanion
        if compareMode != .single { compareMode = .single }
        let targetPath = showCompanion ? jpgP : rawP
        loadPrimary(path: targetPath, itemId: itemId, mediaPipeline: mediaPipeline, resetView: false)
    }

    func toggleCompanionSplitCompare(itemId: String? = nil, mediaPipeline: MediaDecodePipeline? = nil) {
        guard let rawP = rawPrimaryPath, let jpgP = companionPreviewPath, !jpgP.isEmpty else { return }
        if compareMode == .splitWipe {
            compareMode = .single
            stageView?.syncFromController()
            return
        }
        if showingCompanionPreview {
            showingCompanionPreview = false
            loadPrimary(path: rawP, itemId: itemId, mediaPipeline: mediaPipeline, resetView: false)
        }
        if secondaryPath != jpgP {
            loadSecondary(path: jpgP, itemId: itemId, mediaPipeline: mediaPipeline)
        }
        splitPosition = 0.5
        compareMode = .splitWipe
        stageView?.syncFromController()
    }
    func toggleELZone() {
        let next = !elZoneEnabled
        elZoneEnabled = next
        if scopeController.elZoneEnabled != next {
            scopeController.elZoneEnabled = next
        }
        stageView?.syncFromController()
    }

    func toggleSoftProof() {
        let next = !softProofEnabled
        softProofEnabled = next
        softProofError = nil
        if next {
            if softProofProfile == nil {
                let profiles = ColorSyncSoftProofEngine.shared.availableProfiles()
                softProofProfile = profiles.first(where: { $0.colorSpace == .cmyk })
                    ?? profiles.first(where: { $0.path.lowercased().contains("srgb") })
                    ?? profiles.first
            }
            stageView?.syncFromController()
        } else {
            showOutOfGamut = false
            stageView?.releaseSoftProofLUT()
            stageView?.syncFromController()
        }
    }

    func setSoftProofProfile(_ profile: SoftProofProfileDescriptor) {
        softProofProfile = profile
        softProofError = nil
        if !softProofEnabled { softProofEnabled = true }
        stageView?.syncFromController()
    }

    func toggleOpticalProbe() {
        showOpticalProbe.toggle()
        if !showOpticalProbe {
            opticalProbeReadout = nil
        }
    }

    func toggleDifferenceMetric() {
        differenceMetric = (differenceMetric == .ciede2000) ? .absoluteRGB : .ciede2000
        stageView?.syncFromController()
    }

    func releaseInstrumentsGPU() {
        scopeController.releaseGPU()
        stageView?.releaseSoftProofLUT()
        opticalProbeReadout = nil
    }

    nonisolated static func verifyMetalPipelines(device: MTLDevice? = TroveMetalCapabilities.sharedDevice) -> (ok: Bool, error: String?) {
        guard let dev = device else { return (false, "No MTLDevice available") }
        let bundle = MetalStagePipelineCache.shared.bundle(for: dev)
        let edr = MetalStagePipelineCache.shared.edrPipelines(for: dev)
        let hist = MetalStagePipelineCache.shared.histogramPipeline(for: dev)
        let probe = MetalStagePipelineCache.shared.opticalProbePipeline(for: dev)
        let scope = MetalScopeEngine.verifyMetalPipelines(device: dev)
        let ok = (
            bundle.library != nil
            && bundle.sdrBackdropPSO != nil
            && bundle.sdrImagePSO != nil
            && bundle.fallbackLUT3D != nil
            && edr.backdrop != nil
            && edr.image != nil
            && hist != nil
            && probe != nil
            && scope.ok
        )
        return (ok, ok ? nil : (scope.error ?? "MetalMediaStageView SDR/EDR/Histogram/OpticalProbe PSO compilation incomplete"))
    }
}
