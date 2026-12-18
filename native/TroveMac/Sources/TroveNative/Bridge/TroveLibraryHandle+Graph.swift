import Foundation

// MARK: - v1.0 Schema v4 Graph, Trails, Refs, Preservation & RFC 8493 BagIt Codable Models

struct MoodboardEdgeRecord: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var boardId: String
    var fromNodeId: String
    var toNodeId: String
    var relationKind: String = "related"
    var label: String = ""
    var colorHex: String = "#38BDF8"
    var syncAssetLink: Bool = true
    var updatedAtMs: Int64 = 0
}

struct MoodboardEdgeLegacyConnectorInput: Codable, Equatable, Sendable {
    var id: String
    var fromNodeId: String
    var toNodeId: String
    var label: String = ""
    var colorHex: String = "#38BDF8"
    var relationKind: String = "related"
    var syncAssetLink: Bool = true
}

struct MoodboardEdgeMigrateResult: Codable, Equatable, Sendable {
    let imported: Int
    let skipped: Int
    let syncedAssetLinks: Int
    let alreadyMigrated: Bool
}

struct AssetRefRecord: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var assetId: String
    var refKind: String
    var targetUri: String
    var title: String = ""
    var anchorJson: String? = nil
    var note: String = ""
    var verifiedAtMs: Int64 = 0
    var updatedAtMs: Int64 = 0
}

struct AssetMoodboardAppearance: Codable, Equatable, Sendable {
    let boardId: String
    let boardName: String
    let nodeId: String
    let kind: String
    let note: String
    let edgeCount: Int
    let updatedAtMs: Int64
}

struct AssetTrailAppearance: Codable, Equatable, Sendable {
    let trailId: String
    let trailName: String
    let stepId: String
    let parentStepId: String?
    let anchorUri: String
    let note: String
    let sortOrder: Int64
    let createdAtMs: Int64
}

struct AssetLinkAppearance: Codable, Equatable, Sendable {
    let srcAssetId: String
    let dstAssetId: String
    let peerAssetId: String
    let direction: String
    let linkKind: String
    let metaJson: String?
    let createdAtMs: Int64
}

struct AssetAppearancesRecord: Codable, Equatable, Sendable {
    let assetId: String
    let moodboards: [AssetMoodboardAppearance]
    let visualTrails: [AssetTrailAppearance]
    let assetRefs: [AssetRefRecord]
    let assetLinks: [AssetLinkAppearance]
    let filtered: Bool
}

struct VisualTrailWireRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String
    let createdAtMs: Int64
    let updatedAtMs: Int64
}

struct VisualTrailSummaryRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String
    let createdAtMs: Int64
    let updatedAtMs: Int64
    let stepCount: Int
    let branchCount: Int
}

struct TrailStepRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let trailId: String
    let parentStepId: String?
    let assetId: String?
    let refId: String?
    let anchorUri: String
    let note: String
    let sortOrder: Int64
    let createdAtMs: Int64
}

struct TrailStepTreeNodeRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let trailId: String
    let parentStepId: String?
    let assetId: String?
    let refId: String?
    let anchorUri: String
    let note: String
    let sortOrder: Int64
    let createdAtMs: Int64
    let children: [TrailStepTreeNodeRecord]
}

struct VisualTrailDetailRecord: Codable, Equatable, Sendable {
    let trail: VisualTrailWireRecord
    let steps: [TrailStepRecord]
    let tree: [TrailStepTreeNodeRecord]
}

enum FormatObsolescenceRiskTier: String, Codable, Equatable, Sendable {
    case low
    case moderate
    case high
    case legacy
}

struct FormatObsolescenceDetail: Codable, Equatable, Sendable {
    let risk: FormatObsolescenceRiskTier
    let riskLabelZh: String
    let riskLabelEn: String
    let recommendedTarget: String?
    let reason: String
}

struct AssetPreservationRecord: Codable, Equatable, Sendable {
    let assetId: String
    let memberId: String
    let preservationTier: Int64
    let lastScrubAtMs: Int64
    let lastScrubStatus: String
    let parityRelPath: String?
    let parityRedundancy: Int64
    let c2paTrustStatus: String
    let c2paVerifiedAtMs: Int64
}

struct AssetPreservationDetailRecord: Codable, Equatable, Sendable {
    let assetId: String
    let entries: [AssetPreservationRecord]
    let ext: String
    let hasSha256: Bool
    let contentSha256Hex: String?
    let formatObsolescence: FormatObsolescenceDetail
    let c2paTrustStatus: String
    let lastScrubStatus: String
    let lastScrubAtMs: Int64
}

