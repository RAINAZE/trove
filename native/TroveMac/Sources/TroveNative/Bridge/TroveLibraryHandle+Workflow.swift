import Foundation

// MARK: - v0.9.5 Strongly-Typed Workflow DTOs

struct AssetQualityUpsertInput: Equatable, Hashable, Sendable {
    let assetId: String
    let aestheticScore: Float?
    let isUtility: Bool?
    let blurScore: Float?
    let eyesClosed: Bool?
    let sharpScore: Float?

    init(
        assetId: String,
        aestheticScore: Float? = nil,
        isUtility: Bool? = nil,
        blurScore: Float? = nil,
        eyesClosed: Bool? = nil,
        sharpScore: Float? = nil
    ) {
        self.assetId = assetId
        self.aestheticScore = aestheticScore
        self.isUtility = isUtility
        self.blurScore = blurScore
        self.eyesClosed = eyesClosed
        self.sharpScore = sharpScore
    }

    func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = ["assetId": assetId]
        if let aestheticScore, aestheticScore.isFinite { obj["aestheticScore"] = Double(aestheticScore) }
        if let isUtility { obj["isUtility"] = isUtility }
        if let blurScore, blurScore.isFinite { obj["blurScore"] = Double(blurScore) }
        if let eyesClosed { obj["eyesClosed"] = eyesClosed }
        if let sharpScore, sharpScore.isFinite { obj["sharpScore"] = Double(sharpScore) }
        return obj
    }
}

struct AssetAIEnrichmentUpsertInput: Equatable, Hashable, Sendable {
    let assetId: String
    let caption: String?
    let style: String?
    let lighting: String?
    let mood: String?
    let shadowTags: [String]?
    let modelId: String?

    init(
        assetId: String,
        caption: String? = nil,
        style: String? = nil,
        lighting: String? = nil,
        mood: String? = nil,
        shadowTags: [String]? = nil,
        modelId: String? = nil
    ) {
        self.assetId = assetId
        self.caption = caption
        self.style = style
        self.lighting = lighting
        self.mood = mood
        self.shadowTags = shadowTags
        self.modelId = modelId
    }

    func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = ["assetId": assetId]
        if let caption { obj["caption"] = caption }
        if let style { obj["style"] = style }
        if let lighting { obj["lighting"] = lighting }
        if let mood { obj["mood"] = mood }
        if let shadowTags { obj["shadowTags"] = shadowTags }
        if let modelId, !modelId.isEmpty { obj["modelId"] = modelId }
        return obj
    }
}

enum AssetTextSourceKind: String, CaseIterable, Codable, Hashable, Sendable {
    case transcript = "transcript"
    case subtitle = "subtitle"
    case docPage = "doc_page"
    case body = "body"
    case code = "code"
    case webText = "web_text"
}

struct AssetTextChunkInput: Equatable, Hashable, Sendable {
    let chunkIndex: Int64
    let tsStartSec: Double?
    let tsEndSec: Double?
    let text: String

    init(
        chunkIndex: Int64,
        tsStartSec: Double? = nil,
        tsEndSec: Double? = nil,
        text: String
    ) {
        self.chunkIndex = chunkIndex
        self.tsStartSec = tsStartSec
        self.tsEndSec = tsEndSec
        self.text = text
    }

    func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = [
            "chunkIndex": chunkIndex,
            "text": text,
        ]
        if let tsStartSec, tsStartSec.isFinite { obj["tsStartSec"] = tsStartSec }
        if let tsEndSec, tsEndSec.isFinite { obj["tsEndSec"] = tsEndSec }
        return obj
    }
}

struct AIGCLinksReconcileResult: Equatable, Sendable {
    let created: Int
    let skipped: Int
}

struct StoredVideoKeyframe: Equatable, Hashable, Sendable {
    let frameIdx: Int
    let tsSec: Double
    let thumbRelPath: String?
    let extraJson: String?
}

struct AssetC2PAInfo: Equatable, Hashable, Sendable {
    let assetId: String
    let hasC2PA: Bool
    let issuer: String?
    let digitalSourceType: C2PADigitalSourceType?
    let claimGenerator: String?
    let actions: [String]
    let signedAt: String?
    let verifiedChain: Bool
    let trustStatus: String
    let hardBinding: String?

