import AppKit
import Combine
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Detached Export Enums & Job Item Types

enum BackgroundExportMode: String, CaseIterable, Identifiable, Sendable {
    case files = "files"
    case contactSheet = "contactSheet"
    case customer

    var id: String { rawValue }

    var label: String {
        switch self {
        case .files: return TroveL10n.t("export.mode.files", fallback: "文件与转码导出")
        case .contactSheet: return TroveL10n.t("export.mode.contact_sheet", fallback: "联系表 PDF")
        case .customer: return DeliveryText.t("customer")
        }
    }
}

enum ExportPrivacyPolicy: String, Codable, Equatable, Sendable {
    case undecided
    case skipUnsupported
    case allowUnstripped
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
    let sequence: Int
    let srcPath: String
    let origExt: String
    let stem: String
    let subfolderComponents: [String]
    let srcW: Int
    let srcH: Int
    let isVirtual: Bool
    let companionMembers: [BackgroundExportCompanionMember]

    init(id: String, sequence: Int, source: ExportPlanPage.Source, companionMembers: [BackgroundExportCompanionMember] = []) {
        self.id = id
        self.sequence = sequence
        srcPath = source.source ?? ""
        origExt = source.ext
        stem = source.stem
        subfolderComponents = source.subfolders
        srcW = Int((source.width ?? 0).rounded())
        srcH = Int((source.height ?? 0).rounded())
        isVirtual = source.isVirtual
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

    // MARK: - File / Transcode / Apple Photos Background Export

    struct FileExportParams: Codable, Sendable {
        var outDir: URL
        var targetItemIds: [String]
        var explicitItemIds: [String]?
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
        var overwriteExisting: Bool
        let applePhotosVersion: ApplePhotosVersionMode
        var projectID: String?
        var followup: DeliveryFollowup?
    }

    @Published var pendingDelivery: DeliveryManifest?
    @Published private(set) var checkingDelivery = false
    @Published private(set) var lastDelivery: TaskReceipt?
    private var preflightTask: Task<Void, Never>?

    func startFileExport(params: FileExportParams, appState: AppState) {
        var params = params
        if params.followup == nil { params.projectID = appState.activeProjectID }
        prepareDelivery(.files(params), appState: appState)
    }

    func prepareDelivery(
        _ request: DeliveryRequest, appState: AppState, previous: TaskReceipt? = nil,
        removed: Set<String> = [], approved: [DeliveryManifest.Issue]? = nil, download: [String] = []
    ) {
        guard !isExporting, !checkingDelivery else {
            appState.showToast(TroveL10n.t("delivery.busy", fallback: "另一个导出任务正在进行。"), severity: .warning)
            return
        }
        guard let lib = appState.libHandle, !request.ids.isEmpty else {
            errorMessage = TroveL10n.t("delivery.unavailable", fallback: "未找到可导出的素材")
            return
        }
        let libraryID = appState.workbench.libraryID
        let receipt: TaskReceipt
        if let previous {
            guard previous.libraryID == libraryID else { return }
            receipt = previous
        } else {
            var seen = Set<String>()
            let entries = request.ids.filter { seen.insert($0).inserted }.map { TaskEntry(assetID: $0, status: .pending) }
            receipt = TaskReceipt(libraryID: libraryID, kind: .delivery, title: request.title, entries: entries,
                                  context: try? JSONEncoder().encode(request))
        }
        if case .contactSheet = request { activeMode = .contactSheet } else { activeMode = .files }
        checkingDelivery = true
        errorMessage = nil
        exportResult = nil
        lastContactSheetURL = nil
        lastDelivery = nil
        preflightTask = Task { [weak self, weak appState] in
            guard let self, let appState else { return }
            defer { self.checkingDelivery = false }
            if !download.isEmpty { _ = await appState.hydrateItems(ids: download) }
            guard !Task.isCancelled, lib === appState.libHandle, libraryID == appState.workbench.libraryID else { return }
            let sources = DeliveryManifest.Sources(appState, lib: lib)
            let worker = Task.detached(priority: .userInitiated) {
                try DeliveryManifest.preflight(request: request, receipt: receipt, sources: sources, lib: lib, removed: removed)
            }
            var plan: DeliveryManifest
            do {
                plan = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            } catch {
                guard !Task.isCancelled, lib === appState.libHandle else { return }
                self.errorMessage = error.localizedDescription
                return
            }
            guard !Task.isCancelled, lib === appState.libHandle, libraryID == appState.workbench.libraryID else { return }
            guard sources.isCurrent(in: appState, lib: lib) else {
                self.errorMessage = TroveL10n.t("organize.changed", fallback: "素材已变化，请刷新后重试。")
                return
            }
            // Approval covers the exact set of reviewed exceptions. A new failure pauses again.
            let accepted = approved?.filter { !removed.contains($0.id) }
            let remaining = plan.issues.filter { !removed.contains($0.id) }
            guard plan.readyCount > 0, plan.issues.isEmpty || remaining == accepted else {
                self.pendingDelivery = plan
                return
            }
            self.pendingDelivery = nil
            for i in plan.receipt.entries.indices where plan.receipt.entries[i].status == .pending {
                plan.receipt.entries[i].status = .running
            }
            appState.workbench.record(plan.receipt)
            self.beginDelivery(plan, lib: lib, appState: appState)
        }
    }

    func reviewDelivery(_ plan: DeliveryManifest, appState: AppState, proceed: Bool, download: Bool = false) {
        prepareDelivery(plan.request, appState: appState, previous: plan.receipt, removed: plan.removed,
                        approved: proceed ? plan.issues : nil, download: download ? plan.cloudIDs : [])
    }

    private func beginDelivery(_ plan: DeliveryManifest, lib: TroveLibraryHandle, appState: AppState) {
        let taskId = "export.\(sidSuffix).\(UUID().uuidString.prefix(6))"
        activeExportTaskId = taskId
        activeMode = plan.pdfEntries.isEmpty ? .files : .contactSheet
        isExporting = true
        doneCount = 0
        totalCount = plan.readyCount
        currentFileLabel = ""
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId, kind: .exportAssets, title: plan.receipt.title, detail: "0 / \(totalCount)",
            total: totalCount, canCancel: true,
            onOpenUI: { [weak appState] in
                guard let appState, appState.workbench.libraryID == plan.receipt.libraryID else { return }
                appState.openExportSheet(itemIds: plan.request.ids)
            },
            onCancel: { [weak self] in self?.cancelExport() }
        )
        exportTask = Task { [weak self, weak appState] in
            defer { TroveBackgroundScheduler.shared.finishTask(id: taskId) }
            guard let self, let appState else { return }
            defer {
                self.isExporting = false
                self.currentFileLabel = ""
                self.exportTask = nil
                self.activeExportTaskId = nil
            }
            let isCurrent = {
                appState.libHandle === lib && appState.workbench.libraryID == plan.receipt.libraryID
            }
            guard isCurrent() else { return }
            let report: @MainActor (Int, Int, String) -> Void = { [weak self] done, total, label in
                guard let self, self.activeExportTaskId == taskId else { return }
                self.doneCount = done
                self.currentFileLabel = label
                TroveBackgroundScheduler.shared.updateTask(id: taskId, detail: "\(done)/\(total) · \(label)",
                                                          processed: done, total: total)
            }
            var outputs: [String: [String]] = [:]
            var failures: [String: String] = [:]
            var items: [ExportedItemEntry] = []
            var notes: [String] = []
            var bytes: UInt64 = 0
            var destination = plan.request.destination
            var globalError: String?
            switch plan.request {
            case .contactSheet(let p):
                let entries = plan.pdfEntries
                let render = Task.detached(priority: .userInitiated) {
                    Self.renderContactSheetPDF(
                        entries: entries, to: p.url, pageSize: p.pageSize, columns: p.columns, title: p.title,
                        showFilename: p.showFilename, showRatingAndDims: p.showRatingAndDims, showExif: p.showExif
                    ) { done, label in
                        Task { @MainActor in report(done, entries.count, label) }
                    }
                }
                let result = await withTaskCancellationHandler { await render.value } onCancel: { render.cancel() }
                switch result {
                case .success:
                    for item in entries { outputs[item.id] = [p.url.path] }
                    destination = p.url
                case .cancelled: globalError = TroveL10n.t("delivery.cancelled", fallback: "导出已取消")
                case .invalid(let id):
                    failures[id] = TroveL10n.t("delivery.invalidImage", fallback: "图像无法解码，请修复文件后重试")
                    globalError = TroveL10n.t("delivery.incomplete", fallback: "未生成所需的全部文件")
                case .failed: globalError = TroveL10n.t("export.cs.err_failed", fallback: "生成联系表 PDF 失败，请检查目标目录写入权限。")
                }

            case .files(let p):
                let privacy = p.stripEXIF || p.stripGPS || p.stripAIPrompt
                let quality = max(0.1, min(1.0, p.qualityPercent / 100.0))
                let journalDir = appState.journalDir
                let jobs = plan.jobs
                let useRust = !p.overwriteExisting && (p.stripEXIF || (!p.stripGPS && !p.stripAIPrompt))
                func routeToRust(_ job: BackgroundExportJobItem) -> Bool {
                    if job.isVirtual { return true }
                    if privacy && !Self.isScrubbable(ext: job.origExt, format: p.format) { return false }
                    let forceSwift = p.format != .original && p.format != .webp && Self.isConvertibleBySwitchingFormat(ext: job.origExt)
                    return useRust && !forceSwift
                }
                let request = ExportTransformRequest(
                    outDir: p.outDir, format: p.format, maxSize: p.maxEdge, quality: Int((quality * 100).rounded()),
                    preserveFolders: p.preserveFolders, stripMetadata: privacy, colorProfile: p.colorProfile.rawValue,
                    keepOriginalFormatOnResize: p.keepOriginalFormatOnResize, filenameTemplate: p.filenameTemplate,
                    applePhotosVersion: p.applePhotosVersion
                )
                func apply(_ result: ExportTransformResult, ids: [String]) {
                    items.append(contentsOf: result.items)
                    notes.append(contentsOf: result.notes)
                    bytes += result.totalBytes
                    // Rust emits companions immediately after their primary. Virtual assets may have several primaries.
                    let owner = Dictionary(result.items.map { ($0.targetPath, $0.id) }, uniquingKeysWith: { first, _ in first })
                    var current: String?
                    for path in result.files {
                        if let primary = owner[path] { current = primary }
                        if let current { outputs[current, default: []].append(path) }
                    }
                    for id in ids where outputs[id] == nil {
                        failures[id] = result.errors.first(where: { $0.hasPrefix(id) }) ?? result.errors.first ?? TroveL10n.t("delivery.noOutput", fallback: "未生成文件，请检查来源和目标")
                    }
                }

                do {
                    try FileManager.default.createDirectory(at: p.outDir, withIntermediateDirectories: true)
                } catch {
                    globalError = TroveL10n.f("export.err.mkdir", fallback: "无法创建导出目录：%@", error.localizedDescription)
                    break
                }
                if appState.isApplePhotosLibrary {
                    let ids = jobs.map(\.id)
                    if let result = await appState.exportApplePhotosItems(
                        ids: ids, request: request, stripEXIF: p.stripEXIF, stripGPS: p.stripGPS,
                        stripAIPrompt: p.stripAIPrompt, privacyPolicy: p.privacyPolicy, overwriteExisting: p.overwriteExisting,
                        prepared: jobs, onProgress: report
                    ) {
                        apply(result, ids: ids)
                    } else {
                        globalError = TroveL10n.t("delivery.noOutput", fallback: "未生成文件，请检查来源和目标")
                    }
                    break
                }
                var cursor = 0
                while cursor < jobs.count && !Task.isCancelled && isCurrent() {
                    let job = jobs[cursor]
                    if VaultCacheGate.shared.isLockedVaultAsset(itemId: job.id, libraryPath: appState.libraryPath) {
                        failures[job.id] = TroveL10n.t("delivery.locked", fallback: "素材受隐私保险库保护，请先解锁")
                        cursor += 1
                        continue
                    }
                    report(cursor, jobs.count, job.stem)
                    if routeToRust(job) {
                        var end = cursor + 1
                        while end < jobs.count && end - cursor < 48 && routeToRust(jobs[end]) &&
                            !VaultCacheGate.shared.isLockedVaultAsset(itemId: jobs[end].id, libraryPath: appState.libraryPath) {
                            end += 1
                        }
                        let batch = jobs[cursor..<end]
                        let ids = batch.map(\.id)
                        let sequence = batch.map(\.sequence)
                        let raw = await Task.detached(priority: .userInitiated) {
                            lib.exportTransform(ids: ids, request: request, sequence: sequence, journalDir: journalDir)
                        }.value
                        if let result = TroveLibraryHandle.parseExportTransformResult(from: raw) {
                            apply(result, ids: ids)
                            if let data = raw?["data"] as? [String: Any] {
                                notes += data["warnings"] as? [String] ?? []
                                for error in (data["errors"] as? [[String: Any]] ?? []) {
                                    if let id = error["id"] as? String { failures[id] = error["error"] as? String ?? TroveL10n.t("delivery.incomplete", fallback: "未生成所需的全部文件") }
                                }
                            }
                        } else {
                            for id in ids { failures[id] = TroveL10n.t("delivery.failed", fallback: "导出失败") }
                        }
                        cursor = end
                    } else {
                        let unstripped = privacy && p.privacyPolicy == .allowUnstripped && !Self.isScrubbable(ext: job.origExt, format: p.format)
                        let outcome = await Task.detached(priority: .userInitiated) {
                            Self.processSingleExportJob(job: job, outDir: p.outDir, format: p.format,
                                maxEdge: p.maxEdge, keepOrigOnResize: p.keepOriginalFormatOnResize, quality: quality,
                                stripEXIF: p.stripEXIF, stripGPS: p.stripGPS, stripAI: p.stripAIPrompt,
                                allowUnstrippedCopy: unstripped, colorProfile: p.colorProfile, overwrite: p.overwriteExisting)
                        }.value
                        switch outcome {
                        case .success(let item, let extraFiles, let extraBytes, let warnings, let fallback):
                            outputs[job.id] = [item.targetPath] + extraFiles
                            bytes += item.bytes + extraBytes
                            items.append(item)
                            notes += warnings
                            if fallback { notes.append("WebP → PNG") }
                        case .skipped: failures[job.id] = TroveL10n.t("delivery.noOutput", fallback: "未生成文件，请检查来源和目标")
                        case .failure(let message): failures[job.id] = message
                        }
                        cursor += 1
                    }
                    report(cursor, jobs.count, job.stem)
                }
                for job in jobs where !job.companionMembers.isEmpty {
                    if let paths = outputs[job.id], paths.count < job.companionMembers.count + 1 {
                        failures[job.id] = failures[job.id] ?? TroveL10n.t("delivery.incomplete", fallback: "未生成所需的全部文件")
                    }
                }
            }

            guard isCurrent() else { return }
            var receipt = plan.receipt
            var errors: [String] = []
            var successes = 0
            for i in receipt.entries.indices {
                var entry = receipt.entries[i]
                guard let id = entry.assetID else { continue }
                if entry.status == .running {
                    let paths = outputs[id] ?? []
                    if !plan.privateIDs.contains(id) {
                        entry.output = paths.first
                        entry.outputs = paths
                    }
                    if paths.isEmpty || failures[id] != nil {
                        entry.status = Task.isCancelled ? .cancelled : .failed
                        entry.detail = Task.isCancelled ? TroveL10n.t("delivery.cancelled", fallback: "导出已取消") :
                            (plan.privateIDs.contains(id) ? TroveL10n.t("delivery.failed", fallback: "导出失败") : (failures[id] ?? globalError ?? TroveL10n.t("delivery.incomplete", fallback: "未生成所需的全部文件")))
                    } else {
                        entry.status = .success
                        entry.detail = TroveL10n.f("delivery.files", fallback: "%d 个文件", paths.count)
                        successes += 1
                    }
                    receipt.entries[i] = entry
                }
                if entry.status.requiresAttention { errors.append(entry.title + " · " + entry.detail) }
            }
            self.lastDelivery = receipt
            appState.workbench.record(receipt)
            if case .files(let params) = plan.request {
                let successesToRecord = receipt.entries.compactMap { entry -> DeliveryStamp? in
                    guard entry.status == .success, let id = entry.assetID else { return nil }
                    return plan.stamps[id]
                }
                let completed = appState.captureDeliveryBoards(successesToRecord, projectID: params.projectID)
                let failed = plan.deliveryFailures(receipt.entries)
                if !completed.isEmpty || !failed.isEmpty, let db = appState.workRecordDB {
                    let finished = receipt
                    do {
                        try await Task.detached(priority: .utility) {
                            try DeliveryVersion.record(db: db, receipt: finished, params: params, completed: completed, failures: failed)
                        }.value
                    } catch {
                        globalError = DeliveryText.t("versionSaveFailed")
                    }
                    guard isCurrent() else { return }
                }
            }
            let unfinished = receipt.entries.filter { $0.status != .success }.count
            let title = TroveL10n.f("delivery.done", fallback: "已完成 %d 项，未完成 %d 项", receipt.entries.count - unfinished, unfinished)
            if self.activeMode == .files {
                var seenNotes = Set<String>()
                self.exportResult = ExportTransformResult(
                    exportedCount: successes, failedCount: errors.count, skippedCount: unfinished - errors.count,
                    totalBytes: bytes, outDir: destination.path, files: plan.jobs.flatMap { outputs[$0.id] ?? [] },
                    items: items, errors: errors, notes: notes.filter { seenNotes.insert($0).inserted }
                )
            } else if successes > 0 {
                self.lastContactSheetURL = destination
            }
            self.errorMessage = globalError
            if successes > 0 {
                appState.showToast(globalError ?? title, severity: unfinished == 0 && globalError == nil ? .success : .warning,
                    viewActionTitle: TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示")) {
                    NSWorkspace.shared.activateFileViewerSelecting([destination])
                }
            } else {
                appState.showToast(globalError ?? errors.first ?? TroveL10n.t("delivery.failed", fallback: "导出失败"), severity: .warning)
            }
        }
    }

