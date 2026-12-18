import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    static let troveToggleVisualTrails = Notification.Name("com.trove.toggleVisualTrails")
    static let troveOpenAgentProposals = Notification.Name("com.trove.openAgentProposals")
}

private enum CanvasFormSegment: String, CaseIterable, Identifiable {
    case wall
    case list
    case atlas

    var id: String { rawValue }

    var label: String {
        switch self {
        case .wall: return TroveL10n.t("toolbar.canvas.wall", fallback: "墙面")
        case .list: return TroveL10n.t("toolbar.canvas.list", fallback: "列表")
        case .atlas: return TroveL10n.t("toolbar.canvas.atlas", fallback: "空间图集")
        }
    }

    var sfSymbol: String {
        switch self {
        case .wall: return "square.grid.2x2"
        case .list: return "list.bullet"
        case .atlas: return "rectangle.3.group"
        }
    }
}

private enum TopContextStripSlot: Equatable {
    case safeMode
    case syncConflict
    case icloudHydrating
    case icloudSoftLease
    case importProgress
    case applePhotosAuth
    case inPlaceOffline
    case readOnly
    case searchOrMode
    case specializedLens
    case cloudSyncTip
    case demoSandbox
    case passiveLensSuggestion
}

@MainActor
final class DSLAssistAnchorBox {
    weak var view: NSView?
}

private struct DSLAssistAnchorView: NSViewRepresentable {
    let box: DSLAssistAnchorBox

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        box.view = v
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }
}

/// Isolated observer over `WallHudState` so `ContentView` stays decoupled from selection invalidations
/// while lifting `CollapsedSidebarActivityPill` cleanly above the bottom action bar when items are selected.
private struct CollapsedSidebarActivityOverlayHost: View {
    let appState: AppState
    @ObservedObject var hudState: WallHudState
    let isSidebarCollapsed: Bool
    let hasBottomActionBarEligible: Bool
    let enableAnimations: Bool

    var body: some View {
        let liftAboveActionBar = hasBottomActionBarEligible && hudState.hasSelection
        CollapsedSidebarActivityPill(
            appState: appState,
            isSidebarCollapsed: isSidebarCollapsed
        )
        .padding(.bottom, liftAboveActionBar ? 54 : 0)
        .troveMotion(TroveMotion.panelReveal, value: liftAboveActionBar, enabled: enableAnimations)
    }
}

/// Isolated observer over `ToastHudStore` + `WallHudState` so a quiet collapsed Shelf pill
/// appears whenever items are staged on the Shelf while the Shelf tray is closed — with zero
/// `ContentView` invalidation and direct drag-and-drop staging support.
private struct CollapsedShelfPillOverlayHost: View {
    let appState: AppState
    @ObservedObject var toastHud: ToastHudStore
    @ObservedObject var hudState: WallHudState
    let isEligible: Bool
    let enableAnimations: Bool
    @ViewState private var isDropTargeted: Bool = false

    var body: some View {
        let count = toastHud.shelfItemIds.count
        let visible = isEligible && !toastHud.showShelf && count > 0
        if visible {
            Button {
                toastHud.showShelf = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "tray.full.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(TroveL10n.f("shelf.collapsed_pill_fmt", fallback: "暂存架 · %lld", count))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 12)
                .frame(height: 30)
                .troveGlassCapsule(
                    interactive: true,
                    tint: isDropTargeted ? Color.accentColor.opacity(0.22) : nil
                )
                .overlay(
                    Capsule()
                        .strokeBorder(isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 1.5)
                        .allowsHitTesting(false)
                )
                .shadow(color: TroveGlassTokens.panelShadow, radius: 8, y: 2)
            }
            .buttonStyle(.plain)
            .onDrop(of: [AssetDrop.type, .plainText], isTargeted: $isDropTargeted) { providers in
                AssetDrop.receive(providers, in: appState, allowPlainText: true, perform: appState.addIdsToShelf)
            }
            .help(TroveL10n.t("shelf.collapsed_pill_help", fallback: "点按展开暂存架 (B)，或拖入素材暂存"))
            .accessibilityLabel(TroveL10n.f("shelf.collapsed_pill_a11y", fallback: "展开暂存架，当前暂存 %lld 项素材", count))
            .transition(.scale(scale: 0.92).combined(with: .opacity))
            .troveMotion(TroveMotion.panelReveal, value: visible, enabled: enableAnimations)
        }
    }
}

private struct ScopeBreadcrumbBarView: View {
    let items: [ScopeBreadcrumbItem]
    let onSelectScope: (SidebarScope) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    if idx > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    if item.isCurrent {
                        HStack(spacing: 4) {
                            Image(systemName: item.sfSymbol)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                            Text(item.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                    } else {
                        Button {
                            onSelectScope(item.targetScope)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: item.sfSymbol)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(item.title)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.f("breadcrumb.jump_help", fallback: "跳转到「%@」", item.title))
                    }
                }
            }
            .padding(.horizontal, 8)
        }
        .frame(height: 28)
        .troveGlassCapsule(interactive: true)
    }
}

