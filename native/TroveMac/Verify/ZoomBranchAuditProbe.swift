#if TROVE_VERIFY
import AppKit
import CoreGraphics
import CTroveFFI
import Foundation
import ImageIO
import Metal
import QuartzCore
import UniformTypeIdentifiers

// MARK: - 120 Hz Branch-Tree Zoom Strobe & Tremor Diagnostic Probe (`--zoom-branch-audit`)

private struct ZoomFrameMetrics {
    let frameIndex: Int
    let timeSec: Double
    let isZooming: Bool
    let displayedCols: Int
    let renderedCols: Float
    let scale: Float
    let avgCardAlpha: Float
    let hiddenCardRatio: Float      // cards on screen with alpha < 0.50
    let overlayAlpha: Float
    let meanLuma: Double
    let lumaStep: Double            // |meanLuma[t] - meanLuma[t-1]|
    let pixelFlashFrac: Double      // fraction of pixels whose luma jumped > 0.18 vs prev frame
    let meanCardW: Float
    let maxCardJumpPt: Float
    let cardRects: [UInt32: SIMD4<Float>]
    let cardCount: Int
    let blankCards: Int
    let wallLeftPt: Float
    let wallRightPt: Float
    let wallCenterOffsetPt: Float
    let dissolveBotCols: Int
    let dissolveBotAlpha: Float
    let dissolveTopCols: Int
    let dissolveTopAlpha: Float
}

private struct ZoomScenarioReport {
    let id: String
    let title: String
    let frames: Int
    let rungSwitches: Int
    let minAvgCardAlpha: Float
    let maxHiddenCardRatio: Float
    let maxLumaStep: Double
    let maxPixelFlashFrac: Double
    let lumaSignFlips: Int
    let commitOverlayDrop: Float
    let maxVisualScaleStepPct: Float
    let monoScaleReversals: Int
    let maxCardJumpPt: Float
    let maxHorizCenterDriftPt: Float
    let horizDirFlips: Int
    let maxEdgeSnapPt: Float
    let holdMaxLumaStep: Double
    let holdMaxPixelFlashFrac: Double
    let holdRungSwitches: Int
    let postReleaseSwitches: Int
    let postReleaseScalePct: Float
    let postReleaseMaxLumaStep: Double
    let commitTeleportPt: Float
    let settledCols: Int
    let settledEffectiveCols: Int
    let settledHudCols: Int
    let settledMaxOverlapPct: Float
    let settledOutOfBounds: Int
    let settledBlankCards: Int
    let savedFlashFrames: [String]

    var isSevereFailure: Bool {
        postReleaseSwitches > 1
            || postReleaseScalePct > 28.0
            || maxHiddenCardRatio > 0.15
            || maxLumaStep > 0.045
            || commitTeleportPt > 5.0
            || settledOutOfBounds > 0
            || settledMaxOverlapPct > 1.0
            || maxHorizCenterDriftPt > 12.0
            || horizDirFlips > 0
    }

    func toDict() -> [String: Any] {
        [
            "id": id,
            "title": title,
            "frames": frames,
            "rung_switches": rungSwitches,
            "min_avg_card_alpha": Double(minAvgCardAlpha),
            "max_hidden_card_ratio": Double(maxHiddenCardRatio),
            "max_luma_step": maxLumaStep,
            "max_pixel_flash_frac": maxPixelFlashFrac,
            "luma_sign_flips": lumaSignFlips,
            "commit_overlay_drop": Double(commitOverlayDrop),
            "max_visual_scale_step_pct": Double(maxVisualScaleStepPct),
            "mono_scale_reversals": monoScaleReversals,
            "max_card_jump_pt": Double(maxCardJumpPt),
            "max_horiz_center_drift_pt": Double(maxHorizCenterDriftPt),
            "horiz_dir_flips": horizDirFlips,
            "max_edge_snap_pt": Double(maxEdgeSnapPt),
            "hold_max_luma_step": holdMaxLumaStep,
            "hold_max_pixel_flash_frac": holdMaxPixelFlashFrac,
            "hold_rung_switches": holdRungSwitches,
            "post_release_switches": postReleaseSwitches,
            "post_release_scale_pct": Double(postReleaseScalePct),
            "post_release_max_luma_step": postReleaseMaxLumaStep,
            "commit_teleport_pt": Double(commitTeleportPt),
            "settled_cols": settledCols,
            "settled_effective_cols": settledEffectiveCols,
            "settled_hud_cols": settledHudCols,
            "settled_max_overlap_pct": Double(settledMaxOverlapPct),
            "settled_out_of_bounds": settledOutOfBounds,
            "settled_blank_cards": settledBlankCards,
            "saved_flash_frames": savedFlashFrames,
            "severe_failure": isSevereFailure,
        ]
    }
}

/// Default 6-scenario real-Metal zoom smoke subset covering pinch-in, boundary oscillation,
/// WYSIWYG release (out/in), Dark Mode, and async 500k sRGB gamma-cliff protection.
let kZoomBranchDefaultSmokeScenarioIDs: [String] = [
    "B1.1a", "B3.3", "B4.4", "B4.5", "B5.3", "B5.4",
]

private let kZoomBranchAuditCatalog: [(id: String, title: String)] = [
    ("B1.1a", "Pinch fast zoom-in (8 -> 2 cols)"),
    ("B1.1b", "Pinch fast zoom-out (2 -> 10 cols)"),
    ("B1.2a", "Pinch slow crawl zoom-in (5 -> 4 cols)"),
    ("B1.2b", "Pinch slow crawl zoom-out (4 -> 5 cols)"),
    ("B1.3", "Cmd+TrackpadScroll fast zoom-out (4 -> 7 cols)"),
    ("B1.4", "Cmd+DiscreteWheel rapid clicks (5 -> 2 cols)"),
    ("B1.5a", "HUD Slider slow drag (3 -> 7 cols)"),
    ("B1.5b", "HUD Slider fast sweep (2 -> 10 -> 3 cols)"),
    ("B1.6", "Keyboard Cmd= rapid taps (6 -> 3 cols)"),
    ("B2.1", "Hold pinch inside rung (4.80 cols, 600ms)"),
    ("B2.2", "Hold pinch right before boundary (4.52 cols)"),
    ("B2.3", "Hold pinch right after boundary (4.40 cols)"),
    ("B2.4", "Hold HUD slider near 5/6 midpoint (600ms)"),
    ("B2.5", "Cmd+Scroll pause 180ms then resume"),
    ("B3.1", "Oscillate inside rung zoom-in side (4.70<->4.92)"),
    ("B3.2", "Oscillate inside rung zoom-out side (5.08<->5.38)"),
    ("B3.3", "Pinch small oscillation ACROSS 4<->5 boundary"),
    ("B3.4", "Pinch ±0.8% micro-tremor ACROSS 9<->10 boundary"),
    ("B3.5", "HUD Slider 1-2px wiggle ACROSS 5<->6 midpoint"),
    ("B3.6", "Keyboard Cmd=/Cmd- mid-flight alternating reversal"),
    ("B3.7", "Pinch ±3% oscillation ACROSS integer 5.0 (4.85<->5.15)"),
    ("B4.1", "Release mid-rung (4.68 -> settle 5 cols)"),
    ("B4.2", "Rubber-band over-zoom past 1 col & release"),
    ("B4.3", "Mid-scroll (65%) zoom-in (5 -> 3) & commit settle"),
    ("B4.4", "Release pinch-out early rung (4 -> 4.25, 0 reflow)"),
    ("B4.5", "Release pinch-in mid rung (5 -> 4.10, 0 reflow)"),
    ("B4.6", "Release pinch-out low cols (2 -> 2.25, 0 reflow)"),
    ("B4.7", "Release HUD slider early rung (4 -> 4.28, 0 reflow)"),
    ("B5.1a", "Masonry mode pinch (5 -> 3 cols)"),
    ("B5.1b", "Grid mode pinch (5 -> 8 cols)"),
    ("B5.2", "Macro density cross (10 -> 18 -> 10 across cols=14)"),
    ("B5.3", "Dark Mode pinch (5 -> 3 cols) + virtual card commit"),
    ("B5.4", "Async 500k prebuild path pinch (5 -> 2 cols) + settle"),
]

private func normalizeZoomScenarioFilters(_ raw: [String]?) -> [String] {
    guard let raw else { return [] }
    var tokens: [String] = []
    for entry in raw {
        for part in entry.split(separator: ",") {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                tokens.append(trimmed)
            }
        }
    }
    return tokens
}

private func zoomScenarioMatchesFilter(id: String, title: String, filters: [String]) -> Bool {
    guard !filters.isEmpty else { return true }
    let lid = id.lowercased()
    let ltitle = title.lowercased()
    for raw in filters {
        let tok = raw.lowercased()
        if tok.isEmpty { continue }
        if lid == tok { return true }
        if lid.hasPrefix(tok) {
            let nextIdx = lid.index(lid.startIndex, offsetBy: tok.count)
            if nextIdx == lid.endIndex || !lid[nextIdx].isNumber {
                return true
            }
        }
        if lid.contains(tok) || ltitle.contains(tok) {
            return true
        }
    }
    return false
}

@MainActor
private final class ZoomOffscreenHarness {
    let st: AppState
    let lib: TroveLibraryHandle
    let wall: MetalWallHostView
    let window: NSWindow
    let device: MTLDevice
    let targetTex: MTLTexture
    let widthPt: Int = 960
    let heightPt: Int = 600
    let scaleFactor: CGFloat = 1.0
    var pixelBuf: [UInt8]
    var prevLumaGrid: [Float] = []
    var prevMeanLuma: Double? = nil
    var prevCardRects: [UInt32: SIMD4<Float>] = [:]
    var prevMeanCardW: Float? = nil
    var prevWasZooming: Bool = false
    var prevOverlayAlpha: Float = 1.0
    var simTime: CFTimeInterval = 100.0
    let saveDir: URL?

