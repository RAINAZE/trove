import Foundation

/// Section order is independent of paint order. A folded frame keeps its
/// original geometry in the document, so expanding it is lossless.
enum BoardSections {
    static func ordered(_ nodes: [MoodboardNode]) -> [MoodboardNode] {
        nodes.filter { $0.kind == .frame }.sorted {
            let a = $0.sectionOrder ?? Int.max
            let b = $1.sectionOrder ?? Int.max
            return a == b ? ($0.zIndex, $0.id) < ($1.zIndex, $1.id) : a < b
        }
    }

    static func moved(_ frame: MoodboardNode, by delta: Int, in board: MoodboardDoc) -> MoodboardDoc {
        var frames = ordered(board.items)
        guard let index = frames.firstIndex(where: { $0.id == frame.id }),
              frames.indices.contains(index + delta), frame.canMove, frames[index + delta].canMove else { return board }
        frames.swapAt(index, index + delta)
        var result = board
        let ranks = Dictionary(uniqueKeysWithValues: frames.enumerated().map { ($0.element.id, $0.offset) })
        for i in result.items.indices where result.items[i].kind == .frame {
            result.items[i].sectionOrder = ranks[result.items[i].id]
        }
        return result
    }

    static func projected(_ nodes: [MoodboardNode]) -> [MoodboardNode] {
        let folded = nodes.filter { $0.kind == .frame && $0.collapsed }
        guard !folded.isEmpty else { return nodes }
        return nodes.compactMap { node in
            if node.kind != .frame { return folded.contains { MoodboardLayout.includes($0, node) } ? nil : node }
            guard node.collapsed else { return node }
            var header = node
            header.h = min(48, node.h)
            header.title = "▸ " + node.title
            header.locked = true
            return header
        }
    }
}

struct BoardSemanticPreview: Sendable {
    let nodes: [MoodboardNode]
    let groups: [[String]]
    let unchanged: Int

    // Move clustered visual nodes only. Isolated members, locked positions and
    // unindexed assets remain untouched. Place each cluster on its own row.
    static func arrange(_ nodes: [MoodboardNode], clusters: [TroveVecCluster]) -> Self? {
        let movable = Dictionary(grouping: nodes.filter(\.canMove)) { TroveLibraryHandle.itemUid(forId: $0.itemId) }
        let sets = clusters.map { $0.uids.flatMap { movable[$0] ?? [] } }.filter { $0.count >= 2 }
        guard !sets.isEmpty else { return nil }
        let moving = Set(sets.flatMap { $0.map(\.id) })
        let stationary = nodes.filter { !moving.contains($0.id) }
        let x = nodes.map(\.x).min() ?? 0
        var y = stationary.map { $0.y + $0.h + 48 }.max() ?? nodes.map(\.y).min() ?? 0
        var positioned = [String: MoodboardNode]()
        for group in sets {
            let layout = BoardArrangement.grid.preview(group)
            let box = BoardReferenceArea.bounds(layout)
            for var item in layout {
                item.x += x - box.minX
                item.y += y - box.minY
                positioned[item.id] = item
            }
            y += box.height + 104
        }
        return Self(nodes: nodes.map { positioned[$0.id] ?? $0 }, groups: sets.map { $0.map(\.id) },
                    unchanged: stationary.filter(\.canMove).count)
    }

    func applying(to board: MoodboardDoc, creatingFrames: Bool) -> MoodboardDoc {
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        var result = board
        result.items = board.items.map { byID[$0.id] ?? $0 }
        if creatingFrames {
            let moving = Set(groups.flatMap { $0 })
            result.items.removeAll { frame in
                guard frame.kind == .frame, frame.id.hasPrefix("sem_frame_"), frame.canMove, !frame.collapsed else { return false }
                let members = board.items.filter { $0.kind != .frame && MoodboardLayout.includes(frame, $0) }
                return !members.isEmpty && members.allSatisfy { moving.contains($0.id) }
            }
            for (offset, keys) in groups.enumerated() {
                let title = ReferenceText.t("semantic") + " \(offset + 1)"
                result = BoardReferenceArea.setSection(title, wrapping: keys.compactMap { byID[$0] }, in: result)
                result.items[0].id = "sem_frame_" + UUID().uuidString
                result.items[0].sectionOrder = offset
            }
        }
        return result
    }
}
