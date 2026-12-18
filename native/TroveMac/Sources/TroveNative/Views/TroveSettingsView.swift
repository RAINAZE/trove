import AppKit
import Foundation
import SwiftUI

// MARK: - Pure-Swift Settings Search Query EnvironmentKey (Zero @Entry Macro)

private struct SettingsSearchQueryKey: EnvironmentKey {
    static let defaultValue: String = ""
}

extension EnvironmentValues {
    var settingsSearchQuery: String {
        get { self[SettingsSearchQueryKey.self] }
        set { self[SettingsSearchQueryKey.self] = newValue }
    }
}

// MARK: - Unified macOS Native Settings Window (`TroveSettingsView`)

struct TroveSettingsView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var sheetRouter: SheetRouterStore
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var ingest: IngestManager

    @ViewState private var searchQuery: String = ""
    @ViewState private var hasConfiguredMCPClient: Bool = false
    @FocusState private var isSearchFocused: Bool

    init(appState: AppState) {
        self.appState = appState
        self._sheetRouter = ObservedObject(wrappedValue: appState.sheetRouter)
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        let activeIngest = WorkspaceWindowManager.shared.sharedHTTPIngestManager ?? appState.ingestManager
        self._ingest = ObservedObject(wrappedValue: activeIngest)
    }

    private var isSearching: Bool {
        !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var filteredTabs: [SettingsTab] {
        SettingsTab.allCases.filter { $0.matches(query: searchQuery) }
    }

    private var appVersionLabel: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        if let short, !short.isEmpty {
            return "Trove \(short)"
        }
        return "Trove"
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            sidebarContent
                .frame(minWidth: 204)
                .navigationSplitViewColumnWidth(min: 204, ideal: 222, max: 256)
                .troveToolbarRemoving(.sidebarToggle)
        } detail: {
            detailContent
                .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(appState.selectedSettingsTab.title)
        }
        .navigationSplitViewStyle(.balanced)
        .overlay(alignment: .topLeading) {
            ZStack {
                SettingsWindowChromeConfigurator()
                Button("") {
                    isSearchFocused = true
                }
                .keyboardShortcut("f", modifiers: .command)
                .focusable(false)
                .opacity(0.001)
                .accessibilityHidden(true)
            }
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
        }
        .troveOnKeyPress(.escape) {
            if !searchQuery.isEmpty {
                searchQuery = ""
                return .handled
            }
            if isSearchFocused {
                isSearchFocused = false
                return .handled
            }
            return .ignored
        }
        .frame(
            minWidth: 740,
            idealWidth: 880,
            maxWidth: .infinity,
            minHeight: 660,
            idealHeight: 700,
            maxHeight: .infinity
        )
        .task(id: appState.selectedSettingsTab) {
            let configured = await Task.detached(priority: .utility) {
                MCPClientKind.allCases.contains { MCPConfigManager.hasTroveServerEntry(client: $0) }
            }.value
            guard !Task.isCancelled else { return }
            hasConfiguredMCPClient = configured
        }
    }

    // MARK: - Persistent Sidebar

    private var sidebarContent: some View {
        let animationsEnabled = appState.displayOptions.enableAnimations

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                VStack(alignment: .leading, spacing: 2) {
                    Text(TroveL10n.t("settings.window.title", fallback: "设置"))
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Text(appVersionLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 8)

            Divider().padding(.horizontal, 12)

            SettingsSidebarSearchField(
                searchQuery: $searchQuery,
                isSearchFocused: $isSearchFocused,
                onSubmit: {
                    guard let first = filteredTabs.first else { return }
                    if !filteredTabs.contains(appState.selectedSettingsTab) { appState.selectedSettingsTab = first }
                    isSearchFocused = false
                }
            )
            .troveOnChange(of: searchQuery) { _, _ in
                let matches = filteredTabs
                if !matches.isEmpty && !matches.contains(appState.selectedSettingsTab) {
                    appState.selectedSettingsTab = matches[0]
                }
            }

            if isSearching && filteredTabs.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "magnifyingglass")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                    Text(TroveL10n.t("settings.search.empty", fallback: "未找到匹配的设置项"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(TroveL10n.t("search.clear", fallback: "清空搜索")) {
                        searchQuery = ""
                        isSearchFocused = true
                    }
                    .controlSize(.small)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        if isSearching {
                            VStack(spacing: 2) {
                                ForEach(filteredTabs) { tab in
                                    SettingsSidebarRow(
                                        tab: tab,
                                        isSelected: appState.selectedSettingsTab == tab,
                                        status: statusIndicator(for: tab),
                                        animationsEnabled: animationsEnabled
                                    ) {
                                        if appState.selectedSettingsTab != tab {
                                            appState.selectedSettingsTab = tab
                                        }
                                    }
                                    .equatable()
                                }
                            }
                        } else {
                            ForEach(SettingsGroup.allCases) { group in
                                let items = SettingsTab.allCases.filter { $0.group == group }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(group.title)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 10)
                                        .padding(.bottom, 2)

                                    ForEach(items) { tab in
                                        SettingsSidebarRow(
                                            tab: tab,
                                            isSelected: appState.selectedSettingsTab == tab,
                                            status: statusIndicator(for: tab),
                                            animationsEnabled: animationsEnabled
                                        ) {
                                            if appState.selectedSettingsTab != tab {
                                                appState.selectedSettingsTab = tab
                                            }
                                        }
                                        .equatable()
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 2)
                    .padding(.bottom, 10)
                }
                .troveSoftVerticalScrollEdges()
            }

            Divider().padding(.horizontal, 12)

            HStack(spacing: 6) {
                Circle()
                    .fill(appState.libHandle != nil ? Color.green : Color.secondary.opacity(0.42))
                    .frame(width: 6, height: 6)
                Text(appState.libHandle != nil ? appState.libraryName : TroveL10n.t("settings.sidebar.no_library", fallback: "未打开资源库"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if appState.libHandle != nil {
                    LibraryKindBadge(kind: appState.libraryKind, compact: true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .troveGlassPanel(edge: .leading)
    }

    private func statusIndicator(for tab: SettingsTab) -> SettingsServiceStatus? {
        switch tab {
        case .ingest:
            switch ingest.serverState {
            case .running(_, let isFallback):
                return isFallback ? .fallbackPort : .running
            case .failed:
                return .failed
            case .stopped:
                return nil
            }
        case .mcp:
            return hasConfiguredMCPClient ? .configured : nil
        case .sync:
            if appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty {
                return .conflict
            }
            return (appState.isFileProviderCloudLibrary || appState.isICloudLibrary) ? .cloud : nil
        default:
            return nil
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        Group {
            switch appState.selectedSettingsTab {
            case .general:
                GeneralSettingsPane(appState: appState)
            case .browsing:
                BrowsingSettingsPane(appState: appState)
            case .intelligence:
                IntelligenceSettingsPane(appState: appState, models: appState.aiModels)
            case .ingest:
                IngestSettingsTab(appState: appState)
            case .mcp:
                MCPSettingsTab(appState: appState)
            case .sync:
                ICloudSettingsTab(appState: appState)
            }
        }
        .id(appState.windowSessionId)
        .environment(\.settingsSearchQuery, filteredTabs.isEmpty ? "" : searchQuery)
    }
}

// MARK: - Sidebar Search Field

private struct SettingsSidebarSearchField: View {
    @Binding var searchQuery: String
    var isSearchFocused: FocusState<Bool>.Binding
    let onSubmit: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(isSearchFocused.wrappedValue ? Color.accentColor : Color.secondary)
            TextField(
                TroveL10n.t("settings.search.placeholder", fallback: "搜索设置…"),
                text: $searchQuery
            )
            .textFieldStyle(.plain)
            .font(.caption)
            .focused(isSearchFocused)
            .troveNoFocusRing()
            .accessibilityLabel(TroveL10n.t("settings.search.placeholder", fallback: "搜索设置…"))
            .onSubmit(onSubmit)
            if !searchQuery.isEmpty {
                let clearLabel = TroveL10n.t("search.clear", fallback: "清空搜索")
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(clearLabel)
                .accessibilityLabel(clearLabel)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, searchQuery.isEmpty ? 8 : 2)
        .frame(minHeight: 28)
        .background(
            isSearchFocused.wrappedValue ? TroveGlassTokens.inputWellFocusedFill : TroveGlassTokens.inputWellFill,
            in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
        )
        .troveFocusHairline(
            isFocused: isSearchFocused.wrappedValue,
            cornerRadius: TroveGlassTokens.controlRadius,
            idleBorder: TroveGlassTokens.specularBorder
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

// MARK: - Sidebar Row

extension SettingsTab {
    var accentTint: Color {
        switch self {
        case .general: return .secondary
        case .browsing: return .blue
        case .intelligence: return .purple
        case .ingest: return .teal
        case .mcp: return .orange
        case .sync: return .cyan
        }
    }
}

private enum SettingsServiceStatus {
    case running, fallbackPort, failed, configured, conflict, cloud

    var title: String {
        switch self {
        case .running: return TroveL10n.t("settings.status.running", fallback: "采集服务正在运行")
        case .fallbackPort: return TroveL10n.t("settings.status.fallback", fallback: "采集服务正在使用备用端口")
        case .failed: return TroveL10n.t("settings.status.failed", fallback: "采集服务启动失败")
        case .configured: return TroveL10n.t("settings.status.configured", fallback: "已配置 MCP 客户端")
        case .conflict: return TroveL10n.t("settings.status.conflict", fallback: "存在同步冲突")
        case .cloud: return TroveL10n.t("settings.status.cloud", fallback: "云端资源库")
        }
    }

    var icon: String {
        switch self {
        case .running, .configured: return "checkmark.circle.fill"
        case .fallbackPort, .failed, .conflict: return "exclamationmark.triangle.fill"
        case .cloud: return "icloud.fill"
        }
    }

    var tint: Color {
        switch self {
        case .running, .configured: return .green
        case .fallbackPort, .failed: return .orange
        case .conflict: return .red
        case .cloud: return .blue
        }
    }
}

private struct SettingsSidebarRow: View, Equatable {
    let tab: SettingsTab
    let isSelected: Bool
    let status: SettingsServiceStatus?
    var animationsEnabled: Bool = true
    let action: () -> Void

    static func == (lhs: SettingsSidebarRow, rhs: SettingsSidebarRow) -> Bool {
        lhs.tab == rhs.tab
            && lhs.isSelected == rhs.isSelected
            && lhs.status == rhs.status
            && lhs.animationsEnabled == rhs.animationsEnabled
    }

    @ViewState private var isHovered: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)

        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: tab.sfSymbol)
                    .font(.system(size: 13, weight: .medium))
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(tab == .general ? (isSelected ? Color.accentColor : Color.secondary) : tab.accentTint)
                    .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                Text(tab.title)
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                if let status {
                    Image(systemName: status.icon)
                        .font(.caption)
                        .foregroundStyle(status.tint)
                        .help(status.title)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: TroveGlassTokens.sidebarRowHeight, alignment: .leading)
            .background(
                isSelected ? TroveGlassTokens.rowSelectedFill : (isHovered ? TroveGlassTokens.rowHoverFill : Color.clear),
                in: shape
            )
            .contentShape(shape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
        .accessibilityLabel(tab.title)
        .accessibilityValue(status?.title ?? "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Settings Window Chrome Configurator

private struct SettingsWindowChromeConfigurator: NSViewRepresentable {
    final class Coordinator {
        weak var configuredWindow: NSWindow?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> TroveSafeWindowObserverView {
        let v = TroveSafeWindowObserverView(frame: .zero)
        let coordinator = context.coordinator
        v.onWindowChanged = { [weak coordinator] win in
            guard let coordinator else { return }
            if let win {
                Self.applyChrome(win, coordinator: coordinator)
            } else {
                coordinator.configuredWindow = nil
            }
        }
        return v
    }

    func updateNSView(_ nsView: TroveSafeWindowObserverView, context: Context) {
        if let win = nsView.liveWindow {
            Self.applyChrome(win, coordinator: context.coordinator)
        } else {
            context.coordinator.configuredWindow = nil
        }
    }

    static func dismantleNSView(_ nsView: TroveSafeWindowObserverView, coordinator: Coordinator) {
        nsView.teardownObserver()
        coordinator.configuredWindow = nil
    }

    @MainActor
    private static func applyChrome(_ win: NSWindow, coordinator: Coordinator) {
        guard coordinator.configuredWindow !== win else { return }
        coordinator.configuredWindow = win

        guard win.styleMask.contains(.titled) else { return }

        if let rootVC = win.contentViewController {
            lockAndHarmonizeSplitViews(from: rootVC)
        }
        if !win.styleMask.contains(.resizable) { win.styleMask.insert(.resizable) }
        if win.titlebarSeparatorStyle != .none { win.titlebarSeparatorStyle = .none }
        if win.toolbarStyle != .unified { win.toolbarStyle = .unified }
        win.contentMinSize = NSSize(width: 740, height: 660)

        let currentContent = win.contentRect(forFrameRect: win.frame)
        if currentContent.width < 760 || currentContent.height < 660 {
            let targetContent = NSSize(width: max(880, currentContent.width), height: max(700, currentContent.height))
            let newFrameSize = win.frameRect(forContentRect: NSRect(origin: .zero, size: targetContent)).size
            var frame = win.frame
            let topY = frame.maxY
            frame.size = newFrameSize
            frame.origin.y = topY - newFrameSize.height
            win.setFrame(frame, display: true)
        }

        DispatchQueue.main.async { [weak win] in
            guard let w = win else { return }
            if let vc = w.contentViewController {
                lockAndHarmonizeSplitViews(from: vc)
            }
            // Prevent AppKit from auto-focusing the sidebar search field on initial window open.
            if w.firstResponder is NSTextView || w.firstResponder is NSTextField {
                w.makeFirstResponder(nil)
            }
        }
    }

    @MainActor
    private static func lockAndHarmonizeSplitViews(from vc: NSViewController, depth: Int = 0) {
        guard depth < 8 else { return }
        if let svc = vc as? NSSplitViewController {
            for (idx, item) in svc.splitViewItems.enumerated() {
                if item.titlebarSeparatorStyle != .none { item.titlebarSeparatorStyle = .none }
                if idx == 0 {
                    if item.canCollapse { item.canCollapse = false }
                    if item.isCollapsed { item.isCollapsed = false }
                }
            }
        }
        for child in vc.children {
            lockAndHarmonizeSplitViews(from: child, depth: depth + 1)
        }
    }
}

// MARK: - Shared Lightweight Helpers for Native Grouped Forms

@MainActor
enum TroveSettingsHelpers {
    static func abbreviatedPath(_ path: String) -> String {
        TroveViewFormatters.abbreviatedPath(path)
    }

    static func bringMainLibraryWindowToFront(for sessionId: UUID? = nil) {
        let mgr = WorkspaceWindowManager.shared
        let targetId = sessionId ?? mgr.activeSessionId
        if let targetWin = mgr.window(for: targetId) {
            if targetWin.isMiniaturized { targetWin.deminiaturize(nil) }
            targetWin.makeKeyAndOrderFront(nil)
            NSApp.troveActivate()
            return
        }
        if let mainWin = mgr.existingMainLibraryWindow(includeMiniaturized: true) {
            if mainWin.isMiniaturized { mainWin.deminiaturize(nil) }
            mainWin.makeKeyAndOrderFront(nil)
            NSApp.troveActivate()
            return
        }
        mgr.openWindowInvoker?(targetId)
        NSApp.troveActivate()
    }
}

/// Compact inline callout row for native grouped `Form` sections (errors, warnings, update banners).
struct SettingsGroupedNotice<Trailing: View>: View {
    let icon: String
    let tint: Color
    let message: String
    @ViewBuilder let trailing: () -> Trailing

    init(
        icon: String,
        tint: Color,
        message: String,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.icon = icon
        self.tint = tint
        self.message = message
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            trailing()
        }
    }
}

extension SettingsGroupedNotice where Trailing == EmptyView {
    init(icon: String, tint: Color, message: String) {
        self.icon = icon
        self.tint = tint
        self.message = message
        self.trailing = { EmptyView() }
    }
}

enum SettingsSearchMatcher {
    static func matches(query: String, haystack: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let tokens = trimmed.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return false }
        let lowered = haystack.lowercased()
        return tokens.allSatisfy { lowered.contains($0) }
    }

    static func firstMatchingSectionId(
        query: String,
        sections: [(id: String, keywords: String)]
    ) -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for section in sections where matches(query: trimmed, haystack: section.keywords) {
            return section.id
        }
        return nil
    }
}

private struct SettingsSearchHighlightModifier: ViewModifier {
    @Environment(\.settingsSearchQuery) private var settingsSearchQuery
    let haystack: String

    func body(content: Content) -> some View {
        let matched = SettingsSearchMatcher.matches(query: settingsSearchQuery, haystack: haystack)
        content
            .padding(.horizontal, matched ? 6 : 0)
            .padding(.vertical, matched ? 3 : 0)
            .background(
                matched ? Color.accentColor.opacity(0.11) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
    }
}

extension View {
    /// Ensures comfortable scroll breathing room below the last grouped `Form` section on macOS 14+.
    @ViewBuilder
    func troveSettingsFormBottomInset(_ amount: CGFloat = 24) -> some View {
        if #available(macOS 14.0, *) {
            self.contentMargins(.bottom, amount, for: .scrollContent)
        } else {
            self
        }
    }

    /// Highlights plain Settings rows (`Picker`, `LabeledContent`, `Toggle`) when they match the sidebar search query.
    func troveSettingsSearchHighlight(matching haystack: String) -> some View {
        modifier(SettingsSearchHighlightModifier(haystack: haystack))
    }
}

/// Compact subtitle-bearing label helper for native grouped `Form` toggles and rows.
/// Consumes `settingsSearchQuery` so sidebar search highlights matching rows inside the active pane.
struct SettingsRowLabel: View {
    @Environment(\.settingsSearchQuery) private var settingsSearchQuery

    let title: String
    let subtitle: String?
    var subtitleColor: Color = .secondary

    init(_ title: String, subtitle: String? = nil, subtitleColor: Color = .secondary) {
        self.title = title
        self.subtitle = subtitle
        self.subtitleColor = subtitleColor
    }

    private var isSearchMatch: Bool {
        SettingsSearchMatcher.matches(query: settingsSearchQuery, haystack: "\(title) \(subtitle ?? "")")
    }

    var body: some View {
        let matched = isSearchMatch
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if matched {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .fontWeight(matched ? .semibold : .regular)
            }
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(subtitleColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, matched ? 6 : 0)
        .padding(.vertical, matched ? 3 : 0)
        .background(
            matched ? Color.accentColor.opacity(0.11) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
    }
}

// MARK: - Keyboard Shortcuts Reference Popover

private struct SettingsShortcutEntry: Identifiable {
    let keys: String
    let label: String
    var id: String { "\(keys)|\(label)" }
}

private struct SettingsShortcutGroup: Identifiable {
    let title: String
    let entries: [SettingsShortcutEntry]
    var id: String { title }
}

struct SettingsKeyboardShortcutsPopover: View {
    let onClose: () -> Void

    private static var groups: [SettingsShortcutGroup] {
        [
            SettingsShortcutGroup(
                title: TroveL10n.t("settings.shortcuts.group_nav", fallback: "浏览与导航"),
                entries: [
                    SettingsShortcutEntry(keys: "⌘K", label: TroveL10n.t("settings.shortcuts.quick_jump", fallback: "快速跳转命令面板")),
                    SettingsShortcutEntry(keys: "⌘F / ⌘⇧F", label: TroveL10n.t("settings.shortcuts.search_filter", fallback: "搜索素材 / 显示筛选栏")),
                    SettingsShortcutEntry(keys: "⌘⇧S", label: TroveL10n.t("settings.shortcuts.semantic_toggle", fallback: "切换语义搜图模式")),
                    SettingsShortcutEntry(keys: "⌘[ / ⌘]", label: TroveL10n.t("settings.shortcuts.nav_history", fallback: "后退 / 前进导航历史")),
                    SettingsShortcutEntry(keys: "⌘1 – ⌘4", label: TroveL10n.t("settings.shortcuts.layouts", fallback: "瀑布流 / 网格 / 等高 / 列表布局")),
                    SettingsShortcutEntry(keys: "⌘= / ⌘- / ⌘0", label: TroveL10n.t("settings.shortcuts.zoom_cards", fallback: "放大 / 缩小 / 重置卡片大小")),
                ]
            ),
            SettingsShortcutGroup(
                title: TroveL10n.t("settings.shortcuts.group_review", fallback: "预览、审片与整理"),
                entries: [
                    SettingsShortcutEntry(keys: "Space / ⌥Space", label: TroveL10n.t("settings.shortcuts.lightbox_ql", fallback: "灯箱预览 / 系统 Quick Look")),
                    SettingsShortcutEntry(keys: "C / N", label: TroveL10n.t("settings.shortcuts.compare_survey", fallback: "对比审片 / 多图筛选对比")),
                    SettingsShortcutEntry(keys: "1–5 / P / X", label: TroveL10n.t("settings.shortcuts.rating_triage", fallback: "星级评分 / 精选 / 淘汰")),
                    SettingsShortcutEntry(keys: "⌘G / ⌘⇧G", label: TroveL10n.t("settings.shortcuts.stacks", fallback: "创建叠放组 / 拆散叠放组")),
                    SettingsShortcutEntry(keys: "⌘⇧B", label: TroveL10n.t("settings.shortcuts.batch_rename", fallback: "批量重命名选中素材")),
                    SettingsShortcutEntry(keys: "⌘Z / ⌘⇧Z", label: TroveL10n.t("settings.shortcuts.undo_redo", fallback: "撤销 / 重做写操作")),
                ]
            ),
            SettingsShortcutGroup(
                title: TroveL10n.t("settings.shortcuts.group_workspace", fallback: "窗口、工作区与隐私"),
                entries: [
                    SettingsShortcutEntry(keys: "⌘J / ⌥⌘I", label: TroveL10n.t("settings.shortcuts.viewopt_inspector", fallback: "视图与排布 / 切换检查器")),
                    SettingsShortcutEntry(keys: "⌘⇧M / ⌥⌘P", label: TroveL10n.t("settings.shortcuts.moodboard_float", fallback: "情绪板 / 悬浮置顶参考板")),
                    SettingsShortcutEntry(keys: "⌘⇧N / ⌘⇧O", label: TroveL10n.t("settings.shortcuts.windows", fallback: "新建独立窗口 / 新窗口打开库")),
                    SettingsShortcutEntry(keys: "⌘⇧H", label: TroveL10n.t("settings.shortcuts.boss_key_desc", fallback: "一键隐私模糊与静音遮罩")),
                    SettingsShortcutEntry(keys: "⌘⇧L", label: TroveL10n.t("menu.lock_privacy_vault", fallback: "锁定私密空间")),
                    SettingsShortcutEntry(keys: "⌘⌫", label: TroveL10n.t("settings.shortcuts.trash_hide", fallback: "移到废纸篓 / 隐藏原位索引")),
                ]
            ),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "keyboard")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("settings.shortcuts.popover_title", fallback: "Trove 快捷键速查"))
                    .font(.headline)
                Spacer()
                Button(TroveL10n.t("common.done", fallback: "完成"), action: onClose)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
            }

            Divider()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Self.groups) { group in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(group.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            VStack(spacing: 4) {
                                ForEach(group.entries) { item in
                                    HStack(spacing: 10) {
                                        Text(item.label).font(.caption).lineLimit(1)
                                        Spacer(minLength: 8)
                                        Text(item.keys)
                                            .font(.caption.weight(.medium).monospaced())
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 340)
        }
        .padding(14)
        .frame(width: 400)
    }
}