    init(st: AppState, lib: TroveLibraryHandle, isDark: Bool, saveDir: URL?) throws {
        self.st = st
        self.lib = lib
        self.saveDir = saveDir
        let dev = try E2EProbeUtil.unwrap(
            TroveMetalCapabilities.sharedDevice ?? MTLCreateSystemDefaultDevice(),
            "Metal device unavailable"
        )
        self.device = dev

        let wall = MetalWallHostView(appState: st, pipeline: st.mediaPipeline)
        wall.frame = NSRect(x: 0, y: 0, width: widthPt, height: heightPt)
        wall.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        st.wallView = wall

        let win = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: widthPt, height: heightPt),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        win.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        win.contentView = wall
        win.orderBack(nil)
        wall.layoutSubtreeIfNeeded()
        // Disable automatic CADisplayLink completely so requestRender() cannot unpause it on a conflicting clock!
        wall.suppressAutoDisplayLink = true
        wall.teardownDisplayLink()
        // Enable visual audit telemetry so `warmUpTextures()` and `settledBlankCards` observe real texture residency
        // instead of reading default zeroed `FrameVisualAudit.blankCards`.
        wall.renderer?.enableVisualAudit = true

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: widthPt,
            height: heightPt,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: dev)
        self.targetTex = try E2EProbeUtil.unwrap(dev.makeTexture(descriptor: desc), "Failed to allocate offscreen texture")
        self.wall = wall
        self.window = win
        self.pixelBuf = [UInt8](repeating: 0, count: widthPt * heightPt * 4)
        self.simTime = CACurrentMediaTime() + 10.0
    }

    func teardown() {
        wall.teardownForRemoval()
        window.orderOut(nil)
    }

    func setLayout(mode: WallLayoutMode, cols: Int, scrollFraction: Double = 0.0) {
        st.displayOptions.layoutMode = mode
        st.displayOptions.enableAnimations = true
        st.viewportWidth = Float(widthPt)
        let gx = Float(st.displayOptions.gapX)
        let cw = MetalWallHostView.cardWidthForExactCols(cols, vw: Float(widthPt), gx: gx)
        st.displayOptions.cardWidth = Double(cw)
        if let built = st.computeLayoutDirect(viewportWidth: Float(widthPt), cardWidth: cw) {
            st.layoutHandle = built
            st.layoutCols = built.cols
            wall.zoomSession = nil
            wall.clearZoomResiduals()
            wall.clearAnimatedRects()
            wall.lastLayoutIdentity = ObjectIdentifier(built)
            wall.liveCardWidth = cw
            wall.syncDocumentSize()
            let (minY, maxY) = wall.scrollYBounds64(forContentHeight64: built.totalHeight64)
            let sy = minY + (maxY - minY) * max(0.0, min(1.0, scrollFraction))
            wall.setScrollY64(sy)
            wall.overlayChromeAlpha = 1.0
        }
        resetFrameDiffState()
    }

    func resetFrameDiffState() {
        prevLumaGrid.removeAll(keepingCapacity: true)
        prevMeanLuma = nil
        prevCardRects.removeAll(keepingCapacity: true)
        prevMeanCardW = nil
        prevWasZooming = (wall.zoomSession != nil)
        prevOverlayAlpha = wall.overlayChromeAlpha
    }

    /// Pre-warms textures across ALL items in MediaDecodePipeline so steady-state cards are 100% resident before zoom begins.
    func warmUpTextures(libPath: String) async {
        wall.mediaPipeline?.bindLibrary(lib, libPath: libPath, clearDiskCache: false)
        setLayout(mode: .grid, cols: 12)
        for _ in 0..<120 {
            let m = renderOneFrame(dt: 1.0 / 60.0, capturePixels: false, savePNGName: nil)
            try? await Task.sleep(nanoseconds: 15_000_000)
            if m.cardCount >= 40 && m.blankCards == 0 { break }
        }
        // Also warm large L2 buckets at cols = 3 and initial B1.1a layout at cols = 8
        setLayout(mode: .justified, cols: 3)
        for _ in 0..<40 {
            let m = renderOneFrame(dt: 1.0 / 60.0, capturePixels: false, savePNGName: nil)
            try? await Task.sleep(nanoseconds: 15_000_000)
            if m.cardCount > 0 && m.blankCards == 0 { break }
        }
        setLayout(mode: .justified, cols: 8)
        for _ in 0..<40 {
            let m = renderOneFrame(dt: 1.0 / 60.0, capturePixels: false, savePNGName: nil)
            try? await Task.sleep(nanoseconds: 15_000_000)
            if m.cardCount > 0 && m.blankCards == 0 { break }
        }
        resetFrameDiffState()
        _ = renderOneFrame(dt: 1.0 / 120.0, capturePixels: true, savePNGName: nil)
    }

    func renderOneFrame(dt: CFTimeInterval, capturePixels: Bool = true, savePNGName: String? = nil) -> ZoomFrameMetrics {
        // Pure deterministic 120 Hz clock (`8.333 ms` exact per frame) — never skewed by CPU readback / PNG I/O!
        simTime += dt
        let nowT = simTime

        // Step animations cleanly
        wall.lastAnimTime = nowT - dt
        wall.displayLinkWasPaused = false
        _ = wall.stepInteractionAnimations(
            now: nowT,
            selected: st.selectedItemIndices,
            primary: st.primarySelectedIndex,
            layout: wall.activeLayout,
            enableAnimations: st.displayOptions.enableAnimations
        )

        guard let renderer = wall.renderer, let pipeline = wall.mediaPipeline else {
            return ZoomFrameMetrics(
                frameIndex: 0, timeSec: nowT, isZooming: false, displayedCols: 1, renderedCols: 1,
                scale: 1, avgCardAlpha: 1, hiddenCardRatio: 0, overlayAlpha: 1, meanLuma: 0,
                lumaStep: 0, pixelFlashFrac: 0, meanCardW: 0, maxCardJumpPt: 0, cardRects: [:],
                cardCount: 0, blankCards: 0, wallLeftPt: 16, wallRightPt: Float(widthPt - 16),
                wallCenterOffsetPt: 0, dissolveBotCols: 0, dissolveBotAlpha: 0, dissolveTopCols: 0, dissolveTopAlpha: 0
            )
        }

        renderer.beginFrameWait()
        guard let cb = renderer.commandQueue.makeCommandBuffer() else {
            renderer.cancelFrameWait()
            return ZoomFrameMetrics(
                frameIndex: 0, timeSec: nowT, isZooming: false, displayedCols: 1, renderedCols: 1,
                scale: 1, avgCardAlpha: 1, hiddenCardRatio: 0, overlayAlpha: 1, meanLuma: 0,
                lumaStep: 0, pixelFlashFrac: 0, meanCardW: 0, maxCardJumpPt: 0, cardRects: [:],
                cardCount: 0, blankCards: 0, wallLeftPt: 16, wallRightPt: Float(widthPt - 16),
                wallCenterOffsetPt: 0, dissolveBotCols: 0, dissolveBotAlpha: 0, dissolveTopCols: 0, dissolveTopAlpha: 0
            )
        }

        let fSeq = renderer.nextFrameNumber()
        let ringSlot = renderer.activeRingSlot
        let doneSeq = renderer.completedFrameNumber
        let vpSize = CGSize(width: widthPt, height: heightPt)

        renderer.activeTargetPixelFormat = .bgra8Unorm_srgb
        renderer.activeEDRHeadroom = 1.0
        renderer.enableHoverLift = true

        // Mirror exact renderFrame overlay preparation
        if let zs = wall.zoomSession,
           let layIn = zs.layoutsByCols[zs.displayedCols],
           let scrollIn64 = zs.scrollYByCols[zs.displayedCols]
        {
            let scaleIn = wall.activeDisplayedZoomScale(for: zs, vw: Float(widthPt), st: st)
            let projIn = wall.computeZoomLayerProjection(
                for: layIn,
                scrollY64: scrollIn64,
                scale: scaleIn,
                focal: zs.anchor,
                pinnedToTop: zs.pinnedToTop,
                source: zs.source,
                vw: Float(widthPt),
                vh: Float(heightPt),
                st: st
            )
            wall.prepareZoomWallOverlaysBeforeBlit(
                renderer: renderer,
                session: zs,
                layout: layIn,
                projection: projIn,
                viewportSize: vpSize,
                scale: scaleFactor,
                options: st.displayOptions,
                isDark: wall.isDarkAppearance,
                lib: lib,
                frameSeq: fSeq,
                nowT: nowT
            )
        } else if wall.activeLayout == nil {
            renderer.beginOverlayChromeCollection()
        } else if let curLay = wall.activeLayout {
            wall.prepareNormalWallOverlaysBeforeBlit(
                renderer: renderer,
                layout: curLay,
                scrollY64: wall.currentScrollY64,
                viewportSize: vpSize,
                scale: scaleFactor,
                options: st.displayOptions,
                isDark: wall.isDarkAppearance,
                lib: lib,
                frameSeq: fSeq
            )
        }

        renderer.configureL0Sampler(lodMaxClamp: pipeline.l0LodMaxClamp)
        pipeline.encodeFrameUploadsAndSync(
            commandBuffer: cb,
            ringSlot: ringSlot,
            currentFrame: fSeq,
            completedFrame: doneSeq,
            skipHeavyUploads: false
        )
        wall.textAtlas?.encodePendingUploads(
            commandBuffer: cb,
            ringSlot: ringSlot,
            completedFrame: doneSeq
        )

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targetTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MetalWallRenderer.linearClearColor(isDark: wall.isDarkAppearance)

        let preparedZoomComp = wall.encodeZoomOffscreenTopLayerIfNeeded(
            commandBuffer: cb,
            targetTexture: targetTex,
            renderer: renderer,
            pipeline: pipeline,
            renderViewportSize: vpSize,
            visibleViewportSize: vpSize,
            scale: scaleFactor,
            nowT: nowT,
            ringSlot: ringSlot,
            updateSideEffects: true
        )

        if let enc = cb.makeRenderCommandEncoder(descriptor: pass) {
            renderer.signalFrameCompletion(commandBuffer: cb, frameNumber: fSeq)
            _ = wall.encodeWallPass(
                encoder: enc,
                renderer: renderer,
                pipeline: pipeline,
                renderViewportSize: vpSize,
                visibleViewportSize: vpSize,
                scale: scaleFactor,
                nowT: nowT,
                ringSlot: ringSlot,
                updateSideEffects: true,
                preparedZoomComposite: preparedZoomComp
            )
            enc.endEncoding()
        } else {
            renderer.signalFrameCompletion(commandBuffer: cb, frameNumber: fSeq)
        }

        if capturePixels {
            TroveMetalCapabilities.synchronizeForCPUReadback(texture: targetTex, on: cb)
        }
        cb.commit()
        cb.waitUntilCompleted()

        // Compute internal geometry & alpha metrics for visible on-screen cards
        let isZooming = (wall.zoomSession != nil)
        let displayedCols = wall.zoomSession?.displayedCols ?? wall.activeLayout?.cols ?? 1
        let renderedCols = wall.zoomSession?.renderedFloatCols ?? Float(displayedCols)
        var curScale: Float = 1.0
        var cardRects: [UInt32: SIMD4<Float>] = [:]
        var alphaSum: Float = 0.0
        var hiddenCount: Int = 0
        var widthSum: Float = 0.0
        let vwF = Float(widthPt)
        let vhF = Float(heightPt)
        var wallLeftPt: Float = 16.0
        var wallRightPt: Float = vwF - 16.0
        var wallCenterOffPt: Float = 0.0
        var dissolveBotCols: Int = 0
        var dissolveBotAlpha: Float = 0.0
        var dissolveTopCols: Int = 0
        var dissolveTopAlpha: Float = 0.0

        if let zs = wall.zoomSession,
           let layIn = zs.layoutsByCols[zs.displayedCols],
           let scrollIn64 = zs.scrollYByCols[zs.displayedCols]
        {
            curScale = wall.activeDisplayedZoomScale(for: zs, vw: vwF, st: st)
            let projIn = wall.computeZoomLayerProjection(
                for: layIn,
                scrollY64: scrollIn64,
                scale: curScale,
                focal: zs.anchor,
                pinnedToTop: zs.pinnedToTop,
                source: zs.source,
                vw: vwF,
                vh: vhF,
                st: st
            )
            let gxF = Float(st.displayOptions.gapX)
            let cwIn = MetalWallHostView.cardWidthForExactCols(layIn.cols, vw: vwF, gx: gxF)
            let padXIn = MetalWallHostView.effectiveLayoutMetrics(
                viewportWidth: vwF, cardWidth: cwIn, baseGapX: gxF, baseGapY: gxF, baseCaptionH: 0
            ).padX
            wallLeftPt = projIn.anchorScreenX + (padXIn - projIn.anchorContentX) * projIn.scale
            wallRightPt = projIn.anchorScreenX + ((vwF - padXIn) - projIn.anchorContentX) * projIn.scale
            wallCenterOffPt = (wallLeftPt + wallRightPt) * 0.5 - vwF * 0.5
            let dwOpt = MetalWallHostView.zoomDissolveAlphaWeights(for: zs, now: nowT)
            if let dw = dwOpt {
                dissolveBotCols = dw.bottomCols
                dissolveBotAlpha = dw.bottomAlpha
                dissolveTopCols = dw.topCols
                dissolveTopAlpha = dw.topAlpha
            }
            let dissolveCov: Float = dwOpt?.combinedCoverageAlpha ?? 1.0
            let useOv = zs.useResidualMorph && zs.residualsActive && !wall.zoomScreenRectOverridesScratch.isEmpty
            let useAl = useOv && !wall.zoomCardAlphaScratch.isEmpty
            let yMarg = 340.0 / Double(max(0.20, projIn.scale))
            let minY = projIn.anchorContentY64 + (-yMarg - Double(projIn.anchorScreenY)) / Double(max(0.20, projIn.scale))
            let maxY = projIn.anchorContentY64 + (Double(vhF) + yMarg - Double(projIn.anchorScreenY)) / Double(max(0.20, projIn.scale))
            layIn.forEachVisibleRectV4(minY: minY, maxY: maxY) { _, r in
                let sr = useOv ? (wall.zoomScreenRectOverridesScratch[r.item_idx] ?? wall.projectCardScreenRect(r, using: projIn))
                               : wall.projectCardScreenRect(r, using: projIn)
                guard sr.y + sr.w > 0 && sr.y < vhF && sr.x + sr.z > 0 && sr.x < vwF else { return }
                cardRects[r.item_idx] = sr
                widthSum += sr.z
                let a: Float = useAl ? (wall.zoomCardAlphaScratch[r.item_idx] ?? 1.0) : dissolveCov
                alphaSum += a
                if a < 0.50 { hiddenCount += 1 }
            }
        } else if let lay = wall.activeLayout {
            let sy64 = wall.currentScrollY64
            lay.forEachVisibleRectV4(minY: sy64 - 40.0, maxY: sy64 + Double(vhF) + 40.0) { _, r in
                let sr = SIMD4<Float>(r.x, Float(r.y - sy64), r.w, r.h)
                guard sr.y + sr.w > 0 && sr.y < vhF && sr.x + sr.z > 0 && sr.x < vwF else { return }
                cardRects[r.item_idx] = sr
                widthSum += sr.z
                alphaSum += 1.0
            }
        }

        let cardCount = cardRects.count
        let avgCardAlpha: Float = cardCount > 0 ? (alphaSum / Float(cardCount)) : 1.0
        let hiddenRatio: Float = cardCount > 0 ? (Float(hiddenCount) / Float(cardCount)) : 0.0
        let meanCardW: Float = cardCount > 0 ? (widthSum / Float(cardCount)) : 0.0

        var maxJumpPt: Float = 0.0
        for (idx, sr) in cardRects {
            if let prev = prevCardRects[idx] {
                let cx0 = prev.x + prev.z * 0.5
                let cy0 = prev.y + prev.w * 0.5
                let cx1 = sr.x + sr.z * 0.5
                let cy1 = sr.y + sr.w * 0.5
                let d = hypotf(cx1 - cx0, cy1 - cy0)
                if d > maxJumpPt { maxJumpPt = d }
            }
        }

        var meanLuma: Double = 0.0
        var lumaStep: Double = 0.0
        var pixelFlashFrac: Double = 0.0

        if capturePixels {
            let bytesPerRow = widthPt * 4
            targetTex.getBytes(
                &pixelBuf,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, widthPt, heightPt),
                mipmapLevel: 0
            )
            // Subsample every 4th pixel in X & Y (240x150 = 36,000 real Metal pixels) for fast, exact full-frame luminance
            let step = 4
            let sampleW = widthPt / step
            let sampleH = heightPt / step
            let sampleTotal = sampleW * sampleH
            var curGrid = [Float](repeating: 0, count: sampleTotal)
            var sumL: Double = 0.0
            var flashCount = 0
            let hasPrev = (prevLumaGrid.count == sampleTotal)
            let wPt = widthPt
            let hPt = heightPt
            pixelBuf.withUnsafeBufferPointer { buf in
                var sIdx = 0
                var y = 0
                while y < hPt {
                    let rowOff = y * bytesPerRow
                    var x = 0
                    while x < wPt {
                        let off = rowOff + x * 4
                        let b = Float(buf[off]) * (1.0 / 255.0)
                        let g = Float(buf[off + 1]) * (1.0 / 255.0)
                        let r = Float(buf[off + 2]) * (1.0 / 255.0)
                        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                        curGrid[sIdx] = luma
                        sumL += Double(luma)
                        if hasPrev && abs(luma - prevLumaGrid[sIdx]) > 0.18 {
                            flashCount += 1
                        }
                        sIdx += 1
                        x += step
                    }
                    y += step
                }
            }
            meanLuma = sumL / Double(max(1, sampleTotal))
            if let prevL = prevMeanLuma {
                lumaStep = abs(meanLuma - prevL)
            }
            if hasPrev {
                pixelFlashFrac = Double(flashCount) / Double(max(1, sampleTotal))
            }
            prevLumaGrid = curGrid
            prevMeanLuma = meanLuma

            if let pngName = savePNGName, let dir = saveDir {
                saveCurrentBufferPNG(to: dir.appendingPathComponent(pngName))
            }
        }

        prevCardRects = cardRects
        prevMeanCardW = meanCardW
        prevWasZooming = isZooming
        prevOverlayAlpha = wall.overlayChromeAlpha

        let blankCards = renderer.lastFrameAudit.blankCards
        return ZoomFrameMetrics(
            frameIndex: 0,
            timeSec: nowT,
            isZooming: isZooming,
            displayedCols: displayedCols,
            renderedCols: renderedCols,
            scale: curScale,
            avgCardAlpha: avgCardAlpha,
            hiddenCardRatio: hiddenRatio,
            overlayAlpha: wall.overlayChromeAlpha,
            meanLuma: meanLuma,
            lumaStep: lumaStep,
            pixelFlashFrac: pixelFlashFrac,
            meanCardW: meanCardW,
            maxCardJumpPt: maxJumpPt,
            cardRects: cardRects,
            cardCount: cardCount,
            blankCards: blankCards,
            wallLeftPt: wallLeftPt,
            wallRightPt: wallRightPt,
            wallCenterOffsetPt: wallCenterOffPt,
            dissolveBotCols: dissolveBotCols,
            dissolveBotAlpha: dissolveBotAlpha,
            dissolveTopCols: dissolveTopCols,
            dissolveTopAlpha: dissolveTopAlpha
        )
    }

    func saveCurrentBufferPNG(to url: URL) {
        let bytesPerRow = widthPt * 4
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        let data = Data(pixelBuf)
        guard let provider = CGDataProvider(data: data as CFData),
              let cg = CGImage(
                  width: widthPt,
                  height: heightPt,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: bitmapInfo,
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(dest, cg, nil)
        CGImageDestinationFinalize(dest)
    }

    /// Runs a scenario action sequence and collects full strobe/tremor/completeness telemetry.
    func runScenario(
        id: String,
        title: String,
        monoDirection: Int = 0, // +1 = zooming in (cards get bigger), -1 = zooming out (cards get smaller), 0 = non-monotonic
        holdRange: Range<Int>? = nil,
        saveFlashPrefix: String? = nil,
        steps: (_ frameIdx: Int, _ wall: MetalWallHostView, _ harness: ZoomOffscreenHarness) async -> Bool // return false to stop early
    ) async -> ZoomScenarioReport {
        resetFrameDiffState()
        let baseline = renderOneFrame(dt: 1.0 / 120.0, capturePixels: true, savePNGName: nil)

        var prevDispCols = baseline.displayedCols
        var prevMeanW = baseline.meanCardW
        var prevLuma = baseline.meanLuma
        var prevLumaDelta: Double = 0.0
        var prevWasZooming = baseline.isZooming
        var prevOverlayCount = wall.renderer?.overlayShapeCountForAudit ?? 0
        var prevFrameRects = baseline.cardRects
        var prevWallLeft = baseline.wallLeftPt
        var prevWallRight = baseline.wallRightPt
        var prevWallCenterOff = baseline.wallCenterOffsetPt
        var prevWallCenterDelta: Float = 0.0

        var rungSwitches = 0
        var minAvgAlpha: Float = 1.0
        var maxHiddenRatio: Float = 0.0
        var maxLumaStep: Double = 0.0
        var maxPixelFlashFrac: Double = 0.0
        var lumaSignFlips = 0
        var commitOverlayDrop: Float = 0.0
        var maxScaleStepPct: Float = 0.0
        var monoReversals = 0
        var maxJumpPt: Float = 0.0
        var maxHorizCenterDriftPt: Float = 0.0
        var horizDirFlips = 0
        var maxEdgeSnapPt: Float = 0.0
        var holdMaxLumaStep: Double = 0.0
        var holdMaxFlash: Double = 0.0
        var holdRungSwitches = 0
        var inContinuousRelease = false
        var postReleaseSwitches = 0
        var postReleaseScalePct: Float = 0.0
        var postReleaseMaxLumaStep: Double = 0.0
        var commitTeleportPt: Float = 0.0
        var savedPNGs: [String] = []
        var totalFrames = 0

        for f in 0..<420 {
            let keepGoing = await steps(f, wall, self)
            if !keepGoing { break }
            // Yield MainActor (~2ms) so async zoomRungQueue completions & DispatchQueue.main.async blocks land authentically!
            try? await Task.sleep(nanoseconds: 2_000_000)

            let preFrameSettlingContinuous = (wall.zoomSession?.springTargetLogCols != nil)
                && (wall.zoomSession?.source != .animatedStep)
            if preFrameSettlingContinuous && !inContinuousRelease {
                inContinuousRelease = true
                if let zs = wall.zoomSession, let spLog = zs.springTargetLogCols {
                    let gx = Float(st.displayOptions.gapX)
                    let vwF = Float(widthPt)
                    let curUnit = MetalWallHostView.continuousTargetVisualUnitSize(
                        forLogCols: zs.renderedLogCols,
                        in: zs.minCols...zs.maxCols,
                        vw: vwF,
                        gx: gx,
                        mode: st.layoutMode
                    )
                    let finalCols = MetalWallHostView.nearestZoomRung(for: expf(spLog), in: zs.minCols...zs.maxCols)
                    let finalUnit = max(1.0, MetalWallHostView.visualUnitSize(forCols: finalCols, vw: vwF, gx: gx, mode: st.layoutMode))
                    postReleaseScalePct = abs((curUnit / finalUnit) - 1.0) * 100.0
                }
            }

            let m = renderOneFrame(dt: 1.0 / 120.0, capturePixels: true, savePNGName: nil)
            totalFrames += 1

            if m.displayedCols != prevDispCols {
                rungSwitches += 1
                if inContinuousRelease {
                    postReleaseSwitches += 1
                }
                if let hr = holdRange, hr.contains(f) {
                    holdRungSwitches += 1
                }
            }
            if inContinuousRelease && (m.isZooming || prevWasZooming) {
                if m.lumaStep > postReleaseMaxLumaStep { postReleaseMaxLumaStep = m.lumaStep }
            }
            if inContinuousRelease && !m.isZooming {
                inContinuousRelease = false
            }

            if m.avgCardAlpha < minAvgAlpha { minAvgAlpha = m.avgCardAlpha }
            if m.hiddenCardRatio > maxHiddenRatio { maxHiddenRatio = m.hiddenCardRatio }
            if m.lumaStep > maxLumaStep { maxLumaStep = m.lumaStep }
            if m.pixelFlashFrac > maxPixelFlashFrac { maxPixelFlashFrac = m.pixelFlashFrac }

            if let hr = holdRange, hr.contains(f) {
                if m.lumaStep > holdMaxLumaStep { holdMaxLumaStep = m.lumaStep }
                if m.pixelFlashFrac > holdMaxFlash { holdMaxFlash = m.pixelFlashFrac }
            }

            let curLumaDelta = m.meanLuma - prevLuma
            if abs(curLumaDelta) > 0.012 && abs(prevLumaDelta) > 0.012 && (curLumaDelta * prevLumaDelta < 0.0) {
                lumaSignFlips += 1
            }
            if abs(curLumaDelta) > 0.008 {
                prevLumaDelta = curLumaDelta
            }

            if prevMeanW > 1.0 && m.meanCardW > 1.0 {
                let ratio = m.meanCardW / prevMeanW
                let pct = abs(ratio - 1.0) * 100.0
                if pct > maxScaleStepPct { maxScaleStepPct = pct }
                if monoDirection > 0 && ratio < 0.985 { monoReversals += 1 }
                if monoDirection < 0 && ratio > 1.015 { monoReversals += 1 }
            }

            if m.maxCardJumpPt > maxJumpPt { maxJumpPt = m.maxCardJumpPt }

            let absCenterOff = abs(m.wallCenterOffsetPt)
            if absCenterOff > maxHorizCenterDriftPt { maxHorizCenterDriftPt = absCenterOff }
            let curCenterDelta = m.wallCenterOffsetPt - prevWallCenterOff
            if abs(curCenterDelta) > 2.0 && abs(prevWallCenterDelta) > 2.0 && (curCenterDelta * prevWallCenterDelta < 0.0) {
                horizDirFlips += 1
            }
            if abs(curCenterDelta) > 2.0 {
                prevWallCenterDelta = curCenterDelta
            }
            let edgeJump = max(abs(m.wallLeftPt - prevWallLeft), abs(m.wallRightPt - prevWallRight))
            if edgeJump > maxEdgeSnapPt { maxEdgeSnapPt = edgeJump }
            prevWallLeft = m.wallLeftPt
            prevWallRight = m.wallRightPt
            prevWallCenterOff = m.wallCenterOffsetPt

            // Commit transition check: last zoomSession != nil frame -> first settled zoomSession == nil frame
            let curOverlayCount = wall.renderer?.overlayShapeCountForAudit ?? 0
            if prevWasZooming && !m.isZooming {
                // Virtual card bodies & section headers must NOT drop or disappear on commit (`overlayShapeCount`
                // on the commit frame must preserve >= all virtual body primitives from the last zoom frame).
                let drop: Float = (prevOverlayCount > 0 && curOverlayCount < prevOverlayCount)
                    ? Float(prevOverlayCount - curOverlayCount) / Float(prevOverlayCount)
                    : 0.0
                if drop > commitOverlayDrop { commitOverlayDrop = drop }
                var maxTele: Float = 0.0
                for (idx, sr) in m.cardRects {
                    if let p = prevFrameRects[idx] {
                        let d = hypotf((sr.x + sr.z * 0.5) - (p.x + p.z * 0.5), (sr.y + sr.w * 0.5) - (p.y + p.w * 0.5))
                        if d > maxTele { maxTele = d }
                    }
                }
                if maxTele > commitTeleportPt { commitTeleportPt = maxTele }
            }

            // Save worst visual strobe evidence PNGs (capped at 4 per scenario)
            if let prefix = saveFlashPrefix, savedPNGs.count < 4,
               (m.hiddenCardRatio >= 0.25 || m.lumaStep >= 0.030 || m.pixelFlashFrac >= 0.20)
            {
                let name = String(format: "%@_f%03d_c%d_a%.2f_ls%.3f.png", prefix, f, m.displayedCols, m.avgCardAlpha, m.lumaStep)
                if let dir = saveDir {
                    saveCurrentBufferPNG(to: dir.appendingPathComponent(name))
                    savedPNGs.append(name)
                }
            }

            prevDispCols = m.displayedCols
            prevMeanW = m.meanCardW
            prevLuma = m.meanLuma
            prevWasZooming = m.isZooming
            prevOverlayCount = curOverlayCount
            prevFrameRects = m.cardRects
        }

        // Audit final settled layout completeness
        let settledLay = wall.activeLayout
        let settledCols = settledLay?.cols ?? 0
        let settledEffCols = MetalWallHostView.effectiveDisplayedCols(for: settledLay, mode: st.layoutMode, fallbackCols: settledCols)
        let settledHudCols = st.hudState.liveZoomCols ?? MetalWallHostView.effectiveDisplayedCols(for: settledLay, mode: st.layoutMode, fallbackCols: st.layoutCols)
        var settledOverlap: Float = 0.0
        var settledOOB = 0
        var settledBlank = 0

        if let lay = settledLay {
            let finalM = renderOneFrame(dt: 1.0 / 120.0, capturePixels: true, savePNGName: nil)
            settledBlank = finalM.blankCards
            let gx = Float(st.displayOptions.gapX)
            let padX = MetalWallHostView.effectiveLayoutMetrics(
                viewportWidth: Float(widthPt),
                cardWidth: MetalWallHostView.cardWidthForExactCols(lay.cols, vw: Float(widthPt), gx: gx),
                baseGapX: gx,
                baseGapY: Float(st.displayOptions.gapY),
                baseCaptionH: st.displayOptions.captionHeight
            ).padX
            let rectsArr = Array(finalM.cardRects.values)
            for r in rectsArr {
                if r.x < padX - 2.0 || (r.x + r.z) > Float(widthPt) - padX + 2.0 {
                    settledOOB += 1
                }
            }
            for i in 0..<rectsArr.count {
                for j in (i + 1)..<rectsArr.count {
                    let ov = MetalWallHostView.rectOverlapRatio(rectsArr[i], rectsArr[j])
                    if ov > settledOverlap { settledOverlap = ov }
                }
            }
        }

        return ZoomScenarioReport(
            id: id,
            title: title,
            frames: totalFrames,
            rungSwitches: rungSwitches,
            minAvgCardAlpha: minAvgAlpha,
            maxHiddenCardRatio: maxHiddenRatio,
            maxLumaStep: maxLumaStep,
            maxPixelFlashFrac: maxPixelFlashFrac,
            lumaSignFlips: lumaSignFlips,
            commitOverlayDrop: commitOverlayDrop,
            maxVisualScaleStepPct: maxScaleStepPct,
            monoScaleReversals: monoReversals,
            maxCardJumpPt: maxJumpPt,
            maxHorizCenterDriftPt: maxHorizCenterDriftPt,
            horizDirFlips: horizDirFlips,
            maxEdgeSnapPt: maxEdgeSnapPt,
            holdMaxLumaStep: holdMaxLumaStep,
            holdMaxPixelFlashFrac: holdMaxFlash,
            holdRungSwitches: holdRungSwitches,
            postReleaseSwitches: postReleaseSwitches,
            postReleaseScalePct: postReleaseScalePct,
            postReleaseMaxLumaStep: postReleaseMaxLumaStep,
            commitTeleportPt: commitTeleportPt,
            settledCols: settledCols,
            settledEffectiveCols: settledEffCols,
            settledHudCols: settledHudCols,
            settledMaxOverlapPct: settledOverlap * 100.0,
            settledOutOfBounds: settledOOB,
            settledBlankCards: settledBlank,
            savedFlashFrames: savedPNGs
        )
    }
}

