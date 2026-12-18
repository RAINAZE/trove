import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Unified Liquid Glass Sidebar Row Primitives

private struct SidebarRowContainer<Content: View>: View {
    let isSelected: Bool
    var isDropTargeted: Bool = false
    var leadingPadding: CGFloat = 8
    var animationsEnabled: Bool = true
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    @ViewState private var isHovered: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)

        Button(action: action) {
            content()
                .padding(.leading, leadingPadding)
                .padding(.trailing, 8)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: TroveGlassTokens.sidebarRowHeight, alignment: .leading)
                .background(fillColor, in: shape)
                .overlay(
                    shape
                        .strokeBorder(borderColor, lineWidth: isDropTargeted ? 1.0 : 0.6)
                        .allowsHitTesting(false)
                )
                .contentShape(shape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
    }

    private var fillColor: Color {
        if isDropTargeted { return Color.accentColor.opacity(0.22) }
        if isSelected { return TroveGlassTokens.rowSelectedFill }
        if isHovered { return TroveGlassTokens.rowHoverFill }
        return .clear
    }

    private var borderColor: Color {
        if isDropTargeted { return Color.accentColor.opacity(0.55) }
        return .clear
    }
}

struct SidebarRowCount: View {
    let count: Int
    var isSelected: Bool = false

    var body: some View {
        Text("\(count)")
            .font(.system(size: 11, weight: isSelected ? .medium : .regular).monospacedDigit())
            .foregroundStyle(isSelected ? Color.primary : TroveGlassTokens.secondaryText)
            .fixedSize()
    }
}

struct SidebarItemRow: View {
    let title: String
    let icon: String
    let count: Int?
    var iconTint: Color? = nil
    let isSelected: Bool
    var isDropTargeted: Bool = false
    var leadingPadding: CGFloat = 8
    var animationsEnabled: Bool = true
    let action: () -> Void

    var body: some View {
        SidebarRowContainer(
            isSelected: isSelected,
            isDropTargeted: isDropTargeted,
            leadingPadding: leadingPadding,
            animationsEnabled: animationsEnabled,
            action: action
        ) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(iconTint ?? (isSelected ? Color.accentColor : TroveGlassTokens.secondaryText))
                    .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                Text(title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                if let count {
                    SidebarRowCount(count: count, isSelected: isSelected)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(count.map { TroveL10n.f("sidebar.row.count_a11y", fallback: "%@，共 %d 项", title, $0) } ?? title)
    }
}

struct SidebarActionLinkRow: View {
    let icon: String
    let title: String
    let animationsEnabled: Bool
    let action: () -> Void

    @ViewState private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: TroveGlassTokens.sidebarIconSlot, height: 16)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
            }
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 8)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 26, alignment: .leading)
            .background(isHovered ? TroveGlassTokens.rowHoverFill : Color.clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
    }
}

// MARK: - Tag Group Tree Row (Fixed Leading Chevron Slot)

struct SidebarTagGroupRow: View {
    let group: TagGroupItem
    let onSelect: (String) -> Void
    @ObservedObject var appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var isExpanded = false
    @ViewState private var isHovered = false

    init(group: TagGroupItem, appState: AppState, onSelect: @escaping (String) -> Void) {
        self.group = group
        self.onSelect = onSelect
        self.appState = appState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
    }

    private var animationsEnabled: Bool {
        appState.displayOptions.enableAnimations
    }

    var body: some View {
        let groupColor = TroveFormat.colorFromName(group.color) ?? Color.accentColor
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)

