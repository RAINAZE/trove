import Foundation

/// Drives streaming file and directory-tree imports through Rust `trove_import_start_json`,
/// handling background URL classification (macOS bundle packages vs directories, self-library
/// recursion rejection), live progress reporting, cancellation, and post-import library refresh.
@MainActor
final class ImportPipelineController: ObservableObject {
    @Published var progress: ImportJobProgress? = nil
    @Published var lastSummary: ImportJobSummary? = nil
    @Published var isImporting: Bool = false

    struct ClassifiedSelection: Equatable, Sendable {
        var filePaths: [String]
        var directoryPaths: [String]
        var packagePaths: [String]
        var rejectedSelfPaths: [String]
        var externalLibraryPaths: [String]
        var duplicates: [String]

        var allImportablePaths: [String] {
            filePaths + directoryPaths
        }
    }

    private var activeJob: TroveImportJobHandle?
    private var activeJobId: String?
    private var isCancelRequested: Bool = false
    private var activeHydrationTask: Task<Void, Never>?

    /// Known macOS package extensions that must stay intact as single assets even when the
    /// owning application (e.g. Sketch/Keynote/Pages) is not installed in LaunchServices.
    private nonisolated static let knownPackageExtensions: Set<String> = [
        "sketch", "pages", "key", "numbers", "rtfd", "graffle", "omniplan",
        "band", "logicx", "fcpbundle", "pxd", "pxm", "motion", "fcpx",
        "app", "bundle", "framework", "plugin", "kext", "pkg",
        "xcodeproj", "xcworkspace", "playground",
        "photoslibrary", "tvlibrary", "musiclibrary",
    ]

    // MARK: - Path Classification & Safety Guards

    nonisolated static func canonicalNormalizedPath(_ url: URL) -> String {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath().path
        let nfc = resolved.precomposedStringWithCanonicalMapping
        if nfc.count > 1 && nfc.hasSuffix("/") {
            return String(nfc.dropLast())
        }
        return nfc
    }

    /// Strictly checks whether `url` is the active library itself or resides inside it.
    /// Returns `false` for ancestor directories (e.g. `~/Desktop` when the library lives at `~/Desktop/Lib.trovelib`).
    nonisolated static func isSameOrInsideLibrary(_ url: URL, libraryPath: String) -> Bool {
        let trimmedLib = libraryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLib.isEmpty else { return false }
        let libCanon = canonicalNormalizedPath(URL(fileURLWithPath: trimmedLib))
        let candCanon = canonicalNormalizedPath(url)
        guard !libCanon.isEmpty, !candCanon.isEmpty else { return false }
        if candCanon == libCanon { return true }
        let libPrefix = libCanon == "/" ? "/" : libCanon + "/"
        if candCanon.hasPrefix(libPrefix) { return true }
        return false
    }

    /// Bidirectional overlap check: true when `url` is inside the library OR is an ancestor containing it.
    /// Used when importing dropped directories or migrating so recursive traversal cannot re-enter the library.
    nonisolated static func overlapsLibraryPath(_ url: URL, libraryPath: String) -> Bool {
        let trimmedLib = libraryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLib.isEmpty else { return false }
        let libCanon = canonicalNormalizedPath(URL(fileURLWithPath: trimmedLib))
        let candCanon = canonicalNormalizedPath(url)
        guard !libCanon.isEmpty, !candCanon.isEmpty else { return false }
        if candCanon == libCanon { return true }
        let libPrefix = libCanon == "/" ? "/" : libCanon + "/"
        if candCanon.hasPrefix(libPrefix) { return true }
        let candPrefix = candCanon == "/" ? "/" : candCanon + "/"
        if libCanon.hasPrefix(candPrefix) { return true }
        return false
    }

    nonisolated static func isPackageDirectory(_ url: URL) -> Bool {
        let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        let isDir = vals?.isDirectory ?? false
        if vals?.isPackage == true {
            return true
        }
        if isDir {
            let ext = url.pathExtension.lowercased()
            if knownPackageExtensions.contains(ext) {
                return true
            }
        }
        return false
    }

