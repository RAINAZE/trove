import AppKit
import CTroveFFI
import Foundation
import Metal
import ObjectiveC.runtime
import QuartzCore

// MARK: - SP-1 Pre-Attentive ⌥ X-Ray Overlay (#78 bits 7..=10) & 500k Macro Terrain Bridge

private var kWallXRayTerrainControllerAssocKey: UInt8 = 0

@MainActor
private final class WallXRayAndTerrainController {
    weak var host: MetalWallHostView?
    let hostId: UInt
    var isOptionXRayActive: Bool = false
    var flagsMonitor: Any? = nil
    var terrainJumpObserver: NSObjectProtocol? = nil
    var extendedMetaCache = BoundedWallCardExtendedMetaCache(maxEntries: 2048)
    var candidateIndicesScratch: [UInt32] = []
    var missingIndicesScratch: [UInt32] = []

    // Same-screen lineage filament peers for the focal (hovered or primary selected) card
    struct Focus: Equatable {
        let library: ObjectIdentifier
        let itemID: String
        let revision: UInt64
        let metadata: UInt64
        let vault: UInt64
    }
    var focus: Focus?
    var lineagePeerIds: Set<String> = []
    var lineageFetchTask: Task<Void, Never>? = nil

    func clearLineage() {
        lineageFetchTask?.cancel()
        lineageFetchTask = nil
        focus = nil
        lineagePeerIds.removeAll()
    }

    // Macro terrain publication throttle & scroll-end settle tracking
    var lastTerrainPublishTime: CFTimeInterval = 0.0
    var lastTerrainLayoutId: ObjectIdentifier? = nil
    var lastTerrainScrollY64: Double = -1.0
    var lastTerrainViewportH: Double = -1.0
    var lastTerrainMinY64: Double = 0.0
    var lastTerrainMaxY64: Double = -1.0
    var lastTerrainScrolling: Bool = false
    var terrainSettleWork: DispatchWorkItem? = nil

    init(host: MetalWallHostView) {
        self.host = host
        self.hostId = UInt(bitPattern: ObjectIdentifier(host))
        self.candidateIndicesScratch.reserveCapacity(128)
        self.missingIndicesScratch.reserveCapacity(128)
        installMonitors()
    }

    deinit {
        if let mon = flagsMonitor {
            NSEvent.removeMonitor(mon)
        }
        if let obs = terrainJumpObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        lineageFetchTask?.cancel()
        terrainSettleWork?.cancel()
        let dyingHostId = hostId
        Task { @MainActor in
            MacroTerrainStateStore.shared.unregister(hostId: dyingHostId)
        }
    }

    private func installMonitors() {
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self, let host = self.host else { return event }
            self.handleOptionModifierChange(event.modifierFlags, host: host)
            return event
        }

        let targetHostId = hostId
        terrainJumpObserver = NotificationCenter.default.addObserver(
            forName: .troveWallTerrainJumpRequested,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                guard let self, let host = self.host else { return }
                if let reqId = note.userInfo?["hostObjectId"] as? UInt, reqId != 0 && reqId != targetHostId {
                    return
                }
                guard let targetY = note.userInfo?["targetY64"] as? Double, targetY.isFinite else { return }
                let contentH = host.activeLayout?.totalHeight64 ?? Double(host.documentView.frame.height)
                let (minSY, maxSY) = host.scrollYBounds64(forContentHeight64: contentH)
                let clampedY = min(maxSY, max(minSY, targetY))
                host.setScrollY64(clampedY, resetVelocity: true)
                host.publishMacroTerrainSnapshotForceNow(markScrolling: true)
                host.scheduleTerrainScrollSettlePublish()
                host.requestRender()
            }
        }
    }

    private func handleOptionModifierChange(_ flags: NSEvent.ModifierFlags, host: MetalWallHostView) {
        let relevant = flags.intersection([.option, .command, .control, .shift])
        let soloOptionHeld = (relevant == .option)
        let eligible: Bool = {
            guard soloOptionHeld,
                  let win = host.window,
                  win.isKeyWindow,
                  !host.isHiddenOrHasHiddenAncestor,
                  !PrivacyVaultController.shared.isPrivacyShieldActive,
                  !ClipboardService.isTextInputFirstResponder()
            else { return false }
            if let st = host.appState,
               st.lightboxItemIdx != nil || st.compareItemIndices != nil || st.surveyItemIndices != nil || st.showQuickJump
            {
                return false
            }
            return true
        }()

        if eligible != isOptionXRayActive {
            isOptionXRayActive = eligible
            if !eligible {
                clearLineage()
            }
            host.requestRender()
        }
    }
}

