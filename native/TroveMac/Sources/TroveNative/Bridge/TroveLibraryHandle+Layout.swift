import CTroveFFI
import Foundation

struct LibraryRevDelta: Sendable, Equatable {
    let rev: UInt64
    let sinceRev: UInt64
    let fullReset: Bool
    let changedUids: [UInt64]
    let changedIndices: [UInt32]
}

// MARK: - v0.9.5 Card Meta Slab Bits 7..=10 (Sparse RAM-Only, Zero SQLite I/O)

extension CardMetaSlabMask {
    static let quality: UInt32       = 1 << 7  // 0x080: qual {ae, sh, bl, ec, ut}
    static let aiEnrichment: UInt32  = 1 << 8  // 0x100: ai {st, lt, md, cap}
    static let revLinks: UInt32      = 1 << 9  // 0x200: rev, lnk
    static let c2pa: UInt32          = 1 << 10 // 0x400: c2pa {src, iss}
    /// Sparse RAM-only bitmask covering v0.9.5 bits 7..=10 (`0x780`).
    static let sparseRAMMask: UInt32 = quality | aiEnrichment | revLinks | c2pa
    /// Full v0.9.5 card-meta slab mask covering bits 0..=10 (`0x7FF`).
    static let allV095: UInt32       = all | sparseRAMMask
}

enum C2PADigitalSourceType: String, CaseIterable, Codable, Hashable, Sendable {
    case camera = "camera"
    case aiGenerated = "ai_generated"
    case edited = "edited"
    case unknown = "unknown"

    init(wireString: String) {
        switch wireString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "camera": self = .camera
        case "ai_generated", "aigenerated": self = .aiGenerated
        case "edited": self = .edited
        default: self = .unknown
        }
    }
}

struct WallCardQualityMeta: Equatable, Hashable, Sendable {
    let aestheticScore: Float?
    let sharpScore: Float?
    let blurScore: Float?
    let eyesClosed: Bool?
    let isUtility: Bool?

    var isEmpty: Bool {
        aestheticScore == nil && sharpScore == nil && blurScore == nil
            && eyesClosed == nil && isUtility == nil
    }

    static func parse(dict: [String: Any]) -> WallCardQualityMeta? {
        let meta = WallCardQualityMeta(
            aestheticScore: FFIJSON.float(dict, "ae", "aestheticScore", "aesthetic_score"),
            sharpScore: FFIJSON.float(dict, "sh", "sharpScore", "sharp_score"),
            blurScore: FFIJSON.float(dict, "bl", "blurScore", "blur_score"),
            eyesClosed: FFIJSON.looseBool(dict, "ec", "eyesClosed", "eyes_closed"),
            isUtility: FFIJSON.looseBool(dict, "ut", "isUtility", "is_utility")
        )
        return meta.isEmpty ? nil : meta
    }
}

struct WallCardAIEnrichmentMeta: Equatable, Hashable, Sendable {
    let style: String?
    let lighting: String?
    let mood: String?
    let caption: String?

    var isEmpty: Bool {
        style == nil && lighting == nil && mood == nil && caption == nil
    }

    static func parse(dict: [String: Any]) -> WallCardAIEnrichmentMeta? {
        let meta = WallCardAIEnrichmentMeta(
            style: FFIJSON.nonEmptyStr(dict, "st", "style"),
            lighting: FFIJSON.nonEmptyStr(dict, "lt", "lighting"),
            mood: FFIJSON.nonEmptyStr(dict, "md", "mood"),
            caption: FFIJSON.nonEmptyStr(dict, "cap", "caption")
        )
        return meta.isEmpty ? nil : meta
    }
}

struct WallCardC2PASummary: Equatable, Hashable, Sendable {
    let digitalSourceType: C2PADigitalSourceType
    let issuer: String?

    static func parse(dict: [String: Any]) -> WallCardC2PASummary? {
        guard let rawSrc = FFIJSON.nonEmptyStr(dict, "src", "digitalSourceType", "digital_source_type") else {
            return nil
        }
        return WallCardC2PASummary(
            digitalSourceType: C2PADigitalSourceType(wireString: rawSrc),
            issuer: FFIJSON.nonEmptyStr(dict, "iss", "issuer")
        )
    }
}

