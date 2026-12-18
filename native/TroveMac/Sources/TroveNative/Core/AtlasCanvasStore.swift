import AppKit
import Combine
import Foundation

// MARK: - SP-1 Spatial Atlas Models (Landmarks, SQLite Edges, Dim-in-Place, Anchor Projection, Crystallize)

struct AtlasViewportLandmark: Identifiable, Codable, Equatable, Hashable, Sendable {
    var slot: Int // 1...9 (⌥1..⌥9)
    var id: String
    var name: String
    var frameId: String?
    var camX: Double
    var camY: Double
    var zoom: Double
    var updatedAtMs: Int64

    init(
        slot: Int,
        id: String = "lm_\(UUID().uuidString.prefix(8))",
        name: String,
        frameId: String? = nil,
        camX: Double,
        camY: Double,
        zoom: Double,
        updatedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0)
    ) {
        self.slot = max(1, min(9, slot))
        self.id = id
        self.name = name
        self.frameId = frameId
        self.camX = camX
        self.camY = camY
        self.zoom = max(0.08, min(6.0, zoom))
        self.updatedAtMs = updatedAtMs
    }
}

struct AtlasEdgeRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var boardId: String
    var fromNodeId: String
    var toNodeId: String
    var relationKind: String
    var label: String
    var colorHex: String
    var syncAssetLink: Bool
    var updatedAtMs: Int64

    init(
        id: String = "edge_\(UUID().uuidString.prefix(8))",
        boardId: String,
        fromNodeId: String,
        toNodeId: String,
        relationKind: String = "related",
        label: String = "",
        colorHex: String = "#38BDF8",
        syncAssetLink: Bool = true,
        updatedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0)
    ) {
        self.id = id
        self.boardId = boardId
        self.fromNodeId = fromNodeId
        self.toNodeId = toNodeId
        self.relationKind = relationKind.isEmpty ? "related" : relationKind
        self.label = label
        self.colorHex = colorHex.isEmpty ? "#38BDF8" : colorHex
        self.syncAssetLink = syncAssetLink
        self.updatedAtMs = updatedAtMs
    }

    func toConnector() -> MoodboardConnector {
        MoodboardConnector(
            id: id,
            fromNodeId: fromNodeId,
            toNodeId: toNodeId,
            label: label,
            colorHex: colorHex
        )
    }

    static func parse(dict: [String: Any], fallbackBoardId: String) -> AtlasEdgeRecord? {
        guard let id = FFIJSON.nonEmptyStr(dict, "id"),
              let fromId = FFIJSON.nonEmptyStr(dict, "fromNodeId", "from_node_id"),
              let toId = FFIJSON.nonEmptyStr(dict, "toNodeId", "to_node_id")
        else { return nil }
        let boardId = FFIJSON.nonEmptyStr(dict, "boardId", "board_id") ?? fallbackBoardId
        let rel = FFIJSON.nonEmptyStr(dict, "relationKind", "relation_kind") ?? "related"
        let label = FFIJSON.str(dict, "label") ?? ""
        let color = FFIJSON.nonEmptyStr(dict, "colorHex", "color_hex") ?? "#38BDF8"
        let syncLink: Bool = {
            if let b = FFIJSON.looseBool(dict, "syncAssetLink", "sync_asset_link") { return b }
            if let n = FFIJSON.int(dict, "syncAssetLink", "sync_asset_link") { return n != 0 }
            return true
        }()
        let ts = FFIJSON.int64(dict, "updatedAtMs", "updated_at_ms") ?? Int64(Date().timeIntervalSince1970 * 1000.0)
        return AtlasEdgeRecord(
            id: id,
            boardId: boardId,
            fromNodeId: fromId,
            toNodeId: toId,
            relationKind: rel,
            label: label,
            colorHex: color,
            syncAssetLink: syncLink,
            updatedAtMs: ts
        )
    }
}

struct AtlasCameraSnapshot: Codable, Equatable, Sendable {
    var x: Double
    var y: Double
    var zoom: Double
}

struct AtlasCanvasStateDocument: Codable, Equatable, Sendable {
    var camera: AtlasCameraSnapshot?
    var landmarks: [AtlasViewportLandmark]
    var anchorNodeIds: [String]

    init(
        camera: AtlasCameraSnapshot? = nil,
        landmarks: [AtlasViewportLandmark] = [],
        anchorNodeIds: [String] = []
    ) {
        self.camera = camera
        self.landmarks = landmarks
        self.anchorNodeIds = anchorNodeIds
    }
}

enum AtlasCrystallizeTarget: String, CaseIterable, Identifiable, Sendable {
    case tag
    case virtualCollection
    case visualRecipe

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tag:
            return TroveL10n.t("atlas.crystallize.tag", fallback: "结晶为标签")
        case .virtualCollection:
            return TroveL10n.t("atlas.crystallize.collection", fallback: "结晶为虚拟合集")
        case .visualRecipe:
            return TroveL10n.t("atlas.crystallize.recipe", fallback: "结晶为视觉配方")
        }
    }

    var systemImage: String {
        switch self {
        case .tag: return "tag"
        case .virtualCollection: return "sparkles.rectangle.stack"
        case .visualRecipe: return "plus.forwardslash.minus"
        }
    }
}

struct AtlasProjectionResult: Sendable {
    let updatedNodes: [MoodboardNode]
    let projectedCount: Int
    let anchorCount: Int
    let usedSemanticVectors: Bool
}

// MARK: - Standalone ObservableObject Store (Zero New AppState @Published)

@MainActor
final class AtlasCanvasStore: ObservableObject {
    static let shared = AtlasCanvasStore()

    /// Maximum visual nodes projected in a single anchor-constrained pass (keeps layout sub-second).
    static let maxAnchorProjectionNodes = 2000

    @Published private(set) var revision: UInt64 = 0
    @Published private(set) var edgesByBoard: [String: [AtlasEdgeRecord]] = [:]
    @Published private(set) var landmarksByBoard: [String: [AtlasViewportLandmark]] = [:]
    @Published private(set) var anchorNodeIdsByBoard: [String: Set<String>] = [:]
    @Published var dimFilterQuery: String = ""
    @Published private(set) var dimFilterMatchedNodeIds: Set<String>? = nil
    @Published private(set) var dimFilterMatchedCount: Int = 0
    @Published private(set) var isDimFilterRunning: Bool = false
    @Published private(set) var isProjecting: Bool = false
    @Published var preferMetalCanvas: Bool = true

