import AppKit
import SwiftUI

extension LightboxOverlayView {
    // MARK: - Top HUD (Locked 40pt Single-Row Height, Zero Wrap, Zero Glass Shudder)

    @ViewBuilder
    var topHUD: some View {
        let posInfo = cachedPositionText

        TroveGlassContainer(spacing: 12) {
            HStack(spacing: 12) {
                // Leading Identity Pill (flexible width with lower priority so trailing tools never wrap)
                HStack(spacing: 8) {
                    TroveGlassIconButton(
                        systemImage: "xmark",
                        size: 28,
                        iconSize: 12.5,
                        iconWeight: .semibold,
                        isCircular: true,
                        darkStage: true
                    ) {
                        closeLightboxAndStopReel()
                    }
                    .help(TroveL10n.t("lightbox.action.close_help", fallback: "关闭大图 (Esc)"))
                    .accessibilityLabel(TroveL10n.t("lightbox.action.close", fallback: "关闭大图"))

                    VStack(alignment: .leading, spacing: 1) {
                        Text(brief?.name ?? TroveL10n.t("common.loading", fallback: "加载中…"))
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        HStack(spacing: 4) {
                            if appState.review.lightboxIDs != nil {
                                Button {
                                    appState.review.lightboxIDs = nil
                                    cachedPositionText = stagePresentation.lightboxPositionText(for: itemIdx)
                                    rebuildFilmstripWindow()
                                } label: {
                                    Label(ReviewText.t("backToResults"), systemImage: "rectangle.stack")
                                }
                                .help(ReviewText.t("backToResults"))
                                .disabled(appState.queryHandle?.pos(for: itemIdx) == nil)
                            }
                            if !posInfo.isEmpty {
                                Text(posInfo)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            if !isCompactHUD, let ext = brief?.ext, !ext.isEmpty {
                                Text("· \(ext.uppercased())")
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            if !isCompactHUD, let badge = stageKind.badgeLabel ?? mediaKind.badgeLabel {
                                Text(badge)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(0.84), in: Capsule())
                            }
                            if !isCompactHUD, let ctx = stageContext, ctx.compoundKind != .none {
                                Text(ctx.compoundKind.badgeText(memberCount: ctx.members.count))
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.blue.opacity(0.78), in: Capsule())
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                    }
                    .frame(minWidth: 88, maxWidth: isCompactHUD ? 200 : 280, alignment: .leading)
                    .padding(.trailing, 6)
                }
                .padding(.horizontal, 8)
                .frame(height: 40)
                .troveDarkStageGlassPill(interactive: false)
                .layoutPriority(0)

                // Apple Photos Edited / Original Version Switch Pill (shown when asset has adjustments)
                if let apMeta = applePhotosMeta,
                   apMeta.hasAdjustments,
                   stageKind == .metal2DCanvas || stageKind == .videoMotionStage
                {
                    HStack(spacing: 2) {
                        ForEach(ApplePhotosVersionMode.allCases) { ver in
                            let selected = (applePhotosVersion == ver)
                            Button {
                                guard applePhotosVersion != ver else { return }
                                applePhotosVersion = ver
                                if stageKind == .videoMotionStage {
                                    videoController.reloadApplePhotosVersion(ver)
                                } else {
                                    metalStageController.setApplePhotosVersion(ver)
                                }
                            } label: {
                                Text(ver.shortLabel)
                                    .font(.caption.weight(selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? .primary : .secondary)
                                    .padding(.horizontal, 10)
                                    .frame(height: 26)
                                    .background(
                                        selected ? Color.accentColor.opacity(0.28) : Color.clear,
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(ver.description)
                            .accessibilityLabel(ver.shortLabel)
                        }
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 40)
                    .troveDarkStageGlassPill(interactive: false)
                    .layoutPriority(1)
                }

                Spacer(minLength: 8)

                // Trailing Action Toolbar Pill (fixed 40pt height, single-line locked, interactive: false prevents whole-bar wobble)
                HStack(spacing: 4) {
                    if supportsZoomAndRotate {
                        LightboxZoomControlsCluster(
                            controller: metalStageController,
                            isStaticImage: mediaKind == .staticImage,
                            fallbackPixelSize: resolvedPixelSize,
                            animatedViewportSize: viewportSize,
                            rotationDegrees: rotationDegrees,
                            backingScale: effectiveBackingScale,
                            animationsEnabled: appState.displayOptions.enableAnimations,
                            reduceMotion: reduceMotion,
                            animatedZoomScale: $zoomScale,
                            animatedBaseZoomScale: $baseZoomScale,
                            animatedIsOneToOne: $isOneToOneMode,
                            onToggleAnimatedOneToOne: { toggleOneToOneMode() }
                        )

                        Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider).padding(.horizontal, 1)

                        TroveGlassIconButton(
                            systemImage: "rotate.right",
                            size: 28,
                            iconSize: 12.5,
                            isCircular: true,
                            darkStage: true
                        ) {
                            rotateClockwiseAndPersist()
                        }
                        .help(TroveL10n.t("lightbox.action.rotate_help", fallback: "顺时针旋转 90° 并记住方向 (R)"))
                        .accessibilityLabel(TroveL10n.t("lightbox.action.rotate", fallback: "顺时针旋转 90 度"))

                        // Unified Stage Backdrop + Transparency Grid Menu
                        Menu {
                            ForEach(LightboxStageBackground.allCases) { bg in
                                Button {
                                    appState.lightboxStageBackground = bg
                                } label: {
                                    if appState.lightboxStageBackground == bg {
                                        Label(bg.label, systemImage: "checkmark")
                                    } else {
                                        Text(bg.label)
                                    }
                                }
                            }
                            Divider()
                            Button {
                                showCheckerboard.toggle()
                            } label: {
                                if showCheckerboard {
                                    Label(TroveL10n.t("lightbox.stage.checkerboard", fallback: "透明背景棋盘格"), systemImage: "checkmark")
                                } else {
                                    Label(TroveL10n.t("lightbox.stage.checkerboard", fallback: "透明背景棋盘格"), systemImage: "checkerboard.rectangle")
                                }
                            }
                        } label: {
                            LightboxCircularMenuLabel(
                                systemImage: showCheckerboard ? "checkerboard.rectangle" : "circle.lefthalf.filled",
                                isActive: showCheckerboard || appState.lightboxStageBackground != .auto
                            )
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help(TroveL10n.t("lightbox.stage.backdrop_help", fallback: "舞台背景与透明棋盘格（跟随外观 / 纯黑 / 中灰 / 浅灰）"))
                        .accessibilityLabel(TroveL10n.t("lightbox.stage.backdrop", fallback: "切换舞台背景与透明网格"))

                        if mediaKind == .staticImage {
                            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider).padding(.horizontal, 1)

                            LightboxInspectToggleButton(
                                controller: metalStageController,
                                isManuallyExpanded: $show2DInspectStrip,
                                userDismissedAuto: $userDismissedAuto2DInspect,
                                hasAutoContext: hasAuto2DInspectContext
                            )

                            TroveGlassIconButton(
                                systemImage: "crop",
                                size: 28,
                                iconSize: 12.5,
                                isCircular: true,
                                isActive: isRoISelectionMode,
                                darkStage: true
                            ) {
                                isRoISelectionMode.toggle()
                            }
                            .help(TroveL10n.t("lightbox.roi.help", fallback: "框选局部区域语义搜图 (RoI)"))
                            .accessibilityLabel(TroveL10n.t("lightbox.roi.a11y", fallback: "局部区域语义搜图"))

                            LightboxFaceToggleButton(
                                faceEngine: appState.faceEngine,
                                itemId: brief?.id,
                                showFaceOverlays: $showFaceOverlays
                            )
                        }

                        Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider).padding(.horizontal, 1)
                    } else if isPDFStage {
                        TroveGlassIconButton(
                            systemImage: pdfUseBookSpread ? "doc.plaintext" : "book.pages",
                            size: 28,
                            iconSize: 12.5,
                            isCircular: true,
                            isActive: pdfUseBookSpread,
                            darkStage: true
                        ) {
                            pdfUseBookSpread.toggle()
                        }
                        .help(
                            pdfUseBookSpread
                                ? TroveL10n.t("stage.book.switch_pdf", fallback: "返回连续 PDF 视图")
                                : TroveL10n.t("stage.book.switch_spread", fallback: "双页画册 / 摘页情绪板")
                        )
                        .accessibilityLabel(
                            pdfUseBookSpread
                                ? TroveL10n.t("stage.book.switch_pdf", fallback: "返回连续 PDF 视图")
                                : TroveL10n.t("stage.book.switch_spread", fallback: "双页画册视图")
                        )

                        Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider).padding(.horizontal, 1)
                    }

                    if is2DStaticStage {
                        let isThisPinned = pinnedReferenceIdx == itemIdx
                        let hasAnyPin = pinnedReferenceIdx != nil
                        TroveGlassIconButton(
                            systemImage: hasAnyPin ? "pin.fill" : "pin",
                            size: 28,
                            iconSize: 12.5,
                            isCircular: true,
                            isActive: hasAnyPin,
                            darkStage: true,
                            activeTint: isThisPinned ? .accentColor : .orange
                        ) {
                            togglePinReference()
                        }
                        .help(
                            hasAnyPin
                                ? TroveL10n.t("lightbox.pin_ref.unpin_help", fallback: "取消固定对比参考 (⇧R)")
                                : TroveL10n.t("lightbox.pin_ref.pin_help", fallback: "固定当前图为卷帘对比参考，按 ←/→ 切换候选 (⇧R)")
                        )
                        .accessibilityLabel(TroveL10n.t("lightbox.pin_ref.a11y", fallback: "固定对比参考"))
                    }

                    TroveGlassIconButton(
                        systemImage: "film.stack",
                        size: 28,
                        iconSize: 12.5,
                        isCircular: true,
                        isActive: showFilmstrip,
                        darkStage: true
                    ) {
                        showFilmstrip.toggle()
                    }
                    .help(TroveL10n.t("lightbox.action.filmstrip_help", fallback: "显示或隐藏底部胶片带"))
                    .accessibilityLabel(TroveL10n.t("lightbox.action.filmstrip", fallback: "显示或隐藏胶片带"))

                    TroveGlassIconButton(
                        systemImage: "viewfinder",
                        size: 28,
                        iconSize: 12.5,
                        isCircular: true,
                        darkStage: true
                    ) {
                        troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, TroveMotion.subtleState) {
                            isCleanMode.toggle()
                        }
                    }
                    .help(TroveL10n.t("lightbox.clean_mode", fallback: "纯净全屏 (Tab / H)"))
                    .accessibilityLabel(TroveL10n.t("lightbox.action.clean_a11y", fallback: "纯净全屏隐藏控制栏"))

                    TroveGlassIconButton(
                        systemImage: "sidebar.trailing",
                        size: 28,
                        iconSize: 12.5,
                        isCircular: true,
                        isActive: inspector.isPresented,
                        darkStage: true
                    ) {
                        appState.showInspector.toggle()
                    }
                    .help(stageKind == .videoMotionStage || stageKind == .audioStudioStage
                        ? TroveL10n.t("lightbox.action.inspector", fallback: "显示或隐藏检查器")
                        : TroveL10n.t("lightbox.action.inspector_help", fallback: "显示或隐藏检查器 (I)"))
                    .accessibilityLabel(TroveL10n.t("lightbox.action.inspector", fallback: "显示或隐藏检查器"))

                    Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider).padding(.horizontal, 1)

                    TroveGlassIconButton(
                        systemImage: "doc.on.doc",
                        size: 28,
                        iconSize: 12.5,
                        isCircular: true,
                        darkStage: true
                    ) {
                        _ = ClipboardService.copySelection(from: appState, itemIndices: [itemIdx])
                    }
                    .help(TroveL10n.t("lightbox.action.copy_help", fallback: "复制素材 (⌘C)"))
                    .accessibilityLabel(TroveL10n.t("lightbox.action.copy", fallback: "复制素材"))

                    if isCompactHUD {
                        Menu {
                            Button {
                                appState.libHandle?.revealItem(itemIdx: itemIdx)
                            } label: {
                                Label(TroveL10n.t("lightbox.action.reveal", fallback: "在 Finder 中显示"), systemImage: "folder")
                            }
                            Button {
                                appState.openItemsInDefaultApp([itemIdx])
                            } label: {
                                Label(TroveL10n.t("lightbox.action.open_default", fallback: "用默认应用打开"), systemImage: "arrow.up.forward.app")
                            }
                            Divider()
                            Button {
                                openSystemQuickLook()
                            } label: {
                                Label(TroveL10n.t("lightbox.action.quicklook", fallback: "系统快速查看 (⌥Space)"), systemImage: "eye")
                            }
                        } label: {
                            LightboxCircularMenuLabel(systemImage: "ellipsis", isActive: false)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help(TroveL10n.t("lightbox.action.more", fallback: "更多文件操作"))
                        .accessibilityLabel(TroveL10n.t("lightbox.action.more", fallback: "更多文件操作"))
                    } else {
                        TroveGlassIconButton(
                            systemImage: "folder",
                            size: 28,
                            iconSize: 12.5,
                            isCircular: true,
                            darkStage: true
                        ) {
                            appState.libHandle?.revealItem(itemIdx: itemIdx)
                        }
                        .help(TroveL10n.t("lightbox.action.reveal", fallback: "在 Finder 中显示"))
                        .accessibilityLabel(TroveL10n.t("lightbox.action.reveal", fallback: "在 Finder 中显示"))

                        TroveGlassIconButton(
                            systemImage: "arrow.up.forward.app",
                            size: 28,
                            iconSize: 12.5,
                            isCircular: true,
                            darkStage: true
                        ) {
                            appState.openItemsInDefaultApp([itemIdx])
                        }
                        .help(TroveL10n.t("lightbox.action.open_default", fallback: "用默认应用打开"))
                        .accessibilityLabel(TroveL10n.t("lightbox.action.open_default", fallback: "用默认应用打开"))

                        TroveGlassIconButton(
                            systemImage: "eye",
                            size: 28,
                            iconSize: 12.5,
                            isCircular: true,
                            darkStage: true
                        ) {
                            openSystemQuickLook()
                        }
                        .help(TroveL10n.t("lightbox.action.quicklook", fallback: "系统快速查看 (⌥Space)"))
                        .accessibilityLabel(TroveL10n.t("lightbox.action.quicklook", fallback: "系统快速查看 (⌥Space)"))
                    }
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 8)
                .frame(height: 40)
                .troveDarkStageGlassPill(interactive: false)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }
        }
        .transaction { $0.animation = nil }
    }

    // MARK: - Pin Reference Inline Split-Wipe Banner (I11)

    @ViewBuilder
    var pinnedReferenceBanner: some View {
        let isSameAsPinned = (pinnedReferenceIdx == itemIdx)
        HStack(spacing: 8) {
            Image(systemName: "pin.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.accentColor)
            if isSameAsPinned {
                Text(
                    TroveL10n.f(
                        "lightbox.pin_ref.banner_self",
                        fallback: "已固定为参考「%@」· 按 ← / → 切换候选进入卷帘对比",
                        pinnedReferenceName
                    )
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            } else {
                Text(
                    TroveL10n.f(
                        "lightbox.pin_ref.banner_comparing",
                        fallback: "卷帘对比 · 左候选「%1$@」 / 右参考「%2$@」",
                        brief?.name ?? "",
                        pinnedReferenceName
                    )
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)

                Button {
                    let isDiff = (metalStageController.compareMode == .difference)
                    metalStageController.compareMode = isDiff ? .splitWipe : .difference
                    metalStageController.stageView?.syncFromController()
                } label: {
                    Text(
                        metalStageController.compareMode == .difference
                            ? TroveL10n.t("compare.mode.split_wipe", fallback: "分屏卷帘")
                            : TroveL10n.t("compare.mode.difference", fallback: "差异热图")
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    pinCurrentItemAsReference()
                } label: {
                    Text(TroveL10n.t("lightbox.pin_ref.swap_btn", fallback: "设为新参考"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.16), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Button {
                clearPinnedReference()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("lightbox.pin_ref.clear_help", fallback: "退出参考对比 (Esc)"))
            .accessibilityLabel(TroveL10n.t("lightbox.pin_ref.clear_help", fallback: "退出参考对比 (Esc)"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .troveDarkStageGlassPill(interactive: true)
    }

    @MainActor
    func togglePinReference() {
        if pinnedReferenceIdx != nil {
            clearPinnedReference()
        } else {
            pinCurrentItemAsReference()
        }
    }

    @MainActor
    private func pinCurrentItemAsReference() {
        guard is2DStaticStage else { return }
        guard let refPath = safeOriginalPath ?? cachedThumbPath, !refPath.isEmpty else { return }
        pinnedReferenceIdx = itemIdx
        pinnedReferenceName = brief?.name ?? ""
        pinnedReferencePath = refPath
        pinnedReferenceItemId = brief?.id
        metalStageController.compareMode = .single
        metalStageController.loadSecondary(path: nil)
        metalStageController.stageView?.syncFromController()
        appState.showToast(
            TroveL10n.t("lightbox.pin_ref.pinned_toast", fallback: "已固定为对比参考，按 ← / → 切换候选图进行卷帘对比")
        )
    }

    @MainActor
    func clearPinnedReference() {
        pinnedReferenceIdx = nil
        pinnedReferenceName = ""
        pinnedReferencePath = nil
        pinnedReferenceItemId = nil
        if metalStageController.compareMode != .single {
            metalStageController.compareMode = .single
            metalStageController.loadSecondary(path: nil)
            metalStageController.stageView?.syncFromController()
        }
    }

    @MainActor
    func applyPinnedReferenceIfNeeded() {
        guard is2DStaticStage,
              let pinIdx = pinnedReferenceIdx,
              let refPath = pinnedReferencePath,
              !refPath.isEmpty
        else { return }
        if pinIdx == itemIdx {
            if metalStageController.compareMode != .single {
                metalStageController.compareMode = .single
                metalStageController.loadSecondary(path: nil)
                metalStageController.stageView?.syncFromController()
            }
            return
        }
        metalStageController.loadSecondary(
            path: refPath,
            itemId: pinnedReferenceItemId,
            mediaPipeline: appState.mediaPipeline
        )
        if metalStageController.compareMode == .single {
            metalStageController.splitPosition = 0.5
            metalStageController.compareMode = .splitWipe
        }
        metalStageController.stageView?.syncFromController()
    }

    // MARK: - Unified Bottom Dock (Zero Overlap Across All 15 Inspection Stages)

    var bottomDock: some View {
        VStack(spacing: 8) {
            if let iid = brief?.id, appState.supportsCloudHydration {
                LightboxCloudHydrationPill(
                    appState: appState,
                    hydration: appState.cloudHydration,
                    metalStageController: metalStageController,
                    videoController: videoController,
                    itemId: iid,
                    onDownload: { hydrateLightboxItem(iid) }
                )
            }

            if is2DStaticStage && !isRoISelectionMode {
                let normExt = AssetTaxonomy.normalizeExt(brief?.ext ?? "")
                if let iid = brief?.id,
                   !iid.isEmpty,
                   (AssetTaxonomy.designExts.contains(normExt)
                       || stageContext?.traits.contains(.multiArtboard) == true)
                {
                    DesignArtboardStripView(
                        itemId: iid,
                        primaryImagePath: safeOriginalPath,
                        selectedArtboardPath: $selectedArtboardPath
                    ) { boardPath in
                        let target = boardPath ?? safeOriginalPath ?? appState.libHandle?.thumbPath(itemIdx: itemIdx)
                        if let target, !target.isEmpty {
                            metalStageController.loadPrimary(
                                path: target,
                                itemId: iid,
                                mediaPipeline: appState.mediaPipeline,
                                resetView: true
                            )
                        }
                    }
                }

                Lightbox2DInspectStripHost(
                    controller: metalStageController,
                    itemId: brief?.id,
                    originalPath: safeOriginalPath,
                    mediaPipeline: appState.mediaPipeline,
                    isManuallyExpanded: $show2DInspectStrip,
                    userDismissedAuto: $userDismissedAuto2DInspect,
                    hasAutoContext: hasAuto2DInspectContext,
                    svgRecolorMode: $svgRecolorMode,
                    svgCustomHex: $svgCustomHex,
                    showCheckerboard: $showCheckerboard,
                    stageBackground: $appState.lightboxStageBackground,
                    onToast: { msg, sev in
                        appState.showToast(msg, severity: sev)
                    }
                )
            }

            bottomTriageBar

            if showFilmstrip {
                lightboxFilmstrip
            }
        }
        .transaction { $0.animation = nil }
    }

    @ViewBuilder
    private var bottomTriageBar: some View {
        ViewThatFits(in: .horizontal) {
            triageBarRow(compact: false, showTags: true)
            triageBarRow(compact: false, showTags: false)
            triageBarRow(compact: true, showTags: false)
            ScrollView(.horizontal, showsIndicators: false) {
                triageBarRow(compact: true, showTags: false)
            }
        }
        .frame(height: 40)
        .troveDarkStageGlassPill(interactive: false)
    }

    private var resolvedMetadataParts: (primary: String?, secondary: String?) {
        var primary: String? = nil
        var secondary: String? = nil

        if let px = imagePixelSize, px.width > 0, px.height > 0, supportsZoomAndRotate {
            primary = "\(Int(px.width.rounded())) × \(Int(px.height.rounded()))"
        } else if let w = brief?.width, let h = brief?.height, w > 0, h > 0 {
            primary = "\(Int(w)) × \(Int(h))"
        } else if let dur = brief?.duration, dur > 0.05 {
            primary = TroveFormat.duration(dur)
        } else if let kindName = stageContext?.payload?.typedKind?.displayName, !kindName.isEmpty {
            primary = kindName
        }

        if let sz = brief?.size, sz > 0 {
            if primary == nil, let dur = brief?.duration, dur > 0.05 {
                primary = TroveFormat.duration(dur)
            }
            secondary = TroveFormat.bytes(sz)
        } else if primary != nil, let dur = brief?.duration, dur > 0.05,
                  stageKind == .videoMotionStage || stageKind == .audioStudioStage
        {
            secondary = TroveFormat.duration(dur)
        }

        return (primary, secondary)
    }

    @ViewBuilder
    private func triageBarRow(compact: Bool, showTags: Bool) -> some View {
        let triage = brief.map { appState.displayTriage(for: $0.id) } ?? .none
        let inShelf = brief.map { appState.shelfItemIds.contains($0.id) } ?? false
        let meta = resolvedMetadataParts
        let hasMetadata = is2DStaticStage || (meta.primary != nil || meta.secondary != nil)

        HStack(spacing: compact ? 8 : 10) {
            if hasMetadata {
                HStack(spacing: 6) {
                    if is2DStaticStage {
                        LightboxStaticResolutionLabel(
                            controller: metalStageController,
                            fallbackWidth: brief?.width,
                            fallbackHeight: brief?.height
                        )
                    } else if let primary = meta.primary {
                        Text(primary)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if let secondary = meta.secondary {
                        Text(secondary)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if is2DStaticStage {
                        LightboxHDRMicroBadge(controller: metalStageController)
                    }
                }

                Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
            }

            // Pick / Reject / Shelf / Tag / Folder / Smart Recs / Auto-Advance Triage Cluster
            HStack(spacing: 4) {
                TroveGlassIconButton(
                    systemImage: triage == .pick ? "checkmark.circle.fill" : "checkmark.circle",
                    size: 28,
                    iconSize: 13.5,
                    isCircular: true,
                    isActive: triage == .pick,
                    darkStage: true,
                    activeTint: .green
                ) {
                    if let iid = brief?.id {
                        if appState.setTriage(.pick, forItemIds: [iid]) && autoAdvance == .flag && stagePresentation.canStepLightbox(1, from: itemIdx) {
                            stagePresentation.stepLightbox(1, from: itemIdx)
                        }
                    }
                }
                .help(
                    triage == .pick
                        ? TroveL10n.t("lightbox.triage.unpick_help", fallback: "取消精选 (P)")
                        : TroveL10n.t("lightbox.triage.pick_help", fallback: "标记为精选 (P)")
                )
                .accessibilityLabel(
                    triage == .pick
                        ? TroveL10n.t("lightbox.triage.unpick_a11y", fallback: "取消精选")
                        : TroveL10n.t("lightbox.triage.pick_a11y", fallback: "标记为精选")
                )

                TroveGlassIconButton(
                    systemImage: triage == .reject ? "xmark.circle.fill" : "xmark.circle",
                    size: 28,
                    iconSize: 13.5,
                    isCircular: true,
                    isActive: triage == .reject,
                    darkStage: true,
                    activeTint: .red
                ) {
                    if let iid = brief?.id {
                        if appState.setTriage(.reject, forItemIds: [iid]) && autoAdvance == .flag && stagePresentation.canStepLightbox(1, from: itemIdx) {
                            stagePresentation.stepLightbox(1, from: itemIdx)
                        }
                    }
                }
                .help(
                    triage == .reject
                        ? TroveL10n.t("lightbox.triage.unreject_help", fallback: "取消淘汰 (X)")
                        : TroveL10n.t("lightbox.triage.reject_help", fallback: "标记为淘汰 (X)")
                )
                .accessibilityLabel(
                    triage == .reject
                        ? TroveL10n.t("lightbox.triage.unreject_a11y", fallback: "取消淘汰")
                        : TroveL10n.t("lightbox.triage.reject_a11y", fallback: "标记为淘汰")
                )

                TroveGlassIconButton(
                    systemImage: inShelf ? "tray.full.fill" : "tray.and.arrow.down",
                    size: 28,
                    iconSize: 13,
                    isCircular: true,
                    isActive: inShelf,
                    darkStage: true
                ) {
                    appState.toggleShelf(itemIdx: itemIdx)
                }
                .help(
                    inShelf
                        ? TroveL10n.t("lightbox.shelf.remove_help", fallback: "移出暂存架 (B)")
                        : TroveL10n.t("lightbox.shelf.add_help", fallback: "加入暂存架 (B)")
                )
                .accessibilityLabel(
                    inShelf
                        ? TroveL10n.t("lightbox.shelf.remove_a11y", fallback: "移出暂存架")
                        : TroveL10n.t("lightbox.shelf.add_a11y", fallback: "加入暂存架")
                )

                TroveGlassIconButton(
                    systemImage: "tag",
                    size: 28,
                    iconSize: 13,
                    isCircular: true,
                    isActive: showQuickTagPopover,
                    isDisabled: !appState.isWritable,
                    darkStage: true
                ) {
                    showQuickTagPopover.toggle()
                }
                .help(appState.isWritable ? TroveL10n.t("lightbox.tag.quick_help", fallback: "快速打标签 (T)") : appState.readOnlyReasonMessage)
                .accessibilityLabel(TroveL10n.t("lightbox.tag.quick_a11y", fallback: "快速打标签"))
                .popover(isPresented: $showQuickTagPopover, arrowEdge: .top) {
                    quickTagPopoverBody
                }

                if !appState.writableFolders.isEmpty {
                    FolderPickerMenu(
                        folders: appState.writableFolders,
                        arrowEdge: .top,
                        isDisabled: !appState.isWritable
                    ) { f in
                        if let iid = brief?.id {
                            appState.addItems(ids: [iid], toFolder: f.id)
                        }
                    } label: {
                        LightboxCircularMenuLabel(
                            systemImage: "folder.badge.plus",
                            isActive: false,
                            isDisabled: !appState.isWritable
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help(
                        appState.isWritable
                            ? (appState.isInPlaceLibrary
                                ? TroveL10n.t("lightbox.folder.file_virtual_help", fallback: "归档到虚拟合集")
                                : TroveL10n.t("lightbox.folder.file_help", fallback: "归档到文件夹"))
                            : appState.readOnlyReasonMessage
                    )
                    .accessibilityLabel(TroveL10n.t("lightbox.folder.file_a11y", fallback: "归档当前素材"))
                }

                if !knnRecs.isEmpty {
                    Button {
                        showKnnRecsPopover.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "sparkles")
                                .font(.caption2.weight(.semibold))
                            if !compact {
                                Text(TroveL10n.t("lightbox.knn.button", fallback: "推荐"))
                                    .font(.caption2.weight(.medium))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            Text("\(knnRecs.count)")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(showKnnRecsPopover ? Color.white : Color.accentColor)
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(
                            showKnnRecsPopover ? Color.accentColor : Color.accentColor.opacity(0.14),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .fixedSize(horizontal: true, vertical: false)
                    .help(TroveL10n.t("lightbox.knn.help", fallback: "查看智能推荐分类与标签"))
                    .accessibilityLabel(TroveL10n.f("lightbox.knn.a11y", fallback: "智能推荐分类（%d 项）", knnRecs.count))
                    .popover(isPresented: $showKnnRecsPopover, arrowEdge: .top) {
                        knnRecommendationsPopoverBody
                    }
                }

                CullAdvanceMenu(search: appState.searchDSL, compact: compact)
            }

            if !compact {
                let progress = appState.reviewLightboxCounts()
                let pickCount = progress.picks
                let rejectCount = progress.rejects
                Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

                Button {
                    if let nextIdx = stagePresentation.nextUnreviewedLightboxItemIndex(from: itemIdx) {
                        stopHighlightReelIfActive()
                        stagePresentation.navigateLightbox(to: nextIdx)
                    } else {
                        appState.showToast(TroveL10n.t("lightbox.cull.all_reviewed_toast", fallback: "当前队列素材已全部审片完成"))
                    }
                } label: {
                    HStack(spacing: 6) {
                        HStack(spacing: 2) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.green)
                            Text("\(pickCount)")
                        }
                        HStack(spacing: 2) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.red)
                            Text("\(rejectCount)")
                        }
                        Label("\(progress.remaining)", systemImage: "circle.dashed")
                    }
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("lightbox.cull.progress_help", fallback: "审片进度（精选 / 淘汰）· 点按跳转至下一张未审素材"))
                .accessibilityLabel(TroveL10n.f("review.progress", fallback: "精选 %lld，淘汰 %lld，未标记 %lld，跳到下一项未标记素材", pickCount, rejectCount, progress.remaining))
            }

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            let currentStar = brief?.star ?? 0
            HStack(spacing: 2) {
                ForEach(1...5, id: \.self) { n in
                    Button {
                        let nextStar = currentStar == n ? 0 : n
                        let accepted: Bool
                        if let iid = brief?.id {
                            accepted = appState.updateItems(ids: [iid], spec: ["star": nextStar])
                        } else {
                            accepted = appState.updateSelectedItems(spec: ["star": nextStar])
                        }
                        if accepted && autoAdvance == .rating && currentStar != n && stagePresentation.canStepLightbox(1, from: itemIdx) {
                            stagePresentation.stepLightbox(1, from: itemIdx)
                        }
                    } label: {
                        Image(systemName: n <= currentStar ? "star.fill" : "star")
                            .font(.caption)
                            .foregroundStyle(n <= currentStar ? Color.yellow : Color.secondary.opacity(0.55))
                            .frame(width: 24, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .disabled(!appState.isWritable)
                    .help(appState.isWritable ? TroveL10n.f("lightbox.star.help", fallback: "%lld 星评分 (%lld)", n, n) : appState.readOnlyReasonMessage)
                    .accessibilityLabel(TroveL10n.f("lightbox.star.a11y", fallback: "%lld 星评分", n))
                }
            }
            .opacity(appState.isWritable ? 1.0 : 0.4)

            if showTags, let tags = brief?.tags, !tags.isEmpty {
                Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
                Button {
                    if appState.isWritable {
                        showQuickTagPopover = true
                    }
                } label: {
                    Text(tags.prefix(5).map { "#\($0)" }.joined(separator: " "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 148, alignment: .leading)
                }
                .buttonStyle(.plain)
                .disabled(!appState.isWritable)
                .help(tags.map { "#\($0)" }.joined(separator: " "))
            }
        }
        .padding(.horizontal, 12)
    }

    private var quickTagSuggestions: [String] {
        let existingSet = Set((brief?.tags ?? []).map { $0.lowercased() })
        let token = quickTagDraft
            .split(whereSeparator: { $0 == "," || $0 == "，" })
            .last
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let rawToken = (quickTagDraft.hasSuffix(",") || quickTagDraft.hasSuffix("，")) ? "" : token
        return appState.tagAutocompleteSuggestions(for: rawToken, excluding: existingSet, limit: 7).map(\.name)
    }

    private func acceptQuickTagSuggestion(_ picked: String) {
        var parts = quickTagDraft
            .split(whereSeparator: { $0 == "," || $0 == "，" })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !parts.isEmpty && !quickTagDraft.hasSuffix(",") && !quickTagDraft.hasSuffix("，") {
            parts.removeLast()
        }
        parts.append(picked)
        quickTagDraft = parts.joined(separator: ", ") + ", "
        quickTagSelectionIndex = 0
    }

    private var quickTagPopoverBody: some View {
        let currentTags = brief?.tags ?? []
        let suggestions = quickTagSuggestions
        let safeIdx = suggestions.isEmpty ? 0 : max(0, min(quickTagSelectionIndex, suggestions.count - 1))

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(TroveL10n.t("lightbox.tag.manage_title", fallback: "快速管理标签"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !currentTags.isEmpty {
                    Text("\(currentTags.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            if !currentTags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(currentTags, id: \.self) { tag in
                            HStack(spacing: 4) {
                                Text("#\(tag)")
                                    .font(.caption2.weight(.medium))
                                    .lineLimit(1)
                                Button {
                                    if let iid = brief?.id, appState.isWritable {
                                        appState.removeTags([tag], fromItemIds: [iid])
                                        refreshStageContextFromLibrary()
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help(TroveL10n.f("lightbox.tag.remove_help", fallback: "移除标签 #%@", tag))
                                .accessibilityLabel(TroveL10n.f("lightbox.tag.remove_help", fallback: "移除标签 #%@", tag))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                        }
                    }
                }
                .frame(maxHeight: 26)
            }

            TroveGlassTextField(
                placeholder: TroveL10n.t("lightbox.tag.placeholder", fallback: "输入标签（逗号分隔）"),
                text: $quickTagDraft,
                leadingIcon: "number",
                font: .callout,
                showsClearButton: true,
                autoFocusOnAppear: true,
                paddingH: 8,
                paddingV: 5,
                onSubmit: { commitQuickTag() }
            )
            .troveOnChange(of: quickTagDraft) { _, _ in
                quickTagSelectionIndex = 0
            }

            if !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(suggestions.enumerated()), id: \.element) { idx, tag in
                        let isSelected = idx == safeIdx
                        Button {
                            acceptQuickTagSuggestion(tag)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "number")
                                    .font(.caption2)
                                    .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                                Text(tag)
                                    .font(.caption)
                                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                                    .lineLimit(1)
                                Spacer()
                                if isSelected {
                                    Text("Tab")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(Color.white.opacity(0.75))
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.86) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack(spacing: 8) {
                Text(TroveL10n.t("lightbox.tag.kb_hint", fallback: "↑↓ 选择 · Tab 补全 · ↩ 应用"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                    showQuickTagPopover = false
                }
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)

                TroveGlassPillButton(
                    title: TroveL10n.t("common.apply", fallback: "应用"),
                    style: .accent,
                    isDisabled: quickTagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    compact: true
                ) {
                    commitQuickTag()
                }
            }
        }
        .padding(12)
        .frame(width: 300)
        .troveGlassPanel(edge: .floating)
        .troveOnKeyPress(.downArrow) {
            guard !suggestions.isEmpty else { return .ignored }
            quickTagSelectionIndex = (safeIdx + 1) % suggestions.count
            return .handled
        }
        .troveOnKeyPress(.upArrow) {
            guard !suggestions.isEmpty else { return .ignored }
            quickTagSelectionIndex = (safeIdx - 1 + suggestions.count) % suggestions.count
            return .handled
        }
        .troveOnKeyPress(.tab) {
            guard !suggestions.isEmpty else { return .ignored }
            acceptQuickTagSuggestion(suggestions[safeIdx])
            return .handled
        }
    }

    private var knnRecommendationsPopoverBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Label(TroveL10n.t("lightbox.knn.popover_title", fallback: "智能推荐分类"), systemImage: "sparkles")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                if knnRecs.count > 1 && appState.isWritable {
                    Button(TroveL10n.t("lightbox.knn.apply_all", fallback: "全部应用")) {
                        applyAllKnnRecommendations()
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                }
            }

            FlowLayout(spacing: 6, lineSpacing: 6) {
                ForEach(knnRecs.prefix(8)) { rec in
                    Button {
                        applyKnnRecommendation(rec)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: rec.kind == "folder" ? "folder.badge.plus" : "plus.circle")
                                .font(.caption2)
                            Text(rec.label)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(appState.isWritable ? Color.primary : Color.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .disabled(!appState.isWritable)
                    .help(appState.isWritable ? TroveL10n.t("lightbox.knn.apply_help", fallback: "点按应用推荐分类") : appState.readOnlyReasonMessage)
                }
            }

            if !appState.isWritable {
                Text(appState.readOnlyReasonMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button(TroveL10n.t("common.close", fallback: "关闭"), role: .cancel) {
                    showKnnRecsPopover = false
                }
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(12)
        .frame(minWidth: 240, idealWidth: 280, maxWidth: 340)
        .troveGlassPanel(edge: .floating)
    }

    @MainActor
    private func applyKnnRecommendation(_ rec: KNNRecommendation) {
        guard let iid = brief?.id else { return }
        if rec.kind == "folder" {
            appState.addItems(ids: [iid], toFolder: rec.value)
        } else {
            appState.appendTags([rec.value], toItemIds: [iid])
        }
        knnRecs.removeAll { $0.id == rec.id }
        if knnRecs.isEmpty {
            showKnnRecsPopover = false
        }
    }

    @MainActor
    private func applyAllKnnRecommendations() {
        guard let iid = brief?.id, !knnRecs.isEmpty else { return }
        let items = Array(knnRecs.prefix(8))
        var tagsToAdd: [String] = []
        for rec in items {
            if rec.kind == "folder" {
                appState.addItems(ids: [iid], toFolder: rec.value)
            } else {
                tagsToAdd.append(rec.value)
            }
        }
        if !tagsToAdd.isEmpty {
            appState.appendTags(tagsToAdd, toItemIds: [iid])
        }
        let appliedIds = Set(items.map(\.id))
        knnRecs.removeAll { appliedIds.contains($0.id) }
        if knnRecs.isEmpty {
            showKnnRecsPopover = false
        }
    }
}
