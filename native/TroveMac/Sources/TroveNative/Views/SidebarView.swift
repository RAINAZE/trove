import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SidebarDestination: Hashable {
    enum Source: Hashable { case main, pinned, tagGroup(String) }
    let scope: SidebarScope
    var source: Source = .main
}

private struct SidebarDestinations: PreferenceKey {
    static let defaultValue: [SidebarDestination] = []

    static func reduce(value: inout [SidebarDestination], nextValue: () -> [SidebarDestination]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    func sidebarDestination(_ scope: SidebarScope, source: SidebarDestination.Source = .main) -> some View {
        let row = SidebarDestination(scope: scope, source: source)
        return id(row).preference(key: SidebarDestinations.self, value: [row])
    }
}

struct SidebarView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(appState: AppState) {
        self.appState = appState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
    }

    // 4-group sidebar subtraction: default 2 expanded (Workbench [incl. Atlas & Trails], Folders & Collections),
    // 2 collapsed by default (Modalities, Tags & People).
    @AppStorage("trove.sidebar.v1.expWorkbench") private var expWorkbench = true
    @AppStorage("trove.sidebar.v1.expFoldersAndCollections") private var expFoldersAndCollections = true
    @AppStorage("trove.sidebar.v1.expModalities") private var expModalities = false
    @AppStorage("trove.sidebar.v1.expTagsAndPeople") private var expTagsAndPeople = false

    @ViewState private var expPrivateVault = true
    @ViewState private var pinnedFolderIds: [String] = []
    @ViewState private var pinnedTagNames: [String] = []
    @ViewState private var folderFilterText = ""
    @ViewState private var tagFilterText = ""
    @ViewState private var renamingTagName: String? = nil
    @ViewState private var renamingTagDraft = ""
    @ViewState private var pendingDeleteTagName: String? = nil
    @ViewState private var pendingDeleteSmartFolder: SmartFolderItem? = nil
    @ViewState private var movingFolderRequest: MoveFolderRequest? = nil
    @ViewState private var isLibraryCardHovered = false
    @ViewState private var isLibraryMenuHovered = false
    @ViewState private var isRootFolderDropTargeted = false
    @ViewState private var autoExpandedAncestors: Set<String> = []
    @ViewState private var destinations: [SidebarDestination] = []
    @ViewState private var currentRow: SidebarDestination?

    private static let pinnedFolderColorChoices: [(key: String, fallback: String, hex: String)] = [
        ("sidebar.color.red", "红色", "#FF3B30"),
        ("sidebar.color.orange", "橙色", "#FF9500"),
        ("sidebar.color.yellow", "黄色", "#FFCC00"),
        ("sidebar.color.green", "绿色", "#34C759"),
        ("sidebar.color.cyan", "青色", "#32ADE6"),
        ("sidebar.color.blue", "蓝色", "#007AFF"),
        ("sidebar.color.purple", "紫色", "#AF52DE"),
        ("sidebar.color.pink", "粉色", "#F45FB5"),
    ]

    private static let pinnedFoldersByLibKey = "trove.sidebar.pinnedFoldersByLib"
    private static let pinnedTagsByLibKey = "trove.sidebar.pinnedTagsByLib"
    private static let legacyPinnedFoldersKey = "trove.sidebar.legacyPinnedFolders"
    private static let legacyPinnedTagsKey = "trove.sidebar.legacyPinnedTags"

    private struct MoveFolderRequest: Identifiable {
        let node: FolderTreeNode
        let parentId: String?
        var id: String { node.id }
    }

    private static let folderIdDropType = UTType(exportedAs: "com.trove.folder-id", conformingTo: .utf8PlainText)

    private var animationsEnabled: Bool {
        appState.displayOptions.enableAnimations
    }

