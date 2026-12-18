import AppKit
import AVFoundation
import AVKit
import CoreMedia
import SwiftUI

// MARK: - Professional Lightbox Video Controller & Player

extension Notification.Name {
    /// Posted by Inspector or external marker panels to seek the active Lightbox video:
    /// `userInfo: ["itemId": String, "seconds": Double]`.
    static let troveLightboxSeekVideo = Notification.Name("trove.lightboxSeekVideo")
}

// `VideoBookmarkColor` & `LightboxVideoBookmark` live in `Core/WorkspaceModels.swift`
// so `Core/TrovePaths.swift` compiles without SwiftUI/AVFoundation dependencies.

extension VideoBookmarkColor {
    var swiftUIColor: Color {
        switch self {
        case .blue: return .blue
        case .green: return .green
        case .orange: return .orange
        case .red: return .red
        case .purple: return .purple
        }
    }
}

extension LightboxVideoBookmark {
    var asExportItem: VideoMarkerExportItem {
        VideoMarkerExportItem(
            id: id,
            startSeconds: timestampSeconds,
            endSeconds: endTimestampSeconds,
            label: label.isEmpty ? "Marker" : label,
            note: note,
            colorName: color
        )
    }
}

@MainActor
final class LightboxVideoController: ObservableObject {
    static let speedPresets: [Float] = [0.1, 0.25, 0.5, 1.0, 1.5, 2.0, 3.0, 4.0]
    static let shuttleReverseRates: [Float] = [-1.0, -2.0, -4.0]
    static let shuttleForwardRates: [Float] = [1.0, 2.0, 4.0, 8.0]
    static let knownUnsupportedContainers: Set<String> = [
        "mkv", "webm", "avi", "wmv", "flv", "ogv", "rmvb", "vob",
    ]

    @Published var isPlaying: Bool = false
    @Published var currentTimeSeconds: Double = 0.0
    @Published var durationSeconds: Double = 0.0
    @Published var playbackRate: Float = 1.0
    @Published var shuttleRate: Float = 0.0
    @Published var isLooping: Bool = false
    @Published var isCapturingFrame: Bool = false
    @Published var nominalFrameRate: Float = 30.0

    // Audio Volume & Auto-Mute on Extreme Speeds (0.1x / 4x)
    @Published var volume: Float = 1.0
    @Published var isUserMuted: Bool = false
    @Published var isAutoMutedForExtremeSpeed: Bool = false

    // A-B Loop (I / O)
    @Published var loopInSeconds: Double? = nil
    @Published var loopOutSeconds: Double? = nil
    @Published var isABLoopEnabled: Bool = false

    // Timestamped Shot Markers / Bookmarks
    @Published var bookmarks: [LightboxVideoBookmark] = []

    // Long-Form Resume State (>= 120s via VideoResumeStore)
    @Published var resumedFromSeconds: Double? = nil
    @Published private(set) var currentItemId: String = ""

    // Probed Track Capabilities (used by Unified Metal Stage)
    @Published private(set) var preferredRotationQuarterTurns: UInt8 = 0
    @Published private(set) var isHDRContent: Bool = false
    @Published private(set) var hasAudioTrack: Bool = true
    @Published private(set) var hasAlphaChannel: Bool = false
    @Published private(set) var naturalPixelSize: CGSize = .zero
    /// Monotonic token incremented on seek/step/load so paused Metal previews repaint cleanly with 0 idle CPU.
    @Published private(set) var renderRefreshToken: UInt64 = 0

    // Container / Playback Failure Diagnostics
    @Published var playbackFailed: Bool = false
    @Published var failureReason: String? = nil
    @Published var unsupportedContainerExt: String? = nil
    @Published var isAwaitingCloudVideo: Bool = false
    @Published var applePhotosVersion: ApplePhotosVersionMode = .edited

    /// Optional persistence callback invoked whenever bookmarks are added, edited, or removed.
    var onBookmarksChanged: (([LightboxVideoBookmark]) -> Void)?

    /// Watch-footprint persistence context bound by `LightboxOverlayView` / `MotionVideoStageView`.
    weak var watchTrackingLib: TroveLibraryHandle? = nil
    var watchTrackingIsReadOnly: Bool = true

    private(set) var player: AVPlayer? = nil
    private(set) var currentURL: URL? = nil

    private var timeObserver: Any? = nil
    private var endObserver: NSObjectProtocol? = nil
    private var failEndObserver: NSObjectProtocol? = nil
    private var seekNotificationObserver: NSObjectProtocol? = nil
    private var pauseNotificationObserver: NSObjectProtocol? = nil
    private var statusObservation: NSKeyValueObservation? = nil
    private var itemStatusObservation: NSKeyValueObservation? = nil
    private var metadataTask: Task<Void, Never>? = nil
    private var applePhotosLoadTask: Task<Void, Never>? = nil
    private var reverseShuttleTimer: Timer? = nil
    private var lastResumeRecordedTime: CFTimeInterval = 0
    private var hasAppliedInitialResume: Bool = false

    var isEffectivelyMuted: Bool {
        isUserMuted || isAutoMutedForExtremeSpeed
    }

