#if TROVE_VERIFY
import AppKit
import SwiftUI

@MainActor
func seedPeopleProbe(_ state: AppState, root: URL) throws {
    // Use synthetic artwork and a temporary cache. No model download, Photos access or live index.
    let engine = state.faceEngine
    engine.loadForLibrary(nil)
    let assets = (0..<16).compactMap { state.libHandle?.itemId(itemIdx: UInt32($0)) }
    try E2EProbeUtil.expect(assets.count >= 8, "missing fixture assets")
    let crops = root.appendingPathComponent("crops")
    let faceCrops = root.appendingPathComponent("face_crops")
    for dir in [crops, faceCrops] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    var rows: [FaceRecord] = []
    var people: [FacePersonRecord] = []
    var items: [String: FaceItemRecord] = [:]
    var assign: [String: [String]] = [:]
    for i in 0..<1024 {
        let id = "p\(i + 1)"
        let count = i == 0 ? 520 : (i < 40 ? 8 : 1)
        let name = i < 12 ? (i == 1 ? "Long Sample Name • 02" : "Studio \(i + 1)") : ""
        let first = rows.count
        people.append(FacePersonRecord(id: id, name: name, seq: i + 1, n: count, row: 0, cover: first,
                                      favorite: false, hidden: i == 1023))
        for j in 0..<count {
            let asset = assets[(i + j) % assets.count]
            let row = rows.count
            items[asset, default: FaceItemRecord(m: 1, s: 1, r: [])].r.append(row)
            if j < assets.count { assign[asset, default: []].append(id) }
            rows.append(FaceRecord(i: asset, b: [0, 0, 64, 64], bn: [0, 0, 1, 1], q: 1 - Float(j) / 800,
                                   w: 64, p: id, pinned: j == 2, cover: j == 0, fid: "sample-\(row)"))
            if i < 40 && j < 80 {
                let url = faceCrops.appendingPathComponent("\(row).jpg")
                try E2EProbeUtil.expect(writeStructuredSyntheticPNG(to: url, width: 112, height: 112, seed: row), "sample crop")
                if j == 0 { try FileManager.default.copyItem(at: url, to: crops.appendingPathComponent("\(id).jpg")) }
            }
        }
    }
    for i in people.indices { people[i].row = rows.count + i }
    let meta = FaceIndexMeta(cropVersion: FaceDetectionAligner.portraitCropVersion,
                             library: state.libraryPath, modelId: state.aiModels.activeFacePackId, dim: 4,
                             clusterThreshold: 0.48, minQuality: 0.28, minWidth: 32,
                             items: items, faces: rows, people: people, assign: assign, updatedAt: 1)
    engine.replaceInMemoryState(dir: root, libraryPath: state.libraryPath, meta: meta, matrix: [])
    engine.toggleFavorite(pid: "p1", appState: state)
    state.setScope(.people)
}

