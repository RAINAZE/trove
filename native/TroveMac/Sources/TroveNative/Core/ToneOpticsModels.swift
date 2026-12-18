import SwiftUI

// MARK: - Photographic Tone & Continuous-Anchor OKLCH Optics Models

/// 3×3 Photographic Tone Matrix (Row 0 = High-Key top .. Row 2 = Low-Key bottom;
/// Col 0 = Short/Soft left .. Col 2 = Long/Hard right).
enum ToneGridCell: String, CaseIterable, Identifiable, Hashable {
    case highShort = "high-short"
    case highMid = "high-mid"
    case highLong = "high-long"
    case midShort = "mid-short"
    case midMid = "mid-mid"
    case midLong = "mid-long"
    case lowShort = "low-short"
    case lowMid = "low-mid"
    case lowLong = "low-long"

    var id: String { rawValue }

    /// Grid row (`0 = High-Key`, `1 = Mid-Key`, `2 = Low-Key`).
    var row: Int {
        switch self {
        case .highShort, .highMid, .highLong: return 0
        case .midShort, .midMid, .midLong: return 1
        case .lowShort, .lowMid, .lowLong: return 2
        }
    }

    /// Grid col (`0 = Short/Soft`, `1 = Medium`, `2 = Long/Hard`).
    var col: Int {
        switch self {
        case .highShort, .midShort, .lowShort: return 0
        case .highMid, .midMid, .lowMid: return 1
        case .highLong, .midLong, .lowLong: return 2
        }
    }

    var gridIndex: Int { row * 3 + col }

    /// Canonical Key luminance range (`0...100%`) corresponding to this anchor cell.
    var keyRange: ClosedRange<Double> {
        switch row {
        case 0: return 65...100
        case 1: return 35...65
        default: return 0...35
        }
    }

    /// Canonical dynamic contrast span range (`0...100%`) corresponding to this anchor cell.
    var contrastRange: ClosedRange<Double> {
        switch col {
        case 0: return 0...38
        case 1: return 38...68
        default: return 68...100
        }
    }

    var shortLabel: String {
        switch self {
        case .highShort: return TroveL10n.t("tone.cell.high_short", fallback: "高短调")
        case .highMid: return TroveL10n.t("tone.cell.high_mid", fallback: "高中调")
        case .highLong: return TroveL10n.t("tone.cell.high_long", fallback: "高长调")
        case .midShort: return TroveL10n.t("tone.cell.mid_short", fallback: "中短调")
        case .midMid: return TroveL10n.t("tone.cell.mid_mid", fallback: "中中调")
        case .midLong: return TroveL10n.t("tone.cell.mid_long", fallback: "中长调")
        case .lowShort: return TroveL10n.t("tone.cell.low_short", fallback: "低短调")
        case .lowMid: return TroveL10n.t("tone.cell.low_mid", fallback: "低中调")
        case .lowLong: return TroveL10n.t("tone.cell.low_long", fallback: "低长调")
        }
    }

    /// Iconic 8-bar miniature histogram silhouette so users immediately recognize each tone curve.
    var silhouetteBars: [CGFloat] {
        switch self {
        case .highShort: return [0.04, 0.04, 0.06, 0.08, 0.14, 0.45, 0.92, 0.78]
        case .highMid:   return [0.05, 0.08, 0.16, 0.28, 0.48, 0.76, 0.94, 0.65]
        case .highLong:  return [0.24, 0.18, 0.22, 0.30, 0.42, 0.68, 0.96, 0.80]
        case .midShort:  return [0.04, 0.08, 0.36, 0.92, 0.88, 0.34, 0.08, 0.04]
        case .midMid:    return [0.08, 0.24, 0.56, 0.88, 0.86, 0.54, 0.22, 0.08]
        case .midLong:   return [0.32, 0.44, 0.64, 0.88, 0.82, 0.60, 0.42, 0.30]
        case .lowShort:  return [0.78, 0.94, 0.46, 0.14, 0.06, 0.04, 0.04, 0.04]
        case .lowMid:    return [0.68, 0.92, 0.74, 0.46, 0.26, 0.14, 0.06, 0.04]
        case .lowLong:   return [0.84, 0.96, 0.64, 0.38, 0.26, 0.20, 0.18, 0.24]
        }
    }

