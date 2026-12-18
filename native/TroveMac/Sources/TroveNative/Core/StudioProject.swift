import Foundation

struct StudioProject: Identifiable, Codable, Sendable {
    var id = UUID().uuidString
    let libraryID: String
    var name: String
    var revision: String?
    var archived = false
    var members: [String] = []
    var lists: [String] = []
    var queries: [String] = []
    var boards: [String] = []
    var output = ""
    var deliveries: [[String:String]] = []
}

struct ProjectPackage: Codable, Sendable {
    let version: Int
    var project: StudioProject
    var lists: [TaskContext]
    var queries: [SavedQuerySnapshot]
    var tasks: [ReviewSession]
    var boardMembers: [String: [String]]
    var deliveries: [PortableDelivery]
}

struct ProjectPreview: Identifiable {
    let id = UUID()
    let package: ProjectPackage
    let missing, invalid, changedBoards: Int
    let permitted: Set<String>
    let duplicate: Bool
    let revision: UInt64
    let vault: UInt64
}

enum StudioText {
    static func t(_ key: String) -> String { TroveL10n.t("studio." + key, fallback: key) }
}

extension WorkspaceTaskStore {
    var currentProject: StudioProject? {
        projects.first { $0.id == activeProject && !$0.archived }
    }

    func saveProject(_ project: StudioProject) {
        guard project.libraryID == libraryID else { return }
        var updated = project
        updated.revision = UUID().uuidString
        projects.removeAll { $0.id == project.id }
        projects.insert(updated, at: 0)
        if project.archived && project.id == activeProject { activeProject = nil }
        submit { [updated] db in
            var change = try WorkRecordDB.Change(updated, kind: "project", id: updated.id)
            change.expected = project.revision
            try db.write([change])
        }
    }

    func removeProject(_ id: String) {
        guard let revision = projects.first(where: { $0.id == id })?.revision else { return }
        if activeProject == id { activeProject = nil }
        projects.removeAll { $0.id == id }
        submit { db in
            var change = WorkRecordDB.Change(remove: "project", id: id)
            change.expected = revision
            try db.write([change])
        }
    }

    func append(_ ids: [String], to list: TaskContext) {
        guard let current = lists.first(where: { $0.id == list.id }), current.libraryID == libraryID else { return }
        replaceList(id: current.id, ids: current.assets.ids + ids)
    }
}

extension AppState {
    var activeProjectID: String? { workbench.currentProject?.id }

    func usableAsset(_ id: String) -> Bool {
        guard let idx = itemIndex(forItemId: id), !isItemHiddenInLockedVault(itemIdx: idx),
              let brief = libHandle?.itemBrief(itemIdx: idx) else { return false }
        return brief.id == id && brief.isDeleted != true
    }

    func members(of project: StudioProject) -> [String] {
        var members = project.members
        for list in workbench.lists where project.lists.contains(list.id) { members += list.assets.ids }
        for query in workbench.queries where project.queries.contains(query.id) { members += query.original ?? [] }
        for record in review.sessions where record.projectID == project.id { members += record.members }
        for board in extendedMeta.doc.moodboards where project.boards.contains(board.id) {
            members += board.items.map(\.itemId).filter { !$0.isEmpty }
        }
        return OrderedAssetSet(members).ids
    }

    var activeProjectIDs: [String] {
        guard let project = workbench.currentProject else { return [] }
        return members(of: project).filter(usableAsset)
    }

    func projectReferenceIndex() -> [String:[String]] {
        var refs = deliveryReferenceIndex()
        for list in workbench.lists {
            for id in list.assets.ids { refs[id, default: []].append(list.name) }
        }
        for project in workbench.projects {
            for id in members(of: project) { refs[id, default: []].append(project.name) }
        }
        for task in review.sessions {
            for id in task.members { refs[id, default: []].append(task.title) }
        }
        for board in extendedMeta.doc.moodboards {
            for item in board.items where !item.itemId.isEmpty { refs[item.itemId, default: []].append(board.name) }
        }
        return refs
    }

    func projectReferenceTitles(for id: String) -> [String] {
        guard usableAsset(id) else { return [] }
        let lists = workbench.lists.filter { $0.assets.ids.contains(id) }.map(\.name)
        let projects = workbench.projects.filter { members(of: $0).contains(id) }.map(\.name)
        let tasks = review.sessions.filter { $0.members.contains(id) }.map(\.title)
        return lists + projects + tasks + deliveryReferenceTitles(for: id)
    }

