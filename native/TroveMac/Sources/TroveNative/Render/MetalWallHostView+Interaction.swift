import AppKit
import CTroveFFI
import Foundation
import UniformTypeIdentifiers

// MARK: - Input, Selection, Keyboard, Drag & Drop, Context Menu & QuickLook

extension MetalWallHostView {
    func handleMagnify(_ event: NSEvent) {
        if event.phase == .began || event.phase == .changed {
            suspendWallHoverStreams(fadeOutAudio: false)
        }
        simulateLiveMagnify(
            delta: Float(event.magnification),
            windowPoint: event.locationInWindow,
            phase: event.phase
        )
    }

    func simulateLiveMagnify(delta: Float, windowPoint: CGPoint, phase: NSEvent.Phase) {
        guard let st = appState, st.layoutMode != .list, activeLayout != nil else { return }
        if phase == .mayBegin { return }
        if (phase == .ended || phase == .cancelled) && zoomSession == nil { return }

        modifierScrollZoomSettleWork?.cancel()
        modifierScrollZoomSettleWork = nil

        if phase == .began || zoomSession == nil {
            if let s = startOrReuseZoomSession(source: .pinch, atWindowPoint: windowPoint) {
                zoomSession = s
            } else {
                return
            }
        }

        guard var session = zoomSession else { return }
        let shouldAnimate = st.displayOptions.enableAnimations && !cachedReduceMotion
        let now = CACurrentMediaTime()
        let range = session.minCols...session.maxCols
        let logMin = logf(Float(max(1, session.minCols)))
        let logMax = logf(Float(max(session.minCols, session.maxCols)))

        session.source = .pinch
        session.springTargetLogCols = nil

        // Perceptually uniform symmetric log-space pinch (`u = ln(cols)`, positive magnification => smaller u / zoom in).
        let clampedDelta = min(0.35, max(-0.35, delta))
        if phase != .ended && phase != .cancelled {
            session.rawTargetLogCols = min(logMax + 0.85, max(logMin - 0.85, session.rawTargetLogCols - clampedDelta))
            let mapped = shouldAnimate
                ? Self.rubberBandLog(session.rawTargetLogCols, min: logMin, max: logMax)
                : min(logMax, max(logMin, session.rawTargetLogCols))
            if session.lastInputTime > 0.0 {
                let idt = Float(now - session.lastInputTime)
                if idt > 0.001 && idt < 0.060 {
                    let instLogVel = (mapped - session.lastInputLogCols) / idt
                    session.gestureLogVelEMA = session.gestureLogVelEMA * 0.65 + instLogVel * 0.35
                } else if idt >= 0.060 {
                    session.gestureLogVelEMA = 0.0
                }
            }
            session.targetLogCols = mapped
            session.lastInputLogCols = mapped
            session.lastInputTime = now
        }

        if !shouldAnimate {
            let clampedLog = min(logMax, max(logMin, session.targetLogCols))
            session.rawTargetLogCols = clampedLog
            session.targetLogCols = clampedLog
            session.renderedLogCols = clampedLog
            session.logVelocity = 0.0
            let snapImmediate = Self.nearestZoomRung(for: expf(clampedLog), in: range)
            if session.layoutsByCols[snapImmediate] != nil {
                session.displayedCols = snapImmediate
            }
            session.handoffFromCols = nil
            session.handoffReverseTopAlpha = nil
            clearZoomResiduals()
            session.residualsActive = false
        }

        let vw = max(240.0, Float(bounds.width))
        let gx = Float(st.displayOptions.gapX)
        let clampedColsEst = min(session.maxCols, max(session.minCols, Int(expf(min(logMax, max(logMin, session.targetLogCols))).rounded())))
        liveCardWidth = Self.cardWidthForExactCols(clampedColsEst, vw: vw, gx: gx)

        if phase == .ended || phase == .cancelled {
            let pauseSinceLast = now - session.lastInputTime
            let releaseVel: Float = (pauseSinceLast > 0.060) ? 0.0 : session.gestureLogVelEMA
            // WYSIWYG Release (Zero Surprise Reflow & Zero Inertial Overshoot):
            // Never launch extra column reflows or snap backward after lifting fingers — stay on `displayedCols`
            // inside its symmetric basin, or cleanly finish 1 lagged rung if fast pinch already crossed past it.
            let snapCols: Int = shouldAnimate
                ? Self.resolveReleaseSnapCols(for: session)
                : Self.nearestZoomRung(for: expf(min(logMax, max(logMin, session.targetLogCols))), in: range)
            let snapLog = logf(Float(max(1, snapCols)))
            if !shouldAnimate
                || (abs(snapLog - session.renderedLogCols) < 0.0005
                    && session.displayedCols == snapCols
                    && session.handoffFromCols == nil)
            {
                commitZoomSession(cols: snapCols, session: session)
                requestRender()
                return
            }
            session.rawTargetLogCols = snapLog
            session.targetLogCols = snapLog
            session.springTargetLogCols = snapLog
            session.lastMorphRungChangeTime = 0.0
            session.logVelocity = Self.clampedZoomReleaseVelocity(
                rawVel: releaseVel,
                renderedLogCols: session.renderedLogCols,
                snapLog: snapLog
            )
            scheduleZoomRungPrebuild(in: &session, st: st, priorityCols: [snapCols])
            zoomSession = session
            syncLiveZoomHudState(for: session)
            requestRender()
            return
        }

        scheduleZoomRungPrebuild(in: &session, st: st)
        zoomSession = session
        syncLiveZoomHudState(for: session)
        requestRender()
    }

