import SwiftUI

// MARK: - Metal Stage HUD Controls

/// Isolated zoom cluster observing `MetalMediaStageController` directly so pinch/pan/1:1
/// never triggers rebuilds of root `LightboxOverlayView`, `topHUD`, `bottomTriageBar`, or `lightboxFilmstrip`.
struct LightboxZoomControlsCluster: View {
    @ObservedObject var controller: MetalMediaStageController
    let isStaticImage: Bool
    let fallbackPixelSize: CGSize
    let animatedViewportSize: CGSize
    let rotationDegrees: Double
    let backingScale: CGFloat
    let animationsEnabled: Bool
    let reduceMotion: Bool
    @Binding var animatedZoomScale: CGFloat
    @Binding var animatedBaseZoomScale: CGFloat
    @Binding var animatedIsOneToOne: Bool
    let onToggleAnimatedOneToOne: () -> Void

    var body: some View {
        let px: CGSize = {
            if isStaticImage && controller.imagePixelSize.width > 0 && controller.imagePixelSize.height > 0 {
                return controller.imagePixelSize
            }
            return fallbackPixelSize
        }()
        let vp: CGSize = {
            if isStaticImage && controller.viewportSize.width > 0 && controller.viewportSize.height > 0 {
                return controller.viewportSize
            }
            return animatedViewportSize
        }()
        let rot = isStaticImage ? controller.rotationDegrees : rotationDegrees
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: px,
            viewportSize: vp,
            backingScaleFactor: backingScale,
            rotationDegrees: rot
        )
        let activeZoom = isStaticImage ? controller.zoomScale : animatedZoomScale
        let activeOneToOne = isStaticImage ? controller.isOneToOneMode : animatedIsOneToOne
        let actualRatio = metrics.fitToActualRatio * activeZoom
        let fitPct = max(1, Int((metrics.fitToActualRatio * 100.0).rounded()))
        let actualPct = max(1, Int((actualRatio * 100.0).rounded()))
        let showingOneToOne = activeOneToOne || (abs(actualRatio - 1.0) < 0.015 && abs(activeZoom - 1.0) > 0.015)
        let showingFit = !activeOneToOne && abs(activeZoom - 1.0) < 0.015
        let minZoom = min(0.25, max(0.08, metrics.oneToOneZoomScale * 0.5))
        let maxZoom = max(12.0, metrics.oneToOneZoomScale * 4.0)

        HStack(spacing: 4) {
            TroveGlassIconButton(
                systemImage: "minus.magnifyingglass",
                size: 28,
                iconSize: 12.5,
                isCircular: true,
                darkStage: true
            ) {
                if isStaticImage {
                    controller.zoomByStep(direction: -1)
                } else {
                    let stepFactor = CGFloat(pow(2.0, 1.0 / 3.0))
                    troveWithAnimation(enabled: animationsEnabled, reduceMotion: reduceMotion, TroveMotion.subtleState) {
                        animatedIsOneToOne = false
                        animatedZoomScale = max(minZoom, animatedZoomScale / stepFactor)
                        animatedBaseZoomScale = animatedZoomScale
                    }
                }
            }
            .help(TroveL10n.t("lightbox.zoom.out", fallback: "缩小 (⌘-)"))
            .accessibilityLabel(TroveL10n.t("lightbox.zoom.out", fallback: "缩小"))

            LightboxZoomPillButton(
                isDecoding: isStaticImage && controller.isDecodingFullRes,
                showingOneToOne: showingOneToOne,
                showingFit: showingFit,
                fitPct: fitPct,
                actualPct: actualPct,
                onToggle: {
                    if isStaticImage {
                        controller.toggleOneToOne()
                    } else {
                        onToggleAnimatedOneToOne()
                    }
                }
            )

            TroveGlassIconButton(
                systemImage: "plus.magnifyingglass",
                size: 28,
                iconSize: 12.5,
                isCircular: true,
                darkStage: true
            ) {
                if isStaticImage {
                    controller.zoomByStep(direction: 1)
                } else {
                    let stepFactor = CGFloat(pow(2.0, 1.0 / 3.0))
                    troveWithAnimation(enabled: animationsEnabled, reduceMotion: reduceMotion, TroveMotion.subtleState) {
                        let next = min(maxZoom, animatedZoomScale * stepFactor)
                        animatedZoomScale = next
                        animatedBaseZoomScale = next
                        animatedIsOneToOne = abs(next - metrics.oneToOneZoomScale) <= 0.02
                    }
                }
            }
            .help(TroveL10n.t("lightbox.zoom.in", fallback: "放大 (⌘+)"))
            .accessibilityLabel(TroveL10n.t("lightbox.zoom.in", fallback: "放大"))
        }
    }
}

