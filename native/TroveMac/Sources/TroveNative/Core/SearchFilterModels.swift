import Foundation
import SwiftUI

enum SearchMode: String, CaseIterable, Codable {
    case keyword
    case semantic
}

// `WallLayoutMode`, `GridFitMode`, and `WallHDRDisplayMode` live in `Core/WorkspaceModels.swift`
// so pure-Foundation models and `WallZoomMath` compile without AppKit/SwiftUI/FFI dependencies.

enum SortField: String, CaseIterable, Identifiable, Codable {
    case btime
    case mtime
    case name
    case star
    case size
    case px
    case ext
    case duration
    case color
    case random
    case relevance

    var id: String { rawValue }

    var label: String {
        switch self {
        case .btime: return TroveL10n.t("model.sort.btime", fallback: "导入时间")
        case .mtime: return TroveL10n.t("model.sort.mtime", fallback: "修改时间")
        case .name: return TroveL10n.t("model.sort.name", fallback: "名称")
        case .star: return TroveL10n.t("model.sort.star", fallback: "评分")
        case .size: return TroveL10n.t("model.sort.size", fallback: "文件大小")
        case .px: return TroveL10n.t("model.sort.px", fallback: "分辨率")
        case .ext: return TroveL10n.t("model.sort.ext", fallback: "格式类型")
        case .duration: return TroveL10n.t("model.sort.duration", fallback: "时长")
        case .color: return TroveL10n.t("model.sort.color", fallback: "色彩 (OKLCH)")
        case .random: return TroveL10n.t("model.sort.random", fallback: "随机漫游")
        case .relevance: return TroveL10n.t("model.sort.relevance", fallback: "语义相关度")
        }
    }

    static var standardCases: [SortField] {
        allCases.filter { $0 != .relevance }
    }
}

enum SortDirection: String, CaseIterable, Codable {
    case desc
    case asc

    var label: String {
        self == .desc
            ? TroveL10n.t("model.sort.desc", fallback: "降序")
            : TroveL10n.t("model.sort.asc", fallback: "升序")
    }

    var sfSymbol: String {
        self == .desc ? "arrow.down" : "arrow.up"
    }
}

enum ShapeFilter: String, CaseIterable, Identifiable, Codable {
    case landscape = "landscape"
    case portrait = "portrait"
    case square = "square"
    case panoLandscape = "panoramic-landscape"
    case panoPortrait = "panoramic-portrait"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .landscape: return TroveL10n.t("model.shape.landscape", fallback: "横图")
        case .portrait: return TroveL10n.t("model.shape.portrait", fallback: "竖图")
        case .square: return TroveL10n.t("model.shape.square", fallback: "方图")
        case .panoLandscape: return TroveL10n.t("model.shape.pano_land", fallback: "全景横")
        case .panoPortrait: return TroveL10n.t("model.shape.pano_port", fallback: "全景竖")
        }
    }
}

struct PaletteFilterPreset: Identifiable, Hashable {
    let id: String
    let labelKey: String
    let fallbackLabel: String
    let hex: String
    let color: Color
    let isGrayscale: Bool

    var label: String {
        TroveL10n.t(labelKey, fallback: fallbackLabel)
    }

