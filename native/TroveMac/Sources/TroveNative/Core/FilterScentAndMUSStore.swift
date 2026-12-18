import Combine
import Foundation

// MARK: - Standalone Scented Filter & Relaxation Store (0 AppState @Published)

struct FilterMUSRelaxation: Identifiable, Equatable {
    enum ActionKind: Equatable {
        case setMinRating(Int?)
        case clearExactRating(fallbackMin: Int?)
        case clearColor
        case clearShape
        case setResolution(ResolutionFilter?)
        case setDateRange(DateRangeFilter?)
        case clearFormatAndDomain
        case clearTriage
        case clearCamera
        case clearLens
        case clearISO
        case clearAperture
        case clearAI
        case clearDuration
        case clearSemanticExclusion
        case clearExcludedColors
        case clearExcludedRatings
        case clearExcludedShapes
        case clearExcludedDomainsAndFormats
        case clearExcludedResolutions
        case clearExcludedDates
        case clearExcludedTriage
        case clearExclusions
        case removeSearchToken(Int)
        case clearSearchText
        case clearAllFilters
    }

    let id: String
    let label: String
    let detail: String
    let icon: String
    let projectedCount: Int
    let isThresholdRelax: Bool
    let actionKind: ActionKind
}

@MainActor
final class FilterScentAndMUSStore: ObservableObject {
    static let shared = FilterScentAndMUSStore()

    @Published private(set) var colorCounts: [String: Int] = [:]
    @Published private(set) var maxColorCount: Int = 0
    @Published private(set) var musSuggestions: [FilterMUSRelaxation] = []
    @Published private(set) var lastMUSElapsedMs: Double = 0
    @Published private(set) var isProbingMUS: Bool = false

    private struct ProbeKey: Equatable {
        let context: AppState.QueryContextSignature
        let revision: UInt64
        let layout: UInt64
        let lens: String
        let harmony: [String]
        let semanticIds: Set<String>
        let semanticReference: UInt32?
        let semanticInput: Bool

        @MainActor init(_ app: AppState, library: TroveLibraryHandle) {
            context = app.currentQueryContextSignature()
            revision = library.rev
            layout = app.layoutRevision
            lens = app.activeLensFilterTokens.joined(separator: " ")
            harmony = app.searchDSL.harmonyColorHexes
            semanticIds = app.hasActiveSemanticExclusion ? app.semanticExcludedIds : []
            semanticReference = app.semanticReferenceItemIdx
            semanticInput = app.isSemanticInputActive
        }

        var search: String {
            let q = context.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            return q.hasPrefix("~") ? String(q.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) : q
        }
    }

    private var scentTask: Task<Void, Never>?
    private var musTask: Task<Void, Never>?
    private var lastScentKey: ProbeKey?
    private var lastMUSKey: ProbeKey?

    func reset() {
        scentTask?.cancel()
        lastScentKey = nil
        if !colorCounts.isEmpty { colorCounts = [:] }
        if maxColorCount != 0 { maxColorCount = 0 }
        clearSuggestions()
    }

    private func clearSuggestions() {
        musTask?.cancel()
        lastMUSKey = nil
        if !musSuggestions.isEmpty { musSuggestions = [] }
        if isProbingMUS { isProbingMUS = false }
    }

    /// Keep the same fixed scope as the wall, including privacy, cloud, lens and
    /// sidebar constraints. Only the active bar and search chips may be relaxed.
    private func probes(_ key: ProbeKey, app: AppState, lib: TroveLibraryHandle, palette: Bool) async -> [(key: String, count: Int)] {
        let scope = app.prepareScopeQuery(baseQ: "", lib: lib, applyActiveWhitelist: true,
                                          overrideFilters: ActiveFilters(), forFilterProbes: true)
        let filters = key.context.filters
        var fields = filters.filterFields(expanded: true)
        if !key.harmony.isEmpty { fields["harmony"] = key.harmony }
        // Semantic free text is already represented by the active whitelist.
        func queryText(_ text: String) -> String {
            key.semanticInput ? AppState.splitSemanticQueryAndFilterTokens(text).filterTokens.joined(separator: " ") : text
        }
        let search = queryText(key.search)
        var request: [String: Any] = ["filters": fields, "search": search, "hasFilters": filters.isActive]
        if let groups = scope.condJSON {
            guard let inherited = try? JSONSerialization.jsonObject(with: Data(groups.utf8)) else { return [] }
            request["scopeGroups"] = inherited
        }
        if !key.semanticIds.isEmpty {
            var excluded = key.semanticIds
            if let index = key.semanticReference, let id = lib.itemId(itemIdx: index) { excluded.remove(id) }
            request["semanticIds"] = Array(excluded)
        }
        if palette {
            request["palette"] = PaletteFilterPreset.presets.map(\.hex)
        } else {
            let tokens = AppState.parseSearchDSLTokens(key.search)
            if tokens.count > 1 {
                request["withoutToken"] = tokens.prefix(6).map {
                    queryText(AppState.removingSearchToken(at: $0.index, in: key.search))
                }
            }
        }
        guard let json = FFIJSON.encode(request, context: "filterProbes") else { return [] }
        return await Task.detached(priority: palette ? .utility : .userInitiated) {
            lib.filterProbes(scope: scope, requestJSON: json)
        }.value
    }

