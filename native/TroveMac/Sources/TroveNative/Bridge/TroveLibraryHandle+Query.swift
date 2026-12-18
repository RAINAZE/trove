import CTroveFFI
import Foundation

// MARK: - Query Handle & Result Types

final class TroveQueryHandle: @unchecked Sendable {
    let ptr: OpaquePointer
    let library: ObjectIdentifier
    let revision: UInt64

    init(ptr: OpaquePointer, library: TroveLibraryHandle, revision: UInt64) {
        self.library = ObjectIdentifier(library)
        self.revision = revision
        self.ptr = ptr
    }

    deinit {
        trove_query_free(ptr)
    }

    var total: Int { Int(trove_query_total(ptr)) }
    var totalBytes: UInt64 { trove_query_total_bytes(ptr) }

    func itemIdx(at pos: Int) -> UInt32? {
        guard pos >= 0 else { return nil }
        let v = trove_query_item_idx(ptr, pos)
        return v == UInt32.max ? nil : v
    }

    func pos(for itemIdx: UInt32) -> Int? {
        let p = trove_query_pos_for_item(ptr, itemIdx)
        return p == UInt32.max ? nil : Int(p)
    }
}

/// Unified scope + filter + lens + ontology query payload shared by both main canvas queries
/// (`runQueryAndLayout`) and semantic pre-filtering (`computeCurrentScopeAllowedIds`).
struct PreparedScopeQuery: Sendable {
    let fullQ: String
    let folderArg: String?
    let tagArg: String?
    let extArg: String?
    let condJSON: String?
    let orderedWhitelist: [String]?
    let excludedIds: [String]?
    let deletedOnly: Bool
    let unfiled: Bool
    let untagged: Bool
    let missing: Bool
}

struct ColorSimilarHit: Sendable, Identifiable {
    let idx: UInt32
    let id: String
    let distSq: Double
}

extension TroveLibraryHandle {
    // MARK: - Summary, Query & Facets

    func summaryDict() -> [String: Any]? {
        FFIJSON.decodeDict(trove_lib_summary_json(ptr))
    }

    func queryFacetsDict(query: TroveQueryHandle) -> [String: Any]? {
        FFIJSON.decodeDict(trove_query_facets_json(ptr, query.ptr))
    }

