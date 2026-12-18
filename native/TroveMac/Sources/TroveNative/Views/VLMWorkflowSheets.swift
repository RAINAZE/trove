import AppKit
import SwiftUI

// MARK: - Deterministic VLM Creative Copilot Sheet (Strictly 127.0.0.1 Loopback)

struct VLMWorkflowSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var vlm: LocalVLMHub
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let initialWorkflow: VLMWorkflowKind
    private let onBack: (() -> Void)?
    @ViewState private var selectedWorkflowOverride: VLMWorkflowKind? = nil

    init(appState: AppState, initialWorkflow: VLMWorkflowKind = .smartQuery, onBack: (() -> Void)? = nil) {
        self.appState = appState
        self._vlm = ObservedObject(wrappedValue: LocalVLMHub.shared)
        self.initialWorkflow = initialWorkflow
        self.onBack = onBack
    }

    private func closeOrBack() {
        if let onBack {
            onBack()
        } else {
            dismiss()
        }
    }

    private var selectedWorkflow: VLMWorkflowKind {
        selectedWorkflowOverride ?? initialWorkflow
    }

    private var selectedWorkflowBinding: Binding<VLMWorkflowKind> {
        Binding(
            get: { selectedWorkflowOverride ?? initialWorkflow },
            set: { selectedWorkflowOverride = $0 }
        )
    }

    private var isLoopbackSafe: Bool {
        LocalVLMHub.isStrictlyLoopbackURL(vlm.effectiveEndpoint)
    }

    private var hasReachableServer: Bool {
        vlm.discoveredServers.contains(where: \.isReachable)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if !isLoopbackSafe || (!vlm.discoveredServers.isEmpty && !hasReachableServer) {
                loopbackStatusStrip
                Divider()
            }

            Group {
                switch selectedWorkflow {
                case .smartQuery:
                    VLMSmartQueryWorkflowView(appState: appState, vlm: vlm) {
                        closeOrBack()
                    }
                case .semanticRename:
                    VLMSemanticRenameWorkflowView(appState: appState, vlm: vlm) {
                        closeOrBack()
                    }
                case .artDirectionBrief:
                    VLMArtDirectionBriefWorkflowView(appState: appState, vlm: vlm) {
                        closeOrBack()
                    }
                case .mediaSummary:
                    VLMMediaSummaryWorkflowView(appState: appState, vlm: vlm)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: selectedWorkflow)

            Divider()
            footerBar
        }
        .frame(
            minWidth: onBack == nil ? 700 : 0,
            idealWidth: onBack == nil ? 760 : nil,
            maxWidth: onBack == nil ? 920 : .infinity,
            minHeight: onBack == nil ? 520 : 0,
            idealHeight: onBack == nil ? 620 : nil,
            maxHeight: onBack == nil ? 780 : .infinity
        )
        .onAppear {
            vlm.ensureLoaded(for: appState.libraryPath)
            if vlm.discoveredServers.isEmpty && !vlm.isProbing {
                Task { _ = await vlm.probeLocalServers() }
            }
        }
    }

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                if onBack != nil {
                    Button {
                        closeOrBack()
                    } label: {
                        Label(TroveL10n.t("common.back", fallback: "返回"), systemImage: "chevron.backward")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
                }

                Image(systemName: "wand.and.sparkles")
                    .font(.system(size: 16, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)

                VStack(alignment: .leading, spacing: 2) {
                    Text(TroveL10n.t("vlm.copilot.title", fallback: "端侧 VLM 创意副驾"))
                        .font(.headline)
                    Text(selectedWorkflow.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                AIStatusBadge(
                    isLoopbackSafe
                        ? "\(vlm.backend.shortLabel) · \(vlm.resolvedActiveModelName)"
                        : TroveL10n.t("aistudio.vlmcfg.loopback_blocked", fallback: "非本机已拦截"),
                    style: isLoopbackSafe ? (hasReachableServer ? .active : .accent) : .warning
                )

                Button {
                    appState.aiStudioTab = .settings
                    closeOrBack()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(TroveL10n.t("vlm.copilot.open_settings", fallback: "前往配置本机 VLM 引擎与模型"))
                .accessibilityLabel(TroveL10n.t("vlm.copilot.open_settings", fallback: "前往配置本机 VLM 引擎与模型"))
            }

            Picker(TroveL10n.t("vlm.copilot.picker", fallback: "选择工作流"), selection: selectedWorkflowBinding) {
                ForEach(VLMWorkflowKind.allCases) { wf in
                    Text(wf.title).tag(wf)
                }
            }
            .labelsHidden()
            .troveTabPicker()
            .accessibilityLabel(TroveL10n.t("vlm.copilot.picker", fallback: "选择工作流"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var loopbackStatusStrip: some View {
        #if arch(x86_64)
        let offlineMessage = TroveL10n.t(
            "vlm.copilot.server_offline_intel",
            fallback: "尚未探测到运行中的本机 Ollama 或 LM Studio 服务，请启动后重新探测。"
        )
        #else
        let offlineMessage = TroveL10n.t(
            "vlm.copilot.server_offline",
            fallback: "尚未探测到运行中的本机 Ollama / LM Studio / mlx-vlm 服务，请启动后重新探测。"
        )
        #endif
        return HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Text(
                !isLoopbackSafe
                    ? TroveL10n.t(
                        "vlm.copilot.loopback_err",
                        fallback: "当前端点不在 127.0.0.1 / localhost 回环地址范围内，已拦截外发请求。"
                    )
                    : offlineMessage
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)

            Spacer(minLength: 8)

            Button {
                Task { _ = await vlm.probeLocalServers() }
            } label: {
                HStack(spacing: 4) {
                    if vlm.isProbing { ProgressView().controlSize(.mini) }
                    Text(TroveL10n.t("aistudio.vlmcfg.probe", fallback: "探测服务"))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(vlm.isProbing)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.08))
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.shield")
                .font(.caption)
                .foregroundStyle(.tertiary)
            Text(TroveL10n.t(
                "vlm.copilot.footer_privacy",
                fallback: "纯 127.0.0.1 本机确定性 JSON 管线 · 零云端上传 · 严守文件夹隐私边界"
            ))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)

            Spacer(minLength: 8)

            if onBack == nil {
                Button(TroveL10n.t("common.close", fallback: "关闭")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}

// MARK: - Pipeline 1: Natural Language -> 82-Attribute Smart Folder / Query DSL

private struct VLMSmartQueryWorkflowView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var vlm: LocalVLMHub
    let onDismiss: () -> Void

    @ViewState private var promptText: String = ""
    @ViewState private var isGenerating: Bool = false
    @ViewState private var errorMessage: String? = nil
    @ViewState private var plan: VLMSmartQueryPlan? = nil
    @ViewState private var folderName: String = ""
    @ViewState private var previewCount: Int? = nil
    @ViewState private var isCounting: Bool = false
    @ViewState private var isSavingFolder: Bool = false

    private static let samplePrompts: [String] = [
        "高美学评分（≥0.7）的横图且没有模糊和闭眼",
        "最近 30 天导入的 4K 视频且包含音轨",
        "AI 生成（C2PA）且评分 4 星以上的赛博朋克风格画面",
        "VLM 光影包含暖阳或逆光且分辨率大于 2000 像素的素材",
    ]

    private var canRunLibraryWrite: Bool {
        appState.libHandle != nil && appState.isWritable
    }

    private var previewTaskKey: String {
        guard let plan else { return "" }
        let cond = plan.toConditionsJSONString() ?? ""
        return "\(appState.libraryPath)|\(plan.matchMode)|\(plan.queryDSL)|\(cond)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                AISurfaceCard {
                    VStack(alignment: .leading, spacing: 10) {
                        AISectionHeader(
                            TroveL10n.t("vlm.sq.input_sec", fallback: "描述筛选条件"),
                            subtitle: TroveL10n.t("vlm.sq.input_sub", fallback: "可按美学评分、清晰度、闭眼、素材来源、视频、字体或音频等属性筛选")
                        )

                        TextField(
                            TroveL10n.t("vlm.sq.input_ph", fallback: "例如：高美学评分的暖色调人像，不要模糊与闭眼，且近 30 天新增"),
                            text: $promptText,
                            axis: .vertical
                        )
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(2...4)
                        .accessibilityLabel(TroveL10n.t("vlm.sq.input_a11y", fallback: "输入自然语言筛选需求"))

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Self.samplePrompts, id: \.self) { sample in
                                    Button(sample) {
                                        promptText = sample
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                        }

                        HStack(spacing: 8) {
                            Button {
                                runGenerate()
                            } label: {
                                HStack(spacing: 6) {
                                    if isGenerating { ProgressView().controlSize(.mini) }
                                    Text(TroveL10n.t("vlm.sq.generate_btn", fallback: "转译并校验规则"))
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(
                                isGenerating
                                    || promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    || !LocalVLMHub.isStrictlyLoopbackURL(vlm.effectiveEndpoint)
                            )

                            if plan != nil {
                                Button(TroveL10n.t("vlm.copilot.reset_result", fallback: "清空结果"), role: .destructive) {
                                    plan = nil
                                    previewCount = nil
                                    errorMessage = nil
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }

                            Spacer()

                            Text(TroveL10n.f("vlm.sq.catalog_count", fallback: "可用筛选属性 %d 项", VLMCopilotEngine.conditionCatalog.count))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                if let err = errorMessage, !err.isEmpty {
                    copilotErrorBanner(err)
                }

                if let activePlan = plan {
                    planPreviewCard(activePlan)
                }
            }
            .padding(20)
        }
        .troveSoftTopScrollEdge()
        .task(id: previewTaskKey) {
            await refreshMatchCount()
        }
    }

    private func planPreviewCard(_ activePlan: VLMSmartQueryPlan) -> some View {
        AISurfaceCard(padded: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(TroveL10n.t("vlm.sq.validated_title", fallback: "已校验的结构化条件"))
                            .font(.callout.weight(.semibold))
                        if !activePlan.explanation.isEmpty {
                            Text(activePlan.explanation)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 8)

                    if isCounting {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(TroveL10n.t("vlm.sq.counting", fallback: "计算命中数…"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if let count = previewCount {
                        AIStatusBadge(
                            TroveL10n.f("vlm.sq.hit_count", fallback: "实时预览：命中 %@ 项", TroveFormat.count(count)),
                            style: count > 0 ? .active : .neutral
                        )
                        .font(.caption.monospacedDigit())
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                if !activePlan.validationWarnings.isEmpty {
                    AISurfaceDivider()
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(activePlan.validationWarnings, id: \.self) { warn in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                Text(warn)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.06))
                }

                AISurfaceDivider()

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Text(TroveL10n.t("vlm.sq.match_mode", fallback: "逻辑关系"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)

                        Picker(
                            TroveL10n.t("vlm.sq.match_mode", fallback: "逻辑关系"),
                            selection: Binding(
                                get: { plan?.matchMode ?? "AND" },
                                set: { next in plan?.matchMode = next }
                            )
                        ) {
                            Text(TroveL10n.t("vlm.sq.match_and", fallback: "满足全部 (AND)")).tag("AND")
                            Text(TroveL10n.t("vlm.sq.match_or", fallback: "满足任一 (OR)")).tag("OR")
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .fixedSize()

                        Spacer()

                        Text(TroveL10n.f("vlm.sq.rules_count", fallback: "%d 条规则", activePlan.rules.count))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }

                    if activePlan.rules.isEmpty {
                        Text(TroveL10n.t("vlm.sq.no_rules", fallback: "未生成有效属性规则，可补充下方查询 DSL 或调整描述后重新转译。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(activePlan.rules) { rule in
                                HStack(spacing: 8) {
                                    Text(rule.property)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.10), in: Capsule())

                                    Text(rule.summaryText)
                                        .font(.caption)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)

                                    Spacer(minLength: 6)

                                    Button {
                                        plan?.rules.removeAll { $0.id == rule.id }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.tertiary)
                                    }
                                    .buttonStyle(.plain)
                                    .help(TroveL10n.t("vlm.sq.remove_rule", fallback: "移除此筛选条件"))
                                    .accessibilityLabel(TroveL10n.t("vlm.sq.remove_rule", fallback: "移除此筛选条件"))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        Text(TroveL10n.t("vlm.sq.dsl_label", fallback: "查询 DSL"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        TextField(
                            TroveL10n.t("vlm.sq.dsl_ph", fallback: "可选补充搜索词或 DSL（如 aesthetic>=0.75 is:notblur）"),
                            text: Binding(
                                get: { plan?.queryDSL ?? "" },
                                set: { next in plan?.queryDSL = next }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.monospaced())
                        .accessibilityLabel(TroveL10n.t("vlm.sq.dsl_label", fallback: "查询 DSL"))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                AISurfaceDivider()

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(TroveL10n.t("vlm.sq.folder_name", fallback: "智能文件夹名"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        TextField(
                            TroveL10n.t("vlm.sq.folder_name_ph", fallback: "输入智能文件夹名称"),
                            text: $folderName
                        )
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .accessibilityLabel(TroveL10n.t("vlm.sq.folder_name", fallback: "智能文件夹名"))

                        Button(TroveL10n.t("vlm.sq.run_wall", fallback: "主画布执行筛选")) {
                            guard let current = plan else { return }
                            Task {
                                _ = await VLMCopilotEngine.executeSmartQueryOnWall(plan: current, appState: appState)
                                onDismiss()
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(appState.libHandle == nil || (activePlan.rules.isEmpty && activePlan.queryDSL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))

                        Button {
                            guard let current = plan else { return }
                            isSavingFolder = true
                            Task {
                                let ok = await VLMCopilotEngine.saveSmartQueryAsSmartFolder(
                                    plan: current,
                                    name: folderName,
                                    appState: appState
                                )
                                isSavingFolder = false
                                if ok { onDismiss() }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if isSavingFolder { ProgressView().controlSize(.mini) }
                                Text(TroveL10n.t("vlm.sq.save_sf", fallback: "存为智能文件夹"))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(
                            isSavingFolder
                                || !canRunLibraryWrite
                                || activePlan.rules.isEmpty
                                || folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                    }

                    if !canRunLibraryWrite, appState.libHandle != nil {
                        Text(appState.readOnlyReasonMessage)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
        }
    }

    private func runGenerate() {
        isGenerating = true
        errorMessage = nil
        Task {
            do {
                let generated = try await VLMCopilotEngine.generateSmartQueryPlan(prompt: promptText, vlm: vlm)
                plan = generated
                folderName = generated.suggestedName
            } catch {
                errorMessage = error.localizedDescription
            }
            isGenerating = false
        }
    }

    private func refreshMatchCount() async {
        guard let activePlan = plan, let lib = appState.libHandle else {
            previewCount = nil
            return
        }
        isCounting = true
        try? await Task.sleep(nanoseconds: 140_000_000)
        guard !Task.isCancelled else { return }
        let count = await VLMCopilotEngine.previewSmartQueryMatchCount(plan: activePlan, lib: lib)
        guard !Task.isCancelled else { return }
        previewCount = count
        isCounting = false
    }
}

// MARK: - Pipeline 2: Semantic Standardized Batch Rename (In-Place rename_disk=false)

private struct VLMSemanticRenameWorkflowView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var vlm: LocalVLMHub
    @ObservedObject private var selectionState: SelectionState
    let onDismiss: () -> Void

    init(appState: AppState, vlm: LocalVLMHub, onDismiss: @escaping () -> Void) {
        self.appState = appState
        self.vlm = vlm
        self._selectionState = ObservedObject(wrappedValue: appState.selectionState)
        self.onDismiss = onDismiss
    }

    @ViewState private var template: String = VLMCopilotEngine.defaultRenameTemplate
    @ViewState private var separator: String = "_"
    @ViewState private var forceCallVLM: Bool = false
    @ViewState private var rows: [VLMSemanticRenameRow] = []
    @ViewState private var isGenerating: Bool = false
    @ViewState private var progressDone: Int = 0
    @ViewState private var progressTotal: Int = 0
    @ViewState private var isApplying: Bool = false
    @ViewState private var errorMessage: String? = nil

    @ViewState private var generation: Task<Void, Never>?
    @ViewState private var targets: [UInt32] = []
    @ViewState private var completed = 0
    @ViewState private var generationID = UUID()
    @ViewState private var sourceLibrary: TroveLibraryHandle?
    @ViewState private var sourceRevision: UInt64 = 0
    @ViewState private var sourceVaultRevision: UInt64 = 0

    private var targetCount: Int {
        if !selectionState.selectedItemIndices.isEmpty { return selectionState.selectedItemIndices.count }
        if selectionState.primarySelectedIndex != nil { return 1 }
        return min(appState.queryHandle?.total ?? 0, 16)
    }

    private var canResume: Bool { completed < targets.count && !isGenerating }

    private var currentScope: Bool {
        guard let sourceLibrary, appState.libHandle === sourceLibrary else { return false }
        return sourceLibrary.rev == sourceRevision && sourceVaultRevision == appState.privacyVault.stateRevision
    }

    private var targetIndices: [UInt32] {
        let selected = appState.orderedSelectedIndices()
        if !selected.isEmpty {
            return selected
        }
        if let primary = selectionState.primarySelectedIndex {
            return [primary]
        }
        guard let qh = appState.queryHandle, qh.total > 0 else { return [] }
        let cap = min(qh.total, 16)
        var out: [UInt32] = []
        out.reserveCapacity(cap)
        for p in 0..<cap {
            if let idx = qh.itemIdx(at: p) { out.append(idx) }
        }
        return out
    }

    private var isUsingSelection: Bool {
        !selectionState.selectedItemIndices.isEmpty || selectionState.primarySelectedIndex != nil
    }

    private var willChangeCount: Int {
        rows.filter { row in
            guard row.isIncluded else { return false }
            let clean = VLMCopilotEngine.sanitizeFilenameStem(row.proposedName)
            return !clean.isEmpty && clean != row.originalName
        }.count
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if appState.isInPlaceLibrary {
                    HStack(spacing: 8) {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.callout)
                            .foregroundStyle(Color.accentColor)
                        Text(TroveL10n.t(
                            "vlm.rename.inplace_guard",
                            fallback: "原位库安全守卫：始终锁定 rename_disk = false，仅修改 Trove 显示标题（alias），原始磁盘文件名零变动，并支持 ⌘Z 撤销。"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                AISurfaceCard {
                    VStack(alignment: .leading, spacing: 10) {
                        AISectionHeader(
                            TroveL10n.t("vlm.rename.tpl_sec", fallback: "语义命名模板"),
                            subtitle: isUsingSelection
                                ? TroveL10n.f("organize.rename_scope", fallback: "全部 %1$lld 项 · 每批 %2$lld 项 · 共 %3$lld 批", targetCount, VLMCopilotEngine.semanticRenameBatchSize, VLMCopilotEngine.renameBatchRanges(count: targetCount).count)
                                : TroveL10n.f("vlm.rename.scope_view", fallback: "未选中素材，将预览当前视图前 %d 项", targetCount)
                        )

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(VLMCopilotEngine.renameTemplatePresets, id: \.template) { preset in
                                    Button(preset.label) {
                                        template = preset.template
                                        recomputeNames()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                        }

                        HStack(spacing: 10) {
                            TextField(VLMCopilotEngine.defaultRenameTemplate, text: $template)
                                .textFieldStyle(.roundedBorder)
                                .font(.callout.monospaced())
                                .troveOnChange(of: template) { _, _ in recomputeNames() }
                                .accessibilityLabel(TroveL10n.t("vlm.rename.tpl_a11y", fallback: "语义重命名模板"))

                            Picker(TroveL10n.t("vlm.rename.sep", fallback: "分隔符"), selection: $separator) {
                                Text("_").tag("_")
                                Text("-").tag("-")
                                Text(TroveL10n.t("vlm.rename.sep_space", fallback: "空格")).tag(" ")
                            }
                            .pickerStyle(.segmented)
                            .controlSize(.small)
                            .frame(width: 120)
                            .troveOnChange(of: separator) { _, _ in recomputeNames() }
                            .accessibilityLabel(TroveL10n.t("vlm.rename.sep", fallback: "分隔符"))
                        }

                        Text(TroveL10n.t(
                            "vlm.rename.tokens_hint",
                            fallback: "可用占位符：{subject} 主体 · {lighting} 光影 · {composition} 构图 · {style} 风格 · {mood} 氛围 · {seq} 序号 · {orig} 原名"
                        ))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)

                        HStack(spacing: 10) {
                            Toggle(
                                TroveL10n.t("vlm.rename.force_vlm", fallback: "强制调用本机 VLM 重新识别（忽略已有缓存）"),
                                isOn: $forceCallVLM
                            )
                            .toggleStyle(.checkbox)
                            .font(.caption)

                            Spacer(minLength: 8)

                            if isGenerating {
                                Button(TroveL10n.t("organize.pause", fallback: "暂停")) { generation?.cancel() }
                                    .controlSize(.small)
                            } else if canResume {
                                Button(TroveL10n.t("organize.resume", fallback: "继续未完成的批次")) { runPreview(resume: true) }
                                    .controlSize(.small)
                            }
                            Button {
                                runPreview()
                            } label: {
                                HStack(spacing: 6) {
                                    if isGenerating { ProgressView().controlSize(.mini) }
                                    Text(
                                        isGenerating && progressTotal > 0
                                            ? TroveL10n.f("vlm.rename.gen_prog", fallback: "分析中 %d / %d…", progressDone, progressTotal)
                                            : TroveL10n.t("vlm.rename.gen_btn", fallback: "生成命名预览")
                                    )
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isApplying || isGenerating || targetCount == 0 || !LocalVLMHub.isStrictlyLoopbackURL(vlm.effectiveEndpoint))
                        }
                    }
                }

                if progressTotal > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: Double(progressDone), total: Double(progressTotal))
                        let available = rows.lazy.filter { !$0.unavailable }.count
                        Text(TroveL10n.f("organize.batch_done", fallback: "已处理 %1$lld / %2$lld · 预览 %3$lld · 不可用或受限 %4$lld", completed, progressTotal, available, completed - available))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                if let err = errorMessage, !err.isEmpty {
                    copilotErrorBanner(err)
                }

                if !rows.isEmpty {
                    renameDiffTable.disabled(isGenerating || canResume || isApplying)
                }
            }
            .padding(20)
        }
        .troveSoftTopScrollEdge()
        .onDisappear { generation?.cancel() }
        .troveOnChange(of: selectionState.selectedItemIndices) { _, _ in resetPreview() }
        .troveOnChange(of: appState.libraryPath) { _, _ in resetPreview() }
        .troveOnChange(of: appState.privacyVault.stateRevision) { _, _ in resetPreview() }
    }

    private var renameDiffTable: some View {
        AISurfaceCard(padded: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text(TroveL10n.f("vlm.rename.diff_title", fallback: "命名对比预览（将更新 %d / %d 项）", willChangeCount, rows.count))
                        .font(.callout.weight(.semibold).monospacedDigit())

                    Spacer()

                    Button(TroveL10n.t("vlm.rename.select_all", fallback: "全选")) {
                        for i in rows.indices where !rows[i].unavailable { rows[i].isIncluded = true }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)

                    Button(TroveL10n.t("vlm.rename.select_none", fallback: "全不选")) {
                        for i in rows.indices { rows[i].isIncluded = false }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                AISurfaceDivider()

                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach($rows) { $row in
                        HStack(alignment: .center, spacing: 8) {
                            Toggle("", isOn: $row.isIncluded)
                                .toggleStyle(.checkbox)
                                .labelsHidden()
                                .accessibilityLabel(row.originalName)

                            VStack(alignment: .leading, spacing: 1.5) {
                                Text(row.originalName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if let warn = row.warning, !warn.isEmpty {
                                    Text(warn)
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                            }
                            .frame(width: 170, alignment: .leading)

                            Image(systemName: "arrow.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)

                            TextField("", text: $row.proposedName)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .font(.caption.monospaced())
                                .accessibilityLabel(TroveL10n.f("vlm.rename.new_name_a11y", fallback: "%@ 的新标题", row.originalName))

                            AIStatusBadge(row.sourceBadge, style: row.sourceBadge == "VLM" ? .accent : .neutral)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .disabled(row.unavailable)

                        if row.id != rows.last?.id {
                            AISurfaceDivider()
                        }
                    }
                }

                AISurfaceDivider()

                HStack(spacing: 10) {
                    if !appState.isWritable, appState.libHandle != nil {
                        Text(appState.readOnlyReasonMessage)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    } else {
                        Text(TroveL10n.t("vlm.rename.undo_note", fallback: "支持 ⌘Z 撤销；可直接在上方微调任意单条目标标题。"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    Button {
                        guard currentScope else {
                            errorMessage = WorkflowReadFailure(message: "selection_changed").localizedDescription
                            return
                        }
                        isApplying = true
                        Task {
                            let ok = await VLMCopilotEngine.applySemanticRename(rows: rows, appState: appState)
                            isApplying = false
                            if ok { onDismiss() }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if isApplying { ProgressView().controlSize(.mini) }
                            Text(TroveL10n.f("vlm.rename.apply_btn", fallback: "应用语义重命名（%d 项）", willChangeCount))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isApplying || !appState.isWritable || willChangeCount == 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private func recomputeNames() {
        guard !rows.isEmpty else { return }
        rows = VLMCopilotEngine.rebuildProposedRenameNames(rows: rows, template: template, separator: separator)
    }

    private func resetPreview() {
        generation?.cancel()
        generationID = UUID()
        generation = nil
        isGenerating = false
        rows = []
        targets = []
        completed = 0
        progressDone = 0
        progressTotal = 0
        sourceLibrary = nil
        errorMessage = nil
    }

    private func runPreview(resume: Bool = false) {
        if !resume {
            resetPreview()
            guard let lib = appState.libHandle else { return }
            targets = targetIndices
            progressTotal = targets.count
            sourceLibrary = lib
            sourceRevision = lib.rev
            sourceVaultRevision = appState.privacyVault.stateRevision
        }
        guard !targets.isEmpty else { return }
        guard currentScope else {
            errorMessage = WorkflowReadFailure(message: "selection_changed").localizedDescription
            return
        }
        isGenerating = true
        errorMessage = nil
        let source = targets
        let id = generationID
        generation = Task { @MainActor in
            defer {
                if generationID == id {
                    isGenerating = false
                    generation = nil
                    progressDone = completed
                }
            }
            do {
                for range in VLMCopilotEngine.renameBatchRanges(count: source.count, startingAt: completed) {
                    try Task.checkCancellation()
                    guard currentScope else { throw WorkflowReadFailure(message: "selection_changed") }
                    let result = try await VLMCopilotEngine.buildSemanticRenamePreview(
                        itemIndices: Array(source[range]), template: template, separator: separator,
                        forceCallVLM: forceCallVLM, appState: appState
                    ) { done, _ in
                        if !Task.isCancelled { progressDone = range.lowerBound + done }
                    }
                    try Task.checkCancellation()
                    guard currentScope else { throw WorkflowReadFailure(message: "selection_changed") }
                    rows.append(contentsOf: result)
                    completed = range.upperBound
                    progressDone = completed
                }
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
            if generationID == id { recomputeNames() }
        }
    }
}

// MARK: - Pipeline 3: Moodboard -> Art Direction Brief

private struct VLMArtDirectionBriefWorkflowView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var vlm: LocalVLMHub
    @ObservedObject private var selectionState: SelectionState
    let onDismiss: () -> Void

    init(appState: AppState, vlm: LocalVLMHub, onDismiss: @escaping () -> Void) {
        self.appState = appState
        self.vlm = vlm
        self._selectionState = ObservedObject(wrappedValue: appState.selectionState)
        self.onDismiss = onDismiss
    }

    private static let selectionBoardSentinel = "__trove_current_selection__"

    @ViewState private var selectedBoardId: String = ""
    @ViewState private var customGoal: String = ""
    @ViewState private var isGenerating: Bool = false
    @ViewState private var errorMessage: String? = nil
    @ViewState private var brief: VLMArtDirectionBrief? = nil

    private var boards: [MoodboardDoc] {
        appState.extendedMeta.doc.moodboards
    }

    private var effectiveBoard: MoodboardDoc? {
        guard selectedBoardId != Self.selectionBoardSentinel else { return nil }
        return boards.first { $0.id == selectedBoardId }
    }

    private var selectionFallbackIndices: [UInt32] {
        let sel = appState.orderedSelectedIndices()
        if !sel.isEmpty { return Array(sel.prefix(24)) }
        if let primary = selectionState.primarySelectedIndex { return [primary] }
        return []
    }

    private var canGenerate: Bool {
        guard appState.libHandle != nil, LocalVLMHub.isStrictlyLoopbackURL(vlm.effectiveEndpoint) else { return false }
        if effectiveBoard != nil { return true }
        return !selectionFallbackIndices.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                AISurfaceCard {
                    VStack(alignment: .leading, spacing: 10) {
                        AISectionHeader(
                            TroveL10n.t("vlm.brief.source_sec", fallback: "选择情绪板与设计目标"),
                            subtitle: TroveL10n.t("vlm.brief.source_sub", fallback: "自动汇总画板素材拼图、色板、字体、材质、VLM 理解与便签")
                        )

                        HStack(spacing: 10) {
                            Text(TroveL10n.t("vlm.brief.source_label", fallback: "素材来源"))
                                .font(.callout)

                            Picker(TroveL10n.t("vlm.brief.source_label", fallback: "素材来源"), selection: $selectedBoardId) {
                                ForEach(boards) { board in
                                    Text("\(board.name) (\(board.items.count))").tag(board.id)
                                }
                                Text(TroveL10n.f(
                                    "vlm.brief.current_sel",
                                    fallback: "当前选中素材（%d 项）",
                                    selectionFallbackIndices.count
                                ))
                                .tag(Self.selectionBoardSentinel)
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .accessibilityLabel(TroveL10n.t("vlm.brief.source_label", fallback: "素材来源"))
                        }

                        TextField(
                            TroveL10n.t("vlm.brief.goal_ph", fallback: "可选设计目标（如：新品发布会主视觉规范 / 移动端设计语言指南）"),
                            text: $customGoal
                        )
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(TroveL10n.t("vlm.brief.goal_a11y", fallback: "设计目标补充"))

                        HStack(spacing: 8) {
                            Button {
                                runGenerate()
                            } label: {
                                HStack(spacing: 6) {
                                    if isGenerating { ProgressView().controlSize(.mini) }
                                    Text(TroveL10n.t("vlm.brief.generate_btn", fallback: "生成视觉指导卡"))
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isGenerating || !canGenerate)

                            Spacer()

                            if !canGenerate && appState.libHandle != nil {
                                Text(TroveL10n.t("vlm.brief.empty_hint", fallback: "请先创建情绪板或在画布中选中至少 1 项参考素材"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if let err = errorMessage, !err.isEmpty {
                    copilotErrorBanner(err)
                }

                if let activeBrief = brief {
                    briefCard(activeBrief)
                }
            }
            .padding(20)
        }
        .troveSoftTopScrollEdge()
        .onAppear {
            if selectedBoardId.isEmpty {
                if let activeId = appState.activeMoodboardId, boards.contains(where: { $0.id == activeId }) {
                    selectedBoardId = activeId
                } else if let first = boards.first {
                    selectedBoardId = first.id
                } else {
                    selectedBoardId = Self.selectionBoardSentinel
                }
            }
        }
    }

    private func briefCard(_ activeBrief: VLMArtDirectionBrief) -> some View {
        AISurfaceCard(padded: false) {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(activeBrief.title)
                        .font(.title3.weight(.semibold))
                    if !activeBrief.sourceSummary.isEmpty {
                        Text(activeBrief.sourceSummary)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    if !activeBrief.conceptSummary.isEmpty {
                        Text(activeBrief.conceptSummary)
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !activeBrief.visualKeywords.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(activeBrief.visualKeywords, id: \.self) { kw in
                                    AIStatusBadge(kw, style: .accent)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                if !activeBrief.colorHexes.isEmpty || !activeBrief.colorRationale.isEmpty {
                    AISurfaceDivider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text(TroveL10n.t("vlm.brief.sec.color", fallback: "色彩策略"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if !activeBrief.colorHexes.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(activeBrief.colorHexes, id: \.self) { hex in
                                        HStack(spacing: 6) {
                                            Circle()
                                                .fill(vlmHexColor(hex))
                                                .frame(width: 14, height: 14)
                                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.5))
                                            Text(hex)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.primary)
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(Color.primary.opacity(0.05), in: Capsule())
                                    }
                                }
                            }
                        }
                        if !activeBrief.colorRationale.isEmpty {
                            Text(activeBrief.colorRationale)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }

                briefTextSection(
                    title: TroveL10n.t("vlm.brief.sec.lighting", fallback: "光影与氛围"),
                    text: activeBrief.lightingAndAtmosphere
                )
                briefTextSection(
                    title: TroveL10n.t("vlm.brief.sec.typography", fallback: "字体与排版建议"),
                    text: activeBrief.typographyNotes
                )
                briefTextSection(
                    title: TroveL10n.t("vlm.brief.sec.material", fallback: "材质与纹理参考"),
                    text: activeBrief.materialAndTextureNotes
                )

                if !activeBrief.dos.isEmpty || !activeBrief.donts.isEmpty {
                    AISurfaceDivider()
                    HStack(alignment: .top, spacing: 14) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Do")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.green)
                            ForEach(activeBrief.dos, id: \.self) { line in
                                Label(line, systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Don't")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                            ForEach(activeBrief.donts, id: \.self) { line in
                                Label(line, systemImage: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }

                briefTextSection(
                    title: TroveL10n.t("vlm.brief.sec.deliverable", fallback: "交付与后续建议"),
                    text: activeBrief.deliverableNotes
                )

                AISurfaceDivider()

                HStack(spacing: 8) {
                    if !appState.isWritable, appState.libHandle != nil {
                        Text(appState.readOnlyReasonMessage)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    }

                    Spacer(minLength: 8)

                    Button(TroveL10n.t("vlm.brief.copy_md", fallback: "复制 Markdown")) {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(activeBrief.toMarkdown(), forType: .string)
                        appState.showToast(
                            TroveL10n.t("vlm.brief.toast_copied", fallback: "已复制视觉指导卡 Markdown 到剪贴板"),
                            severity: .success
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(TroveL10n.t("vlm.brief.save_virtual", fallback: "存为虚拟资产")) {
                        appState.createVirtualAsset(
                            kind: .markdownNote,
                            name: activeBrief.title,
                            bodyText: activeBrief.toMarkdown(),
                            bodyJson: activeBrief.toBodyJSON(),
                            tags: Array(activeBrief.visualKeywords.prefix(6))
                        )
                        onDismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(appState.libHandle == nil || !appState.isWritable)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    @ViewBuilder
    private func briefTextSection(title: String, text: String) -> some View {
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            AISurfaceDivider()
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private func runGenerate() {
        isGenerating = true
        errorMessage = nil
        Task {
            do {
                brief = try await VLMCopilotEngine.generateArtDirectionBrief(
                    moodboard: effectiveBoard,
                    fallbackItemIndices: selectionFallbackIndices,
                    customGoal: customGoal,
                    appState: appState
                )
            } catch {
                errorMessage = error.localizedDescription
            }
            isGenerating = false
        }
    }
}

// MARK: - Pipeline 4: Long Video Contact Sheet / PDF Outline / Transcript Summary

private struct VLMMediaSummaryWorkflowView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var vlm: LocalVLMHub
    @ObservedObject private var selectionState: SelectionState

    init(appState: AppState, vlm: LocalVLMHub) {
        self.appState = appState
        self.vlm = vlm
        self._selectionState = ObservedObject(wrappedValue: appState.selectionState)
    }

    private struct CandidateAsset: Identifiable, Hashable {
        var id: UInt32 { itemIdx }
        let itemIdx: UInt32
        let label: String
    }

    @ViewState private var selectedItemIdx: UInt32 = UInt32.max
    @ViewState private var sourceMode: VLMMediaSummarySourceMode = .auto
    @ViewState private var isGenerating: Bool = false
    @ViewState private var errorMessage: String? = nil
    @ViewState private var summary: VLMMediaSummaryResult? = nil
    @ViewState private var previewImage: NSImage? = nil
    @ViewState private var isSavedToEnrichment: Bool = false

    private var candidates: [CandidateAsset] {
        guard let lib = appState.libHandle else { return [] }
        var seen = Set<UInt32>()
        var out: [CandidateAsset] = []

        func appendIfValid(_ idx: UInt32) {
            guard seen.insert(idx).inserted,
                  !appState.isItemHiddenInLockedVault(itemIdx: idx),
                  appState.isAIIndexingAllowed(itemIdx: idx),
                  let brief = lib.itemBrief(itemIdx: idx),
                  brief.isDeleted != true
            else { return }
            out.append(CandidateAsset(itemIdx: idx, label: "\(brief.name) (.\(brief.ext))"))
        }

        if let lb = appState.lightboxItemIdx { appendIfValid(lb) }
        if let primary = selectionState.primarySelectedIndex { appendIfValid(primary) }
        for idx in appState.orderedSelectedIndices().prefix(20) {
            appendIfValid(idx)
        }
        if out.isEmpty, let qh = appState.queryHandle, qh.total > 0 {
            let cap = min(qh.total, 200)
            for p in 0..<cap {
                guard let idx = qh.itemIdx(at: p),
                      let brief = lib.itemBrief(itemIdx: idx)
                else { continue }
                let extLower = AICoreMLSupport.normalizedExtension(brief.ext)
                if AICoreMLSupport.isVideoExtension(extLower)
                    || AICoreMLSupport.isPDFExtension(extLower)
                    || TroveFormat.audioExts.contains(extLower)
                {
                    appendIfValid(idx)
                    if out.count >= 20 { break }
                }
            }
        }
        return out
    }

    private var activeCandidateIdx: UInt32? {
        if candidates.contains(where: { $0.itemIdx == selectedItemIdx }) {
            return selectedItemIdx
        }
        return candidates.first?.itemIdx
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                AISurfaceCard {
                    VStack(alignment: .leading, spacing: 10) {
                        AISectionHeader(
                            TroveL10n.t("vlm.summary.target_sec", fallback: "选择长媒体素材与摘要管线"),
                            subtitle: TroveL10n.t("vlm.summary.target_sub", fallback: "支持 3×3 视频切点拼图、PDF 目录与正文、时间码语音转写稿")
                        )

                        if candidates.isEmpty {
                            Text(TroveL10n.t("vlm.summary.no_target", fallback: "请先在画布中选中一项视频、PDF 或音频素材"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            HStack(spacing: 10) {
                                Text(TroveL10n.t("vlm.summary.target_label", fallback: "目标素材"))
                                    .font(.callout)
                                Picker(TroveL10n.t("vlm.summary.target_label", fallback: "目标素材"), selection: $selectedItemIdx) {
                                    ForEach(candidates) { cand in
                                        Text(cand.label).tag(cand.itemIdx)
                                    }
                                }
                                .labelsHidden()
                                .pickerStyle(.menu)
                                .accessibilityLabel(TroveL10n.t("vlm.summary.target_label", fallback: "目标素材"))
                            }
                        }

                        Picker(TroveL10n.t("vlm.summary.mode_label", fallback: "解析通道"), selection: $sourceMode) {
                            ForEach(VLMMediaSummarySourceMode.allCases) { m in
                                Text(m.label).tag(m)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .accessibilityLabel(TroveL10n.t("vlm.summary.mode_label", fallback: "解析通道"))

                        HStack(spacing: 8) {
                            Button {
                                runGenerate()
                            } label: {
                                HStack(spacing: 6) {
                                    if isGenerating { ProgressView().controlSize(.mini) }
                                    Text(TroveL10n.t("vlm.summary.generate_btn", fallback: "生成结构化摘要"))
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(
                                isGenerating
                                    || activeCandidateIdx == nil
                                    || !LocalVLMHub.isStrictlyLoopbackURL(vlm.effectiveEndpoint)
                            )

                            Spacer()
                        }
                    }
                }

                if let err = errorMessage, !err.isEmpty {
                    copilotErrorBanner(err)
                }

                if let activeSummary = summary {
                    summaryCard(activeSummary)
                }
            }
            .padding(20)
        }
        .troveSoftTopScrollEdge()
        .onAppear {
            if selectedItemIdx == UInt32.max, let first = candidates.first {
                selectedItemIdx = first.itemIdx
            }
        }
    }

    private func summaryCard(_ activeSummary: VLMMediaSummaryResult) -> some View {
        AISurfaceCard(padded: false) {
            VStack(alignment: .leading, spacing: 0) {
                if let img = previewImage {
                    HStack {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity, maxHeight: 200)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 8)
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(activeSummary.itemName)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        AIStatusBadge(activeSummary.sourceMetaSummary, style: .neutral)
                        Spacer()
                        if isSavedToEnrichment {
                            AIStatusBadge(TroveL10n.t("vlm.summary.saved_badge", fallback: "已落库"), style: .active)
                        }
                    }

                    TextField(
                        TroveL10n.t("vlm.summary.caption_ph", fallback: "核心画面 / 内容摘要"),
                        text: Binding(
                            get: { summary?.caption ?? "" },
                            set: { next in
                                summary?.caption = next
                                isSavedToEnrichment = false
                            }
                        ),
                        axis: .vertical
                    )
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...5)
                    .accessibilityLabel(TroveL10n.t("vlm.summary.caption_ph", fallback: "核心画面 / 内容摘要"))

                    HStack(spacing: 6) {
                        if !activeSummary.style.isEmpty {
                            AIStatusBadge("风格：\(activeSummary.style)", style: .neutral)
                        }
                        if !activeSummary.lighting.isEmpty {
                            AIStatusBadge("光影：\(activeSummary.lighting)", style: .neutral)
                        }
                        if !activeSummary.mood.isEmpty {
                            AIStatusBadge("氛围：\(activeSummary.mood)", style: .neutral)
                        }
                    }

                    if !activeSummary.shadowTags.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(activeSummary.shadowTags, id: \.self) { tag in
                                    AIStatusBadge("#\(tag)", style: .accent)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                if !activeSummary.chapters.isEmpty {
                    AISurfaceDivider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text(TroveL10n.t("vlm.summary.chapters_sec", fallback: "关键章节 / 时间点"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(activeSummary.chapters) { ch in
                            HStack(alignment: .top, spacing: 8) {
                                Text(ch.marker)
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.10), in: Capsule())
                                VStack(alignment: .leading, spacing: 1.5) {
                                    Text(ch.headline)
                                        .font(.caption.weight(.medium))
                                    if !ch.detail.isEmpty {
                                        Text(ch.detail)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }

                if !activeSummary.takeaways.isEmpty {
                    AISurfaceDivider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text(TroveL10n.t("vlm.summary.takeaways_sec", fallback: "核心要点"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(activeSummary.takeaways, id: \.self) { item in
                            Text("• \(item)")
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }

                AISurfaceDivider()

                HStack(spacing: 8) {
                    if !appState.isWritable, appState.libHandle != nil {
                        Text(appState.readOnlyReasonMessage)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    }

                    Spacer(minLength: 8)

                    Button(TroveL10n.t("vlm.summary.copy_btn", fallback: "复制摘要")) {
                        let lines = [activeSummary.caption]
                            + activeSummary.chapters.map { "[\($0.marker)] \($0.headline) \($0.detail)" }
                            + activeSummary.takeaways.map { "• \($0)" }
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(lines.filter { !$0.isEmpty }.joined(separator: "\n"), forType: .string)
                        appState.showToast(
                            TroveL10n.t("vlm.summary.toast_copied", fallback: "已复制媒体摘要到剪贴板"),
                            severity: .success
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(TroveL10n.t("vlm.summary.persist_btn", fallback: "写入 AI 富化库")) {
                        guard let current = summary else { return }
                        VLMCopilotEngine.persistMediaSummaryToEnrichment(current, appState: appState)
                        isSavedToEnrichment = true
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(appState.libHandle == nil || summary == nil)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private func runGenerate() {
        guard let targetIdx = activeCandidateIdx else { return }
        isGenerating = true
        errorMessage = nil
        isSavedToEnrichment = false
        Task {
            do {
                let output = try await VLMCopilotEngine.generateMediaSummary(
                    itemIdx: targetIdx,
                    mode: sourceMode,
                    appState: appState
                )
                summary = output.result
                previewImage = output.contactSheetPreview
            } catch {
                errorMessage = error.localizedDescription
            }
            isGenerating = false
        }
    }
}

// MARK: - Local Private Helpers

private func copilotErrorBanner(_ message: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
        Image(systemName: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.orange)
        Text(message)
            .font(.caption)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 9)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.75)
    )
}

private func vlmHexColor(_ rawHex: String) -> Color {
    let cleaned = rawHex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
    guard cleaned.count == 6, let val = UInt64(cleaned, radix: 16) else {
        return Color.accentColor
    }
    let r = Double((val >> 16) & 0xFF) / 255.0
    let g = Double((val >> 8) & 0xFF) / 255.0
    let b = Double(val & 0xFF) / 255.0
    return Color(red: r, green: g, blue: b)
}
