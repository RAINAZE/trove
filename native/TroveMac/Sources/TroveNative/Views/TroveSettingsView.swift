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

private struct AutoLockMinuteOption: Hashable, Identifiable {
    let minutes: Int
    var id: Int { minutes }
}

private struct UpdateIntervalHourOption: Hashable, Identifiable {
    let hours: Int
    var id: Int { hours }
}

// MARK: - Unified Trove Liquid Glass Settings Window (`TroveSettingsView`)

struct TroveSettingsView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var ingest: IngestManager

    @ViewState private var searchQuery: String = ""
    @ViewState private var hasConfiguredMCPClient: Bool = false
    @FocusState private var isSearchFocused: Bool

    init(appState: AppState) {
        self.appState = appState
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
        #if arch(arm64)
        let archLabel = "arm64"
        #elseif arch(x86_64)
        let archLabel = "x86_64"
        #else
        let archLabel = ""
        #endif
        if let short, !short.isEmpty {
            return archLabel.isEmpty ? "Trove \(short)" : "Trove \(short) · \(archLabel)"
        }
        return archLabel.isEmpty ? "Trove" : "Trove · \(archLabel)"
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            sidebarContent
                .frame(minWidth: 204)
                .navigationSplitViewColumnWidth(min: 204, ideal: 222, max: 256)
                .troveToolbarRemoving(.sidebarToggle)
        } detail: {
            detailContent
                .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                .background(TroveGlassTokens.canvasBackground)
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
            minWidth: 700,
            idealWidth: 840,
            maxWidth: .infinity,
            minHeight: 520,
            idealHeight: 640,
            maxHeight: .infinity
        )
        .task(id: appState.selectedSettingsTab) {
            let configured = await Task.detached(priority: .utility) {
                MCPClientKind.allCases.contains { MCPConfigManager.hasTroveServerEntry(client: $0) }
            }.value
            hasConfiguredMCPClient = configured
        }
    }

    // MARK: - Persistent Translucent Liquid Glass Sidebar (1:1 Parity with SidebarView)

    private var sidebarContent: some View {
        let animationsEnabled = appState.displayOptions.enableAnimations

        return VStack(spacing: 0) {
            // Borderless workspace anchor mirroring SidebarView.librarySwitcherCard
            HStack(spacing: 7) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(TroveL10n.t("settings.window.title", fallback: "设置"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.primary.opacity(0.95))
                        .lineLimit(1)
                    Text(appVersionLabel)
                        .font(.caption2)
                        .foregroundStyle(Color.primary.opacity(0.55))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 8)

            TroveGlassDivider(inset: 12)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(isSearchFocused ? Color.accentColor : Color.secondary)
                TextField(
                    TroveL10n.t("settings.search.placeholder", fallback: "搜索设置…"),
                    text: $searchQuery
                )
                .textFieldStyle(.plain)
                .font(.caption)
                .focused($isSearchFocused)
                .troveNoFocusRing()
                .accessibilityLabel(TroveL10n.t("settings.search.placeholder", fallback: "搜索设置…"))
                .onSubmit {
                    if let first = filteredTabs.first, appState.selectedSettingsTab != first {
                        appState.selectedSettingsTab = first
                    }
                }
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .troveNoFocusRing()
                    .accessibilityLabel(TroveL10n.t("search.clear", fallback: "清空搜索"))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                isSearchFocused ? TroveGlassTokens.inputWellFocusedFill : TroveGlassTokens.inputWellFill,
                in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
            )
            .troveFocusHairline(
                isFocused: isSearchFocused,
                cornerRadius: TroveGlassTokens.controlRadius,
                idleBorder: TroveGlassTokens.specularBorder
            )
            .padding(.horizontal, 10)
            .padding(.top, 9)
            .padding(.bottom, 8)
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
                        .foregroundStyle(Color.primary.opacity(0.35))
                    Text(TroveL10n.t("settings.search.empty", fallback: "未找到匹配的设置项"))
                        .font(.caption)
                        .foregroundStyle(Color.primary.opacity(0.55))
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
                                        statusColor: statusIndicatorColor(for: tab),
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
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(Color.primary.opacity(0.52))
                                        .padding(.horizontal, 10)
                                        .padding(.bottom, 3)

                                    ForEach(items) { tab in
                                        SettingsSidebarRow(
                                            tab: tab,
                                            isSelected: appState.selectedSettingsTab == tab,
                                            statusColor: statusIndicatorColor(for: tab),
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

            TroveGlassDivider(inset: 12)

            HStack(spacing: 6) {
                Circle()
                    .fill(appState.libHandle != nil ? Color.green : Color.secondary.opacity(0.42))
                    .frame(width: 6, height: 6)
                Text(appState.libHandle != nil ? appState.libraryName : TroveL10n.t("settings.sidebar.no_library", fallback: "未打开资源库"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.primary.opacity(0.55))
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

    private func statusIndicatorColor(for tab: SettingsTab) -> Color? {
        switch tab {
        case .ingest:
            switch ingest.serverState {
            case .running(_, let isFallback):
                return isFallback ? .orange : .green
            case .failed:
                return .orange
            case .stopped:
                return nil
            }
        case .mcp:
            return hasConfiguredMCPClient ? .green : nil
        case .sync:
            if appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty {
                return .red
            }
            if appState.isICloudLibrary {
                return .blue
            }
            return nil
        default:
            return nil
        }
    }

    // MARK: - Unified Liquid Glass Detail Content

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
        .environment(\.settingsSearchQuery, searchQuery)
    }
}

// MARK: - Restrained Sidebar Row (Matches SidebarView.SidebarItemRow 1:1)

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

private struct SettingsSidebarRow: View, Equatable {
    let tab: SettingsTab
    let isSelected: Bool
    let statusColor: Color?
    var animationsEnabled: Bool = true
    let action: () -> Void

    static func == (lhs: SettingsSidebarRow, rhs: SettingsSidebarRow) -> Bool {
        lhs.tab == rhs.tab
            && lhs.isSelected == rhs.isSelected
            && lhs.statusColor == rhs.statusColor
            && lhs.animationsEnabled == rhs.animationsEnabled
    }

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var isHovered: Bool = false

    private var fillColor: Color {
        if isSelected { return TroveGlassTokens.rowSelectedFill }
        if isHovered { return TroveGlassTokens.rowHoverFill }
        return .clear
    }

    private var iconColor: Color {
        if tab == .general {
            return isSelected ? Color.accentColor : Color.primary.opacity(0.62)
        }
        return tab.accentTint
    }

    private var titleColor: Color {
        if isSelected {
            return colorScheme == .dark ? Color.white : Color.primary.opacity(0.96)
        }
        return Color.primary.opacity(0.90)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)

        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: tab.sfSymbol)
                    .font(.system(size: 13, weight: .medium))
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(iconColor)
                    .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                Text(tab.title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                if let statusColor {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: TroveGlassTokens.sidebarRowHeight, alignment: .leading)
            .background(fillColor, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Settings Window Chrome Configurator (Resizable, Non-Collapsible Sidebar, Canvas Backdrop)

private struct SettingsWindowChromeConfigurator: NSViewRepresentable {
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
        let v = ConfigView()
        v.onAttach = { win in
            Self.applyChrome(win, coordinator: context.coordinator)
        }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let win = nsView.window {
            Self.applyChrome(win, coordinator: context.coordinator)
        }
    }

    @MainActor
    private static func applyChrome(_ win: NSWindow, coordinator: Coordinator) {
        guard coordinator.configuredWindow !== win else { return }
        coordinator.configuredWindow = win

        TroveWindowFocusHygiene.shared.install()
        TroveWindowFocusHygiene.shared.attach(to: win)

        // Never mutate offscreen borderless verification snapshot windows.
        guard win.styleMask.contains(.titled) else { return }

        if let rootVC = win.contentViewController {
            lockAndHarmonizeSplitViews(from: rootVC)
        }

        win.backgroundColor = TroveGlassTokens.canvasNSColor

        if !win.styleMask.contains(.resizable) {
            win.styleMask.insert(.resizable)
        }
        if win.titlebarSeparatorStyle != .none {
            win.titlebarSeparatorStyle = .none
        }
        if win.toolbarStyle != .unified {
            win.toolbarStyle = .unified
        }
        win.contentMinSize = NSSize(width: 700, height: 520)

        // Upgrade stale undersized saved Settings window frames from older builds cleanly.
        let currentContent = win.contentRect(forFrameRect: win.frame)
        if currentContent.width < 720 || currentContent.height < 540 {
            let targetContent = NSSize(
                width: max(840, currentContent.width),
                height: max(640, currentContent.height)
            )
            let newFrameSize = win.frameRect(forContentRect: NSRect(origin: .zero, size: targetContent)).size
            var frame = win.frame
            let topY = frame.maxY
            frame.size = newFrameSize
            frame.origin.y = topY - newFrameSize.height
            win.setFrame(frame, display: true)
        }

        DispatchQueue.main.async { [weak win] in
            guard let w = win, let vc = w.contentViewController else { return }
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
                // Guarantee the Settings sidebar can NEVER collapse and strand the user inside any pane.
                if idx == 0 {
                    if item.canCollapse {
                        item.canCollapse = false
                    }
                    if item.isCollapsed {
                        item.isCollapsed = false
                    }
                }
            }
        }
        for child in vc.children {
            lockAndHarmonizeSplitViews(from: child, depth: depth + 1)
        }
    }
}

// MARK: - Shared Liquid Glass Settings Primitives (Used by All 6 Panes)

@MainActor
enum TroveSettingsHelpers {
    static func abbreviatedPath(_ path: String) -> String {
        TroveViewFormatters.abbreviatedPath(path)
    }

    static func bringMainLibraryWindowToFront(for sessionId: UUID? = nil) {
        let mgr = WorkspaceWindowManager.shared
        let targetId = sessionId ?? mgr.activeSessionId
        if let targetWin = mgr.window(for: targetId) {
            if targetWin.isMiniaturized {
                targetWin.deminiaturize(nil)
            }
            targetWin.makeKeyAndOrderFront(nil)
            NSApp.troveActivate()
            return
        }
        if let mainWin = mgr.existingMainLibraryWindow(includeMiniaturized: true) {
            if mainWin.isMiniaturized {
                mainWin.deminiaturize(nil)
            }
            mainWin.makeKeyAndOrderFront(nil)
            NSApp.troveActivate()
            return
        }
        mgr.openWindowInvoker?(targetId)
        NSApp.troveActivate()
    }
}

struct TroveSettingsPaneShell<HeaderTrailing: View, Content: View>: View {
    let tab: SettingsTab
    @ViewBuilder let headerTrailing: () -> HeaderTrailing
    @ViewBuilder let content: () -> Content

    init(
        tab: SettingsTab,
        @ViewBuilder headerTrailing: @escaping () -> HeaderTrailing,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.tab = tab
        self.headerTrailing = headerTrailing
        self.content = content
    }

    private var emblemTint: Color {
        tab == .general ? Color.accentColor : tab.accentTint
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 18) {
                // Unified Trove pane header matching Welcome / Wizard / AIStudio hierarchy
                HStack(alignment: .center, spacing: 11) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(emblemTint.opacity(0.11))
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(emblemTint.opacity(0.20), lineWidth: 0.5)
                        Image(systemName: tab.sfSymbol)
                            .font(.system(size: 14, weight: .semibold))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(emblemTint)
                    }
                    .frame(width: 30, height: 30)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(tab.title)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text(tab.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)
                    headerTrailing()
                }
                .padding(.horizontal, 2)
                .padding(.bottom, 2)

                content()
            }
            .frame(maxWidth: 660, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .scrollContentBackground(.hidden)
        .troveSoftVerticalScrollEdges()
        .background(TroveGlassTokens.canvasBackground)
    }
}

extension TroveSettingsPaneShell where HeaderTrailing == EmptyView {
    init(tab: SettingsTab, @ViewBuilder content: @escaping () -> Content) {
        self.tab = tab
        self.headerTrailing = { EmptyView() }
        self.content = content
    }
}

struct TroveSettingsSection<HeaderTrailing: View, Content: View>: View {
    let title: String?
    let footer: String?
    @ViewBuilder let headerTrailing: () -> HeaderTrailing
    @ViewBuilder let content: () -> Content

    init(
        _ title: String? = nil,
        footer: String? = nil,
        @ViewBuilder headerTrailing: @escaping () -> HeaderTrailing,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.footer = footer
        self.headerTrailing = headerTrailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title, !title.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    headerTrailing()
                }
                .padding(.horizontal, 4)
            }

            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .troveGlassCard(cornerRadius: 12)

            if let footer, !footer.isEmpty {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }
}

