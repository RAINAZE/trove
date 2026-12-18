import CTroveFFI
import Foundation

/// Bitmask constants matching `trove_types::taxonomy::AssetTraits` low 32 bits (`TroveCardRectV4.media_flags`).
/// Bits `0..=6` preserve v0.8.0 `MEDIA_FLAG_*` exact bit positions; bits `7..=31` cover hot-path wall rendering & badges.
enum TroveMediaFlags {
    // --- Bits 0..=6 (immutable v0.8.0 parity) ---
    static let animated: UInt32           = 1 << 0
    static let hdr: UInt32                = 1 << 1
    static let wideGamut: UInt32          = 1 << 2
    static let raw: UInt32                = 1 << 3
    static let hasAlpha: UInt32           = 1 << 4
    static let hasGPS: UInt32             = 1 << 5
    static let hasAI: UInt32              = 1 << 6

    // --- Bits 7..=31 (v0.9.0 hot-path render & badge subset) ---
    static let vector: UInt32             = 1 << 7
    static let pixelArt: UInt32           = 1 << 8
    static let tileable: UInt32           = 1 << 9
    static let multiArtboard: UInt32      = 1 << 10
    static let rawJpgPair: UInt32         = 1 << 11
    static let logColorSpace: UInt32      = 1 << 12
    static let vfxOverlay: UInt32         = 1 << 13
    static let interactiveMotion: UInt32  = 1 << 14
    static let imageSequence: UInt32      = 1 << 15
    static let audioWaveform: UInt32      = 1 << 16
    static let audioStems: UInt32         = 1 << 17
    static let hasTranscript: UInt32      = 1 << 18
    static let scene3D: UInt32            = 1 << 19
    static let pbrMaterial: UInt32        = 1 << 20
    static let hdri360: UInt32            = 1 << 21
    static let lut3D: UInt32              = 1 << 22
    static let variableFont: UInt32       = 1 << 23
    static let fontFamily: UInt32         = 1 << 24
    static let promptTemplate: UInt32     = 1 << 25
    static let codeSnippet: UInt32        = 1 << 26
    static let ebookSpread: UInt32        = 1 << 27
    static let archiveInspectable: UInt32 = 1 << 28
    static let webBookmark: UInt32        = 1 << 29
    static let isCompound: UInt32         = 1 << 30
    static let isVirtual: UInt32          = 1 << 31
}

/// Zero-allocation O(1) lookup table backed by `AssetTaxonomy` (runtime-hydrated from `summary_json["extTable"]`
/// with compiled 184-entry static fallback matching `trove-types::KNOWN_EXT_TABLE`).
enum TroveExtCodeTable {
    @inline(__always)
    static func uppercasedExt(for code: UInt16) -> String? {
        AssetTaxonomy.uppercasedExt(forCode: code)
    }
}

extension TroveCardRect {
    /// Byte 47 of locked 52-byte `TroveCardRect` (`domain_repr`: bits `0..3` domain, `4..5` representation).
    @inline(__always)
    var domainReprByte: UInt8 { domain_repr }

    /// Byte 50 of locked 52-byte `TroveCardRect` (`grammar_compound`: bits `0..3` grammar, `4..7` compound kind).
    @inline(__always)
    var grammarCompoundByte: UInt8 { grammar_compound }

    /// Byte 51 of locked 52-byte `TroveCardRect` (`traits_lo8`: low 8 bits of `AssetTraits`).
    @inline(__always)
    var traitsLo8Byte: UInt8 { traits_lo8 }

    @inline(__always)
    var assetDomain: AssetDomain {
        AssetDomain(rawValue: domain_repr & 0x0F) ?? .unknown
    }

    @inline(__always)
    var representation: AssetRepresentation {
        AssetRepresentation(rawValue: (domain_repr >> 4) & 0x03) ?? .atomic
    }

    @inline(__always)
    var cardGrammar: CardGrammar {
        CardGrammar(rawValue: grammar_compound & 0x0F) ?? .visualCanvas
    }

