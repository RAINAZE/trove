import AppKit
import SwiftUI

// MARK: - Tab 2: Local Models ("本地模型")

struct AIStudioModelsTab: View {
    let appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var models: AIModelManager
    @ObservedObject private var semantic: SemanticSearchEngine
    @ObservedObject private var face: FaceRecognitionEngine
    @ObservedObject private var vision: VisionIntelligence

    init(appState: AppState) {
        self.appState = appState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._models = ObservedObject(wrappedValue: appState.aiModels)
        self._semantic = ObservedObject(wrappedValue: appState.semanticEngine)
        self._face = ObservedObject(wrappedValue: appState.faceEngine)
        self._vision = ObservedObject(wrappedValue: appState.vision)
    }

    private var semanticPacks: [AIModelPackSpec] {
        AIModelManager.supportedPacks.filter { $0.capability == .semantic && !$0.isExperimentalHidden }
    }

    private var facePacks: [AIModelPackSpec] {
        AIModelManager.supportedPacks.filter { $0.capability == .face && !$0.isExperimentalHidden }
    }

    private var showBatchInstallHeaderButton: Bool {
        !models.downloadProgress.isActive && models.missingRecommendedPackIds.count >= 2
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
                        subtitle: TroveL10n.t("aistudio.models.sec_face_sub", fallback: "默认推荐 AuraFace，其他模型可按需选择")
                    )
                    AISurfaceCard(padded: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(facePacks.enumerated()), id: \.element.id) { idx, pack in
                                if idx > 0 { AISurfaceDivider() }
                                AIModelPackRow(
                                    pack: pack,
                                    isActive: models.activeFacePackId == pack.id,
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
                                            Text(TroveL10n.t("aistudio.models.mirror_https", fallback: "仅允许 HTTPS 镜像地址（本机 127.0.0.1 / localhost 调试除外），无效或明文 HTTP 地址将被拦截。"))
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
    let appState: AppState
    @ObservedObject var models: AIModelManager

    @ViewState private var showSetup = false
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

                        if models.recommendedPackIds.contains(pack.id) {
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
                            troveWithAnimation(.easeOut(duration: 0.16)) {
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

            if showSetup, let hint = pack.preparationHint {
                VStack(alignment: .leading, spacing: 6) {
                    Text(hint).textSelection(.enabled)
                    HStack {
                        if let upstream = URL(string: "https://huggingface.co/" + pack.repoId) {
                            Link(TroveL10n.t("models.upstream", fallback: "上游模型与下载"), destination: upstream)
                        }
                        if pack.id == AIModelManager.faceKPRPEId,
                           let terms = URL(string: "https://github.com/mk-minchul/AdaFace#license") {
                            Link(TroveL10n.t("models.terms", fallback: "使用许可"), destination: terms)
                        }
                        Button(TroveL10n.t("models.show_setup", fallback: "显示准备工具")) {
                            let folder = Bundle.main.bundleURL.deletingLastPathComponent()
                                .appendingPathComponent("Trove-Model-Setup")
                            let file = folder.appendingPathComponent(pack.isWeMM ? "Prepare-WeMM.command" : "Prepare-AdaFace.command")
                            if FileManager.default.fileExists(atPath: file.path) {
                                NSWorkspace.shared.activateFileViewerSelecting([file])
                            } else {
                                appState.showToast(TroveL10n.t("models.missing_setup", fallback: "请将 Trove-Model-Setup 文件夹放在应用旁边。"), severity: .warning)
                            }
                        }
                        Button(TroveL10n.t("models.refresh", fallback: "检查安装")) {
                            models.refreshStatus()
                            showSetup = false
                        }
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if showSpecs {
                VStack(alignment: .leading, spacing: 3) {
                    Text(TroveL10n.f("aistudio.pack.spec_license", fallback: "使用许可：%@", pack.licenseSummary))
                    if let source = URL(string: "https://huggingface.co/" + pack.repoId) {
                        Link(TroveL10n.f("aistudio.pack.spec_repo", fallback: "模型仓库：%@", pack.repoId), destination: source)
                    }
                    if pack.id == AIModelManager.faceKPRPEId,
                       let terms = URL(string: "https://github.com/mk-minchul/AdaFace#license") {
                        Link(TroveL10n.t("models.terms", fallback: "使用许可"), destination: terms)
                    }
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
                        let hadIndex = appState.faceEngine.scannedItemsCount > 0 || appState.faceEngine.totalFaces > 0
                        models.activeFacePackId = pack.id
                        if hadIndex {
                            appState.showToast(TroveL10n.f(
                                "aistudio.pack.switched_face",
                                fallback: "已切换至「%@」，重新识别人物后生效",
                                pack.displayName
                            ))
                        }
                    case .semantic:
                        let hadIndex = appState.semanticEngine.indexedCount > 0
                        models.activeSemanticPackId = pack.id
                        if hadIndex {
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
        } else if pack.preparationHint != nil {
            Button(TroveL10n.t("models.setup", fallback: "安装说明")) {
                showSetup.toggle()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else if isDownloadingThisPack {
            AIStatusBadge(TroveL10n.t("aistudio.pack.installing", fallback: "安装中…"), style: .accent)
        } else if isQueuedThisPack {
            AIStatusBadge(TroveL10n.t("aistudio.pack.queued", fallback: "排队中"), style: .neutral)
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
                if appState.sheetRouter.showAIStudioSheet {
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
