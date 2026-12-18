import AppKit
import Combine
import Foundation

// MARK: - Detached Duplicate Scan Enums

enum DuplicateScanModeOption: String, CaseIterable, Identifiable, Sendable {
    case companions
    case exact = "exact"
    case similar = "similar"
    case visual = "visual"
    case videoQuality = "video_quality"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .companions: return ReferenceText.t("pairs")
        case .exact: return TroveL10n.t("dup.mode.exact", fallback: "精确 (SHA-1)")
        case .similar: return TroveL10n.t("dup.mode.similar", fallback: "感知 (dHash)")
        case .visual: return TroveL10n.t("dup.mode.visual", fallback: "视觉近重复 (AI)")
        case .videoQuality: return TroveL10n.t("dup.mode.video_quality", fallback: "视频洗版去重")
        }
    }

    var shortHint: String {
        switch self {
        case .companions: return ReferenceText.t("pairHint")
        case .exact:
            return TroveL10n.t("dup.mode.exact.hint", fallback: "按文件内容哈希精确比对，100% 字节一致的副本才会归为同组。")
        case .similar:
            return TroveL10n.t("dup.mode.similar.hint", fallback: "基于 64-bit 感知哈希查找缩放、转码或轻度压缩后的视觉相似图片。")
        case .visual:
            return TroveL10n.t("dup.mode.visual.hint", fallback: "系统视觉特征相似度比对（免下载模型），精准检出裁切、调色或连拍的相似素材。")
        case .videoQuality:
            return TroveL10n.t("dup.mode.video_quality.hint", fallback: "基于 4 帧 256-bit 感知指纹与时长相近聚类，找出同内容不同画质视频；支持同步画质对比与无损元数据洗版合并。")
        }
    }
}

enum DuplicateKeepPolicy: String, CaseIterable, Identifiable, Sendable {
    case smart
    case highestResolution
    case largestFile
    case losslessFirst
    case highestStar
    case earliest
    case newest

    var id: String { rawValue }

    var label: String {
        switch self {
        case .smart: return ReferenceText.t("smart")
        case .highestResolution: return TroveL10n.t("dup.ui.keep.highest_res", fallback: "最高分辨率优先")
        case .largestFile: return TroveL10n.t("dup.ui.keep.largest_file", fallback: "最大文件优先")
        case .losslessFirst: return TroveL10n.t("dup.ui.keep.lossless", fallback: "无损格式优先")
        case .highestStar: return TroveL10n.t("dup.ui.keep.highest_star", fallback: "最高星级优先")
        case .earliest: return TroveL10n.t("dup.ui.keep.earliest", fallback: "最早入库优先")
        case .newest: return TroveL10n.t("dup.ui.keep.newest", fallback: "最新优先")
        }
    }

}

// MARK: - 3. DuplicateScanController (Exact / dHash / Visual AI / Video Quality Scan & Merge)

/// Detached duplicate scanning & merging controller owned by `AppState`.
/// Closing `DuplicatesSheet` never aborts an in-flight scan or merge; reopening reconnects straight
/// to live progress or cached results without rescanning from scratch.
@MainActor
final class DuplicateScanController: ObservableObject {
    let sessionId: UUID

    @Published var mode: DuplicateScanModeOption = .exact
    @Published var keepPolicy: DuplicateKeepPolicy = .smart
    @Published var threshold: Double = 3
    @Published var visualMinCosine: Double = 0.93
    @Published var videoMaxHamming: Double = Double(VideoVisualDedupScanner.defaultMaxFrameHamming)
    @Published var ignoreTinyFiles: Bool = false