extension MetalWallHostView {
    private var xrayTerrainController: WallXRayAndTerrainController? {
        objc_getAssociatedObject(self, &kWallXRayTerrainControllerAssocKey) as? WallXRayAndTerrainController
    }

    var isOptionXRayActive: Bool {
        (xrayTerrainController?.isOptionXRayActive ?? false)
            || (appState?.searchDSL.stickyXRayOverlay ?? false)
    }

    func ensureXRayAndTerrainHooksInstalled() {
        if xrayTerrainController != nil { return }
        let ctrl = WallXRayAndTerrainController(host: self)
        objc_setAssociatedObject(
            self,
            &kWallXRayTerrainControllerAssocKey,
            ctrl,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
    }

    private func isTerrainScrollCurrentlyActive(now: CFTimeInterval) -> Bool {
        if isTrackpadScrollPhaseActive || isScrollMomentumActive || smoothScrollTargetY != nil
            || zoomSession != nil || resizeSession != nil
        {
            return true
        }
        if scrollVelocity > 6.0 {
            return true
        }
        if lastScrollTime > 0.0 && (now - lastScrollTime) < 0.24 {
            return true
        }
        return false
    }

    func unregisterMacroTerrainSnapshot() {
        xrayTerrainController?.terrainSettleWork?.cancel()
        xrayTerrainController?.terrainSettleWork = nil
        syncNativeVerticalScrollerSuppression(terrainRailActive: false)
        let hostId = UInt(bitPattern: ObjectIdentifier(self))
        MacroTerrainStateStore.shared.unregister(hostId: hostId)
    }

    func syncTerrainScrollerSuppressionIfNeeded() {
        guard let st = appState, let lay = activeLayout else {
            syncNativeVerticalScrollerSuppression(terrainRailActive: false)
            return
        }
        let vpH = max(1.0, Double(bounds.height))
        let (minSY, maxSY) = scrollYBounds64(forContentHeight64: lay.totalHeight64)
        let span = max(0.0, maxSY - minSY)
        let winId = window.map(ObjectIdentifier.init)
        let drawerOpen = MacroTerrainStateStore.shared.isVisualTrailsDrawerOpen(forWindow: winId)
        let railActive = st.displayOptions.showTerrainScrollbar
            && !drawerOpen
            && lay.count >= MacroTerrainStateStore.autoActivationMinItems
            && !lay.terrainBuckets.isEmpty
            && span > max(120.0, vpH * 0.35)
        syncNativeVerticalScrollerSuppression(terrainRailActive: railActive)
    }

    func publishMacroTerrainSnapshotForceNow(markScrolling: Bool = false) {
        ensureXRayAndTerrainHooksInstalled()
        guard let st = appState, let lay = activeLayout, let lib = st.libHandle else {
            syncNativeVerticalScrollerSuppression(terrainRailActive: false)
            return
        }
        publishMacroTerrainSnapshotIfNeeded(
            layout: lay,
            scrollY64: currentScrollY64,
            viewportHeight: max(1.0, Double(bounds.height)),
            appState: st,
            lib: lib,
            forceImmediate: true,
            forceScrolling: markScrolling
        )
    }

    func scheduleTerrainScrollSettlePublish() {
        ensureXRayAndTerrainHooksInstalled()
        guard let ctrl = xrayTerrainController else { return }
        ctrl.terrainSettleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let now = CACurrentMediaTime()
            if self.isTrackpadScrollPhaseActive || self.isScrollMomentumActive
                || self.smoothScrollTargetY != nil || self.zoomSession != nil || self.resizeSession != nil
            {
                self.scheduleTerrainScrollSettlePublish()
                return
            }
            if self.lastScrollTime > 0.0 && (now - self.lastScrollTime) < 0.22 {
                self.scheduleTerrainScrollSettlePublish()
                return
            }
            self.scrollVelocity = 0.0
            self.scrollSignedVelocity = 0.0
            self.publishMacroTerrainSnapshotForceNow(markScrolling: false)
        }
        ctrl.terrainSettleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26, execute: work)
    }

    /// Publishes `#76 trove_layout_compute_v4_ex` 256-bucket terrain summary & live scroll state
    /// to `MacroTerrainStateStore.shared` at low overhead (throttled on scroll, instant on layout/viewport/settle changes).
    func publishMacroTerrainSnapshotIfNeeded(
        layout: TroveLayoutHandle,
        scrollY64: Double,
        viewportHeight: Double,
        appState st: AppState,
        lib: TroveLibraryHandle,
        forceImmediate: Bool = false,
        forceScrolling: Bool = false
    ) {
        guard let ctrl = xrayTerrainController else { return }
        let layId = ObjectIdentifier(layout)
        let now = CACurrentMediaTime()
        let (minSY, maxSY) = scrollYBounds64(forContentHeight64: layout.totalHeight64)
        let activelyScrolling = forceScrolling || isTerrainScrollCurrentlyActive(now: now)

        let layoutChanged = (ctrl.lastTerrainLayoutId != layId)
        let viewportChanged = abs(viewportHeight - ctrl.lastTerrainViewportH) > 1.0
        let boundsChanged = abs(minSY - ctrl.lastTerrainMinY64) > 1.0
            || abs(maxSY - ctrl.lastTerrainMaxY64) > 1.0
        let scrollingChanged = (activelyScrolling != ctrl.lastTerrainScrolling)
        let scrollDelta = abs(scrollY64 - ctrl.lastTerrainScrollY64)

        let span = max(0.0, maxSY - minSY)
        let winId = window.map(ObjectIdentifier.init)
        let drawerOpen = MacroTerrainStateStore.shared.isVisualTrailsDrawerOpen(forWindow: winId)
        let railActive = st.displayOptions.showTerrainScrollbar
            && !drawerOpen
            && layout.count >= MacroTerrainStateStore.autoActivationMinItems
            && !layout.terrainBuckets.isEmpty
            && span > max(120.0, viewportHeight * 0.35)
        syncNativeVerticalScrollerSuppression(terrainRailActive: railActive)

        guard forceImmediate
            || layoutChanged
            || viewportChanged
            || boundsChanged
            || scrollingChanged
            || (scrollDelta > 0.75 && (now - ctrl.lastTerrainPublishTime) >= 0.028)
        else {
            return
        }
        ctrl.lastTerrainLayoutId = layId
        ctrl.lastTerrainScrollY64 = scrollY64
        ctrl.lastTerrainViewportH = viewportHeight
        ctrl.lastTerrainMinY64 = minSY
        ctrl.lastTerrainMaxY64 = maxSY
        ctrl.lastTerrainScrolling = activelyScrolling
        ctrl.lastTerrainPublishTime = now

        let hostId = ctrl.hostId
        let store = MacroTerrainStateStore.shared
        store.update(
            hostId: hostId,
            buckets: layout.terrainBuckets,
            totalHeight64: layout.totalHeight64,
            minScrollY64: minSY,
            maxScrollY64: maxSY,
            scrollY64: scrollY64,
            viewportHeight: viewportHeight,
            totalCount: layout.count,
            sortMode: st.sortKey,
            sections: layout.sections,
            isActivelyScrolling: activelyScrolling
        )
        store.previewProvider = { [weak self] bucketIdx in
            self?.buildTerrainHoverPreview(forBucketIndex: bucketIdx)
        }
    }

    private func buildTerrainHoverPreview(forBucketIndex bucketIdx: Int) -> MacroTerrainHoverPreview? {
        guard let st = appState,
              let lay = activeLayout,
              let lib = st.libHandle,
              !lay.terrainBuckets.isEmpty,
              lay.count > 0
        else { return nil }
        let bCount = lay.terrainBuckets.count
        let clamped = max(0, min(bCount - 1, bucketIdx))
        let bucket = lay.terrainBuckets[clamped]
        let frac = (Double(clamped) + 0.5) / Double(bCount)
        var cumulative = 0
        for i in 0..<clamped {
            cumulative += Int(lay.terrainBuckets[i].count)
        }
        cumulative += Int(bucket.count / 2)
        let approxPos = max(0, min(lay.count - 1, cumulative))
        let sectionLabel = lay.sections.last(where: { ($0.y64 / max(1.0, lay.totalHeight64)) <= frac + 0.005 })?.label

        var itemId = ""
        var itemName = sectionLabel ?? "#\(approxPos + 1)"
        var thumbPath: String? = nil
        if let rect = lay.rectV4(at: approxPos),
           !st.isItemHiddenInLockedVault(itemIdx: rect.item_idx)
        {
            itemId = fastItemId(for: rect.item_idx, lib: lib) ?? ""
            if let brief = lib.itemBrief(itemIdx: rect.item_idx), !brief.name.isEmpty {
                itemName = brief.name
            }
            let tp = lib.thumbPath(itemIdx: rect.item_idx)
            let op = lib.originalPath(itemIdx: rect.item_idx)
            thumbPath = AICoreMLSupport.preferredLocalAssetPath(primary: tp, fallback: op, skipDataless: true)
        }

        return MacroTerrainHoverPreview(
            bucketIndex: clamped,
            totalBuckets: bCount,
            approxRank: approxPos + 1,
            totalItems: lay.count,
            itemId: itemId,
            itemName: itemName,
            sectionLabel: sectionLabel,
            thumbPath: thumbPath,
            flags: bucket.flags,
            dominantColor: SIMD3<UInt8>(bucket.avg_r, bucket.avg_g, bucket.avg_b),
            bucketCount: bucket.count
        )
    }

    /// On-demand batch fetch of `#78` bits `7..=10` (`CardMetaSlabMask.sparseRAMMask`) strictly for visible cards while `⌥` is held.
    func prefetchVisibleXRayExtendedMetaSlab(lib: TroveLibraryHandle) {
        guard let ctrl = xrayTerrainController, isOptionXRayActive else { return }
        let rev = lib.rev
        ctrl.candidateIndicesScratch.removeAll(keepingCapacity: true)
        ctrl.missingIndicesScratch.removeAll(keepingCapacity: true)
        for item in overlayItemsScratch where item.width >= 54.0 && item.height >= 44.0 {
            ctrl.candidateIndicesScratch.append(item.rect.item_idx)
        }
        guard !ctrl.candidateIndicesScratch.isEmpty else { return }
        ctrl.extendedMetaCache.collectMissing(
            from: ctrl.candidateIndicesScratch,
            rev: rev,
            into: &ctrl.missingIndicesScratch
        )
        guard !ctrl.missingIndicesScratch.isEmpty else { return }
        let fetched = lib.itemsCardExtendedMetaSlab(
            itemIndices: ctrl.missingIndicesScratch,
            fieldsMask: CardMetaSlabMask.sparseRAMMask
        )
        ctrl.extendedMetaCache.storeBatch(
            indices: ctrl.missingIndicesScratch,
            values: fetched,
            rev: rev
        )
    }

    /// Resolves same-screen lineage peers (`asset_links` + shared `MoodboardDoc` co-occurrences) for the hovered or primary selected card.
    func refreshXRayLineagePeersIfNeeded(lib: TroveLibraryHandle) {
        guard let ctrl = xrayTerrainController,
              isOptionXRayActive,
              let st = appState
        else { return }
        let focalIdx: UInt32? = hoveredIdx ?? st.primarySelectedIndex ?? st.selectedItemIndices.first
        guard let focalIdx,
              !st.isItemHiddenInLockedVault(itemIdx: focalIdx),
              let focalId = fastItemId(for: focalIdx, lib: lib),
              !focalId.isEmpty
        else {
            if ctrl.focus != nil { ctrl.clearLineage() }
            return
        }
        let focus = WallXRayAndTerrainController.Focus(
            library: ObjectIdentifier(lib), itemID: focalId, revision: lib.rev,
            metadata: st.extendedMeta.revision, vault: st.privacyVault.stateRevision
        )
        if ctrl.focus == focus { return }
        ctrl.clearLineage()
        ctrl.focus = focus

        // The immutable board snapshot shares storage. Check visibility once, on
        // the main actor, after combining board and explicit link endpoints.
        let boards = st.extendedMeta.doc.moodboards
        ctrl.lineageFetchTask = Task.detached(priority: .userInitiated) { [weak self] in
            var peers = Set<String>()
            for board in boards {
                guard !Task.isCancelled else { return }
                if board.items.contains(where: { $0.itemId == focalId }) {
                    for node in board.items where node.itemId != focalId && !node.itemId.isEmpty {
                        peers.insert(node.itemId)
                    }
                }
            }
            if let detail = lib.itemDetailDict(itemIdx: focalIdx) {
                let links = TroveLibraryHandle.parseLinks(from: detail)
                for l in links {
                    if l.srcAssetId != focalId && !l.srcAssetId.isEmpty { peers.insert(l.srcAssetId) }
                    if l.dstAssetId != focalId && !l.dstAssetId.isEmpty { peers.insert(l.dstAssetId) }
                }
            }
            guard !Task.isCancelled else { return }
            let finalPeers = peers
            await MainActor.run { [weak self] in
                guard let self, let st = self.appState, st.libHandle === lib,
                      let c = self.xrayTerrainController, c.focus == focus else { return }
                c.lineagePeerIds = finalPeers.filter { !st.isItemHiddenInLockedVault(itemId: $0) }
                self.requestRender()
            }
        }
    }

    /// Emits GPU-only `⌥` X-Ray overlays: same-screen lineage filaments + `#78` bits `7..=10` micro-glyphs.
    func emitOptionXRayOverlayPass(
        renderer: MetalWallRenderer,
        textAtlas: WallGpuTextAtlas,
        viewportSize: CGSize,
        scale: CGFloat,
        isDark: Bool,
        lib: TroveLibraryHandle,
        frameSeq fSeq: UInt64
    ) {
        guard let ctrl = xrayTerrainController, isOptionXRayActive else { return }
        let vw = Float(max(1.0, viewportSize.width))
        let vh = Float(max(1.0, viewportSize.height))
        let clipTop = Float(topContentInset)
        let zeroCol = SIMD4<Float>(0, 0, 0, 0)
        let whiteText = SIMD4<Float>(0.98, 0.98, 0.99, 0.98)
        let darkPillBg = SIMD4<Float>(0.015, 0.018, 0.025, 0.84)

        // 1. Same-screen derivative / lineage Bezier filaments (focal card -> visible linked peer cards)
        if let focus = ctrl.focus, !ctrl.lineagePeerIds.isEmpty {
            var focalCenter: SIMD2<Float>? = nil
            var peerCenters: [SIMD2<Float>] = []
            for item in overlayItemsScratch {
                guard let iid = fastItemId(for: item.rect.item_idx, lib: lib) else { continue }
                let center = SIMD2<Float>(item.screenX + item.width * 0.5, item.screenY + item.height * 0.5)
                if iid == focus.itemID {
                    focalCenter = center
                } else if ctrl.lineagePeerIds.contains(iid) {
                    peerCenters.append(center)
                }
            }
            if let src = focalCenter, !peerCenters.isEmpty {
                let filamentCol = SIMD4<Float>(
                    MetalWallRenderer.srgbToLinear(0.22),
                    MetalWallRenderer.srgbToLinear(0.74),
                    MetalWallRenderer.srgbToLinear(0.97),
                    0.82
                )
                let endpointRing = SIMD4<Float>(
                    MetalWallRenderer.srgbToLinear(0.56),
                    MetalWallRenderer.srgbToLinear(0.88),
                    1.0,
                    0.96
                )
                // Anchor halo at focal card center
                renderer.appendOverlayShape(
                    OverlayShapeInstance(
                        rect: SIMD4<Float>(src.x - 6.0, src.y - 6.0, 12.0, 12.0),
                        fillColor: SIMD4<Float>(filamentCol.x, filamentCol.y, filamentCol.z, 0.25),
                        strokeColor: endpointRing,
                        params: SIMD4<Float>(6.0, 1.5, 0.0, clipTop)
                    )
                )
                for dst in peerCenters.prefix(24) {
                    let dx = dst.x - src.x
                    let dy = dst.y - src.y
                    let dist = hypotf(dx, dy)
                    guard dist > 12.0 else { continue }
                    let lift = min(90.0, max(24.0, dist * 0.22))
                    let cp1 = SIMD2<Float>(src.x + dx * 0.30, src.y + dy * 0.15 - lift)
                    let cp2 = SIMD2<Float>(src.x + dx * 0.70, src.y + dy * 0.85 - lift)
                    let steps = max(14, min(32, Int(dist / 16.0)))
                    for s in 1..<steps {
                        let t = Float(s) / Float(steps)
                        let u = 1.0 - t
                        let pt = u*u*u * src + 3*u*u*t * cp1 + 3*u*t*t * cp2 + t*t*t * dst
                        let dotR: Float = (s % 2 == 0) ? 2.1 : 1.5
                        renderer.appendOverlayShape(
                            OverlayShapeInstance(
                                rect: SIMD4<Float>(pt.x - dotR, pt.y - dotR, dotR * 2.0, dotR * 2.0),
                                fillColor: filamentCol,
                                strokeColor: zeroCol,
                                params: SIMD4<Float>(dotR, 0.0, 0.0, clipTop)
                            )
                        )
                    }
                    renderer.appendOverlayShape(
                        OverlayShapeInstance(
                            rect: SIMD4<Float>(dst.x - 4.5, dst.y - 4.5, 9.0, 9.0),
                            fillColor: filamentCol,
                            strokeColor: whiteText,
                            params: SIMD4<Float>(4.5, 1.0, 0.0, clipTop)
                        )
                    )
                }
            }
        }

        // 2. Per-card pre-attentive `#78` bits `7..=10` micro-glyphs (Quality / VLM / Rev+Links / C2PA)
        let rev = lib.rev
        ctrl.extendedMetaCache.withReadAccess(rev: rev) { lookupExt in
            for item in overlayItemsScratch {
                let r = item.rect
                let x = item.screenX
                let y = item.screenY
                let w = item.width
                let h = item.height
                guard w >= 54.0 && h >= 44.0, y + h >= -16.0 && y <= vh + 16.0 else { continue }
                guard let ext = lookupExt(r.item_idx) else { continue }

                // (a) Top hairline aesthetic/sharpness gauge bar (bit 7 quality)
                if let q = ext.quality, let score = q.aestheticScore ?? q.sharpScore {
                    let clamped = max(0.05, min(1.0, score))
                    let trackW = max(18.0, min(w - 16.0, 48.0))
                    let barX = x + 8.0
                    let barY = y + h - 6.0
                    let gaugeCol: SIMD4<Float> = clamped >= 0.72
                        ? SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.18), MetalWallRenderer.srgbToLinear(0.84), MetalWallRenderer.srgbToLinear(0.48), 0.95)
                        : (clamped >= 0.45
                            ? SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.22), MetalWallRenderer.srgbToLinear(0.74), MetalWallRenderer.srgbToLinear(0.97), 0.90)
                            : SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.96), MetalWallRenderer.srgbToLinear(0.62), MetalWallRenderer.srgbToLinear(0.12), 0.92))
                    renderer.appendOverlayShape(
                        OverlayShapeInstance(
                            rect: SIMD4<Float>(barX, barY, trackW, 2.5),
                            fillColor: SIMD4<Float>(0.02, 0.02, 0.03, 0.62),
                            strokeColor: zeroCol,
                            params: SIMD4<Float>(1.25, 0.0, 0.0, clipTop)
                        )
                    )
                    renderer.appendOverlayShape(
                        OverlayShapeInstance(
                            rect: SIMD4<Float>(barX, barY, trackW * clamped, 2.5),
                            fillColor: gaugeCol,
                            strokeColor: zeroCol,
                            params: SIMD4<Float>(1.25, 0.0, 0.0, clipTop)
                        )
                    )
                }

                // (b) Bottom-left 7pt C2PA honest source dot (bit 10 c2pa)
                if let c2pa = ext.c2pa {
                    let c2paCol: SIMD4<Float>
                    switch c2pa.digitalSourceType {
                    case .camera:
                        c2paCol = SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.18), MetalWallRenderer.srgbToLinear(0.82), MetalWallRenderer.srgbToLinear(0.45), 0.98)
                    case .aiGenerated:
                        c2paCol = SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.68), MetalWallRenderer.srgbToLinear(0.36), MetalWallRenderer.srgbToLinear(0.98), 0.98)
                    case .edited:
                        c2paCol = SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.24), MetalWallRenderer.srgbToLinear(0.62), MetalWallRenderer.srgbToLinear(0.98), 0.98)
                    case .unknown:
                        c2paCol = SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.96), MetalWallRenderer.srgbToLinear(0.64), MetalWallRenderer.srgbToLinear(0.12), 0.98)
                    }
                    let dotSize: Float = 8.0
                    renderer.appendOverlayShape(
                        OverlayShapeInstance(
                            rect: SIMD4<Float>(x + 7.0, y + h - 18.0, dotSize, dotSize),
                            fillColor: c2paCol,
                            strokeColor: whiteText,
                            params: SIMD4<Float>(dotSize * 0.5, 1.0, 0.0, clipTop)
                        )
                    )
                }

                // (c) Top-right Revision / Lineage depth micro-pill (bit 9 revLinks)
                let revCnt = ext.revisionCount ?? 0
                let lnkCnt = ext.linkCount ?? 0
                if (revCnt >= 2 || lnkCnt >= 1) && w >= 72.0 {
                    var parts: [String] = []
                    if revCnt >= 2 { parts.append("v\(revCnt)") }
                    if lnkCnt >= 1 { parts.append("⛓\(lnkCnt)") }
                    let badge = parts.joined(separator: "·")
                    if let shaped = textAtlas.shapedQuads(text: badge, fontKind: .badgePill, maxWidthPt: CGFloat(max(24.0, w - 20.0)), scale: scale, currentFrame: fSeq) {
                        let pw = min(w - 14.0, Float(shaped.totalSizePt.width) + 9.0)
                        let ph: Float = 16.0
                        let px = x + w - pw - 7.0
                        let py = y + h - ph - 8.0
                        emitBadgePill(
                            shaped,
                            rect: SIMD4<Float>(px, py, pw, ph),
                            fillColor: darkPillBg,
                            strokeColor: SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.22), MetalWallRenderer.srgbToLinear(0.74), MetalWallRenderer.srgbToLinear(0.97), 0.55),
                            cornerRadius: 5.0,
                            strokeWidth: 0.75,
                            textColor: whiteText,
                            clipTop: clipTop,
                            clipBottom: vh,
                            renderer: renderer
                        )
                    }
                }

                // (d) Subtle VLM style micro-tag on larger cards (bit 8 aiEnrichment)
                if w >= 116.0 && h >= 82.0,
                   let styleTag = ext.aiEnrichment?.style ?? ext.aiEnrichment?.lighting,
                   !styleTag.isEmpty,
                   let shaped = textAtlas.shapedQuads(text: styleTag, fontKind: .badgePill, maxWidthPt: CGFloat(max(36.0, w - 34.0)), scale: scale, currentFrame: fSeq)
                {
                    let pw = min(w - 20.0, Float(shaped.totalSizePt.width) + 10.0)
                    let ph: Float = 16.0
                    let px = x + (w - pw) * 0.5
                    let py = y + 28.0
                    emitBadgePill(
                        shaped,
                        rect: SIMD4<Float>(px, py, pw, ph),
                        fillColor: darkPillBg,
                        strokeColor: SIMD4<Float>(1.0, 1.0, 1.0, 0.22),
                        cornerRadius: 5.0,
                        strokeWidth: 0.6,
                        textColor: whiteText,
                        clipTop: clipTop,
                        clipBottom: vh,
                        renderer: renderer
                    )
                }
            }
        }

        // 3. Minimal transient whisper pill indicating active ⌥ X-Ray (disappears immediately when ⌥ released)
        let whisper = TroveL10n.t("wall.xray.active_pill", fallback: "⌥ X-Ray · 血缘 · 画质 · C2PA")
        if let shaped = textAtlas.shapedQuads(text: whisper, fontKind: .badgePill, maxWidthPt: CGFloat(max(120.0, vw - 40.0)), scale: scale, currentFrame: fSeq) {
            let pw = Float(shaped.totalSizePt.width) + 16.0
            let ph: Float = 22.0
            let px = (vw - pw) * 0.5
            let py = max(12.0, clipTop + 8.0)
            emitBadgePill(
                shaped,
                rect: SIMD4<Float>(px, py, pw, ph),
                fillColor: isDark ? SIMD4<Float>(0.02, 0.025, 0.035, 0.88) : SIMD4<Float>(0.03, 0.035, 0.045, 0.86),
                strokeColor: SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.22), MetalWallRenderer.srgbToLinear(0.74), MetalWallRenderer.srgbToLinear(0.97), 0.70),
                cornerRadius: 11.0,
                strokeWidth: 0.9,
                textColor: whiteText,
                clipTop: 0.0,
                clipBottom: vh,
                renderer: renderer
            )
        }
    }
}
