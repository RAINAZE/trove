import AppKit
import Combine
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Shared Detached Job Enums & Types

enum BackgroundExportMode: String, CaseIterable, Identifiable, Sendable {
    case files = "files"
    case contactSheet = "contactSheet"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .files: return TroveL10n.t("export.mode.files", fallback: "文件与转码导出")
        case .contactSheet: return TroveL10n.t("export.mode.contact_sheet", fallback: "联系表 PDF")
        }
    }
}

enum ExportPrivacyPolicy: String, Equatable, Sendable {
    case undecided
    case skipUnsupported
    case allowUnstripped
}

enum DuplicateScanModeOption: String, CaseIterable, Identifiable, Sendable {
    case exact = "exact"
    case similar = "similar"
    case visual = "visual"
    case videoQuality = "video_quality"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .exact: return TroveL10n.t("dup.mode.exact", fallback: "精确 (SHA-1)")
        case .similar: return TroveL10n.t("dup.mode.similar", fallback: "感知 (dHash)")
        case .visual: return TroveL10n.t("dup.mode.visual", fallback: "视觉近重复 (AI)")
        case .videoQuality: return TroveL10n.t("dup.mode.video_quality", fallback: "视频洗版去重")
        }
    }

    var shortHint: String {
        switch self {
        case .exact:
            return TroveL10n.t("dup.mode.exact.hint", fallback: "按文件内容哈希精确比对，100% 字节一致的副本才会归为同组。")
        case .similar:
            return TroveL10n.t("dup.mode.similar.hint", fallback: "基于 64-bit 感知哈希查找缩放、转码或轻度压缩后的视觉相似图片。")
        case .visual:
            return TroveL10n.t("dup.mode.visual.hint", fallback: "融合 SigLIP 2 / Vision FeaturePrint Rev 2 深度特征与团直径校验，检出裁切/调色/连拍近重复。")
        case .videoQuality:
            return TroveL10n.t("dup.mode.video_quality.hint", fallback: "基于 4 帧 256-bit 感知指纹与时长相近聚类，找出同内容不同画质视频；支持同步画质对比与无损元数据洗版合并。")
        }
    }
}

enum DuplicateKeepPolicy: String, CaseIterable, Identifiable, Sendable {
    case highestResolution
    case largestFile
    case losslessFirst
    case highestStar
    case earliest
    case newest

    var id: String { rawValue }

    var label: String {
        switch self {
        case .highestResolution: return TroveL10n.t("dup.ui.keep.highest_res", fallback: "最高分辨率优先")
        case .largestFile: return TroveL10n.t("dup.ui.keep.largest_file", fallback: "最大文件优先")
        case .losslessFirst: return TroveL10n.t("dup.ui.keep.lossless", fallback: "无损格式优先")
        case .highestStar: return TroveL10n.t("dup.ui.keep.highest_star", fallback: "最高星级优先")
        case .earliest: return TroveL10n.t("dup.ui.keep.earliest", fallback: "最早入库优先")
        case .newest: return TroveL10n.t("dup.ui.keep.newest", fallback: "最新优先")
        }
    }

    private static let losslessRank: [String: Int] = [
        "dng": 4, "cr3": 4, "cr2": 4, "nef": 4, "arw": 4, "raf": 4, "orf": 4, "rw2": 4, "srw": 4,
        "psd": 3, "psb": 3, "tif": 3, "tiff": 3, "png": 3, "bmp": 3, "exr": 3, "hdr": 3,
        "heic": 2, "heif": 2, "avif": 2, "webp": 2, "jxl": 2,
        "jpg": 1, "jpeg": 1, "gif": 1,
    ]

    func chooseKeepId(from items: [DuplicateItemEntry], fallback: String) -> String {
        guard !items.isEmpty else { return fallback }
        let sorted = items.sorted { a, b in
            if a.isDeleted != b.isDeleted { return !a.isDeleted }
            switch self {
            case .highestResolution:
                if a.pixelArea != b.pixelArea { return a.pixelArea > b.pixelArea }
                if a.size != b.size { return a.size > b.size }
                if a.star != b.star { return a.star > b.star }
                return a.btime < b.btime
            case .largestFile:
                if a.size != b.size { return a.size > b.size }
                if a.pixelArea != b.pixelArea { return a.pixelArea > b.pixelArea }
                if a.star != b.star { return a.star > b.star }
                return a.btime < b.btime
            case .losslessFirst:
                let ra = Self.losslessRank[a.ext.lowercased()] ?? 0
                let rb = Self.losslessRank[b.ext.lowercased()] ?? 0
                if ra != rb { return ra > rb }
                if a.pixelArea != b.pixelArea { return a.pixelArea > b.pixelArea }
                if a.size != b.size { return a.size > b.size }
                return a.btime < b.btime
            case .highestStar:
                if a.star != b.star { return a.star > b.star }
                if a.pixelArea != b.pixelArea { return a.pixelArea > b.pixelArea }
                if a.size != b.size { return a.size > b.size }
                return a.btime < b.btime
            case .earliest:
                if a.btime != b.btime { return a.btime < b.btime }
                if a.pixelArea != b.pixelArea { return a.pixelArea > b.pixelArea }
                return a.size > b.size
            case .newest:
                if a.btime != b.btime { return a.btime > b.btime }
                if a.pixelArea != b.pixelArea { return a.pixelArea > b.pixelArea }
                return a.size > b.size
            }
        }
        return sorted.first?.id ?? fallback
    }
}

struct BackgroundExportCompanionMember: Sendable {
    let id: String
    let srcPath: String
    let cleanFilename: String
    let role: String
    let isMissing: Bool
}

struct BackgroundExportJobItem: Sendable {
    let id: String
    let srcPath: String
    let origExt: String
    let stem: String
    let subfolderComponents: [String]
    let srcW: Int
    let srcH: Int
    let isVirtual: Bool
    let companionMembers: [BackgroundExportCompanionMember]

    init(
        id: String,
        srcPath: String,
        origExt: String,
        stem: String,
        subfolderComponents: [String],
        srcW: Int,
        srcH: Int,
        isVirtual: Bool = false,
        companionMembers: [BackgroundExportCompanionMember] = []
    ) {
        self.id = id
        self.srcPath = srcPath
        self.origExt = origExt
        self.stem = stem
        self.subfolderComponents = subfolderComponents
        self.srcW = srcW
        self.srcH = srcH
        self.isVirtual = isVirtual
        self.companionMembers = companionMembers
    }
}

