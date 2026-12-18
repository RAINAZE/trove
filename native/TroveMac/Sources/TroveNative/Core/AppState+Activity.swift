import AppKit

extension AppState {
    /// True when any long-running process (AI indexing/download, library create/mount/migrate/open,
    /// import, Apple Photos sync/import, cloud hydrate/migrate, export, duplicate scan/merge,
    /// maintenance, transcription) is running in this session so closing a window preserves work
    /// out of sight rather than terminating the session.
    var hasActiveLongRunningTasks: Bool {
        isLoadingLibrary
            || isReconcilingInPlace
            || isPerformingInPlaceSystemTrash
            || importController.isImporting
            || ingestManager.isScanningWatch
            || vision.isIndexingOCR
            || vision.isIndexingVision
            || semanticEngine.isBuilding
            || semanticEngine.isIndexingVideoKeyframes
            || faceEngine.isScanning
            || aiModels.downloadProgress.isActive
            || backgroundAIQueue.isRunning
            || cloudHydration.isHydrating
            || cloudMigrator.phase.isActive
            || applePhotosSync.isSyncing
            || libraryOps.hasActiveOperations
            || exportController.hasActiveExports
            || duplicateController.hasActiveWork
            || SmartCullingEngine.shared.isAnalyzing
            || LocalVLMHub.shared.isEnriching
            || MediaTranscriptionManager.shared.hasActiveTranscriptions
    }

