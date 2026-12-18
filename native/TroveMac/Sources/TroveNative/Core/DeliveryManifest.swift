import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A receipt keeps the initial order even when a retry processes a sparse subset.
enum DeliveryRequest: Codable, Sendable {
    struct PDF: Codable, Sendable {
        let ids: [String]
        var url: URL
        let pageSize: CGSize
        let columns: Int
        let title: String
        let showFilename: Bool
        let showRatingAndDims: Bool
        let showExif: Bool
    }

    case files(BackgroundExportController.FileExportParams)
    case contactSheet(PDF)

    var ids: [String] {
        switch self {
        case .files(let params): return params.targetItemIds
        case .contactSheet(let params): return params.ids
        }
    }

    var destination: URL {
        switch self {
        case .files(let params): return params.outDir
        case .contactSheet(let params): return params.url.deletingLastPathComponent()
        }
    }

    var title: String {
        switch self {
        case .files(let params): return TroveL10n.f("delivery.fileTitle", fallback: "文件导出 · %@", params.format.shortLabel)
        case .contactSheet: return TroveL10n.t("delivery.pdf", fallback: "联系表 PDF")
        }
    }

    // A retry never inherits permission to replace files. PDF retries produce a separate supplement.
    var forRetry: Self {
        switch self {
        case .files(var params):
            params.overwriteExisting = false
            return .files(params)
        case .contactSheet(var params):
            params.url = BackgroundExportController.uniqueDestinationURL(
                in: destination, stem: params.url.deletingPathExtension().lastPathComponent,
                ext: "pdf", overwrite: false
            )
            return .contactSheet(params)
        }
    }
}

