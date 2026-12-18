import Foundation

extension AppState {
    func currentNavigationSelectionSnapshot() -> NavigationSelectionSnapshot {
        if isFaceGrid { return peopleWorkspace.assetSelection }
        guard !scope.isNonWallScope, let lib = libHandle, !selectionState.selectedItemIndices.isEmpty else {
            return .empty
        }
        let ids = selectedItemIds()
        let primaryId = selectionState.primarySelectedIndex.flatMap { lib.itemId(itemIdx: $0) }
        return NavigationSelectionSnapshot(itemIds: ids, primaryItemId: primaryId)
    }

    func scheduleNavigationStateSnapshotCommit(delayNs: UInt64 = 550_000_000) {
        guard !isRestoringNavigationSnapshot, libHandle != nil else { return }
        queryLifecycle.historyCommit?.cancel()
        queryLifecycle.historyCommit = Task { @MainActor [weak self] in
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            guard !Task.isCancelled, let self else { return }
            self.queryLifecycle.historyCommit = nil
            self.recordNavigationStateSnapshot(captureScrollAnchor: true)
        }
    }

    func setScope(
        _ next: SidebarScope,
        pushHistory: Bool = true,
        runQuery: Bool = true
    ) {
        if case .folder(let fid) = next, isFolderHiddenInLockedVault(fid) {
            showLockedVaultBlockedToast()
            return
        }
        let previousScope = scope
        if previousScope == next { return }
        if peopleBrowseState.reviewing { peopleBrowseState.reviewing = false }

        if pushHistory { navigation.capture(currentNavigationEntry()) }
        cancelPendingSearch()

        if case .person = next {
            if isSemanticInputActive || hasActiveSemanticExclusion || activeWhitelistIds != nil || activeSimilarityBanner != nil {
                searchMode = .keyword
                semanticNegativeQuery = ""
                semanticExcludedIds.removeAll()
                searchDSL.isSemanticExclusionTruncated = false
                semanticExclusionLatencyMs = 0
                semanticExclusionStatusMessage = nil
                searchDSL.semanticExclusionCacheKey = ""
                semanticReferenceItemIdx = nil
                semanticScoreById.removeAll()
                semanticStatusMessage = nil
                semanticLatencyMs = 0
                if searchText.trimmingCharacters(in: .whitespaces).hasPrefix("~") {
                    searchText = ""
                }
                activeWhitelistIds = nil
                activeSimilarityBanner = nil
                restorePreSimilaritySortIfNeeded()
            }
        }

        if next == .moodboards && previousScope != .moodboards {
            capturePreservedLibrarySelection()
        } else if next != .moodboards {
            clearPreservedLibrarySelection()
        }
        if isFaceGrid { leaveFaceGrid(restoring: false) }
        scope = next
        let prevResolved = lensState.resolvedLens
        if !isRestoringNavigationSnapshot {
            lensState.applyScopeChange(next, fallbackLayoutMode: layoutMode)
        }
        releaseLensCachesIfExited(from: prevResolved, to: lensState.resolvedLens)
        if pushHistory && runQuery {
            navigation.push(.init(query: SavedQuerySnapshot(self)))
            updateNavFlags()
        }
        pendingPostRemovalSelectionPos = nil
        pendingPostRemovalLightboxPos = nil
        clearSelection()
        if next.isNonWallScope {
            // Freeze Metal wall rendering immediately before SwiftUI swaps in PeopleView / MoodboardCanvasView
            // and skip running an unfiltered main-library query so the wall never flashes all assets.
            wallView?.pauseForScopeExit()
            wallView?.clearAnimatedRects()
            pendingScrollAnchor = nil
        } else {
            wallView?.clearAnimatedRects()
            if runQuery {
                wallView?.scrollToTop()
                pendingScrollAnchor = nil
                runCurrentSearch()
            }
        }
    }

    func restoreAssetSelection(_ savedSelection: NavigationSelectionSnapshot) {
        if !savedSelection.itemIds.isEmpty, let qh = queryHandle {
            var restoredSet = Set<UInt32>()
            restoredSet.reserveCapacity(savedSelection.itemIds.count)
            for iid in savedSelection.itemIds {
                if let idx = itemIndex(forItemId: iid), qh.pos(for: idx) != nil {
                    restoredSet.insert(idx)
                }
            }
            if !restoredSet.isEmpty {
                let primaryIdx = savedSelection.primaryItemId
                    .flatMap { itemIndex(forItemId: $0) }
                    .flatMap { restoredSet.contains($0) ? $0 : nil }
                setSelection(restoredSet, primary: primaryIdx)
            }
        }
    }


