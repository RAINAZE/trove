import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Recursive Folder Tree Row (Fixed Leading Chevron Slot & Zero Hover Shift)

private enum FolderRowDropZone: Equatable {
    case none
    case before
    case into
    case after
}

private struct FolderRowDropDelegate: DropDelegate {
    let isPhysicalFS: Bool
    let isWritable: Bool
    let folderIdType: UTType
    @Binding var dropZone: FolderRowDropZone
    let onPerform: ([NSItemProvider], FolderRowDropZone) -> Bool

    private func resolveZone(info: DropInfo) -> FolderRowDropZone {
        guard isWritable else { return .none }
        let isFolderDrag = info.hasItemsConforming(to: [folderIdType])
        if isFolderDrag && !isPhysicalFS {
            if NSEvent.modifierFlags.contains(.option) || info.location.y < 7.0 {
                return .before
            }
            if info.location.y > 21.0 {
                return .after
            }
            return .into
        }
        return .into
    }

    func dropEntered(info: DropInfo) {
        let next = resolveZone(info: info)
        if dropZone != next { dropZone = next }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let next = resolveZone(info: info)
        if dropZone != next { dropZone = next }
        return DropProposal(operation: isWritable ? .move : .forbidden)
    }

    func dropExited(info: DropInfo) {
        if dropZone != .none { dropZone = .none }
    }

    func performDrop(info: DropInfo) -> Bool {
        let zone = resolveZone(info: info)
        dropZone = .none
        let providers = info.itemProviders(for: [folderIdType, AssetDrop.type, .fileURL, .folder])
        return onPerform(providers, zone)
    }
}

struct FolderTreeRow: View {
    let node: FolderTreeNode
    let depth: Int
    let parentId: String?
    let siblingIds: [String]
    let siblingIndex: Int
    @ObservedObject var appState: AppState
    var pinnedFolderIds: Set<String> = []
    var autoExpandedAncestors: Set<String> = []
    var forceExpand: Bool = false
    var onTogglePin: ((String) -> Void)? = nil
    var onRequestMoveFolder: ((FolderTreeNode, String?) -> Void)? = nil

