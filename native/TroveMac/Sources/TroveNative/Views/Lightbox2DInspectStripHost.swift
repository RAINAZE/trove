import SwiftUI

// MARK: - Unified Contextual 2D Pro Inspection Strip (Content-Fitted via ViewThatFits, Zero Full-Width Bloat)

struct Lightbox2DInspectStripHost: View {
    @ObservedObject var controller: MetalMediaStageController
    let itemId: String?
    let originalPath: String?
    let mediaPipeline: MediaDecodePipeline?
    @Binding var isManuallyExpanded: Bool
    @Binding var userDismissedAuto: Bool
    let hasAutoContext: Bool
    @Binding var svgRecolorMode: SVGRecolorMode
    @Binding var svgCustomHex: String
    @Binding var showCheckerboard: Bool
    @Binding var stageBackground: LightboxStageBackground
    let onToast: (String, ToastSeverity) -> Void

    @ViewState private var showHexPopover: Bool = false
    @ViewState private var extractedSVGPalette: [String] = []
    @ViewState private var rawEVDebounceTask: Task<Void, Never>? = nil

    private var isAutoContext: Bool {
        hasAutoContext || controller.isSVGAsset || controller.isRAWAsset || controller.companionPreviewPath != nil
    }

    private var shouldShow: Bool {
        isManuallyExpanded || (isAutoContext && !userDismissedAuto)
    }

    private var activeRecolorSwatchColor: Color? {
        guard let hex = svgRecolorMode.resolvedHexColor else { return nil }
        return TroveFormat.colorFromName(String(hex.prefix(7)))
    }

    private func applySVGRecolor(_ mode: SVGRecolorMode) {
        svgRecolorMode = mode
        controller.setSVGRecolorMode(mode)
    }

