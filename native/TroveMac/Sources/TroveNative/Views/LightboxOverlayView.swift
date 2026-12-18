import AppKit
import SwiftUI

extension StagePresentationContext {
    /// A key event may arrive between updating the cursor and rendering its new brief.
    /// Ratings always belong to the active stage item, including a multi-selection review.
    func applyLightboxReviewKey(_ key: String, autoAdvance: CullAdvanceMode) -> Bool {
        let stars = Int(key)
        guard stars.map({ (0...5).contains($0) }) == true || key == "p" || key == "x" || key == "u" else { return false }
        guard let idx = activeLightboxItemIdx, let id = appState.libHandle?.itemId(itemIdx: idx) else { return true }
        let advance: Bool
        if let stars {
            advance = appState.updateItems(ids: [id], spec: ["star": stars]) && stars > 0
        } else {
            let flag: TriageFlag = key == "p" ? .pick : (key == "x" ? .reject : .none)
            advance = appState.setTriage(flag, forItemIds: [id]) && flag != .none
        }
        if advance && autoAdvance == (stars == nil ? .flag : .rating) && isCurrentLightboxItem(idx) { stepLightbox(1, from: idx) }
        return true
    }
}

struct LightboxOverlayView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var toastHud: ToastHudStore
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject var inspector: InspectorState
    let itemIdx: UInt32
    var presentationMode: StagePresentationMode = .inline

    init(
        appState: AppState,
        itemIdx: UInt32,
        presentationMode: StagePresentationMode = .inline
    ) {
        self.appState = appState
        self._toastHud = ObservedObject(wrappedValue: appState.toastHud)
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._inspector = ObservedObject(wrappedValue: appState.inspector)
        self.itemIdx = itemIdx
        self.presentationMode = presentationMode
    }

    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.openWindow) private var openWindow

    @ViewState var mediaKind: LightboxMediaKind = .staticImage
    @ViewState var stageKind: InspectionStageKind = .metal2DCanvas
    @ViewState var stageContext: AssetStageContext? = nil
    @ViewState var originalPath: String? = nil
    @ViewState var cachedThumbPath: String? = nil
    @ViewState private var cachedIsOriginalDataless: Bool = false
    @ViewState var cachedPositionText: String = ""
    @ViewState var cachedAssetLinks: [AssetLinkRecord] = []
    @ViewState var cachedItemAIPrivacy: Int = 0
    @ViewState var cachedFolderAIAllowed: Bool = true
    @ViewState private var filmstripWindow: LightboxFilmstripWindow?
    @ViewState var hasLoadedCurrentItem: Bool = false
    @ViewState private var isPrimaryPresented: Bool = false
    @ViewState var imagePixelSize: CGSize? = nil
    @ViewState var viewportSize: CGSize = .zero
    @ViewState var isOneToOneMode = false
    @ViewState var zoomScale: CGFloat = 1.0
    @ViewState var baseZoomScale: CGFloat = 1.0
    @ViewState var panOffset: CGSize = .zero
    @ViewState var dragStartOffset: CGSize = .zero
    @ViewState var rotationDegrees: Double = 0.0
    @ViewState var showCheckerboard = false
    @ViewState var isCleanMode = false
    @AppStorage("trove.lightbox.showFilmstrip") var showFilmstrip = true
    @ViewState var brief: ItemBrief? = nil
    @ViewState private var loadTask: Task<Void, Never>? = nil
    @ViewState private var preloadTask: Task<Void, Never>? = nil
    @ViewState private var hydrationLibraryByID: [String: ObjectIdentifier] = [:]
    @ViewState private var knnTask: Task<Void, Never>? = nil
    var autoAdvance: CullAdvanceMode { appState.cullAdvance }
    @ViewState var knnRecs: [KNNRecommendation] = []
    @ViewState var showKnnRecsPopover: Bool = false
    @ViewState var showQuickTagPopover: Bool = false
    @ViewState var quickTagDraft: String = ""
    @ViewState var quickTagSelectionIndex: Int = 0
    @ViewState var pinnedReferenceIdx: UInt32? = nil
    @ViewState var pinnedReferenceName: String = ""
    @ViewState var pinnedReferencePath: String? = nil
    @ViewState var pinnedReferenceItemId: String? = nil
    @ViewState var show2DInspectStrip: Bool = false
    @ViewState var userDismissedAuto2DInspect: Bool = false
    @ViewState var isCompactHUD: Bool = false
    @ViewState var showFaceOverlays: Bool = false
    @ViewState var editingFaceOverlay: FaceOverlayInfo? = nil
    @ViewState var faceNameDraft: String = ""
    @StateObject var videoController = LightboxVideoController()
    @StateObject var animatedController = LightboxAnimatedController()
    @StateObject var metalStageController = MetalMediaStageController()
    @ViewState var applePhotosMeta: ApplePhotosItemMeta? = nil
    @ViewState var applePhotosVersion: ApplePhotosVersionMode = .edited
    @ViewState var selectedArtboardPath: String? = nil
    @ViewState var pdfUseBookSpread: Bool = false
    @ViewState var pendingJumpBookPage: Int? = nil
    @ViewState var svgRecolorMode: SVGRecolorMode = .original
    @ViewState var svgCustomHex: String = "#0A84FF"
    @ViewState var isRoISelectionMode: Bool = false
    @ViewState var roiDragStart: CGPoint? = nil
    @ViewState var roiDragCurrent: CGPoint? = nil
    @StateObject var cmdKeyMonitor = TroveLocalKeyMonitor()
    @StateObject private var hostWindowRef = StageHostWindowRef()
    @StateObject var contextMenuBridge = LightboxContextMenuBridge()
    @FocusState private var isFocused: Bool

    @MainActor
    var stagePresentation: StagePresentationContext {
        StagePresentationContext(
            mode: presentationMode,
            appState: appState,
            windowManager: .shared,
            hostWindow: hostWindowRef.window,
            openDetachedStage: { req in
                openWindow(id: "detached-stage", value: req)
            }
        )
    }

    private var effectiveStageColorScheme: ColorScheme {
        appState.lightboxStageBackground.resolvedColorScheme(for: systemColorScheme)
    }

    private var stageBackdropStyle: StageBackdropStyle {
        appState.lightboxStageBackground.resolvedMetalBackdropStyle(
            for: systemColorScheme,
            checkerboard: showCheckerboard
        )
    }

    private func syncMetalStagePreferences() {
        let nextBackdrop = stageBackdropStyle
        if metalStageController.backdropStyle != nextBackdrop {
            metalStageController.backdropStyle = nextBackdrop
        }
        let nextHDR = appState.displayOptions.hdrDisplayMode
        if metalStageController.hdrDisplayMode != nextHDR {
            metalStageController.hdrDisplayMode = nextHDR
        }
        let nextLoupe = !isCleanMode
        if metalStageController.showLoupe != nextLoupe {
            metalStageController.showLoupe = nextLoupe
        }
        if metalStageController.rotationDegrees != rotationDegrees {
            metalStageController.rotationDegrees = rotationDegrees
        }
        metalStageController.needsPerFrameCameraSync = showFaceOverlays
    }

    /// 100% opaque darkroom / gallery stage backdrop — prevents any underlying list rows, stars,
    /// or floating batch bars from bleeding through Lightbox in either Dark or Light mode.
    private var stageBackgroundColor: Color {
        switch appState.lightboxStageBackground {
        case .auto:
            return systemColorScheme == .dark
                ? Color(red: 0.067, green: 0.067, blue: 0.075)
                : Color(red: 0.953, green: 0.953, blue: 0.961)
        case .black:
            return Color(red: 0.047, green: 0.047, blue: 0.055)
        case .midGray:
            return Color(white: 0.50)
        case .lightGray:
            return Color(white: 0.88)
        }
    }

    @MainActor
    var effectiveBackingScale: CGFloat {
        let winScale = hostWindowRef.window?.backingScaleFactor
            ?? NSApp?.keyWindow?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? displayScale
        return max(1.0, winScale > 0 ? winScale : max(1.0, displayScale))
    }

    var resolvedPixelSize: CGSize {
        if let px = imagePixelSize, px.width > 0, px.height > 0 {
            return px
        }
        if let w = brief?.width, let h = brief?.height, w > 0, h > 0 {
            return CGSize(width: CGFloat(w), height: CGFloat(h))
        }
        return CGSize(width: 1, height: 1)
    }

    @MainActor
    var currentScaleMetrics: LightboxScaleMetrics {
        MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: resolvedPixelSize,
            viewportSize: viewportSize,
            backingScaleFactor: effectiveBackingScale,
            rotationDegrees: rotationDegrees
        )
    }

    var supportsZoomAndRotate: Bool {
        stageKind.supportsZoomAndRotate && (mediaKind == .staticImage || mediaKind == .animatedImage)
    }

    var is2DStaticStage: Bool {
        stageKind == .metal2DCanvas && mediaKind == .staticImage
    }

    var hasAuto2DInspectContext: Bool {
        guard let ctx = stageContext else { return false }
        return ctx.traits.contains(.pixelArt) || ctx.traits.contains(.tileable)
    }

    var isPDFStage: Bool {
        guard stageKind == .pdfBookStage, let ctx = stageContext else { return false }
        return AssetTaxonomy.normalizeExt(ctx.ext) == "pdf"
    }

    var isOriginalDataless: Bool {
        cachedIsOriginalDataless
    }

    var safeOriginalPath: String? {
        guard let op = originalPath, !op.isEmpty, !cachedIsOriginalDataless else {
            return nil
        }
        return op
    }

    var inspectorLoupeThumbnail: NSImage? {
        guard appState.primarySelectedIndex == itemIdx,
              let expectedId = brief?.id, !expectedId.isEmpty,
              (inspector.selectedDetail?["id"] as? String) == expectedId
        else { return nil }
        return inspector.selectedImage
    }

    /// Guarded Frame-0 check to avoid briefly mounting MetalMediaStageView when Inspector already
    /// cached metadata for this exact item ID proving the asset is non-static (video/PDF/3D/animated).
    var shouldPreMountMetalStageOnFrameZero: Bool {
        if appState.primarySelectedIndex == itemIdx,
           let detail = inspector.selectedDetail,
           let cachedId = detail["id"] as? String, !cachedId.isEmpty,
           let expectedId = brief?.id ?? appState.libHandle?.itemId(itemIdx: itemIdx),
           cachedId == expectedId,
           let ext = detail["ext"] as? String,
           !ext.isEmpty
        {
            if LightboxMediaKind.fastClassify(ext: ext) != .staticImage {
                return false
            }
            let normExt = AssetTaxonomy.normalizeExt(ext)
            if normExt == "gif" || normExt == "apng" {
                return false
            }
            let traits = TroveLibraryHandle.parseTraits(from: detail)
            if traits.contains(.animated) {
                return false
            }
            let domain = TroveLibraryHandle.parseDomain(from: detail, fallbackExt: ext)
            if domain != .visual2d && domain != .unknown {
                return false
            }
            let rep = TroveLibraryHandle.parseRepresentation(from: detail)
            if rep == .virtual {
                return false
            }
            return true
        }
        return true
    }

    @MainActor
    func currentStageCursorLocation() -> CGPoint? {
        if mediaKind == .staticImage,
           let stageView = metalStageController.stageView,
           let win = stageView.window
        {
            let pt = stageView.convert(win.mouseLocationOutsideOfEventStream, from: nil)
            if stageView.bounds.contains(pt) {
                return pt
            }
        }
        return nil
    }

    var body: some View {
        ZStack {
            Rectangle()
                .fill(stageBackgroundColor)
                .ignoresSafeArea()

            // Structural 3-Zone Lightbox Layout (Top HUD | Pure Media Stage | Unified Bottom Dock).
            VStack(spacing: 0) {
                if !isCleanMode {
                    topHUD
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .padding(.bottom, pinnedReferenceIdx != nil ? 4 : 8)
                        .transaction { $0.animation = nil }

                    if pinnedReferenceIdx != nil {
                        pinnedReferenceBanner
                            .padding(.horizontal, 16)
                            .padding(.bottom, 6)
                    }
                }

                ZStack {
                    LightboxStageBackdropView(
                        onLeftClick: {
                            let isZoomed: Bool = (mediaKind == .staticImage)
                                ? (metalStageController.isOneToOneMode || metalStageController.zoomScale > 1.01)
                                : (isOneToOneMode || zoomScale > 1.01)
                            if !isZoomed {
                                closeLightboxAndStopReel()
                            }
                        },
                        contextMenuBuilder: { [weak contextMenuBridge] event, view in
                            contextMenuBridge?.buildMenu?(event, view)
                        }
                    )
                    .accessibilityHidden(true)

                    mediaStage
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.horizontal, isCleanMode ? 8 : 64)
                        .padding(.vertical, isCleanMode ? 8 : 4)

                    if !isCleanMode {
                        navArrowsOverlay
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if !isCleanMode {
                    bottomDock
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 12)
                }
            }

            if isCleanMode {
                cleanModeRestoreButton
            }
        }
        .background(
            ZStack {
                StageHostWindowAccessor(ref: hostWindowRef) { win in
                    if case .detached(let windowId) = presentationMode {
                        WorkspaceWindowManager.shared.attachDetachedStageWindow(win, id: windowId)
                    }
                }
                GeometryReader { geo in
                    Color.clear
                        .onAppear {
                            let compact = geo.size.width < 840
                            if isCompactHUD != compact { isCompactHUD = compact }
                        }
                        .troveOnChange(of: geo.size.width) { _, nextW in
                            let compact = nextW < 840
                            if isCompactHUD != compact { isCompactHUD = compact }
                        }
                }
            }
            .allowsHitTesting(false)
        )
        .environment(\.colorScheme, effectiveStageColorScheme)
        .focusable()
        .focused($isFocused)
        .troveFocusEffectDisabled()
        .onAppear(perform: handleLightboxAppear)
        .troveOnChange(of: itemIdx) { _, _ in handleLightboxItemChanged() }
        .troveOnChange(of: showFaceOverlays) { _, on in
            metalStageController.needsPerFrameCameraSync = on
        }
        .troveOnChange(of: showCheckerboard) { _, _ in syncMetalStagePreferences() }
        .troveOnChange(of: appState.lightboxStageBackground) { _, _ in syncMetalStagePreferences() }
        .troveOnChange(of: systemColorScheme) { _, _ in syncMetalStagePreferences() }
        .troveOnChange(of: appState.displayOptions.hdrDisplayMode) { _, _ in syncMetalStagePreferences() }
        .troveOnChange(of: isCleanMode) { _, _ in syncMetalStagePreferences() }
        .troveOnChange(of: showFilmstrip && !isCleanMode) { _, _ in rebuildFilmstripWindow() }
        .troveOnChange(of: mediaKind) { _, _ in
            updateCommandZoomMonitorHandler()
            syncLightboxContextMenuBridge()
        }
        .troveOnChange(of: stageKind) { _, _ in
            updateCommandZoomMonitorHandler()
            syncLightboxContextMenuBridge()
        }
        .troveOnChange(of: appState.layoutRevision) { _, _ in refreshStageContextFromLibrary() }
        .troveOnChange(of: appState.activeReadOnlyReason) { _, _ in syncVideoWatchTrackingContext() }
        .onReceive(appState.sheetRouter.$showQuickJump.removeDuplicates()) { open in
            if !open {
                isFocused = true
            }
        }
        .onDisappear(perform: handleLightboxDisappear)
        .troveOnKeyPress(.tab) { handleTabKeyPress() }
        .troveOnKeyPress(.escape) { handleEscapeKeyPress() }
        .troveOnKeyPress(.space) { handleLightboxSpaceKey() ? .handled : .ignored }
        .troveOnKeyPress(.leftArrow, phases: [.down, .repeat]) { handleArrowKeyPress(delta: -1, modifiers: $0.modifiers) }
        .troveOnKeyPress(.rightArrow, phases: [.down, .repeat]) { handleArrowKeyPress(delta: 1, modifiers: $0.modifiers) }
        .troveOnKeyPress(.delete) { handleDeleteKeyPress() }
        .troveOnKeyPress(characters: Self.lightboxShortcutChars) { handleCharacterKeyPress($0) }
    }

    private static let lightboxShortcutChars = CharacterSet(
        charactersIn: "012345rRgGbBaAsSdDqQeEiIpPxXuUcCnNtTfFzZhHjJkKlLoOmM,.<>[]\\"
    )

    private var navArrowsOverlay: some View {
        HStack {
            navArrowButton(
                systemImage: "chevron.left",
                disabled: !stagePresentation.canStepLightbox(-1, from: itemIdx),
                label: TroveL10n.t("lightbox.nav.prev", fallback: "上一张素材"),
                helpText: TroveL10n.t("lightbox.nav.prev_help", fallback: "上一张素材 (←)")
            ) {
                stopHighlightReelIfActive()
                stagePresentation.stepLightbox(-1, from: itemIdx)
            }
            Spacer()
            navArrowButton(
                systemImage: "chevron.right",
                disabled: !stagePresentation.canStepLightbox(1, from: itemIdx),
                label: TroveL10n.t("lightbox.nav.next", fallback: "下一张素材"),
                helpText: TroveL10n.t("lightbox.nav.next_help", fallback: "下一张素材 (→)")
            ) {
                stopHighlightReelIfActive()
                stagePresentation.stepLightbox(1, from: itemIdx)
            }
        }
        .padding(.horizontal, 16)
    }

    private var cleanModeRestoreButton: some View {
        VStack {
            HStack {
                Spacer()
                Button {
                    troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, TroveMotion.subtleState) {
                        isCleanMode = false
                    }
                } label: {
                    Label(TroveL10n.t("lightbox.clean.restore", fallback: "显示控制栏 (Tab)"), systemImage: "eye")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .troveDarkStageGlassPill(interactive: true)
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .accessibilityLabel(TroveL10n.t("lightbox.clean.restore_a11y", fallback: "退出纯净全屏并显示控制栏"))
                .help(TroveL10n.t("lightbox.clean.restore", fallback: "显示控制栏 (Tab)"))
            }
            Spacer()
        }
        .padding(16)
    }

    /// The stage and the overlay can notice the same cloud placeholder in one frame.
    /// Keep a single view refresh per request, even when the user navigates away and back.
    func hydrateLightboxItem(_ id: String) {
        guard let lib = appState.libHandle else { return }
        let library = ObjectIdentifier(lib)
        guard hydrationLibraryByID[id] != library else { return }
        hydrationLibraryByID[id] = library
        Task { @MainActor in
            guard appState.libHandle === lib else { return }
            let ok = await appState.hydrateItem(id: id)
            guard hydrationLibraryByID[id] == library else { return }
            hydrationLibraryByID[id] = nil
            guard ok, appState.libHandle === lib, brief?.id == id,
                  stagePresentation.isCurrentLightboxItem(itemIdx) else { return }
            if stageKind == .videoMotionStage, videoController.isAwaitingCloudVideo, let path = originalPath {
                videoController.teardown()
                videoController.load(url: URL(fileURLWithPath: path), itemId: id)
            }
            loadItem()
        }
    }

    @MainActor
    private func syncLightboxContextMenuBridge() {
        let bridge = contextMenuBridge
        bridge.buildMenu = { event, view in
            buildLightboxContextMenu(for: event, in: view)
        }
        bridge.onCloudDownload = {
            guard let iid = brief?.id ?? appState.libHandle?.itemId(itemIdx: itemIdx), !iid.isEmpty else { return }
            hydrateLightboxItem(iid)
        }
        bridge.onCloudEvict = {
            guard let iid = brief?.id ?? appState.libHandle?.itemId(itemIdx: itemIdx), !iid.isEmpty else { return }
            Task { @MainActor in
                _ = await appState.evictItems(ids: [iid])
            }
        }
        bridge.onCloudResolveConflict = {
            appState.openBatchSheet(.syncConflict)
        }
        metalStageController.contextMenuBuilder = { [weak bridge] event, view in
            bridge?.buildMenu?(event, view)
        }
    }

    @MainActor
    private func syncMetalStageCallbacks() {
        syncLightboxContextMenuBridge()
        let stage = metalStageController
        let expectedIdx = itemIdx
        stage.onDatalessAssetEncountered = { _, itemId in
            guard let iid = itemId, !iid.isEmpty, appState.cloudSyncPolicy.autoHydrateOnLightbox else { return }
            hydrateLightboxItem(iid)
        }
        stage.onPrimaryPresented = { _ in
            guard stagePresentation.isCurrentLightboxItem(expectedIdx) else { return }
            if !isPrimaryPresented {
                isPrimaryPresented = true
            }
            if let lib = appState.libHandle {
                preloadStaticNeighbors(lib: lib)
            }
        }
        animatedController.onSingleFrameStaticFallback = { path in
            guard stagePresentation.isCurrentLightboxItem(expectedIdx) else { return }
            animatedController.teardown()
            mediaKind = .staticImage
            stageKind = .metal2DCanvas
            syncMetalStagePreferences()
            metalStageController.loadPrimary(
                path: path,
                itemId: brief?.id,
                mediaPipeline: appState.mediaPipeline,
                resetView: true
            )
            applyPinnedReferenceIfNeeded()
        }
    }

    private func handleLightboxAppear() {
        AudioHoverPreviewController.shared.stopImmediately()
        syncVideoWatchTrackingContext()
        isFocused = true
        syncMetalStageCallbacks()
        if appState.lightboxHighlightPersonId != nil {
            showFaceOverlays = true
        }
        syncMetalStagePreferences()
        installCommandZoomMonitor()
        loadItem()
    }

    private func handleLightboxItemChanged() {
        editingFaceOverlay = nil
        showQuickTagPopover = false
        showKnnRecsPopover = false
        userDismissedAuto2DInspect = false
        selectedArtboardPath = nil
        pdfUseBookSpread = false
        pendingJumpBookPage = nil
        svgRecolorMode = .original
        isRoISelectionMode = false
        roiDragStart = nil
        roiDragCurrent = nil
        if appState.lightboxHighlightPersonId != nil {
            showFaceOverlays = true
        }
        resetTransform()
        syncMetalStageCallbacks()
        syncMetalStagePreferences()
        updateCommandZoomMonitorHandler()
        loadItem()
    }

    private func handleLightboxDisappear() {
        removeCommandZoomMonitor()
        metalStageController.onPrimaryPresented = nil
        metalStageController.onDatalessAssetEncountered = nil
        metalStageController.contextMenuBuilder = nil
        animatedController.onSingleFrameStaticFallback = nil
        contextMenuBridge.clear()
        hydrationLibraryByID.removeAll()
        loadTask?.cancel()
        preloadTask?.cancel()
        knnTask?.cancel()
        stopHighlightReelIfActive()
        videoController.teardown()
        animatedController.teardown()
    }

    // MARK: - Collapsible Filmstrip

    @MainActor
    func rebuildFilmstripWindow() {
        let qh = appState.queryHandle
        let ids = appState.review.lightboxIDs
        let total = ids?.count ?? qh?.total ?? 0
        guard showFilmstrip, !isCleanMode, let lib = appState.libHandle, total > 0 else {
            if filmstripWindow != nil { filmstripWindow = nil }
            return
        }
        let center = ids == nil ? qh?.pos(for: itemIdx) : appState.reviewLightboxPosition(itemIdx)
        let source = LightboxFilmstripWindow.Source(
            library: ObjectIdentifier(lib), revision: lib.rev,
            vaultRevision: appState.privacyVault.stateRevision, inTrash: appState.scope == .trash,
            isReview: ids != nil
        )
        let next = LightboxFilmstripWindow(
            source: source, previous: filmstripWindow, center: center ?? 0, total: total,
            reviewIDs: ids, resolve: { pos in
                if let ids { return appState.review.resolve(ids[pos], in: appState) }
                return qh?.itemIdx(at: pos)
            }
        ) { idx in
            let b = lib.itemBrief(itemIdx: idx)
            let iid = b?.id ?? lib.itemId(itemIdx: idx) ?? "idx_\(idx)"
            let thumbP = lib.thumbPath(itemIdx: idx)
            let origP = lib.originalPath(itemIdx: idx)
            let path = thumbP ?? origP
            let ext = AssetTaxonomy.normalizeExt(b?.ext ?? (origP.map { URL(fileURLWithPath: $0).pathExtension } ?? ""))
            let parsedDomain = b?.domain.flatMap { AssetDomain(wireKey: $0) }
            let domain: AssetDomain = (parsedDomain != nil && parsedDomain != .unknown)
                ? parsedDomain!
                : AssetTaxonomy.domain(forExt: ext)
            let isVirtual = (b?.representation?.lowercased() == "virtual")
            var vKind: VirtualPayloadKind? = nil
            var hexes: [String] = []
            if isVirtual, let det = lib.itemDetailDict(itemIdx: idx),
               let payload = TroveLibraryHandle.parsePayload(from: det)
            {
                vKind = payload.typedKind
                if vKind == .palette || vKind == .gradient || vKind == .designTokens {
                    hexes = Self.extractFilmstripHexSwatches(from: payload.bodyJson ?? payload.bodyText)
                }
            }
            return LightboxFilmstripEntry(
                idx: idx,
                itemId: iid,
                path: path,
                origPath: origP,
                ext: ext,
                domain: domain,
                isVirtual: isVirtual,
                virtualKind: vKind,
                paletteHexes: hexes
            )
        }
        if filmstripWindow != next { filmstripWindow = next }
    }

    private static let filmstripHexRegex: NSRegularExpression? = try? NSRegularExpression(pattern: "#([0-9A-Fa-f]{6})")

    private static func extractFilmstripHexSwatches(from raw: String) -> [String] {
        guard !raw.isEmpty, let regex = filmstripHexRegex else { return [] }
        let ns = raw as NSString
        let matches = regex.matches(in: raw, range: NSRange(location: 0, length: min(ns.length, 4096)))
        var out: [String] = []
        var seen: Set<String> = []
        for m in matches {
            let hex = ns.substring(with: m.range).uppercased()
            if seen.insert(hex).inserted {
                out.append(hex)
                if out.count >= 5 { break }
            }
        }
        return out
    }

    @ViewBuilder
    var lightboxFilmstrip: some View {
        let entries = filmstripWindow?.entries ?? []
        if entries.count > 1 {
            let idealW = CGFloat(entries.count) * 48.0 + CGFloat(max(0, entries.count - 1)) * 4.0 + 24.0
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 4) {
                        ForEach(entries) { entry in
                            let isCurrent = entry.idx == itemIdx
                            Button {
                                if entry.idx != itemIdx {
                                    stopHighlightReelIfActive()
                                }
                                stagePresentation.navigateLightbox(to: entry.idx)
                            } label: {
                                LightboxFilmstripThumbCell(
                                    entry: entry,
                                    isCurrent: isCurrent,
                                    deferUncachedDecode: !isPrimaryPresented,
                                    colorSchemeContrast: colorSchemeContrast
                                )
                                .id(entry)
                            }
                            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                            .id(entry.idx)
                            .accessibilityLabel(
                                isCurrent
                                    ? TroveL10n.t("lightbox.filmstrip.current_a11y", fallback: "当前胶片项")
                                    : TroveL10n.t("lightbox.filmstrip.jump_a11y", fallback: "跳转至该素材")
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                }
                .frame(height: 56)
                .frame(maxWidth: min(760, idealW))
                .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)
                .onAppear {
                    proxy.scrollTo(itemIdx, anchor: .center)
                }
                .troveOnChange(of: itemIdx) { _, next in
                    let event = NSApp.currentEvent
                    let repeating = event?.type == .keyDown && event?.isARepeat == true
                    troveWithAnimation(enabled: appState.displayOptions.enableAnimations && !repeating, reduceMotion: reduceMotion, .easeOut(duration: 0.16)) {
                        proxy.scrollTo(next, anchor: .center)
                    }
                }
            }
        }
    }

    // MARK: - 1:1 Original Pixel & Fit Mode Actions

    @MainActor
    func rotateClockwiseAndPersist() {
        troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.22)) {
            rotationDegrees += 90
            metalStageController.rotationDegrees = rotationDegrees
            if let iid = brief?.id {
                appState.setRotationQuarters(Int((rotationDegrees / 90.0).rounded()), for: iid)
            }
            if mediaKind == .staticImage {
                if metalStageController.isOneToOneMode {
                    metalStageController.zoomToOneToOne()
                }
            } else if isOneToOneMode {
                let nextMetrics = MediaImageDecoder.computeLightboxScaleMetrics(
                    imagePixelSize: resolvedPixelSize,
                    viewportSize: viewportSize,
                    backingScaleFactor: effectiveBackingScale,
                    rotationDegrees: rotationDegrees
                )
                zoomScale = nextMetrics.oneToOneZoomScale
                baseZoomScale = nextMetrics.oneToOneZoomScale
                panOffset = .zero
                dragStartOffset = .zero
            }
        }
    }

    @MainActor
    func setFitMode() {
        if mediaKind == .staticImage {
            metalStageController.zoomToFit()
            return
        }
        troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.24)) {
            isOneToOneMode = false
            zoomScale = 1.0
            baseZoomScale = 1.0
            panOffset = .zero
            dragStartOffset = .zero
        }
    }

    @MainActor
    func setOneToOneMode(anchorInViewport: CGPoint? = nil) {
        if mediaKind == .staticImage {
            metalStageController.zoomToOneToOne(anchorInView: anchorInViewport)
            return
        }
        let metrics = currentScaleMetrics
        let targetScale = metrics.oneToOneZoomScale
        var targetPan: CGSize = .zero
        if let pt = anchorInViewport, viewportSize.width > 10, viewportSize.height > 10 {
            // Keep pixel at `pt` stationary when scaling from 1.0 -> targetScale (exact < 1px error)
            let dx = pt.x - viewportSize.width * 0.5
            let dy = pt.y - viewportSize.height * 0.5
            let visW = max(1, metrics.fittedPointSize.width * targetScale)
            let visH = max(1, metrics.fittedPointSize.height * targetScale)
            let maxX = max(24.0, (visW - viewportSize.width) * 0.5 + 48.0)
            let maxY = max(24.0, (visH - viewportSize.height) * 0.5 + 48.0)
            targetPan = CGSize(
                width: min(maxX, max(-maxX, -dx * (targetScale - 1.0))),
                height: min(maxY, max(-maxY, -dy * (targetScale - 1.0)))
            )
        }
        troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.24)) {
            isOneToOneMode = true
            zoomScale = targetScale
            baseZoomScale = targetScale
            panOffset = targetPan
            dragStartOffset = targetPan
        }
    }

    @MainActor
    func toggleOneToOneMode(anchorInViewport: CGPoint? = nil) {
        guard supportsZoomAndRotate else { return }
        if mediaKind == .staticImage {
            metalStageController.toggleOneToOne(anchorInView: anchorInViewport)
            return
        }
        if isOneToOneMode || abs(zoomScale - 1.0) > 0.02 {
            setFitMode()
        } else {
            setOneToOneMode(anchorInViewport: anchorInViewport)
        }
    }

    @MainActor
    func commitQuickTag() {
        if let iid = brief?.id {
            let ts = TroveFormat.parseTags(quickTagDraft)
            if !ts.isEmpty { appState.appendTags(ts, toItemIds: [iid]) }
        }
        quickTagDraft = ""
        showQuickTagPopover = false
    }

    @ViewBuilder
    private func navArrowButton(
        systemImage: String,
        disabled: Bool,
        label: String,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.title3.weight(.semibold))
                .foregroundStyle(disabled ? Color.secondary.opacity(0.32) : Color.primary)
                .frame(width: 40, height: 40)
                .contentShape(Circle())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .disabled(disabled)
        .accessibilityLabel(label)
        .help(helpText)
        .troveDarkStageGlassPill(interactive: !disabled)
    }

    var canMutateLibraryStore: Bool {
        appState.activeReadOnlyReason == nil
    }

    private func syncVideoWatchTrackingContext() {
        videoController.watchTrackingLib = appState.libHandle
        videoController.watchTrackingIsReadOnly = !canMutateLibraryStore
    }

    func stopHighlightReelIfActive() {
        if appState.highlightReel.isActive {
            appState.stopHighlightReel()
        }
    }

    func closeLightboxAndStopReel() {
        stopHighlightReelIfActive()
        stagePresentation.closeLightbox()
    }

    private func resetTransform() {
        isOneToOneMode = false
        zoomScale = 1.0
        baseZoomScale = 1.0
        panOffset = .zero
        dragStartOffset = .zero
        rotationDegrees = 0.0
    }

    // MARK: - Loading, Cached Metadata, Deferred KNN & Neighbor GPU Preload

    @MainActor
    private func resolvedItemDetail(lib: TroveLibraryHandle, brief: ItemBrief?) -> [String: Any]? {
        if appState.primarySelectedIndex == itemIdx,
           let cached = appState.inspector.selectedDetail,
           let cachedId = cached["id"] as? String,
           !cachedId.isEmpty,
           let expectedId = brief?.id,
           cachedId == expectedId
        {
            return cached
        }
        return lib.itemDetailDict(itemIdx: itemIdx)
    }

    @MainActor
    func refreshStageContextFromLibrary() {
        guard let lib = appState.libHandle else { return }
        let b = lib.itemBrief(itemIdx: itemIdx)
        brief = b
        let origPath = lib.originalPath(itemIdx: itemIdx)
        let thumbPath = lib.thumbPath(itemIdx: itemIdx)
        originalPath = origPath
        cachedThumbPath = thumbPath
        let isOrigDataless: Bool = {
            guard let op = origPath, !op.isEmpty else { return false }
            return appState.cloudProvider.isDataless(path: op)
        }()
        cachedIsOriginalDataless = isOrigDataless
        cachedPositionText = stagePresentation.lightboxPositionText(for: itemIdx)
        let itemFlags = lib.itemPrivacyFlags(itemIdx: itemIdx)
        cachedItemAIPrivacy = itemFlags.noAI ? Int(ItemPrivacyFlags.noAI.rawValue) : 0
        cachedFolderAIAllowed = appState.isAIIndexingAllowed(itemIdx: itemIdx)
        rebuildFilmstripWindow()

        let safeOrigPath: String? = isOrigDataless ? nil : origPath
        let ext = b?.ext ?? ""
        let fastKind = LightboxMediaKind.fastClassify(ext: ext, fallbackPath: origPath)
        let detail = resolvedItemDetail(lib: lib, brief: b)
        let apMeta = ApplePhotosItemMeta.parse(from: detail)
        applePhotosMeta = apMeta
        cachedAssetLinks = TroveLibraryHandle.parseLinks(from: detail)
        let refreshedCtx = AssetStageContext(
            itemIdx: itemIdx,
            itemId: b?.id ?? "",
            name: b?.name ?? "",
            domain: TroveLibraryHandle.parseDomain(from: detail, fallbackExt: ext),
            representation: TroveLibraryHandle.parseRepresentation(from: detail),
            traits: TroveLibraryHandle.parseTraits(from: detail),
            compoundKind: TroveLibraryHandle.parseCompoundKind(from: detail),
            members: TroveLibraryHandle.parseMembers(from: detail),
            payload: TroveLibraryHandle.parsePayload(from: detail),
            domainMeta: TroveLibraryHandle.parseDomainMeta(from: detail),
            ext: ext,
            originalPath: safeOrigPath,
            legacyMediaKind: fastKind
        )
        if stageContext != refreshedCtx {
            stageContext = refreshedCtx
            let nextStage = InspectionStageRegistry.resolve(context: refreshedCtx)
            if nextStage != stageKind && !(stageKind == .animatedRaster && nextStage == .metal2DCanvas) {
                stageKind = nextStage
            }
        }
    }

    @MainActor
    private func loadItem() {
        loadTask?.cancel()
        preloadTask?.cancel()
        knnTask?.cancel()
        knnRecs = []
        imagePixelSize = nil
        isPrimaryPresented = false
        hasLoadedCurrentItem = false
        guard let lib = appState.libHandle else { return }

        let b = lib.itemBrief(itemIdx: itemIdx)
        brief = b
        if let iid = b?.id {
            rotationDegrees = Double(appState.rotationQuarters(for: iid) * 90)
        } else {
            rotationDegrees = 0
        }
        let origPath = lib.originalPath(itemIdx: itemIdx)
        let thumbPath = lib.thumbPath(itemIdx: itemIdx)
        originalPath = origPath
        cachedThumbPath = thumbPath
        let isOrigDataless: Bool = {
            guard let op = origPath, !op.isEmpty else { return false }
            return appState.cloudProvider.isDataless(path: op)
        }()
        cachedIsOriginalDataless = isOrigDataless
        cachedPositionText = stagePresentation.lightboxPositionText(for: itemIdx)
        let itemFlags = lib.itemPrivacyFlags(itemIdx: itemIdx)
        cachedItemAIPrivacy = itemFlags.noAI ? Int(ItemPrivacyFlags.noAI.rawValue) : 0
        cachedFolderAIAllowed = appState.isAIIndexingAllowed(itemIdx: itemIdx)
        rebuildFilmstripWindow()

        if isOrigDataless, let iid = b?.id, appState.cloudSyncPolicy.autoHydrateOnLightbox {
            hydrateLightboxItem(iid)
        }
        let safeOrigPath: String? = isOrigDataless ? nil : origPath

        let ext = b?.ext ?? ""
        let normExt = AssetTaxonomy.normalizeExt(ext)
        let fastKind = LightboxMediaKind.fastClassify(ext: ext, fallbackPath: origPath)
        let detail = resolvedItemDetail(lib: lib, brief: b)
        let apMeta = ApplePhotosItemMeta.parse(from: detail)
        applePhotosMeta = apMeta
        cachedAssetLinks = TroveLibraryHandle.parseLinks(from: detail)
        applePhotosVersion = .edited
        metalStageController.applePhotosVersion = .edited
        videoController.applePhotosVersion = .edited
        let ctx = AssetStageContext(
            itemIdx: itemIdx,
            itemId: b?.id ?? "",
            name: b?.name ?? "",
            domain: TroveLibraryHandle.parseDomain(from: detail, fallbackExt: ext),
            representation: TroveLibraryHandle.parseRepresentation(from: detail),
            traits: TroveLibraryHandle.parseTraits(from: detail),
            compoundKind: TroveLibraryHandle.parseCompoundKind(from: detail),
            members: TroveLibraryHandle.parseMembers(from: detail),
            payload: TroveLibraryHandle.parsePayload(from: detail),
            domainMeta: TroveLibraryHandle.parseDomainMeta(from: detail),
            ext: ext,
            originalPath: safeOrigPath,
            legacyMediaKind: fastKind
        )
        stageContext = ctx
        let resolvedStage = InspectionStageRegistry.resolve(context: ctx)

        if cachedFolderAIAllowed {
            scheduleDeferredKnnRecommendations(
                targetIdx: itemIdx,
                ownFolders: Set(detail?["folders"] as? [String] ?? b?.folders ?? []),
                ownTags: Set((detail?["tags"] as? [String] ?? b?.tags ?? []).map { $0.lowercased() }),
                lib: lib
            )
        }

        // Teardown inactive animated/audio controllers immediately; video teardown is deferred
        // until after Metal stage paints when transitioning Video -> Static Image (zero white flash).
        let targetIsVideoStage = (fastKind == .video || resolvedStage == .videoMotionStage)
        if targetIsVideoStage, AmbientAudioEngine.shared.isPlaying {
            AmbientAudioEngine.shared.pause()
        }
        // Virtual inline assets (Prompt / Code / Swatch / Easing / Bookmark) render directly without disk decode
        if ctx.payload != nil,
           (resolvedStage == .typographicPromptStage || resolvedStage == .codeSnippetStage
               || resolvedStage == .designAtomStage || resolvedStage == .archiveBrowserStage)
        {
            videoController.teardown()
            animatedController.teardown()
            metalStageController.suspendForBackgroundStage()
            stageKind = resolvedStage
            mediaKind = .staticImage
            hasLoadedCurrentItem = true
            isPrimaryPresented = true
            preloadStaticNeighbors(lib: lib)
            return
        }

        // GIF/APNG and indexed animations can open directly in the streaming decoder.
        // It handles single-frame fallback without opening ImageIO on the main thread.
        let detailFrameCount = (detail?["frameCount"] as? Int) ?? 0
        let isKnownAnimated = resolvedStage == .animatedRaster || ctx.traits.contains(.animated)
            || detailFrameCount > 1 || (safeOrigPath != nil && (normExt == "gif" || normExt == "apng"))
        if fastKind == .staticImage && isKnownAnimated {
            videoController.teardown()
            metalStageController.suspendForBackgroundStage()
            if let path = safeOrigPath { animatedController.load(path: path) }
            mediaKind = .animatedImage
            stageKind = .animatedRaster
            if let bw = b?.width, let bh = b?.height, bw > 0, bh > 0 {
                imagePixelSize = CGSize(width: CGFloat(bw), height: CGFloat(bh))
            }
            hasLoadedCurrentItem = true
            isPrimaryPresented = true
            preloadStaticNeighbors(lib: lib)
            return
        }

        animatedController.teardown()

        // Non-2D dedicated inspection stages route immediately without 2D Metal raster decode
        if fastKind != .staticImage || (resolvedStage != .metal2DCanvas && resolvedStage != .animatedRaster) {
            if !targetIsVideoStage { videoController.teardown() }
            metalStageController.suspendForBackgroundStage()
            stageKind = resolvedStage
            mediaKind = (fastKind == .staticImage) ? resolvedStage.legacyMediaKindEquivalent : fastKind
            hasLoadedCurrentItem = true
            isPrimaryPresented = true
            syncVideoWatchTrackingContext()
            if (fastKind == .video || resolvedStage == .videoMotionStage), let iid = b?.id, !appState.libraryPath.isEmpty {
                let libKey = TrovePaths.libraryKey(for: URL(fileURLWithPath: appState.libraryPath))
                let sqliteBM = appState.extendedMeta.loadVideoBookmarks(lib: lib, itemId: iid)
                let legacyBM = TrovePaths.loadVideoBookmarks(forLibraryKey: libKey, itemId: iid)
                let resolvedBM: [LightboxVideoBookmark]
                if sqliteBM.isEmpty && !legacyBM.isEmpty {
                    // Auto-migrate legacy STATE_DIR bookmarks into SQLite SSoT on first open
                    resolvedBM = legacyBM
                    if canMutateLibraryStore {
                        _ = appState.extendedMeta.saveVideoBookmarks(lib: lib, itemId: iid, bookmarks: legacyBM)
                    }
                } else if !sqliteBM.isEmpty && !legacyBM.isEmpty {
                    // Preserve extended range/note/color fields from rich mirror while keeping SQLite SSoT order
                    let richById = Dictionary(uniqueKeysWithValues: legacyBM.map { ($0.id, $0) })
                    resolvedBM = sqliteBM.map { bm in
                        guard let rich = richById[bm.id] else { return bm }
                        return LightboxVideoBookmark(
                            id: bm.id,
                            timestampSeconds: bm.timestampSeconds,
                            endTimestampSeconds: bm.endTimestampSeconds ?? rich.endTimestampSeconds,
                            label: bm.label,
                            note: bm.note.isEmpty ? rich.note : bm.note,
                            color: (bm.color == "blue" && rich.color != "blue") ? rich.color : bm.color
                        )
                    }
                } else {
                    resolvedBM = sqliteBM
                }
                videoController.loadBookmarks(resolvedBM)
                videoController.onBookmarksChanged = { [weak appState, weak lib] updated in
                    guard let appState, let lib, appState.activeReadOnlyReason == nil, appState.libHandle === lib else { return }
                    let saved = appState.extendedMeta.saveVideoBookmarks(lib: appState.libHandle, itemId: iid, bookmarks: updated)
                    if saved {
                        TrovePaths.saveVideoBookmarks(updated, forLibraryKey: libKey, itemId: iid)
                    }
                }
            }
            // Pre-warm neighbor static images in MetalStageTextureCache while viewing video/audio/3D
            // so pressing Left/Right to an adjacent static image renders on Frame 0 with zero flash.
            preloadStaticNeighbors(lib: lib)
            return
        }

        // Static 2D Metal Stage — load & synchronously present on the persistent warm Metal layer
        // BEFORE flipping `stageKind` and tearing down `videoController` (0-flash Video -> Image switch).
        selectedArtboardPath = nil
        svgRecolorMode = .original
        hasLoadedCurrentItem = true
        if let bw = b?.width, let bh = b?.height, bw > 0, bh > 0 {
            imagePixelSize = CGSize(width: CGFloat(bw), height: CGFloat(bh))
        }
        metalStageController.resetInspectModes(pixelArtHint: ctx.traits.contains(.pixelArt))
        syncMetalStagePreferences()

        if let stagePath = origPath ?? thumbPath {
            metalStageController.loadPrimary(
                path: stagePath,
                itemId: b?.id,
                mediaPipeline: appState.mediaPipeline,
                resetView: true
            )
            if isOrigDataless {
                isPrimaryPresented = true
            }
            if let rawPath = safeOrigPath,
               ctx.compoundKind == .rawJpgPair || metalStageController.isRAWAsset
            {
                let companion = ctx.members.first { m in
                    let role = m.role.lowercased()
                    let mExt = AssetTaxonomy.normalizeExt(m.ext)
                    guard let p = m.resolvedPath,
                          !p.isEmpty,
                          p != rawPath,
                          !ICloudPlatformService.isDataless(path: p)
                    else { return false }
                    return role.contains("jpg") || role.contains("jpeg") || role.contains("preview")
                        || role.contains("companion") || mExt == "jpg" || mExt == "jpeg" || mExt == "heic"
                }
                if let compPath = companion?.resolvedPath {
                    metalStageController.configureRAWCompanion(
                        rawPath: rawPath,
                        companionJpgPath: compPath,
                        itemId: b?.id,
                        mediaPipeline: appState.mediaPipeline
                    )
                }
            }
            applyPinnedReferenceIfNeeded()
        } else {
            isPrimaryPresented = true
        }
        mediaKind = .staticImage
        stageKind = .metal2DCanvas
        if !targetIsVideoStage { videoController.teardown() }

        // Only check unindexed WebP / PNG / AVIF / HEICS for multi-frame animation off-main (no 4096px CPU decode).
        if LightboxMediaKind.isAnimatedCandidateExt(ext),
           let op = safeOrigPath
        {
            let expectedIdx = itemIdx
            loadTask = Task.detached(priority: .utility) {
                guard !Task.isCancelled, MediaImageDecoder.imageFrameCount(atPath: op) > 1 else { return }
                let exactPx = MediaImageDecoder.probeOrientedPixelSize(atPath: op)
                await MainActor.run {
                    guard !Task.isCancelled, appState.libHandle === lib,
                          stagePresentation.isCurrentLightboxItem(expectedIdx) else { return }
                    animatedController.load(path: op)
                    self.mediaKind = .animatedImage
                    self.stageKind = .animatedRaster
                    self.isPrimaryPresented = true
                    if let exactPx { self.imagePixelSize = exactPx }
                }
            }
        }
    }

    /// Defers lightweight smart recommendations behind a 500ms settle at `.utility` priority.
    /// Never fires synchronous Vision neural inference (`VNGenerateImageFeaturePrintRequest`) or
    /// full-library `lib.allItemIds()` scans during Spacebar open or arrow scrubbing.
    @MainActor
    private func scheduleDeferredKnnRecommendations(
        targetIdx: UInt32,
        ownFolders: Set<String>,
        ownTags: Set<String>,
        lib: TroveLibraryHandle
    ) {
        knnTask = Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, appState.libHandle === lib,
                  stagePresentation.isCurrentLightboxItem(targetIdx) else { return }

            let recs: [KNNRecommendation]
            if appState.aiModels.isSemanticReady && appState.semanticEngine.indexedCount >= 3 {
                recs = await appState.vision.knnRecommendations(for: targetIdx, appState: appState)
            } else {
                let folders = appState.summary.folderById
                recs = await Task.detached(priority: .utility) {
                    let hits = lib.oklabSimilar(itemIdx: targetIdx, limit: 12)
                    guard !Task.isCancelled, !hits.isEmpty else { return [KNNRecommendation]() }
                    var folderScores: [String: Double] = [:]
                    var tagScores: [String: Double] = [:]
                    for h in hits where h.idx != targetIdx && h.idx != UInt32.max {
                        if Task.isCancelled { return [] }
                        let dist = sqrt(max(0.0, h.distSq))
                        let weight = 1.0 / (0.15 + dist)
                        guard let nb = lib.itemBrief(itemIdx: h.idx) else { continue }
                        for f in nb.folders where !ownFolders.contains(f) {
                            folderScores[f, default: 0] += weight
                        }
                        for t in nb.tags where !ownTags.contains(t.lowercased()) {
                            tagScores[t, default: 0] += weight
                        }
                    }
                    var out: [KNNRecommendation] = []
                    for (fid, sc) in folderScores.sorted(by: { $0.value > $1.value }).prefix(3) {
                        out.append(KNNRecommendation(id: "f:\(fid)", kind: "folder", value: fid, label: folders[fid]?.name ?? fid, score: sc))
                    }
                    for (tag, sc) in tagScores.sorted(by: { $0.value > $1.value }).prefix(6) {
                        out.append(KNNRecommendation(id: "t:\(tag)", kind: "tag", value: tag, label: tag, score: sc))
                    }
                    return out
                }.value
            }

            guard !Task.isCancelled, appState.libHandle === lib,
                  stagePresentation.isCurrentLightboxItem(targetIdx) else { return }
            knnRecs = recs
        }
    }

    /// Warms up to 2 neighbor static images directly into `MetalStageTextureCache` at viewport resolution
    /// after the active primary image has presented, cancelling immediately on rapid arrow navigation.
    @MainActor
    private func preloadStaticNeighbors(lib: TroveLibraryHandle) {
        preloadTask?.cancel()
        let provider = appState.cloudProvider
        let skipCloud = appState.cloudSyncPolicy.skipCloudOnlyInNeighborPreload
        let stage = metalStageController
        let vp = stage.viewportSize
        let fallbackSide = max(NSScreen.main?.frame.width ?? 1440, NSScreen.main?.frame.height ?? 900) * 0.85
        let logicalMax = (vp.width > 10 && vp.height > 10) ? max(vp.width, vp.height) : fallbackSide
        let viewportMaxPx = min(4096, max(2048, Int((logicalMax * effectiveBackingScale).rounded())))

        preloadTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 80_000_000)
            // Resolve after settling and in exactly the order the arrow keys will use,
            // including review sessions whose IDs differ from the wall query.
            let neighbors: [UInt32] = await MainActor.run {
                guard !Task.isCancelled, appState.libHandle === lib,
                      stagePresentation.isCurrentLightboxItem(itemIdx),
                      !appState.privacyVault.isPrivacyShieldActive else { return [] }
                return [1, -1].compactMap { appState.steppedLightboxItemIndex($0, from: itemIdx) }
            }
            for idx in neighbors {
                guard !Task.isCancelled else { return }
                guard let brief = lib.itemBrief(itemIdx: idx) else { continue }
                let ext = AssetTaxonomy.normalizeExt(brief.ext)
                guard ext != "gif", ext != "apng" else { continue }
                let original = lib.originalPath(itemIdx: idx)
                guard LightboxMediaKind.fastClassify(ext: ext, fallbackPath: original) == .staticImage,
                      let path = original ?? lib.thumbPath(itemIdx: idx), !path.isEmpty else { continue }
                if skipCloud, let original, provider.isDataless(path: original) { continue }
                await MainActor.run {
                    guard !Task.isCancelled, appState.libHandle === lib,
                          stagePresentation.isCurrentLightboxItem(itemIdx) else { return }
                    stage.preloadStaticNeighbor(path: path, viewportMaxPx: viewportMaxPx)
                }
            }
        }
    }
}