/// Helper to create a realistic synthetic `NSEvent` scroll wheel event for `handleModifierScrollZoom`.
private func makeSyntheticModifierScrollEvent(
    deltaY: Double,
    precise: Bool,
    phase: NSEvent.Phase,
    windowPoint: CGPoint,
    windowNumber: Int
) -> NSEvent? {
    let cg = CGEvent(
        scrollWheelEvent2Source: nil,
        units: precise ? .pixel : .line,
        wheelCount: 1,
        wheel1: Int32(deltaY.rounded()),
        wheel2: 0,
        wheel3: 0
    )
    cg?.flags = .maskCommand
    cg?.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: deltaY)
    cg?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: deltaY)
    cg?.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
    let rawPhase: Int64
    switch phase {
    case .began: rawPhase = 1      // kCGScrollPhaseBegan
    case .changed: rawPhase = 2    // kCGScrollPhaseChanged
    case .ended: rawPhase = 4      // kCGScrollPhaseEnded
    case .cancelled: rawPhase = 8  // kCGScrollPhaseCancelled
    default: rawPhase = 0
    }
    cg?.setIntegerValueField(.scrollWheelEventScrollPhase, value: rawPhase)
    guard let cg, let ev = NSEvent(cgEvent: cg) else { return nil }
    return ev
}