/// Decoded v0.9.5 sparse RAM card metadata (bits 7..=10) returned by `trove_items_card_meta_slab`.
struct WallCardExtendedMeta: Equatable, Hashable, Sendable {
    let quality: WallCardQualityMeta?
    let aiEnrichment: WallCardAIEnrichmentMeta?
    let revisionCount: UInt16?
    let linkCount: UInt16?
    let c2pa: WallCardC2PASummary?

    var isEmpty: Bool {
        quality == nil && aiEnrichment == nil && revisionCount == nil
            && linkCount == nil && c2pa == nil
    }

    static func parse(dict obj: [String: Any]) -> WallCardExtendedMeta? {
        let qual = FFIJSON.dict(obj, "qual", "quality").flatMap(WallCardQualityMeta.parse(dict:))
        let ai = FFIJSON.dict(obj, "ai", "aiEnrichment", "ai_enrichment").flatMap(WallCardAIEnrichmentMeta.parse(dict:))
        let rev: UInt16? = FFIJSON.int(obj, "rev", "revisionCount", "revision_count").flatMap { v in
            v > 0 ? UInt16(clamping: v) : nil
        }
        let lnk: UInt16? = FFIJSON.int(obj, "lnk", "linkCount", "link_count").flatMap { v in
            v > 0 ? UInt16(clamping: v) : nil
        }
        let c2pa = FFIJSON.dict(obj, "c2pa").flatMap(WallCardC2PASummary.parse(dict:))
        let meta = WallCardExtendedMeta(
            quality: qual,
            aiEnrichment: ai,
            revisionCount: rev,
            linkCount: lnk,
            c2pa: c2pa
        )
        return meta.isEmpty ? nil : meta
    }

    static func parse(jsonData: Data) -> WallCardExtendedMeta? {
        guard !jsonData.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              !obj.isEmpty
        else { return nil }
        return parse(dict: obj)
    }
}

/// Combined bits 0..=6 (`WallCardMeta`) and bits 7..=10 (`WallCardExtendedMeta`) slab entry.
struct WallCardSlabEntry: Equatable, Sendable {
    let base: WallCardMeta?
    let extended: WallCardExtendedMeta?
}

/// O(1) bounded viewport cache for v0.9.5 sparse RAM extended card metadata (bits 7..=10).
final class BoundedWallCardExtendedMetaCache: @unchecked Sendable {
    private let lock = NSLock()
    private let lru: BoundedLRUCache<UInt32, WallCardExtendedMeta?>
    private var boundRev: UInt64 = 0

    init(maxEntries: Int = 4096) {
        self.lru = BoundedLRUCache(maxCount: max(64, maxEntries))
    }

    func resetIfNeeded(rev: UInt64) {
        lock.withLock { ensureRevLocked(rev) }
    }

    func clear() {
        lock.withLock {
            boundRev = 0
            lru.removeAll(keepingCapacity: false)
        }
    }

    func lookup(_ itemIdx: UInt32, rev: UInt64) -> WallCardExtendedMeta?? {
        lock.withLock {
            guard boundRev == rev else { return nil }
            return lru.get(itemIdx)
        }
    }

    func collectMissing(from candidates: [UInt32], rev: UInt64, into missingOut: inout [UInt32]) {
        lock.withLock {
            ensureRevLocked(rev)
            for idx in candidates where !lru.contains(idx) {
                missingOut.append(idx)
            }
        }
    }

    func withReadAccess<R>(rev: UInt64, _ body: ((UInt32) -> WallCardExtendedMeta?) -> R) -> R {
        lock.withLock {
            guard boundRev == rev else { return body { _ in nil } }
            return body { idx in lru.peek(idx) ?? nil }
        }
    }

    func storeBatch(indices: [UInt32], values: [WallCardExtendedMeta?], rev: UInt64) {
        lock.withLock {
            ensureRevLocked(rev)
            let n = min(indices.count, values.count)
            for i in 0..<n {
                lru.set(indices[i], value: values[i])
            }
        }
    }

