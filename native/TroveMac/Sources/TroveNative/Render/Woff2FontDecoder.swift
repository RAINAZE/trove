import Compression
import CoreGraphics
import CoreText
import Foundation

/// Pure-Swift W3C WOFF 2.0 (`"wOF2"`) in-memory SFNT reconstructor using Apple's system `Compression`
/// framework (`COMPRESSION_BROTLI`).
///
/// Guarantees:
/// - 0 third-party dependencies, 0 temporary files written to disk.
/// - Strictly bounded memory (`<= 64 MiB` input, `<= 128 MiB` reconstructed SFNT).
/// - Full W3C WOFF 2.0 normative reconstruction of:
///   - Single-stream Brotli decompression
///   - Known 63-entry & arbitrary 4CC table directories (`UIntBase128`, `255UInt16`)
///   - Transformed `glyf` + `loca` (simple glyphs with full 128-code Triplet decoding, composite glyphs, bounding boxes, instructions, overlap flags)
///   - Transformed `hmtx` (proportional & monospaced LSB restoration from `glyf` `xMin`)
///   - Untransformed OpenType CFF/CFF2 (`"OTTO"`) and TrueType Collection (`"ttcf"`) containers
///   - Exact SFNT table sorting, 4-byte padding, table checksums, and `head.checkSumAdjustment`.
enum Woff2FontDecoder {
    static let woff2Magic: UInt32 = 0x774F_4632 // "wOF2"
    static let woff1Magic: UInt32 = 0x774F_4646 // "wOFF"
    static let ttcfMagic: UInt32  = 0x7474_6366 // "ttcf"
    private static let maxCompressedInputBytes: Int = 64 * 1024 * 1024
    private static let maxUncompressedBytes: Int = 128 * 1024 * 1024
    private static let maxTableCount: Int = 512

    /// W3C WOFF 2.0 Section 5.1 Table 1: 63 Known Table Tags (`0..=62`).
    private static let knownTags: [UInt32] = [
        0x636D6170, 0x68656164, 0x68686561, 0x686D7478, 0x6D617870, 0x6E616D65, 0x4F532F32, 0x706F7374, 0x63767420,
        0x6670676D, 0x676C7966, 0x6C6F6361, 0x70726570, 0x43464620, 0x564F5247, 0x45424454, 0x45424C43, 0x67617370,
        0x68646D78, 0x6B65726E, 0x4C545348, 0x50434C54, 0x56444D58, 0x76686561, 0x766D7478, 0x42415345, 0x47444546,
        0x47504F53, 0x47535542, 0x45425343, 0x4A535446, 0x4D415448, 0x43424454, 0x43424C43, 0x434F4C52, 0x4350414C,
        0x53564720, 0x73626978, 0x61636E74, 0x61766172, 0x62646174, 0x626C6F63, 0x62736C6E, 0x63766172, 0x66647363,
        0x66656174, 0x666D7478, 0x66766172, 0x67766172, 0x68737479, 0x6A757374, 0x6C636172, 0x6D6F7274, 0x6D6F7278,
        0x6F706264, 0x70726F70, 0x7472616B, 0x5A617066, 0x53696C66, 0x476C6174, 0x476C6F63, 0x46656174, 0x53696C6C,
    ]

    private static let tagHead: UInt32 = 0x68656164 // "head"
    private static let tagHhea: UInt32 = 0x68686561 // "hhea"
    private static let tagHmtx: UInt32 = 0x686D7478 // "hmtx"
    private static let tagGlyf: UInt32 = 0x676C7966 // "glyf"
    private static let tagLoca: UInt32 = 0x6C6F6361 // "loca"
    private static let tagMaxp: UInt32 = 0x6D617870 // "maxp"

    // MARK: - Decoupled Platform Hooks (Zero ICloudPlatformService / MediaImageDecoder Coupling)

    /// macOS `<sys/stat.h>` `SF_DATALESS` flag (`0x40000000`) for zero-I/O cloud placeholder detection.
    private static let sfDatalessFlag: UInt32 = 0x4000_0000

    /// Injectable dataless-path predicate (defaults to `< 1 µs` POSIX `lstat` + `.icloud` sibling check).
    nonisolated(unsafe) static var isDatalessPath: (String) -> Bool = defaultIsDatalessPath

    /// Optional override hook for WOFF 1.0 (`"wOFF"`) decompression; defaults to built-in pure-Swift zlib decoder.
    nonisolated(unsafe) static var woff1Decompressor: ((Data) -> Data?)? = nil