    func fallbackFromRemovedPersonScope(validLabels: Set<String>) {
        func removed(_ scope: SidebarScope) -> Bool {
            if case .person(let name) = scope { return !validLabels.contains(name) }
            return false
        }
        let currentRemoved = removed(scope)
        navigation.reconcile { !removed($0.scope) }
        updateNavFlags()
        if currentRemoved {
            let ids = peopleResults.order
            let removed = peopleBrowseState.facePersonID ?? peopleWorkspace.portraits.primary
            if let owner = removed, let index = ids.firstIndex(of: owner), ids.count > 1 {
                let next = ids[index + 1 < ids.count ? index + 1 : index - 1]
                peopleWorkspace.portraits.select(next, order: ids)
                peopleWorkspace.portraitAnchor = PeopleScrollAnchor(id: next)
            }
            setScope(.people, pushHistory: false)
            navigation.push(currentNavigationEntry())
            updateNavFlags()
        }
    }

    func currentNavigationEntry(captureAnchor: Bool = true) -> NavigationHistory.Entry {
        var entry = NavigationHistory.Entry(query: SavedQuerySnapshot(self), selection: currentNavigationSelectionSnapshot())
        if captureAnchor, !scope.isNonWallScope, let anchor = captureActiveScrollAnchor(),
           let id = libHandle?.itemId(itemIdx: anchor.itemIdx) {
            entry.anchor = .init(id: id, offset: anchor.offsetY)
        }
        return entry
    }

    func recordNavigationStateSnapshot(captureScrollAnchor: Bool = true) {
        guard !isRestoringNavigationSnapshot, libHandle != nil else { return }
        navigation.push(currentNavigationEntry(captureAnchor: captureScrollAnchor))
        updateNavFlags()
    }

    func updateNavFlags() {
        if canGoBack != navigation.canGoBack { canGoBack = navigation.canGoBack }
        if canGoForward != navigation.canGoForward { canGoForward = navigation.canGoForward }
    }

    private func historyItem(_ index: Int) -> (index: Int, title: String) {
        let query = navigation.entries[index].query
        let scopeTitle = scopeDisplayTitle(query.scope)
        let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts = [scopeTitle]
        if !text.isEmpty { parts.append(String(text.prefix(64))) }
        var count = query.filters.activeCount + query.harmony.count
        if !query.negative.isEmpty { count += 1 }
        if query.cloud != .all { count += 1 }
        count += query.video?.queryTokens.count ?? 0
        count += query.font?.queryTokens.count ?? 0
        if count > 0 { parts.append(TroveL10n.f("history.filtered", fallback: "%d 项筛选", count)) }
        return (index, parts.joined(separator: " · "))
    }

    func backHistoryEntries(limit: Int = 12) -> [(index: Int, title: String)] {
        (0..<navigation.cursor).reversed().prefix(limit).map(historyItem)
    }

    func forwardHistoryEntries(limit: Int = 12) -> [(index: Int, title: String)] {
        navigation.entries.indices.dropFirst(navigation.cursor + 1).prefix(limit).map(historyItem)
    }

    func navigateToPeopleOverview() {
        guard scope != .people else { return }
        if navigation.canGoBack && navigation.entries[navigation.cursor - 1].query.scope == .people {
            navBack()
        } else {
            setScope(.people)
        }
    }

    func navBack() { stepHistory(by: -1) }
    func navForward() { stepHistory(by: 1) }

    private func stepHistory(by offset: Int) {
        while navigation.entries.indices.contains(navigation.cursor + offset) {
            let index = navigation.cursor + offset
            if restoreHistory(at: index, reportUnavailable: false) { return }
            navigation.discard(at: index)
            updateNavFlags()
        }
    }

    func navJump(to index: Int) {
        guard navigation.entries.indices.contains(index), index != navigation.cursor else { return }
        _ = restoreHistory(at: index, reportUnavailable: true)
    }

    private func restoreHistory(at index: Int, reportUnavailable: Bool) -> Bool {
        let target = navigation.entries[index]
        navigation.capture(currentNavigationEntry())
        queryLifecycle.restoringHistory = true
        defer { queryLifecycle.restoringHistory = false }
        guard target.query.apply(to: self, anchor: target.anchor, reportUnavailable: reportUnavailable, onResults: { state in
            state.restoreAssetSelection(target.selection)
        }) else { return false }
        navigation.move(to: index)
        updateNavFlags()
        return true
    }

    func syncPersonScopeLabels(_ labels: [String: String]) {
        guard !labels.isEmpty else { return }
        navigation.reconcile { query in
            if case .person(let name) = query.scope, let next = labels[name] {
                query.scope = .person(next)
            }
            return true
        }
        updateNavFlags()
        if case .person(let name) = scope, let next = labels[name] { scope = .person(next) }
    }
}
