import AppKit
import AVFoundation
import Combine
import CoreText
import Foundation
import Metal
import QuartzCore
import SceneKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 3. Equal-Loudness (LUFS Auto-Compensated) Audio A/B Instant Switcher

@MainActor
final class EqualLoudnessAudioABController: ObservableObject {
    enum Deck: String, CaseIterable, Identifiable {
        case a = "A"
        case b = "B"
        var id: String { rawValue }
    }

    @Published var activeDeck: Deck = .a {
        didSet { applyMixerGains() }
    }
    @Published var equalLoudnessEnabled: Bool = true {
        didSet { applyMixerGains() }
    }
    @Published var isPlaying: Bool = false
    @Published var isLooping: Bool = true
    @Published var currentTime: Double = 0.0
    @Published var durationA: Double = 0.0
    @Published var durationB: Double = 0.0
    @Published var lufsA: Double? = nil
    @Published var lufsB: Double? = nil
    @Published var detectedBpmA: Float? = nil
    @Published var detectedBpmB: Float? = nil
    @Published var detectedKeyA: String? = nil
    @Published var detectedKeyB: String? = nil
    @Published var stereoCorrelationA: Double? = nil
    @Published var stereoCorrelationB: Double? = nil
    @Published var peaksA: [UInt8] = []
    @Published var peaksB: [UInt8] = []
    @Published var loadError: String? = nil

    private let engine = AVAudioEngine()
    private let playerA = AVAudioPlayerNode()
    private let playerB = AVAudioPlayerNode()
    private let mixerA = AVAudioMixerNode()
    private let mixerB = AVAudioMixerNode()
    private var graphBuilt = false

    private var fileA: AVAudioFile? = nil
    private var fileB: AVAudioFile? = nil
    private var playStartOffset: Double = 0.0
    private var playStartWallTime: CFAbsoluteTime = 0.0
    private var clockTimer: Timer? = nil
    private var loadTask: Task<Void, Never>? = nil

    var sharedDuration: Double { max(durationA, durationB) }

    /// Compensation in dB applied to Deck A & B when `equalLoudnessEnabled == true`.
    /// Attenuates the louder deck to match `min(lufsA, lufsB)` so zero digital clipping ever occurs.
    var gainCompensationDB: (a: Double, b: Double) {
        guard equalLoudnessEnabled, let la = lufsA, let lb = lufsB, la.isFinite, lb.isFinite else {
            return (0.0, 0.0)
        }
        let target = min(la, lb)
        let dbA = max(-24.0, min(12.0, target - la))
        let dbB = max(-24.0, min(12.0, target - lb))
        return (dbA, dbB)
    }

    private func ensureGraphBuilt() {
        guard !graphBuilt else { return }
        engine.attach(playerA)
        engine.attach(playerB)
        engine.attach(mixerA)
        engine.attach(mixerB)
        engine.connect(mixerA, to: engine.mainMixerNode, format: nil)
        engine.connect(mixerB, to: engine.mainMixerNode, format: nil)
        graphBuilt = true
    }

