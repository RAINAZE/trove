import Foundation

@MainActor
func verifyNavigationAndReplay(_ st: AppState) async throws {
    let lib = try E2EProbeUtil.unwrap(st.libHandle, "navigation library")
    let q = try E2EProbeUtil.unwrap(st.queryHandle, "navigation results")
    let all = try E2EProbeUtil.unwrap(OrderedItemIDs(st, library: lib).read(q), "navigation IDs")
    let first = try E2EProbeUtil.unwrap(q.itemIdx(at: 1), "navigation asset")
    let second = try E2EProbeUtil.unwrap(q.itemIdx(at: 2), "second asset")
    try E2EProbeUtil.expect(st.navigation.current?.query.scope == .all, "no initial history before typing")
    st.setSelection([first, second], primary: first)
    st.setScope(.people)
    let home = try E2EProbeUtil.unwrap(st.backHistoryEntries().first?.index, "history missing its first entry")
    st.setScope(.all)
    st.setSelection([second], primary: second)
    st.navJump(to: home)
    try E2EProbeUtil.expect(st.selectedItemIndices == [first, second] && st.primarySelectedIndex == first,
                            "jump lost range or primary")
    let last = try E2EProbeUtil.unwrap(st.forwardHistoryEntries().last?.index, "forward list")
    st.navJump(to: last)
    try E2EProbeUtil.expect(st.selectedItemIndices == [second], "history menu did not capture outgoing selection")
    st.navBack()
    try E2EProbeUtil.expect(st.scope == .people && st.selectedItemIndices.isEmpty, "people inherited asset selection")
    st.navBack()
    try E2EProbeUtil.expect(st.primarySelectedIndex == first, "back did not restore selection")
    st.searchText = "studio"
    st.filters.excludedTags = ["hero"]
    st.runQueryAndLayout()
    st.recordNavigationStateSnapshot()
    let filtered = st.matchedTotal
    try E2EProbeUtil.expect(!st.canGoForward, "new search retained prior forward branch")
    st.recoverEmptySearch(.exclusions)
    try E2EProbeUtil.expect(st.searchText == "studio" && !st.filters.hasAnyExclusion && st.matchedTotal > filtered,
                            "exclusion recovery discarded keywords or failed to refresh")
    st.navBack()
    try E2EProbeUtil.expect(st.matchedTotal == filtered && st.filters.excludedTags == ["hero"], "lost search on Back")
    let saved = SavedQuerySnapshot(st, name: "Studio", original: all)
    st.workbench.saveQuery(saved)
    st.recoverEmptySearch(.all)
    let full = SavedQuerySnapshot(st, name: "Full", original: [])
    st.workbench.saveQuery(full)
    st.replaySavedQuery(saved)
    st.replaySavedQuery(full)
    let completed = await E2EProbeUtil.waitUntil(timeout: 4.0) {
        st.workbench.lastComparison?.queryID == full.id
    }
    try E2EProbeUtil.expect(completed && st.workbench.lastComparison?.added == all,
                            "query completion lost or published stale IDs")
    st.replaySavedQuery(saved)
    st.setScope(.people)
    try E2EProbeUtil.expect(st.queryLifecycle.comparison == nil && st.workbench.lastComparison == nil,
                            "pending comparison outlived results")
    st.setScope(.all)
    st.runQueryAndLayoutAsync { state in state.searchText = "obsolete" }
    st.runQueryAndLayout()
    await E2EProbeUtil.pumpMainRunLoop(seconds: 0.05)
    try E2EProbeUtil.expect(st.searchText == "studio" && st.queryLifecycle.layout == nil, "superseded layout published")
    let previous = try E2EProbeUtil.unwrap(VisibleQuery(st), "current query unavailable")
    st.handlePrivacyVaultStateChanged()
    try E2EProbeUtil.expect(!previous.isCurrent(in: st), "visibility change left old result active")

    st.navigation = NavigationHistory()
    let current = st.currentNavigationEntry()
    var missing = current.query
    missing.scope = .folder("removed-folder")
    var overview = current.query
    overview.scope = .people
    st.navigation.push(.init(query: overview))
    st.navigation.push(.init(query: missing))
    st.navigation.push(current)
    st.navBack()
    try E2EProbeUtil.expect(st.scope == .people && !st.canGoBack && st.canGoForward, "removed folder blocked Back")
    st.navForward()
    try E2EProbeUtil.expect(st.scope == .all && !st.canGoForward, "history cursor shifted during pruning")

    st.semanticNegativeQuery = "clouds"
    st.isSemanticExcluding = true
    st.semanticExcludedIds = ["outdated"]
    st.setScope(.unfiled)
    let resumed = await E2EProbeUtil.waitUntil(timeout: 4.0) {
        !st.isSemanticExcluding && st.queryLifecycle.layout == nil
    }
    try E2EProbeUtil.expect(resumed && st.hasActiveSemanticExclusion && !st.semanticExcludedIds.contains("outdated")
                             && (st.semanticExclusionStatusMessage != nil || !st.searchDSL.semanticExclusionCacheKey.isEmpty),
                             "scope change cancelled exclusion without reapplying it")
    try await verifyComparisonAcrossWindows(st, full, ids: all)
    try verifySavedReferenceGuards(st, library: lib)
}