    private func ensureRevLocked(_ rev: UInt64) {
        if boundRev != rev {
            boundRev = rev
            lru.removeAll(keepingCapacity: true)
        }
    }
}

/// O(1) bounded viewport cache for heterogeneous card rich metadata fetched via `trove_items_card_meta_slab`.
/// Caches both present records and empty misses (for plain cards) keyed against `libraryRev` so scroll frames do 0 redundant FFI calls.
final class BoundedWallCardMetaCache: @unchecked Sendable {
    private let lock = NSLock()
    private let lru: BoundedLRUCache<UInt32, WallCardMeta?>
    private var boundRev: UInt64 = 0

    init(maxEntries: Int = 4096) {
        self.lru = BoundedLRUCache(maxCount: max(64, maxEntries))
    }

    func resetIfNeeded(rev: UInt64) {
        lock.withLock { ensureRevLocked(rev) }
    }

    func clear() {
        lock.withLock {
            boundRev = 0
            lru.removeAll(keepingCapacity: false)
        }
    }

    /// Returns `.some(metaOrNil)` on cache hit, or `.none` when `itemIdx` has not been fetched for `rev`.
    func lookup(_ itemIdx: UInt32, rev: UInt64) -> WallCardMeta?? {
        lock.withLock {
            guard boundRev == rev else { return nil }
            return lru.get(itemIdx)
        }
    }

    /// Single-lock batch miss check: appends uncached `itemIdx`s from `candidates` into `missingOut`.
    func collectMissing(from candidates: [UInt32], rev: UInt64, into missingOut: inout [UInt32]) {
        lock.withLock {
            ensureRevLocked(rev)
            for idx in candidates where !lru.contains(idx) {
                missingOut.append(idx)
            }
        }
    }

    /// Single-lock read closure for hot 120Hz overlay passes (1 lock acquisition per frame instead of N).
    func withReadAccess<R>(rev: UInt64, _ body: ((UInt32) -> WallCardMeta?) -> R) -> R {
        lock.withLock {
            guard boundRev == rev else { return body { _ in nil } }
            return body { idx in lru.peek(idx) ?? nil }
        }
    }

    func storeBatch(indices: [UInt32], values: [WallCardMeta?], rev: UInt64) {
        lock.withLock {
            ensureRevLocked(rev)
            let n = min(indices.count, values.count)
            for i in 0..<n {
                lru.set(indices[i], value: values[i])
            }
        }
    }

    private func ensureRevLocked(_ rev: UInt64) {
        if boundRev != rev {
            boundRev = rev
            lru.removeAll(keepingCapacity: true)
        }
    }
}

extension TroveLibraryHandle {
    // MARK: - View Metadata & Layout V3 / V4

    @discardableResult
    func setViewMeta(
        collapsedGroups: [String],
        stackCounts: [String: Int],
        hiddenStackMembers: [String],
        triageFlags: [String: Int]
    ) -> UInt64 {
        let collapsedJSON = collapsedGroups.isEmpty ? nil : FFIJSON.encode(collapsedGroups, context: "collapsedGroups")
        let stacksJSON = (stackCounts.isEmpty && hiddenStackMembers.isEmpty)
            ? nil
            : FFIJSON.encode(["counts": stackCounts, "hidden": hiddenStackMembers], context: "stacks")
        let triageJSON = triageFlags.isEmpty ? nil : FFIJSON.encode(triageFlags, context: "triageFlags")
        return FFIJSON.withOptionalCString(collapsedJSON) { cPtr in
            FFIJSON.withOptionalCString(stacksJSON) { sPtr in
                FFIJSON.withOptionalCString(triageJSON) { tPtr in
                    trove_lib_set_view_meta_json(ptr, cPtr, sPtr, tPtr)
                }
            }
        }
    }