struct LightboxStaticResolutionLabel: View {
    @ObservedObject var controller: MetalMediaStageController
    let fallbackWidth: Double?
    let fallbackHeight: Double?

    var body: some View {
        let text: String? = {
            if controller.imagePixelSize.width > 0 && controller.imagePixelSize.height > 0 {
                return "\(Int(controller.imagePixelSize.width.rounded())) × \(Int(controller.imagePixelSize.height.rounded()))"
            }
            if let w = fallbackWidth, let h = fallbackHeight, w > 0, h > 0 {
                return "\(Int(w.rounded())) × \(Int(h.rounded()))"
            }
            return nil
        }()
        if let text {
            Text(text)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

private struct LightboxZoomPillButton: View {
    let isDecoding: Bool
    let showingOneToOne: Bool
    let showingFit: Bool
    let fitPct: Int
    let actualPct: Int
    let onToggle: () -> Void

    var body: some View {
        let labelText: String = {
            if showingOneToOne {
                return TroveL10n.t("lightbox.zoom.one_to_one", fallback: "1:1 原像素")
            }
            if showingFit {
                return TroveL10n.f("lightbox.zoom.fit_fmt", fallback: "适应 %d%%", fitPct)
            }
            return "\(actualPct)%"
        }()

        Button(action: onToggle) {
            HStack(spacing: 4) {
                if isDecoding {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(labelText)
                    .font(.caption.monospacedDigit().weight(showingOneToOne ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(showingOneToOne ? Color.white : Color.primary)
            .padding(.horizontal, 10)
            .frame(minWidth: 80)
            .frame(height: 26)
            .background(
                showingOneToOne ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        showingOneToOne ? Color.white.opacity(0.24) : TroveGlassTokens.darkStageBorder,
                        lineWidth: 0.5
                    )
                    .allowsHitTesting(false)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .fixedSize(horizontal: true, vertical: false)
        .help(
            showingOneToOne
                ? TroveL10n.t("lightbox.zoom.fit_help", fallback: "恢复适应窗口 (Z / ⌘0)")
                : TroveL10n.t("lightbox.zoom.one_to_one_help", fallback: "切换 1:1 原像素查看细节 (Z / ⌘1)")
        )
        .accessibilityLabel(labelText)
    }
}

struct LightboxCircularMenuLabel: View, Equatable {
    let systemImage: String
    var isActive: Bool = false
    var isDisabled: Bool = false
    var activeTint: Color = .accentColor

    static func == (lhs: LightboxCircularMenuLabel, rhs: LightboxCircularMenuLabel) -> Bool {
        lhs.systemImage == rhs.systemImage
            && lhs.isActive == rhs.isActive
            && lhs.isDisabled == rhs.isDisabled
            && lhs.activeTint == rhs.activeTint
    }

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var isHovered: Bool = false

    private var useDarkStageInk: Bool {
        colorScheme == .dark
    }

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(foregroundColor)
            .frame(width: 28, height: 28)
            .background(Circle().fill(backgroundColor))
            .contentShape(Circle())
            .opacity(isDisabled ? 0.42 : 1.0)
            .onHover { hovering in
                isHovered = hovering
            }
            .troveMotion(TroveMotion.hover, value: isHovered)
    }

    private var foregroundColor: Color {
        if isActive { return activeTint }
        if useDarkStageInk { return isHovered ? Color.white : Color.white.opacity(0.82) }
        return isHovered ? Color.primary : Color.secondary
    }

    private var backgroundColor: Color {
        if isDisabled { return .clear }
        if isActive { return activeTint.opacity(isHovered ? 0.22 : 0.14) }
        if isHovered {
            return useDarkStageInk ? TroveGlassTokens.darkStageHoverFill : TroveGlassTokens.rowHoverFill
        }
        return .clear
    }
}

struct LightboxInspectToggleButton: View {
    @ObservedObject var controller: MetalMediaStageController
    @Binding var isManuallyExpanded: Bool
    @Binding var userDismissedAuto: Bool
    let hasAutoContext: Bool

    private var isAutoContext: Bool {
        hasAutoContext || controller.isSVGAsset || controller.isRAWAsset || controller.companionPreviewPath != nil
    }

    private var isStripVisible: Bool {
        isManuallyExpanded || (isAutoContext && !userDismissedAuto)
    }

    private var hasActiveInspectModes: Bool {
        controller.channelMode != .rgb
            || controller.showHistogram
            || controller.showZebras
            || controller.showFocusPeaking
            || controller.pixelArtNearest
            || controller.tileMode3x3
            || controller.compareMode != .single
            || (controller.isRAWAsset && controller.rawDecodeMode == .linear16BitFull)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            TroveGlassIconButton(
                systemImage: "slider.horizontal.3",
                size: 28,
                iconSize: 12.5,
                isCircular: true,
                isActive: isStripVisible || hasActiveInspectModes,
                darkStage: true
            ) {
                if isStripVisible {
                    isManuallyExpanded = false
                    userDismissedAuto = true
                } else {
                    isManuallyExpanded = true
                    userDismissedAuto = false
                }
            }
            .help(TroveL10n.t("lightbox.inspect.toggle_help", fallback: "专业图像检视栏（通道 / 直方图 / 斑马纹 / 对焦峰值 / 像素 / 平铺）"))
            .accessibilityLabel(TroveL10n.t("lightbox.inspect.toggle_a11y", fallback: "显示或隐藏专业图像检视栏"))

            if hasActiveInspectModes && !isStripVisible {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 6, height: 6)
                    .offset(x: -3, y: 3)
                    .allowsHitTesting(false)
            }
        }
    }
}

struct LightboxHDRMicroBadge: View {
    @ObservedObject var controller: MetalMediaStageController

    var body: some View {
        if controller.isHDRAsset {
            Text("HDR")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.orange)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Color.orange.opacity(0.16), in: Capsule())
        }
    }
}

struct LightboxMetalFaceOverlayAnchor: View {
    let appState: AppState
    @ObservedObject var stageController: MetalMediaStageController
    let itemId: String
    let fallbackPixelSize: CGSize
    let backingScale: CGFloat
    let rotationDegrees: Double
    let highlightedPersonId: String?
    @Binding var editingFaceOverlay: FaceOverlayInfo?
    @Binding var faceNameDraft: String

    var body: some View {
        let vp = stageController.viewportSize
        let px = (stageController.imagePixelSize.width > 0 && stageController.imagePixelSize.height > 0)
            ? stageController.imagePixelSize
            : fallbackPixelSize
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: px,
            viewportSize: vp,
            backingScaleFactor: backingScale,
            rotationDegrees: rotationDegrees
        )
        let drawW = max(1, metrics.unrotatedFittedPointSize.width * stageController.zoomScale)
        let drawH = max(1, metrics.unrotatedFittedPointSize.height * stageController.zoomScale)

        LightboxFaceOverlayLayer(
            appState: appState,
            faceEngine: appState.faceEngine,
            itemId: itemId,
            rotationDegrees: rotationDegrees,
            highlightedPersonId: highlightedPersonId,
            editingFaceOverlay: $editingFaceOverlay,
            faceNameDraft: $faceNameDraft
        )
        .frame(width: drawW, height: drawH)
        .rotationEffect(.degrees(rotationDegrees))
        .offset(stageController.panOffset)
    }
}

struct LightboxCloudHydrationPill: View {
    let appState: AppState
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject var hydration: ICloudHydrationManager
    @ObservedObject var metalStageController: MetalMediaStageController
    @ObservedObject var videoController: LightboxVideoController
    let itemId: String
    let onDownload: () -> Void

    init(
        appState: AppState,
        hydration: ICloudHydrationManager,
        metalStageController: MetalMediaStageController,
        videoController: LightboxVideoController,
        itemId: String,
        onDownload: @escaping () -> Void
    ) {
        self.appState = appState
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self.hydration = hydration
        self.metalStageController = metalStageController
        self.videoController = videoController
        self.itemId = itemId
        self.onDownload = onDownload
    }

    var body: some View {
        let res = appState.cloudResidency(forItemId: itemId)
        let isDownloading = hydration.activeItemIds.contains(itemId) || res.isDownloading
        let isAwaiting = metalStageController.isAwaitingCloudHydration
            || videoController.isAwaitingCloudVideo
            || res.isCloudOnly
            || isDownloading

        if isAwaiting {
            HStack(spacing: 10) {
                if isDownloading {
                    let progress = hydration.progressByItemId[itemId] ?? res.downloadProgress ?? 0
                    ProgressView()
                        .controlSize(.mini)
                    Text(
                    TroveL10n.f(
                        "lightbox.icloud.downloading_pct",
                        fallback: "正在从 iCloud 下载原文件 · %lld%%",
                        Int((progress * 100).rounded())
                    )
                )
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                        appState.cancelHydration(ids: [itemId])
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "icloud.and.arrow.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(res.label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    TroveGlassPillButton(
                        title: TroveL10n.t("icloud.action.download_original", fallback: "下载原文件"),
                        style: .accent,
                        compact: true
                    ) {
                        onDownload()
                    }
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 36)
            .troveDarkStageGlassPill(interactive: false)
        }
    }
}