    private(set) var advice: [String: DuplicateAdvice] = [:]
    private(set) var referenceTitles: [String: [String]] = [:]
    private(set) var revision: UInt64 = 0
    private(set) var vaultRevision: UInt64 = 0
    @Published private(set) var isScanning: Bool = false
    @Published private(set) var isMerging: Bool = false
    @Published private(set) var mergingGroupId: String? = nil
    @Published private(set) var scanResult: DuplicateScanResult? = nil
    @Published private(set) var visualBackendNote: String = ""
    @Published private(set) var videoQualityByItemId: [String: VideoQualityMetrics] = [:]
    @Published private(set) var videoScanProgress: VideoDedupScanProgress? = nil
    @Published private(set) var videoSkippedDatalessCount: Int = 0
    @Published var keepIdOverrides: [String: String] = [:]
    @Published var feedbackText: String? = nil
    @Published var feedbackIsWarning: Bool = false

    private(set) var scannedLibraryPath: String = ""
    private var scanTask: Task<Void, Never>? = nil
    private var activeScanTaskId: String? = nil
    private var activeMergeTaskId: String? = nil
    private var mergeTask: Task<Void, Never>? = nil

    init(sessionId: UUID) {
        self.sessionId = sessionId
    }

    var hasActiveWork: Bool {
        isScanning || isMerging
    }

    private var sidSuffix: String {
        String(sessionId.uuidString.prefix(8))
    }

    func startScan(appState: AppState, preserveFeedback: Bool = false) {
        guard let lib = appState.libHandle else { return }
        let scannedRevision = lib.rev
        vaultRevision = appState.privacyVault.stateRevision
        scanResult = nil
        advice = [:]
        referenceTitles = [:]
        scanTask?.cancel()
        if !preserveFeedback {
            feedbackText = nil
        }
        visualBackendNote = ""
        videoScanProgress = nil
        videoSkippedDatalessCount = 0
        if mode != .videoQuality {
            videoQualityByItemId = [:]
        }
        isScanning = true

        let activeMode = mode
        let activeThreshold = Int(threshold.rounded())
        let minCos = Float(visualMinCosine)
        let activeVideoHamming = Int(videoMaxHamming.rounded())
        let minSize = ignoreTinyFiles ? 1024 : 0
        let libPathSnap = appState.libraryPath
        scannedLibraryPath = libPathSnap

        if let prevId = activeScanTaskId {
            TroveBackgroundScheduler.shared.finishTask(id: prevId)
        }
        let taskId = "dup.scan.\(sidSuffix).\(UUID().uuidString.prefix(6))"
        activeScanTaskId = taskId
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .duplicateScan,
            title: TroveL10n.t("task.dup_scan", fallback: "扫描重复与相似素材"),
            detail: activeMode.label,
            total: 0,
            canCancel: true,
            onOpenUI: { [weak appState] in
                appState?.openBatchSheet(.duplicates)
            },
            onCancel: { [weak self] in
                self?.cancelScan()
            }
        )

        scanTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            guard let self, let appState else { return }

