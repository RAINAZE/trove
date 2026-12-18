import AppKit
import Foundation

extension AppState {
    // MARK: - Contract B (W2/W9): Unified Active Filter Chip Count, W10 Culling & W9 DSL Smart Folder Serialization

    var activeFilterChipCount: Int {
        var count = filters.activeCount
        if hasActiveSemanticExclusion {
            count += 1
        }
        count += searchDSL.harmonyColorHexes.count
        if cloudFilterMode != .all {
            count += 1
        }
        return count + activeLensFilterTokens.count
    }

    var activeLensFilterTokens: [String] {
        switch lensState.resolvedLens {
        case .videoWall: return videoLensState.filters.queryTokens
        case .fontTryoutWall: return fontLensState.filters.queryTokens
        default: return []
        }
    }

    /// Clear the controls for the current view together. The caller updates the query once,
    /// after any associated search field edits.
    func resetActiveFilters() {
        filters.clear()
        searchDSL.clearHarmonyColors()
        if hasActiveSemanticExclusion { clearSemanticExclusion(runQuery: false) }
        if cloudFilterMode != .all { cloudFilterMode = .all }
        switch lensState.resolvedLens {
        case .videoWall: videoLensState.resetFilters(notify: false)
        case .fontTryoutWall: fontLensState.resetFilters()
        default: break
        }
    }

    var cullAdvance: CullAdvanceMode {
        let mode = searchDSL.cullAdvance
        return mode == .off && NSEvent.modifierFlags.contains(.capsLock) ? .rating : mode
    }

    /// Walk the smaller side of the intersection without rebuilding the library ID map.
    private func forEachQueryFlag(
        _ query: TroveQueryHandle, library lib: TroveLibraryHandle,
        visit: (UInt32, Int, Int) -> Void
    ) {
        let flags = extendedMeta.allTriageFlagsRaw
        guard !flags.isEmpty else { return }
        let count = query.total
        let mapping = mediaPipeline?.itemMapping(for: lib, revision: lib.rev)
        if count <= flags.count || (mapping == nil && count <= 25_000) {
            for position in 0..<count {
                guard let idx = query.itemIdx(at: position) else { continue }
                let id: String?
                if let ids = mapping?.ids, ids.indices.contains(Int(idx)) {
                    id = ids[Int(idx)]
                } else {
                    id = lib.itemId(itemIdx: idx)
                }
                if let id, let flag = flags[id] { visit(idx, position, flag) }
            }
        } else {
            let indices = mapping?.indices ?? itemIndexMap(for: lib)
            for (id, flag) in flags {
                if let idx = indices[id], let position = query.pos(for: idx) {
                    visit(idx, position, flag)
                }
            }
        }
    }

    func activeQueryTriageCounts() -> (total: Int, picks: Int, rejects: Int, untriaged: Int) {
        guard let query = queryHandle, let lib = libHandle else { return (0, 0, 0, 0) }
        let total = query.total
        var picks = 0
        var rejects = 0
        forEachQueryFlag(query, library: lib) { _, _, flag in
            if flag == TriageFlag.pick.rawValue { picks += 1 }
            if flag == TriageFlag.reject.rawValue { rejects += 1 }
        }
        return (total, picks, rejects, total - picks - rejects)
    }

    /// Selects all rejected assets visible in the active query and triggers the safe `moveSelectedToTrash()` flow
    /// (strictly preserving In-Place confirmation / hide-vs-trash guarantees).
    func selectAndTrashRejectedInActiveQuery() {
        guard let qh = queryHandle, let lib = libHandle else { return }
        guard isWritable else {
            showToast(readOnlyReasonMessage, severity: .warning)
            return
        }
        var rejectedIndices: Set<UInt32> = []
        var firstIdx: UInt32?
        var firstPosition = Int.max
        forEachQueryFlag(qh, library: lib) { idx, position, flag in
            guard flag == TriageFlag.reject.rawValue else { return }
            rejectedIndices.insert(idx)
            if position < firstPosition {
                firstPosition = position
                firstIdx = idx
            }
        }
        guard !rejectedIndices.isEmpty else {
            showToast(TroveL10n.t("cull.toast.no_rejects", fallback: "当前视图中没有已标记「淘汰」的素材"), severity: .info)
            return
        }
        setSelection(rejectedIndices, primary: firstIdx)
        moveSelectedToTrash()
    }

    /// The editor and the save action use the same set of persistable rules.
    func currentSmartFolderConditions() -> (groups: [[String: Any]], skipped: [String]) {
        var fields = filters.smartFolderFields(
            activeVideoLens: lensState.resolvedLens == .videoWall ? videoLensState.filters : nil,
            activeFontLens: lensState.resolvedLens == .fontTryoutWall ? fontLensState.filters : nil
        )
        if !searchDSL.harmonyColorHexes.isEmpty { fields["harmony"] = searchDSL.harmonyColorHexes }
        let tokens = Self.parseSearchDSLTokens(effectiveSemanticQueryText)
        if !tokens.isEmpty {
            fields["tokens"] = tokens.map { token -> [String: Any] in
                var chip: [String: Any] = [
                    "raw": token.rawText, "field": token.field, "op": token.op,
                    "negative": token.isNegated, "value": token.value
                ]
                if token.field == "folder" {
                    chip["folderId"] = flatFolders.first { $0.name.caseInsensitiveCompare(token.value) == .orderedSame }?.id
                }
                return chip
            }
        }
        var compiled = FFIJSON.smartFolderConditions(fields)
        if filters.peopleQuery != nil { compiled.skipped.append(PeopleText.t("find.title")) }
        return compiled
    }

    // MARK: - Sort & Display Options (Single SSoT via `displayOptions`)

    func setSort(field: SortField, direction: SortDirection? = nil) {
        videoShuffleSeed = nil
        watchSortOverride = nil
        if let direction {
            sortField = field
            sortDirection = direction
        } else if sortField == field {
            if field == .random {
                randSeed &+= 0x9E37_79B9
            } else {
                sortDirection = sortDirection == .desc ? .asc : .desc
            }
        } else {
            sortField = field
            sortDirection = (field == .name || field == .ext || field == .color) ? .asc : .desc
        }
        runQueryAndLayout()
    }

    func setWatchSort(_ override: WatchSortOverride, direction: SortDirection? = nil) {
        videoShuffleSeed = nil
        if let direction {
            watchSortOverride = override
            sortDirection = direction
        } else if watchSortOverride == override {
            sortDirection = sortDirection == .desc ? .asc : .desc
        } else {
            watchSortOverride = override
            sortDirection = .desc
        }
        runQueryAndLayout()
    }

    func shuffleRandomSort() {
        videoShuffleSeed = nil
        watchSortOverride = nil
        sortField = .random
        randSeed &+= 0x9E37_79B9_7F4A
        runQueryAndLayout()
    }

    func saveDisplayOptionsIfAllowed() {
        guard shouldPersistUserPreferences else { return }
        displayOptionsSaveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.displayOptionsSaveWorkItem = nil
            if self.shouldPersistUserPreferences {
                self.displayOptions.save()
            }
        }
        displayOptionsSaveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func flushDisplayOptionsSync() {
        guard let work = displayOptionsSaveWorkItem else { return }
        work.cancel()
        displayOptionsSaveWorkItem = nil
        if shouldPersistUserPreferences {
            displayOptions.save()
        }
    }

    /// Ensures `lensState` tracks the active library key & persistence flag so per-scope lens
    /// overrides stay strictly isolated per library and never write UserDefaults in verify mode.
    func syncLensLibraryContextIfNeeded() {
        lensState.shouldPersistPreferences = shouldPersistUserPreferences
        let nextKey: String
        if !extendedMeta.currentLibraryKey.isEmpty {
            nextKey = extendedMeta.currentLibraryKey
        } else if !libraryPath.isEmpty {
            nextKey = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
        } else {
            nextKey = ""
        }
        guard lensState.activeLibraryKey != nextKey else { return }
        let prevResolved = lensState.resolvedLens
        lensState.applyScopeChange(scope, fallbackLayoutMode: layoutMode, libraryKey: nextKey)
        releaseLensCachesIfExited(from: prevResolved, to: lensState.resolvedLens)
    }

