import AppKit
import Foundation
import SwiftUI

// MARK: - Single-Instance macOS 27 Library Manager Window Root

struct LibraryManagerWindowRoot: View {
    @ObservedObject var windowManager: WorkspaceWindowManager
    @ObservedObject private var privacyVault = PrivacyVaultController.shared

    var body: some View {
        let targetState = windowManager.libraryManagerTargetAppState
        LibraryManagerView(appState: targetState)
            .id(targetState.windowSessionId)
            .background {
                Button("") {
                    privacyVault.togglePrivacyShield()
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .opacity(0)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .overlay {
                if privacyVault.isPrivacyShieldActive {
                    PrivacyShieldOverlayView {
                        privacyVault.deactivatePrivacyShield()
                    }
                }
            }
    }
}

// MARK: - Native macOS 27 Library Manager Window View

struct LibraryManagerView: View {
    @ObservedObject var appState: AppState
    let enableAsyncProbing: Bool
    private let initialProbeResults: [String: LibraryProbeResult]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.appearsActive) private var appearsActive

    private struct PendingRemoveLibraryItem: Identifiable, Equatable {
        let id: String
        let path: String
        let name: String
        let kind: LibraryKind
    }

    @ViewState private var selectedScope: LibraryManagerScope? = .all
    @ViewState private var searchText: String = ""
    @ViewState private var isSearchPresented: Bool = false
    @ViewState private var sortOrder: LibraryManagerSortOrder = .lastOpened
    @ViewState private var previewSortOrder: LibraryManagerSortOrder? = nil
    @ViewState private var selectedLibraryKey: String? = nil
    @ViewState private var scrollTrigger: Int = 0
    @ViewState private var probedByKey: [String: LibraryProbeResult] = [:]
    @ViewState private var probeTask: Task<Void, Never>? = nil
    @ViewState private var pendingRemoveItem: PendingRemoveLibraryItem? = nil
    @ViewState private var isLegacyRemoveConfirmPresented: Bool = false
    @ViewState private var legacyRemoveTarget: PendingRemoveLibraryItem? = nil

    init(
        appState: AppState,
        enableAsyncProbing: Bool = true,
        initialProbeResults: [String: LibraryProbeResult] = [:]
    ) {
        self.appState = appState
        self.enableAsyncProbing = enableAsyncProbing
        var seeded: [String: LibraryProbeResult] = [:]
        seeded.reserveCapacity(initialProbeResults.count)
        for (rawKey, probe) in initialProbeResults {
            let key = LibraryManagerFormatting.canonicalPathKey(rawKey)
            if !key.isEmpty {
                seeded[key] = probe
            }
            let probeKey = LibraryManagerFormatting.canonicalPathKey(probe.path)
            if !probeKey.isEmpty {
                seeded[probeKey] = probe
            }
        }
        self.initialProbeResults = seeded
    }

    private var animationsEnabled: Bool {
        appState.displayOptions.enableAnimations
    }

    private var activeScope: LibraryManagerScope {
        selectedScope ?? .all
    }

    private var effectiveSortOrder: LibraryManagerSortOrder {
        previewSortOrder ?? sortOrder
    }

    private var activeCanonicalKey: String {
        guard appState.libHandle != nil, !appState.libraryPath.isEmpty else { return "" }
        return LibraryManagerFormatting.canonicalPathKey(appState.libraryPath)
    }

    private var activeLibraryHasConflicts: Bool {
        appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty
    }

    private var shouldShowCurrentLibraryAlert: Bool {
        appState.libHandle != nil
            && (!appState.isWritable || activeLibraryHasConflicts || appState.isInPlaceOfflineReadOnly)
    }

    // MARK: - Catalog Assembly & Filtering

    private var allRows: [LibraryCatalogRow] {
        var rows: [LibraryCatalogRow] = []
        var seenKeys = Set<String>()
        let activeKey = activeCanonicalKey

        for entry in appState.recentLibraries {
            let key = LibraryManagerFormatting.canonicalPathKey(entry.path)
            guard !key.isEmpty, seenKeys.insert(key).inserted else { continue }
            rows.append(makeRow(from: entry, canonicalKey: key, activeKey: activeKey))
        }

        if !activeKey.isEmpty, !seenKeys.contains(activeKey) {
            let synthetic = RecentLibraryEntry(
                path: appState.libraryPath,
                name: appState.libraryName,
                itemCount: appState.aliveCount,
                lastOpened: Date().timeIntervalSince1970,
                kind: appState.libraryKind,
                isPinned: false,
                sourceProvider: appState.isApplePhotosLibrary ? ApplePhotosURI.sourceProviderKey : nil,
                libraryId: nil,
                cloudProvider: appState.isICloudLibrary ? "iCloud Drive" : nil
            )
            rows.insert(makeRow(from: synthetic, canonicalKey: activeKey, activeKey: activeKey), at: 0)
        }

        return rows
    }

    private func makeRow(
        from entry: RecentLibraryEntry,
        canonicalKey: String,
        activeKey: String
    ) -> LibraryCatalogRow {
        let isCurrent = !activeKey.isEmpty && canonicalKey == activeKey
        let probe = isCurrent ? nil : (probedByKey[canonicalKey] ?? initialProbeResults[canonicalKey])
        let isOtherWindow = WorkspaceWindowManager.shared.hasOtherWindowOpen(
            libraryPath: entry.path,
            excluding: appState
        )

        if isCurrent {
            let hasConflict = activeLibraryHasConflicts
            let isOffline = appState.isInPlaceOfflineReadOnly
            let isReadOnly = !appState.isWritable || appState.needsApplePhotosAuthorization
            let tooltip: String? = (isReadOnly || hasConflict || isOffline)
                ? appState.readOnlyReasonMessage
                : nil
            return LibraryCatalogRow(
                canonicalKey: canonicalKey,
                path: appState.libraryPath,
                name: appState.libraryName.isEmpty ? entry.name : appState.libraryName,
                kind: appState.libraryKind,
                isApplePhotos: appState.isApplePhotosLibrary || entry.isApplePhotos,
                isPinned: entry.pinned,
                isCurrentWindow: true,
                isOpenInOtherWindow: isOtherWindow,
                isOffline: isOffline,
                isReadOnly: isReadOnly,
                readOnlyTooltip: tooltip,
                hasSyncConflict: hasConflict,
                isICloud: appState.isICloudLibrary,
                isCatalogDataless: false,
                cloudProviderName: appState.isICloudLibrary
                    ? "iCloud Drive"
                    : (appState.isCloudSyncedPath ? appState.cloudProviderName : entry.cloudProvider),
                itemCount: appState.aliveCount,
                folderCount: appState.flatFolders.isEmpty ? nil : appState.flatFolders.count,
                lastOpened: entry.lastOpened
            )
        }

        let resolvedKind = probe?.kind ?? entry.resolvedKind
        let isApplePhotos = (probe?.isApplePhotos ?? false) || entry.isApplePhotos
        let isOffline: Bool = {
            if let probe {
                return !probe.exists
            }
            if isApplePhotos { return false }
            return !FileManager.default.fileExists(atPath: entry.path)
        }()
        let hasConflict = probe?.hasSyncConflict ?? false
        let isReadOnly = !isOffline && (probe?.writable == false)
        let isUbiquitous = !isApplePhotos && appState.cloudProvider.isUbiquitousPath(URL(fileURLWithPath: entry.path))
        let cloudProvider = probe?.cloudProvider ?? entry.cloudProvider
        let isICloud = !isApplePhotos && (
            isUbiquitous
                || (cloudProvider?.localizedCaseInsensitiveContains("icloud") == true)
        )
        let resolvedName: String = {
            if let probedName = probe?.name?.trimmingCharacters(in: .whitespacesAndNewlines),
               !probedName.isEmpty
            {
                return probedName
            }
            return entry.name
        }()

        return LibraryCatalogRow(
            canonicalKey: canonicalKey,
            path: entry.path,
            name: resolvedName,
            kind: resolvedKind,
            isApplePhotos: isApplePhotos,
            isPinned: entry.pinned,
            isCurrentWindow: false,
            isOpenInOtherWindow: isOtherWindow,
            isOffline: isOffline,
            isReadOnly: isReadOnly,
            readOnlyTooltip: isReadOnly
                ? TroveL10n.t("libmgr.badge.readonly", fallback: "只读")
                : nil,
            hasSyncConflict: hasConflict,
            isICloud: isICloud,
            isCatalogDataless: probe?.isCatalogDataless ?? false,
            cloudProviderName: cloudProvider,
            itemCount: probe?.itemCount ?? entry.itemCount,
            folderCount: probe?.folderCount,
            lastOpened: entry.lastOpened
        )
    }

    private func computeUntrackedICloudLibraries(knownRows: [LibraryCatalogRow]) -> [URL] {
        let knownKeys = Set(knownRows.map(\.canonicalKey))
        return appState.discoveredICloudLibraries.filter { url in
            let key = LibraryManagerFormatting.canonicalPathKey(url.path)
            return !knownKeys.contains(key)
        }
    }

    private func sorted(_ rows: [LibraryCatalogRow]) -> [LibraryCatalogRow] {
        rows.sorted { lhs, rhs in
            switch effectiveSortOrder {
            case .lastOpened:
                if lhs.isCurrentWindow != rhs.isCurrentWindow {
                    return lhs.isCurrentWindow
                }
                if lhs.lastOpened != rhs.lastOpened {
                    return lhs.lastOpened > rhs.lastOpened
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .name:
                let cmp = lhs.name.localizedStandardCompare(rhs.name)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.lastOpened > rhs.lastOpened
            case .itemCount:
                if lhs.itemCount != rhs.itemCount {
                    return lhs.itemCount > rhs.itemCount
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
    }

    private var trimmedQueryLower: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var isSearching: Bool {
        !trimmedQueryLower.isEmpty
    }

    private func computePartitionedRows(
        from rows: [LibraryCatalogRow],
        scope: LibraryManagerScope
    ) -> (
        pinned: [LibraryCatalogRow],
        regular: [LibraryCatalogRow],
        flatOrdered: [LibraryCatalogRow]
    ) {
        guard scope != .icloudDiscovered else {
            return (pinned: [], regular: [], flatOrdered: [])
        }
        let matched = rows.filter { row in
            row.matches(scope: scope) && row.matches(queryLower: trimmedQueryLower)
        }
        if isSearching || scope != .all {
            let ordered = sorted(matched)
            return (pinned: [], regular: ordered, flatOrdered: ordered)
        }
        let pinned = sorted(matched.filter(\.isPinned))
        let regular = sorted(matched.filter { !$0.isPinned })
        return (pinned: pinned, regular: regular, flatOrdered: pinned + regular)
    }

    private func preferredSelectionKey(in ordered: [LibraryCatalogRow]) -> String? {
        ordered.first(where: { !$0.isCurrentWindow && $0.canSwitch })?.canonicalKey
            ?? ordered.first?.canonicalKey
    }

    private func selectedRow(in ordered: [LibraryCatalogRow]) -> LibraryCatalogRow? {
        if let key = selectedLibraryKey,
           let match = ordered.first(where: { $0.canonicalKey == key })
        {
            return match
        }
        return ordered.first(where: { !$0.isCurrentWindow && $0.canSwitch }) ?? ordered.first
    }

    private func subtitleText(
        rows: [LibraryCatalogRow],
        pinnedCount: Int,
        orderedCount: Int,
        discoveredICloudCount: Int
    ) -> String {
        if activeScope == .icloudDiscovered {
            return TroveL10n.f("libmgr.subtitle.summary", fallback: "共 %d 个资源库", discoveredICloudCount)
        }
        if activeScope == .all && !isSearching {
            let totalPart = TroveL10n.f("libmgr.subtitle.summary", fallback: "共 %d 个资源库", rows.count)
            if pinnedCount > 0 {
                let pinnedPart = TroveL10n.f("libmgr.subtitle.pinned_fmt", fallback: "%d 个已置顶", pinnedCount)
                return "\(totalPart) · \(pinnedPart)"
            }
            return totalPart
        }
        return TroveL10n.f("libmgr.subtitle.summary", fallback: "共 %d 个资源库", orderedCount)
    }

    private var currentRowMenuConfig: LibraryManagerCurrentRowMenuConfig? {
        guard appState.libHandle != nil else { return nil }
        return LibraryManagerCurrentRowMenuConfig(
            isInPlaceLibrary: appState.isInPlaceLibrary,
            isReconcilingInPlace: appState.isReconcilingInPlace,
            isInPlaceOfflineReadOnly: appState.isInPlaceOfflineReadOnly,
            isTroveManaged: appState.libraryKind == .troveManaged,
            isApplePhotos: appState.isApplePhotosLibrary,
            isWritable: appState.isWritable,
            isICloudLibrary: appState.isICloudLibrary,
            hasConflicts: activeLibraryHasConflicts
        )
    }

    private var currentRowMenuActions: LibraryManagerCurrentRowMenuActions {
        LibraryManagerCurrentRowMenuActions(
            onReconcile: {
                appState.triggerInPlaceRescan()
            },
            onImportApplePhotos: {
                appState.dismissLibraryManagerAndRun {
                    appState.showApplePhotosImportSheet = true
                }
            },
            onCloudMove: {
                appState.dismissLibraryManagerAndRun {
                    appState.openBatchSheet(.cloudMove)
                }
            },
            onSyncSettings: {
                appState.dismissLibraryManagerAndRun {
                    appState.openSettings(tab: .sync)
                }
            }
        )
    }

    // MARK: - Body

    var body: some View {
        let rows = allRows
        let pinnedCount = rows.filter(\.isPinned).count
        let attentionRows = rows.filter(\.needsAttention)
        let attentionCount = attentionRows.count
        let hasAnyConflict = attentionRows.contains(where: \.hasSyncConflict)
        let discoveredICloud = computeUntrackedICloudLibraries(knownRows: rows)
        let filteredDiscoveredICloud = discoveredICloud.filter { url in
            guard isSearching else { return true }
            let terms = trimmedQueryLower.split(separator: " ").map(String.init)
            let haystack = [
                url.deletingPathExtension().lastPathComponent,
                url.path,
                LibraryManagerFormatting.friendlyLocationLabel(for: url.path)
            ]
            .joined(separator: " ")
            .lowercased()
            return terms.allSatisfy { haystack.contains($0) }
        }
        let partitioned = computePartitionedRows(from: rows, scope: activeScope)
        let orderedRows = partitioned.flatOrdered
        let currentSelection = selectedRow(in: orderedRows)
        let showsBottomBar = activeScope != .icloudDiscovered && (!rows.isEmpty || appState.libHandle != nil)

        applyRemoveConfirmation(
            to: applyLibrarySearchable(
                to: NavigationSplitView(columnVisibility: .constant(.all)) {
                    sidebarContent(
                        rows: rows,
                        pinnedCount: pinnedCount,
                        attentionCount: attentionCount,
                        hasAnyConflict: hasAnyConflict,
                        discoveredICloudCount: discoveredICloud.count
                    )
                    .frame(minWidth: 204)
                    .navigationSplitViewColumnWidth(min: 204, ideal: 216, max: 256)
                    .troveToolbarRemoving(.sidebarToggle)
                } detail: {
                    detailColumn(
                        allCount: rows.count,
                        pinnedRows: partitioned.pinned,
                        regularRows: partitioned.regular,
                        orderedRows: orderedRows,
                        discoveredICloud: filteredDiscoveredICloud,
                        selectedRow: currentSelection,
                        showsBottomBar: showsBottomBar
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(TroveGlassTokens.canvasBackground)
                    .navigationTitle(activeScope.title)
                    .navigationSubtitle(
                        subtitleText(
                            rows: rows,
                            pinnedCount: pinnedCount,
                            orderedCount: orderedRows.count,
                            discoveredICloudCount: filteredDiscoveredICloud.count
                        )
                    )
                    .toolbar {
                        directoryToolbar(isSortDisabled: rows.isEmpty)
                    }
                }
                .navigationSplitViewStyle(.balanced)
            )
            .overlay(alignment: .topLeading) {
                LibraryManagerWindowChromeConfigurator()
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
            }
            .background {
                Button(TroveL10n.t("libmgr.search.a11y", fallback: "搜索资源库")) {
                    isSearchPresented = true
                }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0.001)
                .accessibilityHidden(true)
            }
            .frame(
                minWidth: 700,
                idealWidth: 820,
                maxWidth: .infinity,
                minHeight: 480,
                idealHeight: 580,
                maxHeight: .infinity
            )
            .onAppear {
                if selectedLibraryKey == nil {
                    selectedLibraryKey = preferredSelectionKey(in: orderedRows)
                }
                startBackgroundProbingIfNeeded(for: rows)
            }
            .onDisappear {
                probeTask?.cancel()
                probeTask = nil
            }
            .troveOnChange(of: searchText) { _, _ in
                syncSelectionAfterFilterChange()
            }
            .troveOnChange(of: selectedScope) { _, _ in
                syncSelectionAfterFilterChange()
            }
            .onExitCommand {
                if !searchText.isEmpty {
                    searchText = ""
                } else if isSearchPresented {
                    isSearchPresented = false
                } else {
                    WorkspaceWindowManager.shared.closeLibraryManagerWindow()
                }
            }
        )
    }

    @ViewBuilder
    private func applyLibrarySearchable<V: View>(to view: V) -> some View {
        if #available(macOS 14.0, *) {
            view.searchable(
                text: $searchText,
                isPresented: $isSearchPresented,
                placement: .toolbar,
                prompt: Text(TroveL10n.t("libmgr.search.placeholder", fallback: "搜索名称或路径…"))
            )
        } else {
            view.searchable(
                text: $searchText,
                placement: .toolbar,
                prompt: Text(TroveL10n.t("libmgr.search.placeholder", fallback: "搜索名称或路径…"))
            )
        }
    }

    // MARK: - 1. Floating Liquid Glass Source-List Sidebar

    private func sidebarContent(
        rows: [LibraryCatalogRow],
        pinnedCount: Int,
        attentionCount: Int,
        hasAnyConflict: Bool,
        discoveredICloudCount: Int
    ) -> some View {
        applySidebarIconWidth(
            to: List(selection: $selectedScope) {
                Section(TroveL10n.t("libmgr.sidebar.section.libraries", fallback: "资源库")) {
                    sidebarRow(.all, count: rows.count, tint: .accentColor)

                    if pinnedCount > 0 || activeScope == .pinned {
                        sidebarRow(.pinned, count: pinnedCount, tint: .accentColor)
                    }

                    if attentionCount > 0 || activeScope == .attention {
                        sidebarRow(
                            .attention,
                            count: attentionCount,
                            tint: hasAnyConflict ? .red : .orange
                        )
                    }
                }

                if !rows.isEmpty {
                    Section(TroveL10n.t("libmgr.sidebar.section.kinds", fallback: "类型")) {
                        ForEach(LibraryManagerScope.kindScopes) { kindScope in
                            let count = rows.filter { $0.matches(scope: kindScope) }.count
                            if count > 0 || activeScope == kindScope {
                                sidebarRow(kindScope, count: count, tint: kindScope.tintColor)
                            }
                        }
                    }
                }

                if discoveredICloudCount > 0 || activeScope == .icloudDiscovered {
                    Section(TroveL10n.t("libmgr.sidebar.section.icloud", fallback: "iCloud Drive")) {
                        sidebarRow(
                            .icloudDiscovered,
                            count: discoveredICloudCount,
                            tint: .accentColor
                        )
                    }
                }
            }
            .listStyle(.sidebar)
            .controlSize(.regular)
            .environment(\.defaultMinListRowHeight, 28)
        )
        .safeAreaInset(edge: .bottom, spacing: 0) {
            sidebarStatusAnchor(rows: rows)
        }
    }

    private func sidebarRow(
        _ scope: LibraryManagerScope,
        count: Int,
        tint: Color
    ) -> some View {
        let isSelected = activeScope == scope
        return Label {
            Text(scope.title)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.tail)
        } icon: {
            Image(systemName: scope.systemImage)
                .font(.callout)
                .imageScale(.medium)
                .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(tint))
        }
        .badge(count)
        .tag(scope)
    }

    @ViewBuilder
    private func applySidebarIconWidth<V: View>(to view: V) -> some View {
        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            view
                .labelReservedIconWidth(22)
                .labelIconToTitleSpacing(8)
        } else {
            view
        }
        #else
        view
        #endif
    }

    private var activeLibraryStatusDotColor: Color {
        guard appState.libHandle != nil else { return .secondary }
        if activeLibraryHasConflicts { return .red }
        if appState.isInPlaceOfflineReadOnly || !appState.isWritable { return .orange }
        return .green
    }

    private func sidebarStatusAnchor(rows: [LibraryCatalogRow]) -> some View {
        let hasActiveLibrary = appState.libHandle != nil
        let labelTitle = hasActiveLibrary
            ? appState.libraryName
            : TroveL10n.t("settings.sidebar.no_library", fallback: "未打开资源库")

        return VStack(spacing: 0) {
            TroveGlassDivider(inset: 12)

            Button {
                selectActiveLibraryRow(in: rows)
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(activeLibraryStatusDotColor)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)

                    Text(labelTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(appearsActive ? .secondary : .tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 12)
                .frame(height: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasActiveLibrary)
            .help(hasActiveLibrary ? appState.libraryPath : labelTitle)
            .accessibilityLabel(labelTitle)
        }
    }

    // MARK: - 2. Unified Liquid Glass Toolbar

    @ToolbarContentBuilder
    private func directoryToolbar(isSortDisabled: Bool) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            sortToolbarMenu(isDisabled: isSortDisabled)
        }

        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
        #endif

        ToolbarItem(placement: .primaryAction) {
            addLibraryToolbarMenu
        }
    }