    func loadPair(
        urlA: URL, assetIdA: String, initialLufsA: Double?,
        urlB: URL, assetIdB: String, initialLufsB: Double?
    ) {
        teardownPlaybackOnly()
        loadTask?.cancel()
        loadError = nil
        lufsA = initialLufsA
        lufsB = initialLufsB
        detectedBpmA = nil
        detectedBpmB = nil
        detectedKeyA = nil
        detectedKeyB = nil
        stereoCorrelationA = nil
        stereoCorrelationB = nil
        peaksA = []
        peaksB = []

        struct OpenedAudioPair: @unchecked Sendable {
            let fileA: AVAudioFile?
            let fileB: AVAudioFile?
            let error: String?
        }

        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            async let sumA = AudioWaveformStore.shared.analyze(assetId: assetIdA, filePath: urlA.path, barCount: 144)
            async let sumB = AudioWaveformStore.shared.analyze(assetId: assetIdB, filePath: urlB.path, barCount: 144)
            let files = await Task.detached(priority: .userInitiated) {
                let fa = try? AVAudioFile(forReading: urlA)
                let fb = try? AVAudioFile(forReading: urlB)
                var err: String? = nil
                if fa == nil { err = TroveL10n.t("compare.audio.err_a", fallback: "无法打开音频 A 进行同步对比") }
                else if fb == nil { err = TroveL10n.t("compare.audio.err_b", fallback: "无法打开音频 B 进行同步对比") }
                return OpenedAudioPair(fileA: fa, fileB: fb, error: err)
            }.value
            let (sA, sB) = await (sumA, sumB)
            guard !Task.isCancelled else { return }

            self.fileA = files.fileA
            self.fileB = files.fileB
            self.loadError = files.error

            if let fa = files.fileA {
                self.durationA = Double(fa.length) / max(1.0, fa.processingFormat.sampleRate)
            } else {
                self.durationA = sA?.durationSec ?? 0
            }
            if let fb = files.fileB {
                self.durationB = Double(fb.length) / max(1.0, fb.processingFormat.sampleRate)
            } else {
                self.durationB = sB?.durationSec ?? 0
            }
            if let sA {
                self.peaksA = sA.peaks
                if self.lufsA == nil && sA.approxLUFS.isFinite { self.lufsA = sA.approxLUFS }
                self.detectedBpmA = sA.mir?.estimatedBPM
                self.detectedKeyA = sA.mir?.camelotLabel
                self.stereoCorrelationA = sA.stereoCorrelation ?? sA.mir?.stereoCorrelation
            }
            if let sB {
                self.peaksB = sB.peaks
                if self.lufsB == nil && sB.approxLUFS.isFinite { self.lufsB = sB.approxLUFS }
                self.detectedBpmB = sB.mir?.estimatedBPM
                self.detectedKeyB = sB.mir?.camelotLabel
                self.stereoCorrelationB = sB.stereoCorrelation ?? sB.mir?.stereoCorrelation
            }
            self.currentTime = 0
            self.playStartOffset = 0
            self.applyMixerGains()
        }
    }

    func toggleDeck() {
        activeDeck = (activeDeck == .a) ? .b : .a
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play(from: currentTime)
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0.0, min(max(0.0, sharedDuration - 0.02), seconds))
        currentTime = clamped
        playStartOffset = clamped
        if isPlaying {
            play(from: clamped)
        }
    }

    func play(from seconds: Double) {
        guard let fa = fileA, let fb = fileB else { return }
        ensureGraphBuilt()
        AmbientAudioEngine.shared.pause()

        playerA.stop()
        playerB.stop()

        engine.disconnectNodeOutput(playerA)
        engine.disconnectNodeOutput(playerB)
        engine.connect(playerA, to: mixerA, format: fa.processingFormat)
        engine.connect(playerB, to: mixerB, format: fb.processingFormat)

        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                loadError = error.localizedDescription
                return
            }
        }

        let startSec = max(0.0, min(max(0.0, sharedDuration - 0.02), seconds))
        scheduleSegment(player: playerA, file: fa, startSec: startSec)
        scheduleSegment(player: playerB, file: fb, startSec: startSec)

        applyMixerGains()
        // Synchronize both player nodes to the exact same future hardware host time for 0-drift A/B cut
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let leadNs: UInt64 = 50_000_000 // 50ms lead (exact across arm64 24 MHz and x86_64 1 GHz timebases)
        let leadTicks = (leadNs * UInt64(tb.denom)) / max(1, UInt64(tb.numer))
        let startTime = AVAudioTime(hostTime: mach_absolute_time() + leadTicks)
        playerA.play(at: startTime)
        playerB.play(at: startTime)

        playStartOffset = startSec
        playStartWallTime = CFAbsoluteTimeGetCurrent()
        currentTime = startSec
        isPlaying = true
        startClock()
    }

    private func scheduleSegment(player: AVAudioPlayerNode, file: AVAudioFile, startSec: Double) {
        let sr = max(1.0, file.processingFormat.sampleRate)
        let startFrame = AVAudioFramePosition(startSec * sr)
        guard startFrame < file.length else { return }
        let remaining = AVAudioFrameCount(max(0, file.length - startFrame))
        guard remaining > 0 else { return }
        player.scheduleSegment(file, startingFrame: startFrame, frameCount: remaining, at: nil, completionHandler: nil)
    }

    func pause() {
        playerA.pause()
        playerB.pause()
        isPlaying = false
        stopClock()
    }

    private func applyMixerGains() {
        let comp = gainCompensationDB
        let linA = Float(pow(10.0, comp.a / 20.0))
        let linB = Float(pow(10.0, comp.b / 20.0))
        mixerA.outputVolume = (activeDeck == .a) ? linA : 0.0
        mixerB.outputVolume = (activeDeck == .b) ? linB : 0.0
    }

    private func startClock() {
        stopClock()
        clockTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                let elapsed = CFAbsoluteTimeGetCurrent() - self.playStartWallTime
                let t = self.playStartOffset + elapsed
                let dur = self.sharedDuration
                if dur > 0.05 && t >= dur {
                    if self.isLooping {
                        self.play(from: 0.0)
                    } else {
                        self.currentTime = dur
                        self.pause()
                    }
                } else {
                    self.currentTime = t
                }
            }
        }
    }

    private func stopClock() {
        clockTimer?.invalidate()
        clockTimer = nil
    }

    private func teardownPlaybackOnly() {
        stopClock()
        playerA.stop()
        playerB.stop()
        if engine.isRunning { engine.stop() }
        isPlaying = false
    }

    func teardown() {
        loadTask?.cancel()
        loadTask = nil
        teardownPlaybackOnly()
        fileA = nil
        fileB = nil
    }
}

