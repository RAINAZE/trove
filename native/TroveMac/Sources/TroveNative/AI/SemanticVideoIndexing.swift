import AVFoundation
import Foundation

extension SemanticSearchEngine {
    private static let videoTaskID = "ai.semantic.video"

    func indexSingleVideoKeyframesSilently(
        itemIdx: UInt32, appState: AppState, packId: String? = nil, frameCount: Int = 10
    ) async -> Bool {
        guard !isBuilding, !isLoadingIndex, !isIndexingVideoKeyframes, !silentVideoActive,
              let library = appState.libHandle, let brief = library.itemBrief(itemIdx: itemIdx),
              !brief.id.isEmpty, brief.isDeleted != true, appState.isAIIndexingAllowed(itemIdx: itemIdx),
              Self.supportedVideoExts.contains(AICoreMLSupport.normalizedExtension(brief.ext)) else { return false }
        let generation = cacheGeneration
        silentVideoActive = true
        defer { if cacheGeneration == generation { silentVideoActive = false } }
        let single = SemanticCandidate(index: itemIdx, id: brief.id, size: brief.size ?? 0, mtime: brief.mtime ?? 0)
        return await runVideoPass(appState: appState, packId: packId ?? appState.aiModels.activeSemanticPackId,
                                  frameCount: frameCount, limit: 0, single: single, resume: nil)
    }

    func indexVideoKeyframes(
        appState: AppState, frameCount: Int = 10, packId: String = AIModelManager.selectedSemanticId,
        limit: Int = 0, resume: AIIndexReceipt? = nil
    ) {
        guard !isLoadingIndex, !isIndexingVideoKeyframes, !silentVideoActive,
              let ownerLibrary = appState.libHandle, cacheDir != nil, packId == appState.aiModels.activeSemanticPackId else { return }
        guard AIModelManager.isPackReady(packId) else {
            appState.showToast("请先在智能中心安装语义搜图模型")
            return
        }
        guard videoRecovery?.interrupted != true || resume != nil else {
            appState.showToast(AIRecoveryText.t("pending"), severity: .warning)
            return
        }
        let generation = cacheGeneration
        let scheduler = TroveBackgroundScheduler.shared
        isIndexingVideoKeyframes = true
        scheduler.registerTask(
            id: Self.videoTaskID, kind: .semanticIndex,
            title: TroveL10n.t("ai.task.video_index", fallback: "视频关键帧语义编码"),
            detail: TroveL10n.t("ai.task.video_scan", fallback: "正在扫描视频切点与关键帧…"), total: 0,
            onOpenUI: { [weak appState] in appState?.openAIStudio(tab: .overview) }
        ) { [weak self] in self?.cancelVideoKeyframeIndexing() }

        videoTask = Task { @MainActor [weak self, weak appState] in
            defer {
                if let self, self.cacheGeneration == generation {
                    self.isIndexingVideoKeyframes = false
                    self.videoTask = nil
                    scheduler.finishTask(id: Self.videoTaskID)
                }
            }
            guard let self, let appState, generation == self.cacheGeneration, appState.libHandle === ownerLibrary else { return }
            _ = await self.runVideoPass(appState: appState, packId: packId,
                                        frameCount: resume?.videoFrameCount ?? frameCount,
                                        limit: resume?.limit ?? limit, single: nil, resume: resume)
        }
    }

    func dismissVideoRecovery() {
        guard let cacheDir, !isIndexingVideoKeyframes else { return }
        AIIndexStore(cacheDir).video.discard(nil)
        videoRecovery = nil
    }

    func cancelVideoKeyframeIndexing() {
        videoTask?.cancel()
    }

