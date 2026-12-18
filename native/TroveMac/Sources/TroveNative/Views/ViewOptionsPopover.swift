import AppKit
import SwiftUI

private enum NameLineOption: Int, CaseIterable, Identifiable {
    case one = 1
    case two = 2

    var id: Int { rawValue }
    var label: String {
        self == .one
            ? TroveL10n.t("viewopt.name_lines.one", fallback: "1 行")
            : TroveL10n.t("viewopt.name_lines.two", fallback: "2 行")
    }
}

extension CanvasDisplayOptions {
    var spacingPreset: CanvasSpacingPreset? {
        CanvasSpacingPreset.allCases.first { $0.gapX == gapX && $0.gapY == gapY }
    }
}

extension AppState {
    func resetCanvasLayoutOptions() {
        let defaults = CanvasDisplayOptions()
        var next = displayOptions
        next.fitMode = defaults.fitMode
        next.groupBy = defaults.groupBy
        next.collapseStacks = defaults.collapseStacks
        next.collapseCompounds = defaults.collapseCompounds
        next.gapX = defaults.gapX
        next.gapY = defaults.gapY
        next.cornerRadius = defaults.cornerRadius
        next.checkerboardMode = defaults.checkerboardMode
        next.showName = defaults.showName
        next.nameLines = defaults.nameLines
        next.showDimensions = defaults.showDimensions
        next.showFileSize = defaults.showFileSize
        next.showStarBadge = defaults.showStarBadge
        next.showTriageBadge = defaults.showTriageBadge
        next.showFormatBadge = defaults.showFormatBadge
        next.showCompoundBadge = defaults.showCompoundBadge
        next.showCloudBadge = defaults.showCloudBadge

        if lensState.resolvedLens == .listTable {
            // Exit the list through its layout command without leaving specialized lenses such as Audio Strip.
            displayOptions = next
            setLayoutMode(defaults.layoutMode)
        } else {
            next.layoutMode = defaults.layoutMode
            updateDisplayOptions(next, relayout: true)
        }
    }

    func resetCanvasBrowsingOptions() {
        let defaults = CanvasDisplayOptions()
        var next = displayOptions
        next.enableVideoSkimming = defaults.enableVideoSkimming
        next.enableHoverLivePlayback = defaults.enableHoverLivePlayback
        next.enableAudioHoverPreview = defaults.enableAudioHoverPreview
        next.audioHoverVolume = defaults.audioHoverVolume
        next.audioHoverRequireModifier = defaults.audioHoverRequireModifier
        next.enableAnimations = defaults.enableAnimations
        next.showTerrainScrollbar = defaults.showTerrainScrollbar
        next.hdrDisplayMode = defaults.hdrDisplayMode
        searchDSL.cullAdvance = .off
        searchDSL.showCullSessionBar = false
        searchDSL.stickyXRayOverlay = false
        appearanceMode = .system
        updateDisplayOptions(next, relayout: false)
    }
}

