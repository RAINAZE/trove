import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Pure System Carbon Global HotKey Bridge (Optional Click-Through Unlock ⌥⌘P, 0 3rd-Party Deps)

private final class FloatingBoardGlobalHotKeyBridge {
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var onTrigger: (() -> Void)?

    private static let hotKeySignature: OSType = 0x54525646 // 'TRVF'
    private static let hotKeyID: UInt32 = 1

    func registerOptionCommandP(onTrigger: @escaping () -> Void) {
        unregister()
        self.onTrigger = onTrigger
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let userData, let eventRef else { return OSStatus(eventNotHandledErr) }
                var hkId = EventHotKeyID()
                let paramStatus = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkId
                )
                guard paramStatus == noErr,
                      hkId.signature == FloatingBoardGlobalHotKeyBridge.hotKeySignature,
                      hkId.id == FloatingBoardGlobalHotKeyBridge.hotKeyID
                else {
                    return OSStatus(eventNotHandledErr)
                }
                let bridge = Unmanaged<FloatingBoardGlobalHotKeyBridge>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    bridge.onTrigger?()
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &eventHandlerRef
        )
        guard handlerStatus == noErr else {
            unregister()
            return
        }
        let keyID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.hotKeyID)
        let regStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_P),
            UInt32(optionKey | cmdKey),
            keyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if regStatus != noErr {
            unregister()
        }
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        onTrigger = nil
    }

    deinit {
        unregister()
    }
}

enum FloatingBoardDockEdge: String, Equatable {
    case left
    case right
}

// MARK: - Native Floating Always-On-Top Reference Panel (PureRef 2.0 Mode)

final class FloatingMoodboardPanel: NSPanel {
    var allowKeyFocus: Bool = true
    var allowOffscreenPlacement: Bool = false

    override var canBecomeKey: Bool { allowKeyFocus }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        allowOffscreenPlacement ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }
}

