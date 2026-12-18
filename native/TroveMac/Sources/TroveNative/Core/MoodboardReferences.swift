import Foundation

struct BoardColors: Decodable, Sendable {
    struct Request: Encodable, Sendable {
        let revision: UInt64
        let ids: [String]
        let hidden: Set<String>
    }
    let palette: [String]
    let primary: [String: String]
}

extension AppState {
    func boardColors(ids: [String]) async throws -> BoardColors {
        guard let lib = libHandle else { throw CancellationError() }
        let request = BoardColors.Request(revision: lib.rev, ids: ids, hidden: hiddenReferenceFolders)
        let vault = privacyVault.stateRevision
        let values = try await Task.detached(priority: .userInitiated) {
            let result: BoardColors = try lib.readWorkflow("board_colors", payload: request)
            return result
        }.value
        guard !Task.isCancelled, lib === libHandle, lib.rev == request.revision,
              privacyVault.stateRevision == vault else { throw CancellationError() }
        return values
    }
}

enum BoardArrangement: String, CaseIterable, Identifiable {
    case original, grid, columns, strip, semantic
    var id: String { rawValue }
    var title: String { ReferenceText.t(rawValue) }

    func preview(_ nodes: [MoodboardNode]) -> [MoodboardNode] {
        let movable = nodes.filter(\.canMove)
        guard self != .original, self != .semantic, !movable.isEmpty else { return nodes }
        let count = self == .strip ? movable.count : Int(ceil(sqrt(Double(movable.count))))
        let gap = 18.0
        let x = movable.map(\.x).min() ?? 0
        let y = movable.map(\.y).min() ?? 0
        let width = movable.map(\.w).max() ?? 200
        let height = movable.map(\.h).max() ?? 200
        var bottom = Array(repeating: y, count: count)
        var index = 0
        return nodes.map { source in
            guard source.canMove else { return source }
            var node = source
            let col = self == .columns ? (bottom.indices.min { bottom[$0] < bottom[$1] } ?? 0) : index % count
            node.x = x + Double(col) * (width + gap)
            node.y = self == .columns ? bottom[col] : y + Double(index / count) * (height + gap)
            node.rotation = 0
            bottom[col] = node.y + node.h + gap
            index += 1
            return node
        }
    }
}

enum BoardReferenceArea {
    static func visualNodes(in visible: [MoodboardNode], selected: Set<String>, section: String) -> [MoodboardNode] {
        let frames = visible.filter { $0.kind == .frame && (section == "selection" ? selected.contains($0.id) : $0.id == section) }
        return visible.filter { node in
            guard node.kind == .image || node.kind == .pageExcerpt, !node.itemId.isEmpty else { return false }
            return section == "all" || (section == "selection" && selected.contains(node.id)) ||
                frames.contains { MoodboardLayout.includes($0, node) }
        }
    }

    static func bounds(_ nodes: [MoodboardNode]) -> CGRect {
        nodes.reduce(CGRect.null) { area, node in
            area.union(CGRect(x: node.x, y: node.y, width: node.w, height: node.h))
        }
    }

    static func setSection(_ name: String, wrapping nodes: [MoodboardNode], in board: MoodboardDoc,
                           frameID: String? = nil) -> MoodboardDoc {
        guard !nodes.isEmpty else { return board }
        var updated = board
        let box = bounds(nodes).insetBy(dx: -22, dy: -22)
        var frame = MoodboardNode(id: "n_" + UUID().uuidString, itemId: "", x: box.minX, y: box.minY - 28,
            w: box.width, h: box.height + 28, zIndex: (board.items.map(\.zIndex).min() ?? 0) - 1,
            kind: .frame, aspectLocked: false, colorHex: "#4479BB", title: name)
        if let id = frameID, let idx = updated.items.firstIndex(where: { $0.id == id && $0.kind == .frame }) {
            guard board.items[idx].canMove else { return board }
            frame = updated.items[idx]
            frame.x = box.minX
            frame.y = box.minY - 28
            frame.w = box.width
            frame.h = box.height + 28
            frame.title = name
            updated.items[idx] = frame
        } else {
            updated.items.insert(frame, at: 0)
        }
        return updated
    }

    static func addingColors(_ colors: [String], title: String, position: CGPoint, to board: MoodboardDoc) -> MoodboardDoc {
        var updated = board
        let palette = Array(colors.prefix(6))
        updated.items.append(MoodboardNode(id: "n_" + UUID().uuidString, itemId: "",
            x: position.x, y: position.y, w: 320, h: 108, zIndex: (updated.items.map(\.zIndex).max() ?? 0) + 1,
            note: palette.joined(separator: "  "), kind: .swatch, aspectLocked: false,
            colorHex: palette.joined(separator: ","), title: title))
        return updated
    }
}