    func releaseLensCachesIfExited(from prevResolved: WorkspaceLens, to nextResolved: WorkspaceLens) {
        if prevResolved == .fontTryoutWall && nextResolved != .fontTryoutWall {
            wallView?.releaseFontLiveWallCache()
        }
        if prevResolved == .lutFilterWall && nextResolved != .lutFilterWall {
            lutLensState.releaseAll()
        }
        if prevResolved == .videoWall && nextResolved != .videoWall {
            wallView?.releaseVideoFilmstripCache()
        }
    }

    func setLayoutMode(_ mode: WallLayoutMode) {
        syncLensLibraryContextIfNeeded()
        let prevResolved = lensState.resolvedLens
        let isOverridingWallLens: Bool = {
            switch prevResolved {
            case .listTable, .audioStrip, .fontTryoutWall, .typoReadGrid, .lutFilterWall:
                return true
            case .videoWall:
                return videoLensState.displayMode == .filmstrip
            case .autoAdaptive, .mixedWall:
                return false
            }
        }()
        let needsLensSync: Bool = (mode == .list)
            ? (prevResolved != .listTable)
            : isOverridingWallLens
        if displayOptions.layoutMode == mode && !needsLensSync { return }

        pendingScrollAnchor = captureActiveScrollAnchor()
        workbench.fittedColumns = 0
        displayOptions.layoutMode = mode
        saveDisplayOptionsIfAllowed()

        let hasRecommendedDomainLens = WorkspaceLensState.recommendedLens(for: scope) != nil
        if mode == .list {
            if lensState.activeLens == .autoAdaptive && !hasRecommendedDomainLens {
                lensState.resolve(for: scope, fallbackLayoutMode: .list)
            } else if prevResolved != .listTable || lensState.activeLens != .listTable {
                lensState.setLens(
                    .listTable,
                    for: scope,
                    fallbackLayoutMode: .list,
                    persist: shouldPersistUserPreferences
                )
            }
        } else if isOverridingWallLens {
            if lensState.activeLens == .autoAdaptive && !hasRecommendedDomainLens {
                lensState.resolve(for: scope, fallbackLayoutMode: mode)
            } else {
                lensState.setLens(
                    .mixedWall,
                    for: scope,
                    fallbackLayoutMode: mode,
                    persist: shouldPersistUserPreferences
                )
            }
        } else if lensState.activeLens == .autoAdaptive {
            lensState.resolve(for: scope, fallbackLayoutMode: mode)
        }

        let nextResolved = lensState.resolvedLens
        releaseLensCachesIfExited(from: prevResolved, to: nextResolved)
        let fontFilterChanged = fontLensState.hasActiveFontFilters
            && (prevResolved == .fontTryoutWall || nextResolved == .fontTryoutWall)
        let videoFilterChanged = videoLensState.isAnyFilterActive
            && (prevResolved == .videoWall || nextResolved == .videoWall)
        if fontFilterChanged || videoFilterChanged {
            runQueryAndLayout()
        } else {
            recomputeLayoutOnly()
        }
    }

    private func applyCardWidth(_ w: Float, force: Bool) {
        let clamped = min(2600.0, max(16.0, w))
        if !force && abs(clamped - cardWidth) < 0.5 { return }
        pendingScrollAnchor = wallView?.captureScrollAnchor()
        workbench.fittedColumns = 0
        displayOptions.cardWidth = Double(clamped)
        saveDisplayOptionsIfAllowed()
        recomputeLayoutOnly()
    }

    func setCardWidth(_ w: Float) {
        applyCardWidth(w, force: false)
    }

    func commitCardWidth(_ w: Float) {
        applyCardWidth(w, force: true)
    }

    func setShowCaptions(_ show: Bool) {
        if displayOptions.showCaptions == show { return }
        pendingScrollAnchor = wallView?.captureScrollAnchor()
        displayOptions.showCaptions = show
        saveDisplayOptionsIfAllowed()
        recomputeLayoutOnly()
    }

    func setGridFitMode(_ mode: GridFitMode) {
        if displayOptions.fitMode == mode { return }
        displayOptions.fitMode = mode
        saveDisplayOptionsIfAllowed()
        wallView?.requestRender()
    }

    func updateDisplayOptions(_ next: CanvasDisplayOptions, relayout: Bool) {
        if next.cardWidth != displayOptions.cardWidth || next.layoutMode != layoutMode {
            workbench.fittedColumns = 0
        }
        displayOptions = next
        saveDisplayOptionsIfAllowed()
        mediaPipeline?.enableHDRDecode = (next.hdrDisplayMode != .sdrReference)
        wallView?.hdrDisplayMode = next.hdrDisplayMode
        wallView?.enableHoverLivePlayback = next.enableHoverLivePlayback
        if relayout {
            pendingScrollAnchor = wallView?.captureScrollAnchor()
            recomputeLayoutOnly()
        } else {
            wallView?.requestRender()
        }
    }

    func toggleGroupCollapse(_ key: String) {
        if collapsedGroupKeys.contains(key) {
            collapsedGroupKeys.remove(key)
        } else {
            collapsedGroupKeys.insert(key)
        }
        pendingScrollAnchor = wallView?.captureScrollAnchor()
        recomputeLayoutOnly()
    }

    func commitViewportWidthSettled(_ w: Float) {
        let clamped = max(240.0, w)
        if abs(clamped - viewportWidth) > 1.5 || layoutHandle == nil {
            pendingScrollAnchor = wallView?.captureScrollAnchor()
            viewportWidth = clamped
            recomputeLayoutOnly()
        }
    }

    func commitZoomLayout(_ layout: TroveLayoutHandle, cardWidth cw: Float, scrollY: Float) {
        let clamped = min(2600.0, max(16.0, cw))
        workbench.fittedColumns = 0
        displayOptions.cardWidth = Double(clamped)
        saveDisplayOptionsIfAllowed()
        layoutHandle = layout
        layoutCols = layout.cols
        pendingScrollAnchor = nil
        wallView?.applyCommittedZoomLayout(layout, cardWidth: clamped, scrollY: scrollY)
        layoutRevision &+= 1
    }

    func commitViewportWidthOnly(_ w: Float, layout: TroveLayoutHandle?, scrollY: Float) {
        let clamped = max(240.0, w)
        viewportWidth = clamped
        if let layout {
            layoutHandle = layout
            layoutCols = layout.cols
            pendingScrollAnchor = nil
            wallView?.applyCommittedZoomLayout(layout, cardWidth: cardWidth, scrollY: scrollY)
            layoutRevision &+= 1
        } else {
            commitViewportWidthSettled(clamped)
        }
    }

    // MARK: - Dirty-Gated View Metadata Sync & Direct Layout Compute

    @discardableResult
    func syncViewMetaToRust(force: Bool = false) -> UInt64 {
        guard let lib = libHandle else { return 0 }
        let key = ViewMetaSyncKey(
            libPtr: lib.ptr,
            metaRevision: extendedMeta.revision,
            collapsedGroups: collapsedGroupKeys,
            collapseStacks: displayOptions.collapseStacks
        )
        if !force && lastSyncedViewMetaKey == key {
            return 0
        }
        lastSyncedViewMetaKey = key
        let stackPayload = extendedMeta.stackLayoutPayload(collapseEnabled: displayOptions.collapseStacks)
        return lib.setViewMeta(
            collapsedGroups: Array(collapsedGroupKeys),
            stackCounts: stackPayload.counts,
            hiddenStackMembers: stackPayload.hidden,
            triageFlags: extendedMeta.allTriageFlagsRaw
        )
    }

    func computeLayoutDirect(viewportWidth vw: Float, cardWidth cw: Float, fittedColumns: UInt8 = 0) -> TroveLayoutHandle? {
        guard let lib = libHandle, let qh = queryHandle, effectiveLayoutModeRaw != WallLayoutMode.list.rawValue else { return nil }
        syncViewMetaToRust()
        let metrics = MetalWallHostView.effectiveLayoutMetrics(
            viewportWidth: vw,
            cardWidth: cw,
            baseGapX: Float(displayOptions.gapX),
            baseGapY: Float(displayOptions.gapY),
            baseCaptionH: displayOptions.captionHeight
        )
        return lib.computeLayoutV4(
            query: qh,
            viewportWidth: vw,
            cardWidth: cw,
            gapX: metrics.gapX,
            gapY: metrics.gapY,
            captionHeight: metrics.captionHeight,
            padX: metrics.padX,
            padTop: 14.0,
            padBottom: 24.0,
            sectionHeaderHeight: 34.0,
            mode: layoutMode,
            groupBy: displayOptions.groupBy,
            modeRawOverride: effectiveLayoutModeRaw,
            lensFlags: effectiveLayoutLensFlags,
            fittedColumns: fittedColumns
        )
    }

