import AppKit
import Foundation
import SwiftUI

// MARK: - Sidebar Scope, Sort Order & Row Snapshot Models

enum LibraryManagerScope: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all
    case pinned
    case attention
    case troveManaged
    case inPlaceFolder
    case eagleLegacy
    case applePhotos
    case icloudDiscovered

    static let kindScopes: [LibraryManagerScope] = [
        .troveManaged,
        .inPlaceFolder,
        .eagleLegacy,
        .applePhotos
    ]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            return TroveL10n.t("libmgr.sidebar.all", fallback: "全部资源库")
        case .pinned:
            return TroveL10n.t("libmgr.sidebar.pinned", fallback: "已置顶")
        case .attention:
            return TroveL10n.t("libmgr.sidebar.attention", fallback: "需关注")
        case .troveManaged:
            return TroveL10n.t("libmgr.sidebar.kind.trove", fallback: "原生库")
        case .inPlaceFolder:
            return TroveL10n.t("libmgr.sidebar.kind.inplace", fallback: "原位文件夹")
        case .eagleLegacy:
            return TroveL10n.t("libmgr.sidebar.kind.eagle", fallback: "Eagle 兼容库")
        case .applePhotos:
            return TroveL10n.t("libmgr.sidebar.kind.apple_photos", fallback: "Apple 照片")
        case .icloudDiscovered:
            return TroveL10n.t("libmgr.sidebar.icloud_discovered", fallback: "iCloud 中发现")
        }
    }

    var systemImage: String {
        switch self {
        case .all:
            return "books.vertical"
        case .pinned:
            return "pin"
        case .attention:
            return "exclamationmark.triangle"
        case .troveManaged:
            return "shippingbox"
        case .inPlaceFolder:
            return "folder.badge.gearshape"
        case .eagleLegacy:
            return "tray.2"
        case .applePhotos:
            return "photo.on.rectangle.angled"
        case .icloudDiscovered:
            return "icloud"
        }
    }

    var tintColor: Color {
        switch self {
        case .all, .pinned, .troveManaged, .icloudDiscovered:
            return .accentColor
        case .attention:
            return .orange
        case .inPlaceFolder:
            return .teal
        case .eagleLegacy:
            return .orange
        case .applePhotos:
            return .pink
        }
    }
}

enum LibraryManagerSortOrder: String, CaseIterable, Identifiable, Hashable, Sendable {
    case lastOpened
    case name
    case itemCount

    var id: String { rawValue }

    var label: String {
        switch self {
        case .lastOpened:
            return TroveL10n.t("libmgr.sort.recent", fallback: "最近打开")
        case .name:
            return TroveL10n.t("libmgr.sort.name", fallback: "按名称")
        case .itemCount:
            return TroveL10n.t("libmgr.sort.items", fallback: "按素材数")
        }
    }
}

struct LibraryCatalogRow: Identifiable, Equatable, Sendable {
    let canonicalKey: String
    let path: String
    let name: String
    let kind: LibraryKind
    let isApplePhotos: Bool
    let isPinned: Bool
    let isCurrentWindow: Bool
    let isOpenInOtherWindow: Bool
    let isOffline: Bool
    let isReadOnly: Bool
    let readOnlyTooltip: String?
    let hasSyncConflict: Bool
    let isICloud: Bool
    let isCatalogDataless: Bool
    let cloudProviderName: String?
    let itemCount: Int
    let folderCount: Int?
    let lastOpened: Double

    var id: String { canonicalKey }

    var needsAttention: Bool {
        isOffline || hasSyncConflict || isReadOnly
    }

    var canSwitch: Bool {
        !isCurrentWindow && !isOffline
    }

    var canOpenInNewWindow: Bool {
        !isOffline
    }

    var iconSystemName: String {
        if isApplePhotos {
            return "photo.on.rectangle.angled"
        }
        switch kind {
        case .troveManaged:
            return "shippingbox"
        case .inPlaceFolder:
            return "folder.badge.gearshape"
        case .eagleLegacy:
            return "tray.2"
        }
    }

    var kindLabel: String {
        if isApplePhotos {
            return TroveL10n.t("libmgr.badge.apple_photos", fallback: "Apple 照片")
        }
        return kind.badgeLabel
    }

    var friendlyLocation: String {
        LibraryManagerFormatting.friendlyLocationLabel(for: path, isApplePhotos: isApplePhotos)
    }

