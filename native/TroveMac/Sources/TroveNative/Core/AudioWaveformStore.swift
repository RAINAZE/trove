import Accelerate
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

/// Embedded audio container tags & album artwork extracted strictly on-device without 3rd-party deps.
struct AudioEmbeddedMetadata: @unchecked Sendable {
    let artworkCGImage: CGImage?
    let artist: String?
    let album: String?
    let title: String?
    let bitrateKbps: Int?

    static let empty = AudioEmbeddedMetadata(
        artworkCGImage: nil,
        artist: nil,
        album: nil,
        title: nil,
        bitrateKbps: nil
    )
}

/// Dual-mode audio waveform peak store & broadcast-grade ITU-R BS.1770-4 / EBU R128 vDSP acoustic analyzer.
///
/// - **Writable libraries**: prioritizes 64-bar `cachedPeaks` hydrated from Rust's
///   `card_meta_slab` bit 3 (`audio_waveforms.peaks`) with zero disk/decode overhead.
/// - **Read-only / Eagle / Sync-Conflict / Offline libraries & Lightbox high-res (`>= 144` bars)**:
///   decodes off-main via `AVAudioFile` / 48 kHz stereo streaming `AVAssetReader` + `Accelerate/vDSP`
///   (computing exact K-weighted ITU-R BS.1770-4 Integrated LUFS, 4× polyphase FIR True Peak dBTP,
///   EBU Tech 3342 Loudness Range LRA, and stereo phase correlation) and caches compact `TWF3` binary
///   records strictly out-of-library under `<STATE_DIR>/thumbcache/waveforms/` (backward-compatible with
///   legacy `TWF1`/`TWF2`, honoring `TrovePaths.stateRoot()` / `TROVE_STATE_DIR` and `VaultCacheGate`,
///   writing 0 bytes to SQLite, In-Place dirs, or Private Vault disk caches).
final class AudioWaveformStore: @unchecked Sendable {
    static let shared = AudioWaveformStore()

    struct AcousticSummary: Equatable, Sendable {
        let peaks: [UInt8]
        let durationSec: Double
        let sampleRate: Double
        let channelCount: Int
        let rmsDBFS: Double
        let approxLUFS: Double
        let peakDBFS: Double
        /// 4× polyphase FIR oversampled True Peak (ITU-R BS.1770-4 Annex 2, dBTP).
        let truePeakDBTP: Double
        /// EBU Tech 3342 Loudness Range (3s Short-Term gated 95th − 10th percentile, LU).
        let loudnessRangeLU: Double
        /// Whole-track average stereo phase correlation `ρ ∈ [-1, +1]` (`nil` for mono or legacy caches).
        let stereoCorrelation: Double?
        /// Pure-vDSP zero-tag MIR analysis (12-dim CQT Chromagram -> Camelot key, SuperFlux BPM, stereo phase ρ).
        let mir: AudioMIRSummary?

        init(
            peaks: [UInt8],
            durationSec: Double,
            sampleRate: Double,
            channelCount: Int,
            rmsDBFS: Double,
            approxLUFS: Double,
            peakDBFS: Double,
            truePeakDBTP: Double? = nil,
            loudnessRangeLU: Double = 0.0,
            stereoCorrelation: Double? = nil,
            mir: AudioMIRSummary? = nil
        ) {
            self.peaks = peaks
            self.durationSec = durationSec
            self.sampleRate = sampleRate
            self.channelCount = channelCount
            self.rmsDBFS = rmsDBFS
            self.approxLUFS = approxLUFS
            self.peakDBFS = peakDBFS
            self.truePeakDBTP = truePeakDBTP ?? peakDBFS
            self.loudnessRangeLU = loudnessRangeLU
            self.stereoCorrelation = stereoCorrelation
            self.mir = mir
        }
    }

    private struct DiskRecord {
        let mtimeSec: Int64
        let formatVersion: UInt32
        let summary: AcousticSummary
    }

    private static let diskMagicLegacy: UInt32 = 0x5457_4631 // "TWF1" (used by legacy v1 & v2)
    private static let diskMagicV3: UInt32 = 0x5457_4633     // "TWF3" (v3: BS.1770-4 + True Peak + LRA + correlation)
    private static let diskVersionV1: UInt32 = 1
    private static let diskVersionV2: UInt32 = 2
    private static let diskVersionV3: UInt32 = 3
    private static let diskHeaderBytesV1 = 44
    private static let diskHeaderBytesV2 = 48
    private static let diskHeaderBytesV3 = 60
    private static let maxMemoryEntries = 2048
    private static let sequentialMaxFrames: AVAudioFramePosition = 4_800_000 // ~100s @ 48kHz
    private static let chunkFrameCapacity: AVAudioFrameCount = 32_768
    private static let maxDiskCacheBytes: Int64 = 128 * 1024 * 1024 // 128 MiB out-of-library cap

    private let lock = NSLock()
    private var memoryCache: [String: AcousticSummary] = [:]
    private var memoryOrder: [String] = []
    /// O(1) secondary lookup table keyed strictly by `itemId` for 120Hz Metal wall rendering.
    private var latestFloatPeaksByItemId: [String: [Float]] = [:]
    private var latestFloatPeaksOrder: [String] = []
    private var inFlightWaiters: [String: [CheckedContinuation<AcousticSummary?, Never>]] = [:]
    private var diskWriteCounter: Int = 0
    private let maintenanceQueue = DispatchQueue(label: "com.trove.native.waveform.lru", qos: .background)

    private init() {}

    // MARK: - O(1) Non-Blocking Wall Lookup (Pinned Cross-Worker Contract)

    /// O(1) lock-protected memory-only lookup of normalized `0...1` peaks for `itemId`.
    /// Never performs disk I/O or audio decoding — safe to call at 120Hz on the Metal wall render thread.
    func cachedMemoryPeaks(for itemId: String) -> [Float]? {
        guard !itemId.isEmpty, !VaultCacheGate.shared.isLockedVaultAsset(itemId: itemId) else { return nil }
        lock.lock()
        let hit = latestFloatPeaksByItemId[itemId]
        lock.unlock()
        return hit
    }

    /// Seeds normalized memory peaks for `itemId` from Rust `card_meta_slab` peaks so hovered audio
    /// tiles immediately display crisp waveform bars without waiting for Swift decoding.
    func seedMemoryPeaks(for itemId: String, u8Peaks: [UInt8]) {
        guard !itemId.isEmpty, !u8Peaks.isEmpty, !VaultCacheGate.shared.isLockedVaultAsset(itemId: itemId) else { return }
        let floats = u8Peaks.map { Float($0) / 255.0 }
        lock.lock()
        storeLatestFloatPeaksLocked(itemId: itemId, peaks: floats)
        lock.unlock()
    }

    /// P0-03: Immediately purges Private Vault waveform memory entries and any residual `.wf` disk files.
    func purgeVaultItems(_ itemIds: Set<String>) {
        guard !itemIds.isEmpty else { return }

        lock.withLock {
            for iid in itemIds {
                latestFloatPeaksByItemId.removeValue(forKey: iid)
            }
            latestFloatPeaksOrder.removeAll { itemIds.contains($0) }

            let keysToRemove = memoryCache.keys.filter { key in
                // memKey layout: "<cacheRoot.path>|<effectiveId>|<barCount>|<mtimeSec>"
                let parts = key.split(separator: "|", omittingEmptySubsequences: false)
                guard parts.count >= 2 else { return false }
                return itemIds.contains(String(parts[1]))
            }
            if !keysToRemove.isEmpty {
                let dropSet = Set(keysToRemove)
                for k in keysToRemove {
                    memoryCache.removeValue(forKey: k)
                }
                memoryOrder.removeAll { dropSet.contains($0) }
            }
        }

        let cacheRoot = waveformsCacheDir()
        let stemsByShard: [String: Set<String>] = itemIds.reduce(into: [:]) { acc, iid in
            let safeId = Self.sanitizedCacheStem(for: iid)
            let shard = Self.shardHex(for: safeId)
            acc[shard, default: []].insert("\(safeId)_")
        }
        maintenanceQueue.async {
            let fm = FileManager.default
            for (shard, prefixes) in stemsByShard {
                let shardDir = cacheRoot.appendingPathComponent(shard, isDirectory: true)
                guard let files = try? fm.contentsOfDirectory(at: shardDir, includingPropertiesForKeys: nil) else {
                    continue
                }
                for fileURL in files {
                    let name = fileURL.lastPathComponent
                    if prefixes.contains(where: { name.hasPrefix($0) }) {
                        try? fm.removeItem(at: fileURL)
                    }
                }
            }
        }
    }

    /// Out-of-library waveform cache root (`<STATE_DIR>/thumbcache/waveforms/`).
    /// Dynamically resolves `TrovePaths.stateRoot()` so `TROVE_STATE_DIR` overrides take effect immediately.
    func waveformsCacheDir() -> URL {
        TrovePaths.ensureDirectory(
            TrovePaths.stateRoot().appendingPathComponent("thumbcache/waveforms", isDirectory: true)
        )
    }

    /// 256-sharded binary cache path inside `waveformsCacheDir()` for `(assetId, barCount)`.
    func cachedFileURL(assetId: String, barCount: Int) -> URL {
        let bars = Self.clampBarCount(barCount)
        let safeId = Self.sanitizedCacheStem(for: assetId)
        let shard = Self.shardHex(for: safeId)
        return waveformsCacheDir()
            .appendingPathComponent(shard, isDirectory: true)
            .appendingPathComponent("\(safeId)_\(bars).wf")
    }

    /// Dual-mode async waveform peak loader.
    ///
    /// - Parameters:
    ///   - assetId: Stable library asset identifier (or path fallback for unindexed files).
    ///   - filePath: Local filesystem path to the audio asset.
    ///   - barCount: Desired number of waveform bars (typically `64`, `144`, or `256`).
    ///   - cachedPeaks: Optional pre-probed peaks from `card_meta_slab` bit 3.
    ///   - isWritable: `true` for writable managed/in-place libraries; `false` for read-only/Eagle/conflict/offline libraries.
    func loadPeaks(
        assetId: String,
        filePath: String,
        barCount: Int,
        cachedPeaks: [UInt8]? = nil,
        isWritable: Bool = true
    ) async -> [UInt8] {
        let effectiveId = assetId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? filePath : assetId
        if VaultCacheGate.shared.isLockedVaultAsset(itemId: effectiveId) {
            return []
        }
        let bars = Self.clampBarCount(barCount)

        // 1. Writable library fast-path: reuse slab-cached peaks for card/strip resolutions (<144 bars) with zero I/O.
        if isWritable, bars < 144, let cached = cachedPeaks, !cached.isEmpty, cached.count >= bars {
            let resampled = Self.resamplePeaks(cached, to: bars)
            if !assetId.isEmpty {
                seedMemoryPeaks(for: assetId, u8Peaks: resampled)
            }
            return resampled
        }

        if let summary = await loadSummaryCoalesced(assetId: assetId, filePath: filePath, barCount: bars) {
            return summary.peaks
        }
        if let cached = cachedPeaks, !cached.isEmpty {
            let resampled = Self.resamplePeaks(cached, to: bars)
            if !assetId.isEmpty {
                seedMemoryPeaks(for: assetId, u8Peaks: resampled)
            }
            return resampled
        }
        return []
    }