        VStack(alignment: .leading, spacing: 2) {
            Button {
                troveWithAnimation(
                    enabled: animationsEnabled,
                    reduceMotion: reduceMotion,
                    TroveMotion.disclosure
                ) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isHovered ? HierarchicalShapeStyle.secondary : HierarchicalShapeStyle.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: TroveGlassTokens.sidebarChevronSlot, height: 16)

                    Circle()
                        .fill(groupColor)
                        .frame(width: 7, height: 7)
                        .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                    Text(group.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                    SidebarRowCount(count: group.tags.count)
                }
                .padding(.leading, 5)
                .padding(.trailing, 8)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: TroveGlassTokens.sidebarRowHeight, alignment: .leading)
                .background(isHovered ? TroveGlassTokens.rowHoverFill : Color.clear, in: shape)
                .contentShape(shape)
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .accessibilityLabel(TroveL10n.f("sidebar.row.count_a11y", fallback: "%@，共 %d 项", group.name, group.tags.count))
            .accessibilityValue(isExpanded
                ? TroveL10n.t("a11y.section.expanded", fallback: "已展开")
                : TroveL10n.t("a11y.section.collapsed", fallback: "已折叠"))
            .onHover { hovering in
                isHovered = hovering
            }
            .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
            .contextMenu {
                Button(TroveL10n.t("sidebar.tag_group.edit", fallback: "编辑标签组…")) {
                    appState.openBatchSheet(.tagManager)
                }
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 2) {
                    if group.tags.isEmpty {
                        Text(TroveL10n.t("sidebar.tag_group.empty", fallback: "分组内暂无标签"))
                            .font(.caption2)
                            .foregroundStyle(TroveGlassTokens.secondaryText)
                            .padding(.leading, 30)
                            .padding(.vertical, 3)
                    } else {
                        ForEach(group.tags, id: \.self) { tagName in
                            SidebarItemDropTargetRow(
                                title: tagName,
                                icon: "number",
                                count: appState.summary.tagCountByLower[tagName.lowercased()],
                                iconTint: TroveFormat.colorFromName(group.color) ?? Color.teal,
                                scope: .tag(tagName),
                                source: .tagGroup(group.id),
                                leadingPadding: TroveGlassTokens.sidebarActionSlot + 12,
                                appState: appState,
                                animationsEnabled: animationsEnabled,
                                onSelect: { onSelect(tagName) },
                                onDropItemIds: { ids in
                                    appState.appendTags([tagName], toItemIds: ids)
                                }
                            )
                            .contextMenu {
                                let isEx = searchDSL.filters.excludedTags.contains(tagName)
                                Button(TroveL10n.t("sidebar.tag.filter", fallback: "按此标签筛选")) { appState.setScope(.tag(tagName)) }
                                Button(
                                    isEx
                                        ? TroveL10n.t("sidebar.tag.unexclude", fallback: "取消排除此标签")
                                        : TroveL10n.t("sidebar.tag.exclude", fallback: "排除此标签")
                                ) {
                                    if isEx {
                                        searchDSL.filters.excludedTags.removeAll { $0 == tagName }
                                    } else {
                                        searchDSL.filters.excludedTags.append(tagName)
                                        searchDSL.showFilterBar = true
                                    }
                                    appState.runQueryAndLayout()
                                }
                                Divider()
                                Button(TroveL10n.t("sidebar.tag.edit_in_manager", fallback: "在标签管理中编辑…")) {
                                    appState.openBatchSheet(.tagManager)
                                }
                            }
                        }
                    }
                }
                .transition(.opacity)
            }
        }
    }
}

// MARK: - Droppable Root Rows, Item Drop Target Rows & People Row

struct SidebarItemDropTargetRow: View {
    let title: String
    let icon: String
    let count: Int?
    var iconTint: Color? = nil
    let scope: SidebarScope
    var source: SidebarDestination.Source = .main
    var leadingPadding: CGFloat = 8
    @ObservedObject var appState: AppState
    let animationsEnabled: Bool
    var canAcceptItemDrop: Bool = true
    var blockedItemDropToast: String? = nil
    let onSelect: () -> Void
    let onDropItemIds: ([String]) -> Void
    var onDropFileURLs: (([URL]) -> Void)? = nil

    @ViewState private var isDropTargeted = false

    private var dropTypes: [UTType] {
        onDropFileURLs != nil ? [AssetDrop.type, .fileURL, .folder] : [AssetDrop.type]
    }

    var body: some View {
        SidebarItemRow(
            title: title,
            icon: icon,
            count: count,
            iconTint: iconTint,
            isSelected: appState.scope == scope,
            isDropTargeted: isDropTargeted && appState.isWritable && (canAcceptItemDrop || onDropFileURLs != nil),
            leadingPadding: leadingPadding,
            animationsEnabled: animationsEnabled,
            action: onSelect
        )
        .onDrop(of: dropTypes, isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .sidebarDestination(scope, source: source)
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return false }
        if providers.contains(where: AssetDrop.hasItemID) {
            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return false
            }
            guard canAcceptItemDrop else {
                if let msg = blockedItemDropToast {
                    appState.showToast(msg)
                }
                return false
            }
            return AssetDrop.receive(providers, in: appState, perform: onDropItemIds)
        }

        guard let onDropFileURLs else { return false }
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return false
        }
        return AssetDrop.receiveFiles(providers, in: appState, perform: onDropFileURLs)
    }
}

struct SidebarDroppableRootRow: View {
    let title: String
    let icon: String
    let count: Int?
    var iconTint: Color? = nil
    let scope: SidebarScope
    @ObservedObject var appState: AppState
    @ViewState private var isDropTargeted = false