    func refreshScentIfNeeded(appState: AppState) {
        guard let lib = appState.libHandle, appState.totalItems > 0 else {
            scentTask?.cancel()
            lastScentKey = nil
            colorCounts = [:]
            maxColorCount = 0
            return
        }
        let key = ProbeKey(appState, library: lib)
        guard key != lastScentKey else { return }
        lastScentKey = key
        scentTask?.cancel()
        scentTask = Task { @MainActor [weak self, weak appState] in
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled, let self, let appState, appState.libHandle === lib else { return }
            let hits = await self.probes(key, app: appState, lib: lib, palette: true)
            guard !Task.isCancelled, appState.libHandle === lib else { return }
            self.colorCounts = Dictionary(uniqueKeysWithValues: hits.map { ($0.key, $0.count) })
            self.maxColorCount = self.colorCounts.values.max() ?? 0
        }
    }

    func refreshMUSIfNeeded(appState: AppState) {
        guard let lib = appState.libHandle, appState.matchedTotal == 0,
              !appState.isLoadingLibrary, !appState.isSemanticSearching, !appState.isSemanticExcluding,
              appState.filters.isActive || appState.hasActiveSemanticExclusion
              || !appState.searchDSL.harmonyColorHexes.isEmpty || !appState.searchText.isEmpty
        else {
            clearSuggestions()
            return
        }
        let key = ProbeKey(appState, library: lib)
        guard key != lastMUSKey else { return }
        lastMUSKey = key
        isProbingMUS = true
        musSuggestions = []
        musTask?.cancel()
        musTask = Task { @MainActor [weak self, weak appState] in
            try? await Task.sleep(nanoseconds: 35_000_000)
            guard !Task.isCancelled, let self, let appState, appState.libHandle === lib else { return }
            let start = CFAbsoluteTimeGetCurrent()
            let hits = await self.probes(key, app: appState, lib: lib, palette: false)
            guard !Task.isCancelled, appState.libHandle === lib else { return }
            self.isProbingMUS = false
            self.lastMUSElapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            self.musSuggestions = hits.compactMap { self.suggestion($0, key: key, appState: appState) }
        }
    }

