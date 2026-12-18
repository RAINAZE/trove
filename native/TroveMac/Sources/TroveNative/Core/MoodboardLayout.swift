import Foundation

/// All hit testing is in viewport points, independent of the zoom and display scale.
enum MoodboardLayout {
    static let gripSide: CGFloat = 24

    static func grip(in frame: CGRect) -> CGRect? {
        guard frame.width >= 50, frame.height >= 48 else { return nil }
        return CGRect(x: frame.maxX - gripSide, y: frame.maxY - gripSide, width: gripSide, height: gripSide)
    }

    static func size(width: Double, height: Double, delta: CGSize, aspectLocked: Bool) -> CGSize {
        guard aspectLocked, width > 0, height > 0 else {
            return CGSize(width: max(80, width + delta.width), height: max(60, height + delta.height))
        }
        let factor = abs(delta.width) >= abs(delta.height) ? 1 + delta.width / width : 1 + delta.height / height
        let scale = max(80 / width, 60 / height, factor)
        return CGSize(width: width * scale, height: height * scale)
    }

    static func movingIDs(_ selected: Set<String>, nodes: [MoodboardNode]) -> Set<String> {
        let movable = nodes.filter { selected.contains($0.id) && $0.canMove }
        var result = Set(movable.map(\.id))
        let frames = movable.filter { $0.kind == .frame }
        if !frames.isEmpty {
            for item in nodes where item.canMove && item.kind != .frame && frames.contains(where: { includes($0, item) }) {
                result.insert(item.id)
            }
        }
        return result
    }

    static func includes(_ frame: MoodboardNode, _ node: MoodboardNode) -> Bool {
        let x = node.x + node.w * 0.5
        let y = node.y + node.h * 0.5
        return frame.x <= x && frame.x + frame.w >= x && frame.y <= y && frame.y + frame.h >= y
    }

    enum Field: String, CaseIterable {
        case x = "X", y = "Y", width = "W", height = "H", rotation = "°"
        var label: String {
            switch self {
            case .x: return TroveL10n.t("delivery.board.x", fallback: "横坐标")
            case .y: return TroveL10n.t("delivery.board.y", fallback: "纵坐标")
            case .width: return TroveL10n.t("delivery.board.w", fallback: "宽度")
            case .height: return TroveL10n.t("delivery.board.h", fallback: "高度")
            case .rotation: return TroveL10n.t("delivery.board.rotation", fallback: "旋转角度")
            }
        }
        func value(_ node: MoodboardNode) -> Double {
            switch self {
            case .x: return node.x
            case .y: return node.y
            case .width: return node.w
            case .height: return node.h
            case .rotation: return node.rotation
            }
        }
        func editable(_ node: MoodboardNode) -> Bool {
            !node.locked && (node.canMove || (self != .x && self != .y))
        }
    }

    static func set(_ field: Field, value: Double, on id: String, in board: MoodboardDoc) -> MoodboardDoc? {
        guard value.isFinite, abs(value) <= 1_000_000,
              let i = board.items.firstIndex(where: { $0.id == id }) else { return nil }
        let node = board.items[i]
        guard field.editable(node) else { return nil }
        var result = board
        switch field {
        case .x, .y:
            let delta = value - field.value(node)
            let group = movingIDs([id], nodes: board.items)
            for j in result.items.indices where group.contains(result.items[j].id) {
                if field == .x { result.items[j].x += delta } else { result.items[j].y += delta }
            }
        case .width, .height:
            guard value >= (field == .width ? 80 : 60) else { return nil }
            let delta = CGSize(width: field == .width ? value - node.w : 0, height: field == .height ? value - node.h : 0)
            let s = size(width: node.w, height: node.h, delta: delta, aspectLocked: node.aspectLocked)
            guard abs((field == .width ? s.width : s.height) - value) < 0.001,
                  s.width <= 1_000_000, s.height <= 1_000_000 else { return nil }
            result.items[i].w = s.width
            result.items[i].h = s.height
        case .rotation:
            result.items[i].rotation = value.truncatingRemainder(dividingBy: 360)
        }
        return result
    }

