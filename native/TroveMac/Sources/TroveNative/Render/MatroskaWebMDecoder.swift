import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Pure-Swift, zero-dependency Matroska / WebM EBML demuxer & macOS `VideoToolbox` hardware keyframe decoder.
/// Extracts H.264 (`V_MPEG4/ISO/AVC`), HEVC (`V_MPEGH/ISO/HEVC`), AV1 (`V_AV1`), and VP9 (`V_VP9`) keyframes
/// (with `CodecPrivate` `avcC`/`hvcC`/`av1C` or Annex-B parameter sets) into `CGImage`s for wall thumbnails
/// and interactive stage previews — strictly bounds-checked against malformed/truncated/multi-GB files.
enum MatroskaWebMDecoder {
    static let supportedExts: Set<String> = ["mkv", "webm"]

    private static let maxScanBytes: UInt64 = 48 * 1024 * 1024
    private static let maxTrackPayloadBytes: Int = 2 * 1024 * 1024
    private static let maxFrameBytes: Int = 16 * 1024 * 1024
    private static let maxElementsScanned: Int = 24_000
    private static let maxClustersScanned: Int = 48

    // Canonical EBML / Matroska / WebM Element IDs
    private static let idEBML: UInt32 = 0x1A45_DFA3
    private static let idSegment: UInt32 = 0x1853_8067
    private static let idSeekHead: UInt32 = 0x114D_9B74
    private static let idSeek: UInt32 = 0x4DBB
    private static let idSeekID: UInt32 = 0x53AB
    private static let idSeekPosition: UInt32 = 0x53AC
    private static let idInfo: UInt32 = 0x1549_A966
    private static let idTimecodeScale: UInt32 = 0x2AD7_B1
    private static let idDuration: UInt32 = 0x4489
    private static let idTracks: UInt32 = 0x1654_AE6B
    private static let idTrackEntry: UInt32 = 0xAE
    private static let idTrackNumber: UInt32 = 0xD7
    private static let idTrackType: UInt32 = 0x83
    private static let idCodecID: UInt32 = 0x86
    private static let idCodecPrivate: UInt32 = 0x63A2
    private static let idVideo: UInt32 = 0xE0
    private static let idPixelWidth: UInt32 = 0xB0
    private static let idPixelHeight: UInt32 = 0xBA
    private static let idDisplayWidth: UInt32 = 0x54B0
    private static let idDisplayHeight: UInt32 = 0x54BA
    private static let idColour: UInt32 = 0x55B0
    private static let idBitsPerChannel: UInt32 = 0x55B2
    private static let idTransferCharacteristics: UInt32 = 0x55BA
    private static let idPrimaries: UInt32 = 0x55BB
    private static let idMatrixCoefficients: UInt32 = 0x55B1
    private static let idRange: UInt32 = 0x55B9
    private static let idContentEncodings: UInt32 = 0x6D80
    private static let idContentEncoding: UInt32 = 0x6240
    private static let idContentEncodingType: UInt32 = 0x5033
    private static let idContentCompression: UInt32 = 0x5034
    private static let idContentCompAlgo: UInt32 = 0x4254
    private static let idContentCompSettings: UInt32 = 0x4255
    private static let idCluster: UInt32 = 0x1F43_B675
    private static let idClusterTimecode: UInt32 = 0xE7
    private static let idSimpleBlock: UInt32 = 0xA3
    private static let idBlockGroup: UInt32 = 0xA0
    private static let idBlock: UInt32 = 0xA1
    private static let idReferenceBlock: UInt32 = 0xFB

    enum VideoCodecKind: String, Sendable {
        case h264 = "H.264"
        case hevc = "HEVC"
        case av1 = "AV1"
        case vp9 = "VP9"
        case prores = "ProRes"
        case mjpeg = "MJPEG"

        var cmCodecType: CMVideoCodecType {
            switch self {
            case .h264: return kCMVideoCodecType_H264
            case .hevc: return kCMVideoCodecType_HEVC
            case .av1: return CMVideoCodecType(0x6176_3031) // 'av01' (kCMVideoCodecType_AV1)
            case .vp9: return CMVideoCodecType(0x7670_3039) // 'vp09' (kCMVideoCodecType_VP9)
            case .prores: return kCMVideoCodecType_AppleProRes422HQ
            case .mjpeg: return kCMVideoCodecType_JPEG
            }
        }
    }

    struct DecodedKeyframe: Sendable {
        let timestampSeconds: Double
        let image: CGImage
    }

    struct PreviewResult: Sendable {
        let codecName: String
        let codecID: String
        let pixelWidth: Int
        let pixelHeight: Int
        let displayWidth: Int
        let displayHeight: Int
        let durationSeconds: Double?
        let isHDR: Bool
        let keyframes: [DecodedKeyframe]
    }

    private struct VideoTrackInfo {
        let trackNumber: UInt64
        let codecKind: VideoCodecKind
        let codecID: String
        let codecPrivate: Data
        let pixelWidth: Int
        let pixelHeight: Int
        let displayWidth: Int
        let displayHeight: Int
        let isHDR: Bool
        let bitDepth: UInt8
        let colorPrimaries: UInt8
        let transferCharacteristics: UInt8
        let matrixCoefficients: UInt8
        let fullRange: Bool
        let headerStripBytes: Data?
        let unsupportedEncoding: Bool
    }

    private struct RawKeyframePacket {
        let timestampSeconds: Double
        let payload: Data
    }

    private struct ParsedContainer {
        let track: VideoTrackInfo
        let durationSeconds: Double?
        let packets: [RawKeyframePacket]
    }

    static func isMatroskaOrWebM(path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return supportedExts.contains(ext)
    }

    /// Extracts up to 3 early keyframes from an `.mkv` / `.webm` file, hardware-decodes them via
    /// `VideoToolbox`, and returns the visually richest non-black frame scaled to `maxPixelSize`.
    static func decodePosterCGImage(atPath path: String, maxPixelSize: Int) -> CGImage? {
        guard let preview = probeAndDecodePreview(
            atPath: path,
            maxKeyframes: 3,
            maxPixelSize: max(64, maxPixelSize)
        ), !preview.keyframes.isEmpty else {
            return nil
        }

        var bestImage: CGImage = preview.keyframes[0].image
        var bestScore: Double = -1.0
        for kf in preview.keyframes {
            let stats = MediaImageDecoder.frameBrightnessVarianceScore(kf.image)
            if stats.mean >= 0.08 && stats.variance >= 0.0020 {
                return kf.image
            }
            let score = stats.variance * 10.0 + min(stats.mean, 0.5)
            if score > bestScore {
                bestScore = score
                bestImage = kf.image
            }
        }
        return bestImage
    }

    /// Demuxes track metadata & up to `maxKeyframes` keyframes from an MKV/WebM file and hardware-decodes
    /// them through `VTDecompressionSession`. Never throws or crashes on corrupt inputs.
    static func probeAndDecodePreview(
        atPath path: String,
        maxKeyframes: Int = 8,
        maxPixelSize: Int = 1600
    ) -> PreviewResult? {
        guard !path.isEmpty,
              !ICloudPlatformService.isDataless(path: path),
              FileManager.default.fileExists(atPath: path)
        else { return nil }

        let clampedTarget = max(1, min(16, maxKeyframes))
        guard let parsed = demuxKeyframes(atPath: path, maxKeyframes: clampedTarget),
              !parsed.packets.isEmpty
        else { return nil }

        let decoded = decodePacketsWithVideoToolbox(
            track: parsed.track,
            packets: parsed.packets,
            maxPixelSize: maxPixelSize
        )
        guard !decoded.isEmpty else { return nil }

        return PreviewResult(
            codecName: parsed.track.codecKind.rawValue,
            codecID: parsed.track.codecID,
            pixelWidth: parsed.track.pixelWidth,
            pixelHeight: parsed.track.pixelHeight,
            displayWidth: parsed.track.displayWidth,
            displayHeight: parsed.track.displayHeight,
            durationSeconds: parsed.durationSeconds,
            isHDR: parsed.track.isHDR,
            keyframes: decoded
        )
    }