    func computeRungsDirect(viewportWidth vw: Float, colsList: [Int]) -> [Int: TroveLayoutHandle] {
        guard let lib = libHandle, let qh = queryHandle, effectiveLayoutModeRaw != WallLayoutMode.list.rawValue, !colsList.isEmpty else { return [:] }
        syncViewMetaToRust()
        let gx = Float(displayOptions.gapX)
        let gy = Float(displayOptions.gapY)
        let capH = displayOptions.captionHeight
        var specs: [(cols: Int, cardWidth: Float, gapX: Float, gapY: Float, captionHeight: Float, padX: Float)] = []
        specs.reserveCapacity(colsList.count)
        for c in colsList {
            let cw = MetalWallHostView.cardWidthForExactCols(c, vw: vw, gx: gx)
            let m = MetalWallHostView.effectiveLayoutMetrics(
                viewportWidth: vw, cardWidth: cw,
                baseGapX: gx, baseGapY: gy, baseCaptionH: capH
            )
            specs.append((cols: c, cardWidth: cw, gapX: m.gapX, gapY: m.gapY, captionHeight: m.captionHeight, padX: m.padX))
        }
        return lib.computeRungsV4(
            query: qh,
            viewportWidth: vw,
            specs: specs,
            padTop: 14.0,
            padBottom: 24.0,
            sectionHeaderHeight: 34.0,
            mode: layoutMode,
            groupBy: displayOptions.groupBy,
            modeRawOverride: effectiveLayoutModeRaw,
            lensFlags: effectiveLayoutLensFlags
        )
    }

    // MARK: - Inbox Count & Tag Ontology Query Helpers

    static let unratedConditionGroup: [String: Any] = [
        "match": "AND",
        "rules": [[
            "property": "rating",
            "method": "equal",
            "value": "none",
        ]],
    ]

    static let hasAIPromptConditionGroup: [String: Any] = [
        "match": "OR",
        "rules": [
            ["property": "prompt", "method": "not-empty"],
            ["property": "generator", "method": "not-empty"],
            ["property": "model", "method": "not-empty"],
            ["property": "sampler", "method": "not-empty"],
            ["property": "seed", "method": "not-empty"],
            ["property": "lora", "method": "not-empty"],
            ["property": "steps", "method": ">", "value": [0, 0]],
            ["property": "cfgScale", "method": ">", "value": [0, 0]],
        ],
    ]

    private static let unratedConditionJSON: String =
        #"[{"match":"AND","rules":[{"property":"rating","method":"equal","value":"none"}]}]"#

    private static let knownQueryFilterFields: Set<String> = [
        "tag", "ext", "type", "name", "url", "annotation", "comments", "folder", "person",
        "domain", "rep", "representation", "subtype", "trait", "has", "is", "compound", "members",
        "font", "license", "cjk", "fontstyle",
        "lang", "pages", "site",
        "bpm", "key", "ucs", "lufs",
        "fps", "codec", "ratio", "res", "bitrate", "hasaudio", "silent", "mute", "log", "markers", "bookmarks", "duration",
        "unwatched", "watched", "playcount", "lastviewed",
        "pbr", "tris", "triangles", "arch",
        "star", "w", "h", "px", "size", "btime", "mtime", "createtime", "timestamp", "taken", "date", "after", "before", "created", "modified", "in",
        "color", "triage",
        "prompt", "model", "generator", "lora", "seed", "sampler", "steps", "cfg",
        "camera", "cam", "lens", "iso", "aperture", "focal", "focallength", "shutter",
        // v0.9.5 DSL v3 AI Quality / VLM / Graph / Revisions / C2PA
        "aesthetic", "sharp", "blur", "vlm", "style", "lighting", "mood",
        "link", "revs", "rev", "revisions", "c2pa",
    ]

    private var triagedItemIds: [String] {
        extendedMeta.allTriageFlagsRaw.compactMap { $0.value != TriageFlag.none.rawValue ? $0.key : nil }
    }

    /// Computes `.inbox` count: unfiled (`folders.isEmpty`) AND unrated (`star == 0`) AND untriaged (`triage == .none`).
    func computeInboxCount(unfiledCount currentUnfiled: Int) -> Int {
        guard let lib = libHandle, currentUnfiled > 0 else { return 0 }
        let usesRustTriage = extendedMeta.isSQLiteBacked
        return lib.runQueryV2(
            q: usesRustTriage ? "triage:none" : nil,
            sort: "__count_only__",
            idBlacklist: usesRustTriage ? nil : triagedItemIds,
            conditionsJSON: Self.unratedConditionJSON,
            unfiled: true
        )?.total ?? currentUnfiled
    }

    func recomputeInboxCount() {
        let next = computeInboxCount(unfiledCount: unfiledCount)
        if inboxCount != next { inboxCount = next }
    }

    /// These are internal candidates. The final scoped query applies the vault exclusions
    /// after merging text, expanded tags and shadow tags.
    private func collectItemIds(from query: TroveQueryHandle, lib: TroveLibraryHandle, into out: inout Set<String>) {
        let reader = OrderedItemIDs(library: lib, hidden: [], pipeline: mediaPipeline)
        if let ids = reader.read(query) { out.formUnion(ids) }
    }

    private func resolveExpandedTagItemIds(
        terms: [String],
        shadowHits: [String],
        lib: TroveLibraryHandle,
        includeDeleted: Bool,
        deletedOnly: Bool
    ) -> Set<String> {
        var matchedIds = Set<String>(shadowHits)
        var uniqueTerms: [String] = []
        var seenLow = Set<String>()
        uniqueTerms.reserveCapacity(terms.count)
        for term in terms {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            let low = trimmed.lowercased()
            if !low.isEmpty && seenLow.insert(low).inserted {
                uniqueTerms.append(trimmed)
            }
        }
        guard !uniqueTerms.isEmpty else { return matchedIds }
        for term in uniqueTerms {
            if let subQ = lib.runQueryV2(
                tag: term,
                sort: "btime_desc",
                includeDeleted: includeDeleted,
                deletedOnly: deletedOnly
            ) {
                collectItemIds(from: subQ, lib: lib, into: &matchedIds)
            }
        }
        return matchedIds
    }

    private static func splitSearchTokens(_ q: String) -> [String] {
        var out: [String] = []
        var buf = ""
        var quoted = false
        for ch in q {
            if ch == "\"" {
                quoted.toggle()
            } else if ch.isWhitespace && !quoted {
                if !buf.isEmpty {
                    out.append(buf)
                    buf.removeAll(keepingCapacity: true)
                }
            } else {
                buf.append(ch)
            }
        }
        if !buf.isEmpty {
            out.append(buf)
        }
        return out
    }

    static func quoteQueryValue(_ val: String) -> String {
        let sanitized = val.replacingOccurrences(of: "\"", with: "")
        let needsQuote = sanitized.contains { $0.isWhitespace || $0 == "(" || $0 == ")" }
        return needsQuote ? "\"\(sanitized)\"" : sanitized
    }

    private struct ParsedFilterToken {
        let negatedPrefix: Bool
        let field: String
        let op: String
        let value: String
    }

    private static func parseFilterToken(_ tok: String) -> ParsedFilterToken? {
        var s = Substring(tok)
        var negPrefix = false
        if s.hasPrefix("-") {
            negPrefix = true
            s = s.dropFirst()
        }
        if s.hasPrefix("#") {
            let val = String(s.dropFirst())
            guard !val.isEmpty else { return nil }
            return ParsedFilterToken(negatedPrefix: negPrefix, field: "tag", op: ":", value: val)
        }
        if s.hasPrefix("@") {
            let val = String(s.dropFirst())
            guard !val.isEmpty else { return nil }
            return ParsedFilterToken(negatedPrefix: negPrefix, field: "person", op: ":", value: val)
        }
        var idx = s.startIndex
        while idx < s.endIndex && s[idx].isASCII && s[idx].isLetter {
            idx = s.index(after: idx)
        }
        guard idx > s.startIndex else { return nil }
        let field = s[s.startIndex..<idx].lowercased()
        guard knownQueryFilterFields.contains(field) else { return nil }
        var rest = s[idx...]
        while let first = rest.first, first.isWhitespace {
            rest = rest.dropFirst()
        }
        let ops = [">=", "<=", "!=", ">", "<", "=", ":"]
        guard let op = ops.first(where: { rest.hasPrefix($0) }) else { return nil }
        rest = rest.dropFirst(op.count)
        while let first = rest.first, first.isWhitespace {
            rest = rest.dropFirst()
        }
        let value = String(rest)
        guard !value.isEmpty else { return nil }
        return ParsedFilterToken(negatedPrefix: negPrefix, field: field, op: op, value: value)
    }