    init(
        assetId: String,
        hasC2PA: Bool,
        issuer: String?,
        digitalSourceType: C2PADigitalSourceType?,
        claimGenerator: String?,
        actions: [String],
        signedAt: String?,
        verifiedChain: Bool,
        trustStatus: String? = nil,
        hardBinding: String? = nil
    ) {
        self.assetId = assetId
        self.hasC2PA = hasC2PA
        self.issuer = issuer
        self.digitalSourceType = digitalSourceType
        self.claimGenerator = claimGenerator
        self.actions = actions
        self.signedAt = signedAt
        let resolvedTrust: String
        if let ts = trustStatus, !ts.isEmpty {
            resolvedTrust = ts
        } else if !hasC2PA {
            resolvedTrust = "none"
        } else if verifiedChain {
            resolvedTrust = "verified"
        } else {
            resolvedTrust = "unverified"
        }
        self.trustStatus = resolvedTrust
        self.verifiedChain = verifiedChain && resolvedTrust == "verified"
        self.hardBinding = hardBinding
    }
}

enum AssetRevisionSource: String, CaseIterable, Codable, Hashable, Sendable {
    case manual = "manual"
    case externalEdit = "external_edit"
    case preRestore = "pre_restore"

    init(wireString: String) {
        switch wireString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "external_edit", "externaledit", "external_edit_pre", "externaleditpre", "pre_edit", "preedit":
            self = .externalEdit
        case "pre_restore", "prerestore":
            self = .preRestore
        default:
            self = .manual
        }
    }
}

struct AssetRevisionRecord: Identifiable, Equatable, Hashable, Sendable {
    let memberId: String
    let revNum: Int64
    let label: String
    let relPath: String
    let sizeBytes: Int64
    let sha256Hex: String?
    let createdAtMs: Int64
    let source: AssetRevisionSource

    var id: String { memberId }
}

struct AssetRevisionCreateResult: Equatable, Sendable {
    let memberId: String
    let revNum: Int64
    let relPath: String
    let sizeBytes: Int64
    let sha256Hex: String?
}

struct AssetRevisionRestoreResult: Equatable, Sendable {
    let restoredMemberId: String
    let backupMemberId: String?
}

struct AssetRevisionDeleteResult: Equatable, Sendable {
    let deletedMemberId: String
}

struct WorkspaceScenePreset: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: String
    var name: String
    var icon: String
    var lens: String
    var layoutMode: String
    var sort: String
    var groupBy: String
    var showSidebar: Bool
    var showInspector: Bool
    var cardMetaMode: String
    var builtIn: Bool
    var updatedAtMs: Int64

    init(
        id: String,
        name: String,
        icon: String = "square.grid.2x2",
        lens: String = "all",
        layoutMode: String = "masonry",
        sort: String = "btime_desc",
        groupBy: String = "none",
        showSidebar: Bool = true,
        showInspector: Bool = true,
        cardMetaMode: String = "standard",
        builtIn: Bool = false,
        updatedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.lens = lens
        self.layoutMode = layoutMode
        self.sort = sort
        self.groupBy = groupBy
        self.showSidebar = showSidebar
        self.showInspector = showInspector
        self.cardMetaMode = cardMetaMode
        self.builtIn = builtIn
        self.updatedAtMs = updatedAtMs
    }

    init?(dict: [String: Any], fallbackId: String? = nil) {
        guard let pid = FFIJSON.nonEmptyStr(dict, "id") ?? fallbackId, !pid.isEmpty else {
            return nil
        }
        self.id = pid
        self.name = FFIJSON.nonEmptyStr(dict, "name") ?? pid
        self.icon = FFIJSON.nonEmptyStr(dict, "icon") ?? "square.grid.2x2"
        self.lens = FFIJSON.nonEmptyStr(dict, "lens") ?? "all"
        self.layoutMode = FFIJSON.nonEmptyStr(dict, "layoutMode", "layout_mode") ?? "masonry"
        self.sort = FFIJSON.nonEmptyStr(dict, "sort") ?? "btime_desc"
        self.groupBy = FFIJSON.nonEmptyStr(dict, "groupBy", "group_by") ?? "none"
        self.showSidebar = FFIJSON.looseBool(dict, "showSidebar", "show_sidebar") ?? true
        self.showInspector = FFIJSON.looseBool(dict, "showInspector", "show_inspector") ?? true
        self.cardMetaMode = FFIJSON.nonEmptyStr(dict, "cardMetaMode", "card_meta_mode") ?? "standard"
        self.builtIn = FFIJSON.looseBool(dict, "builtIn", "built_in") ?? false
        self.updatedAtMs = FFIJSON.int64(dict, "updatedAtMs", "updated_at_ms") ?? 0
    }

    func toJSONObject() -> [String: Any] {
        [
            "id": id,
            "name": name,
            "icon": icon,
            "lens": lens,
            "layoutMode": layoutMode,
            "sort": sort,
            "groupBy": groupBy,
            "showSidebar": showSidebar,
            "showInspector": showInspector,
            "cardMetaMode": cardMetaMode,
            "builtIn": builtIn,
            "updatedAtMs": updatedAtMs,
        ]
    }
}