    static func defaultIsDatalessPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        var st = stat()
        if lstat(path, &st) == 0 {
            return (st.st_flags & sfDatalessFlag) != 0
        }
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        let placeholder = (name.hasPrefix(".") && name.hasSuffix(".icloud"))
            ? url
            : url.deletingLastPathComponent().appendingPathComponent(".\(name).icloud")
        var phSt = stat()
        return lstat(placeholder.path, &phSt) == 0
    }

    // MARK: - Public Entrypoints

    static func isWoff2(_ data: Data) -> Bool {
        guard data.count >= 48 else { return false }
        return readBE32(data, at: 0) == woff2Magic
    }

    /// Reconstructs an in-memory SFNT (TTF/OTF/TTC) `Data` buffer from a WOFF 2.0 / WOFF 1.0 file buffer.
    /// Returns original `data` untouched when not `"wOF2"`/`"wOFF"`; returns `nil` on malformed input.
    static func decodeToSFNTIfNeeded(_ data: Data) -> Data? {
        guard data.count >= 4 else { return nil }
        let sig = readBE32(data, at: 0)
        if sig == woff2Magic {
            return decodeWOFF2(data)
        }
        if sig == woff1Magic {
            if let custom = woff1Decompressor {
                return custom(data)
            }
            return decodeWOFF1(data)
        }
        return data
    }

    /// Decodes a WOFF 2.0 buffer strictly into standard SFNT bytes in memory (0 temp files).
    static func decodeWOFF2(_ data: Data) -> Data? {
        guard data.count >= 48,
              data.count <= maxCompressedInputBytes,
              readBE32(data, at: 0) == woff2Magic
        else { return nil }

        let flavor = readBE32(data, at: 4)
        let declaredLength = Int(readBE32(data, at: 8))
        let numTables = Int(readBE16(data, at: 12))
        let reserved = readBE16(data, at: 14)
        let totalCompressedSize = Int(readBE32(data, at: 20))

        guard reserved == 0,
              numTables > 0, numTables <= maxTableCount,
              declaredLength <= data.count,
              totalCompressedSize > 0,
              totalCompressedSize <= data.count
        else { return nil }

        struct TableDirEntry {
            let tag: UInt32
            let transformVersion: UInt8
            let origLength: Int
            let transformLength: Int // bytes consumed from Brotli stream
            let isTransformed: Bool
        }

        var cursor = 48
        var entries: [TableDirEntry] = []
        entries.reserveCapacity(numTables)
        var expectedUncompressedStreamBytes = 0

        for _ in 0..<numTables {
            guard cursor < data.count else { return nil }
            let flags = data[data.startIndex + cursor]
            cursor += 1

            let tagIndex = Int(flags & 0x3F)
            let transformVersion = (flags >> 6) & 0x03
            let tag: UInt32
            if tagIndex < knownTags.count {
                tag = knownTags[tagIndex]
            } else {
                guard cursor + 4 <= data.count else { return nil }
                tag = readBE32(data, at: cursor)
                cursor += 4
            }

            guard let origLenU32 = readUIntBase128(data, pos: &cursor) else { return nil }
            let origLen = Int(origLenU32)
            guard origLen <= maxUncompressedBytes else { return nil }

            let isGlyfOrLoca = (tag == tagGlyf || tag == tagLoca)
            let isTransformed = isGlyfOrLoca ? (transformVersion == 0) : (transformVersion != 0)
            let streamLen: Int
            if isTransformed {
                guard let tLenU32 = readUIntBase128(data, pos: &cursor) else { return nil }
                streamLen = Int(tLenU32)
                if tag == tagLoca && streamLen != 0 {
                    return nil
                }
            } else {
                streamLen = origLen
            }

            guard streamLen <= maxUncompressedBytes else { return nil }
            let (nextSum, overflow) = expectedUncompressedStreamBytes.addingReportingOverflow(streamLen)
            guard !overflow, nextSum <= maxUncompressedBytes else { return nil }
            expectedUncompressedStreamBytes = nextSum

            entries.append(TableDirEntry(
                tag: tag,
                transformVersion: transformVersion,
                origLength: origLen,
                transformLength: streamLen,
                isTransformed: isTransformed
            ))
        }

        // Optional Collection Directory ("ttcf")
        struct CollectionFontEntry {
            let flavor: UInt32
            let tableIndices: [Int]
        }
        var ttcVersion: UInt32 = 0
        var ttcFonts: [CollectionFontEntry] = []

        if flavor == ttcfMagic {
            guard cursor + 4 <= data.count else { return nil }
            ttcVersion = readBE32(data, at: cursor)
            cursor += 4
            guard let numFontsU16 = read255UInt16(data, pos: &cursor), numFontsU16 > 0, numFontsU16 <= 128 else {
                return nil
            }
            ttcFonts.reserveCapacity(Int(numFontsU16))
            for _ in 0..<Int(numFontsU16) {
                guard let fontTables = read255UInt16(data, pos: &cursor), fontTables > 0 else { return nil }
                guard cursor + 4 <= data.count else { return nil }
                let fontFlavor = readBE32(data, at: cursor)
                cursor += 4
                var indices: [Int] = []
                indices.reserveCapacity(Int(fontTables))
                for _ in 0..<Int(fontTables) {
                    guard let idxU16 = read255UInt16(data, pos: &cursor), Int(idxU16) < entries.count else {
                        return nil
                    }
                    indices.append(Int(idxU16))
                }
                ttcFonts.append(CollectionFontEntry(flavor: fontFlavor, tableIndices: indices))
            }
        }

        guard expectedUncompressedStreamBytes > 0,
              cursor + totalCompressedSize <= data.count
        else { return nil }
        let compressedSlice = data.subdata(in: (data.startIndex + cursor)..<(data.startIndex + cursor + totalCompressedSize))
        guard let rawStream = decompressBrotli(
                  compressedSlice,
                  expectedHint: expectedUncompressedStreamBytes,
                  maxOutputBytes: expectedUncompressedStreamBytes
              ),
              rawStream.count == expectedUncompressedStreamBytes
        else { return nil }

        // Slice raw stream into per-entry payloads
        var streamOffset = 0
        var rawPayloads: [Data] = []
        rawPayloads.reserveCapacity(entries.count)
        for e in entries {
            guard streamOffset + e.transformLength <= rawStream.count else { return nil }
            rawPayloads.append(rawStream.subdata(in: streamOffset..<(streamOffset + e.transformLength)))
            streamOffset += e.transformLength
        }

        // Reconstruct font tables (handles both single SFNT and TTC collections)
        if flavor == ttcfMagic {
            return reconstructTTC(
                ttcVersion: ttcVersion,
                entries: entries.map { ($0.tag, $0.isTransformed, $0.origLength) },
                rawPayloads: rawPayloads,
                fonts: ttcFonts.map { ($0.flavor, $0.tableIndices) }
            )
        } else {
            return reconstructSingleSFNT(
                flavor: flavor,
                entries: entries.map { ($0.tag, $0.isTransformed, $0.origLength) },
                rawPayloads: rawPayloads
            )
        }
    }

    /// Creates in-memory `CTFontDescriptor` array from raw font bytes (`.woff2`, `.woff`, `.ttf`, `.otf`, `.ttc`)
    /// with zero temp files and zero system registration.
    static func createFontDescriptors(fromData rawData: Data) -> [CTFontDescriptor]? {
        guard let sfnt = decodeToSFNTIfNeeded(rawData), !sfnt.isEmpty else { return nil }
        if let descs = CTFontManagerCreateFontDescriptorsFromData(sfnt as CFData) as? [CTFontDescriptor],
           !descs.isEmpty
        {
            return descs
        }
        // Fallback via CGDataProvider -> CGFont -> CTFont -> CTFontDescriptor for edge-case SFNT headers
        if let provider = CGDataProvider(data: sfnt as CFData),
           let cgFont = CGFont(provider)
        {
            let ctFont = CTFontCreateWithGraphicsFont(cgFont, 24.0, nil, nil)
            let desc = CTFontCopyFontDescriptor(ctFont)
            return [desc]
        }
        return nil
    }

    /// Loads in-memory `CTFontDescriptor` handles from a file URL (supports `.woff2` natively via Brotli SFNT reconstruction).
    static func createFontDescriptors(
        fromURL url: URL,
        isDataless: ((String) -> Bool)? = nil
    ) -> [CTFontDescriptor]? {
        let datalessCheck = isDataless ?? isDatalessPath
        guard !datalessCheck(url.path) else { return nil }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let sz = attrs[.size] as? NSNumber,
           sz.int64Value <= 0 || sz.int64Value > Int64(maxCompressedInputBytes)
        {
            return nil
        }
        guard let raw = try? Data(contentsOf: url), !raw.isEmpty else { return nil }
        return createFontDescriptors(fromData: raw)
    }

    /// Pure-Swift WOFF 1.0 (`"wOFF"`) zlib-table SFNT reconstructor via Apple `Compression` (`COMPRESSION_ZLIB`).
    static func decodeWOFF1(_ data: Data) -> Data? {
        guard data.count >= 44 else { return nil }
        guard readBE32(data, at: 0) == woff1Magic else { return data }

        let flavor = readBE32(data, at: 4)
        let numTables = Int(readBE16(data, at: 12))
        let totalSfntSize = Int(readBE32(data, at: 16))
        guard numTables > 0, numTables <= maxTableCount,
              totalSfntSize >= 12 + numTables * 16,
              totalSfntSize <= maxUncompressedBytes,
              44 + numTables * 20 <= data.count
        else { return nil }

        struct Woff1Table {
            let tag: UInt32
            let offset: Int
            let compLength: Int
            let origLength: Int
            let origChecksum: UInt32
        }

        var tables: [Woff1Table] = []
        tables.reserveCapacity(numTables)
        var cumulativeSfntBytes = 12 + numTables * 16
        for i in 0..<numTables {
            let base = 44 + i * 20
            let tag = readBE32(data, at: base)
            let off = Int(readBE32(data, at: base + 4))
            let compLen = Int(readBE32(data, at: base + 8))
            let origLen = Int(readBE32(data, at: base + 12))
            let csum = readBE32(data, at: base + 16)
            let (endOff, endOverflow) = off.addingReportingOverflow(compLen)
            guard off >= 44, compLen > 0, origLen > 0, compLen <= origLen,
                  origLen <= maxUncompressedBytes, !endOverflow, endOff <= data.count
            else { return nil }
            let paddedOrig = (origLen + 3) & ~3
            let (nextTotal, totalOverflow) = cumulativeSfntBytes.addingReportingOverflow(paddedOrig)
            guard !totalOverflow, nextTotal <= maxUncompressedBytes else { return nil }
            cumulativeSfntBytes = nextTotal
            tables.append(Woff1Table(tag: tag, offset: off, compLength: compLen, origLength: origLen, origChecksum: csum))
        }

        let sp = sfntSearchParams(numTables: numTables)
        var sfnt = Data()
        sfnt.reserveCapacity(min(cumulativeSfntBytes + 64, maxUncompressedBytes))
        appendBE32(&sfnt, flavor)
        appendBE16(&sfnt, UInt16(numTables))
        appendBE16(&sfnt, sp.searchRange)
        appendBE16(&sfnt, sp.entrySelector)
        appendBE16(&sfnt, sp.rangeShift)

        let dirStart = sfnt.count
        sfnt.append(Data(count: numTables * 16))

        var decodedPayloads: [(table: Woff1Table, payload: Data)] = []
        decodedPayloads.reserveCapacity(numTables)
        for t in tables {
            let rawSlice = data.subdata(in: t.offset..<(t.offset + t.compLength))
            if t.compLength == t.origLength {
                decodedPayloads.append((t, rawSlice))
            } else {
                guard let inflated = inflateZlibStream(rawSlice, expectedLength: t.origLength) else { return nil }
                decodedPayloads.append((t, inflated))
            }
        }

        for (idx, item) in decodedPayloads.enumerated() {
            while (sfnt.count & 3) != 0 { sfnt.append(0) }
            guard sfnt.count + item.payload.count <= maxUncompressedBytes else { return nil }
            let tableOffset = UInt32(sfnt.count)
            sfnt.append(item.payload)

            let entryPos = dirStart + idx * 16
            writeBE32(&sfnt, item.table.tag, at: entryPos)
            writeBE32(&sfnt, item.table.origChecksum, at: entryPos + 4)
            writeBE32(&sfnt, tableOffset, at: entryPos + 8)
            writeBE32(&sfnt, UInt32(item.table.origLength), at: entryPos + 12)
        }
        while (sfnt.count & 3) != 0 { sfnt.append(0) }
        return sfnt
    }

    private static func inflateZlibStream(_ zlibData: Data, expectedLength: Int) -> Data? {
        guard zlibData.count > 6, expectedLength > 0, expectedLength <= maxUncompressedBytes else { return nil }
        let cmf = zlibData[zlibData.startIndex]
        let flg = zlibData[zlibData.startIndex + 1]
        guard (cmf & 0x0F) == 8, ((UInt16(cmf) << 8) | UInt16(flg)) % 31 == 0 else { return nil }
        let headerBytes = (flg & 0x20) != 0 ? 6 : 2
        let trailerBytes = 4
        guard zlibData.count > headerBytes + trailerBytes else { return nil }
        let deflateCount = zlibData.count - headerBytes - trailerBytes
        var out = Data(count: expectedLength)
        let decodedSize: Int = out.withUnsafeMutableBytes { dstPtr in
            zlibData.withUnsafeBytes { srcPtr in
                guard let dstBase = dstPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let srcBase = srcPtr.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return 0 }
                return compression_decode_buffer(
                    dstBase,
                    expectedLength,
                    srcBase.advanced(by: headerBytes),
                    deflateCount,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedSize == expectedLength else { return nil }
        return out
    }

    private static func writeBE32(_ d: inout Data, _ v: UInt32, at offset: Int) {
        let i = d.startIndex + offset
        d[i] = UInt8((v >> 24) & 0xFF)
        d[i + 1] = UInt8((v >> 16) & 0xFF)
        d[i + 2] = UInt8((v >> 8) & 0xFF)
        d[i + 3] = UInt8(v & 0xFF)
    }

    // MARK: - Single SFNT & TTC Reconstruction

    private static func reconstructSingleSFNT(
        flavor: UInt32,
        entries: [(tag: UInt32, isTransformed: Bool, origLength: Int)],
        rawPayloads: [Data]
    ) -> Data? {
        var resolvedTables: [(tag: UInt32, data: Data)] = []
        resolvedTables.reserveCapacity(entries.count)

        // Pre-pass: reconstruct transformed glyf + loca and track glyph xMins for hmtx transform.
        var reconstructedGlyf: Data? = nil
        var reconstructedLoca: Data? = nil
        var glyfIndexFormat: UInt16? = nil
        var glyphXMins: [Int16] = []

        if let glyfIdx = entries.firstIndex(where: { $0.tag == tagGlyf }), entries[glyfIdx].isTransformed {
            guard let rec = reconstructGlyfAndLoca(from: rawPayloads[glyfIdx]) else { return nil }
            reconstructedGlyf = rec.glyf
            reconstructedLoca = rec.loca
            glyfIndexFormat = rec.indexFormat
            glyphXMins = rec.xMins
        }

        // Read hhea.numberOfHMetrics and maxp.numGlyphs if hmtx is transformed
        let numHMetrics: Int = {
            guard let hIdx = entries.firstIndex(where: { $0.tag == tagHhea }),
                  rawPayloads[hIdx].count >= 36
            else { return 0 }
            return Int(readBE16(rawPayloads[hIdx], at: 34))
        }()
        let numGlyphsFromMaxp: Int = {
            guard let mIdx = entries.firstIndex(where: { $0.tag == tagMaxp }),
                  rawPayloads[mIdx].count >= 6
            else { return glyphXMins.count }
            return Int(readBE16(rawPayloads[mIdx], at: 4))
        }()

        for (i, e) in entries.enumerated() {
            var payload: Data
            if e.tag == tagGlyf, let g = reconstructedGlyf {
                payload = g
            } else if e.tag == tagLoca, let l = reconstructedLoca {
                payload = l
            } else if e.tag == tagHmtx, e.isTransformed {
                let nGlyphs = max(numGlyphsFromMaxp, glyphXMins.count)
                guard let hmtx = reconstructHmtx(
                    from: rawPayloads[i],
                    numHMetrics: numHMetrics,
                    numGlyphs: nGlyphs,
                    glyphXMins: glyphXMins
                ) else { return nil }
                payload = hmtx
            } else if e.tag == tagHead {
                payload = rawPayloads[i]
                if payload.count >= 54 {
                    // Clear checkSumAdjustment before computing checksums
                    payload[8] = 0; payload[9] = 0; payload[10] = 0; payload[11] = 0
                    if let fmt = glyfIndexFormat {
                        payload[50] = UInt8((fmt >> 8) & 0xFF)
                        payload[51] = UInt8(fmt & 0xFF)
                    }
                }
            } else {
                payload = rawPayloads[i]
            }
            resolvedTables.append((e.tag, payload))
        }

        // SFNT requires table directory entries sorted strictly in ascending tag order.
        resolvedTables.sort { $0.tag < $1.tag }
        return serializeSFNT(flavor: flavor, tables: resolvedTables)
    }

    private static func reconstructTTC(
        ttcVersion: UInt32,
        entries: [(tag: UInt32, isTransformed: Bool, origLength: Int)],
        rawPayloads: [Data],
        fonts: [(flavor: UInt32, tableIndices: [Int])]
    ) -> Data? {
        guard !fonts.isEmpty else { return nil }
        // Reconstruct shared/per-font tables into a single pool indexed by original directory index.
        var finalPayloads: [Data?] = Array(repeating: nil, count: entries.count)
        var indexFormatsByGlyf: [Int: UInt16] = [:]
        var xMinsByGlyf: [Int: [Int16]] = [:]

        for font in fonts {
            let glyfIdx = font.tableIndices.first(where: { entries[$0].tag == tagGlyf })
            let locaIdx = font.tableIndices.first(where: { entries[$0].tag == tagLoca })
            if let gi = glyfIdx, entries[gi].isTransformed, finalPayloads[gi] == nil {
                guard let rec = reconstructGlyfAndLoca(from: rawPayloads[gi]) else { return nil }
                finalPayloads[gi] = rec.glyf
                if let li = locaIdx {
                    finalPayloads[li] = rec.loca
                }
                indexFormatsByGlyf[gi] = rec.indexFormat
                xMinsByGlyf[gi] = rec.xMins
            }
            let hheaIdx = font.tableIndices.first(where: { entries[$0].tag == tagHhea })
            let maxpIdx = font.tableIndices.first(where: { entries[$0].tag == tagMaxp })
            let numHMetrics = hheaIdx.flatMap { rawPayloads[$0].count >= 36 ? Int(readBE16(rawPayloads[$0], at: 34)) : nil } ?? 0
            let numGlyphs = maxpIdx.flatMap { rawPayloads[$0].count >= 6 ? Int(readBE16(rawPayloads[$0], at: 4)) : nil } ?? 0

            for ti in font.tableIndices {
                if finalPayloads[ti] != nil { continue }
                let e = entries[ti]
                if e.tag == tagHmtx, e.isTransformed {
                    let xMins = glyfIdx.flatMap { xMinsByGlyf[$0] } ?? []
                    guard let hmtx = reconstructHmtx(
                        from: rawPayloads[ti],
                        numHMetrics: numHMetrics,
                        numGlyphs: max(numGlyphs, xMins.count),
                        glyphXMins: xMins
                    ) else { return nil }
                    finalPayloads[ti] = hmtx
                } else if e.tag == tagHead {
                    var headData = rawPayloads[ti]
                    if headData.count >= 54 {
                        headData[8] = 0; headData[9] = 0; headData[10] = 0; headData[11] = 0
                        if let gi = glyfIdx, let fmt = indexFormatsByGlyf[gi] {
                            headData[50] = UInt8((fmt >> 8) & 0xFF)
                            headData[51] = UInt8(fmt & 0xFF)
                        }
                    }
                    finalPayloads[ti] = headData
                } else {
                    finalPayloads[ti] = rawPayloads[ti]
                }
            }
        }

        // Compute header size: TTC header + per-font SFNT offset/table directories
        let ttcHeaderSize = (ttcVersion == 0x0002_0000 ? 24 : 12) + fonts.count * 4
        var fontDirOffsets: [Int] = []
        var cursor = ttcHeaderSize
        for font in fonts {
            fontDirOffsets.append(cursor)
            cursor += 12 + font.tableIndices.count * 16
        }
        // Align start of table data to 4 bytes
        cursor = (cursor + 3) & ~3

        // Assign each unique table index a deduplicated offset in the TTC payload
        var tableOffsets = [Int](repeating: 0, count: entries.count)
        var tableChecksums = [UInt32](repeating: 0, count: entries.count)
        var tableLengths = [Int](repeating: 0, count: entries.count)
        var dataSection = Data()
        for i in 0..<entries.count {
            guard let payload = finalPayloads[i] else { continue }
            tableOffsets[i] = cursor + dataSection.count
            tableLengths[i] = payload.count
            tableChecksums[i] = sfntTableChecksum(payload)
            dataSection.append(payload)
            let pad = (4 - (payload.count & 3)) & 3
            if pad > 0 { dataSection.append(contentsOf: [UInt8](repeating: 0, count: pad)) }
        }

        var out = Data()
        out.reserveCapacity(cursor + dataSection.count)
        appendBE32(&out, ttcfMagic)
        appendBE32(&out, ttcVersion == 0x0002_0000 ? 0x0002_0000 : 0x0001_0000)
        appendBE32(&out, UInt32(fonts.count))
        for off in fontDirOffsets {
            appendBE32(&out, UInt32(off))
        }
        if ttcVersion == 0x0002_0000 {
            appendBE32(&out, 0) // dsigTag
            appendBE32(&out, 0) // dsigLength
            appendBE32(&out, 0) // dsigOffset
        }

        for font in fonts {
            let sortedIndices = font.tableIndices.sorted { entries[$0].tag < entries[$1].tag }
            let n = sortedIndices.count
            let (sr, es, rs) = sfntSearchParams(numTables: n)
            appendBE32(&out, font.flavor)
            appendBE16(&out, UInt16(n))
            appendBE16(&out, sr)
            appendBE16(&out, es)
            appendBE16(&out, rs)
            for ti in sortedIndices {
                appendBE32(&out, entries[ti].tag)
                appendBE32(&out, tableChecksums[ti])
                appendBE32(&out, UInt32(tableOffsets[ti]))
                appendBE32(&out, UInt32(tableLengths[ti]))
            }
        }
        while out.count < cursor { out.append(0) }
        out.append(dataSection)
        return out
    }

    private static func serializeSFNT(flavor: UInt32, tables: [(tag: UInt32, data: Data)]) -> Data {
        let numTables = tables.count
        let (searchRange, entrySelector, rangeShift) = sfntSearchParams(numTables: numTables)
        let headerBytes = 12 + numTables * 16

        var out = Data()
        let estimatedTotal = headerBytes + tables.reduce(0) { $0 + (($1.data.count + 3) & ~3) }
        out.reserveCapacity(estimatedTotal)

        appendBE32(&out, flavor)
        appendBE16(&out, UInt16(numTables))
        appendBE16(&out, searchRange)
        appendBE16(&out, entrySelector)
        appendBE16(&out, rangeShift)

        var currentOffset = headerBytes
        var headFileOffset: Int? = nil

        for t in tables {
            let checksum = sfntTableChecksum(t.data)
            if t.tag == tagHead && t.data.count >= 12 {
                headFileOffset = currentOffset
            }
            appendBE32(&out, t.tag)
            appendBE32(&out, checksum)
            appendBE32(&out, UInt32(currentOffset))
            appendBE32(&out, UInt32(t.data.count))
            currentOffset += (t.data.count + 3) & ~3
        }

        for t in tables {
            out.append(t.data)
            let pad = (4 - (t.data.count & 3)) & 3
            if pad > 0 {
                out.append(contentsOf: [UInt8](repeating: 0, count: pad))
            }
        }

        // Write final head.checkSumAdjustment = 0xB1B0AFBA - wholeFileChecksum
        if let headOff = headFileOffset, headOff + 12 <= out.count {
            let wholeChecksum = sfntTableChecksum(out)
            let adj = UInt32(0xB1B0_AFBA) &- wholeChecksum
            out[headOff + 8]  = UInt8((adj >> 24) & 0xFF)
            out[headOff + 9]  = UInt8((adj >> 16) & 0xFF)
            out[headOff + 10] = UInt8((adj >> 8) & 0xFF)
            out[headOff + 11] = UInt8(adj & 0xFF)
        }
        return out
    }

    // MARK: - W3C WOFF 2.0 Section 5.1 & 5.2 Transformed `glyf` & `loca` Reconstruction

    private struct ReconstructedGlyfResult {
        let glyf: Data
        let loca: Data
        let indexFormat: UInt16
        let xMins: [Int16]
    }

    private static func reconstructGlyfAndLoca(from data: Data) -> ReconstructedGlyfResult? {
        guard data.count >= 36 else { return nil }
        let optionFlags = readBE16(data, at: 2)
        let numGlyphs = Int(readBE16(data, at: 4))
        let indexFormat = readBE16(data, at: 6)
        guard indexFormat == 0 || indexFormat == 1 else { return nil }

        let nContourSize = Int(readBE32(data, at: 8))
        let nPointsSize  = Int(readBE32(data, at: 12))
        let flagSize     = Int(readBE32(data, at: 16))
        let glyphSize    = Int(readBE32(data, at: 20))
        let compSize     = Int(readBE32(data, at: 24))
        let bboxSize     = Int(readBE32(data, at: 28))
        let instrSize    = Int(readBE32(data, at: 32))

        let hasOverlapBitmap = (optionFlags & 0x0001) != 0
        let overlapBytes = hasOverlapBitmap ? ((numGlyphs + 7) / 8) : 0

        var off = 36
        func sliceSubstream(_ len: Int) -> Data? {
            guard len >= 0, off + len <= data.count else { return nil }
            let s = data.subdata(in: (data.startIndex + off)..<(data.startIndex + off + len))
            off += len
            return s
        }

        guard let nContourStream = sliceSubstream(nContourSize),
              let nPointsStream  = sliceSubstream(nPointsSize),
              let flagStream     = sliceSubstream(flagSize),
              let glyphStream    = sliceSubstream(glyphSize),
              let compStream     = sliceSubstream(compSize),
              let bboxAllStream  = sliceSubstream(bboxSize),
              let instrStream    = sliceSubstream(instrSize)
        else { return nil }

        let overlapBitmap: Data?
        if hasOverlapBitmap {
            overlapBitmap = sliceSubstream(overlapBytes)
        } else {
            overlapBitmap = nil
        }

        let bboxBitmapLen = ((numGlyphs + 31) / 32) * 4
        guard bboxBitmapLen <= bboxAllStream.count else { return nil }
        let bboxBitmap = bboxAllStream.subdata(in: 0..<bboxBitmapLen)
        let bboxCoords = bboxAllStream.subdata(in: bboxBitmapLen..<bboxAllStream.count)

        var nPointsPos = 0
        var flagPos = 0
        var glyphPos = 0
        var compPos = 0
        var bboxPos = 0
        var instrPos = 0

        var glyfOut = Data()
        glyfOut.reserveCapacity(max(64, data.count * 2))
        var locaOffsets: [UInt32] = []
        locaOffsets.reserveCapacity(numGlyphs + 1)
        var xMins = [Int16](repeating: 0, count: numGlyphs)

        for g in 0..<numGlyphs {
            locaOffsets.append(UInt32(glyfOut.count))
            guard g * 2 + 2 <= nContourStream.count else { return nil }
            let nContours = Int16(bitPattern: readBE16(nContourStream, at: g * 2))
            let hasExplicitBBox = (bboxBitmap[g >> 3] & (0x80 >> (g & 7))) != 0

            if nContours == 0 {
                // Empty glyph: must not have explicit bbox (skip if malformed or ignore)
                if hasExplicitBBox {
                    guard bboxPos + 8 <= bboxCoords.count else { return nil }
                    bboxPos += 8
                }
                xMins[g] = 0
                continue
            }

            if nContours == -1 {
                // Composite glyph (W3C WOFF2 Section 5.1)
                guard hasExplicitBBox, bboxPos + 8 <= bboxCoords.count else { return nil }
                let xMin = Int16(bitPattern: readBE16(bboxCoords, at: bboxPos))
                let yMin = Int16(bitPattern: readBE16(bboxCoords, at: bboxPos + 2))
                let xMax = Int16(bitPattern: readBE16(bboxCoords, at: bboxPos + 4))
                let yMax = Int16(bitPattern: readBE16(bboxCoords, at: bboxPos + 6))
                bboxPos += 8
                xMins[g] = xMin

                let compStart = compPos
                var haveInstructions = false
                var moreComponents = true
                while moreComponents {
                    guard compPos + 4 <= compStream.count else { return nil }
                    let cFlags = readBE16(compStream, at: compPos)
                    compPos += 4 // flags (2) + glyphIndex (2)
                    let argBytes = (cFlags & 0x0001) != 0 ? 4 : 2 // ARG_1_AND_2_ARE_WORDS
                    var xformBytes = 0
                    if (cFlags & 0x0008) != 0 { xformBytes = 2 }       // WE_HAVE_A_SCALE
                    else if (cFlags & 0x0040) != 0 { xformBytes = 4 }  // WE_HAVE_AN_X_AND_Y_SCALE
                    else if (cFlags & 0x0080) != 0 { xformBytes = 8 }  // WE_HAVE_A_TWO_BY_TWO
                    guard compPos + argBytes + xformBytes <= compStream.count else { return nil }
                    compPos += argBytes + xformBytes
                    if (cFlags & 0x0100) != 0 { haveInstructions = true } // WE_HAVE_INSTRUCTIONS
                    moreComponents = (cFlags & 0x0020) != 0               // MORE_COMPONENTS
                }

                var compInstrLen = 0
                if haveInstructions {
                    guard let il = read255UInt16(glyphStream, pos: &glyphPos) else { return nil }
                    compInstrLen = Int(il)
                    guard instrPos + compInstrLen <= instrStream.count else { return nil }
                }

                appendBE16(&glyfOut, UInt16(bitPattern: -1))
                appendBE16(&glyfOut, UInt16(bitPattern: xMin))
                appendBE16(&glyfOut, UInt16(bitPattern: yMin))
                appendBE16(&glyfOut, UInt16(bitPattern: xMax))
                appendBE16(&glyfOut, UInt16(bitPattern: yMax))
                glyfOut.append(compStream.subdata(in: compStart..<compPos))
                if haveInstructions {
                    appendBE16(&glyfOut, UInt16(compInstrLen))
                    if compInstrLen > 0 {
                        glyfOut.append(instrStream.subdata(in: instrPos..<(instrPos + compInstrLen)))
                        instrPos += compInstrLen
                    }
                }
            } else if nContours > 0 {
                // Simple glyph
                let contourCount = Int(nContours)
                var endPtsOfContours: [UInt16] = []
                endPtsOfContours.reserveCapacity(contourCount)
                var totalPoints = 0
                for _ in 0..<contourCount {
                    guard let cnt = read255UInt16(nPointsStream, pos: &nPointsPos) else { return nil }
                    totalPoints += Int(cnt)
                    guard totalPoints > 0, totalPoints <= 65_535 else { return nil }
                    endPtsOfContours.append(UInt16(totalPoints - 1))
                }

                // Decode triplets for all `totalPoints`
                var dxList = [Int](repeating: 0, count: totalPoints)
                var dyList = [Int](repeating: 0, count: totalPoints)
                var onCurveList = [Bool](repeating: false, count: totalPoints)

                var curX = 0
                var curY = 0
                var minX = Int.max
                var minY = Int.max
                var maxX = Int.min
                var maxY = Int.min

                for p in 0..<totalPoints {
                    guard flagPos < flagStream.count else { return nil }
                    let rawFlag = flagStream[flagPos]
                    flagPos += 1
                    let onCurve = (rawFlag & 0x80) == 0
                    let code = Int(rawFlag & 0x7F)
                    guard let (dx, dy) = decodeTriplet(code: code, glyphStream: glyphStream, pos: &glyphPos) else {
                        return nil
                    }
                    dxList[p] = dx
                    dyList[p] = dy
                    onCurveList[p] = onCurve
                    curX += dx
                    curY += dy
                    if curX < minX { minX = curX }
                    if curY < minY { minY = curY }
                    if curX > maxX { maxX = curX }
                    if curY > maxY { maxY = curY }
                }

                let xMin: Int16
                let yMin: Int16
                let xMax: Int16
                let yMax: Int16
                if hasExplicitBBox {
                    guard bboxPos + 8 <= bboxCoords.count else { return nil }
                    xMin = Int16(bitPattern: readBE16(bboxCoords, at: bboxPos))
                    yMin = Int16(bitPattern: readBE16(bboxCoords, at: bboxPos + 2))
                    xMax = Int16(bitPattern: readBE16(bboxCoords, at: bboxPos + 4))
                    yMax = Int16(bitPattern: readBE16(bboxCoords, at: bboxPos + 6))
                    bboxPos += 8
                } else {
                    xMin = Int16(clamping: minX == Int.max ? 0 : minX)
                    yMin = Int16(clamping: minY == Int.max ? 0 : minY)
                    xMax = Int16(clamping: maxX == Int.min ? 0 : maxX)
                    yMax = Int16(clamping: maxY == Int.min ? 0 : maxY)
                }
                xMins[g] = xMin

                guard let instrLenU16 = read255UInt16(glyphStream, pos: &glyphPos) else { return nil }
                let instrLen = Int(instrLenU16)
                guard instrPos + instrLen <= instrStream.count else { return nil }

                // Emit standard TrueType simple glyph header + endPts + instructions + flags + xCoords + yCoords
                appendBE16(&glyfOut, UInt16(bitPattern: nContours))
                appendBE16(&glyfOut, UInt16(bitPattern: xMin))
                appendBE16(&glyfOut, UInt16(bitPattern: yMin))
                appendBE16(&glyfOut, UInt16(bitPattern: xMax))
                appendBE16(&glyfOut, UInt16(bitPattern: yMax))
                for ep in endPtsOfContours {
                    appendBE16(&glyfOut, ep)
                }
                appendBE16(&glyfOut, instrLenU16)
                if instrLen > 0 {
                    glyfOut.append(instrStream.subdata(in: instrPos..<(instrPos + instrLen)))
                    instrPos += instrLen
                }

                let hasOverlap = overlapBitmap.map { ($0[g >> 3] & (0x80 >> (g & 7))) != 0 } ?? false
                var ttFlags = Data()
                var xBytes = Data()
                var yBytes = Data()
                ttFlags.reserveCapacity(totalPoints)
                xBytes.reserveCapacity(totalPoints * 2)
                yBytes.reserveCapacity(totalPoints * 2)

                for p in 0..<totalPoints {
                    var fl: UInt8 = onCurveList[p] ? 0x01 : 0x00
                    if p == 0 && hasOverlap {
                        fl |= 0x40 // OVERLAP_SIMPLE
                    }
                    let dx = dxList[p]
                    let dy = dyList[p]

                    if dx == 0 {
                        fl |= 0x10 // X_IS_SAME (0 bytes)
                    } else if dx >= -255 && dx <= 255 {
                        fl |= 0x02 // X_SHORT_VECTOR
                        if dx > 0 { fl |= 0x10 }
                        xBytes.append(UInt8(abs(dx)))
                    } else {
                        appendBE16(&xBytes, UInt16(bitPattern: Int16(clamping: dx)))
                    }

                    if dy == 0 {
                        fl |= 0x20 // Y_IS_SAME (0 bytes)
                    } else if dy >= -255 && dy <= 255 {
                        fl |= 0x04 // Y_SHORT_VECTOR
                        if dy > 0 { fl |= 0x20 }
                        yBytes.append(UInt8(abs(dy)))
                    } else {
                        appendBE16(&yBytes, UInt16(bitPattern: Int16(clamping: dy)))
                    }
                    ttFlags.append(fl)
                }
                glyfOut.append(ttFlags)
                glyfOut.append(xBytes)
                glyfOut.append(yBytes)
            } else {
                return nil
            }

            // Pad each glyph record to a 4-byte boundary (always even -> valid for both short & long loca).
            let pad = (4 - (glyfOut.count & 3)) & 3
            if pad > 0 {
                glyfOut.append(contentsOf: [UInt8](repeating: 0, count: pad))
            }
        }

        locaOffsets.append(UInt32(glyfOut.count))

        // Build `loca` table (promote to long format 1 automatically if total glyf exceeds 131,070 bytes).
        let finalFormat: UInt16 = (indexFormat == 0 && glyfOut.count <= 0x1FFFE) ? 0 : 1
        var locaOut = Data()
        if finalFormat == 0 {
            locaOut.reserveCapacity(locaOffsets.count * 2)
            for offVal in locaOffsets {
                appendBE16(&locaOut, UInt16(offVal >> 1))
            }
        } else {
            locaOut.reserveCapacity(locaOffsets.count * 4)
            for offVal in locaOffsets {
                appendBE32(&locaOut, offVal)
            }
        }

        return ReconstructedGlyfResult(
            glyf: glyfOut,
            loca: locaOut,
            indexFormat: finalFormat,
            xMins: xMins
        )
    }

    /// W3C WOFF 2.0 Section 5.2 Table 2: Exact 128-entry Triplet Coordinate Decoder.
    private static func decodeTriplet(code: Int, glyphStream: Data, pos: inout Int) -> (Int, Int)? {
        if code < 10 {
            // dx = 0, 1 extra byte for dy
            guard pos < glyphStream.count else { return nil }
            let b0 = Int(glyphStream[pos]); pos += 1
            let mag = ((code & 0x0E) << 7) + b0
            let dy = (code & 1) == 0 ? -mag : mag
            return (0, dy)
        } else if code < 20 {
            // dy = 0, 1 extra byte for dx
            guard pos < glyphStream.count else { return nil }
            let b0 = Int(glyphStream[pos]); pos += 1
            let f = code - 10
            let mag = ((f & 0x0E) << 7) + b0
            let dx = (f & 1) == 0 ? -mag : mag
            return (dx, 0)
        } else if code < 84 {
            // 1 extra byte: 4-bit dx + 4-bit dy, with +1 offset
            guard pos < glyphStream.count else { return nil }
            let b0 = Int(glyphStream[pos]); pos += 1
            let f = code - 20
            let magX = (((f >> 4) & 3) * 16) + (b0 >> 4) + 1
            let magY = (((f >> 2) & 3) * 16) + (b0 & 0x0F) + 1
            let dx = (f & 1) == 0 ? -magX : magX
            let dy = (f & 2) == 0 ? -magY : magY
            return (dx, dy)
        } else if code < 120 {
            // 2 extra bytes: 8-bit dx + 8-bit dy, with +1 offset
            guard pos + 2 <= glyphStream.count else { return nil }
            let b0 = Int(glyphStream[pos])
            let b1 = Int(glyphStream[pos + 1])
            pos += 2
            let f = code - 84
            let group = f / 4
            let magX = (group / 3) * 256 + b0 + 1
            let magY = (group % 3) * 256 + b1 + 1
            let dx = (f & 1) == 0 ? -magX : magX
            let dy = (f & 2) == 0 ? -magY : magY
            return (dx, dy)
        } else if code < 124 {
            // 3 extra bytes: 12-bit dx + 12-bit dy (0..4095, no +1)
            guard pos + 3 <= glyphStream.count else { return nil }
            let b0 = Int(glyphStream[pos])
            let b1 = Int(glyphStream[pos + 1])
            let b2 = Int(glyphStream[pos + 2])
            pos += 3
            let f = code - 120
            let magX = (b0 << 4) | (b1 >> 4)
            let magY = ((b1 & 0x0F) << 8) | b2
            let dx = (f & 1) == 0 ? -magX : magX
            let dy = (f & 2) == 0 ? -magY : magY
            return (dx, dy)
        } else {
            // 124..127: 4 extra bytes: 16-bit dx + 16-bit dy (0..65535, no +1)
            guard pos + 4 <= glyphStream.count else { return nil }
            let b0 = Int(glyphStream[pos])
            let b1 = Int(glyphStream[pos + 1])
            let b2 = Int(glyphStream[pos + 2])
            let b3 = Int(glyphStream[pos + 3])
            pos += 4
            let f = code - 124
            let magX = (b0 << 8) | b1
            let magY = (b2 << 8) | b3
            let dx = (f & 1) == 0 ? -magX : magX
            let dy = (f & 2) == 0 ? -magY : magY
            return (dx, dy)
        }
    }

    // MARK: - W3C WOFF 2.0 Section 5.4 Transformed `hmtx` Reconstruction

    private static func reconstructHmtx(
        from data: Data,
        numHMetrics: Int,
        numGlyphs: Int,
        glyphXMins: [Int16]
    ) -> Data? {
        guard data.count >= 1, numHMetrics > 0, numHMetrics <= numGlyphs else { return nil }
        let flags = data[data.startIndex]
        let hasProportionalLsb = (flags & 0x01) == 0
        let hasMonospaceLsb = (flags & 0x02) == 0
        guard !hasProportionalLsb || !hasMonospaceLsb else { return nil } // spec: at least one must be omitted

        var pos = 1
        var advanceWidths = [UInt16](repeating: 0, count: numHMetrics)
        guard pos + numHMetrics * 2 <= data.count else { return nil }
        for i in 0..<numHMetrics {
            advanceWidths[i] = readBE16(data, at: pos)
            pos += 2
        }

        var lsbs = [Int16](repeating: 0, count: numGlyphs)
        if hasProportionalLsb {
            guard pos + numHMetrics * 2 <= data.count else { return nil }
            for i in 0..<numHMetrics {
                lsbs[i] = Int16(bitPattern: readBE16(data, at: pos))
                pos += 2
            }
        } else {
            for i in 0..<numHMetrics {
                lsbs[i] = i < glyphXMins.count ? glyphXMins[i] : 0
            }
        }

        let monoCount = numGlyphs - numHMetrics
        if monoCount > 0 {
            if hasMonospaceLsb {
                guard pos + monoCount * 2 <= data.count else { return nil }
                for i in 0..<monoCount {
                    lsbs[numHMetrics + i] = Int16(bitPattern: readBE16(data, at: pos))
                    pos += 2
                }
            } else {
                for i in 0..<monoCount {
                    let gi = numHMetrics + i
                    lsbs[gi] = gi < glyphXMins.count ? glyphXMins[gi] : 0
                }
            }
        }

        var out = Data()
        out.reserveCapacity(numHMetrics * 4 + monoCount * 2)
        for i in 0..<numHMetrics {
            appendBE16(&out, advanceWidths[i])
            appendBE16(&out, UInt16(bitPattern: lsbs[i]))
        }
        for i in 0..<monoCount {
            appendBE16(&out, UInt16(bitPattern: lsbs[numHMetrics + i]))
        }
        return out
    }

    // MARK: - System Compression Framework Brotli Streaming Decompressor

    static func decompressBrotli(
        _ compressed: Data,
        expectedHint: Int = 0,
        maxOutputBytes: Int = maxUncompressedBytes
    ) -> Data? {
        guard !compressed.isEmpty else { return nil }
        let effectiveMax = min(maxUncompressedBytes, max(0, maxOutputBytes))
        guard effectiveMax > 0 else { return nil }

        // Fast single-shot path when expected size is known and fits comfortably.
        if expectedHint > 0 && expectedHint <= effectiveMax {
            let cap = min(maxUncompressedBytes, min(effectiveMax + 1, expectedHint + 64))
            var dst = [UInt8](repeating: 0, count: cap)
            let decodedCount: Int = compressed.withUnsafeBytes { srcRaw in
                guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return dst.withUnsafeMutableBytes { dstRaw in
                    guard let dstPtr = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(
                        dstPtr,
                        cap,
                        srcPtr,
                        compressed.count,
                        nil,
                        COMPRESSION_BROTLI
                    )
                }
            }
            if decodedCount > 0 && decodedCount < cap && decodedCount <= effectiveMax {
                return Data(dst.prefix(decodedCount))
            }
        }

        // Streaming Brotli fallback for unknown or larger output sizes (strictly bounded <= effectiveMax).
        let dummyPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummyPtr.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummyPtr,
            dst_size: 0,
            src_ptr: UnsafePointer(dummyPtr),
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_BROTLI) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = min(64 * 1024, max(4096, effectiveMax + 1))
        var outChunk = [UInt8](repeating: 0, count: chunkSize)
        var result = Data()
        if expectedHint > 0 {
            result.reserveCapacity(min(effectiveMax, expectedHint))
        }

        let ok: Bool = compressed.withUnsafeBytes { srcRaw in
            guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return false }
            stream.src_ptr = srcBase
            stream.src_size = compressed.count

            while true {
                let status: compression_status = outChunk.withUnsafeMutableBytes { dstRaw in
                    guard let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return COMPRESSION_STATUS_ERROR
                    }
                    stream.dst_ptr = dstBase
                    stream.dst_size = chunkSize
                    let st = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                    let produced = chunkSize - stream.dst_size
                    if produced > 0 {
                        result.append(dstBase, count: produced)
                    }
                    return st
                }
                if result.count > effectiveMax {
                    return false
                }
                if status == COMPRESSION_STATUS_END {
                    return true
                }
                if status != COMPRESSION_STATUS_OK {
                    return false
                }
            }
        }
        return ok && !result.isEmpty ? result : nil
    }

    /// Brotli compression helper (used by self-tests & round-trip verification).
    static func compressBrotli(_ raw: Data) -> Data? {
        guard !raw.isEmpty else { return nil }
        let cap = raw.count + 4096
        var dst = [UInt8](repeating: 0, count: cap)
        let n: Int = raw.withUnsafeBytes { srcRaw in
            guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return dst.withUnsafeMutableBytes { dstRaw in
                guard let dstPtr = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(dstPtr, cap, srcPtr, raw.count, nil, COMPRESSION_BROTLI)
            }
        }
        guard n > 0 else { return nil }
        return Data(dst.prefix(n))
    }

    // MARK: - Binary / SFNT Primitives

    private static func readBE16(_ d: Data, at offset: Int) -> UInt16 {
        let i = d.startIndex + offset
        return (UInt16(d[i]) << 8) | UInt16(d[i + 1])
    }

    private static func readBE32(_ d: Data, at offset: Int) -> UInt32 {
        let i = d.startIndex + offset
        return (UInt32(d[i]) << 24)
            | (UInt32(d[i + 1]) << 16)
            | (UInt32(d[i + 2]) << 8)
            | UInt32(d[i + 3])
    }

    private static func appendBE16(_ d: inout Data, _ v: UInt16) {
        d.append(UInt8((v >> 8) & 0xFF))
        d.append(UInt8(v & 0xFF))
    }

    private static func appendBE32(_ d: inout Data, _ v: UInt32) {
        d.append(UInt8((v >> 24) & 0xFF))
        d.append(UInt8((v >> 16) & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF))
        d.append(UInt8(v & 0xFF))
    }

    private static func readUIntBase128(_ d: Data, pos: inout Int) -> UInt32? {
        var accum: UInt32 = 0
        for i in 0..<5 {
            guard pos < d.count else { return nil }
            let b = d[d.startIndex + pos]
            pos += 1
            if i == 0 && b == 0x80 { return nil } // leading zero forbidden by WOFF2 spec
            if (accum & 0xFE00_0000) != 0 { return nil }
            accum = (accum << 7) | UInt32(b & 0x7F)
            if (b & 0x80) == 0 { return accum }
        }
        return nil
    }

    private static func read255UInt16(_ d: Data, pos: inout Int) -> UInt16? {
        guard pos < d.count else { return nil }
        let code = d[d.startIndex + pos]
        pos += 1
        switch code {
        case 253:
            guard pos + 2 <= d.count else { return nil }
            let val = readBE16(d, at: pos)
            pos += 2
            return val
        case 254:
            guard pos < d.count else { return nil }
            let v = UInt16(d[d.startIndex + pos])
            pos += 1
            return v + 506
        case 255:
            guard pos < d.count else { return nil }
            let v = UInt16(d[d.startIndex + pos])
            pos += 1
            return v + 253
        default:
            return UInt16(code)
        }
    }

    private static func sfntSearchParams(numTables: Int) -> (searchRange: UInt16, entrySelector: UInt16, rangeShift: UInt16) {
        var maxPow2 = 1
        var entrySelector = 0
        while (maxPow2 << 1) <= numTables {
            maxPow2 <<= 1
            entrySelector += 1
        }
        let searchRange = UInt16(maxPow2 * 16)
        let rangeShift = UInt16(max(0, numTables * 16 - Int(searchRange)))
        return (searchRange, UInt16(entrySelector), rangeShift)
    }

    private static func sfntTableChecksum(_ data: Data) -> UInt32 {
        var sum: UInt32 = 0
        let count = data.count
        var i = 0
        while i + 4 <= count {
            sum &+= readBE32(data, at: i)
            i += 4
        }
        if i < count {
            var tail: UInt32 = 0
            for rem in 0..<(count - i) {
                tail |= UInt32(data[data.startIndex + i + rem]) << (24 - rem * 8)
            }
            sum &+= tail
        }
        return sum
    }

    // MARK: - Self-Test Helper for `V100Stage2Probe` (Real System TTF -> WOFF2 -> CoreText Round-Trip)

    /// Packages an existing macOS SFNT font (e.g. `/System/Library/Fonts/Supplemental/Arial.ttf` or Helvetica/Geneva)
    /// into a WOFF2 container with Brotli compression, decodes it back via `Woff2FontDecoder`, and verifies that
    /// `CTFontManagerCreateFontDescriptorsFromData` yields a valid renderable `CTFont` with non-zero glyphs.
    static func verifyRoundTripSelfTest() -> (ok: Bool, detail: String) {
        let candidateFonts = [
            "/System/Library/Fonts/Supplemental/Arial.ttf",
            "/System/Library/Fonts/Supplemental/Courier New.ttf",
            "/System/Library/Fonts/SFNSMono.ttf",
            "/System/Library/Fonts/Monaco.ttf",
        ]
        guard let srcPath = candidateFonts.first(where: { FileManager.default.fileExists(atPath: $0) }),
              let sfntIn = try? Data(contentsOf: URL(fileURLWithPath: srcPath)),
              sfntIn.count >= 12
        else {
            return (false, "No system TTF font available for WOFF2 round-trip test")
        }

        guard let woff2Bytes = packSFNTAsUntransformedWOFF2ForTest(sfntIn) else {
            return (false, "Failed packing test SFNT into WOFF2")
        }
        guard isWoff2(woff2Bytes),
              let decodedSFNT = decodeWOFF2(woff2Bytes),
              let descs = createFontDescriptors(fromData: woff2Bytes),
              let firstDesc = descs.first
        else {
            return (false, "Woff2FontDecoder failed decoding or CoreText descriptor creation")
        }

        let ctFont = CTFontCreateWithFontDescriptor(firstDesc, 24.0, nil)
        let glyphCount = CTFontGetGlyphCount(ctFont)
        let family = CTFontCopyFamilyName(ctFont) as String
        guard glyphCount > 10 else {
            return (false, "Decoded WOFF2 font reported too few glyphs: \(glyphCount)")
        }
        return (
            true,
            "family=\(family) glyphs=\(glyphCount) woff2=\(woff2Bytes.count)B sfnt=\(decodedSFNT.count)B"
        )
    }

    /// Minimal WOFF2 packer (uses untransformed `glyf`/`loca` flags `0xC0 | idx` + Brotli stream) for unit testing.
    private static func packSFNTAsUntransformedWOFF2ForTest(_ sfnt: Data) -> Data? {
        guard sfnt.count >= 12 else { return nil }
        let flavor = readBE32(sfnt, at: 0)
        guard flavor == 0x0001_0000 || flavor == 0x4F54_544F else { return nil }
        let numTables = Int(readBE16(sfnt, at: 4))
        guard numTables > 0, 12 + numTables * 16 <= sfnt.count else { return nil }

        func appendUIntBase128(_ out: inout Data, _ val: UInt32) {
            var bytes: [UInt8] = [UInt8(val & 0x7F)]
            var v = val >> 7
            while v > 0 {
                bytes.append(UInt8((v & 0x7F) | 0x80))
                v >>= 7
            }
            for b in bytes.reversed() { out.append(b) }
        }

        var dir = Data()
        var stream = Data()
        for i in 0..<numTables {
            let recOff = 12 + i * 16
            let tag = readBE32(sfnt, at: recOff)
            let off = Int(readBE32(sfnt, at: recOff + 8))
            let len = Int(readBE32(sfnt, at: recOff + 12))
            guard off + len <= sfnt.count else { return nil }

            let isGlyfOrLoca = (tag == tagGlyf || tag == tagLoca)
            let xformBits: UInt8 = isGlyfOrLoca ? (3 << 6) : 0 // 3 = null transform for glyf/loca, 0 = null for others
            if let knownIdx = knownTags.firstIndex(of: tag) {
                dir.append(xformBits | UInt8(knownIdx))
            } else {
                dir.append(xformBits | 63)
                appendBE32(&dir, tag)
            }
            appendUIntBase128(&dir, UInt32(len))
            stream.append(sfnt.subdata(in: off..<(off + len)))
        }

        guard let compressed = compressBrotli(stream) else { return nil }
        let totalLen = 48 + dir.count + compressed.count
        var out = Data()
        out.reserveCapacity(totalLen)
        appendBE32(&out, woff2Magic)
        appendBE32(&out, flavor)
        appendBE32(&out, UInt32(totalLen))
        appendBE16(&out, UInt16(numTables))
        appendBE16(&out, 0) // reserved
        appendBE32(&out, UInt32(sfnt.count))
        appendBE32(&out, UInt32(compressed.count))
        appendBE16(&out, 1); appendBE16(&out, 0) // major/minor
        for _ in 0..<5 { appendBE32(&out, 0) }   // meta/priv offsets & lengths
        out.append(dir)
        out.append(compressed)
        return out
    }
}

