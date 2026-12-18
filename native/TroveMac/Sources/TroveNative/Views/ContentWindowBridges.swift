import AppKit
import SwiftUI

// MARK: - Window-Level Responder Chain Clipboard Fallback (Zero Text-Input Hijacking)

@MainActor
final class WindowClipboardFallbackResponder: NSResponder, NSUserInterfaceValidations {
    weak var hostWindow: NSWindow?
    weak var appState: AppState?

    init(window: NSWindow, appState: AppState) {
        self.hostWindow = window
        self.appState = appState
        super.init()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func isBlockedByTextOrModal() -> Bool {
        if PrivacyVaultController.shared.isPrivacyShieldActive { return true }
        guard let win = hostWindow, let st = appState else { return true }
        if win.attachedSheet != nil { return true }
        if st.showQuickJump || st.showNewFolderSheet || st.renameTargetItemIdx != nil
            || st.renameFolderId != nil || st.showTagOntologySheet || st.showSmartRulesSheet
            || st.showAIStudioSheet || st.showSetupWizard != nil
            || st.compareItemIndices != nil || st.surveyItemIndices != nil
            || !st.pendingInPlaceDeleteItems.isEmpty || st.pendingInPlaceIngestDestination != nil
        {
            return true
        }
        if let kw = NSApp.keyWindow {
            if kw !== win && kw.parent !== win {
                return true
            }
            if ClipboardService.isTextInputFirstResponder(in: kw) {
                return true
            }
        }
        if ClipboardService.isTextInputFirstResponder(in: win) {
            return true
        }
        return false
    }

    @objc func copy(_ sender: Any?) {
        guard !isBlockedByTextOrModal(), let st = appState else { return }
        if let lbIdx = st.lightboxItemIdx {
            _ = ClipboardService.copySelection(from: st, itemIndices: [lbIdx])
        } else if ClipboardService.canCopy(from: st) {
            _ = ClipboardService.copySelection(from: st)
        }
    }

    @objc func paste(_ sender: Any?) {
        guard !isBlockedByTextOrModal(), let st = appState else { return }
        guard st.libHandle != nil, st.isWritable else { return }
        let allowDup = NSApp.currentEvent?.modifierFlags.contains([.option, .shift]) == true
        ClipboardService.triggerPaste(into: st, allowSelfDuplicate: allowDup)
    }

    @objc func performFindPanelAction(_ sender: Any?) {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive,
              let st = appState,
              st.libHandle != nil,
              st.lightboxItemIdx == nil else { return }
        NotificationCenter.default.post(name: .troveFocusSearchField, object: hostWindow)
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard let action = item.action else { return false }
        if action == #selector(performFindPanelAction(_:)) {
            guard !PrivacyVaultController.shared.isPrivacyShieldActive, let st = appState else { return false }
            return st.libHandle != nil && st.lightboxItemIdx == nil && (hostWindow?.attachedSheet == nil)
        }
        if isBlockedByTextOrModal() { return false }
        guard let st = appState else { return false }
        if action == #selector(copy(_:)) {
            if st.lightboxItemIdx != nil {
                return st.libHandle != nil
            }
            return ClipboardService.canCopy(from: st)
        }
        if action == #selector(paste(_:)) {
            return st.libHandle != nil && st.isWritable && ClipboardService.canPaste()
        }
        return false
    }
}

struct WindowClipboardFallbackBridge: NSViewRepresentable {
    let appState: AppState

    @MainActor
    final class Coordinator {
        weak var attachedWindow: NSWindow?
        var responder: WindowClipboardFallbackResponder?

        func attach(to win: NSWindow, appState: AppState) {
            if attachedWindow === win, let resp = responder {
                resp.appState = appState
                return
            }
            detach()
            let resp = WindowClipboardFallbackResponder(window: win, appState: appState)
            let prev = win.nextResponder
            if prev !== resp {
                resp.nextResponder = prev
                win.nextResponder = resp
            }
            attachedWindow = win
            responder = resp
        }

        func detach() {
            guard let win = attachedWindow, let resp = responder else {
                attachedWindow = nil
                responder = nil
                return
            }
            if win.nextResponder === resp {
                win.nextResponder = resp.nextResponder
            } else {
                var cur = win.nextResponder
                while let node = cur {
                    if node.nextResponder === resp {
                        node.nextResponder = resp.nextResponder
                        break
                    }
                    cur = node.nextResponder
                }
            }
            resp.nextResponder = nil
            attachedWindow = nil
            responder = nil
        }

