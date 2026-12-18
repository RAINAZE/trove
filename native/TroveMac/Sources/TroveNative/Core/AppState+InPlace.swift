import AppKit
import Foundation

extension AppState {
    // MARK: - In-Place Mount Path Validation & Mounting

    /// Validates whether `rawPath` is safe to mount as an In-Place folder library.
    /// Strictly blocks system roots (`/`, `/System`, `/Applications`, exact `$HOME` root, etc.)
    /// and identifies existing `.trovelib` / Eagle `.library` bundles so the wizard can guide opening/migrating.
    nonisolated static func validateInPlaceMountPath(_ rawPath: String) -> InPlaceMountPathValidation {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .invalid("请选择要挂载的本地文件夹")
        }

        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return .invalid("所选路径不存在或不是文件夹")
        }

        // Detect existing Trove `.trovelib` or Eagle `.library` first so UI can guide opening/migrating.
        let extLow = url.pathExtension.lowercased()
        let hasManifest = fm.fileExists(atPath: url.appendingPathComponent("manifest.json").path)
        let hasCatalog = fm.fileExists(atPath: url.appendingPathComponent("catalog.sqlite").path)
        if (extLow == "trovelib" && (hasManifest || hasCatalog)) || (hasManifest && hasCatalog) {
            return .existingLibrary(kind: .troveManaged, path: url.path)
        }
        var imagesIsDir: ObjCBool = false
        if fm.fileExists(atPath: url.appendingPathComponent("images").path, isDirectory: &imagesIsDir),
           imagesIsDir.boolValue,
           fm.fileExists(atPath: url.appendingPathComponent("metadata.json").path)
        {
            return .existingLibrary(kind: .eagleLegacy, path: url.path)
        }

        if ImportPipelineController.isPackageDirectory(url) {
            return .invalid("不支持将应用程序或 macOS 软件包作为原位目录挂载")
        }

        func norm(_ p: String) -> String {
            let nfc = p.precomposedStringWithCanonicalMapping
            if nfc.count > 1 && nfc.hasSuffix("/") {
                return String(nfc.dropLast())
            }
            return nfc
        }

        let std = norm(url.path)
        let canon = ImportPipelineController.canonicalNormalizedPath(url)
        let homeURL = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL
        let homeStd = norm(homeURL.path)
        let homeCanon = ImportPipelineController.canonicalNormalizedPath(homeURL)

        if std == "/" || canon == "/" {
            return .forbiddenSystemDirectory("不允许挂载系统根目录（/），请选择具体的项目或素材文件夹")
        }
        if std == "/System" || std.hasPrefix("/System/")
            || canon == "/System" || canon.hasPrefix("/System/")
        {
            return .forbiddenSystemDirectory("不允许挂载 macOS 系统目录（/System）")
        }
        if std == "/Applications" || std.hasPrefix("/Applications/")
            || canon == "/Applications" || canon.hasPrefix("/Applications/")
        {
            return .forbiddenSystemDirectory("不允许挂载应用程序目录（/Applications）")
        }
        if std == homeStd || canon == homeCanon {
            return .forbiddenSystemDirectory("不允许直接挂载用户主目录根路径（~），请选择其中的具体素材子目录")
        }

        let forbiddenPrefixes = ["/usr", "/bin", "/sbin", "/dev", "/etc", "/private/etc", "/cores"]
        for prefix in forbiddenPrefixes {
            if std == prefix || std.hasPrefix(prefix + "/")
                || canon == prefix || canon.hasPrefix(prefix + "/")
            {
                return .forbiddenSystemDirectory("不允许挂载受保护的系统目录（\(prefix)）")
            }
        }

        let forbiddenExactRoots: Set<String> = [
            "/Library",
            "/Volumes",
            "/private",
            "/var",
            "/private/var",
            homeStd + "/Library",
            homeCanon + "/Library",
            homeStd + "/Library/Mobile Documents",
            homeCanon + "/Library/Mobile Documents",
        ]
        if forbiddenExactRoots.contains(std) || forbiddenExactRoots.contains(canon) {
            return .forbiddenSystemDirectory("不允许直接挂载系统根目录（\(std)），请选择具体的工作或素材目录")
        }

        // Detect already-mounted In-Place directories so the wizard shows the open-existing guidance card
        // instead of re-mounting and duplicating a fresh scan flow.
        let stateRoot = TrovePaths.stateRoot()
        if hasRegisteredInPlaceCatalog(for: url, stateRoot: stateRoot) {
            return .existingLibrary(kind: .inPlaceFolder, path: url.path)
        }
        if let probe = TroveLibraryHandle.probeLibrary(path: url.path, stateDir: stateRoot.path),
           probe.kind == .inPlaceFolder
        {
            return .existingLibrary(kind: .inPlaceFolder, path: url.path)
        }

        return .valid(normalizedPath: url.path)
    }

    @discardableResult
    func mountInPlaceFolder(
        path: String,
        name: String? = nil,
        ignoreGlobs: [String] = InPlaceMountOptions.defaultIgnoreGlobs,
        netProfile: NetworkVolumeProfileMode? = nil
    ) async -> Result<InPlaceMountResult, LibraryOperationError> {
        let normalizedPath: String
        switch Self.validateInPlaceMountPath(path) {
        case .valid(let p):
            normalizedPath = p
        case .forbiddenSystemDirectory(let msg):
            showToast(msg)
            return .failure(.forbiddenSystemDirectory(msg))
        case .existingLibrary(let kind, _):
            let msg = TroveL10n.f("inplace.mount.existing_lib_fmt", fallback: "所选目录是 %@，请直接打开或迁移", kind.displayName)
            showToast(msg)
            return .failure(.mountFailed(msg))
        case .invalid(let msg):
            showToast(msg)
            return .failure(.mountFailed(msg))
        }

        let stateRootPath = TrovePaths.stateRoot().path
        let initialGen = openGeneration
        let isSameAsCurrent = !libraryPath.isEmpty
            && ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: libraryPath))
                == ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: normalizedPath))
        let leaseId = "lib.mount.inplace.lease.\(windowSessionId.uuidString.prefix(8)).\(UUID().uuidString.prefix(4))"
        TroveBackgroundScheduler.shared.acquireBackgroundActivityLease(id: leaseId)
        defer {
            TroveBackgroundScheduler.shared.releaseBackgroundActivityLease(id: leaseId)
        }

        // If re-mounting the exact same currently open In-Place path, flush WAL first.
        // Otherwise keep the current library interactive & visible while the new In-Place folder
        // builds its isolated catalog under `STATE_DIR/inplace/<new_id>/` in the background!
        if isSameAsCurrent, let curLib = libHandle, libraryKind != .eagleLegacy {
            let wq = writeQueue
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                wq.async {
                    _ = curLib.checkpoint(truncate: true)
                    cont.resume()
                }
            }
        }

        let options = InPlaceMountOptions(
            name: name,
            ignoreGlobs: ignoreGlobs,
            fullScan: true
        )

        let openOutcome: (handle: TroveLibraryHandle?, summary: [String: Any]?, elapsedMs: Double, lastErr: TroveLastError?) =
            await Task.detached(priority: .userInitiated) {
                let t0 = CFAbsoluteTimeGetCurrent()
                let handle = TroveLibraryHandle.openInPlace(
                    rootDir: normalizedPath,
                    stateDir: stateRootPath,
                    options: options
                )
                let lastErr = handle == nil ? TroveLibraryHandle.lastError() : nil
                let summary = handle?.summaryDict()
                if let summary {
                    TrovePaths.registerAndMigrateLibraryKey(
                        fromSummary: summary,
                        for: URL(fileURLWithPath: normalizedPath)
                    )
                }
                let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                return (handle, summary, ms, lastErr)
            }.value

        guard let handle = openOutcome.handle else {
            let baseName = URL(fileURLWithPath: normalizedPath).lastPathComponent
            let msg: String
            if let detail = openOutcome.lastErr?.displayText, !detail.isEmpty {
                msg = TroveL10n.f("inplace.mount.failed_detail_fmt", fallback: "挂载本地文件夹失败（%@）：%@", baseName, detail)
            } else {
                msg = TroveL10n.f("inplace.mount.failed_fmt", fallback: "挂载本地文件夹失败：%@", baseName)
            }
            showToast(msg, severity: .error)
            return .failure(.mountFailed(msg))
        }

        let resolvedName = (openOutcome.summary?["name"] as? String)
            ?? name
            ?? URL(fileURLWithPath: normalizedPath).lastPathComponent
        let libKey = (openOutcome.summary?["library_key"] as? String)
            ?? TrovePaths.libraryKey(for: URL(fileURLWithPath: normalizedPath))
        let folderCountFromSummary = (openOutcome.summary?["folders"] as? [[String: Any]])?.count ?? 0
        let offlineROFromSummary = (openOutcome.summary?["offline_read_only"] as? Bool)
            ?? (openOutcome.summary?["offlineReadOnly"] as? Bool)
            ?? false

        // If the user switched to another library while this background scan was running,
        // never hijack their active view — record the ready library and offer one-click switch!
        guard openGeneration == initialGen else {
            recordRecentLibrary(path: normalizedPath, name: resolvedName, count: handle.itemCount, kind: .inPlaceFolder)
            let result = InPlaceMountResult(
                path: normalizedPath,
                libraryKey: libKey,
                name: resolvedName,
                itemCount: handle.itemCount,
                folderCount: folderCountFromSummary,
                elapsedMs: openOutcome.elapsedMs,
                offlineReadOnly: offlineROFromSummary
            )
            showToast(
                TroveL10n.f("task.library_mount.ready_bg_toast", fallback: "本地文件夹「%@」已在后台扫描完成（%d 项）", resolvedName, handle.itemCount),
                severity: .success,
                viewActionTitle: TroveL10n.t("action.open_now", fallback: "立即打开")
            ) { [weak self] in
                self?.openLibrary(path: normalizedPath)
            }
            return .success(result)
        }

        // Now atomically transition from the previous library to the newly built In-Place handle.
        let previousLib = libHandle
        let previousKind = libraryKind
        let previousPath = libraryPath
        let wasPreviousSoftLease = supportsCloudSoftLease
        let wq = writeQueue
        let provider = cloudProvider
        let leaseMgr = cloudSoftLease
        openGeneration &+= 1
        let switchGen = openGeneration

        cloudStatusRefreshTask?.cancel()
        cloudStatusRefreshTask = nil
        cloudHydration.cancelAll(provider: provider)
        WorkspaceWindowManager.shared.unregisterCloudPresenter(for: self)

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

        if !isSameAsCurrent, let previousLib, previousKind != .eagleLegacy {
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

        guard openGeneration == switchGen else {
            recordRecentLibrary(path: normalizedPath, name: resolvedName, count: handle.itemCount, kind: .inPlaceFolder)
            let result = InPlaceMountResult(
                path: normalizedPath,
                libraryKey: libKey,
                name: resolvedName,
                itemCount: handle.itemCount,
                folderCount: folderCountFromSummary,
                elapsedMs: openOutcome.elapsedMs,
                offlineReadOnly: offlineROFromSummary
            )
            return .success(result)
        }

        completeOpenedLibrary(
            handle: handle,
            path: normalizedPath,
            summary: openOutcome.summary,
            elapsedMs: openOutcome.elapsedMs,
            isFreshInPlaceMount: true
        )

        let result = InPlaceMountResult(
            path: normalizedPath,
            libraryKey: libKey,
            name: libraryName,
            itemCount: handle.itemCount,
            folderCount: flatFolders.count,
            elapsedMs: openOutcome.elapsedMs,
            offlineReadOnly: isInPlaceOfflineReadOnly
        )
        let pendingProfile = netProfile ?? NetworkVolumeCoordinator.shared.consumePendingMountNetProfile(forPath: normalizedPath)
        if pendingProfile != .auto {
            _ = await setNetworkVolumeProfileAsync(pendingProfile, silent: true)
        }

        return .success(result)
    }

    // MARK: - In-Place Reconcile & Physical Folder Disk Mapping

    func physicalFolderDiskURL(for folderId: String) -> URL? {
        guard libraryKind == .inPlaceFolder, !libraryPath.isEmpty else { return nil }
        let rootURL = URL(fileURLWithPath: libraryPath, isDirectory: true).standardizedFileURL
        guard let flat = flatFolders.first(where: { $0.id == folderId && $0.isPhysicalFS }) else {
            return nil
        }
        if let rel = flat.fsRelDir, !rel.isEmpty {
            return rootURL.appendingPathComponent(rel, isDirectory: true).standardizedFileURL
        }
        return rootURL
    }

    func triggerInPlaceRescan(forFolderId folderId: String? = nil) {
        guard libHandle != nil, libraryKind == .inPlaceFolder else { return }
        if isApplePhotosLibrary {
            Task { @MainActor [weak self] in
                await self?.syncApplePhotosNow(silent: false, forceFull: true)
            }
            return
        }
        if isInPlaceOfflineReadOnly {
            if let reason = networkVolumeReadOnlyReason, reason.supportsNetworkReconnect {
                showToast(
                    reason.localizedMessage,
                    severity: .warning,
                    viewActionTitle: reason.networkReconnectActionTitle
                ) { @MainActor [weak self] in
                    self?.reconnectActiveNetworkVolume()
                }
            } else {
                showToast(TroveL10n.t("inplace.rescan.offline_readonly", fallback: "原位目录当前处于离线只读状态，接入磁盘后可重新扫描"))
            }
            return
        }
        let paths: [String]
        let fullScan: Bool
        if let folderId, let dirURL = physicalFolderDiskURL(for: folderId) {
            paths = [dirURL.path]
            fullScan = false
        } else {
            paths = []
            fullScan = true
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.reconcileInPlaceLibrary(changedPaths: paths, fullScan: fullScan, silent: false)
        }
    }

    @discardableResult
    func reconcileInPlaceLibrary(
        changedPaths: [String] = [],
        fullScan: Bool = true,
        silent: Bool = false
    ) async -> InPlaceReconcileReport? {
        guard let lib = libHandle, libraryKind == .inPlaceFolder else { return nil }
        let pathSnap = libraryPath
        let savedSelectedIds = selectedItemIds()
        let savedPrimaryId = primarySelectedIndex.flatMap { lib.itemId(itemIdx: $0) }
        let savedAnchor = captureActiveScrollAnchor()

        let reconcileTaskId = "reconcile.inplace.\(String(windowSessionId.uuidString.prefix(8)))"
        isReconcilingInPlace = true
        TroveBackgroundScheduler.shared.registerTask(
            id: reconcileTaskId,
            kind: .inPlaceReconcile,
            title: TroveL10n.t("task.reconcile", fallback: "原位目录对账"),
            detail: libraryName,
            total: 0,
            canCancel: false
        )
        defer {
            isReconcilingInPlace = false
            TroveBackgroundScheduler.shared.finishTask(id: reconcileTaskId)
        }

        let wq = writeQueue
        let outcome: (report: InPlaceReconcileReport?, summary: [String: Any]?) =
            await withCheckedContinuation { cont in
                wq.async {
                    let rep = lib.reconcilePaths(changedPaths, fullScan: fullScan)
                    let sum = lib.summaryDict()
                    cont.resume(returning: (rep, sum))
                }
            }

        guard libHandle === lib else { return outcome.report }
        mediaPipeline?.rebindItemIndices(lib: lib)
        if let sum = outcome.summary {
            applySummaryDict(sum, fallbackPath: pathSnap, itemCount: lib.itemCount)
        } else {
            refreshSummary()
        }
        pendingScrollAnchor = savedAnchor
        runQueryAndLayout()

        if !savedSelectedIds.isEmpty {
            var restored = Set<UInt32>()
            restored.reserveCapacity(savedSelectedIds.count)
            for iid in savedSelectedIds {
                if let idx = itemIndex(forItemId: iid) {
                    restored.insert(idx)
                }
            }
            let restoredPrimary = savedPrimaryId.flatMap { itemIndex(forItemId: $0) }
            if !restored.isEmpty {
                setSelection(restored, primary: restoredPrimary)
                listView?.syncState()
            }
        }
        loadPrimaryInspector()

        if let rep = outcome.report, !silent {
            if rep.offlineReadOnly {
                if let reason = networkVolumeReadOnlyReason, reason.supportsNetworkReconnect {
                    showToast(
                        TroveL10n.t("netvol.toast.offline_prompt_reconnect", fallback: "网络卷当前已断开，已保留只读预览索引；点按「重新连接网络卷」可恢复挂载"),
                        severity: .warning,
                        viewActionTitle: reason.networkReconnectActionTitle
                    ) { @MainActor [weak self] in
                        self?.reconnectActiveNetworkVolume()
                    }
                } else {
                    showToast(TroveL10n.t("inplace.reconcile.offline_kept", fallback: "原位目录所在磁盘离线，已保留只读预览索引"))
                }
            } else {
                var parts: [String] = []
                if rep.added > 0 { parts.append(TroveL10n.f("inplace.reconcile.part_added", fallback: "新增 %d", rep.added)) }
                if rep.updated > 0 { parts.append(TroveL10n.f("inplace.reconcile.part_updated", fallback: "更新 %d", rep.updated)) }
                if rep.moved > 0 { parts.append(TroveL10n.f("inplace.reconcile.part_moved", fallback: "移动 %d", rep.moved)) }
                if rep.restored > 0 { parts.append(TroveL10n.f("inplace.reconcile.part_restored", fallback: "重连 %d", rep.restored)) }
                if rep.missing > 0 { parts.append(TroveL10n.f("inplace.reconcile.part_missing", fallback: "缺失 %d", rep.missing)) }
                let detail = parts.isEmpty
                    ? TroveL10n.t("inplace.reconcile.up_to_date", fallback: "目录已是最新")
                    : parts.joined(separator: " · ")
                showToast(TroveL10n.f("inplace.reconcile.done_fmt", fallback: "对账完成：%@（%.1f ms）", detail, rep.elapsedMs))
            }
        }
        return outcome.report
    }

    // MARK: - In-Place Safe Delete Single Convergence Point

    /// Primary default In-Place delete action: marks `assets.is_deleted = 1` via Rust `trash.move`.
    /// Never touches disk files; hidden items stay suppressed across full rescans and can be restored
    /// from the sidebar "已隐藏" scope or undone with `⌘Z`.
    func hideInPlaceSelectedItems(rememberSkipConfirm: Bool = false) {
        guard performInPlaceHide(items: pendingInPlaceDeleteItems, onConfirmed: pendingInPlaceDeleteOnConfirmed) else { return }
        if rememberSkipConfirm {
            setSkipInPlaceHideConfirm(true)
        }

        pendingInPlaceDeleteItems = []
        pendingInPlaceDeleteOnConfirmed = nil
        inPlaceDeleteErrorMessage = nil
    }

    /// Executes non-destructive index-only hiding (`assets.is_deleted = 1`) for explicit In-Place targets.
    /// Used both after confirming in `InPlaceDeleteConfirmSheet` and immediately when `skipInPlaceHideConfirm` is enabled.
    @discardableResult
    func performInPlaceHide(
        items: [InPlaceDeleteItem],
        onConfirmed: (@MainActor () -> Void)? = nil
    ) -> Bool {
        guard libraryKind == .inPlaceFolder, !items.isEmpty else { return false }
        let ids = items.map(\.id)
        let pathSnap = libraryPath

        return performSerializedWrite(
            operation: { handle, jdir in
                handle.runAction(
                    name: "trash.move",
                    params: ["ids": ids],
                    dryRun: false,
                    journalDir: jdir
                )
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.clearSelection()
                    st.pendingScrollAnchor = st.captureActiveScrollAnchor()
                    st.runQueryAndLayout()
                    st.loadPrimaryInspector()
                    onConfirmed?()
                    st.showToast(
                        TroveL10n.f(
                            "toast.inplace.hidden_fmt",
                            fallback: "已从 Trove 隐藏 %d 项（磁盘原文件未改动）",
                            ids.count
                        ),
                        severity: .info,
                        undoable: st.canUndo,
                        viewActionTitle: TroveL10n.t("toast.action.view_hidden", fallback: "查看隐藏项"),
                        onView: { @MainActor [weak st] in
                            st?.setScope(.trash)
                        }
                    )
                } else {
                    st.showToast(
                        (res?["message"] as? String)
                            ?? TroveL10n.t("inplace.del.toast_hide_failed", fallback: "隐藏素材失败")
                    )
                }
            }
        )
    }

    /// Secondary destructive In-Place delete action: moves files to macOS System Trash one-by-one
    /// on a background thread via `FileManager.default.trashItem(at:resultingItemURL:)`.
    /// IRON RULE: Never falls back to `removeItem` / `unlink`! If a network or read-only volume
    /// does not support System Trash, aborts immediately and syncs ONLY the succeeded items to DB.
    func trashInPlaceSelectedItemsToSystemTrash() {
        guard let lib = libHandle, libraryKind == .inPlaceFolder else { return }
        if isApplePhotosLibrary {
            showToast(
                TroveL10n.t("apple_photos.delete.readonly_guard", fallback: "Apple 照片原位索引严格只读，绝不改动或删除系统「照片」原库"),
                severity: .warning
            )
            return
        }
        guard guardWritableForLibraryMutation() else { return }
        guard !isPerformingInPlaceSystemTrash else { return }
        let items = pendingInPlaceDeleteItems
        guard !items.isEmpty else { return }

        let onConfirmed = pendingInPlaceDeleteOnConfirmed
        let rootPathSnap = libraryPath
        let jdirSnap = journalDir
        let wq = writeQueue

        let trashTaskId = "inplace.trash.\(String(windowSessionId.uuidString.prefix(8)))"
        isPerformingInPlaceSystemTrash = true
        inPlaceDeleteErrorMessage = nil
        TroveBackgroundScheduler.shared.registerTask(
            id: trashTaskId,
            kind: .batchOperation,
            title: TroveL10n.t("task.inplace_trash", fallback: "移到系统废纸篓"),
            detail: "\(items.count)",
            total: items.count,
            canCancel: false
        )

        struct TrashBatchOutcome: Sendable {
            let trashedIds: [String]
            let failedItem: InPlaceDeleteItem?
            let failureReason: String?
        }

        Task { @MainActor [weak self] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: trashTaskId)
                if let self, self.isPerformingInPlaceSystemTrash {
                    self.isPerformingInPlaceSystemTrash = false
                }
            }
            let outcome: TrashBatchOutcome = await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                let rootCanon = ImportPipelineController.canonicalNormalizedPath(
                    URL(fileURLWithPath: rootPathSnap)
                )
                var succeeded: [String] = []
                succeeded.reserveCapacity(items.count)

                for item in items {
                    guard let diskPath = item.diskPath, !diskPath.isEmpty else {
                        succeeded.append(item.id)
                        continue
                    }
                    let fileURL = URL(fileURLWithPath: diskPath).standardizedFileURL
                    let fileCanon = ImportPipelineController.canonicalNormalizedPath(fileURL)
                    guard !rootCanon.isEmpty && (fileCanon == rootCanon || fileCanon.hasPrefix(rootCanon + "/")) else {
                        return TrashBatchOutcome(
                            trashedIds: succeeded,
                            failedItem: item,
                            failureReason: "文件路径超出当前原位挂载目录边界，已拒绝操作"
                        )
                    }
                    if !fm.fileExists(atPath: fileURL.path) {
                        succeeded.append(item.id)
                        continue
                    }
                    var resultingURL: NSURL? = nil
                    do {
                        try fm.trashItem(at: fileURL, resultingItemURL: &resultingURL)
                        succeeded.append(item.id)
                    } catch {
                        // STRICTLY FORBIDDEN to fall back to `removeItem` / `unlink`.
                        // Abort immediately on network/read-only volumes lacking System Trash support.
                        return TrashBatchOutcome(
                            trashedIds: succeeded,
                            failedItem: item,
                            failureReason: error.localizedDescription
                        )
                    }
                }
                return TrashBatchOutcome(trashedIds: succeeded, failedItem: nil, failureReason: nil)
            }.value

            guard let self, self.libHandle === lib else { return }

            var dbSyncError: String? = nil
            var updatedSummary: [String: Any]? = nil
            if !outcome.trashedIds.isEmpty {
                let syncResult: (ok: Bool, msg: String?, sum: [String: Any]?) =
                    await withCheckedContinuation { cont in
                        wq.async {
                            let res = lib.runAction(
                                name: "trash.remove_catalog",
                                params: ["ids": outcome.trashedIds],
                                dryRun: false,
                                journalDir: jdirSnap
                            )
                            let ok = (res?["status"] as? String) == "success"
                            let msg = res?["message"] as? String
                            let sum = lib.summaryDict()
                            cont.resume(returning: (ok, msg, sum))
                        }
                    }
                if !syncResult.ok {
                    dbSyncError = syncResult.msg ?? "同步目录索引失败"
                }
                updatedSummary = syncResult.sum
            }

            guard self.libHandle === lib else { return }
            self.isPerformingInPlaceSystemTrash = false

            if !outcome.trashedIds.isEmpty {
                self.mediaPipeline?.rebindItemIndices(lib: lib)
                if let sum = updatedSummary {
                    self.applySummaryDict(sum, fallbackPath: rootPathSnap, itemCount: lib.itemCount)
                } else {
                    self.refreshSummary()
                }
                self.pendingScrollAnchor = self.captureActiveScrollAnchor()
                self.runQueryAndLayout()
                self.loadPrimaryInspector()
            }

            if let failed = outcome.failedItem {
                let trashedSet = Set(outcome.trashedIds)
                self.pendingInPlaceDeleteItems = items.filter { !trashedSet.contains($0.id) }
                let reason = outcome.failureReason ?? TroveL10n.t("common.unknown_error", fallback: "未知错误")
                let errMsg: String
                if outcome.trashedIds.isEmpty {
                    errMsg = TroveL10n.f(
                        "inplace.trash.failed_single_fmt",
                        fallback: "无法将「%@」移至 macOS 系统废纸篓（当前卷可能不支持系统废纸篓或权限不足：%@）。已立刻中止，未执行永久删除。",
                        failed.name,
                        reason
                    )
                } else {
                    errMsg = TroveL10n.f(
                        "inplace.trash.failed_partial_fmt",
                        fallback: "已移入废纸篓 %lld 项，但无法将「%@」移至 macOS 系统废纸篓（%@）。已立刻中止，未执行永久删除。",
                        outcome.trashedIds.count,
                        failed.name,
                        reason
                    )
                }
                self.inPlaceDeleteErrorMessage = errMsg
                self.showToast(errMsg, severity: .warning)
                return
            }

            if let dbSyncError {
                self.inPlaceDeleteErrorMessage = dbSyncError
                self.showToast(dbSyncError)
                return
            }

            self.pendingInPlaceDeleteItems = []
            self.pendingInPlaceDeleteOnConfirmed = nil
            self.inPlaceDeleteErrorMessage = nil
            self.clearSelection()
            onConfirmed?()
            self.showToast(
                TroveL10n.f("inplace.trash.done_fmt", fallback: "已将 %lld 项移至 macOS 系统废纸篓", outcome.trashedIds.count)
            )
        }
    }

    func cancelPendingInPlaceDelete() {
        pendingInPlaceDeleteItems = []
        if !isPerformingInPlaceSystemTrash {
            pendingInPlaceDeleteOnConfirmed = nil
            inPlaceDeleteErrorMessage = nil
        }
    }

    // MARK: - Folder Privacy & AI / MCP Enforcement (Fail-Closed Downward Inheritance)

    func folderPrivacyState(for folderId: String) -> FolderPrivacyState {
        folderPrivacy[folderId] ?? .defaultAllowed
    }

    func effectiveFolderPrivacy(for folderId: String) -> FolderPrivacyState {
        if let cached = summary.effectiveFolderPrivacyById[folderId] {
            return cached
        }
        return folderPrivacy[folderId] ?? .defaultAllowed
    }

    func restrictedAIFolderIds() -> Set<String> {
        let vaultIds = privacyVault.allVaultFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        if vaultIds.isEmpty {
            return summary.restrictedAIFolderIds
        }
        return summary.restrictedAIFolderIds.union(vaultIds)
    }

    func restrictedMCPFolderIds() -> Set<String> {
        let vaultIds = privacyVault.allVaultFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        if vaultIds.isEmpty {
            return summary.restrictedMCPFolderIds
        }
        return summary.restrictedMCPFolderIds.union(vaultIds)
    }

    nonisolated static func isAIIndexingAllowed(
        brief: ItemBrief,
        restrictedAIFolderIds: Set<String>
    ) -> Bool {
        if !brief.parsedPrivacyFlags.aiIndexingAllowed {
            return false
        }
        if !restrictedAIFolderIds.isEmpty,
           brief.folders.contains(where: { restrictedAIFolderIds.contains($0) })
        {
            return false
        }
        return true
    }

    func itemPrivacyFlags(itemIdx: UInt32) -> ItemPrivacyFlags {
        guard let lib = libHandle else { return [] }
        var flags = lib.itemPrivacyFlags(itemIdx: itemIdx)
        if let brief = lib.itemBrief(itemIdx: itemIdx), !brief.folders.isEmpty {
            let aiBlocked = restrictedAIFolderIds()
            let mcpBlocked = restrictedMCPFolderIds()
            if brief.folders.contains(where: { aiBlocked.contains($0) }) {
                flags.insert(.noAI)
            }
            if brief.folders.contains(where: { mcpBlocked.contains($0) }) {
                flags.insert(.noMCP)
            }
        }
        return flags
    }

    func itemPrivacyFlags(from detail: [String: Any]?) -> ItemPrivacyFlags {
        var flags = TroveLibraryHandle.parsePrivacyFlags(from: detail)
        if let folders = detail?["folders"] as? [String], !folders.isEmpty {
            let aiBlocked = restrictedAIFolderIds()
            let mcpBlocked = restrictedMCPFolderIds()
            if folders.contains(where: { aiBlocked.contains($0) }) {
                flags.insert(.noAI)
            }
            if folders.contains(where: { mcpBlocked.contains($0) }) {
                flags.insert(.noMCP)
            }
        }
        return flags
    }

    func isAIIndexingAllowed(itemIdx: UInt32) -> Bool {
        itemPrivacyFlags(itemIdx: itemIdx).aiIndexingAllowed
    }

    func isMCPVisible(itemIdx: UInt32) -> Bool {
        itemPrivacyFlags(itemIdx: itemIdx).mcpVisible
    }

    func setFolderPrivacy(
        folderId: String,
        aiIndexingAllowed: Bool,
        mcpVisible: Bool,
        cloudAiAllowed: Bool? = nil
    ) {
        guard libHandle != nil else { return }
        if libraryKind == .eagleLegacy {
            showToast(TroveL10n.t("folder.privacy.eagle_unsupported", fallback: "Eagle 兼容库不支持文件夹隐私边界（升级为 .trovelib 或使用原位模式后可用）"))
            return
        }
        let effCloud = cloudAiAllowed ?? folderPrivacyState(for: folderId).cloudAiAllowed
        let params: [String: Any] = [
            "fid": folderId,
            "ai_indexing_allowed": aiIndexingAllowed,
            "mcp_visible": mcpVisible,
            "cloud_ai_allowed": effCloud,
        ]
        let pathSnap = libraryPath
        performSerializedWrite(
            operation: { handle, jdir in
                handle.runAction(
                    name: "folder.set_privacy",
                    params: params,
                    dryRun: false,
                    journalDir: jdir
                )
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.loadPrimaryInspector()
                    var notes: [String] = []
                    notes.append(
                        aiIndexingAllowed
                            ? TroveL10n.t("folder.privacy.ai_allowed", fallback: "允许 AI 索引")
                            : TroveL10n.t("folder.privacy.ai_blocked", fallback: "禁止 AI 索引")
                    )
                    notes.append(
                        mcpVisible
                            ? TroveL10n.t("folder.privacy.mcp_visible", fallback: "MCP 可见")
                            : TroveL10n.t("folder.privacy.mcp_hidden", fallback: "MCP 隐藏")
                    )
                    st.showToast(
                        TroveL10n.f("folder.privacy.updated_fmt", fallback: "已更新文件夹隐私边界：%@", notes.joined(separator: " · "))
                    )
                } else {
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("folder.privacy.update_failed", fallback: "更新文件夹隐私设置失败"))
                }
            }
        )
    }

    // MARK: - In-Place Paste & Ingest Destination Policy (Q2: Never Silently Create `_Trove Inbox/`)

    func rememberedInPlaceIngestDirectory() -> String? {
        guard libraryKind == .inPlaceFolder, !libraryPath.isEmpty else { return nil }
        let libKey = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
        guard let saved = TrovePaths.loadInPlaceIngestDestination(forLibraryKey: libKey) else {
            return nil
        }
        let url = URL(fileURLWithPath: saved).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              isDir.boolValue,
              Self.isPath(url.path, insideInPlaceRoot: libraryPath)
        else { return nil }
        return url.path
    }

    var rememberedInPlaceIngestDirectoryPath: String? {
        rememberedInPlaceIngestDirectory()
    }

    func setRememberedInPlaceIngestDirectory(_ dirPath: String?) {
        guard !libraryPath.isEmpty else { return }
        let libKey = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
        if let dirPath, !dirPath.isEmpty {
            guard Self.isPath(dirPath, insideInPlaceRoot: libraryPath) else { return }
            TrovePaths.saveInPlaceIngestDestination(dirPath, forLibraryKey: libKey)
        } else {
            TrovePaths.saveInPlaceIngestDestination(nil, forLibraryKey: libKey)
        }
        objectWillChange.send()
    }

    func clearRememberedInPlaceIngestDirectory() {
        guard libraryKind == .inPlaceFolder, !libraryPath.isEmpty else { return }
        setRememberedInPlaceIngestDirectory(nil)
        showToast(TroveL10n.t("inplace.toast.cleared_ingest_dir", fallback: "已清除原位默认落盘目录设置，下次粘贴或采集时将重新询问"))
    }

    nonisolated static func isPath(_ candidatePath: String, insideInPlaceRoot rootPath: String) -> Bool {
        let rootCanon = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: rootPath))
        let candCanon = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: candidatePath))
        guard !rootCanon.isEmpty, !candCanon.isEmpty else { return false }
        return candCanon == rootCanon || candCanon.hasPrefix(rootCanon + "/")
    }

    /// Resolves where pasted/imported files should land in In-Place mode:
    /// 1. If browsing or targeting a physical subdirectory (`source == "fs"`), returns it directly.
    /// 2. If at root or inside a virtual collection, checks the remembered per-`library_id` authorized directory.
    /// 3. Otherwise presents `pendingInPlaceIngestDestination` so the user explicitly chooses or authorizes
    ///    a subdirectory (never silently creates `_Trove Inbox/`).
    func resolveInPlaceIngestDirectory(targetFolderId: String?, reason: String) async -> String? {
        guard libraryKind == .inPlaceFolder, !libraryPath.isEmpty else { return nil }

        let effectiveFolderId: String? = {
            if let fid = targetFolderId, !fid.isEmpty { return fid }
            if case .folder(let fid) = scope { return fid }
            return nil
        }()

        // 1. Physical subdirectory selected -> land directly in that physical subdir.
        if let fid = effectiveFolderId,
           let physicalURL = physicalFolderDiskURL(for: fid)
        {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: physicalURL.path, isDirectory: &isDir),
               isDir.boolValue
            {
                return physicalURL.path
            }
        }

        // 2. Root or virtual collection -> reuse previously authorized destination for this library_id.
        if let remembered = rememberedInPlaceIngestDirectory() {
            return remembered
        }

        // 3. Prompt user to explicitly pick or authorize a subdirectory.
        cancelPendingInPlaceIngestDestination()
        let physicalFolders = flatFolders.filter {
            $0.isPhysicalFS && !($0.fsRelDir?.hasPrefix("apple-photos://") ?? false)
        }
        let request = PendingInPlaceIngestDestination(
            reason: reason,
            rootPath: libraryPath,
            suggestedSubdirName: "Trove Inbox",
            availablePhysicalFolders: physicalFolders
        )
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            self.pendingInPlaceIngestContinuation = { resolvedPath in
                cont.resume(returning: resolvedPath)
            }
            self.pendingInPlaceIngestDestination = request
        }
    }

    func confirmInPlaceIngestDestination(directoryPath: String, rememberForLibrary: Bool = true) {
        let trimmed = directoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, Self.isPath(trimmed, insideInPlaceRoot: libraryPath) else {
            showToast("请选择位于当前原位挂载目录内的子目录")
            return
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: trimmed, isDirectory: &isDir), isDir.boolValue else {
            showToast("所选落点目录不存在")
            return
        }
        if rememberForLibrary {
            setRememberedInPlaceIngestDirectory(trimmed)
        }
        let cont = pendingInPlaceIngestContinuation
        pendingInPlaceIngestContinuation = nil
        pendingInPlaceIngestDestination = nil
        cont?(trimmed)
    }

    func confirmInPlaceIngestCreateSubdir(name: String, rememberForLibrary: Bool = true) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains(":"),
              trimmed != ".",
              trimmed != "..",
              !trimmed.hasPrefix(".")
        else {
            showToast("请输入有效的子目录名称")
            return
        }
        guard !libraryPath.isEmpty else { return }
        let targetURL = URL(fileURLWithPath: libraryPath, isDirectory: true)
            .standardizedFileURL
            .appendingPathComponent(trimmed, isDirectory: true)
        guard Self.isPath(targetURL.path, insideInPlaceRoot: libraryPath) else {
            showToast("目标目录超出当前原位挂载目录边界")
            return
        }
        do {
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
        } catch {
            showToast("创建落点子目录失败：\(error.localizedDescription)")
            return
        }
        if rememberForLibrary {
            setRememberedInPlaceIngestDirectory(targetURL.path)
        }
        let cont = pendingInPlaceIngestContinuation
        pendingInPlaceIngestContinuation = nil
        pendingInPlaceIngestDestination = nil
        cont?(targetURL.path)
    }

    func cancelPendingInPlaceIngestDestination() {
        let cont = pendingInPlaceIngestContinuation
        pendingInPlaceIngestContinuation = nil
        pendingInPlaceIngestDestination = nil
        cont?(nil)
    }

    // MARK: - In-Place Local Copy & Paste Helpers

    nonisolated private static func uniqueDestinationURL(in dirURL: URL, fileName: String) -> URL {
        let fm = FileManager.default
        let initial = dirURL.appendingPathComponent(fileName)
        if !fm.fileExists(atPath: initial.path) {
            return initial
        }
        let stem = initial.deletingPathExtension().lastPathComponent
        let ext = initial.pathExtension
        for i in 2...9999 {
            let candidateName = ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)"
            let candidate = dirURL.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        let fallbackName = ext.isEmpty
            ? "\(stem)_\(UUID().uuidString.prefix(6))"
            : "\(stem)_\(UUID().uuidString.prefix(6)).\(ext)"
        return dirURL.appendingPathComponent(fallbackName)
    }

    func importExternalURLsIntoInPlace(
        _ urls: [URL],
        targetFolderId: String? = nil,
        preserveFolderStructure: Bool = true,
        allowDuplicateFromInsideRoot: Bool = false,
        reason: String = "导入素材",
        showToastOnComplete: Bool = true
    ) async -> ImportJobSummary {
        guard let lib = libHandle, libraryKind == .inPlaceFolder else {
            return ImportJobSummary(errors: ["当前不是原位资源库"])
        }
        if isApplePhotosLibrary {
            let msg = "Apple 照片实时挂载库不支持直接导入外部磁盘文件"
            if showToastOnComplete { showToast(msg, severity: .warning) }
            return ImportJobSummary(errors: [msg])
        }
        guard guardWritableForLibraryMutation() else {
            return ImportJobSummary(errors: ["原位资源库当前为只读状态"])
        }
        guard !urls.isEmpty else { return ImportJobSummary() }

        let effectiveFolderId: String? = {
            if let fid = targetFolderId, !fid.isEmpty { return fid }
            if case .folder(let fid) = scope { return fid }
            return nil
        }()
        let virtualFolderId: String? = effectiveFolderId.flatMap { fid in
            flatFolders.first(where: { $0.id == fid && $0.isVirtual })?.id
        }

        let rootPathSnap = libraryPath
        let needsExternalCopy = allowDuplicateFromInsideRoot || urls.contains { url in
            url.isFileURL && !Self.isPath(url.standardizedFileURL.path, insideInPlaceRoot: rootPathSnap)
        }
        let destDirPath: String
        if needsExternalCopy {
            guard let resolvedDest = await resolveInPlaceIngestDirectory(
                targetFolderId: effectiveFolderId,
                reason: reason
            ) else {
                let summary = ImportJobSummary(cancelled: true)
                if showToastOnComplete { showToast("已取消\(reason)") }
                return summary
            }
            destDirPath = resolvedDest
        } else {
            destDirPath = rootPathSnap
        }
        let copyResult: (writtenPaths: [String], copiedAnyDirectory: Bool, failed: Int, errors: [String]) =
            await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                let destDirURL = URL(fileURLWithPath: destDirPath, isDirectory: true).standardizedFileURL
                var written: [String] = []
                var copiedAnyDir = false
                var failed = 0
                var errors: [String] = []

                for src in urls where src.isFileURL {
                    let stdSrc = src.standardizedFileURL
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: stdSrc.path, isDirectory: &isDir) else { continue }
                    if !allowDuplicateFromInsideRoot && Self.isPath(stdSrc.path, insideInPlaceRoot: rootPathSnap) {
                        written.append(stdSrc.path)
                        continue
                    }
                    let dst = Self.uniqueDestinationURL(in: destDirURL, fileName: stdSrc.lastPathComponent)
                    do {
                        try fm.copyItem(at: stdSrc, to: dst)
                        written.append(dst.path)
                        if isDir.boolValue && !ImportPipelineController.isPackageDirectory(dst) {
                            copiedAnyDir = true
                        }
                    } catch {
                        failed += 1
                        errors.append(error.localizedDescription)
                    }
                }
                return (written, copiedAnyDir, failed, errors)
            }.value

        guard libHandle === lib else {
            return ImportJobSummary(cancelled: true)
        }
        guard !copyResult.writtenPaths.isEmpty else {
            let summary = ImportJobSummary(failed: copyResult.failed, errors: copyResult.errors)
            if showToastOnComplete {
                showToast(copyResult.errors.first ?? "未复制任何文件")
            }
            return summary
        }

        _ = await reconcileInPlaceLibrary(
            changedPaths: copyResult.copiedAnyDirectory ? [] : copyResult.writtenPaths,
            fullScan: copyResult.copiedAnyDirectory,
            silent: true
        )

        let matchedIds = await findAssetIdsAsync(matchingDiskPaths: copyResult.writtenPaths, in: lib)
        guard libHandle === lib else {
            return ImportJobSummary(
                imported: copyResult.writtenPaths.count,
                failed: copyResult.failed,
                errors: copyResult.errors
            )
        }
        if let virtualFolderId, !matchedIds.isEmpty {
            updateItems(ids: matchedIds, spec: ["addFolders": [virtualFolderId]])
        }
        if !matchedIds.isEmpty {
            applyEnabledAutoRules(trigger: .ingest, itemIds: matchedIds)
        }

        let summary = ImportJobSummary(
            imported: max(matchedIds.count, copyResult.writtenPaths.count),
            failed: copyResult.failed,
            errors: copyResult.errors,
            importedIds: matchedIds
        )
        if showToastOnComplete {
            let folderDisplay = URL(fileURLWithPath: destDirPath).lastPathComponent
            showToast("已落盘并索引 \(summary.imported) 项至「\(folderDisplay)」")
        }
        return summary
    }

    func writePastedDataIntoInPlace(
        data: Data,
        ext: String,
        source: ClipboardPasteSource,
        targetFolderId: String?,
        sourceURL: String?,
        showToast: Bool
    ) async -> ClipboardPasteResult {
        guard let lib = libHandle, libraryKind == .inPlaceFolder else {
            return ClipboardPasteResult(handled: false, source: source, importedCount: 0, skippedCount: 0, message: "当前不是原位资源库")
        }
        if isApplePhotosLibrary {
            let msg = "Apple 照片实时挂载库不支持粘贴写入外部磁盘文件"
            if showToast { self.showToast(msg, severity: .warning) }
            return ClipboardPasteResult(handled: true, source: source, importedCount: 0, skippedCount: 0, message: msg)
        }
        guard guardWritableForLibraryMutation() else {
            return ClipboardPasteResult(handled: false, source: source, importedCount: 0, skippedCount: 0, message: readOnlyReasonMessage)
        }

        let effectiveFolderId: String? = {
            if let fid = targetFolderId, !fid.isEmpty { return fid }
            if case .folder(let fid) = scope { return fid }
            return nil
        }()
        let virtualFolderId: String? = effectiveFolderId.flatMap { fid in
            flatFolders.first(where: { $0.id == fid && $0.isVirtual })?.id
        }

        guard let destDirPath = await resolveInPlaceIngestDirectory(
            targetFolderId: effectiveFolderId,
            reason: "剪贴板粘贴"
        ) else {
            let msg = "已取消粘贴"
            if showToast { self.showToast(msg) }
            return ClipboardPasteResult(handled: true, source: source, importedCount: 0, skippedCount: 0, message: msg)
        }

        let cleanExt = ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = f.string(from: Date())
        let shortId = String(UUID().uuidString.prefix(6)).lowercased()
        let fileName = "Clipboard_\(stamp)_\(shortId).\(cleanExt)"

        let writtenPath: String? = await Task.detached(priority: .userInitiated) {
            let dirURL = URL(fileURLWithPath: destDirPath, isDirectory: true).standardizedFileURL
            let dst = Self.uniqueDestinationURL(in: dirURL, fileName: fileName)
            do {
                try data.write(to: dst, options: .atomic)
                return dst.path
            } catch {
                fputs("[InPlacePaste] write failed: \(error.localizedDescription)\n", stderr)
                return nil
            }
        }.value

        guard let writtenPath, libHandle === lib else {
            let msg = "写入粘贴文件失败"
            if showToast { self.showToast(msg) }
            return ClipboardPasteResult(handled: true, source: source, importedCount: 0, skippedCount: 0, message: msg)
        }

        _ = await reconcileInPlaceLibrary(changedPaths: [writtenPath], fullScan: false, silent: true)

        let matchedIds = await findAssetIdsAsync(matchingDiskPaths: [writtenPath], in: lib)
        guard libHandle === lib else {
            return ClipboardPasteResult(handled: true, source: source, importedCount: 0, skippedCount: 0, message: "资源库已切换")
        }
        if !matchedIds.isEmpty {
            var spec: [String: Any] = [:]
            if let virtualFolderId {
                spec["addFolders"] = [virtualFolderId]
            }
            if let sourceURL, !sourceURL.isEmpty {
                spec["url"] = sourceURL
            }
            if !spec.isEmpty {
                updateItems(ids: matchedIds, spec: spec)
            }
            applyEnabledAutoRules(trigger: .ingest, itemIds: matchedIds)
        }

        let dirName = URL(fileURLWithPath: destDirPath).lastPathComponent
        let msg = "已粘贴并落盘至「\(dirName)」"
        if showToast { self.showToast(msg) }
        return ClipboardPasteResult(
            handled: true,
            source: source,
            importedCount: max(1, matchedIds.count),
            skippedCount: 0,
            message: msg,
            importedIds: matchedIds
        )
    }

    private func findAssetIdsAsync(matchingDiskPaths diskPaths: [String], in lib: TroveLibraryHandle) async -> [String] {
        guard !diskPaths.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            let targetCanons = Set(diskPaths.map {
                ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: $0))
            })
            let total = lib.itemCount
            var found: [String] = []
            found.reserveCapacity(diskPaths.count)
            for i in stride(from: total - 1, through: 0, by: -1) {
                let idx = UInt32(i)
                guard let orig = lib.originalPath(itemIdx: idx) else { continue }
                let canon = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: orig))
                if targetCanons.contains(canon), let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                    found.append(iid)
                    if found.count >= targetCanons.count {
                        break
                    }
                }
            }
            return found
        }.value
    }
}
