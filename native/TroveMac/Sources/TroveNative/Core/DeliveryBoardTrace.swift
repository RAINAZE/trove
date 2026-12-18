import Foundation

/// Store stable board references with a delivered asset. Names, section labels and image URLs
/// are resolved only when viewing the trace in the current, unlocked workspace.
struct DeliveryBoardIndex {
    private var byAsset: [String: [String]] = [:]

    init(boards: [MoodboardDoc], assets: Set<String>) {
        for board in boards {
            var seen = Set<String>()
            for node in board.items where node.kind == .image || node.kind == .pageExcerpt {
                let id = node.itemId
                if assets.contains(id), seen.insert(id).inserted {
                    byAsset[id, default: []].append(board.id)
                }
            }
        }
    }

    func snapshot(_ items: [DeliveryStamp]) -> [DeliveryStamp] {
        items.map { item in
            var stamp = item
            stamp.boardIDs = byAsset[item.id]
            return stamp
        }
    }

    /// Never transfer a historical reference to an unrelated or no-longer-referenced board.
    func portable(_ items: [DeliveryStamp]) -> [DeliveryStamp] {
        items.map { item in
            var stamp = item
            let recorded = Set(item.boardIDs ?? [])
            let matches = byAsset[item.id]?.filter(recorded.contains) ?? []
            stamp.boardIDs = matches.isEmpty ? nil : matches
            return stamp
        }
    }
}

struct DeliveryTraceStep: Identifiable {
    let version: DeliveryVersion
    let item: DeliveryStamp
    var id: String { version.id }

    /// Follow only this version's ancestors. Sibling deliveries have independent numbering.
    static func chain(version: DeliveryVersion, asset: String, versions: [DeliveryVersion]) -> [Self] {
        let lookup = Dictionary(versions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var cursor: DeliveryVersion? = version
        var visited = Set<String>()
        var steps: [Self] = []
        while let value = cursor, value.projectID == version.projectID, visited.insert(value.id).inserted {
            if let stamp = value.items.first(where: { $0.id == asset }) {
                steps.append(Self(version: value, item: stamp))
            }
            cursor = value.parentID.flatMap { lookup[$0] }
        }
        return steps
    }
}

struct BoardDeliveryUse: Identifiable, Sendable {
    let id: String
    let title: String
    let assets: Set<String>
    let retained: Int

    static func matches(
        versions: [DeliveryVersion], projects: Set<String>, board: String, visible: Set<String>
    ) -> [Self] {
        versions.compactMap { version in
            guard let project = version.projectID, projects.contains(project) else { return nil }
            let matches = version.items.filter { visible.contains($0.id) && $0.boardIDs?.contains(board) == true }
            guard !matches.isEmpty else { return nil }
            return Self(id: version.id, title: version.label, assets: Set(matches.map(\.id)),
                        retained: matches.filter { $0.status == .retained }.count)
        }
    }
}

@MainActor
extension AppState {
    func captureDeliveryBoards(_ stamps: [DeliveryStamp], projectID: String?) -> [DeliveryStamp] {
        guard let projectID, let project = workbench.projects.first(where: { $0.id == projectID }),
              !project.boards.isEmpty else { return stamps }
        let linked = Set(project.boards)
        let boards = extendedMeta.doc.moodboards.filter { linked.contains($0.id) }
        return DeliveryBoardIndex(boards: boards, assets: Set(stamps.map(\.id))).snapshot(stamps)
    }
}