    // MARK: - v0.9.5 Hybrid Capsule DSL Token Engine & Recent Searches (Last 8 per Library)

    struct SearchDSLChipToken: Identifiable, Equatable, Hashable, Sendable {
        let index: Int
        let rawText: String
        let isNegated: Bool
        let field: String
        let op: String
        let value: String
        let isStructuredOrNegated: Bool

        var id: String { "\(index):\(rawText)" }

        var displayLabel: String {
            if field == "#" {
                return (isNegated ? "-#" : "#") + value
            }
            if field == "@" {
                return (isNegated ? "-@" : "@") + value
            }
            if !field.isEmpty {
                return "\(isNegated ? "-" : "")\(field)\(op)\(value)"
            }
            return isNegated ? "-\(value)" : value
        }
    }

    /// Splits a query string preserving quoted segments intact (including quotes) for lossless token editing.
    static func splitSearchRawTokensPreservingQuotes(_ q: String) -> [String] {
        var out: [String] = []
        var buf = ""
        var quoted = false
        for ch in q {
            if ch == "\"" {
                quoted.toggle()
                buf.append(ch)
            } else if ch.isWhitespace && !quoted {
                if !buf.isEmpty {
                    out.append(buf)
                    buf.removeAll(keepingCapacity: true)
                }
            } else {
                buf.append(ch)
            }
        }
        if !buf.isEmpty {
            out.append(buf)
        }
        return out
    }

    static func parseSearchDSLTokens(_ q: String) -> [SearchDSLChipToken] {
        let rawTokens = splitSearchRawTokensPreservingQuotes(q)
        var out: [SearchDSLChipToken] = []
        out.reserveCapacity(rawTokens.count)
        for (i, raw) in rawTokens.enumerated() {
            let unquoted = raw.replacingOccurrences(of: "\"", with: "")
            var sub = Substring(unquoted)
            var neg = false
            if sub.hasPrefix("-") && sub.count > 1 {
                neg = true
                sub = sub.dropFirst()
            }
            if sub.hasPrefix("#") && sub.count > 1 {
                out.append(SearchDSLChipToken(
                    index: i,
                    rawText: raw,
                    isNegated: neg,
                    field: "#",
                    op: "",
                    value: String(sub.dropFirst()),
                    isStructuredOrNegated: true
                ))
                continue
            }
            if sub.hasPrefix("@") && sub.count > 1 {
                out.append(SearchDSLChipToken(
                    index: i,
                    rawText: raw,
                    isNegated: neg,
                    field: "@",
                    op: "",
                    value: String(sub.dropFirst()),
                    isStructuredOrNegated: true
                ))
                continue
            }
            var idx = sub.startIndex
            while idx < sub.endIndex && sub[idx].isASCII
                && (sub[idx].isLetter || (idx > sub.startIndex && sub[idx].isNumber)) {
                idx = sub.index(after: idx)
            }
            if idx > sub.startIndex {
                let field = String(sub[sub.startIndex..<idx]).lowercased()
                let rest = sub[idx...]
                let ops = [">=", "<=", "!=", ">", "<", "=", ":"]
                if let op = ops.first(where: { rest.hasPrefix($0) }) {
                    let val = String(rest.dropFirst(op.count))
                    if !val.isEmpty {
                        out.append(SearchDSLChipToken(
                            index: i,
                            rawText: raw,
                            isNegated: neg || op == "!=",
                            field: field,
                            op: op,
                            value: val,
                            isStructuredOrNegated: true
                        ))
                        continue
                    }
                }
            }
            out.append(SearchDSLChipToken(
                index: i,
                rawText: raw,
                isNegated: neg,
                field: "",
                op: "",
                value: String(sub),
                isStructuredOrNegated: neg
            ))
        }
        return out
    }

    /// Click a capsule chip to toggle between inclusion and exclusion (`key:v` <-> `-key:v`, `k!=v` <-> `k:v`, `-word` <-> `word`).
    static func togglingSearchToken(at index: Int, in query: String) -> String {
        var rawTokens = splitSearchRawTokensPreservingQuotes(query)
        guard index >= 0, index < rawTokens.count else { return query }
        let tok = rawTokens[index]
        if tok.hasPrefix("-") {
            rawTokens[index] = String(tok.dropFirst())
        } else if let range = tok.range(of: "!=") {
            var mutated = tok
            mutated.replaceSubrange(range, with: ":")
            rawTokens[index] = mutated
        } else {
            rawTokens[index] = "-" + tok
        }
        return rawTokens.joined(separator: " ")
    }

    static func removingSearchToken(at index: Int, in query: String) -> String {
        var rawTokens = splitSearchRawTokensPreservingQuotes(query)
        guard index >= 0, index < rawTokens.count else { return query }
        rawTokens.remove(at: index)
        return rawTokens.joined(separator: " ")
    }

    /// Inserts a DSL snippet or replaces the trailing incomplete token being typed by the user.
    static func applyingDSLToken(_ tokenText: String, to query: String, replacingTrailingPartial: Bool = true) -> String {
        let trimmedNew = tokenText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNew.isEmpty else { return query }
        let endsWithWhitespace = query.last?.isWhitespace ?? false
        var tokens = splitSearchRawTokensPreservingQuotes(query)
        if replacingTrailingPartial && !endsWithWhitespace && !tokens.isEmpty {
            tokens[tokens.count - 1] = trimmedNew
        } else {
            tokens.append(trimmedNew)
        }
        let needsTrailingSpace = !trimmedNew.hasSuffix(":") && !trimmedNew.hasSuffix(">=") && !trimmedNew.hasSuffix("<=") && !trimmedNew.hasSuffix("=")
        return tokens.joined(separator: " ") + (needsTrailingSpace ? " " : "")
    }

    private static let maxRecentSearchesPerLibrary = 8

    private var recentSearchesDefaultsKey: String? {
        let key: String
        if !extendedMeta.currentLibraryKey.isEmpty {
            key = extendedMeta.currentLibraryKey
        } else if !libraryPath.isEmpty {
            key = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
        } else {
            return nil
        }
        return "trove.search.recent.\(key)"
    }

    func loadRecentSearchesForCurrentLibrary() {
        guard let udKey = recentSearchesDefaultsKey,
              let saved = UserDefaults.standard.stringArray(forKey: udKey)
        else {
            if !recentSearches.isEmpty { recentSearches = [] }
            return
        }
        let cleaned = Array(saved.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.prefix(Self.maxRecentSearchesPerLibrary))
        if recentSearches != cleaned {
            recentSearches = cleaned
        }
    }

    func recordRecentSearch(_ raw: String) {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 240 else { return }
        var next = recentSearches.filter { $0.caseInsensitiveCompare(clean) != .orderedSame }
        next.insert(clean, at: 0)
        if next.count > Self.maxRecentSearchesPerLibrary {
            next = Array(next.prefix(Self.maxRecentSearchesPerLibrary))
        }
        if recentSearches != next {
            recentSearches = next
        }
        if shouldPersistUserPreferences, let udKey = recentSearchesDefaultsKey {
            UserDefaults.standard.set(next, forKey: udKey)
        }
    }

    func removeRecentSearch(_ query: String) {
        recentSearches.removeAll { $0 == query }
        if shouldPersistUserPreferences, let udKey = recentSearchesDefaultsKey {
            UserDefaults.standard.set(recentSearches, forKey: udKey)
        }
    }

    func clearRecentSearches() {
        recentSearches = []
        if shouldPersistUserPreferences, let udKey = recentSearchesDefaultsKey {
            UserDefaults.standard.removeObject(forKey: udKey)
        }
    }

    func applyRecentSearch(_ query: String) {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        searchText = clean
        recordRecentSearch(clean)
        if isSemanticInputActive {
            runSemanticSearch()
        } else {
            runQueryAndLayout()
        }
        recordNavigationStateSnapshot(captureScrollAnchor: true)
    }