        deinit {
            // Unlink safely if still attached on MainActor
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> TroveSafeWindowObserverView {
        let v = TroveSafeWindowObserverView(frame: .zero)
        let coordinator = context.coordinator
        v.onWindowChanged = { [weak coordinator] win in
            guard let coordinator else { return }
            if let win {
                coordinator.attach(to: win, appState: appState)
            } else {
                coordinator.detach()
            }
        }
        return v
    }

    func updateNSView(_ nsView: TroveSafeWindowObserverView, context: Context) {
        let coordinator = context.coordinator
        nsView.onWindowChanged = { [weak coordinator] win in
            guard let coordinator else { return }
            if let win {
                coordinator.attach(to: win, appState: appState)
            } else {
                coordinator.detach()
            }
        }
        if let win = nsView.liveWindow {
            coordinator.attach(to: win, appState: appState)
        } else {
            coordinator.detach()
        }
    }

    static func dismantleNSView(_ nsView: TroveSafeWindowObserverView, coordinator: Coordinator) {
        nsView.teardownObserver()
        coordinator.detach()
    }
}

// MARK: - v0.9.5 Window-Scoped Workbench Key Bridge (M Quick-File, T Quick-Tag, ⌘/ Shortcut Overlay)

struct ContentWorkbenchKeyBridge: NSViewRepresentable {
    let appState: AppState
    let dslCardAnchorBox: DSLAssistAnchorBox

    @MainActor
    final class Coordinator {
        weak var attachedWindow: NSWindow?
        weak var appState: AppState?
        var dslCardAnchorBox: DSLAssistAnchorBox?
        private nonisolated(unsafe) var monitorToken: Any?
        private nonisolated(unsafe) var mouseMonitorToken: Any?

        func attach(to win: NSWindow, appState: AppState, dslCardAnchorBox: DSLAssistAnchorBox) {
            self.appState = appState
            self.dslCardAnchorBox = dslCardAnchorBox
            if attachedWindow === win && monitorToken != nil {
                return
            }
            detach()
            attachedWindow = win
            monitorToken = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                if event.window === self.attachedWindow { TroveBackgroundScheduler.shared.noteForegroundInput() }
                return self.handleKeyDown(event)
            }
            mouseMonitorToken = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] event in
                guard let self else { return event }
                if event.window === self.attachedWindow { TroveBackgroundScheduler.shared.noteForegroundInput() }
                if event.type == .scrollWheel { return event }
                return self.handlePassiveMouseDown(event)
            }
        }

        func detach() {
            if let token = monitorToken {
                NSEvent.removeMonitor(token)
                monitorToken = nil
            }
            if let mToken = mouseMonitorToken {
                NSEvent.removeMonitor(mToken)
                mouseMonitorToken = nil
            }
            attachedWindow = nil
        }

        private func isTextInputFocused(in win: NSWindow) -> Bool {
            guard let fr = win.firstResponder else { return false }
            if fr is NSTextView || fr is NSTextField || fr is NSSearchField {
                return true
            }
            return false
        }

        /// Non-consuming click-outside observer that closes the floating DSL assist card
        /// without swallowing the user's first click on the canvas, sidebar, or inspector.
        private func handlePassiveMouseDown(_ event: NSEvent) -> NSEvent? {
            guard let win = attachedWindow,
                  let st = appState,
                  event.window === win,
                  st.showDSLAssistPopover
            else {
                return event
            }
            let loc = event.locationInWindow
            if let cardView = dslCardAnchorBox?.view, cardView.window === win {
                let localPt = cardView.convert(loc, from: nil)
                if cardView.bounds.insetBy(dx: -4, dy: -4).contains(localPt) {
                    return event
                }
            }
            // Keep open when clicking in the titlebar / toolbar search capsule itself
            if loc.y >= win.contentLayoutRect.maxY - 2 {
                return event
            }
            DispatchQueue.main.async {
                if st.showDSLAssistPopover {
                    st.showDSLAssistPopover = false
                }
            }
            return event
        }

        private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
            guard let win = attachedWindow,
                  let st = appState,
                  event.window === win,
                  win.isKeyWindow,
                  win.attachedSheet == nil,
                  !st.privacyVault.isPrivacyShieldActive
            else {
                return event
            }

            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let chars = (event.charactersIgnoringModifiers ?? "").lowercased()
            let hasMarkedIME = (win.firstResponder as? NSTextInputClient)?.hasMarkedText() ?? false

            // Contract D (W4): Keyboard completion navigation when DSL Assist popover is open
            if st.showDSLAssistPopover && !st.showQuickJump && !st.showShortcutCheatSheet
                && !hasMarkedIME && mods.isEmpty
            {
                if event.keyCode == 126 && st.searchDSL.liveCompletionCount > 0 { // Up Arrow
                    st.searchDSL.moveCompletionSelection(delta: -1)
                    return nil
                }
                if event.keyCode == 125 && st.searchDSL.liveCompletionCount > 0 { // Down Arrow
                    st.searchDSL.moveCompletionSelection(delta: 1)
                    return nil
                }
                if event.keyCode == 48 || event.keyCode == 36 || event.keyCode == 76 { // Tab / Return / Enter
                    if st.searchDSL.acceptSelectedCompletion(into: st) {
                        return nil
                    }
                }
            }