    func matches(scope: LibraryManagerScope) -> Bool {
        switch scope {
        case .all:
            return true
        case .pinned:
            return isPinned
        case .attention:
            return needsAttention
        case .troveManaged:
            return kind == .troveManaged && !isApplePhotos
        case .inPlaceFolder:
            return kind == .inPlaceFolder && !isApplePhotos
        case .eagleLegacy:
            return kind == .eagleLegacy
        case .applePhotos:
            return isApplePhotos
        case .icloudDiscovered:
            return false
        }
    }

    func matches(queryLower: String) -> Bool {
        guard !queryLower.isEmpty else { return true }
        let terms = queryLower.split(separator: " ").map(String.init)
        guard !terms.isEmpty else { return true }
        let haystack = [
            name,
            path,
            friendlyLocation,
            LibraryManagerFormatting.abbreviatedPath(path),
            kindLabel,
            cloudProviderName ?? ""
        ]
        .joined(separator: " ")
        .lowercased()
        return terms.allSatisfy { haystack.contains($0) }
    }
}

struct LibraryManagerCurrentRowMenuConfig: Equatable, Sendable {
    let isInPlaceLibrary: Bool
    let isReconcilingInPlace: Bool
    let isInPlaceOfflineReadOnly: Bool
    let isTroveManaged: Bool
    let isApplePhotos: Bool
    let isWritable: Bool
    let isICloudLibrary: Bool
    let hasConflicts: Bool
}

struct LibraryManagerCurrentRowMenuActions {
    let onReconcile: () -> Void
    let onImportApplePhotos: () -> Void
    let onCloudMove: () -> Void
    let onSyncSettings: () -> Void
}

// MARK: - Formatting & Friendly Location Helpers

enum LibraryManagerFormatting {
    private static let formatterLock = NSLock()
    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    private static let cloudDocsMarker = "/Library/Mobile Documents/com~apple~CloudDocs"
    private static let mobileDocsMarker = "/Library/Mobile Documents/"

    static func canonicalPathKey(_ path: String) -> String {
        AppState.canonicalLibraryPathKey(path)
    }

    static func abbreviatedPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home {
            return "~"
        }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }

    /// Converts raw macOS POSIX paths into calm, human-readable locations:
    /// - Apple Photos → "系统照片图库" / "System Photo Library"
    /// - `/Library/Mobile Documents/com~apple~CloudDocs/...` → `iCloud Drive ▸ ...`
    /// - Strips redundant `.trovelib` / `.library` bundle leaf components
    static func friendlyLocationLabel(for path: String, isApplePhotos: Bool = false) -> String {
        if isApplePhotos {
            return TroveL10n.t("libmgr.path.apple_photos", fallback: "系统照片图库")
        }

        var normalized = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        guard !normalized.isEmpty else { return "" }

        let icloudTitle = TroveL10n.t("libmgr.path.icloud_drive", fallback: "iCloud Drive")

        if let range = normalized.range(of: cloudDocsMarker) {
            let suffix = String(normalized[range.upperBound...])
            var parts = suffix.split(separator: "/").map(String.init)
            if let last = parts.last, isBundleLeaf(last) {
                parts.removeLast()
            }
            if parts.isEmpty {
                return icloudTitle
            }
            return ([icloudTitle] + parts).joined(separator: " ▸ ")
        }

        if let range = normalized.range(of: mobileDocsMarker) {
            let suffix = String(normalized[range.upperBound...])
            var parts = suffix.split(separator: "/").map(String.init)
            if !parts.isEmpty {
                parts.removeFirst() // Drop ubiquitous container identifier
            }
            if parts.first == "Documents" {
                parts.removeFirst()
            }
            if let last = parts.last, isBundleLeaf(last) {
                parts.removeLast()
            }
            if parts.isEmpty {
                return icloudTitle
            }
            return ([icloudTitle] + parts).joined(separator: " ▸ ")
        }

        let url = URL(fileURLWithPath: normalized)
        let leaf = url.lastPathComponent
        if isBundleLeaf(leaf) {
            let parentPath = url.deletingLastPathComponent().path
            if !parentPath.isEmpty && parentPath != normalized {
                return abbreviatedPath(parentPath)
            }
        }
        return abbreviatedPath(normalized)
    }

    private static func isBundleLeaf(_ component: String) -> Bool {
        let lower = component.lowercased()
        return lower.hasSuffix(".trovelib") || lower.hasSuffix(".library")
    }

    static func relativeOpenedLabel(timestamp: Double, now: Date = Date()) -> String? {
        guard timestamp > 0 else { return nil }
        let date = Date(timeIntervalSince1970: timestamp)
        let localeId = TroveL10n.activeLanguageCode
        let formatted = formatterLock.withLock {
            if relativeFormatter.locale?.identifier != localeId {
                relativeFormatter.locale = Locale(identifier: localeId)
            }
            return relativeFormatter.localizedString(for: date, relativeTo: now)
        }
        return localeId.hasPrefix("zh") ? TroveFormat.spaceCJKRelativeTime(formatted) : formatted
    }
}

