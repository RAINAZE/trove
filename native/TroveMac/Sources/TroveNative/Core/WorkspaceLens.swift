import Foundation
import SwiftUI

/// Modal Workspace Lens governing how the active canvas presents assets.
/// Built atop the single Metal 500k engine (plus native list table) without proliferating SwiftUI-per-card trees.
enum WorkspaceLens: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case autoAdaptive = "auto_adaptive"
    case mixedWall = "mixed_wall"
    case listTable = "list_table"
    case videoWall = "video_wall"
    case audioStrip = "audio_strip"
    case fontTryoutWall = "font_tryout_wall"
    case lutFilterWall = "lut_filter_wall"
    case typoReadGrid = "typo_read_grid"

    /// Rust `TroveLayoutParamsV3.mode` code for the wide horizontal 5-frame Video Filmstrip layout.
    static let videoFilmstripLayoutModeCode: UInt8 = 7

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .autoAdaptive: return TroveL10n.t("lens.auto", fallback: "自适应")
        case .mixedWall: return TroveL10n.t("lens.mixed_wall", fallback: "混排墙")
        case .listTable: return TroveL10n.t("lens.list", fallback: "列表")
        case .videoWall: return TroveL10n.t("lens.video_wall", fallback: "视频审片墙")
        case .audioStrip: return TroveL10n.t("lens.audio_strip", fallback: "声波条带")
        case .fontTryoutWall: return TroveL10n.t("lens.font_wall", fallback: "字体试字墙")
        case .lutFilterWall: return TroveL10n.t("lens.lut_wall", fallback: "LUT 滤镜墙")
        case .typoReadGrid: return TroveL10n.t("lens.typo_grid", fallback: "文字排版网格")
        }
    }

    var sfSymbol: String {
        switch self {
        case .autoAdaptive: return "sparkles.rectangle.stack"
        case .mixedWall: return "rectangle.3.group"
        case .listTable: return "list.bullet"
        case .videoWall: return "film.stack"
        case .audioStrip: return "waveform.path.ecg"
        case .fontTryoutWall: return "textformat.size"
        case .lutFilterWall: return "camera.filters"
        case .typoReadGrid: return "text.justify.left"
        }
    }

    /// Maps a concrete lens to the Rust `TroveLayoutParamsV3.mode` code (`0..=7`),
    /// or `nil` when the user's standard `WallLayoutMode` (`0..=3`) should be used.
    var layoutModeOverrideCode: UInt8? {
        layoutModeOverrideCode(videoDisplayMode: .grid)
    }

    /// Maps a concrete lens + active Video Wall display mode to Rust `TroveLayoutParamsV3.mode` (`0..=7`).
    /// Returns `7` (`videoFilmstrip`) when `self == .videoWall && videoDisplayMode == .filmstrip`.
    func layoutModeOverrideCode(videoDisplayMode: VideoWallDisplayMode) -> UInt8? {
        switch self {
        case .autoAdaptive, .mixedWall:
            return nil
        case .videoWall:
            return videoDisplayMode == .filmstrip ? Self.videoFilmstripLayoutModeCode : nil
        case .listTable:
            return WallLayoutMode.list.rawValue
        case .audioStrip:
            return WallLayoutMode.list.rawValue
        case .typoReadGrid:
            return 4 // typoGrid
        case .fontTryoutWall:
            return 5 // fontWall
        case .lutFilterWall:
            return WallLayoutMode.grid.rawValue
        }
    }

    /// True if this lens renders a specialized contextual strip inside ContentView Layer-2.
    var showsContextStrip: Bool {
        switch self {
        case .videoWall, .fontTryoutWall, .lutFilterWall, .audioStrip:
            return true
        case .autoAdaptive, .mixedWall, .listTable, .typoReadGrid:
            return false
        }
    }

    /// Lenses presented in the compact toolbar switcher menu.
    /// `.typoReadGrid` is intentionally omitted (retained as an enum case only for persisted state compatibility).
    static let selectableCases: [WorkspaceLens] = [
        .autoAdaptive,
        .mixedWall,
        .listTable,
        .videoWall,
        .fontTryoutWall,
        .audioStrip,
        .lutFilterWall,
    ]
}