    /// Splits a search bar query into free-text terms (for semantic embedding + FTS5/OCR/Prompt lexical RRF)
    /// and structured filter tokens (`camera:sony`, `tag:portrait`, `iso>=800`, `-ext:gif`, etc.)
    /// so enabling semantic search never silently drops structured qualifiers.
    static func splitSemanticQueryAndFilterTokens(_ q: String) -> (freeText: String, filterTokens: [String]) {
        let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", []) }
        let tokens = splitSearchTokens(trimmed)
        var freeParts: [String] = []
        var filterParts: [String] = []
        freeParts.reserveCapacity(tokens.count)
        filterParts.reserveCapacity(tokens.count)
        for tok in tokens {
            if let parsed = parseFilterToken(tok) {
                let prefix = parsed.negatedPrefix ? "-" : ""
                filterParts.append("\(prefix)\(parsed.field)\(parsed.op)\(quoteQueryValue(parsed.value))")
            } else {
                freeParts.append(tok)
            }
        }
        return (freeParts.joined(separator: " "), filterParts)
    }

    // MARK: - Query & Layout Execution

    func prepareScopeQuery(
        baseQ: String,
        lib: TroveLibraryHandle,
        applyActiveWhitelist: Bool,
        overrideFilters: ActiveFilters? = nil,
        forFilterProbes: Bool = false
    ) -> PreparedScopeQuery {
        var folderArg: String?
        var tagArg: String?
        var extArg: String?
        var deletedOnly = false
        var unfiled = false
        var untagged = false
        var missing = false
        var effectiveFilters = overrideFilters ?? filters
        var extraSmartConds: [[String: Any]]?
        var extraNativeTokens: [String] = []
        var scopeWhitelist: Set<String>? = nil
        var excludedIdSet = Set<String>()
        let usesRustTriage = extendedMeta.isSQLiteBacked

        func intersectWhitelist(_ nextSet: Set<String>) {
            scopeWhitelist = scopeWhitelist.map { $0.intersection(nextSet) } ?? nextSet
        }

        switch scope {
        case .all: break
        case .inbox:
            // Only suspend the live inbox predicate. Search, filters and vault exclusions still apply.
            if let batch = workbench.inboxBatch {
                intersectWhitelist(batch)
                break
            }
            // Inbox = unfiled AND unrated (star == 0) AND untriaged (triage == .none).
            unfiled = true
            extraSmartConds = (extraSmartConds ?? []) + [Self.unratedConditionGroup]
            if usesRustTriage {
                extraNativeTokens.append("triage:none")
            } else {
                excludedIdSet.formUnion(triagedItemIds)
            }
        case .unfiled:
            unfiled = true
        case .untagged: untagged = true
        case .missing: missing = true
        case .cloudOnly:
            let evictedIds = Set(cloudItemResidencyById.compactMap { pair -> String? in
                pair.value.isCloudOnly ? pair.key : nil
            })
            intersectWhitelist(evictedIds)
        case .trash: deletedOnly = true
        case .triagePick:
            if usesRustTriage {
                extraNativeTokens.append("triage:pick")
            } else {
                scopeWhitelist = extendedMeta.triagePickIds
            }
        case .triageReject:
            if usesRustTriage {
                extraNativeTokens.append("triage:reject")
            } else {
                scopeWhitelist = extendedMeta.triageRejectIds
            }
        case .stacks:
            var unionIds = Set<String>()
            for stk in extendedMeta.doc.stacks { unionIds.formUnion(stk.memberIds) }
            scopeWhitelist = unionIds
        case .people, .moodboards:
            break
        case .folder(let id): folderArg = id
        case .smartFolder(let sfid):
            extraSmartConds = smartFolders.first(where: { $0.id == sfid })?.conditions
        case .tag(let name):
            let expandedTerms = extendedMeta.descendantAndSynonymTerms(for: name)
            let loweredTerms = Set(expandedTerms.map { $0.lowercased() }.filter { !$0.isEmpty })
            let shadowHits = extendedMeta.shadowItemIds(matching: loweredTerms)
            if loweredTerms.count > 1 || !shadowHits.isEmpty || loweredTerms.first != name.lowercased() {
                let matchedIds = resolveExpandedTagItemIds(
                    terms: expandedTerms,
                    shadowHits: shadowHits,
                    lib: lib,
                    includeDeleted: false,
                    deletedOnly: false
                )
                intersectWhitelist(matchedIds)
            } else {
                tagArg = name
            }
        case .person(let pName):
            effectiveFilters.person = pName
        case .format(let fmtKey):
            effectiveFilters.formatKey = fmtKey
        case .ext(let ext): extArg = ext
        case .domain(let d):
            effectiveFilters.domain = d
        }

        if let group = effectiveFilters.peopleQuery {
            if let condition = group.tokens(in: self) {
                extraNativeTokens.append(condition)
            } else {
                intersectWhitelist([])
            }
        }
        if let tf = effectiveFilters.triageFilter {
            switch tf {
            case .pick:
                if usesRustTriage {
                    extraNativeTokens.append("triage:pick")
                } else {
                    intersectWhitelist(extendedMeta.triagePickIds)
                }
            case .reject:
                if usesRustTriage {
                    extraNativeTokens.append("triage:reject")
                } else {
                    intersectWhitelist(extendedMeta.triageRejectIds)
                }
            case .none:
                if usesRustTriage {
                    extraNativeTokens.append("triage:none")
                } else {
                    excludedIdSet.formUnion(triagedItemIds)
                }
            }
        }

        for exTf in effectiveFilters.excludedTriageFlags {
            switch exTf {
            case .pick:
                if usesRustTriage {
                    extraNativeTokens.append("triage!=pick")
                } else {
                    excludedIdSet.formUnion(extendedMeta.triagePickIds)
                }
            case .reject:
                if usesRustTriage {
                    extraNativeTokens.append("triage!=reject")
                } else {
                    excludedIdSet.formUnion(extendedMeta.triageRejectIds)
                }
            case .none:
                if usesRustTriage {
                    extraNativeTokens.append("triage!=none")
                } else {
                    let anyFlagged = extendedMeta.triagePickIds.union(extendedMeta.triageRejectIds)
                    intersectWhitelist(anyFlagged)
                }
            }
        }

        var effectiveBaseQ = baseQ
        var extraOntologyNegTokens: [String] = []
        var excludedShadowIds = Set<String>()

        if !baseQ.isEmpty && extendedMeta.hasTagOntology {
            let tokens = Self.splitSearchTokens(baseQ)
            var keptTokens: [String] = []
            keptTokens.reserveCapacity(tokens.count)

            for tok in tokens {
                if let parsed = Self.parseFilterToken(tok) {
                    if parsed.field == "tag" && extendedMeta.isKnownOntologyTerm(parsed.value) {
                        let expanded = extendedMeta.descendantAndSynonymTerms(for: parsed.value)
                        let lowered = Set(expanded.map { $0.lowercased() }.filter { !$0.isEmpty })
                        let shadowHits = extendedMeta.shadowItemIds(matching: lowered)
                        let isNeg = parsed.negatedPrefix || parsed.op == "!="
                        if isNeg {
                            var seenLow = Set<String>()
                            for term in expanded {
                                let low = term.lowercased()
                                if !low.isEmpty && seenLow.insert(low).inserted {
                                    keptTokens.append("tag!=\(Self.quoteQueryValue(term))")
                                }
                            }
                            if !shadowHits.isEmpty {
                                excludedShadowIds.formUnion(shadowHits)
                            }
                        } else if lowered.count > 1 || !shadowHits.isEmpty || lowered.first != parsed.value.lowercased() {
                            let tagHits = resolveExpandedTagItemIds(
                                terms: expanded,
                                shadowHits: shadowHits,
                                lib: lib,
                                includeDeleted: deletedOnly,
                                deletedOnly: deletedOnly
                            )
                            intersectWhitelist(tagHits)
                        } else {
                            let prefix = parsed.negatedPrefix ? "-" : ""
                            keptTokens.append("\(prefix)\(parsed.field)\(parsed.op)\(Self.quoteQueryValue(parsed.value))")
                        }
                    } else {
                        let prefix = parsed.negatedPrefix ? "-" : ""
                        keptTokens.append("\(prefix)\(parsed.field)\(parsed.op)\(Self.quoteQueryValue(parsed.value))")
                    }
                } else if extendedMeta.isKnownOntologyTerm(tok) {
                    let expanded = extendedMeta.descendantAndSynonymTerms(for: tok)
                    let lowered = Set(expanded.map { $0.lowercased() }.filter { !$0.isEmpty })
                    let shadowHits = extendedMeta.shadowItemIds(matching: lowered)
                    if lowered.count > 1 || !shadowHits.isEmpty || lowered.first != tok.lowercased() {
                        var unionHits = resolveExpandedTagItemIds(
                            terms: expanded,
                            shadowHits: shadowHits,
                            lib: lib,
                            includeDeleted: deletedOnly,
                            deletedOnly: deletedOnly
                        )
                        if let textQ = lib.runQueryV2(
                            q: Self.quoteQueryValue(tok),
                            sort: "btime_desc",
                            includeDeleted: deletedOnly,
                            deletedOnly: deletedOnly
                        ) {
                            collectItemIds(from: textQ, lib: lib, into: &unionHits)
                        }
                        intersectWhitelist(unionHits)
                    } else {
                        keptTokens.append(Self.quoteQueryValue(tok))
                    }
                } else {
                    keptTokens.append(Self.quoteQueryValue(tok))
                }
            }
            effectiveBaseQ = keptTokens.joined(separator: " ")
        }

        if extendedMeta.hasTagOntology && !effectiveFilters.excludedTags.isEmpty {
            var seenNeg = Set(effectiveFilters.excludedTags.map { $0.lowercased() })
            for rawExcluded in effectiveFilters.excludedTags where extendedMeta.isKnownOntologyTerm(rawExcluded) {
                let expanded = extendedMeta.descendantAndSynonymTerms(for: rawExcluded)
                let lowered = Set(expanded.map { $0.lowercased() }.filter { !$0.isEmpty })
                let shadowHits = extendedMeta.shadowItemIds(matching: lowered)
                if !shadowHits.isEmpty {
                    excludedShadowIds.formUnion(shadowHits)
                }
                for term in expanded {
                    let low = term.lowercased()
                    if !low.isEmpty && seenNeg.insert(low).inserted {
                        extraOntologyNegTokens.append("tag!=\(Self.quoteQueryValue(term))")
                    }
                }
            }
        }

        if !excludedShadowIds.isEmpty {
            excludedIdSet.formUnion(excludedShadowIds)
        }

        if !forFilterProbes && applyActiveWhitelist && hasActiveSemanticExclusion && !semanticExcludedIds.isEmpty {
            if let refIdx = semanticReferenceItemIdx, let refId = lib.itemId(itemIdx: refIdx) {
                for iid in semanticExcludedIds where iid != refId {
                    excludedIdSet.insert(iid)
                }
            } else {
                excludedIdSet.formUnion(semanticExcludedIds)
            }
        }

        if cloudFilterMode != .all && scope != .cloudOnly {
            switch cloudFilterMode {
            case .all:
                break
            case .cloudOnly:
                let matchingCloudIds = Set(cloudItemResidencyById.compactMap { $0.value.isCloudOnly ? $0.key : nil })
                intersectWhitelist(matchingCloudIds)
            case .downloading:
                let matchingCloudIds = Set(cloudItemResidencyById.compactMap { $0.value.isDownloading ? $0.key : nil })
                intersectWhitelist(matchingCloudIds)
            case .conflicted:
                let matchingCloudIds = Set(cloudItemResidencyById.compactMap { $0.value == .conflicted ? $0.key : nil })
                intersectWhitelist(matchingCloudIds)
            case .localOnly:
                for (id, state) in cloudItemResidencyById where !state.isLocallyAvailable {
                    excludedIdSet.insert(id)
                }
            }
        }

        // Advanced EXIF lens & "Has AI Prompt" filters: executed natively in Rust (zero MainActor O(N) FFI loop!).
        let lensNeedle = effectiveFilters.lensFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lensNeedle.isEmpty {
            extraNativeTokens.append("lens:\(Self.quoteQueryValue(lensNeedle))")
        }
        if effectiveFilters.hasAIPromptOnly {
            extraSmartConds = (extraSmartConds ?? []) + [Self.hasAIPromptConditionGroup]
        }
        if !forFilterProbes && !searchDSL.harmonyColorHexes.isEmpty {
            let colorRules: [[String: Any]] = searchDSL.harmonyColorHexes.map { hex in
                ["property": "color", "method": "similar", "value": hex]
            }
            extraSmartConds = (extraSmartConds ?? []) + [["match": "AND", "rules": colorRules]]
        }

        let orderedWhitelist: [String]?
        if applyActiveWhitelist, let activeWL = activeWhitelistIds {
            if let sw = scopeWhitelist {
                orderedWhitelist = activeWL.filter { sw.contains($0) }
            } else {
                orderedWhitelist = activeWL
            }
        } else {
            orderedWhitelist = scopeWhitelist.map(Array.init)
        }

        let condJSON = effectiveFilters.buildConditionsJSON(extraSmartFolderConditions: extraSmartConds)
        let extraTokens = effectiveFilters.buildExtraQueryTokens()
        let lensTokens = activeLensFilterTokens.joined(separator: " ")
        let nativeAdvStr = extraNativeTokens.joined(separator: " ")
        let ontologyNegStr = extraOntologyNegTokens.joined(separator: " ")
        let combinedQ = [effectiveBaseQ, extraTokens, nativeAdvStr, lensTokens, ontologyNegStr]
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        let hiddenVaultIds = privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        if let fa = folderArg, hiddenVaultIds.contains(fa) {
            folderArg = nil
        }
        let fullQ: String
        if hiddenVaultIds.isEmpty {
            fullQ = combinedQ
        } else {
            let negVaultTokens = hiddenVaultIds.sorted()
                .map { "-folder:\(Self.quoteQueryValue($0))" }
                .joined(separator: " ")
            fullQ = combinedQ.isEmpty ? negVaultTokens : "(\(combinedQ)) \(negVaultTokens)"
        }

        let orderedBlacklist: [String]? = excludedIdSet.isEmpty ? nil : Array(excludedIdSet)

        return PreparedScopeQuery(
            fullQ: fullQ,
            folderArg: folderArg,
            tagArg: tagArg,
            extArg: extArg,
            condJSON: condJSON,
            orderedWhitelist: orderedWhitelist,
            excludedIds: orderedBlacklist,
            deletedOnly: deletedOnly,
            unfiled: unfiled,
            untagged: untagged,
            missing: missing
        )
    }

