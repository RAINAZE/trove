import AppKit
import CTroveFFI
import Foundation
import Metal
import ObjectiveC.runtime
import QuartzCore

// MARK: - 120Hz Render Loop, Prefetch & Zero-Frame-Lag GPU Overlay Chrome

extension MetalWallHostView {
    func onDisplayLinkTick() {
        if isOccludedByModalStage {
            syncModalOcclusionState()
            return
        }
        if renderedInLayoutPass {
            let sinceSync = CACurrentMediaTime() - lastSyncLayoutRenderTime
            if let resizeSession, !resizeSession.settleRequested, !hasActiveCABoundsAnimation, sinceSync < 0.019 {
                // Active AppKit split-view layout() is presenting synchronously inside the CA transaction.
                // Yield to avoid mixing sync (presentsWithTransaction=true) and async frames mid-slide.
                return
            }
            renderedInLayoutPass = false
            if sinceSync < 0.0055 {
                return
            }
        }
        guard needsRender else {
            if resizeSession == nil && canvasView.metalLayer.presentsWithTransaction {
                canvasView.metalLayer.presentsWithTransaction = false
            }
            #if TROVE_VERIFY
            lastFrameTickTime = 0.0
            #endif
            displayLinkWasPaused = true
            displayLink?.isPaused = true
            return
        }
        let targetNow = CACurrentMediaTime()
        needsRender = false
        let stillAnimating = renderFrame(presentationTime: targetNow, synchronousPresent: false)
        needsRender = needsRender || stillAnimating
        if !needsRender {
            #if TROVE_VERIFY
            if zoomSession != nil || resizeSession != nil {
                displayLinkPauseCountDuringSession &+= 1
            }
            lastFrameTickTime = 0.0
            #endif
            displayLinkWasPaused = true
            displayLink?.isPaused = true
        }
    }

    func prefetchVisibleCaptionsSlab(options: CanvasDisplayOptions, lib: TroveLibraryHandle) {
        guard options.captionHeight > 0 else { return }
        let mask: UInt64 = (options.showName ? 1 : 0)
            | (options.showDimensions ? 2 : 0)
            | (options.showFileSize ? 4 : 0)
        guard mask != 0 else { return }
        missingCaptionIndicesScratch.removeAll(keepingCapacity: true)
        for item in overlayItemsScratch where item.width > 64.5 {
            let idx = item.rect.item_idx
            let key = (UInt64(idx) << 8) | mask
            if captionCache.get(key) == nil {
                missingCaptionIndicesScratch.append(idx)
            }
        }
        guard !missingCaptionIndicesScratch.isEmpty else { return }
        // Single C-ABI batch slab fetch for all visible uncached cards — ZERO per-card FFI round-trips!
        let fetched = lib.itemCaptionsSlab(
            itemIndices: missingCaptionIndicesScratch,
            includeName: options.showName,
            includeDims: options.showDimensions,
            includeSize: options.showFileSize
        )
        let n = min(missingCaptionIndicesScratch.count, fetched.count)
        for i in 0..<n {
            let key = (UInt64(missingCaptionIndicesScratch[i]) << 8) | mask
            captionCache.set(key, value: fetched[i])
        }
    }

    /// Batch-fetches heterogeneous rich card metadata in ONE C-ABI `trove_items_card_meta_slab` call
    /// strictly for visible Hero cards that are compound, virtual, video, or use a non-plain-visual card grammar.
    /// Pure raster visual cards incur zero indices and zero FFI calls.
    func prefetchVisibleCardMetaSlab(lib: TroveLibraryHandle) {
        let rev = lib.rev
        cardMetaCandidatesScratch.removeAll(keepingCapacity: true)
        missingCardMetaIndicesScratch.removeAll(keepingCapacity: true)
        var mask: UInt32 = 0
        let videoSummaryBit: UInt32 = 1 << 6 // CardMetaSlabMask.videoSummary (fps/vc/log/ac/bc)
        for item in overlayItemsScratch where item.width >= 58.0 && item.height >= 40.0 {
            let r = item.rect
            let grammar = r.cardGrammar
            let isVideo = (r.media_kind == MediaKind.video.rawValue || r.assetDomain == .motionVideo)
            let needsMeta = r.isCompound || r.isVirtual || grammar != .visualCanvas || isVideo
            guard needsMeta else { continue }
            if r.isCompound { mask |= CardMetaSlabMask.compound }
            if isVideo { mask |= videoSummaryBit }
            switch grammar {
            case .typoText, .codeSnippet:
                mask |= CardMetaSlabMask.textSnippet
            case .swatchAtom:
                mask |= CardMetaSlabMask.swatchCurve
            case .audioWaveform:
                mask |= CardMetaSlabMask.audioSummary
            case .fontSpecimen:
                mask |= CardMetaSlabMask.fontSummary
            case .archiveContainer:
                mask |= CardMetaSlabMask.archiveDoc
            case .visualCanvas, .lutFilter:
                if r.isVirtual {
                    mask |= (CardMetaSlabMask.textSnippet | CardMetaSlabMask.swatchCurve | CardMetaSlabMask.archiveDoc)
                }
            }
            cardMetaCandidatesScratch.append(r.item_idx)
        }
        guard !cardMetaCandidatesScratch.isEmpty, mask != 0 else {
            cardMetaCache.resetIfNeeded(rev: rev)
            return
        }
        cardMetaCache.collectMissing(
            from: cardMetaCandidatesScratch,
            rev: rev,
            into: &missingCardMetaIndicesScratch
        )
        guard !missingCardMetaIndicesScratch.isEmpty else { return }
        let fetched = lib.itemsCardMetaSlab(itemIndices: missingCardMetaIndicesScratch, fieldsMask: mask)
        cardMetaCache.storeBatch(indices: missingCardMetaIndicesScratch, values: fetched, rev: rev)
    }

    func formattedCaption(for itemIdx: UInt32, options: CanvasDisplayOptions, lib: TroveLibraryHandle) -> String? {
        guard options.captionHeight > 0 else { return nil }
        let mask: UInt64 = (options.showName ? 1 : 0)
            | (options.showDimensions ? 2 : 0)
            | (options.showFileSize ? 4 : 0)
        guard mask != 0 else { return nil }
        let key = (UInt64(itemIdx) << 8) | mask
        if let hit = captionCache.get(key) {
            return hit.isEmpty ? nil : hit
        }
        let built = lib.itemCaptionsSlab(
            itemIndices: [itemIdx],
            includeName: options.showName,
            includeDims: options.showDimensions,
            includeSize: options.showFileSize
        ).first ?? ""
        captionCache.set(key, value: built)
        return built.isEmpty ? nil : built
    }

    func formattedCaption(for rect: TroveCardRect, options: CanvasDisplayOptions, lib: TroveLibraryHandle) -> String? {
        formattedCaption(for: rect.item_idx, options: options, lib: lib)
    }

    func fastItemId(for itemIdx: UInt32, lib: TroveLibraryHandle) -> String? {
        if let hit = mainItemIdCache[itemIdx] {
            return hit
        }
        if let pipeline = mediaPipeline, let fast = pipeline.itemId(for: itemIdx, lib: lib) {
            mainItemIdCache[itemIdx] = fast
            return fast
        }
        guard let fetched = lib.itemId(itemIdx: itemIdx) else { return nil }
        mainItemIdCache[itemIdx] = fetched
        return fetched
    }

