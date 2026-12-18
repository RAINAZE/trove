import Combine
import Foundation

enum CullAdvanceMode: String, CaseIterable {
    case off, rating, flag
}

/// Decoupled Search, DSL v3 Assist, Filter Bar, Semantic Search, and Random/Watch Sort store.
/// Held as a `let` constant by `AppState` so live search typing, facet refreshes, and semantic
/// scoring updates only re-evaluate search/filter subscribers instead of invalidating the full window.
@MainActor
final class SearchDSLStore: ObservableObject {
    static let semanticSensitivityDefaultsKey = "trove.semanticSensitivity"
    static let autoAdvanceOnCullDefaultsKey = "trove.autoAdvanceOnCull"

    @Published var searchText: String = ""
    @Published var filters: ActiveFilters = ActiveFilters()
    @Published var currentFacets: QueryFacets = .empty
    @Published var showFilterBar: Bool = false
    @Published var showAdvancedFilterDrawer: Bool = false
    @Published var showDSLAssistPopover: Bool = false
    @Published var recentSearches: [String] = []

    // Contract D (W4): Keyboard-navigable DSL autocomplete highlight index
    @Published var selectedCompletionIndex: Int = 0
    var liveCompletionCount: Int = 0

    // W12: Additional harmony swatches (up to 2 extra alongside `filters.colorHex`, max 3 total)
    @Published var harmonyColorHexes: [String] = []

    // W10: Pro Culling workflow — opt-in Auto-Advance on single-item rating/triage + Quick Cull Bar
    @Published var cullAdvance: CullAdvanceMode {
        didSet {
            if oldValue != cullAdvance, shouldPersistPreferences?() ?? true {
                UserDefaults.standard.set(cullAdvance.rawValue, forKey: Self.autoAdvanceOnCullDefaultsKey)
            }
        }
    }
    @Published var showCullSessionBar: Bool = false

    // W7: Sticky ⌥ X-Ray accessibility/hands-free toggle
    @Published var stickyXRayOverlay: Bool = false

    @Published var searchMode: SearchMode = .keyword
    @Published var semanticNegativeQuery: String = ""
    @Published var semanticSensitivity: SemanticSensitivity {
        didSet {
            if oldValue != semanticSensitivity, shouldPersistPreferences?() ?? true {
                UserDefaults.standard.set(semanticSensitivity.rawValue, forKey: Self.semanticSensitivityDefaultsKey)
            }
        }
    }
    @Published var semanticReferenceItemIdx: UInt32? = nil
    var matchSources = SearchMatchSources()
    @Published var semanticScoreById: [String: Float] = [:] {
        didSet { if semanticScoreById.isEmpty { matchSources = SearchMatchSources() } }
    }
    @Published var semanticLatencyMs: Double = 0
    @Published var isSemanticSearching: Bool = false
    @Published var isSemanticResultTruncated: Bool = false
    @Published var semanticStatusMessage: String? = nil

    // Library-wide semantic exclusion state (works independently of positive semantic search)
    @Published var semanticExcludedIds: Set<String> = []
    @Published var isSemanticExcluding: Bool = false
    @Published var isSemanticExclusionTruncated: Bool = false
    @Published var semanticExclusionLatencyMs: Double = 0
    @Published var semanticExclusionStatusMessage: String? = nil
    var semanticExclusionCacheKey: String = ""

    @Published var activeWhitelistIds: [String]? = nil
    @Published var randSeed: UInt64 = 0x5EED_0700
    @Published var videoShuffleSeed: UInt64? = nil
    @Published var watchSortOverride: AppState.WatchSortOverride? = nil

    /// Hook injected by `AppState` to gate persistence during `TROVE_VERIFY` live UI runs.
    var shouldPersistPreferences: (() -> Bool)? = nil

    init(userDefaults: UserDefaults = .standard) {
        self.semanticSensitivity = SemanticSensitivity(
            rawValue: userDefaults.string(forKey: Self.semanticSensitivityDefaultsKey) ?? ""
        ) ?? .balanced
        let key = Self.autoAdvanceOnCullDefaultsKey
        // For the previous on/off preference, keep advancing on decisions, never mid-rating.
        self.cullAdvance = userDefaults.string(forKey: key).flatMap(CullAdvanceMode.init(rawValue:))
            ?? (userDefaults.bool(forKey: key) ? .flag : .off)
    }

    // MARK: - Contract D (W4): DSL Autocomplete Keyboard Selection

    func moveCompletionSelection(delta: Int) {
        let count = liveCompletionCount
        guard count > 0 else {
            selectedCompletionIndex = 0
            return
        }
        let clampedCur = max(0, min(selectedCompletionIndex, count - 1))
        let next = (clampedCur + delta % count + count) % count
        selectedCompletionIndex = next
    }

    @discardableResult
    func acceptSelectedCompletion(into appState: AppState) -> Bool {
        let tokens = DSLAssistPopoverView.liveCompletionTokens(for: appState)
        liveCompletionCount = tokens.count
        guard !tokens.isEmpty else {
            selectedCompletionIndex = 0
            return false
        }
        let idx = max(0, min(selectedCompletionIndex, tokens.count - 1))
        let chosen = tokens[idx]
        appState.searchText = AppState.applyingDSLToken(
            chosen,
            to: appState.searchText,
            replacingTrailingPartial: true
        )
        selectedCompletionIndex = 0
        let decomp = DSLAssistPopoverView.decomposeHybridQuery(appState.searchText)
        if appState.isSemanticInputActive && (!decomp.freeText.isEmpty || appState.semanticReferenceItemIdx != nil) {
            appState.runSemanticSearch()
        } else {
            appState.runQueryAndLayoutAsync()
        }
        return true
    }

    // MARK: - W12: Multi-Color Harmony Helpers

    func normalizedHex(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let prefixed = trimmed.hasPrefix("#") ? trimmed.uppercased() : "#\(trimmed.uppercased())"
        return prefixed.count == 7 ? prefixed : nil
    }

    func toggleHarmonyColor(_ rawHex: String, primaryHex: String?) {
        guard let hex = normalizedHex(rawHex) else { return }
        if let primary = primaryHex?.uppercased(), primary == hex {
            return
        }
        if let existing = harmonyColorHexes.firstIndex(where: { $0.caseInsensitiveCompare(hex) == .orderedSame }) {
            harmonyColorHexes.remove(at: existing)
        } else {
            if harmonyColorHexes.count >= 2 {
                harmonyColorHexes.removeFirst()
            }
            harmonyColorHexes.append(hex)
        }
    }

    func removeHarmonyColor(_ rawHex: String) {
        harmonyColorHexes.removeAll { $0.caseInsensitiveCompare(rawHex) == .orderedSame }
    }

    func clearHarmonyColors() {
        if !harmonyColorHexes.isEmpty {
            harmonyColorHexes.removeAll()
        }
    }
}
