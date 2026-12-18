import Combine
import Foundation

// MARK: - Moodboard Node Connectors Store (Library-External STATE_DIR, Zero Library Pollution)

struct MoodboardConnector: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var fromNodeId: String
    var toNodeId: String
    var label: String = ""
    var colorHex: String = "#38BDF8"
}

@MainActor
final class MoodboardConnectorStore: ObservableObject {
    static let shared = MoodboardConnectorStore()

    @Published private(set) var revision: UInt64 = 0
    /// Keyed by `libraryKey -> [boardId: [MoodboardConnector]]`
    private var storage: [String: [String: [MoodboardConnector]]] = [:]
    private var loadStarted: Bool = false
    private var mutatedLibKeys: Set<String> = []

    private static var storeURL: URL {
        TrovePaths.stateRoot().appendingPathComponent("moodboard_connectors.json")
    }

    private func ensureLoaded() {
        guard !loadStarted else { return }
        loadStarted = true
        let url = Self.storeURL
        Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode([String: [String: [MoodboardConnector]]].self, from: data)
            else { return }
            await MainActor.run {
                var merged = decoded
                for (k, v) in self.storage where self.mutatedLibKeys.contains(k) {
                    merged[k] = v
                }
                self.storage = merged
                self.revision &+= 1
            }
        }
    }

    private func persist() {
        let snap = storage
        let url = Self.storeURL
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snap) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    func connectors(forBoardId boardId: String, libKey: String) -> [MoodboardConnector] {
        ensureLoaded()
        let atlasEdges = AtlasCanvasStore.shared.edges(forBoardId: boardId)
        if !atlasEdges.isEmpty {
            return atlasEdges.map { $0.toConnector() }
        }
        return storage[libKey]?[boardId] ?? []
    }

    /// Synchronizes SQLite-backed `moodboard_edges` into the shared in-memory mirror
    /// without rewriting the deprecated legacy JSON file.
    func syncFromAtlasEdges(_ list: [MoodboardConnector], boardId: String, libKey: String) {
        mutatedLibKeys.insert(libKey)
        var byBoard = storage[libKey] ?? [:]
        byBoard[boardId] = list
        storage[libKey] = byBoard
        revision &+= 1
    }

    func snapshot(forLibKey libKey: String) -> [String: [MoodboardConnector]] {
        ensureLoaded()
        return storage[libKey] ?? [:]
    }

    func restoreSnapshot(_ snap: [String: [MoodboardConnector]], forLibKey libKey: String) {
        ensureLoaded()
        mutatedLibKeys.insert(libKey)
        storage[libKey] = snap
        revision &+= 1
        persist()
    }

    func hasConnector(between a: String, and b: String, boardId: String, libKey: String) -> Bool {
        let list = connectors(forBoardId: boardId, libKey: libKey)
        return list.contains {
            ($0.fromNodeId == a && $0.toNodeId == b) || ($0.fromNodeId == b && $0.toNodeId == a)
        }
    }

    /// Toggles a connector between `fromId` and `toId`. Returns `true` if created, `false` if removed.
    @discardableResult
    func toggleConnector(from fromId: String, to toId: String, boardId: String, libKey: String) -> Bool {
        ensureLoaded()
        guard fromId != toId else { return false }
        mutatedLibKeys.insert(libKey)
        var byBoard = storage[libKey] ?? [:]
        var list = byBoard[boardId] ?? []
        if let idx = list.firstIndex(where: {
            ($0.fromNodeId == fromId && $0.toNodeId == toId) || ($0.fromNodeId == toId && $0.toNodeId == fromId)
        }) {
            list.remove(at: idx)
            byBoard[boardId] = list
            storage[libKey] = byBoard
            revision &+= 1
            persist()
            return false
        } else {
            let conn = MoodboardConnector(
                id: "c_\(UUID().uuidString.prefix(8))",
                fromNodeId: fromId,
                toNodeId: toId
            )
            list.append(conn)
            byBoard[boardId] = list
            storage[libKey] = byBoard
            revision &+= 1
            persist()
            return true
        }
    }

    func pruneOrphans(validNodeIds: Set<String>, boardId: String, libKey: String) {
        ensureLoaded()
        guard var byBoard = storage[libKey], var list = byBoard[boardId] else { return }
        let before = list.count
        list.removeAll { !validNodeIds.contains($0.fromNodeId) || !validNodeIds.contains($0.toNodeId) }
        if list.count != before {
            byBoard[boardId] = list
            storage[libKey] = byBoard
            revision &+= 1
            persist()
        }
    }

    func copyConnectors(from oldBoardId: String, to newBoardId: String, idMap: [String: String], libKey: String) {
        ensureLoaded()
        let src = storage[libKey]?[oldBoardId] ?? []
        guard !src.isEmpty else { return }
        let copied: [MoodboardConnector] = src.compactMap { c in
            guard let nf = idMap[c.fromNodeId], let nt = idMap[c.toNodeId] else { return nil }
            return MoodboardConnector(id: "c_\(UUID().uuidString.prefix(8))", fromNodeId: nf, toNodeId: nt, label: c.label, colorHex: c.colorHex)
        }
        guard !copied.isEmpty else { return }
        var byBoard = storage[libKey] ?? [:]
        byBoard[newBoardId] = copied
        storage[libKey] = byBoard
        revision &+= 1
        persist()
    }
}