    @discardableResult
    func renderFrame(presentationTime: CFTimeInterval = CACurrentMediaTime(), synchronousPresent: Bool = false) -> Bool {
        guard let renderer,
              let pipeline = mediaPipeline,
              bounds.width >= 2.0,
              bounds.height >= 2.0
        else { return false }

        #if TROVE_VERIFY
        let wallNow = CACurrentMediaTime()
        let hadPrevTick = lastFrameTickTime > 0
        let dtMs = hadPrevTick ? (wallNow - lastFrameTickTime) * 1000.0 : 0.0
        let wasZoomingAtTick = (zoomSession != nil)
        let wasResizingAtTick = (resizeSession != nil)
        if hadPrevTick {
            liveFrameTelemetryHook?(dtMs, wasZoomingAtTick, wasResizingAtTick)
        }
        lastFrameTickTime = wallNow
        #endif

        let metalLayer = canvasView.metalLayer
        if metalLayer.device == nil {
            metalLayer.device = renderer.device
        }
        if metalLayer.maximumDrawableCount != 3 {
            metalLayer.maximumDrawableCount = 3
        }
        if metalLayer.drawableSize.width < 2 || metalLayer.drawableSize.height < 2 {
            updateDrawableSize()
        }

        // Ensure lazy ⌥ X-Ray monitor & Macro Terrain scroll-jump hooks are attached (O(1) once per host view)
        ensureXRayAndTerrainHooksInstalled()

        // Step live reflow & animations BEFORE acquiring nextDrawable() so resize settle / presentsWithTransaction
        // is finalized and locked before `nextDrawable()` and NEVER mutated between `nextDrawable()` and `present`.
        var preAnimating = false
        if let st = appState, st.libHandle != nil {
            let opt = st.displayOptions
            if stepResizeReflow(st: st) {
                preAnimating = true
            }
            let animNow = (resizeSession != nil) ? CACurrentMediaTime() : presentationTime
            if stepInteractionAnimations(
                now: animNow,
                selected: st.selectedItemIndices,
                primary: st.primarySelectedIndex,
                layout: activeLayout,
                enableAnimations: opt.enableAnimations
            ) {
                preAnimating = true
            }
        }

        // Only present synchronously with CoreAnimation transaction during active `layout()` passes.
        // On async `onDisplayLink` frames (`synchronousPresent == false`), always reset `presentsWithTransaction = false`
        // BEFORE `nextDrawable()` so `cb.waitUntilScheduled(); drawable.present()` never stalls DisplayLink ticks.
        let useTx = synchronousPresent && (resizeSession != nil)
        if metalLayer.presentsWithTransaction != useTx {
            metalLayer.presentsWithTransaction = useTx
        }

        renderer.beginFrameWait()
        guard let drawable = metalLayer.nextDrawable() else {
            renderer.cancelFrameWait()
            return true
        }

        let pass = reusableRenderPass
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].clearColor = MetalWallRenderer.linearClearColor(isDark: isDarkAppearance)
        defer { pass.colorAttachments[0].texture = nil }

        guard let cb = renderer.commandQueue.makeCommandBuffer() else {
            renderer.cancelFrameWait()
            return true
        }

        let fSeq = renderer.nextFrameNumber()
        let ringSlot = renderer.activeRingSlot
        let doneSeq = renderer.completedFrameNumber
        let renderScale = max(1.0, metalLayer.contentsScale)
        let renderViewportSize = CGSize(
            width: CGFloat(drawable.texture.width) / renderScale,
            height: CGFloat(drawable.texture.height) / renderScale
        )
        let visW = bounds.width > 20.0 ? CGFloat(effectiveVisibleWidth) : bounds.width
        let visibleViewportSize = CGSize(width: visW, height: bounds.height)

        // Bind exact PSO bundle matching live drawable pixelFormat (`.rgba16Float` EDR vs `.bgra8Unorm_srgb` SDR)
        renderer.activeTargetPixelFormat = drawable.texture.pixelFormat
        renderer.activeEDRHeadroom = Float(currentScreenEDRHeadroom)
        renderer.enableHoverLift = (appState?.displayOptions.enableAnimations == true)
            && !cachedReduceMotion

        // Prepare GPU overlay text BEFORE blit phase so newly rasterized glyphs upload in THIS command buffer
        // with 0-frame lag (and preserve smooth gliding section headers during zoom/resize!).
        if let st = appState, let lib = st.libHandle {
            if let rs = resizeSession {
                prepareTransitionSectionHeadersBeforeBlit(
                    renderer: renderer,
                    layout: rs.currentLayout,
                    scrollY: rs.liveScrollY,
                    scaleY: 1.0,
                    anchorScreenY: 0.0,
                    anchorContentY: rs.liveScrollY,
                    viewportSize: visibleViewportSize,
                    scale: renderScale,
                    isDark: isDarkAppearance,
                    frameSeq: fSeq
                )
            } else if let zs = zoomSession,
                      let layIn = zs.layoutsByCols[zs.displayedCols],
                      let scrollIn64 = zs.scrollYByCols[zs.displayedCols]
            {
                let vwF = max(240.0, Float(visibleViewportSize.width))
                let vhF = Float(max(200.0, visibleViewportSize.height))
                let scaleIn = activeDisplayedZoomScale(for: zs, vw: vwF, st: st)
                let projIn = computeZoomLayerProjection(
                    for: layIn,
                    scrollY64: scrollIn64,
                    scale: scaleIn,
                    focal: zs.anchor,
                    pinnedToTop: zs.pinnedToTop,
                    source: zs.source,
                    vw: vwF,
                    vh: vhF,
                    st: st
                )
                prepareZoomWallOverlaysBeforeBlit(
                    renderer: renderer,
                    session: zs,
                    layout: layIn,
                    projection: projIn,
                    viewportSize: visibleViewportSize,
                    scale: renderScale,
                    options: st.displayOptions,
                    isDark: isDarkAppearance,
                    lib: lib,
                    frameSeq: fSeq,
                    nowT: presentationTime
                )
            } else if activeLayout == nil {
                syncNativeVerticalScrollerSuppression(terrainRailActive: false)
                renderer.beginOverlayChromeCollection()
            } else if let curLay = activeLayout {
                publishMacroTerrainSnapshotIfNeeded(
                    layout: curLay,
                    scrollY64: currentScrollY64,
                    viewportHeight: Double(visibleViewportSize.height),
                    appState: st,
                    lib: lib
                )
                prepareNormalWallOverlaysBeforeBlit(
                    renderer: renderer,
                    layout: curLay,
                    scrollY64: currentScrollY64,
                    viewportSize: visibleViewportSize,
                    scale: renderScale,
                    options: st.displayOptions,
                    isDark: isDarkAppearance,
                    lib: lib,
                    frameSeq: fSeq
                )
            }
        } else {
            syncNativeVerticalScrollerSuppression(terrainRailActive: false)
            renderer.beginOverlayChromeCollection()
        }

        let skipHeavyBlits = useTx || (resizeSession != nil && (CACurrentMediaTime() - lastSyncLayoutRenderTime) < 0.05)
        renderer.configureL0Sampler(lodMaxClamp: pipeline.l0LodMaxClamp)
        pipeline.encodeFrameUploadsAndSync(
            commandBuffer: cb,
            ringSlot: ringSlot,
            currentFrame: fSeq,
            completedFrame: doneSeq,
            skipHeavyUploads: skipHeavyBlits
        )
        // Always flush tiny text-atlas uploads (only a few KB) so section headers stay crisp even during live resize
        textAtlas?.encodePendingUploads(
            commandBuffer: cb,
            ringSlot: ringSlot,
            completedFrame: doneSeq
        )

        // When a two-layer zoom crossfade is active, render `Wall_new` at 100% opacity into an offscreen
        // texture BEFORE opening the main pass so the main pass renders `Wall_old` at 100% opacity and
        // linearly blends `mix(Wall_old, Wall_new, topAlpha)` (zero shadow bleed, zero dark underlay residue).
        let preparedZoomComp = encodeZoomOffscreenTopLayerIfNeeded(
            commandBuffer: cb,
            targetTexture: drawable.texture,
            renderer: renderer,
            pipeline: pipeline,
            renderViewportSize: renderViewportSize,
            visibleViewportSize: visibleViewportSize,
            scale: renderScale,
            nowT: presentationTime,
            ringSlot: ringSlot,
            updateSideEffects: true
        )

        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else {
            renderer.signalFrameCompletion(commandBuffer: cb, frameNumber: fSeq)
            cb.commit()
            return true
        }
        renderer.signalFrameCompletion(commandBuffer: cb, frameNumber: fSeq)