    enum Alignment: CaseIterable, Hashable {
        case left, centerX, right, top, centerY, bottom, distributeX, distributeY, width, height
        var label: String {
            switch self {
            case .left: return TroveL10n.t("moodboard.s2.align.left", fallback: "左对齐")
            case .right: return TroveL10n.t("delivery.board.right", fallback: "右对齐")
            case .top: return TroveL10n.t("moodboard.s2.align.top", fallback: "顶对齐")
            case .bottom: return TroveL10n.t("delivery.board.bottom", fallback: "底对齐")
            case .centerX: return TroveL10n.t("delivery.board.centerX", fallback: "水平居中")
            case .centerY: return TroveL10n.t("delivery.board.centerY", fallback: "垂直居中")
            case .distributeX: return TroveL10n.t("moodboard.s2.align.distribute_h", fallback: "水平均匀分布")
            case .distributeY: return TroveL10n.t("delivery.board.vertical", fallback: "垂直均匀分布")
            case .width: return TroveL10n.t("delivery.board.equalW", fallback: "等宽")
            case .height: return TroveL10n.t("delivery.board.equalH", fallback: "等高")
            }
        }
        var icon: String {
            switch self {
            case .left: return "align.horizontal.left"
            case .right: return "align.horizontal.right"
            case .top: return "align.vertical.top"
            case .bottom: return "align.vertical.bottom"
            case .centerX: return "align.horizontal.center"
            case .centerY: return "align.vertical.center"
            case .distributeX: return "distribute.horizontal.center"
            case .distributeY: return "distribute.vertical.center"
            case .width: return "arrow.left.and.right"
            case .height: return "arrow.up.and.down"
            }
        }
        var resizes: Bool { self == .width || self == .height }
        var minimum: Int { self == .distributeX || self == .distributeY ? 3 : 2 }
        func accepts(_ node: MoodboardNode) -> Bool { resizes ? !node.locked : node.canMove }
    }

    static func align(_ action: Alignment, selected: Set<String>, in board: MoodboardDoc) -> MoodboardDoc {
        var result = board
        let nodes = board.items
        let indices = nodes.indices.filter { selected.contains(nodes[$0].id) && action.accepts(nodes[$0]) }
        guard indices.count >= action.minimum else { return board }
        let minX = indices.map { nodes[$0].x }.min() ?? 0
        let maxX = indices.map { nodes[$0].x + nodes[$0].w }.max() ?? 0
        let minY = indices.map { nodes[$0].y }.min() ?? 0
        let maxY = indices.map { nodes[$0].y + nodes[$0].h }.max() ?? 0
        let width = indices.map { nodes[$0].w }.max() ?? 0
        let height = indices.map { nodes[$0].h }.max() ?? 0
        switch action {
        case .distributeX, .distributeY:
            let horizontal = action == .distributeX
            let sorted = indices.sorted { horizontal ? nodes[$0].x < nodes[$1].x : nodes[$0].y < nodes[$1].y }
            let span = horizontal ? maxX - minX : maxY - minY
            let total = indices.reduce(0.0) { $0 + (horizontal ? nodes[$1].w : nodes[$1].h) }
            let gap = max(0, (span - total) / Double(indices.count - 1))
            var cursor = horizontal ? minX : minY
            for i in sorted {
                if horizontal { result.items[i].x = cursor } else { result.items[i].y = cursor }
                cursor += (horizontal ? nodes[i].w : nodes[i].h) + gap
            }
        default:
            for i in indices {
                let node = nodes[i]
                switch action {
                case .left: result.items[i].x = minX
                case .right: result.items[i].x = maxX - node.w
                case .centerX: result.items[i].x = (minX + maxX - node.w) * 0.5
                case .top: result.items[i].y = minY
                case .bottom: result.items[i].y = maxY - node.h
                case .centerY: result.items[i].y = (minY + maxY - node.h) * 0.5
                case .width:
                    result.items[i].w = width
                    if node.aspectLocked { result.items[i].h = node.h * width / max(1, node.w) }
                case .height:
                    result.items[i].h = height
                    if node.aspectLocked { result.items[i].w = node.w * height / max(1, node.h) }
                case .distributeX, .distributeY: break
                }
            }
        }
        if !action.resizes {
            let frames = indices.filter { nodes[$0].kind == .frame }
            for i in nodes.indices where !frames.isEmpty && nodes[i].kind != .frame && nodes[i].canMove && !selected.contains(nodes[i].id) {
                guard let frame = frames.first(where: { includes(nodes[$0], nodes[i]) }) else { continue }
                result.items[i].x += result.items[frame].x - nodes[frame].x
                result.items[i].y += result.items[frame].y - nodes[frame].y
            }
        }
        return result
    }
}
