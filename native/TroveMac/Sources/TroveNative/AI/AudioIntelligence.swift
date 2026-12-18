import AppKit
import AVFoundation
import CoreMedia
import Foundation
import SoundAnalysis
import Speech

/// Time-coded speech transcript segment produced strictly by on-device Apple `Speech` recognition.
struct TranscriptSegment: Codable, Equatable, Sendable, Identifiable {
    let startSec: Double
    let endSec: Double
    let text: String

    var id: String {
        "\(Int((startSec * 1000.0).rounded()))_\(Int((endSec * 1000.0).rounded()))"
    }
}

/// Typed status returned by `AudioIntelligence.transcribeOnDeviceDetailed(...)` so UI surfaces can
/// show actionable diagnostics (TCC denied, missing offline language pack, cloud-only, timeout, etc.)
/// instead of collapsing all failures into a silent empty array.
enum AudioTranscriptionStatus: Equatable, Sendable {
    case success([TranscriptSegment])
    case emptySpeech
    case privacyBlocked
    case missingOrCloudFile
    case permissionDenied
    case offlineModelUnavailable(localeIdentifier: String)
    case unsupportedFormat(String)
    case durationLimitExceeded(durationSec: Double, maxSec: Double)
    case timeout
    case cancelled

    var segments: [TranscriptSegment] {
        if case .success(let segs) = self { return segs }
        return []
    }

    /// True when the failure can be resolved directly in macOS System Settings (Speech Privacy or Dictation).
    var canOpenSystemSettings: Bool {
        switch self {
        case .permissionDenied:
            return true
        case .offlineModelUnavailable:
            #if arch(x86_64)
            return false
            #else
            return true
            #endif
        default:
            return false
        }
    }

    var settingsActionTitle: String? {
        switch self {
        case .permissionDenied:
            return TroveL10n.t("audio.ai.speech_privacy_settings", fallback: "打开语音识别权限设置…")
        case .offlineModelUnavailable:
            #if arch(x86_64)
            return nil
            #else
            return TroveL10n.t("audio.ai.dictation_settings", fallback: "打开系统听写设置…")
            #endif
        default:
            return nil
        }
    }

    @MainActor
    func openRecommendedSystemSettings() {
        switch self {
        case .permissionDenied:
            AudioIntelligence.openSpeechPrivacySettings()
        case .offlineModelUnavailable:
            #if !arch(x86_64)
            AudioIntelligence.openDictationSettings()
            #endif
        default:
            break
        }
    }

    var userMessage: String? {
        switch self {
        case .success:
            return nil
        case .emptySpeech:
            return TroveL10n.t("audio.ai.status.empty_speech", fallback: "未检测到可转写语音（可能为纯音效或器乐）")
        case .privacyBlocked:
            return TroveL10n.t("audio.ai.privacy_locked_tip", fallback: "该素材或所在文件夹已禁用 AI 索引（ai_indexing_allowed = 0）")
        case .missingOrCloudFile:
            return TroveL10n.t("audio.ai.status.cloud_or_missing", fallback: "原文件缺失或仅存于云端，请先下载后再转写")
        case .permissionDenied:
            return TroveL10n.t(
                "audio.ai.status.permission_denied",
                fallback: "未获得 macOS 语音识别权限：请前往「系统设置 → 隐私与安全性 → 语音识别」勾选允许 Trove 后重试"
            )
        case .offlineModelUnavailable(let loc):
            #if arch(x86_64)
            _ = loc
            return TroveL10n.t(
                "audio.ai.status.intel_on_device_unsupported",
                fallback: TroveL10n.isEnglish
                    ? "Apple's on-device Speech Recognition requires Apple Silicon (M1 or later) and is not available on Intel Macs. Local SoundAnalysis acoustic tagging remains available."
                    : "Apple 端侧离线语音识别需要 Apple 芯片（M1 及以上），Intel Mac 暂不支持离线语音转写（本地声学标签分析仍可正常使用）。"
            )
            #else
            return String(
                format: TroveL10n.t(
                    "audio.ai.status.offline_model_missing",
                    fallback: "当前语言（%@）尚未就绪端侧离线语音包：请前往「系统设置 → 键盘 → 听写」启用听写并下载对应语言包（完成后可完全离线使用），或切换其他语言"
                ),
                loc
            )
            #endif
        case .unsupportedFormat(let detail):
            return String(
                format: TroveL10n.t("audio.ai.status.unsupported", fallback: "端侧语音识别不支持此音频文件：%@"),
                detail
            )
        case let .durationLimitExceeded(durationSec, maxSec):
            let durLabel = AudioIntelligence.formatDurationSummary(durationSec)
            let maxMins = max(1, Int((maxSec / 60.0).rounded()))
            return "当前音频时长 \(durLabel) 超过端侧分段转写上限（\(maxMins) 分钟），请先使用 I / O 切片分段后再转写"
        case .timeout:
            return TroveL10n.t(
                "audio.ai.status.timeout",
                fallback: "端侧语音转写单段超时（超过 120 秒等待上限）；设备高负载时可稍后重试或使用 I / O 切片分段"
            )
        case .cancelled:
            return nil
        }
    }
}

/// Out-of-library persisted analysis record stored strictly under `<STATE_DIR>/thumbcache/transcripts/`.
struct AudioTranscriptionCacheRecord: Codable, Equatable, Sendable {
    let version: Int
    let assetId: String
    let mtimeSec: Int64
    let localeIdentifier: String
    let segments: [TranscriptSegment]
    let soundTags: [String]
    let updatedAtEpochSec: Int64
}

