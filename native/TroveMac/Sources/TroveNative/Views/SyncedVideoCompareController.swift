import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Metal
import QuartzCore
import SwiftUI

// MARK: - Synchronized Multi-Video Compare Models

enum VideoCompareSyncMode: String, CaseIterable, Identifiable, Sendable {
    case absoluteTime
    case normalizedProgress

    var id: String { rawValue }

    var label: String {
        switch self {
        case .absoluteTime:
            return TroveL10n.t("compare.video.sync_abs", fallback: "绝对时间")
        case .normalizedProgress:
            return TroveL10n.t("compare.video.sync_pct", fallback: "同步进度 %")
        }
    }
}

struct VideoComparePaneSpec: Equatable, Sendable {
    let itemIdx: UInt32
    let path: String
    let isVideo: Bool
}

struct VideoPaneTechSpecs: Equatable, Sendable {
    var width: Int = 0
    var height: Int = 0
    var durationSeconds: Double = 0
    var fps: Double = 0
    var codec: String = ""
    var bitrateKbps: Int = 0
    var isHDR: Bool = false
    var colorLabel: String = ""
    var hasAudio: Bool = false
    var audioChannels: Int = 0
    var audioSampleRate: Int = 0
    var preferredRotationDeg: Int = 0
}

// MARK: - High-Frequency Playback Clock State (Isolated from CompareOverlayView)

@MainActor
final class SyncedVideoClockState: ObservableObject {
    @Published var masterTimeSeconds: Double = 0.0
    @Published var masterProgress: Double = 0.0
}

// MARK: - Synchronized Multi-Video Compare Controller (Max 4 Streams, SF_DATALESS-Safe)

@MainActor
final class SyncedVideoCompareController: ObservableObject {
    static let maxSimultaneousStreams: Int = 4
    static let speedPresets: [Float] = [0.25, 0.5, 1.0, 2.0]

    /// High-frequency 30Hz playback clock isolated in its own ObservableObject so
    /// 30Hz clock ticks only rebuild the timeline scrubber leaf, not CompareOverlayView.
    let clock = SyncedVideoClockState()

    @Published private(set) var isActive: Bool = false
    @Published private(set) var videoItemIndices: Set<UInt32> = []
    @Published var isPlaying: Bool = false
    @Published var masterDurationSeconds: Double = 0.0
    @Published var playbackSpeed: Float = 1.0
    @Published var isLooping: Bool = true
    @Published var syncMode: VideoCompareSyncMode = .absoluteTime
    /// Guaranteed at most ONE audible pane across all 4 streams (nil = all muted).
    @Published var soloAudioItemIdx: UInt32? = nil

    var masterTimeSeconds: Double {
        get { clock.masterTimeSeconds }
        set { clock.masterTimeSeconds = newValue }
    }

    var masterProgress: Double {
        get { clock.masterProgress }
        set { clock.masterProgress = newValue }
    }

    @Published private(set) var paneOffsets: [UInt32: Double] = [:]
    @Published private(set) var paneSpecs: [UInt32: VideoPaneTechSpecs] = [:]
    @Published private(set) var paneErrors: [UInt32: String] = [:]
    @Published private(set) var paneDataless: Set<UInt32> = []
    /// Increments on seek / frame-step / offset nudge so paused Metal composite views immediately redraw.
    @Published private(set) var framePulse: UInt64 = 0

    private final class StreamEntry {
        let itemIdx: UInt32
        let path: String
        let player: AVPlayer
        let videoOutput: AVPlayerItemVideoOutput
        var durationSeconds: Double = 0.0
        var nominalFPS: Double = 30.0
        var preferredRotationDeg: Int = 0
        var endObserver: NSObjectProtocol? = nil
        var statusObs: NSKeyValueObservation? = nil
        var probeTask: Task<Void, Never>? = nil

        init(itemIdx: UInt32, path: String, player: AVPlayer, videoOutput: AVPlayerItemVideoOutput) {
            self.itemIdx = itemIdx
            self.path = path
            self.player = player
            self.videoOutput = videoOutput
        }

        func dispose() {
            probeTask?.cancel()
            probeTask = nil
            statusObs?.invalidate()
            statusObs = nil
            if let obs = endObserver {
                NotificationCenter.default.removeObserver(obs)
                endObserver = nil
            }
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
    }

    private var streams: [UInt32: StreamEntry] = [:]
    private var orderedVideoIndices: [UInt32] = []
    private var clockTimer: Timer? = nil
    private var isScrubbing: Bool = false
    private var userExplicitlyMutedAll: Bool = false

    deinit {
        clockTimer?.invalidate()
    }

    // MARK: - Stream Lifecycle