    init() {
        seekNotificationObserver = NotificationCenter.default.addObserver(
            forName: .troveLightboxSeekVideo,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let targetItemId = note.userInfo?["itemId"] as? String
            let targetSeconds = (note.userInfo?["seconds"] as? NSNumber)?.doubleValue
                ?? (note.userInfo?["seconds"] as? Double)
            MainActor.assumeIsolated {
                guard let self, let sec = targetSeconds, sec.isFinite else { return }
                if let targetItemId, !targetItemId.isEmpty,
                   !self.currentItemId.isEmpty, targetItemId != self.currentItemId
                {
                    return
                }
                self.seek(toSeconds: sec)
            }
        }
        pauseNotificationObserver = NotificationCenter.default.addObserver(
            forName: .trovePauseActiveVideo,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pause()
            }
        }
    }

    deinit {
        if let obs = seekNotificationObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = pauseNotificationObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func load(url: URL, itemId: String? = nil, initialSeekSeconds: Double? = nil) {
        MatroskaWebMDecoder.registerSupplementalDecoders()
        let resolvedId = (itemId?.isEmpty == false) ? itemId! : url.path
        if currentURL == url, player != nil {
            if currentItemId != resolvedId {
                VideoWatchTracker.shared.flushAndEndSession(
                    lib: watchTrackingLib,
                    isReadOnly: watchTrackingIsReadOnly
                )
                currentItemId = resolvedId
            }
            if let initialSeekSeconds, initialSeekSeconds.isFinite {
                seekAndPlay(toSeconds: initialSeekSeconds)
            }
            return
        }
        teardown()
        currentURL = url
        currentItemId = resolvedId
        hasAppliedInitialResume = (initialSeekSeconds != nil)
        resumedFromSeconds = nil
        lastResumeRecordedTime = 0

        let ext = url.pathExtension.lowercased()
        if let apLocalId = ApplePhotosURI.localIdentifier(fromURL: url) {
            let requestedVersion = applePhotosVersion
            isAwaitingCloudVideo = false
            applePhotosLoadTask = Task { @MainActor [weak self] in
                let res = await ApplePhotosBridge.shared.requestAVAsset(
                    localIdentifier: apLocalId,
                    version: requestedVersion,
                    allowNetwork: false
                )
                guard let self, !Task.isCancelled, self.currentURL == url else { return }
                if let avAsset = res.avAsset {
                    self.isAwaitingCloudVideo = false
                    self.attachLoadedAsset(
                        avAsset,
                        url: url,
                        ext: "mov",
                        initialSeekSeconds: initialSeekSeconds
                    )
                } else if res.isInCloud {
                    self.isAwaitingCloudVideo = true
                    self.playbackFailed = false
                    self.failureReason = nil
                } else {
                    self.markPlaybackFailed(ext: "mov", rawError: res.errorMessage ?? "无法从系统「照片」加载视频")
                }
            }
            return
        }

        let fileAsset = AVURLAsset(url: url)
        attachLoadedAsset(fileAsset, url: url, ext: ext, initialSeekSeconds: initialSeekSeconds)
    }

    func reloadApplePhotosVersion(_ version: ApplePhotosVersionMode) {
        applePhotosVersion = version
        guard let url = currentURL, ApplePhotosURI.localIdentifier(fromURL: url) != nil else { return }
        let savedTime = currentTimeSeconds
        let savedItemId = currentItemId
        teardown()
        load(url: url, itemId: savedItemId.isEmpty ? nil : savedItemId, initialSeekSeconds: savedTime > 0.1 ? savedTime : nil)
    }

    private func attachLoadedAsset(
        _ asset: AVAsset,
        url: URL,
        ext: String,
        initialSeekSeconds: Double?
    ) {
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .spectral
        let p = AVPlayer(playerItem: item)
        player = p
        applyAudioState(forEffectiveRate: playbackRate)

        statusObservation = p.observe(\.timeControlStatus, options: [.new]) { [weak self] pl, _ in
            let status = pl.timeControlStatus
            let playing = status == .playing
            DispatchQueue.main.async {
                guard let self else { return }
                if self.reverseShuttleTimer == nil {
                    self.isPlaying = playing
                }
                if !playing {
                    self.recordResumePositionIfNeeded(force: true)
                    if status == .paused {
                        self.noteWatchPaused()
                    }
                }
            }
        }

        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            let st = observedItem.status
            let errMsg = observedItem.error?.localizedDescription
            DispatchQueue.main.async {
                guard let self, self.currentURL == url else { return }
                if st == .failed {
                    self.markPlaybackFailed(ext: ext, rawError: errMsg)
                } else if st == .readyToPlay {
                    self.renderRefreshToken &+= 1
                }
            }
        }

        failEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            MainActor.assumeIsolated {
                guard let self, self.currentURL == url else { return }
                self.markPlaybackFailed(ext: ext, rawError: err?.localizedDescription)
            }
        }

        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.durationSeconds <= 0, let dur = self.player?.currentItem?.duration {
                    let ds = CMTimeGetSeconds(dur)
                    if ds.isFinite && ds > 0 {
                        self.durationSeconds = ds
                        self.applyResumeIfEligible(duration: ds)
                    }
                }
                let sec = CMTimeGetSeconds(t)
                if sec.isFinite && sec >= 0 {
                    self.currentTimeSeconds = sec
                    // Enforce A-B loop wrap during forward playback
                    if self.isABLoopEnabled,
                       let a = self.loopInSeconds,
                       let b = self.loopOutSeconds,
                       b > a + 0.05,
                       self.reverseShuttleTimer == nil,
                       sec >= b - 0.02
                    {
                        let target = CMTime(seconds: a, preferredTimescale: 600)
                        self.player?.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                        self.currentTimeSeconds = a
                    }
                    self.recordResumePositionIfNeeded(force: false)
                    VideoWatchTracker.shared.notePlaybackTick(
                        itemId: self.currentItemId,
                        currentTime: self.currentTimeSeconds,
                        duration: self.durationSeconds,
                        isPlaying: self.isPlaying && self.reverseShuttleTimer == nil,
                        lib: self.watchTrackingLib,
                        isReadOnly: self.watchTrackingIsReadOnly
                    )
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let pl = self.player else { return }
                self.stopReverseShuttleTimer()
                if self.isABLoopEnabled, let a = self.loopInSeconds {
                    let target = CMTime(seconds: a, preferredTimescale: 600)
                    pl.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                    let r = max(0.1, self.shuttleRate > 0 ? self.shuttleRate : self.playbackRate)
                    self.applyAudioState(forEffectiveRate: r)
                    pl.playImmediately(atRate: r)
                    self.isPlaying = true
                } else if self.isLooping {
                    pl.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                    self.applyAudioState(forEffectiveRate: self.playbackRate)
                    pl.playImmediately(atRate: self.playbackRate)
                    self.isPlaying = true
                } else {
                    self.shuttleRate = 0
                    self.isPlaying = false
                    VideoWatchTracker.shared.flushAndEndSession(
                        lib: self.watchTrackingLib,
                        isReadOnly: self.watchTrackingIsReadOnly
                    )
                    if !self.currentItemId.isEmpty {
                        VideoResumeStore.shared.clear(itemId: self.currentItemId)
                    }
                }
            }
        }

        metadataTask = Task { [weak self] in
            let isPlayable = (try? await asset.load(.isPlayable)) ?? true
            var durSec: Double = 0
            var fps: Float = 30.0
            var rotQ: UInt8 = 0
            var isHDR = false
            var hasAlpha = false
            var hasAudio = false
            var natSize: CGSize = .zero

            if isPlayable {
                if let dur = try? await asset.load(.duration) {
                    let s = CMTimeGetSeconds(dur)
                    if s.isFinite && s > 0 { durSec = s }
                }
                if let audioTracks = try? await asset.loadTracks(withMediaType: .audio) {
                    hasAudio = !audioTracks.isEmpty
                }
                if let tracks = try? await asset.loadTracks(withMediaType: .video), let first = tracks.first {
                    if let r = try? await first.load(.nominalFrameRate), r.isFinite && r > 0 {
                        fps = r
                    }
                    if let xf = try? await first.load(.preferredTransform) {
                        rotQ = Self.quarterTurns(from: xf)
                    }
                    if let ns = try? await first.load(.naturalSize), ns.width > 0, ns.height > 0 {
                        natSize = ns
                    }
                    if let fmts = try? await first.load(.formatDescriptions) {
                        for desc in fmts {
                            let subType = CMFormatDescriptionGetMediaSubType(desc)
                            // ProRes 4444 (ap4h / ap4x) or HEVC w/ alpha (muxa)
                            if subType == kCMVideoCodecType_AppleProRes4444
                                || subType == kCMVideoCodecType_AppleProRes4444XQ
                            {
                                hasAlpha = true
                            }
                            if let exts = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
                                if let tf = exts[kCMFormatDescriptionExtension_TransferFunction as String] as? String {
                                    if tf == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
                                        || tf == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
                                    {
                                        isHDR = true
                                    }
                                }
                                if let containsAlpha = exts["ContainsAlphaChannel"] as? Bool, containsAlpha {
                                    hasAlpha = true
                                }
                            }
                        }
                    }
                }
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.currentURL == url else { return }
                if !isPlayable {
                    self.markPlaybackFailed(ext: ext, rawError: nil)
                    return
                }
                if durSec > 0 {
                    self.durationSeconds = durSec
                    self.applyResumeIfEligible(duration: durSec)
                }
                self.nominalFrameRate = max(1.0, fps)
                self.preferredRotationQuarterTurns = rotQ
                self.isHDRContent = isHDR
                self.hasAudioTrack = hasAudio
                self.hasAlphaChannel = hasAlpha
                self.naturalPixelSize = natSize
                self.renderRefreshToken &+= 1
            }
        }

        if let initialSeekSeconds, initialSeekSeconds.isFinite {
            let clampedStart = max(0.0, initialSeekSeconds)
            currentTimeSeconds = clampedStart
            p.seek(
                to: CMTime(seconds: clampedStart, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
        }

        p.playImmediately(atRate: playbackRate)
        isPlaying = true
        renderRefreshToken &+= 1
    }

    private nonisolated static func quarterTurns(from t: CGAffineTransform) -> UInt8 {
        let angle = atan2(t.b, t.a)
        let deg = Int((angle * 180.0 / .pi).rounded())
        let norm = ((deg % 360) + 360) % 360
        switch norm {
        case 45..<135: return 1
        case 135..<225: return 2
        case 225..<315: return 3
        default: return 0
        }
    }

    private func applyResumeIfEligible(duration: Double) {
        guard !hasAppliedInitialResume,
              !currentItemId.isEmpty,
              duration >= VideoResumeStore.minResumeDurationSeconds
        else { return }
        hasAppliedInitialResume = true
        if let savedSec = VideoResumeStore.shared.resumeSeconds(for: currentItemId, duration: duration) {
            resumedFromSeconds = savedSec
            seek(toSeconds: savedSec)
        }
    }

    private func recordResumePositionIfNeeded(force: Bool) {
        guard !currentItemId.isEmpty,
              durationSeconds >= VideoResumeStore.minResumeDurationSeconds,
              currentTimeSeconds.isFinite
        else { return }
        let now = CACurrentMediaTime()
        if !force && (now - lastResumeRecordedTime) < 2.0 {
            return
        }
        lastResumeRecordedTime = now
        VideoResumeStore.shared.record(
            itemId: currentItemId,
            seconds: currentTimeSeconds,
            duration: durationSeconds
        )
    }

    func restartFromBeginning() {
        resumedFromSeconds = nil
        if !currentItemId.isEmpty {
            VideoResumeStore.shared.clear(itemId: currentItemId)
        }
        seek(toSeconds: 0.0)
    }

    func dismissResumeBanner() {
        resumedFromSeconds = nil
    }

    func toggleMute() {
        isUserMuted.toggle()
        let activeRate = abs(shuttleRate) > 0.01 ? abs(shuttleRate) : playbackRate
        applyAudioState(forEffectiveRate: activeRate)
    }

    func setVolume(_ next: Float) {
        volume = max(0.0, min(1.0, next))
        if volume > 0.01 && isUserMuted {
            isUserMuted = false
        }
        let activeRate = abs(shuttleRate) > 0.01 ? abs(shuttleRate) : playbackRate
        applyAudioState(forEffectiveRate: activeRate)
    }

    private func applyAudioState(forEffectiveRate rate: Float) {
        let absRate = abs(rate)
        let extreme = (absRate <= 0.15 || absRate >= 3.5)
        isAutoMutedForExtremeSpeed = extreme
        guard let pl = player else { return }
        pl.isMuted = isUserMuted || extreme
        pl.volume = volume
    }

    private func markPlaybackFailed(ext: String, rawError: String?) {
        stopReverseShuttleTimer()
        player?.pause()
        isPlaying = false
        shuttleRate = 0
        VideoWatchTracker.shared.flushAndEndSession(
            lib: watchTrackingLib,
            isReadOnly: watchTrackingIsReadOnly
        )
        playbackFailed = true
        let cleanExt = ext.uppercased()
        if Self.knownUnsupportedContainers.contains(ext.lowercased()) {
            unsupportedContainerExt = cleanExt
            failureReason = TroveL10n.f(
                "video.error.unsupported_container",
                fallback: "%@ 容器或视频编码暂不被系统 AVFoundation 原生解码，请使用系统 QuickLook 或外部播放器（如 IINA / VLC）打开。",
                cleanExt
            )
        } else {
            unsupportedContainerExt = cleanExt.isEmpty ? nil : cleanExt
            if let rawError, !rawError.isEmpty {
                failureReason = TroveL10n.f(
                    "video.error.decode_failed_detail",
                    fallback: "系统播放器无法解码该视频（%@），可尝试 QuickLook 或默认应用打开。",
                    rawError
                )
            } else {
                failureReason = TroveL10n.t(
                    "video.error.decode_failed",
                    fallback: "系统 AVFoundation 无法播放该视频编码，可尝试 QuickLook 或默认应用打开。"
                )
            }
        }
    }

    private func noteWatchPaused() {
        VideoWatchTracker.shared.notePlaybackTick(
            itemId: currentItemId,
            currentTime: currentTimeSeconds,
            duration: durationSeconds,
            isPlaying: false,
            lib: watchTrackingLib,
            isReadOnly: watchTrackingIsReadOnly
        )
    }

    func pause() {
        stopReverseShuttleTimer()
        shuttleRate = 0
        player?.pause()
        isPlaying = false
        recordResumePositionIfNeeded(force: true)
        noteWatchPaused()
        renderRefreshToken &+= 1
    }

    func togglePlayPause() {
        guard let pl = player, !playbackFailed else { return }
        stopReverseShuttleTimer()
        shuttleRate = 0
        if isPlaying || pl.timeControlStatus == .playing {
            pl.pause()
            isPlaying = false
            recordResumePositionIfNeeded(force: true)
            noteWatchPaused()
        } else {
            if durationSeconds > 0 && currentTimeSeconds >= durationSeconds - 0.06 {
                let startSec = (isABLoopEnabled ? loopInSeconds : nil) ?? 0.0
                pl.seek(to: CMTime(seconds: startSec, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                currentTimeSeconds = startSec
            }
            applyAudioState(forEffectiveRate: playbackRate)
            pl.playImmediately(atRate: playbackRate)
            isPlaying = true
        }
        renderRefreshToken &+= 1
    }

    func seekAndPlay(toSeconds seconds: Double) {
        guard let pl = player, !playbackFailed else { return }
        stopReverseShuttleTimer()
        shuttleRate = 0
        hasAppliedInitialResume = true
        resumedFromSeconds = nil
        let upper = durationSeconds > 0 ? durationSeconds : .greatestFiniteMagnitude
        let clamped = max(0.0, min(upper, seconds.isFinite ? seconds : 0.0))
        currentTimeSeconds = clamped
        pl.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                self?.renderRefreshToken &+= 1
            }
        }
        applyAudioState(forEffectiveRate: playbackRate)
        pl.playImmediately(atRate: playbackRate)
        isPlaying = true
        renderRefreshToken &+= 1
    }

    func seek(toSeconds seconds: Double) {
        guard let pl = player, !playbackFailed else { return }
        let upper = durationSeconds > 0 ? durationSeconds : .greatestFiniteMagnitude
        let clamped = max(0.0, min(upper, seconds))
        currentTimeSeconds = clamped
        pl.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                self?.renderRefreshToken &+= 1
            }
        }
        renderRefreshToken &+= 1
    }

    func stepFrame(_ count: Int) {
        guard let pl = player, let item = pl.currentItem, !playbackFailed else { return }
        stopReverseShuttleTimer()
        shuttleRate = 0
        pl.pause()
        isPlaying = false
        noteWatchPaused()

        if abs(count) == 1 && ((count > 0 && item.canStepForward) || (count < 0 && item.canStepBackward)) {
            item.step(byCount: count)
            let sec = CMTimeGetSeconds(pl.currentTime())
            if sec.isFinite && sec >= 0 {
                currentTimeSeconds = sec
            }
            renderRefreshToken &+= 1
        } else {
            let stepSec = Double(count) / Double(max(1.0, nominalFrameRate))
            let cur = CMTimeGetSeconds(pl.currentTime())
            let base = cur.isFinite ? cur : currentTimeSeconds
            let clamped = max(0.0, min(durationSeconds > 0 ? durationSeconds : .greatestFiniteMagnitude, base + stepSec))
            let target = CMTime(seconds: clamped, preferredTimescale: 600)
            currentTimeSeconds = clamped
            pl.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                Task { @MainActor in
                    self?.renderRefreshToken &+= 1
                }
            }
            renderRefreshToken &+= 1
        }
    }

    func setPlaybackRate(_ rate: Float) {
        stopReverseShuttleTimer()
        shuttleRate = 0
        playbackRate = max(0.1, min(4.0, rate))
        applyAudioState(forEffectiveRate: playbackRate)
        if let pl = player, isPlaying || pl.timeControlStatus == .playing {
            pl.rate = playbackRate
        }
    }

    // MARK: - J / K / L Variable-Speed Shuttle (-4x / -2x / -1x / 0 / 1x / 2x / 4x / 8x)

    /// J key: reverse shuttle stepping `-1x -> -2x -> -4x`.
    func shuttleBackward() {
        guard let pl = player, let item = pl.currentItem, !playbackFailed else { return }
        let nextRate: Float
        if shuttleRate >= 0 {
            nextRate = Self.shuttleReverseRates[0]
        } else if let idx = Self.shuttleReverseRates.firstIndex(where: { abs($0 - shuttleRate) < 0.05 }) {
            nextRate = Self.shuttleReverseRates[min(Self.shuttleReverseRates.count - 1, idx + 1)]
        } else {
            nextRate = Self.shuttleReverseRates[0]
        }

        shuttleRate = nextRate
        isPlaying = true
        applyAudioState(forEffectiveRate: nextRate)

        let nativeReverseOK = (nextRate >= -1.0 && item.canPlayReverse)
            || (nextRate < -1.0 && item.canPlayFastReverse)
        if nativeReverseOK {
            stopReverseShuttleTimer()
            pl.playImmediately(atRate: nextRate)
        } else {
            pl.pause()
            startReverseShuttleTimer(rate: nextRate)
        }
        renderRefreshToken &+= 1
    }

    /// K key: stop shuttle & pause immediately.
    func shuttleStop() {
        stopReverseShuttleTimer()
        shuttleRate = 0
        player?.pause()
        isPlaying = false
        recordResumePositionIfNeeded(force: true)
        noteWatchPaused()
        renderRefreshToken &+= 1
    }

    /// L key: forward shuttle stepping `1x -> 2x -> 4x -> 8x`.
    func shuttleForward() {
        guard let pl = player, !playbackFailed else { return }
        stopReverseShuttleTimer()
        let nextRate: Float
        if shuttleRate <= 0 {
            nextRate = Self.shuttleForwardRates[0]
        } else if let idx = Self.shuttleForwardRates.firstIndex(where: { abs($0 - shuttleRate) < 0.05 }) {
            nextRate = Self.shuttleForwardRates[min(Self.shuttleForwardRates.count - 1, idx + 1)]
        } else {
            nextRate = Self.shuttleForwardRates[0]
        }

        shuttleRate = nextRate
        applyAudioState(forEffectiveRate: nextRate)
        if durationSeconds > 0 && currentTimeSeconds >= durationSeconds - 0.06 {
            pl.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            currentTimeSeconds = 0
        }
        pl.playImmediately(atRate: nextRate)
        isPlaying = true
        renderRefreshToken &+= 1
    }

    private func startReverseShuttleTimer(rate: Float) {
        stopReverseShuttleTimer()
        let tickInterval = 1.0 / 15.0
        let stepDelta = abs(Double(rate)) * tickInterval
        reverseShuttleTimer = Timer.scheduledTimer(withTimeInterval: tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let pl = self.player else { return }
                let floorSec = (self.isABLoopEnabled ? self.loopInSeconds : nil) ?? 0.0
                let nextSec = self.currentTimeSeconds - stepDelta
                if nextSec <= floorSec {
                    if self.isABLoopEnabled, let b = self.loopOutSeconds, b > floorSec + 0.05 {
                        self.currentTimeSeconds = b
                        pl.seek(to: CMTime(seconds: b, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                    } else {
                        self.currentTimeSeconds = floorSec
                        pl.seek(to: CMTime(seconds: floorSec, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                        self.shuttleStop()
                    }
                    self.renderRefreshToken &+= 1
                    return
                }
                self.currentTimeSeconds = nextSec
                let tol = CMTime(seconds: 0.08, preferredTimescale: 600)
                pl.seek(to: CMTime(seconds: nextSec, preferredTimescale: 600), toleranceBefore: tol, toleranceAfter: tol)
                self.renderRefreshToken &+= 1
            }
        }
    }

    private func stopReverseShuttleTimer() {
        reverseShuttleTimer?.invalidate()
        reverseShuttleTimer = nil
    }

    // MARK: - I / O A-B Loop Controls

    func setLoopIn() {
        let now = max(0.0, currentTimeSeconds)
        loopInSeconds = now
        if let b = loopOutSeconds, b <= now + 0.05 {
            loopOutSeconds = nil
            isABLoopEnabled = false
        } else if loopOutSeconds != nil {
            isABLoopEnabled = true
        }
    }

    func setLoopOut() {
        let now = max(0.0, currentTimeSeconds)
        if loopInSeconds == nil {
            loopInSeconds = 0.0
        }
        let a = loopInSeconds ?? 0.0
        guard now > a + 0.05 else { return }
        loopOutSeconds = now
        isABLoopEnabled = true
    }

    func toggleABLoop() {
        if isABLoopEnabled {
            isABLoopEnabled = false
        } else if let a = loopInSeconds, let b = loopOutSeconds, b > a + 0.05 {
            isABLoopEnabled = true
            if currentTimeSeconds < a || currentTimeSeconds > b {
                seek(toSeconds: a)
            }
        } else {
            setLoopIn()
        }
    }

    func clearABLoop() {
        loopInSeconds = nil
        loopOutSeconds = nil
        isABLoopEnabled = false
    }

    // MARK: - Timestamped Shot Markers & Range Bookmarks

    func loadBookmarks(_ list: [LightboxVideoBookmark]) {
        bookmarks = list.sorted { $0.timestampSeconds < $1.timestampSeconds }
    }

    @discardableResult
    func addBookmarkAtCurrentTime(
        label: String = "",
        note: String = "",
        color: VideoBookmarkColor = .blue
    ) -> LightboxVideoBookmark {
        let ts = max(0.0, currentTimeSeconds)
        let resolvedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? TroveL10n.f("video.marker.default_title", fallback: "镜头标记 #%d", bookmarks.count + 1)
            : label.trimmingCharacters(in: .whitespacesAndNewlines)
        let bm = LightboxVideoBookmark(
            timestampSeconds: ts,
            endTimestampSeconds: nil,
            label: resolvedLabel,
            note: note,
            color: color.rawValue
        )
        bookmarks.append(bm)
        bookmarks.sort { $0.timestampSeconds < $1.timestampSeconds }
        onBookmarksChanged?(bookmarks)
        return bm
    }

    /// Prefer I..O, otherwise mark up to three seconds forward or back from EOF.
    @discardableResult
    func addRangeBookmark(
        label: String = "",
        note: String = "",
        color: VideoBookmarkColor = .orange
    ) -> LightboxVideoBookmark {
        let startSec: Double
        let endSec: Double
        if let a = loopInSeconds, let b = loopOutSeconds, b > a + 0.05 {
            startSec = a
            endSec = b
        } else {
            if durationSeconds > 0, currentTimeSeconds >= durationSeconds {
                endSec = durationSeconds
                startSec = max(0, endSec - 3)
            } else {
                startSec = max(0, currentTimeSeconds)
                endSec = durationSeconds > 0 ? min(durationSeconds, startSec + 3) : startSec + 3
            }
        }
        let resolvedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? TroveL10n.f("video.marker.default_range_title", fallback: "区间标记 #%d", bookmarks.count + 1)
            : label.trimmingCharacters(in: .whitespacesAndNewlines)
        let bm = LightboxVideoBookmark(
            timestampSeconds: startSec,
            endTimestampSeconds: endSec,
            label: resolvedLabel,
            note: note,
            color: color.rawValue
        )
        bookmarks.append(bm)
        bookmarks.sort { $0.timestampSeconds < $1.timestampSeconds }
        onBookmarksChanged?(bookmarks)
        return bm
    }

    func updateBookmark(_ updated: LightboxVideoBookmark) {
        guard let idx = bookmarks.firstIndex(where: { $0.id == updated.id }) else { return }
        bookmarks[idx] = updated
        bookmarks.sort { $0.timestampSeconds < $1.timestampSeconds }
        onBookmarksChanged?(bookmarks)
    }

    func removeBookmark(id: String) {
        bookmarks.removeAll { $0.id == id }
        onBookmarksChanged?(bookmarks)
    }

    func jumpToNextBookmark() {
        let cur = currentTimeSeconds + 0.12
        if let next = bookmarks.first(where: { $0.timestampSeconds > cur }) {
            seek(toSeconds: next.timestampSeconds)
        } else if let first = bookmarks.first {
            seek(toSeconds: first.timestampSeconds)
        }
    }

    func jumpToPreviousBookmark() {
        let cur = currentTimeSeconds - 0.25
        if let prev = bookmarks.last(where: { $0.timestampSeconds < cur }) {
            seek(toSeconds: prev.timestampSeconds)
        } else if let last = bookmarks.last {
            seek(toSeconds: last.timestampSeconds)
        }
    }

    func toggleLoop() {
        isLooping.toggle()
    }

    /// Captures the exact current playback frame off the main thread via `AVAssetImageGenerator`.
    func captureCurrentFrame() async -> (cgImage: CGImage, timestampSeconds: Double)? {
        guard let url = currentURL, let pl = player, !playbackFailed else { return nil }
        guard !isCapturingFrame else { return nil }
        isCapturingFrame = true
        defer { isCapturingFrame = false }

        let nowTime = pl.currentTime()
        let rawSec = CMTimeGetSeconds(nowTime)
        let safeSec = (rawSec.isFinite && rawSec >= 0) ? rawSec : currentTimeSeconds
        let targetCM = CMTime(seconds: safeSec, preferredTimescale: 600)

        guard let cg = await Self.captureFrame(from: url, at: targetCM) else {
            return nil
        }
        return (cg, safeSec)
    }

    /// Reusable off-main exact frame extractor (shared by Lightbox capture button & E2E Media Probe).
    nonisolated static func captureFrame(from url: URL, at time: CMTime) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero

            if let exact = try? await gen.image(at: time).image {
                return exact
            }

            // Fallback with gentle tolerance for non-seekable GOPs or end-of-stream timestamps.
            gen.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
            if let near = try? await gen.image(at: time).image {
                return near
            }
            return try? await gen.image(at: .zero).image
        }.value
    }

    nonisolated static func captureFrame(from url: URL, atSeconds seconds: Double) async -> CGImage? {
        let clamped = max(0.0, seconds.isFinite ? seconds : 0.0)
        return await captureFrame(from: url, at: CMTime(seconds: clamped, preferredTimescale: 600))
    }

    func teardown() {
        recordResumePositionIfNeeded(force: true)
        VideoWatchTracker.shared.flushAndEndSession(
            lib: watchTrackingLib,
            isReadOnly: watchTrackingIsReadOnly
        )
        stopReverseShuttleTimer()
        applePhotosLoadTask?.cancel()
        applePhotosLoadTask = nil
        isAwaitingCloudVideo = false
        metadataTask?.cancel()
        metadataTask = nil
        statusObservation?.invalidate()
        statusObservation = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        if let obs = timeObserver, let pl = player {
            pl.removeTimeObserver(obs)
        }
        timeObserver = nil
        if let endObs = endObserver {
            NotificationCenter.default.removeObserver(endObs)
        }
        endObserver = nil
        if let failObs = failEndObserver {
            NotificationCenter.default.removeObserver(failObs)
        }
        failEndObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        currentURL = nil
        currentItemId = ""
        isPlaying = false
        currentTimeSeconds = 0.0
        durationSeconds = 0.0
        shuttleRate = 0.0
        isCapturingFrame = false
        isAutoMutedForExtremeSpeed = false
        loopInSeconds = nil
        loopOutSeconds = nil
        isABLoopEnabled = false
        bookmarks = []
        resumedFromSeconds = nil
        hasAppliedInitialResume = false
        preferredRotationQuarterTurns = 0
        isHDRContent = false
        hasAudioTrack = true
        hasAlphaChannel = false
        naturalPixelSize = .zero
        playbackFailed = false
        failureReason = nil
        unsupportedContainerExt = nil
    }
}