    static let presets: [PaletteFilterPreset] = [
        .init(id: "red", labelKey: "model.color.red", fallbackLabel: "红", hex: "#FF3B30", color: Color(red: 1.0, green: 0.23, blue: 0.19), isGrayscale: false),
        .init(id: "orange", labelKey: "model.color.orange", fallbackLabel: "橙", hex: "#FF9500", color: Color(red: 1.0, green: 0.58, blue: 0.0), isGrayscale: false),
        .init(id: "yellow", labelKey: "model.color.yellow", fallbackLabel: "黄", hex: "#FFCC00", color: Color(red: 1.0, green: 0.80, blue: 0.0), isGrayscale: false),
        .init(id: "green", labelKey: "model.color.green", fallbackLabel: "绿", hex: "#34C759", color: Color(red: 0.20, green: 0.78, blue: 0.35), isGrayscale: false),
        .init(id: "cyan", labelKey: "model.color.cyan", fallbackLabel: "青", hex: "#32ADE6", color: Color(red: 0.20, green: 0.68, blue: 0.90), isGrayscale: false),
        .init(id: "blue", labelKey: "model.color.blue", fallbackLabel: "蓝", hex: "#007AFF", color: Color(red: 0.0, green: 0.48, blue: 1.0), isGrayscale: false),
        .init(id: "purple", labelKey: "model.color.purple", fallbackLabel: "紫", hex: "#AF52DE", color: Color(red: 0.69, green: 0.32, blue: 0.87), isGrayscale: false),
        .init(id: "pink", labelKey: "model.color.pink", fallbackLabel: "粉", hex: "#F45FB5", color: Color(red: 0.96, green: 0.37, blue: 0.71), isGrayscale: false),
        .init(id: "gray", labelKey: "model.color.gray", fallbackLabel: "黑白灰", hex: "grayscale", color: Color(white: 0.55), isGrayscale: true),
    ]
}

enum ResolutionFilter: String, CaseIterable, Identifiable, Codable {
    case uhd = "uhd"
    case hd = "hd"
    case small = "small"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .uhd: return "4K+"
        case .hd: return "HD+"
        case .small: return TroveL10n.t("model.res.small", fallback: "小图 (<1280)")
        }
    }
}

enum DateRangeFilter: String, CaseIterable, Identifiable, Codable {
    case today = "today"
    case week7 = "week7"
    case month30 = "month30"
    case year = "year"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .today: return TroveL10n.t("model.date.today", fallback: "今天")
        case .week7: return TroveL10n.t("model.date.week7", fallback: "近 7 天")
        case .month30: return TroveL10n.t("model.date.month30", fallback: "近 30 天")
        case .year: return TroveL10n.t("model.date.year", fallback: "今年")
        }
    }

    static var yearDays: Int {
        Calendar.current.ordinality(of: .day, in: .year, for: Date()) ?? 365
    }
}

enum TagFilterMatchMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case and = "AND"
    case or = "OR"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .and: return TroveL10n.t("model.tag_match.and", fallback: "同时满足 (AND)")
        case .or: return TroveL10n.t("model.tag_match.or", fallback: "任一满足 (OR)")
        }
    }
}

struct ActiveFilters: Equatable, Codable {
    /// nil = off, 0 = exact unrated, 1...5 = >= N stars
    var minRating: Int? = nil
    var exactRating: Int? = nil
    var formatKey: String? = nil
    var colorHex: String? = nil
    var toneOptics = ToneOpticsFilterState()
    var shape: ShapeFilter? = nil
    var resolution: ResolutionFilter? = nil
    var dateRange: DateRangeFilter? = nil

    var excludedTags: [String] = []
    var excludedExts: [String] = []
    var excludedShapes: [ShapeFilter] = []
    var excludedRatings: [Int] = []
    var excludedDomains: [AssetDomain] = []
    var excludedRepresentations: [AssetRepresentation] = []
    var excludedFormatKeys: [String] = []
    var excludedResolutions: [ResolutionFilter] = []
    var excludedDateRanges: [DateRangeFilter] = []
    var excludedTriageFlags: [TriageFlag] = []
    var excludedColorHexes: [String] = []
    var excludedTraits: [String] = []
    var excludedAIGenerators: [String] = []
    var excludeAIPrompt: Bool = false

    var person: String? = nil
    var peopleQuery: PeopleQuery? = nil
    var triageFilter: TriageFlag? = nil

    // v0.8.0 Advanced Filter Drawer dimensions
    var cameraFilter: String = ""
    var lensFilter: String = ""
    var minISO: Int? = nil
    var maxISO: Int? = nil
    var maxAperture: Double? = nil
    var aiGenerator: String = ""
    var aiModel: String = ""
    var aiLora: String = ""
    var hasAIPromptOnly: Bool = false
    var minDurationSec: Double? = nil
    var maxDurationSec: Double? = nil
    var customDateFrom: Date? = nil
    var customDateTo: Date? = nil
    var requiredTags: [String] = []
    var tagMatchMode: TagFilterMatchMode = .and

