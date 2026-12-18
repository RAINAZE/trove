import Foundation

@MainActor
func verifyStudioProjects(_ st: AppState) async throws {
    let db = try E2EProbeUtil.unwrap(st.workRecordDB, "missing project database")
    let a = try E2EProbeUtil.unwrap(db.library.itemId(itemIdx: 0), "missing source")
    let b = try E2EProbeUtil.unwrap(db.library.itemId(itemIdx: 1), "missing source")
    let initial = st.extendedMeta.triageFlag(for: a)
    let first: TriageFlag = initial == .pick ? .reject : .pick
    let second: TriageFlag = first == .pick ? .reject : .pick
    let store = st.workbench
    var project = StudioProject(libraryID: db.libraryID, name: "Studio", members: [b,a])
    let otherWindow = WorkspaceTaskStore()
    otherWindow.bind(libraryID: db.libraryID, storage: db)
    defer { otherWindow.bind(libraryID: "") }
    let list = try E2EProbeUtil.unwrap(store.addList(name: "test", ids: [b,a]), "no list")
    project.lists = [list.id]
    let query = SavedQuerySnapshot(st, name: "Studio query", original: [a])
    store.saveQuery(query)
    project.queries = [query.id]
    store.saveProject(project)
    store.activeProject = project.id
    st.startReview(.survey, itemIds: [a,b], source: .group)
    try E2EProbeUtil.expect(st.setTriage(first, forItemIds: [a]), "task A")
    st.dismissReviewStage(.survey)
    st.startReview(.survey, itemIds: [b,a], source: .group)
    try E2EProbeUtil.expect(st.setTriage(second, forItemIds: [a]), "task B")
    st.dismissReviewStage(.survey)
    st.review.flush()
    let shared = await E2EProbeUtil.waitUntil(timeout: 8) {
        otherWindow.projects.contains(where: { $0.id == project.id }) && otherWindow.lists.first?.assets.ids == [b,a]
    }
    try E2EProbeUtil.expect(shared && otherWindow.activeProject == nil, "window state or shared records crossed boundaries")
    let records = try db.all(ReviewSession.self, kind: "review")
    let one = try E2EProbeUtil.unwrap(records.first { $0.members == [a,b] }, "missing A")
    let two = try E2EProbeUtil.unwrap(records.first { $0.members == [b,a] }, "missing B")
    try E2EProbeUtil.expect(one.decisions?[a] == first && two.decisions?[a] == second &&
                          st.extendedMeta.triageFlag(for: a) == initial, "tasks leaked flags")
    st.review.archive(two, archived: true)
    st.review.archive(two, archived: false)
    let changes = st.reviewChanges(one)
    try E2EProbeUtil.expect(changes.count == 1 && st.applyReview(one, changes: changes, includeConflicts: false), "apply task")
    try E2EProbeUtil.expect(st.extendedMeta.triageFlag(for: a) == first && st.reviewChanges(two).first?.conflict == true, "conflict not shown")
    let undone = await st.undoLastAsync()
    try E2EProbeUtil.expect(undone && st.extendedMeta.triageFlag(for: a) == initial, "apply not undoable")
    let delta = try db.delta(before: [a], after: [a,b,b])
    try E2EProbeUtil.expect(delta.added == [b] && delta.removed.isEmpty, "delta not unique")
    store.lastComparison = (query.id, delta.added, [], [a,b])
    store.append(delta.added, to: list)
    store.append(delta.added, to: list)
    try E2EProbeUtil.expect(store.lists.first?.assets.ids == [b,a] && store.queries.first?.original == [a], "implicit confirmation")
    st.confirmQueryBaseline(query)
    try E2EProbeUtil.expect(store.queries.first?.original == [a,b], "incorrect confirmation")
    // The current list no longer includes these delivered items. They must
    // survive import without silently becoming members of today's project.
    let previous = try E2EProbeUtil.unwrap(db.library.itemId(itemIdx: 2), "missing prior delivery asset")
    let incomplete = try E2EProbeUtil.unwrap(db.library.itemId(itemIdx: 3), "missing failed delivery asset")
    let options = BackgroundExportController.FileExportParams(
        outDir: URL(fileURLWithPath: "/private/not-for-transfer"), targetItemIds: [previous, incomplete],
        explicitItemIds: nil, format: .original, maxEdge: nil, keepOriginalFormatOnResize: false,
        qualityPercent: 90, preserveFolders: false, filenameTemplate: "{seq}",
        stripEXIF: false, stripGPS: false, stripAIPrompt: false, privacyPolicy: .undecided,
        colorProfile: .preserve, overwriteExisting: false, applePhotosVersion: .edited)
    let failure = DeliveryFailure(id: incomplete, sequence: 9, reason: .missing)
    let version = DeliveryVersion(id: UUID().uuidString, projectID: project.id, parentID: nil,
        date: Date(timeIntervalSinceNow: -120 * 86400), specification: DeliverySpecification(options),
        items: [.init(id: previous, sequence: 7, signature: String(repeating: "b", count: 64))],
        failures: [failure])
    try db.save(version, kind: "deliveryVersion", id: version.id)
    let raw = try JSONEncoder().encode(st.packageProject(project))
    try E2EProbeUtil.expect(!String(decoding: raw, as: UTF8.self).contains("not-for-transfer"),
                           "destination in project package")
    var package = try JSONDecoder().decode(ProjectPackage.self, from: raw)
    try E2EProbeUtil.expect(package.tasks.count == 2 && package.tasks.allSatisfy { $0.revision == nil } && package.lists.first?.assets.ids == [b,a], "incomplete package")
    package.project.boards = ["board-not-available"]
    package.boardMembers = ["board-not-available": [a]]
    package.project.members.append("nonexistent")
    let preview = try st.previewProject(package)
    try E2EProbeUtil.expect(preview.duplicate && preview.missing == 1 && preview.changedBoards == 1 && preview.package.project.boards.isEmpty, "wrong import preview")
    try await st.importProject(preview)
    let loaded = await E2EProbeUtil.waitUntil(timeout: 8) { store.projects.count == 2 && st.review.sessions.count == 4 }
    try E2EProbeUtil.expect(loaded && Set(st.review.sessions.compactMap(\.revision)).count == 4 && store.currentProject?.id != project.id && st.activeProjectIDs == [b,a], "import replaced work")
    let imported = try DeliveryVersion.load(db).first { $0.projectID == store.currentProject?.id }
    try E2EProbeUtil.expect(imported?.id != version.id && imported?.orderedIDs == [previous, incomplete] &&
        imported?.items.first?.sequence == 7 && imported?.failures == [failure],
        "history-only delivery references, failures or fixed numbers lost on import")
    package.project = StudioProject(libraryID: "foreign", name: "other")
    try E2EProbeUtil.expect((try? st.previewProject(package)) == nil, "foreign library accepted")
    store.removeProject(project.id)
    store.flush()
    let kept = try db.all(StudioProject.self, kind: "project")
    try E2EProbeUtil.expect(kept.count == 1 && st.usableAsset(a) && st.usableAsset(b), "project deletion affected assets")
    try await verifyReviewWindowConflict(st, db: db, task: one, id: a, next: second)
}

