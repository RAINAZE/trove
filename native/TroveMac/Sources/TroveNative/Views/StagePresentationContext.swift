import AppKit
import SwiftUI

/// Distinguishes whether a full inspection stage (`LightboxOverlayView` / `CompareOverlayView`)
/// is hosted inline inside the main library window or in an independent secondary `detached-stage` window.
enum StagePresentationMode: Equatable {
    case inline
    case detached(windowId: UUID)

    var isDetached: Bool {
        if case .detached = self { return true }
        return false
    }

    var detachedWindowId: UUID? {
        if case .detached(let id) = self { return id }
        return nil
    }
}

/// Weak reference holder for the concrete `NSWindow` hosting a stage view so local `NSEvent`
/// monitors strictly match `event.window === hostWindow` without retain cycles.
@MainActor
final class StageHostWindowRef: ObservableObject {
    weak var window: NSWindow?
}

/// Zero-size AppKit bridge that binds a SwiftUI stage view to its enclosing `NSWindow`.
struct StageHostWindowAccessor: NSViewRepresentable {
    let ref: StageHostWindowRef
    var onWindowAttached: ((NSWindow) -> Void)? = nil

    func makeNSView(context: Context) -> TroveSafeWindowObserverView {
        let view = TroveSafeWindowObserverView(frame: .zero)
        view.onWindowChanged = { [weak ref, onWindowAttached] win in
            ref?.window = win
            if let win {
                onWindowAttached?(win)
            }
        }
        return view
    }

    func updateNSView(_ nsView: TroveSafeWindowObserverView, context: Context) {
        nsView.onWindowChanged = { [weak ref, onWindowAttached] win in
            ref?.window = win
            if let win {
                onWindowAttached?(win)
            }
        }
        if let win = nsView.liveWindow {
            if ref.window !== win {
                ref.window = win
            }
            onWindowAttached?(win)
        } else if ref.window != nil {
            ref.window = nil
        }
    }

    static func dismantleNSView(_ nsView: TroveSafeWindowObserverView, coordinator: ()) {
        nsView.teardownObserver()
    }
}

/// Decouples Lightbox and Compare stage navigation, dismissal, and key-event window ownership
/// from hardcoded inline `AppState.lightboxItemIdx` / `AppState.compareItemIndices`.
@MainActor
struct StagePresentationContext {
    let mode: StagePresentationMode
    let appState: AppState
    let windowManager: WorkspaceWindowManager
    weak var hostWindow: NSWindow?
    let openDetachedStage: ((DetachedStageRequest) -> Void)?

    init(
        mode: StagePresentationMode,
        appState: AppState,
        windowManager: WorkspaceWindowManager? = nil,
        hostWindow: NSWindow? = nil,
        openDetachedStage: ((DetachedStageRequest) -> Void)? = nil
    ) {
        self.mode = mode
        self.appState = appState
        self.windowManager = windowManager ?? .shared
        self.hostWindow = hostWindow
        self.openDetachedStage = openDetachedStage
    }

    var isDetached: Bool { mode.isDetached }

    var activeLightboxItemIdx: UInt32? {
        switch mode {
        case .inline:
            return appState.lightboxItemIdx
        case .detached:
            return windowManager.detachedLightboxItemIdx ?? appState.selectionState.primarySelectedIndex
        }
    }

    func isCurrentLightboxItem(_ targetIdx: UInt32) -> Bool {
        activeLightboxItemIdx == targetIdx
    }

    func canStepLightbox(_ delta: Int, from currentIdx: UInt32) -> Bool {
        appState.canStepLightbox(delta, from: currentIdx)
    }

    func stepLightbox(_ delta: Int, from fallbackIdx: UInt32) {
        let anchorIdx = activeLightboxItemIdx ?? fallbackIdx
        guard let nextIdx = appState.steppedLightboxItemIndex(delta, from: anchorIdx) else { return }
        switch mode {
        case .inline:
            appState.stepLightbox(delta)
        case .detached:
            if appState.lightboxHighlightPersonId != nil {
                appState.lightboxHighlightPersonId = nil
            }
            if appState.isItemHiddenInLockedVault(itemIdx: nextIdx) {
                appState.showToast(
                    TroveL10n.t("vault.locked_toast", fallback: "该素材位于已锁定的隐私空间"),
                    severity: .warning
                )
                return
            }
            windowManager.detachedLightboxItemIdx = nextIdx
            if appState.review.lightboxIDs != nil {
                if appState.review.lightboxFromStage { appState.focusReviewItem(nextIdx) }
                return
            }
            appState.handleItemClick(itemIdx: nextIdx, command: false, shift: false)
            if !appState.scope.isNonWallScope {
                appState.wallView?.ensureItemVisible(nextIdx, smooth: true)
            }
        }
    }

    func navigateLightbox(to targetIdx: UInt32) {
        if appState.isItemHiddenInLockedVault(itemIdx: targetIdx) {
            appState.showToast(
                TroveL10n.t("vault.locked_toast", fallback: "该素材位于已锁定的隐私空间"),
                severity: .warning
            )
            return
        }
        switch mode {
        case .inline:
            appState.openLightbox(itemIdx: targetIdx)
        case .detached:
            if appState.lightboxHighlightPersonId != nil {
                appState.lightboxHighlightPersonId = nil
            }
            windowManager.detachedLightboxItemIdx = targetIdx
            if appState.review.lightboxIDs != nil {
                if appState.review.lightboxFromStage { appState.focusReviewItem(targetIdx) }
                return
            }
            appState.handleItemClick(itemIdx: targetIdx, command: false, shift: false)
            if !appState.scope.isNonWallScope {
                appState.wallView?.ensureItemVisible(targetIdx, smooth: true)
            }
        }
    }

