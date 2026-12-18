import SwiftUI

// MARK: - Decoupled Bottom HUD (Isolates SwiftUI Invalidations from AppState)

struct BottomFloatingHudView: View {
    let appState: AppState
    @ObservedObject var hudState: WallHudState
    let layoutMode: WallLayoutMode
    var showZoomSlider: Bool? = nil
    let scope: SidebarScope
    let flatFolders: [FlatFolderItem]
    let gapX: Double
    let isWritable: Bool
    let hudNamespace: Namespace.ID
    var availableWidth: CGFloat? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var showQuickTagPopover = false
    @ViewState private var quickTagDraft = ""
    @ViewState private var measuredBatchWidth: CGFloat = 800.0

    var body: some View {
        let hasSelection = hudState.hasSelection
        let isMultiSelection = hudState.hasBatchSelection
        let showZoom = showZoomSlider
            ?? (appState.effectiveLayoutModeRaw != WallLayoutMode.list.rawValue && appState.lensState.resolvedLens != .audioStrip)

        if !hasSelection {
            // Fast path when no selection is active: zero geometry observers, zero resize invalidation.
            TroveGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Spacer(minLength: 8)
                    if showZoom {
                        zoomHudView
                    }
                }
                .frame(maxWidth: .infinity)
            }
        } else {
            let safeW = max(320.0, availableWidth ?? measuredBatchWidth)
            let stackVertically = showZoom && safeW < 600.0
            let batchMaxWidth: CGFloat = (showZoom && !stackVertically)
                ? max(200.0, safeW - 248.0)
                : safeW

            TroveGlassContainer(spacing: 10) {
                if stackVertically {
                    VStack(alignment: .trailing, spacing: 8) {
                        selectionCapsuleContainer(
                            hasSelection: true,
                            isMulti: isMultiSelection,
                            maxWidth: safeW
                        )
                        .frame(maxWidth: safeW, alignment: .leading)

                        zoomHudView
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    HStack(spacing: 10) {
                        selectionCapsuleContainer(
                            hasSelection: true,
                            isMulti: isMultiSelection,
                            maxWidth: batchMaxWidth
                        )

                        Spacer(minLength: 8)

                        if showZoom {
                            zoomHudView
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .background {
                if availableWidth == nil {
                    Color.clear
                        .allowsHitTesting(false)
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            let w = proxy.size.width
                            guard w > 10 else { return 800.0 }
                            return floor(w / 24.0) * 24.0
                        } action: { nextW in
                            if measuredBatchWidth != nextW {
                                measuredBatchWidth = nextW
                            }
                        }
                }
            }
        }
    }

    private var zoomHudView: some View {
        ZoomSliderHUD(
            wallView: appState.wallView,
            layoutMode: layoutMode,
            layoutCols: hudState.layoutCols,
            layoutRevision: hudState.layoutRevision,
            viewportWidth: hudState.viewportWidth,
            liveZoomCols: hudState.liveZoomCols,
            liveZoomNorm: hudState.liveZoomNorm,
            gapX: gapX,
            hudNamespace: hudNamespace
        )
    }

    @ViewBuilder
    private func selectionCapsuleContainer(hasSelection: Bool, isMulti: Bool, maxWidth: CGFloat) -> some View {
        ZStack {
            if hasSelection {
                let isCompactWidth = maxWidth < (isMulti ? 700.0 : 620.0)
                Group {
                    if scope == .trash {
                        trashSelectionActionsRow(isMulti: isMulti)
                    } else {
                        selectionActionsRow(isMulti: isMulti, isCompact: isCompactWidth)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .frame(maxWidth: maxWidth)
                .troveGlassCapsule(interactive: true)
                .troveGlassID("hud.batch", in: hudNamespace)
                .transition(.opacity.combined(with: .scale(scale: 0.97)))
            }
        }
        .troveAnimation(
            TroveMotion.panelReveal,
            value: hasSelection,
            enabled: appState.displayOptions.enableAnimations,
            reduceMotion: reduceMotion
        )
    }

    private func trashSelectionActionsRow(isMulti: Bool) -> some View {
        let roReason = appState.readOnlyReasonMessage
        return HStack(spacing: 8) {
            Text(TroveL10n.f("hud.batch.selected", fallback: "已选 %d 项", hudState.selectedCount))
                .font(.caption.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .padding(.horizontal, 4)
                .accessibilityLabel(TroveL10n.f("hud.batch.selected_a11y", fallback: "已选中 %d 项素材", hudState.selectedCount))

            hudDivider

            TroveGlassPillButton(
                title: appState.restoreFromTrashActionTitle,
                systemImage: "arrow.uturn.backward.circle",
                style: .accent,
                isDisabled: !isWritable,
                compact: true
            ) {
                appState.restoreSelectedFromTrash()
            }
            .help(isWritable ? appState.restoreFromTrashActionTitle : roReason)

            if !isMulti, !appState.isInPlaceOfflineReadOnly {
                HudIconButton(
                    systemImage: "folder",
                    size: 24,
                    iconSize: 11.5,
                    helpText: TroveL10n.t("menu.reveal_in_finder", fallback: "在访达中显示 (⌥⌘R)"),
                    a11yLabel: TroveL10n.t("menu.reveal_in_finder", fallback: "在访达中显示")
                ) {
                    guard appState.selectedItemIndices.count == 1, let current = appState.selectedItemIndices.first else { return }
                    appState.libHandle?.revealItem(itemIdx: current)
                }
            }

            HudIconButton(
                systemImage: "xmark.circle.fill",
                size: 24,
                iconSize: 12,
                tint: TroveGlassTokens.secondaryText,
                helpText: TroveL10n.t("hud.batch.deselect", fallback: "取消选择"),
                a11yLabel: TroveL10n.t("hud.batch.deselect", fallback: "取消选择")
            ) {
                appState.clearSelection()
            }
        }
    }

    private func selectionActionsRow(isMulti: Bool, isCompact: Bool) -> some View {
        let writableFolders = appState.writableFolders
        let roReason = appState.readOnlyReasonMessage
        let unanimousStar = isMulti ? hudState.unanimousSelectionStar : hudState.primarySelectionStar
        let unanimousTriage = isMulti ? hudState.unanimousSelectionTriage : hudState.primarySelectionTriage
        let isMixedStar = isMulti && unanimousStar == nil

        return HStack(spacing: 6) {
            Text(TroveL10n.f("hud.batch.selected", fallback: "已选 %d 项", hudState.selectedCount))
                .font(.caption.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .padding(.horizontal, 4)
                .accessibilityLabel(TroveL10n.f("hud.batch.selected_a11y", fallback: "已选中 %d 项素材", hudState.selectedCount))

            hudDivider

            // 1..5 star ratings + separated clear-rating action (>=24x24pt hit boxes)
            // On multi-select, light up stars ONLY when all selected items share the same rating; mixed stays neutral outline.
            HStack(spacing: 0) {
                ForEach(1...5, id: \.self) { n in
                    let isStarLit = (unanimousStar ?? 0) >= n
                    HudIconButton(
                        systemImage: isStarLit ? "star.fill" : "star",
                        size: 24,
                        iconSize: 11,
                        tint: isWritable
                            ? (isStarLit ? .yellow : TroveGlassTokens.secondaryText.opacity(isMixedStar ? 0.65 : 0.75))
                            : TroveGlassTokens.secondaryText.opacity(0.45),
                        isDisabled: !isWritable,
                        helpText: isWritable
                            ? (isMulti
                                ? TroveL10n.f("hud.batch.set_star_help", fallback: "全部设为 %d 星", n)
                                : TroveL10n.f("hud.selection.set_star_help", fallback: "设为 %d 星", n))
                            : roReason,
                        a11yLabel: TroveL10n.f("hud.batch.set_star_a11y", fallback: "设为 %d 星", n)
                    ) {
                        if !isMulti && hudState.primarySelectionStar != n {
                            hudState.primarySelectionStar = n
                        }
                        hudState.unanimousSelectionStar = n
                        appState.updateSelectedItems(spec: ["star": n])
                    }
                }

                HudIconButton(
                    systemImage: "star.slash",
                    size: 24,
                    iconSize: 11,
                    tint: isWritable ? TroveGlassTokens.secondaryText : TroveGlassTokens.secondaryText.opacity(0.4),
                    isDisabled: !isWritable,
                    helpText: isWritable ? TroveL10n.t("hud.batch.clear_star_help", fallback: "清除星级 (0)") : roReason,
                    a11yLabel: TroveL10n.t("inspector.rating.clear", fallback: "清除评分")
                ) {
                    if !isMulti && hudState.primarySelectionStar != 0 {
                        hudState.primarySelectionStar = 0
                    }
                    hudState.unanimousSelectionStar = 0
                    appState.updateSelectedItems(spec: ["star": 0])
                }
                .padding(.leading, 4)
            }

            hudDivider

            // Triage P / X / U (highlights active fill ONLY when selection unanimously matches)
            HStack(spacing: 2) {
                let isPickActive = (unanimousTriage == TriageFlag.pick.rawValue)
                let isRejectActive = (unanimousTriage == TriageFlag.reject.rawValue)

                HudIconButton(
                    systemImage: isPickActive ? "checkmark.circle.fill" : "checkmark.circle",
                    size: 24,
                    iconSize: 12,
                    tint: isWritable
                        ? (isPickActive ? .green : .green.opacity(0.65))
                        : .secondary.opacity(0.4),
                    isDisabled: !isWritable,
                    isActive: isPickActive,
                    activeFill: Color.green.opacity(0.18),
                    helpText: isWritable ? TroveL10n.t("hud.batch.pick_help", fallback: "精选 (P)") : roReason,
                    a11yLabel: TroveL10n.t("hud.batch.pick_a11y", fallback: "标记为精选")
                ) {
                    if !isMulti && hudState.primarySelectionTriage != TriageFlag.pick.rawValue {
                        hudState.primarySelectionTriage = TriageFlag.pick.rawValue
                    }
                    hudState.unanimousSelectionTriage = TriageFlag.pick.rawValue
                    appState.setTriageForSelection(.pick)
                }

                HudIconButton(
                    systemImage: isRejectActive ? "xmark.circle.fill" : "xmark.circle",
                    size: 24,
                    iconSize: 12,
                    tint: isWritable
                        ? (isRejectActive ? .red : .red.opacity(0.65))
                        : .secondary.opacity(0.4),
                    isDisabled: !isWritable,
                    isActive: isRejectActive,
                    activeFill: Color.red.opacity(0.18),
                    helpText: isWritable ? TroveL10n.t("hud.batch.reject_help", fallback: "淘汰 (X)") : roReason,
                    a11yLabel: TroveL10n.t("hud.batch.reject_a11y", fallback: "标记为淘汰")
                ) {
                    if !isMulti && hudState.primarySelectionTriage != TriageFlag.reject.rawValue {
                        hudState.primarySelectionTriage = TriageFlag.reject.rawValue
                    }
                    hudState.unanimousSelectionTriage = TriageFlag.reject.rawValue
                    appState.setTriageForSelection(.reject)
                }

                HudIconButton(
                    systemImage: "minus.circle",
                    size: 24,
                    iconSize: 12,
                    tint: isWritable ? TroveGlassTokens.secondaryText : TroveGlassTokens.secondaryText.opacity(0.4),
                    isDisabled: !isWritable,
                    helpText: isWritable ? TroveL10n.t("hud.batch.unflag_help", fallback: "清除审片标记 (U)") : roReason,
                    a11yLabel: TroveL10n.t("hud.batch.unflag_a11y", fallback: "清除审片标记")
                ) {
                    if !isMulti && hudState.primarySelectionTriage != TriageFlag.none.rawValue {
                        hudState.primarySelectionTriage = TriageFlag.none.rawValue
                    }
                    hudState.unanimousSelectionTriage = TriageFlag.none.rawValue
                    appState.setTriageForSelection(.none)
                }
            }

            hudDivider

            // Quick Tag Popover with autocomplete
            HudIconButton(
                systemImage: "tag",
                size: 24,
                iconSize: 11.5,
                tint: isWritable ? .primary : .secondary.opacity(0.45),
                isDisabled: !isWritable,
                helpText: isWritable
                    ? (isMulti
                        ? TroveL10n.t("hud.batch.tag_help", fallback: "批量快捷打标")
                        : TroveL10n.t("hud.selection.tag_help", fallback: "快捷打标"))
                    : roReason,
                a11yLabel: isMulti
                    ? TroveL10n.t("hud.batch.tag_a11y", fallback: "批量打标")
                    : TroveL10n.t("hud.selection.tag_a11y", fallback: "添加标签")
            ) {
                quickTagDraft = ""
                showQuickTagPopover.toggle()
            }
            .popover(isPresented: $showQuickTagPopover, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(
                        isMulti
                            ? TroveL10n.f("hud.batch.tag_title", fallback: "为已选 %d 项添加标签", hudState.selectedCount)
                            : TroveL10n.t("hud.selection.tag_title", fallback: "为所选素材添加标签")
                    )
                    .font(.caption.weight(.semibold))
                    TroveGlassTextField(
                        placeholder: TroveL10n.t("lightbox.tag.placeholder", fallback: "输入标签（逗号分隔）"),
                        text: $quickTagDraft,
                        leadingIcon: "tag",
                        font: .caption,
                        showsClearButton: true,
                        autoFocusOnAppear: true,
                        onSubmit: { commitBatchQuickTag() }
                    )
                    TagAutocompleteSuggestionBar(
                        query: quickTagDraft,
                        allTags: appState.tags
                    ) { picked in
                        appendTagSuggestion(picked)
                    }
                    HStack {
                        Spacer()
                        TroveGlassPillButton(
                            title: TroveL10n.t("common.apply", fallback: "应用"),
                            style: .accent,
                            isDisabled: quickTagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                            compact: true
                        ) {
                            commitBatchQuickTag()
                        }
                    }
                }
                .padding(12)
                .frame(width: 276)
                .troveGlassPanel(edge: .floating)
            }

            if !isCompact {
                if !writableFolders.isEmpty {
                    FolderPickerMenu(
                        folders: writableFolders,
                        arrowEdge: .top,
                        isDisabled: !isWritable
                    ) { f in
                        appState.addSelectedToFolder(folderId: f.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "folder.badge.plus")
                                .font(.system(size: 11.5, weight: .medium))
                            Text(TroveL10n.t("hud.batch.file", fallback: "归档"))
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Text("M").font(.caption2).foregroundStyle(.secondary)
                        }
                        .foregroundStyle(isWritable ? Color.primary : Color.secondary.opacity(0.45))
                        .padding(.horizontal, 8)
                        .frame(minHeight: 24)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .fixedSize()
                    .help(isWritable
                        ? (appState.isInPlaceLibrary
                            ? TroveL10n.t("hud.batch.file_virtual_help", fallback: "归档到虚拟合集 (M)")
                            : TroveL10n.t("hud.batch.file_folder_help", fallback: "归档到文件夹 (M)"))
                        : roReason)
                    .accessibilityLabel(TroveL10n.t("hud.batch.file_a11y", fallback: "归档所选素材"))
                } else if isWritable {
                    let title = TroveL10n.t("hud.batch.create_file", fallback: "新建文件夹并归档 (M)")
                    HudIconButton(
                        systemImage: "folder.badge.plus",
                        helpText: title,
                        a11yLabel: title
                    ) { appState.openQuickJump(mode: .quickFileFolder) }
                }

                // Workflow shortcuts: Stack (⌘G), Compare (C), Survey (N) [multi-only], Shelf (B) [all]
                HStack(spacing: 2) {
                    if isMulti {
                        HudIconButton(
                            systemImage: "square.stack.3d.up",
                            size: 24,
                            iconSize: 11.5,
                            tint: isWritable ? .primary : .secondary.opacity(0.45),
                            isDisabled: !isWritable,
                            helpText: isWritable ? TroveL10n.t("hud.batch.stack_help", fallback: "创建叠放组 (⌘G)") : roReason,
                            a11yLabel: TroveL10n.t("hud.batch.stack_a11y", fallback: "创建叠放组")
                        ) {
                            appState.createStackFromSelection()
                        }

                        HudIconButton(
                            systemImage: "rectangle.split.2x1",
                            size: 24,
                            iconSize: 11.5,
                            helpText: "\(TroveL10n.termCompare) (C)",
                            a11yLabel: TroveL10n.termCompare
                        ) {
                            appState.openCompare()
                        }

                        HudIconButton(
                            systemImage: "square.grid.3x2",
                            size: 24,
                            iconSize: 11.5,
                            helpText: "\(TroveL10n.termSurvey) (N)",
                            a11yLabel: TroveL10n.termSurvey
                        ) {
                            appState.openSurvey()
                        }
                    }

                    HudShelfAction(appState: appState, inMenu: false)
                }

                hudDivider

                HStack(spacing: 2) {
                    if isMulti {
                        HudIconButton(
                            systemImage: "pencil.and.list.clipboard",
                            size: 24,
                            iconSize: 11.5,
                            tint: isWritable ? .primary : .secondary.opacity(0.45),
                            isDisabled: !isWritable,
                            helpText: isWritable ? TroveL10n.t("hud.batch.rename_help", fallback: "批量重命名所选素材… (⇧⌘B)") : roReason,
                            a11yLabel: TroveL10n.t("hud.batch.rename_a11y", fallback: "批量重命名")
                        ) {
                            appState.openBatchSheet(.batchRename)
                        }
                    } else {
                        HudIconButton(
                            systemImage: "pencil",
                            size: 24,
                            iconSize: 11.5,
                            tint: isWritable ? .primary : .secondary.opacity(0.45),
                            isDisabled: !isWritable,
                            helpText: isWritable ? TroveL10n.t("hud.selection.rename_help", fallback: "重命名所选素材…") : roReason,
                            a11yLabel: TroveL10n.t("hud.selection.rename_a11y", fallback: "重命名")
                        ) {
                            appState.promptRenamePrimaryItem()
                        }
                    }

                    HudIconButton(
                        systemImage: "square.and.arrow.up",
                        size: 24,
                        iconSize: 11.5,
                        tint: appState.isInPlaceOfflineReadOnly ? .secondary.opacity(0.45) : .primary,
                        isDisabled: appState.isInPlaceOfflineReadOnly,
                        helpText: appState.isInPlaceOfflineReadOnly
                            ? appState.readOnlyReasonMessage
                            : TroveL10n.t("hud.batch.export_help", fallback: "导出选中素材… (⇧⌘E)"),
                        a11yLabel: TroveL10n.t("hud.batch.export_a11y", fallback: "导出选中素材")
                    ) {
                        appState.openExportSheet()
                    }

                    if appState.supportsCloudHydration {
                        BottomBatchICloudDownloadButton(
                            appState: appState,
                            selectionState: appState.selectionState
                        )
                    }
                }
            } else {
                Menu {
                    if !writableFolders.isEmpty {
                        Menu(TroveL10n.t("hud.batch.file", fallback: "归档")) {
                            ForEach(writableFolders.prefix(40)) { f in
                                Button(f.name) {
                                    appState.addSelectedToFolder(folderId: f.id)
                                }
                            }
                        }
                        .disabled(!isWritable)
                    }

                    HudShelfAction(appState: appState, inMenu: true)

                    if isMulti {
                        Button {
                            appState.createStackFromSelection()
                        } label: {
                            Label(TroveL10n.t("hud.batch.stack_a11y", fallback: "创建叠放组"), systemImage: "square.stack.3d.up")
                        }
                        .disabled(!isWritable)

                        Button {
                            appState.openCompare()
                        } label: {
                            Label(TroveL10n.termCompare, systemImage: "rectangle.split.2x1")
                        }

                        Button {
                            appState.openSurvey()
                        } label: {
                            Label(TroveL10n.termSurvey, systemImage: "square.grid.3x2")
                        }

                        Divider()

                        Button {
                            appState.openBatchSheet(.batchRename)
                        } label: {
                            Label(TroveL10n.t("hud.batch.rename_a11y", fallback: "批量重命名"), systemImage: "pencil.and.list.clipboard")
                        }
                        .disabled(!isWritable)
                    } else {
                        Divider()

                        Button {
                            appState.promptRenamePrimaryItem()
                        } label: {
                            Label(TroveL10n.t("hud.selection.rename_a11y", fallback: "重命名"), systemImage: "pencil")
                        }
                        .disabled(!isWritable)
                    }

                    Button {
                        appState.openExportSheet()
                    } label: {
                        Label(TroveL10n.t("hud.batch.export_a11y", fallback: "导出选中素材"), systemImage: "square.and.arrow.up")
                    }
                    .disabled(appState.isInPlaceOfflineReadOnly)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(TroveL10n.t("hud.batch.more_actions_help", fallback: "更多批量操作"))
                .accessibilityLabel(TroveL10n.t("hud.batch.more_actions_help", fallback: "更多批量操作"))
            }

            HStack(spacing: 2) {
                HudIconButton(
                    systemImage: appState.isInPlaceLibrary ? "eye.slash" : "trash",
                    size: 24,
                    iconSize: 11.5,
                    tint: isWritable ? .red : .secondary.opacity(0.45),
                    isDisabled: !isWritable,
                    helpText: isWritable ? appState.moveToTrashActionTitle : roReason,
                    a11yLabel: appState.moveToTrashActionTitle
                ) {
                    appState.moveSelectedToTrash()
                }

                HudIconButton(
                    systemImage: "xmark.circle.fill",
                    size: 24,
                    iconSize: 12,
                    tint: TroveGlassTokens.secondaryText,
                    helpText: TroveL10n.t("hud.batch.deselect", fallback: "取消选择"),
                    a11yLabel: TroveL10n.t("hud.batch.deselect", fallback: "取消选择")
                ) {
                    appState.clearSelection()
                }
            }
        }
    }

    private var hudDivider: some View {
        Rectangle()
            .fill(TroveGlassTokens.hairlineDivider)
            .frame(width: 1, height: 14)
            .accessibilityHidden(true)
    }

    private func appendTagSuggestion(_ tag: String) {
        var parts = quickTagDraft.split(whereSeparator: { $0 == "," || $0 == "，" }).map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        if !parts.isEmpty && !quickTagDraft.hasSuffix(",") && !quickTagDraft.hasSuffix("，") {
            parts.removeLast()
        }
        parts.append(tag)
        quickTagDraft = parts.joined(separator: ", ") + ", "
    }

    private func commitBatchQuickTag() {
        let parsed = TroveFormat.parseTags(quickTagDraft)
        guard !parsed.isEmpty else { return }
        let ids = appState.selectedItemIds()
        appState.appendTags(parsed, toItemIds: ids)
        quickTagDraft = ""
        showQuickTagPopover = false
    }
}

// Only the shelf control depends on the identities of otherwise equivalent selections.
private struct HudShelfAction: View {
    let appState: AppState
    let inMenu: Bool
    @ObservedObject private var selection: SelectionState
    @ObservedObject private var shelf: ToastHudStore

    init(appState: AppState, inMenu: Bool) {
        self.appState = appState
        self.inMenu = inMenu
        self.selection = appState.selectionState
        self.shelf = appState.toastHud
    }

    var body: some View {
        let removing = appState.selectionOnShelf
        let icon = removing ? "tray.and.arrow.up" : "tray.and.arrow.down"
        let title = removing ? ReviewText.t("shelfRemove") : TroveL10n.t("hud.batch.shelf_a11y", fallback: "加入暂存架")
        if inMenu {
            Button { appState.toggleShelfForSelection() } label: { Label(title, systemImage: icon) }
        } else {
            HudIconButton(
                systemImage: icon, size: 24, iconSize: 11.5,
                helpText: removing ? title : TroveL10n.t("hud.batch.shelf_help", fallback: "加入暂存架 (B)"),
                a11yLabel: title
            ) { appState.toggleShelfForSelection() }
        }
    }
}

private struct BottomBatchICloudDownloadButton: View {
    let appState: AppState
    @ObservedObject var selectionState: SelectionState
    @ObservedObject private var cloudSync: CloudSyncStore
    @ViewState private var cloudOnlyIds: [String] = []

    init(appState: AppState, selectionState: SelectionState) {
        self.appState = appState
        self.selectionState = selectionState
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
    }

    var body: some View {
        let taskKey = "\(selectionState.selectionVersion)|\(appState.cloudOnlyCount)|\(appState.cloudItemResidencyById.count)"
        Group {
            if !cloudOnlyIds.isEmpty {
                HudIconButton(
                    systemImage: "icloud.and.arrow.down",
                    size: 24,
                    iconSize: 11.5,
                    tint: Color.accentColor,
                    helpText: TroveL10n.f("hud.batch.icloud_dl_help", fallback: "从 iCloud 下载选中的 %d 项仅云端素材", cloudOnlyIds.count),
                    a11yLabel: TroveL10n.t("hud.batch.icloud_dl_a11y", fallback: "下载选中的仅云端素材")
                ) {
                    let ids = cloudOnlyIds
                    Task { @MainActor in
                        _ = await appState.hydrateItems(ids: ids)
                    }
                }
            }
        }
        .task(id: taskKey) {
            let indices = selectionState.selectedItemIndices
            guard let lib = appState.libHandle, !indices.isEmpty else {
                if !cloudOnlyIds.isEmpty { cloudOnlyIds = [] }
                return
            }
            let residencyMap = appState.cloudItemResidencyById
            guard !residencyMap.isEmpty else {
                if !cloudOnlyIds.isEmpty { cloudOnlyIds = [] }
                return
            }
            let computed = await Task.detached(priority: .userInitiated) { () -> [String] in
                var out: [String] = []
                for idx in indices {
                    if Task.isCancelled { return [] }
                    if let iid = lib.itemId(itemIdx: idx), !iid.isEmpty,
                       residencyMap[iid]?.isCloudOnly == true
                    {
                        out.append(iid)
                    }
                }
                return out
            }.value
            guard !Task.isCancelled else { return }
            if cloudOnlyIds != computed {
                cloudOnlyIds = computed
            }
        }
    }
}

private struct HudIconButton: View {
    let systemImage: String
    var size: CGFloat = 24
    var iconSize: CGFloat = 11.5
    var tint: Color = .primary
    var isDisabled: Bool = false
    var isActive: Bool = false
    var activeFill: Color? = nil
    let helpText: String
    let a11yLabel: String
    let action: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        let hitSize = max(24, size)
        let bgFill: Color = {
            if isActive && !isDisabled {
                return activeFill ?? TroveGlassTokens.rowSelectedFill
            }
            if isHovered && !isDisabled {
                return TroveGlassTokens.rowHoverFill
            }
            return Color.clear
        }()

        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: hitSize, height: hitSize)
                .background(bgFill, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle())
        .disabled(isDisabled)
        .help(helpText)
        .accessibilityLabel(a11yLabel)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered)
    }
}

// MARK: - Isolated Zoom HUD Slider

private struct ZoomSliderHUD: View {
    weak var wallView: MetalWallHostView?
    let layoutMode: WallLayoutMode
    let layoutCols: Int
    let layoutRevision: UInt64
    let viewportWidth: Float
    let liveZoomCols: Int?
    let liveZoomNorm: Double?
    let gapX: Double
    let hudNamespace: Namespace.ID

    @ViewState private var sliderZoomNorm: Double = 0.5
    @ViewState private var isDragging = false

    private var colRange: ClosedRange<Int> {
        MetalWallHostView.columnRange(
            forViewportWidth: max(240.0, viewportWidth),
            gapX: Float(gapX)
        )
    }

    private var displayCols: Int {
        let range = colRange
        if isDragging {
            if let wv = wallView {
                return wv.effectiveSliderDisplayedCols(forNormalized: Float(sliderZoomNorm), range: range)
            }
            let fc = MetalWallHostView.floatCols(forNormalized: Float(sliderZoomNorm), range: range)
            return MetalWallHostView.nearestZoomRung(for: fc, in: range)
        }
        if let live = liveZoomCols {
            return live
        }
        let clampedBase = min(range.upperBound, max(range.lowerBound, layoutCols))
        if layoutMode == .justified, let wv = wallView {
            return wv.effectiveActiveDisplayedCols(fallback: clampedBase)
        }
        return clampedBase
    }

    private func syncSliderFromExternalState() {
        guard !isDragging else { return }
        let target = liveZoomNorm ?? MetalWallHostView.normalizedZoom(forCols: layoutCols, range: colRange)
        if abs(sliderZoomNorm - target) > 1e-4 {
            sliderZoomNorm = target
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            TroveGlassIconButton(
                systemImage: "minus",
                size: 24,
                iconSize: 10,
                iconWeight: .semibold,
                isCircular: true
            ) {
                wallView?.stepZoomColumns(1)
            }
            .help(TroveL10n.t("hud.zoom.out_help", fallback: "缩小卡片 / 增加列数 (⌘-)"))
            .accessibilityLabel(TroveL10n.t("hud.zoom.out_a11y", fallback: "缩小卡片"))

            Slider(
                value: $sliderZoomNorm,
                in: 0.0...1.0,
                onEditingChanged: { editing in
                    isDragging = editing
                    wallView?.setLiveZoomNormalized(Float(sliderZoomNorm), isEnded: !editing)
                }
            )
            .troveOnChange(of: sliderZoomNorm) { _, next in
                if isDragging {
                    wallView?.setLiveZoomNormalized(Float(next), isEnded: false)
                }
            }
            .troveOnChange(of: liveZoomNorm) { _, _ in
                syncSliderFromExternalState()
            }
            .troveOnChange(of: viewportWidth) { _, _ in
                syncSliderFromExternalState()
            }
            .troveOnChange(of: layoutCols) { _, _ in
                syncSliderFromExternalState()
            }
            .troveOnChange(of: layoutRevision) { _, _ in
                syncSliderFromExternalState()
            }
            .onAppear {
                syncSliderFromExternalState()
            }
            .controlSize(.small)
            .frame(width: 96)
            .help(TroveL10n.t("hud.zoom.slider_help", fallback: "平滑缩放列数与卡片尺寸（双击列数复位默认）"))

            TroveGlassIconButton(
                systemImage: "plus",
                size: 24,
                iconSize: 10,
                iconWeight: .semibold,
                isCircular: true
            ) {
                wallView?.stepZoomColumns(-1)
            }
            .help(TroveL10n.t("hud.zoom.in_help", fallback: "放大卡片 / 减少列数 (⌘=)"))
            .accessibilityLabel(TroveL10n.t("hud.zoom.in_a11y", fallback: "放大卡片"))

            Button {
                wallView?.resetZoomToDefault()
            } label: {
                Text(TroveL10n.f("hud.zoom.cols", fallback: "%d 列", displayCols))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(TroveGlassTokens.secondaryText)
                    .frame(minWidth: 38, minHeight: 24, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("hud.zoom.cols_reset_help", fallback: "当前每行列数（点按复位默认）"))
            .accessibilityLabel(TroveL10n.f("hud.zoom.cols_reset_a11y", fallback: "当前 %d 列，点按复位默认缩放", displayCols))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .troveGlassCapsule(interactive: true)
        .troveGlassID("hud.zoom", in: hudNamespace)
    }
}

// MARK: - Semantic Search Floating Status Pill

struct SemanticSearchFloatingBar: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var models: AIModelManager
    @ObservedObject private var semantic: SemanticSearchEngine
    var availableWidth: CGFloat = 760

    @ViewState private var showExcludePopover = false
    @ViewState private var excludeDraft = ""
    @ViewState private var isExcludeHovered = false
    @ViewState private var isSensitivityHovered = false

    init(appState: AppState, availableWidth: CGFloat = 760) {
        self.appState = appState
        self.availableWidth = availableWidth
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._models = ObservedObject(wrappedValue: appState.aiModels)
        self._semantic = ObservedObject(wrappedValue: appState.semanticEngine)
    }

    var body: some View {
        let canUseProminent = appState.matchedTotal > 0
        let maxBarWidth = max(240.0, availableWidth)

        return HStack(spacing: 6) {
            HStack(spacing: 5) {
                if appState.isSemanticSearching || appState.isSemanticExcluding {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
                Text(TroveL10n.t("hud.sem.title", fallback: "语义搜图"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
            }
            .padding(.leading, 4)

            stripDivider

            if !models.isSemanticReady {
                if models.downloadProgress.isActive {
                    let p = models.downloadProgress
                    let pctText: String? = {
                        if p.totalBytes > 0 && !p.isOptimizingStage {
                            let pct = "\(Int((p.fraction * 100).rounded()))%"
                            if let q = p.queueStatusText {
                                return "\(pct) · \(q)"
                            }
                            return pct
                        }
                        return p.queueStatusText
                    }()

                    Text(p.friendlyPhaseTitle)
                        .font(.system(size: 12))
                        .foregroundStyle(TroveGlassTokens.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(-1)

                    if p.totalBytes > 0 && !p.isOptimizingStage {
                        ProgressView(value: p.fraction)
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                            .frame(width: 64)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                            .frame(width: 64)
                    }

                    if let pctText {
                        Text(pctText)
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(TroveGlassTokens.secondaryText)
                            .lineLimit(1)
                    }

                    Button(TroveL10n.t("action.cancel", fallback: "取消")) {
                        models.cancelDownload()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TroveGlassTokens.secondaryText)
                    .help(TroveL10n.t("hud.sem.cancel_dl_help", fallback: "取消当前模型下载"))
                } else {
                    Text(TroveL10n.t("hud.sem.need_model", fallback: "需要本地语义模型"))
                        .font(.system(size: 12))
                        .foregroundStyle(TroveGlassTokens.secondaryText)
                        .lineLimit(1)
                        .layoutPriority(-1)

                    TroveGlassPillButton(
                        title: TroveL10n.t("hud.sem.install_model", fallback: "安装模型…"),
                        style: canUseProminent ? .accent : .subtle,
                        compact: true
                    ) {
                        appState.openAIStudio(tab: .models)
                    }
                }
            } else if semantic.indexedCount == 0 && semantic.indexedVideoKeyframeCount == 0 && appState.localVLM.enrichedCount == 0 {
                if semantic.isBuilding {
                    let total = max(semantic.totalCandidates, semantic.indexedCount)
                    ProgressView(value: semantic.buildProgress)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                        .frame(width: 64)
                    Text(total > 0
                        ? TroveL10n.f("hud.sem.indexing_n", fallback: "索引 %d/%d", semantic.indexedCount, total)
                        : TroveL10n.t("hud.sem.indexing", fallback: "正在建立索引…"))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(TroveGlassTokens.secondaryText)
                        .lineLimit(1)
                        .layoutPriority(-1)
                    Button(TroveL10n.t("common.pause", fallback: "暂停")) {
                        semantic.cancelBuild()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TroveGlassTokens.secondaryText)
                    .help(TroveL10n.t("hud.sem.pause_build_help", fallback: "暂停分析并自动保留已完成进度"))
                } else {
                    Text(TroveL10n.t("hud.sem.not_indexed", fallback: "尚未建立语义索引"))
                        .font(.system(size: 12))
                        .foregroundStyle(TroveGlassTokens.secondaryText)
                        .lineLimit(1)
                        .layoutPriority(-1)
                    TroveGlassPillButton(
                        title: TroveL10n.t("hud.sem.start_index", fallback: "开始分析"),
                        style: canUseProminent ? .accent : .subtle,
                        compact: true
                    ) {
                        semantic.buildIndex(appState: appState, packId: models.activeSemanticPackId)
                    }
                }
            } else {
                if let refIdx = appState.semanticReferenceItemIdx,
                   let refBrief = appState.libHandle?.itemBrief(itemIdx: refIdx)
                {
                    referenceChip(itemIdx: refIdx, brief: refBrief)
                    stripDivider
                }

                excludeButton

                stripDivider

                sensitivityMenu

                if semantic.isBuilding {
                    let total = max(semantic.totalCandidates, semantic.indexedCount)
                    stripDivider
                    HStack(spacing: 6) {
                        ProgressView(value: semantic.buildProgress)
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                            .frame(width: 60)
                        Text(total > 0
                            ? "\(semantic.indexedCount)/\(total)"
                            : TroveL10n.t("hud.sem.updating", fallback: "更新中"))
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(TroveGlassTokens.secondaryText)
                            .lineLimit(1)
                        Button(TroveL10n.t("common.pause", fallback: "暂停")) {
                            semantic.cancelBuild()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(TroveGlassTokens.secondaryText)
                        .help(TroveL10n.t("hud.sem.pause_update_help", fallback: "暂停索引更新并自动保留已完成进度"))
                    }
                    .padding(.horizontal, 2)
                } else if hasActiveSemanticResults {
                    stripDivider
                    let isExclusionOnly = !appState.hasPositiveSemanticQuery && appState.hasActiveSemanticExclusion
                    let isTruncated = isExclusionOnly
                        ? searchDSL.isSemanticExclusionTruncated
                        : searchDSL.isSemanticResultTruncated
                    if isExclusionOnly {
                        let exCnt = searchDSL.semanticExcludedIds.count
                        let exStr = isTruncated ? "\(TroveFormat.count(exCnt))+" : TroveFormat.count(exCnt)
                        Text(TroveL10n.f("hud.sem.excl_only_status", fallback: "已排 %@ · 剩余 %@", exStr, TroveFormat.count(appState.matchedTotal)))
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(Color.orange)
                            .lineLimit(1)
                            .padding(.horizontal, 2)
                    } else {
                        Text(
                            isTruncated
                                ? TroveL10n.f("wall.section.item_count_truncated", fallback: "%@+ 项", TroveFormat.count(appState.matchedTotal))
                                : TroveL10n.f("wall.section.item_count", fallback: "%d 项", appState.matchedTotal)
                        )
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(TroveGlassTokens.secondaryText)
                        .lineLimit(1)
                        .padding(.horizontal, 2)
                        .help(
                            isTruncated
                                ? TroveL10n.t("hud.sem.truncated_help", fallback: "语义检索已达单次展示上限，可切换更严格匹配范围或叠加筛选条件进一步收窄结果")
                                : ""
                        )
                    }
                }
            }

            stripDivider

            TroveGlassIconButton(
                systemImage: "xmark.circle.fill",
                size: 24,
                iconSize: 13,
                isCircular: true
            ) {
                appState.exitSemanticSearch()
            }
            .help(TroveL10n.t("hud.sem.exit", fallback: "退出语义搜索"))
            .accessibilityLabel(TroveL10n.t("hud.sem.exit", fallback: "退出语义搜索"))
        }
        .padding(.horizontal, 8)
        .frame(height: TroveGlassTokens.toolbarPillHeight)
        .frame(maxWidth: maxBarWidth)
        .troveFilterBarGlassCapsule(interactive: true)
    }

    private var hasActiveSemanticResults: Bool {
        (!appState.isSemanticSearching
            && (!appState.effectiveSemanticQueryText.isEmpty || appState.semanticReferenceItemIdx != nil)
            && appState.activeWhitelistIds != nil)
            || (!appState.isSemanticExcluding && appState.hasActiveSemanticExclusion)
    }

    private var stripDivider: some View {
        Rectangle()
            .fill(TroveGlassTokens.hairlineDivider)
            .frame(width: 1, height: 14)
            .accessibilityHidden(true)
    }

    private func referenceChip(itemIdx: UInt32, brief: ItemBrief) -> some View {
        let thumbPath = appState.libHandle?.thumbPath(itemIdx: itemIdx)
            ?? appState.libHandle?.originalPath(itemIdx: itemIdx)
        return HStack(spacing: 5) {
            AsyncItemThumbnailView(itemId: brief.id, path: thumbPath, maxPixel: 64)
                .frame(width: 18, height: 18)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.5)
                )

            Text(brief.name)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 104)

            Button {
                appState.semanticReferenceItemIdx = nil
                appState.runSemanticSearch()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(TroveGlassTokens.secondaryText)
                    .frame(minWidth: 24, minHeight: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("hud.sem.remove_ref", fallback: "移除参考图"))
            .accessibilityLabel(TroveL10n.t("hud.sem.remove_ref", fallback: "移除参考图"))
        }
        .padding(.leading, 3)
        .padding(.trailing, 6)
        .padding(.vertical, 2.5)
        .background(TroveGlassTokens.rowSelectedFill, in: Capsule())
    }

    private var excludeButton: some View {
        let negTrimmed = appState.semanticNegativeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNeg = !negTrimmed.isEmpty

        return Button {
            excludeDraft = appState.semanticNegativeQuery
            showExcludePopover.toggle()
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: "minus.circle")
                    .font(.system(size: 11.5, weight: .medium))
                Text(hasNeg
                    ? TroveL10n.f("hud.sem.excl_fmt", fallback: "排除：%@", negTrimmed)
                    : TroveL10n.t("hud.sem.excl", fallback: "排除"))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .frame(maxWidth: 112)
            }
            .foregroundStyle(hasNeg ? Color.orange : Color.primary)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                hasNeg
                    ? Color.orange.opacity(isExcludeHovered ? 0.20 : 0.14)
                    : (isExcludeHovered ? TroveGlassTokens.rowHoverFill : Color.clear),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .onHover { isExcludeHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isExcludeHovered)
        .help(TroveL10n.t("hud.sem.excl_help", fallback: "设置不希望出现在结果中的画面元素"))
        .popover(isPresented: $showExcludePopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text(TroveL10n.t("hud.sem.excl_title", fallback: "排除画面内容"))
                    .font(.headline)
                Text(TroveL10n.t("hud.sem.excl_desc_global", fallback: "支持全库直接语义排除，也可叠加正向语义检索；多个概念用顿号或逗号分隔，例如：文字、黑白、水印"))
                    .font(.caption)
                    .foregroundStyle(TroveGlassTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                TroveGlassTextField(
                    placeholder: TroveL10n.t("hud.sem.excl_ph", fallback: "输入排除词…"),
                    text: $excludeDraft,
                    leadingIcon: "minus.circle",
                    font: .callout,
                    showsClearButton: true,
                    autoFocusOnAppear: true,
                    onSubmit: { applyExcludeDraft() }
                )
                let activeTerms = appState.semanticNegativeTerms
                if !activeTerms.isEmpty {
                    FlowLayout(spacing: 4, lineSpacing: 4) {
                        ForEach(activeTerms, id: \.self) { term in
                            let removeText = TroveL10n.f("filterbar.excl.chip_remove_help", fallback: "取消排除「%@」", term)
                            HStack(spacing: 4) {
                                Text("−\(term)")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(Color.orange)
                                Button {
                                    appState.removeSemanticNegativeTerm(term)
                                    excludeDraft = appState.semanticNegativeQuery
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8, weight: .bold))
                                        .foregroundStyle(Color.orange.opacity(0.8))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(removeText)
                                .help(removeText)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                        }
                    }
                }
                HStack {
                    if !appState.semanticNegativeQuery.isEmpty || !excludeDraft.isEmpty {
                        TroveGlassPillButton(title: TroveL10n.t("action.clear", fallback: "清除"), style: .subtle, compact: true) {
                            excludeDraft = ""
                            showExcludePopover = false
                            appState.clearSemanticExclusion()
                        }
                    }
                    Spacer()
                    TroveGlassPillButton(title: TroveL10n.t("common.apply", fallback: "应用"), style: .accent, compact: true) {
                        applyExcludeDraft()
                    }
                }
            }
            .padding(14)
            .frame(width: 288)
            .troveGlassPanel(edge: .floating)
        }
    }

    private func applyExcludeDraft() {
        showExcludePopover = false
        appState.applySemanticNegativeQuery(excludeDraft)
    }

    private var sensitivityMenu: some View {
        Menu {
            ForEach(SemanticSensitivity.allCases) { sens in
                Button {
                    appState.semanticSensitivity = sens
                    appState.refreshActiveSemanticSearch()
                } label: {
                    if appState.semanticSensitivity == sens {
                        Label(sens.label, systemImage: "checkmark")
                    } else {
                        Text(sens.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: "scope")
                    .font(.system(size: 11.5, weight: .medium))
                Text(appState.semanticSensitivity.label)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 4)
            .background(isSensitivityHovered ? TroveGlassTokens.rowHoverFill : Color.clear, in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isSensitivityHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isSensitivityHovered)
        .help(TroveL10n.t("hud.sem.sens_help", fallback: "调整语义匹配范围"))
    }
}