    private func sortToolbarMenu(isDisabled: Bool) -> some View {
        Menu {
            ForEach(LibraryManagerSortOrder.allCases) { option in
                sortMenuItem(for: option)
            }
        } label: {
            Label(sortOrder.label, systemImage: "arrow.up.arrow.down")
        }
        .disabled(isDisabled)
        .help(TroveL10n.t("libmgr.toolbar.sort_help", fallback: "排序资源库"))
        .accessibilityLabel(TroveL10n.t("libmgr.sort.label", fallback: "排序方式"))
    }

    @ViewBuilder
    private func sortMenuItem(for option: LibraryManagerSortOrder) -> some View {
        let button = Button {
            sortOrder = option
            previewSortOrder = nil
        } label: {
            if sortOrder == option {
                Label(option.label, systemImage: "checkmark")
            } else {
                Text(option.label)
            }
        }

        button
    }

    private var addLibraryToolbarMenu: some View {
        Menu {
            Button {
                appState.dismissLibraryManagerAndRun {
                    appState.openSetupWizard(.create)
                }
            } label: {
                Label(
                    TroveL10n.t("toolbar.menu.new_lib", fallback: "新建资源库…"),
                    systemImage: "plus.rectangle.on.folder"
                )
            }

            Button {
                appState.dismissLibraryManagerAndRun {
                    appState.openLibraryPanel()
                }
            } label: {
                Label(
                    TroveL10n.t("menu.open_library", fallback: "打开资源库…"),
                    systemImage: "folder.badge.plus"
                )
            }

            Button {
                appState.dismissLibraryManagerAndRun {
                    WorkspaceWindowManager.shared.openLibraryInNewWindowPanel()
                }
            } label: {
                Label(
                    TroveL10n.t("menu.open_library_new_window", fallback: "在新窗口打开资源库…"),
                    systemImage: "macwindow.badge.plus"
                )
            }

            Divider()

            Button {
                appState.dismissLibraryManagerAndRun {
                    appState.openSetupWizard(.mountInPlace)
                }
            } label: {
                Label(
                    TroveL10n.t("toolbar.menu.mount_folder", fallback: "挂载本地文件夹…"),
                    systemImage: "folder.badge.gearshape"
                )
            }

            Button {
                appState.dismissLibraryManagerAndRun {
                    appState.openSetupWizard(.mountApplePhotos)
                }
            } label: {
                Label(
                    TroveL10n.t("toolbar.menu.mount_apple_photos", fallback: "挂载 Apple 照片…"),
                    systemImage: "photo.on.rectangle.angled"
                )
            }

            Button {
                let preselect = (appState.libHandle != nil && appState.libraryKind == .eagleLegacy)
                    ? appState.libraryPath
                    : nil
                appState.dismissLibraryManagerAndRun {
                    appState.openSetupWizard(.migrate(preselectedSource: preselect))
                }
            } label: {
                Label(
                    TroveL10n.t("toolbar.menu.migrate_eagle", fallback: "从 Eagle 迁移…"),
                    systemImage: "arrow.triangle.2.circlepath"
                )
            }
        } label: {
            Label(
                TroveL10n.t("libmgr.toolbar.add_menu", fallback: "添加资源库"),
                systemImage: "plus"
            )
        }
        .help(TroveL10n.t("libmgr.toolbar.add_help", fallback: "新建、打开或挂载资源库"))
        .accessibilityLabel(TroveL10n.t("libmgr.toolbar.add_menu", fallback: "添加资源库"))
    }