private struct ZoomBranchAuditExecutionResult {
    let catalogTotal: Int
    let matchedScenarios: Int
    let passedScenarios: Int
    let failedSevere: Int
    let failedScenarioIDs: [String]
    let summary: String
}

@MainActor
private func executeZoomBranchAudit(
    outDir: String?,
    scenarioFilters: [String]?,
    tempRootOverride: URL?,
    emitTable: Bool
) async throws -> ZoomBranchAuditExecutionResult {
    let filters = normalizeZoomScenarioFilters(scenarioFilters)
    if !filters.isEmpty {
        let matchedCatalog = kZoomBranchAuditCatalog.filter {
            zoomScenarioMatchesFilter(id: $0.id, title: $0.title, filters: filters)
        }
        if matchedCatalog.isEmpty {
            let msg = "scenario filter '\(filters.joined(separator: ","))' matched 0/\(kZoomBranchAuditCatalog.count) scenarios"
            return ZoomBranchAuditExecutionResult(
                catalogTotal: kZoomBranchAuditCatalog.count,
                matchedScenarios: 0,
                passedScenarios: 0,
                failedSevere: 0,
                failedScenarioIDs: [],
                summary: msg
            )
        }
    }

    E2EProbeUtil.ensureHeadlessAppKit()

    let saveURL: URL?
    let jsonReportURL: URL?
    if let outDir, !outDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        if outDir.lowercased().hasSuffix(".json") {
            let jURL = URL(fileURLWithPath: outDir)
            try? FileManager.default.createDirectory(at: jURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            saveURL = nil
            jsonReportURL = jURL
        } else {
            let dirURL = URL(fileURLWithPath: outDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            saveURL = dirURL
            jsonReportURL = dirURL.appendingPathComponent("zoom_branch_audit.json")
        }
    } else {
        saveURL = nil
        jsonReportURL = nil
    }

    let tmpRoot: URL
    let manageStateDir: Bool
    if let tempRootOverride {
        tmpRoot = tempRootOverride.appendingPathComponent(
            "zoom_branch_audit_\(UUID().uuidString.prefix(8))",
            isDirectory: true
        )
        manageStateDir = false
    } else {
        tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("trove_zoom_branch_audit_\(ProcessInfo.processInfo.processIdentifier)_\(UUID().uuidString.prefix(8))", isDirectory: true)
        manageStateDir = true
    }
    try? FileManager.default.removeItem(at: tmpRoot)
    try? FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }

    let prevStateDir: String? = manageStateDir ? getenv("TROVE_STATE_DIR").map { String(cString: $0) } : nil
    if manageStateDir {
        let stateDir = tmpRoot.appendingPathComponent("state", isDirectory: true)
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        setenv("TROVE_STATE_DIR", stateDir.path, 1)
    }
    defer {
        if manageStateDir {
            if let prevStateDir {
                setenv("TROVE_STATE_DIR", prevStateDir, 1)
            } else {
                unsetenv("TROVE_STATE_DIR")
            }
        }
    }

    // 1. Build a rich 48-item library (mix of vivid photos + 6 virtual inline assets, matching real Demo Library density)
    let srcDir = tmpRoot.appendingPathComponent("src", isDirectory: true)
    try? FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
    let sizes: [(Int, Int)] = [(640, 480), (480, 640), (720, 405), (500, 500), (600, 420)]
    var imgPaths: [String] = []
    for i in 0..<42 {
        let (w, h) = sizes[i % sizes.count]
        let url = srcDir.appendingPathComponent(String(format: "photo_%02d.png", i))
        // Deliberately vivid/dark colors so any white/light-mode alpha=0 flash creates unmistakable pixel luma spikes!
        let r = UInt8(35 + (i * 47) % 130)
        let g = UInt8(30 + (i * 67) % 110)
        let b = UInt8(40 + (i * 89) % 140)
        _ = E2EProbeUtil.writeSyntheticImage(to: url, width: w, height: h, r: r, g: g, b: b, type: .png)
        imgPaths.append(url.path)
    }

    let libURL = tmpRoot.appendingPathComponent("ZoomAudit48.trovelib", isDirectory: true)
    let (st, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, name: "ZoomAudit48")
    defer {
        st.ingestManager.shutdown()
        st.libraryWatcher?.stop()
    }
    _ = E2EProbeUtil.importFiles(imgPaths, into: st)
    // Add 6 authentic virtual inline assets (`virtual.create`) at the top of the wall to test H-A2
    for v in 0..<6 {
        if v % 2 == 0 {
            _ = lib.runAction(
                name: "virtual.create",
                params: [
                    "payload_kind": "prompt_template",
                    "name": "0\(v)_Prompt_Card_\(v)",
                    "body_text": "# Studio Key Light \(v)\nSoftbox double-scrim editorial lighting study with rich tonal rolloff.",
                    "star": 4,
                    "force": true,
                ],
                dryRun: false,
                journalDir: st.journalDir
            )
        } else {
            _ = lib.runAction(
                name: "virtual.create",
                params: [
                    "payload_kind": "palette",
                    "name": "0\(v)_Swatch_Card_\(v)",
                    "body_json": ["colors": ["#23395B", "#406E8E", "#8EA8C3", "#CBF7ED", "#161925"]],
                    "star": 5,
                    "force": true,
                ],
                dryRun: false,
                journalDir: st.journalDir
            )
        }
    }
    // Pin deterministic name-ascending order so same-millisecond `btime` imports/virtual creates never shuffle via random UUIDs.
    st.sortField = .name
    st.sortDirection = .asc
    st.refreshSummary()
    st.runQueryAndLayout()

    let harness = try ZoomOffscreenHarness(st: st, lib: lib, isDark: false, saveDir: saveURL)
    defer { harness.teardown() }

    harness.setLayout(mode: .justified, cols: 5)
    await harness.warmUpTextures(libPath: libURL.path)

    let winCenter = CGPoint(x: 480, y: 300)
    let winOffCenter = CGPoint(x: 680, y: 340)
    let range960 = MetalWallHostView.columnRange(forViewportWidth: 960.0, gapX: Float(st.displayOptions.gapX))
    let norm2 = Float(MetalWallHostView.normalizedZoom(forCols: 2, range: range960))
    let norm3 = Float(MetalWallHostView.normalizedZoom(forCols: 3, range: range960))
    let norm4 = Float(MetalWallHostView.normalizedZoom(forCols: 4, range: range960))
    let norm428 = Float(MetalWallHostView.normalizedZoom(forFloatCols: 4.28, range: range960))
    let norm5 = Float(MetalWallHostView.normalizedZoom(forCols: 5, range: range960))
    let norm6 = Float(MetalWallHostView.normalizedZoom(forCols: 6, range: range960))
    let norm7 = Float(MetalWallHostView.normalizedZoom(forCols: 7, range: range960))
    let norm10 = Float(MetalWallHostView.normalizedZoom(forCols: 10, range: range960))
    let normMid56 = (norm5 + norm6) * 0.5 + 0.002
    let exactMid56 = (norm5 + norm6) * 0.5

    var reports: [ZoomScenarioReport] = []

    @MainActor
    func runIfMatched(
        id: String,
        title: String,
        mode: WallLayoutMode,
        cols: Int,
        scrollFraction: Double = 0.0,
        monoDirection: Int = 0,
        holdRange: Range<Int>? = nil,
        saveFlashPrefix: String? = nil,
        steps: (_ frameIdx: Int, _ wall: MetalWallHostView, _ harness: ZoomOffscreenHarness) async -> Bool
    ) async {
        guard zoomScenarioMatchesFilter(id: id, title: title, filters: filters) else { return }
        harness.setLayout(mode: mode, cols: cols, scrollFraction: scrollFraction)
        reports.append(await harness.runScenario(
            id: id,
            title: title,
            monoDirection: monoDirection,
            holdRange: holdRange,
            saveFlashPrefix: saveFlashPrefix,
            steps: steps
        ))
    }

    // ============================================================
    // BRANCH B1: Input Modality x Speed (Fast vs Slow)
    // ============================================================

    // B1.1a: Fast Pinch Zoom-In (8 -> 2 cols over ~240ms = 28 frames, then release & settle)
    await runIfMatched(
        id: "B1.1a", title: "Pinch fast zoom-in (8 -> 2 cols)",
        mode: .justified, cols: 8,
        monoDirection: +1, saveFlashPrefix: "B1_1a_pinch_fast_in"
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: 0.05, windowPoint: winOffCenter, phase: .began)
        } else if f < 28 {
            w.simulateLiveMagnify(delta: 0.052, windowPoint: winOffCenter, phase: .changed)
        } else if f == 28 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winOffCenter, phase: .ended)
        } else if f > 120 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B1.1b: Fast Pinch Zoom-Out (2 -> 10 cols over ~240ms)
    await runIfMatched(
        id: "B1.1b", title: "Pinch fast zoom-out (2 -> 10 cols)",
        mode: .justified, cols: 2,
        monoDirection: -1, saveFlashPrefix: "B1_1b_pinch_fast_out"
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: -0.05, windowPoint: winOffCenter, phase: .began)
        } else if f < 30 {
            w.simulateLiveMagnify(delta: -0.055, windowPoint: winOffCenter, phase: .changed)
        } else if f == 30 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winOffCenter, phase: .ended)
        } else if f > 130 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B1.2a: Slow Pinch Zoom-In (5 -> 4 cols over 100 frames)
    await runIfMatched(
        id: "B1.2a", title: "Pinch slow crawl zoom-in (5 -> 4 cols)",
        mode: .justified, cols: 5,
        monoDirection: +1, saveFlashPrefix: "B1_2a_pinch_slow_in"
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: 0.0025, windowPoint: winCenter, phase: .began)
        } else if f < 95 {
            w.simulateLiveMagnify(delta: 0.0025, windowPoint: winCenter, phase: .changed)
        } else if f == 95 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
        } else if f > 180 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B1.2b: Slow Pinch Zoom-Out (4 -> 5 cols over 100 frames)
    await runIfMatched(
        id: "B1.2b", title: "Pinch slow crawl zoom-out (4 -> 5 cols)",
        mode: .justified, cols: 4,
        monoDirection: -1, saveFlashPrefix: "B1_2b_pinch_slow_out"
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: -0.0025, windowPoint: winCenter, phase: .began)
        } else if f < 95 {
            w.simulateLiveMagnify(delta: -0.0025, windowPoint: winCenter, phase: .changed)
        } else if f == 95 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
        } else if f > 180 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B1.3: Cmd + Smooth Trackpad Scroll (fast out then slow in)
    await runIfMatched(
        id: "B1.3", title: "Cmd+TrackpadScroll fast zoom-out (4 -> 7 cols)",
        mode: .justified, cols: 4,
        monoDirection: -1, saveFlashPrefix: "B1_3_cmd_scroll"
    ) { f, w, h in
        if f == 0, let ev = makeSyntheticModifierScrollEvent(deltaY: -6.0, precise: true, phase: .began, windowPoint: winCenter, windowNumber: h.window.windowNumber) {
            _ = w.handleModifierScrollZoom(ev)
        } else if f < 22, let ev = makeSyntheticModifierScrollEvent(deltaY: -5.5, precise: true, phase: .changed, windowPoint: winCenter, windowNumber: h.window.windowNumber) {
            _ = w.handleModifierScrollZoom(ev)
        } else if f == 22, let ev = makeSyntheticModifierScrollEvent(deltaY: 0.0, precise: true, phase: .ended, windowPoint: winCenter, windowNumber: h.window.windowNumber) {
            _ = w.handleModifierScrollZoom(ev)
        } else if f > 120 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B1.4: Cmd + Discrete Mouse Wheel rapid clicks (5 -> 2)
    await runIfMatched(
        id: "B1.4", title: "Cmd+DiscreteWheel rapid clicks (5 -> 2 cols)",
        mode: .justified, cols: 5,
        monoDirection: +1, saveFlashPrefix: "B1_4_discrete_wheel"
    ) { f, w, _ in
        if f == 0 || f == 6 || f == 12 {
            w.stepZoomColumns(-1, atWindowPoint: winOffCenter)
        } else if f > 100 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B1.5a: Bottom HUD Slider slow drag (3 -> 7 cols)
    await runIfMatched(
        id: "B1.5a", title: "HUD Slider slow drag (3 -> 7 cols)",
        mode: .justified, cols: 3,
        monoDirection: -1, saveFlashPrefix: "B1_5a_slider_slow"
    ) { f, w, _ in
        if f < 80 {
            let t = Float(f) / 79.0
            let n = norm3 + (norm7 - norm3) * t
            w.setLiveZoomNormalized(n, isEnded: false)
        } else if f == 80 {
            w.setLiveZoomNormalized(norm7, isEnded: true)
        } else if f > 160 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B1.5b: Bottom HUD Slider fast sweep (2 -> 10 -> 3)
    await runIfMatched(
        id: "B1.5b", title: "HUD Slider fast sweep (2 -> 10 -> 3 cols)",
        mode: .justified, cols: 2,
        monoDirection: 0, saveFlashPrefix: "B1_5b_slider_fast"
    ) { f, w, _ in
        if f < 20 {
            let t = Float(f) / 19.0
            w.setLiveZoomNormalized(norm2 + (norm10 - norm2) * t, isEnded: false)
        } else if f < 40 {
            let t = Float(f - 20) / 19.0
            w.setLiveZoomNormalized(norm10 + (norm3 - norm10) * t, isEnded: false)
        } else if f == 40 {
            w.setLiveZoomNormalized(norm3, isEnded: true)
        } else if f > 120 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B1.6: Keyboard Cmd= rapid re-entrant taps (6 -> 5 -> 4 -> 3 every 42ms)
    await runIfMatched(
        id: "B1.6", title: "Keyboard Cmd= rapid taps (6 -> 3 cols)",
        mode: .justified, cols: 6,
        monoDirection: +1, saveFlashPrefix: "B1_6_kbd_rapid"
    ) { f, w, _ in
        if f == 0 || f == 5 || f == 10 {
            w.stepZoomColumns(-1)
        } else if f > 100 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // ============================================================
    // BRANCH B2: Hold Stationary Without Releasing (600 ms hold)
    // ============================================================

    // B2.1: Pinch held still inside rung (4.80 cols) for 72 frames (600 ms)
    await runIfMatched(
        id: "B2.1", title: "Hold pinch inside rung (4.80 cols, 600ms)",
        mode: .justified, cols: 5,
        holdRange: 18..<90
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: 0.04, windowPoint: winCenter, phase: .began)
        } else if f < 90 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .changed)
        } else if f == 90 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
        } else if f > 160 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B2.2: Pinch held still right before rung boundary (~4.52 cols) for 600ms
    await runIfMatched(
        id: "B2.2", title: "Hold pinch right before boundary (4.52 cols)",
        mode: .justified, cols: 5,
        holdRange: 20..<92
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: 0.02, windowPoint: winCenter, phase: .began)
        } else if f < 6 {
            w.simulateLiveMagnify(delta: 0.016, windowPoint: winCenter, phase: .changed) // total ~0.10 -> ln(5)-0.10 = ln(4.52)
        } else if f < 92 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .changed)
        } else if f == 92 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
        } else if f > 170 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B2.3: Pinch held still right after crossing boundary (~4.40 cols) for 600ms
    await runIfMatched(
        id: "B2.3", title: "Hold pinch right after boundary (4.40 cols)",
        mode: .justified, cols: 5,
        holdRange: 30..<102, saveFlashPrefix: "B2_3_hold_after_cross"
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: 0.022, windowPoint: winCenter, phase: .began)
        } else if f < 7 {
            w.simulateLiveMagnify(delta: 0.018, windowPoint: winCenter, phase: .changed) // total ~0.13 -> ln(4.39)
        } else if f < 102 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .changed)
        } else if f == 102 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
        } else if f > 180 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B2.4: Slider held still near midpoint for 600ms
    await runIfMatched(
        id: "B2.4", title: "Hold HUD slider near 5/6 midpoint (600ms)",
        mode: .justified, cols: 5,
        holdRange: 20..<92
    ) { f, w, _ in
        if f < 92 {
            w.setLiveZoomNormalized(normMid56, isEnded: false)
        } else if f == 92 {
            w.setLiveZoomNormalized(normMid56, isEnded: true)
        } else if f > 160 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B2.5: Cmd+Scroll pause >160ms then resume (real wall-clock sleep to exercise 150ms settle timer!)
    await runIfMatched(
        id: "B2.5", title: "Cmd+Scroll pause 180ms then resume",
        mode: .justified, cols: 5,
        saveFlashPrefix: "B2_5_scroll_pause_resume"
    ) { f, w, h in
        if f == 0, let ev = makeSyntheticModifierScrollEvent(deltaY: 4.0, precise: true, phase: .began, windowPoint: winCenter, windowNumber: h.window.windowNumber) {
            _ = w.handleModifierScrollZoom(ev)
        } else if f < 8, let ev = makeSyntheticModifierScrollEvent(deltaY: 4.0, precise: true, phase: .changed, windowPoint: winCenter, windowNumber: h.window.windowNumber) {
            _ = w.handleModifierScrollZoom(ev)
        } else if f == 12 {
            // Real 180ms pause so DispatchQueue.main.asyncAfter(0.15) fires!
            try? await Task.sleep(nanoseconds: 185_000_000)
        } else if f >= 16 && f < 24, let ev = makeSyntheticModifierScrollEvent(deltaY: 4.0, precise: true, phase: f == 16 ? .began : .changed, windowPoint: winCenter, windowNumber: h.window.windowNumber) {
            _ = w.handleModifierScrollZoom(ev)
        } else if f == 24, let ev = makeSyntheticModifierScrollEvent(deltaY: 0.0, precise: true, phase: .ended, windowPoint: winCenter, windowNumber: h.window.windowNumber) {
            _ = w.handleModifierScrollZoom(ev)
        } else if f > 120 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // ============================================================
    // BRANCH B3: Repeated Back-and-Forth Small Oscillation
    // ============================================================

    // B3.1: Within-rung oscillation (zoom-in side: 4.70 <-> 4.92 cols x 6 cycles, never crosses 5->4)
    await runIfMatched(
        id: "B3.1", title: "Oscillate inside rung zoom-in side (4.70<->4.92)",
        mode: .justified, cols: 5
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: 0.035, windowPoint: winCenter, phase: .began)
        } else if f < 120 {
            let d: Float = ((f / 10) % 2 == 0) ? 0.003 : -0.003
            w.simulateLiveMagnify(delta: d, windowPoint: winCenter, phase: .changed)
        } else if f == 120 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
        } else if f > 190 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B3.2: Within-rung oscillation (zoom-out side: 5.08 <-> 5.38 cols x 6 cycles, tests 1.0x clamp dead zone!)
    await runIfMatched(
        id: "B3.2", title: "Oscillate inside rung zoom-out side (5.08<->5.38)",
        mode: .justified, cols: 5
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: -0.04, windowPoint: winCenter, phase: .began)
        } else if f < 120 {
            let d: Float = ((f / 10) % 2 == 0) ? -0.004 : 0.004
            w.simulateLiveMagnify(delta: d, windowPoint: winCenter, phase: .changed)
        } else if f == 120 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
        } else if f > 190 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B3.3: Cross-boundary small oscillation (Pinch ±2% straddling 4<->5 boundary x 6 cycles!)
    await runIfMatched(
        id: "B3.3", title: "Pinch small oscillation ACROSS 4<->5 boundary",
        mode: .justified, cols: 5,
        saveFlashPrefix: "B3_3_osc_cross_45"
    ) { f, w, _ in
        if f == 0 {
            // Move right onto 4<->5 midpoint (~ln(4.47), delta = +0.112)
            w.simulateLiveMagnify(delta: 0.112, windowPoint: winCenter, phase: .began)
        } else if f < 120 {
            // Oscillate ±0.030 (±3% in log space) every 10 frames across the midpoint
            let d: Float = ((f / 10) % 2 == 0) ? 0.006 : -0.006
            w.simulateLiveMagnify(delta: d, windowPoint: winCenter, phase: .changed)
        } else if f == 120 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
        } else if f > 190 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B3.4: High-density micro-tremor across 9<->10 boundary (±0.8%!)
    await runIfMatched(
        id: "B3.4", title: "Pinch ±0.8% micro-tremor ACROSS 9<->10 boundary",
        mode: .justified, cols: 10,
        saveFlashPrefix: "B3_4_osc_cross_910"
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: 0.053, windowPoint: winCenter, phase: .began)
        } else if f < 120 {
            let d: Float = ((f / 8) % 2 == 0) ? 0.0022 : -0.0022
            w.simulateLiveMagnify(delta: d, windowPoint: winCenter, phase: .changed)
        } else if f == 120 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
        } else if f > 190 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B3.5: Slider ±0.8% wiggle across 5<->6 midpoint (ZERO hysteresis test!)
    await runIfMatched(
        id: "B3.5", title: "HUD Slider 1-2px wiggle ACROSS 5<->6 midpoint",
        mode: .justified, cols: 5,
        saveFlashPrefix: "B3_5_slider_wiggle"
    ) { f, w, _ in
        if f < 96 {
            let offset: Float = ((f / 6) % 2 == 0) ? 0.008 : -0.008
            w.setLiveZoomNormalized(exactMid56 + offset, isEnded: false)
        } else if f == 96 {
            w.setLiveZoomNormalized(exactMid56 + 0.008, isEnded: true)
        } else if f > 170 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B3.6: Keyboard Cmd= / Cmd- mid-flight alternating reversal
    await runIfMatched(
        id: "B3.6", title: "Keyboard Cmd=/Cmd- mid-flight alternating reversal",
        mode: .justified, cols: 5,
        saveFlashPrefix: "B3_6_kbd_reverse"
    ) { f, w, _ in
        if f == 0 || f == 12 || f == 24 { w.stepZoomColumns(-1) }
        else if f == 6 || f == 18 || f == 30 { w.stepZoomColumns(1) }
        else if f > 120 && w.zoomSession == nil { return false }
        return true
    }

    // B3.7: Pinch ±3% oscillating DIRECTLY across integer boundary 5.0 (4.85 <-> 5.15 cols)
    await runIfMatched(
        id: "B3.7", title: "Pinch ±3% oscillation ACROSS integer 5.0 (4.85<->5.15)",
        mode: .justified, cols: 5,
        saveFlashPrefix: "B3_7_osc_int5"
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: -0.025, windowPoint: winCenter, phase: .began)
        } else if f < 120 {
            let d: Float = ((f / 10) % 2 == 0) ? 0.0055 : -0.0055
            w.simulateLiveMagnify(delta: d, windowPoint: winCenter, phase: .changed)
        } else if f == 120 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
        } else if f > 190 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // ============================================================
    // BRANCH B4: Settle & Final Arrangement Completeness
    // ============================================================

    // B4.1: Release from mid-rung (4.68 cols) -> settle back to 5 cols
    await runIfMatched(
        id: "B4.1", title: "Release mid-rung (4.68 -> settle 5 cols)",
        mode: .justified, cols: 5
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: 0.066, windowPoint: winCenter, phase: .began)
        } else if f == 10 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
        } else if f > 100 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B4.2: Rubber-band over-zoom (< minCols) & over-shrink (> maxCols) release
    await runIfMatched(
        id: "B4.2", title: "Rubber-band over-zoom past 1 col & release",
        mode: .justified, cols: 1
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: 0.12, windowPoint: winCenter, phase: .began)
        } else if f < 10 {
            w.simulateLiveMagnify(delta: 0.05, windowPoint: winCenter, phase: .changed)
        } else if f == 10 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
        } else if f > 100 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B4.3: Mid-scroll & bottom-of-wall zoom + release (tests commitTeleportPt!)
    await runIfMatched(
        id: "B4.3", title: "Mid-scroll (65%) zoom-in (5 -> 3) & commit settle",
        mode: .justified, cols: 5, scrollFraction: 0.65,
        monoDirection: +1, saveFlashPrefix: "B4_3_midscroll_commit"
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: 0.04, windowPoint: winOffCenter, phase: .began)
        } else if f < 14 {
            w.simulateLiveMagnify(delta: 0.038, windowPoint: winOffCenter, phase: .changed)
        } else if f == 14 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winOffCenter, phase: .ended)
        } else if f > 120 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B4.4: Post-release WYSIWYG — Pinch OUT 4 -> 4.25 cols & calm release (must NOT reverse-reflow!)
    await runIfMatched(
        id: "B4.4", title: "Release pinch-out early rung (4 -> 4.25, 0 reflow)",
        mode: .justified, cols: 4,
        saveFlashPrefix: "B4_4_rel_out_425"
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: -0.02, windowPoint: winOffCenter, phase: .began)
        } else if f < 8 {
            w.simulateLiveMagnify(delta: -0.006, windowPoint: winOffCenter, phase: .changed)
        } else if f == 12 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winOffCenter, phase: .ended)
        } else if f > 100 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B4.5: Post-release WYSIWYG — Pinch IN 5 -> 4.10 cols & calm release (must NOT late-reflow!)
    await runIfMatched(
        id: "B4.5", title: "Release pinch-in mid rung (5 -> 4.10, 0 reflow)",
        mode: .justified, cols: 5,
        saveFlashPrefix: "B4_5_rel_in_410"
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: 0.03, windowPoint: winOffCenter, phase: .began)
        } else if f < 12 {
            w.simulateLiveMagnify(delta: 0.0155, windowPoint: winOffCenter, phase: .changed)
        } else if f == 16 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winOffCenter, phase: .ended)
        } else if f > 100 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B4.6: Post-release WYSIWYG — Pinch OUT 2 -> 2.25 cols & calm release (0 reverse reflow, small scale settle)
    await runIfMatched(
        id: "B4.6", title: "Release pinch-out low cols (2 -> 2.25, 0 reflow)",
        mode: .justified, cols: 2,
        saveFlashPrefix: "B4_6_rel_out_225"
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: -0.02, windowPoint: winOffCenter, phase: .began)
        } else if f < 10 {
            w.simulateLiveMagnify(delta: -0.011, windowPoint: winOffCenter, phase: .changed)
        } else if f == 14 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winOffCenter, phase: .ended)
        } else if f > 100 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B4.7: Post-release — HUD Slider drag 4 -> 4.28 & release (0 reflow + 0 top-edge vertical teleport)
    await runIfMatched(
        id: "B4.7", title: "Release HUD slider early rung (4 -> 4.28, 0 reflow)",
        mode: .justified, cols: 4,
        saveFlashPrefix: "B4_7_rel_slider_428"
    ) { f, w, _ in
        if f < 16 {
            let t = Float(f) / 15.0
            w.setLiveZoomNormalized(norm4 + (norm428 - norm4) * t, isEnded: false)
        } else if f == 16 {
            w.setLiveZoomNormalized(norm428, isEnded: true)
        } else if f > 100 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // ============================================================
    // BRANCH B5: Layout Modes, Macro Density (>14), Dark Mode
    // ============================================================

    // B5.1a: Masonry mode pinch 5 -> 3 cols
    await runIfMatched(
        id: "B5.1a", title: "Masonry mode pinch (5 -> 3 cols)",
        mode: .masonry, cols: 5,
        monoDirection: +1, saveFlashPrefix: "B5_1a_masonry"
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: 0.04, windowPoint: winCenter, phase: .began)
        } else if f < 14 {
            w.simulateLiveMagnify(delta: 0.038, windowPoint: winCenter, phase: .changed)
        } else if f == 14 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
        } else if f > 120 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B5.1b: Grid mode pinch 5 -> 8 cols
    await runIfMatched(
        id: "B5.1b", title: "Grid mode pinch (5 -> 8 cols)",
        mode: .grid, cols: 5,
        monoDirection: -1, saveFlashPrefix: "B5_1b_grid"
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: -0.04, windowPoint: winCenter, phase: .began)
        } else if f < 14 {
            w.simulateLiveMagnify(delta: -0.036, windowPoint: winCenter, phase: .changed)
        } else if f == 14 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
        } else if f > 120 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B5.2: Macro density crossing (10 -> 18 -> 10 cols across cols==14 boundary)
    await runIfMatched(
        id: "B5.2", title: "Macro density cross (10 -> 18 -> 10 across cols=14)",
        mode: .masonry, cols: 10,
        saveFlashPrefix: "B5_2_macro_cross"
    ) { f, w, _ in
        if f == 0 {
            w.simulateLiveMagnify(delta: -0.05, windowPoint: winCenter, phase: .began)
        } else if f < 16 {
            w.simulateLiveMagnify(delta: -0.045, windowPoint: winCenter, phase: .changed)
        } else if f < 32 {
            w.simulateLiveMagnify(delta: 0.045, windowPoint: winCenter, phase: .changed)
        } else if f == 32 {
            w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
        } else if f > 130 && w.zoomSession == nil {
            return false
        }
        return true
    }

    // B5.3: Dark Mode pinch 5 -> 3 + commit (checks dark flash contrast & virtual card drop)
    if zoomScenarioMatchesFilter(
        id: "B5.3",
        title: "Dark Mode pinch (5 -> 3 cols) + virtual card commit",
        filters: filters
    ) {
        let darkHarness = try ZoomOffscreenHarness(st: st, lib: lib, isDark: true, saveDir: saveURL)
        defer {
            darkHarness.teardown()
            st.wallView = harness.wall
        }
        darkHarness.setLayout(mode: .justified, cols: 5)
        await darkHarness.warmUpTextures(libPath: libURL.path)
        reports.append(await darkHarness.runScenario(
            id: "B5.3", title: "Dark Mode pinch (5 -> 3 cols) + virtual card commit",
            monoDirection: +1, saveFlashPrefix: "B5_3_dark_pinch"
        ) { f, w, _ in
            if f == 0 {
                w.simulateLiveMagnify(delta: 0.04, windowPoint: winCenter, phase: .began)
            } else if f < 14 {
                w.simulateLiveMagnify(delta: 0.038, windowPoint: winCenter, phase: .changed)
            } else if f == 14 {
                w.simulateLiveMagnify(delta: 0.0, windowPoint: winCenter, phase: .ended)
            } else if f > 120 && w.zoomSession == nil {
                return false
            }
            return true
        })
    }

    // B5.4: Simulated 500k async rung prebuild path (forces off-main zoomRungQueue, verifies 0 commit teleport!)
    if zoomScenarioMatchesFilter(
        id: "B5.4",
        title: "Async 500k prebuild path pinch (5 -> 2 cols) + settle",
        filters: filters
    ) {
        st.wallView = harness.wall
        harness.setLayout(mode: .justified, cols: 5)
        harness.wall.forceAsyncZoomRungPrebuild = true
        defer { harness.wall.forceAsyncZoomRungPrebuild = false }
        reports.append(await harness.runScenario(
            id: "B5.4", title: "Async 500k prebuild path pinch (5 -> 2 cols) + settle",
            monoDirection: +1, saveFlashPrefix: "B5_4_async_500k"
        ) { f, w, _ in
            if f == 0 {
                w.simulateLiveMagnify(delta: 0.06, windowPoint: winOffCenter, phase: .began)
            } else if f < 18 {
                w.simulateLiveMagnify(delta: 0.052, windowPoint: winOffCenter, phase: .changed)
            } else if f == 18 {
                w.simulateLiveMagnify(delta: 0.0, windowPoint: winOffCenter, phase: .ended)
            } else if f > 160 && w.zoomSession == nil {
                return false
            }
            return true
        })
    }

    // Print complete tabular telemetry report (pure Swift padding — zero C %s vararg crash!)
    func pad(_ s: String, _ len: Int) -> String {
        let trimmed = String(s.prefix(len))
        if trimmed.count >= len { return trimmed }
        return trimmed + String(repeating: " ", count: len - trimmed.count)
    }

    var failedSevere = 0
    var failedIDs: [String] = []
    if emitTable {
        print("\n================ ZOOM BRANCH AUDIT REPORT (120 Hz REAL METAL PIXELS) ================")
        print("\(pad("ID", 7)) | \(pad("Scenario", 44)) | sw | relSw | relSc% | relLS | minA | hid% | lStep | pxFl% | hxDrf | hxFlp | telePt | cols(eff/hud) | ovl% | oob | blk")
        print(String(repeating: "-", count: 178))
    }
    for r in reports {
        if emitTable {
            let nums = String(
                format: "%2d | %5d | %6.1f | %.3f | %.2f | %4.0f | %.3f | %5.1f | %5.1f | %5d | %6.1f | %2d(%2d/%2d)      | %4.1f | %3d | %3d",
                r.rungSwitches,
                r.postReleaseSwitches,
                r.postReleaseScalePct,
                r.postReleaseMaxLumaStep,
                r.minAvgCardAlpha,
                r.maxHiddenCardRatio * 100.0,
                r.maxLumaStep,
                r.maxPixelFlashFrac * 100.0,
                r.maxHorizCenterDriftPt,
                r.horizDirFlips,
                r.commitTeleportPt,
                r.settledCols,
                r.settledEffectiveCols,
                r.settledHudCols,
                r.settledMaxOverlapPct,
                r.settledOutOfBounds,
                r.settledBlankCards
            )
            print("\(pad(r.id, 7)) | \(pad(r.title, 44)) | \(nums)")
            if !r.savedFlashFrames.isEmpty {
                print("        flash PNGs: \(r.savedFlashFrames.joined(separator: ", "))")
            }
        }
        if r.isSevereFailure {
            failedSevere += 1
            failedIDs.append(r.id)
        }
    }
    let passedCount = max(0, reports.count - failedSevere)
    if emitTable {
        print(String(repeating: "=", count: 178))
        if filters.isEmpty {
            print("Scenarios: \(reports.count), Severe Strobe/Tremor/Release/Layout Alerts: \(failedSevere)")
        } else {
            print("Scenarios: \(reports.count)/\(kZoomBranchAuditCatalog.count) (filter: \(filters.joined(separator: ","))), Passed: \(passedCount), Severe Strobe/Tremor/Release/Layout Alerts: \(failedSevere)")
        }
    }

    if let jsonReportURL {
        var jsonDoc: [String: Any] = [
            "passed": !reports.isEmpty && failedSevere == 0,
            "catalog_total": kZoomBranchAuditCatalog.count,
            "matched_count": reports.count,
            "passed_count": passedCount,
            "failed_severe": failedSevere,
            "failed_scenario_ids": failedIDs,
            "scenarios": reports.map { $0.toDict() },
        ]
        if !filters.isEmpty {
            jsonDoc["scenario_filter"] = filters
        }
        if let data = try? JSONSerialization.data(withJSONObject: jsonDoc, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: jsonReportURL, options: .atomic)
        }
    }

    let summaryText: String
    if failedIDs.isEmpty {
        summaryText = "matched=\(reports.count)/\(kZoomBranchAuditCatalog.count), passed=\(passedCount), severe_alerts=0 (\(reports.map(\.id).joined(separator: ",")))"
    } else {
        summaryText = "matched=\(reports.count)/\(kZoomBranchAuditCatalog.count), passed=\(passedCount), severe_alerts=\(failedSevere) failed=[\(failedIDs.joined(separator: ","))]"
    }
    return ZoomBranchAuditExecutionResult(
        catalogTotal: kZoomBranchAuditCatalog.count,
        matchedScenarios: reports.count,
        passedScenarios: passedCount,
        failedSevere: failedSevere,
        failedScenarioIDs: failedIDs,
        summary: summaryText
    )
}

