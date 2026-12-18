import CoreGraphics
import Foundation

extension AppState {
    // MARK: - v0.8.0 AI Subsystems (Zero-Invasion Accessors for Wave 2 & Views)

    var backgroundScheduler: TroveBackgroundScheduler { TroveBackgroundScheduler.shared }
    var smartCulling: SmartCullingEngine { SmartCullingEngine.shared }
    var localVLM: LocalVLMHub { LocalVLMHub.shared }

    var isSemanticInputActive: Bool {
        searchMode == .semantic
            || searchText.trimmingCharacters(in: .whitespaces).hasPrefix("~")
            || semanticReferenceItemIdx != nil
    }

    var isSemanticOrSimilarityActive: Bool {
        isSemanticInputActive || activeSimilarityBanner != nil
    }

    var hasActiveSemanticExclusion: Bool {
        !semanticNegativeQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var semanticNegativeTerms: [String] {
        SemanticSearchEngine.parseNegativeTerms(semanticNegativeQuery)
    }

    var hasPositiveSemanticQuery: Bool {
        guard isSemanticInputActive else { return false }
        let split = Self.splitSemanticQueryAndFilterTokens(effectiveSemanticQueryText)
        return !split.freeText.isEmpty || semanticReferenceItemIdx != nil
    }

    /// Updates the semantic negative query and runs either positive+negative semantic search
    /// (when a positive semantic query or reference image is active) or standalone library-wide
    /// semantic exclusion (works in any scope, keyword mode, or filter bar combination).
    func applySemanticNegativeQuery(_ raw: String, triggerQuery: Bool = true) {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            clearSemanticExclusion(runQuery: triggerQuery)
            return
        }
        semanticNegativeQuery = cleaned
        guard triggerQuery else { return }
        if hasPositiveSemanticQuery {
            runSemanticSearch()
        } else {
            runLibraryWideSemanticExclusion()
        }
    }

    /// Removes one individual negative concept from `semanticNegativeQuery` and re-applies.
    func removeSemanticNegativeTerm(_ term: String) {
        let remaining = semanticNegativeTerms.filter {
            $0.caseInsensitiveCompare(term) != .orderedSame
        }
        applySemanticNegativeQuery(remaining.joined(separator: "、"))
    }

    /// Clears library-wide / semantic negative exclusion and refreshes the canvas.
    func clearSemanticExclusion(runQuery: Bool = true) {
        semanticExclusionTask?.cancel()
        semanticExclusionTask = nil
        semanticNegativeQuery = ""
        semanticExcludedIds.removeAll()
        isSemanticExcluding = false
        searchDSL.isSemanticExclusionTruncated = false
        semanticExclusionLatencyMs = 0
        semanticExclusionStatusMessage = nil
        searchDSL.semanticExclusionCacheKey = ""
        guard runQuery else { return }
        if hasPositiveSemanticQuery {
            runSemanticSearch()
        } else {
            runQueryAndLayoutAsync()
        }
    }

    /// Refreshes semantic search or standalone library-wide semantic exclusion after sensitivity or visibility changes.
    func refreshActiveSemanticSearch() {
        if hasPositiveSemanticQuery {
            runSemanticSearch()
        } else if hasActiveSemanticExclusion {
            runLibraryWideSemanticExclusion()
        }
    }

    /// Computes library-wide `semanticExcludedIds` for `semanticNegativeQuery` without requiring
    /// any positive semantic query, caching the result so folder/filter/sort changes stay < 1 ms.
    func runLibraryWideSemanticExclusion(onResults: QueryCompletion? = nil) {
        semanticExclusionTask?.cancel()
        semanticExclusionTask = nil
        guard let lib = libHandle else { return }

        let neg = semanticNegativeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !neg.isEmpty else {
            clearSemanticExclusion(runQuery: false)
            if hasPositiveSemanticQuery { runSemanticSearch(onResults: onResults) }
            else { runQueryAndLayoutAsync(onResults: onResults) }
            return
        }

        localVLM.ensureLoaded(for: libraryPath)
        let hasSemanticIndex = aiModels.isSemanticReady
            && (semanticEngine.indexedCount > 0 || semanticEngine.indexedVideoKeyframeCount > 0)
        let hasVLMEnrichment = localVLM.enrichedCount > 0

        if !hasSemanticIndex && !hasVLMEnrichment {
            isSemanticExcluding = false
            semanticExcludedIds.removeAll()
            searchDSL.isSemanticExclusionTruncated = false
            searchDSL.semanticExclusionCacheKey = ""
            if !aiModels.isSemanticReady {
                semanticExclusionStatusMessage = TroveL10n.t("semantic.status.no_model", fallback: "尚未安装语义搜索模型")
            } else {
                semanticExclusionStatusMessage = TroveL10n.t("semantic.status.no_index", fallback: "当前资源库尚未建立语义索引")
            }
            runQueryAndLayoutAsync(onResults: onResults)
            return
        }

        let packId = aiModels.activeSemanticPackId
        let sens = semanticSensitivity
        let cacheKey = "\(libraryPath)|\(packId)|\(semanticEngine.indexedCount)|\(semanticEngine.indexedVideoKeyframeCount)|\(localVLM.enrichedCount)|\(sens.rawValue)|\(neg)"
        if searchDSL.semanticExclusionCacheKey == cacheKey && !isSemanticExcluding {
            semanticExclusionStatusMessage = nil
            runQueryAndLayoutAsync(onResults: onResults)
            return
        }

        isSemanticExcluding = true
        searchDSL.isSemanticExclusionTruncated = false
        semanticExclusionStatusMessage = nil
        let terms = SemanticSearchEngine.parseNegativeTerms(neg)

        semanticExclusionTask = Task { [weak self] in
            guard let self else { return }
            let t0 = CFAbsoluteTimeGetCurrent()
            do {
                let denseOut: SemanticExclusionOutput
                if hasSemanticIndex {
                    denseOut = try await self.semanticEngine.findExcludedIds(
                        negativeQuery: neg,
                        allowedIds: nil,
                        sensitivity: sens,
                        packId: packId
                    )
                } else {
                    denseOut = SemanticExclusionOutput(excludedIds: [], isTruncated: false, termCount: terms.count)
                }

                guard !Task.isCancelled, self.libHandle === lib else { return }

                var combined = denseOut.excludedIds
                if hasVLMEnrichment {
                    for term in terms {
                        let vlmHits = self.localVLM.matchingItemIds(forQuery: term, allowedIds: nil)
                        combined.formUnion(vlmHits)
                    }
                }

                // Keep only live, non-deleted assets in this library that allow AI indexing so
                // stale vector-index entries or privacy-blocked items never inflate exclusion counts.
                var safeExcluded = Set<String>()
                safeExcluded.reserveCapacity(combined.count)
                for iid in combined {
                    guard let idx = self.itemIndex(forItemId: iid) else { continue }
                    guard self.isAIIndexingAllowed(itemIdx: idx) else { continue }
                    if lib.itemBrief(itemIdx: idx)?.isDeleted == true { continue }
                    safeExcluded.insert(iid)
                }

                let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                self.semanticExcludedIds = safeExcluded
                self.searchDSL.isSemanticExclusionTruncated = denseOut.isTruncated
                self.semanticExclusionLatencyMs = ms
                self.searchDSL.semanticExclusionCacheKey = cacheKey
                self.isSemanticExcluding = false
                self.semanticExclusionStatusMessage = nil
                self.runQueryAndLayoutAsync(onResults: onResults)
            } catch {
                guard !Task.isCancelled, self.libHandle === lib else { return }
                self.isSemanticExcluding = false
                self.searchDSL.isSemanticExclusionTruncated = false
                self.semanticExclusionStatusMessage = error.localizedDescription
            }
        }
    }