struct DeliveryManifest: Sendable, Identifiable {
    struct Issue: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let detail: String
        let ready: Bool
    }

    var id: String { receipt.id }
    let request: DeliveryRequest
    var receipt: TaskReceipt
    var jobs: [BackgroundExportJobItem] = []
    var pdfEntries: [BackgroundContactSheetEntry] = []
    var issues: [Issue] = []
    var cloudIDs: [String] = []
    var privateIDs = Set<String>()
    var stamps: [String: DeliveryStamp] = [:]
    var requestCount = 0
    var readyCount: Int { jobs.count + pdfEntries.count }
    var removed = Set<String>()

    struct Sources: Sendable {
        let libraryPath: String
        let applePhotos: Bool
        let revision: UInt64
        let hidden: Set<String>
        let vaultFolders: Set<String>
        let cloud: [String: CloudItemResidency]

        @MainActor init(_ appState: AppState, lib: TroveLibraryHandle) {
            libraryPath = appState.libraryPath
            revision = lib.rev
            applePhotos = appState.isApplePhotosLibrary
            cloud = appState.cloudItemResidencyById
            hidden = appState.privacyVault.hiddenFolderIds(
                folderTree: appState.folderTree, libraryKey: appState.currentVaultLibraryKey
            )
            vaultFolders = appState.privacyVault.allVaultFolderIds(
                folderTree: appState.folderTree, libraryKey: appState.currentVaultLibraryKey
            )
        }

        @MainActor func isCurrent(in appState: AppState, lib: TroveLibraryHandle) -> Bool {
            lib === appState.libHandle && revision == lib.rev &&
                hidden == appState.privacyVault.hiddenFolderIds(
                    folderTree: appState.folderTree, libraryKey: appState.currentVaultLibraryKey
                )
        }
    }

    static func isWritableDirectory(_ url: URL) -> Bool {
        let fm = FileManager.default
        var candidate = url.standardizedFileURL
        var directory: ObjCBool = false
        while !fm.fileExists(atPath: candidate.path, isDirectory: &directory) {
            let parent = candidate.deletingLastPathComponent()
            guard parent.path != candidate.path else { return false }
            candidate = parent
        }
        return directory.boolValue && fm.isWritableFile(atPath: candidate.path)
    }

    static func readable(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return !path.isEmpty && FileManager.default.fileExists(atPath: path, isDirectory: &directory)
            && !directory.boolValue && FileManager.default.isReadableFile(atPath: path)
    }

    static func preflight(
        request: DeliveryRequest, receipt: TaskReceipt, sources: Sources, lib: TroveLibraryHandle, removed: Set<String>
    ) throws -> Self {
        var plan = Self(request: request, receipt: receipt, removed: removed)
        let destination = request.destination
        let inside = !sources.libraryPath.isEmpty &&
            ImportPipelineController.isSameOrInsideLibrary(destination, libraryPath: sources.libraryPath)
        let destinationError = inside
            ? TroveL10n.t("export.err.inside_lib", fallback: "导出目标目录不能位于当前资源库内")
            : (Self.isWritableDirectory(destination) ? nil : TroveL10n.t("delivery.target", fallback: "目标目录不可写或不可用，请另选目录"))
        let options: BackgroundExportController.FileExportParams?
        if case .files(let p) = request { options = p } else { options = nil }
        let recipe = try options?.recipe()
        var groups: [[String]] = []
        var page = ExportPlanPage.empty
        let pageSize = SelectionPageRequest.pageSize
        let outputFormats = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        for (i, original) in receipt.entries.enumerated() {
            try Task.checkCancellation()
            if i % pageSize == 0 {
                let end = min(i + pageSize, receipt.entries.count)
                let entries = (i..<end).compactMap { position -> ExportPlanEntry? in
                    let entry = receipt.entries[position]
                    guard let id = entry.assetID, entry.status != .success, entry.status != .skipped,
                          !removed.contains(id) else { return nil }
                    return ExportPlanEntry(id: id, sequence: options?.position(id: id, fallback: position + 1) ?? position + 1)
                }
                page = try lib.exportPlan(
                    entries: entries, revision: sources.revision, hidden: sources.hidden,
                    format: options?.format ?? .original, template: options?.filenameTemplate,
                    preserveFolders: options?.preserveFolders == true, recipe: recipe
                )
            }
            guard let id = original.assetID, original.status != .success, original.status != .skipped else { continue }
            plan.requestCount += 1
            var entry = TaskEntry(id: original.id, assetID: id, title: id, status: .pending)
            defer { plan.receipt.entries[i] = entry }
            if removed.contains(id) {
                entry.status = .skipped
                entry.detail = TroveL10n.t("delivery.skipped", fallback: "已从本次导出移除")
                continue
            }
            if page.locked.contains(id) {
                entry.title = TroveL10n.t("delivery.private", fallback: "私密素材")
                entry.status = .needsReview
                entry.detail = TroveL10n.t("delivery.locked", fallback: "素材受隐私保险库保护，请先解锁")
                continue
            }
            guard let brief = page.rows[id] else {
                entry.status = .missing
                entry.detail = TroveL10n.t("delivery.invalid", fallback: "素材标识无效或已不在库中")
                continue
            }
            if !sources.vaultFolders.isDisjoint(with: brief.folders) {
                plan.privateIDs.insert(id)
                entry.title = TroveL10n.t("delivery.private", fallback: "私密素材")
            } else {
                entry.title = brief.name.isEmpty ? id : brief.name
                if let options, let signature = brief.signature {
                    plan.stamps[id] = DeliveryStamp(id: id, sequence: options.position(id: id, fallback: i + 1), signature: signature)
                }
            }
            if let destinationError {
                entry.status = .needsReview
                entry.detail = destinationError
                continue
            }
            let path = brief.source ?? ""
            let virtual = brief.isVirtual
            let cloudOnly = sources.applePhotos ? sources.cloud[id]?.isLocallyAvailable == false
                : (!path.isEmpty && ICloudPlatformService.isDataless(path: path))
            if cloudOnly {
                entry.status = .needsReview
                entry.detail = TroveL10n.t("delivery.cloud", fallback: "原文件仅在云端或下载失败")
                plan.cloudIDs.append(id)
                continue
            }
            if !virtual && (sources.applePhotos ? ApplePhotosURI.localIdentifier(from: path) == nil : !Self.readable(path)) {
                entry.status = .missing
                entry.detail = TroveL10n.t("delivery.missing", fallback: "原文件缺失或不可读取，请重新关联")
                continue
            }

            switch request {
            case .contactSheet(let p):
                let candidates = [brief.thumbnail, path].compactMap { $0 }
                guard let imagePath = candidates.first(where: { candidate in
                    if ApplePhotosURI.isApplePhotosPath(candidate) { return true }
                    guard Self.readable(candidate), !ICloudPlatformService.isDataless(path: candidate),
                          let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: candidate) as CFURL, nil) else { return false }
                    return CGImageSourceGetCount(src) > 0
                }) else {
                    entry.status = .needsReview
                    entry.detail = TroveL10n.t("delivery.invalidImage", fallback: "图像无法解码，请修复文件后重试")
                    continue
                }
                let w = Int((brief.width ?? 0).rounded())
                let h = Int((brief.height ?? 0).rounded())
                let exif = p.showExif ? brief : nil
                let summary = [exif?.camera, exif?.lens, exif?.iso.map { "ISO \(Int($0))" }].compactMap { $0 }.joined(separator: " · ")
                plan.pdfEntries.append(.init(id: id, name: brief.name, path: imagePath, dimsText: w > 0 && h > 0 ? "\(w)×\(h)" : "",
                                             star: brief.star, exifText: summary))

            case .files(let p):
                let ext = brief.ext.lowercased()
                let privacy = p.stripEXIF || p.stripGPS || p.stripAIPrompt
                let canConvert = !virtual && BackgroundExportController.isScrubbable(ext: ext, format: p.format)
                if privacy && !canConvert && p.privacyPolicy != .allowUnstripped {
                    entry.status = p.privacyPolicy == .skipUnsupported ? .skipped : .needsReview
                    entry.detail = TroveL10n.t("delivery.privacy", fallback: "当前设置无法移除此项的隐私信息")
                    continue
                }
                let requiresImage = p.format != .original || p.maxEdge != nil || p.colorProfile != .preserve
                if (requiresImage && !canConvert) || (p.format == .heic && !outputFormats.contains(UTType.heic.identifier)) {
                    entry.status = .needsReview
                    entry.detail = TroveL10n.t("delivery.unsupported", fallback: "当前格式或处理方式不支持此项，请调整导出设置")
                    continue
                }
                if canConvert && (requiresImage || privacy) && !sources.applePhotos &&
                    CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) == nil {
                    entry.status = .needsReview
                    entry.detail = TroveL10n.t("delivery.invalidImage", fallback: "图像无法解码，请修复文件后重试")
                    continue
                }
                if virtual && brief.filenames.isEmpty {
                    entry.status = .missing
                    entry.detail = TroveL10n.t("delivery.missing", fallback: "原文件缺失或不可读取，请重新关联")
                    continue
                }
                let folders = brief.subfolders
                let dir = folders.reduce(destination) { $0.appendingPathComponent($1, isDirectory: true) }
                var companions: [BackgroundExportCompanionMember] = []
                if brief.isCompound || brief.memberCount > 1 {
                    let members = TroveLibraryHandle.parseMembers(from: lib.itemDetailDict(itemIdx: brief.index))
                    for member in members where !member.isPrimary {
                        let src = member.resolvedPath ?? ""
                        let name = URL(fileURLWithPath: src).lastPathComponent
                        let prefix = "\(member.id)__"
                        companions.append(.init(id: member.id, srcPath: src,
                            cleanFilename: name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : name,
                            role: member.role, isMissing: member.isMissing || !Self.readable(src) || ICloudPlatformService.isDataless(path: src)))
                    }
                    if companions.contains(where: \.isMissing) || members.count < brief.memberCount {
                        entry.status = .missing
                        entry.detail = TroveL10n.t("delivery.member", fallback: "复合素材的成员缺失或不可读取")
                        continue
                    }
                    if privacy && !companions.isEmpty {
                        entry.status = .needsReview
                        entry.detail = TroveL10n.t("delivery.companionPrivacy", fallback: "伴随文件不能自动移除元数据，已阻止导出")
                        continue
                    }
                }
                let names = brief.filenames + companions.map(\.cleanFilename)
                let urls = names.map { dir.appendingPathComponent($0) }
                if !folders.isEmpty && !Self.isWritableDirectory(dir) ||
                    (p.overwriteExisting && urls.contains { FileManager.default.fileExists(atPath: $0.path) && !Self.readable($0.path) }) {
                    entry.status = .needsReview
                    entry.detail = TroveL10n.t("delivery.target", fallback: "目标目录不可写或不可用，请另选目录")
                    continue
                }
                groups.append(urls.map(\.path))
                if privacy && !canConvert { entry.detail = [entry.detail, TroveL10n.t("delivery.privacyCopy", fallback: "按明确授权保留原始元数据")].filter { !$0.isEmpty }.joined(separator: " · ") }
                let sequence = p.position(id: id, fallback: i + 1)
                plan.jobs.append(.init(id: id, sequence: sequence, source: brief, companionMembers: companions))
            }
        }
        // Reserve only eligible groups. A blocked file cannot conflict with a later ready item.
        if let options, !groups.isEmpty {
            let conflicts = try lib.exportConflicts(root: destination, overwrite: options.overwriteExisting, groups: groups)
            let indices = Dictionary(uniqueKeysWithValues: plan.receipt.entries.enumerated().compactMap { index, entry in
                entry.assetID.map { ($0, index) }
            })
            var ready: [BackgroundExportJobItem] = []
            for (job, conflict) in zip(plan.jobs, conflicts) {
                guard let index = indices[job.id] else { continue }
                var entry = plan.receipt.entries[index]
                switch conflict {
                case .invalid:
                    entry.status = .needsReview
                    entry.detail = TroveL10n.t("delivery.target", fallback: "目标目录不可写或不可用，请另选目录")
                case .duplicate where options.overwriteExisting:
                    entry.status = .needsReview
                    entry.detail = TroveL10n.t("delivery.duplicate", fallback: "多个素材将写入同一文件，请调整模板或关闭覆盖")
                case .duplicate, .existing:
                    let message = options.overwriteExisting && !job.isVirtual
                        ? TroveL10n.t("delivery.overwrite", fallback: "有同名文件，将按设置替换该文件")
                        : TroveL10n.t("delivery.collision", fallback: "有同名文件，将生成唯一文件名")
                    entry.detail = entry.detail.isEmpty ? message : message + " · " + entry.detail
                case .clear: break
                }
                if entry.status == .pending { ready.append(job) }
                plan.receipt.entries[index] = entry
            }
            plan.jobs = ready
        }
        plan.issues = zip(receipt.entries, plan.receipt.entries).compactMap { previous, entry in
            guard previous.status != .success, previous.status != .skipped,
                  let id = entry.assetID, !entry.detail.isEmpty else { return nil }
            return Issue(id: id, title: entry.title, detail: entry.detail, ready: entry.status == .pending)
        }
        return plan
    }
}

@MainActor
extension AppState {
    func retryDelivery(_ receipt: TaskReceipt) {
        guard receipt.libraryID == workbench.libraryID, receipt.kind == .delivery else { return }
        guard let context = receipt.context, let request = try? JSONDecoder().decode(DeliveryRequest.self, from: context) else {
            showToast(TroveL10n.t("delivery.retryInvalid", fallback: "原始导出设置不可用，请重新选择素材。"), severity: .warning)
            return
        }
        guard !exportController.isExporting, !exportController.checkingDelivery else {
            showToast(TroveL10n.t("delivery.busy", fallback: "另一个导出任务正在进行。"), severity: .warning)
            return
        }
        let latest = workbench.receipts.first { $0.id == receipt.id } ?? receipt
        guard latest.needsAttention, !latest.isActive else { return }
        if activeBatchSheet == nil {
            workbench.panel = nil
            openExportSheet(itemIds: request.ids)
        }
        exportController.prepareDelivery(request.forRetry, appState: self, previous: latest)
    }
}