    /// Configures synchronized playback for the visible panes (capped strictly at 4 simultaneous video streams).
    /// Reuses existing streams whose `(itemIdx, path)` did not change so cycling Candidate B never stutters Pane A.
    func configure(panes: [VideoComparePaneSpec]) {
        let videoPanes = Array(panes.filter(\.isVideo).prefix(Self.maxSimultaneousStreams))
        let wantedSet = Set(videoPanes.map(\.itemIdx))

        // Dispose streams no longer in view or whose path changed
        for (idx, entry) in streams {
            let matching = videoPanes.first(where: { $0.itemIdx == idx })
            if matching == nil || matching?.path != entry.path {
                entry.dispose()
                streams.removeValue(forKey: idx)
                paneErrors.removeValue(forKey: idx)
            }
        }

        orderedVideoIndices = videoPanes.map(\.itemIdx)
        videoItemIndices = wantedSet
        paneDataless = paneDataless.intersection(wantedSet)

        guard !videoPanes.isEmpty else {
            stopClockTimer()
            isPlaying = false
            isActive = false
            masterTimeSeconds = 0
            masterDurationSeconds = 0
            masterProgress = 0
            soloAudioItemIdx = nil
            userExplicitlyMutedAll = false
            return
        }

        isActive = true

        for pane in videoPanes {
            guard streams[pane.itemIdx] == nil else { continue }
            guard !pane.path.isEmpty else {
                paneErrors[pane.itemIdx] = TroveL10n.t("compare.video.missing_file", fallback: "视频文件路径不可用")
                continue
            }
            // iCloud Gate 4: strictly skip SF_DATALESS files without triggering a download storm
            if ICloudPlatformService.isDataless(path: pane.path) {
                paneDataless.insert(pane.itemIdx)
                continue
            }

            let url = URL(fileURLWithPath: pane.path)
            let asset = AVURLAsset(url: url)
            let item = AVPlayerItem(asset: asset)
            item.audioTimePitchAlgorithm = .spectral

            let outputAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            let videoOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: outputAttrs)
            item.add(videoOutput)

            let player = AVPlayer(playerItem: item)
            player.actionAtItemEnd = .pause
            player.isMuted = true

            let entry = StreamEntry(itemIdx: pane.itemIdx, path: pane.path, player: player, videoOutput: videoOutput)
            let capturedIdx = pane.itemIdx

            entry.statusObs = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if observedItem.status == .failed {
                        let msg = observedItem.error?.localizedDescription
                            ?? TroveL10n.t("compare.video.decode_failed", fallback: "系统 AVFoundation 无法解码该视频容器")
                        self.paneErrors[capturedIdx] = msg
                    } else if observedItem.status == .readyToPlay {
                        self.paneErrors.removeValue(forKey: capturedIdx)
                        self.syncSingleStreamToMaster(capturedIdx, exact: true)
                        self.bumpFramePulse()
                    }
                }
            }