    // v0.9.0 Multi-modal Taxonomy Filters
    var domain: AssetDomain? = nil
    var representation: AssetRepresentation? = nil
    var requiredTraits: [String] = []

    var totalExclusionCount: Int {
        excludedTags.count
            + excludedExts.count
            + excludedShapes.count
            + excludedRatings.count
            + excludedDomains.count
            + excludedRepresentations.count
            + excludedFormatKeys.count
            + excludedResolutions.count
            + excludedDateRanges.count
            + excludedTriageFlags.count
            + excludedColorHexes.count
            + excludedTraits.count
            + excludedAIGenerators.count
            + (excludeAIPrompt ? 1 : 0)
    }

    var hasAnyExclusion: Bool {
        totalExclusionCount > 0
    }

    var hasAdvancedFilters: Bool {
        !cameraFilter.trimmingCharacters(in: .whitespaces).isEmpty
            || !lensFilter.trimmingCharacters(in: .whitespaces).isEmpty
            || minISO != nil || maxISO != nil || maxAperture != nil
            || !aiGenerator.trimmingCharacters(in: .whitespaces).isEmpty
            || !aiModel.trimmingCharacters(in: .whitespaces).isEmpty
            || !aiLora.trimmingCharacters(in: .whitespaces).isEmpty
            || hasAIPromptOnly
            || excludeAIPrompt
            || !excludedAIGenerators.isEmpty
            || minDurationSec != nil || maxDurationSec != nil
            || customDateFrom != nil || customDateTo != nil
            || !requiredTags.isEmpty
            || !requiredTraits.isEmpty
            || !excludedTraits.isEmpty
            || representation != nil
    }

    var advancedFilterCount: Int {
        var c = 0
        if !cameraFilter.trimmingCharacters(in: .whitespaces).isEmpty { c += 1 }
        if !lensFilter.trimmingCharacters(in: .whitespaces).isEmpty { c += 1 }
        if minISO != nil || maxISO != nil { c += 1 }
        if maxAperture != nil { c += 1 }
        if !aiGenerator.trimmingCharacters(in: .whitespaces).isEmpty { c += 1 }
        if !excludedAIGenerators.isEmpty { c += excludedAIGenerators.count }
        if !aiModel.trimmingCharacters(in: .whitespaces).isEmpty { c += 1 }
        if !aiLora.trimmingCharacters(in: .whitespaces).isEmpty { c += 1 }
        if hasAIPromptOnly || excludeAIPrompt { c += 1 }
        if minDurationSec != nil || maxDurationSec != nil { c += 1 }
        if customDateFrom != nil || customDateTo != nil { c += 1 }
        if !requiredTags.isEmpty { c += 1 }
        if !requiredTraits.isEmpty { c += requiredTraits.count }
        if !excludedTraits.isEmpty { c += excludedTraits.count }
        if representation != nil { c += 1 }
        return c
    }

    var isActive: Bool {
        minRating != nil || exactRating != nil || formatKey != nil || domain != nil || colorHex != nil
            || toneOptics.isActive
            || shape != nil || resolution != nil || dateRange != nil
            || hasAnyExclusion
            || person != nil || peopleQuery != nil || triageFilter != nil
            || hasAdvancedFilters
    }

    var activeCount: Int {
        var c = 0
        if minRating != nil || exactRating != nil { c += 1 }
        if formatKey != nil { c += 1 }
        if domain != nil { c += 1 }
        if colorHex != nil { c += 1 }
        c += toneOptics.activeCount
        if shape != nil { c += 1 }
        if resolution != nil { c += 1 }
        if dateRange != nil { c += 1 }
        c += excludedTags.count + excludedExts.count + excludedShapes.count
            + excludedRatings.count + excludedDomains.count + excludedRepresentations.count
            + excludedFormatKeys.count + excludedResolutions.count + excludedDateRanges.count
            + excludedTriageFlags.count + excludedColorHexes.count
        if person != nil { c += 1 }
        if peopleQuery != nil { c += 1 }
        if triageFilter != nil { c += 1 }
        c += advancedFilterCount
        return c
    }