@MainActor
final class FloatingMoodboardController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = FloatingMoodboardController()

    private static let opacityDefaultsKey = "trove.floatingMoodboard.opacity"
    private static let frameDefaultsKey = "trove.floatingMoodboard.frame"
    private static let edgeSnapDefaultsKey = "trove.moodboard.floatingEdgeSnap"
    private static let globalHotKeyDefaultsKey = "trove.moodboard.floatingGlobalUnlockHotKey"

    private struct FloatingUndoEntry {
        let boardId: String
        let label: String
        let items: [MoodboardNode]
    }

    @Published private(set) var isVisible: Bool = false
    @Published var opacity: Double {
        didSet {
            let clamped = min(1.0, max(0.30, opacity))
            if abs(clamped - opacity) > 0.0001 {
                opacity = clamped
                return
            }
            panel?.alphaValue = CGFloat(clamped)
            if boundAppState?.shouldPersistUserPreferences ?? true {
                UserDefaults.standard.set(clamped, forKey: Self.opacityDefaultsKey)
            }
        }
    }
    @Published var isAlwaysOnTop: Bool = true {
        didSet {
            applyPanelBehavior()
        }
    }
    @Published var isClickThroughLocked: Bool = false {
        didSet {
            applyPanelBehavior()
            syncGlobalUnlockHotKeyRegistration()
        }
    }
    @Published var isGrayscaleCheck: Bool = false
    @Published var isFlippedHorizontally: Bool = false
    @Published var isEdgeSnapEnabled: Bool {
        didSet {
            if boundAppState?.shouldPersistUserPreferences ?? true {
                UserDefaults.standard.set(isEdgeSnapEnabled, forKey: Self.edgeSnapDefaultsKey)
            }
        }
    }
    @Published var isGlobalUnlockHotKeyEnabled: Bool {
        didSet {
            if boundAppState?.shouldPersistUserPreferences ?? true {
                UserDefaults.standard.set(isGlobalUnlockHotKeyEnabled, forKey: Self.globalHotKeyDefaultsKey)
            }
            syncGlobalUnlockHotKeyRegistration()
        }
    }
    @Published private(set) var dockedEdge: FloatingBoardDockEdge? = nil
    @Published private(set) var canUndo: Bool = false
    @Published private(set) var canRedo: Bool = false
    @Published var selectedBoardId: String? = nil
    @Published var isDropTargeted: Bool = false

    private(set) weak var boundAppState: AppState?
    private(set) var panel: FloatingMoodboardPanel?
    var dropPointToCanvasLogical: ((CGPoint) -> CGPoint)?

    private var undoStack: [FloatingUndoEntry] = []
    private var redoStack: [FloatingUndoEntry] = []
    private var preDockFrame: NSRect? = nil
    private var isApplyingMagneticFrame: Bool = false
    private var edgeSnapTask: Task<Void, Never>? = nil
    private let globalHotKeyBridge = FloatingBoardGlobalHotKeyBridge()
    private nonisolated(unsafe) var localKeyMonitor: Any? = nil

    override init() {
        let saved = UserDefaults.standard.double(forKey: Self.opacityDefaultsKey)
        self.opacity = (saved >= 0.30 && saved <= 1.0) ? saved : 0.94
        if UserDefaults.standard.object(forKey: Self.edgeSnapDefaultsKey) == nil {
            self.isEdgeSnapEnabled = true
        } else {
            self.isEdgeSnapEnabled = UserDefaults.standard.bool(forKey: Self.edgeSnapDefaultsKey)
        }
        self.isGlobalUnlockHotKeyEnabled = UserDefaults.standard.bool(forKey: Self.globalHotKeyDefaultsKey)
        super.init()
    }

    /// Creates or focuses the floating PureRef-lite moodboard `NSPanel`.
    /// Pass `offscreenForTest: true` in headless `.prohibited` verification probes to safely exercise
    /// full panel creation, level/behavior/opacity/click-through attributes, and teardown with zero screen flash.
    @discardableResult
    func show(
        appState: AppState,
        boardId: String? = nil,
        offscreenForTest: Bool = false
    ) -> FloatingMoodboardPanel? {
        if appState.extendedMeta.doc.moodboards.isEmpty && appState.isWritable {
            let def = appState.extendedMeta.ensureDefaultMoodboard()
            appState.activeMoodboardId = def.id
        }
        let targetBoardId = boardId
            ?? appState.activeMoodboardId
            ?? appState.extendedMeta.doc.moodboards.first?.id
        self.selectedBoardId = targetBoardId

        let needsRebuild = (panel == nil) || (boundAppState !== appState)
        self.boundAppState = appState

        if needsRebuild {
            teardownPanel()
            let initialRect: NSRect
            if offscreenForTest {
                initialRect = NSRect(x: -20000, y: -20000, width: 520, height: 380)
            } else if let savedRect = loadPersistedFrame() {
                initialRect = savedRect
            } else if let screenFrame = NSScreen.main?.visibleFrame {
                let w: CGFloat = min(620, max(440, screenFrame.width * 0.36))
                let h: CGFloat = min(480, max(340, screenFrame.height * 0.44))
                initialRect = NSRect(
                    x: screenFrame.maxX - w - 36,
                    y: screenFrame.maxY - h - 56,
                    width: w,
                    height: h
                )
            } else {
                initialRect = NSRect(x: 180, y: 180, width: 560, height: 420)
            }

            let p = FloatingMoodboardPanel(
                contentRect: initialRect,
                styleMask: [.borderless, .resizable, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.allowOffscreenPlacement = offscreenForTest
            p.title = TroveL10n.t("floating_mb.window_title", fallback: "Trove 悬浮参考板")
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.isReleasedWhenClosed = false
            p.hidesOnDeactivate = false
            p.minSize = NSSize(width: 300, height: 220)
            p.delegate = self

            let container = FloatingMoodboardDropContainerView(
                frame: NSRect(origin: .zero, size: initialRect.size),
                controller: self
            )
            container.autoresizingMask = [.width, .height]

            let hosting = NSHostingView(
                rootView: FloatingMoodboardContentView(appState: appState, controller: self)
            )
            hosting.frame = container.bounds
            hosting.autoresizingMask = [.width, .height]
            container.addSubview(hosting)

            p.contentView = container
            self.panel = p
            applyPanelBehavior()
            if offscreenForTest {
                p.setFrame(initialRect, display: false)
                container.layoutSubtreeIfNeeded()
                hosting.layoutSubtreeIfNeeded()
            }
        } else {
            applyPanelBehavior()
        }

        if let p = panel {
            if !offscreenForTest {
                p.orderFrontRegardless()
                installLocalKeyMonitorIfNeeded()
            }
            isVisible = true
            syncGlobalUnlockHotKeyRegistration()
        }
        return panel
    }

    func toggle(appState: AppState, boardId: String? = nil) {
        if isVisible {
            // Rescue path: if click-through is locked, first unlock so ⌥⌘P never traps the user.
            if isClickThroughLocked {
                isClickThroughLocked = false
                appState.showToast(
                    TroveL10n.t("floating_mb.toast.unlocked_click_through", fallback: "已解除悬浮参考板锁定穿透")
                )
                return
            }
            if dockedEdge != nil {
                undockFromEdge()
                return
            }
            close()
        } else {
            _ = show(appState: appState, boardId: boardId)
        }
    }

    func setOpacity(_ value: Double) {
        opacity = min(1.0, max(0.30, value))
    }

    func setAlwaysOnTop(_ enabled: Bool) {
        isAlwaysOnTop = enabled
    }

    func setClickThroughLocked(_ locked: Bool) {
        isClickThroughLocked = locked
    }

    // MARK: - Independent Floating Board Undo / Redo (PureRef 2.0)

    func pushUndoSnapshot(boardId: String, label: String) {
        guard let appState = boundAppState,
              let board = appState.extendedMeta.doc.moodboards.first(where: { $0.id == boardId })
        else { return }
        undoStack.append(FloatingUndoEntry(boardId: boardId, label: label, items: board.items))
        if undoStack.count > 40 {
            undoStack.removeFirst(undoStack.count - 40)
        }
        redoStack.removeAll()
        syncUndoAvailability()
    }

    func performUndo() {
        guard let appState = boundAppState, let entry = undoStack.popLast() else { return }
        guard appState.isWritable else {
            undoStack.append(entry)
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard var current = appState.extendedMeta.doc.moodboards.first(where: { $0.id == entry.boardId }) else {
            syncUndoAvailability()
            return
        }
        redoStack.append(FloatingUndoEntry(boardId: entry.boardId, label: entry.label, items: current.items))
        current.items = entry.items
        _ = appState.extendedMeta.upsertMoodboard(current)
        syncUndoAvailability()
        appState.showToast(TroveL10n.f("moodboard.undo.toast_undone", fallback: "已撤销：%@", entry.label))
    }

    func performRedo() {
        guard let appState = boundAppState, let entry = redoStack.popLast() else { return }
        guard appState.isWritable else {
            redoStack.append(entry)
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard var current = appState.extendedMeta.doc.moodboards.first(where: { $0.id == entry.boardId }) else {
            syncUndoAvailability()
            return
        }
        undoStack.append(FloatingUndoEntry(boardId: entry.boardId, label: entry.label, items: current.items))
        current.items = entry.items
        _ = appState.extendedMeta.upsertMoodboard(current)
        syncUndoAvailability()
        appState.showToast(TroveL10n.f("moodboard.undo.toast_redone", fallback: "已重做：%@", entry.label))
    }

    private func syncUndoAvailability() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    // MARK: - Magnetic Screen-Edge Snap & Dock Collapse (PureRef 2.0)

    func dockToNearestEdge() {
        guard let p = panel, !p.allowOffscreenPlacement, dockedEdge == nil else { return }
        let screen = p.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let frame = p.frame
        preDockFrame = frame
        let distLeft = abs(frame.minX - visible.minX)
        let distRight = abs(visible.maxX - frame.maxX)
        let edge: FloatingBoardDockEdge = (distLeft <= distRight) ? .left : .right
        let tabW: CGFloat = 26.0
        let tabH: CGFloat = min(220.0, max(124.0, frame.height * 0.55))
        let tabY = min(max(frame.midY - tabH * 0.5, visible.minY + 24.0), visible.maxY - tabH - 24.0)
        let tabX = (edge == .left) ? visible.minX : (visible.maxX - tabW)

        dockedEdge = edge
        isApplyingMagneticFrame = true
        p.minSize = NSSize(width: tabW, height: 100)
        p.setFrame(NSRect(x: tabX, y: tabY, width: tabW, height: tabH), display: true, animate: true)
        isApplyingMagneticFrame = false
    }

    func undockFromEdge() {
        guard let p = panel, dockedEdge != nil else { return }
        let target = preDockFrame ?? loadPersistedFrame() ?? NSRect(x: 180, y: 180, width: 560, height: 420)
        dockedEdge = nil
        preDockFrame = nil
        isApplyingMagneticFrame = true
        p.minSize = NSSize(width: 300, height: 220)
        p.setFrame(target, display: true, animate: true)
        isApplyingMagneticFrame = false
    }

    private func scheduleEdgeMagneticSnap(for p: FloatingMoodboardPanel) {
        guard isEdgeSnapEnabled,
              dockedEdge == nil,
              !isApplyingMagneticFrame,
              !p.allowOffscreenPlacement
        else { return }
        edgeSnapTask?.cancel()
        edgeSnapTask = Task { @MainActor [weak self, weak p] in
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled,
                  let self,
                  let p,
                  self.panel === p,
                  self.isEdgeSnapEnabled,
                  self.dockedEdge == nil,
                  NSEvent.pressedMouseButtons == 0
            else { return }
            let screen = p.screen ?? NSScreen.main ?? NSScreen.screens.first
            guard let visible = screen?.visibleFrame else { return }
            var frame = p.frame
            let snapThreshold: CGFloat = 24.0
            var snapped = false
            if abs(frame.minX - visible.minX) <= snapThreshold && frame.minX != visible.minX {
                frame.origin.x = visible.minX
                snapped = true
            } else if abs(visible.maxX - frame.maxX) <= snapThreshold && frame.maxX != visible.maxX {
                frame.origin.x = visible.maxX - frame.width
                snapped = true
            }
            if abs(visible.maxY - frame.maxY) <= snapThreshold && frame.maxY != visible.maxY {
                frame.origin.y = visible.maxY - frame.height
                snapped = true
            } else if abs(frame.minY - visible.minY) <= snapThreshold && frame.minY != visible.minY {
                frame.origin.y = visible.minY
                snapped = true
            }
            if snapped {
                self.isApplyingMagneticFrame = true
                p.setFrame(frame, display: true, animate: true)
                self.isApplyingMagneticFrame = false
                self.persistPanelFrame(p)
            }
        }
    }

    // MARK: - Optional Carbon Global HotKey & Local Panel Hotkeys

    private func syncGlobalUnlockHotKeyRegistration() {
        let shouldRegister = isGlobalUnlockHotKeyEnabled
            && isClickThroughLocked
            && isVisible
            && !(panel?.allowOffscreenPlacement ?? true)
        if shouldRegister {
            globalHotKeyBridge.registerOptionCommandP { [weak self] in
                Task { @MainActor in
                    guard let self, self.isVisible, self.isClickThroughLocked else { return }
                    self.isClickThroughLocked = false
                    self.boundAppState?.showToast(
                        TroveL10n.t("floating_mb.toast.unlocked_click_through", fallback: "已解除悬浮参考板锁定穿透")
                    )
                }
            }
        } else {
            globalHotKeyBridge.unregister()
        }
    }

    private func installLocalKeyMonitorIfNeeded() {
        guard localKeyMonitor == nil else { return }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handlePanelKeyDown(event)
        }
    }

    private func removeLocalKeyMonitor() {
        if let token = localKeyMonitor {
            NSEvent.removeMonitor(token)
            localKeyMonitor = nil
        }
    }

    private func handlePanelKeyDown(_ event: NSEvent) -> NSEvent? {
        guard let p = panel,
              event.window === p,
              !isClickThroughLocked,
              dockedEdge == nil,
              !PrivacyVaultController.shared.isPrivacyShieldActive
        else {
            return event
        }
        if let fr = p.firstResponder, (fr is NSTextView || fr is NSTextField) {
            return event
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = (event.charactersIgnoringModifiers ?? "").lowercased()
        if mods == .command && chars == "z" {
            performUndo()
            return nil
        }
        if mods == [.command, .shift] && chars == "z" {
            performRedo()
            return nil
        }
        if mods.isEmpty && chars == "g" {
            isGrayscaleCheck.toggle()
            return nil
        }
        if mods.isEmpty && chars == "h" {
            isFlippedHorizontally.toggle()
            return nil
        }
        return event
    }

    func close() {
        edgeSnapTask?.cancel()
        edgeSnapTask = nil
        globalHotKeyBridge.unregister()
        removeLocalKeyMonitor()
        if dockedEdge != nil, let saved = preDockFrame, let p = panel {
            p.minSize = NSSize(width: 300, height: 220)
            p.setFrame(saved, display: false)
        }
        dockedEdge = nil
        preDockFrame = nil
        teardownPanel()
        isClickThroughLocked = false
        isDropTargeted = false
        isVisible = false
        dropPointToCanvasLogical = nil
        undoStack.removeAll()
        redoStack.removeAll()
        syncUndoAvailability()
        boundAppState = nil
    }

    func closeIfBound(to appState: AppState) {
        guard boundAppState === appState else { return }
        close()
    }

    func windowDidMove(_ notification: Notification) {
        if let p = panel, dockedEdge == nil {
            persistPanelFrame(p)
            scheduleEdgeMagneticSnap(for: p)
        }
    }

    func windowDidResize(_ notification: Notification) {
        if let p = panel, dockedEdge == nil {
            persistPanelFrame(p)
        }
    }

    func windowWillClose(_ notification: Notification) {
        edgeSnapTask?.cancel()
        edgeSnapTask = nil
        globalHotKeyBridge.unregister()
        removeLocalKeyMonitor()
        if let p = panel, dockedEdge == nil {
            persistPanelFrame(p)
        }
        dockedEdge = nil
        preDockFrame = nil
        isClickThroughLocked = false
        isDropTargeted = false
        isVisible = false
        dropPointToCanvasLogical = nil
        panel = nil
    }

    deinit {
        if let token = localKeyMonitor {
            NSEvent.removeMonitor(token)
        }
    }

    private func loadPersistedFrame() -> NSRect? {
        guard boundAppState?.shouldPersistUserPreferences ?? true,
              let raw = UserDefaults.standard.string(forKey: Self.frameDefaultsKey),
              !raw.isEmpty
        else { return nil }
        let saved = NSRectFromString(raw)
        guard saved.width >= 300, saved.height >= 220,
              saved.origin.x.isFinite, saved.origin.y.isFinite,
              saved.width.isFinite, saved.height.isFinite
        else { return nil }
        let targetScreen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(saved) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visible = targetScreen?.visibleFrame else { return saved }
        let w = min(saved.width, max(300, visible.width))
        let h = min(saved.height, max(220, visible.height))
        let x = min(max(saved.origin.x, visible.minX), max(visible.minX, visible.maxX - w))
        let y = min(max(saved.origin.y, visible.minY), max(visible.minY, visible.maxY - h))
        return NSRect(x: x, y: y, width: w, height: h)
    }

    private func persistPanelFrame(_ p: FloatingMoodboardPanel) {
        guard !p.allowOffscreenPlacement,
              boundAppState?.shouldPersistUserPreferences ?? true
        else { return }
        let frame = p.frame
        guard frame.width >= 300, frame.height >= 220 else { return }
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: Self.frameDefaultsKey)
    }

    private func applyPanelBehavior() {
        guard let p = panel else { return }
        p.level = isAlwaysOnTop ? .floating : .normal
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.alphaValue = CGFloat(min(1.0, max(0.30, opacity)))
        p.ignoresMouseEvents = isClickThroughLocked
        p.allowKeyFocus = !isClickThroughLocked
    }

    private func teardownPanel() {
        if let existing = panel {
            persistPanelFrame(existing)
            existing.delegate = nil
            existing.orderOut(nil)
            existing.contentView = nil
            existing.close()
        }
        panel = nil
    }

    // MARK: - Native AppKit Drag-and-Drop Pipeline

    static let itemIdPasteboardType = NSPasteboard.PasteboardType("com.trove.item-id")

    private func resolveActiveBoard(in appState: AppState) -> MoodboardDoc {
        let boards = appState.extendedMeta.doc.moodboards
        if let bid = selectedBoardId,
           let hit = boards.first(where: { $0.id == bid }) {
            return hit
        }
        if let aid = appState.activeMoodboardId,
           let hit = boards.first(where: { $0.id == aid }) {
            return hit
        }
        if appState.isWritable {
            let def = appState.extendedMeta.ensureDefaultMoodboard()
            appState.activeMoodboardId = def.id
            selectedBoardId = def.id
            return def
        }
        return boards.first ?? MoodboardDoc(
            id: "default",
            name: TroveL10n.t("moodboard.default_name", fallback: "默认情绪板"),
            items: []
        )
    }

    func canAcceptDrop(from pasteboard: NSPasteboard) -> Bool {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive,
              !isClickThroughLocked,
              let appState = boundAppState,
              appState.libHandle != nil else {
            return false
        }
        guard let types = pasteboard.types else { return false }
        return types.contains(Self.itemIdPasteboardType) || types.contains(.fileURL)
    }

    @discardableResult
    func handlePasteboardDrop(pasteboard: NSPasteboard, viewportLocation: CGPoint) -> Bool {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive,
              !isClickThroughLocked,
              let appState = boundAppState,
              let lib = appState.libHandle else {
            return false
        }

        let board = resolveActiveBoard(in: appState)
        let dropLogical = dropPointToCanvasLogical?(viewportLocation) ?? CGPoint(
            x: max(20.0, Double(viewportLocation.x) - 90.0),
            y: max(20.0, Double(viewportLocation.y) - 90.0)
        )

        var directItemIds: [String] = []
        var seenDirectIds = Set<String>()
        var fileURLs: [URL] = []

        if let pbItems = pasteboard.pasteboardItems {
            for pbItem in pbItems {
                var matchedItemId = false
                if let rawId = pbItem.string(forType: Self.itemIdPasteboardType)
                    ?? pbItem.data(forType: Self.itemIdPasteboardType).flatMap({ String(data: $0, encoding: .utf8) })
                {
                    let ids = rawId
                        .split(whereSeparator: \.isNewline)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    guard !ids.isEmpty, ids.allSatisfy({ appState.itemIndex(forItemId: $0) != nil }) else {
                        AssetDrop.reportIncomplete(in: appState)
                        return false
                    }
                    for iid in ids {
                        matchedItemId = true
                        if seenDirectIds.insert(iid).inserted {
                            directItemIds.append(iid)
                        }
                    }
                }
                if matchedItemId { continue }

                if let urlStr = pbItem.string(forType: .fileURL)
                    ?? pbItem.data(forType: .fileURL).flatMap({ String(data: $0, encoding: .utf8) }),
                   let url = URL(string: urlStr)
                {
                    if let apLocalId = ApplePhotosURI.localIdentifier(fromURL: url) {
                        let apId = ApplePhotosURI.deterministicAssetId(forLocalIdentifier: apLocalId)
                        if appState.itemIndex(forItemId: apId) != nil {
                            if seenDirectIds.insert(apId).inserted {
                                directItemIds.append(apId)
                            }
                            continue
                        }
                    }
                    if url.isFileURL {
                        fileURLs.append(url)
                    }
                }
            }
        }

        if directItemIds.isEmpty && fileURLs.isEmpty {
            if let urls = pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL] {
                for url in urls where url.isFileURL {
                    fileURLs.append(url)
                }
            }
        }

        guard !directItemIds.isEmpty || !fileURLs.isEmpty else {
            return false
        }

        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return false
        }

        guard !appState.containsLockedItems(directItemIds) else {
            appState.showLockedVaultBlockedToast()
            return false
        }
        var nextOffset = 0
        if !directItemIds.isEmpty {
            let undoLabel = TroveL10n.t("moodboard.undo.floating_drop", fallback: "悬浮板拖入素材")
            pushUndoSnapshot(boardId: board.id, label: undoLabel)
            NotificationCenter.default.post(
                name: .troveMoodboardWillMutateFromFloating,
                object: nil,
                userInfo: ["label": undoLabel]
            )
            for iid in directItemIds {
                let pt = CGPoint(
                    x: dropLogical.x + CGFloat(nextOffset) * 24.0,
                    y: dropLogical.y + CGFloat(nextOffset) * 24.0
                )
                _ = appState.addMoodboardItem(iid, boardId: board.id, at: pt)
                nextOffset += 1
            }
        }

        guard !fileURLs.isEmpty else {
            return true
        }

        let targetBoardId = board.id
        let startOffset = nextOffset
        let libPath = appState.libraryPath
        let isApplePhotos = appState.isApplePhotosLibrary
        let isInPlace = appState.isInPlaceLibrary

        Task { @MainActor in
            guard appState.libHandle === lib else { return }

            let resolution = await Self.resolveExistingLibraryItemIds(
                for: fileURLs,
                libraryPath: libPath,
                lib: lib
            )

            guard appState.libHandle === lib, self.boundAppState === appState, !self.isClickThroughLocked,
                  !appState.privacyVault.isPrivacyShieldActive, AssetDrop.validateResolution(resolution, in: appState),
                  appState.extendedMeta.destinationBoard(targetBoardId) != nil else { return }
            var placedOffset = startOffset
            if !resolution.matchedIds.isEmpty {
                let undoLabel = TroveL10n.t("moodboard.undo.floating_drop", fallback: "悬浮板拖入素材")
                self.pushUndoSnapshot(boardId: targetBoardId, label: undoLabel)
                NotificationCenter.default.post(
                    name: .troveMoodboardWillMutateFromFloating,
                    object: nil,
                    userInfo: ["label": undoLabel]
                )
            }
            for iid in resolution.matchedIds where !seenDirectIds.contains(iid) {
                let pt = CGPoint(
                    x: dropLogical.x + CGFloat(placedOffset) * 24.0,
                    y: dropLogical.y + CGFloat(placedOffset) * 24.0
                )
                _ = appState.addMoodboardItem(iid, boardId: targetBoardId, at: pt)
                placedOffset += 1
            }

            let externalURLs = resolution.externalURLs
            guard !externalURLs.isEmpty else { return }

            if isApplePhotos {
                appState.showToast(TroveL10n.t("moodboard.apple_photos_no_external", fallback: "Apple 照片实时挂载库不支持导入外部磁盘文件，请直接拖入当前库内素材"), severity: .warning)
                return
            }

            let summary: ImportJobSummary
            if isInPlace {
                summary = await appState.importExternalURLsIntoInPlace(
                    externalURLs,
                    targetFolderId: nil,
                    preserveFolderStructure: false,
                    reason: TroveL10n.t("moodboard.floating.drop_reason", fallback: "拖入悬浮参考板"),
                    showToastOnComplete: false
                )
            } else {
                summary = await appState.importController.importURLs(
                    externalURLs,
                    appState: appState,
                    preserveFolderStructure: false,
                    skipDuplicates: true,
                    showToastOnComplete: false
                )
            }
            guard appState.libHandle === lib, self.boundAppState === appState, !self.isClickThroughLocked,
                  !appState.privacyVault.isPrivacyShieldActive,
                  appState.extendedMeta.destinationBoard(targetBoardId) != nil else { return }
            if let error = summary.errors.first { appState.showToast(error, severity: .warning) }
            if !summary.importedIds.isEmpty {
                let undoLabel = TroveL10n.t("moodboard.undo.floating_import", fallback: "悬浮板导入外部素材")
                self.pushUndoSnapshot(boardId: targetBoardId, label: undoLabel)
                NotificationCenter.default.post(
                    name: .troveMoodboardWillMutateFromFloating,
                    object: nil,
                    userInfo: ["label": undoLabel]
                )
            }
            for iid in summary.importedIds {
                let pt = CGPoint(
                    x: dropLogical.x + CGFloat(placedOffset) * 24.0,
                    y: dropLogical.y + CGFloat(placedOffset) * 24.0
                )
                _ = appState.addMoodboardItem(iid, boardId: targetBoardId, at: pt)
                placedOffset += 1
            }
        }
        return true
    }

    nonisolated static func resolveExistingLibraryItemIds(
        for urls: [URL],
        libraryPath: String,
        lib: TroveLibraryHandle
    ) async -> (matchedIds: [String], externalURLs: [URL]) {
        await Task.detached(priority: .userInitiated) {
            var candidateInLib: [(url: URL, canon: String)] = []
            var externalURLs: [URL] = []

            for url in urls where url.isFileURL {
                let canon = ImportPipelineController.canonicalNormalizedPath(url)
                if !libraryPath.isEmpty && ImportPipelineController.isSameOrInsideLibrary(url, libraryPath: libraryPath) {
                    candidateInLib.append((url, canon))
                } else {
                    externalURLs.append(url)
                }
            }

            guard !candidateInLib.isEmpty else {
                return ([], externalURLs)
            }

            var remaining = Set(candidateInLib.map(\.canon))
            var byPath: [String: String] = [:]

            // Fast path: indexed stem query before any linear scan.
            for entry in candidateInLib where !remaining.isEmpty {
                let stem = entry.url.deletingPathExtension().lastPathComponent
                guard !stem.isEmpty, let qh = lib.runQueryV2(q: stem) else { continue }
                let cap = min(qh.total, 64)
                for pos in 0..<cap {
                    guard let idx = qh.itemIdx(at: pos) else { continue }
                    let origCanon = lib.originalPath(itemIdx: idx).map {
                        ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: $0))
                    }
                    let thumbCanon = lib.thumbPath(itemIdx: idx).map {
                        ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: $0))
                    }
                    let hit = origCanon.flatMap { remaining.contains($0) ? $0 : nil }
                        ?? thumbCanon.flatMap { remaining.contains($0) ? $0 : nil }
                    if let hit, let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                        remaining.remove(hit)
                        byPath[hit] = iid
                    }
                }
            }

            // Bounded fallback scan for items whose display name differs from filename stem.
            if !remaining.isEmpty {
                let count = min(lib.itemCount, 200_000)
                for i in stride(from: count - 1, through: 0, by: -1) {
                    if remaining.isEmpty { break }
                    let idx = UInt32(i)
                    let origCanon = lib.originalPath(itemIdx: idx).map {
                        ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: $0))
                    }
                    let thumbCanon = lib.thumbPath(itemIdx: idx).map {
                        ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: $0))
                    }
                    let hit = origCanon.flatMap { remaining.contains($0) ? $0 : nil }
                        ?? thumbCanon.flatMap { remaining.contains($0) ? $0 : nil }
                    if let hit, let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                        remaining.remove(hit)
                        byPath[hit] = iid
                    }
                }
            }

            // Resolve into input order, irrespective of index hits or fallback scan order.
            var seen = Set<String>()
            let matchedIds = candidateInLib.compactMap { byPath[$0.canon] }.filter { seen.insert($0).inserted }
            // The destination decides whether unmatched paths can be imported in place.
            if !remaining.isEmpty {
                for entry in candidateInLib where remaining.contains(entry.canon) {
                    externalURLs.append(entry.url)
                }
            }

            return (matchedIds, externalURLs)
        }.value
    }
}