    func currentQueryContextSignature() -> QueryContextSignature {
        QueryContextSignature(
            libraryPath: libraryPath,
            scope: scope,
            searchText: searchText.trimmingCharacters(in: .whitespaces),
            filters: filters,
            activeWhitelistIds: activeWhitelistIds,
            cloudFilterMode: cloudFilterMode
        )
    }

    /// Reconciles active selection and inline Lightbox against a freshly executed query handle.
    /// - When the query context did NOT change (same scope/search/filter — i.e., an in-place item mutation
    ///   such as filing out of `.unfiled`, tagging out of `.untagged`, triaging/rating out of `.inbox`,
    ///   or trashing via `⌘⌫`), selection and Lightbox advance seamlessly to the neighbor at the same slot
    ///   (`min(prevPos, newTotal - 1)`) with zero ghost items and zero jump-to-top.
    /// - When the query context DID change (e.g., typing a new search/filter), non-matching ghost items
    ///   are pruned cleanly without fabricating a surprise selection.
    func reconcileSelectionAndLightbox(
        newQuery: TroveQueryHandle,
        prevPrimaryPos: Int?,
        prevLightbox: UInt32?,
        prevLightboxPos: Int?,
        sameQueryContext: Bool
    ) {
        let pendingSelPos = pendingPostRemovalSelectionPos
        let pendingLbPos = pendingPostRemovalLightboxPos
        pendingPostRemovalSelectionPos = nil
        pendingPostRemovalLightboxPos = nil

        guard !isRestoringNavigationSnapshot else { return }

        // 1. Reconcile inline Lightbox first so dead-end ghost items never trap ←/→ navigation.
        var reconciledLightboxIdx: UInt32? = nil
        if review.lightboxIDs == nil, let lb = lightboxItemIdx, newQuery.pos(for: lb) == nil {
            let slot = (lb == prevLightbox ? prevLightboxPos : nil) ?? pendingLbPos ?? prevPrimaryPos
            if newQuery.total > 0 {
                let targetPos = slot.map { max(0, min(newQuery.total - 1, $0)) } ?? 0
                if let nextIdx = newQuery.itemIdx(at: targetPos) {
                    lightboxHighlightPersonId = nil
                    lightboxItemIdx = nextIdx
                    reconciledLightboxIdx = nextIdx
                }
            } else {
                closeLightbox()
            }
        }

        if let nextLb = reconciledLightboxIdx {
            setSelection([nextLb], primary: nextLb)
            wallView?.ensureItemVisible(nextLb, smooth: false)
            return
        }

        // 2. Reconcile Wall / List selection against the new query handle.
        let currentSel = selectionState.selectedItemIndices
        let currentPrimary = selectionState.primarySelectedIndex
        if currentSel.isEmpty {
            if sameQueryContext, let slot = pendingSelPos, newQuery.total > 0 {
                let targetPos = max(0, min(newQuery.total - 1, slot))
                if let nextIdx = newQuery.itemIdx(at: targetPos) {
                    setSelection([nextIdx], primary: nextIdx)
                    wallView?.ensureItemVisible(nextIdx, smooth: false)
                }
            }
            return
        }

        var surviving: Set<UInt32>
        var first: UInt32?
        let total = newQuery.total
        if total < currentSel.count {
            surviving = []
            surviving.reserveCapacity(total)
            for position in 0..<total {
                guard let idx = newQuery.itemIdx(at: position), currentSel.contains(idx) else { continue }
                surviving.insert(idx)
                if first == nil { first = idx }
            }
        } else {
            // Keep the existing storage when all selected items survive a metadata update.
            surviving = currentSel
            var firstPosition = Int.max
            for idx in currentSel {
                guard let position = newQuery.pos(for: idx) else {
                    surviving.remove(idx)
                    continue
                }
                if position < firstPosition {
                    firstPosition = position
                    first = idx
                }
            }
            if surviving.count == currentSel.count { return }
        }
        if !surviving.isEmpty {
            let nextPrimary = currentPrimary.flatMap { surviving.contains($0) ? $0 : nil } ?? first
            setSelection(surviving, primary: nextPrimary)
            return
        }

        // Every previously selected item left the current query.
        if sameQueryContext, newQuery.total > 0 {
            let slot = prevPrimaryPos ?? pendingSelPos ?? 0
            let targetPos = max(0, min(newQuery.total - 1, slot))
            if let nextIdx = newQuery.itemIdx(at: targetPos) {
                setSelection([nextIdx], primary: nextIdx)
                wallView?.ensureItemVisible(nextIdx, smooth: false)
                return
            }
        }
        clearSelection()
    }