extension TroveSettingsSection where HeaderTrailing == EmptyView {
    init(
        _ title: String? = nil,
        footer: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.footer = footer
        self.headerTrailing = { EmptyView() }
        self.content = content
    }
}

struct TroveSettingsRowDivider: View {
    var body: some View {
        TroveGlassDivider(inset: 14)
    }
}

struct TroveSettingsRow<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var subtitleColor: Color = .secondary
    @ViewBuilder let trailing: () -> Trailing
    @Environment(\.settingsSearchQuery) private var settingsSearchQuery

    init(
        _ title: String,
        subtitle: String? = nil,
        subtitleColor: Color = .secondary,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.subtitleColor = subtitleColor
        self.trailing = trailing
    }

    private var searchMatchState: (isSearching: Bool, isMatch: Bool) {
        let q = settingsSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return (false, false) }
        let haystack = "\(title) \(subtitle ?? "")".lowercased()
        let terms = q.split(separator: " ").map(String.init)
        let matched = terms.contains(where: { haystack.contains($0) })
        return (true, matched)
    }

    var body: some View {
        let matchState = searchMatchState

        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: matchState.isMatch ? .semibold : .regular))
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(subtitleColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            trailing()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 40)
        .background(matchState.isMatch ? Color.accentColor.opacity(0.09) : Color.clear)
        .overlay(alignment: .leading) {
            if matchState.isMatch {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.accentColor)
                    .frame(width: 2.5)
                    .padding(.vertical, 6)
            }
        }
        .opacity(matchState.isSearching && !matchState.isMatch ? 0.44 : 1.0)
    }
}

struct SettingsToggleRow: View {
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool
    var disabled: Bool = false

    var body: some View {
        TroveSettingsRow(title, subtitle: subtitle) {
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .troveNoFocusRing()
                .accessibilityLabel(title)
        }
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1.0)
    }
}

struct TroveSettingsMenuPicker<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String
    var symbol: ((Option) -> String?)? = nil
    var disabled: Bool = false
    var accessibilityLabelText: String? = nil

    @ViewState private var isHovered: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)

        Menu {
            ForEach(options) { opt in
                Button {
                    if selection != opt {
                        selection = opt
                    }
                } label: {
                    if selection == opt {
                        Label(title(opt), systemImage: "checkmark")
                    } else if let sym = symbol?(opt) {
                        Label(title(opt), systemImage: sym)
                    } else {
                        Text(title(opt))
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                if let sym = symbol?(selection) {
                    Image(systemName: sym)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Text(title(selection))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(
                isHovered ? TroveGlassTokens.controlSurfaceHoverFill : TroveGlassTokens.controlSurfaceFill,
                in: shape
            )
            .overlay(
                shape
                    .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.5)
                    .allowsHitTesting(false)
            )
            .contentShape(shape)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .troveNoFocusRing()
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1.0)
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered)
        .accessibilityLabel(accessibilityLabelText ?? title(selection))
    }
}

struct TroveSettingsCheckChip: View {
    let title: String
    @Binding var isOn: Bool

