import AppKit
import SwiftUI

// MARK: - Tab 3: Settings & Storage ("设置与存储")

struct AIStudioSettingsTab: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var models: AIModelManager
    @ObservedObject private var semantic: SemanticSearchEngine
    @ObservedObject private var face: FaceRecognitionEngine
    @ObservedObject private var vision: VisionIntelligence
    @ObservedObject private var scheduler: TroveBackgroundScheduler
    @ObservedObject private var vlm: LocalVLMHub
    @ObservedObject private var culling: SmartCullingEngine
    @ObservedObject private var ingest: IngestManager
    @ObservedObject private var mcpController: MCPSettingsController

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
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._models = ObservedObject(wrappedValue: appState.aiModels)
        self._semantic = ObservedObject(wrappedValue: appState.semanticEngine)
        self._face = ObservedObject(wrappedValue: appState.faceEngine)
        self._vision = ObservedObject(wrappedValue: appState.vision)
        self._scheduler = ObservedObject(wrappedValue: TroveBackgroundScheduler.shared)
        self._vlm = ObservedObject(wrappedValue: LocalVLMHub.shared)
        self._culling = ObservedObject(wrappedValue: SmartCullingEngine.shared)
        let activeIngest = WorkspaceWindowManager.shared.sharedHTTPIngestManager ?? appState.ingestManager
        self._ingest = ObservedObject(wrappedValue: activeIngest)
        self._mcpController = ObservedObject(wrappedValue: MCPSettingsController.shared)
    }

    private var effectiveLibraryPath: String? {
        appState.libraryPath.isEmpty ? nil : appState.libraryPath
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
        Form {
            thermalAndSchedulerSection
            localVLMConfigSection
            mcpGroupedSection
            preferencesSection
            sharedStorageSection
            libraryCacheSection
        }
        .formStyle(.grouped)
        .troveSettingsFormBottomInset(20)
        .onAppear {
            models.refreshStatus()
            scheduler.refreshSystemPowerAndThermalState()
            mcpController.refreshClientConfigProbe()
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

    // MARK: - Section 1: Background Thermal Status & Auto Incremental Enqueue

    private var thermalAndSchedulerSection: some View {
        Section {
            LabeledContent(TroveL10n.t("settings.ai.system_state", fallback: "当前系统状态")) {
                HStack(spacing: 8) {
                    AIStatusBadge(
                        scheduler.thermalStateDisplayLabel,
                        style: scheduler.throttleLevel.isPaused ? .warning : (scheduler.throttleLevel == .elevated ? .accent : .active)
                    )
                    if scheduler.isLowPowerMode {
                        AIStatusBadge(TroveL10n.t("aistudio.sched.low_power_badge", fallback: "低电量模式"), style: .warning)
                    }
                }
            }

            Toggle(TroveL10n.t("settings.ai.full_speed", fallback: "后台任务全速运行"), isOn: $scheduler.fullSpeed)

            Toggle(isOn: $scheduler.autoEnqueueAfterIngest) {
                SettingsRowLabel(
                    TroveL10n.t("aistudio.sched.enqueue_title", fallback: "导入 / Watch / 浏览器采集后自动增量入队"),
                    subtitle: TroveL10n.t("aistudio.sched.enqueue_desc", fallback: "新素材入库后自动防抖并触发选中的增量索引任务")
                )
            }
            .accessibilityLabel(TroveL10n.t("aistudio.sched.enqueue_a11y", fallback: "导入和采集后自动增量入队开关"))

            IdleIndexRecoveryRow(app: appState, journal: appState.backgroundAIQueue.journal,
                                 enabled: scheduler.autoEnqueueAfterIngest)

            if scheduler.autoEnqueueAfterIngest {
                VStack(alignment: .leading, spacing: 8) {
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
                .padding(.leading, 16)
            }
        } header: {
            Text(TroveL10n.t("aistudio.sched.sec", fallback: "后台热控与自动增量调度"))
        } footer: {
            Text(TroveL10n.t(
                "settings.ai.scheduler_auto_footer",
                fallback: "全速运行时，温热和低电量模式不会额外限速。浏览时优先响应操作，内存压力较高或系统高热时暂停后台计算。"
            ))
        }
    }

    // MARK: - Section 2: Local VLM Engine Configuration

    private var localVLMConfigSection: some View {
        let isLoopbackSafe = LocalVLMHub.isStrictlyLoopbackURL(vlm.effectiveEndpoint)

        return Section {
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
            .accessibilityLabel(TroveL10n.t("aistudio.vlmcfg.backend_a11y", fallback: "选择 Local VLM 推理后端"))

            LabeledContent(TroveL10n.t("aistudio.vlmcfg.endpoint", fallback: "本机端点")) {
                HStack(spacing: 8) {
                    TextField("", text: $vlm.customEndpoint, prompt: Text(vlm.backend.defaultBaseURL))
                        .labelsHidden()
                        .font(.callout.monospaced())
                        .accessibilityLabel(TroveL10n.t("aistudio.vlmcfg.endpoint_a11y", fallback: "Local VLM 本机回环服务地址"))

                    AIStatusBadge(
                        isLoopbackSafe
                            ? TroveL10n.t("aistudio.vlmcfg.loopback_ok", fallback: "回环安全")
                            : TroveL10n.t("aistudio.vlmcfg.loopback_blocked", fallback: "非本机已拦截"),
                        style: isLoopbackSafe ? .active : .warning
                    )
                }
            }

            LabeledContent(TroveL10n.t("aistudio.vlmcfg.model", fallback: "视觉模型")) {
                HStack(spacing: 8) {
                    TextField(
                        "",
                        text: $vlm.selectedModelName,
                        prompt: Text(TroveL10n.t("aistudio.vlmcfg.model_ph", fallback: "输入模型名，如 qwen2.5vl / qwen3-vl / gemma3"))
                    )
                    .labelsHidden()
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
                }
            }

            HStack(spacing: 8) {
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
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .disabled(vlm.isProbing || !isLoopbackSafe)
                .accessibilityLabel(TroveL10n.t("aistudio.vlmcfg.test_a11y", fallback: "测试当前 Local VLM 服务连接"))

                if !vlm.discoveredServers.isEmpty {
                    Spacer(minLength: 8)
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

            if let status = vlmTestStatus, !status.isEmpty {
                SettingsGroupedNotice(
                    icon: vlmTestOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                    tint: vlmTestOK ? .green : .orange,
                    message: status
                )
            }

            Toggle(isOn: $vlm.writeShadowTagsOnEnrich) {
                SettingsRowLabel(
                    TroveL10n.t("aistudio.vlmcfg.shadow_title", fallback: "分析后自动写入独立 Shadow Tags"),
                    subtitle: TroveL10n.t("aistudio.vlmcfg.shadow_desc", fallback: "单独用于语义与检索扩展，绝不修改或污染你的手工标签")
                )
            }
        } header: {
            Text(TroveL10n.t("aistudio.vlmcfg.sec", fallback: "Local VLM 引擎配置"))
        } footer: {
            #if arch(x86_64)
            Text(TroveL10n.t(
                "aistudio.vlmcfg.sec_sub_v2_intel",
                fallback: "聚焦本机 Ollama（127.0.0.1:11434），亦支持 LM Studio 回环服务，零云端上传（mlx-vlm 仅限 Apple Silicon）"
            ))
            #else
            Text(TroveL10n.t(
                "aistudio.vlmcfg.sec_sub_v2",
                fallback: "聚焦本机 Ollama（127.0.0.1:11434），亦支持 LM Studio 与 mlx-vlm 回环服务，零云端上传"
            ))
            #endif
        }
    }

    // MARK: - Section 3: Built-in MCP 3.0 Service (Native Grouped Rows)

    private var mcpGroupedSection: some View {
        Section {
            LabeledContent(TroveL10n.t("mcp.card.policy", fallback: "MCP 读写权限")) {
                HStack(spacing: 8) {
                    if ingest.serverState.isRunning {
                        AIStatusBadge(TroveL10n.t("mcp.badge.bridge_on", fallback: "内置就绪 · 语义桥接在线"), style: .active)
                    } else if effectiveLibraryPath != nil {
                        AIStatusBadge(TroveL10n.t("mcp.badge.offline", fallback: "内置就绪（离线工具）"), style: .accent)
                    } else {
                        AIStatusBadge(TroveL10n.t("mcp.badge.need_lib", fallback: "需先打开库或指定 --lib"), style: .warning)
                    }

                    Picker(
                        TroveL10n.t("mcp.card.policy", fallback: "MCP 读写权限"),
                        selection: Binding(
                            get: { mcpController.writePolicy },
                            set: { mcpController.setWritePolicy($0, shouldPersist: appState.shouldPersistUserPreferences) }
                        )
                    ) {
                        ForEach(MCPWritePolicy.allCases) { mode in
                            Text(mode.shortLabel).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 180)
                }
            }

            Toggle(
                TroveL10n.t("mcp.ocap.propose_only.title", fallback: "默认仅提交提案（propose_only）"),
                isOn: Binding(
                    get: { mcpController.ocapProposeOnly },
                    set: { mcpController.setOcapProposeOnly($0, shouldPersist: appState.shouldPersistUserPreferences, libHandle: appState.libHandle) }
                )
            )

            HStack(spacing: 8) {
                Picker(
                    "",
                    selection: Binding(
                        get: { mcpController.selectedClient },
                        set: { mcpController.selectClient($0) }
                    )
                ) {
                    ForEach(MCPClientKind.allCases) { client in
                        Label(client.displayName, systemImage: client.sfSymbol).tag(client)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(maxWidth: 180)

                Button {
                    mcpController.writeSelectedClientConfig(appState: appState, libraryPath: effectiveLibraryPath)
                } label: {
                    Label(TroveL10n.t("mcp.btn.write", fallback: "一键写入配置"), systemImage: "square.and.arrow.down.on.square")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(
                    mcpController.isTestingEntrypoint
                        ? TroveL10n.t("mcp.cmd.testing", fallback: "测试中…")
                        : TroveL10n.t("mcp.cmd.test", fallback: "测试入口")
                ) {
                    mcpController.testEntrypoint(appState: appState, libraryPath: effectiveLibraryPath)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(mcpController.isTestingEntrypoint)

                Spacer(minLength: 4)

                Button(TroveL10n.t("mcp.card.open_full_settings", fallback: "更多设置…")) {
                    appState.openSettings(tab: .mcp)
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }

            if let msg = mcpController.lastActionMessage, !msg.isEmpty {
                SettingsGroupedNotice(
                    icon: mcpController.lastActionIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                    tint: mcpController.lastActionIsError ? .orange : .green,
                    message: msg
                )
            } else if let testRes = mcpController.lastTestResult {
                SettingsGroupedNotice(
                    icon: testRes.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                    tint: testRes.ok ? .green : .orange,
                    message: testRes.message
                )
            }
        } header: {
            Text(TroveL10n.t("mcp.card.title_v25", fallback: "内置 MCP 3.0 服务（AI Agent 接入）"))
        } footer: {
            Text(TroveL10n.t("mcp.card.sub_v25", fallback: "原生本地服务 · 支持只读、提案审批与客户端一键写入"))
        }
    }

    // MARK: - Section 4: Preferences

    private var preferencesSection: some View {
        Section(TroveL10n.t("aistudio.pref.sec", fallback: "搜索与识别偏好")) {
            LabeledContent {
                Picker(
                    TroveL10n.t("aistudio.pref.sem_range", fallback: "默认语义匹配范围"),
                    selection: $searchDSL.semanticSensitivity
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
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("aistudio.pref.sem_range", fallback: "默认语义匹配范围"),
                    subtitle: TroveL10n.t("aistudio.pref.sem_range_desc", fallback: "控制语义搜图的默认宽松度，也可在搜索栏临时切换")
                )
            }

            faceParametersRow
            offlineFeaturePrintRow
        }
    }

    private var faceParametersRow: some View {
        DisclosureGroup(isExpanded: $showFaceParams) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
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

                VStack(alignment: .leading, spacing: 4) {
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
            .padding(.top, 8)
        } label: {
            SettingsRowLabel(
                TroveL10n.t("aistudio.pref.face_title", fallback: "人物识别参数"),
                subtitle: TroveL10n.t("aistudio.pref.face_desc", fallback: "也可在「人物」页右上角实时调整")
            )
        }
        .accessibilityLabel(TroveL10n.t("aistudio.pref.face_toggle_a11y", fallback: "展开或折叠人物识别参数"))
    }

    private var offlineFeaturePrintRow: some View {
        let hasLib = appState.libHandle != nil

        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: "eye")
                .font(.system(size: 15, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(vision.isIndexingVision ? Color.accentColor : Color.secondary)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 4) {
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

            Spacer(minLength: 8)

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

    // MARK: - Section 5: Shared Local Storage

    private var sharedStorageSection: some View {
        Section(TroveL10n.t("aistudio.store.sec", fallback: "本机存储空间")) {
            HStack(alignment: .center, spacing: 12) {
                SettingsRowLabel(
                    TroveL10n.t("aistudio.store.models_title", fallback: "共享模型文件"),
                    subtitle: TroveL10n.t(
                        "aistudio.store.models_desc",
                        fallback: "所有资源库共用，保存于应用本地支持目录（编译后已自动清理临时权重）"
                    )
                )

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

            let legacyFastVLMBytes = AIModelManager.legacyFastVLMDiskBytes()
            if legacyFastVLMBytes > 0 {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "externaldrive.badge.xmark")
                        .font(.system(size: 14, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.orange)
                        .frame(width: 20)
                    SettingsRowLabel(
                        TroveL10n.t("aistudio.store.fastvlm_title", fallback: "旧版实验性 FastVLM 0.5B 残留权重"),
                        subtitle: TroveL10n.t("aistudio.store.fastvlm_desc", fallback: "该旧实验包已移除，可随时删除以释放磁盘空间")
                    )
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
            }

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

    // MARK: - Section 6: Current Library Derived Caches

    private var libraryCacheSection: some View {
        Section {
            if appState.libHandle == nil {
                HStack(spacing: 8) {
                    Image(systemName: "internaldrive")
                        .font(.system(size: 14))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                        .frame(width: 20)
                    Text(TroveL10n.t("aistudio.store.no_lib", fallback: "未打开资源库，打开后可查看与清理当前库的派生缓存。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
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
        } header: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(TroveL10n.t("aistudio.store.lib_title", fallback: "当前资源库缓存"))
                if appState.libHandle != nil {
                    Text(TroveL10n.f(
                        "aistudio.store.lib_desc",
                        fallback: "缓存合计 %@ · 存于库外专属目录，绝不修改原始素材",
                        TroveFormat.formatStorageBytes(totalLibraryCacheBytes, zeroLabel: "0 B")
                    ))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button(TroveL10n.t("aistudio.clear_all", fallback: "全部清空"), role: .destructive) {
                        confirmClearAll = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!hasAnyLibraryCache)
                }
            }
        } footer: {
            Text(TroveL10n.t(
                "aistudio.store.footer",
                fallback: "所有模型与派生索引均存放在库外应用专属目录中，清理缓存不会删除任何原始素材文件。"
            ))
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
        HStack(alignment: .center, spacing: 12) {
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

private struct IdleIndexRecoveryRow: View {
    @ObservedObject var app: AppState
    @ObservedObject var journal: IdleIndexJournal
    let enabled: Bool
    @ViewState private var available = false
    @ViewState private var loading = false
    @ViewState private var readError = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if journal.failed || readError {
                Text(WorkText.t("localError")).foregroundStyle(.secondary)
            }
            if available && !app.privacyVault.isPrivacyShieldActive {
                Button(WorkText.t("resumeIdle")) {
                    loading = true
                    Task { @MainActor in
                        defer { loading = false }
                        do {
                            try await journal.recover(app: app, queue: app.backgroundAIQueue)
                            available = !(try await journal.interrupted(in: app)).isEmpty
                        } catch { readError = true }
                    }
                }
                .disabled(loading || !enabled || app.isSafeModeActive)
                Text(WorkText.t("resumeIdleHint")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: app.workbench.libraryID) {
            available = false
            readError = false
            do { available = !(try await journal.interrupted(in: app)).isEmpty }
            catch { readError = true }
        }
    }
}