struct ContentView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var cloudSync: CloudSyncStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @ViewState private var columnVisibility: NavigationSplitViewVisibility = .all
    @ViewState private var showVisualTrailsDrawer = false
    @ViewState private var showAgentProposalsSheet = false
    @ViewState private var showReadOnlyInfoPopover = false
    @ViewState private var hasMultipleWindows: Bool = WorkspaceWindowManager.shared.openWindowCount > 1
    @ViewState private var lastWallLayoutMode: WallLayoutMode = .masonry
    @ViewState private var lastNonAtlasScope: SidebarScope = .all
    @ViewState private var isWelcomeDropTargeted = false
    @ViewState private var showSaveSmartFolderSheet = false
    @ViewState private var smartFolderDraftName = ""
    @ViewState private var pendingDroppedEagleURL: URL? = nil
    @ViewState private var dismissedCloudSyncTipPath: String? = nil
    @ViewState private var topSafeAreaInset: CGFloat = 52.0
    @ViewState private var measuredTopChromeHeight: CGFloat = 0.0
    private enum AudioDockState { case hidden, paused, active }
    @ViewState private var audioDock: AudioDockState = .hidden
    @ViewState private var isShelfBarVisible: Bool = false
    @ViewState private var isPainterModeActive: Bool = false
    @ViewState private var activeSimilarityBannerText: String? = nil
    @ViewState private var isImportActive: Bool = false
    @ViewState private var dslCardAnchorBox = DSLAssistAnchorBox()
    @Namespace private var bottomHudNS

    init(appState: AppState) {
        self.appState = appState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._columnVisibility = ViewState(wrappedValue: appState.libHandle == nil ? .detailOnly : .all)
        self._isShelfBarVisible = ViewState(wrappedValue: appState.toastHud.showShelf)
        self._isPainterModeActive = ViewState(wrappedValue: appState.toastHud.painterSourceItemIdx != nil)
        self._activeSimilarityBannerText = ViewState(wrappedValue: appState.toastHud.activeSimilarityBanner)
    }

    private var activeCanvasForm: CanvasFormSegment {
        if appState.scope == .moodboards { return .atlas }
        if appState.effectiveLayoutModeRaw == WallLayoutMode.list.rawValue { return .list }
        return .wall
    }

    private func selectCanvasForm(_ next: CanvasFormSegment) {
        switch next {
        case .wall:
            if appState.scope == .moodboards {
                appState.setScope(lastNonAtlasScope == .moodboards ? .all : lastNonAtlasScope)
            }
            let targetWall = (lastWallLayoutMode == .list) ? .masonry : lastWallLayoutMode
            if appState.layoutMode != targetWall {
                appState.setLayoutMode(targetWall)
            }
        case .list:
            if appState.scope == .moodboards {
                appState.setScope(lastNonAtlasScope == .moodboards ? .all : lastNonAtlasScope)
            }
            if appState.layoutMode != .list {
                appState.setLayoutMode(.list)
            }
        case .atlas:
            if appState.scope != .moodboards {
                lastNonAtlasScope = appState.scope
                appState.setScope(.moodboards)
            }
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(appState: appState)
                .navigationSplitViewColumnWidth(
                    min: TroveGlassTokens.sidebarMinWidth,
                    ideal: appState.workbench.sidebarWidth ?? TroveGlassTokens.sidebarIdealWidth,
                    max: TroveGlassTokens.sidebarMaxWidth
                )
        } detail: {
            InspectorHostingWrapper(inspector: appState.inspector, appState: appState) {
                centerStage
            }
        }
        .overlay(alignment: .topLeading) {
            windowBridgesAndShortcuts
            WorkspacePanelHost(appState: appState, store: appState.workbench, privacy: appState.privacyVault)
        }
        .overlay {
            QuickPaletteOverlaysHost(
                appState: appState,
                sheetRouter: appState.sheetRouter,
                animOn: appState.displayOptions.enableAnimations,
                reduceMotion: reduceMotion
            )
        }
        .overlay {
            if appState.privacyVault.isPrivacyShieldActive {
                PrivacyShieldOverlayView {
                    appState.privacyVault.deactivatePrivacyShield()
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width in
            appState.resizeWorkspace(to: width)
        }
        .troveOnChange(of: columnVisibility) { _, value in
            let visible = value != .detailOnly
            if appState.libHandle != nil && appState.workbench.sidebarVisible != visible {
                appState.workbench.sidebarVisible = visible
            }
        }
        .background(PeopleMergePresenter(appState: appState, store: appState.peopleWorkspace))
        .navigationTitle(resolvedWindowTitle)
        .navigationSubtitle(appState.currentScopeSubtitle)
        .troveOnChange(of: appState.searchText) { _, newVal in
            appState.searchFieldDidChange(newVal)
        }
        .troveOnChange(of: appState.layoutMode) { _, nextMode in
            if nextMode != .list {
                lastWallLayoutMode = nextMode
            }
        }
        .onReceive(appState.workbench.$sidebarVisible.removeDuplicates()) { nextVisible in
            guard let nextVisible else { return }
            let target: NavigationSplitViewVisibility = nextVisible ? .all : .detailOnly
            if columnVisibility != target {
                // Match the native inspector slide where the split view consumes the change.
                let animation = TroveMotion.resolve(
                    .easeInOut(duration: 0.25),
                    enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion
                )
                withAnimation(animation) { columnVisibility = target }
            }
        }
        .troveOnChange(of: appState.isSemanticInputActive) { _, active in
            let hasDSLTrigger = appState.searchText.contains("#")
                || appState.searchText.contains("@")
                || appState.searchText.contains(":")
            if active && !hasDSLTrigger && appState.showDSLAssistPopover {
                appState.showDSLAssistPopover = false
            }
        }
        .onReceive(
            WorkspaceWindowManager.shared.$orderedSessionIds
                .map { _ in WorkspaceWindowManager.shared.openWindowCount > 1 }
                .removeDuplicates()
        ) { multi in
            if hasMultipleWindows != multi {
                hasMultipleWindows = multi
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("trove.pairingPinIssued"))) { note in
            guard WorkspaceWindowManager.shared.activeAppState === appState else { return }
            let pin = (note.userInfo?["pin"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let msg: String = pin.isEmpty
                ? TroveL10n.t("ingest.pairing.toast_generic", fallback: "浏览器扩展请求配对验证码，请在采集设置中查看")
                : TroveL10n.f("ingest.pairing.toast_pin_fmt", fallback: "浏览器扩展配对验证码：%@", pin)
            let targetState = appState
            appState.showToast(
                msg,
                severity: .info,
                viewActionTitle: TroveL10n.t("ingest.pairing.open_settings_cta", fallback: "打开采集设置"),
                onView: { @MainActor [weak targetState] in
                    targetState?.openSettings(tab: .ingest)
                }
            )
        }
        .troveOnChange(of: appState.scope) { _, nextScope in
            if nextScope != .moodboards {
                lastNonAtlasScope = nextScope
            }
            if nextScope == .people && appState.showDSLAssistPopover {
                appState.showDSLAssistPopover = false
            }
        }
        .troveOnChange(of: appState.libraryPath) { _, nextPath in
            let hasLib = appState.libHandle != nil && !nextPath.isEmpty
            let targetVis: NavigationSplitViewVisibility = hasLib
                ? ((appState.workbench.sidebarVisible == false) ? .detailOnly : .all)
                : .detailOnly
            if columnVisibility != targetVis {
                columnVisibility = targetVis
            }
        }
        .onReceive(appState.sheetRouter.$showVisualTrailsDrawer.removeDuplicates()) { open in
            if showVisualTrailsDrawer != open {
                showVisualTrailsDrawer = open
            }
        }
        .onReceive(appState.sheetRouter.$showQuickJump.removeDuplicates()) { open in
            if open {
                if appState.showDSLAssistPopover { appState.showDSLAssistPopover = false }
                if appState.sheetRouter.showViewOptions { appState.sheetRouter.showViewOptions = false }
            } else if appState.lightboxItemIdx == nil {
                appState.restoreCanvasFocus()
                let st = appState
                DispatchQueue.main.async { [weak st] in
                    guard let st, !st.showQuickJump, st.lightboxItemIdx == nil else { return }
                    st.restoreCanvasFocus()
                }
            }
        }
        .onReceive(appState.sheetRouter.$showViewOptions.removeDuplicates()) { open in
            if open {
                if appState.sheetRouter.showQuickJump { appState.sheetRouter.showQuickJump = false }
                if appState.showDSLAssistPopover { appState.showDSLAssistPopover = false }
            }
        }
        .onReceive(appState.searchDSL.$showDSLAssistPopover.removeDuplicates()) { open in
            if open {
                if appState.sheetRouter.showQuickJump { appState.sheetRouter.showQuickJump = false }
                if appState.sheetRouter.showViewOptions { appState.sheetRouter.showViewOptions = false }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveToggleVisualTrails)) { note in
            guard appState.libHandle != nil else { return }
            if let sender = note.object as? AppState, sender !== appState { return }
            let next = !appState.sheetRouter.showVisualTrailsDrawer
            appState.sheetRouter.showVisualTrailsDrawer = next
            showVisualTrailsDrawer = next
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveOpenAgentProposals)) { note in
            guard appState.libHandle != nil else { return }
            if let sender = note.object as? AppState, sender !== appState { return }
            showAgentProposalsSheet = true
        }
        .toolbar {
            contentToolbar
        }
        .frame(minWidth: 980, minHeight: 640)
        .modifier(ContentSheetsModifier(
            appState: appState,
            sheetRouter: appState.sheetRouter,
            pendingDroppedEagleURL: $pendingDroppedEagleURL,
            showSaveSmartFolderSheet: $showSaveSmartFolderSheet,
            smartFolderDraftName: $smartFolderDraftName,
            showAgentProposalsSheet: $showAgentProposalsSheet
        ))
    }

    private var resolvedWindowTitle: String {
        guard appState.libHandle != nil else { return "Trove" }
        let scopeTitle = appState.currentScopeTitle
        if hasMultipleWindows && !appState.libraryName.isEmpty && appState.libraryName != "Trove" {
            return "\(scopeTitle) — \(appState.libraryName)"
        }
        return scopeTitle
    }

    private var windowBridgesAndShortcuts: some View {
        ZStack {
            WindowChromeConfigurator()
            WindowClipboardFallbackBridge(appState: appState)
            WindowSessionLifecycleBridge(appState: appState)
            ContentWorkbenchKeyBridge(appState: appState, dslCardAnchorBox: dslCardAnchorBox)
        }
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
    }

    // MARK: - 6-Slot Unified Toolbar (Sidebar Toggle · Scope Title · Hybrid Search · Canvas Form · View & Arrange ⌘J · Inspector)

    @ToolbarContentBuilder
    private var contentToolbar: some ToolbarContent {
        if appState.libHandle != nil {
            ToolbarItem(placement: .navigation) {
                ToolbarHistoryNavigationControls(appState: appState)
                    .transaction { $0.animation = nil }
            }
        }

        // Slot 3: Unified Hybrid Search Bar in `.principal` so macOS places Sidebar Toggle + Title/Subtitle naturally on the leading edge
        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .principal) {
                ToolbarSearchContent(appState: appState)
                    .transaction { $0.animation = nil }
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .principal) {
                ToolbarSearchContent(appState: appState)
                    .transaction { $0.animation = nil }
            }
        }
        #else
        ToolbarItem(placement: .principal) {
            ToolbarSearchContent(appState: appState)
                .transaction { $0.animation = nil }
        }
        #endif

        // Slots 4, 5, 6: Conditional Agent Proposals Badge (0pt when empty), Canvas Form Switcher, View & Arrange Popover (⌘J), Inspector Toggle
        ToolbarItemGroup(placement: .primaryAction) {
            ToolbarAgentProposalsBadge(appState: appState, proposalsStore: appState.agentProposals)
                .transaction { $0.animation = nil }

            if !appState.isPeopleCanvas {
                Picker(
                    TroveL10n.t("toolbar.view_mode.a11y", fallback: "画布布局模式"),
                    selection: Binding(
                        get: { activeCanvasForm },
                        set: { selectCanvasForm($0) }
                    )
                ) {
                    ForEach(CanvasFormSegment.allCases) { seg in
                        Image(systemName: seg.sfSymbol)
                            .accessibilityLabel(seg.label)
                            .help(seg.label)
                            .tag(seg)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(appState.libHandle == nil)
                .help(TroveL10n.f("toolbar.view_mode.help_v2", fallback: "画布形态：%@", activeCanvasForm.label))
                .accessibilityIdentifier("trove.toolbar.viewMode")
                .transaction { $0.animation = nil }

            }
            ToolbarViewAndArrangeButton(
                appState: appState,
                sheetRouter: appState.sheetRouter,
                isSidebarVisible: columnVisibility != .detailOnly,
                showVisualTrailsDrawer: Binding(
                    get: { showVisualTrailsDrawer },
                    set: { next in
                        showVisualTrailsDrawer = next
                        appState.sheetRouter.showVisualTrailsDrawer = next
                    }
                )
            )

            Button {
                appState.toggleInspector()
            } label: {
                Label(TroveL10n.termInspector, systemImage: "sidebar.trailing")
            }
            .disabled(appState.libHandle == nil)
            .help(TroveL10n.t("toolbar.inspector.help", fallback: "显示或隐藏检查器 (⌥⌘I)"))
            .accessibilityLabel(TroveL10n.t("menu.toggle_inspector", fallback: "显示或隐藏检查器"))
            .transaction { $0.animation = nil }
        }
    }

    // MARK: - Center Canvas (Airtight Overlay Containment — Strictly <= 1 Top Context Strip)

    private func resolveTopContextStrip(
        hasLib: Bool,
        hasImportPill: Bool,
        showCloudSyncTip: Bool,
        hasUrgentSearchOrMode: Bool,
        hasSearchOrModeStrip: Bool,
        hasActiveSpecializedLens: Bool,
        hasPassiveLensSuggestion: Bool
    ) -> TopContextStripSlot? {
        if hasLib && appState.isSafeModeActive { return .safeMode }
        if hasLib && (appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty) { return .syncConflict }
        if appState.isHydratingLibraryIndex { return .icloudHydrating }
        if hasImportPill { return .importProgress }
        // Active interactive search/similarity/semantic/painter mode MUST remain escapable even in read-only libraries.
        if hasUrgentSearchOrMode { return .searchOrMode }
        if hasActiveSpecializedLens { return .specializedLens }
        if hasSearchOrModeStrip { return .searchOrMode }
        if hasLib && appState.cloudSoftLeasePeer != nil { return .icloudSoftLease }
        if hasLib && appState.needsApplePhotosAuthorization { return .applePhotosAuth }
        if hasLib && appState.isInPlaceOfflineReadOnly { return .inPlaceOffline }
        if hasLib && !appState.isWritable { return .readOnly }
        if showCloudSyncTip { return .cloudSyncTip }
        if hasLib && appState.isDemoLibrary { return .demoSandbox }
        if hasPassiveLensSuggestion { return .passiveLensSuggestion }
        return nil
    }

    @ViewBuilder
    private var centerStage: some View {
        let totalTopInset = max(52.0, topSafeAreaInset)
        let hasLib = appState.libHandle != nil
        let isNonWall = appState.scope.isNonWallScope || appState.isFaceGrid
        let showFilterVisible = hasLib && appState.showFilterBar && !isNonWall
        let showShelfBar = hasLib && isShelfBarVisible && !isNonWall
        let showCloudSyncTip = hasLib
            && appState.isCloudSyncedPath
            && !appState.syncSafeMode
            && appState.libraryKind == .troveManaged
            && !appState.hasSyncConflict
            && dismissedCloudSyncTipPath != appState.libraryPath
        let hasImportPill = hasLib && isImportActive
        let normalizedSearchBody: String = {
            let trimmed = appState.searchText.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("~")
                ? String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                : appState.searchText
        }()
        let hasSearchDSLCapsules = hasLib && !isNonWall
            && AppState.parseSearchDSLTokens(normalizedSearchBody).contains(where: \.isStructuredOrNegated)
        let hasUrgentSearchOrMode = hasLib && !isNonWall && (
            appState.isSemanticInputActive
                || activeSimilarityBannerText != nil
                || isPainterModeActive
        )
        let hasSearchOrModeStrip = hasUrgentSearchOrMode || hasSearchDSLCapsules
        let activePersonScopeName: String? = {
            guard hasLib, case .person(let name) = appState.scope else { return nil }
            return name
        }()
        let hasActiveSpecializedLens = hasLib
            && !isNonWall
            && appState.lensState.resolvedLens.showsContextStrip
        let hasPassiveLensSuggestion = hasLib
            && !isNonWall
            && activePersonScopeName == nil
            && !appState.lensState.resolvedLens.showsContextStrip
            && appState.lensState.suggestedLens != nil

        let activeStrip = resolveTopContextStrip(
            hasLib: hasLib,
            hasImportPill: hasImportPill,
            showCloudSyncTip: showCloudSyncTip,
            hasUrgentSearchOrMode: hasUrgentSearchOrMode,
            hasSearchOrModeStrip: hasSearchOrModeStrip,
            hasActiveSpecializedLens: hasActiveSpecializedLens,
            hasPassiveLensSuggestion: hasPassiveLensSuggestion
        )
        // Coexist specialized lens top bar with DSL/search strip so clicking BPM/Stems presets in Audio/Video/Font/LUT lens never destroys the lens bar.
        let showCoexistingDSLUnderLens = (activeStrip == .specializedLens) && hasSearchDSLCapsules
        // Coexist specialized lens under urgent search/similarity mode so exiting similarity returns cleanly while keeping lens tools visible.
        let showCoexistingLensUnderUrgent = (activeStrip == .searchOrMode) && hasActiveSpecializedLens
        // Show a compact non-blocking read-only indicator when an active search/lens strip takes top priority in a read-only library.
        let showInlineReadOnlyIndicator = hasLib
            && !appState.isWritable
            && activeStrip != nil
            && activeStrip != .readOnly
            && activeStrip != .inPlaceOffline
            && activeStrip != .syncConflict
            && activeStrip != .icloudSoftLease
            && activeStrip != .applePhotosAuth
            && activeStrip != .icloudHydrating
            && activeStrip != .safeMode
        let breadcrumbItems = (hasLib && !isNonWall && activePersonScopeName == nil) ? appState.activeBreadcrumbTrail() : []
        let showActiveFilterChips = hasLib && !isNonWall && !showFilterVisible && appState.activeFilterChipCount > 0
        let hasWorkspace = hasLib && !isNonWall
        let hasTopChrome = hasWorkspace || activePersonScopeName != nil || showFilterVisible || (activeStrip != nil) || !breadcrumbItems.isEmpty || showActiveFilterChips

        let fallbackTopExtra: CGFloat = (hasWorkspace ? 44.0 : 0.0) + (showFilterVisible ? (44.0 + (appState.showAdvancedFilterDrawer ? 168.0 : 0.0)) : 0.0)
            + (showActiveFilterChips ? 34.0 : 0.0)
            + (activePersonScopeName != nil ? 42.0 : 0.0)
            + (!breadcrumbItems.isEmpty ? 34.0 : 0.0)
            + (activeStrip != nil ? 42.0 : 0.0)
            + ((showCoexistingDSLUnderLens || showCoexistingLensUnderUrgent) ? 38.0 : 0.0)
        let floatingTopExtra: CGFloat = hasTopChrome
            ? (measuredTopChromeHeight > 1.0 ? (measuredTopChromeHeight + 8.0) : fallbackTopExtra)
            : 0.0
        let foldAudioIntoShelf = showShelfBar && audioDock == .paused
        let audioDockExtra: CGFloat = (hasLib && audioDock != .hidden && !foldAudioIntoShelf) ? 56.0 : 0.0
        let floatingBottomExtra: CGFloat = (showShelfBar ? 124.0 : 0.0) + audioDockExtra
        let toastBottomPadding: CGFloat = {
            guard hasLib else { return 24.0 }
            let hudBase: CGFloat = isNonWall && !appState.isPeopleCanvas ? 20.0 : 64.0
            let shelfExtra: CGFloat = showShelfBar ? 110.0 : 0.0
            return hudBase + shelfExtra + audioDockExtra
        }()
        let showZoomSlider = appState.effectiveLayoutModeRaw != WallLayoutMode.list.rawValue
            && appState.lensState.resolvedLens != .audioStrip
        let animOn = appState.displayOptions.enableAnimations

        baseCanvasStage(
            totalTopInset: totalTopInset,
            floatingTopExtra: floatingTopExtra,
            floatingBottomExtra: floatingBottomExtra
        )
        .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { proxy in
            max(52.0, proxy.safeAreaInsets.top)
        } action: { nextTop in
            if abs(topSafeAreaInset - nextTop) > 0.5 {
                topSafeAreaInset = nextTop
            }
        }
        .troveOnChange(of: hasTopChrome) { _, visible in
            if !visible && measuredTopChromeHeight != 0.0 {
                measuredTopChromeHeight = 0.0
            }
        }
        .onReceive(
            AmbientAudioEngine.shared.$currentAssetId
                .combineLatest(AmbientAudioEngine.shared.$isPlaying, AmbientAudioEngine.shared.$lastError)
                .map { id, playing, error -> AudioDockState in
                    guard id != nil else { return .hidden }
                    return playing || error != nil ? .active : .paused
                }
                .removeDuplicates()
        ) { state in
            if audioDock != state { audioDock = state }
        }
        .onReceive(appState.toastHud.$showShelf.removeDuplicates()) { visible in
            if isShelfBarVisible != visible {
                isShelfBarVisible = visible
            }
        }
        .onReceive(
            appState.toastHud.$painterSourceItemIdx
                .map { $0 != nil }
                .removeDuplicates()
        ) { active in
            if isPainterModeActive != active {
                isPainterModeActive = active
            }
        }
        .onReceive(appState.toastHud.$activeSimilarityBanner.removeDuplicates()) { nextText in
            if activeSimilarityBannerText != nextText {
                activeSimilarityBannerText = nextText
            }
        }
        .onReceive(
            appState.importController.$progress
                .map { $0?.isActive == true }
                .removeDuplicates()
        ) { active in
            if isImportActive != active {
                isImportActive = active
            }
        }
        // Top Floating Chrome: optional Filter Bar + active context strip (coexists lens + DSL + read-only indicator safely).
        .overlay(alignment: .top) {
            if hasTopChrome {
                OverlayWidthScope(alignment: .top, horizontalInset: 28.0, quantizeStep: 16.0) { overlayAvailWidth in
                    VStack(spacing: 6) {
                        if hasWorkspace {
                            WorkspaceBar(appState: appState)
                                .frame(maxWidth: .infinity)
                        }
                        if showFilterVisible {
                            CollapsibleFilterGlassBar(
                                appState: appState,
                                availableWidth: overlayAvailWidth,
                                showSaveSmartFolderSheet: $showSaveSmartFolderSheet,
                                smartFolderDraftName: $smartFolderDraftName
                            )
                            .frame(maxWidth: .infinity, alignment: .top)
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }

                        if let name = activePersonScopeName {
                            PersonScopeContextStrip(appState: appState, faceEngine: appState.faceEngine,
                                                    personName: name, availableWidth: overlayAvailWidth)
                        }
                        if !breadcrumbItems.isEmpty {
                            HStack(spacing: 6) {
                                ScopeBreadcrumbBarView(items: breadcrumbItems) { target in
                                    appState.setScope(target)
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(maxWidth: overlayAvailWidth, alignment: .leading)
                        }

                        if let strip = activeStrip {
                            HStack(spacing: 8) {
                                singleTopContextStrip(strip, availableWidth: showInlineReadOnlyIndicator ? max(240, overlayAvailWidth - 132) : overlayAvailWidth)
                                if showInlineReadOnlyIndicator {
                                    Button {
                                        showReadOnlyInfoPopover.toggle()
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "lock.fill")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.orange)
                                            Text(TroveL10n.t("status.readonly_short", fallback: "只读"))
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.secondary)
                                        }
                                        .padding(.horizontal, 8)
                                        .frame(height: TroveGlassTokens.toolbarPillHeight)
                                        .troveGlassCapsule(interactive: true)
                                    }
                                    .buttonStyle(.plain)
                                    .popover(isPresented: $showReadOnlyInfoPopover, arrowEdge: .bottom) {
                                        readOnlyStatusPopover
                                    }
                                    .help(appState.readOnlyReasonMessage)
                                    .accessibilityLabel(TroveL10n.t("banner.readonly.a11y", fallback: "资源库只读模式提示"))
                                    .fixedSize()
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .top)
                        }

                        if hasLib && !isNonWall {
                            ActiveFilterSummaryStripView(appState: appState, searchDSL: appState.searchDSL)
                                .frame(maxWidth: overlayAvailWidth, alignment: .leading)
                        }

                        if showCoexistingDSLUnderLens {
                            SearchDSLCapsuleStripView(appState: appState, maxWidth: overlayAvailWidth)
                                .frame(maxWidth: .infinity, alignment: .top)
                        } else if showCoexistingLensUnderUrgent {
                            WorkspaceLensContextStrip(
                                appState: appState,
                                lensState: appState.lensState,
                                maxWidth: overlayAvailWidth
                            )
                            .frame(maxWidth: .infinity, alignment: .top)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 4)
                    .frame(maxWidth: .infinity, alignment: .top)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        ceil(proxy.size.height)
                    } action: { nextH in
                        if abs(measuredTopChromeHeight - nextH) > 1.0 {
                            measuredTopChromeHeight = nextH
                        }
                    }
                }
                .troveAnimation(
                    TroveMotion.panelReveal,
                    value: showFilterVisible,
                    enabled: animOn,
                    reduceMotion: reduceMotion
                )
            }
        }
        // Optional Lightweight Visual Trails Floating Drawer (toggled from Sidebar or ⌘J View Menu)
        .overlay(alignment: .trailing) {
            if showVisualTrailsDrawer && hasLib {
                VisualTrailsDrawerView(appState: appState) {
                    showVisualTrailsDrawer = false
                    appState.sheetRouter.showVisualTrailsDrawer = false
                }
                .padding(.top, floatingTopExtra + 12)
                .padding(.bottom, 76 + floatingBottomExtra)
                .padding(.trailing, 12)
                .transition(.move(edge: .trailing).combined(with: .opacity))
                .zIndex(34)
            }
        }
        // Bottom Floating Shelf + Persistent Ambient Audio Audition Dock + Glass HUD
        .overlay(alignment: .bottomLeading) {
            HStack(alignment: .bottom, spacing: 8) {
                CollapsedSidebarActivityOverlayHost(
                    appState: appState,
                    hudState: appState.hudState,
                    isSidebarCollapsed: columnVisibility == .detailOnly,
                    hasBottomActionBarEligible: hasLib && !isNonWall && appState.canvasError == nil,
                    enableAnimations: animOn && !reduceMotion
                )

                CollapsedShelfPillOverlayHost(
                    appState: appState,
                    toastHud: appState.toastHud,
                    hudState: appState.hudState,
                    isEligible: hasLib && !isNonWall && appState.canvasError == nil,
                    enableAnimations: animOn && !reduceMotion
                )
                .padding(.leading, columnVisibility == .detailOnly ? 0 : 14)
                .padding(.bottom, 16)
            }
        }
        .overlay(alignment: .bottom) {
            if hasLib && appState.canvasError == nil {
                VStack(spacing: 10) {
                    if !isNonWall {
                        VisualRecipeFloatingDockView(appState: appState)
                    }

                    if showShelfBar {
                        ShelfTrayView(appState: appState, showResumeAudio: foldAudioIntoShelf)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    if !foldAudioIntoShelf {
                        AmbientAudioDockView(appState: appState)
                    }

                    if !isNonWall {
                        BottomFloatingHudView(
                            appState: appState,
                            hudState: appState.hudState,
                            layoutMode: appState.layoutMode,
                            showZoomSlider: showZoomSlider,
                            scope: appState.scope,
                            flatFolders: appState.writableFolders,
                            gapX: appState.displayOptions.gapX,
                            isWritable: appState.isWritable,
                            hudNamespace: bottomHudNS
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity, alignment: .bottom)
                .troveAnimation(
                    TroveMotion.panelReveal,
                    value: showShelfBar,
                    enabled: animOn,
                    reduceMotion: reduceMotion
                )
            }
        }
        // Interactive Toast Queue (isolated observer over ToastHudStore — zero ContentView invalidation)
        .overlay(alignment: .bottomTrailing) {
            ToastQueueOverlayHost(
                appState: appState,
                toastHud: appState.toastHud,
                enableAnimations: animOn && !reduceMotion,
                toastBottomPadding: toastBottomPadding
            )
        }
        // Library Indexing Spinner Pill (ungated for Day-0 opening feedback; top hydrating banner covers iCloud index hydration)
        .overlay {
            if appState.isLoadingLibrary && !appState.isHydratingLibraryIndex {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(TroveL10n.t("banner.indexing_library", fallback: "正在索引资源库…"))
                        .font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .troveGlassCapsule()
            }
        }
        // Floating Liquid Glass DSL v3 Syntax Assist & Live Completion Card (non-focus-stealing, zero click-swallowing)
        .overlay(alignment: .top) {
            if appState.showDSLAssistPopover && hasLib && !appState.isPeopleCanvas {
                DSLAssistPopoverView(appState: appState) {
                    appState.showDSLAssistPopover = false
                }
                .background(
                    DSLAssistAnchorView(box: dslCardAnchorBox)
                        .allowsHitTesting(false)
                )
                .padding(.horizontal, 14)
                .padding(.top, max(6.0, floatingTopExtra + 4.0))
                .transition(.opacity.combined(with: .move(edge: .top)))
                .zIndex(46)
            }
        }
        // Review overlays stay in the content pane. Palettes span the window below the privacy shield.
        .overlay {
            ZStack {
                if let srvList = appState.surveyItemIndices {
                    SurveyOverlayView(appState: appState, itemIndices: srvList)
                        .transition(.opacity)
                        .zIndex(52)
                }

                if let cmpList = appState.compareItemIndices {
                    CompareOverlayView(appState: appState, itemIndices: cmpList)
                        .transition(.opacity)
                        .zIndex(54)
                }

                if let lbIdx = appState.lightboxItemIdx {
                    LightboxOverlayView(appState: appState, itemIdx: lbIdx)
                        .transition(.opacity)
                        .zIndex(58)
                }
            }
        }
    }

    @ViewBuilder
    private func baseCanvasStage(
        totalTopInset: CGFloat,
        floatingTopExtra: CGFloat,
        floatingBottomExtra: CGFloat
    ) -> some View {
        ZStack {
            if appState.libHandle == nil || appState.canvasError != nil {
                Color(nsColor: .windowBackgroundColor)
                    .ignoresSafeArea()
            } else {
                TroveGlassTokens.canvasBackground
                    .ignoresSafeArea()
            }

            if let err = appState.canvasError, !appState.isLoadingLibrary {
                canvasErrorView(err)
            } else if appState.libHandle == nil {
                welcomeView
            } else if appState.isPeopleCanvas {
                PeopleView(appState: appState)
                    .padding(.top, 8 + floatingTopExtra)
            } else if appState.scope == .moodboards {
                MoodboardCanvasView(appState: appState)
            } else if appState.matchedTotal == 0 && !appState.isLoadingLibrary {
                emptyQueryView
            } else if appState.lensState.resolvedLens == .audioStrip {
                SelectionAwareAudioStripHost(
                    appState: appState,
                    selectionState: appState.selectionState,
                    topContentInset: totalTopInset,
                    floatingTopExtra: floatingTopExtra,
                    floatingBottomExtra: floatingBottomExtra,
                    layoutRevision: appState.layoutRevision
                )
                .ignoresSafeArea(.container, edges: .top)
                .troveSoftTopScrollEdge()
            } else if appState.effectiveLayoutModeRaw == WallLayoutMode.list.rawValue {
                SelectionAwareListTableHost(
                    appState: appState,
                    selectionState: appState.selectionState,
                    topContentInset: totalTopInset,
                    floatingTopExtra: floatingTopExtra,
                    floatingBottomExtra: floatingBottomExtra,
                    layoutRevision: appState.layoutRevision
                )
                .ignoresSafeArea(.container, edges: .top)
                .troveSoftTopScrollEdge()
            } else {
                SelectionAwareMetalWallHost(
                    appState: appState,
                    selectionState: appState.selectionState,
                    topContentInset: totalTopInset,
                    floatingTopExtra: floatingTopExtra,
                    floatingBottomExtra: floatingBottomExtra,
                    layoutRevision: appState.layoutRevision,
                    displayOptions: appState.displayOptions,
                    appearanceMode: appState.appearanceMode,
                    collapsedGroupKeys: appState.collapsedGroupKeys
                )
                .ignoresSafeArea(.container, edges: .top)
                .troveSoftTopScrollEdge()
                .overlay(alignment: .trailing) {
                    MacroTerrainScrollbarView(
                        isEnabled: appState.displayOptions.showTerrainScrollbar,
                        enableAnimations: appState.displayOptions.enableAnimations
                    )
                        .padding(.top, totalTopInset + floatingTopExtra + 10.0)
                        .padding(.bottom, 64.0 + floatingBottomExtra)
                        .padding(.trailing, 4.0)
                }
            }
        }
    }

    // MARK: - Single-Slot Top Context Strip Arbiter (Strictly <= 1 Context Strip)

    @ViewBuilder
    private func singleTopContextStrip(_ slot: TopContextStripSlot, availableWidth: CGFloat) -> some View {
        let maxBannerW = max(240.0, availableWidth)
        switch slot {
        case .safeMode:
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(TroveL10n.t("app.safe_mode.banner", fallback: "安全模式已启用 — 已跳过自动打开异常库并暂停后台索引"))
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassPillButton(title: TroveL10n.t("banner.safe_mode.exit_btn", fallback: "退出安全模式"), style: .accent, compact: true) {
                    appState.isSafeModeActive = false
                    appState.ingestManager.shouldAutoStartHTTP = true
                    appState.ingestManager.startIfNeeded()
                    appState.showToast(TroveL10n.t("banner.safe_mode.restored_toast", fallback: "已恢复正常模式"))
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true, tint: Color.orange.opacity(0.12))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(TroveL10n.t("banner.safe_mode.a11y", fallback: "安全模式提示"))

        case .syncConflict:
            let conflictCount = max(1, appState.syncConflictFiles.count + appState.cloudConflictVersions.count)
            let conflictTooltip = appState.syncConflictFiles.isEmpty
                ? appState.readOnlyReasonMessage
                : TroveL10n.t("banner.sync_conflict.files_prefix", fallback: "冲突文件：\n") + appState.syncConflictFiles.prefix(8).joined(separator: "\n")
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                Text(TroveL10n.f("banner.sync_conflict.detail", fallback: "同步冲突只读保护：检测到 %d 处冲突，已暂停写入以防覆盖损坏库", conflictCount))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassPillButton(
                    title: TroveL10n.t("icloud.action.resolve_conflict", fallback: "检视并解决…"),
                    style: .destructive,
                    compact: true
                ) {
                    appState.openBatchSheet(.syncConflict)
                }
                .help(conflictTooltip)
                TroveGlassPillButton(title: TroveL10n.t("action.recheck", fallback: "重新检测"), style: .subtle, compact: true) {
                    appState.refreshWritableStatus()
                }
                .help(TroveL10n.t("banner.sync_conflict.recheck_help", fallback: "处理冲突副本后点按重新检测以恢复写入"))
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true, tint: Color.red.opacity(0.14))
            .overlay(
                Capsule()
                    .strokeBorder(Color.red.opacity(0.45), lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .help(conflictTooltip)
            .accessibilityLabel(TroveL10n.t("banner.sync_conflict.a11y", fallback: "云同步冲突只读保护横幅"))

        case .icloudHydrating:
            let hydrateTitle: String = {
                if case .hydratingIndex = appState.cloudSyncState {
                    return appState.cloudSyncState.label
                }
                return appState.readOnlyBannerShortTitle
            }()
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.mini)
                Text(hydrateTitle)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true, tint: Color.accentColor.opacity(0.10))
            .help(appState.readOnlyReasonMessage)
            .accessibilityLabel(TroveL10n.t("banner.icloud_hydrating.title", fallback: "正在从 iCloud 下载资源库索引"))

        case .icloudSoftLease:
            let peerHost = appState.cloudSoftLeasePeer?.hostName ?? ""
            HStack(spacing: 8) {
                Image(systemName: "lock.icloud.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(appState.readOnlyBannerShortTitle)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassPillButton(title: TroveL10n.t("banner.icloud_lease.refresh", fallback: "刷新最新"), style: .subtle, compact: true) {
                    appState.refreshCloudStatus(silent: false)
                    appState.reloadLibrary()
                }
                .help(TroveL10n.f("banner.icloud_lease.refresh_help", fallback: "检查「%@」是否已关闭并同步最新索引", peerHost))
                TroveGlassPillButton(
                    title: TroveL10n.t("icloud.action.take_over_lease", fallback: "接管写入"),
                    style: .accent,
                    compact: true
                ) {
                    appState.takeOverCloudSoftLease()
                }
                .help(TroveL10n.t("banner.icloud_lease.takeover_help", fallback: "拉取最新目录并由本机接管编辑权"))
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true, tint: Color.orange.opacity(0.12))
            .help(appState.readOnlyReasonMessage)
            .accessibilityLabel(TroveL10n.t("banner.icloud_lease.a11y", fallback: "iCloud 多机写入保护提示"))

        case .importProgress:
            ImportProgressGlassPill(importController: appState.importController, maxWidth: maxBannerW)

        case .applePhotosAuth:
            let isUndetermined = (appState.applePhotosAuthState == .notDetermined)
            let authHelp = TroveL10n.t(
                "apple_photos.banner.auth_help",
                fallback: "应用重新签名或权限被撤销后，macOS 会暂停「照片」访问权限。点按按钮重新授权或前往「系统设置 → 隐私与安全性 → 照片」开启 Trove，返回后将自动加载缩略图。"
            )
            HStack(spacing: 8) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(
                    isUndetermined
                        ? TroveL10n.t("apple_photos.banner.auth_needed", fallback: "需要系统「照片」访问权限以显示缩略图")
                        : TroveL10n.t("apple_photos.banner.auth_denied", fallback: "缺少系统「照片」访问权限，缩略图暂无法读取")
                )
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(-1)
                TroveGlassPillButton(
                    title: isUndetermined
                        ? TroveL10n.t("apple_photos.banner.grant_btn", fallback: "授权访问")
                        : TroveL10n.t("apple_photos.banner.open_settings_btn", fallback: "打开系统设置…"),
                    style: .accent,
                    compact: true
                ) {
                    Task { @MainActor in
                        await appState.requestApplePhotosReauthorization()
                    }
                }
                .help(authHelp)
                TroveGlassPillButton(
                    title: TroveL10n.t("action.recheck", fallback: "重新检测"),
                    style: .subtle,
                    compact: true
                ) {
                    appState.refreshApplePhotosAuthorization(promptIfNotDetermined: false)
                }
                .help(TroveL10n.t("apple_photos.banner.recheck_help", fallback: "开启「照片」权限后点按重新检测以立即加载缩略图"))
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true, tint: Color.orange.opacity(0.12))
            .help(authHelp)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(TroveL10n.t("apple_photos.banner.a11y", fallback: "Apple 照片权限提示"))

        case .inPlaceOffline:
            HStack(spacing: 8) {
                Image(systemName: "externaldrive.badge.xmark")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                Text(appState.readOnlyBannerShortTitle)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassPillButton(
                    title: appState.isReconcilingInPlace
                        ? TroveL10n.t("banner.offline.scanning", fallback: "扫描中…")
                        : TroveL10n.t("banner.offline.rescan", fallback: "重新扫描"),
                    style: .subtle,
                    isDisabled: appState.isReconcilingInPlace,
                    compact: true
                ) {
                    Task {
                        _ = await appState.reconcileInPlaceLibrary(
                            changedPaths: [],
                            fullScan: true,
                            silent: false
                        )
                    }
                }
                .help(appState.readOnlyReasonMessage)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true)
            .accessibilityLabel(TroveL10n.t("banner.offline.a11y", fallback: "原位目录离线只读提示"))

        case .readOnly:
            HStack(spacing: 8) {
                Image(systemName: "lock.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                Text(appState.readOnlyBannerShortTitle)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassPillButton(title: TroveL10n.t("action.recheck", fallback: "重新检测"), style: .subtle, compact: true) {
                    appState.refreshWritableStatus()
                }
                .help(appState.readOnlyReasonMessage)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true)
            .help(appState.readOnlyReasonMessage)
            .accessibilityLabel(TroveL10n.t("banner.readonly.a11y", fallback: "资源库只读模式提示"))

        case .searchOrMode:
            singleSearchOrModeStrip(maxBannerW: maxBannerW)

        case .specializedLens, .passiveLensSuggestion:
            WorkspaceLensContextStrip(
                appState: appState,
                lensState: appState.lensState,
                maxWidth: maxBannerW
            )

        case .cloudSyncTip:
            HStack(spacing: 8) {
                Image(systemName: "icloud.and.arrow.up")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("banner.cloud_sync.tip_body_v1", fallback: "检测到云同步目录，建议开启云同步安全模式以防冲突"))
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassPillButton(
                    title: TroveL10n.t("banner.cloud_sync.enable_safe", fallback: "开启安全模式"),
                    style: .accent,
                    compact: true
                ) {
                    appState.setSyncSafeMode(true)
                }
                TroveGlassIconButton(systemImage: "xmark.circle.fill", size: 24, iconSize: 13, isCircular: true) {
                    dismissedCloudSyncTipPath = appState.libraryPath
                }
                .help(TroveL10n.t("banner.cloud_sync.dismiss_help", fallback: "本次会话不再提示"))
                .accessibilityLabel(TroveL10n.t("banner.cloud_sync.dismiss_a11y", fallback: "关闭云同步提示"))
            }
            .padding(.horizontal, 12)
            .frame(height: TroveGlassTokens.toolbarPillHeight)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true)

        case .demoSandbox:
            HStack(spacing: 8) {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("demo.banner.sandbox_notice", fallback: "临时演示库 · 仅供体验，关闭或清理缓存不会保留真实素材"))
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassPillButton(
                    title: TroveL10n.t("demo.banner.mount_folder", fallback: "连接本地文件夹"),
                    style: .subtle,
                    compact: true
                ) {
                    appState.openSetupWizard(.mountInPlace)
                }
                TroveGlassPillButton(
                    title: TroveL10n.t("demo.banner.create_lib", fallback: "新建我的资源库"),
                    style: .accent,
                    compact: true
                ) {
                    appState.openSetupWizard(.create)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: TroveGlassTokens.toolbarPillHeight)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true, tint: Color.accentColor.opacity(0.08))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(TroveL10n.t("demo.banner.a11y", fallback: "临时演示库提示栏"))
        }
    }

    private var readOnlyStatusPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "lock.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(TroveL10n.t("banner.readonly.popover_title", fallback: "当前资源库处于只读模式"))
                    .font(.callout.weight(.semibold))
            }

            Text(appState.readOnlyReasonMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            HStack(spacing: 8) {
                if appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty {
                    Button(TroveL10n.t("banner.sync_conflict.resolve_btn", fallback: "解决冲突…")) {
                        showReadOnlyInfoPopover = false
                        appState.openBatchSheet(.syncConflict)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    Button(TroveL10n.t("banner.readonly.recheck_btn", fallback: "重新检测")) {
                        showReadOnlyInfoPopover = false
                        appState.refreshWritableStatus(silent: false)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Spacer(minLength: 4)

                Button(TroveL10n.t("canvas.error.switch_library", fallback: "切换资源库…")) {
                    showReadOnlyInfoPopover = false
                    appState.openLibraryManager()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 300)
    }

    @ViewBuilder
    private func singleSearchOrModeStrip(maxBannerW: CGFloat) -> some View {
        let trimmedSearch = appState.searchText.trimmingCharacters(in: .whitespaces)
        let normalizedBody = trimmedSearch.hasPrefix("~")
            ? String(trimmedSearch.dropFirst()).trimmingCharacters(in: .whitespaces)
            : appState.searchText
        let hasHybridDSLTokens = AppState.parseSearchDSLTokens(normalizedBody)
            .contains(where: \.isStructuredOrNegated)

        if appState.isSemanticInputActive {
            VStack(spacing: 6) {
                SemanticSearchFloatingBar(
                    appState: appState,
                    availableWidth: maxBannerW
                )
                if hasHybridDSLTokens {
                    SearchDSLCapsuleStripView(appState: appState, maxWidth: maxBannerW)
                }
            }
        } else if let simMsg = activeSimilarityBannerText {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                Text(simMsg)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassIconButton(systemImage: "xmark.circle.fill", size: 24, iconSize: 13, isCircular: true) {
                    appState.clearSimilarityMode()
                }
                .help(TroveL10n.t("banner.similar.exit", fallback: "退出相似视图"))
                .accessibilityLabel(TroveL10n.t("banner.similar.exit", fallback: "退出相似视图"))
            }
            .padding(.horizontal, 12)
            .frame(height: TroveGlassTokens.toolbarPillHeight)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true)
        } else if isPainterModeActive {
            HStack(spacing: 8) {
                Image(systemName: "paintbrush.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("banner.painter.active", fallback: "格式刷已启用 · 点按卡片复制评分与标签"))
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassIconButton(systemImage: "xmark.circle.fill", size: 24, iconSize: 13, isCircular: true) {
                    appState.togglePainterSource(itemIdx: nil)
                }
                .help(TroveL10n.t("toolbar.painter.close", fallback: "关闭格式刷"))
                .accessibilityLabel(TroveL10n.t("toolbar.painter.close", fallback: "关闭格式刷"))
            }
            .padding(.horizontal, 12)
            .frame(height: TroveGlassTokens.toolbarPillHeight)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true)
        } else {
            SearchDSLCapsuleStripView(appState: appState, maxWidth: maxBannerW)
        }
    }

    // MARK: - Recoverable Canvas Error State (SPEC-STATE-001)

    @ViewBuilder
    private func canvasErrorView(_ err: LibraryCanvasError) -> some View {
        let title = (err.kind == .reloadLibraryFailed)
            ? TroveL10n.t("canvas.error.reload_title", fallback: "无法刷新资源库索引")
            : TroveL10n.t("canvas.error.open_title", fallback: "无法打开资源库")
        let dismissLabel = (appState.libHandle != nil)
            ? TroveL10n.t("canvas.error.continue_current", fallback: "继续浏览当前库")
            : TroveL10n.t("canvas.error.back_welcome", fallback: "返回欢迎页")

        TroveEmptyStateView {
            Label(title, systemImage: "exclamationmark.triangle")
        } description: {
            VStack(spacing: 8) {
                Text(err.message)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                if !err.libraryPath.isEmpty {
                    Text(err.libraryPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: 480)
        } actions: {
            HStack(spacing: 8) {
                Button(TroveL10n.t("canvas.error.retry", fallback: "重试")) {
                    appState.retryCanvasError()
                }
                .buttonStyle(.borderedProminent)

                Button(TroveL10n.t("canvas.error.switch_library", fallback: "切换资源库…")) {
                    appState.openLibraryManager()
                }
                .buttonStyle(.bordered)

                Button(TroveL10n.t("menu.export_diagnostics", fallback: "导出脱敏诊断包…")) {
                    TroveDiagnostics.shared.presentExportDiagnosticsPanel(appState: appState)
                }
                .buttonStyle(.bordered)

                Button(dismissLabel) {
                    appState.dismissCanvasError()
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Day-0 Welcome Screen

    private var welcomeView: some View {
        ContentWelcomeView(
            appState: appState,
            isWelcomeDropTargeted: $isWelcomeDropTargeted,
            onHandleDrop: handleWelcomeDrop
        )
    }

    private func handleWelcomeDrop(providers: [NSItemProvider]) -> Bool {
        AssetDrop.receiveFiles(providers, in: appState) { urls in
            let droppedURLs = urls.map(\.standardizedFileURL)
            if droppedURLs.count == 1, let firstURL = droppedURLs.first {
                let path = firstURL.path
                let detected = AppState.detectLibraryKind(path)
                switch detected {
                case .troveManaged, .inPlaceFolder:
                    appState.openLibrary(path: path)
                    return
                case .eagleLegacy:
                    pendingDroppedEagleURL = firstURL
                    return
                case nil:
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                        WorkspaceWindowManager.shared.pendingInPlaceMountPath = path
                        appState.showToast(
                            TroveL10n.f("day0.drop.mount_toast", fallback: "已打开原位挂载向导，可将普通文件夹「%@」以零拷贝方式直连为工作区", firstURL.lastPathComponent)
                        )
                        appState.openSetupWizardWithMountURL(firstURL)
                        return
                    }
                }
            }

            // Loose media files (or multi-selection): pre-seed Create Library wizard for zero-friction Day-0 import
            appState.showToast(
                TroveL10n.f("day0.drop.import_ready_toast", fallback: "已就绪 %lld 项素材，新建资源库后将自动导入", droppedURLs.count)
            )
            appState.openSetupWizardWithImportURLs(droppedURLs)
        }
    }

    // MARK: - Empty State

    @ViewBuilder
    private var emptyQueryView: some View {
        if appState.aliveCount == 0 && appState.scope != .trash {
            EmptyLibraryOnboardingView(appState: appState) { eagleURL in
                pendingDroppedEagleURL = eagleURL
            }
        } else if appState.isSemanticInputActive {
            SemanticEmptyStateView(
                appState: appState,
                aiModels: appState.aiModels,
                semanticEngine: appState.semanticEngine
            )
        } else {
            NormalSearchEmptyStateView(
                appState: appState,
                vision: appState.vision,
                fontLens: appState.fontLensState,
                videoLens: appState.videoLensState
            )
        }
    }
}

private struct ToolbarSearchContent: View {
    @ObservedObject var appState: AppState
    var body: some View {
        if !appState.isFaceGrid && !appState.peopleBrowseState.reviewing {
            ToolbarGlassSearchBar(appState: appState)
        }
    }
}
