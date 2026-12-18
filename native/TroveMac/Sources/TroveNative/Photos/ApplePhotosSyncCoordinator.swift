import Foundation

struct ApplePhotosSyncOutcome: Sendable {
    let ok: Bool
    let didChange: Bool
    let wasIncremental: Bool
    let totalAssets: Int
    let localCount: Int
    let cloudOnlyCount: Int
    let adjustedCount: Int
    let albumCount: Int
    let evictedItemIds: Set<String>
    let adjustedItemIds: Set<String>
    let itemSizesById: [String: Int64]
    let insertedOrUpdatedItemIds: [String]
    let removedItemIds: [String]
    let elapsedMs: Double
    let errorMessage: String?
}

/// Coordinates incremental (`PHPersistentChangeToken`) and full chunked, non-blocking Apple Photos
/// metadata sync into Trove's out-of-library SQLite catalog via zero-slot `workflowMutate` FFI calls.
@MainActor
final class ApplePhotosSyncCoordinator: ObservableObject {
    @Published var isSyncing: Bool = false
    @Published var phaseLabel: String = ""
    @Published var processedCount: Int = 0
    @Published var totalCount: Int = 0
    @Published var lastSyncDate: Date? = nil
    @Published var lastSummary: ApplePhotosLibrarySnapshotSummary? = nil
    @Published var lastError: String? = nil

    private var activeTask: Task<ApplePhotosSyncOutcome, Never>?
    private var activeTaskIsFull: Bool = false
    private var activeSyncGeneration: UInt64 = 0
    private var changeListenerToken: UUID?

    private static let incrementalProgressThreshold = 50

    deinit {
        if let token = changeListenerToken {
            ApplePhotosBridge.shared.removeLibraryChangeListener(token)
        }
    }

    func startObservingChanges(onLibraryChanged: @escaping @MainActor () -> Void) {
        stopObservingChanges()
        changeListenerToken = ApplePhotosBridge.shared.addLibraryChangeListener {
            Task { @MainActor in
                onLibraryChanged()
            }
        }
    }

    func stopObservingChanges() {
        if let token = changeListenerToken {
            ApplePhotosBridge.shared.removeLibraryChangeListener(token)
            changeListenerToken = nil
        }
    }

    private var schedulerTaskId: String {
        "apple_photos.sync.\(ObjectIdentifier(self).hashValue)"
    }

    func cancelActiveSync() {
        activeSyncGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil
        activeTaskIsFull = false
        isSyncing = false
        phaseLabel = ""
        TroveBackgroundScheduler.shared.finishTask(id: schedulerTaskId)
    }

    private static func makeCancelledOutcome(elapsedMs: Double, wasIncremental: Bool) -> ApplePhotosSyncOutcome {
        ApplePhotosSyncOutcome(
            ok: false, didChange: false, wasIncremental: wasIncremental,
            totalAssets: 0, localCount: 0, cloudOnlyCount: 0,
            adjustedCount: 0, albumCount: 0, evictedItemIds: [],
            adjustedItemIds: [], itemSizesById: [:],
            insertedOrUpdatedItemIds: [], removedItemIds: [],
            elapsedMs: elapsedMs,
            errorMessage: "已取消同步"
        )
    }

    private static func makeErrorOutcome(
        elapsedMs: Double,
        wasIncremental: Bool,
        totalAssets: Int = 0,
        albumCount: Int = 0,
        message: String
    ) -> ApplePhotosSyncOutcome {
        ApplePhotosSyncOutcome(
            ok: false, didChange: false, wasIncremental: wasIncremental,
            totalAssets: totalAssets, localCount: 0, cloudOnlyCount: 0,
            adjustedCount: 0, albumCount: albumCount, evictedItemIds: [],
            adjustedItemIds: [], itemSizesById: [:],
            insertedOrUpdatedItemIds: [], removedItemIds: [],
            elapsedMs: elapsedMs,
            errorMessage: message
        )
    }

    private static func albumToJSONDict(_ a: ApplePhotosScannedAlbum, memberAssetIds: [String]? = nil) -> [String: Any] {
        var d: [String: Any] = [
            "id": a.id,
            "name": a.name,
            "fsRelDir": a.fsRelDir,
            "icon": a.icon,
            "sortOrder": a.sortOrder,
        ]
        if let pid = a.parentId { d["parentId"] = pid }
        if let memberAssetIds { d["memberAssetIds"] = memberAssetIds }
        return d
    }