final class LightboxInteractiveAVPlayerView: AVPlayerView {
    var onTogglePlayPause: (() -> Void)?
    var onStepFrame: ((Int) -> Void)?
    var onShuttleBackward: (() -> Void)?
    var onShuttleStop: (() -> Void)?
    var onShuttleForward: (() -> Void)?
    var onSetLoopIn: (() -> Void)?
    var onSetLoopOut: (() -> Void)?
    var onAddBookmark: ((Bool) -> Void)?

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        let shiftHeld = event.modifierFlags.contains(.shift)
        if mods.isEmpty, let chars = event.charactersIgnoringModifiers?.lowercased() {
            switch chars {
            case " ":
                onTogglePlayPause?()
                return
            case ",":
                onStepFrame?(shiftHeld ? -10 : -1)
                return
            case ".":
                onStepFrame?(shiftHeld ? 10 : 1)
                return
            case "j":
                onShuttleBackward?()
                return
            case "k":
                onShuttleStop?()
                return
            case "l":
                onShuttleForward?()
                return
            case "i", "[":
                onSetLoopIn?()
                return
            case "o", "]":
                onSetLoopOut?()
                return
            case "m":
                onAddBookmark?(shiftHeld)
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }
}

struct LightboxAVPlayerHostView: NSViewRepresentable {
    @ObservedObject var controller: LightboxVideoController
    var controlsStyle: AVPlayerViewControlsStyle = .none

