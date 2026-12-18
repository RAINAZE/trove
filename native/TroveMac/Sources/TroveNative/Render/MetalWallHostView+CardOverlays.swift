import AppKit
import CTroveFFI
import Foundation
import Metal
import ObjectiveC.runtime
import QuartzCore

extension MetalWallHostView {
    private static let badgeExtCacheFlag: UInt64 = 0x80
    private static let starBadgeStrings: [String] = ["", "★", "★★", "★★★", "★★★★", "★★★★★"]
    private static let stackBadgeStrings: [String] = (0...32).map { "⧉ \($0)" }

    private static func extractUppercaseExt(fromPath path: String) -> String? {
        let fname = path.split(separator: "/").last ?? Substring(path)
        guard let dot = fname.lastIndex(of: "."), dot != fname.startIndex else { return nil }
        let ext = fname[fname.index(after: dot)...]
        guard !ext.isEmpty, ext.count <= 10 else { return nil }
        return ext.uppercased()
    }

    private func cachedUppercaseExt(for itemIdx: UInt32, lib: TroveLibraryHandle) -> String? {
        let key = (UInt64(itemIdx) << 8) | Self.badgeExtCacheFlag
        if let hit = captionCache.get(key) {
            return hit.isEmpty ? nil : hit
        }
        let resolved: String
        if let path = lib.originalPath(itemIdx: itemIdx),
           let ext = Self.extractUppercaseExt(fromPath: path)
        {
            resolved = ext
        } else if let ext = lib.itemBrief(itemIdx: itemIdx)?.ext
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased(),
            !ext.isEmpty
        {
            resolved = ext
        } else {
            resolved = ""
        }
        captionCache.set(key, value: resolved)
        return resolved.isEmpty ? nil : resolved
    }

    static func cardBadgeText(for r: TroveCardRect, ext: String? = nil) -> String? {
        if (r.flags & 1) != 0 { return TroveL10n.t("wall.badge.missing", fallback: "缺失") }
        if r.media_kind == MediaKind.video.rawValue {
            if r.duration > 0.5 { return "▶ \(TroveFormat.duration(Double(r.duration)))" }
            return "VIDEO"
        }
        if (r.flags & 2) != 0 { return "GIF" }
        let normalizedExt = ext?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let validExt = (normalizedExt?.isEmpty == false) ? normalizedExt : nil
        if r.media_kind == MediaKind.raw.rawValue { return validExt ?? "RAW" }
        if r.media_kind == MediaKind.design.rawValue { return validExt ?? "DESIGN" }
        if r.media_kind == MediaKind.audio.rawValue { return validExt ?? "AUDIO" }
        if r.media_kind == MediaKind.font.rawValue { return validExt ?? "FONT" }
        if r.media_kind == MediaKind.doc.rawValue { return validExt ?? "DOC" }
        return nil
    }