    mutating func clearAllExclusions() {
        excludedTags.removeAll()
        excludedExts.removeAll()
        excludedShapes.removeAll()
        excludedRatings.removeAll()
        excludedDomains.removeAll()
        excludedRepresentations.removeAll()
        excludedFormatKeys.removeAll()
        excludedResolutions.removeAll()
        excludedDateRanges.removeAll()
        excludedTriageFlags.removeAll()
        excludedColorHexes.removeAll()
        excludedTraits.removeAll()
        excludedAIGenerators.removeAll()
        excludeAIPrompt = false
    }

    mutating func clear() {
        minRating = nil
        exactRating = nil
        formatKey = nil
        domain = nil
        representation = nil
        requiredTraits.removeAll()
        colorHex = nil
        toneOptics.clearAll()
        shape = nil
        resolution = nil
        dateRange = nil
        clearAllExclusions()
        person = nil
        peopleQuery = nil
        triageFilter = nil
        cameraFilter = ""
        lensFilter = ""
        minISO = nil
        maxISO = nil
        maxAperture = nil
        aiGenerator = ""
        aiModel = ""
        aiLora = ""
        hasAIPromptOnly = false
        minDurationSec = nil
        maxDurationSec = nil
        customDateFrom = nil
        customDateTo = nil
        requiredTags.removeAll()
        tagMatchMode = .and
    }

    // MARK: - Conflict-Free Include / Exclude Toggle Helpers

    mutating func toggleIncludeExactRating(_ star: Int) {
        if exactRating == star {
            exactRating = nil
        } else {
            minRating = nil
            exactRating = star
            excludedRatings.removeAll { $0 == star }
        }
    }

    mutating func toggleIncludeMinRating(_ minStar: Int) {
        if minRating == minStar && exactRating == nil {
            minRating = nil
        } else {
            exactRating = nil
            minRating = minStar
            excludedRatings.removeAll { $0 >= minStar }
        }
    }

    mutating func toggleExcludeRating(_ star: Int) {
        if excludedRatings.contains(star) {
            excludedRatings.removeAll { $0 == star }
        } else {
            if exactRating == star { exactRating = nil }
            if star == 0 && minRating == 0 { minRating = nil }
            excludedRatings.append(star)
            excludedRatings.sort()
        }
    }

    mutating func toggleExcludeRatingAtLeast(_ minStar: Int) {
        let range = Array(minStar...5)
        let allExcluded = range.allSatisfy { excludedRatings.contains($0) }
        if allExcluded {
            excludedRatings.removeAll { $0 >= minStar }
        } else {
            if let er = exactRating, er >= minStar { exactRating = nil }
            if let mr = minRating, mr >= minStar { minRating = nil }
            for s in range where !excludedRatings.contains(s) {
                excludedRatings.append(s)
            }
            excludedRatings.sort()
        }
    }

    mutating func toggleIncludeShape(_ sh: ShapeFilter) {
        if shape == sh {
            shape = nil
        } else {
            shape = sh
            excludedShapes.removeAll { $0 == sh }
        }
    }

    mutating func toggleExcludeShape(_ sh: ShapeFilter) {
        if excludedShapes.contains(sh) {
            excludedShapes.removeAll { $0 == sh }
        } else {
            if shape == sh { shape = nil }
            excludedShapes.append(sh)
        }
    }

    mutating func toggleIncludeDomain(_ d: AssetDomain) {
        if domain == d {
            domain = nil
        } else {
            domain = d
            formatKey = nil
            excludedDomains.removeAll { $0 == d }
        }
    }