/// Strictly on-device acoustic tagging (`SoundAnalysis` `SNClassifySoundRequest`) and
/// time-coded speech transcription (`Speech` `SFSpeechRecognizer` with mandatory
/// `requiresOnDeviceRecognition = true`).
///
/// Privacy & Thermal Guarantees:
/// - Fail-closed `ai_indexing_allowed` guard: when `aiPrivacy != 0` or `folderAllowed == false`,
///   both APIs return immediately with **zero** file I/O, **zero** audio decoding, and
///   **zero** framework instantiation.
/// - Strictly skips `SF_DATALESS` / `.icloud` cloud-only stubs to prevent download storms.
/// - Integrates cooperatively with `TroveBackgroundScheduler` thermal & low-power pacing.
/// - Persists results strictly out-of-library inside `<STATE_DIR>/thumbcache/transcripts/` (0 In-Place pollution).
enum AudioIntelligence {
    struct LocaleOption: Identifiable, Equatable, Sendable {
        let id: String // "" means system auto (.current)
        let labelKey: String
        let fallbackLabel: String

        var resolvedLocale: Locale {
            id.isEmpty ? Locale.current : Locale(identifier: id)
        }

        var displayLabel: String {
            TroveL10n.t(labelKey, fallback: fallbackLabel)
        }
    }

    static let localeOptions: [LocaleOption] = [
        LocaleOption(id: "", labelKey: "audio.ai.locale.auto", fallbackLabel: "自动"),
        LocaleOption(id: "zh-Hans", labelKey: "audio.ai.locale.zh", fallbackLabel: "简体中文"),
        LocaleOption(id: "en-US", labelKey: "audio.ai.locale.en", fallbackLabel: "English"),
        LocaleOption(id: "ja-JP", labelKey: "audio.ai.locale.ja", fallbackLabel: "日本語"),
        LocaleOption(id: "ko-KR", labelKey: "audio.ai.locale.ko", fallbackLabel: "한국어"),
    ]

    private static let minSoundConfidence: Double = 0.35
    private static let maxSoundTags: Int = 8
    /// Single-shot Apple Speech safe duration threshold; longer audio is split into 90s sliding chunks.
    static let singleShotMaxSeconds: TimeInterval = 120.0
    static let chunkWindowSeconds: TimeInterval = 90.0
    static let perChunkTimeoutSeconds: TimeInterval = 120.0
    /// Upper bound for sequential chunked on-device transcription (30 minutes).
    static let maxTranscriptionSeconds: TimeInterval = 1800.0
    private static let cacheVersion: Int = 1

    /// Truly non-waveform symbolic formats (MIDI) that carry no PCM audio track for speech recognition.
    /// Container formats such as FLAC / MKV / WebM / OGG / Opus / WMA are safely probed via AVFoundation /
    /// AVAudioFile and transcoded to temporary PCM `.caf` / `.m4a` when decodable on macOS.
    static let unsupportedSpeechCodecExts: Set<String> = [
        "mid", "midi",
    ]

    /// Audio/video container extensions supported directly by `SFSpeechURLRecognitionRequest` without transcoding.
    static let directSpeechNativeExts: Set<String> = [
        "wav", "m4a", "mp3", "aac", "aif", "aiff", "caf", "mp4", "mov", "m4v",
    ]

    /// Candidate audio/video extensions eligible for safe AVFoundation audio-track probing & batch transcription.
    static var transcribableMediaExts: Set<String> {
        TroveFormat.audioExts.union(AssetTaxonomy.videoExts).subtracting(unsupportedSpeechCodecExts)
    }

    /// Opens macOS System Settings directly to Privacy & Security → Speech Recognition.
    @MainActor
    static func openSpeechPrivacySettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition",
            "x-apple.systempreferences:com.apple.preference.security",
        ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    /// Opens macOS System Settings directly to Keyboard → Dictation so the user can install on-device packs.
    @MainActor
    static func openDictationSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.Keyboard-Settings.extension?Dictation",
            "x-apple.systempreferences:com.apple.preference.keyboard?Dictation",
            "x-apple.systempreferences:com.apple.Keyboard-Settings.extension",
        ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    /// Returns locale identifiers among `localeOptions` whose on-device speech packs are currently available.
    static func availableOnDeviceLocaleIdentifiers() -> [String] {
        var out: [String] = []
        for opt in localeOptions where !opt.id.isEmpty {
            if let rec = SFSpeechRecognizer(locale: opt.resolvedLocale),
               rec.isAvailable,
               rec.supportsOnDeviceRecognition
            {
                out.append(opt.id)
            }
        }
        return out
    }

    /// True when the current Mac architecture supports Apple's offline on-device Speech Recognition.
    /// On Intel (`x86_64`), Apple Speech does not ship on-device offline models (`supportsOnDeviceRecognition == false`).
    static var isOnDeviceSpeechSupportedOnCurrentMac: Bool {
        #if arch(x86_64)
        return !availableOnDeviceLocaleIdentifiers().isEmpty
        #else
        return true
        #endif
    }