    // MARK: - Bounded Streaming File Reader

    private final class BoundedFileReader {
        private let handle: FileHandle
        let fileSize: UInt64
        private var bufStart: UInt64 = 0
        private var buf: Data = Data()
        private let windowSize: Int = 256 * 1024

        init?(url: URL) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let szNum = attrs[.size] as? NSNumber,
                  szNum.uint64Value >= 16,
                  let fh = try? FileHandle(forReadingFrom: url)
            else { return nil }
            self.handle = fh
            self.fileSize = szNum.uint64Value
        }

        deinit {
            try? handle.close()
        }

        func readBytes(at offset: UInt64, count: Int) -> Data? {
            guard count >= 0, count <= maxFrameBytes else { return nil }
            if count == 0 { return Data() }
            let (end, overflow) = offset.addingReportingOverflow(UInt64(count))
            guard !overflow, end <= fileSize else { return nil }

            // Fast hit inside cached sliding window
            let bufEnd = bufStart + UInt64(buf.count)
            if offset >= bufStart && end <= bufEnd {
                let relStart = Int(offset - bufStart)
                let relEnd = relStart + count
                return buf.subdata(in: relStart..<relEnd)
            }

            if count <= windowSize / 2 {
                let toRead = Int(min(UInt64(windowSize), fileSize - offset))
                do {
                    try handle.seek(toOffset: offset)
                    guard let chunk = try handle.read(upToCount: toRead), chunk.count >= count else {
                        return nil
                    }
                    bufStart = offset
                    buf = chunk
                    return chunk.subdata(in: 0..<count)
                } catch {
                    return nil
                }
            }

            do {
                try handle.seek(toOffset: offset)
                guard let chunk = try handle.read(upToCount: count), chunk.count == count else {
                    return nil
                }
                return chunk
            } catch {
                return nil
            }
        }

        func readByte(at offset: UInt64) -> UInt8? {
            guard let d = readBytes(at: offset, count: 1), let b = d.first else { return nil }
            return b
        }

        /// Reads an EBML element ID (1..4 bytes, keeping the VINT marker bit).
        func readElementID(at offset: UInt64, limit: UInt64) -> (id: UInt32, length: Int)? {
            guard offset < limit, let first = readByte(at: offset), first != 0 else { return nil }
            let lz = first.leadingZeroBitCount
            guard lz <= 3 else { return nil }
            let len = lz + 1
            let (end, overflow) = offset.addingReportingOverflow(UInt64(len))
            guard !overflow, end <= limit, let bytes = readBytes(at: offset, count: len) else { return nil }
            var id: UInt32 = 0
            for b in bytes {
                id = (id << 8) | UInt32(b)
            }
            return (id, len)
        }

        /// Reads an EBML VINT data size (1..8 bytes, stripping the marker bit).
        /// Returns `size == nil` when the VINT encodes the Matroska unknown/streaming size (all 1-bits).
        func readVintSize(at offset: UInt64, limit: UInt64) -> (size: UInt64?, length: Int)? {
            guard offset < limit, let first = readByte(at: offset), first != 0 else { return nil }
            let lz = first.leadingZeroBitCount
            guard lz <= 7 else { return nil }
            let len = lz + 1
            let (end, overflow) = offset.addingReportingOverflow(UInt64(len))
            guard !overflow, end <= limit, let bytes = readBytes(at: offset, count: len) else { return nil }

            let mask: UInt8 = UInt8((1 << (7 - lz)) - 1)
            var val = UInt64(bytes[bytes.startIndex] & mask)
            for i in 1..<len {
                val = (val << 8) | UInt64(bytes[bytes.startIndex + i])
            }
            let unknownSentinel: UInt64 = (len == 8) ? 0x00FF_FFFF_FFFF_FFFF : ((UInt64(1) << (7 * len)) - 1)
            return (val == unknownSentinel ? nil : val, len)
        }

