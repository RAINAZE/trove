import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The only copy of the number-to-asset mapping lives in this library's local workspace.
struct CustomerPackage: Codable, Identifiable, Sendable {
    let id: String
    let date: Date
    let projectID: String?
    let sent: [DeliveryCandidate]

    var label: String {
        "\(DeliveryText.t("review")) · \(date.formatted(date: .abbreviated, time: .shortened)) · \(sent.count)"
    }

    private static func image(_ path: String) -> CGImage? {
        if ApplePhotosURI.isApplePhotosPath(path) {
            return ApplePhotosBridge.shared.decodeCGImageForPath(path, maxPixelSize: 1600,
                                                                 version: .edited, allowNetwork: false)
        }
        guard DeliveryManifest.readable(path), !ICloudPlatformService.isDataless(path: path),
              let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Always draw into a new sRGB bitmap. Never copy the original, its EXIF or a sidecar.
    private static func render(_ source: ExportPlanPage.Source, watermark: String, to url: URL, thumbnail: URL) -> Bool {
        guard let image = [source.source, source.thumbnail].compactMap({ $0 }).lazy.compactMap({ Self.image($0) }).first,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
        // PhotoKit's fast resize may return a larger cached rendition.
        let ratio = min(1.0, 1600.0 / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * ratio).rounded()))
        let height = max(1, Int((Double(image.height) * ratio).rounded()))
        guard let cg = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                 bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return false }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        cg.setFillColor(CGColor(gray: 1, alpha: 1))
        cg.fill(bounds)
        cg.draw(image, in: bounds)
        if !watermark.isEmpty {
            cg.translateBy(x: 0, y: bounds.height)
            cg.scaleBy(x: 1, y: -1)
            let size = max(1, min(bounds.width / 13, bounds.height / 12, 54))
            let rect = CGRect(x: 0, y: bounds.midY - size, width: bounds.width, height: 2 * size)
            cg.setFillColor(CGColor(gray: 0, alpha: 0.26))
            cg.fill(rect)
            BackgroundExportController.drawPDFText(watermark, in: rect.insetBy(dx: 0, dy: size * 0.36),
                font: .systemFont(ofSize: size, weight: .semibold), color: .white, alignment: .center, cg: cg)
        }
        guard let bitmap = cg.makeImage(), writeJPEG(bitmap, to: url) else { return false }
        let scale = min(1, 384 / Double(max(width, height)))
        let w = max(1, Int(Double(width) * scale)), h = max(1, Int(Double(height) * scale))
        guard let small = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        small.interpolationQuality = .high
        small.draw(bitmap, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let reduced = small.makeImage() else { return false }
        return writeJPEG(reduced, to: thumbnail)
    }

    private static func writeJPEG(_ bitmap: CGImage, to url: URL) -> Bool {
        guard let data = CFDataCreateMutable(nil, 0),
              let output = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(output, bitmap, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(output), let jpg = previewJPEG(data as Data) else { return false }
        do { try jpg.write(to: url, options: .withoutOverwriting); return true }
        catch { return false }
    }

    // ImageIO adds APP1 with the new dimensions and sRGB tag even for a fresh bitmap.
    // Walk only the generated JPEG header, keeping color profiles and compressed pixels intact.
    private static func previewJPEG(_ source: Data) -> Data? {
        guard source.starts(with: [0xff, 0xd8]), source.suffix(2).elementsEqual([0xff, 0xd9]) else { return nil }
        var result = Data(source.prefix(2))
        var position = 2
        while position + 4 <= source.count {
            guard source[position] == 0xff else { return nil }
            let marker = source[position + 1]
            if marker == 0xda {
                result.append(source[position...])
                return result
            }
            let size = Int(source[position + 2]) * 256 + Int(source[position + 3])
            let end = position + 2 + size
            guard size >= 2, end <= source.count else { return nil }
            if marker != 0xe1 && marker != 0xed && marker != 0xfe {
                result.append(source[position..<end])
            }
            position = end
        }
        return nil
    }

    static func build(
        ids: [String], in stage: URL, watermark: String, sources: DeliveryManifest.Sources, lib: TroveLibraryHandle,
        marks: [String: Int], projectID: String?, progress: @Sendable (Int) -> Void
    ) throws -> Self {
        struct Page: Encodable {
            let op = "page"
            let package: String
            let count: Int
        }
        let token = UUID().uuidString
        let html: String = try lib.readWorkflow("customer_delivery", payload: Page(package: token, count: ids.count))
        let images = stage.appendingPathComponent("previews", isDirectory: true)
        let thumbs = stage.appendingPathComponent("thumbnails", isDirectory: true)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: thumbs, withIntermediateDirectories: false)
        var sent: [DeliveryCandidate] = []
        let pageSize = SelectionPageRequest.pageSize
        for start in stride(from: 0, to: ids.count, by: pageSize) {
            let entries = (start..<min(start + pageSize, ids.count)).map { ExportPlanEntry(id: ids[$0], sequence: $0 + 1) }
            let page = try lib.exportPlan(entries: entries, revision: sources.revision,
                hidden: sources.hidden.union(sources.vaultFolders), format: .original,
                template: nil, preserveFolders: false, recipe: "review")
            for item in entries {
                try Task.checkCancellation()
                let url = images.appendingPathComponent("\(item.sequence).jpg")
                guard let row = page.rows[item.id], let signature = row.signature,
                      !VaultCacheGate.shared.isLockedVaultAsset(itemId: item.id, libraryPath: sources.libraryPath),
                      autoreleasepool(invoking: { render(row, watermark: watermark, to: url, thumbnail: thumbs.appendingPathComponent(url.lastPathComponent)) })
                else {
                    throw WorkflowReadFailure(message: TroveL10n.f("customerDelivery.badPreview",
                        fallback: "无法生成第 %d 项预览。请检查素材是否私密、离线或缺少可解码的图像。", item.sequence))
                }
                sent.append(.init(id: item.id, signature: signature, mark: marks[item.id] ?? 0))
                if sent.count % 8 == 0 || sent.count == ids.count { progress(sent.count) }
            }
        }
        let manifest: [String:Any] = ["schema": "trove-review-1", "package": token,
            "count": sent.count, "numbers": Array(1...sent.count)]
        try JSONSerialization.data(withJSONObject: manifest).write(to: stage.appendingPathComponent("manifest.json"))
        try Data(html.utf8).write(to: stage.appendingPathComponent("index.html"), options: .atomic)
        return Self(id: token, date: Date(), projectID: projectID, sent: sent)
    }
}

