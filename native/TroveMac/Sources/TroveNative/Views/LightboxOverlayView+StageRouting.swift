import AppKit
import SwiftUI

extension LightboxOverlayView {
    // MARK: - Extensible 13-Way Inspection Stage Router (Domain × Traits + 7-Way Parity, Typed @ViewBuilder)

    @ViewBuilder
    var mediaStage: some View {
        let show2DStatic = (stageContext == nil && shouldPreMountMetalStageOnFrameZero)
            || (stageContext != nil && stageKind == .metal2DCanvas)
        ZStack {
            // Keep MetalMediaStageView persistently mounted while Lightbox is open so switching
            // Video -> Static Image never tears down & cold-mounts a fresh CAMetalLayer (eliminating
            // the 1-2 frame white EDR/compositor flash and zero-frame layout jump).
            if stageContext != nil || shouldPreMountMetalStageOnFrameZero {
                staticImageStage
                    .opacity(show2DStatic ? 1 : 0)
                    .allowsHitTesting(show2DStatic)
                    .accessibilityHidden(!show2DStatic)
            }
            if let ctx = stageContext, stageKind != .metal2DCanvas {
                let copyAction: (String) -> Void = { text in
                    TrovePasteboard.copy(text, appState: appState)
                }
                let toastAction: (String, ToastSeverity) -> Void = { msg, severity in
                    appState.showToast(msg, severity: severity)
                }
                routedInspectionStage(
                    ctx: ctx,
                    localOrigPath: safeOriginalPath,
                    isDatalessOrig: isOriginalDataless,
                    copyAction: copyAction,
                    toastAction: toastAction
                )
            }
        }
        .transaction { $0.animation = nil }
    }

    @ViewBuilder
    private func routedInspectionStage(
        ctx: AssetStageContext,
        localOrigPath: String?,
        isDatalessOrig: Bool,
        copyAction: @escaping (String) -> Void,
        toastAction: @escaping (String, ToastSeverity) -> Void
    ) -> some View {
        switch stageKind {
        case .typographicPromptStage, .codeSnippetStage, .designAtomStage, .archiveBrowserStage:
            creativeAndArchiveStage(
                ctx: ctx,
                localOrigPath: localOrigPath,
                isDatalessOrig: isDatalessOrig,
                copyAction: copyAction,
                toastAction: toastAction
            )
        case .lutGradeStage, .shaderSandboxStage, .spatial3DStage, .sandboxedWebStage, .fontFamilyStage:
            visualAndSpatialStage(
                ctx: ctx,
                localOrigPath: localOrigPath,
                isDatalessOrig: isDatalessOrig,
                toastAction: toastAction
            )
        case .audioStudioStage, .videoMotionStage, .pdfBookStage, .animatedRaster, .metal2DCanvas:
            mediaAndDocumentStage(
                ctx: ctx,
                localOrigPath: localOrigPath,
                isDatalessOrig: isDatalessOrig,
                toastAction: toastAction
            )
        }
    }

