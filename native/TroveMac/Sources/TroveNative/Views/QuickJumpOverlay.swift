import AppKit
import SwiftUI

private enum QuickJumpTab: String, CaseIterable, Identifiable {
    case all
    case selection
    case assets
    case folders
    case tags
    case views
    case commands

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("quickjump.tab.all", fallback: "全部")
        case .selection: return TroveL10n.t("quickjump.v095.tab.selection", fallback: "选中操作")
        case .assets: return TroveL10n.t("quickjump.tab.assets", fallback: "素材")
        case .folders: return TroveL10n.t("quickjump.tab.folders", fallback: "文件夹")
        case .tags: return TroveL10n.t("quickjump.tab.tags", fallback: "标签")
        case .views: return TroveL10n.t("quickjump.tab.views", fallback: "视图与预设")
        case .commands: return TroveL10n.t("quickjump.tab.commands", fallback: "命令")
        }
    }
}

private enum QuickJumpGroup: Equatable {
    case recent, workspace, panels, presets, filing, tagging, moodboards, scope(QuickJumpTab)

    var title: String {
        switch self {
        case .recent: return TroveL10n.t("quickjump.group.recent", fallback: "最近使用")
        case .workspace: return WorkText.t("workspace")
        case .panels: return WorkText.t("panels")
        case .presets: return TroveL10n.t("preset.v095.title", fallback: "工作台场景预设")
        case .filing: return TroveL10n.t("hud.batch.file_folder_help", fallback: "归档到文件夹 (M)")
        case .tagging: return TroveL10n.t("hud.selection.tag_a11y", fallback: "添加标签")
        case .moodboards: return TroveL10n.termMoodboard
        case .scope(let tab): return tab.label
        }
    }
}

private struct QuickJumpItem: Identifiable {
    let id: String
    let tab: QuickJumpTab
    let group: QuickJumpGroup
    let title: String
    let subtitle: String
    let icon: String
    let iconTint: Color
    let thumbnailPath: String?
    let badgeText: String?
    let isShortcutBadge: Bool
    let altBadgeText: String?
    let priorityBoost: Int
    let hideInAll: Bool
    let searchKeyLower: String
    let action: (AppState) -> Void
    let altAction: ((AppState) -> Void)?

    init(
        id: String,
        tab: QuickJumpTab,
        group: QuickJumpGroup? = nil,
        title: String,
        subtitle: String,
        icon: String,
        iconTint: Color,
        thumbnailPath: String? = nil,
        badgeText: String?,
        isShortcutBadge: Bool,
        altBadgeText: String? = nil,
        priorityBoost: Int = 0,
        hideInAll: Bool = false,
        searchKeyLower: String,
        action: @escaping (AppState) -> Void,
        altAction: ((AppState) -> Void)? = nil
    ) {
        self.id = id
        self.tab = tab
        self.group = group ?? .scope(tab)
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.iconTint = iconTint
        self.thumbnailPath = thumbnailPath
        self.badgeText = badgeText
        self.isShortcutBadge = isShortcutBadge
        self.altBadgeText = altBadgeText
        self.priorityBoost = priorityBoost
        self.hideInAll = hideInAll
        self.searchKeyLower = searchKeyLower
        self.action = action
        self.altAction = altAction
    }
}