    private func probeAnimatedAsyncIfNeeded(itemIdx: UInt32, lib: TroveLibraryHandle) {
        guard animatedProbeCache[itemIdx] == nil, animatedProbeInFlight.insert(itemIdx).inserted else { return }
        guard let path = lib.originalPath(itemIdx: itemIdx),
              !path.isEmpty,
              !ICloudPlatformService.isDataless(path: path)
        else {
            animatedProbeInFlight.remove(itemIdx)
            animatedProbeCache[itemIdx] = false
            return
        }
        let revSnapshot = lastRenderedRev
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let isAnim = MediaImageDecoder.imageFrameCount(atPath: path) > 1
            DispatchQueue.main.async {
                guard let self, self.lastRenderedRev == revSnapshot else { return }
                self.animatedProbeInFlight.remove(itemIdx)
                if self.animatedProbeCache.count > 8192 {
                    self.animatedProbeCache.removeAll(keepingCapacity: true)
                }
                self.animatedProbeCache[itemIdx] = isAnim
                self.requestRender()
            }
        }
    }

    private func resolvedCardBadgeText(for r: TroveCardRectV4, lib: TroveLibraryHandle) -> String? {
        if (r.flags & 1) != 0 { return TroveL10n.t("wall.badge.missing", fallback: "缺失") }
        let isHDR = (r.media_flags & TroveMediaFlags.hdr) != 0
        if r.media_kind == MediaKind.video.rawValue {
            return r.duration > 0.5 ? "▶ \(TroveFormat.duration(Double(r.duration)))" : "VIDEO"
        }
        // O(1) zero-FFI extension resolution via Rust `ext_code` table (only falls back on legacy V3 where ext_code==0)
        let ext = TroveExtCodeTable.uppercasedExt(for: r.ext_code)
            ?? (r.ext_code == 0 ? cachedUppercaseExt(for: r.item_idx, lib: lib) : nil)

        // True multi-frame animation detection from Rust `MEDIA_FLAG_ANIMATED` (static WebP never gets false "GIF"!)
        if (r.media_flags & TroveMediaFlags.animated) != 0 {
            if ext == "PNG" || ext == "APNG" { return "APNG" }
            if ext == "WEBP" { return "WEBP" }
            if ext == "AVIF" { return "AVIF" }
            return ext ?? "GIF"
        }
        if (r.flags & 2) != 0 {
            if ext == "GIF" {
                return "GIF"
            }
            // For V4 layouts, `ext_code != 0` means Rust probed `media_flags`: static WebP stays unbadged
            // unless an async fallback probe explicitly confirms multi-frame animation (e.g. legacy Eagle cache).
            if let confirmedAnim = animatedProbeCache[r.item_idx] {
                if confirmedAnim {
                    return ext == "PNG" ? "APNG" : (ext ?? "ANIM")
                }
                return isHDR ? "HDR" : nil
            }
            if r.ext_code == 0 {
                probeAnimatedAsyncIfNeeded(itemIdx: r.item_idx, lib: lib)
            }
            return isHDR ? "HDR" : nil
        }

        if (r.media_flags & TroveMediaFlags.raw) != 0 || r.media_kind == MediaKind.raw.rawValue {
            let tag = ext ?? "RAW"
            return isHDR ? "\(tag) · HDR" : tag
        }
        switch r.media_kind {
        case MediaKind.design.rawValue:
            return ext ?? "DESIGN"
        case MediaKind.audio.rawValue:
            return ext ?? "AUDIO"
        case MediaKind.font.rawValue:
            return ext ?? "FONT"
        case MediaKind.doc.rawValue:
            return ext ?? "DOC"
        case MediaKind.model3d.rawValue:
            return ext ?? "3D"
        default:
            if r.isVirtual {
                switch r.cardGrammar {
                case .typoText: return "PROMPT"
                case .codeSnippet: return "CODE"
                case .swatchAtom: return "SWATCH"
                case .archiveContainer: return "WEB"
                default: break
                }
            }
            return isHDR ? "HDR" : nil
        }
    }

    /// Emits already-shaped glyph quads with zero redundant `textAtlas.shapedQuads` calls.
    @inline(__always)
    private func emitShapedQuads(
        _ shaped: ShapedTextQuads,
        originX: Float,
        originY: Float,
        color: SIMD4<Float>,
        clipTop: Float,
        clipBottom: Float,
        renderer: MetalWallRenderer
    ) {
        for q in shaped.quads {
            let qColor = q.isColor ? SIMD4<Float>(1.0, 1.0, 1.0, color.w) : color
            renderer.appendOverlayText(
                OverlayTextInstance(
                    rect: SIMD4<Float>(
                        originX + Float(q.offsetPt.x),
                        originY + Float(q.offsetPt.y),
                        Float(q.sizePt.width),
                        Float(q.sizePt.height)
                    ),
                    uvRect: q.uvRect,
                    color: qColor,
                    params: SIMD4<Float>(clipTop, clipBottom, q.isColor ? 1.0 : 0.0, 0.0)
                )
            )
        }
    }

    /// Emits a rounded overlay pill shape together with its pre-shaped glyph quads (single shape pass).
    @inline(__always)
    func emitBadgePill(
        _ shaped: ShapedTextQuads,
        rect: SIMD4<Float>,
        fillColor: SIMD4<Float>,
        strokeColor: SIMD4<Float>,
        cornerRadius: Float = 5.5,
        strokeWidth: Float = 0.0,
        textColor: SIMD4<Float>,
        centerHorizontally: Bool = true,
        leftPadding: Float = 5.0,
        clipTop: Float,
        clipBottom: Float,
        renderer: MetalWallRenderer
    ) {
        renderer.appendOverlayShape(
            OverlayShapeInstance(
                rect: rect,
                fillColor: fillColor,
                strokeColor: strokeColor,
                params: SIMD4<Float>(cornerRadius, strokeWidth, 0.0, clipTop)
            )
        )
        let textX = centerHorizontally
            ? (rect.x + (rect.z - Float(shaped.totalSizePt.width)) * 0.5)
            : (rect.x + leftPadding)
        let textY = rect.y + (rect.w - Float(shaped.totalSizePt.height)) * 0.5
        emitShapedQuads(
            shaped,
            originX: textX,
            originY: textY,
            color: textColor,
            clipTop: clipTop,
            clipBottom: clipBottom,
            renderer: renderer
        )
    }

    @inline(__always)
    private static func quantizedTextMaxWidth(_ width: Float, step: Float = 4.0) -> CGFloat {
        CGFloat(max(12.0, floor(width / step) * step))
    }

    @inline(__always)
    private static func withScaledAlpha(_ color: SIMD4<Float>, _ mul: Float) -> SIMD4<Float> {
        SIMD4<Float>(color.x, color.y, color.z, color.w * mul)
    }

    /// Emits positioned glyph-level `OverlayTextInstance` quads (supporting R8 grayscale + RGBA8 color Emoji/symbols).
    @discardableResult
    private func emitGlyphText(
        renderer: MetalWallRenderer,
        textAtlas: WallGpuTextAtlas,
        text: String,
        fontKind: TextFontKind,
        originX: Float,
        originY: Float,
        maxWidthPt: CGFloat,
        scale: CGFloat,
        maxLines: Int = 1,
        centered: Bool = false,
        color: SIMD4<Float>,
        clipTop: Float,
        clipBottom: Float,
        frameSeq: UInt64
    ) -> CGSize? {
        let qMaxW = CGFloat(max(12.0, floor(Double(maxWidthPt) / 4.0) * 4.0))
        guard let shaped = textAtlas.shapedQuads(
            text: text,
            fontKind: fontKind,
            maxWidthPt: qMaxW,
            scale: scale,
            maxLines: maxLines,
            centered: centered,
            currentFrame: frameSeq
        ) else { return nil }
        emitShapedQuads(
            shaped,
            originX: originX,
            originY: originY,
            color: color,
            clipTop: clipTop,
            clipBottom: clipBottom,
            renderer: renderer
        )
        return shaped.totalSizePt
    }

    /// Shared single-shape section header renderer used by both normal wall overlays and zoom/resize transitions.
    private func emitSectionHeaders(
        renderer: MetalWallRenderer,
        textAtlas: WallGpuTextAtlas,
        sections: [LayoutSectionHeader],
        viewportSize: CGSize,
        scale: CGFloat,
        isDark: Bool,
        frameSeq fSeq: UInt64,
        hoverKey: String?,
        alphaMul: Float = 1.0,
        sectionY: (LayoutSectionHeader) -> Float
    ) {
        guard alphaMul > 0.01 else { return }
        let vw = Float(max(1.0, viewportSize.width))
        let vh = Float(max(1.0, viewportSize.height))
        let clipTop = Float(topContentInset)
        let zeroCol = SIMD4<Float>(0, 0, 0, 0)
        let lineCol = Self.withScaledAlpha(isDark ? SIMD4<Float>(1, 1, 1, 0.10) : SIMD4<Float>(0, 0, 0, 0.08), alphaMul)
        let hoverPillCol = Self.withScaledAlpha(isDark ? SIMD4<Float>(1, 1, 1, 0.075) : SIMD4<Float>(0, 0, 0, 0.055), alphaMul)
        let titleCol = Self.withScaledAlpha(isDark ? SIMD4<Float>(0.95, 0.95, 0.97, 0.94) : SIMD4<Float>(0.015, 0.015, 0.02, 0.92), alphaMul)
        let subCol = Self.withScaledAlpha(isDark ? SIMD4<Float>(0.55, 0.56, 0.58, 0.78) : SIMD4<Float>(0.15, 0.16, 0.18, 0.78), alphaMul)
        let width = max(120.0, vw - 32.0)
        let titleMaxW = Self.quantizedTextMaxWidth(max(60.0, width - 108.0))

        let first = sections.firstSectionIndex { sectionY($0) + $0.h < -8 }
        for s in sections[first...] {
            let secY = sectionY(s)
            if secY > vh + 40 { break }
            if let hoverKey, hoverKey == s.key {
                renderer.appendOverlayShape(
                    OverlayShapeInstance(
                        rect: SIMD4<Float>(10.0, secY + 2.0, max(132.0, vw - 20.0), max(16.0, s.h - 5.0)),
                        fillColor: hoverPillCol,
                        strokeColor: zeroCol,
                        params: SIMD4<Float>(8.0, 0.0, 0.0, clipTop)
                    )
                )
            }
            renderer.appendOverlayShape(
                OverlayShapeInstance(
                    rect: SIMD4<Float>(16.0, secY + s.h - 1.0, width, 1.0),
                    fillColor: lineCol,
                    strokeColor: zeroCol,
                    params: SIMD4<Float>(0.0, 0.0, 3.0, clipTop)
                )
            )
            let chev = s.collapsed ? "▶" : "▼"
            if let shapedC = textAtlas.shapedQuads(text: chev, fontKind: .sectionChevron, maxWidthPt: 16, scale: scale, currentFrame: fSeq) {
                emitShapedQuads(shapedC, originX: 18.0, originY: secY + (s.h - Float(shapedC.totalSizePt.height)) * 0.5, color: subCol, clipTop: clipTop, clipBottom: vh, renderer: renderer)
            }
            if let shapedT = textAtlas.shapedQuads(text: s.label, fontKind: .sectionTitle, maxWidthPt: titleMaxW, scale: scale, currentFrame: fSeq) {
                emitShapedQuads(shapedT, originX: 38.0, originY: secY + (s.h - Float(shapedT.totalSizePt.height)) * 0.5, color: titleCol, clipTop: clipTop, clipBottom: vh, renderer: renderer)
            }
            let cntStr = TroveL10n.f("wall.section.item_count", fallback: "%d 项", s.itemCount)
            if let shapedCnt = textAtlas.shapedQuads(text: cntStr, fontKind: .sectionCount, maxWidthPt: 76, scale: scale, currentFrame: fSeq) {
                let cx = vw - 16.0 - Float(shapedCnt.totalSizePt.width)
                emitShapedQuads(shapedCnt, originX: cx, originY: secY + (s.h - Float(shapedCnt.totalSizePt.height)) * 0.5, color: subCol, clipTop: clipTop, clipBottom: vh, renderer: renderer)
            }
        }
    }

    /// Preserves smooth, transformed section headers during active Zoom / Resize sessions.
    func prepareTransitionSectionHeadersBeforeBlit(
        renderer: MetalWallRenderer,
        layout: TroveLayoutHandle,
        scrollY sy: Float,
        scaleY: Float,
        anchorScreenY: Float,
        anchorContentY: Float,
        viewportSize: CGSize,
        scale: CGFloat,
        isDark: Bool,
        frameSeq: UInt64
    ) {
        let sections = layout.sections
        guard !sections.isEmpty, let textAtlas else {
            renderer.beginOverlayChromeCollection()
            return
        }
        let useScale = abs(scaleY - 1.0) > 0.001
        let emitPass = {
            renderer.beginOverlayChromeCollection()
            self.emitSectionHeaders(
                renderer: renderer,
                textAtlas: textAtlas,
                sections: sections,
                viewportSize: viewportSize,
                scale: scale,
                isDark: isDark,
                frameSeq: frameSeq,
                hoverKey: nil
            ) { s in
                useScale ? (anchorScreenY + (s.y - anchorContentY) * scaleY) : (s.y - sy)
            }
        }
        textAtlas.beginCollectPass()
        emitPass()
        if textAtlas.didRotateDuringCollect {
            textAtlas.beginCollectPass()
            emitPass()
        }
    }

    /// Prepares smooth section headers, persistent virtual/non-visual card bodies (alpha = 1.0,
    /// matching settled normal rendering for 0.00 commit drop), and smoothly fading card badges/captions
    /// during active 120Hz zoom sessions (including convex cross-dissolve across two layers).
    func prepareZoomWallOverlaysBeforeBlit(
        renderer: MetalWallRenderer,
        session zs: ZoomSession,
        layout: TroveLayoutHandle,
        projection proj: ZoomLayerProjection,
        viewportSize: CGSize,
        scale: CGFloat,
        options opt: CanvasDisplayOptions,
        isDark: Bool,
        lib: TroveLibraryHandle,
        frameSeq: UInt64,
        nowT: CFTimeInterval = CACurrentMediaTime()
    ) {
        let vwF = max(240.0, Float(viewportSize.width))
        let vh = Float(max(1.0, viewportSize.height))
        let chromeFade = overlayChromeAlpha

        func collectVisibleZoomItems(for lay: TroveLayoutHandle, proj p: ZoomLayerProjection, includeChrome: Bool) {
            overlayItemsScratch.removeAll(keepingCapacity: true)
            guard includeChrome || lay.cols <= 14 else { return }
            let safeScale64 = Double(max(0.20, p.scale))
            let yMargin64: Double = 140.0
            let minContentY64 = p.anchorContentY64 + (-yMargin64 - Double(p.anchorScreenY)) / safeScale64
            let maxContentY64 = p.anchorContentY64 + (Double(vh) + yMargin64 - Double(p.anchorScreenY)) / safeScale64
            lay.forEachVisibleRectV4(minY: minContentY64, maxY: maxContentY64) { _, r in
                guard overlayItemsScratch.count < 640 else { return }
                let sr = projectCardScreenRect(r, using: p)
                guard sr.z >= 42.0 && sr.w >= 34.0 else { return }
                guard sr.y + sr.w >= -24.0 && sr.y <= vh + 24.0 else { return }
                if !includeChrome {
                    let grammar = r.cardGrammar
                    let isAudioCard = (grammar == .audioWaveform || r.media_kind == MediaKind.audio.rawValue)
                    let isNonVisualBody = r.isVirtual
                        || (r.has_thumb == 0 && (grammar != .visualCanvas || isAudioCard))
                    guard isNonVisualBody else { return }
                }
                overlayItemsScratch.append((r, sr.x, sr.y, sr.z, sr.w))
            }
            if includeChrome {
                prefetchVisibleCaptionsSlab(options: opt, lib: lib)
            }
            if !overlayItemsScratch.isEmpty {
                prefetchVisibleCardMetaSlab(lib: lib)
            }
        }

        zoomOldOverlayShapeRange = 0..<0
        zoomOldOverlayTextRange = 0..<0
        zoomNewOverlayShapeRange = 0..<0
        zoomNewOverlayTextRange = 0..<0

        if let st = appState,
           let dw = Self.zoomDissolveAlphaWeights(for: zs, now: nowT),
           let layBot = zs.layoutsByCols[dw.bottomCols],
           let scrollBot64 = zs.scrollYByCols[dw.bottomCols],
           let layTop = zs.layoutsByCols[dw.topCols],
           let scrollTop64 = zs.scrollYByCols[dw.topCols]
        {
            let gx = Float(st.displayOptions.gapX)
            let targetUnitW = Self.continuousTargetVisualUnitSize(
                forLogCols: zs.renderedLogCols,
                in: zs.minCols...zs.maxCols,
                vw: vwF,
                gx: gx,
                mode: st.layoutMode
            )
            let unitBot = max(1.0, Self.visualUnitSize(forCols: dw.bottomCols, vw: vwF, gx: gx, mode: st.layoutMode))
            let unitTop = max(1.0, Self.visualUnitSize(forCols: dw.topCols, vw: vwF, gx: gx, mode: st.layoutMode))
            let scaleBot = Self.zoomLayerScale(targetUnitW: targetUnitW, unitSize: unitBot, layerCols: dw.bottomCols, minCols: zs.minCols, maxCols: zs.maxCols)
            let scaleTop = Self.zoomLayerScale(targetUnitW: targetUnitW, unitSize: unitTop, layerCols: dw.topCols, minCols: zs.minCols, maxCols: zs.maxCols)
            let projBot = computeZoomLayerProjection(
                for: layBot,
                scrollY64: scrollBot64,
                scale: scaleBot,
                focal: zs.anchor,
                pinnedToTop: zs.pinnedToTop,
                source: zs.source,
                vw: vwF,
                vh: vh,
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
                vw: vwF,
                vh: vh,
                st: st,
                allowShrinkCentering: false
            )
            // Populate `Wall_old` and `Wall_new` overlays into disjoint buffer ranges at full 1.0 native
            // opacity so each render pass bakes its own clean overlays before GPU linear crossfade!
            let emitBothPasses = {
                renderer.beginOverlayChromeCollection()
                collectVisibleZoomItems(for: layBot, proj: projBot, includeChrome: chromeFade > 0.015)
                self.populateOverlayChrome(
                    renderer: renderer,
                    layout: layBot,
                    scrollY64: projBot.scrollY64,
                    viewportSize: viewportSize,
                    scale: scale,
                    options: opt,
                    isDark: isDark,
                    lib: lib,
                    frameSeq: frameSeq,
                    isZoomPass: true,
                    sectionHeaderAlphaMul: 1.0,
                    virtualBodyAlphaMul: 1.0,
                    chromeAlphaMul: chromeFade,
                    perCardAlpha: nil,
                    sectionYOverride: { s in
                        Float(Double(projBot.anchorScreenY) + (s.y64 - projBot.anchorContentY64) * Double(projBot.scale))
                    },
                    clearCollection: false
                )
                let afterOld = renderer.currentOverlayCounts
                self.zoomOldOverlayShapeRange = 0..<afterOld.shapes
                self.zoomOldOverlayTextRange = 0..<afterOld.texts

                collectVisibleZoomItems(for: layTop, proj: projTop, includeChrome: chromeFade > 0.015)
                self.populateOverlayChrome(
                    renderer: renderer,
                    layout: layTop,
                    scrollY64: projTop.scrollY64,
                    viewportSize: viewportSize,
                    scale: scale,
                    options: opt,
                    isDark: isDark,
                    lib: lib,
                    frameSeq: frameSeq,
                    isZoomPass: true,
                    sectionHeaderAlphaMul: 1.0,
                    virtualBodyAlphaMul: 1.0,
                    chromeAlphaMul: chromeFade,
                    perCardAlpha: nil,
                    sectionYOverride: { s in
                        Float(Double(projTop.anchorScreenY) + (s.y64 - projTop.anchorContentY64) * Double(projTop.scale))
                    },
                    clearCollection: false
                )
                let afterNew = renderer.currentOverlayCounts
                self.zoomNewOverlayShapeRange = afterOld.shapes..<afterNew.shapes
                self.zoomNewOverlayTextRange = afterOld.texts..<afterNew.texts
            }
            textAtlas?.beginCollectPass()
            emitBothPasses()
            if textAtlas?.didRotateDuringCollect == true {
                textAtlas?.beginCollectPass()
                emitBothPasses()
            }
            return
        }

        collectVisibleZoomItems(for: layout, proj: proj, includeChrome: chromeFade > 0.01)
        let secYFn: (LayoutSectionHeader) -> Float = { s in
            Float(Double(proj.anchorScreenY) + (s.y64 - proj.anchorContentY64) * Double(proj.scale))
        }

        textAtlas?.beginCollectPass()
        populateOverlayChrome(
            renderer: renderer,
            layout: layout,
            scrollY64: proj.scrollY64,
            viewportSize: viewportSize,
            scale: scale,
            options: opt,
            isDark: isDark,
            lib: lib,
            frameSeq: frameSeq,
            isZoomPass: true,
            sectionHeaderAlphaMul: 1.0,
            virtualBodyAlphaMul: 1.0,
            chromeAlphaMul: chromeFade,
            perCardAlpha: nil,
            sectionYOverride: secYFn
        )
        if textAtlas?.didRotateDuringCollect == true {
            textAtlas?.beginCollectPass()
            populateOverlayChrome(
                renderer: renderer,
                layout: layout,
                scrollY64: proj.scrollY64,
                viewportSize: viewportSize,
                scale: scale,
                options: opt,
                isDark: isDark,
                lib: lib,
                frameSeq: frameSeq,
                isZoomPass: true,
                sectionHeaderAlphaMul: 1.0,
                virtualBodyAlphaMul: 1.0,
                chromeAlphaMul: chromeFade,
                perCardAlpha: nil,
                sectionYOverride: secYFn
            )
        }
    }

    /// Collects visible overlay items and rasterizes all text into `WallGpuTextAtlas` BEFORE the blit pass.
    /// Batch-fetches uncached viewport captions in ONE C-ABI `trove_items_captions_slab` call.
    /// If the atlas rotates mid-pass, retries once on the fresh epoch so 100% of UVs match the bound texture.
    func prepareNormalWallOverlaysBeforeBlit(
        renderer: MetalWallRenderer,
        layout: TroveLayoutHandle,
        scrollY64 sy64: Double,
        viewportSize: CGSize,
        scale: CGFloat,
        options opt: CanvasDisplayOptions,
        isDark: Bool,
        lib: TroveLibraryHandle,
        frameSeq: UInt64
    ) {
        overlayItemsScratch.removeAll(keepingCapacity: true)
        let vh = Float(max(1.0, viewportSize.height))
        let hasOverrides = !rectOverridesScratch.isEmpty
        let chromeFade = overlayChromeAlpha
        layout.forEachVisibleRectV4(minY: sy64 - 140.0, maxY: sy64 + Double(vh) + 140.0) { _, r in
            guard overlayItemsScratch.count < 1024 else { return }
            let ov = hasOverrides ? rectOverridesScratch[r.item_idx] : nil
            let cx = ov?.x ?? r.x
            let cy64 = ov.map { Double($0.y) } ?? r.y
            let cw = ov?.z ?? r.w
            let ch = ov?.w ?? r.h
            guard cw >= 42.0 && ch >= 34.0 else { return }
            let screenY = Float(cy64 - sy64)
            guard screenY + ch >= -24.0 && screenY <= vh + 24.0 else { return }
            if chromeFade <= 0.01 {
                // Keep virtual/non-visual card bodies at full opacity across zoom commit while badges fade in!
                let grammar = r.cardGrammar
                let isAudioCard = (grammar == .audioWaveform || r.media_kind == MediaKind.audio.rawValue)
                let isNonVisualBody = r.isVirtual
                    || (r.has_thumb == 0 && (grammar != .visualCanvas || isAudioCard))
                guard isNonVisualBody else { return }
            }
            overlayItemsScratch.append((r, cx, screenY, cw, ch))
        }

        if chromeFade > 0.01 {
            prefetchVisibleCaptionsSlab(options: opt, lib: lib)
        }
        if !overlayItemsScratch.isEmpty {
            prefetchVisibleCardMetaSlab(lib: lib)
        }
        if chromeFade > 0.01 && isOptionXRayActive {
            prefetchVisibleXRayExtendedMetaSlab(lib: lib)
            refreshXRayLineagePeersIfNeeded(lib: lib)
        }

        textAtlas?.beginCollectPass()
        populateOverlayChrome(
            renderer: renderer,
            layout: layout,
            scrollY64: sy64,
            viewportSize: viewportSize,
            scale: scale,
            options: opt,
            isDark: isDark,
            lib: lib,
            frameSeq: frameSeq,
            sectionHeaderAlphaMul: 1.0,
            virtualBodyAlphaMul: 1.0,
            chromeAlphaMul: chromeFade
        )
        if textAtlas?.didRotateDuringCollect == true {
            textAtlas?.beginCollectPass()
            populateOverlayChrome(
                renderer: renderer,
                layout: layout,
                scrollY64: sy64,
                viewportSize: viewportSize,
                scale: scale,
                options: opt,
                isDark: isDark,
                lib: lib,
                frameSeq: frameSeq,
                sectionHeaderAlphaMul: 1.0,
                virtualBodyAlphaMul: 1.0,
                chromeAlphaMul: chromeFade
            )
        }
    }

    func prepareNormalWallOverlaysBeforeBlit(
        renderer: MetalWallRenderer,
        layout: TroveLayoutHandle,
        scrollY sy: Float,
        viewportSize: CGSize,
        scale: CGFloat,
        options opt: CanvasDisplayOptions,
        isDark: Bool,
        lib: TroveLibraryHandle,
        frameSeq: UInt64
    ) {
        prepareNormalWallOverlaysBeforeBlit(
            renderer: renderer,
            layout: layout,
            scrollY64: Double(sy),
            viewportSize: viewportSize,
            scale: scale,
            options: opt,
            isDark: isDark,
            lib: lib,
            frameSeq: frameSeq
        )
    }

    private func populateOverlayChrome(
        renderer: MetalWallRenderer,
        layout: TroveLayoutHandle?,
        scrollY64 sy64: Double,
        viewportSize: CGSize,
        scale: CGFloat,
        options opt: CanvasDisplayOptions,
        isDark: Bool,
        lib: TroveLibraryHandle,
        frameSeq fSeq: UInt64,
        isZoomPass: Bool = false,
        sectionHeaderAlphaMul: Float = 1.0,
        virtualBodyAlphaMul: Float = 1.0,
        chromeAlphaMul: Float = 1.0,
        perCardAlpha: [UInt32: Float]? = nil,
        sectionYOverride: ((LayoutSectionHeader) -> Float)? = nil,
        clearCollection: Bool = true
    ) {
        if clearCollection {
            renderer.beginOverlayChromeCollection()
        }
        guard let textAtlas else { return }

        let vh = Float(max(1.0, viewportSize.height))
        let clipTop = Float(topContentInset)

        let pillBg = SIMD4<Float>(0.02, 0.02, 0.025, 0.66)
        let stackBorder = SIMD4<Float>(1.0, 1.0, 1.0, 0.28)
        let zeroCol = SIMD4<Float>(0, 0, 0, 0)
        let whiteText = SIMD4<Float>(0.98, 0.98, 0.98, 1.0)
        let goldText = SIMD4<Float>(
            MetalWallRenderer.srgbToLinear(1.0),
            MetalWallRenderer.srgbToLinear(0.80),
            MetalWallRenderer.srgbToLinear(0.16),
            1.0
        )
        let capCol = isDark ? SIMD4<Float>(0.90, 0.90, 0.92, 0.90) : SIMD4<Float>(0.02, 0.02, 0.03, 0.88)

        // Section headers
        if let sections = layout?.sections, !sections.isEmpty {
            emitSectionHeaders(
                renderer: renderer,
                textAtlas: textAtlas,
                sections: sections,
                viewportSize: viewportSize,
                scale: scale,
                isDark: isDark,
                frameSeq: fSeq,
                hoverKey: isZoomPass ? nil : hoveredSectionKey,
                alphaMul: sectionHeaderAlphaMul
            ) { s in
                sectionYOverride?(s) ?? Float(s.y64 - sy64)
            }
        }

        // Card overlays (GPU 28pt soft top fade smoothly dissolves elements into titlebar)
        let curLibRev = lib.rev
        let compoundBg = SIMD4<Float>(
            MetalWallRenderer.srgbToLinear(0.11),
            MetalWallRenderer.srgbToLinear(0.16),
            MetalWallRenderer.srgbToLinear(0.28),
            0.84
        )
        let compoundBorder = SIMD4<Float>(
            MetalWallRenderer.srgbToLinear(0.55),
            MetalWallRenderer.srgbToLinear(0.75),
            MetalWallRenderer.srgbToLinear(1.0),
            0.42
        )
        let cardTitleCol = isDark ? SIMD4<Float>(0.94, 0.94, 0.96, 0.96) : SIMD4<Float>(0.02, 0.02, 0.03, 0.94)
        let cardBodyCol = isDark ? SIMD4<Float>(0.76, 0.78, 0.82, 0.86) : SIMD4<Float>(0.10, 0.12, 0.16, 0.84)
        let cardMetaCol = isDark ? SIMD4<Float>(0.52, 0.56, 0.64, 0.82) : SIMD4<Float>(0.24, 0.28, 0.34, 0.80)
        // O(1) short-circuit on local libraries: 0 dictionary lookups or itemId probes when not an active iCloud badge pass.
        let cloudResidencyMap: [String: CloudItemResidency]? = {
            guard chromeAlphaMul > 0.01,
                  let st = appState,
                  st.supportsCloudHydration,
                  opt.showCloudBadge,
                  !st.cloudItemResidencyById.isEmpty
            else { return nil }
            return st.cloudItemResidencyById
        }()
        let audioHoverVis = isZoomPass ? nil : AudioHoverPreviewController.shared.visualState
        let isVideoLens = (appState?.lensState.resolvedLens == .videoWall)
        let isVideoFilmstripMode = isVideoLens && (appState?.videoLensState.displayMode == .filmstrip)
        let selectedSet = appState?.selectedItemIndices
        let isMultiSelect = (selectedSet?.count ?? 0) >= 2
        let primarySelIdx = appState?.primarySelectedIndex
        let winActive = (window == nil) ? true : (window!.isKeyWindow && NSApp.isActive)
        let highContrast = cachedIncreaseContrast

        cardMetaCache.withReadAccess(rev: curLibRev) { lookupCardMeta in
        for item in overlayItemsScratch {
            let r = item.rect
            let x = item.screenX
            let y = item.screenY
            let w = item.width
            let h = item.height
            if y + h < -24.0 || y > vh + 24.0 { continue }

            let cardMorphA = perCardAlpha?[r.item_idx] ?? 1.0
            if cardMorphA <= 0.01 { continue }
            let chromeBaseA = chromeAlphaMul * cardMorphA
            let bodyBaseA = virtualBodyAlphaMul * cardMorphA

            let grammar = r.cardGrammar
            let isVideoCard = (r.media_kind == MediaKind.video.rawValue || r.assetDomain == .motionVideo)
            let isAudioCard = (grammar == .audioWaveform || r.media_kind == MediaKind.audio.rawValue)
            let effectiveGrammar: CardGrammar = (grammar == .visualCanvas && isAudioCard) ? .audioWaveform : grammar
            let cardMeta: WallCardMeta? = (r.isCompound || r.isVirtual || effectiveGrammar != .visualCanvas || isVideoCard)
                ? lookupCardMeta(r.item_idx)
                : nil
            let activeAudioHover = (isAudioCard && audioHoverVis?.itemIdx == Int(r.item_idx)) ? audioHoverVis : nil

            let starSizeFade = Self.smoothstep01((w - 50.0) / 24.0) * Self.smoothstep01((h - 34.0) / 16.0)
            let hasStarBadgeVisible = opt.showStarBadge && r.star > 0 && (starSizeFade * chromeBaseA) > 0.02

            // Heterogeneous Hero card interior grammar (TypoText / Code / Swatch / Easing Curve / Audio Micro-Bars)
            // Smoothly fades across card size AND stays visible at `alpha = 0.78` during zoom (no blank virtual cards!)
            let interiorFade = Self.smoothstep01((w - 74.0) / 24.0) * Self.smoothstep01((h - 58.0) / 20.0)
            let interiorA = interiorFade * bodyBaseA
            if interiorA > 0.015 {
                let padX: Float = 10.0
                let innerW = max(24.0, w - padX * 2.0)
                let contentTop = y + 28.0
                let contentBottom = y + h - 10.0

                switch effectiveGrammar {
                case .typoText, .codeSnippet:
                    if r.has_thumb == 0 || r.isVirtual {
                        let isCode = (grammar == .codeSnippet)
                        if let ex = cardMeta?.excerpt, !ex.isEmpty {
                            let availH = contentBottom - contentTop - 16.0
                            let bodyLines = availH >= 54.0 ? 4 : (availH >= 36.0 ? 3 : 2)
                            _ = emitGlyphText(
                                renderer: renderer,
                                textAtlas: textAtlas,
                                text: ex,
                                fontKind: isCode ? .cardMono : .cardBody,
                                originX: x + padX,
                                originY: contentTop,
                                maxWidthPt: Self.quantizedTextMaxWidth(innerW),
                                scale: scale,
                                maxLines: bodyLines,
                                color: Self.withScaledAlpha(cardBodyCol, interiorA),
                                clipTop: clipTop,
                                clipBottom: min(vh, contentBottom - 12.0),
                                frameSeq: fSeq
                            )
                        }
                        var metaParts: [String] = []
                        if let lang = cardMeta?.codeLang, !lang.isEmpty {
                            metaParts.append(lang.uppercased())
                        }
                        if let vc = cardMeta?.variableCount, vc > 0 {
                            metaParts.append("{{\(vc)}} vars")
                        }
                        if !metaParts.isEmpty {
                            let metaStr = metaParts.joined(separator: " · ")
                            _ = emitGlyphText(
                                renderer: renderer,
                                textAtlas: textAtlas,
                                text: metaStr,
                                fontKind: .cardMeta,
                                originX: x + padX,
                                originY: y + h - 19.0,
                                maxWidthPt: Self.quantizedTextMaxWidth(innerW),
                                scale: scale,
                                maxLines: 1,
                                color: Self.withScaledAlpha(cardMetaCol, interiorA),
                                clipTop: clipTop,
                                clipBottom: vh,
                                frameSeq: fSeq
                            )
                        }
                    }

                case .swatchAtom:
                    if let curve = cardMeta?.curve, curve.count == 4 {
                        // Analytic cubic-bezier curve SDF (`shapeKind = 5`), animated at 120Hz via card `hoverT`
                        let hovT = isZoomPass ? 0.0 : (hoverAnim[r.item_idx] ?? (hoveredIdx == r.item_idx ? 1.0 : 0.0))
                        let curveY = contentTop
                        let curveH = max(24.0, contentBottom - curveY)
                        renderer.appendOverlayShape(
                            OverlayShapeInstance(
                                rect: SIMD4<Float>(x + padX, curveY, innerW, curveH),
                                fillColor: SIMD4<Float>(curve[0], curve[1], curve[2], curve[3]),
                                strokeColor: SIMD4<Float>(cachedAccentLinear.x, cachedAccentLinear.y, cachedAccentLinear.z, 0.96 * interiorA),
                                params: SIMD4<Float>(6.0, hovT, 5.0, clipTop)
                            )
                        )
                    } else if let swatches = cardMeta?.swatches, !swatches.isEmpty {
                        let count = min(6, swatches.count)
                        let bandTop = contentTop + 2.0
                        let bandH = max(20.0, contentBottom - bandTop - 4.0)
                        let gap: Float = count > 1 ? 3.0 : 0.0
                        let bandW = max(6.0, (innerW - gap * Float(count - 1)) / Float(count))
                        for i in 0..<count {
                            let c = swatches[i]
                            let lin = SIMD4<Float>(
                                MetalWallRenderer.srgbToLinear(c.x),
                                MetalWallRenderer.srgbToLinear(c.y),
                                MetalWallRenderer.srgbToLinear(c.z),
                                0.98 * interiorA
                            )
                            let bx = x + padX + Float(i) * (bandW + gap)
                            renderer.appendOverlayShape(
                                OverlayShapeInstance(
                                    rect: SIMD4<Float>(bx, bandTop, bandW, bandH),
                                    fillColor: lin,
                                    strokeColor: zeroCol,
                                    params: SIMD4<Float>(5.0, 0.0, 0.0, clipTop)
                                )
                            )
                        }
                    }

                case .audioWaveform:
                    if let vis = activeAudioHover {
                        // Interactive 120Hz Audio Hover-to-Listen & Hover-Scrubbing GPU ribbon
                        let ribbonH = min(44.0, max(26.0, h * 0.34))
                        let ribbonX = x + 6.0
                        let ribbonW = max(24.0, w - 12.0)
                        let ribbonY = max(y + 24.0, y + h - ribbonH - 11.0)
                        renderer.appendOverlayShape(
                            OverlayShapeInstance(
                                rect: SIMD4<Float>(ribbonX, ribbonY, ribbonW, ribbonH),
                                fillColor: SIMD4<Float>(0.015, 0.018, 0.025, 0.80 * interiorA),
                                strokeColor: SIMD4<Float>(1.0, 1.0, 1.0, 0.16 * interiorA),
                                params: SIMD4<Float>(7.0, 0.65, 0.0, clipTop)
                            )
                        )

                        let wavePadX: Float = 7.0
                        let waveX = ribbonX + wavePadX
                        let waveW = max(12.0, ribbonW - wavePadX * 2.0)
                        let waveMaxH = max(12.0, ribbonH - 10.0)
                        let waveCenterY = ribbonY + ribbonH * 0.5
                        let barCount = max(16, min(36, Int(waveW / 4.2)))
                        let barGap: Float = 1.5
                        let barW = max(1.5, (waveW - barGap * Float(barCount - 1)) / Float(barCount))

                        let memPeaks = AudioWaveformStore.shared.cachedMemoryPeaks(for: vis.itemId)
                        let slabPeaks = cardMeta?.audioPeaks
                        let prog = max(0.0, min(1.0, vis.progress))
                        let playedCol = SIMD4<Float>(cachedAccentLinear.x, cachedAccentLinear.y, cachedAccentLinear.z, 0.96 * interiorA)
                        let unplayedCol = SIMD4<Float>(0.92, 0.94, 0.98, 0.34 * interiorA)

                        for b in 0..<barCount {
                            let frac = (Float(b) + 0.5) / Float(barCount)
                            let amp: Float
                            if let mp = memPeaks, !mp.isEmpty {
                                let idx = min(mp.count - 1, Int(frac * Float(mp.count)))
                                amp = max(0.10, min(1.0, mp[idx]))
                            } else if let sp = slabPeaks, !sp.isEmpty {
                                let idx = min(sp.count - 1, Int(frac * Float(sp.count)))
                                amp = max(0.10, Float(sp[idx]) / 255.0)
                            } else {
                                // Smooth deterministic silhouette while waveform peaks warm up asynchronously
                                amp = 0.25 + 0.45 * abs(sinf(Float(b) * 0.55 + 0.7))
                            }
                            let bh = max(3.0, waveMaxH * amp)
                            let bx = waveX + Float(b) * (barW + barGap)
                            renderer.appendOverlayShape(
                                OverlayShapeInstance(
                                    rect: SIMD4<Float>(bx, waveCenterY - bh * 0.5, barW, bh),
                                    fillColor: (frac <= prog) ? playedCol : unplayedCol,
                                    strokeColor: zeroCol,
                                    params: SIMD4<Float>(1.0, 0.0, 0.0, clipTop)
                                )
                            )
                        }

                        // Scrub ghost hairline (when pointer scrubs ahead/behind live playhead)
                        if let scrubFrac = vis.scrubFraction {
                            let sx = waveX + waveW * max(0.0, min(1.0, scrubFrac))
                            renderer.appendOverlayShape(
                                OverlayShapeInstance(
                                    rect: SIMD4<Float>(sx - 0.5, ribbonY + 3.0, 1.0, ribbonH - 6.0),
                                    fillColor: SIMD4<Float>(1.0, 1.0, 1.0, 0.65 * interiorA),
                                    strokeColor: zeroCol,
                                    params: SIMD4<Float>(0.5, 0.0, 0.0, clipTop)
                                )
                            )
                        }

                        // 2pt glowing white playhead needle
                        let phX = waveX + waveW * prog
                        renderer.appendOverlayShape(
                            OverlayShapeInstance(
                                rect: SIMD4<Float>(phX - 1.0, ribbonY + 2.5, 2.0, ribbonH - 5.0),
                                fillColor: SIMD4<Float>(1.0, 1.0, 1.0, 0.98 * interiorA),
                                strokeColor: zeroCol,
                                params: SIMD4<Float>(1.0, 0.0, 0.0, clipTop)
                            )
                        )

                        // Compact status / timecode pill above ribbon (`🔊 0:14 / 1:32` or unavailable reason)
                        let statusText: String = {
                            if let reason = vis.unavailableReason, !reason.isEmpty {
                                return reason
                            }
                            let dur = vis.durationSeconds > 0.05 ? vis.durationSeconds : Double(r.duration)
                            let prefix = vis.isPlaying ? "🔊 " : ""
                            if dur > 0.05 {
                                return "\(prefix)\(TroveFormat.duration(vis.currentSeconds)) / \(TroveFormat.duration(dur))"
                            }
                            return "\(prefix)\(TroveFormat.duration(vis.currentSeconds))"
                        }()
                        if let shaped = textAtlas.shapedQuads(text: statusText, fontKind: .badgePill, maxWidthPt: Self.quantizedTextMaxWidth(max(32.0, w - 16.0)), scale: scale, currentFrame: fSeq) {
                            let pw = min(w - 14.0, Float(shaped.totalSizePt.width) + 10.0)
                            let ph: Float = 17.0
                            let px = max(x + 7.0, min(x + w - pw - 7.0, phX - pw * 0.5))
                            let py = max(y + 26.0, ribbonY - ph - 3.5)
                            emitBadgePill(
                                shaped,
                                rect: SIMD4<Float>(px, py, pw, ph),
                                fillColor: SIMD4<Float>(0.015, 0.018, 0.024, 0.84 * interiorA),
                                strokeColor: SIMD4<Float>(1.0, 1.0, 1.0, 0.22 * interiorA),
                                strokeWidth: 0.65,
                                textColor: Self.withScaledAlpha(whiteText, interiorA),
                                clipTop: clipTop,
                                clipBottom: vh,
                                renderer: renderer
                            )
                        }
                    } else {
                        // P1-2 fix: At rest, ONLY draw fallback overlay bars when the card lacks a baked thumbnail/waveform cover!
                        if r.has_thumb == 0, let peaks = cardMeta?.audioPeaks, !peaks.isEmpty {
                            let barCount = min(32, peaks.count)
                            let step = max(1, peaks.count / barCount)
                            let barGap: Float = 1.5
                            let barW = max(1.5, (innerW - barGap * Float(barCount - 1)) / Float(barCount))
                            let waveMaxH = min(32.0, max(14.0, h * 0.30))
                            let waveBaseY = y + h - (hasStarBadgeVisible ? 38.0 : 24.0)
                            let barCol = SIMD4<Float>(cachedAccentLinear.x, cachedAccentLinear.y, cachedAccentLinear.z, 0.82 * interiorA)
                            for b in 0..<barCount {
                                let pk = Float(peaks[min(peaks.count - 1, b * step)]) / 255.0
                                let bh = max(2.5, waveMaxH * pk)
                                let bx = x + padX + Float(b) * (barW + barGap)
                                renderer.appendOverlayShape(
                                    OverlayShapeInstance(
                                        rect: SIMD4<Float>(bx, waveBaseY - bh, barW, bh),
                                        fillColor: barCol,
                                        strokeColor: zeroCol,
                                        params: SIMD4<Float>(1.0, 0.0, 0.0, clipTop)
                                    )
                                )
                            }
                        }
                        if chromeBaseA > 0.015, let bpm = cardMeta?.audioBpm, bpm > 0 {
                            let keyPart = (cardMeta?.audioKey).map { " · \($0)" } ?? ""
                            let txt = "\(Int(bpm.rounded())) BPM\(keyPart)"
                            // P1-2 fix: Shift BPM·Key cleanly above star badge when stars occupy bottom-left!
                            let bpmY: Float = hasStarBadgeVisible ? (y + h - 38.0) : (y + h - 18.0)
                            if bpmY >= y + 26.0 {
                                _ = emitGlyphText(
                                    renderer: renderer,
                                    textAtlas: textAtlas,
                                    text: txt,
                                    fontKind: .cardMeta,
                                    originX: x + padX,
                                    originY: bpmY,
                                    maxWidthPt: Self.quantizedTextMaxWidth(innerW),
                                    scale: scale,
                                    maxLines: 1,
                                    color: Self.withScaledAlpha(cardMetaCol, interiorFade * chromeBaseA),
                                    clipTop: clipTop,
                                    clipBottom: vh,
                                    frameSeq: fSeq
                                )
                            }
                        }
                    }

                case .fontSpecimen:
                    if let fam = cardMeta?.fontFamily, !fam.isEmpty, r.has_thumb == 0 {
                        _ = emitGlyphText(
                            renderer: renderer,
                            textAtlas: textAtlas,
                            text: fam,
                            fontKind: .cardTitle,
                            originX: x + padX,
                            originY: contentTop,
                            maxWidthPt: Self.quantizedTextMaxWidth(innerW),
                            scale: scale,
                            maxLines: 2,
                            color: Self.withScaledAlpha(cardTitleCol, interiorA),
                            clipTop: clipTop,
                            clipBottom: min(vh, contentBottom),
                            frameSeq: fSeq
                        )
                    }

                case .archiveContainer:
                    if let sub = cardMeta?.subtitle, !sub.isEmpty, r.has_thumb == 0 {
                        _ = emitGlyphText(
                            renderer: renderer,
                            textAtlas: textAtlas,
                            text: sub,
                            fontKind: .cardBody,
                            originX: x + padX,
                            originY: contentTop,
                            maxWidthPt: Self.quantizedTextMaxWidth(innerW),
                            scale: scale,
                            maxLines: 2,
                            color: Self.withScaledAlpha(cardBodyCol, interiorA),
                            clipTop: clipTop,
                            clipBottom: min(vh, contentBottom),
                            frameSeq: fSeq
                        )
                    }

                case .visualCanvas, .lutFilter:
                    break
                }
            }

            // Card chrome (badges, stars, captions) smoothly fades during zoom (85ms out, 130ms in) AND by card size!
            guard chromeBaseA > 0.015 else { continue }

            let triageFade = Self.smoothstep01((w - 42.0) / 24.0) * Self.smoothstep01((h - 34.0) / 16.0)
            let triageA = triageFade * chromeBaseA
            let hasTriageDot = opt.showTriageBadge && r.triage_flag > 0 && triageA > 0.015
            if hasTriageDot {
                let kind: Float = (r.triage_flag == 1) ? 1.0 : 2.0
                let fill = (r.triage_flag == 1)
                    ? SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.16), MetalWallRenderer.srgbToLinear(0.80), MetalWallRenderer.srgbToLinear(0.44), 0.95 * triageA)
                    : SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.92), MetalWallRenderer.srgbToLinear(0.25), MetalWallRenderer.srgbToLinear(0.25), 0.95 * triageA)
                renderer.appendOverlayShape(
                    OverlayShapeInstance(
                        rect: SIMD4<Float>(x + w - 20.0, y + 6.5, 13.5, 13.5),
                        fillColor: fill,
                        strokeColor: SIMD4<Float>(0.98, 0.98, 0.98, 0.85 * triageA),
                        params: SIMD4<Float>(6.75, 1.0, kind, clipTop)
                    )
                )
            }

            // Top-right compound bundle micro-deck badge (distinct from bottom-right manual `⧉ N` stack pill)
            var topRightPad: Float = hasTriageDot ? 24.0 : 7.0
            let compoundA = Self.smoothstep01((w - 58.0) / 24.0) * Self.smoothstep01((h - 40.0) / 16.0) * chromeBaseA
            if opt.showCompoundBadge && r.isCompound && compoundA > 0.015 {
                let effectiveKind = (r.compoundKind != .none) ? r.compoundKind : (cardMeta?.compoundKind ?? .customBundle)
                let cText = effectiveKind.badgeText(memberCount: cardMeta?.memberCount)
                if !cText.isEmpty,
                   let shaped = textAtlas.shapedQuads(text: cText, fontKind: .stackPill, maxWidthPt: Self.quantizedTextMaxWidth(max(28, w - 30)), scale: scale, currentFrame: fSeq)
                {
                    let cw = min(w - 24.0, Float(shaped.totalSizePt.width) + 10.0)
                    let ch: Float = 17.0
                    let cx = x + w - cw - topRightPad
                    let cy = y + 7.0
                    emitBadgePill(
                        shaped,
                        rect: SIMD4<Float>(cx, cy, cw, ch),
                        fillColor: Self.withScaledAlpha(compoundBg, compoundA),
                        strokeColor: Self.withScaledAlpha(compoundBorder, compoundA),
                        strokeWidth: 0.75,
                        textColor: Self.withScaledAlpha(whiteText, compoundA),
                        centerHorizontally: false,
                        leftPadding: 5.0,
                        clipTop: clipTop,
                        clipBottom: vh,
                        renderer: renderer
                    )
                    topRightPad += cw + 4.0
                }
            }

            var bottomLeftPad: Float = 6.5
            let starA = starSizeFade * chromeBaseA
            if opt.showStarBadge && r.star > 0 && starA > 0.015 {
                let starTxt = Self.starBadgeStrings[min(5, Int(r.star))]
                if let shaped = textAtlas.shapedQuads(text: starTxt, fontKind: .badgePill, maxWidthPt: Self.quantizedTextMaxWidth(max(20, w - 16)), scale: scale, currentFrame: fSeq) {
                    let pw = Float(shaped.totalSizePt.width) + 10.0
                    let ph: Float = 16.0
                    emitBadgePill(
                        shaped,
                        rect: SIMD4<Float>(x + 6.5, y + h - 22.5, pw, ph),
                        fillColor: Self.withScaledAlpha(pillBg, starA),
                        strokeColor: zeroCol,
                        textColor: Self.withScaledAlpha(goldText, starA),
                        centerHorizontally: false,
                        leftPadding: 5.0,
                        clipTop: clipTop,
                        clipBottom: vh,
                        renderer: renderer
                    )
                    bottomLeftPad = 6.5 + pw + 4.0
                }
            }

            var topLeftPad: Float = 7.0
            let formatA = Self.smoothstep01((w - 58.0) / 24.0) * Self.smoothstep01((h - 40.0) / 16.0) * chromeBaseA
            if opt.showFormatBadge, formatA > 0.015, let bText = resolvedCardBadgeText(for: r, lib: lib) {
                if let shaped = textAtlas.shapedQuads(text: bText, fontKind: .badgePill, maxWidthPt: Self.quantizedTextMaxWidth(max(24, w - 24)), scale: scale, currentFrame: fSeq) {
                    let pw = min(w - 16.0, Float(shaped.totalSizePt.width) + 10.0)
                    let ph: Float = 17.5
                    emitBadgePill(
                        shaped,
                        rect: SIMD4<Float>(x + 7.0, y + 7.0, pw, ph),
                        fillColor: Self.withScaledAlpha(pillBg, formatA),
                        strokeColor: zeroCol,
                        textColor: Self.withScaledAlpha(whiteText, formatA),
                        clipTop: clipTop,
                        clipBottom: vh,
                        renderer: renderer
                    )
                    topLeftPad = 7.0 + pw + 4.0
                }
            }

            // Top-right Video Technical Micro-Pill (`4K·60`, `HDR`, `LOG`, `ALPHA`, `⚑N`) — strictly avoids top-left/triage/cloud collisions!
            let videoTechA = Self.smoothstep01((w - 94.0) / 24.0) * Self.smoothstep01((h - 46.0) / 16.0) * chromeBaseA
            if opt.showFormatBadge && isVideoCard && videoTechA > 0.015,
               let techText = videoTechBadgeText(for: r, meta: cardMeta, isVideoLens: isVideoLens)
            {
                let maxAvail = w - topLeftPad - topRightPad - 4.0
                if maxAvail >= 28.0,
                   let shaped = textAtlas.shapedQuads(text: techText, fontKind: .badgePill, maxWidthPt: Self.quantizedTextMaxWidth(maxAvail), scale: scale, currentFrame: fSeq)
                {
                    let tw = min(maxAvail, Float(shaped.totalSizePt.width) + 9.0)
                    let th: Float = 17.0
                    let tx = x + w - tw - topRightPad
                    let ty = y + 7.0
                    if tx >= x + topLeftPad + 2.0 {
                        let isHighlightSpec = ((r.media_flags & (TroveMediaFlags.hdr | TroveMediaFlags.logColorSpace | TroveMediaFlags.hasAlpha)) != 0)
                            || (cardMeta?.videoLogProfile?.isEmpty == false)
                        let techBorder = isHighlightSpec
                            ? SIMD4<Float>(cachedAccentLinear.x, cachedAccentLinear.y, cachedAccentLinear.z, 0.52 * videoTechA)
                            : SIMD4<Float>(1.0, 1.0, 1.0, 0.18 * videoTechA)
                        emitBadgePill(
                            shaped,
                            rect: SIMD4<Float>(tx, ty, tw, th),
                            fillColor: SIMD4<Float>(0.02, 0.022, 0.03, 0.74 * videoTechA),
                            strokeColor: techBorder,
                            strokeWidth: 0.65,
                            textColor: Self.withScaledAlpha(whiteText, videoTechA),
                            clipTop: clipTop,
                            clipBottom: vh,
                            renderer: renderer
                        )
                        topRightPad += tw + 4.0
                    }
                }
            }

            // Video hover filmstrip playhead needle + live GPU hover-scrub timecode pill (`0:14 / 1:22`)
            if !isZoomPass && isVideoCard, let hs = hoveredSkim, hs.itemIdx == r.item_idx, w >= 72.0, h >= 46.0 {
                let p = max(0.02, min(0.98, hs.progress))
                let needleX = x + max(5.0, min(w - 5.0, w * p))
                if isVideoFilmstripMode {
                    // Subtle dark halo + crisp 2pt white playhead spanning the 5-frame horizontal contact sheet
                    renderer.appendOverlayShape(
                        OverlayShapeInstance(
                            rect: SIMD4<Float>(needleX - 1.8, y + 2.0, 3.6, max(10.0, h - 10.0)),
                            fillColor: SIMD4<Float>(0.0, 0.0, 0.0, 0.52),
                            strokeColor: zeroCol,
                            params: SIMD4<Float>(1.5, 0.0, 0.0, clipTop)
                        )
                    )
                    renderer.appendOverlayShape(
                        OverlayShapeInstance(
                            rect: SIMD4<Float>(needleX - 0.9, y + 2.0, 1.8, max(10.0, h - 10.0)),
                            fillColor: SIMD4<Float>(1.0, 1.0, 1.0, 0.96),
                            strokeColor: zeroCol,
                            params: SIMD4<Float>(0.9, 0.0, 0.0, clipTop)
                        )
                    )
                }
                if r.duration > 0.25 && w >= 92.0 {
                    let curSec = Double(r.duration) * Double(p)
                    let audioPrefix = (skimCache?.isLiveHoverAudioActive == true) ? "🔊 " : ""
                    let tcText = "\(audioPrefix)\(TroveFormat.duration(curSec)) / \(TroveFormat.duration(Double(r.duration)))"
                    if let shaped = textAtlas.shapedQuads(text: tcText, fontKind: .badgePill, maxWidthPt: Self.quantizedTextMaxWidth(max(36.0, w - 16.0)), scale: scale, currentFrame: fSeq) {
                        let pw = min(w - 14.0, Float(shaped.totalSizePt.width) + 10.0)
                        let ph: Float = 17.0
                        let px = max(x + 7.0, min(x + w - pw - 7.0, needleX - pw * 0.5))
                        let py = max(y + 26.0, y + h - ph - 11.5)
                        emitBadgePill(
                            shaped,
                            rect: SIMD4<Float>(px, py, pw, ph),
                            fillColor: SIMD4<Float>(0.015, 0.018, 0.025, 0.84),
                            strokeColor: SIMD4<Float>(1.0, 1.0, 1.0, 0.24),
                            strokeWidth: 0.65,
                            textColor: whiteText,
                            clipTop: clipTop,
                            clipBottom: vh,
                            renderer: renderer
                        )
                    }
                }
            }

            let cloudA = Self.smoothstep01((w - 46.0) / 24.0) * Self.smoothstep01((h - 36.0) / 16.0) * chromeBaseA
            if let cloudMap = cloudResidencyMap,
               cloudA > 0.015,
               let itemId = fastItemId(for: r.item_idx, lib: lib),
               let residency = cloudMap[itemId]
            {
                emitCloudResidencyBadge(
                    residency: residency,
                    cardX: x,
                    cardY: y,
                    cardW: w,
                    cardH: h,
                    topLeftPad: topLeftPad,
                    topRightPad: topRightPad,
                    clipTop: clipTop,
                    vh: vh,
                    scale: scale,
                    frameSeq: fSeq,
                    alphaMul: cloudA,
                    renderer: renderer,
                    textAtlas: textAtlas
                )
            }

            var bottomRightPad: Float = 7.0
            let stackA = Self.smoothstep01((w - 52.0) / 24.0) * Self.smoothstep01((h - 38.0) / 16.0) * chromeBaseA
            if r.stack_count >= 2 && stackA > 0.015 {
                let sc = Int(r.stack_count)
                let sText = sc < Self.stackBadgeStrings.count ? Self.stackBadgeStrings[sc] : "⧉ \(sc)"
                if let shaped = textAtlas.shapedQuads(text: sText, fontKind: .stackPill, maxWidthPt: Self.quantizedTextMaxWidth(max(24, w - 16)), scale: scale, currentFrame: fSeq) {
                    let sw = Float(shaped.totalSizePt.width) + 10.0
                    let sh: Float = 17.5
                    emitBadgePill(
                        shaped,
                        rect: SIMD4<Float>(x + w - sw - 7.0, y + h - 24.5, sw, sh),
                        fillColor: SIMD4<Float>(0.02, 0.02, 0.025, 0.72 * stackA),
                        strokeColor: Self.withScaledAlpha(stackBorder, stackA),
                        strokeWidth: 0.75,
                        textColor: Self.withScaledAlpha(whiteText, stackA),
                        centerHorizontally: false,
                        leftPadding: 5.0,
                        clipTop: clipTop,
                        clipBottom: vh,
                        renderer: renderer
                    )
                    bottomRightPad = 7.0 + sw + 4.0
                }
            }

            // Editorial multi-select circular checkmark badge (bottom-right, shifts cleanly left of stack pill; 0 clutter on single-select)
            let checkSizeA = Self.smoothstep01((w - 42.0) / 24.0) * Self.smoothstep01((h - 36.0) / 16.0) * chromeBaseA
            if isMultiSelect && checkSizeA > 0.015 {
                let isSel = selectedSet?.contains(r.item_idx) == true
                let badgeAlpha = (selectAnim[r.item_idx] ?? (isSel ? 1.0 : 0.0)) * checkSizeA
                if badgeAlpha > 0.02 {
                    let checkSize: Float = 16.0
                    var cx = x + w - checkSize - bottomRightPad
                    var cy = y + h - checkSize - 7.5
                    if cx < x + bottomLeftPad && h >= 68.0 {
                        cx = x + w - checkSize - 7.0
                        cy = y + h - checkSize - 27.5
                    }
                    if cx >= x + 5.0 {
                        let isPrimary = (primarySelIdx == r.item_idx)
                        let fillA: Float = !winActive ? 0.56 : (highContrast ? 1.0 : (isPrimary ? 0.92 : 0.80))
                        let strokeA: Float = !winActive ? 0.45 : (highContrast ? 1.0 : (isDark ? (isPrimary ? 0.96 : 0.72) : 0.92))
                        let strokeW: Float = highContrast ? 1.5 : (isDark ? 1.25 : 1.0)
                        renderer.appendOverlayShape(
                            OverlayShapeInstance(
                                rect: SIMD4<Float>(cx, cy, checkSize, checkSize),
                                fillColor: SIMD4<Float>(0.012, 0.012, 0.014, fillA * badgeAlpha),
                                strokeColor: SIMD4<Float>(0.95, 0.95, 0.97, strokeA * badgeAlpha),
                                params: SIMD4<Float>(checkSize * 0.5, strokeW, 1.0, clipTop)
                            )
                        )
                    }
                }
            }

            if opt.captionHeight > 0 && w > 64.5 {
                let capTaper = Self.smoothstep01((w - 64.0) / 32.0) * chromeBaseA
                if capTaper > 0.015,
                   let capTxt = formattedCaption(for: r.item_idx, options: opt, lib: lib)
                {
                    var fadedCapCol = capCol
                    fadedCapCol.w *= capTaper
                    _ = emitGlyphText(renderer: renderer, textAtlas: textAtlas, text: capTxt, fontKind: .caption, originX: x + 3.0, originY: y + h + 4.0, maxWidthPt: Self.quantizedTextMaxWidth(max(12.0, w - 6.0)), scale: scale, maxLines: 2, color: fadedCapCol, clipTop: clipTop, clipBottom: vh, frameSeq: fSeq)
                }
            }
        }
        }

        // Pre-attentive ⌥ X-Ray Overlay (ONLY while Option key is held; 0 persistent chrome at rest!)
        if !isZoomPass && isOptionXRayActive {
            emitOptionXRayOverlayPass(
                renderer: renderer,
                textAtlas: textAtlas,
                viewportSize: viewportSize,
                scale: scale,
                isDark: isDark,
                lib: lib,
                frameSeq: fSeq
            )
        }
    }

    private func videoTechBadgeText(for r: TroveCardRectV4, meta: WallCardMeta?, isVideoLens: Bool) -> String? {
        var parts: [String] = []
        parts.reserveCapacity(4)

        let maxDim = max(r.width_px, r.height_px)
        let resTag: String? = {
            if maxDim >= 7000 { return "8K" }
            if maxDim >= 3400 { return "4K" }
            if maxDim >= 2400 { return "2K" }
            return nil
        }()

        let fpsTag: String? = {
            guard let fps = meta?.videoFps, fps.isFinite, fps >= 10.0 else { return nil }
            let rounded = Int(fps.rounded())
            if isVideoLens || rounded >= 48 || resTag != nil {
                return "\(rounded)"
            }
            return nil
        }()

        if let resTag, let fpsTag {
            parts.append("\(resTag)·\(fpsTag)")
        } else if let resTag {
            parts.append(resTag)
        } else if let fpsTag {
            parts.append("\(fpsTag)p")
        }

        if (r.media_flags & TroveMediaFlags.hdr) != 0 {
            parts.append("HDR")
        }
        if (r.media_flags & TroveMediaFlags.logColorSpace) != 0 || (meta?.videoLogProfile?.isEmpty == false) {
            parts.append("LOG")
        }
        if (r.media_flags & TroveMediaFlags.hasAlpha) != 0 {
            parts.append("ALPHA")
        }
        if let bc = meta?.videoBookmarkCount, bc > 0 {
            parts.append("⚑\(bc)")
        }
        guard !parts.isEmpty else { return nil }
        return parts.prefix(3).joined(separator: "·")
    }

    private func emitCloudResidencyBadge(
        residency: CloudItemResidency,
        cardX x: Float,
        cardY y: Float,
        cardW w: Float,
        cardH h: Float,
        topLeftPad: Float,
        topRightPad: Float,
        clipTop: Float,
        vh: Float,
        scale: CGFloat,
        frameSeq fSeq: UInt64,
        alphaMul: Float = 1.0,
        renderer: MetalWallRenderer,
        textAtlas: WallGpuTextAtlas
    ) {
        let placeCorner = { (bw: Float) -> (Float, Float)? in
            let bx = x + w - bw - topRightPad
            if bx >= x + topLeftPad { return (bx, y + 7.0) }
            guard h >= 72.0 else { return nil }
            return (x + w - bw - 7.0, y + 27.5)
        }

        let symbolName: String
        let fallbackGlyph: String
        let bgCol: SIMD4<Float>
        let borderCol: SIMD4<Float>
        switch residency {
        case .localOnly, .downloadedSynced:
            return
        case .downloading(let progress):
            let side: Float = 18.0
            guard let (bx, by) = placeCorner(side) else { return }
            renderer.appendOverlayShape(
                OverlayShapeInstance(
                    rect: SIMD4<Float>(bx, by, side, side),
                    fillColor: SIMD4<Float>(0.02, 0.02, 0.025, 0.76 * alphaMul),
                    strokeColor: SIMD4<Float>(cachedAccentLinear.x, cachedAccentLinear.y, cachedAccentLinear.z, 0.98 * alphaMul),
                    params: SIMD4<Float>(side * 0.5, Float(min(1.0, max(0.0, progress))), 6.0, clipTop)
                )
            )
            return
        case .cloudOnly:
            symbolName = "icloud.and.arrow.down"
            fallbackGlyph = "☁↓"
            bgCol = SIMD4<Float>(0.02, 0.02, 0.025, 0.68 * alphaMul)
            borderCol = SIMD4<Float>(1.0, 1.0, 1.0, 0.24 * alphaMul)
        case .uploading:
            symbolName = "icloud.and.arrow.up"
            fallbackGlyph = "☁↑"
            bgCol = SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.08), MetalWallRenderer.srgbToLinear(0.28), MetalWallRenderer.srgbToLinear(0.58), 0.82 * alphaMul)
            borderCol = SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.45), MetalWallRenderer.srgbToLinear(0.76), 1.0, 0.45 * alphaMul)
        case .conflicted:
            symbolName = "exclamationmark.icloud.fill"
            fallbackGlyph = "☁!"
            bgCol = SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.76), MetalWallRenderer.srgbToLinear(0.14), MetalWallRenderer.srgbToLinear(0.16), 0.88 * alphaMul)
            borderCol = SIMD4<Float>(1.0, MetalWallRenderer.srgbToLinear(0.62), MetalWallRenderer.srgbToLinear(0.62), 0.50 * alphaMul)
        case .error:
            symbolName = "xmark.icloud"
            fallbackGlyph = "☁!"
            bgCol = SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.76), MetalWallRenderer.srgbToLinear(0.14), MetalWallRenderer.srgbToLinear(0.16), 0.88 * alphaMul)
            borderCol = SIMD4<Float>(1.0, MetalWallRenderer.srgbToLinear(0.62), MetalWallRenderer.srgbToLinear(0.62), 0.50 * alphaMul)
        }

        let ph: Float = 17.5
        if let sym = textAtlas.sfSymbolEntry(symbolName: symbolName, pointSize: 9.5, color: .white, scale: scale, currentFrame: fSeq) {
            let symW = Float(sym.sizePt.width)
            let symH = Float(sym.sizePt.height)
            let pw = max(21.0, symW + 7.0)
            guard let (bx, by) = placeCorner(pw) else { return }
            renderer.appendOverlayShape(
                OverlayShapeInstance(
                    rect: SIMD4<Float>(bx, by, pw, ph),
                    fillColor: bgCol,
                    strokeColor: borderCol,
                    params: SIMD4<Float>(5.5, 0.70, 0.0, clipTop)
                )
            )
            renderer.appendOverlayText(
                OverlayTextInstance(
                    rect: SIMD4<Float>(bx + (pw - symW) * 0.5, by + (ph - symH) * 0.5, symW, symH),
                    uvRect: sym.uvRect,
                    color: SIMD4<Float>(1.0, 1.0, 1.0, alphaMul),
                    params: SIMD4<Float>(clipTop, vh, 1.0, 0.0)
                )
            )
        } else if let shaped = textAtlas.shapedQuads(text: fallbackGlyph, fontKind: .badgePill, maxWidthPt: Self.quantizedTextMaxWidth(max(22.0, w - 16.0)), scale: scale, currentFrame: fSeq) {
            let pw = min(w - 16.0, Float(shaped.totalSizePt.width) + 9.0)
            guard let (bx, by) = placeCorner(pw) else { return }
            emitBadgePill(
                shaped,
                rect: SIMD4<Float>(bx, by, pw, ph),
                fillColor: bgCol,
                strokeColor: borderCol,
                strokeWidth: 0.70,
                textColor: SIMD4<Float>(0.98, 0.98, 0.98, alphaMul),
                clipTop: clipTop,
                clipBottom: vh,
                renderer: renderer
            )
        }
    }
}
