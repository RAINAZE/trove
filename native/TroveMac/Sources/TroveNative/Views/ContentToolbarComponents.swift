import AppKit
import SwiftUI

// MARK: - Top Bar Leading-Left Prominent Glass Search & Semantic Bar

struct ToolbarHistoryNavigationControls: View {
    @ObservedObject var appState: AppState

    var body: some View {
        let backList = appState.backHistoryEntries()
        let fwdList = appState.forwardHistoryEntries()

        HStack(spacing: 2) {
            Button {
                appState.navBack()
            } label: {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!appState.canGoBack)
            .help(TroveL10n.t("toolbar.nav.back_help", fallback: "返回上一视图 (⌘[) · 右键查看历史"))
            .accessibilityLabel(TroveL10n.t("menu.nav_back", fallback: "后退"))
            .contextMenu {
                if backList.isEmpty {
                    Text(TroveL10n.t("toolbar.nav.no_history", fallback: "暂无历史记录"))
                } else {
                    ForEach(backList, id: \.index) { item in
                        Button(item.title) {
                            appState.navJump(to: item.index)
                        }
                    }
                }
            }

            Button {
                appState.navForward()
            } label: {
                Image(systemName: "chevron.forward")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!appState.canGoForward)
            .help(TroveL10n.t("toolbar.nav.forward_help", fallback: "前进到下一视图 (⌘]) · 右键查看历史"))
            .accessibilityLabel(TroveL10n.t("menu.nav_forward", fallback: "前进"))
            .contextMenu {
                if fwdList.isEmpty {
                    Text(TroveL10n.t("toolbar.nav.no_history", fallback: "暂无历史记录"))
                } else {
                    ForEach(fwdList, id: \.index) { item in
                        Button(item.title) {
                            appState.navJump(to: item.index)
                        }
                    }
                }
            }
        }
        .fixedSize()
    }
}