/// Observable state container managing per-scope Workspace Lens preferences and smart suggestions.
/// Strictly uses `ObservableObject` + `@Published` (zero `@Observable` macro per AGENTS.md).
@MainActor
final class WorkspaceLensState: ObservableObject {
    @Published var activeLens: WorkspaceLens = .autoAdaptive
    @Published var resolvedLens: WorkspaceLens = .mixedWall
    @Published var suggestedLens: WorkspaceLens? = nil
    /// Synchronized mirror of `FontLensState.expandFamilies` consumed by `layoutLensFlags(collapseCompounds:)`.
    @Published var expandFontFamilies: Bool = false
    /// Tracks the active library-item reference ID for `.lutFilterWall` so switching libraries
    /// resets cleanly and persisting/restoring per-library LUT references stays synchronized.
    @Published var lutReferenceItemId: String? = nil

    /// Active library identifier used to scope persisted per-scope lens overrides so switching
    /// libraries never leaks `.all` / folder lens overrides across unrelated libraries.
    var activeLibraryKey: String = ""
    /// Mirrors `AppState.shouldPersistUserPreferences` (disabled in Live UI verification mode).
    var shouldPersistPreferences: Bool = true

    private static let scopeMemoryKey = "trove.workspace.lensByScope"
    private var scopeOverrides: [String: String] = [:]

    init() {
        if let saved = UserDefaults.standard.dictionary(forKey: Self.scopeMemoryKey) as? [String: String] {
            self.scopeOverrides = saved
        }
        self.expandFontFamilies = UserDefaults.standard.bool(forKey: FontLensState.expandFamiliesDefaultsKey)
    }

    /// Persistence key combining the active library key (when present) and canonical scope key.
    private func persistenceKey(for scope: SidebarScope, libraryKey: String? = nil) -> String {
        let base = Self.scopeKey(for: scope)
        let libKey = (libraryKey ?? activeLibraryKey).trimmingCharacters(in: .whitespacesAndNewlines)
        return libKey.isEmpty ? base : "\(libKey)::\(base)"
    }

    /// Canonical persistence key for a sidebar scope.
    static func scopeKey(for scope: SidebarScope) -> String {
        switch scope {
        case .all: return "all"
        case .inbox: return "inbox"
        case .unfiled: return "unfiled"
        case .untagged: return "untagged"
        case .missing: return "missing"
        case .cloudOnly: return "cloudOnly"
        case .trash: return "trash"
        case .triagePick: return "triagePick"
        case .triageReject: return "triageReject"
        case .stacks: return "stacks"
        case .people: return "people"
        case .moodboards: return "moodboards"
        case .folder(let id): return "folder:\(id)"
        case .smartFolder(let id): return "smart:\(id)"
        case .tag(let t): return "tag:\(t)"
        case .person(let p): return "person:\(p)"
        case .format(let f): return "format:\(f)"
        case .ext(let e): return "ext:\(e)"
        case .domain(let d): return "domain:\(d.wireKey)"
        }
    }

    /// Default recommended lens when the user navigates into a dedicated domain scope.
    static func recommendedLens(for scope: SidebarScope) -> WorkspaceLens? {
        switch scope {
        case .domain(.motionVideo), .format("video"):
            return .videoWall
        case .domain(.typography), .format("font"):
            return .fontTryoutWall
        case .domain(.audioSound), .format("audio"):
            return .audioStrip
        default:
            return nil
        }
    }

    /// Re-evaluates active/resolved/suggested lens whenever the user switches sidebar scope or library.
    func applyScopeChange(
        _ scope: SidebarScope,
        fallbackLayoutMode: WallLayoutMode,
        libraryKey: String? = nil
    ) {
        if let explicitLibKey = libraryKey {
            activeLibraryKey = explicitLibKey
        }
        let key = persistenceKey(for: scope)
        if let raw = scopeOverrides[key], let saved = WorkspaceLens(rawValue: raw), saved != .typoReadGrid {
            activeLens = saved
        } else {
            activeLens = .autoAdaptive
        }
        resolve(for: scope, fallbackLayoutMode: fallbackLayoutMode)
    }