    /// Synchronous waveform loader for background decode workers (e.g. `MediaDecodePipeline` slow cover baker).
    func loadPeaksSync(
        assetId: String,
        filePath: String,
        barCount: Int,
        cachedPeaks: [UInt8]? = nil,
        isWritable: Bool = true
    ) -> [UInt8] {
        let effectiveId = assetId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? filePath : assetId
        if VaultCacheGate.shared.isLockedVaultAsset(itemId: effectiveId) {
            return []
        }

        let bars = Self.clampBarCount(barCount)
        if isWritable, bars < 144, let cached = cachedPeaks, !cached.isEmpty, cached.count >= bars {
            let resampled = Self.resamplePeaks(cached, to: bars)
            if !assetId.isEmpty {
                seedMemoryPeaks(for: assetId, u8Peaks: resampled)
            }
            return resampled
        }

        let mtimeSec = Self.fileMtimeSec(atPath: filePath)
        let cacheRoot = waveformsCacheDir()
        let memKey = "\(cacheRoot.path)|\(effectiveId)|\(bars)|\(mtimeSec)"
        let blockDiskCache = VaultCacheGate.shared.shouldBlockDiskWrite(itemId: effectiveId)

        if let hit = lookupMemory(key: memKey) {
            return hit.peaks
        }

        let diskURL = cachedFileURL(assetId: effectiveId, barCount: bars)
        if !blockDiskCache,
           let record = Self.readDiskRecord(at: diskURL),
           record.summary.peaks.count == bars,
           (mtimeSec == 0 || record.mtimeSec >= mtimeSec)
        {
            storeMemory(key: memKey, assetId: effectiveId, summary: record.summary)
            return record.summary.peaks
        }

        guard !filePath.isEmpty,
              !ICloudPlatformService.isDataless(path: filePath),
              FileManager.default.fileExists(atPath: filePath)
        else {
            if let cached = cachedPeaks, !cached.isEmpty {
                let resampled = Self.resamplePeaks(cached, to: bars)
                seedMemoryPeaks(for: effectiveId, u8Peaks: resampled)
                return resampled
            }
            return []
        }

        if let computed = Self.extractAcousticSummary(filePath: filePath, barCount: bars) {
            if !blockDiskCache {
                Self.writeDiskRecord(summary: computed, mtimeSec: mtimeSec, to: diskURL)
                scheduleLRUMaintenanceIfNeeded(root: cacheRoot)
            }
            storeMemory(key: memKey, assetId: effectiveId, summary: computed)
            return computed.peaks
        }

        if let cached = cachedPeaks, !cached.isEmpty {
            let resampled = Self.resamplePeaks(cached, to: bars)
            seedMemoryPeaks(for: effectiveId, u8Peaks: resampled)
            return resampled
        }
        return []
    }

    /// Async full acoustic summary (peaks + duration + sample rate + RMS dBFS + BS.1770-4 K-weighted LUFS
    /// + 4× True Peak dBTP + EBU Tech 3342 LRA + stereo correlation).
    /// Fully coalesced via `inFlightWaiters` with `loadPeaks` so concurrent callers share a single decode.
    func analyze(
        assetId: String,
        filePath: String,
        barCount: Int = 144,
        isWritable: Bool = true
    ) async -> AcousticSummary? {
        _ = isWritable // Always uses out-of-library waveform cache; zero writes to library SQLite.
        let effectiveId = assetId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? filePath : assetId
        if VaultCacheGate.shared.isLockedVaultAsset(itemId: effectiveId) {
            return nil
        }
        let bars = Self.clampBarCount(barCount)
        return await loadSummaryCoalesced(assetId: assetId, filePath: filePath, barCount: bars)
    }

    /// Pure offline `AVAudioFile + 48kHz AVAssetReader + Accelerate/vDSP` waveform, EBU R128, and zero-tag MIR extraction.
    func analyzeSync(filePath: String, barCount: Int = 144) -> AcousticSummary? {
        guard !filePath.isEmpty,
              !ICloudPlatformService.isDataless(path: filePath),
              FileManager.default.fileExists(atPath: filePath)
        else { return nil }
        return Self.extractAcousticSummary(filePath: filePath, barCount: Self.clampBarCount(barCount))
    }

    /// Fast cache-only MIR lookup (RAM -> out-of-library `TWF3` disk cache, zero audio decoding)
    /// used by `CamelotHarmonicMatcher` to revive harmonic matching for untagged samples/BGM.
    func cachedMIRSummary(assetId: String, filePath: String) -> AudioMIRSummary? {
        let effectiveId = assetId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? filePath : assetId
        guard !effectiveId.isEmpty, !VaultCacheGate.shared.isLockedVaultAsset(itemId: effectiveId) else {
            return nil
        }
        let mtimeSec = Self.fileMtimeSec(atPath: filePath)
        let cacheRoot = waveformsCacheDir()
        for bars in [144, 64, 256] {
            let memKey = "\(cacheRoot.path)|\(effectiveId)|\(bars)|\(mtimeSec)"
            if let hit = lookupMemory(key: memKey)?.mir {
                return hit
            }
        }
        guard !VaultCacheGate.shared.shouldBlockDiskWrite(itemId: effectiveId) else { return nil }
        for bars in [144, 64, 256] {
            let diskURL = cachedFileURL(assetId: effectiveId, barCount: bars)
            if let record = Self.readDiskRecord(at: diskURL),
               (mtimeSec == 0 || record.mtimeSec >= mtimeSec),
               let mir = record.summary.mir
            {
                let memKey = "\(cacheRoot.path)|\(effectiveId)|\(bars)|\(mtimeSec)"
                storeMemory(key: memKey, assetId: effectiveId, summary: record.summary)
                return mir
            }
        }
        return nil
    }

    /// Peak-preserving resampling between bar resolutions (max-pooling on downsample, linear on upsample).
    static func resamplePeaks(_ peaks: [UInt8], to targetCount: Int) -> [UInt8] {
        let target = clampBarCount(targetCount)
        guard !peaks.isEmpty else { return [] }
        if peaks.count == target {
            return peaks
        }
        var out = [UInt8](repeating: 0, count: target)
        if peaks.count > target {
            let srcCount = peaks.count
            for i in 0..<target {
                let start = (i * srcCount) / target
                let end = max(start + 1, ((i + 1) * srcCount) / target)
                var m: UInt8 = 0
                for j in start..<min(end, srcCount) {
                    if peaks[j] > m { m = peaks[j] }
                }
                out[i] = m
            }
        } else {
            let maxSrc = Double(peaks.count - 1)
            let denom = Double(max(1, target - 1))
            for i in 0..<target {
                let pos = (Double(i) / denom) * maxSrc
                let lo = Int(floor(pos))
                let hi = min(peaks.count - 1, lo + 1)
                let frac = pos - Double(lo)
                let val = Double(peaks[lo]) * (1.0 - frac) + Double(peaks[hi]) * frac
                out[i] = UInt8(max(0, min(255, Int(val.rounded()))))
            }
        }
        return out
    }

    func clearMemoryCache() {
        lock.withLock {
            memoryCache.removeAll()
            memoryOrder.removeAll()
            latestFloatPeaksByItemId.removeAll()
            latestFloatPeaksOrder.removeAll()
        }
    }

    // MARK: - Embedded Album Art & Container Tags (Zero 3rd-Party Deps, SF_DATALESS Safe)

    /// Synchronous embedded album artwork extractor for `MediaDecodePipeline` background cover baking.
    /// Supports ID3 APIC (MP3/AIFF), MP4/M4A `covr`, QuickTime artwork, and native FLAC `METADATA_BLOCK_PICTURE`.
    static func extractEmbeddedArtworkCGImage(filePath: String, maxPixelSize: Int = 512) -> CGImage? {
        guard !filePath.isEmpty,
              !ICloudPlatformService.isDataless(path: filePath),
              FileManager.default.fileExists(atPath: filePath)
        else { return nil }

        let url = URL(fileURLWithPath: filePath)
        let ext = url.pathExtension.lowercased()

        // Fast pure-Swift FLAC METADATA_BLOCK_PICTURE (type 6) reader (reads only header blocks, <1ms).
        if ext == "flac", let picData = extractFLACPictureData(at: url),
           let cg = decodeArtworkData(picData, maxPixelSize: maxPixelSize)
        {
            return cg
        }

        // Standard AVFoundation commonMetadata (MP3 ID3 APIC, M4A/MP4 covr, AIFF, WAV ID3).
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        for item in asset.commonMetadata where item.commonKey == .commonKeyArtwork {
            if let data = item.dataValue,
               let cg = decodeArtworkData(data, maxPixelSize: maxPixelSize)
            {
                return cg
            }
        }
        return nil
    }

    /// Async embedded tags & artwork extractor for `AudioStudioStageView` (off-main).
    static func extractEmbeddedMetadata(
        filePath: String,
        maxArtworkPixelSize: Int = 640
    ) async -> AudioEmbeddedMetadata {
        guard !filePath.isEmpty,
              !ICloudPlatformService.isDataless(path: filePath),
              FileManager.default.fileExists(atPath: filePath)
        else { return .empty }

        return await Task.detached(priority: .utility) { () -> AudioEmbeddedMetadata in
            let url = URL(fileURLWithPath: filePath)
            let ext = url.pathExtension.lowercased()
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])

            var artworkCG: CGImage? = nil
            var artist: String? = nil
            var album: String? = nil
            var title: String? = nil

            if ext == "flac", let picData = extractFLACPictureData(at: url) {
                artworkCG = decodeArtworkData(picData, maxPixelSize: maxArtworkPixelSize)
            }

            let common = (try? await asset.load(.commonMetadata)) ?? []
            for item in common {
                guard let key = item.commonKey else { continue }
                switch key {
                case .commonKeyArtwork:
                    if artworkCG == nil, let data = try? await item.load(.dataValue) {
                        artworkCG = decodeArtworkData(data, maxPixelSize: maxArtworkPixelSize)
                    }
                case .commonKeyArtist:
                    if artist == nil, let val = try? await item.load(.stringValue) {
                        let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { artist = trimmed }
                    }
                case .commonKeyAlbumName:
                    if album == nil, let val = try? await item.load(.stringValue) {
                        let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { album = trimmed }
                    }
                case .commonKeyTitle:
                    if title == nil, let val = try? await item.load(.stringValue) {
                        let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { title = trimmed }
                    }
                default:
                    break
                }
            }

            var bitrateKbps: Int? = nil
            if let tracks = try? await asset.loadTracks(withMediaType: .audio),
               let first = tracks.first,
               let rate = try? await first.load(.estimatedDataRate),
               rate.isFinite, rate > 0
            {
                bitrateKbps = max(1, Int((rate / 1000.0).rounded()))
            } else if let attrs = try? FileManager.default.attributesOfItem(atPath: filePath),
                      let bytes = (attrs[.size] as? NSNumber)?.doubleValue,
                      bytes > 0,
                      let cmDur = try? await asset.load(.duration)
            {
                let sec = CMTimeGetSeconds(cmDur)
                if sec.isFinite && sec > 0.1 {
                    bitrateKbps = max(1, Int(((bytes * 8.0) / sec / 1000.0).rounded()))
                }
            }

