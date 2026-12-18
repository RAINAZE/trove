import Foundation

/// The handle selects the workspace root and key in Rust. A client cannot supply a path.
struct WorkRecordDB: Sendable {
    let library: TroveLibraryHandle
    let libraryID: String
    private struct Read: Encodable {
        let library, kind: String
        let id: String?
        let offset, limit: Int
        let summary: Bool
        let member_offset: Int
        let member_limit: Int?
    }
    struct Change: Encodable, Sendable {
        let kind, id: String
        let record: Data?
        var expected: String?
        init<T: Encodable>(_ value: T, kind: String, id: String) throws {
            self.kind = kind
            self.id = id
            record = try JSONEncoder().encode(value)
        }
        init(remove kind: String, id: String) {
            self.kind = kind
            self.id = id
            record = nil
        }
    }

    func page<T: Decodable>(_ type: T.Type, kind: String, id: String? = nil,
                            offset: Int = 0, limit: Int = 128, summary: Bool = false, memberOffset: Int = 0, memberLimit: Int? = nil) throws -> [T] {
        try library.readWorkflow("workspace_records", payload: Read(library: libraryID, kind: kind,
            id: id, offset: offset, limit: limit, summary: summary, member_offset: memberOffset, member_limit: memberLimit))
    }

    func all<T: Decodable>(_ type: T.Type, kind: String, summary: Bool = false) throws -> [T] {
        var items: [T] = []
        while true {
            let chunk = try page(type, kind: kind, offset: items.count, summary: summary)
            items += chunk
            if chunk.count < 128 { return items }
        }
    }

    func write(_ changes: [Change], migrate: Bool = false) throws {
        let rows: [[String: Any]] = try changes.map { change in
            var row: [String: Any] = ["kind": change.kind, "id": change.id]
            if let expected = change.expected { row["expected"] = expected }
            if let data = change.record { row["record"] = try JSONSerialization.jsonObject(with: data) }
            return row
        }
        let result = library.workflowMutate(op: "workspace.records", payload: [
            "library": libraryID, "migrate": migrate, "changes": rows
        ])
        guard result?["status"] as? String == "success" else {
            throw WorkflowReadFailure(message: result?["message"] as? String)
        }
    }

    func save<T: Encodable>(_ value: T, kind: String, id: String) throws {
        try write([Change(value, kind: kind, id: id)])
    }

    func remove(_ kind: String, id: String) throws { try write([Change(remove: kind, id: id)]) }

    func checkReview(_ task: ReviewSession) throws {
        struct Header: Decodable { let revision: String }
        guard let expected = task.revision,
              try page(Header.self, kind: "review", id: task.key, limit: 1, summary: true).first?.revision == expected else {
            throw WorkflowReadFailure(message: "review_conflict")
        }
    }

    /// All legacy files remain in place as the migration backup. Never mark a failed import complete.
    func migrate(from dir: URL) throws {
        struct Marker: Decodable { let version: Int }
        if let marker = try page(Marker.self, kind: "_schema").first {
            guard marker.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
            return
        }
        let fm = FileManager.default
        func read<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T? {
            guard fm.fileExists(atPath: url.path) else { return nil }
            guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw CocoaError(.fileReadNoPermission)
            }
            return try JSONDecoder().decode(type, from: Data(contentsOf: url))
        }
        var changes: [Change] = []
        for value in try read([TaskContext].self, dir.appendingPathComponent("lists.json")) ?? [] {
            changes.append(try Change(value, kind: "list", id: value.id))
        }
        for value in try read([SavedQuerySnapshot].self, dir.appendingPathComponent("queries.json")) ?? [] {
            changes.append(try Change(value, kind: "query", id: value.id))
        }
        if var value = try read(ReviewSession.self, dir.appendingPathComponent("review.json")) {
            value.legacy = true
            value.revision = UUID().uuidString
            changes.append(try Change(value, kind: "review", id: value.key))
        }
        let history = dir.appendingPathComponent("history")
        if fm.fileExists(atPath: history.path) {
            guard try history.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw CocoaError(.fileReadNoPermission)
            }
            for url in try fm.contentsOfDirectory(at: history, includingPropertiesForKeys: nil) where url.pathExtension == "json" {
                if let task = try read(TaskReceipt.self, url) { changes.append(try Change(task, kind: "task", id: task.id)) }
            }
        }
        try write(changes.reversed(), migrate: true)
    }

    struct Delta: Codable, Sendable {
        let added, removed: [String]
    }
    func delta(before: [String], after: [String]) throws -> Delta {
        try library.readWorkflow("ordered_delta", payload: ["before": before, "after": after])
    }
}

extension AppState {
    var workRecordDB: WorkRecordDB? {
        guard let libHandle, !workbench.libraryID.isEmpty else { return nil }
        return WorkRecordDB(library: libHandle, libraryID: workbench.libraryID)
    }
}