    private var activeLibraryPinScopeKey: String {
        let trimmed = appState.libraryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "__default__" }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }

    private func loadPinnedFavoritesForCurrentLibrary() {
        let ud = UserDefaults.standard
        let libKey = activeLibraryPinScopeKey
        if let map = ud.dictionary(forKey: Self.pinnedFoldersByLibKey) as? [String: [String]] {
            pinnedFolderIds = map[libKey] ?? []
        } else if let legacy = ud.string(forKey: Self.legacyPinnedFoldersKey), !legacy.isEmpty {
            pinnedFolderIds = legacy.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        } else {
            pinnedFolderIds = []
        }

        if let map = ud.dictionary(forKey: Self.pinnedTagsByLibKey) as? [String: [String]] {
            pinnedTagNames = map[libKey] ?? []
        } else if let legacy = ud.string(forKey: Self.legacyPinnedTagsKey), !legacy.isEmpty {
            pinnedTagNames = legacy.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        } else {
            pinnedTagNames = []
        }
    }

    private func persistPinnedFolders(_ list: [String]) {
        guard appState.shouldPersistUserPreferences else { return }
        let ud = UserDefaults.standard
        var map = (ud.dictionary(forKey: Self.pinnedFoldersByLibKey) as? [String: [String]]) ?? [:]
        map[activeLibraryPinScopeKey] = list
        ud.set(map, forKey: Self.pinnedFoldersByLibKey)
    }

    private func persistPinnedTags(_ list: [String]) {
        guard appState.shouldPersistUserPreferences else { return }
        let ud = UserDefaults.standard
        var map = (ud.dictionary(forKey: Self.pinnedTagsByLibKey) as? [String: [String]]) ?? [:]
        map[activeLibraryPinScopeKey] = list
        ud.set(map, forKey: Self.pinnedTagsByLibKey)
    }

    private func togglePinFolder(_ id: String) {
        var list = pinnedFolderIds
        if list.contains(id) {
            list.removeAll { $0 == id }
        } else {
            list.append(id)
        }
        pinnedFolderIds = list
        persistPinnedFolders(list)
    }

    private func togglePinTag(_ name: String) {
        var list = pinnedTagNames
        if list.contains(name) {
            list.removeAll { $0 == name }
        } else {
            list.append(name)
        }
        pinnedTagNames = list
        persistPinnedTags(list)
    }

    private static func filterFolderTree(_ nodes: [FolderTreeNode], query: String) -> [FolderTreeNode] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return nodes }
        return nodes.compactMap { node in
            let filteredChildren = filterFolderTree(node.children, query: q)
            if node.name.lowercased().contains(q) || !filteredChildren.isEmpty {
                return node.withChildren(filteredChildren)
            }
            return nil
        }
    }

    private static func countNodes(_ nodes: [FolderTreeNode]) -> Int {
        nodes.reduce(0) { $0 + 1 + countNodes($1.children) }
    }

    private func selectScope(_ next: SidebarScope, source: SidebarDestination.Source = .main) {
        currentRow = SidebarDestination(scope: next, source: source)
        if appState.scope != next {
            appState.setScope(next)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Pinned borderless Library Workspace Header — decoupled from section collapse
            // so hovering the switcher button never triggers a disclosure chevron or horizontal shift.
            librarySwitcherCard
                .padding(.horizontal, 8)
                .padding(.top, 2)
                .padding(.bottom, 6)

            TroveGlassDivider(inset: 12)

            ScrollViewReader { scrollProxy in
                ScrollView(.vertical, showsIndicators: true) {
                    // Keep all four sections in navigation order, including those below the fold.
                    VStack(alignment: .leading, spacing: 12) {
                        SidebarLoadingOrErrorBanner(
                            appState: appState,
                            cloudSync: appState.cloudSync
                        )

                        // ① 工作台（默认展开，含情绪板与视觉轨迹）
                        workbenchSection

                        if appState.libHandle != nil {
                            // ② 目录与智能合集（默认展开）
                            foldersAndCollectionsSection

                            // ③ 模态（默认折叠，严格仅显资产数 > 0 的域）
                            if !visibleDomainStats.isEmpty || !appState.formatCounts.isEmpty {
                                modalitiesSection
                            }

                            // ④ 标签与人物（默认折叠）
                            tagsAndPeopleSection
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 8)
                    .padding(.bottom, 12)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.automatic)
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .onPreferenceChange(SidebarDestinations.self) { rows in
                    destinations = rows
                }
                .onMoveCommand { direction in
                    handleSidebarMoveCommand(direction, proxy: scrollProxy)
                }
                .troveOnChange(of: appState.scope) { _, nextScope in
                    guard currentRow?.scope != nextScope else { return }
                    currentRow = nil
                    revealActiveScopeInSidebar(nextScope, proxy: scrollProxy)
                }
            }

            // Unified quiet bottom status capsule (consolidates Activity, iCloud/Sync, and Capture/Watch).
            VStack(spacing: 0) {
                TroveGlassDivider(inset: 10)
                SidebarUnifiedStatusPill(
                    appState: appState,
                    importController: appState.importController,
                    aiModels: appState.aiModels,
                    semanticEngine: appState.semanticEngine,
                    faceEngine: appState.faceEngine,
                    vision: appState.vision,
                    cloudHydration: appState.cloudHydration,
                    cloudMigrator: appState.cloudMigrator,
                    ingest: WorkspaceWindowManager.shared.sharedHTTPIngestManager ?? appState.ingestManager
                )
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .padding(.bottom, 2)
        }
        .frame(minWidth: TroveGlassTokens.sidebarMinWidth, maxWidth: .infinity, maxHeight: .infinity)
        .troveGlassPanel(edge: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width in
            if width >= TroveGlassTokens.sidebarMinWidth { appState.workbench.sidebarWidth = min(width, TroveGlassTokens.sidebarMaxWidth) }
        }
        .sheet(isPresented: Binding(
            get: { renamingTagName != nil },
            set: { if !$0 { renamingTagName = nil } }
        )) {
            if let oldTag = renamingTagName {
                TextInputSheet(
                    title: TroveL10n.f("sidebar.rename_tag.title", fallback: "重命名标签「#%@」", oldTag),
                    placeholder: TroveL10n.t("sidebar.rename_tag.placeholder", fallback: "输入新标签名…"),
                    confirmTitle: TroveL10n.t("sidebar.rename_tag.confirm", fallback: "重命名"),
                    text: $renamingTagDraft,
                    onCancel: { renamingTagName = nil },
                    onConfirm: {
                        let newName = renamingTagDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        renamingTagName = nil
                        guard !newName.isEmpty, newName != oldTag else { return }
                        Task { @MainActor in
                            _ = await appState.renameGlobalTag(from: oldTag, to: newName)
                        }
                    }
                )
            }
        }
        .sheet(item: $movingFolderRequest) { req in
            SidebarMoveFolderSheet(
                node: req.node,
                parentId: req.parentId,
                appState: appState,
                onDismiss: { movingFolderRequest = nil }
            )
        }
        .confirmationDialog(
            TroveL10n.f("sidebar.tag.delete_title", fallback: "确认从全部素材移除标签「#%@」？", pendingDeleteTagName ?? ""),
            isPresented: Binding(
                get: { pendingDeleteTagName != nil },
                set: { if !$0 { pendingDeleteTagName = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(TroveL10n.t("action.delete", fallback: "删除"), role: .destructive) {
                if let tagName = pendingDeleteTagName {
                    pendingDeleteTagName = nil
                    Task { @MainActor in
                        _ = await appState.deleteGlobalTag(tagName)
                    }
                }
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                pendingDeleteTagName = nil
            }
        } message: {
            Text(TroveL10n.t("sidebar.tag.delete_body", fallback: "此操作将从所有带有该标签的素材中移除它（可用 ⌘Z 撤销）。"))
        }
        .confirmationDialog(
            TroveL10n.f("sidebar.smart.delete_title", fallback: "确认删除智能文件夹「%@」？", pendingDeleteSmartFolder?.name ?? ""),
            isPresented: Binding(
                get: { pendingDeleteSmartFolder != nil },
                set: { if !$0 { pendingDeleteSmartFolder = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(TroveL10n.t("action.delete", fallback: "删除"), role: .destructive) {
                if let sf = pendingDeleteSmartFolder {
                    pendingDeleteSmartFolder = nil
                    Task { @MainActor in
                        _ = await appState.deleteSmartFolder(id: sf.id)
                    }
                }
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                pendingDeleteSmartFolder = nil
            }
        } message: {
            Text(TroveL10n.t("sidebar.smart.delete_body", fallback: "仅删除该智能文件夹规则本身，不会删除任何素材文件（可用 ⌘Z 撤销）。"))
        }
        .onAppear {
            loadPinnedFavoritesForCurrentLibrary()
        }
        .troveOnChange(of: appState.libraryPath) { _, _ in
            currentRow = nil
            tagFilterText = ""
            folderFilterText = ""
            loadPinnedFavoritesForCurrentLibrary()
        }
    }

    // MARK: - Pinned Borderless Library Workspace Header

    private var libraryIconTint: Color {
        guard appState.libHandle != nil else { return .accentColor }
        if appState.isApplePhotosLibrary { return .pink }
        switch appState.libraryKind {
        case .troveManaged: return .accentColor
        case .inPlaceFolder: return .teal
        case .eagleLegacy: return .orange
        }
    }

    private var librarySwitcherCard: some View {
        let hasLib = appState.libHandle != nil
        let iconName: String = {
            guard hasLib else { return "books.vertical" }
            return appState.isApplePhotosLibrary ? "photo.on.rectangle.angled" : appState.libraryKind.sfSymbol
        }()
        let headerShape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
        let switcherHelp = TroveL10n.t("sidebar.lib.switcher_help", fallback: "管理或切换资源库 (⌘L)")

        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    appState.openLibraryManager()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: iconName)
                            .font(.callout.weight(.semibold))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(libraryIconTint)
                            .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                        Text(hasLib ? appState.libraryName : TroveL10n.t("sidebar.section.library", fallback: "图库"))
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(switcherHelp)
                .accessibilityLabel(switcherHelp)

                if hasLib {
                    HStack(spacing: 6) {
                        if appState.isApplePhotosLibrary {
                            quietLibraryKindTag(TroveL10n.t("libmgr.badge.apple_photos", fallback: "Apple 照片"))
                                .help(TroveL10n.t("libmgr.path.apple_photos", fallback: "系统照片图库"))
                        } else if appState.libraryKind == .eagleLegacy {
                            Button {
                                appState.openSetupWizard(.migrate(preselectedSource: appState.libraryPath))
                            } label: {
                                quietLibraryKindTag(appState.libraryKind.badgeLabel)
                            }
                            .buttonStyle(.plain)
                            .help(TroveL10n.t("sidebar.lib.eagle_upgrade_help", fallback: "当前为 Eagle 兼容库，点按一键无损升级为 Trove 原生库"))
                        } else if appState.libraryKind == .inPlaceFolder {
                            quietLibraryKindTag(appState.libraryKind.badgeLabel)
                                .help(TroveL10n.f("sidebar.lib.inplace_root_help", fallback: "原位模式 · 磁盘根目录：%@", appState.libraryPath))
                        } else {
                            quietLibraryKindTag(appState.libraryKind.badgeLabel)
                                .help(appState.libraryPath)
                        }
                        ICloudStatusCompactPill(appState: appState)
                    }
                    .padding(.leading, TroveGlassTokens.sidebarIconSlot + 8)
                } else {
                    Text(TroveL10n.t("sidebar.lib.none_open", fallback: "未打开资源库"))
                        .font(.caption2)
                        .foregroundStyle(TroveGlassTokens.secondaryText)
                        .lineLimit(1)
                        .padding(.leading, TroveGlassTokens.sidebarIconSlot + 8)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            // Fixed-width trailing switcher slot — borderless and immovable on hover.
            Button {
                appState.openLibraryManager()
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isLibraryMenuHovered ? TroveGlassTokens.rowHoverFill : Color.clear)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isLibraryMenuHovered ? Color.primary : TroveGlassTokens.secondaryText)
                }
                .frame(width: 24, height: 24)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(switcherHelp)
            .help(switcherHelp)
            .frame(width: 24, height: 24)
            .fixedSize()
            .onHover { hovering in
                isLibraryMenuHovered = hovering
            }
            .troveMotion(TroveMotion.hover, value: isLibraryMenuHovered, enabled: animationsEnabled)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(isLibraryCardHovered ? TroveGlassTokens.rowHoverFill : Color.clear, in: headerShape)
        .contentShape(headerShape)
        .onHover { hovering in
            isLibraryCardHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isLibraryCardHovered, enabled: animationsEnabled)
        .contextMenu {
            librarySwitcherContextMenuItems
        }
    }

    private func quietLibraryKindTag(_ label: String) -> some View {
        Text(label)
            .font(.caption2.weight(.medium))
            .foregroundStyle(TroveGlassTokens.secondaryText)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(TroveGlassTokens.recessedWellFill, in: Capsule())
            .fixedSize()
    }

    @ViewBuilder
    private var librarySwitcherContextMenuItems: some View {
        Button {
            appState.openLibraryManager()
        } label: {
            Label(TroveL10n.t("menu.manage_libraries", fallback: "管理资源库…"), systemImage: "books.vertical")
        }

        let pinnedLibs = appState.recentLibraries.filter(\.pinned)
        let recentUnpinned = Array(appState.recentLibraries.filter { !$0.pinned }.prefix(5))
        if !pinnedLibs.isEmpty || !recentUnpinned.isEmpty {
            Divider()
            if !pinnedLibs.isEmpty {
                Section(TroveL10n.t("libmgr.section.pinned", fallback: "置顶")) {
                    ForEach(pinnedLibs) { rec in
                        quickSwitchLibraryContextItem(rec)
                    }
                }
            }
            if !recentUnpinned.isEmpty {
                Section(TroveL10n.t("toolbar.menu.recent", fallback: "最近打开")) {
                    ForEach(recentUnpinned) { rec in
                        quickSwitchLibraryContextItem(rec)
                    }
                }
            }
        }

        Divider()
        Button {
            appState.openSetupWizard(.create)
        } label: {
            Label(TroveL10n.t("toolbar.menu.new_lib", fallback: "新建资源库…"), systemImage: "plus.rectangle.on.folder")
        }
        Button {
            appState.openLibraryPanel()
        } label: {
            Label(TroveL10n.t("menu.open_library", fallback: "打开资源库…"), systemImage: "folder.badge.plus")
        }
        Button {
            appState.openSetupWizard(.mountInPlace)
        } label: {
            Label(TroveL10n.t("toolbar.menu.mount_folder", fallback: "挂载本地文件夹…"), systemImage: "folder.badge.gearshape")
        }
        Button {
            appState.openSetupWizard(.mountApplePhotos)
        } label: {
            Label(TroveL10n.t("toolbar.menu.mount_apple_photos", fallback: "挂载 Apple 照片…"), systemImage: "photo.on.rectangle.angled")
        }
    }

    private func quickSwitchLibraryContextItem(_ rec: RecentLibraryEntry) -> some View {
        let badge = rec.isApplePhotos
            ? TroveL10n.t("libmgr.badge.apple_photos", fallback: "Apple 照片")
            : rec.resolvedKind.badgeLabel
        let recCanon = URL(fileURLWithPath: rec.path).standardizedFileURL.path
        let curCanon = appState.libraryPath.isEmpty ? "" : URL(fileURLWithPath: appState.libraryPath).standardizedFileURL.path
        let isCurrent = appState.libHandle != nil && recCanon == curCanon
        let symbol = isCurrent
            ? "checkmark"
            : (rec.isApplePhotos ? "photo.on.rectangle.angled" : rec.resolvedKind.sfSymbol)
        return Button {
            guard !isCurrent else { return }
            appState.openLibrary(path: rec.path)
        } label: {
            Label("\(rec.name) · \(badge) (\(rec.itemCount))", systemImage: symbol)
        }
        .disabled(isCurrent)
    }

    // MARK: - 4-Group Sidebar Sections (Default 2 Expanded)

    // Keep filing, review, creative work and library maintenance in distinct clusters.
    private var workbenchSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            TroveGlassSectionHeader(
                TroveL10n.t("sidebar.section.workbench", fallback: "工作台"),
                isExpanded: $expWorkbench,
                animationsEnabled: animationsEnabled
            )
            .padding(.horizontal, 4)

            if expWorkbench {
                VStack(alignment: .leading, spacing: 6) {
                    filingRows
                    reviewRows
                    if appState.libHandle != nil {
                        creativeRows
                    }
                    TroveGlassDivider(inset: 8)
                    maintenanceRows
                }
                .transition(.opacity)
            }
        }
    }

    private var filingRows: some View {
        VStack(alignment: .leading, spacing: 2) {
            SidebarDroppableRootRow(
                title: TroveL10n.t("scope.all", fallback: "全部素材"),
                icon: "square.grid.2x2",
                count: appState.aliveCount,
                iconTint: .accentColor,
                scope: .all,
                appState: appState
            )

            SidebarDroppableRootRow(
                title: TroveL10n.t("scope.inbox", fallback: "收件箱"),
                icon: "tray.and.arrow.down",
                count: appState.inboxCount,
                iconTint: .accentColor,
                scope: .inbox,
                appState: appState
            )
            .help(TroveL10n.t("sidebar.inbox.help", fallback: "待整理队列：尚未归类且未审片、未评分的素材（支持拖入文件或文件夹）"))

            if appState.libHandle != nil {
                Button { appState.workbench.showStudio = true } label: {
                    Label(StudioText.t("title"), systemImage: "folder.badge.person.crop")
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        .padding(.horizontal, 9).padding(.vertical, 5)
                }.buttonStyle(.plain)
                let showUnfiledRow = appState.scope == .unfiled
                    || (appState.unfiledCount > 0 && appState.unfiledCount < appState.aliveCount)
                if showUnfiledRow {
                    sidebarRow(
                        TroveL10n.t("scope.unfiled", fallback: "未分类"),
                        icon: "tray",
                        count: appState.unfiledCount,
                        iconTint: .teal,
                        tag: .unfiled
                    )
                    .help(TroveL10n.t("sidebar.unfiled.help", fallback: "全部尚未归入任何文件夹的素材"))
                }

                if appState.scope == .untagged {
                    sidebarRow(
                        TroveL10n.t("scope.untagged", fallback: "无标签"),
                        icon: "tag.slash",
                        count: appState.untaggedCount,
                        iconTint: .orange,
                        tag: .untagged
                    )
                }
            }
        }
    }

    private var reviewRows: some View {
        VStack(alignment: .leading, spacing: 2) {
            SidebarItemDropTargetRow(
                title: TroveL10n.t("scope.pick", fallback: "精选"),
                icon: "checkmark.circle",
                count: appState.extendedMeta.triagePickIds.count,
                iconTint: .green,
                scope: .triagePick,
                appState: appState,
                animationsEnabled: animationsEnabled,
                onSelect: { selectScope(.triagePick) },
                onDropItemIds: { ids in
                    appState.setTriage(.pick, forItemIds: ids)
                }
            )

            if appState.libHandle != nil, appState.scope == .triageReject || !appState.extendedMeta.triageRejectIds.isEmpty {
                SidebarItemDropTargetRow(
                    title: TroveL10n.t("scope.reject", fallback: "淘汰"),
                    icon: "xmark.circle",
                    count: appState.extendedMeta.triageRejectIds.count,
                    iconTint: .red,
                    scope: .triageReject,
                    appState: appState,
                    animationsEnabled: animationsEnabled,
                    onSelect: { selectScope(.triageReject) },
                    onDropItemIds: { ids in
                        appState.setTriage(.reject, forItemIds: ids)
                    }
                )
            }
        }
    }

    private var creativeRows: some View {
        VStack(alignment: .leading, spacing: 2) {
            SidebarItemDropTargetRow(
                title: TroveL10n.t("scope.moodboards", fallback: "情绪板"),
                icon: "rectangle.3.group",
                count: appState.extendedMeta.doc.moodboards.count,
                iconTint: .pink,
                scope: .moodboards,
                appState: appState,
                animationsEnabled: animationsEnabled,
                onSelect: { selectScope(.moodboards) },
                onDropItemIds: { ids in
                    _ = appState.addItemIdsToMoodboard(ids, boardId: appState.activeMoodboardId)
                }
            )

            if appState.scope == .stacks || !appState.extendedMeta.doc.stacks.isEmpty {
                sidebarRow(
                    TroveL10n.t("scope.stacks", fallback: "叠放组"),
                    icon: "square.stack.3d.up",
                    count: appState.extendedMeta.doc.stacks.count,
                    iconTint: .purple,
                    tag: .stacks
                )
            }

            SidebarVisualTrailsRow(
                sheetRouter: appState.sheetRouter,
                animationsEnabled: animationsEnabled
            ) {
                NotificationCenter.default.post(name: .troveToggleVisualTrails, object: appState)
            }
        }
    }

    private var maintenanceRows: some View {
        VStack(alignment: .leading, spacing: 2) {
            SidebarWorkbenchAlertRows(
                appState: appState,
                animationsEnabled: animationsEnabled,
                onSelectScope: { selectScope($0) }
            )

            SidebarItemDropTargetRow(
                title: appState.trashScopeTitle,
                icon: appState.trashScopeSymbol,
                count: appState.deletedCount,
                iconTint: appState.isInPlaceLibrary ? .teal : Color.red.opacity(0.82),
                scope: .trash,
                appState: appState,
                animationsEnabled: animationsEnabled,
                canAcceptItemDrop: appState.scope != .trash,
                onSelect: { selectScope(.trash) },
                onDropItemIds: { ids in
                    guard appState.scope != .trash else { return }
                    appState.moveItemIdsToTrash(ids)
                }
            )
            .help(
                appState.isInPlaceLibrary
                    ? TroveL10n.t("sidebar.trash.inplace_help", fallback: "已从 Trove 索引隐藏的原位素材（磁盘原文件未改动，可随时还原）")
                    : TroveL10n.t("term.trash", fallback: "废纸篓")
            )
            .contextMenu {
                if !appState.isInPlaceLibrary {
                    Button(TroveL10n.t("term.empty_trash", fallback: "清空废纸篓…"), role: .destructive) {
                        TroveBatchConfirm.confirmAndEmptyTrash(appState: appState)
                    }
                    .disabled(!appState.isWritable || appState.deletedCount == 0)
                }
            }
        }
    }

    // Group ②: 目录与智能合集（置顶 + 智能合集 + 文件夹/物理与虚拟目录 + 私密空间）
    private var foldersAndCollectionsSection: some View {
        let isFilteringFolders = !folderFilterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let vaultRootIds = appState.privacyVault.vaultFolderIds(forLibraryKey: appState.currentVaultLibraryKey)
        let hiddenVaultIds = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )
        let activePinnedFolders = pinnedFolderIds.compactMap { fid -> FlatFolderItem? in
            if hiddenVaultIds.contains(fid) { return nil }
            return appState.summary.folderById[fid]
        }
        let activePinnedTags = pinnedTagNames.compactMap { tName in
            appState.tags.first(where: { $0.name == tName })
        }
        let hasPinned = !activePinnedFolders.isEmpty || !activePinnedTags.isEmpty
        let visibleFolders = Self.pruneFolders(appState.folderTree, excluding: vaultRootIds)
        let visibleRootCount = vaultRootIds.isEmpty ? appState.flatFolders.count : Self.countNodes(visibleFolders)
        let totalCollectionsCount = visibleRootCount + appState.smartFolders.count

        return VStack(alignment: .leading, spacing: 2) {
            TroveGlassSectionHeader(
                TroveL10n.t("sidebar.section.folders_collections", fallback: "文件夹与合集"),
                count: totalCollectionsCount > 0 ? totalCollectionsCount : nil,
                isExpanded: $expFoldersAndCollections,
                animationsEnabled: animationsEnabled
            ) {
                Menu {
                    Button {
                        appState.newFolderParentId = nil
                        appState.newFolderNameDraft = ""
                        appState.showNewFolderSheet = true
                    } label: {
                        Label(
                            appState.isInPlaceLibrary
                                ? TroveL10n.t("sheet.new_vcol.title", fallback: "新建虚拟合集")
                                : TroveL10n.t("sheet.new_folder.title", fallback: "新建文件夹"),
                            systemImage: "folder.badge.plus"
                        )
                    }
                    .disabled(!appState.isWritable)

                    Button {
                        appState.openBatchSheet(.smartFolderEditor(editingId: nil))
                    } label: {
                        Label(
                            TroveL10n.t("toolbar.menu.new_smart_folder", fallback: "新建智能文件夹…"),
                            systemImage: "sparkles.rectangle.stack"
                        )
                    }
                    .disabled(!appState.isWritable)

                    if appState.isInPlaceLibrary {
                        Divider()
                        Button {
                            appState.triggerInPlaceRescan()
                        } label: {
                            Label(
                                appState.isReconcilingInPlace
                                    ? TroveL10n.t("toolbar.menu.reconciling", fallback: "正在扫描对账…")
                                    : TroveL10n.t("sidebar.disk.reconcile_help", fallback: "扫描对账物理目录"),
                                systemImage: "arrow.clockwise"
                            )
                        }
                        .disabled(appState.isReconcilingInPlace)
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(appState.isWritable ? TroveGlassTokens.secondaryText : TroveGlassTokens.secondaryText.opacity(0.4))
                        .frame(width: TroveGlassTokens.sidebarActionSlot, height: TroveGlassTokens.sidebarActionSlot)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: TroveGlassTokens.sidebarActionSlot, height: TroveGlassTokens.sidebarActionSlot)
                .fixedSize()
                .help(
                    appState.isWritable
                        ? TroveL10n.t("sidebar.collections.new_help", fallback: "新建文件夹或智能合集")
                        : appState.readOnlyReasonMessage
                )
                .accessibilityLabel(TroveL10n.t("sidebar.collections.new_a11y", fallback: "新建目录或智能合集"))
            }
            .padding(.horizontal, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isRootFolderDropTargeted && appState.isWritable ? Color.accentColor.opacity(0.18) : Color.clear)
            )
            .onDrop(of: [Self.folderIdDropType], isTargeted: $isRootFolderDropTargeted) { providers in
                handleDropFolderToRoot(providers: providers)
            }

            if expFoldersAndCollections {
                VStack(alignment: .leading, spacing: 2) {
                    // Pinned favorites inline (no separate top-level section chrome)
                    if hasPinned {
                        sidebarSubgroupLabel(TroveL10n.t("libmgr.section.pinned", fallback: "置顶"))
                        ForEach(activePinnedFolders) { f in
                            SidebarItemDropTargetRow(
                                title: f.name,
                                icon: f.isPhysicalFS ? "folder" : "pin.fill",
                                count: f.count,
                                iconTint: TroveFormat.colorFromName(appState.effectiveFolderColor(folderId: f.id, fallback: nil)) ?? .orange,
                                scope: .folder(f.id),
                                source: .pinned,
                                appState: appState,
                                animationsEnabled: animationsEnabled,
                                canAcceptItemDrop: !f.isPhysicalFS,
                                blockedItemDropToast: f.isPhysicalFS
                                    ? TroveL10n.t("sidebar.drop.err_physical_item", fallback: "物理磁盘目录为只读镜像，如需多归类请拖入「虚拟合集」")
                                    : nil,
                                onSelect: { selectScope(.folder(f.id), source: .pinned) },
                                onDropItemIds: { ids in
                                    appState.addItems(ids: ids, toFolder: f.id)
                                },
                                onDropFileURLs: { urls in
                                    appState.importExternalURLs(urls, targetFolderId: f.id)
                                }
                            )
                            .contextMenu {
                                Button {
                                    guard !appState.libraryPath.isEmpty else { return }
                                    _ = WorkspaceWindowManager.shared.openNewWindow(
                                        libraryPath: appState.libraryPath,
                                        initialScope: .folder(f.id)
                                    )
                                } label: {
                                    Label(TroveL10n.t("sidebar.action.open_new_window", fallback: "在新窗口中打开"), systemImage: "macwindow.badge.plus")
                                }
                                Button(TroveL10n.t("sidebar.action.unpin", fallback: "取消置顶")) { togglePinFolder(f.id) }
                                Menu(TroveL10n.t("sidebar.folder.icon_color", fallback: "图标颜色")) {
                                    Button(TroveL10n.t("sidebar.folder.reset_color", fallback: "恢复默认颜色")) {
                                        appState.setCustomFolderColor(nil, for: f.id)
                                    }
                                    Divider()
                                    ForEach(Self.pinnedFolderColorChoices, id: \.hex) { choice in
                                        Button(TroveL10n.t(choice.key, fallback: choice.fallback)) {
                                            appState.setCustomFolderColor(choice.hex, for: f.id)
                                        }
                                    }
                                }
                                Divider()
                                if f.isPhysicalFS {
                                    Button {
                                        if let url = appState.physicalFolderDiskURL(for: f.id) {
                                            NSWorkspace.shared.activateFileViewerSelecting([url])
                                        }
                                    } label: {
                                        Label(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示"), systemImage: "folder")
                                    }
                                } else {
                                    Button(
                                        appState.isInPlaceLibrary
                                            ? TroveL10n.t("sidebar.folder.new_subvcol", fallback: "新建子合集…")
                                            : TroveL10n.t("sidebar.folder.new_subfolder", fallback: "新建子文件夹…")
                                    ) {
                                        appState.newFolderParentId = f.id
                                        appState.newFolderNameDraft = ""
                                        appState.showNewFolderSheet = true
                                    }
                                    .disabled(!appState.isWritable)

                                    Button(TroveL10n.t("sidebar.folder.rename", fallback: "重命名…")) {
                                        appState.renameFolderId = f.id
                                        appState.renameFolderDraft = f.name
                                    }
                                    .disabled(!appState.isWritable)
                                }
                            }
                        }
                        ForEach(activePinnedTags) { t in
                            SidebarItemDropTargetRow(
                                title: t.name,
                                icon: "number",
                                count: t.count,
                                iconTint: .orange,
                                scope: .tag(t.name),
                                source: .pinned,
                                appState: appState,
                                animationsEnabled: animationsEnabled,
                                onSelect: { selectScope(.tag(t.name), source: .pinned) },
                                onDropItemIds: { ids in
                                    appState.appendTags([t.name], toItemIds: ids)
                                }
                            )
                            .contextMenu {
                                tagContextMenu(tagName: t.name)
                            }
                        }
                    }

                    // Smart Folders
                    if !appState.smartFolders.isEmpty {
                        if hasPinned || visibleRootCount > 0 {
                            sidebarSubgroupLabel(TroveL10n.t("sidebar.section.smart_folders", fallback: "智能文件夹"))
                        }
                        ForEach(appState.smartFolders) { sf in
                            sidebarRow(
                                sf.name,
                                icon: "sparkles.rectangle.stack",
                                count: sf.count,
                                iconTint: TroveFormat.colorFromName(sf.iconColor) ?? .indigo,
                                tag: .smartFolder(sf.id)
                            )
                            .contextMenu {
                                Button {
                                    guard !appState.libraryPath.isEmpty else { return }
                                    _ = WorkspaceWindowManager.shared.openNewWindow(
                                        libraryPath: appState.libraryPath,
                                        initialScope: .smartFolder(sf.id)
                                    )
                                } label: {
                                    Label(TroveL10n.t("sidebar.action.open_new_window", fallback: "在新窗口中打开"), systemImage: "macwindow.badge.plus")
                                }

                                Button(TroveL10n.t("sidebar.smart.edit", fallback: "编辑条件…")) {
                                    appState.openBatchSheet(.smartFolderEditor(editingId: sf.id))
                                }
                                .disabled(!appState.isWritable)

                                Divider()

                                Button(TroveL10n.t("sidebar.smart.delete", fallback: "删除智能文件夹"), role: .destructive) {
                                    confirmDeleteSmartFolder(sf)
                                }
                                .disabled(!appState.isWritable)
                            }
                        }
                    }

                    if !appState.isInPlaceLibrary, visibleRootCount > 0, hasPinned || !appState.smartFolders.isEmpty {
                        sidebarSubgroupLabel(TroveL10n.t("sidebar.section.folders", fallback: "文件夹"))
                    }
                    // This filter applies to the folder trees below, keeping favorites and smart folders in place.
                    if appState.flatFolders.count >= 8 || !folderFilterText.isEmpty {
                        TroveGlassTextField(
                            placeholder: TroveL10n.t("sidebar.filter_folders.placeholder", fallback: "快速过滤文件夹…"),
                            text: $folderFilterText,
                            leadingIcon: "magnifyingglass",
                            font: .caption,
                            showsClearButton: true,
                            cornerRadius: TroveGlassTokens.controlRadius,
                            paddingH: 8,
                            paddingV: 4,
                            accessibilityLabelText: TroveL10n.t("sidebar.filter_folders.a11y", fallback: "过滤侧边栏文件夹")
                        )
                        .padding(.horizontal, 2)
                        .padding(.vertical, 2)
                    }

                    // Folders (In-Place Physical + Virtual, or Managed Folders)
                    if appState.isInPlaceLibrary {
                        let visiblePhys = Self.pruneFolders(appState.physicalFolderTree, excluding: vaultRootIds)
                        let physTree = Self.filterFolderTree(visiblePhys, query: folderFilterText)
                        let visibleVirt = Self.pruneFolders(appState.virtualFolderTree, excluding: vaultRootIds)
                        let virtTree = Self.filterFolderTree(visibleVirt, query: folderFilterText)

                        if !physTree.isEmpty {
                            sidebarSubgroupLabel(TroveL10n.t("sidebar.section.disk_folders", fallback: "磁盘目录"))
                            let physIds = physTree.map(\.id)
                            let pinnedSet = Set(pinnedFolderIds)
                            ForEach(Array(physTree.enumerated()), id: \.element.id) { idx, node in
                                FolderTreeRow(
                                    node: node,
                                    depth: 0,
                                    parentId: nil,
                                    siblingIds: physIds,
                                    siblingIndex: idx,
                                    appState: appState,
                                    pinnedFolderIds: pinnedSet,
                                    autoExpandedAncestors: autoExpandedAncestors,
                                    forceExpand: isFilteringFolders,
                                    onTogglePin: { togglePinFolder($0) }
                                )
                            }
                        }

                        if !virtTree.isEmpty {
                            sidebarSubgroupLabel(TroveL10n.t("sidebar.section.vcols", fallback: "虚拟合集"))
                            let virtIds = virtTree.map(\.id)
                            let pinnedSet = Set(pinnedFolderIds)
                            ForEach(Array(virtTree.enumerated()), id: \.element.id) { idx, node in
                                FolderTreeRow(
                                    node: node,
                                    depth: 0,
                                    parentId: nil,
                                    siblingIds: virtIds,
                                    siblingIndex: idx,
                                    appState: appState,
                                    pinnedFolderIds: pinnedSet,
                                    autoExpandedAncestors: autoExpandedAncestors,
                                    forceExpand: isFilteringFolders,
                                    onTogglePin: { togglePinFolder($0) },
                                    onRequestMoveFolder: { n, pid in
                                        movingFolderRequest = MoveFolderRequest(node: n, parentId: pid)
                                    }
                                )
                            }
                        }

                        if physTree.isEmpty && virtTree.isEmpty && (appState.smartFolders.isEmpty || isFilteringFolders) {
                            sidebarEmptyPlaceholder(
                                folderFilterText.isEmpty
                                    ? TroveL10n.t("sidebar.collections.empty", fallback: "暂无目录或智能合集")
                                    : TroveL10n.t("sidebar.folders.empty_filter", fallback: "无匹配文件夹")
                            )
                        }
                    } else {
                        let filteredFolders = Self.filterFolderTree(visibleFolders, query: folderFilterText)
                        if !filteredFolders.isEmpty {
                            let rootIds = filteredFolders.map(\.id)
                            let pinnedSet = Set(pinnedFolderIds)
                            ForEach(Array(filteredFolders.enumerated()), id: \.element.id) { idx, node in
                                FolderTreeRow(
                                    node: node,
                                    depth: 0,
                                    parentId: nil,
                                    siblingIds: rootIds,
                                    siblingIndex: idx,
                                    appState: appState,
                                    pinnedFolderIds: pinnedSet,
                                    autoExpandedAncestors: autoExpandedAncestors,
                                    forceExpand: isFilteringFolders,
                                    onTogglePin: { togglePinFolder($0) },
                                    onRequestMoveFolder: { n, pid in
                                        movingFolderRequest = MoveFolderRequest(node: n, parentId: pid)
                                    }
                                )
                            }
                        } else if appState.smartFolders.isEmpty || isFilteringFolders {
                            sidebarEmptyPlaceholder(
                                folderFilterText.isEmpty
                                    ? TroveL10n.t("sidebar.collections.empty", fallback: "暂无目录或智能合集")
                                    : TroveL10n.t("sidebar.folders.empty_filter", fallback: "无匹配文件夹")
                            )
                        }
                    }

                    // Private Vault inline subsection when configured
                    if appState.privacyVault.hasVaultFolders(forLibraryKey: appState.currentVaultLibraryKey) {
                        privateVaultSection
                            .padding(.top, 4)
                    }
                }
                .transition(.opacity)
            }
        }
    }

    private func sidebarSubgroupLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption2.weight(.medium))
            .foregroundStyle(TroveGlassTokens.secondaryText)
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 1)
            .accessibilityAddTraits(.isHeader)
    }

    private var privateVaultSection: some View {
        let vaultKey = appState.currentVaultLibraryKey
        let vaultRootIds = appState.privacyVault.vaultFolderIds(forLibraryKey: vaultKey)
        let isUnlocked = appState.privacyVault.isVaultUnlocked(forLibraryKey: vaultKey)
        let vaultNodes = Self.collectVaultRootNodes(from: appState.folderTree, vaultRootIds: vaultRootIds)
        let isFilteringFolders = !folderFilterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let displayedVaultNodes = isUnlocked ? Self.filterFolderTree(vaultNodes, query: folderFilterText) : []

        return SidebarPrivateVaultSectionView(
            appState: appState,
            vaultKey: vaultKey,
            vaultRootCount: vaultRootIds.count,
            isUnlocked: isUnlocked,
            isFilteringFolders: isFilteringFolders,
            displayedVaultNodes: displayedVaultNodes,
            pinnedFolderIds: Set(pinnedFolderIds),
            animationsEnabled: animationsEnabled,
            isExpanded: $expPrivateVault,
            onTogglePin: { togglePinFolder($0) },
            onRequestMoveFolder: { n, pid in
                movingFolderRequest = MoveFolderRequest(node: n, parentId: pid)
            }
        )
    }

    private static func pruneFolders(_ nodes: [FolderTreeNode], excluding excludedIds: Set<String>) -> [FolderTreeNode] {
        guard !excludedIds.isEmpty else { return nodes }
        var out: [FolderTreeNode] = []
        out.reserveCapacity(nodes.count)
        for node in nodes {
            if excludedIds.contains(node.id) { continue }
            let keptChildren = pruneFolders(node.children, excluding: excludedIds)
            out.append(node.withChildren(keptChildren))
        }
        return out
    }

    private static func collectVaultRootNodes(
        from nodes: [FolderTreeNode],
        vaultRootIds: Set<String>
    ) -> [FolderTreeNode] {
        guard !vaultRootIds.isEmpty else { return [] }
        var found: [FolderTreeNode] = []
        func walk(_ list: [FolderTreeNode]) {
            for node in list {
                if vaultRootIds.contains(node.id) {
                    found.append(node)
                } else {
                    walk(node.children)
                }
            }
        }
        walk(nodes)
        return found
    }

    private var visibleDomainStats: [DomainStat] {
        appState.domainCounts.filter { $0.count > 0 }
    }

    // Group ③: Only show asset types present in this library.
    private var modalitiesSection: some View {
        let nonEmptyDomains = visibleDomainStats
        let fallbackFormats = appState.formatCounts.filter { $0.count > 0 }
        let badgeCount = nonEmptyDomains.isEmpty ? fallbackFormats.count : nonEmptyDomains.count

        return VStack(alignment: .leading, spacing: 2) {
            TroveGlassSectionHeader(
                TroveL10n.t("sidebar.section.modalities", fallback: "素材类型"),
                count: badgeCount > 0 ? badgeCount : nil,
                isExpanded: $expModalities,
                animationsEnabled: animationsEnabled
            ) {
                Menu {
                    ForEach(VirtualPayloadKind.creatableKinds) { kind in
                        Button {
                            appState.showCreateVirtualSheetKind = kind
                        } label: {
                            Label(kind.displayName, systemImage: kind.sfSymbol)
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(appState.isWritable ? TroveGlassTokens.secondaryText : TroveGlassTokens.secondaryText.opacity(0.4))
                        .frame(width: TroveGlassTokens.sidebarActionSlot, height: TroveGlassTokens.sidebarActionSlot)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: TroveGlassTokens.sidebarActionSlot, height: TroveGlassTokens.sidebarActionSlot)
                .fixedSize()
                .disabled(!appState.isWritable)
                .help(
                    appState.isWritable
                        ? TroveL10n.t("virtual.new.tooltip", fallback: "新建轻量内联资产（Prompt / 色板 / 曲线 / 代码 / 书签）")
                        : appState.readOnlyReasonMessage
                )
                .accessibilityLabel(TroveL10n.t("virtual.new.title", fallback: "新建轻量资产"))
            }
            .padding(.horizontal, 4)

            if expModalities {
                VStack(alignment: .leading, spacing: 2) {
                    if !nonEmptyDomains.isEmpty {
                        ForEach(nonEmptyDomains) { stat in
                            let isExcluded = searchDSL.filters.excludedDomains.contains(stat.domain)
                            sidebarRow(
                                stat.label,
                                icon: stat.sfSymbol,
                                count: stat.count,
                                iconTint: stat.domain.accentColor,
                                tag: .domain(stat.domain)
                            )
                            .contextMenu {
                                Button(TroveL10n.t("sidebar.action.open_scope", fallback: "查看此分类")) {
                                    selectScope(.domain(stat.domain))
                                }
                                Button(
                                    isExcluded
                                        ? TroveL10n.t("sidebar.domain.unexclude", fallback: "取消排除此资产域")
                                        : TroveL10n.t("sidebar.domain.exclude", fallback: "排除此资产域")
                                ) {
                                    searchDSL.filters.toggleExcludeDomain(stat.domain)
                                    if !isExcluded {
                                        if case .domain(let cur) = appState.scope, cur == stat.domain {
                                            appState.setScope(.all)
                                        }
                                        searchDSL.showFilterBar = true
                                    }
                                    appState.runQueryAndLayout()
                                }
                            }
                        }
                    } else {
                        ForEach(fallbackFormats) { fmt in
                            let isExcluded = searchDSL.filters.excludedFormatKeys.contains(fmt.key)
                            sidebarRow(
                                fmt.label,
                                icon: TroveFormat.sfSymbol(forFormatKey: fmt.key),
                                count: fmt.count,
                                iconTint: Self.formatIconTint(for: fmt.key),
                                tag: .format(fmt.key)
                            )
                            .contextMenu {
                                Button(TroveL10n.t("sidebar.action.open_scope", fallback: "查看此分类")) {
                                    selectScope(.format(fmt.key))
                                }
                                Button(
                                    isExcluded
                                        ? TroveL10n.t("sidebar.format.unexclude", fallback: "取消排除此格式")
                                        : TroveL10n.t("sidebar.format.exclude", fallback: "排除此格式")
                                ) {
                                    searchDSL.filters.toggleExcludeFormatKey(fmt.key)
                                    if !isExcluded {
                                        if case .format(let cur) = appState.scope, cur == fmt.key {
                                            appState.setScope(.all)
                                        }
                                        searchDSL.showFilterBar = true
                                    }
                                    appState.runQueryAndLayout()
                                }
                            }
                        }
                    }
                }
                .transition(.opacity)
            }
        }
    }

    private static func formatIconTint(for key: String) -> Color {
        switch key {
        case "image": return .accentColor
        case "raw": return .orange
        case "design": return .pink
        case "video": return .purple
        case "audio": return .teal
        case "doc": return .red
        case "font": return .indigo
        case "3d": return .cyan
        default: return .secondary
        }
    }

    // Group ④: 标签与人物（默认折叠）
    private var tagsAndPeopleSection: some View {
        let isPeopleScopeActive: Bool = {
            switch appState.scope {
            case .people, .person: return true
            default: return false
            }
        }()

        return VStack(alignment: .leading, spacing: 2) {
            TroveGlassSectionHeader(
                TroveL10n.t("sidebar.section.tags_people", fallback: "标签与人物"),
                count: appState.tags.count > 0 ? appState.tags.count : nil,
                isExpanded: $expTagsAndPeople,
                animationsEnabled: animationsEnabled
            ) {
                TroveGlassIconButton(
                    systemImage: "slider.horizontal.3",
                    size: TroveGlassTokens.sidebarActionSlot,
                    iconSize: 11,
                    iconWeight: .medium
                ) {
                    appState.openBatchSheet(.tagManager)
                }
                .help(TroveL10n.t("sidebar.tag_groups.manage_help", fallback: "管理标签与标签组…"))
                .accessibilityLabel(TroveL10n.t("sidebar.tag_groups.manage_a11y", fallback: "管理标签与标签组"))
            }
            .padding(.horizontal, 4)

            if expTagsAndPeople {
                let tagQuery = tagFilterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let filteredTags = tagQuery.isEmpty
                    ? Array(appState.tags.prefix(32))
                    : Array(appState.tags.lazy.filter { $0.name.lowercased().contains(tagQuery) }.prefix(64))

                VStack(alignment: .leading, spacing: 2) {
                    SidebarPeopleRow(
                        appState: appState,
                        faceEngine: appState.faceEngine,
                        fallbackCount: searchDSL.currentFacets.peopleCounts.count,
                        isSelected: isPeopleScopeActive,
                        animationsEnabled: animationsEnabled
                    ) {
                        selectScope(.people)
                    }
                    .sidebarDestination(.people)

                    if !appState.tagGroups.isEmpty {
                        sidebarSubgroupLabel(TroveL10n.t("sidebar.section.tag_groups", fallback: "标签组"))
                        ForEach(appState.tagGroups) { grp in
                            SidebarTagGroupRow(group: grp, appState: appState) { name in
                                selectScope(.tag(name), source: .tagGroup(grp.id))
                            }
                        }
                    }

                    if !appState.tags.isEmpty {
                        if !appState.tagGroups.isEmpty {
                            sidebarSubgroupLabel(TroveL10n.t("sidebar.section.tags", fallback: "标签"))
                        }

                        if appState.tags.count > 32 || !tagFilterText.isEmpty {
                            TroveGlassTextField(
                                placeholder: TroveL10n.t("sidebar.filter_tags.placeholder", fallback: "快速过滤标签…"),
                                text: $tagFilterText,
                                leadingIcon: "magnifyingglass",
                                font: .caption,
                                showsClearButton: true,
                                cornerRadius: TroveGlassTokens.controlRadius,
                                paddingH: 8,
                                paddingV: 4,
                                accessibilityLabelText: TroveL10n.t("sidebar.filter_tags.a11y", fallback: "过滤侧边栏标签")
                            )
                            .padding(.horizontal, 2)
                            .padding(.bottom, 4)
                        }

                        if filteredTags.isEmpty && !tagQuery.isEmpty {
                            sidebarEmptyPlaceholder(TroveL10n.t("sidebar.tags.empty_filter", fallback: "无匹配标签"))
                        } else {
                            ForEach(filteredTags) { t in
                                SidebarItemDropTargetRow(
                                    title: t.name,
                                    icon: "number",
                                    count: t.count,
                                    iconTint: .teal,
                                    scope: .tag(t.name),
                                    appState: appState,
                                    animationsEnabled: animationsEnabled,
                                    onSelect: { selectScope(.tag(t.name)) },
                                    onDropItemIds: { ids in
                                        appState.appendTags([t.name], toItemIds: ids)
                                    }
                                )
                                .contextMenu {
                                    tagContextMenu(tagName: t.name)
                                }
                            }
                        }

                        SidebarActionLinkRow(
                            icon: "tag.fill",
                            title: appState.tags.count > 32
                                ? TroveL10n.f("sidebar.tags.manage_all", fallback: "管理全部 %d 个标签…", appState.tags.count)
                                : "\(TroveL10n.termTagManager)…",
                            animationsEnabled: animationsEnabled
                        ) {
                            appState.openBatchSheet(.tagManager)
                        }
                    }
                }
                .transition(.opacity)
            }
        }
    }

    // MARK: - Shared Row Helpers

    private func sidebarEmptyPlaceholder(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(TroveGlassTokens.secondaryText)
            .lineLimit(2)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
    }

    @ViewBuilder
    private func sidebarRow(
        _ title: String,
        icon: String,
        count: Int?,
        iconTint: Color? = nil,
        tag: SidebarScope
    ) -> some View {
        SidebarItemRow(
            title: title,
            icon: icon,
            count: count,
            iconTint: iconTint,
            isSelected: appState.scope == tag,
            animationsEnabled: animationsEnabled
        ) {
            selectScope(tag)
        }
        .sidebarDestination(tag)
    }

    @ViewBuilder
    private func tagContextMenu(tagName: String) -> some View {
        let isExcluded = searchDSL.filters.excludedTags.contains(tagName)
        let isPinned = pinnedTagNames.contains(tagName)
        Button {
            guard !appState.libraryPath.isEmpty else { return }
            _ = WorkspaceWindowManager.shared.openNewWindow(
                libraryPath: appState.libraryPath,
                initialScope: .tag(tagName)
            )
        } label: {
            Label(TroveL10n.t("sidebar.action.open_new_window", fallback: "在新窗口中打开"), systemImage: "macwindow.badge.plus")
        }
        Button(TroveL10n.t("sidebar.tag.filter", fallback: "按此标签筛选")) {
            appState.setScope(.tag(tagName))
        }
        Button(
            isExcluded
                ? TroveL10n.t("sidebar.tag.unexclude", fallback: "取消排除此标签")
                : TroveL10n.t("sidebar.tag.exclude", fallback: "排除此标签")
        ) {
            searchDSL.filters.toggleExcludeTag(tagName)
            if !isExcluded {
                searchDSL.showFilterBar = true
            }
            appState.runQueryAndLayout()
        }
        Button(
            isPinned
                ? TroveL10n.t("sidebar.action.unpin", fallback: "取消置顶")
                : TroveL10n.t("sidebar.action.pin", fallback: "置顶到收藏")
        ) {
            togglePinTag(tagName)
        }
        Divider()
        Button(TroveL10n.t("sidebar.tag.rename", fallback: "重命名标签…")) {
            renamingTagName = tagName
            renamingTagDraft = tagName
        }
        .disabled(!appState.isWritable)
        if !appState.tagGroups.isEmpty {
            Menu(TroveL10n.t("sidebar.tag.add_to_group", fallback: "加入标签组")) {
                ForEach(appState.tagGroups) { grp in
                    Button(grp.name) {
                        var nextTags = grp.tags
                        if !nextTags.contains(tagName) {
                            nextTags.append(tagName)
                            Task { @MainActor in
                                _ = await appState.updateTagGroup(
                                    id: grp.id,
                                    name: grp.name,
                                    color: grp.color,
                                    tags: nextTags
                                )
                            }
                        }
                    }
                }
            }
            .disabled(!appState.isWritable)
        }
        Divider()
        Button(TroveL10n.t("sidebar.tag.delete", fallback: "删除标签…"), role: .destructive) {
            pendingDeleteTagName = tagName
        }
        .disabled(!appState.isWritable)
    }

    private func confirmDeleteSmartFolder(_ sf: SmartFolderItem) {
        pendingDeleteSmartFolder = sf
    }

    private func revealActiveScopeInSidebar(_ nextScope: SidebarScope, proxy: ScrollViewProxy) {
        switch nextScope {
        case .folder(let fid):
            let ancestors = Set(appState.ancestorFolderIds(for: fid))
            if !expFoldersAndCollections {
                expFoldersAndCollections = true
            }
            if !ancestors.isEmpty {
                autoExpandedAncestors = ancestors
            }
        case .smartFolder:
            expFoldersAndCollections = true
        case .tag:
            expTagsAndPeople = true
        default:
            return
        }
        let target = SidebarDestination(scope: nextScope)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            guard appState.scope == nextScope, currentRow == nil else { return }
            troveWithAnimation(enabled: animationsEnabled, reduceMotion: reduceMotion, TroveMotion.hover) {
                proxy.scrollTo(target, anchor: .center)
            }
        }
    }

    private func handleSidebarMoveCommand(_ direction: MoveCommandDirection, proxy: ScrollViewProxy) {
        guard direction == .up || direction == .down, appState.libHandle != nil,
              !ClipboardService.isTextInputFirstResponder() else { return }
        var scope = appState.scope
        if case .person = scope { scope = .people }
        let row = currentRow ?? SidebarDestination(scope: scope)
        let index = destinations.firstIndex(of: row) ?? destinations.firstIndex { $0.scope == scope }
        let next = direction == .down ? (index ?? -1) + 1 : (index ?? destinations.count) - 1
        guard destinations.indices.contains(next) else { return }
        let target = destinations[next]
        selectScope(target.scope, source: target.source)
        proxy.scrollTo(target)
    }

    private func handleDropFolderToRoot(providers: [NSItemProvider]) -> Bool {
        guard appState.isWritable, let lib = appState.libHandle else { return false }
        let typeId = Self.folderIdDropType.identifier
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(typeId) }) else {
            return false
        }
        provider.loadDataRepresentation(forTypeIdentifier: typeId) { data, _ in
            guard let data, let draggedId = String(data: data, encoding: .utf8), !draggedId.isEmpty else { return }
            Task { @MainActor in
                guard appState.libHandle === lib, !appState.privacyVault.isPrivacyShieldActive else { return }
                _ = await appState.moveFolder(id: draggedId, newParentId: nil)
            }
        }
        return true
    }
}

