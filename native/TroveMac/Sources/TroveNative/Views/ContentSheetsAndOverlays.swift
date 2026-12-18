import AppKit
import SwiftUI

struct InspectorHostingWrapper<Content: View>: View {
    @ObservedObject var inspector: InspectorState
    let appState: AppState
    @ViewBuilder let content: () -> Content
    @ViewState private var legacyInspectorWidth: CGFloat = TroveGlassTokens.inspectorIdealWidth
    @ViewState private var dragStartWidth: CGFloat? = nil

    private var effectiveInspectorPresented: Binding<Bool> {
        Binding(
            get: { appState.libHandle != nil && inspector.isPresented },
            set: { next in
                if appState.libHandle != nil {
                    inspector.isPresented = next
                }
            }
        )
    }

    var body: some View {
        Group {
            if #available(macOS 14.0, *) {
                content()
                    .inspector(isPresented: effectiveInspectorPresented) {
                        InspectorView(appState: appState, inspector: inspector)
                    }
            } else {
                legacyInspectorLayout
            }
        }
        .troveOnChange(of: inspector.isPresented) { _, presented in
            if presented && appState.libHandle != nil {
                appState.ensureInspectorPreviewLoadedIfNeeded()
            }
        }
    }

    private var legacyInspectorLayout: some View {
        HStack(spacing: 0) {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if appState.libHandle != nil && inspector.isPresented {
                ZStack {
                    Divider()
                    Color.clear
                        .frame(width: 7)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            if hovering {
                                NSCursor.resizeLeftRight.push()
                            } else {
                                NSCursor.pop()
                            }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                .onChanged { val in
                                    if dragStartWidth == nil {
                                        dragStartWidth = legacyInspectorWidth
                                    }
                                    let base = dragStartWidth ?? legacyInspectorWidth
                                    legacyInspectorWidth = min(
                                        TroveGlassTokens.inspectorMaxWidth,
                                        max(TroveGlassTokens.inspectorMinWidth, base - val.translation.width)
                                    )
                                }
                                .onEnded { _ in
                                    dragStartWidth = nil
                                }
                        )
                }
                .frame(width: 7)
                InspectorView(appState: appState, inspector: inspector)
                    .frame(width: legacyInspectorWidth)
            }
        }
    }
}

struct SelectionAwareAudioStripHost: View {
    let appState: AppState
    @ObservedObject var selectionState: SelectionState
    let topContentInset: CGFloat
    let floatingTopExtra: CGFloat
    let floatingBottomExtra: CGFloat
    let layoutRevision: UInt64

    var body: some View {
        AudioWaveformStripRepresentable(
            appState: appState,
            topContentInset: topContentInset,
            floatingTopExtra: floatingTopExtra,
            floatingBottomExtra: floatingBottomExtra,
            layoutRevision: layoutRevision,
            selection: selectionState.selectedItemIndices
        )
    }
}

struct SelectionAwareListTableHost: View {
    let appState: AppState
    @ObservedObject var selectionState: SelectionState
    let topContentInset: CGFloat
    let floatingTopExtra: CGFloat
    let floatingBottomExtra: CGFloat
    let layoutRevision: UInt64

    var body: some View {
        NativeListTableRepresentable(
            appState: appState,
            topContentInset: topContentInset,
            floatingTopExtra: floatingTopExtra,
            floatingBottomExtra: floatingBottomExtra,
            layoutRevision: layoutRevision,
            selection: selectionState.selectedItemIndices
        )
    }
}

struct SelectionAwareMetalWallHost: View {
    let appState: AppState
    @ObservedObject var selectionState: SelectionState
    let topContentInset: CGFloat
    let floatingTopExtra: CGFloat
    let floatingBottomExtra: CGFloat
    let layoutRevision: UInt64
    let displayOptions: CanvasDisplayOptions
    let appearanceMode: AppearanceMode
    let collapsedGroupKeys: Set<String>

    var body: some View {
        MetalWallRepresentable(
            appState: appState,
            topContentInset: topContentInset,
            floatingTopExtra: floatingTopExtra,
            floatingBottomExtra: floatingBottomExtra,
            layoutRevision: layoutRevision,
            selection: selectionState.selectedItemIndices,
            primarySelectedIndex: selectionState.primarySelectedIndex,
            displayOptions: displayOptions,
            appearanceMode: appearanceMode,
            collapsedGroupKeys: collapsedGroupKeys
        )
    }
}