@MainActor
func runZoomBranchAuditCLI(outDir: String?, scenarioFilters: [String]? = nil) async -> Int32 {
    let filters = normalizeZoomScenarioFilters(scenarioFilters)
    do {
        let res = try await executeZoomBranchAudit(
            outDir: outDir,
            scenarioFilters: filters.isEmpty ? nil : filters,
            tempRootOverride: nil,
            emitTable: true
        )
        if res.matchedScenarios == 0 {
            let validList = kZoomBranchAuditCatalog.map(\.id).joined(separator: ", ")
            fputs("[ZoomBranchAudit] --scenario filter '\(filters.joined(separator: ","))' matched 0 scenarios; valid IDs: \(validList)\n", stderr)
            return 2
        }
        if res.failedSevere > 0 {
            fputs("[ZoomBranchAudit] FAIL: \(res.summary)\n", stderr)
            return 1
        }
        return 0
    } catch {
        fputs("[ZoomBranchAudit] fatal error: \(error)\n", stderr)
        return 2
    }
}

/// Reusable headless real-Metal zoom smoke entry point for E2E suites (e.g. `v100_zoom`).
/// Runs ONLY the requested `scenarioIDs` (exact/prefix/substring match) and returns exact pass/fail counts
/// without clobbering the caller's `TROVE_STATE_DIR` when `tempRoot` is provided.
@MainActor
func runZoomBranchSmoke(
    scenarioIDs: [String] = kZoomBranchDefaultSmokeScenarioIDs,
    tempRoot: URL? = nil,
    outDir: String? = nil
) async -> (passed: Int, failedSevere: Int, summary: String) {
    let filters = normalizeZoomScenarioFilters(scenarioIDs)
    guard !filters.isEmpty else {
        return (passed: 0, failedSevere: 1, summary: "empty scenarioIDs list")
    }
    do {
        let res = try await executeZoomBranchAudit(
            outDir: outDir,
            scenarioFilters: filters,
            tempRootOverride: tempRoot,
            emitTable: false
        )
        if res.matchedScenarios == 0 {
            return (passed: 0, failedSevere: 1, summary: res.summary)
        }
        return (passed: res.passedScenarios, failedSevere: res.failedSevere, summary: res.summary)
    } catch {
        return (passed: 0, failedSevere: 1, summary: "zoom branch smoke error: \(error.localizedDescription)")
    }
}