    func cancelExport() {
        preflightTask?.cancel()
        pendingDelivery = nil
        // An in-flight Rust batch may already have written files. Await its receipt before accepting another job.
        exportTask?.cancel()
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
        case invalid(String)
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

        let targetDir = job.subfolderComponents.reduce(outDir) { $0.appendingPathComponent($1, isDirectory: true) }
        if !job.subfolderComponents.isEmpty {
            guard ImportPipelineController.isSameOrInsideLibrary(targetDir, libraryPath: outDir.path) else {
                return .failure(TroveL10n.t("delivery.target", fallback: "目标目录不可写或不可用，请另选目录"))
            }
            do {
                try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
            } catch {
                return .failure(error.localizedDescription)
            }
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

    nonisolated static func uniqueDestinationURL(in dir: URL, stem: String, ext: String, overwrite: Bool) -> URL {
        let filename = ext.isEmpty ? stem : "\(stem).\(ext)"
        let baseURL = dir.appendingPathComponent(filename)
        if overwrite || !FileManager.default.fileExists(atPath: baseURL.path) {
            return baseURL
        }
        var i = 0
        while true {
            i += 1
            let candidateName = ext.isEmpty ? "\(stem)-\(i)" : "\(stem)-\(i).\(ext)"
            let cand = dir.appendingPathComponent(candidateName)
            if !FileManager.default.fileExists(atPath: cand.path) {
                return cand
            }
        }
    }

    private nonisolated static func renderContactSheetPDF(
        entries: [BackgroundContactSheetEntry],
        to destination: URL,
        pageSize: CGSize,
        columns: Int,
        title: String,
        showFilename: Bool,
        showRatingAndDims: Bool,
        showExif: Bool,
        onProgress: @escaping @Sendable (Int, String) -> Void
    ) -> ContactSheetRenderOutcome {
        let fm = FileManager.default
        let url = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).pdf")
        defer { try? fm.removeItem(at: url) }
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
                } else {
                    cg.restoreGState()
                    cg.endPDFPage()
                    cg.closePDF()
                    return .invalid(entry.id)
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
        guard !Task.isCancelled else { return .cancelled }
        do {
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: url)
            } else {
                try fm.moveItem(at: url, to: destination)
            }
            return .success
        } catch {
            return .failed
        }
    }

    nonisolated static func drawPDFText(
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