extension TroveLibraryHandle {
    // MARK: - v0.9.5 Strongly-Typed Workflow Helpers (AI / C2PA / Revisions / Presets)

    private static func workflowSuccessData(_ res: [String: Any]?) -> [String: Any]? {
        guard let res, FFIJSON.isSuccess(res) else { return nil }
        let d = FFIJSON.unwrapData(res)
        if let nested = FFIJSON.dict(d, "result") {
            var merged = d
            for (k, v) in nested { merged[k] = v }
            return merged
        }
        return d
    }

    @discardableResult
    func batchUpsertAssetQuality(_ items: [AssetQualityUpsertInput]) -> Int? {
        guard !items.isEmpty else { return 0 }
        let payload: [String: Any] = ["items": items.map { $0.toJSONObject() }]
        guard let d = Self.workflowSuccessData(workflowMutate(op: "asset_quality.batch_upsert", payload: payload)) else {
            return nil
        }
        return FFIJSON.int(d, "upserted")
            ?? FFIJSON.strArray(d, "touchedAssetIds", "touched_asset_ids")?.count
            ?? items.count
    }

    @discardableResult
    func batchUpsertAIEnrichment(_ items: [AssetAIEnrichmentUpsertInput]) -> Int? {
        guard !items.isEmpty else { return 0 }
        let payload: [String: Any] = ["items": items.map { $0.toJSONObject() }]
        guard let d = Self.workflowSuccessData(workflowMutate(op: "asset_ai_enrichment.batch_upsert", payload: payload)) else {
            return nil
        }
        return FFIJSON.int(d, "upserted")
            ?? FFIJSON.strArray(d, "touchedAssetIds", "touched_asset_ids")?.count
            ?? items.count
    }

    @discardableResult
    func replaceAssetTextChunks(
        assetId: String,
        sourceKind: AssetTextSourceKind,
        lang: String? = nil,
        chunks: [AssetTextChunkInput]
    ) -> Int? {
        guard !assetId.isEmpty else { return nil }
        var payload: [String: Any] = [
            "assetId": assetId,
            "sourceKind": sourceKind.rawValue,
            "chunks": chunks.map { $0.toJSONObject() },
        ]
        if let lang, !lang.isEmpty {
            payload["lang"] = lang
        }
        guard let d = Self.workflowSuccessData(workflowMutate(op: "asset_text.replace", payload: payload)) else {
            return nil
        }
        return FFIJSON.int(d, "written") ?? chunks.count
    }

    func reconcileAIGCLinks(
        assetIds: [String]? = nil,
        dryRun: Bool = false
    ) -> AIGCLinksReconcileResult? {
        var payload: [String: Any] = ["dryRun": dryRun]
        if let assetIds, !assetIds.isEmpty {
            payload["assetIds"] = assetIds
        }
        guard let d = Self.workflowSuccessData(workflowMutate(op: "aigc_links.reconcile", payload: payload)) else {
            return nil
        }
        return AIGCLinksReconcileResult(
            created: FFIJSON.int(d, "created") ?? 0,
            skipped: FFIJSON.int(d, "skipped") ?? 0
        )
    }

