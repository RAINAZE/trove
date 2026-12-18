import AppKit
import Combine
import Foundation

// MARK: - 1. LibraryOperationsController (Create / Migrate / Mount / Apple Photos / Maintenance / Conflicts)

/// Owns all long-running library lifecycle, migration, mount, Apple Photos import, conflict recovery,
/// and maintenance jobs detached from SwiftUI sheet lifecycles so closing any wizard or dialog lets
/// every job keep running out of sight with live Activity Queue tracking and completion toasts.
@MainActor
final class LibraryOperationsController: ObservableObject {
    let sessionId: UUID

    // MARK: Eagle Migration
    @Published private(set) var isMigratingEagle: Bool = false
    @Published private(set) var isCancellingEagleMigration: Bool = false
    @Published private(set) var eagleMigrateSourcePath: String = ""
    @Published private(set) var eagleMigrateDestPath: String = ""
    @Published private(set) var eagleMigrateFileMode: MigrationFileCopyMode = .clonefile
    @Published private(set) var eagleMigrateSnapshot: MigrationPollSnapshot? = nil
    @Published private(set) var eagleMigrateStartError: String? = nil
    @Published private(set) var eagleFinalMigratedPath: String = ""

    private var eagleMigrateHandle: TroveMigrateHandle? = nil
    private var eagleMigratePollTask: Task<Void, Never>? = nil

    // MARK: Managed `.trovelib` Creation
    @Published private(set) var isCreatingLibrary: Bool = false
    @Published private(set) var creatingLibraryName: String = ""
    @Published private(set) var createLibraryError: String? = nil
    @Published private(set) var lastCreatedLibraryPath: String? = nil
    private var createLibraryTask: Task<Void, Never>? = nil

    // MARK: In-Place Folder Mount
    @Published private(set) var isMountingInPlace: Bool = false
    @Published private(set) var mountingInPlaceName: String = ""
    @Published private(set) var mountingInPlacePath: String = ""
    @Published private(set) var mountInPlaceError: String? = nil
    @Published private(set) var lastMountInPlaceResult: InPlaceMountResult? = nil
    private var mountInPlaceTask: Task<Void, Never>? = nil

    // MARK: Apple Photos Mount
    @Published private(set) var isMountingApplePhotos: Bool = false
    @Published private(set) var mountApplePhotosError: String? = nil
    @Published private(set) var lastMountApplePhotosResult: InPlaceMountResult? = nil
    private var mountApplePhotosTask: Task<Void, Never>? = nil

    // MARK: Apple Photos Selective Album Import
    @Published private(set) var isImportingApplePhotos: Bool = false
    @Published private(set) var applePhotosImportDone: Int = 0
    @Published private(set) var applePhotosImportTotal: Int = 0
    @Published private(set) var applePhotosImportCurrentName: String = ""
    @Published private(set) var lastApplePhotosImportResult: AppState.ApplePhotosSelectiveImportResult? = nil
    private var applePhotosImportTask: Task<Void, Never>? = nil

    // MARK: Cloud Sync Conflict Resolution
    @Published private(set) var isResolvingSyncConflict: Bool = false
    @Published private(set) var syncConflictError: String? = nil
    @Published private(set) var lastSyncConflictReport: SyncConflictResolveReport? = nil
    @Published private(set) var lastSyncConflictStrategyTitle: String = ""
    private var syncConflictTask: Task<Void, Never>? = nil

    // MARK: Library Maintenance (Snapshot, Missing Scan, Auto-Relink, Empty Trash)
    @Published private(set) var isLoadingMissing: Bool = false
    @Published private(set) var missingEntries: [MissingItemEntry] = []
    @Published private(set) var isRelinkingMissing: Bool = false
    @Published private(set) var isCreatingSnapshot: Bool = false
    @Published private(set) var isLoadingSnapshots: Bool = false
    @Published private(set) var isRestoringSnapshot: Bool = false
    @Published private(set) var snapshotEntries: [AppState.ManagedSnapshotEntry] = []
    @Published private(set) var snapshotDir: String = ""
    @Published private(set) var isEmptyingTrash: Bool = false
    @Published private(set) var lastSnapshot: LibrarySnapshotResult? = nil
    @Published var maintenanceFeedback: String? = nil
    @Published var maintenanceFeedbackIsWarning: Bool = false

    private var loadMissingTask: Task<Void, Never>? = nil
    private var activeMissingTaskId: String? = nil
    private var snapshotTask: Task<Void, Never>? = nil
    private var relinkTask: Task<Void, Never>? = nil
    private var emptyTrashTask: Task<Void, Never>? = nil