            entry.endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleStreamReachedEnd(capturedIdx)
                }
            }

            entry.probeTask = Task.detached(priority: .userInitiated) { [weak self] in
                let probed = await Self.probeAVAssetSpecs(asset: asset, path: pane.path)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, let st = self.streams[capturedIdx] else { return }
                    st.durationSeconds = probed.durationSeconds
                    st.nominalFPS = probed.fps > 0 ? probed.fps : 30.0
                    st.preferredRotationDeg = probed.preferredRotationDeg
                    self.paneSpecs[capturedIdx] = probed
                    self.recomputeMasterDuration()
                    self.bumpFramePulse()
                }
            }

            streams[pane.itemIdx] = entry
        }

        // Preserve explicit user all-muted state across reconfigure; otherwise default solo audio to first video pane.
        if userExplicitlyMutedAll {
            soloAudioItemIdx = nil
        } else if let solo = soloAudioItemIdx, !wantedSet.contains(solo) {
            soloAudioItemIdx = orderedVideoIndices.first
        } else if soloAudioItemIdx == nil {
            soloAudioItemIdx = orderedVideoIndices.first
        }
        applySoloAudioRouting()
        recomputeMasterDuration()
        bumpFramePulse()
    }

    func teardown() {
        stopClockTimer()
        for (_, entry) in streams {
            entry.dispose()
        }
        streams.removeAll()
        orderedVideoIndices.removeAll()
        videoItemIndices.removeAll()
        paneErrors.removeAll()
        paneDataless.removeAll()
        isPlaying = false
        isActive = false
        masterTimeSeconds = 0
        masterDurationSeconds = 0
        masterProgress = 0
        soloAudioItemIdx = nil
        userExplicitlyMutedAll = false
    }

    // MARK: - Stream Accessors

    func player(for itemIdx: UInt32) -> AVPlayer? {
        streams[itemIdx]?.player
    }

    func videoOutput(for itemIdx: UInt32) -> AVPlayerItemVideoOutput? {
        streams[itemIdx]?.videoOutput
    }

    func rotationDegrees(for itemIdx: UInt32) -> Int {
        streams[itemIdx]?.preferredRotationDeg ?? paneSpecs[itemIdx]?.preferredRotationDeg ?? 0
    }

    func offsetSeconds(for itemIdx: UInt32) -> Double {
        paneOffsets[itemIdx] ?? 0.0
    }

    // MARK: - Master Transport Controls

    func togglePlayPause() {
        if isPlaying { pause() } else { play() }
    }

    func play() {
        guard isActive, !streams.isEmpty else { return }
        if masterDurationSeconds > 0 && masterTimeSeconds >= masterDurationSeconds - 0.03 {
            seekMaster(toSeconds: 0, exact: true)
        }
        isPlaying = true
        applySoloAudioRouting()
        for idx in orderedVideoIndices {
            guard let st = streams[idx] else { continue }
            let target = targetTimeForStream(st, masterTime: masterTimeSeconds, masterProg: masterProgress)
            let cm = CMTime(seconds: target, preferredTimescale: 600)
            let rate = effectiveRate(for: st)
            st.player.seek(to: cm, toleranceBefore: CMTime(seconds: 0.02, preferredTimescale: 600), toleranceAfter: CMTime(seconds: 0.02, preferredTimescale: 600)) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isPlaying, let liveStream = self.streams[idx] else { return }
                    liveStream.player.rate = rate
                }
            }
        }
        startClockTimer()
    }

    func pause() {
        isPlaying = false
        stopClockTimer()
        for (_, st) in streams {
            st.player.pause()
        }
        bumpFramePulse()
    }

    func setPlaybackSpeed(_ speed: Float) {
        playbackSpeed = speed
        if isPlaying {
            for (_, st) in streams {
                st.player.rate = effectiveRate(for: st)
            }
        }
    }

    func setSyncMode(_ mode: VideoCompareSyncMode) {
        guard syncMode != mode else { return }
        syncMode = mode
        if isPlaying {
            for (_, st) in streams {
                st.player.rate = effectiveRate(for: st)
            }
        } else {
            seekMaster(toSeconds: masterTimeSeconds, exact: true)
        }
    }

    func beginScrub() {
        isScrubbing = true
    }

    func endScrub(atSeconds sec: Double) {
        isScrubbing = false
        seekMaster(toSeconds: sec, exact: true)
    }

    func seekMaster(toSeconds sec: Double, exact: Bool = true) {
        let dur = max(0.0, masterDurationSeconds)
        let clamped = dur > 0 ? max(0.0, min(dur, sec)) : max(0.0, sec)
        masterTimeSeconds = clamped
        masterProgress = dur > 0 ? (clamped / dur) : 0.0

        let tol: CMTime = exact ? .zero : CMTime(seconds: 0.05, preferredTimescale: 600)
        for idx in orderedVideoIndices {
            guard let st = streams[idx] else { continue }
            let target = targetTimeForStream(st, masterTime: clamped, masterProg: masterProgress)
            let cm = CMTime(seconds: target, preferredTimescale: 600)
            st.player.seek(to: cm, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.bumpFramePulse()
                }
            }
        }
        bumpFramePulse()
    }

    /// Steps ALL video panes simultaneously by `delta` frames using exact `.zero` tolerance!
    func stepFrames(delta: Int) {
        guard isActive, !streams.isEmpty, delta != 0 else { return }
        if isPlaying { pause() }

        let refFPS: Double = {
            if let firstIdx = orderedVideoIndices.first, let st = streams[firstIdx], st.nominalFPS > 1 {
                return st.nominalFPS
            }
            return 30.0
        }()
        let masterStep = Double(delta) / refFPS
        let dur = max(0.0, masterDurationSeconds)
        let nextMaster = dur > 0
            ? max(0.0, min(dur, masterTimeSeconds + masterStep))
            : max(0.0, masterTimeSeconds + masterStep)
        masterTimeSeconds = nextMaster
        masterProgress = dur > 0 ? (nextMaster / dur) : 0.0

        for idx in orderedVideoIndices {
            guard let st = streams[idx] else { continue }
            let fps = st.nominalFPS > 1 ? st.nominalFPS : 30.0
            let curSec = st.player.currentTime().seconds
            let baseSec = curSec.isFinite ? curSec : targetTimeForStream(st, masterTime: nextMaster, masterProg: masterProgress)
            let stepSec = Double(delta) / fps
            let maxT = st.durationSeconds > 0 ? st.durationSeconds : max(0.0, baseSec + stepSec)
            let target = max(0.0, min(maxT, baseSec + stepSec))
            st.player.seek(
                to: CMTime(seconds: target, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.bumpFramePulse()
                }
            }
        }
        bumpFramePulse()
    }

    // MARK: - Per-Pane Offset Nudge & Single-Track Solo Audio

    func nudgeOffset(for itemIdx: UInt32, deltaSeconds: Double) {
        let next = (paneOffsets[itemIdx] ?? 0.0) + deltaSeconds
        paneOffsets[itemIdx] = (next * 1000.0).rounded() / 1000.0
        syncSingleStreamToMaster(itemIdx, exact: true)
    }

    func nudgeFrames(for itemIdx: UInt32, deltaFrames: Int) {
        let fps = streams[itemIdx]?.nominalFPS ?? paneSpecs[itemIdx]?.fps ?? 30.0
        let frameDur = 1.0 / max(1.0, fps)
        nudgeOffset(for: itemIdx, deltaSeconds: Double(deltaFrames) * frameDur)
    }

    /// Sets current pane's active timestamp as the aligned sync origin (`offset = currentPaneTime - masterTime`).
    func setSyncPointHere(for itemIdx: UInt32) {
        guard let st = streams[itemIdx] else { return }
        let cur = st.player.currentTime().seconds
        guard cur.isFinite else { return }
        let base: Double = {
            if syncMode == .normalizedProgress && st.durationSeconds > 0 {
                return masterProgress * st.durationSeconds
            }
            return masterTimeSeconds
        }()
        let nextOffset = cur - base
        paneOffsets[itemIdx] = (nextOffset * 1000.0).rounded() / 1000.0
        bumpFramePulse()
    }

    func resetOffset(for itemIdx: UInt32) {
        paneOffsets.removeValue(forKey: itemIdx)
        syncSingleStreamToMaster(itemIdx, exact: true)
    }

    /// Enforces strictly <= 1 audible pane across the compare stage.
    func toggleSoloAudio(for itemIdx: UInt32) {
        if soloAudioItemIdx == itemIdx {
            soloAudioItemIdx = nil
            userExplicitlyMutedAll = true
        } else {
            soloAudioItemIdx = itemIdx
            userExplicitlyMutedAll = false
        }
        applySoloAudioRouting()
    }

    private func applySoloAudioRouting() {
        for (idx, st) in streams {
            st.player.isMuted = (soloAudioItemIdx != idx)
        }
    }

    // MARK: - Internal Clock & Sync Math

    private func recomputeMasterDuration() {
        let maxDur = streams.values.map(\.durationSeconds).max() ?? 0.0
        masterDurationSeconds = maxDur
        if maxDur > 0 {
            masterProgress = max(0.0, min(1.0, masterTimeSeconds / maxDur))
        } else {
            masterProgress = 0.0
        }
    }

    private func effectiveRate(for st: StreamEntry) -> Float {
        guard syncMode == .normalizedProgress,
              masterDurationSeconds > 0.05,
              st.durationSeconds > 0.05
        else {
            return playbackSpeed
        }
        let ratio = Float(st.durationSeconds / masterDurationSeconds)
        return max(0.1, min(4.0, playbackSpeed * ratio))
    }

    private func targetTimeForStream(_ st: StreamEntry, masterTime: Double, masterProg: Double) -> Double {
        let offset = paneOffsets[st.itemIdx] ?? 0.0
        let raw: Double
        switch syncMode {
        case .absoluteTime:
            raw = masterTime + offset
        case .normalizedProgress:
            raw = (st.durationSeconds > 0 ? masterProg * st.durationSeconds : masterTime) + offset
        }
        if st.durationSeconds > 0 {
            return max(0.0, min(st.durationSeconds, raw))
        }
        return max(0.0, raw)
    }

    private func syncSingleStreamToMaster(_ itemIdx: UInt32, exact: Bool) {
        guard let st = streams[itemIdx] else { return }
        let target = targetTimeForStream(st, masterTime: masterTimeSeconds, masterProg: masterProgress)
        let tol: CMTime = exact ? .zero : CMTime(seconds: 0.04, preferredTimescale: 600)
        st.player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.bumpFramePulse()
            }
        }
    }

    private func startClockTimer() {
        stopClockTimer()
        clockTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickMasterClock()
            }
        }
    }

    private func stopClockTimer() {
        clockTimer?.invalidate()
        clockTimer = nil
    }

    private func tickMasterClock() {
        guard isPlaying, !isScrubbing else { return }
        // Drive master time from the longest ready stream (or first stream)
        let leader = streams.values.max(by: { $0.durationSeconds < $1.durationSeconds })
            ?? orderedVideoIndices.first.flatMap { streams[$0] }
        guard let leader else { return }

        let cur = leader.player.currentTime().seconds
        guard cur.isFinite else { return }
        let leaderOffset = paneOffsets[leader.itemIdx] ?? 0.0
        let effectiveMaster: Double
        if syncMode == .normalizedProgress && leader.durationSeconds > 0 && masterDurationSeconds > 0 {
            let p = max(0.0, min(1.0, (cur - leaderOffset) / leader.durationSeconds))
            effectiveMaster = p * masterDurationSeconds
        } else {
            effectiveMaster = max(0.0, cur - leaderOffset)
        }
        masterTimeSeconds = masterDurationSeconds > 0 ? min(masterDurationSeconds, effectiveMaster) : effectiveMaster
        masterProgress = masterDurationSeconds > 0 ? (masterTimeSeconds / masterDurationSeconds) : 0.0

        // Periodic gentle drift guard (> 0.12s drift nudges stray stream back into lockstep)
        for (_, st) in streams where st.itemIdx != leader.itemIdx {
            let expected = targetTimeForStream(st, masterTime: masterTimeSeconds, masterProg: masterProgress)
            let actual = st.player.currentTime().seconds
            if actual.isFinite && abs(actual - expected) > 0.12 && expected < max(0, st.durationSeconds - 0.05) {
                st.player.seek(
                    to: CMTime(seconds: expected, preferredTimescale: 600),
                    toleranceBefore: CMTime(seconds: 0.03, preferredTimescale: 600),
                    toleranceAfter: CMTime(seconds: 0.03, preferredTimescale: 600)
                )
            }
        }
    }

    private func handleStreamReachedEnd(_ finishedIdx: UInt32) {
        guard isPlaying else { return }
        // Wait until the longest stream (master) reaches end before looping/stopping
        let longestIdx = streams.values.max(by: { $0.durationSeconds < $1.durationSeconds })?.itemIdx ?? orderedVideoIndices.first
        guard finishedIdx == longestIdx else { return }
        if isLooping {
            seekMaster(toSeconds: 0.0, exact: true)
            play()
        } else {
            pause()
        }
    }

    private func bumpFramePulse() {
        framePulse &+= 1
    }

    // MARK: - Async AVURLAsset Technical Probe

    private nonisolated static func probeAVAssetSpecs(asset: AVURLAsset, path: String) async -> VideoPaneTechSpecs {
        var specs = VideoPaneTechSpecs()
        if let dur = try? await asset.load(.duration), dur.isNumeric && !dur.isIndefinite {
            specs.durationSeconds = max(0.0, dur.seconds)
        }
        if let videoTracks = try? await asset.loadTracks(withMediaType: .video), let vt = videoTracks.first {
            if let natSize = try? await vt.load(.naturalSize),
               let transform = try? await vt.load(.preferredTransform)
            {
                let angle = atan2(transform.b, transform.a) * 180.0 / .pi
                let snapped = (Int((angle / 90.0).rounded()) * 90 + 360) % 360
                specs.preferredRotationDeg = snapped
                if snapped == 90 || snapped == 270 {
                    specs.width = Int(abs(natSize.height).rounded())
                    specs.height = Int(abs(natSize.width).rounded())
                } else {
                    specs.width = Int(abs(natSize.width).rounded())
                    specs.height = Int(abs(natSize.height).rounded())
                }
            }
            if let fps = try? await vt.load(.nominalFrameRate), fps > 0 {
                specs.fps = Double(fps)
            }
            if let dataRate = try? await vt.load(.estimatedDataRate), dataRate > 0 {
                specs.bitrateKbps = Int((dataRate / 1000.0).rounded())
            }
            if let descs = try? await vt.load(.formatDescriptions), let desc = descs.first {
                let sub = CMFormatDescriptionGetMediaSubType(desc)
                specs.codec = humanCodecName(for: sub)
                if let exts = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
                    let tf = (exts[kCVImageBufferTransferFunctionKey as String] as? String) ?? ""
                    if tf.contains("2084") || tf.contains("HLG") || tf.contains("PQ") || tf.contains("Linear") {
                        specs.isHDR = true
                        specs.colorLabel = tf.contains("HLG") ? "HDR HLG" : "HDR PQ"
                    } else if let prim = exts[kCVImageBufferColorPrimariesKey as String] as? String {
                        if prim.contains("P3") { specs.colorLabel = "Display P3" }
                        else if prim.contains("2020") { specs.colorLabel = "Rec.2020" }
                        else { specs.colorLabel = "Rec.709" }
                    }
                }
            }
        }
        if specs.bitrateKbps == 0 && specs.durationSeconds > 0.1,
           let sz = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64,
           sz > 0
        {
            specs.bitrateKbps = Int((Double(sz) * 8.0 / (specs.durationSeconds * 1000.0)).rounded())
        }
        if let audioTracks = try? await asset.loadTracks(withMediaType: .audio), let at = audioTracks.first {
            specs.hasAudio = true
            if let descs = try? await at.load(.formatDescriptions), let desc = descs.first,
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee
            {
                specs.audioChannels = Int(asbd.mChannelsPerFrame)
                specs.audioSampleRate = Int(asbd.mSampleRate.rounded())
            }
        }
        return specs
    }

    private nonisolated static func humanCodecName(for fourCC: FourCharCode) -> String {
        let chars: [UInt8] = [
            UInt8((fourCC >> 24) & 0xFF),
            UInt8((fourCC >> 16) & 0xFF),
            UInt8((fourCC >> 8) & 0xFF),
            UInt8(fourCC & 0xFF),
        ]
        let raw = String(bytes: chars, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? ""
        switch raw.lowercased() {
        case "hvc1", "hev1": return "HEVC"
        case "avc1", "avc3": return "H.264"
        case "av01": return "AV1"
        case "vp09": return "VP9"
        case "apch": return "ProRes 422 HQ"
        case "apcn": return "ProRes 422"
        case "apcs": return "ProRes 422 LT"
        case "apco": return "ProRes Proxy"
        case "ap4h": return "ProRes 4444"
        case "ap4x": return "ProRes 4444 XQ"
        default: return raw.uppercased()
        }
    }
}