// MARK: - Grounded Grouped Inset Section (Apple System Settings / Passwords Craft)

struct LibraryManagerGroupedSection<Content: View>: View {
    let title: String
    let count: Int?
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    init(
        title: String,
        count: Int? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.count = count
        self.content = content
    }

    private var borderColor: Color {
        (reduceTransparency || contrast == .increased)
            ? Color(nsColor: .separatorColor)
            : TroveGlassTokens.hairlineDivider
    }

    private var borderWidth: CGFloat {
        if contrast == .increased { return 1.25 }
        return reduceTransparency ? 1.0 : 0.5
    }

    var body: some View {
        let containerShape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                if let count {
                    Text("\(count)")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(contrast == .increased ? .secondary : .tertiary)
                }
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: containerShape)
            .clipShape(containerShape)
            .overlay(
                containerShape
                    .strokeBorder(borderColor, lineWidth: borderWidth)
                    .allowsHitTesting(false)
            )
        }
    }
}

struct LibraryManagerSectionDivider: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Rectangle()
            .fill(
                (reduceTransparency || contrast == .increased)
                    ? Color(nsColor: .separatorColor)
                    : TroveGlassTokens.hairlineDivider
            )
            .frame(height: contrast == .increased ? 1.0 : 0.5)
            .padding(.leading, 50)
            .padding(.trailing, 14)
            .accessibilityHidden(true)
    }
}

// MARK: - Serene 2-Line Library Directory Row (Grounded Surface, Concentric Selection, Fixed Slots)

struct LibraryManagerRow: View, Equatable {
    let row: LibraryCatalogRow
    let isSelected: Bool
    let animationsEnabled: Bool
    let currentMenuConfig: LibraryManagerCurrentRowMenuConfig?
    let currentMenuActions: LibraryManagerCurrentRowMenuActions?
    let onSelect: () -> Void
    let onSwitch: () -> Void
    let onOpenInNewWindow: () -> Void
    let onTogglePin: () -> Void
    let onUpgradeEagle: () -> Void
    let onResolveConflicts: () -> Void
    let onRevealInFinder: () -> Void
    let onCopyPath: () -> Void
    let onRequestRemove: () -> Void

    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewState private var isHovered: Bool = false

    static func == (lhs: LibraryManagerRow, rhs: LibraryManagerRow) -> Bool {
        lhs.row == rhs.row
            && lhs.isSelected == rhs.isSelected
            && lhs.animationsEnabled == rhs.animationsEnabled
            && lhs.currentMenuConfig == rhs.currentMenuConfig
    }

    private var iconTint: Color {
        if row.isOffline { return .secondary }
        if row.isApplePhotos { return .pink }
        switch row.kind {
        case .troveManaged: return .accentColor
        case .inPlaceFolder: return .teal
        case .eagleLegacy: return .orange
        }
    }

    private var selectionFill: Color {
        if isSelected {
            if reduceTransparency {
                return appearsActive
                    ? Color.accentColor.opacity(0.18)
                    : Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
            }
            return appearsActive ? TroveGlassTokens.rowSelectedFill : TroveGlassTokens.rowHoverFill
        }
        if isHovered {
            return TroveGlassTokens.rowHoverFill
        }
        return .clear
    }

    private var selectionBorderColor: Color {
        guard isSelected else { return .clear }
        if contrast == .increased {
            return appearsActive ? Color.accentColor : Color(nsColor: .separatorColor)
        }
        if reduceTransparency {
            return appearsActive ? Color.accentColor.opacity(0.55) : Color(nsColor: .separatorColor)
        }
        return .clear
    }

