import Foundation
import Combine

/// Only stable asset IDs cross a library reload. The presentation arrays on
/// AppState contain the current page so decoding stays bounded at four/nine.
struct ReviewSession: Codable, Identifiable, Sendable {
    var taskID: String?
    var revision: String?
    var key: String { taskID ?? "existing" }
    var id: String { key }
    var name: String?
    var projectID: String?
    var archived: Bool?
    var legacy: Bool?
    var decisions: [String:TriageFlag]?
    var baseline: [String:TriageFlag]?
    var comments: [String:String]?
    var modified: Date?
    @MainActor var title: String { name ?? StudioText.t("untitled") }
    var members: [String] { rounds.first ?? [] }
    var progress: Int { decisions?.values.filter { $0 != .none }.count ?? 0 }

    enum Stage: String, Codable { case survey, compare }
    enum Source: String, Codable { case selection, results, shelf, group }
    enum Filter: String, Codable, CaseIterable, Identifiable {
        case all, pick, unflagged, reject
        var id: String { rawValue }
        func matches(_ flag: TriageFlag) -> Bool {
            switch self {
            case .all: return true
            case .pick: return flag == .pick
            case .reject: return flag == .reject
            case .unflagged: return flag == .none
            }
        }
    }

    let libraryID: String
    let source: Source
    var rounds: [[String]]
    var stage: Stage
    var filter: Filter = .all
    var focusID: String?
    var referenceID: String?
    var compareSlots = 4
    var ids: [String] { rounds.last ?? [] }
    var pin: String? { stage == .compare ? referenceID : nil }
    var pageSize: Int { stage == .survey ? 9 : compareSlots - (pin == nil ? 0 : 1) }
}

struct ReviewCounts {
    var total = 0
    var picks = 0
    var rejects = 0
    var remaining: Int { max(0, total - picks - rejects) }

    mutating func count(_ flag: TriageFlag, delta: Int) {
        switch flag {
        case .pick: picks += delta
        case .reject: rejects += delta
        case .none: break
        }
    }
}

@MainActor
final class ReviewSessionStore: ObservableObject {
    @Published private(set) var session: ReviewSession?
    @Published private(set) var saved: [ReviewSession] = []
    private var db: WorkRecordDB?
    private struct Edit {
        let flags: [String:TriageFlag]
        let untouched: Set<String>
    }
    private var undo: [Edit] = []
    private var redo: [Edit] = []
    var canUndo: Bool { !undo.isEmpty }
    var canRedo: Bool { !redo.isEmpty }
    var sessions: [ReviewSession] {
        guard let session else { return saved }
        return [session] + saved.filter { $0.key != session.key }
    }
    var onSave: ((ReviewSession, String?) -> Void)?
    var defaultProject: String?
    @Published private(set) var position = 0
    @Published private(set) var counts = ReviewCounts()
    @Published private(set) var storageError: String?
    @Published var oneHanded = UserDefaults.standard.bool(forKey: "trove.review.oneHanded") {
        didSet { UserDefaults.standard.set(oneHanded, forKey: "trove.review.oneHanded") }
    }
    private(set) var libraryID = ""
    private(set) var ids: [String] = []
    private var positions: [String: Int] = [:]
    private var saveTask: Task<Void, Never>?
    private let io = DispatchQueue(label: "trove.review.io", qos: .utility)
    private var dirty = false
    private var file: URL?
    private var countedRevision: UInt64?
    private var hints: [String: UInt32] = [:]
    var lightboxIDs: [String]?
    var lightboxFromStage = false
    var detached = false

    var pageSize: Int { session?.pageSize ?? 9 }
    var page: Int { position / pageSize }
    var pageCount: Int { (ids.count + pageSize - 1) / pageSize }
    var pageIDs: [String] {
        let start = page * pageSize
        var result = Array(ids.dropFirst(start).prefix(pageSize))
        if let pin = session?.pin, !result.isEmpty { result.insert(pin, at: 0) }
        return result
    }