    private var activeLibKey: String = ""
    private var migratedLegacyLibKeys: Set<String> = []
    private var loadedBoardKeys: Set<String> = []
    private var dimFilterTask: Task<Void, Never>? = nil

    private static var atlasCacheDir: URL {
        TrovePaths.stateRoot().appendingPathComponent("atlas_canvas_cache", isDirectory: true)
    }

    private static func safeCacheStem(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let s = String(cleaned)
        return s.isEmpty ? "default" : s
    }

    private static func legacyMigrationMarkerURL(libKey: String) -> URL {
        atlasCacheDir.appendingPathComponent("migrated_\(safeCacheStem(libKey)).flag")
    }

    private static func localCanvasStateURL(libKey: String, boardId: String) -> URL {
        atlasCacheDir.appendingPathComponent("state_\(safeCacheStem(libKey))_\(safeCacheStem(boardId)).json")
    }

    private static var legacyConnectorsURL: URL {
        TrovePaths.stateRoot().appendingPathComponent("moodboard_connectors.json")
    }

    private init() {}

    // MARK: - Board State Lifecycle & Legacy Connector Migration

    func bindLibrary(libKey: String, boardId: String, lib: TroveLibraryHandle?, isWritable: Bool) {
        if activeLibKey != libKey {
            activeLibKey = libKey
            loadedBoardKeys.removeAll()
            edgesByBoard.removeAll()
            landmarksByBoard.removeAll()
            anchorNodeIdsByBoard.removeAll()
            clearDimFilter()
        }
        guard !boardId.isEmpty else { return }
        let loadKey = "\(libKey)|\(boardId)"
        guard !loadedBoardKeys.contains(loadKey) else { return }
        loadedBoardKeys.insert(loadKey)

        // Hydrate cached local fallback landmarks immediately so UI has 0 flicker.
        if let localDoc = loadLocalCanvasStateFallback(libKey: libKey, boardId: boardId) {
            if !localDoc.landmarks.isEmpty {
                landmarksByBoard[boardId] = localDoc.landmarks.sorted { $0.slot < $1.slot }
            }
            if !localDoc.anchorNodeIds.isEmpty {
                anchorNodeIdsByBoard[boardId] = Set(localDoc.anchorNodeIds)
            }
        }

        guard let lib else { return }
        let markerURL = Self.legacyMigrationMarkerURL(libKey: libKey)
        let shouldAttemptLegacyMigration = isWritable && !migratedLegacyLibKeys.contains(libKey)
            && !FileManager.default.fileExists(atPath: markerURL.path)
            && !UserDefaults.standard.bool(forKey: "trove.atlas.edgesMigrated.v1." + libKey)
        if shouldAttemptLegacyMigration {
            migratedLegacyLibKeys.insert(libKey)
        }

        let legacyURL = Self.legacyConnectorsURL
        Task.detached(priority: .userInitiated) {
            // 1. One-time read-only migration of legacy `STATE_DIR/moodboard_connectors.json` -> SQLite `moodboard_edges`.
            var migratedCount = 0
            if shouldAttemptLegacyMigration,
               let legacyData = try? Data(contentsOf: legacyURL),
               let legacyAll = try? JSONDecoder().decode([String: [String: [MoodboardConnector]]].self, from: legacyData),
               let legacyByBoard = legacyAll[libKey],
               !legacyByBoard.isEmpty
            {
                var batchEdges: [[String: Any]] = []
                for (bid, list) in legacyByBoard {
                    for conn in list where conn.fromNodeId != conn.toNodeId {
                        batchEdges.append([
                            "id": conn.id,
                            "boardId": bid,
                            "board_id": bid,
                            "fromNodeId": conn.fromNodeId,
                            "from_node_id": conn.fromNodeId,
                            "toNodeId": conn.toNodeId,
                            "to_node_id": conn.toNodeId,
                            "relationKind": "related",
                            "relation_kind": "related",
                            "label": conn.label,
                            "colorHex": conn.colorHex.isEmpty ? "#38BDF8" : conn.colorHex,
                            "color_hex": conn.colorHex.isEmpty ? "#38BDF8" : conn.colorHex,
                            "syncAssetLink": true,
                            "sync_asset_link": 1,
                        ])
                    }
                }
                if !batchEdges.isEmpty {
                    // Prefer dedicated batch import op if supported by s2-rust-graph-bagit, else per-edge upsert.
                    let batchRes = lib.workflowMutate(
                        op: "moodboard_edge.import_legacy",
                        payload: ["edges": batchEdges]
                    )
                    if let batchRes, FFIJSON.isSuccess(batchRes) {
                        migratedCount = batchEdges.count
                    } else {
                        for edgePayload in batchEdges {
                            if let res = lib.workflowMutate(op: "moodboard_edge.upsert", payload: edgePayload),
                               FFIJSON.isSuccess(res)
                            {
                                migratedCount += 1
                            }
                        }
                    }
                    if migratedCount > 0 {
                        let dir = markerURL.deletingLastPathComponent()
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        try? Data("1".utf8).write(to: markerURL, options: .atomic)
                    }
                }
            }

            // 2. Load SQLite `moodboard_edges:<boardId>`
            let fetchedEdges = Self.fetchEdgesFromSQLite(boardId: boardId, lib: lib)

            // 3. Load `canvas_state_json` landmarks & anchors from SQLite (`moodboards` or `workflow_kv`)
            let fetchedState = Self.fetchCanvasStateFromSQLite(boardId: boardId, lib: lib)

            await MainActor.run {
                guard self.activeLibKey == libKey else { return }
                if let fetchedEdges {
                    self.edgesByBoard[boardId] = fetchedEdges
                    MoodboardConnectorStore.shared.syncFromAtlasEdges(
                        fetchedEdges.map { $0.toConnector() },
                        boardId: boardId,
                        libKey: libKey
                    )
                } else {
                    // Fallback to legacy store snapshot while running against Stage-1 Rust binary
                    let fallback = MoodboardConnectorStore.shared.connectors(forBoardId: boardId, libKey: libKey)
                    self.edgesByBoard[boardId] = fallback.map {
                        AtlasEdgeRecord(
                            id: $0.id,
                            boardId: boardId,
                            fromNodeId: $0.fromNodeId,
                            toNodeId: $0.toNodeId,
                            relationKind: "related",
                            label: $0.label,
                            colorHex: $0.colorHex,
                            syncAssetLink: true
                        )
                    }
                }

                if let state = fetchedState {
                    if !state.landmarks.isEmpty {
                        self.landmarksByBoard[boardId] = state.landmarks.sorted { $0.slot < $1.slot }
                    }
                    if !state.anchorNodeIds.isEmpty {
                        self.anchorNodeIdsByBoard[boardId] = Set(state.anchorNodeIds)
                    }
                }
                self.revision &+= 1
            }
        }
    }