struct PreservationTierStatsRecord: Codable, Equatable, Sendable {
    let assetCount: Int
    let totalBytes: UInt64
}

struct PreservationFormatRiskRecord: Codable, Equatable, Sendable {
    let ext: String
    let risk: FormatObsolescenceRiskTier
    let riskLabelZh: String
    let riskLabelEn: String
    let assetCount: Int
    let totalBytes: UInt64
    let recommendedTarget: String?
    let reason: String
}

struct PreservationSummaryRecord: Codable, Equatable, Sendable {
    let totalAssets: Int
    let totalPreservationRows: Int
    let hashedAssets: Int
    let unhashedAssets: Int
    let scrubbedAssets: Int
    let okCount: Int
    let corruptedCount: Int
    let repairedCount: Int
    let evictedCount: Int
    let pendingCount: Int
    let coverageRatio: Double
    let lastScrubAtMs: Int64
    let corruptedAssetIds: [String]
    let c2paVerified: Int
    let c2paValidUntrustedRoot: Int
    let c2paTampered: Int
    let c2paUnverified: Int
    let c2paNone: Int
    let c2paTotalPresent: Int
    let formatLow: PreservationTierStatsRecord
    let formatModerate: PreservationTierStatsRecord
    let formatHigh: PreservationTierStatsRecord
    let formatLegacy: PreservationTierStatsRecord
    let atRiskFormats: [PreservationFormatRiskRecord]
    let archivalHealthScore: Int
}

struct PreservationScrubEntryInput: Codable, Equatable, Sendable {
    var assetId: String
    var memberId: String = ""
    var lastScrubStatus: String
    var lastScrubAtMs: Int64? = nil
    var preservationTier: Int64? = nil
    var parityRelPath: String? = nil
    var parityRedundancy: Int64? = nil
    var c2paTrustStatus: String? = nil
    var c2paVerifiedAtMs: Int64? = nil
}

struct PreservationScrubReportRecord: Codable, Equatable, Sendable {
    let recorded: Int
    let okCount: Int
    let corruptedCount: Int
    let repairedCount: Int
    let evictedCount: Int
    let entries: [AssetPreservationRecord]
    let touchedAssetIds: [String]
}

enum BagItFileMode: String, Codable, Equatable, Sendable {
    case hardlink
    case clonefile
    case copy
}

struct BagItExportRequest: Codable, Equatable, Sendable {
    var outDir: String
    var fileMode: BagItFileMode = .hardlink
    var includeVault: Bool = false
    var includeDeleted: Bool = false
    var includeRevisions: Bool = true
    var sourceOrganization: String? = nil
    var dryRun: Bool = false
}

struct BagItExportReportRecord: Codable, Equatable, Sendable {
    let ok: Bool
    let dryRun: Bool
    let srcPath: String
    let dstPath: String
    let libraryId: String
    let libraryName: String
    let sourceKind: String
    let vaultExcluded: Bool
    let vaultSkippedAssets: Int
    let exportedAssets: Int
    let exportedRevisions: Int
    let exportedMembers: Int
    let exportedMoodboards: Int
    let exportedMoodboardEdges: Int
    let exportedRefs: Int
    let exportedTrails: Int
    let missingFiles: Int
    let payloadOctets: UInt64
    let payloadStreams: Int
    let payloadOxum: String
    let merkleRoot: String
    let baggingDate: String
    let elapsedMs: UInt64
}

// MARK: - v1.0 Schema v4 Graph, Preservation & BagIt Typed FFI Wrappers (Zero-Slot)

extension TroveLibraryHandle {
    // --- Moodboard Edges ---

    func getMoodboardEdges(boardId: String) -> [MoodboardEdgeRecord]? {
        guard !boardId.isEmpty else { return [] }
        struct Resp: Decodable { let edges: [MoodboardEdgeRecord] }
        return workflowGetCodable(section: "moodboard_edges:\(boardId)", as: Resp.self)?.edges
    }