    func bind(libraryID: String, storage: WorkRecordDB? = nil) {
        guard self.libraryID != libraryID || db?.library !== storage?.library else { return }
        flush()
        self.libraryID = libraryID
        db = storage
        saved = []
        defaultProject = nil
        session = nil
        file = nil
        storageError = nil
        dirty = false
        resetPresentation()
        guard !libraryID.isEmpty, storage == nil else { return }
        guard libraryID != ".", libraryID != "..", !libraryID.contains("/") else { return }
        let url = TrovePaths.stateRoot().appendingPathComponent("workspaces", isDirectory: true)
            .appendingPathComponent(libraryID, isDirectory: true).appendingPathComponent("review.json")
        file = url
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let saved = try JSONDecoder().decode(ReviewSession.self, from: Data(contentsOf: url))
            guard saved.libraryID == libraryID, [2, 4].contains(saved.compareSlots),
                  !saved.ids.isEmpty else { return }
            session = saved
        } catch {
            storageError = error.localizedDescription
        }
    }

    func install(_ records: [ReviewSession], meta: ExtendedMetadataStore) {
        let old = session
        saved = records.filter { $0.libraryID == libraryID && [2,4].contains($0.compareSlots) && !$0.rounds.isEmpty }
            .sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
        for i in saved.indices where saved[i].legacy == true {
            var flags = [String:TriageFlag]()
            for id in saved[i].members {
                let flag = meta.triageFlag(for: id)
                if flag != .none { flags[id] = flag }
            }
            saved[i].decisions = flags
            saved[i].baseline = flags
            saved[i].legacy = nil
            let upgraded = persist(saved[i])
            saved[i] = upgraded
        }
        if !dirty {
            if let old {
                session = saved.first { $0.key == old.key && $0.archived != true }
            } else {
                session = saved.first { $0.archived != true }
            }
            if session?.key != old?.key {
                resetPresentation()
            } else if session != nil && session?.revision != old?.revision {
                // Changes from another window invalidate this window's undo stack.
                undo = []
                redo = []
                rebuild(meta, persist: false)
            }
        }
    }

    private func persist(_ record: ReviewSession) -> ReviewSession {
        guard db != nil, let onSave else { return record }
        var copy = record
        copy.revision = UUID().uuidString
        onSave(copy, record.revision)
        return copy
    }

    func writeFailed(id: String, message: String) {
        storageError = message
        guard session?.key == id else { return }
        // Do not replay a second deferred save based on a rejected revision.
        saveTask?.cancel()
        dirty = false
        undo = []
        redo = []
    }

    func saveRecord(_ record: ReviewSession) {
        guard record.libraryID == libraryID else { return }
        storageError = nil
        let updated = persist(record)
        saved.removeAll { $0.key == updated.key }
        saved.insert(updated, at: 0)
        if session?.key == updated.key {
            dirty = false
            saveTask?.cancel()
            session = updated
        }
    }

    @discardableResult
    func select(_ record: ReviewSession, meta: ExtendedMetadataStore) -> Bool {
        guard record.libraryID == libraryID else { return false }
        save()
        guard let latest = sessions.first(where: { $0.key == record.key }), latest.archived != true else { return false }
        resetPresentation()
        session = latest
        rebuild(meta, persist: false)
        return true
    }

    func archive(_ record: ReviewSession, archived: Bool) {
        guard record.libraryID == libraryID, var copy = sessions.first(where: { $0.key == record.key }) else { return }
        copy.archived = archived
        if session?.key == record.key {
            dirty = false
            session = nil
            resetPresentation()
        }
        saveRecord(copy)
    }

    func flag(_ id: String) -> TriageFlag { session?.decisions?[id] ?? .none }

    @discardableResult
    func mark(_ changes: [String:TriageFlag], meta: ExtendedMetadataStore, history: Int = 0, restoreUntouched: Set<String> = []) -> Bool {
        guard let current = session, !changes.isEmpty else { return false }
        let eligible = Set(history == 0 ? current.ids : current.members)
        guard changes.keys.allSatisfy(eligible.contains) else { return false }
        var previous: [String:TriageFlag] = [:]
        var marks = current.decisions ?? [:]
        var original = current.baseline ?? [:]
        for (id, value) in changes where flag(id) != value {
            previous[id] = flag(id)
            if original[id] == nil { original[id] = meta.triageFlag(for: id) }
            marks[id] = value
        }
        guard !previous.isEmpty else { return true }
        let edit = Edit(flags: previous, untouched: Set(previous.keys.filter { current.decisions?[$0] == nil }))
        for id in restoreUntouched { marks.removeValue(forKey: id); original.removeValue(forKey: id) }
        if history == -1 { redo.append(edit) }
        else {
            undo.append(edit)
            if history == 0 { redo.removeAll() }
        }
        session?.baseline = original
        session?.decisions = marks
        didMark(previous, meta: meta)
        scheduleSave()
        return true
    }

    func stepHistory(redoing: Bool, meta: ExtendedMetadataStore) -> Bool {
        guard let change = redoing ? redo.popLast() : undo.popLast() else { return false }
        return mark(change.flags, meta: meta, history: redoing ? 1 : -1, restoreUntouched: change.untouched)
    }

    private func resetPresentation() {
        undo = []; redo = []
        ids = []
        positions = [:]
        hints = [:]
        position = 0
        counts = ReviewCounts()
        countedRevision = nil
        detached = false
        lightboxIDs = nil
        lightboxFromStage = false
    }

    func flush() {
        saveTask?.cancel()
        saveTask = nil
        save()
        io.sync {}
        WorkspaceStorage.io.sync {}
    }

    private func save() {
        guard dirty, var session else { return }
        if db != nil {
            session.modified = Date()
            dirty = false
            saveRecord(session)
            return
        }
        guard let file else { return }
        dirty = false
        io.async { [weak self] in
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(session).write(to: file, options: .atomic)
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, self.file == file else { return }
                    self.storageError = error.localizedDescription
                    self.dirty = true
                }
            }
        }
    }

    private func scheduleSave() {
        dirty = true
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 450_000_000) } catch { return }
            self?.save()
        }
    }

    func start(ids: [String], source: ReviewSession.Source, stage: ReviewSession.Stage,
               hints: [String: UInt32], meta: ExtendedMetadataStore, slots: Int = 4) {
        save()
        resetPresentation()
        let ordered = OrderedAssetSet(ids).ids
        guard !ordered.isEmpty else { return }
        self.hints = hints
        session = ReviewSession(taskID: UUID().uuidString, name: StudioText.t("review") + " " + String(saved.count + 1),
                                projectID: defaultProject, decisions: [:], baseline: [:], modified: Date(), libraryID: libraryID, source: source, rounds: [ordered], stage: stage,
                                focusID: ordered.first, compareSlots: slots)
        rebuild(meta)
    }

    func rebuild(_ meta: ExtendedMetadataStore, persist: Bool = true) {
        guard let session else { return }
        let current = session.ids
        if session.filter == .all && session.pin == nil {
            ids = current
        } else {
            ids = current.filter { $0 != session.pin && session.filter.matches(flag($0)) }
        }
        positions.removeAll(keepingCapacity: true)
        for (i, id) in ids.enumerated() { positions[id] = i }
        position = session.focusID.flatMap { positions[$0] } ?? min(position, max(0, ids.count - 1))
        self.session?.focusID = ids.isEmpty ? nil : ids[position]
        recount(meta)
        if persist { scheduleSave() }
    }

    private func recount(_ meta: ExtendedMetadataStore) {
        var next = ReviewCounts(total: ids.count)
        for id in ids { next.count(flag(id), delta: 1) }
        counts = next
        countedRevision = meta.revision
    }

    func syncMetadata(_ meta: ExtendedMetadataStore) {
        guard countedRevision != meta.revision else { return }
        if session?.filter == .all || lightboxIDs != nil {
            recount(meta)
        } else {
            rebuild(meta)
        }
    }

    /// Incremental for repeated culling, including compound winner/loser writes.
    func didMark(_ previous: [String: TriageFlag], meta: ExtendedMetadataStore) {
        guard !ids.isEmpty else { return }
        if session?.filter != .all && lightboxIDs == nil {
            rebuild(meta)
            return
        }
        var next = counts
        for (id, old) in previous where positions[id] != nil {
            next.count(old, delta: -1)
            next.count(flag(id), delta: 1)
        }
        counts = next
        countedRevision = meta.revision
    }

    func setFilter(_ filter: ReviewSession.Filter, meta: ExtendedMetadataStore) {
        session?.filter = filter
        position = 0
        rebuild(meta)
    }

    func setStage(_ stage: ReviewSession.Stage, meta: ExtendedMetadataStore) {
        session?.stage = stage
        rebuild(meta)
    }

    func setSlots(_ count: Int, meta: ExtendedMetadataStore) {
        guard session?.compareSlots != count else { return }
        session?.compareSlots = count
        rebuild(meta)
    }

    func setReference(_ id: String?, meta: ExtendedMetadataStore) {
        if let id, positions[id] == nil || ids.count < 2 { return }
        session?.referenceID = id
        rebuild(meta)
    }

    func focus(id: String) {
        guard let target = positions[id] else { return }
        focus(at: target)
    }

    func focus(at target: Int) {
        guard ids.indices.contains(target), session?.focusID != ids[target] else { return }
        position = target
        session?.focusID = ids[target]
        scheduleSave()
    }

    func remove(ids removed: Set<String>, meta: ExtendedMetadataStore) {
        guard var current = session, !removed.isEmpty else { return }
        for i in current.rounds.indices {
            current.rounds[i].removeAll { removed.contains($0) }
        }
        if let pin = current.referenceID, removed.contains(pin) { current.referenceID = nil }
        while current.rounds.last?.isEmpty == true { current.rounds.removeLast() }
        session = current
        rebuild(meta)
    }

    func moveRound(forward: Bool, meta: ExtendedMetadataStore) -> Bool {
        guard let current = session else { return false }
        if forward {
            guard current.rounds.count < 3 else { return false }
            let next = current.ids.filter {
                let mark = flag($0)
                return current.rounds.count == 1 ? mark != .reject : mark == .pick
            }
            guard !next.isEmpty else { return false }
            session?.rounds.append(next)
        } else {
            guard current.rounds.count > 1 else { return false }
            session?.rounds.removeLast()
        }
        session?.filter = .all
        session?.referenceID = nil
        session?.focusID = nil
        position = 0
        rebuild(meta)
        return true
    }

    func nextUnmarked(from index: Int, in sequence: [String], meta: ExtendedMetadataStore) -> Int? {
        for offset in 0..<sequence.count {
            let pos = (index + offset + 1) % sequence.count
            if flag(sequence[pos]) == .none { return pos }
        }
        return nil
    }

    /// Indices are hints, validated against the current handle before use.
    func resolve(_ id: String, in state: AppState) -> UInt32? {
        guard let lib = state.libHandle else { return nil }
        let idx: UInt32
        if let hint = hints[id], lib.itemId(itemIdx: hint) == id {
            idx = hint
        } else if let found = state.itemIndex(forItemId: id) {
            idx = found
            hints[id] = found
        } else {
            return nil
        }
        guard !state.isItemHiddenInLockedVault(itemIdx: idx),
              let brief = lib.itemBrief(itemIdx: idx), brief.id == id,
              brief.isDeleted != true || state.scope == .trash else { return nil }
        return idx
    }

    func reviewKey(_ key: String, shifted: Bool = false) -> String {
        guard oneHanded, !shifted else { return key }
        switch key {
        case "a": return "x"
        case "s": return "u"
        case "d": return "p"
        default: return key
        }
    }
}