    nonisolated static func classifyURLs(_ urls: [URL], currentLibraryPath: String) -> ClassifiedSelection {
        var filePaths: [String] = []
        var directoryPaths: [String] = []
        var packagePaths: [String] = []
        var rejectedSelfPaths: [String] = []
        var externalLibraryPaths: [String] = []
        var duplicates: [String] = []

        var seenCanon = Set<String>()
        var seenPackageCanon = Set<String>()
        let fm = FileManager.default

        for rawURL in urls {
            guard rawURL.isFileURL else { continue }
            let stdURL = rawURL.standardizedFileURL
            // Recognize legacy `.filename.ext.icloud` placeholders dropped from Finder/iCloud Drive.
            let logicalURL = SystemICloudDriveProvider.logicalURL(fromPlaceholder: stdURL) ?? stdURL
            let path = logicalURL.path
            let isPlaceholderOnly = (logicalURL.path != stdURL.path) && !fm.fileExists(atPath: path) && fm.fileExists(atPath: stdURL.path)
            guard !path.isEmpty else { continue }

            let canon = canonicalNormalizedPath(logicalURL)
            guard seenCanon.insert(canon).inserted else {
                duplicates.append(path)
                continue
            }

            if overlapsLibraryPath(logicalURL, libraryPath: currentLibraryPath) {
                rejectedSelfPaths.append(path)
                continue
            }

            let extLow = logicalURL.pathExtension.lowercased()
            if (extLow == "library" && AppState.looksLikeLibrary(path)) || extLow == "trovelib" {
                externalLibraryPaths.append(path)
                continue
            }

            // Missing sources still go through the importer so each gets an explicit failure and can be retried.
            if isPlaceholderOnly || !fm.fileExists(atPath: path) {
                filePaths.append(path)
                continue
            }

            let vals = try? logicalURL.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            let isDir = vals?.isDirectory ?? false
            let isPkg = (vals?.isPackage ?? false) || (isDir && knownPackageExtensions.contains(extLow))

            if isPkg {
                filePaths.append(path)
                if seenPackageCanon.insert(canon).inserted {
                    packagePaths.append(path)
                }
            } else if isDir {
                directoryPaths.append(path)
                // Discover nested macOS bundle packages inside dropped directories so Rust keeps
                // them intact without descending into their internal bundle files.
                if let enumerator = fm.enumerator(
                    at: logicalURL,
                    includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) {
                    for case let childURL as URL in enumerator {
                        if isSameOrInsideLibrary(childURL, libraryPath: currentLibraryPath) {
                            enumerator.skipDescendants()
                            continue
                        }
                        let cVals = try? childURL.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                        let cDir = cVals?.isDirectory ?? false
                        if !cDir { continue }
                        let cExt = childURL.pathExtension.lowercased()
                        let cPkg = (cVals?.isPackage ?? false) || knownPackageExtensions.contains(cExt)
                        if cPkg {
                            let cCanon = canonicalNormalizedPath(childURL)
                            if seenPackageCanon.insert(cCanon).inserted {
                                packagePaths.append(childURL.standardizedFileURL.path)
                            }
                            enumerator.skipDescendants()
                        }
                    }
                }
            } else {
                filePaths.append(path)
            }
        }

        return ClassifiedSelection(
            filePaths: filePaths,
            directoryPaths: directoryPaths,
            packagePaths: packagePaths,
            rejectedSelfPaths: rejectedSelfPaths,
            externalLibraryPaths: externalLibraryPaths, duplicates: duplicates
        )
    }

    // MARK: - Streaming Import Execution

    func startImport(
        _ urls: [URL],
        appState: AppState,
        targetFolderId: String? = nil,
        preserveFolderStructure: Bool = true,
        autoTags: [String] = [],
        sourceURL: String? = nil
    ) {
        Task { @MainActor [weak self, weak appState] in
            guard let self, let appState else { return }
            _ = await self.importURLs(
                urls,
                appState: appState,
                targetFolderId: targetFolderId,
                preserveFolderStructure: preserveFolderStructure,
                autoTags: autoTags,
                sourceURL: sourceURL,
                showToastOnComplete: true
            )
        }
    }

