import Foundation

/// Local searches use the same typed filter model as the wall. A fixed list never re-runs this query.
struct SavedQuerySnapshot: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    let version: Int
    let libraryID: String
    var scope: SidebarScope
    var person: PeopleQuery?
    var filters: ActiveFilters
    let text: String
    let mode: SearchMode
    let negative: String
    let sensitivity: SemanticSensitivity
    let referenceID: String?
    let harmony: [String]
    let cloud: CloudFilterMode
    let sort: SortField
    let direction: SortDirection
    let seed: UInt64
    let videoSeed: UInt64?
    let watch: AppState.WatchSortOverride?
    let group: GroupByMode
    let lens: WorkspaceLens
    let video: VideoLensFilters?
    let font: FontLensFilters?
    var original: [String]?

    @MainActor init(_ st: AppState, name: String = "", original: [String]? = nil) {
        self.version = 1
        self.id = name.isEmpty ? "" : UUID().uuidString
        self.name = name
        self.original = original
        libraryID = st.workbench.libraryID
        scope = st.scope
        if !name.isEmpty, case .person(let label) = scope, let owner = st.visiblePeopleCatalog.person(named: label) {
            person = PeopleQuery(model: st.aiModels.activeFacePackId, ids: [owner.id])
        } else {
            person = nil
        }
        filters = st.filters
        text = st.searchText
        mode = st.searchMode
        sensitivity = st.semanticSensitivity
        negative = st.semanticNegativeQuery
        referenceID = st.semanticReferenceItemIdx.flatMap { st.libHandle?.itemId(itemIdx: $0) }
        harmony = st.searchDSL.harmonyColorHexes
        cloud = st.cloudFilterMode
        sort = st.sortField
        direction = st.sortDirection
        seed = st.randSeed
        videoSeed = st.videoShuffleSeed
        watch = st.watchSortOverride
        group = st.displayOptions.groupBy
        lens = st.lensState.activeLens
        video = st.lensState.resolvedLens == .videoWall ? st.videoLensState.filters : nil
        font = st.lensState.resolvedLens == .fontTryoutWall ? st.fontLensState.filters : nil
    }

    func anchorValue() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self))?.base64EncodedString()
    }

    /// Unlike an interactive search, a replay supplies a baseline for batch actions.
    /// Never fall back to text alone when a required reference or index has gone away.
    @MainActor
    func resolved(in st: AppState, requireIndex: Bool = true, allowNonWall: Bool = false)
        -> (scope: SidebarScope, reference: UInt32?)? {
        guard version == 1, libraryID == st.workbench.libraryID, let lib = st.libHandle,
              !st.privacyVault.isPrivacyShieldActive, allowNonWall || !scope.isNonWallScope else { return nil }
        var target = scope
        if let person {
            guard case .person = scope, person.ids.count == 1, let name = person.labels(in: st)?.first else { return nil }
            target = .person(name)
        }
        if let people = filters.peopleQuery, people.labels(in: st) == nil { return nil }
        switch target {
        case .person(let name):
            guard st.visiblePeopleCatalog.person(named: name) != nil else { return nil }
        case .folder(let id):
            guard st.flatFolders.contains(where: { $0.id == id }), !st.isFolderHiddenInLockedVault(id) else {
                return nil
            }
        case .smartFolder(let id):
            guard st.smartFolders.contains(where: { $0.id == id }) else { return nil }
        default: break
        }
        if requireIndex && usesSemanticIndex {
            let engine = st.semanticEngine
            guard st.aiModels.isSemanticReady, !engine.isModelMismatch(activePackId: st.aiModels.activeSemanticPackId),
                  engine.indexedCount > 0 || engine.indexedVideoKeyframeCount > 0 else { return nil }
        }
        guard let id = referenceID else { return (target, nil) }
        guard let index = st.itemIndex(forItemId: id), let brief = lib.itemBrief(itemIdx: index),
              brief.id == id, brief.isDeleted != true,
              AppState.isAIIndexingAllowed(brief: brief, restrictedAIFolderIds: st.restrictedAIFolderIds()) else { return nil }
        if requireIndex {
            let mtime = lib.itemMediaInfo(itemIdx: index)?.mtimeNs ?? brief.mtime ?? 0
            guard st.semanticEngine.hasUpToDateEmbedding(for: id, size: brief.size ?? 0, mtime: mtime,
                                                        packId: st.aiModels.activeSemanticPackId),
                  let vector = st.semanticEngine.embedding(for: id), !vector.isEmpty, vector.allSatisfy(\.isFinite),
                  vector.contains(where: { $0 != 0 }) else { return nil }
        }
        return (target, index)
    }

    @MainActor private var usesSemanticIndex: Bool {
        if referenceID != nil || !negative.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        guard mode == .semantic || text.trimmingCharacters(in: .whitespaces).hasPrefix("~") else { return false }
        return !AppState.splitSemanticQueryAndFilterTokens(AppState.semanticText(text)).freeText.isEmpty
    }

    @MainActor @discardableResult
    func apply(to st: AppState, anchor: NavigationHistory.Anchor? = nil,
               reportUnavailable: Bool = true, onResults: QueryCompletion? = nil) -> Bool {
        guard let (target, reference) = resolved(in: st, allowNonWall: st.isRestoringNavigationSnapshot) else {
            if reportUnavailable { st.showToast(WorkText.t("invalid"), severity: .warning) }
            return false
        }
        // A saved inbox query always evaluates the live predicate, never a transient pinned set.
        if !st.isRestoringNavigationSnapshot {
            st.navigation.capture(st.currentNavigationEntry())
            if target == .inbox { st.workbench.inboxBatch = nil }
        }
        if st.scope != target {
            st.setScope(target, pushHistory: false, runQuery: false)
        } else {
            st.cancelPendingSearch()
            if st.isFaceGrid { st.leaveFaceGrid(restoring: false) }
        }
        if st.isRestoringNavigationSnapshot { st.clearSelection() }
        st.pendingScrollAnchor = anchor.flatMap { saved in
            guard let index = st.itemIndex(forItemId: saved.id), !st.isItemHiddenInLockedVault(itemIdx: index) else { return nil }
            return (index, saved.offset)
        }
        if st.pendingScrollAnchor == nil && !target.isNonWallScope { st.wallView?.scrollToTop() }
        st.semanticScoreById.removeAll()
        st.semanticEngine.lastMatchedTimestampById.removeAll()
        st.clearSemanticExclusion(runQuery: false)
        st.activeWhitelistIds = nil
        st.activeSimilarityBanner = nil
        st.restorePreSimilaritySortIfNeeded()
        st.filters = filters
        if st.searchText != text {
            st.queryLifecycle.appliedText = text
            st.searchText = text
        }
        st.searchMode = mode
        st.semanticReferenceItemIdx = reference
        st.semanticSensitivity = sensitivity
        st.semanticNegativeQuery = negative
        st.searchDSL.harmonyColorHexes = harmony
        st.cloudFilterMode = cloud
        st.sortField = sort
        st.sortDirection = direction
        st.randSeed = seed
        st.videoShuffleSeed = videoSeed
        st.watchSortOverride = watch
        st.displayOptions.groupBy = group
        let oldLens = st.lensState.resolvedLens
        st.lensState.setLens(lens, for: target, fallbackLayoutMode: st.layoutMode,
                             persist: st.isRestoringNavigationSnapshot ? false : nil)
        st.releaseLensCachesIfExited(from: oldLens, to: st.lensState.resolvedLens)
        st.videoLensState.setFilters(video ?? VideoLensFilters(), notify: false)
        st.fontLensState.filters = font ?? FontLensFilters()
        if !target.isNonWallScope { st.runCurrentSearch(onResults: onResults) }
        st.recordNavigationStateSnapshot(captureScrollAnchor: false)
        return true
    }
}