/// Isolated width reader mounted inside `.overlay` so live sidebar/inspector resize animations
/// never invalidate `ContentView`, `SidebarView`, `InspectorView`, or `MetalWallRepresentable`.
/// Measures `Color.clear` (zero feedback loop, passes hits through) and quantizes downward so
/// overlays never overestimate width or clip.
struct OverlayWidthScope<Content: View>: View {
    let alignment: Alignment
    let horizontalInset: CGFloat
    var quantizeStep: CGFloat = 16.0
    @ViewBuilder let content: (CGFloat) -> Content
    @ViewState private var quantizedWidth: CGFloat = 800.0

    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .onGeometryChange(for: CGFloat.self) { proxy in
                let w = proxy.size.width
                guard w > 10 else { return 800.0 }
                return floor(w / quantizeStep) * quantizeStep
            } action: { nextW in
                if quantizedWidth != nextW {
                    quantizedWidth = nextW
                }
            }
            .overlay(alignment: alignment) {
                content(max(320.0, quantizedWidth - horizontalInset))
            }
    }
}

struct ToastQueueOverlayHost: View {
    let appState: AppState
    @ObservedObject var toastHud: ToastHudStore
    let enableAnimations: Bool
    let toastBottomPadding: CGFloat

    var body: some View {
        if !toastHud.toastQueue.isEmpty {
            OverlayWidthScope(alignment: .bottomTrailing, horizontalInset: 36.0, quantizeStep: 32.0) { availW in
                InteractiveToastQueueView(
                    appState: appState,
                    toastHud: toastHud,
                    enableAnimations: enableAnimations,
                    maxWidth: min(520.0, max(240.0, availW))
                )
                .padding(.horizontal, 18)
                .padding(.bottom, toastBottomPadding)
            }
        }
    }
}

struct QuickPaletteOverlaysHost: View {
    let appState: AppState
    @ObservedObject var sheetRouter: SheetRouterStore
    let animOn: Bool
    let reduceMotion: Bool

    var body: some View {
        ZStack {
            if sheetRouter.showQuickJump {
                QuickJumpOverlay(appState: appState)
                    .id(sheetRouter.quickJumpGeneration)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    .zIndex(64)
            }

            if sheetRouter.showShortcutCheatSheet {
                ShortcutCheatSheetOverlay(appState: appState)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    .zIndex(66)
            }
        }
        .troveAnimation(
            TroveMotion.panelReveal,
            value: sheetRouter.showQuickJump || sheetRouter.showShortcutCheatSheet,
            enabled: animOn,
            reduceMotion: reduceMotion
        )
    }
}