    @discardableResult
    func importURLs(
        _ urls: [URL],
        appState: AppState,
        targetFolderId: String? = nil,
        preserveFolderStructure: Bool = true,
        autoTags: [String] = [],
        sourceURL: String? = nil,
        skipDuplicates: Bool = true,
        showToastOnComplete: Bool = true,
        useCurrentFolder: Bool = true
    ) async -> ImportJobSummary {
        guard !urls.isEmpty else {
            return ImportJobSummary()
        }
        guard let lib = appState.libHandle else {
            let s = ImportJobSummary(errors: ["尚未打开资源库"])
            if showToastOnComplete { appState.showToast("尚未打开资源库") }
            return s
        }
        guard appState.guardWritableForLibraryMutation() else {
            return ImportJobSummary(errors: [appState.readOnlyReasonMessage])
        }

        // Wait cleanly if another streaming import is currently finishing so progress never clobbers.
        while isImporting {
            try? await Task.sleep(nanoseconds: 40_000_000)
            if appState.libHandle !== lib {
                return ImportJobSummary(cancelled: true)
            }
        }

        let resolvedFolderId: String? = {
            if let fid = targetFolderId, !fid.isEmpty { return fid }
            if useCurrentFolder, case .folder(let fid) = appState.scope { return fid }
            return nil
        }()
        let targetFolderName: String? = resolvedFolderId.flatMap { fid in
            appState.flatFolders.first(where: { $0.id == fid })?.name
        }

        let libPathSnap = appState.libraryPath
        let jdir = appState.journalDir
        let jobToken = UUID().uuidString
        let settings = ImportRetrySettings(folder: resolvedFolderId, preserve: preserveFolderStructure, tags: autoTags, url: sourceURL)
        var receipt = TaskReceipt(id: jobToken, libraryID: appState.workbench.libraryID, kind: .ingest,
                                  title: WorkText.t("ingest"), entries: urls.map {
            TaskEntry(title: $0.lastPathComponent, status: .running, source: $0.path)
        }, context: try? JSONEncoder().encode(settings))
        appState.workbench.record(receipt)
        var finalRows: [TaskEntry]?
        defer {
            if let finalRows, !finalRows.isEmpty {
                receipt.entries = finalRows
            } else {
                for index in receipt.entries.indices {
                    receipt.entries[index].status = .cancelled
                }
            }
            appState.workbench.record(receipt)
        }
        isImporting = true
        isCancelRequested = false
        activeHydrationTask = nil
        activeJobId = jobToken
        progress = ImportJobProgress(
            jobId: jobToken,
            phase: .scanning,
            totalFiles: 0,
            processedFiles: 0,
            importedCount: 0,
            createdFoldersCount: 0,
            skippedDuplicates: 0,
            skippedUnsupported: 0,
            failedCount: 0,
            currentFileName: "正在扫描文件…",
            preserveFolderStructure: preserveFolderStructure,
            targetFolderId: resolvedFolderId,
            isCancelling: false
        )
        let schedulerTaskId = "import.\(jobToken)"
        TroveBackgroundScheduler.shared.registerTask(
            id: schedulerTaskId,
            kind: .importAssets,
            title: TroveL10n.t("task.import_scanning", fallback: "扫描导入文件"),
            detail: targetFolderName ?? "",
            total: 0,
            canCancel: true
        ) { [weak self] in
            self?.cancelCurrentImport()
        }

        let classified = await Task.detached(priority: .userInitiated) {
            Self.classifyURLs(urls, currentLibraryPath: libPathSnap)
        }.value

        guard appState.libHandle === lib && !isCancelRequested else {
            let cancelledSummary = ImportJobSummary(cancelled: true, targetFolderName: targetFolderName)
            finishLocalState(jobToken: jobToken, summary: cancelledSummary)
            if showToastOnComplete && appState.libHandle === lib {
                appState.showToast(Self.formatSummaryToast(cancelledSummary))
            }
            return cancelledSummary
        }

        let rejected = classified.duplicates.map {
            TaskEntry(title: URL(fileURLWithPath: $0).lastPathComponent, status: .duplicate, detail: WorkText.t("duplicate"), source: $0)
        } + classified.rejectedSelfPaths.map {
            TaskEntry(title: URL(fileURLWithPath: $0).lastPathComponent, status: .skipped, detail: WorkText.t("self"), source: $0)
        } + classified.externalLibraryPaths.map {
            TaskEntry(title: URL(fileURLWithPath: $0).lastPathComponent, status: .skipped, detail: WorkText.t("external"), source: $0)
        }
        let importPaths = classified.allImportablePaths
        if importPaths.isEmpty {
            var summary = ImportJobSummary(targetFolderName: targetFolderName)
            if !classified.rejectedSelfPaths.isEmpty {
                summary.failed = classified.rejectedSelfPaths.count
                summary.errors.append("不能导入当前资源库自身或其父/子目录")
            } else if !classified.externalLibraryPaths.isEmpty {
                summary.skippedUnsupported = classified.externalLibraryPaths.count
                summary.errors.append("检测到外部资源库包体，请使用「打开资源库」切换打开")
            } else {
                summary.errors.append("未发现可导入的文件或文件夹")
            }
            summary.results = rejected
            summary.skippedDuplicates += classified.duplicates.count
            finalRows = rejected
            finishLocalState(jobToken: jobToken, summary: summary)
            if showToastOnComplete {
                appState.showToast(Self.formatSummaryToast(summary, hadRejectedSelf: !classified.rejectedSelfPaths.isEmpty))
            }
            return summary
        }

        // Hydrate any SF_DATALESS / `.icloud` source files (both top-level files and files inside
        // dropped directories) with bounded concurrency off @MainActor before handing paths to Rust
        // so import stays cancellable, responsive, and never imports zero-byte cloud stubs.
        let provider = appState.cloudProvider
        let filePathsSnap = classified.filePaths
        let dirPathsSnap = classified.directoryPaths
        let reportStart: @MainActor @Sendable (Int) -> Void = { [weak self] totalCloud in
            guard let self, self.activeJobId == jobToken, !self.isCancelRequested else { return }
            let msg = "正在从 iCloud 下载待导入文件 (0/\(totalCloud))…"
            self.progress?.currentFileName = msg
            TroveBackgroundScheduler.shared.updateTask(
                id: schedulerTaskId,
                title: TroveL10n.t("task.import_streaming", fallback: "流式导入素材"),
                detail: msg,
                processed: 0,
                total: totalCloud,
                progress: 0
            )
        }
        let reportProgress: @MainActor @Sendable (Int, Int, String) -> Void = { [weak self, weak appState] completed, total, name in
            guard let self,
                  let appState,
                  appState.libHandle === lib,
                  self.activeJobId == jobToken,
                  !self.isCancelRequested
            else { return }
            let msg = "正在从 iCloud 下载待导入文件 (\(completed)/\(total)) · \(name)"
            self.progress?.currentFileName = msg
            TroveBackgroundScheduler.shared.updateTask(
                id: schedulerTaskId,
                title: TroveL10n.t("task.import_streaming", fallback: "流式导入素材"),
                detail: msg,
                processed: completed,
                total: total,
                progress: total > 0 ? min(1.0, Double(completed) / Double(total)) : nil
            )
        }
        let hydrationJob = Task.detached(priority: .userInitiated) {
            let cloudSourcePaths = Self.discoverDatalessImportSources(
                filePaths: filePathsSnap,
                directoryPaths: dirPathsSnap,
                libraryPath: libPathSnap,
                provider: provider
            )
            guard !cloudSourcePaths.isEmpty, !Task.isCancelled else { return }

            await reportStart(cloudSourcePaths.count)
            await Self.hydrateCloudPaths(
                cloudSourcePaths,
                provider: provider,
                maxConcurrency: 4,
                onProgress: reportProgress
            )
        }
        activeHydrationTask = hydrationJob
        await hydrationJob.value
        if activeJobId == jobToken {
            activeHydrationTask = nil
        }

        guard appState.libHandle === lib && !isCancelRequested else {
            let cancelledSummary = ImportJobSummary(cancelled: true, targetFolderName: targetFolderName)
            finishLocalState(jobToken: jobToken, summary: cancelledSummary)
            if showToastOnComplete && appState.libHandle === lib {
                appState.showToast(Self.formatSummaryToast(cancelledSummary))
            }
            return cancelledSummary
        }

        // Canonicalize tags + apply folder blueprint tags if targetFolderId is specified.
        var mergedTags: [String] = autoTags
            .map { appState.extendedMeta.canonicalTag($0) }
            .filter { !$0.isEmpty }
        if let fid = resolvedFolderId, let bp = appState.extendedMeta.blueprint(for: fid), !bp.autoTags.isEmpty {
            mergedTags.append(contentsOf: bp.autoTags.map { appState.extendedMeta.canonicalTag($0) }.filter { !$0.isEmpty })
        }
        var seenTagLow = Set<String>()
        let uniqueTags = mergedTags.filter { seenTagLow.insert($0.lowercased()).inserted }

        var req: [String: Any] = [
            "paths": importPaths,
            "preserveHierarchy": preserveFolderStructure,
            "moveSrc": false,
            "skipDuplicates": skipDuplicates,
            "emulateBackup": true,
        ]
        if let fid = resolvedFolderId, !fid.isEmpty {
            req["folderId"] = fid
        }
        if !uniqueTags.isEmpty {
            req["tags"] = uniqueTags
        }
        if !classified.packagePaths.isEmpty {
            req["packagePaths"] = classified.packagePaths
        }
        if let sourceURL, !sourceURL.isEmpty {
            var overrides: [String: Any] = [:]
            for p in classified.filePaths {
                overrides[p] = ["url": sourceURL]
            }
            if !overrides.isEmpty {
                req["overrides"] = overrides
            }
        }

        appState.libraryWatcher?.markSelfWrite()

        let finalSummary: ImportJobSummary = await withCheckedContinuation { cont in
            let resumeGate = ResumeOnceGate()
            let rejectedCount = classified.rejectedSelfPaths.count

            let handle = TroveImportJobHandle(
                library: lib,
                request: req,
                journalDir: jdir
            ) { [weak self] event in
                let payloadDict = event.decodedPayloadDict() ?? [:]
                let isDone = (event.kind == .importFinished) || ((payloadDict["done"] as? Bool) == true)
                DispatchQueue.main.async {
                    guard let self else { return }
                    if self.activeJobId == jobToken {
                        self.applyPayloadToProgress(payloadDict, jobToken: jobToken, isFinished: isDone)
                    }
                    if isDone {
                        let summary = Self.parseSummary(
                            from: payloadDict,
                            rejectedSelfCount: rejectedCount,
                            targetFolderName: targetFolderName
                        )
                        if resumeGate.tryClaim() {
                            cont.resume(returning: summary)
                        }
                    }
                }
            }

            guard let handle else {
                var s = ImportJobSummary(
                    failed: importPaths.count + rejectedCount,
                    errors: ["无法启动导入任务"],
                    targetFolderName: targetFolderName
                )
                if rejectedCount > 0 {
                    s.errors.append("已拦截 \(rejectedCount) 项当前资源库内路径")
                }
                if resumeGate.tryClaim() {
                    cont.resume(returning: s)
                }
                return
            }

            self.activeJob = handle

            // Poll once in case a tiny job completed synchronously before we stored `activeJob`.
            if let snap = handle.statusDict(), (snap["done"] as? Bool) == true {
                self.applyPayloadToProgress(snap, jobToken: jobToken, isFinished: true)
                let summary = Self.parseSummary(
                    from: snap,
                    rejectedSelfCount: rejectedCount,
                    targetFolderName: targetFolderName
                )
                if resumeGate.tryClaim() {
                    cont.resume(returning: summary)
                }
            }
        }

        // Join and free the Rust worker thread off the MainActor before returning.
        if let job = activeJob {
            activeJob = nil
            await Task.detached(priority: .utility) {
                job.close()
            }.value
        }

        appState.libraryWatcher?.markSelfWrite()

        var summary = finalSummary
        summary.skippedDuplicates += classified.duplicates.count
        summary.skippedUnsupported += classified.externalLibraryPaths.count
        var rows = (summary.results ?? []) + rejected
        if summary.cancelled || summary.imported == 0 || summary.failed > 0 {
            let represented = Set(rows.compactMap(\.source))
            for path in importPaths where !represented.contains(path) {
                if classified.directoryPaths.contains(path) && represented.contains(where: { $0.hasPrefix(path + "/") }) { continue }
                let status: TaskEntry.Status = summary.cancelled ? .cancelled : (summary.errors.isEmpty ? .skipped : .failed)
                rows.append(TaskEntry(title: URL(fileURLWithPath: path).lastPathComponent, status: status,
                                      detail: summary.errors.first ?? WorkText.t("emptyFolder"), source: path))
            }
        }
        finalRows = rows
        summary.results = rows
        if !classified.rejectedSelfPaths.isEmpty && !summary.errors.contains(where: { $0.contains("当前资源库") }) {
            summary.errors.append("已拦截 \(classified.rejectedSelfPaths.count) 项当前资源库内路径")
        }

        finishLocalState(jobToken: jobToken, summary: summary)

        if appState.libHandle === lib {
            if summary.imported > 0 || summary.createdFolders > 0 {
                // Apply folder blueprint star/triage metadata if present for newly imported items.
                if let fid = resolvedFolderId,
                   !summary.importedIds.isEmpty,
                   let bp = appState.extendedMeta.blueprint(for: fid)
                {
                    if let star = bp.autoStar {
                        appState.updateItems(ids: summary.importedIds, spec: ["star": star], triage: bp.autoTriage)
                    } else if let triage = bp.autoTriage {
                        appState.extendedMeta.setTriage(triage, for: summary.importedIds)
                    }
                }
                await appState.applyPostImportRefresh(lib: lib, importedIds: summary.importedIds)
                guard appState.libHandle === lib else { return summary }
                if !summary.importedIds.isEmpty {
                    appState.applyEnabledAutoRules(trigger: .ingest, itemIds: summary.importedIds)
                }
                if !appState.isSafeModeActive && summary.imported > 0 {
                    TroveBackgroundScheduler.shared.enqueuePostIngestWork(appState: appState, reason: "import")
                }
            } else if !summary.errors.isEmpty {
                appState.refreshWritableStatus(silent: true)
            }

            if showToastOnComplete {
                appState.showToast(Self.formatSummaryToast(summary, hadRejectedSelf: !classified.rejectedSelfPaths.isEmpty))
            }
        }

        return summary
    }