@MainActor
private func verifyReviewWindowConflict(_ st: AppState, db: WorkRecordDB, task: ReviewSession,
                                        id: String, next: TriageFlag) async throws {
    let peer = AppState(isPrimaryWindowSession: false)
    peer.isLiveUITestMode = true
    peer.ingestManager.isPrimaryHTTPPortOwner = false
    peer.ingestManager.shouldAutoStartHTTP = false
    defer { peer.shutdownSession(synchronousCheckpoint: true) }
    peer.openLibrary(path: st.libraryPath)
    let loaded = await E2EProbeUtil.waitUntil(timeout: 10) {
        peer.libHandle != nil && !peer.isLoadingLibrary && !peer.workbench.loading &&
        peer.review.sessions.contains { $0.key == task.key && $0.revision == task.revision }
    }
    try E2EProbeUtil.expect(loaded && st.review.select(task, meta: st.extendedMeta) &&
        peer.review.select(task, meta: peer.extendedMeta), "cannot open task in two windows")
    let original = st.extendedMeta.triageFlag(for: id)
    let preview = st.reviewChanges(task)
    try E2EProbeUtil.expect(peer.review.mark([id: next], meta: peer.extendedMeta), "peer edit rejected")
    peer.review.flush()

    // No actor suspension before either stale operation. The write has committed,
    // but the main actor has not processed its notification yet.
    try E2EProbeUtil.expect(!preview.isEmpty && !st.applyReview(task, changes: preview, includeConflicts: false) &&
        st.extendedMeta.triageFlag(for: id) == original, "stale preview reached library")
    var stale = task
    stale.name = "Stale rename"
    st.review.saveRecord(stale)
    st.review.flush()
    let refreshed = await E2EProbeUtil.waitUntil(timeout: 8) {
        st.review.storageError == StudioText.t("reviewConflict") &&
        st.review.session?.decisions?[id] == next && st.review.session?.name == task.name
    }
    let actual = try db.page(ReviewSession.self, kind: "review", id: task.key).first
    try E2EProbeUtil.expect(refreshed && actual?.name == task.name && actual?.decisions?[id] == next &&
        actual?.revision != task.revision, "stale review replaced peer decision or failed to refresh")
    var retry = try E2EProbeUtil.unwrap(st.review.session, "lost task after conflict")
    retry.name = "Retried"
    st.review.saveRecord(retry)
    st.review.flush()
    let synced = await E2EProbeUtil.waitUntil(timeout: 8) {
        peer.review.session?.name == retry.name && !peer.review.canUndo
    }
    try E2EProbeUtil.expect(synced && st.review.storageError == nil &&
        peer.review.flag(id) == next, "retry failed or peer kept stale undo history")
}