struct BackgroundContactSheetEntry: Sendable {
    let id: String
    let name: String
    let path: String
    let dimsText: String
    let star: Int
    let exifText: String
}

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
        _ rule: AutoTriageRule,
        appState: AppState,
        onCompleted: (@MainActor ((matched: Int, succeeded: Bool, errorMessage: String?)) -> Void)? = nil
    ) {
        guard applyingSmartRuleId == nil else { return }
        applyingSmartRuleId = rule.id
        let taskId = "batch.rule.\(sidSuffix)"
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .batchOperation,
            title: TroveL10n.t("task.apply_rule", fallback: "应用手动规则"),
            detail: rule.name,
            total: 0,
            canCancel: false
        )

        Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
                self?.applyingSmartRuleId = nil
            }
            guard let self, let appState else { return }
            let outcome = await appState.applySmartRuleAsync(rule)
            if outcome.succeeded {
                let msg = "已应用「\(rule.name)」：处理当前视图 \(outcome.matched) 项素材"
                self.lastSmartRuleFeedback = (msg, false)
                if !appState.showSmartRulesSheet {
                    appState.showToast(msg, severity: .success)
                }
            } else {
                let msg = outcome.errorMessage ?? "应用规则「\(rule.name)」失败"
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

// MARK: - 2. BackgroundExportController (File/Transcode + Contact Sheet PDF + Video Outbound)

/// Detached batch export controller owned by `AppState`.
/// Keeps file/transcode export, Apple Photos export, contact sheet PDF generation, and Lightbox
/// video outbound exports running smoothly after `ExportSheet` or `LightboxOverlayView` closes.
@MainActor
final class BackgroundExportController: ObservableObject {
    let sessionId: UUID

    @Published private(set) var isExporting: Bool = false
    @Published private(set) var activeMode: BackgroundExportMode = .files
    @Published private(set) var doneCount: Int = 0
    @Published private(set) var totalCount: Int = 0
    @Published private(set) var currentFileLabel: String = ""
    @Published private(set) var exportResult: ExportTransformResult? = nil
    @Published private(set) var lastContactSheetURL: URL? = nil
    @Published var errorMessage: String? = nil
    @Published private(set) var activeVideoOutboundCount: Int = 0

    private var exportTask: Task<Void, Never>? = nil
    private var activeExportTaskId: String? = nil
    private var videoOutboundTasks: [String: Task<Void, Never>] = [:]

    init(sessionId: UUID) {
        self.sessionId = sessionId
    }

    var hasActiveExports: Bool {
        isExporting || activeVideoOutboundCount > 0
    }

    private var sidSuffix: String {
        String(sessionId.uuidString.prefix(8))
    }

    // MARK: - Shared Pure Export Format & Privacy Helpers

    nonisolated static let scrubbableInOriginalExts: Set<String> = [
        "jpg", "jpeg", "png", "webp", "heic", "heif", "tif", "tiff", "bmp",
    ]

    nonisolated static let transcodeConvertibleImageExts: Set<String> = scrubbableInOriginalExts.union([
        "dng", "cr3", "cr2", "arw", "nef", "raf", "orf", "rw2", "srw", "pef", "iiq", "3fr", "raw",
        "avif", "jxl", "gif",
    ])

    nonisolated static func isScrubbable(ext: String, format: ExportFormatOption) -> Bool {
        let e = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !e.isEmpty else { return false }
        if format == .original {
            return scrubbableInOriginalExts.contains(e)
        }
        return transcodeConvertibleImageExts.contains(e)
    }

    nonisolated static func isConvertibleBySwitchingFormat(ext: String) -> Bool {
        let e = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !e.isEmpty else { return false }
        return !scrubbableInOriginalExts.contains(e) && transcodeConvertibleImageExts.contains(e)
    }

    nonisolated static func sanitizeFolderSegment(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for ch in ["<", ">", ":", "\"", "/", "\\", "|", "?", "*", "\0"] {
            s = s.replacingOccurrences(of: ch, with: "_")
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if s.isEmpty || s == "." || s == ".." {
            return ""
        }
        return s
    }

    nonisolated static func formatUTCDateYYYYMMDD(ms: Int64) -> String {
        guard ms > 0 else { return "00000000" }
        let tsSec = ms > 10_000_000_000 ? Double(ms) / 1000.0 : Double(ms)
        guard tsSec > 0 else { return "00000000" }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let comps = cal.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: tsSec))
        guard let y = comps.year, let m = comps.month, let d = comps.day else { return "00000000" }
        return String(format: "%04d%02d%02d", y, m, d)
    }

    static func renderFilenameStem(
        template: String,
        brief: ItemBrief,
        exif: ItemExifInfo?,
        seqIndex: Int
    ) -> String {
        let tpl = template.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeTpl = tpl.isEmpty ? "{name}" : tpl
        // Align with Rust `export.rs::render_export_stem`: prefer `taken_at_ms`, fallback to `btime` (UTC YYYYMMDD),
        // and format `{seq}` as 3-digit zero-padded (`%03d`).
        let tsMs = exif?.takenAtMs ?? brief.btime ?? 0
        let dateStr = formatUTCDateYYYYMMDD(ms: tsMs)
        let rawCamera = (exif?.camera ?? "")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let camera = rawCamera.isEmpty ? "unknown" : rawCamera
        let w = max(0, Int((brief.width ?? 0).rounded()))
        let h = max(0, Int((brief.height ?? 0).rounded()))
        let seq = String(format: "%03d", seqIndex)

        var rendered = activeTpl
            .replacingOccurrences(of: "{name}", with: brief.name)
            .replacingOccurrences(of: "{date}", with: dateStr)
            .replacingOccurrences(of: "{camera}", with: camera)
            .replacingOccurrences(of: "{seq}", with: seq)
            .replacingOccurrences(of: "{w}", with: "\(w)")
            .replacingOccurrences(of: "{h}", with: "\(h)")
            .replacingOccurrences(of: "{id}", with: brief.id)
        for ch in ["<", ">", ":", "\"", "/", "\\", "|", "?", "*"] {
            rendered = rendered.replacingOccurrences(of: ch, with: "_")
        }
        rendered = rendered.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if rendered.isEmpty || rendered == "." || rendered == ".." {
            return brief.name
        }
        return rendered
    }

    static func buildFolderPathMap(
        folderTree: [FolderTreeNode],
        flatFolders: [FlatFolderItem]
    ) -> [String: [String]] {
        var map: [String: [String]] = [:]

        func walk(_ nodes: [FolderTreeNode], prefix: [String]) {
            for node in nodes {
                let seg = sanitizeFolderSegment(node.name)
                let segVal = seg.isEmpty ? sanitizeFolderSegment(node.id) : seg
                let nextPrefix = segVal.isEmpty ? prefix : (prefix + [segVal])
                if !nextPrefix.isEmpty {
                    map[node.id] = nextPrefix
                }
                if !node.children.isEmpty {
                    walk(node.children, prefix: nextPrefix)
                }
            }
        }
        walk(folderTree, prefix: [])

        var depthStack: [(depth: Int, seg: String)] = []
        for flat in flatFolders {
            let seg = sanitizeFolderSegment(flat.name)
            while let last = depthStack.last, last.depth >= flat.depth {
                depthStack.removeLast()
            }
            if !seg.isEmpty {
                depthStack.append((flat.depth, seg))
            }
            if map[flat.id] == nil {
                if let rel = flat.fsRelDir, !rel.isEmpty {
                    let parts = rel.split(separator: "/").map { sanitizeFolderSegment(String($0)) }.filter { !$0.isEmpty }
                    if !parts.isEmpty {
                        map[flat.id] = parts
                        continue
                    }
                }
                let stackPath = depthStack.map(\.seg)
                if !stackPath.isEmpty {
                    map[flat.id] = stackPath
                }
            }
        }
        return map
    }

    // MARK: - File / Transcode / Apple Photos Background Export

    struct FileExportParams: Sendable {
        let outDir: URL
        let targetItemIds: [String]
        let explicitItemIds: [String]?
        let format: ExportFormatOption
        let maxEdge: Int?
        let keepOriginalFormatOnResize: Bool
        let qualityPercent: Double
        let preserveFolders: Bool
        let filenameTemplate: String
        let stripEXIF: Bool
        let stripGPS: Bool
        let stripAIPrompt: Bool
        let privacyPolicy: ExportPrivacyPolicy
        let colorProfile: ExportColorProfileOption
        let overwriteExisting: Bool
        let applePhotosVersion: ApplePhotosVersionMode
    }

    func startFileExport(params: FileExportParams, appState: AppState) {
        guard let lib = appState.libHandle else { return }
        let libPathSnap = appState.libraryPath
        if !libPathSnap.isEmpty && ImportPipelineController.isSameOrInsideLibrary(params.outDir, libraryPath: libPathSnap) {
            errorMessage = TroveL10n.t("export.err.inside_lib", fallback: "导出目标目录不能位于当前资源库内")
            return
        }

        let anyPrivacy = params.stripEXIF || params.stripGPS || params.stripAIPrompt
        if let prevId = activeExportTaskId {
            TroveBackgroundScheduler.shared.finishTask(id: prevId)
        }
        let taskId = "export.files.\(sidSuffix).\(UUID().uuidString.prefix(6))"
        activeExportTaskId = taskId
        let reopenIds = params.explicitItemIds

        if appState.isApplePhotosLibrary {
            let ids = params.targetItemIds
            guard !ids.isEmpty else { return }
            let qualityInt = Int((max(0.1, min(1.0, params.qualityPercent / 100.0)) * 100.0).rounded())

            activeMode = .files
            errorMessage = nil
            exportResult = nil
            isExporting = true
            doneCount = 0
            totalCount = ids.count
            currentFileLabel = TroveL10n.t("apple_photos.export.preparing", fallback: "正在从 Apple 照片准备导出…")

            TroveBackgroundScheduler.shared.registerTask(
                id: taskId,
                kind: .exportAssets,
                title: TroveL10n.t("task.export_files", fallback: "导出素材文件"),
                detail: "\(ids.count) 项 · Apple 照片",
                total: ids.count,
                canCancel: true,
                onOpenUI: { [weak appState] in
                    appState?.openExportSheet(itemIds: reopenIds)
                },
                onCancel: { [weak self] in
                    self?.cancelExport()
                }
            )

            exportTask?.cancel()
            exportTask = Task { @MainActor [weak self, weak appState] in
                defer {
                    TroveBackgroundScheduler.shared.finishTask(id: taskId)
                }
                guard let self, let appState else { return }
                let req = ExportTransformRequest(
                    outDir: params.outDir,
                    format: params.format,
                    maxSize: params.maxEdge,
                    quality: qualityInt,
                    preserveFolders: params.preserveFolders,
                    stripMetadata: anyPrivacy,
                    colorProfile: params.colorProfile.rawValue,
                    keepOriginalFormatOnResize: params.keepOriginalFormatOnResize,
                    filenameTemplate: params.filenameTemplate,
                    applePhotosVersion: params.applePhotosVersion
                )
                let res = await appState.exportApplePhotosItems(
                    ids: ids,
                    request: req,
                    stripEXIF: params.stripEXIF,
                    stripGPS: params.stripGPS,
                    stripAIPrompt: params.stripAIPrompt,
                    privacyPolicy: params.privacyPolicy,
                    overwriteExisting: params.overwriteExisting,
                    onProgress: { [weak self] done, total, label in
                        guard let self else { return }
                        self.doneCount = done
                        self.totalCount = total
                        self.currentFileLabel = label
                        TroveBackgroundScheduler.shared.updateTask(
                            id: taskId,
                            detail: "\(done)/\(total) · \(label)",
                            processed: done,
                            total: total
                        )
                    }
                )
                self.isExporting = false
                self.currentFileLabel = ""
                self.exportResult = res
                self.exportTask = nil
            }
            return
        }

        let folderPathMap = params.preserveFolders
            ? Self.buildFolderPathMap(folderTree: appState.folderTree, flatFolders: appState.flatFolders)
            : [:]

        var jobs: [BackgroundExportJobItem] = []
        for (i, iid) in params.targetItemIds.enumerated() {
            guard let idx = appState.itemIndex(forItemId: iid),
                  let brief = lib.itemBrief(itemIdx: idx)
            else { continue }
            let rawOrigPath = lib.originalPath(itemIdx: idx)
            let repLower = brief.representation?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let isVirtualAsset = (repLower == "virtual")
            if !isVirtualAsset {
                guard let op = rawOrigPath, !op.isEmpty else { continue }
            }
            let srcPath = rawOrigPath ?? ""
            let exif = isVirtualAsset ? nil : lib.itemExif(itemIdx: idx)
            let stem = Self.renderFilenameStem(template: params.filenameTemplate, brief: brief, exif: exif, seqIndex: i + 1)
            let subComponents = params.preserveFolders
                ? (brief.folders.compactMap { folderPathMap[$0] }.first ?? [])
                : []
            var companions: [BackgroundExportCompanionMember] = []
            if repLower == "compound" || (brief.memberCount ?? 0) > 1 {
                let members = TroveLibraryHandle.parseMembers(from: lib.itemDetailDict(itemIdx: idx))
                for mem in members where !mem.isPrimary {
                    let resolved = mem.resolvedPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let rawName = !resolved.isEmpty
                        ? URL(fileURLWithPath: resolved).lastPathComponent
                        : mem.displayFileName
                    let prefix = "\(mem.id)__"
                    let cleanName = rawName.hasPrefix(prefix) ? String(rawName.dropFirst(prefix.count)) : rawName
                    companions.append(BackgroundExportCompanionMember(
                        id: mem.id,
                        srcPath: resolved,
                        cleanFilename: cleanName.isEmpty ? mem.id : cleanName,
                        role: mem.role,
                        isMissing: mem.isMissing || resolved.isEmpty
                    ))
                }
            }
            jobs.append(BackgroundExportJobItem(
                id: iid,
                srcPath: srcPath,
                origExt: brief.ext.lowercased(),
                stem: stem,
                subfolderComponents: subComponents,
                srcW: Int((brief.width ?? 0).rounded()),
                srcH: Int((brief.height ?? 0).rounded()),
                isVirtual: isVirtualAsset,
                companionMembers: companions
            ))
        }
        guard !jobs.isEmpty else {
            errorMessage = TroveL10n.t("export.err.no_source", fallback: "未找到可读取的原始文件。")
            return
        }

        let unscrubbableJobs = anyPrivacy ? jobs.filter { !$0.isVirtual && !Self.isScrubbable(ext: $0.origExt, format: params.format) } : []
        if !unscrubbableJobs.isEmpty {
            switch params.privacyPolicy {
            case .undecided:
                errorMessage = TroveL10n.f("export.err.privacy_blocked", fallback: "隐私保护拦截：有 %d 个文件在当前格式下无法剥离元数据，请先转码、跳过或显式确认原样导出。", unscrubbableJobs.count)
                return
            case .skipUnsupported:
                if unscrubbableJobs.count >= jobs.count {
                    errorMessage = TroveL10n.t("export.err.all_unscrubbable", fallback: "全部所选文件均无法在当前格式下脱敏，无可导出项。")
                    return
                }
            case .allowUnstripped:
                break
            }
        }

        activeMode = .files
        errorMessage = nil
        exportResult = nil
        isExporting = true
        doneCount = 0
        totalCount = jobs.count
        currentFileLabel = ""

        let optQuality = max(0.1, min(1.0, params.qualityPercent / 100.0))
        let optQualityInt = Int((optQuality * 100.0).rounded())
        let journalDirSnap = appState.journalDir
        let useRustExportTransform = !params.overwriteExisting && (params.stripEXIF || (!params.stripGPS && !params.stripAIPrompt))
        let isICloudLib = appState.isICloudLibrary
        let cloudProvider = appState.cloudProvider

        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .exportAssets,
            title: TroveL10n.t("task.export_files", fallback: "导出素材文件"),
            detail: "0 / \(jobs.count)",
            total: jobs.count,
            canCancel: true,
            onOpenUI: { [weak appState] in
                appState?.openExportSheet(itemIds: reopenIds)
            },
            onCancel: { [weak self] in
                self?.cancelExport()
            }
        )

        exportTask?.cancel()
        exportTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            guard let self else { return }
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: params.outDir, withIntermediateDirectories: true)
            } catch {
                self.isExporting = false
                self.exportTask = nil
                self.errorMessage = TroveL10n.f("export.err.mkdir", fallback: "无法创建导出目录：%@", error.localizedDescription)
                return
            }

            var exportedEntries: [ExportedItemEntry] = []
            var files: [String] = []
            var errors: [String] = []
            var notes: [String] = []
            var seenNotes = Set<String>()
            func appendNoteUnique(_ msg: String) {
                let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seenNotes.insert(trimmed).inserted else { return }
                notes.append(trimmed)
            }
            var totalBytes: UInt64 = 0
            var skipped = 0
            var skippedUnscrubbable = 0
            var exportedUnstrippedOriginals = 0
            var swiftWebpFallbackPngCount = 0

            if isICloudLib, let appState {
                let jobsToHydrate = jobs.filter { job in
                    guard !job.isVirtual, !job.srcPath.isEmpty else { return false }
                    if anyPrivacy && params.privacyPolicy == .skipUnsupported && !Self.isScrubbable(ext: job.origExt, format: params.format) {
                        return false
                    }
                    return cloudProvider.isDataless(path: job.srcPath)
                }
                let datalessIds = jobsToHydrate.map(\.id)
                if !datalessIds.isEmpty {
                    let hydLabel = TroveL10n.f("export.prog.icloud_orig", fallback: "正在从 iCloud 下载 %d 个原文件…", datalessIds.count)
                    self.currentFileLabel = hydLabel
                    TroveBackgroundScheduler.shared.updateTask(id: taskId, detail: hydLabel)
                    let hydRes = await appState.hydrateItems(ids: datalessIds)
                    if Task.isCancelled {
                        self.isExporting = false
                        self.currentFileLabel = ""
                        self.exportTask = nil
                        self.errorMessage = TroveL10n.t("export.err.cancelled", fallback: "已取消导出任务")
                        return
                    }
                    if hydRes.failed > 0 {
                        errors.append(TroveL10n.f("export.err.icloud_partial", fallback: "有 %d 个仅云端素材未能完成下载，已跳过或使用可用版本", hydRes.failed))
                    }
                }
            }

            // Classify jobs into Rust-routed vs Swift-routed vs skipped-privacy so consecutive Rust jobs
            // can execute in chunks of up to 48 IDs, activating Rust's 4-thread parallel transcoding pool.
            let hasSeqToken = params.filenameTemplate.contains("{seq}")
            let rustChunkSize = 48

            struct PlannedJob {
                let seqIndex: Int
                let job: BackgroundExportJobItem
                let routeToRust: Bool
                let skipForPrivacy: Bool
                let forceSwiftForPrivacyCopy: Bool
            }

            var planned: [PlannedJob] = []
            planned.reserveCapacity(jobs.count)
            for (idxOffset, job) in jobs.enumerated() {
                if job.isVirtual {
                    // Virtual assets (link/snippet/note payloads) always route to Rust `export.transform`,
                    // which materializes payloads and honors `filename_template` & `preserve_folders`.
                    planned.append(PlannedJob(
                        seqIndex: idxOffset + 1,
                        job: job,
                        routeToRust: true,
                        skipForPrivacy: false,
                        forceSwiftForPrivacyCopy: false
                    ))
                    continue
                }
                let jobScrubbable = Self.isScrubbable(ext: job.origExt, format: params.format)
                if anyPrivacy && !jobScrubbable && params.privacyPolicy == .skipUnsupported {
                    planned.append(PlannedJob(
                        seqIndex: idxOffset + 1,
                        job: job,
                        routeToRust: false,
                        skipForPrivacy: true,
                        forceSwiftForPrivacyCopy: false
                    ))
                    continue
                }
                let forceSwiftForPrivacyCopy = anyPrivacy && !jobScrubbable && params.privacyPolicy == .allowUnstripped
                // For WebP on macOS (where ImageIO lacks a WebP encoder), route through Rust's lossless VP8L
                // encoder consistently even for RAW/AVIF/JXL/GIF unless overwrite or granular-only privacy is requested.
                let forceSwiftForConvertibleFormat = params.format != .original
                    && params.format != .webp
                    && Self.isConvertibleBySwitchingFormat(ext: job.origExt)
                let routeToRust = useRustExportTransform && !forceSwiftForPrivacyCopy && !forceSwiftForConvertibleFormat
                planned.append(PlannedJob(
                    seqIndex: idxOffset + 1,
                    job: job,
                    routeToRust: routeToRust,
                    skipForPrivacy: false,
                    forceSwiftForPrivacyCopy: forceSwiftForPrivacyCopy
                ))
            }

            let allPlannedAreRust = !planned.isEmpty && planned.allSatisfy(\.routeToRust)

            @MainActor func applyRustRawResult(_ raw: [String: Any]?, fallbackLabel: String, chunkCount: Int) {
                if let rustRes = TroveLibraryHandle.parseExportTransformResult(from: raw) {
                    exportedEntries.append(contentsOf: rustRes.items)
                    files.append(contentsOf: rustRes.files)
                    totalBytes += rustRes.totalBytes
                    skipped += rustRes.skippedCount
                    for n in rustRes.notes {
                        appendNoteUnique(n)
                    }
                    if let d = raw?["data"] as? [String: Any],
                       let warnings = d["warnings"] as? [String]
                    {
                        for w in warnings {
                            appendNoteUnique(w)
                        }
                    }
                    if !rustRes.errors.isEmpty {
                        errors.append(contentsOf: rustRes.errors)
                    } else if rustRes.exportedCount == 0 && rustRes.skippedCount == 0 {
                        errors.append(TroveL10n.f("export.err.no_output", fallback: "%@：导出未生成文件", fallbackLabel))
                    }
                } else {
                    errors.append(TroveL10n.f("export.err.transform_fail", fallback: "%@：导出转换失败", fallbackLabel))
                }
                self.doneCount = min(jobs.count, self.doneCount + chunkCount)
                TroveBackgroundScheduler.shared.updateTask(
                    id: taskId,
                    detail: "\(self.doneCount)/\(jobs.count) · \(fallbackLabel)",
                    processed: self.doneCount,
                    total: jobs.count
                )
            }

            if allPlannedAreRust && hasSeqToken {
                // Single batched call preserves monotonic 1..N `{seq}` (`%03d`) AND activates Rust's 4-thread pool.
                self.currentFileLabel = TroveL10n.f("export.prog.batch", fallback: "正在并行导出 %d 项…", planned.count)
                let req = ExportTransformRequest(
                    outDir: params.outDir,
                    format: params.format,
                    maxSize: params.maxEdge,
                    quality: optQualityInt,
                    preserveFolders: params.preserveFolders,
                    stripMetadata: anyPrivacy,
                    colorProfile: params.colorProfile.rawValue,
                    keepOriginalFormatOnResize: params.keepOriginalFormatOnResize,
                    filenameTemplate: params.filenameTemplate
                )
                let allIds = planned.map(\.job.id)
                let raw: [String: Any]? = await Task.detached(priority: .userInitiated) {
                    lib.exportTransform(ids: allIds, request: req, journalDir: journalDirSnap)
                }.value
                applyRustRawResult(raw, fallbackLabel: "\(allIds.count) 项", chunkCount: allIds.count)
            } else {
                var cursor = 0
                while cursor < planned.count {
                    if Task.isCancelled {
                        errors.append(TroveL10n.t("export.err.cancelled_rem", fallback: "已取消剩余导出任务"))
                        break
                    }
                    let current = planned[cursor]

                    if current.skipForPrivacy {
                        skipped += 1
                        skippedUnscrubbable += 1
                        self.doneCount += 1
                        TroveBackgroundScheduler.shared.updateTask(
                            id: taskId,
                            detail: "\(self.doneCount)/\(jobs.count) · \(current.job.stem)",
                            processed: self.doneCount,
                            total: jobs.count
                        )
                        cursor += 1
                        continue
                    }

                    if current.routeToRust {
                        if !hasSeqToken {
                            // Batch consecutive Rust jobs in chunks of up to 48 IDs for 4-thread parallelism + live progress.
                            var end = cursor
                            while end < planned.count && (end - cursor) < rustChunkSize && planned[end].routeToRust {
                                end += 1
                            }
                            let slice = planned[cursor..<end]
                            let chunkIds = slice.map(\.job.id)
                            let label = slice.first?.job.stem ?? "\(chunkIds.count) 项"
                            self.currentFileLabel = chunkIds.count > 1 ? "\(label) 等 \(chunkIds.count) 项" : label
                            let req = ExportTransformRequest(
                                outDir: params.outDir,
                                format: params.format,
                                maxSize: params.maxEdge,
                                quality: optQualityInt,
                                preserveFolders: params.preserveFolders,
                                stripMetadata: anyPrivacy,
                                colorProfile: params.colorProfile.rawValue,
                                keepOriginalFormatOnResize: params.keepOriginalFormatOnResize,
                                filenameTemplate: params.filenameTemplate
                            )
                            let raw: [String: Any]? = await Task.detached(priority: .userInitiated) {
                                lib.exportTransform(ids: chunkIds, request: req, journalDir: journalDirSnap)
                            }.value
                            applyRustRawResult(raw, fallbackLabel: label, chunkCount: chunkIds.count)
                            cursor = end
                            continue
                        } else {
                            // Mixed Rust + Swift with `{seq}`: substitute exact 1-based `%03d` seq index per item.
                            self.currentFileLabel = current.job.stem
                            let perItemTemplate = params.filenameTemplate.replacingOccurrences(
                                of: "{seq}",
                                with: String(format: "%03d", current.seqIndex)
                            )
                            let req = ExportTransformRequest(
                                outDir: params.outDir,
                                format: params.format,
                                maxSize: params.maxEdge,
                                quality: optQualityInt,
                                preserveFolders: params.preserveFolders,
                                stripMetadata: anyPrivacy,
                                colorProfile: params.colorProfile.rawValue,
                                keepOriginalFormatOnResize: params.keepOriginalFormatOnResize,
                                filenameTemplate: perItemTemplate
                            )
                            let raw: [String: Any]? = await Task.detached(priority: .userInitiated) {
                                lib.exportTransform(ids: [current.job.id], request: req, journalDir: journalDirSnap)
                            }.value
                            applyRustRawResult(raw, fallbackLabel: current.job.stem, chunkCount: 1)
                            cursor += 1
                            continue
                        }
                    }

                    // Swift export path (overwriteExisting / granular privacy / allowUnstripped / RAW transcode)
                    self.currentFileLabel = current.job.stem
                    let outcome = await Task.detached(priority: .userInitiated) {
                        Self.processSingleExportJob(
                            job: current.job,
                            outDir: params.outDir,
                            format: params.format,
                            maxEdge: params.maxEdge,
                            keepOrigOnResize: params.keepOriginalFormatOnResize,
                            quality: optQuality,
                            stripEXIF: params.stripEXIF,
                            stripGPS: params.stripGPS,
                            stripAI: params.stripAIPrompt,
                            allowUnstrippedCopy: current.forceSwiftForPrivacyCopy,
                            colorProfile: params.colorProfile,
                            overwrite: params.overwriteExisting
                        )
                    }.value

                    self.doneCount += 1
                    TroveBackgroundScheduler.shared.updateTask(
                        id: taskId,
                        detail: "\(self.doneCount)/\(jobs.count) · \(current.job.stem)",
                        processed: self.doneCount,
                        total: jobs.count
                    )
                    switch outcome {
                    case .success(let entry, let extraFiles, let extraBytes, let extraWarnings, let usedWebpPngFallback):
                        exportedEntries.append(entry)
                        files.append(entry.targetPath)
                        files.append(contentsOf: extraFiles)
                        totalBytes += entry.bytes + extraBytes
                        if current.forceSwiftForPrivacyCopy {
                            exportedUnstrippedOriginals += 1
                        }
                        if usedWebpPngFallback {
                            swiftWebpFallbackPngCount += 1
                        }
                        for w in extraWarnings {
                            appendNoteUnique(w)
                        }
                    case .skipped:
                        skipped += 1
                    case .failure(let msg):
                        errors.append("\(current.job.stem): \(msg)")
                    }
                    cursor += 1
                }
            }

            if swiftWebpFallbackPngCount > 0 {
                appendNoteUnique("macOS ImageIO 未内置 WebP 编码器，\(swiftWebpFallbackPngCount) 张图片已回退导出为无损 PNG 格式（如需真实无损 VP8L WebP，请关闭「覆盖同名文件」与仅部分脱敏选项以走内置 VP8L 编码器）")
            }
            if skippedUnscrubbable > 0 {
                appendNoteUnique(TroveL10n.f("export.note.skipped_privacy", fallback: "已按隐私策略跳过 %d 个不可脱敏原文件", skippedUnscrubbable))
            }
            if exportedUnstrippedOriginals > 0 {
                appendNoteUnique(TroveL10n.f("export.note.unstripped", fallback: "已按确认原样导出 %d 个未脱敏原文件（可能含 GPS/EXIF）", exportedUnstrippedOriginals))
            }

            let res = ExportTransformResult(
                exportedCount: exportedEntries.count,
                failedCount: errors.count,
                skippedCount: skipped,
                totalBytes: totalBytes,
                outDir: params.outDir.path,
                files: files,
                items: exportedEntries,
                errors: errors,
                notes: notes
            )
            self.exportResult = res
            self.isExporting = false
            self.currentFileLabel = ""
            self.exportTask = nil

            if res.exportedCount > 0 {
                (appState ?? WorkspaceWindowManager.shared.activeAppState).showToast(
                    TroveL10n.f("export.toast.done", fallback: "已导出 %d 项（%@）", res.exportedCount, TroveFormat.bytesU64(res.totalBytes)),
                    severity: res.failedCount > 0 ? .warning : .success,
                    viewActionTitle: TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示")
                ) {
                    NSWorkspace.shared.activateFileViewerSelecting([params.outDir])
                }
            }
        }
    }

    // MARK: - Contact Sheet PDF Background Export

    func startContactSheetPDFExport(
        entries: [BackgroundContactSheetEntry],
        pdfURL: URL,
        pageSize: CGSize,
        columns: Int,
        title: String,
        showFilename: Bool,
        showRatingAndDims: Bool,
        showExif: Bool,
        explicitItemIds: [String]?,
        appState: AppState
    ) {
        guard !entries.isEmpty else {
            errorMessage = TroveL10n.t("export.cs.err_empty", fallback: "未找到可渲染缩略图的素材。")
            return
        }

        activeMode = .contactSheet
        errorMessage = nil
        lastContactSheetURL = nil
        isExporting = true
        doneCount = 0
        totalCount = entries.count
        currentFileLabel = TroveL10n.t("export.cs.prog_prep", fallback: "准备生成联系表…")

        if let prevId = activeExportTaskId {
            TroveBackgroundScheduler.shared.finishTask(id: prevId)
        }
        let taskId = "export.pdf.\(sidSuffix).\(UUID().uuidString.prefix(6))"
        activeExportTaskId = taskId
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .exportAssets,
            title: TroveL10n.t("task.export_pdf", fallback: "生成联系表 PDF"),
            detail: pdfURL.lastPathComponent,
            total: entries.count,
            canCancel: true,
            onOpenUI: { [weak appState] in
                appState?.openExportSheet(itemIds: explicitItemIds)
            },
            onCancel: { [weak self] in
                self?.cancelExport()
            }
        )

        let cloudProvider = appState.cloudProvider

        exportTask?.cancel()
        exportTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            guard let self else { return }

            let datalessIds = entries
                .filter { cloudProvider.isDataless(path: $0.path) }
                .map(\.id)
            if !datalessIds.isEmpty, let appState {
                let hydMsg = TroveL10n.f("export.cs.prog_icloud", fallback: "正在从 iCloud 下载 %d 个素材…", datalessIds.count)
                self.currentFileLabel = hydMsg
                TroveBackgroundScheduler.shared.updateTask(id: taskId, detail: hydMsg)
                _ = await appState.hydrateItems(ids: datalessIds)
                if Task.isCancelled {
                    self.isExporting = false
                    self.currentFileLabel = ""
                    self.exportTask = nil
                    self.errorMessage = TroveL10n.t("export.cs.err_cancelled", fallback: "已取消生成联系表 PDF")
                    return
                }
            }

            let reportPDFProgress: @Sendable (Int, String) -> Void = { [weak self] done, label in
                Task { @MainActor [weak self] in
                    guard let self, self.isExporting else { return }
                    self.doneCount = done
                    self.currentFileLabel = label
                    TroveBackgroundScheduler.shared.updateTask(
                        id: taskId,
                        detail: label,
                        processed: done,
                        total: entries.count
                    )
                }
            }
            let renderJob = Task.detached(priority: .userInitiated) {
                Self.renderContactSheetPDF(
                    entries: entries,
                    to: pdfURL,
                    pageSize: pageSize,
                    columns: columns,
                    title: title,
                    showFilename: showFilename,
                    showRatingAndDims: showRatingAndDims,
                    showExif: showExif,
                    onProgress: reportPDFProgress
                )
            }
            let outcome = await withTaskCancellationHandler {
                await renderJob.value
            } onCancel: {
                renderJob.cancel()
            }

            self.isExporting = false
            self.currentFileLabel = ""
            self.exportTask = nil

            switch outcome {
            case .success:
                self.doneCount = entries.count
                self.lastContactSheetURL = pdfURL
                (appState ?? WorkspaceWindowManager.shared.activeAppState).showToast(
                    TroveL10n.f("export.cs.toast_done", fallback: "已导出联系表 PDF（%d 项）", entries.count),
                    severity: .success,
                    viewActionTitle: TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示")
                ) {
                    NSWorkspace.shared.activateFileViewerSelecting([pdfURL])
                }
            case .cancelled:
                self.errorMessage = TroveL10n.t("export.cs.err_cancelled", fallback: "已取消生成联系表 PDF")
            case .failed:
                self.errorMessage = TroveL10n.t("export.cs.err_failed", fallback: "生成联系表 PDF 失败，请检查目标目录写入权限。")
            }
        }
    }

    func cancelExport() {
        exportTask?.cancel()
        exportTask = nil
        if isExporting {
            isExporting = false
            currentFileLabel = ""
        }
        if let activeId = activeExportTaskId {
            TroveBackgroundScheduler.shared.finishTask(id: activeId)
            activeExportTaskId = nil
        }
    }

    // MARK: - Detached Video Stage Outbound Exports (Subclip / GIF / Contact Sheet / Distill)

    func runDetachedVideoOutboundTask(
        title: String,
        detail: String,
        revealURLOnSuccess: URL? = nil,
        work: @escaping @MainActor () async throws -> String?
    ) {
        let jobKey = UUID().uuidString
        let taskId = "export.video.\(sidSuffix).\(jobKey.prefix(8))"
        activeVideoOutboundCount += 1

        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .exportAssets,
            title: title,
            detail: detail,
            total: 0,
            canCancel: true
        ) { [weak self] in
            self?.cancelVideoOutboundTask(key: jobKey, taskId: taskId)
        }

        videoOutboundTasks[jobKey] = Task { @MainActor [weak self] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
                if let self {
                    self.videoOutboundTasks.removeValue(forKey: jobKey)
                    self.activeVideoOutboundCount = self.videoOutboundTasks.count
                }
            }
            do {
                let successMessage = try await work()
                guard !Task.isCancelled else { return }
                if let successMessage, !successMessage.isEmpty {
                    let activeApp = WorkspaceWindowManager.shared.activeAppState
                    if let revealURL = revealURLOnSuccess {
                        activeApp.showToast(
                            successMessage,
                            severity: .success,
                            viewActionTitle: TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示")
                        ) {
                            NSWorkspace.shared.activateFileViewerSelecting([revealURL])
                        }
                    } else {
                        activeApp.showToast(successMessage, severity: .success)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                WorkspaceWindowManager.shared.activeAppState.showToast(error.localizedDescription, severity: .warning)
            }
        }
    }

    private func cancelVideoOutboundTask(key: String, taskId: String) {
        videoOutboundTasks.removeValue(forKey: key)?.cancel()
        activeVideoOutboundCount = videoOutboundTasks.count
        TroveBackgroundScheduler.shared.finishTask(id: taskId)
    }

    func cancelAllForTermination() {
        cancelExport()
        for (k, t) in videoOutboundTasks {
            t.cancel()
            TroveBackgroundScheduler.shared.finishTask(id: "export.video.\(sidSuffix).\(k.prefix(8))")
        }
        videoOutboundTasks.removeAll()
        activeVideoOutboundCount = 0
    }

    // MARK: - Nonisolated File & PDF Rendering Workers

    private enum SingleExportOutcome: Sendable {
        case success(
            ExportedItemEntry,
            companionFiles: [String],
            companionBytes: UInt64,
            warnings: [String],
            usedWebpPngFallback: Bool
        )
        case skipped
        case failure(String)
    }

    private enum ContactSheetRenderOutcome: Sendable {
        case success
        case cancelled
        case failed
    }

    nonisolated static func isAIPromptMetadataKey(_ key: CFString) -> Bool {
        let low = (key as String).lowercased()
        let markers = [
            "prompt", "workflow", "parameters", "comfy", "novelai",
            "midjourney", "civitai", "generation", "negative", "a1111", "sd_",
        ]
        return markers.contains { low.contains($0) }
    }

    /// Converts `cgImage` into the requested target color profile via `CGContext`,
    /// preserving 16-bit depth when source has > 8 bits/component (or falls back cleanly to 8-bit).
    nonisolated static func convertColorSpace(_ cgImage: CGImage, to colorProfile: ExportColorProfileOption) -> CGImage {
        guard colorProfile != .preserve else { return cgImage }
        let csName = (colorProfile == .displayP3) ? CGColorSpace.displayP3 : CGColorSpace.sRGB
        guard let targetSpace = CGColorSpace(name: csName) else { return cgImage }
        let rect = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
        if cgImage.bitsPerComponent > 8 {
            let info16 = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
            )
            if let ctx16 = CGContext(
                data: nil,
                width: cgImage.width,
                height: cgImage.height,
                bitsPerComponent: 16,
                bytesPerRow: 0,
                space: targetSpace,
                bitmapInfo: info16.rawValue
            ) {
                ctx16.draw(cgImage, in: rect)
                if let converted = ctx16.makeImage() {
                    return converted
                }
            }
        }
        if let ctx = CGContext(
            data: nil,
            width: cgImage.width,
            height: cgImage.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: targetSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            ctx.draw(cgImage, in: rect)
            if let converted = ctx.makeImage() {
                return converted
            }
        }
        return cgImage
    }

    nonisolated static func filteredExportMetadata(
        from rawMeta: [CFString: Any]?,
        stripEXIF: Bool,
        stripGPS: Bool,
        stripAI: Bool
    ) -> [CFString: Any] {
        var outProps: [CFString: Any] = [:]
        guard let rawMeta else { return outProps }
        if !stripEXIF && !stripAI {
            for (k, v) in rawMeta {
                if k == kCGImagePropertyOrientation || k == kCGImagePropertyPixelWidth || k == kCGImagePropertyPixelHeight { continue }
                if stripGPS && k == kCGImagePropertyGPSDictionary { continue }
                outProps[k] = v
            }
        } else if !stripEXIF && stripAI {
            for (k, v) in rawMeta {
                if k == kCGImagePropertyOrientation || k == kCGImagePropertyPixelWidth || k == kCGImagePropertyPixelHeight { continue }
                if stripGPS && k == kCGImagePropertyGPSDictionary { continue }
                if isAIPromptMetadataKey(k) { continue }

                if k == kCGImagePropertyExifDictionary, var exifDict = v as? [CFString: Any] {
                    exifDict.removeValue(forKey: kCGImagePropertyExifUserComment)
                    for subKey in Array(exifDict.keys) where isAIPromptMetadataKey(subKey) {
                        exifDict.removeValue(forKey: subKey)
                    }
                    if !exifDict.isEmpty { outProps[k] = exifDict }
                } else if k == kCGImagePropertyTIFFDictionary, var tiffDict = v as? [CFString: Any] {
                    tiffDict.removeValue(forKey: kCGImagePropertyTIFFImageDescription)
                    for subKey in Array(tiffDict.keys) where isAIPromptMetadataKey(subKey) {
                        tiffDict.removeValue(forKey: subKey)
                    }
                    if !tiffDict.isEmpty { outProps[k] = tiffDict }
                } else if k == kCGImagePropertyIPTCDictionary, var iptcDict = v as? [CFString: Any] {
                    iptcDict.removeValue(forKey: kCGImagePropertyIPTCCaptionAbstract)
                    iptcDict.removeValue(forKey: kCGImagePropertyIPTCSpecialInstructions)
                    for subKey in Array(iptcDict.keys) where isAIPromptMetadataKey(subKey) {
                        iptcDict.removeValue(forKey: subKey)
                    }
                    if !iptcDict.isEmpty { outProps[k] = iptcDict }
                } else if k == kCGImagePropertyPNGDictionary, var pngDict = v as? [CFString: Any] {
                    pngDict.removeValue(forKey: kCGImagePropertyPNGDescription)
                    pngDict.removeValue(forKey: kCGImagePropertyPNGComment)
                    pngDict.removeValue(forKey: kCGImagePropertyPNGTitle)
                    pngDict.removeValue(forKey: kCGImagePropertyPNGSoftware)
                    for subKey in Array(pngDict.keys) where isAIPromptMetadataKey(subKey) {
                        pngDict.removeValue(forKey: subKey)
                    }
                    if !pngDict.isEmpty { outProps[k] = pngDict }
                } else {
                    outProps[k] = v
                }
            }
        }
        return outProps
    }

    private nonisolated static func copyCompoundCompanions(
        for job: BackgroundExportJobItem,
        to targetDir: URL,
        overwrite: Bool
    ) -> (files: [String], bytes: UInt64, warnings: [String]) {
        guard !job.companionMembers.isEmpty else { return ([], 0, []) }
        let fm = FileManager.default
        var copiedFiles: [String] = []
        var copiedBytes: UInt64 = 0
        var warnings: [String] = []
        for mem in job.companionMembers {
            if mem.isMissing || mem.srcPath.isEmpty {
                warnings.append("复合资产 \(job.stem) 的伴随成员 \(mem.id)（\(mem.role)）标记为缺失，已跳过")
                continue
            }
            if ICloudPlatformService.isDataless(path: mem.srcPath) {
                warnings.append("复合资产 \(job.stem) 的伴随成员 \(mem.cleanFilename) 仅在 iCloud 云端，已跳过")
                continue
            }
            guard fm.fileExists(atPath: mem.srcPath) else {
                warnings.append("复合资产 \(job.stem) 的伴随成员文件不存在：\(mem.cleanFilename)")
                continue
            }
            let rawURL = URL(fileURLWithPath: mem.cleanFilename)
            let compStem = rawURL.deletingPathExtension().lastPathComponent
            let compExt = rawURL.pathExtension
            let dst = uniqueDestinationURL(
                in: targetDir,
                stem: compStem.isEmpty ? mem.id : compStem,
                ext: compExt,
                overwrite: overwrite
            )
            do {
                if overwrite && fm.fileExists(atPath: dst.path) {
                    try fm.removeItem(at: dst)
                }
                try fm.copyItem(atPath: mem.srcPath, toPath: dst.path)
                let sz = (try? fm.attributesOfItem(atPath: dst.path)[.size] as? NSNumber)?.uint64Value ?? 0
                copiedFiles.append(dst.path)
                copiedBytes += sz
            } catch {
                warnings.append("复合资产 \(job.stem) 的伴随成员 \(mem.cleanFilename) 复制失败：\(error.localizedDescription)")
            }
        }
        return (copiedFiles, copiedBytes, warnings)
    }

    private nonisolated static func processSingleExportJob(
        job: BackgroundExportJobItem,
        outDir: URL,
        format: ExportFormatOption,
        maxEdge: Int?,
        keepOrigOnResize: Bool,
        quality: Double,
        stripEXIF: Bool,
        stripGPS: Bool,
        stripAI: Bool,
        allowUnstrippedCopy: Bool = false,
        colorProfile: ExportColorProfileOption,
        overwrite: Bool
    ) -> SingleExportOutcome {
        let fm = FileManager.default
        let srcURL = URL(fileURLWithPath: job.srcPath)
        guard fm.fileExists(atPath: srcURL.path) else {
            return .failure(TroveL10n.t("export.err.missing_src", fallback: "源文件缺失"))
        }
        guard !ICloudPlatformService.isDataless(path: srcURL.path) else {
            return .failure("仅云端占位文件尚未下载，已跳过")
        }

        let targetDir: URL
        if !job.subfolderComponents.isEmpty {
            let outCanon = ImportPipelineController.canonicalNormalizedPath(outDir)
            let outPrefix = outCanon == "/" ? "/" : outCanon + "/"
            var candDir = outDir
            for rawSeg in job.subfolderComponents {
                let cleanSeg = sanitizeFolderSegment(rawSeg)
                if !cleanSeg.isEmpty {
                    candDir = candDir.appendingPathComponent(cleanSeg, isDirectory: true)
                }
            }
            let candCanon = ImportPipelineController.canonicalNormalizedPath(candDir)
            if candCanon == outCanon || candCanon.hasPrefix(outPrefix) {
                targetDir = candDir
                try? fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
            } else {
                targetDir = outDir
            }
        } else {
            targetDir = outDir
        }

        let canReencodeInCurrentFormat = isScrubbable(ext: job.origExt, format: format)
        let needsReencode = !allowUnstrippedCopy && canReencodeInCurrentFormat && (
            format != .original
                || (keepOrigOnResize && maxEdge != nil)
                || stripEXIF || stripGPS || stripAI
                || colorProfile != .preserve
        )

        let desiredExt: String = {
            if !needsReencode { return job.origExt }
            switch format {
            case .original: return job.origExt
            case .jpeg: return "jpg"
            case .png: return "png"
            case .webp: return "webp"
            case .heic: return "heic"
            }
        }()

        let dstURL = uniqueDestinationURL(in: targetDir, stem: job.stem, ext: desiredExt, overwrite: overwrite)

        if !needsReencode {
            do {
                if overwrite && fm.fileExists(atPath: dstURL.path) {
                    try fm.removeItem(at: dstURL)
                }
                try fm.copyItem(at: srcURL, to: dstURL)
                let sz = (try? fm.attributesOfItem(atPath: dstURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
                let companions = copyCompoundCompanions(for: job, to: targetDir, overwrite: overwrite)
                return .success(
                    ExportedItemEntry(
                        id: job.id,
                        name: dstURL.lastPathComponent,
                        targetPath: dstURL.path,
                        bytes: sz,
                        mode: "copy",
                        srcWidth: job.srcW,
                        srcHeight: job.srcH,
                        dstWidth: job.srcW,
                        dstHeight: job.srcH
                    ),
                    companionFiles: companions.files,
                    companionBytes: companions.bytes,
                    warnings: companions.warnings,
                    usedWebpPngFallback: false
                )
            } catch {
                return .failure(error.localizedDescription)
            }
        }

        guard let src = CGImageSourceCreateWithURL(srcURL as CFURL, nil) else {
            return .failure(TroveL10n.t("export.err.decode_open", fallback: "ImageIO 无法解码源文件"))
        }

        let decoded: CGImage?
        if let maxEdge, maxEdge > 0 {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            ]
            decoded = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        } else {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(16384, max(job.srcW, job.srcH)),
            ]
            decoded = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(src, 0, nil)
        }

        guard var cgImage = decoded else {
            return .failure(TroveL10n.t("export.err.decode_fail", fallback: "解码图像失败"))
        }

        cgImage = convertColorSpace(cgImage, to: colorProfile)

        var outProps = filteredExportMetadata(
            from: CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
            stripEXIF: stripEXIF,
            stripGPS: stripGPS,
            stripAI: stripAI
        )

        let targetUTI: CFString
        var finalURL = dstURL
        switch desiredExt {
        case "jpg", "jpeg": targetUTI = UTType.jpeg.identifier as CFString
        case "png": targetUTI = UTType.png.identifier as CFString
        case "heic", "heif": targetUTI = UTType.heic.identifier as CFString
        case "webp": targetUTI = UTType.webP.identifier as CFString
        case "tif", "tiff": targetUTI = UTType.tiff.identifier as CFString
        case "bmp": targetUTI = UTType.bmp.identifier as CFString
        default: targetUTI = UTType.jpeg.identifier as CFString
        }

        if desiredExt == "jpg" || desiredExt == "jpeg" || desiredExt == "heic" || desiredExt == "heif" || desiredExt == "webp" {
            outProps[kCGImageDestinationLossyCompressionQuality] = quality
        }

        var usedWebpPngFallback = false
        var dest = CGImageDestinationCreateWithURL(finalURL as CFURL, targetUTI, 1, nil)
        if dest == nil && desiredExt == "webp" {
            finalURL = uniqueDestinationURL(in: targetDir, stem: job.stem, ext: "png", overwrite: overwrite)
            dest = CGImageDestinationCreateWithURL(finalURL as CFURL, UTType.png.identifier as CFString, 1, nil)
            usedWebpPngFallback = (dest != nil)
        }
        guard let imageDest = dest else {
            return .failure(TroveL10n.f("export.err.encoder", fallback: "无法创建目标编码器 (%@)", desiredExt))
        }

        CGImageDestinationAddImage(imageDest, cgImage, outProps as CFDictionary)
        guard CGImageDestinationFinalize(imageDest) else {
            return .failure(TroveL10n.t("export.err.write_fail", fallback: "写入目标图像失败"))
        }

        let sz = (try? fm.attributesOfItem(atPath: finalURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
        let companions = copyCompoundCompanions(for: job, to: targetDir, overwrite: overwrite)
        return .success(
            ExportedItemEntry(
                id: job.id,
                name: finalURL.lastPathComponent,
                targetPath: finalURL.path,
                bytes: sz,
                mode: usedWebpPngFallback ? "png_fallback" : "transcode",
                srcWidth: job.srcW,
                srcHeight: job.srcH,
                dstWidth: cgImage.width,
                dstHeight: cgImage.height
            ),
            companionFiles: companions.files,
            companionBytes: companions.bytes,
            warnings: companions.warnings,
            usedWebpPngFallback: usedWebpPngFallback
        )
    }

    private nonisolated static func uniqueDestinationURL(in dir: URL, stem: String, ext: String, overwrite: Bool) -> URL {
        let filename = ext.isEmpty ? stem : "\(stem).\(ext)"
        let baseURL = dir.appendingPathComponent(filename)
        if overwrite || !FileManager.default.fileExists(atPath: baseURL.path) {
            return baseURL
        }
        for i in 1...9999 {
            let candidateName = ext.isEmpty ? "\(stem)_\(i)" : "\(stem)_\(i).\(ext)"
            let cand = dir.appendingPathComponent(candidateName)
            if !FileManager.default.fileExists(atPath: cand.path) {
                return cand
            }
        }
        return baseURL
    }

    private nonisolated static func renderContactSheetPDF(
        entries: [BackgroundContactSheetEntry],
        to url: URL,
        pageSize: CGSize,
        columns: Int,
        title: String,
        showFilename: Bool,
        showRatingAndDims: Bool,
        showExif: Bool,
        onProgress: @escaping @Sendable (Int, String) -> Void
    ) -> ContactSheetRenderOutcome {
        var mediaBox = CGRect(origin: .zero, size: pageSize)
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let cg = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)
        else { return .failed }

        let margin: CGFloat = 36
        let headerH: CGFloat = 34
        let footerH: CGFloat = 22
        let gap: CGFloat = 12
        let captionH: CGFloat = (showFilename ? 13 : 0) + (showRatingAndDims ? 12 : 0) + (showExif ? 12 : 0) + 4
        let rowsPerPage = pageSize.width > pageSize.height ? 3 : 4
        let perPage = max(1, columns * rowsPerPage)
        let totalPages = max(1, Int(ceil(Double(entries.count) / Double(perPage))))

        let usableW = pageSize.width - margin * 2
        let usableH = pageSize.height - margin * 2 - headerH - footerH
        let cellW = (usableW - gap * CGFloat(columns - 1)) / CGFloat(columns)
        let cellH = (usableH - gap * CGFloat(rowsPerPage - 1)) / CGFloat(rowsPerPage)
        let imgBoxH = max(40, cellH - captionH)

        let stamp = TroveViewFormatters.ymdHm()
        var renderedCount = 0

        for page in 0..<totalPages {
            if Task.isCancelled {
                cg.closePDF()
                try? FileManager.default.removeItem(at: url)
                return .cancelled
            }

            cg.beginPDFPage(nil)
            cg.setFillColor(NSColor.white.cgColor)
            cg.fill(mediaBox)

            cg.saveGState()
            cg.translateBy(x: 0, y: pageSize.height)
            cg.scaleBy(x: 1, y: -1)

            drawPDFText(
                title,
                in: CGRect(x: margin, y: margin, width: usableW * 0.65, height: 22),
                font: .systemFont(ofSize: 14, weight: .semibold),
                color: .black,
                cg: cg
            )
            drawPDFText(
                TroveL10n.f("export.cs.pdf_meta", fallback: "%d 项 · %@", entries.count, stamp),
                in: CGRect(x: margin + usableW * 0.65, y: margin + 3, width: usableW * 0.35, height: 16),
                font: .systemFont(ofSize: 9),
                color: .darkGray,
                alignment: .right,
                cg: cg
            )

            cg.setStrokeColor(NSColor(white: 0.85, alpha: 1).cgColor)
            cg.setLineWidth(0.6)
            cg.move(to: CGPoint(x: margin, y: margin + headerH - 6))
            cg.addLine(to: CGPoint(x: pageSize.width - margin, y: margin + headerH - 6))
            cg.strokePath()

            let startIdx = page * perPage
            let endIdx = min(entries.count, startIdx + perPage)

            for localIdx in 0..<(endIdx - startIdx) {
                if Task.isCancelled {
                    cg.restoreGState()
                    cg.endPDFPage()
                    cg.closePDF()
                    try? FileManager.default.removeItem(at: url)
                    return .cancelled
                }

                let entry = entries[startIdx + localIdx]
                let col = localIdx % columns
                let row = localIdx / columns
                let cx = margin + CGFloat(col) * (cellW + gap)
                let cy = margin + headerH + CGFloat(row) * (cellH + gap)
                let imgFrame = CGRect(x: cx, y: cy, width: cellW, height: imgBoxH)

                cg.setFillColor(NSColor(white: 0.96, alpha: 1).cgColor)
                cg.fill(imgFrame)
                cg.setStrokeColor(NSColor(white: 0.88, alpha: 1).cgColor)
                cg.setLineWidth(0.5)
                cg.stroke(imgFrame)

                let cellImage: CGImage? = {
                    if ApplePhotosURI.isApplePhotosPath(entry.path) {
                        return ApplePhotosBridge.shared.decodeCGImageForPath(
                            entry.path,
                            maxPixelSize: 640,
                            version: .edited,
                            allowNetwork: true
                        )
                    }
                    guard !ICloudPlatformService.isDataless(path: entry.path),
                          let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: entry.path) as CFURL, nil)
                    else {
                        return nil
                    }
                    let opts: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 640,
                    ]
                    return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                }()
                if let img = cellImage {
                    let iw = CGFloat(img.width)
                    let ih = CGFloat(img.height)
                    let sc = min((imgFrame.width - 4) / max(1, iw), (imgFrame.height - 4) / max(1, ih))
                    let dw = iw * sc
                    let dh = ih * sc
                    cg.saveGState()
                    cg.translateBy(x: imgFrame.minX + (imgFrame.width - dw) * 0.5, y: imgFrame.maxY - (imgFrame.height - dh) * 0.5)
                    cg.scaleBy(x: 1, y: -1)
                    cg.draw(img, in: CGRect(x: 0, y: 0, width: dw, height: dh))
                    cg.restoreGState()
                }

                var textY = cy + imgBoxH + 3
                if showFilename {
                    drawPDFText(entry.name, in: CGRect(x: cx, y: textY, width: cellW, height: 12), font: .systemFont(ofSize: 8.5, weight: .medium), color: .black, cg: cg)
                    textY += 12
                }
                if showRatingAndDims {
                    let stars = entry.star > 0 ? String(repeating: "★", count: entry.star) : ""
                    let line = [stars, entry.dimsText].filter { !$0.isEmpty }.joined(separator: "  ")
                    if !line.isEmpty {
                        drawPDFText(line, in: CGRect(x: cx, y: textY, width: cellW, height: 11), font: .systemFont(ofSize: 7.5), color: .darkGray, cg: cg)
                        textY += 11
                    }
                }
                if showExif && !entry.exifText.isEmpty {
                    drawPDFText(entry.exifText, in: CGRect(x: cx, y: textY, width: cellW, height: 11), font: .systemFont(ofSize: 7), color: .gray, cg: cg)
                }

                renderedCount += 1
                onProgress(renderedCount, TroveL10n.f("export.cs.prog_page", fallback: "第 %d/%d 页 · %@", page + 1, totalPages, entry.name))
            }

            drawPDFText(
                TroveL10n.f("export.cs.pdf_footer", fallback: "Trove 联系表 · 第 %d / %d 页", page + 1, totalPages),
                in: CGRect(x: margin, y: pageSize.height - margin - 14, width: usableW, height: 14),
                font: .systemFont(ofSize: 8),
                color: .gray,
                alignment: .center,
                cg: cg
            )

            cg.restoreGState()
            cg.endPDFPage()
        }

        cg.closePDF()
        return .success
    }

    private nonisolated static func drawPDFText(
        _ text: String,
        in rect: CGRect,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment = .left,
        cg: CGContext
    ) {
        guard !text.isEmpty, rect.width > 1, rect.height > 1 else { return }
        let ctFont = font as CTFont
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: ctFont,
            kCTForegroundColorAttributeName: color.cgColor,
        ]
        guard let cfAttr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary) else { return }
        let fullLine = CTLineCreateWithAttributedString(cfAttr)
        let fullWidth = CTLineGetTypographicBounds(fullLine, nil, nil, nil)
        let line: CTLine
        if fullWidth > Double(rect.width), rect.width > 12,
           let ellipsisAttr = CFAttributedStringCreate(nil, "…" as CFString, attrs as CFDictionary)
        {
            let ellipsisLine = CTLineCreateWithAttributedString(ellipsisAttr)
            line = CTLineCreateTruncatedLine(fullLine, Double(rect.width), .middle, ellipsisLine) ?? fullLine
        } else {
            line = fullLine
        }
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let lineW = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let x: CGFloat
        switch alignment {
        case .center:
            x = rect.minX + max(0, (rect.width - lineW) * 0.5)
        case .right:
            x = rect.maxX - lineW
        default:
            x = rect.minX
        }
        let baselineY = rect.minY + ascent
        cg.saveGState()
        cg.clip(to: rect)
        cg.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        cg.textPosition = CGPoint(x: x, y: baselineY)
        CTLineDraw(line, cg)
        cg.restoreGState()
    }
}