    func makeNSView(context: Context) -> LightboxInteractiveAVPlayerView {
        let view = LightboxInteractiveAVPlayerView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        view.controlsStyle = controlsStyle
        view.showsFullScreenToggleButton = (controlsStyle != .none)
        view.player = controller.player
        bindCallbacks(to: view)
        return view
    }

    func updateNSView(_ nsView: LightboxInteractiveAVPlayerView, context: Context) {
        if nsView.controlsStyle != controlsStyle {
            nsView.controlsStyle = controlsStyle
            nsView.showsFullScreenToggleButton = (controlsStyle != .none)
        }
        if nsView.player !== controller.player {
            nsView.player = controller.player
        }
        bindCallbacks(to: nsView)
    }

    static func dismantleNSView(_ nsView: LightboxInteractiveAVPlayerView, coordinator: ()) {
        nsView.player = nil
    }

    private func bindCallbacks(to view: LightboxInteractiveAVPlayerView) {
        view.onTogglePlayPause = { [weak controller] in
            Task { @MainActor in controller?.togglePlayPause() }
        }
        view.onStepFrame = { [weak controller] delta in
            Task { @MainActor in controller?.stepFrame(delta) }
        }
        view.onShuttleBackward = { [weak controller] in
            Task { @MainActor in controller?.shuttleBackward() }
        }
        view.onShuttleStop = { [weak controller] in
            Task { @MainActor in controller?.shuttleStop() }
        }
        view.onShuttleForward = { [weak controller] in
            Task { @MainActor in controller?.shuttleForward() }
        }
        view.onSetLoopIn = { [weak controller] in
            Task { @MainActor in controller?.setLoopIn() }
        }
        view.onSetLoopOut = { [weak controller] in
            Task { @MainActor in controller?.setLoopOut() }
        }
        view.onAddBookmark = { [weak controller] isRange in
            Task { @MainActor in
                guard let controller, !controller.watchTrackingIsReadOnly else { return }
                if isRange {
                    controller.addRangeBookmark()
                } else {
                    controller.addBookmarkAtCurrentTime()
                }
            }
        }
    }
}

struct LightboxFaceToggleButton: View {
    @ObservedObject var faceEngine: FaceRecognitionEngine
    let itemId: String?
    @Binding var showFaceOverlays: Bool

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var isHovered: Bool = false