@MainActor
private func verifyComparisonAcrossWindows(_ st: AppState, _ full: SavedQuerySnapshot, ids: [String]) async throws {
    let db = try E2EProbeUtil.unwrap(st.workbench.db, "missing query store")
    let other = WorkspaceTaskStore()
    other.bind(libraryID: db.libraryID, storage: db)
    defer { other.bind(libraryID: "") }
    st.replaySavedQuery(full)
    let ready = await E2EProbeUtil.waitUntil(timeout: 5) {
        other.queries.contains(full) && st.workbench.lastComparison?.queryID == full.id
    }
    try E2EProbeUtil.expect(ready, "concurrent window did not load the saved query")
    var updated = full
    updated.original = [ids[0]]
    other.replaceQuery(updated)
    let changed = await E2EProbeUtil.waitUntil(timeout: 5) { st.workbench.queries.contains(updated) }
    try E2EProbeUtil.expect(changed && st.workbench.lastComparison == nil, "old delta survived another window's confirmation")

    st.replaySavedQuery(updated)
    let compared = await E2EProbeUtil.waitUntil(timeout: 5) { st.workbench.lastComparison?.queryID == full.id }
    try E2EProbeUtil.expect(compared, "could not replay the new baseline")
    var latest = full
    latest.original = [ids[1]]
    // Queue both writes in a single MainActor turn before either notification arrives.
    other.replaceQuery(latest)
    st.confirmQueryBaseline(updated)
    st.workbench.flush()
    let saved = try db.page(SavedQuerySnapshot.self, kind: "query", id: full.id)
    let reloaded = await E2EProbeUtil.waitUntil(timeout: 5) { st.workbench.queries.contains(latest) }
    try E2EProbeUtil.expect(saved == [latest] && reloaded, "stale confirmation overwrote another window's baseline")
}

@MainActor
private func verifySavedReferenceGuards(_ st: AppState, library: TroveLibraryHandle) throws {
    let index = try E2EProbeUtil.unwrap((0..<library.itemCount).map(UInt32.init).first {
        guard let brief = library.itemBrief(itemIdx: $0) else { return false }
        return brief.isDeleted != true && !brief.folders.isEmpty && st.isAIIndexingAllowed(itemIdx: $0)
    }, "missing reference fixture")
    let item = try E2EProbeUtil.unwrap(library.itemBrief(itemIdx: index), "missing reference item")
    let model = st.aiModels.activeSemanticPackId
    let ready = st.aiModels.readyPackIds
    let blocked = st.summary.restrictedAIFolderIds
    let engine = st.semanticEngine
    defer {
        st.aiModels.readyPackIds = ready
        st.summary.restrictedAIFolderIds = blocked
        engine.indexedCount = 0
        engine.storeLock.withLock {
            engine.itemEntries = [:]
            engine.rowIds = []
            engine.embMatrix = []
        }
    }
    st.aiModels.readyPackIds.remove(model)
    st.searchText = "studio"
    st.searchMode = .semantic
    st.semanticReferenceItemIdx = index
    let reference = SavedQuerySnapshot(st, name: "Reference and text", original: [item.id])
    st.semanticReferenceItemIdx = nil
    let semantic = SavedQuerySnapshot(st, name: "Semantic")
    st.searchText = "tag:hero"
    let structured = SavedQuerySnapshot(st, name: "Filter only")
    st.searchMode = .keyword
    st.searchText = "safe"
    st.semanticNegativeQuery = "ocean"
    let exclusion = SavedQuerySnapshot(st, name: "Exclude")
    st.semanticNegativeQuery = ""
    let wall = st.queryHandle
    for value in [reference, semantic, exclusion] {
        try E2EProbeUtil.expect(!st.queryAvailable(value) && !value.apply(to: st, reportUnavailable: false)
            && st.queryHandle === wall && st.searchText == "safe", "missing model broadened saved query")
    }
    try E2EProbeUtil.expect(st.queryAvailable(structured), "filter-only query should not require an AI model")
    st.workbench.saveQuery(reference)
    let project = StudioProject(libraryID: st.workbench.libraryID, name: "Offline", queries: [reference.id])
    let package = try st.packageProject(project)
    let preview = try st.previewProject(package)
    try E2EProbeUtil.expect(package.queries == [reference] && preview.invalid == 1, "offline export lost a valid definition")
    st.aiModels.readyPackIds.insert(model)
    try E2EProbeUtil.expect(!st.queryAvailable(reference) && !st.queryAvailable(semantic), "missing index broadened saved query")
    engine.indexedCount = 1
    try E2EProbeUtil.expect(!reference.apply(to: st, reportUnavailable: false), "reference fell back to text search")
    let stamp = library.itemMediaInfo(itemIdx: index)?.mtimeNs ?? item.mtime ?? 0
    engine.storeLock.withLock {
        engine.itemEntries = [item.id: SemanticIndexEntry(size: item.size ?? 0, mtime: stamp, row: 0)]
        engine.rowIds = [item.id]
        engine.embMatrix = Array(repeating: 1, count: engine.embDim)
    }
    try E2EProbeUtil.expect(st.queryAvailable(reference), "current reference was rejected")
    st.summary.restrictedAIFolderIds.formUnion(item.folders)
    let restricted = try st.packageProject(project)
    try E2EProbeUtil.expect(!st.queryAvailable(reference) && restricted.queries.isEmpty &&
        !reference.apply(to: st, reportUnavailable: false), "a blocked reference was replayed or exported")
}
