import AppKit
import CoreGraphics
import Foundation
import Metal
import SwiftUI
import UniformTypeIdentifiers

// MARK: - SwiftUI Wrapper + Built-In Interactive Loupe Minimap & RGB Histogram HUD

private struct MetalMediaStageHostRepresentable: NSViewRepresentable {
    @ObservedObject var controller: MetalMediaStageController
    var onHostWindowChanged: ((NSWindow?) -> Void)? = nil

    @MainActor
    final class Coordinator {
        struct RenderSyncSnapshot: Equatable {
            let controllerID: ObjectIdentifier
            let backdropStyle: StageBackdropStyle
            let hdrDisplayMode: WallHDRDisplayMode
            let compareMode: StageCompareMode
            let splitPosition: Float
            let onionOpacity: Float
            let showZebras: Bool
            let showFocusPeaking: Bool
            let focusPeakingSensitivity: Float
            let channelMode: StageChannelMode
            let pixelArtNearest: Bool
            let tileMode3x3: Bool
            let tileOffsetX: Float
            let tileOffsetY: Float
            let showTileSeamCrosshair: Bool
            let rotationDegrees: Double
            let differenceMetric: StageDifferenceMetric
            let elZoneEnabled: Bool
            let softProofEnabled: Bool
            let softProofProfileId: String?
            let softProofIntent: SoftProofRenderingIntent
            let softProofSimulatePaperWhite: Bool
            let showOutOfGamut: Bool
            let gamutThresholdDE: Float
        }

        var lastSnapshot: RenderSyncSnapshot?

        static func capture(_ controller: MetalMediaStageController) -> RenderSyncSnapshot {
            RenderSyncSnapshot(
                controllerID: ObjectIdentifier(controller),
                backdropStyle: controller.backdropStyle,
                hdrDisplayMode: controller.hdrDisplayMode,
                compareMode: controller.compareMode,
                splitPosition: controller.splitPosition,
                onionOpacity: controller.onionOpacity,
                showZebras: controller.showZebras,
                showFocusPeaking: controller.showFocusPeaking,
                focusPeakingSensitivity: controller.focusPeakingSensitivity,
                channelMode: controller.channelMode,
                pixelArtNearest: controller.pixelArtNearest,
                tileMode3x3: controller.tileMode3x3,
                tileOffsetX: controller.tileOffset.x,
                tileOffsetY: controller.tileOffset.y,
                showTileSeamCrosshair: controller.showTileSeamCrosshair,
                rotationDegrees: controller.rotationDegrees,
                differenceMetric: controller.differenceMetric,
                elZoneEnabled: controller.elZoneEnabled,
                softProofEnabled: controller.softProofEnabled,
                softProofProfileId: controller.softProofProfile?.id,
                softProofIntent: controller.softProofIntent,
                softProofSimulatePaperWhite: controller.softProofSimulatePaperWhite,
                showOutOfGamut: controller.showOutOfGamut,
                gamutThresholdDE: controller.gamutThresholdDE
            )
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MetalMediaStageNSView {
        let view = MetalMediaStageNSView(frame: .zero, controller: controller)
        view.onHostWindowChanged = onHostWindowChanged
        context.coordinator.lastSnapshot = Coordinator.capture(controller)
        controller.attachStageView(view)
        return view
    }

    func updateNSView(_ nsView: MetalMediaStageNSView, context: Context) {
        nsView.onHostWindowChanged = onHostWindowChanged
        let snapshot = Coordinator.capture(controller)
        let controllerChanged = (nsView.controller !== controller)
        if controllerChanged {
            nsView.controller = controller
            controller.attachStageView(nsView)
        }
        guard controllerChanged || context.coordinator.lastSnapshot != snapshot else {
            return
        }
        context.coordinator.lastSnapshot = snapshot
        nsView.syncFromController()
    }

    static func dismantleNSView(_ nsView: MetalMediaStageNSView, coordinator: Coordinator) {
        nsView.teardown()
    }
}

private struct MetalMediaStageOverlaysView: View {
    @ObservedObject var controller: MetalMediaStageController
    var loupeThumbnail: NSImage? = nil

