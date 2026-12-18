import AppKit
import AVFoundation
import Combine
import Foundation
import SwiftUI

/// Phase 2 D3 Full Audio Inspection Stage:
/// - Album artwork, Artist/Album, Bitrate, BPM / Camelot Key / LUFS / UCS v8.2 metadata header
/// - 144-bar high-precision interactive waveform (click-to-seek + drag-to-select `I..O` + WAV slice drag-out)
/// - Volume / Mute controls + non-blocking playback error diagnostics
/// - Multi-track Stem Solo / Mute / Gain mixer with real-time RMS metering via `AmbientAudioEngine.shared`
/// - Persisted on-device Speech Transcription & SoundAnalysis tagging with selectable language
///   and explicit TCC / offline-model diagnostics (strictly honoring `ai_indexing_allowed`)
/// - Full Light / Dark appearance support (honoring `@Environment(\.colorScheme)`)
struct AudioStudioStageView: View {
    let context: AssetStageContext
    let primaryURL: URL
    let fileSize: Int64
    let isWritable: Bool
    let aiPrivacy: Int
    let folderAllowed: Bool
    let onToast: (String, ToastSeverity) -> Void
    var onTranscriptUpdated: (([TranscriptSegment], [String]) -> Void)? = nil
    var libHandle: TroveLibraryHandle? = nil
    var vaultFilter: StageVaultFilter = .none
    var durationHint: Double = 0
    var onOpenABCompare: ((UInt32, UInt32) -> Void)? = nil

    private let audioEngine = AmbientAudioEngine.shared
    @ObservedObject private var transcriptionManager = MediaTranscriptionManager.shared
    @Environment(\.colorScheme) private var colorScheme

    private struct StageCoarseState: Equatable {
        var currentAssetId: String?
        var isPlaying: Bool
        var duration: Double
        var playbackRate: Float
        var loopEnabled: Bool
        var stems: [AudioStemTrack]
        var inPoint: Double?
        var outPoint: Double?
        var volume: Float
        var isMuted: Bool
        var lastError: String?

        @MainActor
        static func snapshot(from engine: AmbientAudioEngine) -> StageCoarseState {
            StageCoarseState(
                currentAssetId: engine.currentAssetId,
                isPlaying: engine.isPlaying,
                duration: engine.duration,
                playbackRate: engine.playbackRate,
                loopEnabled: engine.loopEnabled,
                stems: engine.stems,
                inPoint: engine.inPoint,
                outPoint: engine.outPoint,
                volume: engine.volume,
                isMuted: engine.isMuted,
                lastError: engine.lastError
            )
        }
    }

    private enum StageCoarsePatch {
        case assetId(String?)
        case isPlaying(Bool)
        case duration(Double)
        case playbackRate(Float)
        case loopEnabled(Bool)
        case stems([AudioStemTrack])
        case inPoint(Double?)
        case outPoint(Double?)
        case volume(Float)
        case isMuted(Bool)
        case lastError(String?)
    }

    @MainActor
    private static let coarsePatchPublisher: AnyPublisher<StageCoarsePatch, Never> = {
        let e = AmbientAudioEngine.shared
        return Publishers.MergeMany([
            e.$currentAssetId.dropFirst().removeDuplicates().map(StageCoarsePatch.assetId).eraseToAnyPublisher(),
            e.$isPlaying.dropFirst().removeDuplicates().map(StageCoarsePatch.isPlaying).eraseToAnyPublisher(),
            e.$duration.dropFirst().removeDuplicates().map(StageCoarsePatch.duration).eraseToAnyPublisher(),
            e.$playbackRate.dropFirst().removeDuplicates().map(StageCoarsePatch.playbackRate).eraseToAnyPublisher(),
            e.$loopEnabled.dropFirst().removeDuplicates().map(StageCoarsePatch.loopEnabled).eraseToAnyPublisher(),
            e.$stems.dropFirst().removeDuplicates().map(StageCoarsePatch.stems).eraseToAnyPublisher(),
            e.$inPoint.dropFirst().removeDuplicates().map(StageCoarsePatch.inPoint).eraseToAnyPublisher(),
            e.$outPoint.dropFirst().removeDuplicates().map(StageCoarsePatch.outPoint).eraseToAnyPublisher(),
            e.$volume.dropFirst().removeDuplicates().map(StageCoarsePatch.volume).eraseToAnyPublisher(),
            e.$isMuted.dropFirst().removeDuplicates().map(StageCoarsePatch.isMuted).eraseToAnyPublisher(),
            e.$lastError.dropFirst().removeDuplicates().map(StageCoarsePatch.lastError).eraseToAnyPublisher(),
        ]).eraseToAnyPublisher()
    }()

    @ViewState private var coarse: StageCoarseState = StageCoarseState.snapshot(from: AmbientAudioEngine.shared)
    @ViewState private var cachedInitialStems: [AudioStemTrack] = []
    @ViewState private var peaks144: [UInt8] = []
    @ViewState private var localWindow: ClipTimeline?
    @ViewState private var localPeaks: [UInt8] = []
    @ViewState private var loadingWindow = false
    @ViewState private var isLoadingPeaks: Bool = true
    @ViewState private var audioDurationFallback: Double = 0
    @ViewState private var sampleRateLabel: String? = nil
    @ViewState private var channelLabel: String? = nil
    @ViewState private var measuredLufsFallback: Double? = nil
    @ViewState private var measuredStereoCorrelation: Double? = nil
    @ViewState private var detectedMIR: AudioMIRSummary? = nil
    @ViewState private var embeddedMeta: AudioEmbeddedMetadata = .empty
    @ViewState private var artworkNSImage: NSImage? = nil

    @ViewState private var selectedLocaleId: String = ""
    @ViewState private var hasRunTranscription: Bool = false
    @ViewState private var transcriptionStatusMessage: String? = nil
    @ViewState private var transcriptSegments: [TranscriptSegment] = []
    @ViewState private var soundTags: [String] = []
    @ViewState private var loadTask: Task<Void, Never>? = nil

    private var isTranscribing: Bool {
        transcriptionManager.isTranscribing(assetKey: assetKey)
    }

    private static let speedPresets: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    private var isDark: Bool { colorScheme == .dark }

    private var stageSurfaceFill: Color {
        isDark ? Color(white: 0.11).opacity(0.95) : Color(nsColor: .windowBackgroundColor).opacity(0.96)
    }

