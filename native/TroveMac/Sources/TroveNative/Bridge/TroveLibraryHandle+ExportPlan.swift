import Foundation

/// A receipt position is stable across filtering, worker batches and retries.
struct ExportPlanEntry: Encodable, Sendable {
    let id: String
    let sequence: Int
}

struct ExportPlanPage: Decodable, Sendable {
    struct Source: Decodable, Sendable {
        let signature: String?
        let index: UInt32
        let name: String
        let ext: String
        let source: String?
        let thumbnail: String?
        let width: Double?
        let height: Double?
        let star: Int
        let camera: String?
        let lens: String?
        let iso: Double?
        let folders: [String]
        let isVirtual: Bool
        let isCompound: Bool
        let memberCount: Int
        let stem: String
        let relativeFolder: String?
        let filenames: [String]

        var subfolders: [String] {
            relativeFolder?.split(separator: "/").map(String.init) ?? []
        }
    }

    let rows: [String: Source]
    let locked: Set<String>
    let bytes: Int64
    let formats: [String: Int]

    static let empty = Self(rows: [:], locked: [], bytes: 0, formats: [:])
}

struct ExportSourceSummary: Sendable {
    struct Sample: Sendable {
        let entry: ExportPlanEntry
        let name: String
        let thumbnail: String?
    }

    var samples: [Sample] = []
    var formats: [String: Int] = [:]
    var bytes: Int64 = 0
    var count: Int { formats.values.reduce(0, +) }
}

private struct ExportPlanRequest: Encodable {
    let revision: UInt64
    let hidden: Set<String>
    let entries: [ExportPlanEntry]
    let format: ExportFormatOption
    let template: String?
    let preserveFolders: Bool
    let sampleLimit: Int?
    let recipe: String?
}

enum ExportCollision: String, Decodable {
    case clear, existing, duplicate, invalid
}

private struct ExportOutputGroups: Encodable {
    let root: String
    let overwrite: Bool
    let groups: [[String]]
}

extension TroveLibraryHandle {
    func exportPlan(
        entries: [ExportPlanEntry], revision: UInt64, hidden: Set<String>,
        format: ExportFormatOption, template: String?, preserveFolders: Bool, sampleLimit: Int? = nil,
        recipe: String? = nil
    ) throws -> ExportPlanPage {
        try readWorkflow("export_plan", payload: ExportPlanRequest(
            revision: revision, hidden: hidden, entries: entries, format: format,
            template: template, preserveFolders: preserveFolders, sampleLimit: sampleLimit, recipe: recipe
        ))
    }

    /// Count the full selection in Rust. Only transfer the thumbnail samples displayed by the sheet.
    func exportSummary(ids: [String], revision: UInt64, hidden: Set<String>) throws -> ExportSourceSummary {
        var summary = ExportSourceSummary()
        let pageSize = SelectionPageRequest.pageSize
        for start in stride(from: 0, to: ids.count, by: pageSize) {
            try Task.checkCancellation()
            let entries = (start..<min(start + pageSize, ids.count)).map { ExportPlanEntry(id: ids[$0], sequence: $0 + 1) }
            let page = try exportPlan(entries: entries, revision: revision, hidden: hidden, format: .original,
                                      template: nil, preserveFolders: false, sampleLimit: 7 - summary.samples.count)
            summary.formats.merge(page.formats, uniquingKeysWith: +)
            let total = summary.bytes.addingReportingOverflow(page.bytes)
            summary.bytes = total.overflow ? .max : total.partialValue
            if !page.rows.isEmpty {
                for entry in entries {
                    guard let item = page.rows[entry.id] else { continue }
                    summary.samples.append(.init(entry: entry, name: item.name, thumbnail: item.thumbnail ?? item.source))
                }
            }
        }
        return summary
    }

    func exportConflicts(root: URL, overwrite: Bool, groups: [[String]]) throws -> [ExportCollision] {
        try readWorkflow("export_conflicts", payload: ExportOutputGroups(
            root: root.standardizedFileURL.path, overwrite: overwrite, groups: groups
        ))
    }
}