struct QueryComparison: Sendable {
    let original: [String]
    let projected: [String]?
    let added: [String]
    let removed: [String]
    var changed: Bool { !added.isEmpty || !removed.isEmpty }

    init(original: [String], projected: [String]?) {
        self.original = original
        self.projected = projected
        guard let projected else { added = []; removed = []; return }
        let old = Set(original)
        let current = Set(projected)
        added = projected.filter { !old.contains($0) }
        removed = original.filter { !current.contains($0) }
    }
}

@MainActor
extension AppState {
    var supportsLocalQuery: Bool {
        !scope.isNonWallScope && workbench.inboxBatch == nil
            && activeSimilarityBanner == nil && (activeWhitelistIds == nil || hasPositiveSemanticQuery)
    }

    var smartFolderOmissions: [String] {
        var omitted = currentSmartFolderConditions().skipped
        if scope != .all { omitted.append(WorkText.t("scope")) }
        if cloudFilterMode != .all { omitted.append(WorkText.t("cloud")) }
        if hasActiveSemanticExclusion || isSemanticOrSimilarityActive || activeWhitelistIds != nil {
            omitted.append(WorkText.t("semantic"))
        }
        if !Self.splitSemanticQueryAndFilterTokens(effectiveSemanticQueryText).freeText.isEmpty {
            omitted.append(WorkText.t("text"))
        }
        return OrderedAssetSet(omitted).ids
    }