    // MARK: - 3. Grounded Directory Canvas & Grouped Inset Sections

    @ViewBuilder
    private func detailColumn(
        allCount: Int,
        pinnedRows: [LibraryCatalogRow],
        regularRows: [LibraryCatalogRow],
        orderedRows: [LibraryCatalogRow],
        discoveredICloud: [URL],
        selectedRow: LibraryCatalogRow?,
        showsBottomBar: Bool
    ) -> some View {
        let canvas = detailCanvas(
            allCount: allCount,
            pinnedRows: pinnedRows,
            regularRows: regularRows,
            orderedRows: orderedRows,
            discoveredICloud: discoveredICloud,
            selectedKey: selectedRow?.canonicalKey
        )
        .troveOnKeyPress(.downArrow) {
            guard activeScope != .icloudDiscovered, !orderedRows.isEmpty else { return .ignored }
            moveSelection(delta: 1, in: orderedRows)
            return .handled
        }
        .troveOnKeyPress(.upArrow) {
            guard activeScope != .icloudDiscovered, !orderedRows.isEmpty else { return .ignored }
            moveSelection(delta: -1, in: orderedRows)
            return .handled
        }

        if showsBottomBar {
            applyBottomActionBar(to: canvas, selectedRow: selectedRow)
        } else {
            canvas
        }
    }

