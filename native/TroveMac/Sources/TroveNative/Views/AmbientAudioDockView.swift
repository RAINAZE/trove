import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - AppKit NSFilePromiseProvider Drag Handle for WAV Slice Export

/// Lightweight AppKit drag handle that initiates a real `NSFilePromiseProvider` drag session
/// so users can drag an `I..O` audio region directly into Finder / Logic / Premiere / Ableton.
struct AudioSliceDragHandleRepresentable: NSViewRepresentable {
    let label: String
    let tooltip: String
    let isEnabled: Bool
    let makeProvider: () -> NSFilePromiseProvider?

    func makeNSView(context: Context) -> AudioSliceDragHandleNSView {
        let view = AudioSliceDragHandleNSView()
        view.labelText = label
        view.toolTip = tooltip
        view.isEnabled = isEnabled
        view.makeProvider = makeProvider
        return view
    }

    func updateNSView(_ nsView: AudioSliceDragHandleNSView, context: Context) {
        nsView.labelText = label
        nsView.toolTip = tooltip
        nsView.isEnabled = isEnabled
        nsView.makeProvider = makeProvider
    }
}

final class AudioSliceDragHandleNSView: NSView, NSDraggingSource {
    var labelText: String = "WAV" {
        didSet {
            if oldValue != labelText {
                invalidateIntrinsicContentSize()
                needsDisplay = true
            }
        }
    }
    var isEnabled: Bool = true {
        didSet {
            if oldValue != isEnabled { needsDisplay = true }
        }
    }
    var makeProvider: (() -> NSFilePromiseProvider?)?

    private var isHovered: Bool = false
    private var dragOrigin: NSPoint? = nil
    private var trackingAreaRef: NSTrackingArea? = nil

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold),
        ]
        let sz = (labelText as NSString).size(withAttributes: attrs)
        return NSSize(width: ceil(sz.width) + 26, height: 22)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        dragOrigin = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, let origin = dragOrigin else { return }
        let cur = convert(event.locationInWindow, from: nil)
        guard hypot(cur.x - origin.x, cur.y - origin.y) >= 3 else { return }
        dragOrigin = nil

        guard let provider = makeProvider?() else { return }
        let item = NSDraggingItem(pasteboardWriter: provider)
        let preview = renderPreviewImage()
        item.setDraggingFrame(NSRect(origin: .zero, size: preview.size), contents: preview)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        dragOrigin = nil
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    /// Retina-sharp drag pill using `NSImage(size:flipped:drawingHandler:)` (replaces deprecated 1x `lockFocus`).
    private func renderPreviewImage() -> NSImage {
        let sz = bounds.size.width > 10 ? bounds.size : intrinsicContentSize
        let text = labelText
        return NSImage(size: sz, flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect, xRadius: rect.height * 0.5, yRadius: rect.height * 0.5)
            NSColor.systemOrange.withAlphaComponent(0.92).setFill()
            path.fill()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            let tSz = (text as NSString).size(withAttributes: attrs)
            (text as NSString).draw(
                at: NSPoint(x: (rect.width - tSz.width) * 0.5, y: (rect.height - tSz.height) * 0.5),
                withAttributes: attrs
            )
            return true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let r = bounds
        let path = NSBezierPath(roundedRect: r, xRadius: r.height * 0.5, yRadius: r.height * 0.5)
        let bgAlpha: CGFloat = isEnabled ? (isHovered ? 0.96 : 0.84) : 0.22
        NSColor.systemOrange.withAlphaComponent(bgAlpha).setFill()
        path.fill()

        let fgColor = isEnabled ? NSColor.white : NSColor.white.withAlphaComponent(0.55)
        let iconCfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .bold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [fgColor]))
        let icon = NSImage(systemSymbolName: "arrow.up.forward.app", accessibilityDescription: "Drag WAV")?
            .withSymbolConfiguration(iconCfg)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: fgColor,
        ]
        let tSz = (labelText as NSString).size(withAttributes: attrs)
        let iconW: CGFloat = icon != nil ? 12 : 0
        let totalW = iconW + (icon != nil ? 3 : 0) + tSz.width
        let startX = max(5, (r.width - totalW) * 0.5)

        if let icon {
            icon.draw(in: NSRect(
                x: startX,
                y: (r.height - icon.size.height) * 0.5,
                width: icon.size.width,
                height: icon.size.height
            ))
        }

        (labelText as NSString).draw(
            at: NSPoint(x: startX + iconW + (icon != nil ? 3 : 0), y: (r.height - tSz.height) * 0.5),
            withAttributes: attrs
        )
    }
}