    private var isPinned: Bool {
        pinnedFolderIds.contains(node.id)
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var isExpanded = false
    @ViewState private var didLoadExpandState = false
    @ViewState private var isHovered = false
    @ViewState private var isChevronHovered = false
    @ViewState private var dropZone: FolderRowDropZone = .none
    @ViewState private var springLoadTask: Task<Void, Never>? = nil
    @ViewState private var showBlueprintPopover = false
    @ViewState private var bpTagsDraft = ""
    @ViewState private var bpStar = 0
    @ViewState private var bpTriage: TriageFlag = .none
    @ViewState private var showDeleteFolderConfirm = false
    @ViewState private var deleteFolderSubtreeIds: Set<String> = []
    @ViewState private var deleteFolderTitleText: String = ""
    @ViewState private var deleteFolderBodyText: String = ""

    private static let folderIdType = UTType(exportedAs: "com.trove.folder-id", conformingTo: .utf8PlainText)
    private static let folderColorChoices: [(key: String, fallback: String, hex: String)] = [
        ("sidebar.color.red", "红色", "#FF3B30"),
        ("sidebar.color.orange", "橙色", "#FF9500"),
        ("sidebar.color.yellow", "黄色", "#FFCC00"),
        ("sidebar.color.green", "绿色", "#34C759"),
        ("sidebar.color.cyan", "青色", "#32ADE6"),
        ("sidebar.color.blue", "蓝色", "#007AFF"),
        ("sidebar.color.purple", "紫色", "#AF52DE"),
        ("sidebar.color.pink", "粉色", "#F45FB5"),
    ]

    private var expandDefaultsKey: String {
        "trove.sidebar.folderExpanded.\(node.id)"
    }

    private var animationsEnabled: Bool {
        appState.displayOptions.enableAnimations
    }

    private var isSelected: Bool {
        appState.scope == .folder(node.id)
    }

    private var hasChildren: Bool {
        !node.children.isEmpty
    }

    private var effectiveExpanded: Bool {
        forceExpand || isExpanded
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            draggableRowLabel
                .sidebarDestination(.folder(node.id))

            if hasChildren && effectiveExpanded {
                let childIds = node.children.map(\.id)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(node.children.enumerated()), id: \.element.id) { idx, child in
                        FolderTreeRow(
                            node: child,
                            depth: depth + 1,
                            parentId: node.id,
                            siblingIds: childIds,
                            siblingIndex: idx,
                            appState: appState,
                            pinnedFolderIds: pinnedFolderIds,
                            autoExpandedAncestors: autoExpandedAncestors,
                            forceExpand: forceExpand,
                            onTogglePin: onTogglePin,
                            onRequestMoveFolder: onRequestMoveFolder
                        )
                    }
                }
                .transition(.opacity)
            }
        }
        .onAppear {
            if !didLoadExpandState {
                didLoadExpandState = true
                if hasChildren {
                    isExpanded = UserDefaults.standard.bool(forKey: expandDefaultsKey)
                        || autoExpandedAncestors.contains(node.id)
                }
            }
        }
        .onDisappear {
            springLoadTask?.cancel()
            springLoadTask = nil
        }
        .troveOnChange(of: autoExpandedAncestors) { _, nextAncestors in
            if hasChildren && nextAncestors.contains(node.id) && !isExpanded {
                isExpanded = true
            }
        }
        .troveOnChange(of: dropZone) { _, nextZone in
            springLoadTask?.cancel()
            springLoadTask = nil
            if nextZone == .into && hasChildren && !effectiveExpanded {
                springLoadTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    guard !Task.isCancelled, dropZone == .into else { return }
                    troveWithAnimation(
                        enabled: animationsEnabled,
                        reduceMotion: reduceMotion,
                        TroveMotion.disclosure
                    ) {
                        isExpanded = true
                    }
                }
            }
        }
        .troveOnChange(of: isExpanded) { _, next in
            if appState.shouldPersistUserPreferences {
                UserDefaults.standard.set(next, forKey: expandDefaultsKey)
            }
        }
        .confirmationDialog(
            deleteFolderTitleText,
            isPresented: $showDeleteFolderConfirm,
            titleVisibility: .visible
        ) {
            Button(TroveL10n.t("action.delete", fallback: "删除"), role: .destructive) {
                if case .folder(let curId) = appState.scope, deleteFolderSubtreeIds.contains(curId) {
                    appState.setScope(.all)
                }
                appState.deleteFolder(id: node.id)
                deleteFolderSubtreeIds = []
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                deleteFolderSubtreeIds = []
            }
        } message: {
            Text(deleteFolderBodyText)
        }
    }

    @ViewBuilder
    private var draggableRowLabel: some View {
        if !node.isPhysicalFS && appState.isWritable {
            rowLabel
                .onDrag {
                    let provider = NSItemProvider()
                    let idData = Data(node.id.utf8)
                    provider.registerDataRepresentation(
                        forTypeIdentifier: Self.folderIdType.identifier,
                        visibility: .ownProcess
                    ) { completion in
                        completion(idData, nil)
                        return nil
                    }
                    return provider
                }
        } else {
            rowLabel
        }
    }

    private static func findNode(id: String, in nodes: [FolderTreeNode]) -> FolderTreeNode? {
        for n in nodes {
            if n.id == id { return n }
            if let hit = findNode(id: id, in: n.children) { return hit }
        }
        return nil
    }

    private static func collectSubtreeIds(_ node: FolderTreeNode, into set: inout Set<String>) {
        set.insert(node.id)
        for c in node.children {
            collectSubtreeIds(c, into: &set)
        }
    }

    private func moveSibling(delta: Int) {
        let nextIdx = siblingIndex + delta
        guard nextIdx >= 0, nextIdx < siblingIds.count else { return }
        var reordered = siblingIds
        reordered.swapAt(siblingIndex, nextIdx)
        Task { @MainActor in
            _ = await appState.reorderFolders(parentId: parentId, orderedIds: reordered)
        }
    }

    private var rowLabel: some View {
        let ownPrivacy = appState.folderPrivacyState(for: node.id)
        let effPrivacy = appState.effectiveFolderPrivacy(for: node.id)
        let supportsPrivacy = appState.libraryKind != .eagleLegacy
        let iconName = node.isPhysicalFS ? "folder" : "folder.fill"
        let resolvedColorHex = appState.effectiveFolderColor(folderId: node.id, fallback: node.iconColor)
        let customColor = TroveFormat.colorFromName(resolvedColorHex)
        let iconColor: Color = customColor ?? (node.isPhysicalFS ? Color.teal : Color.accentColor)
        let effectiveDropInto = (dropZone == .into) && appState.isWritable
        let isReorderBeforeDrop = (dropZone == .before) && appState.isWritable && !node.isPhysicalFS
        let isReorderAfterDrop = (dropZone == .after) && appState.isWritable && !node.isPhysicalFS
        let indent = CGFloat(min(depth, 5)) * 12.0
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)

        let bgColor: Color = {
            if effectiveDropInto { return Color.accentColor.opacity(0.22) }
            if isSelected { return TroveGlassTokens.rowSelectedFill }
            if isHovered { return TroveGlassTokens.rowHoverFill }
            return .clear
        }()
        let borderColor: Color = {
            if effectiveDropInto { return Color.accentColor.opacity(0.55) }
            return .clear
        }()

        // Keep the whole row selectable except for its independent disclosure button.
        return ZStack(alignment: .leading) {
            Button {
                if appState.scope != .folder(node.id) {
                    appState.setScope(.folder(node.id))
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: iconName)
                        .font(.system(size: 13, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(iconColor)
                        .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                    Text(node.name)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                    if appState.privacyVault.vaultFolderIds(forLibraryKey: appState.currentVaultLibraryKey).contains(node.id) {
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.orange.opacity(0.92))
                            .frame(width: 14, height: 14)
                            .help(TroveL10n.t("privacy.vault.badge_hint", fallback: "私密空间文件夹（锁定时自动隐藏）"))
                    } else if supportsPrivacy && effPrivacy.isRestricted {
                        Image(systemName: !effPrivacy.mcpVisible ? "eye.slash" : "lock.shield")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.orange.opacity(0.92))
                            .frame(width: 14, height: 14)
                            .help(Self.privacyTooltip(own: ownPrivacy, effective: effPrivacy))
                    }

                    SidebarRowCount(count: node.count, isSelected: isSelected)
                }
                .padding(.leading, indent + TroveGlassTokens.sidebarActionSlot)
                .padding(.trailing, 8)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: TroveGlassTokens.sidebarRowHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .accessibilityLabel(
                TroveL10n.f(
                    "sidebar.folder.row_a11y",
                    fallback: "%@ %@，共 %d 项",
                    node.isPhysicalFS
                        ? TroveL10n.t("sidebar.section.disk_folders", fallback: "磁盘目录")
                        : TroveL10n.t("sidebar.section.folders", fallback: "文件夹"),
                    node.name,
                    node.count
                )
            )
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            if hasChildren && !forceExpand {
                let chevronTitle = effectiveExpanded
                    ? TroveL10n.f("sidebar.folder.collapse_a11y", fallback: "收起 %@", node.name)
                    : TroveL10n.f("sidebar.folder.expand_a11y", fallback: "展开 %@", node.name)
                Button {
                    troveWithAnimation(
                        enabled: animationsEnabled,
                        reduceMotion: reduceMotion,
                        TroveMotion.disclosure
                    ) {
                        isExpanded.toggle()
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isChevronHovered || isHovered ? HierarchicalShapeStyle.secondary : HierarchicalShapeStyle.tertiary)
                        .rotationEffect(.degrees(effectiveExpanded ? 90 : 0))
                        .frame(width: TroveGlassTokens.sidebarActionSlot, height: TroveGlassTokens.sidebarRowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.leading, indent)
                .onHover { isChevronHovered = $0 }
                .accessibilityLabel(chevronTitle)
                .help(chevronTitle)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: TroveGlassTokens.sidebarRowHeight, alignment: .leading)
        .background(bgColor, in: shape)
        .overlay(
            shape
                .strokeBorder(borderColor, lineWidth: effectiveDropInto ? 1.0 : 0.6)
                .allowsHitTesting(false)
        )
        .overlay(alignment: .top) {
            if isReorderBeforeDrop {
                HStack(spacing: 0) {
                    Circle().fill(Color.accentColor).frame(width: 5, height: 5)
                    Rectangle().fill(Color.accentColor).frame(height: 2)
                }
                .offset(y: -2)
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            if isReorderAfterDrop {
                HStack(spacing: 0) {
                    Circle().fill(Color.accentColor).frame(width: 5, height: 5)
                    Rectangle().fill(Color.accentColor).frame(height: 2)
                }
                .offset(y: 2)
                .allowsHitTesting(false)
            }
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
        .accessibilityElement(children: .contain)
        .contextMenu {
            Button {
                guard !appState.libraryPath.isEmpty else { return }
                _ = WorkspaceWindowManager.shared.openNewWindow(
                    libraryPath: appState.libraryPath,
                    initialScope: .folder(node.id)
                )
            } label: {
                Label(TroveL10n.t("sidebar.action.open_new_window", fallback: "在新窗口中打开"), systemImage: "macwindow.badge.plus")
            }

            if let onTogglePin {
                Button(
                    isPinned
                        ? TroveL10n.t("sidebar.action.unpin", fallback: "取消置顶")
                        : TroveL10n.t("sidebar.action.pin", fallback: "置顶到收藏")
                ) {
                    onTogglePin(node.id)
                }
            }
            Menu(TroveL10n.t("sidebar.folder.icon_color", fallback: "图标颜色")) {
                Button(TroveL10n.t("sidebar.folder.reset_color", fallback: "恢复默认颜色")) {
                    appState.setCustomFolderColor(nil, for: node.id)
                }
                Divider()
                ForEach(Self.folderColorChoices, id: \.hex) { choice in
                    Button(TroveL10n.t(choice.key, fallback: choice.fallback)) {
                        appState.setCustomFolderColor(choice.hex, for: node.id)
                    }
                }
            }
            let isInVault = appState.privacyVault.vaultFolderIds(forLibraryKey: appState.currentVaultLibraryKey).contains(node.id)
            if isInVault {
                Button(role: .destructive) {
                    appState.toggleFolderInVault(node.id)
                } label: {
                    Label(TroveL10n.t("privacy.vault.menu.remove", fallback: "移出私密空间"), systemImage: "lock.open")
                }
                .disabled(!appState.isWritable)
            } else {
                Button {
                    appState.toggleFolderInVault(node.id)
                } label: {
                    Label(TroveL10n.t("privacy.vault.menu.add", fallback: "设为私密空间"), systemImage: "lock.shield")
                }
                .disabled(!appState.isWritable)
            }
            Divider()
            if node.isPhysicalFS {
                Button {
                    if let url = appState.physicalFolderDiskURL(for: node.id) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                } label: {
                    Label(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示"), systemImage: "folder")
                }

                Button {
                    appState.triggerInPlaceRescan(forFolderId: node.id)
                } label: {
                    Label(TroveL10n.t("sidebar.folder.refresh_dir", fallback: "刷新目录"), systemImage: "arrow.clockwise")
                }
                .disabled(appState.isReconcilingInPlace)

                if supportsPrivacy {
                    Divider()
                    privacyBoundaryMenu(own: ownPrivacy, effective: effPrivacy)
                }

                if appState.supportsCloudHydration {
                    Divider()
                    folderCloudStorageMenu()
                }

                Divider()
                Button(TroveL10n.t("sidebar.folder.blueprint_menu", fallback: "配置文件夹蓝图（自动标签/星级/审片）…")) {
                    let bp = appState.extendedMeta.blueprint(for: node.id)
                    bpTagsDraft = bp?.autoTags.joined(separator: ", ") ?? ""
                    bpStar = bp?.autoStar ?? 0
                    bpTriage = bp?.autoTriage ?? .none
                    showBlueprintPopover = true
                }
                .disabled(!appState.isWritable)
                .help(appState.isWritable ? TroveL10n.t("sidebar.folder.blueprint_help", fallback: "配置自动标签、星级与审片规则") : appState.readOnlyReasonMessage)
            } else {
                Button(
                    appState.isInPlaceLibrary
                        ? TroveL10n.t("sidebar.folder.new_subvcol", fallback: "新建子合集…")
                        : TroveL10n.t("sidebar.folder.new_subfolder", fallback: "新建子文件夹…")
                ) {
                    appState.newFolderParentId = node.id
                    appState.newFolderNameDraft = ""
                    appState.showNewFolderSheet = true
                }
                .disabled(!appState.isWritable)

                Button(TroveL10n.t("sidebar.folder.rename", fallback: "重命名…")) {
                    appState.renameFolderId = node.id
                    appState.renameFolderDraft = node.name
                }
                .disabled(!appState.isWritable)

                Divider()

                Menu(TroveL10n.t("sidebar.folder.arrange", fallback: "调整位置与层级")) {
                    if siblingIndex > 0 {
                        Button {
                            moveSibling(delta: -1)
                        } label: {
                            Label(TroveL10n.t("sidebar.folder.move_up", fallback: "上移一位"), systemImage: "arrow.up")
                        }
                    }
                    if siblingIndex + 1 < siblingIds.count {
                        Button {
                            moveSibling(delta: 1)
                        } label: {
                            Label(TroveL10n.t("sidebar.folder.move_down", fallback: "下移一位"), systemImage: "arrow.down")
                        }
                    }
                    if parentId != nil {
                        Divider()
                        Button {
                            Task { @MainActor in
                                _ = await appState.moveFolder(id: node.id, newParentId: nil)
                            }
                        } label: {
                            Label(TroveL10n.t("sidebar.folder.move_top", fallback: "移至顶层"), systemImage: "arrow.up.to.line")
                        }
                    }
                    if appState.summary.writableFolders.count > 1 {
                        Divider()
                        Button {
                            onRequestMoveFolder?(node, parentId)
                        } label: {
                            Label(TroveL10n.t("sidebar.folder.move_into", fallback: "移入其他文件夹"), systemImage: "folder")
                        }
                    }
                }
                .disabled(!appState.isWritable)

                Menu(TroveL10n.t("sidebar.folder.sort_order", fallback: "文件夹排序方式")) {
                    ForEach(FolderOrderByOption.allCases) { opt in
                        if opt == .global || opt == .manual {
                            Button(opt.label) {
                                Task { @MainActor in
                                    _ = await appState.setFolderOrderBy(id: node.id, orderBy: opt.rawValue, increasing: false)
                                }
                            }
                        } else {
                            Menu(opt.label) {
                                Button(TroveL10n.t("sidebar.folder.sort_desc", fallback: "降序（从高到低 / 最新优先）")) {
                                    Task { @MainActor in
                                        _ = await appState.setFolderOrderBy(id: node.id, orderBy: opt.rawValue, increasing: false)
                                    }
                                }
                                Button(TroveL10n.t("sidebar.folder.sort_asc", fallback: "升序（从低到高 / A–Z）")) {
                                    Task { @MainActor in
                                        _ = await appState.setFolderOrderBy(id: node.id, orderBy: opt.rawValue, increasing: true)
                                    }
                                }
                            }
                        }
                    }
                }
                .disabled(!appState.isWritable)

                Button(TroveL10n.t("sidebar.folder.blueprint_menu", fallback: "配置文件夹蓝图（自动标签/星级/审片）…")) {
                    let bp = appState.extendedMeta.blueprint(for: node.id)
                    bpTagsDraft = bp?.autoTags.joined(separator: ", ") ?? ""
                    bpStar = bp?.autoStar ?? 0
                    bpTriage = bp?.autoTriage ?? .none
                    showBlueprintPopover = true
                }
                .disabled(!appState.isWritable)
                .help(appState.isWritable ? TroveL10n.t("sidebar.folder.blueprint_help", fallback: "配置自动标签、星级与审片规则") : appState.readOnlyReasonMessage)

                if supportsPrivacy {
                    Divider()
                    privacyBoundaryMenu(own: ownPrivacy, effective: effPrivacy)
                }

                if appState.supportsCloudHydration {
                    Divider()
                    folderCloudStorageMenu()
                }

                Divider()
                Button(
                    appState.isInPlaceLibrary
                        ? TroveL10n.t("sidebar.folder.delete_vcol", fallback: "删除虚拟合集…")
                        : TroveL10n.t("sidebar.folder.delete_folder", fallback: "删除文件夹…"),
                    role: .destructive
                ) {
                    confirmDeleteFolder()
                }
                .disabled(!appState.isWritable)
            }
        }
        .popover(isPresented: $showBlueprintPopover) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(TroveL10n.f("sidebar.blueprint.title", fallback: "文件夹蓝图：%@", node.name))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(TroveL10n.t("sidebar.blueprint.subtitle", fallback: "拖入或归档到此文件夹时，自动追加标签、设置星级与审片标记"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                TroveGlassDivider()

                VStack(alignment: .leading, spacing: 8) {
                    TroveGlassTextField(
                        placeholder: TroveL10n.t("sidebar.blueprint.tags_placeholder", fallback: "自动标签 (逗号分隔)"),
                        text: $bpTagsDraft,
                        leadingIcon: "tag",
                        font: .callout,
                        showsClearButton: true
                    )

                    Picker(TroveL10n.t("sidebar.blueprint.auto_rating", fallback: "自动星级"), selection: $bpStar) {
                        Text(TroveL10n.t("sidebar.blueprint.rating_unchanged", fallback: "不修改星级")).tag(0)
                        ForEach(1...5, id: \.self) { n in Text("★\(n)").tag(n) }
                    }

                    Picker(TroveL10n.t("sidebar.blueprint.auto_triage", fallback: "自动审片"), selection: $bpTriage) {
                        Text(TroveL10n.t("sidebar.blueprint.triage_unchanged", fallback: "不修改审片状态")).tag(TriageFlag.none)
                        Text(TroveL10n.t("sidebar.blueprint.triage_pick", fallback: "自动标记精选 (Pick)")).tag(TriageFlag.pick)
                        Text(TroveL10n.t("sidebar.blueprint.triage_reject", fallback: "自动标记淘汰 (Reject)")).tag(TriageFlag.reject)
                    }
                }

                TroveGlassDivider()

                HStack(spacing: 8) {
                    TroveGlassPillButton(
                        title: TroveL10n.t("sidebar.blueprint.clear", fallback: "清除蓝图"),
                        style: .subtle,
                        isDisabled: !appState.isWritable,
                        compact: true
                    ) {
                        if appState.extendedMeta.setBlueprint(nil, for: node.id) {
                            showBlueprintPopover = false
                        } else if !appState.isWritable {
                            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                        }
                    }
                    .help(appState.isWritable ? TroveL10n.t("sidebar.blueprint.clear_help", fallback: "清除此文件夹蓝图规则") : appState.readOnlyReasonMessage)
                    Spacer()
                    TroveGlassPillButton(
                        title: TroveL10n.t("common.save", fallback: "保存"),
                        style: .accent,
                        isDisabled: !appState.isWritable,
                        compact: true
                    ) {
                        let tags = TroveFormat.parseTags(bpTagsDraft)
                        let ok = appState.extendedMeta.setBlueprint(
                            FolderBlueprint(
                                autoTags: tags,
                                autoStar: bpStar > 0 ? bpStar : nil,
                                autoTriage: bpTriage == .none ? nil : bpTriage
                            ),
                            for: node.id
                        )
                        if ok {
                            showBlueprintPopover = false
                        } else if !appState.isWritable {
                            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                        }
                    }
                    .help(appState.isWritable ? TroveL10n.t("sidebar.blueprint.save_help", fallback: "保存文件夹蓝图规则") : appState.readOnlyReasonMessage)
                }
            }
            .padding(14)
            .frame(width: 304)
            .troveGlassPanel(edge: .floating)
        }
        .onDrop(
            of: [Self.folderIdType, AssetDrop.type, .fileURL, .folder],
            delegate: FolderRowDropDelegate(
                isPhysicalFS: node.isPhysicalFS,
                isWritable: appState.isWritable,
                folderIdType: Self.folderIdType,
                dropZone: $dropZone,
                onPerform: { providers, zone in
                    handleDrop(providers: providers, zone: zone)
                }
            )
        )
    }

    private func confirmDeleteFolder() {
        var subtreeIds = Set<String>()
        Self.collectSubtreeIds(node, into: &subtreeIds)
        let descendantCount = max(0, subtreeIds.count - 1)
        let kindLabel = appState.isInPlaceLibrary
            ? TroveL10n.t("sidebar.folder.vcol_noun", fallback: "虚拟合集")
            : TroveL10n.t("sidebar.folder.folder_noun", fallback: "文件夹")
        let childLabel = appState.isInPlaceLibrary
            ? TroveL10n.t("sidebar.folder.subvcol_noun", fallback: "子合集")
            : TroveL10n.t("sidebar.folder.subfolder_noun", fallback: "子文件夹")

        deleteFolderSubtreeIds = subtreeIds
        deleteFolderTitleText = TroveL10n.f("sidebar.folder.delete_title", fallback: "确认删除%@「%@」？", kindLabel, node.name)
        if descendantCount > 0 {
            deleteFolderBodyText = TroveL10n.f("sidebar.folder.delete_body_children", fallback: "将同时递归删除其下 %d 个%@。此操作仅移除分类归属，不会删除素材原文件（可用 ⌘Z 撤销）。", descendantCount, childLabel)
        } else {
            deleteFolderBodyText = TroveL10n.f("sidebar.folder.delete_body_single", fallback: "此操作将移除该%@及其可能包含的所有子级分类，不会删除素材原文件（可用 ⌘Z 撤销）。", kindLabel)
        }
        showDeleteFolderConfirm = true
    }

    @ViewBuilder
    private func folderCloudStorageMenu() -> some View {
        Menu {
            Button {
                guard let lib = appState.libHandle else { return }
                let folderId = node.id
                let targetAppState = appState
                Task { @MainActor in
                    let ids = await Task.detached(priority: .userInitiated) {
                        Self.collectFolderItemIds(lib: lib, folderId: folderId)
                    }.value
                    guard !ids.isEmpty, targetAppState.libHandle === lib else { return }
                    _ = await targetAppState.hydrateItems(ids: ids)
                }
            } label: {
                Label(TroveL10n.t("sidebar.cloud.keep_all_local", fallback: "全部下载到本地（保留副本）"), systemImage: "icloud.and.arrow.down")
            }

            Button {
                guard let lib = appState.libHandle else { return }
                let folderId = node.id
                let targetAppState = appState
                Task { @MainActor in
                    let ids = await Task.detached(priority: .userInitiated) {
                        Self.collectFolderItemIds(lib: lib, folderId: folderId)
                    }.value
                    guard !ids.isEmpty, targetAppState.libHandle === lib else { return }
                    _ = await targetAppState.evictItems(ids: ids)
                }
            } label: {
                Label(TroveL10n.t("icloud.action.remove_download", fallback: "移除本地下载（释放空间）"), systemImage: "icloud.slash")
            }
        } label: {
            Label(TroveL10n.t("sidebar.cloud.storage_menu", fallback: "iCloud 存储"), systemImage: "icloud")
        }
    }

    private nonisolated static func collectFolderItemIds(lib: TroveLibraryHandle, folderId: String) -> [String] {
        guard let qh = lib.runQueryV2(folder: folderId) else { return [] }
        let total = qh.total
        guard total > 0 else { return [] }
        var out: [String] = []
        out.reserveCapacity(total)
        for pos in 0..<total {
            if let idx = qh.itemIdx(at: pos), let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                out.append(iid)
            }
        }
        return out
    }

    @ViewBuilder
    private func privacyBoundaryMenu(own: FolderPrivacyState, effective: FolderPrivacyState) -> some View {
        Menu {
            Button {
                appState.setFolderPrivacy(
                    folderId: node.id,
                    aiIndexingAllowed: !own.aiIndexingAllowed,
                    mcpVisible: own.mcpVisible
                )
            } label: {
                let inheritedBlock = !effective.aiIndexingAllowed && own.aiIndexingAllowed
                Label(
                    inheritedBlock
                        ? TroveL10n.t("sidebar.privacy.ai_inherited_off", fallback: "允许 AI 索引（父目录已禁用）")
                        : TroveL10n.t("sidebar.privacy.ai_allow", fallback: "允许 AI 索引"),
                    systemImage: effective.aiIndexingAllowed ? "checkmark" : "nosign"
                )
            }
            .disabled(!appState.isWritable)

            Button {
                appState.setFolderPrivacy(
                    folderId: node.id,
                    aiIndexingAllowed: own.aiIndexingAllowed,
                    mcpVisible: !own.mcpVisible
                )
            } label: {
                let inheritedHide = !effective.mcpVisible && own.mcpVisible
                Label(
                    inheritedHide
                        ? TroveL10n.t("sidebar.privacy.mcp_inherited_off", fallback: "对 MCP Agent 可见（父目录已隐藏）")
                        : TroveL10n.t("sidebar.privacy.mcp_visible", fallback: "对 MCP Agent 可见"),
                    systemImage: effective.mcpVisible ? "checkmark" : "eye.slash"
                )
            }
            .disabled(!appState.isWritable)
        } label: {
            Label(TroveL10n.t("sidebar.privacy.menu", fallback: "隐私边界"), systemImage: effective.isRestricted ? "lock.shield.fill" : "lock.shield")
        }
    }

    private static func privacyTooltip(own: FolderPrivacyState, effective: FolderPrivacyState) -> String {
        var parts: [String] = []
        if !effective.aiIndexingAllowed {
            parts.append(
                own.aiIndexingAllowed
                    ? TroveL10n.t("sidebar.privacy.tip_ai_inherited", fallback: "禁止 AI 索引（继承自父目录）")
                    : TroveL10n.t("sidebar.privacy.tip_ai_off", fallback: "禁止 AI 索引")
            )
        }
        if !effective.mcpVisible {
            parts.append(
                own.mcpVisible
                    ? TroveL10n.t("sidebar.privacy.tip_mcp_inherited", fallback: "对 MCP Agent 隐藏（继承自父目录）")
                    : TroveL10n.t("sidebar.privacy.tip_mcp_off", fallback: "对 MCP Agent 隐藏")
            )
        }
        return parts.joined(separator: " · ")
    }

    private func handleDrop(providers: [NSItemProvider], zone: FolderRowDropZone) -> Bool {
        let folderProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(Self.folderIdType.identifier) }

        if let folderProvider = folderProviders.first {
            if node.isPhysicalFS {
                appState.showToast(TroveL10n.t("sidebar.drop.err_physical_folder", fallback: "不能将文件夹移入只读磁盘物理目录"))
                return false
            }
            guard appState.isWritable, let lib = appState.libHandle else { return false }
            let targetNodeId = node.id
            let targetParentId = parentId
            let siblingsSnapshot = siblingIds
            let targetSiblingIndex = siblingIndex
            let wantsReorderBefore = (zone == .before) || NSEvent.modifierFlags.contains(.option)
            let wantsReorderAfter = (zone == .after) && !wantsReorderBefore
            folderProvider.loadDataRepresentation(forTypeIdentifier: Self.folderIdType.identifier) { data, _ in
                guard let data, let draggedId = String(data: data, encoding: .utf8), !draggedId.isEmpty else { return }
                Task { @MainActor in
                    guard appState.libHandle === lib, !appState.privacyVault.isPrivacyShieldActive, draggedId != targetNodeId else { return }
                    if let draggedNode = Self.findNode(id: draggedId, in: appState.folderTree) {
                        var subtree = Set<String>()
                        Self.collectSubtreeIds(draggedNode, into: &subtree)
                        if subtree.contains(targetNodeId) {
                            appState.showToast(TroveL10n.t("sidebar.drop.err_self_child", fallback: "不能将文件夹移入其子文件夹中"))
                            return
                        }
                    }
                    if (wantsReorderBefore || wantsReorderAfter),
                       let fromIdx = siblingsSnapshot.firstIndex(of: draggedId)
                    {
                        var reordered = siblingsSnapshot
                        reordered.remove(at: fromIdx)
                        let baseTarget = reordered.firstIndex(of: targetNodeId) ?? min(reordered.count, targetSiblingIndex)
                        let insertIdx = wantsReorderAfter ? min(reordered.count, baseTarget + 1) : baseTarget
                        reordered.insert(draggedId, at: insertIdx)
                        _ = await appState.reorderFolders(parentId: targetParentId, orderedIds: reordered)
                    } else if wantsReorderBefore || wantsReorderAfter {
                        _ = await appState.moveFolder(id: draggedId, newParentId: targetParentId)
                    } else {
                        _ = await appState.moveFolder(id: draggedId, newParentId: targetNodeId)
                    }
                }
            }
            return true
        }

        if providers.contains(where: AssetDrop.hasItemID) {
            if node.isPhysicalFS {
                appState.showToast(TroveL10n.t("sidebar.drop.err_physical_item", fallback: "物理磁盘目录为只读镜像，如需多归类请拖入「虚拟合集」"))
                return false
            }
            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return false
            }
            return AssetDrop.receive(providers, in: appState) { ids in
                appState.addItems(ids: ids, toFolder: node.id)
            }
        }

        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return false
        }
        return AssetDrop.receiveFiles(providers, in: appState) { urls in
            appState.importExternalURLs(urls, targetFolderId: node.id)
        }
    }
}