    static func from(key: String) -> ToneGridCell? {
        ToneGridCell(rawValue: key.lowercased())
    }
}

/// Elastic boundary tolerance controlling how softly continuous filter boxes feather at edges.
enum ToneColorTolerance: String, CaseIterable, Identifiable, Hashable, Codable {
    case strict
    case standard
    case broad

    var id: String { rawValue }

    var label: String {
        switch self {
        case .strict: return TroveL10n.t("tone.tol.strict", fallback: "精确")
        case .standard: return TroveL10n.t("tone.tol.standard", fallback: "标准")
        case .broad: return TroveL10n.t("tone.tol.broad", fallback: "宽容")
        }
    }

    /// Extra Key/Contrast padding on each side (in percentage points).
    var tonePadPct: Double {
        switch self {
        case .strict: return 0.0
        case .standard: return 4.0
        case .broad: return 10.0
        }
    }

    /// Extra Chroma padding on each side (in percentage points).
    var chromaPadPct: Double {
        switch self {
        case .strict: return 0.0
        case .standard: return 3.0
        case .broad: return 8.0
        }
    }

    /// Extra Hue sector padding on each side (in degrees).
    var huePadDeg: Double {
        switch self {
        case .strict: return 0.0
        case .standard: return 6.0
        case .broad: return 15.0
        }
    }
}

enum ColorTempBand: String, CaseIterable, Identifiable, Hashable, Codable {
    case cool
    case neutral
    case warm

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cool: return TroveL10n.t("tone.temp.cool", fallback: "冷调")
        case .neutral: return TroveL10n.t("tone.temp.neutral", fallback: "中性")
        case .warm: return TroveL10n.t("tone.temp.warm", fallback: "暖调")
        }
    }

    var warmthRange: ClosedRange<Double> {
        switch self {
        case .cool: return -100...(-15)
        case .neutral: return -15...15
        case .warm: return 15...100
        }
    }

    var tintColor: Color {
        switch self {
        case .cool: return Color(red: 0.32, green: 0.67, blue: 0.96)
        case .neutral: return Color.secondary
        case .warm: return Color(red: 0.96, green: 0.64, blue: 0.28)
        }
    }
}

enum ColorChromaBand: String, CaseIterable, Identifiable, Hashable {
    case achromatic
    case muted
    case natural
    case vivid

    var id: String { rawValue }

    var label: String {
        switch self {
        case .achromatic: return TroveL10n.t("tone.chroma.achromatic", fallback: "黑白")
        case .muted: return TroveL10n.t("tone.chroma.muted", fallback: "淡雅")
        case .natural: return TroveL10n.t("tone.chroma.natural", fallback: "自然")
        case .vivid: return TroveL10n.t("tone.chroma.vivid", fallback: "浓郁")
        }
    }

    var chromaRange: ClosedRange<Double> {
        switch self {
        case .achromatic: return 0...7
        case .muted: return 7...24
        case .natural: return 24...48
        case .vivid: return 48...100
        }
    }
}

enum SplitTonePreset: String, CaseIterable, Identifiable, Hashable, Codable {
    case tealOrange = "teal-orange"
    case coolShadow = "cool-shadow"
    case warmHighlight = "warm-highlight"
    case duotone = "duotone"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .tealOrange: return TroveL10n.t("tone.split.teal_orange", fallback: "青橙电影")
        case .coolShadow: return TroveL10n.t("tone.split.cool_shadow", fallback: "冷暗部")
        case .warmHighlight: return TroveL10n.t("tone.split.warm_highlight", fallback: "暖高光")
        case .duotone: return TroveL10n.t("tone.split.duotone", fallback: "双色调")
        }
    }

    var swatchPair: (Color, Color) {
        switch self {
        case .tealOrange:
            return (Color(red: 0.14, green: 0.56, blue: 0.66), Color(red: 0.94, green: 0.62, blue: 0.30))
        case .coolShadow:
            return (Color(red: 0.18, green: 0.40, blue: 0.68), Color(red: 0.72, green: 0.74, blue: 0.76))
        case .warmHighlight:
            return (Color(red: 0.24, green: 0.24, blue: 0.26), Color(red: 0.96, green: 0.76, blue: 0.44))
        case .duotone:
            return (Color(red: 0.42, green: 0.28, blue: 0.76), Color(red: 0.92, green: 0.52, blue: 0.68))
        }
    }
}