    /// Unified active background task list powering the Sidebar Multi-Task Activity Queue Popover.
    var activeActivityTasks: [ActivityTaskItem] {
        var list: [ActivityTaskItem] = []

        if isLoadingLibrary {
            list.append(ActivityTaskItem(
                id: "lib.open.\(String(windowSessionId.uuidString.prefix(8)))",
                kind: .libraryOpen,
                title: TroveL10n.t("task.library_open", fallback: "正在打开与索引资源库"),
                detail: libraryName,
                fraction: 0,
                isIndeterminate: true,
                canCancel: false,
                onCancel: nil
            ))
        }

        if let p = importController.progress, p.isActive {
            let detail = p.currentFileName.isEmpty
                ? "\(p.processedFiles) / \(max(1, p.totalFiles))"
                : "\(p.processedFiles)/\(max(1, p.totalFiles)) · \(p.currentFileName)"
            list.append(ActivityTaskItem(
                id: "import.\(p.jobId)",
                kind: .import,
                title: p.phase == .scanning
                    ? TroveL10n.t("task.import_scanning", fallback: "扫描导入文件")
                    : TroveL10n.t("task.import_streaming", fallback: "流式导入素材"),
                detail: detail,
                fraction: p.fraction,
                isIndeterminate: p.totalFiles <= 0,
                canCancel: !p.isCancelling,
                onCancel: { [weak self] in self?.importController.cancelCurrentImport() }
            ))
        }

        if ingestManager.isScanningWatch {
            list.append(ActivityTaskItem(
                id: "ingest.watch.scan",
                kind: .import,
                title: TroveL10n.t("task.watch_scan", fallback: "扫描监听文件夹"),
                detail: TroveL10n.t("task.watch_scan.detail", fallback: "自动导入新增素材"),
                fraction: 0,
                isIndeterminate: true,
                canCancel: false,
                onCancel: nil
            ))
        }

        if isReconcilingInPlace {
            list.append(ActivityTaskItem(
                id: "reconcile.inplace.\(String(windowSessionId.uuidString.prefix(8)))",
                kind: .reconcile,
                title: TroveL10n.t("task.reconcile", fallback: "原位目录对账"),
                detail: TroveL10n.t("task.reconcile.detail", fallback: "同步磁盘变更与侧车元数据"),
                fraction: 0,
                isIndeterminate: true,
                canCancel: false,
                onCancel: nil
            ))
        }

        if isPerformingInPlaceSystemTrash {
            list.append(ActivityTaskItem(
                id: "inplace.trash.\(String(windowSessionId.uuidString.prefix(8)))",
                kind: .batchOperation,
                title: TroveL10n.t("task.inplace_trash", fallback: "移到系统废纸篓"),
                detail: TroveL10n.t("task.inplace_trash.detail", fallback: "正在将选中文件移入废纸篓"),
                fraction: 0,
                isIndeterminate: true,
                canCancel: false,
                onCancel: nil
            ))
        }

        if applePhotosSync.isSyncing {
            let total = applePhotosSync.totalCount
            let done = applePhotosSync.processedCount
            let detail = total > 0
                ? "\(done) / \(total) · \(applePhotosSync.phaseLabel)"
                : applePhotosSync.phaseLabel
            list.append(ActivityTaskItem(
                id: "apple_photos.sync.\(ObjectIdentifier(applePhotosSync).hashValue)",
                kind: .applePhotosSync,
                title: TroveL10n.t("task.apple_photos_sync", fallback: "同步 Apple 照片索引"),
                detail: detail,
                fraction: total > 0 ? min(1.0, Double(done) / Double(total)) : 0,
                isIndeterminate: total <= 0,
                canCancel: true,
                onCancel: { [weak self] in self?.applePhotosSync.cancelActiveSync() }
            ))
        }

        if vision.isIndexingOCR {
            list.append(ActivityTaskItem(
                id: "vision.ocr",
                kind: .ocr,
                title: TroveL10n.t("task.ocr", fallback: "OCR 文字索引"),
                detail: "\(vision.ocrProcessedCount) / \(max(1, vision.ocrTotalCandidates))",
                fraction: vision.ocrProgress,
                isIndeterminate: vision.ocrTotalCandidates <= 0,
                canCancel: true,
                onCancel: { [weak self] in self?.vision.cancelOCR() },
                onOpenUI: { [weak self] in self?.openAIStudio(tab: .overview) }
            ))
        }

        if vision.isIndexingVision {
            list.append(ActivityTaskItem(
                id: "vision.fp",
                kind: .vision,
                title: TroveL10n.t("task.vision", fallback: "视觉特征指纹"),
                detail: "\(vision.visionProcessedCount) / \(max(1, vision.visionTotalCandidates))",
                fraction: vision.visionProgress,
                isIndeterminate: vision.visionTotalCandidates <= 0,
                canCancel: true,
                onCancel: { [weak self] in self?.vision.cancelFeaturePrints() },
                onOpenUI: { [weak self] in self?.openAIStudio(tab: .overview) }
            ))
        }

        if semanticEngine.isBuilding {
            list.append(ActivityTaskItem(
                id: "ai.semantic",
                kind: .semantic,
                title: TroveL10n.t("task.semantic", fallback: "语义索引"),
                detail: "\(semanticEngine.buildProcessed) / \(max(1, semanticEngine.totalCandidates))",
                fraction: semanticEngine.buildProgress,
                isIndeterminate: semanticEngine.totalCandidates <= 0,
                canCancel: true,
                onCancel: { [weak self] in self?.semanticEngine.cancelBuild() },
                onOpenUI: { [weak self] in self?.openAIStudio(tab: .overview) }
            ))
        }

        if faceEngine.isScanning {
            list.append(ActivityTaskItem(
                id: "ai.face",
                kind: .face,
                title: TroveL10n.t("task.face", fallback: "人物检测与聚类"),
                detail: "\(faceEngine.scannedCount) / \(max(1, faceEngine.totalCandidates))",
                fraction: faceEngine.scanProgress,
                isIndeterminate: faceEngine.totalCandidates <= 0,
                canCancel: true,
                onCancel: { [weak self] in self?.faceEngine.cancelScan() },
                onOpenUI: { [weak self] in self?.openAIStudio(tab: .overview) }
            ))
        }

        if cloudHydration.isHydrating {
            let cur = cloudHydration.currentFileName
            let done = cloudHydration.completedCount
            let total = max(1, cloudHydration.totalQueuedCount)
            let detail = cur.isEmpty ? "\(done) / \(total)" : "\(done)/\(total) · \(cur)"
            list.append(ActivityTaskItem(
                id: "cloud.hydrate.\(ObjectIdentifier(cloudHydration).hashValue)",
                kind: .cloudHydrate,
                title: TroveL10n.t("task.cloud_hydrate", fallback: "从 iCloud 下载素材"),
                detail: detail,
                fraction: cloudHydration.overallFraction,
                isIndeterminate: cloudHydration.overallFraction <= 0,
                canCancel: true,
                onCancel: { [weak self] in
                    guard let self else { return }
                    self.cloudHydration.cancelAll(provider: self.cloudProvider)
                }
            ))
        }

        if cloudMigrator.phase.isActive {
            list.append(ActivityTaskItem(
                id: "cloud.migrate.\(ObjectIdentifier(cloudMigrator).hashValue)",
                kind: .cloudMigrate,
                title: TroveL10n.t("task.cloud_migrate", fallback: "iCloud 资源库迁移"),
                detail: cloudMigrator.detailText.isEmpty ? cloudMigrator.phase.label : cloudMigrator.detailText,
                fraction: cloudMigrator.progress,
                isIndeterminate: cloudMigrator.progress <= 0.05,
                canCancel: true,
                onCancel: { [weak self] in self?.cloudMigrator.cancel() },
                onOpenUI: { [weak self] in self?.openBatchSheet(.cloudMove) }
            ))
        }

        switch cloudSyncState {
        case .hydratingIndex(let frac):
            list.append(ActivityTaskItem(
                id: "cloud.sync.index",
                kind: .cloudSync,
                title: TroveL10n.t("task.cloud_sync_index", fallback: "获取 iCloud 资源库索引"),
                detail: cloudSyncState.label,
                fraction: frac,
                isIndeterminate: frac <= 0,
                canCancel: false,
                onCancel: nil
            ))
        case .remoteReloading:
            list.append(ActivityTaskItem(
                id: "cloud.sync.reload",
                kind: .cloudSync,
                title: TroveL10n.t("task.cloud_sync_reload", fallback: "同步远端 Mac 更新"),
                detail: TroveL10n.t("task.cloud_sync_reload.detail", fallback: "重新加载 catalog.sqlite"),
                fraction: 0,
                isIndeterminate: true,
                canCancel: false,
                onCancel: nil
            ))
        default:
            break
        }

        let dl = aiModels.downloadProgress
        if dl.isActive {
            list.append(ActivityTaskItem(
                id: "ai.model.\(dl.packId ?? "dl")",
                kind: .modelDownload,
                title: TroveL10n.t("task.model_download", fallback: "下载本地 AI 模型"),
                detail: dl.phase.isEmpty ? "\(Int(dl.fraction * 100))%" : dl.phase,
                fraction: dl.fraction,
                isIndeterminate: dl.fraction <= 0,
                canCancel: true,
                onCancel: { [weak self] in self?.aiModels.cancelInstall() },
                onOpenUI: { [weak self] in self?.openAIStudio(tab: .models) }
            ))
        }

        return list
    }