    func lightboxPositionText(for currentIdx: UInt32) -> String {
        appState.lightboxPositionText(for: currentIdx)
    }

    func nextUnreviewedLightboxItemIndex(from currentIdx: UInt32) -> UInt32? {
        if let ids = appState.review.lightboxIDs {
            guard let start = appState.reviewLightboxPosition(currentIdx),
                  let target = appState.review.nextUnmarked(from: start, in: ids, meta: appState.extendedMeta)
            else { return nil }
            return appState.review.resolve(ids[target], in: appState)
        }
        guard let qh = appState.queryHandle, let lib = appState.libHandle, qh.total > 0 else { return nil }
        let start = qh.pos(for: currentIdx) ?? -1
        let allFlags = appState.extendedMeta.allTriageFlagsRaw
        for offset in 1...qh.total {
            guard let idx = qh.itemIdx(at: (start + offset) % qh.total),
                  let id = lib.itemId(itemIdx: idx), allFlags[id] == nil,
                  !appState.isItemHiddenInLockedVault(itemIdx: idx)
            else { continue }
            return idx
        }
        return nil
    }

    func closeLightbox() {
        switch mode {
        case .inline:
            appState.closeLightbox()
        case .detached(let windowId):
            appState.finishReviewLightbox()
            windowManager.closeDetachedStageWindow(id: windowId, fallbackWindow: hostWindow)
        }
    }

    func closeCompare() {
        switch mode {
        case .inline:
            appState.dismissReviewStage(.compare)
        case .detached(let windowId):
            appState.review.detached = false
            if appState.surveyItemIndices != nil { appState.switchReviewStage(.survey) }
            windowManager.closeDetachedStageWindow(id: windowId, fallbackWindow: hostWindow)
        }
    }

    func switchFromLightbox(to stage: ReviewSession.Stage, itemIdx: UInt32) {
        let scoped = appState.review.lightboxFromStage && appState.review.lightboxIDs != nil
        let detachedCompare = isDetached && stage == .compare
        if isDetached {
            appState.finishReviewLightbox()
        } else {
            appState.closeLightbox()
        }
        if scoped {
            appState.switchReviewStage(stage, detached: detachedCompare)
        } else if appState.selectedItemIndices.count > 1 && appState.selectedItemIndices.contains(itemIdx) {
            appState.startReview(stage, detached: detachedCompare)
        } else {
            appState.startReview(stage, indices: [itemIdx] + appState.neighborItemIndices(around: itemIdx), detached: detachedCompare)
        }
        guard case .detached(let windowId) = mode else { return }
        if detachedCompare {
            if !windowManager.focusDetachedStageWindow(kind: .compare) {
                if let openDetachedStage {
                    openDetachedStage(DetachedStageRequest(kind: .compare))
                } else {
                    appState.switchReviewStage(.compare)
                }
            }
        } else if let main = windowManager.window(for: appState.windowSessionId) {
            if main.isMiniaturized { main.deminiaturize(nil) }
            main.makeKeyAndOrderFront(nil)
        }
        windowManager.closeDetachedStageWindow(id: windowId, fallbackWindow: hostWindow)
    }

    func openLightboxFromCompare(itemIdx: UInt32, group: [UInt32]) {
        if appState.isItemHiddenInLockedVault(itemIdx: itemIdx) {
            appState.showToast(
                TroveL10n.t("vault.locked_toast", fallback: "该素材位于已锁定的隐私空间"),
                severity: .warning
            )
            return
        }
        appState.prepareReviewLightbox(itemIdx, group: group)
        switch mode {
        case .inline:
            appState.openLightbox(itemIdx: itemIdx)
        case .detached:
            windowManager.detachedLightboxItemIdx = itemIdx
            if !windowManager.focusDetachedStageWindow(kind: .lightbox) {
                if let openDetachedStage {
                    openDetachedStage(DetachedStageRequest(kind: .lightbox))
                } else {
                    appState.openLightbox(itemIdx: itemIdx)
                }
            }
        }
    }

    /// Strictly verifies that a local `NSEvent` belongs to THIS stage's exact host `NSWindow`,
    /// preventing detached secondary stages from hijacking main-window shortcuts (`Space`, `⌘1`,
    /// `⌘0`, `⌘I`, `⌘1–⌘4`) and preventing inline stages from stealing detached-window shortcuts.
    func ownsKeyEventWindow(_ eventWindow: NSWindow) -> Bool {
        guard eventWindow.isKeyWindow,
              !(eventWindow is NSPanel),
              eventWindow.attachedSheet == nil
        else { return false }

        let winId = eventWindow.identifier?.rawValue.lowercased() ?? ""
        if winId.contains("settings") || winId.contains(WorkspaceWindowManager.libraryManagerWindowID) {
            return false
        }

        if let hostWindow {
            return eventWindow === hostWindow
        }

        switch mode {
        case .detached(let windowId):
            if let tracked = windowManager.detachedStageWindow(id: windowId) {
                return eventWindow === tracked
            }
            return false
        case .inline:
            if windowManager.isDetachedStageNSWindow(eventWindow) || winId.contains("detached") {
                return false
            }
            if let mainWin = windowManager.window(for: appState.windowSessionId)
                ?? appState.wallView?.window
                ?? appState.listView?.window
            {
                return eventWindow === mainWin
            }
            return true
        }
    }
}