    @ViewState private var isHovered: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
                Text(title)
                    .font(.system(size: 11.5, weight: isOn ? .medium : .regular))
                    .foregroundStyle(isOn ? Color.primary : Color.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8.5)
            .padding(.vertical, 5)
            .background(
                isOn
                    ? Color.accentColor.opacity(isHovered ? 0.16 : 0.11)
                    : (isHovered ? TroveGlassTokens.controlSurfaceHoverFill : TroveGlassTokens.controlSurfaceFill),
                in: shape
            )
            .overlay(
                shape
                    .strokeBorder(
                        isOn ? Color.accentColor.opacity(0.28) : TroveGlassTokens.specularBorder,
                        lineWidth: 0.5
                    )
                    .allowsHitTesting(false)
            )
            .contentShape(shape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

struct TroveSettingsInlineNotice<Trailing: View>: View {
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
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            trailing()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(tint.opacity(0.08), in: shape)
        .overlay(
            shape
                .strokeBorder(tint.opacity(0.22), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
    }
}

extension TroveSettingsInlineNotice where Trailing == EmptyView {
    init(icon: String, tint: Color, message: String) {
        self.icon = icon
        self.tint = tint
        self.message = message
        self.trailing = { EmptyView() }
    }
}

private struct TroveSettingsAppIconPickerRow: View {
    @Binding var selection: AppIconStyle
    var animationsEnabled: Bool = true
    @Environment(\.settingsSearchQuery) private var settingsSearchQuery

    private static let tileColumns: [GridItem] = [
        GridItem(.adaptive(minimum: 74, maximum: 92), spacing: 8)
    ]

    private var titleText: String {
        TroveL10n.t("settings.app_icon.title", fallback: "应用图标")
    }

    private var searchMatchState: (isSearching: Bool, isMatch: Bool) {
        let q = settingsSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return (false, false) }
        let styleNames = AppIconStyle.allCases.map(\.label).joined(separator: " ")
        let haystack = "\(titleText) \(selection.detailDescription) \(styleNames) icon logo 图标 徽标 碧玺 翠绿 祖母绿 翡翠 琉璃 靛蓝 曜石".lowercased()
        let terms = q.split(separator: " ").map(String.init)
        let matched = terms.contains(where: { haystack.contains($0) })
        return (true, matched)
    }

    var body: some View {
        let matchState = searchMatchState

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(titleText)
                        .font(.body)
                        .fontWeight(matchState.isMatch ? .semibold : .regular)
                        .foregroundStyle(.primary)
                    Text(selection.detailDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                Text(selection.label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            LazyVGrid(columns: Self.tileColumns, alignment: .leading, spacing: 8) {
                ForEach(AppIconStyle.allCases) { style in
                    TroveAppIconOptionTile(
                        style: style,
                        isSelected: selection == style,
                        animationsEnabled: animationsEnabled
                    ) {
                        if selection != style {
                            selection = style
                        }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(TroveL10n.t("settings.app_icon.a11y", fallback: "应用图标配色"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(matchState.isMatch ? Color.accentColor.opacity(0.09) : Color.clear)
        .overlay(alignment: .leading) {
            if matchState.isMatch {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.accentColor)
                    .frame(width: 2.5)
                    .padding(.vertical, 6)
            }
        }
        .opacity(matchState.isSearching && !matchState.isMatch ? 0.44 : 1.0)
    }
}

private struct TroveAppIconOptionTile: View {
    let style: AppIconStyle
    let isSelected: Bool
    var animationsEnabled: Bool = true
    let action: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.cardRadius, style: .continuous)

        Button(action: action) {
            VStack(spacing: 6) {
                ZStack(alignment: .bottomTrailing) {
                    Image(nsImage: TroveAppIconRenderer.previewImage(for: style, pixelSize: 128))
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 48, height: 48)
                        .shadow(color: TroveGlassTokens.panelShadow, radius: 3, x: 0, y: 1.5)

                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(Color(nsColor: .controlBackgroundColor), Color.accentColor)
                            .offset(x: 2, y: 2)
                    }
                }
                .frame(width: 48, height: 48)

                Text(style.shortLabel)
                    .font(.caption)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 4)
            .padding(.vertical, 8)
            .background(
                isSelected
                    ? Color.accentColor.opacity(isHovered ? 0.16 : 0.11)
                    : (isHovered ? TroveGlassTokens.controlSurfaceHoverFill : TroveGlassTokens.controlSurfaceFill.opacity(0.65)),
                in: shape
            )
            .overlay(
                shape
                    .strokeBorder(
                        isSelected
                            ? Color.accentColor.opacity(0.55)
                            : (isHovered ? TroveGlassTokens.specularHoverBorder : TroveGlassTokens.specularBorder),
                        lineWidth: isSelected ? 1.5 : 0.5
                    )
                    .allowsHitTesting(false)
            )
            .contentShape(shape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
        .help(style.detailDescription)
        .accessibilityLabel(style.label)
        .accessibilityHint(style.detailDescription)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Pane 1: General (`SettingsTab.general`)

private struct GeneralSettingsPane: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var loginManager = TroveLaunchAtLoginManager.shared
    @ObservedObject private var updateChecker = TroveUpdateChecker.shared
    @ObservedObject private var spotlight = CoreSpotlightIndexer.shared
    @ObservedObject private var externalEditWatcher = ExternalEditWatcher.shared
    @ObservedObject private var cliInstaller = TroveCLIInstaller.shared
    @ViewState private var isSyncingXmp: Bool = false
    @ViewState private var lastXmpSyncSummary: String? = nil

    private var hasAnyConflict: Bool {
        appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty
    }

    private var animationsEnabled: Bool {
        appState.displayOptions.enableAnimations
    }

    var body: some View {
        TroveSettingsPaneShell(tab: .general) {
            appearanceLanguageSection
            appBehaviorSection
            privacySection
            systemIntegrationSection
            librarySection
            if appState.libHandle != nil && appState.libraryKind == .inPlaceFolder {
                inPlaceXmpSection
            }
            diagnosticsSection
        }
        .onAppear {
            loginManager.refreshStatus()
            cliInstaller.refreshStatus()
        }
    }

    private var appearanceLanguageSection: some View {
        TroveSettingsSection(TroveL10n.t("settings.general.appearance_language", fallback: "外观与语言")) {
            TroveSettingsRow(TroveL10n.t("settings.general.appearance", fallback: "应用外观")) {
                TroveGlassSegmentedControl(
                    options: AppearanceMode.allCases,
                    selection: $appState.appearanceMode,
                    title: { $0.label },
                    compact: true,
                    animationsEnabled: animationsEnabled
                )
                .accessibilityLabel(TroveL10n.t("settings.general.appearance_a11y", fallback: "应用外观模式"))
            }

            TroveSettingsRowDivider()

            TroveSettingsAppIconPickerRow(
                selection: $appState.appIconStyle,
                animationsEnabled: animationsEnabled
            )

            TroveSettingsRowDivider()

            TroveSettingsRow(TroveL10n.t("settings.language", fallback: "界面语言")) {
                TroveGlassSegmentedControl(
                    options: TroveLanguagePreference.allCases,
                    selection: $appState.languagePreference,
                    title: { $0.label },
                    compact: true,
                    animationsEnabled: animationsEnabled
                )
                .accessibilityLabel(TroveL10n.t("settings.general.language_a11y", fallback: "界面语言设置"))
            }
        }
    }

    private var appBehaviorSection: some View {
        TroveSettingsSection(TroveL10n.t("settings.general.behavior", fallback: "应用行为")) {
            SettingsToggleRow(
                title: TroveL10n.t("settings.menubar_resident", fallback: "关闭主窗时最小化至菜单栏常驻"),
                subtitle: TroveL10n.t(
                    "settings.menubar_resident.subtitle",
                    fallback: "关闭主窗口后继续在后台保持浏览器扩展采集与监控目录运行"
                ),
                isOn: Binding(
                    get: { WorkspaceWindowManager.shared.keepMenuBarResident },
                    set: { WorkspaceWindowManager.shared.setKeepMenuBarResident($0) }
                )
            )

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("settings.login.title", fallback: "登录时自动启动"),
                subtitle: loginManager.statusDescription,
                isOn: Binding(
                    get: { loginManager.isEnabled },
                    set: { _ = loginManager.setEnabled($0) }
                ),
                disabled: !loginManager.isBundleSupported
            )

            if loginManager.requiresApproval || loginManager.lastErrorMessage != nil {
                TroveSettingsInlineNotice(
                    icon: loginManager.requiresApproval ? "person.badge.key.fill" : "exclamationmark.triangle.fill",
                    tint: .orange,
                    message: loginManager.lastErrorMessage ?? loginManager.statusDescription
                ) {
                    TroveGlassPillButton(
                        title: TroveL10n.t("login.action.open_settings", fallback: "打开系统登录项"),
                        style: .subtle,
                        compact: true
                    ) {
                        loginManager.openLoginItemsSettings()
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }

            if TroveUpdateChecker.isUpdateFeedConfigured {
                TroveSettingsRowDivider()

                SettingsToggleRow(
                    title: TroveL10n.t("settings.update.auto_check_title", fallback: "自动定时静默检查更新"),
                    subtitle: TroveL10n.t(
                        "settings.update.auto_check_subtitle",
                        fallback: "基于 Appcast v2 数字签名与 SHA-256 校验，仅在检测到新版本时提醒"
                    ),
                    isOn: $updateChecker.autoCheckEnabled
                )

                if updateChecker.autoCheckEnabled {
                    TroveSettingsRowDivider()
                    TroveSettingsRow(TroveL10n.t("settings.update.interval_title", fallback: "检查频率")) {
                        TroveSettingsMenuPicker(
                            options: TroveUpdateChecker.checkIntervalHourOptions.map(UpdateIntervalHourOption.init),
                            selection: Binding(
                                get: { UpdateIntervalHourOption(hours: updateChecker.checkIntervalHours) },
                                set: { updateChecker.checkIntervalHours = $0.hours }
                            ),
                            title: { TroveUpdateChecker.checkIntervalLabel(for: $0.hours) },
                            accessibilityLabelText: TroveL10n.t("settings.update.interval_title", fallback: "检查频率")
                        )
                    }
                }

                TroveSettingsRowDivider()

                TroveSettingsRow(
                    TroveL10n.t("settings.update.row_title", fallback: "软件更新"),
                    subtitle: updateChecker.statusSummaryText
                ) {
                    HStack(spacing: 8) {
                        if updateChecker.isBusy {
                            ProgressView().controlSize(.small)
                        }
                        TroveGlassPillButton(
                            title: updateChecker.isChecking
                                ? TroveL10n.t("update.action.checking", fallback: "检查中…")
                                : TroveL10n.t("update.action.check_now", fallback: "立即检查更新"),
                            systemImage: "arrow.triangle.2.circlepath",
                            style: .subtle,
                            isDisabled: updateChecker.isBusy,
                            compact: true
                        ) {
                            Task { @MainActor in
                                await updateChecker.checkForUpdates(presentAlertIfInteractive: false)
                            }
                        }
                    }
                }

                switch updateChecker.state {
                case .updateAvailable(let rel):
                    TroveSettingsInlineNotice(
                        icon: "arrow.down.circle.fill",
                        tint: .accentColor,
                        message: TroveL10n.f(
                            "update.notice.available",
                            fallback: "Trove v%@ 现已发布（当前 v%@）",
                            rel.version,
                            updateChecker.currentVersion
                        )
                    ) {
                        HStack(spacing: 6) {
                            TroveGlassPillButton(
                                title: TroveL10n.t("update.action.release_notes", fallback: "查看更新日志"),
                                style: .subtle,
                                compact: true
                            ) { updateChecker.openReleaseNotes() }
                            if updateChecker.canInstallInApp {
                                TroveGlassPillButton(
                                    title: TroveL10n.t("update.action.download_and_verify", fallback: "应用内下载并校验"),
                                    systemImage: "arrow.down.circle",
                                    style: .accent,
                                    compact: true
                                ) { updateChecker.downloadAndVerifyUpdate(rel) }
                            } else {
                                TroveGlassPillButton(
                                    title: TroveL10n.t("update.action.download", fallback: "打开下载页"),
                                    style: .accent,
                                    compact: true
                                ) { updateChecker.openDownloadPage() }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)

                case .downloading(_, let progress, _, _):
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            ProgressView(value: progress)
                                .progressViewStyle(.linear)
                                .controlSize(.small)
                            Text("\(Int((progress * 100.0).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            TroveGlassPillButton(
                                title: TroveL10n.t("common.cancel", fallback: "取消"),
                                style: .subtle,
                                compact: true
                            ) { updateChecker.cancelDownload() }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)

                case .verifying(_, let stage):
                    TroveSettingsInlineNotice(
                        icon: "checkmark.shield",
                        tint: .accentColor,
                        message: TroveL10n.f("update.notice.verifying", fallback: "正在执行安全校验：%@…", stage)
                    )
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)

                case .readyToInstall(let rel, _, _):
                    TroveSettingsInlineNotice(
                        icon: "checkmark.seal.fill",
                        tint: .green,
                        message: TroveL10n.f(
                            "update.notice.ready_install",
                            fallback: "Trove v%@ 已通过 SHA-256 与代码签名双重校验，可安全替换并重启",
                            rel.version
                        )
                    ) {
                        HStack(spacing: 6) {
                            TroveGlassPillButton(
                                title: TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示"),
                                style: .subtle,
                                compact: true
                            ) { updateChecker.revealStagedUpdateInFinder() }
                            TroveGlassPillButton(
                                title: TroveL10n.t("update.action.install_relaunch", fallback: "立即安装并重启"),
                                systemImage: "arrow.triangle.2.circlepath.circle.fill",
                                style: .accent,
                                compact: true
                            ) { updateChecker.installStagedUpdateAndRelaunch() }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)

                case .failed(let errMsg):
                    TroveSettingsInlineNotice(
                        icon: "exclamationmark.triangle.fill",
                        tint: .orange,
                        message: TroveL10n.f("update.status.failed", fallback: "检查失败：%@", errMsg)
                    ) {
                        HStack(spacing: 6) {
                            TroveGlassPillButton(
                                title: TroveL10n.t("common.retry", fallback: "重试"),
                                systemImage: "arrow.clockwise",
                                style: .accent,
                                isDisabled: updateChecker.isBusy,
                                compact: true
                            ) {
                                Task { @MainActor in
                                    await updateChecker.checkForUpdates(presentAlertIfInteractive: false)
                                }
                            }
                            TroveGlassPillButton(
                                title: TroveL10n.t("update.action.release_notes", fallback: "查看更新日志"),
                                style: .subtle,
                                compact: true
                            ) {
                                updateChecker.openReleaseNotes()
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)

                case .idle, .checking, .upToDate, .installing:
                    EmptyView()
                }
            }
        }
    }

    private var privacySection: some View {
        TroveSettingsSection(
            TroveL10n.t("settings.privacy.title", fallback: "隐私保护"),
            footer: TroveL10n.t(
                "settings.privacy.footer",
                fallback: "在侧边栏文件夹右键菜单中可将任意文件夹设为私密空间。锁定时在全库、搜索、随机漫游与 MCP 接口中自动隔离，息屏或切换用户也会立即重锁。"
            )
        ) {
            TroveSettingsRow(
                TroveL10n.t("settings.privacy.boss_key_title", fallback: "老板键 · 一键隐私保护遮罩 (⌘⇧H)"),
                subtitle: TroveL10n.t(
                    "settings.privacy.boss_key_subtitle",
                    fallback: "随时按下 ⌘⇧H 立即模糊整窗并静音所有音视频播放，再次按下恢复显示"
                )
            ) {
                TroveGlassPillButton(
                    title: appState.privacyVault.isPrivacyShieldActive
                        ? TroveL10n.t("settings.privacy.boss_key_deactivate", fallback: "退出遮罩")
                        : TroveL10n.t("settings.privacy.boss_key_activate", fallback: "立即开启"),
                    systemImage: "lock.shield",
                    style: .subtle,
                    compact: true
                ) {
                    appState.privacyVault.togglePrivacyShield()
                }
                .accessibilityLabel(TroveL10n.t("settings.privacy.boss_key_title", fallback: "老板键 · 一键隐私保护遮罩 (⌘⇧H)"))
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(
                TroveL10n.t("settings.privacy.autolock_title", fallback: "私密空间自动锁定"),
                subtitle: TroveL10n.t(
                    "settings.privacy.autolock_subtitle",
                    fallback: "应用切至后台超过设定时长后自动重新锁定，需触控 ID 或系统密码解锁"
                )
            ) {
                TroveSettingsMenuPicker(
                    options: PrivacyVaultController.autoLockMinuteOptions.map(AutoLockMinuteOption.init),
                    selection: Binding(
                        get: { AutoLockMinuteOption(minutes: appState.privacyVault.autoLockMinutes) },
                        set: { appState.privacyVault.autoLockMinutes = $0.minutes }
                    ),
                    title: { PrivacyVaultController.autoLockLabel(for: $0.minutes) },
                    accessibilityLabelText: TroveL10n.t("settings.privacy.autolock_title", fallback: "私密空间自动锁定")
                )
            }

            let vaultKey = appState.currentVaultLibraryKey
            if appState.privacyVault.hasVaultFolders(forLibraryKey: vaultKey) {
                TroveSettingsRowDivider()
                let isUnlocked = appState.privacyVault.isVaultUnlocked(forLibraryKey: vaultKey)
                TroveSettingsRow(
                    TroveL10n.t("settings.privacy.vault_status_title", fallback: "当前私密空间状态"),
                    subtitle: TroveL10n.f(
                        "settings.privacy.vault_status_detail",
                        fallback: "已保护 %d 个根文件夹（%@）",
                        appState.privacyVault.vaultFolderIds(forLibraryKey: vaultKey).count,
                        isUnlocked
                            ? TroveL10n.t("settings.privacy.state_unlocked", fallback: "已解锁")
                            : TroveL10n.t("settings.privacy.state_locked", fallback: "已锁定")
                    )
                ) {
                    TroveGlassPillButton(
                        title: isUnlocked
                            ? TroveL10n.t("privacy.vault.toolbar.lock", fallback: "锁定私密空间")
                            : TroveL10n.t("privacy.vault.toolbar.unlock", fallback: "解锁私密空间"),
                        systemImage: isUnlocked ? "lock.fill" : "touchid",
                        style: .subtle,
                        compact: true
                    ) {
                        if isUnlocked {
                            appState.privacyVault.lockVault(libraryKey: vaultKey)
                        } else {
                            Task { @MainActor in
                                let (_, errMsg) = await appState.privacyVault.authenticateAndUnlock(
                                    reason: TroveL10n.t("privacy.vault.auth_reason", fallback: "验证身份以解锁私密保险箱文件夹"),
                                    libraryKey: vaultKey
                                )
                                if let errMsg, !errMsg.isEmpty {
                                    appState.showToast(errMsg, severity: .warning)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var systemIntegrationSection: some View {
        let spotlightSubtitle: String = {
            if !CoreSpotlightIndexer.isSystemIndexingAvailable {
                return TroveL10n.t("spotlight.status.unavailable", fallback: "当前系统环境不支持 Spotlight 索引")
            }
            if spotlight.isIndexing {
                return TroveL10n.t("spotlight.status.indexing", fallback: "正在增量同步 Spotlight 索引…")
            }
            if spotlight.indexedItemCount > 0 || spotlight.excludedPrivateCount > 0 {
                return TroveL10n.f(
                    "spotlight.status.synced_fmt",
                    fallback: "已索引 %d 项非私密素材（已隔离 %d 项私密素材）",
                    spotlight.indexedItemCount,
                    spotlight.excludedPrivateCount
                )
            }
            return TroveL10n.t(
                "settings.spotlight.subtitle",
                fallback: "将标题、标签、备注、OCR 与 VLM 语义增量同步至 macOS Spotlight，严格过滤全部私密空间资产"
            )
        }()

        let cliStatusBadge: (label: String, style: AIStatusBadge.Style) = {
            switch cliInstaller.status {
            case .installed:
                return (TroveL10n.t("cli.badge.installed", fallback: "已安装"), .active)
            case .installedOtherTrove:
                return (TroveL10n.t("cli.badge.other_trove", fallback: "指向其他 Trove"), .warning)
            case .conflictNonTrove:
                return (TroveL10n.t("cli.badge.conflict", fallback: "路径冲突"), .warning)
            case .notInstalled:
                return (TroveL10n.t("cli.badge.not_installed", fallback: "未安装"), .neutral)
            }
        }()

        return TroveSettingsSection(
            TroveL10n.t("settings.system_ops.section", fallback: "系统集成与命令行工具"),
            footer: TroveL10n.t(
                "settings.system_ops.footer",
                fallback: "全部系统集成均使用原生 macOS 框架零第三方依赖构建；私密空间资产永远不会进入 Spotlight 索引，原位文件夹库永远不会触发原盘写回。"
            )
        ) {
            SettingsToggleRow(
                title: TroveL10n.t("settings.spotlight.title", fallback: "macOS Spotlight 增量搜索集成"),
                subtitle: spotlightSubtitle,
                isOn: $spotlight.isEnabled,
                disabled: !CoreSpotlightIndexer.isSystemIndexingAvailable
            )

            HStack(spacing: 8) {
                if spotlight.isIndexing {
                    ProgressView().controlSize(.small)
                }
                TroveGlassPillButton(
                    title: TroveL10n.t("settings.spotlight.rebuild_btn", fallback: "重建 Spotlight 索引"),
                    systemImage: "arrow.triangle.2.circlepath",
                    style: .subtle,
                    isDisabled: !CoreSpotlightIndexer.isSystemIndexingAvailable || spotlight.isIndexing || appState.libHandle == nil,
                    compact: true
                ) {
                    spotlight.rebuildIndex(for: appState)
                }

                TroveGlassPillButton(
                    title: TroveL10n.t("settings.spotlight.clear_btn", fallback: "清除索引"),
                    systemImage: "trash",
                    style: .subtle,
                    isDisabled: !CoreSpotlightIndexer.isSystemIndexingAvailable || spotlight.isIndexing,
                    compact: true
                ) {
                    spotlight.clearIndex(for: appState)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("settings.ext_edit.title", fallback: "托管库外部编辑自动版本留痕"),
                subtitle: externalEditWatcher.lastCapturedSummary ?? TroveL10n.t(
                    "settings.ext_edit.subtitle",
                    fallback: "检测外部应用保存 .trovelib 素材后自动留存历史版本并刷新缩略图（In-Place 与只读库自动跳过）"
                ),
                isOn: $externalEditWatcher.isEnabled
            )

            TroveSettingsRowDivider()

            TroveSettingsRow(
                TroveL10n.t("settings.cli.title", fallback: "trove 命令行工具 (CLI)"),
                subtitle: TroveL10n.f(
                    "settings.cli.subtitle_fmt",
                    fallback: "将单包内置 trove 软链至 %@，支持终端直接检索与批量导出",
                    cliInstaller.selectedLocation.displayLabel
                )
            ) {
                HStack(spacing: 8) {
                    AIStatusBadge(cliStatusBadge.label, style: cliStatusBadge.style)
                    TroveGlassSegmentedControl(
                        options: TroveCLIInstallLocation.allCases,
                        selection: $cliInstaller.selectedLocation,
                        title: { $0.shortLabel },
                        compact: true,
                        animationsEnabled: animationsEnabled
                    )
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TroveGlassPillButton(
                        title: cliInstaller.status == .installed(
                            linkPath: cliInstaller.selectedLocation.targetURL.path,
                            targetPath: cliInstaller.bundledCLIPath
                        )
                            ? TroveL10n.t("cli.action.reinstall", fallback: "重新安装 CLI")
                            : TroveL10n.t("cli.action.install", fallback: "一键安装 CLI"),
                        systemImage: "terminal",
                        style: .accent,
                        isDisabled: !cliInstaller.isBundledCLIAvailable,
                        compact: true
                    ) {
                        _ = cliInstaller.install(appState: appState)
                    }

                    TroveGlassPillButton(
                        title: TroveL10n.t("cli.action.uninstall", fallback: "卸载 CLI"),
                        systemImage: "trash",
                        style: .destructive,
                        isDisabled: !cliInstaller.status.isInstalledForTrove,
                        compact: true
                    ) {
                        _ = cliInstaller.uninstall(appState: appState)
                    }

                    TroveGlassPillButton(
                        title: cliInstaller.copiedCommandFeedback
                            ? TroveL10n.t("cli.action.copied", fallback: "已复制命令")
                            : TroveL10n.t("cli.action.copy_cmd", fallback: "复制安装命令"),
                        systemImage: cliInstaller.copiedCommandFeedback ? "checkmark" : "doc.on.doc",
                        style: .subtle,
                        compact: true
                    ) {
                        cliInstaller.copyInstallCommand(appState: appState)
                    }
                    Spacer()
                }

                if let msg = cliInstaller.lastMessage, !msg.isEmpty {
                    TroveSettingsInlineNotice(
                        icon: cliInstaller.lastMessageIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                        tint: cliInstaller.lastMessageIsError ? .orange : .green,
                        message: msg
                    )
                } else if cliInstaller.selectedLocation == .userLocalBin && !cliInstaller.isSelectedLocationInPATH {
                    TroveSettingsInlineNotice(
                        icon: "info.circle.fill",
                        tint: .secondary,
                        message: TroveL10n.t(
                            "cli.notice.path_hint",
                            fallback: "提示：若终端提示找不到 trove，请将 export PATH=\"$HOME/.local/bin:$PATH\" 加入 ~/.zshrc。"
                        )
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
    }

    private var librarySection: some View {
        TroveSettingsSection(
            TroveL10n.t("settings.general.library_section", fallback: "资源库"),
            footer: TroveL10n.t(
                "settings.general.library_footer",
                fallback: "启动时会自动打开上次使用的资源库，原生支持 .trovelib、原位本地文件夹并兼容 Eagle .library。"
            )
        ) {
            TroveSettingsRow(TroveL10n.t("settings.general.current_library", fallback: "当前资源库")) {
                HStack(spacing: 6) {
                    Text(appState.libHandle != nil ? appState.libraryName : TroveL10n.t("settings.general.not_open", fallback: "未打开"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if appState.libHandle != nil {
                        LibraryKindBadge(kind: appState.libraryKind, compact: true)
                    }
                }
            }

            if appState.libHandle != nil {
                TroveSettingsRowDivider()
                TroveSettingsRow(TroveL10n.t("settings.general.storage_mode", fallback: "存储模式")) {
                    Text(appState.libraryKind.displayName)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if !appState.libraryPath.isEmpty {
                TroveSettingsRowDivider()
                TroveSettingsRow(TroveL10n.t("settings.general.location", fallback: "位置")) {
                    HStack(spacing: 8) {
                        Text(TroveSettingsHelpers.abbreviatedPath(appState.libraryPath))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(appState.libraryPath)
                        TroveGlassPillButton(
                            title: TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示"),
                            style: .subtle,
                            compact: true
                        ) {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: appState.libraryPath)])
                        }
                    }
                }
            }

            TroveSettingsRowDivider()

            HStack(spacing: 8) {
                TroveGlassPillButton(
                    title: TroveL10n.t("settings.general.new_or_migrate", fallback: "新建或迁移…"),
                    systemImage: "plus",
                    style: .subtle,
                    compact: true
                ) {
                    let mode: LibrarySetupWizardMode = (appState.libraryKind == .eagleLegacy && !appState.libraryPath.isEmpty)
                        ? .migrate(preselectedSource: appState.libraryPath)
                        : .create
                    appState.openSetupWizard(mode)
                    TroveSettingsHelpers.bringMainLibraryWindowToFront(for: appState.windowSessionId)
                }

                TroveGlassPillButton(
                    title: TroveL10n.t("settings.general.mount_folder", fallback: "挂载文件夹…"),
                    systemImage: "folder.badge.plus",
                    style: .subtle,
                    compact: true
                ) {
                    appState.openSetupWizard(.mountInPlace)
                    TroveSettingsHelpers.bringMainLibraryWindowToFront(for: appState.windowSessionId)
                }

                TroveGlassPillButton(
                    title: TroveL10n.t("settings.general.open_other_library", fallback: "打开其他资源库…"),
                    style: .subtle,
                    compact: true
                ) {
                    appState.openLibraryPanel()
                }

                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if appState.libHandle != nil && hasAnyConflict {
                TroveSettingsInlineNotice(
                    icon: "exclamationmark.triangle.fill",
                    tint: .red,
                    message: TroveL10n.f(
                        "settings.general.conflict_notice",
                        fallback: "检测到 %d 处同步冲突，当前已锁定只读保护。",
                        max(1, appState.syncConflictFiles.count + appState.cloudConflictVersions.count)
                    )
                ) {
                    TroveGlassPillButton(
                        title: TroveL10n.t("settings.general.resolve_action", fallback: "前往处理"),
                        style: .destructive,
                        compact: true
                    ) { appState.selectedSettingsTab = .sync }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            } else if appState.libHandle != nil
                && appState.libraryKind == .troveManaged
                && appState.isCloudSyncedPath
                && !appState.syncSafeMode
            {
                TroveSettingsInlineNotice(
                    icon: "icloud.fill",
                    tint: .orange,
                    message: TroveL10n.t(
                        "settings.general.cloud_tip_notice",
                        fallback: "当前资源库位于云同步目录，建议在「iCloud 同步」中开启 Sync-Safe 模式。"
                    )
                ) {
                    TroveGlassPillButton(
                        title: TroveL10n.t("settings.general.configure_action", fallback: "前往配置"),
                        style: .subtle,
                        compact: true
                    ) { appState.selectedSettingsTab = .sync }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
        }
    }

    private var inPlaceXmpSection: some View {
        let xmpDisabled = hasAnyConflict || !appState.isWritable
        return TroveSettingsSection(
            TroveL10n.t("settings.general.inplace_section", fallback: "原位文件夹与元数据互通"),
            footer: TroveL10n.t(
                "settings.general.inplace_footer",
                fallback: "互通 Adobe Lightroom Classic / Adobe Bridge 标准 .xmp 旁车文件（映射 xmp:Rating、dc:subject 与 dc:description）。"
            )
        ) {
            TroveSettingsRow(
                TroveL10n.t("settings.general.xmp_row", fallback: "XMP Sidecar 互通"),
                subtitle: appState.xmpMode.shortDescription
            ) {
                HStack(spacing: 0) {
                    TroveGlassSegmentedControl(
                        options: XmpSidecarMode.allCases,
                        selection: Binding(
                            get: { appState.xmpMode },
                            set: { appState.setXmpMode($0) }
                        ),
                        title: { $0.label },
                        compact: true,
                        animationsEnabled: animationsEnabled
                    )
                    .disabled(xmpDisabled)
                    .opacity(xmpDisabled ? 0.55 : 1.0)
                }
                .help(xmpDisabled ? appState.readOnlyReasonMessage : appState.xmpMode.shortDescription)
            }

            TroveSettingsRowDivider()
            TroveSettingsRow(
                TroveL10n.t("settings.general.xmp_sync_now", fallback: "立即同步 XMP"),
                subtitle: lastXmpSyncSummary
                    ?? TroveL10n.t(
                        "settings.general.xmp_sync_subtitle",
                        fallback: "手动扫描并双向同步当前原位库中所有素材的 .xmp 旁车元数据。"
                    )
            ) {
                HStack(spacing: 8) {
                    if isSyncingXmp {
                        ProgressView().controlSize(.small)
                    }
                    TroveGlassPillButton(
                        title: isSyncingXmp
                            ? TroveL10n.t("settings.general.xmp_syncing", fallback: "同步中…")
                            : TroveL10n.t("settings.general.xmp_sync_btn", fallback: "立即同步 XMP"),
                        systemImage: "arrow.triangle.2.circlepath",
                        style: .subtle,
                        isDisabled: xmpDisabled || appState.xmpMode == .off || isSyncingXmp,
                        compact: true
                    ) {
                        isSyncingXmp = true
                        Task { @MainActor in
                            defer { isSyncingXmp = false }
                            let dir = (appState.xmpMode == .read) ? "import" : "both"
                            if let res = await appState.syncInPlaceXmpSidecars(direction: dir) {
                                lastXmpSyncSummary = TroveL10n.f(
                                    "settings.general.xmp_sync_result",
                                    fallback: "已扫描 %d 项 · 导入 %d · 导出 %d · 错误 %d",
                                    res.scanned,
                                    res.imported,
                                    res.exported,
                                    res.errors.count
                                )
                            }
                        }
                    }
                }
                .help(xmpDisabled ? appState.readOnlyReasonMessage : TroveL10n.t("settings.general.xmp_sync_subtitle", fallback: "手动扫描并双向同步当前原位库中所有素材的 .xmp 旁车元数据。"))
            }

            if let rememberedDir = appState.rememberedInPlaceIngestDirectoryPath {
                TroveSettingsRowDivider()
                TroveSettingsRow(
                    TroveL10n.t("settings.general.remembered_ingest_dir", fallback: "记住的默认落盘目录"),
                    subtitle: TroveL10n.t(
                        "settings.general.remembered_ingest_dir_subtitle",
                        fallback: "在根目录或虚拟合集粘贴/采集时将直接写入此物理子目录"
                    )
                ) {
                    HStack(spacing: 8) {
                        Text(TroveSettingsHelpers.abbreviatedPath(rememberedDir))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 180, alignment: .trailing)
                            .help(rememberedDir)
                        TroveGlassPillButton(
                            title: TroveL10n.t("settings.general.reset_ingest_dir", fallback: "重置记住的落盘目录"),
                            systemImage: "arrow.counterclockwise",
                            style: .subtle,
                            compact: true
                        ) {
                            appState.clearRememberedInPlaceIngestDirectory()
                        }
                        .layoutPriority(1)
                    }
                }
            }
        }
    }

    private var diagnosticsSection: some View {
        TroveSettingsSection(TroveL10n.t("settings.general.diagnostics_section", fallback: "诊断与本地数据")) {
            TroveSettingsRow(TroveL10n.t("settings.general.app_support_dir", fallback: "应用支持目录")) {
                HStack(spacing: 8) {
                    Text(TroveSettingsHelpers.abbreviatedPath(TrovePaths.stateRoot().path))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 240, alignment: .trailing)
                        .help(TrovePaths.stateRoot().path)
                    TroveGlassPillButton(
                        title: TroveL10n.t("settings.general.open_in_finder", fallback: "在 Finder 打开"),
                        style: .subtle,
                        compact: true
                    ) {
                        NSWorkspace.shared.activateFileViewerSelecting([TrovePaths.stateRoot()])
                    }
                    .layoutPriority(1)
                }
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(
                TroveL10n.t("settings.general.diagnostics_row", fallback: "故障诊断"),
                subtitle: TroveL10n.t(
                    "settings.general.diagnostics_subtitle_zip",
                    fallback: "一键导出脱敏 .zip 诊断包（含环境配置、近期崩溃日志、SQLite/WAL 体检与采集/MCP 状态，自动剔除隐私路径与令牌）"
                )
            ) {
                TroveGlassPillButton(
                    title: TroveL10n.t("menu.export_diagnostics", fallback: "导出脱敏诊断包…"),
                    style: .subtle,
                    compact: true
                ) {
                    TroveDiagnostics.shared.presentExportDiagnosticsPanel(appState: appState)
                }
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(
                TroveL10n.t("settings.general.onboarding_row", fallback: "欢迎与快速上手引导"),
                subtitle: TroveL10n.t(
                    "settings.general.onboarding_subtitle",
                    fallback: "随时重温三模资源库、核心快捷键、隐私空间及浏览器扩展 / CLI / MCP 快捷入口"
                )
            ) {
                TroveGlassPillButton(
                    title: TroveL10n.t("settings.general.reopen_onboarding", fallback: "重新打开引导…"),
                    systemImage: "sparkles",
                    style: .subtle,
                    compact: true
                ) {
                    TroveSettingsHelpers.bringMainLibraryWindowToFront(for: appState.windowSessionId)
                    FirstRunOnboardingController.shared.present()
                }
            }
        }
    }
}

// MARK: - Pane 2: Browsing & Canvas (`SettingsTab.browsing`)

private struct BrowsingSettingsPane: View {
    @ObservedObject var appState: AppState
    @ViewState private var cacheMbText: String = "0 B"
    @ViewState private var showShortcutsPopover: Bool = false

    private var animationsEnabled: Bool {
        appState.displayOptions.enableAnimations
    }

    private func optionBinding<T>(
        _ keyPath: WritableKeyPath<CanvasDisplayOptions, T>,
        relayout: Bool
    ) -> Binding<T> {
        Binding(
            get: { appState.displayOptions[keyPath: keyPath] },
            set: { next in
                var updated = appState.displayOptions
                updated[keyPath: keyPath] = next
                appState.updateDisplayOptions(updated, relayout: relayout)
            }
        )
    }

    private var currentScreenEDRHeadroom: CGFloat {
        let screen = appState.wallView?.window?.screen ?? NSApp.keyWindow?.screen ?? NSScreen.main
        let h = MetalWallHostView.screenEDRHeadroom(for: screen)
        return max(h.current, h.potential)
    }

    var body: some View {
        TroveSettingsPaneShell(tab: .browsing) {
            layoutAndCardSection
            openActionSection
            previewMotionColorSection
            gpuCacheSection
            shortcutsSection
        }
        .onAppear { refreshCacheStats() }
        .troveOnChange(of: appState.windowSessionId) { _, _ in
            refreshCacheStats()
        }
    }

    private var layoutAndCardSection: some View {
        TroveSettingsSection(
            TroveL10n.t("settings.browsing.layout_section", fallback: "布局与卡片"),
            footer: TroveL10n.t(
                "settings.browsing.layout_footer",
                fallback: "间距、圆角与精细角标可在主窗口按 ⌘J 打开「显示选项」实时调节。"
            )
        ) {
            TroveSettingsRow(TroveL10n.t("settings.browsing.default_layout", fallback: "默认布局")) {
                TroveGlassSegmentedControl(
                    options: WallLayoutMode.allCases,
                    selection: Binding(
                        get: { appState.layoutMode },
                        set: { appState.setLayoutMode($0) }
                    ),
                    title: { $0.label },
                    compact: true,
                    animationsEnabled: animationsEnabled
                )
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(TroveL10n.t("settings.browsing.grid_fit", fallback: "网格适应模式")) {
                TroveGlassSegmentedControl(
                    options: GridFitMode.allCases,
                    selection: Binding(
                        get: { appState.gridFitMode },
                        set: { appState.setGridFitMode($0) }
                    ),
                    title: { $0.label },
                    compact: true,
                    animationsEnabled: animationsEnabled
                )
            }

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("settings.browsing.show_name", fallback: "在卡片下方显示标题"),
                subtitle: TroveL10n.t(
                    "settings.browsing.show_name_subtitle",
                    fallback: "仅控制文件名显示，不影响已开启的像素尺寸与文件大小信息"
                ),
                isOn: optionBinding(\.showName, relayout: true)
            )

            FlowLayout(spacing: 6, lineSpacing: 6) {
                TroveSettingsCheckChip(
                    title: TroveL10n.t("settings.browsing.show_dimensions", fallback: "显示像素尺寸"),
                    isOn: optionBinding(\.showDimensions, relayout: true)
                )
                TroveSettingsCheckChip(
                    title: TroveL10n.t("settings.browsing.show_file_size", fallback: "显示文件大小"),
                    isOn: optionBinding(\.showFileSize, relayout: true)
                )
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("settings.browsing.collapse_stacks", fallback: "叠放同类素材"),
                subtitle: TroveL10n.t(
                    "settings.browsing.collapse_stacks_subtitle",
                    fallback: "在素材墙自动收起连拍或同类变体叠放组"
                ),
                isOn: optionBinding(\.collapseStacks, relayout: true)
            )

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("viewopt.collapse_compounds", fallback: "合并复合资产"),
                subtitle: TroveL10n.t(
                    "settings.browsing.collapse_compounds_subtitle",
                    fallback: "将 RAW+JPG、字体族、PBR 材质包等复合资产聚合为单张卡片"
                ),
                isOn: optionBinding(\.collapseCompounds, relayout: true)
            )
        }
    }

    private var openActionSection: some View {
        TroveSettingsSection(
            TroveL10n.t("settings.open_action.section", fallback: "预览与打开方式"),
            footer: TroveL10n.t(
                "settings.open_action.footer",
                fallback: "默认全部使用 Trove 内置灯箱；随时可用 ⌥Space 或 ⌘Y 调出系统快速查看（QuickLook）。在音频波形列表与音视频灯箱中，空格键仍优先用于播放/暂停。"
            ),
            headerTrailing: {
                if !appState.assetOpenPreferences.isDefault {
                    TroveGlassPillButton(
                        title: TroveL10n.t("settings.open_action.reset_defaults", fallback: "恢复默认（全部内置灯箱）"),
                        style: .subtle,
                        compact: true
                    ) { appState.resetAssetOpenActions() }
                }
            }
        ) {
            TroveSettingsRow(TroveL10n.t("settings.open_action.trigger_space", fallback: "空格键（Space）")) {
                TroveSettingsMenuPicker(
                    options: AssetOpenAction.allCases,
                    selection: $appState.spaceOpenAction,
                    title: { $0.label },
                    accessibilityLabelText: TroveL10n.t("settings.open_action.trigger_space", fallback: "空格键（Space）")
                )
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(TroveL10n.t("settings.open_action.trigger_enter", fallback: "回车键（Enter）")) {
                TroveSettingsMenuPicker(
                    options: AssetOpenAction.allCases,
                    selection: $appState.enterOpenAction,
                    title: { $0.label },
                    accessibilityLabelText: TroveL10n.t("settings.open_action.trigger_enter", fallback: "回车键（Enter）")
                )
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(TroveL10n.t("settings.open_action.trigger_double_click", fallback: "双击素材")) {
                TroveSettingsMenuPicker(
                    options: AssetOpenAction.allCases,
                    selection: $appState.doubleClickOpenAction,
                    title: { $0.label },
                    accessibilityLabelText: TroveL10n.t("settings.open_action.trigger_double_click", fallback: "双击素材")
                )
            }
        }
    }

    private var previewMotionColorSection: some View {
        let edrHeadroom = currentScreenEDRHeadroom
        let supportsEDR = edrHeadroom > 1.0
        return TroveSettingsSection(TroveL10n.t("settings.section.preview_motion_color", fallback: "预览、动效与色彩")) {
            SettingsToggleRow(
                title: TroveL10n.t("viewopt.video_skimming", fallback: "悬停预览视频"),
                subtitle: TroveL10n.t("settings.video_skimming.subtitle", fallback: "鼠标划过视频卡片时实时拖动预览帧"),
                isOn: optionBinding(\.enableVideoSkimming, relayout: false)
            )

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("settings.hover_live_playback.title", fallback: "悬停实播动图与视频"),
                subtitle: TroveL10n.t("settings.hover_live_playback.subtitle", fallback: "在卡片上停留时自动以静音平滑播放"),
                isOn: optionBinding(\.enableHoverLivePlayback, relayout: false)
            )

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("viewopt.audio_hover_preview", fallback: "悬停试听音频"),
                subtitle: TroveL10n.t("settings.audio_hover_preview.subtitle", fallback: "鼠标悬停或横向划过音频卡片时快速试听，按空格可无缝续播"),
                isOn: optionBinding(\.enableAudioHoverPreview, relayout: false)
            )

            TroveSettingsRowDivider()

            TroveSettingsRow(TroveL10n.t("settings.audio_hover_volume.title", fallback: "悬停试听音量")) {
                HStack(spacing: 10) {
                    Image(systemName: appState.displayOptions.audioHoverVolume <= 0.01 ? "speaker.slash" : "speaker.wave.2.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding<Double>(
                            get: { Double(appState.displayOptions.audioHoverVolume) },
                            set: { newVal in
                                var next = appState.displayOptions
                                next.audioHoverVolume = Float(max(0.0, min(1.0, newVal)))
                                appState.updateDisplayOptions(next, relayout: false)
                            }
                        ),
                        in: 0.0...1.0
                    )
                    .frame(width: 148)
                    .disabled(!appState.displayOptions.enableAudioHoverPreview)
                    .troveNoFocusRing()
                    Text("\(Int((appState.displayOptions.audioHoverVolume * 100.0).rounded()))%")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }
                .opacity(appState.displayOptions.enableAudioHoverPreview ? 1.0 : 0.45)
            }

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("settings.audio_hover_modifier", fallback: "仅按住 ⌥ 悬停试听"),
                subtitle: TroveL10n.t("settings.audio_hover_modifier.subtitle", fallback: "避免划过大量音频素材时意外发声，按住 Option 键悬停再试听"),
                isOn: optionBinding(\.audioHoverRequireModifier, relayout: false)
            )
            .disabled(!appState.displayOptions.enableAudioHoverPreview)
            .opacity(appState.displayOptions.enableAudioHoverPreview ? 1.0 : 0.45)

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("viewopt.smooth_animations", fallback: "平滑缩放与过渡动效"),
                subtitle: TroveL10n.t("settings.smooth_animations.subtitle", fallback: "关闭或开启系统「减弱动态效果」时将切换为即时响应"),
                isOn: optionBinding(\.enableAnimations, relayout: false)
            )

            TroveSettingsRowDivider()

            TroveSettingsRow(TroveL10n.t("settings.browsing.hdr_display", fallback: "HDR / EDR 显示")) {
                TroveSettingsMenuPicker(
                    options: WallHDRDisplayMode.allCases,
                    selection: optionBinding(\.hdrDisplayMode, relayout: false),
                    title: { $0.label }
                )
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(TroveL10n.t("settings.browsing.display_range", fallback: "当前显示器动态范围")) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(supportsEDR ? Color.green : Color.secondary.opacity(0.45))
                        .frame(width: 6, height: 6)
                    Text(
                        supportsEDR
                            ? TroveL10n.f("settings.browsing.edr_supported", fallback: "支持 EDR · 最高 %.1f×", Double(edrHeadroom))
                            : TroveL10n.t("settings.browsing.sdr_only", fallback: "当前显示器为 SDR")
                    )
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(TroveL10n.t("settings.browsing.lightbox_bg", fallback: "灯箱与审片画布背景")) {
                TroveSettingsMenuPicker(
                    options: LightboxStageBackground.allCases,
                    selection: $appState.lightboxStageBackground,
                    title: { $0.label }
                )
            }
        }
    }

    private var gpuCacheSection: some View {
        TroveSettingsSection(TroveL10n.t("settings.browsing.cache_section", fallback: "性能与显存缓存")) {
            TroveSettingsRow(TroveL10n.t("settings.browsing.gpu_cache_row", fallback: "当前 GPU 纹理与内存占用")) {
                HStack(spacing: 10) {
                    Text(cacheMbText)
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    TroveGlassPillButton(
                        title: TroveL10n.t("settings.browsing.clear_cache", fallback: "清空纹理缓存"),
                        style: .subtle,
                        compact: true
                    ) {
                        appState.mediaPipeline?.clear()
                        refreshCacheStats()
                        appState.wallView?.requestRender()
                    }
                }
            }
        }
    }

    private var shortcutsSection: some View {
        TroveSettingsSection(
            TroveL10n.t("settings.browsing.shortcuts_section", fallback: "快捷键速查"),
            footer: TroveL10n.t(
                "settings.browsing.shortcuts_footer",
                fallback: "全键盘浏览、审片标注与窗口切换均原生支持 macOS 快捷键，可随时展开完整列表查阅。"
            )
        ) {
            TroveSettingsRow(
                TroveL10n.t("settings.browsing.shortcuts_row", fallback: "键盘操作参考"),
                subtitle: TroveL10n.t(
                    "settings.browsing.shortcuts_subtitle",
                    fallback: "快速跳转、布局缩放、灯箱对比、星级审片与隐私老板键"
                )
            ) {
                TroveGlassPillButton(
                    title: TroveL10n.t("settings.browsing.view_all_shortcuts", fallback: "查看全部快捷键"),
                    systemImage: "keyboard",
                    style: .subtle,
                    compact: true
                ) { showShortcutsPopover.toggle() }
                .popover(isPresented: $showShortcutsPopover, arrowEdge: .trailing) {
                    SettingsKeyboardShortcutsPopover(onClose: { showShortcutsPopover = false })
                }
            }

            FlowLayout(spacing: 6, lineSpacing: 6) {
                SettingsShortcutHighlightPill(keys: "⌘K", label: TroveL10n.t("settings.shortcut.quick_jump", fallback: "快速跳转")).equatable()
                SettingsShortcutHighlightPill(keys: "⌘1–4", label: TroveL10n.t("settings.shortcut.switch_layout", fallback: "切换布局")).equatable()
                SettingsShortcutHighlightPill(keys: "⌘J", label: TroveL10n.t("settings.shortcut.view_options", fallback: "显示选项")).equatable()
                SettingsShortcutHighlightPill(keys: "⌘⇧H", label: TroveL10n.t("settings.shortcut.boss_key", fallback: "老板键遮罩")).equatable()
                SettingsShortcutHighlightPill(keys: "⌥⌘I", label: TroveL10n.termInspector).equatable()
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
    }

    private func refreshCacheStats() {
        let bytes = appState.mediaPipeline?.currentBytes ?? 0
        let count = appState.mediaPipeline?.cachedCount ?? 0
        cacheMbText = TroveL10n.f(
            "settings.browsing.cache_stats_fmt",
            fallback: "%@（%d 项）",
            TroveFormat.formatStorageBytes(Int64(bytes)),
            count
        )
    }
}

// MARK: - Pane 3: Local Intelligence (`SettingsTab.intelligence`)

private struct IntelligenceSettingsPane: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var models: AIModelManager
    @ObservedObject private var scheduler: TroveBackgroundScheduler
    @ObservedObject private var vlm: LocalVLMHub

    @ViewState private var vlmTestStatus: String? = nil
    @ViewState private var vlmTestOK: Bool = false

    init(appState: AppState, models: AIModelManager) {
        self.appState = appState
        self._models = ObservedObject(wrappedValue: models)
        self._scheduler = ObservedObject(wrappedValue: TroveBackgroundScheduler.shared)
        self._vlm = ObservedObject(wrappedValue: LocalVLMHub.shared)
    }

    private var modelTotalBytes: Int64 {
        models.packDiskBytes.values.reduce(0, +)
    }

    private var animationsEnabled: Bool {
        appState.displayOptions.enableAnimations
    }

    var body: some View {
        TroveSettingsPaneShell(tab: .intelligence) {
            searchAndDownloadSection
            schedulerSection
            vlmSection
            RemoteGPUWorkerSettingsSection(appState: appState)
            modelsAndStudioSection
        }
        .onAppear {
            models.refreshStatus()
            scheduler.refreshSystemPowerAndThermalState()
        }
    }

    private var searchAndDownloadSection: some View {
        TroveSettingsSection(TroveL10n.t("settings.ai.search_download_section", fallback: "搜索与模型下载偏好")) {
            TroveSettingsRow(TroveL10n.t("settings.ai.semantic_sensitivity", fallback: "默认语义匹配范围")) {
                TroveGlassSegmentedControl(
                    options: SemanticSensitivity.allCases,
                    selection: $appState.semanticSensitivity,
                    title: { $0.label },
                    compact: true,
                    animationsEnabled: animationsEnabled
                )
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(TroveL10n.t("settings.ai.model_mirror", fallback: "模型下载源")) {
                TroveSettingsMenuPicker(
                    options: AIModelMirror.allCases,
                    selection: $models.mirror,
                    title: { $0.conciseLabel }
                )
            }

            if models.mirror == .custom {
                TroveSettingsRowDivider()
                TroveSettingsRow(TroveL10n.t("settings.ai.mirror_url", fallback: "镜像地址")) {
                    TroveGlassTextField(
                        placeholder: "https://hf-mirror.com",
                        text: $models.customMirrorBase,
                        font: .caption.monospaced(),
                        showsClearButton: true,
                        paddingH: 9,
                        paddingV: 5
                    )
                    .frame(width: 240)
                }
            }
        }
    }

    private var schedulerSection: some View {
        TroveSettingsSection(TroveL10n.t("settings.ai.scheduler_section", fallback: "后台热控与自动增量调度")) {
            TroveSettingsRow(TroveL10n.t("settings.ai.system_state", fallback: "当前系统状态")) {
                HStack(spacing: 6) {
                    AIStatusBadge(
                        scheduler.thermalStateDisplayLabel,
                        style: scheduler.throttleLevel == .paused
                            ? .warning
                            : (scheduler.throttleLevel == .elevated ? .accent : .active)
                    )
                    if scheduler.isLowPowerMode {
                        AIStatusBadge(TroveL10n.t("settings.ai.low_power_mode", fallback: "低电量模式"), style: .warning)
                    }
                }
            }

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("settings.ai.thermal_pause", fallback: "高热状态自动暂停后台 AI"),
                subtitle: TroveL10n.t("settings.ai.thermal_pause.subtitle", fallback: "监听 Mac 系统温度，过热时自动暂停并在降温后恢复"),
                isOn: $scheduler.autoPauseOnThermalPressure
            )

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("settings.ai.low_power_throttle", fallback: "低电量模式下限制后台并发"),
                subtitle: TroveL10n.t("settings.ai.low_power_throttle.subtitle", fallback: "开启低电量模式时降为单路节流以延长电池续航"),
                isOn: $scheduler.throttleDuringLowPower
            )

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("settings.ai.interaction_yield", fallback: "120Hz 滚动与缩放交互期间自动让路"),
                subtitle: TroveL10n.t("settings.ai.interaction_yield.subtitle", fallback: "CoreML 优先调度至 ANE，避免争抢 Metal 渲染帧率"),
                isOn: $scheduler.throttleDuringInteraction
            )

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("settings.ai.auto_enqueue", fallback: "导入 / 监控 / 浏览器采集后自动增量入队"),
                subtitle: TroveL10n.t("settings.ai.auto_enqueue.subtitle", fallback: "新素材入库后自动防抖并触发选中的后台索引任务"),
                isOn: $scheduler.autoEnqueueAfterIngest
            )

            if scheduler.autoEnqueueAfterIngest {
                FlowLayout(spacing: 6, lineSpacing: 6) {
                    TroveSettingsCheckChip(title: TroveL10n.t("settings.ai.chip_ocr", fallback: "图内文字 (OCR)"), isOn: $scheduler.autoEnqueueOCR)
                    TroveSettingsCheckChip(title: TroveL10n.t("settings.ai.chip_semantic", fallback: "画面语义索引（仅已装模型）"), isOn: $scheduler.autoEnqueueSemantic)
                    TroveSettingsCheckChip(title: TroveL10n.t("settings.ai.chip_face", fallback: "人物人脸检测（仅已装模型）"), isOn: $scheduler.autoEnqueueFace)
                    TroveSettingsCheckChip(title: TroveL10n.t("settings.ai.chip_culling", fallback: "AI 辅助审片"), isOn: $scheduler.autoEnqueueSmartCulling)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
        }
    }

    private var vlmSection: some View {
        let isLoopbackSafe = LocalVLMHub.isStrictlyLoopbackURL(vlm.effectiveEndpoint)
        return TroveSettingsSection(
            TroveL10n.t("settings.ai.vlm_section", fallback: "Local VLM 视觉理解引擎"),
            footer: TroveL10n.t("settings.ai.vlm_footer", fallback: "聚焦本机 Ollama（127.0.0.1:11434），亦支持 LM Studio 与 mlx-vlm 回环服务，绝不上传素材至任何云端。")
        ) {
            TroveSettingsRow(TroveL10n.t("settings.ai.vlm_backend", fallback: "推理后端")) {
                TroveSettingsMenuPicker(options: LocalVLMBackend.allCases, selection: $vlm.backend, title: { $0.label })
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(TroveL10n.t("settings.ai.vlm_endpoint", fallback: "本机端点")) {
                HStack(spacing: 8) {
                    TroveGlassTextField(
                        placeholder: vlm.backend.defaultBaseURL,
                        text: $vlm.customEndpoint,
                        font: .caption.monospaced(),
                        paddingH: 9,
                        paddingV: 5
                    )
                    .frame(width: 210)

                    AIStatusBadge(
                        isLoopbackSafe
                            ? TroveL10n.t("settings.ai.vlm_loopback_ok", fallback: "回环安全")
                            : TroveL10n.t("settings.ai.vlm_loopback_blocked", fallback: "非本机已拦截"),
                        style: isLoopbackSafe ? .active : .warning
                    )
                }
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(
                TroveL10n.t("settings.ai.vlm_model", fallback: "视觉模型"),
                subtitle: vlm.availableModels.isEmpty
                    ? TroveL10n.t("settings.ai.vlm_model_empty", fallback: "可直接输入自定义模型名称，或点按下方「探测本机服务」获取列表")
                    : TroveL10n.f("settings.ai.vlm_model_found", fallback: "已探测到 %d 个本机模型，可快捷选取或直接输入自定义模型", vlm.availableModels.count)
            ) {
                HStack(spacing: 6) {
                    TroveGlassTextField(
                        placeholder: TroveL10n.t("settings.ai.vlm_model_placeholder", fallback: "如 qwen2.5vl / qwen3-vl / gemma3"),
                        text: $vlm.selectedModelName,
                        font: .caption.monospaced(),
                        showsClearButton: true,
                        paddingH: 9,
                        paddingV: 5
                    )
                    .frame(width: vlm.availableModels.isEmpty ? 210 : 178)

                    if !vlm.availableModels.isEmpty {
                        Menu {
                            ForEach(vlm.availableModels, id: \.self) { modelName in
                                Button { vlm.selectedModelName = modelName } label: {
                                    if vlm.selectedModelName == modelName {
                                        Label(modelName, systemImage: "checkmark")
                                    } else {
                                        Text(modelName)
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 24)
                                .background(
                                    TroveGlassTokens.controlSurfaceFill,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.5)
                                        .allowsHitTesting(false)
                                )
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .troveNoFocusRing()
                        .help(TroveL10n.t("settings.ai.vlm_pick_model_help", fallback: "从已探测到的本机模型列表中选取"))
                        .accessibilityLabel(TroveL10n.t("settings.ai.vlm_pick_model_a11y", fallback: "选取已探测的视觉模型"))
                    }
                }
            }

            TroveSettingsRowDivider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TroveGlassPillButton(
                        title: vlm.isProbing
                            ? TroveL10n.t("settings.ai.vlm_probing", fallback: "探测中…")
                            : TroveL10n.t("settings.ai.vlm_probe_btn", fallback: "探测本机服务"),
                        systemImage: "antenna.radiowaves.left.and.right",
                        style: .subtle,
                        isDisabled: vlm.isProbing,
                        compact: true
                    ) {
                        Task {
                            _ = await vlm.probeLocalServers()
                            vlmTestStatus = vlm.lastStatusMessage
                            vlmTestOK = vlm.discoveredServers.contains(where: \.isReachable)
                        }
                    }

                    TroveGlassPillButton(
                        title: TroveL10n.t("settings.ai.vlm_test_btn", fallback: "测试连接"),
                        style: .accent,
                        isDisabled: vlm.isProbing || !isLoopbackSafe,
                        compact: true
                    ) {
                        Task {
                            let res = await vlm.testCurrentConfiguration()
                            vlmTestOK = res.ok
                            vlmTestStatus = res.message
                        }
                    }

                    Spacer()
                }

                if !vlm.discoveredServers.isEmpty {
                    FlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(vlm.discoveredServers) { srv in
                            Button {
                                vlm.applyDiscoveredServer(srv)
                            } label: {
                                let statusText = srv.isReachable
                                    ? TroveL10n.f("settings.ai.vlm_models_count", fallback: "%d 模型", srv.models.count)
                                    : TroveL10n.t("settings.ai.vlm_not_running", fallback: "未运行")
                                AIStatusBadge(
                                    "\(srv.backend.shortLabel): \(statusText)",
                                    style: srv.isReachable ? .active : .neutral
                                )
                            }
                            .buttonStyle(.plain)
                            .troveNoFocusRing()
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if let status = vlmTestStatus, !status.isEmpty {
                TroveSettingsInlineNotice(
                    icon: vlmTestOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                    tint: vlmTestOK ? .green : .orange,
                    message: status
                )
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("settings.ai.shadow_tags", fallback: "分析后自动写入独立 Shadow Tags"),
                subtitle: TroveL10n.t("settings.ai.shadow_tags.subtitle", fallback: "单独用于语义与检索扩展，绝不修改或污染你的手工标签"),
                isOn: $vlm.writeShadowTagsOnEnrich
            )
        }
    }

    private var modelsAndStudioSection: some View {
        TroveSettingsSection(
            TroveL10n.t("settings.ai.models_studio_section", fallback: "本地模型与智能中心"),
            footer: TroveL10n.t("settings.ai.models_studio_footer", fallback: "所有智能分析均在本机 Mac 上离线完成；标记为禁止 AI 索引的文件夹会被自动跳过，且绝不修改原始文件。")
        ) {
            TroveSettingsRow(TroveL10n.t("settings.ai.shared_models_dir", fallback: "共享模型目录")) {
                HStack(spacing: 8) {
                    Text(TroveFormat.formatStorageBytes(
                        modelTotalBytes,
                        zeroLabel: TroveL10n.t("settings.ai.models_zero_usage", fallback: "未占用")
                    ))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    TroveGlassPillButton(
                        title: TroveL10n.t("settings.general.open_in_finder", fallback: "在 Finder 打开"),
                        style: .subtle,
                        compact: true
                    ) {
                        NSWorkspace.shared.activateFileViewerSelecting([AIModelManager.modelsRootDir])
                    }
                }
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(
                TroveL10n.t("settings.ai.studio_row", fallback: "智能中心"),
                subtitle: TroveL10n.t("settings.ai.studio_subtitle", fallback: "管理当前资源库语义 / 人脸 / OCR 索引、模型下载队列与缓存清理")
            ) {
                TroveGlassPillButton(
                    title: TroveL10n.t("settings.ai.open_studio", fallback: "打开智能中心…"),
                    systemImage: "sparkles",
                    style: .subtle,
                    compact: true
                ) {
                    appState.openAIStudio(tab: .overview)
                    TroveSettingsHelpers.bringMainLibraryWindowToFront(for: appState.windowSessionId)
                }
            }
        }
    }
}

// MARK: - Compact Keyboard Shortcuts Reference Popover & Inline Preview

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

private struct SettingsShortcutHighlightPill: View, Equatable {
    let keys: String
    let label: String

    var body: some View {
        HStack(spacing: 6) {
            Text(keys)
                .font(.caption2.weight(.semibold).monospaced())
                .foregroundStyle(.primary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    TroveGlassTokens.controlSurfaceFill,
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.5)
                        .allowsHitTesting(false)
                )
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .troveRecessedWell(cornerRadius: 7)
    }
}

private struct SettingsKeyboardShortcutsPopover: View {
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
                    SettingsShortcutEntry(keys: "⌘J / ⌥⌘I", label: TroveL10n.t("settings.shortcuts.viewopt_inspector", fallback: "显示视图选项 / 切换检查器")),
                    SettingsShortcutEntry(keys: "⌘⇧M / ⌥⌘P", label: TroveL10n.t("settings.shortcuts.moodboard_float", fallback: "情绪板 / 悬浮置顶参考板")),
                    SettingsShortcutEntry(keys: "⌘⇧N / ⌘⇧O", label: TroveL10n.t("settings.shortcuts.windows", fallback: "新建独立窗口 / 新窗口打开库")),
                    SettingsShortcutEntry(keys: "⌘⇧H", label: TroveL10n.t("settings.shortcuts.boss_key_desc", fallback: "老板键（全窗模糊与静音遮罩）")),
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
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("settings.shortcuts.popover_title", fallback: "Trove 快捷键速查"))
                    .font(.headline)
                Spacer()
                Button(TroveL10n.t("common.done", fallback: "完成")) {
                    onClose()
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
                .troveNoFocusRing()
            }

            TroveGlassDivider()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Self.groups) { group in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(group.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            VStack(spacing: 4) {
                                ForEach(group.entries) { item in
                                    HStack(spacing: 10) {
                                        Text(item.label)
                                            .font(.caption)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer(minLength: 8)
                                        Text(item.keys)
                                            .font(.caption.weight(.medium).monospaced())
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(
                                                TroveGlassTokens.controlSurfaceFill,
                                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                    .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.5)
                                                    .allowsHitTesting(false)
                                            )
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                }
                .padding(.trailing, 4)
            }
            .frame(maxHeight: 340)
        }
        .padding(14)
        .frame(width: 400)
    }
}
