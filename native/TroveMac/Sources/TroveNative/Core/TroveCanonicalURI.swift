import Foundation

struct TroveTimeRangeAnchor: Equatable, Hashable, Sendable {
    let startSeconds: Double
    let endSeconds: Double?

    var queryStringValue: String {
        let s = Self.formatSeconds(startSeconds)
        if let end = endSeconds, end > startSeconds {
            return "\(s),\(Self.formatSeconds(end))"
        }
        return s
    }

    static func parse(_ raw: String) -> TroveTimeRangeAnchor? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let parts = cleaned.split(separator: ",", maxSplits: 2, omittingEmptySubsequences: false)
        guard let first = parts.first,
              let start = Double(first.trimmingCharacters(in: .whitespaces)),
              start.isFinite, start >= 0
        else { return nil }
        var end: Double? = nil
        if parts.count >= 2 {
            let secondStr = parts[1].trimmingCharacters(in: .whitespaces)
            if !secondStr.isEmpty,
               let parsedEnd = Double(secondStr),
               parsedEnd.isFinite, parsedEnd > start
            {
                end = parsedEnd
            }
        }
        return TroveTimeRangeAnchor(startSeconds: start, endSeconds: end)
    }

    private static func formatSeconds(_ v: Double) -> String {
        let rounded = (v * 100.0).rounded() / 100.0
        if rounded.truncatingRemainder(dividingBy: 1.0) == 0 {
            return String(Int(rounded))
        }
        return String(format: "%.2f", rounded)
    }
}

struct TroveSpatialRegionAnchor: Equatable, Hashable, Sendable {
    let x: Double
    let y: Double
    let w: Double
    let h: Double
    let isPercent: Bool

    var queryStringValue: String {
        let prefix = isPercent ? "percent:" : ""
        return "\(prefix)\(Self.fmt(x)),\(Self.fmt(y)),\(Self.fmt(w)),\(Self.fmt(h))"
    }

    static func parse(_ raw: String) -> TroveSpatialRegionAnchor? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        var isPercent = false
        let lower = s.lowercased()
        if lower.hasPrefix("percent:") {
            isPercent = true
            s = String(s.dropFirst("percent:".count))
        } else if lower.hasPrefix("pixel:") {
            s = String(s.dropFirst("pixel:".count))
        }
        let nums = s.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard nums.count == 4,
              nums.allSatisfy(\.isFinite),
              nums[0] >= 0, nums[1] >= 0, nums[2] > 0, nums[3] > 0
        else { return nil }
        if isPercent, (nums[0] > 100 || nums[1] > 100 || nums[2] > 100 || nums[3] > 100) {
            return nil
        }
        return TroveSpatialRegionAnchor(x: nums[0], y: nums[1], w: nums[2], h: nums[3], isPercent: isPercent)
    }

    private static func fmt(_ v: Double) -> String {
        let r = (v * 100.0).rounded() / 100.0
        if r.truncatingRemainder(dividingBy: 1.0) == 0 {
            return String(Int(r))
        }
        return String(format: "%.2f", r)
    }
}

/// Canonical Trove Asset URI v1.0:
/// `trove://a/<library_id>/<asset_id>[?sha256=<hex16>&rev=<N>&t=<start[,end]>&xywh=<[percent:]x,y,w,h>&page=<P>]`
/// Also parses legacy `trove://item/<asset_id>[?lib=<library_id>&...]` seamlessly.
struct TroveCanonicalURI: Equatable, Hashable, Sendable {
    let libraryId: String?
    let assetId: String
    let sha256Prefix: String?
    let revision: Int?
    let timeRange: TroveTimeRangeAnchor?
    let region: TroveSpatialRegionAnchor?
    let page: Int?

    // Encode each ID independently with the same unescaped characters as encodeURIComponent.
    private static let idCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()"
    )

    static func sanitizedHexPrefix(_ raw: String?, maxLength: Int = 64) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count >= 8, trimmed.count <= 64 else { return nil }
        guard trimmed.utf8.allSatisfy({ b in
            (b >= 48 && b <= 57) || (b >= 97 && b <= 102)
        }) else { return nil }
        return String(trimmed.prefix(maxLength))
    }

    static func buildString(
        libraryId: String?,
        assetId: String,
        sha256Hex: String? = nil,
        revision: Int? = nil,
        timeRange: TroveTimeRangeAnchor? = nil,
        region: TroveSpatialRegionAnchor? = nil,
        page: Int? = nil
    ) -> String {
        let cleanAsset = assetId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLib = libraryId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !cleanAsset.isEmpty,
              let asset = cleanAsset.addingPercentEncoding(withAllowedCharacters: idCharacters),
              let library = cleanLib.addingPercentEncoding(withAllowedCharacters: idCharacters)
        else { return "" }

        var comps = URLComponents()
        comps.scheme = "trove"
        comps.host = library.isEmpty ? "item" : "a"
        comps.percentEncodedPath = library.isEmpty ? "/\(asset)" : "/\(library)/\(asset)"

        var items: [URLQueryItem] = []
        if let hex16 = sanitizedHexPrefix(sha256Hex, maxLength: 16) {
            items.append(URLQueryItem(name: "sha256", value: hex16))
        }
        if let rev = revision, rev >= 1 {
            items.append(URLQueryItem(name: "rev", value: String(rev)))
        }
        if let tr = timeRange {
            items.append(URLQueryItem(name: "t", value: tr.queryStringValue))
        }
        if let rg = region {
            items.append(URLQueryItem(name: "xywh", value: rg.queryStringValue))
        }
        if let pg = page, pg >= 1 {
            items.append(URLQueryItem(name: "page", value: String(pg)))
        }
        if !items.isEmpty {
            comps.queryItems = items
        }
        return comps.string ?? ""
    }

    static func parse(_ url: URL) -> TroveCanonicalURI? {
        guard url.scheme?.lowercased() == "trove",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        let host = (url.host ?? "").lowercased()
        var parts: [String] = []
        for segment in components.percentEncodedPath.split(separator: "/") {
            guard let id = segment.removingPercentEncoding else { return nil }
            parts.append(id)
        }
        let queryItems = components.queryItems ?? []

        func q(_ name: String) -> String? {
            queryItems.first(where: { $0.name.lowercased() == name.lowercased() })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let libraryId: String?
        let assetId: String
        if host == "a" {
            if parts.count >= 2 {
                libraryId = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                assetId = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            } else if parts.count == 1 {
                libraryId = q("lib") ?? q("library")
                assetId = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                libraryId = q("lib") ?? q("library")
                assetId = q("id") ?? q("asset") ?? ""
            }
        } else if host == "item" {
            libraryId = q("lib") ?? q("library")
            assetId = (parts.first ?? q("id") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            return nil
        }

        guard !assetId.isEmpty else { return nil }
        let cleanLib = (libraryId?.isEmpty == false) ? libraryId : nil
        let shaPrefix = sanitizedHexPrefix(q("sha256"))
        let rev = q("rev").flatMap(Int.init).flatMap { $0 >= 1 ? $0 : nil }
        let timeRange = q("t").flatMap(TroveTimeRangeAnchor.parse)
        let region = q("xywh").flatMap(TroveSpatialRegionAnchor.parse)
        let page = q("page").flatMap(Int.init).flatMap { $0 >= 1 ? $0 : nil }

        return TroveCanonicalURI(
            libraryId: cleanLib,
            assetId: assetId,
            sha256Prefix: shaPrefix,
            revision: rev,
            timeRange: timeRange,
            region: region,
            page: page
        )
    }
}
