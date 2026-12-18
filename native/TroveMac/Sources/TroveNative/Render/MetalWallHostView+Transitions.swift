import AppKit
import CTroveFFI
import Foundation
import QuartzCore

// MARK: - 120Hz Real-Time Reflow Resize, Zoom Sessions & Active-Only Springs

extension MetalWallHostView {
    // Workspace switches change the usable width, not the user's zoom level.
    func beginWorkspaceResize() {
        guard let st = appState, let layout = activeLayout,
              let mode = WallLayoutMode(rawValue: st.effectiveLayoutModeRaw),
              mode == .masonry || mode == .grid else { return }
        workspaceColumns = UInt8(exactly: layout.cols) ?? 0
    }

    override func layout() {
        super.layout()
        syncSubViewFramesAndDrawable()

        guard Float(bounds.width) > 20.0 else { return }
        let modelW = Float(bounds.width)
        let curW = effectiveVisibleWidth
        let heightChanged = abs(bounds.height - lastLayoutBoundsHeight) > 0.5
        lastLayoutBoundsHeight = bounds.height

        if lastReportedViewportWidth <= 20.0 {
            lastReportedViewportWidth = modelW
            syncDocumentSize()
            appState?.commitViewportWidthSettled(modelW)
            requestRender()
            return
        }

        let trackedW = resizeSession?.latestViewportWidth ?? lastReportedViewportWidth
        let widthChanged = abs(curW - trackedW) > 0.5 || abs(modelW - trackedW) > 0.5 || hasActiveCABoundsAnimation
        if !widthChanged {
            if resizeSession == nil {
                syncDocumentSize()
            }
            if heightChanged {
                if resizeSession != nil && window?.isVisible == true && bounds.width >= 20.0 && bounds.height >= 20.0 {
                    presentSynchronouslyInLayoutPass()
                } else {
                    requestRender()
                }
            }
            return
        }

        guard let st = appState, st.layoutMode != .list else {
            lastReportedViewportWidth = curW
            syncDocumentSize()
            appState?.commitViewportWidthSettled(curW)
            return
        }

        var resolvedBaseLayout: TroveLayoutHandle? = resizeSession?.currentLayout
        var baseScrollY: Float = resizeSession?.liveScrollY ?? currentScrollY
        if resolvedBaseLayout == nil, let zs = zoomSession {
            let targetCols = Self.nearestZoomRung(
                for: zs.springTargetCols ?? zs.renderedFloatCols,
                in: zs.minCols...zs.maxCols
            )
            let refW = max(240.0, lastReportedViewportWidth)
            let gx = Float(st.displayOptions.gapX)
            let cw = Self.cardWidthForExactCols(targetCols, vw: refW, gx: gx)
            liveCardWidth = cw
            resolvedBaseLayout = zs.layoutsByCols[targetCols] ?? zs.layoutsByCols[zs.displayedCols] ?? activeLayout
            baseScrollY = Float(zs.scrollYByCols[targetCols] ?? zs.scrollYByCols[zs.displayedCols] ?? currentScrollY64)
            modifierScrollZoomSettleWork?.cancel()
            modifierScrollZoomSettleWork = nil
            clearZoomResiduals()
            zoomSession = nil
            DispatchQueue.main.async { [weak st] in
                guard let st else { return }
                let clamped = min(2600.0, max(16.0, cw))
                if abs(st.cardWidth - clamped) > 0.5 {
                    st.displayOptions.cardWidth = Double(clamped)
                    st.saveDisplayOptionsIfAllowed()
                }
            }
        }
        if resolvedBaseLayout == nil {
            resolvedBaseLayout = activeLayout
        }

        if let baseLayout = resolvedBaseLayout {
            if zoomSession != nil {
                zoomSession = nil
            }
            smoothScrollTargetY = nil
            clearAnimatedRects()

            let now = CACurrentMediaTime()
            var session: ResizeSession
            if let existing = resizeSession {
                session = existing
            } else {
                // Immediately clear stale pre-resize overlay chrome (RC-3.1)
                overlayChromeAlpha = 0.0
                renderer?.beginOverlayChromeCollection()

                let topMinY = -Float(topContentInset + displayedTopExtra)
                let pinnedToTop = (baseScrollY <= topMinY + 6.0)
                let initialSY = pinnedToTop ? topMinY : baseScrollY
                let focal: ZoomFocalAnchor? = pinnedToTop
                    ? nil
                    : captureViewportFocalAnchor(
                        layout: baseLayout,
                        scrollY: initialSY,
                        preferSelected: true,
                        extraOffsetX: 0.0
                    )

                let baseW = max(240.0, lastReportedViewportWidth)
                let baseMetrics = Self.effectiveLayoutMetrics(
                    viewportWidth: baseW,
                    cardWidth: liveCardWidth,
                    baseGapX: Float(st.displayOptions.gapX),
                    baseGapY: Float(st.displayOptions.gapY),
                    baseCaptionH: st.displayOptions.captionHeight
                )
                let baseAvail = max(64.0, baseW - baseMetrics.padX * 2.0)

                let useSpringMorph = workspaceColumns == 0 && seedResizeSpringsIfEligible(
                    layout: baseLayout,
                    scrollY: initialSY,
                    enableAnimations: st.displayOptions.enableAnimations
                )

                session = ResizeSession(
                    focalAnchor: focal,
                    pinnedToTop: pinnedToTop,
                    currentLayout: baseLayout,
                    renderedWidth: baseW,
                    renderedAvailWidth: baseAvail,
                    latestViewportWidth: curW,
                    liveScrollY: initialSY,
                    lastLayoutMs: 0.0,
                    lastLayoutChangeTime: now,
                    skipNextLayout: false,
                    settleWork: nil,
                    settleRequested: false,
                    useSpringMorph: useSpringMorph,
                    springsActive: false,
                    lastSpringTime: now
                )
            }

            session.settleWork?.cancel()
            session.settleRequested = false
            session.latestViewportWidth = curW

            let wi = DispatchWorkItem { [weak self] in self?.requestResizeSettlement() }
            session.settleWork = wi
            resizeSession = session
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: wi)

            if window?.isVisible == true && bounds.width >= 20.0 && bounds.height >= 20.0 {
                presentSynchronouslyInLayoutPass()
            } else {
                requestRender()
            }
        } else {
            lastReportedViewportWidth = curW
            syncDocumentSize()
            st.commitViewportWidthSettled(curW)
            requestRender()
        }
    }

    private func presentSynchronouslyInLayoutPass() {
        let syncNow = CACurrentMediaTime()
        // This presentation consumes the pending draw. A new invalidation
        // during encoding must still reach the display link.
        needsRender = false
        let stillAnim = renderFrame(presentationTime: syncNow, synchronousPresent: true)
        renderedInLayoutPass = true
        lastSyncLayoutRenderTime = CACurrentMediaTime()
        if stillAnim || needsRender {
            requestRender()
        }
    }

    /// Seeds screen-space spring state for standard browsing densities (`cols <= 16` and `<= 450` visible cards).
    private func seedResizeSpringsIfEligible(
        layout: TroveLayoutHandle,
        scrollY sy: Float,
        enableAnimations: Bool
    ) -> Bool {
        clearResizeSprings()
        guard enableAnimations && layout.cols <= 16 else { return false }
        let vh = Float(max(200.0, bounds.height))
        resizeSpringSeenGen &+= 1
        if resizeSpringSeenGen == 0 { resizeSpringSeenGen = 1 }
        let gen = resizeSpringSeenGen
        var count = 0
        var exceeded = false
        layout.forEachVisibleRect(minY: sy - 340.0, maxY: sy + vh + 340.0) { _, r in
            count += 1
            if count > 450 {
                exceeded = true
                return
            }
            resizeSprings[r.item_idx] = ResizeCardSpring(
                rect: SIMD4<Float>(r.x, r.y - sy, r.w, r.h),
                vel: .zero,
                enterStart: 0.0,
                lastSeenGen: gen
            )
        }
        if exceeded {
            clearResizeSprings()
            return false
        }
        return true
    }

    /// Steps 120Hz real-time layout reflow with lockstep same-column scaling and silky critically-damped
    /// spring morphs ONLY on genuine topology transitions (column-count or Justified row breaks).
    /// Uses a single monotonic `CACurrentMediaTime()` clock so synchronous `layout()` presents and `CADisplayLink` ticks never conflict.
    /// Returns `true` while the resize session remains active so DisplayLink stays locked to vsync.
    func stepResizeReflow(st: AppState) -> Bool {
        guard var rs = resizeSession else { return false }

        let now = CACurrentMediaTime()
        let liveW = effectiveVisibleWidth
        rs.latestViewportWidth = liveW
        var topologyChangedThisStep = false

        if abs(liveW - rs.renderedWidth) >= 0.5 {
            if rs.skipNextLayout && !rs.settleRequested {
                rs.skipNextLayout = false
            } else {
                let prevLayout = rs.currentLayout
                let prevAvail = max(64.0, rs.renderedAvailWidth)
                let prevSY = rs.liveScrollY
                let t0 = CACurrentMediaTime()
                if let newLayout = st.computeLayoutDirect(viewportWidth: liveW, cardWidth: liveCardWidth, fittedColumns: workspaceColumns) {
                    let computeMs = (CACurrentMediaTime() - t0) * 1000.0
                    rs.lastLayoutMs = computeMs
                    rs.skipNextLayout = (computeMs > 8.0)

                    let targetSY: Float
                    if rs.pinnedToTop {
                        targetSY = -Float(topContentInset + displayedTopExtra)
                    } else if let focal = rs.focalAnchor {
                        targetSY = clampedScrollY(for: newLayout, focal: focal, pinnedToTop: false)
                    } else {
                        let (minSY, maxSY) = scrollYBounds(forContentHeight: newLayout.totalHeight)
                        targetSY = min(maxSY, max(minSY, prevSY))
                    }

                    let curMetrics = Self.effectiveLayoutMetrics(
                        viewportWidth: liveW,
                        cardWidth: liveCardWidth,
                        baseGapX: Float(st.displayOptions.gapX),
                        baseGapY: Float(st.displayOptions.gapY),
                        baseCaptionH: st.displayOptions.captionHeight
                    )
                    let curAvail = max(64.0, liveW - curMetrics.padX * 2.0)
                    let colsChanged = (newLayout.cols != prevLayout.cols)
                    if colsChanged {
                        topologyChangedThisStep = true
                    }

                    if rs.useSpringMorph {
                        if newLayout.cols > 16 || !st.displayOptions.enableAnimations {
                            rs.useSpringMorph = false
                            rs.springsActive = false
                            clearResizeSprings()
                        } else if rs.springsActive && !colsChanged {
                            // While an earlier column-change glide is still settling and the viewport keeps
                            // narrowing, gently scale x/w/h uniformly (preserving true aspect ratio and NEVER
                            // mutating spring velocity) so cards stay inside the right edge without squishing.
                            let widthRatio = curAvail / prevAvail
                            if widthRatio < 0.9999 && !resizeSprings.isEmpty {
                                let padX = curMetrics.padX
                                var idx = resizeSprings.startIndex
                                while idx != resizeSprings.endIndex {
                                    var sp = resizeSprings.values[idx]
                                    sp.rect.x = padX + (sp.rect.x - padX) * widthRatio
                                    sp.rect.z *= widthRatio
                                    sp.rect.w *= widthRatio
                                    resizeSprings.values[idx] = sp
                                    resizeSprings.formIndex(after: &idx)
                                }
                            }
                        }
                    }

                    rs.currentLayout = newLayout
                    rs.renderedWidth = liveW
                    rs.renderedAvailWidth = curAvail
                    rs.liveScrollY = targetSY
                    rs.lastLayoutChangeTime = now
                    resizeSession = rs

                    // Only touch @Published HUD state on column-count transitions to avoid per-vsync SwiftUI relayouts
                    if colsChanged {
                        if st.hudState.layoutCols != newLayout.cols {
                            st.hudState.layoutCols = newLayout.cols
                        }
                        if abs(st.hudState.viewportWidth - liveW) > 0.5 {
                            st.hudState.viewportWidth = liveW
                        }
                    }
                } else {
                    rs.renderedWidth = liveW
                    rs.skipNextLayout = false
                }
            }
        }

        // Integrate per-visible-card critically-damped springs (single 100%-opaque layer, zero heap churn)
        if rs.useSpringMorph {
            let clampedNow = max(rs.lastSpringTime, now)
            let rawDt = rs.lastSpringTime > 0 ? Float(clampedNow - rs.lastSpringTime) : (1.0 / 120.0)
            let dt = min(Float(1.0 / 24.0), max(0.0, rawDt))
            rs.lastSpringTime = clampedNow

            let sy = rs.liveScrollY
            let vh = Float(max(200.0, bounds.height))
            resizeSpringSeenGen &+= 1
            if resizeSpringSeenGen == 0 { resizeSpringSeenGen = 1 }
            let gen = resizeSpringSeenGen

            rectOverridesScratch.removeAll(keepingCapacity: true)
            resizeSpringAlphaScratch.removeAll(keepingCapacity: true)

            // Same-column Grid/Masonry scaling has 100% invariant column assignments in Rust V4:
            // track 1:1 with zero spring lag, zero aspect distortion, and zero micro-jitter!
            let directSameColTrack = !topologyChangedThisStep && !rs.springsActive && st.layoutMode != .justified
            let justifiedQuietTrack = !topologyChangedThisStep && !rs.springsActive && st.layoutMode == .justified

            let omega: Float = 20.0
            let decay = dt > 0.0001 ? expf(-omega * dt) : 1.0
            let revealDuration: CFTimeInterval = 0.075
            var anySpringMoving = false
            var anyRevealing = false
            var visibleCount = 0
            var exceededCap = false

            rs.currentLayout.forEachVisibleRect(minY: sy - 340.0, maxY: sy + vh + 340.0) { _, r in
                visibleCount += 1
                if visibleCount > 450 {
                    exceededCap = true
                    return
                }
                let tgt = SIMD4<Float>(r.x, r.y - sy, r.w, r.h)
                let onScreenNow = (tgt.y + tgt.w > -8.0 && tgt.y < vh + 8.0)

                if directSameColTrack {
                    resizeSprings[r.item_idx] = ResizeCardSpring(
                        rect: tgt,
                        vel: .zero,
                        enterStart: 0.0,
                        lastSeenGen: gen
                    )
                    rectOverridesScratch[r.item_idx] = SIMD4<Float>(tgt.x, tgt.y + sy, tgt.z, tgt.w)
                    return
                }

                if var sp = resizeSprings[r.item_idx] {
                    if justifiedQuietTrack {
                        let diff = tgt - sp.rect
                        // In Justified mode, smooth in-row width/height changes track 1:1; only genuine
                        // row-wrap jumps wake up the silky critically-damped spring.
                        if abs(diff.y) <= 8.0 && abs(diff.x) <= 18.0 && abs(diff.z) <= 18.0 && abs(diff.w) <= 12.0 {
                            sp.rect = tgt
                            sp.vel = .zero
                            sp.enterStart = 0.0
                            sp.lastSeenGen = gen
                            resizeSprings[r.item_idx] = sp
                            rectOverridesScratch[r.item_idx] = SIMD4<Float>(tgt.x, tgt.y + sy, tgt.z, tgt.w)
                            return
                        }
                    }

                    if dt > 0.0001 {
                        let d0 = sp.rect - tgt
                        let c2 = sp.vel + omega * d0
                        sp.rect = tgt + decay * (d0 + c2 * dt)
                        sp.vel = decay * (sp.vel - omega * c2 * dt)
                    }
                    let rem = sp.rect - tgt
                    let maxDiff = max(max(abs(rem.x), abs(rem.y)), max(abs(rem.z), abs(rem.w)))
                    let maxVel = max(max(abs(sp.vel.x), abs(sp.vel.y)), max(abs(sp.vel.z), abs(sp.vel.w)))
                    if maxDiff <= 0.5 && maxVel <= 6.0 {
                        sp.rect = tgt
                        sp.vel = .zero
                    } else {
                        anySpringMoving = true
                    }
                    if sp.enterStart > 0.0 {
                        let elapsed = now - sp.enterStart
                        if elapsed < revealDuration {
                            let alpha = Self.smoothstep01(Float(max(0.0, elapsed) / revealDuration))
                            resizeSpringAlphaScratch[r.item_idx] = alpha
                            anyRevealing = true
                        } else {
                            sp.enterStart = 0.0
                        }
                    }
                    sp.lastSeenGen = gen
                    resizeSprings[r.item_idx] = sp
                    rectOverridesScratch[r.item_idx] = SIMD4<Float>(sp.rect.x, sp.rect.y + sy, sp.rect.z, sp.rect.w)
                } else {
                    // Newly entering card: only fade-reveal cards that actually pop inside the visible viewport;
                    // off-screen buffer arrivals enter cleanly at alpha 1.0 without waking springs.
                    let shouldFadeIn = onScreenNow && (topologyChangedThisStep || rs.springsActive || st.layoutMode == .justified)
                    resizeSprings[r.item_idx] = ResizeCardSpring(
                        rect: tgt,
                        vel: .zero,
                        enterStart: shouldFadeIn ? now : 0.0,
                        lastSeenGen: gen
                    )
                    if shouldFadeIn {
                        resizeSpringAlphaScratch[r.item_idx] = 0.0
                        anyRevealing = true
                    }
                    rectOverridesScratch[r.item_idx] = SIMD4<Float>(tgt.x, tgt.y + sy, tgt.z, tgt.w)
                }
            }

            if exceededCap {
                rs.useSpringMorph = false
                rs.springsActive = false
                clearResizeSprings()
            } else {
                // Step any surviving visible cards whose new target rect moved beyond ±340pt
                // (e.g., bottom-row cards gliding smoothly off-screen on 4→3 or 3→2 expand)
                // and only prune once their current spring rect leaves [-140, vh + 140].
                if resizeSprings.count > visibleCount {
                    resizeSpringUnseenKeysScratch.removeAll(keepingCapacity: true)
                    for (k, v) in resizeSprings where v.lastSeenGen != gen {
                        resizeSpringUnseenKeysScratch.append(k)
                    }
                    resizeSpringPruneKeysScratch.removeAll(keepingCapacity: true)
                    for k in resizeSpringUnseenKeysScratch {
                        if directSameColTrack {
                            resizeSpringPruneKeysScratch.append(k)
                            continue
                        }
                        guard var sp = resizeSprings[k] else { continue }
                        let curMinY = sp.rect.y
                        let curMaxY = sp.rect.y + sp.rect.w
                        if curMaxY < -140.0 || curMinY > vh + 140.0 {
                            resizeSpringPruneKeysScratch.append(k)
                            continue
                        }
                        guard let targetR = rs.currentLayout.rect(for: k) else {
                            resizeSpringPruneKeysScratch.append(k)
                            continue
                        }
                        let tgt = SIMD4<Float>(targetR.x, targetR.y - sy, targetR.w, targetR.h)
                        if dt > 0.0001 {
                            let d0 = sp.rect - tgt
                            let c2 = sp.vel + omega * d0
                            sp.rect = tgt + decay * (d0 + c2 * dt)
                            sp.vel = decay * (sp.vel - omega * c2 * dt)
                        }
                        let nextMinY = sp.rect.y
                        let nextMaxY = sp.rect.y + sp.rect.w
                        if nextMaxY < -140.0 || nextMinY > vh + 140.0 {
                            resizeSpringPruneKeysScratch.append(k)
                            continue
                        }
                        if sp.enterStart > 0.0 {
                            let elapsed = clampedNow - sp.enterStart
                            if elapsed < revealDuration {
                                let alpha = Self.smoothstep01(Float(max(0.0, elapsed) / revealDuration))
                                resizeSpringAlphaScratch[k] = alpha
                                anyRevealing = true
                            } else {
                                sp.enterStart = 0.0
                            }
                        }
                        sp.lastSeenGen = gen
                        resizeSprings[k] = sp
                        rectOverridesScratch[k] = SIMD4<Float>(sp.rect.x, sp.rect.y + sy, sp.rect.z, sp.rect.w)
                        anySpringMoving = true
                    }
                    for k in resizeSpringPruneKeysScratch {
                        resizeSprings.removeValue(forKey: k)
                    }
                }
                rs.springsActive = anySpringMoving || anyRevealing
            }
        }

        if rs.settleRequested && commitSettledResize(rs, to: st, now: now) { return false }
        resizeSession = rs
        // AppKit presents each new split width synchronously. While waiting
        // for settlement, an unchanged width alone needs no duplicate frame.
        return rs.settleRequested || rs.springsActive || abs(liveW - rs.renderedWidth) >= 0.5
            || hasActiveCABoundsAnimation
    }

    private func requestResizeSettlement() {
        guard var session = resizeSession, let st = appState else { return }
        session.latestViewportWidth = effectiveVisibleWidth
        // AppKit usually presents the last width synchronously.
        if commitSettledResize(session, to: st, now: CACurrentMediaTime()) {
            requestRender()
            return
        }
        session.settleRequested = true
        resizeSession = session
        // A background window may never get another display tick. Apply the
        // final workspace width now, using the same reflow and anchor rules.
        if workspaceColumns != 0, !hasActiveCABoundsAnimation,
           abs(session.latestViewportWidth - session.renderedWidth) >= 0.5 {
            _ = stepResizeReflow(st: st)
        }
        requestRender()
    }

    private func commitSettledResize(_ session: ResizeSession, to st: AppState, now: CFTimeInterval) -> Bool {
        guard window?.inLiveResize != true, !inLiveResize, !hasActiveCABoundsAnimation,
              abs(session.latestViewportWidth - session.renderedWidth) < 0.5,
              !session.useSpringMorph || !session.springsActive || now - session.lastLayoutChangeTime > 0.60
        else { return false }

        st.workbench.fittedColumns = workspaceColumns
        workspaceFocalAnchor = workspaceColumns == 0 ? nil : session.focalAnchor
        resizeSession = nil
        lastReportedViewportWidth = max(240.0, Float(bounds.width))
        st.commitViewportWidthOnly(lastReportedViewportWidth, layout: session.currentLayout, scrollY: session.liveScrollY)
        return true
    }

    func willChangeLayout() {
        guard let st = appState, st.displayOptions.enableAnimations, let lay = activeLayout else { return }
        let sy = currentScrollY
        let vh = Float(max(200.0, bounds.height))
        lay.forEachVisibleRect(minY: sy - 260, maxY: sy + vh + 260) { _, r in
            animatedRects[r.item_idx] = SIMD4<Float>(r.x, r.y, r.w, r.h)
        }
        if animatedRects.count > 420 {
            animatedRects.removeAll(keepingCapacity: true)
        }
    }

    func clearAnimatedRects() {
        animatedRects.removeAll(keepingCapacity: true)
        rectOverridesScratch.removeAll(keepingCapacity: true)
    }

    // MARK: - Log-Space Rubber-Band & Continuous Visual Unit Math

    @inline(__always)
    static func rubberBandLog(
        _ raw: Float,
        min lo: Float,
        max hi: Float,
        maxGive: Float = 0.22,
        coeff: Float = 0.55
    ) -> Float {
        if raw < lo {
            let d = lo - raw
            return lo - (coeff * d * maxGive) / (coeff * d + maxGive)
        }
        if raw > hi {
            let d = raw - hi
            return hi + (coeff * d * maxGive) / (coeff * d + maxGive)
        }
        return raw
    }

    static func continuousTargetVisualUnitSize(
        forLogCols logCols: Float,
        in range: ClosedRange<Int>,
        vw: Float,
        gx: Float,
        mode: WallLayoutMode
    ) -> Float {
        let logMin = logf(Float(max(1, range.lowerBound)))
        let logMax = logf(Float(max(range.lowerBound, range.upperBound)))
        if logCols < logMin {
            let baseUnit = visualUnitSize(forCols: range.lowerBound, vw: vw, gx: gx, mode: mode)
            let stretch = min(1.24, expf(logMin - logCols))
            return baseUnit * stretch
        }
        if logCols > logMax {
            let baseUnit = visualUnitSize(forCols: range.upperBound, vw: vw, gx: gx, mode: mode)
            let shrink = max(0.80, expf(logMax - logCols))
            return baseUnit * shrink
        }
        return targetVisualUnitSize(forFloatCols: expf(logCols), in: range, vw: vw, gx: gx, mode: mode)
    }

    // MARK: - Justified Effective Row-Column Mapping (NEW-P1-03)

    /// Returns the actual visual per-row card count for Justified layouts so the HUD never reports
    /// `1 列` while the canvas actually packs 2 cards per row (when `target_h` is clamped by `0.72 * avail`).
    static func effectiveDisplayedCols(
        for layout: TroveLayoutHandle?,
        mode: WallLayoutMode,
        fallbackCols: Int
    ) -> Int {
        let baseCols = max(1, layout?.cols ?? fallbackCols)
        guard mode == .justified, let layout, layout.count > 0 else {
            return baseCols
        }
        let sampleCap = min(layout.count, 48)
        var rowCounts: [Int] = []
        var rowSpans: [Float] = []
        rowCounts.reserveCapacity(6)
        rowSpans.reserveCapacity(6)

        var curRowY: Double = 0.0
        var curCount: Int = 0
        var curMinX: Float = Float.greatestFiniteMagnitude
        var curMaxX: Float = 0.0
        var hasRow = false

        for i in 0..<sampleCap {
            guard let r = layout.rectV4(at: i) else { continue }
            if !hasRow {
                hasRow = true
                curRowY = r.y
                curCount = 1
                curMinX = r.x
                curMaxX = r.x + r.w
            } else if abs(r.y - curRowY) <= 4.0 {
                curCount += 1
                curMinX = min(curMinX, r.x)
                curMaxX = max(curMaxX, r.x + r.w)
            } else {
                rowCounts.append(curCount)
                rowSpans.append(max(0.0, curMaxX - curMinX))
                if rowCounts.count >= 5 {
                    hasRow = false
                    break
                }
                curRowY = r.y
                curCount = 1
                curMinX = r.x
                curMaxX = r.x + r.w
            }
        }
        if hasRow && curCount > 0 && rowCounts.count < 5 {
            rowCounts.append(curCount)
            rowSpans.append(max(0.0, curMaxX - curMinX))
        }
        guard !rowCounts.isEmpty else { return baseCols }

        // Exclude a short ragged trailing row when multiple rows exist so small libraries still reflect full-row density.
        var usableCount = rowCounts.count
        if usableCount > 1, let maxSpan = rowSpans.max(), maxSpan > 1.0 {
            if rowSpans[usableCount - 1] < maxSpan * 0.72 {
                usableCount -= 1
            }
        }
        var sumCards = 0
        for idx in 0..<usableCount {
            sumCards += rowCounts[idx]
        }
        let avg = Int((Double(sumCards) / Double(max(1, usableCount))).rounded())
        return max(1, avg)
    }

    func effectiveActiveDisplayedCols(fallback: Int) -> Int {
        guard let st = appState else { return max(1, fallback) }
        let lay: TroveLayoutHandle? = zoomSession.flatMap { $0.layoutsByCols[$0.displayedCols] }
            ?? resizeSession?.currentLayout
            ?? activeLayout
        return Self.effectiveDisplayedCols(for: lay, mode: st.layoutMode, fallbackCols: fallback)
    }

    func effectiveSliderDisplayedCols(forNormalized norm: Float, range: ClosedRange<Int>) -> Int {
        let fc = Self.floatCols(forNormalized: norm, range: range)
        let rawCols: Int = {
            if let zs = zoomSession, zs.source == .slider {
                return min(range.upperBound, max(range.lowerBound, zs.displayedCols))
            }
            return Self.nearestZoomRung(for: fc, in: range)
        }()
        guard let st = appState, st.layoutMode == .justified else {
            return rawCols
        }
        if let lay = zoomSession?.layoutsByCols[rawCols] {
            return Self.effectiveDisplayedCols(for: lay, mode: .justified, fallbackCols: rawCols)
        }
        if let lay = activeLayout, lay.cols == rawCols {
            return Self.effectiveDisplayedCols(for: lay, mode: .justified, fallbackCols: rawCols)
        }
        return rawCols
    }

    // MARK: - Throttled Zoom HUD Sync (Zero 120Hz SwiftUI Storm)

    func syncLiveZoomHudState(for session: ZoomSession, force: Bool = false) {
        guard let st = appState else { return }
        // While the user is actively dragging the HUD slider, ZoomSliderHUD owns its own local sliderZoomNorm
        // and displayCols — writing back into `hudState` would cause a 120Hz feedback storm & thumb fighting!
        if session.source == .slider && session.springTargetLogCols == nil && !force {
            return
        }
        let range = session.minCols...session.maxCols
        let logMin = logf(Float(max(1, session.minCols)))
        let logMax = logf(Float(max(session.minCols, session.maxCols)))
        let effectiveLog = (session.source == .animatedStep || session.source == .slider)
            ? min(logMax, max(logMin, session.springTargetLogCols ?? session.targetLogCols))
            : min(logMax, max(logMin, session.renderedLogCols))
        let clampedFC = expf(effectiveLog)
        let rawCols = Self.nearestZoomRung(for: clampedFC, in: range)
        let cols: Int
        if st.layoutMode == .justified {
            let refLay = session.layoutsByCols[rawCols]
                ?? session.layoutsByCols[session.displayedCols]
                ?? activeLayout
            cols = Self.effectiveDisplayedCols(for: refLay, mode: .justified, fallbackCols: rawCols)
        } else {
            cols = rawCols
        }
        if st.hudState.liveZoomCols != cols {
            st.hudState.liveZoomCols = cols
        }

        let now = CACurrentMediaTime()
        if !force && (now - lastHudZoomNormSyncTime) < 0.050 && st.hudState.liveZoomNorm != nil {
            return
        }
        let norm = Self.normalizedZoom(forFloatCols: clampedFC, range: range)
        if let curNorm = st.hudState.liveZoomNorm {
            if abs(curNorm - norm) > 0.003 || force {
                st.hudState.liveZoomNorm = norm
                lastHudZoomNormSyncTime = now
            }
        } else {
            st.hudState.liveZoomNorm = norm
            lastHudZoomNormSyncTime = now
        }
    }

    func clearLiveZoomHudState() {
        lastHudZoomNormSyncTime = 0.0
        guard let st = appState else { return }
        if st.hudState.liveZoomCols != nil {
            st.hudState.liveZoomCols = nil
        }
        if st.hudState.liveZoomNorm != nil {
            st.hudState.liveZoomNorm = nil
        }
    }

    // MARK: - True f64 X+Y Cursor-Anchored Projection & Full-Bleed Edge Clamping

    func captureFocalAnchor(atWindowPoint winPt: CGPoint?) -> ZoomFocalAnchor? {
        if let winPt, let lay = activeLayout {
            let docPt = documentView.convert(winPt, from: nil)
            let sy64 = currentScrollY64
            let contentX = Float(docPt.x)
            let contentY64 = Double(docPt.y)

            if let (pos, r) = lay.focalCard(x: contentX, y: contentY64) {
                let normX = min(1.0, max(0.0, (contentX - r.x) / max(1.0, r.w)))
                let normY = min(1.0, max(0.0, Float(contentY64 - r.y) / max(1.0, r.h)))
                return ZoomFocalAnchor(
                    itemIdx: r.item_idx,
                    normX: normX,
                    normY: normY,
                    targetScreenX: r.x + r.w * normX,
                    targetScreenY: Float(r.y - sy64) + r.h * normY,
                    position: pos
                )
            }
        }
        guard let lay = activeLayout else { return nil }
        return captureViewportFocalAnchor64(layout: lay, scrollY64: currentScrollY64, preferSelected: true, extraOffsetX: 0.0)
    }

    func captureViewportFocalAnchor(
        layout lay: TroveLayoutHandle,
        scrollY sy: Float,
        preferSelected: Bool,
        extraOffsetX: Float
    ) -> ZoomFocalAnchor? {
        captureViewportFocalAnchor64(layout: lay, scrollY64: Double(sy), preferSelected: preferSelected, extraOffsetX: extraOffsetX)
    }

    func captureViewportFocalAnchor64(
        layout lay: TroveLayoutHandle,
        scrollY64 sy64: Double,
        preferSelected: Bool,
        extraOffsetX: Float
    ) -> ZoomFocalAnchor? {
        let topPad = Float(topContentInset + displayedTopExtra)
        let botPad = Float(72.0 + displayedBottomExtra)
        let usableH = max(80.0, Float(bounds.height) - topPad - botPad)
        let centerScreenY = topPad + usableH * 0.44
        let centerScreenX = Float(bounds.width) * 0.5

        if preferSelected, let st = appState, let selIdx = st.primarySelectedIndex, let r = lay.rectV4(for: selIdx) {
            let screenTop = Float(r.y - sy64)
            let screenBot = screenTop + r.h
            if screenBot >= topPad - 30.0 && screenTop <= Float(bounds.height) - 30.0 {
                return ZoomFocalAnchor(
                    itemIdx: r.item_idx,
                    normX: 0.5,
                    normY: 0.5,
                    targetScreenX: r.x + extraOffsetX + r.w * 0.5,
                    targetScreenY: screenTop + r.h * 0.5
                )
            }
        }

        // Reuse the same photo on the way back. Its neighbour can be nearer the
        // new centre after scaling even though the user has not scrolled.
        if workspaceColumns != 0, let anchor = workspaceFocalAnchor, let r = anchor.rect(in: lay),
           abs(r.y - sy64 + Double(r.h * anchor.normY - anchor.targetScreenY)) <= 0.5 {
            return anchor
        }

        let targetContentY64 = sy64 + Double(centerScreenY)
        let targetContentX = max(16.0, centerScreenX - extraOffsetX)
        var bestRect: TroveLayoutHandle.CardHit?
        var bestDist = Double.greatestFiniteMagnitude
        lay.forEachVisibleRectV4(minY: sy64 - 120.0, maxY: sy64 + Double(bounds.height) + 120.0) { pos, r in
            let cx = Double(r.x + r.w * 0.5)
            let cy = r.y + Double(r.h * 0.5)
            let dx = cx - Double(targetContentX)
            let dy = cy - targetContentY64
            let d2 = dx * dx + dy * dy
            if d2 < bestDist {
                bestDist = d2
                bestRect = (pos, r)
            }
        }
        guard let (pos, r) = bestRect else { return nil }
        return ZoomFocalAnchor(
            itemIdx: r.item_idx,
            normX: 0.5,
            normY: 0.5,
            targetScreenX: r.x + extraOffsetX + r.w * 0.5,
            targetScreenY: Float(r.y - sy64) + r.h * 0.5,
            position: pos
        )
    }

    func clampedScrollY64(for layout: TroveLayoutHandle, focal: ZoomFocalAnchor, pinnedToTop: Bool = false) -> Double {
        let (minSY, maxSY) = scrollYBounds64(forContentHeight64: layout.totalHeight64)
        if pinnedToTop {
            return minSY
        }
        if let r = focal.rect(in: layout) {
            let rawY = r.y + Double(r.h * focal.normY) - Double(focal.targetScreenY)
            return min(maxSY, max(minSY, rawY))
        }
        return min(maxSY, max(minSY, resizeSession.map { Double($0.liveScrollY) } ?? currentScrollY64))
    }

    func clampedScrollY(for layout: TroveLayoutHandle, focal: ZoomFocalAnchor, pinnedToTop: Bool = false) -> Float {
        Float(clampedScrollY64(for: layout, focal: focal, pinnedToTop: pinnedToTop))
    }

    /// Computes true 64-bit `f64` X+Y cursor-anchored projection with full-bleed horizontal edge clamping
    /// and smooth 80pt vertical boundary blending (zero Float32 16.77M cliff, zero horizontal cursor drift).
    func computeZoomLayerProjection(
        for layout: TroveLayoutHandle,
        scrollY64: Double,
        scale: Float,
        focal: ZoomFocalAnchor,
        pinnedToTop: Bool,
        source: ZoomSession.Source,
        vw: Float,
        vh: Float,
        st: AppState,
        allowShrinkCentering: Bool = true
    ) -> ZoomLayerProjection {
        let (minSY, maxSY) = scrollYBounds64(forContentHeight64: layout.totalHeight64)
        let clampedSY = min(maxSY, max(minSY, scrollY64))

        // 1. Vertical f64 anchor
        let cardContentY64: Double
        let cardScreenY: Float
        if let r = focal.rect(in: layout) {
            cardContentY64 = r.y + Double(r.h * focal.normY)
            cardScreenY = Float(cardContentY64 - clampedSY)
        } else {
            cardContentY64 = clampedSY + Double(vh * 0.5)
            cardScreenY = vh * 0.5
        }

        let topContentY64 = 14.0
        let topMinScreenY = Float(topContentY64 - minSY)
        let topScreenY = Float(topContentY64 - clampedSY)
        let botContentY64 = layout.totalHeight64
        let botScreenY = Float(botContentY64 - clampedSY)
        let isCursorDriven = (source == .pinch || source == .scrollWheel)

        var anchorContentY64 = cardContentY64
        var anchorScreenY = cardScreenY

        if !isCursorDriven {
            if pinnedToTop {
                anchorContentY64 = topContentY64
                anchorScreenY = topMinScreenY
            } else {
                // Smooth 80pt pivot transition near top/bottom edges for non-cursor slider/step zoom.
                // Using `clampedSY` guarantees `anchorScreenY == anchorContentY64 - clampedSY` at `scale == 1.0`
                // (strict 0.000 pt vertical shift on the commit frame!).
                let distTop = max(0.0, clampedSY - minSY)
                if distTop < 80.0 {
                    let tTop = 1.0 - Double(Self.smoothstep01(Float(distTop / 80.0)))
                    anchorContentY64 = cardContentY64 + (topContentY64 - cardContentY64) * tTop
                    anchorScreenY = cardScreenY + (topScreenY - cardScreenY) * Float(tTop)
                } else if maxSY > minSY + 1.0 {
                    let distBot = max(0.0, maxSY - clampedSY)
                    if distBot < 80.0 {
                        let tBot = 1.0 - Double(Self.smoothstep01(Float(distBot / 80.0)))
                        anchorContentY64 = cardContentY64 + (botContentY64 - cardContentY64) * tBot
                        anchorScreenY = cardScreenY + (botScreenY - cardScreenY) * Float(tBot)
                    }
                }
            }
        } else if scale < 0.999 && !allowShrinkCentering {
            // For macro outgoing layer shrinking below 1.0: prevent empty top gap if scrolled to top
            let mappedTop = anchorScreenY + Float((topContentY64 - anchorContentY64) * Double(scale))
            if mappedTop > topMinScreenY {
                anchorScreenY -= (mappedTop - topMinScreenY)
            }
        }

        // 2. Symmetric Horizontal Centering (Zero Left-Right Tremor Across Column Wraps):
        // Reflowing multi-column grids have fixed viewport margins `[padX, vw - padX]` while a focal
        // card's column wraps arbitrarily (`col 1 -> col 4 -> col 0`) across column counts. Anchoring X
        // to `cardContentX` slams the entire wall ±150..250 pt left/right on every rung boundary!
        // Keep vertical `f64` cursor anchoring exact (`anchorScreenY` / `anchorContentY64`), and ALWAYS
        // expand/contract horizontally symmetrically about viewport center `vw * 0.5` (`0.000 pt` drift).
        let anchorScreenX = vw * 0.5
        let anchorContentX = vw * 0.5

        return ZoomLayerProjection(
            scale: scale,
            anchorScreenX: anchorScreenX,
            anchorContentX: anchorContentX,
            anchorScreenY: anchorScreenY,
            anchorContentY64: anchorContentY64,
            scrollY64: clampedSY
        )
    }

    @inline(__always)
    func projectCardScreenRect(_ r: TroveCardRectV4, using proj: ZoomLayerProjection) -> SIMD4<Float> {
        let sx = proj.anchorScreenX + (r.x - proj.anchorContentX) * proj.scale
        let sy = Float(Double(proj.anchorScreenY) + (r.y - proj.anchorContentY64) * Double(proj.scale))
        return SIMD4<Float>(sx, sy, r.w * proj.scale, r.h * proj.scale)
    }

    /// Symmetric log-space hysteresis half-band around the geometric midpoint between adjacent rungs.
    /// Keeps every column boundary ping-pong-free across ±3% pinch oscillations, ±0.8% dense tremors,
    /// and 1-2px HUD slider wiggles while keeping `|scale - 1.0|` tightly bounded before release.
    @inline(__always)
    static func zoomMidpointHysteresis(halfSpan: Float) -> Float {
        min(0.038, max(0.012, halfSpan * 0.42))
    }

    /// Computes a gentle, strictly-bounded settle velocity pointing ONLY toward `snapLog` so the
    /// critically-damped release spring glides directly onto `snapLog` with 0% overshoot and 0 extra reflows.
    @inline(__always)
    static func clampedZoomReleaseVelocity(rawVel: Float, renderedLogCols: Float, snapLog: Float) -> Float {
        let toTarget = snapLog - renderedLogCols
        guard rawVel * toTarget > 0.0 else { return 0.0 }
        let maxVel = min(2.2, abs(toTarget) * 10.0)
        return min(maxVel, max(-maxVel, rawVel * 0.25))
    }

    /// Single Source of Truth for WYSIWYG zoom release target (`snapCols`):
    /// 1. Inside `displayedCols`'s own symmetric midpoint+hysteresis basin (`[downThresh, upThresh]`):
    ///    ALWAYS lock `snapCols = displayedCols` -> 0 surprise reflows, 0 reverse snaps, gentle ~3–11% tuck!
    /// 2. Only when visual zoom ALREADY crossed past `displayedCols`'s switch threshold (e.g. an ultra-fast
    ///    pinch or HUD slider sweep where `displayedCols` lagged 1 rung behind an in-flight 64 ms dissolve or
    ///    async 500k build, pushing `scale` to ~1.35–1.50x): finish settling into `nearestZoomRung(refFC)`
    ///    so the wall lands on the exact card size the user zoomed/dragged to instead of collapsing back -45%!
    static func resolveReleaseSnapCols(for session: ZoomSession) -> Int {
        let range = session.minCols...session.maxCols
        let logMin = logf(Float(max(1, session.minCols)))
        let logMax = logf(Float(max(session.minCols, session.maxCols)))
        if session.targetLogCols < logMin { return session.minCols }
        if session.targetLogCols > logMax { return session.maxCols }

        let disp = min(session.maxCols, max(session.minCols, session.displayedCols))
        let rungs = zoomRungs(for: range)
        let logDisp = logf(Float(max(1, disp)))
        let refLog = (session.source == .slider)
            ? min(logMax, max(logMin, session.targetLogCols))
            : min(logMax, max(logMin, session.renderedLogCols))

        if let nextR = rungs.first(where: { $0 > disp }) {
            let logNext = logf(Float(max(1, nextR)))
            let halfUp = 0.5 * max(0.01, logNext - logDisp)
            let upThresh = logDisp + halfUp + zoomMidpointHysteresis(halfSpan: halfUp)
            if refLog >= upThresh {
                return nearestZoomRung(for: expf(refLog), in: range)
            }
        }
        if let prevR = rungs.last(where: { $0 < disp }) {
            let logPrev = logf(Float(max(1, prevR)))
            let halfDown = 0.5 * max(0.01, logDisp - logPrev)
            let downThresh = logPrev + halfDown - zoomMidpointHysteresis(halfSpan: halfDown)
            if refLog <= downThresh {
                return nearestZoomRung(for: expf(refLog), in: range)
            }
        }
        return disp
    }

    /// Continuous optical scale for a zoom layer: unclamped across its own symmetric midpoint band
    /// (zero dead-zone freeze, 0.000% crossfade width parity) while preventing non-`maxCols` layers
    /// from collapsing far past their natural switch scale during ultra-fast sweeps.
    @inline(__always)
    static func zoomLayerScale(
        targetUnitW: Float,
        unitSize: Float,
        layerCols: Int,
        minCols: Int,
        maxCols: Int
    ) -> Float {
        let rawScale = targetUnitW / max(1.0, unitSize)
        guard layerCols < maxCols else {
            return min(2.25, max(0.55, rawScale))
        }
        let rungs = zoomRungs(for: minCols...maxCols)
        let nextR = rungs.first(where: { $0 > layerCols }) ?? maxCols
        let halfSpan = 0.5 * max(0.01, logf(Float(max(1, nextR))) - logf(Float(max(1, layerCols))))
        let hyst = zoomMidpointHysteresis(halfSpan: halfSpan)
        let minNaturalScale = max(0.74, expf(-(halfSpan + hyst + 0.015)))
        return min(2.25, max(minNaturalScale, rawScale))
    }

    func activeDisplayedZoomScale(for session: ZoomSession, vw: Float, st: AppState) -> Float {
        let gx = Float(st.displayOptions.gapX)
        let range = session.minCols...session.maxCols
        let logMin = logf(Float(max(1, session.minCols)))
        let logMax = logf(Float(max(session.minCols, session.maxCols)))
        let targetUnitW = Self.continuousTargetVisualUnitSize(
            forLogCols: session.renderedLogCols,
            in: range,
            vw: vw,
            gx: gx,
            mode: st.layoutMode
        )
        let unitDisp = max(1.0, Self.visualUnitSize(forCols: session.displayedCols, vw: vw, gx: gx, mode: st.layoutMode))
        let rawScale = targetUnitW / unitDisp
        if session.renderedLogCols > logMax && session.displayedCols == session.maxCols {
            // Rubber-band over-shrink beyond maxCols
            return min(1.0, max(0.80, rawScale))
        }
        if session.renderedLogCols < logMin && session.displayedCols == session.minCols {
            // Rubber-band over-zoom beyond minCols
            return min(1.24, max(1.0, rawScale))
        }
        return Self.zoomLayerScale(
            targetUnitW: targetUnitW,
            unitSize: unitDisp,
            layerCols: session.displayedCols,
            minCols: session.minCols,
            maxCols: session.maxCols
        )
    }

    func captureFocalAnchorInActiveZoom(session: ZoomSession, atWindowPoint winPt: CGPoint, st: AppState) -> ZoomFocalAnchor? {
        guard let lay = session.layoutsByCols[session.displayedCols] ?? session.layoutsByCols.values.first else {
            return nil
        }
        let scroll64 = session.scrollYByCols[session.displayedCols] ?? currentScrollY64
        let vw = max(240.0, Float(bounds.width))
        let vh = Float(max(200.0, bounds.height))
        let localPt = convert(winPt, from: nil)
        let screenX = Float(localPt.x)
        let screenY = Float(bounds.height - localPt.y)

        // If residual morphing is active, test against live on-screen morphed card rects first!
        if session.useResidualMorph && session.residualsActive && !zoomScreenRectOverridesScratch.isEmpty {
            var bestHit: (idx: UInt32, sr: SIMD4<Float>)? = nil
            var bestDist = Float.greatestFiniteMagnitude
            for (idx, sr) in zoomScreenRectOverridesScratch {
                if screenX >= sr.x && screenX <= sr.x + sr.z && screenY >= sr.y && screenY <= sr.y + sr.w {
                    bestHit = (idx, sr)
                    break
                }
                let dx = max(0.0, max(sr.x - screenX, screenX - (sr.x + sr.z)))
                let dy = max(0.0, max(sr.y - screenY, screenY - (sr.y + sr.w)))
                let d2 = dx * dx + dy * dy
                if d2 < bestDist {
                    bestDist = d2
                    bestHit = (idx, sr)
                }
            }
            if let hit = bestHit, bestDist <= 320.0 * 320.0 {
                let normX = min(1.0, max(0.0, (screenX - hit.sr.x) / max(1.0, hit.sr.z)))
                let normY = min(1.0, max(0.0, (screenY - hit.sr.y) / max(1.0, hit.sr.w)))
                return ZoomFocalAnchor(
                    itemIdx: hit.idx,
                    normX: normX,
                    normY: normY,
                    targetScreenX: hit.sr.x + hit.sr.z * normX,
                    targetScreenY: hit.sr.y + hit.sr.w * normY
                )
            }
        }

        let scale = activeDisplayedZoomScale(for: session, vw: vw, st: st)
        let proj = computeZoomLayerProjection(
            for: lay,
            scrollY64: scroll64,
            scale: scale,
            focal: session.anchor,
            pinnedToTop: session.pinnedToTop,
            source: session.source,
            vw: vw,
            vh: vh,
            st: st
        )

        let safeScale = max(0.20, proj.scale)
        let contentX = proj.anchorContentX + (screenX - proj.anchorScreenX) / safeScale
        let contentY64 = proj.anchorContentY64 + Double(screenY - proj.anchorScreenY) / Double(safeScale)

        guard let (pos, r) = lay.focalCard(x: contentX, y: contentY64) else { return nil }
        let normX = min(1.0, max(0.0, (contentX - r.x) / max(1.0, r.w)))
        let normY = min(1.0, max(0.0, Float(contentY64 - r.y) / max(1.0, r.h)))
        let currentScreenX = proj.anchorScreenX + (r.x + r.w * normX - proj.anchorContentX) * proj.scale
        let currentScreenY = Float(Double(proj.anchorScreenY) + (r.y + Double(r.h * normY) - proj.anchorContentY64) * Double(proj.scale))
        return ZoomFocalAnchor(
            itemIdx: r.item_idx,
            normX: normX,
            normY: normY,
            targetScreenX: currentScreenX,
            targetScreenY: currentScreenY,
            position: pos
        )
    }

    // MARK: - Unified Opaque-Underlay Optical Cross-Dissolve (Zero Strobe, Zero Tremor)

    struct ZoomDissolveWeights {
        let bottomCols: Int
        let topCols: Int
        let bottomAlpha: Float
        let topAlpha: Float
        let isReversed: Bool
        let rawT: Float

        /// Exact combined linear coverage under GPU fullscreen composite `(1 - topA) * Wall_old + topA * Wall_new`.
        /// Always equals `1.000` (0.0% background bleed strobe AND 0.0% lingering underlay in gutters!).
        var combinedCoverageAlpha: Float {
            min(1.0, max(0.0, bottomAlpha + topAlpha))
        }
    }

    @inline(__always)
    static func inverseSmoothstep01(_ y: Float) -> Float {
        let c = min(1.0, max(0.0, y))
        return 0.5 - sinf(asinf(min(1.0, max(-1.0, 1.0 - 2.0 * c))) / 3.0)
    }

    /// Single Source of Truth for true linear GPU wall-to-wall crossfade weights:
    /// `Final(x, y) = (1 - topA) * Wall_old(x, y) + topA * Wall_new(x, y)` where `Wall_old` and `Wall_new`
    /// are each rendered at 100% native opacity against clean `clearColor` (offscreen top-layer composite).
    /// - Background bleed across ALL `t ∈ [0, 1]` is literally `0.000%` (zero strobe).
    /// - Outgoing cards in incoming gutters fade immediately from frame 1 (`1 - topA`) with zero 100%-opaque
    ///   lingering dark underlay and zero cross-layer drop shadow contamination.
    static func zoomDissolveAlphaWeights(for session: ZoomSession, now: CFTimeInterval) -> ZoomDissolveWeights? {
        guard let fromCols = session.handoffFromCols, fromCols != session.displayedCols else {
            return nil
        }
        let rawT = min(1.0, max(0.0, Float((now - session.handoffStart) / max(0.01, session.handoffDuration))))
        if let revTopAlpha = session.handoffReverseTopAlpha {
            let topFade = revTopAlpha * (1.0 - smoothstep01(rawT))
            return ZoomDissolveWeights(
                bottomCols: session.displayedCols,
                topCols: fromCols,
                bottomAlpha: 1.0 - topFade,
                topAlpha: topFade,
                isReversed: true,
                rawT: rawT
            )
        }
        let topA = smoothstep01(rawT)
        return ZoomDissolveWeights(
            bottomCols: fromCols,
            topCols: session.displayedCols,
            bottomAlpha: 1.0 - topA,
            topAlpha: topA,
            isReversed: false,
            rawT: rawT
        )
    }

    @discardableResult
    func ensureZoomRungLayoutReadyIfSmallLibrary(
        in zs: inout ZoomSession,
        cols: Int,
        vw: Float,
        st: AppState
    ) -> Bool {
        let clamped = min(zs.maxCols, max(zs.minCols, cols))
        if zs.layoutsByCols[clamped] != nil {
            if zs.scrollYByCols[clamped] == nil, let lay = zs.layoutsByCols[clamped] {
                zs.scrollYByCols[clamped] = clampedScrollY64(for: lay, focal: zs.anchor, pinnedToTop: zs.pinnedToTop)
            }
            return true
        }
        #if TROVE_VERIFY
        if forceAsyncZoomRungPrebuild {
            return false
        }
        #endif
        guard st.matchedTotal <= 2_000 else { return false }
        let gx = Float(st.displayOptions.gapX)
        let cw = Self.cardWidthForExactCols(clamped, vw: vw, gx: gx)
        guard let built = st.computeLayoutDirect(viewportWidth: vw, cardWidth: cw) else {
            return false
        }
        zs.layoutsByCols[clamped] = built
        zs.scrollYByCols[clamped] = clampedScrollY64(for: built, focal: zs.anchor, pinnedToTop: zs.pinnedToTop)
        return true
    }

    private func triggerZoomCrossDissolve(in zs: inout ZoomSession, to clampedNext: Int, now: CFTimeInterval) {
        clearZoomResiduals()
        zs.useResidualMorph = false
        zs.residualsActive = false
        zs.lastMorphRungChangeTime = now

        // Velocity-adaptive crisp GPU linear wall crossfade:
        // - Calm single-rung zoom & post-release settle: 86 ms (~10 frames @ 120 Hz) velvety smooth dissolve
        // - Active fast multi-rung sweep: 78 ms (~9–10 frames @ 120 Hz) eliminates linear->sRGB tail cliffs with 0 hard cuts!
        let logSpeed = max(abs(zs.logVelocity), abs(zs.gestureLogVelEMA))
        let dissolveDuration: CFTimeInterval = (zs.springTargetLogCols == nil && logSpeed > 1.8) ? 0.078 : 0.086
        if let existingFrom = zs.handoffFromCols {
            let rawT = min(1.0, max(0.0, Float((now - zs.handoffStart) / max(0.01, zs.handoffDuration))))
            if let revTopAlpha = zs.handoffReverseTopAlpha {
                if clampedNext == existingFrom {
                    // Double reversal: resume forward dissolve from exact current top alpha (0.000 discontinuity)
                    let curTopAlpha = revTopAlpha * (1.0 - Self.smoothstep01(rawT))
                    let eqRawT = Double(Self.inverseSmoothstep01(curTopAlpha))
                    zs.handoffFromCols = zs.displayedCols
                    zs.displayedCols = clampedNext
                    zs.handoffReverseTopAlpha = nil
                    zs.handoffDuration = dissolveDuration
                    zs.handoffStart = now - eqRawT * dissolveDuration
                    return
                }
            } else {
                let curTopAlpha = Self.smoothstep01(rawT)
                if clampedNext == existingFrom {
                    if curTopAlpha <= 0.04 {
                        zs.displayedCols = existingFrom
                        zs.handoffFromCols = nil
                        zs.handoffReverseTopAlpha = nil
                    } else {
                        // Exact bit-for-bit C0 reverse across ALL rawT ∈ [0, 1] under linear composite!
                        let oldDisplayed = zs.displayedCols
                        zs.displayedCols = existingFrom
                        zs.handoffFromCols = oldDisplayed
                        zs.handoffStart = now
                        zs.handoffDuration = max(0.032, dissolveDuration * Double(curTopAlpha))
                        zs.handoffReverseTopAlpha = curTopAlpha
                    }
                    return
                }
                // Advancing further in the same direction while top layer is still barely visible (`topAlpha < 0.16`):
                // retarget cleanly without restarting from scratch.
                let logSpan = abs(logf(Float(max(1, clampedNext))) - logf(Float(max(1, existingFrom))))
                if curTopAlpha < 0.16 && logSpan <= 0.70 {
                    zs.displayedCols = clampedNext
                    return
                }
            }
        }
        zs.handoffFromCols = zs.displayedCols
        zs.displayedCols = clampedNext
        zs.handoffStart = now
        zs.handoffDuration = dissolveDuration
        zs.handoffReverseTopAlpha = nil
    }

    @inline(__always)
    static func rectOverlapRatio(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> Float {
        let interW = min(a.x + a.z, b.x + b.z) - max(a.x, b.x)
        if interW <= 0.0 { return 0.0 }
        let interH = min(a.y + a.w, b.y + b.w) - max(a.y, b.y)
        if interH <= 0.0 { return 0.0 }
        let minArea = max(1.0, min(a.z * a.w, b.z * b.w))
        return (interW * interH) / minArea
    }

    /// Transitions `zs.displayedCols` to `nextCols` using unified Opaque-Underlay Optical Cross-Dissolve
    /// across ALL input modalities (`.pinch`, `.scrollWheel`, `.slider`, `.animatedStep`) and ALL column
    /// densities (`1..64 cols`). Bottom layer stays 100% opaque while top layer dissolves in (`0 -> 1`) at
    /// identical visual card width `targetUnitW`, eliminating 100% of full-screen strobe and size pops.
    func triggerZoomRungSwitch(
        in zs: inout ZoomSession,
        to nextCols: Int,
        now: CFTimeInterval,
        vw: Float,
        vh: Float,
        st: AppState,
        shouldAnimate: Bool
    ) {
        let clampedNext = min(zs.maxCols, max(zs.minCols, nextCols))
        guard clampedNext != zs.displayedCols else { return }
        guard ensureZoomRungLayoutReadyIfSmallLibrary(in: &zs, cols: clampedNext, vw: vw, st: st),
              let layNew = zs.layoutsByCols[clampedNext]
        else {
            // Large library rung still prebuilding asynchronously — keep smooth 120Hz optical scaling until ready!
            return
        }
        if zs.scrollYByCols[clampedNext] == nil {
            zs.scrollYByCols[clampedNext] = clampedScrollY64(for: layNew, focal: zs.anchor, pinnedToTop: zs.pinnedToTop)
        }

        // Restrained Force Touch haptic tick when crossing column detents (automatically muted on Reduce Motion)
        if shouldAnimate {
            TroveHaptics.perform(.zoomDetent)
        }

        if !shouldAnimate || zs.layoutsByCols[zs.displayedCols] == nil {
            zs.displayedCols = clampedNext
            zs.handoffFromCols = nil
            zs.handoffReverseTopAlpha = nil
            zs.useResidualMorph = false
            zs.residualsActive = false
            clearZoomResiduals()
            return
        }

        if zs.scrollYByCols[zs.displayedCols] == nil, let layOld = zs.layoutsByCols[zs.displayedCols] {
            zs.scrollYByCols[zs.displayedCols] = clampedScrollY64(for: layOld, focal: zs.anchor, pinnedToTop: zs.pinnedToTop)
        }
        triggerZoomCrossDissolve(in: &zs, to: clampedNext, now: now)
    }

    /// Kept as a zero-cost no-op clearing scratch buffers when residual morphing is inactive.
    func stepZoomCardResiduals(
        in zs: inout ZoomSession,
        now: CFTimeInterval,
        dt: Float,
        vw: Float,
        vh: Float,
        st: AppState
    ) {
        if !zoomScreenRectOverridesScratch.isEmpty {
            zoomScreenRectOverridesScratch.removeAll(keepingCapacity: true)
        }
        if !zoomCardAlphaScratch.isEmpty {
            zoomCardAlphaScratch.removeAll(keepingCapacity: true)
        }
        if !zoomCardResiduals.isEmpty {
            zoomCardResiduals.removeAll(keepingCapacity: true)
        }
        zs.useResidualMorph = false
        zs.residualsActive = false
        zs.lastResidualTime = now
    }

    func updateZoomDisplayedRung(
        in zs: inout ZoomSession,
        now: CFTimeInterval,
        vw: Float,
        vh: Float,
        st: AppState,
        shouldAnimate: Bool
    ) {
        if zs.handoffFromCols != nil {
            let elapsed = now - zs.handoffStart
            if elapsed >= zs.handoffDuration {
                zs.handoffFromCols = nil
                zs.handoffReverseTopAlpha = nil
            }
        }

        let range = zs.minCols...zs.maxCols
        let logMin = logf(Float(max(1, zs.minCols)))
        let logMax = logf(Float(max(zs.minCols, zs.maxCols)))
        let logFC = min(logMax, max(logMin, zs.renderedLogCols))
        let fc = expf(logFC)

        if !shouldAnimate {
            let targetR = Self.nearestZoomRung(for: fc, in: range)
            if ensureZoomRungLayoutReadyIfSmallLibrary(in: &zs, cols: targetR, vw: vw, st: st) {
                zs.displayedCols = targetR
            }
            zs.handoffFromCols = nil
            zs.handoffReverseTopAlpha = nil
            zs.useResidualMorph = false
            zs.residualsActive = false
            clearZoomResiduals()
            return
        }

        let rungs = Self.zoomRungs(for: range)
        let prevRung = rungs.last(where: { $0 < zs.displayedCols })
        let nextRung = rungs.first(where: { $0 > zs.displayedCols })
        let spTargetInt = zs.springTargetLogCols.map {
            Self.nearestZoomRung(for: expf(min(logMax, max(logMin, $0))), in: range)
        }
        let logDisp = logf(Float(max(1, zs.displayedCols)))

        // Never hard-cut an active dissolve while `Wall_old` is still visibly blended:
        // In linear-light compositing, cutting off even the last 10% (`rawT >= 0.90`, `bottomLinear ≈ 0.12`)
        // creates an sRGB gamma cliff (`0.12^(1/2.2) ≈ 0.38 -> 0.00` in 1 frame!). Only allow exact C0
        // reversals mid-dissolve; wait the final ~1 frame until `elapsed >= handoffDuration` (`activeDissolve == nil`)
        // before launching the next rung's dissolve.
        let activeDissolve = Self.zoomDissolveAlphaWeights(for: zs, now: now)
        let canSwitchTo: (Int) -> Bool = { candidate in
            guard let d = activeDissolve else { return true }
            if !d.isReversed && candidate == d.bottomCols { return true }
            if d.isReversed && candidate == d.topCols { return true }
            return false
        }

        // Unified Symmetric Midpoint Hysteresis across ALL 4 input sources (`.pinch`, `.scrollWheel`, `.slider`, `.animatedStep`):
        // - Every rung `c` owns the symmetric log-space interval centered at `ln(c)` between its adjacent midpoints:
        //   UP (`c -> nextR`) triggers at `M_up + hystUp`; DOWN (`c -> prevR`) triggers at `M_down - hystDown`.
        // - Because `displayedCols` already matches `nearestZoomRung` across ~94% of every rung and release locks
        //   strictly onto `displayedCols` (WYSIWYG), releasing fingers causes 0 surprise column reflows and only
        //   a minimal (~4–11%) elastic tuck to `scale == 1.000`!
        let allowUp = (spTargetInt == nil || spTargetInt! > zs.displayedCols)
        if allowUp, let nextR = nextRung {
            let logNext = logf(Float(max(1, nextR)))
            let halfSpanUp = 0.5 * max(0.01, logNext - logDisp)
            let midUp = logDisp + halfSpanUp
            let hystUp = Self.zoomMidpointHysteresis(halfSpan: halfSpanUp)
            let upThreshold: Float = (spTargetInt != nil)
                ? (logDisp + 0.45 * (logNext - logDisp))
                : (midUp + hystUp)
            let immediateStepUp = (zs.source == .animatedStep && spTargetInt != nil && spTargetInt! > zs.displayedCols)
            if logFC >= upThreshold || immediateStepUp {
                var desired = max(nextR, Self.nearestZoomRung(for: fc, in: range))
                if let sp = spTargetInt { desired = min(desired, sp) }
                _ = ensureZoomRungLayoutReadyIfSmallLibrary(in: &zs, cols: desired, vw: vw, st: st)
                if let readyDest = rungs.last(where: { $0 > zs.displayedCols && $0 <= desired && zs.layoutsByCols[$0] != nil }),
                   canSwitchTo(readyDest)
                {
                    triggerZoomRungSwitch(in: &zs, to: readyDest, now: now, vw: vw, vh: vh, st: st, shouldAnimate: shouldAnimate)
                    return
                }
            }
        }

        let allowDown = (spTargetInt == nil || spTargetInt! < zs.displayedCols)
        if allowDown, let prevR = prevRung {
            let logPrev = logf(Float(max(1, prevR)))
            let halfSpanDown = 0.5 * max(0.01, logDisp - logPrev)
            let midDown = logPrev + halfSpanDown
            let hystDown = Self.zoomMidpointHysteresis(halfSpan: halfSpanDown)
            let downThreshold: Float = (spTargetInt != nil && spTargetInt! <= prevR)
                ? (logPrev + 0.55 * (logDisp - logPrev))
                : (midDown - hystDown)
            if logFC <= downThreshold {
                var desired = min(prevR, Self.nearestZoomRung(for: fc, in: range))
                if let sp = spTargetInt { desired = max(desired, sp) }
                _ = ensureZoomRungLayoutReadyIfSmallLibrary(in: &zs, cols: desired, vw: vw, st: st)
                if let readyDest = rungs.first(where: { $0 >= desired && $0 < zs.displayedCols && zs.layoutsByCols[$0] != nil }),
                   canSwitchTo(readyDest)
                {
                    triggerZoomRungSwitch(in: &zs, to: readyDest, now: now, vw: vw, vh: vh, st: st, shouldAnimate: shouldAnimate)
                    return
                }
            }
        }
    }

    // MARK: - Asynchronous Background V4 Rung Prebuilder (`#76 trove_layout_compute_v4_ex`, 256-bucket terrain)

    func scheduleZoomRungPrebuild(in session: inout ZoomSession, st: AppState, priorityCols: [Int] = []) {
        guard let lib = st.libHandle,
              let qh = st.queryHandle,
              st.effectiveLayoutModeRaw != WallLayoutMode.list.rawValue
        else { return }

        // O(1) dirty-gated Rust view-meta sync on MainActor before dispatching off-main V4 layout jobs.
        st.syncViewMetaToRust()

        let vw = max(240.0, Float(bounds.width))
        let gx = Float(st.displayOptions.gapX)
        let gy = Float(st.displayOptions.gapY)
        let capH = st.displayOptions.captionHeight
        let range = session.minCols...session.maxCols
        let rungs = Self.zoomRungs(for: range)
        let logMin = logf(Float(max(1, session.minCols)))
        let logMax = logf(Float(max(session.minCols, session.maxCols)))

        let clampedRenderedFC = expf(min(logMax, max(logMin, session.renderedLogCols)))
        let clampedTargetFC = expf(min(logMax, max(logMin, session.targetLogCols)))
        let (loRung, hiRung) = Self.bracketRungs(for: clampedRenderedFC, in: range)
        let (targetLo, targetHi) = Self.bracketRungs(for: clampedTargetFC, in: range)

        // Build ordered candidate list: priority targets first, then ±1, then ±2 adjacent rungs!
        var orderedCols: [Int] = []
        orderedCols.reserveCapacity(12)
        var neededSet: Set<Int> = []
        @inline(__always)
        func consider(_ c: Int) {
            let clamped = min(session.maxCols, max(session.minCols, c))
            if neededSet.insert(clamped).inserted {
                orderedCols.append(clamped)
            }
        }

        for p in priorityCols { consider(p) }
        if let spLog = session.springTargetLogCols {
            consider(Self.nearestZoomRung(for: expf(min(logMax, max(logMin, spLog))), in: range))
        }
        consider(session.displayedCols)
        consider(loRung)
        consider(hiRung)
        consider(targetLo)
        consider(targetHi)
        if let fromCols = session.handoffFromCols {
            consider(fromCols)
        }
        if let dispIdx = rungs.firstIndex(of: session.displayedCols) {
            if dispIdx - 1 >= 0 { consider(rungs[dispIdx - 1]) }
            if dispIdx + 1 < rungs.count { consider(rungs[dispIdx + 1]) }
            if dispIdx - 2 >= 0 { consider(rungs[dispIdx - 2]) }
            if dispIdx + 2 < rungs.count { consider(rungs[dispIdx + 2]) }
        }

        let mode = st.layoutMode
        let groupBy = st.displayOptions.groupBy
        let modeRawOverride = st.effectiveLayoutModeRaw
        let lensFlags = st.effectiveLayoutLensFlags
        let epoch = zoomRungBuildEpoch

        for cols in orderedCols {
            if session.layoutsByCols[cols] != nil || zoomRungInFlightCols.contains(cols) {
                continue
            }
            zoomRungInFlightCols.insert(cols)
            let cw = Self.cardWidthForExactCols(cols, vw: vw, gx: gx)
            let m = Self.effectiveLayoutMetrics(
                viewportWidth: vw,
                cardWidth: cw,
                baseGapX: gx,
                baseGapY: gy,
                baseCaptionH: capH
            )
            zoomRungQueue.addOperation { [weak self] in
                guard let built = lib.computeLayoutV4(
                    query: qh,
                    viewportWidth: vw,
                    cardWidth: cw,
                    gapX: m.gapX,
                    gapY: m.gapY,
                    captionHeight: m.captionHeight,
                    padX: m.padX,
                    padTop: 14.0,
                    padBottom: 24.0,
                    sectionHeaderHeight: 34.0,
                    mode: mode,
                    groupBy: groupBy,
                    modeRawOverride: modeRawOverride,
                    lensFlags: lensFlags,
                    terrainBucketCount: Int(TROVE_TERRAIN_BUCKETS_MAX)
                ) else {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.zoomRungBuildEpoch == epoch else { return }
                        self.zoomRungInFlightCols.remove(cols)
                    }
                    return
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.zoomRungBuildEpoch == epoch else { return }
                    self.zoomRungInFlightCols.remove(cols)
                    guard var zs = self.zoomSession else { return }
                    if zs.layoutsByCols[cols] == nil {
                        zs.layoutsByCols[cols] = built
                        zs.scrollYByCols[cols] = self.clampedScrollY64(for: built, focal: zs.anchor, pinnedToTop: zs.pinnedToTop)
                        self.zoomSession = zs
                        self.requestRender()
                    }
                }
            }
        }

        // Bounded LRU eviction for cached rungs (keep memory lean on 500k libraries)
        let maxCachedRungs = (st.matchedTotal > 100_000) ? 4 : 10
        if session.layoutsByCols.count > maxCachedRungs {
            let curLog = session.renderedLogCols
            let sortedExtras = session.layoutsByCols.keys
                .filter { !neededSet.contains($0) }
                .sorted { abs(logf(Float($0)) - curLog) > abs(logf(Float($1)) - curLog) }
            for k in sortedExtras {
                if session.layoutsByCols.count <= maxCachedRungs { break }
                session.layoutsByCols.removeValue(forKey: k)
                session.scrollYByCols.removeValue(forKey: k)
            }
        }
    }

    func ensureZoomBracketLayouts(in session: inout ZoomSession, st: AppState) {
        scheduleZoomRungPrebuild(in: &session, st: st)
    }

    func startOrReuseZoomSession(source: ZoomSession.Source, atWindowPoint winPt: CGPoint?) -> ZoomSession? {
        guard let st = appState, st.layoutMode != .list else { return nil }

        // Clean mutual-exclusion handoff if zoom starts during an active resize session
        if let rs = resizeSession {
            let curBoundsW = max(240.0, Float(bounds.width))
            let handedLayout: TroveLayoutHandle
            let handedW: Float
            let handedSY: Double
            if abs(rs.renderedWidth - curBoundsW) > 1.0,
               let recomputed = st.computeLayoutDirect(viewportWidth: curBoundsW, cardWidth: liveCardWidth, fittedColumns: workspaceColumns)
            {
                handedLayout = recomputed
                handedW = curBoundsW
                if rs.pinnedToTop {
                    handedSY = -Double(topContentInset + displayedTopExtra)
                } else if let focal = rs.focalAnchor {
                    handedSY = clampedScrollY64(for: recomputed, focal: focal, pinnedToTop: false)
                } else {
                    let (minSY, maxSY) = scrollYBounds64(forContentHeight64: recomputed.totalHeight64)
                    handedSY = min(maxSY, max(minSY, Double(rs.liveScrollY)))
                }
            } else {
                handedLayout = rs.currentLayout
                handedW = rs.renderedWidth
                handedSY = Double(rs.liveScrollY)
            }
            rs.settleWork?.cancel()
            resizeSession = nil // didSet clears springs & unconditionally restores presentsWithTransaction = false
            lastReportedViewportWidth = handedW
            lastLayoutIdentity = ObjectIdentifier(handedLayout)
            syncDocumentSize(forContentHeight: handedLayout.totalHeight, viewportWidth: CGFloat(handedW))
            setScrollY64(handedSY)
            st.viewportWidth = handedW
            st.layoutHandle = handedLayout
            st.layoutCols = handedLayout.cols
        }

        guard let curLayout = activeLayout else { return nil }
        syncSubViewFramesAndDrawable()
        smoothScrollTargetY = nil
        clearAnimatedRects()

        // W-3 fix: NEVER slam `overlayChromeAlpha = 0.0` on frame 0!
        // Card chrome smoothly fades over ~85ms in `stepInteractionAnimations` while virtual card bodies stay visible!

        let vw = max(240.0, Float(bounds.width))
        let gx = Float(st.displayOptions.gapX)
        let range = Self.columnRange(forViewportWidth: vw, gapX: gx)
        let logMin = logf(Float(max(1, range.lowerBound)))
        let logMax = logf(Float(max(range.lowerBound, range.upperBound)))
        let now = CACurrentMediaTime()

        if var existing = zoomSession {
            let oldAnchor = existing.anchor
            let oldSource = existing.source
            existing.source = source
            existing.minCols = range.lowerBound
            existing.maxCols = range.upperBound
            existing.renderedLogCols = min(logMax + 0.25, max(logMin - 0.25, existing.renderedLogCols))
            if source != .animatedStep {
                // Resume cleanly from current on-screen renderedLogCols instead of lurching
                existing.rawTargetLogCols = min(logMax, max(logMin, existing.renderedLogCols))
                existing.targetLogCols = existing.renderedLogCols
                existing.logVelocity = 0.0
                existing.gestureLogVelEMA = 0.0
                existing.lastInputLogCols = existing.targetLogCols
                existing.lastInputTime = now
            } else {
                existing.targetLogCols = min(logMax, max(logMin, existing.targetLogCols))
                existing.rawTargetLogCols = existing.targetLogCols
            }
            existing.displayedCols = min(range.upperBound, max(range.lowerBound, existing.displayedCols))
            if let fromCols = existing.handoffFromCols,
               (fromCols < range.lowerBound || fromCols > range.upperBound || fromCols == existing.displayedCols)
            {
                existing.handoffFromCols = nil
                existing.handoffReverseTopAlpha = nil
            }
            existing.springTargetLogCols = nil

            if source == .pinch || source == .scrollWheel {
                existing.pinnedToTop = false
            }

            if let winPt {
                let localPt = convert(winPt, from: nil)
                let curScreenX = Float(localPt.x)
                let curScreenY = Float(bounds.height - localPt.y)
                let distFromOldAnchor = hypotf(curScreenX - oldAnchor.targetScreenX, curScreenY - oldAnchor.targetScreenY)
                // Preserve existing focal anchor across brief pause->resume when pointer stayed within 48 pt
                let shouldRecapture = (source != oldSource) || (distFromOldAnchor >= 48.0)
                if shouldRecapture, let newAnchor = captureFocalAnchorInActiveZoom(session: existing, atWindowPoint: winPt, st: st) {
                    let vh = Float(max(200.0, bounds.height))
                    var acceptNewAnchor = true
                    if !existing.pinnedToTop,
                       let layDisp = existing.layoutsByCols[existing.displayedCols],
                       let rDisp = newAnchor.rect(in: layDisp)
                    {
                        let (minSY, maxSY) = scrollYBounds64(forContentHeight64: layDisp.totalHeight64)
                        let prevDispScroll = existing.scrollYByCols[existing.displayedCols] ?? currentScrollY64
                        let wasEdgeClamped = (prevDispScroll <= minSY + 0.5) || (maxSY > minSY + 1.0 && prevDispScroll >= maxSY - 0.5)
                        let rawDispScroll = (rDisp.y + Double(rDisp.h * newAnchor.normY)) - Double(newAnchor.targetScreenY)
                        let wouldEdgeClamp = (rawDispScroll <= minSY + 0.5) || (maxSY > minSY + 1.0 && rawDispScroll >= maxSY - 0.5)
                        if !wasEdgeClamped && wouldEdgeClamp && source != .pinch && source != .scrollWheel {
                            acceptNewAnchor = false
                        }
                    }
                    if acceptNewAnchor {
                        var preservedHandoffScroll: Double? = nil
                        if let fromCols = existing.handoffFromCols,
                           let layOut = existing.layoutsByCols[fromCols],
                           let oldScrollOut = existing.scrollYByCols[fromCols]
                        {
                            if existing.pinnedToTop {
                                let (minSYOut, _) = scrollYBounds64(forContentHeight64: layOut.totalHeight64)
                                preservedHandoffScroll = minSYOut
                            } else if let rOutNew = newAnchor.rect(in: layOut) {
                                let targetUnitW = Self.continuousTargetVisualUnitSize(
                                    forLogCols: existing.renderedLogCols,
                                    in: existing.minCols...existing.maxCols,
                                    vw: vw,
                                    gx: gx,
                                    mode: st.layoutMode
                                )
                                let unitOut = max(1.0, Self.visualUnitSize(forCols: fromCols, vw: vw, gx: gx, mode: st.layoutMode))
                                let scaleOut = min(2.25, max(0.55, targetUnitW / unitOut))
                                let oldProjOut = computeZoomLayerProjection(
                                    for: layOut,
                                    scrollY64: oldScrollOut,
                                    scale: scaleOut,
                                    focal: oldAnchor,
                                    pinnedToTop: existing.pinnedToTop,
                                    source: oldSource,
                                    vw: vw,
                                    vh: vh,
                                    st: st,
                                    allowShrinkCentering: false
                                )
                                let newContentYOut = rOutNew.y + Double(rOutNew.h * newAnchor.normY)
                                let newScreenYOut = Double(oldProjOut.anchorScreenY) + (newContentYOut - oldProjOut.anchorContentY64) * Double(scaleOut)
                                let (minSYOut, maxSYOut) = scrollYBounds64(forContentHeight64: layOut.totalHeight64)
                                preservedHandoffScroll = min(maxSYOut, max(minSYOut, newContentYOut - newScreenYOut))
                            } else {
                                preservedHandoffScroll = oldScrollOut
                            }
                        }

                        existing.anchor = newAnchor
                        for (c, lay) in existing.layoutsByCols {
                            if let fromCols = existing.handoffFromCols, c == fromCols, let kept = preservedHandoffScroll {
                                existing.scrollYByCols[c] = kept
                            } else {
                                existing.scrollYByCols[c] = clampedScrollY64(for: lay, focal: newAnchor, pinnedToTop: existing.pinnedToTop)
                            }
                        }
                    }
                }
            }
            return existing
        }

        let curCols = min(range.upperBound, max(range.lowerBound, curLayout.cols))
        guard let anchor = captureFocalAnchor(atWindowPoint: winPt) else { return nil }

        let (minSY, maxSY) = scrollYBounds64(forContentHeight64: curLayout.totalHeight64)
        let curSY64 = min(maxSY, max(minSY, currentScrollY64))
        // Cursor-driven gestures (pinch / ⌘+scroll) always anchor to the cursor card rather than pinning to top!
        let pinnedToTop = (source != .pinch && source != .scrollWheel) && (curSY64 <= minSY + 6.0)
        let initialSY64 = pinnedToTop ? minSY : curSY64
        let initLog = logf(Float(max(1, curCols)))

        zoomRungBuildEpoch &+= 1
        zoomRungInFlightCols.removeAll(keepingCapacity: true)
        clearZoomResiduals()

        var session = ZoomSession(
            source: source,
            anchor: anchor,
            pinnedToTop: pinnedToTop,
            minCols: range.lowerBound,
            maxCols: range.upperBound,
            rawTargetLogCols: initLog,
            targetLogCols: initLog,
            renderedLogCols: initLog,
            springTargetLogCols: nil,
            logVelocity: 0.0,
            lastInputLogCols: initLog,
            lastInputTime: now,
            gestureLogVelEMA: 0.0,
            displayedCols: curCols,
            useResidualMorph: false,
            residualsActive: false,
            lastResidualTime: now,
            lastMorphRungChangeTime: now,
            handoffFromCols: nil,
            handoffStart: 0.0,
            handoffDuration: 0.068,
            handoffReverseTopAlpha: nil,
            layoutsByCols: [curCols: curLayout],
            scrollYByCols: [curCols: initialSY64]
        )
        // Immediately kick off async prebuild of adjacent ±1 and ±2 rungs (zero MainActor stall!)
        scheduleZoomRungPrebuild(in: &session, st: st)
        return session
    }

    func commitZoomSession(cols targetCols: Int, session: ZoomSession) {
        guard let st = appState else {
            zoomSession = nil
            return
        }
        let c = min(session.maxCols, max(session.minCols, targetCols))
        let vw = max(240.0, Float(bounds.width))
        let gx = Float(st.displayOptions.gapX)
        let cw = Self.cardWidthForExactCols(c, vw: vw, gx: gx)

        let finalLayout: TroveLayoutHandle
        if let cached = session.layoutsByCols[c] {
            finalLayout = cached
        } else if let built = st.computeLayoutDirect(viewportWidth: vw, cardWidth: cw) {
            finalLayout = built
        } else {
            zoomSession = nil
            st.commitCardWidth(cw)
            return
        }

        let finalScrollY64 = session.scrollYByCols[c] ?? clampedScrollY64(for: finalLayout, focal: session.anchor, pinnedToTop: session.pinnedToTop)
        modifierScrollZoomSettleWork?.cancel()
        modifierScrollZoomSettleWork = nil
        clearZoomResiduals()
        pendingCommittedScrollY64 = finalScrollY64
        zoomSession = nil
        st.commitZoomLayout(finalLayout, cardWidth: cw, scrollY: Float(finalScrollY64))
        pendingCommittedScrollY64 = nil
    }

    func applyCommittedZoomLayout(_ layout: TroveLayoutHandle, cardWidth cw: Float, scrollY: Float) {
        lastLayoutIdentity = ObjectIdentifier(layout)
        liveCardWidth = cw
        syncDocumentSize()
        let exactY64 = pendingCommittedScrollY64 ?? Double(scrollY)
        pendingCommittedScrollY64 = nil
        setScrollY64(exactY64)
        publishMacroTerrainSnapshotForceNow(markScrolling: true)
        scheduleTerrainScrollSettlePublish()
        requestRender()
    }

    func setLiveZoomNormalized(_ normalized: Float, isEnded: Bool) {
        guard let st = appState else { return }
        let shouldAnimate = st.displayOptions.enableAnimations && !cachedReduceMotion
        if st.layoutMode == .list || activeLayout == nil || activeLayout?.count == 0 {
            let vw = max(240.0, Float(bounds.width))
            let gx = Float(st.displayOptions.gapX)
            let range = Self.columnRange(forViewportWidth: vw, gapX: gx)
            let fc = Self.floatCols(forNormalized: normalized, range: range)
            let cw = Self.cardWidthForExactCols(Int(fc.rounded()), vw: vw, gx: gx)
            if isEnded { st.commitCardWidth(cw) } else { liveCardWidth = cw }
            return
        }
        guard var session = startOrReuseZoomSession(source: .slider, atWindowPoint: nil) else { return }
        let range = session.minCols...session.maxCols
        let targetFC = Self.floatCols(forNormalized: normalized, range: range)
        let targetLog = logf(max(1.0, targetFC))
        session.rawTargetLogCols = targetLog
        session.targetLogCols = targetLog
        session.springTargetLogCols = nil
        if !shouldAnimate {
            session.renderedLogCols = targetLog
            session.logVelocity = 0.0
            let snapImmediate = Self.nearestZoomRung(for: targetFC, in: range)
            if session.layoutsByCols[snapImmediate] != nil {
                session.displayedCols = snapImmediate
            }
            session.handoffFromCols = nil
            session.handoffReverseTopAlpha = nil
            clearZoomResiduals()
            session.residualsActive = false
        }
        let gx = Float(st.displayOptions.gapX)
        let vw = max(240.0, Float(bounds.width))
        liveCardWidth = Self.cardWidthForExactCols(Int(targetFC.rounded()), vw: vw, gx: gx)

        if isEnded {
            // WYSIWYG Release: lock onto `displayedCols` inside its midpoint basin (0 surprise reflows!),
            // or finish catching up if a fast slider sweep crossed past `displayedCols`'s threshold.
            let snapCols: Int = shouldAnimate
                ? Self.resolveReleaseSnapCols(for: session)
                : Self.nearestZoomRung(for: targetFC, in: range)
            let snapLog = logf(Float(max(1, snapCols)))
            if !shouldAnimate
                || (abs(snapLog - session.renderedLogCols) < 0.0005
                    && session.displayedCols == snapCols
                    && session.handoffFromCols == nil)
            {
                commitZoomSession(cols: snapCols, session: session)
            } else {
                session.rawTargetLogCols = snapLog
                session.targetLogCols = snapLog
                session.springTargetLogCols = snapLog
                session.logVelocity = Self.clampedZoomReleaseVelocity(
                    rawVel: session.logVelocity,
                    renderedLogCols: session.renderedLogCols,
                    snapLog: snapLog
                )
                session.lastMorphRungChangeTime = 0.0
                scheduleZoomRungPrebuild(in: &session, st: st, priorityCols: [snapCols])
                zoomSession = session
                syncLiveZoomHudState(for: session, force: true)
            }
        } else {
            scheduleZoomRungPrebuild(in: &session, st: st)
            zoomSession = session
            // Note: `syncLiveZoomHudState` is a no-op during active slider drag (zero SwiftUI storm!)
            syncLiveZoomHudState(for: session)
        }
        requestRender()
    }

    func stepZoomColumns(_ deltaSteps: Int, atWindowPoint winPt: CGPoint? = nil) {
        guard let st = appState, st.layoutMode != .list, activeLayout != nil else { return }
        let shouldAnimate = st.displayOptions.enableAnimations && !cachedReduceMotion
        let wasReusingSession = (zoomSession != nil)
        let prevBaseTarget = zoomSession?.springTargetLogCols.map { Int(expf($0).rounded()) }
        guard var session = startOrReuseZoomSession(source: .animatedStep, atWindowPoint: winPt) else { return }
        if !wasReusingSession {
            session.logVelocity = 0.0
        }
        let range = session.minCols...session.maxCols
        let rungs = Self.zoomRungs(for: range)
        let curCols = prevBaseTarget ?? Self.nearestZoomRung(for: session.targetFloatCols, in: range)
        let curIdx = rungs.firstIndex(of: curCols)
            ?? rungs.enumerated().min(by: { abs($0.element - curCols) < abs($1.element - curCols) })?.offset
            ?? 0
        let nextIdx = min(rungs.count - 1, max(0, curIdx + deltaSteps))
        let nextCols = rungs[nextIdx]
        let nextLog = logf(Float(max(1, nextCols)))
        if !shouldAnimate
            || (nextCols == Self.nearestZoomRung(for: session.renderedFloatCols, in: range)
                && abs(session.renderedLogCols - nextLog) < 0.0005
                && session.displayedCols == nextCols
                && session.handoffFromCols == nil)
        {
            commitZoomSession(cols: nextCols, session: session)
            return
        }
        session.rawTargetLogCols = nextLog
        session.targetLogCols = nextLog
        session.springTargetLogCols = nextLog
        session.lastMorphRungChangeTime = 0.0
        let vw = max(240.0, Float(bounds.width))
        _ = ensureZoomRungLayoutReadyIfSmallLibrary(in: &session, cols: nextCols, vw: vw, st: st)
        scheduleZoomRungPrebuild(in: &session, st: st, priorityCols: [nextCols])
        zoomSession = session
        syncLiveZoomHudState(for: session, force: true)
        requestRender()
    }

    func resetZoomToDefault() {
        guard let st = appState, st.layoutMode != .list else { return }
        let shouldAnimate = st.displayOptions.enableAnimations && !cachedReduceMotion
        let vw = max(240.0, Float(bounds.width))
        let gx = Float(st.displayOptions.gapX)
        let range = Self.columnRange(forViewportWidth: vw, gapX: gx)
        let rawDefaultCols = Self.colsForCardWidth(220.0, vw: vw, gx: gx)
        let defaultCols = Self.nearestZoomRung(for: Float(rawDefaultCols), in: range)
        if activeLayout == nil || !shouldAnimate {
            st.commitCardWidth(Self.cardWidthForExactCols(defaultCols, vw: vw, gx: gx))
            return
        }
        guard var session = startOrReuseZoomSession(source: .animatedStep, atWindowPoint: nil) else { return }
        let defaultLog = logf(Float(max(1, defaultCols)))
        session.rawTargetLogCols = defaultLog
        session.targetLogCols = defaultLog
        session.springTargetLogCols = defaultLog
        session.lastMorphRungChangeTime = 0.0
        _ = ensureZoomRungLayoutReadyIfSmallLibrary(in: &session, cols: defaultCols, vw: vw, st: st)
        scheduleZoomRungPrebuild(in: &session, st: st, priorityCols: [defaultCols])
        zoomSession = session
        syncLiveZoomHudState(for: session, force: true)
        requestRender()
    }

    // MARK: - 120Hz Active-Only Interaction Animations

    func stepInteractionAnimations(
        now: CFTimeInterval,
        selected: Set<UInt32>,
        primary: UInt32? = nil,
        layout: TroveLayoutHandle?,
        enableAnimations: Bool
    ) -> Bool {
        let shouldAnimate = enableAnimations && !cachedReduceMotion
        let refreshHz = max(60.0, Double(window?.screen?.maximumFramesPerSecond ?? 120))
        let nominalDt = Float(1.0 / refreshHz)
        let clampedAnimNow = max(lastAnimTime, now)
        let isIdleWake = displayLinkWasPaused || lastAnimTime <= 0.0 || (clampedAnimNow - lastAnimTime) > 0.12
        let rawDt = isIdleWake ? nominalDt : Float(clampedAnimNow - lastAnimTime)
        let dt = min(Float(1.0 / 24.0), max(Float(1.0 / 240.0), rawDt))
        lastAnimTime = clampedAnimNow
        displayLinkWasPaused = false
        let alpha = 1.0 - exp(-dt * 18.0)
        let selectAlpha = 1.0 - exp(-dt * 28.0)
        var animating = false

        // Smart floating top/bottom headroom lockstep glide (zero jump when scrolled down)
        let kHeadroom = 1.0 - exp(-dt * 22.0)
        var headroomInsetsDirty = false
        var nextHeadroomScrollY: Float? = nil

        if abs(displayedTopExtra - floatingTopExtra) > 0.05 {
            if !shouldAnimate {
                displayedTopExtra = floatingTopExtra
            } else {
                let next = displayedTopExtra + (floatingTopExtra - displayedTopExtra) * CGFloat(kHeadroom)
                if abs(floatingTopExtra - next) <= 0.25 {
                    displayedTopExtra = floatingTopExtra
                } else {
                    displayedTopExtra = next
                    animating = true
                }
            }
            headroomInsetsDirty = true
            if lockTopDuringHeadroomAnim {
                nextHeadroomScrollY = -Float(topContentInset + displayedTopExtra)
            }
            if abs(displayedTopExtra - floatingTopExtra) <= 0.05 {
                lockTopDuringHeadroomAnim = false
            }
        } else if lockTopDuringHeadroomAnim {
            displayedTopExtra = floatingTopExtra
            lockTopDuringHeadroomAnim = false
        }

        if abs(displayedBottomExtra - floatingBottomExtra) > 0.05 {
            if !shouldAnimate {
                displayedBottomExtra = floatingBottomExtra
            } else {
                let next = displayedBottomExtra + (floatingBottomExtra - displayedBottomExtra) * CGFloat(kHeadroom)
                if abs(floatingBottomExtra - next) <= 0.25 {
                    displayedBottomExtra = floatingBottomExtra
                } else {
                    displayedBottomExtra = next
                    animating = true
                }
            }
            headroomInsetsDirty = true
            if lockBottomDuringHeadroomAnim && nextHeadroomScrollY == nil {
                let minY = -Float(topContentInset + displayedTopExtra)
                let docH = Float(documentView.frame.height)
                let vh = Float(bounds.height)
                let botIns = Float(72.0 + displayedBottomExtra)
                nextHeadroomScrollY = max(minY, docH + botIns - vh)
            }
            if abs(displayedBottomExtra - floatingBottomExtra) <= 0.05 {
                lockBottomDuringHeadroomAnim = false
            }
        } else if lockBottomDuringHeadroomAnim {
            displayedBottomExtra = floatingBottomExtra
            lockBottomDuringHeadroomAnim = false
        }

        if headroomInsetsDirty {
            applyScrollContentInsets(targetScrollY: nextHeadroomScrollY ?? currentScrollY)
        }

        if let targetY = smoothScrollTargetY {
            let minY = -Float(scrollView.contentInsets.top)
            let maxY = max(minY, Float(documentView.frame.height + scrollView.contentInsets.bottom - bounds.height))
            let clampedTarget = min(maxY, max(minY, targetY))
            if !shouldAnimate {
                setScrollY(clampedTarget, resetVelocity: false)
                smoothScrollTargetY = nil
            } else {
                let curY = currentScrollY
                let kScroll = 1.0 - exp(-dt * 20.0)
                let nextY = curY + (clampedTarget - curY) * kScroll
                if abs(clampedTarget - nextY) <= 0.4 {
                    setScrollY(clampedTarget, resetVelocity: false)
                    smoothScrollTargetY = nil
                } else {
                    setScrollY(nextY, resetVelocity: false)
                    animating = true
                }
            }
        }

        // Hover active-only transition map (removed once settled at 0.0 or 1.0)
        if hoveredIdx != prevHoveredIdx {
            if shouldAnimate {
                if let old = prevHoveredIdx, hoverAnim[old] == nil {
                    hoverAnim[old] = 1.0
                }
                if let cur = hoveredIdx, hoverAnim[cur] == nil {
                    hoverAnim[cur] = 0.0
                }
            } else {
                hoverAnim.removeAll(keepingCapacity: true)
            }
            prevHoveredIdx = hoveredIdx
        }
        if !hoverAnim.isEmpty {
            if !shouldAnimate {
                hoverAnim.removeAll(keepingCapacity: true)
            } else {
                for key in Array(hoverAnim.keys) {
                    let target: Float = (hoveredIdx == key) ? 1.0 : 0.0
                    let cur = hoverAnim[key] ?? 0.0
                    let next = cur + (target - cur) * alpha
                    if abs(target - next) <= 0.004 {
                        hoverAnim.removeValue(forKey: key)
                    } else {
                        hoverAnim[key] = next
                        animating = true
                    }
                }
            }
        }

        // Selection active-only transition map (lightweight O(1) CoW check + crisp ~110ms settle + safe >256 swap snap)
        let selectionChanged = (selected.count != prevSelectedCount)
            || (primary != prevSelectedPrimary)
            || (selected != prevSelectedSnapshot)
        if selectionChanged {
            if !shouldAnimate
                || abs(selected.count - prevSelectedCount) > 256
                || (selected.count > 256 && prevSelectedCount > 256)
            {
                selectAnim.removeAll(keepingCapacity: true)
            } else {
                var deltaCount = 0
                var exceeded = false
                for added in selected where !prevSelectedSnapshot.contains(added) {
                    deltaCount += 1
                    if deltaCount > 256 {
                        exceeded = true
                        break
                    }
                    if selectAnim[added] == nil { selectAnim[added] = 0.0 }
                }
                if !exceeded {
                    for removed in prevSelectedSnapshot where !selected.contains(removed) {
                        deltaCount += 1
                        if deltaCount > 256 {
                            exceeded = true
                            break
                        }
                        if selectAnim[removed] == nil { selectAnim[removed] = 1.0 }
                    }
                }
                if exceeded {
                    selectAnim.removeAll(keepingCapacity: true)
                }
            }
            prevSelectedSnapshot = selected
            prevSelectedCount = selected.count
            prevSelectedPrimary = primary
        }
        if !selectAnim.isEmpty {
            if !shouldAnimate {
                selectAnim.removeAll(keepingCapacity: true)
            } else {
                for key in Array(selectAnim.keys) {
                    let target: Float = selected.contains(key) ? 1.0 : 0.0
                    let cur = selectAnim[key] ?? 0.0
                    let next = cur + (target - cur) * selectAlpha
                    if abs(target - next) <= 0.01 {
                        selectAnim.removeValue(forKey: key)
                    } else {
                        selectAnim[key] = next
                        animating = true
                    }
                }
            }
        }

        if resizeSession == nil {
            if !shouldAnimate {
                animatedRects.removeAll(keepingCapacity: true)
                rectOverridesScratch.removeAll(keepingCapacity: true)
            } else if !animatedRects.isEmpty, zoomSession == nil, let layout {
                let morphAlpha = 1.0 - exp(-dt * 24.0)
                rectOverridesScratch.removeAll(keepingCapacity: true)
                for key in Array(animatedRects.keys) {
                    guard let cur = animatedRects[key], let targetRect = layout.rect(for: key) else {
                        animatedRects.removeValue(forKey: key)
                        continue
                    }
                    let tgt = SIMD4<Float>(targetRect.x, targetRect.y, targetRect.w, targetRect.h)
                    let delta = tgt - cur
                    let maxDiff = max(max(abs(delta.x), abs(delta.y)), max(abs(delta.z), abs(delta.w)))
                    if maxDiff <= 0.45 {
                        animatedRects.removeValue(forKey: key)
                    } else {
                        let next = cur + delta * morphAlpha
                        animatedRects[key] = next
                        rectOverridesScratch[key] = next
                        animating = true
                    }
                }
            } else {
                rectOverridesScratch.removeAll(keepingCapacity: true)
            }
        }

        if var zs = zoomSession, let st = appState {
            let vw = max(240.0, Float(bounds.width))
            let vh = Float(max(200.0, bounds.height))
            let logMin = logf(Float(max(1, zs.minCols)))
            let logMax = logf(Float(max(zs.minCols, zs.maxCols)))

            if let targetLog = zs.springTargetLogCols {
                if zs.lastMorphRungChangeTime <= 0.0 {
                    zs.lastMorphRungChangeTime = now
                }
                let finalCols = Self.nearestZoomRung(for: expf(min(logMax, max(logMin, targetLog))), in: zs.minCols...zs.maxCols)
                // Unified critically-damped log-space settle spring across ALL 4 sources
                // (pinch release, ⌘+scroll release, HUD slider release, and ⌘=/⌘-/⌘0/discrete wheel).
                let omega: Float = (zs.source == .animatedStep) ? 24.0 : 22.0
                let decay = expf(-omega * dt)
                let d0 = zs.renderedLogCols - targetLog
                let c2 = zs.logVelocity + omega * d0
                zs.renderedLogCols = min(logMax + 0.25, max(logMin - 0.25, targetLog + decay * (d0 + c2 * dt)))
                zs.logVelocity = decay * (zs.logVelocity - omega * c2 * dt)
                zs.targetLogCols = targetLog
                zs.rawTargetLogCols = targetLog

                updateZoomDisplayedRung(in: &zs, now: now, vw: vw, vh: vh, st: st, shouldAnimate: shouldAnimate)
                scheduleZoomRungPrebuild(in: &zs, st: st, priorityCols: [finalCols])

                let springSettled = abs(targetLog - zs.renderedLogCols) < 0.0005 && abs(zs.logVelocity) < 0.006
                let dissolveTimedOut = (zs.handoffFromCols != nil) && ((now - zs.handoffStart) > max(0.30, zs.handoffDuration + 0.15))
                let asyncBuildTimedOut = (now - zs.lastMorphRungChangeTime) > 0.75

                if springSettled {
                    zs.renderedLogCols = logf(Float(max(1, finalCols)))
                    zs.logVelocity = 0.0
                    if zs.displayedCols != finalCols {
                        if zs.handoffFromCols != nil && !dissolveTimedOut {
                            // Never hard-cut an in-flight dissolve to jump into `finalCols`; wait for
                            // the current 64–78 ms crossfade to complete cleanly first (0 async 500k luma pop).
                            zoomSession = zs
                            syncLiveZoomHudState(for: zs)
                            animating = true
                        } else if ensureZoomRungLayoutReadyIfSmallLibrary(in: &zs, cols: finalCols, vw: vw, st: st) {
                            triggerZoomRungSwitch(in: &zs, to: finalCols, now: now, vw: vw, vh: vh, st: st, shouldAnimate: shouldAnimate)
                            if zs.handoffFromCols != nil {
                                zoomSession = zs
                                syncLiveZoomHudState(for: zs)
                                animating = true
                            } else {
                                commitZoomSession(cols: finalCols, session: zs)
                            }
                        } else if zoomRungInFlightCols.contains(finalCols) && !asyncBuildTimedOut {
                            // Large library: wait for async rung build to land and cross-dissolve smoothly (0 teleport!)
                            zoomSession = zs
                            syncLiveZoomHudState(for: zs)
                            animating = true
                        } else {
                            commitZoomSession(cols: finalCols, session: zs)
                        }
                    } else if zs.handoffFromCols != nil && !dissolveTimedOut {
                        zoomSession = zs
                        syncLiveZoomHudState(for: zs)
                        animating = true
                    } else {
                        commitZoomSession(cols: finalCols, session: zs)
                    }
                } else {
                    zoomSession = zs
                    syncLiveZoomHudState(for: zs)
                    animating = true
                }
            } else {
                // Active continuous gesture tracking (`.pinch`, `.scrollWheel`, AND `.slider`):
                // smooth 120 Hz log-space tracking eliminates slider quantization stutter and dead zones.
                let prevLog = zs.renderedLogCols
                let kZoom = 1.0 - expf(-dt * 44.0)
                let nextLog = prevLog + (zs.targetLogCols - prevLog) * kZoom
                if abs(zs.targetLogCols - nextLog) <= 0.0004 {
                    zs.renderedLogCols = zs.targetLogCols
                    zs.logVelocity = 0.0
                } else {
                    let instVel = (nextLog - prevLog) / max(0.004, dt)
                    zs.logVelocity = zs.logVelocity * 0.5 + instVel * 0.5
                    zs.renderedLogCols = nextLog
                }
                updateZoomDisplayedRung(in: &zs, now: now, vw: vw, vh: vh, st: st, shouldAnimate: shouldAnimate)
                scheduleZoomRungPrebuild(in: &zs, st: st)
                zoomSession = zs
                syncLiveZoomHudState(for: zs)
                animating = true
            }
        }

        // W-3 fix: Smooth 85ms fade-out of card badges/captions during zoom (no frame-0 blackout!),
        // and smooth 130ms fade-in after settling. Resize still hides badges immediately.
        if resizeSession != nil {
            overlayChromeAlpha = 0.0
        } else if zoomSession != nil {
            if !shouldAnimate {
                overlayChromeAlpha = 0.0
            } else if overlayChromeAlpha > 0.004 {
                let kOut = 1.0 - exp(-dt * 28.0)
                let nextOv = overlayChromeAlpha * (1.0 - kOut)
                if nextOv <= 0.004 {
                    overlayChromeAlpha = 0.0
                } else {
                    overlayChromeAlpha = nextOv
                    animating = true
                }
            } else {
                overlayChromeAlpha = 0.0
            }
        } else if !shouldAnimate {
            overlayChromeAlpha = 1.0
        } else if overlayChromeAlpha < 0.996 {
            let kOv = 1.0 - exp(-dt * 18.0)
            let nextOv = overlayChromeAlpha + (1.0 - overlayChromeAlpha) * kOv
            if nextOv >= 0.996 {
                overlayChromeAlpha = 1.0
            } else {
                overlayChromeAlpha = nextOv
                animating = true
            }
        } else {
            overlayChromeAlpha = 1.0
        }

        let timeSinceScroll = now - lastScrollTime
        if timeSinceScroll < 0.08 {
            animating = true
        } else if scrollVelocity > 0.0 {
            scrollVelocity = 0.0
            scrollSignedVelocity = 0.0
        }

        let activeNow = (resizeSession != nil) || (zoomSession != nil) || (scrollVelocity > 80.0) || (timeSinceScroll < 0.08)
        notifyInteractionActivity(activeNow)

        return animating
    }
}
