import AppKit
import AVFoundation
import ImageIO
import SwiftUI

// MARK: - Image Sequence Frame Player Controller

@MainActor
final class ImageSequencePlayerController: ObservableObject {
    struct FrameEntry: Identifiable, Sendable {
        let id: String
        let frameIndex: Int
        let path: String
    }

    static let fpsPresets: [Double] = [24, 25, 30, 60]

    @Published private(set) var frames: [FrameEntry] = []
    @Published var currentIndex: Int = 0
    @Published var currentCGImage: CGImage? = nil
    @Published var fps: Double = 24
    @Published var isPlaying: Bool = true
    @Published var isLooping: Bool = true
    @Published var isLoading: Bool = false

    private var frameCache: [Int: CGImage] = [:]
    private var cacheOrder: [Int] = []
    private let maxCachedFrames = 12
    private var playbackTask: Task<Void, Never>? = nil
    private var loadTask: Task<Void, Never>? = nil

    func configure(members: [AssetMemberRecord], fallbackPrimaryURL: URL) {
        teardown()
        var seqMembers = members.filter { $0.role.lowercased() == "frame" && !($0.resolvedPath ?? "").isEmpty }
        if seqMembers.isEmpty {
            seqMembers = members.filter { !($0.resolvedPath ?? "").isEmpty }
        }
        seqMembers.sort { a, b in
            let fa = a.frameIndex ?? a.sortOrder
            let fb = b.frameIndex ?? b.sortOrder
            if fa != fb { return fa < fb }
            return a.relPath < b.relPath
        }

        var list: [FrameEntry] = seqMembers.enumerated().compactMap { idx, m in
            guard let p = m.resolvedPath, !p.isEmpty else { return nil }
            return FrameEntry(id: m.id, frameIndex: m.frameIndex ?? (idx + 1), path: p)
        }
        if list.isEmpty {
            list = [FrameEntry(id: "primary", frameIndex: 1, path: fallbackPrimaryURL.path)]
        }

        frames = list
        currentIndex = 0
        isLoading = true

        loadTask = Task { [weak self] in
            guard let self, let first = list.first else { return }
            let img = await Self.decodeFrame(path: first.path)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.storeCachedFrame(img, at: 0)
                self.currentCGImage = img
                self.isLoading = false
                if list.count > 1 && self.isPlaying {
                    self.startPlaybackLoop()
                }
            }
        }
    }

    func togglePlayPause() {
        guard frames.count > 1 else { return }
        isPlaying.toggle()
        if isPlaying {
            startPlaybackLoop()
        } else {
            playbackTask?.cancel()
            playbackTask = nil
        }
    }

    func setFPS(_ nextFPS: Double) {
        fps = max(1, min(120, nextFPS))
        if isPlaying {
            startPlaybackLoop()
        }
    }

    func stepFrame(_ delta: Int) {
        guard !frames.isEmpty else { return }
        isPlaying = false
        playbackTask?.cancel()
        playbackTask = nil
        let n = frames.count
        let target = ((currentIndex + delta) % n + n) % n
        seek(toIndex: target)
    }

    func seek(toIndex index: Int) {
        guard !frames.isEmpty else { return }
        let clamped = max(0, min(frames.count - 1, index))
        currentIndex = clamped
        if let cached = frameCache[clamped] {
            currentCGImage = cached
            return
        }
        let path = frames[clamped].path
        Task { [weak self] in
            let decoded = await Self.decodeFrame(path: path)
            await MainActor.run {
                guard let self else { return }
                self.storeCachedFrame(decoded, at: clamped)
                if self.currentIndex == clamped, let decoded {
                    self.currentCGImage = decoded
                }
            }
        }
    }

    func teardown() {
        playbackTask?.cancel()
        playbackTask = nil
        loadTask?.cancel()
        loadTask = nil
        frameCache.removeAll(keepingCapacity: false)
        cacheOrder.removeAll(keepingCapacity: false)
        frames = []
        currentCGImage = nil
        currentIndex = 0
        isLoading = false
    }

    private func startPlaybackLoop() {
        playbackTask?.cancel()
        guard isPlaying, frames.count > 1 else { return }
        playbackTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isPlaying, self.frames.count > 1 else { break }
                let intervalNs = UInt64((1_000_000_000.0 / max(1.0, self.fps)).rounded())
                try? await Task.sleep(nanoseconds: intervalNs)
                if Task.isCancelled || !self.isPlaying { break }

                var nextIdx = self.currentIndex + 1
                if nextIdx >= self.frames.count {
                    if self.isLooping {
                        nextIdx = 0
                    } else {
                        self.isPlaying = false
                        break
                    }
                }
                let path = self.frames[nextIdx].path
                let img: CGImage?
                if let cached = self.frameCache[nextIdx] {
                    img = cached
                } else {
                    img = await Self.decodeFrame(path: path)
                    self.storeCachedFrame(img, at: nextIdx)
                }
                if Task.isCancelled || !self.isPlaying { break }
                self.currentIndex = nextIdx
                if let img {
                    self.currentCGImage = img
                }
                // Prefetch +1 ahead off-main
                let ahead = (nextIdx + 1) % self.frames.count
                if self.frameCache[ahead] == nil {
                    let aheadPath = self.frames[ahead].path
                    Task.detached(priority: .utility) { [weak self] in
                        let pre = await Self.decodeFrame(path: aheadPath)
                        await MainActor.run { [weak self] in
                            self?.storeCachedFrame(pre, at: ahead)
                        }
                    }
                }
            }
        }
    }

    private func storeCachedFrame(_ img: CGImage?, at index: Int) {
        guard let img else { return }
        if frameCache[index] == nil {
            cacheOrder.append(index)
        }
        frameCache[index] = img
        while cacheOrder.count > maxCachedFrames {
            let victim = cacheOrder.removeFirst()
            frameCache.removeValue(forKey: victim)
        }
    }

    private nonisolated static func decodeFrame(path: String) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            guard !ICloudPlatformService.isDataless(path: path) else { return nil }
            let url = URL(fileURLWithPath: path)
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2560,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(src, 0, nil)
        }.value
    }
}