            if st.isPeopleCanvas && !st.showQuickJump && !st.showShortcutCheatSheet &&
                !st.sheetRouter.showVisualTrailsDrawer && !st.showViewOptions &&
                st.lightboxItemIdx == nil && st.compareItemIndices == nil && st.surveyItemIndices == nil &&
                !hasMarkedIME && !isTextInputFocused(in: win) && (mods.isEmpty || mods == .shift) &&
                st.handlePeopleKey(event.keyCode, shift: mods.contains(.shift)) {
                return nil
            }

            // Esc — strict LIFO dismissal unless an IME has active marked composition text:
            // ShortcutCheatSheet (z66) -> QuickJump (z64) -> [Stage overlays z52..58 own Esc]
            // -> DSLAssist (z46) -> VisualTrails (z34) -> FormatPainter -> SimilarityMode
            if mods.isEmpty && event.keyCode == 53 && !hasMarkedIME {
                if st.showShortcutCheatSheet {
                    st.showShortcutCheatSheet = false
                    st.restoreCanvasFocus()
                    return nil
                }
                if st.showQuickJump {
                    st.quickJumpLaunchMode = .standard
                    st.showQuickJump = false
                    st.restoreCanvasFocus()
                    return nil
                }
                if st.lightboxItemIdx == nil && st.compareItemIndices == nil && st.surveyItemIndices == nil {
                    if st.showDSLAssistPopover {
                        let wasTextFocused = isTextInputFocused(in: win)
                        st.showDSLAssistPopover = false
                        if !wasTextFocused || st.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            if st.isSemanticInputActive {
                                st.exitSemanticSearch()
                            }
                            st.restoreCanvasFocus()
                        }
                        return nil
                    }
                    if !isTextInputFocused(in: win) {
                        if st.sheetRouter.showVisualTrailsDrawer {
                            st.sheetRouter.showVisualTrailsDrawer = false
                            st.restoreCanvasFocus()
                            return nil
                        }
                        if st.painterSourceItemIdx != nil {
                            st.togglePainterSource(itemIdx: nil)
                            return nil
                        }
                        if st.activeSimilarityBanner != nil {
                            st.clearSimilarityMode()
                            return nil
                        }
                    }
                }
            }

            // ⌘/ — Context-Aware Shortcut Cheat Sheet (works from any stage / canvas)
            if mods == .command && (chars == "/" || event.keyCode == 44) {
                if st.showQuickJump {
                    st.quickJumpLaunchMode = .standard
                    st.showQuickJump = false
                }
                let willClose = st.showShortcutCheatSheet
                st.showShortcutCheatSheet.toggle()
                if willClose {
                    st.restoreCanvasFocus()
                }
                return nil
            }

            // Single-key M (Quick File) and T (Quick Tag) — match characters only (layout-safe for Dvorak/Colemak/AZERTY/QWERTZ)
            guard mods.isEmpty,
                  !isTextInputFocused(in: win),
                  st.libHandle != nil,
                  !st.scope.isNonWallScope,
                  !st.isPeopleCanvas,
                  st.lightboxItemIdx == nil,
                  st.compareItemIndices == nil,
                  st.surveyItemIndices == nil,
                  !st.showQuickJump,
                  !st.showShortcutCheatSheet
            else {
                return event
            }

            if chars == "m" {
                st.openQuickJump(mode: .quickFileFolder)
                return nil
            }
            if chars == "t" {
                st.openQuickJump(mode: .quickTag)
                return nil
            }

            return event
        }

        deinit {
            if let token = monitorToken {
                NSEvent.removeMonitor(token)
            }
            if let mToken = mouseMonitorToken {
                NSEvent.removeMonitor(mToken)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> TroveSafeWindowObserverView {
        let v = TroveSafeWindowObserverView(frame: .zero)
        let coordinator = context.coordinator
        v.onWindowChanged = { [weak coordinator] win in
            guard let coordinator else { return }
            if let win {
                coordinator.attach(to: win, appState: appState, dslCardAnchorBox: dslCardAnchorBox)
            } else {
                coordinator.detach()
            }
        }
        return v
    }

    func updateNSView(_ nsView: TroveSafeWindowObserverView, context: Context) {
        let coordinator = context.coordinator
        nsView.onWindowChanged = { [weak coordinator] win in
            guard let coordinator else { return }
            if let win {
                coordinator.attach(to: win, appState: appState, dslCardAnchorBox: dslCardAnchorBox)
            } else {
                coordinator.detach()
            }
        }
        if let win = nsView.liveWindow {
            coordinator.attach(to: win, appState: appState, dslCardAnchorBox: dslCardAnchorBox)
        } else {
            coordinator.detach()
        }
    }

    static func dismantleNSView(_ nsView: TroveSafeWindowObserverView, coordinator: Coordinator) {
        nsView.teardownObserver()
        coordinator.detach()
    }
}
