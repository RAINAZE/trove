import Foundation

typealias QueryCompletion = @MainActor @Sendable (AppState) -> Void

/// Per-window work tied to the currently displayed result. A newer request supersedes
/// both the pending layout and any comparison reading pages of its predecessor.
@MainActor
final class QueryLifecycle {
    private(set) var generation: UInt64 = 0
    var layout: Task<Void, Never>?
    var comparison: Task<Void, Never>?
    var historyCommit: Task<Void, Never>?
    var restoringHistory = false
    var appliedText: String?

    func invalidate() {
        generation &+= 1
        layout?.cancel()
        layout = nil
        comparison?.cancel()
        comparison = nil
        historyCommit?.cancel()
        historyCommit = nil
    }
}

extension AppState {
    /// Positive queries depend on the current scope. Exclusion-only queries can
    /// reuse their library-wide cache or resume an interrupted computation.
    func runCurrentSearch(onResults: QueryCompletion? = nil) {
        if hasPositiveSemanticQuery { runSemanticSearch(onResults: onResults) }
        else if hasActiveSemanticExclusion { runLibraryWideSemanticExclusion(onResults: onResults) }
        else { runQueryAndLayout(onResults: onResults) }
    }

    func cancelPendingSearch() {
        queryLifecycle.invalidate()
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        semanticSearchTask?.cancel()
        semanticSearchTask = nil
        semanticExclusionTask?.cancel()
        semanticExclusionTask = nil
        if visualRecipe.isSearching { visualRecipe.isSearching = false }
        if isSemanticSearching { isSemanticSearching = false }
        if isSemanticExcluding { isSemanticExcluding = false }
    }

    /// SwiftUI observes restored text on the next update. A replay already executes
    /// the query with all its filters, so only a different edit starts a new search.
    func searchFieldDidChange(_ text: String) {
        let applied = queryLifecycle.appliedText
        queryLifecycle.appliedText = nil
        guard text != applied else { return }
        queryLifecycle.invalidate()
        onSearchTextChanged(text)
    }
}

extension AppState {
    enum SearchRecovery {
        case exclusions, filters, all
    }

    /// Keep the user's original query in Back history even if they act before the
    /// normal typing debounce fires. Only the chosen conditions are removed.
    func recoverEmptySearch(_ action: SearchRecovery) {
        recordNavigationStateSnapshot()
        cancelPendingSearch()
        switch action {
        case .exclusions:
            filters.clearAllExclusions()
            clearSemanticExclusion(runQuery: false)
        case .filters:
            resetActiveFilters()
        case .all:
            resetActiveFilters()
            queryLifecycle.appliedText = ""
            searchText = ""
            semanticReferenceItemIdx = nil
            searchMode = .keyword
        }
        if hasPositiveSemanticQuery {
            runSemanticSearch()
        } else {
            if activeSimilarityBanner == nil {
                activeWhitelistIds = nil
                semanticScoreById.removeAll()
                semanticEngine.lastMatchedTimestampById.removeAll()
                restorePreSimilaritySortIfNeeded()
            }
            runQueryAndLayout()
        }
        recordNavigationStateSnapshot(captureScrollAnchor: false)
        restoreCanvasFocus()
    }
}