/// Unified continuous-first + magnetic-anchor Tone & OKLCH Color filter state.
struct ToneOpticsFilterState: Equatable, Codable {
    /// Continuous luminance key range (`0...100%`). Clicking a 3×3 cell snaps to its canonical bounds;
    /// dragging the 2D box edits these bounds directly.
    var keyRange: ClosedRange<Double>? = nil
    /// Continuous dynamic contrast span range (`0...100%`).
    var contrastRange: ClosedRange<Double>? = nil
    /// Special 10th tone class: full-range bimodal / silhouette distribution.
    var bimodalOnly: Bool = false
    /// Matte film lifted blacks (`P02 >= 8%`, unclipped shadows).
    var blackLiftedOnly: Bool = false

    /// OKLCH Vectorscope hue center (`0..<360°`, nil = any hue).
    var hueCenterDeg: Double? = nil
    /// OKLCH Vectorscope hue half-span in degrees (`8...90°`, default `22°`).
    var hueHalfSpanDeg: Double = 22.0
    /// Continuous OKLCH chroma range (`0...100%`, nil = any chroma).
    var chromaRange: ClosedRange<Double>? = nil
    /// Optional temperature band (Cool / Neutral / Warm).
    var tempBand: ColorTempBand? = nil
    /// Optional shadow/highlight split-toning preset.
    var splitTone: SplitTonePreset? = nil

    /// Shared elastic boundary tolerance (Strict / Standard / Broad).
    var tolerance: ToneColorTolerance = .standard

    var hasToneFilter: Bool {
        keyRange != nil || contrastRange != nil || bimodalOnly || blackLiftedOnly
    }

    var hasOpticsColorFilter: Bool {
        hueCenterDeg != nil || chromaRange != nil || tempBand != nil || splitTone != nil
    }

    var isActive: Bool {
        hasToneFilter || hasOpticsColorFilter
    }

    var activeCount: Int {
        var c = 0
        if keyRange != nil || contrastRange != nil { c += 1 }
        if bimodalOnly { c += 1 }
        if blackLiftedOnly { c += 1 }
        if hueCenterDeg != nil { c += 1 }
        if chromaRange != nil { c += 1 }
        if tempBand != nil { c += 1 }
        if splitTone != nil { c += 1 }
        return c
    }

    mutating func clearTone() {
        keyRange = nil
        contrastRange = nil
        bimodalOnly = false
        blackLiftedOnly = false
    }

    mutating func clearOpticsColor() {
        hueCenterDeg = nil
        hueHalfSpanDeg = 22.0
        chromaRange = nil
        tempBand = nil
        splitTone = nil
    }

    mutating func clearAll() {
        clearTone()
        clearOpticsColor()
    }

    /// Which 3×3 cell(s) are currently covered by `(keyRange, contrastRange)` (exact single-cell snap check).
    var exactMatchedToneCell: ToneGridCell? {
        guard let kr = keyRange, let cr = contrastRange else { return nil }
        return ToneGridCell.allCases.first { cell in
            abs(cell.keyRange.lowerBound - kr.lowerBound) < 0.5
                && abs(cell.keyRange.upperBound - kr.upperBound) < 0.5
                && abs(cell.contrastRange.lowerBound - cr.lowerBound) < 0.5
                && abs(cell.contrastRange.upperBound - cr.upperBound) < 0.5
        }
    }