// MARK: - 3. DuplicateScanController (Exact / dHash / Visual AI / Video Quality Scan & Merge)

/// Detached duplicate scanning & merging controller owned by `AppState`.
/// Closing `DuplicatesSheet` never aborts an in-flight scan or merge; reopening reconnects straight
/// to live progress or cached results without rescanning from scratch.
@MainActor
final class DuplicateScanController: ObservableObject {
    let sessionId: UUID

    @Published var mode: DuplicateScanModeOption = .exact
    @Published var keepPolicy: DuplicateKeepPolicy = .highestResolution
    @Published var threshold: Double = 3
    @Published var visualMinCosine: Double = 0.93
    @Published var videoMaxHamming: Double = Double(VideoVisualDedupScanner.defaultMaxFrameHamming)
    @Published var ignoreTinyFiles: Bool = false

    @Published private(set) var isScanning: Bool = false
    @Published private(set) var isMerging: Bool = false
    @Published private(set) var mergingGroupId: String? = nil
    @Published private(set) var scanResult: DuplicateScanResult? = nil
    @Published private(set) var visualBackendNote: String = ""
    @Published private(set) var videoQualityByItemId: [String: VideoQualityMetrics] = [:]
    @Published private(set) var videoScanProgress: VideoDedupScanProgress? = nil
    @Published private(set) var videoSkippedDatalessCount: Int = 0
    @Published var keepIdOverrides: [String: String] = [:]
    @Published var feedbackText: String? = nil
    @Published var feedbackIsWarning: Bool = false

