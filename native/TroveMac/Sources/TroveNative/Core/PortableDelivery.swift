import Foundation

/// Output settings only. A project cannot grant overwrite permission, choose a directory,
/// publish the review-package identifier or supply arbitrary IDs through export options.
struct DeliverySpecification: Codable, Sendable {
    let format: ExportFormatOption
    let maxEdge: Int?
    let keepOriginalFormatOnResize: Bool
    let qualityPercent: Double
    let preserveFolders: Bool
    var filenameTemplate: String
    let stripEXIF: Bool
    let stripGPS: Bool
    let stripAIPrompt: Bool
    var privacyPolicy: ExportPrivacyPolicy
    let colorProfile: ExportColorProfileOption
    let applePhotosVersion: ApplePhotosVersionMode

    init(_ p: BackgroundExportController.FileExportParams) {
        format = p.format
        maxEdge = p.maxEdge
        keepOriginalFormatOnResize = p.keepOriginalFormatOnResize
        qualityPercent = p.qualityPercent
        preserveFolders = p.preserveFolders
        filenameTemplate = p.filenameTemplate
        stripEXIF = p.stripEXIF
        stripGPS = p.stripGPS
        stripAIPrompt = p.stripAIPrompt
        privacyPolicy = p.privacyPolicy
        colorProfile = p.colorProfile
        applePhotosVersion = p.applePhotosVersion
    }

    func options(to folder: URL) -> BackgroundExportController.FileExportParams {
        .init(outDir: folder, targetItemIds: [], explicitItemIds: nil, format: format, maxEdge: maxEdge,
              keepOriginalFormatOnResize: keepOriginalFormatOnResize, qualityPercent: qualityPercent,
              preserveFolders: preserveFolders, filenameTemplate: filenameTemplate, stripEXIF: stripEXIF,
              stripGPS: stripGPS, stripAIPrompt: stripAIPrompt, privacyPolicy: privacyPolicy,
              colorProfile: colorProfile, overwriteExisting: false, applePhotosVersion: applePhotosVersion)
    }

    /// Literal text in a custom template can contain private names or paths. Keep only field
    /// expressions and separators when transferring between projects. Ask again about raw copies.
    var portable: Self {
        var spec = self
        let fieldsOnly = #"^(?:\{(?:name|id|seq|date|camera|w|h)\}|[ _.,()×+-])*$"#
        if filenameTemplate.utf8.count > 512 || filenameTemplate.range(of: fieldsOnly, options: .regularExpression) == nil {
            spec.filenameTemplate = "{name}"
        }
        if privacyPolicy == .allowUnstripped { spec.privacyPolicy = .undecided }
        return spec
    }
}

struct PortableDelivery: Codable, Sendable {
    let version: Int
    let parentVersion: Int?
    let date: Date
    let specification: DeliverySpecification
    let items: [DeliveryStamp]
    var failures: [DeliveryFailure]?

    var references: [String] { items.map(\.id) + (failures?.map(\.id) ?? []) }
}

@MainActor
extension AppState {
    func portableDeliveries(projectID: String, visibleIDs: Set<String>? = nil,
                            boardIDs: Set<String> = []) throws -> [PortableDelivery] {
        guard let db = workRecordDB else { throw CustomerDeliveryError.problem("wrongLibrary") }
        let versions = try DeliveryVersion.load(db).reversed().filter { $0.projectID == projectID }
        // Historical versions may contain assets later removed from the project.
        // Apply an optional caller restriction separately from today's membership.
        var candidates = Set<String>()
        for version in versions {
            candidates.formUnion(version.items.map(\.id))
            candidates.formUnion(version.failures?.map(\.id) ?? [])
        }
        if let visibleIDs { candidates.formIntersection(visibleIDs) }
        let allowed = try visibleDeliveryIDs(candidates, library: db.library)
        let boards = extendedMeta.doc.moodboards.filter { boardIDs.contains($0.id) }
        let origins = DeliveryBoardIndex(boards: boards, assets: allowed)
        var result: [PortableDelivery] = []
        var numbers: [String: Int] = [:]
        for version in versions {
            let rows = origins.portable(version.items.filter { allowed.contains($0.id) })
            let failed = version.failures?.filter { allowed.contains($0.id) } ?? []
            guard !rows.isEmpty || !failed.isEmpty else { continue }
            let number = result.count + 1
            numbers[version.id] = number
            result.append(PortableDelivery(version: number, parentVersion: version.parentID.flatMap { numbers[$0] },
                date: version.date, specification: version.specification.portable, items: rows,
                failures: failed.isEmpty ? nil : failed))
        }
        return result
    }