    /// Toggle a discrete 3×3 cell; with `extend == true` (Shift/drag), expands the bounding box to cover both.
    mutating func selectToneCell(_ cell: ToneGridCell, extend: Bool = false) {
        if !extend, exactMatchedToneCell == cell {
            keyRange = nil
            contrastRange = nil
            return
        }
        if extend, let kr = keyRange, let cr = contrastRange {
            keyRange = min(kr.lowerBound, cell.keyRange.lowerBound)...max(kr.upperBound, cell.keyRange.upperBound)
            contrastRange = min(cr.lowerBound, cell.contrastRange.lowerBound)...max(cr.upperBound, cell.contrastRange.upperBound)
        } else {
            keyRange = cell.keyRange
            contrastRange = cell.contrastRange
        }
    }

    /// Set a continuous 2D box directly from drag gesture in `[0...100]`.
    mutating func setToneBox(keyMin: Double, keyMax: Double, contrastMin: Double, contrastMax: Double) {
        let kLo = max(0, min(100, min(keyMin, keyMax)))
        let kHi = max(0, min(100, max(keyMin, keyMax)))
        let cLo = max(0, min(100, min(contrastMin, contrastMax)))
        let cHi = max(0, min(100, max(contrastMin, contrastMax)))
        keyRange = kLo...max(kLo + 4, kHi)
        contrastRange = cLo...max(cLo + 4, cHi)
    }

    /// Snap or drag selection on the OKLCH Vectorscope polar plane.
    mutating func setVectorscopeSelection(hueDeg: Double, chromaPct: Double, halfSpanDeg: Double? = nil) {
        if chromaPct < 7.0 {
            // Core click -> Achromatic / B&W
            hueCenterDeg = nil
            chromaRange = 0...7
            return
        }
        let normHue = hueDeg.truncatingRemainder(dividingBy: 360.0)
        hueCenterDeg = normHue < 0 ? normHue + 360.0 : normHue
        if let hs = halfSpanDeg {
            hueHalfSpanDeg = max(8, min(90, hs))
        }
        let cBandHalf = 16.0
        let cLo = max(7.0, chromaPct - cBandHalf)
        let cHi = min(100.0, chromaPct + cBandHalf)
        chromaRange = cLo...cHi
    }

    /// Effective Key range after applying tolerance feathering (strict = 0, standard = ±4%, broad = ±10%).
    var effectiveKeyRange: ClosedRange<Double>? {
        guard let kr = keyRange else { return nil }
        let pad = tolerance.tonePadPct
        let lo = max(0.0, kr.lowerBound - pad)
        let hi = min(100.0, kr.upperBound + pad)
        return lo...hi
    }

    /// Effective Contrast range after applying tolerance feathering.
    var effectiveContrastRange: ClosedRange<Double>? {
        guard let cr = contrastRange else { return nil }
        let pad = tolerance.tonePadPct
        let lo = max(0.0, cr.lowerBound - pad)
        let hi = min(100.0, cr.upperBound + pad)
        return lo...hi
    }

    /// Effective circular OKLCH Hue bounds `(startDeg, endDeg)` in `[0, 360)` after tolerance padding.
    var effectiveHueBounds: (Double, Double)? {
        guard let center = hueCenterDeg else { return nil }
        let span = min(179.0, hueHalfSpanDeg + tolerance.huePadDeg)
        var lo = (center - span).truncatingRemainder(dividingBy: 360.0)
        var hi = (center + span).truncatingRemainder(dividingBy: 360.0)
        if lo < 0 { lo += 360.0 }
        if hi < 0 { hi += 360.0 }
        return (lo, hi)
    }

    /// Effective OKLCH Chroma range after tolerance feathering.
    var effectiveChromaRange: ClosedRange<Double>? {
        guard let cr = chromaRange else { return nil }
        let pad = tolerance.chromaPadPct
        let lo = (cr.lowerBound <= 0.5) ? 0.0 : max(0.0, cr.lowerBound - pad)
        let hi = (cr.upperBound >= 99.5) ? 100.0 : min(100.0, cr.upperBound + pad)
        return lo...hi
    }

