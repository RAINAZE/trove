import AppKit
import ImageIO
import SwiftUI

// MARK: - Remote GPU Worker Taxonomy & Schema Tagging Workbench

struct RemoteTaxonomyWorkbenchSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    private enum ScopeChoice: String, CaseIterable, Identifiable {
        case selected
        case view20
        case view50
        case view100

        var id: String { rawValue }
    }

    @ViewState private var workerSettings: RemoteWorkerSettings = RemoteWorkerSettings.load()
    @ViewState private var scope: ScopeChoice = .selected
    @ViewState private var preset: RemoteTaxonomyPreset = .jewelryTaxonomy
    @ViewState private var whitelistText: String = RemoteTaxonomyPreset.jewelryTaxonomy.defaultCategories.joined(separator: "\n")
    @ViewState private var showWhitelistEditor: Bool = false
    @ViewState private var assignMatchingFolder: Bool = true
    @ViewState private var tagLowConfidenceReview: Bool = true

    @ViewState private var anchorCategory: String = RemoteTaxonomyPreset.jewelryTaxonomy.defaultCategories.first ?? "Colar/18K"
    @ViewState private var isSeedingAnchors: Bool = false

    @ViewState private var isRunning: Bool = false
    @ViewState private var runningTask: Task<Void, Never>? = nil
    @ViewState private var progressFraction: Double = 0
    @ViewState private var statusBanner: String? = nil
    @ViewState private var statusIsError: Bool = false

    @ViewState private var results: [RemoteClassificationItemResult] = []
    @ViewState private var isApplyingAll: Bool = false

    private var parsedCategories: [String] {
        whitelistText
            .components(separatedBy: CharacterSet(charactersIn: "\n,，;；"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private var selectedCount: Int {
        appState.orderedSelectedIndices().count
    }

    private var currentViewTotal: Int {
        appState.queryHandle?.total ?? 0
    }

    private var resolvedTargets: [RemoteClassificationTarget] {
        guard let lib = appState.libHandle else { return [] }
        let indices: [UInt32]
        switch scope {
        case .selected:
            let sel = appState.orderedSelectedIndices()
            indices = Array(sel.prefix(200))
        case .view20:
            indices = currentViewIndices(limit: 20)
        case .view50:
            indices = currentViewIndices(limit: 50)
        case .view100:
            indices = currentViewIndices(limit: 100)
        }
        var out: [RemoteClassificationTarget] = []
        out.reserveCapacity(indices.count)
        for idx in indices {
            guard let brief = lib.itemBrief(itemIdx: idx),
                  let orig = lib.originalPath(itemIdx: idx),
                  !brief.id.isEmpty
            else { continue }
            out.append(
                RemoteClassificationTarget(
                    id: brief.id,
                    itemIdx: idx,
                    name: brief.name,
                    ext: brief.ext,
                    originalPath: orig,
                    thumbPath: lib.thumbPath(itemIdx: idx),
                    existingTags: brief.tags
                )
            )
        }
        return out
    }

    private var highConfidencePendingCount: Int {
        results.filter { $0.ok && !$0.needsReview && !$0.appliedToLibrary }.count
    }

    private var needsReviewCount: Int {
        results.filter { $0.ok && $0.needsReview }.count
    }

    private var failedCount: Int {
        results.filter { !$0.ok }.count
    }

    private var libraryKey: String {
        let p = appState.libraryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.isEmpty { return "default" }
        return URL(fileURLWithPath: p).lastPathComponent
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    workerStatusCard
                    controlsCard
                    if preset == .jewelryTaxonomy {
                        anchorSeedingCard
                    }
                    actionAndProgressBar
                    if !results.isEmpty {
                        resultsSection
                    } else if !isRunning {
                        emptyHintCard
                    }
                }
                .padding(18)
            }
        }
        .frame(width: 880, height: 660)
        .onAppear {
            workerSettings = RemoteWorkerSettings.load()
            if selectedCount == 0 {
                scope = .view20
            } else {
                scope = .selected
            }
        }
        .onDisappear {
            runningTask?.cancel()
            runningTask = nil
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "server.rack")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(TroveL10n.t("remote.workbench.title", fallback: "外置算力分类与打标工作台"))
                    .font(.headline)
                Text(TroveL10n.t("remote.workbench.subtitle", fallback: "Mac 端压缩 ≤768px 视觉帧发往 Colab L4 / 局域网 GPU Worker，结果回写本机资源库"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(TroveL10n.t("common.done", fallback: "完成")) {
                runningTask?.cancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: - Worker Connection Status

    private var workerStatusCard: some View {
        let isEnabled = workerSettings.mode != .disabled
        let endpoint = workerSettings.mode == .cloudApi ? workerSettings.cloudAPIURL : workerSettings.lanWorkerURL

        return HStack(spacing: 12) {
            Circle()
                .fill(isEnabled ? Color.green : Color.orange)
                .frame(width: 9, height: 9)

            VStack(alignment: .leading, spacing: 2) {
                if isEnabled {
                    Text(
                        TroveL10n.f(
                            "remote.workbench.worker.ready",
                            fallback: "已配置算力机：%@",
                            endpoint.isEmpty ? "（未填写 URL）" : endpoint
                        )
                    )
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    Text(
                        workerSettings.cloudFallbackEnabled
                            ? TroveL10n.t("remote.workbench.worker.fallback_on", fallback: "模式：算力机优先，离线允许回退云端 API")
                            : TroveL10n.t("remote.workbench.worker.fallback_off", fallback: "模式：仅外置算力机推理（不回退云端）")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                    Text(TroveL10n.t("remote.workbench.worker.disabled_title", fallback: "外置算力机尚未启用"))
                        .font(.callout.weight(.medium))
                    Text(TroveL10n.t("remote.workbench.worker.disabled_desc", fallback: "请先打开「设置 → 智能中心」，选择 Colab L4 / 局域网算力机并填入隧道 URL 与 Token。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button(TroveL10n.t("remote.workbench.action.reload_cfg", fallback: "刷新配置")) {
                workerSettings = RemoteWorkerSettings.load()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button(TroveL10n.t("remote.workbench.action.open_settings", fallback: "算力机设置…")) {
                appState.openSettings(tab: .intelligence)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(12)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Controls

    private var controlsCard: some View {
        let targetsCount = resolvedTargets.count

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(TroveL10n.t("remote.workbench.scope.label", fallback: "待处理素材范围"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Picker("", selection: $scope) {
                        Text(
                            TroveL10n.f("remote.workbench.scope.selected", fallback: "当前选中 (%d 项)", selectedCount)
                        )
                        .tag(ScopeChoice.selected)
                        Text(
                            TroveL10n.f("remote.workbench.scope.view20", fallback: "当前视图前 20 项（共 %d）", currentViewTotal)
                        )
                        .tag(ScopeChoice.view20)
                        Text(
                            TroveL10n.f("remote.workbench.scope.view50", fallback: "当前视图前 50 项（共 %d）", currentViewTotal)
                        )
                        .tag(ScopeChoice.view50)
                        Text(
                            TroveL10n.f("remote.workbench.scope.view100", fallback: "当前视图前 100 项（共 %d）", currentViewTotal)
                        )
                        .tag(ScopeChoice.view100)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 240)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(TroveL10n.t("remote.workbench.preset.label", fallback: "任务预设 / 受控词表"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Picker("", selection: $preset) {
                        ForEach(RemoteTaxonomyPreset.allCases) { p in
                            Text(p.title).tag(p)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 250)
                }

                Spacer()

                Text(TroveL10n.f("remote.workbench.target_count", fallback: "就绪：%d 项", targetsCount))
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
            }

            Text(preset.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 16) {
                if preset == .jewelryTaxonomy {
                    Toggle(
                        TroveL10n.t("remote.workbench.opt.assign_folder", fallback: "高置信度同步归入已有同名文件夹"),
                        isOn: $assignMatchingFolder
                    )
                    .toggleStyle(.checkbox)
                    .font(.caption)
                }

                Toggle(
                    TroveL10n.t("remote.workbench.opt.tag_review", fallback: "低置信度自动加标 #待复核"),
                    isOn: $tagLowConfidenceReview
                )
                .toggleStyle(.checkbox)
                .font(.caption)

                Spacer()

                if preset == .jewelryTaxonomy {
                    Button(
                        showWhitelistEditor
                            ? TroveL10n.f("remote.workbench.whitelist.hide", fallback: "收起词表 (%d)", parsedCategories.count)
                            : TroveL10n.f("remote.workbench.whitelist.edit", fallback: "编辑受控词表 (%d 类)", parsedCategories.count)
                    ) {
                        showWhitelistEditor.toggle()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if preset == .jewelryTaxonomy && showWhitelistEditor {
                VStack(alignment: .leading, spacing: 4) {
                    Text(TroveL10n.t("remote.workbench.whitelist.hint", fallback: "每行一个标准分类（模型只能从以下枚举中严格二选一/多选一，杜绝发散词）："))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $whitelistText)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(height: 108)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                        )
                }
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Reference Anchor Seeding Bar

    private var anchorSeedingCard: some View {
        let cats = parsedCategories
        return HStack(spacing: 10) {
            Image(systemName: "pin.circle.fill")
                .foregroundStyle(Color.accentColor)
            Text(TroveL10n.t("remote.workbench.anchor.label", fallback: "沉淀基准样图锚点："))
                .font(.caption.weight(.medium))

            Picker("", selection: $anchorCategory) {
                ForEach(cats, id: \.self) { c in
                    Text(c).tag(c)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 170)

            Button {
                seedSelectedAsAnchors()
            } label: {
                if isSeedingAnchors {
                    ProgressView().controlSize(.mini)
                } else {
                    Text(
                        TroveL10n.f(
                            "remote.workbench.anchor.btn",
                            fallback: "将当前选中 (%d 项) 写入算力机锚点",
                            selectedCount
                        )
                    )
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(selectedCount == 0 || isSeedingAnchors || workerSettings.mode == .disabled || cats.isEmpty)

            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Action & Progress Bar

    private var actionAndProgressBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if isRunning {
                    Button(TroveL10n.t("remote.workbench.action.stop", fallback: "停止推理")) {
                        runningTask?.cancel()
                        runningTask = nil
                        isRunning = false
                        setStatus(TroveL10n.t("remote.workbench.status.cancelled", fallback: "已停止远程推理任务"), isError: false)
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button {
                        startRemoteInference()
                    } label: {
                        Label(
                            TroveL10n.t("remote.workbench.action.start", fallback: "开始远程分类 / 打标"),
                            systemImage: "sparkles"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(resolvedTargets.isEmpty || appState.libHandle == nil)
                }

                if highConfidencePendingCount > 0 {
                    Button {
                        applyAllHighConfidence()
                    } label: {
                        if isApplyingAll {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label(
                                TroveL10n.f(
                                    "remote.workbench.action.apply_high",
                                    fallback: "一键应用高置信度结果 (%d 项)",
                                    highConfidencePendingCount
                                ),
                                systemImage: "checkmark.circle.fill"
                            )
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(isApplyingAll || !appState.isWritable)
                }

                Spacer()

                if !results.isEmpty {
                    HStack(spacing: 8) {
                        summaryPill(
                            text: TroveL10n.f("remote.workbench.pill.total", fallback: "共 %d", results.count),
                            color: .secondary
                        )
                        if needsReviewCount > 0 {
                            summaryPill(
                                text: TroveL10n.f("remote.workbench.pill.review", fallback: "待复核 %d", needsReviewCount),
                                color: .orange
                            )
                        }
                        if failedCount > 0 {
                            summaryPill(
                                text: TroveL10n.f("remote.workbench.pill.failed", fallback: "失败 %d", failedCount),
                                color: .red
                            )
                        }
                    }
                }
            }

            if isRunning {
                ProgressView(value: progressFraction, total: 1.0)
                    .progressViewStyle(.linear)
            }

            if let msg = statusBanner {
                HStack(spacing: 6) {
                    Image(systemName: statusIsError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                        .foregroundStyle(statusIsError ? Color.orange : Color.accentColor)
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(statusIsError ? Color.orange : Color.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    // MARK: - Results List

    private var resultsSection: some View {
        let cats = parsedCategories
        return VStack(alignment: .leading, spacing: 8) {
            Text(TroveL10n.t("remote.workbench.results.title", fallback: "推理结果与人工纠偏（下拉改选分类即自动回传 Worker 强化记忆）"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            VStack(spacing: 6) {
                ForEach(results) { item in
                    resultRow(item, categories: cats)
                }
            }
        }
    }

    private func resultRow(_ item: RemoteClassificationItemResult, categories: [String]) -> some View {
        HStack(alignment: .center, spacing: 10) {
            RemoteWorkbenchThumbView(path: item.target.thumbPath ?? item.target.originalPath)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.target.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    if let prov = item.providerUsed, !prov.isEmpty {
                        Text(prov)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                if !item.ok {
                    Text(item.errorMessage ?? "推理失败")
                        .font(.caption)
                        .foregroundStyle(Color.red)
                        .lineLimit(2)
                } else {
                    HStack(spacing: 6) {
                        if let cat = item.effectiveCategory {
                            Text(cat)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(
                                    (item.needsReview ? Color.orange : Color.green).opacity(0.16),
                                    in: Capsule()
                                )
                        } else if !item.extractedTags.isEmpty {
                            Text(item.extractedTags.prefix(4).map { "#\($0)" }.joined(separator: " "))
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                                .lineLimit(1)
                        }

                        Text(String(format: "%.0f%%", item.confidence * 100))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(item.needsReview ? Color.orange : Color.green)

                        if item.needsReview {
                            Text(TroveL10n.t("remote.workbench.badge.review", fallback: "待复核"))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(Color.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                        }
                    }

                    if !item.structuredSummary.isEmpty {
                        Text(item.structuredSummary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 8)

            if item.ok {
                if preset == .jewelryTaxonomy && !categories.isEmpty {
                    Menu {
                        ForEach(categories, id: \.self) { cat in
                            Button(cat) {
                                correctAndApply(itemId: item.id, newCategory: cat)
                            }
                        }
                    } label: {
                        Label(
                            TroveL10n.t("remote.workbench.action.correct", fallback: "纠偏"),
                            systemImage: "slider.horizontal.3"
                        )
                        .font(.caption)
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)
                    .disabled(!appState.isWritable)
                }

                if item.appliedToLibrary {
                    Label(
                        TroveL10n.t("remote.workbench.badge.applied", fallback: "已应用"),
                        systemImage: "checkmark.circle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(Color.green)
                } else {
                    Button(TroveL10n.t("remote.workbench.action.apply_one", fallback: "应用")) {
                        applySingleResult(itemId: item.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!appState.isWritable)
                }
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var emptyHintCard: some View {
        VStack(spacing: 6) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 24))
                .foregroundStyle(.secondary)
            Text(TroveL10n.t("remote.workbench.empty.title", fallback: "准备就绪，随时发往 Colab L4 / 独显算力机"))
                .font(.callout.weight(.medium))
            Text(TroveL10n.t("remote.workbench.empty.desc", fallback: "点击「开始远程分类 / 打标」后，客户端会在本机压缩 ≤768px 预览图发往算力机，不上传原图、不锁死 UI。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }

    private func summaryPill(text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
    }

    // MARK: - Actions

    private func currentViewIndices(limit: Int) -> [UInt32] {
        guard let qh = appState.queryHandle, qh.total > 0 else { return [] }
        let cap = min(qh.total, limit)
        var out: [UInt32] = []
        out.reserveCapacity(cap)
        for p in 0..<cap {
            if let idx = qh.itemIdx(at: p) { out.append(idx) }
        }
        return out
    }

    private func setStatus(_ message: String, isError: Bool) {
        statusBanner = message
        statusIsError = isError
    }

    private func startRemoteInference() {
        workerSettings = RemoteWorkerSettings.load()
        let targets = resolvedTargets
        guard !targets.isEmpty else {
            setStatus(TroveL10n.t("remote.workbench.err.no_targets", fallback: "当前范围内没有可处理的素材"), isError: true)
            return
        }
        let cfg = workerSettings
        let currentPreset = preset
        let cats = parsedCategories
        let libId = libraryKey

        isRunning = true
        progressFraction = 0.03
        results = []
        setStatus(TroveL10n.t("remote.workbench.status.starting", fallback: "正在准备图片并连接算力机…"), isError: false)

        runningTask?.cancel()
        runningTask = Task {
            do {
                let batchResults = try await RemoteTaxonomyDispatchService.runBatchClassification(
                    settings: cfg,
                    libraryId: libId,
                    preset: currentPreset,
                    categories: cats,
                    targets: targets
                ) { msg, frac in
                    Task { @MainActor in
                        self.statusBanner = msg
                        self.statusIsError = false
                        self.progressFraction = frac
                    }
                }
                await MainActor.run {
                    self.results = batchResults
                    self.isRunning = false
                    self.progressFraction = 1.0
                    let okN = batchResults.filter { $0.ok }.count
                    self.setStatus(
                        TroveL10n.f(
                            "remote.workbench.status.done",
                            fallback: "远程推理完成：成功 %d / %d 项（请核对后点击应用）",
                            okN,
                            batchResults.count
                        ),
                        isError: okN == 0
                    )
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.isRunning = false
                }
            } catch {
                await MainActor.run {
                    self.isRunning = false
                    self.setStatus(error.localizedDescription, isError: true)
                }
            }
        }
    }

    private func applySingleResult(itemId: String) {
        guard let idx = results.firstIndex(where: { $0.id == itemId }) else { return }
        let item = results[idx]
        guard item.ok else { return }
        guard appState.isWritable else {
            setStatus(appState.readOnlyReasonMessage, isError: true)
            return
        }
        Task {
            let ok = await writeResultToLibrary(item)
            await MainActor.run {
                if ok, let cur = self.results.firstIndex(where: { $0.id == itemId }) {
                    self.results[cur].appliedToLibrary = true
                }
            }
        }
    }

    private func applyAllHighConfidence() {
        guard appState.isWritable else {
            setStatus(appState.readOnlyReasonMessage, isError: true)
            return
        }
        let pending = results.filter { $0.ok && !$0.needsReview && !$0.appliedToLibrary }
        guard !pending.isEmpty else { return }
        isApplyingAll = true

        Task {
            var appliedIds = Set<String>()
            for item in pending {
                if await writeResultToLibrary(item) {
                    appliedIds.insert(item.id)
                }
            }
            await MainActor.run {
                for i in self.results.indices where appliedIds.contains(self.results[i].id) {
                    self.results[i].appliedToLibrary = true
                }
                self.isApplyingAll = false
                let msg = TroveL10n.f(
                    "remote.workbench.status.applied_all",
                    fallback: "已将 %d 项高置信度分类/标签写入本机资源库",
                    appliedIds.count
                )
                self.setStatus(msg, isError: false)
                self.appState.showToast(msg)
            }
        }
    }

    private func correctAndApply(itemId: String, newCategory: String) {
        guard let idx = results.firstIndex(where: { $0.id == itemId }) else { return }
        let originalCat = results[idx].predictedCategory
        results[idx].correctedCategory = newCategory
        let updatedItem = results[idx]
        let cfg = workerSettings
        let schemaId = preset.rawValue
        let libId = libraryKey

        Task {
            let wrote = await writeResultToLibrary(updatedItem, forceReviewCleared: true)
            var feedbackMsg = ""
            do {
                try await RemoteTaxonomyDispatchService.sendFeedbackCorrection(
                    settings: cfg,
                    libraryId: libId,
                    schemaId: schemaId,
                    assetId: updatedItem.id,
                    assetHint: updatedItem.target.name,
                    originalCategory: originalCat,
                    correctedCategory: newCategory
                )
                feedbackMsg = "并已同步纠偏至算力机记忆库"
            } catch {
                feedbackMsg = "（算力机纠偏回传失败：\(error.localizedDescription)）"
            }
            await MainActor.run {
                if let cur = self.results.firstIndex(where: { $0.id == itemId }) {
                    self.results[cur].appliedToLibrary = wrote
                }
                self.setStatus("已将「\(updatedItem.target.name)」改判为 \(newCategory)，\(feedbackMsg)", isError: !wrote)
            }
        }
    }

    private func seedSelectedAsAnchors() {
        workerSettings = RemoteWorkerSettings.load()
        guard let lib = appState.libHandle else { return }
        let sel = Array(appState.orderedSelectedIndices().prefix(30))
        guard !sel.isEmpty else { return }
        let targetCat = anchorCategory
        let cfg = workerSettings
        let libId = libraryKey
        let schemaId = preset.rawValue

        var items: [(id: String, name: String)] = []
        for idx in sel {
            if let brief = lib.itemBrief(itemIdx: idx), !brief.id.isEmpty {
                items.append((brief.id, brief.name))
            }
        }
        guard !items.isEmpty else { return }
        isSeedingAnchors = true

        Task {
            var okCount = 0
            var lastErr: String? = nil
            for it in items {
                do {
                    try await RemoteTaxonomyDispatchService.sendFeedbackCorrection(
                        settings: cfg,
                        libraryId: libId,
                        schemaId: schemaId,
                        assetId: it.id,
                        assetHint: it.name,
                        originalCategory: nil,
                        correctedCategory: targetCat
                    )
                    okCount += 1
                } catch {
                    lastErr = error.localizedDescription
                }
            }
            await MainActor.run {
                self.isSeedingAnchors = false
                if okCount > 0 {
                    self.setStatus("已将 \(okCount)/\(items.count) 张样图沉淀为「\(targetCat)」基准锚点", isError: false)
                } else {
                    self.setStatus(lastErr ?? "锚点写入失败", isError: true)
                }
            }
        }
    }

    private func writeResultToLibrary(
        _ item: RemoteClassificationItemResult,
        forceReviewCleared: Bool = false
    ) async -> Bool {
        var tagsToAdd: [String] = []
        if let cat = item.effectiveCategory, !cat.isEmpty {
            tagsToAdd.append(cat)
        } else {
            tagsToAdd.append(contentsOf: item.extractedTags)
        }
        if tagLowConfidenceReview && item.needsReview && !forceReviewCleared {
            tagsToAdd.append("待复核")
        }

        var spec: [String: Any] = [:]
        if !tagsToAdd.isEmpty {
            spec["addTags"] = tagsToAdd
        }
        if forceReviewCleared {
            spec["removeTags"] = ["待复核"]
        }
        if assignMatchingFolder,
           let cat = item.effectiveCategory,
           let folderId = RemoteTaxonomyDispatchService.matchFolderId(forCategory: cat, in: appState.folderTree)
        {
            spec["addFolders"] = [folderId]
        }
        guard !spec.isEmpty else { return false }
        return await appState.updateItemsAsync(ids: [item.id], spec: spec)
    }
}

// MARK: - Lightweight Local Thumbnail Preview

private struct RemoteWorkbenchThumbView: View {
    let path: String
    @ViewState private var cgImage: CGImage? = nil

    var body: some View {
        ZStack {
            Color.primary.opacity(0.06)
            if let cg = cgImage {
                Image(decorative: cg, scale: 1.0)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: path) {
            let p = path
            let loaded: CGImage? = await Task.detached(priority: .utility) {
                let url = URL(fileURLWithPath: p)
                guard FileManager.default.fileExists(atPath: p),
                      let src = CGImageSourceCreateWithURL(url as CFURL, nil)
                else { return nil }
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 96,
                ]
                return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
            }.value
            await MainActor.run {
                self.cgImage = loaded
            }
        }
    }
}