struct QuickJumpOverlay: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var sheetRouter: SheetRouterStore
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var privacyVault: PrivacyVaultController
    @ObservedObject private var selectionState: SelectionState
    @ObservedObject private var inspector: InspectorState
    @ObservedObject private var vision: VisionIntelligence
    @ObservedObject private var faceEngine: FaceRecognitionEngine
    @ObservedObject private var workbench: WorkspaceTaskStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(appState: AppState) {
        self.appState = appState
        self._sheetRouter = ObservedObject(wrappedValue: appState.sheetRouter)
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._privacyVault = ObservedObject(wrappedValue: appState.privacyVault)
        self._selectionState = ObservedObject(wrappedValue: appState.selectionState)
        self._inspector = ObservedObject(wrappedValue: appState.inspector)
        self._vision = ObservedObject(wrappedValue: appState.vision)
        self._faceEngine = ObservedObject(wrappedValue: appState.faceEngine)
        self._workbench = ObservedObject(wrappedValue: appState.workbench)
    }
    @ViewState private var queryText: String = ""
    @ViewState private var activeTab: QuickJumpTab = .all
    @ViewState private var selectedID: String?
    @ViewState private var scrollTrigger: Int = 0
    @ViewState private var catalog: [QuickJumpItem] = []
    @ViewState private var matchedAssets: (search: AssetSearch, items: [QuickJumpItem])?
    @ViewState private var cachedResults = CatalogMatches()
    @ViewState private var catalogVersion: UInt64 = 0
    @ViewState private var hoveredTab: QuickJumpTab? = nil
    @ViewState private var lastPointerScreenLoc: CGPoint = .zero
    @ViewState private var allowHoverSelect: Bool = true
    @FocusState private var searchFocused: Bool
    @Namespace private var tabNS

    private struct ResultsCacheKey: Equatable {
        let queryText: String
        let activeTab: QuickJumpTab
        let catalogVersion: UInt64
        let mruVersion: UInt64
    }

    private struct AssetSearch: Equatable {
        let library: ObjectIdentifier
        let revision: UInt64
        let vaultRevision: UInt64
        let text: String
    }

    private var assetSearch: AssetSearch? {
        guard activeTab == .all || activeTab == .assets, appState.quickJumpLaunchMode == .standard,
              let lib = appState.libHandle else { return nil }
        let text = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("#") else { return nil }
        return AssetSearch(library: ObjectIdentifier(lib), revision: lib.rev, vaultRevision: privacyVault.stateRevision, text: text)
    }

    private struct CatalogMatches {
        var items: [QuickJumpItem] = []
        var assetIndex: Int = 0
        var semanticAction: QuickJumpItem?
        var headings: [Int: String] = [:]
    }

    // An asynchronous asset match can insert rows above the selected command.
    private func selectedIndex(in results: [QuickJumpItem]) -> Int {
        guard let selectedID else { return 0 }
        return results.firstIndex { $0.id == selectedID } ?? 0
    }

    private func results(for search: AssetSearch?) -> [QuickJumpItem] {
        // Never show a previous query's assets while its replacement is being debounced.
        let assets = matchedAssets?.search == search ? matchedAssets?.items ?? [] : []
        if activeTab == .assets { return assets }
        var items = cachedResults.items
        if !assets.isEmpty {
            items.insert(contentsOf: assets, at: cachedResults.assetIndex)
        }
        if let action = cachedResults.semanticAction {
            if items.count > 79 { items.removeLast(items.count - 79) }
            items.append(action)
        }
        return items
    }

    // Lightbox commands are scoped to the displayed asset. Catalog actions capture
    // its stable ID because dismissal clears the router before executing a command.
    private var quickItemID: String? { appState.sheetRouter.quickJumpItemID }
    private var actionCount: Int { quickItemID == nil ? appState.selectedItemIndices.count : 1 }
    private var hasActiveSelection: Bool { actionCount > 0 }

    private var visibleTabs: [QuickJumpTab] {
        switch appState.quickJumpLaunchMode {
        case .quickFileFolder:
            return quickItemID == nil ? [.folders, .selection, .all] : [.folders]
        case .quickTag:
            return quickItemID == nil ? [.tags, .selection, .all] : [.tags]
        case .standard:
            if hasActiveSelection {
                return QuickJumpTab.allCases
            }
            return QuickJumpTab.allCases.filter { $0 != .selection }
        }
    }

    private var catalogRefreshKey: String {
        "\(TroveL10n.activeLanguageCode)|\(appState.libraryPath)|\(appState.libHandle?.rev ?? 0)|\(appState.inboxCount)|\(appState.unfiledCount)|\(appState.tags.count)|\(appState.tagGroups.count)|\(appState.missingCount)|\(appState.deletedCount)|\(appState.selectedItemIndices.count)|\(appState.flatFolders.count)|\(appState.smartFolders.count)|\(appState.faceEngine.visiblePeopleCount)|\(appState.vision.isIndexingOCR)|\(appState.vision.isIndexingVision)|\(appState.showShelf)|\(appState.showFilterBar)|\(appState.showInspector)|\(appState.isWritable)|\(appState.canUndo)|\(appState.canRedo)|\(appState.hasSyncConflict)|\(appState.cloudConflictVersions.count)|\(appState.isICloudLibrary)|\(appState.cloudStorageKind.rawValue)|\(appState.recentLibraries.count)|\(appState.privacyVault.stateRevision)|\(appState.extendedMeta.revision)|\(appState.workspacePresets.count)|\(appState.activeWorkspacePresetId ?? "")|\(appState.quickJumpLaunchMode.rawValue)|\(quickItemID ?? "")|\(WorkspaceWindowManager.shared.detachedStageFollowsSelection)"
    }

    private var resultsCacheKey: ResultsCacheKey {
        ResultsCacheKey(
            queryText: queryText,
            activeTab: activeTab,
            catalogVersion: catalogVersion,
            mruVersion: appState.quickJumpHistoryVersion
        )
    }

    private func dismissQuickJump(restoreFocus: Bool = true) {
        appState.quickJumpLaunchMode = .standard
        appState.showQuickJump = false
        if restoreFocus, appState.lightboxItemIdx == nil {
            appState.restoreCanvasFocus()
        }
    }

    var body: some View {
        let search = assetSearch
        let results = results(for: search)
        let animOn = appState.displayOptions.enableAnimations

        ZStack {
            Button {
                dismissQuickJump()
            } label: {
                Color.black.opacity(0.24)
                    .ignoresSafeArea()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("common.close", fallback: "关闭"))

            VStack(spacing: 0) {
                searchInputHeader(results: results)
                if hasActiveSelection {
                    selectionContextStrip
                }
                TroveGlassDivider()
                scopeTabsBar(resultCount: results.count, animOn: animOn)
                TroveGlassDivider()
                resultsSection(results: results, animOn: animOn)
                keyboardHintsFooter(results: results)
            }
            .frame(maxWidth: 640)
            .trovePaletteSurface()
            .padding(.horizontal, 18)
            .padding(.bottom, 72)
        }
        .onAppear {
            switch appState.quickJumpLaunchMode {
            case .quickFileFolder:
                activeTab = .folders
            case .quickTag:
                activeTab = .tags
            case .standard:
                activeTab = .all
            }
            allowHoverSelect = false
            lastPointerScreenLoc = NSEvent.mouseLocation
            catalog = buildCatalog()
            catalogVersion &+= 1
            selectedID = nil
        }
        .task {
            // Let the overlay join its window before transferring focus from AppKit.
            await Task.yield()
            guard !Task.isCancelled, appState.showQuickJump else { return }
            searchFocused = true
        }
        .troveOnChange(of: catalogRefreshKey) { _, _ in
            if !visibleTabs.contains(activeTab) {
                activeTab = visibleTabs.first ?? .all
            }
            catalog = buildCatalog()
            catalogVersion &+= 1
        }
        .troveOnChange(of: resultsCacheKey) { _, _ in
            cachedResults = computeFilteredItems()
        }
        .troveOnChange(of: queryText) { _, _ in
            selectedID = nil
            allowHoverSelect = false
            lastPointerScreenLoc = NSEvent.mouseLocation
            scrollTrigger &+= 1
        }
        .task(id: search) {
            if let search {
                await performVaultSafeAssetSearch(search)
            } else {
                matchedAssets = nil
            }
        }
        .troveOnKeyPress(.escape) {
            dismissQuickJump()
            return .handled
        }
        .troveOnKeyPress(.return, phases: .down) { press in
            executeSelection(
                in: results,
                alternate: press.modifiers.contains(.option),
                keepOpen: press.modifiers.contains(.shift)
            )
            return .handled
        }
        .troveOnKeyPress(.downArrow) {
            if !results.isEmpty {
                allowHoverSelect = false
                lastPointerScreenLoc = NSEvent.mouseLocation
                selectedID = results[min(results.count - 1, selectedIndex(in: results) + 1)].id
                scrollTrigger &+= 1
            }
            return .handled
        }
        .troveOnKeyPress(.upArrow) {
            if !results.isEmpty {
                allowHoverSelect = false
                lastPointerScreenLoc = NSEvent.mouseLocation
                selectedID = results[max(0, selectedIndex(in: results) - 1)].id
                scrollTrigger &+= 1
            }
            return .handled
        }
        .troveOnKeyPress(.tab, phases: .down) { press in
            let tabs = visibleTabs
            if let cur = tabs.firstIndex(of: activeTab) {
                let delta = press.modifiers.contains(.shift) ? -1 : 1
                activeTab = tabs[(cur + delta + tabs.count) % tabs.count]
                selectedID = nil
                scrollTrigger &+= 1
            }
            return .handled
        }
    }

    private var searchPlaceholderText: String {
        switch appState.quickJumpLaunchMode {
        case .quickFileFolder:
            return TroveL10n.t("quickjump.v095.placeholder.file", fallback: "输入文件夹名 · ⏎ 归档所选 · ⌥⏎ 移动…")
        case .quickTag:
            return TroveL10n.t("quickjump.v095.placeholder.tag", fallback: "输入标签名（或 -标签 移除）· ⏎ 添加 · ⌥⏎ 移除…")
        case .standard:
            if hasActiveSelection {
                return TroveL10n.t("quickjump.v095.placeholder.selection", fallback: "输入文件夹归档、#标签 批增删、情绪板、场景预设或命令…")
            }
            return TroveL10n.t("quickjump.placeholder", fallback: "搜索素材文件名、文件夹、标签、最近库或命令…")
        }
    }

    private var headerIconName: String {
        switch appState.quickJumpLaunchMode {
        case .quickFileFolder: return "folder.badge.plus"
        case .quickTag: return "tag.fill"
        case .standard: return hasActiveSelection ? "bolt.fill" : "magnifyingglass"
        }
    }

    private func searchInputHeader(results: [QuickJumpItem]) -> some View {
        HStack(spacing: 12) {
            Image(systemName: headerIconName)
                .font(.system(size: 16.5, weight: .regular))
                .foregroundStyle(searchFocused || hasActiveSelection ? Color.accentColor : Color.secondary)
                .frame(width: 20, height: 20)

            TextField(searchPlaceholderText, text: $queryText)
                .textFieldStyle(.plain)
                .font(.system(size: 16.5, weight: .regular))
                .focused($searchFocused)
                .troveNoFocusRing()
                .accessibilityLabel(TroveL10n.t("quickjump.search_a11y", fallback: "快速跳转命令与素材搜索"))
                .onSubmit {
                    let flags = NSEvent.modifierFlags
                    executeSelection(in: results, alternate: flags.contains(.option), keepOpen: flags.contains(.shift))
                }

            ZStack {
                if !queryText.isEmpty {
                    TroveGlassIconButton(systemImage: "xmark.circle.fill", size: 24, iconSize: 13.5, isCircular: true) {
                        queryText = ""
                    }
                    .help(TroveL10n.t("search.clear", fallback: "清空搜索"))
                    .accessibilityLabel(TroveL10n.t("search.clear", fallback: "清空搜索"))
                }
            }
            .frame(width: 24, height: 24)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
        .overlay(alignment: .bottom) {
            if searchFocused {
                Rectangle().fill(TroveGlassTokens.focusHairline).frame(height: 2)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }

    private var selectionContextStrip: some View {
        let count = actionCount
        let modeBadge: String = {
            switch appState.quickJumpLaunchMode {
            case .quickFileFolder:
                return TroveL10n.t("quickjump.v095.mode.file", fallback: "快捷归档 (M)")
            case .quickTag:
                return TroveL10n.t("quickjump.v095.mode.tag", fallback: "快捷打标 (T)")
            case .standard:
                return TroveL10n.t("quickjump.v095.mode.selection", fallback: "选中操作优先")
            }
        }()
        return HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.f("quickjump.v095.selected_n", fallback: "已选 %d 项", count))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.accentColor.opacity(0.12), in: Capsule())

            Text(modeBadge)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if !appState.isWritable {
                Text(TroveL10n.t("quickjump.v095.readonly_badge", fallback: "只读保护"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.14), in: Capsule())
                    .help(appState.readOnlyReasonMessage)
            }

            Spacer(minLength: 8)

            if quickItemID != nil {
                Text(TroveL10n.t("lightbox.folder.file_a11y", fallback: "归档当前素材"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if appState.quickJumpLaunchMode != .standard {
                Button(TroveL10n.t("quickjump.v095.show_all_actions", fallback: "切换全部命令")) {
                    appState.quickJumpLaunchMode = .standard
                    activeTab = .all
                    selectedID = nil
                }
                .buttonStyle(.plain)
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.accentColor)
            } else {
                Text(TroveL10n.t("quickjump.v095.tip_inline", fallback: "键入文件夹归档 · #标签 批改"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 9)
    }

    private func scopeTabsBar(resultCount: Int, animOn: Bool) -> some View {
        TroveGlassContainer(spacing: 6) {
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(visibleTabs) { tab in
                            let isSel = activeTab == tab
                            let isHov = hoveredTab == tab
                            Button {
                                troveWithAnimation(enabled: animOn, reduceMotion: reduceMotion, TroveMotion.selection) {
                                    activeTab = tab
                                    selectedID = nil
                                }
                                scrollTrigger &+= 1
                                searchFocused = true
                            } label: {
                                Text(tab.label)
                                    .font(.caption.weight(isSel ? .semibold : .regular))
                                    .foregroundStyle(isSel ? Color.primary : Color.secondary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(
                                        isSel
                                            ? TroveGlassTokens.rowSelectedFill
                                            : (isHov ? TroveGlassTokens.rowHoverFill : Color.clear),
                                        in: Capsule()
                                    )
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                            .accessibilityAddTraits(isSel ? .isSelected : [])
                            .troveGlassID(tab.rawValue, in: tabNS)
                            .onHover { hovering in
                                hoveredTab = hovering ? tab : (hoveredTab == tab ? nil : hoveredTab)
                            }
                        }
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity)

                Text(TroveL10n.f("wall.section.item_count", fallback: "%d 项", resultCount))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .fixedSize()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .troveMotion(TroveMotion.hover, value: hoveredTab, enabled: animOn)
    }

    @ViewBuilder
    private func resultsSection(results: [QuickJumpItem], animOn: Bool) -> some View {
        if results.isEmpty {
            TroveEmptyStateView(
                TroveL10n.t("quickjump.empty.title", fallback: "没有匹配的结果"),
                systemImage: "magnifyingglass",
                description: Text(TroveL10n.t("quickjump.empty.desc", fallback: "尝试更换关键词，或切换分类查看全部命令。"))
            )
            .frame(maxWidth: .infinity, minHeight: 240)
        } else {
            let activeWorkspaceID = appState.scope.isNonWallScope ? nil : "work.\(workbench.mode.rawValue)"
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        let clampedSel = selectedIndex(in: results)
                        ForEach(Array(results.enumerated()), id: \.element.id) { idx, item in
                            QuickJumpResultRow(
                                itemId: item.id,
                                heading: cachedResults.headings[idx],
                                title: item.title,
                                subtitle: !cachedResults.headings.isEmpty && (item.group == .workspace || item.group == .panels)
                                    ? "" : item.subtitle,
                                icon: item.icon,
                                iconTint: item.iconTint,
                                thumbnailPath: item.thumbnailPath,
                                badgeText: item.id == activeWorkspaceID
                                    ? TroveL10n.t("quickjump.v095.badge.active", fallback: "当前") : item.badgeText,
                                altBadgeText: item.altBadgeText,
                                isShortcutBadge: item.isShortcutBadge,
                                isSelected: idx == clampedSel,
                                onSelect: {
                                    selectedID = item.id
                                    let optHeld = NSEvent.modifierFlags.contains(.option)
                                    execute(item, alternate: optHeld)
                                },
                                onHoverSelect: {
                                    let curLoc = NSEvent.mouseLocation
                                    let moved = hypot(curLoc.x - lastPointerScreenLoc.x, curLoc.y - lastPointerScreenLoc.y) > 2.0
                                    if allowHoverSelect || moved {
                                        allowHoverSelect = true
                                        lastPointerScreenLoc = curLoc
                                        selectedID = item.id
                                    }
                                }
                            )
                            .equatable()
                            .id(item.id)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                .frame(maxHeight: 372)
                .troveSoftVerticalScrollEdges()
                .troveOnChange(of: scrollTrigger) { _, _ in
                    guard !results.isEmpty else { return }
                    let target = results[selectedIndex(in: results)].id
                    troveWithAnimation(enabled: animOn, reduceMotion: reduceMotion, TroveMotion.hover) {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
            }
        }
    }

    private func keyboardHintsFooter(results: [QuickJumpItem]) -> some View {
        let clampedSel = selectedIndex(in: results)
        let activeAltHint = results.indices.contains(clampedSel) ? results[clampedSel].altBadgeText : nil
        let isTagRow = results.indices.contains(clampedSel)
            && (results[clampedSel].tab == .tags || results[clampedSel].id.hasPrefix("sel.t.") || results[clampedSel].id.hasPrefix("dynamic.tag."))
        return HStack(spacing: 14) {
            Text(TroveL10n.t("quickjump.hint.select", fallback: "↑↓ 选择"))
            Text(TroveL10n.t("quickjump.hint.open", fallback: "⏎ 执行"))
            if isTagRow {
                Text(TroveL10n.t("quickjump.hint.keep_open", fallback: "⇧⏎ 连打"))
                    .foregroundStyle(Color.accentColor.opacity(0.85))
            }
            if let alt = activeAltHint {
                Text(alt)
                    .foregroundStyle(Color.accentColor.opacity(0.85))
            }
            Text(TroveL10n.t("quickjump.hint.tab", fallback: "Tab / ⇧Tab 切换分类"))
            Spacer()
            Text(TroveL10n.t("quickjump.hint.close", fallback: "Esc 关闭"))
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .troveGlassFooterDock()
    }

    private func performVaultSafeAssetSearch(_ search: AssetSearch) async {
        try? await Task.sleep(nanoseconds: 70_000_000)
        guard !Task.isCancelled, let lib = appState.libHandle, ObjectIdentifier(lib) == search.library else { return }
        let hiddenVaultIds = privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )
        let vaultClause = appState.vaultExclusionQueryClause(hiddenIds: hiddenVaultIds)
        let effectiveQuery = vaultClause.isEmpty ? search.text : "(\(search.text)) \(vaultClause)"
        struct AssetMatchRow: Sendable {
            let id: String
            let name: String
            let ext: String
            let dims: String
            let thumbnailPath: String?
        }
        let found: [AssetMatchRow] = await Task.detached(priority: .userInitiated) {
            guard let qh = lib.runQueryV2(q: effectiveQuery) else { return [] }
            let cap = min(qh.total, 8)
            var out: [AssetMatchRow] = []
            out.reserveCapacity(cap)
            for pos in 0..<cap {
                guard let idx = qh.itemIdx(at: pos),
                      let brief = lib.itemBrief(itemIdx: idx),
                      !brief.folders.contains(where: hiddenVaultIds.contains)
                else { continue }
                let w = Int((brief.width ?? 0).rounded())
                let h = Int((brief.height ?? 0).rounded())
                let dims = (w > 0 && h > 0) ? "\(w)×\(h)" : ""
                out.append(AssetMatchRow(id: brief.id, name: brief.name, ext: brief.ext, dims: dims, thumbnailPath: lib.thumbPath(itemIdx: idx)))
            }
            return out
        }.value
        guard !Task.isCancelled, appState.libHandle === lib, privacyVault.stateRevision == search.vaultRevision else { return }
        let items = found.map { entry in
            let sub = [entry.dims, TroveL10n.t("quickjump.asset.sub", fallback: "直达并选中素材")]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            return QuickJumpItem(
                id: "asset.\(entry.id)",
                tab: .assets,
                title: entry.name,
                subtitle: sub,
                icon: TroveFormat.sfSymbol(forExt: entry.ext),
                iconTint: .accentColor,
                thumbnailPath: entry.thumbnailPath,
                badgeText: entry.ext.isEmpty ? nil : entry.ext.uppercased(),
                isShortcutBadge: true,
                searchKeyLower: "\(entry.name) \(entry.ext)".lowercased()
            ) { st in
                st.revealAndSelectItem(itemId: entry.id)
            }
        }
        matchedAssets = (search, items)
        if selectedID != nil, !allowHoverSelect, !items.isEmpty {
            scrollTrigger &+= 1
        }
    }

    private func executeSelection(in results: [QuickJumpItem], alternate: Bool = false, keepOpen: Bool = false) {
        guard !results.isEmpty else { return }
        execute(results[selectedIndex(in: results)], alternate: alternate, keepOpen: keepOpen)
    }

    private func execute(_ item: QuickJumpItem, alternate: Bool = false, keepOpen: Bool = false) {
        guard appState.showQuickJump else { return }
        if item.id == "dynamic.folder.create" && alternate { return }
        // Folder and tag commands record their use when the write completes.
        if !item.id.hasPrefix("sel.f."), !item.id.hasPrefix("sel.t."), item.id != "dynamic.folder.create" {
            appState.recordQuickJumpRecent(id: item.id)
        }
        let shouldKeepOpen = keepOpen && (item.tab == .tags || item.id.hasPrefix("sel.t.") || item.id.hasPrefix("dynamic.tag."))
        if !shouldKeepOpen {
            dismissQuickJump()
        }
        if alternate, let alt = item.altAction {
            alt(appState)
        } else {
            item.action(appState)
        }
        if shouldKeepOpen {
            queryText = ""
            selectedID = nil
            searchFocused = true
        }
    }

    private func buildCatalog() -> [QuickJumpItem] {
        var items: [QuickJumpItem] = []

        func appendItem(
            id: String,
            tab: QuickJumpTab,
            group: QuickJumpGroup? = nil,
            title: String,
            subtitle: String,
            icon: String,
            iconTint: Color = .secondary,
            badgeText: String? = nil,
            isShortcutBadge: Bool = false,
            altBadgeText: String? = nil,
            priorityBoost: Int = 0,
            hideInAll: Bool = false,
            searchKey: String,
            action: @escaping (AppState) -> Void,
            altAction: ((AppState) -> Void)? = nil
        ) {
            items.append(QuickJumpItem(
                id: id,
                tab: tab,
                group: group,
                title: title,
                subtitle: subtitle,
                icon: icon,
                iconTint: iconTint,
                badgeText: badgeText,
                isShortcutBadge: isShortcutBadge,
                altBadgeText: altBadgeText,
                priorityBoost: priorityBoost,
                hideInAll: hideInAll,
                searchKeyLower: "\(title) \(searchKey)".lowercased(),
                action: action,
                altAction: altAction
            ))
        }

        let itemID = quickItemID
        let selCount = actionCount
        let hiddenVaultIds = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )

        // MARK: Action-First Selection Context (v0.9.5)
        if selCount > 0 {
            if let lastRepeat = appState.lastRepeatableQuickAction {
                appendItem(
                    id: "sel.repeat.last", tab: .selection,
                    title: TroveL10n.f("quickjump.repeat_last.title", fallback: "重复上次：%@", lastRepeat.displayLabel),
                    subtitle: TroveL10n.f("quickjump.repeat_last.sub", fallback: "一键对所选 %d 项执行相同归档或打标操作", selCount),
                    icon: "repeat.circle.fill", iconTint: .accentColor,
                    badgeText: ".", isShortcutBadge: true, priorityBoost: 12,
                    searchKey: "重复 上次 repeat last again \(lastRepeat.displayLabel)"
                ) { st in
                    _ = st.repeatLastQuickAction()
                }
            }

            // Top-level Selection Actions
            appendItem(
                id: "sel.shelf.add", tab: .selection,
                title: TroveL10n.f("quickjump.v095.sel.add_shelf", fallback: "放入暂存架（%d 项）", selCount),
                subtitle: TroveL10n.t("quickjump.v095.sel.add_shelf_sub", fallback: "收集至底部暂存架，便于整批拖出、对比或生成情绪板"),
                icon: "tray.and.arrow.down.fill", iconTint: .accentColor,
                badgeText: "B", isShortcutBadge: true, priorityBoost: 9,
                searchKey: "暂存架 收集 shelf add drop"
            ) { st in
                st.addIdsToShelf(st.selectedItemIds())
                st.showShelf = true
            }

            if selCount >= 2 {
                appendItem(
                    id: "sel.compare", tab: .selection,
                    title: TroveL10n.f("quickjump.v095.sel.compare", fallback: "并排对比所选（%d 项）", selCount),
                    subtitle: TroveL10n.t("quickjump.v095.sel.compare_sub", fallback: "进入全屏并排对比与差值检视"),
                    icon: "rectangle.split.2x1", iconTint: .accentColor,
                    badgeText: "C", isShortcutBadge: true, priorityBoost: 8,
                    searchKey: "对比 compare side by side diff"
                ) { st in
                    st.openCompare()
                }
                appendItem(
                    id: "sel.survey", tab: .selection,
                    title: TroveL10n.f("quickjump.v095.sel.survey", fallback: "联系表审片（%d 项）", selCount),
                    subtitle: TroveL10n.t("quickjump.v095.sel.survey_sub", fallback: "按选区进入联系表挑片视图"),
                    icon: "square.grid.3x3", iconTint: .accentColor,
                    badgeText: "N", isShortcutBadge: true, priorityBoost: 7,
                    searchKey: "联系表 审片 survey contact sheet"
                ) { st in
                    st.openSurvey()
                }
            }

            appendItem(
                id: "sel.mood.new", tab: .selection,
                title: TroveL10n.f("quickjump.v095.sel.new_mood", fallback: "新建情绪板并放入所选（%d 项）", selCount),
                subtitle: TroveL10n.t("quickjump.v095.sel.new_mood_sub", fallback: "创建新画板并自动排布当前选中素材"),
                icon: "rectangle.3.group.bubble.left", iconTint: .purple,
                priorityBoost: 7,
                searchKey: "新建 情绪板 画板 moodboard new create"
            ) { st in
                let ids = st.selectedItemIds()
                st.createMoodboardFromOrderedItemIds(ids)
            }

            appendItem(
                id: "sel.export", tab: .selection,
                title: TroveL10n.f("quickjump.v095.sel.export", fallback: "导出所选素材（%d 项）…", selCount),
                subtitle: TroveL10n.t("quickjump.cmd.export.sub", fallback: "原图导出或转码缩放为 JPEG/PNG/WebP/HEIC"),
                icon: "square.and.arrow.up", iconTint: .accentColor,
                badgeText: "⇧⌘E", isShortcutBadge: true, priorityBoost: 6,
                searchKey: "导出 export batch"
            ) { st in
                st.openExportSheet()
            }

            // Action-First Writable Folders: Return = Archive (add), Option+Return = Move
            for f in appState.flatFolders {
                if !hiddenVaultIds.isEmpty && hiddenVaultIds.contains(f.id) { continue }
                if appState.isInPlaceLibrary && f.isPhysicalFS { continue }
                let folderId = f.id
                let folderName = f.name
                let depthHint = f.depth > 0
                    ? TroveL10n.f("quickjump.sub.subfolder_lvl", fallback: "第 %d 层子文件夹", f.depth + 1)
                    : ((appState.isInPlaceLibrary && !f.isPhysicalFS)
                        ? TroveL10n.t("sidebar.section.virtual_collections", fallback: "虚拟合集")
                        : TroveL10n.t("quickjump.sub.root_folder", fallback: "根文件夹"))
                appendItem(
                    id: "sel.f.\(folderId)",
                    tab: .folders, group: .filing,
                    title: folderName,
                    subtitle: TroveL10n.f("quickjump.v095.sel.folder_sub", fallback: "归档所选 %d 项至此 · %@ · ⌥⏎ 移动", selCount, depthHint),
                    icon: "folder.badge.plus",
                    iconTint: .accentColor,
                    badgeText: TroveL10n.t("quickjump.v095.badge.archive", fallback: "⏎ 归档"),
                    isShortcutBadge: true,
                    altBadgeText: TroveL10n.t("quickjump.v095.badge.move", fallback: "⌥⏎ 移动"),
                    priorityBoost: appState.quickJumpLaunchMode == .quickFileFolder ? 14 : 6,
                    searchKey: "归档 移动 文件夹 folder archive move \(folderName)",
                    action: { st in
                        st.addItems(ids: itemID.map { [$0] } ?? st.selectedItemIds(), toFolder: folderId)
                    },
                    altAction: { st in
                        st.addItems(ids: itemID.map { [$0] } ?? st.selectedItemIds(), toFolder: folderId, mode: .moveSelection)
                    }
                )
            }

            // Action-First Tags: Return = Batch Add, Option+Return = Batch Remove
            for t in appState.tags {
                let tagName = t.name
                appendItem(
                    id: "sel.t.\(tagName)",
                    tab: .tags, group: .tagging,
                    title: "# \(tagName)",
                    subtitle: TroveL10n.f("quickjump.v095.sel.tag_sub", fallback: "为所选 %d 项添加标签（共 %d 项使用）· ⌥⏎ 移除", selCount, t.count),
                    icon: "tag.fill",
                    iconTint: .accentColor,
                    badgeText: TroveL10n.t("quickjump.v095.badge.add_tag", fallback: "⏎ 添加"),
                    isShortcutBadge: true,
                    altBadgeText: TroveL10n.t("quickjump.v095.badge.remove_tag", fallback: "⌥⏎ 移除"),
                    priorityBoost: appState.quickJumpLaunchMode == .quickTag ? 14 : 5,
                    searchKey: "标签 打标 移除 tag #\(tagName) \(tagName)",
                    action: { st in
                        let ids = itemID.map { [$0] } ?? st.selectedItemIds()
                        st.appendTags([tagName], toItemIds: ids)
                    },
                    altAction: { st in
                        let ids = itemID.map { [$0] } ?? st.selectedItemIds()
                        st.removeTags([tagName], fromItemIds: ids)
                    }
                )
            }
        }

        // Direct Moodboards Index (Action-First when selected: Return = Add to Board, Option+Return = Jump to Board)
        for board in appState.extendedMeta.doc.moodboards {
            let boardId = board.id
            let boardName = board.name
            let nodeCount = board.items.count
            if selCount > 0 {
                appendItem(
                    id: "mb.\(boardId)",
                    tab: .selection, group: .moodboards,
                    title: TroveL10n.f("quickjump.v095.mb.add_title", fallback: "情绪板：%@", boardName),
                    subtitle: TroveL10n.f("quickjump.v095.mb.add_sub", fallback: "将所选 %d 项加入画板（现有 %d 项）· ⌥⏎ 直接打开", selCount, nodeCount),
                    icon: "rectangle.3.group.fill",
                    iconTint: .purple,
                    badgeText: TroveL10n.t("quickjump.v095.badge.add_board", fallback: "⏎ 入板"),
                    isShortcutBadge: true,
                    altBadgeText: TroveL10n.t("quickjump.v095.badge.jump", fallback: "⌥⏎ 跳转"),
                    priorityBoost: 6,
                    searchKey: "情绪板 画板 入板 moodboard board \(boardName)",
                    action: { st in
                        let added = st.addSelectedToMoodboard(boardId: boardId)
                        if added > 0 {
                            st.showToast(TroveL10n.f("quickjump.v095.mb.added_toast", fallback: "已将 %d 项加入情绪板「%@」", added, boardName))
                        }
                    },
                    altAction: { st in
                        st.activeMoodboardId = boardId
                        st.setScope(.moodboards)
                    }
                )
            } else {
                appendItem(
                    id: "mb.\(boardId)",
                    tab: .views, group: .moodboards,
                    title: TroveL10n.f("quickjump.v095.mb.open_title", fallback: "情绪板：%@", boardName),
                    subtitle: TroveL10n.f("quickjump.v095.mb.open_sub", fallback: "跳转至自由情绪板画布（%d 个节点）", nodeCount),
                    icon: "rectangle.3.group",
                    iconTint: .purple,
                    badgeText: "\(nodeCount)",
                    searchKey: "情绪板 画板 moodboard board \(boardName)"
                ) { st in
                    st.activeMoodboardId = boardId
                    st.setScope(.moodboards)
                }
            }
        }

        for mode in WorkspaceMode.allCases {
            appendItem(id: "work.\(mode.rawValue)", tab: .views, group: .workspace, title: mode.label,
                       subtitle: WorkText.t("workspace"), icon: mode.icon,
                       searchKey: "工作区 workspace \(mode.rawValue) \(mode.label)") { state in
                if state.scope.isNonWallScope { state.setScope(.all) }
                state.workbench.mode = mode
            }
        }
        for panel in [WorkbenchPanel.lists, .tasks, .savedQueries, .save] {
            appendItem(id: "work.\(panel.rawValue)", tab: .views, group: .panels, title: WorkText.t(panel.rawValue),
                       subtitle: WorkText.t("workspace"), icon: panel.icon,
                       searchKey: "工作区 workspace \(panel.rawValue) \(WorkText.t(panel.rawValue))") { state in
                if panel == .save && state.scope.isNonWallScope { state.setScope(.all) }
                state.workbench.panel = panel
            }
        }
        // Workspace Scene Presets (v0.9.5)
        for preset in appState.workspacePresets {
            let isActive = appState.activeWorkspacePresetId == preset.id
            let presetCopy = preset
            appendItem(
                id: "preset.\(preset.id)",
                tab: .views, group: .presets,
                title: TroveL10n.f("quickjump.v095.preset.title", fallback: "场景预设：%@", preset.name),
                subtitle: preset.builtIn
                    ? TroveL10n.t("quickjump.v095.preset.builtin_sub", fallback: "内置工作台布局、视角与筛选场景")
                    : TroveL10n.t("quickjump.v095.preset.custom_sub", fallback: "自定义工作台场景预设"),
                icon: preset.icon,
                iconTint: isActive ? .accentColor : .secondary,
                badgeText: isActive ? TroveL10n.t("quickjump.v095.badge.active", fallback: "当前") : nil,
                isShortcutBadge: isActive,
                searchKey: "场景 预设 工作台 preset workspace \(preset.name) \(preset.id)"
            ) { st in
                st.applyWorkspacePreset(presetCopy)
            }
        }

        // Views & Quick Filter Presets
        appendItem(
            id: "v.all", tab: .views,
            title: TroveL10n.t("quickjump.v.all", fallback: "全部素材"),
            subtitle: TroveL10n.t("quickjump.v.all.sub", fallback: "清除所有筛选并查看全库"),
            icon: "square.grid.2x2", badgeText: "\(appState.aliveCount)",
            searchKey: "全部素材 all"
        ) { st in
            st.filters.clear()
            st.cloudFilterMode = .all
            st.searchText = ""
            if st.isSemanticInputActive {
                st.exitSemanticSearch()
            } else if st.activeSimilarityBanner != nil || st.activeWhitelistIds != nil {
                st.clearSimilarityMode()
            }
            if st.scope != .all {
                st.setScope(.all)
            } else {
                st.runQueryAndLayout()
            }
        }
        appendItem(
            id: "v.inbox", tab: .views,
            title: TroveL10n.t("quickjump.v.inbox", fallback: "待整理收件箱"),
            subtitle: TroveL10n.t("quickjump.v.inbox.sub", fallback: "未分类且尚未审片或评分的待整理队列"),
            icon: "tray.and.arrow.down", badgeText: "\(appState.inboxCount)",
            searchKey: "收件箱 inbox 待整理"
        ) { $0.setScope(.inbox) }
        appendItem(
            id: "v.pick", tab: .views,
            title: TroveL10n.t("inspector.triage.pick", fallback: "精选"),
            subtitle: TroveL10n.t("quickjump.v.pick.sub", fallback: "已标记精选的素材"),
            icon: "checkmark.circle", iconTint: .green.opacity(0.85), badgeText: "\(appState.extendedMeta.triagePickIds.count)",
            searchKey: "精选 pick triage"
        ) { $0.setScope(.triagePick) }
        appendItem(
            id: "v.reject", tab: .views,
            title: TroveL10n.t("inspector.triage.reject", fallback: "淘汰"),
            subtitle: TroveL10n.t("quickjump.v.reject.sub", fallback: "待清理的淘汰素材"),
            icon: "xmark.circle", iconTint: .red.opacity(0.85), badgeText: "\(appState.extendedMeta.triageRejectIds.count)",
            searchKey: "淘汰 reject triage"
        ) { $0.setScope(.triageReject) }
        appendItem(
            id: "v.stacks", tab: .views,
            title: TroveL10n.t("quickjump.v.stacks", fallback: "叠放组"),
            subtitle: TroveL10n.t("quickjump.v.stacks.sub", fallback: "查看版本连拍与叠放合集"),
            icon: "square.stack.3d.up", badgeText: "\(appState.extendedMeta.doc.stacks.count)",
            searchKey: "叠放 stack"
        ) { $0.setScope(.stacks) }
        appendItem(
            id: "v.people", tab: .views,
            title: TroveL10n.t("inspector.intelligence.people", fallback: "人物"),
            subtitle: TroveL10n.t("quickjump.v.people.sub", fallback: "按人物浏览与管理人脸"),
            icon: "person.2",
            badgeText: "\(appState.faceEngine.visiblePeopleCount > 0 ? appState.faceEngine.visiblePeopleCount : appState.currentFacets.peopleCounts.count)",
            searchKey: "人物 人脸 people face"
        ) { $0.setScope(.people) }
        appendItem(
            id: "v.mood", tab: .views,
            title: TroveL10n.t("quickjump.v.mood", fallback: "情绪板画布"),
            subtitle: TroveL10n.f("quickjump.v.mood.sub_n", fallback: "自由画板与色调排布（%d 个）", appState.extendedMeta.doc.moodboards.count),
            icon: "rectangle.3.group", badgeText: "⇧⌘M", isShortcutBadge: true,
            searchKey: "情绪板 moodboard"
        ) { $0.setScope(.moodboards) }
        appendItem(
            id: "v.unfiled", tab: .views,
            title: TroveL10n.t("quickjump.v.unfiled", fallback: "未分类素材"),
            subtitle: TroveL10n.t("quickjump.v.unfiled.sub", fallback: "尚未归入任何文件夹"),
            icon: "tray", badgeText: "\(appState.unfiledCount)",
            searchKey: "未分类 unfiled inbox"
        ) { $0.setScope(.unfiled) }
        appendItem(
            id: "v.untagged", tab: .views,
            title: TroveL10n.t("quickjump.v.untagged", fallback: "无标签素材"),
            subtitle: TroveL10n.t("quickjump.v.untagged.sub", fallback: "尚未添加标签"),
            icon: "tag.slash", badgeText: "\(appState.untaggedCount)",
            searchKey: "无标签 untagged"
        ) { $0.setScope(.untagged) }
        if appState.missingCount > 0 {
            appendItem(
                id: "v.missing", tab: .views,
                title: TroveL10n.t("quickjump.v.missing", fallback: "缺失文件"),
                subtitle: TroveL10n.t("quickjump.v.missing.sub", fallback: "原文件缺失检查"),
                icon: "exclamationmark.triangle", iconTint: .orange.opacity(0.9), badgeText: "\(appState.missingCount)",
                searchKey: "缺失 missing"
            ) { $0.setScope(.missing) }
        }
        appendItem(
            id: "v.trash", tab: .views, title: appState.trashScopeTitle,
            subtitle: appState.isInPlaceLibrary
                ? TroveL10n.t("quickjump.v.trash_inplace.sub", fallback: "已从索引隐藏的素材（未动磁盘文件）")
                : TroveL10n.t("quickjump.v.trash.sub", fallback: "已标记删除的素材"),
            icon: appState.isInPlaceLibrary ? "eye.slash" : "trash",
            iconTint: appState.isInPlaceLibrary ? .secondary : .red.opacity(0.85),
            badgeText: "\(appState.deletedCount)",
            searchKey: "废纸篓 已隐藏素材 trash hidden"
        ) { $0.setScope(.trash) }

        // Quick filter presets
        appendItem(
            id: "p.star5", tab: .views,
            title: TroveL10n.t("quickjump.p.star5", fallback: "筛选：5 星素材"),
            subtitle: TroveL10n.t("quickjump.p.star5.sub", fallback: "仅查看 5 星评价素材"),
            icon: "star.fill", iconTint: .orange.opacity(0.85),
            searchKey: "5星 精选 star 5"
        ) { st in
            st.filters.minRating = nil
            st.filters.exactRating = 5
            st.showFilterBar = true
            st.runQueryAndLayout()
        }
        appendItem(
            id: "p.star4", tab: .views,
            title: TroveL10n.t("quickjump.p.star4", fallback: "筛选：4 星及以上"),
            subtitle: TroveL10n.t("quickjump.p.star4.sub", fallback: "4 星及以上评价素材"),
            icon: "star.leadinghalf.filled", iconTint: .orange.opacity(0.85),
            searchKey: "4星 高分 star 4"
        ) { st in
            st.filters.exactRating = nil
            st.filters.minRating = 4
            st.showFilterBar = true
            st.runQueryAndLayout()
        }
        appendItem(
            id: "p.week7", tab: .views,
            title: TroveL10n.t("quickjump.p.week7", fallback: "筛选：近 7 天导入"),
            subtitle: TroveL10n.t("quickjump.p.week7.sub", fallback: "最近一周新入库素材"),
            icon: "calendar",
            searchKey: "最近 7天 本周 recent 7d"
        ) { st in
            st.filters.dateRange = .week7
            st.showFilterBar = true
            st.runQueryAndLayout()
        }
        appendItem(
            id: "p.uhd", tab: .views,
            title: TroveL10n.t("quickjump.p.uhd", fallback: "筛选：4K 及以上"),
            subtitle: TroveL10n.t("quickjump.p.uhd.sub", fallback: "宽 ≥ 3840 或高 ≥ 2160"),
            icon: "4k.tv",
            searchKey: "4k uhd 高清 分辨率"
        ) { st in
            st.filters.resolution = .uhd
            st.showFilterBar = true
            st.runQueryAndLayout()
        }
        appendItem(
            id: "p.land", tab: .views,
            title: TroveL10n.t("quickjump.p.land", fallback: "筛选：横图"),
            subtitle: TroveL10n.t("quickjump.p.land.sub", fallback: "横向比例素材"),
            icon: "rectangle",
            searchKey: "横图 landscape"
        ) { st in
            st.filters.shape = .landscape
            st.showFilterBar = true
            st.runQueryAndLayout()
        }
        appendItem(
            id: "p.port", tab: .views,
            title: TroveL10n.t("quickjump.p.port", fallback: "筛选：竖图"),
            subtitle: TroveL10n.t("quickjump.p.port.sub", fallback: "纵向比例素材"),
            icon: "rectangle.portrait",
            searchKey: "竖图 portrait"
        ) { st in
            st.filters.shape = .portrait
            st.showFilterBar = true
            st.runQueryAndLayout()
        }

        // Smart Folders (⌥⏎ opens in a new independent window)
        let newWinAltBadge = TroveL10n.t("quickjump.badge.new_window", fallback: "⌥⏎ 新窗口")
        for sf in appState.smartFolders {
            appendItem(
                id: "sf.\(sf.id)", tab: .folders, title: sf.name,
                subtitle: TroveL10n.t("quickjump.sub.smart_folder", fallback: "智能文件夹"),
                icon: "sparkles.rectangle.stack", iconTint: .accentColor.opacity(0.85),
                badgeText: sf.count.map { "\($0)" },
                altBadgeText: newWinAltBadge,
                searchKey: "智能文件夹 smart \(sf.name)",
                action: { $0.setScope(.smartFolder(sf.id)) },
                altAction: { st in
                    guard !st.libraryPath.isEmpty else { return }
                    _ = WorkspaceWindowManager.shared.openNewWindow(
                        libraryPath: st.libraryPath,
                        initialScope: .smartFolder(sf.id)
                    )
                }
            )
        }

        // All Folders (excluding locked Private Vault folders & their descendants; ⌥⏎ opens in a new window)
        for f in appState.flatFolders {
            if !hiddenVaultIds.isEmpty && hiddenVaultIds.contains(f.id) { continue }
            let depthSub = f.depth > 0
                ? TroveL10n.f("quickjump.sub.subfolder_lvl", fallback: "第 %d 层子文件夹", f.depth + 1)
                : TroveL10n.t("quickjump.sub.root_folder", fallback: "根文件夹")
            appendItem(
                id: "f.\(f.id)", tab: .folders,
                title: selCount > 0
                    ? TroveL10n.f("quickjump.v095.open_folder", fallback: "打开文件夹：%@", f.name)
                    : f.name,
                subtitle: depthSub,
                icon: "folder.fill", iconTint: .accentColor.opacity(0.85),
                badgeText: "\(f.count)",
                altBadgeText: newWinAltBadge,
                hideInAll: selCount > 0 && !(appState.isInPlaceLibrary && f.isPhysicalFS),
                searchKey: "打开 跳转 文件夹 folder open \(f.name)",
                action: { $0.setScope(.folder(f.id)) },
                altAction: { st in
                    guard !st.libraryPath.isEmpty else { return }
                    _ = WorkspaceWindowManager.shared.openNewWindow(
                        libraryPath: st.libraryPath,
                        initialScope: .folder(f.id)
                    )
                }
            )
        }

        // All 8 User-Facing Asset Domains
        let domainCountMap = Dictionary(uniqueKeysWithValues: appState.domainCounts.map { ($0.domain, $0.count) })
        for dom in AssetDomain.userFacingDomains {
            let cnt = domainCountMap[dom] ?? 0
            appendItem(
                id: "dom.\(dom.wireKey)", tab: .views,
                title: TroveL10n.f("quickjump.dom.title", fallback: "资产域：%@", dom.displayName),
                subtitle: TroveL10n.t("quickjump.dom.sub", fallback: "按多模态资产域浏览"),
                icon: dom.sfSymbol, iconTint: dom.accentColor,
                badgeText: cnt > 0 ? "\(cnt)" : nil,
                searchKey: "资产域 domain \(dom.displayName) \(dom.wireKey)"
            ) { $0.setScope(.domain(dom)) }
        }

        // Format Categories
        for fmt in appState.formatCounts {
            appendItem(
                id: "fmt.\(fmt.key)", tab: .views,
                title: TroveL10n.f("quickjump.fmt.title", fallback: "格式：%@", fmt.label),
                subtitle: TroveL10n.t("quickjump.fmt.sub", fallback: "按媒体类型查看"),
                icon: TroveFormat.sfSymbol(forFormatKey: fmt.key),
                badgeText: "\(fmt.count)",
                searchKey: "格式 format \(fmt.label) \(fmt.key)"
            ) { $0.setScope(.format(fmt.key)) }
        }

        // ALL Tags (full catalog — browse scope; ⌥⏎ opens in a new window)
        for t in appState.tags {
            appendItem(
                id: "t.\(t.name)", tab: .tags,
                title: selCount > 0
                    ? TroveL10n.f("quickjump.v095.browse_tag", fallback: "筛选标签：# %@", t.name)
                    : "# \(t.name)",
                subtitle: TroveL10n.t("quickjump.sub.tag", fallback: "标签"),
                icon: "number",
                badgeText: "\(t.count)",
                altBadgeText: newWinAltBadge,
                hideInAll: selCount > 0,
                searchKey: "筛选 浏览 标签 tag \(t.name)",
                action: { $0.setScope(.tag(t.name)) },
                altAction: { st in
                    guard !st.libraryPath.isEmpty else { return }
                    _ = WorkspaceWindowManager.shared.openNewWindow(
                        libraryPath: st.libraryPath,
                        initialScope: .tag(t.name)
                    )
                }
            )
        }

        // People (filtered against locked Private Vault items)
        let livePeople = appState.faceEngine
            .visiblePeople { appState.isItemHiddenInLockedVault(itemId: $0) }
            .filter { !($0.hidden ?? false) && $0.n > 0 }
        if !livePeople.isEmpty {
            for p in livePeople {
                appendItem(
                    id: "ppl.\(p.id)", tab: .views,
                    title: TroveL10n.f("quickjump.ppl.title", fallback: "人物：%@", p.displayLabel),
                    subtitle: TroveL10n.f("quickjump.ppl.sub_n", fallback: "按人物筛选 (%d 张)", p.n),
                    icon: "person",
                    badgeText: "\(p.n)",
                    searchKey: "人物 person \(p.displayLabel) \(p.name)"
                ) { $0.setScope(.person(p.displayLabel)) }
            }
        } else {
            for p in appState.currentFacets.peopleCounts {
                appendItem(
                    id: "ppl.\(p.key)", tab: .views,
                    title: TroveL10n.f("quickjump.ppl.title", fallback: "人物：%@", p.label),
                    subtitle: TroveL10n.t("quickjump.ppl.sub", fallback: "按人物筛选"),
                    icon: "person",
                    badgeText: "\(p.count)",
                    searchKey: "人物 person \(p.label)"
                ) { $0.setScope(.person(p.key)) }
            }
        }

        // Commands
        appendItem(
            id: "cmd.mcp.settings", tab: .commands,
            title: TroveL10n.t("menu.mcp_settings", fallback: "MCP 与 AI 接入设置…"),
            subtitle: TroveL10n.t("quickjump.cmd.mcp.sub", fallback: "配置 Claude / Cursor / Antigravity / Raycast 一键接入与隐私防火墙"),
            icon: "terminal", iconTint: .orange,
            badgeText: nil,
            searchKey: "mcp agent claude cursor antigravity raycast ai 隐私 防火墙 设置"
        ) { $0.openSettings(tab: .mcp) }
        appendItem(
            id: "cmd.ingest.settings", tab: .commands,
            title: TroveL10n.t("menu.ingest_and_mcp", fallback: "采集与监控设置…"),
            subtitle: TroveL10n.t("quickjump.cmd.ingest.sub", fallback: "管理浏览器扩展 127.0.0.1 采集服务与自动监控文件夹"),
            icon: "tray.and.arrow.down", iconTint: .teal,
            badgeText: nil,
            searchKey: "采集 监控 ingest watch 浏览器扩展 extension 端口 设置"
        ) { $0.openSettings(tab: .ingest) }
        appendItem(
            id: "cmd.icloud.settings", tab: .commands,
            title: TroveL10n.t("icloud.action.sync_settings", fallback: "iCloud 与同步设置…"),
            subtitle: TroveL10n.t("quickjump.cmd.icloud.sub", fallback: "查看 iCloud 状态、优化储存空间与活动诊断日志"),
            icon: "icloud", iconTint: .accentColor,
            badgeText: appState.isFileProviderCloudLibrary || appState.isICloudLibrary
                ? (appState.cloudSyncState == .idleSynced ? appState.cloudProviderName : appState.cloudSyncState.compactBadgeLabel)
                : nil,
            searchKey: "icloud 同步 云同步 sync cloud dropbox onedrive google drive 状态 设置"
        ) { $0.openSettings(tab: .sync) }
        if appState.cloudOnlyCount > 0 || appState.supportsCloudHydration {
            appendItem(
                id: "cmd.icloud.cloudonly", tab: .views,
                title: TroveL10n.t("quickjump.v.cloudonly", fallback: "仅云端素材（未下载）"),
                subtitle: TroveL10n.t("quickjump.v.cloudonly.sub", fallback: "查看位于 iCloud 尚未下载到本地的占位素材"),
                icon: "icloud.and.arrow.down", iconTint: .accentColor,
                badgeText: "\(appState.cloudOnlyCount)",
                searchKey: "仅云端 未下载 icloud dataless cloud only 占位"
            ) { $0.setScope(.cloudOnly) }
        }
        if appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty {
            appendItem(
                id: "cmd.icloud.conflict", tab: .commands,
                title: TroveL10n.t("icloud.action.resolve_conflict", fallback: "检视并解决冲突…"),
                subtitle: TroveL10n.t("quickjump.cmd.conflict.sub", fallback: "对比主库、冲突副本与 NSFileVersion 并安全合并或归档"),
                icon: "exclamationmark.triangle.fill", iconTint: .red,
                searchKey: "同步冲突 conflict 冲突 恢复 合并 icloud"
            ) { $0.openBatchSheet(.syncConflict) }
        }
        if appState.libHandle != nil && appState.libraryKind == .troveManaged && !appState.hasSyncConflict && appState.cloudConflictVersions.isEmpty {
            appendItem(
                id: "cmd.icloud.move", tab: .commands,
                title: appState.isFileProviderCloudLibrary
                    ? TroveL10n.t("icloud.action.move_to_local", fallback: "移回本地磁盘…")
                    : TroveL10n.t("icloud.action.move_to_icloud", fallback: "移至 iCloud Drive…"),
                subtitle: TroveL10n.t("quickjump.cmd.cloudmove.sub", fallback: "引导式原子迁移 .trovelib，保留缩略图与 AI 索引"),
                icon: appState.isFileProviderCloudLibrary ? "internaldrive" : "icloud.and.arrow.up",
                iconTint: .accentColor,
                searchKey: "移至 icloud 移回本地 迁移 move cloud local dropbox onedrive"
            ) { $0.openBatchSheet(.cloudMove) }
        }
        appendItem(
            id: "cmd.aistudio", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.aistudio", fallback: "智能中心"),
            subtitle: TroveL10n.t("quickjump.cmd.aistudio.sub", fallback: "管理本地模型、索引状态与存储空间"),
            icon: "sparkles", iconTint: .accentColor, badgeText: "⌥⌘A", isShortcutBadge: true,
            searchKey: "智能中心 智能 ai 模型 语义 人脸 ocr studio"
        ) { $0.openAIStudio(tab: .overview) }
        appendItem(
            id: "cmd.semmode", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.semmode", fallback: "语义搜图"),
            subtitle: TroveL10n.t("quickjump.cmd.semmode.sub", fallback: "按画面内容、风格与场景搜索"),
            icon: "sparkle.magnifyingglass", iconTint: .accentColor, badgeText: "⇧⌘S", isShortcutBadge: true,
            searchKey: "语义搜图 语义检索 semantic search ai"
        ) { $0.toggleSearchMode() }
        appendItem(
            id: "cmd.sembuild", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.sembuild", fallback: "更新语义索引"),
            subtitle: TroveL10n.t("quickjump.cmd.sembuild.sub", fallback: "建立或增量更新画面语义搜图索引"),
            icon: "sparkle.magnifyingglass",
            searchKey: "更新语义索引 wemm siglip 语义索引 build semantic index"
        ) { st in st.semanticEngine.buildIndex(appState: st, packId: st.aiModels.activeSemanticPackId) }
        appendItem(
            id: "cmd.facescan", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.facescan", fallback: "扫描人物"),
            subtitle: TroveL10n.t("quickjump.cmd.facescan.sub", fallback: "自动识别素材中的人物并聚类分组"),
            icon: "person.2",
            searchKey: "扫描人物 人脸 扫描 聚类 face scan cluster people"
        ) { st in st.faceEngine.scanLibrary(appState: st) }
        for mode in WallLayoutMode.allCases {
            appendItem(
                id: "cmd.lay.\(mode.rawValue)", tab: .commands,
                title: TroveL10n.f("quickjump.cmd.layout", fallback: "切换布局：%@", mode.label),
                subtitle: TroveL10n.t("quickjump.cmd.layout.sub", fallback: "视图模式"),
                icon: mode.sfSymbol, badgeText: "⌘\(mode.rawValue + 1)", isShortcutBadge: true,
                searchKey: "布局 layout \(mode.label)"
            ) { $0.setLayoutMode(mode) }
        }
        for lens in WorkspaceLens.selectableCases {
            appendItem(
                id: "cmd.lens.\(lens.rawValue)", tab: .commands,
                title: TroveL10n.f("quickjump.cmd.lens", fallback: "切换视角：%@", lens.displayName),
                subtitle: TroveL10n.t("quickjump.cmd.lens.sub", fallback: "工作台专业视角"),
                icon: lens.sfSymbol,
                iconTint: appState.lensState.resolvedLens == lens ? .accentColor : .secondary,
                searchKey: "视角 工作台 lens \(lens.displayName) \(lens.rawValue)"
            ) { $0.setWorkspaceLens(lens) }
        }
        appendItem(
            id: "cmd.viewopt", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.viewopt", fallback: "显示选项…"),
            subtitle: TroveL10n.t("quickjump.cmd.viewopt.sub", fallback: "调整卡片间距、圆角、显示信息与分组"),
            icon: "slider.horizontal.3", badgeText: "⌘J", isShortcutBadge: true,
            searchKey: "视图选项 显示选项 间距 圆角 分组 view options"
        ) { $0.showViewOptions.toggle() }
        appendItem(
            id: "cmd.terrain_scrollbar", tab: .commands,
            title: appState.displayOptions.showTerrainScrollbar
                ? TroveL10n.t("terrain.scrollbar.menu_hide", fallback: "隐藏宏观地形滚动条")
                : TroveL10n.t("terrain.scrollbar.menu_show", fallback: "显示宏观地形滚动条"),
            subtitle: TroveL10n.t("terrain.scrollbar.quickjump_sub", fallback: "大库右侧流体导航轨，支持悬停预览与快速定位"),
            icon: "sidebar.right",
            searchKey: "宏观地形滚动条 地形 滚动条 导航轨 缩略轨 terrain scrollbar minimap rail"
        ) { st in
            var next = st.displayOptions
            next.showTerrainScrollbar.toggle()
            st.updateDisplayOptions(next, relayout: false)
        }
        appendItem(
            id: "cmd.shelf", tab: .commands,
            title: appState.showShelf
                ? TroveL10n.t("quickjump.cmd.shelf_hide", fallback: "隐藏暂存架")
                : TroveL10n.t("quickjump.cmd.shelf_show", fallback: "打开暂存架"),
            subtitle: TroveL10n.t("quickjump.cmd.shelf.sub", fallback: "跨视图中转收集箱"),
            icon: "tray.full", badgeText: "B", isShortcutBadge: true,
            searchKey: "暂存架 shelf"
        ) { $0.showShelf.toggle() }
        appendItem(
            id: "cmd.export", tab: .commands,
            title: TroveL10n.t("menu.export_assets", fallback: "导出所选素材…"),
            subtitle: TroveL10n.t("quickjump.cmd.export.sub", fallback: "原图导出或转码缩放为 JPEG/PNG/WebP/HEIC"),
            icon: "square.and.arrow.up", iconTint: .accentColor, badgeText: "⇧⌘E", isShortcutBadge: true,
            searchKey: "导出 转码 缩放 export jpeg png webp heic"
        ) { st in
            if st.selectedItemIndices.isEmpty && !st.shelfItemIds.isEmpty {
                st.openExportSheet(itemIds: st.shelfItemIds)
            } else {
                st.openExportSheet()
            }
        }
        appendItem(
            id: "cmd.dup", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.dup", fallback: "查找重复与相似素材…"),
            subtitle: TroveL10n.t("quickjump.cmd.dup.sub", fallback: "精确 SHA-1 查重与 dHash 视觉相似查重合并"),
            icon: "doc.on.doc", iconTint: .accentColor, badgeText: "⇧⌘D", isShortcutBadge: true,
            searchKey: "重复 相似 查重 合并 duplicates phash dhash sha1"
        ) { $0.openBatchSheet(.duplicates) }
        appendItem(
            id: "cmd.tagmgr", tab: .commands,
            title: TroveL10n.t("menu.tag_workbench", fallback: "标签管理…"),
            subtitle: TroveL10n.t("quickjump.cmd.tagmgr.sub", fallback: "标签总览、标签组、本体层级树与孤立清理"),
            icon: "tag.fill", iconTint: .accentColor, badgeText: "⇧⌘T", isShortcutBadge: true,
            searchKey: "标签 标签组 合并 重命名 删除 本体 层级 tag manager group ontology"
        ) { $0.openBatchSheet(.tagManager) }
        if !appState.selectedItemIndices.isEmpty && appState.isWritable {
            appendItem(
                id: "cmd.batchrename", tab: .commands,
                title: TroveL10n.t("quickjump.cmd.rename", fallback: "批量重命名选中素材…"),
                subtitle: TroveL10n.f("quickjump.cmd.rename.sub", fallback: "前后缀、正则替换与序号模板（已选 %d 项）", appState.selectedItemIndices.count),
                icon: "pencil.and.list.clipboard", badgeText: "⇧⌘B", isShortcutBadge: true,
                searchKey: "批量 重命名 编号 模板 正则 batch rename"
            ) { $0.openBatchSheet(.batchRename) }
        }
        if appState.isWritable {
            appendItem(
                id: "cmd.newsmart", tab: .commands,
                title: TroveL10n.t("quickjump.cmd.newsmart", fallback: "新建智能文件夹…"),
                subtitle: TroveL10n.t("quickjump.cmd.newsmart.sub", fallback: "自定义多条件动态筛选规则"),
                icon: "sparkles.rectangle.stack",
                searchKey: "新建 智能文件夹 条件 smart folder"
            ) { $0.openBatchSheet(.smartFolderEditor(editingId: nil)) }
        }
        appendItem(
            id: "cmd.maint", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.maint", fallback: "库快照与缺失文件修复…"),
            subtitle: TroveL10n.t("quickjump.cmd.maint.sub", fallback: "创建一致性 SQLite 快照或自动重定位缺失文件"),
            icon: "wrench.and.screwdriver",
            searchKey: "快照 备份 缺失 重定位 维护 snapshot relink missing maintenance"
        ) { $0.openBatchSheet(.maintenance) }
        if !appState.isInPlaceLibrary && appState.isWritable && appState.deletedCount > 0 {
            appendItem(
                id: "cmd.emptytrash", tab: .commands,
                title: TroveL10n.t("term.empty_trash", fallback: "清空废纸篓…"),
                subtitle: TroveL10n.f("quickjump.cmd.emptytrash.sub", fallback: "清空废纸篓中的 %d 项素材", appState.deletedCount),
                icon: "trash.slash", iconTint: .red,
                searchKey: "清空 废纸篓 清理 empty trash"
            ) { st in
                TroveBatchConfirm.confirmAndEmptyTrash(appState: st)
            }
        }
        appendItem(
            id: "cmd.ont", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.ont", fallback: "标签关系与管理…"),
            subtitle: TroveL10n.t("quickjump.cmd.ont.sub", fallback: "同义词、上下级关系与影子标签"),
            icon: "point.3.connected.trianglepath.dotted",
            searchKey: "标签 本体 关系 ontology synonym parent"
        ) { $0.showTagOntologySheet = true }
        appendItem(
            id: "cmd.rules", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.rules", fallback: "手动规则集与互斥组…"),
            subtitle: TroveL10n.t("quickjump.cmd.rules.sub", fallback: "配置手动规则集（点按立即应用）与互斥文件夹组"),
            icon: "wand.and.stars", badgeText: "⇧⌘A", isShortcutBadge: true,
            searchKey: "规则 自动 手动 互斥 smart rules"
        ) { $0.showSmartRulesSheet = true }
        if appState.vision.isIndexingOCR {
            appendItem(
                id: "cmd.ocr", tab: .commands,
                title: TroveL10n.t("quickjump.cmd.ocr_pause", fallback: "暂停图片文字识别 (OCR)"),
                subtitle: TroveL10n.t("quickjump.cmd.ocr_pause.sub", fallback: "暂停当前 OCR 扫描并保留已识别文字"),
                icon: "text.viewfinder", iconTint: .orange,
                searchKey: "暂停 取消 图片文字识别 图内文字 ocr 文字识别 cancel"
            ) { st in st.vision.cancelOCR() }
        } else {
            appendItem(
                id: "cmd.ocr", tab: .commands,
                title: TroveL10n.t("quickjump.cmd.ocr", fallback: "图片文字识别 (OCR)"),
                subtitle: TroveL10n.t("quickjump.cmd.ocr.sub", fallback: "全库识别图片中的多语言文字以支持全局搜索"),
                icon: "text.viewfinder",
                searchKey: "图片文字识别 图内文字 ocr 文字识别 index"
            ) { st in st.vision.runOCR(appState: st, allLibrary: true) }
        }
        if appState.vision.isIndexingVision {
            appendItem(
                id: "cmd.vis", tab: .commands,
                title: TroveL10n.t("quickjump.cmd.vis_pause", fallback: "暂停构建视觉特征索引"),
                subtitle: TroveL10n.t("quickjump.cmd.vis_pause.sub", fallback: "暂停当前视觉特征构建并保存已完成进度"),
                icon: "eye", iconTint: .orange,
                searchKey: "暂停 取消 视觉特征 featureprint knn cancel"
            ) { st in st.vision.cancelFeaturePrints() }
        } else {
            appendItem(
                id: "cmd.vis", tab: .commands,
                title: TroveL10n.t("quickjump.cmd.vis", fallback: "构建全库视觉特征索引"),
                subtitle: TroveL10n.t("quickjump.cmd.vis.sub", fallback: "全库构建离线视觉相似特征，未装语义模型时作兜底"),
                icon: "eye",
                searchKey: "视觉特征 featureprint knn index 全库"
            ) { st in st.vision.indexFeaturePrints(appState: st, allLibrary: true) }
        }
        appendItem(
            id: "cmd.filter", tab: .commands,
            title: appState.showFilterBar
                ? TroveL10n.t("quickjump.cmd.filter_hide", fallback: "隐藏筛选栏")
                : TroveL10n.t("quickjump.cmd.filter_show", fallback: "显示筛选栏"),
            subtitle: TroveL10n.t("quickjump.cmd.filter.sub", fallback: "顶部动态筛选条"),
            icon: "line.3.horizontal.decrease.circle", badgeText: "⇧⌘F", isShortcutBadge: true,
            searchKey: "筛选栏 filter"
        ) { $0.showFilterBar.toggle() }
        appendItem(
            id: "cmd.insp", tab: .commands,
            title: appState.showInspector
                ? TroveL10n.t("quickjump.cmd.insp_hide", fallback: "隐藏检查器")
                : TroveL10n.t("quickjump.cmd.insp_show", fallback: "显示检查器"),
            subtitle: TroveL10n.t("quickjump.cmd.insp.sub", fallback: "右侧属性面板"),
            icon: "sidebar.trailing", badgeText: "⌥⌘I", isShortcutBadge: true,
            searchKey: "检查器 inspector"
        ) { $0.toggleInspector() }
        appendItem(
            id: "cmd.manage_libraries", tab: .commands,
            title: TroveL10n.t("menu.manage_libraries", fallback: "管理资源库…"),
            subtitle: TroveL10n.t("sidebar.lib.switcher_help", fallback: "管理或切换资源库 (⌘L)"),
            icon: "books.vertical", iconTint: .accentColor, badgeText: "⌘L", isShortcutBadge: true,
            searchKey: "管理 切换 置顶 资源库 libraries manager switch pin"
        ) { $0.openLibraryManager() }
        appendItem(
            id: "cmd.open", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.open", fallback: "打开其他资源库…"),
            subtitle: TroveL10n.t("quickjump.cmd.open.sub", fallback: "切换或载入资源库"),
            icon: "folder.badge.plus", badgeText: "⌘O", isShortcutBadge: true,
            searchKey: "打开 open library"
        ) { $0.openLibraryPanel() }
        appendItem(
            id: "cmd.settings", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.settings", fallback: "打开设置…"),
            subtitle: TroveL10n.t("quickjump.cmd.settings.sub", fallback: "外观、语言、画布浏览、本地智能与同步偏好"),
            icon: "gearshape", badgeText: "⌘,", isShortcutBadge: true,
            searchKey: "设置 偏好 settings preferences config"
        ) { $0.openSettings(tab: .general) }
        appendItem(
            id: "cmd.new_window", tab: .commands,
            title: TroveL10n.t("menu.new_window", fallback: "新建独立窗口"),
            subtitle: TroveL10n.t("quickjump.cmd.new_window.sub", fallback: "在独立窗口中并排浏览当前或其他资源库"),
            icon: "macwindow.badge.plus", badgeText: "⇧⌘N", isShortcutBadge: true,
            searchKey: "新建 窗口 独立多窗 new window multi"
        ) { st in
            let seed = st.libraryPath.isEmpty ? nil : st.libraryPath
            _ = WorkspaceWindowManager.shared.openNewWindow(libraryPath: seed)
        }
        appendItem(
            id: "cmd.boss_key", tab: .commands,
            title: TroveL10n.t("menu.privacy_shield", fallback: "一键隐身遮罩"),
            subtitle: TroveL10n.t("quickjump.cmd.boss_key.sub", fallback: "老板键：立即模糊整窗并静音音视频播放"),
            icon: "lock.shield", iconTint: .orange, badgeText: "⌘⇧H", isShortcutBadge: true,
            searchKey: "老板键 隐身 遮罩 隐私 boss key privacy shield hide"
        ) { _ in
            PrivacyVaultController.shared.togglePrivacyShield()
        }
        appendItem(
            id: "cmd.reload", tab: .commands,
            title: appState.isInPlaceLibrary
                ? TroveL10n.t("menu.rescan_inplace", fallback: "立即扫描对账")
                : TroveL10n.t("quickjump.cmd.reload", fallback: "刷新索引"),
            subtitle: appState.isInPlaceLibrary
                ? TroveL10n.t("quickjump.cmd.rescan_inplace.sub", fallback: "重新扫描磁盘目录并与原位索引对账")
                : TroveL10n.t("quickjump.cmd.reload.sub", fallback: "重新扫描同步外部修改"),
            icon: "arrow.clockwise", badgeText: "⇧⌘R", isShortcutBadge: true,
            searchKey: "刷新 扫描 对账 reload refresh rescan"
        ) { st in
            if st.isInPlaceLibrary {
                st.triggerInPlaceRescan()
            } else {
                st.reloadLibrary()
            }
        }
        if appState.canUndo && appState.isWritable {
            appendItem(
                id: "cmd.undo", tab: .commands,
                title: appState.undoMenuTitle,
                subtitle: TroveL10n.t("quickjump.cmd.undo.sub", fallback: "恢复到上一次编辑前的状态"),
                icon: "arrow.uturn.backward", badgeText: "⌘Z", isShortcutBadge: true,
                searchKey: "撤销 undo"
            ) { $0.undoLast() }
        }
        if appState.supportsRedo && appState.canRedo && appState.isWritable {
            appendItem(
                id: "cmd.redo", tab: .commands,
                title: appState.redoMenuTitle,
                subtitle: TroveL10n.t("quickjump.cmd.redo.sub", fallback: "恢复已撤销的编辑操作"),
                icon: "arrow.uturn.forward", badgeText: "⇧⌘Z", isShortcutBadge: true,
                searchKey: "重做 redo"
            ) { $0.redoLast() }
        }
        // Recent Libraries instant switch
        for recent in appState.recentLibraries where recent.path != appState.libraryPath {
            let kindBadge = recent.isApplePhotos
                ? TroveL10n.t("libmgr.badge.apple_photos", fallback: "Apple 照片")
                : recent.resolvedKind.badgeLabel
            let targetPath = recent.path
            let displayPath = recent.isApplePhotos
                ? TroveL10n.t("libmgr.path.apple_photos", fallback: "系统照片图库")
                : targetPath
            appendItem(
                id: "lib.\(targetPath)", tab: .commands,
                title: TroveL10n.f("quickjump.cmd.switch_lib", fallback: "切换资源库：%@", recent.name),
                subtitle: "\(kindBadge) · \(displayPath)",
                icon: recent.isApplePhotos ? "photo.on.rectangle.angled" : recent.resolvedKind.sfSymbol,
                iconTint: recent.isApplePhotos ? .pink : .accentColor,
                badgeText: kindBadge,
                isShortcutBadge: true,
                searchKey: "切换 资源库 最近 library switch recent \(recent.name) \(kindBadge)"
            ) { st in
                st.openLibrary(path: targetPath)
            }
        }
        appendItem(
            id: "cmd.shortcuts", tab: .commands,
            title: TroveL10n.t("quickjump.v095.cmd.shortcuts", fallback: "快捷键指南…"),
            subtitle: TroveL10n.t("quickjump.v095.cmd.shortcuts_sub", fallback: "按当前焦点工作台动态置顶专业快捷键"),
            icon: "keyboard", iconTint: .accentColor,
            badgeText: "⌘/", isShortcutBadge: true,
            searchKey: "快捷键 指南 热键 shortcuts cheatsheet keyboard help"
        ) { $0.showShortcutCheatSheet = true }

        let followActive = WorkspaceWindowManager.shared.detachedStageFollowsSelection
        appendItem(
            id: "cmd.detached_follow", tab: .commands,
            title: followActive
                ? TroveL10n.t("quickjump.v095.cmd.follow_off", fallback: "关闭副屏跟随主墙选区")
                : TroveL10n.t("quickjump.v095.cmd.follow_on", fallback: "开启副屏跟随主墙选区"),
            subtitle: TroveL10n.t("quickjump.v095.cmd.follow_sub", fallback: "主墙切换选中素材时自动推送至副屏灯箱呈现"),
            icon: followActive ? "link.circle.fill" : "link.circle",
            iconTint: followActive ? .accentColor : .secondary,
            searchKey: "副屏 跟随 锁链 双屏 导演 follow selection secondary display"
        ) { _ in
            WorkspaceWindowManager.shared.toggleDetachedStageFollowSelection()
        }

        appendItem(
            id: "cmd.dsl_assist", tab: .commands,
            title: TroveL10n.t("quickjump.v095.cmd.dsl_assist", fallback: "打开搜索语法引导卡"),
            subtitle: TroveL10n.t("quickjump.v095.cmd.dsl_assist_sub", fallback: "实时补全 VLM、画质评分、C2PA、血缘与相对日期查询"),
            icon: "text.magnifyingglass", iconTint: .accentColor,
            badgeText: "⌘F", isShortcutBadge: true,
            searchKey: "搜索 语法 补全 dsl query assist guide"
        ) { st in
            if st.isSemanticInputActive { st.exitSemanticSearch() }
            st.showDSLAssistPopover = true
        }

        for mode in AppearanceMode.allCases {
            appendItem(
                id: "cmd.app.\(mode.rawValue)", tab: .commands,
                title: TroveL10n.f("quickjump.cmd.appearance", fallback: "外观：%@", mode.label),
                subtitle: TroveL10n.t("quickjump.cmd.appearance.sub", fallback: "切换浅色或深色外观"),
                icon: "circle.lefthalf.filled",
                searchKey: "外观 theme dark light \(mode.label)"
            ) { $0.appearanceMode = mode }
        }

        return items
    }

    private func synthesizeDynamicTagBatchActions(rawQuery: String) -> [QuickJumpItem] {
        let itemID = quickItemID
        let selCount = actionCount
        guard selCount > 0 else { return [] }
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isTagSyntax = trimmed.hasPrefix("#") || appState.quickJumpLaunchMode == .quickTag
        guard isTagSyntax else { return [] }

        var body = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return [] }

        let preferRemove = body.hasPrefix("-")
        if preferRemove {
            body = String(body.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !body.isEmpty else { return [] }

        let parsedTags = TroveFormat.parseTags(body)
        let tagList = parsedTags.isEmpty ? [body] : parsedTags
        let tagDisplay = tagList.map { "#\($0)" }.joined(separator: " ")

        let addAction: (AppState) -> Void = { st in
            st.appendTags(tagList, toItemIds: itemID.map { [$0] } ?? st.selectedItemIds())
        }
        let removeAction: (AppState) -> Void = { st in
            st.removeTags(tagList, fromItemIds: itemID.map { [$0] } ?? st.selectedItemIds())
        }

        if preferRemove {
            return [
                QuickJumpItem(
                    id: "dynamic.tag.rm.\(tagDisplay)",
                    tab: .tags,
                    title: TroveL10n.f("quickjump.v095.dyn.tag_remove", fallback: "移除标签 %@（%d 项）", tagDisplay, selCount),
                    subtitle: TroveL10n.t("quickjump.v095.dyn.tag_remove_sub", fallback: "从所选素材批量移除 · ⌥⏎ 改为添加"),
                    icon: "tag.slash.fill",
                    iconTint: .red,
                    badgeText: TroveL10n.t("quickjump.v095.badge.remove_tag", fallback: "⏎ 移除"),
                    isShortcutBadge: true,
                    altBadgeText: TroveL10n.t("quickjump.v095.badge.add_tag_opt", fallback: "⌥⏎ 添加"),
                    priorityBoost: 24,
                    searchKeyLower: body.lowercased(),
                    action: removeAction,
                    altAction: addAction
                ),
            ]
        }

        return [
            QuickJumpItem(
                id: "dynamic.tag.add.\(tagDisplay)",
                tab: .tags,
                title: TroveL10n.f("quickjump.v095.dyn.tag_add", fallback: "添加标签 %@（%d 项）", tagDisplay, selCount),
                subtitle: TroveL10n.t("quickjump.v095.dyn.tag_add_sub", fallback: "为所选素材批量添加（支持逗号分隔多标签）· ⌥⏎ 移除"),
                icon: "plus.circle.fill",
                iconTint: .accentColor,
                badgeText: TroveL10n.t("quickjump.v095.badge.add_tag", fallback: "⏎ 添加"),
                isShortcutBadge: true,
                altBadgeText: TroveL10n.t("quickjump.v095.badge.remove_tag", fallback: "⌥⏎ 移除"),
                priorityBoost: 24,
                searchKeyLower: body.lowercased(),
                action: addAction,
                altAction: removeAction
            ),
        ]
    }

    private func computeFilteredItems() -> CatalogMatches {
        let rawQ = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        let q = rawQ.lowercased()
        guard activeTab != .assets else { return CatalogMatches() }
        let launchMode = appState.quickJumpLaunchMode
        let dynamicTagItems = synthesizeDynamicTagBatchActions(rawQuery: rawQ)
        let isHashTagSearch = hasActiveSelection && rawQ.hasPrefix("#")
        let effectiveQueryForMatching: String = {
            if isHashTagSearch {
                var stripped = String(q.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
                if stripped.hasPrefix("-") { stripped = String(stripped.dropFirst()) }
                return stripped
            }
            if launchMode == .quickTag && q.hasPrefix("-") {
                return String(q.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return q
        }()

        func inScope(_ item: QuickJumpItem) -> Bool {
            if isHashTagSearch || (launchMode == .quickTag && activeTab == .tags) {
                return item.id.hasPrefix("sel.t.")
            }
            if launchMode == .quickFileFolder && activeTab == .folders { return item.id.hasPrefix("sel.f.") }
            if activeTab == .all { return !item.hideInAll }
            if activeTab == .selection {
                return item.tab == .selection || item.id.hasPrefix("sel.") || item.id.hasPrefix("mb.")
            }
            return item.tab == activeTab
        }

        let terms = effectiveQueryForMatching.split(separator: " ").map { (text: String($0), letters: Array($0)) }

        /// Fast O(n) subsequence & word-boundary acronym fuzzy match (e.g. "bs" -> "Brand System", "rf" -> "Reveal in Finder").
        func fuzzyScore(term: (text: String, letters: [Character]), in haystack: String) -> Int? {
            if haystack.contains(term.text) {
                return 2
            }
            let needle = term.letters
            guard needle.count >= 2 else { return nil }
            var ni = 0
            var boundaryHits = 0
            var prevWasSep = true
            for ch in haystack {
                let isSep = ch == " " || ch == "/" || ch == "-" || ch == "_" || ch == "." || ch == ":"
                if ch == needle[ni] {
                    if prevWasSep { boundaryHits += 1 }
                    ni += 1
                    if ni == needle.count {
                        return boundaryHits >= max(2, needle.count - 1) ? 1 : 0
                    }
                }
                prevWasSep = isSep
            }
            return nil
        }

        func matchStrength(_ item: QuickJumpItem, minTermFuzzy: Int) -> Int {
            let rawTitle = item.title.lowercased()
            let cleanTitle = rawTitle.hasPrefix("# ") ? String(rawTitle.dropFirst(2)) : rawTitle
            if cleanTitle == effectiveQueryForMatching || rawTitle == effectiveQueryForMatching { return 5 }
            if cleanTitle.hasPrefix(effectiveQueryForMatching) || rawTitle.hasPrefix(effectiveQueryForMatching) { return 4 }
            if item.searchKeyLower.split(separator: " ").contains(where: { $0.hasPrefix(effectiveQueryForMatching) }) {
                return 3
            }
            if minTermFuzzy >= 2 { return 2 }
            if minTermFuzzy == 1 { return 1 }
            return 0
        }

        // Rank indices instead of copying the full command catalog with all its captured actions.
        let recent = Dictionary(uniqueKeysWithValues: appState.quickJumpRecentOrder.enumerated().map { ($0.element, 1000 - $0.offset) })
        let usage = appState.quickJumpUseCounts
        let limit = effectiveQueryForMatching.isEmpty ? 60 : 80
        var best: [(strength: Int, boost: Int, recency: Int, uses: Int, order: Int)] = []
        best.reserveCapacity(limit + 1)
        candidates: for (index, item) in catalog.enumerated() where inScope(item) {
            var minFuzzy = 2
            for term in terms {
                guard let score = fuzzyScore(term: term, in: item.searchKeyLower) else { continue candidates }
                minFuzzy = min(minFuzzy, score)
            }
            let strength = terms.isEmpty ? 0 : matchStrength(item, minTermFuzzy: minFuzzy)
            let rank = (strength, item.priorityBoost, recent[item.id] ?? 0, usage[item.id] ?? 0, -index)
            if best.count == limit && rank <= best[limit - 1] { continue }
            let position = best.firstIndex { rank > $0 } ?? best.count
            best.insert(rank, at: position)
            if best.count > limit { best.removeLast() }
        }

        // Group only the empty palette. First occurrence orders sections and rank orders their rows.
        if rawQ.isEmpty && (activeTab == .all || activeTab == .views) {
            var sections: [(group: QuickJumpGroup, indices: [Int])] = []
            for match in best {
                let index = -match.order
                let group = match.boost == 0 && match.recency > 0 ? QuickJumpGroup.recent : catalog[index].group
                if let section = sections.firstIndex(where: { $0.group == group }) {
                    sections[section].indices.append(index)
                } else {
                    sections.append((group, [index]))
                }
            }
            var result = CatalogMatches()
            for (group, indices) in sections {
                result.headings[result.items.count] = group.title
                for index in indices { result.items.append(catalog[index]) }
            }
            return result
        }

        let matched = dynamicTagItems + best.map { catalog[-$0.order] }
        let strongCount = best.prefix(while: { $0.strength > 0 }).count
        let insertion = min(matched.count, max(strongCount + dynamicTagItems.count, 3))
        var result = CatalogMatches(items: Array(matched.prefix(80)), assetIndex: min(80, insertion))
        if effectiveQueryForMatching.isEmpty { return result }
        if launchMode == .quickFileFolder, activeTab == .folders, result.items.isEmpty,
           hasActiveSelection, appState.isWritable {
            result.items = [QuickJumpItem(
                id: "dynamic.folder.create", tab: .folders, group: .filing,
                title: TroveL10n.f("quickjump.create_file", fallback: "新建「%@」并归档所选", rawQ),
                subtitle: TroveL10n.t("quickjump.create_file_hint", fallback: "在顶层创建，保留已有归属。建夹和归档可分步撤销。"),
                icon: "folder.badge.plus", iconTint: .accentColor,
                badgeText: "⏎", isShortcutBadge: true, searchKeyLower: q
            ) { [itemID = quickItemID] st in
                st.createFolder(name: rawQ, parentID: nil, filing: itemID.map { [$0] } ?? st.selectedItemIds())
            }]
        }
        if launchMode == .standard && !isHashTagSearch && (activeTab == .all || activeTab == .commands) {
            result.semanticAction = QuickJumpItem(
                id: "dynamic.semantic.\(rawQ)",
                tab: .commands,
                title: TroveL10n.f("quickjump.sem.query", fallback: "语义搜图「%@」", rawQ),
                subtitle: TroveL10n.t("quickjump.cmd.semmode.sub", fallback: "按画面内容、风格与场景搜索"),
                icon: "sparkle.magnifyingglass",
                iconTint: .accentColor,
                badgeText: TroveL10n.t("search.semantic_badge", fallback: "语义"),
                isShortcutBadge: true,
                searchKeyLower: q
            ) { st in
                st.triggerSemanticSearch(query: rawQ)
            }
        }
        return result
    }
}

private struct QuickJumpResultRow: View, Equatable {
    let itemId: String
    let heading: String?
    let title: String
    let subtitle: String
    let icon: String
    let iconTint: Color
    let thumbnailPath: String?
    let badgeText: String?
    let altBadgeText: String?
    let isShortcutBadge: Bool
    let isSelected: Bool
    let onSelect: () -> Void
    let onHoverSelect: () -> Void

    static func == (lhs: QuickJumpResultRow, rhs: QuickJumpResultRow) -> Bool {
        lhs.itemId == rhs.itemId
            && lhs.heading == rhs.heading
            && lhs.title == rhs.title
            && lhs.subtitle == rhs.subtitle
            && lhs.icon == rhs.icon
            && lhs.iconTint == rhs.iconTint
            && lhs.thumbnailPath == rhs.thumbnailPath
            && lhs.badgeText == rhs.badgeText
            && lhs.altBadgeText == rhs.altBadgeText
            && lhs.isShortcutBadge == rhs.isShortcutBadge
            && lhs.isSelected == rhs.isSelected
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let heading {
                Text(heading)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 12)
                    .padding(.top, 6)
                    .accessibilityAddTraits(.isHeader)
            }
            resultButton
        }
    }

    private var resultButton: some View {
        Button(action: onSelect) {
            HStack(spacing: 11) {
                if let thumbnailPath {
                    AsyncItemThumbnailView(itemId: itemId, path: thumbnailPath, maxPixel: 56, placeholderIcon: icon)
                        .accessibilityHidden(true)
                        .frame(width: 24, height: 24)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.5)
                        )
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: .regular))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(isSelected ? Color.accentColor : iconTint)
                        .frame(width: 24, height: 22)
                }

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if let altBadge = altBadgeText, isSelected {
                    Text(altBadge)
                        .font(.caption2.monospaced())
                        .foregroundStyle(Color.accentColor.opacity(0.88))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Color.accentColor.opacity(0.11),
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                        )
                }

                if let badge = badgeText {
                    if isShortcutBadge {
                        Text(badge)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                TroveGlassTokens.recessedWellFill,
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                            )
                    } else {
                        Text(badge)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                Image(systemName: "return")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                    .opacity(isSelected ? 1 : 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, subtitle.isEmpty ? 4 : 7)
            .background(
                isSelected ? TroveGlassTokens.rowSelectedFill : Color.clear,
                in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering in
            if hovering {
                onHoverSelect()
            }
        }
    }
}