    func compareSavedQuery() async -> QueryComparison? {
        guard let visible = VisibleQuery(self) else { return nil }
        let groups = currentSmartFolderConditions().groups
        let condition = groups.isEmpty ? nil : ActiveFilters().buildConditionsJSON(extraSmartFolderConditions: groups)
        let exclusion = vaultExclusionQueryClause(hiddenIds: visible.ids.hidden)
        let change = await Task.detached(priority: .userInitiated) { () -> QueryComparison? in
            guard let ids = visible.ids.read(visible.query) else { return nil }
            let next = condition.flatMap { visible.ids.library.runQueryV2(q: exclusion, conditionsJSON: $0) }
            let projected = next.flatMap { visible.ids.read($0) }
            return QueryComparison(original: ids, projected: projected)
        }.value
        guard visible.isCurrent(in: self) else { return nil }
        return change
    }
}

extension AppState {
    func replaySavedQuery(_ snapshot: SavedQuerySnapshot) {
        workbench.lastComparison = nil
        snapshot.apply(to: self) { state in
            guard let original = snapshot.original, let visible = VisibleQuery(state) else { return }
            state.queryLifecycle.comparison = Task.detached(priority: .utility) { [weak state] in
                guard let projected = visible.ids.read(visible.query), !Task.isCancelled else { return }
                let db = WorkRecordDB(library: visible.ids.library, libraryID: snapshot.libraryID)
                let delta = try? db.delta(before: original, after: projected)
                await MainActor.run { [weak state] in
                    guard let state, visible.isCurrent(in: state) else { return }
                    state.queryLifecycle.comparison = nil
                    guard state.workbench.queries.contains(snapshot), state.queryAvailable(snapshot) else { return }
                    guard let delta else {
                        state.showToast(WorkText.t("localError"), severity: .warning)
                        return
                    }
                    let removed = visible.ids.hidden.isEmpty ? delta.removed : delta.removed.filter { !state.isItemHiddenInLockedVault(itemId: $0) }
                    state.workbench.lastComparison = (snapshot.id, delta.added, removed, projected)
                    state.showToast(snapshot.name + "  +\(delta.added.count)  −\(removed.count)")
                }
            }
        }
    }
}

extension AppState {
    func browseWorkIDs(_ ids: [String], title: String) {
        let visible = ids.filter(usableAsset)
        guard !visible.isEmpty else { showToast(ReviewText.t("empty"), severity: .warning); return }
        setScope(.all, runQuery: false)
        resetActiveFilters()
        searchText = ""
        activeWhitelistIds = visible
        activeSimilarityBanner = title
        runQueryAndLayout()
    }

    func confirmQueryBaseline(_ query: SavedQuerySnapshot) {
        guard let change = workbench.lastComparison, change.queryID == query.id,
              workbench.queries.contains(query), queryAvailable(query) else {
            workbench.lastComparison = nil
            showToast(WorkText.t("changed"), severity: .warning)
            return
        }
        var updated = query
        let retained = (query.original ?? []).filter { isItemHiddenInLockedVault(itemId: $0) }
        updated.original = OrderedAssetSet(change.projected + retained).ids
        workbench.replaceQuery(updated)
    }
}