    private var useDarkStageInk: Bool {
        colorScheme == .dark
    }

    var body: some View {
        let faceCount = itemId.map { faceEngine.itemFaces(itemId: $0).filter { !$0.ignored }.count } ?? 0
        Button {
            showFaceOverlays.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "person.crop.rectangle")
                    .font(.subheadline.weight(.medium))
                    .symbolVariant(showFaceOverlays ? .fill : .none)
                if faceCount > 0 {
                    Text("\(faceCount)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .foregroundStyle(foregroundColor(faceCount: faceCount))
            .padding(.horizontal, faceCount > 0 ? 8 : 0)
            .frame(minWidth: 28, minHeight: 28, maxHeight: 28)
            .background(Capsule().fill(backgroundColor))
            .contentShape(Capsule())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .fixedSize(horizontal: true, vertical: false)
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered)
        .help(TroveL10n.t("lightbox.face.toggle_help", fallback: "显示或隐藏人脸标注 (F)"))
        .accessibilityLabel(
            faceCount > 0
                ? TroveL10n.f("lightbox.face.toggle_a11y_count_fmt", fallback: "人脸标注（%d 人）", faceCount)
                : TroveL10n.t("lightbox.face.toggle_a11y", fallback: "显示或隐藏人脸标注")
        )
    }

    private func foregroundColor(faceCount: Int) -> Color {
        if showFaceOverlays { return Color.accentColor }
        if useDarkStageInk { return isHovered ? Color.primary : Color.primary.opacity(0.82) }
        if faceCount > 0 || isHovered { return Color.primary }
        return Color.secondary
    }

    private var backgroundColor: Color {
        if showFaceOverlays { return Color.accentColor.opacity(isHovered ? 0.22 : 0.14) }
        if isHovered { return useDarkStageInk ? TroveGlassTokens.darkStageHoverFill : TroveGlassTokens.rowHoverFill }
        return .clear
    }
}

struct LightboxFaceOverlayLayer: View {
    let appState: AppState
    @ObservedObject var faceEngine: FaceRecognitionEngine
    let itemId: String
    let rotationDegrees: Double
    var highlightedPersonId: String? = nil
    @Binding var editingFaceOverlay: FaceOverlayInfo?
    @Binding var faceNameDraft: String