    func linkBoardToActiveProject(_ id: String) {
        guard var p = workbench.currentProject, !p.boards.contains(id) else { return }
        p.boards.append(id)
        workbench.saveProject(p)
    }

    func queryAvailable(_ query: SavedQuerySnapshot) -> Bool {
        query.resolved(in: self) != nil
    }

    func packageProject(_ project: StudioProject) throws -> ProjectPackage {
        guard project.libraryID == workbench.libraryID, !privacyVault.isPrivacyShieldActive else {
            throw CocoaError(.fileReadNoPermission)
        }
        guard let libHandle else { throw CocoaError(.fileReadNoPermission) }
        let linkedQueries = workbench.queries.compactMap { query -> SavedQuerySnapshot? in
            guard project.queries.contains(query.id), let target = query.resolved(in: self, requireIndex: false) else { return nil }
            var portable = query
            portable.scope = target.scope
            return portable
        }
        let candidates = Set(members(of: project)).union(linkedQueries.compactMap(\.referenceID))
        let permitted = try visibleDeliveryIDs(candidates, library: libHandle)
        let privateFolders = DeliveryManifest.Sources(self, lib: libHandle).vaultFolders
        var p = project
        p.revision = nil
        p.members = project.members.filter(permitted.contains)
        let lists = workbench.lists.filter { p.lists.contains($0.id) }.map {
            TaskContext(id: $0.id, libraryID: $0.libraryID, name: $0.name,
                assets: OrderedAssetSet($0.assets.ids.filter(permitted.contains)), date: $0.date)
        }
        p.lists = lists.map(\.id)
        let queries = linkedQueries.filter { query in
            if case .folder(let id) = query.scope, privateFolders.contains(id) { return false }
            return query.referenceID.map(permitted.contains) ?? true
        }.map { q in
            var query = q
            query.original = q.original?.filter(permitted.contains)
            return query
        }
        p.queries = queries.map(\.id)
        var boards: [String: [String]] = [:]
        for board in extendedMeta.doc.moodboards where project.boards.contains(board.id) {
            let snapshot = board.items.map(\.itemId).filter { !$0.isEmpty }
            if snapshot.allSatisfy(permitted.contains) { boards[board.id] = snapshot }
        }
        p.boards = project.boards.filter { boards[$0] != nil }
        let tasks = review.sessions.compactMap { task -> ReviewSession? in
            guard task.projectID == p.id else { return nil }
            var copy = task
            copy.revision = nil
            copy.rounds = task.rounds.map { $0.filter(permitted.contains) }.filter { !$0.isEmpty }
            guard !copy.rounds.isEmpty else { return nil }
            copy.comments = task.comments?.filter { permitted.contains($0.key) }
            copy.decisions = task.decisions?.filter { permitted.contains($0.key) }
            copy.baseline = task.baseline?.filter { permitted.contains($0.key) }
            copy.focusID = task.focusID.flatMap { permitted.contains($0) ? $0 : nil }
            copy.referenceID = task.referenceID.flatMap { permitted.contains($0) ? $0 : nil }
            return copy
        }
        let deliveries = try portableDeliveries(projectID: p.id, boardIDs: Set(p.boards))
        let included = Set(members(of: p)).intersection(permitted).union(deliveries.flatMap(\.references))
        p.deliveries = deliveryProjectSummary(projectID: p.id, visibleIDs: included)
        return ProjectPackage(version: 1, project: p, lists: lists, queries: queries, tasks: tasks,
            boardMembers: boards, deliveries: deliveries)
    }

    private func validReview(_ task: ReviewSession, library: String) -> Bool {
        guard task.libraryID == library, (1...3).contains(task.rounds.count), [2,4].contains(task.compareSlots) else { return false }
        var previous = Set(task.members)
        for round in task.rounds {
            let ids = Set(round)
            guard !ids.isEmpty, !ids.contains(""), ids.count == round.count, ids.isSubset(of: previous) else { return false }
            previous = ids
        }
        if let id = task.referenceID, !task.members.contains(id) { return false }
        return true
    }

