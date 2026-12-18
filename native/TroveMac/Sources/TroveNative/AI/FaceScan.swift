import Foundation

extension FaceRecognitionEngine {
    // MARK: - Resumable 500-Item / 30s Checkpointed Face Scan (with RAW Support & Thermal Governance)

    func scanLibrary(appState: AppState, forceRescan: Bool = false, limit: Int = 0,
                     priority: [String] = [], targets: [String]? = nil, resume: AIIndexReceipt? = nil) {
        guard !isScanning, isLoaded, let lib = appState.libHandle, let dir = lock.withLock({ cacheDir }) else { return }
        let packSpec = appState.aiModels.activeFaceSpec
        guard AIModelManager.isPackReady(packSpec.id) else {
            appState.showToast("请先在智能中心安装人物识别模型")
            appState.openAIStudio(tab: .models)
            return
        }

        let (libPathSnap, liveMeta, liveEmbs, liveVec, capturedGen) = lock.withLock {
            (libraryPath, meta, embsMatrix, faceVecIndex, cacheGeneration)
        }
        let store = AIIndexStore(dir)
        let minQ = resume?.faceQuality ?? minQuality
        let revision = lib.rev
        if let pending = recovery, pending.interrupted,
           (pending.stage != nil && resume?.stage != pending.stage) || (pending.targets != nil && resume == nil) {
            appState.showToast(AIRecoveryText.t("pending"), severity: .warning)
            return
        }
        let staged = forceRescan || liveMeta.map {
            $0.modelId != packSpec.id || $0.dim != packSpec.dim || $0.minQuality != minQ || $0.minWidth != 32
        } == true
        let partial = targets != nil || resume?.targets != nil || limit > 0
        if staged && partial && liveMeta != nil {
            appState.showToast(AIRecoveryText.t("full"), severity: .warning)
            return
        }
        let request = resume ?? AIIndexReceipt(stage: staged ? UUID() : nil, targets: targets, priority: priority,
                                               limit: limit, faceQuality: minQ)
        let output = request.stage.map(store.directory) ?? dir
        let visible = appState.privacyVault.stateRevision
        let restrictedAIFolders = appState.restrictedAIFolderIds()
        let current: @MainActor @Sendable () -> Bool = { [weak self, weak appState] in
            guard let self, let appState else { return false }
            return self.cacheGeneration == capturedGen && appState.libHandle === lib
                && appState.privacyVault.stateRevision == visible && appState.restrictedAIFolderIds() == restrictedAIFolders
                && appState.aiModels.activeFacePackId == packSpec.id
        }
        let previousFailures: [String: String] = partial ? (recovery?.failures ?? [:]) : [:]
        flushPendingIncrementalPersistence(sync: true)
        resetIncrementalTracking()
        cropRefreshTask?.cancel()
        cropRefreshTask = nil
        let th = clusterThreshold
        let minW: Float = 32.0

        isScanning = true
        scanProgress = 0
        scannedCount = 0
        totalCandidates = 0

        let taskId = "ai.face.scan"
        let scheduler = TroveBackgroundScheduler.shared
        scheduler.registerTask(
            id: taskId,
            kind: .faceScan,
            title: TroveL10n.t("task.face", fallback: "人物检测与聚类"),
            detail: TroveL10n.t("ai.task.face_scan", fallback: "正在扫描图片与 RAW 素材…"),
            total: 0
        ) { [weak self] in
            self?.cancelScan()
        }

        let rt = self.runtime
        let onTotals: @MainActor @Sendable (Int, Int, Double) -> Void = { [weak self] total, done, prog in
            guard let self, self.lock.withLock({ self.cacheDir == dir && self.cacheGeneration == capturedGen }) else { return }
            self.totalCandidates = total
            self.scannedCount = done
            self.scanProgress = prog
            TroveBackgroundScheduler.shared.updateTask(
                id: taskId,
                detail: TroveL10n.f("ai.task.item_progress", fallback: "%d / %d 项", done, total),
                processed: done,
                total: total,
                progress: prog
            )
        }
        let onProgress: @MainActor @Sendable (Int, Double) -> Void = { [weak self] count, prog in
            guard let self, self.lock.withLock({ self.cacheDir == dir && self.cacheGeneration == capturedGen }) else { return }
            self.scannedCount = count
            self.scanProgress = prog
            TroveBackgroundScheduler.shared.updateTask(
                id: taskId,
                detail: TroveL10n.f("ai.task.item_progress", fallback: "%d / %d 项", count, self.totalCandidates),
                processed: count,
                total: self.totalCandidates,
                progress: prog
            )
        }

        struct ScanResult: Sendable {
            let meta: FaceIndexMeta
            let matrix: [Float]
            let vecIndex: TroveVecIndexHandle?
            let elapsed: Double
            let skippedPrivacyCount: Int
            let newlyScanned: Int
            let cancelled: Bool
            let embedError: String?
            let failures: [String: String]
            let saveError: String?
        }

        scanTask = Task { @MainActor [weak self, weak appState] in
            defer {
                if let self, self.cacheGeneration == capturedGen {
                    self.isScanning = false
                    self.scanTask = nil
                    TroveBackgroundScheduler.shared.finishTask(id: taskId)
                }
            }
            let planner = Task.detached(priority: .utility) {
                try SemanticIndexPlan.read(library: lib, revision: revision, libraryPath: libPathSnap,
                                           blocked: restrictedAIFolders, targets: nil, limit: limit,
                                           targetIDs: request.targets, facesOnly: true)
            }
            let plan: SemanticIndexPlan
            let receipt: AIIndexReceipt
            do {
                plan = try await withTaskCancellationHandler {
                    try await planner.value
                } onCancel: {
                    planner.cancel()
                }
                guard current(), !Task.isCancelled else { return }
                receipt = request.resolved(in: plan, keeping: previousFailures)
                guard receipt.targets?.isEmpty != true, request.priority.isEmpty || !receipt.priority.isEmpty else {
                    appState?.showToast(AIRecoveryText.t("empty"), severity: .warning)
                    return
                }
                try receipt.save(store)
                self?.recovery = receipt
            } catch {
                if current(), !Task.isCancelled { appState?.showToast(error.localizedDescription, severity: .warning) }
                return
            }
            let worker = Task.detached(priority: .utility) { () -> ScanResult? in
                guard await current() else { return nil }
                let dir = TrovePaths.ensureDirectory(output)
                let checkpoint = receipt.stage == nil ? nil : Self.loadOrMigrateV2FromDisk(dir: dir)
                let prevMeta = receipt.stage == nil ? liveMeta : checkpoint?.meta
                let prevEmbs = receipt.stage == nil ? liveEmbs : (checkpoint?.matrix ?? [])
                let prevVecIndex = receipt.stage == nil ? liveVec : checkpoint?.vecIndex
                var saveError: String?
                if receipt.stage != nil, let liveMeta, liveMeta.modelId == packSpec.id {
                    do { try FaceManualArchive(liveMeta).save(dir) } catch { saveError = error.localizedDescription }
                }
                let t0 = CFAbsoluteTimeGetCurrent()

                let skippedPrivacyCount = plan.skipped
                guard let scan = try? FaceScanPlan(scope: plan, previous: prevMeta, partial: partial,
                                                   failures: previousFailures) else { return nil }
                var failures = scan.failures
                let total = scan.total
                var todo = scan.todo
                var done = total - todo.count
                await onTotals(total, done, total > 0 ? Double(done) / Double(total) : 1.0)
                if partial && todo.isEmpty, let prevMeta,
                   !prevMeta.faces.contains(where: { $0.p.isEmpty && $0.ignored != true }) {
                    return ScanResult(meta: prevMeta, matrix: prevEmbs, vecIndex: prevVecIndex,
                                      elapsed: CFAbsoluteTimeGetCurrent() - t0, skippedPrivacyCount: skippedPrivacyCount,
                                      newlyScanned: 0, cancelled: false, embedError: nil,
                                      failures: failures, saveError: nil)
                }

                let vecDir = Self.vecDirectory(for: dir)
                let sameModelAndDim = prevMeta != nil
                    && prevMeta?.modelId == packSpec.id
                    && prevMeta?.dim == packSpec.dim

                let activeVec: TroveVecIndexHandle?
                if let prevVecIndex, (prevVecIndex.stats()?.dim ?? 0) == packSpec.dim {
                    activeVec = prevVecIndex
                } else {
                    _ = TrovePaths.ensureDirectory(vecDir)
                    activeVec = TroveVecIndexHandle(indexDir: vecDir.path, dim: UInt32(packSpec.dim))
                }

                // Materialize reusable face vectors transiently from Rust VecIndex (or legacy prevEmbs)
                let prevEmbsForReuse: [Float]
                if sameModelAndDim, let pm = prevMeta {
                    if !prevEmbs.isEmpty {
                        prevEmbsForReuse = prevEmbs
                    } else if let vh = activeVec, (vh.stats()?.aliveCount ?? 0) > 0 {
                        prevEmbsForReuse = Self.materializeMatrixFromVecIndex(meta: pm, vecIndex: vh, includeCentroids: true)
                    } else {
                        prevEmbsForReuse = []
                    }
                } else {
                    prevEmbsForReuse = []
                }

                // A library of non-portraits has valid scan stamps but no embedding matrix.
                let canReuse = sameModelAndDim && prevMeta?.minQuality == minQ && prevMeta?.minWidth == minW
                    && (prevMeta?.faces.isEmpty == true || !prevEmbsForReuse.isEmpty)

                let cropsDir = TrovePaths.ensureDirectory(dir.appendingPathComponent("crops", isDirectory: true))
                let faceCropsDir = TrovePaths.ensureDirectory(dir.appendingPathComponent("face_crops", isDirectory: true))

                var allFaces: [FaceRecord] = []
                var allFaceEmbs: [Float] = []
                var itemMap: [String: FaceItemRecord] = [:]
                var pendingThumbJPEGs: [Int: Data] = [:]
                var oldPeople = prevMeta?.people ?? []
                var retainedCovers = [String: Int]()

                let fm = FileManager.default
                let prevFaceCount = prevMeta?.faces.count ?? 0
                for j in scan.retained {
                    if Task.isCancelled { return nil }
                    if canReuse,
                       let pm = prevMeta,
                       let irec = pm.items[j.id],
                       irec.s == j.size,
                       irec.m == j.mtime,
                       irec.r.allSatisfy({ $0 >= 0 && $0 < prevFaceCount && ($0 + 1) * packSpec.dim <= prevEmbsForReuse.count })
                    {
                        var newRows: [Int] = []
                        for oldRow in irec.r {
                            let newRow = allFaces.count
                            var f = pm.faces[oldRow]
                            if f.fid == nil || f.fid?.isEmpty == true {
                                f.fid = f.resolvedFaceId(row: oldRow)
                            }
                            if f.cover == true { retainedCovers[f.p] = newRow }
                            allFaces.append(f)
                            let s = oldRow * packSpec.dim
                            allFaceEmbs.append(contentsOf: prevEmbsForReuse[s..<(s + packSpec.dim)])
                            let oldCrop = faceCropsDir.appendingPathComponent("\(oldRow).jpg")
                            if oldRow != newRow, fm.fileExists(atPath: oldCrop.path),
                               let d = try? Data(contentsOf: oldCrop)
                            {
                                pendingThumbJPEGs[newRow] = d
                            }
                            newRows.append(newRow)
                        }
                        itemMap[j.id] = FaceItemRecord(m: j.mtime, s: j.size, r: newRows)
                    } else {
                        // An unavailable old vector must never silently drop an assignment.
                        saveError = AIRecoveryText.t("writeError")
                    }
                }
                let retainedFaceCount = partial ? allFaces.count : 0
                for i in oldPeople.indices {
                    oldPeople[i].cover = retainedCovers[oldPeople[i].id] ?? -1
                }
                receipt.prioritize(&todo, id: \.id)

                guard await current() else { return nil }
                for (r, data) in pendingThumbJPEGs {
                    try? data.write(to: faceCropsDir.appendingPathComponent("\(r).jpg"), options: .atomic)
                }
                pendingThumbJPEGs.removeAll()

                var pendingWalUids: [UInt64] = []
                var pendingWalVecs: [Float] = []
                pendingWalUids.reserveCapacity(128)
                pendingWalVecs.reserveCapacity(128 * packSpec.dim)

                func flushFaceWalBatch() {
                    guard let activeVec, !pendingWalUids.isEmpty else { return }
                    if activeVec.upsertBatch(itemUids: pendingWalUids, vectorsFlat: pendingWalVecs) < 0 {
                        saveError = AIRecoveryText.t("writeError")
                    }
                    pendingWalUids.removeAll(keepingCapacity: true)
                    pendingWalVecs.removeAll(keepingCapacity: true)
                }

                func persistCheckpointSync() {
                    flushFaceWalBatch()
                    guard saveError == nil else { return }
                    let checkpointMeta = FaceIndexMeta(
                        v: 2,
                        cropVersion: canReuse ? prevMeta?.cropVersion : FaceDetectionAligner.portraitCropVersion,
                        library: libPathSnap,
                        modelId: packSpec.id,
                        dim: packSpec.dim,
                        clusterThreshold: th,
                        minQuality: minQ,
                        minWidth: minW,
                        items: itemMap,
                        faces: allFaces,
                        people: oldPeople,
                        assign: FaceClustering.buildAssignMap(items: itemMap, faces: allFaces),
                        dismissedMerges: prevMeta?.dismissedMerges,
                        updatedAt: Date().timeIntervalSince1970
                    )
                    do {
                        if activeVec != nil {
                            try Self.writeMetaOnlyToDisk(dir: dir, meta: checkpointMeta)
                        } else {
                            try Self.writeFullToDisk(dir: dir, meta: checkpointMeta, matrix: allFaceEmbs)
                        }
                    } catch {
                        saveError = error.localizedDescription
                        fputs("[FaceRecognitionEngine] checkpoint write failed: \(error.localizedDescription)\n", stderr)
                    }
                }

                var firstEmbedError: String? = nil
                var newlyScanned = 0
                var lastCheckpointCount = 0
                var lastCheckpointTime = t0

                await scheduler.runAdaptiveBatch(
                    items: todo,
                    baseConcurrency: 2,
                    kind: .faceScan,
                    work: { job -> FaceDetectionAligner.DetectOutcome in
                        FaceDetectionAligner.detectAlignAndEmbedSync(
                            itemId: job.id,
                            imagePath: job.path,
                            minQuality: minQ,
                            minWidth: minW,
                            runtime: rt,
                            spec: packSpec
                        )
                    },
                    onResult: { job, outcome in
                        guard await current() else { return }
                        if firstEmbedError == nil, let err = outcome.embedError {
                            firstEmbedError = err
                        }
                        var rows: [Int] = []
                        for (rawFace, emb, jpegData) in outcome.faces {
                            let r = allFaces.count
                            var fRec = rawFace
                            if fRec.fid == nil || fRec.fid?.isEmpty == true {
                                fRec.fid = Self.makeStableFaceId(itemId: job.id)
                            }
                            allFaces.append(fRec)
                            allFaceEmbs.append(contentsOf: emb)
                            if activeVec != nil && emb.count == packSpec.dim {
                                pendingWalUids.append(fRec.vecUid(row: r))
                                pendingWalVecs.append(contentsOf: emb)
                                if pendingWalUids.count >= 128 {
                                    flushFaceWalBatch()
                                }
                            }
                            rows.append(r)
                            if let jpegData {
                                try? jpegData.write(to: faceCropsDir.appendingPathComponent("\(r).jpg"), options: .atomic)
                            }
                        }
                        // Never poison itemMap when an iCloud/PhotoKit image couldn't decode locally yet
                        // or returned only a tiny degraded preview with 0 detected faces.
                        if outcome.canIndex {
                            itemMap[job.id] = FaceItemRecord(m: job.mtime, s: job.size, r: rows)
                            failures.removeValue(forKey: job.id)
                        } else {
                            failures[job.id] = outcome.embedError ?? AIRecoveryText.t("decode")
                        }
                        done += 1
                        newlyScanned += 1

                        // Checkpoint every 500 newly scanned images OR every 30s so cancel/crash never loses work.
                        let now = CFAbsoluteTimeGetCurrent()
                        if newlyScanned - lastCheckpointCount >= 500
                            || (newlyScanned > lastCheckpointCount && now - lastCheckpointTime >= 30.0)
                        {
                            lastCheckpointCount = newlyScanned
                            lastCheckpointTime = now
                            if await current() {
                                persistCheckpointSync()
                                guard saveError == nil, await current() else { return }
                                let pending = receipt.checkpoint(completed: done, total: total, failures: failures)
                                do { try pending.save(store) } catch { saveError = error.localizedDescription }
                            }
                        }

                        if done % 10 == 0 || done == total {
                            await onProgress(done, total > 0 ? Double(done) / Double(total) : 1.0)
                        }
                    }
                )

                guard await current() else { return nil }
                flushFaceWalBatch()
                let wasCancelled = Task.isCancelled
                // On cancellation, still cluster & save all checkpointed progress so nothing is wasted!
                if wasCancelled && newlyScanned == 0 && prevMeta != nil {
                    return nil
                }

                guard await current() else { return nil }
                // Keep the old cover flags in crash checkpoints. Only the completed
                // clustering pass assigns new ones after remapping the row numbers.
                for row in allFaces.indices where allFaces[row].cover == true { allFaces[row].cover = nil }
                var identity = liveMeta ?? prevMeta
                if receipt.stage == nil { identity?.people = oldPeople }
                if receipt.stage != nil, var previous = identity, previous.modelId == packSpec.id {
                    let anchors = FaceManualArchive.read(dir) ?? FaceManualArchive(previous)
                    let missing = anchors.restore(items: itemMap, faces: &allFaces, people: &previous.people)
                    if missing > 0 && !wasCancelled {
                        saveError = TroveL10n.f("ai.recovery.unmatched", fallback: "有 %d 条人工记录无法安全匹配，已保留旧索引", missing)
                    }
                    identity = previous
                }
                var clustered = FaceClustering.clusterAndBuildMeta(
                    libraryPath: libPathSnap,
                    modelId: packSpec.id,
                    dim: packSpec.dim,
                    threshold: th,
                    minQuality: minQ,
                    minWidth: minW,
                    items: itemMap,
                    faces: allFaces,
                    faceEmbs: allFaceEmbs,
                    prevMeta: identity,
                    prevEmbs: receipt.stage == nil ? prevEmbsForReuse : [],
                    cropsDir: cropsDir,
                    faceCropsDir: faceCropsDir,
                    retainedFaceCount: retainedFaceCount
                )
                if !canReuse {
                    clustered.meta.cropVersion = FaceDetectionAligner.portraitCropVersion
                }

                if await current(), saveError == nil {
                    do {
                        if let activeVec {
                            // Keep the old vectors readable until the replacement metadata is durable.
                            var staleUids: [UInt64] = []
                            if let pm = prevMeta {
                                let newFaceUids = Set(clustered.meta.faces.enumerated().map { $0.element.vecUid(row: $0.offset) })
                                let newCentUids = Set(clustered.meta.people.map { Self.centroidUid(forPersonId: $0.id) })
                                for (r, f) in pm.faces.enumerated() {
                                    let u = f.vecUid(row: r)
                                    if !newFaceUids.contains(u) { staleUids.append(u) }
                                }
                                for p in pm.people {
                                    let u = Self.centroidUid(forPersonId: p.id)
                                    if !newCentUids.contains(u) { staleUids.append(u) }
                                }
                            }
                            guard Self.upsertFullMatrixToVecIndex(
                                meta: clustered.meta,
                                matrix: clustered.matrix,
                                vecIndex: activeVec,
                                compact: true,
                                retainedFaceCount: activeVec === prevVecIndex ? retainedFaceCount : 0
                            ), (activeVec.stats()?.aliveCount ?? 0) >= clustered.meta.faces.count + clustered.meta.people.count else {
                                throw CocoaError(.fileWriteUnknown)
                            }
                            guard await current() else { return nil }
                            try Self.writeMetaOnlyToDisk(dir: dir, meta: clustered.meta)
                            if !staleUids.isEmpty { _ = activeVec.removeBatch(itemUids: staleUids) }
                            try? FileManager.default.removeItem(at: dir.appendingPathComponent("embs.bin"))
                        } else {
                            try Self.writeFullToDisk(dir: dir, meta: clustered.meta, matrix: clustered.matrix)
                        }
                        Self.cleanupOrphanFaceCrops(in: faceCropsDir, validFaceCount: clustered.meta.faces.count)
                        Self.cleanupOrphanPersonCrops(in: cropsDir, validPersonIds: Set(clustered.meta.people.map(\.id)))
                    } catch {
                        saveError = error.localizedDescription
                        fputs("[FaceRecognitionEngine] scan write failed: \(error.localizedDescription)\n", stderr)
                    }
                }
                let dt = CFAbsoluteTimeGetCurrent() - t0
                return ScanResult(
                    meta: clustered.meta,
                    matrix: activeVec != nil ? [] : clustered.matrix,
                    vecIndex: activeVec,
                    elapsed: dt,
                    skippedPrivacyCount: skippedPrivacyCount,
                    newlyScanned: newlyScanned,
                    cancelled: wasCancelled,
                    embedError: firstEmbedError, failures: failures, saveError: saveError
                )
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard let self, current() else { return }
            guard let res = result else {
                self.isScanning = false
                appState?.showToast("已暂停人物扫描")
                return
            }
            var next = receipt.checkpoint(completed: self.scannedCount, total: self.totalCandidates, failures: res.failures)
            next.error = res.saveError
            if receipt.stage != nil && lib.rev != revision { next.error = AIRecoveryText.t("changed") }
            next.interrupted = res.cancelled || Task.isCancelled || next.error != nil || (receipt.stage != nil && !res.failures.isEmpty)
            self.recovery = next.interrupted || !next.failures.isEmpty ? next : nil
            do {
                if let stage = receipt.stage, !next.interrupted {
                    try store.activate(stage)
                    self.lock.withLock { self.cacheDir = output }
                    Task.detached(priority: .utility) { store.retire(dir, face: true) }
                }
                try next.save(store)
            } catch {
                if self.cacheDir == dir && receipt.stage != nil { self.recovery = receipt }
                appState?.showToast(error.localizedDescription, severity: .warning)
                if self.cacheDir != output { return }
            }
            if let error = next.error {
                appState?.showToast(error, severity: .warning)
                return
            }
            if receipt.stage != nil && next.interrupted {
                appState?.showToast(AIRecoveryText.t("retained"), severity: .warning)
                return
            }
            let stillCurrent: Bool = self.lock.withLock {
                guard self.cacheDir == output && self.cacheGeneration == capturedGen else { return false }
                self.meta = res.meta
                self.faceVecIndex = res.vecIndex
                self.embsMatrix = res.matrix
                return true
            }
            guard stillCurrent else { return }

            self.isRustFaceVecIndexActive = (res.vecIndex != nil)
            self.isScanning = false
            self.scanProgress = res.cancelled
                ? (self.totalCandidates > 0 ? Double(self.scannedCount) / Double(self.totalCandidates) : 0.0)
                : 1.0
            self.publishMeta(res.meta, appState: appState)
            self.schedulePortraitCropMigrationIfNeeded(appState: appState)
            let privacySuffix = res.skippedPrivacyCount > 0
                ? "（已按隐私规则跳过 \(res.skippedPrivacyCount) 项）"
                : ""
            if partial {
                let failed = receipt.targets?.count(where: { res.failures[$0] != nil }) ?? res.failures.count
                appState?.showToast(receipt.progressMessage(completed: self.scannedCount, total: self.totalCandidates,
                                                            failed: failed, paused: res.cancelled),
                                    severity: failed > 0 ? .warning : .info)
            } else if res.cancelled {
                appState?.showToast("已暂停人物扫描（已保存 \(res.meta.items.count) 项进度与 \(res.meta.people.count) 位人物，下次自动续扫）\(privacySuffix)")
            } else if !res.failures.isEmpty {
                appState?.showToast(TroveL10n.f("semantic.scope.failureCount", fallback: "上次未完成 %d 项", res.failures.count), severity: .warning)
            } else if res.meta.faces.isEmpty, let err = res.embedError {
                appState?.showToast("人脸识别模型推理失败：\(err)\(privacySuffix)")
            } else if res.meta.items.isEmpty && res.skippedPrivacyCount > 0 {
                appState?.showToast("已按隐私规则跳过全部 \(res.skippedPrivacyCount) 项素材，未执行人脸扫描")
            } else {
                appState?.showToast(
                    String(
                        format: "人脸聚类完成：%d 张人脸 · %d 位人物 (%.1fs)%@",
                        res.meta.faces.count,
                        res.meta.people.count,
                        res.elapsed,
                        privacySuffix
                    )
                )
            }
        }
    }

    func dismissRecovery() {
        guard let cacheDir, !isScanning else { return }
        AIIndexStore(cacheDir).discard(recovery)
        recovery = nil
    }

    func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
    }
}