    /// Explicitly sets the user's preferred lens for the current scope and persists it per library.
    func setLens(
        _ lens: WorkspaceLens,
        for scope: SidebarScope,
        fallbackLayoutMode: WallLayoutMode,
        libraryKey: String? = nil,
        persist: Bool? = nil
    ) {
        if let explicitLibKey = libraryKey {
            activeLibraryKey = explicitLibKey
        }
        let effectiveLens: WorkspaceLens = (lens == .typoReadGrid) ? .mixedWall : lens
        let key = persistenceKey(for: scope)
        activeLens = effectiveLens
        if effectiveLens == .autoAdaptive {
            scopeOverrides.removeValue(forKey: key)
        } else {
            scopeOverrides[key] = effectiveLens.rawValue
        }
        if persist ?? shouldPersistPreferences {
            UserDefaults.standard.set(scopeOverrides, forKey: Self.scopeMemoryKey)
        }
        resolve(for: scope, fallbackLayoutMode: fallbackLayoutMode)
    }

    /// Computes `resolvedLens` and `suggestedLens` without surprising jumps in mixed folders.
    func resolve(for scope: SidebarScope, fallbackLayoutMode: WallLayoutMode) {
        let rec = Self.recommendedLens(for: scope)
        if activeLens == .autoAdaptive || activeLens == .typoReadGrid {
            if let rec {
                // Dedicated domain scopes automatically engage their tailored lens if Phase-ready;
                // mixed scopes default cleanly to mixedWall / listTable matching WallLayoutMode.
                resolvedLens = rec
                suggestedLens = nil
            } else {
                resolvedLens = (fallbackLayoutMode == .list) ? .listTable : .mixedWall
                suggestedLens = nil
            }
        } else {
            resolvedLens = activeLens
            suggestedLens = (rec != nil && rec != activeLens) ? rec : nil
        }
    }

    /// Evaluates dynamic facet dominance (`>= 80%`) for arbitrary folders/smart folders,
    /// surfacing a non-intrusive one-click suggestion pill without forcefully hijacking layout.
    func updateSuggestionFromDomainCounts(
        _ counts: [DomainStat],
        total: Int,
        scope: SidebarScope,
        lutCount: Int = 0
    ) {
        guard total >= 4 else {
            suggestedLens = nil
            return
        }
        guard activeLens == .autoAdaptive || activeLens == .mixedWall else {
            suggestedLens = nil
            return
        }
        let isLutExtScope: Bool = {
            if case .ext(let ext) = scope {
                let norm = AssetTaxonomy.normalizeExt(ext)
                return norm == "cube" || norm == "3dl" || norm == "look"
            }
            return false
        }()
        if isLutExtScope || (lutCount > 0 && Double(lutCount) / Double(total) >= 0.80) {
            suggestedLens = (resolvedLens == .lutFilterWall) ? nil : .lutFilterWall
            return
        }
        if case .domain = scope {
            suggestedLens = nil
            return
        }
        guard let dominant = counts.max(by: { $0.count < $1.count }),
              Double(dominant.count) / Double(total) >= 0.80
        else {
            suggestedLens = nil
            return
        }
        switch dominant.domain {
        case .motionVideo:
            suggestedLens = (resolvedLens == .videoWall) ? nil : .videoWall
        case .typography:
            suggestedLens = (resolvedLens == .fontTryoutWall) ? nil : .fontTryoutWall
        case .audioSound:
            suggestedLens = (resolvedLens == .audioStrip) ? nil : .audioStrip
        default:
            suggestedLens = nil
        }
    }

    /// Builds `TroveLayoutParamsV3.lens_flags` byte (`bit 0 = collapse_compounds`, `bit 1 = expand_font_family`).
    func layoutLensFlags(collapseCompounds: Bool) -> UInt8 {
        var flags: UInt8 = 0
        if collapseCompounds { flags |= (1 << 0) }
        if expandFontFamilies && resolvedLens == .fontTryoutWall { flags |= (1 << 1) }
        return flags
    }
}
