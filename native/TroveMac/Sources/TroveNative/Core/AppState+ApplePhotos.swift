import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension AppState {
    var applePhotosPaletteCoordinator: ApplePhotosPaletteCoordinator {
        ApplePhotosPaletteCoordinator.coordinator(for: self)
    }

    // MARK: - Zero-Copy Apple Photos Virtual Mount (Phase 1)

    /// Mounts the local macOS Photos / iCloud Photos library in strict read-only zero-copy mode.
    ///
    /// - Metadata & index live strictly in `STATE_DIR/inplace/<library_id>/catalog.sqlite`.
    /// - Zero media files are duplicated; zero background iCloud downloads are triggered.
    @discardableResult
    func mountApplePhotosLibrary(displayName: String = "Apple 照片") async -> Result<InPlaceMountResult, LibraryOperationError> {
        let auth = await ApplePhotosBridge.shared.requestReadOnlyAuthorization()
        applePhotosAuthState = auth
        guard auth.canReadLibrary else {
            let msg = TroveL10n.t(
                "apple_photos.err.permission_required",
                fallback: "请在「系统设置 → 隐私与安全性 → 照片」中授予 Trove 访问权限后再挂载"
            )
            showToast(msg, severity: .warning)
            return .failure(.mountFailed(msg))
        }

        let sentinelURL = TrovePaths.applePhotosMountRoot()
        let sentinelPath = sentinelURL.path
        let stateRootPath = TrovePaths.stateRoot().path
        let cleanName = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Apple 照片"
            : displayName.trimmingCharacters(in: .whitespacesAndNewlines)

        let previousLib = libHandle
        let previousKind = libraryKind
        let previousPath = libraryPath
        let wasPreviousSoftLease = supportsCloudSoftLease
        let wq = writeQueue
        let leaseMgr = cloudSoftLease
        openGeneration &+= 1
        let gen = openGeneration

        cloudStatusRefreshTask?.cancel()
        cloudStatusRefreshTask = nil
        cloudHydration.cancelAll(provider: cloudProvider)
        applePhotosSync.stopObservingChanges()
        applePhotosSync.cancelActiveSync()
        applePhotosPaletteCoordinator.cancelAll(appState: self)
        WorkspaceWindowManager.shared.unregisterCloudPresenter(for: self)

        isLoadingLibrary = true
        lightboxItemIdx = nil
        VideoWatchTracker.shared.flushAndEndSession(lib: previousLib, isReadOnly: !isWritable)
        privacyVault.lockVault(libraryKey: currentVaultLibraryKey)
        highlightReel.stop()
        videoShuffleSeed = nil
        watchSortOverride = nil
        contactPeekTarget = nil
        Task { await VideoContactPeekCache.shared.clearCache() }
        LightboxPreloadCache.shared.clear()
        AmbientAudioEngine.shared.stop()
        AudioHoverPreviewController.shared.stopImmediately()
        wallView?.releaseVideoFilmstripCache()
        wallView?.releaseFontLiveWallCache()
        lutLensState.releaseAll()
        clearSelection()

        let options = InPlaceMountOptions(
            name: cleanName,
            ignoreGlobs: ["**"],
            fullScan: false
        )

        let openOutcome: (handle: TroveLibraryHandle?, summary: [String: Any]?, elapsedMs: Double, lastErr: TroveLastError?) =
            await Task.detached(priority: .userInitiated) {
                if let previousLib, previousKind != .eagleLegacy {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        wq.async {
                            _ = previousLib.checkpoint(truncate: true)
                            cont.resume()
                        }
                    }
                }
                if !previousPath.isEmpty && wasPreviousSoftLease {
                    leaseMgr.release(libraryURL: URL(fileURLWithPath: previousPath))
                }
                let t0 = CFAbsoluteTimeGetCurrent()
                let handle = TroveLibraryHandle.openInPlace(
                    rootDir: sentinelPath,
                    stateDir: stateRootPath,
                    options: options
                )
                let lastErr = handle == nil ? TroveLibraryHandle.lastError() : nil
                if let handle {
                    // Tag catalog immediately as Apple Photos provider before summary read.
                    _ = handle.workflowMutate(
                        op: "apple_photos.configure",
                        payload: [
                            "name": cleanName,
                            "versionPolicy": ApplePhotosVersionMode.edited.rawValue,
                            "readOnlySource": true,
                        ]
                    )
                }
                let summary = handle?.summaryDict()
                if let summary {
                    TrovePaths.registerAndMigrateLibraryKey(
                        fromSummary: summary,
                        for: sentinelURL
                    )
                }
                let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                return (handle, summary, ms, lastErr)
            }.value

        guard openGeneration == gen else {
            return .failure(.mountFailed("挂载操作已被新的切库请求取消"))
        }

        isLoadingLibrary = false
        guard let handle = openOutcome.handle else {
            let detail = openOutcome.lastErr?.displayText ?? "未知错误"
            let msg = "挂载 Apple 照片索引失败：\(detail)"
            showToast(msg, severity: .error)
            return .failure(.mountFailed(msg))
        }

        completeOpenedLibrary(
            handle: handle,
            path: sentinelPath,
            summary: openOutcome.summary,
            elapsedMs: openOutcome.elapsedMs,
            isFreshInPlaceMount: true
        )

        // Immediately perform full metadata-only PhotoKit sync (zero downloads, zero media copy).
        let syncOutcome = await applePhotosSync.syncCatalog(
            lib: handle,
            writeQueue: writeQueue,
            displayName: cleanName,
            forceFull: true
        )
        guard libHandle === handle else {
            return .failure(.mountFailed("切库导致同步中止"))
        }

        applyApplePhotosSyncOutcome(syncOutcome, lib: handle, silent: false)

        let libKey = TrovePaths.libraryKey(for: sentinelURL)
        return .success(InPlaceMountResult(
            path: sentinelPath,
            libraryKey: libKey,
            name: libraryName,
            itemCount: handle.itemCount,
            folderCount: flatFolders.count,
            elapsedMs: openOutcome.elapsedMs + syncOutcome.elapsedMs,
            offlineReadOnly: false
        ))
    }

    /// Re-checks macOS Photos TCC authorization status and automatically recovers thumbnail baking & sync when granted.
    func refreshApplePhotosAuthorization(promptIfNotDetermined: Bool = false) {
        guard let lib = libHandle, isApplePhotosLibrary else { return }
        let prev = applePhotosAuthState
        let next = ApplePhotosBridge.shared.currentAuthState(forceRefresh: true)
        applePhotosAuthState = next
        if next.canReadLibrary {
            ApplePhotosBridge.shared.ensureChangeObserverRegisteredIfAuthorized(knownAuthorized: true)
            if !prev.canReadLibrary {
                handleApplePhotosAuthorizationRestored(lib: lib)
            } else {
                if case .offlineOrPaused = cloudSyncState {
                    cloudSyncState = .idleSynced
                }
                mediaPipeline?.clearDecodeFailureBackoff()
                if !isSafeModeActive {
                    scheduleInitialL0Bake(lib: lib, layout: layoutHandle)
                }
                faceEngine.retryPendingPortraitCropMigrationIfNeeded(appState: self)
                wallView?.requestRender()
                listView?.syncState()
            }
        } else {
            cloudSyncState = .offlineOrPaused(
                TroveL10n.t("apple_photos.sync.auth_required", fallback: "需要「照片」访问权限")
            )
            if promptIfNotDetermined && next == .notDetermined {
                Task { @MainActor [weak self] in
                    await self?.requestApplePhotosReauthorization()
                }
            }
        }
    }

    /// Prompts for macOS Photos read access (if `.notDetermined`) or opens System Settings → Privacy & Security → Photos.
    func requestApplePhotosReauthorization() async {
        guard let lib = libHandle, isApplePhotosLibrary else { return }
        let cur = ApplePhotosBridge.shared.currentAuthState(forceRefresh: true)
        if cur == .notDetermined {
            let next = await ApplePhotosBridge.shared.requestReadOnlyAuthorization()
            guard libHandle === lib, isApplePhotosLibrary else { return }
            let prev = applePhotosAuthState
            applePhotosAuthState = next
            if next.canReadLibrary {
                if !prev.canReadLibrary {
                    handleApplePhotosAuthorizationRestored(lib: lib)
                } else {
                    refreshApplePhotosAuthorization(promptIfNotDetermined: false)
                }
            } else {
                cloudSyncState = .offlineOrPaused(
                    TroveL10n.t("apple_photos.sync.auth_required", fallback: "需要「照片」访问权限")
                )
                showToast(
                    TroveL10n.t(
                        "apple_photos.err.permission_required",
                        fallback: "请在「系统设置 → 隐私与安全性 → 照片」中授予 Trove 访问权限"
                    ),
                    severity: .warning
                )
            }
        } else if !cur.canReadLibrary {
            applePhotosAuthState = cur
            cloudSyncState = .offlineOrPaused(
                TroveL10n.t("apple_photos.sync.auth_required", fallback: "需要「照片」访问权限")
            )
            ApplePhotosBridge.shared.openPhotosPrivacySettings()
            showToast(
                TroveL10n.t(
                    "apple_photos.reauth.open_settings_toast",
                    fallback: "请在「隐私与安全性 → 照片」中重新开启 Trove 权限，返回后将自动加载缩略图"
                ),
                severity: .info
            )
        } else {
            refreshApplePhotosAuthorization(promptIfNotDetermined: false)
        }
    }

    private func handleApplePhotosAuthorizationRestored(lib: TroveLibraryHandle) {
        ApplePhotosBridge.shared.ensureChangeObserverRegisteredIfAuthorized(knownAuthorized: true)
        cloudSyncState = .idleSynced
        mediaPipeline?.clearDecodeFailureBackoff()
        applePhotosPaletteCoordinator.bindIfNeeded(appState: self, lib: lib)
        if !isSafeModeActive {
            scheduleInitialL0Bake(lib: lib, layout: layoutHandle)
            applePhotosPaletteCoordinator.startBackfillIfNeeded(appState: self, userInitiated: false)
        }
        faceEngine.retryPendingPortraitCropMigrationIfNeeded(appState: self)
        wallView?.requestRender()
        listView?.syncState()
        loadPrimaryInspector()
        TroveDiagnostics.shared.log(
            "[ApplePhotos] Photos authorization restored (\(applePhotosAuthState.rawValue)); resuming L0/L1/L2 decode & metadata sync.",
            level: .info,
            category: .library
        )
        if !isSafeModeActive {
            Task { @MainActor [weak self, weak lib] in
                guard let self, let lib, self.libHandle === lib, self.isApplePhotosLibrary else { return }
                await self.syncApplePhotosNow(silent: true, forceFull: false)
            }
        }
    }

    /// Lightweight foreground activation hook invoked on `NSApplication.didBecomeActiveNotification`.
    /// Runs `<5ms` `PHPersistentChangeToken` incremental probe (zero no-op UI churn) and drains any
    /// deferred Face/Semantic retry items whose iCloud local preview may now be ready.
    func onAppDidBecomeActiveApplePhotosCheck() {
        guard let lib = libHandle,
              isApplePhotosLibrary,
              !isSafeModeActive,
              !isCloudSyncPaused
        else { return }
        let auth = ApplePhotosBridge.shared.currentAuthState(forceRefresh: true)
        applePhotosAuthState = auth
        guard auth.canReadLibrary else { return }
        applePhotosPaletteCoordinator.bindIfNeeded(appState: self, lib: lib)
        backgroundAIQueue.drainDeferredRetriesNow(appState: self)
        Task { @MainActor [weak self, weak lib] in
            guard let self, let lib, self.libHandle === lib, self.isApplePhotosLibrary else { return }
            await self.syncApplePhotosNow(silent: true, forceFull: false)
        }
    }

    /// Manually starts or resumes throttled background dominant-color palette extraction for missing
    /// Apple Photos assets (strictly `allowNetwork = false`, zero iCloud download storms).
    func triggerApplePhotosPaletteBackfillNow() {
        guard let lib = libHandle, isApplePhotosLibrary else { return }
        let auth = ApplePhotosBridge.shared.currentAuthState(forceRefresh: true)
        applePhotosAuthState = auth
        guard auth.canReadLibrary else {
            showToast(
                TroveL10n.t("apple_photos.err.permission_required", fallback: "请在「系统设置 → 隐私与安全性 → 照片」中授予 Trove 访问权限"),
                severity: .warning
            )
            return
        }
        applePhotosPaletteCoordinator.bindIfNeeded(appState: self, lib: lib)
        applePhotosPaletteCoordinator.startBackfillIfNeeded(appState: self, userInitiated: true)
    }

    /// Manually (`forceFull: true`) or reactively (`forceFull: false`, O(Δ) via `PHPersistentChangeToken`)
    /// re-sync Apple Photos metadata (albums, new photos, edits, removals).
    func syncApplePhotosNow(silent: Bool = false, forceFull: Bool = false) async {
        guard let lib = libHandle, isApplePhotosLibrary else { return }
        let auth = ApplePhotosBridge.shared.currentAuthState(forceRefresh: true)
        applePhotosAuthState = auth
        guard auth.canReadLibrary else {
            cloudSyncState = .offlineOrPaused(
                TroveL10n.t("apple_photos.sync.auth_required", fallback: "需要「照片」访问权限")
            )
            if !silent {
                showToast(
                    TroveL10n.t("apple_photos.err.permission_required", fallback: "请在「系统设置 → 隐私与安全性 → 照片」中授予 Trove 访问权限"),
                    severity: .warning
                )
            }
            return
        }
        let outcome = await applePhotosSync.syncCatalog(
            lib: lib,
            writeQueue: writeQueue,
            displayName: libraryName.isEmpty ? "Apple 照片" : libraryName,
            forceFull: forceFull
        )
        guard libHandle === lib else { return }
        applyApplePhotosSyncOutcome(outcome, lib: lib, silent: silent)
    }

    func applyApplePhotosSyncOutcome(_ outcome: ApplePhotosSyncOutcome, lib: TroveLibraryHandle, silent: Bool) {
        guard outcome.ok else {
            if !silent, let err = outcome.errorMessage {
                showToast(err, severity: .error)
            }
            return
        }

        isICloudLibrary = true
        cloudProviderName = "iCloud Photos"
        cloudSyncState = .idleSynced
        applePhotosPaletteCoordinator.bindIfNeeded(appState: self, lib: lib)

        // Fast no-op path: PhotoKit token showed zero changes since last sync.
        // Skip wall reload, summary rebuild, and L0 bake to keep launch completely silent & instant,
        // while still allowing throttled background palette backfill if existing catalog lacks palettes.
        guard outcome.didChange else {
            TroveDiagnostics.shared.log(
                String(format: "[ApplePhotos] Incremental sync no-op (0 changes, %.1f ms).", outcome.elapsedMs),
                level: .info,
                category: .library
            )
            if !isSafeModeActive && applePhotosAuthState.canReadLibrary {
                applePhotosPaletteCoordinator.startBackfillIfNeeded(appState: self, userInitiated: false)
            }
            return
        }

        if !outcome.wasIncremental {
            applePhotosAdjustedIds = outcome.adjustedItemIds

            var nextResidency: [String: CloudItemResidency] = [:]
            nextResidency.reserveCapacity(outcome.evictedItemIds.count)
            for iid in outcome.evictedItemIds {
                nextResidency[iid] = .cloudOnly(bytes: outcome.itemSizesById[iid] ?? 0)
            }
            cloudItemResidencyById = nextResidency
            cloudOnlyCount = outcome.cloudOnlyCount
        } else {
            cloudOnlyCount = outcome.cloudOnlyCount
        }

        if !outcome.insertedOrUpdatedItemIds.isEmpty {
            applePhotosPaletteCoordinator.invalidateItems(outcome.insertedOrUpdatedItemIds)
        }

        mediaPipeline?.rebindItemIndices(lib: lib)
        refreshSummary()
        runQueryAndLayout()
        loadPrimaryInspector()
        refreshApplePhotosResidencyFromStore()

        if !isSafeModeActive {
            if outcome.wasIncremental
                && !outcome.insertedOrUpdatedItemIds.isEmpty
                && outcome.insertedOrUpdatedItemIds.count <= 500
            {
                scheduleL0BakeForItems(lib: lib, itemIds: outcome.insertedOrUpdatedItemIds)
            } else {
                scheduleInitialL0Bake(lib: lib, layout: layoutHandle)
            }
            if !outcome.insertedOrUpdatedItemIds.isEmpty {
                TroveBackgroundScheduler.shared.enqueuePostIngestWork(
                    appState: self,
                    itemIds: outcome.insertedOrUpdatedItemIds,
                    queue: backgroundAIQueue,
                    reason: "apple_photos_delta"
                )
            }
            if applePhotosAuthState.canReadLibrary {
                applePhotosPaletteCoordinator.startBackfillIfNeeded(appState: self, userInitiated: false)
            }
        }

        if !silent {
            let secs = String(format: "%.1f", outcome.elapsedMs / 1000.0)
            showToast(
                String(
                    format: TroveL10n.t(
                        "apple_photos.sync.done_toast",
                        fallback: "已同步 Apple 照片 %d 项（本机 %d · 仅云端 %d · %@s，零重复下载）"
                    ),
                    outcome.totalAssets,
                    outcome.localCount,
                    outcome.cloudOnlyCount,
                    secs
                )
            )
        }
    }

    /// Populate cloud-only residency map & adjusted-asset set from SQLite without touching PhotoKit network.
    func refreshApplePhotosResidencyFromStore() {
        guard let lib = libHandle, isApplePhotosLibrary else { return }
        let pathSnap = libraryPath
        Task.detached(priority: .utility) {
            let state = lib.workflowGet(section: "apple_photos_state")
            let data = state?["data"] as? [String: Any]
            let evictedCount = (data?["evictedCount"] as? NSNumber)?.intValue ?? 0
            let evictedBytes = (data?["evictedBytes"] as? NSNumber)?.int64Value ?? 0
            let localCount = (data?["localCount"] as? NSNumber)?.intValue ?? 0
            let localBytes = (data?["localBytes"] as? NSNumber)?.int64Value ?? 0
            let evictedIds = (data?["evictedItemIds"] as? [String]) ?? []
            let adjustedIds = (data?["adjustedItemIds"] as? [String]) ?? []

            await MainActor.run { [weak self] in
                guard let self, self.libHandle === lib, self.libraryPath == pathSnap else { return }
                let prevAuth = self.applePhotosAuthState
                let auth = ApplePhotosBridge.shared.currentAuthState(forceRefresh: true)
                self.applePhotosAuthState = auth
                let justRestoredAuth = !prevAuth.canReadLibrary && auth.canReadLibrary

                self.applePhotosAdjustedIds = Set(adjustedIds)
                var nextMap = self.cloudItemResidencyById
                let evictedSet = Set(evictedIds)
                for (iid, prev) in nextMap {
                    if case .cloudOnly = prev, !evictedSet.contains(iid) {
                        nextMap.removeValue(forKey: iid)
                    }
                }
                for iid in evictedIds {
                    if case .downloading = nextMap[iid] { continue }
                    let bytes: Int64 = {
                        if let idx = self.itemIndex(forItemId: iid),
                           let sz = lib.itemBrief(itemIdx: idx)?.size, sz > 0
                        {
                            return Int64(sz)
                        }
                        return 0
                    }()
                    nextMap[iid] = .cloudOnly(bytes: bytes)
                }
                self.cloudItemResidencyById = nextMap
                self.cloudOnlyCount = evictedCount
                self.isICloudLibrary = true
                self.cloudProviderName = "iCloud Photos"
                self.cloudSyncState = auth.canReadLibrary
                    ? .idleSynced
                    : .offlineOrPaused(
                        TroveL10n.t("apple_photos.sync.auth_required", fallback: "需要「照片」访问权限")
                    )
                self.cloudStorageSummary = CloudStorageSummary(
                    isCloudLibrary: true,
                    cloudProviderName: "iCloud Photos",
                    isAccountAvailable: auth.canReadLibrary,
                    localItemCount: localCount,
                    localBytes: localBytes,
                    cloudOnlyItemCount: evictedCount,
                    cloudOnlyBytes: evictedBytes,
                    downloadingItemCount: self.cloudItemResidencyById.values.filter { $0.isDownloading }.count,
                    uploadingItemCount: 0,
                    conflictCount: 0,
                    lightweightPreviewBytes: 0,
                    lastSyncedAt: self.applePhotosSync.lastSyncDate
                )
                if justRestoredAuth {
                    self.handleApplePhotosAuthorizationRestored(lib: lib)
                } else {
                    if auth.canReadLibrary {
                        self.applePhotosPaletteCoordinator.bindIfNeeded(appState: self, lib: lib)
                        if !self.isApplePhotosPaletteBackfilling {
                            let targetLib = lib
                            Task { @MainActor [weak self, weak targetLib] in
                                guard let self, let targetLib, self.libHandle === targetLib else { return }
                                _ = await self.applePhotosPaletteCoordinator.refreshMissingCountOnly(appState: self, lib: targetLib)
                            }
                        }
                    }
                    self.wallView?.requestRender()
                    self.listView?.syncState()
                }
            }
        }
    }

    // MARK: - Explicit On-Demand PhotoKit Hydration (Zero Silent Downloads)

    @discardableResult
    func hydrateApplePhotosItem(
        id: String,
        localId: String,
        version: ApplePhotosVersionMode = .edited
    ) async -> Bool {
        guard let lib = libHandle else { return false }
        cloudItemResidencyById[id] = .downloading(progress: 0.02)
        cloudSyncState = .transferring(activeDownloads: 1, activeUploads: 0)
        wallView?.requestRender()
        listView?.syncState()

        let result = await ApplePhotosBridge.shared.hydrateAsset(
            localIdentifier: localId,
            version: version
        ) { [weak self] prog in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cloudItemResidencyById[id] = .downloading(progress: prog)
                self.wallView?.requestRender()
                self.listView?.syncState()
            }
        }

        guard libHandle === lib else { return result.succeeded }

        if result.succeeded {
            cloudItemResidencyById[id] = .downloadedSynced
            cloudOnlyCount = max(0, cloudOnlyCount - 1)
            let wq = writeQueue
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                wq.async {
                    var itemPayload: [String: Any] = [
                        "id": id,
                        "isCloudOnly": false,
                    ]
                    if result.sizeBytes > 0 {
                        itemPayload["sizeBytes"] = result.sizeBytes
                    }
                    _ = lib.workflowMutate(
                        op: "apple_photos.set_cloud_status",
                        payload: ["items": [itemPayload]]
                    )
                    cont.resume()
                }
            }
            mediaPipeline?.invalidateItem(itemId: id)
            scheduleL0BakeForItems(lib: lib, itemIds: [id])
            if !isSafeModeActive {
                Task { @MainActor [weak self, weak lib] in
                    guard let self, let lib, self.libHandle === lib else { return }
                    await self.applePhotosPaletteCoordinator.extractAndPersistSingleItem(
                        itemId: id,
                        localId: localId,
                        lib: lib,
                        writeQueue: self.writeQueue,
                        appState: self
                    )
                }
                backgroundAIQueue.notifyItemDecodedOpportunistically(itemId: id, appState: self)
                TroveBackgroundScheduler.shared.enqueuePostIngestWork(
                    appState: self,
                    itemIds: [id],
                    queue: backgroundAIQueue,
                    reason: "apple_photos_hydrate"
                )
            }
            if let idx = itemIndex(forItemId: id), primarySelectedIndex == idx {
                loadPrimaryInspector()
            }
            refreshApplePhotosResidencyFromStore()
            wallView?.requestRender()
            listView?.syncState()
            return true
        } else {
            let bytes = itemIndex(forItemId: id).flatMap { lib.itemBrief(itemIdx: $0)?.size }.map { Int64($0) } ?? 0
            cloudItemResidencyById[id] = .cloudOnly(bytes: bytes)
            cloudSyncState = .idleSynced
            wallView?.requestRender()
            listView?.syncState()
            showToast(
                TroveL10n.t("apple_photos.hydrate.failed", fallback: "从 iCloud 照片下载原片失败，请检查网络连接"),
                severity: .warning
            )
            return false
        }
    }

    @discardableResult
    func hydrateApplePhotosItems(
        targets: [(id: String, localId: String)],
        version: ApplePhotosVersionMode = .edited
    ) async -> (succeeded: Int, failed: Int) {
        guard !targets.isEmpty else { return (0, 0) }
        showToast(
            String(
                format: TroveL10n.t("apple_photos.hydrate.batch_start", fallback: "正在从 iCloud 照片按需下载 %d 项原片…"),
                targets.count
            )
        )
        var okCount = 0
        var failCount = 0
        for t in targets {
            let ok = await hydrateApplePhotosItem(id: t.id, localId: t.localId, version: version)
            if ok { okCount += 1 } else { failCount += 1 }
        }
        return (okCount, failCount)
    }

    // MARK: - Apple Photos Export 2.0 (Supports Edited vs. Original Version)

    func exportApplePhotosItems(
        ids: [String],
        request: ExportTransformRequest,
        stripEXIF: Bool? = nil,
        stripGPS: Bool? = nil,
        stripAIPrompt: Bool? = nil,
        privacyPolicy: ExportPrivacyPolicy = .allowUnstripped,
        overwriteExisting: Bool = false,
        prepared: [BackgroundExportJobItem]? = nil,
        onProgress: (@MainActor (Int, Int, String) -> Void)? = nil
    ) async -> ExportTransformResult? {
        guard let lib = libHandle, !ids.isEmpty else { return nil }
        let outDir = request.outDir.standardizedFileURL
        do {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        } catch {
            showToast("无法创建导出目录：\(error.localizedDescription)", severity: .error)
            return nil
        }

        let stagingRoot = TrovePaths.applePhotosStagingDir()
            .appendingPathComponent("export-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stagingRoot) }

        let effStripEXIF = stripEXIF ?? request.stripMetadata
        let effStripGPS = stripGPS ?? request.stripMetadata
        let effStripAI = stripAIPrompt ?? request.stripMetadata
        let anyPrivacy = effStripEXIF || effStripGPS || effStripAI
        let colorProfile = ExportColorProfileOption(rawValue: request.colorProfile) ?? .preserve
        let sources = DeliveryManifest.Sources(self, lib: lib)
        var page = ExportPlanPage.empty

        var exportedCount = 0
        var failedCount = 0
        var skippedCount = 0
        var skippedPrivacyCount = 0
        var webpPngFallbackCount = 0
        var totalBytes: UInt64 = 0
        var exportedFiles: [String] = []
        var exportedItems: [ExportedItemEntry] = []
        var errors: [String] = []
        var notes: [String] = []
        let total = ids.count

        for (seqOffset, iid) in ids.enumerated() {
            if Task.isCancelled || libHandle !== lib {
                errors.append(TroveL10n.t("export.err.cancelled_rem", fallback: "已取消剩余导出任务"))
                break
            }

            let job: BackgroundExportJobItem
            if let prepared {
                job = prepared[seqOffset]
            } else {
                if seqOffset % SelectionPageRequest.pageSize == 0 {
                    let upper = min(total, seqOffset + SelectionPageRequest.pageSize)
                    let entries = (seqOffset..<upper).map { ExportPlanEntry(id: ids[$0], sequence: $0 + 1) }
                    do {
                        page = try await Task.detached(priority: .userInitiated) {
                            try lib.exportPlan(entries: entries, revision: sources.revision, hidden: sources.hidden,
                                               format: request.format, template: request.filenameTemplate,
                                               preserveFolders: request.preserveFolders)
                        }.value
                    } catch {
                        errors.append(error.localizedDescription)
                        failedCount += total - seqOffset
                        break
                    }
                    guard !Task.isCancelled, sources.isCurrent(in: self, lib: lib) else { break }
                }
                guard let source = page.rows[iid] else {
                    failedCount += 1
                    errors.append(TroveL10n.t("delivery.unavailable", fallback: "未找到可导出的素材"))
                    continue
                }
                job = BackgroundExportJobItem(id: iid, sequence: seqOffset + 1, source: source)
            }
            guard !VaultCacheGate.shared.isLockedVaultAsset(itemId: iid, libraryPath: libraryPath),
                  let localId = ApplePhotosURI.localIdentifier(from: job.srcPath) else {
                failedCount += 1
                errors.append(TroveL10n.t("delivery.unavailable", fallback: "未找到可导出的素材"))
                onProgress?(seqOffset + 1, total, iid)
                continue
            }
            let displayLabel = job.stem
            onProgress?(seqOffset, total, displayLabel)
            if anyPrivacy && privacyPolicy == .skipUnsupported && TroveFormat.isVideoExt(job.origExt) {
                skippedCount += 1
                skippedPrivacyCount += 1
                onProgress?(seqOffset + 1, total, displayLabel)
                continue
            }

            let targetDir = job.subfolderComponents.reduce(outDir) { $0.appendingPathComponent($1, isDirectory: true) }
            if !job.subfolderComponents.isEmpty {
                guard ImportPipelineController.isSameOrInsideLibrary(targetDir, libraryPath: outDir.path) else {
                    failedCount += 1
                    errors.append(TroveL10n.t("delivery.target", fallback: "目标目录不可写或不可用，请另选目录"))
                    continue
                }
                do {
                    try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                } catch {
                    failedCount += 1
                    errors.append(error.localizedDescription)
                    continue
                }
            }
            let matRes = await ApplePhotosBridge.shared.materializeToDirectory(
                localIdentifier: localId,
                destDir: stagingRoot,
                version: request.applePhotosVersion,
                allowNetwork: true
            ) { [weak self] prog in
                Task { @MainActor [weak self] in
                    guard let self, self.libHandle === lib else { return }
                    self.cloudItemResidencyById[iid] = .downloading(progress: prog)
                }
            }

            if Task.isCancelled || libHandle !== lib {
                errors.append(TroveL10n.t("export.err.cancelled_rem", fallback: "已取消剩余导出任务"))
                break
            }

            if VaultCacheGate.shared.isLockedVaultAsset(itemId: iid, libraryPath: libraryPath) {
                failedCount += 1
                errors.append(TroveL10n.t("delivery.locked", fallback: "素材受隐私保险库保护，请先解锁"))
                continue
            }
            switch matRes {
            case .failure(let err):
                failedCount += 1
                errors.append("\(iid) · \(err.localizedDescription)")
            case .success(let stagedURL):
                cloudItemResidencyById[iid] = .downloadedSynced
                let stagedExt = stagedURL.pathExtension.lowercased()
                let isUnscrubbable = !BackgroundExportController.isScrubbable(ext: stagedExt, format: request.format)
                if anyPrivacy && isUnscrubbable && privacyPolicy != .allowUnstripped {
                    skippedCount += 1
                    skippedPrivacyCount += 1
                    onProgress?(seqOffset + 1, total, displayLabel)
                    continue
                }
                do {
                    let out = try await Task.detached(priority: .userInitiated) {
                        try Self.exportStagedApplePhotosFile(
                            stagedURL: stagedURL,
                            targetDir: targetDir,
                            stem: job.stem,
                            request: request,
                            colorProfile: colorProfile,
                            stripEXIF: effStripEXIF,
                            stripGPS: effStripGPS,
                            stripAI: effStripAI,
                            overwriteExisting: overwriteExisting
                        )
                    }.value
                    let attrs = try? FileManager.default.attributesOfItem(atPath: out.url.path)
                    let bytes = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
                    totalBytes += bytes
                    exportedFiles.append(out.url.path)
                    exportedItems.append(ExportedItemEntry(
                        id: iid,
                        name: out.url.lastPathComponent,
                        targetPath: out.url.path,
                        bytes: bytes,
                        mode: out.mode,
                        srcWidth: job.srcW,
                        srcHeight: job.srcH,
                        dstWidth: out.dstWidth,
                        dstHeight: out.dstHeight
                    ))
                    exportedCount += 1
                    if out.usedWebpPngFallback {
                        webpPngFallbackCount += 1
                    }
                } catch {
                    failedCount += 1
                    errors.append("\(iid) · \(error.localizedDescription)")
                }
            }
            onProgress?(seqOffset + 1, total, displayLabel)
        }

        if webpPngFallbackCount > 0 {
            notes.append("macOS ImageIO 未内置 WebP 编码器，\(webpPngFallbackCount) 张 Apple 照片已回退导出为无损 PNG 格式")
        }
        if skippedPrivacyCount > 0 {
            notes.append(TroveL10n.f("export.note.skipped_privacy", fallback: "已按隐私策略跳过 %d 个不可脱敏原文件", skippedPrivacyCount))
        }

        let result = ExportTransformResult(
            exportedCount: exportedCount,
            failedCount: failedCount,
            skippedCount: skippedCount,
            totalBytes: totalBytes,
            outDir: outDir.path,
            files: exportedFiles,
            items: exportedItems,
            errors: errors,
            notes: notes
        )
        if prepared != nil { return result }
        if exportedCount > 0 && failedCount == 0 {
            showToast("已导出 \(exportedCount) 项 Apple 照片（\(request.applePhotosVersion.shortLabel) · \(TroveFormat.bytesU64(totalBytes))）")
        } else if exportedCount > 0 {
            showToast("已导出 \(exportedCount) 项，失败 \(failedCount) 项", severity: .warning)
        } else if let first = errors.first {
            showToast("导出失败：\(first)", severity: .error)
        }
        refreshApplePhotosResidencyFromStore()
        return result
    }

    private struct ApplePhotosStagedExportOutput: Sendable {
        let url: URL
        let mode: String
        let dstWidth: Int
        let dstHeight: Int
        let usedWebpPngFallback: Bool
    }

    private nonisolated static func exportStagedApplePhotosFile(
        stagedURL: URL,
        targetDir: URL,
        stem: String,
        request: ExportTransformRequest,
        colorProfile: ExportColorProfileOption,
        stripEXIF: Bool,
        stripGPS: Bool,
        stripAI: Bool,
        overwriteExisting: Bool
    ) throws -> ApplePhotosStagedExportOutput {
        let fm = FileManager.default
        let srcExt = stagedURL.pathExtension.lowercased()
        let isVideo = TroveFormat.isVideoExt(srcExt)
        let anyPrivacy = stripEXIF || stripGPS || stripAI

        let canReencode = !isVideo && BackgroundExportController.isScrubbable(ext: srcExt, format: request.format)
        let needsRasterTransform = canReencode && (
            request.format != .original
                || request.maxSize != nil
                || anyPrivacy
                || colorProfile != .preserve
        )

        if !needsRasterTransform {
            let dst = BackgroundExportController.uniqueDestinationURL(
                in: targetDir,
                stem: stem,
                ext: srcExt.isEmpty ? "bin" : srcExt,
                overwrite: overwriteExisting
            )
            if overwriteExisting && fm.fileExists(atPath: dst.path) {
                try fm.removeItem(at: dst)
            }
            try fm.copyItem(at: stagedURL, to: dst)
            return ApplePhotosStagedExportOutput(url: dst, mode: "original", dstWidth: 0, dstHeight: 0, usedWebpPngFallback: false)
        }

        var targetUTType: UTType
        var targetExt: String
        switch request.format {
        case .jpeg:
            targetUTType = .jpeg
            targetExt = "jpg"
        case .png:
            targetUTType = .png
            targetExt = "png"
        case .heic:
            targetUTType = .heic
            targetExt = "heic"
        case .webp:
            targetUTType = .webP
            targetExt = "webp"
        case .original:
            // Preserve the original image format (PNG/HEIC/TIFF/JPEG) instead of silently transcoding to JPEG!
            switch srcExt {
            case "png":
                targetUTType = .png
                targetExt = "png"
            case "heic", "heif":
                targetUTType = .heic
                targetExt = srcExt
            case "tif", "tiff":
                targetUTType = .tiff
                targetExt = srcExt
            case "bmp":
                targetUTType = .bmp
                targetExt = "bmp"
            case "jpg", "jpeg":
                targetUTType = .jpeg
                targetExt = srcExt
            default:
                if let ut = UTType(filenameExtension: srcExt), ut.conforms(to: .image) {
                    targetUTType = ut
                    targetExt = srcExt
                } else {
                    targetUTType = .jpeg
                    targetExt = "jpg"
                }
            }
        }

        let maxPx = request.maxSize ?? 0
        guard var cg = (maxPx > 0
            ? MediaImageDecoder.loadCGImage(at: stagedURL, maxPixelSize: maxPx)
            : MediaImageDecoder.decodeFullResolutionCGImage(atPath: stagedURL.path))
        else {
            throw NSError(domain: "TroveApplePhotosExport", code: 1, userInfo: [NSLocalizedDescriptionKey: TroveL10n.t("delivery.invalidImage", fallback: "图像无法解码，请修复文件后重试")])
        }

        cg = BackgroundExportController.convertColorSpace(cg, to: colorProfile)

        let rawMeta: [CFString: Any]? = {
            guard let src = CGImageSourceCreateWithURL(stagedURL as CFURL, nil) else { return nil }
            return CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        }()
        var props = BackgroundExportController.filteredExportMetadata(
            from: rawMeta,
            stripEXIF: stripEXIF,
            stripGPS: stripGPS,
            stripAI: stripAI
        )

        var usedWebpPngFallback = false
        var dst = BackgroundExportController.uniqueDestinationURL(in: targetDir, stem: stem, ext: targetExt, overwrite: overwriteExisting)
        if overwriteExisting && fm.fileExists(atPath: dst.path) {
            try? fm.removeItem(at: dst)
        }
        var dest = CGImageDestinationCreateWithURL(dst as CFURL, targetUTType.identifier as CFString, 1, nil)
        if dest == nil && targetExt == "webp" {
            // Consistent lossless PNG fallback matching Swift Export pipeline + explicit warning note.
            targetUTType = .png
            targetExt = "png"
            dst = BackgroundExportController.uniqueDestinationURL(in: targetDir, stem: stem, ext: targetExt, overwrite: overwriteExisting)
            if overwriteExisting && fm.fileExists(atPath: dst.path) {
                try? fm.removeItem(at: dst)
            }
            dest = CGImageDestinationCreateWithURL(dst as CFURL, targetUTType.identifier as CFString, 1, nil)
            usedWebpPngFallback = (dest != nil)
        }
        guard let imageDest = dest else {
            throw NSError(domain: "TroveApplePhotosExport", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法创建目标图像文件（\(targetExt)）"])
        }
        if targetExt == "jpg" || targetExt == "jpeg" || targetExt == "heic" || targetExt == "heif" || targetExt == "webp" {
            props[kCGImageDestinationLossyCompressionQuality] = Double(max(1, min(100, request.quality))) / 100.0
        }
        CGImageDestinationAddImage(imageDest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(imageDest) else {
            try? fm.removeItem(at: dst)
            throw NSError(domain: "TroveApplePhotosExport", code: 3, userInfo: [NSLocalizedDescriptionKey: "写入导出图像失败"])
        }
        return ApplePhotosStagedExportOutput(
            url: dst,
            mode: usedWebpPngFallback ? "png_fallback" : "transcode",
            dstWidth: cg.width,
            dstHeight: cg.height,
            usedWebpPngFallback: usedWebpPngFallback
        )
    }

    // MARK: - Phase 2: Selective Album Import into Existing Managed `.trovelib`

    struct ApplePhotosSelectiveImportResult: Sendable {
        let importedCount: Int
        let skippedCloudCount: Int
        let skippedDuplicateCount: Int
        let failedCount: Int
    }

    /// Imports selected Apple Photos albums into the currently open managed `.trovelib` library.
    ///
    /// - Defaults to `allowCloudDownload = false` so iCloud-only photos are skipped cleanly without
    ///   triggering surprise network downloads unless the user explicitly enables it.
    /// - Tracks imported `PHAsset.localIdentifier`s in `STATE_DIR` per library so re-running the
    ///   import skips already-imported photos automatically.
    /// Returns how many Apple Photos asset IDs are recorded in the duplicate-prevention ledger for the current library.
    func applePhotosImportedLedgerCount() -> Int {
        guard !libraryPath.isEmpty else { return 0 }
        let libKey = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
        let ledgerURL = TrovePaths.stateRoot()
            .appendingPathComponent("apple-photos/imported-\(libKey).json")
        guard let data = try? Data(contentsOf: ledgerURL),
              let arr = try? JSONDecoder().decode([String].self, from: data)
        else { return 0 }
        return arr.count
    }

    /// Clears the Apple Photos selective-import duplicate-prevention ledger for the current library
    /// so previously imported photos can be re-imported on demand.
    @discardableResult
    func resetApplePhotosImportLedger() -> Bool {
        guard !libraryPath.isEmpty else { return false }
        let libKey = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
        let ledgerURL = TrovePaths.stateRoot()
            .appendingPathComponent("apple-photos/imported-\(libKey).json")
        guard FileManager.default.fileExists(atPath: ledgerURL.path) else { return false }
        do {
            try FileManager.default.removeItem(at: ledgerURL)
            showToast("已清空 Apple 照片导入去重记录，后续可重新导入已导入过的照片", severity: .success)
            return true
        } catch {
            showToast("清空导入去重记录失败：\(error.localizedDescription)", severity: .warning)
            return false
        }
    }

    func importAlbumsFromApplePhotosToCurrentLibrary(
        albumLocalIds: [String],
        targetFolderId: String?,
        version: ApplePhotosVersionMode = .edited,
        allowCloudDownload: Bool = false,
        allowReimportDuplicates: Bool = false,
        progressHandler: @escaping @MainActor (Int, Int, String) -> Void
    ) async -> ApplePhotosSelectiveImportResult {
        guard let lib = libHandle, libraryKind == .troveManaged, !isApplePhotosLibrary else {
            showToast(
                TroveL10n.t("apple_photos.import.need_managed", fallback: "请先打开一个 .trovelib 原生库后再从 Apple 照片导入"),
                severity: .warning
            )
            return ApplePhotosSelectiveImportResult(importedCount: 0, skippedCloudCount: 0, skippedDuplicateCount: 0, failedCount: 0)
        }
        guard guardWritableForLibraryMutation() else {
            return ApplePhotosSelectiveImportResult(importedCount: 0, skippedCloudCount: 0, skippedDuplicateCount: 0, failedCount: 0)
        }

        let libKey = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
        let ledgerURL = TrovePaths.stateRoot()
            .appendingPathComponent("apple-photos/imported-\(libKey).json")
        var importedLedger: Set<String> = {
            guard let data = try? Data(contentsOf: ledgerURL),
                  let arr = try? JSONDecoder().decode([String].self, from: data)
            else { return [] }
            return Set(arr)
        }()

        let candidates: [ApplePhotosScannedAsset] = await Task.detached(priority: .userInitiated) {
            ApplePhotosBridge.shared.fetchAssetSnapshots(inCollectionLocalIds: albumLocalIds)
        }.value

        var skippedCloud = 0
        var skippedDup = 0
        var failed = 0
        var eligible: [ApplePhotosScannedAsset] = []
        eligible.reserveCapacity(candidates.count)

        for item in candidates {
            if !allowReimportDuplicates && importedLedger.contains(item.localId) {
                skippedDup += 1
                continue
            }
            if item.isCloudOnly && !allowCloudDownload {
                skippedCloud += 1
                continue
            }
            eligible.append(item)
        }

        guard !eligible.isEmpty else {
            return ApplePhotosSelectiveImportResult(
                importedCount: 0,
                skippedCloudCount: skippedCloud,
                skippedDuplicateCount: skippedDup,
                failedCount: 0
            )
        }

        let stageDir = TrovePaths.applePhotosStagingDir()
            .appendingPathComponent("import-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stageDir) }

        var stagedPairs: [(localId: String, fileURL: URL)] = []
        for (i, item) in eligible.enumerated() {
            if Task.isCancelled { break }
            progressHandler(i + 1, eligible.count, item.name)
            let res = await ApplePhotosBridge.shared.materializeToDirectory(
                localIdentifier: item.localId,
                destDir: stageDir,
                version: version,
                allowNetwork: allowCloudDownload
            )
            if Task.isCancelled { break }
            switch res {
            case .success(let url):
                stagedPairs.append((item.localId, url))
            case .failure(let err):
                if case .cloudOnlyDownloadDisabled = err {
                    skippedCloud += 1
                } else {
                    failed += 1
                }
            }
        }

        guard !Task.isCancelled, !stagedPairs.isEmpty else {
            return ApplePhotosSelectiveImportResult(
                importedCount: 0,
                skippedCloudCount: skippedCloud,
                skippedDuplicateCount: skippedDup,
                failedCount: failed
            )
        }

        // Import materialized files via existing Rust `import.files` action on writeQueue.
        let filePaths = stagedPairs.map { $0.fileURL.path }
        let wq = writeQueue
        let jdir = journalDir
        let importOutcome: (ok: Bool, importedIds: [String]) = await withCheckedContinuation { cont in
            wq.async {
                let preIds = Set(lib.allItemIds())
                var params: [String: Any] = ["paths": filePaths]
                if let fid = targetFolderId, !fid.isEmpty {
                    params["folderId"] = fid
                }
                let raw = lib.runAction(name: "import.files", params: params, dryRun: false, journalDir: jdir)
                let ok = (raw?["status"] as? String) == "success"
                let importedIds: [String] = ok
                    ? lib.allItemIds().filter { !preIds.contains($0) }
                    : []
                cont.resume(returning: (ok, importedIds))
            }
        }
        let importOK = importOutcome.ok

        let importedCount = importOK ? stagedPairs.count : 0
        if importOK {
            for pair in stagedPairs {
                importedLedger.insert(pair.localId)
            }
            try? FileManager.default.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let encoded = try? JSONEncoder().encode(Array(importedLedger).sorted()) {
                try? encoded.write(to: ledgerURL, options: .atomic)
            }
            mediaPipeline?.rebindItemIndices(lib: lib)
            refreshSummary()
            runQueryAndLayout()
            loadPrimaryInspector()
            if !importOutcome.importedIds.isEmpty {
                scheduleL0BakeForItems(lib: lib, itemIds: importOutcome.importedIds)
                if !isSafeModeActive {
                    TroveBackgroundScheduler.shared.enqueuePostIngestWork(
                        appState: self,
                        itemIds: importOutcome.importedIds,
                        queue: backgroundAIQueue,
                        reason: "apple_photos_import"
                    )
                }
            }
            showToast(
                String(
                    format: TroveL10n.t("apple_photos.import.done_toast", fallback: "已从 Apple 照片导入 %d 项（跳过云端 %d · 跳过重复 %d）"),
                    importedCount,
                    skippedCloud,
                    skippedDup
                )
            )
        } else {
            failed += stagedPairs.count
        }

        return ApplePhotosSelectiveImportResult(
            importedCount: importedCount,
            skippedCloudCount: skippedCloud,
            skippedDuplicateCount: skippedDup,
            failedCount: failed
        )
    }
}