// MARK: - Live Photo Companion Video Host

private struct LivePhotoAVLayerRepresentable: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> LivePhotoAVLayerView {
        let v = LivePhotoAVLayerView()
        v.playerLayer.player = player
        return v
    }

    func updateNSView(_ nsView: LivePhotoAVLayerView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }
}

private final class LivePhotoAVLayerView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}

extension MotionVideoStageView {
    // MARK: - A. Image Sequence Player Stage

    var imageSequenceStage: some View {
        VStack(spacing: 10) {
            ZStack {
                if isMetalFXActive || seqController.currentCGImage != nil {
                    MotionMetalPreviewRepresentable(
                        player: nil,
                        cgImage: seqController.currentCGImage,
                        blendMode: vfxBlendMode,
                        backdropMode: vfxBackdrop,
                        lutData: mountedLUT,
                        lutEnabled: lutEnabled,
                        lutIntensity: Float(lutIntensity),
                        elZoneEnabled: scopeController.elZoneEnabled,
                        scopeMode: scopeController.mode,
                        scopeController: scopeController
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                    )
                } else if seqController.isLoading {
                    ProgressView(TroveL10n.t("motion.seq.loading", fallback: "正在加载图像序列…"))
                        .controlSize(.large)
                        .tint(.white)
                        .foregroundStyle(.white)
                }
            }
            .overlay {
                MetalScopeOverlayHUD(controller: scopeController, alignment: .bottomLeading)
            }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 6) {
                    Label(
                        TroveL10n.f("motion.seq.badge", fallback: "图像序列 · %d 帧", seqController.frames.count),
                        systemImage: "square.stack.3d.forward.dottedline"
                    )
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.58), in: Capsule())

