import Foundation

struct SelectionSummary: Sendable {
    struct Membership: Identifiable, Sendable {
        enum Key: Hashable, Sendable {
            case tag(String), folder(String)
        }
        let id: Key
        let name: String
        var members: [UInt32] = []
    }

    private struct Page: Decodable {
        struct Tag: Decodable { let display: String; let members: [UInt32] }
        let ids: [String]
        let bytes: Int64
        let unknown_sizes: Int
        let stars: [[UInt32]]
        let tags: [String: Tag]
        let folders: [String: [UInt32]]
    }

    let library: ObjectIdentifier
    var orderID = UUID()
    let revision: UInt64
    let selection: Set<UInt32>
    var ids: [UInt32: String] = [:]
    var totalBytes: Int64 = 0
    var unknownSizes = 0
    var stars = Array(repeating: [UInt32](), count: 6)
    var flags: [TriageFlag: [UInt32]] = [:]
    var rows: [Membership.Key: Membership] = [:]
    var order: [Membership.Key] = []
    var cloudOnlyIds: [String] = []
    var downloadedIds: [String] = []
    var count: Int { selection.count }
    var uniformStar: Int? { stars.firstIndex { $0.count == count } }
    var uniformTriage: TriageFlag? { flags.first { $0.value.count == count }?.key }

    func itemIDs(_ members: some Sequence<UInt32>) -> [String] {
        members.compactMap { ids[$0] }
    }

    // One cancellable read per page. Keep previous rows (including empty ones) at their
    // original positions while editing, so that another click never lands on a moved tag.
    static func read(
        lib: TroveLibraryHandle, selection: Set<UInt32>, hidden: Set<String>,
        triage: [String: Int], residency: [String: CloudItemResidency],
        folderNames: [String: String], previous: SelectionSummary? = nil,
        progress: @MainActor @Sendable (Int) -> Void = { _ in }
    ) async throws -> SelectionSummary {
        var summary = SelectionSummary(library: ObjectIdentifier(lib), revision: lib.rev, selection: selection)
        if let previous, previous.library == summary.library, previous.selection == selection {
            summary.orderID = previous.orderID
            summary.order = previous.order
            summary.rows = previous.rows.mapValues { Membership(id: $0.id, name: $0.name) }
        }
        let indices = Array(selection)
        let pageSize = SelectionPageRequest.pageSize
        summary.ids.reserveCapacity(selection.count)
        for start in stride(from: 0, to: indices.count, by: pageSize) {
            try Task.checkCancellation()
            let end = min(start + pageSize, indices.count)
            let request = SelectionPageRequest(revision: summary.revision, indices: Array(indices[start..<end]), hidden: hidden)
            let page: Page = try lib.readWorkflow("selection", payload: request)
            summary.totalBytes += page.bytes
            summary.unknownSizes += page.unknown_sizes
            for (idx, id) in zip(request.indices, page.ids) {
                summary.ids[idx] = id
                let flag = TriageFlag(rawValue: triage[id] ?? 0) ?? .none
                summary.flags[flag, default: []].append(idx)
                if let state = residency[id] {
                    if state.isCloudOnly { summary.cloudOnlyIds.append(id) }
                    if state == .downloadedSynced { summary.downloadedIds.append(id) }
                }
            }
            for (score, members) in page.stars.enumerated() {
                summary.stars[score].append(contentsOf: members)
            }
            for (key, tag) in page.tags {
                let id = Membership.Key.tag(key)
                summary.rows[id, default: Membership(id: id, name: tag.display)].members.append(contentsOf: tag.members)
            }
            for (folder, members) in page.folders {
                let id = Membership.Key.folder(folder)
                summary.rows[id, default: Membership(id: id, name: folderNames[folder] ?? folder)].members.append(contentsOf: members)
            }
            if end < indices.count { await progress(end) }
        }
        try Task.checkCancellation()
        let existing = Set(summary.order)
        let added = summary.rows.values.filter { !existing.contains($0.id) }.sorted {
            if $0.members.count != $1.members.count { return $0.members.count > $1.members.count }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        summary.order.append(contentsOf: added.map(\.id))
        return summary
    }
}