    func runQueryAndLayout(onResults: QueryCompletion? = nil) {
        queryLifecycle.invalidate()
        guard !scope.isNonWallScope else { return }
        guard let lib = libHandle else { return }
        syncLensLibraryContextIfNeeded()

        let prevQH = queryHandle
        let prevSel = selectionState.selectedItemIndices
        let prevPrimary = selectionState.primarySelectedIndex
        let prevPrimaryPos: Int? = prevPrimary.flatMap { prevQH?.pos(for: $0) }
            ?? prevSel.lazy.compactMap { prevQH?.pos(for: $0) }.min()
        let prevLightbox = lightboxItemIdx
        let prevLightboxPos: Int? = prevLightbox.flatMap { prevQH?.pos(for: $0) }
        let nextContextSig = currentQueryContextSignature()
        let sameQueryContext = (lastQueryContextSignature == nextContextSig)
        lastQueryContextSignature = nextContextSig

        // When semantic mode is active, preserve structured filter tokens (e.g. `camera:sony iso>=800`)
        // so Rust scope filtering stays enforced alongside semantic + RRF hybrid ranking.
        let baseQ: String
        if isSemanticInputActive {
            let split = Self.splitSemanticQueryAndFilterTokens(effectiveSemanticQueryText)
            baseQ = split.filterTokens.joined(separator: " ")
        } else {
            baseQ = searchText.trimmingCharacters(in: .whitespaces)
        }

        let prepared = prepareScopeQuery(baseQ: baseQ, lib: lib, applyActiveWhitelist: true)

        guard let qh = lib.runScopeQuery(prepared, sort: sortKey, randSeed: randSeed) else { return }

        queryHandle = qh
        matchedTotal = qh.total
        matchedBytes = qh.totalBytes
        if let fDict = lib.queryFacetsDict(query: qh) {
            currentFacets = QueryFacets(dict: fDict)
            var lutCount = 0
            if matchedTotal >= 4,
               lensState.resolvedLens != .lutFilterWall,
               (lensState.activeLens == .autoAdaptive || lensState.activeLens == .mixedWall)
            {
                let creativeAiCount = currentFacets.domainCounts
                    .first(where: { $0.domain == .creativeAi })?.count ?? 0
                if creativeAiCount > 0 && Double(creativeAiCount) / Double(matchedTotal) >= 0.80 {
                    if case .ext(let e) = scope,
                       ["cube", "3dl", "look"].contains(AssetTaxonomy.normalizeExt(e))
                    {
                        lutCount = matchedTotal
                    } else {
                        let lutQ = prepared.fullQ.isEmpty
                            ? "trait:lut_3d"
                            : "(\(prepared.fullQ)) trait:lut_3d"
                        lutCount = lib.runQueryV2(
                            q: lutQ,
                            folder: prepared.folderArg,
                            tag: prepared.tagArg,
                            ext: prepared.extArg,
                            sort: "__count_only__",
                            idWhitelist: prepared.orderedWhitelist,
                            idBlacklist: prepared.excludedIds,
                            conditionsJSON: prepared.condJSON,
                            includeDeleted: prepared.deletedOnly,
                            deletedOnly: prepared.deletedOnly,
                            unfiled: prepared.unfiled,
                            untagged: prepared.untagged,
                            missing: prepared.missing
                        )?.total ?? 0
                    }
                }
            }
            lensState.updateSuggestionFromDomainCounts(
                currentFacets.domainCounts,
                total: matchedTotal,
                scope: scope,
                lutCount: lutCount
            )
        } else {
            currentFacets = .empty
            lensState.suggestedLens = nil
        }
        recomputeLayoutOnly(animateTransition: false)
        reconcileSelectionAndLightbox(
            newQuery: qh,
            prevPrimaryPos: prevPrimaryPos,
            prevLightbox: prevLightbox,
            prevLightboxPos: prevLightboxPos,
            sameQueryContext: sameQueryContext
        )
        if matchedTotal == 0 {
            filterScent.refreshMUSIfNeeded(appState: self)
        }
        onResults?(self)
        if !isRestoringNavigationSnapshot {
            scheduleNavigationStateSnapshotCommit(delayNs: 450_000_000)
            VisualTrailsStore.store(for: self).autoRecordQueryIfActive(appState: self)
        }
    }

    private struct AsyncQueryLayoutOutcome: @unchecked Sendable {
        let query: TroveQueryHandle
        let facets: QueryFacets?
        let lutCount: Int
        let layout: TroveLayoutHandle?
        let isListMode: Bool
    }