    private var selectionBorderWidth: CGFloat {
        guard isSelected else { return 0 }
        if contrast == .increased { return 1.5 }
        return reduceTransparency ? 1.0 : 0
    }

    private var pinLabel: String {
        row.isPinned
            ? TroveL10n.t("libmgr.action.unpin", fallback: "取消置顶")
            : TroveL10n.t("libmgr.action.pin", fallback: "置顶资源库")
    }

    private var newWindowLabel: String {
        row.isOpenInOtherWindow
            ? TroveL10n.t("libmgr.action.focus_window", fallback: "切换至已打开窗口")
            : TroveL10n.t("libmgr.action.open_new_window", fallback: "在新窗口打开")
    }

    private var metadataSuffix: String {
        var parts: [String] = [
            row.kindLabel,
            TroveL10n.f(
                "day0.item_count_fmt",
                fallback: "%@ 项",
                TroveFormat.count(row.itemCount)
            )
        ]
        if let relative = LibraryManagerFormatting.relativeOpenedLabel(timestamp: row.lastOpened) {
            parts.append(relative)
        }
        return "· " + parts.joined(separator: " · ")
    }

    private var accessibilitySummary: String {
        var parts: [String] = [row.name, row.kindLabel]
        if row.hasSyncConflict {
            parts.append(TroveL10n.t("libmgr.badge.conflict", fallback: "同步冲突"))
        } else if row.isOffline {
            parts.append(TroveL10n.t("libmgr.badge.offline", fallback: "离线"))
        } else if row.isReadOnly {
            parts.append(TroveL10n.t("libmgr.badge.readonly", fallback: "只读"))
        } else if row.isCurrentWindow {
            parts.append(TroveL10n.t("libmgr.badge.current", fallback: "当前"))
        } else if row.isOpenInOtherWindow {
            parts.append(TroveL10n.t("libmgr.badge.other_window", fallback: "其他窗口已打开"))
        } else if row.isCatalogDataless {
            parts.append(TroveL10n.t("libmgr.badge.cloud_only", fallback: "仅在云端"))
        }
        parts.append(row.friendlyLocation)
        parts.append(metadataSuffix)
        return parts.joined(separator: ", ")
    }

    private var shouldShowPinAction: Bool {
        row.isPinned || isHovered || isSelected || contrast == .increased
    }