extension Notification.Name {
    static let troveAudioABTogglePlay = Notification.Name("trove.audioAB.togglePlay")
    static let troveAudioABToggleDeck = Notification.Name("trove.audioAB.toggleDeck")
}

struct AudioABCompareStageView: View {
    struct AudioTrackSpec: Equatable {
        let itemIdx: UInt32
        let itemId: String
        let title: String
        let url: URL
        let bpm: Float?
        let key: String?
        let lufs: Double?
        let ucs: String?
    }

    let trackA: AudioTrackSpec
    let trackB: AudioTrackSpec
    let libHandle: TroveLibraryHandle?
    var vaultFilter: StageVaultFilter = .none
    let onSwapTracks: () -> Void
    let onReplaceTrackB: (HarmonicTrackMatch) -> Void

    @StateObject private var ab = EqualLoudnessAudioABController()
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 12) {
            // Instant A/B Switcher & Equal-Loudness Header
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    deckCutButton(.a, title: "A", subtitle: trackA.title, accent: Color.accentColor)
                    deckCutButton(.b, title: "B", subtitle: trackB.title, accent: Color.orange)
                }
                .padding(3)
                .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())

                Divider().frame(height: 18).overlay(TroveGlassTokens.stageDivider)

                Toggle(isOn: $ab.equalLoudnessEnabled) {
                    Label(
                        TroveL10n.t("compare.audio.lufs_match", fallback: "等响度自动补偿 (LUFS)"),
                        systemImage: "dial.high.fill"
                    )
                    .font(.caption.weight(.semibold))
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                let comp = ab.gainCompensationDB
                if ab.equalLoudnessEnabled && (abs(comp.a) > 0.05 || abs(comp.b) > 0.05) {
                    Text(String(format: "A %+.1f dB · B %+.1f dB", comp.a, comp.b))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.mint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.mint.opacity(0.14), in: Capsule())
                }

                Spacer(minLength: 6)

                Button {
                    ab.togglePlayPause()
                } label: {
                    Label(
                        ab.isPlaying
                            ? TroveL10n.t("video.transport.pause", fallback: "暂停")
                            : TroveL10n.t("video.transport.play", fallback: "同步播放"),
                        systemImage: ab.isPlaying ? "pause.fill" : "play.fill"
                    )
                    .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    ab.isLooping.toggle()
                } label: {
                    Image(systemName: "repeat")
                        .foregroundStyle(ab.isLooping ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(TroveL10n.t("compare.audio.loop_help", fallback: "循环播放"))
                .accessibilityLabel(TroveL10n.t("compare.audio.loop_help", fallback: "循环播放"))

                Button {
                    onSwapTracks()
                } label: {
                    Image(systemName: "arrow.left.arrow.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(TroveL10n.t("compare.audio.swap_help", fallback: "交换 A / B 音轨"))
                .accessibilityLabel(TroveL10n.t("compare.audio.swap_help", fallback: "交换 A / B 音轨"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)

            if let err = ab.loadError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
            }

            // Dual Synchronized Deck Waveform Cards
            VStack(spacing: 10) {
                deckWaveformCard(
                    deck: .a,
                    spec: trackA,
                    peaks: ab.peaksA,
                    lufs: ab.lufsA,
                    detectedBpm: ab.detectedBpmA,
                    detectedKey: ab.detectedKeyA,
                    stereoCorrelation: ab.stereoCorrelationA,
                    gainDB: ab.gainCompensationDB.a,
                    duration: ab.durationA,
                    accent: Color.accentColor
                )
                deckWaveformCard(
                    deck: .b,
                    spec: trackB,
                    peaks: ab.peaksB,
                    lufs: ab.lufsB,
                    detectedBpm: ab.detectedBpmB,
                    detectedKey: ab.detectedKeyB,
                    stereoCorrelation: ab.stereoCorrelationB,
                    gainDB: ab.gainCompensationDB.b,
                    duration: ab.durationB,
                    accent: Color.orange
                )
            }
            .frame(maxHeight: .infinity)

            // Harmonic Compatibility Recommendation Strip (click to audition into Deck B!)
            HarmonicCompatibilityStripView(
                libHandle: libHandle,
                currentItemId: trackA.itemId,
                currentBPM: trackA.bpm ?? ab.detectedBpmA,
                currentKey: (trackA.key?.isEmpty == false ? trackA.key : nil) ?? ab.detectedKeyA,
                currentUCS: trackA.ucs,
                vaultFilter: vaultFilter,
                actionLabel: TroveL10n.t("compare.audio.load_to_b", fallback: "载入 B 轨"),
                onSelectTrack: { match in
                    onReplaceTrackB(match)
                }
            )
        }
        .onAppear {
            reloadABDecks()
        }
        .troveOnChange(of: trackA) { _, _ in reloadABDecks() }
        .troveOnChange(of: trackB) { _, _ in reloadABDecks() }
        .onDisappear {
            ab.teardown()
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveAudioABTogglePlay)) { _ in
            ab.togglePlayPause()
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveAudioABToggleDeck)) { _ in
            ab.toggleDeck()
        }
        .troveOnKeyPress(.space) {
            ab.togglePlayPause()
            return .handled
        }
        .troveOnKeyPress(.tab) {
            ab.toggleDeck()
            return .handled
        }
    }

    private func reloadABDecks() {
        ab.loadPair(
            urlA: trackA.url, assetIdA: trackA.itemId, initialLufsA: trackA.lufs,
            urlB: trackB.url, assetIdB: trackB.itemId, initialLufsB: trackB.lufs
        )
    }

    private func deckCutButton(_ deck: EqualLoudnessAudioABController.Deck, title: String, subtitle: String, accent: Color) -> some View {
        let active = (ab.activeDeck == deck)
        return Button {
            ab.activeDeck = deck
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.caption.weight(.bold))
                Text(subtitle)
                    .font(.caption2)
                    .lineLimit(1)
                    .frame(maxWidth: 110, alignment: .leading)
            }
            .foregroundStyle(active ? Color.white : Color.primary.opacity(0.75))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(active ? accent : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func deckWaveformCard(
        deck: EqualLoudnessAudioABController.Deck,
        spec: AudioTrackSpec,
        peaks: [UInt8],
        lufs: Double?,
        detectedBpm: Float?,
        detectedKey: String?,
        stereoCorrelation: Double?,
        gainDB: Double,
        duration: Double,
        accent: Color
    ) -> some View {
        let active = (ab.activeDeck == deck)
        let frac = ab.sharedDuration > 0.05 ? max(0.0, min(1.0, ab.currentTime / ab.sharedDuration)) : 0.0
        let resolvedBpm = spec.bpm ?? detectedBpm
        let resolvedKey = (spec.key?.isEmpty == false ? spec.key : nil) ?? detectedKey
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    ab.activeDeck = deck
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(active ? accent : Color.secondary.opacity(0.35))
                            .frame(width: 8, height: 8)
                        Text(deck == .a ? "DECK A" : "DECK B")
                            .font(.caption2.monospaced().weight(.bold))
                            .foregroundStyle(active ? accent : Color.secondary)
                    }
                }
                .buttonStyle(.plain)

                Text(spec.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)

                Spacer()

                if let bpm = resolvedBpm, bpm > 0 {
                    Text(String(format: "%.0f BPM", bpm))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.cyan.opacity(0.14), in: Capsule())
                }
                if let key = resolvedKey, !key.isEmpty {
                    let camLabel = CamelotCode.parse(key)?.label ?? key
                    Text(camLabel)
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.purple)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.purple.opacity(0.15), in: Capsule())
                }
                if let corr = stereoCorrelation, corr.isFinite {
                    Text(String(format: "ρ %+.2f", corr))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(corr < 0 ? .red : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((corr < 0 ? Color.red : Color.secondary).opacity(0.14), in: Capsule())
                }
                if let lufs, lufs.isFinite {
                    Text(String(format: "%.1f LUFS", lufs))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                }
                if ab.equalLoudnessEnabled && abs(gainDB) > 0.05 {
                    Text(String(format: "%+.1f dB", gainDB))
                        .font(.caption2.monospacedDigit().weight(.bold))
                        .foregroundStyle(.mint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.mint.opacity(0.16), in: Capsule())
                }
                if let ucs = spec.ucs, !ucs.isEmpty {
                    Text(ucs)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Text(TroveFormat.duration(duration))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            GeometryReader { geo in
                Canvas { ctx, size in
                    let bars = peaks.isEmpty ? Array(repeating: UInt8(36), count: 96) : peaks
                    let count = max(1, bars.count)
                    let step = size.width / CGFloat(count)
                    let barW = max(1.5, step * 0.68)
                    let midY = size.height * 0.5
                    let playX = size.width * CGFloat(frac)

                    for i in 0..<count {
                        let norm = max(0.06, CGFloat(bars[i]) / 255.0)
                        let h = norm * (size.height - 8)
                        let x = CGFloat(i) * step
                        let rect = CGRect(x: x, y: midY - h * 0.5, width: barW, height: h)
                        let played = (x + barW * 0.5) <= playX
                        let fill: Color = played
                            ? (active ? accent : accent.opacity(0.45))
                            : (active ? Color.primary.opacity(0.30) : Color.primary.opacity(0.14))
                        ctx.fill(Path(roundedRect: rect, cornerRadius: barW * 0.4), with: .color(fill))
                    }

                    // Playhead line
                    let headRect = CGRect(x: max(0, min(size.width - 2, playX - 1)), y: 0, width: 2, height: size.height)
                    ctx.fill(Path(headRect), with: .color(active ? Color.white : Color.white.opacity(0.45)))
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            let f = max(0.0, min(1.0, Double(val.location.x / max(1, geo.size.width))))
                            ab.seek(to: f * ab.sharedDuration)
                        }
                )
            }
            .frame(minHeight: 74, maxHeight: 112)
            .padding(6)
            .background(Color.black.opacity(colorScheme == .dark ? 0.30 : 0.05), in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(12)
        .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(active ? accent.opacity(0.85) : Color.clear, lineWidth: 1.5)
        )
    }
}