            return AudioEmbeddedMetadata(
                artworkCGImage: artworkCG,
                artist: artist,
                album: album,
                title: title,
                bitrateKbps: bitrateKbps
            )
        }.value
    }

    private static func decodeArtworkData(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard !data.isEmpty,
              let src = CGImageSourceCreateWithData(data as CFData, nil)
        else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Lightweight pure-Swift FLAC `METADATA_BLOCK_PICTURE` (block type 6) extractor.
    /// Reads strictly the metadata header blocks (bounded <= 8 MiB) without scanning audio frames.
    private static func extractFLACPictureData(at url: URL) -> Data? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let magic = try? fh.read(upToCount: 4),
              magic.count == 4,
              magic[0] == 0x66, magic[1] == 0x4C, magic[2] == 0x61, magic[3] == 0x43 // "fLaC"
        else { return nil }

        var fallbackPicture: Data? = nil
        for _ in 0..<64 {
            guard let hdr = try? fh.read(upToCount: 4), hdr.count == 4 else { break }
            let isLast = (hdr[0] & 0x80) != 0
            let blockType = hdr[0] & 0x7F
            let blockLen = (Int(hdr[1]) << 16) | (Int(hdr[2]) << 8) | Int(hdr[3])
            guard blockLen >= 0, blockLen <= 16 * 1024 * 1024 else { break }

            if blockType == 6 && blockLen > 32 {
                guard let payload = try? fh.read(upToCount: blockLen), payload.count == blockLen else { break }
                if let (picType, imgData) = parseFLACPictureBlock(payload) {
                    if picType == 3 { // Front Cover
                        return imgData
                    }
                    if fallbackPicture == nil {
                        fallbackPicture = imgData
                    }
                }
            } else {
                let currentOffset = (try? fh.offset()) ?? 0
                do {
                    try fh.seek(toOffset: currentOffset + UInt64(blockLen))
                } catch {
                    break
                }
            }
            if isLast { break }
        }
        return fallbackPicture
    }

    private static func parseFLACPictureBlock(_ data: Data) -> (UInt32, Data)? {
        func readBE32(_ offset: Int) -> UInt32? {
            guard offset >= 0, offset + 4 <= data.count else { return nil }
            let i = data.startIndex + offset
            return (UInt32(data[i]) << 24)
                | (UInt32(data[i + 1]) << 16)
                | (UInt32(data[i + 2]) << 8)
                | UInt32(data[i + 3])
        }
        guard let picType = readBE32(0),
              let mimeLen = readBE32(4)
        else { return nil }
        let descLenOffset = 8 + Int(mimeLen)
        guard let descLen = readBE32(descLenOffset) else { return nil }
        let dataLenOffset = descLenOffset + 4 + Int(descLen) + 16 // width/height/depth/colors (4x4 bytes)
        guard let dataLen = readBE32(dataLenOffset) else { return nil }
        let start = dataLenOffset + 4
        let end = start + Int(dataLen)
        guard dataLen > 0, end <= data.count else { return nil }
        return (picType, data.subdata(in: (data.startIndex + start)..<(data.startIndex + end)))
    }

    // MARK: - Unified Coalesced Summary Loader (Shared by loadPeaks & analyze)

    private func loadSummaryCoalesced(
        assetId: String,
        filePath: String,
        barCount: Int
    ) async -> AcousticSummary? {
        let effectiveId = assetId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? filePath : assetId
        if VaultCacheGate.shared.isLockedVaultAsset(itemId: effectiveId) {
            return nil
        }

        let mtimeSec = Self.fileMtimeSec(atPath: filePath)
        let cacheRoot = waveformsCacheDir()
        let memKey = "\(cacheRoot.path)|\(effectiveId)|\(barCount)|\(mtimeSec)"
        let blockDiskCache = VaultCacheGate.shared.shouldBlockDiskWrite(itemId: effectiveId)

        if let hit = lookupMemory(key: memKey) {
            return hit
        }

        var isLeader = false
        let coalesced: AcousticSummary? = await withCheckedContinuation { cont in
            lock.lock()
            if let hit = memoryCache[memKey] {
                lock.unlock()
                cont.resume(returning: hit)
                return
            }
            if var waiters = inFlightWaiters[memKey] {
                waiters.append(cont)
                inFlightWaiters[memKey] = waiters
                lock.unlock()
                return
            }
            inFlightWaiters[memKey] = []
            isLeader = true
            lock.unlock()
            cont.resume(returning: nil)
        }
        if let coalesced {
            return coalesced
        }
        guard isLeader else {
            return nil
        }

        let diskURL = cachedFileURL(assetId: effectiveId, barCount: barCount)
        let summary: AcousticSummary? = await Task.detached(priority: .userInitiated) { [weak self] () -> AcousticSummary? in
            if !blockDiskCache,
               let record = Self.readDiskRecord(at: diskURL),
               record.summary.peaks.count == barCount,
               (mtimeSec == 0 || record.mtimeSec >= mtimeSec)
            {
                return record.summary
            }

            guard !filePath.isEmpty,
                  !ICloudPlatformService.isDataless(path: filePath),
                  FileManager.default.fileExists(atPath: filePath)
            else {
                return nil
            }

            guard let computed = await Self.extractAcousticSummaryAsync(filePath: filePath, barCount: barCount) else {
                return nil
            }
            if !blockDiskCache && !VaultCacheGate.shared.shouldBlockDiskWrite(itemId: effectiveId) {
                Self.writeDiskRecord(summary: computed, mtimeSec: mtimeSec, to: diskURL)
                self?.scheduleLRUMaintenanceIfNeeded(root: cacheRoot)
            }
            return computed
        }.value

        if let summary, !VaultCacheGate.shared.isLockedVaultAsset(itemId: effectiveId) {
            storeMemory(key: memKey, assetId: effectiveId, summary: summary)
        }

        let waiters: [CheckedContinuation<AcousticSummary?, Never>] = lock.withLock {
            inFlightWaiters.removeValue(forKey: memKey) ?? []
        }
        for waiter in waiters {
            waiter.resume(returning: summary)
        }
        return summary
    }

    // MARK: - AVAudioFile / 48 kHz Stereo Streaming AVAssetReader + ITU-R BS.1770-4 / True Peak / LRA

    private static func extractAcousticSummaryAsync(filePath: String, barCount: Int) async -> AcousticSummary? {
        let url = URL(fileURLWithPath: filePath)
        if let audioFile = try? AVAudioFile(forReading: url) {
            let totalFrames = audioFile.length
            let format = audioFile.processingFormat
            let sampleRate = format.sampleRate
            let channels = Int(format.channelCount)
            if totalFrames > 0 && sampleRate > 0 && channels > 0 {
                let durationSec = Double(totalFrames) / sampleRate
                if totalFrames > sequentialMaxFrames {
                    if let streamed = await extractViaStreamingAssetReaderAsync(
                        url: url,
                        barCount: barCount,
                        nativeSampleRate: sampleRate,
                        nativeChannels: channels,
                        knownDuration: durationSec
                    ) {
                        return streamed
                    }
                    if let seq = extractLongTrackViaAudioFileSequential(
                        audioFile: audioFile,
                        barCount: barCount,
                        durationSec: durationSec
                    ) {
                        return seq
                    }
                } else if let shortRes = extractShortTrackViaAudioFile(
                    audioFile: audioFile,
                    barCount: barCount,
                    totalFrames: totalFrames,
                    sampleRate: sampleRate,
                    channels: channels,
                    durationSec: durationSec
                ) {
                    return shortRes
                }
            }
        }
        // Guaranteed fallback via AVAssetReader for AAC/M4A containers or formats where AVAudioFile
        // reports zero length or fails a frame read.
        return await extractViaStreamingAssetReaderAsync(
            url: url,
            barCount: barCount,
            nativeSampleRate: nil,
            nativeChannels: nil,
            knownDuration: nil
        )
    }

    private static func extractAcousticSummary(filePath: String, barCount: Int) -> AcousticSummary? {
        let url = URL(fileURLWithPath: filePath)
        if let audioFile = try? AVAudioFile(forReading: url) {
            let totalFrames = audioFile.length
            let format = audioFile.processingFormat
            let sampleRate = format.sampleRate
            let channels = Int(format.channelCount)
            if totalFrames > 0 && sampleRate > 0 && channels > 0 {
                let durationSec = Double(totalFrames) / sampleRate
                // For long tracks (> ~100s @ 48kHz), stream continuously at 48 kHz stereo via AVAssetReader
                // so K-weighting (1682 Hz high-shelf), 4x True Peak (dBTP), and EBU Tech 3342 LRA stay
                // broadcast-exact with < 2 MiB RAM and zero random VBR seek gaps!
                if totalFrames > sequentialMaxFrames {
                    if let streamed = extractViaStreamingAssetReader(
                        url: url,
                        barCount: barCount,
                        nativeSampleRate: sampleRate,
                        nativeChannels: channels,
                        knownDuration: durationSec
                    ) {
                        return streamed
                    }
                    // Fallback for OGG/Opus/CAF when AVAssetReader does not support the container: dense sequential/strided read.
                    if let seq = extractLongTrackViaAudioFileSequential(
                        audioFile: audioFile,
                        barCount: barCount,
                        durationSec: durationSec
                    ) {
                        return seq
                    }
                } else if let shortRes = extractShortTrackViaAudioFile(
                    audioFile: audioFile,
                    barCount: barCount,
                    totalFrames: totalFrames,
                    sampleRate: sampleRate,
                    channels: channels,
                    durationSec: durationSec
                ) {
                    return shortRes
                }
            }
        }
        // Fallback for containers AVAudioFile cannot open directly or fails mid-read (e.g. AAC/M4A/video-wrapped audio).
        return extractViaStreamingAssetReader(
            url: url,
            barCount: barCount,
            nativeSampleRate: nil,
            nativeChannels: nil,
            knownDuration: nil
        )
    }

    private static func extractShortTrackViaAudioFile(
        audioFile: AVAudioFile,
        barCount: Int,
        totalFrames: AVAudioFramePosition,
        sampleRate: Double,
        channels: Int,
        durationSec: Double
    ) -> AcousticSummary? {
        // Exact full-stream vDSP + ITU-R BS.1770-4 K-weighted + 4x True Peak + LRA pass for tracks <= 100s.
        var barPeaks = [Float](repeating: 0, count: barCount)
        var totalSumSq: Double = 0
        var totalSamplesCounted: Int64 = 0
        var overallPeak: Float = 0

        let loudnessMeter = BS1770LoudnessAccumulator(sampleRate: sampleRate, channelCount: channels)
        let truePeakMeter = PolyphaseTruePeakMeter(sampleRate: sampleRate, channelCount: channels)
        let stereoCorr = StereoCorrelationAccumulator()
        let mirAccum = AudioMIRStreamingAccumulator(sourceSampleRate: sampleRate)

        let cap = AVAudioFrameCount(min(AVAudioFramePosition(chunkFrameCapacity), totalFrames))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: cap) else {
            return nil
        }

        audioFile.framePosition = 0
        var processedFrames: AVAudioFramePosition = 0
        let framesPerBar = Double(totalFrames) / Double(barCount)

        while processedFrames < totalFrames {
            buffer.frameLength = 0
            do {
                try audioFile.read(into: buffer, frameCount: cap)
            } catch {
                break
            }
            let n = Int(buffer.frameLength)
            guard n > 0, let channelData = buffer.floatChannelData else { break }

            loudnessMeter.processNonInterleaved(channelData: channelData, channelCount: channels, frameCount: n)
            truePeakMeter.processNonInterleaved(channelData: channelData, channelCount: channels, frameCount: n)
            if channels >= 2 {
                stereoCorr.accumulate(left: channelData[0], right: channelData[1], frameCount: n)
            }
            if !mirAccum.isFull {
                mirAccum.appendNonInterleaved(channelData: channelData, channelCount: channels, frameCount: n)
            }

            for ch in 0..<channels {
                var chSumSq: Float = 0
                vDSP_svesq(channelData[ch], 1, &chSumSq, vDSP_Length(n))
                if chSumSq.isFinite {
                    totalSumSq += Double(chSumSq)
                }
            }
            totalSamplesCounted += Int64(n * channels)

            let chunkStart = processedFrames
            let chunkEnd = processedFrames + AVAudioFramePosition(n)

            if framesPerBar >= 1.0 {
                let firstBar = max(0, min(barCount - 1, Int(floor(Double(chunkStart) / framesPerBar))))
                let lastBar = max(firstBar, min(barCount - 1, Int(floor(Double(chunkEnd - 1) / framesPerBar))))
                for b in firstBar...lastBar {
                    let barStartFrame = AVAudioFramePosition(floor(Double(b) * framesPerBar))
                    let barEndFrame = max(barStartFrame + 1, AVAudioFramePosition(ceil(Double(b + 1) * framesPerBar)))
                    let lo = max(chunkStart, barStartFrame)
                    let hi = min(chunkEnd, barEndFrame)
                    let sliceCount = Int(hi - lo)
                    guard sliceCount > 0 else { continue }
                    let offset = Int(lo - chunkStart)
                    var peakVal = barPeaks[b]
                    for ch in 0..<channels {
                        var chMax: Float = 0
                        vDSP_maxmgv(channelData[ch].advanced(by: offset), 1, &chMax, vDSP_Length(sliceCount))
                        if chMax.isFinite && chMax > peakVal {
                            peakVal = chMax
                        }
                    }
                    barPeaks[b] = peakVal
                    if peakVal > overallPeak { overallPeak = peakVal }
                }
            } else {
                for b in 0..<barCount {
                    let globalFrame = min(totalFrames - 1, AVAudioFramePosition((Double(b) / Double(barCount)) * Double(totalFrames)))
                    guard globalFrame >= chunkStart && globalFrame < chunkEnd else { continue }
                    let offset = Int(globalFrame - chunkStart)
                    var peakVal = barPeaks[b]
                    for ch in 0..<channels {
                        let sample = abs(channelData[ch][offset])
                        if sample.isFinite && sample > peakVal {
                            peakVal = sample
                        }
                    }
                    barPeaks[b] = peakVal
                    if peakVal > overallPeak { overallPeak = peakVal }
                }
            }

            processedFrames = chunkEnd
        }

        guard totalSamplesCounted > 0 else { return nil }
        let corrVal = channels >= 2 ? stereoCorr.correlation() : nil
        return finalizeSummary(
            barPeaks: barPeaks,
            durationSec: durationSec,
            sampleRate: sampleRate,
            channels: channels,
            totalSumSq: totalSumSq,
            totalSamplesCounted: totalSamplesCounted,
            overallPeak: overallPeak,
            lufs: loudnessMeter.integratedLUFS(),
            truePeakLin: max(overallPeak, truePeakMeter.maxTruePeak),
            loudnessRangeLU: loudnessMeter.loudnessRangeLU(),
            stereoCorrelation: corrVal,
            mir: mirAccum.finalize(stereoCorrelation: corrVal)
        )
    }

    private final class SyncTrackMetaBox: @unchecked Sendable {
        var result: (track: AVAssetTrack, resolvedNativeCh: Int, durSec: Double)?
    }

    private static func loadStreamingTrackMetaAsync(
        asset: AVURLAsset,
        nativeChannels: Int?,
        knownDuration: Double?
    ) async -> (track: AVAssetTrack, resolvedNativeCh: Int, durSec: Double)? {
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio),
              let track = tracks.first
        else { return nil }
        let resolvedNativeCh: Int
        if let nc = nativeChannels, nc > 0 {
            resolvedNativeCh = nc
        } else if let descs = try? await track.load(.formatDescriptions),
                  let firstDesc = descs.first,
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(firstDesc)?.pointee,
                  asbd.mChannelsPerFrame > 0
        {
            resolvedNativeCh = Int(asbd.mChannelsPerFrame)
        } else {
            resolvedNativeCh = 2
        }
        let durSec: Double
        if let kd = knownDuration, kd > 0 {
            durSec = kd
        } else if let cmTime = try? await asset.load(.duration) {
            let cm = CMTimeGetSeconds(cmTime)
            durSec = (cm.isFinite && cm > 0) ? cm : 0
        } else {
            durSec = 0
        }
        return (track, resolvedNativeCh, durSec)
    }

    /// Continuous 48 kHz stereo (or mono for mono sources) Float32 streaming pass via `AVAssetReader`
    /// for long tracks `> 100s`. Computes broadcast-exact ITU-R BS.1770-4 Integrated LUFS (`< 0.1 LU`),
    /// 4× polyphase FIR True Peak (dBTP), EBU Tech 3342 Loudness Range (LRA), stereo correlation, and
    /// 100% transient-accurate waveform peaks with `< 2 MiB` RAM.
    private static func extractViaStreamingAssetReaderAsync(
        url: URL,
        barCount: Int,
        nativeSampleRate: Double?,
        nativeChannels: Int?,
        knownDuration: Double?
    ) async -> AcousticSummary? {
        let asset = AVURLAsset(url: url)
        guard let meta = await loadStreamingTrackMetaAsync(
            asset: asset,
            nativeChannels: nativeChannels,
            knownDuration: knownDuration
        ) else { return nil }
        return extractViaStreamingAssetReaderCore(
            asset: asset,
            track: meta.track,
            resolvedNativeCh: meta.resolvedNativeCh,
            nativeChannels: nativeChannels,
            durSec: meta.durSec,
            barCount: barCount,
            nativeSampleRate: nativeSampleRate
        )
    }

    private static func extractViaStreamingAssetReader(
        url: URL,
        barCount: Int,
        nativeSampleRate: Double?,
        nativeChannels: Int?,
        knownDuration: Double?
    ) -> AcousticSummary? {
        let asset = AVURLAsset(url: url)
        let box = SyncTrackMetaBox()
        let sema = DispatchSemaphore(value: 0)
        Task.detached(priority: .utility) {
            box.result = await Self.loadStreamingTrackMetaAsync(
                asset: asset,
                nativeChannels: nativeChannels,
                knownDuration: knownDuration
            )
            sema.signal()
        }
        sema.wait()
        guard let meta = box.result else { return nil }
        return extractViaStreamingAssetReaderCore(
            asset: asset,
            track: meta.track,
            resolvedNativeCh: meta.resolvedNativeCh,
            nativeChannels: nativeChannels,
            durSec: meta.durSec,
            barCount: barCount,
            nativeSampleRate: nativeSampleRate
        )
    }

    private static func extractViaStreamingAssetReaderCore(
        asset: AVURLAsset,
        track: AVAssetTrack,
        resolvedNativeCh: Int,
        nativeChannels: Int?,
        durSec: Double,
        barCount: Int,
        nativeSampleRate: Double?
    ) -> AcousticSummary? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let targetSR: Double = 48_000.0
        let targetChannels = min(2, max(1, resolvedNativeCh))

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSR,
            AVNumberOfChannelsKey: targetChannels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        let hasKnownDuration = durSec > 0.01
        let estimatedTotalFrames = max(Double(barCount), durSec * targetSR)
        var barPeaks = [Float](repeating: 0, count: barCount)
        // When container duration is missing (durSec == 0), accumulate fine-grained 1024-frame peaks
        // so we can redistribute accurately across `barCount` once the stream ends.
        var dynamicWindowPeaks: [Float] = []
        let dynamicWindowFrames = 1024
        var totalSumSq: Double = 0
        var totalSamplesCounted: Int64 = 0
        var overallPeak: Float = 0
        let loudnessMeter = BS1770LoudnessAccumulator(sampleRate: targetSR, channelCount: targetChannels)
        let truePeakMeter = PolyphaseTruePeakMeter(sampleRate: targetSR, channelCount: targetChannels)
        let stereoCorr = StereoCorrelationAccumulator()
        let mirAccum = AudioMIRStreamingAccumulator(sourceSampleRate: targetSR)

        var processedFrames: Int64 = 0
        let framesPerBar = max(1.0, estimatedTotalFrames / Double(barCount))
        var interleavedScratch: [Float] = []
        var leftScratch: [Float] = []
        var rightScratch: [Float] = []

        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let byteLength = CMBlockBufferGetDataLength(blockBuffer)
            let sampleCount = byteLength / MemoryLayout<Float>.size
            let frameCount = sampleCount / targetChannels
            guard frameCount > 0 else { continue }
            let usedSamples = frameCount * targetChannels
            let copyBytes = usedSamples * MemoryLayout<Float>.size

            if interleavedScratch.count < usedSamples {
                interleavedScratch = [Float](repeating: 0, count: usedSamples)
            }
            let copyStatus: OSStatus = interleavedScratch.withUnsafeMutableBytes { dstBytes in
                guard let dstBase = dstBytes.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
                return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: copyBytes, destination: dstBase)
            }
            guard copyStatus == kCMBlockBufferNoErr else { continue }

            let chunkStart = processedFrames
            let chunkEnd = processedFrames + Int64(frameCount)
            let firstBar = max(0, min(barCount - 1, Int(floor(Double(chunkStart) / framesPerBar))))
            let lastBar = max(firstBar, min(barCount - 1, Int(floor(Double(chunkEnd - 1) / framesPerBar))))

            if targetChannels == 1 {
                interleavedScratch.withUnsafeBufferPointer { fBuf in
                    guard let monoPtr = fBuf.baseAddress else { return }
                    loudnessMeter.processMono(monoPtr, frameCount: frameCount)
                    truePeakMeter.processChannel(monoPtr, channelIndex: 0, frameCount: frameCount)
                    if !mirAccum.isFull {
                        mirAccum.appendMono(monoPtr, frameCount: frameCount)
                    }

                    var chSumSq: Float = 0
                    vDSP_svesq(monoPtr, 1, &chSumSq, vDSP_Length(frameCount))
                    if chSumSq.isFinite { totalSumSq += Double(chSumSq) }

                    if hasKnownDuration {
                        for b in firstBar...lastBar {
                            let barStart = Int64(floor(Double(b) * framesPerBar))
                            let barEnd = max(barStart + 1, Int64(ceil(Double(b + 1) * framesPerBar)))
                            let lo = max(chunkStart, barStart)
                            let hi = min(chunkEnd, barEnd)
                            let sliceCount = Int(hi - lo)
                            guard sliceCount > 0 else { continue }
                            let offset = Int(lo - chunkStart)
                            var segMax: Float = 0
                            vDSP_maxmgv(monoPtr.advanced(by: offset), 1, &segMax, vDSP_Length(sliceCount))
                            if segMax.isFinite && segMax > barPeaks[b] {
                                barPeaks[b] = segMax
                            }
                            if segMax > overallPeak { overallPeak = segMax }
                        }
                    } else {
                        var off = 0
                        while off < frameCount {
                            let cnt = min(dynamicWindowFrames, frameCount - off)
                            var segMax: Float = 0
                            vDSP_maxmgv(monoPtr.advanced(by: off), 1, &segMax, vDSP_Length(cnt))
                            let clean = segMax.isFinite ? segMax : 0
                            dynamicWindowPeaks.append(clean)
                            if clean > overallPeak { overallPeak = clean }
                            off += cnt
                        }
                    }
                }
            } else {
                if leftScratch.count < frameCount {
                    leftScratch = [Float](repeating: 0, count: frameCount)
                    rightScratch = [Float](repeating: 0, count: frameCount)
                }
                interleavedScratch.withUnsafeBufferPointer { iBuf in
                    leftScratch.withUnsafeMutableBufferPointer { lBuf in
                        rightScratch.withUnsafeMutableBufferPointer { rBuf in
                            guard let iBase = iBuf.baseAddress,
                                  let lBase = lBuf.baseAddress,
                                  let rBase = rBuf.baseAddress
                            else { return }

                            // SIMD stereo deinterleave via vDSP_ctoz ([L0,R0,L1,R1,...] -> L[], R[]).
                            var split = DSPSplitComplex(realp: lBase, imagp: rBase)
                            iBase.withMemoryRebound(to: DSPComplex.self, capacity: frameCount) { cPtr in
                                vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(frameCount))
                            }

                            loudnessMeter.processStereo(left: lBase, right: rBase, frameCount: frameCount)
                            truePeakMeter.processChannel(lBase, channelIndex: 0, frameCount: frameCount)
                            truePeakMeter.processChannel(rBase, channelIndex: 1, frameCount: frameCount)
                            stereoCorr.accumulate(left: lBase, right: rBase, frameCount: frameCount)
                            if !mirAccum.isFull {
                                mirAccum.appendStereo(left: lBase, right: rBase, frameCount: frameCount)
                            }

                            var sumL: Float = 0
                            var sumR: Float = 0
                            vDSP_svesq(lBase, 1, &sumL, vDSP_Length(frameCount))
                            vDSP_svesq(rBase, 1, &sumR, vDSP_Length(frameCount))
                            if sumL.isFinite { totalSumSq += Double(sumL) }
                            if sumR.isFinite { totalSumSq += Double(sumR) }

                            if hasKnownDuration {
                                for b in firstBar...lastBar {
                                    let barStart = Int64(floor(Double(b) * framesPerBar))
                                    let barEnd = max(barStart + 1, Int64(ceil(Double(b + 1) * framesPerBar)))
                                    let lo = max(chunkStart, barStart)
                                    let hi = min(chunkEnd, barEnd)
                                    let sliceCount = Int(hi - lo)
                                    guard sliceCount > 0 else { continue }
                                    let offset = Int(lo - chunkStart)
                                    var maxL: Float = 0
                                    var maxR: Float = 0
                                    vDSP_maxmgv(lBase.advanced(by: offset), 1, &maxL, vDSP_Length(sliceCount))
                                    vDSP_maxmgv(rBase.advanced(by: offset), 1, &maxR, vDSP_Length(sliceCount))
                                    let segMax = max(maxL.isFinite ? maxL : 0, maxR.isFinite ? maxR : 0)
                                    if segMax > barPeaks[b] {
                                        barPeaks[b] = segMax
                                    }
                                    if segMax > overallPeak { overallPeak = segMax }
                                }
                            } else {
                                var off = 0
                                while off < frameCount {
                                    let cnt = min(dynamicWindowFrames, frameCount - off)
                                    var maxL: Float = 0
                                    var maxR: Float = 0
                                    vDSP_maxmgv(lBase.advanced(by: off), 1, &maxL, vDSP_Length(cnt))
                                    vDSP_maxmgv(rBase.advanced(by: off), 1, &maxR, vDSP_Length(cnt))
                                    let segMax = max(maxL.isFinite ? maxL : 0, maxR.isFinite ? maxR : 0)
                                    dynamicWindowPeaks.append(segMax)
                                    if segMax > overallPeak { overallPeak = segMax }
                                    off += cnt
                                }
                            }
                        }
                    }
                }
            }

            processedFrames += Int64(frameCount)
            totalSamplesCounted += Int64(usedSamples)
        }

        guard totalSamplesCounted > 0 else { return nil }
        if !hasKnownDuration && !dynamicWindowPeaks.isEmpty {
            let srcN = dynamicWindowPeaks.count
            for b in 0..<barCount {
                let s = (b * srcN) / barCount
                let e = max(s + 1, ((b + 1) * srcN) / barCount)
                var m: Float = 0
                for j in s..<min(e, srcN) {
                    if dynamicWindowPeaks[j] > m { m = dynamicWindowPeaks[j] }
                }
                barPeaks[b] = m
            }
        }
        let finalDuration = durSec > 0 ? durSec : (Double(processedFrames) / targetSR)
        let corrVal = targetChannels >= 2 ? stereoCorr.correlation() : nil
        return finalizeSummary(
            barPeaks: barPeaks,
            durationSec: finalDuration,
            sampleRate: nativeSampleRate ?? targetSR,
            channels: nativeChannels ?? targetChannels,
            totalSumSq: totalSumSq,
            totalSamplesCounted: totalSamplesCounted,
            overallPeak: overallPeak,
            lufs: loudnessMeter.integratedLUFS(),
            truePeakLin: max(overallPeak, truePeakMeter.maxTruePeak),
            loudnessRangeLU: loudnessMeter.loudnessRangeLU(),
            stereoCorrelation: corrVal,
            mir: mirAccum.finalize(stereoCorrelation: corrVal)
        )
    }

    /// Fallback for long OGG/Opus/CAF tracks if `AVAssetReader` does not support the container:
    /// reads full sequential chunks up to 12 minutes, else dense multi-subwindow spans across each bar.
    private static func extractLongTrackViaAudioFileSequential(
        audioFile: AVAudioFile,
        barCount: Int,
        durationSec: Double
    ) -> AcousticSummary? {
        let format = audioFile.processingFormat
        let sampleRate = format.sampleRate
        let channels = Int(format.channelCount)
        let totalFrames = audioFile.length
        guard totalFrames > 0, sampleRate > 0, channels > 0 else { return nil }

        // For tracks <= 12 minutes, sequential read in 64k chunks is still very fast and 100% continuous.
        let sequentialCapFrames: AVAudioFramePosition = Int64(sampleRate * 720.0)
        var barPeaks = [Float](repeating: 0, count: barCount)
        var totalSumSq: Double = 0
        var totalSamplesCounted: Int64 = 0
        var overallPeak: Float = 0
        let loudnessMeter = BS1770LoudnessAccumulator(sampleRate: sampleRate, channelCount: channels)
        let truePeakMeter = PolyphaseTruePeakMeter(sampleRate: sampleRate, channelCount: channels)
        let stereoCorr = StereoCorrelationAccumulator()
        let mirAccum = AudioMIRStreamingAccumulator(sourceSampleRate: sampleRate)

        if totalFrames <= sequentialCapFrames {
            let cap: AVAudioFrameCount = 65_536
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: cap) else { return nil }
            audioFile.framePosition = 0
            var processedFrames: AVAudioFramePosition = 0
            let framesPerBar = Double(totalFrames) / Double(barCount)

            while processedFrames < totalFrames {
                buffer.frameLength = 0
                do {
                    try audioFile.read(into: buffer, frameCount: cap)
                } catch {
                    break
                }
                let n = Int(buffer.frameLength)
                guard n > 0, let channelData = buffer.floatChannelData else { break }
                loudnessMeter.processNonInterleaved(channelData: channelData, channelCount: channels, frameCount: n)
                truePeakMeter.processNonInterleaved(channelData: channelData, channelCount: channels, frameCount: n)
                if channels >= 2 {
                    stereoCorr.accumulate(left: channelData[0], right: channelData[1], frameCount: n)
                }
                if !mirAccum.isFull {
                    mirAccum.appendNonInterleaved(channelData: channelData, channelCount: channels, frameCount: n)
                }
                for ch in 0..<channels {
                    var chSumSq: Float = 0
                    vDSP_svesq(channelData[ch], 1, &chSumSq, vDSP_Length(n))
                    if chSumSq.isFinite { totalSumSq += Double(chSumSq) }
                }
                totalSamplesCounted += Int64(n * channels)

                let chunkStart = processedFrames
                let chunkEnd = processedFrames + AVAudioFramePosition(n)
                let firstBar = max(0, min(barCount - 1, Int(floor(Double(chunkStart) / framesPerBar))))
                let lastBar = max(firstBar, min(barCount - 1, Int(floor(Double(chunkEnd - 1) / framesPerBar))))
                for b in firstBar...lastBar {
                    let barStart = AVAudioFramePosition(floor(Double(b) * framesPerBar))
                    let barEnd = max(barStart + 1, AVAudioFramePosition(ceil(Double(b + 1) * framesPerBar)))
                    let lo = max(chunkStart, barStart)
                    let hi = min(chunkEnd, barEnd)
                    let sliceCount = Int(hi - lo)
                    guard sliceCount > 0 else { continue }
                    let offset = Int(lo - chunkStart)
                    var peakVal = barPeaks[b]
                    for ch in 0..<channels {
                        var chMax: Float = 0
                        vDSP_maxmgv(channelData[ch].advanced(by: offset), 1, &chMax, vDSP_Length(sliceCount))
                        if chMax.isFinite && chMax > peakVal { peakVal = chMax }
                    }
                    barPeaks[b] = peakVal
                    if peakVal > overallPeak { overallPeak = peakVal }
                }
                processedFrames = chunkEnd
            }
        } else {
            // Very long (>12m) non-AVAssetReader tracks: 4 evenly-spaced strided subwindows per bar.
            let subWindowsPerBar = 4
            let framesPerBar = totalFrames / AVAudioFramePosition(barCount)
            let subWindowFrames = AVAudioFrameCount(max(64, min(8_192, framesPerBar / AVAudioFramePosition(subWindowsPerBar))))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: subWindowFrames) else { return nil }

            for b in 0..<barCount {
                let barOrigin = (totalFrames * AVAudioFramePosition(b)) / AVAudioFramePosition(barCount)
                var barPeak: Float = 0
                for sw in 0..<subWindowsPerBar {
                    let offsetInBar = (framesPerBar * AVAudioFramePosition(sw)) / AVAudioFramePosition(subWindowsPerBar)
                    let targetFrame = min(max(0, totalFrames - AVAudioFramePosition(subWindowFrames)), barOrigin + offsetInBar)
                    audioFile.framePosition = targetFrame
                    buffer.frameLength = 0
                    do {
                        try audioFile.read(into: buffer, frameCount: subWindowFrames)
                    } catch {
                        continue
                    }
                    let n = Int(buffer.frameLength)
                    guard n > 0, let channelData = buffer.floatChannelData else { continue }
                    loudnessMeter.processNonInterleaved(channelData: channelData, channelCount: channels, frameCount: n)
                    truePeakMeter.resetHistory()
                    truePeakMeter.processNonInterleaved(channelData: channelData, channelCount: channels, frameCount: n)
                    if channels >= 2 {
                        stereoCorr.accumulate(left: channelData[0], right: channelData[1], frameCount: n)
                    }
                    for ch in 0..<channels {
                        var chMax: Float = 0
                        var chSumSq: Float = 0
                        vDSP_maxmgv(channelData[ch], 1, &chMax, vDSP_Length(n))
                        vDSP_svesq(channelData[ch], 1, &chSumSq, vDSP_Length(n))
                        if chMax.isFinite && chMax > barPeak { barPeak = chMax }
                        if chSumSq.isFinite { totalSumSq += Double(chSumSq) }
                    }
                    totalSamplesCounted += Int64(n * channels)
                }
                barPeaks[b] = barPeak
                if barPeak > overallPeak { overallPeak = barPeak }
            }
        }

        guard totalSamplesCounted > 0 else { return nil }
        let corrVal = channels >= 2 ? stereoCorr.correlation() : nil
        return finalizeSummary(
            barPeaks: barPeaks,
            durationSec: durationSec,
            sampleRate: sampleRate,
            channels: channels,
            totalSumSq: totalSumSq,
            totalSamplesCounted: totalSamplesCounted,
            overallPeak: overallPeak,
            lufs: loudnessMeter.integratedLUFS(),
            truePeakLin: max(overallPeak, truePeakMeter.maxTruePeak),
            loudnessRangeLU: loudnessMeter.loudnessRangeLU(),
            stereoCorrelation: corrVal,
            mir: mirAccum.finalize(stereoCorrelation: corrVal)
        )
    }

    private static func finalizeSummary(
        barPeaks: [Float],
        durationSec: Double,
        sampleRate: Double,
        channels: Int,
        totalSumSq: Double,
        totalSamplesCounted: Int64,
        overallPeak: Float,
        lufs: Double?,
        truePeakLin: Float,
        loudnessRangeLU: Double,
        stereoCorrelation: Double?,
        mir: AudioMIRSummary? = nil
    ) -> AcousticSummary {
        let u8Peaks: [UInt8] = barPeaks.map { raw in
            let clamped = max(0.0, min(1.0, Double(raw.isFinite ? raw : 0)))
            return UInt8(max(0, min(255, Int((clamped * 255.0).rounded()))))
        }
        let meanSquare = totalSumSq / Double(max(1, totalSamplesCounted))
        let rms = sqrt(max(0.0, meanSquare))
        let rmsDBFS = rms > 1e-6 ? max(-96.0, min(0.0, 20.0 * log10(rms))) : -96.0
        let peakDBFS = overallPeak > 1e-6 ? max(-96.0, min(0.0, 20.0 * log10(Double(overallPeak)))) : -96.0
        let safeTP = max(overallPeak, truePeakLin.isFinite ? truePeakLin : 0)
        let truePeakDBTP = safeTP > 1e-6 ? max(-96.0, min(18.0, 20.0 * log10(Double(safeTP)))) : -96.0
        let fallbackLUFS = meanSquare > 1e-12
            ? max(-70.0, min(12.0, -0.691 + 10.0 * log10(meanSquare)))
            : -70.0
        let approxLUFS = lufs ?? fallbackLUFS
        let safeLRA = loudnessRangeLU.isFinite ? max(0.0, min(60.0, loudnessRangeLU)) : 0.0
        let safeCorr = stereoCorrelation.flatMap { $0.isFinite ? max(-1.0, min(1.0, $0)) : nil }

        return AcousticSummary(
            peaks: u8Peaks,
            durationSec: durationSec,
            sampleRate: sampleRate,
            channelCount: channels,
            rmsDBFS: rmsDBFS,
            approxLUFS: approxLUFS,
            peakDBFS: peakDBFS,
            truePeakDBTP: truePeakDBTP,
            loudnessRangeLU: safeLRA,
            stereoCorrelation: safeCorr,
            mir: mir
        )
    }

    // MARK: - Memory & Binary Disk Cache Helpers (`TWF3`, Backward-Compatible with `TWF1` & `TWF2`)

    private func lookupMemory(key: String) -> AcousticSummary? {
        lock.withLock {
            memoryCache[key]
        }
    }

    private func storeMemory(key: String, assetId: String, summary: AcousticSummary) {
        let floats = summary.peaks.map { Float($0) / 255.0 }
        lock.withLock {
            memoryCache[key] = summary
            if let idx = memoryOrder.firstIndex(of: key) {
                memoryOrder.remove(at: idx)
            }
            memoryOrder.append(key)
            while memoryOrder.count > Self.maxMemoryEntries {
                let victim = memoryOrder.removeFirst()
                memoryCache.removeValue(forKey: victim)
            }
            storeLatestFloatPeaksLocked(itemId: assetId, peaks: floats)
        }
    }

    private func storeLatestFloatPeaksLocked(itemId: String, peaks: [Float]) {
        guard !itemId.isEmpty, !peaks.isEmpty else { return }
        latestFloatPeaksByItemId[itemId] = peaks
        if let idx = latestFloatPeaksOrder.firstIndex(of: itemId) {
            latestFloatPeaksOrder.remove(at: idx)
        }
        latestFloatPeaksOrder.append(itemId)
        while latestFloatPeaksOrder.count > Self.maxMemoryEntries {
            let victim = latestFloatPeaksOrder.removeFirst()
            latestFloatPeaksByItemId.removeValue(forKey: victim)
        }
    }

    private static func readDiskRecord(at url: URL) -> DiskRecord? {
        guard let data = try? Data(contentsOf: url), data.count >= diskHeaderBytesV1 else {
            return nil
        }
        let magic = readLEUInt32(data, at: 0)
        let version = readLEUInt32(data, at: 4)
        let isV3 = (magic == diskMagicV3 && version == diskVersionV3)
        let isLegacyV12 = (magic == diskMagicLegacy && (version == diskVersionV1 || version == diskVersionV2))
        guard isV3 || isLegacyV12 else { return nil }

        let mtimeSec = Int64(bitPattern: readLEUInt64(data, at: 8))
        let durationSec = Double(bitPattern: readLEUInt64(data, at: 16))
        let sampleRate = Double(readLEUInt32(data, at: 24))
        let channelCount = Int(readLEUInt32(data, at: 28))
        let rmsDBFS = Double(Float(bitPattern: readLEUInt32(data, at: 32)))
        let approxLUFS = Double(Float(bitPattern: readLEUInt32(data, at: 36)))

        let count: Int
        let headerBytes: Int
        let peakDBFS: Double
        let truePeakDBTP: Double
        let loudnessRangeLU: Double
        let stereoCorrelation: Double?

        if isV3 {
            guard data.count >= diskHeaderBytesV3 else { return nil }
            let storedPeak = Double(Float(bitPattern: readLEUInt32(data, at: 40)))
            let storedTP = Double(Float(bitPattern: readLEUInt32(data, at: 44)))
            let storedLRA = Double(Float(bitPattern: readLEUInt32(data, at: 48)))
            let storedCorr = Double(Float(bitPattern: readLEUInt32(data, at: 52)))
            count = Int(readLEUInt32(data, at: 56))
            headerBytes = diskHeaderBytesV3
            peakDBFS = storedPeak.isFinite ? max(-96.0, min(0.0, storedPeak)) : -96.0
            truePeakDBTP = storedTP.isFinite ? max(-96.0, min(18.0, storedTP)) : peakDBFS
            loudnessRangeLU = storedLRA.isFinite ? max(0.0, min(60.0, storedLRA)) : 0.0
            stereoCorrelation = storedCorr.isFinite ? max(-1.0, min(1.0, storedCorr)) : nil
        } else if version == diskVersionV2 {
            guard data.count >= diskHeaderBytesV2 else { return nil }
            let storedPeak = Double(Float(bitPattern: readLEUInt32(data, at: 40)))
            count = Int(readLEUInt32(data, at: 44))
            headerBytes = diskHeaderBytesV2
            peakDBFS = storedPeak.isFinite ? max(-96.0, min(0.0, storedPeak)) : -96.0
            truePeakDBTP = peakDBFS
            loudnessRangeLU = 0.0
            stereoCorrelation = nil
        } else {
            count = Int(readLEUInt32(data, at: 40))
            headerBytes = diskHeaderBytesV1
            peakDBFS = .nan
            truePeakDBTP = .nan
            loudnessRangeLU = 0.0
            stereoCorrelation = nil
        }

        let baseSize = headerBytes + count
        let hasMIRTrailer = isV3 && (data.count == baseSize + AudioMIRSummary.trailerByteSize)
        guard count >= 16, count <= 1024, (data.count == baseSize || hasMIRTrailer) else {
            return nil
        }
        let peaks = Array(data[headerBytes..<baseSize])
        let decodedMIR: AudioMIRSummary? = hasMIRTrailer
            ? AudioMIRSummary.decodeTrailer(
                data.subdata(in: baseSize..<(baseSize + AudioMIRSummary.trailerByteSize)),
                stereoCorrelation: stereoCorrelation
            )
            : nil
        let resolvedPeakDBFS: Double
        if peakDBFS.isFinite {
            resolvedPeakDBFS = peakDBFS
        } else {
            let maxPeakByte = peaks.max() ?? 0
            let peakLin = Double(maxPeakByte) / 255.0
            resolvedPeakDBFS = peakLin > 1e-6 ? max(-96.0, min(0.0, 20.0 * log10(peakLin))) : -96.0
        }
        let resolvedTP = truePeakDBTP.isFinite ? truePeakDBTP : resolvedPeakDBFS

        return DiskRecord(
            mtimeSec: mtimeSec,
            formatVersion: version,
            summary: AcousticSummary(
                peaks: peaks,
                durationSec: durationSec.isFinite ? durationSec : 0,
                sampleRate: sampleRate,
                channelCount: max(1, channelCount),
                rmsDBFS: rmsDBFS.isFinite ? rmsDBFS : -96.0,
                approxLUFS: approxLUFS.isFinite ? approxLUFS : -70.0,
                peakDBFS: resolvedPeakDBFS,
                truePeakDBTP: resolvedTP,
                loudnessRangeLU: loudnessRangeLU,
                stereoCorrelation: stereoCorrelation,
                mir: decodedMIR
            )
        )
    }

    private static func writeDiskRecord(summary: AcousticSummary, mtimeSec: Int64, to url: URL) {
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var data = Data()
        data.reserveCapacity(diskHeaderBytesV3 + summary.peaks.count + (summary.mir != nil ? AudioMIRSummary.trailerByteSize : 0))
        appendLEUInt32(&data, diskMagicV3)
        appendLEUInt32(&data, diskVersionV3)
        appendLEUInt64(&data, UInt64(bitPattern: mtimeSec))
        appendLEUInt64(&data, summary.durationSec.bitPattern)
        appendLEUInt32(&data, UInt32(max(0, min(Double(UInt32.max), summary.sampleRate.rounded()))))
        appendLEUInt32(&data, UInt32(max(1, min(64, summary.channelCount))))
        appendLEUInt32(&data, Float(summary.rmsDBFS).bitPattern)
        appendLEUInt32(&data, Float(summary.approxLUFS).bitPattern)
        appendLEUInt32(&data, Float(summary.peakDBFS).bitPattern)
        appendLEUInt32(&data, Float(summary.truePeakDBTP).bitPattern)
        appendLEUInt32(&data, Float(summary.loudnessRangeLU).bitPattern)
        let corrFloat: Float = summary.stereoCorrelation.map { Float($0) } ?? .nan
        appendLEUInt32(&data, corrFloat.bitPattern)
        appendLEUInt32(&data, UInt32(summary.peaks.count))
        data.append(contentsOf: summary.peaks)
        if let mir = summary.mir {
            data.append(mir.encodeTrailer())
        }
        try? data.write(to: url, options: .atomic)
    }

    private func scheduleLRUMaintenanceIfNeeded(root: URL) {
        let shouldPrune: Bool = lock.withLock {
            diskWriteCounter += 1
            return (diskWriteCounter % 128) == 0
        }
        guard shouldPrune else { return }
        maintenanceQueue.async {
            Self.enforceDiskCacheCap(root: root, maxBytes: Self.maxDiskCacheBytes)
        }
    }

    private static func enforceDiskCacheCap(root: URL, maxBytes: Int64) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .contentAccessDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var entries: [(url: URL, size: Int64, date: Date)] = []
        var totalBytes: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .contentAccessDateKey, .isRegularFileKey]),
                  vals.isRegularFile == true
            else { continue }
            let sz = Int64(vals.fileSize ?? 0)
            let dt = vals.contentAccessDate ?? vals.contentModificationDate ?? .distantPast
            totalBytes += sz
            entries.append((fileURL, sz, dt))
        }
        guard totalBytes > maxBytes else { return }
        let targetBytes = (maxBytes * 80) / 100
        entries.sort { $0.date < $1.date }
        for e in entries {
            if totalBytes <= targetBytes { break }
            try? fm.removeItem(at: e.url)
            totalBytes -= e.size
        }
    }

    private static func clampBarCount(_ barCount: Int) -> Int {
        max(16, min(1024, barCount))
    }

    private static func fileMtimeSec(atPath path: String) -> Int64 {
        guard !path.isEmpty else { return 0 }
        var st = stat()
        guard stat(path, &st) == 0 else { return 0 }
        return Int64(st.st_mtimespec.tv_sec)
    }

    private static func fnv64(_ s: String) -> UInt64 {
        var h: UInt64 = 1469598103934665603
        for b in s.utf8 {
            h ^= UInt64(b)
            h &*= 1099511628211
        }
        return h
    }

    private static func shardHex(for key: String) -> String {
        String(format: "%02x", UInt8(fnv64(key) & 0xFF))
    }

    private static func sanitizedCacheStem(for raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty,
           trimmed.count <= 64,
           trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
        {
            return trimmed
        }
        return String(format: "wf_%016llx", fnv64(trimmed))
    }

    private static func readLEUInt32(_ data: Data, at offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    private static func readLEUInt64(_ data: Data, at offset: Int) -> UInt64 {
        let lo = UInt64(readLEUInt32(data, at: offset))
        let hi = UInt64(readLEUInt32(data, at: offset + 4))
        return lo | (hi << 32)
    }

    private static func appendLEUInt32(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendLEUInt64(_ data: inout Data, _ value: UInt64) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

// MARK: - Pure-Accelerate ITU-R BS.1770-4 K-Weighted Gated Loudness & EBU Tech 3342 LRA Meter

private final class BS1770LoudnessAccumulator {
    private static let absGateMeanSq: Double = pow(10.0, (-70.0 + 0.691) / 10.0) // ~1.17246e-7

    private let sampleRate: Double
    private let channelCount: Int
    private let setup: vDSP_biquad_Setup?
    private var delays: [[Float]]
    private var filteredBuffers: [[Float]]

    // Exact 100ms sub-block K-weighted mean-square energy sequence:
    // - 4 consecutive sub-blocks (400ms, 75% overlap) -> BS.1770-4 Integrated LUFS
    // - 30 consecutive sub-blocks (3.0s, 100ms hop)   -> EBU Tech 3342 Loudness Range (LRA)
    private let stepFrames: Int
    private var currentStepSumSq: Double = 0
    private var currentStepFrames: Int = 0
    private var subBlockMeanSq: [Double] = []
    private var totalSumSq: Double = 0
    private var totalFrames: Int = 0

    init(sampleRate: Double, channelCount: Int) {
        self.sampleRate = max(8_000.0, sampleRate)
        self.channelCount = max(1, min(8, channelCount))
        self.stepFrames = max(1, Int((self.sampleRate * 0.1).rounded()))

        let coeffs = Self.computeKWeightingBiquadCoefficients(sampleRate: self.sampleRate)
        self.setup = coeffs.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return nil }
            return vDSP_biquad_CreateSetup(base, 2)
        }
        self.delays = Array(repeating: [Float](repeating: 0, count: 2 * 2 + 2), count: self.channelCount)
        self.filteredBuffers = Array(repeating: [], count: self.channelCount)
    }

    deinit {
        if let setup {
            vDSP_biquad_DestroySetup(setup)
        }
    }

    func processMono(_ ptr: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        if filteredBuffers[0].count < frameCount {
            filteredBuffers[0] = [Float](repeating: 0, count: frameCount)
        }
        if let setup {
            filteredBuffers[0].withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                vDSP_biquad(setup, &delays[0], ptr, 1, dstBase, 1, vDSP_Length(frameCount))
            }
            accumulateSampleExactSubBlocks(activeChannels: [(0, 1.0)], frameCount: frameCount)
        } else {
            accumulateRawPointerSubBlocks(ptr: ptr, weight: 1.0, frameCount: frameCount)
        }
    }

    func processStereo(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        let used = min(channelCount, 2)
        guard used >= 2 else {
            processMono(left, frameCount: frameCount)
            return
        }
        for ch in 0..<2 where filteredBuffers[ch].count < frameCount {
            filteredBuffers[ch] = [Float](repeating: 0, count: frameCount)
        }
        if let setup {
            filteredBuffers[0].withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                vDSP_biquad(setup, &delays[0], left, 1, dstBase, 1, vDSP_Length(frameCount))
            }
            filteredBuffers[1].withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                vDSP_biquad(setup, &delays[1], right, 1, dstBase, 1, vDSP_Length(frameCount))
            }
            accumulateSampleExactSubBlocks(activeChannels: [(0, 1.0), (1, 1.0)], frameCount: frameCount)
        } else {
            var offset = 0
            while offset < frameCount {
                let take = min(stepFrames - currentStepFrames, frameCount - offset)
                var sqL: Float = 0
                var sqR: Float = 0
                vDSP_svesq(left.advanced(by: offset), 1, &sqL, vDSP_Length(take))
                vDSP_svesq(right.advanced(by: offset), 1, &sqR, vDSP_Length(take))
                let sliceSum = (sqL.isFinite ? Double(sqL) : 0) + (sqR.isFinite ? Double(sqR) : 0)
                pushExactSlice(weightedSumSq: sliceSum, frames: take)
                offset += take
            }
        }
    }

    func processNonInterleaved(
        channelData: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount rawChannels: Int,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        let usedChannels = min(self.channelCount, max(1, rawChannels))

        var activeChannels: [(ch: Int, weight: Double)] = []
        activeChannels.reserveCapacity(usedChannels)
        for ch in 0..<usedChannels {
            // BS.1770 channel gain: 1.0 for L/R/C, 1.41 (~+1.5dB) for surround Ls/Rs; skip LFE (ch 3 in 5.1).
            if usedChannels >= 6 && ch == 3 { continue }
            let weight: Double = (usedChannels >= 5 && (ch == 4 || ch == 5)) ? 1.41 : 1.0
            activeChannels.append((ch, weight))
        }
        guard !activeChannels.isEmpty else { return }

        if let setup {
            for item in activeChannels {
                let ch = item.ch
                if filteredBuffers[ch].count < frameCount {
                    filteredBuffers[ch] = [Float](repeating: 0, count: frameCount)
                }
                let srcPtr = channelData[ch]
                filteredBuffers[ch].withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    vDSP_biquad(setup, &delays[ch], srcPtr, 1, dstBase, 1, vDSP_Length(frameCount))
                }
            }
            accumulateSampleExactSubBlocks(activeChannels: activeChannels, frameCount: frameCount)
        } else {
            var offset = 0
            while offset < frameCount {
                let take = min(stepFrames - currentStepFrames, frameCount - offset)
                var sliceSum: Double = 0
                for item in activeChannels {
                    var segSq: Float = 0
                    vDSP_svesq(channelData[item.ch].advanced(by: offset), 1, &segSq, vDSP_Length(take))
                    if segSq.isFinite {
                        sliceSum += Double(segSq) * item.weight
                    }
                }
                pushExactSlice(weightedSumSq: sliceSum, frames: take)
                offset += take
            }
        }
    }

    /// ITU-R BS.1770-4 gated Integrated Loudness (LUFS).
    func integratedLUFS() -> Double? {
        guard totalFrames > 0 else { return nil }

        // Build 400ms overlapping blocks (4 consecutive 100ms sub-blocks, 75% overlap).
        if subBlockMeanSq.count >= 4 {
            var blocks400ms: [Double] = []
            blocks400ms.reserveCapacity(subBlockMeanSq.count - 3)
            for i in 0...(subBlockMeanSq.count - 4) {
                let z = 0.25 * (subBlockMeanSq[i] + subBlockMeanSq[i + 1] + subBlockMeanSq[i + 2] + subBlockMeanSq[i + 3])
                if z > Self.absGateMeanSq {
                    blocks400ms.append(z)
                }
            }
            if !blocks400ms.isEmpty {
                let absMean = blocks400ms.reduce(0, +) / Double(blocks400ms.count)
                // Relative gate: -10 LU below ungated average of absolute-gated blocks (10^(-10/10) = 0.1).
                let relThresh = absMean * 0.1
                var relSum: Double = 0
                var relCount = 0
                for z in blocks400ms where z >= relThresh {
                    relSum += z
                    relCount += 1
                }
                let finalZ = relCount > 0 ? (relSum / Double(relCount)) : absMean
                if finalZ > 1e-12 {
                    return max(-70.0, min(12.0, -0.691 + 10.0 * log10(finalZ)))
                }
            }
        }

        // Ultra-short clips (< 400ms): ungated K-weighted loudness.
        let meanSq = totalSumSq / Double(totalFrames)
        return meanSq > 1e-12 ? max(-70.0, min(12.0, -0.691 + 10.0 * log10(meanSq))) : -70.0
    }

    /// EBU Tech 3342 Loudness Range (LRA, in LU): 3.0s sliding Short-Term loudness blocks
    /// (30 × 100ms sub-blocks), absolute gate `-70 LUFS`, relative gate `-20 LU`, `P95 - P10`.
    func loudnessRangeLU() -> Double {
        let win = 30 // 3.0s at 100ms hop
        guard subBlockMeanSq.count >= win else { return 0.0 }

        var windowSum: Double = 0
        for i in 0..<win {
            windowSum += subBlockMeanSq[i]
        }

        var shortTermAbs: [Double] = []
        shortTermAbs.reserveCapacity(subBlockMeanSq.count - win + 1)
        let invWin = 1.0 / Double(win)
        let firstZ = windowSum * invWin
        if firstZ > Self.absGateMeanSq {
            shortTermAbs.append(firstZ)
        }
        if subBlockMeanSq.count > win {
            for i in win..<subBlockMeanSq.count {
                windowSum += subBlockMeanSq[i] - subBlockMeanSq[i - win]
                let z = max(0.0, windowSum * invWin)
                if z > Self.absGateMeanSq {
                    shortTermAbs.append(z)
                }
            }
        }
        guard shortTermAbs.count >= 2 else { return 0.0 }

        let absMean = shortTermAbs.reduce(0, +) / Double(shortTermAbs.count)
        // EBU Tech 3342 relative gate for LRA: -20 LU below ungated 3s mean (10^(-20/10) = 0.01).
        let relThresh = absMean * 0.01
        var gated = shortTermAbs.filter { $0 >= relThresh }
        guard gated.count >= 2 else { return 0.0 }

        gated.sort()
        let p10 = Self.interpolatedQuantile(sorted: gated, q: 0.10)
        let p95 = Self.interpolatedQuantile(sorted: gated, q: 0.95)
        guard p10 > 1e-12, p95 >= p10 else { return 0.0 }
        let lra = 10.0 * log10(p95 / p10)
        return lra.isFinite ? max(0.0, min(60.0, lra)) : 0.0
    }

    private static func interpolatedQuantile(sorted: [Double], q: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        if sorted.count == 1 { return sorted[0] }
        let pos = max(0.0, min(Double(sorted.count - 1), q * Double(sorted.count - 1)))
        let lo = Int(floor(pos))
        let hi = min(sorted.count - 1, lo + 1)
        let frac = pos - Double(lo)
        return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
    }

    private func accumulateSampleExactSubBlocks(
        activeChannels: [(ch: Int, weight: Double)],
        frameCount: Int
    ) {
        var offset = 0
        while offset < frameCount {
            let take = min(stepFrames - currentStepFrames, frameCount - offset)
            var sliceWeightedSumSq: Double = 0
            for item in activeChannels {
                var segSq: Float = 0
                filteredBuffers[item.ch].withUnsafeBufferPointer { ptr in
                    guard let base = ptr.baseAddress else { return }
                    vDSP_svesq(base.advanced(by: offset), 1, &segSq, vDSP_Length(take))
                }
                if segSq.isFinite {
                    sliceWeightedSumSq += Double(segSq) * item.weight
                }
            }
            pushExactSlice(weightedSumSq: sliceWeightedSumSq, frames: take)
            offset += take
        }
    }

    private func accumulateRawPointerSubBlocks(ptr: UnsafePointer<Float>, weight: Double, frameCount: Int) {
        var offset = 0
        while offset < frameCount {
            let take = min(stepFrames - currentStepFrames, frameCount - offset)
            var segSq: Float = 0
            vDSP_svesq(ptr.advanced(by: offset), 1, &segSq, vDSP_Length(take))
            let sliceSum = segSq.isFinite ? Double(segSq) * weight : 0
            pushExactSlice(weightedSumSq: sliceSum, frames: take)
            offset += take
        }
    }

    @inline(__always)
    private func pushExactSlice(weightedSumSq: Double, frames: Int) {
        guard frames > 0 else { return }
        currentStepSumSq += weightedSumSq
        currentStepFrames += frames
        totalSumSq += weightedSumSq
        totalFrames += frames
        if currentStepFrames >= stepFrames {
            subBlockMeanSq.append(currentStepSumSq / Double(currentStepFrames))
            currentStepSumSq = 0
            currentStepFrames = 0
        }
    }

    /// Computes ITU-R BS.1770-4 Stage 1 (pre-filter high-shelf) + Stage 2 (RLB high-pass)
    /// biquad coefficients in `vDSP_biquad` `[b0, b1, b2, a1, a2]` layout.
    /// Uses exact ITU-R BS.1770-4 reference coefficients at 48 kHz and bilinear transform for other rates.
    private static func computeKWeightingBiquadCoefficients(sampleRate fs: Double) -> [Double] {
        if abs(fs - 48_000.0) < 1.0 {
            return [
                // Stage 1: Exact ITU-R BS.1770-4 Table 1 pre-filter @ 48 kHz
                1.53512485958697, -2.69169618940638, 1.19839281085285,
                -1.69065929318241, 0.73248077421585,
                // Stage 2: Exact ITU-R BS.1770-4 Table 2 RLB high-pass @ 48 kHz
                1.0, -2.0, 1.0,
                -1.99004745483398, 0.99007225036621,
            ]
        }

        // Stage 1: Acoustic head-effects high-shelf (+4 dB @ 1681.974 Hz, Q = 0.707175)
        let db = 3.999843853973347
        let f0Shelf = 1681.974450955533
        let qShelf = 0.7071752369554196
        let k1 = tan(.pi * min(f0Shelf, fs * 0.45) / fs)
        let vh = pow(10.0, db / 20.0)
        let vb = pow(vh, 0.4996667741545416)
        let a0_1 = 1.0 + k1 / qShelf + k1 * k1
        let b0_1 = (vh + vb * k1 / qShelf + k1 * k1) / a0_1
        let b1_1 = 2.0 * (k1 * k1 - vh) / a0_1
        let b2_1 = (vh - vb * k1 / qShelf + k1 * k1) / a0_1
        let a1_1 = 2.0 * (k1 * k1 - 1.0) / a0_1
        let a2_1 = (1.0 - k1 / qShelf + k1 * k1) / a0_1

        // Stage 2: Revised Low-frequency B-weighting (RLB) high-pass (~38.135 Hz, Q = 0.500327)
        let f0HP = 38.13547087602444
        let qHP = 0.5003270373238773
        let k2 = tan(.pi * min(f0HP, fs * 0.45) / fs)
        let a0_2 = 1.0 + k2 / qHP + k2 * k2
        let b0_2 = 1.0 / a0_2
        let b1_2 = -2.0 / a0_2
        let b2_2 = 1.0 / a0_2
        let a1_2 = 2.0 * (k2 * k2 - 1.0) / a0_2
        let a2_2 = (1.0 - k2 / qHP + k2 * k2) / a0_2

        return [b0_1, b1_1, b2_1, a1_1, a2_1, b0_2, b1_2, b2_2, a1_2, a2_2]
    }
}