    private static func makeLayoutParamsV3(
        viewportWidth: Float,
        cardWidth: Float,
        gapX: Float,
        gapY: Float,
        captionHeight: Float,
        padX: Float,
        padTop: Float,
        padBottom: Float,
        sectionHeaderHeight: Float,
        modeRaw: UInt8,
        groupByCode: UInt8,
        lensFlags: UInt8,
        fittedColumns: UInt8
    ) -> TroveLayoutParamsV3 {
        var params = TroveLayoutParamsV3()
        params.viewport_w = viewportWidth
        params.card_w = cardWidth
        params.gap_x = gapX
        params.gap_y = gapY
        params.caption_h = captionHeight
        params.pad_x = padX
        params.pad_top = padTop
        params.pad_bottom = padBottom
        params.section_header_h = sectionHeaderHeight
        params.mode = modeRaw
        params.group_by_code = groupByCode
        params._pad = (lensFlags, fittedColumns)
        return params
    }

    /// Runtime C-ABI v1 handshake (`#75 trove_abi_info`) exposing ABI major/minor,
    /// Schema version, feature bitmask, and struct byte-size invariants.
    static func abiInfo() -> TroveAbiInfo? {
        var info = TroveAbiInfo()
        guard trove_abi_info(&info) else { return nil }
        return info
    }

    /// Re-entrant, TLS-free 64-bit `f64` Y layout (`#76 trove_layout_compute_v4_ex`) returning
    /// `TroveCardRectV4` rects, grouped section headers, and a 256-bucket vertical terrain summary
    /// in a single C-ABI call.
    func computeLayoutV4(
        query: TroveQueryHandle,
        viewportWidth: Float,
        cardWidth: Float,
        gapX: Float,
        gapY: Float,
        captionHeight: Float,
        padX: Float,
        padTop: Float,
        padBottom: Float,
        sectionHeaderHeight: Float = 34,
        mode: WallLayoutMode,
        groupBy: GroupByMode = .none,
        modeRawOverride: UInt8? = nil,
        lensFlags: UInt8 = 0,
        fittedColumns: UInt8 = 0,
        terrainBucketCount: Int = Int(TROVE_TERRAIN_BUCKETS_MAX)
    ) -> TroveLayoutHandle? {
        let effModeRaw = modeRawOverride ?? mode.rawValue
        var params = Self.makeLayoutParamsV3(
            viewportWidth: viewportWidth, cardWidth: cardWidth, gapX: gapX, gapY: gapY,
            captionHeight: captionHeight, padX: padX, padTop: padTop, padBottom: padBottom,
            sectionHeaderHeight: sectionHeaderHeight, modeRaw: effModeRaw,
            groupByCode: groupBy.ffiCode, lensFlags: lensFlags, fittedColumns: fittedColumns
        )
        let queryCount = query.total
        let reqTerrain = max(0, min(Int(TROVE_TERRAIN_BUCKETS_MAX), terrainBucketCount))
        var terrain = [TroveTerrainBucketV4](repeating: TroveTerrainBucketV4(), count: reqTerrain)
        var ex = TroveLayoutExOutV4()

        // Rust writes complete POD records into the initialized prefix. A tag or
        // person group may place one asset in more than one section.
        func compute(capacity: Int) -> [TroveCardRectV4] {
            Array(unsafeUninitializedCapacity: capacity) { buffer, written in
                terrain.withUnsafeMutableBufferPointer { buckets in
                    ex.terrain_buckets = buckets.baseAddress
                    ex.terrain_bucket_count = UInt32(reqTerrain)
                    _ = trove_layout_compute_v4_ex(ptr, query.ptr, &params, buffer.baseAddress, buffer.count, &ex)
                }
                written = Int(ex.summary.written_count)
            }
        }
        var rects = compute(capacity: queryCount)
        let required = Int(ex.summary.total_count)
        if required > queryCount {
            if let stale = ex.sections_json_utf8 { trove_string_free(stale) }
            ex = TroveLayoutExOutV4()
            rects = []
            rects = compute(capacity: required)
        }
        let filledTerrain = min(Int(ex.terrain_bucket_count), terrain.count)
        if filledTerrain < terrain.count {
            terrain.removeLast(terrain.count - filledTerrain)
        }

        // Parse grouped section headers directly from `ex.sections_json_utf8` (zero TLS race!).
        var sections: [LayoutSectionHeader] = []
        if let secStr = FFIJSON.takeString(ex.sections_json_utf8),
           let data = secStr.data(using: .utf8),
           let rawRows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
        {
            sections.reserveCapacity(rawRows.count)
            for row in rawRows {
                let key = (row["key"] as? String) ?? ""
                let label = (row["label"] as? String) ?? key
                let y64 = (row["y64"] as? NSNumber)?.doubleValue ?? 0
                let h = (row["h"] as? NSNumber)?.floatValue ?? sectionHeaderHeight
                let itemCount = (row["itemCount"] as? NSNumber)?.intValue ?? 0
                let firstRectIdx = (row["firstRectIdx"] as? NSNumber)?.intValue ?? -1
                let collapsed = (row["collapsed"] as? NSNumber)?.boolValue ?? false
                sections.append(LayoutSectionHeader(
                    key: key,
                    label: label,
                    y64: y64,
                    h: h,
                    itemCount: itemCount,
                    firstRectIdx: firstRectIdx,
                    collapsed: collapsed
                ))
            }
        }

        return TroveLayoutHandle(
            v4Rects: rects,
            totalHeight64: ex.summary.total_height,
            cols: Int(max(1, ex.summary.cols)),
            modeRaw: effModeRaw,
            alignedQuery: groupBy == .none && rects.count == queryCount ? query : nil,
            sections: sections,
            terrainBuckets: terrain
        )
    }

