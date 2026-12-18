import Foundation

/// Read-only filesystem scan shared by the batch preview and the existing automatic matcher.
struct MissingRelinkPlan: Sendable {
    enum Status: CaseIterable, Hashable, Sendable {
        case ready, ambiguous, mismatch, none
        var label: String {
            switch self {
            case .ready: return TroveL10n.t("delivery.maint.matches", fallback: "待确认")
            case .ambiguous: return TroveL10n.t("delivery.maint.ambiguous", fallback: "多个候选")
            case .mismatch: return TroveL10n.t("delivery.maint.mismatch", fallback: "信息不符")
            case .none: return TroveL10n.t("delivery.maint.none", fallback: "未找到")
            }
        }
    }

    struct Candidate: Hashable, Identifiable, Sendable {
        let url: URL
        let size: Int64
        let modified: Date?
        var id: String { url.path }
        var parent: String { url.deletingLastPathComponent().lastPathComponent.lowercased() }

        init?(_ url: URL) {
            guard let properties = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]),
                  properties.isRegularFile == true, properties.isSymbolicLink != true,
                  FileManager.default.isReadableFile(atPath: url.path), !ICloudPlatformService.isDataless(path: url.path) else { return nil }
            self.url = url.standardizedFileURL
            self.size = Int64(properties.fileSize ?? 0)
            self.modified = properties.contentModificationDate
        }

        func matches(_ entry: MissingItemEntry) -> Bool {
            (entry.size <= 0 || size == entry.size) && (entry.ext.isEmpty || url.pathExtension.lowercased() == entry.ext.lowercased())
        }

        func evidence(for row: Row) -> String {
            let item = row.item
            var fields: [String] = [TroveFormat.bytes(size)]
            let basename = url.lastPathComponent.lowercased()
            if basename.hasPrefix(item.id.lowercased() + "__") { fields.append(TroveL10n.t("delivery.maint.idPrefix", fallback: "素材标识相符")) }
            if basename == URL(fileURLWithPath: item.expectedPath).lastPathComponent.lowercased()
                || basename == "\(item.name).\(item.ext)".lowercased() { fields.append(TroveL10n.t("delivery.maint.sameName", fallback: "文件名相符")) }
            fields.append(item.size <= 0 ? TroveL10n.t("delivery.maint.sizeUnknown", fallback: "原大小未知") : (size == item.size ? TroveL10n.t("delivery.maint.sizeOK", fallback: "大小相符") : TroveL10n.t("delivery.maint.sizeDiff", fallback: "大小不同")))
            if !item.ext.isEmpty && url.pathExtension.lowercased() != item.ext.lowercased() { fields.append(TroveL10n.t("delivery.maint.extDiff", fallback: "格式不同")) }
            if parent == row.parent { fields.append(TroveL10n.t("delivery.maint.parentMatch", fallback: "父目录相符")) }
            return fields.joined(separator: " · ")
        }
    }

    struct Row: Identifiable, Sendable {
        let item: MissingItemEntry
        let candidates: [Candidate]
        var suggested: Candidate?
        var id: String { item.id }
        var folder: String {
            item.expectedPath.isEmpty ? "—" : URL(fileURLWithPath: item.expectedPath).deletingLastPathComponent().path
        }
        var parent: String { URL(fileURLWithPath: folder).lastPathComponent.lowercased() }
        var status: Status {
            if candidates.isEmpty { return .none }
            if suggested != nil { return .ready }
            return candidates.contains { $0.matches(item) } ? .ambiguous : .mismatch
        }
    }
    let rows: [Row]

    static func scan(root: URL, entries: [MissingItemEntry]) -> Self {
        let fm = FileManager.default
        var byName: [String: [Candidate]] = [:]
        var byID: [String: [Candidate]] = [:]
        func names(_ item: MissingItemEntry) -> Set<String> {
            var keys = Set<String>()
            if !item.expectedPath.isEmpty {
                keys.insert(URL(fileURLWithPath: item.expectedPath).lastPathComponent.lowercased())
            }
            if !item.name.isEmpty {
                let base = item.ext.isEmpty ? item.name : "\(item.name).\(item.ext)"
                keys.insert(base.lowercased())
                keys.insert("\(item.id)__\(base)".lowercased())
            }
            return keys
        }
        let keys = Set(entries.flatMap(names))
        let ids = Set(entries.map { $0.id.lowercased() })
        if let enumerator = fm.enumerator(at: root.standardizedFileURL, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            for case let url as URL in enumerator {
                if Task.isCancelled { return Self(rows: []) }
                let name = url.lastPathComponent.lowercased()
                let prefix = name.range(of: "__").map { String(name[..<$0.lowerBound]) } ?? ""
                guard keys.contains(name) || ids.contains(prefix), let candidate = Candidate(url) else { continue }
                if keys.contains(name) { byName[name, default: []].append(candidate) }
                if ids.contains(prefix) { byID[prefix, default: []].append(candidate) }
            }
        }
        var rows: [Row] = []
        var sourceUse: [URL: Int] = [:]
        for item in entries {
            var pool = Set(byID[item.id.lowercased()] ?? [])
            for key in names(item) { pool.formUnion(byName[key] ?? []) }
            var row = Row(item: item, candidates: pool.sorted { $0.url.path < $1.url.path })
            let matching = row.candidates.filter { $0.matches(item) }
            if matching.count == 1 {
                row.suggested = matching[0]
            } else if !item.expectedPath.isEmpty {
                let sameParent = matching.filter { $0.parent == row.parent }
                if sameParent.count == 1 { row.suggested = sameParent[0] }
            }
            if let url = row.suggested?.url { sourceUse[url, default: 0] += 1 }
            rows.append(row)
        }
        for i in rows.indices {
            if let url = rows[i].suggested?.url, sourceUse[url, default: 0] > 1 { rows[i].suggested = nil }
        }
        return Self(rows: rows)
    }
}