@MainActor
func runZoomFilmstripCLI(libPath: String, outDir: String) async -> Int32 {
    do {
        let outURL = URL(fileURLWithPath: outDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
        let libURL = URL(fileURLWithPath: libPath)
        let st = AppState()
        st.openLibrary(path: libURL.path)
        // Wait briefly for initial load
        for _ in 0..<80 {
            if st.libHandle != nil && st.matchedTotal > 0 { break }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        guard let lib = st.libHandle else {
            fputs("[ZoomFilmstrip] failed to open library at \(libPath)\n", stderr)
            return 2
        }
        defer {
            st.ingestManager.shutdown()
            st.libraryWatcher?.stop()
        }

        for (tag, isDark) in [("light", false), ("dark", true)] {
            let h = try ZoomOffscreenHarness(st: st, lib: lib, isDark: isDark, saveDir: outURL)
            defer { h.teardown() }
            await h.warmUpTextures(libPath: libURL.path)

            // 1. Off-center pinch zoom-in (5 -> 2 cols, cursor at x=240 on 960pt window)
            h.setLayout(mode: .justified, cols: 5)
            print("\n=== FILMSTRIP \(tag.uppercased()) PINCH IN (5 -> 2, cursor x=240, release @ f=22) ===")
            print("f   | st   | disp | rend  | scale | wallL   | wallR   | ctrOff  | bot(a)      | top(a)      | lStep | pxFl%")
            let ptLeft = CGPoint(x: 240, y: 310)
            for f in 0..<70 {
                if f == 0 {
                    h.wall.simulateLiveMagnify(delta: 0.055, windowPoint: ptLeft, phase: .began)
                } else if f < 22 {
                    h.wall.simulateLiveMagnify(delta: 0.042, windowPoint: ptLeft, phase: .changed)
                } else if f == 22 {
                    h.wall.simulateLiveMagnify(delta: 0.0, windowPoint: ptLeft, phase: .ended)
                }
                let saveName: String? = (f < 52 && f % 2 == 0) ? String(format: "%@_in_f%02d.png", tag, f) : nil
                let m = h.renderOneFrame(dt: 1.0 / 120.0, capturePixels: true, savePNGName: saveName)
                let stTag = !m.isZooming ? "DONE" : (f == 22 ? "REL " : (f > 22 ? "SETL" : "ZOOM"))
                if f < 56 || !m.isZooming {
                    print(String(
                        format: "%3d | %@ | %4d | %5.2f | %5.3f | %7.1f | %7.1f | %+7.1f | %2d(%.2f)    | %2d(%.2f)    | %.3f | %5.1f",
                        f, stTag, m.displayedCols, m.renderedCols, m.scale,
                        m.wallLeftPt, m.wallRightPt, m.wallCenterOffsetPt,
                        m.dissolveBotCols, m.dissolveBotAlpha, m.dissolveTopCols, m.dissolveTopAlpha,
                        m.lumaStep, m.pixelFlashFrac * 100.0
                    ))
                }
                if f > 24 && !m.isZooming { break }
            }

            // 2. Off-center pinch zoom-out (2 -> 6 cols, cursor at x=240)
            h.setLayout(mode: .justified, cols: 2)
            print("\n=== FILMSTRIP \(tag.uppercased()) PINCH OUT (2 -> 6, cursor x=240, release @ f=24) ===")
            print("f   | st   | disp | rend  | scale | wallL   | wallR   | ctrOff  | bot(a)      | top(a)      | lStep | pxFl%")
            for f in 0..<70 {
                if f == 0 {
                    h.wall.simulateLiveMagnify(delta: -0.055, windowPoint: ptLeft, phase: .began)
                } else if f < 24 {
                    h.wall.simulateLiveMagnify(delta: -0.045, windowPoint: ptLeft, phase: .changed)
                } else if f == 24 {
                    h.wall.simulateLiveMagnify(delta: 0.0, windowPoint: ptLeft, phase: .ended)
                }
                let saveName: String? = (f < 52 && f % 2 == 0) ? String(format: "%@_out_f%02d.png", tag, f) : nil
                let m = h.renderOneFrame(dt: 1.0 / 120.0, capturePixels: true, savePNGName: saveName)
                let stTag = !m.isZooming ? "DONE" : (f == 24 ? "REL " : (f > 24 ? "SETL" : "ZOOM"))
                if f < 56 || !m.isZooming {
                    print(String(
                        format: "%3d | %@ | %4d | %5.2f | %5.3f | %7.1f | %7.1f | %+7.1f | %2d(%.2f)    | %2d(%.2f)    | %.3f | %5.1f",
                        f, stTag, m.displayedCols, m.renderedCols, m.scale,
                        m.wallLeftPt, m.wallRightPt, m.wallCenterOffsetPt,
                        m.dissolveBotCols, m.dissolveBotAlpha, m.dissolveTopCols, m.dissolveTopAlpha,
                        m.lumaStep, m.pixelFlashFrac * 100.0
                    ))
                }
                if f > 26 && !m.isZooming { break }
            }
        }
        return 0
    } catch {
        fputs("[ZoomFilmstrip] fatal error: \(error)\n", stderr)
        return 2
    }
}
#endif