// MARK: - AppKit Drop Container View (Direct NSPasteboard Support for Library & Finder Drags)

private final class FloatingMoodboardDropContainerView: NSView {
    private weak var controller: FloatingMoodboardController?

    init(frame frameRect: NSRect, controller: FloatingMoodboardController) {
        self.controller = controller
        super.init(frame: frameRect)
        registerForDraggedTypes([FloatingMoodboardController.itemIdPasteboardType, .fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func preferredOperation(for sender: NSDraggingInfo) -> NSDragOperation {
        let mask = sender.draggingSourceOperationMask
        if mask.contains(.copy) { return .copy }
        if mask.contains(.move) { return .move }
        return .generic
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let controller, controller.canAcceptDrop(from: sender.draggingPasteboard) else {
            return []
        }
        controller.isDropTargeted = true
        return preferredOperation(for: sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let controller, controller.canAcceptDrop(from: sender.draggingPasteboard) else {
            return []
        }
        controller.isDropTargeted = true
        return preferredOperation(for: sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        controller?.isDropTargeted = false
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        controller?.isDropTargeted = false
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        controller?.canAcceptDrop(from: sender.draggingPasteboard) ?? false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let controller else { return false }
        controller.isDropTargeted = false
        let local = convert(sender.draggingLocation, from: nil)
        let topLeftPoint = CGPoint(x: local.x, y: bounds.height - local.y)
        return controller.handlePasteboardDrop(
            pasteboard: sender.draggingPasteboard,
            viewportLocation: topLeftPoint
        )
    }
}

// MARK: - Window Drag Handle (Allows Moving Borderless Panel Immediately Without Fighting Canvas Pan)

private struct FloatingPanelDragHandle: NSViewRepresentable {
    private final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            true
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            NSCursor.closedHand.push()
            defer { NSCursor.pop() }
            window?.performDrag(with: event)
        }
    }

    func makeNSView(context: Context) -> NSView {
        DragView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - Floating PureRef-Lite Moodboard View

private struct FloatingMoodboardContentView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var controller: FloatingMoodboardController
    @ObservedObject private var privacyVault = PrivacyVaultController.shared

    @ViewState private var canvasOffset: CGSize = .zero
    @ViewState private var dragStartOffset: CGSize = .zero
    @ViewState private var canvasScale: CGFloat = 0.85
    @ViewState private var settledCanvasScale: CGFloat = 0.85
    @ViewState private var scaleBase: CGFloat = 0.85
    @ViewState private var pinchStartOffset: CGSize? = nil
    @ViewState private var floatingViewportSize: CGSize = CGSize(width: 480, height: 360)
    @ViewState private var scrollMonitorBox = FloatingMoodboardScrollMonitorBox()
    @ViewState private var isHoveringPanel: Bool = false

    private static let headerBarHeight: CGFloat = 36

    private struct BoardCacheKey: Equatable {
        let boardId: String
        let itemCount: Int
        let metaRevision: UInt64
        let libraryPath: String?
        let layoutRevision: UInt64
        let libRev: UInt64
        let vaultStateRevision: UInt64
    }
    @ViewState private var cachedSortedNodes: [MoodboardNode] = []
    @ViewState private var cachedImagePaths: [String: MoodboardResolvedImagePaths] = [:]
    @ViewState private var cachedPathsLibKey: String = ""
    @ViewState private var cachedBoardKey: BoardCacheKey? = nil

    private var activeBoard: MoodboardDoc {
        let boards = appState.extendedMeta.doc.moodboards
        if let bid = controller.selectedBoardId,
           let hit = boards.first(where: { $0.id == bid }) {
            return hit
        }
        if let aid = appState.activeMoodboardId,
           let hit = boards.first(where: { $0.id == aid }) {
            return hit
        }
        return boards.first ?? MoodboardDoc(
            id: "default",
            name: TroveL10n.t("moodboard.default_name", fallback: "默认情绪板"),
            items: []
        )
    }

    var body: some View {
        let board = activeBoard
        let boardCacheKey = BoardCacheKey(
            boardId: board.id,
            itemCount: board.items.count,
            metaRevision: appState.extendedMeta.revision,
            libraryPath: appState.libraryPath,
            layoutRevision: appState.layoutRevision,
            libRev: appState.libHandle?.rev ?? 0,
            vaultStateRevision: privacyVault.stateRevision
        )
        let allSortedNodes = (cachedBoardKey == boardCacheKey)
            ? cachedSortedNodes
            : MoodboardNodeCacheBuilder.sortedNodes(for: board)
        let hasLockedVault = !privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        ).isEmpty
        let sortedNodes: [MoodboardNode] = hasLockedVault
            ? allSortedNodes.filter { !appState.isItemHiddenInLockedVault(itemId: $0.itemId) }
            : allSortedNodes
        let hiddenVaultNodeCount = allSortedNodes.count - sortedNodes.count
        let isWritable = appState.isWritable
        let readOnlyReason = appState.readOnlyReasonMessage

        ZStack(alignment: .top) {
            if let edge = controller.dockedEdge {
                dockedEdgePullTab(edge: edge, board: board)
            } else {
                VStack(spacing: 0) {
                    // Dedicated full-width draggable header bar with explicit grip handle
                    if !controller.isClickThroughLocked {
                        floatingToolbar(board: board)
                            .frame(height: Self.headerBarHeight)
                            .opacity(isHoveringPanel || board.items.isEmpty ? 1.0 : 0.88)
                            .troveMotion(.easeOut(duration: 0.16), value: isHoveringPanel)
                    }

                    // Canvas backdrop + pan/zoom surface
                    GeometryReader { geo in
                        ZStack(alignment: .topLeading) {
                            Rectangle()
                                .fill(Color.clear)
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: 2, coordinateSpace: .named(MoodboardCoordinateSpace.floatingViewport))
                                        .onChanged { val in
                                            canvasOffset = CGSize(
                                                width: dragStartOffset.width + val.translation.width,
                                                height: dragStartOffset.height + val.translation.height
                                            )
                                        }
                                        .onEnded { val in
                                            let finalOffset = CGSize(
                                                width: dragStartOffset.width + val.translation.width,
                                                height: dragStartOffset.height + val.translation.height
                                            )
                                            canvasOffset = finalOffset
                                            dragStartOffset = finalOffset
                                        }
                                )

                            if sortedNodes.isEmpty {
                                VStack(spacing: 8) {
                                    Image(systemName: hiddenVaultNodeCount > 0 ? "lock.shield" : "pin.circle")
                                        .font(.system(size: 28))
                                        .foregroundStyle(.white.opacity(0.75))
                                    Text(
                                        hiddenVaultNodeCount > 0
                                            ? TroveL10n.f("floating_mb.empty.hidden_vault_fmt", fallback: "已隐藏 %lld 项私密空间素材", hiddenVaultNodeCount)
                                            : TroveL10n.t("floating_mb.empty.title", fallback: "拖入素材或点按主界面「加入情绪板」")
                                    )
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(.white.opacity(0.88))
                                    Text(
                                        hiddenVaultNodeCount > 0
                                            ? TroveL10n.t("floating_mb.empty.hidden_vault_desc", fallback: "解锁私密空间后自动恢复显示")
                                            : TroveL10n.t("floating_mb.empty.desc", fallback: "拖拽顶栏移动窗口 · 画布自由平移缩放 · 与主画板实时同步")
                                    )
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.75))
                                }
                                .frame(width: geo.size.width, height: geo.size.height)
                                .allowsHitTesting(false)
                            } else {
                                ZStack(alignment: .topLeading) {
                                    ForEach(sortedNodes) { node in
                                        MoodboardNodeCardView(
                                            boardId: board.id,
                                            node: node,
                                            resolutionScale: settledCanvasScale,
                                            resolvedPaths: cachedImagePaths[node.itemId],
                                            isWritable: isWritable,
                                            readOnlyReason: readOnlyReason,
                                            allowLightboxButton: false,
                                            dragCoordinateSpaceName: MoodboardCoordinateSpace.floatingViewport,
                                            liveScaleProvider: { canvasScale },
                                            onBringToFront: {
                                                let undoLabel = TroveL10n.t("moodboard.undo.bring_front", fallback: "置于顶层")
                                                controller.pushUndoSnapshot(boardId: board.id, label: undoLabel)
                                                NotificationCenter.default.post(
                                                    name: .troveMoodboardWillMutateFromFloating,
                                                    object: nil,
                                                    userInfo: ["label": undoLabel]
                                                )
                                                _ = appState.bringMoodboardNodeToFront(boardId: board.id, nodeId: node.id)
                                            },
                                            onCommitPosition: { newX, newY in
                                                commitNodePosition(boardId: board.id, nodeId: node.id, x: newX, y: newY)
                                            },
                                            onResizeCommit: { newW, newH in
                                                let undoLabel = TroveL10n.t("moodboard.undo.resize", fallback: "调整大小")
                                                controller.pushUndoSnapshot(boardId: board.id, label: undoLabel)
                                                NotificationCenter.default.post(
                                                    name: .troveMoodboardWillMutateFromFloating,
                                                    object: nil,
                                                    userInfo: ["label": undoLabel]
                                                )
                                                _ = appState.resizeMoodboardNode(
                                                    boardId: board.id,
                                                    nodeId: node.id,
                                                    width: newW,
                                                    height: newH
                                                )
                                            },
                                            onSaveNote: { note in
                                                let undoLabel = TroveL10n.t("moodboard.undo.edit_note", fallback: "编辑节点备注")
                                                controller.pushUndoSnapshot(boardId: board.id, label: undoLabel)
                                                NotificationCenter.default.post(
                                                    name: .troveMoodboardWillMutateFromFloating,
                                                    object: nil,
                                                    userInfo: ["label": undoLabel]
                                                )
                                                _ = appState.setMoodboardNodeNote(boardId: board.id, nodeId: node.id, note: note)
                                            },
                                            onRemove: {
                                                removeNode(boardId: board.id, nodeId: node.id)
                                            },
                                            onOpenLightbox: {
                                                if let idx = appState.itemIndex(forItemId: node.itemId) {
                                                    appState.openLightbox(itemIdx: idx)
                                                }
                                            },
                                            onJumpBackToBook: {
                                                MoodboardPageExcerptService.jumpBackToBook(node: node, appState: appState)
                                            },
                                            onShowReadOnlyToast: {
                                                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                                            }
                                        )
                                        .equatable()
                                    }
                                }
                                .scaleEffect(canvasScale, anchor: .topLeading)
                                .offset(canvasOffset)
                                .scaleEffect(
                                    x: controller.isFlippedHorizontally ? -1.0 : 1.0,
                                    y: 1.0,
                                    anchor: .center
                                )
                                .saturation(controller.isGrayscaleCheck ? 0.0 : 1.0)
                            }
                        }
                        .coordinateSpace(name: MoodboardCoordinateSpace.floatingViewport)
                        .troveMagnifyGesture(
                            simultaneous: true,
                            onChanged: { mag in
                                if pinchStartOffset == nil {
                                    pinchStartOffset = canvasOffset
                                    scaleBase = canvasScale
                                }
                                let startScale = max(0.20, scaleBase)
                                let startOffset = pinchStartOffset ?? canvasOffset
                                let nextScale = min(4.0, max(0.20, startScale * mag))
                                let ratio = nextScale / startScale
                                let pivot = currentFloatingPivot(in: geo.size)
                                canvasScale = nextScale
                                canvasOffset = CGSize(
                                    width: pivot.x - (pivot.x - startOffset.width) * ratio,
                                    height: pivot.y - (pivot.y - startOffset.height) * ratio
                                )
                            },
                            onEnded: { _ in
                                scaleBase = canvasScale
                                settledCanvasScale = canvasScale
                                dragStartOffset = canvasOffset
                                pinchStartOffset = nil
                            }
                        )
                        .onAppear {
                            if geo.size.width > 10 && geo.size.height > 10 {
                                floatingViewportSize = geo.size
                            }
                        }
                        .troveOnChange(of: geo.size) { _, nextSize in
                            if nextSize.width > 10 && nextSize.height > 10 {
                                floatingViewportSize = nextSize
                            }
                        }
                        .clipped()
                    }
                }
                .background(Color(nsColor: NSColor(srgbRed: 0.08, green: 0.085, blue: 0.095, alpha: 0.92)))

                if controller.isClickThroughLocked {
                    HStack(spacing: 6) {
                        Image(systemName: "hand.raised.slash.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        Text(
                            controller.isGlobalUnlockHotKeyEnabled
                                ? TroveL10n.t("floating_mb.v095.click_through.global_badge", fallback: "已锁定穿透 · 全局热键 ⌥⌘P 随时解锁")
                                : TroveL10n.t("floating_mb.click_through.badge", fallback: "已锁定穿透 · 按 ⌥⌘P 解锁")
                        )
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.92))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.72), in: Capsule())
                    .padding(.top, 8)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    controller.isDropTargeted
                        ? Color.accentColor
                        : (controller.isClickThroughLocked ? Color.orange.opacity(0.55) : Color.white.opacity(0.18)),
                    lineWidth: controller.isDropTargeted ? 2 : 1
                )
                .allowsHitTesting(false)
        )
        .overlay {
            if privacyVault.isPrivacyShieldActive {
                PrivacyShieldOverlayView {
                    privacyVault.deactivatePrivacyShield()
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .onAppear {
            refreshBoardCache(for: boardCacheKey, board: board)
            syncDropTransform()
            installFloatingScrollMonitor()
        }
        .onDisappear {
            scrollMonitorBox.detach()
        }
        .troveOnChange(of: boardCacheKey) { _, nextKey in
            refreshBoardCache(for: nextKey, board: activeBoard)
        }
        .troveOnChange(of: canvasOffset) { _, _ in
            syncDropTransform()
        }
        .troveOnChange(of: canvasScale) { _, _ in
            syncDropTransform()
        }
        .troveOnChange(of: controller.isClickThroughLocked) { _, _ in
            syncDropTransform()
        }
        .troveOnChange(of: appState.libraryPath) { _, _ in
            cachedImagePaths.removeAll()
            cachedPathsLibKey = ""
            cachedBoardKey = nil
        }
        .onHover { isHoveringPanel = $0 }
        .troveOnChange(of: appState.extendedMeta.doc.moodboards.map(\.id)) { _, ids in
            if let bid = controller.selectedBoardId, !ids.contains(bid) {
                controller.selectedBoardId = appState.activeMoodboardId ?? ids.first
            }
        }
    }

    private func syncDropTransform() {
        let offset = canvasOffset
        let scale = max(0.20, Double(canvasScale))
        let headerOffset = controller.isClickThroughLocked ? 0.0 : Double(Self.headerBarHeight)
        controller.dropPointToCanvasLogical = { viewportPt in
            let canvasY = max(0.0, Double(viewportPt.y) - headerOffset)
            return CGPoint(
                x: (Double(viewportPt.x) - Double(offset.width)) / scale - 90.0,
                y: (canvasY - Double(offset.height)) / scale - 90.0
            )
        }
    }

    /// Computes pointer-anchored pivot inside the floating canvas viewport (falls back to viewport center).
    private func currentFloatingPivot(in size: CGSize) -> CGPoint {
        if let panel = controller.panel {
            let screenPt = NSEvent.mouseLocation
            let winPt = panel.convertPoint(fromScreen: screenPt)
            let contentH = panel.contentView?.bounds.height ?? (size.height + (controller.isClickThroughLocked ? 0 : Self.headerBarHeight))
            let headerH = controller.isClickThroughLocked ? 0 : Self.headerBarHeight
            let flippedY = contentH - winPt.y - headerH
            if winPt.x >= 0 && winPt.x <= size.width && flippedY >= 0 && flippedY <= size.height {
                return CGPoint(x: winPt.x, y: flippedY)
            }
        }
        return CGPoint(x: size.width * 0.5, y: size.height * 0.5)
    }

    private func installFloatingScrollMonitor() {
        scrollMonitorBox.detach()
        scrollMonitorBox.token = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            if PrivacyVaultController.shared.isPrivacyShieldActive {
                return event
            }
            guard let panel = controller.panel,
                  event.window === panel,
                  controller.dockedEdge == nil,
                  !controller.isClickThroughLocked
            else {
                return event
            }
            let mods = event.modifierFlags.intersection([.command, .option, .control])
            guard mods == .command || mods == .option else { return event }
            let dy = Double(event.scrollingDeltaY)
            guard abs(dy) > 0.01 else { return event }
            let delta = max(-0.35, min(0.35, event.hasPreciseScrollingDeltas ? (dy * 0.008) : (dy * 0.08)))
            let factor = CGFloat(exp(delta))
            let oldScale = max(0.20, canvasScale)
            let nextScale = min(4.0, max(0.20, oldScale * factor))
            let ratio = nextScale / oldScale
            let pivot = currentFloatingPivot(in: floatingViewportSize)
            let nextOffset = CGSize(
                width: pivot.x - (pivot.x - canvasOffset.width) * ratio,
                height: pivot.y - (pivot.y - canvasOffset.height) * ratio
            )
            canvasScale = nextScale
            scaleBase = nextScale
            settledCanvasScale = nextScale
            canvasOffset = nextOffset
            dragStartOffset = nextOffset
            return nil
        }
    }

    private func dockedEdgePullTab(edge: FloatingBoardDockEdge, board: MoodboardDoc) -> some View {
        Button {
            controller.undockFromEdge()
        } label: {
            VStack(spacing: 8) {
                Image(systemName: edge == .left ? "chevron.right" : "chevron.left")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(0.92))
                Image(systemName: "pin.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("\(board.items.count)")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.78))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: NSColor(srgbRed: 0.08, green: 0.085, blue: 0.095, alpha: 0.94)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(TroveL10n.t("floating_mb.v095.dock.expand_help", fallback: "点按展开已磁吸收起的悬浮参考板"))
        .accessibilityLabel(TroveL10n.t("floating_mb.v095.dock.expand_a11y", fallback: "展开悬浮参考板"))
    }

    private func floatingToolbar(board: MoodboardDoc) -> some View {
        ZStack {
            // Full-bar native drag background so grabbing the grip OR any empty top-bar area moves the window immediately.
            FloatingPanelDragHandle()

            HStack(spacing: 6) {
                // Explicit tactile drag grip visual (non-hit-testing so the underlying DragView receives first-mouse immediately)
                HStack(spacing: 4) {
                    Image(systemName: "circle.grid.2x2.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.78))
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.10), in: Capsule())
                .allowsHitTesting(false)
                .accessibilityHidden(true)

                // Compact board switcher
                Menu {
                    ForEach(appState.extendedMeta.doc.moodboards) { b in
                        Button {
                            controller.selectedBoardId = b.id
                            appState.activeMoodboardId = b.id
                        } label: {
                            HStack {
                                Text("\(b.name) (\(b.items.count))")
                                if b.id == board.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(board.name)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Spacer(minLength: 4)

                // Independent Floating Board Undo / Redo
                Button {
                    controller.performUndo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(controller.canUndo ? Color.white.opacity(0.86) : Color.white.opacity(0.28))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!controller.canUndo)
                .help(TroveL10n.t("floating_mb.v095.undo_help", fallback: "撤销悬浮板操作 (⌘Z)"))
                .accessibilityLabel(TroveL10n.t("floating_mb.v095.undo_a11y", fallback: "撤销悬浮板操作"))

                Button {
                    controller.performRedo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(controller.canRedo ? Color.white.opacity(0.86) : Color.white.opacity(0.28))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!controller.canRedo)
                .help(TroveL10n.t("floating_mb.v095.redo_help", fallback: "重做悬浮板操作 (⇧⌘Z)"))
                .accessibilityLabel(TroveL10n.t("floating_mb.v095.redo_a11y", fallback: "重做悬浮板操作"))

                Divider()
                    .frame(height: 12)
                    .overlay(Color.white.opacity(0.22))

                // Grayscale Value Check (G)
                Button {
                    controller.isGrayscaleCheck.toggle()
                } label: {
                    Image(systemName: "circle.lefthalf.filled.inverse")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(controller.isGrayscaleCheck ? Color.accentColor : Color.white.opacity(0.78))
                        .frame(width: 24, height: 24)
                        .background(
                            controller.isGrayscaleCheck ? Color.accentColor.opacity(0.20) : Color.clear,
                            in: Circle()
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("floating_mb.v095.grayscale_help", fallback: "黑白明度检查 (G)"))
                .accessibilityLabel(TroveL10n.t("floating_mb.v095.grayscale_a11y", fallback: "切换黑白明度检查"))

                // Horizontal Mirror Flip (H)
                Button {
                    controller.isFlippedHorizontally.toggle()
                } label: {
                    Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(controller.isFlippedHorizontally ? Color.accentColor : Color.white.opacity(0.78))
                        .frame(width: 24, height: 24)
                        .background(
                            controller.isFlippedHorizontally ? Color.accentColor.opacity(0.20) : Color.clear,
                            in: Circle()
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("floating_mb.v095.flip_h_help", fallback: "水平镜像翻转参考画布 (H)"))
                .accessibilityLabel(TroveL10n.t("floating_mb.v095.flip_h_a11y", fallback: "切换水平镜像翻转"))

                // Opacity slider 30%–100%
                HStack(spacing: 3) {
                    Slider(value: $controller.opacity, in: 0.30...1.0)
                        .controlSize(.mini)
                        .frame(width: 56)
                    Text("\(Int((controller.opacity * 100).rounded()))%")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.78))
                        .frame(width: 28, alignment: .trailing)
                }
                .help(TroveL10n.t("floating_mb.opacity.help", fallback: "调整悬浮板透明度 (30%–100%)"))

                // Zoom reset
                Button {
                    troveWithAnimation(.easeOut(duration: 0.16)) {
                        canvasScale = 0.85
                        scaleBase = 0.85
                        settledCanvasScale = 0.85
                        canvasOffset = .zero
                        dragStartOffset = .zero
                    }
                } label: {
                    Text("\(Int((canvasScale * 100).rounded()))%")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.82))
                        .frame(minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("floating_mb.zoom_reset.help", fallback: "重置画布缩放与居中"))

                // Edge magnetic dock collapse
                Button {
                    controller.dockToNearestEdge()
                } label: {
                    Image(systemName: "arrow.right.to.line.compact")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.82))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("floating_mb.v095.dock_help", fallback: "磁吸收起至最近屏幕边缘"))
                .accessibilityLabel(TroveL10n.t("floating_mb.v095.dock_a11y", fallback: "磁吸收起至屏幕边缘"))

                // Always-on-top toggle
                let pinHelp = controller.isAlwaysOnTop
                    ? TroveL10n.t("floating_mb.pin.on_help", fallback: "已置顶（点按取消置顶）")
                    : TroveL10n.t("floating_mb.pin.off_help", fallback: "未置顶（点按置顶于所有窗口上方）")
                let pinA11y = controller.isAlwaysOnTop
                    ? TroveL10n.t("floating_mb.pin.on_a11y", fallback: "取消置顶悬浮参考板")
                    : TroveL10n.t("floating_mb.pin.off_a11y", fallback: "置顶悬浮参考板")
                Button {
                    controller.isAlwaysOnTop.toggle()
                } label: {
                    Image(systemName: controller.isAlwaysOnTop ? "pin.fill" : "pin.slash")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(controller.isAlwaysOnTop ? Color.accentColor : Color.white.opacity(0.78))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(pinHelp)
                .accessibilityLabel(pinA11y)

                // Click-through lock toggle
                Button {
                    controller.isClickThroughLocked = true
                    appState.showToast(
                        controller.isGlobalUnlockHotKeyEnabled
                            ? TroveL10n.t("floating_mb.v095.toast.locked_global", fallback: "参考板已锁定鼠标穿透，全局按 ⌥⌘P 可随时解锁")
                            : TroveL10n.t("floating_mb.toast.locked_click_through", fallback: "参考板已锁定鼠标穿透，按 ⌥⌘P 或从视图菜单解锁")
                    )
                } label: {
                    Image(systemName: "hand.raised.slash")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.82))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("floating_mb.click_through.help", fallback: "锁定鼠标穿透（可直接在下方绘图软件操作，按 ⌥⌘P 解锁）"))
                .accessibilityLabel(TroveL10n.t("floating_mb.click_through.a11y", fallback: "锁定鼠标穿透"))

                // PureRef 2.0 options menu (Magnetic Snap + Optional Carbon Global Unlock Hotkey)
                Menu {
                    Button {
                        controller.isEdgeSnapEnabled.toggle()
                    } label: {
                        Label(
                            TroveL10n.t("floating_mb.v095.opt.edge_snap", fallback: "拖拽贴边磁吸对齐"),
                            systemImage: controller.isEdgeSnapEnabled ? "checkmark" : "magnet"
                        )
                    }
                    Button {
                        controller.isGlobalUnlockHotKeyEnabled.toggle()
                    } label: {
                        Label(
                            TroveL10n.t("floating_mb.v095.opt.global_hotkey", fallback: "启用全局穿透解锁热键 (⌥⌘P)"),
                            systemImage: controller.isGlobalUnlockHotKeyEnabled ? "checkmark" : "keyboard"
                        )
                    }
                    Divider()
                    Button {
                        controller.isGrayscaleCheck = false
                        controller.isFlippedHorizontally = false
                    } label: {
                        Label(
                            TroveL10n.t("floating_mb.v095.opt.reset_checks", fallback: "重置明度与镜像检查"),
                            systemImage: "arrow.counterclockwise"
                        )
                    }
                    .disabled(!controller.isGrayscaleCheck && !controller.isFlippedHorizontally)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.82))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(TroveL10n.t("floating_mb.v095.opt.help", fallback: "悬浮参考板高级选项（边缘磁吸与全局解锁热键）"))
                .accessibilityLabel(TroveL10n.t("floating_mb.v095.opt.a11y", fallback: "悬浮参考板选项"))

                // Close button
                Button {
                    controller.close()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.82))
                        .frame(width: 24, height: 24)
                        .background(Color.white.opacity(0.10), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("floating_mb.close.help", fallback: "关闭悬浮参考板 (⌥⌘P)"))
                .accessibilityLabel(TroveL10n.t("floating_mb.close.a11y", fallback: "关闭悬浮参考板"))
            }
            .padding(.horizontal, 8)
        }
        .background(Color.black.opacity(0.55))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 0.5)
                .allowsHitTesting(false)
        }
        .help(TroveL10n.t("floating_mb.drag_bar.help", fallback: "按住拖拽柄或顶栏空白处拖拽移动悬浮参考板"))
    }

    private func refreshBoardCache(for key: BoardCacheKey, board: MoodboardDoc) {
        let sorted = MoodboardNodeCacheBuilder.sortedNodes(for: board)
        let hasLockedVault = !privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        ).isEmpty
        let visibleNodes = hasLockedVault
            ? sorted.filter { !appState.isItemHiddenInLockedVault(itemId: $0.itemId) }
            : sorted
        let libKey = "\(key.libraryPath ?? "")|\(key.layoutRevision)|\(key.libRev)|\(key.vaultStateRevision)"
        let existing = (libKey == cachedPathsLibKey) ? cachedImagePaths : [:]
        cachedSortedNodes = sorted
        cachedImagePaths = MoodboardNodeCacheBuilder.resolveImagePaths(
            for: visibleNodes,
            appState: appState,
            reusing: existing
        )
        cachedPathsLibKey = libKey
        cachedBoardKey = key
    }

    private func commitNodePosition(boardId: String, nodeId: String, x: Double, y: Double) {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard var board = appState.extendedMeta.doc.moodboards.first(where: { $0.id == boardId }),
              let idx = board.items.firstIndex(where: { $0.id == nodeId })
        else { return }
        guard board.items[idx].canMove else { return }
        let undoLabel = TroveL10n.t("moodboard.undo.move", fallback: "移动节点")
        controller.pushUndoSnapshot(boardId: boardId, label: undoLabel)
        NotificationCenter.default.post(
            name: .troveMoodboardWillMutateFromFloating,
            object: nil,
            userInfo: ["label": undoLabel]
        )
        let maxZ = (board.items.map(\.zIndex).max() ?? 0) + 1
        board.items[idx].x = x
        board.items[idx].y = y
        board.items[idx].zIndex = maxZ
        _ = appState.extendedMeta.upsertMoodboard(board)
    }

    private func removeNode(boardId: String, nodeId: String) {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard var board = appState.extendedMeta.doc.moodboards.first(where: { $0.id == boardId }) else { return }
        guard board.items.contains(where: { $0.id == nodeId && !$0.locked }) else { return }
        let undoLabel = TroveL10n.t("moodboard.undo.remove", fallback: "移除节点")
        controller.pushUndoSnapshot(boardId: boardId, label: undoLabel)
        NotificationCenter.default.post(
            name: .troveMoodboardWillMutateFromFloating,
            object: nil,
            userInfo: ["label": undoLabel]
        )
        board.items.removeAll { $0.id == nodeId }
        _ = appState.extendedMeta.upsertMoodboard(board)
    }
}

private final class FloatingMoodboardScrollMonitorBox {
    var token: Any?
    func detach() {
        if let t = token {
            NSEvent.removeMonitor(t)
            token = nil
        }
    }
    deinit {
        detach()
    }
}
