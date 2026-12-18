import AppKit
import SwiftUI

/// Out-of-library non-duplicate whitelist persistence (`STATE_DIR/dup_ignore/<library_key>.json`).
enum DuplicateIgnoreWhitelistStore {
    static func fileURL(for libraryPath: String) -> URL? {
        let trimmed = libraryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let key = TrovePaths.libraryKey(for: URL(fileURLWithPath: trimmed))
        let dir = TrovePaths.ensureDirectory(TrovePaths.stateRoot().appendingPathComponent("dup_ignore", isDirectory: true))
        return dir.appendingPathComponent("\(key).json")
    }

    static func signature(for itemIds: [String]) -> String {
        itemIds.sorted().joined(separator: "|")
    }

    static func load(for libraryPath: String) -> Set<String> {
        guard let url = fileURL(for: libraryPath),
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Set(list)
    }

    static func save(_ set: Set<String>, for libraryPath: String) -> Bool {
        guard let url = fileURL(for: libraryPath) else { return false }
        do {
            try AICoreMLSupport.writeAtomicJSON(Array(set).sorted(), to: url)
            return true
        } catch { return false }
    }
}

struct DuplicatesSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var controller: DuplicateScanController
    @Environment(\.dismiss) private var dismiss

    init(appState: AppState) {
        self.appState = appState
        self._controller = ObservedObject(wrappedValue: appState.duplicateController)
    }

    @ViewState private var ignoredSignatures: Set<String> = []
    @ViewState private var showIgnored = false
    @ViewState private var lastIgnored: String?
    @ViewState private var mergeTagsAndFolders: Bool = true
    @ViewState private var pendingMergeGroup: DuplicateGroupInfo? = nil
    @ViewState private var showMergeAllConfirm: Bool = false
    @ViewState private var previewItem: DuplicateItemEntry? = nil
    @ViewState private var previewCompareGroup: DuplicateGroupInfo? = nil
    @ViewState private var rebindRequest: DuplicateRebindSheet?
    @ViewState private var pendingPair: DuplicateGroupInfo?
    @ViewState private var deselectedGroupIds: Set<String> = []

    private var selectedGroupsForBatchMerge: [DuplicateGroupInfo] {
        activeGroups.filter { !deselectedGroupIds.contains($0.id) && controller.advice[$0.id]?.canMerge == true }
    }

    private var mode: DuplicateScanModeOption { controller.mode }
    private var keepPolicy: DuplicateKeepPolicy { controller.keepPolicy }
    private var threshold: Double { controller.threshold }
    private var visualMinCosine: Double { controller.visualMinCosine }
    private var videoMaxHamming: Double { controller.videoMaxHamming }
    private var ignoreTinyFiles: Bool { controller.ignoreTinyFiles }
    private var isScanning: Bool { controller.isScanning }
    private var isMerging: Bool { controller.isMerging }
    private var mergingGroupId: String? { controller.mergingGroupId }
    private var scanResult: DuplicateScanResult? { controller.scanResult }
    private var visualBackendNote: String { controller.visualBackendNote }
    private var videoQualityByItemId: [String: VideoQualityMetrics] { controller.videoQualityByItemId }
    private var videoScanProgress: VideoDedupScanProgress? { controller.videoScanProgress }
    private var videoSkippedDatalessCount: Int { controller.videoSkippedDatalessCount }
    private var keepIdOverrides: [String: String] {
        get { controller.keepIdOverrides }
        nonmutating set { controller.keepIdOverrides = newValue }
    }
    private var feedbackText: String? {
        get { controller.feedbackText }
        nonmutating set { controller.feedbackText = newValue }
    }
    private var feedbackIsWarning: Bool {
        get { controller.feedbackIsWarning }
        nonmutating set { controller.feedbackIsWarning = newValue }
    }

    private var activeGroups: [DuplicateGroupInfo] {
        guard let groups = scanResult?.groups else { return [] }
        return groups.filter { grp in
            let sig = DuplicateIgnoreWhitelistStore.signature(for: grp.items.map(\.id))
            return !ignoredSignatures.contains(sig)
        }
    }

    private var totalDropCount: Int {
        selectedGroupsForBatchMerge.reduce(0) { $0 + max(0, $1.items.count - 1) }
    }

    private var totalReclaimableBytes: UInt64 {
        selectedGroupsForBatchMerge.reduce(UInt64(0)) { acc, grp in
            let keepId = resolvedKeepId(for: grp)
            let dropBytes = grp.items
                .filter { $0.id != keepId }
                .reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
            return acc + dropBytes
        }
    }

    private func resolvedKeepId(for group: DuplicateGroupInfo) -> String {
        if group.mode != "companions", let overrideId = keepIdOverrides[group.id],
           group.items.contains(where: { $0.id == overrideId })
        {
            return overrideId
        }
        return recommendedKeepIdForPolicy(in: group)
    }

    private func recommendedKeepIdForPolicy(in group: DuplicateGroupInfo) -> String {
        if group.mode == "companions" { return group.recommendedKeepId }
        return controller.advice[group.id]?.keep[keepPolicy.rawValue] ?? group.recommendedKeepId
    }

    var body: some View {
        Group {
            if let cmpGroup = previewCompareGroup {
                duplicateInlineABComparePane(group: cmpGroup)
            } else if let item = previewItem {
                duplicateLargePreviewPane(item: item)
            } else {
                VStack(spacing: 0) {
                    headerBar
                    Divider()
                    controlsStrip
                    Divider()

                    if !appState.isWritable {
                        AIWarningBanner(appState.readOnlyReasonMessage)
                            .padding(.horizontal, 20)
                            .padding(.top, 12)
                    }

                    if let msg = feedbackText {
                        feedbackBanner(msg, isWarning: feedbackIsWarning)
                            .padding(.horizontal, 20)
                            .padding(.top, 12)
                    }

                    contentArea

                    Divider()
                    if mode != .companions { footerBar }
                }
            }
        }
        .frame(width: 960, height: 700)
        .sheet(item: $rebindRequest) { request in
            DuplicateRebindView(state: appState, request: request) {
                controller.startScan(appState: appState)
            }
        }
        .sheet(isPresented: $showIgnored) {
            IgnoredDuplicateGroups(appState: appState, signatures: ignoredSignatures,
                restore: { restoreIgnored($0) }, restoreAll: { restoreIgnored(nil) })
        }
        .onAppear {
            ignoredSignatures = DuplicateIgnoreWhitelistStore.load(for: appState.libraryPath)
            // Reconnect seamlessly to live background scan or cached results without restarting.
            if !controller.isScanning && (controller.scanResult == nil || controller.scannedLibraryPath != appState.libraryPath || controller.revision != appState.libHandle?.rev || controller.vaultRevision != appState.privacyVault.stateRevision) {
                startScan()
            }
        }
        .troveOnChange(of: appState.privacyVault.stateRevision) { _, _ in
            previewCompareGroup = nil
            pendingMergeGroup = nil
            pendingPair = nil
            startScan()
        }
        .alert(ReferenceText.t("pair"), isPresented: Binding(
            get: { pendingPair != nil }, set: { if !$0 { pendingPair = nil } }
        ), presenting: pendingPair) { group in
            Button(ReferenceText.t("pair")) { controller.pair(group, state: appState) }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
        } message: { _ in
            Text(ReferenceText.t("pairConfirm"))
        }
        .alert(
            mode == .videoQuality
                ? TroveL10n.t("dup.video.confirm_title", fallback: "确认洗版合并此视频重复组？")
                : TroveL10n.t("dup.confirm.title", fallback: "确认合并此重复组？"),
            isPresented: Binding(
                get: { pendingMergeGroup != nil },
                set: { if !$0 { pendingMergeGroup = nil } }
            ),
            presenting: pendingMergeGroup
        ) { group in
            Button(
                mode == .videoQuality
                    ? TroveL10n.t("dup.video.confirm_action", fallback: "洗版合并并清理低画质副本")
                    : TroveL10n.t("dup.confirm.action", fallback: "合并并清理副本"),
                role: .destructive
            ) {
                pendingMergeGroup = nil
                executeMergeGroup(group)
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                pendingMergeGroup = nil
            }
        } message: { group in
            let keepId = resolvedKeepId(for: group)
            let keepName = group.items.first(where: { $0.id == keepId })?.name ?? keepId
            let dropCount = max(0, group.items.count - 1)
            let destLabel = appState.isInPlaceLibrary
                ? TroveL10n.t("term.hidden_assets", fallback: "已隐藏")
                : TroveL10n.t("term.trash", fallback: "废纸篓")
            let mergeNote = mergeTagsAndFolders
                ? TroveL10n.t("dup.confirm.inherit_meta", fallback: "并自动继承被删项的标签、文件夹、最高评分、精选标记、笔记与视频时间标记")
                : TroveL10n.t("dup.confirm.no_inherit_meta", fallback: "不继承被删项的元数据")
            Text(TroveL10n.f("dup.ui.confirm_msg", fallback: "将保留「%@」，把其余 %d 个副本移至%@，%@。", keepName, dropCount, destLabel, mergeNote))
        }
        .alert(TroveL10n.t("dup.confirm_all.title", fallback: "确认合并已选重复组？"), isPresented: $showMergeAllConfirm) {
            Button(TroveL10n.f("dup.ui.merge_all_confirm_btn", fallback: "合并已选 (%d 组)", selectedGroupsForBatchMerge.count), role: .destructive) {
                executeMergeAll()
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
        } message: {
            let mergeNote = mergeTagsAndFolders
                ? TroveL10n.t("dup.confirm_all.inherit_meta", fallback: "被删项的标签、文件夹、评分、筛选、笔记与视频标记将自动继承到各组保留项中。")
                : TroveL10n.t("dup.confirm_all.no_inherit_meta", fallback: "不会继承被删项的元数据。")
            if appState.isInPlaceLibrary {
                Text(TroveL10n.f("dup.ui.merge_all_msg_inplace", fallback: "将处理共 %d 组重复素材，在索引中隐藏 %d 个冗余副本（不删除本地磁盘原文件，释放 0 B 磁盘空间）。%@", selectedGroupsForBatchMerge.count, totalDropCount, mergeNote))
            } else {
                Text(TroveL10n.f("dup.ui.merge_all_msg_trash", fallback: "将处理共 %d 组重复素材，把 %d 个冗余副本移至废纸篓（预计释放 %@）。%@", selectedGroupsForBatchMerge.count, totalDropCount, TroveFormat.bytesU64(totalReclaimableBytes), mergeNote))
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .symbolRenderingMode(.hierarchical)

            VStack(alignment: .leading, spacing: 2) {
                Text(TroveL10n.t("dup.ui.title", fallback: "多信号重复与相似素材中心"))
                    .font(.headline)
                Text(mode.shortHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if let recent = lastIgnored, ignoredSignatures.contains(recent) {
                Button(TroveL10n.t("delivery.maint.undo", fallback: "撤销忽略")) { restoreIgnored(recent) }.controlSize(.small)
            }
            if appState.workbench.db != nil {
                Button(ReferenceText.t("restore")) {
                    rebindRequest = DuplicateRebindSheet(plan: nil, revision: appState.libHandle?.rev ?? 0)
                }.controlSize(.small).disabled(isMerging || isScanning)
            }
            if !ignoredSignatures.isEmpty {
                Button(TroveL10n.f("delivery.maint.ignored", fallback: "已忽略的组 (%d)", ignoredSignatures.count)) { showIgnored = true }
                    .buttonStyle(.bordered).controlSize(.small)
            }

            Button(
                (isScanning || isMerging)
                    ? TroveL10n.t("action.run_in_background", fallback: "后台继续")
                    : TroveL10n.t("common.done", fallback: "完成")
            ) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Controls Strip

    private var controlsStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Picker(TroveL10n.t("dup.ui.mode_label", fallback: "查重模式"), selection: $controller.mode) {
                    ForEach(DuplicateScanModeOption.allCases) { opt in
                        Text(opt.label).tag(opt)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .disabled(isMerging)
                .frame(width: 225)
                .accessibilityLabel(TroveL10n.t("dup.ui.mode_a11y", fallback: "选择查重算法模式"))
                .troveOnChange(of: controller.mode) { _, _ in
                    startScan()
                }

                if mode != .companions {
                Picker(TroveL10n.t("dup.ui.keep_policy", fallback: "自动保留策略"), selection: $controller.keepPolicy) {
                    ForEach(DuplicateKeepPolicy.allCases) { p in
                        Text(p.label).tag(p)
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(width: 180)
                .accessibilityLabel(TroveL10n.t("dup.ui.keep_policy", fallback: "自动保留策略"))
                .troveOnChange(of: controller.keepPolicy) { _, _ in
                    keepIdOverrides.removeAll()
                }

                Toggle(TroveL10n.t("dup.ui.ignore_tiny", fallback: "忽略 <1 KB"), isOn: $controller.ignoreTinyFiles)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .troveOnChange(of: controller.ignoreTinyFiles) { _, _ in
                        startScan()
                    }
                }

                Spacer(minLength: 6)

                if isScanning {
                    Button(TroveL10n.t("dup.ui.cancel_scan", fallback: "取消扫描")) {
                        controller.cancelScan()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button {
                    startScan()
                } label: {
                    HStack(spacing: 5) {
                        if isScanning {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption)
                        }
                        Text(isScanning
                            ? TroveL10n.t("dup.ui.scanning_btn", fallback: "扫描中…")
                            : TroveL10n.t("dup.ui.rescan_btn", fallback: "重新扫描"))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isScanning || isMerging || appState.libHandle == nil)
                .accessibilityLabel(TroveL10n.t("dup.ui.rescan_a11y", fallback: "重新扫描重复素材"))
            }

            if mode == .similar {
                HStack(spacing: 10) {
                    Text(TroveL10n.t("dup.ui.dhash_label", fallback: "dHash 汉明距离"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    Slider(value: $controller.threshold, in: 0...7, step: 1) { editing in
                        if !editing { startScan() }
                    }
                    .frame(width: 210)
                    .controlSize(.small)
                    .disabled(isScanning || isMerging)
                    .accessibilityLabel(TroveL10n.t("dup.ui.dhash_a11y", fallback: "dHash 相似灵敏度阈值"))

                    let tInt = Int(threshold.rounded())
                    AIStatusBadge(TroveL10n.f("dup.ui.dhash_badge", fallback: "阈值 %d · %@", tInt, sensitivityLabel(tInt)), style: tInt <= 3 ? .accent : .warning)

                    Spacer()

                    Text(TroveL10n.t("dup.ui.dhash_hint", fallback: "数值越小越严格（0 = 几乎一致，7 = 宽松近似）"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            } else if mode == .visual {
                HStack(spacing: 10) {
                    Text(TroveL10n.t("dup.ui.visual_label", fallback: "视觉相似度下限"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    Slider(value: $controller.visualMinCosine, in: 0.86...0.98, step: 0.01) { editing in
                        if !editing { startScan() }
                    }
                    .frame(width: 210)
                    .controlSize(.small)
                    .disabled(isScanning || isMerging)
                    .accessibilityLabel(TroveL10n.t("dup.ui.visual_a11y", fallback: "视觉近重复相似度阈值"))

                    AIStatusBadge("≥ \(Int((visualMinCosine * 100).rounded()))%", style: visualMinCosine >= 0.92 ? .accent : .warning)

                    if !visualBackendNote.isEmpty {
                        AIStatusBadge(visualBackendNote, style: .neutral)
                    }

                    Spacer()

                    Text(TroveL10n.t("dup.ui.visual_hint", fallback: "自动校验团直径，避免链式误合并；支持一键转为叠放组"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            } else if mode == .videoQuality {
                HStack(spacing: 10) {
                    Text(TroveL10n.t("dup.video.hamming_label", fallback: "4 帧视觉容差"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    Slider(value: $controller.videoMaxHamming, in: 4...16, step: 1) { editing in
                        if !editing { startScan() }
                    }
                    .frame(width: 190)
                    .controlSize(.small)
                    .disabled(isScanning || isMerging)
                    .accessibilityLabel(TroveL10n.t("dup.video.hamming_a11y", fallback: "视频 4 帧 dHash 视觉容差"))

                    let hInt = Int(videoMaxHamming.rounded())
                    AIStatusBadge("≤ \(hInt)/64", style: hInt <= 10 ? .accent : .warning)

                    if videoSkippedDatalessCount > 0 {
                        AIStatusBadge(
                            TroveL10n.f("dup.video.skipped_cloud", fallback: "已跳过 %d 个云端视频", videoSkippedDatalessCount),
                            style: .neutral
                        )
                    }

                    Spacer()

                    Text(TroveL10n.t("dup.video.rank_hint", fallback: "自动推荐保留最高画质（分辨率 → HDR/位深 → 码率 → 体积）"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            if let res = scanResult, !isScanning {
                HStack(spacing: 8) {
                    AIStatusBadge(TroveL10n.f("dup.ui.stat_groups", fallback: "共 %d 组", activeGroups.count), style: activeGroups.isEmpty ? .neutral : .accent)
                    AIStatusBadge(TroveL10n.f("dup.ui.stat_dups", fallback: "冗余副本 %d 项", totalDropCount), style: totalDropCount > 0 ? .warning : .neutral)
                    if appState.isInPlaceLibrary {
                        AIStatusBadge(TroveL10n.t("dup.ui.stat_inplace", fallback: "仅索引隐藏（不动磁盘 · 释放 0 B）"), style: .neutral)
                    } else {
                        AIStatusBadge(TroveL10n.f("dup.ui.stat_reclaim", fallback: "可释放 %@", TroveFormat.bytesU64(totalReclaimableBytes)), style: totalReclaimableBytes > 0 ? .active : .neutral)
                    }
                    if res.scannedCount > 0 {
                        Text(TroveL10n.f("dup.ui.stat_scanned", fallback: "已扫描 %@ 项（缓存命中 %@）", TroveFormat.count(res.scannedCount), TroveFormat.count(res.cachedCount)))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    if res.capped {
                        AIStatusBadge(TroveL10n.t("dup.ui.stat_capped", fallback: "结果已截断"), style: .warning)
                    }
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Color.primary.opacity(0.025))
    }

    private func sensitivityLabel(_ value: Int) -> String {
        switch value {
        case 0: return TroveL10n.t("dup.ui.sens.strictest", fallback: "极严")
        case 1...2: return TroveL10n.t("dup.ui.sens.strict", fallback: "严格")
        case 3...4: return TroveL10n.t("dup.ui.sens.balanced", fallback: "平衡推荐")
        case 5...6: return TroveL10n.t("dup.ui.sens.relaxed", fallback: "较宽松")
        default: return TroveL10n.t("dup.ui.sens.loose", fallback: "宽松")
        }
    }

    // MARK: - Main Content

    @ViewBuilder
    private var contentArea: some View {
        if isScanning {
            VStack(spacing: 12) {
                if mode == .videoQuality, let prog = videoScanProgress, prog.total > 0 {
                    ProgressView(value: Double(prog.completed), total: Double(max(1, prog.total)))
                        .progressViewStyle(.linear)
                        .frame(width: 300)
                    Text(prog.stageDescription)
                        .font(.subheadline.weight(.medium))
                    Text(TroveL10n.f(
                        "dup.video.scan_progress_detail",
                        fallback: "已分析 %d / %d 个本地视频（缓存命中 %d）",
                        prog.completed,
                        prog.total,
                        prog.cachedHits
                    ))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    Button(TroveL10n.t("dup.video.cancel_scan", fallback: "取消扫描")) {
                        controller.cancelScan()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    ProgressView()
                        .controlSize(.large)
                    Text(scanningMessage)
                        .font(.subheadline.weight(.medium))
                    Text(TroveL10n.t("dup.ui.scan_cache_note", fallback: "大库指纹缓存存放于库外目录，不修改任何原始资产文件。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if mode == .videoQuality {
                        Button(TroveL10n.t("dup.video.cancel_scan", fallback: "取消扫描")) {
                            controller.cancelScan()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if activeGroups.isEmpty {
            TroveEmptyStateView {
                Label(emptyStateTitle, systemImage: "checkmark.seal")
            } description: {
                Text(emptyStateDescription)
            } actions: {
                if mode == .visual
                    && appState.semanticEngine.indexedCount < 2
                    && appState.vision.indexedPrintCount < 2
                {
                    Button(TroveL10n.t("dup.ui.open_ai_studio", fallback: "前往智能中心建立索引…")) {
                        dismiss()
                        appState.openAIStudio(tab: .overview)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(Array(activeGroups.enumerated()), id: \.element.id) { index, group in
                        duplicateGroupCard(group, index: index + 1)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
        }
    }

    private var scanningMessage: String {
        switch mode {
        case .companions: return ReferenceText.t("pairScan")
        case .exact: return TroveL10n.t("dup.ui.scan_exact", fallback: "正在计算文件哈希并比对精确重复…")
        case .similar: return TroveL10n.t("dup.ui.scan_similar", fallback: "正在计算感知哈希 (dHash) 并聚类视觉相似图片…")
        case .visual: return TroveL10n.t("dup.ui.scan_visual", fallback: "正在执行语义向量与 FeaturePrint Rev 2 深度视觉近重复聚类…")
        case .videoQuality: return TroveL10n.t("dup.video.scanning", fallback: "正在分析本地视频 4 帧视觉指纹与画质参数…")
        }
    }

    private var emptyStateTitle: String {
        switch mode {
        case .companions: return ReferenceText.t("pairEmpty")
        case .exact: return TroveL10n.t("dup.ui.empty_exact", fallback: "未发现精确重复素材")
        case .similar: return TroveL10n.t("dup.ui.empty_similar", fallback: "未发现 dHash 感知相似素材")
        case .visual: return TroveL10n.t("dup.ui.empty_visual", fallback: "未发现视觉近重复素材")
        case .videoQuality: return TroveL10n.t("dup.video.empty_title", fallback: "未发现同内容不同画质的重复视频")
        }
    }

    private var emptyStateDescription: String {
        switch mode {
        case .companions: return ReferenceText.t("pairHint")
        case .exact:
            return TroveL10n.t("dup.ui.empty_exact_desc", fallback: "当前资源库中没有内容完全相同的重复文件，可切换至「感知 (dHash)」、「视觉近重复 (AI)」或「视频洗版去重」继续排查。")
        case .similar:
            return TroveL10n.f("dup.ui.empty_similar_desc", fallback: "当前阈值（%d）下未发现视觉相似分组，可适当提高阈值后重新扫描。", Int(threshold.rounded()))
        case .visual:
            if appState.semanticEngine.indexedCount < 2 && appState.vision.indexedPrintCount < 2 {
                return TroveL10n.t("dup.ui.empty_visual_unindexed", fallback: "尚未建立语义索引或离线视觉特征缓存，请先在智能中心完成索引后再运行 AI 视觉查重。")
            }
            return TroveL10n.f("dup.ui.empty_visual_desc", fallback: "当前相似度阈值（≥ %d%%）下未发现近重复分组，可调低阈值重试。", Int((visualMinCosine * 100).rounded()))
        case .videoQuality:
            return TroveL10n.f(
                "dup.video.empty_desc",
                fallback: "当前 4 帧容差（≤ %d/64）下未发现可洗版的重复视频；可适当提高容差后重试（云端未下载视频已安全跳过）。",
                Int(videoMaxHamming.rounded())
            )
        }
    }

    private func duplicateGroupCard(_ group: DuplicateGroupInfo, index: Int) -> some View {
        let keepId = resolvedKeepId(for: group)
        let policyRecommendedId = recommendedKeepIdForPolicy(in: group)
        let canMerge = controller.advice[group.id]?.canMergeKeeping(keepId) == true
        let isBusyGroup = mergingGroupId == group.id
        let isVideoGroup = (mode == .videoQuality)
            || (group.items.filter { TroveFormat.isVideoExt($0.ext) }.count >= 2)
        let dropBytes = group.items
            .filter { $0.id != keepId }
            .reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }

        return AISurfaceCard(padded: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { controller.advice[group.id]?.canMerge == true && !deselectedGroupIds.contains(group.id) },
                            set: { checked in
                                if checked {
                                    deselectedGroupIds.remove(group.id)
                                } else {
                                    deselectedGroupIds.insert(group.id)
                                }
                            }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .disabled(isMerging || controller.advice[group.id]?.canMerge != true)
                    .help(TroveL10n.t("dup.ui.group_select_help", fallback: "勾选以纳入批量合并范围"))

                    Text(mode == .videoQuality
                        ? TroveL10n.f("dup.video.group_title", fallback: "视频重复组 #%d", index)
                        : TroveL10n.f("dup.ui.group_title", fallback: "重复组 #%d", index))
                        .font(.subheadline.weight(.semibold))

                    AIStatusBadge(TroveL10n.f("wall.section.item_count", fallback: "%d 项", group.items.count), style: .neutral)

                    if mode == .similar {
                        AIStatusBadge(TroveL10n.f("dup.ui.dhash_dist", fallback: "dHash 距离 %d", group.distance), style: group.distance <= 2 ? .accent : .warning)
                    } else if mode == .visual {
                        let simPct = max(0, min(100, 100 - group.distance))
                        AIStatusBadge(TroveL10n.f("dup.ui.visual_sim", fallback: "视觉相似 %d%%", simPct), style: simPct >= 95 ? .accent : .warning)
                    } else if mode == .videoQuality {
                        AIStatusBadge(
                            TroveL10n.f("dup.video.distance_badge", fallback: "4帧距离 %d/64", group.distance),
                            style: group.distance <= 5 ? .accent : .warning
                        )
                    }

                    if !canMerge {
                        Label(ReferenceText.t("protected"), systemImage: "lock.shield")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if appState.isInPlaceLibrary {
                        let dropCount = max(0, group.items.count - 1)
                        Text(TroveL10n.f("dup.ui.group_inplace", fallback: "仅索引隐藏 %d 项（不释放磁盘空间）", dropCount))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(TroveL10n.f("dup.ui.stat_reclaim", fallback: "可释放 %@", TroveFormat.bytesU64(dropBytes)))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    if group.items.count >= 2 {
                        Button {
                            previewCompareGroup = group
                        } label: {
                            Label(
                                TroveL10n.t("dup.ui.inline_ab_btn", fallback: "并排预览"),
                                systemImage: "rectangle.split.2x1"
                            )
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isMerging)
                        .help(TroveL10n.t("dup.ui.inline_ab_help", fallback: "在当前窗口内并排对照保留项与副本细节（不丢失列表位置）"))

                        Button {
                            openVideoCompare(for: group, keepId: keepId)
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.caption)
                                .frame(minWidth: 20, minHeight: 16)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isMerging)
                        .help(isVideoGroup
                            ? TroveL10n.t("dup.video.compare_quality_hint", fallback: "打开双视频同步卷帘对比画质与码率细节")
                            : TroveL10n.t("dup.ui.compare_fullscreen_hint", fallback: "在全屏对比舞台中打开此组进行像素级检查"))
                        .accessibilityLabel(TroveL10n.f("dup.video.compare_quality_a11y", fallback: "对比重复组 %d 的画质细节", index))
                    }

                    Button {
                        ignoreGroup(group)
                    } label: {
                        Label(TroveL10n.t("dup.ui.ignore_btn", fallback: "忽略此组"), systemImage: "eye.slash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isMerging)
                    .help(TroveL10n.t("dup.ui.ignore_help", fallback: "加入非重复忽略列表，后续扫描不再提示此组"))
                    .accessibilityLabel(TroveL10n.f("dup.ui.ignore_a11y", fallback: "忽略重复组 %d 并加入忽略列表", index))

                    Button {
                        convertGroupToStack(group, index: index, keepId: keepId)
                    } label: {
                        Label(TroveL10n.t("dup.ui.stack_btn", fallback: "转为叠放组"), systemImage: "square.stack.3d.up")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isMerging || group.items.count < 2)
                    .help(TroveL10n.t("dup.ui.stack_help", fallback: "不删除任何文件，将此组聚合为叠放组并设保留项为封面"))
                    .accessibilityLabel(TroveL10n.f("dup.ui.stack_a11y", fallback: "将重复组 %d 转为叠放组", index))

                    if mode == .companions, let row = controller.advice[group.id] {
                        Button(ReferenceText.t("pair")) { pendingPair = group }
                            .buttonStyle(.bordered).controlSize(.small)
                            .disabled(!appState.isWritable || isMerging || appState.libraryKind == .eagleLegacy
                                || !row.canPair(primaryID: keepId)
                                || group.items.contains { $0.id != keepId && controller.referenceTitles[$0.id] != nil })
                    } else {
                    Button {
                        pendingMergeGroup = group
                    } label: {
                        HStack(spacing: 4) {
                            if isBusyGroup {
                                ProgressView()
                                    .controlSize(.mini)
                            }
                            if mode == .videoQuality {
                                if isBusyGroup {
                                    Text(TroveL10n.t("dup.merging", fallback: "合并中…"))
                                } else if mergeTagsAndFolders {
                                    Text(TroveL10n.t("dup.video.upgrade_merge", fallback: "洗版合并（继承标签·评分·笔记·标记）"))
                                } else {
                                    Text(TroveL10n.t("dup.video.upgrade_merge_no_meta", fallback: "洗版合并（不继承元数据）"))
                                }
                            } else {
                                Text(isBusyGroup
                                    ? TroveL10n.t("dup.merging", fallback: "合并中…")
                                    : TroveL10n.t("dup.ui.merge_group", fallback: "合并此组"))
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!appState.isWritable || isMerging || group.items.count < 2 || !canMerge)
                    .accessibilityLabel(TroveL10n.f("dup.ui.merge_group_a11y", fallback: "合并并清理重复组 %d", index))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if let row = controller.advice[group.id] {
                    adviceBar(group, row: row, keepId: keepId)
                }
                AISurfaceDivider(inset: 14)

                VStack(spacing: 8) {
                    ForEach(group.items) { item in
                        duplicateItemRow(
                            item: item,
                            group: group,
                            isKept: item.id == keepId,
                            isRecommended: item.id == policyRecommendedId
                        ) {
                            if mode != .companions { keepIdOverrides[group.id] = item.id }
                        }
                    }
                }
                .padding(12)
            }
        }
    }

    private func adviceBar(_ group: DuplicateGroupInfo, row: DuplicateAdvice, keepId: String) -> some View {
        HStack {
            Text(row.relations.map(ReferenceText.t).joined(separator: " · "))
                .foregroundStyle(.secondary)
            Spacer()
            if group.mode == "exact", !row.protected.isEmpty, appState.workbench.db != nil,
               let plan = appState.duplicateRebindPlan(group, keep: keepId) {
                Button(ReferenceText.t("remap")) {
                    rebindRequest = DuplicateRebindSheet(plan: plan, revision: controller.revision)
                }.controlSize(.small).disabled(isMerging || appState.workbench.loading)
            }
            if appState.libraryKind != .eagleLegacy {
                Menu(ReferenceText.t("version")) {
                    ForEach(group.items.filter { $0.id != keepId }) { item in
                        Button(item.name + "." + item.ext) {
                            guard appState.libHandle?.rev == controller.revision,
                                  !appState.isItemHiddenInLockedVault(itemId: item.id),
                                  !appState.isItemHiddenInLockedVault(itemId: keepId) else { return }
                            appState.createAssetLink(srcId: item.id, dstId: keepId, linkKind: "derived_from") { ok in
                                if ok { startScan() }
                            }
                        }
                    }
                }
                .menuStyle(.borderlessButton).fixedSize()
                .disabled(!appState.isWritable || isMerging)
                .help(ReferenceText.t("versionHint"))
            }
        }
        .font(.caption)
        .padding(.horizontal, 14).padding(.bottom, 8)
    }

    private func reason(_ item: DuplicateItemEntry, group: DuplicateGroupInfo) -> String {
        guard let row = controller.advice[group.id] else { return "" }
        var labels = (row.protected[item.id] ?? []).filter { $0 != "project" }.map(ReferenceText.t)
        if let titles = controller.referenceTitles[item.id] {
            labels.append(ReferenceText.t("usedBy") + " " + titles.joined(separator: " · "))
        }
        if let sharp = row.sharpness[item.id] {
            labels.append(ReferenceText.t("sharpness") + " " + String(format: "%.2f", sharp))
        }
        if !item.tags.isEmpty || !item.folders.isEmpty {
            labels.append(ReferenceText.t("metadata") + " " + String(item.tags.count + item.folders.count))
        }
        return labels.joined(separator: " · ")
    }

    private func duplicateItemRow(
        item: DuplicateItemEntry,
        group: DuplicateGroupInfo,
        isKept: Bool,
        isRecommended: Bool,
        onSelectKeep: @escaping () -> Void
    ) -> some View {
        let thumbPath: String? = resolvedPreviewPath(for: item)
        let videoQuality = videoQualityByItemId[item.id]
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        return HStack(spacing: 14) {
            Button(action: onSelectKeep) {
                HStack(spacing: 14) {
                    ZStack(alignment: .topLeading) {
                        AsyncItemThumbnailView(itemId: item.id, path: thumbPath, maxPixel: 240)
                            .frame(width: 88, height: 88)
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                            )

                        Image(systemName: isKept ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(isKept ? Color.green : Color.secondary.opacity(0.75))
                            .background(Circle().fill(.background).padding(1.5))
                            .offset(x: -5, y: -5)
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(item.name)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)

                            if !item.ext.isEmpty {
                                Text(item.ext.uppercased())
                                    .font(.caption2.monospaced().weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            }

                            if let q = videoQuality, !q.resolutionTierLabel.isEmpty {
                                AIStatusBadge(q.resolutionTierLabel, style: .accent)
                            }

                            if let q = videoQuality, let hdrBadge = q.hdrBitDepthBadge {
                                AIStatusBadge(hdrBadge, style: q.isHDR ? .active : .neutral)
                            }

                            if isKept {
                                let keepText: String = {
                                    if mode == .videoQuality && isRecommended {
                                        return TroveL10n.t("dup.video.recommended_master", fallback: "保留 · 最高画质推荐")
                                    }
                                    return isRecommended
                                        ? TroveL10n.t("dup.ui.keep_rec", fallback: "保留 · 策略推荐")
                                        : TroveL10n.t("dup.ui.keep", fallback: "保留")
                                }()
                                AIStatusBadge(keepText, style: .active)
                                if isRecommended, mode != .companions {
                                    AIStatusBadge(keepPolicy.label, style: .accent)
                                }
                            } else if controller.advice[group.id]?.canMergeKeeping(resolvedKeepId(for: group)) != true {
                                AIStatusBadge(ReferenceText.t("retained"), style: .neutral)
                            } else {
                                AIStatusBadge(
                                    appState.isInPlaceLibrary
                                        ? TroveL10n.t("dup.ui.will_hide", fallback: "将隐藏")
                                        : TroveL10n.t("dup.ui.will_trash", fallback: "将移至废纸篓"),
                                    style: .warning
                                )
                            }

                            Spacer(minLength: 4)
                        }

                        let details = reason(item, group: group)
                        if !details.isEmpty {
                            Text(details).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(details)
                        }
                        HStack(spacing: 10) {
                            if item.width > 0 && item.height > 0 {
                                Label("\(item.width) × \(item.height)", systemImage: "aspectratio")
                            }
                            if let q = videoQuality {
                                if let fps = q.formattedFPS {
                                    Label(fps, systemImage: "speedometer")
                                }
                                if !q.codec.isEmpty {
                                    Label(q.codec, systemImage: "film")
                                }
                                if let br = q.formattedBitRate {
                                    Label(br, systemImage: "waveform.path.ecg")
                                }
                                if q.durationSeconds > 0 {
                                    Label(TroveFormat.duration(q.durationSeconds), systemImage: "clock")
                                }
                            }
                            Label(TroveFormat.bytes(item.size), systemImage: "internaldrive")
                            if item.star > 0 {
                                Text(String(repeating: "★", count: min(5, item.star)))
                                    .foregroundStyle(.orange)
                            }
                            if !item.folders.isEmpty {
                                Label(TroveL10n.f("dup.ui.folder_count", fallback: "%d 文件夹", item.folders.count), systemImage: "folder")
                            }
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                        if !item.tags.isEmpty {
                            HStack(spacing: 4) {
                                ForEach(item.tags.prefix(6), id: \.self) { t in
                                    Text("#\(t)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.primary.opacity(0.05), in: Capsule())
                                }
                                if item.tags.count > 6 {
                                    Text("+\(item.tags.count - 6)")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }

                        if !item.path.isEmpty {
                            Text(item.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                isKept
                    ? TroveL10n.f("dup.ui.row_a11y_kept", fallback: "%@，已设为保留项", item.name)
                    : TroveL10n.f("dup.ui.row_a11y_drop", fallback: "%@，将作为副本处理，点按设为保留项", item.name)
            )

            VStack(spacing: 4) {
                Button {
                    previewItem = item
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .frame(minWidth: 24, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(TroveL10n.t("dup.ui.zoom_help", fallback: "放大预览此素材细节"))
                .accessibilityLabel(TroveL10n.f("dup.ui.zoom_a11y", fallback: "放大预览 %@", item.name))

                Button {
                    if let idx = appState.itemIndex(forItemId: item.id) {
                        appState.libHandle?.revealItem(itemIdx: idx)
                    } else if !item.path.isEmpty {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                    }
                } label: {
                    Image(systemName: "folder")
                        .font(.caption)
                        .frame(minWidth: 24, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示"))
                .accessibilityLabel(TroveL10n.f("dup.ui.reveal_a11y", fallback: "在 Finder 中显示 %@", item.name))

                Button {
                    appState.revealAndSelectItem(itemId: item.id)
                    dismiss()
                } label: {
                    Image(systemName: "scope")
                        .font(.caption)
                        .frame(minWidth: 24, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(TroveL10n.t("dup.ui.locate_help", fallback: "在资源库中定位"))
                .accessibilityLabel(TroveL10n.f("dup.ui.locate_a11y", fallback: "在资源库中定位 %@", item.name))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            isKept ? Color.green.opacity(0.08) : Color.primary.opacity(0.025),
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                isKept ? Color.green.opacity(0.45) : Color.primary.opacity(0.07),
                lineWidth: isKept ? 1.0 : 0.5
            )
        )
        .opacity(isKept ? 1.0 : 0.88)
    }

    private func duplicateInlineABComparePane(group: DuplicateGroupInfo) -> some View {
        let keepId = resolvedKeepId(for: group)
        let keepItem = group.items.first(where: { $0.id == keepId }) ?? group.items.first
        let dupItem = group.items.first(where: { $0.id != keepItem?.id })
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    previewCompareGroup = nil
                } label: {
                    Label(
                        TroveL10n.t("dup.ui.back_to_list", fallback: "返回重复列表"),
                        systemImage: "chevron.backward"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)

                Text(TroveL10n.t("dup.ui.inline_ab_title", fallback: "并排细节对照"))
                    .font(.headline)

                Spacer()

                if group.items.count >= 2 {
                    Button {
                        previewCompareGroup = nil
                        openVideoCompare(for: group, keepId: keepId)
                    } label: {
                        Label(TroveL10n.t("dup.ui.open_fullscreen_compare", fallback: "全屏像素对比"), systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider()

            HStack(spacing: 14) {
                if let a = keepItem {
                    inlineABCard(item: a, isKeepSlot: true, group: group)
                }
                if let b = dupItem {
                    inlineABCard(item: b, isKeepSlot: false, group: group)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func inlineABCard(item: DuplicateItemEntry, isKeepSlot: Bool, group: DuplicateGroupInfo) -> some View {
        let resolved = resolvedLargePreviewPath(for: item)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                AIStatusBadge(
                    isKeepSlot
                        ? TroveL10n.t("dup.ui.keep", fallback: "保留")
                        : (appState.isInPlaceLibrary
                            ? TroveL10n.t("dup.ui.will_hide", fallback: "将隐藏")
                            : TroveL10n.t("dup.ui.will_trash", fallback: "将移至废纸篓")),
                    style: isKeepSlot ? .active : .warning
                )
                Text(item.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if !isKeepSlot {
                    Button(TroveL10n.t("dup.ui.set_as_keep", fallback: "改选保留此项")) {
                        keepIdOverrides[group.id] = item.id
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            Text("\(item.ext.uppercased()) · \(item.width)×\(item.height) · \(TroveFormat.bytes(item.size))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            AsyncItemThumbnailView(itemId: item.id, path: resolved.path, maxPixel: 1200)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(isKeepSlot ? Color.green.opacity(0.55) : Color.primary.opacity(0.12), lineWidth: isKeepSlot ? 1.5 : 0.7)
                )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func duplicateLargePreviewPane(item: DuplicateItemEntry) -> some View {
        let resolved = resolvedLargePreviewPath(for: item)
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    previewItem = nil
                } label: {
                    Label(
                        TroveL10n.t("dup.ui.back_to_list", fallback: "返回重复列表"),
                        systemImage: "chevron.backward"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .font(.headline)
                        .lineLimit(1)
                    HStack(spacing: 8) {
                        Text("\(item.ext.uppercased()) · \(item.width)×\(item.height) · \(TroveFormat.bytes(item.size))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if resolved.usedFallbackThumb {
                            AIStatusBadge(TroveL10n.t("dup.ui.cloud_thumb", fallback: "原文件在云端 · 缩略图预览"), style: .neutral)
                        }
                    }
                }

                Spacer(minLength: 8)

                Button(TroveL10n.t("dup.ui.open_lightbox", fallback: "在灯箱打开")) {
                    previewItem = nil
                    dismiss()
                    appState.revealAndSelectItem(itemId: item.id)
                    if let idx = appState.itemIndex(forItemId: item.id) {
                        appState.openLightbox(itemIdx: idx)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider()

            AsyncItemThumbnailView(itemId: item.id, path: resolved.path, maxPixel: 1440)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(20)
        }
    }

    private func resolvedLargePreviewPath(for item: DuplicateItemEntry) -> (path: String?, usedFallbackThumb: Bool) {
        let fm = FileManager.default
        if let idx = appState.itemIndex(forItemId: item.id) {
            let origPath = appState.libHandle?.originalPath(itemIdx: idx)
            let thumbPath = appState.libHandle?.thumbPath(itemIdx: idx)
            if let orig = origPath, !orig.isEmpty {
                let isDataless = appState.cloudProvider.isDataless(path: orig)
                if !isDataless && fm.fileExists(atPath: orig) {
                    return (orig, false)
                }
                if let thumb = thumbPath, !thumb.isEmpty {
                    return (thumb, isDataless)
                }
            }
            if let thumb = thumbPath, !thumb.isEmpty {
                return (thumb, false)
            }
        }
        if !item.path.isEmpty {
            let isDataless = appState.cloudProvider.isDataless(path: item.path)
            if !isDataless && fm.fileExists(atPath: item.path) {
                return (item.path, false)
            }
        }
        return (resolvedPreviewPath(for: item), false)
    }

    private func resolvedPreviewPath(for item: DuplicateItemEntry) -> String? {
        if let idx = appState.itemIndex(forItemId: item.id) {
            return appState.libHandle?.thumbPath(itemIdx: idx)
                ?? appState.libHandle?.originalPath(itemIdx: idx)
                ?? (item.path.isEmpty ? nil : item.path)
        }
        return item.path.isEmpty ? nil : item.path
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 12) {
            Toggle(
                mode == .videoQuality
                    ? TroveL10n.t("dup.video.inherit_toggle", fallback: "洗版合并时继承标签、文件夹、评分、筛选、笔记与视频标记")
                    : TroveL10n.t("dup.inherit_toggle", fallback: "合并被删项的标签、文件夹、评分、笔记与视频标记到保留项"),
                isOn: $mergeTagsAndFolders
            )
            .toggleStyle(.checkbox)
            .font(.callout)

            Spacer(minLength: 8)

            Button {
                showMergeAllConfirm = true
            } label: {
                HStack(spacing: 5) {
                    if isMerging && mergingGroupId == nil {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(
                        selectedGroupsForBatchMerge.count == activeGroups.count
                            ? TroveL10n.f("dup.ui.merge_all_btn", fallback: "合并已选重复组 (%d)", selectedGroupsForBatchMerge.count)
                            : TroveL10n.f("dup.ui.merge_selected_btn", fallback: "合并已选 (%d/%d 组)", selectedGroupsForBatchMerge.count, activeGroups.count)
                    )
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .disabled(!appState.isWritable || isScanning || isMerging || selectedGroupsForBatchMerge.isEmpty)
            .accessibilityLabel(TroveL10n.t("dup.ui.merge_all_a11y", fallback: "合并当前已选重复组"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func feedbackBanner(_ message: String, isWarning: Bool) -> some View {
        TroveFeedbackBanner(
            message: message,
            isWarning: isWarning,
            cornerRadius: 10,
            verticalPadding: 8,
            lineLimit: 2
        ) {
            feedbackText = nil
        }
    }

    // MARK: - Actions

    private func openVideoCompare(for group: DuplicateGroupInfo, keepId: String) {
        var orderedIds: [String] = []
        if let keep = group.items.first(where: { $0.id == keepId }) {
            orderedIds.append(keep.id)
        }
        for item in group.items where item.id != keepId {
            orderedIds.append(item.id)
        }
        let indices = orderedIds.compactMap { appState.itemIndex(forItemId: $0) }
        guard indices.count >= 2 else {
            feedbackText = TroveL10n.t("dup.video.compare_unavailable", fallback: "无法在当前资源库定位待对比的视频项。")
            feedbackIsWarning = true
            return
        }
        dismiss()
        appState.startReview(.compare, indices: indices, source: .group, slots: 2)
    }

    private func restoreIgnored(_ signature: String?) {
        let updated = signature.map { ignoredSignatures.subtracting([$0]) } ?? []
        guard DuplicateIgnoreWhitelistStore.save(updated, for: appState.libraryPath) else {
            appState.showToast(TroveL10n.t("delivery.maint.cannotSave", fallback: "无法保存忽略列表，原有设置已保留。"), severity: .error)
            return
        }
        ignoredSignatures = updated
        feedbackText = signature == nil ? TroveL10n.t("dup.ui.ignore_reset_msg", fallback: "已恢复所有被忽略的非重复组") : TroveL10n.t("delivery.maint.restored", fallback: "此组已恢复，其他忽略设置保持不变。")
        feedbackIsWarning = false
    }

    private func ignoreGroup(_ group: DuplicateGroupInfo) {
        let sig = DuplicateIgnoreWhitelistStore.signature(for: group.items.map(\.id))
        guard DuplicateIgnoreWhitelistStore.save(ignoredSignatures.union([sig]), for: appState.libraryPath) else {
            appState.showToast(TroveL10n.t("delivery.maint.cannotSave", fallback: "无法保存忽略列表，原有设置已保留。"), severity: .error)
            return
        }
        ignoredSignatures.insert(sig)
        lastIgnored = sig
        feedbackText = TroveL10n.t("dup.ui.ignored_msg", fallback: "已将此组加入非重复忽略列表，后续扫描将自动忽略。")
        feedbackIsWarning = false
    }

    private func convertGroupToStack(_ group: DuplicateGroupInfo, index: Int, keepId: String) {
        let ids = group.items.map(\.id)
        guard ids.count >= 2 else { return }
        if let stk = appState.extendedMeta.createStack(
            name: TroveL10n.f("dup.ui.stack_name", fallback: "近似叠放 #%d", index),
            memberIds: ids,
            leadItemId: keepId
        ) {
            appState.recomputeLayoutOnly()
            feedbackText = TroveL10n.f("dup.ui.stack_created", fallback: "已转为叠放组「%@」（保留项设为封面，未删除任何文件）。", stk.name)
            feedbackIsWarning = false
        } else {
            feedbackText = appState.isWritable ? TroveL10n.t("dup.ui.stack_failed", fallback: "创建叠放组失败。") : appState.readOnlyReasonMessage
            feedbackIsWarning = true
        }
    }

    private func startScan() {
        controller.startScan(appState: appState)
    }

    private func executeMergeGroup(_ group: DuplicateGroupInfo) {
        let keepId = resolvedKeepId(for: group)
        controller.executeMergeGroup(
            group,
            keepId: keepId,
            mergeMeta: mergeTagsAndFolders,
            appState: appState
        )
    }

    private func executeMergeAll() {
        let groups = selectedGroupsForBatchMerge
        guard !groups.isEmpty else { return }
        var effectiveOverrides = keepIdOverrides
        for g in groups where effectiveOverrides[g.id] == nil {
            effectiveOverrides[g.id] = resolvedKeepId(for: g)
        }
        controller.executeMergeAll(
            groups: groups,
            keepIdOverrides: effectiveOverrides,
            mergeMeta: mergeTagsAndFolders,
            appState: appState
        )
    }
}
