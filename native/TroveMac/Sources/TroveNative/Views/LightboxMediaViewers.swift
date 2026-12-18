import AppKit
import CoreText
import Foundation
import ImageIO
import PDFKit
import SwiftUI

// MARK: - 1. Streaming Animated Image Player (GIF / APNG / WebP / AVIF / HEICS)

@MainActor
final class LightboxAnimatedController: ObservableObject {
    @Published var currentFrameImage: NSImage? = nil
    @Published var currentFrameDuration: TimeInterval = 0.10
    @Published var totalFrameCount: Int = 0
    @Published var pixelSize: CGSize = CGSize(width: 512, height: 512)
    @Published var isSubsampled: Bool = false
    @Published var currentFrameIndex: Int = 0
    @Published var isPlaying: Bool = true
    @Published var playbackSpeed: Double = 1.0
    @Published var isLoading: Bool = false
    @Published var loadError: String? = nil

    /// Invoked if an asset routed to the animated player turns out to have only 1 frame
    /// (e.g. static WebP / single-frame GIF / unprobed APNG), allowing Lightbox to switch
    /// seamlessly back to the 2D static Metal stage instead of showing a decode error.
    var onSingleFrameStaticFallback: ((String) -> Void)? = nil

    private var currentPath: String? = nil
    private var decoder: StreamingAnimatedImageDecoder? = nil
    private var loadTask: Task<Void, Never>? = nil
    private var playbackTask: Task<Void, Never>? = nil

    /// Current decoded frame wrapped for backward compatibility.
    var currentFrame: AnimatedImageFrame? {
        guard let img = currentFrameImage else { return nil }
        return AnimatedImageFrame(image: img, duration: currentFrameDuration)
    }

    func load(path: String) {
        if currentPath == path, decoder != nil || isLoading {
            if isPlaying && playbackTask == nil {
                startPlaybackLoop()
            }
            return
        }
        teardown()
        currentPath = path
        isLoading = true

        // The streaming decoder reads the frame count when opening the source. Only probe
        // a rejected file to distinguish a static candidate from an unreadable image.
        loadTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else { return }
            let dataless = ICloudPlatformService.isDataless(path: path)
            let dec = dataless ? nil : StreamingAnimatedImageDecoder(path: path)
            let isStatic = !dataless && dec == nil && MediaImageDecoder.imageFrameCount(atPath: path) == 1
            guard !Task.isCancelled else { return }
            let firstImg = dec?.nsImage(at: 0)
            let firstDur = dec?.frameDuration(at: 0) ?? 0.10
            await MainActor.run { [weak self] in
                guard !Task.isCancelled, let self, self.currentPath == path else {
                    dec?.invalidate()
                    return
                }
                self.isLoading = false
                if dataless {
                    self.loadError = TroveL10n.t("spatial.icloud.dataless_title", fallback: "原文件尚未下载到本地（iCloud 云端占位）")
                } else if isStatic {
                    self.onSingleFrameStaticFallback?(path)
                } else if let dec, let firstImg {
                    self.decoder = dec
                    self.totalFrameCount = dec.frameCount
                    self.pixelSize = dec.pixelSize
                    self.isSubsampled = dec.isSubsampled
                    self.currentFrameIndex = 0
                    self.currentFrameImage = firstImg
                    self.currentFrameDuration = firstDur
                    self.isPlaying = true
                    self.startPlaybackLoop()
                } else {
                    dec?.invalidate()
                    self.loadError = TroveL10n.t("animated.decode_failed", fallback: "无法解码该动图序列")
                }
            }
        }
    }

    func togglePlayPause() {
        guard totalFrameCount > 1 else { return }
        isPlaying.toggle()
        if isPlaying {
            startPlaybackLoop()
        } else {
            playbackTask?.cancel()
            playbackTask = nil
        }
    }

    func stepFrame(_ delta: Int) {
        guard let dec = decoder, dec.frameCount > 0 else { return }
        isPlaying = false
        playbackTask?.cancel()
        playbackTask = nil
        let count = dec.frameCount
        let target = ((currentFrameIndex + delta) % count + count) % count
        presentFrame(at: target, using: dec)
    }

    func seek(toFrame index: Int) {
        guard let dec = decoder, dec.frameCount > 0 else { return }
        let clamped = max(0, min(dec.frameCount - 1, index))
        presentFrame(at: clamped, using: dec)
        if isPlaying {
            startPlaybackLoop()
        }
    }

    func copyCurrentFrameToPasteboard() -> Bool {
        guard let img = currentFrameImage else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.writeObjects([img])
    }

    func teardown() {
        guard currentPath != nil else { return }
        loadTask?.cancel()
        loadTask = nil
        playbackTask?.cancel()
        playbackTask = nil
        decoder?.invalidate()
        decoder = nil
        currentPath = nil
        currentFrameImage = nil
        currentFrameDuration = 0.10
        totalFrameCount = 0
        pixelSize = CGSize(width: 512, height: 512)
        isSubsampled = false
        currentFrameIndex = 0
        isPlaying = false
        playbackSpeed = 1.0
        isLoading = false
        loadError = nil
    }

    private func presentFrame(at idx: Int, using dec: StreamingAnimatedImageDecoder) {
        currentFrameIndex = idx
        currentFrameDuration = dec.frameDuration(at: idx)
        if let img = dec.nsImage(at: idx) {
            currentFrameImage = img
        }
    }

    private func startPlaybackLoop() {
        playbackTask?.cancel()
        guard isPlaying, let dec = decoder, dec.frameCount > 1 else { return }
        playbackTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isPlaying, let activeDec = self.decoder, activeDec.frameCount > 1 else {
                    break
                }
                let speed = max(0.1, self.playbackSpeed)
                let delay = max(0.012, min(10.0, activeDec.frameDuration(at: self.currentFrameIndex) / speed))
                let ns = UInt64((delay * 1_000_000_000.0).rounded())
                try? await Task.sleep(nanoseconds: ns)
                if Task.isCancelled { break }
                guard self.isPlaying, let liveDec = self.decoder, liveDec.frameCount > 1 else {
                    break
                }
                let nextIdx = (self.currentFrameIndex + 1) % liveDec.frameCount
                // Fetch from ring buffer off-main if a miss occurred (hit path is O(1) dictionary read).
                let nextImg: NSImage? = await Task.detached(priority: .userInitiated) {
                    liveDec.nsImage(at: nextIdx)
                }.value
                if Task.isCancelled { break }
                guard self.isPlaying, self.decoder === liveDec else { break }
                self.currentFrameIndex = nextIdx
                self.currentFrameDuration = liveDec.frameDuration(at: nextIdx)
                if let nextImg {
                    self.currentFrameImage = nextImg
                }
            }
        }
    }
}

// MARK: - Pointer-Anchored Zoom & Pan AppKit Bridge (Animated Images, Synced Video & Fallback Panes)

