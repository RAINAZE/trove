import Foundation
import SwiftUI

/// Single source of truth for display formatting, tag parsing, extension classification,
/// and palette color/symbol mapping across Core and Views.
enum TroveFormat {
    private static let formatterLock = NSLock()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    /// Extension sets delegated to `AssetTaxonomy` (eliminating drift with `trove-types`).
    static var videoExts: Set<String> { AssetTaxonomy.videoContainerExts }
    static var audioExts: Set<String> { AssetTaxonomy.audioExts }
    static var docExts: Set<String> { AssetTaxonomy.docExts }
    static var designExts: Set<String> { AssetTaxonomy.designExts }
    static var fontExts: Set<String> { AssetTaxonomy.fontExts }
    static var rawExts: Set<String> { AssetTaxonomy.rawExts }
    static var model3dExts: Set<String> { AssetTaxonomy.model3dExts }

    static func isVideoExt(_ ext: String) -> Bool {
        AssetTaxonomy.videoContainerExts.contains(AssetTaxonomy.normalizeExt(ext))
    }

    /// Splits comma/Chinese-comma/newline separated tag input into trimmed, deduplicated tags.
    static func parseTags(_ raw: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",，\n")
        var seen = Set<String>()
        var out: [String] = []
        for part in raw.components(separatedBy: separators) {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed.lowercased()).inserted {
                out.append(trimmed)
            }
        }
        return out
    }

    /// Chinese-friendly decimal storage byte formatter (never emits English `"Zero KB"` or `"bytes"`).
    static func formatStorageBytes(_ bytes: Int64) -> String {
        formatStorageBytes(bytes, zeroLabel: "0 B")
    }

    static func formatStorageBytes(_ bytes: Int64, zeroLabel: String) -> String {
        guard bytes > 0 else { return zeroLabel }
        if bytes < 1_000 {
            return "\(bytes) B"
        }
        if bytes < 999_500 {
            let kb = Double(bytes) / 1_000.0
            return kb < 9.95 ? String(format: "%.1f KB", kb) : String(format: "%.0f KB", kb)
        }
        if bytes < 999_500_000 {
            let mb = Double(bytes) / 1_000_000.0
            return mb < 99.95 ? String(format: "%.1f MB", mb) : String(format: "%.0f MB", mb)
        }
        if bytes < 999_950_000_000 {
            let gb = Double(bytes) / 1_000_000_000.0
            if gb < 9.995 { return String(format: "%.2f GB", gb) }
            if gb < 99.95 { return String(format: "%.1f GB", gb) }
            return String(format: "%.0f GB", gb)
        }
        let tb = Double(bytes) / 1_000_000_000_000.0
        return String(format: "%.2f TB", tb)
    }

    static func bytes(_ value: Int64) -> String {
        formatStorageBytes(value)
    }

    static func bytesU64(_ value: UInt64) -> String {
        formatStorageBytes(Int64(min(value, UInt64(Int64.max))))
    }

    static func count(_ n: Int) -> String {
        n.formatted(.number)
    }

    static func duration(_ sec: Double) -> String {
        guard sec.isFinite && sec > 0 else { return "0:00" }
        let total = Int(sec.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    static func dateMs(_ ms: Int64?) -> String {
        guard let ms, ms > 0 else { return "—" }
        let sec = Double(ms) > 1e11 ? Double(ms) / 1000.0 : Double(ms)
        return formatterLock.withLock {
            dateFormatter.string(from: Date(timeIntervalSince1970: sec))
        }
    }

    /// Inserts a half-width space between ASCII digits and immediately following CJK units
    /// (e.g. `24秒前` -> `24 秒前`, `5分钟前` -> `5 分钟前`) for clean Chinese typography.
    static func spaceCJKRelativeTime(_ raw: String) -> String {
        var result = ""
        result.reserveCapacity(raw.count + 2)
        var prevWasDigit = false
        for scalar in raw.unicodeScalars {
            let isDigit = scalar.value >= 0x30 && scalar.value <= 0x39
            let isCJK = (scalar.value >= 0x4E00 && scalar.value <= 0x9FFF)
                || (scalar.value >= 0x3400 && scalar.value <= 0x4DBF)
            if prevWasDigit && isCJK {
                result.append(" ")
            }
            result.unicodeScalars.append(scalar)
            prevWasDigit = isDigit
        }
        return result
    }

    static func hexColor(_ r: Int, _ g: Int, _ b: Int) -> String {
        String(format: "#%02X%02X%02X", max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b)))
    }

    static func colorFromName(_ name: String?) -> Color? {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !name.isEmpty else { return nil }
        switch name {
        case "red": return .red
        case "orange": return .orange
        case "yellow": return .yellow
        case "green": return .green
        case "aqua", "cyan", "teal": return .teal
        case "blue": return .blue
        case "purple": return .purple
        case "pink", "magenta": return .pink
        default:
            if name.hasPrefix("#"), name.count == 7,
               let v = Int(name.dropFirst(), radix: 16)
            {
                return Color(
                    red: Double((v >> 16) & 0xFF) / 255.0,
                    green: Double((v >> 8) & 0xFF) / 255.0,
                    blue: Double(v & 0xFF) / 255.0
                )
            }
            return nil
        }
    }

    static func sfSymbol(forFormatKey key: String) -> String {
        switch key {
        case "image": return "photo"
        case "raw": return "camera.aperture"
        case "design": return "paintbrush"
        case "video": return "film"
        case "audio": return "waveform"
        case "doc": return "doc.text"
        case "font": return "textformat"
        case "3d": return "cube.transparent"
        default: return "doc"
        }
    }

    static func sfSymbol(forDomain domain: AssetDomain) -> String {
        domain.sfSymbol
    }

    static func sfSymbol(forExt ext: String) -> String {
        AssetTaxonomy.sfSymbol(forExt: ext)
    }

    static func colorForBucketKey(_ key: String) -> Color {
        switch key.lowercased() {
        case "red": return Color(red: 0.96, green: 0.26, blue: 0.22)
        case "orange": return Color(red: 0.98, green: 0.56, blue: 0.12)
        case "yellow": return Color(red: 0.98, green: 0.80, blue: 0.14)
        case "green": return Color(red: 0.22, green: 0.76, blue: 0.36)
        case "cyan", "aqua", "teal": return Color(red: 0.22, green: 0.68, blue: 0.88)
        case "blue": return Color(red: 0.12, green: 0.48, blue: 0.96)
        case "purple": return Color(red: 0.66, green: 0.34, blue: 0.86)
        case "pink", "magenta": return Color(red: 0.96, green: 0.37, blue: 0.71)
        case "brown": return Color(red: 0.60, green: 0.42, blue: 0.26)
        case "white": return Color(white: 0.94)
        case "gray", "grey": return Color(white: 0.55)
        case "black": return Color(white: 0.18)
        default: return .secondary
        }
    }
}