    var body: some View {
        let faces = faceEngine.itemFaces(itemId: itemId).filter { !$0.ignored }
        GeometryReader { imgGeo in
            ZStack(alignment: .topLeading) {
                ForEach(faces) { face in
                    let rx = face.normRect.minX * imgGeo.size.width
                    let ry = face.normRect.minY * imgGeo.size.height
                    let rw = max(20, face.normRect.width * imgGeo.size.width)
                    let rh = max(20, face.normRect.height * imgGeo.size.height)
                    let isHighlighted = (highlightedPersonId != nil && face.personId == highlightedPersonId)
                    let flipLabelAbove = (ry + rh + 32) > imgGeo.size.height

                    LightboxFaceTagItem(
                        face: face,
                        width: rw,
                        height: rh,
                        rotationDegrees: rotationDegrees,
                        isEditing: editingFaceOverlay?.id == face.id,
                        isHighlighted: isHighlighted,
                        flipLabelAbove: flipLabelAbove,
                        onBeginEdit: {
                            faceNameDraft = face.isNamed ? face.personLabel : ""
                            editingFaceOverlay = face
                        },
                        popoverBinding: Binding(
                            get: { editingFaceOverlay?.id == face.id },
                            set: { if !$0 { editingFaceOverlay = nil } }
                        ),
                        popoverContent: {
                            LightboxFaceEditPopover(
                                appState: appState,
                                faceEngine: faceEngine,
                                face: face,
                                faceNameDraft: $faceNameDraft,
                                onDismiss: {
                                    editingFaceOverlay = nil
                                }
                            )
                        }
                    )
                    .position(x: rx + rw * 0.5, y: ry + rh * 0.5)
                    .zIndex(editingFaceOverlay?.id == face.id ? 20 : (isHighlighted ? 10 : 0))
                }
            }
            .frame(width: imgGeo.size.width, height: imgGeo.size.height)
        }
    }
}

// MARK: - Lightbox Face Edit Popover

private enum LightboxFaceEditScope: String, CaseIterable, Identifiable {
    case singleFaceOnly
    case renameWholePerson