final class StagePointerZoomBridgeNSView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    var fittedPointSize: CGSize = .zero
    var oneToOneZoomScale: CGFloat = 1.0
    var minZoom: CGFloat = 0.25
    var maxZoom: CGFloat = 12.0

    var liveZoom: CGFloat = 1.0
    var livePan: CGSize = .zero
    var liveIsOneToOne: Bool = false

    var onZoomPanChanged: ((CGFloat, CGSize, Bool, Bool) -> Void)?
    var onFocus: (() -> Void)?
    var contextMenuBuilder: ((NSEvent, NSView) -> NSMenu?)?

    private var isPinching = false
    private var rawPinchLogZoom: Double = 0.0
    private var lastFitDetentSign: Int = 0
    private var lastOneToOneDetentSign: Int = 0
    private var isDragging = false
    private var dragStartPt: CGPoint = .zero
    private var dragStartPan: CGSize = .zero

    func syncExternal(
        fittedPointSize: CGSize,
        oneToOneZoomScale: CGFloat,
        minZoom: CGFloat,
        maxZoom: CGFloat,
        zoom: CGFloat,
        pan: CGSize,
        isOneToOne: Bool
    ) {
        self.fittedPointSize = fittedPointSize
        self.oneToOneZoomScale = oneToOneZoomScale
        self.minZoom = minZoom
        self.maxZoom = maxZoom
        if !isPinching && !isDragging {
            self.liveZoom = zoom
            self.livePan = pan
            self.liveIsOneToOne = isOneToOne
        }
    }

    private func clampedPan(_ raw: CGSize, forZoom z: CGFloat) -> CGSize {
        let vw = max(1.0, bounds.width)
        let vh = max(1.0, bounds.height)
        let baseW = fittedPointSize.width > 1.0 ? fittedPointSize.width : vw
        let baseH = fittedPointSize.height > 1.0 ? fittedPointSize.height : vh
        let visW = max(1.0, baseW * z)
        let visH = max(1.0, baseH * z)
        let maxX = max(0.0, (visW - vw) * 0.5)
        let maxY = max(0.0, (visH - vh) * 0.5)
        return CGSize(
            width: min(maxX, max(-maxX, raw.width)),
            height: min(maxY, max(-maxY, raw.height))
        )
    }

    private func applyMagneticDetent(rawZoom: Double) -> Double {
        let fitBand = 0.022
        let fitDiff = rawZoom - 1.0
        let fitSign = fitDiff > fitBand ? 1 : (fitDiff < -fitBand ? -1 : 0)
        if fitSign == 0 {
            if lastFitDetentSign != 0 {
                TroveHaptics.perform(.zoomDetent)
                lastFitDetentSign = 0
            }
            return 1.0 + fitDiff * 0.18
        }
        lastFitDetentSign = fitSign

        let one = Double(oneToOneZoomScale)
        if abs(one - 1.0) > 0.08 {
            let oneBand = one * 0.022
            let oneDiff = rawZoom - one
            let oneSign = oneDiff > oneBand ? 1 : (oneDiff < -oneBand ? -1 : 0)
            if oneSign == 0 {
                if lastOneToOneDetentSign != 0 {
                    TroveHaptics.perform(.zoomDetent)
                    lastOneToOneDetentSign = 0
                }
                return one + oneDiff * 0.18
            }
            lastOneToOneDetentSign = oneSign
        }
        return rawZoom
    }

    private func commitZoom(_ nextZ: CGFloat, anchor pt: CGPoint, animated: Bool, markOneToOne: Bool? = nil) {
        let clampedZ = min(maxZoom, max(minZoom, nextZ))
        let oldZ = max(0.001, liveZoom)
        let ratio = clampedZ / oldZ
        let cx = pt.x - bounds.width * 0.5
        let cy = pt.y - bounds.height * 0.5
        let rawPan = CGSize(
            width: cx - (cx - livePan.width) * ratio,
            height: cy - (cy - livePan.height) * ratio
        )
        let nextPan = clampedPan(rawPan, forZoom: clampedZ)
        let is1to1 = markOneToOne ?? (abs(clampedZ - oneToOneZoomScale) <= 0.02)
        liveZoom = clampedZ
        livePan = nextPan
        liveIsOneToOne = is1to1
        onZoomPanChanged?(clampedZ, nextPan, is1to1, animated)
    }

    override func magnify(with event: NSEvent) {
        onFocus?()
        let pt = convert(event.locationInWindow, from: nil)
        if event.phase == .began || !isPinching {
            isPinching = true
            rawPinchLogZoom = log(max(0.05, Double(liveZoom)))
            lastFitDetentSign = liveZoom > 1.022 ? 1 : (liveZoom < 0.978 ? -1 : 0)
            let one = Double(oneToOneZoomScale)
            lastOneToOneDetentSign = Double(liveZoom) > one * 1.022 ? 1 : (Double(liveZoom) < one * 0.978 ? -1 : 0)
        }
        let deltaLog = max(-0.35, min(0.35, Double(event.magnification)))
        if abs(deltaLog) > 1e-6 {
            rawPinchLogZoom = max(log(Double(minZoom)), min(log(Double(maxZoom)), rawPinchLogZoom + deltaLog))
            let targetZ = applyMagneticDetent(rawZoom: exp(rawPinchLogZoom))
            commitZoom(CGFloat(targetZ), anchor: pt, animated: false)
        }
        if event.phase == .ended || event.phase == .cancelled {
            isPinching = false
            if abs(liveZoom - 1.0) <= 0.035 {
                liveZoom = 1.0
                livePan = .zero
                liveIsOneToOne = false
                onZoomPanChanged?(1.0, .zero, false, true)
            }
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let mods = event.modifierFlags
        if mods.contains(.command) || mods.contains(.option) {
            onFocus?()
            let pt = convert(event.locationInWindow, from: nil)
            if !event.hasPreciseScrollingDeltas {
                guard abs(event.scrollingDeltaY) > 0.001 else { return }
                let step = CGFloat(pow(2.0, 1.0 / 3.0))
                let nextZ = event.scrollingDeltaY > 0 ? liveZoom * step : liveZoom / step
                commitZoom(nextZ, anchor: pt, animated: true)
            } else {
                let deltaLog = max(-0.25, min(0.25, Double(event.scrollingDeltaY) * 0.0085))
                if abs(deltaLog) > 1e-6 {
                    let nextZ = applyMagneticDetent(rawZoom: Double(liveZoom) * exp(deltaLog))
                    commitZoom(CGFloat(nextZ), anchor: pt, animated: false)
                }
                if event.phase == .ended || event.momentumPhase == .ended {
                    if abs(liveZoom - 1.0) <= 0.035 {
                        liveZoom = 1.0
                        livePan = .zero
                        liveIsOneToOne = false
                        onZoomPanChanged?(1.0, .zero, false, true)
                    }
                }
            }
            return
        }

        if liveZoom > 1.01 {
            let raw = CGSize(
                width: livePan.width + event.scrollingDeltaX,
                height: livePan.height + event.scrollingDeltaY
            )
            let nextPan = clampedPan(raw, forZoom: liveZoom)
            if nextPan != livePan {
                livePan = nextPan
                onZoomPanChanged?(liveZoom, nextPan, liveIsOneToOne, false)
            }
            return
        }
        super.scrollWheel(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuBuilder?(event, self)
    }

    override func rightMouseDown(with event: NSEvent) {
        onFocus?()
        super.rightMouseDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        onFocus?()
        let coreMods = event.modifierFlags.intersection([.control, .command, .option, .shift])
        if coreMods == .control && event.clickCount == 1 {
            if let contextMenu = menu(for: event) {
                NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
            }
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2 {
            if liveIsOneToOne || liveZoom > 1.04 {
                liveZoom = 1.0
                livePan = .zero
                liveIsOneToOne = false
                onZoomPanChanged?(1.0, .zero, false, true)
            } else {
                let targetZ: CGFloat = (oneToOneZoomScale > 1.15)
                    ? min(maxZoom, oneToOneZoomScale)
                    : min(maxZoom, max(2.0, oneToOneZoomScale))
                commitZoom(targetZ, anchor: pt, animated: true, markOneToOne: abs(targetZ - oneToOneZoomScale) <= 0.02)
            }
            return
        }
        if liveZoom > 1.01 {
            isDragging = true
            dragStartPt = pt
            dragStartPan = livePan
        } else {
            isDragging = false
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging, liveZoom > 1.01 else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let raw = CGSize(
            width: dragStartPan.width + (pt.x - dragStartPt.x),
            height: dragStartPan.height + (pt.y - dragStartPt.y)
        )
        let nextPan = clampedPan(raw, forZoom: liveZoom)
        livePan = nextPan
        onZoomPanChanged?(liveZoom, nextPan, liveIsOneToOne, false)
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
    }
}

struct StagePointerZoomBridgeView: NSViewRepresentable {
    let fittedPointSize: CGSize
    let oneToOneZoomScale: CGFloat
    let minZoom: CGFloat
    let maxZoom: CGFloat
    let zoom: CGFloat
    let pan: CGSize
    let isOneToOne: Bool
    var onFocus: (() -> Void)? = nil
    var contextMenuBuilder: ((NSEvent, NSView) -> NSMenu?)? = nil
    let onZoomPanChanged: (CGFloat, CGSize, Bool, Bool) -> Void

    func makeNSView(context: Context) -> StagePointerZoomBridgeNSView {
        let v = StagePointerZoomBridgeNSView()
        v.onFocus = onFocus
        v.contextMenuBuilder = contextMenuBuilder
        v.onZoomPanChanged = onZoomPanChanged
        v.syncExternal(
            fittedPointSize: fittedPointSize,
            oneToOneZoomScale: oneToOneZoomScale,
            minZoom: minZoom,
            maxZoom: maxZoom,
            zoom: zoom,
            pan: pan,
            isOneToOne: isOneToOne
        )
        return v
    }

    func updateNSView(_ nsView: StagePointerZoomBridgeNSView, context: Context) {
        nsView.onFocus = onFocus
        nsView.contextMenuBuilder = contextMenuBuilder
        nsView.onZoomPanChanged = onZoomPanChanged
        nsView.syncExternal(
            fittedPointSize: fittedPointSize,
            oneToOneZoomScale: oneToOneZoomScale,
            minZoom: minZoom,
            maxZoom: maxZoom,
            zoom: zoom,
            pan: pan,
            isOneToOne: isOneToOne
        )
    }
}

struct LightboxAnimatedImageView: View {
    let path: String
    @ObservedObject var controller: LightboxAnimatedController
    @Binding var zoomScale: CGFloat
    @Binding var baseZoomScale: CGFloat
    @Binding var panOffset: CGSize
    @Binding var dragStartOffset: CGSize
    @Binding var isOneToOneMode: Bool
    let rotationDegrees: Double
    let showCheckerboard: Bool
    let backingScaleFactor: CGFloat
    var contextMenuBuilder: ((NSEvent, NSView) -> NSMenu?)? = nil
    let onViewportMetricsChanged: (CGSize, CGSize) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var copiedFrameFeedback: Bool = false

    var body: some View {
        VStack(spacing: 10) {
            GeometryReader { geo in
                let pixelSize = controller.pixelSize
                let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
                    imagePixelSize: pixelSize,
                    viewportSize: geo.size,
                    backingScaleFactor: backingScaleFactor,
                    rotationDegrees: rotationDegrees
                )
                let minZoom = min(0.25, max(0.1, metrics.oneToOneZoomScale * 0.5))
                let maxZoom = max(10.0, metrics.oneToOneZoomScale * 4.0)

                ZStack {
                    if let frameImg = controller.currentFrameImage {
                        let drawW = max(1, metrics.unrotatedFittedPointSize.width * zoomScale)
                        let drawH = max(1, metrics.unrotatedFittedPointSize.height * zoomScale)

                        Image(nsImage: frameImg)
                            .resizable()
                            .interpolation(isOneToOneMode ? .none : .high)
                            .frame(width: drawW, height: drawH)
                            .background {
                                if showCheckerboard {
                                    LightboxCheckerboardPattern()
                                }
                            }
                            .rotationEffect(.degrees(rotationDegrees))
                            .offset(panOffset)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()

                        StagePointerZoomBridgeView(
                            fittedPointSize: metrics.fittedPointSize,
                            oneToOneZoomScale: metrics.oneToOneZoomScale,
                            minZoom: minZoom,
                            maxZoom: maxZoom,
                            zoom: zoomScale,
                            pan: panOffset,
                            isOneToOne: isOneToOneMode,
                            contextMenuBuilder: contextMenuBuilder
                        ) { nextZ, nextPan, nextOneToOne, animated in
                            let apply = {
                                zoomScale = nextZ
                                baseZoomScale = nextZ
                                panOffset = nextPan
                                dragStartOffset = nextPan
                                isOneToOneMode = nextOneToOne
                            }
                            if animated && !reduceMotion {
                                withAnimation(.spring(duration: 0.24, bounce: 0.0)) {
                                    apply()
                                }
                            } else {
                                apply()
                            }
                        }
                        .frame(width: geo.size.width, height: geo.size.height)
                    } else if controller.isLoading {
                        ProgressView()
                            .controlSize(.large)
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: "play.square.stack")
                                .font(.system(size: 44))
                                .foregroundStyle(.secondary)
                            Text(controller.loadError ?? TroveL10n.t("animated.preview_failed", fallback: "无法预览动图"))
                                .font(.callout)
                                .foregroundStyle(.primary)
                        }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .onAppear {
                    onViewportMetricsChanged(geo.size, pixelSize)
                }
                .troveOnChange(of: geo.size) { _, newSize in
                    onViewportMetricsChanged(newSize, pixelSize)
                }
                .troveOnChange(of: controller.pixelSize) { _, newPx in
                    onViewportMetricsChanged(geo.size, newPx)
                }
            }

            if controller.totalFrameCount > 0 {
                animatedControlBar
            }
        }
        .onAppear {
            controller.load(path: path)
        }
        .troveOnChange(of: path) { _, nextPath in
            controller.load(path: nextPath)
        }
        .onDisappear {
            controller.teardown()
        }
    }

    @ViewBuilder
    private var animatedControlBar: some View {
        ViewThatFits(in: .horizontal) {
            animatedControlRow
            ScrollView(.horizontal, showsIndicators: false) {
                animatedControlRow
            }
        }
        .frame(height: 40)
        .troveDarkStageGlassPill(interactive: false)
    }

    private var animatedControlRow: some View {
        let count = controller.totalFrameCount
        let playbackTitle = controller.isPlaying
            ? TroveL10n.t("animated.pause", fallback: "暂停动图")
            : TroveL10n.t("animated.play", fallback: "播放动图")
        let delayMs = Int((controller.currentFrameDuration * 1000.0).rounded())

        return HStack(spacing: 8) {
            TroveGlassIconButton(
                systemImage: controller.isPlaying ? "pause.fill" : "play.fill",
                size: 28,
                iconSize: 12.5,
                iconWeight: .semibold,
                isCircular: true,
                darkStage: true
            ) {
                controller.togglePlayPause()
            }
            .help(playbackTitle + " (Space)")
            .accessibilityLabel(playbackTitle)

            TroveGlassIconButton(
                systemImage: "backward.frame.fill",
                size: 26,
                iconSize: 12,
                isCircular: true,
                darkStage: true
            ) {
                controller.stepFrame(-1)
            }
            .help(TroveL10n.t("video.transport.step_back_1", fallback: "上一帧 (,)"))
            .accessibilityLabel(TroveL10n.t("motion.seq.prev_frame", fallback: "上一帧"))

            TroveGlassIconButton(
                systemImage: "forward.frame.fill",
                size: 26,
                iconSize: 12,
                isCircular: true,
                darkStage: true
            ) {
                controller.stepFrame(1)
            }
            .help(TroveL10n.t("video.transport.step_fwd_1", fallback: "下一帧 (.)"))
            .accessibilityLabel(TroveL10n.t("motion.seq.next_frame", fallback: "下一帧"))

            if count > 1 {
                Slider(
                    value: Binding(
                        get: { Double(controller.currentFrameIndex) },
                        set: { controller.seek(toFrame: Int($0.rounded())) }
                    ),
                    in: 0...Double(count - 1),
                    step: 1
                )
                .controlSize(.small)
                .frame(width: 180)
            }

            Text("\(controller.currentFrameIndex + 1) / \(count)")
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 52, alignment: .trailing)

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            Text("\(delayMs) ms")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            // Playback speed picker (0.25× / 0.5× / 1× / 2×)
            Menu {
                ForEach([0.25, 0.5, 1.0, 2.0], id: \.self) { spd in
                    Button {
                        controller.playbackSpeed = spd
                    } label: {
                        HStack {
                            Text(Self.speedLabel(spd))
                            if abs(controller.playbackSpeed - spd) < 0.01 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text(Self.speedLabel(controller.playbackSpeed))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.10), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(TroveL10n.t("animated.speed_help", fallback: "切换动图播放倍速"))

            // Copy current frame to pasteboard
            Button {
                if controller.copyCurrentFrameToPasteboard() {
                    copiedFrameFeedback = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        copiedFrameFeedback = false
                    }
                }
            } label: {
                Label(
                    copiedFrameFeedback
                        ? TroveL10n.t("common.copied", fallback: "已复制")
                        : TroveL10n.t("animated.copy_frame", fallback: "复制当前帧"),
                    systemImage: copiedFrameFeedback ? "checkmark" : "doc.on.doc"
                )
                .font(.caption2.weight(.medium))
                .foregroundStyle(copiedFrameFeedback ? .green : .primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(Color.white.opacity(0.10), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(controller.currentFrameImage == nil)
            .help(TroveL10n.t("animated.copy_frame_help", fallback: "将当前帧图像复制到剪贴板"))

            if controller.isSubsampled {
                Text(TroveL10n.t("animated.subsampled", fallback: "内存保护缩放"))
                    .font(.caption2)
                    .foregroundStyle(.orange.opacity(0.9))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 12)
    }

    private static func speedLabel(_ speed: Double) -> String {
        if abs(speed - 0.25) < 0.01 { return "0.25×" }
        if abs(speed - 0.5) < 0.01 { return "0.5×" }
        if abs(speed - 2.0) < 0.01 { return "2×" }
        return "1×"
    }
}

// MARK: - 3. PDF Multi-Page Browser (PDFKit + ⌘F Search + Outline Sidebar + 2-Up Spread)

enum LightboxPDFDisplayMode: String, CaseIterable, Sendable {
    case singleContinuous
    case singlePage
    case twoUpContinuous

    var label: String {
        switch self {
        case .singleContinuous: return TroveL10n.t("pdf.layout.continuous", fallback: "单页连续")
        case .singlePage: return TroveL10n.t("book.spread_one_up", fallback: "单页视图")
        case .twoUpContinuous: return TroveL10n.t("book.spread_two_up", fallback: "双页跨页")
        }
    }

    var sfSymbol: String {
        switch self {
        case .singleContinuous: return "rectangle.grid.1x2"
        case .singlePage: return "doc"
        case .twoUpContinuous: return "book.pages"
        }
    }
}

enum LightboxPDFSidebarMode: String, Equatable, Sendable {
    case none
    case thumbnails
    case outline
}

struct PDFOutlineNodeItem: Identifiable, @unchecked Sendable {
    let id: Int
    let label: String
    let depth: Int
    let pageNumber: Int?
    let destination: PDFDestination?
    let action: PDFAction?
}

@MainActor
final class LightboxPDFController: ObservableObject {
    @Published var currentPageNumber: Int = 1
    @Published var pageCount: Int = 0
    @Published var isContinuous: Bool = true
    @Published var displayMode: LightboxPDFDisplayMode = .singleContinuous
    @Published var sidebarMode: LightboxPDFSidebarMode = .none
    @Published var showThumbnails: Bool = false
    @Published var outlineItems: [PDFOutlineNodeItem] = []
    @Published var scalePercent: Int = 100
    @Published var hasTextSelection: Bool = false
    @Published var isLoading: Bool = false
    @Published var loadFailed: Bool = false

    // ⌘F In-Page Search State
    @Published var showSearchBar: Bool = false
    @Published var searchQuery: String = ""
    @Published var searchMatchCount: Int = 0
    @Published var currentMatchIndex: Int = 0

    weak var pdfView: PDFView?
    weak var thumbnailView: PDFThumbnailView?

    private var currentURL: URL? = nil
    private var failedURL: URL? = nil
    private var loadTask: Task<Void, Never>? = nil
    private var observers: [NSObjectProtocol] = []
    private var searchMatches: [PDFSelection] = []

    func shouldLoad(url: URL) -> Bool {
        if currentURL == url && (pdfView?.document != nil || isLoading || failedURL == url) {
            return false
        }
        return true
    }

    func attach(pdfView: PDFView, thumbnailView: PDFThumbnailView) {
        self.pdfView = pdfView
        self.thumbnailView = thumbnailView
        thumbnailView.pdfView = pdfView
        removeObservers()

        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .PDFViewPageChanged, object: pdfView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncFromPDFView() }
        })
        observers.append(nc.addObserver(forName: .PDFViewScaleChanged, object: pdfView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncFromPDFView() }
        })
        observers.append(nc.addObserver(forName: .PDFViewSelectionChanged, object: pdfView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncFromPDFView() }
        })
        syncFromPDFView()
    }

    func load(url: URL) {
        guard shouldLoad(url: url) else { return }
        loadTask?.cancel()
        currentURL = url
        failedURL = nil
        // The toolbar already refers to the new file. The previous PDF must no longer
        // be visible, searchable or selectable while the new one opens.
        pdfView?.document = nil
        isLoading = true
        loadFailed = false
        pageCount = 0
        currentPageNumber = 1
        hasTextSelection = false
        outlineItems = []
        clearSearch()

        loadTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else { return }
            let doc = ICloudPlatformService.isDataless(path: url.path) ? nil : PDFDocument(url: url)
            guard !Task.isCancelled else { return }
            let flatOutline = doc.map { Self.flattenOutline(doc: $0) } ?? []
            await MainActor.run { [weak self] in
                guard !Task.isCancelled, let self, self.currentURL == url else { return }
                self.isLoading = false
                if let doc {
                    self.failedURL = nil
                    self.pdfView?.document = doc
                    self.applyDisplayModeToView()
                    self.pdfView?.autoScales = true
                    self.pageCount = doc.pageCount
                    self.currentPageNumber = doc.pageCount > 0 ? 1 : 0
                    self.outlineItems = flatOutline
                    self.syncFromPDFView()
                } else {
                    self.failedURL = url
                    self.loadFailed = true
                }
            }
        }
    }

    nonisolated private static func flattenOutline(doc: PDFDocument) -> [PDFOutlineNodeItem] {
        guard let root = doc.outlineRoot, root.numberOfChildren > 0 else { return [] }
        var out: [PDFOutlineNodeItem] = []
        var nextId = 0

        func walk(_ node: PDFOutline, depth: Int) {
            guard out.count < 500 else { return }
            let count = node.numberOfChildren
            for i in 0..<count {
                guard let child = node.child(at: i) else { continue }
                let label = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !label.isEmpty {
                    let pageIdx: Int? = {
                        if let page = child.destination?.page {
                            let idx = doc.index(for: page)
                            return idx >= 0 && idx < doc.pageCount ? (idx + 1) : nil
                        }
                        if let goAction = child.action as? PDFActionGoTo, let page = goAction.destination.page {
                            let idx = doc.index(for: page)
                            return idx >= 0 && idx < doc.pageCount ? (idx + 1) : nil
                        }
                        return nil
                    }()
                    out.append(PDFOutlineNodeItem(
                        id: nextId,
                        label: label,
                        depth: min(depth, 5),
                        pageNumber: pageIdx,
                        destination: child.destination,
                        action: child.action
                    ))
                    nextId += 1
                }
                if child.numberOfChildren > 0 && depth < 5 {
                    walk(child, depth: depth + 1)
                }
            }
        }

        walk(root, depth: 0)
        return out
    }

    func syncFromPDFView() {
        guard let pv = pdfView else { return }
        if let doc = pv.document {
            pageCount = doc.pageCount
            if let page = pv.currentPage {
                currentPageNumber = doc.index(for: page) + 1
            } else {
                currentPageNumber = doc.pageCount > 0 ? 1 : 0
            }
        }
        scalePercent = max(10, Int((pv.scaleFactor * 100.0).rounded()))
        let selStr = pv.currentSelection?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        hasTextSelection = !selStr.isEmpty
    }

    func goToPage(_ oneBased: Int) {
        guard let pv = pdfView, let doc = pv.document, doc.pageCount > 0 else { return }
        let idx = max(0, min(doc.pageCount - 1, oneBased - 1))
        if let page = doc.page(at: idx) {
            pv.go(to: page)
            syncFromPDFView()
        }
    }

    func goToOutlineItem(_ item: PDFOutlineNodeItem) {
        guard let pv = pdfView else { return }
        if let dest = item.destination {
            pv.go(to: dest)
            syncFromPDFView()
        } else if let action = item.action {
            pv.perform(action)
            syncFromPDFView()
        } else if let pn = item.pageNumber {
            goToPage(pn)
        }
    }

    func previousPage() {
        guard let pv = pdfView, pv.canGoToPreviousPage else { return }
        pv.goToPreviousPage(nil)
        syncFromPDFView()
    }

    func nextPage() {
        guard let pv = pdfView, pv.canGoToNextPage else { return }
        pv.goToNextPage(nil)
        syncFromPDFView()
    }

    func zoomIn() {
        guard let pv = pdfView else { return }
        pv.autoScales = false
        pv.zoomIn(nil)
        syncFromPDFView()
    }

    func zoomOut() {
        guard let pv = pdfView else { return }
        pv.autoScales = false
        pv.zoomOut(nil)
        syncFromPDFView()
    }

    func zoomToFit() {
        guard let pv = pdfView else { return }
        pv.autoScales = true
        syncFromPDFView()
    }

    func setDisplayMode(_ mode: LightboxPDFDisplayMode) {
        displayMode = mode
        isContinuous = (mode != .singlePage)
        applyDisplayModeToView()
    }

    func cycleDisplayMode() {
        let all = LightboxPDFDisplayMode.allCases
        let idx = all.firstIndex(of: displayMode) ?? 0
        setDisplayMode(all[(idx + 1) % all.count])
    }

    func toggleDisplayMode() {
        cycleDisplayMode()
    }

    private func applyDisplayModeToView() {
        guard let pv = pdfView else { return }
        switch displayMode {
        case .singleContinuous:
            pv.displayMode = .singlePageContinuous
            pv.displaysAsBook = false
        case .singlePage:
            pv.displayMode = .singlePage
            pv.displaysAsBook = false
        case .twoUpContinuous:
            pv.displayMode = .twoUpContinuous
            pv.displaysAsBook = true
        }
    }

    func toggleThumbnails() {
        if sidebarMode == .thumbnails {
            sidebarMode = .none
        } else {
            sidebarMode = .thumbnails
        }
        showThumbnails = (sidebarMode == .thumbnails)
    }

    func toggleOutlineSidebar() {
        if sidebarMode == .outline {
            sidebarMode = .none
        } else {
            sidebarMode = .outline
        }
        showThumbnails = (sidebarMode == .thumbnails)
    }

    // MARK: - ⌘F In-Page Text Search

    func toggleSearchBar() {
        showSearchBar.toggle()
        if !showSearchBar {
            clearSearch()
        }
    }

    func performSearch(_ rawQuery: String) {
        searchQuery = rawQuery
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let pv = pdfView, let doc = pv.document else {
            searchMatches = []
            searchMatchCount = 0
            currentMatchIndex = 0
            pdfView?.highlightedSelections = nil
            return
        }
        let matches = doc.findString(q, withOptions: [.caseInsensitive])
        searchMatches = matches
        searchMatchCount = matches.count
        currentMatchIndex = 0
        pv.highlightedSelections = matches.isEmpty ? nil : matches
        if let first = matches.first {
            pv.setCurrentSelection(first, animate: true)
            pv.go(to: first)
            syncFromPDFView()
        }
    }

    func nextSearchMatch() {
        guard !searchMatches.isEmpty, let pv = pdfView else { return }
        currentMatchIndex = (currentMatchIndex + 1) % searchMatches.count
        let sel = searchMatches[currentMatchIndex]
        pv.setCurrentSelection(sel, animate: true)
        pv.go(to: sel)
        syncFromPDFView()
    }

    func previousSearchMatch() {
        guard !searchMatches.isEmpty, let pv = pdfView else { return }
        currentMatchIndex = ((currentMatchIndex - 1) % searchMatches.count + searchMatches.count) % searchMatches.count
        let sel = searchMatches[currentMatchIndex]
        pv.setCurrentSelection(sel, animate: true)
        pv.go(to: sel)
        syncFromPDFView()
    }

    func clearSearch() {
        searchQuery = ""
        searchMatches = []
        searchMatchCount = 0
        currentMatchIndex = 0
        pdfView?.highlightedSelections = nil
    }

    func copySelectedText() {
        pdfView?.copy(nil)
    }

    func teardown() {
        loadTask?.cancel()
        loadTask = nil
        removeObservers()
        clearSearch()
        pdfView?.document = nil
        currentURL = nil
        failedURL = nil
        isLoading = false
        loadFailed = false
    }

    private func removeObservers() {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        observers.removeAll()
    }
}

private final class LightboxPDFHostContainerView: NSView {
    let thumbnailView = PDFThumbnailView()
    let pdfView = PDFView()
    private var thumbWidthConstraint: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(white: 0.11, alpha: 1.0).cgColor

        thumbnailView.translatesAutoresizingMaskIntoConstraints = false
        thumbnailView.thumbnailSize = NSSize(width: 92, height: 120)
        thumbnailView.backgroundColor = NSColor(white: 0.08, alpha: 0.96)
        thumbnailView.focusRingType = .none
        thumbnailView.isHidden = true

        pdfView.translatesAutoresizingMaskIntoConstraints = false
        pdfView.autoScales = true
        pdfView.displaysPageBreaks = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.backgroundColor = NSColor(white: 0.12, alpha: 1.0)
        pdfView.focusRingType = .none
        self.focusRingType = .none

        addSubview(thumbnailView)
        addSubview(pdfView)

        let tw = thumbnailView.widthAnchor.constraint(equalToConstant: 0)
        thumbWidthConstraint = tw

        NSLayoutConstraint.activate([
            thumbnailView.leadingAnchor.constraint(equalTo: leadingAnchor),
            thumbnailView.topAnchor.constraint(equalTo: topAnchor),
            thumbnailView.bottomAnchor.constraint(equalTo: bottomAnchor),
            tw,

            pdfView.leadingAnchor.constraint(equalTo: thumbnailView.trailingAnchor),
            pdfView.trailingAnchor.constraint(equalTo: trailingAnchor),
            pdfView.topAnchor.constraint(equalTo: topAnchor),
            pdfView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setShowThumbnails(_ show: Bool) {
        thumbnailView.isHidden = !show
        thumbWidthConstraint?.constant = show ? 132 : 0
        needsLayout = true
    }

    func applyAppearance(isDark: Bool) {
        layer?.backgroundColor = NSColor(white: isDark ? 0.11 : 0.90, alpha: 1.0).cgColor
        thumbnailView.backgroundColor = NSColor(white: isDark ? 0.08 : 0.93, alpha: 0.96)
        pdfView.backgroundColor = NSColor(white: isDark ? 0.12 : 0.89, alpha: 1.0)
    }
}

private struct LightboxPDFHostView: NSViewRepresentable {
    let url: URL
    let isDarkStage: Bool
    @ObservedObject var controller: LightboxPDFController

    func makeNSView(context: Context) -> LightboxPDFHostContainerView {
        let container = LightboxPDFHostContainerView(frame: .zero)
        container.applyAppearance(isDark: isDarkStage)
        controller.attach(pdfView: container.pdfView, thumbnailView: container.thumbnailView)
        controller.load(url: url)
        return container
    }

    func updateNSView(_ nsView: LightboxPDFHostContainerView, context: Context) {
        nsView.applyAppearance(isDark: isDarkStage)
        nsView.setShowThumbnails(controller.sidebarMode == .thumbnails)
        if controller.shouldLoad(url: url) {
            controller.load(url: url)
        }
    }

    static func dismantleNSView(_ nsView: LightboxPDFHostContainerView, coordinator: ()) {
        nsView.pdfView.document = nil
    }
}

struct LightboxPDFViewer: View {
    let url: URL
    @StateObject private var controller = LightboxPDFController()
    @ViewState private var showJumpPopover: Bool = false
    @ViewState private var jumpDraft: String = ""

    var body: some View {
        LightboxPDFViewerBody(
            url: url,
            controller: controller,
            showJumpPopover: $showJumpPopover,
            jumpDraft: $jumpDraft
        )
    }
}

private struct LightboxPDFViewerBody: View {
    let url: URL
    @ObservedObject var controller: LightboxPDFController
    @Binding var showJumpPopover: Bool
    @Binding var jumpDraft: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = (colorScheme == .dark)
        VStack(spacing: 10) {
            ZStack(alignment: .topTrailing) {
                HStack(spacing: 0) {
                    if controller.sidebarMode == .outline {
                        pdfOutlineSidebar
                    }
                    LightboxPDFHostView(url: url, isDarkStage: isDark, controller: controller)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.75)
                )

                // Floating ⌘F In-Page Search Bar
                if controller.showSearchBar {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        TextField(
                            TroveL10n.t("pdf.search.placeholder", fallback: "页内搜索…"),
                            text: Binding(
                                get: { controller.searchQuery },
                                set: { controller.performSearch($0) }
                            )
                        )
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .frame(width: 170)
                        .onSubmit {
                            controller.nextSearchMatch()
                        }
                        .troveOnKeyPress(.escape) {
                            if controller.showSearchBar {
                                controller.showSearchBar = false
                                controller.clearSearch()
                                return .handled
                            }
                            return .ignored
                        }

                        if !controller.searchQuery.isEmpty {
                            Text(controller.searchMatchCount > 0
                                 ? "\(controller.currentMatchIndex + 1)/\(controller.searchMatchCount)"
                                 : "0/0")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 34)
                        }

                        TroveGlassIconButton(
                            systemImage: "chevron.up",
                            size: 22,
                            iconSize: 10.5,
                            isCircular: true,
                            isDisabled: controller.searchMatchCount == 0,
                            darkStage: true,
                            accessibilityTitle: TroveL10n.t("pdf.search.previous", fallback: "上一个匹配项")
                        ) {
                            controller.previousSearchMatch()
                        }

                        TroveGlassIconButton(
                            systemImage: "chevron.down",
                            size: 22,
                            iconSize: 10.5,
                            isCircular: true,
                            isDisabled: controller.searchMatchCount == 0,
                            darkStage: true,
                            accessibilityTitle: TroveL10n.t("pdf.search.next", fallback: "下一个匹配项")
                        ) {
                            controller.nextSearchMatch()
                        }

                        TroveGlassIconButton(
                            systemImage: "xmark",
                            size: 20,
                            iconSize: 10,
                            isCircular: true,
                            darkStage: true,
                            accessibilityTitle: TroveL10n.t("common.close", fallback: "关闭")
                        ) {
                            controller.toggleSearchBar()
                        }
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .troveDarkStageGlassPill(interactive: false)
                    .padding(12)
                }

                if controller.isLoading {
                    ProgressView(TroveL10n.t("pdf.loading", fallback: "正在加载 PDF…"))
                        .controlSize(.regular)
                        .foregroundStyle(.primary)
                        .padding(16)
                        .troveDarkStageGlassCard(cornerRadius: 14)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if controller.loadFailed {
                    VStack(spacing: 10) {
                        Image(systemName: "doc.richtext")
                            .font(.system(size: 44))
                            .foregroundStyle(.secondary)
                        Text(TroveL10n.t("book.pdf.parse_failed", fallback: "无法打开或解析 PDF 文档"))
                            .foregroundStyle(.primary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            // Floating Liquid Glass PDF Toolbar
            ViewThatFits(in: .horizontal) {
                pdfToolbarRow
                ScrollView(.horizontal, showsIndicators: false) {
                    pdfToolbarRow
                }
            }
            .frame(height: 40)
            .troveDarkStageGlassPill(interactive: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveLightboxEscapePressed)) { note in
            if controller.showSearchBar {
                controller.showSearchBar = false
                controller.clearSearch()
                if let box = note.object as? LightboxEscapeConsumeBox {
                    box.consumed = true
                }
            }
        }
        .onDisappear {
            controller.teardown()
        }
    }

    private var pdfToolbarRow: some View {
        HStack(spacing: 6) {
            TroveGlassIconButton(
                systemImage: "sidebar.left",
                size: 28,
                iconSize: 12.5,
                isCircular: true,
                isActive: controller.sidebarMode == .thumbnails,
                darkStage: true
            ) {
                controller.toggleThumbnails()
            }
            .help(TroveL10n.t("pdf.thumbnails.toggle", fallback: "显示/隐藏左侧缩略图页栏"))
            .accessibilityLabel(TroveL10n.t("pdf.thumbnails.title", fallback: "缩略图页栏"))

            TroveGlassIconButton(
                systemImage: "list.bullet.indent",
                size: 28,
                iconSize: 12.5,
                isCircular: true,
                isActive: controller.sidebarMode == .outline,
                isDisabled: controller.outlineItems.isEmpty,
                darkStage: true
            ) {
                controller.toggleOutlineSidebar()
            }
            .help(controller.outlineItems.isEmpty
                ? TroveL10n.t("pdf.outline.empty", fallback: "该 PDF 无目录大纲")
                : TroveL10n.t("pdf.outline.toggle", fallback: "显示/隐藏目录大纲侧栏"))
            .accessibilityLabel(TroveL10n.t("pdf.outline.title", fallback: "目录大纲"))

            TroveGlassIconButton(
                systemImage: controller.displayMode.sfSymbol,
                size: 28,
                iconSize: 12.5,
                isCircular: true,
                isActive: controller.displayMode == .twoUpContinuous,
                darkStage: true
            ) {
                controller.cycleDisplayMode()
            }
            .help(TroveL10n.f("pdf.layout.help", fallback: "当前布局为%@，点按切换页面布局", controller.displayMode.label))
            .accessibilityLabel(TroveL10n.t("pdf.layout.toggle", fallback: "切换 PDF 页面布局"))
            .accessibilityValue(controller.displayMode.label)

            TroveGlassIconButton(
                systemImage: "magnifyingglass",
                size: 28,
                iconSize: 12.5,
                isCircular: true,
                isActive: controller.showSearchBar,
                darkStage: true
            ) {
                controller.toggleSearchBar()
            }
            .keyboardShortcut("f", modifiers: .command)
            .help(TroveL10n.t("pdf.search.title", fallback: "页内搜索") + " (⌘F)")
            .accessibilityLabel(TroveL10n.t("pdf.search.title", fallback: "页内搜索"))

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            TroveGlassIconButton(
                systemImage: "chevron.up",
                size: 26,
                iconSize: 11.5,
                isCircular: true,
                isDisabled: controller.currentPageNumber <= 1,
                darkStage: true
            ) {
                controller.previousPage()
            }
            .help(TroveL10n.t("book.prev_page", fallback: "上一页"))
            .accessibilityLabel(TroveL10n.t("book.prev_page", fallback: "上一页"))

            Button {
                jumpDraft = "\(controller.currentPageNumber)"
                showJumpPopover.toggle()
            } label: {
                Text("\(controller.currentPageNumber) / \(max(1, controller.pageCount))")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .disabled(controller.pageCount <= 0)
            .help(TroveL10n.t("pdf.jump.help", fallback: "点按跳转到指定页码"))
            .accessibilityLabel(TroveL10n.t("pdf.jump.page", fallback: "页码"))
            .accessibilityValue("\(controller.currentPageNumber) / \(controller.pageCount)")
            .popover(isPresented: $showJumpPopover, arrowEdge: .top) {
                HStack(spacing: 8) {
                    Text(TroveL10n.t("pdf.jump.prompt", fallback: "跳转至第"))
                        .font(.caption)
                    TroveGlassTextField(
                        placeholder: TroveL10n.t("pdf.jump.page", fallback: "页码"),
                        text: $jumpDraft,
                        font: .caption.monospacedDigit(),
                        autoFocusOnAppear: true,
                        paddingH: 7,
                        paddingV: 4,
                        onSubmit: { commitPageJump() }
                    )
                    .frame(width: 66)
                    Text(TroveL10n.f("pdf.jump.total", fallback: "/ %d 页", controller.pageCount))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    TroveGlassPillButton(title: TroveL10n.t("pdf.jump.go", fallback: "跳转"), style: .accent, compact: true) {
                        commitPageJump()
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
                .padding(12)
                .troveGlassPanel(edge: .floating)
            }

            TroveGlassIconButton(
                systemImage: "chevron.down",
                size: 26,
                iconSize: 11.5,
                isCircular: true,
                isDisabled: controller.currentPageNumber >= controller.pageCount,
                darkStage: true
            ) {
                controller.nextPage()
            }
            .help(TroveL10n.t("book.next_page", fallback: "下一页"))
            .accessibilityLabel(TroveL10n.t("book.next_page", fallback: "下一页"))

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            TroveGlassIconButton(
                systemImage: "minus.magnifyingglass",
                size: 26,
                iconSize: 12,
                isCircular: true,
                darkStage: true
            ) {
                controller.zoomOut()
            }
            .help(TroveL10n.t("common.zoom_out", fallback: "缩小"))
            .accessibilityLabel(TroveL10n.t("common.zoom_out", fallback: "缩小"))

            Button {
                controller.zoomToFit()
            } label: {
                Text("\(controller.scalePercent)%")
                    .font(.caption.monospacedDigit())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 44)
                    .frame(height: 24)
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .help(TroveL10n.t("lightbox.ctx.fit_window", fallback: "适应窗口"))
            .accessibilityLabel(TroveL10n.t("lightbox.ctx.fit_window", fallback: "适应窗口"))
            .accessibilityValue("\(controller.scalePercent)%")

            TroveGlassIconButton(
                systemImage: "plus.magnifyingglass",
                size: 26,
                iconSize: 12,
                isCircular: true,
                darkStage: true
            ) {
                controller.zoomIn()
            }
            .help(TroveL10n.t("common.zoom_in", fallback: "放大"))
            .accessibilityLabel(TroveL10n.t("common.zoom_in", fallback: "放大"))

            if controller.hasTextSelection {
                Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
                TroveGlassPillButton(
                    title: TroveL10n.t("common.copy", fallback: "复制"),
                    systemImage: "doc.on.doc",
                    style: .accent,
                    compact: true
                ) {
                    controller.copySelectedText()
                }
                .fixedSize(horizontal: true, vertical: false)
                .help(TroveL10n.t("pdf.copy.help", fallback: "复制 PDF 选中文本 (⌘C)"))
            }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 12)
    }

    private var pdfOutlineSidebar: some View {
        let isDark = (colorScheme == .dark)
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(TroveL10n.t("pdf.outline.title", fallback: "目录大纲"), systemImage: "list.bullet.indent")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Text("\(controller.outlineItems.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider().overlay(TroveGlassTokens.stageDivider)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(controller.outlineItems) { item in
                        Button {
                            controller.goToOutlineItem(item)
                        } label: {
                            HStack(spacing: 6) {
                                Text(item.label)
                                    .font(.caption)
                                    .foregroundStyle(
                                        item.pageNumber == controller.currentPageNumber
                                            ? Color.accentColor
                                            : Color.primary
                                    )
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 4)
                                if let pn = item.pageNumber {
                                    Text("\(pn)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.leading, CGFloat(8 + item.depth * 12))
                            .padding(.trailing, 10)
                            .padding(.vertical, 5)
                            .background(
                                item.pageNumber == controller.currentPageNumber
                                    ? Color.accentColor.opacity(0.16)
                                    : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 4)
            }
        }
        .frame(width: 224)
        .background(.ultraThinMaterial)
        .background(isDark ? Color(white: 0.08, opacity: 0.72) : Color.white.opacity(0.45))
        .overlay(alignment: .trailing) {
            Rectangle().fill(TroveGlassTokens.darkStageBorder).frame(width: 0.6)
        }
    }

    private func commitPageJump() {
        if let n = Int(jumpDraft.trimmingCharacters(in: .whitespacesAndNewlines)) {
            controller.goToPage(n)
        }
        showJumpPopover = false
    }
}

// MARK: - 4. In-Process Font Specimen, Variable Axes (`fvar`), OpenType Features & WOFF1 (CoreText)

struct FontVariationAxisInfo: Identifiable, Hashable, Sendable {
    let id: Int
    let tag: String
    let name: String
    let minValue: Double
    let defaultValue: Double
    let maxValue: Double
}

struct FontOpenTypeFeaturePreset: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let typeIdentifier: Int
    let selectorIdentifier: Int

    static let presets: [FontOpenTypeFeaturePreset] = [
        FontOpenTypeFeaturePreset(
            id: "liga", label: "标准连字",
            typeIdentifier: Int(kLigaturesType),
            selectorIdentifier: Int(kCommonLigaturesOnSelector)
        ),
        FontOpenTypeFeaturePreset(
            id: "dlig", label: "装饰连字",
            typeIdentifier: Int(kLigaturesType),
            selectorIdentifier: Int(kRareLigaturesOnSelector)
        ),
        FontOpenTypeFeaturePreset(
            id: "tnum", label: "等宽数字",
            typeIdentifier: Int(kNumberSpacingType),
            selectorIdentifier: Int(kMonospacedNumbersSelector)
        ),
        FontOpenTypeFeaturePreset(
            id: "onum", label: "旧式数字",
            typeIdentifier: Int(kNumberCaseType),
            selectorIdentifier: Int(kLowerCaseNumbersSelector)
        ),
        FontOpenTypeFeaturePreset(
            id: "smcp", label: "小型大写",
            typeIdentifier: Int(kLowerCaseType),
            selectorIdentifier: Int(kLowerCaseSmallCapsSelector)
        ),
        FontOpenTypeFeaturePreset(
            id: "zero", label: "斜杠零",
            typeIdentifier: Int(kTypographicExtrasType),
            selectorIdentifier: Int(kSlashedZeroOnSelector)
        ),
    ]
}

struct FontFaceDescriptorInfo: Identifiable, @unchecked Sendable {
    let id: Int
    let descriptor: CTFontDescriptor
    let familyName: String
    let displayName: String
    let styleName: String
    let postScriptName: String
    let glyphCount: Int
    let unitsPerEm: UInt32
    let ascent: CGFloat
    let descent: CGFloat
    let variationAxes: [FontVariationAxisInfo]
    let openTypeFeatureCount: Int
}

struct FontCollectionInfo: @unchecked Sendable {
    let url: URL
    let faces: [FontFaceDescriptorInfo]
}

enum LightboxFontInspector {
    /// Inspects font metadata and creates in-process `CTFontDescriptor` handles strictly via
    /// `CTFontManagerCreateFontDescriptorsFromURL` or in-memory WOFF1 zlib decompression +
    /// `CTFontManagerCreateFontDescriptorsFromData` — NEVER calls persistent or system registration!
    static func inspect(url: URL, maxFaces: Int = 32) -> FontCollectionInfo? {
        guard !ICloudPlatformService.isDataless(path: url.path) else { return nil }
        let ext = url.pathExtension.lowercased()
        let descriptors: [CTFontDescriptor]?

        if ext == "woff" {
            if let raw = try? Data(contentsOf: url),
               let sfnt = MediaImageDecoder.decompressWOFF1IfNeeded(raw),
               let cfArr = CTFontManagerCreateFontDescriptorsFromData(sfnt as CFData) as? [CTFontDescriptor],
               !cfArr.isEmpty
            {
                descriptors = cfArr
            } else {
                descriptors = nil
            }
        } else {
            descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor]
        }

        guard let descriptors, !descriptors.isEmpty else {
            return nil
        }

        var faces: [FontFaceDescriptorInfo] = []
        let limit = min(descriptors.count, max(1, maxFaces))
        faces.reserveCapacity(limit)

        for idx in 0..<limit {
            let desc = descriptors[idx]
            let ctFont = CTFontCreateWithFontDescriptor(desc, 24.0, nil)
            let family = CTFontCopyFamilyName(ctFont) as String
            let display = CTFontCopyDisplayName(ctFont) as String
            let psName = CTFontCopyPostScriptName(ctFont) as String
            let style = (CTFontCopyAttribute(ctFont, kCTFontStyleNameAttribute) as? String)
                ?? (CTFontCopyName(ctFont, kCTFontSubFamilyNameKey) as String?)
                ?? "Regular"
            let glyphs = CTFontGetGlyphCount(ctFont)
            let upm = CTFontGetUnitsPerEm(ctFont)
            let ascent = CTFontGetAscent(ctFont)
            let descent = CTFontGetDescent(ctFont)
            let axes = extractVariationAxes(from: ctFont)
            let otFeaturesCount = (CTFontCopyFeatures(ctFont) as? [[String: Any]])?.count ?? 0

            faces.append(FontFaceDescriptorInfo(
                id: idx,
                descriptor: desc,
                familyName: family.isEmpty ? url.deletingPathExtension().lastPathComponent : family,
                displayName: display.isEmpty ? family : display,
                styleName: style,
                postScriptName: psName,
                glyphCount: glyphs,
                unitsPerEm: upm,
                ascent: ascent,
                descent: descent,
                variationAxes: axes,
                openTypeFeatureCount: otFeaturesCount
            ))
        }

        return FontCollectionInfo(url: url, faces: faces)
    }

    private static func extractVariationAxes(from ctFont: CTFont) -> [FontVariationAxisInfo] {
        guard let rawAxes = CTFontCopyVariationAxes(ctFont) as? [[CFString: Any]], !rawAxes.isEmpty else {
            return []
        }
        var out: [FontVariationAxisInfo] = []
        for dict in rawAxes {
            guard let idNum = dict[kCTFontVariationAxisIdentifierKey] as? NSNumber,
                  let minNum = dict[kCTFontVariationAxisMinimumValueKey] as? NSNumber,
                  let maxNum = dict[kCTFontVariationAxisMaximumValueKey] as? NSNumber,
                  let defNum = dict[kCTFontVariationAxisDefaultValueKey] as? NSNumber
            else { continue }
            let axisId = idNum.intValue
            let tag = fourCCString(UInt32(bitPattern: Int32(truncatingIfNeeded: axisId)))
            let name = (dict[kCTFontVariationAxisNameKey] as? String) ?? tag
            let minV = minNum.doubleValue
            let maxV = maxNum.doubleValue
            guard maxV > minV else { continue }
            out.append(FontVariationAxisInfo(
                id: axisId,
                tag: tag,
                name: name,
                minValue: minV,
                defaultValue: defNum.doubleValue,
                maxValue: maxV
            ))
        }
        return out
    }

    private static func fourCCString(_ code: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "axis"
    }

    static func makeNSFont(from descriptor: CTFontDescriptor, size: CGFloat) -> NSFont {
        CTFontCreateWithFontDescriptor(descriptor, size, nil) as NSFont
    }

    static func makeNSFont(
        from descriptor: CTFontDescriptor,
        size: CGFloat,
        variations: [Int: Double],
        enabledFeatures: Set<String>
    ) -> NSFont {
        var attrs: [CFString: Any] = [:]
        if !variations.isEmpty {
            var varDict: [NSNumber: NSNumber] = [:]
            for (axisId, val) in variations {
                varDict[NSNumber(value: axisId)] = NSNumber(value: val)
            }
            attrs[kCTFontVariationAttribute] = varDict
        }
        if !enabledFeatures.isEmpty {
            var featSettings: [[CFString: Any]] = []
            for preset in FontOpenTypeFeaturePreset.presets where enabledFeatures.contains(preset.id) {
                featSettings.append([
                    kCTFontFeatureTypeIdentifierKey: NSNumber(value: preset.typeIdentifier),
                    kCTFontFeatureSelectorIdentifierKey: NSNumber(value: preset.selectorIdentifier),
                ])
            }
            if !featSettings.isEmpty {
                attrs[kCTFontFeatureSettingsAttribute] = featSettings
            }
        }
        let effectiveDesc = attrs.isEmpty
            ? descriptor
            : CTFontDescriptorCreateCopyWithAttributes(descriptor, attrs as CFDictionary)
        return CTFontCreateWithFontDescriptor(effectiveDesc, size, nil) as NSFont
    }
}

// MARK: - Shared Checkerboard Backdrop for Static & Animated Images

struct LightboxCheckerboardPattern: View {
    @Environment(\.colorScheme) private var colorScheme

    private static func makePattern(a: CGFloat, b: CGFloat) -> NSColor {
        let tile: CGFloat = 12
        let size = NSSize(width: tile * 2, height: tile * 2)
        let img = NSImage(size: size, flipped: false) { _ in
            NSColor(white: a, alpha: 1.0).setFill()
            NSRect(x: 0, y: 0, width: tile * 2, height: tile * 2).fill()
            NSColor(white: b, alpha: 1.0).setFill()
            NSRect(x: tile, y: 0, width: tile, height: tile).fill()
            NSRect(x: 0, y: tile, width: tile, height: tile).fill()
            return true
        }
        return NSColor(patternImage: img)
    }

    private static let darkPatternColor: NSColor = makePattern(a: 0.22, b: 0.30)
    private static let lightPatternColor: NSColor = makePattern(a: 0.86, b: 0.96)

    var body: some View {
        Color(nsColor: colorScheme == .dark ? Self.darkPatternColor : Self.lightPatternColor)
    }
}