        let wallAnimating = encodeWallPass(
            encoder: enc,
            renderer: renderer,
            pipeline: pipeline,
            renderViewportSize: renderViewportSize,
            visibleViewportSize: visibleViewportSize,
            scale: renderScale,
            nowT: presentationTime,
            ringSlot: ringSlot,
            updateSideEffects: true,
            preparedZoomComposite: preparedZoomComp
        )

        enc.endEncoding()
        if useTx {
            cb.commit()
            cb.waitUntilScheduled()
            drawable.present()
        } else {
            cb.present(drawable)
            cb.commit()
        }
        return preAnimating || wallAnimating
    }

    struct PreparedZoomFrameComposite {
        let preparedDraw: MetalWallRenderer.PreparedTwoLayerZoomDraw
        let topTexture: MTLTexture
        let blendAlpha: Float
        let oldShapeRange: Range<Int>
        let oldTextRange: Range<Int>
        let anyFading: Bool
    }

    /// When a two-layer zoom crossfade is active, renders `Wall_new` (cards + overlays at 100% native opacity)
    /// into a transient GPU-only offscreen texture BEFORE opening the main render pass.
    /// Both `Wall_old` and `Wall_new` are packed into the renderer's ring buffer in ONE upload so the main
    /// pass can draw `Wall_old` at 100% opacity and linearly composite `mix(Wall_old, Wall_new, blendAlpha)`
    /// with 0% background bleed strobe, 0% shadow bleed, and 0% dark underlay ghosting in gutters.
    func encodeZoomOffscreenTopLayerIfNeeded(
        commandBuffer cb: MTLCommandBuffer,
        targetTexture: MTLTexture,
        renderer: MetalWallRenderer,
        pipeline: MediaDecodePipeline,
        renderViewportSize: CGSize,
        visibleViewportSize: CGSize? = nil,
        scale: CGFloat,
        nowT: CFTimeInterval,
        ringSlot: Int = 0,
        updateSideEffects: Bool
    ) -> PreparedZoomFrameComposite? {
        guard resizeSession == nil,
              var zs = zoomSession,
              let st = appState,
              let lib = st.libHandle,
              let dw = Self.zoomDissolveAlphaWeights(for: zs, now: nowT),
              let layBot = zs.layoutsByCols[dw.bottomCols],
              let scrollBot64 = zs.scrollYByCols[dw.bottomCols],
              let layTop = zs.layoutsByCols[dw.topCols],
              let scrollTop64 = zs.scrollYByCols[dw.topCols],
              let topTex = renderer.ensureZoomCompositeTexture(
                  width: targetTexture.width,
                  height: targetTexture.height,
                  pixelFormat: targetTexture.pixelFormat
              )
        else { return nil }

        scheduleZoomRungPrebuild(in: &zs, st: st)
        zoomSession = zs

        let isDark = isDarkAppearance
        renderer.isWindowActive = (window == nil) ? true : (window!.isKeyWindow && NSApp.isActive)
        renderer.isHighContrast = cachedIncreaseContrast
        if !updateSideEffects {
            renderer.activeTargetPixelFormat = .bgra8Unorm_srgb
        }
        if updateSideEffects {
            pendingDecodeVisible.removeAll(keepingCapacity: true)
            pendingDecodePrefetch.removeAll(keepingCapacity: true)
        }

        let opt = st.displayOptions
        let isFontTryoutLens = (st.lensState.resolvedLens == .fontTryoutWall)
        let liveFontCache: FontLiveWallCache? = isFontTryoutLens ? ensureFontLiveWallCache() : nil
        let liveFontText: String = isFontTryoutLens ? st.fontLensState.liveText : ""
        let liveFontPt: CGFloat = isFontTryoutLens ? CGFloat(st.fontLensState.pointSize) : 34.0
        let liveFontGen: UInt64 = isFontTryoutLens ? st.fontLensState.generation : 0
        let isLutFilterLens = (st.lensState.resolvedLens == .lutFilterWall)
        let liveLutRenderer: LutWallRenderer? = isLutFilterLens ? st.lutLensState.ensureRenderer(device: pipeline.device) : nil
        let liveLutIntensity: Float = isLutFilterLens ? Float(st.lutLensState.intensity) : 1.0
        let isVideoFilmstripMode = (st.lensState.resolvedLens == .videoWall && st.videoLensState.displayMode == .filmstrip)
        let liveFilmstripCache: VideoFilmstripCache? = isVideoFilmstripMode ? ensureVideoFilmstripCache() : nil

        let visSize = visibleViewportSize ?? renderViewportSize
        let visVwF = Float(max(200.0, visSize.width))
        let visVhF = Float(max(200.0, visSize.height))
        let vw = max(240.0, visVwF)
        let centerX = visVwF * 0.5
        let centerY = visVhF * 0.5
        let gx = Float(opt.gapX)
        let zoomLogSpeed: Float = max(abs(zs.logVelocity), abs(zs.gestureLogVelEMA))
        let zoomRenderedCols: Float = zs.renderedFloatCols
        let zoomFocalItemIdx: UInt32 = zs.anchor.itemIdx
        let decodeBucketCap: Int = zoomLogSpeed > 1.8 ? 512 : 1024
        let maxVisibleEnqueue = max(layBot.cols, layTop.cols) >= 16 ? 1600 : 320

        func cachedOriginalPath(for itemIdx: UInt32) -> String? {
            if let cached = self.fontPathCache[itemIdx] {
                return cached.isEmpty ? nil : cached
            }
            let fetched = lib.originalPath(itemIdx: itemIdx) ?? ""
            if self.fontPathCache.count >= 4096 {
                self.fontPathCache.removeAll(keepingCapacity: true)
            }
            self.fontPathCache[itemIdx] = fetched
            return fetched.isEmpty ? nil : fetched
        }

        func resolveZoomTex(
            rect: TroveCardRectV4,
            desiredBucket: Int,
            sr: SIMD4<Float>,
            lookupByIdx: (UInt32, Int, Int) -> TextureLookupHit?
        ) -> CardTextureBinding? {
            if let filmstripCache = liveFilmstripCache,
               rect.media_kind == MediaKind.video.rawValue,
               rect.w >= 96.0,
               let iid = self.fastItemId(for: rect.item_idx, lib: lib),
               let stripTex = filmstripCache.texture(
                   for: iid,
                   originalPathProvider: { lib.originalPath(itemIdx: rect.item_idx) },
                   allowEnqueue: updateSideEffects
               )
            {
                return CardTextureBinding(
                    texture: stripTex, pixelWidth: stripTex.width, pixelHeight: stripTex.height,
                    atlasUv: SIMD4<Float>(0, 0, 1, 1), uploadedAt: 0.0, isSRGBSource: false
                )
            }
            let desiredPhysPx = max(1, Int((max(sr.z, sr.w) * Float(max(1.0, scale))).rounded()))
            let cardDecodeCap: Int = (zoomLogSpeed <= 1.8 && (rect.item_idx == zoomFocalItemIdx || zoomRenderedCols <= 2.2))
                ? 2048
                : decodeBucketCap
            let decodeBucket = min(desiredBucket, cardDecodeCap)
            let dist = hypotf((sr.x + sr.z * 0.5) - centerX, (sr.y + sr.w * 0.5) - centerY)

            if let fontCache = liveFontCache,
               rect.w >= 48.0,
               (rect.media_kind == MediaKind.font.rawValue || rect.assetDomain == .typography || rect.cardGrammar == .fontSpecimen),
               let fontPath = cachedOriginalPath(for: rect.item_idx)
            {
                let liveTex = updateSideEffects
                    ? (fontCache.texture(forFontPath: fontPath, text: liveFontText, pointSize: liveFontPt, darkMode: isDark, generation: liveFontGen)
                        ?? fontCache.latestTexture(forFontPath: fontPath, darkMode: isDark))
                    : fontCache.latestTexture(forFontPath: fontPath, darkMode: isDark)
                if let liveTex {
                    return CardTextureBinding(
                        texture: liveTex, pixelWidth: liveTex.width, pixelHeight: liveTex.height,
                        atlasUv: SIMD4<Float>(0, 0, 1, 1), uploadedAt: 0.0, isSRGBSource: false
                    )
                }
            }
            if let lutRenderer = liveLutRenderer,
               rect.w >= 48.0,
               (rect.cardGrammar == .lutFilter || rect.renderTraits.contains(.lut3D)),
               let lutPath = cachedOriginalPath(for: rect.item_idx)
            {
                let gradedTex = updateSideEffects
                    ? lutRenderer.gradedTileTexture(forLutPath: lutPath, intensity: liveLutIntensity) { [weak self] in
                        DispatchQueue.main.async { self?.requestRender() }
                    }
                    : lutRenderer.latestGradedTile(forLutPath: lutPath)
                if let gradedTex {
                    return CardTextureBinding(
                        texture: gradedTex, pixelWidth: gradedTex.width, pixelHeight: gradedTex.height,
                        atlasUv: SIMD4<Float>(0, 0, 1, 1), uploadedAt: 0.0, isSRGBSource: false
                    )
                }
            }
            if let hit = lookupByIdx(rect.item_idx, desiredBucket, desiredPhysPx) {
                if updateSideEffects && !hit.isExact && self.pendingDecodeVisible.count < maxVisibleEnqueue {
                    self.pendingDecodeVisible.append(
                        DecodeRequest(rect: rect, bucketPx: decodeBucket, priority: 0, sortScore: dist)
                    )
                }
                return hit.binding
            } else if updateSideEffects && self.pendingDecodeVisible.count < maxVisibleEnqueue {
                self.pendingDecodeVisible.append(
                    DecodeRequest(rect: rect, bucketPx: decodeBucket, priority: 0, sortScore: dist)
                )
            }
            return nil
        }

        let targetUnitW = Self.continuousTargetVisualUnitSize(
            forLogCols: zs.renderedLogCols,
            in: zs.minCols...zs.maxCols,
            vw: vw,
            gx: gx,
            mode: st.layoutMode
        )
        let unitBot = max(1.0, Self.visualUnitSize(forCols: dw.bottomCols, vw: vw, gx: gx, mode: st.layoutMode))
        let unitTop = max(1.0, Self.visualUnitSize(forCols: dw.topCols, vw: vw, gx: gx, mode: st.layoutMode))
        let scaleBot = Self.zoomLayerScale(targetUnitW: targetUnitW, unitSize: unitBot, layerCols: dw.bottomCols, minCols: zs.minCols, maxCols: zs.maxCols)
        let scaleTop = Self.zoomLayerScale(targetUnitW: targetUnitW, unitSize: unitTop, layerCols: dw.topCols, minCols: zs.minCols, maxCols: zs.maxCols)
        let projBot = computeZoomLayerProjection(
            for: layBot,
            scrollY64: scrollBot64,
            scale: scaleBot,
            focal: zs.anchor,
            pinnedToTop: zs.pinnedToTop,
            source: zs.source,
            vw: vw,
            vh: visVhF,
            st: st,
            allowShrinkCentering: false
        )
        let projTop = computeZoomLayerProjection(
            for: layTop,
            scrollY64: scrollTop64,
            scale: scaleTop,
            focal: zs.anchor,
            pinnedToTop: zs.pinnedToTop,
            source: zs.source,
            vw: vw,
            vh: visVhF,
            st: st,
            allowShrinkCentering: false
        )
        let layerA = ZoomLayerPassSpec(
            layout: layBot,
            alpha: 1.0,
            scale: projBot.scale,
            anchorScreen: SIMD2<Float>(projBot.anchorScreenX, projBot.anchorScreenY),
            anchorContent: SIMD2<Float>(projBot.anchorContentX, Float(projBot.anchorContentY64)),
            anchorContentY64: projBot.anchorContentY64,
            extraOffsetX: 0.0,
            excludedItemIdx: nil
        )
        let layerB = ZoomLayerPassSpec(
            layout: layTop,
            alpha: 1.0,
            scale: projTop.scale,
            anchorScreen: SIMD2<Float>(projTop.anchorScreenX, projTop.anchorScreenY),
            anchorContent: SIMD2<Float>(projTop.anchorContentX, Float(projTop.anchorContentY64)),
            anchorContentY64: projTop.anchorContentY64,
            extraOffsetX: 0.0,
            excludedItemIdx: nil
        )

        let preparedDraw: MetalWallRenderer.PreparedTwoLayerZoomDraw = pipeline.beginFrameIndexLookupWithPhysPx(isZooming: true) { lookupByIdx in
            renderer.prepareZoomTwoLayerComposite(
                viewportSize: renderViewportSize,
                backingScale: scale,
                layerA: layerA,
                layerB: layerB,
                mode: st.layoutMode,
                gridFitMode: st.gridFitMode,
                selected: st.selectedItemIndices,
                primarySelectedIndex: st.primarySelectedIndex,
                hovered: hoveredIdx,
                hoverProgress: hoverAnim,
                selectProgress: selectAnim,
                nowTime: nowT,
                cornerRadius: Float(opt.cornerRadius),
                checkerboardMode: opt.checkerboardMode,
                showTriageBadge: opt.showTriageBadge,
                textureForLayerA: { rect, bucket in
                    resolveZoomTex(rect: rect, desiredBucket: bucket, sr: projectCardScreenRect(rect, using: projBot), lookupByIdx: lookupByIdx)
                },
                textureForLayerB: { rect, bucket in
                    resolveZoomTex(rect: rect, desiredBucket: bucket, sr: projectCardScreenRect(rect, using: projTop), lookupByIdx: lookupByIdx)
                }
            )
        }

        // Upload BOTH old & new overlay ranges once before opening the offscreen pass (zero buffer overwrite hazard!)
        renderer.uploadOverlayChromeBuffers(ringSlot: ringSlot)

        let offPass = renderer.makeZoomOffscreenRenderPass(texture: topTex, isDark: isDark)
        defer { renderer.clearZoomOffscreenRenderPassAttachment() }
        guard let offEnc = cb.makeRenderCommandEncoder(descriptor: offPass) else {
            return nil
        }

        let accentLinear = cachedAccentLinear
        renderer.drawPreparedSliceOps(
            encoder: offEnc,
            viewportSize: renderViewportSize,
            backingScale: scale,
            isDark: isDark,
            accentLinear: accentLinear,
            l0ArrayTexture: pipeline.l0ArrayTexture,
            l1ArrayTexture: pipeline.l1ArrayTexture,
            drawOps: preparedDraw.topOps,
            instBuf: preparedDraw.instBuf,
            resBuf: preparedDraw.resBuf,
            marqueeViewportRect: nil,
            isMultiSelect: st.selectedItemIndices.count >= 2
        )
        renderer.encodeOverlayChromePass(
            encoder: offEnc,
            viewportSize: renderViewportSize,
            backingScale: scale,
            isDark: isDark,
            accentLinear: accentLinear,
            textAtlas: textAtlas,
            ringSlot: ringSlot,
            overlayAlpha: 1.0,
            shapeRange: zoomNewOverlayShapeRange,
            textRange: zoomNewOverlayTextRange,
            alreadyUploaded: true
        )
        offEnc.endEncoding()

        return PreparedZoomFrameComposite(
            preparedDraw: preparedDraw,
            topTexture: topTex,
            blendAlpha: dw.topAlpha,
            oldShapeRange: zoomOldOverlayShapeRange,
            oldTextRange: zoomOldOverlayTextRange,
            anyFading: preparedDraw.anyFading
        )
    }

    func encodeWallPass(
        encoder enc: MTLRenderCommandEncoder,
        renderer: MetalWallRenderer,
        pipeline: MediaDecodePipeline,
        renderViewportSize: CGSize,
        visibleViewportSize: CGSize? = nil,
        scale: CGFloat,
        nowT: CFTimeInterval,
        ringSlot: Int = 0,
        updateSideEffects: Bool,
        preparedZoomComposite: PreparedZoomFrameComposite? = nil
    ) -> Bool {
        let isDark = isDarkAppearance
        var stillAnimating = false
        var overlayHandledByZoomComposite = false

        renderer.isWindowActive = (window == nil) ? true : (window!.isKeyWindow && NSApp.isActive)
        renderer.isHighContrast = cachedIncreaseContrast

        if !updateSideEffects {
            // Offscreen snapshot/verify render targets always use `.bgra8Unorm_srgb`
            renderer.activeTargetPixelFormat = .bgra8Unorm_srgb
        }

        if updateSideEffects && preparedZoomComposite == nil {
            pendingDecodeVisible.removeAll(keepingCapacity: true)
            pendingDecodePrefetch.removeAll(keepingCapacity: true)
        }

        if let st = appState, let lay = activeLayout, let lib = st.libHandle {
            let opt = st.displayOptions
            let isFontTryoutLens = (st.lensState.resolvedLens == .fontTryoutWall)
            if !isFontTryoutLens && fontLiveWallCache != nil {
                releaseFontLiveWallCache()
            }
            let liveFontCache: FontLiveWallCache? = isFontTryoutLens ? ensureFontLiveWallCache() : nil
            let liveFontText: String = isFontTryoutLens ? st.fontLensState.liveText : ""
            let liveFontPt: CGFloat = isFontTryoutLens ? CGFloat(st.fontLensState.pointSize) : 34.0
            let liveFontGen: UInt64 = isFontTryoutLens ? st.fontLensState.generation : 0
            let isLutFilterLens = (st.lensState.resolvedLens == .lutFilterWall)
            if !isLutFilterLens && st.lutLensState.currentGpuBytes > 0 {
                st.lutLensState.releaseAll()
            }
            let liveLutRenderer: LutWallRenderer? = isLutFilterLens
                ? st.lutLensState.ensureRenderer(device: pipeline.device)
                : nil
            let liveLutIntensity: Float = isLutFilterLens ? Float(st.lutLensState.intensity) : 1.0
            let isVideoFilmstripMode = (st.lensState.resolvedLens == .videoWall && st.videoLensState.displayMode == .filmstrip)
            if !isVideoFilmstripMode && videoFilmstripCache != nil {
                releaseVideoFilmstripCache()
            }
            let liveFilmstripCache: VideoFilmstripCache? = isVideoFilmstripMode ? ensureVideoFilmstripCache() : nil
            let sy64 = resizeSession.map { Double($0.liveScrollY) } ?? currentScrollY64
            let sy = Float(sy64)
            let timeSinceScroll = nowT - lastScrollTime
            let ballisticScroll = timeSinceScroll < 0.08 && scrollVelocity > 4000.0
            // Keep the display link alive through the capped interval, even if every
            // preview was a cache hit. Its first uncapped tick requests the final detail.
            if ballisticScroll && updateSideEffects { stillAnimating = true }
            let isResizing = (resizeSession != nil)
            let isZooming = (zoomSession != nil)
            // W-4: Velocity-adaptive decode bucket cap (512px on fast flick, 1024px on slow/settling pinch, 2048px for focal/large cards)
            let zoomLogSpeed: Float = zoomSession.map { max(abs($0.logVelocity), abs($0.gestureLogVelEMA)) } ?? 0.0
            let zoomRenderedCols: Float = zoomSession?.renderedFloatCols ?? Float(lay.cols)
            let zoomFocalItemIdx: UInt32? = zoomSession?.anchor.itemIdx
            let decodeBucketCap: Int = {
                if ballisticScroll { return 256 }
                if isResizing { return 512 }
                if isZooming {
                    return zoomLogSpeed > 1.8 ? 512 : 1024
                }
                return 2048
            }()
            let visSize = visibleViewportSize ?? renderViewportSize
            let visVwF = Float(max(200.0, visSize.width))
            let visVhF = Float(max(200.0, visSize.height))
            let centerX = visVwF * 0.5
            let centerY = visVhF * 0.5

            let maxVisibleEnqueue = lay.cols >= 16 ? 1600 : 320
            let marqViewRect: CGRect? = marqueeCurrentContentRect.map { r in
                CGRect(x: r.origin.x, y: r.origin.y - CGFloat(sy), width: r.width, height: r.height)
            }
            let accentLinear = cachedAccentLinear
            let l0Tex = pipeline.l0ArrayTexture
            let l1Tex = pipeline.l1ArrayTexture

            func cachedOriginalPath(for itemIdx: UInt32) -> String? {
                if let cached = self.fontPathCache[itemIdx] {
                    return cached.isEmpty ? nil : cached
                }
                let fetched = lib.originalPath(itemIdx: itemIdx) ?? ""
                if self.fontPathCache.count >= 4096 {
                    self.fontPathCache.removeAll(keepingCapacity: true)
                }
                self.fontPathCache[itemIdx] = fetched
                return fetched.isEmpty ? nil : fetched
            }

            func resolveCardTexture(
                rect: TroveCardRectV4,
                desiredBucket: Int,
                allowVideoSkim: Bool,
                screenX: Float,
                screenY: Float,
                width: Float,
                height: Float,
                lookupByIdx: (UInt32, Int, Int) -> TextureLookupHit?
            ) -> CardTextureBinding? {
                // Video Filmstrip mode (`mode = 7`): bind wide 5-frame horizontal Display P3 contact sheet
                if let filmstripCache = liveFilmstripCache,
                   rect.media_kind == MediaKind.video.rawValue,
                   rect.w >= 96.0,
                   let iid = self.fastItemId(for: rect.item_idx, lib: lib),
                   let stripTex = filmstripCache.texture(
                       for: iid,
                       originalPathProvider: { lib.originalPath(itemIdx: rect.item_idx) },
                       allowEnqueue: updateSideEffects && !ballisticScroll
                   )
                {
                    return CardTextureBinding(
                        texture: stripTex,
                        pixelWidth: stripTex.width,
                        pixelHeight: stripTex.height,
                        atlasUv: SIMD4<Float>(0, 0, 1, 1),
                        uploadedAt: 0.0,
                        isSRGBSource: false
                    )
                }

                // Video hover skim / zero-copy live playback (with BT.709->P3 color space & portrait rotation)
                if allowVideoSkim && !ballisticScroll && (opt.enableVideoSkimming || self.enableHoverLivePlayback) && rect.w >= 56.0 {
                    if rect.media_kind == MediaKind.video.rawValue,
                       let skim = self.hoveredSkim,
                       skim.itemIdx == rect.item_idx,
                       let iid = self.fastItemId(for: rect.item_idx, lib: lib),
                       let sample = self.skimCache?.textureSample(
                           for: iid,
                           progress: skim.progress,
                           originalPathProvider: { lib.originalPath(itemIdx: rect.item_idx) }
                       ) {
                        return CardTextureBinding(
                            texture: sample.texture,
                            pixelWidth: sample.texture.width,
                            pixelHeight: sample.texture.height,
                            atlasUv: SIMD4<Float>(0, 0, 1, 1),
                            uploadedAt: 0.0,
                            isSRGBSource: sample.isSRGBSource,
                            isHDR: sample.texture.pixelFormat == .rgba16Float,
                            rotationQuarterTurns: sample.rotationQuarterTurns
                        )
                    }
                }

                // P1-8 fix: Decouple animated image hover playback from `enableVideoSkimming` toggle!
                if allowVideoSkim && !ballisticScroll && self.enableHoverLivePlayback && rect.w >= 56.0,
                   let animIdx = self.hoveredAnimItemIdx,
                   animIdx == rect.item_idx,
                   let iid = self.fastItemId(for: rect.item_idx, lib: lib),
                   let animTex = self.skimCache?.animatedImageTexture(for: iid)
                {
                    return CardTextureBinding(
                        texture: animTex,
                        pixelWidth: animTex.width,
                        pixelHeight: animTex.height,
                        atlasUv: SIMD4<Float>(0, 0, 1, 1),
                        uploadedAt: 0.0,
                        isSRGBSource: false
                    )
                }

                // Decouple VRAM lookup from background decode cap: ALWAYS pass true desiredBucket & physPx to lookupByIdx
                // so resident 512/1024px Display P3 L2 textures are NEVER downgraded to 244px L1 or 116px L0.
                let desiredPhysPx = max(1, Int((max(width, height) * Float(max(1.0, scale))).rounded()))
                let cardDecodeCap: Int = (isZooming && zoomLogSpeed <= 1.8 && (rect.item_idx == zoomFocalItemIdx || zoomRenderedCols <= 2.2))
                    ? 2048
                    : decodeBucketCap
                let decodeBucket = min(desiredBucket, cardDecodeCap)
                let dist = hypotf((screenX + width * 0.5) - centerX, (screenY + height * 0.5) - centerY)

                let reqDomain = rect.assetDomain
                let reqGrammar = rect.cardGrammar
                let reqTraits = rect.renderTraits

                if let fontCache = liveFontCache,
                   rect.w >= 48.0,
                   (rect.media_kind == MediaKind.font.rawValue || reqDomain == .typography || reqGrammar == .fontSpecimen),
                   let fontPath = cachedOriginalPath(for: rect.item_idx)
                {
                    let liveTex: MTLTexture?
                    if updateSideEffects {
                        liveTex = fontCache.texture(
                            forFontPath: fontPath,
                            text: liveFontText,
                            pointSize: liveFontPt,
                            darkMode: isDark,
                            generation: liveFontGen
                        ) ?? fontCache.latestTexture(forFontPath: fontPath, darkMode: isDark)
                    } else {
                        liveTex = fontCache.latestTexture(forFontPath: fontPath, darkMode: isDark)
                    }
                    if let liveTex {
                        return CardTextureBinding(
                            texture: liveTex,
                            pixelWidth: liveTex.width,
                            pixelHeight: liveTex.height,
                            atlasUv: SIMD4<Float>(0, 0, 1, 1),
                            uploadedAt: 0.0,
                            isSRGBSource: false
                        )
                    }
                }

                if let lutRenderer = liveLutRenderer,
                   rect.w >= 48.0,
                   (reqGrammar == .lutFilter || reqTraits.contains(.lut3D)),
                   let lutPath = cachedOriginalPath(for: rect.item_idx)
                {
                    let gradedTex: MTLTexture?
                    if updateSideEffects {
                        gradedTex = lutRenderer.gradedTileTexture(
                            forLutPath: lutPath,
                            intensity: liveLutIntensity
                        ) { [weak self] in
                            DispatchQueue.main.async {
                                self?.requestRender()
                            }
                        }
                    } else {
                        gradedTex = lutRenderer.latestGradedTile(forLutPath: lutPath)
                    }
                    if let gradedTex {
                        return CardTextureBinding(
                            texture: gradedTex,
                            pixelWidth: gradedTex.width,
                            pixelHeight: gradedTex.height,
                            atlasUv: SIMD4<Float>(0, 0, 1, 1),
                            uploadedAt: 0.0,
                            isSRGBSource: false
                        )
                    }
                }

                if let hit = lookupByIdx(rect.item_idx, desiredBucket, desiredPhysPx) {
                    if updateSideEffects && !hit.isExact && self.pendingDecodeVisible.count < maxVisibleEnqueue {
                        self.pendingDecodeVisible.append(
                            DecodeRequest(rect: rect, bucketPx: decodeBucket, priority: 0, sortScore: dist)
                        )
                    }
                    return hit.binding
                } else if updateSideEffects && self.pendingDecodeVisible.count < maxVisibleEnqueue {
                    self.pendingDecodeVisible.append(
                        DecodeRequest(rect: rect, bucketPx: decodeBucket, priority: 0, sortScore: dist)
                    )
                }
                return nil
            }

            if let rs = resizeSession {
                let useOverrides = rs.useSpringMorph && !rectOverridesScratch.isEmpty
                let useAlphas = useOverrides && !resizeSpringAlphaScratch.isEmpty
                let anyFading = pipeline.beginFrameIndexLookupWithPhysPx(isZooming: false) { lookupByIdx in
                    renderer.encodePass(
                        encoder: enc,
                        viewportSize: renderViewportSize,
                        backingScale: scale,
                        scrollY: sy,
                        layout: rs.currentLayout,
                        mode: st.layoutMode,
                        gridFitMode: st.gridFitMode,
                        isDark: isDark,
                        accentLinear: accentLinear,
                        selected: st.selectedItemIndices,
                        primarySelectedIndex: st.primarySelectedIndex,
                        hovered: hoveredIdx,
                        hoverProgress: hoverAnim,
                        selectProgress: selectAnim,
                        marqueeViewportRect: marqViewRect,
                        nowTime: nowT,
                        cornerRadius: Float(opt.cornerRadius),
                        checkerboardMode: opt.checkerboardMode,
                        showTriageBadge: opt.showTriageBadge,
                        rectOverrides: useOverrides ? rectOverridesScratch : nil,
                        cardAlphaOverrides: useAlphas ? resizeSpringAlphaScratch : nil,
                        skimProgress: nil,
                        l0ArrayTexture: l0Tex,
                        l1ArrayTexture: l1Tex,
                        textureForCard: { rect, bucket in
                            if useOverrides, let ov = rectOverridesScratch[rect.item_idx] {
                                return resolveCardTexture(
                                    rect: rect, desiredBucket: bucket, allowVideoSkim: false,
                                    screenX: ov.x, screenY: ov.y - sy, width: ov.z, height: ov.w,
                                    lookupByIdx: lookupByIdx
                                )
                            }
                            return resolveCardTexture(
                                rect: rect, desiredBucket: bucket, allowVideoSkim: false,
                                screenX: rect.x, screenY: Float(rect.y - Double(sy)), width: rect.w, height: rect.h,
                                lookupByIdx: lookupByIdx
                            )
                        }
                    )
                }
                if updateSideEffects && anyFading { stillAnimating = true }
            } else if var zs = zoomSession {
                if let comp = preparedZoomComposite {
                    // True GPU linear wall-to-wall composite:
                    // 1. Draw `Wall_old` cards + overlays at 100% native opacity into the main drawable.
                    // 2. Blend offscreen `Wall_new` (`comp.topTexture`) over `Wall_old` with exact `blendAlpha`:
                    //    `Final = (1 - t) * Wall_old + t * Wall_new` -> 0% shadow bleed, 0% dark gutter residue, 0% strobe!
                    renderer.drawPreparedSliceOps(
                        encoder: enc,
                        viewportSize: renderViewportSize,
                        backingScale: scale,
                        isDark: isDark,
                        accentLinear: accentLinear,
                        l0ArrayTexture: l0Tex,
                        l1ArrayTexture: l1Tex,
                        drawOps: comp.preparedDraw.bottomOps,
                        instBuf: comp.preparedDraw.instBuf,
                        resBuf: comp.preparedDraw.resBuf,
                        marqueeViewportRect: marqViewRect,
                        isMultiSelect: st.selectedItemIndices.count >= 2
                    )
                    renderer.encodeOverlayChromePass(
                        encoder: enc,
                        viewportSize: renderViewportSize,
                        backingScale: scale,
                        isDark: isDark,
                        accentLinear: accentLinear,
                        textAtlas: textAtlas,
                        ringSlot: ringSlot,
                        overlayAlpha: 1.0,
                        shapeRange: comp.oldShapeRange,
                        textRange: comp.oldTextRange,
                        alreadyUploaded: true
                    )
                    renderer.encodeZoomCompositeBlendPass(
                        encoder: enc,
                        sourceTexture: comp.topTexture,
                        blendAlpha: comp.blendAlpha
                    )
                    overlayHandledByZoomComposite = true
                    if updateSideEffects {
                        let logMin = logf(Float(max(1, zs.minCols)))
                        let logMax = logf(Float(max(zs.minCols, zs.maxCols)))
                        let clampedTgtFC = expf(min(logMax, max(logMin, zs.targetLogCols)))
                        let (tgtLo, tgtHi) = Self.bracketRungs(for: clampedTgtFC, in: zs.minCols...zs.maxCols)
                        let prefCols = zs.targetLogCols > zs.renderedLogCols ? tgtHi : tgtLo
                        if let tgtLay = zs.layoutsByCols[prefCols],
                           let tgtSY64 = zs.scrollYByCols[prefCols]
                        {
                            pipeline.beginFrameIndexLookupWithPhysPx(isZooming: true) { lookupByIdx in
                                tgtLay.visitVisibleRectsV4(minY: tgtSY64 - 120.0, maxY: tgtSY64 + Double(visVhF) + 120.0) { _, rT in
                                    guard self.pendingDecodePrefetch.count < 140 else { return false }
                                    guard rT.has_thumb != 0 else { return true }
                                    let desiredB = TextureKey.bucket(forDisplayMaxSide: max(rT.w, rT.h), backingScale: scale, l0CellPx: pipeline.l0CellPx)
                                    let physT = max(1, Int((max(rT.w, rT.h) * Float(max(1.0, scale))).rounded()))
                                    let prefB = min(desiredB, decodeBucketCap)
                                    if lookupByIdx(rT.item_idx, desiredB, physT)?.isExact != true {
                                        let distT = hypotf((rT.x + rT.w * 0.5) - centerX, (Float(rT.y - tgtSY64) + rT.h * 0.5) - centerY)
                                        self.pendingDecodePrefetch.append(
                                            DecodeRequest(rect: rT, bucketPx: prefB, priority: 1, sortScore: distT)
                                        )
                                    }
                                    return true
                                }
                            }
                        }
                        if comp.anyFading {
                            stillAnimating = true
                        }
                    }
                } else {
                scheduleZoomRungPrebuild(in: &zs, st: st)
                zoomSession = zs
                let vw = max(240.0, visVwF)
                let gx = Float(st.displayOptions.gapX)
                let targetUnitW = Self.continuousTargetVisualUnitSize(
                    forLogCols: zs.renderedLogCols,
                    in: zs.minCols...zs.maxCols,
                    vw: vw,
                    gx: gx,
                    mode: st.layoutMode
                )

                if let layIn = zs.layoutsByCols[zs.displayedCols],
                   let scrollIn64 = zs.scrollYByCols[zs.displayedCols]
                {
                    let scaleIn = activeDisplayedZoomScale(for: zs, vw: vw, st: st)
                    let projIn = computeZoomLayerProjection(
                        for: layIn,
                        scrollY64: scrollIn64,
                        scale: scaleIn,
                        focal: zs.anchor,
                        pinnedToTop: zs.pinnedToTop,
                        source: zs.source,
                        vw: vw,
                        vh: visVhF,
                        st: st
                    )

                    let layerA: ZoomLayerPassSpec
                    let layerB: ZoomLayerPassSpec?
                    let projAForTex: ZoomLayerProjection
                    let projBForTex: ZoomLayerProjection

                    if let dw = Self.zoomDissolveAlphaWeights(for: zs, now: nowT),
                       let layBot = zs.layoutsByCols[dw.bottomCols],
                       let scrollBot64 = zs.scrollYByCols[dw.bottomCols],
                       let layTop = zs.layoutsByCols[dw.topCols],
                       let scrollTop64 = zs.scrollYByCols[dw.topCols]
                    {
                        let unitBot = max(1.0, Self.visualUnitSize(forCols: dw.bottomCols, vw: vw, gx: gx, mode: st.layoutMode))
                        let unitTop = max(1.0, Self.visualUnitSize(forCols: dw.topCols, vw: vw, gx: gx, mode: st.layoutMode))
                        let scaleBot = Self.zoomLayerScale(targetUnitW: targetUnitW, unitSize: unitBot, layerCols: dw.bottomCols, minCols: zs.minCols, maxCols: zs.maxCols)
                        let scaleTop = Self.zoomLayerScale(targetUnitW: targetUnitW, unitSize: unitTop, layerCols: dw.topCols, minCols: zs.minCols, maxCols: zs.maxCols)
                        let projBot = computeZoomLayerProjection(
                            for: layBot,
                            scrollY64: scrollBot64,
                            scale: scaleBot,
                            focal: zs.anchor,
                            pinnedToTop: zs.pinnedToTop,
                            source: zs.source,
                            vw: vw,
                            vh: visVhF,
                            st: st,
                            allowShrinkCentering: false
                        )
                        let projTop = computeZoomLayerProjection(
                            for: layTop,
                            scrollY64: scrollTop64,
                            scale: scaleTop,
                            focal: zs.anchor,
                            pinnedToTop: zs.pinnedToTop,
                            source: zs.source,
                            vw: vw,
                            vh: visVhF,
                            st: st,
                            allowShrinkCentering: false
                        )
                        layerA = ZoomLayerPassSpec(
                            layout: layBot,
                            alpha: dw.bottomAlpha,
                            scale: projBot.scale,
                            anchorScreen: SIMD2<Float>(projBot.anchorScreenX, projBot.anchorScreenY),
                            anchorContent: SIMD2<Float>(projBot.anchorContentX, Float(projBot.anchorContentY64)),
                            anchorContentY64: projBot.anchorContentY64,
                            extraOffsetX: 0.0,
                            excludedItemIdx: nil
                        )
                        layerB = ZoomLayerPassSpec(
                            layout: layTop,
                            alpha: dw.topAlpha,
                            scale: projTop.scale,
                            anchorScreen: SIMD2<Float>(projTop.anchorScreenX, projTop.anchorScreenY),
                            anchorContent: SIMD2<Float>(projTop.anchorContentX, Float(projTop.anchorContentY64)),
                            anchorContentY64: projTop.anchorContentY64,
                            extraOffsetX: 0.0,
                            excludedItemIdx: nil
                        )
                        projAForTex = projBot
                        projBForTex = projTop
                    } else {
                        // Single 100%-opaque layer: pure continuous optical zoom with zero per-card alpha drop!
                        layerA = ZoomLayerPassSpec(
                            layout: layIn,
                            alpha: 1.0,
                            scale: projIn.scale,
                            anchorScreen: SIMD2<Float>(projIn.anchorScreenX, projIn.anchorScreenY),
                            anchorContent: SIMD2<Float>(projIn.anchorContentX, Float(projIn.anchorContentY64)),
                            anchorContentY64: projIn.anchorContentY64,
                            extraOffsetX: 0.0,
                            excludedItemIdx: nil
                        )
                        layerB = nil
                        projAForTex = projIn
                        projBForTex = projIn
                    }

                    let anyFading = pipeline.beginFrameIndexLookupWithPhysPx(isZooming: true) { lookupByIdx in
                        let fading = renderer.encodeZoomCrossfadePass(
                            encoder: enc,
                            viewportSize: renderViewportSize,
                            backingScale: scale,
                            layerA: layerA,
                            layerB: layerB,
                            focalCard: nil,
                            mode: st.layoutMode,
                            gridFitMode: st.gridFitMode,
                            isDark: isDark,
                            accentLinear: accentLinear,
                            selected: st.selectedItemIndices,
                            primarySelectedIndex: st.primarySelectedIndex,
                            hovered: hoveredIdx,
                            hoverProgress: hoverAnim,
                            selectProgress: selectAnim,
                            marqueeViewportRect: marqViewRect,
                            nowTime: nowT,
                            cornerRadius: Float(opt.cornerRadius),
                            checkerboardMode: opt.checkerboardMode,
                            showTriageBadge: opt.showTriageBadge,
                            skimProgress: nil,
                            l0ArrayTexture: l0Tex,
                            l1ArrayTexture: l1Tex,
                            textureForLayerA: { rect, bucket in
                                let sr = projectCardScreenRect(rect, using: projAForTex)
                                return resolveCardTexture(
                                    rect: rect, desiredBucket: bucket, allowVideoSkim: false,
                                    screenX: sr.x, screenY: sr.y, width: sr.z, height: sr.w,
                                    lookupByIdx: lookupByIdx
                                )
                            },
                            textureForLayerB: { rect, bucket in
                                let sr = projectCardScreenRect(rect, using: projBForTex)
                                return resolveCardTexture(
                                    rect: rect, desiredBucket: bucket, allowVideoSkim: false,
                                    screenX: sr.x, screenY: sr.y, width: sr.z, height: sr.w,
                                    lookupByIdx: lookupByIdx
                                )
                            }
                        )

                        if updateSideEffects {
                            let logMin = logf(Float(max(1, zs.minCols)))
                            let logMax = logf(Float(max(zs.minCols, zs.maxCols)))
                            let clampedTgtFC = expf(min(logMax, max(logMin, zs.targetLogCols)))
                            let (tgtLo, tgtHi) = Self.bracketRungs(for: clampedTgtFC, in: zs.minCols...zs.maxCols)
                            let prefCols = zs.targetLogCols > zs.renderedLogCols ? tgtHi : tgtLo
                            if let tgtLay = zs.layoutsByCols[prefCols],
                               let tgtSY64 = zs.scrollYByCols[prefCols]
                            {
                                tgtLay.visitVisibleRectsV4(minY: tgtSY64 - 120.0, maxY: tgtSY64 + Double(visVhF) + 120.0) { _, rT in
                                    guard self.pendingDecodePrefetch.count < 140 else { return false }
                                    guard rT.has_thumb != 0 else { return true }
                                    let desiredB = TextureKey.bucket(forDisplayMaxSide: max(rT.w, rT.h), backingScale: scale, l0CellPx: pipeline.l0CellPx)
                                    let physT = max(1, Int((max(rT.w, rT.h) * Float(max(1.0, scale))).rounded()))
                                    let prefB = min(desiredB, decodeBucketCap)
                                    if lookupByIdx(rT.item_idx, desiredB, physT)?.isExact != true {
                                        let distT = hypotf((rT.x + rT.w * 0.5) - centerX, (Float(rT.y - tgtSY64) + rT.h * 0.5) - centerY)
                                        self.pendingDecodePrefetch.append(
                                            DecodeRequest(rect: rT, bucketPx: prefB, priority: 1, sortScore: distT)
                                        )
                                    }
                                    return true
                                }
                            }
                        }
                        return fading
                    }
                    if updateSideEffects && anyFading {
                        stillAnimating = true
                    }
                }
                }
            } else {
                let effectiveSkimProgress: (itemIdx: UInt32, progress: Float)? = {
                    if let hs = hoveredSkim { return hs }
                    if let av = AudioHoverPreviewController.shared.visualState,
                       av.isPlaying || av.isDwelling || av.scrubFraction != nil
                    {
                        return (UInt32(av.itemIdx), max(0.01, min(1.0, av.scrubFraction ?? av.progress)))
                    }
                    return nil
                }()
                let anyFading = pipeline.beginFrameIndexLookupWithPhysPx(isZooming: false) { lookupByIdx in
                    let fading = renderer.encodePass(
                        encoder: enc,
                        viewportSize: renderViewportSize,
                        backingScale: scale,
                        scrollY: sy,
                        scrollY64: sy64,
                        layout: lay,
                        mode: st.layoutMode,
                        gridFitMode: st.gridFitMode,
                        isDark: isDark,
                        accentLinear: accentLinear,
                        selected: st.selectedItemIndices,
                        primarySelectedIndex: st.primarySelectedIndex,
                        hovered: hoveredIdx,
                        hoverProgress: hoverAnim,
                        selectProgress: selectAnim,
                        marqueeViewportRect: marqViewRect,
                        nowTime: nowT,
                        cornerRadius: Float(opt.cornerRadius),
                        checkerboardMode: opt.checkerboardMode,
                        showTriageBadge: opt.showTriageBadge,
                        rectOverrides: rectOverridesScratch.isEmpty ? nil : rectOverridesScratch,
                        skimProgress: effectiveSkimProgress,
                        l0ArrayTexture: l0Tex,
                        l1ArrayTexture: l1Tex,
                        textureForCard: { rect, bucket in
                            let ov = rectOverridesScratch[rect.item_idx]
                            let cx = ov?.x ?? rect.x
                            let cy64 = ov.map { Double($0.y) } ?? rect.y
                            let cw = ov?.z ?? rect.w
                            let ch = ov?.w ?? rect.h
                            return resolveCardTexture(
                                rect: rect, desiredBucket: bucket, allowVideoSkim: true,
                                screenX: cx, screenY: Float(cy64 - sy64), width: cw, height: ch,
                                lookupByIdx: lookupByIdx
                            )
                        }
                    )

                    if updateSideEffects {
                        planScrollPrefetch(layout: lay, top: sy64, height: Double(visVhF),
                                           scale: scale, cell: pipeline.l0CellPx, cap: decodeBucketCap,
                                           lookup: lookupByIdx)
                    }

                    return fading
                }

                if updateSideEffects && anyFading {
                    stillAnimating = true
                }
            }

            // Draw pre-populated & already-blitted GPU Overlay Chrome:
            // - Both zoom and settled normal wall passes bake per-element chrome fade (`overlayChromeAlpha`)
            //   into badges/captions while keeping section headers & virtual card bodies rock-solid at 1.0
            //   (ZERO commit-frame brightness drop on virtual cards!).
            // - During resize, section headers glide cleanly at 0.90.
            let activeOverlayAlpha: Float = (resizeSession != nil) ? 0.90 : 1.0
            if !overlayHandledByZoomComposite && activeOverlayAlpha > 0.01 {
                renderer.encodeOverlayChromePass(
                    encoder: enc,
                    viewportSize: renderViewportSize,
                    backingScale: scale,
                    isDark: isDark,
                    accentLinear: accentLinear,
                    textAtlas: textAtlas,
                    ringSlot: ringSlot,
                    overlayAlpha: activeOverlayAlpha
                )
            }

            if updateSideEffects && (!pendingDecodeVisible.isEmpty || !pendingDecodePrefetch.isEmpty) {
                pipeline.submitBatch(
                    visible: pendingDecodeVisible,
                    prefetch: pendingDecodePrefetch,
                    lib: lib,
                    preservePendingVisibleL2: isResizing || isZooming
                )
            }
        }

        return stillAnimating
    }
}
