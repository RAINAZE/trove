#if TROVE_VERIFY
import Foundation

@MainActor
func verifyReferenceWorkflows(_ st: AppState) async throws {
    guard let lib = st.libHandle else { throw CancellationError() }
    let ids = (0..<8).compactMap { lib.itemId(itemIdx: UInt32($0)) }.filter(st.usableAsset)
    try E2EProbeUtil.expect(ids.count >= 3, "reference fixture missing")
    var first = MoodboardNode(id: "ref-a", itemId: ids[0], x: 10, y: 28, w: 100, h: 90, zIndex: 1)
    first.annotations = [.init(x: 0.35, y: 0.25, text: "Preserve this color")]
    var second = MoodboardNode(id: "ref-b", itemId: ids[1], x: 190, y: 20, w: 80, h: 90, zIndex: 2)
    second.positionLocked = true
    let outside = MoodboardNode(id: "ref-c", itemId: ids[2], x: 570, y: 220, w: 100, h: 120, zIndex: 3)
    let board = MoodboardDoc(id: "reference-probe", name: "Reference", items: [first, second, outside])
    let section = BoardReferenceArea.setSection("Color study", wrapping: [first, second], in: board)
    let members = BoardReferenceArea.visualNodes(in: section.items, selected: [section.items[0].id], section: "selection")
    try E2EProbeUtil.expect(members == [first, second], "frame must select only its visual contents")
    let preview = BoardArrangement.grid.preview(board.items)
    try E2EProbeUtil.expect(preview[1] == second && preview[2] != outside && board.items.last == outside, "preview moved locked source or changed original")
    let uids = [ids[0], ids[2]].map { TroveLibraryHandle.itemUid(forId: $0) }
    let cluster = TroveVecCluster(uids: uids, centroidUid: uids[0], avgScore: 0.92)
    let semantic = BoardSemanticPreview.arrange(board.items, clusters: [cluster])
    try E2EProbeUtil.expect(semantic?.nodes[1] == second && semantic?.groups == [[first.id, outside.id]], "semantic preview changed locked reference")
    try E2EProbeUtil.expect(BoardSemanticPreview.arrange(board.items, clusters: []) == nil, "missing vectors must not invent a layout")
    let grouped = semantic!.applying(to: section, creatingFrames: true)
    let frames = BoardSections.ordered(grouped.items)
    let reordered = BoardSections.moved(frames[0], by: 1, in: grouped)
    try E2EProbeUtil.expect(BoardSections.ordered(reordered.items).first?.id == frames[1].id, "section order")
    var annotated = BoardReferenceArea.addingColors(["#DDF0F0", "#886633"], title: "Local colors", position: .zero, to: section)
    annotated.items[0].collapsed = true
    annotated.items[0].sectionOrder = 4
    let folded = BoardSections.projected(annotated.items)
    try E2EProbeUtil.expect(!folded.contains { $0.id == first.id } && folded.contains(outside), "folded section scope")
    try E2EProbeUtil.expect(st.extendedMeta.upsertMoodboard(annotated), "could not commit reference board")
    struct Boards: Decodable { let moodboards: [MoodboardDoc] }
    let saved = lib.workflowGetCodable(section: "moodboards", as: Boards.self)?.moodboards.first { $0.id == annotated.id }
    try E2EProbeUtil.expect(saved?.items == annotated.items, "SQLite lost layout, section, pin or palette")
    let palette = try await st.boardColors(ids: [ids[0], ids[1]])
    try E2EProbeUtil.expect(Set(palette.primary.keys).isSubset(of: Set(ids.prefix(2))), "palette escaped selection")
    let rows = ids.prefix(2).compactMap { DuplicateItemEntry(dict: ["id": $0]) }
    let group = DuplicateGroupInfo(id: "ref-group", key: "g", mode: "exact", distance: 0, size: 0,
        wastedBytes: 0, recommendedKeepId: ids[0], items: rows)
    let advice = try await st.readDuplicateAdvice([group], mode: .exact, revision: lib.rev)[group.id]
    try E2EProbeUtil.expect(advice?.canMerge == false && advice?.protected[ids[0]] != nil, "board reference could be merged")
    try E2EProbeUtil.expect(advice?.keep.count == DuplicateKeepPolicy.allCases.count, "missing duplicate policy")
    _ = try await st.readDuplicateAdvice([], mode: .companions, revision: lib.rev)
    try E2EProbeUtil.expect(st.extendedMeta.deleteMoodboard(id: annotated.id), "reference board cleanup failed")
    let before = [ids[1], ids[2], ids[0]]
    guard let list = st.workbench.addList(name: "Rebind", ids: before),
          let change = st.duplicateRebindPlan(group, keep: ids[0]) else {
        throw ProbeFailure("No duplicate reference preview")
    }
    try await st.commitDuplicateRebind(change, restore: false, revision: lib.rev)
    let rebound = st.workbench.lists.first { $0.id == list.id }
    try E2EProbeUtil.expect(rebound?.assets.ids == [ids[0], ids[2]], "Rebind did not coalesce copies in order")
    let history = try await st.rebindHistory()
    guard let record = history.first(where: { $0.id == change.id }) else { throw ProbeFailure("Rebind receipt missing") }
    try await st.commitDuplicateRebind(record, restore: true, revision: lib.rev)
    let restored = st.workbench.lists.first { $0.id == list.id }
    try E2EProbeUtil.expect(restored?.assets.ids == before, "Restore lost original list order")
}
#endif