    private func suggestion(_ hit: (key: String, count: Int), key: ProbeKey, appState: AppState) -> FilterMUSRelaxation? {
        func make(_ action: FilterMUSRelaxation.ActionKind, _ icon: String, _ label: String, _ detail: String = "") -> FilterMUSRelaxation {
            FilterMUSRelaxation(id: hit.key, label: label, detail: detail, icon: icon, projectedCount: hit.count,
                                isThresholdRelax: hit.key.hasPrefix("relax."), actionKind: action)
        }
        let parts = hit.key.split(separator: ".", maxSplits: 2)
        let action = parts.prefix(2).joined(separator: ".")
        let value = String(parts.last ?? "")
        switch action {
        case "relax.rating":
            guard let nextR = Int(value) else { return nil }
            return make(.setMinRating(nextR), "star.leadinghalf.filled",
                        TroveL10n.f("filterbar.v100.mus.relax_rating", fallback: "评分放宽至 ≥%d★", nextR),
                        TroveL10n.f("filterbar.v100.mus.relax_rating_detail", fallback: "将最低评分从 ≥%d★ 放宽至 ≥%d★", nextR + 1, nextR))
        case "drop.rating":
            return make(.setMinRating(nil), "star.slash",
                        TroveL10n.t("filterbar.v100.mus.drop_rating", fallback: "不限评分"),
                        TroveL10n.t("filterbar.v100.mus.drop_rating_detail", fallback: "移除星级评分限制"))
        case "relax.exact_rating":
            guard let nextR = Int(value) else { return nil }
            return make(.clearExactRating(fallbackMin: nextR), "star.leadinghalf.filled",
                        TroveL10n.f("filterbar.v100.mus.relax_rating", fallback: "评分放宽至 ≥%d★", nextR),
                        TroveL10n.f("filterbar.v100.mus.relax_exact_detail", fallback: "将精确 %d★ 放宽为 ≥%d★", nextR + 1, nextR))
        case "drop.exact_rating":
            return make(.clearExactRating(fallbackMin: nil), "star.slash",
                        TroveL10n.t("filterbar.v100.mus.drop_rating", fallback: "不限评分"),
                        TroveL10n.t("filterbar.v100.mus.drop_rating_detail", fallback: "移除星级评分限制"))
        case "relax.res":
            return make(.setResolution(.hd), "viewfinder",
                        TroveL10n.t("filterbar.v100.mus.relax_res_hd", fallback: "分辨率放宽至 HD+"),
                        TroveL10n.t("filterbar.v100.mus.relax_res_hd_detail", fallback: "从 4K+ 放宽至 HD+ 分辨率"))
        case "drop.res":
            return make(.setResolution(nil), "viewfinder",
                        TroveL10n.t("filterbar.v100.mus.drop_res", fallback: "不限分辨率"),
                        TroveL10n.t("filterbar.v100.mus.drop_res_detail", fallback: "移除分辨率筛选条件"))
        case "relax.date":
            guard let wider = DateRangeFilter(rawValue: value) else { return nil }
            return make(.setDateRange(wider), "calendar",
                        TroveL10n.f("filterbar.v100.mus.relax_date", fallback: "时间放宽至%@", wider.label),
                        TroveL10n.f("filterbar.v100.mus.relax_date_detail", fallback: "扩大时间区间至%@", wider.label))
        case "drop.date":
            return make(.setDateRange(nil), "calendar.badge.minus",
                        TroveL10n.t("filterbar.v100.mus.drop_date", fallback: "不限时间"),
                        TroveL10n.t("filterbar.v100.mus.drop_date_detail", fallback: "移除时间区间限制"))
        case "drop.color":
            return make(.clearColor, "paintpalette",
                        TroveL10n.t("filterbar.v100.mus.drop_color", fallback: "移除色彩筛选"),
                        TroveL10n.t("filterbar.v100.mus.drop_color_detail", fallback: "解除当前色彩匹配条件"))
        case "drop.shape":
            return make(.clearShape, "aspectratio",
                        TroveL10n.t("filterbar.v100.mus.drop_shape", fallback: "不限画面比例"),
                        TroveL10n.t("filterbar.v100.mus.drop_shape_detail", fallback: "移除横图/竖图/方图比例限制"))
        case "drop.format":
            return make(.clearFormatAndDomain, "square.stack.3d.up",
                        TroveL10n.t("filterbar.v100.mus.drop_format", fallback: "不限域与格式"),
                        TroveL10n.t("filterbar.v100.mus.drop_format_detail", fallback: "移除资产域、载体与格式桶限制"))
        case "drop.triage":
            return make(.clearTriage, "checklist",
                        TroveL10n.t("filterbar.v100.mus.drop_triage", fallback: "不限审片状态"),
                        TroveL10n.t("filterbar.v100.mus.drop_triage_detail", fallback: "移除精选/淘汰审片条件"))
        case "drop.camera":
            return make(.clearCamera, "camera",
                        TroveL10n.t("filterbar.v100.mus.drop_camera", fallback: "移除相机筛选"),
                        key.context.filters.cameraFilter)
        case "drop.lens":
            return make(.clearLens, "camera.aperture",
                        TroveL10n.t("filterbar.v100.mus.drop_lens", fallback: "移除镜头筛选"),
                        key.context.filters.lensFilter)
        case "drop.iso":
            return make(.clearISO, "dial.medium",
                        TroveL10n.t("filterbar.v100.mus.drop_iso", fallback: "不限 ISO"))
        case "drop.aperture":
            return make(.clearAperture, "camera.aperture",
                        TroveL10n.t("filterbar.v100.mus.drop_aperture", fallback: "不限光圈"))
        case "drop.ai":
            return make(.clearAI, "wand.and.stars",
                        TroveL10n.t("filterbar.v100.mus.drop_ai", fallback: "移除 AI 条件"))
        case "drop.duration":
            return make(.clearDuration, "clock",
                        TroveL10n.t("filterbar.v100.mus.drop_duration", fallback: "不限时长"))
        case "drop.sem_excl":
            return make(.clearSemanticExclusion, "sparkles",
                        TroveL10n.t("filterbar.v100.mus.drop_sem_excl", fallback: "移除语义排除"),
                        appState.semanticNegativeQuery)
        case "drop.excl_colors":
            return make(.clearExcludedColors, "paintpalette",
                        TroveL10n.t("filterbar.v100.mus.drop_excl_colors", fallback: "取消色彩排除"))
        case "drop.excl_ratings":
            return make(.clearExcludedRatings, "star.slash",
                        TroveL10n.t("filterbar.v100.mus.drop_excl_ratings", fallback: "取消评分排除"))
        case "drop.excl_shapes":
            return make(.clearExcludedShapes, "aspectratio",
                        TroveL10n.t("filterbar.v100.mus.drop_excl_shapes", fallback: "取消比例排除"))
        case "drop.excl_formats":
            return make(.clearExcludedDomainsAndFormats, "square.stack.3d.up",
                        TroveL10n.t("filterbar.v100.mus.drop_excl_formats", fallback: "取消域与格式排除"))
        case "drop.excl_resolutions":
            return make(.clearExcludedResolutions, "viewfinder",
                        TroveL10n.t("filterbar.v100.mus.drop_excl_res", fallback: "取消分辨率排除"))
        case "drop.excl_dates":
            return make(.clearExcludedDates, "calendar.badge.minus",
                        TroveL10n.t("filterbar.v100.mus.drop_excl_dates", fallback: "取消时间排除"))
        case "drop.excl_triage":
            return make(.clearExcludedTriage, "checklist",
                        TroveL10n.t("filterbar.v100.mus.drop_excl_triage", fallback: "取消审片排除"))
        case "drop.exclusions":
            return make(.clearExclusions, "minus.circle",
                        TroveL10n.t("filterbar.v100.mus.drop_excl", fallback: "清除排除项"))
        case "drop.tok":
            let tokens = AppState.parseSearchDSLTokens(key.search)
            guard let i = Int(value), tokens.indices.contains(i) else { return nil }
            let tok = tokens[i]
            return make(.removeSearchToken(tok.index), "text.badge.minus",
                        TroveL10n.f("filterbar.v100.mus.drop_token", fallback: "移除 %@", tok.displayLabel),
                        TroveL10n.f("filterbar.v100.mus.drop_token_detail", fallback: "从搜索栏移除条件「%@」", tok.displayLabel))
        case "drop.search":
            return make(.clearSearchText, "magnifyingglass",
                        TroveL10n.t("filterbar.v100.mus.clear_search", fallback: "保留筛选 · 清空搜索词"),
                        key.search)
        default: return nil
        }
    }

