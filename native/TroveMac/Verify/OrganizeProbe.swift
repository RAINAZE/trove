import Foundation

@MainActor
func verifyOrganize(_ st: AppState) async throws {
    let tags = [SidebarTag(name: "Tree", count: 99), SidebarTag(name: "Green", count: 32),
                SidebarTag(name: "Red", count: 3), SidebarTag(name: "REtro", count: 3),
                SidebarTag(name: "Real", count: 12), SidebarTag(name: "Read", count: 100)]
    let bar = TagAutocompleteSuggestionBar(query: "blue， Re", allTags: tags,
                                            excludedTags: ["READ"], maxSuggestions: 4) { _ in }
    try E2EProbeUtil.expect(bar.suggestions.map(\.name) == ["Real", "Red", "REtro", "Tree"],
                            "prefix, frequency, stable ties, and case-insensitive exclusion")
    let fresh = TagAutocompleteSuggestionBar(query: "blue,", allTags: tags, maxSuggestions: 2) { _ in }
    try E2EProbeUtil.expect(fresh.suggestions.map(\.name) == ["Read", "Tree"], "new tag after a comma")
    let ranges = VLMCopilotEngine.renameBatchRanges(count: 80)
    try E2EProbeUtil.expect(ranges.map(\.count) == [32, 32, 16] && ranges.flatMap { $0 } == Array(0..<80),
                            "semantic rename must not silently truncate an 80-item selection")
    try E2EProbeUtil.expect(VLMCopilotEngine.renameBatchRanges(count: 80, startingAt: 32) == [32..<64, 64..<80],
                            "resume semantic rename from completed batches")
    let proposal = try E2EProbeUtil.unwrap(AgentProposalRecord.parse([
        "id": "fixture", "ops": [
            ["opId": "a", "assetIds": ["image-1", "image-2"]],
            ["opId": "b", "assetIds": ["image-2", "image-3"]]
        ]
    ]), "approval fixture")
    try E2EProbeUtil.expect(proposal.affectedIDs(for: ["a", "b"]).count == 3 &&
                           proposal.affectedIDs(for: ["a"]) == Set(["image-1", "image-2"]) &&
                           proposal.affectedIDs(for: []).isEmpty, "affected approval count must deduplicate assets")
    let lib = try E2EProbeUtil.unwrap(st.libHandle, "organize fixture unavailable")
    let query = try E2EProbeUtil.unwrap(st.queryHandle, "organize query missing")
    let indices = (0..<query.total).compactMap { query.itemIdx(at: $0) }.filter {
        lib.itemBrief(itemIdx: $0)?.ext.lowercased() == "png"
    }
    try E2EProbeUtil.expect(indices.count >= 16, "organize needs a fresh fixture")
    let selection = Set(indices.prefix(16))
    let ids = indices.prefix(16).compactMap { lib.itemId(itemIdx: $0) }
    st.setSelection([indices[12], indices[1], indices[7]], primary: indices[12])
    try E2EProbeUtil.expect(st.selectedItemIds() == [ids[1], ids[7], ids[12]], "sparse selection follows query order")
    st.setSelection(selection, primary: indices[0])
    try E2EProbeUtil.expect(st.selectedItemIds(limit: 3) == Array(ids.prefix(3)) && st.selectedItemIds() == ids,
                            "rename preview must preserve the prefix of the full selection")
    let preview = await st.previewBatchRename(ids: ids, request: BatchRenameRequest(prefix: "review-", findText: "a", replaceText: "b"),
                                             maxPreviewCount: 3)
    try E2EProbeUtil.expect(preview.map(\.id) == Array(ids.prefix(3)), "replacement preview must preserve target order")
    do {
        let oldFilter = st.cloudFilterMode
        let oldResidency = st.cloudItemResidencyById
        let oldWhitelist = st.activeWhitelistIds
        defer {
            st.cloudFilterMode = oldFilter
            st.cloudItemResidencyById = oldResidency
            st.activeWhitelistIds = oldWhitelist
        }
        st.cloudFilterMode = .localOnly
        st.cloudItemResidencyById = [ids[0]: .cloudOnly(bytes: 1), ids[1]: .downloadedSynced, ids[2]: .downloading(progress: 0.5)]
        st.activeWhitelistIds = [ids[3], ids[2], ids[1], ids[0]]
        let prepared = st.prepareScopeQuery(baseQ: "", lib: lib, applyActiveWhitelist: true)
        let local = try E2EProbeUtil.unwrap(lib.runQueryV2(q: prepared.fullQ, sort: "relevance_desc",
                                                           idWhitelist: prepared.orderedWhitelist, idBlacklist: prepared.excludedIds),
                                            "local-only query missing")
        try E2EProbeUtil.expect(OrderedItemIDs(st, library: lib).read(local) == [ids[3], ids[1]],
                                "cloud filter must preserve the ranking of local matches")
    }
    let base = try await SelectionSummary.read(lib: lib, selection: selection, hidden: [],
                                               triage: st.extendedMeta.allTriageFlagsRaw, residency: [:], folderNames: [:])
    try E2EProbeUtil.expect(base.count == 16 && base.stars.flatMap { $0 }.count == 16, "complete batch statistics")
    let tag = "verify-\(UUID().uuidString)"
    let testRule = AutoTriageRule(id: "organize-preview", name: "Preview", extMatch: "png", addTags: [tag])
    let original = try await st.previewRules([testRule], itemIDs: ids)
    try E2EProbeUtil.expect(original[0].safeIDs == Set(ids), "safe tag preview includes all eligible items")
    let write = await st.commitRule(original[0], selected: [ids[0]])
    try E2EProbeUtil.expect(write.succeeded && write.matched == 1, "only included item is written")
    let stale = await st.commitRule(original[0], selected: [ids[1]])
    try E2EProbeUtil.expect(!stale.succeeded, "stale approval must not write")
    let after = try await SelectionSummary.read(lib: lib, selection: selection, hidden: [],
                                                triage: [:], residency: [:], folderNames: [:], previous: base)
    let members = try E2EProbeUtil.unwrap(after.rows[.tag(tag.lowercased())], "new membership missing")
    try E2EProbeUtil.expect(members.members == [indices[0]] && after.order.starts(with: base.order), "stable rows and exact membership")
    let remaining = try await st.previewRules([testRule], itemIDs: ids)
    let missing = Set(after.itemIDs(after.selection.subtracting(members.members)))
    try E2EProbeUtil.expect(remaining[0].safeIDs == missing && missing.count == 15, "unchanged items are excluded")
    let primary = ids[0]
    let wasPicked = await st.updateItemsAsync(ids: [primary], spec: ["star": 5], triage: .pick)
    try E2EProbeUtil.expect(wasPicked, "could not stage human decision")
    let auto = AutoTriageRule(id: "organize-auto", name: "Verify safety", extMatch: "png", minStar: 4,
                              addTags: ["review-required"], setTriage: .reject, autoOnIngest: true)
    await st.applyAutomaticRules([auto], itemIDs: [primary])
    let pending = try E2EProbeUtil.unwrap(st.workbench.receipts.first { $0.kind == .rule && $0.title == auto.name }, "missing review receipt")
    try E2EProbeUtil.expect(pending.entries.first?.status == .needsReview, "overwrite requires review")
    let current = try E2EProbeUtil.unwrap(lib.itemBrief(itemIdx: indices[0]), "missing primary")
    try E2EProbeUtil.expect(!current.tags.contains("review-required") && st.extendedMeta.triageFlag(for: primary) == .pick,
                            "automatic linked actions must stay unapplied together")
    let retry = try await st.previewRules([auto], itemIDs: [primary], receipt: pending)
    let approval = await st.commitRule(retry[0], selected: [primary])
    try E2EProbeUtil.expect(approval.succeeded && st.extendedMeta.triageFlag(for: primary) == .reject,
                            "human approval commits the pending change")
    let resolved = st.workbench.receipts.first { $0.id == pending.id }
    try E2EProbeUtil.expect(resolved?.entries.first?.status == .success, "review updates existing receipt")
}