// MARK: - Pure-Accelerate ITU-R BS.1770-4 Annex 2 4× Polyphase FIR True Peak Meter

private final class PolyphaseTruePeakMeter {
    private static let tapsPerPhase = 12
    private static let historyLen = tapsPerPhase - 1 // 11 samples overlap between chunks

    /// Precomputed 4-phase × 12-tap Kaiser-windowed sinc FIR interpolation kernels (`β = 6.0`).
    /// Phase 0 is exact identity (handled directly on raw samples); phases 1, 2, 3 evaluate `+0.25`, `+0.50`, `+0.75`.
    private static let fractionalPhaseKernels: [[Float]] = {
        func besselI0(_ x: Double) -> Double {
            var sum = 1.0
            var term = 1.0
            let halfX = x * 0.5
            for k in 1...24 {
                term *= (halfX / Double(k)) * (halfX / Double(k))
                sum += term
                if term < 1e-14 * sum { break }
            }
            return sum
        }

        let beta = 6.0
        let cutoffRatio = 0.92
        let half = Double(tapsPerPhase) * 0.5
        let denom = besselI0(beta)
        var out: [[Float]] = []
        out.reserveCapacity(3)

        for p in 1...3 {
            let frac = Double(p) / 4.0
            let center = Double(tapsPerPhase / 2 - 1) + frac
            var kernel = [Double](repeating: 0, count: tapsPerPhase)
            var sum = 0.0
            for k in 0..<tapsPerPhase {
                let t = Double(k) - center
                let u = t / half
                let w = abs(u) <= 1.0 ? besselI0(beta * sqrt(max(0.0, 1.0 - u * u))) / denom : 0.0
                let x = t * cutoffRatio
                let sincVal = abs(x) < 1e-9 ? 1.0 : sin(.pi * x) / (.pi * x)
                let h = sincVal * w
                kernel[k] = h
                sum += h
            }
            if abs(sum) > 1e-9 {
                for k in 0..<tapsPerPhase { kernel[k] /= sum }
            }
            out.append(kernel.map { Float($0) })
        }
        return out
    }()