struct ContentSheetsModifier: ViewModifier {
    @ObservedObject var appState: AppState
    @ObservedObject var sheetRouter: SheetRouterStore
    @Binding var pendingDroppedEagleURL: URL?
    @Binding var showSaveSmartFolderSheet: Bool
    @Binding var smartFolderDraftName: String
    @Binding var showAgentProposalsSheet: Bool

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $sheetRouter.showNewFolderSheet) {
                TextInputSheet(
                    title: appState.isInPlaceLibrary
                        ? (sheetRouter.newFolderParentId == nil
                            ? TroveL10n.t("sheet.new_vcol.title", fallback: "新建虚拟合集")
                            : TroveL10n.t("sheet.new_subvcol.title", fallback: "新建子合集"))
                        : (sheetRouter.newFolderParentId == nil
                            ? TroveL10n.t("sheet.new_folder.title", fallback: "新建文件夹")
                            : TroveL10n.t("sheet.new_subfolder.title", fallback: "新建子文件夹")),
                    placeholder: appState.isInPlaceLibrary
                        ? TroveL10n.t("sheet.new_vcol.placeholder", fallback: "输入虚拟合集名称…")
                        : TroveL10n.t("sheet.new_folder.placeholder", fallback: "输入文件夹名称…"),
                    confirmTitle: TroveL10n.t("common.create", fallback: "创建"),
                    width: 320,
                    text: $sheetRouter.newFolderNameDraft,
                    onCancel: { sheetRouter.showNewFolderSheet = false },
                    onConfirm: { appState.commitCreateFolder() }
                )
            }
            .sheet(
                isPresented: Binding(
                    get: { sheetRouter.renameTargetItemIdx != nil },
                    set: {
                        if !$0 {
                            sheetRouter.renameTargetItemIdx = nil
                            sheetRouter.renameItemAlsoRenameDiskFile = false
                        }
                    }
                )
            ) {
                if appState.isInPlaceLibrary {
                    InPlaceRenameItemSheet(
                        text: $sheetRouter.renameItemDraft,
                        alsoRenameDiskFile: $sheetRouter.renameItemAlsoRenameDiskFile,
                        onCancel: {
                            sheetRouter.renameTargetItemIdx = nil
                            sheetRouter.renameItemAlsoRenameDiskFile = false
                        },
                        onConfirm: {
                            appState.commitRenameItem(
                                newName: sheetRouter.renameItemDraft,
                                renameDiskFile: sheetRouter.renameItemAlsoRenameDiskFile
                            )
                        }
                    )
                } else {
                    TextInputSheet(
                        title: TroveL10n.t("sheet.rename_item.title", fallback: "重命名条目"),
                        placeholder: TroveL10n.t("sheet.rename_item.placeholder", fallback: "输入新名称…"),
                        confirmTitle: TroveL10n.t("common.save", fallback: "保存"),
                        width: 340,
                        text: $sheetRouter.renameItemDraft,
                        onCancel: { sheetRouter.renameTargetItemIdx = nil },
                        onConfirm: { appState.commitRenameItem(newName: sheetRouter.renameItemDraft) }
                    )
                }
            }
            .sheet(
                isPresented: Binding(
                    get: { !sheetRouter.pendingInPlaceDeleteItems.isEmpty },
                    set: { if !$0 { appState.cancelPendingInPlaceDelete() } }
                )
            ) {
                InPlaceDeleteConfirmSheet(appState: appState)
            }
            .sheet(item: $sheetRouter.pendingInPlaceIngestDestination) { req in
                InPlaceIngestDestinationSheet(appState: appState, request: req)
            }
            .sheet(
                isPresented: Binding(
                    get: { sheetRouter.renameFolderId != nil },
                    set: { if !$0 { sheetRouter.renameFolderId = nil } }
                )
            ) {
                TextInputSheet(
                    title: TroveL10n.t("sheet.rename_folder.title", fallback: "重命名文件夹"),
                    placeholder: TroveL10n.t("sheet.new_folder.placeholder", fallback: "输入文件夹名称…"),
                    confirmTitle: TroveL10n.t("common.save", fallback: "保存"),
                    width: 320,
                    text: $sheetRouter.renameFolderDraft,
                    onCancel: { sheetRouter.renameFolderId = nil },
                    onConfirm: { appState.commitRenameFolder() }
                )
            }
            .sheet(isPresented: $sheetRouter.showTagOntologySheet) { TagOntologySheet(appState: appState) }
            .sheet(isPresented: $sheetRouter.showSmartRulesSheet) { SmartRulesSheet(appState: appState) }
            .sheet(isPresented: $sheetRouter.showAIStudioSheet) { AIStudioSheet(appState: appState) }
            .sheet(item: $sheetRouter.showSetupWizard) { mode in
                LibrarySetupWizardSheet(appState: appState, initialMode: mode)
            }
            .sheet(isPresented: $sheetRouter.showApplePhotosImportSheet) {
                ApplePhotosImportSheet(appState: appState)
            }
            .sheet(item: $sheetRouter.activeBatchSheet) { route in
                switch route {
                case .duplicates: DuplicatesSheet(appState: appState)
                case .export(let itemIds): ExportSheet(appState: appState, explicitItemIds: itemIds)
                case .tagManager: TagManagerSheet(appState: appState)
                case .batchRename: BatchRenameSheet(appState: appState)
                case .smartFolderEditor(let editingId): SmartFolderEditorSheet(appState: appState, editingId: editingId)
                case .maintenance: LibraryMaintenanceSheet(appState: appState)
                case .syncConflict: SyncConflictResolveSheet(appState: appState)
                case .cloudMove: ICloudMoveLibrarySheet(appState: appState)
                }
            }
            .alert(
                TroveL10n.t("wall.drop_eagle.title", fallback: "检测到 Eagle 资源库"),
                isPresented: Binding(
                    get: { pendingDroppedEagleURL != nil },
                    set: { if !$0 { pendingDroppedEagleURL = nil } }
                ),
                presenting: pendingDroppedEagleURL
            ) { droppedURL in
                Button(TroveL10n.t("day0.drop_eagle.migrate_rec", fallback: "一键迁移为原生库（推荐）")) {
                    pendingDroppedEagleURL = nil
                    appState.openSetupWizard(.migrate(preselectedSource: droppedURL.path))
                }
                Button(TroveL10n.t("wall.drop_eagle.compat_open", fallback: "兼容模式直接打开")) {
                    pendingDroppedEagleURL = nil
                    appState.openLibrary(path: droppedURL.path)
                }
                Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                    pendingDroppedEagleURL = nil
                }
            } message: { droppedURL in
                Text(TroveL10n.f("wall.drop_eagle.body", fallback: "「%@」是一个 Eagle 资源库。推荐无损迁移为原生 Trove 素材库（保留原库不动），也可以兼容模式直接打开。", droppedURL.lastPathComponent))
            }
            .sheet(isPresented: $showSaveSmartFolderSheet) {
                SaveQuerySheet(appState: appState)
            }
            .sheet(item: $sheetRouter.showCreateVirtualSheetKind) { kind in
                CreateVirtualAssetSheet(appState: appState, kind: kind)
            }
            .sheet(item: $sheetRouter.contactPeekTarget) { target in
                VideoContactPeekSheet(
                    itemId: target.itemId,
                    title: target.title,
                    filePath: target.filePath,
                    fallbackDuration: target.duration,
                    fallbackWidth: target.width,
                    fallbackHeight: target.height,
                    onSelectTimestamp: { seconds in
                        let idx = UInt32(max(0, target.itemIdx))
                        let iid = target.itemId
                        sheetRouter.contactPeekTarget = nil
                        appState.openLightbox(itemIdx: idx)
                        let info: [String: Any] = ["itemId": iid, "seconds": seconds]
                        NotificationCenter.default.post(name: .troveLightboxSeekVideo, object: nil, userInfo: info)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            NotificationCenter.default.post(name: .troveLightboxSeekVideo, object: nil, userInfo: info)
                        }
                    },
                    onDownloadCloudFile: appState.supportsCloudHydration ? {
                        let iid = target.itemId
                        Task { @MainActor in
                            _ = await appState.hydrateItems(ids: [iid])
                        }
                    } : nil
                )
            }
            .sheet(isPresented: $showAgentProposalsSheet) {
                AgentProposalDiffSheet(appState: appState)
            }
    }
}