    var effectiveSemanticQueryText: String {
        Self.semanticText(searchText)
    }

    static func semanticText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("~") {
            return String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    func toggleSearchMode() {
        if searchMode == .semantic {
            exitSemanticSearch()
        } else {
            searchMode = .semantic
            if scope == .people || scope == .moodboards {
                setScope(.all)
            }
            let cleaned = effectiveSemanticQueryText
            if !cleaned.isEmpty || semanticReferenceItemIdx != nil {
                runSemanticSearch()
            } else if hasActiveSemanticExclusion {
                runLibraryWideSemanticExclusion()
            }
        }
    }

    func triggerSemanticSearch(
        query: String,
        negative: String? = nil,
        referenceIdx: UInt32? = nil
    ) {
        searchMode = .semantic
        searchText = query
        if let negative {
            semanticNegativeQuery = negative
        }
        semanticReferenceItemIdx = referenceIdx
        if scope.isNonWallScope { setScope(.all, runQuery: false) }
        runSemanticSearch()
    }

    func startImagePlusTextSemanticSearch(itemIdx: UInt32) {
        guard !isItemHiddenInLockedVault(itemIdx: itemIdx) else {
            showLockedVaultBlockedToast()
            return
        }
        guard isAIIndexingAllowed(itemIdx: itemIdx) else {
            showToast(
                TroveL10n.t("ai.toast.privacy_blocked_semantic", fallback: "该素材受隐私规则保护，未执行 AI 语义搜图"),
                severity: .warning
            )
            return
        }
        if let iid = libHandle?.itemId(itemIdx: itemIdx), !iid.isEmpty {
            VisualTrailsStore.store(for: self).autoRecordAssetIfActive(assetId: iid, appState: self)
        }
        searchMode = .semantic
        semanticReferenceItemIdx = itemIdx
        if scope.isNonWallScope { setScope(.all, runQuery: false) }
        let name = libHandle?.itemBrief(itemIdx: itemIdx)?.name ?? "所选素材"
        showToast("已固定参考图「\(name)」，可输入文字进一步描述")
        runSemanticSearch()
    }

    func cancelSemanticSearchForModelChange() {
        guard isSemanticSearching || visualRecipe.isSearching || isSemanticExcluding || hasPositiveSemanticQuery
                || hasActiveSemanticExclusion || !semanticScoreById.isEmpty else { return }
        cancelPendingSearch()
        semanticScoreById.removeAll()
        semanticExcludedIds.removeAll()
        searchDSL.semanticExclusionCacheKey = ""
        searchDSL.isSemanticResultTruncated = false
        searchDSL.isSemanticExclusionTruncated = false
        activeWhitelistIds = nil
        activeSimilarityBanner = nil
        restorePreSimilaritySortIfNeeded()
        semanticStatusMessage = TroveL10n.t("semantic.scope.model_changed", fallback: "模型已更改，请重新搜索。")
        runQueryAndLayoutAsync()
    }

    func exitSemanticSearch() {
        semanticSearchTask?.cancel()
        visualRecipe.isSearching = false
        semanticSearchTask = nil
        semanticExclusionTask?.cancel()
        semanticExclusionTask = nil
        isSemanticSearching = false
        isSemanticExcluding = false
        searchDSL.isSemanticResultTruncated = false
        searchDSL.isSemanticExclusionTruncated = false
        searchMode = .keyword
        semanticNegativeQuery = ""
        semanticExcludedIds.removeAll()
        semanticExclusionLatencyMs = 0
        semanticExclusionStatusMessage = nil
        searchDSL.semanticExclusionCacheKey = ""
        semanticReferenceItemIdx = nil
        semanticScoreById.removeAll()
        semanticEngine.lastMatchedTimestampById.removeAll()
        semanticStatusMessage = nil
        semanticLatencyMs = 0
        if searchText.trimmingCharacters(in: .whitespaces).hasPrefix("~") {
            searchText = ""
        }
        activeWhitelistIds = nil
        activeSimilarityBanner = nil
        restorePreSimilaritySortIfNeeded()
        runQueryAndLayout()
    }

    /// Returns the best matched video scene timestamp (seconds) from the latest semantic/keyframe search, if any.
    func semanticMatchedTimestamp(for itemId: String) -> Double? {
        semanticEngine.lastMatchedTimestampById[itemId]
    }

    func activateRelevanceSort() {
        videoShuffleSeed = nil
        watchSortOverride = nil
        if sortField != .relevance {
            preSimilaritySortField = sortField
            preSimilaritySortDirection = sortDirection
            sortField = .relevance
            sortDirection = .desc
        }
    }

    func restorePreSimilaritySortIfNeeded() {
        if sortField == .relevance {
            sortField = preSimilaritySortField ?? .btime
            sortDirection = preSimilaritySortDirection ?? .desc
        }
        preSimilaritySortField = nil
        preSimilaritySortDirection = nil
    }

    func onSearchTextChanged(_ newVal: String) {
        searchDebounceTask?.cancel()
        semanticSearchTask?.cancel()
        isSemanticSearching = false
        visualRecipe.isSearching = false
        let trimmed = newVal.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("~") || searchMode == .semantic || semanticReferenceItemIdx != nil {
            let semQ = effectiveSemanticQueryText
            let split = Self.splitSemanticQueryAndFilterTokens(semQ)
            if split.freeText.isEmpty && semanticReferenceItemIdx == nil {
                activeWhitelistIds = nil
                semanticScoreById.removeAll()
                semanticEngine.lastMatchedTimestampById.removeAll()
                searchDSL.isSemanticResultTruncated = false
                semanticStatusMessage = nil
                restorePreSimilaritySortIfNeeded()
                if hasActiveSemanticExclusion {
                    runLibraryWideSemanticExclusion()
                } else {
                    runQueryAndLayout()
                }
                return
            }
            searchDebounceTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 210_000_000)
                guard !Task.isCancelled else { return }
                self?.runSemanticSearch()
            }
            return
        }
        if activeWhitelistIds != nil && activeSimilarityBanner == nil {
            activeWhitelistIds = nil
            restorePreSimilaritySortIfNeeded()
        }
        if trimmed.isEmpty {
            runQueryAndLayoutAsync()
            return
        }
        // Avoid triggering a destructive full-text query while the user has only typed
        // a bare DSL prefix sigil (`#`, `@`, `-`, `-#`, `-@`, or trailing `key:`) to open autocomplete.
        if Self.isIncompleteDSLTriggerOnly(trimmed) {
            return
        }
        searchDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 110_000_000)
            guard !Task.isCancelled else { return }
            self?.runQueryAndLayoutAsync()
        }
    }

    private static func isIncompleteDSLTriggerOnly(_ trimmed: String) -> Bool {
        if trimmed == "#" || trimmed == "@" || trimmed == "-" || trimmed == "-#" || trimmed == "-@" {
            return true
        }
        // Single incomplete `field:` prefix with no value yet (e.g. `tag:`, `ext:`, `-has:`).
        if !trimmed.contains(where: \.isWhitespace), trimmed.hasSuffix(":") {
            let core = trimmed.hasPrefix("-") ? String(trimmed.dropFirst()) : trimmed
            let field = String(core.dropLast()).lowercased()
            let knownPrefixes: Set<String> = [
                "tag", "folder", "ext", "format", "color", "link", "has", "is",
                "c2pa", "vlm", "style", "lighting", "mood", "btime", "mtime",
                "taken", "date", "created", "modified", "camera", "lens", "bpm", "person"
            ]
            if knownPrefixes.contains(field) {
                return true
            }
        }
        return false
    }

    /// Snapshot the active scope and the matching library revision before leaving the main actor.
    private struct ScopeAllowedQuery {
        let prepared: PreparedScopeQuery
        let ids: OrderedItemIDs

        func resolve() -> Set<String> {
            // A failed scoped read must never become an unrestricted semantic search.
            guard let query = ids.library.runScopeQuery(prepared), let ordered = ids.read(query) else { return [] }
            return Set(ordered)
        }
    }

    private func prepareScopeAllowedQuery(extraFilterTokens: [String] = []) -> ScopeAllowedQuery? {
        guard let lib = libHandle else { return nil }
        let ids = OrderedItemIDs(self, library: lib)
        if scope == .all
            && !filters.isActive
            && cloudFilterMode == .all
            && activeLensFilterTokens.isEmpty
            && extraFilterTokens.isEmpty
            && ids.hidden.isEmpty
        {
            return nil
        }
        let prepared = prepareScopeQuery(
            baseQ: extraFilterTokens.joined(separator: " "),
            lib: lib,
            applyActiveWhitelist: false
        )
        return ScopeAllowedQuery(prepared: prepared, ids: ids)
    }

    /// Computes candidate IDs matching the active sidebar scope, structured filters, lens filters,
    /// cloud residency, triage, tag ontology expansion, and inline filter tokens so Rust `trove-vec`
    /// Scope-Aware pre-filtering enforces every active qualifier without losing recall in narrow scopes.
    func computeCurrentScopeAllowedIds(extraFilterTokens: [String] = []) -> Set<String>? {
        prepareScopeAllowedQuery(extraFilterTokens: extraFilterTokens)?.resolve()
    }

    func runSemanticSearch(onResults: QueryCompletion? = nil) {
        semanticSearchTask?.cancel()
        semanticExclusionTask?.cancel()
        isSemanticExcluding = false
        isSemanticSearching = false
        visualRecipe.isSearching = false
        guard let lib = libHandle else { return }
        let rawQuery = effectiveSemanticQueryText
        let split = Self.splitSemanticQueryAndFilterTokens(rawQuery)
        let query = split.freeText
        let filterTokens = split.filterTokens
        let neg = semanticNegativeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let refIdx = semanticReferenceItemIdx

        if query.isEmpty && refIdx == nil {
            activeWhitelistIds = nil
            semanticScoreById.removeAll()
            semanticEngine.lastMatchedTimestampById.removeAll()
            searchDSL.isSemanticResultTruncated = false
            semanticStatusMessage = nil
            restorePreSimilaritySortIfNeeded()
            if !neg.isEmpty {
                runLibraryWideSemanticExclusion(onResults: onResults)
            } else {
                semanticExclusionTask?.cancel()
                semanticExclusionTask = nil
                isSemanticExcluding = false
                semanticExcludedIds.removeAll()
                searchDSL.isSemanticExclusionTruncated = false
                searchDSL.semanticExclusionCacheKey = ""
                semanticExclusionStatusMessage = nil
                runQueryAndLayoutAsync(onResults: onResults)
            }
            return
        }

        localVLM.ensureLoaded(for: libraryPath)
        let hasSemanticIndex = aiModels.isSemanticReady
            && (semanticEngine.indexedCount > 0 || semanticEngine.indexedVideoKeyframeCount > 0)
        let canFallbackToVLMSearch = !query.isEmpty && refIdx == nil && localVLM.enrichedCount > 0

        if !hasSemanticIndex && !canFallbackToVLMSearch {
            if !aiModels.isSemanticReady {
                semanticStatusMessage = TroveL10n.t("semantic.status.no_model", fallback: "尚未安装语义搜索模型")
            } else {
                semanticStatusMessage = TroveL10n.t("semantic.status.no_index", fallback: "当前资源库尚未建立语义索引")
            }
            activeWhitelistIds = nil
            searchDSL.isSemanticResultTruncated = false
            semanticEngine.lastMatchedTimestampById.removeAll()
            runQueryAndLayoutAsync(onResults: onResults)
            return
        }

        isSemanticSearching = true
        searchDSL.isSemanticResultTruncated = false
        semanticStatusMessage = nil
        let packId = aiModels.activeSemanticPackId
        let sens = semanticSensitivity
        let preparedScope = prepareScopeAllowedQuery(extraFilterTokens: filterTokens)
        let keywordIDs = preparedScope?.ids ?? OrderedItemIDs(self, library: lib)
        let blockedFolders = restrictedAIFolderIds().union(keywordIDs.hidden)
        let hasVideoKeyframes = semanticEngine.indexedVideoKeyframeCount > 0

        semanticSearchTask = Task { [weak self] in
            guard let self else { return }
            let t0 = CFAbsoluteTimeGetCurrent()
            let precomputed: (allowed: Set<String>?, kwIds: [String]) = await Task.detached(priority: .userInitiated) {
                let allowed = preparedScope?.resolve()
                guard !Task.isCancelled else { return (nil, []) }
                var keywordRankedIds: [String] = []
                if !query.isEmpty && refIdx == nil {
                    // P0-07: True BM25F lexical ranking (`sort: "bm25_desc"`) instead of import-time `btime_desc`.
                    if let kwQ = lib.runQueryV2(
                        q: query,
                        sort: "bm25_desc",
                        idWhitelist: allowed.map(Array.init)
                    ), kwQ.total > 0 {
                        keywordRankedIds = keywordIDs.read(kwQ, limit: max(2000, sens.maxResults)) ?? []
                    }
                }
                return (allowed, keywordRankedIds)
            }.value
            guard !Task.isCancelled, self.libHandle === lib else { return }
            let scopedAllowedIds = precomputed.allowed

            // Fold Local VLM captions, style, lighting, mood & shadowTags into lexical matches so VLM metadata is searchable.
            let vlmMatchedIds: [String] = (!query.isEmpty && refIdx == nil)
                ? Array(self.localVLM.matchingItemIds(forQuery: query, allowedIds: scopedAllowedIds).prefix(max(2000, sens.maxResults)))
                : []
            var kwSnap = precomputed.kwIds
            if !vlmMatchedIds.isEmpty {
                var seenKW = Set(kwSnap)
                for iid in vlmMatchedIds where seenKW.insert(iid).inserted {
                    kwSnap.append(iid)
                }
            }

            do {
                let hits: [SemanticHit]
                if hasSemanticIndex {
                    // Fetch pure dense semantic candidates with exact cosines so P0-07 Z-Score distribution
                    // calibration runs over both BM25F lexical and dense channels prior to RRF fusion.
                    hits = try await self.semanticEngine.search(
                        query: query,
                        negativeQuery: neg,
                        referenceItemIdx: refIdx,
                        allowedIds: scopedAllowedIds,
                        lexicalRankedIds: nil,
                        lib: lib,
                        sensitivity: sens,
                        packId: packId,
                        restrictedFolderIds: blockedFolders
                    )
                } else {
                    hits = []
                }

                // Wire dedicated video keyframe search so indexed video scenes always surface with exact seek timestamps.
                let videoKFHits: [VideoKeyframeHit]
                if hasSemanticIndex && hasVideoKeyframes && !query.isEmpty && refIdx == nil {
                    videoKFHits = (try? await self.semanticEngine.searchVideoKeyframes(
                        query: query,
                        allowedIds: scopedAllowedIds,
                        limit: min(256, sens.maxResults),
                        packId: packId
                    )) ?? []
                } else {
                    videoKFHits = []
                }
                guard !Task.isCancelled, self.libHandle === lib else { return }

                // Compute/reuse negative semantic exclusion set so strong matches to `negativeQuery`
                // are cleanly removed across dense, lexical BM25F, VLM, and video-keyframe channels.
                var hardExcludedIds = Set<String>()
                if !neg.isEmpty {
                    let negCacheKey = "\(self.libraryPath)|\(packId)|\(self.semanticEngine.indexedCount)|\(self.semanticEngine.indexedVideoKeyframeCount)|\(self.localVLM.enrichedCount)|\(sens.rawValue)|\(neg)"
                    if self.searchDSL.semanticExclusionCacheKey == negCacheKey && !self.isSemanticExcluding {
                        hardExcludedIds = self.semanticExcludedIds
                    } else {
                        let negTerms = SemanticSearchEngine.parseNegativeTerms(neg)
                        var negSet = Set<String>()
                        if hasSemanticIndex {
                            if let negOut = try? await self.semanticEngine.findExcludedIds(
                                negativeQuery: neg,
                                allowedIds: nil,
                                sensitivity: sens,
                                packId: packId
                            ) {
                                guard !Task.isCancelled, self.libHandle === lib else { return }
                                negSet.formUnion(negOut.excludedIds)
                                self.searchDSL.isSemanticExclusionTruncated = negOut.isTruncated
                            }
                        }
                        guard !Task.isCancelled, self.libHandle === lib else { return }
                        if self.localVLM.enrichedCount > 0 {
                            for nt in negTerms {
                                negSet.formUnion(self.localVLM.matchingItemIds(forQuery: nt, allowedIds: nil))
                            }
                        }
                        var safeNeg = Set<String>()
                        safeNeg.reserveCapacity(negSet.count)
                        for iid in negSet {
                            guard let idx = self.itemIndex(forItemId: iid) else { continue }
                            guard self.isAIIndexingAllowed(itemIdx: idx) else { continue }
                            if lib.itemBrief(itemIdx: idx)?.isDeleted == true { continue }
                            safeNeg.insert(iid)
                        }
                        hardExcludedIds = safeNeg
                        self.semanticExcludedIds = safeNeg
                        self.searchDSL.semanticExclusionCacheKey = negCacheKey
                    }
                } else if !self.semanticExcludedIds.isEmpty {
                    self.semanticExcludedIds.removeAll()
                    self.searchDSL.semanticExclusionCacheKey = ""
                    self.searchDSL.isSemanticExclusionTruncated = false
                }

                guard !Task.isCancelled, self.libHandle === lib else { return }
                var scores: [String: Float] = [:]
                var timestampsById: [String: Double] = [:]
                var ids: [String] = []
                var pinnedRefId: String? = nil

                if let rIdx = refIdx, isAIIndexingAllowed(itemIdx: rIdx), let refId = lib.itemId(itemIdx: rIdx) {
                    pinnedRefId = refId
                    ids.append(refId)
                    scores[refId] = 1.0
                }
                if let pinnedRefId {
                    hardExcludedIds.remove(pinnedRefId)
                }

                let filteredHits = hardExcludedIds.isEmpty ? hits : hits.filter { !hardExcludedIds.contains($0.id) }
                let filteredKw = hardExcludedIds.isEmpty ? kwSnap : kwSnap.filter { !hardExcludedIds.contains($0) }

                let ranked: [SemanticHit]
                if !filteredKw.isEmpty && refIdx == nil {
                    ranked = try await Task.detached(priority: .userInitiated) {
                        try TroveVecIndexHandle.fuseRankedHits(keywords: filteredKw, semantic: filteredHits, limit: sens.maxResults)
                    }.value
                    guard !Task.isCancelled, self.libHandle === lib else { return }
                } else {
                    ranked = filteredHits
                }
                self.isSemanticSearching = false
                self.semanticLatencyMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                ids.reserveCapacity(ranked.count + 1)
                for hit in ranked where scores[hit.id] == nil {
                    if let idx = itemIndex(forItemId: hit.id), !isAIIndexingAllowed(itemIdx: idx) {
                        continue
                    }
                    ids.append(hit.id)
                    scores[hit.id] = hit.probability
                    if let ts = hit.matchedTimestampSeconds {
                        timestampsById[hit.id] = ts
                    }
                }

                // Merge top video keyframe hits and preserve best scene timestamps for Lightbox jump-to-scene.
                for vf in videoKFHits where !hardExcludedIds.contains(vf.itemId) {
                    if let idx = itemIndex(forItemId: vf.itemId), !isAIIndexingAllowed(itemIdx: idx) {
                        continue
                    }
                    if timestampsById[vf.itemId] == nil {
                        timestampsById[vf.itemId] = vf.timestampSeconds
                    }
                    if scores[vf.itemId] == nil {
                        ids.append(vf.itemId)
                        scores[vf.itemId] = vf.probability
                    } else if let prev = scores[vf.itemId], vf.probability > prev {
                        scores[vf.itemId] = vf.probability
                    }
                }

                self.searchDSL.matchSources = SearchMatchSources(
                    lexical: Set(precomputed.kwIds), dense: Set(hits.map(\.id)),
                    descriptions: Set(vlmMatchedIds), scenes: Set(timestampsById.keys), reference: pinnedRefId
                )
                self.semanticEngine.lastMatchedTimestampById = timestampsById
                self.semanticScoreById = scores
                self.searchDSL.isSemanticResultTruncated = (hits.count >= sens.maxResults || ids.count >= sens.maxResults)
                self.activeWhitelistIds = ids
                self.activateRelevanceSort()
                self.runQueryAndLayout(onResults: onResults)
            } catch {
                guard !Task.isCancelled, self.libHandle === lib else { return }
                self.isSemanticSearching = false
                self.searchDSL.isSemanticResultTruncated = false
                self.semanticStatusMessage = error.localizedDescription
            }
        }
    }

    // MARK: - RoI Crop Search, Visual Radar & Video Keyframe Search (Wave 2 Entry Points)

    /// Executes a Region-of-Interest (RoI) visual semantic search from a cropped rectangle in the Lightbox.
    func searchByImageRegion(itemIdx: UInt32, normalizedRect: CGRect, query: String = "") {
        guard let lib = libHandle else { return }
        guard aiModels.isSemanticReady else {
            showToast(TroveL10n.t("visual_recipe.toast.need_model", fallback: "请先在智能中心安装语义搜图模型"))
            openAIStudio(tab: .models)
            return
        }
        guard isAIIndexingAllowed(itemIdx: itemIdx) else {
            showToast(TroveL10n.t("ai.toast.privacy_blocked_region", fallback: "该素材受隐私规则保护，未执行局部区域检索"))
            return
        }

        let name = lib.itemBrief(itemIdx: itemIdx)?.name ?? TroveL10n.t("ai.selected_asset_fallback", fallback: "所选素材")
        let preparedScope = prepareScopeAllowedQuery()
        let sens = semanticSensitivity
        let packId = aiModels.activeSemanticPackId
        showToast(TroveL10n.f("ai.toast.region_searching", fallback: "正在检索「%@」局部区域相似画面…", name))

        semanticSearchTask?.cancel()
        visualRecipe.isSearching = false
        isSemanticSearching = true
        semanticSearchTask = Task { [weak self] in
            guard let self else { return }
            let allowed: Set<String>? = await Task.detached(priority: .userInitiated) {
                preparedScope?.resolve()
            }.value
            guard !Task.isCancelled, self.libHandle === lib else { return }
            do {
                let hits = try await self.semanticEngine.searchByRegion(
                    itemIdx: itemIdx,
                    normalizedRect: normalizedRect,
                    query: query,
                    allowedIds: allowed,
                    lib: lib,
                    sensitivity: sens,
                    packId: packId
                )
                guard !Task.isCancelled, self.libHandle === lib else { return }
                self.isSemanticSearching = false
                var ids: [String] = []
                var scores: [String: Float] = [:]
                for h in hits {
                    if let idx = self.itemIndex(forItemId: h.id), !self.isAIIndexingAllowed(itemIdx: idx) {
                        continue
                    }
                    ids.append(h.id)
                    scores[h.id] = h.probability
                }
                if ids.isEmpty {
                    self.showToast(TroveL10n.t("ai.toast.region_no_hits", fallback: "未找到匹配该局部区域的相似素材"))
                    return
                }
                self.searchDSL.matchSources = SearchMatchSources(visual: "region")
                self.semanticScoreById = scores
                self.searchDSL.isSemanticResultTruncated = (hits.count >= sens.maxResults || ids.count >= sens.maxResults)
                self.activeWhitelistIds = ids
                self.activeSimilarityBanner = TroveL10n.f("ai.banner.region_similar", fallback: "局部区域相似「%@」（共 %d 项）", name, ids.count)
                self.activateRelevanceSort()
                self.runQueryAndLayout()
            } catch {
                guard !Task.isCancelled, self.libHandle === lib else { return }
                self.isSemanticSearching = false
                self.searchDSL.isSemanticResultTruncated = false
                self.showToast(TroveL10n.f("ai.toast.region_failed", fallback: "局部区域检索失败：%@", error.localizedDescription))
            }
        }
    }

    /// Executes Multi-Dimensional Visual Radar search fusing SigLIP 2 × FeaturePrint Rev 2 × OKLab.
    func findVisualRadarSimilar(itemIdx: UInt32, weights: VisualRadarWeights = .balanced) {
        guard let lib = libHandle else { return }
        guard isAIIndexingAllowed(itemIdx: itemIdx) else {
            showToast(TroveL10n.t("ai.toast.privacy_blocked_radar", fallback: "该素材受隐私规则保护，未执行多维视觉雷达检索"))
            return
        }
        if let iid = lib.itemId(itemIdx: itemIdx), !iid.isEmpty {
            VisualTrailsStore.store(for: self).autoRecordAssetIfActive(assetId: iid, appState: self)
        }
        let name = lib.itemBrief(itemIdx: itemIdx)?.name ?? TroveL10n.t("ai.selected_asset_fallback", fallback: "所选素材")
        let preparedScope = prepareScopeAllowedQuery()
        showToast(TroveL10n.t("ai.toast.radar_searching", fallback: "正在执行多维视觉雷达检索…"))

        semanticSearchTask?.cancel()
        visualRecipe.isSearching = false
        isSemanticSearching = true
        semanticSearchTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled && self.libHandle === lib { self.isSemanticSearching = false } }
            let allowed: Set<String>? = await Task.detached(priority: .userInitiated) {
                preparedScope?.resolve()
            }.value
            guard !Task.isCancelled, self.libHandle === lib else { return }
            let hits = await self.vision.findMultiDimensionalSimilar(
                itemIdx: itemIdx,
                appState: self,
                weights: weights,
                allowedIds: allowed,
                limit: 60
            )
            guard !Task.isCancelled, self.libHandle === lib else { return }
            let safeHits = hits.filter { h in
                if let idx = self.itemIndex(forItemId: h.id), !self.isAIIndexingAllowed(itemIdx: idx) {
                    return false
                }
                return true
            }
            guard !safeHits.isEmpty else {
                self.showToast(TroveL10n.t("ai.toast.radar_no_hits", fallback: "未找到更多多维视觉相似素材"))
                return
            }
            let targetId = self.isAIIndexingAllowed(itemIdx: itemIdx) ? lib.itemId(itemIdx: itemIdx) : nil
            var scores: [String: Float] = [:]
            if let targetId { scores[targetId] = 1.0 }
            for h in safeHits { scores[h.id] = h.fusedScore }
            self.searchDSL.matchSources = SearchMatchSources(visual: "radar")
            self.semanticScoreById = scores
            self.activeWhitelistIds = (targetId.map { [$0] } ?? []) + safeHits.map(\.id)
            let nw = weights.normalized
            self.activeSimilarityBanner = TroveL10n.f(
                "ai.banner.radar_similar",
                fallback: "视觉雷达「%@」（语义%d%%·构图%d%%·配色%d%% · 共 %d 项）",
                name,
                Int((nw.semantic * 100).rounded()),
                Int((nw.composition * 100).rounded()),
                Int((nw.color * 100).rounded()),
                safeHits.count
            )
            self.activateRelevanceSort()
            self.runQueryAndLayout()
        }
    }

    /// Searches indexed video keyframes and returns hits with exact `timestampSeconds`.
    func searchVideoKeyframes(query: String, limit: Int = 256) async -> [VideoKeyframeHit] {
        guard let lib = libHandle, aiModels.isSemanticReady else { return [] }
        let preparedScope = prepareScopeAllowedQuery()
        let allowed: Set<String>? = await Task.detached(priority: .userInitiated) {
            preparedScope?.resolve()
        }.value
        guard libHandle === lib else { return [] }
        let rawHits = (try? await semanticEngine.searchVideoKeyframes(
            query: query,
            allowedIds: allowed,
            limit: limit,
            packId: aiModels.activeSemanticPackId
        )) ?? []
        return rawHits.filter { hit in
            if let idx = itemIndex(forItemId: hit.itemId), !isAIIndexingAllowed(itemIdx: idx) {
                return false
            }
            return true
        }
    }

    // MARK: - Positive/Negative Visual Recipe Search (`w₁·A + w₂·B - w₃·C`)

    /// Adds or updates a single asset reference in the per-window Visual Recipe builder.
    @discardableResult
    func addItemToVisualRecipe(itemIdx: UInt32, positive: Bool = true, defaultWeight: Float = 1.0) -> Bool {
        guard let lib = libHandle else { return false }
        guard !isItemHiddenInLockedVault(itemIdx: itemIdx) else {
            showLockedVaultBlockedToast()
            return false
        }
        guard isAIIndexingAllowed(itemIdx: itemIdx) else {
            showToast(
                TroveL10n.t("visual_recipe.toast.privacy_blocked", fallback: "该素材受隐私规则保护，未加入视觉配方"),
                severity: .warning
            )
            return false
        }
        guard let brief = lib.itemBrief(itemIdx: itemIdx), !brief.id.isEmpty else { return false }
        let signedWeight = positive ? abs(defaultWeight) : -abs(defaultWeight)
        let thumbPath = AICoreMLSupport.preferredLocalAssetPath(
            primary: lib.thumbPath(itemIdx: itemIdx),
            fallback: lib.originalPath(itemIdx: itemIdx),
            skipDataless: true
        )
        visualRecipe.upsertEntry(
            itemId: brief.id,
            itemIdx: itemIdx,
            displayName: brief.name.isEmpty ? brief.id : brief.name,
            thumbPath: thumbPath,
            weight: signedWeight
        )
        showToast(
            positive
                ? TroveL10n.f("visual_recipe.toast.added_pos", fallback: "已加入正向参考「%@」", brief.name)
                : TroveL10n.f("visual_recipe.toast.added_neg", fallback: "已加入负向排除「%@」", brief.name)
        )
        return true
    }

    /// Adds currently selected assets (up to 8) into the Visual Recipe builder as positive or negative terms.
    @discardableResult
    func addSelectedItemsToVisualRecipe(positive: Bool = true) -> Int {
        guard let lib = libHandle else { return 0 }
        let selected = orderedSelectedIndices()
        let targets = selected.isEmpty ? (primarySelectedIndex.map { [$0] } ?? []) : Array(selected.prefix(8))
        var added = 0
        for idx in targets {
            guard !isItemHiddenInLockedVault(itemIdx: idx),
                  isAIIndexingAllowed(itemIdx: idx),
                  let brief = lib.itemBrief(itemIdx: idx),
                  !brief.id.isEmpty
            else { continue }
            let thumbPath = AICoreMLSupport.preferredLocalAssetPath(
                primary: lib.thumbPath(itemIdx: idx),
                fallback: lib.originalPath(itemIdx: idx),
                skipDataless: true
            )
            visualRecipe.upsertEntry(
                itemId: brief.id,
                itemIdx: idx,
                displayName: brief.name.isEmpty ? brief.id : brief.name,
                thumbPath: thumbPath,
                weight: positive ? 1.0 : -0.8
            )
            added += 1
        }
        if added > 0 {
            showToast(
                positive
                    ? TroveL10n.f("visual_recipe.toast.added_batch_pos", fallback: "已将 %d 项加入视觉配方正向参考", added)
                    : TroveL10n.f("visual_recipe.toast.added_batch_neg", fallback: "已将 %d 项加入视觉配方负向排除", added)
            )
        }
        return added
    }

    /// Executes Positive/Negative Visual Recipe search (`w₁·A + w₂·B - w₃·C` + optional text overlay)
    /// directly via Rust `TroveVecIndexHandle.recipeSearch`.
    func runVisualRecipeSearch(
        terms: [VisualRecipeEntry]? = nil,
        textQuery: String? = nil,
        textWeight: Float? = nil,
        excludeInputs: Bool? = nil
    ) {
        guard let lib = libHandle else { return }
        guard aiModels.isSemanticReady else {
            showToast(TroveL10n.t("visual_recipe.toast.need_model", fallback: "请先在智能中心安装语义搜图模型"))
            openAIStudio(tab: .models)
            return
        }
        guard semanticEngine.indexedCount >= 2 else {
            showToast(TroveL10n.t("visual_recipe.toast.need_index", fallback: "请先在智能中心建立当前资源库的语义索引"))
            openAIStudio(tab: .overview)
            return
        }

        let store = visualRecipe
        let effectiveTerms = (terms ?? store.entries).filter { abs($0.weight) > 0.01 }
        let effectiveText = (textQuery ?? store.textOverlay).trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTextWeight = textWeight ?? store.textWeight
        let effectiveExclude = excludeInputs ?? store.excludeInputItems

        guard !effectiveTerms.isEmpty || !effectiveText.isEmpty else {
            showToast(TroveL10n.t("visual_recipe.toast.empty_recipe", fallback: "请至少添加一项正向/负向参考素材或输入文本叠加词"))
            return
        }

        // Filter out locked-vault / AI-restricted reference items before sending to Rust VecIndex
        var safeTerms: [(itemId: String, weight: Float)] = []
        safeTerms.reserveCapacity(effectiveTerms.count)
        for entry in effectiveTerms {
            guard let idx = itemIndex(forItemId: entry.itemId),
                  let brief = lib.itemBrief(itemIdx: idx), brief.id == entry.itemId, brief.isDeleted != true,
                  Self.isAIIndexingAllowed(brief: brief, restrictedAIFolderIds: restrictedAIFolderIds())
            else { continue }
            safeTerms.append((itemId: entry.itemId, weight: entry.weight))
        }
        guard !safeTerms.isEmpty || !effectiveText.isEmpty else {
            showToast(TroveL10n.t("visual_recipe.toast.privacy_blocked", fallback: "该素材受隐私规则保护，未加入视觉配方"), severity: .warning)
            return
        }

        let preparedScope = prepareScopeAllowedQuery()
        let sens = semanticSensitivity
        let packId = aiModels.activeSemanticPackId
        let formulaText = store.formulaSummary

        semanticSearchTask?.cancel()
        isSemanticSearching = true
        store.isSearching = true

        semanticSearchTask = Task { [weak self] in
            guard let self else { return }
            let t0 = CFAbsoluteTimeGetCurrent()
            let allowed: Set<String>? = await Task.detached(priority: .userInitiated) {
                preparedScope?.resolve()
            }.value
            guard !Task.isCancelled, self.libHandle === lib else { return }

            do {
                let output = try await self.semanticEngine.recipeSearch(
                    terms: safeTerms,
                    textQuery: effectiveText,
                    textWeight: effectiveTextWeight,
                    excludeTermIds: effectiveExclude,
                    allowedIds: allowed,
                    lexicalRankedIds: nil,
                    sensitivity: sens,
                    packId: packId
                )
                guard !Task.isCancelled, self.libHandle === lib else { return }
                self.isSemanticSearching = false
                store.isSearching = false
                store.lastMissingCount = output.missingItemIds.count
                self.semanticLatencyMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

                var ids: [String] = []
                var scores: [String: Float] = [:]
                for h in output.hits {
                    if self.isItemHiddenInLockedVault(itemId: h.id) { continue }
                    if let idx = self.itemIndex(forItemId: h.id), !self.isAIIndexingAllowed(itemIdx: idx) {
                        continue
                    }
                    ids.append(h.id)
                    scores[h.id] = h.probability
                }
                store.lastResultCount = ids.count

                if ids.isEmpty {
                    if !output.missingItemIds.isEmpty {
                        self.showToast(
                            TroveL10n.f(
                                "visual_recipe.toast.missing_vectors",
                                fallback: "配方中 %d 项参考素材尚未建立语义向量，请先更新语义索引",
                                output.missingItemIds.count
                            ),
                            severity: .warning
                        )
                    } else {
                        self.showToast(TroveL10n.t("visual_recipe.toast.no_hits", fallback: "未找到符合当前视觉配方的匹配素材"))
                    }
                    return
                }

                if self.scope == .people || self.scope == .moodboards {
                    self.setScope(.all)
                }
                self.searchDSL.matchSources = SearchMatchSources(visual: "recipe")
                self.semanticScoreById = scores
                self.searchDSL.isSemanticResultTruncated = (output.hits.count >= sens.maxResults || ids.count >= sens.maxResults)
                self.activeWhitelistIds = ids
                self.activeSimilarityBanner = TroveL10n.f(
                    "visual_recipe.banner",
                    fallback: "视觉配方 %@（共 %lld 项）",
                    formulaText.isEmpty ? "Recipe" : formulaText,
                    ids.count
                )
                self.activateRelevanceSort()
                self.runQueryAndLayout()

                if !output.missingItemIds.isEmpty {
                    self.showToast(
                        TroveL10n.f(
                            "visual_recipe.toast.partial_missing",
                            fallback: "已命中 %d 项（配方中 %d 项参考图尚未编码向量，已自动跳过）",
                            ids.count,
                            output.missingItemIds.count
                        ),
                        severity: .info
                    )
                }
            } catch {
                guard !Task.isCancelled, self.libHandle === lib else { return }
                self.isSemanticSearching = false
                self.searchDSL.isSemanticResultTruncated = false
                store.isSearching = false
                self.showToast(
                    TroveL10n.f("visual_recipe.toast.failed", fallback: "视觉配方检索失败：%@", error.localizedDescription),
                    severity: .error
                )
            }
        }
    }

    // MARK: - AIGC Lineage Reconciliation (`aigc_links.reconcile`)

    /// Reconciles AIGC lineage edges (`prompt_output`, `workflow_output`, `model_sample`) in SQLite.
    @discardableResult
    func reconcileAIGCLinks(
        assetIds: [String]? = nil,
        dryRun: Bool = false,
        showToast: Bool = true
    ) async -> AIGCLinksReconcileResult? {
        guard let lib = libHandle else { return nil }
        guard libraryKind != .eagleLegacy else {
            if showToast {
                self.showToast(TroveL10n.t("aistudio.aigc.sqlite_only", fallback: "当前为旧版 Eagle 资源库，仅 .trovelib / 原位库支持 SQLite 血缘对账"))
            }
            return nil
        }
        if !dryRun && !isWritable {
            if showToast {
                self.showToast(readOnlyReasonMessage, severity: .warning)
            }
            return nil
        }
        let result: AIGCLinksReconcileResult? = await Task.detached(priority: .utility) {
            lib.reconcileAIGCLinks(assetIds: assetIds, dryRun: dryRun)
        }.value
        guard libHandle === lib else { return result }
        if let result {
            if showToast {
                if result.created > 0 {
                    self.showToast(
                        TroveL10n.f(
                            "aistudio.aigc.reconcile_done",
                            fallback: "AIGC 血缘对账完成：新建 %d 条链接（已跳过 %d 条）",
                            result.created,
                            result.skipped
                        ),
                        severity: .success
                    )
                } else {
                    self.showToast(
                        TroveL10n.f(
                            "aistudio.aigc.reconcile_none",
                            fallback: "AIGC 血缘对账完成：所有血缘链接均为最新（已跳过 %d 条）",
                            result.skipped
                        )
                    )
                }
            }
        } else if showToast {
            self.showToast(TroveL10n.t("aistudio.aigc.reconcile_failed", fallback: "AIGC 血缘对账未返回有效结果"), severity: .warning)
        }
        return result
    }
}