    /// Active Chroma band preset if `chromaRange` matches one of the 4 canonical bands.
    var matchedChromaBand: ColorChromaBand? {
        guard let cr = chromaRange else { return nil }
        return ColorChromaBand.allCases.first { b in
            abs(b.chromaRange.lowerBound - cr.lowerBound) < 0.5
                && abs(b.chromaRange.upperBound - cr.upperBound) < 0.5
        }
    }

    /// Compile all active continuous + anchor Tone & Optics predicates into Rust `trove-conditions` rules.
    func toConditionRules() -> [[String: Any]] {
        var rules: [[String: Any]] = []
        if let kr = effectiveKeyRange {
            rules.append([
                "property": "toneKey",
                "method": "between",
                "value": [kr.lowerBound, kr.upperBound],
            ])
        }
        if let cr = effectiveContrastRange {
            rules.append([
                "property": "toneContrast",
                "method": "between",
                "value": [cr.lowerBound, cr.upperBound],
            ])
        }
        if bimodalOnly {
            rules.append([
                "property": "toneClass",
                "method": "equal",
                "value": "full-bimodal",
            ])
        }
        if blackLiftedOnly {
            rules.append([
                "property": "blackLifted",
                "method": "equal",
                "value": "true",
            ])
        }
        if let (hLo, hHi) = effectiveHueBounds {
            rules.append([
                "property": "colorHue",
                "method": "between",
                "value": [hLo, hHi],
            ])
        }
        if let ch = effectiveChromaRange {
            rules.append([
                "property": "colorChroma",
                "method": "between",
                "value": [ch.lowerBound, ch.upperBound],
            ])
        }
        if let temp = tempBand {
            let r = temp.warmthRange
            rules.append([
                "property": "colorTemp",
                "method": "between",
                "value": [r.lowerBound, r.upperBound],
            ])
        }
        if let sp = splitTone {
            rules.append([
                "property": "splitTone",
                "method": "equal",
                "value": sp.rawValue,
            ])
        }
        return rules
    }

    /// Compact summary label for the Filter Bar pill / summary chip.
    var toneSummaryLabel: String? {
        if let cell = exactMatchedToneCell {
            return cell.shortLabel
        }
        if let kr = keyRange, let cr = contrastRange {
            return "K\(Int(kr.lowerBound))-\(Int(kr.upperBound)) · Δ\(Int(cr.lowerBound))-\(Int(cr.upperBound))"
        }
        if bimodalOnly {
            return TroveL10n.t("tone.special.bimodal", fallback: "全长调")
        }
        if blackLiftedOnly {
            return TroveL10n.t("tone.special.black_lifted", fallback: "抬黑")
        }
        return nil
    }

    var opticsColorSummaryLabel: String? {
        if let sp = splitTone {
            return sp.label
        }
        if let h = hueCenterDeg {
            let deg = Int(h.rounded()) % 360
            if let band = matchedChromaBand {
                return "\(band.label) \(deg)°"
            }
            return "OKLCH \(deg)°"
        }
        if let band = matchedChromaBand {
            return band.label
        }
        if let temp = tempBand {
            return temp.label
        }
        return nil
    }

    /// Representative SwiftUI Color for the active OKLCH vectorscope selection (for pill dot).
    var activeOpticsSwatchColor: Color? {
        if let h = hueCenterDeg {
            let cMid = chromaRange.map { ($0.lowerBound + $0.upperBound) * 0.5 } ?? 52.0
            return TroveOKLCHHelper.color(l: 0.68, chromaPct: max(18, cMid), hueDeg: h)
        }
        if let band = matchedChromaBand, band == .achromatic {
            return Color.gray
        }
        if let temp = tempBand {
            return temp.tintColor
        }
        if let sp = splitTone {
            return sp.swatchPair.0
        }
        return nil
    }
}

// MARK: - Rust `__tone_optics__` Decoded Payloads