// MARK: - Non-Blocking Top Floating Import Progress Glass Pill

struct ImportProgressGlassPill: View {
    @ObservedObject var importController: ImportPipelineController
    var maxWidth: CGFloat = 560

    var body: some View {
        if let p = importController.progress, p.isActive {
            HStack(spacing: 10) {
                if p.totalFiles > 0 && p.phase == .importing {
                    ProgressView(value: min(1.0, max(0.0, p.fraction)))
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                        .frame(width: 72)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(primaryTitle(for: p))
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .lineLimit(1)
                    if !p.currentFileName.isEmpty {
                        Text(p.currentFileName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 180, alignment: .leading)
                    }
                }
                .layoutPriority(-1)

                TroveGlassPillButton(
                    title: p.isCancelling
                        ? TroveL10n.t("banner.import.cancelling", fallback: "正在取消…")
                        : TroveL10n.t("common.cancel", fallback: "取消"),
                    style: .subtle,
                    isDisabled: p.isCancelling,
                    compact: true
                ) {
                    importController.cancelCurrentImport()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: max(220.0, maxWidth))
            .troveGlassCapsule(interactive: true)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    private func primaryTitle(for p: ImportJobProgress) -> String {
        if p.isCancelling {
            return TroveL10n.t("banner.import.cancelling_title", fallback: "正在取消导入…")
        }
        switch p.phase {
        case .scanning:
            return p.totalFiles > 0
                ? TroveL10n.f("banner.import.scanning_found", fallback: "正在扫描导入目录（已发现 %d 项）…", p.totalFiles)
                : TroveL10n.t("banner.import.scanning", fallback: "正在扫描导入目录…")
        case .importing:
            if p.totalFiles > 0 {
                return TroveL10n.f("banner.import.progress", fallback: "正在导入 %d / %d", p.processedFiles, p.totalFiles)
            }
            return TroveL10n.f("banner.import.count", fallback: "正在导入 %d 项…", p.importedCount)
        case .finalizing:
            return TroveL10n.t("banner.import.finalizing", fallback: "正在更新索引…")
        default:
            return TroveL10n.t("banner.import.processing", fallback: "正在处理导入…")
        }
    }
}

// MARK: - Interactive Toast Queue (Clickable Undo / View CTAs, Hover Pause, Multi-Toast Folding)

private struct InteractiveToastQueueView: View {
    let appState: AppState
    @ObservedObject var toastHud: ToastHudStore
    let enableAnimations: Bool
    var maxWidth: CGFloat = 520

    var body: some View {
        let queue = toastHud.toastQueue
        if let latest = queue.last {
            HStack(spacing: 8) {
                Image(systemName: iconName(for: latest.severity))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(iconColor(for: latest.severity))

                Text(latest.message)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(-1)

                if queue.count > 1 {
                    Text("+\(queue.count - 1)")
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(TroveGlassTokens.inputWellFill, in: Capsule())
                        .accessibilityLabel(TroveL10n.f("toast.queue_more_a11y", fallback: "队列中还有 %d 条通知", queue.count - 1))
                }

                if latest.showsUndo, let onUndo = latest.onUndo {
                    TroveGlassPillButton(
                        title: TroveL10n.t("action.undo_shortcut", fallback: "撤销 (⌘Z)"),
                        style: .accent,
                        compact: true
                    ) {
                        appState.dismissToast(id: latest.id)
                        onUndo()
                    }
                    .accessibilityLabel(TroveL10n.t("toast.undo_a11y", fallback: "撤销刚刚的操作"))
                }

                if let viewTitle = latest.viewActionTitle, let onView = latest.onView {
                    TroveGlassPillButton(title: viewTitle, style: .subtle, compact: true) {
                        appState.dismissToast(id: latest.id)
                        onView()
                    }
                }

                TroveGlassIconButton(
                    systemImage: "xmark",
                    size: 18,
                    iconSize: 9.5,
                    iconWeight: .semibold,
                    isCircular: true
                ) {
                    appState.dismissToast(id: latest.id)
                }
                .accessibilityLabel(TroveL10n.t("toast.dismiss_a11y", fallback: "关闭提示"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .troveGlassCapsule(interactive: true, tint: tintColor(for: latest.severity))
            .frame(maxWidth: min(500.0, max(240.0, maxWidth)), alignment: .trailing)
            .shadow(color: TroveGlassTokens.panelShadow, radius: 12, y: 3)
            .onHover { hovering in
                appState.setToastHoverPaused(hovering)
            }
            .transition(enableAnimations ? .opacity.combined(with: .move(edge: .bottom)) : .identity)
            .troveMotion(TroveMotion.panelReveal, value: latest.id, enabled: enableAnimations)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(TroveL10n.f("toast.banner_a11y", fallback: "通知：%@", latest.message))
        }
    }

    private func iconName(for sev: ToastSeverity) -> String {
        switch sev {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private func iconColor(for sev: ToastSeverity) -> Color {
        switch sev {
        case .info: return .accentColor
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }

    private func tintColor(for sev: ToastSeverity) -> Color? {
        switch sev {
        case .warning: return Color.orange.opacity(0.10)
        case .error: return Color.red.opacity(0.14)
        default: return nil
        }
    }
}

// MARK: - In-Place Safe Rename Item Sheet (Alias-First, Optional Disk Rename)

private struct InPlaceRenameItemSheet: View {
    @Binding var text: String
    @Binding var alsoRenameDiskFile: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void

    private var canSubmit: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text(TroveL10n.t("sheet.rename_item.title", fallback: "重命名条目"))
                    .font(.headline)
                Spacer()
                LibraryKindBadge(kind: .inPlaceFolder, compact: true)
            }

            TroveGlassTextField(
                placeholder: TroveL10n.t("sheet.rename_item.placeholder", fallback: "输入新名称…"),
                text: $text,
                font: .callout,
                showsClearButton: true,
                autoFocusOnAppear: true,
                onSubmit: {
                    if canSubmit {
                        onConfirm()
                    }
                }
            )

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.caption)
                        .foregroundStyle(.teal)
                        .padding(.top, 1)
                    Text(TroveL10n.t("inplace.rename.alias_note", fallback: "默认仅改 Trove 标题，不动磁盘文件名（防止破坏外部工程相对路径引用）。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Toggle(isOn: $alsoRenameDiskFile) {
                    Text(TroveL10n.t("inplace.rename.also_disk", fallback: "同时重命名磁盘文件（默认关）"))
                        .font(.callout)
                }
                .toggleStyle(.checkbox)

                if alsoRenameDiskFile {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                        Text(TroveL10n.t("inplace.rename.disk_warning", fallback: "将同步原子修改磁盘上的原始文件名，请确认没有 Figma / AE / Blender / 代码路径依赖旧文件名。"))
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .troveGlassCard(
                cornerRadius: TroveGlassTokens.controlRadius,
                borderTint: alsoRenameDiskFile ? Color.orange.opacity(0.36) : nil
            )

            HStack {
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消"), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(
                    alsoRenameDiskFile
                        ? TroveL10n.t("inplace.rename.confirm_disk", fallback: "保存并重命名磁盘文件")
                        : TroveL10n.t("inplace.rename.confirm_alias", fallback: "仅保存标题"),
                    action: onConfirm
                )
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}
