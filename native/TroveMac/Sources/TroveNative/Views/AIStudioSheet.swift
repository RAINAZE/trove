import AppKit
import SwiftUI

// MARK: - Main Sheet ("智能中心")

struct AIStudioSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var sheetRouter: SheetRouterStore
    @ObservedObject private var models: AIModelManager
    @Environment(\.dismiss) private var dismiss
    @ViewState private var activeCopilotWorkflow: VLMWorkflowKind? = nil

    init(appState: AppState) {
        self.appState = appState
        self._sheetRouter = ObservedObject(wrappedValue: appState.sheetRouter)
        self._models = ObservedObject(wrappedValue: appState.aiModels)
    }

    var body: some View {
        Group {
            if let wf = activeCopilotWorkflow {
                VLMWorkflowSheet(
                    appState: appState,
                    initialWorkflow: wf,
                    onBack: { activeCopilotWorkflow = nil }
                )
            } else {
                VStack(spacing: 0) {
                    headerBar
                    Divider()

                    Group {
                        switch appState.aiStudioTab {
                        case .overview:
                            AIStudioOverviewTab(
                                appState: appState,
                                onOpenCopilot: { wf in activeCopilotWorkflow = wf }
                            ) {
                                dismiss()
                            }
                        case .models:
                            AIStudioModelsTab(appState: appState)
                        case .settings:
                            AIStudioSettingsTab(appState: appState)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .troveMotion(.easeOut(duration: 0.16), value: appState.aiStudioTab)
                }
            }
        }
        .frame(width: 700, height: 600)
        .onAppear {
            models.refreshStatus()
            SmartCullingEngine.shared.ensureLoaded(for: appState.libraryPath)
            LocalVLMHub.shared.ensureLoaded(for: appState.libraryPath)
        }
        .troveOnChange(of: appState.libraryPath) { _, nextPath in
            SmartCullingEngine.shared.ensureLoaded(for: nextPath)
            LocalVLMHub.shared.ensureLoaded(for: nextPath)
        }
    }

    private var headerBar: some View {
        HStack {
            Text(TroveL10n.t("aistudio.title", fallback: "智能中心"))
                .font(.headline)
            Spacer(minLength: 8)
            Picker(TroveL10n.t("aistudio.section_picker", fallback: "模块"), selection: $appState.aiStudioTab) {
                ForEach(AppState.AIStudioTab.allCases) { tab in
                    Text(tab.label).tag(tab)
                }
            }
            .labelsHidden()
            .troveTabPicker()
            .fixedSize()
            .accessibilityLabel(TroveL10n.t("aistudio.tabs_a11y", fallback: "切换智能中心标签页"))
            Spacer(minLength: 8)
            Button(TroveL10n.t("common.done", fallback: "完成")) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(TroveL10n.t("aistudio.close_a11y", fallback: "关闭智能中心"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}

// MARK: - Tab 1: Overview ("概览")

private struct AIStudioOverviewTab: View {
    @ObservedObject var appState: AppState
    let onOpenCopilot: (VLMWorkflowKind) -> Void
    let onDismiss: () -> Void

    @ObservedObject private var models: AIModelManager
    @ObservedObject private var semantic: SemanticSearchEngine
    @ObservedObject private var face: FaceRecognitionEngine
    @ObservedObject private var vision: VisionIntelligence
    @ObservedObject private var culling: SmartCullingEngine
    @ObservedObject private var vlm: LocalVLMHub
    @ObservedObject private var bgQueue: BackgroundAIQueue
    @ObservedObject private var transcription: MediaTranscriptionManager
    @ObservedObject private var selectionState: SelectionState

    @ViewState private var isReconcilingAIGC: Bool = false

    init(appState: AppState, onOpenCopilot: @escaping (VLMWorkflowKind) -> Void, onDismiss: @escaping () -> Void) {
        self.appState = appState
        self.onOpenCopilot = onOpenCopilot
        self.onDismiss = onDismiss
        self._models = ObservedObject(wrappedValue: appState.aiModels)
        self._semantic = ObservedObject(wrappedValue: appState.semanticEngine)
        self._face = ObservedObject(wrappedValue: appState.faceEngine)
        self._vision = ObservedObject(wrappedValue: appState.vision)
        self._culling = ObservedObject(wrappedValue: SmartCullingEngine.shared)
        self._vlm = ObservedObject(wrappedValue: LocalVLMHub.shared)
        self._bgQueue = ObservedObject(wrappedValue: appState.backgroundAIQueue)
        self._transcription = ObservedObject(wrappedValue: MediaTranscriptionManager.shared)
        self._selectionState = ObservedObject(wrappedValue: appState.selectionState)
    }

    private enum PrimaryCTA {
        case coldStartInstall
        case semanticStartAnalysis
        case faceStartScan
        case none
    }

    private var hasActiveBanner: Bool {
        AIActivityBanner.hasContent(
            models: models,
            semantic: semantic,
            face: face,
            vision: vision,
            culling: culling,
            vlm: vlm
        )
    }

    private var primaryCTA: PrimaryCTA {
        if hasActiveBanner || appState.libHandle == nil {
            return .none
        }
        if !models.missingRecommendedPackIds.isEmpty {
            return .coldStartInstall
        }
        if models.isSemanticReady && semantic.indexedCount == 0 && !semantic.isBuilding {
            return .semanticStartAnalysis
        }
        if models.isFaceReady && face.scannedItemsCount == 0 && face.totalFaces == 0 && !face.isScanning {
            return .faceStartScan
        }
        return .none
    }

    private var isSemanticMismatch: Bool {
        semantic.isModelMismatch(activePackId: models.activeSemanticPackId)
    }

    private var isFaceMismatch: Bool {
        face.isModelMismatch(activePackId: models.activeFacePackId)
    }

    private var missingRecommendedDescription: String {
        let missing = models.missingRecommendedPackIds
        if missing.count >= models.recommendedPackIds.count {
            return TroveL10n.t(
                "aistudio.cold.desc_all",
                fallback: "一键安装语义搜图与人物识别推荐模型，全部在本机 Mac 上离线运行。"
            )
        }
        let names = missing
            .compactMap { AIModelManager.spec(for: $0)?.displayName }
            .joined(separator: TroveL10n.t("aistudio.list_sep", fallback: "、"))
        return TroveL10n.f("aistudio.cold.desc_missing", fallback: "还缺少「%@」，安装完成后即可完全离线使用。", names)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                contextualTopSection

                VStack(alignment: .leading, spacing: 8) {
                    AISectionHeader(TroveL10n.t("aistudio.sec.search", fallback: "搜索增强"))
                    AISurfaceCard(padded: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            semanticOverviewRow
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                            AISurfaceDivider()
                            ocrOverviewRow
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                            AISurfaceDivider()
                            transcriptionAndLineageRow
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    AISectionHeader(TroveL10n.t("aistudio.sec.culling_vlm", fallback: "智能审片与多模态理解"))
                    AISurfaceCard(padded: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            smartCullingOverviewRow
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                            AISurfaceDivider()
                            localVLMOverviewRow
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    AISectionHeader(TroveL10n.t("aistudio.sec.people", fallback: "人物相册"))
                    AISurfaceCard {
                        faceOverviewRow
                    }
                }

                silentQueueStatusCard

                privacyFootnote
            }
            .padding(20)
        }
        .troveSoftTopScrollEdge()
    }

    // MARK: - Top Contextual Area (Mutually Exclusive)

    @ViewBuilder
    private var contextualTopSection: some View {
        if hasActiveBanner {
            AIActivityBanner(appState: appState, style: .standard)
        } else if appState.libHandle == nil {
            AISurfaceCard {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "folder.badge.questionmark")
                        .font(.system(size: 16, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(TroveL10n.t("aistudio.no_lib.title", fallback: "当前未打开资源库"))
                            .font(.callout.weight(.medium))
                        Text(TroveL10n.t(
                            "aistudio.no_lib.desc",
                            fallback: "打开资源库后可建立本地索引；你也可以先在「本地模型」中预装模型。"
                        ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    Button(TroveL10n.t("menu.open_library", fallback: "打开资源库…")) {
                        appState.openLibraryPanel()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(TroveL10n.t("aistudio.open_lib_a11y", fallback: "打开资源库"))
                }
            }
        } else if !models.missingRecommendedPackIds.isEmpty {
            coldStartBanner
        }
    }

    private var coldStartBanner: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let title = models.missingRecommendedPackIds.count >= models.recommendedPackIds.count
            ? TroveL10n.t("aistudio.cold.title_all", fallback: "安装推荐本地模型")
            : TroveL10n.t("aistudio.cold.title_partial", fallback: "补全推荐本地模型")

        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: "sparkles")
                .font(.system(size: 16, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.callout.weight(.semibold))
                Text(missingRecommendedDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 10)

            HStack(spacing: 8) {
                Button(TroveL10n.t("aistudio.cold.custom", fallback: "自定义模型…")) {
                    appState.aiStudioTab = .models
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(TroveL10n.f(
                    "aistudio.cold.install_btn",
                    fallback: "一键安装推荐（约 %d MB）",
                    models.missingRecommendedEstimatedMB
                )) {
                    models.startInstallQueue(models.missingRecommendedPackIds)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityLabel(TroveL10n.t("aistudio.cold.install_a11y", fallback: "一键安装推荐本地模型"))
            }
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.055), in: shape)
        .overlay(
            shape.strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 0.75)
        )
    }

    // MARK: - Search Enhancement: Semantic

    private var semanticOverviewRow: some View {
        let hasLib = appState.libHandle != nil
        let isReady = models.isSemanticReady
        let isBuilding = semantic.isBuilding
        let supportsQuickFill = AIModelManager.spec(for: models.activeSemanticPackId)?.isWeMM == true
        let isSynced = hasLib && isReady && !isSemanticMismatch
            && appState.aliveCount > 0 && semantic.indexedCount >= appState.aliveCount

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "sparkle.magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(isBuilding ? Color.accentColor : Color.secondary)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(TroveL10n.t("aistudio.sem.title", fallback: "画面语义搜图"))
                            .font(.callout.weight(.medium))
                        if semantic.isRustVecIndexActive || semantic.isRustKeyframeVecIndexActive {
                            AIStatusBadge(TroveL10n.t("aistudio.badge.mmap_vec", fallback: "Rust mmap 向量分区"), style: .neutral)
                        }
                    }

                    Text(TroveL10n.t(
                        "aistudio.sem.desc",
                        fallback: "支持图片、视频切点关键帧、PDF、PSD/RAW 与 3D 全模态语义，及正负向视觉配方检索"
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if let selected = AIModelManager.spec(for: models.activeSemanticPackId) {
                        let bytes = models.packDiskBytes[selected.id] ?? 0
                        Text(bytes > 0 ? selected.displayName + " · " + TroveFormat.formatStorageBytes(bytes) : selected.displayName)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    semanticMetricLine
                }

                Spacer(minLength: 10)

                HStack(spacing: 8) {
                    semanticPrimaryButton(hasLib: hasLib, isReady: isReady, isBuilding: isBuilding, isSynced: isSynced)
                        .disabled(semantic.isLoadingIndex)

                    Menu {
                        if isReady && hasLib && !isBuilding && !semantic.isLoadingIndex {
                            if supportsQuickFill && !isSemanticMismatch && !isSynced {
                                Button(TroveL10n.t("aistudio.sem.quick_fill", fallback: "快速补齐图片（384 px，细节较少）")) {
                                    semantic.buildIndex(appState: appState, packId: models.activeSemanticPackId, mode: .quickFill)
                                }
                            }
                            if isSynced {
                                Button(TroveL10n.t("aistudio.sem.update", fallback: "更新索引")) {
                                    semantic.buildIndex(
                                        appState: appState,
                                        packId: models.activeSemanticPackId,
                                        forceRebuild: false
                                    )
                                }
                            }
                            Button(TroveL10n.t("aistudio.sem.rebuild_all", fallback: "重新全量分析")) {
                                semantic.buildIndex(
                                    appState: appState,
                                    packId: models.activeSemanticPackId,
                                    forceRebuild: true
                                )
                            }
                            Button(TroveL10n.t("aistudio.sem.video_kf", fallback: "编码视频切点关键帧语义…")) {
                                semantic.indexVideoKeyframes(appState: appState, packId: models.activeSemanticPackId)
                            }
                            .disabled(semantic.isIndexingVideoKeyframes || semantic.videoRecovery?.interrupted == true)
                            Button(TroveL10n.t("aistudio.sem.video_kf_idle", fallback: "将已选/当前视图视频加入闲时切点队列")) {
                                let ids = selectedOrViewItemIds(limit: 48)
                                bgQueue.enqueueIdleVideoKeyframes(itemIds: ids, appState: appState)
                                appState.showToast(
                                    TroveL10n.f("aistudio.sem.video_kf_idle_toast", fallback: "已将 %d 项加入闲时切点关键帧队列", ids.count)
                                )
                            }
                            .disabled(selectedOrViewItemIds(limit: 48).isEmpty)
                        }

                        if hasLib && !isSynced {
                            Button(TroveL10n.t("aistudio.sem.open_search", fallback: "去语义搜图")) {
                                onDismiss()
                                if !appState.isSemanticInputActive {
                                    appState.toggleSearchMode()
                                }
                            }
                        }

                        Divider()

                        Button(TroveL10n.t("aistudio.sem.manage_models", fallback: "管理语义模型…")) {
                            appState.aiStudioTab = .models
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 24, height: 24)
                    .help(TroveL10n.t("aistudio.sem.more_help", fallback: "更多语义索引选项"))
                    .accessibilityLabel(TroveL10n.t("aistudio.sem.more_help", fallback: "更多语义索引选项"))
                }
            }

            if hasLib && isReady && !semantic.isLoadingIndex &&
                (semantic.videoRecovery != nil || semantic.isIndexingVideoKeyframes) {
                AIStudioVideoRecovery(app: appState, engine: semantic)
                    .padding(.leading, 34)
            }
            if hasLib && isReady && !isBuilding && !semantic.isLoadingIndex {
                AIStudioIndexControls(app: appState, face: false, task: semantic.recovery)
                    .padding(.leading, 34)
            }
            if hasLib && isReady && !isBuilding && appState.aliveCount > 0 {
                AICoverageMeter(
                    current: semantic.indexedCount,
                    total: appState.aliveCount,
                    isMismatch: isSemanticMismatch
                )
                .padding(.leading, 34)

                if supportsQuickFill && !isSemanticMismatch && semantic.quickCount > 0 {
                    HStack(spacing: 8) {
                        Text(TroveL10n.f(
                            "aistudio.sem.quick_count",
                            fallback: "%@ 张图片使用快速索引，小字或细小物体可能较难搜到。",
                            TroveFormat.count(semantic.quickCount)
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Button(TroveL10n.t("aistudio.sem.refine", fallback: "更新并恢复标准精度")) {
                            semantic.buildIndex(appState: appState, packId: models.activeSemanticPackId, mode: .refine)
                        }
                        .controlSize(.small)
                    }
                    .padding(.leading, 34)
                }

                if !isSemanticMismatch && !appState.scope.isNonWallScope && !semantic.isLoadingIndex {
                    SemanticScopeView(app: appState, engine: semantic, selection: selectionState)
                        .padding(.leading, 34)
                }
            }

            if isSemanticMismatch && !isBuilding {
                AIWarningBanner(TroveL10n.t(
                    "aistudio.sem.mismatch",
                    fallback: "当前索引由旧语义模型构建，建议重新全量分析以匹配新模型。"
                )) {
                    Button(TroveL10n.t("aistudio.sem.reanalyze", fallback: "重新分析")) {
                        semantic.buildIndex(
                            appState: appState,
                            packId: models.activeSemanticPackId,
                            forceRebuild: true
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!hasLib || !isReady)
                }
                .padding(.leading, 34)
            }
        }
    }

    @ViewBuilder
    private var semanticMetricLine: some View {
        if semantic.isBuilding {
            let progressText: String = {
                if semantic.totalCandidates > 0 {
                    var s = TroveL10n.f(
                        "aistudio.sem.progress",
                        fallback: "正在分析 %@ / %@ 项",
                        TroveFormat.count(semantic.buildProcessed),
                        TroveFormat.count(semantic.totalCandidates)
                    )
                    if semantic.itemsPerSec > 0.1 {
                        s += " · " + TroveL10n.f(
                            "aistudio.sem.rate_eta",
                            fallback: "%.1f 项/秒 · 剩余约 %d 秒",
                            semantic.itemsPerSec,
                            Int(semantic.etaSeconds.rounded())
                        )
                    }
                    return s
                }
                return TroveL10n.t("aistudio.sem.preparing", fallback: "正在准备语义分析…")
            }()
            Text(progressText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.accentColor)
        } else if appState.libHandle == nil {
            Text(TroveL10n.t("aistudio.sem.no_lib", fallback: "打开资源库后可建立本地语义索引"))
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else if !models.isSemanticReady {
            Text(TroveL10n.t("aistudio.sem.no_model", fallback: "尚未安装语义搜图模型"))
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            Text(
                semantic.indexedVideoKeyframeCount > 0
                    ? TroveL10n.f(
                        "aistudio.sem.indexed_vid",
                        fallback: "已索引 %@ / %@ 项 · 视频关键帧 %@ 帧",
                        TroveFormat.count(semantic.indexedCount),
                        TroveFormat.count(appState.aliveCount),
                        TroveFormat.count(semantic.indexedVideoKeyframeCount)
                    )
                    : TroveL10n.f(
                        "aistudio.sem.indexed",
                        fallback: "已索引 %@ / %@ 项",
                        TroveFormat.count(semantic.indexedCount),
                        TroveFormat.count(appState.aliveCount)
                    )
            )
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func semanticPrimaryButton(
        hasLib: Bool,
        isReady: Bool,
        isBuilding: Bool,
        isSynced: Bool
    ) -> some View {
        if isBuilding {
            Button(TroveL10n.t("common.pause", fallback: "暂停")) {
                semantic.cancelBuild()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else if !isReady {
            Button(TroveL10n.t("aistudio.install_model", fallback: "安装模型…")) {
                appState.aiStudioTab = .models
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else if isSemanticMismatch {
            Button(TroveL10n.t("aistudio.sem.reanalyze", fallback: "重新分析")) {
                semantic.buildIndex(
                    appState: appState,
                    packId: models.activeSemanticPackId,
                    forceRebuild: true
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!hasLib)
        } else if semantic.indexedCount == 0 {
            if primaryCTA == .semanticStartAnalysis {
                Button(TroveL10n.t("aistudio.sem.start", fallback: "开始分析")) {
                    semantic.buildIndex(
                        appState: appState,
                        packId: models.activeSemanticPackId,
                        forceRebuild: false
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!hasLib)
            } else {
                Button(TroveL10n.t("aistudio.sem.start", fallback: "开始分析")) {
                    semantic.buildIndex(
                        appState: appState,
                        packId: models.activeSemanticPackId,
                        forceRebuild: false
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!hasLib)
            }
        } else if isSynced {
            Button(TroveL10n.t("aistudio.sem.open_search", fallback: "去语义搜图")) {
                onDismiss()
                if !appState.isSemanticInputActive {
                    appState.toggleSearchMode()
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else {
            Button(TroveL10n.t("aistudio.sem.update", fallback: "更新索引")) {
                semantic.buildIndex(
                    appState: appState,
                    packId: models.activeSemanticPackId,
                    forceRebuild: false
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!hasLib)
        }
    }

    // MARK: - Search Enhancement: OCR

    private var ocrOverviewRow: some View {
        let hasLib = appState.libHandle != nil
        let isRunning = vision.isIndexingOCR
        let ocrCount = appState.extendedMeta.ocrCache.count

        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: "text.viewfinder")
                .font(.system(size: 15, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(isRunning ? Color.accentColor : Color.secondary)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(TroveL10n.t("aistudio.ocr.title", fallback: "图内文字识别 (OCR)"))
                        .font(.callout.weight(.medium))
                    AIStatusBadge(TroveL10n.t("aistudio.badge.builtin", fallback: "0 MB 系统内置"), style: .neutral)
                }

                Text(TroveL10n.t(
                    "aistudio.ocr.desc",
                    fallback: "支持图片（≤ 2048 px）、20 页 PDF 原生/扫描件与视频 3 关键帧多模态文字提取"
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if isRunning {
                    Text(
                        vision.ocrTotalCandidates > 0
                            ? TroveL10n.f(
                                "aistudio.ocr.progress",
                                fallback: "正在识别 %@ / %@ 项",
                                TroveFormat.count(vision.ocrProcessedCount),
                                TroveFormat.count(vision.ocrTotalCandidates)
                            )
                            : TroveL10n.t("aistudio.preparing_scan", fallback: "正在准备扫描…")
                    )
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                } else if !hasLib {
                    Text(TroveL10n.t("aistudio.ocr.no_lib", fallback: "无需下载模型，打开资源库后即可扫描"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else {
                    Text(TroveL10n.f("aistudio.ocr.count", fallback: "已识别 %@ 项素材文字", TroveFormat.count(ocrCount)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 10)

            HStack(spacing: 8) {
                if isRunning {
                    Button(TroveL10n.t("common.pause", fallback: "暂停")) {
                        vision.cancelOCR()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button(TroveL10n.t("aistudio.ocr.scan_all", fallback: "全库扫描")) {
                        vision.runOCR(appState: appState, allLibrary: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!hasLib)
                }

                Menu {
                    Button(TroveL10n.t("aistudio.ocr.scan_view", fallback: "仅扫描当前视图")) {
                        vision.runOCR(appState: appState, allLibrary: false)
                    }
                    .disabled(!hasLib || isRunning)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 24, height: 24)
                .help(TroveL10n.t("aistudio.ocr.more_help", fallback: "更多文字识别选项"))
                .accessibilityLabel(TroveL10n.t("aistudio.ocr.more_help", fallback: "更多文字识别选项"))
            }
        }
    }

    // MARK: - Search Enhancement: Batch Transcription & AIGC Lineage Reconciliation

    private var transcriptionAndLineageRow: some View {
        let hasLib = appState.libHandle != nil
        let isBatchRunning = transcription.isBatchTranscribing
        let selectedCount = selectionState.selectedItemIndices.count

        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: "waveform.and.magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(isBatchRunning ? Color.accentColor : Color.secondary)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(TroveL10n.t("aistudio.tr.title", fallback: "端侧语音转写与 AIGC 血缘对账"))
                        .font(.callout.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                    AIStatusBadge(TroveL10n.t("aistudio.badge.sqlite_fts", fallback: "时间码 FTS5 落库"), style: .neutral)
                }

                Text(TroveL10n.t(
                    "aistudio.tr.desc",
                    fallback: "支持音频与视频批量时间码转写直写 SQLite 全文索引，并自动关联提示词、工作流与生成产物血缘"
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if isBatchRunning {
                    Text(TroveL10n.f(
                        "aistudio.tr.batch_progress",
                        fallback: "正在批量转写 %d / %d（%@）",
                        transcription.batchProcessedCount,
                        transcription.batchTotalCount,
                        transcription.batchCurrentTitle
                    ))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                } else if bgQueue.lastAIGCLinksReconciledCount > 0 {
                    Text(TroveL10n.f(
                        "aistudio.aigc.reconciled_stat",
                        fallback: "最近一次自动对账已新建 %d 条 AIGC 血缘链接",
                        bgQueue.lastAIGCLinksReconciledCount
                    ))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text(TroveL10n.t("aistudio.tr.idle_hint", fallback: "可批量队列转写音视频，或触发全库 AIGC 血缘对账"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 10)

            HStack(spacing: 8) {
                if isBatchRunning {
                    Button(TroveL10n.t("common.pause", fallback: "暂停")) {
                        transcription.cancelBatchTranscription()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button(
                        selectedCount > 0
                            ? TroveL10n.f("aistudio.tr.batch_sel", fallback: "转写已选 (%d)", selectedCount)
                            : TroveL10n.t("aistudio.tr.batch_view", fallback: "转写当前视图")
                    ) {
                        let targets = selectedOrViewItemIndices(limit: 48)
                        transcription.enqueueBatchTranscription(itemIndices: targets, appState: appState)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!hasLib)
                }

                Button {
                    isReconcilingAIGC = true
                    Task {
                        _ = await appState.reconcileAIGCLinks(dryRun: false, showToast: true)
                        isReconcilingAIGC = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        if isReconcilingAIGC { ProgressView().controlSize(.mini) }
                        Text(TroveL10n.t("aistudio.aigc.reconcile_btn", fallback: "血缘对账"))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!hasLib || !appState.isWritable || isReconcilingAIGC)
                .help(
                    !appState.isWritable && hasLib
                        ? appState.readOnlyReasonMessage
                        : TroveL10n.t("aistudio.aigc.reconcile_help", fallback: "扫描素材 AI 生成参数并自动补建 Prompt / 工作流 / 产物血缘链接")
                )
            }
        }
    }

    private func selectedOrViewItemIndices(limit: Int) -> [UInt32] {
        let selected = appState.orderedSelectedIndices()
        if !selected.isEmpty {
            return Array(selected.prefix(limit))
        }
        guard let qh = appState.queryHandle, qh.total > 0 else { return [] }
        let cap = min(qh.total, limit)
        var out: [UInt32] = []
        out.reserveCapacity(cap)
        for p in 0..<cap {
            if let idx = qh.itemIdx(at: p) { out.append(idx) }
        }
        return out
    }

    private func selectedOrViewItemIds(limit: Int) -> [String] {
        guard let lib = appState.libHandle else { return [] }
        return selectedOrViewItemIndices(limit: limit).compactMap { idx in
            guard let iid = lib.itemId(itemIdx: idx), !iid.isEmpty else { return nil }
            return iid
        }
    }

    // MARK: - Smart Culling (0 MB Built-in)

    private var smartCullingOverviewRow: some View {
        let hasLib = appState.libHandle != nil

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 15, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(culling.isAnalyzing ? Color.accentColor : Color.secondary)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(TroveL10n.t("aistudio.cull.title", fallback: "AI 辅助审片 (Smart Culling)"))
                            .font(.callout.weight(.medium))
                        AIStatusBadge(TroveL10n.t("aistudio.badge.builtin", fallback: "0 MB 系统内置"), style: .neutral)
                    }

                    Text(TroveL10n.t(
                        "aistudio.cull.desc",
                        fallback: "基于 Apple Vision 美学评分、眼部 EAR 闭眼检测与拉普拉斯清晰度自动选出连拍最佳帧"
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if culling.isAnalyzing {
                        Text(TroveL10n.f(
                            "aistudio.cull.progress",
                            fallback: "正在评估 %@ / %@ 项…",
                            TroveFormat.count(culling.processedCount),
                            TroveFormat.count(culling.totalCandidates)
                        ))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Color.accentColor)
                    } else if !hasLib {
                        Text(TroveL10n.t("aistudio.cull.no_lib", fallback: "无需下载模型，打开资源库后即可分析"))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else if culling.analyzedCount > 0 {
                        Text(TroveL10n.f(
                            "aistudio.cull.stats",
                            fallback: "已评估 %@ 项 · 连拍组 %d · 模糊 %d · 闭眼 %d · 实用图 %d",
                            TroveFormat.count(culling.analyzedCount),
                            culling.burstGroups.count,
                            culling.blurryCount,
                            culling.closedEyesCount,
                            culling.utilityCount
                        ))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(TroveL10n.t("aistudio.cull.empty", fallback: "尚未对当前资源库执行 AI 审片评估"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 10)

                HStack(spacing: 8) {
                    if culling.isAnalyzing {
                        Button(TroveL10n.t("common.pause", fallback: "暂停")) {
                            culling.cancelAnalysis()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button(TroveL10n.t("aistudio.cull.run_view", fallback: "审片当前视图")) {
                            culling.analyzeLibrary(appState: appState, allLibrary: false)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!hasLib)
                        .accessibilityLabel(TroveL10n.t("aistudio.cull.run_view_a11y", fallback: "对当前视图素材执行 AI 辅助审片"))
                    }

                    Menu {
                        Button(TroveL10n.t("aistudio.cull.run_all", fallback: "全库审片分析")) {
                            culling.analyzeLibrary(appState: appState, allLibrary: true, limit: 0)
                        }
                        .disabled(!hasLib || culling.isAnalyzing)

                        if culling.analyzedCount > 0 {
                            Divider()
                            Button(TroveL10n.t("aistudio.cull.to_stacks", fallback: "将连拍组转为叠放组（封面设最佳帧）")) {
                                culling.createStacksFromBurstGroups(appState: appState)
                            }
                            .disabled(culling.burstGroups.isEmpty)

                            Button(TroveL10n.t("aistudio.cull.apply_triage", fallback: "应用审片建议（精选最佳帧 / 淘汰模糊闭眼）")) {
                                culling.applyRecommendedTriage(appState: appState)
                            }
                            .disabled(culling.burstGroups.isEmpty)
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 24, height: 24)
                    .help(TroveL10n.t("aistudio.cull.more_help", fallback: "更多 AI 审片选项"))
                    .accessibilityLabel(TroveL10n.t("aistudio.cull.more_help", fallback: "更多 AI 审片选项"))
                }
            }

            if hasLib && culling.analyzedCount > 0 && !culling.isAnalyzing {
                HStack(spacing: 6) {
                    cullingQuickFilterButton(.bestShots, count: culling.burstGroups.count)
                    cullingQuickFilterButton(.blurry, count: culling.blurryCount)
                    cullingQuickFilterButton(.closedEyes, count: culling.closedEyesCount)
                    cullingQuickFilterButton(.utility, count: culling.utilityCount)
                }
                .padding(.leading, 34)
            }
        }
    }

    private func cullingQuickFilterButton(_ bucket: SmartCullingFilterBucket, count: Int) -> some View {
        Button {
            onDismiss()
            culling.filterWall(bucket: bucket, appState: appState)
        } label: {
            Text("\(bucket.label) (\(count))")
                .font(.caption2.monospacedDigit())
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .disabled(count == 0)
    }

    // MARK: - Local VLM Hub Overview Row

    private var localVLMOverviewRow: some View {
        let hasLib = appState.libHandle != nil
        let selectedCount = selectionState.selectedItemIndices.count

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "brain.head.profile")
                    .font(.system(size: 15, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(vlm.isEnriching ? Color.accentColor : Color.secondary)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(TroveL10n.t("aistudio.vlm.title", fallback: "端侧多模态 VLM 理解与创意副驾"))
                            .font(.callout.weight(.medium))
                        AIStatusBadge(vlm.backend.shortLabel, style: .accent)
                    }

                    #if arch(x86_64)
                    Text(TroveL10n.t(
                        "aistudio.vlm.desc_v2_intel",
                        fallback: "直连本机 Ollama · LM Studio（127.0.0.1 回环），富化直写 SQLite 并驱动 4 条确定性创意流水线"
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    #else
                    Text(TroveL10n.t(
                        "aistudio.vlm.desc_v2",
                        fallback: "直连本机 Ollama · LM Studio · mlx-vlm（127.0.0.1 回环），富化直写 SQLite 并驱动 4 条确定性创意流水线"
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    #endif

                    Text(
                        vlm.enrichedCount > 0
                            ? TroveL10n.f(
                                "aistudio.vlm.enriched",
                                fallback: "已结构化理解 %@ 项素材（不污染手工标签）",
                                TroveFormat.count(vlm.enrichedCount)
                            )
                            : TroveL10n.t("aistudio.vlm.privacy", fallback: "仅限本机回环与端侧推理，严守隐私边界")
                    )
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 10)

                HStack(spacing: 8) {
                    if vlm.isEnriching {
                        Button(TroveL10n.t("common.pause", fallback: "暂停")) {
                            vlm.cancelEnrichment()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button(
                            selectedCount > 0
                                ? TroveL10n.f("aistudio.vlm.enrich_sel", fallback: "理解已选 (%d)", selectedCount)
                                : TroveL10n.t("aistudio.vlm.open_copilot", fallback: "创意副驾…")
                        ) {
                            if selectedCount > 0 {
                                vlm.enrichItems(itemIndices: appState.orderedSelectedIndices(), appState: appState)
                            } else {
                                onOpenCopilot(.smartQuery)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!hasLib)
                        .accessibilityLabel(
                            selectedCount > 0
                                ? TroveL10n.t("aistudio.vlm.enrich_sel_a11y", fallback: "使用 Local VLM 分析当前选中的素材")
                                : TroveL10n.t("aistudio.vlm.open_copilot_a11y", fallback: "打开端侧 VLM 创意副驾")
                        )
                    }

                    Menu {
                        ForEach(VLMWorkflowKind.allCases) { wf in
                            Button(wf.title) {
                                onOpenCopilot(wf)
                            }
                            .disabled(!hasLib)
                        }
                        Divider()
                        Button(TroveL10n.t("aistudio.vlm.idle_enqueue", fallback: "将已选/当前视图加入闲时 VLM 队列")) {
                            let ids = selectedOrViewItemIds(limit: 32)
                            bgQueue.enqueueIdleVLMEnrichment(itemIds: ids, appState: appState)
                            appState.showToast(
                                TroveL10n.f("aistudio.vlm.idle_enqueue_toast", fallback: "已将 %d 项加入闲时 VLM 富化队列", ids.count)
                            )
                        }
                        .disabled(!hasLib || selectedOrViewItemIds(limit: 32).isEmpty)
                        Button(TroveL10n.t("aistudio.vlm.config_btn", fallback: "配置引擎…")) {
                            appState.aiStudioTab = .settings
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 24, height: 24)
                    .help(TroveL10n.t("aistudio.vlm.more_help", fallback: "更多端侧 VLM 与创意副驾选项"))
                    .accessibilityLabel(TroveL10n.t("aistudio.vlm.more_help", fallback: "更多端侧 VLM 与创意副驾选项"))
                }
            }

            // 4 deterministic VLM Creative Copilot workflows (strictly 127.0.0.1 loopback)
            HStack(spacing: 6) {
                ForEach(VLMWorkflowKind.allCases) { wf in
                    Button {
                        onOpenCopilot(wf)
                    } label: {
                        Label(wf.title, systemImage: wf.systemImage)
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(!hasLib)
                    .help(wf.subtitle)
                }
            }
            .padding(.leading, 34)
        }
    }

    // MARK: - People Album: Face Recognition

    private var faceOverviewRow: some View {
        let hasLib = appState.libHandle != nil
        let isReady = models.isFaceReady
        let isScanning = face.isScanning
        let hasData = face.scannedItemsCount > 0 || face.totalFaces > 0

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "person.2")
                    .font(.system(size: 15, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(isScanning ? Color.accentColor : Color.secondary)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(TroveL10n.t("aistudio.face.title", fallback: "人物识别与聚类"))
                            .font(.callout.weight(.medium))
                        if face.isRustFaceVecIndexActive {
                            AIStatusBadge(TroveL10n.t("aistudio.badge.mmap_vec", fallback: "Rust mmap 向量分区"), style: .neutral)
                        }
                    }

                    Text(TroveL10n.t(
                        "aistudio.face.desc",
                        fallback: "支持 RAW 与 500 张检查点续扫、Rust mmap 向量分区聚类与正脸封面优选"
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    faceMetricLine(hasLib: hasLib, isReady: isReady, isScanning: isScanning, hasData: hasData)
                }

                Spacer(minLength: 10)

                HStack(spacing: 8) {
                    facePrimaryButtons(hasLib: hasLib, isReady: isReady, isScanning: isScanning, hasData: hasData)

                    Menu {
                        if isReady && hasLib && !isScanning {
                            Button(TroveL10n.t("aistudio.face.rescan_all", fallback: "重新全量识别")) {
                                face.scanLibrary(appState: appState, forceRescan: true)
                            }
                        }

                        if hasLib && (!hasData || isFaceMismatch || isScanning) {
                            Button(TroveL10n.t("aistudio.face.open_people_page", fallback: "前往人物页面")) {
                                onDismiss()
                                appState.setScope(.people)
                            }
                        }

                        Divider()

                        Button(TroveL10n.t("aistudio.face.manage_models", fallback: "管理人脸模型…")) {
                            appState.aiStudioTab = .models
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 24, height: 24)
                    .help(TroveL10n.t("aistudio.face.more_help", fallback: "更多人物识别选项"))
                    .accessibilityLabel(TroveL10n.t("aistudio.face.more_help", fallback: "更多人物识别选项"))
                }
            }

            if hasLib && isReady && !isScanning && face.isLoaded {
                AIStudioIndexControls(app: appState, face: true, task: face.recovery)
                    .padding(.leading, 34)
            }
            if hasLib && isReady && !isScanning && appState.aliveCount > 0 && face.scannedItemsCount > 0 {
                AICoverageMeter(
                    current: face.scannedItemsCount,
                    total: appState.aliveCount,
                    isMismatch: isFaceMismatch
                )
                .padding(.leading, 34)
            }

            if isFaceMismatch && !isScanning {
                AIWarningBanner(TroveL10n.f(
                    "aistudio.face.mismatch",
                    fallback: "已切换至「%@」，重新识别后生效。",
                    models.activeFaceSpec.displayName
                )) {
                    Button(TroveL10n.t("aistudio.face.rescan", fallback: "重新识别")) {
                        face.scanLibrary(appState: appState, forceRescan: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!hasLib || !isReady)
                }
                .padding(.leading, 34)
            }
        }
    }

    @ViewBuilder
    private func faceMetricLine(hasLib: Bool, isReady: Bool, isScanning: Bool, hasData: Bool) -> some View {
        if isScanning {
            Text(
                face.totalCandidates > 0
                    ? TroveL10n.f(
                        "aistudio.face.progress",
                        fallback: "正在扫描 %@ / %@ 项",
                        TroveFormat.count(face.scannedCount),
                        TroveFormat.count(face.totalCandidates)
                    )
                    : TroveL10n.t("aistudio.preparing_scan", fallback: "正在准备扫描…")
            )
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.accentColor)
        } else if !hasLib {
            Text(TroveL10n.t("aistudio.face.no_lib", fallback: "打开资源库后可识别人物并自动分组"))
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else if !isReady {
            Text(TroveL10n.t("aistudio.face.no_model", fallback: "尚未安装人脸识别模型"))
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if hasData {
            Text(
                face.namedPeopleCount > 0
                    ? TroveL10n.f(
                        "aistudio.face.scanned_named",
                        fallback: "已扫描 %@ 张图片 · %@ 位人物（%@ 位已命名）",
                        TroveFormat.count(face.scannedItemsCount),
                        TroveFormat.count(face.visiblePeopleCount),
                        TroveFormat.count(face.namedPeopleCount)
                    )
                    : TroveL10n.f(
                        "aistudio.face.scanned",
                        fallback: "已扫描 %@ 张图片 · %@ 位人物",
                        TroveFormat.count(face.scannedItemsCount),
                        TroveFormat.count(face.visiblePeopleCount)
                    )
            )
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        } else {
            Text(TroveL10n.t("aistudio.face.empty", fallback: "尚未扫描当前资源库"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func facePrimaryButtons(
        hasLib: Bool,
        isReady: Bool,
        isScanning: Bool,
        hasData: Bool
    ) -> some View {
        if isScanning {
            Button(TroveL10n.t("common.pause", fallback: "暂停")) {
                face.cancelScan()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else if !isReady {
            Button(TroveL10n.t("aistudio.install_model", fallback: "安装模型…")) {
                appState.aiStudioTab = .models
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else if isFaceMismatch {
            Button(TroveL10n.t("aistudio.face.rescan", fallback: "重新识别")) {
                face.scanLibrary(appState: appState, forceRescan: true)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!hasLib)
        } else if !hasData {
            if primaryCTA == .faceStartScan {
                Button(TroveL10n.t("aistudio.face.start", fallback: "开始识别")) {
                    face.scanLibrary(appState: appState, forceRescan: false)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!hasLib)
            } else {
                Button(TroveL10n.t("aistudio.face.start", fallback: "开始识别")) {
                    face.scanLibrary(appState: appState, forceRescan: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!hasLib)
            }
        } else {
            Button(TroveL10n.t("aistudio.face.update", fallback: "更新识别")) {
                face.scanLibrary(appState: appState, forceRescan: false)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!hasLib)

            Button(TroveL10n.t("aistudio.face.open_people", fallback: "前往人物")) {
                onDismiss()
                appState.setScope(.people)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!hasLib)
        }
    }

    private var silentQueueStatusCard: some View {
        AISurfaceCard {
            HStack(spacing: 12) {
                Image(systemName: "bolt.horizontal.circle")
                    .font(.system(size: 15, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(bgQueue.isRunning ? Color.accentColor : Color.secondary)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(spacing: 6) {
                        Text(TroveL10n.t("aistudio.queue.title", fallback: "入库后静默增量队列"))
                            .font(.callout.weight(.medium))
                        AIStatusBadge(
                            bgQueue.statusBadgeText,
                            style: bgQueue.isRunning ? .accent : (bgQueue.isPaused ? .warning : .neutral)
                        )
                    }
                    let statText: String = {
                        if !bgQueue.activeTaskLabel.isEmpty {
                            return bgQueue.activeTaskLabel
                        }
                        if bgQueue.processedSessionCount > 0 || bgQueue.skippedPrivacySessionCount > 0 {
                            return TroveL10n.f(
                                "aistudio.queue.session_stats",
                                fallback: "本会话已静默处理 %d 项（隐私跳过 %d 项）",
                                bgQueue.processedSessionCount,
                                bgQueue.skippedPrivacySessionCount
                            )
                        }
                        return TroveL10n.t(
                            "aistudio.queue.desc",
                            fallback: "新素材导入 / Watch / 浏览器采集后自动静默执行（绝不弹窗下载），详细策略可在「设置与存储」调整"
                        )
                    }()
                    Text(statText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                if bgQueue.isEnabled && (bgQueue.hasPendingWork || bgQueue.isPaused) {
                    Button(
                        bgQueue.isPaused
                            ? TroveL10n.t("aistudio.resume", fallback: "继续")
                            : TroveL10n.t("common.pause", fallback: "暂停")
                    ) {
                        if bgQueue.isPaused {
                            bgQueue.resume()
                        } else {
                            bgQueue.pause()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button(TroveL10n.t("aistudio.queue.settings", fallback: "调度设置…")) {
                        appState.aiStudioTab = .settings
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private var privacyFootnote: some View {
        HStack(alignment: .center, spacing: 6) {
            Image(systemName: "lock.shield")
                .font(.caption)
                .foregroundStyle(.tertiary)
            Text(TroveL10n.t(
                "aistudio.privacy_note",
                fallback: "所有智能分析均在本机 Mac 上离线完成，严守文件夹隐私边界，不会上传任何素材，也不会修改原始资产文件。"
            ))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 2)
        .padding(.top, 2)
    }
}
