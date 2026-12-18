import Foundation

/// Real catalog copy, independent STATE_DIR and two AppState lifetimes. All media and
/// projects in this scenario were generated in the current workspace probe.
@MainActor
func verifyContinuousWorkflow(_ root: URL) async throws {
    let fm = FileManager.default
    let dir = root.appendingPathComponent("continuity")
    let file = dir.appendingPathComponent("proof.troveproject")
    let copy = dir.appendingPathComponent("Mirror.trovelib")
    let source = try await VisualMatrixFixture.build(under: dir)
    let ids = (0..<3).compactMap { source.lib.itemId(itemIdx: UInt32($0)) }
    let ready = await E2EProbeUtil.waitUntil(timeout: 8) { !source.appState.workbench.loading }
    try E2EProbeUtil.expect(ready && ids.count == 3, "synthetic project was not ready")
    let (a, b, c) = (ids[0], ids[1], ids[2])
    let original = source.appState.extendedMeta.triageFlag(for: a)
    do {
        let st = source.appState
        defer { st.shutdownSession(synchronousCheckpoint: true) }
        try await verifyFilingInbox(st)
        let db = try E2EProbeUtil.unwrap(st.workRecordDB, "project records missing")
        let list = try E2EProbeUtil.unwrap(st.workbench.addList(name: "Client", ids: [a,b]), "missing client list")
        let query = SavedQuerySnapshot(st, name: "Approved", original: [b])
        st.workbench.saveQuery(query)
        let board = MoodboardDoc(id: "references", name: "Reference board", items: [
            MoodboardNode(id: "node", itemId: c, x: 10, y: 20, w: 100, h: 100, zIndex: 1)
        ])
        try E2EProbeUtil.expect(st.extendedMeta.upsertMoodboard(board), "cannot link board")
        let project = StudioProject(libraryID: db.libraryID, name: "Continuous workflow",
                                    lists: [list.id], queries: [query.id], boards: [board.id])
        st.workbench.saveProject(project)
        st.workbench.activeProject = project.id
        let old = try E2EProbeUtil.unwrap(st.workbench.currentProject, "active project missing")
        var edit = old
        edit.archived = true
        st.workbench.saveProject(edit)
        var restore = try E2EProbeUtil.unwrap(st.workbench.projects.first, "archive lost project")
        restore.archived = false
        st.workbench.saveProject(restore)
        st.workbench.activeProject = project.id
        st.workbench.flush()
        var stale = old
        stale.name = "Outdated"
        stale.revision = UUID().uuidString
        var change = try WorkRecordDB.Change(stale, kind: "project", id: stale.id)
        change.expected = old.revision
        do {
            try db.write([change])
            throw ProbeFailure("stale edit replaced a restored project")
        } catch let error as WorkflowReadFailure {
            try E2EProbeUtil.expect(error.message == "project_conflict", "wrong conflict error \(String(describing: error.message))")
        }
        let current = try E2EProbeUtil.unwrap(st.workbench.currentProject, "project restore failed")
        st.startReview(.survey, itemIds: ids, source: .group)
        try E2EProbeUtil.expect(st.setTriage(.pick, forItemIds: [a]) && st.setTriage(.reject, forItemIds: [c]), "marking")
        st.changeReviewRound(forward: true)
        try E2EProbeUtil.expect(st.review.ids == [a,b], "incorrect second round")
        st.dismissReviewStage(.survey)
        let packageURL = dir.appendingPathComponent("Offline")
        let package = try await st.createCustomerPackage(ids: [a,b], to: packageURL, watermark: "Studio")
        let feedback = dir.appendingPathComponent("feedback.json")
        try await verifyCustomerBrowser(package: packageURL, token: package.id, count: 2,
                                        mark: TriageFlag.reject.rawValue, destination: feedback)
        let preview = try await st.previewCustomerReview(feedback)
        try preview.apply(to: st, selected: [a,b])
        st.review.flush()
        let archive = try st.packageProject(current)
        try E2EProbeUtil.expect(archive.tasks.count == 2 && archive.boardMembers[board.id] == [c], "incomplete project")
        try JSONEncoder().encode(archive).write(to: file, options: .atomic)
    }

    try fm.copyItem(at: source.libURL, to: copy)
    let previous = try E2EProbeUtil.unwrap(ProcessInfo.processInfo.environment["TROVE_STATE_DIR"], "missing isolation")
    setenv("TROVE_STATE_DIR", dir.appendingPathComponent("other-state").path, 1)
    defer { setenv("TROVE_STATE_DIR", previous, 1) }
    let st = AppState(isPrimaryWindowSession: false)
    st.isLiveUITestMode = true
    st.ingestManager.isPrimaryHTTPPortOwner = false
    st.ingestManager.shouldAutoStartHTTP = false
    defer { st.shutdownSession(synchronousCheckpoint: true) }
    st.openLibrary(path: copy.path)
    let opened = await E2EProbeUtil.waitUntil(timeout: 10) {
        st.libHandle != nil && !st.isLoadingLibrary && !st.workbench.loading && st.workbench.db != nil
    }
    try E2EProbeUtil.expect(opened && st.workbench.projects.isEmpty && st.review.sessions.isEmpty, "copy inherited local work")
    let data = try JSONDecoder().decode(ProjectPackage.self, from: Data(contentsOf: file))
    let preview = try st.previewProject(data)
    try E2EProbeUtil.expect(preview.missing == 0 && preview.changedBoards == 0 && !preview.duplicate, "invalid transfer preview")
    try await st.importProject(preview)
    let loaded = await E2EProbeUtil.waitUntil(timeout: 8) { !st.workbench.loading && st.review.sessions.count == 2 }
    let tasks = st.review.sessions
    try E2EProbeUtil.expect(loaded && st.activeProjectIDs == ids && st.workbench.queries.first?.original == [b] &&
        tasks.contains { $0.rounds == [ids,[a,b]] && $0.decisions?[a] == .pick && $0.decisions?[c] == .reject } &&
        tasks.contains { $0.comments?[b] == "Note only" && $0.decisions?[a] == .reject } &&
        st.extendedMeta.triageFlag(for: a) == original, "copy lost decisions, roster, notes or original flags")
}