    var body: some View {
        ZStack {
            // Top-center Difference Compare metric switcher (ONLY when compareMode == .difference)
            if controller.compareMode == .difference {
                StageDifferenceMetricOverlay(controller: controller)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }

            // Top-right ColorSync Soft-Proofing HUD (0 default chrome; ONLY when toggled via ⇧S)
            if controller.softProofEnabled {
                StageSoftProofFloatingHUD(controller: controller)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }

            // Top-left Live Optical Cursor Probe HUD (0 default chrome; ONLY when toggled via ⇧O)
            if controller.showOpticalProbe {
                StageOpticalProbeHUD(controller: controller)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }

            // On-demand GPU Optical Scopes & EL Zone ±6 EV Legend (0 default chrome, 0 B VRAM when off)
            MetalScopeOverlayHUD(
                controller: controller.scopeController,
                alignment: controller.showHistogram ? .bottomTrailing : .bottomLeading
            )

            // Bottom-left real-time Compute RGB + Luma Histogram HUD
            if controller.showHistogram {
                VStack {
                    Spacer()
                    HStack {
                        StageHistogramHUDView(data: controller.histogram)
                            .padding(14)
                        Spacer()
                    }
                }
                .allowsHitTesting(false)
            }

            // Bottom-right interactive Loupe navigation minimap (visible when zoomed past Fit)
            if controller.showLoupe && controller.zoomScale > 1.05 {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        StageLoupeMinimapView(
                            controller: controller,
                            thumbnail: loupeThumbnail
                        )
                        .padding(14)
                    }
                }
            }
        }
    }
}

/// Unified high-performance Metal media stage for Lightbox static inspection and Compare 2.0.
/// Features: L2 shared-texture zero-flash handoff, 120 Hz StageCameraPhysics cursor-anchored zoom,
/// 3-zone adaptive optical filtering (4x Aniso Mipmap / 5-tap Catmull-Rom / AA Pixel Box + Grid),
/// >8192px 2px-apron mipmapped HDR tiled pyramid with 120ms crossfade, Compute RGB histogram,
/// clipping zebras, focus peaking, Loupe minimap, GPU Optical Scopes (`⌥W`/`⌥P`/`⌥E`/`⌥D`),
/// ColorSync 33³ Soft-Proofing (`⇧S`), Live Optical Probe (`⇧O`), and Split/Onion/ΔE00 Compare (`⇧D`).
struct MetalMediaStageView: View {
    let controller: MetalMediaStageController
    var loupeThumbnail: NSImage? = nil
    var enableScopeShortcuts: Bool = true
    @StateObject private var shortcutMonitor = StageScopeShortcutMonitor()

    var body: some View {
        ZStack {
            MetalMediaStageHostRepresentable(controller: controller) { win in
                shortcutMonitor.hostWindow = win
            }
            MetalMediaStageOverlaysView(controller: controller, loupeThumbnail: loupeThumbnail)
        }
        .onAppear {
            guard enableScopeShortcuts else { return }
            let stageCtrl = controller
            shortcutMonitor.hostWindow = stageCtrl.stageView?.window ?? NSApp.keyWindow
            shortcutMonitor.attach(scopeController: stageCtrl.scopeController, onExtendedKey: { [weak stageCtrl] event in
                guard let stageCtrl else { return false }
                let hasShift = event.modifierFlags.contains(.shift)
                guard hasShift,
                      let ch = event.charactersIgnoringModifiers?.lowercased(),
                      ch.count == 1
                else { return false }
                switch ch {
                case "s":
                    stageCtrl.toggleSoftProof()
                    return true
                case "o":
                    stageCtrl.toggleOpticalProbe()
                    return true
                case "d":
                    if stageCtrl.compareMode == .difference {
                        stageCtrl.toggleDifferenceMetric()
                        return true
                    }
                    return false
                default:
                    return false
                }
            })
        }
        .onDisappear {
            shortcutMonitor.detach()
            controller.releaseInstrumentsGPU()
        }
    }
}

// MARK: - On-Demand ColorSync Soft-Proofing, CIEDE2000 ΔE00 & Optical Cursor Probe HUDs (0 Default Chrome)

