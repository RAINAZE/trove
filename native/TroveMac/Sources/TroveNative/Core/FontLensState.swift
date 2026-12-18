import Combine
import Foundation

enum FontCJKFilter: String, CaseIterable, Identifiable, Sendable, Codable {
    case all = ""
    case any = "any"
    case sc = "sc"
    case tc = "tc"
    case jp = "jp"
    case kr = "kr"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("font.filter.cjk_all", fallback: "全部字库")
        case .any: return TroveL10n.t("font.filter.cjk_any", fallback: "含中日韩")
        case .sc: return TroveL10n.t("font.filter.cjk_sc", fallback: "简体中文")
        case .tc: return TroveL10n.t("font.filter.cjk_tc", fallback: "繁体中文")
        case .jp: return TroveL10n.t("font.filter.cjk_jp", fallback: "日文")
        case .kr: return TroveL10n.t("font.filter.cjk_kr", fallback: "韩文")
        }
    }
}

enum FontStyleFilter: String, CaseIterable, Identifiable, Sendable, Codable {
    case all = ""
    case sans = "sans"
    case serif = "serif"
    case mono = "mono"
    case display = "display"
    case handwriting = "handwriting"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("font.filter.style_all", fallback: "全部风格")
        case .sans: return TroveL10n.t("font.filter.style_sans", fallback: "无衬线")
        case .serif: return TroveL10n.t("font.filter.style_serif", fallback: "衬线")
        case .mono: return TroveL10n.t("font.filter.style_mono", fallback: "等宽")
        case .display: return TroveL10n.t("font.filter.style_display", fallback: "展示")
        case .handwriting: return TroveL10n.t("font.filter.style_handwriting", fallback: "手写")
        }
    }
}

/// Shared by the live font wall and v1 saved queries.
struct FontLensFilters: Codable, Equatable, Sendable {
    var cjk: FontCJKFilter = .all
    var style: FontStyleFilter = .all
    var commercial = false

    var queryTokens: [String] {
        var tokens: [String] = []
        if cjk != .all { tokens.append("cjk:\(cjk.rawValue)") }
        if commercial { tokens.append("license:commercial") }
        if style != .all { tokens.append("fontstyle:\(style.rawValue)") }
        return tokens
    }
}

/// Dedicated `ObservableObject` state driving the Phase 1 Live Font Tryout Wall
/// (32ms debounced global tryout input, point size, CJK/License/Style quick filters, family expand toggle).
/// Strictly uses `ObservableObject` + `@Published` (zero `@Observable` macro per AGENTS.md).
@MainActor
final class FontLensState: ObservableObject {
    static let sampleTextDefaultsKey = "trove.fontLens.sampleText"
    static let pointSizeDefaultsKey = "trove.fontLens.pointSize"
    static let expandFamiliesDefaultsKey = "trove.fontLens.expandFamilies"

    @Published var draftText: String {
        didSet {
            guard oldValue != draftText else { return }
            scheduleDebounce()
        }
    }
    @Published private(set) var liveText: String
    @Published var pointSize: Double = 28.0 {
        didSet {
            guard abs(oldValue - pointSize) >= 0.25 else { return }
            if shouldPersistPreferences {
                UserDefaults.standard.set(pointSize, forKey: Self.pointSizeDefaultsKey)
            }
            generation &+= 1
            onRenderParamsChanged?()
        }
    }
    @Published var filters = FontLensFilters()
    @Published var expandFamilies: Bool = false {
        didSet {
            guard oldValue != expandFamilies else { return }
            if linkedLensState?.expandFontFamilies != expandFamilies {
                linkedLensState?.expandFontFamilies = expandFamilies
            }
            if shouldPersistPreferences {
                UserDefaults.standard.set(expandFamilies, forKey: Self.expandFamiliesDefaultsKey)
            }
        }
    }
    @Published private(set) var generation: UInt64 = 1

    var shouldPersistPreferences: Bool = true
    weak var linkedLensState: WorkspaceLensState? = nil
    var onRenderParamsChanged: (() -> Void)?
    private var debounceWork: DispatchWorkItem?

    init() {
        let ud = UserDefaults.standard
        let defaultSample = TroveL10n.t("font.tryout.default_sample", fallback: "永和九年，岁在癸丑 · The quick brown fox 0123456789")
        let savedSample = ud.string(forKey: Self.sampleTextDefaultsKey)
        let initial = (savedSample != nil && !(savedSample ?? "").isEmpty) ? (savedSample ?? defaultSample) : defaultSample
        self.draftText = initial
        self.liveText = initial

        if ud.object(forKey: Self.pointSizeDefaultsKey) != nil {
            let savedPt = ud.double(forKey: Self.pointSizeDefaultsKey)
            if savedPt >= 14.0 && savedPt <= 144.0 {
                self.pointSize = savedPt
            }
        }
        self.expandFamilies = ud.bool(forKey: Self.expandFamiliesDefaultsKey)
    }

    func applySampleTextImmediately(_ text: String) {
        debounceWork?.cancel()
        debounceWork = nil
        draftText = text
        liveText = text
        if shouldPersistPreferences {
            UserDefaults.standard.set(text, forKey: Self.sampleTextDefaultsKey)
        }
        generation &+= 1
        onRenderParamsChanged?()
    }

    private func scheduleDebounce() {
        debounceWork?.cancel()
        let nextText = draftText
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.liveText = nextText
            if self.shouldPersistPreferences {
                UserDefaults.standard.set(nextText, forKey: Self.sampleTextDefaultsKey)
            }
            self.generation &+= 1
            self.onRenderParamsChanged?()
        }
        debounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.032, execute: work)
    }

    var hasActiveFontFilters: Bool { filters != FontLensFilters() }

    func resetFilters() {
        if hasActiveFontFilters { filters = FontLensFilters() }
    }
}