    @inline(__always)
    var compoundKind: CompoundKind {
        CompoundKind(rawValue: (grammar_compound >> 4) & 0x0F) ?? .none
    }
}

extension TroveCardRectV4 {
    /// Byte 70 of locked 72-byte `TroveCardRectV4` (`domain_repr`: bits `0..3` domain, `4..5` representation).
    @inline(__always)
    var domainReprByte: UInt8 { domain_repr }

    /// Byte 71 of locked 72-byte `TroveCardRectV4` (`grammar_compound`: bits `0..3` grammar, `4..7` compound kind).
    @inline(__always)
    var grammarCompoundByte: UInt8 { grammar_compound }

    /// Raw packed domain (`0..=8`) from byte 70 without lazy extension fallback.
    @inline(__always)
    var rawAssetDomain: AssetDomain {
        AssetDomain(rawValue: domain_repr & 0x0F) ?? .unknown
    }

    /// Resolved `AssetDomain` (`1..=8`), lazily falling back to `ext_code` / `media_kind` when `domain == 0`.
    @inline(__always)
    var assetDomain: AssetDomain {
        let raw = rawAssetDomain
        if raw != .unknown { return raw }
        if ext_code != 0, let ext = AssetTaxonomy.lowercasedExt(forCode: ext_code) {
            let inferred = AssetTaxonomy.domain(forExt: ext)
            if inferred != .unknown { return inferred }
        }
        switch media_kind {
        case MediaKind.image.rawValue, MediaKind.design.rawValue, MediaKind.raw.rawValue: return .visual2d
        case MediaKind.video.rawValue: return .motionVideo
        case MediaKind.audio.rawValue: return .audioSound
        case MediaKind.model3d.rawValue: return .spatial3d
        case MediaKind.font.rawValue: return .typography
        case MediaKind.doc.rawValue: return .textCode
        default: return .unknown
        }
    }

    /// Storage carrier representation (`0=atomic, 1=compound, 2=virtual, 3=reference`).
    @inline(__always)
    var representation: AssetRepresentation {
        AssetRepresentation(rawValue: (domain_repr >> 4) & 0x03) ?? .atomic
    }

    /// Heterogeneous GPU card grammar (`0..=7`).
    @inline(__always)
    var cardGrammar: CardGrammar {
        CardGrammar(rawValue: grammar_compound & 0x0F) ?? .visualCanvas
    }

    /// Multi-file compound bundle kind (`0..=15`).
    @inline(__always)
    var compoundKind: CompoundKind {
        CompoundKind(rawValue: (grammar_compound >> 4) & 0x0F) ?? .none
    }

    /// Low 32-bit render/badge traits mirrored from `TroveCardRectV4.media_flags`.
    @inline(__always)
    var renderTraits: AssetTraits {
        AssetTraits(low32: media_flags)
    }

    @inline(__always)
    var isCompound: Bool {
        representation == .compound
            || (media_flags & TroveMediaFlags.isCompound) != 0
            || compoundKind != .none
    }

    @inline(__always)
    var isVirtual: Bool {
        representation == .virtual
            || (media_flags & TroveMediaFlags.isVirtual) != 0
    }

    @inline(__always)
    static func fromLegacy(_ r: TroveCardRect) -> TroveCardRectV4 {
        var mflags: UInt32 = UInt32(r.traits_lo8)
        if (r.flags & (1 << 2)) != 0 { mflags |= TroveMediaFlags.hasAlpha }
        if r.media_kind == MediaKind.raw.rawValue { mflags |= TroveMediaFlags.raw }
        var out = TroveCardRectV4()
        out.item_uid = 0
        out.y = Double(r.y)
        out.item_idx = r.item_idx
        out.x = r.x
        out.w = r.w
        out.h = r.h
        out.aspect = r.aspect
        out.duration = r.duration
        out.width_px = r.width_px
        out.height_px = r.height_px
        out.media_flags = mflags
        out.ext_code = 0
        out.stack_count = r.stack_count
        out.thumb_max_dim = r.thumb_max_dim
        out.r = r.r
        out.g = r.g
        out.b = r.b
        out.has_thumb = r.has_thumb
        out.star = r.star
        out.is_deleted = r.is_deleted
        out.media_kind = r.media_kind
        out.flags = r.flags
        out.triage_flag = r.triage_flag
        out.focal_x = 128
        out.focal_y = 128
        out.rotation_q = 0
        out.domain_repr = r.domain_repr
        out.grammar_compound = r.grammar_compound
        return out
    }