    // MARK: - SQLite Edges (`moodboard_edges`)

    func edges(forBoardId boardId: String) -> [AtlasEdgeRecord] {
        edgesByBoard[boardId] ?? []
    }

    func hasEdge(between a: String, and b: String, boardId: String) -> Bool {
        edges(forBoardId: boardId).contains {
            ($0.fromNodeId == a && $0.toNodeId == b) || ($0.fromNodeId == b && $0.toNodeId == a)
        }
    }

    @discardableResult
    func toggleEdge(
        from fromId: String,
        to toId: String,
        boardId: String,
        relationKind: String = "related",
        label: String = "",
        colorHex: String = "#38BDF8",
        syncAssetLink: Bool = true,
        lib: TroveLibraryHandle?,
        libKey: String
    ) -> Bool {
        guard fromId != toId else { return false }
        var list = edgesByBoard[boardId] ?? []
        if let idx = list.firstIndex(where: {
            ($0.fromNodeId == fromId && $0.toNodeId == toId) || ($0.fromNodeId == toId && $0.toNodeId == fromId)
        }) {
            let removed = list.remove(at: idx)
            edgesByBoard[boardId] = list
            revision &+= 1
            MoodboardConnectorStore.shared.syncFromAtlasEdges(list.map { $0.toConnector() }, boardId: boardId, libKey: libKey)
            if let lib {
                let edgeId = removed.id
                let bId = boardId
                Task.detached(priority: .utility) {
                    _ = lib.workflowMutate(
                        op: "moodboard_edge.delete",
                        payload: ["id": edgeId, "edgeId": edgeId, "boardId": bId, "board_id": bId]
                    )
                }
            }
            return false
        } else {
            let edge = AtlasEdgeRecord(
                id: "c_\(UUID().uuidString.prefix(8))",
                boardId: boardId,
                fromNodeId: fromId,
                toNodeId: toId,
                relationKind: relationKind,
                label: label,
                colorHex: colorHex,
                syncAssetLink: syncAssetLink
            )
            list.append(edge)
            edgesByBoard[boardId] = list
            revision &+= 1
            MoodboardConnectorStore.shared.syncFromAtlasEdges(list.map { $0.toConnector() }, boardId: boardId, libKey: libKey)
            persistEdgeUpsert(edge, lib: lib)
            return true
        }
    }

    func pruneOrphanEdges(validNodeIds: Set<String>, boardId: String, lib: TroveLibraryHandle?, libKey: String) {
        guard var list = edgesByBoard[boardId], !list.isEmpty else { return }
        let removed = list.filter { !validNodeIds.contains($0.fromNodeId) || !validNodeIds.contains($0.toNodeId) }
        guard !removed.isEmpty else { return }
        list.removeAll { !validNodeIds.contains($0.fromNodeId) || !validNodeIds.contains($0.toNodeId) }
        edgesByBoard[boardId] = list
        revision &+= 1
        MoodboardConnectorStore.shared.syncFromAtlasEdges(list.map { $0.toConnector() }, boardId: boardId, libKey: libKey)
        if let lib {
            let bId = boardId
            let ids = removed.map(\.id)
            Task.detached(priority: .utility) {
                for eid in ids {
                    _ = lib.workflowMutate(
                        op: "moodboard_edge.delete",
                        payload: ["id": eid, "edgeId": eid, "boardId": bId, "board_id": bId]
                    )
                }
            }
        }
    }

    func copyEdges(
        from oldBoardId: String,
        to newBoardId: String,
        idMap: [String: String],
        lib: TroveLibraryHandle?,
        libKey: String
    ) {
        let src = edgesByBoard[oldBoardId] ?? []
        guard !src.isEmpty else { return }
        let copied: [AtlasEdgeRecord] = src.compactMap { e in
            guard let nf = idMap[e.fromNodeId], let nt = idMap[e.toNodeId] else { return nil }
            return AtlasEdgeRecord(
                id: "c_\(UUID().uuidString.prefix(8))",
                boardId: newBoardId,
                fromNodeId: nf,
                toNodeId: nt,
                relationKind: e.relationKind,
                label: e.label,
                colorHex: e.colorHex,
                syncAssetLink: e.syncAssetLink
            )
        }
        guard !copied.isEmpty else { return }
        edgesByBoard[newBoardId] = copied
        revision &+= 1
        MoodboardConnectorStore.shared.syncFromAtlasEdges(copied.map { $0.toConnector() }, boardId: newBoardId, libKey: libKey)
        for edge in copied {
            persistEdgeUpsert(edge, lib: lib)
        }
    }

    func restoreEdgesSnapshot(_ connectorsByBoard: [String: [MoodboardConnector]], lib: TroveLibraryHandle?, libKey: String) {
        for (bid, list) in connectorsByBoard {
            let records = list.map {
                AtlasEdgeRecord(
                    id: $0.id,
                    boardId: bid,
                    fromNodeId: $0.fromNodeId,
                    toNodeId: $0.toNodeId,
                    relationKind: "related",
                    label: $0.label,
                    colorHex: $0.colorHex,
                    syncAssetLink: true
                )
            }
            edgesByBoard[bid] = records
            for edge in records {
                persistEdgeUpsert(edge, lib: lib)
            }
        }
        revision &+= 1
    }