    mutating func toggleExcludeDomain(_ d: AssetDomain) {
        if excludedDomains.contains(d) {
            excludedDomains.removeAll { $0 == d }
        } else {
            if domain == d { domain = nil }
            excludedDomains.append(d)
        }
    }

    mutating func toggleIncludeRepresentation(_ rep: AssetRepresentation) {
        if representation == rep {
            representation = nil
        } else {
            representation = rep
            formatKey = nil
            excludedRepresentations.removeAll { $0 == rep }
        }
    }

    mutating func toggleExcludeRepresentation(_ rep: AssetRepresentation) {
        if excludedRepresentations.contains(rep) {
            excludedRepresentations.removeAll { $0 == rep }
        } else {
            if representation == rep { representation = nil }
            excludedRepresentations.append(rep)
        }
    }

    mutating func toggleIncludeFormatKey(_ fk: String) {
        if formatKey == fk {
            formatKey = nil
        } else {
            formatKey = fk
            domain = nil
            representation = nil
            excludedFormatKeys.removeAll { $0 == fk }
        }
    }

    mutating func toggleExcludeFormatKey(_ fk: String) {
        if excludedFormatKeys.contains(fk) {
            excludedFormatKeys.removeAll { $0 == fk }
        } else {
            if formatKey == fk { formatKey = nil }
            excludedFormatKeys.append(fk)
        }
    }