private struct StageDifferenceMetricOverlay: View {
    @ObservedObject var controller: MetalMediaStageController

    var body: some View {
        HStack(spacing: 8) {
            Picker("", selection: $controller.differenceMetric) {
                ForEach(StageDifferenceMetric.allCases) { m in
                    Text(m.shortLabel).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 248)
            .controlSize(.small)

            if controller.differenceMetric == .ciede2000 {
                HStack(spacing: 4) {
                    Text("0")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    LinearGradient(
                        colors: [
                            Color(red: 0.01, green: 0.00, blue: 0.03),
                            Color(red: 0.25, green: 0.06, blue: 0.45),
                            Color(red: 0.72, green: 0.22, blue: 0.48),
                            Color(red: 0.99, green: 0.62, blue: 0.42),
                            Color(red: 0.99, green: 0.99, blue: 0.75),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 72, height: 8)
                    .clipShape(Capsule())
                    Text("12+ ΔE00")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .troveDarkStageGlassCard(cornerRadius: 10, interactive: false)
    }
}

private struct StageSoftProofFloatingHUD: View {
    @ObservedObject var controller: MetalMediaStageController
    @ViewState private var availableProfiles: [SoftProofProfileDescriptor] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "printer.filled.and.paper")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(TroveL10n.t("softproof.hud.title", fallback: "ColorSync 软打样"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                if let prof = controller.softProofProfile {
                    Text(prof.colorSpace.badgeText)
                        .font(.caption2.monospaced().weight(.bold))
                        .foregroundStyle(prof.colorSpace == .cmyk ? .orange : .cyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((prof.colorSpace == .cmyk ? Color.orange : Color.cyan).opacity(0.16), in: Capsule())
                }
                Spacer(minLength: 4)
                Button {
                    controller.toggleSoftProof()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("softproof.action.close", fallback: "关闭软打样并释放 3D LUT 显存 (⇧S)"))
                .accessibilityLabel(TroveL10n.t("softproof.action.close", fallback: "关闭软打样并释放 3D LUT 显存 (⇧S)"))
            }

            HStack(spacing: 8) {
                Menu {
                    ForEach(availableProfiles) { prof in
                        Button {
                            controller.setSoftProofProfile(prof)
                        } label: {
                            HStack {
                                Text("[\(prof.colorSpace.badgeText)] \(prof.name)")
                                if controller.softProofProfile?.id == prof.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button {
                        pickCustomICCProfile()
                    } label: {
                        Label(TroveL10n.t("softproof.action.load_custom", fallback: "载入自定义 ICC 文件…"), systemImage: "folder")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(controller.softProofProfile?.name ?? TroveL10n.t("softproof.profile.pick", fallback: "选择目标 ICC"))
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: 168, alignment: .leading)
                }
                .menuStyle(.borderlessButton)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(TroveGlassTokens.darkStageSurfaceFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                Picker("", selection: $controller.softProofIntent) {
                    ForEach(SoftProofRenderingIntent.allCases) { intent in
                        Text(intent.label).tag(intent)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 92)
            }

            HStack(spacing: 12) {
                Toggle(isOn: $controller.showOutOfGamut) {
                    Text(TroveL10n.t("softproof.toggle.oog", fallback: "超色域热图 (ΔE>2.3)"))
                        .font(.caption2)
                }
                .toggleStyle(.checkbox)
                .controlSize(.small)

                Toggle(isOn: $controller.softProofSimulatePaperWhite) {
                    Text(TroveL10n.t("softproof.toggle.paper_white", fallback: "模拟纸白"))
                        .font(.caption2)
                }
                .toggleStyle(.checkbox)
                .controlSize(.small)
            }

            if let err = controller.softProofError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(12)
        .frame(width: 288)
        .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)
        .onAppear {
            if availableProfiles.isEmpty {
                availableProfiles = ColorSyncSoftProofEngine.shared.availableProfiles()
            }
        }
    }

    private func pickCustomICCProfile() {
        var types: [UTType] = []
        if let icc = UTType(filenameExtension: "icc") { types.append(icc) }
        if let icm = UTType(filenameExtension: "icm") { types.append(icm) }
        TroveFilePanel.beginChooseFile(
            title: TroveL10n.t("softproof.panel.title", fallback: "选择自定义 ColorSync ICC 配置文件"),
            allowedContentTypes: types.isEmpty ? [.data] : types
        ) { url in
            if let desc = ColorSyncSoftProofEngine.shared.inspectProfile(at: url) {
                if !availableProfiles.contains(where: { $0.id == desc.id }) {
                    availableProfiles.insert(desc, at: 0)
                }
                controller.setSoftProofProfile(desc)
            } else {
                controller.softProofError = TroveL10n.t("softproof.err.invalid_icc", fallback: "所选文件不是有效的 RGB / CMYK / Grayscale ICC 配置")
            }
        }
    }
}

private struct StageOpticalProbeHUD: View {
    @ObservedObject var controller: MetalMediaStageController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "eyedropper.halffull")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.cyan)
                Text(TroveL10n.t("probe.hud.title", fallback: "光学探针"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                if let r = controller.opticalProbeReadout {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Color(red: Double(r.encodedP3.x), green: Double(r.encodedP3.y), blue: Double(r.encodedP3.z)))
                        .frame(width: 14, height: 14)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.35), lineWidth: 0.5)
                        )
                    Text(r.hexCode)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button {
                    controller.toggleOpticalProbe()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("probe.action.close", fallback: "关闭实时光学光标探针 (⇧O)"))
                .accessibilityLabel(TroveL10n.t("probe.action.close", fallback: "关闭实时光学光标探针 (⇧O)"))
            }

            if let r = controller.opticalProbeReadout {
                HStack(spacing: 10) {
                    Text(String(format: "%.1f nits", r.nits))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.orange)
                    Text(String(format: "%+.2f EV", r.relativeEV))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.cyan)
                    Text("(\(r.pixelCoord.x), \(r.pixelCoord.y))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(String(format: "OKLCH  L %.3f · C %.3f · h %.1f°", r.oklch.x, r.oklch.y, r.oklch.z))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.primary)

                if r.hasSecondary {
                    HStack(spacing: 10) {
                        Text(String(format: "ΔE00 %.2f", r.deltaE2000))
                            .font(.caption2.monospacedDigit().weight(.bold))
                            .foregroundStyle(r.deltaE2000 >= 2.3 ? .pink : .green)
                        Text(String(format: "ΔEV %+.2f", r.deltaEV))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(String(format: "B %.1f nits", r.secondaryNits))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(TroveL10n.t("probe.hud.hover_hint", fallback: "将指针移至画布上实时采样线性 nits / EV / OKLCH"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(width: 268)
        .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)
    }
}

// MARK: - Real-Time RGB Histogram HUD View

struct StageHistogramHUDView: View {
    let data: StageHistogramData
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = (colorScheme == .dark)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(TroveL10n.t("lightbox.inspect.histogram_a11y", fallback: "RGB 直方图"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                if data.isHDR {
                    Text("HDR")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(isDark ? .yellow : .orange)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.18), in: Capsule())
                }
                Spacer()
                if data.clippedHighlightsRatio > 0.01 {
                    Text(String(format: "高光 %.1f%%", data.clippedHighlightsRatio * 100))
                        .font(.system(size: 9).monospacedDigit())
                        .foregroundStyle(.red.opacity(0.9))
                }
                if data.clippedShadowsRatio > 0.01 {
                    Text(String(format: "暗部 %.1f%%", data.clippedShadowsRatio * 100))
                        .font(.system(size: 9).monospacedDigit())
                        .foregroundStyle(isDark ? Color.cyan.opacity(0.9) : Color.blue.opacity(0.9))
                }
            }

            Canvas { ctx, size in
                func drawChannel(_ bins: [Float], color: Color) {
                    guard bins.count == 256 else { return }
                    var path = Path()
                    path.move(to: CGPoint(x: 0, y: size.height))
                    for i in 0..<256 {
                        let x = CGFloat(i) / 255.0 * size.width
                        let y = size.height * (1.0 - CGFloat(min(1.0, max(0.0, bins[i]))))
                        path.addLine(to: CGPoint(x: x, y: y))
                    }
                    path.addLine(to: CGPoint(x: size.width, y: size.height))
                    path.closeSubpath()
                    ctx.fill(path, with: .color(color))
                }
                drawChannel(data.luma, color: isDark ? .white.opacity(0.22) : .black.opacity(0.16))
                drawChannel(data.red, color: .red.opacity(0.42))
                drawChannel(data.green, color: .green.opacity(0.42))
                drawChannel(data.blue, color: .blue.opacity(0.42))
            }
            .frame(width: 204, height: 68)
        }
        .padding(10)
        .frame(width: 224)
        .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)
    }
}

// MARK: - Interactive Loupe Navigation Minimap

struct StageLoupeMinimapView: View {
    @ObservedObject var controller: MetalMediaStageController
    let thumbnail: NSImage?
    @ViewState private var lazyThumbnail: NSImage? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = (colorScheme == .dark)
        let aspect = max(0.35, min(2.8, controller.imagePixelSize.width / max(1.0, controller.imagePixelSize.height)))
        let mapW: CGFloat = aspect >= 1.0 ? 148.0 : max(68.0, 112.0 * aspect)
        let mapH: CGFloat = aspect >= 1.0 ? max(64.0, 148.0 / aspect) : 112.0

        let backingScale = controller.stageView?.effectiveBackingScale ?? 2.0
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: controller.imagePixelSize,
            viewportSize: controller.viewportSize,
            backingScaleFactor: backingScale,
            rotationDegrees: controller.rotationDegrees
        )
        let drawW = max(1.0, metrics.fittedPointSize.width * controller.zoomScale)
        let drawH = max(1.0, metrics.fittedPointSize.height * controller.zoomScale)
        let visFracW = min(1.0, max(0.05, controller.viewportSize.width / drawW))
        let visFracH = min(1.0, max(0.05, controller.viewportSize.height / drawH))
        let boxW = mapW * visFracW
        let boxH = mapH * visFracH

        let normPanX = -controller.panOffset.width / drawW
        let normPanY = -controller.panOffset.height / drawH
        let boxCenterX = max(boxW * 0.5, min(mapW - boxW * 0.5, mapW * (0.5 + normPanX)))
        let boxCenterY = max(boxH * 0.5, min(mapH - boxH * 0.5, mapH * (0.5 + normPanY)))
        let activeThumb = thumbnail ?? lazyThumbnail
        let thumbTaskId = "\(controller.primaryItemId ?? "")|\(controller.primaryPath ?? "")|\(thumbnail != nil ? 1 : 0)"

        ZStack {
            if let thumb = activeThumb {
                Image(nsImage: thumb)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: mapW, height: mapH)
                    .clipped()
            } else {
                TroveGlassTokens.stageWellFill
                    .frame(width: mapW, height: mapH)
            }

            Rectangle()
                .strokeBorder(Color.accentColor, lineWidth: 1.75)
                .background(Color.accentColor.opacity(0.14))
                .frame(width: boxW, height: boxH)
                .position(x: boxCenterX, y: boxCenterY)
        }
        .frame(width: mapW, height: mapH)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.16), radius: 8, y: 3)
        .task(id: thumbTaskId) {
            guard thumbnail == nil, let path = controller.primaryPath, !path.isEmpty else {
                lazyThumbnail = nil
                return
            }
            let itemId = controller.primaryItemId ?? path
            if let hit = AsyncThumbnailCache.shared.cachedImage(itemId: itemId, path: path, maxPixel: 256) {
                lazyThumbnail = hit
                return
            }
            let decoded = await AsyncThumbnailCache.shared.loadThumbnail(itemId: itemId, path: path, maxPixel: 256)
            if !Task.isCancelled {
                lazyThumbnail = decoded
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { val in
                    let nx = max(0.0, min(1.0, val.location.x / max(1.0, mapW))) - 0.5
                    let ny = max(0.0, min(1.0, val.location.y / max(1.0, mapH))) - 0.5
                    controller.setPan(CGSize(width: -nx * drawW, height: -ny * drawH))
                }
        )
    }
}