struct ToneOpticsDensitySnapshot: Equatable {
    var toneGrid9: [Int] = Array(repeating: 0, count: 9)
    var toneHeatmap12x12: [Int] = Array(repeating: 0, count: 144)
    var vectorscope12x4: [Int] = Array(repeating: 0, count: 48)
    var achromaticCount: Int = 0
    var mutedCount: Int = 0
    var naturalCount: Int = 0
    var vividCount: Int = 0
    var coolCount: Int = 0
    var neutralCount: Int = 0
    var warmCount: Int = 0
    var bimodalCount: Int = 0
    var blackLiftedCount: Int = 0
    var tealOrangeCount: Int = 0
    var coolShadowCount: Int = 0
    var warmHighlightCount: Int = 0
    var duotoneCount: Int = 0
    var validCount: Int = 0
    var pixelExactCount: Int = 0
    var totalCount: Int = 0

    static func parse(_ dict: [String: Any]) -> ToneOpticsDensitySnapshot {
        func intArray(_ key: String, expected: Int) -> [Int] {
            guard let raw = dict[key] as? [Any] else { return Array(repeating: 0, count: expected) }
            var out = raw.prefix(expected).map { ($0 as? NSNumber)?.intValue ?? 0 }
            if out.count < expected {
                out.append(contentsOf: Array(repeating: 0, count: expected - out.count))
            }
            return out
        }
        func intVal(_ key: String) -> Int {
            (dict[key] as? NSNumber)?.intValue ?? 0
        }
        return ToneOpticsDensitySnapshot(
            toneGrid9: intArray("toneGrid9", expected: 9),
            toneHeatmap12x12: intArray("toneHeatmap12x12", expected: 144),
            vectorscope12x4: intArray("vectorscope12x4", expected: 48),
            achromaticCount: intVal("achromaticCount"),
            mutedCount: intVal("mutedCount"),
            naturalCount: intVal("naturalCount"),
            vividCount: intVal("vividCount"),
            coolCount: intVal("coolCount"),
            neutralCount: intVal("neutralCount"),
            warmCount: intVal("warmCount"),
            bimodalCount: intVal("bimodalCount"),
            blackLiftedCount: intVal("blackLiftedCount"),
            tealOrangeCount: intVal("tealOrangeCount"),
            coolShadowCount: intVal("coolShadowCount"),
            warmHighlightCount: intVal("warmHighlightCount"),
            duotoneCount: intVal("duotoneCount"),
            validCount: intVal("validCount"),
            pixelExactCount: intVal("pixelExactCount"),
            totalCount: intVal("totalCount")
        )
    }

    func count(for band: ColorChromaBand) -> Int {
        switch band {
        case .achromatic: return achromaticCount
        case .muted: return mutedCount
        case .natural: return naturalCount
        case .vivid: return vividCount
        }
    }

    func count(for temp: ColorTempBand) -> Int {
        switch temp {
        case .cool: return coolCount
        case .neutral: return neutralCount
        case .warm: return warmCount
        }
    }

    func count(for split: SplitTonePreset) -> Int {
        switch split {
        case .tealOrange: return tealOrangeCount
        case .coolShadow: return coolShadowCount + tealOrangeCount
        case .warmHighlight: return warmHighlightCount + tealOrangeCount
        case .duotone: return duotoneCount
        }
    }
}

struct ItemToneOpticsInfo: Equatable {
    let valid: Bool
    let pixelExact: Bool
    let toneClass: String
    let toneGridIdx: Int
    let key: Double
    let contrast: Double
    let blackFloor: Double
    let shadowClip: Double
    let highlightClip: Double
    let blackLifted: Bool
    let bimodal: Bool
    let achromatic: Bool
    let hue: Double?
    let chroma: Double
    let chromaTier: String
    let warmth: Int
    let tempTier: String
    let splitTone: String
    let shadowRgb: [Int]
    let midRgb: [Int]
    let highlightRgb: [Int]
    let accentRgb: [Int]
    let hist16: [Int]