    func cancelCurrentImport() {
        guard isImporting else { return }
        isCancelRequested = true
        if var p = progress {
            p.isCancelling = true
            p.currentFileName = "正在取消导入…"
            progress = p
        }
        activeHydrationTask?.cancel()
        activeJob?.cancel()
    }

    // MARK: - Internal State & Payload Parsing

    private nonisolated static func discoverDatalessImportSources(
        filePaths: [String],
        directoryPaths: [String],
        libraryPath: String,
        provider: CloudStorageProvider
    ) -> [String] {
        var out: [String] = []
        var seenCanon = Set<String>()

        func consider(_ logicalURL: URL) {
            let p = logicalURL.standardizedFileURL.path
            guard !p.isEmpty else { return }
            let canon = canonicalNormalizedPath(logicalURL)
            guard seenCanon.insert(canon).inserted else { return }
            if provider.isDataless(path: p) {
                out.append(p)
            }
        }

        for p in filePaths {
            if Task.isCancelled { return out }
            consider(URL(fileURLWithPath: p))
        }

        let fm = FileManager.default
        var scanned = 0
        for dirPath in directoryPaths {
            if Task.isCancelled { return out }
            let dirURL = URL(fileURLWithPath: dirPath, isDirectory: true).standardizedFileURL
            guard let enumerator = fm.enumerator(
                at: dirURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
                options: [.skipsPackageDescendants]
            ) else { continue }

            for case let childURL as URL in enumerator {
                scanned += 1
                if (scanned & 0xFF) == 0 && Task.isCancelled {
                    return out
                }
                let name = childURL.lastPathComponent
                let vals = try? childURL.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                let isDir = vals?.isDirectory ?? false

                if name.hasPrefix(".") {
                    if isDir {
                        enumerator.skipDescendants()
                        continue
                    }
                    if !name.lowercased().hasSuffix(".icloud") {
                        continue
                    }
                }

                let logicalURL = SystemICloudDriveProvider.logicalURL(fromPlaceholder: childURL.standardizedFileURL)
                    ?? childURL.standardizedFileURL

                if isSameOrInsideLibrary(logicalURL, libraryPath: libraryPath) {
                    if isDir { enumerator.skipDescendants() }
                    continue
                }

                if isDir {
                    let isPkg = (vals?.isPackage ?? false) || isPackageDirectory(logicalURL)
                    if isPkg {
                        consider(logicalURL)
                        enumerator.skipDescendants()
                    }
                    continue
                }

                consider(logicalURL)
            }
        }
        return out
    }