// MARK: - Isolated Sidebar Loading & Error State Banner (`nav_sidebar` 6/6 parity)

private struct SidebarLoadingOrErrorBanner: View {
    @ObservedObject var appState: AppState
    @ObservedObject var cloudSync: CloudSyncStore

    var body: some View {
        if appState.isLoadingLibrary || cloudSync.isHydratingLibraryIndex {
            let label = cloudSync.isHydratingLibraryIndex
                ? TroveL10n.t("sidebar.state.hydrating", fallback: "正在同步云端索引…")
                : TroveL10n.t("sidebar.state.loading", fallback: "正在载入资源库…")

            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 14, height: 14)
                Text(label)
                    .font(.caption)
                    .foregroundStyle(TroveGlassTokens.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(label)
        } else if let err = appState.canvasError {
            let title = (err.kind == .reloadLibraryFailed)
                ? TroveL10n.t("sidebar.state.error_reload_title", fallback: "无法刷新索引")
                : TroveL10n.t("sidebar.state.error_open_title", fallback: "无法打开资源库")

            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Button {
                    appState.retryCanvasError()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("sidebar.state.error_retry_help", fallback: "重新尝试打开或刷新资源库"))
                .accessibilityLabel(TroveL10n.t("canvas.error.retry", fallback: "重试"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius, tint: Color.orange.opacity(0.08))
            .help(err.message)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(title)
        }
    }
}