    func previewProject(_ value: ProjectPackage) throws -> ProjectPreview {
        let key = workbench.libraryID
        guard let libHandle, value.version == 1, !key.isEmpty, value.project.libraryID == key,
              value.lists.allSatisfy({ $0.libraryID == key }),
              value.queries.allSatisfy({ $0.libraryID == key }),
              value.tasks.allSatisfy({ validReview($0, library: key) })
        else { throw WorkflowReadFailure(message: StudioText.t("wrongLibrary")) }
        var all = Set(value.project.members)
        for list in value.lists { all.formUnion(list.assets.ids) }
        for task in value.tasks { all.formUnion(task.rounds.joined()) }
        for q in value.queries { all.formUnion(q.original ?? []) }
        var value = value
        guard Set(value.project.boards) == Set(value.boardMembers.keys) else { throw CocoaError(.fileReadCorruptFile) }
        var changed = 0
        // Restore only identical boards. Freeze the original roster if the other copy drifted.
        var fixed = value.project.members
        var linked: [String] = []
        for id in value.project.boards {
            guard let snapshot = value.boardMembers[id] else { throw CocoaError(.fileReadCorruptFile) }
            all.formUnion(snapshot)
            let local = extendedMeta.doc.moodboards.first { $0.id == id }
            if local?.items.map(\.itemId).filter({ !$0.isEmpty }) == snapshot {
                linked.append(id)
            } else {
                fixed += snapshot
                changed += 1
            }
        }
        value.project.members = OrderedAssetSet(fixed).ids
        value.project.boards = linked
        // Include historical references in the missing-asset preview, never in the active roster.
        for version in value.deliveries { all.formUnion(version.references) }
        let invalid = value.queries.filter { !queryAvailable($0) }.count
        return ProjectPreview(package: value, missing: all.filter { !usableAsset($0) }.count, invalid: invalid,
            changedBoards: changed, permitted: all,
            duplicate: workbench.projects.contains { $0.id == value.project.id || $0.name == value.project.name },
            revision: libHandle.rev, vault: privacyVault.stateRevision)
    }

    /// Copy, never overwrite. All dependent records are remapped together.
    func importProject(_ preview: ProjectPreview) async throws {
        let value = preview.package
        guard let db = workRecordDB, db.libraryID == value.project.libraryID, db.library.rev == preview.revision,
              privacyVault.stateRevision == preview.vault else { throw WorkflowReadFailure(message: "selection_changed") }
        var p = value.project
        p.id = UUID().uuidString
        p.revision = UUID().uuidString
        if preview.duplicate { p.name += " · " + StudioText.t("copy") }
        p.lists = []; p.queries = []
        for id in p.boards {
            let board = extendedMeta.doc.moodboards.first { $0.id == id }
            guard let board, board.items.map(\.itemId).filter({ !$0.isEmpty }) == value.boardMembers[id] else {
                throw WorkflowReadFailure(message: "selection_changed")
            }
        }
        var changes = try deliveryImports(value.deliveries, projectID: p.id,
            permitted: preview.permitted, boardIDs: Set(p.boards))
        for var list in value.lists {
            list.id = UUID().uuidString
            p.lists.append(list.id)
            changes.append(try .init(list, kind: "list", id: list.id))
        }
        for var q in value.queries {
            q.id = UUID().uuidString
            p.queries.append(q.id)
            changes.append(try .init(q, kind: "query", id: q.id))
        }
        for var record in value.tasks {
            record.taskID = UUID().uuidString
            record.revision = UUID().uuidString
            record.projectID = p.id
            record.legacy = nil
            let members = Set(record.members)
            record.baseline = record.baseline?.filter { members.contains($0.key) }
            record.decisions = record.decisions?.filter { members.contains($0.key) }
            record.comments = record.comments?.filter { members.contains($0.key) }
            changes.append(try .init(record, kind: "review", id: record.key))
        }
        changes.append(try .init(p, kind: "project", id: p.id))
        try await Task.detached(priority: .userInitiated) { [changes] in try db.write(changes) }.value
        guard libHandle === db.library else { return }
        workbench.activeProject = p.id
        workbench.reloadRecords()
        NotificationCenter.default.post(name: WorkspaceStorage.changed, object: workbench, userInfo: ["library":db.libraryID])
    }
}