    func apply(_ relaxation: FilterMUSRelaxation, appState: AppState) {
        switch relaxation.actionKind {
        case .setMinRating(let r):
            appState.filters.minRating = r
        case .clearExactRating(let fallbackMin):
            appState.filters.exactRating = nil
            appState.filters.minRating = fallbackMin
        case .clearColor:
            appState.filters.colorHex = nil
            appState.searchDSL.clearHarmonyColors()
        case .clearShape:
            appState.filters.shape = nil
        case .setResolution(let res):
            appState.filters.resolution = res
        case .setDateRange(let dr):
            appState.filters.dateRange = dr
        case .clearFormatAndDomain:
            appState.filters.formatKey = nil
            appState.filters.domain = nil
            appState.filters.representation = nil
        case .clearTriage:
            appState.filters.triageFilter = nil
        case .clearCamera:
            appState.filters.cameraFilter = ""
        case .clearLens:
            appState.filters.lensFilter = ""
        case .clearISO:
            appState.filters.minISO = nil
            appState.filters.maxISO = nil
        case .clearAperture:
            appState.filters.maxAperture = nil
        case .clearAI:
            appState.filters.aiGenerator = ""
            appState.filters.aiModel = ""
            appState.filters.aiLora = ""
            appState.filters.hasAIPromptOnly = false
        case .clearDuration:
            appState.filters.minDurationSec = nil
            appState.filters.maxDurationSec = nil
        case .clearSemanticExclusion:
            musSuggestions = []
            lastMUSKey = nil
            appState.clearSemanticExclusion()
            return
        case .clearExcludedColors:
            appState.filters.excludedColorHexes.removeAll()
        case .clearExcludedRatings:
            appState.filters.excludedRatings.removeAll()
        case .clearExcludedShapes:
            appState.filters.excludedShapes.removeAll()
        case .clearExcludedDomainsAndFormats:
            appState.filters.excludedDomains.removeAll()
            appState.filters.excludedRepresentations.removeAll()
            appState.filters.excludedFormatKeys.removeAll()
            appState.filters.excludedExts.removeAll()
        case .clearExcludedResolutions:
            appState.filters.excludedResolutions.removeAll()
        case .clearExcludedDates:
            appState.filters.excludedDateRanges.removeAll()
        case .clearExcludedTriage:
            appState.filters.excludedTriageFlags.removeAll()
        case .clearExclusions:
            appState.filters.clearAllExclusions()
        case .removeSearchToken(let tokenIdx):
            let trimmed = appState.searchText.trimmingCharacters(in: .whitespaces)
            let hasTilde = trimmed.hasPrefix("~")
            let body = hasTilde ? String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces) : appState.searchText
            let updated = AppState.removingSearchToken(at: tokenIdx, in: body)
            appState.searchText = (hasTilde && !updated.isEmpty) ? "~\(updated)" : updated
        case .clearSearchText:
            appState.searchText = ""
        case .clearAllFilters:
            appState.resetActiveFilters()
        }
        musSuggestions = []
        lastMUSKey = nil
        appState.runQueryAndLayout()
    }
}
