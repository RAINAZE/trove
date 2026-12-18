import SwiftUI

// MARK: - Video Lens Layer-2 Liquid Glass Top Bar

/// Contextual Layer-2 floating Liquid Glass control bar for the Video Workspace Lens.
/// Fits strictly inside Trove's 2-layer floating chrome budget matching `FontLensTopBarView` & `LUTLensTopBarView`.
struct VideoLensTopBarView: View {
    let appState: AppState
    @ObservedObject var videoLens: VideoLensState
    @ObservedObject var lensState: WorkspaceLensState
    @ObservedObject private var searchDSL: SearchDSLStore
    var maxWidth: CGFloat

    init(
        appState: AppState,
        videoLens: VideoLensState,
        lensState: WorkspaceLensState,
        maxWidth: CGFloat
    ) {
        self.appState = appState
        self.videoLens = videoLens
        self.lensState = lensState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self.maxWidth = maxWidth
    }

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var compactLayout: Bool { maxWidth < 960 }
    private var ultraCompactLayout: Bool { maxWidth < 720 }

    private var inactiveChipFill: Color {
        reduceTransparency ? Color(nsColor: .controlBackgroundColor) : TroveGlassTokens.controlSurfaceFill
    }

    private var activeChipFill: Color {
        reduceTransparency ? Color.accentColor.opacity(0.24) : TroveGlassTokens.rowSelectedFill
    }

    private var chipBorderColor: Color {
        reduceTransparency ? Color(nsColor: .separatorColor) : Color.clear
    }

