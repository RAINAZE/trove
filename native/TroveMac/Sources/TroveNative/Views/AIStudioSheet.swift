import AppKit
import SwiftUI

// MARK: - Main Sheet ("智能中心")

struct AIStudioSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var models: AIModelManager
    @Environment(\.dismiss) private var dismiss

    init(appState: AppState) {
        self.appState = appState
        self._models = ObservedObject(wrappedValue: appState.aiModels)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            Group {
                switch appState.aiStudioTab {
                case .overview:
                    AIStudioOverviewTab(appState: appState) {
                        dismiss()
                    }
                case .models:
                    AIStudioModelsTab(appState: appState)
                case .settings:
                    AIStudioSettingsTab(appState: appState)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.easeOut(duration: 0.16), value: appState.aiStudioTab)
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
        ZStack {
            HStack {
                Text(TroveL10n.t("aistudio.title", fallback: "智能中心"))
                    .font(.headline)
                Spacer()
                Button(TroveL10n.t("common.done", fallback: "完成")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(TroveL10n.t("aistudio.close_a11y", fallback: "关闭智能中心"))
            }

            Picker(TroveL10n.t("aistudio.section_picker", fallback: "模块"), selection: $appState.aiStudioTab) {
                ForEach(AppState.AIStudioTab.allCases) { tab in
                    Text(tab.label).tag(tab)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityLabel(TroveL10n.t("aistudio.tabs_a11y", fallback: "切换智能中心标签页"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}

// MARK: - Tab 1: Overview ("概览")

private struct AIStudioOverviewTab: View {
    @ObservedObject var appState: AppState
    let onDismiss: () -> Void

    @ObservedObject private var models: AIModelManager
    @ObservedObject private var semantic: SemanticSearchEngine
    @ObservedObject private var face: FaceRecognitionEngine
    @ObservedObject private var vision: VisionIntelligence
    @ObservedObject private var culling: SmartCullingEngine
    @ObservedObject private var vlm: LocalVLMHub
    @ObservedObject private var bgQueue: BackgroundAIQueue
    @ObservedObject private var transcription: MediaTranscriptionManager

    @ViewState private var activeCopilotWorkflow: VLMWorkflowKind? = nil
    @ViewState private var showRemoteTaxonomyWorkbench: Bool = false
    @ViewState private var isReconcilingAIGC: Bool = false

    init(appState: AppState, onDismiss: @escaping () -> Void) {
        self.appState = appState
        self.onDismiss = onDismiss
        self._models = ObservedObject(wrappedValue: appState.aiModels)
        self._semantic = ObservedObject(wrappedValue: appState.semanticEngine)
        self._face = ObservedObject(wrappedValue: appState.faceEngine)
        self._vision = ObservedObject(wrappedValue: appState.vision)
        self._culling = ObservedObject(wrappedValue: SmartCullingEngine.shared)
        self._vlm = ObservedObject(wrappedValue: LocalVLMHub.shared)
        self._bgQueue = ObservedObject(wrappedValue: appState.backgroundAIQueue)
        self._transcription = ObservedObject(wrappedValue: MediaTranscriptionManager.shared)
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
        if missing.count >= AIModelManager.recommendedPackIds.count {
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
                            AISurfaceDivider()
                            remoteWorkerTaxonomyRow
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
        .sheet(item: $activeCopilotWorkflow) { wf in
            VLMWorkflowSheet(appState: appState, initialWorkflow: wf)
        }
        .sheet(isPresented: $showRemoteTaxonomyWorkbench) {
            RemoteTaxonomyWorkbenchSheet(appState: appState)
        }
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
        let title = models.missingRecommendedPackIds.count >= AIModelManager.recommendedPackIds.count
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
                    .lineLimit(2)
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

                    semanticMetricLine
                }

                Spacer(minLength: 10)

                HStack(spacing: 8) {
                    semanticPrimaryButton(hasLib: hasLib, isReady: isReady, isBuilding: isBuilding, isSynced: isSynced)

                    Menu {
                        if isReady && hasLib && !isBuilding {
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
                            .disabled(semantic.isIndexingVideoKeyframes)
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

            if hasLib && isReady && !isBuilding && appState.aliveCount > 0 {
                AICoverageMeter(
                    current: semantic.indexedCount,
                    total: appState.aliveCount,
                    isMismatch: isSemanticMismatch
                )
                .padding(.leading, 34)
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
                        TroveFormat.count(semantic.indexedCount),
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
        let selectedCount = appState.selectedItemIndices.count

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
        let selectedCount = appState.selectedItemIndices.count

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
                                activeCopilotWorkflow = .smartQuery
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
                                activeCopilotWorkflow = wf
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
                        activeCopilotWorkflow = wf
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

    // MARK: - Remote GPU Worker (Colab L4 / LAN Worker) Taxonomy & Tagging Workbench

    private var remoteWorkerTaxonomyRow: some View {
        let hasLib = appState.libHandle != nil
        let cfg = RemoteWorkerSettings.load()
        let isEnabled = cfg.mode != .disabled
        let selectedCount = appState.orderedSelectedIndices().count

        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: "server.rack")
                .font(.system(size: 15, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(isEnabled ? Color.accentColor : Color.secondary)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(TroveL10n.t("aistudio.remote_worker.title", fallback: "外置算力分类与打标（Colab L4 / 独显 Worker）"))
                        .font(.callout.weight(.medium))
                    Text(
                        isEnabled
                            ? TroveL10n.t("aistudio.remote_worker.badge_on", fallback: "已配置")
                            : TroveL10n.t("aistudio.remote_worker.badge_off", fallback: "未启用")
                    )
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(isEnabled ? Color.green : Color.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background((isEnabled ? Color.green : Color.secondary).opacity(0.14), in: Capsule())
                }

                Text(
                    TroveL10n.t(
                        "aistudio.remote_worker.desc",
                        fallback: "受控词表商品归类（19 类珠宝 / 穿搭属性 / 影音评分）、置信度待复核筛选与一键人工纠偏回传"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 10)

            HStack(spacing: 6) {
                Button(
                    selectedCount > 0
                        ? TroveL10n.f("aistudio.remote_worker.open_sel", fallback: "远程分类已选 (%d)…", selectedCount)
                        : TroveL10n.t("aistudio.remote_worker.open_btn", fallback: "打开工作台…")
                ) {
                    showRemoteTaxonomyWorkbench = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!hasLib)

                Button(TroveL10n.t("aistudio.remote_worker.cfg_btn", fallback: "配置算力机…")) {
                    appState.openSettings(tab: .intelligence)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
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

// MARK: - Tab 2: Local Models ("本地模型")

private struct AIStudioModelsTab: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var models: AIModelManager
    @ObservedObject private var semantic: SemanticSearchEngine
    @ObservedObject private var face: FaceRecognitionEngine
    @ObservedObject private var vision: VisionIntelligence

    init(appState: AppState) {
        self.appState = appState
        self._models = ObservedObject(wrappedValue: appState.aiModels)
        self._semantic = ObservedObject(wrappedValue: appState.semanticEngine)
        self._face = ObservedObject(wrappedValue: appState.faceEngine)
        self._vision = ObservedObject(wrappedValue: appState.vision)
    }

    private var semanticPacks: [AIModelPackSpec] {
        AIModelManager.allPacks.filter { $0.capability == .semantic && !$0.isExperimentalHidden }
    }

    private var facePacks: [AIModelPackSpec] {
        AIModelManager.allPacks.filter { $0.capability == .face && !$0.isExperimentalHidden }
    }

    private var showBatchInstallHeaderButton: Bool {
        !models.downloadProgress.isActive && models.missingRecommendedPackIds.count >= 2
    }

    private var prominentDownloadPackId: String? {
        guard !models.downloadProgress.isActive else { return nil }
        if models.missingRecommendedPackIds.count == 1 {
            return models.missingRecommendedPackIds.first
        }
        return nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if AIActivityBanner.hasContent(models: models, semantic: semantic, face: face, vision: vision) {
                    AIActivityBanner(appState: appState, style: .standard)
                }

                VStack(alignment: .leading, spacing: 8) {
                    AISectionHeader(TroveL10n.t("aistudio.models.sec_sem", fallback: "语义搜图模型")) {
                        if showBatchInstallHeaderButton {
                            Button(TroveL10n.f(
                                "aistudio.cold.install_btn",
                                fallback: "一键安装推荐（约 %d MB）",
                                models.missingRecommendedEstimatedMB
                            )) {
                                models.startInstallQueue(models.missingRecommendedPackIds)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }

                    AISurfaceCard(padded: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(semanticPacks.enumerated()), id: \.element.id) { idx, pack in
                                if idx > 0 { AISurfaceDivider() }
                                AIModelPackRow(
                                    pack: pack,
                                    isActive: models.activeSemanticPackId == pack.id,
                                    isProminentDownload: prominentDownloadPackId == pack.id,
                                    appState: appState,
                                    models: models
                                )
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    AISectionHeader(
                        TroveL10n.t("aistudio.models.sec_face", fallback: "人物识别模型"),
                        subtitle: TroveL10n.t("aistudio.models.sec_face_sub", fallback: "三选一，推荐 AuraFace")
                    )
                    AISurfaceCard(padded: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(facePacks.enumerated()), id: \.element.id) { idx, pack in
                                if idx > 0 { AISurfaceDivider() }
                                AIModelPackRow(
                                    pack: pack,
                                    isActive: models.activeFacePackId == pack.id,
                                    isProminentDownload: prominentDownloadPackId == pack.id,
                                    appState: appState,
                                    models: models
                                )
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    AISectionHeader(
                        TroveL10n.t("aistudio.models.sec_vlm", fallback: "端侧多模态理解 (Local VLM)"),
                        subtitle: TroveL10n.t("aistudio.models.sec_vlm_sub", fallback: "推荐本机服务或系统端侧引擎 · 零云端上传")
                    )
                    AISurfaceCard(padded: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(alignment: .center, spacing: 12) {
                                Image(systemName: "brain.head.profile")
                                    .font(.system(size: 15, weight: .medium))
                                    .symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 22)

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        #if arch(x86_64)
                                        Text(TroveL10n.t(
                                            "aistudio.models.vlm_rec_title_v2_intel",
                                            fallback: "直连本机 Ollama（亦兼容 LM Studio）"
                                        ))
                                            .font(.callout.weight(.medium))
                                        #else
                                        Text(TroveL10n.t(
                                            "aistudio.models.vlm_rec_title_v2",
                                            fallback: "直连本机 Ollama（亦兼容 LM Studio · mlx-vlm）"
                                        ))
                                            .font(.callout.weight(.medium))
                                        #endif
                                        AIStatusBadge(TroveL10n.t("aistudio.badge.local_privacy", fallback: "100% 本地隐私"), style: .neutral)
                                    }
                                    Text(TroveL10n.t(
                                        "aistudio.models.vlm_rec_desc_v2",
                                        fallback: "在「设置与存储」即可直连本机 127.0.0.1:11434 Ollama 视觉模型（如 qwen2.5vl / qwen3-vl / gemma3 / llama3.2-vision），绝不上传云端。"
                                    ))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }

                                Spacer(minLength: 8)

                                Button(TroveL10n.t("aistudio.vlm.config_btn", fallback: "配置引擎…")) {
                                    appState.aiStudioTab = .settings
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)

                            let legacyFastVLMBytes = AIModelManager.legacyFastVLMDiskBytes()
                            if legacyFastVLMBytes > 0 {
                                AISurfaceDivider()
                                HStack(alignment: .center, spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2.5) {
                                        HStack(spacing: 6) {
                                            Text("FastVLM 0.5B CoreML (Legacy)")
                                                .font(.callout.weight(.medium))
                                            AIStatusBadge(TroveL10n.t("aistudio.models.legacy_badge", fallback: "已安装 · 可移除"), style: .warning)
                                        }
                                        Text(TroveL10n.f(
                                            "aistudio.models.legacy_desc",
                                            fallback: "已占用 %@ · 已移除旧实验包，建议清理以释放空间",
                                            TroveFormat.formatStorageBytes(
                                                legacyFastVLMBytes,
                                                zeroLabel: TroveL10n.t("aistudio.size_zero_approx", fallback: "约 0 B")
                                            )
                                        ))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 8)
                                    Button(TroveL10n.t("aistudio.models.remove_weights", fallback: "移除权重"), role: .destructive) {
                                        models.removeLegacyFastVLMDirectory()
                                        appState.showToast(TroveL10n.t("aistudio.models.legacy_removed", fallback: "已移除旧实验性 FastVLM 本地权重"))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(models.downloadProgress.isActive)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 11)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    AISectionHeader(TroveL10n.t("aistudio.models.sec_dl", fallback: "下载安全与瘦身设置"))
                    AISurfaceCard(padded: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(alignment: .center, spacing: 12) {
                                Text(TroveL10n.t("aistudio.models.mirror", fallback: "下载源"))
                                    .font(.callout)
                                Spacer(minLength: 8)
                                Picker(TroveL10n.t("aistudio.models.mirror", fallback: "下载源"), selection: $models.mirror) {
                                    ForEach(AIModelMirror.allCases) { mirror in
                                        Text(mirror.conciseLabel).tag(mirror)
                                    }
                                }
                                .labelsHidden()
                                .pickerStyle(.menu)
                                .fixedSize()
                                .accessibilityLabel(TroveL10n.t("aistudio.models.mirror_a11y", fallback: "选择模型下载镜像源"))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)

                            if models.mirror == .custom {
                                let isMirrorURLValid = AIModelManager.isAllowedMirrorBaseURL(models.customMirrorBase)
                                AISurfaceDivider()
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(alignment: .center, spacing: 12) {
                                        Text(TroveL10n.t("aistudio.models.mirror_url", fallback: "镜像地址"))
                                            .font(.callout)
                                        Spacer(minLength: 8)
                                        TextField(
                                            "https://hf-mirror.com",
                                            text: $models.customMirrorBase,
                                            prompt: Text("https://hf-mirror.com")
                                        )
                                        .textFieldStyle(.roundedBorder)
                                        .frame(maxWidth: 320)
                                    }
                                    if !isMirrorURLValid {
                                        HStack(spacing: 5) {
                                            Image(systemName: "exclamationmark.triangle.fill")
                                                .font(.caption2)
                                                .foregroundStyle(.orange)
                                            Text("仅允许 HTTPS 镜像地址（本机 127.0.0.1 / localhost 调试除外），无效或明文 HTTP 地址将被拦截。")
                                                .font(.caption2)
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 11)
                            }

                            AISurfaceDivider()

                            HStack(alignment: .center, spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(TroveL10n.t("aistudio.models.dl_integrity_title", fallback: "HTTP Range 断点续传与下载完整性校验"))
                                        .font(.callout)
                                    Text(
                                        AIModelManager.allPacksHavePinnedSHA256
                                            ? TroveL10n.t(
                                                "aistudio.models.dl_integrity_desc",
                                                fallback: "优先走系统代理（失败自动回退直连），中断保留 .part 分片续传；所有模型均已锁定 SHA-256 强制校验"
                                            )
                                            : "优先走系统代理（失败自动回退直连），中断保留 .part 分片续传；落盘时执行文件结构与体积校验并记录实测 SHA-256（当前模型包尚未锁定固定 SHA-256 摘要）"
                                    )
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                if models.downloadProgress.isActive && models.downloadProgress.resumedFromBytes > 0 {
                                    AIStatusBadge(
                                        TroveL10n.f(
                                            "aistudio.models.resumed_from",
                                            fallback: "已从 %@ 续传",
                                            TroveFormat.formatStorageBytes(models.downloadProgress.resumedFromBytes)
                                        ),
                                        style: .accent
                                    )
                                } else if AIModelManager.allPacksHavePinnedSHA256 {
                                    AIStatusBadge(TroveL10n.t("aistudio.badge.enabled", fallback: "已启用"), style: .active)
                                } else {
                                    AIStatusBadge("仅校验文件结构与大小（待锁定 SHA-256）", style: .neutral)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        }
                    }

                    Text(TroveL10n.t(
                        "aistudio.models.dl_footer",
                        fallback: "支持系统代理优先连接、HTTP Range 断点续传、下载完整性与格式校验（计算并记录 SHA-256，提供固定摘要时强制比对）及 zip-slip 解压防护；CoreML 编译完成后自动清理 raw 临时权重，节省约 50% 本地空间。"
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 2)
                }
            }
            .padding(20)
        }
        .troveSoftTopScrollEdge()
        .onAppear {
            models.refreshStatus()
        }
    }
}

private struct AIModelPackRow: View {
    let pack: AIModelPackSpec
    let isActive: Bool
    let isProminentDownload: Bool
    @ObservedObject var appState: AppState
    @ObservedObject var models: AIModelManager

    @ViewState private var showSpecs = false
    @ViewState private var confirmDelete = false

    private var isReady: Bool {
        models.readyPackIds.contains(pack.id)
    }

    private var isDownloadingThisPack: Bool {
        models.downloadProgress.isActive && models.downloadProgress.packId == pack.id
    }

    private var isQueuedThisPack: Bool {
        models.downloadProgress.isActive && models.queuedPackIds.contains(pack.id)
    }

    private var diskBytes: Int64 {
        models.packDiskBytes[pack.id] ?? 0
    }

    private var partialBytes: Int64 {
        models.partialDownloadBytes(for: pack.id)
    }

    private var sizeCaption: String {
        if isReady && diskBytes > 0 {
            return TroveL10n.f("aistudio.pack.used_size", fallback: "已占用 %@", TroveFormat.formatStorageBytes(diskBytes))
        }
        if !isReady && partialBytes > 0 {
            return TroveL10n.f(
                "aistudio.pack.partial_size",
                fallback: "%@ · 已缓存 %@ 可续传",
                pack.approxSizeText,
                TroveFormat.formatStorageBytes(partialBytes)
            )
        }
        return pack.approxSizeText
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(pack.displayName)
                            .font(.callout.weight(.medium))

                        if pack.recommended {
                            AIStatusBadge(TroveL10n.t("aistudio.badge.rec", fallback: "推荐"), style: .accent)
                        }

                        if pack.capability == .vlm {
                            AIStatusBadge(TroveL10n.t("aistudio.badge.local_privacy", fallback: "100% 本地隐私"), style: .neutral)
                        }

                        if !pack.commercialOK {
                            AIStatusBadge(TroveL10n.t("aistudio.badge.noncomm", fallback: "非商用"), style: .neutral)
                        }

                        if !isReady && !isDownloadingThisPack && partialBytes > 0 {
                            AIStatusBadge(TroveL10n.t("aistudio.badge.resumable", fallback: "可续传"), style: .accent)
                        }
                    }

                    Text("\(pack.conciseDescription) · \(sizeCaption)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    trailingControl

                    Menu {
                        Button(TroveL10n.t("aistudio.pack.import_local", fallback: "本地导入…")) {
                            pickLocalFolder(for: pack.id)
                        }
                        .disabled(models.downloadProgress.isActive)

                        Button(
                            showSpecs
                                ? TroveL10n.t("aistudio.pack.hide_specs", fallback: "隐藏技术规格")
                                : TroveL10n.t("aistudio.pack.show_specs", fallback: "查看技术规格")
                        ) {
                            withAnimation(.easeOut(duration: 0.16)) {
                                showSpecs.toggle()
                            }
                        }

                        if isReady {
                            Divider()
                            Button(TroveL10n.t("aistudio.pack.delete", fallback: "删除模型"), role: .destructive) {
                                confirmDelete = true
                            }
                            .disabled(models.downloadProgress.isActive)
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
                    .help(TroveL10n.t("aistudio.pack.more_help", fallback: "更多选项与本地导入"))
                    .accessibilityLabel(TroveL10n.f("aistudio.pack.more_a11y", fallback: "更多选项：%@", pack.displayName))
                }
            }

            if showSpecs {
                VStack(alignment: .leading, spacing: 3) {
                    Text(TroveL10n.f("aistudio.pack.spec_license", fallback: "开源协议：%@", pack.licenseSummary))
                    Text(TroveL10n.f("aistudio.pack.spec_repo", fallback: "模型仓库：%@", pack.repoId))
                    Text(TroveL10n.f("aistudio.pack.spec_tech", fallback: "技术规格：%@", pack.technicalSpecsSummary))
                    #if arch(x86_64)
                    Text(
                        pack.isLocalPrivacyOnly
                            ? TroveL10n.t("aistudio.pack.spec_privacy_local_intel", fallback: "隐私属性：100% 本机 Mac 离线推理，无云端传输")
                            : TroveL10n.t("aistudio.pack.spec_privacy_cloud", fallback: "隐私属性：可选云端")
                    )
                    #else
                    Text(
                        pack.isLocalPrivacyOnly
                            ? TroveL10n.t("aistudio.pack.spec_privacy_local", fallback: "隐私属性：100% 本机 Apple Silicon 离线推理，无云端传输")
                            : TroveL10n.t("aistudio.pack.spec_privacy_cloud", fallback: "隐私属性：可选云端")
                    )
                    #endif
                    Text(
                        pack.hasPinnedSHA256
                            ? "完整性校验：已锁定 SHA-256 摘要强制比对"
                            : "完整性校验：仅校验文件结构与体积（暂未锁定固定 SHA-256 摘要）"
                    )
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    Color.primary.opacity(0.035),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }
        }
        .alert(
            TroveL10n.f("aistudio.pack.del_title", fallback: "确定删除「%@」？", pack.displayName),
            isPresented: $confirmDelete
        ) {
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
            Button(TroveL10n.t("action.delete", fallback: "删除"), role: .destructive) {
                models.deletePack(pack.id)
                appState.showToast(TroveL10n.t("aistudio.pack.del_toast", fallback: "已删除本地模型"))
            }
        } message: {
            Text(TroveL10n.t("aistudio.pack.del_msg", fallback: "删除后将释放本地磁盘空间，后续可随时重新下载。"))
        }
    }

    @ViewBuilder
    private var trailingControl: some View {
        if isReady {
            if isActive {
                AIStatusBadge(TroveL10n.t("aistudio.pack.in_use", fallback: "使用中"), style: .active)
            } else {
                Button(TroveL10n.t("aistudio.pack.use", fallback: "切换使用")) {
                    switch pack.capability {
                    case .face:
                        models.activeFacePackId = pack.id
                        if appState.faceEngine.scannedItemsCount > 0 || appState.faceEngine.totalFaces > 0 {
                            appState.showToast(TroveL10n.f(
                                "aistudio.pack.switched_face",
                                fallback: "已切换至「%@」，重新识别人物后生效",
                                pack.displayName
                            ))
                        }
                    case .semantic:
                        models.activeSemanticPackId = pack.id
                        if appState.semanticEngine.indexedCount > 0 {
                            appState.showToast(TroveL10n.f(
                                "aistudio.pack.switched_sem",
                                fallback: "已切换至「%@」，重新建立索引后生效",
                                pack.displayName
                            ))
                        }
                    case .vlm, .textEmbed, .speech, .audio, .runtime:
                        break
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        } else if isDownloadingThisPack {
            AIStatusBadge(TroveL10n.t("aistudio.pack.installing", fallback: "安装中…"), style: .accent)
        } else if isQueuedThisPack {
            AIStatusBadge(TroveL10n.t("aistudio.pack.queued", fallback: "排队中"), style: .neutral)
        } else if isProminentDownload {
            Button(
                partialBytes > 0
                    ? TroveL10n.t("aistudio.pack.resume_dl", fallback: "继续下载")
                    : TroveL10n.t("aistudio.pack.download", fallback: "下载")
            ) {
                models.startInstall(packId: pack.id)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(models.downloadProgress.isActive)
        } else {
            Button(
                partialBytes > 0
                    ? TroveL10n.t("aistudio.pack.resume_dl", fallback: "继续下载")
                    : TroveL10n.t("aistudio.pack.download", fallback: "下载")
            ) {
                models.startInstall(packId: pack.id)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(models.downloadProgress.isActive)
        }
    }

    private func pickLocalFolder(for packId: String) {
        if let url = TroveFilePanel.chooseDirectory(
            message: TroveL10n.t("aistudio.pack.import_panel_msg", fallback: "选择包含本地模型文件与词表文件的文件夹"),
            prompt: TroveL10n.t("aistudio.pack.import_btn", fallback: "导入"),
            canCreateDirectories: false
        ) {
            models.startImportLocalFolder(packId: packId, sourceDir: url, appState: appState) { result in
                if appState.showAIStudioSheet {
                    switch result {
                    case .success:
                        appState.showToast(TroveL10n.t("aistudio.pack.import_ok", fallback: "本地模型导入完成"))
                    case .failure(let error):
                        appState.showToast(TroveL10n.f("aistudio.pack.import_err", fallback: "导入失败：%@", error.localizedDescription))
                    }
                }
            }
        }
    }
}

// MARK: - Tab 3: Settings & Storage ("设置与存储")

private struct AIStudioSettingsTab: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var models: AIModelManager
    @ObservedObject private var semantic: SemanticSearchEngine
    @ObservedObject private var face: FaceRecognitionEngine
    @ObservedObject private var vision: VisionIntelligence
    @ObservedObject private var scheduler: TroveBackgroundScheduler
    @ObservedObject private var vlm: LocalVLMHub
    @ObservedObject private var culling: SmartCullingEngine

    @ViewState private var showFaceParams = false
    @ViewState private var vlmTestStatus: String? = nil
    @ViewState private var vlmTestOK: Bool = false

    @ViewState private var semanticBytes: Int64 = 0
    @ViewState private var faceBytes: Int64 = 0
    @ViewState private var ocrBytes: Int64 = 0
    @ViewState private var visionBytes: Int64 = 0
    @ViewState private var cullingBytes: Int64 = 0
    @ViewState private var vlmBytes: Int64 = 0
    @ViewState private var transcriptBytes: Int64 = 0
    @ViewState private var transcriptFileCount: Int = 0

    @ViewState private var confirmClearAll = false
    @ViewState private var confirmClearSemantic = false
    @ViewState private var confirmClearFace = false
    @ViewState private var confirmClearOCR = false
    @ViewState private var confirmClearVision = false
    @ViewState private var confirmClearCulling = false
    @ViewState private var confirmClearVLM = false
    @ViewState private var confirmClearTranscripts = false

    init(appState: AppState) {
        self.appState = appState
        self._models = ObservedObject(wrappedValue: appState.aiModels)
        self._semantic = ObservedObject(wrappedValue: appState.semanticEngine)
        self._face = ObservedObject(wrappedValue: appState.faceEngine)
        self._vision = ObservedObject(wrappedValue: appState.vision)
        self._scheduler = ObservedObject(wrappedValue: TroveBackgroundScheduler.shared)
        self._vlm = ObservedObject(wrappedValue: LocalVLMHub.shared)
        self._culling = ObservedObject(wrappedValue: SmartCullingEngine.shared)
    }

    private var modelTotalBytes: Int64 {
        models.packDiskBytes.values.reduce(0, +)
    }

    private var totalLibraryCacheBytes: Int64 {
        semanticBytes + faceBytes + ocrBytes + visionBytes + cullingBytes + vlmBytes
    }

    private var hasAnyLibraryCache: Bool {
        totalLibraryCacheBytes > 0
            || semantic.indexedCount > 0
            || face.totalFaces > 0
            || face.scannedItemsCount > 0
            || !appState.extendedMeta.ocrCache.isEmpty
            || vision.indexedPrintCount > 0
            || culling.analyzedCount > 0
            || vlm.enrichedCount > 0
    }

    private var storageTaskKey: String {
        "\(appState.libraryPath)|\(semantic.indexedCount)|\(face.totalFaces)|\(face.scannedItemsCount)|\(appState.extendedMeta.ocrCache.count)|\(vision.indexedPrintCount)|\(culling.analyzedCount)|\(vlm.enrichedCount)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                thermalAndSchedulerSection
                localVLMConfigSection
                MCPSettingsSection(appState: appState)
                preferencesSection
                storageSection
            }
            .padding(20)
        }
        .troveSoftTopScrollEdge()
        .onAppear {
            models.refreshStatus()
            scheduler.refreshSystemPowerAndThermalState()
        }
        .task(id: storageTaskKey) {
            await refreshLibraryCacheSizes()
        }
        .alert(TroveL10n.t("aistudio.clear_all.title", fallback: "确定清空当前资源库的全部智能缓存？"), isPresented: $confirmClearAll) {
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
            Button(TroveL10n.t("aistudio.clear_all", fallback: "全部清空"), role: .destructive) {
                semantic.clearIndex()
                face.clearCache(appState: appState)
                appState.extendedMeta.clearOCRCache(lib: appState.libHandle)
                vision.clearFeaturePrints()
                culling.clearCache()
                vlm.clearCache()
                semanticBytes = 0
                faceBytes = 0
                ocrBytes = 0
                visionBytes = 0
                cullingBytes = 0
                vlmBytes = 0
                appState.showToast(TroveL10n.t("aistudio.clear_all.toast", fallback: "已清空当前资源库的全部智能缓存"))
            }
        } message: {
            Text(TroveL10n.t(
                "aistudio.clear_all.msg",
                fallback: "将移除当前库的语义索引、人脸分组与已命名记录、图内文字缓存、离线视觉特征、AI 审片评分与 Local VLM 描述，绝不影响原始素材文件。"
            ))
        }
        .alert(TroveL10n.t("aistudio.clear_sem.title", fallback: "确定清空当前库的语义索引？"), isPresented: $confirmClearSemantic) {
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
            Button(TroveL10n.t("aistudio.clear", fallback: "清空"), role: .destructive) {
                semantic.clearIndex()
                semanticBytes = 0
                appState.showToast(TroveL10n.t("aistudio.clear_sem.toast", fallback: "已清空语义索引"))
            }
        } message: {
            Text(TroveL10n.t("aistudio.clear_sem.msg", fallback: "仅移除本地语义向量数据，不会影响资源库中的原始素材。"))
        }
        .alert(TroveL10n.t("aistudio.clear_face.title", fallback: "确定清空当前库的人物与头像缓存？"), isPresented: $confirmClearFace) {
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
            Button(TroveL10n.t("aistudio.clear", fallback: "清空"), role: .destructive) {
                face.clearCache(appState: appState)
                faceBytes = 0
                appState.showToast(TroveL10n.t("aistudio.clear_face.toast", fallback: "已清空人物与头像缓存"))
            }
        } message: {
            Text(TroveL10n.t("aistudio.clear_face.msg", fallback: "将移除本地人脸索引、人物分组与已命名记录，不会影响资源库中的原始素材。"))
        }
        .alert(TroveL10n.t("aistudio.clear_ocr.title", fallback: "确定清空当前库的图片文字 (OCR) 缓存？"), isPresented: $confirmClearOCR) {
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
            Button(TroveL10n.t("aistudio.clear", fallback: "清空"), role: .destructive) {
                appState.extendedMeta.clearOCRCache(lib: appState.libHandle)
                ocrBytes = 0
                appState.showToast(TroveL10n.t("aistudio.clear_ocr.toast", fallback: "已清空图片文字缓存"))
            }
        } message: {
            Text(TroveL10n.t("aistudio.clear_ocr.msg", fallback: "清空后搜索栏将不再匹配图内文字，后续可随时重新扫描。"))
        }
        .alert(TroveL10n.t("aistudio.clear_vis.title", fallback: "确定清空当前库的离线视觉特征？"), isPresented: $confirmClearVision) {
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
            Button(TroveL10n.t("aistudio.clear", fallback: "清空"), role: .destructive) {
                vision.clearFeaturePrints()
                visionBytes = 0
                appState.showToast(TroveL10n.t("aistudio.clear_vis.toast", fallback: "已清空离线视觉特征"))
            }
        } message: {
            Text(TroveL10n.t("aistudio.clear_vis.msg", fallback: "仅移除 FeaturePrint Rev 2 二进制特征缓存，不影响原始素材或语义索引。"))
        }
        .alert(TroveL10n.t("aistudio.clear_cull.title", fallback: "确定清空当前库的 AI 辅助审片缓存？"), isPresented: $confirmClearCulling) {
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
            Button(TroveL10n.t("aistudio.clear", fallback: "清空"), role: .destructive) {
                culling.clearCache()
                cullingBytes = 0
                appState.showToast(TroveL10n.t("aistudio.clear_cull.toast", fallback: "已清空 AI 辅助审片缓存"))
            }
        } message: {
            Text(TroveL10n.t("aistudio.clear_cull.msg", fallback: "仅移除美学、清晰度与闭眼评估缓存，不影响已标记的精选/淘汰审片结果。"))
        }
        .alert(TroveL10n.t("aistudio.clear_vlm.title", fallback: "确定清空当前库的 Local VLM 描述缓存？"), isPresented: $confirmClearVLM) {
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
            Button(TroveL10n.t("aistudio.clear", fallback: "清空"), role: .destructive) {
                vlm.clearCache()
                vlmBytes = 0
                appState.showToast(TroveL10n.t("aistudio.clear_vlm.toast", fallback: "已清空 Local VLM 描述缓存"))
            }
        } message: {
            Text(TroveL10n.t("aistudio.clear_vlm.msg", fallback: "仅移除本地 VLM 生成的结构化画面描述，不会删除你手工添加的标签与注释。"))
        }
        .alert(TroveL10n.t("aistudio.clear_tr.title", fallback: "确定清空音频语音转写缓存？"), isPresented: $confirmClearTranscripts) {
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
            Button(TroveL10n.t("aistudio.clear", fallback: "清空"), role: .destructive) {
                AudioIntelligence.clearTranscriptsCache()
                transcriptBytes = 0
                transcriptFileCount = 0
                appState.showToast(TroveL10n.t("aistudio.clear_tr.toast", fallback: "已清空音频语音转写缓存"))
            }
        } message: {
            Text(TroveL10n.t(
                "aistudio.clear_tr.msg",
                fallback: "将清空应用数据目录（thumbcache/transcripts）下的端侧语音转写与声学标签缓存，不会修改任何原始音频或视频文件。"
            ))
        }
    }

    // MARK: - Section 1: Background Thermal Control & Auto Incremental Enqueue

    private var thermalAndSchedulerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            AISectionHeader(TroveL10n.t("aistudio.sched.sec", fallback: "后台热控与自动增量调度")) {
                HStack(spacing: 6) {
                    AIStatusBadge(
                        scheduler.thermalStateDisplayLabel,
                        style: scheduler.throttleLevel == .paused ? .warning : (scheduler.throttleLevel == .elevated ? .accent : .active)
                    )
                    if scheduler.isLowPowerMode {
                        AIStatusBadge(TroveL10n.t("aistudio.sched.low_power_badge", fallback: "低电量模式"), style: .warning)
                    }
                }
            }

            AISurfaceCard(padded: false) {
                VStack(alignment: .leading, spacing: 0) {
                    Toggle(isOn: $scheduler.autoPauseOnThermalPressure) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(TroveL10n.t("aistudio.sched.thermal_title", fallback: "高热状态 (.serious / .critical) 自动暂停后台 AI"))
                                .font(.callout)
                            #if arch(x86_64)
                            Text(TroveL10n.t("aistudio.sched.thermal_desc_intel", fallback: "实时监听 Mac 温度状态，过热时自动暂停并在降温后恢复"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            #else
                            Text(TroveL10n.t("aistudio.sched.thermal_desc", fallback: "实时监听 Apple Silicon 温度状态，过热时自动暂停并在降温后恢复"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            #endif
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .accessibilityLabel(TroveL10n.t("aistudio.sched.thermal_a11y", fallback: "高热状态自动暂停后台 AI"))

                    AISurfaceDivider()

                    Toggle(isOn: $scheduler.throttleDuringLowPower) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(TroveL10n.t("aistudio.sched.lpm_title", fallback: "低电量模式下限制后台并发"))
                                .font(.callout)
                            Text(TroveL10n.t("aistudio.sched.lpm_desc", fallback: "开启低电量模式时降为单路节流，显著延长续航"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .accessibilityLabel(TroveL10n.t("aistudio.sched.lpm_a11y", fallback: "低电量模式限制后台并发"))

                    AISurfaceDivider()

                    Toggle(isOn: $scheduler.throttleDuringInteraction) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(TroveL10n.t("aistudio.sched.interact_title", fallback: "120Hz 滚动与缩放交互期间自动让路"))
                                .font(.callout)
                            #if arch(x86_64)
                            Text(TroveL10n.t("aistudio.sched.interact_desc_intel", fallback: "交互期间自动降低后台 CoreML 并发，避免争抢 Metal 渲染队列"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            #else
                            Text(TroveL10n.t("aistudio.sched.interact_desc", fallback: "CoreML 优先调度至 ANE，避免争抢 Metal 渲染队列"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            #endif
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .accessibilityLabel(TroveL10n.t("aistudio.sched.interact_a11y", fallback: "交互滚动期自动限速后台 AI"))

                    AISurfaceDivider()

                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(isOn: $scheduler.autoEnqueueAfterIngest) {
                            VStack(alignment: .leading, spacing: 1.5) {
                                Text(TroveL10n.t("aistudio.sched.enqueue_title", fallback: "导入 / Watch / 浏览器采集后自动增量入队"))
                                    .font(.callout.weight(.medium))
                                Text(TroveL10n.t("aistudio.sched.enqueue_desc", fallback: "新素材入库后自动防抖并触发选中的增量索引任务"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel(TroveL10n.t("aistudio.sched.enqueue_a11y", fallback: "导入和采集后自动增量入队开关"))

                        if scheduler.autoEnqueueAfterIngest {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 16) {
                                    Toggle(TroveL10n.t("aistudio.sched.opt_ocr", fallback: "图内文字 (OCR)"), isOn: $scheduler.autoEnqueueOCR)
                                        .toggleStyle(.checkbox)
                                    Toggle(TroveL10n.t("aistudio.sched.opt_sem", fallback: "画面语义索引（仅已装模型）"), isOn: $scheduler.autoEnqueueSemantic)
                                        .toggleStyle(.checkbox)
                                }
                                HStack(spacing: 16) {
                                    Toggle(TroveL10n.t("aistudio.sched.opt_face", fallback: "人物人脸检测（仅已装模型）"), isOn: $scheduler.autoEnqueueFace)
                                        .toggleStyle(.checkbox)
                                    Toggle(TroveL10n.t("aistudio.sched.opt_cull", fallback: "AI 辅助审片"), isOn: $scheduler.autoEnqueueSmartCulling)
                                        .toggleStyle(.checkbox)
                                }
                                HStack(spacing: 16) {
                                    Toggle(TroveL10n.t("aistudio.sched.opt_vidkf", fallback: "视频切点关键帧（闲时）"), isOn: $scheduler.autoEnqueueVideoKeyframes)
                                        .toggleStyle(.checkbox)
                                    Toggle(TroveL10n.t("aistudio.sched.opt_vlm", fallback: "Local VLM 理解（闲时）"), isOn: $scheduler.autoEnqueueLocalVLM)
                                        .toggleStyle(.checkbox)
                                }
                            }
                            .font(.caption)
                            .padding(.leading, 22)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
        }
    }

    // MARK: - Section 2: Local VLM Engine Configuration

    private var localVLMConfigSection: some View {
        let isLoopbackSafe = LocalVLMHub.isStrictlyLoopbackURL(vlm.effectiveEndpoint)

        return VStack(alignment: .leading, spacing: 8) {
            #if arch(x86_64)
            AISectionHeader(
                TroveL10n.t("aistudio.vlmcfg.sec", fallback: "Local VLM 引擎配置"),
                subtitle: TroveL10n.t(
                    "aistudio.vlmcfg.sec_sub_v2_intel",
                    fallback: "聚焦本机 Ollama（127.0.0.1:11434），亦支持 LM Studio 回环服务，零云端上传（mlx-vlm 仅限 Apple Silicon）"
                )
            )
            #else
            AISectionHeader(
                TroveL10n.t("aistudio.vlmcfg.sec", fallback: "Local VLM 引擎配置"),
                subtitle: TroveL10n.t(
                    "aistudio.vlmcfg.sec_sub_v2",
                    fallback: "聚焦本机 Ollama（127.0.0.1:11434），亦支持 LM Studio 与 mlx-vlm 回环服务，零云端上传"
                )
            )
            #endif
            AISurfaceCard(padded: false) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 12) {
                        Text(TroveL10n.t("aistudio.vlmcfg.backend", fallback: "推理后端"))
                            .font(.callout)
                        Spacer(minLength: 8)
                        Picker(TroveL10n.t("aistudio.vlmcfg.backend", fallback: "推理后端"), selection: $vlm.backend) {
                            #if arch(x86_64)
                            ForEach(LocalVLMBackend.allCases.filter { $0 != .mlxVLM || vlm.backend == .mlxVLM }) { bk in
                                if bk == .mlxVLM {
                                    Text(TroveL10n.t("aistudio.vlmcfg.mlx_apple_silicon_only", fallback: "mlx-vlm（仅限 Apple Silicon）"))
                                        .tag(bk)
                                } else {
                                    Text(bk.label).tag(bk)
                                }
                            }
                            #else
                            ForEach(LocalVLMBackend.allCases) { bk in
                                Text(bk.label).tag(bk)
                            }
                            #endif
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: 330)
                        .accessibilityLabel(TroveL10n.t("aistudio.vlmcfg.backend_a11y", fallback: "选择 Local VLM 推理后端"))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                    AISurfaceDivider()

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Text(TroveL10n.t("aistudio.vlmcfg.endpoint", fallback: "本机端点"))
                                .font(.callout)
                            TextField(vlm.backend.defaultBaseURL, text: $vlm.customEndpoint)
                                .textFieldStyle(.roundedBorder)
                                .font(.callout.monospaced())
                                .accessibilityLabel(TroveL10n.t("aistudio.vlmcfg.endpoint_a11y", fallback: "Local VLM 本机回环服务地址"))

                            AIStatusBadge(
                                isLoopbackSafe
                                    ? TroveL10n.t("aistudio.vlmcfg.loopback_ok", fallback: "回环安全")
                                    : TroveL10n.t("aistudio.vlmcfg.loopback_blocked", fallback: "非本机已拦截"),
                                style: isLoopbackSafe ? .active : .warning
                            )
                        }

                        HStack(spacing: 8) {
                            Text(TroveL10n.t("aistudio.vlmcfg.model", fallback: "视觉模型"))
                                .font(.callout)

                            TextField(
                                TroveL10n.t("aistudio.vlmcfg.model_ph", fallback: "输入模型名，如 qwen2.5vl / qwen3-vl / gemma3"),
                                text: $vlm.selectedModelName
                            )
                                .textFieldStyle(.roundedBorder)
                                .font(.callout.monospaced())
                                .accessibilityLabel(TroveL10n.t("aistudio.vlmcfg.model_a11y", fallback: "自定义或已选 Local VLM 模型名称"))

                            if !vlm.availableModels.isEmpty {
                                Menu {
                                    ForEach(vlm.availableModels, id: \.self) { m in
                                        Button {
                                            vlm.selectedModelName = m
                                        } label: {
                                            HStack {
                                                Text(m)
                                                if vlm.selectedModelName == m {
                                                    Image(systemName: "checkmark")
                                                }
                                            }
                                        }
                                    }
                                } label: {
                                    Text(TroveL10n.f("aistudio.vlmcfg.found", fallback: "已发现 (%d)", vlm.availableModels.count))
                                        .font(.caption)
                                }
                                .menuStyle(.button)
                                .controlSize(.small)
                                .fixedSize()
                                .help(TroveL10n.t(
                                    "aistudio.vlmcfg.found_help",
                                    fallback: "从本机探测到的模型中快速选择，也可在左侧输入框自由填写自定义模型名"
                                ))
                            }

                            Button {
                                Task {
                                    _ = await vlm.probeLocalServers()
                                    vlmTestStatus = vlm.lastStatusMessage
                                    vlmTestOK = vlm.discoveredServers.contains(where: \.isReachable)
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    if vlm.isProbing { ProgressView().controlSize(.mini) }
                                    Text(TroveL10n.t("aistudio.vlmcfg.probe", fallback: "探测服务"))
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize()
                            .disabled(vlm.isProbing)
                            #if arch(x86_64)
                            .accessibilityLabel(TroveL10n.t("aistudio.vlmcfg.probe_a11y_intel", fallback: "自动探测本机 Ollama 和 LM Studio 服务"))
                            #else
                            .accessibilityLabel(TroveL10n.t("aistudio.vlmcfg.probe_a11y", fallback: "自动探测本机 Ollama、LM Studio 和 mlx-vlm 服务"))
                            #endif

                            Button(TroveL10n.t("aistudio.vlmcfg.test", fallback: "测试连接")) {
                                Task {
                                    let res = await vlm.testCurrentConfiguration()
                                    vlmTestOK = res.ok
                                    vlmTestStatus = res.message
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .fixedSize()
                            .disabled(vlm.isProbing || !isLoopbackSafe)
                            .accessibilityLabel(TroveL10n.t("aistudio.vlmcfg.test_a11y", fallback: "测试当前 Local VLM 服务连接"))
                        }

                        if !vlm.discoveredServers.isEmpty {
                            HStack(spacing: 6) {
                                ForEach(vlm.discoveredServers) { srv in
                                    Button {
                                        vlm.applyDiscoveredServer(srv)
                                    } label: {
                                        AIStatusBadge(
                                            srv.isReachable
                                                ? TroveL10n.f(
                                                    "aistudio.vlmcfg.srv_models",
                                                    fallback: "%@: %d 模型",
                                                    srv.backend.shortLabel,
                                                    srv.models.count
                                                )
                                                : TroveL10n.f(
                                                    "aistudio.vlmcfg.srv_offline",
                                                    fallback: "%@: 未运行",
                                                    srv.backend.shortLabel
                                                ),
                                            style: srv.isReachable ? .active : .neutral
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                    if let status = vlmTestStatus, !status.isEmpty {
                        AISurfaceDivider()
                        HStack(spacing: 6) {
                            Image(systemName: vlmTestOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(vlmTestOK ? .green : .orange)
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    }

                    AISurfaceDivider()

                    Toggle(isOn: $vlm.writeShadowTagsOnEnrich) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(TroveL10n.t("aistudio.vlmcfg.shadow_title", fallback: "分析后自动写入独立 Shadow Tags"))
                                .font(.callout)
                            Text(TroveL10n.t("aistudio.vlmcfg.shadow_desc", fallback: "单独用于语义与检索扩展，绝不修改或污染你的手工标签"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
        }
    }

    // MARK: - Section 3: Preferences

    private var preferencesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            AISectionHeader(TroveL10n.t("aistudio.pref.sec", fallback: "搜索与识别偏好"))
            AISurfaceCard(padded: false) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(TroveL10n.t("aistudio.pref.sem_range", fallback: "默认语义匹配范围"))
                                .font(.callout.weight(.medium))
                            Text(TroveL10n.t("aistudio.pref.sem_range_desc", fallback: "控制语义搜图的默认宽松度，也可在搜索栏临时切换"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 10)
                        Picker(
                            TroveL10n.t("aistudio.pref.sem_range", fallback: "默认语义匹配范围"),
                            selection: $appState.semanticSensitivity
                        ) {
                            ForEach(SemanticSensitivity.allCases) { sensitivity in
                                Text(sensitivity.label).tag(sensitivity)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .fixedSize()
                        .accessibilityLabel(TroveL10n.t("aistudio.pref.sem_range", fallback: "默认语义匹配范围"))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)

                    AISurfaceDivider()

                    faceParametersRow
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)

                    AISurfaceDivider()

                    offlineFeaturePrintRow
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                }
            }
        }
    }

    private var faceParametersRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    showFaceParams.toggle()
                }
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: showFaceParams ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 12)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(TroveL10n.t("aistudio.pref.face_title", fallback: "人物识别参数"))
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                        Text(TroveL10n.t("aistudio.pref.face_desc", fallback: "也可在「人物」页右上角实时调整"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("aistudio.pref.face_toggle_a11y", fallback: "展开或折叠人物识别参数"))

            if showFaceParams {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text(TroveL10n.t("aistudio.pref.cluster_sens", fallback: "聚类灵敏度"))
                                .font(.callout)
                            Text(String(format: "%.2f", face.clusterThreshold))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(TroveL10n.t("aistudio.reset_default", fallback: "恢复默认")) {
                                face.clusterThreshold = 0.48
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .disabled(abs(face.clusterThreshold - 0.48) < 0.005)

                            Button(TroveL10n.t("aistudio.pref.recluster", fallback: "立即重聚类")) {
                                face.recluster(threshold: face.clusterThreshold, appState: appState)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(face.totalFaces == 0)
                        }

                        Slider(value: $face.clusterThreshold, in: 0.36...0.64, step: 0.01)
                            .controlSize(.small)
                            .accessibilityLabel(TroveL10n.t("aistudio.pref.cluster_a11y", fallback: "人物聚类灵敏度"))

                        HStack {
                            Text(TroveL10n.t("aistudio.pref.looser", fallback: "更宽松"))
                            Spacer()
                            Text(TroveL10n.t("aistudio.pref.stricter", fallback: "更严格"))
                        }
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text(TroveL10n.t("aistudio.pref.min_quality", fallback: "最小人脸清晰度"))
                                .font(.callout)
                            Text("\(Int((face.minQuality * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(TroveL10n.t("aistudio.reset_default", fallback: "恢复默认")) {
                                face.minQuality = 0.28
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .disabled(abs(face.minQuality - 0.28) < 0.005)
                        }

                        Slider(value: $face.minQuality, in: 0.15...0.55, step: 0.05)
                            .controlSize(.small)
                            .accessibilityLabel(TroveL10n.t("aistudio.pref.min_quality", fallback: "最小人脸清晰度"))

                        HStack {
                            Text(TroveL10n.t("aistudio.pref.keep_more", fallback: "保留更多"))
                            Spacer()
                            Text(TroveL10n.t("aistudio.pref.sharp_only", fallback: "仅清晰人像"))
                        }
                        .font(.caption2)
                        .foregroundStyle(.tertiary)

                        Text(TroveL10n.t("aistudio.pref.quality_note", fallback: "调整后在下次扫描或重新识别时生效。"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 20)
                .padding(.top, 2)
            }
        }
    }

    private var offlineFeaturePrintRow: some View {
        let hasLib = appState.libHandle != nil

        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: "eye")
                .font(.system(size: 15, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(vision.isIndexingVision ? Color.accentColor : Color.secondary)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(TroveL10n.t("aistudio.fp.title", fallback: "无模型视觉特征 (FeaturePrint Rev 2)"))
                        .font(.callout.weight(.medium))
                    AIStatusBadge(TroveL10n.t("aistudio.fp.badge", fallback: "紧凑二进制"), style: .neutral)
                }
                Text(TroveL10n.t(
                    "aistudio.fp.desc",
                    fallback: "支持多维视觉雷达的构图维度，及未安装语义模型时的零下载相似检索兜底"
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if vision.isIndexingVision {
                    Text(
                        vision.visionTotalCandidates > 0
                            ? TroveL10n.f(
                                "aistudio.fp.progress",
                                fallback: "正在构建 %@ / %@ 项",
                                TroveFormat.count(vision.visionProcessedCount),
                                TroveFormat.count(vision.visionTotalCandidates)
                            )
                            : TroveL10n.t("aistudio.fp.preparing", fallback: "正在准备构建…")
                    )
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                } else if hasLib {
                    Text(TroveL10n.f(
                        "aistudio.fp.cached",
                        fallback: "已缓存 %@ 项视觉特征",
                        TroveFormat.count(vision.indexedPrintCount)
                    ))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 10)

            HStack(spacing: 8) {
                if vision.isIndexingVision {
                    Button(TroveL10n.t("common.pause", fallback: "暂停")) {
                        vision.cancelFeaturePrints()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button(TroveL10n.t("aistudio.fp.build_all", fallback: "全库构建")) {
                        vision.indexFeaturePrints(appState: appState, allLibrary: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!hasLib)
                }

                Menu {
                    Button(TroveL10n.t("aistudio.fp.build_view", fallback: "仅构建当前视图")) {
                        vision.indexFeaturePrints(appState: appState, allLibrary: false)
                    }
                    .disabled(!hasLib || vision.isIndexingVision)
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
                .help(TroveL10n.t("aistudio.fp.more_help", fallback: "更多离线视觉特征选项"))
                .accessibilityLabel(TroveL10n.t("aistudio.fp.more_help", fallback: "更多离线视觉特征选项"))
            }
        }
    }

    // MARK: - Section 5: Storage

    private var storageSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            AISectionHeader(TroveL10n.t("aistudio.store.sec", fallback: "本机存储空间"))

            AISurfaceCard(padded: false) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(TroveL10n.t("aistudio.store.models_title", fallback: "共享模型文件"))
                                .font(.callout.weight(.medium))
                            Text(TroveL10n.t(
                                "aistudio.store.models_desc",
                                fallback: "所有资源库共用，保存于应用本地支持目录（编译后已自动清理临时权重）"
                            ))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 8)

                        Text(TroveFormat.formatStorageBytes(
                            modelTotalBytes,
                            zeroLabel: TroveL10n.t("aistudio.store.unused", fallback: "未占用")
                        ))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)

                        Button(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示")) {
                            NSWorkspace.shared.activateFileViewerSelecting([AIModelManager.modelsRootDir])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)

                    let legacyFastVLMBytes = AIModelManager.legacyFastVLMDiskBytes()
                    if legacyFastVLMBytes > 0 {
                        AISurfaceDivider()
                        HStack(alignment: .center, spacing: 10) {
                            Image(systemName: "externaldrive.badge.xmark")
                                .font(.system(size: 14, weight: .medium))
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(.orange)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(TroveL10n.t("aistudio.store.fastvlm_title", fallback: "旧版实验性 FastVLM 0.5B 残留权重"))
                                    .font(.callout)
                                Text(TroveL10n.t("aistudio.store.fastvlm_desc", fallback: "该旧实验包已移除，可随时删除以释放磁盘空间"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Text(TroveFormat.formatStorageBytes(legacyFastVLMBytes, zeroLabel: "0 B"))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 56, alignment: .trailing)
                            Button(TroveL10n.t("aistudio.remove", fallback: "移除"), role: .destructive) {
                                models.removeLegacyFastVLMDirectory()
                                appState.showToast(TroveL10n.t("aistudio.store.fastvlm_removed", fallback: "已移除旧实验性 FastVLM 权重"))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(models.downloadProgress.isActive)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }

                    AISurfaceDivider()

                    storageItemRow(
                        symbol: "captions.bubble",
                        title: TroveL10n.t("aistudio.store.tr_title", fallback: "音频语音转写缓存"),
                        detail: transcriptFileCount > 0
                            ? TroveL10n.f(
                                "aistudio.store.tr_cached",
                                fallback: "已缓存 %@ 条音视频转写与声学标签（thumbcache/transcripts）",
                                TroveFormat.count(transcriptFileCount)
                            )
                            : TroveL10n.t("aistudio.store.tr_empty", fallback: "暂无转写缓存（thumbcache/transcripts）"),
                        bytes: transcriptBytes,
                        isDisabled: transcriptFileCount == 0 && transcriptBytes == 0
                    ) {
                        confirmClearTranscripts = true
                    }
                }
            }

            AISurfaceCard(padded: false) {
                if appState.libHandle == nil {
                    HStack(spacing: 10) {
                        Image(systemName: "internaldrive")
                            .font(.system(size: 14))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.secondary)
                            .frame(width: 20)
                        Text(TroveL10n.t("aistudio.store.no_lib", fallback: "未打开资源库，打开后可查看与清理当前库的派生缓存。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(TroveL10n.t("aistudio.store.lib_title", fallback: "当前资源库缓存"))
                                    .font(.callout.weight(.medium))
                                Text(TroveL10n.f(
                                    "aistudio.store.lib_desc",
                                    fallback: "缓存合计 %@ · 存于库外专属目录，绝不修改原始素材",
                                    TroveFormat.formatStorageBytes(totalLibraryCacheBytes, zeroLabel: "0 B")
                                ))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Button(TroveL10n.t("aistudio.clear_all", fallback: "全部清空"), role: .destructive) {
                                confirmClearAll = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!hasAnyLibraryCache)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)

                        AISurfaceDivider()

                        storageItemRow(
                            symbol: "sparkle.magnifyingglass",
                            title: TroveL10n.t("aistudio.store.sem_title", fallback: "语义索引"),
                            detail: semantic.indexedCount > 0
                                ? TroveL10n.f(
                                    "aistudio.store.sem_cached",
                                    fallback: "已保存 %@ 项向量",
                                    TroveFormat.count(semantic.indexedCount)
                                )
                                : TroveL10n.t("aistudio.store.sem_empty", fallback: "暂无索引数据"),
                            bytes: semanticBytes,
                            isDisabled: semantic.indexedCount == 0 && semanticBytes == 0
                        ) {
                            confirmClearSemantic = true
                        }

                        AISurfaceDivider()

                        storageItemRow(
                            symbol: "person.2",
                            title: TroveL10n.t("aistudio.store.face_title", fallback: "人物与头像缓存"),
                            detail: (face.totalFaces > 0 || face.scannedItemsCount > 0)
                                ? TroveL10n.f(
                                    "aistudio.store.face_cached",
                                    fallback: "%@ 位人物 · %@ 张人脸",
                                    TroveFormat.count(face.visiblePeopleCount),
                                    TroveFormat.count(face.totalFaces)
                                )
                                : TroveL10n.t("aistudio.store.face_empty", fallback: "暂无人物缓存"),
                            bytes: faceBytes,
                            isDisabled: face.totalFaces == 0 && face.scannedItemsCount == 0 && faceBytes == 0
                        ) {
                            confirmClearFace = true
                        }

                        AISurfaceDivider()

                        storageItemRow(
                            symbol: "text.viewfinder",
                            title: TroveL10n.t("aistudio.store.ocr_title", fallback: "图片文字 (OCR) 缓存"),
                            detail: appState.extendedMeta.ocrCache.isEmpty
                                ? TroveL10n.t("aistudio.store.ocr_empty", fallback: "暂无文字缓存")
                                : TroveL10n.f(
                                    "aistudio.store.ocr_cached",
                                    fallback: "已缓存 %@ 项素材文字",
                                    TroveFormat.count(appState.extendedMeta.ocrCache.count)
                                ),
                            bytes: ocrBytes,
                            isDisabled: appState.extendedMeta.ocrCache.isEmpty && ocrBytes == 0
                        ) {
                            confirmClearOCR = true
                        }

                        AISurfaceDivider()

                        storageItemRow(
                            symbol: "eye",
                            title: TroveL10n.t("aistudio.store.vis_title", fallback: "离线视觉特征 (Rev 2 二进制)"),
                            detail: vision.indexedPrintCount > 0
                                ? TroveL10n.f(
                                    "aistudio.fp.cached",
                                    fallback: "已缓存 %@ 项视觉特征",
                                    TroveFormat.count(vision.indexedPrintCount)
                                )
                                : TroveL10n.t("aistudio.store.vis_empty", fallback: "暂无视觉特征缓存"),
                            bytes: visionBytes,
                            isDisabled: vision.indexedPrintCount == 0 && visionBytes == 0
                        ) {
                            confirmClearVision = true
                        }

                        AISurfaceDivider()

                        storageItemRow(
                            symbol: "wand.and.stars",
                            title: TroveL10n.t("aistudio.store.cull_title", fallback: "AI 辅助审片评分"),
                            detail: culling.analyzedCount > 0
                                ? TroveL10n.f(
                                    "aistudio.store.cull_cached",
                                    fallback: "已评估 %@ 项 · %d 个连拍组",
                                    TroveFormat.count(culling.analyzedCount),
                                    culling.burstGroups.count
                                )
                                : TroveL10n.t("aistudio.store.cull_empty", fallback: "暂无审片缓存"),
                            bytes: cullingBytes,
                            isDisabled: culling.analyzedCount == 0 && cullingBytes == 0
                        ) {
                            confirmClearCulling = true
                        }

                        AISurfaceDivider()

                        storageItemRow(
                            symbol: "brain.head.profile",
                            title: TroveL10n.t("aistudio.store.vlm_title", fallback: "Local VLM 结构化描述"),
                            detail: vlm.enrichedCount > 0
                                ? TroveL10n.f(
                                    "aistudio.store.vlm_cached",
                                    fallback: "已缓存 %@ 项画面描述",
                                    TroveFormat.count(vlm.enrichedCount)
                                )
                                : TroveL10n.t("aistudio.store.vlm_empty", fallback: "暂无描述缓存"),
                            bytes: vlmBytes,
                            isDisabled: vlm.enrichedCount == 0 && vlmBytes == 0
                        ) {
                            confirmClearVLM = true
                        }
                    }
                }
            }

            Text(TroveL10n.t(
                "aistudio.store.footer",
                fallback: "所有模型与派生索引均存放在库外应用专属目录中，清理缓存不会删除任何原始素材文件。"
            ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 2)
        }
    }

    private func storageItemRow(
        symbol: String,
        title: String,
        detail: String,
        bytes: Int64,
        isDisabled: Bool,
        onClear: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout)
                Text(detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Text(TroveFormat.formatStorageBytes(bytes, zeroLabel: "0 B"))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 56, alignment: .trailing)

            Button(TroveL10n.t("aistudio.clear", fallback: "清空"), role: .destructive, action: onClear)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isDisabled)
                .accessibilityLabel(TroveL10n.f("aistudio.clear_item_a11y", fallback: "清空%@", title))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func refreshLibraryCacheSizes() async {
        let libPath = appState.libraryPath
        let transcriptStats = await Task.detached(priority: .utility) { () -> (Int64, Int) in
            let stats = AudioIntelligence.transcriptsCacheStats()
            return (stats.bytes, stats.fileCount)
        }.value

        guard !Task.isCancelled else { return }
        transcriptBytes = transcriptStats.0
        transcriptFileCount = transcriptStats.1

        guard !libPath.isEmpty else {
            semanticBytes = 0
            faceBytes = 0
            ocrBytes = 0
            visionBytes = 0
            cullingBytes = 0
            vlmBytes = 0
            return
        }

        let (semSz, faceSz) = await Task.detached(priority: .utility) { () -> (Int64, Int64) in
            let libURL = URL(fileURLWithPath: libPath)
            let semDir = SemanticSearchEngine.cacheDirectory(for: libURL)
            let faceDir = FaceRecognitionEngine.cacheDirectory(for: libURL)
            return (
                AIModelManager.directorySize(semDir),
                AIModelManager.directorySize(faceDir)
            )
        }.value

        guard !Task.isCancelled, appState.libraryPath == libPath else { return }
        semanticBytes = semSz
        faceBytes = faceSz
        ocrBytes = appState.extendedMeta.ocrCacheBytes()
        visionBytes = vision.featurePrintCacheBytes()
        cullingBytes = culling.diskUsageBytes()
        vlmBytes = vlm.diskUsageBytes()
    }
}
