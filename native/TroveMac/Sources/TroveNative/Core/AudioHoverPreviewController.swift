import AppKit
import AVFoundation
import Combine
import Foundation
import Quartz

/// Zero-jank, click-free hover-to-listen & hover-scrubbing controller for the Metal gallery wall
/// and the Audio Waveform Strip Lens.
///
/// Architectural guarantees:
/// - **O(1) 500k hot-path safety**: at most 1 active preview session and 1 open audio file descriptor;
///   zero FFI path lookups or disk I/O during rapid cursor sweeps (`220ms` cold / `120ms` warm dwell
///   + `> 650 pt/s` velocity cancellation).
/// - **Sub-10ms start & scrub**: primary `AVAudioEngine` + `AVAudioPlayerNode` + `AVAudioMixerNode`
///   backend with off-main `AVAudioFile` opening, click-free `45ms` fade-in / `65ms` fade-out and
///   `12ms`/`18ms` scrub micro-envelopes.
/// - **Full native macOS 15+ format coverage (zero 3rd-party deps)**: CoreAudio Tier 1 (`mp3`, `wav`,
///   `flac`, `aiff`, `m4a`, `m4b`, `aac`, `caf`, `ogg`, `opus`, `oga`, `w64`, `au`, `ac3`, `eac3`),
///   `AVPlayer` Tier 2 fallback (`.alac`/container-wrapped audio), `AVMIDIPlayer` Tier 3 with Apple's
///   built-in `gs_instruments.dls` for `.mid`/`.midi`, and graceful non-blocking pills for `.wma` or
///   `SF_DATALESS` iCloud placeholders (Gate 4 — zero download storms).
/// - **Conflict resolution**: yields cleanly when `AmbientAudioEngine.shared` is playing (holding `⌥`
///   temporarily ducks the persistent Dock to 15% and restores on exit); stops immediately on
///   Lightbox/Compare/Survey/QuickLook/scroll/drag/window deactivation; supports seamless playhead
///   handoff to `AmbientAudioEngine` via `handoffCurrentPosition(for:)`.
@MainActor
final class AudioHoverPreviewController: ObservableObject {
    static let shared = AudioHoverPreviewController()

    struct HoverVisualState: Equatable {
        var itemIdx: Int
        var itemId: String
        var progress: Float       // 0...1
        var scrubFraction: Float? // non-nil while horizontal scrubbing
        var currentSeconds: Double
        var durationSeconds: Double
        var isPlaying: Bool
        var isDwelling: Bool
        var unavailableReason: String?
    }

    @Published private(set) var visualState: HoverVisualState?
    private var visualStateListeners: [ObjectIdentifier: () -> Void] = [:]

    func addVisualStateListener(id: ObjectIdentifier, handler: @escaping () -> Void) {
        visualStateListeners[id] = handler
    }

    func removeVisualStateListener(id: ObjectIdentifier) {
        visualStateListeners.removeValue(forKey: id)
    }

    private func notifyVisualStateListeners() {
        let listeners = Array(visualStateListeners.values)
        for listener in listeners {
            listener()
        }
    }

    // MARK: - Tuning Constants

    private static let coldDwellSeconds: TimeInterval = 0.220
    private static let warmHandoffDwellSeconds: TimeInterval = 0.120
    private static let modifierDwellSeconds: TimeInterval = 0.060
    private static let fastSweepVelocityThresholdPtPerSec: CGFloat = 650.0
    private static let deliberateScrubThresholdPt: CGFloat = 10.0
    private static let scrubMinDeltaFrac: Float = 0.015
    private static let scrubThrottleSeconds: CFTimeInterval = 0.045
    private static let scrubClearIdleSeconds: CFTimeInterval = 0.200
    private static let fadeInSeconds: CFTimeInterval = 0.045
    private static let fadeOutSeconds: CFTimeInterval = 0.065
    private static let scrubDipSeconds: CFTimeInterval = 0.012
    private static let scrubRecoverSeconds: CFTimeInterval = 0.018
    private static let shortLoopMaxDurationSeconds: Double = 12.0
    private static let oneShotBreathGapSeconds: CFTimeInterval = 0.150
    private static let oneShotMaxDurationSeconds: Double = 2.0
    private static let idleEngineTeardownSeconds: TimeInterval = 8.0
    private static let dockDuckingMultiplier: Float = 0.15
    private nonisolated static let builtInSoundBankPath = "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls"
    private nonisolated static let unsupportedNativeExts: Set<String> = ["wma"]
    private nonisolated static let midiExts: Set<String> = ["mid", "midi"]

    // MARK: - Internal State

    private enum Phase {
        case idle
        case dwelling
        case loading
        case playing
        case fadingOut
        case unavailable
    }

    private enum ActiveBackend {
        case none
        case audioEngine
        case avPlayer
        case midiPlayer
    }

    private var phase: Phase = .idle
    private var backend: ActiveBackend = .none
    private var generation: UInt64 = 0

    // Hovered item & pointer tracking
    private var activeItemIdx: Int = -1
    private var activeItemId: String? = nil
    private var activeDuration: Double = 0
    private var activeIsSeamlessLoop: Bool = false
    private var activeTargetVolume: Float = 0.75
    private var isDuckingDock: Bool = false