struct CanvasOptionsPane: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    let browsing: Bool
    @ViewState private var screenRefreshTick: Int = 0

    init(appState: AppState, browsing: Bool) {
        self.appState = appState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self.browsing = browsing
    }

    private var currentScreenEDRHeadroom: CGFloat {
        let _ = screenRefreshTick
        let screen = appState.wallView?.window?.screen ?? NSApp.keyWindow?.screen ?? NSScreen.main
        let h = MetalWallHostView.screenEDRHeadroom(for: screen)
        return max(h.current, h.potential)
    }

    private func optionBinding<T>(
        _ keyPath: WritableKeyPath<CanvasDisplayOptions, T>,
        relayout: Bool
    ) -> Binding<T> {
        Binding(
            get: { appState.displayOptions[keyPath: keyPath] },
            set: { next in
                var updated = appState.displayOptions
                updated[keyPath: keyPath] = next
                appState.updateDisplayOptions(updated, relayout: relayout)
            }
        )
    }

    private var activeSpacingPresetBinding: Binding<CanvasSpacingPreset?> {
        Binding(
            get: { appState.displayOptions.spacingPreset },
            set: { value in
                guard let preset = value else { return }
                var updated = appState.displayOptions
                updated.gapX = preset.gapX
                updated.gapY = preset.gapY
                appState.updateDisplayOptions(updated, relayout: true)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TroveGlassTokens.sectionSpacing) {
            if browsing {
                previewSection
                Divider()
                reviewSection
                Divider()
                appearanceSection
            } else {
                layoutAndGroupingSection
                if appState.isListCanvasActive {
                    Text(TroveL10n.t("viewopt.list_mode_na", fallback: "切换到墙面布局即可设置卡片间距和信息。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Divider()
                    spacingAndAppearanceSection(opt: appState.displayOptions)
                    Divider()
                    cardInfoSection(opt: appState.displayOptions)
                }
            }
        }
        .font(.callout)
        .padding(14)
    }

    private var layoutAndGroupingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader(TroveL10n.t("viewopt.section.layout", fallback: "布局与分组"))

            Picker(
                TroveL10n.t("viewopt.section.layout", fallback: "布局与分组"),
                selection: Binding(
                    get: { WallLayoutMode(rawValue: appState.effectiveLayoutModeRaw) ?? appState.layoutMode },
                    set: { appState.setLayoutMode($0) }
                )
            ) {
                ForEach(WallLayoutMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .accessibilityIdentifier("trove.arrange.layout")

            if appState.effectiveLayoutModeRaw == WallLayoutMode.grid.rawValue {
                LabeledContent(TroveL10n.t("viewopt.grid_fit", fallback: "网格适应")) {
                    Picker(
                        TroveL10n.t("viewopt.grid_fit", fallback: "网格适应"),
                        selection: Binding(
                            get: { appState.gridFitMode },
                            set: { appState.setGridFitMode($0) }
                        )
                    ) {
                        ForEach(GridFitMode.allCases) { fit in
                            Text(fit.label).tag(fit)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }
                .accessibilityIdentifier("trove.arrange.fit")
                .help(TroveL10n.t("viewopt.grid_fit.help", fallback: "设置网格卡片适应方式"))
            }

            if !appState.isListCanvasActive {
                let supportsGrouping = appState.lensState.resolvedLens != .audioStrip
                LabeledContent(TroveL10n.t("viewopt.group_by", fallback: "分组方式")) {
                    Picker(TroveL10n.t("viewopt.group_by", fallback: "分组方式"), selection: optionBinding(\.groupBy, relayout: true)) {
                        ForEach(GroupByMode.allCases) { group in
                            Text(group.label).tag(group)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }
                .accessibilityIdentifier("trove.arrange.group")
                .disabled(!supportsGrouping)
                .help(supportsGrouping
                    ? TroveL10n.t("viewopt.group_by.help", fallback: "按维度对画布卡片进行分组")
                    : TroveL10n.t("viewopt.group_by.unsupported_help", fallback: "列表与声波条带视图暂不支持分组"))
                switchRow(TroveL10n.t("viewopt.collapse_stacks", fallback: "叠放同类素材"), isOn: optionBinding(\.collapseStacks, relayout: true))
                switchRow(TroveL10n.t("viewopt.collapse_compounds", fallback: "合并复合资产"), isOn: optionBinding(\.collapseCompounds, relayout: true))
            }
        }
    }

    private func spacingAndAppearanceSection(opt: CanvasDisplayOptions) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                sectionHeader(TroveL10n.t("viewopt.section.spacing", fallback: "间距与外观"))
                Spacer(minLength: 8)
                Picker(
                    TroveL10n.t("viewopt.section.spacing", fallback: "间距与外观"),
                    selection: activeSpacingPresetBinding
                ) {
                    if opt.spacingPreset == nil {
                        Text(TroveL10n.t("viewopt.spacing.custom", fallback: "自定义"))
                            .tag(nil as CanvasSpacingPreset?)
                    }
                    ForEach(CanvasSpacingPreset.allCases) { preset in
                        Text(preset.label).tag(Optional(preset))
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.mini)
                .fixedSize()
            }

            sliderRow(title: TroveL10n.t("viewopt.gap_x", fallback: "水平间距"), valueText: "\(Int(opt.gapX)) pt", value: optionBinding(\.gapX, relayout: true), range: 0...36)
            sliderRow(title: TroveL10n.t("viewopt.gap_y", fallback: "垂直间距"), valueText: "\(Int(opt.gapY)) pt", value: optionBinding(\.gapY, relayout: true), range: 0...40)
            sliderRow(title: TroveL10n.t("viewopt.corner_radius", fallback: "卡片圆角"), valueText: "\(Int(opt.cornerRadius)) pt", value: optionBinding(\.cornerRadius, relayout: false), range: 0...24)

            LabeledContent(TroveL10n.t("viewopt.checkerboard", fallback: "透明背景网格")) {
                Picker(TroveL10n.t("viewopt.checkerboard", fallback: "透明背景网格"), selection: optionBinding(\.checkerboardMode, relayout: false)) {
                    ForEach(CheckerboardMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
        }
    }

    @ViewBuilder
    private func cardInfoSection(opt: CanvasDisplayOptions) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader(TroveL10n.t("viewopt.section.card_info", fallback: "卡片信息"))

            switchRow(TroveL10n.t("viewopt.show_name", fallback: "显示文件名"), isOn: optionBinding(\.showName, relayout: true))
            if opt.showName {
                LabeledContent(TroveL10n.t("viewopt.name_lines.label", fallback: "文件名行数")) {
                    Picker(
                        TroveL10n.t("viewopt.name_lines.label", fallback: "文件名行数"),
                        selection: Binding(
                            get: { opt.nameLines >= 2 ? NameLineOption.two : NameLineOption.one },
                            set: { next in
                                var updated = appState.displayOptions
                                updated.nameLines = next.rawValue
                                appState.updateDisplayOptions(updated, relayout: true)
                            }
                        )
                    ) {
                        ForEach(NameLineOption.allCases) { lineOpt in
                            Text(lineOpt.label).tag(lineOpt)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.mini)
                    .fixedSize()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 8)
            }

            switchRow(TroveL10n.t("viewopt.show_dimensions", fallback: "显示像素尺寸"), isOn: optionBinding(\.showDimensions, relayout: true))
            switchRow(TroveL10n.t("viewopt.show_file_size", fallback: "显示文件大小"), isOn: optionBinding(\.showFileSize, relayout: true))
        }

        Divider()
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader(TroveL10n.t("viewopt.section.badges", fallback: "卡片角标"))
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], spacing: 8) {
                Toggle(TroveL10n.t("viewopt.show_star_badge", fallback: "星级评分"), isOn: optionBinding(\.showStarBadge, relayout: false))
                Toggle(TroveL10n.t("viewopt.show_triage_badge", fallback: "审片标记"), isOn: optionBinding(\.showTriageBadge, relayout: false))
                Toggle(TroveL10n.t("viewopt.show_format_badge", fallback: "格式与时长"), isOn: optionBinding(\.showFormatBadge, relayout: false))
                Toggle(TroveL10n.t("viewopt.compound_badge", fallback: "复合资产"), isOn: optionBinding(\.showCompoundBadge, relayout: false))
                Toggle(TroveL10n.t("icloud.badge.toggle", fallback: "云端状态角标"), isOn: optionBinding(\.showCloudBadge, relayout: false))
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
        }
    }

    private var previewSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader(TroveL10n.t("viewopt.section.preview", fallback: "悬停预览"))
            switchRow(TroveL10n.t("viewopt.video_skimming", fallback: "悬停预览视频"), isOn: optionBinding(\.enableVideoSkimming, relayout: false))
            switchRow(TroveL10n.t("viewopt.hover_live_playback", fallback: "悬停实播动图 / 视频"), isOn: optionBinding(\.enableHoverLivePlayback, relayout: false))
            switchRow(TroveL10n.t("viewopt.audio_hover_preview", fallback: "悬停试听音频"), isOn: optionBinding(\.enableAudioHoverPreview, relayout: false))

            if appState.displayOptions.enableAudioHoverPreview {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(TroveL10n.t("viewopt.audio_hover_volume", fallback: "试听音量"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Slider(
                            value: Binding<Double>(
                                get: { Double(appState.displayOptions.audioHoverVolume) },
                                set: { newVal in
                                    var next = appState.displayOptions
                                    next.audioHoverVolume = Float(max(0.0, min(1.0, newVal)))
                                    appState.updateDisplayOptions(next, relayout: false)
                                }
                            ),
                            in: 0.0...1.0
                        )
                        .controlSize(.small)
                        .accessibilityLabel(TroveL10n.t("viewopt.audio_hover_volume", fallback: "试听音量"))
                        Text("\(Int((appState.displayOptions.audioHoverVolume * 100.0).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .trailing)
                    }
                    switchRow(
                        TroveL10n.t("settings.audio_hover_modifier", fallback: "仅按住 ⌥ 悬停试听"),
                        isOn: optionBinding(\.audioHoverRequireModifier, relayout: false),
                        compactLabel: true
                    )
                }
                .padding(.leading, 12)
                .padding(.vertical, 2)
            }
        }
    }

    private var reviewSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader(WorkText.t("review"))
            CullAdvancePicker(search: searchDSL)

            switchRow(
                TroveL10n.t("viewopt.cull_session_bar", fallback: "显示快速审片栏"),
                isOn: $searchDSL.showCullSessionBar
            )
            .help(TroveL10n.t("viewopt.cull_session_bar.help", fallback: "在画布顶部显示精选 / 淘汰 / 未标记计数与一键清理淘汰项"))
        }
    }

    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader(TroveL10n.t("viewopt.section.browsing", fallback: "浏览与外观"))
            switchRow(TroveL10n.t("viewopt.smooth_animations", fallback: "平滑缩放与过渡动效"), isOn: optionBinding(\.enableAnimations, relayout: false))
            switchRow(TroveL10n.t("terrain.scrollbar.toggle", fallback: "宏观地形滚动条"), isOn: optionBinding(\.showTerrainScrollbar, relayout: false))

            switchRow(
                TroveL10n.t("viewopt.xray_sticky", fallback: "常驻透视卡片信息（按住 ⌥）"),
                isOn: Binding(
                    get: { searchDSL.stickyXRayOverlay },
                    set: { next in
                        searchDSL.stickyXRayOverlay = next
                        appState.wallView?.requestRender()
                    }
                )
            )
            .help(TroveL10n.t("viewopt.xray_sticky.help", fallback: "按住 ⌥ 键随时透视血缘连线、画质、C2PA 与版本数，也可在此常驻开启"))

            let edrHeadroom = currentScreenEDRHeadroom
            let supportsEDR = edrHeadroom > 1.0
            let edrStatusText = supportsEDR
                ? TroveL10n.f("viewopt.edr.supported", fallback: "支持 EDR · 最高 %.1f×", Double(edrHeadroom))
                : TroveL10n.t("viewopt.edr.sdr_only", fallback: "当前显示器为 SDR")

            VStack(alignment: .leading, spacing: 4) {
                LabeledContent {
                    Picker(TroveL10n.t("viewopt.hdr_display", fallback: "HDR / EDR 显示"), selection: optionBinding(\.hdrDisplayMode, relayout: false)) {
                        ForEach(WallHDRDisplayMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                } label: {
                    HStack(spacing: 6) {
                        Text("HDR / EDR")
                        if appState.wallView?.isEDRActive == true {
                            TroveStageBadge(text: "EDR", tint: .green, tintedFill: true)
                        }
                    }
                }

                HStack(spacing: 6) {
                    Circle()
                        .fill(supportsEDR ? Color.green : Color.secondary.opacity(0.45))
                        .frame(width: 6, height: 6)
                    Text(edrStatusText)
                        .font(.caption)
                        .foregroundStyle(supportsEDR ? .secondary : .tertiary)
                }
                .padding(.leading, 2)
            }
            .padding(.top, 2)

            LabeledContent(TroveL10n.t("viewopt.appearance", fallback: "外观模式")) {
                Picker(TroveL10n.t("viewopt.appearance", fallback: "外观模式"), selection: $appState.appearanceMode) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
            .padding(.top, 2)
        }
        .onAppear {
            if currentScreenEDRHeadroom > 1.0 {
                appState.wallView?.renderer?.prewarmHDRPipelinesAsync()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            screenRefreshTick &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) { _ in
            screenRefreshTick &+= 1
        }
    }

    private func switchRow(_ title: String, isOn: Binding<Bool>, compactLabel: Bool = false) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
                .frame(maxWidth: .infinity, alignment: .leading)
                .font(compactLabel ? .caption : .callout)
                .foregroundStyle(compactLabel ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .frame(minHeight: 22)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(TroveGlassTokens.secondaryText)
            .accessibilityAddTraits(.isHeader)
    }

    private func sliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .frame(width: 116, alignment: .leading)
            Slider(value: value, in: range, step: 1)
                .controlSize(.small)
                .accessibilityLabel(title)
                .accessibilityValue(valueText)
            Text(valueText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .trailing)
        }
    }
}