    @inline(__always)
    func toLegacyRect() -> TroveCardRect {
        var out = TroveCardRect()
        out.item_idx = item_idx
        out.x = x
        out.y = Float(y)
        out.w = w
        out.h = h
        out.aspect = aspect
        out.r = r
        out.g = g
        out.b = b
        out.has_thumb = has_thumb
        out.star = star
        out.is_deleted = is_deleted
        out.media_kind = media_kind
        out.flags = flags
        out.duration = duration
        out.width_px = width_px
        out.height_px = height_px
        out.stack_count = stack_count
        out.triage_flag = triage_flag
        out.domain_repr = domain_repr
        out.thumb_max_dim = thumb_max_dim
        out.grammar_compound = grammar_compound
        out.traits_lo8 = UInt8(truncatingIfNeeded: media_flags)
        return out
    }

    /// Normalized focal point `(fx, fy)` in `[0, 1]` (`(0.5, 0.5)` when centered/default `128`).
    @inline(__always)
    var normalizedFocalX: Float {
        focal_x == 128 ? 0.5 : (Float(focal_x) / 255.0)
    }

    @inline(__always)
    var normalizedFocalY: Float {
        focal_y == 128 ? 0.5 : (Float(focal_y) / 255.0)
    }
}

struct LayoutSectionHeader: Sendable, Identifiable {
    let key: String
    let label: String
    let y64: Double
    let h: Float
    let itemCount: Int
    let firstRectIdx: Int
    let collapsed: Bool
    var y: Float { Float(y64) }
    var id: String { key }

    init(
        key: String,
        label: String,
        y64: Double,
        h: Float,
        itemCount: Int,
        firstRectIdx: Int,
        collapsed: Bool
    ) {
        self.key = key
        self.label = label
        self.y64 = y64
        self.h = h
        self.itemCount = itemCount
        self.firstRectIdx = firstRectIdx
        self.collapsed = collapsed
    }

    init(
        key: String,
        label: String,
        y: Float,
        h: Float,
        itemCount: Int,
        firstRectIdx: Int,
        collapsed: Bool
    ) {
        self.key = key
        self.label = label
        self.y64 = Double(y)
        self.h = h
        self.itemCount = itemCount
        self.firstRectIdx = firstRectIdx
        self.collapsed = collapsed
    }
}