// MARK: - Native AVPlayerLayer Surface for 2-Up & 4-Up Panes

struct SyncedVideoPlayerSurfaceView: NSViewRepresentable {
    let player: AVPlayer?

    final class PlayerHostNSView: NSView {
        let playerLayer = AVPlayerLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = NSColor.clear.cgColor
            layer = playerLayer
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func makeBackingLayer() -> CALayer {
            playerLayer
        }
    }

    func makeNSView(context: Context) -> PlayerHostNSView {
        let v = PlayerHostNSView(frame: .zero)
        v.playerLayer.player = player
        return v
    }

    func updateNSView(_ nsView: PlayerHostNSView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }

    static func dismantleNSView(_ nsView: PlayerHostNSView, coordinator: ()) {
        nsView.playerLayer.player = nil
    }
}

// MARK: - Live Dual-Video (or Mixed Video + Photo) Metal Split-Wipe & Onion-Skin Surface

private struct DualVideoUniformsGPU {
    var splitPos: Float
    var onionOpacity: Float
    var mode: Int32 // 0 = splitWipe, 1 = onionSkin
    var zoomScale: Float
    var panOffsetNorm: SIMD2<Float>
    var aspectA: Float
    var aspectB: Float
    var viewportAspect: Float
    var rotA: Int32
    var rotB: Int32
    var hasA: Int32
    var hasB: Int32
    var _pad: Int32 = 0
}