    func getVideoKeyframes(assetId: String) -> [StoredVideoKeyframe]? {
        guard !assetId.isEmpty else { return [] }
        guard let d = Self.workflowSuccessData(workflowGet(section: "video_keyframes:\(assetId)")) else {
            return nil
        }
        let rawFrames = FFIJSON.dictArray(d, "frames", "keyframes") ?? []
        return rawFrames.enumerated().map { idx, row in
            let extraJson: String? = {
                if let s = FFIJSON.nonEmptyStr(row, "extra", "extraJson", "extra_json") {
                    return s
                }
                if let extraObj = row["extra"], !(extraObj is NSNull) {
                    return FFIJSON.encode(extraObj, context: "videoKeyframes.extra")
                }
                return nil
            }()
            return StoredVideoKeyframe(
                frameIdx: FFIJSON.int(row, "frameIdx", "frame_idx") ?? idx,
                tsSec: FFIJSON.double(row, "tsSec", "ts_sec") ?? 0,
                thumbRelPath: FFIJSON.nonEmptyStr(row, "thumbRelPath", "thumb_rel_path"),
                extraJson: extraJson
            )
        }
    }

    func getC2PA(assetId: String) -> AssetC2PAInfo? {
        guard !assetId.isEmpty else { return nil }
        guard let d = Self.workflowSuccessData(workflowGet(section: "c2pa:\(assetId)")) else {
            return nil
        }
        let rawSrc = FFIJSON.nonEmptyStr(d, "digitalSourceType", "digital_source_type")
        let hasC2PA = FFIJSON.looseBool(d, "hasC2pa", "has_c2pa", "hasC2PA") ?? false
        let verifiedChain = FFIJSON.looseBool(d, "verifiedChain", "verified_chain") ?? false
        let trustStatus = FFIJSON.nonEmptyStr(d, "trustStatus", "trust_status")
        let hardBinding = FFIJSON.nonEmptyStr(d, "hardBinding", "hard_binding")
        return AssetC2PAInfo(
            assetId: FFIJSON.nonEmptyStr(d, "assetId", "asset_id") ?? assetId,
            hasC2PA: hasC2PA,
            issuer: FFIJSON.nonEmptyStr(d, "issuer"),
            digitalSourceType: rawSrc.map(C2PADigitalSourceType.init(wireString:)),
            claimGenerator: FFIJSON.nonEmptyStr(d, "claimGenerator", "claim_generator"),
            actions: FFIJSON.strArray(d, "actions") ?? [],
            signedAt: FFIJSON.nonEmptyStr(d, "signedAt", "signed_at"),
            verifiedChain: verifiedChain,
            trustStatus: trustStatus,
            hardBinding: hardBinding
        )
    }

    func listRevisions(assetId: String) -> [AssetRevisionRecord]? {
        guard !assetId.isEmpty else { return [] }
        guard let d = Self.workflowSuccessData(workflowGet(section: "revisions:\(assetId)")) else {
            return nil
        }
        let rows = FFIJSON.dictArray(d, "revisions") ?? []
        return rows.compactMap { row in
            guard let memberId = FFIJSON.nonEmptyStr(row, "memberId", "member_id") else { return nil }
            let srcRaw = FFIJSON.str(row, "source") ?? "manual"
            return AssetRevisionRecord(
                memberId: memberId,
                revNum: FFIJSON.int64(row, "revNum", "rev_num") ?? 0,
                label: FFIJSON.str(row, "label") ?? "",
                relPath: FFIJSON.str(row, "relPath", "rel_path") ?? "",
                sizeBytes: FFIJSON.int64(row, "sizeBytes", "size_bytes") ?? 0,
                sha256Hex: FFIJSON.nonEmptyStr(row, "sha256Hex", "sha256_hex"),
                createdAtMs: FFIJSON.int64(row, "createdAtMs", "created_at_ms") ?? 0,
                source: AssetRevisionSource(wireString: srcRaw)
            )
        }
    }