    /// Cancellable off-MainActor query + facets + V4 layout path for interactive search typing
    /// and filter adjustments, preventing MainActor stalls on large (50k–500k) libraries while
    /// keeping synchronous `runQueryAndLayout()` intact for immediate callers and Verify probes.
    func runQueryAndLayoutAsync(onResults: QueryCompletion? = nil) {
        queryLifecycle.invalidate()
        guard !scope.isNonWallScope else { return }
        let gen = queryLifecycle.generation
        guard let lib = libHandle else { return }
        syncLensLibraryContextIfNeeded()

        let baseQ: String
        if isSemanticInputActive {
            let split = Self.splitSemanticQueryAndFilterTokens(effectiveSemanticQueryText)
            baseQ = split.filterTokens.joined(separator: " ")
        } else {
            baseQ = searchText.trimmingCharacters(in: .whitespaces)
        }

        let prepared = prepareScopeQuery(baseQ: baseQ, lib: lib, applyActiveWhitelist: true)
        let sortKeySnap = sortKey
        let randSeedSnap = randSeed
        let scopeSnap = scope
        let resolvedLensSnap = lensState.resolvedLens
        let activeLensSnap = lensState.activeLens
        let modeRawSnap = effectiveLayoutModeRaw
        let isListMode = (modeRawSnap == WallLayoutMode.list.rawValue)
        let layoutModeSnap = layoutMode
        let groupBySnap = displayOptions.groupBy
        let lensFlagsSnap = effectiveLayoutLensFlags
        let fittedColumns = workbench.fittedColumns
        let vwSnap = viewportWidth
        let cwSnap = cardWidth
        let metrics = MetalWallHostView.effectiveLayoutMetrics(
            viewportWidth: vwSnap,
            cardWidth: cwSnap,
            baseGapX: Float(displayOptions.gapX),
            baseGapY: Float(displayOptions.gapY),
            baseCaptionH: displayOptions.captionHeight
        )
        if !isListMode {
            syncViewMetaToRust()
        }

        let nextContextSig = currentQueryContextSignature()
        let sameQueryContext = (lastQueryContextSignature == nextContextSig)
        lastQueryContextSignature = nextContextSig

        queryLifecycle.layout = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else { return }
            guard let qh = lib.runScopeQuery(prepared, sort: sortKeySnap, randSeed: randSeedSnap) else {
                await MainActor.run { [weak self] in
                    guard let self, self.queryLifecycle.generation == gen else { return }
                    self.queryLifecycle.layout = nil
                }
                return
            }
            guard !Task.isCancelled else { return }

            let facets: QueryFacets?
            var lutCount = 0
            if let fDict = lib.queryFacetsDict(query: qh) {
                let parsed = QueryFacets(dict: fDict)
                facets = parsed
                if qh.total >= 4,
                   resolvedLensSnap != .lutFilterWall,
                   (activeLensSnap == .autoAdaptive || activeLensSnap == .mixedWall)
                {
                    let creativeAiCount = parsed.domainCounts
                        .first(where: { $0.domain == .creativeAi })?.count ?? 0
                    if creativeAiCount > 0 && Double(creativeAiCount) / Double(qh.total) >= 0.80 {
                        if case .ext(let e) = scopeSnap,
                           ["cube", "3dl", "look"].contains(AssetTaxonomy.normalizeExt(e))
                        {
                            lutCount = qh.total
                        } else {
                            let lutQ = prepared.fullQ.isEmpty
                                ? "trait:lut_3d"
                                : "(\(prepared.fullQ)) trait:lut_3d"
                            lutCount = lib.runQueryV2(
                                q: lutQ,
                                folder: prepared.folderArg,
                                tag: prepared.tagArg,
                                ext: prepared.extArg,
                                sort: "__count_only__",
                                idWhitelist: prepared.orderedWhitelist,
                                idBlacklist: prepared.excludedIds,
                                conditionsJSON: prepared.condJSON,
                                includeDeleted: prepared.deletedOnly,
                                deletedOnly: prepared.deletedOnly,
                                unfiled: prepared.unfiled,
                                untagged: prepared.untagged,
                                missing: prepared.missing
                            )?.total ?? 0
                        }
                    }
                }
            } else {
                facets = nil
            }
            guard !Task.isCancelled else { return }

            let layout: TroveLayoutHandle?
            if isListMode {
                layout = nil
            } else {
                layout = lib.computeLayoutV4(
                    query: qh,
                    viewportWidth: vwSnap,
                    cardWidth: cwSnap,
                    gapX: metrics.gapX,
                    gapY: metrics.gapY,
                    captionHeight: metrics.captionHeight,
                    padX: metrics.padX,
                    padTop: 14.0,
                    padBottom: 24.0,
                    sectionHeaderHeight: 34.0,
                    mode: layoutModeSnap,
                    groupBy: groupBySnap,
                    modeRawOverride: modeRawSnap,
                    lensFlags: lensFlagsSnap,
                    fittedColumns: fittedColumns
                )
            }
            guard !Task.isCancelled else { return }

            let outcome = AsyncQueryLayoutOutcome(
                query: qh,
                facets: facets,
                lutCount: lutCount,
                layout: layout,
                isListMode: isListMode
            )

            await MainActor.run { [weak self] in
                guard let self,
                      self.queryLifecycle.generation == gen,
                      !self.scope.isNonWallScope,
                      self.libHandle === lib
                else { return }
                let prevQH = self.queryHandle
                let prevSel = self.selectionState.selectedItemIndices
                let prevPrimary = self.selectionState.primarySelectedIndex
                let prevPrimaryPos: Int? = prevPrimary.flatMap { prevQH?.pos(for: $0) }
                    ?? prevSel.lazy.compactMap { prevQH?.pos(for: $0) }.min()
                let prevLightbox = self.lightboxItemIdx
                let prevLightboxPos: Int? = prevLightbox.flatMap { prevQH?.pos(for: $0) }

                self.queryLifecycle.layout = nil
                self.queryHandle = outcome.query
                self.matchedTotal = outcome.query.total
                self.matchedBytes = outcome.query.totalBytes
                if let f = outcome.facets {
                    self.currentFacets = f
                    self.lensState.updateSuggestionFromDomainCounts(
                        f.domainCounts,
                        total: outcome.query.total,
                        scope: scopeSnap,
                        lutCount: outcome.lutCount
                    )
                } else {
                    self.currentFacets = .empty
                    self.lensState.suggestedLens = nil
                }

                if self.effectiveLayoutModeRaw != WorkspaceLens.videoFilmstripLayoutModeCode {
                    self.wallView?.releaseVideoFilmstripCache()
                }
                if outcome.isListMode {
                    self.layoutHandle = nil
                    self.layoutCols = 1
                    self.layoutRevision &+= 1
                    if let lv = self.listView {
                        lv.syncState(anchor: self.pendingScrollAnchor)
                        self.pendingScrollAnchor = nil
                    }
                } else if let lay = outcome.layout {
                    self.wallView?.clearAnimatedRects()
                    self.layoutHandle = lay
                    self.layoutCols = lay.cols
                    self.layoutRevision &+= 1
                    if let wv = self.wallView {
                        wv.syncLayoutAndDocument(anchor: self.pendingScrollAnchor)
                        self.pendingScrollAnchor = nil
                    }
                }
                self.reconcileSelectionAndLightbox(
                    newQuery: outcome.query,
                    prevPrimaryPos: prevPrimaryPos,
                    prevLightbox: prevLightbox,
                    prevLightboxPos: prevLightboxPos,
                    sameQueryContext: sameQueryContext
                )
                if self.matchedTotal == 0 {
                    self.filterScent.refreshMUSIfNeeded(appState: self)
                }
                onResults?(self)
                if !self.isRestoringNavigationSnapshot {
                    self.scheduleNavigationStateSnapshotCommit(delayNs: 650_000_000)
                    VisualTrailsStore.store(for: self).autoRecordQueryIfActive(appState: self)
                }
            }
        }
    }

    func recomputeLayoutOnly(animateTransition: Bool = true) {
        guard !scope.isNonWallScope else { return }
        guard let lib = libHandle, let qh = queryHandle else { return }
        if effectiveLayoutModeRaw != WorkspaceLens.videoFilmstripLayoutModeCode {
            wallView?.releaseVideoFilmstripCache()
        }
        if effectiveLayoutModeRaw == WallLayoutMode.list.rawValue {
            layoutHandle = nil
            layoutCols = 1
            layoutRevision &+= 1
            if let lv = listView {
                lv.syncState(anchor: pendingScrollAnchor)
                pendingScrollAnchor = nil
            }
            return
        }
        if animateTransition {
            wallView?.willChangeLayout()
        } else {
            wallView?.clearAnimatedRects()
        }
        syncViewMetaToRust()
        let metrics = MetalWallHostView.effectiveLayoutMetrics(
            viewportWidth: viewportWidth,
            cardWidth: cardWidth,
            baseGapX: Float(displayOptions.gapX),
            baseGapY: Float(displayOptions.gapY),
            baseCaptionH: displayOptions.captionHeight
        )
        guard let lay = lib.computeLayoutV4(
            query: qh,
            viewportWidth: viewportWidth,
            cardWidth: cardWidth,
            gapX: metrics.gapX,
            gapY: metrics.gapY,
            captionHeight: metrics.captionHeight,
            padX: metrics.padX,
            padTop: 14.0,
            padBottom: 24.0,
            sectionHeaderHeight: 34.0,
            mode: layoutMode,
            groupBy: displayOptions.groupBy,
            modeRawOverride: effectiveLayoutModeRaw,
            lensFlags: effectiveLayoutLensFlags,
            fittedColumns: workbench.fittedColumns
        ) else { return }

        layoutHandle = lay
        layoutCols = lay.cols
        layoutRevision &+= 1
        if let wv = wallView {
            wv.syncLayoutAndDocument(anchor: pendingScrollAnchor)
            pendingScrollAnchor = nil
        }
    }
}