    private func persistEdgeUpsert(_ edge: AtlasEdgeRecord, lib: TroveLibraryHandle?) {
        guard let lib else { return }
        let payload: [String: Any] = [
            "id": edge.id,
            "boardId": edge.boardId,
            "board_id": edge.boardId,
            "fromNodeId": edge.fromNodeId,
            "from_node_id": edge.fromNodeId,
            "toNodeId": edge.toNodeId,
            "to_node_id": edge.toNodeId,
            "relationKind": edge.relationKind,
            "relation_kind": edge.relationKind,
            "label": edge.label,
            "colorHex": edge.colorHex,
            "color_hex": edge.colorHex,
            "syncAssetLink": edge.syncAssetLink,
            "sync_asset_link": edge.syncAssetLink ? 1 : 0,
            "updatedAtMs": edge.updatedAtMs,
            "updated_at_ms": edge.updatedAtMs,
        ]
        Task.detached(priority: .utility) {
            _ = lib.workflowMutate(op: "moodboard_edge.upsert", payload: payload)
        }
    }

    private nonisolated static func fetchEdgesFromSQLite(boardId: String, lib: TroveLibraryHandle) -> [AtlasEdgeRecord]? {
        guard let raw = lib.workflowGet(section: "moodboard_edges:\(boardId)"),
              FFIJSON.isSuccess(raw)
        else { return nil }
        let data = FFIJSON.unwrapData(raw)
        guard let rows = FFIJSON.dictArray(data, "edges", "items", "moodboard_edges", "moodboardEdges") else {
            return nil
        }
        return rows.compactMap { AtlasEdgeRecord.parse(dict: $0, fallbackBoardId: boardId) }
    }

    // MARK: - Viewport Landmarks (`⌥1..⌥9` in `canvas_state_json.landmarks`)

    func landmarks(forBoardId boardId: String) -> [AtlasViewportLandmark] {
        (landmarksByBoard[boardId] ?? []).sorted { $0.slot < $1.slot }
    }

    func landmark(slot: Int, boardId: String) -> AtlasViewportLandmark? {
        landmarksByBoard[boardId]?.first(where: { $0.slot == slot })
    }

    func saveLandmark(
        slot: Int,
        name: String,
        camX: Double,
        camY: Double,
        zoom: Double,
        frameId: String? = nil,
        boardId: String,
        lib: TroveLibraryHandle?,
        libKey: String
    ) {
        let clampedSlot = max(1, min(9, slot))
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty
            ? TroveL10n.f("atlas.landmark.default_name", fallback: "地标 %d", clampedSlot)
            : trimmedName
        var list = landmarksByBoard[boardId] ?? []
        list.removeAll { $0.slot == clampedSlot }
        list.append(AtlasViewportLandmark(
            slot: clampedSlot,
            name: finalName,
            frameId: frameId,
            camX: camX,
            camY: camY,
            zoom: zoom
        ))
        list.sort { $0.slot < $1.slot }
        landmarksByBoard[boardId] = list
        revision &+= 1
        persistCanvasState(boardId: boardId, camera: AtlasCameraSnapshot(x: camX, y: camY, zoom: zoom), lib: lib, libKey: libKey)
    }

    func removeLandmark(slot: Int, boardId: String, lib: TroveLibraryHandle?, libKey: String) {
        var list = landmarksByBoard[boardId] ?? []
        let before = list.count
        list.removeAll { $0.slot == slot }
        guard list.count != before else { return }
        landmarksByBoard[boardId] = list
        revision &+= 1
        persistCanvasState(boardId: boardId, camera: nil, lib: lib, libKey: libKey)
    }

    // MARK: - Spatial Anchors (for Anchor-Constrained Projection)

    func anchors(forBoardId boardId: String) -> Set<String> {
        anchorNodeIdsByBoard[boardId] ?? []
    }

    func isAnchor(nodeId: String, boardId: String) -> Bool {
        anchorNodeIdsByBoard[boardId]?.contains(nodeId) ?? false
    }

    @discardableResult
    func toggleAnchor(nodeId: String, boardId: String, lib: TroveLibraryHandle?, libKey: String) -> Bool {
        var set = anchorNodeIdsByBoard[boardId] ?? []
        let locked: Bool
        if set.contains(nodeId) {
            set.remove(nodeId)
            locked = false
        } else {
            set.insert(nodeId)
            locked = true
        }
        anchorNodeIdsByBoard[boardId] = set
        revision &+= 1
        persistCanvasState(boardId: boardId, camera: nil, lib: lib, libKey: libKey)
        return locked
    }

    func toggleAnchors(nodeIds: Set<String>, boardId: String, lib: TroveLibraryHandle?, libKey: String) -> Bool {
        guard !nodeIds.isEmpty else { return false }
        var set = anchorNodeIdsByBoard[boardId] ?? []
        let anyUnanchored = nodeIds.contains { !set.contains($0) }
        if anyUnanchored {
            set.formUnion(nodeIds)
        } else {
            set.subtract(nodeIds)
        }
        anchorNodeIdsByBoard[boardId] = set
        revision &+= 1
        persistCanvasState(boardId: boardId, camera: nil, lib: lib, libKey: libKey)
        return anyUnanchored
    }

    func clearAnchors(boardId: String, lib: TroveLibraryHandle?, libKey: String) {
        guard !(anchorNodeIdsByBoard[boardId]?.isEmpty ?? true) else { return }
        anchorNodeIdsByBoard[boardId] = []
        revision &+= 1
        persistCanvasState(boardId: boardId, camera: nil, lib: lib, libKey: libKey)
    }

