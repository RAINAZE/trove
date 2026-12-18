import AVFoundation
import Foundation

extension SemanticSearchEngine {
    // MARK: - Incremental Thermal-Aware ANE Indexing

    func buildIndex(
        appState: AppState,
        packId: String = AIModelManager.selectedSemanticId,
        forceRebuild: Bool = false,
        mode: SemanticIndexMode = .update,
        limit: Int = 0,
        targets: [SemanticCandidate]? = nil,
        priority: [String] = [],
        targetIDs: [String]? = nil,
        resume: AIIndexReceipt? = nil
    ) {
        guard !isBuilding, !isLoadingIndex, let lib = appState.libHandle, let dir = storeLock.withLock({ cacheDir }) else { return }
        guard packId == appState.aiModels.activeSemanticPackId else { return }
        guard AIModelManager.isPackReady(packId) else {
            appState.showToast("请先在智能中心安装语义搜图模型")
            appState.openAIStudio(tab: .models)
            return
        }

        if let pending = recovery, pending.interrupted,
           (pending.stage != nil && resume?.stage != pending.stage) || (pending.targets != nil && resume == nil) {
            appState.showToast(AIRecoveryText.t("pending"), severity: .warning)
            return
        }
        let revision = lib.rev
        let partial = targets != nil || targetIDs != nil || resume?.targets != nil || (limit > 0 && (!forceRebuild || !itemEntries.isEmpty))
        if partial && (forceRebuild || isModelMismatch(activePackId: packId)) {
            appState.showToast(AIRecoveryText.t("semanticFull"), severity: .warning)
            return
        }
        if partial && !itemEntries.isEmpty && AIModelManager.spec(for: packId)?.dim != embDim {
            appState.showToast(TroveL10n.t("semantic.scope.dimension", fallback: "向量维度不匹配"), severity: .warning)
            return
        }
        let store = AIIndexStore(dir)
        let staged = forceRebuild || isModelMismatch(activePackId: packId)
            || (!itemEntries.isEmpty && AIModelManager.spec(for: packId)?.dim != embDim)
        let request = resume ?? AIIndexReceipt(stage: staged ? UUID() : nil, targets: targets?.map(\.id) ?? targetIDs,
                                               priority: priority, limit: limit, mode: mode)
        let liveDir = dir
        let output = request.stage.map(store.directory) ?? liveDir
        let libPathSnap = storeLock.withLock { libraryPath }
        let retainedIds = partial ? rowIds : []
        let retainedUids = partial ? uidToItemId : [:]
        let previousFailures = partial ? indexFailures : [:]
        let (liveEntries, liveMatrix, liveVec, liveModel, liveDim, capturedGen) = storeLock.withLock { () -> ([String: SemanticIndexEntry], [Float], TroveVecIndexHandle?, String, Int, UInt64) in
            let oldVec = forceRebuild ? nil : vecIndex
            return (itemEntries, embMatrix, oldVec, modelId, embDim, cacheGeneration)
        }
        let restrictedAIFolders = appState.restrictedAIFolderIds()
        let vault = appState.privacyVault.stateRevision

        flushSilentPersistenceIfNeeded()
        isBuilding = true
        buildProcessed = 0
        buildProgress = 0
        totalCandidates = 0
        itemsPerSec = 0
        etaSeconds = 0

        let taskId = "ai.semantic.index"
        let scheduler = TroveBackgroundScheduler.shared
        scheduler.registerTask(
            id: taskId,
            kind: .semanticIndex,
            title: TroveL10n.t("ai.task.semantic_index", fallback: "建立画面语义索引"),
            detail: TroveL10n.t("ai.task.preparing", fallback: "正在准备素材列表…"),
            total: 0
        ) { [weak self] in
            self?.cancelBuild()
        }

        let rt = self.runtime
        let onTotals: @MainActor @Sendable (Int, Int, Double) -> Void = { [weak self] total, idxCnt, prog in
            guard let self, self.storeLock.withLock({ self.cacheDir == dir && self.cacheGeneration == capturedGen }) else { return }
            self.totalCandidates = total
            self.buildProcessed = idxCnt
            self.buildProgress = prog
            TroveBackgroundScheduler.shared.updateTask(
                id: taskId,
                detail: TroveL10n.f("ai.task.index_progress", fallback: "已索引 %d / %d 项", idxCnt, total),
                processed: idxCnt,
                total: total,
                progress: prog
            )
        }
        let onProgress: @MainActor @Sendable (Int, Double, Double, Double) -> Void = { [weak self] idxCnt, prog, ips, eta in
            guard let self, self.storeLock.withLock({ self.cacheDir == dir && self.cacheGeneration == capturedGen }) else { return }
            self.buildProcessed = idxCnt
            self.buildProgress = prog
            self.itemsPerSec = ips
            self.etaSeconds = eta
            let detail = ips > 0.1
                ? String(format: "%d / %d · %.1f 项/秒", idxCnt, self.totalCandidates, ips)
                : "\(idxCnt) / \(self.totalCandidates)"
            TroveBackgroundScheduler.shared.updateTask(
                id: taskId,
                detail: detail,
                processed: idxCnt,
                total: self.totalCandidates,
                progress: prog
            )
        }

        struct BuildResult: Sendable {
            let entries: [String: SemanticIndexEntry]
            let ids: [String]
            let matrix: [Float]
            let vecIndex: TroveVecIndexHandle?
            let uidToItemId: [UInt64: String]
            let meta: SemanticIndexMeta
            let newlyEmbedded: Int
            let failures: [String: String]
            let failedCount: Int
            let skippedPrivacyCount: Int
            let firstError: String?
            let finalSpeed: Double
            let cancelled: Bool
            let saveError: String?
        }

        buildTask = Task { @MainActor [weak self, weak appState] in
            defer {
                if let self, self.cacheGeneration == capturedGen {
                    self.isBuilding = false
                    self.buildTask = nil
                    TroveBackgroundScheduler.shared.finishTask(id: taskId)
                }
            }
            // Read the complete plan before touching a live vector index. A cancelled
            // or stale read cannot turn a short manifest into a mass deletion.
            let planner = Task.detached(priority: .utility) {
                try SemanticIndexPlan.read(library: lib, revision: revision, libraryPath: libPathSnap,
                                           blocked: restrictedAIFolders, targets: targets, limit: limit,
                                           targetIDs: targets == nil ? request.targets : nil)
            }
            let plan: SemanticIndexPlan
            do {
                plan = try await withTaskCancellationHandler { try await planner.value } onCancel: { planner.cancel() }
            } catch {
                if !Task.isCancelled, appState?.libHandle === lib {
                    appState?.showToast(error.localizedDescription, severity: .warning)
                }
                return
            }
            guard !Task.isCancelled, let owner = appState, owner.libHandle === lib,
                  self?.cacheGeneration == capturedGen, owner.privacyVault.stateRevision == vault,
                  owner.aiModels.activeSemanticPackId == packId, owner.restrictedAIFolderIds() == restrictedAIFolders
            else { return }
            let receipt = request.resolved(in: plan, keeping: previousFailures)
            guard receipt.targets?.isEmpty != true, request.priority.isEmpty || !receipt.priority.isEmpty else {
                owner.showToast(AIRecoveryText.t("empty"), severity: .warning)
                return
            }
            let current: @MainActor @Sendable () -> Bool = { [weak self, weak owner] in
                guard let self, let owner else { return false }
                return owner.libHandle === lib && self.cacheGeneration == capturedGen && self.cacheDir == liveDir
                    && owner.privacyVault.stateRevision == vault && owner.restrictedAIFolderIds() == restrictedAIFolders
                    && owner.aiModels.activeSemanticPackId == packId
            }
            do {
                try receipt.save(store)
                self?.recovery = receipt
            } catch {
                owner.showToast(error.localizedDescription, severity: .warning)
                return
            }
            let worker = Task.detached(priority: .utility) { () -> BuildResult in
                let dir = TrovePaths.ensureDirectory(output)
                let cal = rt.calibrationParams(packId: packId)
                let checkpoint = receipt.stage == nil ? nil : Self.loadOrMigrateStore(dir: dir)
                let prevEntries = receipt.stage == nil ? liveEntries : (checkpoint?.meta.items ?? [:])
                let prevMatrix = receipt.stage == nil ? liveMatrix : (checkpoint?.matrix ?? [])
                let prevVecSnap = receipt.stage == nil ? liveVec : checkpoint?.vecIndex
                let prevModel = receipt.stage == nil ? liveModel : checkpoint?.meta.modelId
                let prevDim = receipt.stage == nil ? liveDim : checkpoint?.meta.dim
                let sameModelAndDim = prevModel == packId && prevDim == cal.dim
                var saveError: String?

                var reusablePrevVec = prevVecSnap
                let activeVec: TroveVecIndexHandle?
                if partial && !prevEntries.isEmpty {
                    activeVec = prevVecSnap
                } else if let prevVec = reusablePrevVec, (prevVec.stats()?.dim ?? 0) == cal.dim {
                    activeVec = prevVec
                } else {
                    reusablePrevVec = nil
                    activeVec = TroveVecIndexHandle(indexDir: dir.path, dim: UInt32(cal.dim))
                }

                let vecAliveBefore = activeVec?.stats()?.aliveCount ?? 0
                let canReuseViaVec = sameModelAndDim && activeVec != nil && vecAliveBefore > 0
                let canReuseViaMatrix = sameModelAndDim && !prevMatrix.isEmpty

                let jobs = plan.jobs
                let skippedPrivacyCount = plan.skipped
                let t0 = CFAbsoluteTimeGetCurrent()
                var nextEntries: [String: SemanticIndexEntry] = partial ? prevEntries : [:]
                var nextIds: [String] = retainedIds
                var nextMatrix: [Float] = partial && activeVec == nil ? prevMatrix : []
                var nextUidMap: [UInt64: String] = retainedUids
                nextEntries.reserveCapacity(jobs.count)
                nextIds.reserveCapacity(jobs.count)
                nextUidMap.reserveCapacity(jobs.count)
                if activeVec == nil {
                    nextMatrix.reserveCapacity(jobs.count * cal.dim)
                }

                var staleUids: [UInt64] = []
                if !partial, canReuseViaVec {
                    let currentJobIds = Set(jobs.map(\.id))
                    for oldId in prevEntries.keys where !currentJobIds.contains(oldId) {
                        staleUids.append(TroveLibraryHandle.itemUid(forId: oldId))
                    }
                }

                var todo: [SemanticIndexPlan.Job] = []
                var pendingMigrateUids: [UInt64] = []
                var pendingMigrateVecs: [Float] = []
                for j in jobs {
                    if partial {
                        if let old = prevEntries[j.id], old.size == j.size, old.mtime == j.mtime,
                           !(mode == .refine && old.quick == true) && previousFailures[j.id] == nil { continue }
                        todo.append(j)
                        continue
                    }
                    if var old = prevEntries[j.id] {
                        // Keep the old stamp and vector until the replacement succeeds.
                        let refine = old.size != j.size || old.mtime != j.mtime || (mode == .refine && old.quick == true)
                        if canReuseViaVec {
                            old.row = nextIds.count
                            nextIds.append(j.id)
                            nextEntries[j.id] = old
                            nextUidMap[TroveLibraryHandle.itemUid(forId: j.id)] = j.id
                            if refine { todo.append(j) }
                            continue
                        } else if canReuseViaMatrix {
                            let start = old.row * cal.dim
                            let end = start + cal.dim
                            if start >= 0 && end <= prevMatrix.count {
                                old.row = nextIds.count
                                nextIds.append(j.id)
                                nextEntries[j.id] = old
                                if refine { todo.append(j) }
                                let uid = TroveLibraryHandle.itemUid(forId: j.id)
                                nextUidMap[uid] = j.id
                                if let activeVec {
                                    pendingMigrateUids.append(uid)
                                    pendingMigrateVecs.append(contentsOf: prevMatrix[start..<end])
                                    if pendingMigrateUids.count >= 512 {
                                        if await current(), activeVec.upsertBatch(itemUids: pendingMigrateUids, vectorsFlat: pendingMigrateVecs) < 0 {
                                            saveError = AIRecoveryText.t("writeError")
                                        }
                                        pendingMigrateUids.removeAll(keepingCapacity: true)
                                        pendingMigrateVecs.removeAll(keepingCapacity: true)
                                    }
                                } else {
                                    nextMatrix.append(contentsOf: prevMatrix[start..<end])
                                }
                                continue
                            }
                        }
                    }
                    todo.append(j)
                }
                if let activeVec, !pendingMigrateUids.isEmpty {
                    if await current(), activeVec.upsertBatch(itemUids: pendingMigrateUids, vectorsFlat: pendingMigrateVecs) < 0 {
                        saveError = AIRecoveryText.t("writeError")
                    }
                    pendingMigrateUids.removeAll()
                    pendingMigrateVecs.removeAll()
                }

                receipt.prioritize(&todo, id: \.id)
                let total = jobs.count
                var processed = total - todo.count
                var newlyEmbedded = 0
                var failures = previousFailures
                var failedCount = 0
                var firstError: String? = nil
                var lastCheckpointTime = t0
                var lastCheckpointEmbedded = 0

                var walBatchUids: [UInt64] = []
                var walBatchVecs: [Float] = []
                walBatchUids.reserveCapacity(64)
                walBatchVecs.reserveCapacity(64 * cal.dim)

                func flushWalBatch() {
                    guard let activeVec, !walBatchUids.isEmpty else { return }
                    // P0-03 defense-in-depth: isolate Private Vault vectors before VecIndex write so global centroids stay clean.
                    let vaultIds = VaultCacheGate.shared.vaultItemIds(forLibraryPath: libPathSnap)
                    if !vaultIds.isEmpty {
                        let blockedUids = Set(vaultIds.map { TroveLibraryHandle.itemUid(forId: $0) })
                        var safeUids: [UInt64] = []
                        var safeVecs: [Float] = []
                        safeUids.reserveCapacity(walBatchUids.count)
                        safeVecs.reserveCapacity(walBatchVecs.count)
                        for (i, u) in walBatchUids.enumerated() where !blockedUids.contains(u) {
                            let s = i * cal.dim
                            if s + cal.dim <= walBatchVecs.count {
                                safeUids.append(u)
                                safeVecs.append(contentsOf: walBatchVecs[s..<(s + cal.dim)])
                            }
                        }
                        if !safeUids.isEmpty {
                            if activeVec.upsertBatch(itemUids: safeUids, vectorsFlat: safeVecs) < 0 {
                                saveError = AIRecoveryText.t("writeError")
                            }
                        }
                    } else {
                        if activeVec.upsertBatch(itemUids: walBatchUids, vectorsFlat: walBatchVecs) < 0 {
                            saveError = AIRecoveryText.t("writeError")
                        }
                    }
                    walBatchUids.removeAll(keepingCapacity: true)
                    walBatchVecs.removeAll(keepingCapacity: true)
                }

                await onTotals(total, processed, total > 0 ? Double(processed) / Double(total) : 1.0)

                // Batch-fetch compound metadata only for `todo` items so PBR material
                // bundles (whose primary file may be `.png`/`.jpg`) always activate multi-view pooling
                // with zero extra `itemDetailDict` overhead for ordinary 2D raster photos.
                if !todo.isEmpty {
                    let slabChunkSize = 4096
                    var chunkStart = 0
                    while chunkStart < todo.count {
                        if Task.isCancelled { break }
                        let chunkEnd = min(todo.count, chunkStart + slabChunkSize)
                        let indices = todo[chunkStart..<chunkEnd].map(\.index)
                        let metas = lib.itemsCardMetaSlab(itemIndices: indices, fieldsMask: CardMetaSlabMask.compound)
                        for offset in 0..<min(metas.count, chunkEnd - chunkStart) {
                            todo[chunkStart + offset].cardMeta = metas[offset]
                        }
                        chunkStart = chunkEnd
                    }
                }

                // Dynamically thermal-governed ANE embedding pipeline (1..4 concurrent workers)
                await scheduler.runAdaptiveBatch(
                    items: todo,
                    baseConcurrency: 4,
                    kind: .semanticIndex,
                    work: { job -> Result<(vector: [Float], quick: Bool), Error> in
                        do {
                            let multimodal = Self.resolveMultimodalContext(
                                lib: lib,
                                itemIdx: job.index,
                                ext: job.source.ext,
                                cardMeta: job.cardMeta,
                                checkCardMetaSlabIfNil: false
                            )
                            let vec = try Self.encodeAssetSync(
                                runtime: rt,
                                originalPath: job.source.original,
                                thumbPath: job.source.thumb ?? job.source.original,
                                ext: job.source.ext,
                                packId: packId,
                                traits: multimodal.traits,
                                members: multimodal.members,
                                quickFill: mode == .quickFill
                            )
                            return .success(vec)
                        } catch {
                            return .failure(error)
                        }
                    },
                    onResult: { job, outcome in
                        switch outcome {
                        case .success(let encoded) where encoded.vector.count == cal.dim:
                            let vec = encoded.vector
                            let oldRow = nextEntries[job.id]?.row
                            let uid = TroveLibraryHandle.itemUid(forId: job.id)
                            nextEntries[job.id] = SemanticIndexEntry(
                                size: job.size, mtime: job.mtime, row: oldRow ?? nextIds.count,
                                quick: encoded.quick ? true : nil
                            )
                            if oldRow == nil { nextIds.append(job.id) }
                            nextUidMap[uid] = job.id
                            if activeVec != nil {
                                walBatchUids.append(uid)
                                walBatchVecs.append(contentsOf: vec)
                                if walBatchUids.count >= 64, await current() {
                                    flushWalBatch()
                                }
                            } else if let oldRow {
                                let start = oldRow * cal.dim
                                nextMatrix.replaceSubrange(start..<(start + cal.dim), with: vec)
                            } else {
                                nextMatrix.append(contentsOf: vec)
                            }
                            failures.removeValue(forKey: job.id)
                            newlyEmbedded += 1
                        case .success:
                            failedCount += 1
                            let message = TroveL10n.t("semantic.scope.dimension", fallback: "向量维度不匹配")
                            failures[job.id] = message
                            if firstError == nil { firstError = message }
                        case .failure(let err):
                            if !(err is CancellationError) {
                                failedCount += 1
                                failures[job.id] = err.localizedDescription
                                if firstError == nil { firstError = err.localizedDescription }
                            }
                        }
                        processed += 1

                        // Checkpoint metadata every 1000 newly embedded items OR every 30s (O(1) WAL flush!).
                        let now = CFAbsoluteTimeGetCurrent()
                        if (newlyEmbedded - lastCheckpointEmbedded >= 1000
                            || (newlyEmbedded > lastCheckpointEmbedded && now - lastCheckpointTime >= 30.0)),
                           await current() {
                            lastCheckpointEmbedded = newlyEmbedded
                            lastCheckpointTime = now
                            flushWalBatch()
                            let meta = SemanticIndexMeta(
                                version: 2,
                                libraryPath: libPathSnap,
                                modelId: packId,
                                dim: cal.dim,
                                logitScale: cal.scale,
                                logitBias: cal.bias,
                                items: nextEntries,
                                updatedAt: Date().timeIntervalSince1970
                            )
                            do {
                                guard saveError == nil else { return }
                                if activeVec != nil {
                                    try AICoreMLSupport.writeAtomicJSON(meta, to: dir.appendingPathComponent("index.json"))
                                } else {
                                    try Self.writeToDisk(dir: dir, meta: meta, matrix: nextMatrix)
                                }
                                guard await current() else { return }
                                let pending = receipt.checkpoint(completed: processed, total: total, failures: failures)
                                try pending.save(store)
                            } catch {
                                saveError = error.localizedDescription
                                fputs("[SemanticSearchEngine] checkpoint write failed: \(error.localizedDescription)\n", stderr)
                            }
                        }

                        if processed % 12 == 0 || processed == total {
                            let dt = max(0.05, now - t0)
                            let ips = Double(newlyEmbedded) / dt
                            let rem = max(0, total - processed)
                            let eta = ips > 0.1 ? Double(rem) / ips : 0
                            let prog = total > 0 ? Double(processed) / Double(total) : 1.0
                            await onProgress(processed, prog, ips, eta)
                        }
                    }
                )

                if await current() {
                    flushWalBatch()
                    if receipt.stage != nil, let activeVec, activeVec.compact() < 0 {
                        saveError = AIRecoveryText.t("writeError")
                    }
                }

                let cancelled = Task.isCancelled
                let finalMeta = SemanticIndexMeta(
                    version: 2,
                    libraryPath: libPathSnap,
                    modelId: packId,
                    dim: cal.dim,
                    logitScale: cal.scale,
                    logitBias: cal.bias,
                    items: nextEntries,
                    updatedAt: Date().timeIntervalSince1970
                )
                if let activeVec, (activeVec.stats()?.aliveCount ?? 0) < nextIds.count {
                    saveError = AIRecoveryText.t("writeError")
                }
                if await current(), saveError == nil, !nextIds.isEmpty || receipt.stage != nil || skippedPrivacyCount > 0 {
                    do {
                        if let activeVec {
                            try AICoreMLSupport.writeAtomicJSON(finalMeta, to: dir.appendingPathComponent("index.json"))
                            // An interrupted scan must not evict vectors still referenced by the active metadata.
                            if !staleUids.isEmpty { _ = activeVec.removeBatch(itemUids: staleUids) }
                            activeVec.compactIfPending()
                            // Remove stale legacy float32 embs.bin once Rust mmap VecIndex owns the store.
                            try? FileManager.default.removeItem(at: dir.appendingPathComponent("embs.bin"))
                        } else {
                            try Self.writeToDisk(dir: dir, meta: finalMeta, matrix: nextMatrix)
                        }
                    } catch {
                        saveError = error.localizedDescription
                        fputs("[SemanticSearchEngine] final write failed: \(error.localizedDescription)\n", stderr)
                    }
                }

                let elapsed = CFAbsoluteTimeGetCurrent() - t0
                let finalSpeed = elapsed > 0.05 ? Double(newlyEmbedded) / elapsed : 0
                return BuildResult(
                    entries: nextEntries,
                    ids: nextIds,
                    matrix: nextMatrix,
                    vecIndex: activeVec,
                    uidToItemId: nextUidMap,
                    meta: finalMeta,
                    newlyEmbedded: newlyEmbedded,
                    failures: failures,
                    failedCount: failedCount,
                    skippedPrivacyCount: skippedPrivacyCount,
                    firstError: firstError,
                    finalSpeed: finalSpeed,
                    cancelled: cancelled, saveError: saveError
                )
            }
            let res = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard let self, current() else { return }
            var next = receipt.checkpoint(completed: self.buildProcessed, total: self.totalCandidates, failures: res.failures)
            next.error = res.saveError
            if receipt.stage != nil && lib.rev != revision { next.error = AIRecoveryText.t("changed") }
            next.interrupted = res.cancelled || Task.isCancelled || next.error != nil || (receipt.stage != nil && res.failedCount > 0)
            self.indexFailures = res.failures
            self.recovery = next.interrupted || !next.failures.isEmpty ? next : nil
            do {
                if let stage = receipt.stage, !next.interrupted {
                    try store.activate(stage)
                    self.storeLock.withLock { self.cacheDir = output }
                    Task.detached(priority: .utility) { store.retire(liveDir, face: false) }
                }
                try next.save(store)
            } catch {
                if self.cacheDir == liveDir && receipt.stage != nil { self.recovery = receipt }
                owner.showToast(error.localizedDescription, severity: .warning)
                if self.cacheDir != output { return }
            }
            if let error = next.error {
                owner.showToast(error, severity: .warning)
                return
            }
            if receipt.stage != nil && next.interrupted {
                owner.showToast(AIRecoveryText.t("retained"), severity: .warning)
                return
            }
            let stillCurrent: Bool = self.storeLock.withLock {
                guard self.cacheDir == output && self.cacheGeneration == capturedGen else { return false }
                self.itemEntries = res.entries
                self.quickCount = res.entries.values.count { $0.quick == true }
                self.rowIds = res.ids
                self.embMatrix = res.matrix
                self.vecIndex = res.vecIndex
                self.uidToItemId = res.uidToItemId
                self.embDim = res.meta.dim
                self.logitScale = res.meta.logitScale
                self.logitBias = res.meta.logitBias
                return true
            }
            guard stillCurrent else { return }

            self.modelId = packId
            self.dim = res.meta.dim
            self.indexedCount = res.ids.count
            self.lastBuiltAt = res.meta.updatedAt
            self.isRustVecIndexActive = res.vecIndex != nil
            if !res.cancelled { self.buildProgress = 1.0 }
            self.itemsPerSec = res.finalSpeed
            self.etaSeconds = 0

            guard let appState, appState.libHandle === lib else { return }
            let privacySuffix = res.skippedPrivacyCount > 0
                ? TroveL10n.f("semantic.scope.skipped", fallback: "（已跳过 %d 项受保护或已删除素材）", res.skippedPrivacyCount)
                : ""
            if partial {
                appState.showToast(receipt.progressMessage(completed: self.buildProcessed, total: self.totalCandidates,
                                                           failed: res.failedCount, paused: res.cancelled),
                                   severity: res.failedCount > 0 ? .warning : .info)
            } else if res.cancelled {
                appState.showToast("已暂停语义索引（已保存 \(res.ids.count) 项进度）\(privacySuffix)")
            } else if res.failedCount > 0 {
                appState.showToast(TroveL10n.f(
                    "ai.task.index_incomplete",
                    fallback: "已保留 %d 项索引，%d 项未完成。%@",
                    res.ids.count, res.failedCount, res.firstError ?? ""
                ) + privacySuffix)
            } else if res.ids.isEmpty && res.skippedPrivacyCount > 0 {
                appState.showToast(privacySuffix)
            } else {
                appState.showToast(TroveL10n.f(
                    "ai.task.index_complete",
                    fallback: "语义索引完成，共 %d 项（本次分析 %d 项，%.1f 张/秒）",
                    res.ids.count, res.newlyEmbedded, res.finalSpeed
                ) + privacySuffix)
            }
        }
    }

    func dismissRecovery() {
        guard let cacheDir, !isBuilding else { return }
        AIIndexStore(cacheDir).discard(recovery)
        recovery = nil
        indexFailures = [:]
    }

    func cancelBuild() {
        buildTask?.cancel()
        buildTask = nil
    }
}