    @ViewBuilder
    private func detailCanvas(
        allCount: Int,
        pinnedRows: [LibraryCatalogRow],
        regularRows: [LibraryCatalogRow],
        orderedRows: [LibraryCatalogRow],
        discoveredICloud: [URL],
        selectedKey: String?
    ) -> some View {
        if activeScope == .icloudDiscovered {
            discoveredICloudCanvas(urls: discoveredICloud)
        } else if allCount == 0 {
            emptyCatalogState
        } else if orderedRows.isEmpty {
            filteredEmptyState
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 20) {
                        if shouldShowCurrentLibraryAlert {
                            currentLibraryAlertStrip
                        }

                        if isSearching {
                            groupedDirectorySection(
                                title: TroveL10n.t("libmgr.section.matches", fallback: "匹配结果"),
                                rows: orderedRows,
                                selectedKey: selectedKey
                            )
                        } else if activeScope == .all {
                            if !pinnedRows.isEmpty {
                                groupedDirectorySection(
                                    title: TroveL10n.t("libmgr.section.pinned", fallback: "置顶"),
                                    rows: pinnedRows,
                                    selectedKey: selectedKey
                                )
                            }
                            if !regularRows.isEmpty {
                                groupedDirectorySection(
                                    title: pinnedRows.isEmpty
                                        ? TroveL10n.t("libmgr.section.all", fallback: "全部资源库")
                                        : TroveL10n.t("libmgr.section.other", fallback: "其他资源库"),
                                    rows: regularRows,
                                    selectedKey: selectedKey
                                )
                            }
                        } else {
                            groupedDirectorySection(
                                title: activeScope.title,
                                rows: orderedRows,
                                selectedKey: selectedKey
                            )
                        }
                    }
                    .frame(maxWidth: 760, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .scrollContentBackground(.hidden)
                .troveSoftVerticalScrollEdges()
                .troveOnChange(of: scrollTrigger) { _, _ in
                    guard let key = selectedLibraryKey else { return }
                    troveWithAnimation(enabled: animationsEnabled, reduceMotion: reduceMotion, TroveMotion.hover) {
                        proxy.scrollTo(key, anchor: .center)
                    }
                }
            }
        }
    }

    private var currentLibraryAlertStrip: some View {
        let isConflict = activeLibraryHasConflicts
        let accent: Color = isConflict ? .red : .orange
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        return HStack(alignment: .center, spacing: 12) {
            Label {
                Text(appState.readOnlyReasonMessage)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: isConflict ? "exclamationmark.triangle.fill" : "lock.fill")
                    .font(.callout)
                    .foregroundStyle(accent)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if isConflict {
                Button(TroveL10n.t("libmgr.action.resolve_conflicts", fallback: "处理同步冲突…")) {
                    appState.dismissLibraryManagerAndRun {
                        appState.openBatchSheet(.syncConflict)
                    }
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 36)
        .background(Color(nsColor: .controlBackgroundColor), in: shape)
        .background(accent.opacity(reduceTransparency ? 0.14 : 0.08), in: shape)
        .overlay(
            shape
                .strokeBorder(
                    (reduceTransparency || contrast == .increased)
                        ? accent.opacity(0.65)
                        : accent.opacity(0.24),
                    lineWidth: contrast == .increased ? 1.25 : 0.5
                )
                .allowsHitTesting(false)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(TroveL10n.t("libmgr.alert.current_issue", fallback: "当前资源库需关注"))
    }

    private func groupedDirectorySection(
        title: String,
        rows: [LibraryCatalogRow],
        selectedKey: String?
    ) -> some View {
        let currentConfig = currentRowMenuConfig
        let currentActions = currentRowMenuActions

        return LibraryManagerGroupedSection(title: title, count: rows.count) {
            LazyVStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 {
                        LibraryManagerSectionDivider()
                    }
                    LibraryManagerRow(
                        row: row,
                        isSelected: row.canonicalKey == selectedKey,
                        animationsEnabled: animationsEnabled,
                        currentMenuConfig: row.isCurrentWindow ? currentConfig : nil,
                        currentMenuActions: row.isCurrentWindow ? currentActions : nil,
                        onSelect: {
                            selectedLibraryKey = row.canonicalKey
                        },
                        onSwitch: {
                            switchToLibrary(row)
                        },
                        onOpenInNewWindow: {
                            openRowInNewWindow(row)
                        },
                        onTogglePin: {
                            appState.togglePinLibrary(path: row.path)
                        },
                        onUpgradeEagle: {
                            let targetPath = row.path
                            appState.dismissLibraryManagerAndRun {
                                appState.openSetupWizard(.migrate(preselectedSource: targetPath))
                            }
                        },
                        onResolveConflicts: {
                            resolveConflicts(for: row)
                        },
                        onRevealInFinder: {
                            NSWorkspace.shared.activateFileViewerSelecting([
                                URL(fileURLWithPath: row.path)
                            ])
                        },
                        onCopyPath: {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(row.path, forType: .string)
                            appState.showToast(TroveL10n.t("stage.toast.copied", fallback: "已复制到剪贴板"))
                        },
                        onRequestRemove: {
                            requestRemove(row)
                        }
                    )
                    .equatable()
                    .id(row.canonicalKey)
                }
            }
        }
    }

    @ViewBuilder
    private func discoveredICloudCanvas(urls: [URL]) -> some View {
        if urls.isEmpty {
            filteredEmptyState
        } else {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 20) {
                    LibraryManagerGroupedSection(
                        title: TroveL10n.t("libmgr.rail.icloud_discovered", fallback: "iCloud Drive 中发现"),
                        count: urls.count
                    ) {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(urls.enumerated()), id: \.element.path) { index, url in
                                if index > 0 {
                                    LibraryManagerSectionDivider()
                                }
                                LibraryManagerDiscoveredICloudRow(
                                    url: url,
                                    animationsEnabled: animationsEnabled,
                                    onOpen: {
                                        let targetPath = url.path
                                        appState.dismissLibraryManagerAndRun {
                                            appState.openLibrary(path: targetPath)
                                        }
                                    },
                                    onOpenInNewWindow: {
                                        let targetPath = url.path
                                        WorkspaceWindowManager.shared.closeLibraryManagerWindow()
                                        WorkspaceWindowManager.shared.openOrFocusLibraryInNewWindow(path: targetPath)
                                    },
                                    onRevealInFinder: {
                                        NSWorkspace.shared.activateFileViewerSelecting([url])
                                    },
                                    onCopyPath: {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(url.path, forType: .string)
                                        appState.showToast(TroveL10n.t("stage.toast.copied", fallback: "已复制到剪贴板"))
                                    }
                                )
                            }
                        }
                    }
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .scrollContentBackground(.hidden)
            .troveSoftVerticalScrollEdges()
        }
    }

    // MARK: - Empty States

    private var emptyCatalogState: some View {
        seamlessEmptyCanvas {
            TroveEmptyStateView {
                Label(
                    TroveL10n.t("libmgr.empty.title", fallback: "尚未添加资源库"),
                    systemImage: "books.vertical"
                )
            } description: {
                Text(TroveL10n.t("libmgr.empty.desc", fallback: "新建原生资源库、打开已有资源库包，或挂载本地文件夹。"))
            } actions: {
                emptyStateActionButtons
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var emptyStateActionButtons: some View {
        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button(TroveL10n.t("toolbar.menu.new_lib", fallback: "新建资源库…")) {
                        appState.dismissLibraryManagerAndRun {
                            appState.openSetupWizard(.create)
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.accentColor)

                    Button(TroveL10n.t("menu.open_library", fallback: "打开资源库…")) {
                        appState.dismissLibraryManagerAndRun {
                            appState.openLibraryPanel()
                        }
                    }
                    .buttonStyle(.glass)

                    Button(TroveL10n.t("toolbar.menu.mount_folder", fallback: "挂载本地文件夹…")) {
                        appState.dismissLibraryManagerAndRun {
                            appState.openSetupWizard(.mountInPlace)
                        }
                    }
                    .buttonStyle(.glass)
                }
            }
        } else {
            legacyEmptyStateActionButtons
        }
        #else
        legacyEmptyStateActionButtons
        #endif
    }

    private var legacyEmptyStateActionButtons: some View {
        HStack(spacing: 8) {
            Button(TroveL10n.t("toolbar.menu.new_lib", fallback: "新建资源库…")) {
                appState.dismissLibraryManagerAndRun {
                    appState.openSetupWizard(.create)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.accentColor)

            Button(TroveL10n.t("menu.open_library", fallback: "打开资源库…")) {
                appState.dismissLibraryManagerAndRun {
                    appState.openLibraryPanel()
                }
            }
            .buttonStyle(.bordered)

            Button(TroveL10n.t("toolbar.menu.mount_folder", fallback: "挂载本地文件夹…")) {
                appState.dismissLibraryManagerAndRun {
                    appState.openSetupWizard(.mountInPlace)
                }
            }
            .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private var filteredEmptyState: some View {
        seamlessEmptyCanvas {
            if isSearching && activeScope == .all {
                TroveEmptyStateView.search(text: searchText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TroveEmptyStateView {
                    Label(
                        TroveL10n.t("libmgr.empty_search.title", fallback: "未找到匹配的资源库"),
                        systemImage: "magnifyingglass"
                    )
                } description: {
                    Text(TroveL10n.t("libmgr.empty_search.desc", fallback: "更改搜索关键词或清除当前筛选条件。"))
                } actions: {
                    Button(TroveL10n.t("libmgr.empty_search.clear", fallback: "清除筛选")) {
                        searchText = ""
                        selectedScope = .all
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func seamlessEmptyCanvas<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let bodyView = content()
        return GeometryReader { proxy in
            applyHiddenScrollEdge(
                to: ScrollView(.vertical, showsIndicators: false) {
                    bodyView
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .scrollDisabled(true)
                .scrollContentBackground(.hidden)
                .troveSoftVerticalScrollEdges()
            )
        }
    }

    @ViewBuilder
    private func applyHiddenScrollEdge<V: View>(to view: V) -> some View {
        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            view.scrollEdgeEffectHidden(true, for: .all)
        } else {
            view
        }
        #else
        view
        #endif
    }

    // MARK: - 4. Floating Bottom Action Bar (.safeAreaBar + Liquid Glass Capsules)

    @ViewBuilder
    private func applyBottomActionBar<V: View>(
        to content: V,
        selectedRow: LibraryCatalogRow?
    ) -> some View {
        #if TROVE_SDK_26
        if #available(macOS 26.0, *), !reduceTransparency {
            content
                .safeAreaBar(edge: .bottom, spacing: 0) {
                    bottomActionBar(selectedRow: selectedRow)
                }
        } else {
            legacyBottomActionBarContainer(content: content, selectedRow: selectedRow)
        }
        #else
        legacyBottomActionBarContainer(content: content, selectedRow: selectedRow)
        #endif
    }

    private func legacyBottomActionBarContainer<V: View>(
        content: V,
        selectedRow: LibraryCatalogRow?
    ) -> some View {
        VStack(spacing: 0) {
            content
            TroveGlassDivider()
            bottomActionBar(selectedRow: selectedRow)
                .background(TroveGlassTokens.canvasBackground)
        }
    }

    @ViewBuilder
    private func bottomActionBar(selectedRow: LibraryCatalogRow?) -> some View {
        let canSwitch = selectedRow?.canSwitch ?? false
        let canOpenNewWin = selectedRow?.canOpenInNewWindow ?? false
        let newWindowButtonTitle = (selectedRow?.isOpenInOtherWindow == true)
            ? TroveL10n.t("libmgr.action.focus_window", fallback: "切换至已打开窗口")
            : TroveL10n.t("libmgr.action.open_new_window", fallback: "在新窗口打开")

        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 8) {
                bottomActionBarRow(
                    selectedRow: selectedRow,
                    newWindowButtonTitle: newWindowButtonTitle,
                    canOpenNewWin: canOpenNewWin,
                    canSwitch: canSwitch
                )
            }
            .controlSize(.regular)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        } else {
            bottomActionBarRow(
                selectedRow: selectedRow,
                newWindowButtonTitle: newWindowButtonTitle,
                canOpenNewWin: canOpenNewWin,
                canSwitch: canSwitch
            )
            .controlSize(.regular)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        #else
        bottomActionBarRow(
            selectedRow: selectedRow,
            newWindowButtonTitle: newWindowButtonTitle,
            canOpenNewWin: canOpenNewWin,
            canSwitch: canSwitch
        )
        .controlSize(.regular)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        #endif
    }

    private func bottomActionBarRow(
        selectedRow: LibraryCatalogRow?,
        newWindowButtonTitle: String,
        canOpenNewWin: Bool,
        canSwitch: Bool
    ) -> some View {
        HStack(spacing: 12) {
            if appState.libHandle != nil {
                currentLibraryBarMenu
            }

            Spacer(minLength: 12)

            trailingBottomActionButtons(
                selectedRow: selectedRow,
                newWindowButtonTitle: newWindowButtonTitle,
                canOpenNewWin: canOpenNewWin,
                canSwitch: canSwitch
            )
        }
    }

    @ViewBuilder
    private var currentLibraryBarMenu: some View {
        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            let shape = Capsule()
            let titlePart = Text(TroveL10n.t("libmgr.bar.current_library", fallback: "当前库"))
            let chevronPart = Text(Image(systemName: "chevron.down"))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            let menu = Menu {
                activeLibraryMenuItems
            } label: {
                Text("\(titlePart) \(chevronPart)")
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .frame(minHeight: 26)
            .contentShape(shape)
            .help(TroveL10n.t("libmgr.bar.current_help", fallback: "当前打开资源库的操作"))
            .accessibilityLabel(TroveL10n.t("libmgr.bar.current_library", fallback: "当前库"))

            if reduceTransparency {
                menu
                    .background(Color(nsColor: .controlBackgroundColor), in: shape)
                    .overlay(
                        shape
                            .strokeBorder(
                                Color(nsColor: .separatorColor),
                                lineWidth: contrast == .increased ? 1.5 : 1.0
                            )
                            .allowsHitTesting(false)
                    )
            } else {
                menu.glassEffect(.regular.interactive(), in: .capsule)
            }
        } else {
            legacyCurrentLibraryBarMenu
        }
        #else
        legacyCurrentLibraryBarMenu
        #endif
    }

    private var legacyCurrentLibraryBarMenu: some View {
        Menu(TroveL10n.t("libmgr.bar.current_library", fallback: "当前库")) {
            activeLibraryMenuItems
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .fixedSize()
        .help(TroveL10n.t("libmgr.bar.current_help", fallback: "当前打开资源库的操作"))
        .accessibilityLabel(TroveL10n.t("libmgr.bar.current_library", fallback: "当前库"))
    }

    @ViewBuilder
    private var activeLibraryMenuItems: some View {
        let hasConflicts = activeLibraryHasConflicts
        let isApplePhotos = appState.isApplePhotosLibrary

        if hasConflicts {
            Button {
                appState.dismissLibraryManagerAndRun {
                    appState.openBatchSheet(.syncConflict)
                }
            } label: {
                Label(
                    TroveL10n.t("libmgr.action.resolve_conflicts", fallback: "处理同步冲突…"),
                    systemImage: "exclamationmark.triangle"
                )
            }
            Divider()
        }

        if appState.isInPlaceLibrary {
            let reconcileTitle: String = {
                if appState.isReconcilingInPlace {
                    return TroveL10n.t("toolbar.menu.reconciling", fallback: "正在扫描对账…")
                }
                if isApplePhotos {
                    return TroveL10n.t("libmgr.action.sync_apple_photos", fallback: "立即同步 Apple 照片")
                }
                return TroveL10n.t("toolbar.menu.reconcile_now", fallback: "立即扫描对账")
            }()

            Button {
                appState.triggerInPlaceRescan()
            } label: {
                Label(reconcileTitle, systemImage: "arrow.clockwise")
            }
            .disabled(appState.isReconcilingInPlace)

            if !isApplePhotos {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([
                        URL(fileURLWithPath: appState.libraryPath)
                    ])
                } label: {
                    Label(
                        TroveL10n.t("sidebar.lib.reveal_root", fallback: "在 Finder 中显示根目录"),
                        systemImage: "folder"
                    )
                }
                .disabled(appState.isInPlaceOfflineReadOnly)
            }

            Divider()
        } else if appState.libraryKind == .eagleLegacy {
            Button {
                let sourcePath = appState.libraryPath
                appState.dismissLibraryManagerAndRun {
                    appState.openSetupWizard(.migrate(preselectedSource: sourcePath))
                }
            } label: {
                Label(
                    TroveL10n.t("sidebar.lib.upgrade_eagle", fallback: "一键升级当前库为 .trovelib…"),
                    systemImage: "sparkles"
                )
            }

            Divider()
        }

        if appState.libraryKind == .troveManaged && !isApplePhotos {
            Button {
                appState.dismissLibraryManagerAndRun {
                    appState.showApplePhotosImportSheet = true
                }
            } label: {
                Label(
                    TroveL10n.t("toolbar.menu.import_apple_photos", fallback: "从 Apple 照片导入相簿…"),
                    systemImage: "square.and.arrow.down.on.square"
                )
            }
            .disabled(!appState.isWritable)

            Button {
                appState.dismissLibraryManagerAndRun {
                    appState.openBatchSheet(.cloudMove)
                }
            } label: {
                Label(
                    appState.isICloudLibrary
                        ? TroveL10n.t("icloud.action.move_to_local", fallback: "移回本地磁盘…")
                        : TroveL10n.t("icloud.action.move_to_icloud", fallback: "移至 iCloud Drive…"),
                    systemImage: appState.isICloudLibrary ? "internaldrive" : "icloud.and.arrow.up"
                )
            }
            .disabled(hasConflicts)

            Divider()
        }

        Button {
            appState.dismissLibraryManagerAndRun {
                appState.openSettings(tab: .sync)
            }
        } label: {
            Label(
                TroveL10n.t("icloud.action.sync_settings", fallback: "iCloud 与同步设置…"),
                systemImage: "icloud"
            )
        }
    }

    @ViewBuilder
    private func trailingBottomActionButtons(
        selectedRow: LibraryCatalogRow?,
        newWindowButtonTitle: String,
        canOpenNewWin: Bool,
        canSwitch: Bool
    ) -> some View {
        #if TROVE_SDK_26
        if #available(macOS 26.0, *), !reduceTransparency {
            HStack(spacing: 8) {
                Button(newWindowButtonTitle) {
                    if let row = selectedRow, row.canOpenInNewWindow {
                        openRowInNewWindow(row)
                    }
                }
                .buttonStyle(.glass)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canOpenNewWin)

                Button(TroveL10n.t("libmgr.action.switch", fallback: "切换资源库")) {
                    if let row = selectedRow, row.canSwitch {
                        switchToLibrary(row)
                    }
                }
                .buttonStyle(.glassProminent)
                .tint(.accentColor)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSwitch)
            }
        } else {
            legacyTrailingBottomActionButtons(
                selectedRow: selectedRow,
                newWindowButtonTitle: newWindowButtonTitle,
                canOpenNewWin: canOpenNewWin,
                canSwitch: canSwitch
            )
        }
        #else
        legacyTrailingBottomActionButtons(
            selectedRow: selectedRow,
            newWindowButtonTitle: newWindowButtonTitle,
            canOpenNewWin: canOpenNewWin,
            canSwitch: canSwitch
        )
        #endif
    }

    private func legacyTrailingBottomActionButtons(
        selectedRow: LibraryCatalogRow?,
        newWindowButtonTitle: String,
        canOpenNewWin: Bool,
        canSwitch: Bool
    ) -> some View {
        HStack(spacing: 8) {
            Button(newWindowButtonTitle) {
                if let row = selectedRow, row.canOpenInNewWindow {
                    openRowInNewWindow(row)
                }
            }
            .buttonStyle(.bordered)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!canOpenNewWin)

            Button(TroveL10n.t("libmgr.action.switch", fallback: "切换资源库")) {
                if let row = selectedRow, row.canSwitch {
                    switchToLibrary(row)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.accentColor)
            .keyboardShortcut(.defaultAction)
            .disabled(!canSwitch)
        }
    }

    // MARK: - Non-Destructive Remove Confirmation (macOS 27 item-driven + 13–26 fallback)

    @ViewBuilder
    private func applyRemoveConfirmation<V: View>(to view: V) -> some View {
        #if TROVE_SDK_27
        if #available(macOS 27.0, *) {
            view.confirmationDialog(
                pendingRemoveItem?.kind == .inPlaceFolder
                    ? "要取消挂载原位文件夹“\(pendingRemoveItem?.name ?? "")”吗？"
                    : TroveL10n.f(
                        "libmgr.remove.title",
                        fallback: "要将“%@”从资源库列表中移除吗？",
                        pendingRemoveItem?.name ?? ""
                    ),
                item: $pendingRemoveItem,
                titleVisibility: .visible,
                actions: { item in
                    if item.kind == .inPlaceFolder {
                        Button("仅取消挂载（保留索引缓存）") {
                            confirmRemove(path: item.path, removeDerivedIndex: false)
                        }
                        Button("取消挂载并清理衍生索引", role: .destructive) {
                            confirmRemove(path: item.path, removeDerivedIndex: true)
                        }
                    } else {
                        Button(TroveL10n.t("libmgr.remove.confirm", fallback: "从列表中移除"), role: .destructive) {
                            confirmRemove(path: item.path, removeDerivedIndex: false)
                        }
                    }
                    Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
                },
                message: { item in
                    if item.kind == .inPlaceFolder {
                        Text("你的原始磁盘文件夹和文件绝对不会被修改或删除；取消挂载后会从原位注册表中移除，下次启动不会自动恢复。")
                    } else {
                        Text(TroveL10n.t("libmgr.remove.message", fallback: "磁盘上的资源库文件不会被删除，随时可重新打开。"))
                    }
                }
            )
        } else {
            applyLegacyRemoveConfirmation(to: view)
        }
        #else
        applyLegacyRemoveConfirmation(to: view)
        #endif
    }

    private func applyLegacyRemoveConfirmation<V: View>(to view: V) -> some View {
        view.confirmationDialog(
            legacyRemoveTarget?.kind == .inPlaceFolder
                ? "要取消挂载原位文件夹“\(legacyRemoveTarget?.name ?? "")”吗？"
                : TroveL10n.f(
                    "libmgr.remove.title",
                    fallback: "要将“%@”从资源库列表中移除吗？",
                    legacyRemoveTarget?.name ?? ""
                ),
            isPresented: $isLegacyRemoveConfirmPresented,
            titleVisibility: .visible
        ) {
            if let target = legacyRemoveTarget, target.kind == .inPlaceFolder {
                Button("仅取消挂载（保留索引缓存）") {
                    confirmRemove(path: target.path, removeDerivedIndex: false)
                    legacyRemoveTarget = nil
                }
                Button("取消挂载并清理衍生索引", role: .destructive) {
                    confirmRemove(path: target.path, removeDerivedIndex: true)
                    legacyRemoveTarget = nil
                }
            } else {
                Button(TroveL10n.t("libmgr.remove.confirm", fallback: "从列表中移除"), role: .destructive) {
                    if let target = legacyRemoveTarget {
                        confirmRemove(path: target.path, removeDerivedIndex: false)
                    }
                    legacyRemoveTarget = nil
                }
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                legacyRemoveTarget = nil
            }
        } message: {
            if legacyRemoveTarget?.kind == .inPlaceFolder {
                Text("你的原始磁盘文件夹和文件绝对不会被修改或删除；取消挂载后会从原位注册表中移除，下次启动不会自动恢复。")
            } else {
                Text(TroveL10n.t("libmgr.remove.message", fallback: "磁盘上的资源库文件不会被删除，随时可重新打开。"))
            }
        }
    }

    // MARK: - Actions & Async Probing

    private func selectActiveLibraryRow(in rows: [LibraryCatalogRow]) {
        let activeKey = activeCanonicalKey
        guard !activeKey.isEmpty else { return }
        if activeScope != .all {
            let matchesCurrentScope = rows.first(where: { $0.canonicalKey == activeKey })?.matches(scope: activeScope) ?? false
            if !matchesCurrentScope {
                selectedScope = .all
            }
        }
        if isSearching {
            let matchesSearch = rows.first(where: { $0.canonicalKey == activeKey })?.matches(queryLower: trimmedQueryLower) ?? false
            if !matchesSearch {
                searchText = ""
            }
        }
        selectedLibraryKey = activeKey
        scrollTrigger &+= 1
    }

    private func switchToLibrary(_ row: LibraryCatalogRow) {
        guard row.canSwitch else { return }
        let targetPath = row.path
        appState.dismissLibraryManagerAndRun {
            appState.openLibrary(path: targetPath)
        }
    }

    private func openRowInNewWindow(_ row: LibraryCatalogRow) {
        guard row.canOpenInNewWindow else { return }
        let targetPath = row.path
        WorkspaceWindowManager.shared.closeLibraryManagerWindow()
        WorkspaceWindowManager.shared.openOrFocusLibraryInNewWindow(path: targetPath)
    }

    private func resolveConflicts(for row: LibraryCatalogRow) {
        if row.isCurrentWindow {
            appState.dismissLibraryManagerAndRun {
                appState.openBatchSheet(.syncConflict)
            }
            return
        }
        let targetPath = row.path
        appState.dismissLibraryManagerAndRun {
            appState.openLibrary(path: targetPath) { ok in
                if ok {
                    appState.openBatchSheet(.syncConflict)
                }
            }
        }
    }

    private func requestRemove(_ row: LibraryCatalogRow) {
        let item = PendingRemoveLibraryItem(id: row.canonicalKey, path: row.path, name: row.name, kind: row.kind)
        #if TROVE_SDK_27
        if #available(macOS 27.0, *) {
            pendingRemoveItem = item
        } else {
            legacyRemoveTarget = item
            isLegacyRemoveConfirmPresented = true
        }
        #else
        legacyRemoveTarget = item
        isLegacyRemoveConfirmPresented = true
        #endif
    }

    private func confirmRemove(path: String, removeDerivedIndex: Bool = false) {
        let removedKey = LibraryManagerFormatting.canonicalPathKey(path)
        appState.removeRecentLibrary(
            path: path,
            unregisterInPlace: true,
            removeDerivedIndex: removeDerivedIndex
        )
        if selectedLibraryKey == removedKey {
            selectedLibraryKey = nil
            syncSelectionAfterFilterChange()
        }
    }

    private func syncSelectionAfterFilterChange() {
        let ordered = computePartitionedRows(from: allRows, scope: activeScope).flatOrdered
        guard !ordered.isEmpty else {
            selectedLibraryKey = nil
            return
        }
        if let key = selectedLibraryKey,
           ordered.contains(where: { $0.canonicalKey == key })
        {
            return
        }
        selectedLibraryKey = preferredSelectionKey(in: ordered)
    }

    private func moveSelection(delta: Int, in ordered: [LibraryCatalogRow]) {
        guard !ordered.isEmpty else { return }
        let effectiveKey = selectedRow(in: ordered)?.canonicalKey
        let currentIdx = ordered.firstIndex(where: { $0.canonicalKey == effectiveKey }) ?? 0
        let nextIdx = max(0, min(ordered.count - 1, currentIdx + delta))
        selectedLibraryKey = ordered[nextIdx].canonicalKey
        scrollTrigger &+= 1
    }

    private func startBackgroundProbingIfNeeded(for rows: [LibraryCatalogRow]) {
        guard enableAsyncProbing else { return }
        probeTask?.cancel()
        let targets: [(key: String, path: String)] = rows.compactMap { row in
            guard !row.isCurrentWindow else { return nil }
            if probedByKey[row.canonicalKey] != nil || initialProbeResults[row.canonicalKey] != nil {
                return nil
            }
            return (row.canonicalKey, row.path)
        }
        guard !targets.isEmpty else { return }

        let stateDir = TrovePaths.stateRoot().path
        probeTask = Task { @MainActor in
            for await (key, result) in Self.runBoundedProbes(targets: targets, stateDir: stateDir) {
                if Task.isCancelled { break }
                probedByKey[key] = result
                if result.exists {
                    appState.applyLibraryProbeResult(result)
                }
            }
        }
    }

    private nonisolated static func runBoundedProbes(
        targets: [(key: String, path: String)],
        stateDir: String
    ) -> AsyncStream<(String, LibraryProbeResult)> {
        AsyncStream { continuation in
            let producer = Task.detached(priority: .utility) {
                let maxConcurrent = 4
                await withTaskGroup(of: (String, LibraryProbeResult?).self) { group in
                    var iterator = targets.makeIterator()
                    for _ in 0..<maxConcurrent {
                        guard let next = iterator.next() else { break }
                        group.addTask {
                            if Task.isCancelled { return (next.key, nil) }
                            let res = TroveLibraryHandle.probeLibrary(path: next.path, stateDir: stateDir)
                            return (next.key, res)
                        }
                    }

                    for await (key, result) in group {
                        if Task.isCancelled { break }
                        if let result {
                            continuation.yield((key, result))
                        }
                        if let next = iterator.next() {
                            group.addTask {
                                if Task.isCancelled { return (next.key, nil) }
                                let res = TroveLibraryHandle.probeLibrary(path: next.path, stateDir: stateDir)
                                return (next.key, res)
                            }
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                producer.cancel()
            }
        }
    }
}

// MARK: - Window Chrome Configurator (Unified macOS 27 Chrome, Non-Collapsible Sidebar, Zero Retain Cycles)

private struct LibraryManagerWindowChromeConfigurator: NSViewRepresentable {
    final class Coordinator {
        weak var configuredWindow: NSWindow?
    }

    private final class ConfigView: NSView {
        var onAttach: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                onAttach?(window)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = ConfigView()
        let coordinator = context.coordinator
        view.onAttach = { [weak coordinator] window in
            guard let coordinator else { return }
            Self.applyChrome(window, coordinator: coordinator)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window {
            Self.applyChrome(window, coordinator: context.coordinator)
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.configuredWindow = nil
    }

    @MainActor
    private static func applyChrome(_ window: NSWindow, coordinator: Coordinator) {
        guard coordinator.configuredWindow !== window else { return }
        coordinator.configuredWindow = window

        // Never mutate offscreen borderless verification windows.
        guard window.styleMask.contains(.titled) else { return }

        WorkspaceWindowManager.shared.registerLibraryManagerWindow(window)

        if let rootVC = window.contentViewController {
            lockAndHarmonizeSplitViews(from: rootVC)
        }

        window.backgroundColor = TroveGlassTokens.canvasNSColor

        if !window.styleMask.contains(.resizable) {
            window.styleMask.insert(.resizable)
        }
        if window.titlebarSeparatorStyle != .none {
            window.titlebarSeparatorStyle = .none
        }
        if window.toolbarStyle != .unified {
            window.toolbarStyle = .unified
        }
        window.contentMinSize = NSSize(width: 700, height: 480)

        DispatchQueue.main.async { [weak window] in
            guard let win = window, let vc = win.contentViewController else { return }
            lockAndHarmonizeSplitViews(from: vc)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak window] in
            guard let win = window, let vc = win.contentViewController else { return }
            lockAndHarmonizeSplitViews(from: vc)
        }
    }

    @MainActor
    private static func lockAndHarmonizeSplitViews(from vc: NSViewController, depth: Int = 0) {
        guard depth < 8 else { return }
        if let svc = vc as? NSSplitViewController {
            for (idx, item) in svc.splitViewItems.enumerated() {
                if item.titlebarSeparatorStyle != .none {
                    item.titlebarSeparatorStyle = .none
                }
                if idx == 0 {
                    if item.canCollapse {
                        item.canCollapse = false
                    }
                    if item.isCollapsed {
                        item.isCollapsed = false
                    }
                    if item.minimumThickness < 204 {
                        item.minimumThickness = 204
                    }
                    if item.maximumThickness == NSSplitViewItem.unspecifiedDimension || item.maximumThickness > 256 {
                        item.maximumThickness = 256
                    }
                    if item.automaticMaximumThickness < 256 {
                        item.automaticMaximumThickness = 256
                    }
                    if svc.splitView.arrangedSubviews.count >= 2 {
                        let currentWidth = svc.splitView.arrangedSubviews[0].frame.width
                        if currentWidth < 204 {
                            svc.splitView.setPosition(216, ofDividerAt: 0)
                        }
                    }
                    normalizeSidebarTableDensity(in: item.viewController.view)
                }
            }
        }
        for child in vc.children {
            lockAndHarmonizeSplitViews(from: child, depth: depth + 1)
        }
    }

    @MainActor
    private static func normalizeSidebarTableDensity(in root: NSView, depth: Int = 0) {
        guard depth < 12 else { return }
        if let table = root as? NSTableView {
            if table.rowSizeStyle != .medium {
                table.rowSizeStyle = .medium
            }
        }
        for sub in root.subviews {
            normalizeSidebarTableDensity(in: sub, depth: depth + 1)
        }
    }
}