    var body: some View {
        SidebarItemRow(
            title: title,
            icon: icon,
            count: count,
            iconTint: iconTint,
            isSelected: appState.scope == scope,
            isDropTargeted: isDropTargeted && appState.isWritable,
            animationsEnabled: appState.displayOptions.enableAnimations
        ) {
            if appState.scope != scope {
                appState.setScope(scope)
            }
        }
        .sidebarDestination(scope)
        .onDrop(of: [.fileURL, .folder], isTargeted: $isDropTargeted) { providers in
            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return false
            }
            return AssetDrop.receiveFiles(providers, in: appState) { urls in
                appState.importExternalURLs(urls, targetFolderId: nil)
            }
        }
    }
}

struct SidebarPeopleRow: View {
    let appState: AppState
    @ObservedObject private var privacy = PrivacyVaultController.shared
    @ObservedObject var faceEngine: FaceRecognitionEngine
    let fallbackCount: Int
    let isSelected: Bool
    let animationsEnabled: Bool
    let action: () -> Void

    var body: some View {
        let catalog = appState.visiblePeopleCatalog
        let count = faceEngine.isLoaded || catalog.locked ? catalog.count(.all) : fallbackCount
        SidebarItemRow(
            title: TroveL10n.t("scope.people", fallback: "人物"),
            icon: "person.2",
            count: count,
            iconTint: .indigo,
            isSelected: isSelected,
            animationsEnabled: animationsEnabled,
            action: action
        )
    }
}

struct SidebarVisualTrailsRow: View {
    @ObservedObject var sheetRouter: SheetRouterStore
    @ObservedObject private var trailsStore = VisualTrailsStore.shared
    let animationsEnabled: Bool
    let action: () -> Void

    var body: some View {
        SidebarItemRow(
            title: TroveL10n.t("sidebar.trails.title", fallback: "视觉轨迹"),
            icon: "point.topleft.down.to.point.bottomright.curvepath",
            count: trailsStore.trails.isEmpty ? nil : trailsStore.trails.count,
            iconTint: .indigo,
            isSelected: sheetRouter.showVisualTrailsDrawer,
            animationsEnabled: animationsEnabled,
            action: action
        )
        .help(TroveL10n.t("sidebar.trails.help", fallback: "打开或收起分支式视觉轨迹抽屉"))
    }
}

// MARK: - Extracted Sidebar Section Subviews (Shrinks SidebarView.__swift5_typeref)

struct SidebarWorkbenchAlertRows: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var cloudSync: CloudSyncStore
    let animationsEnabled: Bool
    let onSelectScope: (SidebarScope) -> Void

    init(
        appState: AppState,
        animationsEnabled: Bool,
        onSelectScope: @escaping (SidebarScope) -> Void
    ) {
        self.appState = appState
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self.animationsEnabled = animationsEnabled
        self.onSelectScope = onSelectScope
    }

    var body: some View {
        if appState.cloudOnlyCount > 0 || appState.scope == .cloudOnly {
            HStack(spacing: 4) {
                SidebarItemRow(
                    title: TroveL10n.t("icloud.scope.cloud_only", fallback: "仅云端"),
                    icon: "icloud",
                    count: appState.cloudOnlyCount,
                    iconTint: .cyan,
                    isSelected: appState.scope == .cloudOnly,
                    animationsEnabled: animationsEnabled
                ) {
                    onSelectScope(.cloudOnly)
                }
                .frame(minWidth: 128)
                .accessibilityLabel(TroveL10n.f("sidebar.cloud.a11y", fallback: "仅云端素材，共 %d 项", appState.cloudOnlyCount))
                if appState.cloudOnlyCount > 0 {
                    actionButton(
                        title: TroveL10n.t("sidebar.cloud.download_all", fallback: "下载全部"),
                        icon: "icloud.and.arrow.down",
                        help: TroveL10n.t("sidebar.cloud.download_all_help", fallback: "将所有仅云端占位素材下载到本地保留副本")
                    ) {
                        appState.hydrateAllCloudOnly()
                    }
                }
            }
            .sidebarDestination(.cloudOnly)
            .contextMenu {
                Button(TroveL10n.t("sidebar.cloud.keep_all_local", fallback: "全部下载到本地（保留副本）")) {
                    appState.hydrateAllCloudOnly()
                }
                .disabled(appState.cloudOnlyCount == 0)
                Button(TroveL10n.t("icloud.action.sync_settings", fallback: "iCloud 与同步设置…")) {
                    appState.openSettings(tab: .sync)
                }
            }
        }

        if appState.missingCount > 0 || appState.scope == .missing {
            HStack(spacing: 4) {
                SidebarItemRow(
                    title: TroveL10n.t("scope.missing", fallback: "缺失文件"),
                    icon: "exclamationmark.triangle",
                    count: appState.missingCount,
                    iconTint: .orange,
                    isSelected: appState.scope == .missing,
                    animationsEnabled: animationsEnabled
                ) {
                    onSelectScope(.missing)
                }
                .frame(minWidth: 128)
                .accessibilityLabel(TroveL10n.f("sidebar.missing.a11y", fallback: "缺失文件，共 %d 项", appState.missingCount))
                actionButton(
                    title: TroveL10n.t("sidebar.missing.repair_btn", fallback: "修复"),
                    icon: "wrench.and.screwdriver",
                    help: TroveL10n.t("sidebar.missing.repair_help", fallback: "打开缺失文件修复与自动重定位")
                ) {
                    appState.openBatchSheet(.maintenance)
                }
            }
            .sidebarDestination(.missing)
            .contextMenu {
                Button(TroveL10n.t("sidebar.missing.open_repair", fallback: "打开缺失文件修复…")) {
                    appState.openBatchSheet(.maintenance)
                }
            }
        }
    }

    // A separate action preserves the row's navigation target and VoiceOver focus.
    private func actionButton(title: String, icon: String, help: String, action: @escaping () -> Void) -> some View {
        ViewThatFits(in: .horizontal) {
            TroveGlassPillButton(title: title, style: .subtle, compact: true, action: action)
                .fixedSize()
            TroveGlassIconButton(
                systemImage: icon, size: TroveGlassTokens.sidebarActionSlot,
                accessibilityTitle: title, action: action
            )
        }
        .help(help)
    }
}