    @discardableResult
    func upsertMoodboardEdge(_ edge: MoodboardEdgeRecord) -> (edge: MoodboardEdgeRecord, syncedAssetLink: Bool)? {
        guard !edge.boardId.isEmpty, !edge.fromNodeId.isEmpty, !edge.toNodeId.isEmpty else { return nil }
        var payload: [String: Any] = [
            "boardId": edge.boardId,
            "fromNodeId": edge.fromNodeId,
            "toNodeId": edge.toNodeId,
            "relationKind": edge.relationKind,
            "edgeLabel": edge.label,
            "colorHex": edge.colorHex,
            "syncAssetLink": edge.syncAssetLink,
        ]
        if !edge.id.isEmpty { payload["id"] = edge.id }
        if edge.updatedAtMs > 0 { payload["updatedAtMs"] = edge.updatedAtMs }
        struct Resp: Decodable {
            let edge: MoodboardEdgeRecord
            let syncedAssetLink: Bool
        }
        guard let resp = workflowMutateCodable(op: "moodboard_edge.upsert", payload: payload, as: Resp.self) else {
            return nil
        }
        return (resp.edge, resp.syncedAssetLink)
    }

    @discardableResult
    func deleteMoodboardEdge(id: String) -> Bool {
        guard !id.isEmpty else { return false }
        guard let res = workflowMutate(op: "moodboard_edge.delete", payload: ["id": id]),
              FFIJSON.isSuccess(res)
        else { return false }
        let d = FFIJSON.unwrapData(res)
        return FFIJSON.bool(d, "deleted") ?? true
    }

    func migrateLegacyMoodboardConnectors(
        byBoard: [String: [MoodboardEdgeLegacyConnectorInput]],
        skipExisting: Bool = true,
        markMigrated: Bool = true,
        syncAssetLink: Bool = true
    ) -> MoodboardEdgeMigrateResult? {
        var boardsDict: [String: [[String: Any]]] = [:]
        for (bid, list) in byBoard {
            boardsDict[bid] = list.map { c in
                [
                    "id": c.id,
                    "fromNodeId": c.fromNodeId,
                    "toNodeId": c.toNodeId,
                    "label": c.label,
                    "colorHex": c.colorHex,
                    "relationKind": c.relationKind,
                    "syncAssetLink": c.syncAssetLink,
                ]
            }
        }
        let payload: [String: Any] = [
            "byBoard": boardsDict,
            "skipExisting": skipExisting,
            "markMigrated": markMigrated,
            "syncAssetLink": syncAssetLink,
        ]
        return workflowMutateCodable(
            op: "moodboard_edge.migrate_legacy_connectors",
            payload: payload,
            as: MoodboardEdgeMigrateResult.self
        )
    }

    func migrateLegacyMoodboardConnectorsRawJSON(
        _ rawJson: String,
        libraryKey: String? = nil,
        skipExisting: Bool = true,
        markMigrated: Bool = true
    ) -> MoodboardEdgeMigrateResult? {
        var payload: [String: Any] = [
            "rawJson": rawJson,
            "skipExisting": skipExisting,
            "markMigrated": markMigrated,
        ]
        if let libraryKey, !libraryKey.isEmpty {
            payload["libraryKey"] = libraryKey
        }
        return workflowMutateCodable(
            op: "moodboard_edge.migrate_legacy_connectors",
            payload: payload,
            as: MoodboardEdgeMigrateResult.self
        )
    }

    // --- Asset Refs & Appearances ---

    func getAssetRefs(assetId: String) -> [AssetRefRecord]? {
        guard !assetId.isEmpty else { return [] }
        struct Resp: Decodable { let refs: [AssetRefRecord] }
        return workflowGetCodable(section: "asset_refs:\(assetId)", as: Resp.self)?.refs
    }

    func getAssetRefsByUri(_ targetUri: String) -> [AssetRefRecord]? {
        guard !targetUri.isEmpty else { return [] }
        struct Resp: Decodable { let refs: [AssetRefRecord] }
        return workflowGetCodable(section: "asset_refs_by_uri:\(targetUri)", as: Resp.self)?.refs
    }

    @discardableResult
    func upsertAssetRef(_ ref: AssetRefRecord) -> AssetRefRecord? {
        guard !ref.assetId.isEmpty, !ref.refKind.isEmpty else { return nil }
        var payload: [String: Any] = [
            "assetId": ref.assetId,
            "refKind": ref.refKind,
            "targetUri": ref.targetUri,
            "title": ref.title,
            "note": ref.note,
            "verifiedAtMs": ref.verifiedAtMs,
        ]
        if !ref.id.isEmpty { payload["id"] = ref.id }
        if let anchorJson = ref.anchorJson { payload["anchorJson"] = anchorJson }
        if ref.updatedAtMs > 0 { payload["updatedAtMs"] = ref.updatedAtMs }
        struct Resp: Decodable { let ref: AssetRefRecord }
        return workflowMutateCodable(op: "asset_ref.upsert", payload: payload, as: Resp.self)?.ref
    }