    private let activePhases: [[Float]]
    private let channelCount: Int
    private var tails: [[Float]]
    private var paddedScratch: [Float] = []
    private var convScratch: [Float] = []
    private(set) var maxTruePeak: Float = 0

    init(sampleRate: Double, channelCount: Int) {
        self.channelCount = max(1, min(8, channelCount))
        self.tails = Array(repeating: [Float](repeating: 0, count: Self.historyLen), count: self.channelCount)
        if sampleRate <= 64_000.0 {
            // 4× oversampling (e.g. 44.1 / 48 kHz -> 176.4 / 192 kHz)
            self.activePhases = Self.fractionalPhaseKernels
        } else if sampleRate <= 128_000.0 {
            // 2× oversampling (e.g. 88.2 / 96 kHz -> 176.4 / 192 kHz): half-sample phase only
            self.activePhases = [Self.fractionalPhaseKernels[1]]
        } else {
            // >= 176.4 / 192 kHz: native sample peak is already >= 4× base rate
            self.activePhases = []
        }
    }

    func resetHistory() {
        for ch in 0..<tails.count {
            for i in 0..<Self.historyLen { tails[ch][i] = 0 }
        }
    }

    func processNonInterleaved(
        channelData: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount rawChannels: Int,
        frameCount: Int
    ) {
        let used = min(self.channelCount, max(1, rawChannels))
        for ch in 0..<used {
            processChannel(channelData[ch], channelIndex: ch, frameCount: frameCount)
        }
    }