        func readElementHeader(at offset: UInt64, limit: UInt64) -> (id: UInt32, dataOffset: UInt64, dataSize: UInt64?, nextOffset: UInt64)? {
            guard let (id, idLen) = readElementID(at: offset, limit: limit) else { return nil }
            let sizeOff = offset + UInt64(idLen)
            guard let (sz, szLen) = readVintSize(at: sizeOff, limit: limit) else { return nil }
            let dataOff = sizeOff + UInt64(szLen)
            guard dataOff <= limit else { return nil }
            if let sz {
                let (next, overflow) = dataOff.addingReportingOverflow(sz)
                let clampedNext = overflow ? limit : min(next, limit)
                return (id, dataOff, sz, clampedNext)
            }
            return (id, dataOff, nil, limit)
        }
    }

    // MARK: - EBML Container Demuxing

    private static func demuxKeyframes(atPath path: String, maxKeyframes: Int) -> ParsedContainer? {
        guard let reader = BoundedFileReader(url: URL(fileURLWithPath: path)) else { return nil }
        let fileEnd = reader.fileSize

        // 1. Validate EBML magic header at offset 0
        guard let ebmlHdr = reader.readElementHeader(at: 0, limit: fileEnd),
              ebmlHdr.id == idEBML
        else { return nil }

        // 2. Locate Segment element
        var pos = ebmlHdr.nextOffset
        var segmentDataStart: UInt64?
        var segmentEnd: UInt64 = fileEnd
        var probeCount = 0
        while pos < fileEnd && probeCount < 16 {
            probeCount += 1
            guard let hdr = reader.readElementHeader(at: pos, limit: fileEnd) else { break }
            if hdr.id == idSegment {
                segmentDataStart = hdr.dataOffset
                segmentEnd = hdr.dataSize.map { min(fileEnd, hdr.dataOffset.saturatingAdd($0)) } ?? fileEnd
                break
            }
            if hdr.nextOffset <= pos { break }
            pos = hdr.nextOffset
        }
        guard let segStart = segmentDataStart else { return nil }

        // 3. Scan top-level Segment children (bounded) for SeekHead, Info, Tracks, and Clusters
        let scanLimit = min(segmentEnd, segStart.saturatingAdd(maxScanBytes))
        var timecodeScaleNs: UInt64 = 1_000_000 // default 1 ms per tick
        var durationTicks: Double?
        var videoTrack: VideoTrackInfo?
        var seekTargets: [UInt32: UInt64] = [:]
        var clusterOffsets: [UInt64] = []

        var cur = segStart
        var elemCount = 0
        while cur < scanLimit && elemCount < maxElementsScanned {
            elemCount += 1
            guard let hdr = reader.readElementHeader(at: cur, limit: segmentEnd) else { break }
            let childEnd = hdr.dataSize.map { min(segmentEnd, hdr.dataOffset.saturatingAdd($0)) } ?? segmentEnd

            switch hdr.id {
            case idSeekHead:
                if let sz = hdr.dataSize, sz <= 512 * 1024, let data = reader.readBytes(at: hdr.dataOffset, count: Int(sz)) {
                    let parsedSeeks = parseSeekHead(data)
                    for (k, relPos) in parsedSeeks where seekTargets[k] == nil {
                        seekTargets[k] = segStart.saturatingAdd(relPos)
                    }
                }
            case idInfo:
                if let sz = hdr.dataSize, sz <= 512 * 1024, let data = reader.readBytes(at: hdr.dataOffset, count: Int(sz)) {
                    let info = parseInfo(data)
                    if let ts = info.timecodeScale { timecodeScaleNs = ts }
                    if let d = info.duration { durationTicks = d }
                }
            case idTracks:
                if videoTrack == nil, let sz = hdr.dataSize, sz <= UInt64(maxTrackPayloadBytes),
                   let data = reader.readBytes(at: hdr.dataOffset, count: Int(sz))
                {
                    videoTrack = parseTracks(data)
                }
            case idCluster:
                clusterOffsets.append(cur)
                if videoTrack != nil && clusterOffsets.count >= maxClustersScanned {
                    cur = scanLimit
                    continue
                }
            default:
                break
            }

            if hdr.dataSize == nil {
                // Streaming/unknown-sized Cluster: stop linear Segment scan and parse directly from this Cluster
                if hdr.id == idCluster { break }
                break
            }
            if childEnd <= cur { break }
            cur = childEnd
        }

        // 4. If Info or Tracks sit at the tail of the file, jump straight via SeekHead
        if durationTicks == nil, let infoPos = seekTargets[idInfo], infoPos < segmentEnd,
           let hdr = reader.readElementHeader(at: infoPos, limit: segmentEnd),
           hdr.id == idInfo, let sz = hdr.dataSize, sz <= 512 * 1024,
           let data = reader.readBytes(at: hdr.dataOffset, count: Int(sz))
        {
            let info = parseInfo(data)
            if let ts = info.timecodeScale { timecodeScaleNs = ts }
            if let d = info.duration { durationTicks = d }
        }

        if videoTrack == nil, let tracksPos = seekTargets[idTracks], tracksPos < segmentEnd,
           let hdr = reader.readElementHeader(at: tracksPos, limit: segmentEnd),
           hdr.id == idTracks, let sz = hdr.dataSize, sz <= UInt64(maxTrackPayloadBytes),
           let data = reader.readBytes(at: hdr.dataOffset, count: Int(sz))
        {
            videoTrack = parseTracks(data)
        }

        if clusterOffsets.isEmpty, let firstClusterPos = seekTargets[idCluster], firstClusterPos < segmentEnd {
            clusterOffsets.append(firstClusterPos)
        }

        guard let track = videoTrack, !track.unsupportedEncoding else { return nil }

        let durationSec: Double? = durationTicks.flatMap { ticks in
            let sec = (ticks * Double(timecodeScaleNs)) / 1_000_000_000.0
            return (sec.isFinite && sec > 0) ? sec : nil
        }

        // 5. Extract keyframes from Clusters (sampling across clusters when multiple are available)
        var packets: [RawKeyframePacket] = []
        packets.reserveCapacity(maxKeyframes)

        let selectedClusters: [UInt64]
        if clusterOffsets.count <= maxKeyframes {
            selectedClusters = clusterOffsets
        } else {
            var chosen: [UInt64] = []
            chosen.reserveCapacity(maxKeyframes)
            let strideVal = Double(clusterOffsets.count - 1) / Double(max(1, maxKeyframes - 1))
            var seen = Set<UInt64>()
            for i in 0..<maxKeyframes {
                let idx = min(clusterOffsets.count - 1, Int((Double(i) * strideVal).rounded()))
                let off = clusterOffsets[idx]
                if seen.insert(off).inserted { chosen.append(off) }
            }
            selectedClusters = chosen
        }

        for clusterOff in selectedClusters {
            if packets.count >= maxKeyframes { break }
            if let pkt = extractFirstKeyframeFromCluster(
                reader: reader,
                clusterOffset: clusterOff,
                segmentEnd: segmentEnd,
                track: track,
                timecodeScaleNs: timecodeScaleNs
            ) {
                packets.append(pkt)
            }
        }

        // If sampled clusters missed keyframes (e.g. long GOP where only cluster 0 had a keyframe),
        // scan sequentially from cluster 0 to fill up to `maxKeyframes`.
        if packets.isEmpty, let firstCluster = clusterOffsets.first {
            var cOff = firstCluster
            var scanned = 0
            while cOff < scanLimit && scanned < 16 && packets.count < maxKeyframes {
                scanned += 1
                guard let hdr = reader.readElementHeader(at: cOff, limit: segmentEnd) else { break }
                if hdr.id == idCluster {
                    if let pkt = extractFirstKeyframeFromCluster(
                        reader: reader,
                        clusterOffset: cOff,
                        segmentEnd: segmentEnd,
                        track: track,
                        timecodeScaleNs: timecodeScaleNs
                    ) {
                        packets.append(pkt)
                    }
                }
                if hdr.dataSize == nil || hdr.nextOffset <= cOff { break }
                cOff = hdr.nextOffset
            }
        }

        guard !packets.isEmpty else { return nil }
        return ParsedContainer(track: track, durationSeconds: durationSec, packets: packets)
    }

    // MARK: - In-Memory EBML Subtree Parsers (Bounds-Checked)

    private struct SliceReader {
        let data: Data
        var pos: Int
        let end: Int

        init(_ data: Data, start: Int = 0, end: Int? = nil) {
            self.data = data
            self.pos = max(0, min(data.count, start))
            self.end = max(self.pos, min(data.count, end ?? data.count))
        }

        var remaining: Int { max(0, end - pos) }

        mutating func readElementHeader() -> (id: UInt32, dataStart: Int, dataEnd: Int)? {
            guard pos < end else { return nil }
            let b0 = data[data.startIndex + pos]
            guard b0 != 0 else { return nil }
            let idLz = b0.leadingZeroBitCount
            guard idLz <= 3 else { return nil }
            let idLen = idLz + 1
            guard pos + idLen < end else { return nil }
            var id: UInt32 = 0
            for i in 0..<idLen {
                id = (id << 8) | UInt32(data[data.startIndex + pos + i])
            }
            pos += idLen

            let s0 = data[data.startIndex + pos]
            guard s0 != 0 else { return nil }
            let szLz = s0.leadingZeroBitCount
            guard szLz <= 7 else { return nil }
            let szLen = szLz + 1
            guard pos + szLen <= end else { return nil }
            let mask: UInt8 = UInt8((1 << (7 - szLz)) - 1)
            var sizeVal = UInt64(s0 & mask)
            for i in 1..<szLen {
                sizeVal = (sizeVal << 8) | UInt64(data[data.startIndex + pos + i])
            }
            pos += szLen
            let unknownSentinel: UInt64 = (szLen == 8) ? 0x00FF_FFFF_FFFF_FFFF : ((UInt64(1) << (7 * szLen)) - 1)
            let dataStart = pos
            let dataEnd: Int
            if sizeVal == unknownSentinel {
                dataEnd = end
            } else {
                let capped = Int(min(sizeVal, UInt64(end - dataStart)))
                dataEnd = dataStart + capped
            }
            pos = dataEnd
            return (id, dataStart, dataEnd)
        }

        static func readUInt(_ data: Data, start: Int, end: Int) -> UInt64 {
            let len = min(8, max(0, end - start))
            var v: UInt64 = 0
            for i in 0..<len {
                v = (v << 8) | UInt64(data[data.startIndex + start + i])
            }
            return v
        }

        static func readFloat(_ data: Data, start: Int, end: Int) -> Double? {
            let len = end - start
            if len == 4 {
                let bits = UInt32(readUInt(data, start: start, end: end) & 0xFFFF_FFFF)
                let f = Float(bitPattern: bits)
                return f.isFinite ? Double(f) : nil
            } else if len == 8 {
                let bits = readUInt(data, start: start, end: end)
                let d = Double(bitPattern: bits)
                return d.isFinite ? d : nil
            }
            return nil
        }

        static func readString(_ data: Data, start: Int, end: Int) -> String {
            guard end > start else { return "" }
            let sub = data.subdata(in: start..<end)
            let trimmed = sub.prefix(while: { $0 != 0 })
            return String(data: trimmed, encoding: .utf8) ?? String(data: trimmed, encoding: .ascii) ?? ""
        }
    }

    private static func parseSeekHead(_ data: Data) -> [UInt32: UInt64] {
        var out: [UInt32: UInt64] = [:]
        var r = SliceReader(data)
        var guardCount = 0
        while r.remaining > 0 && guardCount < 128 {
            guardCount += 1
            guard let el = r.readElementHeader() else { break }
            if el.id == idSeek {
                var sr = SliceReader(data, start: el.dataStart, end: el.dataEnd)
                var seekId: UInt32?
                var seekPos: UInt64?
                while sr.remaining > 0 {
                    guard let sub = sr.readElementHeader() else { break }
                    if sub.id == idSeekID && (sub.dataEnd - sub.dataStart) <= 4 {
                        seekId = UInt32(SliceReader.readUInt(data, start: sub.dataStart, end: sub.dataEnd))
                    } else if sub.id == idSeekPosition {
                        seekPos = SliceReader.readUInt(data, start: sub.dataStart, end: sub.dataEnd)
                    }
                }
                if let seekId, let seekPos, out[seekId] == nil {
                    out[seekId] = seekPos
                }
            }
        }
        return out
    }

    private static func parseInfo(_ data: Data) -> (timecodeScale: UInt64?, duration: Double?) {
        var scale: UInt64?
        var duration: Double?
        var r = SliceReader(data)
        var guardCount = 0
        while r.remaining > 0 && guardCount < 256 {
            guardCount += 1
            guard let el = r.readElementHeader() else { break }
            if el.id == idTimecodeScale {
                let v = SliceReader.readUInt(data, start: el.dataStart, end: el.dataEnd)
                if v > 0 { scale = v }
            } else if el.id == idDuration {
                duration = SliceReader.readFloat(data, start: el.dataStart, end: el.dataEnd)
            }
        }
        return (scale, duration)
    }

    private static func parseTracks(_ data: Data) -> VideoTrackInfo? {
        var r = SliceReader(data)
        var guardCount = 0
        while r.remaining > 0 && guardCount < 128 {
            guardCount += 1
            guard let el = r.readElementHeader() else { break }
            guard el.id == idTrackEntry else { continue }
            if let track = parseTrackEntry(data, start: el.dataStart, end: el.dataEnd) {
                return track
            }
        }
        return nil
    }

    private static func parseTrackEntry(_ data: Data, start: Int, end: Int) -> VideoTrackInfo? {
        var trackNumber: UInt64 = 0
        var trackType: UInt64 = 0
        var codecID = ""
        var codecPrivate = Data()
        var pixelWidth = 0
        var pixelHeight = 0
        var displayWidth = 0
        var displayHeight = 0
        var isHDR = false
        var bitDepth: UInt8 = 8
        var colorPrimaries: UInt8 = 1
        var transferCharacteristics: UInt8 = 1
        var matrixCoefficients: UInt8 = 1
        var fullRange = false
        var headerStripBytes: Data?
        var unsupportedEncoding = false

        var r = SliceReader(data, start: start, end: end)
        var guardCount = 0
        while r.remaining > 0 && guardCount < 256 {
            guardCount += 1
            guard let el = r.readElementHeader() else { break }
            switch el.id {
            case idTrackNumber:
                trackNumber = SliceReader.readUInt(data, start: el.dataStart, end: el.dataEnd)
            case idTrackType:
                trackType = SliceReader.readUInt(data, start: el.dataStart, end: el.dataEnd)
            case idCodecID:
                codecID = SliceReader.readString(data, start: el.dataStart, end: el.dataEnd)
            case idCodecPrivate:
                if el.dataEnd > el.dataStart && (el.dataEnd - el.dataStart) <= 1024 * 1024 {
                    codecPrivate = data.subdata(in: el.dataStart..<el.dataEnd)
                }
            case idVideo:
                var vr = SliceReader(data, start: el.dataStart, end: el.dataEnd)
                while vr.remaining > 0 {
                    guard let sub = vr.readElementHeader() else { break }
                    switch sub.id {
                    case idPixelWidth:
                        pixelWidth = Int(min(32_768, SliceReader.readUInt(data, start: sub.dataStart, end: sub.dataEnd)))
                    case idPixelHeight:
                        pixelHeight = Int(min(32_768, SliceReader.readUInt(data, start: sub.dataStart, end: sub.dataEnd)))
                    case idDisplayWidth:
                        displayWidth = Int(min(32_768, SliceReader.readUInt(data, start: sub.dataStart, end: sub.dataEnd)))
                    case idDisplayHeight:
                        displayHeight = Int(min(32_768, SliceReader.readUInt(data, start: sub.dataStart, end: sub.dataEnd)))
                    case idColour:
                        var cr = SliceReader(data, start: sub.dataStart, end: sub.dataEnd)
                        while cr.remaining > 0 {
                            guard let colEl = cr.readElementHeader() else { break }
                            let val = SliceReader.readUInt(data, start: colEl.dataStart, end: colEl.dataEnd)
                            switch colEl.id {
                            case idBitsPerChannel:
                                if val == 10 || val == 12 { bitDepth = UInt8(val) }
                            case idTransferCharacteristics:
                                transferCharacteristics = UInt8(min(255, val))
                                // PQ (16) or HLG (18)
                                if val == 16 || val == 18 {
                                    isHDR = true
                                    if bitDepth < 10 { bitDepth = 10 }
                                }
                            case idPrimaries:
                                colorPrimaries = UInt8(min(255, val))
                            case idMatrixCoefficients:
                                matrixCoefficients = UInt8(min(255, val))
                            case idRange:
                                fullRange = (val == 2)
                            default:
                                break
                            }
                        }
                    default:
                        break
                    }
                }
            case idContentEncodings:
                var er = SliceReader(data, start: el.dataStart, end: el.dataEnd)
                while er.remaining > 0 {
                    guard let enc = er.readElementHeader() else { break }
                    guard enc.id == idContentEncoding else { continue }
                    var encType: UInt64 = 0
                    var compAlgo: UInt64 = 0
                    var compSettings: Data?
                    var subR = SliceReader(data, start: enc.dataStart, end: enc.dataEnd)
                    while subR.remaining > 0 {
                        guard let se = subR.readElementHeader() else { break }
                        if se.id == idContentEncodingType {
                            encType = SliceReader.readUInt(data, start: se.dataStart, end: se.dataEnd)
                        } else if se.id == idContentCompression {
                            var cr = SliceReader(data, start: se.dataStart, end: se.dataEnd)
                            while cr.remaining > 0 {
                                guard let ce = cr.readElementHeader() else { break }
                                if ce.id == idContentCompAlgo {
                                    compAlgo = SliceReader.readUInt(data, start: ce.dataStart, end: ce.dataEnd)
                                } else if ce.id == idContentCompSettings && (ce.dataEnd - ce.dataStart) <= 256 {
                                    compSettings = data.subdata(in: ce.dataStart..<ce.dataEnd)
                                }
                            }
                        }
                    }
                    if encType != 0 {
                        unsupportedEncoding = true // Encrypted track
                    } else if compAlgo == 3 {
                        headerStripBytes = compSettings
                    } else {
                        unsupportedEncoding = true // zlib / bzlib / lzo unsupported
                    }
                }
            default:
                break
            }
        }

        // TrackType 1 = video
        guard trackType == 1, trackNumber > 0 else { return nil }
        let kind: VideoCodecKind
        switch codecID {
        case "V_MPEG4/ISO/AVC": kind = .h264
        case "V_MPEGH/ISO/HEVC": kind = .hevc
        case "V_AV1": kind = .av1
        case "V_VP9": kind = .vp9
        case "V_PRORES": kind = .prores
        case "V_MJPEG": kind = .mjpeg
        default: return nil
        }

        let resolvedW = pixelWidth > 0 ? pixelWidth : (displayWidth > 0 ? displayWidth : 1280)
        let resolvedH = pixelHeight > 0 ? pixelHeight : (displayHeight > 0 ? displayHeight : 720)
        return VideoTrackInfo(
            trackNumber: trackNumber,
            codecKind: kind,
            codecID: codecID,
            codecPrivate: codecPrivate,
            pixelWidth: resolvedW,
            pixelHeight: resolvedH,
            displayWidth: displayWidth > 0 ? displayWidth : resolvedW,
            displayHeight: displayHeight > 0 ? displayHeight : resolvedH,
            isHDR: isHDR,
            bitDepth: bitDepth,
            colorPrimaries: colorPrimaries,
            transferCharacteristics: transferCharacteristics,
            matrixCoefficients: matrixCoefficients,
            fullRange: fullRange,
            headerStripBytes: headerStripBytes,
            unsupportedEncoding: unsupportedEncoding
        )
    }

    private static func extractFirstKeyframeFromCluster(
        reader: BoundedFileReader,
        clusterOffset: UInt64,
        segmentEnd: UInt64,
        track: VideoTrackInfo,
        timecodeScaleNs: UInt64
    ) -> RawKeyframePacket? {
        guard let clusterHdr = reader.readElementHeader(at: clusterOffset, limit: segmentEnd),
              clusterHdr.id == idCluster
        else { return nil }

        let clusterEnd = clusterHdr.dataSize.map {
            min(segmentEnd, clusterHdr.dataOffset.saturatingAdd($0))
        } ?? min(segmentEnd, clusterHdr.dataOffset.saturatingAdd(8 * 1024 * 1024))

        var clusterTimecode: UInt64 = 0
        var cur = clusterHdr.dataOffset
        var blockScanCount = 0

        while cur < clusterEnd && blockScanCount < 256 {
            blockScanCount += 1
            guard let el = reader.readElementHeader(at: cur, limit: clusterEnd) else { break }
            // If this cluster had unknown size, stop when the next Cluster or top-level Segment element begins.
            if el.id == idCluster || el.id == idTracks || el.id == idSeekHead { break }

            switch el.id {
            case idClusterTimecode:
                if let sz = el.dataSize, sz <= 8, let bytes = reader.readBytes(at: el.dataOffset, count: Int(sz)) {
                    clusterTimecode = SliceReader.readUInt(bytes, start: 0, end: bytes.count)
                }
            case idSimpleBlock:
                if let sz = el.dataSize, sz >= 5, sz <= UInt64(maxFrameBytes),
                   let raw = reader.readBytes(at: el.dataOffset, count: Int(sz)),
                   let pkt = parseMatroskaBlock(
                       raw,
                       isSimpleBlock: true,
                       hasReferenceBlock: false,
                       targetTrackNumber: track.trackNumber,
                       headerStripBytes: track.headerStripBytes,
                       clusterTimecode: clusterTimecode,
                       timecodeScaleNs: timecodeScaleNs
                   )
                {
                    return pkt
                }
            case idBlockGroup:
                if let sz = el.dataSize, sz >= 6, sz <= UInt64(maxFrameBytes),
                   let grpData = reader.readBytes(at: el.dataOffset, count: Int(sz))
                {
                    var gr = SliceReader(grpData)
                    var blockData: Data?
                    var hasRef = false
                    while gr.remaining > 0 {
                        guard let sub = gr.readElementHeader() else { break }
                        if sub.id == idBlock {
                            blockData = grpData.subdata(in: sub.dataStart..<sub.dataEnd)
                        } else if sub.id == idReferenceBlock {
                            hasRef = true
                        }
                    }
                    if let blockData,
                       let pkt = parseMatroskaBlock(
                           blockData,
                           isSimpleBlock: false,
                           hasReferenceBlock: hasRef,
                           targetTrackNumber: track.trackNumber,
                           headerStripBytes: track.headerStripBytes,
                           clusterTimecode: clusterTimecode,
                           timecodeScaleNs: timecodeScaleNs
                       )
                    {
                        return pkt
                    }
                }
            default:
                break
            }

            if el.nextOffset <= cur { break }
            cur = el.nextOffset
        }
        return nil
    }

    private static func parseMatroskaBlock(
        _ raw: Data,
        isSimpleBlock: Bool,
        hasReferenceBlock: Bool,
        targetTrackNumber: UInt64,
        headerStripBytes: Data?,
        clusterTimecode: UInt64,
        timecodeScaleNs: UInt64
    ) -> RawKeyframePacket? {
        guard raw.count >= 5 else { return nil }
        let b0 = raw[raw.startIndex]
        guard b0 != 0 else { return nil }
        let lz = b0.leadingZeroBitCount
        guard lz <= 3 else { return nil }
        let tnLen = lz + 1
        guard tnLen + 3 < raw.count else { return nil }

        let mask: UInt8 = UInt8((1 << (7 - lz)) - 1)
        var tn = UInt64(b0 & mask)
        for i in 1..<tnLen {
            tn = (tn << 8) | UInt64(raw[raw.startIndex + i])
        }
        guard tn == targetTrackNumber else { return nil }

        let tcOff = raw.startIndex + tnLen
        let relTc = Int16(bitPattern: (UInt16(raw[tcOff]) << 8) | UInt16(raw[tcOff + 1]))
        let flags = raw[tcOff + 2]
        let isKeyframe = isSimpleBlock ? ((flags & 0x80) != 0) : !hasReferenceBlock
        guard isKeyframe else { return nil }

        let payloadOffset = tnLen + 3
        guard payloadOffset < raw.count else { return nil }
        let lacing = (flags >> 1) & 0x03

        let frameSlice: Data
        switch lacing {
        case 0: // No lacing
            frameSlice = raw.subdata(in: payloadOffset..<raw.count)
        case 1: // Xiph lacing: extract first frame safely
            guard payloadOffset + 1 < raw.count else { return nil }
            let numFrames = Int(raw[raw.startIndex + payloadOffset]) + 1
            var p = payloadOffset + 1
            var firstSize = 0
            for fIdx in 0..<(numFrames - 1) {
                var sz = 0
                while p < raw.count {
                    let v = Int(raw[raw.startIndex + p])
                    p += 1
                    sz += v
                    if v != 255 { break }
                }
                if fIdx == 0 { firstSize = sz }
            }
            guard firstSize > 0, p + firstSize <= raw.count else { return nil }
            frameSlice = raw.subdata(in: p..<(p + firstSize))
        case 2: // Fixed-size lacing
            guard payloadOffset + 1 < raw.count else { return nil }
            let numFrames = Int(raw[raw.startIndex + payloadOffset]) + 1
            let rem = raw.count - (payloadOffset + 1)
            let frameSize = rem / max(1, numFrames)
            guard frameSize > 0, payloadOffset + 1 + frameSize <= raw.count else { return nil }
            frameSlice = raw.subdata(in: (payloadOffset + 1)..<(payloadOffset + 1 + frameSize))
        case 3: // EBML lacing: read first VINT size
            guard payloadOffset + 2 < raw.count else { return nil }
            let numFrames = Int(raw[raw.startIndex + payloadOffset]) + 1
            var p = payloadOffset + 1
            var firstSize = 0
            for fIdx in 0..<(numFrames - 1) {
                guard p < raw.count else { return nil }
                let fb = raw[raw.startIndex + p]
                guard fb != 0 else { return nil }
                let vLz = fb.leadingZeroBitCount
                let vLen = vLz + 1
                guard vLen <= 4, p + vLen <= raw.count else { return nil }
                if fIdx == 0 {
                    let m: UInt8 = UInt8((1 << (7 - vLz)) - 1)
                    var v = Int(fb & m)
                    for j in 1..<vLen {
                        v = (v << 8) | Int(raw[raw.startIndex + p + j])
                    }
                    firstSize = v
                }
                p += vLen
            }
            guard firstSize > 0, p + firstSize <= raw.count else { return nil }
            frameSlice = raw.subdata(in: p..<(p + firstSize))
        default:
            return nil
        }

        guard !frameSlice.isEmpty else { return nil }
        let finalPayload: Data
        if let prefix = headerStripBytes, !prefix.isEmpty {
            var combined = Data(capacity: prefix.count + frameSlice.count)
            combined.append(prefix)
            combined.append(frameSlice)
            finalPayload = combined
        } else {
            finalPayload = frameSlice
        }

        let absTicks = max(0, Int64(clusterTimecode) + Int64(relTc))
        let tsSec = (Double(absTicks) * Double(timecodeScaleNs)) / 1_000_000_000.0
        return RawKeyframePacket(timestampSeconds: max(0.0, tsSec), payload: finalPayload)
    }

    // MARK: - VideoToolbox Hardware Decoding (H.264 / HEVC / AV1 / VP9)

    /// Register Apple's supplemental VideoToolbox decoders (VP9 & AV1) once per process so Intel Macs
    /// lacking hardware AV1/VP9 silicon decode `.mkv`/`.webm`/`.mp4` via VideoToolbox software/hybrid codecs.
    private static let registerSupplementalDecodersOnce: Void = {
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        VTRegisterSupplementalVideoDecoderIfAvailable(CMVideoCodecType(0x6176_3031)) // 'av01'
    }()

    static func registerSupplementalDecoders() {
        _ = registerSupplementalDecodersOnce
    }

    private static func decodePacketsWithVideoToolbox(
        track: VideoTrackInfo,
        packets: [RawKeyframePacket],
        maxPixelSize: Int
    ) -> [DecodedKeyframe] {
        _ = registerSupplementalDecodersOnce
        guard let firstPacket = packets.first,
              let fmtResult = buildVideoFormatDescription(track: track, samplePayload: firstPacket.payload)
        else { return [] }

        let formatDesc = fmtResult.description
        let needsAnnexBToLengthPrefixed = fmtResult.needsAnnexBConversion

        let decoderSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true,
        ]
        // Many Intel / macOS 13 VideoToolbox decoders reject direct `64RGBAHalf` output;
        // gracefully fall back to 10-bit 4:2:0 bi-planar and then 32BGRA so HDR videos never fail decode.
        let candidatePixelFormats: [OSType] = track.isHDR
            ? [
                kCVPixelFormatType_64RGBAHalf,
                kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelFormatType_32BGRA,
            ]
            : [kCVPixelFormatType_32BGRA]

        var sessionOut: VTDecompressionSession?
        for dstPixelFmt in candidatePixelFormats {
            let imageAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: dstPixelFmt,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            var candidateSession: VTDecompressionSession?
            let createStatus = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                formatDescription: formatDesc,
                decoderSpecification: decoderSpec as CFDictionary,
                imageBufferAttributes: imageAttrs as CFDictionary,
                outputCallback: nil,
                decompressionSessionOut: &candidateSession
            )
            if createStatus == noErr, let s = candidateSession {
                sessionOut = s
                break
            }
        }
        guard let session = sessionOut else { return [] }
        defer { VTDecompressionSessionInvalidate(session) }

        var results: [DecodedKeyframe] = []
        results.reserveCapacity(packets.count)

        for pkt in packets {
            let sampleData: Data
            if needsAnnexBToLengthPrefixed {
                guard let converted = convertAnnexBToAVCC4Byte(pkt.payload, isHEVC: track.codecKind == .hevc) else {
                    continue
                }
                sampleData = converted
            } else {
                sampleData = pkt.payload
            }

            if let cg = decodeSingleSample(
                session: session,
                formatDescription: formatDesc,
                sampleData: sampleData,
                timestampSeconds: pkt.timestampSeconds,
                maxPixelSize: maxPixelSize,
                displayWidth: track.displayWidth,
                displayHeight: track.displayHeight
            ) {
                results.append(DecodedKeyframe(timestampSeconds: pkt.timestampSeconds, image: cg))
            }
        }
        return results
    }

    private static func decodeSingleSample(
        session: VTDecompressionSession,
        formatDescription: CMVideoFormatDescription,
        sampleData: Data,
        timestampSeconds: Double,
        maxPixelSize: Int,
        displayWidth: Int,
        displayHeight: Int
    ) -> CGImage? {
        guard !sampleData.isEmpty else { return nil }

        var blockBufferOut: CMBlockBuffer?
        let createBlockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: sampleData.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: sampleData.count,
            flags: 0,
            blockBufferOut: &blockBufferOut
        )
        guard createBlockStatus == kCMBlockBufferNoErr, let blockBuffer = blockBufferOut else {
            return nil
        }

        let replaceStatus: OSStatus = sampleData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: sampleData.count
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(seconds: timestampSeconds, preferredTimescale: 600),
            decodeTimeStamp: .invalid
        )
        var sampleSize = sampleData.count
        var sampleBufferOut: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBufferOut
        )
        guard sbStatus == noErr, let sampleBuffer = sampleBufferOut else { return nil }

        final class FrameBox: @unchecked Sendable {
            let lock = NSLock()
            var image: CGImage?
        }
        let box = FrameBox()
        var infoFlags: VTDecodeInfoFlags = []

        let decStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { status, _, imageBuffer, _, _ in
            guard status == noErr, let pixelBuffer = imageBuffer else { return }
            var cgOut: CGImage?
            if VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgOut) == noErr,
               let cg = cgOut
            {
                box.lock.withLock { box.image = cg }
            }
        }
        guard decStatus == noErr else { return nil }
        _ = VTDecompressionSessionWaitForAsynchronousFrames(session)

        guard let rawCG = box.lock.withLock({ box.image }) else { return nil }
        return scaleIfNeeded(
            rawCG,
            maxPixelSize: maxPixelSize,
            displayWidth: displayWidth,
            displayHeight: displayHeight
        )
    }

    private static func scaleIfNeeded(
        _ cg: CGImage,
        maxPixelSize: Int,
        displayWidth: Int,
        displayHeight: Int
    ) -> CGImage {
        let srcW = max(1, cg.width)
        let srcH = max(1, cg.height)
        // Respect Matroska anamorphic DisplayWidth/DisplayHeight when valid
        let baseW = displayWidth > 0 ? displayWidth : srcW
        let baseH = displayHeight > 0 ? displayHeight : srcH
        let longEdge = max(baseW, baseH)
        let cap = max(64, maxPixelSize)
        guard longEdge > cap || baseW != srcW || baseH != srcH else { return cg }

        let scale = longEdge > cap ? (Double(cap) / Double(longEdge)) : 1.0
        let outW = max(1, Int((Double(baseW) * scale).rounded()))
        let outH = max(1, Int((Double(baseH) * scale).rounded()))
        if MediaDecodePipeline.isHDRCGImage(cg) {
            guard let ctx = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 16,
                bytesPerRow: 0,
                space: RenderColorSpace.extendedLinearDisplayP3,
                bitmapInfo: RenderColorSpace.rgba16FloatBitmapInfo
            ) else { return cg }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            return ctx.makeImage() ?? cg
        } else {
            guard let ctx = RenderColorSpace.makeP3BGRAContext(width: outW, height: outH) else { return cg }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            return ctx.makeImage() ?? cg
        }
    }

    // MARK: - CodecPrivate & Annex-B / AV1C FormatDescription Builders

    private static func buildVideoFormatDescription(
        track: VideoTrackInfo,
        samplePayload: Data
    ) -> (description: CMVideoFormatDescription, needsAnnexBConversion: Bool)? {
        let w = Int32(max(16, min(32_768, track.pixelWidth)))
        let h = Int32(max(16, min(32_768, track.pixelHeight)))

        switch track.codecKind {
        case .h264:
            if track.codecPrivate.count >= 7 && track.codecPrivate[track.codecPrivate.startIndex] == 1 {
                if let desc = makeAtomFormatDescription(codec: kCMVideoCodecType_H264, atomKey: "avcC", atomData: track.codecPrivate, width: w, height: h) {
                    return (desc, false)
                }
            }
            // Fallback: parse Annex-B SPS/PPS from CodecPrivate or first keyframe
            let nals = splitAnnexBNALUnits(track.codecPrivate) + splitAnnexBNALUnits(samplePayload)
            let paramSets = nals.filter { nal in
                guard let b0 = nal.first else { return false }
                let t = b0 & 0x1F
                return t == 7 || t == 8
            }
            if paramSets.count >= 2, let desc = makeH264ParamSetDescription(paramSets) {
                return (desc, true)
            }
            return nil

        case .hevc:
            if track.codecPrivate.count >= 23 && track.codecPrivate[track.codecPrivate.startIndex] == 1 {
                if let desc = makeAtomFormatDescription(codec: kCMVideoCodecType_HEVC, atomKey: "hvcC", atomData: track.codecPrivate, width: w, height: h) {
                    return (desc, false)
                }
            }
            // Fallback: parse Annex-B VPS/SPS/PPS from CodecPrivate or first keyframe
            let nals = splitAnnexBNALUnits(track.codecPrivate) + splitAnnexBNALUnits(samplePayload)
            let paramSets = nals.filter { nal in
                guard let b0 = nal.first else { return false }
                let t = (b0 >> 1) & 0x3F
                return t == 32 || t == 33 || t == 34
            }
            if paramSets.count >= 3, let desc = makeHEVCParamSetDescription(paramSets) {
                return (desc, true)
            }
            return nil

        case .av1:
            let av1C: Data
            if track.codecPrivate.count >= 4 {
                av1C = track.codecPrivate
            } else if let synthesized = synthesizeAV1C(fromKeyframe: samplePayload, bitDepth: track.bitDepth) {
                av1C = synthesized
            } else {
                // Minimal AV1 av1C header honoring track bit depth (8/10/12-bit)
                let bdByte: UInt8 = track.bitDepth >= 12 ? 0x6C : (track.bitDepth >= 10 ? 0x4C : 0x0C)
                av1C = Data([0x81, 0x08, bdByte, 0x00])
            }
            if let desc = makeAtomFormatDescription(
                codec: VideoCodecKind.av1.cmCodecType,
                atomKey: "av1C",
                atomData: av1C,
                width: w,
                height: h
            ) {
                return (desc, false)
            }
            return nil

        case .vp9:
            // Matroska V_VP9 stores feature TLV entries (ID 1=profile, 2=level, 3=bitDepth, 4=chromaSubsampling),
            // NOT an ISO 12-byte `vpcC` FullBox. Synthesize a valid ISO `vpcC` atom for VideoToolbox.
            let vpcC = synthesizeVPCC(fromMatroskaPrivate: track.codecPrivate, track: track)
            if let desc = makeAtomFormatDescription(
                codec: VideoCodecKind.vp9.cmCodecType,
                atomKey: "vpcC",
                atomData: vpcC,
                width: w,
                height: h
            ) {
                return (desc, false)
            }
            var descOut: CMVideoFormatDescription?
            let status = CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: VideoCodecKind.vp9.cmCodecType,
                width: w,
                height: h,
                extensions: nil,
                formatDescriptionOut: &descOut
            )
            if status == noErr, let desc = descOut {
                return (desc, false)
            }
            return nil

        case .prores:
            var proresFourCC = VideoCodecKind.prores.cmCodecType
            if track.codecPrivate.count >= 4 {
                let s = track.codecPrivate.startIndex
                let fcc = (UInt32(track.codecPrivate[s]) << 24)
                    | (UInt32(track.codecPrivate[s + 1]) << 16)
                    | (UInt32(track.codecPrivate[s + 2]) << 8)
                    | UInt32(track.codecPrivate[s + 3])
                if fcc == kCMVideoCodecType_AppleProRes4444
                    || fcc == kCMVideoCodecType_AppleProRes4444XQ
                    || fcc == kCMVideoCodecType_AppleProRes422HQ
                    || fcc == kCMVideoCodecType_AppleProRes422
                    || fcc == kCMVideoCodecType_AppleProRes422LT
                    || fcc == kCMVideoCodecType_AppleProRes422Proxy
                {
                    proresFourCC = fcc
                }
            }
            var descOut: CMVideoFormatDescription?
            let status = CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: proresFourCC,
                width: w,
                height: h,
                extensions: nil,
                formatDescriptionOut: &descOut
            )
            if status == noErr, let desc = descOut {
                return (desc, false)
            }
            return nil

        case .mjpeg:
            var descOut: CMVideoFormatDescription?
            let status = CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: kCMVideoCodecType_JPEG,
                width: w,
                height: h,
                extensions: nil,
                formatDescriptionOut: &descOut
            )
            if status == noErr, let desc = descOut {
                return (desc, false)
            }
            return nil
        }
    }

    private static func makeAtomFormatDescription(
        codec: CMVideoCodecType,
        atomKey: String,
        atomData: Data,
        width: Int32,
        height: Int32
    ) -> CMVideoFormatDescription? {
        let atoms: [String: CFData] = [atomKey: atomData as CFData]
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms as CFDictionary,
        ]
        var descOut: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codec,
            width: width,
            height: height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &descOut
        )
        return status == noErr ? descOut : nil
    }

    private static func makeH264ParamSetDescription(_ sets: [Data]) -> CMVideoFormatDescription? {
        var sizes: [Int] = []
        let rawArrays: [[UInt8]] = sets.map { Array($0) }
        for arr in rawArrays { sizes.append(arr.count) }
        var pointers: [UnsafePointer<UInt8>] = []
        pointers.reserveCapacity(rawArrays.count)

        func recurse(_ idx: Int, _ ptrs: inout [UnsafePointer<UInt8>]) -> CMVideoFormatDescription? {
            if idx == rawArrays.count {
                var descOut: CMVideoFormatDescription?
                let st = ptrs.withUnsafeBufferPointer { pBuf in
                    sizes.withUnsafeBufferPointer { sBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: rawArrays.count,
                            parameterSetPointers: pBuf.baseAddress!,
                            parameterSetSizes: sBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &descOut
                        )
                    }
                }
                return st == noErr ? descOut : nil
            }
            return rawArrays[idx].withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return nil }
                ptrs.append(base)
                return recurse(idx + 1, &ptrs)
            }
        }
        return recurse(0, &pointers)
    }

    private static func makeHEVCParamSetDescription(_ sets: [Data]) -> CMVideoFormatDescription? {
        var sizes: [Int] = []
        let rawArrays: [[UInt8]] = sets.map { Array($0) }
        for arr in rawArrays { sizes.append(arr.count) }
        var pointers: [UnsafePointer<UInt8>] = []
        pointers.reserveCapacity(rawArrays.count)

        func recurse(_ idx: Int, _ ptrs: inout [UnsafePointer<UInt8>]) -> CMVideoFormatDescription? {
            if idx == rawArrays.count {
                var descOut: CMVideoFormatDescription?
                let st = ptrs.withUnsafeBufferPointer { pBuf in
                    sizes.withUnsafeBufferPointer { sBuf in
                        CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: rawArrays.count,
                            parameterSetPointers: pBuf.baseAddress!,
                            parameterSetSizes: sBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &descOut
                        )
                    }
                }
                return st == noErr ? descOut : nil
            }
            return rawArrays[idx].withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return nil }
                ptrs.append(base)
                return recurse(idx + 1, &ptrs)
            }
        }
        return recurse(0, &pointers)
    }

    private static func splitAnnexBNALUnits(_ data: Data) -> [Data] {
        guard data.count >= 4 else { return [] }
        var units: [Data] = []
        var i = 0
        var nalStart: Int? = nil
        let n = data.count

        while i + 2 < n {
            let b0 = data[data.startIndex + i]
            let b1 = data[data.startIndex + i + 1]
            let b2 = data[data.startIndex + i + 2]
            if b0 == 0 && b1 == 0 && b2 == 1 {
                if let s = nalStart, i > s {
                    units.append(data.subdata(in: s..<i))
                }
                nalStart = i + 3
                i += 3
                continue
            }
            if i + 3 < n && b0 == 0 && b1 == 0 && b2 == 0 && data[data.startIndex + i + 3] == 1 {
                if let s = nalStart, i > s {
                    units.append(data.subdata(in: s..<i))
                }
                nalStart = i + 4
                i += 4
                continue
            }
            i += 1
        }
        if let s = nalStart, s < n {
            units.append(data.subdata(in: s..<n))
        }
        return units
    }

    private static func convertAnnexBToAVCC4Byte(_ data: Data, isHEVC: Bool) -> Data? {
        let units = splitAnnexBNALUnits(data)
        guard !units.isEmpty else { return nil }
        var out = Data(capacity: data.count + units.count * 4)
        for nal in units {
            guard let b0 = nal.first else { continue }
            if isHEVC {
                let t = (b0 >> 1) & 0x3F
                if t == 32 || t == 33 || t == 34 { continue }
            } else {
                let t = b0 & 0x1F
                if t == 7 || t == 8 { continue }
            }
            var lenBE = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
            out.append(nal)
        }
        return out.isEmpty ? nil : out
    }

    /// Synthesizes a 12-byte ISO `vpcC` (version 1) FullBox from Matroska VP9 feature-TLV `CodecPrivate`
    /// and EBML `Colour` metadata so 8/10/12-bit & HDR VP9 decodes accurately in VideoToolbox.
    private static func synthesizeVPCC(fromMatroskaPrivate priv: Data, track: VideoTrackInfo) -> Data {
        var profile: UInt8 = track.bitDepth >= 10 ? 2 : 0
        var level: UInt8 = 31
        var bitDepth: UInt8 = track.bitDepth
        var chromaSubsampling: UInt8 = 1 // 4:2:0 colocated
        var p = 0
        while p + 2 <= priv.count {
            let fid = priv[priv.startIndex + p]
            let flen = Int(priv[priv.startIndex + p + 1])
            p += 2
            guard flen >= 1, p + flen <= priv.count else { break }
            let v = priv[priv.startIndex + p]
            switch fid {
            case 1: profile = v
            case 2: level = v
            case 3: if v == 8 || v == 10 || v == 12 { bitDepth = v }
            case 4: chromaSubsampling = v & 0x07
            default: break
            }
            p += flen
        }
        let rangeBit: UInt8 = track.fullRange ? 1 : 0
        let packedDepthChromaRange: UInt8 = ((bitDepth & 0x0F) << 4) | ((chromaSubsampling & 0x07) << 1) | rangeBit
        return Data([
            0x01, 0x00, 0x00, 0x00, // version=1, flags=0
            profile,
            level,
            packedDepthChromaRange,
            track.colorPrimaries,
            track.transferCharacteristics,
            track.matrixCoefficients,
            0x00, 0x00, // codecIntializationDataSize = 0
        ])
    }

    /// Extracts an AV1 Sequence Header OBU (type = 1) from a raw AV1 keyframe and wraps it in an `av1C` record.
    private static func synthesizeAV1C(fromKeyframe data: Data, bitDepth: UInt8 = 8) -> Data? {
        var pos = 0
        let n = data.count
        while pos < n {
            let hdr = data[data.startIndex + pos]
            let obuType = (hdr >> 3) & 0x0F
            let hasExt = (hdr & 0x04) != 0
            let hasSize = (hdr & 0x02) != 0
            let startOfOBU = pos
            pos += 1
            if hasExt {
                guard pos < n else { return nil }
                pos += 1
            }
            var obuSize = n - pos
            if hasSize {
                var val: UInt64 = 0
                var shift: UInt64 = 0
                var valid = false
                for _ in 0..<8 {
                    guard pos < n else { return nil }
                    let b = data[data.startIndex + pos]
                    pos += 1
                    val |= UInt64(b & 0x7F) << shift
                    if (b & 0x80) == 0 {
                        valid = true
                        break
                    }
                    shift += 7
                }
                guard valid, val <= UInt64(n - pos) else { return nil }
                obuSize = Int(val)
            }
            let obuPayloadStart = pos
            let obuEnd = pos + obuSize
            guard obuEnd <= n else { return nil }

            if obuType == 1 && obuSize >= 3 {
                // Sequence Header OBU found: extract seq_profile (3 bits) and honor 8/10/12-bit track depth.
                let b0 = data[data.startIndex + obuPayloadStart]
                let seqProfile = (b0 >> 5) & 0x07
                let bdFlags: UInt8 = bitDepth >= 12 ? 0x6C : (bitDepth >= 10 ? 0x4C : 0x0C)
                var av1C = Data(capacity: 4 + (obuEnd - startOfOBU))
                av1C.append(0x81) // marker=1, version=1
                av1C.append((seqProfile << 5) | 0x08) // seq_profile + default level idx
                av1C.append(bdFlags) // high_bitdepth / twelve_bit + 4:2:0 defaults
                av1C.append(0x00)
                av1C.append(data.subdata(in: startOfOBU..<obuEnd))
                return av1C
            }
            pos = obuEnd
        }
        return nil
    }
}

private extension UInt64 {
    @inline(__always)
    func saturatingAdd(_ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = addingReportingOverflow(rhs)
        return overflow ? UInt64.max : sum
    }
}
