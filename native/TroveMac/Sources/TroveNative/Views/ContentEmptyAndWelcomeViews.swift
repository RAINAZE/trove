import AppKit
import SwiftUI
import UniformTypeIdentifiers

private struct WelcomeAdaptiveCardsScope<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    @ViewState private var isCompact: Bool = false

    var body: some View {
        content(isCompact)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: Bool.self) { proxy in
                proxy.size.width > 10 && proxy.size.width < 620.0
            } action: { nextCompact in
                if isCompact != nextCompact {
                    isCompact = nextCompact
                }
            }
    }
}

struct NormalSearchEmptyStateView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var vision: VisionIntelligence
    @ObservedObject var fontLens: FontLensState
    @ObservedObject var videoLens: VideoLensState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var cloudSync: CloudSyncStore
    @ViewState private var isDropTargeted: Bool = false

    init(
        appState: AppState,
        vision: VisionIntelligence,
        fontLens: FontLensState,
        videoLens: VideoLensState
    ) {
        self.appState = appState
        self.vision = vision
        self.fontLens = fontLens
        self.videoLens = videoLens
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
    }

    private var isPersonScope: Bool {
        if case .person = appState.scope { return true }
        return false
    }

    private var activeFolderIdForDrop: String? {
        if case .folder(let fid) = appState.scope { return fid }
        return nil
    }

    private var isReadOnlyPhysicalInPlaceFolder: Bool {
        guard appState.libraryKind == .inPlaceFolder, let fid = activeFolderIdForDrop else { return false }
        return appState.flatFolders.first(where: { $0.id == fid })?.isPhysicalFS == true
    }

    private var acceptsCanvasFileDrop: Bool {
        switch appState.scope {
        case .folder, .inbox, .all:
            return true
        default:
            return false
        }
    }

    private func emptyScopeDescriptor(hasActiveSearchOrFilter: Bool) -> (title: String, symbol: String, description: String) {
        if hasActiveSearchOrFilter {
            return (
                TroveL10n.t("empty.search.title", fallback: "没有匹配的素材"),
                "magnifyingglass",
                TroveL10n.t("empty.search.desc", fallback: "尝试调整搜索关键词或清除当前筛选条件。")
            )
        }
        switch appState.scope {
        case .folder:
            if isReadOnlyPhysicalInPlaceFolder {
                return (
                    TroveL10n.t("empty.folder.title", fallback: "此文件夹为空"),
                    "folder",
                    TroveL10n.t("empty.folder.desc_physical", fallback: "该物理磁盘目录目前没有可索引素材；拖入文件可导入原位工作区，或在 Finder 添加文件后扫描对账。")
                )
            }
            return (
                TroveL10n.t("empty.folder.title", fallback: "此文件夹为空"),
                "folder",
                appState.isWritable
                    ? TroveL10n.t("empty.folder.desc_drop", fallback: "将文件或文件夹拖放至此即可直接导入，或把其他视图的素材拖到侧边栏归类。")
                    : appState.readOnlyReasonMessage
            )
        case .trash:
            return (
                appState.isInPlaceLibrary
                    ? TroveL10n.t("empty.trash.inplace_title", fallback: "暂无已隐藏素材")
                    : TroveL10n.t("empty.trash.title", fallback: "废纸篓为空"),
                appState.trashScopeSymbol,
                appState.isInPlaceLibrary
                    ? TroveL10n.t("empty.trash.inplace_desc", fallback: "从索引隐藏的原位素材会集中显示在此处，随时可一键还原。")
                    : TroveL10n.t("empty.trash.desc", fallback: "移入废纸篓的素材会暂存于此，清空前均可还原。")
            )
        case .inbox:
            return (
                TroveL10n.t("empty.inbox.title", fallback: "收件箱已清空"),
                "tray",
                TroveL10n.t("empty.inbox.desc", fallback: "所有素材均已完成归类、审片或评分；拖入新文件可快速入库。")
            )
        case .triagePick:
            return (
                TroveL10n.t("empty.pick.title", fallback: "暂无精选素材"),
                "checkmark.circle",
                TroveL10n.t("empty.pick.desc", fallback: "在图库或灯箱中按 P，或将素材拖到侧边栏「精选」即可标记。")
            )
        case .triageReject:
            return (
                TroveL10n.t("empty.reject.title", fallback: "暂无淘汰素材"),
                "xmark.circle",
                TroveL10n.t("empty.reject.desc", fallback: "在图库或灯箱中按 X，或将素材拖到侧边栏「淘汰」即可标记。")
            )
        case .unfiled:
            return (
                TroveL10n.t("empty.unfiled.title", fallback: "暂无未分类素材"),
                "tray",
                TroveL10n.t("empty.unfiled.desc", fallback: "当前资源库中的所有素材均已归入至少一个文件夹。")
            )
        case .untagged:
            return (
                TroveL10n.t("empty.untagged.title", fallback: "暂无无标签素材"),
                "tag.slash",
                TroveL10n.t("empty.untagged.desc", fallback: "当前资源库中的所有素材均已打上标签。")
            )
        case .stacks:
            return (
                TroveL10n.t("empty.stacks.title", fallback: "暂无叠放组"),
                "square.stack.3d.up",
                TroveL10n.t("empty.stacks.desc", fallback: "在图库选中多张关联素材并按 ⌘G 即可创建叠放组。")
            )
        case .cloudOnly:
            return (
                TroveL10n.t("empty.cloud_only.title", fallback: "暂无仅云端占位素材"),
                "icloud.and.arrow.down",
                TroveL10n.t("empty.cloud_only.desc", fallback: "当前资源库中的素材原文件均已在本地可用。")
            )
        case .missing:
            return (
                TroveL10n.t("empty.missing.title", fallback: "暂无缺失文件"),
                "checkmark.shield",
                TroveL10n.t("empty.missing.desc", fallback: "所有已索引素材的磁盘路径均完整有效。")
            )
        case .tag(let tagName):
            return (
                TroveL10n.f("empty.tag.title_fmt", fallback: "标签 #%@ 下暂无素材", tagName),
                "number",
                TroveL10n.t("empty.tag.desc", fallback: "将素材拖到侧边栏对应标签上即可快速批量打标。")
            )
        case .smartFolder:
            return (
                TroveL10n.t("empty.smart_folder.title", fallback: "暂无符合条件的素材"),
                "sparkles.rectangle.stack",
                TroveL10n.t("empty.smart_folder.desc", fallback: "右键侧边栏智能文件夹可调整筛选规则。")
            )
        default:
            return (
                TroveL10n.t("empty.scope.title", fallback: "当前视图暂无素材"),
                "photo.on.rectangle.angled",
                TroveL10n.t("empty.scope.desc", fallback: "可切换其他分类，或导入新素材到当前资源库。")
            )
        }
    }

    private func handleCanvasFileDrop(providers: [NSItemProvider]) -> Bool {
        guard acceptsCanvasFileDrop else { return false }
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return false }
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return false
        }
        let targetFolderId: String? = isReadOnlyPhysicalInPlaceFolder ? nil : activeFolderIdForDrop
        return AssetDrop.receiveFiles(providers, in: appState) { urls in
            appState.importExternalURLs(urls, targetFolderId: targetFolderId, preserveFolderStructure: true)
        }
    }

    private var clearSearchButton: some View {
        Button(TroveL10n.t("empty.search.clear_btn", fallback: "清除搜索与筛选")) {
            appState.recoverEmptySearch(.all)
        }
    }

    private var removeExclusionsButton: some View {
        Button(TroveL10n.t("search.recover.exclusions", fallback: "移除排除条件")) {
            appState.recoverEmptySearch(.exclusions)
        }
    }

    var body: some View {
        let trimmedSearch = appState.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasFilters = appState.activeFilterChipCount > 0
        let hasActiveSearchOrFilter = !trimmedSearch.isEmpty || hasFilters
        let desc = emptyScopeDescriptor(hasActiveSearchOrFilter: hasActiveSearchOrFilter)
        let showDropHighlight = isDropTargeted && acceptsCanvasFileDrop && appState.isWritable

        TroveEmptyStateView {
            Label(desc.title, systemImage: desc.symbol)
        } description: {
            VStack(spacing: 10) {
                Text(desc.description)
                if hasActiveSearchOrFilter {
                    MUSZeroResultRelaxationView(appState: appState, searchDSL: searchDSL)
                }
            }
        } actions: {
            FlowLayout(spacing: 8, lineSpacing: 8) {
                if hasActiveSearchOrFilter {
                    if hasFilters && !trimmedSearch.isEmpty {
                        Button(TroveL10n.t("search.recover.filters", fallback: "保留搜索词，清除筛选")) {
                            appState.recoverEmptySearch(.filters)
                        }.buttonStyle(.borderedProminent)
                    } else {
                        clearSearchButton.buttonStyle(.borderedProminent)
                    }
                    if isPersonScope {
                        Button(TroveL10n.t("people.action.all_people", fallback: "返回全部人物")) {
                            appState.navigateToPeopleOverview()
                        }
                        .buttonStyle(.bordered)
                    }
                } else if isPersonScope {
                    Button(TroveL10n.t("people.action.all_people", fallback: "返回全部人物")) {
                        appState.navigateToPeopleOverview()
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    if acceptsCanvasFileDrop && appState.isWritable {
                        Button {
                            appState.importFilesPanel()
                        } label: {
                            Label(TroveL10n.t("empty.folder.import_btn", fallback: "导入文件…"), systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    if appState.scope != .all {
                        if acceptsCanvasFileDrop && appState.isWritable {
                            Button(TroveL10n.t("empty.search.back_all_assets", fallback: "返回全部素材")) {
                                appState.setScope(.all)
                            }
                            .buttonStyle(.bordered)
                        } else {
                            Button(TroveL10n.t("empty.search.back_all_assets", fallback: "返回全部素材")) {
                                appState.setScope(.all)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }

                if hasActiveSearchOrFilter && (!trimmedSearch.isEmpty || appState.filters.hasAnyExclusion || appState.hasActiveSemanticExclusion) {
                    Menu(TroveL10n.t("search.recover.more", fallback: "更多选项")) {
                        if appState.filters.hasAnyExclusion || appState.hasActiveSemanticExclusion {
                            removeExclusionsButton
                        }
                        if hasFilters && !trimmedSearch.isEmpty { clearSearchButton }
                        if !trimmedSearch.isEmpty {
                            if appState.extendedMeta.ocrCache.isEmpty {
                                if vision.isIndexingOCR {
                                    Button(TroveL10n.t("empty.search.pause_ocr", fallback: "暂停图内文字扫描")) {
                                        vision.cancelOCR()
                                    }
                                } else {
                                    Button(TroveL10n.t("empty.search.run_ocr", fallback: "扫描图内文字 (OCR)")) {
                                        vision.runOCR(appState: appState, allLibrary: true)
                                    }
                                }
                            }
                            Button(TroveL10n.t("empty.search.try_semantic", fallback: "尝试语义搜图")) {
                                appState.triggerSemanticSearch(query: trimmedSearch)
                            }
                        }
                    }
                    .fixedSize()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if showDropHighlight {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.75), style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.accentColor.opacity(0.06))
                    )
                    .padding(18)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL, .folder], isTargeted: $isDropTargeted) { providers in
            handleCanvasFileDrop(providers: providers)
        }
    }
}

struct SemanticEmptyStateView: View {
    let appState: AppState
    @ObservedObject var aiModels: AIModelManager
    @ObservedObject var semanticEngine: SemanticSearchEngine
    @ObservedObject private var searchDSL: SearchDSLStore

    init(
        appState: AppState,
        aiModels: AIModelManager,
        semanticEngine: SemanticSearchEngine
    ) {
        self.appState = appState
        self.aiModels = aiModels
        self.semanticEngine = semanticEngine
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
    }

    var body: some View {
        let download = aiModels.downloadProgress
        let suggested = AIModelManager.spec(for: AIModelManager.recommendedSemanticId)!

        TroveEmptyStateView {
            if !aiModels.isSemanticReady {
                Label(
                    download.isActive
                        ? TroveL10n.t("empty.semantic.installing_title", fallback: "正在安装语义搜图模型")
                        : TroveL10n.t("empty.semantic.no_model_title", fallback: "尚未安装语义搜图模型"),
                    systemImage: download.isActive ? "arrow.down.circle" : "sparkle.magnifyingglass"
                )
            } else if semanticEngine.indexedCount == 0 {
                Label(
                    semanticEngine.isBuilding
                        ? TroveL10n.t("empty.semantic.indexing_title", fallback: "正在建立语义索引")
                        : TroveL10n.t("empty.semantic.no_index_title", fallback: "尚未建立语义索引"),
                    systemImage: "sparkle.magnifyingglass"
                )
            } else {
                Label(TroveL10n.t("empty.semantic.no_results_title", fallback: "未找到相关素材"), systemImage: "sparkle.magnifyingglass")
            }
        } description: {
            if !aiModels.isSemanticReady {
                if download.isActive {
                    VStack(spacing: 8) {
                        Text(download.friendlyPhaseTitle)
                        if download.totalBytes > 0 && !download.isOptimizingStage {
                            ProgressView(value: download.fraction)
                                .progressViewStyle(.linear)
                                .controlSize(.small)
                                .frame(width: 220)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .controlSize(.small)
                                .frame(width: 220)
                        }
                        HStack(spacing: 8) {
                            if download.totalBytes > 0 && !download.isOptimizingStage {
                                Text("\(Int((download.fraction * 100).rounded()))%")
                                    .monospacedDigit()
                            }
                            if let queueText = download.queueStatusText {
                                Text(TroveL10n.f("empty.semantic.queue_fmt", fallback: "队列 %@", queueText))
                                    .monospacedDigit()
                            }
                            if download.speedMBps > 0.05 && !download.isOptimizingStage {
                                Text(String(format: "%.1f MB/s", download.speedMBps))
                                    .monospacedDigit()
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                } else {
                    Text(TroveL10n.t("empty.semantic.no_model_desc", fallback: "安装本地语义模型后，即可通过画面描述快速查找素材。"))
                }
            } else if semanticEngine.indexedCount == 0 {
                if semanticEngine.isBuilding {
                    let total = max(semanticEngine.totalCandidates, semanticEngine.buildProcessed)
                    VStack(spacing: 8) {
                        Text(TroveL10n.t("empty.semantic.indexing_desc", fallback: "正在本地分析资源库画面特征，可随时暂停并保留断点。"))
                        ProgressView(value: semanticEngine.buildProgress)
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                            .frame(width: 220)
                        if total > 0 {
                            Text("\(semanticEngine.buildProcessed) / \(total)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text(TroveL10n.t("empty.semantic.no_index_desc", fallback: "为当前资源库建立本地语义索引后，即可按画面内容与风格搜索。"))
                }
            } else {
                Text(TroveL10n.t("empty.semantic.no_results_desc", fallback: "尝试换一种描述方式、放宽匹配范围，或清除排除词。"))
            }
        } actions: {
            FlowLayout(spacing: 8, lineSpacing: 8) {
                if !aiModels.isSemanticReady {
                    if download.isActive {
                        Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                            aiModels.cancelDownload()
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button(TroveL10n.t("empty.semantic.choose_model", fallback: "选择模型…")) {
                            appState.openAIStudio(tab: .models)
                        }
                        .buttonStyle(.borderedProminent)

                        Button(TroveL10n.f("models.quick_download", fallback: "下载 %@（约 %lld MB）", suggested.displayName, suggested.approxSizeMB)) {
                            aiModels.startInstall(packId: suggested.id)
                        }
                        .buttonStyle(.bordered)
                    }
                } else if semanticEngine.indexedCount == 0 {
                    if semanticEngine.isBuilding {
                        Button(TroveL10n.t("common.pause", fallback: "暂停")) {
                            semanticEngine.cancelBuild()
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button(TroveL10n.t("empty.semantic.start_index", fallback: "开始建立索引")) {
                            semanticEngine.buildIndex(
                                appState: appState,
                                packId: aiModels.activeSemanticPackId
                            )
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else if searchDSL.semanticSensitivity != .broad {
                    Button(TroveL10n.t("empty.semantic.broaden", fallback: "放宽匹配范围")) {
                        searchDSL.semanticSensitivity = .broad
                        appState.runSemanticSearch()
                    }
                    .buttonStyle(.borderedProminent)
                }
                if appState.hasActiveSemanticExclusion || appState.filters.hasAnyExclusion {
                    Button(TroveL10n.t("search.recover.exclusions", fallback: "移除排除条件")) {
                        appState.recoverEmptySearch(.exclusions)
                    }.buttonStyle(.bordered)
                }
                Button(TroveL10n.t("banner.semantic.exit", fallback: "退出语义搜索")) {
                    appState.exitSemanticSearch()
                }
                .buttonStyle(.bordered)
            }
        }
    }
}

// MARK: - Empty Library Onboarding View (aliveCount == 0)

struct EmptyLibraryOnboardingView: View {
    @ObservedObject var appState: AppState
    var onDropEagleLibrary: ((URL) -> Void)? = nil
    @ViewState private var isDropTargeted: Bool = false

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 10) {
                Image(systemName: isDropTargeted ? "tray.and.arrow.down.fill" : "photo.badge.plus")
                    .font(.system(size: 46))
                    .foregroundStyle(isDropTargeted ? Color.accentColor : Color.secondary)
                    .symbolRenderingMode(.hierarchical)

                Text(
                    isDropTargeted
                        ? TroveL10n.t("empty.lib.drop_release", fallback: "松开以导入文件或文件夹")
                        : (appState.isInPlaceLibrary
                            ? TroveL10n.t("empty.lib.inplace_title", fallback: "原位目录暂无可索引素材")
                            : TroveL10n.t("empty.lib.managed_title", fallback: "资源库还是空的"))
                )
                    .font(.title2.weight(.semibold))

                Text(
                    appState.isInPlaceLibrary
                        ? TroveL10n.t("empty.lib.inplace_desc", fallback: "向本地原位目录添加图片、视频或设计文件后会自动实时对账，也可手动触发扫描或粘贴剪贴板素材。")
                        : TroveL10n.t("empty.lib.managed_desc", fallback: "将图片、视频或整个文件夹拖入此处，也可直接粘贴剪贴板或配置浏览器扩展自动采集。")
                )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }

            HStack(spacing: 10) {
                if appState.isInPlaceLibrary {
                    Button {
                        appState.triggerInPlaceRescan()
                    } label: {
                        Label(
                            appState.isReconcilingInPlace
                                ? TroveL10n.t("toolbar.menu.reconciling", fallback: "正在扫描对账…")
                                : TroveL10n.t("toolbar.menu.reconcile_now", fallback: "立即扫描对账"),
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(appState.isReconcilingInPlace)
                } else {
                    Button {
                        appState.importFilesPanel()
                    } label: {
                        Label(TroveL10n.t("menu.import_files", fallback: "导入文件或文件夹…"), systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!appState.isWritable)
                }

                Button {
                    appState.triggerPasteFromClipboard()
                } label: {
                    Label(TroveL10n.t("empty.lib.paste", fallback: "粘贴剪贴板"), systemImage: "doc.on.clipboard")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(!appState.isWritable)

                Button {
                    appState.openSettings(tab: .ingest)
                } label: {
                    Label(TroveL10n.t("empty.lib.setup_capture", fallback: "配置采集…"), systemImage: "antenna.radiowaves.left.and.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            Text(TroveL10n.t("empty.lib.footer_hint", fallback: "支持保留文件夹层级 · ⌘V 粘贴截图/Figma/链接 · 拖拽目录直接入库"))
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? Color.accentColor : Color.clear,
                    style: StrokeStyle(lineWidth: 2.5, dash: [8, 5])
                )
                .padding(18)
        )
        .troveMotion(.easeOut(duration: 0.14), value: isDropTargeted)
        .onDrop(of: [.fileURL, .folder], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        AssetDrop.receiveFiles(providers, in: appState) { urls in
            if urls.count == 1, let kind = AppState.detectLibraryKind(urls[0].path) {
                switch kind {
                case .troveManaged, .inPlaceFolder:
                    appState.openLibrary(path: urls[0].path)
                case .eagleLegacy:
                    if let onDropEagleLibrary {
                        onDropEagleLibrary(urls[0].standardizedFileURL)
                    } else {
                        appState.openLibrary(path: urls[0].path)
                    }
                }
            } else {
                appState.importExternalURLs(urls)
            }
        }
    }
}

// MARK: - Extracted Day-0 Welcome Stage (Creator-First Copy, 4 Clear Entries & Built-In 24-Item Demo)

struct ContentWelcomeView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var cloudSync: CloudSyncStore
    @Binding var isWelcomeDropTargeted: Bool
    let onHandleDrop: ([NSItemProvider]) -> Bool

    @ViewState private var isOpeningDemoLibrary: Bool = false

    init(
        appState: AppState,
        isWelcomeDropTargeted: Binding<Bool>,
        onHandleDrop: @escaping ([NSItemProvider]) -> Bool
    ) {
        self.appState = appState
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._isWelcomeDropTargeted = isWelcomeDropTargeted
        self.onHandleDrop = onHandleDrop
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Spacer(minLength: 4)

                if appState.isSafeModeActive {
                    HStack(spacing: 12) {
                        Image(systemName: "shield.lefthalf.filled")
                            .foregroundStyle(.orange)
                        Text(TroveL10n.t("app.safe_mode.banner", fallback: "安全模式已启用 — 已跳过自动打开异常库并暂停后台索引"))
                            .font(.callout.weight(.medium))
                        Button(TroveL10n.t("recovery.open_capsule_btn", fallback: "恢复工具…")) {
                            LaunchSentinel.shared.presentRecoveryCapsule(
                                libraryPath: appState.resolveInitialLibraryPath(cliPath: nil)
                            )
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button(TroveL10n.t("app.safe_mode.exit", fallback: "正常打开资源库")) {
                            LaunchSentinel.shared.clearRecoveryAndSentinel()
                            appState.isSafeModeActive = false
                            appState.ingestManager.shouldAutoStartHTTP = true
                            appState.ingestManager.startIfNeeded()
                            if let lib = appState.resolveInitialLibraryPath(cliPath: nil) {
                                appState.openLibrary(path: lib)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .troveGlassCapsule(interactive: true, tint: Color.orange.opacity(0.14))
                }

                VStack(spacing: 6) {
                    if let appIcon = NSApp.applicationIconImage {
                        Image(nsImage: appIcon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 48, height: 48)
                            .shadow(color: .black.opacity(0.16), radius: 6, y: 2)
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: "photo.stack.fill")
                            .font(.system(size: 38))
                            .foregroundStyle(Color(red: 0.08, green: 0.62, blue: 0.45))
                            .symbolRenderingMode(.hierarchical)
                            .accessibilityHidden(true)
                    }

                    Text("Trove")
                        .font(.title.weight(.bold))

                    Text(TroveL10n.t("day0.hero.tagline_v1", fallback: "你的全部视觉灵感，在此瞬息可达。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                WelcomeAdaptiveCardsScope { stackWelcomeCards in
                    let gridColumns: [GridItem] = stackWelcomeCards
                        ? [GridItem(.flexible())]
                        : [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

                    LazyVGrid(columns: gridColumns, spacing: 10) {
                        welcomeOptionCard(
                            icon: "plus.rectangle.on.folder.fill",
                            iconTint: .accentColor,
                            badgeText: TroveL10n.t("day0.v1.managed.badge", fallback: "版本保护"),
                            badgeStyle: .accent,
                            title: TroveL10n.t("day0.v1.managed.title", fallback: "新建灵感素材库"),
                            description: TroveL10n.t("day0.v1.managed.desc", fallback: "单包便携存放，在外部软件修改作品时自动留存历史版本。"),
                            ctaTitle: TroveL10n.t("day0.v1.managed.cta", fallback: "新建素材库…"),
                            isPrimary: true
                        ) {
                            appState.openSetupWizard(.create)
                        }

                        welcomeOptionCard(
                            icon: "folder.badge.gearshape",
                            iconTint: .teal,
                            badgeText: TroveL10n.t("day0.v1.folder.badge", fallback: "不改原文件"),
                            badgeStyle: .active,
                            title: TroveL10n.t("day0.v1.folder.title", fallback: "直连现有文件夹"),
                            description: TroveL10n.t("day0.v1.folder.desc", fallback: "不移动素材，不在原目录写入隐藏文件，删除默认仅在索引隐藏。"),
                            ctaTitle: TroveL10n.t("day0.v1.folder.cta", fallback: "选择文件夹…"),
                            isPrimary: false
                        ) {
                            appState.openSetupWizard(.mountInPlace)
                        }

                        welcomeOptionCard(
                            icon: "arrow.triangle.2.circlepath",
                            iconTint: .orange,
                            badgeText: TroveL10n.t("day0.v1.eagle.badge", fallback: "原库无改动"),
                            badgeStyle: .active,
                            title: TroveL10n.t("day0.v1.eagle.title", fallback: "从 Eagle 无损迁入"),
                            description: TroveL10n.t("day0.v1.eagle.desc", fallback: "同盘迁入不占额外空间，完整保留原有文件夹、标签与情绪板。"),
                            ctaTitle: TroveL10n.t("day0.v1.eagle.cta", fallback: "从 Eagle 迁入…"),
                            isPrimary: false
                        ) {
                            appState.openSetupWizard(.migrate(preselectedSource: nil))
                        }

                        welcomeOptionCard(
                            icon: "photo.on.rectangle.angled",
                            iconTint: .pink,
                            badgeText: TroveL10n.t("day0.v1.photos.badge", fallback: "零拷贝同步"),
                            badgeStyle: .neutral,
                            title: TroveL10n.t("day0.v1.photos.title", fallback: "接入 Apple 照片"),
                            description: TroveL10n.t("day0.v1.photos.desc", fallback: "直接浏览系统照片与相簿，不重复占用本地储存空间。"),
                            ctaTitle: TroveL10n.t("day0.v1.photos.cta", fallback: "接入照片图库…"),
                            isPrimary: false
                        ) {
                            appState.openSetupWizard(.mountApplePhotos)
                        }
                    }
                    .frame(maxWidth: stackWelcomeCards ? 420 : 680)
                }

                // Quiet zero-commitment demo entry & secondary actions
                VStack(spacing: 8) {
                    Button {
                        guard !isOpeningDemoLibrary else { return }
                        isOpeningDemoLibrary = true
                        DemoLibraryGenerator.openBuiltInDemoLibrary(in: appState) { _ in
                            isOpeningDemoLibrary = false
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if isOpeningDemoLibrary {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: "sparkles.rectangle.stack")
                                    .font(.callout)
                                    .foregroundStyle(Color.accentColor)
                            }
                            Text(
                                isOpeningDemoLibrary
                                    ? TroveL10n.t("day0.demo.preparing", fallback: "正在准备 24 项多模态演示库…")
                                    : TroveL10n.t("day0.demo.cta", fallback: "先逛逛内置演示库")
                            )
                            .font(.callout.weight(.medium))
                            Text(TroveL10n.t("day0.demo.meta", fallback: "24 项多模态 · 3 秒开启"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.6)
                                .allowsHitTesting(false)
                        )
                        .contentShape(Capsule())
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle())
                    .disabled(isOpeningDemoLibrary)
                    .help(TroveL10n.t("day0.demo.help", fallback: "无需导入个人文件，立即体验摄影、视频、音频、3D、色板、情绪板与视觉轨迹"))

                    HStack(spacing: 16) {
                        Button {
                            appState.openLibraryPanel()
                        } label: {
                            Label(TroveL10n.t("day0.open_existing", fallback: "打开已有资源库…"), systemImage: "folder.badge.plus")
                                .font(.callout)
                        }
                        .buttonStyle(.link)

                        Button {
                            FirstRunOnboardingController.shared.present()
                        } label: {
                            Label(TroveL10n.t("day0.quick_guide", fallback: "快速上手指南…"), systemImage: "book.pages")
                                .font(.callout)
                        }
                        .buttonStyle(.link)
                    }

                    Text(TroveL10n.t("day0.v1.drop_hint", fallback: "也可以直接将本地文件夹或素材库拖入此窗口"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                let recentCanonPaths = Set(appState.recentLibraries.map {
                    URL(fileURLWithPath: $0.path).standardizedFileURL.resolvingSymlinksInPath().path
                })
                let uniqueCloudLibraries = appState.discoveredICloudLibraries.filter { cloudURL in
                    let canon = cloudURL.standardizedFileURL.resolvingSymlinksInPath().path
                    return !recentCanonPaths.contains(canon)
                }

                if !uniqueCloudLibraries.isEmpty {
                    let hasNonICloud = uniqueCloudLibraries.contains {
                        appState.cloudProvider.detectProvider(for: $0).kind != .iCloudDrive
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        AISectionHeader(
                            hasNonICloud
                                ? TroveL10n.t("day0.cloud.header", fallback: "云盘中的资源库")
                                : TroveL10n.t("day0.icloud.header", fallback: "iCloud Drive 中的资源库"),
                            subtitle: TroveL10n.t("day0.icloud.subtitle", fallback: "自动发现 · 跨 Mac 云同步")
                        ) {
                            if !hasNonICloud {
                                AIStatusBadge("iCloud Drive", style: .accent)
                            }
                        }

                        VStack(spacing: 6) {
                            ForEach(uniqueCloudLibraries.prefix(4), id: \.path) { cloudURL in
                                let displayName = cloudURL.deletingPathExtension().lastPathComponent
                                let detectedKind = AppState.detectLibraryKind(cloudURL.path) ?? .troveManaged
                                let detectedCloud = appState.cloudProvider.detectProvider(for: cloudURL)
                                Button {
                                    appState.openLibrary(path: cloudURL.path)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: detectedCloud.kind == .iCloudDrive ? "icloud.fill" : detectedCloud.kind.sfSymbol)
                                            .font(.callout)
                                            .foregroundStyle(Color.accentColor)
                                            .frame(width: 18)

                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text(displayName)
                                                    .font(.subheadline.weight(.medium))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                LibraryKindBadge(kind: detectedKind, compact: true)
                                                if hasNonICloud && detectedCloud.kind.isFileProvider {
                                                    AIStatusBadge(detectedCloud.displayName, style: .accent)
                                                }
                                            }
                                            Text(cloudURL.path)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }

                                        Spacer(minLength: 8)

                                        Text(TroveL10n.t("day0.action.open", fallback: "打开"))
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .troveGlassCard(cornerRadius: TroveGlassTokens.cardRadius)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                            }
                        }
                    }
                    .frame(maxWidth: 560)
                }

                if !appState.recentLibraries.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        AISectionHeader(TroveL10n.t("day0.recent.header", fallback: "最近打开的资源库")) {
                            if appState.recentLibraries.count > 5 {
                                Button {
                                    appState.openLibraryManager()
                                } label: {
                                    Text(TroveL10n.f("libmgr.day0.view_all", fallback: "管理全部 (%d)…", appState.recentLibraries.count))
                                        .font(.caption.weight(.medium).monospacedDigit())
                                        .foregroundStyle(Color.accentColor)
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        VStack(spacing: 6) {
                            ForEach(appState.recentLibraries.prefix(5)) { rec in
                                let kind = rec.resolvedKind
                                let detectedCloud = rec.isApplePhotos
                                    ? (kind: CloudStorageProviderKind.iCloudPhotos, displayName: "iCloud Photos", capabilities: CloudProviderCapabilities.iCloudPhotosDefaults)
                                    : appState.cloudProvider.detectProvider(for: URL(fileURLWithPath: rec.path))
                                HStack(spacing: 8) {
                                    Button {
                                        appState.openLibrary(path: rec.path)
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: rec.isApplePhotos ? "photo.on.rectangle.angled" : kind.sfSymbol)
                                                .font(.callout)
                                                .foregroundStyle(rec.isApplePhotos ? Color.pink : (kind == .eagleLegacy ? Color.orange : (kind == .inPlaceFolder ? Color.teal : Color.accentColor)))
                                                .frame(width: 18)

                                            VStack(alignment: .leading, spacing: 2) {
                                                HStack(spacing: 6) {
                                                    Text(rec.name)
                                                        .font(.subheadline.weight(.medium))
                                                        .foregroundStyle(.primary)
                                                        .lineLimit(1)
                                                    LibraryKindBadge(kind: kind, isApplePhotos: rec.isApplePhotos, compact: true)
                                                    if detectedCloud.kind == .iCloudDrive {
                                                        Image(systemName: "icloud.fill")
                                                            .font(.caption2)
                                                            .foregroundStyle(Color.accentColor)
                                                            .help(TroveL10n.t("day0.recent.in_icloud", fallback: "位于 iCloud Drive"))
                                                    } else if detectedCloud.kind.isFileProvider {
                                                        Image(systemName: detectedCloud.kind.sfSymbol)
                                                            .font(.caption2)
                                                            .foregroundStyle(Color.accentColor)
                                                            .help(TroveL10n.f("day0.recent.in_provider", fallback: "位于 %@", detectedCloud.displayName))
                                                    }
                                                }
                                                Text(rec.isApplePhotos ? TroveL10n.t("libmgr.path.apple_photos", fallback: "系统照片图库") : rec.path)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                            }

                                            Spacer(minLength: 8)

                                            Text(TroveL10n.f("day0.item_count_fmt", fallback: "%@ 项", TroveFormat.count(rec.itemCount)))
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))

                                    if kind == .eagleLegacy {
                                        TroveGlassPillButton(title: TroveL10n.t("day0.recent.migrate", fallback: "迁入"), style: .subtle, compact: true) {
                                            appState.openSetupWizard(.migrate(preselectedSource: rec.path))
                                        }
                                        .help(TroveL10n.t("day0.recent.migrate_help_v1", fallback: "无损迁入为 Trove 灵感素材库，不改动原库"))
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .troveGlassCard(cornerRadius: TroveGlassTokens.cardRadius)
                            }
                        }
                    }
                    .frame(maxWidth: 560)
                }

                Spacer(minLength: 8)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 500)
        }
        .troveSoftTopScrollEdge()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    isWelcomeDropTargeted ? Color.accentColor : Color.clear,
                    style: StrokeStyle(lineWidth: 2.5, dash: [8, 5])
                )
                .padding(14)
        )
        .troveMotion(TroveMotion.hover, value: isWelcomeDropTargeted, enabled: appState.displayOptions.enableAnimations)
        .onDrop(of: [.fileURL, .folder], isTargeted: $isWelcomeDropTargeted) { providers in
            onHandleDrop(providers)
        }
        .onAppear {
            appState.refreshDiscoveredICloudLibraries()
        }
    }

    private func welcomeOptionCard(
        icon: String,
        iconTint: Color,
        badgeText: String,
        badgeStyle: AIStatusBadge.Style,
        title: String,
        description: String,
        ctaTitle: String,
        isPrimary: Bool,
        action: @escaping () -> Void
    ) -> some View {
        WelcomeOptionCardButton(
            icon: icon,
            iconTint: iconTint,
            badgeText: badgeText,
            badgeStyle: badgeStyle,
            title: title,
            description: description,
            ctaTitle: ctaTitle,
            isPrimary: isPrimary,
            enableAnimations: appState.displayOptions.enableAnimations,
            action: action
        )
    }
}

private struct WelcomeOptionCardButton: View {
    let icon: String
    let iconTint: Color
    let badgeText: String
    let badgeStyle: AIStatusBadge.Style
    let title: String
    let description: String
    let ctaTitle: String
    let isPrimary: Bool
    let enableAnimations: Bool
    let action: () -> Void
    @ViewState private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center) {
                    Image(systemName: icon)
                        .font(.headline.weight(.medium))
                        .foregroundStyle(iconTint)
                        .symbolRenderingMode(.hierarchical)
                        .accessibilityHidden(true)
                    Spacer(minLength: 4)
                    AIStatusBadge(badgeText, style: badgeStyle)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: 28, alignment: .topLeading)
                }

                Spacer(minLength: 2)

                HStack(spacing: 4) {
                    Text(ctaTitle)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Image(systemName: "arrow.right")
                        .font(.caption2.weight(.semibold))
                        .opacity(isHovered ? 1.0 : 0.72)
                }
                .foregroundStyle(isPrimary ? Color.white : Color.primary)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background(
                    isPrimary
                        ? Color.accentColor.opacity(isHovered ? 0.96 : 0.88)
                        : (isHovered ? TroveGlassTokens.rowHoverFill : TroveGlassTokens.recessedWellFill),
                    in: Capsule()
                )
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 126, alignment: .topLeading)
            .troveGlassCard(
                cornerRadius: TroveGlassTokens.popoverRadius - 2,
                borderTint: isHovered
                    ? Color.accentColor.opacity(isPrimary ? 0.60 : 0.36)
                    : (isPrimary ? Color.accentColor.opacity(0.32) : nil)
            )
            .contentShape(RoundedRectangle(cornerRadius: TroveGlassTokens.popoverRadius - 2, style: .continuous))
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: true))
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: enableAnimations)
        .accessibilityLabel("\(title)，\(ctaTitle)")
    }
}
