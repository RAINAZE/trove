import Combine
import Foundation

/// Only stable IDs are recoverable. The worker always uses the receiving
/// window's current settings, installation and media permissions.
struct IdleIndexBatch: Codable, Sendable {
    static let kind = "idleIndex"
    let id: String
    let ids: [String]

    static func eligible(_ ids: [String], db: WorkRecordDB, blocked: Set<String>) throws -> [String] {
        let revision = db.library.rev
        let size = SelectionPageRequest.pageSize
        var allowed = [String]()
        for start in stride(from: 0, to: ids.count, by: size) {
            let request = SemanticIndexPlan.IDPage(revision: revision, hidden: [], ai_scope: blocked,
                                                   ai_ids: Array(ids[start..<min(ids.count, start + size)]))
            let rows: [SemanticCandidate] = try db.library.readWorkflow("selection", payload: request)
            allowed.append(contentsOf: rows.map(\.id))
        }
        return allowed
    }
}

@MainActor
final class IdleIndexJournal: ObservableObject {
    private static var active = Set<String>()
    private static var recovering = Set<String>()
    private var key = UUID().uuidString
    private var storage: WorkRecordDB?
    private var blocked = Set<String>()
    private var countdown = 0
    @Published private(set) var failed = false

    func checkpoint(app: AppState, ids: ArraySlice<String>, current: String?, force: Bool, replacing old: [String] = [], buffered: [String] = []) {
        guard let db = app.workbench.db, db.library === app.libHandle else { return }
        if storage?.library !== db.library {
            detach()
            storage = db
            Self.active.insert(key)
        }
        countdown -= 1
        if !force && countdown > 0 && !ids.isEmpty { return }
        countdown = max(64, ids.count / 4)
        blocked = app.restrictedAIFolderIds()
        save(ids: ids, current: current, replacing: old, buffered: buffered)
    }

    /// Use the original handle even when a new library has already been bound.
    func save(ids: ArraySlice<String>, current: String?, replacing old: [String] = [], buffered: [String] = []) {
        guard let db = storage else { return }
        let key = self.key, blocked = self.blocked
        WorkspaceStorage.io.async { [weak self] in
            do {
                var pending = buffered
                if let current, !buffered.contains(current) { pending.append(current) }
                pending.append(contentsOf: ids)
                let visible = try IdleIndexBatch.eligible(pending, db: db, blocked: blocked)
                var changes = old.map { WorkRecordDB.Change(remove: IdleIndexBatch.kind, id: $0) }
                if visible.isEmpty {
                    changes.append(.init(remove: IdleIndexBatch.kind, id: key))
                } else {
                    changes.append(try .init(IdleIndexBatch(id: key, ids: visible), kind: IdleIndexBatch.kind, id: key))
                }
                try db.write(changes)
            } catch {
                Task { @MainActor [weak self] in
                    if self?.key == key { self?.failed = true }
                }
            }
        }
    }

    func detach() {
        Self.active.remove(key)
        key = UUID().uuidString
        storage = nil
        countdown = 0
        failed = false
    }

    /// Re-read before claiming. Another window may have resumed work since the panel opened.
    func recover(app: AppState, queue: BackgroundAIQueue) async throws {
        guard let db = app.workbench.db, Self.recovering.insert(db.libraryID).inserted else { return }
        defer { Self.recovering.remove(db.libraryID) }
        let batches = try await interrupted(in: app)
        guard !batches.isEmpty, queue.isEnabled, !app.isSafeModeActive,
              db.library === app.libHandle, app.workbench.db?.library === db.library else { return }
        queue.enqueue(itemIds: batches.flatMap(\.ids), appState: app, replacing: batches.map(\.id))
    }

    /// Run after pending checkpoint writes, outside the main actor.
    func interrupted(in app: AppState) async throws -> [IdleIndexBatch] {
        guard let db = app.workbench.db, db.library === app.libHandle, !app.privacyVault.isPrivacyShieldActive else { return [] }
        let blocked = app.restrictedAIFolderIds(), vault = app.privacyVault.stateRevision
        let skip = Self.active
        let batches: [IdleIndexBatch] = try await withCheckedThrowingContinuation { done in
            WorkspaceStorage.io.async {
                do {
                    var batches = [IdleIndexBatch]()
                    for row in try db.all(IdleIndexBatch.self, kind: IdleIndexBatch.kind) where !skip.contains(row.id) {
                        let allowed = try IdleIndexBatch.eligible(row.ids, db: db, blocked: blocked)
                        if !allowed.isEmpty { batches.append(.init(id: row.id, ids: allowed)) }
                    }
                    done.resume(returning: batches)
                } catch { done.resume(throwing: error) }
            }
        }
        guard !Task.isCancelled, app.libHandle === db.library, app.privacyVault.stateRevision == vault,
              app.restrictedAIFolderIds() == blocked else { return [] }
        return batches.filter { !Self.active.contains($0.id) }
    }
}