/// On-demand folder move target picker sheet, eliminating eager `O(F²)` submenu construction
/// inside every `FolderTreeRow` `.contextMenu` during normal sidebar renders.
struct SidebarMoveFolderSheet: View {
    let node: FolderTreeNode
    let parentId: String?
    @ObservedObject var appState: AppState
    let onDismiss: () -> Void

    @ViewState private var filterText: String = ""

    private var targets: [FlatFolderItem] {
        var blocked = Set<String>([node.id])
        func collectSubtree(_ cur: FolderTreeNode) {
            blocked.insert(cur.id)
            for child in cur.children { collectSubtree(child) }
        }
        collectSubtree(node)
        if let parentId {
            blocked.insert(parentId)
        }
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return appState.summary.writableFolders.filter { target in
            guard !blocked.contains(target.id) else { return false }
            if q.isEmpty { return true }
            return target.name.lowercased().contains(q)
        }
    }

    var body: some View {
        let list = targets
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .foregroundStyle(Color.accentColor)
                Text("\(TroveL10n.t("sidebar.folder.move_into", fallback: "移入其他文件夹")) · \(node.name)")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }

            TroveGlassTextField(
                placeholder: TroveL10n.t("sidebar.filter_folders.placeholder", fallback: "快速过滤文件夹…"),
                text: $filterText,
                leadingIcon: "magnifyingglass",
                font: .callout,
                showsClearButton: true,
                autoFocusOnAppear: true
            )

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if parentId != nil && filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            let fid = node.id
                            onDismiss()
                            Task { @MainActor in
                                _ = await appState.moveFolder(id: fid, newParentId: nil)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.up.to.line")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 16)
                                Text(TroveL10n.t("sidebar.folder.move_top", fallback: "移至顶层"))
                                    .font(.callout)
                                Spacer()
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        TroveGlassDivider()
                            .padding(.vertical, 2)
                    }

                    if list.isEmpty {
                        Text(TroveL10n.t("sidebar.folders.empty_filter", fallback: "无匹配文件夹"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(list) { target in
                            Button {
                                let fid = node.id
                                let dst = target.id
                                onDismiss()
                                Task { @MainActor in
                                    _ = await appState.moveFolder(id: fid, newParentId: dst)
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "folder.fill")
                                        .font(.caption)
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 16)
                                    Text(target.name)
                                        .font(.callout)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer()
                                }
                                .padding(.leading, CGFloat(min(target.depth, 5)) * 12.0 + 8.0)
                                .padding(.trailing, 8)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .frame(minHeight: 160, maxHeight: 280)
            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)

            HStack {
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消"), action: onDismiss)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 360)
    }
}