@MainActor
func verifyPeopleWorkspace(_ st: AppState) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("TrovePeopleProbe-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    func phase(_ scanning: Bool, _ download: Bool, _ ready: Bool, _ mismatch: Bool, _ index: Bool) -> PeopleRecognitionStatus {
        PeopleRecognitionStatus(scanning: scanning, downloading: download, ready: ready, mismatch: mismatch, hasIndex: index)
    }
    try E2EProbeUtil.expect(phase(false, false, false, false, false) == .install &&
                          phase(false, false, false, true, true) == .installReplacement &&
                          phase(false, true, false, true, true) == .download &&
                          phase(false, false, true, false, false) == .start &&
                          phase(false, false, true, false, true) == .update &&
                          phase(false, false, true, true, true) == .rescan &&
                          phase(true, false, true, true, true) == .scanning, "recognition controls")
    try seedPeopleProbe(st, root: root)
    let engine = st.faceEngine
    let store = st.peopleWorkspace
    let catalog = st.visiblePeopleCatalog
    try E2EProbeUtil.expect(catalog.count(.all) == 1023 && catalog.count(.hidden) == 1, "overview visibility")
    try E2EProbeUtil.expect(st.peopleResults.order.count == 40, "collapsed singletons in select all")
    st.peopleBrowseState.expandSingletons = true
    let results = st.peopleResults
    store.setOrder(results.order, sections: results.sections.map { $0.people.count }, isFaces: false)
    st.selectAllPeopleCards()
    try E2EProbeUtil.expect(store.portraits.ids.count == 1023 && st.selectedItemIndices.isEmpty, "selection domain")
    store.portraits.select("p1", order: results.order)
    store.portraits.select("p3", order: results.order, shift: true)
    try E2EProbeUtil.expect(store.portraits.ids == ["p1","p2","p3"], "shift across sections")
    store.portraits.select("p2", order: results.order, command: true)
    try E2EProbeUtil.expect(store.portraits.ids == ["p1","p3"], "command toggle")
    _ = st.handlePeopleKey(53, shift: false)
    try E2EProbeUtil.expect(store.portraits.ids.isEmpty, "escape")
    _ = st.handlePeopleKey(124, shift: false)
    _ = st.handlePeopleKey(49, shift: false)
    try E2EProbeUtil.expect(store.previewID == "p1", "space preview")
    store.previewID = nil
    _ = st.handlePeopleKey(36, shift: false)
    try E2EProbeUtil.expect(store.renameID == "p1", "return to rename")
    store.renameID = nil
    st.peopleBrowseState.activeTab = .hidden
    try E2EProbeUtil.expect(st.peopleResults.order == ["p1024"], "hidden filter")
    st.peopleBrowseState.activeTab = .all
    st.peopleBrowseState.filterText = "Studio 1"
    try E2EProbeUtil.expect(st.peopleResults.order.count == 4, "filter by name")
    let matches = st.peopleResults.order
    store.portraits.select("p2", order: results.order)
    try E2EProbeUtil.expect(st.submitPeopleSearch() && store.portraits.primary == matches.first
                          && store.revealID == matches.first && store.renameID == nil, "submit reveals first visible portrait")
    store.portraits.select(matches[2], order: matches)
    try E2EProbeUtil.expect(st.submitPeopleSearch() && store.revealID == matches[2], "submit retains visible portrait")
    st.peopleBrowseState.filterText = "no such person"
    try E2EProbeUtil.expect(!st.submitPeopleSearch() && st.selectedItemIndices.isEmpty, "empty result stays in people search")
    st.peopleBrowseState.filterText = "Studio 1"
    let pair = FaceMergeSuggestion(pidA: "p1", pidB: "p2", similarity: 0.5)
    let hidden = FaceMergeSuggestion(pidA: "p1", pidB: "p1024", similarity: 0.5)
    engine.mergeSuggestions = [pair, hidden]
    try E2EProbeUtil.expect(catalog.suggestions(engine.mergeSuggestions) == [pair], "hidden suggestion")
    engine.dismissMergeSuggestion(pidA: "p2", pidB: "p1", appState: st)
    try E2EProbeUtil.expect(catalog.suggestions(engine.mergeSuggestions).isEmpty, "dismiss review")
    let person = try E2EProbeUtil.unwrap(catalog.byID["p1"], "primary person")
    st.setScope(.person(person.displayLabel))
    let asset = try E2EProbeUtil.unwrap(st.queryHandle?.itemIdx(at: 0), "person assets")
    st.setSelection([asset], primary: asset)
    st.enterFaceGrid(person)
    try E2EProbeUtil.expect(st.selectedItemIndices.isEmpty, "background asset selection")
    let faces = st.personFaces
    try E2EProbeUtil.expect(faces.count == 520, "face count")
    let samples = PeopleReviewView.distinctSamples([faces[0], faces[0]] + faces)
    try E2EProbeUtil.expect(samples.count == 6 && Set(samples.map(\.itemId)).count == 6, "review sample diversity")
    try E2EProbeUtil.expect(PeopleReviewView.distinctSamples([faces[0], faces[0]]).count == 1, "same source")
    let ids = faces.map(\.stableID)
    store.setOrder(ids, sections: [ids.count], isFaces: true)
    store.columns = 6
    store.faces.select(ids[0], order: ids)
    _ = st.handlePeopleKey(125, shift: true)
    try E2EProbeUtil.expect(store.faces.ids.count == 7, "shift down")
    let selected = store.faces
    st.peopleBrowseState.faceSort = .outlier
    store.setOrder(st.personFaces.map(\.stableID), sections: [ids.count], isFaces: true)
    try E2EProbeUtil.expect(store.faces == selected, "selection changed with sorting")
    st.peopleBrowseState.faceSort = .quality
    store.setOrder(ids, sections: [ids.count], isFaces: true)
    let priorAssets = st.selectedItemIndices
    st.changePeopleZoom(12)
    st.previewFace(faces[0], in: faces)
    try E2EProbeUtil.expect(st.lightboxItemIdx != nil && st.review.lightboxIDs?.count == 16, "deduplicated lightbox")
    st.stepLightbox(1)
    try E2EProbeUtil.expect(st.lightboxHighlightPersonId == person.id, "lost face highlight")
    st.closeLightbox()
    try E2EProbeUtil.expect(st.isFaceGrid && store.faces == selected && priorAssets == st.selectedItemIndices, "lightbox return")
    st.leaveFaceGrid()
    try E2EProbeUtil.expect(st.selectedItemIndices == [asset], "restore selection after faces")
    st.enterFaceGrid(person)
    try E2EProbeUtil.expect(store.faces == selected && st.peopleBrowseState.faceSize == 124 &&
                          st.peopleBrowseState.portraitSize == 112, "separate sizes and selections")
    engine.setCoverFace(pid: "p1", faceRow: 3, appState: st)
    engine.renamePerson(pid: "p1", newName: "Winter", appState: st)
    try E2EProbeUtil.expect(st.scope == .person("Winter") && st.visiblePeopleCatalog.byID["p1"]?.cover == 3, "rename and cover")
    let collision = engine.renamePerson(pid: "p2", newName: "Winter", appState: st, showCollisionToast: false)
    guard case .nameCollision = collision else { throw ProbeFailure("name collision silently merged") }
    engine.ignoreFaces(faceRows: [0], appState: st)
    try E2EProbeUtil.expect(st.personFaces.count == 519 && st.visiblePeopleCatalog.ignoredCount == 1, "ignore")
    engine.restoreIgnoredFaces(faceRows: [0], targetPid: "p1", appState: st)
    try E2EProbeUtil.expect(st.personFaces.count == 520, "restore")
    engine.splitFaces(fromPid: "p1", faceRows: [2,4], newName: "Split", appState: st)
    let split = try E2EProbeUtil.unwrap(st.visiblePeopleCatalog.person(named: "Split"), "split")
    engine.moveFaces(fromPid: split.id, faceRows: [2], toPid: "p1", appState: st)
    engine.mergePeople(sourcePids: [split.id], targetPid: "p1", appState: st)
    try E2EProbeUtil.expect(st.personFaces.count == 520 && st.visiblePeopleCatalog.byID[split.id] == nil, "move and merge")
    st.navigateToPeopleOverview()
    try E2EProbeUtil.expect(st.scope == .people && st.peopleBrowseState.filterText == "Studio 1", "overview return")
    st.peopleBrowseState.filterText = ""
    let testAsset = faces[0].itemId
    let restricted = engine.visiblePeople { $0 == testAsset }
    try E2EProbeUtil.expect(restricted.first(where: { $0.id == "p1" })?.n == 487 &&
                          restricted.allSatisfy { member in member.id != "p49" }, "exclude locked faces and people")
    let last = try E2EProbeUtil.unwrap(st.visiblePeopleCatalog.byID["p44"], "singleton")
    st.enterFaceGrid(last)
    engine.ignoreFaces(faceRows: [last.cover], appState: st)
    try E2EProbeUtil.expect(st.scope == .people && !st.isFaceGrid, "removed last face")
    let before = st.visiblePeopleCatalog.people
    let source = try E2EProbeUtil.unwrap(before.first { $0.id == "p3" }, "merge owner")
    st.enterFaceGrid(source)
    engine.mergePeople(sourcePids: [source.id], targetPid: "p2", appState: st)
    try E2EProbeUtil.expect(st.isFaceGrid && st.peopleBrowseState.facePersonID == "p2" &&
                          st.personFaces.count == 16 && store.portraits.primary == "p2", "follow merged identity")
    try await verifyPeopleCorrections(st)
}
#endif