    private var dwellAnchorX: CGFloat = 0
    private var lastPointerX: CGFloat = 0
    private var lastPointerTime: CFTimeInterval = 0
    private var hasEnteredScrubMode: Bool = false
    private var activeScrubFraction: Float? = nil
    private var lastScrubMoveTime: CFTimeInterval = 0
    private var lastSeekFrac: Float = -1
    private var lastSeekTime: CFTimeInterval = 0
    private var pendingPathProvider: (() -> String?)? = nil

    // Timers & async tasks
    private var dwellWorkItem: DispatchWorkItem? = nil
    private var idleTeardownWorkItem: DispatchWorkItem? = nil
    private var loadTask: Task<Void, Never>? = nil
    private var tickTimer: Timer? = nil

    // Primary AVAudioEngine backend (reused across hovers; stopped after 8s idle)
    private var hoverEngine: AVAudioEngine? = nil
    private var hoverPlayerNode: AVAudioPlayerNode? = nil
    private var hoverGainMixer: AVAudioMixerNode? = nil
    private var engineConfigObserver: NSObjectProtocol? = nil
    private var activeAudioFile: AVAudioFile? = nil
    private var activeSampleRate: Double = 44_100
    private var activeTotalFrames: AVAudioFramePosition = 0
    private var engineAnchorSec: Double = 0
    private var engineAnchorWallTime: CFTimeInterval = 0
    private var currentPlaybackSec: Double = 0
    private var loopGapUntilWallTime: CFTimeInterval = 0

    // Tier 2 AVPlayer fallback backend
    private var fallbackPlayer: AVPlayer? = nil
    private var fallbackStatusObs: NSKeyValueObservation? = nil
    private var fallbackFailObserver: NSObjectProtocol? = nil
    private var fallbackEndObserver: NSObjectProtocol? = nil
    private var fallbackDurationTask: Task<Void, Never>? = nil

    // Tier 3 AVMIDIPlayer fallback backend
    private var midiPlayer: AVMIDIPlayer? = nil
    private var midiAnchorSec: Double = 0
    private var midiAnchorWallTime: CFTimeInterval = 0

    // Envelope state
    private var currentGain: Float = 0
    private var fadeStartGain: Float = 0
    private var fadeTargetGain: Float = 0
    private var fadeStartTime: CFTimeInterval = 0
    private var fadeDuration: CFTimeInterval = 0
    private var pendingSeekAfterDip: Double? = nil
    private var lastVisualEmitWallTime: CFTimeInterval = 0

    // Bounded negative cache for permanently unsupported formats / unreadable files
    private var unavailableReasonCache: [String: String] = [:]

    private init() {}

    // MARK: - Public API (Pinned Cross-Worker Contract)

    func handleHover(
        itemIdx: Int,
        itemId: String,
        pointerX: CGFloat,
        cardMinX: CGFloat,
        cardWidth: CGFloat,
        durationHint: Double,
        isSeamlessLoop: Bool,
        optionKeyDown: Bool,
        options: CanvasDisplayOptions,
        pathProvider: @escaping () -> String?
    ) {
        // 1. Respect Boss Key privacy shield, master toggle & modifier-only studio mode.
        if PrivacyVaultController.shared.isPrivacyShieldActive {
            if phase != .idle || visualState != nil {
                stopImmediately()
            }
            return
        }

        guard options.enableAudioHoverPreview else {
            if phase != .idle || visualState != nil {
                cancelHover(fadeOut: true)
            }
            return
        }

        if options.audioHoverRequireModifier && !optionKeyDown {
            if phase != .idle || visualState != nil {
                cancelHover(fadeOut: true)
            }
            return
        }

        // 2. Block when QuickLook panel is visible.
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            if phase != .idle || visualState != nil {
                stopImmediately()
            }
            return
        }

        let now = CACurrentMediaTime()
        let clampedVol = max(0.0, min(1.0, options.audioHoverVolume))
        let padX = min(10.0, max(4.0, cardWidth * 0.08))
        let innerW = max(1.0, cardWidth - padX * 2.0)
        let pointerFrac = Float(max(0.0, min(0.99, (pointerX - (cardMinX + padX)) / innerW)))

        // 3. Dock-wins conflict arbiter (optional Option-hold temporary ducking of Dock to 15%).
        let dockPlaying = AmbientAudioEngine.shared.isPlaying
        if dockPlaying && !optionKeyDown {
            if phase == .playing || phase == .loading || phase == .dwelling {
                generation &+= 1
                cancelDwellAndLoad()
                beginFadeOutOldAudioWithoutClearingHover()
                phase = .idle
            }
            restoreDockDuckingIfNeeded()
            activeItemIdx = itemIdx
            activeItemId = itemId
            activeDuration = max(0, durationHint)
            let dur = activeDuration
            let cur = dur > 0 ? Double(pointerFrac) * dur : 0
            publishVisualState(
                HoverVisualState(
                    itemIdx: itemIdx,
                    itemId: itemId,
                    progress: pointerFrac,
                    scrubFraction: pointerFrac,
                    currentSeconds: cur,
                    durationSeconds: dur,
                    isPlaying: false,
                    isDwelling: false,
                    unavailableReason: nil
                ),
                force: true
            )
            return
        }

        // If Option was released while ducking Dock, restore Dock volume immediately.
        if !optionKeyDown && isDuckingDock {
            restoreDockDuckingIfNeeded()
        }