    private func runVideoPass(
        appState: AppState, packId: String, frameCount: Int, limit: Int,
        single: SemanticCandidate?, resume: AIIndexReceipt?
    ) async -> Bool {
        guard !Task.isCancelled, let lib = appState.libHandle, let dir = cacheDir,
              packId == appState.aiModels.activeSemanticPackId, AIModelManager.isPackReady(packId) else { return false }
        let silent = single != nil
        let modelDimension = AIModelManager.spec(for: packId)?.dim
        guard modelId == packId, modelDimension == embDim, resume?.videoModel == nil || resume?.videoModel == packId else {
            if !silent { appState.showToast(AIRecoveryText.t("semanticFull"), severity: .warning) }
            return false
        }

        let store = AIIndexStore(dir)
        let root = store.root
        let taskStore = store.video
        let generation = cacheGeneration
        let visibility = appState.privacyVault.stateRevision
        let blocked = appState.restrictedAIFolderIds()
        let path = appState.libraryPath
        let initialRevision = lib.rev
        let sqlite = appState.libraryKind != .eagleLegacy
        let rt = runtime
        let taskID = Self.videoTaskID
        let scheduler = TroveBackgroundScheduler.shared
        let (frames, grouped, stamps, existing) = storeLock.withLock {
            (videoFrames, videoFramesByItemId, videoIndexedStamps, keyframeVecIndex)
        }
        let current: @MainActor @Sendable () -> Bool = { [weak self, weak appState] in
            guard let self, let appState, let cache = self.cacheDir else { return false }
            return self.cacheGeneration == generation && AIIndexStore(cache).root == root &&
                appState.libHandle === lib && appState.aiModels.activeSemanticPackId == packId &&
                appState.privacyVault.stateRevision == visibility && appState.restrictedAIFolderIds() == blocked
        }
        let publish: @MainActor @Sendable (SemanticVideoCheckpoint.Snapshot, TroveVecIndexHandle, URL, UInt64) throws -> Void = {
            [weak self] snapshot, handle, staged, revision in
            guard let self, current(), lib.rev == revision else { throw WorkflowReadFailure(message: "selection_changed") }
            try SemanticVideoCheckpoint.publish(staged, in: root)
            self.storeLock.withLock {
                self.videoFrames = snapshot.meta.frames
                self.videoFramesByItemId = snapshot.byItem
                self.keyframeUidToRecord = snapshot.byUID
                self.videoIndexedStamps = snapshot.meta.indexedVideoStamps
                self.keyframeVecIndex = handle
                self.videoFrameMatrix = []
            }
            self.indexedVideoKeyframeCount = snapshot.meta.frames.count
            self.isRustKeyframeVecIndexActive = true
        }
        let save: @MainActor @Sendable (AIIndexReceipt) throws -> Void = { [weak self] receipt in
            guard let self, current() else { throw CancellationError() }
            try receipt.save(taskStore)
            self.videoRecovery = receipt.interrupted || !receipt.failures.isEmpty ? receipt : nil
        }
        let worker = Task.detached(priority: silent ? .background : .utility) { [weak self] () throws -> Bool in
            self?.awaitPriorVideoWrites()
            var revision = initialRevision
            let jobs = try SemanticIndexPlan.read(
                library: lib, revision: revision, libraryPath: path, blocked: blocked,
                targets: single.map { [$0] }, limit: limit, targetIDs: resume?.targets, videosOnly: true
            ).jobs
            try Task.checkCancellation()
            guard !jobs.isEmpty else { throw WorkflowReadFailure(message: AIRecoveryText.t("empty")) }
            guard await current(), lib.rev == revision else { throw WorkflowReadFailure(message: "selection_changed") }

            let dim = rt.calibrationParams(packId: packId).dim
            guard dim == modelDimension, frames.isEmpty || existing != nil else { throw CocoaError(.fileReadCorruptFile) }
            let handle: TroveVecIndexHandle
            if let existing {
                guard let info = existing.stats(), info.dim == dim, info.aliveCount >= frames.count else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                handle = existing
            } else {
                // Do not overwrite a manifest that could not be opened or belongs to a different model.
                guard !FileManager.default.fileExists(atPath: root.appendingPathComponent("video_keyframes.json").path)
                else { throw CocoaError(.fileReadCorruptFile) }
                try FileManager.default.createDirectory(at: taskStore.root, withIntermediateDirectories: true)
                guard let opened = TroveVecIndexHandle(indexDir: taskStore.root.path, dim: UInt32(dim)) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                handle = opened
            }
            let todo = jobs.filter { job in
                stamps[job.id] != "\(job.mtime):\(job.size)" || grouped[job.id]?.isEmpty != false
            }
            if silent && todo.isEmpty { return false }
            var state = SemanticVideoCheckpoint(frames: frames, byItem: grouped, stamps: stamps)
            defer {
                if !state.pending.isEmpty { _ = handle.removeBatch(itemUids: state.pending) }
            }
            var done = jobs.count - todo.count
            var receipt = AIIndexReceipt(targets: jobs.map(\.id), limit: limit, completed: done, total: jobs.count,
                                         videoFrameCount: frameCount, videoModel: packId)
            if !silent { try await save(receipt) }
            var encodedCount = 0
            var lastCheckpoint = Date()
            for job in todo {
                if Task.isCancelled { break }
                if !silent {
                    do { try await scheduler.waitForComputeSlot(kind: .semanticIndex) }
                    catch {
                        if Task.isCancelled { break }
                        throw error
                    }
                }
                guard await current(), revision == lib.rev else { throw WorkflowReadFailure(message: "selection_changed") }
                let source = AICoreMLSupport.preferredLocalAssetPath(primary: job.source.original, fallback: nil)
                if let source {
                    do {
                        let encoded = try await Self.extractAndEncodeShotCutKeyframes(
                            videoPath: source, frameCount: frameCount, runtime: rt, packId: packId
                        )
                        try Task.checkCancellation()
                        guard !encoded.isEmpty, encoded.allSatisfy({ $0.vector.count == dim && $0.timestampSeconds.isFinite }) else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        let generationID = UUID().uuidString
                        let records = encoded.enumerated().map { idx, frame in
                            VideoKeyframeRecord(itemId: job.id, timestampSeconds: frame.timestampSeconds, row: idx, frameIdx: idx,
                                                isShotCut: frame.isShotCut,
                                                storageUid: grouped[job.id] == nil ? nil : TroveVecIndexHandle.keyframeUid(assetId: generationID, frameIdx: idx))
                        }
                        guard await current(), revision == lib.rev else { throw WorkflowReadFailure(message: "selection_changed") }
                        let ids = records.map(\.vecUid)
                        guard handle.upsertBatch(itemUids: ids, vectorsFlat: encoded.flatMap(\.vector)) == ids.count else {
                            _ = handle.removeBatch(itemUids: ids)
                            throw CocoaError(.fileWriteUnknown)
                        }
                        guard await current(), revision == lib.rev, !Task.isCancelled else {
                            _ = handle.removeBatch(itemUids: ids)
                            throw CancellationError()
                        }
                        if let updated = Self.syncVideoKeyframesToSQLite(
                            assetId: job.id, records: records, modelId: packId, lib: lib, isSQLiteLibrary: sqlite
                        ) {
                            revision = updated
                            state.replace(job.id, stamp: "\(job.mtime):\(job.size)", with: records)
                            encodedCount += 1
                        } else {
                            _ = handle.removeBatch(itemUids: ids)
                            receipt.failures[job.id] = AIRecoveryText.t("videoSync")
                        }
                    } catch is CancellationError {
                        if Task.isCancelled { break }
                        throw WorkflowReadFailure(message: "selection_changed")
                    } catch let error as WorkflowReadFailure {
                        throw error
                    } catch let error as CocoaError where error.code == .fileWriteUnknown {
                        throw error
                    } catch {
                        receipt.failures[job.id] = AIRecoveryText.t("videoDecode")
                    }
                } else {
                    receipt.failures[job.id] = AIRecoveryText.t("local")
                }
                done += 1
                receipt.completed = done
                if !silent {
                    let count = done
                    await MainActor.run {
                        guard current() else { return }
                        scheduler.updateTask(id: taskID, detail: TroveL10n.f("ai.task.item_progress", fallback: "%d / %d 项",
                                                                           count, jobs.count), processed: count, total: jobs.count)
                    }
                    if done % 16 == 0 || Date().timeIntervalSince(lastCheckpoint) >= 20 {
                        try await state.commit(root: root, model: packId, dim: dim, handle: handle, revision: revision, publish: publish)
                        try await save(receipt)
                        lastCheckpoint = Date()
                    }
                }
            }

            guard await current(), revision == lib.rev else { throw WorkflowReadFailure(message: "selection_changed") }
            state.prune(active: Set(jobs.map(\.id)), full: !silent && limit == 0 && resume == nil,
                        finished: !Task.isCancelled && done == jobs.count, failed: !receipt.failures.isEmpty)
            try await state.commit(root: root, model: packId, dim: dim, handle: handle, revision: revision, publish: publish)
            if !silent {
                receipt.interrupted = Task.isCancelled || done < jobs.count
                try await save(receipt)
                handle.compactIfPending()
            }
            return encodedCount > 0
        }
        do {
            let changed = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            guard current() else { return false }
            if !silent {
                if let receipt = videoRecovery {
                    appState.showToast(receipt.interrupted ? AIRecoveryText.t("paused") :
                        TroveL10n.f("semantic.scope.failureCount", fallback: "上次未完成 %d 项", receipt.failures.count), severity: .warning)
                } else {
                    appState.showToast(TroveL10n.f("ai.recovery.videoComplete", fallback: "视频索引完成，共 %d 帧。", indexedVideoKeyframeCount))
                }
            }
            return changed
        } catch {
            if !silent, current(), !Task.isCancelled {
                if var receipt = videoRecovery, receipt.interrupted {
                    receipt.error = error.localizedDescription
                    try? save(receipt)
                }
                appState.showToast(error.localizedDescription, severity: .warning)
            }
            return false
        }
    }
}
