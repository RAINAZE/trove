import AppKit
import SwiftUI

// MARK: - Lightbox Native Context Menu Primitives

final class LightboxActionMenuItem: NSMenuItem {
    private let actionHandler: @MainActor () -> Void

    init(
        title: String,
        keyEquivalent: String = "",
        modifierMask: NSEvent.ModifierFlags = [],
        state: NSControl.StateValue = .off,
        isEnabled: Bool = true,
        toolTip: String? = nil,
        handler: @escaping @MainActor () -> Void
    ) {
        self.actionHandler = handler
        super.init(title: title, action: #selector(invokeAction), keyEquivalent: keyEquivalent)
        self.keyEquivalentModifierMask = modifierMask
        self.state = state
        self.isEnabled = isEnabled
        self.toolTip = toolTip
        self.target = self
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func invokeAction() {
        MainActor.assumeIsolated {
            actionHandler()
        }
    }
}

@MainActor
final class LightboxContextMenuBridge: NSObject, ObservableObject {
    var buildMenu: ((NSEvent, NSView) -> NSMenu?)?
    var onCloudDownload: (() -> Void)?
    var onCloudEvict: (() -> Void)?
    var onCloudResolveConflict: (() -> Void)?

    func clear() {
        buildMenu = nil
        onCloudDownload = nil
        onCloudEvict = nil
        onCloudResolveConflict = nil
    }

    @objc func handleCloudDownload() {
        onCloudDownload?()
    }

    @objc func handleCloudEvict() {
        onCloudEvict?()
    }

    @objc func handleCloudResolveConflict() {
        onCloudResolveConflict?()
    }
}

final class LightboxStageBackdropNSView: NSView {
    var onLeftClick: (() -> Void)?
    var contextMenuBuilder: ((NSEvent, NSView) -> NSMenu?)?

    override var acceptsFirstResponder: Bool { false }
    override var isOpaque: Bool { false }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuBuilder?(event, self)
    }

    override func rightMouseDown(with event: NSEvent) {
        super.rightMouseDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let coreMods = event.modifierFlags.intersection([.control, .command, .option, .shift])
        if coreMods == .control && event.clickCount == 1 {
            if let contextMenu = menu(for: event) {
                NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
            }
            return
        }
        onLeftClick?()
    }
}

struct LightboxStageBackdropView: NSViewRepresentable {
    let onLeftClick: () -> Void
    let contextMenuBuilder: (NSEvent, NSView) -> NSMenu?

    func makeNSView(context: Context) -> LightboxStageBackdropNSView {
        let view = LightboxStageBackdropNSView()
        view.onLeftClick = onLeftClick
        view.contextMenuBuilder = contextMenuBuilder
        return view
    }

    func updateNSView(_ nsView: LightboxStageBackdropNSView, context: Context) {
        nsView.onLeftClick = onLeftClick
        nsView.contextMenuBuilder = contextMenuBuilder
    }
}