struct CustomerReviewRow: Decodable, Identifiable, Sendable {
    enum State: String, Decodable, Sendable { case ready, unchanged, conflict, unavailable }
    let id: String
    let number: Int
    let state: State
    let local: TriageFlag?
    let name: String?
    let mark: TriageFlag
    let note: String
}

struct CustomerReviewPreview: Sendable {
    let package: CustomerPackage
    let rows: [CustomerReviewRow]
    let sources: DeliveryManifest.Sources
    let library: TroveLibraryHandle

    static func load(file: URL, db: WorkRecordDB, sources: DeliveryManifest.Sources, marks: [String: Int]) throws -> Self {
        struct Header: Decodable { let package: String }
        struct Response: Encodable {
            let op = "response"
            let package: String
            let raw: String
            let sent, current: [DeliveryCandidate]
        }
        let invalid = CustomerDeliveryError.problem("invalid")
        let limit = 16 * 1024 * 1024
        guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw invalid }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit,
              let header = try? JSONDecoder().decode(Header.self, from: data), UUID(uuidString: header.package) != nil,
              let raw = String(data: data, encoding: .utf8) else { throw invalid }
        guard let package = try db.page(CustomerPackage.self, kind: "selectionPackage", id: header.package).first,
              package.id == header.package else { throw CustomerDeliveryError.problem("wrongLibrary") }
        let current = try db.library.deliveryCandidates(ids: package.sent.map(\.id), sources: sources, marks: marks)
        let request = Response(package: header.package, raw: raw, sent: package.sent, current: current)
        guard let rows: [CustomerReviewRow] = try? db.library.readWorkflow("customer_delivery", payload: request)
        else { throw invalid }
        return Self(package: package, rows: rows, sources: sources, library: db.library)
    }

    @MainActor func apply(to app: AppState, selected: Set<String>) throws {
        let accepted = rows.filter { $0.state != .unavailable && selected.contains($0.id) }
        guard !accepted.isEmpty, sources.allowsCustomerDelivery(in: app, lib: library),
              accepted.allSatisfy({ $0.local == app.extendedMeta.triageFlag(for: $0.id) })
        else { throw CustomerDeliveryError.problem("changed") }
        var marks: [String: TriageFlag] = [:], notes: [String: String] = [:]
        for row in accepted {
            if row.mark != .none { marks[row.id] = row.mark }
            if !row.note.isEmpty { notes[row.id] = row.note }
        }
        app.importCustomerReview(name: package.label, ids: accepted.map(\.id), marks: marks, notes: notes,
                                 projectID: package.projectID)
    }
}

