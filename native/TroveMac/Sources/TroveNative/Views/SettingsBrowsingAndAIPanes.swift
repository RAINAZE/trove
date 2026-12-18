import AppKit
import Foundation
import SwiftUI

// MARK: - Pane 2: Browsing & Canvas (`SettingsTab.browsing`)

struct BrowsingSettingsPane: View {
    @ObservedObject var appState: AppState
    @Environment(\.settingsSearchQuery) private var settingsSearchQuery
    @ViewState private var cacheMbText: String = "0 B"
    @ViewState private var showShortcutsPopover: Bool = false
    @ViewState private var hapticsEnabled: Bool = TroveHaptics.isEnabled

    private static let searchSections: [(id: String, keywords: String)] = [
        ("open", "预览 preview 打开 open 空格 space 回车 enter return 双击 double click quicklook 快速查看 默认应用"),
        ("display", "显示 display 触感 haptics 触控板 trackpad 灯箱 lightbox 背景 hdr edr 动态范围 布局 layout"),
        ("cache", "性能 缓存 cache gpu 显存 纹理"),
        ("shortcuts", "快捷键 shortcuts 键盘 keyboard"),
    ]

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
        ScrollViewReader { proxy in
            Form {
                openActionSection
                    .id("open")
                displayAndFeedbackSection
                    .id("display")
                gpuCacheSection
                    .id("cache")
                shortcutsSection
                    .id("shortcuts")
            }
            .formStyle(.grouped)
            .troveSettingsFormBottomInset(24)
            .onAppear {
                hapticsEnabled = TroveHaptics.isEnabled
                refreshCacheStats()
                if let target = SettingsSearchMatcher.firstMatchingSectionId(query: settingsSearchQuery, sections: Self.searchSections) {
                    proxy.scrollTo(target, anchor: .top)
                }
            }
            .troveOnChange(of: settingsSearchQuery) { _, next in
                if let target = SettingsSearchMatcher.firstMatchingSectionId(query: next, sections: Self.searchSections) {
                    troveWithAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(target, anchor: .top)
                    }
                }
            }
        }
        .troveOnChange(of: appState.windowSessionId) { _, _ in
            refreshCacheStats()
        }
    }

    private var openActionSection: some View {
        Section {
            Picker(TroveL10n.t("settings.open_action.trigger_space", fallback: "空格键（Space）"), selection: $appState.spaceOpenAction) {
                ForEach(AssetOpenAction.allCases) { act in Text(act.label).tag(act) }
            }
            .troveSettingsSearchHighlight(matching: "空格 space 预览 preview 打开 open \(TroveL10n.t("settings.open_action.trigger_space", fallback: "空格键（Space）"))")
            Picker(TroveL10n.t("settings.open_action.trigger_enter", fallback: "回车键（Enter）"), selection: $appState.enterOpenAction) {
                ForEach(AssetOpenAction.allCases) { act in Text(act.label).tag(act) }
            }
            .troveSettingsSearchHighlight(matching: "回车 enter return 预览 preview 打开 open \(TroveL10n.t("settings.open_action.trigger_enter", fallback: "回车键（Enter）"))")
            Picker(TroveL10n.t("settings.open_action.trigger_double_click", fallback: "双击素材"), selection: $appState.doubleClickOpenAction) {
                ForEach(AssetOpenAction.allCases) { act in Text(act.label).tag(act) }
            }
            .troveSettingsSearchHighlight(matching: "双击 double click 预览 preview 打开 open \(TroveL10n.t("settings.open_action.trigger_double_click", fallback: "双击素材"))")
            if !appState.assetOpenPreferences.isDefault {
                Button(TroveL10n.t("settings.open_action.reset_defaults", fallback: "恢复默认（全部内置灯箱）")) {
                    appState.resetAssetOpenActions()
                }
            }
        } header: {
            Text(TroveL10n.t("settings.open_action.section", fallback: "预览与打开方式"))
        } footer: {
            Text(TroveL10n.t("settings.open_action.footer", fallback: "随时可用 ⌥Space 或 ⌘Y 调出系统快速查看（Quick Look）。"))
        }
    }

    private var displayAndFeedbackSection: some View {
        let edrHeadroom = currentScreenEDRHeadroom
        let supportsEDR = edrHeadroom > 1.0
        return Section {
            Toggle(isOn: Binding(
                get: { hapticsEnabled },
                set: { next in
                    hapticsEnabled = next
                    TroveHaptics.isEnabled = next
                    if next { TroveHaptics.perform(.snapAlignment) }
                }
            )) {
                SettingsRowLabel(
                    TroveL10n.t("settings.browsing.haptics", fallback: "触控板轻触反馈"),
                    subtitle: TroveL10n.t("settings.browsing.haptics_sub", fallback: "在缩放档位、对齐吸附、审片与解锁时提供克制触感；开启系统「减弱动态效果」时自动静默")
                )
            }

            Picker(TroveL10n.t("settings.browsing.lightbox_bg", fallback: "灯箱与审片画布背景"), selection: $appState.lightboxStageBackground) {
                ForEach(LightboxStageBackground.allCases) { bg in Text(bg.label).tag(bg) }
            }
            .troveSettingsSearchHighlight(matching: "灯箱 lightbox 背景 canvas \(TroveL10n.t("settings.browsing.lightbox_bg", fallback: "灯箱与审片画布背景"))")

            Picker(TroveL10n.t("settings.browsing.hdr_display", fallback: "HDR / EDR 显示"), selection: optionBinding(\.hdrDisplayMode, relayout: false)) {
                ForEach(WallHDRDisplayMode.allCases) { mode in Text(mode.label).tag(mode) }
            }
            .troveSettingsSearchHighlight(matching: "hdr edr 显示 display \(TroveL10n.t("settings.browsing.hdr_display", fallback: "HDR / EDR 显示"))")

            LabeledContent(TroveL10n.t("settings.browsing.display_range", fallback: "当前显示器动态范围")) {
                HStack(spacing: 8) {
                    Circle().fill(supportsEDR ? Color.green : Color.secondary.opacity(0.45)).frame(width: 6, height: 6)
                    Text(
                        supportsEDR
                            ? TroveL10n.f("settings.browsing.edr_supported", fallback: "支持 EDR · 最高 %.1f×", Double(edrHeadroom))
                            : TroveL10n.t("settings.browsing.sdr_only", fallback: "当前显示器为 SDR")
                    )
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }
            .troveSettingsSearchHighlight(matching: "hdr edr sdr 动态范围 \(TroveL10n.t("settings.browsing.display_range", fallback: "当前显示器动态范围"))")
        } header: {
            Text(TroveL10n.t("settings.browsing.display_feedback_section", fallback: "显示与触感"))
        } footer: {
            Text(TroveL10n.t("settings.browsing.layout_footer", fallback: "间距、圆角与精细角标可在主窗口按 ⌘J 打开「视图与排布」实时调节。"))
        }
    }

    private var gpuCacheSection: some View {
        let isCacheEmpty = (appState.mediaPipeline?.cachedCount ?? 0) == 0 && (appState.mediaPipeline?.currentBytes ?? 0) == 0
        return Section(TroveL10n.t("settings.browsing.cache_section", fallback: "性能与显存缓存")) {
            LabeledContent(TroveL10n.t("settings.browsing.gpu_cache_row", fallback: "当前 GPU 纹理与内存占用")) {
                HStack(spacing: 12) {
                    Text(cacheMbText)
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button(TroveL10n.t("settings.browsing.clear_cache", fallback: "清空纹理缓存"), role: .destructive) {
                        appState.mediaPipeline?.clear()
                        refreshCacheStats()
                        appState.wallView?.requestRender()
                    }
                    .disabled(isCacheEmpty)
                }
            }
            .troveSettingsSearchHighlight(matching: "gpu 显存 纹理 缓存 cache \(TroveL10n.t("settings.browsing.gpu_cache_row", fallback: "当前 GPU 纹理与内存占用"))")
        }
    }

    private var shortcutsSection: some View {
        Section {
            LabeledContent {
                Button(TroveL10n.t("settings.browsing.view_all_shortcuts", fallback: "查看全部快捷键")) {
                    showShortcutsPopover.toggle()
                }
                .popover(isPresented: $showShortcutsPopover, arrowEdge: .trailing) {
                    SettingsKeyboardShortcutsPopover(onClose: { showShortcutsPopover = false })
                }
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("settings.browsing.shortcuts_row", fallback: "键盘操作参考"),
                    subtitle: TroveL10n.t("settings.browsing.shortcuts_subtitle", fallback: "快速跳转、布局缩放、灯箱对比、星级审片与隐私遮罩")
                )
            }
        } header: {
            Text(TroveL10n.t("settings.browsing.shortcuts_section", fallback: "快捷键速查"))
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

struct IntelligenceSettingsPane: View {
    let appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var models: AIModelManager
    @ObservedObject private var scheduler: TroveBackgroundScheduler
    @ObservedObject private var vlm: LocalVLMHub
    @Environment(\.settingsSearchQuery) private var settingsSearchQuery

    @ViewState private var vlmTestStatus: String? = nil
    @ViewState private var vlmTestOK: Bool = false

    private static let searchSections: [(id: String, keywords: String)] = [
        ("search", "语义 semantic 匹配 灵敏度 下载源 镜像 mirror"),
        ("scheduler", "热控 thermal 低电量 自动增量 调度 ocr 人脸 face 审片 culling"),
        ("vlm", "vlm 视觉 ollama lmstudio mlx 端点 扩展标签 shadow tags"),
        ("models", "本地模型 model studio 智能中心 进度 下载 download 目录"),
    ]

    init(appState: AppState, models: AIModelManager) {
        self.appState = appState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._models = ObservedObject(wrappedValue: models)
        self._scheduler = ObservedObject(wrappedValue: TroveBackgroundScheduler.shared)
        self._vlm = ObservedObject(wrappedValue: LocalVLMHub.shared)
    }

    private var modelTotalBytes: Int64 {
        models.packDiskBytes.values.reduce(0, +)
    }

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                searchAndDownloadSection
                    .id("search")
                schedulerSection
                    .id("scheduler")
                vlmSection
                    .id("vlm")
                modelsAndStudioSection
                    .id("models")
            }
            .formStyle(.grouped)
            .troveSettingsFormBottomInset(24)
            .onAppear {
                models.refreshStatus()
                scheduler.refreshSystemPowerAndThermalState()
                if let target = SettingsSearchMatcher.firstMatchingSectionId(query: settingsSearchQuery, sections: Self.searchSections) {
                    proxy.scrollTo(target, anchor: .top)
                }
            }
            .troveOnChange(of: settingsSearchQuery) { _, next in
                if let target = SettingsSearchMatcher.firstMatchingSectionId(query: next, sections: Self.searchSections) {
                    troveWithAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(target, anchor: .top)
                    }
                }
            }
        }
    }

    private var searchAndDownloadSection: some View {
        Section(TroveL10n.t("settings.ai.search_download_section", fallback: "搜索与模型下载偏好")) {
            Picker(TroveL10n.t("settings.ai.semantic_sensitivity", fallback: "默认语义匹配范围"), selection: $searchDSL.semanticSensitivity) {
                ForEach(SemanticSensitivity.allCases) { sens in
                    Text(sens.label).tag(sens)
                }
            }
            .pickerStyle(.segmented)
            .troveSettingsSearchHighlight(matching: "语义 semantic 匹配 灵敏度 \(TroveL10n.t("settings.ai.semantic_sensitivity", fallback: "默认语义匹配范围"))")

            Picker(TroveL10n.t("settings.ai.model_mirror", fallback: "模型下载源"), selection: $models.mirror) {
                ForEach(AIModelMirror.allCases) { m in
                    Text(m.conciseLabel).tag(m)
                }
            }
            .troveSettingsSearchHighlight(matching: "下载源 镜像 mirror download \(TroveL10n.t("settings.ai.model_mirror", fallback: "模型下载源"))")

            if models.mirror == .custom {
                TextField(
                    TroveL10n.t("settings.ai.mirror_url", fallback: "镜像地址"),
                    text: $models.customMirrorBase,
                    prompt: Text(verbatim: "https://hf-mirror.com")
                )
            }
        }
    }

    private var schedulerSection: some View {
        Section {
            LabeledContent(TroveL10n.t("settings.ai.system_state", fallback: "当前系统状态")) {
                HStack(spacing: 8) {
                    AIStatusBadge(
                        scheduler.thermalStateDisplayLabel,
                        style: scheduler.throttleLevel.isPaused ? .warning : (scheduler.throttleLevel == .elevated ? .accent : .active)
                    )
                    if scheduler.isLowPowerMode {
                        AIStatusBadge(TroveL10n.t("settings.ai.low_power_mode", fallback: "低电量模式"), style: .warning)
                    }
                }
            }

            Toggle(TroveL10n.t("settings.ai.full_speed", fallback: "后台任务全速运行"), isOn: $scheduler.fullSpeed)

            Toggle(isOn: $scheduler.autoEnqueueAfterIngest) {
                SettingsRowLabel(
                    TroveL10n.t("settings.ai.auto_enqueue", fallback: "入库后自动增量索引"),
                    subtitle: TroveL10n.t("settings.ai.auto_enqueue.subtitle", fallback: "新素材入库后自动触发以下后台任务")
                )
            }

            if scheduler.autoEnqueueAfterIngest {
                Toggle(TroveL10n.t("settings.ai.chip_ocr", fallback: "图内文字 (OCR)"), isOn: $scheduler.autoEnqueueOCR)
                    .padding(.leading, 16)
                    .troveSettingsSearchHighlight(matching: "ocr 文字 \(TroveL10n.t("settings.ai.chip_ocr", fallback: "图内文字 (OCR)"))")

                Toggle(isOn: $scheduler.autoEnqueueSemantic) {
                    modelReadinessToggleLabel(
                        title: TroveL10n.t("settings.ai.chip_semantic", fallback: "画面语义索引"),
                        isInstalled: models.isSemanticReady
                    )
                }
                .padding(.leading, 16)
                .troveSettingsSearchHighlight(matching: "语义 semantic 模型 \(TroveL10n.t("settings.ai.chip_semantic", fallback: "画面语义索引"))")

                Toggle(isOn: $scheduler.autoEnqueueFace) {
                    modelReadinessToggleLabel(
                        title: TroveL10n.t("settings.ai.chip_face", fallback: "人物人脸检测"),
                        isInstalled: models.isFaceReady
                    )
                }
                .padding(.leading, 16)
                .troveSettingsSearchHighlight(matching: "人脸 face 人物 模型 \(TroveL10n.t("settings.ai.chip_face", fallback: "人物人脸检测"))")

                Toggle(TroveL10n.t("settings.ai.chip_culling", fallback: "AI 辅助审片"), isOn: $scheduler.autoEnqueueSmartCulling)
                    .padding(.leading, 16)
                    .troveSettingsSearchHighlight(matching: "审片 culling \(TroveL10n.t("settings.ai.chip_culling", fallback: "AI 辅助审片"))")
            }
        } header: {
            Text(TroveL10n.t("settings.ai.scheduler_section", fallback: "后台热控与自动增量调度"))
        } footer: {
            Text(TroveL10n.t(
                "settings.ai.scheduler_auto_footer",
                fallback: "全速运行时，温热和低电量模式不会额外限速。浏览时优先响应操作，内存压力较高或系统高热时暂停后台计算。"
            ))
        }
    }

    private func modelReadinessToggleLabel(title: String, isInstalled: Bool) -> some View {
        HStack(spacing: 8) {
            Text(title)
            if isInstalled {
                AIStatusBadge(TroveL10n.t("settings.ai.model_installed", fallback: "已安装"), style: .active)
            } else {
                AIStatusBadge(TroveL10n.t("settings.ai.model_not_installed", fallback: "未安装"), style: .neutral)
                Button(TroveL10n.t("settings.ai.download_btn", fallback: "前往下载…")) {
                    appState.openAIStudio(tab: .models)
                    TroveSettingsHelpers.bringMainLibraryWindowToFront(for: appState.windowSessionId)
                }
                .buttonStyle(.link)
                .controlSize(.small)
            }
        }
    }

    private var vlmSection: some View {
        let isLoopbackSafe = LocalVLMHub.isStrictlyLoopbackURL(vlm.effectiveEndpoint)
        return Section {
            Picker(TroveL10n.t("settings.ai.vlm_backend", fallback: "推理后端"), selection: $vlm.backend) {
                ForEach(LocalVLMBackend.allCases) { b in Text(b.label).tag(b) }
            }

            LabeledContent(TroveL10n.t("settings.ai.vlm_endpoint", fallback: "本机端点")) {
                HStack(spacing: 8) {
                    TextField("", text: $vlm.customEndpoint, prompt: Text(vlm.backend.defaultBaseURL))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.monospaced())
                        .multilineTextAlignment(.leading)
                        .frame(width: 210)
                    AIStatusBadge(
                        isLoopbackSafe
                            ? TroveL10n.t("settings.ai.vlm_loopback_ok", fallback: "回环安全")
                            : TroveL10n.t("settings.ai.vlm_loopback_blocked", fallback: "非本机已拦截"),
                        style: isLoopbackSafe ? .active : .warning
                    )
                }
            }

            LabeledContent {
                HStack(spacing: 6) {
                    TextField("", text: $vlm.selectedModelName, prompt: Text(TroveL10n.t("settings.ai.vlm_model_placeholder", fallback: "如 qwen2.5vl / qwen3-vl")))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.monospaced())
                        .multilineTextAlignment(.leading)
                        .frame(width: 210)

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
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help(TroveL10n.t("settings.ai.vlm_pick_model_help", fallback: "从已探测到的本机模型列表中选取"))
                    }
                }
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("settings.ai.vlm_model", fallback: "视觉模型"),
                    subtitle: vlm.availableModels.isEmpty
                        ? TroveL10n.t("settings.ai.vlm_model_empty", fallback: "输入模型名或点按下方「探测本机服务」获取列表")
                        : TroveL10n.f("settings.ai.vlm_model_found", fallback: "已探测到 %d 个本机模型", vlm.availableModels.count)
                )
            }

            HStack(spacing: 8) {
                Button(
                    vlm.isProbing
                        ? TroveL10n.t("settings.ai.vlm_probing", fallback: "探测中…")
                        : TroveL10n.t("settings.ai.vlm_probe_btn", fallback: "探测本机服务")
                ) {
                    Task {
                        _ = await vlm.probeLocalServers()
                        vlmTestStatus = vlm.lastStatusMessage
                        vlmTestOK = vlm.discoveredServers.contains(where: \.isReachable)
                    }
                }
                .disabled(vlm.isProbing)

                Button(TroveL10n.t("settings.ai.vlm_test_btn", fallback: "测试连接")) {
                    Task {
                        let res = await vlm.testCurrentConfiguration()
                        vlmTestOK = res.ok
                        vlmTestStatus = res.message
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(vlm.isProbing || !isLoopbackSafe)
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
                            AIStatusBadge("\(srv.backend.shortLabel): \(statusText)", style: srv.isReachable ? .active : .neutral)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let status = vlmTestStatus, !status.isEmpty {
                SettingsGroupedNotice(
                    icon: vlmTestOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                    tint: vlmTestOK ? .green : .orange,
                    message: status
                )
            }

            Toggle(isOn: $vlm.writeShadowTagsOnEnrich) {
                SettingsRowLabel(
                    TroveL10n.t("settings.ai.shadow_tags", fallback: "分析后自动写入独立 Shadow Tags"),
                    subtitle: TroveL10n.t("settings.ai.shadow_tags.subtitle", fallback: "仅用于语义与检索扩展，不修改手工标签")
                )
            }
        } header: {
            Text(TroveL10n.t("settings.ai.vlm_section", fallback: "本地视觉理解引擎 (Local VLM)"))
        } footer: {
            Text(TroveL10n.t("settings.ai.vlm_footer", fallback: "支持本机 Ollama、LM Studio 与 mlx-vlm 回环服务，素材绝不上传至云端。"))
        }
    }

    private var modelsAndStudioSection: some View {
        let dl = models.downloadProgress
        let installedCount = models.readyPackIds.count
        return Section {
            if dl.isActive {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(dl.friendlyPhaseTitle)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        if let qText = dl.queueStatusText {
                            AIStatusBadge(qText, style: .accent)
                        }
                        Spacer(minLength: 8)
                        if !dl.isOptimizingStage && dl.totalBytes > 0 {
                            Text(
                                dl.speedMBps > 0.05
                                    ? String(format: "%d%% · %.1f MB/s", Int((dl.fraction * 100).rounded()), dl.speedMBps)
                                    : "\(Int((dl.fraction * 100).rounded()))%"
                            )
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        }
                        Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                            models.cancelDownload()
                        }
                        .controlSize(.small)
                    }

                    if !dl.isOptimizingStage && dl.totalBytes > 0 {
                        ProgressView(value: dl.fraction)
                            .progressViewStyle(.linear)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                }
                .padding(.vertical, 2)
            }

            LabeledContent(TroveL10n.t("settings.ai.shared_models_dir", fallback: "共享模型目录")) {
                HStack(spacing: 8) {
                    AIStatusBadge(
                        installedCount > 0
                            ? TroveL10n.f("settings.ai.models_ready_count", fallback: "%d 项已就绪", installedCount)
                            : TroveL10n.t("settings.ai.models_none_ready", fallback: "未安装"),
                        style: installedCount > 0 ? .active : .neutral
                    )
                    Text(TroveFormat.formatStorageBytes(
                        modelTotalBytes,
                        zeroLabel: TroveL10n.t("settings.ai.models_zero_usage", fallback: "未占用")
                    ))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    Button(TroveL10n.t("settings.general.open_in_finder", fallback: "在 Finder 打开")) {
                        NSWorkspace.shared.activateFileViewerSelecting([AIModelManager.modelsRootDir])
                    }
                    .controlSize(.small)
                }
            }
            .troveSettingsSearchHighlight(matching: "共享模型 目录 model storage \(TroveL10n.t("settings.ai.shared_models_dir", fallback: "共享模型目录"))")

            LabeledContent {
                Button(TroveL10n.t("settings.ai.open_studio", fallback: "打开智能中心…")) {
                    appState.openAIStudio(tab: .overview)
                    TroveSettingsHelpers.bringMainLibraryWindowToFront(for: appState.windowSessionId)
                }
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("settings.ai.studio_row", fallback: "智能中心"),
                    subtitle: TroveL10n.t("settings.ai.studio_subtitle", fallback: "管理语义 / 人脸 / 文字索引、模型下载与缓存清理")
                )
            }
        } header: {
            Text(TroveL10n.t("settings.ai.models_studio_section", fallback: "本地模型与智能中心"))
        } footer: {
            Text(TroveL10n.t("settings.ai.models_studio_footer", fallback: "所有分析均在本机 Mac 离线完成，标记为禁止 AI 索引的文件夹会自动跳过。"))
        }
    }
}