            let result: DuplicateScanResult?
            switch activeMode {
            case .companions:
                result = nil
            case .visual:
                result = await self.runVisualNearDuplicateScan(minCosine: minCos, minSize: minSize, appState: appState)
            case .videoQuality:
                let output = await self.runVideoQualityDuplicateScan(
                    maxFrameHamming: activeVideoHamming, minSize: minSize, taskId: taskId, appState: appState
                )
                guard !Task.isCancelled, appState.libHandle === lib else { return }
                self.videoScanProgress = nil
                self.videoQualityByItemId = output.qualityByItemId
                self.videoSkippedDatalessCount = output.skippedDatalessCount
                result = output.scanResult
            case .exact, .similar:
                result = await appState.scanDuplicates(mode: activeMode.rawValue, threshold: activeThreshold, minSize: minSize)
            }
            guard !Task.isCancelled, appState.libHandle === lib else { return }
            defer {
                if self.activeScanTaskId == taskId {
                    self.isScanning = false
                    self.scanTask = nil
                }
            }
            guard result != nil || activeMode == .companions,
                  let rows = try? await appState.readDuplicateAdvice(result?.groups ?? [], mode: activeMode, revision: scannedRevision),
                  self.vaultRevision == appState.privacyVault.stateRevision,
                  rows.count == (result?.groups.count ?? rows.count) else {
                guard !Task.isCancelled, appState.libHandle === lib else { return }
                self.notifyStaleScan()
                return
            }
            self.revision = scannedRevision
            self.advice = rows
            let res = result ?? Self.pairScanResult(rows, count: lib.itemCount)
            self.referenceTitles = appState.duplicateReferenceTitles(res.groups)
            self.scanResult = res
            self.pruneKeepOverrides(for: res.groups)
            self.notifyScanFinishedIfOutOfSight(result: res, appState: appState)
        }
    }

    private static func pairScanResult(_ rows: [String: DuplicateAdvice], count: Int) -> DuplicateScanResult {
        let groups = rows.keys.sorted().compactMap { key -> DuplicateGroupInfo? in
            guard let row = rows[key], let primary = row.items.first?.id else { return nil }
            return DuplicateGroupInfo(id: key, key: key, mode: "companions", distance: 0,
                size: row.items.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) },
                wastedBytes: 0, recommendedKeepId: primary, items: row.items)
        }
        return DuplicateScanResult(mode: "companions", threshold: 0, groups: groups,
            duplicateItemCount: 0, totalGroupedItems: groups.count * 2, wastedBytes: 0, scannedCount: count,
            hashedCount: 0, cachedCount: 0, capped: false)
    }

    private func notifyStaleScan() {
        feedbackText = ReferenceText.t("stale")
        feedbackIsWarning = true
    }

    private func validateMerge(_ groups: [DuplicateGroupInfo], keep: [String:String], state: AppState) async -> Bool {
        guard mode != .companions, vaultRevision == state.privacyVault.stateRevision,
              let rows = try? await state.readDuplicateAdvice(groups, mode: mode, revision: revision),
              groups.allSatisfy({ rows[$0.id]?.canMergeKeeping(keep[$0.id] ?? $0.recommendedKeepId) == true }) else {
            isMerging = false
            mergingGroupId = nil
            notifyStaleScan()
            return false
        }
        return true
    }

    func pair(_ group: DuplicateGroupInfo, state: AppState) {
        guard !isMerging, let row = advice[group.id] else { return }
        isMerging = true
        state.pairCompanions(group, advice: row, revision: revision) { [weak self, weak state] ok in
            guard let self, let state else { return }
            self.isMerging = false
            if ok { self.startScan(appState: state) } else { self.notifyStaleScan() }
        }
    }

    func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        videoScanProgress = nil
        if let activeId = activeScanTaskId {
            TroveBackgroundScheduler.shared.finishTask(id: activeId)
            activeScanTaskId = nil
        }
    }

    private func pruneKeepOverrides(for groups: [DuplicateGroupInfo]) {
        var nextOverrides: [String: String] = [:]
        for g in groups {
            if let prev = keepIdOverrides[g.id], g.items.contains(where: { $0.id == prev }) {
                nextOverrides[g.id] = prev
            }
        }
        keepIdOverrides = nextOverrides
    }

    private func notifyScanFinishedIfOutOfSight(result: DuplicateScanResult, appState: AppState) {
        guard appState.activeBatchSheet != .duplicates else { return }
        if result.groups.isEmpty {
            appState.showToast(
                TroveL10n.f("task.dup_scan.done_empty", fallback: "查重扫描完成（%@）：未发现重复素材", mode.label),
                severity: .info
            )
        } else {
            appState.showToast(
                TroveL10n.f("task.dup_scan.done_found", fallback: "查重扫描完成：发现 %d 组重复素材", result.groups.count),
                severity: .success,
                viewActionTitle: TroveL10n.t("task.dup_scan.view_results", fallback: "查看结果")
            ) { [weak appState] in
                appState?.openBatchSheet(.duplicates)
            }
        }
    }

    func executeMergeGroup(
        _ group: DuplicateGroupInfo,
        keepId: String,
        mergeMeta: Bool,
        appState: AppState
    ) {
        let dropIds = group.items.map(\.id).filter { $0 != keepId }
        guard !keepId.isEmpty, !dropIds.isEmpty, !isMerging else { return }
        isMerging = true
        mergingGroupId = group.id

        let capturedLib = appState.libHandle
        let capturedLibPath = appState.libraryPath
        if let prevId = activeMergeTaskId {
            TroveBackgroundScheduler.shared.finishTask(id: prevId)
        }
        let taskId = "dup.merge.\(sidSuffix).\(UUID().uuidString.prefix(6))"
        activeMergeTaskId = taskId
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .duplicateMerge,
            title: TroveL10n.t("task.dup_merge", fallback: "合并重复素材组"),
            detail: "\(dropIds.count) 个副本",
            total: 0,
            canCancel: false,
            onOpenUI: { [weak appState] in
                appState?.openBatchSheet(.duplicates)
            }
        )

        mergeTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
                if self?.activeMergeTaskId == taskId {
                    self?.activeMergeTaskId = nil
                }
            }
            guard let self, let appState else { return }
            guard appState.libHandle === capturedLib, await self.validateMerge([group], keep: [group.id: keepId], state: appState) else { return }
            let ok = await appState.mergeDuplicateGroup(
                keepId: keepId,
                dropIds: dropIds,
                mergeTags: mergeMeta,
                mergeFolders: mergeMeta,
                mergeAnnotationsAndRating: mergeMeta,
                mergeVideoBookmarks: mergeMeta
            )
            self.isMerging = false
            self.mergingGroupId = nil
            self.mergeTask = nil
            guard appState.libHandle === capturedLib, appState.libraryPath == capturedLibPath else { return }
            if ok {
                let msg = appState.isInPlaceLibrary
                    ? TroveL10n.f("dup.ui.merged_hidden", fallback: "已合并重复组：隐藏 %d 个副本。", dropIds.count)
                    : TroveL10n.f("dup.ui.merged_trashed", fallback: "已合并重复组：清理 %d 个副本。", dropIds.count)
                self.feedbackText = msg
                self.feedbackIsWarning = false
                self.revision = capturedLib?.rev ?? 0
                self.removeMergedGroupLocally(mergedGroupId: group.id, droppedIds: Set(dropIds))
                if appState.activeBatchSheet != .duplicates {
                    appState.showToast(msg, severity: .success)
                }
            } else {
                let msg = TroveL10n.t("dup.ui.merge_failed", fallback: "合并该重复组失败。")
                self.feedbackText = msg
                self.feedbackIsWarning = true
                if appState.activeBatchSheet != .duplicates {
                    appState.showToast(msg, severity: .warning)
                }
            }
        }
    }

    func executeMergeAll(
        groups: [DuplicateGroupInfo],
        keepIdOverrides effectiveOverrides: [String: String],
        mergeMeta: Bool,
        appState: AppState
    ) {
        guard !groups.isEmpty, !isMerging else { return }
        isMerging = true
        mergingGroupId = nil

        let capturedLib = appState.libHandle
        let capturedLibPath = appState.libraryPath
        if let prevId = activeMergeTaskId {
            TroveBackgroundScheduler.shared.finishTask(id: prevId)
        }
        let taskId = "dup.merge.\(sidSuffix).\(UUID().uuidString.prefix(6))"
        activeMergeTaskId = taskId
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .duplicateMerge,
            title: TroveL10n.t("task.dup_merge_all", fallback: "一键合并重复素材"),
            detail: "\(groups.count) 组",
            total: groups.count,
            canCancel: false,
            onOpenUI: { [weak appState] in
                appState?.openBatchSheet(.duplicates)
            }
        )

        mergeTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
                if self?.activeMergeTaskId == taskId {
                    self?.activeMergeTaskId = nil
                }
            }
            guard let self, let appState else { return }
            guard appState.libHandle === capturedLib, await self.validateMerge(groups, keep: effectiveOverrides, state: appState) else { return }
            let merged = await appState.mergeAllDuplicateGroups(
                groups,
                keepIdOverrides: effectiveOverrides,
                mergeTags: mergeMeta,
                mergeFolders: mergeMeta,
                mergeAnnotationsAndRating: mergeMeta,
                mergeVideoBookmarks: mergeMeta
            )
            self.isMerging = false
            self.mergeTask = nil
            guard appState.libHandle === capturedLib, appState.libraryPath == capturedLibPath else { return }
            if merged > 0 {
                let msg = TroveL10n.f("dup.ui.merged_all", fallback: "已一键合并 %d / %d 组重复素材。", merged, groups.count)
                self.feedbackText = msg
                self.feedbackIsWarning = merged < groups.count
                if appState.activeBatchSheet != .duplicates {
                    appState.showToast(msg, severity: merged < groups.count ? .warning : .success)
                    self.scanResult = nil
                } else {
                    self.startScan(appState: appState, preserveFeedback: true)
                }
            } else {
                let msg = TroveL10n.t("dup.ui.merge_all_failed", fallback: "未能合并重复组，请检查只读状态或重试。")
                self.feedbackText = msg
                self.feedbackIsWarning = true
                if appState.activeBatchSheet != .duplicates {
                    appState.showToast(msg, severity: .warning)
                }
            }
        }
    }

    func removeMergedGroupLocally(mergedGroupId: String, droppedIds: Set<String>) {
        keepIdOverrides.removeValue(forKey: mergedGroupId)
        for (gid, kid) in keepIdOverrides where droppedIds.contains(kid) {
            keepIdOverrides.removeValue(forKey: gid)
        }
        guard let current = scanResult else { return }

        var nextGroups: [DuplicateGroupInfo] = []
        nextGroups.reserveCapacity(max(0, current.groups.count - 1))
        var totalDup = 0
        var totalGrouped = 0
        var totalWasted: UInt64 = 0

        for grp in current.groups {
            if grp.id == mergedGroupId { continue }
            let remainingItems = grp.items.filter { !droppedIds.contains($0.id) }
            guard remainingItems.count >= 2 else {
                keepIdOverrides.removeValue(forKey: grp.id)
                continue
            }
            let updatedGrp: DuplicateGroupInfo
            if remainingItems.count == grp.items.count {
                updatedGrp = grp
            } else {
                let nextKeep = remainingItems.contains(where: { $0.id == grp.recommendedKeepId })
                    ? grp.recommendedKeepId
                    : remainingItems[0].id
                let totalSz = remainingItems.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
                let wasted = remainingItems
                    .filter { $0.id != nextKeep }
                    .reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
                updatedGrp = DuplicateGroupInfo(
                    id: grp.id,
                    key: grp.key,
                    mode: grp.mode,
                    distance: grp.distance,
                    size: totalSz,
                    wastedBytes: wasted,
                    recommendedKeepId: nextKeep,
                    items: remainingItems
                )
            }
            nextGroups.append(updatedGrp)
            totalGrouped += updatedGrp.items.count
            totalDup += max(0, updatedGrp.items.count - 1)
            totalWasted += updatedGrp.wastedBytes
        }

        scanResult = DuplicateScanResult(
            mode: current.mode,
            threshold: current.threshold,
            groups: nextGroups,
            duplicateItemCount: totalDup,
            totalGroupedItems: totalGrouped,
            wastedBytes: totalWasted,
            scannedCount: current.scannedCount,
            hashedCount: current.hashedCount,
            cachedCount: current.cachedCount,
            capped: current.capped
        )
    }

    func resetForLibraryChange() {
        cancelScan()
        mergeTask?.cancel()
        mergeTask = nil
        isMerging = false
        mergingGroupId = nil
        scanResult = nil
        advice = [:]
        referenceTitles = [:]
        visualBackendNote = ""
        videoQualityByItemId = [:]
        videoScanProgress = nil
        videoSkippedDatalessCount = 0
        keepIdOverrides = [:]
        feedbackText = nil
        scannedLibraryPath = ""
        if let activeId = activeMergeTaskId {
            TroveBackgroundScheduler.shared.finishTask(id: activeId)
            activeMergeTaskId = nil
        }
    }

    // MARK: - Scan Workers

    private func runVideoQualityDuplicateScan(
        maxFrameHamming: Int,
        minSize: Int,
        taskId: String,
        appState: AppState
    ) async -> VideoDedupScanOutput {
        guard let lib = appState.libHandle else {
            return VideoDedupScanOutput(
                scanResult: DuplicateScanResult(
                    mode: "video_quality", threshold: maxFrameHamming, groups: [],
                    duplicateItemCount: 0, totalGroupedItems: 0, wastedBytes: 0,
                    scannedCount: 0, hashedCount: 0, cachedCount: 0, capped: false
                ),
                qualityByItemId: [:],
                skippedDatalessCount: 0
            )
        }

        let excludedFolders = PrivacyVaultController.shared.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )

        let reportVideoProgress: @Sendable (VideoDedupScanProgress) -> Void = { [weak self] progress in
            Task { @MainActor [weak self] in
                self?.videoScanProgress = progress
                let detail = progress.total > 0 ? "\(progress.completed) / \(progress.total)" : progress.stageDescription
                TroveBackgroundScheduler.shared.updateTask(
                    id: taskId,
                    detail: detail,
                    processed: progress.completed,
                    total: progress.total,
                    progress: progress.total > 0 ? Double(progress.completed) / Double(progress.total) : nil
                )
            }
        }
        let worker = Task.detached(priority: .userInitiated) {
            let candidates = VideoVisualDedupScanner.buildCandidates(
                from: lib,
                minSize: minSize,
                excludedFolderIds: excludedFolders
            )
            return await VideoVisualDedupScanner.scan(
                candidates: candidates,
                maxFrameHamming: maxFrameHamming,
                minSize: minSize,
                onProgress: reportVideoProgress
            )
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private func runVisualNearDuplicateScan(
        minCosine: Float,
        minSize: Int,
        appState: AppState
    ) async -> DuplicateScanResult {
        guard let lib = appState.libHandle else {
            return DuplicateScanResult(
                mode: "visual", threshold: 0, groups: [],
                duplicateItemCount: 0, totalGroupedItems: 0, wastedBytes: 0,
                scannedCount: 0, hashedCount: 0, cachedCount: 0, capped: false
            )
        }

        var clusters: [SemanticNearDuplicateCluster] = []
        var scannedTotal: Int = 0
        let hasSemanticIndex = appState.semanticEngine.indexedCount >= 2
        let hasFeaturePrint = appState.vision.indexedPrintCount >= 2
        if !hasSemanticIndex && !hasFeaturePrint {
            visualBackendNote = TroveL10n.t("dup.ui.backend_unindexed", fallback: "未建索引")
            return DuplicateScanResult(
                mode: "visual", threshold: Int(((1.0 - minCosine) * 100).rounded()), groups: [],
                duplicateItemCount: 0, totalGroupedItems: 0, wastedBytes: 0,
                scannedCount: 0, hashedCount: 0, cachedCount: 0, capped: false
            )
        }

        let initialHiddenVaultIds = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )
        let allowedVisualIds: Set<String>?
        if !initialHiddenVaultIds.isEmpty {
            let vaultClause = appState.vaultExclusionQueryClause(hiddenIds: initialHiddenVaultIds)
            allowedVisualIds = await Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled, let qh = lib.runQueryV2(q: vaultClause) else { return Set<String>() }
                var allowed = Set<String>()
                allowed.reserveCapacity(qh.total)
                for pos in 0..<qh.total {
                    if Task.isCancelled { return Set<String>() }
                    if let idx = qh.itemIdx(at: pos), let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                        allowed.insert(iid)
                    }
                }
                return allowed
            }.value
            if Task.isCancelled {
                return DuplicateScanResult(
                    mode: "visual", threshold: Int(((1.0 - minCosine) * 100).rounded()), groups: [],
                    duplicateItemCount: 0, totalGroupedItems: 0, wastedBytes: 0,
                    scannedCount: 0, hashedCount: 0, cachedCount: 0, capped: false
                )
            }
        } else {
            allowedVisualIds = nil
        }

        if hasSemanticIndex {
            visualBackendNote = TroveL10n.t("dup.ui.backend_siglip", fallback: "语义引擎")
            scannedTotal = appState.semanticEngine.indexedCount
            clusters = await appState.semanticEngine.findSemanticNearDuplicates(
                minCosine: minCosine,
                allowedIds: allowedVisualIds
            )
            if Task.isCancelled {
                return DuplicateScanResult(
                    mode: "visual", threshold: Int(((1.0 - minCosine) * 100).rounded()), groups: [],
                    duplicateItemCount: 0, totalGroupedItems: 0, wastedBytes: 0,
                    scannedCount: 0, hashedCount: 0, cachedCount: 0, capped: false
                )
            }
        }
        if clusters.isEmpty && hasFeaturePrint {
            let fpClusters = await appState.vision.findFeaturePrintNearDuplicates(
                minCosine: max(0.84, minCosine - 0.02),
                allowedIds: allowedVisualIds
            )
            if !fpClusters.isEmpty || !hasSemanticIndex {
                clusters = fpClusters
                scannedTotal = appState.vision.indexedPrintCount
                visualBackendNote = hasSemanticIndex
                    ? TroveL10n.t("dup.ui.backend_fp_fallback", fallback: "Vision FeaturePrint Rev 2（回退）")
                    : "Vision FeaturePrint Rev 2"
            }
        }

        let hiddenVaultIds = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )
        var groups: [DuplicateGroupInfo] = []
        var totalGrouped = 0
        var totalDup = 0
        var totalWasted: UInt64 = 0

        for (idx, cl) in clusters.enumerated() {
            var entries: [DuplicateItemEntry] = []
            for iid in cl.itemIds {
                guard let itemIdx = appState.itemIndex(forItemId: iid),
                      let brief = lib.itemBrief(itemIdx: itemIdx),
                      brief.isDeleted != true
                else { continue }
                if !hiddenVaultIds.isEmpty,
                   brief.folders.contains(where: { hiddenVaultIds.contains($0) })
                {
                    continue
                }
                let sz = brief.size ?? 0
                if minSize > 0 && sz < Int64(minSize) { continue }
                entries.append(DuplicateItemEntry(
                    id: brief.id,
                    name: brief.name,
                    ext: brief.ext,
                    path: lib.originalPath(itemIdx: itemIdx) ?? "",
                    width: Int(brief.width ?? 0),
                    height: Int(brief.height ?? 0),
                    size: sz,
                    star: brief.star ?? 0,
                    tags: brief.tags,
                    folders: brief.folders,
                    btime: brief.btime ?? 0,
                    isDeleted: false
                ))
            }
            guard entries.count >= 2 else { continue }
            let keepId = entries[0].id
            let totalSz = entries.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
            let wasted = entries.filter { $0.id != keepId }.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
            let distPct = max(0, min(100, Int(((1.0 - cl.avgCosine) * 100.0).rounded())))

            groups.append(DuplicateGroupInfo(
                id: "vis_\(idx)_\(cl.id.prefix(24))",
                key: cl.id,
                mode: "visual",
                distance: distPct,
                size: totalSz,
                wastedBytes: wasted,
                recommendedKeepId: keepId,
                items: entries
            ))
            totalGrouped += entries.count
            totalDup += max(0, entries.count - 1)
            totalWasted += wasted
        }

        return DuplicateScanResult(
            mode: "visual",
            threshold: Int(((1.0 - minCosine) * 100).rounded()),
            groups: groups,
            duplicateItemCount: totalDup,
            totalGroupedItems: totalGrouped,
            wastedBytes: totalWasted,
            scannedCount: scannedTotal,
            hashedCount: 0,
            cachedCount: scannedTotal,
            capped: clusters.count >= 200
        )
    }
}