struct SidebarPrivateVaultSectionView: View {
    let appState: AppState
    let vaultKey: String?
    let vaultRootCount: Int
    let isUnlocked: Bool
    let isFilteringFolders: Bool
    let displayedVaultNodes: [FolderTreeNode]
    let pinnedFolderIds: Set<String>
    let animationsEnabled: Bool
    @Binding var isExpanded: Bool
    let onTogglePin: (String) -> Void
    let onRequestMoveFolder: (FolderTreeNode, String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            TroveGlassSectionHeader(
                isUnlocked
                    ? TroveL10n.t("privacy.vault.sidebar.unlocked_header", fallback: "私密空间（已解锁）")
                    : TroveL10n.t("privacy.vault.sidebar.locked_header", fallback: "私密空间（已锁定）"),
                count: vaultRootCount,
                isExpanded: $isExpanded,
                animationsEnabled: animationsEnabled
            ) {
                TroveGlassIconButton(
                    systemImage: isUnlocked ? "lock.fill" : "lock.open",
                    size: TroveGlassTokens.sidebarActionSlot,
                    iconSize: 10.5,
                    iconWeight: .semibold
                ) {
                    if isUnlocked {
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
                }
                .help(
                    isUnlocked
                        ? TroveL10n.t("privacy.vault.toolbar.lock_hint", fallback: "锁定私密空间 (⌘⇧L)")
                        : TroveL10n.t("privacy.vault.toolbar.unlock_hint", fallback: "使用触控 ID 解锁私密空间")
                )
                .accessibilityLabel(
                    isUnlocked
                        ? TroveL10n.t("privacy.vault.toolbar.lock", fallback: "锁定私密空间")
                        : TroveL10n.t("privacy.vault.toolbar.unlock", fallback: "解锁私密空间")
                )
            }
            .padding(.horizontal, 4)

            if isExpanded {
                VStack(alignment: .leading, spacing: 2) {
                    if !isUnlocked {
                        Button {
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
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "lock.shield")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(Color.orange.opacity(0.9))
                                    .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                                Text(TroveL10n.t("privacy.vault.sidebar.unlock_row", fallback: "点按使用触控 ID 解锁"))
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)

                                Spacer(minLength: 4)

                                Image(systemName: "touchid")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: TroveGlassTokens.sidebarRowHeight)
                            .background(
                                TroveGlassTokens.recessedWellFill,
                                in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("privacy.vault.toolbar.unlock_hint", fallback: "使用触控 ID 解锁私密空间"))
                        .accessibilityLabel(TroveL10n.t("privacy.vault.sidebar.unlock_row", fallback: "点按使用触控 ID 解锁"))
                    } else if displayedVaultNodes.isEmpty {
                        Text(TroveL10n.t("privacy.vault.sidebar.empty_filtered", fallback: "无匹配的私密文件夹"))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                    } else {
                        let ids = displayedVaultNodes.map(\.id)
                        ForEach(Array(displayedVaultNodes.enumerated()), id: \.element.id) { idx, node in
                            FolderTreeRow(
                                node: node,
                                depth: 0,
                                parentId: nil,
                                siblingIds: ids,
                                siblingIndex: idx,
                                appState: appState,
                                pinnedFolderIds: pinnedFolderIds,
                                forceExpand: isFilteringFolders,
                                onTogglePin: onTogglePin,
                                onRequestMoveFolder: onRequestMoveFolder
                            )
                        }
                    }
                }
                .transition(.opacity)
            }
        }
    }
}
