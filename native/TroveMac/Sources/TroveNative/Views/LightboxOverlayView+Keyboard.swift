import AppKit
import SwiftUI

extension LightboxOverlayView {
    func handleTabKeyPress() -> TroveKeyPressResult {
        if ClipboardService.isTextInputFirstResponder()
            || showQuickTagPopover
            || showKnnRecsPopover
            || editingFaceOverlay != nil
            || isRoISelectionMode
            || !appState.pendingInPlaceDeleteItems.isEmpty
            || appState.activeBatchSheet != nil
            || NSApp.keyWindow?.attachedSheet != nil
        {
            return .ignored
        }
        troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .easeOut(duration: 0.16)) {
            isCleanMode.toggle()
        }
        return .handled
    }

    func handleEscapeKeyPress() -> TroveKeyPressResult {
        if isRoISelectionMode {
            isRoISelectionMode = false
            roiDragStart = nil
            roiDragCurrent = nil
            return .handled
        }
        if isCleanMode { isCleanMode = false; return .handled }
        if showQuickTagPopover { showQuickTagPopover = false; return .handled }
        if showKnnRecsPopover { showKnnRecsPopover = false; return .handled }
        if editingFaceOverlay != nil { editingFaceOverlay = nil; return .handled }
        if pinnedReferenceIdx != nil {
            clearPinnedReference()
            return .handled
        }
        let escBox = LightboxEscapeConsumeBox()
        NotificationCenter.default.post(name: .troveLightboxEscapePressed, object: escBox)
        if escBox.consumed { return .handled }
        closeLightboxAndStopReel()
        return .handled
    }

    func handleArrowKeyPress(delta: Int, modifiers: EventModifiers) -> TroveKeyPressResult {
        if appState.isQuickPaletteOverlayOpen
            || !appState.pendingInPlaceDeleteItems.isEmpty
            || ClipboardService.isTextInputFirstResponder()
        {
            return .ignored
        }
        let mods = modifiers.intersection([.option, .shift, .command, .control])
        if mods == .option || mods == [.option, .shift] {
            let end = mods.contains(.shift)
            if stageKind == .videoMotionStage {
                videoController.nudgeVideoBoundary(end: end, delta: delta)
                return .handled
            }
            if stageKind == .audioStudioStage {
                let engine = AmbientAudioEngine.shared
                if let id = stageContext?.itemId, engine.currentAssetId == id {
                    engine.nudgeAudioBoundary(end: end, delta: delta)
                }
                return .handled
            }
        }
        if stageKind == .pdfBookStage && (!isPDFStage || pdfUseBookSpread) && !NSEvent.modifierFlags.contains(.option) {
            let box = LightboxEscapeConsumeBox()
            NotificationCenter.default.post(
                name: .troveBookTurnPage,
                object: box,
                userInfo: ["itemId": stageContext?.itemId ?? "", "delta": delta]
            )
            if box.consumed { return .handled }
        }
        stopHighlightReelIfActive()
        stagePresentation.stepLightbox(delta, from: itemIdx)
        return .handled
    }

    func handleDeleteKeyPress() -> TroveKeyPressResult {
        if appState.isQuickPaletteOverlayOpen
            || !appState.pendingInPlaceDeleteItems.isEmpty
            || ClipboardService.isTextInputFirstResponder()
        {
            return .ignored
        }
        if appState.scope == .trash {
            // Unify with Wall / List / Audio Strip: Delete / ⌘⌫ in Trash never silently restores.
            return .ignored
        }
        // Align with Wall & List safety: require ⌘⌫ for destructive trash/hide to avoid accidental bare-Backspace deletes.
        appState.showToast(
            appState.isInPlaceLibrary
                ? TroveL10n.t("lightbox.delete.cmd_hint_inplace", fallback: "按 ⌘⌫ 隐藏或移除当前素材")
                : TroveL10n.t("lightbox.delete.cmd_hint", fallback: "按 ⌘⌫ 将当前素材移至废纸篓")
        )
        return .handled
    }

    @MainActor
    private func performCommandDeleteCurrentItem() {
        if !appState.pendingInPlaceDeleteItems.isEmpty || ClipboardService.isTextInputFirstResponder() {
            return
        }
        if appState.scope == .trash {
            return
        }
        guard appState.guardWritableForLibraryMutation() else { return }
        appState.setSelection([itemIdx], primary: itemIdx)
        let deletingIdx = itemIdx
        let fallbackNextIdx: UInt32? = {
            guard let qh = appState.queryHandle, let pos = qh.pos(for: deletingIdx) else { return nil }
            if pos + 1 < qh.total { return qh.itemIdx(at: pos + 1) }
            if pos > 0 { return qh.itemIdx(at: pos - 1) }
            return nil
        }()
        // In-place mode presents InPlaceDeleteConfirmSheet first and only invokes `onConfirmed`
        // after the user explicitly confirms hide or system trash, avoiding premature Lightbox advance.
        appState.moveSelectedToTrash {
            guard stagePresentation.isCurrentLightboxItem(deletingIdx) else { return }
            advanceLightboxAfterRemoval(fallbackNextIdx: fallbackNextIdx, allowFirstFallback: true)
        }
    }

    func advanceLightboxAfterRemoval(fallbackNextIdx: UInt32?, allowFirstFallback: Bool) {
        if let ids = appState.review.lightboxIDs, let id = brief?.id {
            let next = appState.scopedLightboxStep(1, from: itemIdx) ?? appState.scopedLightboxStep(-1, from: itemIdx)
            appState.review.lightboxIDs = ids.filter { $0 != id }
            if appState.review.lightboxFromStage { appState.removeReviewIDs([id]) }
            if let next { stagePresentation.navigateLightbox(to: next) } else { stagePresentation.closeLightbox() }
            return
        }
        if stagePresentation.canStepLightbox(1, from: itemIdx) {
            stagePresentation.stepLightbox(1, from: itemIdx)
        } else if let fallbackNextIdx, appState.queryHandle?.pos(for: fallbackNextIdx) != nil {
            stagePresentation.navigateLightbox(to: fallbackNextIdx)
        } else if allowFirstFallback, let qh = appState.queryHandle, qh.total > 0, let first = qh.itemIdx(at: 0) {
            stagePresentation.navigateLightbox(to: first)
        } else {
            stagePresentation.closeLightbox()
        }
    }

    func handleCharacterKeyPress(_ press: TroveKeyPressEvent) -> TroveKeyPressResult {
        if appState.isQuickPaletteOverlayOpen
            || !appState.pendingInPlaceDeleteItems.isEmpty
            || ClipboardService.isTextInputFirstResponder()
        {
            return .ignored
        }
        if !press.modifiers.intersection([.command, .control, .option]).isEmpty {
            return .ignored
        }
        let hasShift = press.modifiers.contains(.shift)
        let ch = appState.review.reviewKey(press.characters.lowercased(), shifted: hasShift)
        if appState.review.oneHanded, !hasShift, ch == "q" || ch == "e" {
            stagePresentation.stepLightbox(ch == "q" ? -1 : 1, from: itemIdx)
            return .handled
        }

        // ⇧R pins/unpins current 2D asset as inline Split-Wipe Reference; ⇧G / ⇧B / ⇧A isolate RGB/Alpha channels
        if hasShift && stageKind == .metal2DCanvas && mediaKind == .staticImage {
            switch ch {
            case "r":
                togglePinReference()
                return .handled
            case "g": metalStageController.toggleChannel(.green); return .handled
            case "b": metalStageController.toggleChannel(.blue); return .handled
            case "a": metalStageController.toggleChannel(.alpha); return .handled
            default: break
            }
        }

        // Pro video review keyboard controls (strictly gated on `.videoMotionStage`)
        if stageKind == .videoMotionStage, let res = handleVideoStageKey(ch: ch, hasShift: hasShift) {
            return res
        }

        // P0-6 Audio studio shortcuts: I / [ = In, O / ] = Out, L = Loop toggle
        if stageKind == .audioStudioStage && !hasShift {
            let targetAudioId = (stageContext?.itemId.isEmpty == false) ? stageContext?.itemId : safeOriginalPath
            if let targetAudioId, AmbientAudioEngine.shared.currentAssetId == targetAudioId {
                switch ch {
                case "i", "[": AmbientAudioEngine.shared.markAudioBoundary(end: false); return .handled
                case "o", "]": AmbientAudioEngine.shared.markAudioBoundary(end: true); return .handled
                case "l": AmbientAudioEngine.shared.toggleLoop(); return .handled
                default: break
                }
            }
        }

        if ["g", "a", "\\", "[", "]", "<", ">"].contains(ch) { return .ignored }
        if ch == "h" {
            troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .easeOut(duration: 0.16)) {
                isCleanMode.toggle()
            }
            return .handled
        }
        if ch == "," || ch == "." {
            if mediaKind == .animatedImage {
                animatedController.stepFrame(ch == "," ? -1 : 1)
                return .handled
            }
            if ch == "." && !hasShift && stageKind != .videoMotionStage {
                if let id = appState.libHandle?.itemId(itemIdx: itemIdx) {
                    appState.repeatLastQuickAction(itemID: id)
                }
                return .handled
            }
            return .ignored
        }
        if ch == "z" {
            guard supportsZoomAndRotate else { return .ignored }
            toggleOneToOneMode(anchorInViewport: currentStageCursorLocation())
            return .handled
        }
        if stagePresentation.applyLightboxReviewKey(ch, autoAdvance: autoAdvance) { return .handled }
        if ch == "r" {
            guard supportsZoomAndRotate else { return .ignored }
            rotateClockwiseAndPersist()
            return .handled
        }
        if ch == "i" {
            troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.22)) {
                appState.showInspector.toggle()
            }
            return .handled
        }
        if ch == "b", let idx = stagePresentation.activeLightboxItemIdx {
            appState.toggleShelf(itemIdx: idx)
            return .handled
        }
        switch ch {
        case "m":
            appState.openQuickJump(mode: .quickFileFolder, itemIdx: itemIdx)
            return .handled
        case "t":
            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return .handled
            }
            showQuickTagPopover.toggle()
            return .handled
        case "c":
            stopHighlightReelIfActive()
            stagePresentation.switchFromLightbox(to: .compare, itemIdx: itemIdx)
            return .handled
        case "n":
            stopHighlightReelIfActive()
            stagePresentation.switchFromLightbox(to: .survey, itemIdx: itemIdx)
            return .handled
        case "f":
            guard mediaKind == .staticImage else { return .ignored }
            troveWithAnimation(.easeOut(duration: 0.16)) { showFaceOverlays.toggle() }
            return .handled
        default:
            return .ignored
        }
    }

    private func handleVideoStageKey(ch: String, hasShift: Bool) -> TroveKeyPressResult? {
        func postVideoAction(_ action: VideoStageShortcutAction) -> TroveKeyPressResult {
            NotificationCenter.default.post(name: .troveVideoStageAction, object: nil, userInfo: ["action": action.rawValue])
            return .handled
        }
        switch ch {
        case "j": videoController.shuttleBackward(); return .handled
        case "k": videoController.shuttleStop(); return .handled
        case "l": videoController.shuttleForward(); return .handled
        case "i": videoController.setLoopIn(); return .handled
        case "o": videoController.setLoopOut(); return .handled
        case "m":
            guard canMutateLibraryStore else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return .handled
            }
            if hasShift {
                _ = videoController.addRangeBookmark()
                appState.showToast(TroveL10n.t("video.marker.range_added_toast", fallback: "已添加区间镜头标记"))
            } else {
                _ = videoController.addBookmarkAtCurrentTime()
                appState.showToast(TroveL10n.t("video.marker.added_toast", fallback: "已添加视频镜头标记"))
            }
            return .handled
        case ",": videoController.stepFrame(hasShift ? -10 : -1); return .handled
        case "<": videoController.stepFrame(-10); return .handled
        case ".": videoController.stepFrame(hasShift ? 10 : 1); return .handled
        case ">": videoController.stepFrame(10); return .handled
        case "[": videoController.jumpToPreviousBookmark(); return .handled
        case "]": videoController.jumpToNextBookmark(); return .handled
        case "\\": return postVideoAction(.toggleLUTBypass)
        case "g" where !hasShift: return postVideoAction(.cycleGuides)
        case "f" where !hasShift: return postVideoAction(.toggleFlipHorizontal)
        case "z" where !hasShift: return postVideoAction(.toggleZoom)
        default: return nil
        }
    }

    // MARK: - Command & Space Shortcuts Monitor (⌘1 = 1:1, ⌘0 = Fit, Space, ⌥Space)

    @MainActor
    func handleLightboxSpaceKey() -> Bool {
        if ClipboardService.isTextInputFirstResponder()
            || !appState.pendingInPlaceDeleteItems.isEmpty
            || appState.activeBatchSheet != nil
            || showQuickTagPopover
            || showKnnRecsPopover
            || editingFaceOverlay != nil
        {
            return false
        }
        if stageKind == .lutGradeStage {
            // Yield Space to LUTGradeStageView's hold-to-bypass monitor so it never closes Lightbox.
            return false
        }
        if stageKind == .sandboxedWebStage || stageKind == .shaderSandboxStage {
            NotificationCenter.default.post(
                name: .troveStageTogglePlayPause,
                object: nil,
                userInfo: ["itemId": stageContext?.itemId ?? ""]
            )
            return true
        }
        if stageKind == .videoMotionStage {
            let isSeqOrLive = stageContext?.compoundKind == .imageSequence
                || stageContext?.traits.contains(.imageSequence) == true
                || stageContext?.compoundKind == .livePhoto
                || stageContext?.traits.contains(.livePhoto) == true
            if isSeqOrLive {
                NotificationCenter.default.post(
                    name: .troveStageTogglePlayPause,
                    object: nil,
                    userInfo: ["itemId": stageContext?.itemId ?? ""]
                )
                return true
            }
            videoController.togglePlayPause()
            return true
        }
        if stageKind == .audioStudioStage || mediaKind == .audio {
            let targetId = (stageContext?.itemId.isEmpty == false) ? stageContext?.itemId : safeOriginalPath
            if let targetId, AmbientAudioEngine.shared.currentAssetId == targetId {
                AmbientAudioEngine.shared.togglePlayPause()
                return true
            } else if let path = safeOriginalPath, let ctx = stageContext {
                let resolvedStems = AudioStemTrack.resolve(from: ctx, primaryPath: path)
                AmbientAudioEngine.shared.play(
                    assetId: ctx.itemId.isEmpty ? path : ctx.itemId,
                    title: ctx.name,
                    path: path,
                    stems: resolvedStems
                )
                return true
            }
        }
        switch mediaKind {
        case .video:
            videoController.togglePlayPause()
            return true
        case .audio:
            AmbientAudioEngine.shared.togglePlayPause()
            return true
        case .animatedImage:
            animatedController.togglePlayPause()
            return true
        default:
            if appState.spaceOpenAction == .lightbox {
                closeLightboxAndStopReel()
                return true
            }
            return false
        }
    }

    @MainActor
    private func makeCommandZoomMonitorHandler() -> (NSEvent) -> NSEvent? {
        return { event in
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let isSpaceKey = event.keyCode == 49 && (flags.isEmpty || flags == .option)
            let chars = event.charactersIgnoringModifiers?.lowercased()
            let isCmdZoomKey = flags == .command && (chars == "1" || chars == "0" || chars == "=" || chars == "+" || chars == "-")
            let isCmdInspectorKey = flags == .command && chars == "i"
            let isCmdDeleteKey = flags == .command && (event.keyCode == 51 || event.keyCode == 117)
            let isCmdShiftCopyFrame = flags == [.command, .shift] && chars == "c"
            let isOptionArrowKey = flags == .option && (event.keyCode == 123 || event.keyCode == 124)
            let isQuickFileMKey = flags.isEmpty && chars == "m"
            guard isSpaceKey || isCmdZoomKey || isCmdInspectorKey || isCmdDeleteKey || isCmdShiftCopyFrame || isOptionArrowKey || isQuickFileMKey else {
                return event
            }
            let handled: Bool = MainActor.assumeIsolated {
                if PrivacyVaultController.shared.isPrivacyShieldActive {
                    return false
                }
                // Strictly bind local monitor to THIS stage's host window so detached Lightbox
                // never hijacks Space / ⌘1 / ⌘0 / ⌘I / ⌥←→ from the main workspace window.
                guard let win = event.window, stagePresentation.ownsKeyEventWindow(win) else {
                    return false
                }
                // ⌘I always toggles Inspector cleanly in every stage (even when video/audio bind bare I to In-point).
                if isCmdInspectorKey {
                    troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.22)) {
                        appState.showInspector.toggle()
                    }
                    return true
                }
                // Strictly yield to overlays & text inputs (QuickJump, Shortcut sheet, font typer, quick tag, face naming, inspector fields)
                if appState.isQuickPaletteOverlayOpen || showQuickTagPopover || ClipboardService.isTextInputFirstResponder() {
                    return false
                }
                if !appState.pendingInPlaceDeleteItems.isEmpty || appState.activeBatchSheet != nil {
                    return false
                }
                if isQuickFileMKey {
                    guard stageKind != .videoMotionStage else { return false }
                    appState.openQuickJump(mode: .quickFileFolder, itemIdx: itemIdx)
                    return true
                }
                if isCmdDeleteKey {
                    performCommandDeleteCurrentItem()
                    return true
                }
                if isCmdShiftCopyFrame {
                    guard stageKind == .videoMotionStage else { return false }
                    NotificationCenter.default.post(
                        name: .troveVideoStageAction,
                        object: nil,
                        userInfo: ["action": VideoStageShortcutAction.copyCurrentFrame.rawValue]
                    )
                    return true
                }
                if isOptionArrowKey {
                    stopHighlightReelIfActive()
                    stagePresentation.stepLightbox(event.keyCode == 123 ? -1 : 1, from: itemIdx)
                    return true
                }
                if isSpaceKey {
                    if flags == .option {
                        openSystemQuickLook()
                        return true
                    }
                    return handleLightboxSpaceKey()
                }
                guard supportsZoomAndRotate else { return false }
                if chars == "1" {
                    setOneToOneMode()
                    return true
                }
                if chars == "0" {
                    setFitMode()
                    return true
                }
                if chars == "=" || chars == "+" || chars == "-" {
                    let dir = (chars == "-") ? -1 : 1
                    if mediaKind == .staticImage {
                        metalStageController.zoomByStep(direction: dir, anchorInView: currentStageCursorLocation())
                    } else {
                        let metrics = currentScaleMetrics
                        let minZ = min(0.25, max(0.08, metrics.oneToOneZoomScale * 0.5))
                        let maxZ = max(12.0, metrics.oneToOneZoomScale * 4.0)
                        let step = CGFloat(pow(2.0, 1.0 / 3.0))
                        let raw = dir > 0 ? zoomScale * step : zoomScale / step
                        let next = min(maxZ, max(minZ, raw))
                        troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.22)) {
                            zoomScale = next
                            baseZoomScale = next
                            isOneToOneMode = abs(next - metrics.oneToOneZoomScale) <= 0.02
                            if next <= 1.02 {
                                panOffset = .zero
                                dragStartOffset = .zero
                            }
                        }
                    }
                    return true
                }
                return false
            }
            return handled ? nil : event
        }
    }

    @MainActor
    func installCommandZoomMonitor() {
        cmdKeyMonitor.attach(makeCommandZoomMonitorHandler())
    }

    @MainActor
    func updateCommandZoomMonitorHandler() {
        cmdKeyMonitor.updateHandler(makeCommandZoomMonitorHandler())
    }

    @MainActor
    func removeCommandZoomMonitor() {
        cmdKeyMonitor.detach()
    }

    // MARK: - Video Frame Capture & QuickLook Helpers

    @MainActor
    func captureCurrentVideoFrame() {
        guard appState.guardWritableForLibraryMutation() else { return }
        Task { @MainActor in
            guard let captured = await videoController.captureCurrentFrame() else {
                appState.showToast(TroveL10n.t("video.capture.failed", fallback: "当前视频帧抓取失败"), severity: .warning)
                return
            }
            saveCapturedVideoFrameToLibrary(captured.cgImage, timestampSeconds: captured.timestampSeconds)
        }
    }

    @MainActor
    func saveCapturedVideoFrameToLibrary(_ cgImage: CGImage, timestampSeconds: Double) {
        guard appState.guardWritableForLibraryMutation() else { return }
        let sourceIdx = Int(itemIdx)
        let sourceVideoId = brief?.id ?? stageContext?.itemId
        let lib = appState.libHandle
        let jdir = appState.journalDir
        Task { @MainActor in
            guard let newId = await appState.importCapturedVideoFrame(
                cgImage,
                sourceItemIdx: sourceIdx,
                timestampSeconds: timestampSeconds
            ) else { return }
            // Record `derived_from` link back to source video (strictly serialized via Rust `ffi_guard`)
            if let srcId = sourceVideoId, !srcId.isEmpty, let lib {
                Task.detached(priority: .utility) {
                    _ = lib.runAction(
                        name: "asset.link",
                        params: [
                            "src_id": newId,
                            "dst_id": srcId,
                            "link_kind": "derived_from",
                            "meta_json": ["timestampSeconds": timestampSeconds],
                        ],
                        dryRun: false,
                        journalDir: jdir
                    )
                }
            }
        }
    }

    @MainActor
    func openSystemQuickLook() {
        guard let lib = appState.libHandle else { return }
        QuickLookPresenter.shared.toggle(owner: appState, itemIndices: [itemIdx], lib: lib)
    }
}