    private func beginForegroundProgress(
        taskId: String,
        displayName: String,
        initialPhase: String,
        total: Int = 0
    ) {
        isSyncing = true
        processedCount = 0
        totalCount = total
        phaseLabel = initialPhase
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .applePhotosSync,
            title: TroveL10n.t("task.apple_photos_sync", fallback: "同步 Apple 照片索引"),
            detail: displayName,
            total: total,
            canCancel: true
        ) { [weak self] in
            self?.cancelActiveSync()
        }
    }

    /// Execute an incremental (`forceFull == false`) or full (`forceFull == true`) metadata-only sync
    /// from PhotoKit into `lib` (zero media copy, zero downloads).
    ///
    /// When `forceFull == false`:
    /// - Reads the persisted `changeTokenBase64` from `apple_photos_state` and probes PhotoKit.
    /// - If unchanged: returns immediately (<20ms) with `didChange == false` and zero progress bar.
    /// - If changed: upserts only affected assets/albums/removals; shows progress only when delta >= 50.
    /// - If token is missing or expired: transparently falls back to a full sync with progress bar.
    func syncCatalog(
        lib: TroveLibraryHandle,
        writeQueue: DispatchQueue,
        displayName: String = "Apple 照片",
        forceFull: Bool = false
    ) async -> ApplePhotosSyncOutcome {
        if let existing = activeTask {
            if forceFull && !activeTaskIsFull {
                cancelActiveSync()
            } else {
                return await existing.value
            }
        }

        activeSyncGeneration &+= 1
        let myGen = activeSyncGeneration
        lastError = nil
        let taskId = schedulerTaskId
        let coordinator = self
        activeTaskIsFull = forceFull

        if forceFull {
            beginForegroundProgress(
                taskId: taskId,
                displayName: displayName,
                initialPhase: TroveL10n.t("apple_photos.sync.scanning", fallback: "正在读取 Apple 照片元数据（零网络下载）…")
            )
        }

        let task = Task<ApplePhotosSyncOutcome, Never> { [weak coordinator] in
            let t0 = CFAbsoluteTimeGetCurrent()
            var progressVisible = forceFull

            // Fast incremental path when `forceFull == false`.
            if !forceFull {
                let storedInfo: (tokenBase64: String?, existingFolderIds: Set<String>) = await Task.detached(priority: .utility) {
                    let state = lib.workflowGet(section: "apple_photos_state")
                    let data = state?["data"] as? [String: Any]
                    let syncState = data?["syncState"] as? [String: Any]
                    let tok = (syncState?["changeTokenBase64"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let validTok = (tok?.isEmpty == false) ? tok : nil

                    var fids = Set<String>()
                    if let summary = lib.summaryDict(),
                       let folders = summary["folders"] as? [[String: Any]]
                    {
                        for f in folders {
                            if let id = f["id"] as? String, !id.isEmpty {
                                fids.insert(id)
                            }
                        }
                    }
                    return (validTok, fids)
                }.value

                guard !Task.isCancelled else {
                    return Self.makeCancelledOutcome(elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0, wasIncremental: true)
                }

                let probe: ApplePhotosPersistentChangeProbe = await Task.detached(priority: .utility) {
                    ApplePhotosBridge.shared.probePersistentChanges(sinceTokenBase64: storedInfo.tokenBase64)
                }.value

                guard !Task.isCancelled else {
                    return Self.makeCancelledOutcome(elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0, wasIncremental: true)
                }

                switch probe {
                case .unchanged(let latestTokenBase64):
                    if let saved = storedInfo.tokenBase64, latestTokenBase64 != saved {
                        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
                        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                            writeQueue.async {
                                _ = lib.workflowMutate(
                                    op: "apple_photos.reconcile_removals",
                                    payload: [
                                        "recomputeStats": true,
                                        "syncState": [
                                            "lastSyncMs": nowMs,
                                            "changeTokenBase64": latestTokenBase64,
                                        ],
                                    ]
                                )
                                cont.resume()
                            }
                        }
                    }
                    return ApplePhotosSyncOutcome(
                        ok: true, didChange: false, wasIncremental: true,
                        totalAssets: 0, localCount: 0, cloudOnlyCount: 0,
                        adjustedCount: 0, albumCount: 0, evictedItemIds: [],
                        adjustedItemIds: [], itemSizesById: [:],
                        insertedOrUpdatedItemIds: [], removedItemIds: [],
                        elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                        errorMessage: nil
                    )

                case .delta(let delta):
                    let deltaCount = delta.insertedOrUpdatedAssetLocalIds.count + delta.deletedAssetLocalIds.count
                    if deltaCount >= Self.incrementalProgressThreshold {
                        progressVisible = true
                        await MainActor.run { [weak coordinator] in
                            guard let coordinator, coordinator.activeSyncGeneration == myGen else { return }
                            coordinator.beginForegroundProgress(
                                taskId: taskId,
                                displayName: displayName,
                                initialPhase: TroveL10n.t("apple_photos.sync.scanning", fallback: "正在读取 Apple 照片元数据（零网络下载）…"),
                                total: max(1, deltaCount)
                            )
                        }
                    }

                    // 1. If albums changed, scan album hierarchy first and upsert folders so new IDs exist.
                    var albumSnap: ApplePhotosAlbumsSnapshot? = nil
                    if delta.albumsChanged {
                        albumSnap = await Task.detached(priority: .userInitiated) {
                            ApplePhotosBridge.shared.scanAlbumsSnapshot()
                        }.value
                        guard !Task.isCancelled else {
                            return Self.makeCancelledOutcome(elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0, wasIncremental: true)
                        }
                        if let albumSnap {
                            let treeDicts = albumSnap.albums.map { Self.albumToJSONDict($0) }
                            let ok: Bool = await withCheckedContinuation { cont in
                                writeQueue.async {
                                    let res = lib.workflowMutate(
                                        op: "apple_photos.sync_albums",
                                        payload: [
                                            "albums": treeDicts,
                                            "pruneMissing": true,
                                        ]
                                    )
                                    cont.resume(returning: (res?["status"] as? String) == "success")
                                }
                            }
                            if !ok {
                                return Self.makeErrorOutcome(
                                    elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                                    wasIncremental: true,
                                    message: TroveL10n.t("apple_photos.err.write_catalog", fallback: "写入 Apple 照片索引目录失败")
                                )
                            }
                        }
                    }

                    // 2. Scan ONLY inserted/updated PHAssets.
                    var scannedAssets: [ApplePhotosScannedAsset] = []
                    var missingOrHiddenLocalIds = Set<String>()
                    if !delta.insertedOrUpdatedAssetLocalIds.isEmpty {
                        let candidateIds = delta.insertedOrUpdatedAssetLocalIds
                        let precomputedMap = albumSnap?.assetToAlbums
                        let showProg = progressVisible
                        let scanRes = await Task.detached(priority: .userInitiated) {
                            ApplePhotosBridge.shared.scanIncrementalAssets(
                                localIds: candidateIds,
                                precomputedAssetToAlbums: precomputedMap
                            ) { done, total in
                                guard showProg else { return }
                                Task { @MainActor [weak coordinator] in
                                    guard let coordinator, coordinator.activeSyncGeneration == myGen else { return }
                                    coordinator.processedCount = done
                                    coordinator.totalCount = total
                                    TroveBackgroundScheduler.shared.updateTask(
                                        id: taskId,
                                        detail: "\(done) / \(max(1, total))",
                                        processed: done,
                                        total: total,
                                        progress: total > 0 ? min(0.45, Double(done) / Double(total) * 0.45) : nil
                                    )
                                }
                            }
                        }.value
                        scannedAssets = scanRes.assets
                        missingOrHiddenLocalIds = scanRes.missingOrHiddenLocalIds
                    }

                    guard !Task.isCancelled else {
                        return Self.makeCancelledOutcome(elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0, wasIncremental: true)
                    }

                    // If a newly inserted/updated asset belongs to a smart album folder not yet in SQLite,
                    // sync the album tree before `sync_batch` so the FK insert succeeds.
                    if albumSnap == nil && !scannedAssets.isEmpty {
                        let needsAlbumTree = scannedAssets.contains { asset in
                            asset.albumIds.contains { !storedInfo.existingFolderIds.contains($0) }
                        }
                        if needsAlbumTree {
                            let freshAlbumSnap: ApplePhotosAlbumsSnapshot? = await Task.detached(priority: .userInitiated) {
                                ApplePhotosBridge.shared.scanAlbumsSnapshot()
                            }.value
                            if let freshAlbumSnap {
                                let treeDicts = freshAlbumSnap.albums.map { Self.albumToJSONDict($0) }
                                _ = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                                    writeQueue.async {
                                        let res = lib.workflowMutate(
                                            op: "apple_photos.sync_albums",
                                            payload: [
                                                "albums": treeDicts,
                                                "pruneMissing": true,
                                            ]
                                        )
                                        cont.resume(returning: (res?["status"] as? String) == "success")
                                    }
                                }
                            }
                        }
                    }

                    // 3. Upsert delta assets in 1,500-item chunks.
                    let chunkSize = 1500
                    let totalDelta = scannedAssets.count
                    var offset = 0
                    while offset < totalDelta {
                        guard !Task.isCancelled else {
                            return Self.makeCancelledOutcome(elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0, wasIncremental: true)
                        }
                        let end = min(totalDelta, offset + chunkSize)
                        let itemPayloads = scannedAssets[offset..<end].map { $0.toJSONDict() }

                        if progressVisible {
                            await MainActor.run { [weak coordinator] in
                                guard let coordinator, coordinator.activeSyncGeneration == myGen else { return }
                                let label = String(
                                    format: TroveL10n.t("apple_photos.sync.writing_batch", fallback: "正在写入索引 %d / %d…"),
                                    end,
                                    totalDelta
                                )
                                coordinator.processedCount = offset
                                coordinator.phaseLabel = label
                                TroveBackgroundScheduler.shared.updateTask(
                                    id: taskId,
                                    detail: label,
                                    processed: end,
                                    total: totalDelta,
                                    progress: totalDelta > 0 ? (0.45 + 0.55 * (Double(end) / Double(totalDelta))) : nil
                                )
                            }
                        }

                        let batchOK: Bool = await withCheckedContinuation { cont in
                            writeQueue.async {
                                let res = lib.workflowMutate(
                                    op: "apple_photos.sync_batch",
                                    payload: ["items": itemPayloads]
                                )
                                cont.resume(returning: (res?["status"] as? String) == "success")
                            }
                        }
                        if !batchOK {
                            return Self.makeErrorOutcome(
                                elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                                wasIncremental: true,
                                totalAssets: offset,
                                message: TroveL10n.t("apple_photos.err.write_batch", fallback: "写入照片索引批次失败")
                            )
                        }
                        offset = end
                    }

                    // 4. Sync exact album memberships (`memberAssetIds`) for changed albums so photos
                    //    added to or removed from an album stay 100% accurate even when unmodified.
                    if let albumSnap, !delta.changedAlbumCollectionLocalIds.isEmpty {
                        let changedFolderIds = Set(delta.changedAlbumCollectionLocalIds.map {
                            ApplePhotosURI.deterministicAlbumFolderId(forKey: "album:\($0)")
                        })
                        let memberAlbumDicts: [[String: Any]] = albumSnap.albums.compactMap { alb in
                            guard changedFolderIds.contains(alb.id) else { return nil }
                            let memberLocalIds = albumSnap.albumToAssetLocalIds[alb.id] ?? []
                            let memberAssetIds = memberLocalIds.map(ApplePhotosURI.deterministicAssetId(forLocalIdentifier:))
                            return Self.albumToJSONDict(alb, memberAssetIds: memberAssetIds)
                        }
                        if !memberAlbumDicts.isEmpty {
                            _ = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                                writeQueue.async {
                                    let res = lib.workflowMutate(
                                        op: "apple_photos.sync_albums",
                                        payload: [
                                            "albums": memberAlbumDicts,
                                            "pruneMissing": false,
                                        ]
                                    )
                                    cont.resume(returning: (res?["status"] as? String) == "success")
                                }
                            }
                        }
                    }

                    // 5. Mark removed/hidden assets missing, advance token, and recompute stats in SQLite.
                    let removedLocalIds = delta.deletedAssetLocalIds.union(missingOrHiddenLocalIds)
                    let removedAssetIds = removedLocalIds.map(ApplePhotosURI.deterministicAssetId(forLocalIdentifier:))
                    let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
                    var reconcilePayload: [String: Any] = [
                        "recomputeStats": true,
                        "syncState": [
                            "lastSyncMs": nowMs,
                            "changeTokenBase64": delta.latestTokenBase64,
                        ],
                    ]
                    if !removedAssetIds.isEmpty {
                        reconcilePayload["removedAssetIds"] = removedAssetIds
                    }

                    let reconcileRes: [String: Any]? = await withCheckedContinuation { cont in
                        writeQueue.async {
                            let res = lib.workflowMutate(
                                op: "apple_photos.reconcile_removals",
                                payload: reconcilePayload
                            )
                            cont.resume(returning: res)
                        }
                    }
                    guard (reconcileRes?["status"] as? String) == "success" else {
                        return Self.makeErrorOutcome(
                            elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                            wasIncremental: true,
                            message: TroveL10n.t("apple_photos.err.write_catalog", fallback: "写入 Apple 照片索引目录失败")
                        )
                    }
                    let resData = reconcileRes?["data"] as? [String: Any]
                    let updatedState = resData?["syncState"] as? [String: Any]
                    let totalCount = (updatedState?["totalCount"] as? NSNumber)?.intValue ?? 0
                    let localCount = (updatedState?["localCount"] as? NSNumber)?.intValue ?? 0
                    let cloudOnlyCount = (updatedState?["cloudOnlyCount"] as? NSNumber)?.intValue ?? 0
                    let adjustedCount = (updatedState?["adjustedCount"] as? NSNumber)?.intValue ?? 0
                    let albumCount = (updatedState?["albumCount"] as? NSNumber)?.intValue ?? 0

                    return ApplePhotosSyncOutcome(
                        ok: true, didChange: true, wasIncremental: true,
                        totalAssets: totalCount,
                        localCount: localCount,
                        cloudOnlyCount: cloudOnlyCount,
                        adjustedCount: adjustedCount,
                        albumCount: albumCount,
                        evictedItemIds: [],
                        adjustedItemIds: [],
                        itemSizesById: [:],
                        insertedOrUpdatedItemIds: scannedAssets.map(\.id),
                        removedItemIds: removedAssetIds,
                        elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                        errorMessage: nil
                    )

                case .needsFullSync:
                    // Token missing or expired -> seamlessly fall through to full sync with progress bar.
                    if !progressVisible {
                        progressVisible = true
                        await MainActor.run { [weak coordinator] in
                            guard let coordinator, coordinator.activeSyncGeneration == myGen else { return }
                            coordinator.activeTaskIsFull = true
                            coordinator.beginForegroundProgress(
                                taskId: taskId,
                                displayName: displayName,
                                initialPhase: TroveL10n.t("apple_photos.sync.scanning", fallback: "正在读取 Apple 照片元数据（零网络下载）…")
                            )
                        }
                    }
                }
            }

            // Full metadata-only sync path (first mount, missing/expired token, or manual "立即同步").
            // Snapshot pre-sync item IDs so manual full re-sync / expired-token fallback can still
            // identify newly imported photos for O(Δ) incremental AI indexing without re-queueing the whole library.
            let preSyncItemIds: Set<String> = await Task.detached(priority: .utility) {
                Set(lib.allItemIds())
            }.value

            // 1. Scan PhotoKit metadata off the main thread (strictly local DB, zero network I/O)
            let snapshot: ApplePhotosScanSnapshot? = await Task.detached(priority: .userInitiated) {
                ApplePhotosBridge.shared.scanLibrarySnapshot { done, total in
                    Task { @MainActor [weak coordinator] in
                        guard let coordinator, coordinator.activeSyncGeneration == myGen else { return }
                        coordinator.processedCount = done
                        coordinator.totalCount = total
                        TroveBackgroundScheduler.shared.updateTask(
                            id: taskId,
                            detail: "\(done) / \(max(1, total))",
                            processed: done,
                            total: total,
                            progress: total > 0 ? min(0.45, Double(done) / Double(total) * 0.45) : nil
                        )
                    }
                }
            }.value

            guard !Task.isCancelled else {
                return Self.makeCancelledOutcome(elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0, wasIncremental: false)
            }

            guard let snapshot else {
                return Self.makeErrorOutcome(
                    elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                    wasIncremental: false,
                    message: TroveL10n.t("apple_photos.err.unauthorized", fallback: "尚未获得系统「照片」访问权限")
                )
            }

            await MainActor.run { [weak coordinator] in
                guard let coordinator, coordinator.activeSyncGeneration == myGen else { return }
                coordinator.totalCount = snapshot.assets.count
                coordinator.processedCount = 0
                coordinator.phaseLabel = TroveL10n.t("apple_photos.sync.writing_albums", fallback: "正在同步相簿结构…")
            }

            // 2. Configure provider + sync album tree on writeQueue
            let albumDicts: [[String: Any]] = snapshot.albums.map { Self.albumToJSONDict($0) }

            let configAndAlbumsOK: Bool = await withCheckedContinuation { cont in
                writeQueue.async {
                    let cRes = lib.workflowMutate(
                        op: "apple_photos.configure",
                        payload: [
                            "name": displayName,
                            "versionPolicy": ApplePhotosVersionMode.edited.rawValue,
                            "readOnlySource": true,
                        ]
                    )
                    guard (cRes?["status"] as? String) == "success" else {
                        cont.resume(returning: false)
                        return
                    }
                    let aRes = lib.workflowMutate(
                        op: "apple_photos.sync_albums",
                        payload: [
                            "albums": albumDicts,
                            "pruneMissing": true,
                        ]
                    )
                    cont.resume(returning: (aRes?["status"] as? String) == "success")
                }
            }

            guard configAndAlbumsOK else {
                return Self.makeErrorOutcome(
                    elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                    wasIncremental: false,
                    message: TroveL10n.t("apple_photos.err.write_catalog", fallback: "写入 Apple 照片索引目录失败")
                )
            }

            // 3. Upsert assets in smooth 1,500-item chunks so UI stays 120Hz responsive
            let chunkSize = 1500
            let total = snapshot.assets.count
            var offset = 0
            while offset < total {
                guard !Task.isCancelled else { break }
                let end = min(total, offset + chunkSize)
                let slice = snapshot.assets[offset..<end]
                let itemPayloads = slice.map { $0.toJSONDict() }

                await MainActor.run { [weak coordinator] in
                    guard let coordinator, coordinator.activeSyncGeneration == myGen else { return }
                    let label = String(
                        format: TroveL10n.t("apple_photos.sync.writing_batch", fallback: "正在写入索引 %d / %d…"),
                        end,
                        total
                    )
                    coordinator.processedCount = offset
                    coordinator.phaseLabel = label
                    TroveBackgroundScheduler.shared.updateTask(
                        id: taskId,
                        detail: label,
                        processed: end,
                        total: total,
                        progress: total > 0 ? (0.45 + 0.55 * (Double(end) / Double(total))) : nil
                    )
                }

                let batchOK: Bool = await withCheckedContinuation { cont in
                    writeQueue.async {
                        let res = lib.workflowMutate(
                            op: "apple_photos.sync_batch",
                            payload: ["items": itemPayloads]
                        )
                        cont.resume(returning: (res?["status"] as? String) == "success")
                    }
                }
                if !batchOK {
                    return Self.makeErrorOutcome(
                        elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                        wasIncremental: false,
                        totalAssets: offset,
                        albumCount: snapshot.summary.albumCount,
                        message: TroveL10n.t("apple_photos.err.write_batch", fallback: "写入照片索引批次失败")
                    )
                }
                offset = end
            }

            guard !Task.isCancelled else {
                return Self.makeCancelledOutcome(elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0, wasIncremental: false)
            }

            // 4. Reconcile removals & persist sync stats + pre-scan persistent change token
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
            let activeIds = snapshot.assets.map(\.id)
            var syncStateDict: [String: Any] = [
                "lastSyncMs": nowMs,
                "totalCount": snapshot.summary.totalAssets,
                "photoCount": snapshot.summary.photoCount,
                "videoCount": snapshot.summary.videoCount,
                "livePhotoCount": snapshot.summary.livePhotoCount,
                "localCount": snapshot.summary.localCount,
                "cloudOnlyCount": snapshot.summary.cloudOnlyCount,
                "adjustedCount": snapshot.summary.adjustedCount,
                "albumCount": snapshot.summary.albumCount,
                "localBytes": snapshot.summary.localBytes,
                "cloudOnlyBytes": snapshot.summary.cloudOnlyBytes,
            ]
            if let tok = snapshot.changeTokenBase64, !tok.isEmpty {
                syncStateDict["changeTokenBase64"] = tok
            }

            let fullReconcileOK: Bool = await withCheckedContinuation { cont in
                writeQueue.async {
                    let res = lib.workflowMutate(
                        op: "apple_photos.reconcile_removals",
                        payload: [
                            "activeAssetIds": activeIds,
                            "syncState": syncStateDict,
                        ]
                    )
                    cont.resume(returning: (res?["status"] as? String) == "success")
                }
            }
            guard fullReconcileOK else {
                return Self.makeErrorOutcome(
                    elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                    wasIncremental: false,
                    totalAssets: snapshot.summary.totalAssets,
                    albumCount: snapshot.summary.albumCount,
                    message: TroveL10n.t("apple_photos.err.write_catalog", fallback: "写入 Apple 照片索引目录失败")
                )
            }

            var evictedSet = Set<String>()
            var adjustedSet = Set<String>()
            var sizesById: [String: Int64] = [:]
            sizesById.reserveCapacity(snapshot.assets.count)
            for item in snapshot.assets {
                if item.isCloudOnly { evictedSet.insert(item.id) }
                if item.hasAdjustments { adjustedSet.insert(item.id) }
                if item.sizeBytes > 0 { sizesById[item.id] = item.sizeBytes }
            }

            let activeIdSet = Set(activeIds)
            let newlyAddedIds: [String] = preSyncItemIds.isEmpty
                ? []
                : activeIds.filter { !preSyncItemIds.contains($0) }
            let removedFromFullSync: [String] = preSyncItemIds.isEmpty
                ? []
                : Array(preSyncItemIds.subtracting(activeIdSet))

            return ApplePhotosSyncOutcome(
                ok: true, didChange: true, wasIncremental: false,
                totalAssets: snapshot.summary.totalAssets,
                localCount: snapshot.summary.localCount,
                cloudOnlyCount: snapshot.summary.cloudOnlyCount,
                adjustedCount: snapshot.summary.adjustedCount,
                albumCount: snapshot.summary.albumCount,
                evictedItemIds: evictedSet,
                adjustedItemIds: adjustedSet,
                itemSizesById: sizesById,
                insertedOrUpdatedItemIds: newlyAddedIds.count <= 2_000 ? newlyAddedIds : [],
                removedItemIds: removedFromFullSync,
                elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                errorMessage: nil
            )
        }

        activeTask = task
        let outcome = await task.value
        guard activeSyncGeneration == myGen else {
            return outcome
        }
        activeTask = nil
        activeTaskIsFull = false
        isSyncing = false
        phaseLabel = ""
        TroveBackgroundScheduler.shared.finishTask(id: taskId)
        if outcome.ok {
            if outcome.didChange {
                processedCount = outcome.totalAssets
                totalCount = outcome.totalAssets
                let prev = lastSummary
                var localBytesSum: Int64 = 0
                var cloudBytesSum: Int64 = 0
                for (iid, sz) in outcome.itemSizesById where sz > 0 {
                    if outcome.evictedItemIds.contains(iid) {
                        cloudBytesSum += sz
                    } else {
                        localBytesSum += sz
                    }
                }
                let effectiveLocalBytes = (localBytesSum > 0 || outcome.localCount == 0) ? localBytesSum : (prev?.localBytes ?? 0)
                let effectiveCloudBytes = (cloudBytesSum > 0 || outcome.cloudOnlyCount == 0) ? cloudBytesSum : (prev?.cloudOnlyBytes ?? 0)
                lastSummary = ApplePhotosLibrarySnapshotSummary(
                    totalAssets: outcome.totalAssets,
                    photoCount: prev?.photoCount ?? outcome.totalAssets,
                    videoCount: prev?.videoCount ?? 0,
                    livePhotoCount: prev?.livePhotoCount ?? 0,
                    localCount: outcome.localCount,
                    cloudOnlyCount: outcome.cloudOnlyCount,
                    adjustedCount: outcome.adjustedCount,
                    albumCount: outcome.albumCount,
                    localBytes: effectiveLocalBytes,
                    cloudOnlyBytes: effectiveCloudBytes
                )
            }
            lastSyncDate = Date()
            lastError = nil
        } else {
            lastError = outcome.errorMessage
        }
        return outcome
    }
}
