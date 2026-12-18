import Combine
import Foundation

/// All windows in the process share a serial I/O lane. Publication stays on the owning window.
enum WorkspaceStorage {
    static let io = DispatchQueue(label: "trove.work.records", qos: .userInitiated)
    static let changed = Notification.Name("trove.work.records.changed")
    static let process = UUID().uuidString

    struct Contents: Sendable {
        var lists: [TaskContext] = []
        var queries: [SavedQuerySnapshot] = []
        var receipts: [TaskReceipt] = []
        var projects: [StudioProject] = []
        var sessions: [ReviewSession] = []
    }

    static func load(_ db: WorkRecordDB, directory: URL) throws -> Contents {
        try db.migrate(from: directory)
        var loaded = Contents()
        loaded.lists = try db.all(TaskContext.self, kind: "list").sorted { $0.date > $1.date }
        loaded.queries = try db.all(SavedQuerySnapshot.self, kind: "query")
        loaded.projects = try db.all(StudioProject.self, kind: "project")
        loaded.sessions = try db.all(ReviewSession.self, kind: "review")
        let cutoff = Date().addingTimeInterval(-90 * 86400)
        var edits: [WorkRecordDB.Change] = []
        for header in try db.all(TaskReceipt.self, kind: "task", summary: true) {
            if header.date < cutoff && !header.needsAttention && !header.isActive {
                edits.append(.init(remove: "task", id: header.id))
                continue
            }
            // Load only records with actionable entries, plus small import batches.
            if header.isActive || header.needsAttention || header.kind == .ingest || header.kind == .capture {
                guard var task = try db.page(TaskReceipt.self, kind: "task", id: header.id).first else { continue }
                if task.isActive && task.owner != process {
                    for i in task.entries.indices where [.running, .pending].contains(task.entries[i].status) {
                        task.entries[i].status = .interrupted
                    }
                    edits.append(try .init(task, kind: "task", id: task.id))
                }
                loaded.receipts.append(task)
            } else { loaded.receipts.append(header) }
        }
        if !edits.isEmpty { try db.write(edits) }
        loaded.receipts.sort { $0.date > $1.date }
        return loaded
    }
}

extension WorkspaceTaskStore {
    func loadDetails(_ task: TaskReceipt) {
        guard (task.entryCount ?? 0) > task.entries.count, let db else { return }
        let id = task.id
        WorkspaceStorage.io.async { [weak self] in
            do {
                let value = try db.page(TaskReceipt.self, kind: "task", id: id, memberOffset: task.entries.count, memberLimit: 200).first
                Task { @MainActor [weak self] in
                    guard let self, self.db?.library === db.library, let value,
                          let pos = self.receipts.firstIndex(where: { $0.id == id && $0.entries.count == task.entries.count }) else { return }
                    var merged = value
                    merged.entries = task.entries + value.entries
                    self.receipts[pos] = merged
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, self.db?.library === db.library else { return }
                    self.onError?(error.localizedDescription)
                }
            }
        }
    }

    func persist<T: Encodable & Sendable>(_ value: T, kind: String, id: String) {
        submit { try $0.save(value, kind: kind, id: id) }
    }

    func submit(onFailure: (@MainActor @Sendable (String) -> Void)? = nil,
                _ action: @escaping @Sendable (WorkRecordDB) throws -> Void) {
        guard let db else { return }
        generation &+= 1
        WorkspaceStorage.io.async { [weak self] in
            do {
                try action(db)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    NotificationCenter.default.post(name: WorkspaceStorage.changed, object: self,
                                                     userInfo: ["library": db.libraryID])
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, self.db?.library === db.library else { return }
                    onFailure?(error.localizedDescription)
                    self.onError?(error.localizedDescription)
                    self.reloadRecords()
                }
            }
        }
        if loading { reloadRecords() }
    }

    func reloadRecords() {
        guard let db, let directory else { return }
        generation &+= 1
        let ticket = generation
        WorkspaceStorage.io.async { [weak self] in
            do {
                let contents = try WorkspaceStorage.load(db, directory: directory)
                Task { @MainActor [weak self] in
                    guard let self, self.db?.library === db.library else { return }
                    guard self.generation == ticket else { return }
                    self.lists = contents.lists
                    if let id = self.lastComparison?.queryID,
                       self.queries.first(where: { $0.id == id }) != contents.queries.first(where: { $0.id == id }) {
                        self.lastComparison = nil
                    }
                    self.queries = contents.queries
                    self.receipts = contents.receipts
                    self.projects = contents.projects
                    self.onSessions?(contents.sessions)
                    self.loading = false
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, self.db?.library === db.library else { return }
                    guard self.generation == ticket else { return }
                    if self.loading {
                        self.db = nil
                        self.restoreLegacy(directory, preserveBackup: true)
                        if let data = try? Data(contentsOf: directory.appendingPathComponent("review.json")),
                           let old = try? JSONDecoder().decode(ReviewSession.self, from: data) { self.onSessions?([old]) }
                    }
                    self.loading = false
                    self.onError?(error.localizedDescription)
                }
            }
        }
    }

    func replaceQuery(_ query: SavedQuerySnapshot) {
        guard let i = queries.firstIndex(where: { $0.id == query.id && $0.libraryID == libraryID }) else { return }
        let prior = queries[i]
        queries[i] = query
        lastComparison = nil
        guard db != nil else { write(queries, to: "queries.json"); return }
        // A second window can confirm its comparison before the change notification
        // reaches us. Check on the shared serial queue, immediately before saving.
        let changed = WorkText.t("changed")
        submit { db in
            guard try db.page(SavedQuerySnapshot.self, kind: "query", id: query.id).first == prior else {
                throw WorkflowReadFailure(message: changed)
            }
            try db.save(query, kind: "query", id: query.id)
        }
    }
}