@MainActor
extension AppState {
    func createCustomerPackage(ids: [String], to destination: URL, watermark: String,
                               progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> CustomerPackage {
        guard !privacyVault.isPrivacyShieldActive else { throw CustomerDeliveryError.problem("changed") }
        let ids = OrderedAssetSet(ids).ids
        guard let db = workRecordDB, !ids.isEmpty else { throw CustomerDeliveryError.problem("empty") }
        let fm = FileManager.default
        let folder = destination.deletingLastPathComponent()
        guard !ImportPipelineController.isSameOrInsideLibrary(destination, libraryPath: libraryPath),
              !fm.fileExists(atPath: destination.path), DeliveryManifest.isWritableDirectory(folder)
        else { throw CustomerDeliveryError.problem("destination") }
        let stage = folder.appendingPathComponent(".trove-review-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let sources = DeliveryManifest.Sources(self, lib: db.library)
        let marks = extendedMeta.allTriageFlagsRaw
        let projectID = activeProjectID
        let worker = Task.detached(priority: .userInitiated) {
            try CustomerPackage.build(ids: ids, in: stage,
                watermark: watermark.trimmingCharacters(in: .whitespacesAndNewlines),
                sources: sources, lib: db.library, marks: marks, projectID: projectID, progress: progress)
        }
        let package = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        guard sources.allowsCustomerDelivery(in: self, lib: db.library), projectID == activeProjectID else {
            throw CustomerDeliveryError.problem("changed")
        }
        try db.save(package, kind: "selectionPackage", id: package.id)
        do {
            try fm.moveItem(at: stage, to: destination)
        } catch {
            try? db.remove("selectionPackage", id: package.id)
            throw error
        }
        return package
    }

    func previewCustomerReview(_ url: URL) async throws -> CustomerReviewPreview {
        guard let db = workRecordDB else { throw CustomerDeliveryError.problem("wrongLibrary") }
        let sources = DeliveryManifest.Sources(self, lib: db.library)
        let marks = extendedMeta.allTriageFlagsRaw
        let result = try await Task.detached(priority: .userInitiated) {
            try CustomerReviewPreview.load(file: url, db: db, sources: sources, marks: marks)
        }.value
        try Task.checkCancellation()
        guard sources.allowsCustomerDelivery(in: self, lib: db.library) else { throw CustomerDeliveryError.problem("changed") }
        return result
    }
}

extension DeliveryManifest.Sources {
    @MainActor func allowsCustomerDelivery(in app: AppState, lib: TroveLibraryHandle) -> Bool {
        !app.privacyVault.isPrivacyShieldActive && isCurrent(in: app, lib: lib)
            && vaultFolders == app.privacyVault.allVaultFolderIds(
                folderTree: app.folderTree, libraryKey: app.currentVaultLibraryKey
            )
    }
}