        // Compute horizontal pointer speed for anti-chaos fast-sweep detection.
        var velocityPtPerSec: CGFloat = 0
        if lastPointerTime > 0 && now > lastPointerTime {
            let dt = CGFloat(now - lastPointerTime)
            if dt > 0.0005 && dt < 0.5 {
                velocityPtPerSec = abs(pointerX - lastPointerX) / dt
            }
        }
        lastPointerX = pointerX
        lastPointerTime = now

        // Update live target volume if user adjusted slider while playing.
        if abs(activeTargetVolume - clampedVol) > 0.005 {
            activeTargetVolume = clampedVol
            if phase == .playing && fadeDuration <= 0 {
                currentGain = clampedVol
                applyOutputGain(clampedVol)
            }
        }

        // 4. Same card continued hover.
        if activeItemId == itemId && activeItemIdx == itemIdx && phase != .idle && phase != .fadingOut {
            pendingPathProvider = pathProvider

            // If still dwelling and cursor is sweeping fast across card, push dwell back so fast sweeps stay silent.
            if phase == .dwelling {
                if velocityPtPerSec > Self.fastSweepVelocityThresholdPtPerSec {
                    dwellAnchorX = pointerX
                    hasEnteredScrubMode = false
                    let delay = options.audioHoverRequireModifier && optionKeyDown
                        ? Self.modifierDwellSeconds
                        : Self.coldDwellSeconds
                    rescheduleDwellTimer(delay: delay, optionKeyDown: optionKeyDown)
                } else if abs(pointerX - dwellAnchorX) >= Self.deliberateScrubThresholdPt {
                    hasEnteredScrubMode = true
                    activeScrubFraction = pointerFrac
                    lastScrubMoveTime = now
                    emitCurrentVisualState(force: false)
                }
                return
            }

            // Unavailable card: keep showing non-blocking pill with zero re-probing.
            if phase == .unavailable {
                return
            }

            // Loading or playing: handle deliberate horizontal scrubbing.
            let movedFromAnchor = abs(pointerX - dwellAnchorX)
            if !hasEnteredScrubMode && movedFromAnchor >= Self.deliberateScrubThresholdPt {
                hasEnteredScrubMode = true
            }

            if hasEnteredScrubMode {
                activeScrubFraction = pointerFrac
                lastScrubMoveTime = now
                if phase == .playing {
                    let dur = activeDuration
                    if dur > 0.05 {
                        let delta = abs(pointerFrac - lastSeekFrac)
                        if delta >= Self.scrubMinDeltaFrac && (now - lastSeekTime) >= Self.scrubThrottleSeconds {
                            lastSeekFrac = pointerFrac
                            lastSeekTime = now
                            let targetSec = Double(pointerFrac) * dur
                            requestClickFreeScrubSeek(to: targetSec)
                        }
                    }
                }
                emitCurrentVisualState(force: false)
            }
            return
        }

        // 5. Switched to a new audio card (or entering from idle/fadingOut).
        let wasActivelyAuditioning = (phase == .playing || phase == .loading)
        cancelDwellAndLoad()
        idleTeardownWorkItem?.cancel()
        idleTeardownWorkItem = nil

        if wasActivelyAuditioning {
            // Smooth 65ms cross-card fade-out while arming shorter 120ms handoff dwell on the new card.
            beginFadeOutOldAudioWithoutClearingHover()
        } else {
            stopActiveBackendsAndReleaseFD()
        }

        generation &+= 1
        activeItemIdx = itemIdx
        activeItemId = itemId
        activeDuration = max(0, durationHint)
        activeIsSeamlessLoop = isSeamlessLoop
        activeTargetVolume = clampedVol
        pendingPathProvider = pathProvider
        dwellAnchorX = pointerX
        hasEnteredScrubMode = false
        activeScrubFraction = nil
        lastScrubMoveTime = 0
        lastSeekFrac = -1
        lastSeekTime = 0
        currentPlaybackSec = 0
        loopGapUntilWallTime = 0

        // Fast negative-cache check for permanently unsupported formats (e.g. .wma).
        if let cachedReason = unavailableReasonCache[itemId] {
            phase = .unavailable
            publishVisualState(
                HoverVisualState(
                    itemIdx: itemIdx,
                    itemId: itemId,
                    progress: 0,
                    scrubFraction: nil,
                    currentSeconds: 0,
                    durationSeconds: activeDuration,
                    isPlaying: false,
                    isDwelling: false,
                    unavailableReason: cachedReason
                ),
                force: true
            )
            return
        }

        phase = .dwelling
        publishVisualState(
            HoverVisualState(
                itemIdx: itemIdx,
                itemId: itemId,
                progress: 0,
                scrubFraction: nil,
                currentSeconds: 0,
                durationSeconds: activeDuration,
                isPlaying: false,
                isDwelling: true,
                unavailableReason: nil
            ),
            force: true
        )