    private nonisolated static func hydrateCloudPaths(
        _ paths: [String],
        provider: CloudStorageProvider,
        maxConcurrency: Int,
        onProgress: @escaping @MainActor @Sendable (Int, Int, String) -> Void
    ) async {
        let total = paths.count
        guard total > 0 else { return }
        let limit = max(1, min(maxConcurrency, total))
        var nextIdx = 0
        var completed = 0

        await withTaskGroup(of: String?.self) { group in
            func enqueueNext() {
                guard nextIdx < total, !Task.isCancelled else { return }
                let p = paths[nextIdx]
                nextIdx += 1
                group.addTask {
                    let srcURL = URL(fileURLWithPath: p)
                    guard !Task.isCancelled else { return nil }
                    do {
                        try provider.startDownloading(url: srcURL)
                    } catch {
                        return srcURL.lastPathComponent
                    }
                    let deadline = Date().addingTimeInterval(120.0)
                    while !Task.isCancelled && Date() < deadline {
                        if !provider.isDataless(path: srcURL.path) {
                            return srcURL.lastPathComponent
                        }
                        do {
                            try await Task.sleep(nanoseconds: 150_000_000)
                        } catch {
                            provider.cancelDownload(url: srcURL)
                            return nil
                        }
                    }
                    if Task.isCancelled {
                        provider.cancelDownload(url: srcURL)
                        return nil
                    }
                    return srcURL.lastPathComponent
                }
            }

            for _ in 0..<limit {
                enqueueNext()
            }

            for await finishedName in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                completed += 1
                if let name = finishedName {
                    await onProgress(completed, total, name)
                }
                enqueueNext()
            }
        }
    }

    private func finishLocalState(jobToken: String, summary: ImportJobSummary) {
        TroveBackgroundScheduler.shared.finishTask(id: "import.\(jobToken)")
        if activeJobId == jobToken {
            activeHydrationTask?.cancel()
            activeHydrationTask = nil
            activeJob = nil
            activeJobId = nil
            isCancelRequested = false
            progress = nil
            isImporting = false
        }
        lastSummary = summary
    }

    private func applyPayloadToProgress(_ dict: [String: Any], jobToken: String, isFinished: Bool) {
        let total = Self.intValue(dict["totalDiscovered"]) ?? Self.intValue(dict["total"]) ?? progress?.totalFiles ?? 0
        let processed = Self.intValue(dict["processed"]) ?? progress?.processedFiles ?? 0
        let imported = Self.intValue(dict["imported"]) ?? progress?.importedCount ?? 0
        let folders = Self.intValue(dict["foldersCreated"]) ?? progress?.createdFoldersCount ?? 0
        let skipDup = Self.intValue(dict["skippedDuplicates"]) ?? progress?.skippedDuplicates ?? 0
        let skipUnsup = Self.intValue(dict["skippedUnsupported"]) ?? progress?.skippedUnsupported ?? 0
        let failed = Self.intValue(dict["failed"]) ?? progress?.failedCount ?? 0
        let cancelled = (dict["cancelled"] as? Bool) ?? false
        let errStr = (dict["error"] as? String) ?? ""
        let curFile = (dict["currentFile"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? progress?.currentFileName
            ?? ""
        let phaseRaw = (dict["phase"] as? String)?.lowercased()
        let phase = Self.mapPhase(phaseRaw, done: isFinished, cancelled: cancelled, hasError: !errStr.isEmpty)

        var next = progress ?? ImportJobProgress(
            jobId: (dict["jobId"] as? String) ?? jobToken,
            phase: phase,
            totalFiles: total,
            processedFiles: processed,
            importedCount: imported,
            createdFoldersCount: folders,
            skippedDuplicates: skipDup,
            skippedUnsupported: skipUnsup,
            failedCount: failed,
            currentFileName: curFile,
            preserveFolderStructure: true,
            targetFolderId: nil,
            isCancelling: cancelled
        )
        if let jid = dict["jobId"] as? String, !jid.isEmpty {
            next.jobId = jid
        }
        next.phase = phase
        next.totalFiles = max(total, processed)
        next.processedFiles = processed
        next.importedCount = imported
        next.createdFoldersCount = folders
        next.skippedDuplicates = skipDup
        next.skippedUnsupported = skipUnsup
        next.failedCount = failed
        next.currentFileName = curFile
        if cancelled {
            next.isCancelling = true
        }
        progress = next
        let detail = next.currentFileName.isEmpty
            ? "\(next.processedFiles) / \(max(1, next.totalFiles))"
            : "\(next.processedFiles)/\(max(1, next.totalFiles)) · \(next.currentFileName)"
        TroveBackgroundScheduler.shared.updateTask(
            id: "import.\(jobToken)",
            title: next.phase == .scanning
                ? TroveL10n.t("task.import_scanning", fallback: "扫描导入文件")
                : TroveL10n.t("task.import_streaming", fallback: "流式导入素材"),
            detail: detail,
            processed: next.processedFiles,
            total: next.totalFiles,
            progress: next.totalFiles > 0 ? next.fraction : nil
        )
    }

    private nonisolated static func mapPhase(
        _ raw: String?,
        done: Bool,
        cancelled: Bool,
        hasError: Bool
    ) -> ImportJobPhase {
        if cancelled { return .cancelled }
        if done { return hasError ? .failed : .completed }
        switch raw {
        case "scanning", "discovering", "discover", "scan":
            return .scanning
        case "finalizing", "committing", "commit":
            return .finalizing
        case "cancelled", "canceled":
            return .cancelled
        case "failed", "error":
            return .failed
        case "done", "completed", "finished":
            return hasError ? .failed : .completed
        default:
            return .importing
        }
    }

    private nonisolated static func intValue(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let n = any as? NSNumber { return n.intValue }
        return nil
    }

    private nonisolated static func parseSummary(
        from dict: [String: Any],
        rejectedSelfCount: Int,
        targetFolderName: String?
    ) -> ImportJobSummary {
        let imported = intValue(dict["imported"]) ?? 0
        let folders = intValue(dict["foldersCreated"])
            ?? (dict["createdFolders"] as? [Any])?.count
            ?? 0
        let skipDup = intValue(dict["skippedDuplicates"]) ?? 0
        let skipUnsup = intValue(dict["skippedUnsupported"]) ?? 0
        let failed = (intValue(dict["failed"]) ?? 0) + rejectedSelfCount
        let cancelled = (dict["cancelled"] as? Bool) ?? false
        let ids = (dict["ids"] as? [String]) ?? []

        var errors: [String] = []
        if let err = dict["error"] as? String, !err.isEmpty {
            errors.append(err)
        }
        if let notes = dict["notes"] as? [String] {
            for n in notes where !n.isEmpty {
                errors.append(n)
            }
        }
        if let skipped = dict["skipped"] as? [[String: Any]] {
            for entry in skipped.prefix(3) {
                if let reason = entry["reason"] as? String, !reason.isEmpty,
                   !errors.contains(reason)
                {
                    errors.append(reason)
                }
            }
        }

        let paths = dict["importedSources"] as? [String] ?? []
        var entries = ids.enumerated().map { index, id in
            let source = paths.indices.contains(index) ? paths[index] : nil
            return TaskEntry(assetID: id, title: source.map { URL(fileURLWithPath: $0).lastPathComponent } ?? id, status: .success, source: source)
        }
        for entry in dict["skipped"] as? [[String: Any]] ?? [] {
            let path = entry["path"] as? String
            let status: TaskEntry.Status
            switch entry["kind"] as? String {
            case "duplicate": status = .duplicate
            case "failed": status = .failed
            case "cancelled": status = .cancelled
            default: status = .skipped
            }
            entries.append(TaskEntry(title: path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "",
                                     status: status, detail: entry["reason"] as? String ?? "", source: path))
        }
        return ImportJobSummary(
            imported: imported,
            createdFolders: folders,
            skippedDuplicates: skipDup,
            skippedUnsupported: skipUnsup,
            failed: failed,
            cancelled: cancelled,
            errors: errors,
            importedIds: ids,
            targetFolderName: targetFolderName, results: entries
        )
    }

    nonisolated static func formatSummaryToast(_ s: ImportJobSummary, hadRejectedSelf: Bool = false) -> String {
        if s.cancelled {
            if s.imported > 0 {
                return "已取消导入（已入库 \(s.imported) 项）"
            }
            return "已取消导入"
        }

        var parts: [String] = []
        if s.imported > 0 {
            if let folder = s.targetFolderName, !folder.isEmpty {
                parts.append("已导入 \(s.imported) 项至「\(folder)」")
            } else {
                parts.append("已导入 \(s.imported) 项")
            }
        }
        if s.createdFolders > 0 {
            parts.append("新建 \(s.createdFolders) 个文件夹")
        }
        if s.skippedDuplicates > 0 {
            parts.append("跳过 \(s.skippedDuplicates) 项重复")
        }
        if s.skippedUnsupported > 0 {
            parts.append("跳过 \(s.skippedUnsupported) 项不支持")
        }
        if s.failed > 0 {
            parts.append("失败 \(s.failed) 项")
        }

        if parts.isEmpty {
            if hadRejectedSelf {
                return "不能导入当前资源库自身或其目录"
            }
            if let firstErr = s.errors.first, !firstErr.isEmpty {
                return firstErr
            }
            return "未发现可导入的素材"
        }
        if s.imported == 0 && hadRejectedSelf && s.skippedDuplicates == 0 && s.skippedUnsupported == 0 {
            return "不能导入当前资源库自身或其目录"
        }
        if s.imported == 0 && s.failed > 0, let firstErr = s.errors.first, !firstErr.isEmpty {
            return "\(parts.joined(separator: " · "))：\(firstErr)"
        }
        return parts.joined(separator: " · ")
    }
}

private final class ResumeOnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func tryClaim() -> Bool {
        lock.withLock {
            if claimed { return false }
            claimed = true
            return true
        }
    }
}