    @discardableResult
    func deleteAssetRef(id: String) -> Bool {
        guard !id.isEmpty else { return false }
        guard let res = workflowMutate(op: "asset_ref.delete", payload: ["id": id]),
              FFIJSON.isSuccess(res)
        else { return false }
        let d = FFIJSON.unwrapData(res)
        return FFIJSON.bool(d, "deleted") ?? true
    }

    func getAssetAppearances(assetId: String) -> AssetAppearancesRecord? {
        guard !assetId.isEmpty else { return nil }
        return workflowGetCodable(section: "asset_appearances:\(assetId)", as: AssetAppearancesRecord.self)
    }

    // --- Branchable Visual Trails & Steps ---

    func listVisualTrails() -> [VisualTrailSummaryRecord]? {
        struct Resp: Decodable { let trails: [VisualTrailSummaryRecord] }
        return workflowGetCodable(section: "trails", as: Resp.self)?.trails
    }

    func getVisualTrail(id: String) -> VisualTrailDetailRecord? {
        guard !id.isEmpty else { return nil }
        return workflowGetCodable(section: "trail:\(id)", as: VisualTrailDetailRecord.self)
    }

    func createVisualTrail(
        id: String? = nil,
        name: String,
        description: String = ""
    ) -> VisualTrailWireRecord? {
        var payload: [String: Any] = ["name": name, "description": description]
        if let id, !id.isEmpty { payload["id"] = id }
        struct Resp: Decodable { let trail: VisualTrailWireRecord }
        return workflowMutateCodable(op: "trail.create", payload: payload, as: Resp.self)?.trail
    }

    func updateVisualTrail(
        id: String,
        name: String? = nil,
        description: String? = nil
    ) -> VisualTrailWireRecord? {
        guard !id.isEmpty else { return nil }
        var payload: [String: Any] = ["id": id]
        if let name { payload["name"] = name }
        if let description { payload["description"] = description }
        struct Resp: Decodable { let trail: VisualTrailWireRecord }
        return workflowMutateCodable(op: "trail.update", payload: payload, as: Resp.self)?.trail
    }

    @discardableResult
    func deleteVisualTrail(id: String) -> Bool {
        guard !id.isEmpty else { return false }
        guard let res = workflowMutate(op: "trail.delete", payload: ["id": id]),
              FFIJSON.isSuccess(res)
        else { return false }
        let d = FFIJSON.unwrapData(res)
        return FFIJSON.bool(d, "deleted") ?? true
    }

    func addTrailStep(
        id: String? = nil,
        trailId: String,
        parentStepId: String? = nil,
        assetId: String? = nil,
        refId: String? = nil,
        anchorUri: String = "",
        note: String = "",
        sortOrder: Int64? = nil
    ) -> TrailStepRecord? {
        guard !trailId.isEmpty else { return nil }
        var payload: [String: Any] = [
            "trailId": trailId,
            "anchorUri": anchorUri,
            "note": note,
        ]
        if let id, !id.isEmpty { payload["id"] = id }
        if let parentStepId, !parentStepId.isEmpty { payload["parentStepId"] = parentStepId }
        if let assetId, !assetId.isEmpty { payload["assetId"] = assetId }
        if let refId, !refId.isEmpty { payload["refId"] = refId }
        if let sortOrder { payload["sortOrder"] = sortOrder }
        struct Resp: Decodable { let step: TrailStepRecord }
        return workflowMutateCodable(op: "trail_step.add", payload: payload, as: Resp.self)?.step
    }

