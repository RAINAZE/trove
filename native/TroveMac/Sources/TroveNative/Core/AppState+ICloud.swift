import AppKit
import Foundation
import UniformTypeIdentifiers

extension AppState {
    // MARK: - iCloud Drive Sync, Hydration, Eviction, Soft Lease, Migration & Unified Conflicts

    func updateCloudSyncPolicy(_ mutate: (inout ICloudSyncPolicy) -> Void) {
        var next = cloudSyncPolicy
        mutate(&next)
        guard next != cloudSyncPolicy else { return }
        cloudSyncPolicy = next
        next.save()
        mediaPipeline?.syncLightweightPreviews = (supportsCloudLightweightPreviews && next.syncLightweightPreviews)
        if next.autoSyncSafeOnICloud && libraryKind == .troveManaged && cloudCapabilities.contains(.autoSyncSafe) && !syncSafeMode && isWritable {
            setSyncSafeMode(true)
        }
        appendCloudSyncLog(TroveL10n.t("libio.s2.log.policy_updated", fallback: "已更新 iCloud 同步策略"), level: "info", category: "policy")
    }

    func appendCloudSyncLog(_ message: String, level: String = "info", category: String = "sync") {
        let entry = CloudSyncLogEntry(level: level, category: category, message: message)
        cloudSyncLogs.append(entry)
        if cloudSyncLogs.count > 200 {
            cloudSyncLogs.removeFirst(cloudSyncLogs.count - 200)
        }
        let diagLevel: TroveDiagnostics.Level = (level == "error") ? .error : ((level == "warn") ? .warning : .info)
        TroveDiagnostics.shared.log("[iCloud/\(category)] \(message)", level: diagLevel, category: .library)
    }

    func setCloudFilterMode(_ mode: CloudFilterMode) {
        guard cloudFilterMode != mode else { return }
        cloudFilterMode = mode
        runQueryAndLayout()
    }

    func cloudResidency(forItemId itemId: String) -> CloudItemResidency {
        if let progress = cloudHydration.progressByItemId[itemId] {
            return .downloading(progress: progress)
        }
        if let cached = cloudItemResidencyById[itemId] {
            if case .cloudOnly(let bytes) = cached, bytes <= 0,
               let lib = libHandle, let idx = itemIndex(forItemId: itemId),
               let realBytes = lib.itemBrief(itemIdx: idx)?.size, realBytes > 0
            {
                return .cloudOnly(bytes: Int64(realBytes))
            }
            return cached
        }
        guard supportsCloudHydration, let lib = libHandle, let idx = itemIndex(forItemId: itemId) else {
            return .localOnly
        }
        let path = lib.originalPath(itemIdx: idx) ?? lib.thumbPath(itemIdx: idx) ?? ""
        if path.isEmpty { return .localOnly }
        if cloudProvider.isDataless(path: path) {
            let bytes = Int64(lib.itemBrief(itemIdx: idx)?.size ?? 0)
            return .cloudOnly(bytes: bytes)
        }
        return .downloadedSynced
    }

    func cloudResidency(forItemIdx idx: UInt32) -> CloudItemResidency {
        guard let lib = libHandle, let iid = lib.itemId(itemIdx: idx), !iid.isEmpty else {
            return .localOnly
        }
        return cloudResidency(forItemId: iid)
    }