@MainActor
private enum DualVideoMetalDeviceCache {
    struct Resources {
        let commandQueue: MTLCommandQueue?
        let library: MTLLibrary?
        let pipeline: MTLRenderPipelineState?
        let sampler: MTLSamplerState?
        let fallbackBlackTex: MTLTexture?
    }

    private static var cacheByDevice: [ObjectIdentifier: Resources] = [:]

    static func resources(for device: MTLDevice, shaderSource: String) -> Resources {
        let key = ObjectIdentifier(device)
        if let hit = cacheByDevice[key] {
            return hit
        }
        let queue = device.makeCommandQueue()
        let library: MTLLibrary?
        do {
            library = try device.makeLibrary(source: shaderSource, options: nil)
        } catch {
            let msg = "[SyncedVideoCompareController] Metal shader compile failed: \(error.localizedDescription)"
            fputs("\(msg)\n", stderr)
            TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
            library = nil
        }
        let pipeline = library.flatMap {
            TroveStageMetalHelpers.makeRenderPipeline(device: device, library: $0, fragmentName: "dual_vid_fs")
        }
        let sampler = TroveStageMetalHelpers.makeLinearClampSampler(device: device)
        let fallback = TroveStageMetalHelpers.makeSolid2x2Texture(device: device)
        let res = Resources(
            commandQueue: queue,
            library: library,
            pipeline: pipeline,
            sampler: sampler,
            fallbackBlackTex: fallback
        )
        cacheByDevice[key] = res
        return res
    }
}