// MARK: - Persistent Global Ambient Audio Audition Dock

/// Persistent bottom audition dock mounted inside `ContentView`.
/// - Gracefully appears ONLY when `AmbientAudioEngine.shared.currentAssetId != nil`.
/// - Isolates `@ObservedObject` on `AmbientAudioEngine.shared` here so playback ticks never invalidate `ContentView`.
/// - Continues uninterrupted when switching folders, asset domains, or moodboards.
struct AmbientAudioDockView: View {
    let appState: AppState
    private let audioEngine = AmbientAudioEngine.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct DockCoarseState: Equatable {
        var currentAssetId: String?
        var currentTitle: String
        var currentPath: String?
        var isPlaying: Bool
        var duration: Double
        var playbackRate: Float
        var loopEnabled: Bool
        var stemCount: Int
        var inPoint: Double?
        var outPoint: Double?
        var volume: Float
        var isMuted: Bool
        var lastError: String?

        @MainActor
        static func snapshot(from engine: AmbientAudioEngine) -> DockCoarseState {
            DockCoarseState(
                currentAssetId: engine.currentAssetId,
                currentTitle: engine.currentTitle,
                currentPath: engine.currentPath,
                isPlaying: engine.isPlaying,
                duration: engine.duration,
                playbackRate: engine.playbackRate,
                loopEnabled: engine.loopEnabled,
                stemCount: engine.stems.count,
                inPoint: engine.inPoint,
                outPoint: engine.outPoint,
                volume: engine.volume,
                isMuted: engine.isMuted,
                lastError: engine.lastError
            )
        }
    }

    private enum DockCoarsePatch {
        case assetId(String?)
        case title(String)
        case path(String?)
        case isPlaying(Bool)
        case duration(Double)
        case playbackRate(Float)
        case loopEnabled(Bool)
        case stemCount(Int)
        case inPoint(Double?)
        case outPoint(Double?)
        case volume(Float)
        case isMuted(Bool)
        case lastError(String?)
    }

    @MainActor
    private static let coarsePatchPublisher: AnyPublisher<DockCoarsePatch, Never> = {
        let e = AmbientAudioEngine.shared
        return Publishers.MergeMany([
            e.$currentAssetId.dropFirst().removeDuplicates().map(DockCoarsePatch.assetId).eraseToAnyPublisher(),
            e.$currentTitle.dropFirst().removeDuplicates().map(DockCoarsePatch.title).eraseToAnyPublisher(),
            e.$currentPath.dropFirst().removeDuplicates().map(DockCoarsePatch.path).eraseToAnyPublisher(),
            e.$isPlaying.dropFirst().removeDuplicates().map(DockCoarsePatch.isPlaying).eraseToAnyPublisher(),
            e.$duration.dropFirst().removeDuplicates().map(DockCoarsePatch.duration).eraseToAnyPublisher(),
            e.$playbackRate.dropFirst().removeDuplicates().map(DockCoarsePatch.playbackRate).eraseToAnyPublisher(),
            e.$loopEnabled.dropFirst().removeDuplicates().map(DockCoarsePatch.loopEnabled).eraseToAnyPublisher(),
            e.$stems.dropFirst().map(\.count).removeDuplicates().map(DockCoarsePatch.stemCount).eraseToAnyPublisher(),
            e.$inPoint.dropFirst().removeDuplicates().map(DockCoarsePatch.inPoint).eraseToAnyPublisher(),
            e.$outPoint.dropFirst().removeDuplicates().map(DockCoarsePatch.outPoint).eraseToAnyPublisher(),
            e.$volume.dropFirst().removeDuplicates().map(DockCoarsePatch.volume).eraseToAnyPublisher(),
            e.$isMuted.dropFirst().removeDuplicates().map(DockCoarsePatch.isMuted).eraseToAnyPublisher(),
            e.$lastError.dropFirst().removeDuplicates().map(DockCoarsePatch.lastError).eraseToAnyPublisher(),
        ]).eraseToAnyPublisher()
    }()