    // MARK: Batch Operations (Batch Rename / Smart Rule)
    @Published private(set) var isRunningBatchRename: Bool = false
    @Published private(set) var applyingSmartRuleId: String? = nil
    @Published private(set) var lastSmartRuleFeedback: (message: String, isWarning: Bool)? = nil

    init(sessionId: UUID) {
        self.sessionId = sessionId
    }

    var hasActiveOperations: Bool {
        isMigratingEagle
            || isCreatingLibrary
            || isMountingInPlace
            || isMountingApplePhotos
            || isImportingApplePhotos
            || isResolvingSyncConflict
            || isLoadingMissing
            || isRelinkingMissing
            || isCreatingSnapshot
            || isEmptyingTrash
            || isRunningBatchRename
            || applyingSmartRuleId != nil
    }

    var hasActiveOrFinishedEagleMigration: Bool {
        isMigratingEagle || eagleMigrateSnapshot != nil || eagleMigrateStartError != nil
    }

    private var sidSuffix: String {
        String(sessionId.uuidString.prefix(8))
    }

    // MARK: - Eagle `.library` -> `.trovelib` Background Migration

    func startEagleMigration(
        sourcePath: String,
        destinationParentDir: URL,
        destinationURL: URL,
        options: MigrationStartOptions,
        appState: AppState
    ) {
        guard !isMigratingEagle else { return }

        let dstPath = destinationURL.path
        let stateDir = TrovePaths.stateRoot().path
        eagleMigrateSourcePath = sourcePath
        eagleMigrateDestPath = dstPath
        eagleMigrateFileMode = options.fileMode
        eagleFinalMigratedPath = dstPath
        eagleMigrateStartError = nil
        eagleMigrateSnapshot = nil
        isCancellingEagleMigration = false

        eagleMigratePollTask?.cancel()
        eagleMigratePollTask = nil

        let fm = FileManager.default
        if !fm.fileExists(atPath: destinationParentDir.path),
           appState.cloudProvider.canAutoCreateCloudParentDirectory(destinationParentDir)
        {
            do {
                try fm.createDirectory(at: destinationParentDir, withIntermediateDirectories: true)
            } catch {
                eagleMigrateStartError = TroveL10n.f("wizard.migrate.err.mkdir", fallback: "无法自动创建目标存放目录：%@", error.localizedDescription)
                return
            }
        }

        guard let handle = TroveMigrateHandle.start(
            sourcePath: sourcePath,
            destinationPath: dstPath,
            stateDir: stateDir,
            options: options
        ) else {
            if let detail = TroveLibraryHandle.lastError()?.displayText, !detail.isEmpty {
                eagleMigrateStartError = TroveL10n.f("wizard.migrate.err.start_detail", fallback: "无法启动迁移任务：%@", detail)
            } else {
                eagleMigrateStartError = TroveL10n.t("wizard.migrate.err.start_perm", fallback: "无法启动迁移任务，请检查源库与目标目录权限")
            }
            return
        }

        eagleMigrateHandle = handle
        isMigratingEagle = true

        let taskId = "lib.migrate.eagle.\(sidSuffix)"
        let dstDisplayName = destinationURL.deletingPathExtension().lastPathComponent
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .libraryMigrate,
            title: TroveL10n.t("task.eagle_migrate", fallback: "迁移 Eagle 资源库"),
            detail: dstDisplayName,
            total: 0,
            canCancel: true,
            onOpenUI: { [weak appState] in
                appState?.openSetupWizard(.migrate(preselectedSource: sourcePath))
            },
            onCancel: { [weak self] in
                self?.cancelEagleMigration()
            }
        )

        if let initialSnap = handle.poll() {
            eagleMigrateSnapshot = initialSnap
            updateEagleMigrationProgress(taskId: taskId, snap: initialSnap)
            if initialSnap.isDone {
                completeEagleMigration(taskId: taskId, snap: initialSnap, appState: appState)
                return
            }
        }

        eagleMigratePollTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled, let self, let activeHandle = self.eagleMigrateHandle else { break }
                if let snap = activeHandle.poll() {
                    self.eagleMigrateSnapshot = snap
                    self.updateEagleMigrationProgress(taskId: taskId, snap: snap)
                    if snap.isDone {
                        self.completeEagleMigration(taskId: taskId, snap: snap, appState: appState)
                        break
                    }
                }
            }
        }
    }

    private func updateEagleMigrationProgress(taskId: String, snap: MigrationPollSnapshot) {
        let detail: String
        if isCancellingEagleMigration {
            detail = TroveL10n.t("wizard.migrate.s3.cancelling_btn", fallback: "正在取消并清理…")
        } else if snap.totalItems > 0 {
            detail = "\(TroveFormat.count(snap.processedItems)) / \(TroveFormat.count(snap.totalItems))"
        } else if !snap.message.isEmpty {
            detail = snap.message
        } else {
            detail = URL(fileURLWithPath: eagleMigrateDestPath).deletingPathExtension().lastPathComponent
        }
        TroveBackgroundScheduler.shared.updateTask(
            id: taskId,
            detail: detail,
            processed: snap.processedItems,
            total: snap.totalItems,
            progress: snap.totalItems > 0 ? snap.fraction : nil
        )
    }

    private func completeEagleMigration(taskId: String, snap: MigrationPollSnapshot, appState: AppState?) {
        if let finalDst = snap.dstPath, !finalDst.isEmpty {
            eagleFinalMigratedPath = finalDst
        }
        isMigratingEagle = false
        isCancellingEagleMigration = false
        eagleMigrateHandle = nil
        eagleMigratePollTask = nil
        TroveBackgroundScheduler.shared.finishTask(id: taskId)

        guard let appState else { return }
        let finalPath = eagleFinalMigratedPath.isEmpty ? eagleMigrateDestPath : eagleFinalMigratedPath
        if snap.succeeded {
            let name = URL(fileURLWithPath: finalPath).deletingPathExtension().lastPathComponent
            let migratedCount = max(snap.processedItems, snap.totalItems)
            if appState.shouldPersistUserPreferences {
                appState.recordRecentLibrary(path: finalPath, name: name, count: migratedCount, kind: .troveManaged)
            }
            if appState.showSetupWizard == nil {
                appState.showToast(
                    TroveL10n.f("task.eagle_migrate.done_toast", fallback: "Eagle 资源库迁移完成（%@ 项）", TroveFormat.count(migratedCount)),
                    severity: .success,
                    viewActionTitle: TroveL10n.t("wizard.migrate.s3.open_now", fallback: "立即打开新资源库")
                ) { [weak appState] in
                    appState?.openLibrary(path: finalPath)
                }
            }
        } else if snap.cancelled {
            if appState.showSetupWizard == nil {
                appState.showToast(TroveL10n.t("wizard.migrate.s3.cancelled_title", fallback: "已取消迁移"), severity: .info)
            }
        } else if appState.showSetupWizard == nil {
            let msg = snap.errorMessage ?? TroveL10n.t("wizard.migrate.s3.failed_default", fallback: "迁移未能完成，已自动清理临时目录。")
            appState.showToast(msg, severity: .warning)
        }
    }

    func cancelEagleMigration() {
        guard let handle = eagleMigrateHandle, !isCancellingEagleMigration else { return }
        isCancellingEagleMigration = true
        handle.cancel()
    }

    func resetEagleMigrationIfIdle() {
        guard !isMigratingEagle else { return }
        eagleMigrateHandle = nil
        eagleMigratePollTask?.cancel()
        eagleMigratePollTask = nil
        eagleMigrateSnapshot = nil
        eagleMigrateStartError = nil
        isCancellingEagleMigration = false
    }

    // MARK: - Create Managed `.trovelib` Library

    func startCreateManagedLibrary(
        at parentDir: URL,
        name: String,
        openAfter: Bool = true,
        initialImportURLs: [URL] = [],
        openImportPanelAfterIfEmpty: Bool = false,
        appState: AppState,
        onCompleted: (@MainActor (Result<String, LibraryOperationError>) -> Void)? = nil
    ) {
        guard !isCreatingLibrary else { return }
        isCreatingLibrary = true
        creatingLibraryName = name
        createLibraryError = nil
        lastCreatedLibraryPath = nil

        let taskId = "lib.create.\(sidSuffix)"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .libraryCreate,
            title: TroveL10n.t("task.library_create", fallback: "新建资源库"),
            detail: name,
            total: 0,
            canCancel: false,
            onOpenUI: { [weak appState] in
                appState?.openSetupWizard(.create)
            }
        )

        createLibraryTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            guard let self, let appState else { return }
            let res = await appState.createManagedLibrary(
                at: parentDir,
                name: name,
                openAfter: openAfter,
                initialImportURLs: initialImportURLs
            )
            self.isCreatingLibrary = false
            self.creatingLibraryName = ""
            self.createLibraryTask = nil

            switch res {
            case .success(let createdPath):
                self.lastCreatedLibraryPath = createdPath
                self.createLibraryError = nil
                if appState.showSetupWizard == nil {
                    appState.showToast(
                        TroveL10n.f("task.library_create.done_toast", fallback: "已创建并打开资源库「%@」", name),
                        severity: .success
                    )
                }
                if openImportPanelAfterIfEmpty && initialImportURLs.isEmpty {
                    Task { @MainActor [weak appState] in
                        for _ in 0..<40 {
                            guard let appState else { return }
                            if appState.libHandle != nil && !appState.isLoadingLibrary { break }
                            try? await Task.sleep(nanoseconds: 50_000_000)
                        }
                        if let appState, appState.libHandle != nil && appState.isWritable {
                            appState.importFilesPanel()
                        }
                    }
                }
            case .failure(let err):
                self.createLibraryError = err.localizedDescription
            }
            onCompleted?(res)
        }
    }

    func resetCreateLibraryFeedbackIfIdle() {
        guard !isCreatingLibrary else { return }
        createLibraryError = nil
    }

    // MARK: - Mount In-Place Local Folder (Non-Blocking Initial Scan)

    func startMountInPlaceFolder(
        path: String,
        name: String?,
        ignoreGlobs: [String],
        appState: AppState
    ) {
        guard !isMountingInPlace else { return }
        let displayName = (name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? name!.trimmingCharacters(in: .whitespacesAndNewlines)
            : URL(fileURLWithPath: path).lastPathComponent

        isMountingInPlace = true
        mountingInPlaceName = displayName
        mountingInPlacePath = path
        mountInPlaceError = nil
        lastMountInPlaceResult = nil

        let taskId = "lib.mount.inplace.\(sidSuffix)"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .libraryMount,
            title: TroveL10n.t("task.library_mount", fallback: "挂载并扫描本地文件夹"),
            detail: displayName,
            total: 0,
            canCancel: false,
            onOpenUI: { [weak appState] in
                appState?.openSetupWizard(.mountInPlace)
            }
        )

        mountInPlaceTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            guard let self, let appState else { return }
            let res = await appState.mountInPlaceFolder(
                path: path,
                name: name,
                ignoreGlobs: ignoreGlobs
            )
            self.isMountingInPlace = false
            self.mountingInPlaceName = ""
            self.mountInPlaceTask = nil

            switch res {
            case .success(let info):
                self.lastMountInPlaceResult = info
                self.mountInPlaceError = nil
                if appState.showSetupWizard == nil && appState.libraryPath == info.path {
                    appState.showToast(
                        TroveL10n.f(
                            "task.library_mount.done_toast",
                            fallback: "已挂载「%@」· 首扫 %@ 项素材",
                            info.name,
                            TroveFormat.count(info.itemCount)
                        ),
                        severity: .success
                    )
                }
            case .failure(let err):
                self.mountInPlaceError = err.localizedDescription
            }
        }
    }

    func resetMountInPlaceFeedbackIfIdle() {
        guard !isMountingInPlace else { return }
        mountInPlaceError = nil
        lastMountInPlaceResult = nil
    }

    // MARK: - Mount Apple Photos Library

    func startMountApplePhotos(displayName: String, appState: AppState) {
        guard !isMountingApplePhotos else { return }
        isMountingApplePhotos = true
        mountApplePhotosError = nil
        lastMountApplePhotosResult = nil

        let taskId = "lib.mount.apple_photos.\(sidSuffix)"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .applePhotosSync,
            title: TroveL10n.t("task.apple_photos_mount", fallback: "挂载 Apple 照片资源库"),
            detail: displayName,
            total: 0,
            canCancel: true,
            onOpenUI: { [weak appState] in
                appState?.openSetupWizard(.mountApplePhotos)
            },
            onCancel: { [weak appState] in
                appState?.applePhotosSync.cancelActiveSync()
            }
        )

        mountApplePhotosTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            guard let self, let appState else { return }
            let res = await appState.mountApplePhotosLibrary(displayName: displayName)
            self.isMountingApplePhotos = false
            self.mountApplePhotosTask = nil
            switch res {
            case .success(let mounted):
                self.lastMountApplePhotosResult = mounted
                self.mountApplePhotosError = nil
            case .failure(let err):
                self.mountApplePhotosError = err.localizedDescription
            }
        }
    }

    func resetMountApplePhotosFeedbackIfIdle() {
        guard !isMountingApplePhotos else { return }
        mountApplePhotosError = nil
        lastMountApplePhotosResult = nil
    }

    // MARK: - Selective Apple Photos Album Import

    func startApplePhotosSelectiveImport(
        albumLocalIds: [String],
        targetFolderId: String?,
        version: ApplePhotosVersionMode,
        allowCloudDownload: Bool,
        allowReimportDuplicates: Bool = false,
        appState: AppState
    ) {
        guard !isImportingApplePhotos, !albumLocalIds.isEmpty else { return }
        isImportingApplePhotos = true
        lastApplePhotosImportResult = nil
        applePhotosImportDone = 0
        applePhotosImportTotal = 0
        applePhotosImportCurrentName = TroveL10n.t("apple_photos.import.scanning", fallback: "正在读取所选相簿…")

        let taskId = "import.apple_photos.\(sidSuffix)"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .applePhotosImport,
            title: TroveL10n.t("task.apple_photos_import", fallback: "从 Apple 照片导入相簿"),
            detail: applePhotosImportCurrentName,
            total: 0,
            canCancel: true,
            onOpenUI: { [weak appState] in
                appState?.showApplePhotosImportSheet = true
            },
            onCancel: { [weak self] in
                self?.cancelApplePhotosSelectiveImport()
            }
        )

        applePhotosImportTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            guard let self, let appState else { return }
            let res = await appState.importAlbumsFromApplePhotosToCurrentLibrary(
                albumLocalIds: albumLocalIds,
                targetFolderId: targetFolderId,
                version: version,
                allowCloudDownload: allowCloudDownload,
                allowReimportDuplicates: allowReimportDuplicates
            ) { [weak self] done, total, name in
                guard let self else { return }
                self.applePhotosImportDone = done
                self.applePhotosImportTotal = total
                self.applePhotosImportCurrentName = name
                let detail = name.isEmpty ? "\(done)/\(max(1, total))" : "\(done)/\(max(1, total)) · \(name)"
                TroveBackgroundScheduler.shared.updateTask(
                    id: taskId,
                    detail: detail,
                    processed: done,
                    total: total,
                    progress: total > 0 ? Double(done) / Double(total) : nil
                )
            }
            self.isImportingApplePhotos = false
            self.applePhotosImportCurrentName = ""
            self.applePhotosImportTask = nil
            self.lastApplePhotosImportResult = res
        }
    }

    func cancelApplePhotosSelectiveImport() {
        applePhotosImportTask?.cancel()
        applePhotosImportTask = nil
        isImportingApplePhotos = false
        applePhotosImportCurrentName = ""
        TroveBackgroundScheduler.shared.finishTask(id: "import.apple_photos.\(sidSuffix)")
    }

    // MARK: - Cloud Sync Conflict Resolution

    func startResolveSyncConflicts(
        strategy: String,
        strategyTitle: String,
        conflictFile: String?,
        selectedNSFileVersion: CloudVersionDescriptor?,
        revealBackupAfter: Bool,
        appState: AppState
    ) {
        guard !isResolvingSyncConflict else { return }
        isResolvingSyncConflict = true
        syncConflictError = nil
        lastSyncConflictReport = nil
        lastSyncConflictStrategyTitle = strategyTitle

        let taskId = "cloud.conflict.\(sidSuffix)"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .cloudConflict,
            title: TroveL10n.t("task.cloud_conflict", fallback: "恢复云同步冲突"),
            detail: strategyTitle,
            total: 0,
            canCancel: false,
            onOpenUI: { [weak appState] in
                appState?.openBatchSheet(.syncConflict)
            }
        )

        syncConflictTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
                AppState.cleanupConflictStageDirectory()
            }
            guard let self, let appState else { return }
            let outcome = await appState.resolveUnifiedConflicts(
                strategy: strategy,
                conflictFile: conflictFile,
                selectedNSFileVersion: selectedNSFileVersion
            )
            self.isResolvingSyncConflict = false
            self.syncConflictTask = nil

            if let rep = outcome.report {
                self.lastSyncConflictReport = rep
                if revealBackupAfter, !rep.archiveDir.isEmpty {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: rep.archiveDir)])
                }
                if appState.activeBatchSheet != .syncConflict {
                    appState.showToast(
                        TroveL10n.f("task.cloud_conflict.done_toast", fallback: "云同步冲突已恢复（%@）", strategyTitle),
                        severity: .success
                    )
                }
            } else {
                let err = outcome.errorMessage ?? "冲突恢复未成功，请检查文件权限或在 Finder 中手动处理"
                self.syncConflictError = err
                if appState.activeBatchSheet != .syncConflict {
                    appState.showToast(err, severity: .warning)
                }
            }
        }
    }

    func resetSyncConflictReportIfIdle() {
        guard !isResolvingSyncConflict else { return }
        lastSyncConflictReport = nil
        syncConflictError = nil
    }

    // MARK: - Maintenance: Missing Files, Snapshots, Auto-Relink, Empty Trash

    func refreshMissingList(appState: AppState) {
        loadMissingTask?.cancel()
        if let prevId = activeMissingTaskId {
            TroveBackgroundScheduler.shared.finishTask(id: prevId)
        }
        isLoadingMissing = true

        let taskId = "maint.missing.\(sidSuffix).\(UUID().uuidString.prefix(6))"
        activeMissingTaskId = taskId
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .maintenance,
            title: TroveL10n.t("task.scan_missing", fallback: "扫描缺失文件"),
            detail: appState.libraryName,
            total: 0,
            canCancel: true,
            onOpenUI: { [weak appState] in
                appState?.openBatchSheet(.maintenance)
            },
            onCancel: { [weak self] in
                self?.loadMissingTask?.cancel()
                self?.loadMissingTask = nil
                self?.isLoadingMissing = false
                if let activeId = self?.activeMissingTaskId {
                    TroveBackgroundScheduler.shared.finishTask(id: activeId)
                    self?.activeMissingTaskId = nil
                }
            }
        )

        loadMissingTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
                if self?.activeMissingTaskId == taskId {
                    self?.activeMissingTaskId = nil
                }
            }
            guard let self, let appState else { return }
            let entries = await appState.loadMissingItemsAsync()
            guard !Task.isCancelled else { return }
            self.missingEntries = entries
            self.isLoadingMissing = false
            self.loadMissingTask = nil
        }
    }

    func startCreateSnapshot(destinationURL: URL, appState: AppState) {
        guard !isCreatingSnapshot else { return }
        isCreatingSnapshot = true
        maintenanceFeedback = nil

        let taskId = "maint.snapshot.\(sidSuffix)"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .maintenance,
            title: TroveL10n.t("task.create_snapshot", fallback: "创建一致性库快照"),
            detail: destinationURL.lastPathComponent,
            total: 0,
            canCancel: false,
            onOpenUI: { [weak appState] in
                appState?.openBatchSheet(.maintenance)
            }
        )

        snapshotTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            guard let self, let appState else { return }
            let res = await appState.createLibrarySnapshot(destinationURL: destinationURL)
            self.isCreatingSnapshot = false
            self.snapshotTask = nil
            if let res {
                self.lastSnapshot = res
                self.maintenanceFeedback = "快照创建成功：\(TroveFormat.bytesU64(res.bytes))"
                self.maintenanceFeedbackIsWarning = false
                self.refreshSnapshotList(appState: appState)
                if appState.activeBatchSheet != .maintenance {
                    appState.showToast(
                        "快照创建成功：\(TroveFormat.bytesU64(res.bytes))",
                        severity: .success,
                        viewActionTitle: TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示")
                    ) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: res.path)])
                    }
                }
            } else {
                let err = "创建库快照失败，请确保目标路径位于当前资源库外且有写入权限。"
                self.maintenanceFeedback = err
                self.maintenanceFeedbackIsWarning = true
                if appState.activeBatchSheet != .maintenance {
                    appState.showToast(err, severity: .warning)
                }
            }
        }
    }

    func refreshSnapshotList(appState: AppState) {
        guard !isLoadingSnapshots else { return }
        isLoadingSnapshots = true
        Task { @MainActor [weak self, weak appState] in
            guard let self, let appState else { return }
            let listing = await appState.listLibrarySnapshots()
            self.snapshotDir = listing.dir
            self.snapshotEntries = listing.snapshots
            self.isLoadingSnapshots = false
        }
    }

    func startCreateManagedSnapshot(appState: AppState) {
        guard !isCreatingSnapshot else { return }
        isCreatingSnapshot = true
        maintenanceFeedback = nil

        let taskId = "maint.snapshot.\(sidSuffix)"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .maintenance,
            title: TroveL10n.t("task.create_snapshot", fallback: "创建一致性库快照"),
            detail: appState.libraryName,
            total: 0,
            canCancel: false,
            onOpenUI: { [weak appState] in
                appState?.openBatchSheet(.maintenance)
            }
        )

        snapshotTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            guard let self, let appState else { return }
            let res = await appState.createManagedLibrarySnapshot()
            self.isCreatingSnapshot = false
            self.snapshotTask = nil
            if let res {
                self.lastSnapshot = res
                self.maintenanceFeedback = "已创建托管快照：\(TroveFormat.bytesU64(res.bytes))"
                self.maintenanceFeedbackIsWarning = false
                self.refreshSnapshotList(appState: appState)
            } else {
                self.maintenanceFeedback = "创建托管快照失败，请检查磁盘空间与权限。"
                self.maintenanceFeedbackIsWarning = true
            }
        }
    }

    func startRestoreSnapshot(path: String, appState: AppState) {
        guard !isRestoringSnapshot && !isCreatingSnapshot else { return }
        isRestoringSnapshot = true
        maintenanceFeedback = nil

        let taskId = "maint.snapshot_restore.\(sidSuffix)"
        let snapName = URL(fileURLWithPath: path).lastPathComponent
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .maintenance,
            title: "从快照恢复资源库",
            detail: snapName,
            total: 0,
            canCancel: false,
            onOpenUI: { [weak appState] in
                appState?.openBatchSheet(.maintenance)
            }
        )

        Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            guard let self, let appState else { return }
            let outcome = await appState.restoreLibrarySnapshot(path: path)
            self.isRestoringSnapshot = false
            if outcome.ok {
                let backupHint = outcome.backupPath.map { "（恢复前自动热备：\($0)）" } ?? ""
                self.maintenanceFeedback = "已从快照「\(snapName)」恢复数据库\(backupHint)"
                self.maintenanceFeedbackIsWarning = false
                self.refreshSnapshotList(appState: appState)
                self.refreshMissingList(appState: appState)
            } else {
                self.maintenanceFeedback = outcome.errorMessage ?? "从快照恢复失败"
                self.maintenanceFeedbackIsWarning = true
            }
        }
    }

    func startRelinkSingleItem(item: MissingItemEntry, newFileURL: URL, appState: AppState) {
        guard !isRelinkingMissing else { return }
        isRelinkingMissing = true
        let taskId = "maint.relink.\(sidSuffix)"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .maintenance,
            title: TroveL10n.t("task.relink_missing", fallback: "重定位缺失文件"),
            detail: item.name,
            total: 0,
            canCancel: false,
            onOpenUI: { [weak appState] in
                appState?.openBatchSheet(.maintenance)
            }
        )

        relinkTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            guard let self, let appState else { return }
            let res = await appState.relinkMissingItem(itemId: item.id, newFileURL: newFileURL)
            self.isRelinkingMissing = false
            self.relinkTask = nil
            self.refreshMissingList(appState: appState)
            if res.succeeded {
                self.maintenanceFeedback = "已成功重定位「\(item.name)」"
                self.maintenanceFeedbackIsWarning = false
            } else {
                self.maintenanceFeedback = res.message ?? "重定位失败"
                self.maintenanceFeedbackIsWarning = true
            }
        }
    }

    func startAutoRelinkDirectory(dirURL: URL, appState: AppState) {
        guard !isRelinkingMissing else { return }
        isRelinkingMissing = true
        let taskId = "maint.relink.\(sidSuffix)"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .maintenance,
            title: TroveL10n.t("task.auto_relink", fallback: "批量自动重定位缺失文件"),
            detail: dirURL.lastPathComponent,
            total: 0,
            canCancel: false,
            onOpenUI: { [weak appState] in
                appState?.openBatchSheet(.maintenance)
            }
        )

        relinkTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            guard let self, let appState else { return }
            let (relinked, remaining) = await appState.autoRelinkMissingItems(in: dirURL)
            self.isRelinkingMissing = false
            self.relinkTask = nil
            self.refreshMissingList(appState: appState)
            let msg = "批量自动重定位完成：成功 \(relinked) 项，仍缺失 \(remaining) 项。"
            self.maintenanceFeedback = msg
            self.maintenanceFeedbackIsWarning = (relinked == 0)
            if appState.activeBatchSheet != .maintenance {
                appState.showToast(msg, severity: relinked > 0 ? .success : .warning)
            }
        }
    }

    func startEmptyTrash(appState: AppState) {
        guard !isEmptyingTrash else { return }
        isEmptyingTrash = true
        let taskId = "maint.empty_trash.\(sidSuffix)"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .maintenance,
            title: TroveL10n.t("task.empty_trash", fallback: "清空废纸篓"),
            detail: "\(TroveFormat.count(appState.deletedCount)) 项",
            total: 0,
            canCancel: false
        )

        emptyTrashTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            guard let self, let appState else { return }
            let ok = await appState.emptyTrash()
            self.isEmptyingTrash = false
            self.emptyTrashTask = nil
            if ok {
                self.maintenanceFeedback = "废纸篓已清空。"
                self.maintenanceFeedbackIsWarning = false
            } else {
                self.maintenanceFeedback = "清空废纸篓未执行。"
                self.maintenanceFeedbackIsWarning = true
            }
        }
    }

    // MARK: - Batch Rename & Smart Rule Execution

    func runBatchRename(
        ids: [String],
        request: BatchRenameRequest,
        appState: AppState,
        onCompleted: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard !isRunningBatchRename, !ids.isEmpty else { return }
        isRunningBatchRename = true
        let taskId = "batch.rename.\(sidSuffix)"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .batchOperation,
            title: TroveL10n.t("task.batch_rename", fallback: "批量重命名"),
            detail: "\(TroveFormat.count(ids.count)) 项",
            total: ids.count,
            canCancel: false
        )

        Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
                self?.isRunningBatchRename = false
            }
            guard let appState else { return }
            let ok = await appState.executeBatchRename(ids: ids, request: request)
            onCompleted?(ok)
        }
    }

    func runSmartRule(
        _ preview: RulePreview,
        selected: Set<String>,
        appState: AppState,
        onCompleted: (@MainActor ((matched: Int, succeeded: Bool, errorMessage: String?)) -> Void)? = nil
    ) {
        guard applyingSmartRuleId == nil else { return }
        let rule = preview.rule
        applyingSmartRuleId = rule.id
        let taskId = "batch.rule.\(sidSuffix)"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .batchOperation,
            title: TroveL10n.t("task.apply_rule", fallback: "应用手动规则"),
            detail: rule.name,
            total: selected.count,
            canCancel: false
        )

        Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
                self?.applyingSmartRuleId = nil
            }
            guard let self, let appState else { return }
            let outcome = await appState.commitRule(preview, selected: selected)
            guard preview.lib === appState.libHandle else { return }
            if outcome.succeeded {
                let msg = TroveL10n.f("batchops.s2.rule.processed", fallback: "规则「%@」已处理 %lld 项素材", rule.name, outcome.matched)
                self.lastSmartRuleFeedback = (msg, false)
                if !appState.showSmartRulesSheet {
                    appState.showToast(msg, severity: .success)
                }
            } else {
                let msg = outcome.errorMessage ?? TroveL10n.f("batchops.s2.rule.apply_failed", fallback: "应用规则「%@」写入失败", rule.name)
                self.lastSmartRuleFeedback = (msg, true)
                if !appState.showSmartRulesSheet {
                    appState.showToast(msg, severity: .warning)
                }
            }
            onCompleted?(outcome)
        }
    }

    // MARK: - Lifecycle Cleanup

    /// Clears library-scoped maintenance/conflict/photos-import state when switching libraries,
    /// while preserving library-independent tasks (Eagle migration, new library creation, folder mount).
    func resetLibraryScopedState() {
        loadMissingTask?.cancel()
        loadMissingTask = nil
        isLoadingMissing = false
        missingEntries = []
        lastSnapshot = nil
        maintenanceFeedback = nil
        if let prevId = activeMissingTaskId {
            TroveBackgroundScheduler.shared.finishTask(id: prevId)
            activeMissingTaskId = nil
        }

        if isImportingApplePhotos {
            cancelApplePhotosSelectiveImport()
        }
        lastApplePhotosImportResult = nil
        if !isResolvingSyncConflict {
            lastSyncConflictReport = nil
            syncConflictError = nil
        }
    }

    func cancelAllForTermination() {
        cancelEagleMigration()
        eagleMigratePollTask?.cancel()
        eagleMigratePollTask = nil
        eagleMigrateHandle = nil
        isMigratingEagle = false

        createLibraryTask?.cancel()
        createLibraryTask = nil
        isCreatingLibrary = false

        mountInPlaceTask?.cancel()
        mountInPlaceTask = nil
        isMountingInPlace = false

        mountApplePhotosTask?.cancel()
        mountApplePhotosTask = nil
        isMountingApplePhotos = false

        cancelApplePhotosSelectiveImport()

        syncConflictTask?.cancel()
        syncConflictTask = nil
        isResolvingSyncConflict = false

        loadMissingTask?.cancel()
        loadMissingTask = nil
        isLoadingMissing = false

        let sched = TroveBackgroundScheduler.shared
        sched.finishTask(id: "lib.migrate.eagle.\(sidSuffix)")
        sched.finishTask(id: "lib.create.\(sidSuffix)")
        sched.finishTask(id: "lib.mount.inplace.\(sidSuffix)")
        sched.finishTask(id: "lib.mount.apple_photos.\(sidSuffix)")
        sched.finishTask(id: "import.apple_photos.\(sidSuffix)")
        sched.finishTask(id: "cloud.conflict.\(sidSuffix)")
        if let prevId = activeMissingTaskId {
            sched.finishTask(id: prevId)
            activeMissingTaskId = nil
        }
        sched.finishTask(id: "maint.snapshot.\(sidSuffix)")
        sched.finishTask(id: "maint.relink.\(sidSuffix)")
        sched.finishTask(id: "maint.empty_trash.\(sidSuffix)")
    }
}