@MainActor
func verifyWorkspaceMigration(_ root: URL) throws {
    let fm = FileManager.default
    let library = root.appendingPathComponent("Upgrade.trovelib")
    let result = TroveLibraryHandle.createManagedLibrary(path: library.path, name: "Upgrade")
    try E2EProbeUtil.expect(result?["status"] as? String == "success", "fixture creation")
    let raw = try Data(contentsOf: library.appendingPathComponent("manifest.json"))
    let manifest = try JSONSerialization.jsonObject(with: raw) as? [String:Any]
    let key = try E2EProbeUtil.unwrap(manifest?["library_id"] as? String, "library_id")
    let handle = try E2EProbeUtil.unwrap(TroveLibraryHandle(path: library.path, cacheDir: nil), "test handle")
    let dir = root.appendingPathComponent("state/workspaces").appendingPathComponent(key)
    try fm.createDirectory(at: dir.appendingPathComponent("history"), withIntermediateDirectories: true)
    let db = WorkRecordDB(library: handle, libraryID: key)
    let ids = ["b", "a", "c"]
    let list = TaskContext(libraryID: key, name: "Roster", assets: OrderedAssetSet(ids))
    let review = ReviewSession(libraryID: key, source: .group, rounds: [ids, ["a","c"]], stage: .compare, focusID: "c")
    let task = TaskReceipt(libraryID: key, kind: .delivery, title: "Previous attempt",
        entries: [TaskEntry(assetID: "b", status: .success), TaskEntry(assetID: "a", status: .running)])
    let backup = try JSONEncoder().encode(review)
    let file = dir.appendingPathComponent("review.json")
    try backup.write(to: file)
    try JSONEncoder().encode([list]).write(to: dir.appendingPathComponent("lists.json"))
    try JSONEncoder().encode(task).write(to: dir.appendingPathComponent("history/item.json"))
    let queryFile = dir.appendingPathComponent("queries.json")
    try Data("[".utf8).write(to: queryFile)
    var failed = false
    do { try db.migrate(from: dir) } catch { failed = true }
    let rejected = try db.all(TaskContext.self, kind: "list")
    try E2EProbeUtil.expect(failed && rejected.isEmpty, "interrupted migration published incomplete results")
    try Data("[]".utf8).write(to: queryFile)
    let first = try WorkspaceStorage.load(db, directory: dir)
    try E2EProbeUtil.expect(first.sessions.first?.focusID == "c" && first.sessions.first?.rounds == review.rounds &&
        first.sessions.first?.legacy == true && first.lists.first?.assets.ids == ids &&
        first.receipts.first?.entries.map(\.status) == [.success, .interrupted], "lost legacy work")
    try db.remove("list", id: list.id)
    let second = try WorkspaceStorage.load(db, directory: dir)
    let original = try Data(contentsOf: file)
    try E2EProbeUtil.expect(second.lists.isEmpty && original == backup && second.sessions.count == 1,
                           "opening twice overwrote current work from backup")
    try E2EProbeUtil.expect(!fm.fileExists(atPath: library.appendingPathComponent("records.sqlite").path),
                           "private records stored in catalog")
}