    func refreshDiscoveredICloudLibraries() {
        let provider = cloudProvider
        Task.detached(priority: .utility) {
            let found = provider.discoverCloudLibraries()
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.discoveredICloudLibraries != found {
                    self.discoveredICloudLibraries = found
                }
            }
        }
    }

    func refreshCloudStatus(silent: Bool = false) {
        cloudStatusRefreshTask?.cancel()
        guard let lib = libHandle, !libraryPath.isEmpty else {
            if cloudSyncState != .local { cloudSyncState = .local }
            if cloudStorageSummary != .empty { cloudStorageSummary = .empty }
            if !cloudConflictVersions.isEmpty { cloudConflictVersions = [] }
            if cloudOnlyCount != 0 { cloudOnlyCount = 0 }
            return
        }

        if isApplePhotosLibrary {
            refreshApplePhotosResidencyFromStore()
            return
        }

        let pathSnap = libraryPath
        let kindSnap = libraryKind
        let provider = cloudProvider
        let leaseMgr = cloudSoftLease
        let isPaused = isCloudSyncPaused
        let activeDownloadsCount = cloudHydration.activeItemIds.count

        cloudStatusRefreshTask = Task.detached(priority: .utility) {
            let libURL = URL(fileURLWithPath: pathSnap, isDirectory: true).standardizedFileURL
            let accountAvailable = provider.isAccountAvailable
            let detected = provider.detectProvider(for: libURL)
            let isFP = detected.kind.isFileProvider
            let caps = detected.capabilities
            let statusSnap = lib.syncStatus()
            let datalessStats = (isFP || statusSnap?.isCloudPath == true) ? lib.syncDatalessStats() : nil

            let catalogURL = libURL.appendingPathComponent("catalog.sqlite")
            var conflictVersions: [CloudVersionDescriptor] = []
            if kindSnap == .troveManaged && caps.contains(.nsFileVersionConflicts) {
                if FileManager.default.fileExists(atPath: catalogURL.path) {
                    conflictVersions.append(contentsOf: provider.unresolvedConflictVersions(at: catalogURL))
                }
                conflictVersions.append(contentsOf: provider.unresolvedConflictVersions(at: libURL))
            }

            let peerLease: CloudSoftLeaseInfo? = (kindSnap == .troveManaged && caps.contains(.softLease))
                ? leaseMgr.checkPeerLease(libraryURL: libURL)
                : nil

            let previewBytes: Int64 = (kindSnap == .troveManaged)
                ? ICloudPlatformService.lightweightPreviewsDiskBytes(libraryPath: pathSnap)
                : 0
            let conflictVersionsSnap = conflictVersions

            await MainActor.run { [weak self] in
                guard let self, self.libHandle === lib, self.libraryPath == pathSnap else { return }

                var nextSummary = self.summary
                let effectiveCloudPath = isFP || (statusSnap?.isCloudPath ?? false)
                nextSummary.isCloudSyncedPath = effectiveCloudPath
                if isFP {
                    nextSummary.cloudStorageKind = detected.kind
                    nextSummary.cloudCapabilities = caps
                    if detected.kind == .genericFileProvider,
                       let prov = statusSnap?.cloudProvider, !prov.isEmpty, prov.lowercased() != "local"
                    {
                        nextSummary.cloudProviderName = prov
                    } else {
                        nextSummary.cloudProviderName = detected.displayName
                    }
                    nextSummary.isICloudLibrary = (detected.kind == .iCloudDrive)
                } else {
                    if let prov = statusSnap?.cloudProvider, !prov.isEmpty, prov.lowercased() != "local" {
                        nextSummary.cloudProviderName = prov
                        if prov.lowercased().contains("icloud") {
                            nextSummary.cloudStorageKind = .iCloudDrive
                            nextSummary.cloudCapabilities = .iCloudDriveDefaults
                            nextSummary.isICloudLibrary = true
                        } else {
                            nextSummary.cloudStorageKind = .local
                            nextSummary.cloudCapabilities = []
                            nextSummary.isICloudLibrary = false
                        }
                    } else {
                        nextSummary.cloudStorageKind = .local
                        nextSummary.cloudCapabilities = []
                        nextSummary.isICloudLibrary = false
                        if !effectiveCloudPath {
                            nextSummary.cloudProviderName = "Local"
                        }
                    }
                }

                if let statusSnap {
                    nextSummary.syncSafeMode = statusSnap.syncSafeMode
                    nextSummary.hasSyncConflict = statusSnap.hasSyncConflict || !conflictVersionsSnap.isEmpty
                    nextSummary.syncConflictFiles = statusSnap.conflictFiles
                    if let host = statusSnap.lastWriterHost, !host.isEmpty {
                        nextSummary.lastWriterHostName = host
                    }
                    if let ts = statusSnap.lastWriterTsMs {
                        nextSummary.lastWriterTimestampMs = ts
                    }
                } else if !conflictVersionsSnap.isEmpty {
                    nextSummary.hasSyncConflict = true
                }

                // Update top-level CloudSyncState in one coalesced pass.
                let totalConflicts = nextSummary.syncConflictFiles.count + conflictVersionsSnap.count
                let isActiveCloudLib = nextSummary.isFileProviderCloudLibrary || nextSummary.isICloudLibrary
                let nextSyncState: CloudSyncState
                if nextSummary.hasSyncConflict || totalConflicts > 0 {
                    nextSyncState = .conflicted(max(1, totalConflicts))
                } else if let peerLease {
                    nextSyncState = .leaseContended(peerLease)
                } else if self.isHydratingLibraryIndex {
                    nextSyncState = self.cloudSyncState
                } else if isPaused {
                    nextSyncState = .offlineOrPaused(TroveL10n.t("libio.s2.sync.paused_reason", fallback: "已暂停自动云端同步刷新"))
                } else if nextSummary.cloudStorageKind == .iCloudDrive && !accountAvailable {
                    nextSyncState = .offlineOrPaused(TroveL10n.t("libio.s2.sync.not_signed_in", fallback: "当前未登录 iCloud 账号"))
                } else if !isActiveCloudLib {
                    nextSyncState = .local
                } else if self.cloudHydration.isHydrating {
                    nextSyncState = .transferring(activeDownloads: self.cloudHydration.activeItemIds.count, activeUploads: 0)
                } else {
                    nextSyncState = .idleSynced
                }

                if self.summary != nextSummary {
                    self.summary = nextSummary
                }
                if self.cloudConflictVersions != conflictVersionsSnap {
                    self.cloudConflictVersions = conflictVersionsSnap
                }
                if self.cloudSoftLeasePeer != peerLease {
                    self.cloudSoftLeasePeer = peerLease
                }

                // Update residency cache from fast Rust SF_DATALESS scan without triggering any download.
                let prevStorage = self.cloudStorageSummary
                let nextStorage: CloudStorageSummary
                let effectiveAccountAvailable = (nextSummary.cloudStorageKind == .iCloudDrive)
                    ? accountAvailable
                    : nextSummary.isFileProviderCloudLibrary
                if let stats = datalessStats {
                    let evictedSet = Set(stats.evictedItemIds)
                    var nextMap = self.cloudItemResidencyById
                    // Clear stale cloudOnly markers for items that have since been hydrated locally
                    for (iid, prev) in nextMap {
                        if case .cloudOnly = prev, !evictedSet.contains(iid), !self.cloudHydration.activeItemIds.contains(iid) {
                            nextMap[iid] = .downloadedSynced
                        }
                    }
                    for iid in stats.evictedItemIds where !self.cloudHydration.activeItemIds.contains(iid) {
                        if case .cloudOnly(let prevBytes) = nextMap[iid], prevBytes > 0 { continue }
                        let itemBytes: Int64 = self.itemIndex(forItemId: iid)
                            .flatMap { lib.itemBrief(itemIdx: $0)?.size }
                            .map { Int64($0) } ?? 0
                        nextMap[iid] = .cloudOnly(bytes: itemBytes)
                    }
                    if self.cloudItemResidencyById != nextMap {
                        self.cloudItemResidencyById = nextMap
                    }
                    if self.cloudOnlyCount != stats.evictedCount {
                        self.cloudOnlyCount = stats.evictedCount
                    }
                    let candidate = CloudStorageSummary(
                        isCloudLibrary: isActiveCloudLib,
                        cloudProviderName: nextSummary.cloudProviderName,
                        isAccountAvailable: effectiveAccountAvailable,
                        localItemCount: stats.localCount,
                        localBytes: stats.localBytes,
                        cloudOnlyItemCount: stats.evictedCount,
                        cloudOnlyBytes: stats.evictedBytes,
                        downloadingItemCount: self.cloudHydration.activeItemIds.count,
                        uploadingItemCount: 0,
                        conflictCount: totalConflicts,
                        lightweightPreviewBytes: previewBytes,
                        lastSyncedAt: silent ? prevStorage.lastSyncedAt : Date()
                    )
                    nextStorage = (silent && candidate == prevStorage) ? prevStorage : CloudStorageSummary(
                        isCloudLibrary: candidate.isCloudLibrary,
                        cloudProviderName: candidate.cloudProviderName,
                        isAccountAvailable: candidate.isAccountAvailable,
                        localItemCount: candidate.localItemCount,
                        localBytes: candidate.localBytes,
                        cloudOnlyItemCount: candidate.cloudOnlyItemCount,
                        cloudOnlyBytes: candidate.cloudOnlyBytes,
                        downloadingItemCount: candidate.downloadingItemCount,
                        uploadingItemCount: candidate.uploadingItemCount,
                        conflictCount: candidate.conflictCount,
                        lightweightPreviewBytes: candidate.lightweightPreviewBytes,
                        lastSyncedAt: Date()
                    )
                } else {
                    if self.cloudOnlyCount != 0 {
                        self.cloudOnlyCount = 0
                    }
                    let candidate = CloudStorageSummary(
                        isCloudLibrary: isActiveCloudLib,
                        cloudProviderName: nextSummary.cloudProviderName,
                        isAccountAvailable: effectiveAccountAvailable,
                        localItemCount: nextSummary.aliveCount,
                        localBytes: Int64(nextSummary.aliveBytes),
                        cloudOnlyItemCount: 0,
                        cloudOnlyBytes: 0,
                        downloadingItemCount: activeDownloadsCount,
                        uploadingItemCount: 0,
                        conflictCount: totalConflicts,
                        lightweightPreviewBytes: previewBytes,
                        lastSyncedAt: silent ? prevStorage.lastSyncedAt : (isActiveCloudLib ? Date() : nil)
                    )
                    nextStorage = (silent && candidate == prevStorage) ? prevStorage : CloudStorageSummary(
                        isCloudLibrary: candidate.isCloudLibrary,
                        cloudProviderName: candidate.cloudProviderName,
                        isAccountAvailable: candidate.isAccountAvailable,
                        localItemCount: candidate.localItemCount,
                        localBytes: candidate.localBytes,
                        cloudOnlyItemCount: candidate.cloudOnlyItemCount,
                        cloudOnlyBytes: candidate.cloudOnlyBytes,
                        downloadingItemCount: candidate.downloadingItemCount,
                        uploadingItemCount: candidate.uploadingItemCount,
                        conflictCount: candidate.conflictCount,
                        lightweightPreviewBytes: candidate.lightweightPreviewBytes,
                        lastSyncedAt: isActiveCloudLib ? Date() : nil
                    )
                }
                if self.cloudStorageSummary != nextStorage {
                    self.cloudStorageSummary = nextStorage
                }
                if self.cloudSyncState != nextSyncState {
                    self.cloudSyncState = nextSyncState
                }

                if !silent {
                    self.appendCloudSyncLog(
                        TroveL10n.f(
                            "libio.s2.log.status_refreshed",
                            fallback: "已刷新云同步状态（本地 %lld 项 · 仅云端 %lld 项 · 冲突 %lld）",
                            self.cloudStorageSummary.localItemCount,
                            self.cloudOnlyCount,
                            totalConflicts
                        ),
                        level: "info",
                        category: "status"
                    )
                }
            }
        }
    }

    func handleCloudStoreResumed(_ outcome: SyncStoreResumeResult?, reason: String) {
        guard let lib = libHandle else { return }
        if let outcome {
            if outcome.hasSyncConflict {
                hasSyncConflict = true
                syncConflictFiles = outcome.conflictFiles
                cloudSyncState = .conflicted(max(1, outcome.conflictFiles.count + cloudConflictVersions.count))
                appendCloudSyncLog(
                    TroveL10n.f("libio.s2.log.remote_conflict_detected", fallback: "远端同步完成后检测到冲突（%@）", reason),
                    level: "warn",
                    category: "conflict"
                )
                showToast(
                    TroveL10n.t("libio.s2.toast.icloud_conflict_ro", fallback: "检测到 iCloud 同步冲突，已进入只读保护"),
                    severity: .warning,
                    viewActionTitle: TroveL10n.t("libio.s2.action.resolve_conflict", fallback: "处理冲突")
                ) { [weak self] in
                    self?.activeBatchSheet = .syncConflict
                }
            } else if outcome.reloaded || outcome.inodeChanged || outcome.dataVersionChanged {
                cloudSyncState = .remoteReloading
                appendCloudSyncLog(
                    TroveL10n.f("libio.s2.log.remote_db_update", fallback: "已接收来自其他 Mac 的数据库更新（%@，条目 %lld）", reason, outcome.itemCount),
                    level: "info",
                    category: "presenter"
                )
                if libraryKind != .eagleLegacy {
                    extendedMeta.reloadFromSQLite()
                }
                faceEngine.syncPeopleMapToLibrary(lib)
                refreshSummary()
                mediaPipeline?.rebindItemIndices(lib: lib)
                runQueryAndLayout()
                loadPrimaryInspector()
                wallView?.requestRender()
                listView?.syncState()
                showToast(TroveL10n.t("libio.s2.toast.remote_update_synced", fallback: "已同步来自其他设备的更新"))
            }
        }
        refreshCloudStatus(silent: true)
    }

    func handleCloudExternalChange() {
        guard let lib = libHandle, !isCloudSyncPaused else { return }
        let wq = writeQueue
        Task.detached(priority: .userInitiated) {
            let outcome = await withCheckedContinuation { (cont: CheckedContinuation<SyncStoreResumeResult?, Never>) in
                wq.async {
                    cont.resume(returning: lib.syncReopenIfReplaced())
                }
            }
            await MainActor.run { [weak self] in
                guard let self, self.libHandle === lib else { return }
                self.handleCloudStoreResumed(outcome, reason: "presentedItemDidChange")
            }
        }
    }

    @discardableResult
    func hydrateItem(id: String) async -> Bool {
        guard let lib = libHandle, let idx = itemIndex(forItemId: id),
              let origPath = lib.originalPath(itemIdx: idx), !origPath.isEmpty
        else { return false }

        if let apLocalId = ApplePhotosURI.localIdentifier(from: origPath) {
            return await hydrateApplePhotosItem(id: id, localId: apLocalId, version: .edited)
        }

        let target = ICloudHydrationManager.Target(
            library: ObjectIdentifier(lib), itemId: id, path: origPath
        )
        let ok = await cloudHydration.hydrate(
            target: target, provider: cloudProvider,
            onStart: {
                cloudSyncState = .transferring(activeDownloads: max(1, cloudHydration.activeItemIds.count + 1), activeUploads: 0)
                appendCloudSyncLog(
                    TroveL10n.f("libio.s2.log.hydrate_start", fallback: "开始按需下载素材：%@", target.url.lastPathComponent),
                    level: "info", category: "hydrate"
                )
            },
            onFinish: { [weak self] in self?.finishHydration($0, succeeded: $1) },
            onResidencyUpdate: { [weak self] in self?.updateHydration($0, residency: $1) }
        )
        return ok && hydrationIndex(for: target) != nil
    }

    private func hydrationIndex(for target: ICloudHydrationManager.Target) -> UInt32? {
        guard let lib = libHandle, ObjectIdentifier(lib) == target.library,
              let idx = itemIndex(forItemId: target.itemId),
              lib.originalPath(itemIdx: idx) == target.path else { return nil }
        return idx
    }

    private func updateHydration(_ target: ICloudHydrationManager.Target, residency: CloudItemResidency) {
        guard hydrationIndex(for: target) != nil else { return }
        cloudItemResidencyById[target.itemId] = residency
        wallView?.requestRender()
        listView?.syncState()
    }

    private func finishHydration(_ target: ICloudHydrationManager.Target, succeeded ok: Bool) {
        guard let lib = libHandle, let idx = hydrationIndex(for: target) else { return }
        let id = target.itemId
        let url = target.url
        if ok {
            cloudOnlyCount = max(0, cloudOnlyCount - 1)
            scheduleL0BakeForItems(lib: lib, itemIds: [id])
            if primarySelectedIndex == idx {
                loadPrimaryInspector()
            }
            appendCloudSyncLog(
                TroveL10n.f("libio.s2.log.hydrate_done", fallback: "素材已下载到本地：%@", url.lastPathComponent),
                level: "info",
                category: "hydrate"
            )
        } else {
            appendCloudSyncLog(
                TroveL10n.f("libio.s2.log.hydrate_failed", fallback: "下载素材失败或已取消：%@", url.lastPathComponent),
                level: "warn",
                category: "hydrate"
            )
        }
        refreshCloudStatus(silent: true)
    }

    @discardableResult
    func hydrateItems(ids: [String]) async -> (succeeded: Int, failed: Int) {
        guard let lib = libHandle, !ids.isEmpty else { return (0, 0) }
        if isApplePhotosLibrary {
            var apTargets: [(id: String, localId: String)] = []
            for iid in ids {
                if let idx = itemIndex(forItemId: iid),
                   let origPath = lib.originalPath(itemIdx: idx),
                   let localId = ApplePhotosURI.localIdentifier(from: origPath),
                   cloudResidency(forItemId: iid).isCloudOnly
                {
                    apTargets.append((iid, localId))
                }
            }
            guard !apTargets.isEmpty else {
                showToast(TroveL10n.t("libio.s2.toast.photos_all_local", fallback: "所选照片原片均已在本地"))
                return (ids.count, 0)
            }
            return await hydrateApplePhotosItems(targets: apTargets, version: .edited)
        }
        var targets: [ICloudHydrationManager.Target] = []
        targets.reserveCapacity(ids.count)
        for iid in ids {
            if let idx = itemIndex(forItemId: iid),
               let origPath = lib.originalPath(itemIdx: idx), !origPath.isEmpty,
               cloudProvider.isDataless(path: origPath)
            {
                targets.append(.init(
                    library: ObjectIdentifier(lib), itemId: iid, path: origPath
                ))
            }
        }
        guard !targets.isEmpty else {
            showToast(TroveL10n.t("libio.s2.toast.items_all_local", fallback: "所选素材均已在本地"))
            return (ids.count, 0)
        }

        cloudSyncState = .transferring(activeDownloads: targets.count, activeUploads: 0)
        appendCloudSyncLog(
            TroveL10n.f("libio.s2.log.batch_hydrate_start", fallback: "开始批量下载 %lld 项云端素材…", targets.count),
            level: "info",
            category: "hydrate"
        )
        showToast(TroveL10n.f("libio.s2.toast.hydrating_count", fallback: "正在从 iCloud 下载 %lld 项素材…", targets.count))

        var completed: [ICloudHydrationManager.Target] = []
        let res = await cloudHydration.hydrateBatch(
            items: targets, provider: cloudProvider,
            isCurrent: { [weak self] in self?.hydrationIndex(for: $0) != nil },
            onFinish: { target, ok in
                if ok { completed.append(target) }
            },
            onResidencyUpdate: { [weak self] in self?.updateHydration($0, residency: $1) }
        )
        guard libHandle === lib else { return (0, targets.count) }
        let hydratedIds = completed.compactMap { hydrationIndex(for: $0) != nil ? $0.itemId : nil }
        if !hydratedIds.isEmpty {
            scheduleL0BakeForItems(lib: lib, itemIds: hydratedIds)
            loadPrimaryInspector()
        }
        if res.failed == 0 {
            showToast(TroveL10n.f("libio.s2.toast.hydrated_count", fallback: "已从 iCloud 下载 %lld 项素材", res.succeeded))
        } else {
            showToast(
                TroveL10n.f("libio.s2.toast.hydrated_partial", fallback: "下载完成：成功 %lld 项，失败 %lld 项", res.succeeded, res.failed),
                severity: .warning
            )
        }
        appendCloudSyncLog(
            TroveL10n.f("libio.s2.log.batch_hydrate_done", fallback: "批量下载结束：成功 %lld，失败 %lld", res.succeeded, res.failed),
            level: res.failed == 0 ? "info" : "warn",
            category: "hydrate"
        )
        refreshCloudStatus(silent: true)
        return res
    }

    func cancelHydration(ids: [String]) {
        if ids.isEmpty {
            cloudHydration.cancelAll(provider: cloudProvider)
            appendCloudSyncLog(
                TroveL10n.t("libio.s2.log.hydrate_cancelled_all", fallback: "已取消全部正在进行的 iCloud 下载任务"),
                level: "info",
                category: "hydrate"
            )
        } else {
            cloudHydration.cancel(itemIds: ids, provider: cloudProvider)
            appendCloudSyncLog(
                TroveL10n.f("libio.s2.log.hydrate_cancelled_count", fallback: "已取消 %lld 项 iCloud 下载任务", ids.count),
                level: "info",
                category: "hydrate"
            )
        }
        refreshCloudStatus(silent: true)
    }

    @discardableResult
    func evictItems(ids: [String]) async -> (evicted: Int, skipped: Int, firstError: String?) {
        guard let lib = libHandle, !ids.isEmpty else { return (0, 0, nil) }
        guard supportsCloudEviction else {
            let msg = TroveL10n.t("libio.s2.toast.evict_not_icloud", fallback: "当前资源库不在 iCloud Drive 中，无法释放本地空间")
            showToast(msg, severity: .warning)
            return (0, ids.count, msg)
        }

        var targets: [(itemId: String, url: URL, size: Int64)] = []
        targets.reserveCapacity(ids.count)
        for iid in ids {
            if let idx = itemIndex(forItemId: iid),
               let origPath = lib.originalPath(itemIdx: idx), !origPath.isEmpty
            {
                let sz = Int64(lib.itemBrief(itemIdx: idx)?.size ?? 0)
                targets.append((iid, URL(fileURLWithPath: origPath), sz))
            }
        }
        guard !targets.isEmpty else { return (0, ids.count, nil) }

        let provider = cloudProvider
        let outcome: (evictedIds: [(String, Int64)], skipped: Int, firstError: String?) = await Task.detached(priority: .userInitiated) {
            var evictedIds: [(String, Int64)] = []
            var skipped = 0
            var firstErr: String? = nil
            for entry in targets {
                do {
                    try provider.evictLocalCopy(url: entry.url)
                    evictedIds.append((entry.itemId, entry.size))
                } catch {
                    skipped += 1
                    if firstErr == nil {
                        firstErr = error.localizedDescription
                    }
                }
            }
            return (evictedIds, skipped, firstErr)
        }.value

        for (iid, sz) in outcome.evictedIds {
            cloudItemResidencyById[iid] = .cloudOnly(bytes: sz)
        }
        wallView?.requestRender()
        listView?.syncState()
        refreshCloudStatus(silent: true)

        if outcome.evictedIds.count > 0 && outcome.skipped == 0 {
            showToast(TroveL10n.f("libio.s2.toast.evicted_all", fallback: "已释放 %lld 项素材的本地空间（原件安全保留在 iCloud）", outcome.evictedIds.count))
        } else if outcome.evictedIds.count > 0 {
            showToast(
                TroveL10n.f("libio.s2.toast.evicted_partial", fallback: "已释放 %lld 项，跳过 %lld 项：%@", outcome.evictedIds.count, outcome.skipped, outcome.firstError ?? ""),
                severity: .warning
            )
        } else if let err = outcome.firstError {
            showToast(err, severity: .warning)
        }
        appendCloudSyncLog(
            TroveL10n.f("libio.s2.log.evict_done", fallback: "释放本地副本完成：成功 %lld，跳过 %lld", outcome.evictedIds.count, outcome.skipped),
            level: outcome.firstError == nil ? "info" : "warn",
            category: "evict"
        )
        return (outcome.evictedIds.count, outcome.skipped, outcome.firstError)
    }

    func hydrateAllCloudOnly() {
        guard let lib = libHandle else { return }
        Task { @MainActor [weak self, weak lib] in
            guard let self, let lib, self.libHandle === lib else { return }
            let stats = await Task.detached(priority: .userInitiated) {
                lib.syncDatalessStats()
            }.value
            let ids = stats?.evictedItemIds ?? []
            guard !ids.isEmpty else {
                self.showToast(TroveL10n.t("libio.s2.toast.no_cloud_only_items", fallback: "当前资源库没有仅在云端的素材"))
                return
            }
            _ = await self.hydrateItems(ids: ids)
        }
    }

    func evictAllUploaded() {
        guard let lib = libHandle else { return }
        guard supportsCloudEviction else {
            showToast(TroveL10n.t("libio.s2.toast.not_in_icloud", fallback: "当前资源库不在 iCloud Drive 中"), severity: .warning)
            return
        }
        Task { @MainActor [weak self, weak lib] in
            guard let self, let lib, self.libHandle === lib else { return }
            let allIds = await Task.detached(priority: .userInitiated) {
                lib.allItemIds().filter { !$0.isEmpty }
            }.value
            _ = await self.evictItems(ids: allIds)
        }
    }

    func takeOverCloudSoftLease() {
        guard let lib = libHandle, !libraryPath.isEmpty, libraryKind == .troveManaged else { return }
        let libURL = URL(fileURLWithPath: libraryPath, isDirectory: true).standardizedFileURL
        let prevPeer = cloudSoftLeasePeer?.hostName ?? TroveL10n.t("libio.s2.lease.other_device", fallback: "其他设备")
        let leaseMgr = cloudSoftLease
        let wq = writeQueue

        Task.detached(priority: .userInitiated) {
            let outcome = await withCheckedContinuation { (cont: CheckedContinuation<SyncStoreResumeResult?, Never>) in
                wq.async {
                    let res = lib.syncReopenIfReplaced()
                    leaseMgr.forceTakeOver(libraryURL: libURL)
                    _ = lib.syncSetDeviceInfo(deviceId: leaseMgr.deviceId, hostName: leaseMgr.hostName)
                    cont.resume(returning: res)
                }
            }
            await MainActor.run { [weak self] in
                guard let self, self.libHandle === lib else { return }
                self.cloudSoftLeasePeer = nil
                self.handleCloudStoreResumed(outcome, reason: "leaseTakeOver")
                self.refreshWritableStatus(silent: true)
                self.appendCloudSyncLog(
                    TroveL10n.f("libio.s2.log.lease_taken_over", fallback: "已手动接管来自「%@」的写入租约", prevPeer),
                    level: "warn",
                    category: "lease"
                )
                self.showToast(TroveL10n.t("libio.s2.toast.lease_taken_over", fallback: "已接管写入权限并刷新最新索引"))
            }
        }
    }

    func togglePauseCloudSync() {
        isCloudSyncPaused.toggle()
        if isCloudSyncPaused {
            cloudHydration.cancelAll(provider: cloudProvider)
            cloudSyncState = .offlineOrPaused(TroveL10n.t("libio.s2.sync.paused_reason", fallback: "已暂停自动云端同步刷新"))
            appendCloudSyncLog(TroveL10n.t("libio.s2.log.sync_paused", fallback: "用户已暂停自动云端同步监听"), level: "info", category: "sync")
            showToast(TroveL10n.t("libio.s2.toast.sync_paused", fallback: "已暂停 iCloud 自动同步监听"))
        } else {
            appendCloudSyncLog(TroveL10n.t("libio.s2.log.sync_resumed", fallback: "用户已恢复自动云端同步监听"), level: "info", category: "sync")
            handleCloudExternalChange()
            showToast(TroveL10n.t("libio.s2.toast.sync_resumed", fallback: "已恢复 iCloud 同步监听"))
        }
    }

    @discardableResult
    func migrateActiveLibrary(
        toICloud: Bool,
        destinationDir: URL? = nil,
        keepSourceBackup: Bool = true
    ) async -> Result<URL, ICloudPlatformError> {
        guard let lib = libHandle, !libraryPath.isEmpty else {
            return .failure(.migrationFailed(TroveL10n.t("libio.s2.err.open_library_first", fallback: "请先打开一个资源库")))
        }
        guard libraryKind == .troveManaged else {
            let err = ICloudPlatformError.migrationFailed(
                TroveL10n.t("libio.s2.err.migrate_native_only", fallback: "仅原生 .trovelib 资源库支持直接迁移至 iCloud Drive")
            )
            showToast(err.localizedDescription, severity: .warning)
            return .failure(err)
        }
        guard !hasSyncConflict && cloudConflictVersions.isEmpty else {
            let err = ICloudPlatformError.migrationFailed(
                TroveL10n.t("libio.s2.err.migrate_resolve_conflict_first", fallback: "请先解决当前同步冲突后再执行迁移")
            )
            showToast(err.localizedDescription, severity: .warning)
            return .failure(err)
        }

        let targetParent: URL
        if let destinationDir {
            targetParent = destinationDir.standardizedFileURL
        } else if toICloud {
            guard let cloudRoot = cloudProvider.defaultTroveCloudFolderURL
                ?? cloudProvider.discoveredCloudRoots().first?.rootURL.appendingPathComponent("Trove", isDirectory: true)
            else {
                let err = ICloudPlatformError.cloudUnavailable(
                    TroveL10n.t("libio.s2.err.icloud_dir_unavailable", fallback: "未检测到可用的 iCloud Drive 目录，请确认已在系统设置中开启 iCloud Drive")
                )
                showToast(err.localizedDescription, severity: .warning)
                return .failure(err)
            }
            targetParent = cloudRoot
        } else {
            targetParent = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Pictures/Trove", isDirectory: true)
        }

        let sourceURL = URL(fileURLWithPath: libraryPath, isDirectory: true).standardizedFileURL
        let expectedItems = totalItems
        let stateDir = TrovePaths.stateRoot().path
        let wq = writeQueue

        appendCloudSyncLog(
            TroveL10n.f(
                "libio.s2.log.migrate_start",
                fallback: "开始迁移资源库「%@」→ %@（保留备份：%@）",
                sourceURL.lastPathComponent,
                targetParent.path,
                keepSourceBackup ? TroveL10n.t("libio.s2.common.yes", fallback: "是") : TroveL10n.t("libio.s2.common.no", fallback: "否")
            ),
            level: "info",
            category: "migrate"
        )

        let result = await cloudMigrator.migrateManagedLibrary(
            sourceURL: sourceURL,
            destinationParentURL: targetParent,
            targetIsICloud: toICloud,
            keepSourceBackup: keepSourceBackup,
            expectedItemCount: expectedItems,
            stateDir: stateDir,
            onOpenUI: { [weak self] in
                self?.openBatchSheet(.cloudMove)
            },
            beforeCopyPrepare: { [weak self, weak lib] in
                guard let self, let lib, self.libHandle === lib else { return false }
                self.extendedMeta.flushSync()
                self.backgroundAIQueue.cancelAll()
                self.cloudHydration.cancelAll(provider: self.cloudProvider)
                WorkspaceWindowManager.shared.unregisterCloudPresenter(for: self)
                if self.supportsCloudSoftLease {
                    self.cloudSoftLease.release(libraryURL: sourceURL)
                }
                let ok: Bool = await withCheckedContinuation { cont in
                    wq.async {
                        if toICloud {
                            _ = lib.workflowMutate(op: "library.set_sync_safe_mode", payload: ["enabled": true])
                        }
                        _ = lib.checkpoint(truncate: true)
                        let susp = lib.syncSuspendStore()
                        cont.resume(returning: susp?.ok ?? true)
                    }
                }
                return ok
            },
            onAbortRestoreSource: { [weak self, weak lib] in
                guard let self, let lib, self.libHandle === lib else { return }
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    wq.async {
                        _ = lib.syncResumeStore()
                        cont.resume()
                    }
                }
                if self.supportsCloudFilePresenter {
                    WorkspaceWindowManager.shared.registerCloudPresenter(for: self, libraryURL: sourceURL)
                }
            }
        )

        switch result {
        case .success(let newURL):
            cloudMigrator.phase = .switching
            cloudMigrator.progress = 0.96
            cloudMigrator.detailText = TroveL10n.t("libio.s2.migrate.detail.switching", fallback: "正在切换至新位置并保持索引与缩略图缓存绑定…")
            let newPath = newURL.path
            let reopened: Bool = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                openLibrary(path: newPath) { opened in
                    cont.resume(returning: opened)
                }
            }
            guard reopened else {
                let err = ICloudPlatformError.migrationFailed(
                    TroveL10n.f("libio.s2.migrate.err.reopen_failed", fallback: "资源库已迁移至 %@，但自动重新打开失败，请手动打开目标位置", newPath)
                )
                cloudMigrator.phase = .failed(err.localizedDescription)
                cloudMigrator.progress = 0
                cloudMigrator.detailText = err.localizedDescription
                cloudMigrator.finishMigrationSchedulerTask()
                appendCloudSyncLog(
                    TroveL10n.f("libio.s2.log.migrate_reopen_failed", fallback: "迁移后重新打开目标库失败：%@", newPath),
                    level: "error",
                    category: "migrate"
                )
                showToast(err.localizedDescription, severity: .warning)
                return .failure(err)
            }
            cloudMigrator.phase = .completed(destinationPath: newPath)
            cloudMigrator.progress = 1.0
            cloudMigrator.detailText = TroveL10n.f("libio.s2.migrate.detail.done", fallback: "迁移完成：%@", newURL.lastPathComponent)
            cloudMigrator.finishMigrationSchedulerTask()
            refreshDiscoveredICloudLibraries()
            appendCloudSyncLog(
                TroveL10n.f("libio.s2.log.migrate_succeeded", fallback: "资源库迁移成功并已切换至：%@", newPath),
                level: "info",
                category: "migrate"
            )
            showToast(
                toICloud
                    ? TroveL10n.t("libio.s2.toast.migrated_to_icloud", fallback: "已将资源库安全迁移至 iCloud Drive")
                    : TroveL10n.t("libio.s2.toast.migrated_to_local", fallback: "已将资源库迁回本地磁盘")
            )
            return .success(newURL)

        case .failure(let err):
            appendCloudSyncLog(
                TroveL10n.f("libio.s2.log.migrate_incomplete", fallback: "资源库迁移未完成：%@", err.localizedDescription),
                level: "warn",
                category: "migrate"
            )
            showToast(err.localizedDescription, severity: .warning)
            return .failure(err)
        }
    }

    nonisolated static func cleanupConflictStageDirectory() {
        let stageDir = TrovePaths.conflictStageDir()
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: stageDir, includingPropertiesForKeys: nil) else {
            return
        }
        for entry in entries {
            try? fm.removeItem(at: entry)
        }
    }

    nonisolated private static func stagedConflictFileName(
        index: Int,
        version: CloudVersionDescriptor,
        isPackage: Bool
    ) -> String {
        let safeHost = (version.savingComputerName ?? "iCloud")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        let prefix = isPackage ? "package_nsfv" : "catalog_nsfv"
        return "\(prefix)_\(index)_\(safeHost).sqlite"
    }

    nonisolated private static func collectUnresolvedNSFileVersions(
        libURL: URL,
        catalogURL: URL,
        provider: CloudStorageProvider
    ) -> (catalog: [CloudVersionDescriptor], package: [CloudVersionDescriptor], combined: [CloudVersionDescriptor]) {
        let fm = FileManager.default
        let catalogVersions: [CloudVersionDescriptor] = fm.fileExists(atPath: catalogURL.path)
            ? provider.unresolvedConflictVersions(at: catalogURL)
            : []
        let packageVersions: [CloudVersionDescriptor] = provider.unresolvedConflictVersions(at: libURL)
        var combined: [CloudVersionDescriptor] = []
        var seenIds = Set<String>()
        for ver in catalogVersions where seenIds.insert(ver.id).inserted {
            combined.append(ver)
        }
        for ver in packageVersions where seenIds.insert(ver.id).inserted {
            combined.append(ver)
        }
        return (catalogVersions, packageVersions, combined)
    }

    nonisolated private static func stageNSFileVersionForSQLite(
        _ ver: CloudVersionDescriptor,
        to dst: URL,
        provider: CloudStorageProvider
    ) -> String? {
        let fm = FileManager.default
        var srcIsDir: ObjCBool = false
        let descriptorToStage: CloudVersionDescriptor
        if fm.fileExists(atPath: ver.fileURL.path, isDirectory: &srcIsDir), srcIsDir.boolValue {
            let pkgCatalog = ver.fileURL.appendingPathComponent("catalog.sqlite")
            var catIsDir: ObjCBool = false
            guard fm.fileExists(atPath: pkgCatalog.path, isDirectory: &catIsDir), !catIsDir.boolValue else {
                return nil
            }
            descriptorToStage = CloudVersionDescriptor(
                id: ver.id,
                fileURL: pkgCatalog,
                targetPath: ver.targetPath,
                displayName: ver.displayName,
                savingComputerName: ver.savingComputerName,
                modificationDate: ver.modificationDate,
                byteSize: ver.byteSize,
                isConflict: ver.isConflict,
                isResolved: ver.isResolved,
                isNSFileVersion: ver.isNSFileVersion
            )
        } else {
            descriptorToStage = ver
        }

        guard (try? provider.stageConflictVersion(descriptorToStage, to: dst)) != nil else {
            return nil
        }
        var dstIsDir: ObjCBool = false
        guard fm.fileExists(atPath: dst.path, isDirectory: &dstIsDir), !dstIsDir.boolValue else {
            try? fm.removeItem(at: dst)
            return nil
        }
        return dst.path
    }

    func inspectUnifiedConflicts() async -> SyncConflictInspectReport? {
        guard let lib = libHandle, !libraryPath.isEmpty else { return nil }
        let libURL = URL(fileURLWithPath: libraryPath, isDirectory: true).standardizedFileURL
        let provider = cloudProvider
        let kindSnap = libraryKind

        return await Task.detached(priority: .userInitiated) {
            Self.cleanupConflictStageDirectory()
            var stagedPaths: [String] = []
            var nsfvVersions: [CloudVersionDescriptor] = []
            if kindSnap == .troveManaged && provider.detectProvider(for: libURL).capabilities.contains(.nsFileVersionConflicts) {
                let catalogURL = libURL.appendingPathComponent("catalog.sqlite")
                let collected = Self.collectUnresolvedNSFileVersions(
                    libURL: libURL,
                    catalogURL: catalogURL,
                    provider: provider
                )
                nsfvVersions = collected.combined
                let stageDir = TrovePaths.conflictStageDir()
                for (idx, ver) in collected.catalog.enumerated() {
                    let dst = stageDir.appendingPathComponent(
                        Self.stagedConflictFileName(index: idx, version: ver, isPackage: false)
                    )
                    if let path = Self.stageNSFileVersionForSQLite(ver, to: dst, provider: provider) {
                        stagedPaths.append(path)
                    }
                }
                for (idx, ver) in collected.package.enumerated() {
                    let dst = stageDir.appendingPathComponent(
                        Self.stagedConflictFileName(index: idx, version: ver, isPackage: true)
                    )
                    if let path = Self.stageNSFileVersionForSQLite(ver, to: dst, provider: provider) {
                        stagedPaths.append(path)
                    }
                }
            }
            let report = lib.inspectSyncConflicts(extraConflictPaths: stagedPaths)
            let versionsSnap = nsfvVersions
            await MainActor.run { [weak self] in
                guard let self, self.libHandle === lib else { return }
                self.cloudConflictVersions = versionsSnap
                if let report {
                    self.hasSyncConflict = report.hasConflict || !versionsSnap.isEmpty
                    self.syncConflictFiles = report.conflictFiles
                } else {
                    self.hasSyncConflict = !versionsSnap.isEmpty
                }
            }
            return report
        }.value
    }

    @discardableResult
    func resolveUnifiedConflicts(
        strategy: String,
        conflictFile: String? = nil,
        selectedNSFileVersion: CloudVersionDescriptor? = nil
    ) async -> (report: SyncConflictResolveReport?, errorMessage: String?) {
        guard let lib = libHandle, !libraryPath.isEmpty else {
            return (nil, TroveL10n.t("libio.s2.err.no_library_open", fallback: "未打开资源库"))
        }
        let libURL = URL(fileURLWithPath: libraryPath, isDirectory: true).standardizedFileURL
        let provider = cloudProvider
        let kindSnap = libraryKind
        let jdir = journalDir
        let wq = writeQueue

        appendCloudSyncLog(
            TroveL10n.f("libio.s2.log.conflict_resolve_start", fallback: "开始执行冲突恢复（策略：%@）…", strategy),
            level: "info",
            category: "conflict"
        )

        struct UnifiedResolveOutcome: Sendable {
            let report: SyncConflictResolveReport?
            let errorMessage: String?
            let remainingVersions: [CloudVersionDescriptor]
        }

        let outcome: UnifiedResolveOutcome = await Task.detached(priority: .userInitiated) {
            defer { Self.cleanupConflictStageDirectory() }
            Self.cleanupConflictStageDirectory()

            var stagedPaths: [String] = []
            var catalogVersions: [CloudVersionDescriptor] = []
            var packageVersions: [CloudVersionDescriptor] = []
            var nsfvVersions: [CloudVersionDescriptor] = []
            var stagedByVersionId: [String: String] = [:]
            var versionByStagedPath: [String: CloudVersionDescriptor] = [:]
            var versionByStagedName: [String: CloudVersionDescriptor] = [:]

            let catalogURL = libURL.appendingPathComponent("catalog.sqlite")
            let isManagedCloud = (kindSnap == .troveManaged && provider.detectProvider(for: libURL).capabilities.contains(.nsFileVersionConflicts))
            if isManagedCloud {
                let collected = Self.collectUnresolvedNSFileVersions(
                    libURL: libURL,
                    catalogURL: catalogURL,
                    provider: provider
                )
                catalogVersions = collected.catalog
                packageVersions = collected.package
                nsfvVersions = collected.combined

                let stageDir = TrovePaths.conflictStageDir()
                for (idx, ver) in catalogVersions.enumerated() {
                    let dst = stageDir.appendingPathComponent(
                        Self.stagedConflictFileName(index: idx, version: ver, isPackage: false)
                    )
                    if let path = Self.stageNSFileVersionForSQLite(ver, to: dst, provider: provider) {
                        stagedPaths.append(path)
                        stagedByVersionId[ver.id] = path
                        versionByStagedPath[path] = ver
                        versionByStagedName[dst.lastPathComponent] = ver
                    }
                }
                for (idx, ver) in packageVersions.enumerated() {
                    let dst = stageDir.appendingPathComponent(
                        Self.stagedConflictFileName(index: idx, version: ver, isPackage: true)
                    )
                    if let path = Self.stageNSFileVersionForSQLite(ver, to: dst, provider: provider) {
                        stagedPaths.append(path)
                        stagedByVersionId[ver.id] = path
                        versionByStagedPath[path] = ver
                        versionByStagedName[dst.lastPathComponent] = ver
                    }
                }
            }

            let stratLow = strategy.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let chosenNSFV: CloudVersionDescriptor? = {
                if let explicit = selectedNSFileVersion {
                    return nsfvVersions.first(where: { $0.id == explicit.id }) ?? explicit
                }
                if let cf = conflictFile, !cf.isEmpty {
                    if let byPath = versionByStagedPath[cf] {
                        return byPath
                    }
                    let name = URL(fileURLWithPath: cf).lastPathComponent
                    if let byName = versionByStagedName[name] {
                        return byName
                    }
                    return nil
                }
                if stratLow == "keep_conflict", stagedPaths.isEmpty, nsfvVersions.count == 1 {
                    return nsfvVersions.first
                }
                return nil
            }()

            let effectiveConflictFile: String? = {
                if let cf = conflictFile, !cf.isEmpty {
                    let cfName = URL(fileURLWithPath: cf).lastPathComponent
                    if let matched = versionByStagedName[cfName], let freshPath = stagedByVersionId[matched.id] {
                        return freshPath
                    }
                    return cf
                }
                if let chosen = chosenNSFV, let staged = stagedByVersionId[chosen.id] {
                    return staged
                }
                return nil
            }()

            let res: (report: SyncConflictResolveReport?, errorMessage: String?) = await withCheckedContinuation { cont in
                wq.async {
                    let out = lib.resolveSyncConflicts(
                        strategy: strategy,
                        conflictFile: effectiveConflictFile,
                        extraConflictPaths: stagedPaths,
                        journalDir: jdir
                    )
                    cont.resume(returning: out)
                }
            }

            var nsfvErrorMessage: String? = nil
            if res.report != nil {
                let keepCatalogURL: URL? = {
                    guard !catalogVersions.isEmpty,
                          stratLow == "keep_conflict",
                          let chosen = chosenNSFV,
                          URL(fileURLWithPath: chosen.targetPath).standardizedFileURL == catalogURL.standardizedFileURL
                    else { return nil }
                    var isDir: ObjCBool = false
                    let exists = FileManager.default.fileExists(atPath: chosen.fileURL.path, isDirectory: &isDir)
                    return (exists && !isDir.boolValue) ? chosen.fileURL : nil
                }()

                let keepPackageURL: URL? = {
                    guard !packageVersions.isEmpty,
                          stratLow == "keep_conflict",
                          let chosen = chosenNSFV,
                          URL(fileURLWithPath: chosen.targetPath).standardizedFileURL == libURL.standardizedFileURL
                    else { return nil }
                    var isDir: ObjCBool = false
                    let exists = FileManager.default.fileExists(atPath: chosen.fileURL.path, isDirectory: &isDir)
                    // Only pass `keepURL` when replacing a package directory with a package directory.
                    return (exists && isDir.boolValue) ? chosen.fileURL : nil
                }()

                let hasNSFVWork = !catalogVersions.isEmpty || !packageVersions.isEmpty
                nsfvErrorMessage = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                    wq.async {
                        var errMsg: String? = nil
                        if hasNSFVWork {
                            // Suspend open SQLite fd BEFORE NSFileVersion replaces catalog.sqlite or package dir,
                            // then always resume and reload cleanly so Rust never writes to a stale unlinked inode.
                            let didSuspend = (lib.syncSuspendStore()?.ok == true)
                            defer {
                                if didSuspend {
                                    _ = lib.syncResumeStore()
                                }
                                _ = lib.reload()
                            }
                            if !catalogVersions.isEmpty {
                                do {
                                    try provider.markConflictVersionsResolved(at: catalogURL, keepURL: keepCatalogURL)
                                } catch {
                                    errMsg = TroveL10n.f("libio.s2.err.replace_conflict_db_failed", fallback: "替换冲突数据库版本失败：%@", error.localizedDescription)
                                }
                            }
                            if errMsg == nil, !packageVersions.isEmpty {
                                do {
                                    try provider.markConflictVersionsResolved(at: libURL, keepURL: keepPackageURL)
                                } catch {
                                    errMsg = TroveL10n.f("libio.s2.err.replace_conflict_pkg_failed", fallback: "替换冲突资源库包版本失败：%@", error.localizedDescription)
                                }
                            }
                        } else {
                            _ = lib.reload()
                        }
                        cont.resume(returning: errMsg)
                    }
                }
            }

            let remainingVersions: [CloudVersionDescriptor] = isManagedCloud
                ? Self.collectUnresolvedNSFileVersions(libURL: libURL, catalogURL: catalogURL, provider: provider).combined
                : []
            return UnifiedResolveOutcome(
                report: nsfvErrorMessage == nil ? res.report : nil,
                errorMessage: res.errorMessage ?? nsfvErrorMessage,
                remainingVersions: remainingVersions
            )
        }.value

        if let rep = outcome.report {
            cloudConflictVersions = outcome.remainingVersions
            hasSyncConflict = !rep.remainingConflicts.isEmpty || !outcome.remainingVersions.isEmpty
            syncConflictFiles = rep.remainingConflicts
            if libraryKind != .eagleLegacy {
                extendedMeta.reloadFromSQLite()
            }
            faceEngine.syncPeopleMapToLibrary(lib)
            refreshSummary()
            mediaPipeline?.rebindItemIndices(lib: lib)
            runQueryAndLayout()
            loadPrimaryInspector()
            refreshWritableStatus(silent: true)
            refreshCloudStatus(silent: true)
            appendCloudSyncLog(
                TroveL10n.f(
                    "libio.s2.log.conflict_resolve_done",
                    fallback: "冲突恢复完成（策略 %@，合并新增 %lld / 更新 %lld，归档 %lld 文件，剩余冲突 %lld）",
                    rep.strategy,
                    rep.mergedInserted,
                    rep.mergedUpdated,
                    rep.archivedFiles.count,
                    rep.remainingConflicts.count + outcome.remainingVersions.count
                ),
                level: "info",
                category: "conflict"
            )
            if rep.remainingConflicts.isEmpty && outcome.remainingVersions.isEmpty && isWritable {
                showToast(TroveL10n.t("libio.s2.toast.conflict_resolved_backup", fallback: "同步冲突已恢复，备份已保存在库外安全目录"))
            } else {
                showToast(
                    TroveL10n.t("libio.s2.toast.conflict_resolved_still_ro", fallback: "冲突处理已执行，当前仍处于只读状态，请查看剩余冲突或只读提示"),
                    severity: .warning
                )
            }
        } else if let err = outcome.errorMessage {
            appendCloudSyncLog(
                TroveL10n.f("libio.s2.log.conflict_resolve_failed", fallback: "冲突恢复失败：%@", err),
                level: "error",
                category: "conflict"
            )
            showToast(err, severity: .warning)
        }
        return (outcome.report, outcome.errorMessage)
    }

    private static let syncDiagISOFormatter = ISO8601DateFormatter()

    @discardableResult
    func exportSyncDiagnostics() -> URL? {
        let diagDir = TrovePaths.logsDir()
        let nowStr = Self.syncDiagISOFormatter.string(from: Date())
        let stamp = nowStr.replacingOccurrences(of: ":", with: "-")
        let outURL = diagDir.appendingPathComponent("icloud_sync_diagnostics_\(stamp).json")

        let ent = ICloudEntitlements.current
        let payload: [String: Any] = [
            "exportedAt": nowStr,
            "libraryPath": libraryPath,
            "libraryKind": libraryKind.rawValue,
            "isICloudLibrary": isICloudLibrary,
            "isFileProviderCloudLibrary": isFileProviderCloudLibrary,
            "cloudStorageKind": cloudStorageKind.rawValue,
            "cloudCapabilitiesRaw": cloudCapabilities.rawValue,
            "cloudProviderName": cloudProviderName,
            "syncSafeMode": syncSafeMode,
            "isWritable": isWritable,
            "readOnlyReason": readOnlyReasonMessage,
            "hasSyncConflict": hasSyncConflict,
            "syncConflictFiles": syncConflictFiles,
            "nsFileVersionConflictCount": cloudConflictVersions.count,
            "cloudSyncState": cloudSyncState.label,
            "cloudOnlyCount": cloudOnlyCount,
            "localItemCount": cloudStorageSummary.localItemCount,
            "localBytes": cloudStorageSummary.localBytes,
            "cloudOnlyBytes": cloudStorageSummary.cloudOnlyBytes,
            "lightweightPreviewBytes": cloudStorageSummary.lightweightPreviewBytes,
            "entitlementsTier": ent.activeTierSummary,
            "hasCloudDocumentsEntitlement": ent.hasCloudDocuments,
            "hasKeyValueStoreEntitlement": ent.hasKeyValueStore,
            "hasCloudKitEntitlement": ent.hasCloudKit,
            "hasEmbeddedProvisioningProfile": ent.hasEmbeddedProvisioningProfile,
            "deviceId": cloudSoftLease.deviceId,
            "hostName": cloudSoftLease.hostName,
            "lastWriterHostName": lastWriterHostName ?? "",
            "lastWriterTimestampMs": lastWriterTimestampMs ?? 0,
            "recentLogs": cloudSyncLogs.suffix(50).map { entry in
                [
                    "timestamp": Self.syncDiagISOFormatter.string(from: entry.timestamp),
                    "level": entry.level,
                    "category": entry.category,
                    "message": entry.message,
                ]
            },
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
            showToast(TroveL10n.t("libio.s2.toast.diag_build_failed", fallback: "生成同步诊断包失败"), severity: .warning)
            return nil
        }
        do {
            try data.write(to: outURL, options: .atomic)
            NSWorkspace.shared.activateFileViewerSelecting([outURL])
            appendCloudSyncLog(
                TroveL10n.f("libio.s2.log.diag_exported", fallback: "已导出 iCloud 同步诊断报告：%@", outURL.lastPathComponent),
                level: "info",
                category: "diag"
            )
            showToast(TroveL10n.t("libio.s2.toast.diag_exported", fallback: "已导出同步诊断报告并在访达中显示"))
            return outURL
        } catch {
            showToast(
                TroveL10n.f("libio.s2.toast.diag_write_failed", fallback: "写入诊断报告失败：%@", error.localizedDescription),
                severity: .warning
            )
            return nil
        }
    }
}