    private func scheduleRAWExposureReload(_ ev: Float) {
        controller.rawExposureEV = max(-3.0, min(3.0, ev))
        rawEVDebounceTask?.cancel()
        rawEVDebounceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            if Task.isCancelled { return }
            controller.reloadPrimaryWithRAWSettings()
        }
    }

    private func refreshSVGPaletteIfNeeded() {
        guard controller.isSVGAsset,
              let path = originalPath,
              !path.isEmpty,
              !ICloudPlatformService.isDataless(path: path)
        else {
            extractedSVGPalette = []
            return
        }
        Task.detached(priority: .utility) {
            let colors = SVGOutboundExporter.extractColorPalette(fromPath: path, maxColors: 8)
            await MainActor.run {
                extractedSVGPalette = colors
            }
        }
    }

    var body: some View {
        Group {
            if shouldShow {
                ViewThatFits(in: .horizontal) {
                    stripContent
                    ScrollView(.horizontal, showsIndicators: false) {
                        stripContent
                    }
                }
                .frame(height: 36)
                .troveDarkStageGlassPill(interactive: false)
            }
        }
        .onAppear {
            refreshSVGPaletteIfNeeded()
        }
        .troveOnChange(of: originalPath) { _, _ in
            refreshSVGPaletteIfNeeded()
        }
        .troveOnChange(of: controller.isSVGAsset) { _, _ in
            refreshSVGPaletteIfNeeded()
        }
        .troveOnChange(of: svgRecolorMode) { _, next in
            controller.setSVGRecolorMode(next)
        }
        .onDisappear {
            rawEVDebounceTask?.cancel()
            rawEVDebounceTask = nil
        }
    }

    private var stripContent: some View {
        HStack(spacing: 8) {
            LightboxChannelAndScopesSectionView(controller: controller)
            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
            LightboxPixelAndTileSectionView(controller: controller)
            if controller.isRAWAsset || controller.companionPreviewPath != nil {
                Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
                LightboxRawSectionView(
                    controller: controller,
                    itemId: itemId,
                    mediaPipeline: mediaPipeline,
                    onScheduleRAWExposureReload: scheduleRAWExposureReload
                )
            }
            if controller.isSVGAsset, let svgPath = originalPath, !svgPath.isEmpty {
                Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
                svgRecolorAndExportSection(svgPath: svgPath)
            }
            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
            TroveGlassIconButton(
                systemImage: "xmark",
                size: 24,
                iconSize: 10,
                iconWeight: .semibold,
                isCircular: true,
                darkStage: true
            ) {
                isManuallyExpanded = false
                userDismissedAuto = true
            }
            .help(TroveL10n.t("lightbox.inspect.close_help", fallback: "收起专业图像检视栏"))
            .accessibilityLabel(TroveL10n.t("lightbox.inspect.close_help", fallback: "收起专业图像检视栏"))
        }
        .padding(.horizontal, 10)
    }

    private func svgRecolorAndExportSection(svgPath: String) -> some View {
        HStack(spacing: 4) {
            recolorPill(
                title: TroveL10n.t("stage.2d.svg_recolor_orig", fallback: "原色"),
                active: svgRecolorMode == .original
            ) {
                applySVGRecolor(.original)
            }
            recolorPill(
                title: TroveL10n.t("stage.2d.svg_recolor_white", fallback: "反白"),
                active: svgRecolorMode == .monochromeWhite
            ) {
                applySVGRecolor(.monochromeWhite)
            }
            recolorPill(
                title: TroveL10n.t("stage.2d.svg_recolor_black", fallback: "纯黑"),
                active: svgRecolorMode == .monochromeBlack
            ) {
                applySVGRecolor(.monochromeBlack)
            }
            Button {
                showHexPopover.toggle()
            } label: {
                let isHexActive: Bool = {
                    if case .tintHex = svgRecolorMode { return true }
                    return false
                }()
                HStack(spacing: 4) {
                    Circle()
                        .fill(activeRecolorSwatchColor ?? Color.accentColor)
                        .frame(width: 8, height: 8)
                        .overlay(Circle().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.6))
                    Text(TroveL10n.t("stage.2d.svg_recolor_hex", fallback: "改色"))
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(isHexActive ? Color.white : Color.primary)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    isHexActive ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                    in: Capsule()
                )
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .popover(isPresented: $showHexPopover, arrowEdge: .top) {
                svgHexRecolorPopover
            }

            // Inline extracted SVG palette micro-swatches (click to copy hex)
            if !extractedSVGPalette.isEmpty {
                HStack(spacing: 3) {
                    ForEach(extractedSVGPalette.prefix(5), id: \.self) { hex in
                        Button {
                            TrovePasteboard.copy(hex)
                            onToast(TroveL10n.f("stage.2d.svg_hex_copied", fallback: "已复制色值 %@", hex), .info)
                        } label: {
                            Circle()
                                .fill(TroveFormat.colorFromName(hex) ?? Color.gray)
                                .frame(width: 11, height: 11)
                                .overlay(Circle().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.6))
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.f("stage.2d.svg_copy_hex_help", fallback: "点按复制 %@", hex))
                    }
                }
                .padding(.horizontal, 5)
                .frame(height: 22)
                .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
            }

            // 1-Click SVG Backdrop Verification Toggle (Light / Dark / Checkerboard)
            svgBackdropTogglePills

            Divider().frame(height: 12).overlay(TroveGlassTokens.stageDivider)

            svgCopyButton(title: "SVG", path: svgPath, format: .svg)
            svgCopyButton(title: "React", path: svgPath, format: .reactJSX())
            svgCopyButton(title: "SwiftUI", path: svgPath, format: .swiftUI())
            svgCopyButton(title: "PNG", path: svgPath, format: .crispPNG(targetPixelSize: 1024))
        }
    }

    private var svgHexRecolorPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(TroveL10n.t("stage.2d.svg_recolor_title", fallback: "实时非破坏性改色 (HEX)"))
                .font(.caption.weight(.semibold))
            HStack(spacing: 6) {
                TroveGlassTextField(
                    placeholder: "#0A84FF",
                    text: $svgCustomHex,
                    font: .system(.caption, design: .monospaced),
                    paddingH: 8,
                    paddingV: 4,
                    accessibilityLabelText: TroveL10n.t("lightbox.svg.hex_a11y", fallback: "HEX 色值")
                )
                .frame(width: 112)
                TroveGlassPillButton(
                    title: TroveL10n.t("common.apply", fallback: "应用"),
                    style: .accent,
                    compact: true
                ) {
                    if let norm = SVGRecolorMode.normalizeHex(svgCustomHex) {
                        svgCustomHex = norm
                        applySVGRecolor(.tintHex(norm))
                        showHexPopover = false
                    }
                }
            }
            HStack(spacing: 6) {
                ForEach(["#0A84FF", "#FF3B30", "#34C759", "#FF9500", "#AF52DE", "#8E8E93"], id: \.self) { preset in
                    Button {
                        svgCustomHex = preset
                        applySVGRecolor(.tintHex(preset))
                        showHexPopover = false
                    } label: {
                        Circle()
                            .fill(TroveFormat.colorFromName(preset) ?? Color.accentColor)
                            .frame(width: 16, height: 16)
                            .overlay(Circle().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(preset)
                    .help(preset)
                }
            }
            if !extractedSVGPalette.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Text(TroveL10n.t("stage.2d.svg_palette_title", fallback: "原文件色板（点按应用 / 复制）"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        ForEach(extractedSVGPalette, id: \.self) { hex in
                            Button {
                                svgCustomHex = hex
                                applySVGRecolor(.tintHex(hex))
                                TrovePasteboard.copy(hex)
                                onToast(TroveL10n.f("stage.2d.svg_color_copied", fallback: "已应用并复制色值 %@", hex), .info)
                            } label: {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(TroveFormat.colorFromName(hex) ?? Color.gray)
                                    .frame(width: 18, height: 18)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.7)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(hex)
                        }
                    }
                }
            }
        }
        .padding(12)
    }

    private var svgBackdropTogglePills: some View {
        HStack(spacing: 2) {
            Button {
                showCheckerboard = false
                stageBackground = .lightGray
            } label: {
                Image(systemName: "sun.max.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(!showCheckerboard && stageBackground == .lightGray ? Color.white : Color.secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        !showCheckerboard && stageBackground == .lightGray ? Color.accentColor.opacity(0.88) : Color.clear,
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("stage.2d.svg_bg_light", fallback: "浅色画布背景"))
            .help(TroveL10n.t("stage.2d.svg_bg_light", fallback: "浅色画布背景"))

            Button {
                showCheckerboard = false
                stageBackground = .black
            } label: {
                Image(systemName: "moon.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(!showCheckerboard && stageBackground == .black ? Color.white : Color.secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        !showCheckerboard && stageBackground == .black ? Color.accentColor.opacity(0.88) : Color.clear,
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("stage.2d.svg_bg_dark", fallback: "深色画布背景"))
            .help(TroveL10n.t("stage.2d.svg_bg_dark", fallback: "深色画布背景"))

            Button {
                showCheckerboard.toggle()
            } label: {
                Image(systemName: "checkerboard.rectangle")
                    .font(.system(size: 10))
                    .foregroundStyle(showCheckerboard ? Color.white : Color.secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        showCheckerboard ? Color.accentColor.opacity(0.88) : Color.clear,
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("stage.2d.svg_bg_checker", fallback: "透明棋盘格背景"))
            .help(TroveL10n.t("stage.2d.svg_bg_checker", fallback: "透明棋盘格背景"))
        }
        .padding(2)
        .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
    }

    @ViewBuilder
    private func recolorPill(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.weight(active ? .semibold : .medium))
                .foregroundStyle(active ? Color.white : Color.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(active ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
    }

    @ViewBuilder
    private func svgCopyButton(title: String, path: String, format: SVGOutboundFormat) -> some View {
        Button {
            let ok = SVGOutboundExporter.copyToPasteboard(fromPath: path, format: format, recolor: svgRecolorMode)
            if ok {
                onToast(TroveL10n.f("stage.2d.svg_copied_fmt", fallback: "已复制 %@ 到剪贴板", title), .success)
            } else {
                onToast(TroveL10n.t("stage.2d.svg_copy_failed", fallback: "SVG 导出失败（文件可能已损坏或含不安全节点）"), .warning)
            }
        } label: {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(TroveGlassTokens.darkStageHoverFill, in: Capsule())
                .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
    }
}

private struct LightboxChannelAndScopesSectionView: View {
    @ObservedObject var controller: MetalMediaStageController
    @ObservedObject private var scopeController: MetalScopeSurfaceController

    init(controller: MetalMediaStageController) {
        self.controller = controller
        self._scopeController = ObservedObject(wrappedValue: controller.scopeController)
    }

    private func compactChannelLabel(for mode: StageChannelMode) -> String {
        switch mode {
        case .rgb: return "RGB"
        case .red: return "R"
        case .green: return "G"
        case .blue: return "B"
        case .alpha: return TroveL10n.t("stage.2d.channel_alpha_short", fallback: "透明")
        case .luma: return TroveL10n.t("stage.2d.channel_luma_short", fallback: "亮度")
        }
    }

    private func channelTint(for mode: StageChannelMode) -> Color {
        switch mode {
        case .rgb: return Color.accentColor
        case .red: return .red
        case .green: return .green
        case .blue: return .blue
        case .alpha: return .purple
        case .luma: return .gray
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            channelButtonsGroup
            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
            instrumentsButtonsGroup
        }
    }

    private var channelButtonsGroup: some View {
        HStack(spacing: 2) {
            ForEach(StageChannelMode.allCases) { mode in
                channelButton(for: mode)
            }
        }
        .padding(2)
        .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
    }

    private func channelButton(for mode: StageChannelMode) -> some View {
        let active = (controller.channelMode == mode)
        let bgColor: Color = active ? channelTint(for: mode).opacity(0.88) : Color.clear
        let fgColor: Color = active ? Color.white : Color.secondary
        return Button {
            if mode == .rgb {
                controller.channelMode = .rgb
                controller.stageView?.syncFromController()
            } else {
                controller.toggleChannel(mode)
            }
        } label: {
            Text(compactChannelLabel(for: mode))
                .font(.caption2.monospaced().weight(active ? .bold : .medium))
                .foregroundStyle(fgColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(bgColor, in: Capsule())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .help(mode.shortcutHint.map { "\(mode.shortLabel) (\($0))" } ?? mode.shortLabel)
        .accessibilityLabel(mode.shortLabel)
    }

    private var instrumentsButtonsGroup: some View {
        HStack(spacing: 2) {
            TroveGlassIconButton(
                systemImage: "chart.bar.xaxis",
                size: 26,
                iconSize: 12,
                isCircular: true,
                isActive: controller.showHistogram,
                darkStage: true
            ) {
                controller.showHistogram.toggle()
                if controller.showHistogram {
                    controller.requestHistogramUpdate()
                }
            }
            .help(TroveL10n.t("lightbox.inspect.histogram_help", fallback: "切换实时 GPU RGB 直方图"))
            .accessibilityLabel(TroveL10n.t("lightbox.inspect.histogram_a11y", fallback: "RGB 直方图"))

            TroveGlassIconButton(
                systemImage: "sun.max.trianglebadge.exclamationmark",
                size: 26,
                iconSize: 12,
                isCircular: true,
                isActive: controller.showZebras,
                darkStage: true,
                activeTint: .orange
            ) {
                controller.showZebras.toggle()
            }
            .help(TroveL10n.t("lightbox.inspect.zebras_help", fallback: "切换高光 / 暗部溢出斑马纹"))
            .accessibilityLabel(TroveL10n.t("lightbox.inspect.zebras_a11y", fallback: "曝光溢出斑马纹"))

            scopesMenu
            softProofMenu

            TroveGlassIconButton(
                systemImage: "eyedropper.halffull",
                size: 26,
                iconSize: 12,
                isCircular: true,
                isActive: controller.showOpticalProbe,
                darkStage: true,
                activeTint: .cyan
            ) {
                controller.toggleOpticalProbe()
            }
            .help(TroveL10n.t("lightbox.inspect.probe_help", fallback: "切换光标实时光学取色探针：Display P3 / sRGB / OKLab / EV (⇧O)"))
            .accessibilityLabel(TroveL10n.t("lightbox.inspect.probe_a11y", fallback: "光学取色探针"))

            TroveGlassIconButton(
                systemImage: "camera.metering.matrix",
                size: 26,
                iconSize: 12,
                isCircular: true,
                isActive: controller.showFocusPeaking,
                darkStage: true,
                activeTint: .green
            ) {
                controller.showFocusPeaking.toggle()
            }
            .help(TroveL10n.t("lightbox.inspect.peaking_help", fallback: "切换 Sobel 对焦峰值高亮"))
            .accessibilityLabel(TroveL10n.t("lightbox.inspect.peaking_a11y", fallback: "对焦峰值高亮"))
        }
    }

    private var scopesMenu: some View {
        Menu {
            Button {
                scopeController.mode = (scopeController.mode == .lumaWaveform) ? .off : .lumaWaveform
            } label: {
                Label(
                    "\(TroveL10n.t("scope.mode.waveform", fallback: "Waveform")) (⌥W)",
                    systemImage: scopeController.mode == .lumaWaveform ? "checkmark" : "waveform.path.ecg"
                )
            }
            Button {
                scopeController.mode = (scopeController.mode == .rgbParade) ? .off : .rgbParade
            } label: {
                Label(
                    "\(TroveL10n.t("scope.mode.parade", fallback: "RGB Parade")) (⌥P)",
                    systemImage: scopeController.mode == .rgbParade ? "checkmark" : "chart.bar.xaxis"
                )
            }
            Button {
                scopeController.mode = (scopeController.mode == .vectorscope) ? .off : .vectorscope
            } label: {
                Label(
                    "\(TroveL10n.t("scope.mode.vectorscope", fallback: "Vectorscope")) (⌥D)",
                    systemImage: scopeController.mode == .vectorscope ? "checkmark" : "circle.circle"
                )
            }
            Button {
                scopeController.mode = (scopeController.mode == .cieChromaticity) ? .off : .cieChromaticity
            } label: {
                Label(
                    "\(TroveL10n.t("scope.mode.cie", fallback: "CIE Chromaticity")) (⌥D)",
                    systemImage: scopeController.mode == .cieChromaticity ? "checkmark" : "triangle"
                )
            }
            Divider()
            Button {
                controller.toggleELZone()
            } label: {
                Label(
                    "\(TroveL10n.t("scope.elzone.title", fallback: "EL Zone ±6 EV")) (⌥E)",
                    systemImage: controller.elZoneEnabled ? "checkmark" : "sun.max.fill"
                )
            }
            if scopeController.mode != .off || controller.elZoneEnabled {
                Divider()
                Button(TroveL10n.t("lightbox.inspect.scopes_off", fallback: "关闭全部示波器")) {
                    scopeController.mode = .off
                    if controller.elZoneEnabled {
                        controller.toggleELZone()
                    }
                }
            }
        } label: {
            LightboxCircularMenuLabel(
                systemImage: "waveform.path.ecg",
                isActive: scopeController.mode != .off || scopeController.elZoneEnabled
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("\(TroveL10n.t("scope.mode.waveform", fallback: "Waveform")) (⌥W) · \(TroveL10n.t("scope.mode.parade", fallback: "RGB Parade")) (⌥P) · \(TroveL10n.t("scope.mode.vectorscope", fallback: "Vectorscope")) (⌥D) · \(TroveL10n.t("scope.elzone.title", fallback: "EL Zone ±6 EV")) (⌥E)")
        .accessibilityLabel(TroveL10n.t("lightbox.inspect.scopes_a11y", fallback: "光学示波器与曝光假色"))
    }

    private var softProofMenu: some View {
        let profiles = Array(ColorSyncSoftProofEngine.shared.availableProfiles().prefix(12))
        return Menu {
            Button {
                controller.toggleSoftProof()
            } label: {
                Label(
                    controller.softProofEnabled
                        ? TroveL10n.t("lightbox.inspect.softproof_disable", fallback: "关闭软打样 (⇧S)")
                        : TroveL10n.t("lightbox.inspect.softproof_enable", fallback: "开启 ColorSync 软打样 (⇧S)"),
                    systemImage: controller.softProofEnabled ? "checkmark.circle.fill" : "printer.dotmatrix"
                )
            }
            if !profiles.isEmpty {
                Divider()
                ForEach(profiles) { prof in
                    let isSelected = controller.softProofEnabled && controller.softProofProfile?.id == prof.id
                    Button {
                        controller.setSoftProofProfile(prof)
                    } label: {
                        Label(
                            "\(prof.name) (\(prof.colorSpace.badgeText))",
                            systemImage: isSelected ? "checkmark" : "circle"
                        )
                    }
                }
            }
            if controller.softProofEnabled {
                Divider()
                Button {
                    controller.showOutOfGamut.toggle()
                    controller.stageView?.syncFromController()
                } label: {
                    Label(
                        TroveL10n.t("lightbox.inspect.gamut_warn", fallback: "超色域溢出警告"),
                        systemImage: controller.showOutOfGamut ? "checkmark" : "exclamationmark.triangle"
                    )
                }
                Button {
                    controller.softProofSimulatePaperWhite.toggle()
                    controller.stageView?.syncFromController()
                } label: {
                    Label(
                        TroveL10n.t("lightbox.inspect.paper_white", fallback: "模拟纸白"),
                        systemImage: controller.softProofSimulatePaperWhite ? "checkmark" : "doc"
                    )
                }
            }
        } label: {
            LightboxCircularMenuLabel(
                systemImage: "printer.filled.and.paper",
                isActive: controller.softProofEnabled
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(TroveL10n.t("lightbox.inspect.softproof_help", fallback: "ColorSync 33³ ICC 软打样与色域预警 (⇧S)"))
        .accessibilityLabel(TroveL10n.t("lightbox.inspect.softproof_a11y", fallback: "ColorSync 软打样"))
    }
}

private struct LightboxPixelAndTileSectionView: View {
    @ObservedObject var controller: MetalMediaStageController

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Button {
                    controller.togglePixelArtNearest()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.grid.3x3")
                            .font(.caption2)
                        Text(TroveL10n.t("stage.2d.pixel_nearest", fallback: "像素最近邻"))
                            .font(.caption2.weight(controller.pixelArtNearest ? .semibold : .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(controller.pixelArtNearest ? Color.white : Color.primary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        controller.pixelArtNearest ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .help(TroveL10n.t("stage.2d.pixel_nearest_help", fallback: "切换最近邻无插值采样并吸附整数倍缩放"))

                if controller.pixelArtNearest {
                    Button {
                        controller.stepIntegerZoom(direction: -1)
                    } label: {
                        Image(systemName: "minus")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.primary)
                            .frame(width: 22, height: 22)
                            .background(TroveGlassTokens.darkStageHoverFill, in: Circle())
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .accessibilityLabel(TroveL10n.t("stage.2d.pixel_zoom_out", fallback: "整数倍缩小"))
                    .help(TroveL10n.t("stage.2d.pixel_zoom_out", fallback: "整数倍缩小"))

                    Button {
                        controller.stepIntegerZoom(direction: 1)
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.primary)
                            .frame(width: 22, height: 22)
                            .background(TroveGlassTokens.darkStageHoverFill, in: Circle())
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .accessibilityLabel(TroveL10n.t("stage.2d.pixel_zoom_in", fallback: "整数倍放大"))
                    .help(TroveL10n.t("stage.2d.pixel_zoom_in", fallback: "整数倍放大"))
                }
            }

            HStack(spacing: 4) {
                Button {
                    controller.toggleTileMode3x3()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "squareshape.split.3x3")
                            .font(.caption2)
                        Text(TroveL10n.t("stage.2d.tile_3x3_short", fallback: "3×3 平铺"))
                            .font(.caption2.weight(controller.tileMode3x3 ? .semibold : .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(controller.tileMode3x3 ? Color.white : Color.primary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        controller.tileMode3x3 ? Color.teal.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .help(TroveL10n.t("stage.2d.tile_3x3_help", fallback: "3×3 无缝纹理平铺预览，拖动画布可实时平移接缝"))

                if controller.tileMode3x3 {
                    Button {
                        controller.showTileSeamCrosshair.toggle()
                        controller.stageView?.syncFromController()
                    } label: {
                        Text(TroveL10n.t("stage.2d.seam_guides", fallback: "接缝线"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(controller.showTileSeamCrosshair ? Color.primary : Color.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(
                                controller.showTileSeamCrosshair ? TroveGlassTokens.darkStageHoverFill : TroveGlassTokens.darkStageSurfaceFill,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                }
            }
        }
    }
}

private struct LightboxRawSectionView: View {
    @ObservedObject var controller: MetalMediaStageController
    let itemId: String?
    let mediaPipeline: MediaDecodePipeline?
    let onScheduleRAWExposureReload: (Float) -> Void

    var body: some View {
        HStack(spacing: 4) {
            if controller.isRAWAsset {
                Button {
                    controller.rawDecodeMode = controller.rawDecodeMode == .embeddedPreview
                        ? .linear16BitFull
                        : .embeddedPreview
                    controller.reloadPrimaryWithRAWSettings()
                } label: {
                    let isLinear = controller.rawDecodeMode == .linear16BitFull
                    Text(
                        isLinear
                            ? TroveL10n.t("lightbox.raw.linear_short", fallback: "RAW 线性")
                            : TroveL10n.t("lightbox.raw.preview_short", fallback: "RAW 预览")
                    )
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isLinear ? Color.white : Color.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(
                            isLinear ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                            in: Capsule()
                        )
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .help(TroveL10n.t("stage.2d.raw_mode_help", fallback: "在 RAW 内嵌快速预览与 CIRAWFilter 16-bit 线性全解之间切换"))

                if controller.rawDecodeMode == .linear16BitFull {
                    HStack(spacing: 4) {
                        Text("EV")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Slider(
                            value: Binding(
                                get: { Double(controller.rawExposureEV) },
                                set: { onScheduleRAWExposureReload(Float($0)) }
                            ),
                            in: -3.0...3.0,
                            step: 0.1
                        )
                        .controlSize(.mini)
                        .frame(width: 72)

                        Text(String(format: "%+.1f", controller.rawExposureEV))
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(abs(controller.rawExposureEV) > 0.05 ? Color.accentColor : Color.secondary)
                            .frame(width: 34, alignment: .trailing)
                            .onTapGesture(count: 2) {
                                onScheduleRAWExposureReload(0.0)
                            }
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                    .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    .help(TroveL10n.t("stage.2d.raw_ev_help", fallback: "调整 RAW 曝光补偿 (-3.0 至 +3.0 EV，双击数值归零)"))
                }
            }

            if controller.companionPreviewPath != nil {
                Button {
                    controller.switchRAWCompanionSource(
                        showCompanion: false,
                        itemId: itemId,
                        mediaPipeline: mediaPipeline
                    )
                } label: {
                    let isRawActive = !controller.showingCompanionPreview && controller.compareMode != .splitWipe
                    Text("RAW")
                        .font(.caption2.weight(isRawActive ? .bold : .medium))
                        .foregroundStyle(isRawActive ? Color.white : Color.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(
                            isRawActive ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                            in: Capsule()
                        )
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))

                Button {
                    controller.switchRAWCompanionSource(
                        showCompanion: true,
                        itemId: itemId,
                        mediaPipeline: mediaPipeline
                    )
                } label: {
                    let isJpgActive = controller.showingCompanionPreview && controller.compareMode != .splitWipe
                    Text(TroveL10n.t("stage.2d.raw_companion_jpg", fallback: "伴生 JPG"))
                        .font(.caption2.weight(isJpgActive ? .bold : .medium))
                        .foregroundStyle(isJpgActive ? Color.white : Color.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(
                            isJpgActive ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                            in: Capsule()
                        )
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))

                Button {
                    controller.toggleCompanionSplitCompare(
                        itemId: itemId,
                        mediaPipeline: mediaPipeline
                    )
                } label: {
                    let isSplitActive = controller.compareMode == .splitWipe
                    HStack(spacing: 4) {
                        Image(systemName: "rectangle.lefthalf.inset.filled.arrow.left")
                            .font(.caption2)
                        Text(TroveL10n.t("stage.2d.raw_split_compare", fallback: "卷帘对照"))
                            .font(.caption2.weight(isSplitActive ? .bold : .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(isSplitActive ? Color.white : Color.primary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        isSplitActive ? Color.indigo.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            }
        }
    }
}