    func processChannel(_ ptr: UnsafePointer<Float>, channelIndex ch: Int, frameCount: Int) {
        guard frameCount > 0, ch >= 0, ch < channelCount else { return }

        // Phase 0 (identity): exact sample magnitude peak
        var sampleMax: Float = 0
        vDSP_maxmgv(ptr, 1, &sampleMax, vDSP_Length(frameCount))
        if sampleMax.isFinite && sampleMax > maxTruePeak {
            maxTruePeak = sampleMax
        }

        guard !activePhases.isEmpty else { return }

        let histLen = Self.historyLen
        let paddedLen = histLen + frameCount
        if paddedScratch.count < paddedLen {
            paddedScratch = [Float](repeating: 0, count: paddedLen)
        }
        if convScratch.count < frameCount {
            convScratch = [Float](repeating: 0, count: frameCount)
        }

        // Prepend previous chunk's 11-sample tail for seamless cross-chunk FIR continuity.
        paddedScratch.withUnsafeMutableBufferPointer { pBuf in
            guard let pBase = pBuf.baseAddress else { return }
            tails[ch].withUnsafeBufferPointer { tBuf in
                if let tBase = tBuf.baseAddress {
                    pBase.update(from: tBase, count: histLen)
                }
            }
            pBase.advanced(by: histLen).update(from: ptr, count: frameCount)
        }

        // Save new 11-sample tail for the next streaming chunk.
        paddedScratch.withUnsafeBufferPointer { pBuf in
            guard let pBase = pBuf.baseAddress else { return }
            tails[ch].withUnsafeMutableBufferPointer { tBuf in
                if let tBase = tBuf.baseAddress {
                    tBase.update(from: pBase.advanced(by: frameCount), count: histLen)
                }
            }
        }

        // Evaluate each fractional polyphase FIR branch via Accelerate vDSP_conv.
        paddedScratch.withUnsafeBufferPointer { pBuf in
            convScratch.withUnsafeMutableBufferPointer { cBuf in
                guard let pBase = pBuf.baseAddress, let cBase = cBuf.baseAddress else { return }
                for kernel in activePhases {
                    kernel.withUnsafeBufferPointer { kBuf in
                        guard let kBase = kBuf.baseAddress else { return }
                        vDSP_conv(
                            pBase, 1,
                            kBase, 1,
                            cBase, 1,
                            vDSP_Length(frameCount),
                            vDSP_Length(Self.tapsPerPhase)
                        )
                    }
                    var phaseMax: Float = 0
                    vDSP_maxmgv(cBase, 1, &phaseMax, vDSP_Length(frameCount))
                    if phaseMax.isFinite && phaseMax > maxTruePeak {
                        maxTruePeak = phaseMax
                    }
                }
            }
        }
    }
}

// MARK: - Stereo Phase Correlation Accumulator (`ρ = Σ(L·R) / √(ΣL² · ΣR²)`)

private final class StereoCorrelationAccumulator {
    private var sumLR: Double = 0
    private var sumL2: Double = 0
    private var sumR2: Double = 0

    func accumulate(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        var dot: Float = 0
        var l2: Float = 0
        var r2: Float = 0
        let n = vDSP_Length(frameCount)
        vDSP_dotpr(left, 1, right, 1, &dot, n)
        vDSP_svesq(left, 1, &l2, n)
        vDSP_svesq(right, 1, &r2, n)
        if dot.isFinite { sumLR += Double(dot) }
        if l2.isFinite { sumL2 += Double(l2) }
        if r2.isFinite { sumR2 += Double(r2) }
    }

    func correlation() -> Double? {
        let denom = sqrt(max(0.0, sumL2 * sumR2))
        guard denom > 1e-12 else { return nil }
        let rho = sumLR / denom
        return rho.isFinite ? max(-1.0, min(1.0, rho)) : nil
    }
}
