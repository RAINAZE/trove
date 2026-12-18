import Foundation

/// Run on a newly created VisualMatrixFixture. Never touches the active library.
@MainActor
func verifyReviewSession(_ st: AppState) async throws {
    let lib = try E2EProbeUtil.unwrap(st.libHandle, "review fixture must be open")
    let qh = try E2EProbeUtil.unwrap(st.queryHandle, "review fixture must be queried")
    let images = (0..<qh.total).compactMap { qh.itemIdx(at: $0) }.filter {
        lib.itemBrief(itemIdx: $0)?.ext.lowercased() == "png"
    }
    try E2EProbeUtil.expect(images.count >= 16, "need sixteen raster candidates")
    let indices = Array(images.prefix(16))
    let ids = indices.compactMap { lib.itemId(itemIdx: $0) }
    st.shelfItemIds = [ids[0]]
    st.setSelection([indices[0]], primary: indices[0])
    try E2EProbeUtil.expect(st.selectionOnShelf, "shelf action should remove current member")
    st.setSelection([indices[1]], primary: indices[1])
    try E2EProbeUtil.expect(!st.selectionOnShelf, "shelf action did not follow arrow selection")
    st.shelfItemIds = []
    st.setSelection(Set(indices), primary: indices[0])
    st.openSurvey()
    try E2EProbeUtil.expect(st.review.ids == ids && st.review.pageCount == 2, "complete ordered queue")
    var visited = st.surveyItemIndices ?? []
    st.changeReviewPage(1)
    visited += st.surveyItemIndices ?? []
    try E2EProbeUtil.expect(visited == indices, "all sixteen appear once across survey pages")
    st.openReviewLightbox(indices[12])
    st.stepLightbox(1)
    st.closeLightbox()
    try E2EProbeUtil.expect(st.review.page == 1 && st.review.session?.focusID == ids[13], "restore survey cursor")
    st.switchReviewStage(.compare)
    st.jumpInReview(to: 0)
    var compared: [UInt32] = []
    for page in 0..<st.review.pageCount {
        if page > 0 { st.changeReviewPage(1) }
        compared += st.compareItemIndices ?? []
    }
    try E2EProbeUtil.expect(compared == indices, "no comparison page truncation or duplicates")
    st.review.setReference(ids[0], meta: st.extendedMeta)
    st.jumpInReview(to: 0)
    st.changeReviewPage(1)
    let panes = st.compareItemIndices ?? []
    try E2EProbeUtil.expect(panes == [indices[0], indices[4], indices[5], indices[6]], "fixed reference")
    let persist = st.searchDSL.shouldPersistPreferences
    let advance = st.searchDSL.cullAdvance
    st.searchDSL.shouldPersistPreferences = { false }
    st.searchDSL.cullAdvance = .rating
    let rated = st.rateReviewItem(ids[4], stars: 5)
    let cleared = st.rateReviewItem(ids[4], stars: 0)
    let reference = st.rateReviewItem(ids[0], stars: 4)
    st.searchDSL.cullAdvance = .flag
    let flagOnly = st.rateReviewItem(ids[5], stars: 3)
    st.searchDSL.cullAdvance = advance
    st.searchDSL.shouldPersistPreferences = persist
    try E2EProbeUtil.expect(rated && !cleared && !reference && !flagOnly, "advance only on a candidate's positive rating in rating mode")
    let written = await E2EProbeUtil.waitUntil(timeout: 4) {
        E2EProbeUtil.itemBrief(id: ids[5], in: st)?.star == 3
    }
    let clearedItem = try E2EProbeUtil.unwrap(E2EProbeUtil.itemBrief(id: ids[4], in: st), "cleared candidate missing")
    let referenceItem = try E2EProbeUtil.unwrap(E2EProbeUtil.itemBrief(id: ids[0], in: st), "reference missing")
    try E2EProbeUtil.expect(written && (clearedItem.star ?? 0) == 0 && referenceItem.star == 4,
                            "successive ratings persist in order")
    st.dismissReviewStage(.compare)
    st.dismissReviewStage(.survey)
    let subset = [indices[4], indices[9], indices[14]]
    let subsetIDs = [ids[4], ids[9], ids[14]]
    st.setSelection(Set(subset), primary: subset[0])
    st.openLightbox(itemIdx: subset[0])
    st.stepLightbox(1)
    try E2EProbeUtil.expect(st.lightboxItemIdx == subset[1], "wall selection lightbox ignores intervening assets")
    st.closeLightbox()
    st.openSurvey(itemIds: subsetIDs)
    st.openReviewLightbox(subset[0])
    st.stepLightbox(1)
    try E2EProbeUtil.expect(st.lightboxItemIdx == subset[1] && st.reviewLightboxCounts().total == 3,
                            "survey lightbox uses noncontiguous candidates")
    st.closeLightbox()
    st.dismissReviewStage(.survey)
    let libraryID = st.workbench.libraryID
    try E2EProbeUtil.expect(!libraryID.isEmpty, "stable workspace key")
    st.review.bind(libraryID: "")
    try E2EProbeUtil.expect(st.review.session == nil, "closed library detached from review state")
    st.review.bind(libraryID: libraryID, storage: st.workRecordDB)
    st.workbench.flush()
    st.review.install(try st.workRecordDB?.all(ReviewSession.self, kind: "review") ?? [], meta: st.extendedMeta)
    st.resumeReview()
    try E2EProbeUtil.expect(st.surveyItemIndices == subset && st.review.session?.focusID == subsetIDs[1],
                            "review resumes with stable IDs and focused candidate")
    st.setTriage(.pick, forItemIds: [subsetIDs[0]])
    st.setTriage(.reject, forItemIds: [subsetIDs[1]])
    let before = subsetIDs.map { st.review.flag($0) }
    let originalCursor = try E2EProbeUtil.unwrap(lib.historyState()?.cursor, "history before winner")
    try E2EProbeUtil.expect(st.pickReviewWinner(subset[1], among: subset), "atomic winner write")
    try E2EProbeUtil.expect(subsetIDs.map { st.review.flag($0) } == [.reject, .pick, .reject],
                            "winner and visible losers written together")
    try E2EProbeUtil.expect(st.review.counts.picks == 1 && st.review.counts.rejects == 2, "exclude unrelated pick")
    let undone = await st.undoLastAsync()
    try E2EProbeUtil.expect(undone && lib.historyState()?.cursor == originalCursor &&
                            subsetIDs.map { st.review.flag($0) } == before,
                            "one undo restores every mixed flag")
    st.changeReviewRound(forward: true)
    try E2EProbeUtil.expect(st.review.ids == [subsetIDs[0], subsetIDs[2]], "second round excludes rejects")
    st.changeReviewRound(forward: true)
    try E2EProbeUtil.expect(st.review.ids == [subsetIDs[0]], "final round contains picks only")
    st.saveReviewPicks()
    try E2EProbeUtil.expect(st.workbench.lists.first?.assets.ids == [subsetIDs[0]], "save ordered picks")
    st.dismissReviewStage(.survey)
}