    @ViewState private var coarse: DockCoarseState = DockCoarseState.snapshot(from: AmbientAudioEngine.shared)
    @ViewState private var peaks: [UInt8] = []
    @ViewState private var loadedPeakKey: String = ""
    @ViewState private var showStemsPopover: Bool = false
    @ViewState private var showVolumePopover: Bool = false

    private static let ratePresets: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    private var effectiveInOut: (Double, Double)? {
        let dur = max(0, coarse.duration)
        guard dur > 0.05, (coarse.inPoint != nil || coarse.outPoint != nil) else { return nil }
        let start = max(0, min(dur, coarse.inPoint ?? 0))
        let end = max(0, min(dur, coarse.outPoint ?? dur))
        guard end > start + 0.02 else { return nil }
        return (start, end)
    }

    var body: some View {
        let animOn = appState.displayOptions.enableAnimations
        Group {
            if let assetId = coarse.currentAssetId {
                VStack(spacing: 6) {
                    if let err = coarse.lastError, !err.isEmpty {
                        errorBanner(err)
                    }
                    dockBody(assetId: assetId)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .onAppear {
                    loadDockPeaks(assetId: assetId, path: coarse.currentPath)
                }
            }
        }
        .onAppear {
            let snap = DockCoarseState.snapshot(from: audioEngine)
            if snap != coarse { coarse = snap }
            if let id = snap.currentAssetId {
                loadDockPeaks(assetId: id, path: snap.currentPath)
            }
        }
        .onReceive(Self.coarsePatchPublisher) { patch in
            applyCoarsePatch(patch)
        }
        .troveAnimation(
            TroveMotion.panelReveal,
            value: coarse.currentAssetId != nil,
            enabled: animOn,
            reduceMotion: reduceMotion
        )
    }

    private func applyCoarsePatch(_ patch: DockCoarsePatch) {
        var next = coarse
        var shouldReloadPeaks = false
        switch patch {
        case .assetId(let v):
            next.currentAssetId = v
            if v == nil {
                peaks = []
                loadedPeakKey = ""
                showStemsPopover = false
                showVolumePopover = false
            } else {
                shouldReloadPeaks = true
            }
        case .title(let v): next.currentTitle = v
        case .path(let v):
            next.currentPath = v
            shouldReloadPeaks = true
        case .isPlaying(let v): next.isPlaying = v
        case .duration(let v): next.duration = v
        case .playbackRate(let v): next.playbackRate = v
        case .loopEnabled(let v): next.loopEnabled = v
        case .stemCount(let v):
            next.stemCount = v
            if v == 0 { showStemsPopover = false }
        case .inPoint(let v): next.inPoint = v
        case .outPoint(let v): next.outPoint = v
        case .volume(let v): next.volume = v
        case .isMuted(let v): next.isMuted = v
        case .lastError(let v): next.lastError = v
        }
        if next != coarse {
            coarse = next
        }
        if shouldReloadPeaks, let id = next.currentAssetId {
            loadDockPeaks(assetId: id, path: next.currentPath)
        }
    }

    @ViewBuilder
    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Button {
                audioEngine.clearError()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("audio.dock.dismiss_error", fallback: "关闭错误提示"))
            .accessibilityLabel(TroveL10n.t("audio.dock.dismiss_error", fallback: "关闭错误提示"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .troveGlassCapsule(interactive: false)
        .overlay(Capsule().strokeBorder(Color.orange.opacity(0.45), lineWidth: 0.9))
        .shadow(color: TroveGlassTokens.panelShadow, radius: 6, y: 2)
    }

    @ViewBuilder
    private func dockBody(assetId: String) -> some View {
        let dur = max(0, coarse.duration)
        let inOut = effectiveInOut
        let rangeFracs: (Double, Double)? = {
            guard dur > 0.05, let (s, e) = inOut else { return nil }
            let iF = max(0, min(1, s / dur))
            let oF = max(0, min(1, e / dur))
            return oF > iF + 0.005 ? (iF, oF) : nil
        }()

        HStack(spacing: 10) {
            // 1. Play / Pause button
            Button {
                audioEngine.togglePlayPause()
            } label: {
                Image(systemName: coarse.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Color.accentColor, in: Circle())
            }
            .buttonStyle(.plain)
            .help(coarse.isPlaying ? TroveL10n.t("audio.dock.pause", fallback: "暂停") : TroveL10n.t("audio.dock.play", fallback: "播放"))
            .accessibilityLabel(coarse.isPlaying ? TroveL10n.t("audio.dock.pause", fallback: "暂停") : TroveL10n.t("audio.dock.play", fallback: "播放"))

            // 2. Track title & isolated 1Hz-deduped timecode leaf (click to open in AudioStudioStageView)
            VStack(alignment: .leading, spacing: 1.5) {
                Button {
                    if let idx = appState.itemIndex(forItemId: assetId) {
                        appState.openLightbox(itemIdx: idx)
                    }
                } label: {
                    Text(coarse.currentTitle.isEmpty ? assetId : coarse.currentTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("audio.dock.open_stage", fallback: "打开完整声音舞台"))

                AmbientDockTimecodeLeafView(duration: dur, inOutRange: inOut)
            }
            .frame(minWidth: 112, maxWidth: 170, alignment: .leading)

            // 3. Isolated Draggable 64-bar Waveform Scrubber (absorbs 20Hz playhead + 120Hz hover)
            AmbientDockWaveformScrubberView(
                peaks: peaks,
                duration: dur,
                rangeFracs: rangeFracs,
                onSeek: { sec in audioEngine.seek(to: sec) }
            )
            .frame(minWidth: 140, idealWidth: 240, maxWidth: 340, minHeight: 28, maxHeight: 28)

            // 4. I / O Slice Controls & Direct WAV Drag-Out Handle
            HStack(spacing: 4) {
                Button {
                    guard audioEngine.currentAssetId == assetId, dur > 0 else { return }
                    let now = audioEngine.currentTime
                    audioEngine.inPoint = now
                    if let out = audioEngine.outPoint, out <= now {
                        audioEngine.outPoint = nil
                    }
                } label: {
                    Text("I")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(coarse.inPoint != nil ? .orange : .secondary)
                        .frame(width: 22, height: 22)
                        .background(
                            (coarse.inPoint != nil ? Color.orange.opacity(0.18) : TroveGlassTokens.controlSurfaceFill),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("audio.dock.set_in", fallback: "设置入点 (I)"))

                Button {
                    guard audioEngine.currentAssetId == assetId, dur > 0 else { return }
                    let now = audioEngine.currentTime
                    audioEngine.outPoint = now
                    if let inp = audioEngine.inPoint, inp >= now {
                        audioEngine.inPoint = 0
                    }
                } label: {
                    Text("O")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(coarse.outPoint != nil ? .orange : .secondary)
                        .frame(width: 22, height: 22)
                        .background(
                            (coarse.outPoint != nil ? Color.orange.opacity(0.18) : TroveGlassTokens.controlSurfaceFill),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("audio.dock.set_out", fallback: "设置出点 (O)"))

                if let (inS, outS) = inOut {
                    AudioSliceDragHandleRepresentable(
                        label: String(format: "%.1fs WAV", max(0.1, outS - inS)),
                        tooltip: TroveL10n.t("audio.dock.drag_slice_tip", fallback: "拖拽此切片直接导出无损 WAV（不污染原位目录）"),
                        isEnabled: true
                    ) {
                        guard AmbientAudioEngine.shared.currentAssetId == assetId else { return nil }
                        return AmbientAudioEngine.shared.makeDragFilePromiseProvider(inSec: inS, outSec: outS)
                    }
                    .frame(width: 84, height: 22)

                    Button {
                        guard audioEngine.currentAssetId == assetId else { return }
                        audioEngine.inPoint = nil
                        audioEngine.outPoint = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("audio.dock.clear_io", fallback: "清除 I..O 选区"))
                    .accessibilityLabel(TroveL10n.t("audio.dock.clear_io", fallback: "清除 I..O 选区"))
                }
            }

            // 5. Playback Speed Menu
            Menu {
                ForEach(Self.ratePresets, id: \.self) { rate in
                    Button {
                        audioEngine.setRate(rate)
                    } label: {
                        HStack {
                            Text(Self.formatRate(rate))
                            if abs(coarse.playbackRate - rate) < 0.01 {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text(Self.formatRate(coarse.playbackRate))
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(abs(coarse.playbackRate - 1.0) > 0.01 ? Color.accentColor : Color.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(TroveGlassTokens.controlSurfaceFill, in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(TroveL10n.t("audio.dock.rate", fallback: "播放倍速"))

            // 6. Seamless Loop Toggle
            Button {
                guard audioEngine.currentAssetId == assetId else { return }
                audioEngine.toggleLoop()
            } label: {
                Image(systemName: "repeat")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(coarse.loopEnabled ? Color.accentColor : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(
                        coarse.loopEnabled ? Color.accentColor.opacity(0.16) : Color.clear,
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("audio.dock.loop", fallback: "无缝循环 (L)"))
            .accessibilityLabel(TroveL10n.t("audio.dock.loop", fallback: "无缝循环 (L)"))

            // 7. Volume & Mute Popover (bound directly to AmbientAudioEngine.volume & isMuted)
            Button {
                showVolumePopover.toggle()
            } label: {
                Image(systemName: Self.volumeSymbolName(isMuted: coarse.isMuted, volume: coarse.volume))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(coarse.isMuted || coarse.volume <= 0.01 ? Color.orange : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(
                        showVolumePopover ? TroveGlassTokens.controlSurfaceFill : Color.clear,
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showVolumePopover, arrowEdge: .top) {
                AmbientDockVolumePopoverView()
            }
            .help(TroveL10n.t("audio.dock.volume_tip", fallback: "音量调节与静音"))
            .accessibilityLabel(TroveL10n.t("audio.dock.volume_tip", fallback: "音量调节与静音"))

            // 8. Multi-Track Stem Count Badge & Quick Mixer Popover
            if coarse.stemCount > 0 {
                Button {
                    showStemsPopover.toggle()
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: "slider.vertical.3")
                            .font(.system(size: 10, weight: .semibold))
                        Text(TroveL10n.f("audio.dock.stems_badge", fallback: "%d 轨", coarse.stemCount))
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    }
                    .foregroundStyle(.pink)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.pink.opacity(0.15), in: Capsule())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showStemsPopover, arrowEdge: .top) {
                    AmbientDockStemsPopoverView()
                }
                .help(TroveL10n.t("audio.dock.stems_tip", fallback: "多轨 Stem 静音 / 独奏调音"))
            }

            // 9. Close Dock & Stop Playback
            TroveGlassIconButton(systemImage: "xmark", size: 24, iconSize: 10, isCircular: true) {
                audioEngine.stop()
            }
            .help(TroveL10n.t("audio.dock.close", fallback: "停止试听并关闭试听台"))
            .accessibilityLabel(TroveL10n.t("audio.dock.close", fallback: "停止试听并关闭试听台"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(height: 46)
        .troveGlassCapsule(interactive: true)
        .shadow(color: TroveGlassTokens.panelShadow, radius: 12, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(TroveL10n.t("audio.dock.a11y", fallback: "全局音频试听台"))
    }

    fileprivate static func volumeSymbolName(isMuted: Bool, volume: Float) -> String {
        if isMuted || volume <= 0.005 {
            return "speaker.slash.fill"
        } else if volume < 0.35 {
            return "speaker.wave.1.fill"
        } else if volume < 0.72 {
            return "speaker.wave.2.fill"
        } else {
            return "speaker.wave.3.fill"
        }
    }

    private func loadDockPeaks(assetId: String, path: String?) {
        guard let path,
              !path.isEmpty,
              !ICloudPlatformService.isDataless(path: path)
        else {
            peaks = []
            return
        }
        let key = "\(assetId):\(path)"
        if loadedPeakKey == key && !peaks.isEmpty { return }
        loadedPeakKey = key
        let writable = appState.isWritable
        Task {
            let loaded = await AudioWaveformStore.shared.loadPeaks(
                assetId: assetId,
                filePath: path,
                barCount: 64,
                cachedPeaks: nil,
                isWritable: writable
            )
            await MainActor.run {
                guard self.loadedPeakKey == key else { return }
                self.peaks = loaded
            }
        }
    }

    private static func formatRate(_ rate: Float) -> String {
        TroveViewFormatters.speedLabel(rate)
    }
}

// MARK: - Isolated High-Frequency Leaf Views for AmbientAudioDockView

private struct AmbientDockTimecodeLeafView: View {
    let duration: Double
    let inOutRange: (Double, Double)?

    @ViewState private var formattedCurrentTime: String = TroveFormat.duration(AmbientAudioEngine.shared.currentTime)

    var body: some View {
        HStack(spacing: 4) {
            Text("\(formattedCurrentTime) / \(TroveFormat.duration(duration))")
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
            if let (inS, outS) = inOutRange {
                Text("[\(TroveFormat.duration(inS))–\(TroveFormat.duration(outS))]")
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.orange)
            }
        }
        .onReceive(AmbientAudioEngine.shared.$currentTime) { t in
            let nextText = TroveFormat.duration(t)
            if formattedCurrentTime != nextText {
                formattedCurrentTime = nextText
            }
        }
    }
}

private struct AmbientDockWaveformScrubberView: View {
    let peaks: [UInt8]
    let duration: Double
    let rangeFracs: (Double, Double)?
    let onSeek: (Double) -> Void

    @ViewState private var currentTime: Double = AmbientAudioEngine.shared.currentTime
    @ViewState private var hoverFraction: Double? = nil

    var body: some View {
        let progress = duration > 0 ? max(0.0, min(1.0, currentTime / duration)) : 0.0

        GeometryReader { geo in
            let barCount = peaks.isEmpty ? 64 : peaks.count
            Canvas { ctx, size in
                if let (iF, oF) = rangeFracs {
                    let x1 = CGFloat(iF) * size.width
                    let x2 = CGFloat(oF) * size.width
                    let selRect = CGRect(x: x1, y: 1, width: max(2, x2 - x1), height: size.height - 2)
                    ctx.fill(Path(roundedRect: selRect, cornerRadius: 4), with: .color(Color.orange.opacity(0.22)))
                }

                let gap: CGFloat = 1.5
                let totalGap = gap * CGFloat(max(0, barCount - 1))
                let barW = max(1.2, (size.width - totalGap) / CGFloat(max(1, barCount)))
                let midY = size.height * 0.5
                let maxHalfH = (size.height - 4) * 0.5

                var slicePlayedPath = Path()
                var sliceUnplayedPath = Path()
                var playedPath = Path()
                var hoverPath = Path()
                var unplayedPath = Path()

                for i in 0..<barCount {
                    let frac = Double(i) / Double(max(1, barCount - 1))
                    let amp: CGFloat = peaks.isEmpty
                        ? CGFloat(0.25 + 0.35 * abs(sin(Double(i) * 0.42)))
                        : max(0.10, CGFloat(peaks[i]) / 255.0)
                    let h = max(3.0, amp * maxHalfH * 2.0)
                    let x = CGFloat(i) * (barW + gap)
                    let rect = CGRect(x: x, y: midY - h * 0.5, width: barW, height: h)
                    let cr = barW * 0.5

                    let inSlice: Bool = {
                        guard let (iF, oF) = rangeFracs else { return false }
                        return frac >= iF && frac <= oF
                    }()
                    if inSlice {
                        if frac <= progress {
                            slicePlayedPath.addRoundedRect(in: rect, cornerSize: CGSize(width: cr, height: cr))
                        } else {
                            sliceUnplayedPath.addRoundedRect(in: rect, cornerSize: CGSize(width: cr, height: cr))
                        }
                    } else if frac <= progress {
                        playedPath.addRoundedRect(in: rect, cornerSize: CGSize(width: cr, height: cr))
                    } else if let hf = hoverFraction, abs(frac - hf) < 0.02 {
                        hoverPath.addRoundedRect(in: rect, cornerSize: CGSize(width: cr, height: cr))
                    } else {
                        unplayedPath.addRoundedRect(in: rect, cornerSize: CGSize(width: cr, height: cr))
                    }
                }

                if !unplayedPath.isEmpty { ctx.fill(unplayedPath, with: .color(Color.primary.opacity(0.22))) }
                if !hoverPath.isEmpty { ctx.fill(hoverPath, with: .color(Color.primary.opacity(0.45))) }
                if !playedPath.isEmpty { ctx.fill(playedPath, with: .color(Color.accentColor.opacity(0.95))) }
                if !sliceUnplayedPath.isEmpty { ctx.fill(sliceUnplayedPath, with: .color(Color.orange.opacity(0.65))) }
                if !slicePlayedPath.isEmpty { ctx.fill(slicePlayedPath, with: .color(Color.orange.opacity(0.96))) }

                let headX = max(1, min(size.width - 1, CGFloat(progress) * size.width))
                ctx.fill(
                    Path(roundedRect: CGRect(x: headX - 1, y: 1, width: 2, height: size.height - 2), cornerRadius: 1),
                    with: .color(Color.primary.opacity(0.9))
                )
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let pt):
                    hoverFraction = max(0, min(1, Double(pt.x / max(1, geo.size.width))))
                case .ended:
                    hoverFraction = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        guard duration > 0 else { return }
                        let f = max(0, min(1, Double(val.location.x / max(1, geo.size.width))))
                        onSeek(f * duration)
                    }
            )
        }
        .onReceive(AmbientAudioEngine.shared.$currentTime) { nextTime in
            currentTime = nextTime
        }
    }
}

private struct AmbientDockVolumePopoverView: View {
    private let audioEngine = AmbientAudioEngine.shared
    @ViewState private var volume: Float = AmbientAudioEngine.shared.volume
    @ViewState private var isMuted: Bool = AmbientAudioEngine.shared.isMuted

    var body: some View {
        HStack(spacing: 8) {
            Button {
                audioEngine.toggleMute()
            } label: {
                Image(systemName: AmbientAudioDockView.volumeSymbolName(isMuted: isMuted, volume: volume))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isMuted ? .orange : .primary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isMuted ? TroveL10n.t("audio.dock.unmute", fallback: "取消静音") : TroveL10n.t("audio.dock.mute", fallback: "静音"))
            .accessibilityLabel(isMuted ? TroveL10n.t("audio.dock.unmute", fallback: "取消静音") : TroveL10n.t("audio.dock.mute", fallback: "静音"))

            Slider(
                value: Binding(
                    get: { Double(isMuted ? 0 : volume) },
                    set: { next in
                        audioEngine.volume = Float(next)
                    }
                ),
                in: 0...1
            )
            .controlSize(.small)
            .frame(width: 110)

            Text("\(Int((isMuted ? 0 : volume) * 100))%")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .onReceive(AmbientAudioEngine.shared.$volume) { next in
            if volume != next { volume = next }
        }
        .onReceive(AmbientAudioEngine.shared.$isMuted) { next in
            if isMuted != next { isMuted = next }
        }
    }
}

private struct AmbientDockStemsPopoverView: View {
    private let audioEngine = AmbientAudioEngine.shared
    @ViewState private var stems: [AudioStemTrack] = AmbientAudioEngine.shared.stems

    var body: some View {
        let anySolo = stems.contains(where: { $0.isAvailable && $0.isSolo })
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(TroveL10n.t("audio.stems.mixer_title", fallback: "多轨 Stem 调音台"), systemImage: "slider.vertical.3")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(stems.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            Divider()
            ForEach(stems) { stem in
                let isAudible = stem.isAvailable && !stem.isMuted && (!anySolo || stem.isSolo)
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(stem.label)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(stem.isAvailable ? (isAudible ? .primary : .secondary) : .tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        AmbientDockStemLevelBar(stemId: stem.id, isAudible: isAudible)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Button("S") {
                        audioEngine.toggleStemSolo(id: stem.id)
                    }
                    .buttonStyle(.plain)
                    .disabled(!stem.isAvailable)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(stem.isSolo ? .black : .secondary)
                    .frame(width: 22, height: 20)
                    .background(stem.isSolo ? Color.yellow : TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))

                    Button("M") {
                        audioEngine.toggleStemMute(id: stem.id)
                    }
                    .buttonStyle(.plain)
                    .disabled(!stem.isAvailable)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(stem.isMuted ? .white : .secondary)
                    .frame(width: 22, height: 20)
                    .background(stem.isMuted ? Color.red.opacity(0.85) : TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .opacity(stem.isAvailable ? 1.0 : 0.52)
            }
        }
        .padding(12)
        .frame(width: 280)
        .onReceive(AmbientAudioEngine.shared.$stems) { next in
            if stems != next { stems = next }
        }
    }
}

private struct AmbientDockStemLevelBar: View {
    let stemId: String
    let isAudible: Bool

    @ViewState private var liveLevel: CGFloat = 0

    var body: some View {
        GeometryReader { mGeo in
            ZStack(alignment: .leading) {
                Capsule().fill(TroveGlassTokens.controlSurfaceFill)
                Capsule()
                    .fill(liveLevel > 0.85 ? Color.orange : Color.pink.opacity(0.85))
                    .frame(width: max(0, mGeo.size.width * (isAudible ? liveLevel : 0)))
            }
        }
        .frame(height: 3.5)
        .onReceive(AmbientAudioEngine.shared.$stemLevels) { levels in
            let next = CGFloat(levels[stemId] ?? 0)
            if liveLevel != next {
                liveLevel = next
            }
        }
    }
}