    func createRevision(
        assetId: String,
        label: String? = nil,
        source: AssetRevisionSource = .manual
    ) -> AssetRevisionCreateResult? {
        guard !assetId.isEmpty else { return nil }
        var payload: [String: Any] = [
            "assetId": assetId,
            "source": source.rawValue,
        ]
        if let label, !label.isEmpty {
            payload["label"] = label
        }
        guard let d = Self.workflowSuccessData(workflowMutate(op: "revision.create", payload: payload)),
              let memberId = FFIJSON.nonEmptyStr(d, "memberId", "member_id")
        else { return nil }
        return AssetRevisionCreateResult(
            memberId: memberId,
            revNum: FFIJSON.int64(d, "revNum", "rev_num") ?? 0,
            relPath: FFIJSON.str(d, "relPath", "rel_path") ?? "",
            sizeBytes: FFIJSON.int64(d, "sizeBytes", "size_bytes") ?? 0,
            sha256Hex: FFIJSON.nonEmptyStr(d, "sha256Hex", "sha256_hex")
        )
    }

    func restoreRevision(
        assetId: String,
        memberId: String,
        backupCurrent: Bool = true
    ) -> AssetRevisionRestoreResult? {
        guard !assetId.isEmpty, !memberId.isEmpty else { return nil }
        let payload: [String: Any] = [
            "assetId": assetId,
            "memberId": memberId,
            "backupCurrent": backupCurrent,
        ]
        guard let d = Self.workflowSuccessData(workflowMutate(op: "revision.restore", payload: payload)),
              let restored = FFIJSON.nonEmptyStr(d, "restoredMemberId", "restored_member_id")
        else { return nil }
        return AssetRevisionRestoreResult(
            restoredMemberId: restored,
            backupMemberId: FFIJSON.nonEmptyStr(d, "backupMemberId", "backup_member_id")
        )
    }

    func deleteRevision(
        assetId: String,
        memberId: String
    ) -> AssetRevisionDeleteResult? {
        guard !assetId.isEmpty, !memberId.isEmpty else { return nil }
        let payload: [String: Any] = [
            "assetId": assetId,
            "memberId": memberId,
        ]
        guard let d = Self.workflowSuccessData(workflowMutate(op: "revision.delete", payload: payload)),
              let deleted = FFIJSON.nonEmptyStr(d, "deletedMemberId", "deleted_member_id")
        else { return nil }
        return AssetRevisionDeleteResult(deletedMemberId: deleted)
    }

    /// Loads workspace scene presets stored in `workflow_kv` (`section = "workspace_presets"`).
    /// Returns `nil` for legacy stores where `workflow_get` is unsupported (callers fall back to `UserDefaults`).
    func getWorkspacePresets() -> [WorkspaceScenePreset]? {
        guard let d = Self.workflowSuccessData(workflowGet(section: "kv:workspace_presets")) else {
            return nil
        }
        guard let entries = FFIJSON.dict(d, "entries") else { return [] }
        var out: [WorkspaceScenePreset] = []
        out.reserveCapacity(entries.count)
        for (key, rawVal) in entries {
            if let obj = rawVal as? [String: Any],
               let preset = WorkspaceScenePreset(dict: obj, fallbackId: key)
            {
                out.append(preset)
            } else if let str = rawVal as? String,
                      let data = str.data(using: .utf8),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let preset = WorkspaceScenePreset(dict: obj, fallbackId: key)
            {
                out.append(preset)
            }
        }
        out.sort { lhs, rhs in
            if lhs.builtIn != rhs.builtIn { return lhs.builtIn }
            if lhs.updatedAtMs != rhs.updatedAtMs { return lhs.updatedAtMs > rhs.updatedAtMs }
            return lhs.id < rhs.id
        }
        return out
    }

    @discardableResult
    func setWorkspacePreset(_ preset: WorkspaceScenePreset) -> Bool {
        guard !preset.id.isEmpty else { return false }
        let res = workflowMutate(
            op: "workflow_kv.set",
            payload: [
                "section": "workspace_presets",
                "key": preset.id,
                "value": preset.toJSONObject(),
            ]
        )
        return FFIJSON.isSuccess(res)
    }

    @discardableResult
    func deleteWorkspacePreset(id: String) -> Bool {
        guard !id.isEmpty else { return false }
        let res = workflowMutate(
            op: "workflow_kv.delete",
            payload: [
                "section": "workspace_presets",
                "key": id,
            ]
        )
        return FFIJSON.isSuccess(res)
    }
}