private struct ImportRetrySettings: Codable {
    let folder: String?
    let preserve: Bool
    let tags: [String]
    let url: String?
}

extension AppState {
    func retryIngest(_ receipt: TaskReceipt, entries: [TaskEntry]) {
        guard workbench.libraryID == receipt.libraryID, receipt.kind == .ingest, !receipt.isActive,
              let data = receipt.context, let settings = try? JSONDecoder().decode(ImportRetrySettings.self, from: data),
              guardWritableForLibraryMutation() else { return }
        if let folder = settings.folder, !flatFolders.contains(where: { $0.id == folder }) || isFolderHiddenInLockedVault(folder) {
            showToast(WorkText.t("invalid"), severity: .warning)
            return
        }
        let requested = Set(entries.map(\.id))
        let matching = receipt.entries.filter { requested.contains($0.id) && $0.status.requiresAttention }
        let paths = OrderedAssetSet(matching.compactMap(\.source)).ids
        guard !paths.isEmpty, !importController.isImporting else { return }
        Task { @MainActor in
            guard workbench.libraryID == receipt.libraryID else { return }
            let result = await importController.importURLs(
                paths.map { URL(fileURLWithPath: $0) }, appState: self, targetFolderId: settings.folder,
                preserveFolderStructure: settings.preserve, autoTags: settings.tags, sourceURL: settings.url,
                skipDuplicates: true, useCurrentFolder: false)
            guard workbench.libraryID == receipt.libraryID, var updated = workbench.receipts.first(where: { $0.id == receipt.id }),
                  let rows = result.results else { return }
            let resolved = Set(rows.filter { $0.status == .success || $0.status == .duplicate }.compactMap(\.source))
            for index in updated.entries.indices where requested.contains(updated.entries[index].id) {
                guard let path = updated.entries[index].source, resolved.contains(path),
                      let replacement = rows.first(where: { $0.source == path }) else { continue }
                let id = updated.entries[index].id
                updated.entries[index] = replacement
                updated.entries[index].id = id
            }
            workbench.record(updated)
        }
    }
}