    private var stageBorderColor: Color {
        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.11)
    }

    private var sectionFill: Color {
        isDark ? Color.white.opacity(0.055) : Color.black.opacity(0.038)
    }

    private var rowFill: Color {
        isDark ? Color.white.opacity(0.065) : Color.black.opacity(0.045)
    }

    private var controlPillFill: Color {
        isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.075)
    }

    private var waveformBackdropFill: Color {
        isDark ? Color.black.opacity(0.32) : Color.black.opacity(0.05)
    }

    private var assetKey: String {
        context.itemId.isEmpty ? primaryURL.path : context.itemId
    }

    private var isActiveInEngine: Bool {
        coarse.currentAssetId == assetKey
    }

    private var effectiveDuration: Double {
        let engDur = isActiveInEngine ? coarse.duration : 0
        return max(engDur, max(audioDurationFallback, durationHint))
    }

    private var effectiveInOut: (Double, Double)? {
        guard isActiveInEngine, effectiveDuration > 0.05 else { return nil }
        guard coarse.inPoint != nil || coarse.outPoint != nil else { return nil }
        let start = max(0, min(effectiveDuration, coarse.inPoint ?? 0))
        let end = max(0, min(effectiveDuration, coarse.outPoint ?? effectiveDuration))
        guard end > start + 0.02 else { return nil }
        return (start, end)
    }

    private var resolvedStems: [AudioStemTrack] {
        if isActiveInEngine && !coarse.stems.isEmpty {
            return coarse.stems
        }
        return cachedInitialStems
    }

    private var isAIAllowed: Bool {
        AudioIntelligence.isIndexingPermitted(aiPrivacy: aiPrivacy, folderAllowed: folderAllowed)
    }

    private var volumeSymbolName: String {
        if coarse.isMuted || coarse.volume <= 0.005 {
            return "speaker.slash.fill"
        } else if coarse.volume < 0.35 {
            return "speaker.wave.1.fill"
        } else if coarse.volume < 0.72 {
            return "speaker.wave.2.fill"
        } else {
            return "speaker.wave.3.fill"
        }
    }

    private var stageCardContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerSection

            if isActiveInEngine, let err = coarse.lastError, !err.isEmpty {
                errorBanner(err)
            }

            waveformAndTransportSection

            if libHandle != nil {
                let resolvedBPM: Float? = context.domainMeta?.audioBpm.map(Float.init) ?? detectedMIR?.estimatedBPM
                let resolvedKey: String? = {
                    if let k = context.domainMeta?.audioKey, !k.isEmpty { return k }
                    return detectedMIR?.camelotLabel
                }()
                HarmonicCompatibilityStripView(
                    libHandle: libHandle,
                    currentItemId: context.itemId,
                    currentBPM: resolvedBPM,
                    currentKey: resolvedKey,
                    currentUCS: context.domainMeta?.audioUcsCat,
                    vaultFilter: vaultFilter,
                    actionLabel: onOpenABCompare != nil
                        ? TroveL10n.t("audio.harmonic.open_ab", fallback: "A/B 等响度比稿")
                        : TroveL10n.t("audio.harmonic.audition", fallback: "试听"),
                    onSelectTrack: { match in
                        if let onOpenABCompare {
                            onOpenABCompare(context.itemIdx, match.itemIdx)
                        } else {
                            AmbientAudioEngine.shared.play(
                                assetId: match.id,
                                title: match.title,
                                path: match.path
                            )
                        }
                    }
                )
            }

            if !resolvedStems.isEmpty {
                stemMixerSection
            }

            onDeviceIntelligenceSection
        }
        .padding(22)
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            stageCardContent
                .fixedSize(horizontal: false, vertical: true)
            ScrollView(.vertical, showsIndicators: true) {
                stageCardContent
            }
        }
        .frame(maxWidth: 880, maxHeight: 680)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(stageSurfaceFill)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(stageBorderColor, lineWidth: 1)
                )
        )
        .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.16), radius: 26, y: 10)
        .onAppear {
            let snap = StageCoarseState.snapshot(from: audioEngine)
            if snap != coarse { coarse = snap }
        }
        .task(id: "\(assetKey)|\(primaryURL.path)") {
            localWindow = nil
            localPeaks = []
            await runAudioStageLoad()
        }
        .troveOnChange(of: effectiveDuration) { _, _ in localWindow = nil }
        .task(id: localWindow) {
            localPeaks = []
            guard let window = localWindow, window.zoomed else {
                loadingWindow = false
                return
            }
            loadingWindow = true
            let url = primaryURL
            let result = await window.peaks(url: url)
            guard !Task.isCancelled, window == localWindow else { return }
            localPeaks = result
            loadingWindow = false
        }
        .onReceive(Self.coarsePatchPublisher) { patch in
            applyCoarsePatch(patch)
        }
        .troveOnChange(of: transcriptionManager.lastOutcomesByKey[assetKey]) { _, outcome in
            guard let outcome else { return }
            self.transcriptSegments = outcome.segments
            self.soundTags = outcome.soundTags
            self.transcriptionStatusMessage = outcome.status.userMessage
            self.hasRunTranscription = true
            if !outcome.segments.isEmpty || !outcome.soundTags.isEmpty {
                self.onTranscriptUpdated?(outcome.segments, outcome.soundTags)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveLightboxEscapePressed)) { note in
            guard let box = note.object as? LightboxEscapeConsumeBox, !box.consumed else { return }
            if coarse.lastError != nil {
                audioEngine.clearError()
                box.consumed = true
            } else if isActiveInEngine && (coarse.inPoint != nil || coarse.outPoint != nil) {
                audioEngine.inPoint = nil
                audioEngine.outPoint = nil
                box.consumed = true
            }
        }
        .onDisappear {
            loadTask?.cancel()
            // Intentionally keep AmbientAudioEngine playing AND MediaTranscriptionManager running
            // so both listening and on-device transcription continue seamlessly after leaving Lightbox.
        }
    }

    private func applyCoarsePatch(_ patch: StageCoarsePatch) {
        var next = coarse
        switch patch {
        case .assetId(let v): next.currentAssetId = v
        case .isPlaying(let v): next.isPlaying = v
        case .duration(let v): next.duration = v
        case .playbackRate(let v): next.playbackRate = v
        case .loopEnabled(let v): next.loopEnabled = v
        case .stems(let v): next.stems = v
        case .inPoint(let v): next.inPoint = v
        case .outPoint(let v): next.outPoint = v
        case .volume(let v): next.volume = v
        case .isMuted(let v): next.isMuted = v
        case .lastError(let v): next.lastError = v
        }
        if next != coarse {
            coarse = next
        }
    }

    // MARK: - Error Banner

    @ViewBuilder
    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                audioEngine.clearError()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("audio.error.dismiss_help", fallback: "关闭错误提示"))
            .accessibilityLabel(TroveL10n.t("audio.error.dismiss_help", fallback: "关闭错误提示"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(isDark ? 0.18 : 0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.42), lineWidth: 0.8)
        )
    }

    // MARK: - 1. Album Artwork + BPM / Camelot Key / LUFS / UCS Header

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 14) {
            Group {
                if let art = artworkNSImage {
                    Image(nsImage: art)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(stageBorderColor, lineWidth: 0.9)
                        )
                        .shadow(color: .black.opacity(isDark ? 0.35 : 0.15), radius: 6, y: 2)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color.pink.opacity(0.46), Color.accentColor.opacity(0.32)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 64, height: 64)
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(stageBorderColor, lineWidth: 0.9)
                            )
                        Image(systemName: (isActiveInEngine && coarse.isPlaying) ? "waveform" : "music.note")
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(context.name.isEmpty ? primaryURL.deletingPathExtension().lastPathComponent : context.name)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                let artistAlbum = [embeddedMeta.artist, embeddedMeta.album]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                    .joined(separator: " · ")
                if !artistAlbum.isEmpty {
                    Text(artistAlbum)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                // Technical & Acoustic Pro Badges (neutral metadata; semantic red reserved for phase inversion)
                FlowLayout(spacing: 6, lineSpacing: 5) {
                    metaPill(primaryURL.pathExtension.uppercased(), tint: .primary)
                    if let bpm = context.domainMeta?.audioBpm ?? detectedMIR?.estimatedBPM.map(Double.init), bpm > 0 {
                        let isMIR = (context.domainMeta?.audioBpm == nil)
                        metaPill(String(format: isMIR ? "~%.0f BPM" : "%.0f BPM", bpm.rounded()), tint: .secondary)
                    }
                    if let key = (context.domainMeta?.audioKey?.isEmpty == false ? context.domainMeta?.audioKey : nil) ?? detectedMIR?.camelotLabel {
                        let isMIR = (context.domainMeta?.audioKey?.isEmpty != false)
                        metaPill(isMIR ? "MIR \(key)" : "Key \(key)", tint: .secondary)
                    }
                    if let lufs = context.domainMeta?.audioLufs ?? measuredLufsFallback {
                        metaPill(String(format: "%.1f LUFS", lufs), tint: .secondary)
                    }
                    if let rho = measuredStereoCorrelation {
                        metaPill(String(format: "ρ %+.2f", rho), tint: rho < 0 ? .red : .secondary)
                    }
                    if let ucs = context.domainMeta?.audioUcsCat, !ucs.isEmpty {
                        metaPill("UCS \(ucs)", tint: .secondary)
                    }
                    if context.compoundKind == .audioStems || resolvedStems.count >= 2 {
                        metaPill(
                            TroveL10n.f("audio.stage.stems_pill", fallback: "STEM·%d", max(resolvedStems.count, context.members.count)),
                            tint: .secondary
                        )
                    }
                    if let sr = sampleRateLabel {
                        metaPill(sr, tint: .secondary)
                    }
                    if let ch = channelLabel {
                        metaPill(ch, tint: .secondary)
                    }
                    if let kbps = embeddedMeta.bitrateKbps, kbps > 0 {
                        metaPill("\(kbps) kbps", tint: .secondary)
                    }
                    if fileSize > 0 {
                        metaPill(TroveFormat.bytes(fileSize), tint: .secondary)
                    }
                }
            }

            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func metaPill(_ text: String, tint: Color) -> some View {
        let fg: Color = (tint == .primary || tint == .secondary) ? tint : tint
        let bgOpacity: Double = (tint == .primary || tint == .secondary) ? (isDark ? 0.12 : 0.08) : (isDark ? 0.18 : 0.13)
        let strokeOpacity: Double = (tint == .primary || tint == .secondary) ? (isDark ? 0.18 : 0.14) : 0.30
        Text(text)
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(fg)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(bgOpacity), in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(strokeOpacity), lineWidth: 0.6))
    }

    // MARK: - 2. 144-Bar Interactive Waveform + I..O Drag Export + Transport & Volume

    private var waveformAndTransportSection: some View {
        let dur = effectiveDuration
        let timeline = localWindow ?? ClipTimeline(duration: dur)
        let rangeFracs: (Double, Double)? = {
            guard let (s, e) = effectiveInOut else { return nil }
            let iF = timeline.fraction(at: s)
            let oF = timeline.fraction(at: e)
            return oF > iF ? (iF, oF) : nil
        }()
        let hasInMark = isActiveInEngine && coarse.inPoint != nil
        let hasOutMark = isActiveInEngine && coarse.outPoint != nil

        return VStack(spacing: 10) {
            AudioStudioWaveformAndTimecodeLeafView(
                isActiveInEngine: isActiveInEngine,
                isDark: isDark,
                isLoadingPeaks: timeline.zoomed ? loadingWindow : isLoadingPeaks,
                peaks144: timeline.zoomed ? localPeaks : peaks144,
                timeline: timeline,
                rangeFracs: rangeFracs,
                waveformBackdropFill: waveformBackdropFill,
                stageBorderColor: stageBorderColor,
                onEnsureActive: { autoPlay in ensureActiveInEngine(autoPlay: autoPlay) },
                onSetInOut: { inSec, outSec in
                    audioEngine.inPoint = inSec
                    audioEngine.outPoint = outSec
                },
                onSeek: { sec in audioEngine.seek(to: sec) },
                onCommitRange: {
                    if let inp = audioEngine.inPoint {
                        ensureActiveInEngine(autoPlay: true)
                        audioEngine.seek(to: inp)
                    }
                }
            )

            AudioClipControls(
                timeline: timeline,
                start: effectiveInOut?.0 ?? 0,
                end: effectiveInOut?.1 ?? dur,
                selected: effectiveInOut != nil,
                playhead: { isActiveInEngine ? audioEngine.currentTime : 0 },
                onWindow: { localWindow = $0.zoomed ? $0 : nil },
                onChange: { range in
                    ensureActiveInEngine(autoPlay: false)
                    audioEngine.inPoint = range.lowerBound
                    audioEngine.outPoint = range.upperBound
                    audioEngine.seek(to: range.lowerBound)
                }
            )
            .id(assetKey)

            // Transport + Volume + I..O + WAV Drag Handle Bar
            HStack(spacing: 8) {
                Button {
                    ensureActiveInEngine(autoPlay: false)
                    let cur = audioEngine.currentAssetId == assetKey ? audioEngine.currentTime : 0
                    audioEngine.seek(to: max(0, cur - 5))
                } label: {
                    Image(systemName: "gobackward.5")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 28, height: 28)
                        .background(controlPillFill, in: Circle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("audio.transport.back_5s", fallback: "后退 5 秒"))
                .accessibilityLabel(TroveL10n.t("audio.transport.back_5s", fallback: "后退 5 秒"))

                Button {
                    if isActiveInEngine {
                        audioEngine.togglePlayPause()
                    } else {
                        ensureActiveInEngine(autoPlay: true)
                    }
                } label: {
                    Image(systemName: (isActiveInEngine && coarse.isPlaying) ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.accentColor, in: Circle())
                }
                .buttonStyle(.plain)
                .help((isActiveInEngine && coarse.isPlaying) ? TroveL10n.t("audio.dock.pause", fallback: "暂停") : TroveL10n.t("audio.dock.play", fallback: "播放"))
                .accessibilityLabel((isActiveInEngine && coarse.isPlaying) ? TroveL10n.t("audio.dock.pause", fallback: "暂停") : TroveL10n.t("audio.dock.play", fallback: "播放"))

                Button {
                    ensureActiveInEngine(autoPlay: false)
                    let cur = audioEngine.currentAssetId == assetKey ? audioEngine.currentTime : 0
                    audioEngine.seek(to: min(effectiveDuration, cur + 5))
                } label: {
                    Image(systemName: "goforward.5")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 28, height: 28)
                        .background(controlPillFill, in: Circle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("audio.transport.forward_5s", fallback: "前进 5 秒"))
                .accessibilityLabel(TroveL10n.t("audio.transport.forward_5s", fallback: "前进 5 秒"))

                Divider().frame(height: 18)

                // Speed presets
                Menu {
                    ForEach(Self.speedPresets, id: \.self) { rate in
                        Button("\(String(format: "%.2g", rate))×") {
                            ensureActiveInEngine(autoPlay: false)
                            audioEngine.setRate(rate)
                        }
                    }
                } label: {
                    Text("\(String(format: "%.2g", isActiveInEngine ? coarse.playbackRate : 1.0))×")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(controlPillFill, in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                // Seamless Loop toggle
                Button {
                    ensureActiveInEngine(autoPlay: false)
                    audioEngine.toggleLoop()
                } label: {
                    Label(TroveL10n.t("audio.dock.loop", fallback: "循环"), systemImage: "repeat")
                        .font(.caption.weight(.medium))
                        .foregroundStyle((isActiveInEngine && coarse.loopEnabled) ? Color.accentColor : .primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            (isActiveInEngine && coarse.loopEnabled) ? Color.accentColor.opacity(0.20) : controlPillFill,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)

                // Mute + Volume Slider
                HStack(spacing: 4) {
                    Button {
                        audioEngine.toggleMute()
                    } label: {
                        Image(systemName: volumeSymbolName)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(coarse.isMuted ? .orange : .secondary)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help(coarse.isMuted ? TroveL10n.t("audio.dock.unmute", fallback: "取消静音") : TroveL10n.t("audio.dock.mute", fallback: "静音"))
                    .accessibilityLabel(coarse.isMuted ? TroveL10n.t("audio.dock.unmute", fallback: "取消静音") : TroveL10n.t("audio.dock.mute", fallback: "静音"))

                    Slider(
                        value: Binding(
                            get: { Double(coarse.isMuted ? 0 : coarse.volume) },
                            set: { audioEngine.volume = Float($0) }
                        ),
                        in: 0...1
                    )
                    .controlSize(.mini)
                    .frame(width: 68)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(controlPillFill, in: Capsule())

                Spacer(minLength: 8)

                // I / O Set + Direct WAV Drag-Out Handle
                Button {
                    ensureActiveInEngine(autoPlay: false)
                    audioEngine.markAudioBoundary(end: false)
                } label: {
                    Text(TroveL10n.t("audio.stage.set_in", fallback: "设入点 I"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(hasInMark ? .orange : .primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(hasInMark ? Color.orange.opacity(0.20) : controlPillFill, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    ensureActiveInEngine(autoPlay: false)
                    audioEngine.markAudioBoundary(end: true)
                } label: {
                    Text(TroveL10n.t("audio.stage.set_out", fallback: "设出点 O"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(hasOutMark ? .orange : .primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(hasOutMark ? Color.orange.opacity(0.20) : controlPillFill, in: Capsule())
                }
                .buttonStyle(.plain)

                if let (inS, outS) = effectiveInOut {
                    AudioSliceDragHandleRepresentable(
                        label: TroveL10n.f("audio.stage.drag_wav", fallback: "拖出 WAV (%.1fs)", max(0.1, outS - inS)),
                        tooltip: TroveL10n.t("audio.dock.drag_slice_tip", fallback: "拖拽此切片直接导出无损 WAV（不污染原位目录）"),
                        isEnabled: true
                    ) {
                        AmbientAudioEngine.shared.makeDragFilePromiseProvider(inSec: inS, outSec: outS)
                    }
                    .frame(width: 122, height: 24)

                    Button {
                        audioEngine.inPoint = nil
                        audioEngine.outPoint = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("audio.dock.clear_io", fallback: "清除 I..O 选区"))
                    .accessibilityLabel(TroveL10n.t("audio.dock.clear_io", fallback: "清除 I..O 选区"))
                }
            }
        }
    }

    // MARK: - 3. Multi-Track Stem Solo / Mute / Gain Mixer with Real-Time RMS Metering

    private var stemMixerSection: some View {
        let stems = resolvedStems
        let anySolo = stems.contains(where: { $0.isAvailable && $0.isSolo })

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(TroveL10n.t("audio.stems.mixer_title", fallback: "多轨 Stem 调音台"), systemImage: "slider.vertical.3")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Text(TroveL10n.f("audio.stems.tracks_count", fallback: "%d 轨同步混音", stems.count))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 6) {
                ForEach(stems) { stem in
                    let isAudible = stem.isAvailable && !stem.isMuted && (!anySolo || stem.isSolo)

                    HStack(spacing: 10) {
                        Circle()
                            .fill(stem.isAvailable ? (isAudible ? Color.green : Color.secondary.opacity(0.35)) : Color.orange.opacity(0.5))
                            .frame(width: 7, height: 7)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(stem.label)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(stem.isAvailable ? (isAudible ? .primary : .secondary) : .tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if !stem.isAvailable {
                                Text(TroveL10n.t("audio.stems.unavailable", fallback: "文件缺失或仅存于云端"))
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.orange)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        // Isolated real-time RMS audio level meter (absorbs 20Hz stemLevels without rebuilding row)
                        AudioStudioStemLevelMeterView(
                            stemId: stem.id,
                            isActive: isActiveInEngine && isAudible,
                            trackFill: controlPillFill
                        )

                        // Per-stem gain slider (0%..150%)
                        Slider(
                            value: Binding(
                                get: { Double(stem.gain) },
                                set: { nextVal in
                                    ensureActiveInEngine(autoPlay: false)
                                    audioEngine.setStemGain(id: stem.id, gain: Float(nextVal))
                                }
                            ),
                            in: 0...1.5
                        )
                        .controlSize(.mini)
                        .frame(width: 68)
                        .disabled(!stem.isAvailable)
                        .help(TroveL10n.t("audio.stems.gain_tip", fallback: "音轨增益"))

                        Button {
                            ensureActiveInEngine(autoPlay: true)
                            audioEngine.toggleStemSolo(id: stem.id)
                        } label: {
                            Text("S")
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(stem.isSolo ? .black : .primary)
                                .frame(width: 26, height: 22)
                                .background(
                                    stem.isSolo ? Color.yellow : controlPillFill,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(!stem.isAvailable)
                        .help(TroveL10n.t("audio.stems.solo_tip", fallback: "独奏此音轨 (Solo)"))

                        Button {
                            ensureActiveInEngine(autoPlay: true)
                            audioEngine.toggleStemMute(id: stem.id)
                        } label: {
                            Text("M")
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(stem.isMuted ? .white : .primary)
                                .frame(width: 26, height: 22)
                                .background(
                                    stem.isMuted ? Color.red.opacity(0.85) : controlPillFill,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(!stem.isAvailable)
                        .help(TroveL10n.t("audio.stems.mute_tip", fallback: "静音此音轨 (Mute)"))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(rowFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .opacity(stem.isAvailable ? 1.0 : 0.62)
                }
            }
        }
        .padding(12)
        .background(sectionFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 4. On-Device Speech Transcription & SoundAnalysis (Persisted in STATE_DIR)

    private var onDeviceIntelligenceSection: some View {
        let selectedOption = AudioIntelligence.localeOptions.first(where: { $0.id == selectedLocaleId })
            ?? AudioIntelligence.localeOptions[0]

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label(
                    TroveL10n.t("audio.ai.transcript_title", fallback: "端侧语音转写与声学分析"),
                    systemImage: "waveform.badge.mic"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)

                if !isAIAllowed {
                    Label(TroveL10n.t("audio.ai.privacy_locked", fallback: "AI 索引已禁止"), systemImage: "lock.shield.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.18), in: Capsule())
                }

                Spacer()

                if !transcriptSegments.isEmpty {
                    Button {
                        let text = transcriptSegments.map(\.text).joined(separator: " ")
                        TrovePasteboard.copy(text)
                        onToast(TroveL10n.t("stage.toast.copied", fallback: "已复制到剪贴板"), .success)
                    } label: {
                        Label(TroveL10n.t("audio.ai.copy_transcript", fallback: "复制全文"), systemImage: "doc.on.doc")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(controlPillFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                // Selectable on-device speech recognition language
                Menu {
                    ForEach(AudioIntelligence.localeOptions) { opt in
                        Button {
                            selectedLocaleId = opt.id
                        } label: {
                            HStack {
                                Text(opt.displayLabel)
                                if opt.id == selectedLocaleId {
                                    Spacer()
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "globe")
                            .font(.system(size: 10, weight: .semibold))
                        Text(selectedOption.displayLabel)
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .background(controlPillFill, in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(!isAIAllowed || isTranscribing)
                .help(TroveL10n.t("audio.ai.locale_tip", fallback: "选择端侧语音识别语言"))

                Button {
                    triggerOnDeviceTranscription()
                } label: {
                    HStack(spacing: 5) {
                        if isTranscribing {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        } else {
                            Image(systemName: "text.bubble")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text(
                            isTranscribing
                                ? TroveL10n.t("audio.ai.transcribing", fallback: "端侧识别中…")
                                : TroveL10n.t("audio.ai.transcribe_btn", fallback: "端侧语音转写")
                        )
                        .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(isAIAllowed ? .white : .secondary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(
                        isAIAllowed ? Color.accentColor.opacity(0.90) : controlPillFill,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .disabled(!isAIAllowed || isTranscribing)
                .help(
                    isAIAllowed
                        ? TroveL10n.t("audio.ai.transcribe_tip", fallback: "100% 本地 Apple Speech + SoundAnalysis 离线转写，绝不上传云端")
                        : TroveL10n.t("audio.ai.privacy_locked_tip", fallback: "该素材或所在文件夹已禁用 AI 索引（ai_indexing_allowed = 0）")
                )
            }

            if !soundTags.isEmpty {
                FlowLayout(spacing: 5, lineSpacing: 5) {
                    ForEach(soundTags, id: \.self) { tag in
                        Text(tag)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.mint)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Color.mint.opacity(0.15), in: Capsule())
                    }
                }
            }

            if !transcriptSegments.isEmpty {
                AudioStudioTranscriptSegmentsView(
                    segments: transcriptSegments,
                    isActiveInEngine: isActiveInEngine,
                    rowFill: rowFill,
                    onJumpToSegment: { segment in
                        let full = ClipTimeline(duration: effectiveDuration)
                        guard let range = full.transcriptRange(segment) else {
                            onToast(ClipText.t("invalid"), .warning)
                            return
                        }
                        ensureActiveInEngine(autoPlay: false)
                        audioEngine.inPoint = range.lowerBound
                        audioEngine.outPoint = range.upperBound
                        localWindow = ClipTimeline(duration: effectiveDuration, center: (range.lowerBound + range.upperBound) / 2,
                                                   span: max(2, (range.upperBound - range.lowerBound) * 1.6))
                        audioEngine.seek(to: range.lowerBound)
                        ensureActiveInEngine(autoPlay: true)
                    }
                )
            } else if hasRunTranscription && !isTranscribing {
                Text(
                    transcriptionStatusMessage
                        ?? TroveL10n.t("audio.ai.no_speech", fallback: "未识别到可转写语音词段（可能为纯音效/器乐，或当前语言尚未下载系统离线语音包）")
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(sectionFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Helpers

    private func buildInitialStems() -> [AudioStemTrack] {
        AudioStemTrack.resolve(from: context, primaryPath: primaryURL.path)
    }

    private func ensureActiveInEngine(autoPlay: Bool) {
        let title = context.name.isEmpty ? primaryURL.deletingPathExtension().lastPathComponent : context.name
        if audioEngine.currentAssetId != assetKey {
            let stems = cachedInitialStems.isEmpty ? buildInitialStems() : cachedInitialStems
            if autoPlay {
                audioEngine.play(
                    assetId: assetKey,
                    title: title,
                    path: primaryURL.path,
                    stems: stems,
                    durationHint: audioDurationFallback
                )
            } else {
                // Uses prepare(...) to eliminate audible play/pause burst on paused edits.
                audioEngine.prepare(
                    assetId: assetKey,
                    title: title,
                    path: primaryURL.path,
                    stems: stems,
                    durationHint: audioDurationFallback
                )
            }
        } else if autoPlay && !audioEngine.isPlaying {
            audioEngine.togglePlayPause()
        }
    }

    @MainActor
    private func runAudioStageLoad() async {
        loadTask?.cancel()
        loadTask = nil

        let url = primaryURL
        let key = assetKey
        let writable = isWritable
        let stageContext = context

        // Seed instant cached peaks & duration hint at frame 0 so UI never flashes 0:00 or blank bars.
        if let memFloats = AudioWaveformStore.shared.cachedMemoryPeaks(for: key), !memFloats.isEmpty {
            let u8 = memFloats.map { UInt8(max(0, min(255, Int((max(0, min(1, $0)) * 255.0).rounded())))) }
            peaks144 = AudioWaveformStore.resamplePeaks(u8, to: 144)
        } else {
            peaks144 = []
        }
        isLoadingPeaks = peaks144.isEmpty
        cachedInitialStems = []
        transcriptSegments = []
        soundTags = []
        hasRunTranscription = false
        transcriptionStatusMessage = nil
        audioDurationFallback = max(0, durationHint)
        sampleRateLabel = nil
        channelLabel = nil
        measuredLufsFallback = nil
        measuredStereoCorrelation = nil
        detectedMIR = nil
        embeddedMeta = .empty
        artworkNSImage = nil

        if let recent = transcriptionManager.latestOutcome(for: key),
           (!recent.segments.isEmpty || !recent.soundTags.isEmpty)
        {
            transcriptSegments = recent.segments
            soundTags = recent.soundTags
            hasRunTranscription = true
        }

        // Run each asynchronous stage independently so fast duration/metadata & waveform peaks
        // paint the instant they complete instead of waiting on a single 5-way barrier.
        await withTaskGroup(of: Void.self) { group in
            group.addTask(priority: .userInitiated) {
                let meta: (Double, String?, String?) = await Task.detached(priority: .userInitiated) {
                    guard !ICloudPlatformService.isDataless(path: url.path) else {
                        return (0, nil, nil)
                    }
                    let asset = AVURLAsset(url: url)
                    let durCM = (try? await asset.load(.duration)) ?? .zero
                    let durSec = CMTimeGetSeconds(durCM)
                    var srText: String? = nil
                    var chText: String? = nil
                    if let track = try? await asset.loadTracks(withMediaType: .audio).first,
                       let fmts = try? await track.load(.formatDescriptions),
                       let desc = fmts.first,
                       let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee
                    {
                        if asbd.mSampleRate > 0 {
                            srText = String(format: "%.1f kHz", asbd.mSampleRate / 1000.0)
                        }
                        if asbd.mChannelsPerFrame == 1 {
                            chText = "Mono"
                        } else if asbd.mChannelsPerFrame == 2 {
                            chText = "Stereo"
                        } else if asbd.mChannelsPerFrame > 2 {
                            chText = "\(asbd.mChannelsPerFrame) ch"
                        }
                    }
                    return (durSec.isFinite && durSec > 0 ? durSec : 0, srText, chText)
                }.value
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    if meta.0 > 0 {
                        self.audioDurationFallback = max(self.audioDurationFallback, meta.0)
                    }
                    if let sr = meta.1 { self.sampleRateLabel = sr }
                    if let ch = meta.2 { self.channelLabel = ch }
                }
            }

            group.addTask(priority: .userInitiated) {
                let summary = await AudioWaveformStore.shared.analyze(
                    assetId: key,
                    filePath: url.path,
                    barCount: 144,
                    isWritable: writable
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    if let summary {
                        self.peaks144 = summary.peaks
                        if summary.durationSec > 0 {
                            self.audioDurationFallback = max(self.audioDurationFallback, summary.durationSec)
                        }
                        self.measuredLufsFallback = summary.approxLUFS
                        self.measuredStereoCorrelation = summary.stereoCorrelation
                        self.detectedMIR = summary.mir
                        if self.sampleRateLabel == nil && summary.sampleRate > 0 {
                            self.sampleRateLabel = String(format: "%.1f kHz", summary.sampleRate / 1000.0)
                        }
                        if self.channelLabel == nil && summary.channelCount > 0 {
                            self.channelLabel = summary.channelCount == 1 ? "Mono" : (summary.channelCount == 2 ? "Stereo" : "\(summary.channelCount) ch")
                        }
                    }
                    self.isLoadingPeaks = false
                }
            }

            group.addTask(priority: .utility) {
                let stems = await Task.detached(priority: .userInitiated) {
                    AudioStemTrack.resolve(from: stageContext, primaryPath: url.path)
                }.value
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.cachedInitialStems = stems
                }
            }

            group.addTask(priority: .utility) {
                let embedded = await AudioWaveformStore.extractEmbeddedMetadata(
                    filePath: url.path,
                    maxArtworkPixelSize: 384
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.embeddedMeta = embedded
                    if let cg = embedded.artworkCGImage {
                        self.artworkNSImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    }
                }
            }

            group.addTask(priority: .utility) {
                let cachedRec = await Task.detached(priority: .utility) {
                    AudioIntelligence.loadCachedAnalysis(assetId: key, filePath: url.path)
                }.value
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    if let cachedRec, (!cachedRec.segments.isEmpty || !cachedRec.soundTags.isEmpty) {
                        self.transcriptSegments = cachedRec.segments
                        self.soundTags = cachedRec.soundTags
                        self.hasRunTranscription = true
                    }
                }
            }
        }
    }

    private func triggerOnDeviceTranscription() {
        guard isAIAllowed, !isTranscribing else { return }
        hasRunTranscription = true
        transcriptionStatusMessage = nil

        let selectedOpt = AudioIntelligence.localeOptions.first(where: { $0.id == selectedLocaleId })
            ?? AudioIntelligence.localeOptions[0]
        let chosenLocale = selectedOpt.resolvedLocale

        transcriptionManager.startTranscription(
            assetKey: assetKey,
            audioPath: primaryURL.path,
            displayTitle: primaryURL.deletingPathExtension().lastPathComponent,
            aiPrivacy: aiPrivacy,
            folderAllowed: folderAllowed,
            locale: chosenLocale,
            includeSoundTags: true
        )
    }

    private static func formatPreciseTime(_ sec: Double) -> String {
        TroveViewFormatters.preciseTime(sec)
    }
}

// MARK: - Isolated High-Frequency Leaf Views for AudioStudioStageView

private struct AudioStudioWaveformAndTimecodeLeafView: View {
    let isActiveInEngine: Bool
    let isDark: Bool
    let isLoadingPeaks: Bool
    let peaks144: [UInt8]
    let timeline: ClipTimeline
    let rangeFracs: (Double, Double)?
    let waveformBackdropFill: Color
    let stageBorderColor: Color
    let onEnsureActive: (Bool) -> Void
    let onSetInOut: (Double, Double) -> Void
    let onSeek: (Double) -> Void
    let onCommitRange: () -> Void

    @ViewState private var currentTime: Double = AmbientAudioEngine.shared.currentTime
    @ViewState private var hoverFraction: Double? = nil
    @ViewState private var isDraggingRange: Bool = false

    private var effectiveCurrentTime: Double {
        isActiveInEngine ? currentTime : 0
    }

    private var effectiveProgress: Double {
        timeline.fraction(at: effectiveCurrentTime)
    }

    var body: some View {
        let progress = effectiveProgress
        let duration = timeline.duration
        VStack(spacing: 10) {
            GeometryReader { geo in
                let barCount = peaks144.isEmpty ? 144 : peaks144.count
                Canvas { ctx, size in
                    let centerLineColor = isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
                    let unplayedColor = isDark ? Color.white.opacity(0.28) : Color.black.opacity(0.22)
                    let hoverBarColor = isDark ? Color.white.opacity(0.58) : Color.black.opacity(0.45)
                    let placeholderColor = isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.11)
                    let guideColor = isDark ? Color.white.opacity(0.32) : Color.black.opacity(0.26)
                    let playheadColor = isDark ? Color.white : Color.accentColor

                    ctx.fill(
                        Path(CGRect(x: 0, y: size.height * 0.5 - 0.5, width: size.width, height: 1)),
                        with: .color(centerLineColor)
                    )

                    if let (iF, oF) = rangeFracs {
                        let x1 = CGFloat(iF) * size.width
                        let x2 = CGFloat(oF) * size.width
                        let rect = CGRect(x: x1, y: 2, width: max(2, x2 - x1), height: size.height - 4)
                        ctx.fill(Path(roundedRect: rect, cornerRadius: 6), with: .color(Color.orange.opacity(isDark ? 0.24 : 0.18)))
                        ctx.fill(Path(CGRect(x: x1, y: 2, width: 2, height: size.height - 4)), with: .color(Color.orange))
                        ctx.fill(Path(CGRect(x: max(x1, x2 - 2), y: 2, width: 2, height: size.height - 4)), with: .color(Color.orange))
                    }

                    let gap: CGFloat = 1.4
                    let totalGap = gap * CGFloat(max(0, barCount - 1))
                    let barW = max(1.4, (size.width - totalGap) / CGFloat(max(1, barCount)))
                    let midY = size.height * 0.5
                    let maxHalfH = (size.height - 10) * 0.5
                    let cr = barW * 0.5

                    var placeholderPath = Path()
                    var slicePlayedPath = Path()
                    var sliceUnplayedPath = Path()
                    var playedPath = Path()
                    var hoverPath = Path()
                    var unplayedPath = Path()

                    for i in 0..<barCount {
                        let frac = Double(i) / Double(max(1, barCount - 1))
                        let amp: CGFloat = peaks144.isEmpty
                            ? CGFloat(0.12 + 0.06 * abs(sin(Double(i) * 0.25)))
                            : max(0.06, CGFloat(peaks144[i]) / 255.0)
                        let h = max(3.5, amp * maxHalfH * 2.0)
                        let x = CGFloat(i) * (barW + gap)
                        let rect = CGRect(x: x, y: midY - h * 0.5, width: barW, height: h)

                        let inSlice: Bool = {
                            guard let (iF, oF) = rangeFracs else { return false }
                            return frac >= iF && frac <= oF
                        }()
                        if peaks144.isEmpty {
                            guard !timeline.zoomed else { continue }
                            placeholderPath.addRoundedRect(in: rect, cornerSize: CGSize(width: cr, height: cr))
                        } else if inSlice {
                            if frac <= progress {
                                slicePlayedPath.addRoundedRect(in: rect, cornerSize: CGSize(width: cr, height: cr))
                            } else {
                                sliceUnplayedPath.addRoundedRect(in: rect, cornerSize: CGSize(width: cr, height: cr))
                            }
                        } else if frac <= progress {
                            playedPath.addRoundedRect(in: rect, cornerSize: CGSize(width: cr, height: cr))
                        } else if let hf = hoverFraction, abs(frac - hf) < 0.012 {
                            hoverPath.addRoundedRect(in: rect, cornerSize: CGSize(width: cr, height: cr))
                        } else {
                            unplayedPath.addRoundedRect(in: rect, cornerSize: CGSize(width: cr, height: cr))
                        }
                    }

                    if !placeholderPath.isEmpty { ctx.fill(placeholderPath, with: .color(placeholderColor)) }
                    if !unplayedPath.isEmpty { ctx.fill(unplayedPath, with: .color(unplayedColor)) }
                    if !hoverPath.isEmpty { ctx.fill(hoverPath, with: .color(hoverBarColor)) }
                    if !playedPath.isEmpty { ctx.fill(playedPath, with: .color(Color.accentColor.opacity(0.95))) }
                    if !sliceUnplayedPath.isEmpty { ctx.fill(sliceUnplayedPath, with: .color(Color.orange.opacity(0.72))) }
                    if !slicePlayedPath.isEmpty { ctx.fill(slicePlayedPath, with: .color(Color.orange.opacity(0.98))) }

                    if let hf = hoverFraction {
                        let hx = CGFloat(hf) * size.width
                        ctx.fill(Path(CGRect(x: hx - 0.5, y: 2, width: 1, height: size.height - 4)), with: .color(guideColor))
                    }

                    guard (timeline.start...timeline.end).contains(effectiveCurrentTime) else { return }
                    let headX = max(1, min(size.width - 1, CGFloat(progress) * size.width))
                    ctx.fill(
                        Path(roundedRect: CGRect(x: headX - 1, y: 2, width: 2, height: size.height - 4), cornerRadius: 1),
                        with: .color(playheadColor)
                    )
                }
                .opacity(isLoadingPeaks && peaks144.isEmpty ? 0.6 : 1.0)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let pt):
                        hoverFraction = max(0, min(1, Double(pt.x / max(1, geo.size.width))))
                    case .ended:
                        if !isDraggingRange { hoverFraction = nil }
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            let startF = max(0, min(1, Double(val.startLocation.x / max(1, geo.size.width))))
                            let curF = max(0, min(1, Double(val.location.x / max(1, geo.size.width))))
                            hoverFraction = curF
                            guard duration > 0 else { return }

                            if abs(val.translation.width) >= 4 && abs(val.translation.width) >= abs(val.translation.height) {
                                onEnsureActive(false)
                                isDraggingRange = true
                                let lo = min(startF, curF)
                                let hi = max(startF, curF)
                                if (hi - lo) * timeline.length > 0.02 {
                                    onSetInOut(timeline.time(at: lo), timeline.time(at: hi))
                                }
                            }
                        }
                        .onEnded { val in
                            let curF = max(0, min(1, Double(val.location.x / max(1, geo.size.width))))
                            if isDraggingRange {
                                onCommitRange()
                            } else if duration > 0, abs(val.translation.height) < 4, abs(val.translation.width) < 4 {
                                onEnsureActive(true)
                                onSeek(timeline.time(at: curF))
                            }
                            isDraggingRange = false
                        }
                )
            }
            .frame(height: 126)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(waveformBackdropFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(stageBorderColor, lineWidth: 0.75)
            )

            // Timecode & Hint Row
            HStack {
                Text(ClipTimeline.timecode(timeline.zoomed ? timeline.start : effectiveCurrentTime))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                if let hf = hoverFraction, duration > 0 {
                    Text(TroveL10n.f("audio.stage.hover_time", fallback: "光标 %@ · 拖动可框选 I..O 切片", ClipTimeline.timecode(timeline.time(at: hf))))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if isLoadingPeaks && peaks144.isEmpty {
                    Text(TroveL10n.t("audio.stage.loading_wave", fallback: "正在提取 144-bar 真实波形…"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text(ClipText.t(timeline.zoomed && peaks144.isEmpty ? "noPeaks" : "hint"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(ClipTimeline.timecode(timeline.end))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            currentTime = isActiveInEngine ? AmbientAudioEngine.shared.currentTime : 0
        }
        .troveOnChange(of: isActiveInEngine) { _, active in
            currentTime = active ? AmbientAudioEngine.shared.currentTime : 0
        }
        .onReceive(AmbientAudioEngine.shared.$currentTime) { nextTime in
            if isActiveInEngine {
                currentTime = nextTime
            }
        }
    }
}

private struct AudioStudioStemLevelMeterView: View {
    let stemId: String
    let isActive: Bool
    let trackFill: Color

    @ViewState private var liveLevel: CGFloat = 0

    var body: some View {
        GeometryReader { mGeo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(trackFill)
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [Color.accentColor, Color.pink, Color.orange],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(0, mGeo.size.width * (isActive ? liveLevel : 0)))
            }
        }
        .frame(width: 92, height: 6)
        .onReceive(AmbientAudioEngine.shared.$stemLevels) { levels in
            if isActive {
                let next = CGFloat(levels[stemId] ?? 0)
                if liveLevel != next {
                    liveLevel = next
                }
            } else if liveLevel != 0 {
                liveLevel = 0
            }
        }
    }
}

private struct AudioStudioTranscriptSegmentsView: View {
    let segments: [TranscriptSegment]
    let isActiveInEngine: Bool
    let rowFill: Color
    let onJumpToSegment: (TranscriptSegment) -> Void

    @ViewState private var activeSegmentIndex: Int? = nil

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            FlowLayout(spacing: 6, lineSpacing: 6) {
                ForEach(Array(segments.enumerated()), id: \.offset) { offset, seg in
                    let isCurrentSeg = isActiveInEngine && activeSegmentIndex == offset
                    Button {
                        onJumpToSegment(seg)
                    } label: {
                        HStack(spacing: 4) {
                            Text(TroveViewFormatters.preciseTime(seg.startSec))
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(isCurrentSeg ? .white : Color.accentColor)
                            Text(seg.text)
                                .font(.caption)
                                .foregroundStyle(isCurrentSeg ? .white : .primary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            isCurrentSeg ? Color.accentColor.opacity(0.88) : rowFill,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(ClipText.t("selectTranscript"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 150)
        .onReceive(AmbientAudioEngine.shared.$currentTime) { t in
            let nextIdx: Int? = isActiveInEngine
                ? segments.firstIndex { seg in t >= seg.startSec && t <= max(seg.endSec, seg.startSec + 0.25) }
                : nil
            if activeSegmentIndex != nextIdx {
                activeSegmentIndex = nextIdx
            }
        }
        .troveOnChange(of: isActiveInEngine) { _, active in
            if !active { activeSegmentIndex = nil }
        }
    }
}