    static func parse(_ dict: [String: Any]) -> ItemToneOpticsInfo? {
        guard (dict["valid"] as? Bool) == true else { return nil }
        func rgbArr(_ key: String) -> [Int] {
            guard let raw = dict[key] as? [Any], raw.count >= 3 else { return [128, 128, 128] }
            return (0..<3).map { max(0, min(255, (raw[$0] as? NSNumber)?.intValue ?? 128)) }
        }
        let histRaw = (dict["hist16"] as? [Any]) ?? []
        var hist = histRaw.prefix(16).map { ($0 as? NSNumber)?.intValue ?? 0 }
        if hist.count < 16 { hist.append(contentsOf: Array(repeating: 0, count: 16 - hist.count)) }
        return ItemToneOpticsInfo(
            valid: true,
            pixelExact: (dict["pixelExact"] as? Bool) ?? false,
            toneClass: (dict["toneClass"] as? String) ?? "mid-mid",
            toneGridIdx: (dict["toneGridIdx"] as? NSNumber)?.intValue ?? 4,
            key: (dict["key"] as? NSNumber)?.doubleValue ?? 50.0,
            contrast: (dict["contrast"] as? NSNumber)?.doubleValue ?? 50.0,
            blackFloor: (dict["blackFloor"] as? NSNumber)?.doubleValue ?? 0.0,
            shadowClip: (dict["shadowClip"] as? NSNumber)?.doubleValue ?? 0.0,
            highlightClip: (dict["highlightClip"] as? NSNumber)?.doubleValue ?? 0.0,
            blackLifted: (dict["blackLifted"] as? Bool) ?? false,
            bimodal: (dict["bimodal"] as? Bool) ?? false,
            achromatic: (dict["achromatic"] as? Bool) ?? false,
            hue: (dict["hue"] as? NSNumber)?.doubleValue,
            chroma: (dict["chroma"] as? NSNumber)?.doubleValue ?? 0.0,
            chromaTier: (dict["chromaTier"] as? String) ?? "natural",
            warmth: (dict["warmth"] as? NSNumber)?.intValue ?? 0,
            tempTier: (dict["tempTier"] as? String) ?? "neutral",
            splitTone: (dict["splitTone"] as? String) ?? "none",
            shadowRgb: rgbArr("shadowRgb"),
            midRgb: rgbArr("midRgb"),
            highlightRgb: rgbArr("highlightRgb"),
            accentRgb: rgbArr("accentRgb"),
            hist16: hist
        )
    }

    var toneCell: ToneGridCell {
        ToneGridCell.from(key: toneClass) ?? .midMid
    }

    static func swiftColor(_ rgb: [Int]) -> Color {
        guard rgb.count >= 3 else { return .gray }
        return Color(
            red: Double(rgb[0]) / 255.0,
            green: Double(rgb[1]) / 255.0,
            blue: Double(rgb[2]) / 255.0
        )
    }
}

struct SimilarToneHit: Equatable {
    let itemIdx: UInt32
    let itemId: String
    let distance: Double
    let score: Double
    let toneClass: String
}

// MARK: - Perceptual OKLCH -> sRGB Helper for Vectorscope Rendering

enum TroveOKLCHHelper {
    /// Exact Björn Ottosson OKLCH -> sRGB conversion (matches `trove-core::color_ot::oklab_to_rgb`).
    static func color(l: Double, chromaPct: Double, hueDeg: Double) -> Color {
        let c = max(0.0, min(1.0, chromaPct / 100.0)) * 0.28
        let rad = hueDeg * .pi / 180.0
        let a = c * cos(rad)
        let b = c * sin(rad)

        let l_ = l + 0.3963377774 * a + 0.2158037573 * b
        let m_ = l - 0.1055613458 * a - 0.0638541728 * b
        let s_ = l - 0.0894841775 * a - 1.2914855480 * b

        let l3 = l_ * l_ * l_
        let m3 = m_ * m_ * m_
        let s3 = s_ * s_ * s_

        let rLin = +4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
        let gLin = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
        let bLin = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3

        func gamma(_ u: Double) -> Double {
            let v = max(0.0, min(1.0, u))
            return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1.0 / 2.4) - 0.055
        }
        return Color(red: gamma(rLin), green: gamma(gLin), blue: gamma(bLin))
    }
}
