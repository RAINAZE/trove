import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ShelfTrayView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var toastHud: ToastHudStore
    @ObservedObject private var privacyVault = PrivacyVaultController.shared

    private let showResumeAudio: Bool

    init(appState: AppState, showResumeAudio: Bool) {
        self.appState = appState
        self.showResumeAudio = showResumeAudio
        self._toastHud = ObservedObject(wrappedValue: appState.toastHud)
    }
    @ViewState private var tagDraft: String = ""
    @ViewState private var showTagPopover: Bool = false
    @ViewState private var isDropTargeted: Bool = false
    @ViewState private var draggingShelfItemId: String? = nil
    @ViewState private var dropTargetShelfItemId: String? = nil

    private struct PathCacheKey: Equatable {
        let ids: [String]
        let libraryPath: String
        let libRev: UInt64
        let vaultStateRevision: UInt64
    }
    @ViewState private var cachedThumbPaths: [String: String] = [:]
    @ViewState private var cachedPathsLibKey: String = ""

    var body: some View {
        let ids = appState.shelfItemIds.filter { !appState.isItemHiddenInLockedVault(itemId: $0) }
        let writableFolders = appState.writableFolders
        let roReason = appState.readOnlyReasonMessage
        let pathCacheKey = PathCacheKey(
            ids: ids,
            libraryPath: appState.libraryPath,
            libRev: appState.libHandle?.rev ?? 0,
            vaultStateRevision: privacyVault.stateRevision
        )

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                // Pinned Leading: Shelf badge, count & Native NSDraggingSource "Drag All N Items" handle (Drop-Shelf 2.0)
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "tray.full.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(TroveL10n.termShelf)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        Text("\(ids.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(TroveL10n.f("shelf.a11y.count", fallback: "暂存架，共 %d 项", ids.count))

                    if !ids.isEmpty {
                        ShelfBatchDragHandleView(
                            appState: appState,
                            itemIds: ids,
                            isDisabled: PrivacyVaultController.shared.isPrivacyShieldActive || appState.isInPlaceOfflineReadOnly
                        )
                    }
                }
                .fixedSize()

                Rectangle()
                    .fill(TroveGlassTokens.hairlineDivider)
                    .frame(width: 1, height: 14)
                    .padding(.horizontal, 2)

                // Flexible Horizontally Scrollable Action Cluster (zero width overflow on narrow windows)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        if !writableFolders.isEmpty {
                            let folderDisabled = ids.isEmpty || !appState.isWritable
                            FolderPickerMenu(
                                folders: writableFolders,
                                arrowEdge: .top,
                                isDisabled: folderDisabled
                            ) { f in
                                let moveAndClear = NSEvent.modifierFlags.contains(.option)
                                appState.fileShelfToFolder(folderId: f.id, moveAndClear: moveAndClear)
                            } label: {
                                Label(TroveL10n.t("shelf.action.archive", fallback: "归档"), systemImage: "folder.badge.plus")
                                    .font(.caption)
                                    .foregroundStyle(folderDisabled ? Color.secondary.opacity(0.45) : Color.primary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .contentShape(RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous))
                            }
                            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                            .fixedSize()
                            .help(
                                appState.isWritable
                                    ? (appState.isInPlaceLibrary
                                        ? TroveL10n.t("shelf.action.archive_collection_opt_help", fallback: "归档到虚拟合集（按住 ⌥ 移动并清空暂存架）")
                                        : TroveL10n.t("shelf.action.archive_folder_opt_help", fallback: "归档到文件夹（按住 ⌥ 移动并清空暂存架）"))
                                    : roReason
                            )
                            .accessibilityLabel(TroveL10n.t("shelf.a11y.archive", fallback: "将暂存架素材归档到文件夹"))

                            FolderPickerMenu(
                                folders: writableFolders,
                                arrowEdge: .top,
                                isDisabled: folderDisabled
                            ) { f in
                                appState.fileShelfToFolder(folderId: f.id, moveAndClear: true)
                            } label: {
                                Label(TroveL10n.t("shelf.action.move_and_clear", fallback: "移入并清空"), systemImage: "folder.badge.minus")
                                    .font(.caption)
                                    .foregroundStyle(folderDisabled ? Color.secondary.opacity(0.45) : Color.primary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .contentShape(RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous))
                            }
                            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                            .fixedSize()
                            .help(
                                appState.isWritable
                                    ? TroveL10n.t("shelf.action.move_and_clear_help", fallback: "将暂存架全部素材移入目标文件夹并清空暂存架")
                                    : roReason
                            )
                            .accessibilityLabel(TroveL10n.t("shelf.action.move_and_clear", fallback: "移入并清空"))
                        }

                        ShelfActionButton(
                            title: TroveL10n.t("shelf.action.tag", fallback: "打标签"),
                            systemImage: "tag",
                            disabled: ids.isEmpty || !appState.isWritable
                        ) {
                            tagDraft = ""
                            showTagPopover.toggle()
                        }
                        .help(appState.isWritable ? TroveL10n.t("shelf.action.tag_help", fallback: "批量为暂存架素材添加标签") : roReason)
                        .accessibilityLabel(TroveL10n.t("shelf.a11y.tag", fallback: "为暂存架素材批量打标签"))
                        .popover(isPresented: $showTagPopover, arrowEdge: .top) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(TroveL10n.f("shelf.tag.popover_title", fallback: "为暂存架 %d 项添加标签", ids.count))
                                    .font(.caption.weight(.semibold))
                                TroveGlassTextField(
                                    placeholder: TroveL10n.t("shelf.tag.placeholder", fallback: "输入标签（逗号分隔）"),
                                    text: $tagDraft,
                                    leadingIcon: "tag",
                                    font: .caption,
                                    showsClearButton: true,
                                    autoFocusOnAppear: true,
                                    onSubmit: { commitShelfTag(ids: ids) }
                                )
                                TagAutocompleteSuggestionBar(query: tagDraft, allTags: appState.tags) { picked in
                                    var parts = tagDraft.split(whereSeparator: { $0 == "," || $0 == "，" }).map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                                    if !parts.isEmpty && !tagDraft.hasSuffix(",") && !tagDraft.hasSuffix("，") {
                                        parts.removeLast()
                                    }
                                    parts.append(picked)
                                    tagDraft = parts.joined(separator: ", ") + ", "
                                }
                                HStack {
                                    Spacer()
                                    TroveGlassPillButton(
                                        title: TroveL10n.t("common.apply", fallback: "应用"),
                                        style: .accent,
                                        isDisabled: tagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                        compact: true
                                    ) {
                                        commitShelfTag(ids: ids)
                                    }
                                }
                            }
                            .padding(12)
                            .frame(width: 276)
                            .troveGlassPanel(edge: .floating)
                        }

                        ShelfActionButton(
                            title: TroveL10n.t("shelf.action.stack", fallback: "成叠"),
                            systemImage: "square.stack.3d.up",
                            disabled: ids.count < 2 || !appState.isWritable
                        ) {
                            if let stk = appState.extendedMeta.createStack(memberIds: ids) {
                                appState.showToast(TroveL10n.f("shelf.toast.stack_created", fallback: "已由暂存架创建叠放组「%@」", stk.name))
                                appState.recomputeLayoutOnly()
                            } else if !appState.isWritable {
                                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                            }
                        }
                        .help(appState.isWritable ? TroveL10n.t("shelf.action.stack_help", fallback: "将暂存架素材创建为叠放组") : roReason)
                        .accessibilityLabel(TroveL10n.t("menu.create_stack", fallback: "创建叠放组"))

                        ShelfActionButton(
                            title: TroveL10n.t("shelf.action.compare", fallback: "对比"),
                            systemImage: "rectangle.split.2x1",
                            disabled: ids.count < 2
                        ) {
                            appState.startReview(.compare, itemIds: ids, source: .shelf)
                        }
                        .help(ReviewText.t("shelfCompare"))
                        .accessibilityLabel(TroveL10n.termCompare)

                        ShelfActionButton(
                            title: TroveL10n.termSurvey,
                            systemImage: "square.grid.3x2",
                            disabled: ids.count < 2
                        ) {
                            appState.startReview(.survey, itemIds: ids, source: .shelf)
                        }
                        .help(TroveL10n.t("shelf.v095.survey_ordered_help", fallback: "按暂存架顺序进入联系表审片"))
                        .accessibilityLabel(TroveL10n.termSurvey)

                        ShelfActionButton(
                            title: TroveL10n.t("shelf.v095.action.new_moodboard", fallback: "新建情绪板"),
                            systemImage: "rectangle.3.group.bubble.left",
                            disabled: ids.isEmpty || !appState.isWritable
                        ) {
                            appState.createMoodboardFromOrderedItemIds(ids)
                        }
                        .help(appState.isWritable ? TroveL10n.t("shelf.v095.new_moodboard_help", fallback: "按暂存架当前顺序一键新建情绪板") : roReason)
                        .accessibilityLabel(TroveL10n.t("shelf.v095.action.new_moodboard", fallback: "新建情绪板"))

                        ShelfActionButton(
                            title: nil,
                            systemImage: "rectangle.3.group",
                            disabled: ids.isEmpty || !appState.isWritable
                        ) {
                            appState.addItemIdsToMoodboard(ids, boardId: appState.activeMoodboardId)
                        }
                        .help(appState.isWritable ? TroveL10n.t("shelf.action.moodboard_help", fallback: "将暂存架素材加入当前情绪板") : roReason)
                        .accessibilityLabel(TroveL10n.t("shelf.a11y.moodboard", fallback: "加入情绪板"))

                        ShelfActionButton(
                            title: TroveL10n.t("action.export", fallback: "导出"),
                            systemImage: "square.and.arrow.up",
                            disabled: ids.isEmpty || appState.isInPlaceOfflineReadOnly
                        ) {
                            appState.openExportSheet(itemIds: ids)
                        }
                        .help(appState.isInPlaceOfflineReadOnly ? roReason : TroveL10n.f("shelf.action.export_help", fallback: "导出暂存架全部 %d 项素材…", ids.count))
                        .accessibilityLabel(TroveL10n.t("shelf.a11y.export", fallback: "导出暂存架素材"))

                        ShelfActionButton(
                            title: nil,
                            systemImage: "doc.on.clipboard",
                            disabled: ids.isEmpty
                        ) {
                            let indices = ids.compactMap { appState.itemIndex(forItemId: $0) }
                            if !indices.isEmpty {
                                _ = ClipboardService.copySelection(from: appState, itemIndices: indices, showToast: true)
                            }
                        }
                        .help(TroveL10n.t("shelf.action.copy_assets_help", fallback: "复制素材到剪贴板"))
                        .accessibilityLabel(TroveL10n.t("shelf.a11y.copy_assets", fallback: "复制暂存架素材"))

                        ShelfActionButton(
                            title: nil,
                            systemImage: "doc.on.doc",
                            disabled: ids.isEmpty
                        ) {
                            appState.copyFilePaths(forItemIds: ids)
                        }
                        .help(TroveL10n.t("shelf.action.copy_paths_help", fallback: "复制所有文件路径"))
                        .accessibilityLabel(TroveL10n.t("shelf.action.copy_paths_help", fallback: "复制所有文件路径"))
                    }
                    .padding(.vertical, 1)
                }
                .frame(minWidth: 0, maxWidth: .infinity)

                // Pinned Trailing: Clear & Close
                HStack(spacing: 4) {
                    if showResumeAudio {
                        TroveGlassIconButton(systemImage: "play.fill", size: 26, iconSize: 11, isCircular: true) {
                            AmbientAudioEngine.shared.togglePlayPause()
                        }
                        .help(TroveL10n.t("shelf.resume_audio", fallback: "继续试听音频。收起暂存架可显示完整播放器。"))
                        .accessibilityLabel(TroveL10n.t("audio.dock.play", fallback: "播放"))
                    }
                    Rectangle()
                        .fill(TroveGlassTokens.hairlineDivider)
                        .frame(width: 1, height: 14)
                        .padding(.trailing, 2)

                    TroveGlassPillButton(
                        title: TroveL10n.t("shelf.action.clear", fallback: "清空"),
                        style: .subtle,
                        isDisabled: ids.isEmpty,
                        compact: true
                    ) {
                        appState.clearShelf()
                    }
                    .accessibilityLabel(TroveL10n.t("shelf.a11y.clear", fallback: "清空暂存架"))

                    TroveGlassIconButton(
                        systemImage: "xmark",
                        size: 24,
                        iconSize: 10.5,
                        iconWeight: .semibold,
                        isCircular: true
                    ) {
                        appState.showShelf = false
                    }
                    .help(TroveL10n.t("shelf.action.collapse_help", fallback: "收起暂存架 (B)"))
                    .accessibilityLabel(TroveL10n.t("shelf.a11y.collapse", fallback: "收起暂存架"))
                }
                .fixedSize()
            }

            if ids.isEmpty {
                Text(TroveL10n.t("shelf.empty_hint", fallback: "选中素材按 B 或从画布/Finder 直接拖入暂存架，可拖拽排序并整批拖出至 Figma / DaVinci / Logic / Finder。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.vertical, 4)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(Array(ids.enumerated()), id: \.element) { orderIdx, iid in
                            ShelfThumbCell(
                                itemId: iid,
                                orderNumber: orderIdx + 1,
                                totalCount: ids.count,
                                thumbPath: cachedThumbPaths[iid],
                                isDropInsertionBefore: dropTargetShelfItemId == iid && draggingShelfItemId != iid,
                                onRemove: { appState.removeIdFromShelf(iid) },
                                onMoveLeft: { appState.moveShelfItem(id: iid, offset: -1) },
                                onMoveRight: { appState.moveShelfItem(id: iid, offset: 1) },
                                onOpenLightbox: {
                                    if let idx = appState.itemIndex(forItemId: iid) {
                                        appState.openLightbox(itemIdx: idx)
                                    }
                                },
                                onReveal: { appState.revealAndSelectItem(itemId: iid) },
                                onMakeDragProvider: {
                                    draggingShelfItemId = iid
                                    return makeDragProvider(forItemId: iid)
                                }
                            )
                            .equatable()
                            .onDrop(
                                of: [AssetDrop.type, .text, .utf8PlainText, .fileURL],
                                delegate: ShelfReorderDropDelegate(
                                    targetItemId: iid,
                                    draggingItemId: $draggingShelfItemId,
                                    dropTargetItemId: $dropTargetShelfItemId,
                                    onDrop: { providers, source in
                                        handleShelfDrop(providers, reorder: source.map { ($0, iid) })
                                    }
                                )
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(height: 60)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minWidth: 0, maxWidth: .infinity)
        .troveGlassRoundedRect(cornerRadius: TroveGlassTokens.popoverRadius, interactive: true)
        .overlay(
            RoundedRectangle(cornerRadius: TroveGlassTokens.popoverRadius, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? Color.accentColor : TroveGlassTokens.specularBorder,
                    lineWidth: isDropTargeted ? 1.5 : 0.6
                )
                .allowsHitTesting(false)
        )
        .shadow(color: TroveGlassTokens.panelShadow, radius: 14, y: 4)
        .troveMotion(TroveMotion.hover, value: isDropTargeted)
        .onAppear {
            refreshThumbPaths(for: pathCacheKey)
        }
        .troveOnChange(of: pathCacheKey) { _, nextKey in
            refreshThumbPaths(for: nextKey)
        }
        .onDrop(of: [AssetDrop.type, .fileURL, .folder, .utf8PlainText, .text], isTargeted: $isDropTargeted) { providers in
            handleShelfDrop(providers)
        }
    }

    private func refreshThumbPaths(for key: PathCacheKey) {
        guard let lib = appState.libHandle, !key.ids.isEmpty else {
            if !cachedThumbPaths.isEmpty { cachedThumbPaths = [:] }
            cachedPathsLibKey = ""
            return
        }
        let libKey = "\(key.libraryPath)|\(key.libRev)|\(key.vaultStateRevision)"
        let existing = (libKey == cachedPathsLibKey) ? cachedThumbPaths : [:]
        var next: [String: String] = [:]
        next.reserveCapacity(key.ids.count)
        for iid in key.ids {
            guard !appState.isItemHiddenInLockedVault(itemId: iid) else { continue }
            if let hit = existing[iid] {
                next[iid] = hit
                continue
            }
            if let idx = appState.itemIndex(forItemId: iid),
               let p = lib.thumbPath(itemIdx: idx) ?? lib.originalPath(itemIdx: idx),
               !p.isEmpty
            {
                next[iid] = p
            }
        }
        cachedThumbPaths = next
        cachedPathsLibKey = libKey
    }

    private func makeDragProvider(forItemId itemId: String) -> NSItemProvider {
        guard !appState.isItemHiddenInLockedVault(itemId: itemId) else {
            return NSItemProvider()
        }
        let provider: NSItemProvider
        if let idx = appState.itemIndex(forItemId: itemId),
           let path = appState.libHandle?.originalPath(itemIdx: idx) ?? appState.libHandle?.thumbPath(itemIdx: idx),
           !path.isEmpty, !ApplePhotosURI.isApplePhotosPath(path)
        {
            let url = URL(fileURLWithPath: path)
            provider = NSItemProvider(contentsOf: url) ?? NSItemProvider(object: url as NSURL)
        } else {
            provider = NSItemProvider(object: itemId as NSString)
        }
        provider.registerDataRepresentation(forTypeIdentifier: AssetDrop.type.identifier, visibility: .all) { completion in
            completion(itemId.data(using: .utf8), nil)
            return nil
        }
        return provider
    }

    private func handleShelfDrop(_ providers: [NSItemProvider], reorder: (source: String, target: String)? = nil) -> Bool {
        if providers.contains(where: AssetDrop.hasItemID) {
            return AssetDrop.receive(providers, in: appState) { ids in
                // A cancelled shelf drag can leave an old source ID. Check the actual drop.
                if let reorder, ids == [reorder.source] {
                    appState.reorderShelfItem(id: reorder.source, before: reorder.target)
                } else {
                    appState.addIdsToShelf(ids)
                }
            }
        }

        guard let lib = appState.libHandle else { return false }
        let path = appState.libraryPath
        return AssetDrop.receiveFiles(providers, in: appState) { urls in
            Task { @MainActor in
                let resolved = await FloatingMoodboardController.resolveExistingLibraryItemIds(
                    for: urls, libraryPath: path, lib: lib
                )
                guard appState.libHandle === lib, !appState.privacyVault.isPrivacyShieldActive else { return }
                guard AssetDrop.validateResolution(resolved, in: appState) else { return }
                var ids = resolved.matchedIds
                if !resolved.externalURLs.isEmpty {
                    guard appState.guardWritableForLibraryMutation() else { return }
                    let summary: ImportJobSummary
                    if appState.libraryKind == .inPlaceFolder {
                        summary = await appState.importExternalURLsIntoInPlace(
                            resolved.externalURLs, targetFolderId: nil, preserveFolderStructure: false,
                            reason: TroveL10n.t("shelf.drop_import.reason", fallback: "拖入暂存架"),
                            showToastOnComplete: false
                        )
                    } else {
                        summary = await appState.importController.importURLs(
                            resolved.externalURLs, appState: appState, targetFolderId: nil,
                            preserveFolderStructure: false, showToastOnComplete: false
                        )
                    }
                    guard appState.libHandle === lib, !appState.privacyVault.isPrivacyShieldActive else { return }
                    ids.append(contentsOf: summary.importedIds)
                    if let firstErr = summary.errors.first, !firstErr.isEmpty {
                        appState.showToast(firstErr, severity: .warning)
                    } else if summary.skippedDuplicates > 0 {
                        appState.showToast(TroveL10n.f("shelf.drop_import.duplicates_toast", fallback: "已跳过 %d 项重复素材", summary.skippedDuplicates))
                    }
                }
                appState.addIdsToShelf(ids)
            }
        }
    }

    private func commitShelfTag(ids: [String]) {
        let tags = TroveFormat.parseTags(tagDraft)
        guard !tags.isEmpty else { return }
        appState.appendTags(tags, toItemIds: ids)
        tagDraft = ""
        showTagPopover = false
    }
}

private struct ShelfActionButton: View {
    let title: String?
    let systemImage: String
    let disabled: Bool
    let action: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Group {
                if let title {
                    Label(title, systemImage: systemImage)
                        .lineLimit(1)
                } else {
                    Image(systemName: systemImage)
                }
            }
            .font(.caption)
            .foregroundStyle(disabled ? Color.secondary.opacity(0.45) : Color.primary)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                (isHovered && !disabled) ? TroveGlassTokens.rowHoverFill : Color.clear,
                in: RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous))
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .controlSize(.small)
        .disabled(disabled)
        .fixedSize()
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered)
    }
}