    var id: String { rawValue }
}

private struct LightboxFaceCollisionState: Equatable {
    let existingPid: String
    let existingName: String
    let existingFaceCount: Int
}

private struct LightboxFaceEditPopover: View {
    let appState: AppState
    @ObservedObject var faceEngine: FaceRecognitionEngine
    let face: FaceOverlayInfo
    @Binding var faceNameDraft: String
    let onDismiss: () -> Void

    @ViewState private var editScope: LightboxFaceEditScope = .renameWholePerson
    @ViewState private var collision: LightboxFaceCollisionState? = nil

    private var currentPerson: FacePersonRecord? {
        appState.visiblePeopleCatalog.byID[face.personId]
    }

    private var currentFaceCount: Int {
        currentPerson?.n ?? 1
    }

    private var isMultiFaceCluster: Bool {
        currentFaceCount > 1 && !face.personId.isEmpty
    }

    private var trimmedDraft: String {
        faceNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredSuggestions: [FacePersonRecord] {
        let q = trimmedDraft.lowercased()
        let candidates = appState.visiblePeopleCatalog.people.filter { $0.id != face.personId }
        if q.isEmpty {
            let named = candidates.filter(\.isNamed)
            return named.isEmpty ? candidates : named
        }
        return candidates.filter { p in
            p.displayLabel.lowercased().contains(q)
                || p.name.lowercased().contains(q)
                || p.id.lowercased().contains(q)
        }
    }

    private var subtitleText: String {
        if !isMultiFaceCluster {
            return TroveL10n.t("lightbox.face.subtitle_single", fallback: "输入姓名或选择已有人物")
        }
        switch editScope {
        case .renameWholePerson:
            return TroveL10n.f(
                "lightbox.face.subtitle_rename_all_fmt",
                fallback: "将重命名此人物的全部 %d 张人脸",
                currentFaceCount
            )
        case .singleFaceOnly:
            return TroveL10n.t(
                "lightbox.face.subtitle_only_this",
                fallback: "仅指派当前照片中的此人脸，不影响其他照片"
            )
        }
    }

    private var primaryActionLabel: String {
        if isMultiFaceCluster {
            switch editScope {
            case .renameWholePerson:
                return TroveL10n.t("people.action.rename_short", fallback: "重命名")
            case .singleFaceOnly:
                return TroveL10n.t("lightbox.face.assign_action", fallback: "指派")
            }
        }
        return TroveL10n.t("common.save", fallback: "保存")
    }

    private var isSubmitDisabled: Bool {
        if trimmedDraft.isEmpty { return true }
        if isMultiFaceCluster && editScope == .renameWholePerson {
            let orig = currentPerson?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmedDraft == orig { return true }
        }
        return false
    }

    var body: some View {
        let suggestions = filteredSuggestions

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                PersonAvatarView(path: face.cropPath, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(face.isNamed ? face.personLabel : TroveL10n.t("lightbox.face.tag_title", fallback: "标注人物"))
                        .font(.headline)
                        .lineLimit(1)
                    Text(subtitleText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if currentPerson != nil {
                Button {
                    let targetLabel = currentPerson?.displayLabel ?? face.personLabel
                    onDismiss()
                    appState.closeLightbox()
                    appState.setScope(.person(targetLabel))
                } label: {
                    Label(
                        TroveL10n.t("lightbox.face.view_all_assets", fallback: "查看此人物全部素材"),
                        systemImage: "photo.on.rectangle.angled"
                    )
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.accentColor)
            }

            if isMultiFaceCluster {
                Picker(
                    TroveL10n.t("lightbox.face.scope_label", fallback: "应用范围"),
                    selection: $editScope
                ) {
                    Text(TroveL10n.t("lightbox.face.scope_single", fallback: "仅指派此人脸"))
                        .tag(LightboxFaceEditScope.singleFaceOnly)
                    Text(TroveL10n.f("lightbox.face.scope_all_fmt", fallback: "整个人物 (%d 张)", currentFaceCount))
                        .tag(LightboxFaceEditScope.renameWholePerson)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
            }

            TextField(
                TroveL10n.t("lightbox.face.input_placeholder", fallback: "输入姓名或筛选已有…"),
                text: $faceNameDraft
            )
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
            .onSubmit {
                commitSubmission()
            }

            if let col = collision {
                collisionInlineCard(col)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if !suggestions.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(suggestions.prefix(12)) { cand in
                            FaceSuggestionRow(
                                person: cand,
                                coverPath: appState.peopleCover(cand.id),
                                onSelect: {
                                    handleSuggestionSelection(cand)
                                }
                            )
                        }
                    }
                }
                .frame(maxHeight: 160)
            }

            Divider()

            HStack(spacing: 8) {
                Button(
                    TroveL10n.t("people.faces.ignore_false_positive", fallback: "忽略误检"),
                    role: .destructive
                ) {
                    faceEngine.ignoreFaces(faceRows: [face.row], appState: appState)
                    onDismiss()
                }
                .buttonStyle(.borderless)
                .controlSize(.small)

                Spacer()

                Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                    onDismiss()
                }
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)

                Button(primaryActionLabel) {
                    commitSubmission()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.defaultAction)
                .disabled(isSubmitDisabled)
            }
        }
        .padding(14)
        .frame(width: 300)
        .troveMotion(.easeOut(duration: 0.16), value: collision != nil)
        .onAppear {
            // Naming an unnamed multi-face cluster defaults to renaming the whole person;
            // editing an already-named multi-face person defaults to assigning only this face.
            editScope = face.isNamed ? .singleFaceOnly : .renameWholePerson
            collision = nil
        }
        .troveOnChange(of: faceNameDraft) { _, _ in
            if collision != nil {
                collision = nil
            }
        }
        .troveOnChange(of: editScope) { _, _ in
            if collision != nil {
                collision = nil
            }
        }
    }