    private(set) var scannedLibraryPath: String = ""
    private var scanTask: Task<Void, Never>? = nil
    private var activeScanTaskId: String? = nil
    private var activeMergeTaskId: String? = nil
    private var mergeTask: Task<Void, Never>? = nil

    init(sessionId: UUID) {
        self.sessionId = sessionId
    }

    var hasActiveWork: Bool {
        isScanning || isMerging
    }

    private var sidSuffix: String {
        String(sessionId.uuidString.prefix(8))
    }

    func startScan(appState: AppState, preserveFeedback: Bool = false) {
        guard appState.libHandle != nil else { return }
        scanTask?.cancel()
        if !preserveFeedback {
            feedbackText = nil
        }
        visualBackendNote = ""
        videoScanProgress = nil
        videoSkippedDatalessCount = 0
        if mode != .videoQuality {
            videoQualityByItemId = [:]
        }
        isScanning = true

        let activeMode = mode
        let activeThreshold = Int(threshold.rounded())
        let minCos = Float(visualMinCosine)
        let activeVideoHamming = Int(videoMaxHamming.rounded())
        let minSize = ignoreTinyFiles ? 1024 : 0
        let libPathSnap = appState.libraryPath
        scannedLibraryPath = libPathSnap

        if let prevId = activeScanTaskId {
            TroveBackgroundScheduler.shared.finishTask(id: prevId)
        }
        let taskId = "dup.scan.\(sidSuffix).\(UUID().uuidString.prefix(6))"
        activeScanTaskId = taskId
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .duplicateScan,
            title: TroveL10n.t("task.dup_scan", fallback: "扫描重复与相似素材"),
            detail: activeMode.label,
            total: 0,
            canCancel: true,
            onOpenUI: { [weak appState] in
                appState?.openBatchSheet(.duplicates)
            },
            onCancel: { [weak self] in
                self?.cancelScan()
            }
        )

        scanTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            guard let self, let appState else { return }

            if activeMode == .visual {
                let res = await self.runVisualNearDuplicateScan(minCosine: minCos, minSize: minSize, appState: appState)
                guard !Task.isCancelled else { return }
                self.isScanning = false
                self.scanResult = res
                self.scanTask = nil
                self.notifyScanFinishedIfOutOfSight(result: res, appState: appState)
                return
            }

            if activeMode == .videoQuality {
                let output = await self.runVideoQualityDuplicateScan(
                    maxFrameHamming: activeVideoHamming,
                    minSize: minSize,
                    taskId: taskId,
                    appState: appState
                )
                guard !Task.isCancelled else { return }
                self.isScanning = false
                self.videoScanProgress = nil
                self.videoQualityByItemId = output.qualityByItemId
                self.videoSkippedDatalessCount = output.skippedDatalessCount
                self.scanResult = output.scanResult
                self.pruneKeepOverrides(for: output.scanResult.groups)
                self.scanTask = nil
                self.notifyScanFinishedIfOutOfSight(result: output.scanResult, appState: appState)
                return
            }

            let res = await appState.scanDuplicates(
                mode: activeMode.rawValue,
                threshold: activeThreshold,
                minSize: minSize
            )
            guard !Task.isCancelled else { return }
            self.isScanning = false
            self.scanResult = res
            self.scanTask = nil
            if let res {
                self.pruneKeepOverrides(for: res.groups)
                self.notifyScanFinishedIfOutOfSight(result: res, appState: appState)
            } else {
                self.feedbackText = TroveL10n.t("dup.ui.scan_failed", fallback: "扫描重复素材失败，请检查资源库状态后重试。")
                self.feedbackIsWarning = true
            }
        }
    }

    func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        videoScanProgress = nil
        if let activeId = activeScanTaskId {
            TroveBackgroundScheduler.shared.finishTask(id: activeId)
            activeScanTaskId = nil
        }
    }

    private func pruneKeepOverrides(for groups: [DuplicateGroupInfo]) {
        var nextOverrides: [String: String] = [:]
        for g in groups {
            if let prev = keepIdOverrides[g.id], g.items.contains(where: { $0.id == prev }) {
                nextOverrides[g.id] = prev
            }
        }
        keepIdOverrides = nextOverrides
    }

    private func notifyScanFinishedIfOutOfSight(result: DuplicateScanResult, appState: AppState) {
        guard appState.activeBatchSheet != .duplicates else { return }
        if result.groups.isEmpty {
            appState.showToast(
                TroveL10n.f("task.dup_scan.done_empty", fallback: "查重扫描完成（%@）：未发现重复素材", mode.label),
                severity: .info
            )
        } else {
            appState.showToast(
                TroveL10n.f("task.dup_scan.done_found", fallback: "查重扫描完成：发现 %d 组重复素材", result.groups.count),
                severity: .success,
                viewActionTitle: TroveL10n.t("task.dup_scan.view_results", fallback: "查看结果")
            ) { [weak appState] in
                appState?.openBatchSheet(.duplicates)
            }
        }
    }

    func executeMergeGroup(
        _ group: DuplicateGroupInfo,
        keepId: String,
        mergeMeta: Bool,
        appState: AppState
    ) {
        let dropIds = group.items.map(\.id).filter { $0 != keepId }
        guard !keepId.isEmpty, !dropIds.isEmpty, !isMerging else { return }
        isMerging = true
        mergingGroupId = group.id

        let capturedLib = appState.libHandle
        let capturedLibPath = appState.libraryPath
        if let prevId = activeMergeTaskId {
            TroveBackgroundScheduler.shared.finishTask(id: prevId)
        }
        let taskId = "dup.merge.\(sidSuffix).\(UUID().uuidString.prefix(6))"
        activeMergeTaskId = taskId
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .duplicateMerge,
            title: TroveL10n.t("task.dup_merge", fallback: "合并重复素材组"),
            detail: "\(dropIds.count) 个副本",
            total: 0,
            canCancel: false,
            onOpenUI: { [weak appState] in
                appState?.openBatchSheet(.duplicates)
            }
        )

        mergeTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
                if self?.activeMergeTaskId == taskId {
                    self?.activeMergeTaskId = nil
                }
            }
            guard let self, let appState else { return }
            let ok = await appState.mergeDuplicateGroup(
                keepId: keepId,
                dropIds: dropIds,
                mergeTags: mergeMeta,
                mergeFolders: mergeMeta,
                mergeAnnotationsAndRating: mergeMeta,
                mergeVideoBookmarks: mergeMeta
            )
            self.isMerging = false
            self.mergingGroupId = nil
            self.mergeTask = nil
            guard appState.libHandle === capturedLib, appState.libraryPath == capturedLibPath else { return }
            if ok {
                let msg = appState.isInPlaceLibrary
                    ? TroveL10n.f("dup.ui.merged_hidden", fallback: "已合并重复组：隐藏 %d 个副本。", dropIds.count)
                    : TroveL10n.f("dup.ui.merged_trashed", fallback: "已合并重复组：清理 %d 个副本。", dropIds.count)
                self.feedbackText = msg
                self.feedbackIsWarning = false
                self.removeMergedGroupLocally(mergedGroupId: group.id, droppedIds: Set(dropIds))
                if appState.activeBatchSheet != .duplicates {
                    appState.showToast(msg, severity: .success)
                }
            } else {
                let msg = TroveL10n.t("dup.ui.merge_failed", fallback: "合并该重复组失败。")
                self.feedbackText = msg
                self.feedbackIsWarning = true
                if appState.activeBatchSheet != .duplicates {
                    appState.showToast(msg, severity: .warning)
                }
            }
        }
    }

    func executeMergeAll(
        groups: [DuplicateGroupInfo],
        keepIdOverrides effectiveOverrides: [String: String],
        mergeMeta: Bool,
        appState: AppState
    ) {
        guard !groups.isEmpty, !isMerging else { return }
        isMerging = true
        mergingGroupId = nil

        let capturedLib = appState.libHandle
        let capturedLibPath = appState.libraryPath
        if let prevId = activeMergeTaskId {
            TroveBackgroundScheduler.shared.finishTask(id: prevId)
        }
        let taskId = "dup.merge.\(sidSuffix).\(UUID().uuidString.prefix(6))"
        activeMergeTaskId = taskId
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .duplicateMerge,
            title: TroveL10n.t("task.dup_merge_all", fallback: "一键合并重复素材"),
            detail: "\(groups.count) 组",
            total: groups.count,
            canCancel: false,
            onOpenUI: { [weak appState] in
                appState?.openBatchSheet(.duplicates)
            }
        )

        mergeTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
                if self?.activeMergeTaskId == taskId {
                    self?.activeMergeTaskId = nil
                }
            }
            guard let self, let appState else { return }
            let merged = await appState.mergeAllDuplicateGroups(
                groups,
                keepIdOverrides: effectiveOverrides,
                mergeTags: mergeMeta,
                mergeFolders: mergeMeta,
                mergeAnnotationsAndRating: mergeMeta,
                mergeVideoBookmarks: mergeMeta
            )
            self.isMerging = false
            self.mergeTask = nil
            guard appState.libHandle === capturedLib, appState.libraryPath == capturedLibPath else { return }
            if merged > 0 {
                let msg = TroveL10n.f("dup.ui.merged_all", fallback: "已一键合并 %d / %d 组重复素材。", merged, groups.count)
                self.feedbackText = msg
                self.feedbackIsWarning = merged < groups.count
                if appState.activeBatchSheet != .duplicates {
                    appState.showToast(msg, severity: merged < groups.count ? .warning : .success)
                    self.scanResult = nil
                } else {
                    self.startScan(appState: appState, preserveFeedback: true)
                }
            } else {
                let msg = TroveL10n.t("dup.ui.merge_all_failed", fallback: "未能合并重复组，请检查只读状态或重试。")
                self.feedbackText = msg
                self.feedbackIsWarning = true
                if appState.activeBatchSheet != .duplicates {
                    appState.showToast(msg, severity: .warning)
                }
            }
        }
    }

    func removeMergedGroupLocally(mergedGroupId: String, droppedIds: Set<String>) {
        keepIdOverrides.removeValue(forKey: mergedGroupId)
        for (gid, kid) in keepIdOverrides where droppedIds.contains(kid) {
            keepIdOverrides.removeValue(forKey: gid)
        }
        guard let current = scanResult else { return }

        var nextGroups: [DuplicateGroupInfo] = []
        nextGroups.reserveCapacity(max(0, current.groups.count - 1))
        var totalDup = 0
        var totalGrouped = 0
        var totalWasted: UInt64 = 0

        for grp in current.groups {
            if grp.id == mergedGroupId { continue }
            let remainingItems = grp.items.filter { !droppedIds.contains($0.id) }
            guard remainingItems.count >= 2 else {
                keepIdOverrides.removeValue(forKey: grp.id)
                continue
            }
            let updatedGrp: DuplicateGroupInfo
            if remainingItems.count == grp.items.count {
                updatedGrp = grp
            } else {
                let nextKeep = remainingItems.contains(where: { $0.id == grp.recommendedKeepId })
                    ? grp.recommendedKeepId
                    : keepPolicy.chooseKeepId(from: remainingItems, fallback: remainingItems[0].id)
                let totalSz = remainingItems.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
                let wasted = remainingItems
                    .filter { $0.id != nextKeep }
                    .reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
                updatedGrp = DuplicateGroupInfo(
                    id: grp.id,
                    key: grp.key,
                    mode: grp.mode,
                    distance: grp.distance,
                    size: totalSz,
                    wastedBytes: wasted,
                    recommendedKeepId: nextKeep,
                    items: remainingItems
                )
            }
            nextGroups.append(updatedGrp)
            totalGrouped += updatedGrp.items.count
            totalDup += max(0, updatedGrp.items.count - 1)
            totalWasted += updatedGrp.wastedBytes
        }

        scanResult = DuplicateScanResult(
            mode: current.mode,
            threshold: current.threshold,
            groups: nextGroups,
            duplicateItemCount: totalDup,
            totalGroupedItems: totalGrouped,
            wastedBytes: totalWasted,
            scannedCount: current.scannedCount,
            hashedCount: current.hashedCount,
            cachedCount: current.cachedCount,
            capped: current.capped
        )
    }

    func resetForLibraryChange() {
        cancelScan()
        mergeTask?.cancel()
        mergeTask = nil
        isMerging = false
        mergingGroupId = nil
        scanResult = nil
        visualBackendNote = ""
        videoQualityByItemId = [:]
        videoScanProgress = nil
        videoSkippedDatalessCount = 0
        keepIdOverrides = [:]
        feedbackText = nil
        scannedLibraryPath = ""
        if let activeId = activeMergeTaskId {
            TroveBackgroundScheduler.shared.finishTask(id: activeId)
            activeMergeTaskId = nil
        }
    }

    // MARK: - Scan Workers

    private func runVideoQualityDuplicateScan(
        maxFrameHamming: Int,
        minSize: Int,
        taskId: String,
        appState: AppState
    ) async -> VideoDedupScanOutput {
        guard let lib = appState.libHandle else {
            return VideoDedupScanOutput(
                scanResult: DuplicateScanResult(
                    mode: "video_quality", threshold: maxFrameHamming, groups: [],
                    duplicateItemCount: 0, totalGroupedItems: 0, wastedBytes: 0,
                    scannedCount: 0, hashedCount: 0, cachedCount: 0, capped: false
                ),
                qualityByItemId: [:],
                skippedDatalessCount: 0
            )
        }

        let excludedFolders = PrivacyVaultController.shared.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )

        let reportVideoProgress: @Sendable (VideoDedupScanProgress) -> Void = { [weak self] progress in
            Task { @MainActor [weak self] in
                self?.videoScanProgress = progress
                let detail = progress.total > 0 ? "\(progress.completed) / \(progress.total)" : progress.stageDescription
                TroveBackgroundScheduler.shared.updateTask(
                    id: taskId,
                    detail: detail,
                    processed: progress.completed,
                    total: progress.total,
                    progress: progress.total > 0 ? Double(progress.completed) / Double(progress.total) : nil
                )
            }
        }
        let worker = Task.detached(priority: .userInitiated) {
            let candidates = VideoVisualDedupScanner.buildCandidates(
                from: lib,
                minSize: minSize,
                excludedFolderIds: excludedFolders
            )
            return await VideoVisualDedupScanner.scan(
                candidates: candidates,
                maxFrameHamming: maxFrameHamming,
                minSize: minSize,
                onProgress: reportVideoProgress
            )
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private func runVisualNearDuplicateScan(
        minCosine: Float,
        minSize: Int,
        appState: AppState
    ) async -> DuplicateScanResult {
        guard let lib = appState.libHandle else {
            return DuplicateScanResult(
                mode: "visual", threshold: 0, groups: [],
                duplicateItemCount: 0, totalGroupedItems: 0, wastedBytes: 0,
                scannedCount: 0, hashedCount: 0, cachedCount: 0, capped: false
            )
        }

        var clusters: [SemanticNearDuplicateCluster] = []
        var scannedTotal: Int = 0
        let hasSigLIP = appState.semanticEngine.indexedCount >= 2
        let hasFeaturePrint = appState.vision.indexedPrintCount >= 2
        if !hasSigLIP && !hasFeaturePrint {
            visualBackendNote = TroveL10n.t("dup.ui.backend_unindexed", fallback: "未建索引")
            return DuplicateScanResult(
                mode: "visual", threshold: Int(((1.0 - minCosine) * 100).rounded()), groups: [],
                duplicateItemCount: 0, totalGroupedItems: 0, wastedBytes: 0,
                scannedCount: 0, hashedCount: 0, cachedCount: 0, capped: false
            )
        }

        let initialHiddenVaultIds = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )
        let allowedVisualIds: Set<String>?
        if !initialHiddenVaultIds.isEmpty {
            let vaultClause = appState.vaultExclusionQueryClause(hiddenIds: initialHiddenVaultIds)
            allowedVisualIds = await Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled, let qh = lib.runQueryV2(q: vaultClause) else { return Set<String>() }
                var allowed = Set<String>()
                allowed.reserveCapacity(qh.total)
                for pos in 0..<qh.total {
                    if Task.isCancelled { return Set<String>() }
                    if let idx = qh.itemIdx(at: pos), let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                        allowed.insert(iid)
                    }
                }
                return allowed
            }.value
            if Task.isCancelled {
                return DuplicateScanResult(
                    mode: "visual", threshold: Int(((1.0 - minCosine) * 100).rounded()), groups: [],
                    duplicateItemCount: 0, totalGroupedItems: 0, wastedBytes: 0,
                    scannedCount: 0, hashedCount: 0, cachedCount: 0, capped: false
                )
            }
        } else {
            allowedVisualIds = nil
        }

        if hasSigLIP {
            visualBackendNote = TroveL10n.t("dup.ui.backend_siglip", fallback: "SigLIP 2 引擎")
            scannedTotal = appState.semanticEngine.indexedCount
            clusters = await appState.semanticEngine.findSemanticNearDuplicates(
                minCosine: minCosine,
                allowedIds: allowedVisualIds
            )
            if Task.isCancelled {
                return DuplicateScanResult(
                    mode: "visual", threshold: Int(((1.0 - minCosine) * 100).rounded()), groups: [],
                    duplicateItemCount: 0, totalGroupedItems: 0, wastedBytes: 0,
                    scannedCount: 0, hashedCount: 0, cachedCount: 0, capped: false
                )
            }
        }
        if clusters.isEmpty && hasFeaturePrint {
            let fpClusters = await appState.vision.findFeaturePrintNearDuplicates(
                minCosine: max(0.84, minCosine - 0.02),
                allowedIds: allowedVisualIds
            )
            if !fpClusters.isEmpty || !hasSigLIP {
                clusters = fpClusters
                scannedTotal = appState.vision.indexedPrintCount
                visualBackendNote = hasSigLIP
                    ? TroveL10n.t("dup.ui.backend_fp_fallback", fallback: "Vision FeaturePrint Rev 2（回退）")
                    : "Vision FeaturePrint Rev 2"
            }
        }

        let hiddenVaultIds = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )
        var groups: [DuplicateGroupInfo] = []
        var totalGrouped = 0
        var totalDup = 0
        var totalWasted: UInt64 = 0

        for (idx, cl) in clusters.enumerated() {
            var entries: [DuplicateItemEntry] = []
            for iid in cl.itemIds {
                guard let itemIdx = appState.itemIndex(forItemId: iid),
                      let brief = lib.itemBrief(itemIdx: itemIdx),
                      brief.isDeleted != true
                else { continue }
                if !hiddenVaultIds.isEmpty,
                   brief.folders.contains(where: { hiddenVaultIds.contains($0) })
                {
                    continue
                }
                let sz = brief.size ?? 0
                if minSize > 0 && sz < Int64(minSize) { continue }
                entries.append(DuplicateItemEntry(
                    id: brief.id,
                    name: brief.name,
                    ext: brief.ext,
                    path: lib.originalPath(itemIdx: itemIdx) ?? "",
                    width: Int(brief.width ?? 0),
                    height: Int(brief.height ?? 0),
                    size: sz,
                    star: brief.star ?? 0,
                    tags: brief.tags,
                    folders: brief.folders,
                    btime: brief.btime ?? 0,
                    isDeleted: false
                ))
            }
            guard entries.count >= 2 else { continue }
            let keepId = keepPolicy.chooseKeepId(from: entries, fallback: entries[0].id)
            let totalSz = entries.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
            let wasted = entries.filter { $0.id != keepId }.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
            let distPct = max(0, min(100, Int(((1.0 - cl.avgCosine) * 100.0).rounded())))

            groups.append(DuplicateGroupInfo(
                id: "vis_\(idx)_\(cl.id.prefix(24))",
                key: cl.id,
                mode: "visual",
                distance: distPct,
                size: totalSz,
                wastedBytes: wasted,
                recommendedKeepId: keepId,
                items: entries
            ))
            totalGrouped += entries.count
            totalDup += max(0, entries.count - 1)
            totalWasted += wasted
        }

        return DuplicateScanResult(
            mode: "visual",
            threshold: Int(((1.0 - minCosine) * 100).rounded()),
            groups: groups,
            duplicateItemCount: totalDup,
            totalGroupedItems: totalGrouped,
            wastedBytes: totalWasted,
            scannedCount: scannedTotal,
            hashedCount: 0,
            cachedCount: scannedTotal,
            capped: clusters.count >= 200
        )
    }
}