struct ToolbarGlassSearchBar: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var cloudSync: CloudSyncStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @ViewState private var isSearchFocused: Bool = false
    @ViewState private var isSemanticPillHovered: Bool = false

    init(appState: AppState) {
        self.appState = appState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
    }

    private var searchChromeInk: Color { TroveGlassTokens.searchChromeInk(colorScheme, colorSchemeContrast) }

    private static func containsDSLTrigger(_ text: String) -> Bool {
        text.contains("#") || text.contains("@") || text.contains(":")
    }

    var body: some View {
        let isPeopleOverview = (appState.scope == .people)
        let isSemantic = !isPeopleOverview && appState.isSemanticInputActive
        let isDisabled = appState.libHandle == nil
        let activeText = isPeopleOverview ? appState.peopleBrowseState.filterText : appState.searchText
        let textBinding: Binding<String> = isPeopleOverview
            ? $appState.peopleBrowseState.filterText
            : $appState.searchText
        let placeholderText: String = {
            if isPeopleOverview {
                return TroveL10n.t("people.search.placeholder", fallback: "筛选人物…")
            }
            if isSemantic {
                return TroveL10n.t("search.placeholder.semantic", fallback: "描述画面内容、风格或场景…")
            }
            return TroveL10n.t("search.placeholder.keyword", fallback: "搜索素材、标签或文字…")
        }()

        HStack(spacing: 6) {
            ZStack {
                if !isPeopleOverview && appState.isSemanticSearching {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 14, height: 14)
                } else {
                    Image(systemName: isSemantic ? "sparkle.magnifyingglass" : "magnifyingglass")
                        .renderingMode(.template)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(isSemantic || isSearchFocused ? Color.accentColor : searchChromeInk)
                }
            }
            .frame(width: 18, height: 18)

            // Input + inline clear button share one flexible container so toggling clear never shifts
            // the trailing Filter/Semantic controls while preserving full placeholder width when empty.
            HStack(spacing: 4) {
                TroveBorderlessSearchInput(
                    text: textBinding,
                    placeholder: placeholderText,
                    font: .systemFont(ofSize: 13, weight: .regular),
                    accessibilityLabelText: isPeopleOverview
                        ? TroveL10n.t("people.search.a11y", fallback: "筛选人物输入框")
                        : (isSemantic
                            ? TroveL10n.t("search.field.a11y_semantic", fallback: "语义搜图输入框")
                            : TroveL10n.t("search.field.a11y_keyword", fallback: "搜索素材输入框")),
                    onFocusChange: { focused in
                        isSearchFocused = focused
                        if focused && !isPeopleOverview && appState.libHandle != nil
                            && (!isSemantic || Self.containsDSLTrigger(activeText))
                        {
                            appState.showDSLAssistPopover = true
                        }
                    },
                    onSubmit: {
                        if isPeopleOverview {
                            if appState.submitPeopleSearch() {
                                (appState.wallView?.window ?? NSApp.keyWindow)?.makeFirstResponder(nil)
                            }
                            return
                        }
                        if appState.showDSLAssistPopover && appState.searchDSL.acceptSelectedCompletion(into: appState) {
                            return
                        }
                        if appState.isSemanticInputActive {
                            appState.runSemanticSearch()
                            appState.restoreCanvasFocus()
                        } else {
                            appState.recordRecentSearch(appState.searchText)
                            appState.showDSLAssistPopover = false
                            appState.cancelPendingSearch()
                            appState.runCurrentSearch { state in
                                state.selectFirstQueryResultIfEmpty()
                                state.recordNavigationStateSnapshot(captureScrollAnchor: true)
                            }
                            appState.restoreCanvasFocus()
                        }
                    },
                    onEscape: {
                        if isPeopleOverview {
                            if !appState.peopleBrowseState.filterText.isEmpty {
                                appState.peopleBrowseState.filterText = ""
                            } else {
                                (appState.wallView?.window ?? NSApp.keyWindow)?.makeFirstResponder(nil)
                            }
                            return
                        }
                        if appState.showDSLAssistPopover {
                            appState.showDSLAssistPopover = false
                            if !appState.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                return
                            }
                        }
                        if !appState.searchText.isEmpty {
                            appState.searchText = ""
                        } else if appState.isSemanticInputActive {
                            appState.exitSemanticSearch()
                            appState.restoreCanvasFocus()
                        } else {
                            appState.restoreCanvasFocus()
                        }
                    }
                )
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                .disabled(isDisabled)
                .help(TroveL10n.t("search.field.help", fallback: "搜索素材、标签、文字或语法 (⌘F)"))

                if !activeText.isEmpty {
                    let clearText = isPeopleOverview
                        ? TroveL10n.t("people.action.clear_filter", fallback: "清除筛选")
                        : TroveL10n.t("search.clear", fallback: "清空搜索")
                    Button {
                        if isPeopleOverview {
                            appState.peopleBrowseState.filterText = ""
                        } else {
                            appState.searchText = ""
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .renderingMode(.template)
                            .font(.system(size: 13.5, weight: .regular))
                            .foregroundStyle(searchChromeInk)
                            .frame(width: 24, height: 24)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(clearText)
                    .help(clearText)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

            // Inline Filter Bar toggle inside the unified search capsule (zero extra toolbar slot)
            if !isPeopleOverview {
                let activeFilterCount = appState.activeFilterChipCount
                let hasAnyExclusionActive = appState.filters.hasAnyExclusion || appState.hasActiveSemanticExclusion
                let exclusionOnly = hasAnyExclusionActive
                    && appState.filters.activeCount == appState.filters.totalExclusionCount
                    && appState.searchDSL.harmonyColorHexes.isEmpty
                    && appState.cloudFilterMode == .all
                let filtersHighlighted = appState.showFilterBar
                    || activeFilterCount > 0
                    || appState.filters.isActive
                    || appState.hasActiveSemanticExclusion
                    || appState.cloudFilterMode != .all
                let filterTint: Color = exclusionOnly ? Color.orange : Color.accentColor
                Button {
                    appState.showFilterBar.toggle()
                } label: {
                    Group {
                        if appState.isSemanticExcluding && !appState.isSemanticSearching {
                            ProgressView()
                                .controlSize(.mini)
                                .frame(width: 14, height: 14)
                        } else {
                            Image(systemName: filtersHighlighted ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                                .renderingMode(.template)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(filtersHighlighted ? filterTint : searchChromeInk)
                        }
                    }
                    .frame(width: 24, height: 24)
                    .overlay(alignment: .topTrailing) {
                        if activeFilterCount > 0 {
                            Text(activeFilterCount > 9 ? "9+" : "\(activeFilterCount)")
                                .font(.system(size: 8.5, weight: .bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 3.5)
                                .frame(minWidth: 13, minHeight: 13)
                                .background(filterTint, in: Capsule())
                                .offset(x: 3, y: -2)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Circle())
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .disabled(isDisabled)
                .help(
                    activeFilterCount > 0
                        ? TroveL10n.f("toolbar.filter.active_count_help", fallback: "显示或隐藏筛选栏 (⇧⌘F) · 当前 %d 项筛选生效", activeFilterCount)
                        : TroveL10n.t("toolbar.filter.help", fallback: "显示或隐藏筛选栏 (⇧⌘F)")
                )
                .accessibilityLabel(
                    activeFilterCount > 0
                        ? TroveL10n.f("toolbar.filter.active_count_a11y", fallback: "筛选栏，已启用 %d 项筛选", activeFilterCount)
                        : TroveL10n.t("toolbar.filter.a11y", fallback: "筛选栏")
                )
            }

            // Inline one-click Semantic Search toggle pill (hidden on People overview where search filters people)
            if !isPeopleOverview {
                Button {
                    appState.toggleSearchMode()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .renderingMode(.template)
                            .font(.callout.weight(.semibold))
                        Text(TroveL10n.t("search.semantic_badge", fallback: "语义"))
                            .font(.callout.weight(isSemantic ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(isSemantic ? Color.accentColor : searchChromeInk)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        isSemantic
                            ? TroveGlassTokens.rowSelectedFill
                            : (isSemanticPillHovered ? TroveGlassTokens.rowHoverFill : Color.clear),
                        in: Capsule()
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .disabled(isDisabled)
                .fixedSize()
                .onHover { isSemanticPillHovered = $0 }
                .troveMotion(TroveMotion.hover, value: isSemanticPillHovered, enabled: appState.displayOptions.enableAnimations)
                .help(
                    isSemantic
                        ? TroveL10n.t("search.semantic_toggle.exit_help", fallback: "退出语义搜图 (⇧⌘S)")
                        : TroveL10n.t("search.semantic_toggle.enter_help", fallback: "切换为语义搜图 — 按画面描述查找素材 (⇧⌘S)")
                )
                .accessibilityLabel(TroveL10n.t("search.semantic_toggle.a11y", fallback: "切换语义搜图"))
                .accessibilityAddTraits(isSemantic ? .isSelected : [])
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, isPeopleOverview ? 8 : 4)
        .frame(
            minWidth: TroveGlassTokens.toolbarSearchMinWidth,
            idealWidth: TroveGlassTokens.toolbarSearchIdealWidth,
            maxWidth: TroveGlassTokens.toolbarSearchMaxWidth
        )
        .frame(height: TroveGlassTokens.toolbarPillHeight)
        .troveGlassCapsule(interactive: true)
        .overlay {
            TroveControlOutline(
                radius: TroveGlassTokens.toolbarPillHeight / 2,
                focused: isSearchFocused, selected: isSemantic,
                idleColor: isSemantic ? Color.accentColor.opacity(0.35) : .clear,
                idleWidth: 0.75
            )
        }
        .opacity(isDisabled ? 0.55 : 1.0)
        .help(
            isPeopleOverview
                ? TroveL10n.t("people.search.placeholder", fallback: "筛选人物…")
                : TroveL10n.t("search.field.help", fallback: "搜索素材、标签、文字或语法 (⌘F)")
        )
        .troveMotion(TroveMotion.hover, value: isSearchFocused, enabled: appState.displayOptions.enableAnimations)
        .troveMotion(TroveMotion.subtleState, value: isSemantic, enabled: appState.displayOptions.enableAnimations)
    }
}

private struct SortPopoverRow: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack {
                Image(systemName: "checkmark")
                    .opacity(isSelected ? 1 : 0)
                    .accessibilityHidden(true)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 14)
                Text(title)
                    .font(.callout)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                isSelected
                    ? TroveGlassTokens.rowSelectedFill
                    : (isHovered ? TroveGlassTokens.rowHoverFill : Color.clear),
                in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered)
    }
}

// MARK: - Consolidated 6-Slot Toolbar Components (Agent Proposals Badge & Unified ⌘J View/Arrange Popover)

private struct AgentProposalSummaryItem: Identifiable, Sendable {
    let id: String
    let title: String
    let summary: String
    let itemCount: Int
}

/// Zero-Chrome on Day-0: renders `EmptyView()` whenever `pendingCount == 0`.
/// Driven by per-window `appState.agentProposals` (`DispatchSource` on `STATE_DIR/agent-sandbox/` — zero polling at idle).
struct ToolbarAgentProposalsBadge: View {
    let appState: AppState
    @ObservedObject var proposalsStore: AgentProposalsStore

    var body: some View {
        let count = proposalsStore.pendingCount
        if count > 0 {
            Button {
                NotificationCenter.default.post(name: .troveOpenAgentProposals, object: appState)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "tray.and.arrow.down.fill")
                        .font(.caption2.weight(.semibold))
                    Text(TroveL10n.f("toolbar.agent_proposals.badge", fallback: "%d 项待审提案", count))
                        .font(.caption.weight(.medium).monospacedDigit())
                        .lineLimit(1)
                }
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("toolbar.agent_proposals.help", fallback: "查看并审批 AI 代理提交的整理提案"))
            .accessibilityLabel(TroveL10n.f("toolbar.agent_proposals.a11y", fallback: "%d 项待审 AI 提案", count))
        }
    }
}

struct ToolbarViewAndArrangeButton: View {
    let appState: AppState
    @ObservedObject var sheetRouter: SheetRouterStore
    let isSidebarVisible: Bool
    @Binding var showVisualTrailsDrawer: Bool
    @ViewState private var pendingDeletePreset: WorkspaceScenePreset? = nil

    var body: some View {
        Button {
            sheetRouter.showViewOptions.toggle()
        } label: {
            Label(TroveL10n.t("toolbar.view_arrange.title", fallback: "视图与排布"), systemImage: "slider.horizontal.3")
                .frame(width: 18)
        }
        .disabled(appState.peopleBrowseState.reviewing)
        .help(appState.isPeopleCanvas ? PeopleText.t("grid.options") : TroveL10n.t("toolbar.view_arrange.help", fallback: "视图选项、排序、分组、视角与场景预设 (⌘J)"))
        .accessibilityLabel(TroveL10n.t("toolbar.view_arrange.a11y", fallback: "视图与排布"))
        .popover(isPresented: $sheetRouter.showViewOptions, arrowEdge: .bottom) {
            if appState.isPeopleCanvas {
                PeopleViewOptions(appState: appState)
            } else {
                ViewAndArrangePopoverView(
                    appState: appState,
                    isSidebarVisible: isSidebarVisible,
                    showVisualTrailsDrawer: $showVisualTrailsDrawer,
                    onRequestDeletePreset: { preset in
                        pendingDeletePreset = preset
                    },
                    onClose: { sheetRouter.showViewOptions = false }
                )
            }
        }
        .confirmationDialog(
            TroveL10n.f("preset.v095.delete_confirm_title", fallback: "删除自定义场景「%@」？", pendingDeletePreset?.name ?? ""),
            isPresented: Binding(
                get: { pendingDeletePreset != nil },
                set: { if !$0 { pendingDeletePreset = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(TroveL10n.t("preset.v095.delete_confirm_btn", fallback: "删除场景"), role: .destructive) {
                if let target = pendingDeletePreset {
                    _ = appState.deleteWorkspacePreset(id: target.id)
                }
                pendingDeletePreset = nil
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                pendingDeletePreset = nil
            }
        } message: {
            Text(TroveL10n.t("preset.v095.delete_confirm_msg", fallback: "仅删除该自定义工作台场景，不会影响资源库中的任何素材。"))
        }
        .transaction { $0.animation = nil }
    }
}

enum ViewArrangeTab: String, CaseIterable, Identifiable {
    case display
    case sort
    case browsing
    case lensAndPresets

    var id: String { rawValue }

    var label: String {
        switch self {
        case .display: return TroveL10n.t("toolbar.arrange.tab_display", fallback: "布局")
        case .browsing: return TroveL10n.t("toolbar.arrange.tab_browsing", fallback: "浏览")
        case .sort: return TroveL10n.t("toolbar.arrange.tab_sort", fallback: "排序")
        case .lensAndPresets: return TroveL10n.t("toolbar.arrange.tab_lens", fallback: "视角与预设")
        }
    }
}

struct ViewAndArrangePopoverView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var toastHud: ToastHudStore
    let isSidebarVisible: Bool
    @Binding var showVisualTrailsDrawer: Bool
    let onRequestDeletePreset: (WorkspaceScenePreset) -> Void
    let onClose: () -> Void

    @ViewState private var selectedTab: ViewArrangeTab = .display

    init(
        appState: AppState,
        initialTab: ViewArrangeTab = .display,
        isSidebarVisible: Bool,
        showVisualTrailsDrawer: Binding<Bool>,
        onRequestDeletePreset: @escaping (WorkspaceScenePreset) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.appState = appState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._toastHud = ObservedObject(wrappedValue: appState.toastHud)
        self._selectedTab = ViewState(wrappedValue: initialTab)
        self.isSidebarVisible = isSidebarVisible
        self._showVisualTrailsDrawer = showVisualTrailsDrawer
        self.onRequestDeletePreset = onRequestDeletePreset
        self.onClose = onClose
    }

    private func sortFieldTitle(_ field: SortField) -> String {
        switch field {
        case .color: return TroveL10n.t("model.cond.prop.color", fallback: "色彩")
        case .relevance: return TroveL10n.t("toolbar.sort.relevance_short", fallback: "相关度")
        default: return field.label
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker(TroveL10n.t("toolbar.view_arrange.title", fallback: "视图与排布"), selection: $selectedTab) {
                ForEach(ViewArrangeTab.allCases) { tab in
                    Text(tab.label).tag(tab)
                }
            }
            .troveTabPicker()
            .labelsHidden()
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            switch selectedTab {
            case .display, .browsing:
                if selectedTab == .display && appState.isListCanvasActive {
                    CanvasOptionsPane(appState: appState, browsing: false)
                } else {
                    ScrollView {
                        CanvasOptionsPane(appState: appState, browsing: selectedTab == .browsing)
                    }
                    .frame(maxHeight: pageHeight)
                    .troveSoftVerticalScrollEdges()
                    .id(selectedTab)
                }
            case .sort:
                sortPane
            case .lensAndPresets:
                lensAndPresetsPane
            }

            Divider()
            compactWorkspaceToolsFooter
        }
        .frame(width: 344)
    }

    private var pageHeight: CGFloat {
        let screen = appState.wallView?.window?.screen ?? NSApp.keyWindow?.screen ?? NSScreen.main
        return min(552, max(320, (screen?.visibleFrame.height ?? 800) - 200))
    }

    private var sortPane: some View {
        let fields = appState.isSemanticOrSimilarityActive ? SortField.allCases : SortField.standardCases
        let shuffled = searchDSL.videoShuffleSeed != nil
        let random = appState.sortField == .random && searchDSL.watchSortOverride == nil
        return ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(TroveL10n.t("toolbar.sort.section", fallback: "排序方式"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(TroveGlassTokens.secondaryText)
                    Spacer()
                    if random && !shuffled {
                        Button { appState.shuffleRandomSort() } label: {
                            Label(TroveL10n.t("video.lens.shuffle.reroll", fallback: "重新随机洗牌"), systemImage: "shuffle")
                        }
                        .controlSize(.small)
                    } else if !shuffled {
                        Picker(TroveL10n.t("toolbar.sort.direction", fallback: "排序方向"), selection: Binding(
                            get: { appState.sortDirection },
                            set: { direction in
                                if let watch = searchDSL.watchSortOverride {
                                    appState.setWatchSort(watch, direction: direction)
                                } else {
                                    appState.setSort(field: appState.sortField, direction: direction)
                                }
                            }
                        )) {
                            ForEach(SortDirection.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .fixedSize()
                    }
                }
                .padding(.bottom, 4)

                ForEach(fields) { field in
                    SortPopoverRow(
                        title: sortFieldTitle(field),
                        isSelected: !shuffled && searchDSL.watchSortOverride == nil && appState.sortField == field
                    ) {
                        appState.setSort(field: field)
                    }
                }

                Divider().padding(.vertical, 4)
                Text(TroveL10n.t("toolbar.sort.watch_history", fallback: "观看记录"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(TroveGlassTokens.secondaryText)
                ForEach(AppState.WatchSortOverride.allCases) { watchSort in
                    SortPopoverRow(
                        title: watchSort.label,
                        isSelected: !shuffled && searchDSL.watchSortOverride == watchSort
                    ) {
                        appState.setWatchSort(watchSort)
                    }
                }
            }
            .padding(TroveGlassTokens.panelContentPaddingH)
        }
        .frame(maxHeight: min(456, pageHeight))
        .troveSoftVerticalScrollEdges()
    }

    private var lensAndPresetsPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(TroveL10n.t("lens.switcher.label", fallback: "工作台视角"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(TroveGlassTokens.secondaryText)

                    ForEach(WorkspaceLens.selectableCases) { lens in
                        let isSelected = appState.lensState.activeLens == lens
                        Button {
                            appState.setWorkspaceLens(lens)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: lens.sfSymbol)
                                    .font(.callout)
                                    .foregroundStyle(isSelected ? Color.accentColor : TroveGlassTokens.secondaryText)
                                    .frame(width: 18)
                                Text(lens.displayName)
                                    .font(.callout)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                isSelected ? TroveGlassTokens.rowSelectedFill : Color.clear,
                                in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .disabled(appState.libHandle == nil)
                    }
                }

                if appState.libHandle != nil {
                    Divider()
                    WorkspacePresetsPopoverView(
                        appState: appState,
                        isSidebarVisible: isSidebarVisible,
                        embeddedInHostPopover: true,
                        onRequestDeletePreset: onRequestDeletePreset,
                        onDismiss: onClose
                    )
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
        }
        .frame(height: min(480, pageHeight))
        .troveSoftVerticalScrollEdges()
    }

    private var compactWorkspaceToolsFooter: some View {
        let hasLib = appState.libHandle != nil
        let vaultKey = appState.currentVaultLibraryKey
        let hasVault = hasLib && appState.privacyVault.hasVaultFolders(forLibraryKey: vaultKey)
        let isVaultUnlocked = hasVault && appState.privacyVault.isVaultUnlocked(forLibraryKey: vaultKey)

        return HStack(spacing: 6) {
            Menu {
                Button {
                    showVisualTrailsDrawer.toggle()
                    onClose()
                } label: {
                    Label(
                        TroveL10n.t("toolbar.tools.trails", fallback: "视觉轨迹抽屉"),
                        systemImage: showVisualTrailsDrawer ? "checkmark" : "point.topleft.down.to.point.bottomright.curvepath"
                    )
                }
                .disabled(!hasLib)

                Button {
                    appState.toastHud.showShelf.toggle()
                    onClose()
                } label: {
                    Label(
                        TroveL10n.termShelf,
                        systemImage: toastHud.showShelf ? "checkmark" : "tray"
                    )
                }
                .disabled(!hasLib)

                Button {
                    appState.togglePainterSource(itemIdx: nil)
                    onClose()
                } label: {
                    Label(
                        TroveL10n.t("toolbar.painter", fallback: "格式刷"),
                        systemImage: toastHud.painterSourceItemIdx != nil ? "checkmark" : "paintbrush"
                    )
                }
                .disabled(!hasLib || (!appState.isWritable && toastHud.painterSourceItemIdx == nil))

                Button {
                    onClose()
                    appState.openAIStudio(tab: .overview)
                } label: {
                    Label(TroveL10n.t("toolbar.intel.a11y", fallback: "本地智能中心"), systemImage: "sparkles")
                }
                .disabled(!hasLib)

                if hasVault {
                    Divider()
                    Button {
                        onClose()
                        if isVaultUnlocked {
                            appState.privacyVault.lockVault(libraryKey: vaultKey)
                        } else {
                            Task { @MainActor in
                                let (ok, errMsg) = await appState.privacyVault.authenticateAndUnlock(
                                    reason: TroveL10n.t("privacy.vault.auth_reason", fallback: "验证身份以解锁私密保险箱文件夹"),
                                    libraryKey: vaultKey
                                )
                                if ok {
                                    TroveHaptics.perform(.vaultUnlock)
                                } else if let errMsg, !errMsg.isEmpty {
                                    appState.showToast(errMsg, severity: .warning)
                                }
                            }
                        }
                    } label: {
                        Label(
                            isVaultUnlocked
                                ? TroveL10n.t("privacy.vault.toolbar.lock", fallback: "锁定私密空间")
                                : TroveL10n.t("privacy.vault.toolbar.unlock", fallback: "解锁私密空间"),
                            systemImage: isVaultUnlocked ? "lock.open.fill" : "lock.fill"
                        )
                    }
                }
            } label: {
                Label(TroveL10n.t("toolbar.arrange.tab_tools", fallback: "工具"), systemImage: "wrench.and.screwdriver")
                    .font(.caption.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            if selectedTab == .display {
                Button(TroveL10n.t("viewopt.reset_layout", fallback: "还原布局"), action: appState.resetCanvasLayoutOptions)
                    .controlSize(.small)
            } else if selectedTab == .browsing {
                Button(TroveL10n.t("viewopt.reset_browsing", fallback: "还原浏览设置"), action: appState.resetCanvasBrowsingOptions)
                    .controlSize(.small)
            }

            Spacer(minLength: 4)

            Button {
                onClose()
                appState.openQuickJump(mode: .standard)
            } label: {
                Label(TroveL10n.t("toolbar.tools.quick_jump_short", fallback: "⌘K"), systemImage: "magnifyingglass")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.borderless)
            .disabled(!hasLib)
            .help(TroveL10n.t("toolbar.tools.quick_jump", fallback: "指令面板 ⌘K"))

            Button {
                onClose()
                appState.sheetRouter.showShortcutCheatSheet.toggle()
            } label: {
                Label(TroveL10n.t("toolbar.tools.shortcuts_short", fallback: "⌘/"), systemImage: "keyboard")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.borderless)
            .help(TroveL10n.t("quickjump.v095.cmd.shortcuts", fallback: "快捷键指南…"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