    func updateTrailStep(
        id: String,
        parentStepId: String? = nil,
        clearParentStep: Bool = false,
        assetId: String? = nil,
        clearAssetId: Bool = false,
        refId: String? = nil,
        clearRefId: Bool = false,
        anchorUri: String? = nil,
        note: String? = nil,
        sortOrder: Int64? = nil
    ) -> TrailStepRecord? {
        guard !id.isEmpty else { return nil }
        var payload: [String: Any] = ["id": id]
        if clearParentStep {
            payload["parentStepId"] = NSNull()
        } else if let parentStepId {
            payload["parentStepId"] = parentStepId
        }
        if clearAssetId {
            payload["assetId"] = NSNull()
        } else if let assetId {
            payload["assetId"] = assetId
        }
        if clearRefId {
            payload["refId"] = NSNull()
        } else if let refId {
            payload["refId"] = refId
        }
        if let anchorUri { payload["anchorUri"] = anchorUri }
        if let note { payload["note"] = note }
        if let sortOrder { payload["sortOrder"] = sortOrder }
        struct Resp: Decodable { let step: TrailStepRecord }
        return workflowMutateCodable(op: "trail_step.update", payload: payload, as: Resp.self)?.step
    }

    @discardableResult
    func deleteTrailStep(id: String) -> Bool {
        guard !id.isEmpty else { return false }
        guard let res = workflowMutate(op: "trail_step.delete", payload: ["id": id]),
              FFIJSON.isSuccess(res)
        else { return false }
        let d = FFIJSON.unwrapData(res)
        return FFIJSON.bool(d, "deleted") ?? true
    }

    // --- Asset Preservation & Format Obsolescence Radar ---

    func recordPreservationScrub(
        _ entries: [PreservationScrubEntryInput]
    ) -> PreservationScrubReportRecord? {
        guard !entries.isEmpty else {
            return PreservationScrubReportRecord(
                recorded: 0, okCount: 0, corruptedCount: 0, repairedCount: 0,
                evictedCount: 0, entries: [], touchedAssetIds: []
            )
        }
        let encodedEntries: [[String: Any]] = entries.map { e in
            var dict: [String: Any] = [
                "assetId": e.assetId,
                "memberId": e.memberId,
                "lastScrubStatus": e.lastScrubStatus,
            ]
            if let ts = e.lastScrubAtMs { dict["lastScrubAtMs"] = ts }
            if let tier = e.preservationTier { dict["preservationTier"] = tier }
            if let parity = e.parityRelPath { dict["parityRelPath"] = parity }
            if let red = e.parityRedundancy { dict["parityRedundancy"] = red }
            if let c2pa = e.c2paTrustStatus { dict["c2paTrustStatus"] = c2pa }
            if let c2paTs = e.c2paVerifiedAtMs { dict["c2paVerifiedAtMs"] = c2paTs }
            return dict
        }
        return workflowMutateCodable(
            op: "preservation.record_scrub",
            payload: ["entries": encodedEntries],
            as: PreservationScrubReportRecord.self
        )
    }

    func runPreservationScrub(
        sampleLimit: Int? = nil,
        maxBytes: UInt64? = nil,
        afterAssetId: String? = nil
    ) -> PreservationScrubReportRecord? {
        var payload: [String: Any] = ["runBitRotCheck": true]
        if let sampleLimit, sampleLimit > 0 { payload["sampleLimit"] = sampleLimit }
        if let maxBytes, maxBytes > 0 { payload["maxBytes"] = maxBytes }
        if let afterAssetId, !afterAssetId.isEmpty { payload["afterAssetId"] = afterAssetId }
        return workflowMutateCodable(
            op: "preservation.record_scrub",
            payload: payload,
            as: PreservationScrubReportRecord.self
        )
    }

    func getPreservationSummary() -> PreservationSummaryRecord? {
        workflowGetCodable(section: "preservation_summary", as: PreservationSummaryRecord.self)
    }

    func getAssetPreservation(assetId: String) -> AssetPreservationDetailRecord? {
        guard !assetId.isEmpty else { return nil }
        return workflowGetCodable(section: "preservation:\(assetId)", as: AssetPreservationDetailRecord.self)
    }

    // --- RFC 8493 BagIt Archival Escape Hatch ---

    func exportBagIt(_ request: BagItExportRequest) -> BagItExportReportRecord? {
        guard !request.outDir.isEmpty else { return nil }
        var payload: [String: Any] = [
            "outDir": request.outDir,
            "fileMode": request.fileMode.rawValue,
            "includeVault": request.includeVault,
            "includeDeleted": request.includeDeleted,
            "includeRevisions": request.includeRevisions,
            "dryRun": request.dryRun,
        ]
        if let org = request.sourceOrganization, !org.isEmpty {
            payload["sourceOrganization"] = org
        }
        return workflowMutateCodable(
            op: "export.bagit",
            payload: payload,
            as: BagItExportReportRecord.self
        )
    }
}