final class DualVideoMetalNSView: NSView {
    private let device: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var sampler: MTLSamplerState?
    private var textureCache: CVMetalTextureCache?
    private var fallbackBlackTex: MTLTexture?
    private let reusableRenderPass: MTLRenderPassDescriptor = {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1.0)
        return pass
    }()

    private struct LiveTextureSlot {
        let cvTexture: CVMetalTexture
        let mtlTexture: MTLTexture
    }

    private var lastTexA: MTLTexture?
    private var lastTexB: MTLTexture?
    private var liveTextureRingA: [LiveTextureSlot] = []
    private var liveTextureRingB: [LiveTextureSlot] = []
    private var staticTexA: MTLTexture?
    private var staticTexB: MTLTexture?
    private var staticImageAId: ObjectIdentifier?
    private var staticImageBId: ObjectIdentifier?

    var outputA: AVPlayerItemVideoOutput? {
        didSet {
            if oldValue !== outputA {
                lastTexA = nil
                liveTextureRingA.removeAll(keepingCapacity: true)
            }
        }
    }
    var outputB: AVPlayerItemVideoOutput? {
        didSet {
            if oldValue !== outputB {
                lastTexB = nil
                liveTextureRingB.removeAll(keepingCapacity: true)
            }
        }
    }
    var rotDegA: Int = 0
    var rotDegB: Int = 0
    var splitPosition: Float = 0.5
    var onionOpacity: Float = 0.5
    var compareMode: Int32 = 0 // 0 = splitWipe, 1 = onionSkin
    var zoomScale: Float = 1.0
    var panOffset: CGSize = .zero
    var isPlaying: Bool = false {
        didSet {
            if oldValue != isPlaying {
                syncPlaybackLink()
            }
        }
    }

    var isPlaybackDriven: Bool { playbackLink != nil }

    private var playbackLink: TroveDisplayLink?

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct DualU {
        float splitPos;
        float onionOpacity;
        int   mode;
        float zoomScale;
        float2 panOffsetNorm;
        float aspectA;
        float aspectB;
        float viewportAspect;
        int   rotA;
        int   rotB;
        int   hasA;
        int   hasB;
        int   _pad;
    };

    \(TroveStageMetalHelpers.fullscreenQuadVertexMSL)

    static float2 rotateUV(float2 uv, int deg) {
        if (deg == 90)  return float2(uv.y, 1.0 - uv.x);
        if (deg == 180) return float2(1.0 - uv.x, 1.0 - uv.y);
        if (deg == 270) return float2(1.0 - uv.y, uv.x);
        return uv;
    }

    static float4 sampleFit(texture2d<float> tex, sampler s, float2 uv, float imgAspect, float vpAspect, int rotDeg, int hasTex) {
        if (hasTex == 0) return float4(0.05, 0.05, 0.06, 1.0);
        float2 c = uv - 0.5;
        if (vpAspect > imgAspect) {
            c.x *= (vpAspect / max(0.001, imgAspect));
        } else {
            c.y *= (imgAspect / max(0.001, vpAspect));
        }
        float2 mapped = c + 0.5;
        if (mapped.x < 0.0 || mapped.x > 1.0 || mapped.y < 0.0 || mapped.y > 1.0) {
            return float4(0.05, 0.05, 0.06, 1.0);
        }
        float2 ruv = rotateUV(mapped, rotDeg);
        return tex.sample(s, ruv);
    }

    fragment float4 dual_vid_fs(
        TroveStageQuadVSOut in [[stage_in]],
        constant DualU& u [[buffer(0)]],
        texture2d<float> texA [[texture(0)]],
        texture2d<float> texB [[texture(1)]],
        sampler samp [[sampler(0)]]
    ) {
        float2 zUV = (in.uv - 0.5 - u.panOffsetNorm) / max(0.25, u.zoomScale) + 0.5;
        float4 colA = sampleFit(texA, samp, zUV, u.aspectA, u.viewportAspect, u.rotA, u.hasA);
        float4 colB = sampleFit(texB, samp, zUV, u.aspectB, u.viewportAspect, u.rotB, u.hasB);

        if (u.mode == 0) {
            return (in.uv.x <= u.splitPos) ? colA : colB;
        } else {
            return mix(colA, colB, clamp(u.onionOpacity, 0.0, 1.0));
        }
    }
    """

    override init(frame frameRect: NSRect) {
        let dev = TroveMetalCapabilities.sharedDevice
        self.device = dev
        super.init(frame: frameRect)
        wantsLayer = true
        setupMetal()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        TroveStageMetalHelpers.makeCAMetalLayer(device: device, pixelFormat: .bgra8Unorm, colorSpaceName: CGColorSpace.displayP3)
    }

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    private func setupMetal() {
        guard let device else { return }
        metalLayer?.device = device
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)

        let cached = DualVideoMetalDeviceCache.resources(for: device, shaderSource: Self.shaderSource)
        commandQueue = cached.commandQueue
        pipeline = cached.pipeline
        sampler = cached.sampler
        fallbackBlackTex = cached.fallbackBlackTex
    }

    func updateStaticImages(imageA: NSImage?, imageB: NSImage?) {
        let idA = imageA.map(ObjectIdentifier.init)
        if idA != staticImageAId {
            staticImageAId = idA
            staticTexA = imageA.flatMap { uploadNSImage($0) }
        }
        let idB = imageB.map(ObjectIdentifier.init)
        if idB != staticImageBId {
            staticImageBId = idB
            staticTexB = imageB.flatMap { uploadNSImage($0) }
        }
    }

    private func uploadNSImage(_ img: NSImage) -> MTLTexture? {
        guard let device, let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = cg.width
        let h = cg.height
        guard w > 0, h > 0 else { return nil }
        let bpr = w * 4
        var data = [UInt8](repeating: 0, count: h * bpr)
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let ok: Bool = data.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr, space: p3, bitmapInfo: info)
            else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bpr)
            }
        }
        return tex
    }

    private func pullTexture(
        from output: AVPlayerItemVideoOutput?,
        existing: inout MTLTexture?,
        ring: inout [LiveTextureSlot]
    ) -> MTLTexture? {
        guard let output, let cache = textureCache else { return existing }
        let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        if itemTime.isValid,
           (existing == nil || output.hasNewPixelBuffer(forItemTime: itemTime)),
           let pb = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil)
        {
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            var cvTex: CVMetalTexture?
            if CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .bgra8Unorm, w, h, 0, &cvTex) == kCVReturnSuccess,
               let cvTex,
               let mtlTex = CVMetalTextureGetTexture(cvTex)
            {
                // Retain 3 frames in flight so GPU command buffers finish before IOSurface is recycled.
                ring.append(LiveTextureSlot(cvTexture: cvTex, mtlTexture: mtlTex))
                if ring.count > 3 {
                    ring.removeFirst(ring.count - 3)
                }
                existing = mtlTex
                return mtlTex
            }
        }
        return existing
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncPlaybackLink()
    }

    override func layout() {
        super.layout()
        renderFrame()
    }

    private func syncPlaybackLink() {
        guard isPlaying, window != nil else {
            stopPlaybackLink()
            if window != nil { renderFrame() }
            return
        }
        playbackLink = TroveDisplayLink(view: self, paused: false) { [weak self] in
            self?.renderFrame(onlyNewFrames: true)
        }
    }

    func stopPlaybackLink() {
        playbackLink?.invalidate()
        playbackLink = nil
    }

    func renderFrame(onlyNewFrames: Bool = false) {
        guard let ml = metalLayer,
              let pipeline,
              let commandQueue,
              let sampler,
              let fallback = fallbackBlackTex
        else { return }

        let previousA = lastTexA
        let previousB = lastTexB
        let liveA = (outputA != nil) ? pullTexture(from: outputA, existing: &lastTexA, ring: &liveTextureRingA) : nil
        let liveB = (outputB != nil) ? pullTexture(from: outputB, existing: &lastTexB, ring: &liveTextureRingB) : nil
        // A display tick with no new pixel buffer needs no drawable or Metal command buffer.
        if onlyNewFrames && previousA === lastTexA && previousB === lastTexB { return }

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        ml.contentsScale = scale
        let dw = max(1, Int((bounds.width * scale).rounded()))
        let dh = max(1, Int((bounds.height * scale).rounded()))
        if Int(ml.drawableSize.width) != dw || Int(ml.drawableSize.height) != dh {
            ml.drawableSize = CGSize(width: dw, height: dh)
        }

        let resolvedA = liveA ?? staticTexA
        let resolvedB = liveB ?? staticTexB

        guard let drawable = ml.nextDrawable(),
              let cmdBuf = commandQueue.makeCommandBuffer()
        else { return }

        let pass = reusableRenderPass
        pass.colorAttachments[0].texture = drawable.texture
        defer { pass.colorAttachments[0].texture = nil }

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pipeline)

        let rawAspectA: Float = {
            guard let t = resolvedA, t.height > 0 else { return 16.0 / 9.0 }
            let a = Float(t.width) / Float(t.height)
            return (rotDegA == 90 || rotDegA == 270) ? (1.0 / max(0.01, a)) : a
        }()
        let rawAspectB: Float = {
            guard let t = resolvedB, t.height > 0 else { return 16.0 / 9.0 }
            let a = Float(t.width) / Float(t.height)
            return (rotDegB == 90 || rotDegB == 270) ? (1.0 / max(0.01, a)) : a
        }()
        let vpAspect = Float(dw) / Float(max(1, dh))
        let panNorm = SIMD2<Float>(
            Float(panOffset.width / max(1, bounds.width)),
            Float(panOffset.height / max(1, bounds.height))
        )

        var u = DualVideoUniformsGPU(
            splitPos: splitPosition,
            onionOpacity: onionOpacity,
            mode: compareMode,
            zoomScale: zoomScale,
            panOffsetNorm: panNorm,
            aspectA: rawAspectA,
            aspectB: rawAspectB,
            viewportAspect: vpAspect,
            rotA: Int32(outputA != nil ? rotDegA : 0),
            rotB: Int32(outputB != nil ? rotDegB : 0),
            hasA: resolvedA != nil ? 1 : 0,
            hasB: resolvedB != nil ? 1 : 0
        )

        enc.setFragmentBytes(&u, length: MemoryLayout<DualVideoUniformsGPU>.stride, index: 0)
        enc.setFragmentTexture(resolvedA ?? fallback, index: 0)
        enc.setFragmentTexture(resolvedB ?? fallback, index: 1)
        enc.setFragmentSamplerState(sampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    deinit {
        liveTextureRingA.removeAll()
        liveTextureRingB.removeAll()
        lastTexA = nil
        lastTexB = nil
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }
}

struct DualVideoMetalCompareView: NSViewRepresentable {
    let outputA: AVPlayerItemVideoOutput?
    let outputB: AVPlayerItemVideoOutput?
    let fallbackImageA: NSImage?
    let fallbackImageB: NSImage?
    let rotDegA: Int
    let rotDegB: Int
    let isOnionSkin: Bool
    let splitPosition: CGFloat
    let onionOpacity: Double
    let zoomScale: CGFloat
    let panOffset: CGSize
    let isPlaying: Bool
    let framePulse: UInt64

    final class Coordinator {
        var hasAppliedInitialState: Bool = false
        var lastOutputA: ObjectIdentifier?
        var lastOutputB: ObjectIdentifier?
        var lastFallbackImageA: ObjectIdentifier?
        var lastFallbackImageB: ObjectIdentifier?
        var lastRotDegA: Int = Int.min
        var lastRotDegB: Int = Int.min
        var lastIsOnionSkin: Bool = false
        var lastSplitPosition: Float = .nan
        var lastOnionOpacity: Float = .nan
        var lastZoomScale: Float = .nan
        var lastPanOffset: CGSize = .zero
        var lastIsPlaying: Bool = false
        var lastFramePulse: UInt64 = UInt64.max
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> DualVideoMetalNSView {
        let v = DualVideoMetalNSView(frame: .zero)
        _ = applyDiffState(to: v, coordinator: context.coordinator)
        return v
    }

    func updateNSView(_ nsView: DualVideoMetalNSView, context: Context) {
        let diff = applyDiffState(to: nsView, coordinator: context.coordinator)
        guard diff.needsImmediateRender else { return }
        nsView.renderFrame()
    }

    static func dismantleNSView(_ nsView: DualVideoMetalNSView, coordinator: Coordinator) {
        nsView.stopPlaybackLink()
        nsView.outputA = nil
        nsView.outputB = nil
    }

    private struct StateDiffResult {
        let needsImmediateRender: Bool
    }

    private func applyDiffState(to v: DualVideoMetalNSView, coordinator c: Coordinator) -> StateDiffResult {
        let outAId = outputA.map(ObjectIdentifier.init)
        let outBId = outputB.map(ObjectIdentifier.init)
        let imgAId = fallbackImageA.map(ObjectIdentifier.init)
        let imgBId = fallbackImageB.map(ObjectIdentifier.init)
        let clampedSplit = Float(max(0.02, min(0.98, splitPosition)))
        let clampedOnion = Float(max(0.0, min(1.0, onionOpacity)))
        let clampedZoom = Float(max(0.5, min(12.0, zoomScale)))

        let isFirst = !c.hasAppliedInitialState
        let outputsOrImagesChanged = isFirst
            || c.lastOutputA != outAId
            || c.lastOutputB != outBId
            || c.lastFallbackImageA != imgAId
            || c.lastFallbackImageB != imgBId
        let uniformsChanged = isFirst
            || c.lastRotDegA != rotDegA
            || c.lastRotDegB != rotDegB
            || c.lastIsOnionSkin != isOnionSkin
            || c.lastSplitPosition != clampedSplit
            || c.lastOnionOpacity != clampedOnion
            || c.lastZoomScale != clampedZoom
            || c.lastPanOffset != panOffset
        let pulseChanged = isFirst || c.lastFramePulse != framePulse
        let playingChanged = isFirst || c.lastIsPlaying != isPlaying

        guard outputsOrImagesChanged || uniformsChanged || pulseChanged || playingChanged else {
            return StateDiffResult(needsImmediateRender: false)
        }

        if isFirst || c.lastOutputA != outAId { v.outputA = outputA }
        if isFirst || c.lastOutputB != outBId { v.outputB = outputB }
        if isFirst || c.lastRotDegA != rotDegA { v.rotDegA = rotDegA }
        if isFirst || c.lastRotDegB != rotDegB { v.rotDegB = rotDegB }
        if isFirst || c.lastIsOnionSkin != isOnionSkin { v.compareMode = isOnionSkin ? 1 : 0 }
        if isFirst || c.lastSplitPosition != clampedSplit { v.splitPosition = clampedSplit }
        if isFirst || c.lastOnionOpacity != clampedOnion { v.onionOpacity = clampedOnion }
        if isFirst || c.lastZoomScale != clampedZoom { v.zoomScale = clampedZoom }
        if isFirst || c.lastPanOffset != panOffset { v.panOffset = panOffset }
        if isFirst || c.lastFallbackImageA != imgAId || c.lastFallbackImageB != imgBId {
            v.updateStaticImages(imageA: fallbackImageA, imageB: fallbackImageB)
        }
        if playingChanged {
            v.isPlaying = isPlaying
        }

        c.hasAppliedInitialState = true
        c.lastOutputA = outAId
        c.lastOutputB = outBId
        c.lastFallbackImageA = imgAId
        c.lastFallbackImageB = imgBId
        c.lastRotDegA = rotDegA
        c.lastRotDegB = rotDegB
        c.lastIsOnionSkin = isOnionSkin
        c.lastSplitPosition = clampedSplit
        c.lastOnionOpacity = clampedOnion
        c.lastZoomScale = clampedZoom
        c.lastPanOffset = panOffset
        c.lastIsPlaying = isPlaying
        c.lastFramePulse = framePulse

        // While playback is display-linked, skip redundant draws
        // when only playback/framePulse touched updateNSView; draw immediately if paused or
        // if interactive visual uniforms / outputs / images changed.
        if v.isPlaying && v.isPlaybackDriven {
            return StateDiffResult(needsImmediateRender: uniformsChanged || outputsOrImagesChanged)
        }
        return StateDiffResult(needsImmediateRender: isFirst || outputsOrImagesChanged || uniformsChanged || pulseChanged)
    }
}