private struct ShelfThumbCell: View, Equatable {
    let itemId: String
    let orderNumber: Int
    let totalCount: Int
    let thumbPath: String?
    let isDropInsertionBefore: Bool
    let onRemove: () -> Void
    let onMoveLeft: () -> Void
    let onMoveRight: () -> Void
    let onOpenLightbox: () -> Void
    let onReveal: () -> Void
    let onMakeDragProvider: () -> NSItemProvider

    @ViewState private var isHovered: Bool = false

    static func == (lhs: ShelfThumbCell, rhs: ShelfThumbCell) -> Bool {
        lhs.itemId == rhs.itemId
            && lhs.orderNumber == rhs.orderNumber
            && lhs.totalCount == rhs.totalCount
            && lhs.thumbPath == rhs.thumbPath
            && lhs.isDropInsertionBefore == rhs.isDropInsertionBefore
    }

    var body: some View {
        HStack(spacing: 4) {
            if isDropInsertionBefore {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.accentColor)
                    .frame(width: 3, height: 48)
            }

            ZStack(alignment: .topTrailing) {
                Button(action: onOpenLightbox) {
                    ZStack(alignment: .bottomLeading) {
                        AsyncItemThumbnailView(itemId: itemId, path: thumbPath, maxPixel: 128)
                            .frame(width: 54, height: 54)
                            .clipShape(RoundedRectangle(cornerRadius: TroveGlassTokens.thumbRadius, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: TroveGlassTokens.thumbRadius, style: .continuous)
                                    .strokeBorder(
                                        isHovered ? TroveGlassTokens.specularHoverBorder : TroveGlassTokens.specularBorder,
                                        lineWidth: 0.6
                                    )
                            )

                        if isHovered || totalCount <= 9 {
                            Text("\(orderNumber)")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.black.opacity(0.62), in: Capsule())
                                .padding(3)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("shelf.thumb.view_lightbox", fallback: "查看大图"))

                Button {
                    onRemove()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.white, .black.opacity(0.72))
                }
                .buttonStyle(.plain)
                .offset(x: 4, y: -4)
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
                .help(TroveL10n.t("shelf.thumb.remove", fallback: "移出暂存架"))
                .accessibilityLabel(TroveL10n.t("shelf.thumb.remove", fallback: "移出暂存架"))
            }
            .onHover { isHovered = $0 }
            .troveMotion(TroveMotion.hover, value: isHovered)
            .onDrag {
                onMakeDragProvider()
            }
            .contextMenu {
                Button(TroveL10n.t("shelf.thumb.view_lightbox", fallback: "查看大图")) {
                    onOpenLightbox()
                }
                Button(TroveL10n.t("shelf.thumb.reveal_in_library", fallback: "在图库中定位")) {
                    onReveal()
                }
                if totalCount > 1 {
                    Divider()
                    Button(TroveL10n.t("shelf.v095.thumb.move_left", fallback: "向前移动一位")) {
                        onMoveLeft()
                    }
                    .disabled(orderNumber <= 1)
                    Button(TroveL10n.t("shelf.v095.thumb.move_right", fallback: "向后移动一位")) {
                        onMoveRight()
                    }
                    .disabled(orderNumber >= totalCount)
                }
                Divider()
                Button(TroveL10n.t("shelf.thumb.remove", fallback: "移出暂存架"), role: .destructive) {
                    onRemove()
                }
            }
        }
    }
}