    /// Merges session-local `activeActivityTasks` with global `TroveBackgroundScheduler` tasks
    /// (deduplicating tasks tracked by both subsystems) as the single source of truth for Sidebar,
    /// collapsed-sidebar pill, and Diagnostics.
    func mergedActivityTasks(
        schedulerTasks: [ActivityTask]? = nil
    ) -> [ActivityTaskItem] {
        let resolvedSchedulerTasks = schedulerTasks ?? TroveBackgroundScheduler.shared.activeTasks
        var list = activeActivityTasks
        var seenIds = Set<String>(list.map(\.id))

        for st in resolvedSchedulerTasks {
            if st.kind == .semanticIndex && semanticEngine.isBuilding && st.id == "ai.semantic.index" { continue }
            if st.kind == .faceScan && faceEngine.isScanning { continue }
            if st.kind == .ocr && vision.isIndexingOCR { continue }
            if st.kind == .featurePrint && vision.isIndexingVision { continue }
            if st.kind == .modelDownload && aiModels.downloadProgress.isActive { continue }
            if st.kind == .importAssets && importController.isImporting && st.id.hasPrefix("import.") { continue }
            if st.kind == .inPlaceReconcile && isReconcilingInPlace && seenIds.contains(st.id) { continue }
            if seenIds.contains(st.id) { continue }
            seenIds.insert(st.id)

            let mappedKind: ActivityTaskKind = {
                switch st.kind {
                case .semanticIndex: return .semantic
                case .faceScan: return .face
                case .ocr: return .ocr
                case .featurePrint: return .vision
                case .smartCulling: return .smartCulling
                case .vlmEnrichment: return .vlmEnrichment
                case .modelDownload: return .modelDownload
                case .l0Bake: return .l0Bake
                case .inPlaceReconcile: return .reconcile
                case .silentIncremental: return .silentIncremental
                case .libraryCreate: return .libraryCreate
                case .libraryOpen: return .libraryOpen
                case .libraryMount: return .libraryMount
                case .libraryMigrate: return .libraryMigrate
                case .importAssets: return .import
                case .applePhotosSync: return .applePhotosSync
                case .applePhotosImport: return .applePhotosImport
                case .exportAssets: return .exportAssets
                case .duplicateScan: return .duplicateScan
                case .duplicateMerge: return .duplicateMerge
                case .cloudHydrate: return .cloudHydrate
                case .cloudMigrate: return .cloudMigrate
                case .cloudConflict: return .cloudConflict
                case .audioTranscribe: return .audioTranscribe
                case .maintenance: return .maintenance
                case .batchOperation: return .batchOperation
                case .custom: return .custom
                }
            }()

            let stateBadge = (st.state == .running || st.state == .queued || st.state == .pausedUser) ? "" : " · \(st.state.statusLabel)"
            let detailText = st.detail.isEmpty
                ? (st.total > 0 ? "\(st.processed)/\(st.total)\(stateBadge)" : st.state.statusLabel)
                : "\(st.detail)\(stateBadge)"
            let taskId = st.id
            let cancelAction: (@MainActor () -> Void)? = st.canCancel ? { @MainActor in
                TroveBackgroundScheduler.shared.cancelTask(id: taskId)
            } : nil
            let togglePauseAction: (@MainActor () -> Void)? = st.canPause ? { @MainActor in
                TroveBackgroundScheduler.shared.togglePauseTask(id: taskId)
            } : nil
            let openUIAction: (@MainActor () -> Void)? = st.canOpenUI ? { @MainActor in
                TroveBackgroundScheduler.shared.openTaskUI(id: taskId)
            } : nil

            list.append(ActivityTaskItem(
                id: taskId,
                kind: mappedKind,
                title: st.title,
                detail: st.state == .pausedUser && detailText == st.state.statusLabel ? "" : detailText,
                fraction: st.progress ?? 0,
                isIndeterminate: st.progress == nil,
                canCancel: st.canCancel,
                onCancel: cancelAction,
                canPause: st.canPause,
                isPaused: st.state == .pausedUser,
                onTogglePause: togglePauseAction,
                onOpenUI: openUIAction
            ))
        }
        return list
    }
}