    /// Intercepts `⌘/⌥ + ScrollWheel` for cursor-anchored log-space zoom (precise trackpad & discrete mouse wheel).
    func handleModifierScrollZoom(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard mods.contains(.command) || mods.contains(.option) else { return false }
        guard let st = appState, st.layoutMode != .list, activeLayout != nil else { return false }

        // Swallow trackpad inertial momentum tail while modifier is held so it neither scrolls vertically nor runs away.
        if event.momentumPhase != [] {
            return true
        }

        let dy = Float(event.scrollingDeltaY)
        if abs(dy) < 0.001 && event.phase != .ended && event.phase != .cancelled {
            return true
        }

        suspendWallHoverStreams(fadeOutAudio: false)
        modifierScrollZoomSettleWork?.cancel()
        modifierScrollZoomSettleWork = nil

        let shouldAnimate = st.displayOptions.enableAnimations && !cachedReduceMotion
        let winPt = event.locationInWindow

        if !event.hasPreciseScrollingDeltas {
            // Discrete mouse wheel: step one column rung per click anchored at pointer.
            guard abs(dy) >= 0.01 else { return true }
            let deltaSteps = dy > 0 ? -1 : 1
            stepZoomColumns(deltaSteps, atWindowPoint: winPt)
            return true
        }

        // High-precision trackpad scroll with ⌘/⌥: continuous log-space anchored zoom + 150ms settle spring.
        if event.phase == .began || zoomSession == nil {
            guard let s = startOrReuseZoomSession(source: .scrollWheel, atWindowPoint: winPt) else {
                return true
            }
            zoomSession = s
        }
        guard var session = zoomSession else { return true }
        let now = CACurrentMediaTime()
        let range = session.minCols...session.maxCols
        let logMin = logf(Float(max(1, session.minCols)))
        let logMax = logf(Float(max(session.minCols, session.maxCols)))

        session.source = .scrollWheel
        session.springTargetLogCols = nil

        if event.phase != .ended && event.phase != .cancelled {
            let deltaLog = min(0.25, max(-0.25, dy * 0.0055))
            session.rawTargetLogCols = min(logMax + 0.85, max(logMin - 0.85, session.rawTargetLogCols - deltaLog))
            let mapped = shouldAnimate
                ? Self.rubberBandLog(session.rawTargetLogCols, min: logMin, max: logMax)
                : min(logMax, max(logMin, session.rawTargetLogCols))
            session.targetLogCols = mapped
            session.lastInputLogCols = mapped
            session.lastInputTime = now
        }

        if !shouldAnimate {
            let clampedLog = min(logMax, max(logMin, session.targetLogCols))
            session.rawTargetLogCols = clampedLog
            session.targetLogCols = clampedLog
            session.renderedLogCols = clampedLog
            session.logVelocity = 0.0
            let snapCols = Self.nearestZoomRung(for: expf(clampedLog), in: range)
            if event.phase == .ended || event.phase == .cancelled {
                commitZoomSession(cols: snapCols, session: session)
                requestRender()
                return true
            }
            if session.layoutsByCols[snapCols] != nil {
                session.displayedCols = snapCols
            }
            clearZoomResiduals()
            session.residualsActive = false
        }

        let vw = max(240.0, Float(bounds.width))
        let gx = Float(st.displayOptions.gapX)
        let clampedColsEst = min(session.maxCols, max(session.minCols, Int(expf(min(logMax, max(logMin, session.targetLogCols))).rounded())))
        liveCardWidth = Self.cardWidthForExactCols(clampedColsEst, vw: vw, gx: gx)

        if event.phase == .ended || event.phase == .cancelled {
            let snapCols = Self.resolveReleaseSnapCols(for: session)
            let snapLog = logf(Float(max(1, snapCols)))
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
            syncLiveZoomHudState(for: session)
            requestRender()
            return true
        }

        scheduleZoomRungPrebuild(in: &session, st: st)
        zoomSession = session
        syncLiveZoomHudState(for: session)
        requestRender()

        let wi = DispatchWorkItem { [weak self] in
            guard let self, let st = self.appState, var zs = self.zoomSession, zs.source == .scrollWheel else { return }
            let snapCols = Self.resolveReleaseSnapCols(for: zs)
            let animate = st.displayOptions.enableAnimations && !self.cachedReduceMotion
            if !animate {
                self.commitZoomSession(cols: snapCols, session: zs)
                self.requestRender()
                return
            }
            let snapLog = logf(Float(max(1, snapCols)))
            zs.rawTargetLogCols = snapLog
            zs.targetLogCols = snapLog
            zs.springTargetLogCols = snapLog
            zs.logVelocity = Self.clampedZoomReleaseVelocity(
                rawVel: zs.logVelocity,
                renderedLogCols: zs.renderedLogCols,
                snapLog: snapLog
            )
            zs.lastMorphRungChangeTime = 0.0
            self.scheduleZoomRungPrebuild(in: &zs, st: st, priorityCols: [snapCols])
            self.zoomSession = zs
            self.syncLiveZoomHudState(for: zs)
            self.requestRender()
        }
        modifierScrollZoomSettleWork = wi
        // Trackpad gestures deliver explicit `.ended`; use a generous 400 ms safety fallback so brief
        // mid-gesture pauses (180–350 ms) never prematurely snap back and fight resumed scrolling.
        let settleDelay: TimeInterval = (event.phase != []) ? 0.40 : 0.24
        DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay, execute: wi)
        return true
    }

    func handleMouseMoved(_ event: NSEvent, in doc: NSView) {
        if appState?.privacyVault.isPrivacyShieldActive == true {
            suspendWallHoverStreams(fadeOutAudio: false)
            return
        }
        guard isWallHoverEligible else {
            suspendWallHoverStreams(fadeOutAudio: false)
            return
        }
        let pt = doc.convert(event.locationInWindow, from: nil)
        guard let lay = activeLayout, let st = appState else { return }

        let secHit = lay.section(at: pt.y)?.key
        var needRender = updateHoveredSection(secHit)

        let card = secHit == nil ? lay.hitTestCard(x: Float(pt.x), y: pt.y) : nil
        let hit = card?.rect.item_idx
        if hit != hoveredIdx {
            hoveredIdx = hit
            needRender = true
        }

        let optionHeld = event.modifierFlags.contains(.option)

        if let hit, let rect = card?.rect, let lib = st.libHandle {
            if rect.media_kind == MediaKind.video.rawValue {
                // Entering/scrubbing a video card: yield audio hover & animated hover.
                AudioHoverPreviewController.shared.cancelHover(fadeOut: true)
                if hoveredAnimItemIdx != nil {
                    hoveredAnimItemIdx = nil
                    skimCache?.stopAnimatedImageHover()
                    needRender = true
                }
                let skimEnabled = st.displayOptions.enableVideoSkimming
                if skimEnabled || enableHoverLivePlayback {
                    let prog = max(0.02, min(0.98, Float(pt.x - CGFloat(rect.x)) / max(1.0, rect.w)))
                    if hoveredSkim?.itemIdx != hit || abs((hoveredSkim?.progress ?? -1) - prog) >= 0.012 {
                        hoveredSkim = (hit, prog)
                        needRender = true
                    }
                    if enableHoverLivePlayback, let iid = fastItemId(for: hit, lib: lib) {
                        skimCache?.noteVideoHover(itemId: iid, originalPathProvider: { lib.originalPath(itemIdx: hit) })
                        skimCache?.updateHoverAudioPolicy(
                            lensAudioEnabled: st.videoLensState.hoverAudioEnabled,
                            optionKeyDown: optionHeld,
                            volume: st.displayOptions.audioHoverVolume,
                            canPlay: isWallHoverEligible && !isInteractionActive
                        )
                    }
                } else if hoveredSkim != nil {
                    hoveredSkim = nil
                    skimCache?.stopLiveVideoHover()
                    needRender = true
                }
            } else if rect.media_kind == MediaKind.audio.rawValue || rect.cardGrammar == .audioWaveform {
                // Entering/scrubbing an audio card: stop video/anim hover and feed AudioHoverPreviewController.
                if hoveredSkim != nil {
                    hoveredSkim = nil
                    skimCache?.stopLiveVideoHover()
                    needRender = true
                }
                if hoveredAnimItemIdx != nil {
                    hoveredAnimItemIdx = nil
                    skimCache?.stopAnimatedImageHover()
                    needRender = true
                }
                if rect.w >= 56.0, let iid = fastItemId(for: hit, lib: lib) {
                    let isSeamlessLoop = (rect.media_flags & TroveMediaFlags.tileable) != 0
                    AudioHoverPreviewController.shared.handleHover(
                        itemIdx: Int(hit),
                        itemId: iid,
                        pointerX: pt.x,
                        cardMinX: CGFloat(rect.x),
                        cardWidth: CGFloat(rect.w),
                        durationHint: Double(rect.duration),
                        isSeamlessLoop: isSeamlessLoop,
                        optionKeyDown: optionHeld,
                        options: st.displayOptions,
                        pathProvider: { lib.originalPath(itemIdx: hit) }
                    )
                } else {
                    AudioHoverPreviewController.shared.cancelHover(fadeOut: true)
                }
            } else {
                // Non-video, non-audio card: stop video skim & audio hover; check confirmed animated image (P0-2 fix!).
                AudioHoverPreviewController.shared.cancelHover(fadeOut: true)
                if hoveredSkim != nil {
                    hoveredSkim = nil
                    skimCache?.stopLiveVideoHover()
                    needRender = true
                }
                let isConfirmedAnimated = ((rect.media_flags & TroveMediaFlags.animated) != 0)
                    || ((rect.flags & 2) != 0 && (rect.ext_code == 0 || animatedProbeCache[hit] == true))
                if enableHoverLivePlayback,
                   isConfirmedAnimated,
                   rect.w >= 56.0,
                   let iid = fastItemId(for: hit, lib: lib)
                {
                    if hoveredAnimItemIdx != hit {
                        hoveredAnimItemIdx = hit
                        skimCache?.noteAnimatedImageHover(itemId: iid, originalPathProvider: { lib.originalPath(itemIdx: hit) })
                        needRender = true
                    }
                } else if hoveredAnimItemIdx != nil {
                    hoveredAnimItemIdx = nil
                    skimCache?.stopAnimatedImageHover()
                    needRender = true
                }
            }
        } else {
            AudioHoverPreviewController.shared.cancelHover(fadeOut: true)
            if hoveredSkim != nil {
                hoveredSkim = nil
                skimCache?.stopLiveVideoHover()
                needRender = true
            }
            if hoveredAnimItemIdx != nil {
                hoveredAnimItemIdx = nil
                skimCache?.stopAnimatedImageHover()
                needRender = true
            }
        }

        if needRender {
            requestRender()
        }
    }

    func handleFlagsChanged(_ event: NSEvent) {
        if appState?.privacyVault.isPrivacyShieldActive == true {
            suspendWallHoverStreams(fadeOutAudio: false)
            return
        }
        guard isWallHoverEligible,
              let st = appState,
              let lay = activeLayout,
              let hit = hoveredIdx,
              let win = window,
              let lib = st.libHandle
        else { return }
        let docPt = documentView.convert(win.mouseLocationOutsideOfEventStream, from: nil)
        guard let rect = lay.hitTestCard(x: Float(docPt.x), y: docPt.y)?.rect, rect.item_idx == hit else { return }

        // W7: Suppress Option-gated hover audio while solo Option X-Ray is active so holding ⌥ to inspect cards never blasts audio unexpectedly.
        let rawOptionHeld = event.modifierFlags.contains(.option)
        let optionHeld = rawOptionHeld && !isOptionXRayActive
        if rect.media_kind == MediaKind.video.rawValue {
            skimCache?.updateHoverAudioPolicy(
                lensAudioEnabled: st.videoLensState.hoverAudioEnabled,
                optionKeyDown: optionHeld,
                volume: st.displayOptions.audioHoverVolume,
                canPlay: isWallHoverEligible && !isInteractionActive
            )
            requestRender()
        } else if (rect.media_kind == MediaKind.audio.rawValue || rect.cardGrammar == .audioWaveform),
                  let iid = fastItemId(for: hit, lib: lib)
        {
            let isSeamlessLoop = (rect.media_flags & TroveMediaFlags.tileable) != 0
            AudioHoverPreviewController.shared.handleHover(
                itemIdx: Int(hit),
                itemId: iid,
                pointerX: docPt.x,
                cardMinX: CGFloat(rect.x),
                cardWidth: CGFloat(rect.w),
                durationHint: Double(rect.duration),
                isSeamlessLoop: isSeamlessLoop,
                optionKeyDown: optionHeld,
                options: st.displayOptions,
                pathProvider: { lib.originalPath(itemIdx: hit) }
            )
            requestRender()
        }
    }

    func handleMouseExited() {
        var needRender = updateHoveredSection(nil)
        if hoveredIdx != nil || hoveredSkim != nil || hoveredAnimItemIdx != nil || AudioHoverPreviewController.shared.visualState != nil {
            hoveredIdx = nil
            suspendWallHoverStreams(fadeOutAudio: true)
            needRender = true
        }
        if needRender {
            requestRender()
        }
    }

    func handleMouseDown(_ event: NSEvent, in doc: NSView) {
        itemPress = nil
        let pt = doc.convert(event.locationInWindow, from: nil)
        guard let st = appState, let lay = activeLayout else { return }

        if let sec = lay.section(at: pt.y) {
            st.toggleGroupCollapse(sec.key)
            return
        }

        let hit = lay.hitTestItem(x: Float(pt.x), y: pt.y)
        let mods = event.modifierFlags
        let cmdOrShift = mods.contains(.command) || mods.contains(.shift)

        if let idx = hit {
            if st.painterSourceItemIdx != nil {
                st.applyPainter(to: idx)
                requestRender()
                return
            }
            marqueeStartContentPoint = nil
            marqueeCurrentContentRect = nil
            // Pressing a selected card can start a drag. Only commit a collapse or
            // Command-toggle on release if the press never became a drag.
            let deferClick = event.clickCount == 1 && st.selectedItemIndices.contains(idx)
                && (st.selectedItemIndices.count > 1 || mods.contains(.command))
            if !deferClick {
                st.handleItemClick(itemIdx: idx, command: mods.contains(.command), shift: mods.contains(.shift))
            }
            itemPress = ItemPress(
                origin: pt, index: idx, selectionVersion: st.selectionState.selectionVersion,
                deferredClick: deferClick ? mods : nil
            )
            if event.clickCount == 2 {
                suspendWallHoverStreams(fadeOutAudio: false)
                st.performAssetOpenTrigger(.doubleClick, targetItemIdx: idx, quickLookOwner: self)
            }
        } else {
            suspendWallHoverStreams(fadeOutAudio: false)
            marqueeStartContentPoint = pt
            marqueeCurrentContentRect = CGRect(origin: pt, size: .zero)
            marqueePreSelection = cmdOrShift ? st.selectedItemIndices : []
            marqueeLastAppliedSelection = marqueePreSelection
            marqueeLastAppliedPrimary = cmdOrShift ? st.primarySelectedIndex : nil
            if !cmdOrShift {
                st.clearSelection()
            }
        }
        requestRender()
    }

    func handleMouseDragged(_ event: NSEvent, in doc: NSView) {
        let pt = doc.convert(event.locationInWindow, from: nil)

        if let mStart = marqueeStartContentPoint, let st = appState, let lay = activeLayout {
            doc.autoscroll(with: event)
            let clampedX = max(0, min(doc.bounds.width, pt.x))
            let clampedY = max(0, min(doc.bounds.height, pt.y))
            let rect = CGRect(
                x: min(mStart.x, clampedX),
                y: min(mStart.y, clampedY),
                width: abs(clampedX - mStart.x),
                height: abs(clampedY - mStart.y)
            )
            marqueeCurrentContentRect = rect
            let hits = lay.itemsIntersecting(rect: rect)
            var nextSel = marqueePreSelection
            if event.modifierFlags.contains(.command) {
                for idx in hits {
                    if marqueePreSelection.contains(idx) {
                        nextSel.remove(idx)
                    } else {
                        nextSel.insert(idx)
                    }
                }
            } else {
                nextSel.formUnion(hits)
            }
            let nextPrimary = hits.last ?? nextSel.first
            if nextSel != marqueeLastAppliedSelection || nextPrimary != marqueeLastAppliedPrimary {
                marqueeLastAppliedSelection = nextSel
                marqueeLastAppliedPrimary = nextPrimary
                st.setSelection(nextSel, primary: nextPrimary)
            }
            requestRender()
            return
        }

        let items = takeDragItems(at: pt)
        guard !items.isEmpty else { return }
        let session = doc.beginDraggingSession(with: items, event: event, source: self)
        session.draggingFormation = .pile
    }

    func takeDragItems(at pt: NSPoint) -> [NSDraggingItem] {
        guard let press = itemPress, hypot(pt.x - press.origin.x, pt.y - press.origin.y) > 6 else { return [] }
        itemPress = nil
        guard let st = appState, let lib = st.libHandle,
              st.selectionState.selectionVersion == press.selectionVersion,
              !st.privacyVault.isPrivacyShieldActive, st.selectedItemIndices.contains(press.index) else { return [] }
        suspendWallHoverStreams(fadeOutAudio: false)

        var indices = [press.index]
        indices.reserveCapacity(st.selectedItemIndices.count)
        for idx in st.orderedSelectedIndices() where idx != press.index {
            indices.append(idx)
        }

        batchDrag = nil
        if indices.count > AssetBatchDrag.individualLimit {
            guard let batch = AssetBatchDrag(indices: indices, in: st) else { return [] }
            batchDrag = batch
            let preview = fastItemId(for: press.index, lib: lib).flatMap { id in
                let path = lib.thumbPath(itemIdx: press.index) ?? lib.originalPath(itemIdx: press.index)
                return AsyncThumbnailCache.shared.cachedImage(itemId: id, path: path, maxPixel: 128)
                    ?? AsyncThumbnailCache.shared.cachedImage(itemId: id, path: path, maxPixel: 256)
            }
            return [batch.draggingItem(at: pt, preview: preview)]
        }

        let maxPreviewStack = 3
        var extIconCache: [String: NSImage] = [:]
        let fallbackImageIcon = NSWorkspace.shared.icon(for: .image)
        let baseFrame = NSRect(x: pt.x - 28, y: pt.y - 28, width: 56, height: 56)
        var items: [NSDraggingItem] = []
        items.reserveCapacity(indices.count)

        for (i, idx) in indices.enumerated() {
            let pbItem = NSPasteboardItem()
            let itemId = fastItemId(for: idx, lib: lib)
            if let itemId {
                pbItem.setString(itemId, forType: TroveDragPasteboardType.itemId)
            }

            let rawOrig = lib.originalPath(itemIdx: idx)
            let rawThumb = lib.thumbPath(itemIdx: idx)
            let previewPath = rawThumb ?? rawOrig
            let resolvedPathForIcon = [rawOrig, rawThumb].compactMap { $0 }.first {
                !$0.isEmpty && !ApplePhotosURI.isApplePhotosPath($0)
            }
            if let path = resolvedPathForIcon {
                pbItem.setString(URL(fileURLWithPath: path).absoluteString, forType: .fileURL)
            } else if itemId == nil {
                continue
            }

            let dItem = NSDraggingItem(pasteboardWriter: pbItem)
            if i < maxPreviewStack {
                var dragImg: NSImage? = nil
                if i == 0,
                   appState?.primarySelectedIndex == idx,
                   let inspImg = appState?.inspector.selectedImage,
                   itemId == nil || (appState?.inspector.selectedDetail?["id"] as? String) == itemId
                {
                    dragImg = inspImg
                } else if let itemId {
                    dragImg = AsyncThumbnailCache.shared.cachedImage(itemId: itemId, path: previewPath, maxPixel: 128)
                        ?? AsyncThumbnailCache.shared.cachedImage(itemId: itemId, path: previewPath, maxPixel: 256)
                        ?? AsyncThumbnailCache.shared.cachedImage(itemId: itemId, path: previewPath, maxPixel: 512)
                }
                if dragImg == nil {
                    let ext = resolvedPathForIcon.map { URL(fileURLWithPath: $0).pathExtension.lowercased() } ?? ""
                    if !ext.isEmpty {
                        if let cached = extIconCache[ext] {
                            dragImg = cached
                        } else {
                            let icon = UTType(filenameExtension: ext).map { NSWorkspace.shared.icon(for: $0) } ?? fallbackImageIcon
                            extIconCache[ext] = icon
                            dragImg = icon
                        }
                    } else {
                        dragImg = fallbackImageIcon
                    }
                }
                let frame = NSRect(
                    x: pt.x - 28 + CGFloat(i * 4),
                    y: pt.y - 28 + CGFloat(i * 4),
                    width: 56,
                    height: 56
                )
                dItem.setDraggingFrame(frame, contents: dragImg)
            } else {
                dItem.setDraggingFrame(baseFrame, contents: nil)
            }
            items.append(dItem)
        }
        return items
    }

    func handleMouseUp(_ event: NSEvent, in doc: NSView) {
        if marqueeStartContentPoint != nil {
            marqueeStartContentPoint = nil
            marqueeCurrentContentRect = nil
            marqueePreSelection.removeAll()
            marqueeLastAppliedSelection.removeAll(keepingCapacity: true)
            marqueeLastAppliedPrimary = nil
            requestRender()
        }
        guard let press = itemPress else { return }
        itemPress = nil
        guard let mods = press.deferredClick, let st = appState,
              st.selectionState.selectionVersion == press.selectionVersion else { return }
        st.handleItemClick(itemIdx: press.index, command: mods.contains(.command), shift: mods.contains(.shift))
    }

    @discardableResult
    private func selectRightClickedItemIfNeeded(for event: NSEvent, in doc: NSView) -> UInt32? {
        let pt = doc.convert(event.locationInWindow, from: nil)
        let hit = activeLayout?.hitTestItem(x: Float(pt.x), y: pt.y)
        if let hit,
           let st = appState,
           !st.selectedItemIndices.contains(hit) {
            st.handleItemClick(itemIdx: hit, command: false, shift: false)
            requestRender()
        }
        return hit
    }

    func handleRightMouseDown(_ event: NSEvent, in doc: NSView) {
        suspendWallHoverStreams(fadeOutAudio: false)
        selectRightClickedItemIfNeeded(for: event, in: doc)
    }

    func buildContextMenu(for event: NSEvent, in doc: NSView) -> NSMenu? {
        guard let st = appState else { return nil }
        let hit = selectRightClickedItemIfNeeded(for: event, in: doc)
        guard !st.selectedItemIndices.isEmpty else {
            guard hit == nil, st.libHandle != nil, st.isWritable, ClipboardService.canPaste() else {
                return nil
            }
            let emptyMenu = NSMenu()
            emptyMenu.autoenablesItems = false
            let pasteItem = emptyMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.paste_import", fallback: "粘贴导入素材"),
                action: #selector(ctxPasteAssets),
                keyEquivalent: "v"
            )
            pasteItem.keyEquivalentModifierMask = .command
            pasteItem.target = self
            pasteItem.isEnabled = true
            return emptyMenu
        }

        let menu = NSMenu()
        menu.autoenablesItems = false
        let count = st.selectedItemIndices.count
        let writable = st.isWritable
        let readOnlyTip = st.readOnlyReasonMessage

        if count == 1, let primary = st.primarySelectedIndex {
            let openItem = menu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.open_lightbox", fallback: "查看大图"),
                action: #selector(ctxOpenLightbox),
                keyEquivalent: ""
            )
            openItem.target = self
            openItem.representedObject = NSNumber(value: primary)

            let isVideoCard: Bool = {
                if activeLayout?.rectV4(for: primary)?.media_kind == MediaKind.video.rawValue {
                    return true
                }
                if let ext = st.libHandle?.itemBrief(itemIdx: primary)?.ext {
                    return AssetTaxonomy.videoExts.contains(AssetTaxonomy.normalizeExt(ext))
                }
                return false
            }()
            if isVideoCard {
                let peekItem = menu.addItem(
                    withTitle: TroveL10n.t("video.peek.context_menu", fallback: "全片 16 帧速览"),
                    action: #selector(ctxOpenVideoContactPeek(_:)),
                    keyEquivalent: ""
                )
                peekItem.target = self
                peekItem.representedObject = NSNumber(value: primary)
            }
        }
        if count >= 2 {
            let cmpItem = menu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.compare", fallback: "双图对比"),
                action: #selector(ctxOpenCompare),
                keyEquivalent: ""
            )
            cmpItem.target = self
            let srvItem = menu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.survey", fallback: "集中审视"),
                action: #selector(ctxOpenSurvey),
                keyEquivalent: ""
            )
            srvItem.target = self
            let stkItem = menu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.create_stack", fallback: "创建叠放组"),
                action: #selector(ctxCreateStack),
                keyEquivalent: ""
            )
            stkItem.target = self
            stkItem.isEnabled = writable
            if !writable { stkItem.toolTip = readOnlyTip }
        }

        let shelfItem = menu.addItem(
            withTitle: TroveL10n.t("canvas.ctx.toggle_shelf", fallback: "加入或移出暂存架"),
            action: #selector(ctxToggleShelf),
            keyEquivalent: ""
        )
        shelfItem.target = self

        let boards = st.extendedMeta.doc.moodboards
        if boards.count > 1 {
            let moodMenu = NSMenu()
            moodMenu.autoenablesItems = false
            for b in boards {
                let title = b.id == st.activeMoodboardId
                    ? TroveL10n.f("canvas.ctx.moodboard_current", fallback: "%@（当前）", b.name)
                    : b.name
                let mi = moodMenu.addItem(withTitle: title, action: #selector(ctxAddToMoodboard(_:)), keyEquivalent: "")
                mi.target = self
                mi.representedObject = b.id
                mi.isEnabled = writable
                if !writable { mi.toolTip = readOnlyTip }
            }
            let moodParent = menu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.add_to_moodboard", fallback: "加入情绪板"),
                action: nil,
                keyEquivalent: ""
            )
            moodParent.submenu = moodMenu
            moodParent.isEnabled = writable
            if !writable { moodParent.toolTip = readOnlyTip }
        } else {
            let moodItem = menu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.add_to_moodboard", fallback: "加入情绪板"),
                action: #selector(ctxAddToMoodboard(_:)),
                keyEquivalent: ""
            )
            moodItem.target = self
            moodItem.representedObject = st.activeMoodboardId ?? boards.first?.id
            moodItem.isEnabled = writable
            if !writable { moodItem.toolTip = readOnlyTip }
        }

        let trailItem = menu.addItem(
            withTitle: TroveL10n.t("canvas.ctx.add_to_trail", fallback: "加入当前探索轨迹"),
            action: #selector(ctxAddToVisualTrail),
            keyEquivalent: ""
        )
        trailItem.target = self
        trailItem.isEnabled = writable
        if !writable { trailItem.toolTip = readOnlyTip }

        let qlItem = menu.addItem(
            withTitle: TroveL10n.t("canvas.ctx.quick_look", fallback: "快速查看"),
            action: #selector(ctxQuickLook),
            keyEquivalent: ""
        )
        qlItem.target = self

        let openExt = menu.addItem(
            withTitle: TroveL10n.t("canvas.ctx.open_external", fallback: "用默认应用打开"),
            action: #selector(ctxOpenExternal),
            keyEquivalent: ""
        )
        openExt.target = self

        let revealItem = menu.addItem(
            withTitle: TroveL10n.t("canvas.ctx.reveal_finder", fallback: "在 Finder 中显示"),
            action: #selector(ctxRevealFinder),
            keyEquivalent: ""
        )
        revealItem.target = self

        let copyAssetsItem = menu.addItem(
            withTitle: TroveL10n.t("canvas.ctx.copy_assets", fallback: "复制素材"),
            action: #selector(ctxCopyAssets),
            keyEquivalent: "c"
        )
        copyAssetsItem.keyEquivalentModifierMask = .command
        copyAssetsItem.target = self

        let copyItem = menu.addItem(
            withTitle: TroveL10n.t("canvas.ctx.copy_paths", fallback: "复制文件路径"),
            action: #selector(ctxCopyPaths),
            keyEquivalent: "c"
        )
        copyItem.keyEquivalentModifierMask = [.command, .option]
        copyItem.target = self

        if count == 1, let primary = st.primarySelectedIndex {
            menu.addItem(.separator())

            // W8: Consolidated "Explore Visually" submenu surfacing Trove's Color-OT, Visual Similar, Image+Text, Visual Recipe & Radar engines
            let exploreMenu = NSMenu()
            exploreMenu.autoenablesItems = false
            let simCol = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.find_color_similar", fallback: "查找相近色调"),
                action: #selector(ctxFindColorSimilar),
                keyEquivalent: ""
            )
            simCol.target = self
            simCol.representedObject = NSNumber(value: primary)

            let simVis = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.find_visual_similar", fallback: "查找相似画面"),
                action: #selector(ctxFindVisualSimilar),
                keyEquivalent: ""
            )
            simVis.target = self
            simVis.representedObject = NSNumber(value: primary)

            let imgText = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.image_plus_text", fallback: "以图加词语义搜图…"),
                action: #selector(ctxStartImagePlusText(_:)),
                keyEquivalent: ""
            )
            imgText.target = self
            imgText.representedObject = NSNumber(value: primary)

            let radarItem = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.visual_radar", fallback: "多维视觉雷达搜图"),
                action: #selector(ctxVisualRadarSimilar(_:)),
                keyEquivalent: ""
            )
            radarItem.target = self
            radarItem.representedObject = NSNumber(value: primary)

            exploreMenu.addItem(.separator())

            let recipePos = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.recipe_add_pos", fallback: "+ 加入视觉配方（正向参考）"),
                action: #selector(ctxAddVisualRecipePos(_:)),
                keyEquivalent: ""
            )
            recipePos.target = self
            recipePos.representedObject = NSNumber(value: primary)

            let recipeNeg = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.recipe_add_neg", fallback: "− 加入视觉配方（负向排除）"),
                action: #selector(ctxAddVisualRecipeNeg(_:)),
                keyEquivalent: ""
            )
            recipeNeg.target = self
            recipeNeg.representedObject = NSNumber(value: primary)

            let exploreParent = menu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.explore_visually", fallback: "以图探索"),
                action: nil,
                keyEquivalent: ""
            )
            exploreParent.submenu = exploreMenu

            let paintSrc = menu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.set_painter_source", fallback: "设为格式刷源"),
                action: #selector(ctxStartPainter),
                keyEquivalent: ""
            )
            paintSrc.target = self
            paintSrc.representedObject = NSNumber(value: primary)
            paintSrc.isEnabled = writable || st.painterSourceItemIdx == primary
            if !paintSrc.isEnabled { paintSrc.toolTip = readOnlyTip }
        } else if count >= 2 {
            menu.addItem(.separator())
            let exploreMenu = NSMenu()
            exploreMenu.autoenablesItems = false
            let batchPos = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.recipe_batch_pos", fallback: "+ 将选中项加入视觉配方"),
                action: #selector(ctxAddSelectedToVisualRecipePos),
                keyEquivalent: ""
            )
            batchPos.target = self
            let batchNeg = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.recipe_batch_neg", fallback: "− 将选中项排除出视觉配方"),
                action: #selector(ctxAddSelectedToVisualRecipeNeg),
                keyEquivalent: ""
            )
            batchNeg.target = self
            let exploreParent = menu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.explore_visually", fallback: "以图探索"),
                action: nil,
                keyEquivalent: ""
            )
            exploreParent.submenu = exploreMenu
        }

        menu.addItem(.separator())

        let triMenu = NSMenu()
        triMenu.autoenablesItems = false
        let pickMi = triMenu.addItem(
            withTitle: TroveL10n.t("canvas.ctx.triage_pick", fallback: "精选"),
            action: #selector(ctxTriagePick),
            keyEquivalent: ""
        )
        pickMi.target = self
        pickMi.isEnabled = writable
        if !writable { pickMi.toolTip = readOnlyTip }
        let rejMi = triMenu.addItem(
            withTitle: TroveL10n.t("canvas.ctx.triage_reject", fallback: "淘汰"),
            action: #selector(ctxTriageReject),
            keyEquivalent: ""
        )
        rejMi.target = self
        rejMi.isEnabled = writable
        if !writable { rejMi.toolTip = readOnlyTip }
        let clrMi = triMenu.addItem(
            withTitle: TroveL10n.t("canvas.ctx.triage_clear", fallback: "清除标记"),
            action: #selector(ctxTriageClear),
            keyEquivalent: ""
        )
        clrMi.target = self
        clrMi.isEnabled = writable
        if !writable { clrMi.toolTip = readOnlyTip }
        let triParent = menu.addItem(
            withTitle: TroveL10n.t("canvas.ctx.triage_menu", fallback: "审片标记"),
            action: nil,
            keyEquivalent: ""
        )
        triParent.submenu = triMenu
        triParent.isEnabled = writable
        if !writable { triParent.toolTip = readOnlyTip }

        let rateMenu = NSMenu()
        rateMenu.autoenablesItems = false
        for star in 0...5 {
            let label = star == 0
                ? TroveL10n.t("canvas.ctx.clear_rating", fallback: "清除评分")
                : String(repeating: "★", count: star)
            let mi = rateMenu.addItem(withTitle: label, action: #selector(ctxRate(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = star
            mi.isEnabled = writable
            if !writable { mi.toolTip = readOnlyTip }
        }
        let rateParent = menu.addItem(
            withTitle: TroveL10n.t("canvas.ctx.rating_menu", fallback: "评分"),
            action: nil,
            keyEquivalent: ""
        )
        rateParent.submenu = rateMenu
        rateParent.isEnabled = writable
        if !writable { rateParent.toolTip = readOnlyTip }

        let writableFolders = st.writableFolders
        let writableTree = st.writableFolderTree
        if !writableFolders.isEmpty {
            let folderMenu = buildFolderContextSubmenu(
                tree: writableTree,
                flatFolders: writableFolders,
                isEnabled: writable,
                readOnlyTip: readOnlyTip,
                excludePhysicalFS: st.isInPlaceLibrary
            )
            let folderTitle = st.isInPlaceLibrary
                ? TroveL10n.t("canvas.ctx.add_to_virtual_collection", fallback: "归档到虚拟合集")
                : TroveL10n.t("canvas.ctx.add_to_folder", fallback: "添加到文件夹")
            let folderParent = menu.addItem(withTitle: folderTitle, action: nil, keyEquivalent: "")
            folderParent.submenu = folderMenu
            folderParent.isEnabled = writable
            if !writable { folderParent.toolTip = readOnlyTip }
        }

        if count == 1 {
            let renItem = menu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.rename", fallback: "重命名…"),
                action: #selector(ctxRename),
                keyEquivalent: ""
            )
            renItem.target = self
            renItem.isEnabled = writable
            if !writable { renItem.toolTip = readOnlyTip }
        } else {
            let batchRenItem = menu.addItem(
                withTitle: TroveL10n.f("canvas.ctx.batch_rename_count", fallback: "批量重命名 (%lld)…", count),
                action: #selector(ctxBatchRename),
                keyEquivalent: ""
            )
            batchRenItem.target = self
            batchRenItem.isEnabled = writable
            if !writable { batchRenItem.toolTip = readOnlyTip }
        }

        let exportTitle = count > 1
            ? TroveL10n.f("canvas.ctx.export_selected_count", fallback: "导出选中素材 (%lld)…", count)
            : TroveL10n.t("canvas.ctx.export_single", fallback: "导出素材…")
        let exportItem = menu.addItem(withTitle: exportTitle, action: #selector(ctxExportSelected), keyEquivalent: "e")
        exportItem.keyEquivalentModifierMask = [.command, .shift]
        exportItem.target = self
        exportItem.isEnabled = !st.isInPlaceOfflineReadOnly
        if st.isInPlaceOfflineReadOnly {
            exportItem.toolTip = TroveL10n.t("canvas.ctx.export_offline_tip", fallback: "原位目录当前离线，无法导出")
        }

        if st.supportsCloudHydration || !st.cloudConflictVersions.isEmpty || st.hasSyncConflict {
            let selectedIds = st.selectedItemIds()
            let beforeCount = menu.items.count
            ICloudContextMenuBuilder.appendCloudSubmenuIfRelevant(
                to: menu,
                appState: st,
                itemIds: selectedIds,
                target: self,
                downloadAction: #selector(ctxCloudDownload),
                evictAction: #selector(ctxCloudEvict),
                resolveConflictAction: #selector(ctxCloudResolveConflict)
            )
            if menu.items.count > beforeCount, let cloudSub = menu.items.last?.submenu {
                let downloadingCount = selectedIds.reduce(0) { $0 + (st.cloudResidency(forItemId: $1).isDownloading ? 1 : 0) }
                if downloadingCount > 0 {
                    let cancelTitle = downloadingCount > 1
                        ? TroveL10n.f("canvas.ctx.cancel_download_count", fallback: "取消下载（%lld 项）", downloadingCount)
                        : TroveL10n.t("canvas.ctx.cancel_download", fallback: "取消下载")
                    let cancelItem = NSMenuItem(title: cancelTitle, action: #selector(ctxCloudCancelDownload), keyEquivalent: "")
                    cancelItem.target = self
                    cancelItem.isEnabled = true
                    cloudSub.insertItem(cancelItem, at: min(1, cloudSub.items.count))
                }
            }
        }

        menu.addItem(.separator())

        if st.scope == .trash {
            let restoreTitle = count > 1 ? "\(st.restoreFromTrashActionTitle) (\(count))" : st.restoreFromTrashActionTitle
            let restoreItem = menu.addItem(withTitle: restoreTitle, action: #selector(ctxRestore), keyEquivalent: "")
            restoreItem.target = self
            restoreItem.isEnabled = writable
            if !writable { restoreItem.toolTip = readOnlyTip }
        } else {
            let trashTitle = count > 1 ? "\(st.moveToTrashActionTitle) (\(count))" : st.moveToTrashActionTitle
            let trashItem = menu.addItem(withTitle: trashTitle, action: #selector(ctxTrash), keyEquivalent: "")
            trashItem.target = self
            trashItem.isEnabled = writable
            if !writable { trashItem.toolTip = readOnlyTip }

            if st.canMoveInPlaceToSystemTrash && st.skipInPlaceHideConfirm {
                let sysTrashTitle = count > 1
                    ? "\(st.moveToSystemTrashActionTitle) (\(count))"
                    : st.moveToSystemTrashActionTitle
                let sysTrashItem = menu.addItem(withTitle: sysTrashTitle, action: #selector(ctxSystemTrash), keyEquivalent: "")
                sysTrashItem.target = self
                sysTrashItem.isEnabled = writable
                if !writable { sysTrashItem.toolTip = readOnlyTip }
            }
        }

        if hit == nil, st.libHandle != nil, writable, ClipboardService.canPaste() {
            menu.addItem(.separator())
            let pasteItem = menu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.paste_import", fallback: "粘贴导入素材"),
                action: #selector(ctxPasteAssets),
                keyEquivalent: "v"
            )
            pasteItem.keyEquivalentModifierMask = .command
            pasteItem.target = self
            pasteItem.isEnabled = true
        }

        return menu
    }

    private func buildFolderContextSubmenu(
        tree: [FolderTreeNode],
        flatFolders: [FlatFolderItem],
        isEnabled: Bool,
        readOnlyTip: String,
        excludePhysicalFS: Bool = false
    ) -> NSMenu {
        let rootMenu = NSMenu()
        rootMenu.autoenablesItems = false

        let filteredTree = excludePhysicalFS ? tree.filter { !$0.isPhysicalFS } : tree
        if !filteredTree.isEmpty {
            populateFolderMenu(
                rootMenu,
                nodes: filteredTree,
                isEnabled: isEnabled,
                readOnlyTip: readOnlyTip,
                excludePhysicalFS: excludePhysicalFS
            )
        } else {
            let filteredFlat = excludePhysicalFS ? flatFolders.filter { !$0.isPhysicalFS } : flatFolders
            for f in filteredFlat {
                let indent = String(repeating: "  ", count: min(f.depth, 4))
                let mi = rootMenu.addItem(
                    withTitle: "\(indent)\(f.name)",
                    action: #selector(ctxAddToFolder(_:)),
                    keyEquivalent: ""
                )
                mi.target = self
                mi.representedObject = f.id
                mi.isEnabled = isEnabled
                if !isEnabled { mi.toolTip = readOnlyTip }
            }
        }
        return rootMenu
    }

    private func populateFolderMenu(
        _ menu: NSMenu,
        nodes: [FolderTreeNode],
        isEnabled: Bool,
        readOnlyTip: String,
        excludePhysicalFS: Bool = false
    ) {
        for node in nodes {
            if excludePhysicalFS && node.isPhysicalFS { continue }
            let validChildren = excludePhysicalFS ? node.children.filter { !$0.isPhysicalFS } : node.children
            if validChildren.isEmpty {
                let mi = menu.addItem(
                    withTitle: node.name,
                    action: #selector(ctxAddToFolder(_:)),
                    keyEquivalent: ""
                )
                mi.target = self
                mi.representedObject = node.id
                mi.isEnabled = isEnabled
                if !isEnabled { mi.toolTip = readOnlyTip }
            } else {
                let sub = NSMenu()
                sub.autoenablesItems = false
                let selfItem = sub.addItem(
                    withTitle: TroveL10n.f("canvas.ctx.put_into_folder", fallback: "放入「%@」", node.name),
                    action: #selector(ctxAddToFolder(_:)),
                    keyEquivalent: ""
                )
                selfItem.target = self
                selfItem.representedObject = node.id
                selfItem.isEnabled = isEnabled
                if !isEnabled { selfItem.toolTip = readOnlyTip }
                sub.addItem(.separator())
                populateFolderMenu(
                    sub,
                    nodes: validChildren,
                    isEnabled: isEnabled,
                    readOnlyTip: readOnlyTip,
                    excludePhysicalFS: excludePhysicalFS
                )

                let parentItem = menu.addItem(withTitle: node.name, action: nil, keyEquivalent: "")
                parentItem.submenu = sub
                parentItem.isEnabled = isEnabled
                if !isEnabled { parentItem.toolTip = readOnlyTip }
            }
        }
    }

    @objc private func ctxAddToMoodboard(_ sender: NSMenuItem) {
        let boardId = sender.representedObject as? String
        _ = appState?.addSelectedToMoodboard(boardId: boardId)
    }

    @objc private func ctxAddToVisualTrail() {
        guard let st = appState, let lib = st.libHandle else { return }
        let ids = st.orderedSelectedIndices().compactMap { lib.itemId(itemIdx: $0) }.filter { !$0.isEmpty }
        guard !ids.isEmpty else { return }
        let store = VisualTrailsStore.store(for: st)
        store.ensureLoaded(for: st)
        var added = 0
        for iid in ids.prefix(12) {
            if store.addStep(assetId: iid, note: "", appState: st) != nil {
                added += 1
            }
        }
        if added > 0 {
            st.showToast(
                TroveL10n.f("trails.toast.added_assets", fallback: "已将 %d 项加入当前探索轨迹", added),
                severity: .success
            )
        }
    }

    @objc private func ctxOpenLightbox(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            let idx = n.uint32Value
            if let st = appState, let iid = st.libHandle?.itemId(itemIdx: idx), !iid.isEmpty {
                VisualTrailsStore.store(for: st).autoRecordAssetIfActive(assetId: iid, appState: st)
            }
            appState?.openLightbox(itemIdx: idx)
        }
    }

    @objc private func ctxOpenVideoContactPeek(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            appState?.openVideoContactPeek(itemIdx: Int(n.uint32Value))
        }
    }

    @objc private func ctxOpenCompare() { appState?.openCompare() }
    @objc private func ctxOpenSurvey() { appState?.openSurvey() }
    @objc private func ctxCreateStack() { appState?.createStackFromSelection() }
    @objc private func ctxToggleShelf() { appState?.toggleShelfForSelection() }
    @objc private func ctxTriagePick() { appState?.setTriageForSelection(.pick) }
    @objc private func ctxTriageReject() { appState?.setTriageForSelection(.reject) }
    @objc private func ctxTriageClear() { appState?.setTriageForSelection(.none) }

    @objc private func ctxFindColorSimilar(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            let idx = n.uint32Value
            if let st = appState, let iid = st.libHandle?.itemId(itemIdx: idx), !iid.isEmpty {
                VisualTrailsStore.store(for: st).autoRecordAssetIfActive(assetId: iid, appState: st)
            }
            appState?.findColorSimilar(itemIdx: idx)
        }
    }

    @objc private func ctxFindVisualSimilar(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            let idx = n.uint32Value
            if let st = appState, let iid = st.libHandle?.itemId(itemIdx: idx), !iid.isEmpty {
                VisualTrailsStore.store(for: st).autoRecordAssetIfActive(assetId: iid, appState: st)
            }
            appState?.findVisualSimilar(itemIdx: idx)
        }
    }

    @objc private func ctxStartImagePlusText(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            appState?.startImagePlusTextSemanticSearch(itemIdx: n.uint32Value)
        }
    }

    @objc private func ctxVisualRadarSimilar(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            appState?.findVisualRadarSimilar(itemIdx: n.uint32Value)
        }
    }

    @objc private func ctxAddVisualRecipePos(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            _ = appState?.addItemToVisualRecipe(itemIdx: n.uint32Value, positive: true)
        }
    }

    @objc private func ctxAddVisualRecipeNeg(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            _ = appState?.addItemToVisualRecipe(itemIdx: n.uint32Value, positive: false)
        }
    }

    @objc private func ctxAddSelectedToVisualRecipePos() {
        _ = appState?.addSelectedItemsToVisualRecipe(positive: true)
    }

    @objc private func ctxAddSelectedToVisualRecipeNeg() {
        _ = appState?.addSelectedItemsToVisualRecipe(positive: false)
    }

    @objc private func ctxStartPainter(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            appState?.togglePainterSource(itemIdx: n.uint32Value)
        }
    }

    @objc private func ctxQuickLook() { toggleQuickLook() }
    @objc private func ctxOpenExternal() { appState?.openSelectedInDefaultApp() }

    @objc private func ctxRevealFinder() {
        if let p = appState?.primarySelectedIndex {
            appState?.libHandle?.revealItem(itemIdx: p)
        }
    }

    @objc private func ctxCopyAssets() { handleCopy(nil) }
    @objc private func ctxPasteAssets() { handlePaste(nil) }
    @objc private func ctxCopyPaths() { appState?.copySelectedFilePaths() }

    // MARK: - Responder Chain Clipboard Actions

    func canCopySelection() -> Bool {
        guard let st = appState else { return false }
        return ClipboardService.canCopy(from: st)
    }

    func canPasteFromClipboard() -> Bool {
        guard let st = appState, st.libHandle != nil, st.isWritable else { return false }
        return ClipboardService.canPaste()
    }

    func handleCopy(_ sender: Any?) {
        guard let st = appState else { return }
        _ = ClipboardService.copySelection(from: st)
    }

    func handlePaste(_ sender: Any?) {
        guard let st = appState, st.libHandle != nil, st.isWritable else { return }
        let allowDup = NSApp.currentEvent?.modifierFlags.contains([.option, .shift]) == true
        ClipboardService.triggerPaste(into: st, allowSelfDuplicate: allowDup)
    }

    @objc private func ctxRate(_ sender: NSMenuItem) {
        appState?.updateSelectedItems(spec: ["star": sender.tag])
    }

    @objc private func ctxAddToFolder(_ sender: NSMenuItem) {
        if let fid = sender.representedObject as? String {
            appState?.addSelectedToFolder(folderId: fid)
        }
    }

    @objc private func ctxRename() { appState?.promptRenamePrimaryItem() }
    @objc private func ctxBatchRename() { appState?.openBatchSheet(.batchRename) }
    @objc private func ctxExportSelected() { appState?.openExportSheet() }
    @objc private func ctxTrash() { appState?.moveSelectedToTrash() }
    @objc private func ctxSystemTrash() { appState?.promptMoveSelectedToSystemTrash() }
    @objc private func ctxRestore() { appState?.restoreSelectedFromTrash() }

    @objc private func ctxCloudDownload() {
        guard let st = appState else { return }
        let ids = st.selectedItemIds()
        Task { @MainActor in
            _ = await st.hydrateItems(ids: ids)
        }
    }

    @objc private func ctxCloudCancelDownload() {
        guard let st = appState else { return }
        let downloadingIds = st.selectedItemIds().filter { st.cloudResidency(forItemId: $0).isDownloading }
        if !downloadingIds.isEmpty {
            st.cancelHydration(ids: downloadingIds)
        }
    }

    @objc private func ctxCloudEvict() {
        guard let st = appState else { return }
        let ids = st.selectedItemIds()
        Task { @MainActor in
            _ = await st.evictItems(ids: ids)
        }
    }

    @objc private func ctxCloudResolveConflict() {
        appState?.openBatchSheet(.syncConflict)
    }

    // MARK: - Keyboard Navigation

    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard let st = appState else { return false }
        if st.showQuickJump { return true }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let coreMods = mods.intersection([.command, .control, .option, .shift])

        if st.lightboxItemIdx != nil {
            if event.keyCode == 53 && coreMods.isEmpty {
                st.closeLightbox()
                return true
            }
            return false
        }

        if event.keyCode == 49 {
            if coreMods == .option { // ⌥Space -> Always QuickLook
                suspendWallHoverStreams(fadeOutAudio: false)
                toggleQuickLook()
                return true
            }
            if coreMods.isEmpty { // Space -> Seamless hovered audio handoff OR configured open action
                if let vis = AudioHoverPreviewController.shared.visualState,
                   vis.isPlaying || vis.currentSeconds > 0.05,
                   st.selectedItemIndices.isEmpty || st.primarySelectedIndex == UInt32(vis.itemIdx),
                   let pos = AudioHoverPreviewController.shared.handoffCurrentPosition(for: vis.itemId),
                   let lib = st.libHandle,
                   let origPath = lib.originalPath(itemIdx: UInt32(vis.itemIdx))
                {
                    let title = lib.itemBrief(itemIdx: UInt32(vis.itemIdx))?.name
                        ?? URL(fileURLWithPath: origPath).deletingPathExtension().lastPathComponent
                    AmbientAudioEngine.shared.play(
                        assetId: vis.itemId,
                        title: title,
                        path: origPath,
                        startAt: pos
                    )
                    requestRender()
                    return true
                }
                suspendWallHoverStreams(fadeOutAudio: false)
                if let p = st.primarySelectedIndex, let iid = st.libHandle?.itemId(itemIdx: p), !iid.isEmpty {
                    VisualTrailsStore.store(for: st).autoRecordAssetIfActive(assetId: iid, appState: st)
                }
                return st.performAssetOpenTrigger(.space, quickLookOwner: self)
            }
        }
        if (event.keyCode == 36 || event.keyCode == 76) && coreMods.isEmpty { // Return / Enter -> Configured action
            suspendWallHoverStreams(fadeOutAudio: false)
            if let p = st.primarySelectedIndex, let iid = st.libHandle?.itemId(itemIdx: p), !iid.isEmpty {
                VisualTrailsStore.store(for: st).autoRecordAssetIfActive(assetId: iid, appState: st)
            }
            if st.performAssetOpenTrigger(.enter, quickLookOwner: self) {
                return true
            }
        }
        if event.keyCode == 53 { // Escape (LIFO aligned with S1 / Contract A)
            if st.lightboxItemIdx != nil {
                st.closeLightbox()
                return true
            }
            if st.painterSourceItemIdx != nil {
                st.painterSourceItemIdx = nil
                requestRender()
                return true
            }
            if st.activeSimilarityBanner != nil {
                st.clearSimilarityMode()
                return true
            }
            if !st.selectedItemIndices.isEmpty {
                st.clearSelection()
                return true
            }
        }
        if mods.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "a" {
            st.selectAll()
            return true
        }
        if mods.contains([.command, .option]), event.charactersIgnoringModifiers?.lowercased() == "r" {
            if let p = st.primarySelectedIndex {
                st.libHandle?.revealItem(itemIdx: p)
            }
            return true
        }
        if mods.contains([.command, .shift]), event.charactersIgnoringModifiers?.lowercased() == "e" {
            if !st.selectedItemIndices.isEmpty && !st.isInPlaceOfflineReadOnly {
                st.openExportSheet()
                return true
            }
        }
        // W3 Safety Parity: ⌘⌫ / ⌘⌦ NEVER restores in Trash scope (matches NativeListTableView & MainApp.swift)
        if mods.contains(.command), (event.keyCode == 51 || event.keyCode == 117) {
            if st.scope == .trash {
                return false
            }
            if !st.selectedItemIndices.isEmpty && st.isWritable {
                st.moveSelectedToTrash()
                return true
            }
            return false
        }
        if mods.intersection([.command, .control, .option]).isEmpty,
           let ch = event.charactersIgnoringModifiers,
           let digit = Int(ch), (0...5).contains(digit),
           !st.selectedItemIndices.isEmpty {
            let singleSelection = st.selectedItemIndices.count == 1
            if st.updateSelectedItems(spec: ["star": digit]), digit > 0, singleSelection, st.cullAdvance == .rating {
                navigateSelection(dx: 1, dy: 0, extend: false)
            }
            return true
        }
        if mods.intersection([.command, .control, .option]).isEmpty,
           let raw = event.charactersIgnoringModifiers?.lowercased() {
            let oneHanded = st.workbench.mode == .review && st.review.oneHanded && !mods.contains(.shift)
            if oneHanded, raw == "q" || raw == "e" {
                navigateSelection(dx: raw == "q" ? -1 : 1, dy: 0, extend: false)
                return true
            }
            let ch = oneHanded ? st.review.reviewKey(raw) : raw
            switch ch {
            case "p" where !st.selectedItemIndices.isEmpty:
                let singleSelection = st.selectedItemIndices.count == 1
                let origPrimary = st.primarySelectedIndex
                if st.setTriageForSelection(.pick) && singleSelection && st.cullAdvance == .flag && st.primarySelectedIndex == origPrimary {
                    navigateSelection(dx: 1, dy: 0, extend: false)
                }
                return true
            case "x" where !st.selectedItemIndices.isEmpty:
                let singleSelection = st.selectedItemIndices.count == 1
                let origPrimary = st.primarySelectedIndex
                if st.setTriageForSelection(.reject) && singleSelection && st.cullAdvance == .flag && st.primarySelectedIndex == origPrimary {
                    navigateSelection(dx: 1, dy: 0, extend: false)
                }
                return true
            case "u" where !st.selectedItemIndices.isEmpty:
                st.setTriageForSelection(.none)
                return true
            case "." where !st.selectedItemIndices.isEmpty && !mods.contains(.shift):
                _ = st.repeatLastQuickAction()
                return true
            case "b":
                if !st.selectedItemIndices.isEmpty {
                    st.toggleShelfForSelection()
                } else {
                    st.showShelf.toggle()
                }
                return true
            case "c" where !st.selectedItemIndices.isEmpty:
                st.openCompare(); return true
            case "n" where !st.selectedItemIndices.isEmpty:
                st.openSurvey(); return true
            default: break
            }
        }

        switch event.keyCode {
        case 123: navigateSelection(dx: -1, dy: 0, extend: mods.contains(.shift)); return true
        case 124: navigateSelection(dx: 1, dy: 0, extend: mods.contains(.shift)); return true
        case 126: navigateSelection(dx: 0, dy: -1, extend: mods.contains(.shift)); return true
        case 125: navigateSelection(dx: 0, dy: 1, extend: mods.contains(.shift)); return true
        case 116:
            let baseY = smoothScrollTargetY ?? currentScrollY
            scrollToY(baseY - Float(bounds.height * 0.85), smooth: true)
            return true
        case 121:
            let baseY = smoothScrollTargetY ?? currentScrollY
            scrollToY(baseY + Float(bounds.height * 0.85), smooth: true)
            return true
        case 115: scrollToTop(animated: true); return true
        case 119:
            // W3 500k f64 invariant: never cast >16M pt document height through Float32
            let totalH64 = activeLayout?.totalHeight64 ?? Double(documentView.frame.height)
            let (_, maxSY) = scrollYBounds64(forContentHeight64: totalH64)
            setScrollY64(maxSY, resetVelocity: true)
            return true
        default: return false
        }
    }

    /// Contract A convenience hook matching `NativeListTableHostView.restoreScrollAnchor(_:)`.
    func restoreScrollAnchor(_ anchor: (itemIdx: UInt32, offsetY: Float)?) {
        guard let anchor, let lay = activeLayout, let r = lay.rectV4(for: anchor.itemIdx) else { return }
        setScrollY64(r.y + Double(anchor.offsetY), resetVelocity: true)
    }

    private func navigateSelection(dx: Int, dy: Int, extend: Bool) {
        guard let st = appState, let lay = activeLayout else { return }
        let total = lay.count
        guard total > 0 else { return }

        guard let curIdx = st.primarySelectedIndex,
              let curRectPos = lay.rectPosition(for: curIdx),
              let cur = lay.rectV4(at: curRectPos) else {
            if let first = lay.rectV4(at: 0) {
                st.handleItemClick(itemIdx: first.item_idx, command: false, shift: false)
                scrollItemIntoView(rectV4: first)
            }
            return
        }

        let targetPos: Int
        if dx != 0 {
            targetPos = max(0, min(total - 1, curRectPos + dx))
        } else {
            let cx = Double(cur.x) + Double(cur.w) * 0.5
            let cy = cur.y + Double(cur.h) * 0.5
            var bestPos = curRectPos
            var bestScore = Double.greatestFiniteMagnitude
            let hD = Double(cur.h)
            let span = hD * 2.5 + 240.0
            let searchMinY: Double = dy < 0 ? max(0.0, cur.y - span) : (cur.y + hD * 0.4)
            let searchMaxY: Double = dy < 0 ? (cur.y + hD * 0.6) : (cur.y + span)

            lay.forEachVisibleRectV4(minY: searchMinY, maxY: searchMaxY) { ri, cand in
                if ri == curRectPos { return }
                let candCy = cand.y + Double(cand.h) * 0.5
                let deltaY = candCy - cy
                if (dy > 0 && deltaY <= 8.0) || (dy < 0 && deltaY >= -8.0) { return }
                let candCx = Double(cand.x) + Double(cand.w) * 0.5
                let score = abs(deltaY) + abs(candCx - cx) * 2.5
                if score < bestScore {
                    bestScore = score
                    bestPos = ri
                }
            }
            targetPos = bestPos
        }

        if let nextRect = lay.rectV4(at: targetPos) {
            st.handleItemClick(itemIdx: nextRect.item_idx, command: false, shift: extend)
            scrollItemIntoView(rectV4: nextRect)
            requestRender()
        }
    }

    func scrollItemIntoView(rect r: TroveCardRect, smooth: Bool = true) {
        scrollItemIntoView(rectV4: TroveCardRectV4.fromLegacy(r), smooth: smooth)
    }

    func scrollItemIntoView(rectV4 r: TroveCardRectV4, smooth: Bool = true) {
        let topPad = Double(topContentInset + displayedTopExtra) + 12.0
        let botPad = Double(72.0 + displayedBottomExtra) + 8.0
        let curY = resizeSession.map { Double($0.liveScrollY) } ?? currentScrollY64
        let vh = Double(bounds.height)
        let targetY: Double?
        if r.y < curY + topPad {
            targetY = max(0.0, r.y - topPad)
        } else if r.y + Double(r.h) > curY + vh - botPad {
            targetY = max(0.0, r.y + Double(r.h) - vh + botPad)
        } else {
            targetY = nil
        }
        if let targetY {
            if smooth && targetY < 16_000_000.0 && curY < 16_000_000.0 {
                scrollToY(Float(targetY), smooth: true)
            } else {
                setScrollY64(targetY)
            }
        }
    }

    func ensureItemVisible(_ itemIdx: UInt32, smooth: Bool = true) {
        guard let lay = activeLayout, let r = lay.rectV4(for: itemIdx) else { return }
        scrollItemIntoView(rectV4: r, smooth: smooth)
    }

    // MARK: - NSDraggingSource & External File Drop

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : [.copy, .move]
    }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        batchDrag?.moved(to: screenPoint, from: self, session: session, state: appState)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        batchDrag = nil
    }

    private func droppedLibraryPackage(from urls: [URL], currentLibraryPath: String) -> (url: URL, kind: LibraryKind)? {
        guard urls.count == 1 else { return nil }
        let cand = urls[0].standardizedFileURL
        if !currentLibraryPath.isEmpty,
           ImportPipelineController.isSameOrInsideLibrary(cand, libraryPath: currentLibraryPath)
        {
            return nil
        }
        guard let kind = AppState.detectLibraryKind(cand.path) else {
            return nil
        }
        return (cand, kind)
    }

    private func validExternalDropURLs(from sender: NSDraggingInfo) -> [URL] {
        if sender.draggingSource is MetalWallHostView || sender.draggingSource is TroveTableView {
            return []
        }
        guard let st = appState, st.libHandle != nil else {
            return []
        }
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else {
            return []
        }
        if droppedLibraryPackage(from: urls, currentLibraryPath: st.libraryPath) != nil {
            return urls
        }
        guard st.isWritable else {
            return []
        }
        if !st.libraryPath.isEmpty,
           urls.allSatisfy({ ImportPipelineController.isSameOrInsideLibrary($0, libraryPath: st.libraryPath) })
        {
            return []
        }
        return urls
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = validExternalDropURLs(from: sender)
        guard !urls.isEmpty else {
            dropBorderLayer.isHidden = true
            return []
        }
        dropBorderLayer.isHidden = false
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = validExternalDropURLs(from: sender)
        guard !urls.isEmpty else {
            dropBorderLayer.isHidden = true
            return []
        }
        dropBorderLayer.isHidden = false
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dropBorderLayer.isHidden = true
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        dropBorderLayer.isHidden = true
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        true
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropBorderLayer.isHidden = true
        let urls = validExternalDropURLs(from: sender)
        guard !urls.isEmpty, let st = appState else {
            return false
        }
        if let pkg = droppedLibraryPackage(from: urls, currentLibraryPath: st.libraryPath) {
            promptHandleDroppedLibraryPackage(url: pkg.url, kind: pkg.kind, appState: st)
            return true
        }
        st.importExternalURLs(urls)
        return true
    }

    private func promptHandleDroppedLibraryPackage(url: URL, kind: LibraryKind, appState st: AppState) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        switch kind {
        case .troveManaged, .inPlaceFolder:
            alert.messageText = TroveL10n.t("wall.drop_library.title", fallback: "切换打开资源库？")
            alert.informativeText = TroveL10n.f("wall.drop_library.body", fallback: "检测到「%@」是 Trove 资源库包体，是否切换打开该资源库（而非作为普通素材导入）？", url.lastPathComponent)
            alert.addButton(withTitle: TroveL10n.t("wall.drop_library.switch_open", fallback: "切换打开"))
            alert.addButton(withTitle: TroveL10n.t("common.cancel", fallback: "取消"))
        case .eagleLegacy:
            alert.messageText = TroveL10n.t("wall.drop_eagle.title", fallback: "检测到 Eagle 资源库")
            alert.informativeText = TroveL10n.f("wall.drop_eagle.body", fallback: "「%@」是 Eagle .library 资源库。推荐一键迁移为 .trovelib 原生库（同卷 APFS 零占盘），也可以兼容模式直接切换打开。", url.lastPathComponent)
            alert.addButton(withTitle: TroveL10n.t("wall.drop_eagle.migrate", fallback: "一键迁移为原生库"))
            alert.addButton(withTitle: TroveL10n.t("wall.drop_eagle.compat_open", fallback: "兼容模式打开"))
            alert.addButton(withTitle: TroveL10n.t("common.cancel", fallback: "取消"))
        }

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            switch kind {
            case .troveManaged, .inPlaceFolder:
                if response == .alertFirstButtonReturn {
                    st.openLibrary(path: url.path)
                }
            case .eagleLegacy:
                if response == .alertFirstButtonReturn {
                    st.openSetupWizard(.migrate(preselectedSource: url.path))
                } else if response == .alertSecondButtonReturn {
                    st.openLibrary(path: url.path)
                }
            }
        }

        if let hostWindow = window {
            alert.beginSheetModal(for: hostWindow, completionHandler: handleResponse)
        } else {
            handleResponse(alert.runModal())
        }
    }

    // MARK: - QuickLook

    func toggleQuickLook() {
        suspendWallHoverStreams(fadeOutAudio: false)
        appState?.toggleQuickLook(owner: self)
    }
}