    @ViewBuilder
    private func creativeAndArchiveStage(
        ctx: AssetStageContext,
        localOrigPath: String?,
        isDatalessOrig: Bool,
        copyAction: @escaping (String) -> Void,
        toastAction: @escaping (String, ToastSeverity) -> Void
    ) -> some View {
        switch stageKind {
        case .typographicPromptStage:
            TypographicPromptStageView(
                appState: appState,
                context: ctx,
                onCopyText: copyAction
            )

        case .codeSnippetStage:
            if ctx.payload == nil && localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else {
                CodeSandboxStageView(
                    context: ctx,
                    primaryURL: localOrigPath.map(URL.init(fileURLWithPath:)),
                    onCopyText: copyAction,
                    appState: appState,
                    onSaveVirtualBody: appState.isWritable ? { updatedBody in
                        appState.updateVirtualAsset(id: ctx.itemId, bodyText: updatedBody)
                    } : nil,
                    onToast: toastAction
                )
            }

        case .designAtomStage:
            if ctx.payload == nil && localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else {
                let isVirtualAtom = (ctx.representation == .virtual || ctx.payload != nil)
                DesignAtomStageView(
                    context: ctx,
                    primaryURL: localOrigPath.map(URL.init(fileURLWithPath:)),
                    assetLinks: cachedAssetLinks,
                    isWritable: appState.isWritable,
                    readOnlyReason: appState.readOnlyReasonMessage,
                    onOpenLinkedAsset: { targetId in
                        if let idx = appState.itemIndex(forItemId: targetId) {
                            stagePresentation.navigateLightbox(to: idx)
                        }
                    },
                    onSaveVirtualPayload: isVirtualAtom ? { bodyText, bodyJson in
                        appState.updateVirtualAsset(id: ctx.itemId, bodyText: bodyText, bodyJson: bodyJson)
                    } : nil,
                    onToast: toastAction,
                    onCopyText: copyAction
                )
            }

        case .archiveBrowserStage:
            let normExt = AssetTaxonomy.normalizeExt(ctx.ext)
            if ctx.payload?.typedKind == .webBookmark || ctx.payload?.typedKind == .cloudRef {
                VirtualPayloadStageView(
                    context: ctx,
                    onCopyText: copyAction,
                    onUpdatePayload: appState.isWritable ? { updatedBody in
                        appState.updateVirtualAsset(id: ctx.itemId, bodyText: updatedBody)
                    } : nil
                )
            } else if ctx.traits.contains(.webBookmark) || normExt == "url" || normExt == "webloc" {
                if localOrigPath == nil && isDatalessOrig {
                    datalessMediaFallback
                } else if let path = localOrigPath {
                    LightboxWebBookmarkCardView(
                        title: ctx.name,
                        filePath: path,
                        onCopyText: copyAction
                    )
                } else {
                    missingMediaFallback
                }
            } else if ctx.payload == nil && localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else {
                ArchiveBrowserStageView(
                    appState: appState,
                    context: ctx,
                    primaryURL: localOrigPath.map(URL.init(fileURLWithPath:)),
                    onToast: toastAction
                )
            }

        default:
            staticImageStage
        }
    }

    @ViewBuilder
    private func visualAndSpatialStage(
        ctx: AssetStageContext,
        localOrigPath: String?,
        isDatalessOrig: Bool,
        toastAction: @escaping (String, ToastSeverity) -> Void
    ) -> some View {
        switch stageKind {
        case .lutGradeStage:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                LUTGradeStageView(
                    lutURL: URL(fileURLWithPath: path),
                    title: ctx.name,
                    lutLensState: appState.lutLensState,
                    sharedRenderer: appState.lutLensState.existingRenderer,
                    onToast: toastAction
                )
            } else {
                missingMediaFallback
            }

        case .shaderSandboxStage:
            if ctx.payload == nil && localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else {
                let isVirtualShader = (ctx.representation == .virtual || ctx.payload != nil)
                MetalShaderSandboxView(
                    shaderURL: localOrigPath.map(URL.init(fileURLWithPath:)),
                    initialSource: ctx.payload?.bodyText,
                    title: ctx.name,
                    isWritable: appState.isWritable,
                    readOnlyReason: appState.readOnlyReasonMessage,
                    onSaveVirtualSource: isVirtualShader ? { updatedCode in
                        appState.updateVirtualAsset(id: ctx.itemId, bodyText: updatedCode)
                    } : nil,
                    onToast: toastAction
                )
            }

        case .spatial3DStage:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                Spatial3DMaterialStageView(
                    context: ctx,
                    primaryURL: URL(fileURLWithPath: path),
                    libHandle: appState.libHandle,
                    vaultFilter: StageVaultFilter.from(appState),
                    onOpenQuickLook: { openSystemQuickLook() },
                    onOpenDefaultApp: { appState.openItemsInDefaultApp([itemIdx]) },
                    onToast: toastAction
                )
            } else {
                missingMediaFallback
            }