    func deliveryImports(_ versions: [PortableDelivery], projectID: String, permitted: Set<String>, boardIDs: Set<String>) throws -> [WorkRecordDB.Change] {
        guard !versions.isEmpty else { return [] }
        guard let library = libHandle else { throw CustomerDeliveryError.problem("wrongLibrary") }
        let candidates = Set(versions.flatMap(\.references))
        let allowed = try visibleDeliveryIDs(candidates, library: library)
        guard candidates.isSubset(of: permitted) else { throw CocoaError(.fileReadCorruptFile) }
        let boards = extendedMeta.doc.moodboards.filter { boardIDs.contains($0.id) }
        let origins = DeliveryBoardIndex(boards: boards, assets: allowed)
        var mapping: [Int: String] = [:]
        var changes: [WorkRecordDB.Change] = []
        for (index, source) in versions.enumerated() {
            let spec = source.specification
            guard source.version == index + 1,
                  source.parentVersion.map({ $0 > 0 && $0 < source.version }) ?? true,
                  (0...100).contains(spec.qualityPercent),
                  spec.maxEdge.map({ (16...16384).contains($0) }) ?? true,
                  source.date.timeIntervalSince1970.isFinite else { throw CocoaError(.fileReadCorruptFile) }
            var last = 0
            var seen = Set<String>()
            var numbers = Set<Int>()
            for item in source.items {
                guard !item.id.isEmpty, seen.insert(item.id).inserted, item.sequence > last,
                      numbers.insert(item.sequence).inserted,
                      item.sequence <= Int(Int32.max), item.signature.utf8.count == 64,
                      item.signature.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
                else { throw CocoaError(.fileReadCorruptFile) }
                last = item.sequence
            }
            last = 0
            for item in source.failures ?? [] {
                guard !item.id.isEmpty, seen.insert(item.id).inserted, item.sequence > last,
                      item.sequence <= Int(Int32.max), numbers.insert(item.sequence).inserted
                else { throw CocoaError(.fileReadCorruptFile) }
                last = item.sequence
            }
            let rows = origins.portable(source.items.filter { allowed.contains($0.id) })
            let failed = source.failures?.filter { allowed.contains($0.id) } ?? []
            guard !rows.isEmpty || !failed.isEmpty else { continue }
            let copy = DeliveryVersion(id: UUID().uuidString, projectID: projectID,
                parentID: source.parentVersion.flatMap { mapping[$0] }, date: source.date,
                specification: spec.portable, items: rows, failures: failed.isEmpty ? nil : failed)
            mapping[source.version] = copy.id
            changes.append(try WorkRecordDB.Change(copy, kind: "deliveryVersion", id: copy.id))
        }
        return changes
    }

    func visibleDeliveryIDs(_ ids: Set<String>, library: TroveLibraryHandle) throws -> Set<String> {
        let sources = DeliveryManifest.Sources(self, lib: library)
        let rows = Array(ids)
        var visible = Set<String>()
        let size = SelectionPageRequest.pageSize
        for start in stride(from: 0, to: rows.count, by: size) {
            let entries = rows[start..<min(rows.count, start + size)].map { ExportPlanEntry(id: $0, sequence: 1) }
            let page = try library.exportPlan(entries: entries, revision: sources.revision,
                hidden: sources.hidden.union(sources.vaultFolders), format: .original, template: nil, preserveFolders: false)
            visible.formUnion(page.rows.keys)
        }
        return visible
    }
}