                    Text("\(Int(seqController.fps)) fps")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.58), in: Capsule())
                }
                .padding(12)
            }

            if showMotionTools {
                motionVFXLUTBar
            }

            // Image Sequence Transport Bar
            HStack(spacing: 8) {
                Button {
                    seqController.stepFrame(-1)
                } label: {
                    Image(systemName: "backward.frame.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("motion.seq.prev_frame", fallback: "上一帧"))
                .help(TroveL10n.t("motion.seq.prev_frame", fallback: "上一帧"))

                Button {
                    seqController.togglePlayPause()
                } label: {
                    Image(systemName: seqController.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(Color.accentColor, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.transport.play_pause", fallback: "播放 / 暂停 (Space / K)"))
                .help(TroveL10n.t("video.transport.play_pause", fallback: "播放 / 暂停 (Space / K)"))

                Button {
                    seqController.stepFrame(1)
                } label: {
                    Image(systemName: "forward.frame.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("motion.seq.next_frame", fallback: "下一帧"))
                .help(TroveL10n.t("motion.seq.next_frame", fallback: "下一帧"))

                // Frame Scrubber
                if seqController.frames.count > 1 {
                    Slider(
                        value: Binding(
                            get: { Double(seqController.currentIndex) },
                            set: { next in seqController.seek(toIndex: Int(next.rounded())) }
                        ),
                        in: 0...Double(max(1, seqController.frames.count - 1)),
                        step: 1
                    )
                    .controlSize(.small)
                    .frame(minWidth: 140)
                }

                let curFrameNum = seqController.frames.indices.contains(seqController.currentIndex)
                    ? seqController.frames[seqController.currentIndex].frameIndex
                    : (seqController.currentIndex + 1)
                Text(String(format: "#%04d / %d", curFrameNum, seqController.frames.count))
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.primary)

                Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

                // FPS Selector (24 / 25 / 30 / 60 fps)
                Menu {
                    ForEach(ImageSequencePlayerController.fpsPresets, id: \.self) { f in
                        Button("\(Int(f)) fps") {
                            seqController.setFPS(f)
                        }
                    }
                } label: {
                    Text("\(Int(seqController.fps)) fps")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Button {
                    seqController.isLooping.toggle()
                } label: {
                    Image(systemName: "repeat")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(seqController.isLooping ? Color.accentColor : Color.secondary)
                        .frame(width: 26, height: 26)
                        .background(seqController.isLooping ? Color.accentColor.opacity(0.20) : Color.clear, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("audio.dock.loop", fallback: "循环播放"))
                .help(TroveL10n.t("audio.dock.loop", fallback: "循环播放"))

                Button {
                    showMotionTools.toggle()
                } label: {
                    Label(TroveL10n.t("motion.tools.toggle", fallback: "VFX / LUT"), systemImage: "camera.filters")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle((showMotionTools || isMetalFXActive) ? Color.orange : Color.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            (showMotionTools || isMetalFXActive) ? Color.orange.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .troveDarkStageGlassPill(interactive: false)
        }
        .onAppear {
            seqController.configure(members: context.members, fallbackPrimaryURL: primaryURL)
        }
        .troveOnChange(of: context.itemId) { _, _ in
            seqController.configure(members: context.members, fallbackPrimaryURL: primaryURL)
        }
    }

    // MARK: - B. Live Photo Stage

    var livePhotoStage: some View {
        VStack(spacing: 10) {
            ZStack {
                if let still = liveStillImage {
                    Image(nsImage: still)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .opacity(isLivePlaying ? 0.0 : 1.0)
                } else {
                    ProgressView()
                        .controlSize(.large)
                }

                if let player = livePlayer {
                    LivePhotoAVLayerRepresentable(player: player)
                        .opacity(isLivePlaying ? 1.0 : 0.0)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.75)
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !isLivePlaying && !isLiveLoopToggleOn {
                            startLiveMotionPlayback(loop: false)
                        }
                    }
                    .onEnded { _ in
                        if !isLiveLoopToggleOn {
                            stopLiveMotionPlayback()
                        }
                    }
            )
            .overlay(alignment: .topLeading) {
                HStack(spacing: 6) {
                    Image(systemName: isLivePlaying ? "livephoto.play" : "livephoto")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isLivePlaying ? .yellow : .white)
                    Text(isLivePlaying ? "LIVE" : TroveL10n.t("motion.live.hold_hint", fallback: "LIVE · 按住实播"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    isLivePlaying ? Color.yellow.opacity(0.28) : Color.black.opacity(0.58),
                    in: Capsule()
                )
                .overlay(Capsule().strokeBorder(isLivePlaying ? Color.yellow.opacity(0.7) : Color.white.opacity(0.2), lineWidth: 0.75))
                .padding(12)
            }

            // Live Photo Control Bar
            HStack(spacing: 10) {
                Button {
                    isLiveLoopToggleOn.toggle()
                    if isLiveLoopToggleOn {
                        startLiveMotionPlayback(loop: true)
                    } else {
                        stopLiveMotionPlayback()
                    }
                } label: {
                    Label(
                        isLiveLoopToggleOn
                            ? TroveL10n.t("motion.live.stop_loop", fallback: "停止实况播放")
                            : TroveL10n.t("motion.live.play_toggle", fallback: "循环播放实况视频"),
                        systemImage: isLiveLoopToggleOn ? "stop.circle.fill" : "livephoto.play"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isLiveLoopToggleOn ? Color.orange : Color.primary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(isLiveLoopToggleOn ? Color.orange.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    isLiveMuted.toggle()
                    livePlayer?.isMuted = isLiveMuted
                } label: {
                    Image(systemName: isLiveMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .frame(width: 28, height: 26)
                        .background(TroveGlassTokens.darkStageSurfaceFill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isLiveMuted ? TroveL10n.t("motion.live.unmute", fallback: "取消静音") : TroveL10n.t("motion.live.mute", fallback: "静音"))
                .help(isLiveMuted ? TroveL10n.t("motion.live.unmute", fallback: "取消静音") : TroveL10n.t("motion.live.mute", fallback: "静音"))
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .troveDarkStageGlassPill(interactive: false)
        }
        .onAppear { loadLivePhotoAssets() }
        .troveOnChange(of: context.itemId) { _, _ in loadLivePhotoAssets() }
    }

    private func loadLivePhotoAssets() {
        teardownLivePhoto()
        let stillURL = primaryURL
        Task.detached(priority: .userInitiated) {
            guard !ICloudPlatformService.isDataless(path: stillURL.path) else { return }
            let img = NSImage(contentsOf: stillURL)
            await MainActor.run {
                self.liveStillImage = img
            }
        }
        guard let movURL = companionMotionURL, !ICloudPlatformService.isDataless(path: movURL.path) else { return }
        let item = AVPlayerItem(url: movURL)
        let player = AVPlayer(playerItem: item)
        player.isMuted = isLiveMuted
        livePlayer = player
        liveEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            Task { @MainActor in
                if self.isLiveLoopToggleOn {
                    self.livePlayer?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                    self.livePlayer?.play()
                } else {
                    self.isLivePlaying = false
                }
            }
        }
    }

    func startLiveMotionPlayback(loop: Bool) {
        guard let player = livePlayer else { return }
        player.isMuted = isLiveMuted
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        isLivePlaying = true
        player.play()
        _ = loop
    }

    func stopLiveMotionPlayback() {
        livePlayer?.pause()
        livePlayer?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        isLivePlaying = false
    }

    func teardownLivePhoto() {
        if let obs = liveEndObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        liveEndObserver = nil
        livePlayer?.pause()
        livePlayer?.replaceCurrentItem(with: nil)
        livePlayer = nil
        isLivePlaying = false
        isLiveLoopToggleOn = false
    }
}