    var body: some View {
        let highlightShape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        HStack(alignment: .center, spacing: 8) {
            Button(action: onSelect) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: row.iconSystemName)
                        .font(.system(size: 20, weight: .regular))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(iconTint)
                        .frame(width: 28, height: 28, alignment: .center)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .center, spacing: 6) {
                            Text(row.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(row.isOffline ? .secondary : .primary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if row.isCatalogDataless {
                                Image(systemName: "icloud.and.arrow.down")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .help(TroveL10n.t("libmgr.badge.cloud_only", fallback: "仅在云端"))
                                    .accessibilityLabel(TroveL10n.t("libmgr.badge.cloud_only", fallback: "仅在云端"))
                            } else if row.isICloud {
                                Image(systemName: "icloud")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .help(TroveL10n.t("day0.recent.in_icloud", fallback: "位于 iCloud Drive"))
                                    .accessibilityLabel(TroveL10n.t("day0.recent.in_icloud", fallback: "位于 iCloud Drive"))
                            }
                        }

                        HStack(spacing: 4) {
                            Text(row.friendlyLocation)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .layoutPriority(0)
                                .help(row.isApplePhotos ? row.friendlyLocation : row.path)

                            Text(metadataSuffix)
                                .lineLimit(1)
                                .layoutPriority(1)
                        }
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                    trailingStatusIndicator
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    if row.canSwitch {
                        onSwitch()
                    }
                }
            )
            .accessibilityLabel(accessibilitySummary)
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            // Fixed 52 pt trailing slot prevents hover layout jitter
            HStack(spacing: 4) {
                Button(action: onTogglePin) {
                    Image(systemName: row.isPinned ? "pin.fill" : "pin")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(row.isPinned ? Color.accentColor : Color.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .opacity(shouldShowPinAction ? 1.0 : 0.0)
                .accessibilityLabel(pinLabel)
                .help(pinLabel)

                Menu {
                    rowActionMenuItems
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.callout.weight(.medium))
                        .foregroundStyle((isHovered || isSelected) ? Color.primary : Color.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 24, height: 24)
                .fixedSize()
                .accessibilityLabel(TroveL10n.t("libmgr.action.more_a11y", fallback: "资源库操作"))
                .help(TroveL10n.t("libmgr.action.more_help", fallback: "显示资源库操作"))
            }
            .frame(width: 52, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minHeight: 46)
        .background(selectionFill, in: highlightShape)
        .overlay(
            highlightShape
                .strokeBorder(selectionBorderColor, lineWidth: selectionBorderWidth)
                .allowsHitTesting(false)
        )
        .contentShape(highlightShape)
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        .contextMenu {
            rowActionMenuItems
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
    }

    // At most ONE calm, borderless semantic status indicator by strict priority
    @ViewBuilder
    private var trailingStatusIndicator: some View {
        if row.hasSyncConflict {
            applyCompactIconSpacing(
                to: Label(
                    TroveL10n.t("libmgr.badge.conflict", fallback: "同步冲突"),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.red)
                .lineLimit(1)
            )
            .fixedSize()
            .help(row.readOnlyTooltip ?? TroveL10n.t("libmgr.badge.conflict", fallback: "同步冲突"))
        } else if row.isOffline {
            Text(TroveL10n.t("libmgr.badge.offline", fallback: "离线"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
        } else if row.isReadOnly {
            applyCompactIconSpacing(
                to: Label(
                    TroveL10n.t("libmgr.badge.readonly", fallback: "只读"),
                    systemImage: "lock.fill"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)
                .lineLimit(1)
            )
            .fixedSize()
            .help(row.readOnlyTooltip ?? TroveL10n.t("libmgr.badge.readonly", fallback: "只读"))
        } else if row.isCurrentWindow {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(TroveL10n.t("libmgr.badge.current", fallback: "当前"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .fixedSize()
        } else if row.isOpenInOtherWindow {
            Text(TroveL10n.t("libmgr.badge.other_window_short", fallback: "另一窗口"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .help(TroveL10n.t("libmgr.badge.other_window", fallback: "其他窗口已打开"))
        } else if row.isCatalogDataless {
            Text(TroveL10n.t("libmgr.badge.cloud_only", fallback: "仅在云端"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
        }
    }

    @ViewBuilder
    private func applyCompactIconSpacing<V: View>(to view: V) -> some View {
        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            view.labelIconToTitleSpacing(4)
        } else {
            view
        }
        #else
        view
        #endif
    }

    @ViewBuilder
    private var rowActionMenuItems: some View {
        Button {
            onSwitch()
        } label: {
            Label(
                TroveL10n.t("libmgr.action.switch", fallback: "切换资源库"),
                systemImage: "arrow.right.circle"
            )
        }
        .disabled(!row.canSwitch)

        Button {
            onOpenInNewWindow()
        } label: {
            Label(newWindowLabel, systemImage: "macwindow.badge.plus")
        }
        .disabled(!row.canOpenInNewWindow)

        Button {
            onTogglePin()
        } label: {
            Label(pinLabel, systemImage: row.isPinned ? "pin.slash" : "pin")
        }

        if let currentConfig = currentMenuConfig, let actions = currentMenuActions {
            Divider()

            if currentConfig.isInPlaceLibrary {
                let reconcileTitle: String = {
                    if currentConfig.isReconcilingInPlace {
                        return TroveL10n.t("toolbar.menu.reconciling", fallback: "正在扫描对账…")
                    }
                    if currentConfig.isApplePhotos {
                        return TroveL10n.t("libmgr.action.sync_apple_photos", fallback: "立即同步 Apple 照片")
                    }
                    return TroveL10n.t("toolbar.menu.reconcile_now", fallback: "立即扫描对账")
                }()

                Button {
                    actions.onReconcile()
                } label: {
                    Label(reconcileTitle, systemImage: "arrow.clockwise")
                }
                .disabled(currentConfig.isReconcilingInPlace)
            }

            if currentConfig.isTroveManaged && !currentConfig.isApplePhotos {
                Button {
                    actions.onImportApplePhotos()
                } label: {
                    Label(
                        TroveL10n.t("toolbar.menu.import_apple_photos", fallback: "从 Apple 照片导入相簿…"),
                        systemImage: "square.and.arrow.down.on.square"
                    )
                }
                .disabled(!currentConfig.isWritable)

                Button {
                    actions.onCloudMove()
                } label: {
                    Label(
                        currentConfig.isICloudLibrary
                            ? TroveL10n.t("icloud.action.move_to_local", fallback: "移回本地磁盘…")
                            : TroveL10n.t("icloud.action.move_to_icloud", fallback: "移至 iCloud Drive…"),
                        systemImage: currentConfig.isICloudLibrary ? "internaldrive" : "icloud.and.arrow.up"
                    )
                }
                .disabled(currentConfig.hasConflicts)
            }

            Button {
                actions.onSyncSettings()
            } label: {
                Label(
                    TroveL10n.t("icloud.action.sync_settings", fallback: "iCloud 与同步设置…"),
                    systemImage: "icloud"
                )
            }
        }

        if (row.kind == .eagleLegacy && !row.isOffline)
            || row.hasSyncConflict
            || !row.isApplePhotos
        {
            Divider()
        }

        if row.kind == .eagleLegacy && !row.isOffline {
            Button {
                onUpgradeEagle()
            } label: {
                Label(
                    TroveL10n.t("sidebar.lib.upgrade_eagle", fallback: "一键升级当前库为 .trovelib…"),
                    systemImage: "sparkles"
                )
            }
        }

        if row.hasSyncConflict {
            Button {
                onResolveConflicts()
            } label: {
                Label(
                    TroveL10n.t("libmgr.action.resolve_conflicts", fallback: "处理同步冲突…"),
                    systemImage: "exclamationmark.triangle"
                )
            }
        }

        if !row.isApplePhotos {
            Button {
                onRevealInFinder()
            } label: {
                Label(
                    TroveL10n.t("libmgr.action.reveal_finder", fallback: "在 Finder 中显示"),
                    systemImage: "folder"
                )
            }
            .disabled(row.isOffline)

            Button {
                onCopyPath()
            } label: {
                Label(
                    TroveL10n.t("libmgr.action.copy_path", fallback: "拷贝路径"),
                    systemImage: "doc.on.doc"
                )
            }
        }

        Divider()

        Button(role: .destructive) {
            onRequestRemove()
        } label: {
            Label(
                TroveL10n.t("libmgr.action.remove_from_list", fallback: "从列表中移除…"),
                systemImage: "minus.circle"
            )
        }
    }
}

// MARK: - Discovered iCloud Library Row (Fits Inside LibraryManagerGroupedSection)

struct LibraryManagerDiscoveredICloudRow: View {
    let url: URL
    let animationsEnabled: Bool
    let onOpen: () -> Void
    let onOpenInNewWindow: () -> Void
    let onRevealInFinder: () -> Void
    let onCopyPath: () -> Void

    @ViewState private var isHovered: Bool = false

    private var displayName: String {
        url.deletingPathExtension().lastPathComponent
    }

    private var friendlyLocation: String {
        LibraryManagerFormatting.friendlyLocationLabel(for: url.path)
    }

    var body: some View {
        let highlightShape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "icloud")
                .font(.system(size: 20, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
                .frame(width: 28, height: 28, alignment: .center)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(displayName)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(friendlyLocation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(url.path)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            Button(TroveL10n.t("day0.action.open", fallback: "打开"), action: onOpen)
                .controlSize(.small)
                .buttonStyle(.bordered)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minHeight: 46)
        .background(isHovered ? TroveGlassTokens.rowHoverFill : .clear, in: highlightShape)
        .contentShape(highlightShape)
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        .contextMenu {
            Button(action: onOpen) {
                Label(TroveL10n.t("day0.action.open", fallback: "打开"), systemImage: "arrow.right.circle")
            }

            Button(action: onOpenInNewWindow) {
                Label(TroveL10n.t("libmgr.action.open_new_window", fallback: "在新窗口打开"), systemImage: "macwindow.badge.plus")
            }

            Divider()

            Button(action: onRevealInFinder) {
                Label(TroveL10n.t("libmgr.action.reveal_finder", fallback: "在 Finder 中显示"), systemImage: "folder")
            }

            Button(action: onCopyPath) {
                Label(TroveL10n.t("libmgr.action.copy_path", fallback: "拷贝路径"), systemImage: "doc.on.doc")
            }
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
    }
}
