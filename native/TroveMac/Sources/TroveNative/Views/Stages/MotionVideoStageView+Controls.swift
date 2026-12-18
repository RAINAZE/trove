import AppKit
import AVFoundation
import SwiftUI

extension MotionVideoStageView {
    // MARK: - Top Compact Pro Video Toolbar

    var proVideoTopToolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                proVideoTopBadges.fixedSize()
                Spacer(minLength: 6)
                videoTools
            }
            videoTools
            ScrollView(.horizontal, showsIndicators: false) { videoTools }
        }
        .frame(height: 28)
    }

    private var videoTools: some View {
        HStack(spacing: 5) {
            proVideoTopVFXLUTButtons
            proVideoTopTransformGuideButtons
            proVideoTopDrawerOutboundButtons
        }
        .fixedSize()
    }

    private var proVideoTopBadges: some View {
        HStack(spacing: 5) {
            if videoController.isHDRContent {
                Text("HDR")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.yellow)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2.5)
                    .background(Color.yellow.opacity(0.18), in: Capsule())
            }
            if context.traits.contains(.logColorSpace) || detectedLogProfileHint != nil {
                Text("LOG")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2.5)
                    .background(Color.orange.opacity(0.20), in: Capsule())
            }
            if videoController.hasAlphaChannel || context.traits.contains(.vfxOverlay) {
                Text("ALPHA")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.purple)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2.5)
                    .background(Color.purple.opacity(0.20), in: Capsule())
            }
            if videoController.naturalPixelSize.width > 1 && videoController.naturalPixelSize.height > 1 {
                let w = Int(videoController.naturalPixelSize.width.rounded())
                let h = Int(videoController.naturalPixelSize.height.rounded())
                let fpsVal = videoController.nominalFrameRate
                let fpsStr = abs(fpsVal - fpsVal.rounded()) < 0.05
                    ? "\(Int(fpsVal.rounded()))fps"
                    : String(format: "%.2ffps", fpsVal)
                Text("\(w)×\(h) · \(fpsStr)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var proVideoTopVFXLUTButtons: some View {
        HStack(spacing: 5) {
            // 1. VFX Blend / Channel (Normal / RGB / Alpha Matte) / Backdrop Popover
            Button {
                showVFXPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: channelMode == .alphaMatte ? "circle.lefthalf.filled" : "checkerboard.rectangle")
                        .font(.system(size: 11, weight: .semibold))
                    Text(channelMode == .normal
                         ? TroveL10n.t("video.toolbar.vfx_channel", fallback: "通道 / 混合")
                         : channelMode.shortBadge)
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(hasNonDefaultVFXOrChannel ? Color.purple : Color.primary)
                .padding(.horizontal, 8.5)
                .padding(.vertical, 4)
                .background(
                    hasNonDefaultVFXOrChannel ? Color.purple.opacity(0.18) : TroveGlassTokens.darkStageSurfaceFill,
                    in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(
                        hasNonDefaultVFXOrChannel ? Color.purple.opacity(0.38) : TroveGlassTokens.darkStageBorder,
                        lineWidth: 0.5
                    )
                )
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showVFXPopover, arrowEdge: .bottom) {
                vfxAndChannelPopover
            }
            .help(TroveL10n.t("video.toolbar.vfx_channel_help", fallback: "Alpha 遮罩 / RGB 通道 / 混合模式 / 棋盘格底图"))

            // 2. 3D LUT / Camera Log Popover + Quick `\` Bypass Pill
            HStack(spacing: 2) {
                Button {
                    showLUTPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "camera.filters")
                            .font(.system(size: 11, weight: .semibold))
                        Text(mountedLUT?.title ?? TroveL10n.t("video.toolbar.lut", fallback: "3D LUT"))
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .frame(maxWidth: 118, alignment: .leading)
                    }
                    .foregroundStyle((lutEnabled && mountedLUT != nil) ? Color.orange : Color.primary)
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 4)
                    .background(
                        (lutEnabled && mountedLUT != nil) ? Color.orange.opacity(0.18) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            (lutEnabled && mountedLUT != nil) ? Color.orange.opacity(0.38) : TroveGlassTokens.darkStageBorder,
                            lineWidth: 0.5
                        )
                    )
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showLUTPopover, arrowEdge: .bottom) {
                    VideoLUTPickerPopoverView(
                        libHandle: appState?.libHandle,
                        detectedLogProfile: detectedLogProfileHint,
                        mountedLUT: $mountedLUT,
                        lutEnabled: $lutEnabled,
                        lutIntensity: $lutIntensity,
                        lutSplitEnabled: $lutSplitEnabled,
                        lutSplitPosition: $lutSplitPosition,
                        onBrowseCustomLUT: { openCubeLUTPanel() },
                        onToast: onToast
                    )
                }

                if mountedLUT != nil {
                    Button {
                        lutEnabled.toggle()
                    } label: {
                        Text(lutEnabled ? "LUT" : TroveL10n.t("video.toolbar.lut_orig", fallback: "原片"))
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(lutEnabled ? Color.white : Color.primary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(lutEnabled ? Color.orange : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("video.toolbar.lut_bypass_help", fallback: "按 \\ 快速切换 3D LUT / 原片对比"))
                }
            }
        }
    }

    private var proVideoTopTransformGuideButtons: some View {
        HStack(spacing: 5) {
            // 3. Flip H (F)
            Button {
                flipHorizontal.toggle()
            } label: {
                Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(flipHorizontal ? Color.accentColor : Color.primary)
                    .frame(width: 26, height: 24)
                    .background(
                        flipHorizontal ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("video.toolbar.flip_h_help", fallback: "水平镜像翻转 (F)"))
            .help(TroveL10n.t("video.toolbar.flip_h_help", fallback: "水平镜像翻转 (F)"))

            // 4. Rotate 90° CW
            Button {
                userRotationTurns = (userRotationTurns + 1) % 4
                panNormalized = .zero
            } label: {
                Image(systemName: "rotate.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(userRotationTurns != 0 ? Color.accentColor : Color.primary)
                    .frame(width: 26, height: 24)
                    .background(
                        userRotationTurns != 0 ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("video.toolbar.rotate_help", fallback: "顺时针旋转 90°"))
            .help(TroveL10n.t("video.toolbar.rotate_help", fallback: "顺时针旋转 90°"))

            // 5. Zoom (Z) Menu 1x / 2x / 4x / 8x
            Menu {
                ForEach([1.0, 2.0, 4.0, 8.0], id: \.self) { z in
                    Button {
                        zoomScale = z
                        if z <= 1.01 { panNormalized = .zero }
                    } label: {
                        HStack {
                            Text("\(Int(z))×")
                            if abs(zoomScale - z) < 0.05 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(zoomScale > 1.05 ? String(format: "%.0f×", zoomScale) : "1×")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                }
                .foregroundStyle(zoomScale > 1.05 ? Color.accentColor : Color.primary)
                .padding(.horizontal, 7.5)
                .padding(.vertical, 4)
                .background(
                    zoomScale > 1.05 ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                    in: Capsule()
                )
                .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(TroveL10n.t("video.toolbar.zoom_help", fallback: "画面缩放 (Z 键在 1× / 2× 间切换)"))

            // 6. Composition & Safe-Area Guides (G)
            Menu {
                ForEach(VideoCompositionGuide.allCases) { guide in
                    Button {
                        activeGuide = guide
                    } label: {
                        HStack {
                            Text(guide.label)
                            if activeGuide == guide {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "grid")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(activeGuide != .none ? Color.accentColor : Color.primary)
                    .frame(width: 26, height: 24)
                    .background(
                        activeGuide != .none ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(TroveL10n.t("video.toolbar.guides_help", fallback: "构图参考线与社媒安全区 (G 键轮换)"))
        }
    }

    private var proVideoTopDrawerOutboundButtons: some View {
        HStack(spacing: 5) {
            // 6b. 16-Frame Storyboard Quick Peek
            Button {
                showContactPeekSheet = true
            } label: {
                Image(systemName: "rectangle.grid.3x2")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(showContactPeekSheet ? Color.accentColor : Color.primary)
                    .frame(width: 26, height: 24)
                    .background(
                        showContactPeekSheet ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("video.toolbar.contact_peek_help", fallback: "全片关键帧速览（点按画面跳转时间点）"))
            .accessibilityLabel(TroveL10n.t("video.toolbar.contact_peek", fallback: "关键帧速览"))

            // 7. Shot Markers Drawer Toggle
            Button {
                troveWithAnimation(.easeInOut(duration: 0.18)) {
                    activeSideDrawer = (activeSideDrawer == .markers) ? nil : .markers
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                    if !videoController.bookmarks.isEmpty {
                        Text("\(videoController.bookmarks.count)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                    }
                }
                .foregroundStyle(activeSideDrawer == .markers ? Color.accentColor : Color.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    activeSideDrawer == .markers ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                    in: Capsule()
                )
                .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("video.toolbar.markers_help", fallback: "展开/收起镜头标记抽屉"))

            // 8. Subtitles & On-Device Transcript Drawer Toggle
            Button {
                troveWithAnimation(.easeInOut(duration: 0.18)) {
                    activeSideDrawer = (activeSideDrawer == .transcript) ? nil : .transcript
                }
            } label: {
                Image(systemName: "captions.bubble")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(activeSideDrawer == .transcript ? Color.accentColor : Color.primary)
                    .frame(width: 26, height: 24)
                    .background(
                        activeSideDrawer == .transcript ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("video.toolbar.transcript_help", fallback: "展开/收起字幕与端侧语音转写抽屉"))
            .help(TroveL10n.t("video.toolbar.transcript_help", fallback: "展开/收起字幕与端侧语音转写抽屉"))

            // 9. Outbound Actions Menu (Copy/Export/Import Frame, Trim Subclip, GIF, Contact Sheet, Markers)
            VideoOutboundActionsMenu(
                owner: appState, itemID: context.itemId,
                primaryURL: primaryURL,
                assetTitle: context.name,
                controller: videoController,
                activeLUT: mountedLUT,
                lutEnabled: lutEnabled,
                lutIntensity: Float(lutIntensity),
                mirrorHorizontal: flipHorizontal,
                userRotationDeg: userRotationTurns * 90,
                canImportFrame: canImportFrame,
                readOnlyReason: readOnlyReason,
                onSaveFrameToLibrary: { cg, sec in
                    if let onSaveFrameImage {
                        onSaveFrameImage(cg, sec)
                    } else {
                        onCaptureFrame()
                    }
                },
                onOpenQuickLook: onOpenQuickLook,
                onOpenDefaultApp: onOpenDefaultApp,
                onToast: onToast,
                onDistillHighlight: appState.map { state in
                    let srcIdx = Int(context.itemIdx)
                    return { trimmedURL, markOriginalReject in
                        await state.distillHighlightSubclip(
                            sourceItemIdx: srcIdx,
                            trimmedURL: trimmedURL,
                            markOriginalReject: markOriginalReject
                        )
                    }
                }
            )
        }
    }

    // MARK: - VFX Blend / Channel / Backdrop Popover

    private var vfxAndChannelPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(TroveL10n.t("video.vfx.popover_title", fallback: "通道检查与 VFX 合成"))
                    .font(.callout.weight(.semibold))
                Spacer()
                if hasNonDefaultVFXOrChannel {
                    Button(TroveL10n.t("video.vfx.reset", fallback: "重置")) {
                        vfxBlendMode = .normal
                        vfxBackdrop = .dark
                        channelMode = .normal
                        didUserChangeBackdrop = true
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(TroveL10n.t("video.channel.section", fallback: "通道视图"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    ForEach(MotionChannelMode.allCases) { mode in
                        let active = channelMode == mode
                        Button(mode.label) {
                            channelMode = mode
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(active ? .semibold : .regular))
                        .foregroundStyle(active ? Color.white : Color.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(active ? Color.accentColor : Color.primary.opacity(0.08), in: Capsule())
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(TroveL10n.t("motion.vfx.blend_label", fallback: "混合"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    ForEach(MotionVFXBlendMode.allCases) { mode in
                        let active = vfxBlendMode == mode
                        Button(mode.label) {
                            vfxBlendMode = mode
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(active ? .semibold : .regular))
                        .foregroundStyle(active ? Color.white : Color.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(active ? Color.purple : Color.primary.opacity(0.08), in: Capsule())
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(TroveL10n.t("motion.vfx.bg_label", fallback: "底图"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    ForEach(MotionVFXBackdrop.allCases) { bg in
                        let active = vfxBackdrop == bg
                        Button(bg.label) {
                            vfxBackdrop = bg
                            didUserChangeBackdrop = true
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(active ? .semibold : .regular))
                        .foregroundStyle(active ? Color.white : Color.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(active ? Color.accentColor : Color.primary.opacity(0.08), in: Capsule())
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 316)
    }

    // MARK: - Unified Pro Video Transport Bar

    var proVideoTransportBar: some View {
        ViewThatFits(in: .horizontal) {
            transportControls
            ScrollView(.horizontal, showsIndicators: false) { transportControls }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .troveDarkStageGlassPill(interactive: false)
    }

    private var transportControls: some View {
        HStack(spacing: 6) {
            transportShuttleAndStepCluster
            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
            transportSpeedAndLoopCluster
            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
            transportVolumeAndQuickActionsCluster
        }
        .fixedSize()
    }

    private var transportShuttleAndStepCluster: some View {
        HStack(spacing: 6) {
            // 1. J / K / L Shuttle + Play/Pause Cluster
            HStack(spacing: 2) {
                Button {
                    videoController.shuttleBackward()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(videoController.shuttleRate < -0.05 ? Color.accentColor : Color.primary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.transport.shuttle_back", fallback: "倒放穿梭 (J: -1× / -2× / -4×)"))
                .help(TroveL10n.t("video.transport.shuttle_back", fallback: "倒放穿梭 (J: -1× / -2× / -4×)"))

                Button {
                    videoController.togglePlayPause()
                } label: {
                    Image(systemName: videoController.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.accentColor, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.transport.play_pause", fallback: "播放 / 暂停 (Space / K)"))
                .help(TroveL10n.t("video.transport.play_pause", fallback: "播放 / 暂停 (Space / K)"))

                Button {
                    videoController.shuttleForward()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(videoController.shuttleRate > 1.05 ? Color.accentColor : Color.primary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.transport.shuttle_fwd", fallback: "快进穿梭 (L: 1× / 2× / 4× / 8×)"))
                .help(TroveL10n.t("video.transport.shuttle_fwd", fallback: "快进穿梭 (L: 1× / 2× / 4× / 8×)"))
            }

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            // 2. Frame-Accurate Stepping (-10f / -1f / +1f / +10f)
            HStack(spacing: 2) {
                Button {
                    videoController.stepFrame(-10)
                } label: {
                    Text("-10f")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .frame(height: 24)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("video.transport.step_back_10", fallback: "后退 10 帧 (⇧,)"))

                Button {
                    videoController.stepFrame(-1)
                } label: {
                    Image(systemName: "backward.frame.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.transport.step_back_1", fallback: "上一帧 (,)"))
                .help(TroveL10n.t("video.transport.step_back_1", fallback: "上一帧 (,)"))

                Button {
                    videoController.stepFrame(1)
                } label: {
                    Image(systemName: "forward.frame.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.transport.step_fwd_1", fallback: "下一帧 (.)"))
                .help(TroveL10n.t("video.transport.step_fwd_1", fallback: "下一帧 (.)"))

                Button {
                    videoController.stepFrame(10)
                } label: {
                    Text("+10f")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .frame(height: 24)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("video.transport.step_fwd_10", fallback: "前进 10 帧 (⇧.)"))
            }
        }
    }

    private var transportSpeedAndLoopCluster: some View {
        MotionTransportSpeedAndLoopClusterView(videoController: videoController)
    }

    private var transportVolumeAndQuickActionsCluster: some View {
        MotionTransportVolumeAndActionsClusterView(
            videoController: videoController,
            showVolumePopover: $showVolumePopover,
            isWritable: appState?.isWritable ?? true,
            readOnlyReason: appState?.readOnlyReasonMessage ?? readOnlyReason,
            canImportFrame: canImportFrame,
            isSavingFrameQuick: isSavingFrameQuick,
            onAddBookmark: {
                if let st = appState, !st.isWritable {
                    onToast(st.readOnlyReasonMessage, .warning)
                    return
                }
                _ = videoController.addBookmarkAtCurrentTime()
                if activeSideDrawer == nil {
                    troveWithAnimation(.easeInOut(duration: 0.18)) {
                        activeSideDrawer = .markers
                    }
                }
            },
            onCopyCurrentFrame: { copyCurrentFrameQuick() },
            onSaveCurrentFrame: { saveCurrentFrameQuick() }
        )
    }

    private func formatSpeedLabel(_ rate: Float) -> String {
        TroveViewFormatters.speedLabel(rate)
    }

    func copyCurrentFrameQuick() {
        let url = primaryURL
        let sec = videoController.currentTimeSeconds
        let lut = (lutEnabled ? mountedLUT?.toLUT3DAsset() : nil)
        let intensity = Float(lutIntensity)
        let mirror = flipHorizontal
        let rot = userRotationTurns * 90
        Task {
            do {
                try await VideoOutboundExporter.copyFrameToPasteboard(
                    url: url,
                    at: sec,
                    lut: lut,
                    lutIntensity: intensity,
                    mirror: mirror,
                    userRotationDeg: rot
                )
                await MainActor.run {
                    onToast(TroveL10n.t("video.outbound.frame_copied", fallback: "已复制当前视频帧到剪贴板"), .success)
                }
            } catch {
                await MainActor.run {
                    onToast(error.localizedDescription, .warning)
                }
            }
        }
    }

    private func saveCurrentFrameQuick() {
        guard canImportFrame else {
            onToast(readOnlyReason, .warning)
            return
        }
        guard let onSaveFrameImage else {
            onCaptureFrame()
            return
        }
        let url = primaryURL
        let sec = videoController.currentTimeSeconds
        let lut = (lutEnabled ? mountedLUT?.toLUT3DAsset() : nil)
        let intensity = Float(lutIntensity)
        let mirror = flipHorizontal
        let rot = userRotationTurns * 90
        isSavingFrameQuick = true
        Task {
            do {
                let cg = try await VideoOutboundExporter.extractFrame(
                    url: url,
                    at: sec,
                    lut: lut,
                    lutIntensity: intensity,
                    mirrorHorizontal: mirror,
                    userRotationDeg: rot
                )
                await MainActor.run {
                    isSavingFrameQuick = false
                    onSaveFrameImage(cg, sec)
                }
            } catch {
                await MainActor.run {
                    isSavingFrameQuick = false
                    onToast(error.localizedDescription, .warning)
                }
            }
        }
    }

    // MARK: - Image Sequence VFX Blend + 3D LUT Bar

    var motionVFXLUTBar: some View {
        MotionVFXLUTBarView(
            vfxBlendMode: $vfxBlendMode,
            vfxBackdrop: $vfxBackdrop,
            didUserChangeBackdrop: $didUserChangeBackdrop,
            mountedLUT: $mountedLUT,
            lutEnabled: $lutEnabled,
            lutIntensity: $lutIntensity,
            lutSplitEnabled: $lutSplitEnabled,
            onOpenCubeLUTPanel: { openCubeLUTPanel() }
        )
    }

    private func openCubeLUTPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = TroveL10n.t("motion.lut.panel_title", fallback: "选择临时挂载的 3D LUT (.cube / .3dl / .look)")
        let lutTypes = ["cube", "3dl", "look"].compactMap { UTType(filenameExtension: $0) }
        if !lutTypes.isEmpty {
            panel.allowedContentTypes = lutTypes
        }
        panel.begin { resp in
            guard resp == .OK, let url = panel.url else { return }
            Task.detached(priority: .userInitiated) {
                do {
                    let asset = try LUT3DLoader.load(fromFileURL: url)
                    let parsed = CubeLUT3DData(from: asset)
                    await MainActor.run {
                        self.mountedLUT = parsed
                        self.lutEnabled = true
                        self.lutIntensity = 1.0
                        self.onToast(
                            TroveL10n.f("motion.lut.mounted_toast", fallback: "已挂载 3D LUT：%@ (%d³)", parsed.title, parsed.size),
                            .success
                        )
                    }
                } catch {
                    await MainActor.run {
                        self.onToast(error.localizedDescription, .warning)
                    }
                }
            }
        }
    }
}

// MARK: - Extracted Motion Video Subviews (Shrinks MotionVideoStageView.__swift5_typeref & body __text)

private struct MotionTransportSpeedAndLoopClusterView: View {
    @ObservedObject var videoController: LightboxVideoController

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(LightboxVideoController.speedPresets, id: \.self) { rate in
                    Button {
                        videoController.setPlaybackRate(rate)
                    } label: {
                        HStack {
                            Text(TroveViewFormatters.speedLabel(rate))
                            if rate <= 0.15 || rate >= 3.5 {
                                Text(TroveL10n.t("video.speed.auto_mute_tag", fallback: "(自动静音)"))
                            }
                            if abs(videoController.playbackRate - rate) < 0.02 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(TroveViewFormatters.speedLabel(videoController.playbackRate))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    if videoController.isAutoMutedForExtremeSpeed {
                        Image(systemName: "speaker.slash")
                            .font(.system(size: 9))
                            .foregroundStyle(.orange)
                    }
                }
                .foregroundStyle(abs(videoController.playbackRate - 1.0) > 0.02 ? Color.accentColor : Color.primary)
                .padding(.horizontal, 7.5)
                .padding(.vertical, 3.5)
                .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(TroveL10n.t("video.transport.speed_help", fallback: "倍速播放 (0.1× – 4×，保持音高，极速自动静音)"))

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            HStack(spacing: 3) {
                Button {
                    videoController.setLoopIn()
                } label: {
                    Text("I")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(videoController.loopInSeconds != nil ? Color.orange : Color.primary)
                        .frame(width: 22, height: 22)
                        .background(
                            videoController.loopInSeconds != nil ? Color.orange.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .help(ClipText.t("videoIn"))

                Button {
                    videoController.setLoopOut()
                } label: {
                    Text("O")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(videoController.loopOutSeconds != nil ? Color.orange : Color.primary)
                        .frame(width: 22, height: 22)
                        .background(
                            videoController.loopOutSeconds != nil ? Color.orange.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .help(ClipText.t("videoOut"))

                if videoController.loopInSeconds != nil || videoController.loopOutSeconds != nil {
                    Button {
                        videoController.clearABLoop()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(TroveL10n.t("video.transport.clear_io", fallback: "清除入/出点"))
                    .help(TroveL10n.t("video.transport.clear_io", fallback: "清除入/出点"))
                }

                Button {
                    if videoController.loopInSeconds != nil && videoController.loopOutSeconds != nil {
                        videoController.toggleABLoop()
                    } else {
                        videoController.toggleLoop()
                    }
                } label: {
                    let abActive = videoController.isABLoopEnabled
                    let loopActive = videoController.isLooping
                    Image(systemName: abActive ? "repeat.1" : "repeat")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(abActive ? Color.orange : (loopActive ? Color.accentColor : Color.secondary))
                        .frame(width: 24, height: 24)
                        .background(
                            abActive ? Color.orange.opacity(0.18) : (loopActive ? Color.accentColor.opacity(0.18) : Color.clear),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.transport.loop_help", fallback: "循环播放 / A-B 区间循环"))
                .help(TroveL10n.t("video.transport.loop_help", fallback: "循环播放 / A-B 区间循环"))
            }
        }
    }
}

private struct MotionTransportVolumeAndActionsClusterView: View {
    @ObservedObject var videoController: LightboxVideoController
    @Binding var showVolumePopover: Bool
    let isWritable: Bool
    let readOnlyReason: String
    let canImportFrame: Bool
    let isSavingFrameQuick: Bool
    let onAddBookmark: () -> Void
    let onCopyCurrentFrame: () -> Void
    let onSaveCurrentFrame: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                Button {
                    videoController.toggleMute()
                } label: {
                    let icon: String = {
                        if !videoController.hasAudioTrack { return "speaker.slash" }
                        if videoController.isEffectivelyMuted || videoController.volume <= 0.01 { return "speaker.slash.fill" }
                        if videoController.volume < 0.5 { return "speaker.wave.1.fill" }
                        return "speaker.wave.2.fill"
                    }()
                    Image(systemName: icon)
                        .font(.system(size: 11.5))
                        .foregroundStyle(
                            !videoController.hasAudioTrack
                                ? Color.secondary.opacity(0.4)
                                : (videoController.isAutoMutedForExtremeSpeed ? Color.orange : Color.primary)
                        )
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .disabled(!videoController.hasAudioTrack)
                .accessibilityLabel(TroveL10n.t("video.transport.mute_help", fallback: "静音 / 取消静音"))
                .help(TroveL10n.t("video.transport.mute_help", fallback: "静音 / 取消静音"))

                if videoController.hasAudioTrack {
                    Button {
                        showVolumePopover.toggle()
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14, height: 22)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(TroveL10n.t("video.transport.mute_help", fallback: "静音 / 取消静音"))
                    .help(TroveL10n.t("video.transport.mute_help", fallback: "静音 / 取消静音"))
                    .popover(isPresented: $showVolumePopover, arrowEdge: .top) {
                        HStack(spacing: 8) {
                            Image(systemName: "speaker.fill").font(.caption2).foregroundStyle(.secondary)
                            Slider(
                                value: Binding(
                                    get: { Double(videoController.volume) },
                                    set: { videoController.setVolume(Float($0)) }
                                ),
                                in: 0...1
                            )
                            .controlSize(.small)
                            .frame(width: 110)
                            Text("\(Int((videoController.volume * 100).rounded()))%")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 32, alignment: .trailing)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                Button(action: onAddBookmark) {
                    HStack(spacing: 3) {
                        Image(systemName: "bookmark.fill")
                        Text("M").font(.caption2.weight(.medium))
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 6)
                    .frame(height: 24)
                    .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!isWritable)
                .opacity(isWritable ? 1.0 : 0.45)
                .accessibilityLabel(TroveL10n.t("video.transport.add_marker", fallback: "添加镜头标记 (M 点标记 / ⇧M 区间标记)"))
                .help(
                    isWritable
                        ? TroveL10n.t("video.transport.add_marker", fallback: "添加镜头标记 (M 点标记 / ⇧M 区间标记)")
                        : readOnlyReason
                )

                Button(action: onCopyCurrentFrame) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .frame(width: 26, height: 24)
                        .background(TroveGlassTokens.darkStageSurfaceFill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.outbound.copy_frame", fallback: "复制当前帧 (⌘⇧C)"))
                .help(TroveL10n.t("video.outbound.copy_frame", fallback: "复制当前帧 (⌘⇧C)"))

                Button(action: onSaveCurrentFrame) {
                    if isSavingFrameQuick {
                        ProgressView().controlSize(.mini).frame(width: 26, height: 24)
                    } else {
                        Image(systemName: "camera")
                            .font(.system(size: 11.5))
                            .foregroundStyle(canImportFrame ? Color.primary : Color.secondary.opacity(0.4))
                            .frame(width: 26, height: 24)
                            .background(TroveGlassTokens.darkStageSurfaceFill, in: Circle())
                    }
                }
                .buttonStyle(.plain)
                .disabled(!canImportFrame || isSavingFrameQuick)
                .accessibilityLabel(TroveL10n.t("motion.capture_frame", fallback: "截取当前帧入库"))
                .help(canImportFrame ? TroveL10n.t("motion.capture_frame", fallback: "截取当前帧入库") : readOnlyReason)
            }
        }
    }
}

private struct MotionVFXLUTBarView: View {
    @Binding var vfxBlendMode: MotionVFXBlendMode
    @Binding var vfxBackdrop: MotionVFXBackdrop
    @Binding var didUserChangeBackdrop: Bool
    @Binding var mountedLUT: CubeLUT3DData?
    @Binding var lutEnabled: Bool
    @Binding var lutIntensity: Double
    @Binding var lutSplitEnabled: Bool
    let onOpenCubeLUTPanel: () -> Void

    var body: some View {
        FlowLayout(spacing: 8, lineSpacing: 6) {
            HStack(spacing: 3) {
                Text(TroveL10n.t("motion.vfx.blend_label", fallback: "混合"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 3)
                ForEach(MotionVFXBlendMode.allCases) { mode in
                    let active = vfxBlendMode == mode
                    Button(mode.label) {
                        vfxBlendMode = mode
                    }
                    .buttonStyle(.plain)
                    .font(.caption2.weight(active ? .semibold : .regular))
                    .foregroundStyle(active ? Color.white : Color.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(active ? Color.purple.opacity(0.82) : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                }
            }

            HStack(spacing: 3) {
                Text(TroveL10n.t("motion.vfx.bg_label", fallback: "底图"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 3)
                ForEach(MotionVFXBackdrop.allCases) { bg in
                    let active = vfxBackdrop == bg
                    Button(bg.label) {
                        vfxBackdrop = bg
                        didUserChangeBackdrop = true
                    }
                    .buttonStyle(.plain)
                    .font(.caption2.weight(active ? .semibold : .regular))
                    .foregroundStyle(active ? Color.white : Color.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(active ? Color.accentColor.opacity(0.84) : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                }
            }

            HStack(spacing: 6) {
                Button(action: onOpenCubeLUTPanel) {
                    Label(
                        mountedLUT?.title ?? TroveL10n.t("motion.lut.mount_cube", fallback: "挂载 3D LUT…"),
                        systemImage: "cube.fill"
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.orange.opacity(0.18), in: Capsule())
                }
                .buttonStyle(.plain)

                if mountedLUT == nil {
                    Button {
                        mountedLUT = CubeLUT3DData.makeBuiltInRec709LogCurve()
                        lutEnabled = true
                        lutIntensity = 1.0
                    } label: {
                        Text(TroveL10n.t("motion.lut.rec709_quick", fallback: "Rec.709 还原"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        lutEnabled.toggle()
                    } label: {
                        Text(lutEnabled ? TroveL10n.t("motion.lut.bypass_on", fallback: "LUT 开") : TroveL10n.t("motion.lut.bypass_off", fallback: "原片 A/B"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(lutEnabled ? Color.white : Color.primary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(lutEnabled ? Color.orange : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Slider(value: $lutIntensity, in: 0...1)
                        .controlSize(.mini)
                        .frame(width: 68)

                    Text("\(Int((lutIntensity * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 30, alignment: .trailing)

                    Button {
                        mountedLUT = nil
                        lutEnabled = false
                        lutSplitEnabled = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(TroveL10n.t("motion.lut.unload", fallback: "卸载 LUT"))
                    .help(TroveL10n.t("motion.lut.unload", fallback: "卸载 LUT"))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)
    }
}