    static func formatDurationSummary(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded()))
        let mins = clamped / 60
        let secs = clamped % 60
        if mins > 0 {
            return String(format: "%d 分 %02d 秒", mins, secs)
        }
        return "\(secs) 秒"
    }

    /// Returns `true` iff both item-level privacy (`aiPrivacy == 0`) and folder-level privacy
    /// (`folderAllowed == true`) permit local on-device AI indexing.
    static func isIndexingPermitted(aiPrivacy: Int, folderAllowed: Bool) -> Bool {
        aiPrivacy == 0 && folderAllowed
    }

    // MARK: - Out-of-Library Transcript Persistence (STATE_DIR Only, Zero In-Place Pollution)

    static func transcriptsCacheDirectoryURL(createIfNeeded: Bool = false) -> URL {
        let dir = TrovePaths.stateRoot().appendingPathComponent("thumbcache/transcripts", isDirectory: true)
        return createIfNeeded ? TrovePaths.ensureDirectory(dir) : dir
    }

    static func transcriptsCacheDir() -> URL {
        transcriptsCacheDirectoryURL(createIfNeeded: true)
    }

    /// Computes total disk bytes and cached transcript record count under `<STATE_DIR>/thumbcache/transcripts/`
    /// (optionally scoped to a single `libraryKey`).
    static func transcriptsCacheStats(libraryKey: String? = nil) -> (bytes: Int64, fileCount: Int) {
        let base = transcriptsCacheDirectoryURL(createIfNeeded: false)
        let dir: URL = {
            if let safeLib = sanitizedLibraryShard(libraryKey) {
                return base.appendingPathComponent(safeLib, isDirectory: true)
            }
            return base
        }()
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path),
              let en = fm.enumerator(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
              )
        else {
            return (0, 0)
        }
        var totalBytes: Int64 = 0
        var files = 0
        for case let url as URL in en {
            guard let rv = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  rv.isRegularFile == true
            else { continue }
            totalBytes += Int64(rv.fileSize ?? 0)
            if url.pathExtension.lowercased() == "json" {
                files += 1
            }
        }
        return (totalBytes, files)
    }

    /// Clears cached on-device audio transcripts & acoustic tags under `<STATE_DIR>/thumbcache/transcripts/`
    /// (optionally scoped to a single `libraryKey`).
    static func clearTranscriptsCache(libraryKey: String? = nil) {
        let base = transcriptsCacheDirectoryURL(createIfNeeded: false)
        let dir: URL = {
            if let safeLib = sanitizedLibraryShard(libraryKey) {
                return base.appendingPathComponent(safeLib, isDirectory: true)
            }
            return base
        }()
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return }
        if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for item in items {
                try? fm.removeItem(at: item)
            }
        }
    }

    private static func sanitizedLibraryShard(_ libraryKey: String?) -> String? {
        guard let raw = libraryKey?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.count <= 64,
           raw.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
        {
            return "lib_\(raw)"
        }
        var h: UInt64 = 1469598103934665603
        for b in raw.utf8 {
            h ^= UInt64(b)
            h &*= 1099511628211
        }
        return String(format: "lib_%016llx", h)
    }

    private static func transcriptCacheURL(assetId: String, libraryKey: String? = nil) -> URL {
        let trimmed = assetId.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeStem: String
        if !trimmed.isEmpty,
           trimmed.count <= 64,
           trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
        {
            safeStem = trimmed
        } else {
            var h: UInt64 = 1469598103934665603
            for b in trimmed.utf8 {
                h ^= UInt64(b)
                h &*= 1099511628211
            }
            safeStem = String(format: "tr_%016llx", h)
        }
        let shard = String(safeStem.prefix(2)).lowercased()
        let root: URL = {
            if let safeLib = sanitizedLibraryShard(libraryKey) {
                return transcriptsCacheDir().appendingPathComponent(safeLib, isDirectory: true)
            }
            return transcriptsCacheDir()
        }()
        let dir = root.appendingPathComponent(shard.isEmpty ? "00" : shard, isDirectory: true)
        return dir.appendingPathComponent("\(safeStem).json")
    }

    private static func fileMtimeSec(atPath path: String) -> Int64 {
        guard !path.isEmpty, !ApplePhotosURI.isApplePhotosPath(path) else { return 0 }
        var st = stat()
        guard stat(path, &st) == 0 else { return 0 }
        return Int64(st.st_mtimespec.tv_sec)
    }

    static func loadCachedAnalysis(assetId: String, filePath: String, libraryKey: String? = nil) -> AudioTranscriptionCacheRecord? {
        let key = assetId.isEmpty ? filePath : assetId
        guard !key.isEmpty else { return nil }
        let candidateURLs: [URL] = {
            if libraryKey != nil {
                return [
                    transcriptCacheURL(assetId: key, libraryKey: libraryKey),
                    transcriptCacheURL(assetId: key, libraryKey: nil),
                ]
            }
            return [transcriptCacheURL(assetId: key, libraryKey: nil)]
        }()
        let mtime = fileMtimeSec(atPath: filePath)
        for url in candidateURLs {
            guard let data = try? Data(contentsOf: url),
                  let record = try? JSONDecoder().decode(AudioTranscriptionCacheRecord.self, from: data),
                  record.version == cacheVersion
            else { continue }
            if mtime > 0 && record.mtimeSec > 0 && record.mtimeSec < mtime {
                continue
            }
            return record
        }
        return nil
    }

    static func saveCachedAnalysis(
        assetId: String,
        filePath: String,
        segments: [TranscriptSegment],
        soundTags: [String],
        localeIdentifier: String,
        libraryKey: String? = nil
    ) {
        let key = assetId.isEmpty ? filePath : assetId
        guard !key.isEmpty else { return }
        let url = transcriptCacheURL(assetId: key, libraryKey: libraryKey)
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let record = AudioTranscriptionCacheRecord(
            version: cacheVersion,
            assetId: key,
            mtimeSec: fileMtimeSec(atPath: filePath),
            localeIdentifier: localeIdentifier,
            segments: segments,
            soundTags: soundTags,
            updatedAtEpochSec: Int64(Date().timeIntervalSince1970)
        )
        if let encoded = try? JSONEncoder().encode(record) {
            try? encoded.write(to: url, options: .atomic)
        }
    }

    // MARK: - On-Device Speech Transcription

    /// Backward-compatible wrapper returning `[TranscriptSegment]`.
    static func transcribeOnDeviceIfAllowed(
        audioPath: String,
        aiPrivacy: Int,
        folderAllowed: Bool,
        locale: Locale = .current
    ) async -> [TranscriptSegment] {
        let status = await transcribeOnDeviceDetailed(
            audioPath: audioPath,
            aiPrivacy: aiPrivacy,
            folderAllowed: folderAllowed,
            locale: locale
        )
        return status.segments
    }

    /// Resolves either a local disk file or an `apple-photos://` media asset into an `AVAsset`
    /// without triggering iCloud download storms.
    private static func resolveAudioSource(for audioPath: String) async -> (asset: AVAsset, localFileURL: URL?)? {
        guard !audioPath.isEmpty else { return nil }
        if ApplePhotosURI.isApplePhotosPath(audioPath) {
            guard let localId = ApplePhotosURI.localIdentifier(from: audioPath) else { return nil }
            let result = await ApplePhotosBridge.shared.requestAVAsset(
                localIdentifier: localId,
                version: .edited,
                allowNetwork: false
            )
            guard let avAsset = result.avAsset else { return nil }
            let directURL = (avAsset as? AVURLAsset)?.url
            return (avAsset, directURL)
        }
        guard !ICloudPlatformService.isDataless(path: audioPath),
              FileManager.default.fileExists(atPath: audioPath)
        else { return nil }
        let url = URL(fileURLWithPath: audioPath)
        return (AVURLAsset(url: url), url)
    }

    /// Exports a `[startSec, startSec + durationSec]` audio slice from `asset` (or `sourceFileURL` via `AVAudioFile`)
    /// into a temporary `.m4a` / 16 kHz mono PCM `.caf` file suitable for Apple on-device Speech & SoundAnalysis.
    private static func exportAudioChunkToTempFile(
        asset: AVAsset,
        sourceFileURL: URL? = nil,
        startSec: Double,
        durationSec: Double
    ) async -> URL? {
        let tmpDir = FileManager.default.temporaryDirectory
        let timeRange = CMTimeRange(
            start: CMTime(seconds: max(0, startSec), preferredTimescale: 600),
            duration: CMTime(seconds: max(0.2, durationSec), preferredTimescale: 600)
        )

        // Primary path: fast hardware-accelerated Apple M4A audio-only export
        let m4aURL = tmpDir.appendingPathComponent("trove_speech_chunk_\(UUID().uuidString).m4a")
        if let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) {
            session.timeRange = timeRange
            do {
                try await session.troveExport(to: m4aURL, as: .m4a)
                if FileManager.default.fileExists(atPath: m4aURL.path) {
                    return m4aURL
                }
            } catch {
                try? FileManager.default.removeItem(at: m4aURL)
            }
        }

        // Fallback path A: AVAssetReader -> AVAssetWriter PCM CAF for containers where M4A preset is unavailable
        let cafURL = tmpDir.appendingPathComponent("trove_speech_chunk_\(UUID().uuidString).caf")
        let fallbackOK: Bool = await Task.detached(priority: .utility) { () -> Bool in
            guard let tracks = try? await asset.loadTracks(withMediaType: .audio),
                  let audioTrack = tracks.first,
                  let reader = try? AVAssetReader(asset: asset)
            else { return false }
            reader.timeRange = timeRange
            let readerSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            let readerOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: readerSettings)
            guard reader.canAdd(readerOutput) else { return false }
            reader.add(readerOutput)

            guard let writer = try? AVAssetWriter(outputURL: cafURL, fileType: .caf) else { return false }
            let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: readerSettings)
            writerInput.expectsMediaDataInRealTime = false
            guard writer.canAdd(writerInput) else { return false }
            writer.add(writerInput)

            guard reader.startReading(), writer.startWriting() else { return false }
            writer.startSession(atSourceTime: timeRange.start)

            while !Task.isCancelled {
                if !writerInput.isReadyForMoreMediaData {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                    continue
                }
                guard let sample = readerOutput.copyNextSampleBuffer() else { break }
                writerInput.append(sample)
            }
            writerInput.markAsFinished()
            if Task.isCancelled {
                reader.cancelReading()
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: cafURL)
                return false
            }
            await writer.finishWriting()
            return writer.status == .completed && FileManager.default.fileExists(atPath: cafURL.path)
        }.value

        if fallbackOK {
            return cafURL
        }
        try? FileManager.default.removeItem(at: cafURL)

        // Fallback path B: CoreAudio `AVAudioFile` slice export (covers FLAC / CAF / OGG-CoreAudio containers).
        if let sourceFileURL {
            let audioFileCafURL = tmpDir.appendingPathComponent("trove_speech_avf_\(UUID().uuidString).caf")
            let avfOK: Bool = await Task.detached(priority: .utility) { () -> Bool in
                guard let inFile = try? AVAudioFile(forReading: sourceFileURL) else { return false }
                let sr = inFile.processingFormat.sampleRate
                guard sr > 0, inFile.length > 0 else { return false }
                let startFrame = AVAudioFramePosition(max(0.0, startSec) * sr)
                guard startFrame < inFile.length else { return false }
                let desiredFrames = AVAudioFramePosition(max(0.2, durationSec) * sr)
                let framesToRead = min(inFile.length - startFrame, desiredFrames)
                guard framesToRead > 0 else { return false }

                inFile.framePosition = startFrame
                guard let outFile = try? AVAudioFile(
                    forWriting: audioFileCafURL,
                    settings: inFile.processingFormat.settings,
                    commonFormat: inFile.processingFormat.commonFormat,
                    interleaved: inFile.processingFormat.isInterleaved
                ) else { return false }

                let chunkFrames: AVAudioFrameCount = 32_768
                guard let buf = AVAudioPCMBuffer(pcmFormat: inFile.processingFormat, frameCapacity: chunkFrames) else {
                    return false
                }
                var remaining = framesToRead
                while remaining > 0 && !Task.isCancelled {
                    let count = AVAudioFrameCount(min(AVAudioFramePosition(chunkFrames), remaining))
                    do {
                        try inFile.read(into: buf, frameCount: count)
                        if buf.frameLength == 0 { break }
                        try outFile.write(from: buf)
                        remaining -= AVAudioFramePosition(buf.frameLength)
                    } catch {
                        return false
                    }
                }
                return !Task.isCancelled && FileManager.default.fileExists(atPath: audioFileCafURL.path)
            }.value
            if avfOK {
                return audioFileCafURL
            }
            try? FileManager.default.removeItem(at: audioFileCafURL)
        }
        return nil
    }

    /// Safely probes whether `asset` / `url` contains a decodable audio track via `AVFoundation` / `AVAudioFile`.
    private static func probePlayableAudioContainer(
        asset: AVAsset,
        url: URL?
    ) async -> (hasAudioTrack: Bool, durationSec: Double?, needsTranscode: Bool) {
        let extLower = url?.pathExtension.lowercased() ?? ""
        let nativeDirect = !extLower.isEmpty && directSpeechNativeExts.contains(extLower)

        let avTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        if !avTracks.isEmpty {
            let dur = await probeAudioDurationSeconds(asset: asset, url: url)
            return (true, dur, !nativeDirect)
        }

        if let url {
            let avFileDur: Double? = await Task.detached(priority: .utility) { () -> Double? in
                guard let file = try? AVAudioFile(forReading: url),
                      file.processingFormat.sampleRate > 0,
                      file.length > 0
                else { return nil }
                let sec = Double(file.length) / file.processingFormat.sampleRate
                return (sec.isFinite && sec > 0) ? sec : nil
            }.value
            if let avFileDur {
                return (true, avFileDur, !nativeDirect)
            }
        }
        return (false, nil, true)
    }

    /// Detailed on-device speech transcription surfacing explicit TCC, offline model, cloud-only,
    /// format, and timeout diagnostics. Supports chunked 90s sliding-window transcription up to 30 min,
    /// safe AVFoundation container probing + transcoding (FLAC/MKV/WebM/etc.), and `apple-photos://` resolution.
    /// Strictly enforces `requiresOnDeviceRecognition = true`.
    static func transcribeOnDeviceDetailed(
        audioPath: String,
        aiPrivacy: Int,
        folderAllowed: Bool,
        locale: Locale = .current
    ) async -> AudioTranscriptionStatus {
        // 1. Fail-closed privacy guard: zero file I/O, zero decoding when blocked.
        guard isIndexingPermitted(aiPrivacy: aiPrivacy, folderAllowed: folderAllowed) else {
            return .privacyBlocked
        }

        // 2. Local file / Apple Photos resolution & iCloud download-storm guard.
        guard let source = await resolveAudioSource(for: audioPath) else {
            return .missingOrCloudFile
        }

        // 2.5. Reject purely symbolic MIDI files upfront; probe all other containers safely via AVFoundation.
        if let localURL = source.localFileURL {
            let extLower = localURL.pathExtension.lowercased()
            if unsupportedSpeechCodecExts.contains(extLower) {
                return .unsupportedFormat(
                    ".\(extLower.uppercased()) 为乐谱控制文件（不含音频波形），无法执行端侧语音转写"
                )
            }
        }

        // 2.6. Probe audio track & duration via AVFoundation / AVAudioFile; reject only if undecodable or > 30m.
        let containerProbe = await probePlayableAudioContainer(asset: source.asset, url: source.localFileURL)
        guard containerProbe.hasAudioTrack else {
            let extLabel = source.localFileURL?.pathExtension.uppercased() ?? "MEDIA"
            return .unsupportedFormat("未能通过 AVFoundation 在此 .\(extLabel) 文件中探测到可解码音轨")
        }
        let durationSec = containerProbe.durationSec
        if let durationSec, durationSec > maxTranscriptionSeconds {
            return .durationLimitExceeded(durationSec: durationSec, maxSec: maxTranscriptionSeconds)
        }

        // 3. Thermal / Low-Power cooperative pacing via TroveBackgroundScheduler.
        let scheduler = await MainActor.run { TroveBackgroundScheduler.shared }
        do {
            try await scheduler.waitForComputeSlot(kind: .audioTranscribe)
        } catch {
            return .cancelled
        }

        if Task.isCancelled { return .cancelled }

        #if arch(x86_64)
        // On Intel Macs, Apple Speech does not support offline on-device recognition (`supportsOnDeviceRecognition == false`).
        // Fail fast before triggering a pointless Speech TCC dialog, surfacing the honest Intel-specific status message.
        if SFSpeechRecognizer(locale: locale)?.supportsOnDeviceRecognition != true {
            return .offlineModelUnavailable(localeIdentifier: locale.identifier)
        }
        #endif

        // 4. Verify Speech authorization without triggering TCC SIGABRT in unbundled CLI binaries.
        guard await ensureSpeechAuthorizationSafely() else {
            return .permissionDenied
        }

        guard let recognizer = SFSpeechRecognizer(locale: locale),
              recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition
        else {
            return .offlineModelUnavailable(localeIdentifier: locale.identifier)
        }

        // Fast path: direct single-shot recognition for Speech-native local files <= 120s.
        if let localURL = source.localFileURL,
           !containerProbe.needsTranscode,
           (durationSec ?? 0) <= singleShotMaxSeconds
        {
            let request = SFSpeechURLRecognitionRequest(url: localURL)
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = false
            request.addsPunctuation = true
            return await runOnDeviceRecognition(recognizer: recognizer, request: request, localeIdentifier: locale.identifier)
        }

        // Chunked 90-second sliding-window path for long audio (>120s up to 30m), transcoded containers
        // (FLAC / MKV / WebM / etc.), or non-file AVCompositions (Apple Photos).
        let totalDur = max(durationSec ?? chunkWindowSeconds, 0.5)
        var allSegments: [TranscriptSegment] = []
        var chunkStart: Double = 0.0
        var lastErrorStatus: AudioTranscriptionStatus? = nil

        while chunkStart < totalDur - 0.15 {
            if Task.isCancelled { return .cancelled }
            do {
                try await scheduler.waitForComputeSlot(kind: .audioTranscribe)
            } catch {
                return .cancelled
            }

            let chunkDur = min(chunkWindowSeconds, totalDur - chunkStart)
            guard let tempURL = await exportAudioChunkToTempFile(
                asset: source.asset,
                sourceFileURL: source.localFileURL,
                startSec: chunkStart,
                durationSec: chunkDur
            ) else {
                if allSegments.isEmpty {
                    return .unsupportedFormat("无法切片导出音频片段进行端侧语音识别")
                }
                break
            }
            defer {
                try? FileManager.default.removeItem(at: tempURL)
            }

            let request = SFSpeechURLRecognitionRequest(url: tempURL)
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = false
            request.addsPunctuation = true

            let chunkStatus = await runOnDeviceRecognition(
                recognizer: recognizer,
                request: request,
                localeIdentifier: locale.identifier
            )
            switch chunkStatus {
            case .success(let segs):
                let offset = chunkStart
                for seg in segs {
                    allSegments.append(TranscriptSegment(
                        startSec: seg.startSec + offset,
                        endSec: seg.endSec + offset,
                        text: seg.text
                    ))
                }
            case .emptySpeech:
                // Silence or music in this 90s window — continue to subsequent chunks.
                break
            case .permissionDenied, .offlineModelUnavailable, .cancelled:
                return chunkStatus
            case .timeout, .unsupportedFormat, .privacyBlocked, .missingOrCloudFile, .durationLimitExceeded:
                lastErrorStatus = chunkStatus
            }

            chunkStart += chunkWindowSeconds
        }

        if !allSegments.isEmpty {
            return .success(allSegments)
        }
        return lastErrorStatus ?? .emptySpeech
    }

    // MARK: - Cancellable On-Device SoundAnalysis Tagging

    /// On-device acoustic event tagging via Apple's built-in `SoundAnalysis` classifier (`version1`).
    /// Supports both local files and `apple-photos://` assets. Properly wires `withTaskCancellationHandler`
    /// -> `analyzer.cancelAnalysis()` so switching assets cancels immediately.
    static func classifyAudioIfAllowed(
        audioPath: String,
        aiPrivacy: Int,
        folderAllowed: Bool
    ) async -> [String] {
        // 1. Fail-closed privacy guard: zero file I/O, zero decoding when blocked.
        guard isIndexingPermitted(aiPrivacy: aiPrivacy, folderAllowed: folderAllowed) else {
            return []
        }

        // 2. Local file / Apple Photos resolution & iCloud download-storm guard.
        guard let source = await resolveAudioSource(for: audioPath) else {
            return []
        }

        // 3. Thermal / Low-Power cooperative pacing via TroveBackgroundScheduler.
        let scheduler = await MainActor.run { TroveBackgroundScheduler.shared }
        do {
            try await scheduler.waitForComputeSlot(kind: .audioTranscribe)
        } catch {
            return []
        }

        if Task.isCancelled { return [] }

        let targetURL: URL
        var tempCleanupURL: URL? = nil
        let directExt = source.localFileURL?.pathExtension.lowercased() ?? ""
        if let direct = source.localFileURL, directSpeechNativeExts.contains(directExt) {
            targetURL = direct
        } else {
            let dur = await probeAudioDurationSeconds(asset: source.asset, url: source.localFileURL) ?? 60.0
            guard let exported = await exportAudioChunkToTempFile(
                asset: source.asset,
                sourceFileURL: source.localFileURL,
                startSec: 0,
                durationSec: min(60.0, max(1.0, dur))
            ) else {
                return []
            }
            targetURL = exported
            tempCleanupURL = exported
        }
        defer {
            if let tempCleanupURL {
                try? FileManager.default.removeItem(at: tempCleanupURL)
            }
        }

        final class AnalyzerBox: @unchecked Sendable {
            private let lock = NSLock()
            private var analyzer: SNAudioFileAnalyzer?
            private var cancelled = false

            func attach(_ a: SNAudioFileAnalyzer) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if cancelled {
                    a.cancelAnalysis()
                    return false
                }
                analyzer = a
                return true
            }

            func cancel() {
                lock.lock()
                cancelled = true
                let active = analyzer
                lock.unlock()
                active?.cancelAnalysis()
            }

            func detach() {
                lock.lock()
                analyzer = nil
                lock.unlock()
            }
        }

        let box = AnalyzerBox()

        return await withTaskCancellationHandler {
            await Task.detached(priority: .utility) { () -> [String] in
                if Task.isCancelled { return [] }
                do {
                    let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
                    request.windowDuration = CMTime(seconds: 1.5, preferredTimescale: 600)
                    request.overlapFactor = 0.25

                    let analyzer = try SNAudioFileAnalyzer(url: targetURL)
                    let collector = SoundClassificationCollector(minConfidence: minSoundConfidence)
                    try analyzer.add(request, withObserver: collector)
                    guard box.attach(analyzer) else { return [] }
                    defer { box.detach() }
                    analyzer.analyze()

                    if Task.isCancelled {
                        return []
                    }
                    return collector.topLabels(limit: maxSoundTags)
                } catch {
                    return []
                }
            }.value
        } onCancel: {
            box.cancel()
        }
    }

    // MARK: - Speech Recognition Helpers

    private static func ensureSpeechAuthorizationSafely() async -> Bool {
        let current = SFSpeechRecognizer.authorizationStatus()
        switch current {
        case .authorized:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            // Avoid macOS TCC SIGABRT if invoked from an unbundled CLI/verify executable without Info.plist key.
            guard Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil else {
                return false
            }
            return await withCheckedContinuation { cont in
                SFSpeechRecognizer.requestAuthorization { status in
                    cont.resume(returning: status == .authorized)
                }
            }
        @unknown default:
            return false
        }
    }

    private static func probeAudioDurationSeconds(asset: AVAsset, url: URL?) async -> Double? {
        if let cmDur = try? await asset.load(.duration) {
            let sec = CMTimeGetSeconds(cmDur)
            if sec.isFinite && sec > 0 {
                return sec
            }
        }
        guard let url else { return nil }
        return await Task.detached(priority: .utility) { () -> Double? in
            guard let file = try? AVAudioFile(forReading: url),
                  file.processingFormat.sampleRate > 0,
                  file.length > 0
            else { return nil }
            let sec = Double(file.length) / file.processingFormat.sampleRate
            return (sec.isFinite && sec > 0) ? sec : nil
        }.value
    }

    private static func runOnDeviceRecognition(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechURLRecognitionRequest,
        localeIdentifier: String
    ) async -> AudioTranscriptionStatus {
        final class RecognitionState: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
            var task: SFSpeechRecognitionTask?
            var timeoutWorkItem: DispatchWorkItem?
            var continuation: CheckedContinuation<AudioTranscriptionStatus, Never>?

            func complete(with status: AudioTranscriptionStatus) {
                let cont: CheckedContinuation<AudioTranscriptionStatus, Never>? = lock.withLock {
                    guard !finished else { return nil }
                    finished = true
                    timeoutWorkItem?.cancel()
                    timeoutWorkItem = nil
                    let c = continuation
                    continuation = nil
                    return c
                }
                cont?.resume(returning: status)
            }

            func cancel(with status: AudioTranscriptionStatus) {
                let (t, cont): (SFSpeechRecognitionTask?, CheckedContinuation<AudioTranscriptionStatus, Never>?) = lock.withLock {
                    guard !finished else { return (nil, nil) }
                    finished = true
                    timeoutWorkItem?.cancel()
                    timeoutWorkItem = nil
                    let c = continuation
                    continuation = nil
                    return (task, c)
                }
                t?.cancel()
                cont?.resume(returning: status)
            }
        }

        let state = RecognitionState()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let alreadyFinished: Bool = state.lock.withLock {
                    if state.finished {
                        return true
                    }
                    state.continuation = cont
                    return false
                }
                if alreadyFinished {
                    cont.resume(returning: .cancelled)
                    return
                }

                let timeout = DispatchWorkItem {
                    state.cancel(with: .timeout)
                }
                let cancelledBeforeTimeout: Bool = state.lock.withLock {
                    if state.finished { return true }
                    state.timeoutWorkItem = timeout
                    return false
                }
                if cancelledBeforeTimeout { return }

                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + perChunkTimeoutSeconds,
                    execute: timeout
                )

                let recTask = recognizer.recognitionTask(with: request) { result, error in
                    if let result, result.isFinal {
                        let segments = buildTranscriptSegments(from: result.bestTranscription)
                        state.complete(with: segments.isEmpty ? .emptySpeech : .success(segments))
                    } else if let error {
                        let nsErr = error as NSError
                        // macOS Speech framework returns code 1110 / 203 when audio contains no speech.
                        let lower = nsErr.localizedDescription.lowercased()
                        if nsErr.code == 1110 || nsErr.code == 203 || lower.contains("no speech") {
                            state.complete(with: .emptySpeech)
                        } else if lower.contains("not authorized") || lower.contains("permission") || nsErr.code == 1700 {
                            state.complete(with: .permissionDenied)
                        } else if lower.contains("offline") || lower.contains("on-device") || lower.contains("dictation") || lower.contains("asset") {
                            state.complete(with: .offlineModelUnavailable(localeIdentifier: localeIdentifier))
                        } else if lower.contains("cannot open") || lower.contains("decode") || lower.contains("format") || lower.contains("codec") {
                            state.complete(with: .unsupportedFormat("无法解码此音频编码，请转为 WAV / M4A / MP3 后重试（\(nsErr.localizedDescription)）"))
                        } else {
                            state.complete(with: .unsupportedFormat(nsErr.localizedDescription))
                        }
                    }
                }
                let shouldCancelTask: Bool = state.lock.withLock {
                    if state.finished { return true }
                    state.task = recTask
                    return false
                }
                if shouldCancelTask {
                    recTask.cancel()
                }
            }
        } onCancel: {
            state.cancel(with: .cancelled)
        }
    }

    /// Groups word-level `SFTranscriptionSegment` tokens into readable, click-to-seek phrase chunks.
    private static func buildTranscriptSegments(from transcription: SFTranscription) -> [TranscriptSegment] {
        let rawSegments = transcription.segments
        guard !rawSegments.isEmpty else {
            let trimmed = transcription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return [] }
            return [TranscriptSegment(startSec: 0, endSec: 0, text: trimmed)]
        }

        let sentenceTerminators: Set<Character> = [".", "!", "?", "。", "！", "？", "；", ";"]
        var out: [TranscriptSegment] = []
        var curStart: Double? = nil
        var curEnd: Double = 0
        var curTokens: [String] = []

        func flush() {
            guard let start = curStart, !curTokens.isEmpty else { return }
            let joined = joinTranscriptTokens(curTokens).trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                out.append(TranscriptSegment(startSec: start, endSec: max(start, curEnd), text: joined))
            }
            curStart = nil
            curEnd = 0
            curTokens.removeAll(keepingCapacity: true)
        }

        for seg in rawSegments {
            let token = seg.substring.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            let segStart = max(0, seg.timestamp)
            let segEnd = max(segStart, segStart + max(0, seg.duration))

            if let start = curStart {
                let pauseGap = segStart - curEnd
                let chunkSpan = segEnd - start
                if pauseGap > 0.85 || chunkSpan > 8.0 || curTokens.count >= 24 {
                    flush()
                }
            }

            if curStart == nil {
                curStart = segStart
            }
            curEnd = segEnd
            curTokens.append(token)

            if let lastChar = token.last, sentenceTerminators.contains(lastChar) {
                flush()
            }
        }
        flush()
        return out
    }

    /// Joins CJK tokens without spurious spaces while keeping spaces between Latin words.
    private static func joinTranscriptTokens(_ tokens: [String]) -> String {
        guard !tokens.isEmpty else { return "" }
        var out = ""
        out.reserveCapacity(tokens.count * 6)
        for token in tokens {
            if out.isEmpty {
                out.append(token)
                continue
            }
            let prevCJK = out.unicodeScalars.last.map(isCJKScalar) ?? false
            let nextCJK = token.unicodeScalars.first.map(isCJKScalar) ?? false
            let nextPunct = token.first.map { ",.!?;:，。！？；：、)".contains($0) } ?? false
            if prevCJK || nextCJK || nextPunct {
                out.append(token)
            } else {
                out.append(" ")
                out.append(token)
            }
        }
        return out
    }

    private static func isCJKScalar(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x3000...0x303F).contains(v)
            || (0x3040...0x30FF).contains(v)
            || (0xAC00...0xD7AF).contains(v)
            || (0xFF00...0xFFEF).contains(v)
    }
}

// MARK: - SoundAnalysis Observer

private final class SoundClassificationCollector: NSObject, SNResultsObserving, @unchecked Sendable {
    private let minConfidence: Double
    private let lock = NSLock()
    private var peakByIdentifier: [String: Double] = [:]

    init(minConfidence: Double) {
        self.minConfidence = minConfidence
    }

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let res = result as? SNClassificationResult else { return }
        lock.lock()
        for cls in res.classifications where cls.confidence >= minConfidence {
            let id = cls.identifier
            if let prev = peakByIdentifier[id] {
                if cls.confidence > prev { peakByIdentifier[id] = cls.confidence }
            } else {
                peakByIdentifier[id] = cls.confidence
            }
        }
        lock.unlock()
    }

    func topLabels(limit: Int) -> [String] {
        lock.lock()
        let snapshot = peakByIdentifier
        lock.unlock()
        return snapshot
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .prefix(max(1, limit))
            .map { $0.key.replacingOccurrences(of: "_", with: " ") }
    }
}