    func runQueryV2(
        q: String? = nil,
        folder: String? = nil,
        tag: String? = nil,
        ext: String? = nil,
        sort: String = "btime_desc",
        idWhitelist: [String]? = nil,
        idBlacklist: [String]? = nil,
        conditionsJSON: String? = nil,
        includeDeleted: Bool = false,
        deletedOnly: Bool = false,
        unfiled: Bool = false,
        untagged: Bool = false,
        missing: Bool = false,
        randSeed: UInt64 = 0x5EED_0700
    ) -> TroveQueryHandle? {
        let wlJSON: String?
        if let bl = idBlacklist, !bl.isEmpty {
            var env: [String: Any] = ["exclude": bl]
            if let wl = idWhitelist {
                env["include"] = wl
            }
            wlJSON = FFIJSON.encode(env, context: "idFilterEnvelope")
        } else {
            wlJSON = idWhitelist.map { FFIJSON.encode($0, context: "idWhitelist") ?? "[]" }
        }
        // Stamp before running. A concurrent write invalidates the result for ID lookups.
        let revision = rev
        let raw = FFIJSON.withOptionalCString(q) { qPtr in
            FFIJSON.withOptionalCString(folder) { fPtr in
                FFIJSON.withOptionalCString(tag) { tPtr in
                    FFIJSON.withOptionalCString(ext) { ePtr in
                        sort.withCString { sPtr in
                            FFIJSON.withOptionalCString(wlJSON) { wPtr in
                                FFIJSON.withOptionalCString(conditionsJSON) { cPtr in
                                    trove_query_run_v2(
                                        ptr, qPtr, fPtr, tPtr, ePtr, sPtr, wPtr, cPtr,
                                        includeDeleted, deletedOnly, unfiled, untagged, missing, randSeed
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        return raw.map { TroveQueryHandle(ptr: $0, library: self, revision: revision) }
    }

    func runScopeQuery(
        _ scope: PreparedScopeQuery, sort: String = "btime_desc", randSeed: UInt64 = 0x5EED_0700,
        probeRequest: String? = nil
    ) -> TroveQueryHandle? {
        runQueryV2(
            q: scope.fullQ, folder: scope.folderArg, tag: scope.tagArg, ext: scope.extArg,
            sort: sort, idWhitelist: scope.orderedWhitelist, idBlacklist: scope.excludedIds,
            conditionsJSON: probeRequest ?? scope.condJSON, includeDeleted: scope.deletedOnly, deletedOnly: scope.deletedOnly,
            unfiled: scope.unfiled, untagged: scope.untagged, missing: scope.missing, randSeed: randSeed
        )
    }

    func filterProbes(scope: PreparedScopeQuery, requestJSON: String) -> [(key: String, count: Int)] {
        guard let query = runScopeQuery(scope, sort: "__filter_probes__", probeRequest: requestJSON),
              let hits = queryFacetsDict(query: query)?["hits"] as? [[Any]] else { return [] }
        return hits.compactMap { row in
            guard let key = row.first as? String, let count = row.last as? Int else { return nil }
            return (key, count)
        }
    }

    /// Lightweight live count query for the Smart Folder editor preview.
    func queryMatchCount(
        q: String? = nil,
        folder: String? = nil,
        tag: String? = nil,
        ext: String? = nil,
        idWhitelist: [String]? = nil,
        idBlacklist: [String]? = nil,
        conditionsJSON: String? = nil,
        includeDeleted: Bool = false,
        deletedOnly: Bool = false,
        unfiled: Bool = false,
        untagged: Bool = false,
        missing: Bool = false
    ) -> Int? {
        runQueryV2(
            q: q, folder: folder, tag: tag, ext: ext,
            sort: "__count_only__", idWhitelist: idWhitelist, idBlacklist: idBlacklist,
            conditionsJSON: conditionsJSON,
            includeDeleted: includeDeleted, deletedOnly: deletedOnly,
            unfiled: unfiled, untagged: untagged, missing: missing
        )?.total
    }

    // MARK: - Zero-Slot Photographic Tone & OKLCH Optics (`__tone_optics__`)

    /// Compute scoped live 12×12 Tone Heatmap + 12×4 OKLCH Vectorscope density cloud + optional selected item projection.
    func queryToneOpticsDensity(
        q: String? = nil,
        folder: String? = nil,
        tag: String? = nil,
        ext: String? = nil,
        idWhitelist: [String]? = nil,
        idBlacklist: [String]? = nil,
        baseConditionsJSON: String? = nil,
        selectedItemIdx: UInt32? = nil,
        includeDeleted: Bool = false,
        deletedOnly: Bool = false,
        unfiled: Bool = false,
        untagged: Bool = false,
        missing: Bool = false
    ) -> (density: ToneOpticsDensitySnapshot, selectedOptics: ItemToneOpticsInfo?)? {
        var req: [String: Any] = ["op": "density"]
        if let selIdx = selectedItemIdx {
            req["selectedItemIdx"] = Int(selIdx)
        }
        if let baseStr = baseConditionsJSON,
           let data = baseStr.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data)
        {
            req["baseConditions"] = parsed
        }
        guard let reqStr = FFIJSON.encode(req, context: "toneOpticsDensity"),
              let qh = runQueryV2(
                  q: q, folder: folder, tag: tag, ext: ext,
                  sort: "__tone_optics__", idWhitelist: idWhitelist, idBlacklist: idBlacklist,
                  conditionsJSON: reqStr,
                  includeDeleted: includeDeleted, deletedOnly: deletedOnly,
                  unfiled: unfiled, untagged: untagged, missing: missing
              ),
              let payload = queryFacetsDict(query: qh),
              let densDict = payload["density"] as? [String: Any]
        else { return nil }
        let dens = ToneOpticsDensitySnapshot.parse(densDict)
        let selInfo = (payload["selectedOptics"] as? [String: Any]).flatMap(ItemToneOpticsInfo.parse)
        return (dens, selInfo)
    }

    /// Inspect full photographic tone & split-color telemetry for a single asset (`itemIdx`).
    func inspectToneOptics(itemIdx: UInt32) -> ItemToneOpticsInfo? {
        guard let reqStr = FFIJSON.encode(["op": "inspect", "itemIdx": Int(itemIdx)], context: "toneOpticsInspect"),
              let qh = runQueryV2(sort: "__tone_optics__", conditionsJSON: reqStr),
              let payload = queryFacetsDict(query: qh),
              let optics = payload["optics"] as? [String: Any]
        else { return nil }
        return ItemToneOpticsInfo.parse(optics)
    }

    /// 1D-EMD histogram similarity search (optionally decoupled from color when `lockColor == false`).
    func searchSimilarTone(
        itemIdx: UInt32,
        limit: Int = 200,
        lockColor: Bool = false,
        maxDistance: Double = 0.34,
        q: String? = nil,
        folder: String? = nil,
        tag: String? = nil,
        ext: String? = nil,
        idWhitelist: [String]? = nil,
        idBlacklist: [String]? = nil,
        includeDeleted: Bool = false,
        deletedOnly: Bool = false,
        unfiled: Bool = false,
        untagged: Bool = false,
        missing: Bool = false
    ) -> [SimilarToneHit] {
        let req: [String: Any] = [
            "op": "similar_tone",
            "itemIdx": Int(itemIdx),
            "limit": limit,
            "lockColor": lockColor,
            "maxDistance": maxDistance,
        ]
        guard let reqStr = FFIJSON.encode(req, context: "toneOpticsSimilar"),
              let qh = runQueryV2(
                  q: q, folder: folder, tag: tag, ext: ext,
                  sort: "__tone_optics__", idWhitelist: idWhitelist, idBlacklist: idBlacklist,
                  conditionsJSON: reqStr,
                  includeDeleted: includeDeleted, deletedOnly: deletedOnly,
                  unfiled: unfiled, untagged: untagged, missing: missing
              ),
              let payload = queryFacetsDict(query: qh),
              let rawHits = payload["hits"] as? [[String: Any]]
        else { return [] }
        return rawHits.compactMap { h in
            guard let idx = (h["itemIdx"] as? NSNumber)?.uint32Value,
                  let id = h["itemId"] as? String
            else { return nil }
            return SimilarToneHit(
                itemIdx: idx,
                itemId: id,
                distance: (h["distance"] as? NSNumber)?.doubleValue ?? 1.0,
                score: (h["score"] as? NSNumber)?.doubleValue ?? 0.0,
                toneClass: (h["toneClass"] as? String) ?? "mid-mid"
            )
        }
    }

    /// Pump a bounded batch of pixel-exact thumbnail tone extraction into `STATE_DIR/toneindex/`.
    func pumpToneIndexBackfill(maxItems: Int = 192) -> (upgraded: Int, pixelExact: Int, remaining: Int)? {
        guard let reqStr = FFIJSON.encode(["op": "backfill", "maxItems": maxItems], context: "toneOpticsBackfill"),
              let qh = runQueryV2(sort: "__tone_optics__", conditionsJSON: reqStr),
              let payload = queryFacetsDict(query: qh)
        else { return nil }
        return (
            upgraded: (payload["upgraded"] as? NSNumber)?.intValue ?? 0,
            pixelExact: (payload["pixelExact"] as? NSNumber)?.intValue ?? 0,
            remaining: (payload["remaining"] as? NSNumber)?.intValue ?? 0
        )
    }

    // MARK: - AI Overlays & OKLab Similarity

    @discardableResult
    func setOCRMap(_ map: [String: String]) -> Int {
        guard !map.isEmpty, let jsonStr = FFIJSON.encode(map, context: "setOCRMap") else { return 0 }
        return Int(jsonStr.withCString { trove_lib_set_ocr_json(ptr, $0) })
    }

    @discardableResult
    func replacePeopleMap(_ map: [String: [String]]) -> Int {
        guard let jsonStr = FFIJSON.encode(map, context: "replacePeopleMap") else { return 0 }
        return Int(jsonStr.withCString { trove_lib_replace_people_json(ptr, $0) })
    }

    @discardableResult
    func updatePeopleMap(_ changes: [String: [String]]) -> Int {
        guard !changes.isEmpty, let json = FFIJSON.encode(["changes": changes], context: "updatePeopleMap") else { return 0 }
        return Int(json.withCString { trove_lib_replace_people_json(ptr, $0) })
    }

    func oklabSimilar(itemIdx: UInt32, limit: Int = 24) -> [ColorSimilarHit] {
        guard let arr = FFIJSON.decodeArray(trove_lib_oklab_similar_json(ptr, itemIdx, UInt32(max(1, limit)))) else {
            return []
        }
        return arr.compactMap { obj in
            guard let id = FFIJSON.str(obj, "id") else { return nil }
            return ColorSimilarHit(
                idx: FFIJSON.uint32(obj, "idx") ?? UInt32.max,
                id: id,
                distSq: FFIJSON.double(obj, "distSq") ?? 0
            )
        }
    }
}