    mutating func toggleExcludeExt(_ ext: String) {
        let clean = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return }
        if excludedExts.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) {
            excludedExts.removeAll { $0.caseInsensitiveCompare(clean) == .orderedSame }
        } else {
            excludedExts.append(clean)
        }
    }

    mutating func toggleIncludeResolution(_ res: ResolutionFilter) {
        if resolution == res {
            resolution = nil
        } else {
            resolution = res
            excludedResolutions.removeAll { $0 == res }
        }
    }

    mutating func toggleExcludeResolution(_ res: ResolutionFilter) {
        if excludedResolutions.contains(res) {
            excludedResolutions.removeAll { $0 == res }
        } else {
            if resolution == res { resolution = nil }
            excludedResolutions.append(res)
        }
    }

    mutating func toggleIncludeDateRange(_ dr: DateRangeFilter) {
        if dateRange == dr {
            dateRange = nil
        } else {
            dateRange = dr
            excludedDateRanges.removeAll { $0 == dr }
        }
    }

    mutating func toggleExcludeDateRange(_ dr: DateRangeFilter) {
        if excludedDateRanges.contains(dr) {
            excludedDateRanges.removeAll { $0 == dr }
        } else {
            if dateRange == dr { dateRange = nil }
            excludedDateRanges.append(dr)
        }
    }

    mutating func toggleIncludeTriage(_ tf: TriageFlag) {
        if triageFilter == tf {
            triageFilter = nil
        } else {
            triageFilter = tf
            excludedTriageFlags.removeAll { $0 == tf }
        }
    }

    mutating func toggleExcludeTriage(_ tf: TriageFlag) {
        if excludedTriageFlags.contains(tf) {
            excludedTriageFlags.removeAll { $0 == tf }
        } else {
            if triageFilter == tf { triageFilter = nil }
            excludedTriageFlags.append(tf)
        }
    }

    mutating func toggleIncludeColor(_ hex: String) {
        if colorHex == hex {
            colorHex = nil
        } else {
            colorHex = hex
            excludedColorHexes.removeAll { $0.caseInsensitiveCompare(hex) == .orderedSame }
        }
    }

    mutating func toggleExcludeColor(_ hex: String) {
        if excludedColorHexes.contains(where: { $0.caseInsensitiveCompare(hex) == .orderedSame }) {
            excludedColorHexes.removeAll { $0.caseInsensitiveCompare(hex) == .orderedSame }
        } else {
            if colorHex?.caseInsensitiveCompare(hex) == .orderedSame {
                colorHex = nil
            }
            excludedColorHexes.append(hex)
        }
    }

    mutating func toggleIncludeTrait(_ key: String) {
        if requiredTraits.contains(key) {
            requiredTraits.removeAll { $0 == key }
        } else {
            excludedTraits.removeAll { $0 == key }
            requiredTraits.append(key)
        }
    }

    mutating func toggleExcludeTrait(_ key: String) {
        if excludedTraits.contains(key) {
            excludedTraits.removeAll { $0 == key }
        } else {
            requiredTraits.removeAll { $0 == key }
            excludedTraits.append(key)
        }
    }

    mutating func toggleIncludeTag(_ tag: String) {
        let clean = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if requiredTags.contains(clean) {
            requiredTags.removeAll { $0 == clean }
        } else {
            excludedTags.removeAll { $0 == clean }
            requiredTags.append(clean)
        }
    }

    mutating func toggleExcludeTag(_ tag: String) {
        let clean = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if excludedTags.contains(clean) {
            excludedTags.removeAll { $0 == clean }
        } else {
            requiredTags.removeAll { $0 == clean }
            excludedTags.append(clean)
        }
    }

    mutating func toggleIncludeAIGenerator(_ gen: String) {
        if aiGenerator == gen {
            aiGenerator = ""
        } else {
            aiGenerator = gen
            excludedAIGenerators.removeAll { $0.caseInsensitiveCompare(gen) == .orderedSame }
        }
    }

    mutating func toggleExcludeAIGenerator(_ gen: String) {
        if excludedAIGenerators.contains(where: { $0.caseInsensitiveCompare(gen) == .orderedSame }) {
            excludedAIGenerators.removeAll { $0.caseInsensitiveCompare(gen) == .orderedSame }
        } else {
            if aiGenerator.caseInsensitiveCompare(gen) == .orderedSame {
                aiGenerator = ""
            }
            excludedAIGenerators.append(gen)
        }
    }

    private static func quoteToken(_ raw: String) -> String {
        let sanitized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\"", with: "")
        let needsQuote = sanitized.contains { $0.isWhitespace || $0 == "(" || $0 == ")" }
        return needsQuote ? "\"\(sanitized)\"" : sanitized
    }

    func buildExtraQueryTokens() -> String {
        var parts: [String] = []
        if let dom = domain, dom != .unknown {
            parts.append("domain:\(dom.wireKey)")
        }
        if let rep = representation {
            parts.append("rep:\(rep.wireKey)")
        }
        for tr in requiredTraits where !tr.isEmpty {
            parts.append("trait:\(Self.quoteToken(tr))")
        }
        for t in excludedTags where !t.isEmpty {
            parts.append("tag!=\(Self.quoteToken(t))")
        }
        for e in excludedExts where !e.isEmpty {
            parts.append("ext!=\(e)")
        }
        if let p = person, !p.isEmpty {
            parts.append("person:\(Self.quoteToken(p))")
        }
        let cam = cameraFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cam.isEmpty {
            parts.append("camera:\(Self.quoteToken(cam))")
        }
        let gen = aiGenerator.trimmingCharacters(in: .whitespacesAndNewlines)
        if !gen.isEmpty {
            parts.append("generator:\(Self.quoteToken(gen))")
        }
        let mdl = aiModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !mdl.isEmpty {
            parts.append("model:\(Self.quoteToken(mdl))")
        }
        let lora = aiLora.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lora.isEmpty {
            parts.append("prompt:\(Self.quoteToken(lora))")
        }
        return parts.joined(separator: " ")
    }

    /// Only send active values. The main query already conveys the expanded
    /// fields as native search tokens, while saved folders need them as rules.
    func filterFields(expanded: Bool) -> [String: Any] {
        var fields: [String: Any] = [:]
        fields["minRating"] = minRating
        fields["exactRating"] = exactRating
        fields["format"] = formatKey
        fields["color"] = colorHex
        fields["shape"] = shape?.rawValue
        fields["resolution"] = resolution?.rawValue
        fields["date"] = dateRange?.rawValue
        if dateRange == .year || dateRange == .month30 || excludedDateRanges.contains(.year) {
            fields["yearDays"] = DateRangeFilter.yearDays
        }
        fields["fromMs"] = customDateFrom.map { Int64($0.timeIntervalSince1970 * 1000) }
        fields["toMs"] = customDateTo.map { Int64($0.timeIntervalSince1970 * 1000) }
        fields["minISO"] = minISO
        fields["maxISO"] = maxISO
        fields["maxAperture"] = maxAperture
        fields["minDuration"] = minDurationSec
        fields["maxDuration"] = maxDurationSec
        if toneOptics.isActive { fields["tone"] = toneOptics.toConditionRules() }
        if !requiredTags.isEmpty {
            fields["tags"] = requiredTags
            fields["anyTag"] = tagMatchMode == .or
        }
        if !excludedRatings.isEmpty { fields["excludedRatings"] = excludedRatings }
        if !excludedFormatKeys.isEmpty { fields["excludedFormats"] = excludedFormatKeys }
        if !excludedDomains.isEmpty { fields["excludedDomains"] = excludedDomains.filter { $0 != .unknown }.map(\.wireKey) }
        if !excludedRepresentations.isEmpty { fields["excludedRepresentations"] = excludedRepresentations.map(\.wireKey) }
        if !excludedColorHexes.isEmpty { fields["excludedColors"] = excludedColorHexes }
        if !excludedShapes.isEmpty { fields["excludedShapes"] = excludedShapes.map(\.rawValue) }
        if !excludedResolutions.isEmpty { fields["excludedResolutions"] = excludedResolutions.map(\.rawValue) }
        if !excludedDateRanges.isEmpty { fields["excludedDates"] = excludedDateRanges.map(\.rawValue) }
        if !excludedTraits.isEmpty { fields["excludedTraits"] = excludedTraits }
        if !excludedAIGenerators.isEmpty { fields["excludedGenerators"] = excludedAIGenerators }
        if excludeAIPrompt { fields["excludePrompt"] = true }
        guard expanded else { return fields }
        if domain != .unknown { fields["domain"] = domain?.wireKey }
        fields["representation"] = representation?.wireKey
        fields["person"] = person
        func triageKey(_ flag: TriageFlag) -> String {
            switch flag {
            case .pick: return "pick"
            case .reject: return "reject"
            case .none: return "none"
            }
        }
        fields["triage"] = triageFilter.map(triageKey)
        if !excludedTriageFlags.isEmpty { fields["excludedTriage"] = excludedTriageFlags.map(triageKey) }
        if !requiredTraits.isEmpty { fields["traits"] = requiredTraits }
        if !excludedTags.isEmpty { fields["excludedTags"] = excludedTags }
        if !excludedExts.isEmpty { fields["excludedExts"] = excludedExts }
        if !cameraFilter.isEmpty { fields["camera"] = cameraFilter }
        if !lensFilter.isEmpty { fields["lens"] = lensFilter }
        if !aiGenerator.isEmpty { fields["generator"] = aiGenerator }
        if !aiModel.isEmpty { fields["model"] = aiModel }
        if !aiLora.isEmpty { fields["lora"] = aiLora }
        if hasAIPromptOnly { fields["hasPrompt"] = true }
        return fields
    }

    func buildConditionsJSON(extraSmartFolderConditions: [[String: Any]]? = nil) -> String? {
        FFIJSON.compileConditions(filterFields(expanded: false), groups: extraSmartFolderConditions)
    }

    func smartFolderFields(activeVideoLens: VideoLensFilters?, activeFontLens: FontLensFilters?) -> [String: Any] {
        var fields = filterFields(expanded: true)
        if let v = activeVideoLens, v != VideoLensFilters() {
            var video: [String: Any] = [
                "hdr": v.hdr, "has_alpha": v.alpha, "has_transcript": v.transcript,
                "bookmarks": v.bookmarks, "log": v.log
            ]
            if v.aspect != .all { video["aspect"] = v.aspect.rawValue }
            if v.duration != .all { video["duration"] = v.duration.rawValue }
            if v.fps != .all { video["fps"] = v.fps.rawValue }
            if v.resolution != .all { video["resolution"] = v.resolution.rawValue }
            if v.codec != .all { video["codec"] = v.codec.rawValue }
            if v.audio != .all { video["audio"] = v.audio.rawValue }
            if v.watch != .all { video["watch"] = v.watch.rawValue }
            fields["video"] = video
        }
        if let f = activeFontLens, f != FontLensFilters() {
            fields["font"] = [
                "cjk": f.cjk.rawValue, "style": f.style.rawValue, "commercial": f.commercial
            ] as [String: Any]
        }
        return fields
    }
}