    var body: some View {
        HStack(spacing: compactLayout ? 5 : 7) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: compactLayout ? 5 : 7) {
                    // Left: Aspect ratio quick pills (or compact menu on narrow viewports)
                    if ultraCompactLayout {
                        aspectRatioMenu
                    } else {
                        aspectRatioPills
                    }

                    capsuleDivider

                    // Middle: Technical faceted dropdown menus (Duration · FPS · Resolution · Tech)
                    durationMenu
                    fpsMenu
                    resolutionMenu
                    techMultiMenu

                    if videoLens.isAnyFilterActive {
                        resetFiltersButton
                    }

                    capsuleDivider

                    // Right: Collector Shuffle & Highlight Reel + Display Mode + Hover-Audio
                    shuffleVideoButton
                    highlightReelButton

                    capsuleDivider

                    displayModeSegmentedControl

                    hoverAudioToggleButton
                }
                .padding(.vertical, 1)
            }
            .frame(minWidth: 0, maxWidth: .infinity)

            capsuleDivider

            returnToMixedWallButton
                .fixedSize()
        }
        .padding(.horizontal, compactLayout ? 8 : 11)
        .frame(height: TroveGlassTokens.toolbarPillHeight)
        .frame(maxWidth: min(maxWidth, 1180))
        .background {
            if reduceTransparency {
                Capsule(style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1.0)
                    )
            }
        }
        .troveGlassCapsule(interactive: !reduceTransparency)
        .onAppear {
            videoLens.shouldPersistPreferences = appState.shouldPersistUserPreferences
        }
    }

    private var capsuleDivider: some View {
        Divider()
            .frame(height: 16)
    }

    // MARK: - Aspect Ratio Pills

    private var aspectRatioPills: some View {
        HStack(spacing: 2) {
            ForEach(VideoAspectRatioFilter.allCases) { ratio in
                let isActive = videoLens.filters.aspect == ratio
                Button {
                    videoLens.filters.aspect = ratio
                } label: {
                    Text(ratio.label)
                        .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                        .monospacedDigit()
                        .foregroundStyle(isActive ? Color.accentColor : Color.primary.opacity(0.84))
                        .padding(.horizontal, compactLayout ? 6 : 7)
                        .frame(height: 22)
                        .background(
                            Capsule(style: .continuous)
                                .fill(isActive ? activeChipFill : Color.clear)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(
            Capsule(style: .continuous)
                .fill(inactiveChipFill)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(chipBorderColor, lineWidth: 0.6)
                .allowsHitTesting(false)
        )
    }

    private var aspectRatioMenu: some View {
        Menu {
            ForEach(VideoAspectRatioFilter.allCases) { ratio in
                Button {
                    videoLens.filters.aspect = ratio
                } label: {
                    if videoLens.filters.aspect == ratio {
                        Label(ratio.label, systemImage: "checkmark")
                    } else {
                        Text(ratio.label)
                    }
                }
            }
        } label: {
            filterMenuLabel(
                icon: "aspectratio",
                title: videoLens.filters.aspect == .all
                    ? TroveL10n.t("video.lens.ratio.menu", fallback: "画幅")
                    : videoLens.filters.aspect.label,
                isActive: videoLens.filters.aspect != .all
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    // MARK: - Duration, FPS, Resolution Menus

    private var durationMenu: some View {
        Menu {
            ForEach(VideoDurationFilter.allCases) { item in
                Button {
                    videoLens.filters.duration = item
                } label: {
                    if videoLens.filters.duration == item {
                        Label(
                            item == .all ? TroveL10n.t("video.lens.filter.any", fallback: "不限") : item.label,
                            systemImage: "checkmark"
                        )
                    } else {
                        Text(item == .all ? TroveL10n.t("video.lens.filter.any", fallback: "不限") : item.label)
                    }
                }
            }
        } label: {
            filterMenuLabel(
                icon: "clock",
                title: videoLens.filters.duration.label,
                isActive: videoLens.filters.duration != .all
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var fpsMenu: some View {
        Menu {
            ForEach(VideoFPSFilter.allCases) { item in
                Button {
                    videoLens.filters.fps = item
                } label: {
                    let txt = item == .all ? TroveL10n.t("video.lens.filter.any", fallback: "不限") : item.label
                    if videoLens.filters.fps == item {
                        Label(txt, systemImage: "checkmark")
                    } else {
                        Text(txt)
                    }
                }
            }
        } label: {
            filterMenuLabel(
                icon: "speedometer",
                title: videoLens.filters.fps.compactLabel,
                isActive: videoLens.filters.fps != .all
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var resolutionMenu: some View {
        Menu {
            ForEach(VideoResolutionFilter.allCases) { item in
                Button {
                    videoLens.filters.resolution = item
                } label: {
                    let txt = item == .all ? TroveL10n.t("video.lens.filter.any", fallback: "不限") : item.label
                    if videoLens.filters.resolution == item {
                        Label(txt, systemImage: "checkmark")
                    } else {
                        Text(txt)
                    }
                }
            }
        } label: {
            filterMenuLabel(
                icon: "4k.tv",
                title: videoLens.filters.resolution.label,
                isActive: videoLens.filters.resolution != .all
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    // MARK: - Technical Spec Multi-Toggle Menu

    private var techMultiMenu: some View {
        let count = videoLens.filters.techTokens.count
        let title: String = {
            if count == 0 {
                return TroveL10n.t("video.lens.tech.title", fallback: "规格")
            }
            if count == 1 {
                if videoLens.filters.hdr { return "HDR" }
                if videoLens.filters.log { return "Log" }
                if videoLens.filters.alpha { return "Alpha" }
                if videoLens.filters.audio != .all { return videoLens.filters.audio.label }
                if videoLens.filters.watch != .all { return videoLens.filters.watch.compactLabel }
                if videoLens.filters.bookmarks { return TroveL10n.t("video.lens.tech.has_markers", fallback: "含标记") }
                if videoLens.filters.transcript { return TroveL10n.t("video.lens.tech.has_subtitles", fallback: "含字幕") }
                if videoLens.filters.codec != .all { return videoLens.filters.codec.compactLabel }
            }
            return TroveL10n.f("video.lens.tech.count", fallback: "规格 +%d", count)
        }()

        return Menu {
            Section(TroveL10n.t("video.lens.tech.section.watch", fallback: "观看足迹")) {
                ForEach(VideoWatchStatusFilter.allCases) { item in
                    techToggleItem(
                        title: item.label,
                        isOn: videoLens.filters.watch == item
                    ) {
                        videoLens.filters.watch = (videoLens.filters.watch == item && item != .all) ? .all : item
                    }
                }
            }

            Section(TroveL10n.t("video.lens.tech.section.color_alpha", fallback: "色彩与通道")) {
                techToggleItem(
                    title: "HDR",
                    isOn: videoLens.filters.hdr
                ) { videoLens.filters.hdr.toggle() }

                techToggleItem(
                    title: TroveL10n.t("video.lens.tech.log", fallback: "Log 灰度素材"),
                    isOn: videoLens.filters.log
                ) { videoLens.filters.log.toggle() }

                techToggleItem(
                    title: TroveL10n.t("video.lens.tech.alpha", fallback: "Alpha 透明通道"),
                    isOn: videoLens.filters.alpha
                ) { videoLens.filters.alpha.toggle() }
            }

            Section(TroveL10n.t("video.lens.tech.section.audio", fallback: "音轨状态")) {
                techToggleItem(
                    title: TroveL10n.t("video.lens.tech.has_audio", fallback: "有声"),
                    isOn: videoLens.filters.audio == .withAudio
                ) {
                    videoLens.filters.audio = (videoLens.filters.audio == .withAudio) ? .all : .withAudio
                }

                techToggleItem(
                    title: TroveL10n.t("video.lens.tech.silent", fallback: "静音"),
                    isOn: videoLens.filters.audio == .silent
                ) {
                    videoLens.filters.audio = (videoLens.filters.audio == .silent) ? .all : .silent
                }
            }

            Section(TroveL10n.t("video.lens.tech.section.annotations", fallback: "标记与字幕")) {
                techToggleItem(
                    title: TroveL10n.t("video.lens.tech.has_markers", fallback: "含标记"),
                    isOn: videoLens.filters.bookmarks
                ) { videoLens.filters.bookmarks.toggle() }

                techToggleItem(
                    title: TroveL10n.t("video.lens.tech.has_subtitles", fallback: "含字幕"),
                    isOn: videoLens.filters.transcript
                ) { videoLens.filters.transcript.toggle() }
            }

            Section(TroveL10n.t("video.lens.tech.section.codec", fallback: "视频编码")) {
                ForEach(VideoCodecFilter.allCases) { item in
                    techToggleItem(
                        title: item.label,
                        isOn: videoLens.filters.codec == item
                    ) { videoLens.filters.codec = item }
                }
            }
        } label: {
            filterMenuLabel(
                icon: "slider.horizontal.3",
                title: title,
                isActive: count > 0
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    @ViewBuilder
    private func techToggleItem(title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if isOn {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private func filterMenuLabel(icon: String, title: String, isActive: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
            Text(title)
                .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                .monospacedDigit()
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .bold))
                .opacity(0.65)
        }
        .foregroundStyle(isActive ? Color.accentColor : Color.primary.opacity(0.86))
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(
            Capsule(style: .continuous)
                .fill(isActive ? activeChipFill : inactiveChipFill)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(chipBorderColor, lineWidth: 0.6)
                .allowsHitTesting(false)
        )
    }

    private var resetFiltersButton: some View {
        Button {
            videoLens.resetFilters()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                if !compactLayout {
                    Text(TroveL10n.t("video.lens.reset_filters", fallback: "重置"))
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .foregroundStyle(Color.secondary)
            .padding(.horizontal, 6)
            .frame(height: 24)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(TroveL10n.t("video.lens.reset_filters.help", fallback: "清除全部视频筛选条件"))
    }

    // MARK: - Collector Discovery Controls (Shuffle & Highlight Reel)

    private var shuffleVideoButton: some View {
        let isActive = appState.videoShuffleSeed != nil
        return HStack(spacing: 3) {
            Button {
                appState.toggleOrRerollVideoShuffle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "shuffle")
                        .font(.system(size: 10.5, weight: .semibold))
                    if !compactLayout {
                        Text(TroveL10n.t("video.lens.shuffle", fallback: "随机漫游"))
                            .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(isActive ? Color.accentColor : Color.primary.opacity(0.84))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)

            if isActive {
                Button {
                    appState.clearVideoShuffle()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.accentColor.opacity(0.85))
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("video.lens.shuffle.clear_help", fallback: "退出随机漫游并恢复排序"))
                .accessibilityLabel(TroveL10n.t("video.lens.shuffle.clear", fallback: "退出随机漫游"))
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(
            Capsule(style: .continuous)
                .fill(isActive ? activeChipFill : inactiveChipFill)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(chipBorderColor, lineWidth: 0.6)
                .allowsHitTesting(false)
        )
        .contextMenu {
            Button {
                appState.toggleOrRerollVideoShuffle()
            } label: {
                Label(TroveL10n.t("video.lens.shuffle.reroll", fallback: "重新随机洗牌"), systemImage: "shuffle")
            }
            if isActive {
                Button {
                    appState.clearVideoShuffle()
                } label: {
                    Label(TroveL10n.t("video.lens.shuffle.clear", fallback: "退出随机漫游"), systemImage: "arrow.uturn.backward")
                }
            }
        }
        .help(
            isActive
                ? TroveL10n.t("video.lens.shuffle.active_help", fallback: "随机漫游已开启（再次点按换一批顺序，点 × 或右键退出）")
                : TroveL10n.t("video.lens.shuffle.help", fallback: "以随机顺序漫游当前筛选范围内的视频")
        )
        .accessibilityLabel(TroveL10n.t("video.lens.shuffle", fallback: "随机漫游"))
    }

    private var highlightReelButton: some View {
        Button {
            appState.startHighlightReelForCurrentScope()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "play.square.stack")
                    .font(.system(size: 10.5, weight: .semibold))
                if !compactLayout {
                    Text(TroveL10n.t("video.lens.highlight_reel", fallback: "高光连播"))
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(Color.primary.opacity(0.86))
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                Capsule(style: .continuous)
                    .fill(inactiveChipFill)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(chipBorderColor, lineWidth: 0.6)
                    .allowsHitTesting(false)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(TroveL10n.t("video.lens.highlight_reel.help", fallback: "连续播放当前范围内已标记的视频高光片段"))
        .accessibilityLabel(TroveL10n.t("video.lens.highlight_reel", fallback: "高光连播"))
    }

    // MARK: - Display Mode (Grid vs Filmstrip) & Hover Audio

    private var displayModeSegmentedControl: some View {
        HStack(spacing: 2) {
            ForEach(VideoWallDisplayMode.allCases) { mode in
                let isActive = videoLens.displayMode == mode
                Button {
                    videoLens.displayMode = mode
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: mode.sfSymbol)
                            .font(.system(size: 10.5, weight: .semibold))
                        if !compactLayout || isActive {
                            Text(mode.label)
                                .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(isActive ? Color.accentColor : Color.primary.opacity(0.82))
                    .padding(.horizontal, compactLayout ? 6 : 8)
                    .frame(height: 22)
                    .background(
                        Capsule(style: .continuous)
                            .fill(isActive ? activeChipFill : Color.clear)
                    )
                }
                .buttonStyle(.plain)
                .help(mode == .filmstrip
                      ? TroveL10n.t("video.lens.mode.filmstrip.help", fallback: "切换为 5 帧横向胶片接触表视图")
                      : TroveL10n.t("video.lens.mode.grid.help", fallback: "切换为自适应视频网格视图"))
            }
        }
        .padding(2)
        .background(
            Capsule(style: .continuous)
                .fill(inactiveChipFill)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(chipBorderColor, lineWidth: 0.6)
                .allowsHitTesting(false)
        )
    }

    private var hoverAudioToggleButton: some View {
        Button {
            videoLens.hoverAudioEnabled.toggle()
        } label: {
            Image(systemName: videoLens.hoverAudioEnabled ? "speaker.wave.2.fill" : "speaker.slash")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(videoLens.hoverAudioEnabled ? Color.accentColor : Color.secondary)
                .frame(width: 26, height: 24)
                .background(
                    Capsule(style: .continuous)
                        .fill(videoLens.hoverAudioEnabled ? activeChipFill : inactiveChipFill)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(chipBorderColor, lineWidth: 0.6)
                        .allowsHitTesting(false)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(videoLens.hoverAudioEnabled ? "关闭悬停原声试听" : "开启悬停原声试听")
        .help(
            videoLens.hoverAudioEnabled
                ? TroveL10n.t("video.lens.hover_audio.on_help", fallback: "已开启悬停原声试听（点按关闭；关闭时仍可按住 ⌥ 临时试听）")
                : TroveL10n.t("video.lens.hover_audio.off_help", fallback: "悬停预览静音（点按开启原声，或悬停时按住 ⌥ 临时试听）")
        )
    }

    private var returnToMixedWallButton: some View {
        Button {
            appState.setWorkspaceLens(.mixedWall)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "rectangle.3.group")
                    .font(.system(size: 11, weight: .medium))
                if !compactLayout {
                    Text(TroveL10n.t("lens.back_to_mixed", fallback: "混排"))
                        .font(.system(size: 11.5, weight: .medium))
                }
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(TroveL10n.t("lens.back_to_mixed.help", fallback: "切换回通用混排墙"))
    }
}