    func computeRungsV4(
        query: TroveQueryHandle,
        viewportWidth: Float,
        specs: [(cols: Int, cardWidth: Float, gapX: Float, gapY: Float, captionHeight: Float, padX: Float)],
        padTop: Float,
        padBottom: Float,
        sectionHeaderHeight: Float = 34,
        mode: WallLayoutMode,
        groupBy: GroupByMode = .none,
        modeRawOverride: UInt8? = nil,
        lensFlags: UInt8 = 0,
        terrainBucketCount: Int = Int(TROVE_TERRAIN_BUCKETS_MAX)
    ) -> [Int: TroveLayoutHandle] {
        guard !specs.isEmpty else { return [:] }
        var out: [Int: TroveLayoutHandle] = [:]
        out.reserveCapacity(specs.count)
        for sp in specs {
            if let lay = computeLayoutV4(
                query: query, viewportWidth: viewportWidth, cardWidth: sp.cardWidth,
                gapX: sp.gapX, gapY: sp.gapY, captionHeight: sp.captionHeight, padX: sp.padX,
                padTop: padTop, padBottom: padBottom, sectionHeaderHeight: sectionHeaderHeight,
                mode: mode, groupBy: groupBy, modeRawOverride: modeRawOverride, lensFlags: lensFlags,
                terrainBucketCount: terrainBucketCount
            ) {
                out[sp.cols] = lay
            }
        }
        return out
    }

    // MARK: - Rev Delta & Batch Viewport Slabs

    func deltaSinceRev(_ sinceRev: UInt64) -> LibraryRevDelta? {
        guard let d = FFIJSON.decodeDict(trove_lib_delta_since_rev(ptr, sinceRev)) else { return nil }
        return LibraryRevDelta(
            rev: FFIJSON.uint64(d, "rev") ?? rev,
            sinceRev: FFIJSON.uint64(d, "sinceRev") ?? sinceRev,
            fullReset: FFIJSON.bool(d, "fullReset") ?? true,
            changedUids: FFIJSON.numArray(d, "changedUids")?.map(\.uint64Value) ?? [],
            changedIndices: FFIJSON.numArray(d, "changedIndices")?.map(\.uint32Value) ?? []
        )
    }