struct ShapeStat: Identifiable, Hashable {
    var id: String { key }
    let key: String
    let count: Int

    var label: String {
        ShapeFilter(rawValue: key)?.label ?? key
    }
}

struct FacetBucketStat: Identifiable, Hashable {
    var id: String { key }
    let key: String
    let label: String
    let count: Int
}

typealias FormatStat = FacetBucketStat

struct QueryFacets: Equatable {
    var total: Int = 0
    var totalBytes: UInt64 = 0
    var starCounts: [Int] = [0, 0, 0, 0, 0, 0]
    var formatCounts: [FormatStat] = []
    var domainCounts: [DomainStat] = []
    var shapeCounts: [ShapeStat] = []
    var colorCounts: [FacetBucketStat] = []
    var peopleCounts: [FacetBucketStat] = []
    var topTags: [SidebarTag] = []
    var uhdCount: Int = 0
    var hdCount: Int = 0
    var smallCount: Int = 0

    static let empty = QueryFacets()

    init() {}

    init(dict: [String: Any]) {
        self.total = FFIJSON.int(dict, "total") ?? 0
        self.totalBytes = FFIJSON.uint64(dict, "totalBytes") ?? 0
        if let sc = dict["starCounts"] as? [Int], sc.count == 6 {
            self.starCounts = sc
        } else if let scNum = FFIJSON.numArray(dict, "starCounts"), scNum.count == 6 {
            self.starCounts = scNum.map(\.intValue)
        }
        self.formatCounts = (FFIJSON.dictArray(dict, "formatCounts") ?? []).compactMap { fc in
            guard let key = FFIJSON.str(fc, "key"), let label = FFIJSON.str(fc, "label") else { return nil }
            return FormatStat(key: key, label: label, count: FFIJSON.int(fc, "count") ?? 0)
        }
        self.domainCounts = TroveLibraryHandle.parseDomainCounts(from: dict)
        self.shapeCounts = (FFIJSON.dictArray(dict, "shapeCounts") ?? []).compactMap { sc in
            guard let key = FFIJSON.str(sc, "key") else { return nil }
            return ShapeStat(key: key, count: FFIJSON.int(sc, "count") ?? 0)
        }
        self.colorCounts = (FFIJSON.dictArray(dict, "colorCounts") ?? []).compactMap { cc in
            guard let key = FFIJSON.str(cc, "key") else { return nil }
            return FacetBucketStat(key: key, label: FFIJSON.str(cc, "label") ?? key, count: FFIJSON.int(cc, "count") ?? 0)
        }
        self.peopleCounts = (FFIJSON.dictArray(dict, "peopleCounts") ?? []).compactMap { pc in
            guard let name = FFIJSON.str(pc, "name") else { return nil }
            return FacetBucketStat(key: name, label: name, count: FFIJSON.int(pc, "count") ?? 0)
        }
        self.topTags = (FFIJSON.dictArray(dict, "topTags") ?? []).compactMap { t in
            guard let name = FFIJSON.str(t, "name") else { return nil }
            return SidebarTag(name: name, count: FFIJSON.int(t, "count") ?? 0)
        }
        if let res = FFIJSON.dict(dict, "resolutionCounts") {
            self.uhdCount = FFIJSON.int(res, "uhd") ?? 0
            self.hdCount = FFIJSON.int(res, "hd") ?? 0
            self.smallCount = FFIJSON.int(res, "small") ?? 0
        }
    }
}