        let dwellDelay: TimeInterval
        if options.audioHoverRequireModifier && optionKeyDown {
            dwellDelay = Self.modifierDwellSeconds
        } else if wasActivelyAuditioning && velocityPtPerSec <= Self.fastSweepVelocityThresholdPtPerSec {
            dwellDelay = Self.warmHandoffDwellSeconds
        } else {
            dwellDelay = Self.coldDwellSeconds
        }
        rescheduleDwellTimer(delay: dwellDelay, optionKeyDown: optionKeyDown)
    }

    func cancelHover(fadeOut: Bool = true) {
        cancelDwellAndLoad()
        pendingPathProvider = nil
        restoreDockDuckingIfNeeded()

        if !fadeOut {
            stopImmediately()
            return
        }

        if phase == .playing && backend != .none {
            generation &+= 1
            phase = .fadingOut
            pendingSeekAfterDip = nil
            startEnvelope(to: 0, duration: Self.fadeOutSeconds)
            ensureTickTimerRunning()
            clearVisualState()
            return
        }

        stopImmediately()
    }

    func stopImmediately() {
        generation &+= 1
        cancelDwellAndLoad()
        pendingPathProvider = nil
        restoreDockDuckingIfNeeded()
        stopTickTimer()
        stopActiveBackendsAndReleaseFD()
        phase = .idle
        activeItemIdx = -1
        activeItemId = nil
        activeDuration = 0
        activeIsSeamlessLoop = false
        hasEnteredScrubMode = false
        activeScrubFraction = nil
        currentPlaybackSec = 0
        loopGapUntilWallTime = 0
        pendingSeekAfterDip = nil
        currentGain = 0
        fadeDuration = 0
        clearVisualState()
        scheduleIdleEngineTeardown()
    }

    func handoffCurrentPosition(for itemId: String) -> Double? {
        guard activeItemId == itemId else { return nil }
        guard phase == .playing || currentPlaybackSec > 0.05 else {
            stopImmediately()
            return nil
        }
        let pos = currentLivePlaybackPosition()
        stopImmediately()
        return max(0, pos)
    }

    // MARK: - Dwell & Async Media Preparation

    private func rescheduleDwellTimer(delay: TimeInterval, optionKeyDown: Bool) {
        dwellWorkItem?.cancel()
        let capturedGen = generation
        let capturedItemId = activeItemId
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.generation == capturedGen,
                      self.phase == .dwelling,
                      self.activeItemId == capturedItemId
                else { return }
                self.beginLoadingAfterDwell(optionKeyDown: optionKeyDown)
            }
        }
        dwellWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func beginLoadingAfterDwell(optionKeyDown: Bool) {
        dwellWorkItem = nil

        // Re-check conflict arbiter at the moment audio would start.
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            stopImmediately()
            return
        }
        if AmbientAudioEngine.shared.isPlaying {
            if optionKeyDown {
                engageDockDucking()
            } else {
                phase = .idle
                clearVisualState()
                return
            }
        }

        guard let itemId = activeItemId else {
            stopImmediately()
            return
        }

        // Resolve original file path ONLY after dwell expires (zero FFI on rapid sweep!).
        guard let rawPath = pendingPathProvider?(), !rawPath.isEmpty else {
            markUnavailable(
                itemId: itemId,
                reason: TroveL10n.t("audio.hover.missing_file", fallback: "原文件缺失"),
                cacheResult: false
            )
            return
        }

        // Gate 4: Hard iCloud download-storm guard. Never touch SF_DATALESS stubs!
        if ICloudPlatformService.isDataless(path: rawPath) {
            markUnavailable(
                itemId: itemId,
                reason: TroveL10n.t("audio.hover.cloud_only", fallback: "仅云端 · 点按下载"),
                cacheResult: false
            )
            return
        }

        let ext = URL(fileURLWithPath: rawPath).pathExtension.lowercased()
        if Self.unsupportedNativeExts.contains(ext) {
            markUnavailable(
                itemId: itemId,
                reason: TroveL10n.t("audio.hover.unsupported_wma", fallback: "不支持实时预览 · WMA"),
                cacheResult: true
            )
            return
        }

        let capturedGen = generation
        let initialStartFrac: Float? = hasEnteredScrubMode ? activeScrubFraction : nil
        phase = .loading
        idleTeardownWorkItem?.cancel()
        idleTeardownWorkItem = nil

        enum PreparedAsset: @unchecked Sendable {
            case audioFile(AVAudioFile, Double)
            case midiURL(URL)
            case avPlayerURL(URL)
            case missingFile
            case unsupported
        }

        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            let prepared: PreparedAsset = await Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled else { return .unsupported }
                guard FileManager.default.fileExists(atPath: rawPath) else {
                    return .missingFile
                }
                let url = URL(fileURLWithPath: rawPath)
                if Self.midiExts.contains(ext) {
                    return .midiURL(url)
                }
                if let file = try? AVAudioFile(forReading: url),
                   file.processingFormat.sampleRate > 0,
                   file.length > 0
                {
                    let dur = Double(file.length) / file.processingFormat.sampleRate
                    return .audioFile(file, dur)
                }
                // Tier 2 fallback: let AVPlayer try container-wrapped formats (e.g. .alac / .m4b).
                return .avPlayerURL(url)
            }.value

            guard !Task.isCancelled, let self, self.generation == capturedGen else { return }
            self.loadTask = nil
            switch prepared {
            case .missingFile:
                self.markUnavailable(
                    itemId: itemId,
                    reason: TroveL10n.t("audio.hover.missing_file", fallback: "原文件缺失"),
                    cacheResult: false
                )
            case .unsupported:
                self.markUnavailable(
                    itemId: itemId,
                    reason: TroveL10n.t("audio.hover.unsupported", fallback: "暂不支持此音频格式"),
                    cacheResult: true
                )
            case .audioFile(let file, let probedDur):
                self.startAudioEngineBackend(
                    file: file,
                    duration: probedDur,
                    initialStartFrac: initialStartFrac
                )
            case .midiURL(let url):
                self.startMIDIBackend(
                    url: url,
                    itemId: itemId,
                    initialStartFrac: initialStartFrac
                )
            case .avPlayerURL(let url):
                self.startAVPlayerFallbackBackend(
                    url: url,
                    itemId: itemId,
                    initialStartFrac: initialStartFrac
                )
            }
        }
    }

    // MARK: - Tier 1: AVAudioEngine + AVAudioPlayerNode (<10ms start & click-free scrub)

    private func ensureHoverEngineReady(format: AVAudioFormat) -> Bool {
        if let engine = hoverEngine,
           let node = hoverPlayerNode,
           let gainMixer = hoverGainMixer
        {
            node.stop()
            engine.disconnectNodeOutput(node)
            engine.connect(node, to: gainMixer, format: format)
            if !engine.isRunning {
                engine.prepare()
                do {
                    try engine.start()
                } catch {
                    teardownHoverEngineCompletely()
                    return false
                }
            }
            return true
        }

        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let gainMixer = AVAudioMixerNode()
        gainMixer.outputVolume = 0

        engine.attach(node)
        engine.attach(gainMixer)
        engine.connect(node, to: gainMixer, format: format)
        engine.connect(gainMixer, to: engine.mainMixerNode, format: nil)

        engine.prepare()
        do {
            try engine.start()
        } catch {
            return false
        }

        if let prevObs = engineConfigObserver {
            NotificationCenter.default.removeObserver(prevObs)
        }
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.hoverEngine === engine else { return }
                self.handleAudioEngineConfigurationChanged()
            }
        }

        hoverEngine = engine
        hoverPlayerNode = node
        hoverGainMixer = gainMixer
        return true
    }

    private func startAudioEngineBackend(
        file: AVAudioFile,
        duration: Double,
        initialStartFrac: Float?
    ) {
        stopActiveBackendsAndReleaseFD()

        let sr = file.processingFormat.sampleRate
        let totalFrames = file.length
        guard sr > 0, totalFrames > 0 else {
            if let itemId = activeItemId {
                markUnavailable(
                    itemId: itemId,
                    reason: TroveL10n.t("audio.hover.unsupported", fallback: "暂不支持此音频格式"),
                    cacheResult: true
                )
            }
            return
        }

        guard ensureHoverEngineReady(format: file.processingFormat) else {
            // Headless environment without audio device: gracefully fall back without crash.
            if let itemId = activeItemId {
                markUnavailable(
                    itemId: itemId,
                    reason: TroveL10n.t("audio.hover.no_output_device", fallback: "无可用音频输出设备"),
                    cacheResult: false
                )
            }
            return
        }

        activeAudioFile = file
        activeSampleRate = sr
        activeTotalFrames = totalFrames
        activeDuration = max(duration, activeDuration)
        backend = .audioEngine
        phase = .playing

        let startSec: Double
        if let frac = initialStartFrac, activeDuration > 0.05 {
            startSec = Double(frac) * activeDuration
            lastSeekFrac = frac
            lastSeekTime = CACurrentMediaTime()
        } else {
            // Steady-entry starts at 0:00 to preserve 100% of SFX transients and song intros.
            startSec = 0
        }

        currentGain = 0
        applyOutputGain(0)
        scheduleEnginePlayback(from: startSec)
        startEnvelope(to: activeTargetVolume, duration: Self.fadeInSeconds)
        ensureTickTimerRunning()
        emitCurrentVisualState(force: true)
    }

    private func scheduleEnginePlayback(from startSec: Double) {
        guard let node = hoverPlayerNode,
              let file = activeAudioFile,
              activeSampleRate > 0,
              activeTotalFrames > 0
        else { return }

        let clampedSec = max(0, activeDuration > 0 ? min(activeDuration - 0.005, startSec) : startSec)
        let startFrame = max(0, min(activeTotalFrames - 1, AVAudioFramePosition((clampedSec * activeSampleRate).rounded())))
        let remaining = activeTotalFrames - startFrame
        guard remaining > 0 else { return }

        let frameCount = AVAudioFrameCount(min(AVAudioFramePosition(UInt32.max), remaining))
        node.stop()
        node.scheduleSegment(
            file,
            startingFrame: startFrame,
            frameCount: frameCount,
            at: nil,
            completionHandler: nil
        )
        node.play()
        engineAnchorSec = clampedSec
        engineAnchorWallTime = CACurrentMediaTime()
        currentPlaybackSec = clampedSec
        loopGapUntilWallTime = 0
    }

    // MARK: - Tier 2: AVPlayer Container Fallback

    private func startAVPlayerFallbackBackend(
        url: URL,
        itemId: String,
        initialStartFrac: Float?
    ) {
        stopActiveBackendsAndReleaseFD()

        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.volume = 0
        player.actionAtItemEnd = .pause

        fallbackPlayer = player
        backend = .avPlayer
        phase = .playing

        let capturedGen = generation
        fallbackDurationTask = Task { @MainActor [weak self] in
            if let cmDur = try? await asset.load(.duration) {
                let sec = CMTimeGetSeconds(cmDur)
                guard !Task.isCancelled, let self, self.generation == capturedGen else { return }
                if sec.isFinite && sec > 0 {
                    self.activeDuration = sec
                    if let frac = initialStartFrac, self.currentPlaybackSec <= 0.05 {
                        let target = Double(frac) * sec
                        _ = await player.seek(
                            to: CMTime(seconds: target, preferredTimescale: 600),
                            toleranceBefore: .zero,
                            toleranceAfter: .zero
                        )
                        guard !Task.isCancelled, self.generation == capturedGen else { return }
                        self.currentPlaybackSec = target
                    }
                    self.emitCurrentVisualState(force: true)
                }
            }
        }

        fallbackStatusObs = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == capturedGen, self.fallbackPlayer === player else { return }
                if observedItem.status == .failed {
                    self.stopActiveBackendsAndReleaseFD()
                    self.markUnavailable(
                        itemId: itemId,
                        reason: TroveL10n.t("audio.hover.unsupported", fallback: "暂不支持此音频格式"),
                        cacheResult: true
                    )
                }
            }
        }

        fallbackFailObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == capturedGen, self.fallbackPlayer === player else { return }
                self.stopActiveBackendsAndReleaseFD()
                self.markUnavailable(
                    itemId: itemId,
                    reason: TroveL10n.t("audio.hover.unsupported", fallback: "暂不支持此音频格式"),
                    cacheResult: true
                )
            }
        }

        fallbackEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == capturedGen, self.fallbackPlayer === player else { return }
                self.handlePlaybackReachedEOF()
            }
        }

        if let frac = initialStartFrac, activeDuration > 0.05 {
            let startSec = Double(frac) * activeDuration
            player.seek(to: CMTime(seconds: startSec, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            currentPlaybackSec = startSec
        } else {
            currentPlaybackSec = 0
        }

        currentGain = 0
        player.play()
        startEnvelope(to: activeTargetVolume, duration: Self.fadeInSeconds)
        ensureTickTimerRunning()
        emitCurrentVisualState(force: true)
    }

    // MARK: - Tier 3: AVMIDIPlayer Built-In General MIDI Synth

    private func startMIDIBackend(
        url: URL,
        itemId: String,
        initialStartFrac: Float?
    ) {
        stopActiveBackendsAndReleaseFD()

        let bankURL: URL? = FileManager.default.fileExists(atPath: Self.builtInSoundBankPath)
            ? URL(fileURLWithPath: Self.builtInSoundBankPath)
            : nil
        guard let midi = try? AVMIDIPlayer(contentsOf: url, soundBankURL: bankURL),
              midi.duration > 0
        else {
            markUnavailable(
                itemId: itemId,
                reason: TroveL10n.t("audio.hover.unsupported", fallback: "暂不支持此音频格式"),
                cacheResult: true
            )
            return
        }

        midi.prepareToPlay()
        midiPlayer = midi
        activeDuration = midi.duration
        backend = .midiPlayer
        phase = .playing

        let startSec: Double
        if let frac = initialStartFrac, activeDuration > 0.05 {
            startSec = Double(frac) * activeDuration
            midi.currentPosition = startSec
        } else {
            startSec = 0
            midi.currentPosition = 0
        }
        midiAnchorSec = startSec
        midiAnchorWallTime = CACurrentMediaTime()
        currentPlaybackSec = startSec

        let capturedGen = generation
        midi.play { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == capturedGen, self.midiPlayer === midi else { return }
                self.handlePlaybackReachedEOF()
            }
        }
        ensureTickTimerRunning()
        emitCurrentVisualState(force: true)
    }

    // MARK: - Scrubbing, Envelopes & Playback Clock Tick

    private func requestClickFreeScrubSeek(to targetSec: Double) {
        let clamped = max(0, activeDuration > 0 ? min(activeDuration - 0.01, targetSec) : targetSec)
        switch backend {
        case .audioEngine:
            pendingSeekAfterDip = clamped
            startEnvelope(to: 0.0, duration: Self.scrubDipSeconds)
            ensureTickTimerRunning()
        case .avPlayer:
            fallbackPlayer?.seek(
                to: CMTime(seconds: clamped, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
            currentPlaybackSec = clamped
        case .midiPlayer:
            if let midi = midiPlayer {
                midi.currentPosition = clamped
                midiAnchorSec = clamped
                midiAnchorWallTime = CACurrentMediaTime()
                currentPlaybackSec = clamped
            }
        case .none:
            break
        }
    }

    private func startEnvelope(to target: Float, duration: CFTimeInterval) {
        fadeStartGain = currentGain
        fadeTargetGain = max(0.0, min(1.0, target))
        fadeStartTime = CACurrentMediaTime()
        fadeDuration = max(0.001, duration)
    }

    private func applyOutputGain(_ gain: Float) {
        let clamped = max(0.0, min(1.0, gain))
        hoverGainMixer?.outputVolume = clamped
        fallbackPlayer?.volume = clamped
    }

    private func ensureTickTimerRunning() {
        guard tickTimer == nil else { return }
        // 60Hz tick while fading/scrubbing/playing; completely stopped when idle (0% CPU/GPU).
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    private func stopTickTimer() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    private func handleTick() {
        let now = CACurrentMediaTime()

        // 1. Advance active gain envelope.
        if fadeDuration > 0 {
            let rawT = min(1.0, max(0.0, (now - fadeStartTime) / fadeDuration))
            // Ease-out for fade-in, ease-in for fade-out.
            let eased: Double = fadeTargetGain >= fadeStartGain
                ? (1.0 - (1.0 - rawT) * (1.0 - rawT))
                : (rawT * rawT)
            currentGain = fadeStartGain + (fadeTargetGain - fadeStartGain) * Float(eased)
            applyOutputGain(currentGain)

            if rawT >= 1.0 {
                currentGain = fadeTargetGain
                fadeDuration = 0

                if let seekTarget = pendingSeekAfterDip {
                    pendingSeekAfterDip = nil
                    if phase == .playing && backend == .audioEngine {
                        scheduleEnginePlayback(from: seekTarget)
                        startEnvelope(to: activeTargetVolume, duration: Self.scrubRecoverSeconds)
                    }
                } else if phase == .fadingOut && fadeTargetGain <= 0.001 {
                    stopTickTimer()
                    stopActiveBackendsAndReleaseFD()
                    phase = .idle
                    activeItemIdx = -1
                    activeItemId = nil
                    scheduleIdleEngineTeardown()
                    return
                }
            }
        }

        // 2. If only cross-fading out old audio while dwelling on a new card or yielding to Dock, stop once silent.
        if (phase == .dwelling || phase == .idle) && fadeDuration <= 0 && backend != .none && currentGain <= 0.001 {
            stopActiveBackendsAndReleaseFD()
            stopTickTimer()
            return
        }

        guard phase == .playing else {
            if fadeDuration <= 0 {
                stopTickTimer()
            }
            return
        }

        // 3. Release scrub hairline indicator after pointer settles while playback rolls forward naturally.
        if activeScrubFraction != nil && (now - lastScrubMoveTime) >= Self.scrubClearIdleSeconds {
            activeScrubFraction = nil
        }

        // 4. Advance playback position & enforce short-clip auto-loop / EOF stop.
        if loopGapUntilWallTime > 0 {
            if now >= loopGapUntilWallTime {
                loopGapUntilWallTime = 0
                restartCurrentTrackFromBeginning()
            }
        } else {
            let pos = currentLivePlaybackPosition()
            currentPlaybackSec = pos
            if backend == .audioEngine, activeDuration > 0, pos >= activeDuration - 0.015 {
                handlePlaybackReachedEOF()
            }
        }

        // 5. Throttle visual HUD updates to ~20Hz unless scrub state changed.
        if (now - lastVisualEmitWallTime) >= 0.050 {
            emitCurrentVisualState(force: false)
        }
    }

    private func currentLivePlaybackPosition() -> Double {
        switch backend {
        case .audioEngine:
            let elapsed = max(0, CACurrentMediaTime() - engineAnchorWallTime)
            let raw = engineAnchorSec + elapsed
            return activeDuration > 0 ? min(activeDuration, raw) : raw
        case .avPlayer:
            guard let player = fallbackPlayer else { return currentPlaybackSec }
            let sec = CMTimeGetSeconds(player.currentTime())
            if sec.isFinite && sec >= 0 {
                return activeDuration > 0 ? min(activeDuration, sec) : sec
            }
            return currentPlaybackSec
        case .midiPlayer:
            if let midi = midiPlayer {
                let pos = midi.currentPosition
                if pos.isFinite && pos >= 0 {
                    return activeDuration > 0 ? min(activeDuration, pos) : pos
                }
            }
            let elapsed = max(0, CACurrentMediaTime() - midiAnchorWallTime)
            return activeDuration > 0 ? min(activeDuration, midiAnchorSec + elapsed) : (midiAnchorSec + elapsed)
        case .none:
            return currentPlaybackSec
        }
    }

    private func handlePlaybackReachedEOF() {
        guard phase == .playing else { return }
        let shouldLoop = activeIsSeamlessLoop || (activeDuration > 0 && activeDuration <= Self.shortLoopMaxDurationSeconds)
        if shouldLoop {
            if !activeIsSeamlessLoop && activeDuration < Self.oneShotMaxDurationSeconds {
                // Short one-shot SFX (< 2s): subtle 150ms breath gap before repeating.
                hoverPlayerNode?.stop()
                fallbackPlayer?.pause()
                midiPlayer?.stop()
                currentPlaybackSec = activeDuration
                loopGapUntilWallTime = CACurrentMediaTime() + Self.oneShotBreathGapSeconds
                emitCurrentVisualState(force: true)
            } else {
                restartCurrentTrackFromBeginning()
            }
        } else {
            // Long track (> 12s): stop gently at EOF and release FD immediately.
            currentPlaybackSec = activeDuration
            stopTickTimer()
            stopActiveBackendsAndReleaseFD()
            phase = .idle
            restoreDockDuckingIfNeeded()
            if let itemId = activeItemId, activeItemIdx >= 0 {
                publishVisualState(
                    HoverVisualState(
                        itemIdx: activeItemIdx,
                        itemId: itemId,
                        progress: 1.0,
                        scrubFraction: nil,
                        currentSeconds: activeDuration,
                        durationSeconds: activeDuration,
                        isPlaying: false,
                        isDwelling: false,
                        unavailableReason: nil
                    ),
                    force: true
                )
            }
            scheduleIdleEngineTeardown()
        }
    }

    private func restartCurrentTrackFromBeginning() {
        switch backend {
        case .audioEngine:
            scheduleEnginePlayback(from: 0)
            if currentGain < activeTargetVolume * 0.5 {
                startEnvelope(to: activeTargetVolume, duration: 0.025)
            }
        case .avPlayer:
            fallbackPlayer?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            fallbackPlayer?.play()
            currentPlaybackSec = 0
        case .midiPlayer:
            if let midi = midiPlayer {
                let capturedGen = generation
                midi.currentPosition = 0
                midiAnchorSec = 0
                midiAnchorWallTime = CACurrentMediaTime()
                currentPlaybackSec = 0
                midi.play { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == capturedGen, self.midiPlayer === midi else { return }
                        self.handlePlaybackReachedEOF()
                    }
                }
            }
        case .none:
            break
        }
        emitCurrentVisualState(force: true)
    }

    // MARK: - Helpers & Resource Teardown

    private func beginFadeOutOldAudioWithoutClearingHover() {
        if backend != .none && currentGain > 0.001 {
            pendingSeekAfterDip = nil
            startEnvelope(to: 0, duration: Self.fadeOutSeconds)
            ensureTickTimerRunning()
        } else {
            stopActiveBackendsAndReleaseFD()
        }
    }

    private func cancelDwellAndLoad() {
        dwellWorkItem?.cancel()
        dwellWorkItem = nil
        loadTask?.cancel()
        loadTask = nil
    }

    private func stopActiveBackendsAndReleaseFD() {
        hoverPlayerNode?.stop()
        hoverGainMixer?.outputVolume = 0
        activeAudioFile = nil // Immediately release file descriptor!
        activeTotalFrames = 0

        fallbackDurationTask?.cancel()
        fallbackDurationTask = nil
        fallbackStatusObs?.invalidate()
        fallbackStatusObs = nil
        if let obs = fallbackFailObserver {
            NotificationCenter.default.removeObserver(obs)
            fallbackFailObserver = nil
        }
        if let obs = fallbackEndObserver {
            NotificationCenter.default.removeObserver(obs)
            fallbackEndObserver = nil
        }
        fallbackPlayer?.pause()
        fallbackPlayer?.replaceCurrentItem(with: nil)
        fallbackPlayer = nil

        midiPlayer?.stop()
        midiPlayer = nil

        backend = .none
    }

    private func scheduleIdleEngineTeardown() {
        idleTeardownWorkItem?.cancel()
        guard hoverEngine != nil else { return }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.phase == .idle, self.backend == .none else { return }
                self.hoverEngine?.stop()
            }
        }
        idleTeardownWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleEngineTeardownSeconds, execute: work)
    }

    private func handleAudioEngineConfigurationChanged() {
        // Output device hot-swap (e.g. AirPods / USB DAC): stop cleanly and lazily rebuild on next hover.
        teardownHoverEngineCompletely()
        if phase == .playing || phase == .fadingOut {
            stopImmediately()
        }
    }

    private func teardownHoverEngineCompletely() {
        if let obs = engineConfigObserver {
            NotificationCenter.default.removeObserver(obs)
            engineConfigObserver = nil
        }
        hoverPlayerNode?.stop()
        hoverEngine?.stop()
        hoverPlayerNode = nil
        hoverGainMixer = nil
        hoverEngine = nil
        activeAudioFile = nil
    }

    private func markUnavailable(itemId: String, reason: String, cacheResult: Bool) {
        if cacheResult {
            if unavailableReasonCache.count >= 256 {
                unavailableReasonCache.removeAll(keepingCapacity: true)
            }
            unavailableReasonCache[itemId] = reason
        }
        phase = .unavailable
        restoreDockDuckingIfNeeded()
        publishVisualState(
            HoverVisualState(
                itemIdx: activeItemIdx,
                itemId: itemId,
                progress: 0,
                scrubFraction: nil,
                currentSeconds: 0,
                durationSeconds: activeDuration,
                isPlaying: false,
                isDwelling: false,
                unavailableReason: reason
            ),
            force: true
        )
    }

    private func engageDockDucking() {
        guard !isDuckingDock else { return }
        isDuckingDock = true
        AmbientAudioEngine.shared.setDuckingMultiplier(Self.dockDuckingMultiplier)
    }

    private func restoreDockDuckingIfNeeded() {
        guard isDuckingDock else { return }
        isDuckingDock = false
        AmbientAudioEngine.shared.setDuckingMultiplier(1.0)
    }

    private func emitCurrentVisualState(force: Bool) {
        guard let itemId = activeItemId, activeItemIdx >= 0 else { return }
        let dur = activeDuration
        let cur = currentPlaybackSec
        let prog: Float = dur > 0 ? Float(max(0.0, min(1.0, cur / dur))) : 0
        publishVisualState(
            HoverVisualState(
                itemIdx: activeItemIdx,
                itemId: itemId,
                progress: prog,
                scrubFraction: activeScrubFraction,
                currentSeconds: cur,
                durationSeconds: dur,
                isPlaying: phase == .playing,
                isDwelling: phase == .dwelling || phase == .loading,
                unavailableReason: nil
            ),
            force: force
        )
    }

    private func publishVisualState(_ newState: HoverVisualState, force: Bool) {
        if !force && visualState == newState {
            return
        }
        lastVisualEmitWallTime = CACurrentMediaTime()
        visualState = newState
        notifyVisualStateListeners()
    }

    private func clearVisualState() {
        guard visualState != nil else { return }
        visualState = nil
        notifyVisualStateListeners()
    }
}
