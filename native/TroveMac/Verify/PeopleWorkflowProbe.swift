#if TROVE_VERIFY
import Foundation

@MainActor
func verifyPeopleCorrections(_ st: AppState) async throws {
    let engine = st.faceEngine
    let saved = await E2EProbeUtil.waitUntil(timeout: 5) { engine.undoableMerge != nil }
    try E2EProbeUtil.expect(saved, "missing persisted merge undo")
    let edit = try E2EProbeUtil.unwrap(engine.recentEdits.first, "missing merge record")
    engine.undoMerge(edit, appState: st)
    try E2EProbeUtil.expect(st.visiblePeopleCatalog.byID["p3"]?.n == 8 && st.personFaces.count == 8,
                          "undo did not restore identities")
    let restored = engine.faces(forPersonId: "p3")
    try E2EProbeUtil.expect(restored.filter(\.pinned).count == 1, "undo did not restore manual decisions")
    let automatic = try E2EProbeUtil.unwrap(st.personFaces.first(where: { !$0.pinned }), "missing automatic decision")
    engine.confirmFaces([automatic.stableID], appState: st)
    try E2EProbeUtil.expect(st.personFaces.first(where: { $0.stableID == automatic.stableID })?.pinned == true,
                          "manual confirmation")
    st.navigateToPeopleOverview()
    let lib = try E2EProbeUtil.unwrap(st.libHandle, "missing fixture library")
    let model = engine.activeModelId
    let query = PeopleQuery(model: model, ids: ["p1", "p2"])
    let person = try E2EProbeUtil.unwrap(st.visiblePeopleCatalog.byID["p2"], "missing person")
    let input = PersonInsights.Request(revision: lib.rev, person: person.displayLabel, hidden: [])
    let insights: PersonInsights = try lib.readWorkflow("people_insights", payload: input)
    try E2EProbeUtil.expect(insights.peers["Winter"] == 8, "co-occurrence must count assets, not faces")
    st.findPeople(query)
    try E2EProbeUtil.expect(st.scope == .all && st.queryHandle?.total == 8, "combined person search")
    let snapshot = SavedQuerySnapshot(st, name: "Co-stars")
    let decoded = try JSONDecoder().decode(SavedQuerySnapshot.self, from: JSONEncoder().encode(snapshot))
    st.resetActiveFilters()
    engine.renamePerson(pid: "p2", newName: "Studio \"B\"", appState: st)
    try E2EProbeUtil.expect(decoded.apply(to: st) && st.filters.peopleQuery == query && st.queryHandle?.total == 8,
                          "replay after rename")
    st.findPeople(PeopleQuery(model: model, ids: query.ids, match: .any))
    try E2EProbeUtil.expect(st.queryHandle?.total == 16, "union in the same scope")
    st.navBack()
    try E2EProbeUtil.expect(st.queryHandle?.total == 8, "restore previous combination")
    st.navForward()
    try E2EProbeUtil.expect(st.queryHandle?.total == 16, "return to union")
    st.filters.peopleQuery?.match = .except
    st.runQueryAndLayout()
    try E2EProbeUtil.expect(st.queryHandle?.total == 8, "exclude")
    st.filters.peopleQuery?.count = .single
    st.runQueryAndLayout()
    try E2EProbeUtil.expect(st.queryHandle?.total == 0, "head count")
    st.filters.peopleQuery = PeopleQuery(model: "other", ids: ["p1"])
    st.runQueryAndLayout()
    try E2EProbeUtil.expect(st.queryHandle?.total == 0, "different model must not broaden search")
    st.resetActiveFilters()
    try E2EProbeUtil.expect(st.filters.peopleQuery == nil, "clear people filter")
    st.setScope(.people)
    try verifyTransferMatching(engine)
    let committed = await E2EProbeUtil.waitUntil(timeout: 5) { engine.recentEdits.first?.kind == .rename }
    try E2EProbeUtil.expect(committed, "missing edit history")
}

@MainActor
private func verifyTransferMatching(_ engine: FaceRecognitionEngine) throws {
    var target = try E2EProbeUtil.unwrap(engine.withFaceMetadata { $0 }, "missing face index")
    let id = target.faces[0].i
    target.items = [id: FaceItemRecord(m: 1, s: 1, r: [0])]
    target.faces = [target.faces[0]]
    target.faces[0].pinned = false
    let person = try E2EProbeUtil.unwrap(target.people.first { $0.id == target.faces[0].p }, "missing target")
    target.people = [person]
    target.people[0].name = ""
    var source = target
    source.modelId = "another model"
    source.people[0].name = "Source"
    source.faces[0].pinned = true
    let matches = FaceModelTransfer.match(old: source, current: target)
    try E2EProbeUtil.expect(matches.count == 1 && matches[0].rows == [0], "manual identity migration")
    source.items[id]?.m = 2
    try E2EProbeUtil.expect(FaceModelTransfer.match(old: source, current: target).isEmpty, "changed photo matched")
    source.items[id]?.m = 1
    source.faces.append(source.faces[0])
    source.items[id]?.r = [0, 1]
    try E2EProbeUtil.expect(FaceModelTransfer.match(old: source, current: target).isEmpty, "ambiguous face matched")
}
#endif