    private func persistCanvasState(
        boardId: String,
        camera: AtlasCameraSnapshot?,
        lib: TroveLibraryHandle?,
        libKey: String
    ) {
        let doc = AtlasCanvasStateDocument(
            camera: camera,
            landmarks: landmarks(forBoardId: boardId),
            anchorNodeIds: Array(anchors(forBoardId: boardId)).sorted()
        )
        saveLocalCanvasStateFallback(doc, libKey: libKey, boardId: boardId)
        guard let lib,
              let data = try? JSONEncoder().encode(doc),
              let dictObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }
        Task.detached(priority: .utility) {
            _ = lib.workflowMutate(
                op: "workflow_kv.set",
                payload: [
                    "section": "atlas_canvas_state",
                    "key": boardId,
                    "value": dictObj,
                ]
            )
        }
    }

    private nonisolated static func decodeCanvasStateValue(_ rawValue: Any) -> AtlasCanvasStateDocument? {
        if let valDict = rawValue as? [String: Any],
           let vData = try? JSONSerialization.data(withJSONObject: valDict),
           let decoded = try? JSONDecoder().decode(AtlasCanvasStateDocument.self, from: vData)
        {
            return decoded
        }
        if let valStr = rawValue as? String,
           let vData = valStr.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(AtlasCanvasStateDocument.self, from: vData)
        {
            return decoded
        }
        return nil
    }

    private nonisolated static func fetchCanvasStateFromSQLite(boardId: String, lib: TroveLibraryHandle) -> AtlasCanvasStateDocument? {
        if let kvRaw = lib.workflowGet(section: "kv:atlas_canvas_state"), FFIJSON.isSuccess(kvRaw) {
            let data = FFIJSON.unwrapData(kvRaw)
            if let entriesMap = FFIJSON.dict(data, "entries", "kv"),
               let rawVal = entriesMap[boardId],
               let decoded = decodeCanvasStateValue(rawVal)
            {
                return decoded
            }
        }
        if let raw = lib.workflowGet(section: "moodboards"), FFIJSON.isSuccess(raw) {
            let data = FFIJSON.unwrapData(raw)
            if let boards = FFIJSON.dictArray(data, "moodboards", "boards", "items"),
               let board = boards.first(where: { FFIJSON.nonEmptyStr($0, "id") == boardId })
            {
                if let stateStr = FFIJSON.nonEmptyStr(board, "canvasStateJson", "canvas_state_json"),
                   let sData = stateStr.data(using: .utf8),
                   let decoded = try? JSONDecoder().decode(AtlasCanvasStateDocument.self, from: sData)
                {
                    return decoded
                }
                if let stateDict = FFIJSON.dict(board, "canvasState", "canvas_state"),
                   let sData = try? JSONSerialization.data(withJSONObject: stateDict),
                   let decoded = try? JSONDecoder().decode(AtlasCanvasStateDocument.self, from: sData)
                {
                    return decoded
                }
            }
        }
        return nil
    }

    private func saveLocalCanvasStateFallback(_ doc: AtlasCanvasStateDocument, libKey: String, boardId: String) {
        guard let data = try? JSONEncoder().encode(doc) else { return }
        let url = Self.localCanvasStateURL(libKey: libKey, boardId: boardId)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func loadLocalCanvasStateFallback(libKey: String, boardId: String) -> AtlasCanvasStateDocument? {
        let url = Self.localCanvasStateURL(libKey: libKey, boardId: boardId)
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(AtlasCanvasStateDocument.self, from: data)
        {
            return decoded
        }
        if let data = UserDefaults.standard.data(forKey: "trove.atlas.canvasState.v1.\(libKey).\(boardId)"),
           let decoded = try? JSONDecoder().decode(AtlasCanvasStateDocument.self, from: data)
        {
            return decoded
        }
        return nil
    }

    // MARK: - Spatial Memory Dim-in-Place Filter (Zero Coordinate Reflow)

    func clearDimFilter() {
        dimFilterTask?.cancel()
        dimFilterTask = nil
        dimFilterQuery = ""
        dimFilterMatchedNodeIds = nil
        dimFilterMatchedCount = 0
        isDimFilterRunning = false
        revision &+= 1
    }

    func updateDimFilter(query: String, board: MoodboardDoc, appState: AppState) {
        dimFilterQuery = query
        dimFilterTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            dimFilterMatchedNodeIds = nil
            dimFilterMatchedCount = 0
            isDimFilterRunning = false
            revision &+= 1
            return
        }

        let low = trimmed.lowercased()
        let nodesSnapshot = board.items
        let lib = appState.libHandle
        let hiddenIds: Set<String> = Set(
            nodesSnapshot.compactMap { n in
                guard !n.itemId.isEmpty, appState.isItemHiddenInLockedVault(itemId: n.itemId) else { return nil }
                return n.itemId
            }
        )
        let boardItemIds = Array(Set(nodesSnapshot.compactMap { n -> String? in
            guard !n.itemId.isEmpty, !hiddenIds.contains(n.itemId) else { return nil }
            return n.itemId
        }))

        isDimFilterRunning = true
        dimFilterTask = Task.detached(priority: .userInitiated) {
            var matchedAssetIds = Set<String>()
            if let lib, !boardItemIds.isEmpty {
                if let qh = lib.runQueryV2(
                    q: trimmed,
                    sort: "btime_desc",
                    idWhitelist: boardItemIds
                ) {
                    for pos in 0..<qh.total {
                        if Task.isCancelled { return }
                        if let idx = qh.itemIdx(at: pos), let iid = lib.itemId(itemIdx: idx) {
                            matchedAssetIds.insert(iid)
                        }
                    }
                }
            }
            if Task.isCancelled { return }

            var matchedNodeIds = Set<String>()
            for node in nodesSnapshot {
                if !node.itemId.isEmpty && hiddenIds.contains(node.itemId) { continue }
                if !node.itemId.isEmpty && matchedAssetIds.contains(node.itemId) {
                    matchedNodeIds.insert(node.id)
                    continue
                }
                if node.title.lowercased().contains(low)
                    || node.note.lowercased().contains(low)
                    || node.colorHex.lowercased().contains(low)
                {
                    matchedNodeIds.insert(node.id)
                }
            }

            let finalMatched = matchedNodeIds
            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.dimFilterMatchedNodeIds = finalMatched
                self.dimFilterMatchedCount = finalMatched.count
                self.isDimFilterRunning = false
                self.revision &+= 1
            }
        }
    }

    // MARK: - Anchor-Constrained Atlas Projection (<= 2,000 Nodes, Anchor Coordinates Invariant)

    func projectUnanchoredNodes(
        board: MoodboardDoc,
        appState: AppState
    ) async -> AtlasProjectionResult? {
        guard let lib = appState.libHandle, !appState.libraryPath.isEmpty else { return nil }
        let boardId = board.id
        let explicitAnchors = anchors(forBoardId: boardId)

        // Collect visible visual nodes, enforcing strict Private Vault & AI privacy gates.
        struct NodeSpec: Sendable {
            let index: Int
            let nodeId: String
            let itemId: String
            let itemIdx: UInt32
            let itemUid: UInt64
            let x: Double
            let y: Double
            let w: Double
            let h: Double
            let isAnchor: Bool
        }

        var specs: [NodeSpec] = []
        specs.reserveCapacity(min(board.items.count, Self.maxAnchorProjectionNodes))
        for (i, node) in board.items.enumerated() {
            guard (node.kind == .image || node.kind == .pageExcerpt),
                  !node.itemId.isEmpty,
                  !appState.isItemHiddenInLockedVault(itemId: node.itemId),
                  let idx = appState.itemIndex(forItemId: node.itemId),
                  appState.isAIIndexingAllowed(itemIdx: idx)
            else { continue }
            let anchored = explicitAnchors.contains(node.id) || node.locked
            specs.append(NodeSpec(
                index: i,
                nodeId: node.id,
                itemId: node.itemId,
                itemIdx: idx,
                itemUid: TroveLibraryHandle.itemUid(forId: node.itemId),
                x: node.x,
                y: node.y,
                w: max(80.0, node.w),
                h: max(60.0, node.h),
                isAnchor: anchored
            ))
            if specs.count >= Self.maxAnchorProjectionNodes { break }
        }

        let unanchoredCount = specs.filter { !$0.isAnchor }.count
        guard unanchoredCount >= 1, specs.count >= 2 else { return nil }

        let libPath = appState.libraryPath
        let packId = appState.aiModels.activeSemanticPackId
        let snapshot = appState.semanticEngine.vectorReadSnapshot()
        let originalItems = board.items
        isProjecting = true
        defer { isProjecting = false }

        let result: AtlasProjectionResult? = await Task.detached(priority: .userInitiated) { () -> AtlasProjectionResult? in
            // Read the active library's vectors in one batch, with the model's actual dimension.
            let batch = snapshot.vectorMatrix(for: specs.map(\.itemId))
            let usedSemantic = batch.ids.count >= 2
            var vectorsByUid: [UInt64: [Float]] = [:]
            if usedSemantic {
                for (row, id) in batch.ids.enumerated() {
                    let start = row * batch.dim
                    vectorsByUid[TroveLibraryHandle.itemUid(forId: id)] = Array(batch.matrix[start..<(start + batch.dim)])
                }
            }

            if !usedSemantic {
                // Fallback: 6D perceptually uniform OKLab primary+secondary palette vector
                for s in specs {
                    if let detail = lib.itemDetailDict(itemIdx: s.itemIdx),
                       let pals = detail["palettes"] as? [[String: Any]],
                       !pals.isEmpty
                    {
                        var feat = [Float](repeating: 0.0, count: 6)
                        for pIdx in 0..<min(2, pals.count) {
                            if let rgb = pals[pIdx]["color"] as? [Any], rgb.count >= 3,
                               let r = (rgb[0] as? NSNumber)?.doubleValue,
                               let g = (rgb[1] as? NSNumber)?.doubleValue,
                               let b = (rgb[2] as? NSNumber)?.doubleValue
                            {
                                let (l, a, bCh) = Self.srgbToOKLab(r: r / 255.0, g: g / 255.0, b: b / 255.0)
                                feat[pIdx * 3 + 0] = Float(l)
                                feat[pIdx * 3 + 1] = Float(a * 2.5)
                                feat[pIdx * 3 + 2] = Float(bCh * 2.5)
                            }
                        }
                        vectorsByUid[s.itemUid] = Self.l2Normalized(feat)
                    }
                }
            }

            let anchorSpecs = specs.filter { $0.isAnchor && vectorsByUid[$0.itemUid] != nil }
            let movableSpecs = specs.filter { !$0.isAnchor && vectorsByUid[$0.itemUid] != nil }
            guard !movableSpecs.isEmpty else { return nil }

            var targetCenterByIndex: [Int: (x: Double, y: Double)] = [:]
            for a in anchorSpecs {
                targetCenterByIndex[a.index] = (a.x + a.w * 0.5, a.y + a.h * 0.5)
            }

            if anchorSpecs.count >= 2 {
                // Multi-Anchor Barycentric Similarity Projection:
                // Every anchor stays pinned at its exact (x, y); unanchored nodes settle smoothly
                // at their softmax-weighted visual similarity barycenter + deterministic tangent offset.
                let beta: Double = usedSemantic ? 9.0 : 5.5
                let minAX = anchorSpecs.map { $0.x + $0.w * 0.5 }.min() ?? 0
                let maxAX = anchorSpecs.map { $0.x + $0.w * 0.5 }.max() ?? 800
                let minAY = anchorSpecs.map { $0.y + $0.h * 0.5 }.min() ?? 0
                let maxAY = anchorSpecs.map { $0.y + $0.h * 0.5 }.max() ?? 600
                let span = max(480.0, hypot(maxAX - minAX, maxAY - minAY))
                let centroidX = anchorSpecs.reduce(0.0) { $0 + $1.x + $1.w * 0.5 } / Double(anchorSpecs.count)
                let centroidY = anchorSpecs.reduce(0.0) { $0 + $1.y + $1.h * 0.5 } / Double(anchorSpecs.count)

                for (rank, m) in movableSpecs.enumerated() {
                    guard let mv = vectorsByUid[m.itemUid] else { continue }
                    var sims: [Double] = []
                    sims.reserveCapacity(anchorSpecs.count)
                    var maxSim: Double = -1.0
                    for a in anchorSpecs {
                        let av = vectorsByUid[a.itemUid]!
                        let sim = Double(Self.dot(mv, av))
                        sims.append(sim)
                        if sim > maxSim { maxSim = sim }
                    }
                    var sumW = 0.0
                    var bx = 0.0
                    var by = 0.0
                    for (j, a) in anchorSpecs.enumerated() {
                        let w = exp(beta * (sims[j] - maxSim))
                        sumW += w
                        bx += w * (a.x + a.w * 0.5)
                        by += w * (a.y + a.h * 0.5)
                    }
                    if sumW > 1e-9 {
                        bx /= sumW
                        by /= sumW
                    } else {
                        bx = centroidX
                        by = centroidY
                    }
                    // Gentle deterministic radial spread inversely proportional to max anchor similarity
                    let novelty = max(0.05, min(1.0, 1.0 - max(0.0, maxSim)))
                    let goldenAngle = Double(rank) * 2.399963229728653
                    let jitterR = (0.14 + 0.34 * novelty) * min(380.0, span * 0.38)
                    bx += cos(goldenAngle) * jitterR
                    by += sin(goldenAngle) * jitterR
                    targetCenterByIndex[m.index] = (bx, by)
                }
            } else if let singleAnchor = anchorSpecs.first, let av = vectorsByUid[singleAnchor.itemUid] {
                // Single-Anchor Concentric Visual Orbit: closer = more similar, anchor pinned at origin.
                let ax = singleAnchor.x + singleAnchor.w * 0.5
                let ay = singleAnchor.y + singleAnchor.h * 0.5
                let scored: [(spec: NodeSpec, sim: Double)] = movableSpecs.map { m in
                    let sim = Double(Self.dot(vectorsByUid[m.itemUid]!, av))
                    return (m, sim)
                }.sorted { $0.sim > $1.sim }

                let baseRadius = max(singleAnchor.w, singleAnchor.h) * 0.95 + 110.0
                for (i, entry) in scored.enumerated() {
                    let ring = floor(sqrt(Double(i + 1) * 1.45))
                    let r = baseRadius + ring * 235.0
                    let theta = Double(i) * 2.399963229728653
                    targetCenterByIndex[entry.spec.index] = (ax + cos(theta) * r, ay + sin(theta) * r)
                }
            } else {
                // Zero-Anchor 2D Power-Iteration PCA Layout
                let allWithVec = specs.filter { vectorsByUid[$0.itemUid] != nil }
                let coords = Self.project2DPCA(vecs: allWithVec.map { vectorsByUid[$0.itemUid]! })
                let scale = max(720.0, sqrt(Double(allWithVec.count)) * 250.0)
                let originX = 480.0
                let originY = 360.0
                for (i, s) in allWithVec.enumerated() where !s.isAnchor {
                    targetCenterByIndex[s.index] = (originX + coords[i].0 * scale, originY + coords[i].1 * scale)
                }
            }

            // 2. Deterministic non-overlapping relaxation (strictly keeping anchor nodes fixed!).
            var updated = originalItems
            var activeIndices: [Int] = []
            activeIndices.reserveCapacity(specs.count)
            for s in specs {
                if !s.isAnchor, let c = targetCenterByIndex[s.index] {
                    updated[s.index].x = c.x - s.w * 0.5
                    updated[s.index].y = c.y - s.h * 0.5
                    updated[s.index].rotation = 0
                }
                if targetCenterByIndex[s.index] != nil {
                    activeIndices.append(s.index)
                }
            }
            let fixedSet = Set(specs.filter(\.isAnchor).map(\.index))
            let pad: Double = 18.0
            let passes = activeIndices.count <= 400 ? 14 : 6
            for _ in 0..<passes {
                var anyOverlap = false
                for aPos in 0..<activeIndices.count {
                    let ia = activeIndices[aPos]
                    let aFixed = fixedSet.contains(ia)
                    let ax = updated[ia].x
                    let ay = updated[ia].y
                    let aw = max(80.0, updated[ia].w) + pad
                    let ah = max(60.0, updated[ia].h) + pad
                    for bPos in (aPos + 1)..<activeIndices.count {
                        let ib = activeIndices[bPos]
                        let bFixed = fixedSet.contains(ib)
                        if aFixed && bFixed { continue }
                        let bx = updated[ib].x
                        let by = updated[ib].y
                        let bw = max(80.0, updated[ib].w) + pad
                        let bh = max(60.0, updated[ib].h) + pad

                        let dx = (bx + bw * 0.5) - (ax + aw * 0.5)
                        let dy = (by + bh * 0.5) - (ay + ah * 0.5)
                        let ox = (aw + bw) * 0.5 - abs(dx)
                        let oy = (ah + bh) * 0.5 - abs(dy)
                        guard ox > 0 && oy > 0 else { continue }
                        anyOverlap = true

                        let pushX: Double
                        let pushY: Double
                        if ox < oy {
                            pushX = (dx >= 0 ? ox : -ox) * 0.55
                            pushY = 0
                        } else {
                            pushX = 0
                            pushY = (dy >= 0 ? oy : -oy) * 0.55
                        }
                        if aFixed {
                            updated[ib].x += pushX * 2.0
                            updated[ib].y += pushY * 2.0
                        } else if bFixed {
                            updated[ia].x -= pushX * 2.0
                            updated[ia].y -= pushY * 2.0
                        } else {
                            updated[ia].x -= pushX
                            updated[ia].y -= pushY
                            updated[ib].x += pushX
                            updated[ib].y += pushY
                        }
                    }
                }
                if !anyOverlap { break }
            }

            return AtlasProjectionResult(
                updatedNodes: updated,
                projectedCount: movableSpecs.count,
                anchorCount: anchorSpecs.count,
                usedSemanticVectors: usedSemantic
            )
        }.value
        guard appState.libraryPath == libPath, appState.aiModels.activeSemanticPackId == packId else { return nil }
        return result
    }

    // MARK: - Frame One-Click Crystallization

    func visualItemIds(insideFrame frame: MoodboardNode, in board: MoodboardDoc, appState: AppState) -> [String] {
        var ids: [String] = []
        var seen = Set<String>()
        for node in board.items where (node.kind == .image || node.kind == .pageExcerpt) && !node.itemId.isEmpty {
            guard MoodboardLayout.includes(frame, node) else { continue }
            guard !appState.isItemHiddenInLockedVault(itemId: node.itemId) else { continue }
            if seen.insert(node.itemId).inserted {
                ids.append(node.itemId)
            }
        }
        return ids
    }

    @discardableResult
    func crystallizeFrame(
        _ frame: MoodboardNode,
        in board: MoodboardDoc,
        as target: AtlasCrystallizeTarget,
        appState: AppState
    ) -> Int {
        let itemIds = visualItemIds(insideFrame: frame, in: board, appState: appState)
        guard !itemIds.isEmpty else {
            appState.showToast(
                TroveL10n.t("atlas.crystallize.empty_frame", fallback: "该分组框内暂无可结晶的素材"),
                severity: .info
            )
            return 0
        }
        let rawTitle = frame.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = rawTitle.isEmpty
            ? TroveL10n.t("moodboard.s2.frame.default_title", fallback: "分组区域")
            : rawTitle

        switch target {
        case .tag:
            guard appState.guardWritableForLibraryMutation() else { return 0 }
            let cleanTag = baseName
                .replacingOccurrences(of: "#", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTag.isEmpty else { return 0 }
            appState.updateItems(
                ids: itemIds,
                spec: ["addTags": [cleanTag]],
                successToast: TroveL10n.f(
                    "atlas.crystallize.tag_done",
                    fallback: "已为框内 %d 项素材打上标签 #%@",
                    itemIds.count,
                    cleanTag
                )
            )
            return itemIds.count

        case .virtualCollection:
            guard appState.guardWritableForLibraryMutation(), appState.libHandle != nil else { return 0 }
            let collectionTag = "atlas:\(baseName.replacingOccurrences(of: "#", with: ""))"
            let pathSnap = appState.libraryPath
            let conds: [[String: Any]] = [[
                "match": "AND",
                "rules": [[
                    "property": "tags",
                    "method": "union",
                    "value": [collectionTag],
                ]],
            ]]
            let params: [String: Any] = ["name": baseName, "conditions": conds]
            appState.performSerializedWrite(
                operation: { handle, jdir in
                    _ = handle.updateItems(ids: itemIds, spec: ["addTags": [collectionTag]], journalDir: jdir)
                    return handle.runAction(name: "smartfolder.create", params: params, dryRun: false, journalDir: jdir)
                },
                onComplete: { st, handle, ok, res, sum in
                    if ok {
                        if let sum {
                            st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                        } else {
                            st.refreshSummary()
                        }
                        st.showToast(
                            TroveL10n.f(
                                "atlas.crystallize.collection_done",
                                fallback: "已将 %d 项素材结晶为虚拟合集「%@」",
                                itemIds.count,
                                baseName
                            ),
                            severity: .success
                        )
                    } else {
                        st.showToast(
                            (res?["message"] as? String)
                                ?? TroveL10n.t("atlas.crystallize.collection_failed", fallback: "创建虚拟合集失败"),
                            severity: .warning
                        )
                    }
                }
            )
            return itemIds.count

        case .visualRecipe:
            appState.visualRecipe.clear()
            var added = 0
            for iid in itemIds.prefix(8) {
                guard let idx = appState.itemIndex(forItemId: iid),
                      appState.isAIIndexingAllowed(itemIdx: idx),
                      let brief = appState.libHandle?.itemBrief(itemIdx: idx)
                else { continue }
                let thumb = AICoreMLSupport.preferredLocalAssetPath(
                    primary: appState.libHandle?.thumbPath(itemIdx: idx),
                    fallback: appState.libHandle?.originalPath(itemIdx: idx),
                    skipDataless: true
                )
                appState.visualRecipe.upsertEntry(
                    itemId: iid,
                    itemIdx: idx,
                    displayName: brief.name.isEmpty ? iid : brief.name,
                    thumbPath: thumb,
                    weight: 1.0
                )
                added += 1
            }
            guard added > 0 else {
                appState.showToast(
                    TroveL10n.t("visual_recipe.toast.privacy_blocked", fallback: "框内素材受隐私边界限制，未加入视觉配方"),
                    severity: .warning
                )
                return 0
            }
            appState.showToast(
                TroveL10n.f("atlas.crystallize.recipe_done", fallback: "已将分组「%@」中 %d 项结晶为视觉配方并开始反查", baseName, added),
                severity: .success
            )
            appState.runVisualRecipeSearch()
            return added
        }
    }

    // MARK: - Math Helpers (Pure Swift, Zero External Dependencies)

    private nonisolated static func dot(_ a: [Float], _ b: [Float]) -> Float {
        let n = min(a.count, b.count)
        var s: Float = 0
        for i in 0..<n { s += a[i] * b[i] }
        return s
    }

    private nonisolated static func l2Normalized(_ v: [Float]) -> [Float] {
        var normSq: Float = 0
        for x in v { normSq += x * x }
        let inv = normSq > 1e-12 ? (1.0 / sqrtf(normSq)) : 1.0
        return v.map { $0 * inv }
    }

    private nonisolated static func srgbToOKLab(r: Double, g: Double, b: Double) -> (Double, Double, Double) {
        func lin(_ c: Double) -> Double {
            c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
        }
        let lr = lin(max(0, min(1, r)))
        let lg = lin(max(0, min(1, g)))
        let lb = lin(max(0, min(1, b)))
        let l = cbrt(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
        let m = cbrt(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
        let s = cbrt(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)
        let okL = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        let okA = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        let okB = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        return (okL, okA, okB)
    }

    /// Lightweight deterministic 2D PCA via centered power iteration (handles up to 2k × 768 in ~25 ms).
    private nonisolated static func project2DPCA(vecs: [[Float]]) -> [(Double, Double)] {
        guard let first = vecs.first, !first.isEmpty else { return [] }
        let n = vecs.count
        let d = first.count
        var mean = [Double](repeating: 0, count: d)
        for v in vecs {
            for j in 0..<d { mean[j] += Double(v[j]) }
        }
        let invN = 1.0 / Double(max(1, n))
        for j in 0..<d { mean[j] *= invN }

        func powerAxis(orthogonalTo prev: [Double]?) -> [Double] {
            var w = [Double](repeating: 0, count: d)
            for j in 0..<d {
                w[j] = sin(Double(j + 1) * (prev == nil ? 1.6180339 : 2.7182818))
            }
            for _ in 0..<10 {
                var next = [Double](repeating: 0, count: d)
                for v in vecs {
                    var proj = 0.0
                    for j in 0..<d { proj += (Double(v[j]) - mean[j]) * w[j] }
                    for j in 0..<d { next[j] += (Double(v[j]) - mean[j]) * proj }
                }
                if let p = prev {
                    var dDot = 0.0
                    for j in 0..<d { dDot += next[j] * p[j] }
                    for j in 0..<d { next[j] -= dDot * p[j] }
                }
                var norm = 0.0
                for j in 0..<d { norm += next[j] * next[j] }
                norm = sqrt(max(1e-12, norm))
                for j in 0..<d { w[j] = next[j] / norm }
            }
            return w
        }

        let pc1 = powerAxis(orthogonalTo: nil)
        let pc2 = powerAxis(orthogonalTo: pc1)

        var xs = [Double](repeating: 0, count: n)
        var ys = [Double](repeating: 0, count: n)
        var maxAbsX = 1e-6
        var maxAbsY = 1e-6
        for i in 0..<n {
            var px = 0.0
            var py = 0.0
            let v = vecs[i]
            for j in 0..<d {
                let c = Double(v[j]) - mean[j]
                px += c * pc1[j]
                py += c * pc2[j]
            }
            xs[i] = px
            ys[i] = py
            maxAbsX = max(maxAbsX, abs(px))
            maxAbsY = max(maxAbsY, abs(py))
        }
        return (0..<n).map { (xs[$0] / maxAbsX, ys[$0] / maxAbsY) }
    }
}