        case .sandboxedWebStage:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                let webKind = InspectionStageRegistry.sandboxedWebKind(for: ctx) ?? .lottieJSON
                let subParts: [String] = {
                    var parts: [String] = []
                    if !ctx.ext.isEmpty { parts.append(ctx.ext.uppercased()) }
                    if let w = brief?.width, let h = brief?.height, w > 0, h > 0 {
                        parts.append("\(Int(w))×\(Int(h))")
                    }
                    if let dur = brief?.duration, dur > 0.05 {
                        parts.append(TroveFormat.duration(dur))
                    }
                    return parts
                }()
                SandboxedWebStageView(
                    assetPath: path,
                    kind: webKind,
                    title: ctx.name.isEmpty ? URL(fileURLWithPath: path).lastPathComponent : ctx.name,
                    subtitle: subParts.isEmpty ? nil : subParts.joined(separator: " · ")
                )
            } else {
                missingMediaFallback
            }

        case .fontFamilyStage:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                FontFamilyStageView(
                    context: ctx,
                    primaryURL: URL(fileURLWithPath: path),
                    onOpenQuickLook: { openSystemQuickLook() },
                    onOpenDefaultApp: { appState.openItemsInDefaultApp([itemIdx]) },
                    onToast: toastAction,
                    fontLensState: appState.fontLensState,
                    libHandle: appState.libHandle,
                    vaultFilter: StageVaultFilter.from(appState)
                )
            } else {
                missingMediaFallback
            }

        default:
            staticImageStage
        }
    }

    @ViewBuilder
    private func mediaAndDocumentStage(
        ctx: AssetStageContext,
        localOrigPath: String?,
        isDatalessOrig: Bool,
        toastAction: @escaping (String, ToastSeverity) -> Void
    ) -> some View {
        switch stageKind {
        case .audioStudioStage:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                AudioStudioStageView(
                    context: ctx,
                    primaryURL: URL(fileURLWithPath: path),
                    fileSize: brief?.size ?? 0,
                    isWritable: appState.isWritable,
                    aiPrivacy: cachedItemAIPrivacy,
                    folderAllowed: cachedFolderAIAllowed,
                    onToast: toastAction,
                    onTranscriptUpdated: { segments, soundTags in
                        guard !ctx.itemId.isEmpty else { return }
                        let textBody = segments
                            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                            .joined(separator: " ")
                        let tagBody = soundTags
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                            .joined(separator: " ")
                        let combined = [textBody, tagBody].filter { !$0.isEmpty }.joined(separator: "\n")
                        guard !combined.isEmpty else { return }
                        let entry = [ctx.itemId: combined]
                        appState.extendedMeta.mergeOCRResults(entry)
                        _ = appState.libHandle?.setOCRMap(entry)
                        appState.showToast(
                            TroveL10n.t("audio.ai.indexed_toast", fallback: "语音转写与声音标签已写入全文检索"),
                            severity: .success
                        )
                    },
                    libHandle: appState.libHandle,
                    vaultFilter: StageVaultFilter.from(appState),
                    durationHint: brief?.duration ?? 0,
                    onOpenABCompare: { idxA, idxB in
                        AmbientAudioEngine.shared.pause()
                        stagePresentation.closeLightbox()
                        appState.startReview(.compare, indices: [idxA, idxB], source: .group, slots: 2)
                    }
                )
            } else {
                missingMediaFallback
            }

        case .videoMotionStage:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                MotionVideoStageView(
                    context: ctx,
                    primaryURL: URL(fileURLWithPath: path),
                    videoController: videoController,
                    canImportFrame: appState.isWritable,
                    readOnlyReason: appState.readOnlyReasonMessage,
                    onCaptureFrame: { captureCurrentVideoFrame() },
                    onOpenQuickLook: { openSystemQuickLook() },
                    onOpenDefaultApp: { appState.openItemsInDefaultApp([itemIdx]) },
                    onToast: toastAction,
                    appState: appState,
                    aiPrivacy: cachedItemAIPrivacy,
                    folderAllowed: cachedFolderAIAllowed,
                    onSaveFrameImage: { cg, sec in
                        saveCapturedVideoFrameToLibrary(cg, timestampSeconds: sec)
                    }
                )
            } else {
                missingMediaFallback
            }

        case .pdfBookStage:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                let isPDF = AssetTaxonomy.normalizeExt(ctx.ext) == "pdf"
                if !isPDF || pdfUseBookSpread {
                    BookSpreadStageView(
                        appState: appState,
                        context: ctx,
                        primaryURL: URL(fileURLWithPath: path),
                        initialPage: pendingJumpBookPage,
                        onConsumeArrowKeys: true,
                        onToast: toastAction
                    )
                } else {
                    LightboxPDFViewer(url: URL(fileURLWithPath: path))
                        .onReceive(NotificationCenter.default.publisher(for: .troveJumpToBookPage)) { note in
                            if let targetId = note.userInfo?["itemId"] as? String, targetId == ctx.itemId {
                                if let pageNum = note.userInfo?["page"] as? Int {
                                    pendingJumpBookPage = max(0, pageNum - 1)
                                }
                                pdfUseBookSpread = true
                            }
                        }
                }
            } else {
                missingMediaFallback
            }

        case .animatedRaster:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                LightboxAnimatedImageView(
                    path: path,
                    controller: animatedController,
                    zoomScale: $zoomScale,
                    baseZoomScale: $baseZoomScale,
                    panOffset: $panOffset,
                    dragStartOffset: $dragStartOffset,
                    isOneToOneMode: $isOneToOneMode,
                    rotationDegrees: rotationDegrees,
                    showCheckerboard: showCheckerboard,
                    backingScaleFactor: effectiveBackingScale,
                    contextMenuBuilder: { [weak contextMenuBridge] event, view in
                        contextMenuBridge?.buildMenu?(event, view)
                    },
                    onViewportMetricsChanged: { vp, px in
                        viewportSize = vp
                        if px.width > 0 && px.height > 0 {
                            imagePixelSize = px
                        }
                    }
                )
            } else {
                missingMediaFallback
            }

        case .metal2DCanvas:
            staticImageStage

        default:
            staticImageStage
        }
    }

    @ViewBuilder
    private var staticImageStage: some View {
        let hasStageMedia = !hasLoadedCurrentItem || (originalPath != nil) || (cachedThumbPath != nil)
        if hasStageMedia {
            ZStack {
                MetalMediaStageView(
                    controller: metalStageController,
                    loupeThumbnail: inspectorLoupeThumbnail
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if showFaceOverlays, let iid = brief?.id {
                    LightboxMetalFaceOverlayAnchor(
                        appState: appState,
                        stageController: metalStageController,
                        itemId: iid,
                        fallbackPixelSize: resolvedPixelSize,
                        backingScale: effectiveBackingScale,
                        rotationDegrees: rotationDegrees,
                        highlightedPersonId: appState.lightboxHighlightPersonId,
                        editingFaceOverlay: $editingFaceOverlay,
                        faceNameDraft: $faceNameDraft
                    )
                }

                if isRoISelectionMode {
                    GeometryReader { geo in
                        roiSelectionOverlay(viewportSize: geo.size)
                    }
                }
            }
            .clipped()
        } else {
            missingMediaFallback
        }
    }

    @ViewBuilder
    private func roiSelectionOverlay(viewportSize vp: CGSize) -> some View {
        let activeRect: CGRect? = {
            guard let s = roiDragStart, let e = roiDragCurrent else { return nil }
            return CGRect(
                x: min(s.x, e.x),
                y: min(s.y, e.y),
                width: abs(e.x - s.x),
                height: abs(e.y - s.y)
            )
        }()

        ZStack(alignment: .top) {
            TroveGlassTokens.darkStageTint
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 6, coordinateSpace: .local)
                        .onChanged { val in
                            if roiDragStart == nil { roiDragStart = val.startLocation }
                            roiDragCurrent = val.location
                        }
                        .onEnded { val in
                            let s = roiDragStart ?? val.startLocation
                            let e = val.location
                            roiDragStart = nil
                            roiDragCurrent = nil
                            let dragRect = CGRect(
                                x: min(s.x, e.x),
                                y: min(s.y, e.y),
                                width: abs(e.x - s.x),
                                height: abs(e.y - s.y)
                            )
                            commitRoISearch(dragRect: dragRect, inViewport: vp)
                        }
                )

            if let rect = activeRect, rect.width >= 4, rect.height >= 4 {
                Rectangle()
                    .fill(Color.accentColor.opacity(0.16))
                    .overlay(
                        Rectangle()
                            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    )
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .allowsHitTesting(false)
            }

            HStack(spacing: 8) {
                Image(systemName: "viewfinder")
                    .font(.caption.weight(.semibold))
                Text(TroveL10n.t("lightbox.roi.hint", fallback: "拖动画框选择局部区域进行语义搜图（Esc 取消）"))
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                TroveGlassPillButton(title: TroveL10n.t("common.cancel", fallback: "取消"), style: .darkStage, compact: true) {
                    isRoISelectionMode = false
                    roiDragStart = nil
                    roiDragCurrent = nil
                }
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .troveDarkStageGlassPill(interactive: false)
            .padding(.top, 12)
        }
    }

    @MainActor
    private func commitRoISearch(dragRect: CGRect, inViewport vp: CGSize) {
        guard dragRect.width >= 14, dragRect.height >= 14, vp.width > 10, vp.height > 10 else {
            appState.showToast(TroveL10n.t("lightbox.roi.too_small", fallback: "框选区域过小，请拖动更大区域"))
            return
        }
        let px = metalStageController.imagePixelSize.width > 0 ? metalStageController.imagePixelSize : resolvedPixelSize
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: px,
            viewportSize: vp,
            backingScaleFactor: effectiveBackingScale,
            rotationDegrees: rotationDegrees
        )
        let visW = max(1.0, metrics.fittedPointSize.width * metalStageController.zoomScale)
        let visH = max(1.0, metrics.fittedPointSize.height * metalStageController.zoomScale)
        let imgOriginX = vp.width * 0.5 + metalStageController.panOffset.width - visW * 0.5
        let imgOriginY = vp.height * 0.5 + metalStageController.panOffset.height - visH * 0.5
        let imgRect = CGRect(x: imgOriginX, y: imgOriginY, width: visW, height: visH)
        let inter = dragRect.intersection(imgRect)
        guard !inter.isNull, inter.width >= 8, inter.height >= 8 else {
            appState.showToast(TroveL10n.t("lightbox.roi.outside_image", fallback: "请在图像区域内框选搜索目标"))
            return
        }
        let normRect = CGRect(
            x: max(0.0, min(1.0, (inter.minX - imgRect.minX) / imgRect.width)),
            y: max(0.0, min(1.0, (inter.minY - imgRect.minY) / imgRect.height)),
            width: max(0.02, min(1.0, inter.width / imgRect.width)),
            height: max(0.02, min(1.0, inter.height / imgRect.height))
        )
        isRoISelectionMode = false
        let targetIdx = itemIdx
        stagePresentation.closeLightbox()
        if stagePresentation.isDetached,
           let mainWin = WorkspaceWindowManager.shared.window(for: appState.windowSessionId)
        {
            mainWin.makeKeyAndOrderFront(nil)
        }
        appState.searchByImageRegion(itemIdx: targetIdx, normalizedRect: normRect)
    }

    private var missingMediaFallback: some View {
        VStack(spacing: 12) {
            Image(systemName: mediaKind != .staticImage ? mediaKind.sfSymbol : TroveFormat.sfSymbol(forExt: brief?.ext ?? ""))
                .font(.system(size: 52))
                .foregroundStyle(.secondary)
            Text(brief?.name ?? TroveL10n.t("lightbox.fallback.unavailable", fallback: "无法预览"))
                .foregroundStyle(.primary)
        }
    }

    private var datalessMediaFallback: some View {
        let iid = brief?.id ?? stageContext?.itemId ?? ""
        return VStack(spacing: 14) {
            Image(systemName: "icloud.and.arrow.down")
                .font(.system(size: 46))
                .foregroundStyle(Color.accentColor)
            Text(brief?.name ?? stageContext?.name ?? TroveL10n.t("lightbox.icloud.asset_title", fallback: "iCloud 云端素材"))
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            Text(TroveL10n.t("lightbox.icloud.dataless_desc", fallback: "该原文件位于 iCloud 云端（尚未下载到本地）。为避免静默下载风暴，请先下载原文件后再预览。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            if !iid.isEmpty {
                TroveGlassPillButton(
                    title: TroveL10n.t("icloud.action.download_original", fallback: "下载原文件"),
                    systemImage: "icloud.and.arrow.down",
                    style: .accent
                ) {
                    hydrateLightboxItem(iid)
                }
            }
            if appState.highlightReel.isActive {
                datalessHighlightReelBar
            }
        }
        .padding(28)
        .troveDarkStageGlassCard(cornerRadius: 20, interactive: true)
    }

    private var datalessHighlightReelBar: some View {
        let reel = appState.highlightReel
        return HStack(spacing: 8) {
            Text(
                TroveL10n.f(
                    "video.reel.pill_progress",
                    fallback: "高光连播 %d/%d",
                    reel.currentIndex + 1,
                    max(1, reel.count)
                )
            )
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(.secondary)

            TroveGlassPillButton(
                title: TroveL10n.t("video.reel.next", fallback: "下一个高光片段"),
                systemImage: "forward.end.fill",
                style: .darkStage,
                compact: true
            ) {
                if let next = appState.highlightReel.advanceNext(), next.itemIdx >= 0 {
                    let targetIdx = UInt32(next.itemIdx)
                    if !stagePresentation.isCurrentLightboxItem(targetIdx) {
                        stagePresentation.navigateLightbox(to: targetIdx)
                    }
                } else {
                    appState.stopHighlightReel()
                }
            }

            TroveGlassIconButton(
                systemImage: "xmark",
                size: 24,
                iconSize: 10,
                iconWeight: .bold,
                isCircular: true,
                darkStage: true
            ) {
                appState.stopHighlightReel()
            }
            .help(TroveL10n.t("video.reel.exit", fallback: "退出高光连播"))
            .accessibilityLabel(TroveL10n.t("video.reel.exit", fallback: "退出高光连播"))
        }
        .padding(.top, 4)
    }
}