extension Array where Element == LayoutSectionHeader {
    // The same sorted headers serve document hit testing and projected overlay drawing.
    func firstSectionIndex(skipping: (LayoutSectionHeader) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = (low + high) / 2
            if skipping(self[mid]) { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

final class TroveLayoutHandle: @unchecked Sendable {
    /// High-precision V4 backing storage (`f64` Y coordinates, `u64 item_uid`, `ext_code`, `focal_x/y`, `media_flags`).
    private let v4RectsStorage: [TroveCardRectV4]
    let totalHeight64: Double
    let cols: Int
    let sections: [LayoutSectionHeader]
    let terrainBuckets: [TroveTerrainBucketV4]

    private enum RectPositions {
        case query(TroveQueryHandle)
        case dense([UInt32])
        case sparse([UInt32: UInt32])
    }
    private let positions: RectPositions

    // In masonry the next column is picked by a normalized score. Actual Y can
    // decrease between adjacent cards, so binary search on the cards is unsafe.
    private static let blockSize = 16
    private struct VerticalBounds {
        var minY: Double
        var maxY: Double
    }
    private let masonryBounds: [VerticalBounds]

    var isV4: Bool { true }

    init(
        v4Rects: [TroveCardRectV4],
        totalHeight64: Double,
        cols: Int,
        modeRaw: UInt8,
        alignedQuery: TroveQueryHandle? = nil,
        sections: [LayoutSectionHeader] = [],
        terrainBuckets: [TroveTerrainBucketV4] = []
    ) {
        self.v4RectsStorage = v4Rects
        self.totalHeight64 = max(0, totalHeight64)
        self.cols = max(1, cols)
        self.sections = sections
        self.terrainBuckets = terrainBuckets
        self.masonryBounds = modeRaw == WallLayoutMode.masonry.rawValue
            ? Self.buildMasonryBounds(v4Rects) : []

        // All zoom rungs in flat, unfiltered layout order share one Rust reverse index.
        if let alignedQuery {
            positions = .query(alignedQuery)
            return
        }
        // Grouping can repeat an item. Retain the last occurrence in paint order.
        let span = v4Rects.reduce(0) { max($0, Int($1.item_idx) + 1) }
        if span <= v4Rects.count * 3 {
            var index = [UInt32](repeating: .max, count: span)
            for i in v4Rects.indices { index[Int(v4Rects[i].item_idx)] = UInt32(i) }
            positions = .dense(index)
        } else {
            var index = [UInt32: UInt32](minimumCapacity: v4Rects.count)
            for i in v4Rects.indices { index[v4Rects[i].item_idx] = UInt32(i) }
            positions = .sparse(index)
        }
    }

    /// A prefix maximum of bottoms and a suffix minimum of tops enclose every
    /// possible overlap, including cards crossing any number of blocks.
    private static func buildMasonryBounds(_ rects: [TroveCardRectV4]) -> [VerticalBounds] {
        var bounds: [VerticalBounds] = []
        bounds.reserveCapacity((rects.count + blockSize - 1) / blockSize)
        rects.withUnsafeBufferPointer { buffer in
            var bottom = -Double.infinity
            var i = 0
            while i < buffer.count {
                let end = min(i + blockSize, buffer.count)
                var top = Double.infinity
                while i < end {
                    let y = buffer[i].y
                    let maxY = y + Double(buffer[i].h)
                    if y < top { top = y }
                    if maxY > bottom { bottom = maxY }
                    i += 1
                }
                bounds.append(VerticalBounds(minY: top, maxY: bottom))
            }
        }
        var top = Double.infinity
        for i in bounds.indices.reversed() {
            top = min(top, bounds[i].minY)
            bounds[i].minY = top
        }
        return bounds
    }

    /// Rows in the other wall modes already have ordered tops and bottoms.
    /// Find the first interval that can touch the viewport, in either index.
    private func firstCandidate(at y: Double) -> Int {
        let rows = masonryBounds.isEmpty
        var low = 0
        var high = rows ? count : masonryBounds.count
        while low < high {
            let mid = (low + high) / 2
            let bottom = rows ? v4RectsStorage[mid].y + Double(v4RectsStorage[mid].h) : masonryBounds[mid].maxY
            if bottom < y { low = mid + 1 } else { high = mid }
        }
        return rows ? low : low * Self.blockSize
    }

    var totalHeight: Float { Float(totalHeight64) }

    var count: Int { v4RectsStorage.count }

    var firstItemIdx: UInt32? { v4RectsStorage.first?.item_idx }

    func itemIdx(at pos: Int) -> UInt32? {
        guard pos >= 0 && pos < v4RectsStorage.count else { return nil }
        return v4RectsStorage[pos].item_idx
    }

    /// Zero-copy view into V4 rects.
    func withRectsV4<R>(_ body: (UnsafeBufferPointer<TroveCardRectV4>) throws -> R) rethrows -> R {
        try v4RectsStorage.withUnsafeBufferPointer(body)
    }

    /// O(1) lookup from `item_idx` to index inside `v4Rects`.
    func rectPosition(for itemIdx: UInt32) -> Int? {
        switch positions {
        case .query(let query):
            return query.pos(for: itemIdx)
        case .dense(let index):
            let idx = Int(itemIdx)
            guard idx < index.count, index[idx] != .max else { return nil }
            return Int(index[idx])
        case .sparse(let index):
            return index[itemIdx].map(Int.init)
        }
    }

    func rectV4(at pos: Int) -> TroveCardRectV4? {
        guard pos >= 0 && pos < v4RectsStorage.count else { return nil }
        return v4RectsStorage[pos]
    }

    func rectV4(for itemIdx: UInt32) -> TroveCardRectV4? {
        guard let pos = rectPosition(for: itemIdx) else { return nil }
        return v4RectsStorage[pos]
    }

    func rect(for itemIdx: UInt32) -> TroveCardRect? {
        guard let pos = rectPosition(for: itemIdx) else { return nil }
        return v4RectsStorage[pos].toLegacyRect()
    }

    /// Visit exact overlaps once in paint order. Return false to stop early.
    func visitVisibleRectsV4(
        minY: Double,
        maxY: Double,
        _ visit: (Int, TroveCardRectV4) -> Bool
    ) {
        var i = firstCandidate(at: minY)
        let rows = masonryBounds.isEmpty
        while i < count {
            if !rows && masonryBounds[i / Self.blockSize].minY > maxY { break }
            let end = rows ? count : min(i + Self.blockSize, count)
            while i < end {
                let rect = v4RectsStorage[i]
                if rows && rect.y > maxY { return }
                if rect.y <= maxY && rect.y + Double(rect.h) >= minY && !visit(i, rect) { return }
                i += 1
            }
        }
    }

    func forEachVisibleRectV4(
        minY: Double,
        maxY: Double,
        _ body: (Int, TroveCardRectV4) -> Void
    ) {
        visitVisibleRectsV4(minY: minY, maxY: maxY) { pos, rect in
            body(pos, rect)
            return true
        }
    }

    func forEachVisibleRect(
        minY: Float,
        maxY: Float,
        _ body: (Int, TroveCardRect) -> Void
    ) {
        forEachVisibleRectV4(minY: Double(minY), maxY: Double(maxY)) { pos, rect in
            body(pos, rect.toLegacyRect())
        }
    }

    func section(at y: Double) -> LayoutSectionHeader? {
        let i = sections.firstSectionIndex { $0.y64 + Double($0.h) < y }
        return i < sections.count && sections[i].y64 <= y ? sections[i] : nil
    }

    typealias CardHit = (position: Int, rect: TroveCardRectV4)

    /// The last card painted at the pointer is the topmost one. One item can
    /// appear in multiple groups, so preserve the occurrence, too.
    func hitTestCard(x: Float, y: Double) -> CardHit? {
        var hit: CardHit?
        forEachVisibleRectV4(minY: y, maxY: y) { pos, rect in
            if x >= rect.x && x <= rect.x + rect.w { hit = (pos, rect) }
        }
        return hit
    }

    func hitTestItem(x: Float, y: Double) -> UInt32? {
        hitTestCard(x: x, y: y)?.rect.item_idx
    }

    func focalCard(x: Float, y: Double) -> CardHit? {
        if let hit = hitTestCard(x: x, y: y) { return hit }
        var nearest: CardHit?
        var best = Double.greatestFiniteMagnitude
        forEachVisibleRectV4(minY: y - 320, maxY: y + 320) { pos, r in
            let dx = max(0.0, max(Double(r.x - x), Double(x - (r.x + r.w))))
            let dy = max(0.0, max(r.y - y, y - (r.y + Double(r.h))))
            let distance = dx * dx + dy * dy
            if distance < best {
                best = distance
                nearest = (pos, r)
            }
        }
        return nearest
    }

    /// Spatial marquee box query returning item indices overlapping `rect` in content coordinates.
    func itemsIntersecting(rect: CGRect) -> [UInt32] {
        let minX = Float(rect.minX)
        let maxX = Float(rect.maxX)
        var out: [UInt32] = []
        forEachVisibleRectV4(minY: rect.minY, maxY: rect.maxY) { _, r in
            if r.x + r.w >= minX && r.x <= maxX {
                out.append(r.item_idx)
            }
        }
        return out
    }
}