// MARK: - In-Shelf Drag Reorder Delegate (Drop-Shelf 2.0)

private struct ShelfReorderDropDelegate: DropDelegate {
    let targetItemId: String
    @Binding var draggingItemId: String?
    @Binding var dropTargetItemId: String?
    let onDrop: ([NSItemProvider], String?) -> Bool

    func dropEntered(info: DropInfo) {
        if let dragging = draggingItemId, dragging != targetItemId {
            dropTargetItemId = targetItemId
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if let dragging = draggingItemId, dragging != targetItemId {
            dropTargetItemId = targetItemId
            return DropProposal(operation: .move)
        }
        return DropProposal(operation: .copy)
    }

    func dropExited(info: DropInfo) {
        if dropTargetItemId == targetItemId {
            dropTargetItemId = nil
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        defer {
            dropTargetItemId = nil
            draggingItemId = nil
        }
        let providers = info.itemProviders(for: [AssetDrop.type, .fileURL, .folder, .utf8PlainText, .text])
        return onDrop(providers, draggingItemId == targetItemId ? nil : draggingItemId)
    }
}

// MARK: - Native AppKit NSDraggingSource "Drag All N Items" Multi-File Batch Handle (Drop-Shelf 2.0)

private struct ShelfBatchDragHandleView: View {
    let appState: AppState
    let itemIds: [String]
    let isDisabled: Bool

    var body: some View {
        let labelText = TroveL10n.f("shelf.v095.drag_all", fallback: "拖出全部 %d 项", itemIds.count)
        ZStack {
            HStack(spacing: 4.5) {
                Image(systemName: "square.on.square.dashed")
                    .font(.system(size: 10.5, weight: .semibold))
                Text(labelText)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(isDisabled ? Color.secondary.opacity(0.45) : Color.accentColor)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                (isDisabled ? TroveGlassTokens.recessedWellFill : Color.accentColor.opacity(0.14)),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isDisabled ? TroveGlassTokens.specularBorder : Color.accentColor.opacity(0.32),
                        lineWidth: 0.65
                    )
                    .allowsHitTesting(false)
            )
            .allowsHitTesting(false)

            if !isDisabled {
                ShelfBatchDragSourceRepresentable(appState: appState, itemIds: itemIds)
            }
        }
        .fixedSize()
        .help(TroveL10n.t("shelf.v095.drag_all_help", fallback: "按住并整批拖出至 Figma、DaVinci Resolve、Logic Pro、Finder 或情绪板"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(labelText)
    }
}

struct ShelfBatchDragSourceRepresentable: NSViewRepresentable {
    let appState: AppState
    let itemIds: [String]

    final class BatchDragHostView: NSView, NSDraggingSource {
        weak var appState: AppState?
        var itemIds: [String] = []
        private var dragOrigin: NSPoint? = nil
        private var hasLocalFiles = false
        private var batchDrag: AssetBatchDrag?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            true
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            dragOrigin = convert(event.locationInWindow, from: nil)
        }

        override func mouseUp(with event: NSEvent) {
            dragOrigin = nil
        }

        override func mouseDragged(with event: NSEvent) {
            guard let origin = dragOrigin else { return }
            let cur = convert(event.locationInWindow, from: nil)
            guard hypot(cur.x - origin.x, cur.y - origin.y) >= 3.0 else { return }
            dragOrigin = nil

            let items = makeDraggingItems(at: cur)
            guard !items.isEmpty else { return }
            let session = beginDraggingSession(with: items, event: event, source: self)
            session.draggingFormation = .pile
        }

        func makeDraggingItems(at cur: NSPoint) -> [NSDraggingItem] {
            guard let st = appState, let lib = st.libHandle, !st.privacyVault.isPrivacyShieldActive else { return [] }
            let indices = st.itemIndexMap(for: lib)
            batchDrag = nil
            if itemIds.count > AssetBatchDrag.individualLimit {
                let ordered = itemIds.compactMap { indices[$0] }
                guard ordered.count == itemIds.count else {
                    AssetDrop.reportIncomplete(in: st)
                    return []
                }
                guard let batch = AssetBatchDrag(indices: ordered, in: st) else { return [] }
                batchDrag = batch
                return [batch.draggingItem(at: cur)]
            }
            let fallbackIcon = NSWorkspace.shared.icon(for: .image)
            var extIconCache: [String: NSImage] = [:]
            var draggingItems: [NSDraggingItem] = []
            draggingItems.reserveCapacity(itemIds.count)
            let maxPreviewStack = 5
            let baseFrame = NSRect(x: cur.x - 24, y: cur.y - 24, width: 48, height: 48)
            var localFileCount = 0

            for iid in itemIds {
                guard let idx = indices[iid], !st.isItemHiddenInLockedVault(itemIdx: idx) else {
                    AssetDrop.reportIncomplete(in: st)
                    return []
                }

                let rawOrig = lib.originalPath(itemIdx: idx)
                let rawThumb = lib.thumbPath(itemIdx: idx)
                let resolvedPath: String? = {
                    if let p = rawOrig, !p.isEmpty, !ApplePhotosURI.isApplePhotosPath(p), FileManager.default.fileExists(atPath: p) {
                        return p
                    }
                    if let p = rawThumb, !p.isEmpty, !ApplePhotosURI.isApplePhotosPath(p), FileManager.default.fileExists(atPath: p) {
                        return p
                    }
                    return nil
                }()

                // Filing inside Trove only needs the ID, even for cloud-only or virtual items.
                let pbItem = NSPasteboardItem()
                pbItem.setString(iid, forType: TroveDragPasteboardType.itemId)
                let url = resolvedPath.map { URL(fileURLWithPath: $0) }
                if let url {
                    pbItem.setString(url.absoluteString, forType: .fileURL)
                    localFileCount += 1
                }

                let dItem = NSDraggingItem(pasteboardWriter: pbItem)
                let stackIdx = draggingItems.count
                if stackIdx < maxPreviewStack {
                    var preview = AsyncThumbnailCache.shared.cachedImage(itemId: iid, path: rawThumb ?? resolvedPath, maxPixel: 128)
                        ?? AsyncThumbnailCache.shared.cachedImage(itemId: iid, path: rawThumb ?? resolvedPath, maxPixel: 256)
                    if preview == nil {
                        let ext = url?.pathExtension.lowercased() ?? ""
                        if !ext.isEmpty {
                            if let cached = extIconCache[ext] {
                                preview = cached
                            } else {
                                let icon = UTType(filenameExtension: ext).map { NSWorkspace.shared.icon(for: $0) } ?? fallbackIcon
                                extIconCache[ext] = icon
                                preview = icon
                            }
                        } else {
                            preview = fallbackIcon
                        }
                    }
                    let frame = NSRect(
                        x: cur.x - 26 + CGFloat(stackIdx * 4),
                        y: cur.y - 26 + CGFloat(stackIdx * 4),
                        width: 52,
                        height: 52
                    )
                    dItem.setDraggingFrame(frame, contents: preview)
                } else {
                    dItem.setDraggingFrame(baseFrame, contents: nil)
                }
                draggingItems.append(dItem)
            }

            hasLocalFiles = localFileCount > 0
            if !hasLocalFiles && !draggingItems.isEmpty {
                st.showToast(
                    TroveL10n.t("shelf.v095.drag_all_no_local", fallback: "这些素材没有可用的本地文件，仅可在 Trove 内拖放。"),
                    severity: .info
                )
            } else if localFileCount < draggingItems.count {
                st.showToast(
                    TroveL10n.f("shelf.v095.drag_all_partial", fallback: "全部 %d 项均可在 Trove 内拖放，其中 %d 项有本地文件可拖到其他应用。", draggingItems.count, localFileCount),
                    severity: .info
                )
            }
            return draggingItems
        }

        func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
            batchDrag?.moved(to: screenPoint, from: self, session: session, state: appState)
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            batchDrag = nil
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            switch context {
            case .outsideApplication:
                return batchDrag != nil || hasLocalFiles ? .copy : []
            case .withinApplication:
                return [.copy, .generic, .move]
            @unknown default:
                return [.copy]
            }
        }
    }

    func makeNSView(context: Context) -> BatchDragHostView {
        let v = BatchDragHostView(frame: .zero)
        v.appState = appState
        v.itemIds = itemIds
        return v
    }

    func updateNSView(_ nsView: BatchDragHostView, context: Context) {
        nsView.appState = appState
        nsView.itemIds = itemIds
    }
}