    @ViewBuilder
    private func collisionInlineCard(_ col: LightboxFaceCollisionState) -> some View {
        let existingRecord = appState.visiblePeopleCatalog.byID[col.existingPid]
        let coverPath = appState.peopleCover(col.existingPid)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                PersonAvatarView(
                    path: coverPath,
                    size: 26,
                    reloadToken: existingRecord?.cover ?? 0
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(TroveL10n.f("people.rename.collision_title_fmt", fallback: "已存在同名人物「%@」", col.existingName))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(PeopleText.faces(col.existingFaceCount))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
            }

            Text(
                TroveL10n.f(
                    "lightbox.face.collision_merge_desc_fmt",
                    fallback: "可将全部 %d 张人脸合并到「%@」，或仅移入当前这一张人脸。",
                    currentFaceCount,
                    col.existingName
                )
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .trailing, spacing: 6) {
                Button(TroveL10n.f("people.rename.merge_into_fmt", fallback: "合并到「%@」", col.existingName)) {
                    faceEngine.mergePeople(sourcePids: [face.personId], targetPid: col.existingPid, appState: appState)
                    onDismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button(TroveL10n.f("lightbox.face.assign_only_into_fmt", fallback: "仅将此人脸移入「%@」", col.existingName)) {
                    faceEngine.assignFace(faceRow: face.row, toNameOrExistingPid: col.existingPid, appState: appState)
                    onDismiss()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(10)
        .background(
            Color.orange.opacity(0.10),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.75)
        )
    }

    private func handleSuggestionSelection(_ cand: FacePersonRecord) {
        if isMultiFaceCluster && editScope == .renameWholePerson {
            collision = LightboxFaceCollisionState(
                existingPid: cand.id,
                existingName: cand.displayLabel,
                existingFaceCount: cand.n
            )
            return
        }
        faceEngine.assignFace(
            faceRow: face.row,
            toNameOrExistingPid: cand.id,
            appState: appState
        )
        onDismiss()
    }

    private func commitSubmission() {
        let clean = trimmedDraft
        guard !clean.isEmpty else { return }

        if isMultiFaceCluster && editScope == .renameWholePerson {
            let outcome = faceEngine.renamePerson(
                pid: face.personId,
                newName: clean,
                appState: appState,
                allowMergeOnCollision: false,
                showCollisionToast: false
            )
            switch outcome {
            case .nameCollision(let existingPid, let existingName, _):
                guard let existingFaceCount = appState.visiblePeopleCatalog.byID[existingPid]?.n else {
                    appState.showLockedVaultBlockedToast()
                    return
                }
                collision = LightboxFaceCollisionState(
                    existingPid: existingPid,
                    existingName: existingName,
                    existingFaceCount: existingFaceCount
                )
            case .renamed, .mergedInto, .cleared, .unchanged:
                onDismiss()
            }
            return
        }

        faceEngine.assignFace(faceRow: face.row, toNameOrExistingPid: clean, appState: appState)
        onDismiss()
    }
}

// MARK: - Interactive Face Frame & Translucent Glass Pill

private struct LightboxFaceTagItem<PopoverContent: View>: View {
    let face: FaceOverlayInfo
    let width: CGFloat
    let height: CGFloat
    let rotationDegrees: Double
    let isEditing: Bool
    var isHighlighted: Bool = false
    var flipLabelAbove: Bool = false
    let onBeginEdit: () -> Void
    let popoverBinding: Binding<Bool>
    @ViewBuilder let popoverContent: () -> PopoverContent

    @ViewState private var isHovered: Bool = false

    var body: some View {
        let active = isHovered || isEditing || isHighlighted
        let editA11y = TroveL10n.f("lightbox.face.edit_a11y_fmt", fallback: "编辑人脸标注：%@", face.personLabel)

        ZStack(alignment: flipLabelAbove ? .top : .bottom) {
            Button(action: onBeginEdit) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isHighlighted
                            ? Color.accentColor
                            : Color.primary.opacity(active ? 0.94 : (face.isNamed ? 0.78 : 0.58)),
                        lineWidth: isHighlighted ? 2.5 : (active ? 1.75 : 1.25)
                    )
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isHighlighted ? Color.accentColor.opacity(0.12) : TroveGlassTokens.darkStageTint.opacity(active ? 0.32 : 0.14))
                    )
                    .shadow(
                        color: isHighlighted ? Color.accentColor.opacity(0.65) : TroveGlassTokens.panelShadow,
                        radius: isHighlighted ? 7 : 3,
                        y: 1
                    )
                    .frame(width: width, height: height)
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .environment(\.colorScheme, .dark)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(editA11y)

            Button(action: onBeginEdit) {
                Label {
                    Text(face.personLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(face.isNamed ? Color.primary : Color.primary.opacity(0.88))
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "pencil")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.primary.opacity(active ? 0.88 : 0.58))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.primary.opacity(active ? 0.34 : 0.20), lineWidth: 0.6)
                )
                .shadow(color: TroveGlassTokens.panelShadow, radius: 6, y: 2)
                .scaleEffect(isHovered ? 1.03 : 1.0)
                .environment(\.colorScheme, .dark)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(editA11y)
            .rotationEffect(.degrees(-rotationDegrees))
            .offset(y: flipLabelAbove ? -26 : 26)
            .popover(isPresented: popoverBinding, arrowEdge: flipLabelAbove ? .top : .bottom) {
                popoverContent()
            }
        }
        .troveMotion(.easeOut(duration: 0.14), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Visual Person Suggestion Row

private struct FaceSuggestionRow: View {
    let person: FacePersonRecord
    let coverPath: String?
    let onSelect: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                PersonAvatarView(
                    path: coverPath,
                    size: 20,
                    reloadToken: person.cover
                )

                Text(person.displayLabel)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Text("\(person.n)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                isHovered ? TroveGlassTokens.rowHoverFill : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