    /// Fetches formatted captions for a batch of visible viewport item indices in ONE C-ABI call.
    func itemCaptionsSlab(
        itemIndices: [UInt32],
        includeName: Bool,
        includeDims: Bool,
        includeSize: Bool
    ) -> [String] {
        guard !itemIndices.isEmpty else { return [] }
        let blobPtr = itemIndices.withUnsafeBufferPointer { buf in
            trove_items_captions_slab(ptr, buf.baseAddress, buf.count, includeName, includeDims, includeSize)
        }
        return FFIJSON.mapIdBlob(blobPtr, emptyFallbackCount: itemIndices.count, emptyValue: { "" }) { slice in
            String(decoding: slice, as: UTF8.self)
        }
    }

    /// Fetches heterogeneous wall-card rich metadata for visible viewport items in ONE C-ABI call (slot #78).
    /// Pure visual raster cards receive 0-byte slices (`nil` entry) with zero allocation overhead.
    func itemsCardMetaSlab(
        itemIndices: [UInt32],
        fieldsMask: UInt32 = CardMetaSlabMask.all
    ) -> [WallCardMeta?] {
        guard !itemIndices.isEmpty else { return [] }
        let blobPtr = itemIndices.withUnsafeBufferPointer { buf in
            trove_items_card_meta_slab(ptr, buf.baseAddress, buf.count, fieldsMask)
        }
        return FFIJSON.mapIdBlob(blobPtr, emptyFallbackCount: itemIndices.count, emptyValue: { nil }) { slice in
            guard let base = slice.baseAddress else { return nil }
            let sliceData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: slice.count, deallocator: .none)
            return WallCardMeta.parse(jsonData: sliceData)
        }
    }

    /// Fetches v0.9.5 sparse RAM card metadata (bits 7..=10: quality, AI enrichment, revision/link counts, C2PA)
    /// in ONE C-ABI call with zero SQLite queries on 500k hot paths.
    func itemsCardExtendedMetaSlab(
        itemIndices: [UInt32],
        fieldsMask: UInt32 = CardMetaSlabMask.sparseRAMMask
    ) -> [WallCardExtendedMeta?] {
        guard !itemIndices.isEmpty else { return [] }
        let blobPtr = itemIndices.withUnsafeBufferPointer { buf in
            trove_items_card_meta_slab(ptr, buf.baseAddress, buf.count, fieldsMask)
        }
        return FFIJSON.mapIdBlob(blobPtr, emptyFallbackCount: itemIndices.count, emptyValue: { nil }) { slice in
            guard let base = slice.baseAddress else { return nil }
            let sliceData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: slice.count, deallocator: .none)
            return WallCardExtendedMeta.parse(jsonData: sliceData)
        }
    }

    /// Fetches both base (bits 0..=6) and sparse extended (bits 7..=10) metadata in a single `#78` slab roundtrip.
    func itemsCardSlabEntries(
        itemIndices: [UInt32],
        fieldsMask: UInt32 = CardMetaSlabMask.allV095
    ) -> [WallCardSlabEntry?] {
        guard !itemIndices.isEmpty else { return [] }
        let wantBase = (fieldsMask & CardMetaSlabMask.all) != 0
        let wantExt = (fieldsMask & CardMetaSlabMask.sparseRAMMask) != 0
        let blobPtr = itemIndices.withUnsafeBufferPointer { buf in
            trove_items_card_meta_slab(ptr, buf.baseAddress, buf.count, fieldsMask)
        }
        return FFIJSON.mapIdBlob(blobPtr, emptyFallbackCount: itemIndices.count, emptyValue: { nil }) { slice in
            guard let base = slice.baseAddress else { return nil }
            let sliceData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: slice.count, deallocator: .none)
            let baseMeta = wantBase ? WallCardMeta.parse(jsonData: sliceData) : nil
            let extMeta = wantExt ? WallCardExtendedMeta.parse(jsonData: sliceData) : nil
            if baseMeta == nil && extMeta == nil { return nil }
            return WallCardSlabEntry(base: baseMeta, extended: extMeta)
        }
    }

    func allItemIds() -> [String] {
        FFIJSON.mapIdBlob(trove_lib_all_item_ids_blob(ptr), emptyValue: { "" }) { slice in
            String(decoding: slice, as: UTF8.self)
        }
    }
}
