import AppKit
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shared QuickLook Presenter (Single DataSource/Delegate for Wall & List)

@MainActor
final class QuickLookPresenter: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookPresenter()

    private final class PreviewFileItem: NSObject, QLPreviewItem {
        let url: URL
        let title: String

        init(url: URL, title: String) {
            self.url = url
            self.title = title
        }

        var previewItemURL: URL? { url }
        var previewItemTitle: String? { title }
    }

    private weak var currentOwner: AnyObject?
    private var items: [PreviewFileItem] = []

    func toggle(owner: AnyObject, itemIndices: [UInt32], lib: TroveLibraryHandle) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if PrivacyVaultController.shared.isPrivacyShieldActive {
            if QLPreviewPanel.sharedPreviewPanelExists() && panel.isVisible {
                panel.orderOut(nil)
            }
            return
        }
        if QLPreviewPanel.sharedPreviewPanelExists() && panel.isVisible {
            panel.orderOut(nil)
            return
        }
        var mapped: [PreviewFileItem] = []
        mapped.reserveCapacity(itemIndices.count)
        for idx in itemIndices {
            if let path = lib.originalPath(itemIdx: idx) ?? lib.thumbPath(itemIdx: idx) {
                let url = URL(fileURLWithPath: path)
                mapped.append(PreviewFileItem(url: url, title: url.lastPathComponent))
            }
        }
        guard !mapped.isEmpty else { return }
        // Silence any active hover/ambient audio or wall hover video before QuickLook opens
        AudioHoverPreviewController.shared.stopImmediately()
        if AmbientAudioEngine.shared.isPlaying {
            AmbientAudioEngine.shared.pause()
        }
        NotificationCenter.default.post(name: Notification.Name("trove.stopWallHoverMedia"), object: nil)
        currentOwner = owner
        items = mapped
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.currentPreviewItemIndex = 0
        panel.makeKeyAndOrderFront(nil)
    }

    func detachIfOwner(_ owner: AnyObject) {
        guard currentOwner === owner else { return }
        currentOwner = nil
        items.removeAll()
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() {
            if panel.dataSource === self {
                panel.dataSource = nil
            }
            if panel.delegate === self {
                panel.delegate = nil
            }
            if panel.isVisible {
                panel.orderOut(nil)
            }
        }
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { items.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        MainActor.assumeIsolated { items[index] }
    }
}

// MARK: - Shared Liquid Glass Input, Control & Button Primitives

/// Borderless recessed Liquid Glass text field replacing legacy Aqua `.roundedBorder` boxes.
/// Uses a calm 1pt focus hairline instead of macOS's harsh blue exterior focus ring, and reserves a fixed
/// trailing slot for the clear button so typing/clearing never causes horizontal layout jitter.
struct TroveGlassTextField: View {
    let placeholder: String
    @Binding var text: String
    var leadingIcon: String? = nil
    var axis: Axis = .horizontal
    var lineLimit: ClosedRange<Int>? = nil
    var font: Font = .callout
    var showsClearButton: Bool = false
    var autoFocusOnAppear: Bool = false
    var isDisabled: Bool = false
    var darkStage: Bool = false
    var cornerRadius: CGFloat = TroveGlassTokens.controlRadius
    var paddingH: CGFloat = 9
    var paddingV: CGFloat = 5.5
    var accessibilityLabelText: String? = nil
    var onFocusChanged: ((Bool) -> Void)? = nil
    var onSubmit: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isFocused: Bool
    @ViewState private var isHovered: Bool = false

    private var useDarkStageInk: Bool {
        darkStage && colorScheme == .dark
    }

    private var fillColor: Color {
        if useDarkStageInk {
            return isFocused ? Color.white.opacity(0.14) : Color.white.opacity(isHovered ? 0.11 : 0.08)
        }
        if isFocused { return TroveGlassTokens.inputWellFocusedFill }
        return isHovered ? TroveGlassTokens.recessedWellHoverFill : TroveGlassTokens.inputWellFill
    }

    private var idleBorderColor: Color {
        if useDarkStageInk {
            return Color.white.opacity(isHovered ? 0.22 : 0.12)
        }
        return .clear
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        HStack(alignment: axis == .vertical ? .top : .center, spacing: 6) {
            if let leadingIcon {
                Image(systemName: leadingIcon)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isFocused ? Color.accentColor : Color.secondary)
                    .frame(width: 14, height: 14)
                    .padding(.top, axis == .vertical ? 2 : 0)
            }

            fieldCore
                .textFieldStyle(.plain)
                .font(font)
                .foregroundStyle(useDarkStageInk ? Color.white : Color.primary)
                .focused($isFocused)
                .disabled(isDisabled)
                .troveNoFocusRing()
                .onSubmit {
                    onSubmit?()
                }
                .troveOnChange(of: isFocused) { _, focused in
                    onFocusChanged?(focused)
                }

            if showsClearButton {
                // Fixed 24x24 slot prevents horizontal layout shift and meets >=24pt hit target floor.
                ZStack {
                    if !text.isEmpty && !isDisabled {
                        Button {
                            text = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.tertiary)
                                .frame(width: 24, height: 24)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("search.clear", fallback: "清空搜索"))
                        .accessibilityLabel(TroveL10n.t("search.clear", fallback: "清空搜索"))
                    }
                }
                .frame(width: 24, height: 24)
            }
        }
        .padding(.horizontal, paddingH)
        .padding(.vertical, paddingV)
        .background(fillColor, in: shape)
        .troveFocusHairline(isFocused: isFocused, cornerRadius: cornerRadius, idleBorder: idleBorderColor)
        .opacity(isDisabled ? 0.55 : 1.0)
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isFocused)
        .troveMotion(TroveMotion.hover, value: isHovered)
        .onAppear {
            if autoFocusOnAppear && !isDisabled {
                DispatchQueue.main.async {
                    isFocused = true
                }
            }
        }
    }

    @ViewBuilder
    private var fieldCoreBase: some View {
        if axis == .vertical {
            if let range = lineLimit {
                TextField(placeholder, text: $text, axis: .vertical).lineLimit(range)
            } else {
                TextField(placeholder, text: $text, axis: .vertical)
            }
        } else {
            TextField(placeholder, text: $text)
        }
    }

    @ViewBuilder
    private var fieldCore: some View {
        if let accessibilityLabelText {
            fieldCoreBase.accessibilityLabel(accessibilityLabelText)
        } else {
            fieldCoreBase
        }
    }
}

/// Borderless, focus-ring-free AppKit text input for the Top Bar Leading-Left Glass Search & Semantic Bar.
/// Reports `noIntrinsicMetric` width so parent toolbar width stays 100% deterministic with zero typing jitter,
/// and automatically responds to `Notification.Name.troveFocusSearchField` (Cmd+F) within its hosting window.
struct TroveBorderlessSearchInput: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var font: NSFont = .systemFont(ofSize: 13, weight: .regular)
    var accessibilityLabelText: String = "搜索素材"
    var onFocusChange: ((Bool) -> Void)? = nil
    var onSubmit: () -> Void
    var onEscape: (() -> Void)? = nil

    final class VerticallyCenteredTextFieldCell: NSTextFieldCell {
        private func centeredRect(forBounds rect: NSRect) -> NSRect {
            let base = super.drawingRect(forBounds: rect)
            let textHeight = ceil(super.cellSize(forBounds: NSRect(
                x: 0,
                y: 0,
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )).height)
            let delta = max(0, (base.height - textHeight) * 0.5)
            // Snap to half-point (1px @2x Retina) so text and caret sit on an exact pixel horizon.
            let offsetY = (delta * 2.0).rounded() / 2.0
            return NSRect(
                x: base.origin.x,
                y: base.origin.y + offsetY,
                width: base.width,
                height: min(base.height, textHeight)
            )
        }

        override func drawingRect(forBounds rect: NSRect) -> NSRect {
            centeredRect(forBounds: rect)
        }

        override func titleRect(forBounds rect: NSRect) -> NSRect {
            centeredRect(forBounds: rect)
        }

        override func edit(
            withFrame rect: NSRect,
            in controlView: NSView,
            editor textObj: NSText,
            delegate: Any?,
            event: NSEvent?
        ) {
            super.edit(
                withFrame: centeredRect(forBounds: rect),
                in: controlView,
                editor: textObj,
                delegate: delegate,
                event: event
            )
        }

        override func select(
            withFrame rect: NSRect,
            in controlView: NSView,
            editor textObj: NSText,
            delegate: Any?,
            start selStart: Int,
            length selLength: Int
        ) {
            super.select(
                withFrame: centeredRect(forBounds: rect),
                in: controlView,
                editor: textObj,
                delegate: delegate,
                start: selStart,
                length: selLength
            )
        }
    }

    final class BorderlessField: NSTextField {
        var onDidBecomeFirstResponder: (() -> Void)?
        var onWindowChanged: ((NSWindow?) -> Void)?
        var isExplicitFocusRequest: Bool = false

        override class var cellClass: AnyClass? {
            get { VerticallyCenteredTextFieldCell.self }
            set {}
        }

        override var intrinsicContentSize: NSSize {
            let base = super.intrinsicContentSize
            return NSSize(width: NSView.noIntrinsicMetric, height: ceil(base.height))
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                onWindowChanged?(nil)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChanged?(self.window)
        }

        override func becomeFirstResponder() -> Bool {
            if !isExplicitFocusRequest, let ev = NSApp.currentEvent {
                switch ev.type {
                case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
                    // Refuse unsolicited AppKit focus-bounce (e.g. closing a filter popover by clicking `排除`
                    // or clicking a control inside a popover) whenever the click did not target this search field.
                    guard ev.window === self.window else { return false }
                    let localPt = convert(ev.locationInWindow, from: nil)
                    if !bounds.insetBy(dx: -28, dy: -8).contains(localPt) {
                        return false
                    }
                case .keyDown:
                    // Esc dismissing a popover or sheet must never bounce focus into the toolbar search box.
                    if ev.keyCode == 53 {
                        return false
                    }
                default:
                    break
                }
            }
            let ok = super.becomeFirstResponder()
            if ok {
                onDidBecomeFirstResponder?()
            }
            return ok
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: TroveBorderlessSearchInput
        weak var field: BorderlessField?
        weak var observedWindow: NSWindow?
        nonisolated(unsafe) private var focusObserver: NSObjectProtocol?
        nonisolated(unsafe) private var windowCloseObserver: NSObjectProtocol?
        nonisolated(unsafe) private var firstResponderObservation: NSKeyValueObservation?
        var isSyncingFromSwiftUI = false
        var lastSyncedText: String
        private var isCurrentlyFocused = false

        init(parent: TroveBorderlessSearchInput) {
            self.parent = parent
            self.lastSyncedText = parent.text
            super.init()
            focusObserver = NotificationCenter.default.addObserver(
                forName: .troveFocusSearchField,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let targetWin = note.object as? NSWindow
                MainActor.assumeIsolated {
                    guard let self, let tf = self.field, let win = self.observedWindow else { return }
                    if let targetWin, targetWin !== win {
                        return
                    }
                    guard win.isKeyWindow || targetWin != nil else { return }
                    tf.isExplicitFocusRequest = true
                    defer { tf.isExplicitFocusRequest = false }
                    win.makeFirstResponder(tf)
                    tf.currentEditor()?.selectAll(nil)
                }
            }
        }

        func attach(to win: NSWindow?) {
            guard let win else {
                detachWindowObservers()
                notifyFocus(false)
                return
            }
            if observedWindow === win && firstResponderObservation != nil {
                return
            }
            detachWindowObservers()
            observedWindow = win
            windowCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.detachWindowObservers()
                    self?.notifyFocus(false)
                }
            }
            firstResponderObservation = win.observe(\.firstResponder, options: [.new]) { [weak self] observedWin, _ in
                MainActor.assumeIsolated {
                    guard let self, let tf = self.field else { return }
                    let fr = observedWin.firstResponder
                    let isSelfFocused = (fr === tf) || ((fr as? NSTextView)?.delegate as? NSTextField === tf)
                    if !isSelfFocused && self.isCurrentlyFocused {
                        self.notifyFocus(false)
                    }
                }
            }
        }

        func detachWindowObservers() {
            firstResponderObservation?.invalidate()
            firstResponderObservation = nil
            if let obs = windowCloseObserver {
                NotificationCenter.default.removeObserver(obs)
                windowCloseObserver = nil
            }
            observedWindow = nil
        }

        func notifyFocus(_ focused: Bool) {
            guard isCurrentlyFocused != focused else { return }
            isCurrentlyFocused = focused
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrentlyFocused == focused else { return }
                self.parent.onFocusChange?(focused)
            }
        }

        func detach() {
            if let obs = focusObserver {
                NotificationCenter.default.removeObserver(obs)
                focusObserver = nil
            }
            detachWindowObservers()
        }

        deinit {
            if let obs = focusObserver {
                NotificationCenter.default.removeObserver(obs)
            }
            if let obs = windowCloseObserver {
                NotificationCenter.default.removeObserver(obs)
            }
            firstResponderObservation?.invalidate()
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            notifyFocus(true)
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            if !isSyncingFromSwiftUI, let tf = field {
                let val = tf.stringValue
                if lastSyncedText != val {
                    lastSyncedText = val
                    if parent.text != val {
                        parent.text = val
                    }
                }
            }
            notifyFocus(false)
        }

        func controlTextDidChange(_ obj: Notification) {
            guard !isSyncingFromSwiftUI, let tf = obj.object as? NSTextField else { return }
            if let editor = tf.currentEditor() as? NSTextView, editor.hasMarkedText() {
                return
            }
            let val = tf.stringValue
            lastSyncedText = val
            if parent.text != val {
                parent.text = val
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                if let onEscape = parent.onEscape {
                    onEscape()
                } else if !parent.text.isEmpty {
                    parent.text = ""
                } else {
                    control.window?.makeFirstResponder(nil)
                }
                return true
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> BorderlessField {
        let tf = BorderlessField(string: text)
        tf.isBordered = false
        tf.isBezeled = false
        tf.drawsBackground = false
        tf.focusRingType = .none
        tf.usesSingleLineMode = true
        tf.lineBreakMode = .byTruncatingTail
        tf.font = font
        tf.textColor = .labelColor
        tf.placeholderString = placeholder
        tf.cell?.isScrollable = false
        tf.cell?.wraps = false
        tf.delegate = context.coordinator
        tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tf.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tf.setContentHuggingPriority(.defaultLow, for: .vertical)
        tf.setAccessibilityLabel(accessibilityLabelText)
        let coordinator = context.coordinator
        coordinator.field = tf
        coordinator.lastSyncedText = text
        tf.onWindowChanged = { [weak coordinator] win in
            coordinator?.attach(to: win)
        }
        tf.onDidBecomeFirstResponder = { [weak coordinator] in
            coordinator?.notifyFocus(true)
        }
        return tf
    }

    func updateNSView(_ nsView: BorderlessField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.field = nsView
        nsView.onWindowChanged = { [weak coordinator] win in
            coordinator?.attach(to: win)
        }
        nsView.onDidBecomeFirstResponder = { [weak coordinator] in
            coordinator?.notifyFocus(true)
        }
        if nsView.focusRingType != .none {
            nsView.focusRingType = .none
        }
        if nsView.font != font {
            nsView.font = font
        }
        if nsView.placeholderString != placeholder {
            nsView.placeholderString = placeholder
        }
        if nsView.accessibilityLabel() != accessibilityLabelText {
            nsView.setAccessibilityLabel(accessibilityLabelText)
        }
        let editor = nsView.currentEditor() as? NSTextView
        let hasMarkedText = editor?.hasMarkedText() ?? false
        let isExternalChange = (text != coordinator.lastSyncedText)

        if isExternalChange {
            coordinator.isSyncingFromSwiftUI = true
            defer { coordinator.isSyncingFromSwiftUI = false }
            if hasMarkedText {
                editor?.inputContext?.discardMarkedText()
                editor?.unmarkText()
            }
            nsView.stringValue = text
            coordinator.lastSyncedText = text
            if let activeEditor = nsView.currentEditor() {
                if activeEditor.string != text {
                    activeEditor.string = text
                }
                let endLoc = (text as NSString).length
                activeEditor.selectedRange = NSRange(location: endLoc, length: 0)
            }
        } else if editor == nil && !hasMarkedText && nsView.stringValue != text {
            coordinator.isSyncingFromSwiftUI = true
            defer { coordinator.isSyncingFromSwiftUI = false }
            nsView.stringValue = text
        }
    }

    static func dismantleNSView(_ nsView: BorderlessField, coordinator: Coordinator) {
        nsView.onWindowChanged = nil
        nsView.onDidBecomeFirstResponder = nil
        coordinator.detach()
    }
}

/// Restrained native-feel segmented picker (zero blue click outline, borderless recessed track, fast damped spring selection).
struct TroveGlassSegmentedControl<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String
    var symbol: ((Option) -> String?)? = nil
    var compact: Bool = true
    var darkStage: Bool = false
    var equalWidth: Bool = false
    var animationsEnabled: Bool = true

    @Namespace private var pillNS
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var hoveredId: Option.ID? = nil

    private var useDarkStageInk: Bool {
        darkStage && colorScheme == .dark
    }

    var body: some View {
        let containerShape = RoundedRectangle(cornerRadius: compact ? 7 : 8, style: .continuous)
        let innerShape = RoundedRectangle(cornerRadius: compact ? 5.5 : 6.5, style: .continuous)

        HStack(spacing: 2) {
            ForEach(options) { opt in
                let isSelected = selection == opt
                let isHovered = hoveredId == opt.id

                Button {
                    guard selection != opt else { return }
                    troveWithAnimation(
                        enabled: animationsEnabled,
                        reduceMotion: reduceMotion,
                        TroveMotion.selection
                    ) {
                        selection = opt
                    }
                } label: {
                    HStack(spacing: 4) {
                        if let sym = symbol?(opt) {
                            Image(systemName: sym)
                                .font(.system(size: compact ? 10.5 : 11.5, weight: .medium))
                        }
                        let labelText = title(opt)
                        if !labelText.isEmpty {
                            Text(labelText)
                                .font(.system(size: compact ? 11.5 : 12, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(
                        isSelected
                            ? (useDarkStageInk ? Color.white : Color.primary)
                            : (useDarkStageInk ? Color.white.opacity(0.70) : Color.secondary)
                    )
                    .padding(.horizontal, compact ? 8 : 10)
                    .padding(.vertical, compact ? 3.5 : 4.5)
                    .frame(maxWidth: equalWidth ? .infinity : nil)
                    .background {
                        if isSelected {
                            innerShape
                                .fill(useDarkStageInk ? Color.white.opacity(0.22) : TroveGlassTokens.segmentedActiveFill)
                                .shadow(color: .black.opacity(useDarkStageInk ? 0.18 : 0.06), radius: 1.5, y: 0.75)
                                .matchedGeometryEffect(id: "troveSegActive", in: pillNS)
                        } else if isHovered {
                            innerShape
                                .fill(useDarkStageInk ? TroveGlassTokens.darkStageSurfaceFill : TroveGlassTokens.rowHoverFill)
                        }
                    }
                    .overlay {
                        TroveControlOutline(radius: compact ? 5.5 : 6.5, selected: isSelected)
                    }
                    .contentShape(innerShape)
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    hoveredId = hovering ? opt.id : (hoveredId == opt.id ? nil : hoveredId)
                }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2.5)
        .background(
            useDarkStageInk ? Color.white.opacity(0.08) : TroveGlassTokens.inputWellFill,
            in: containerShape
        )
        .troveMotion(TroveMotion.hover, value: hoveredId, enabled: animationsEnabled)
    }
}

/// Fixed-slot icon button with crisp hover & press states (zero hover-jump, zero blue focus ring).
struct TroveGlassIconButton: View {
    let systemImage: String
    var size: CGFloat = 24
    var iconSize: CGFloat = 12
    var iconWeight: Font.Weight = .medium
    var cornerRadius: CGFloat = 6
    var isCircular: Bool = false
    var isActive: Bool = false
    var isDisabled: Bool = false
    var darkStage: Bool = false
    var activeTint: Color = .accentColor
    var enablePressScale: Bool = true
    var accessibilityTitle: String? = nil
    var helpText: String? = nil
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var isHovered: Bool = false

    private var useDarkStageInk: Bool {
        darkStage && colorScheme == .dark
    }

    @ViewBuilder
    private var icon: some View {
        let image = Image(systemName: systemImage)
        if let label = accessibilityTitle ?? helpText {
            image.accessibilityLabel(label)
        } else {
            image
        }
    }

    var body: some View {
        let hitSize = max(24, size)
        Button(action: action) {
            icon
                .font(.system(size: iconSize, weight: iconWeight))
                .foregroundStyle(foregroundColor)
                .frame(width: size, height: size)
                .background {
                    if isCircular {
                        Circle().fill(backgroundColor)
                    } else {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(backgroundColor)
                    }
                }
                .overlay {
                    TroveControlOutline(radius: isCircular ? size / 2 : cornerRadius, selected: isActive)
                }
                .frame(minWidth: hitSize, minHeight: hitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: enablePressScale && !darkStage))
        .help(helpText ?? accessibilityTitle ?? "")
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.42 : 1.0)
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered)
    }

    private var foregroundColor: Color {
        if isActive { return activeTint }
        if useDarkStageInk { return isHovered ? Color.white : Color.white.opacity(0.82) }
        return isHovered ? Color.primary : Color.secondary
    }

    private var backgroundColor: Color {
        if isDisabled { return .clear }
        if isActive {
            return activeTint.opacity(isHovered ? 0.22 : 0.14)
        }
        if isHovered {
            return useDarkStageInk ? TroveGlassTokens.darkStageHoverFill : TroveGlassTokens.rowHoverFill
        }
        return .clear
    }
}

enum TroveGlassPillButtonStyle: Sendable {
    case subtle
    case accent
    case destructive
    case darkStage
}

/// Compact Liquid Glass action button (replaces flat Aqua `.bordered` rectangles inside Inspector, Sidebar & Popovers).
struct TroveGlassPillButton: View {
    let title: String
    var systemImage: String? = nil
    var style: TroveGlassPillButtonStyle = .subtle
    var isActive: Bool = false
    var isDisabled: Bool = false
    var fillWidth: Bool = false
    var compact: Bool = false
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var isHovered: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 6.5 : TroveGlassTokens.controlRadius, style: .continuous)

        Button(role: style == .destructive ? .destructive : nil, action: action) {
            HStack(spacing: compact ? 4 : 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: compact ? 10.5 : 11.5, weight: .medium))
                }
                if !title.isEmpty {
                    Text(title)
                        .font(.system(size: compact ? 11.5 : 12, weight: .medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, compact ? 8 : 10)
            .padding(.vertical, compact ? 4 : 5.5)
            .frame(maxWidth: fillWidth ? .infinity : nil)
            .background(fillColor, in: shape)
            .overlay {
                TroveControlOutline(
                    radius: compact ? 6.5 : TroveGlassTokens.controlRadius,
                    selected: isActive, idleColor: borderColor
                )
            }
            .contentShape(shape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle())
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1.0)
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered)
    }

    private var foregroundColor: Color {
        switch style {
        case .subtle:
            return isActive ? Color.accentColor : Color.primary
        case .accent:
            return Color.white
        case .destructive:
            return Color.red
        case .darkStage:
            if isActive { return Color.accentColor }
            return colorScheme == .dark ? Color.white : Color.primary
        }
    }

    private var fillColor: Color {
        switch style {
        case .subtle:
            if isActive {
                return Color.accentColor.opacity(isHovered ? 0.20 : 0.14)
            }
            return isHovered ? TroveGlassTokens.controlSurfaceHoverFill : TroveGlassTokens.controlSurfaceFill
        case .accent:
            return isHovered ? TroveGlassTokens.accentPillHoverFill : TroveGlassTokens.accentPillFill
        case .destructive:
            return Color.red.opacity(isHovered ? 0.18 : 0.11)
        case .darkStage:
            if isActive {
                return Color.accentColor.opacity(isHovered ? 0.24 : 0.16)
            }
            return isHovered ? TroveGlassTokens.darkStageHoverFill : TroveGlassTokens.darkStageSurfaceFill
        }
    }

    private var borderColor: Color {
        switch style {
        case .subtle, .accent, .destructive:
            return .clear
        case .darkStage:
            return isActive ? Color.accentColor.opacity(0.40) : TroveGlassTokens.darkStageBorder
        }
    }
}

/// Fixed-slot section header with reserved leading chevron & trailing action slots (100% zero hover-jump).
struct TroveGlassSectionHeader<Trailing: View>: View {
    let title: String
    var count: Int? = nil
    var isExpanded: Binding<Bool>? = nil
    var animationsEnabled: Bool = true
    @ViewBuilder let trailing: () -> Trailing

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var isHovered: Bool = false

    init(
        _ title: String,
        count: Int? = nil,
        isExpanded: Binding<Bool>? = nil,
        animationsEnabled: Bool = true,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.count = count
        self.isExpanded = isExpanded
        self.animationsEnabled = animationsEnabled
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 4) {
            if let exp = isExpanded {
                Button {
                    troveWithAnimation(
                        enabled: animationsEnabled,
                        reduceMotion: reduceMotion,
                        TroveMotion.disclosure
                    ) {
                        exp.wrappedValue.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(isHovered ? .secondary : .tertiary)
                            .rotationEffect(.degrees(exp.wrappedValue ? 90 : 0))
                            .frame(width: TroveGlassTokens.sidebarChevronSlot, height: 16)
                        titleStack
                    }
                    .frame(maxWidth: .infinity, minHeight: TroveGlassTokens.sidebarActionSlot, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue(exp.wrappedValue
                    ? TroveL10n.t("a11y.section.expanded", fallback: "已展开")
                    : TroveL10n.t("a11y.section.collapsed", fallback: "已折叠"))
                .help(exp.wrappedValue
                    ? TroveL10n.f("a11y.section.collapse", fallback: "折叠%@", title)
                    : TroveL10n.f("a11y.section.expand", fallback: "展开%@", title))
            } else {
                titleStack
                Spacer(minLength: 4)
            }

            trailing()
                .frame(minWidth: TroveGlassTokens.sidebarActionSlot, minHeight: TroveGlassTokens.sidebarActionSlot, alignment: .trailing)
        }
        .padding(.vertical, 2)
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
    }

    private var titleStack: some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(TroveGlassTokens.secondaryText)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if let count, count > 0 {
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(TroveGlassTokens.secondaryText)
                    .lineLimit(1)
            }
        }
    }
}

extension TroveGlassSectionHeader where Trailing == EmptyView {
    init(
        _ title: String,
        count: Int? = nil,
        isExpanded: Binding<Bool>? = nil,
        animationsEnabled: Bool = true
    ) {
        self.title = title
        self.count = count
        self.isExpanded = isExpanded
        self.animationsEnabled = animationsEnabled
        self.trailing = { EmptyView() }
    }
}

// MARK: - Searchable Folder Picker (Zero Truncation, Liquid Glass Popover)

struct SearchableFolderPicker<Label: View>: View {
    let folders: [FlatFolderItem]
    var checkedFolderIds: Set<String>? = nil
    var noneOptionTitle: String? = nil
    var isNoneSelected: Bool = false
    var onSelectNone: (() -> Void)? = nil
    var arrowEdge: Edge = .bottom
    var isDisabled: Bool = false
    let onSelect: (FlatFolderItem) -> Void
    @ViewBuilder let label: () -> Label

    @ViewState private var isPresented: Bool = false
    @ViewState private var searchText: String = ""
    @ViewState private var hoveredRowId: String? = nil
    @ViewState private var cachedIndexedFolders: [IndexedFolder] = []

    private struct IndexedFolder: Identifiable {
        let folder: FlatFolderItem
        let parentPath: String
        let searchKeyLower: String
        var id: String { folder.id }
    }

    private static func buildIndexedFolders(_ folders: [FlatFolderItem]) -> [IndexedFolder] {
        var stack: [String] = []
        var out: [IndexedFolder] = []
        out.reserveCapacity(folders.count)
        for f in folders {
            let d = max(0, f.depth)
            if stack.count > d {
                stack.removeSubrange(d..<stack.count)
            }
            let parentPath = stack.joined(separator: " / ")
            let key = parentPath.isEmpty ? f.name.lowercased() : "\(parentPath) \(f.name)".lowercased()
            out.append(IndexedFolder(folder: f, parentPath: parentPath, searchKeyLower: key))
            stack.append(f.name)
        }
        return out
    }

    private func filteredFolders(from all: [IndexedFolder]) -> [IndexedFolder] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return all }
        let terms = q.split(separator: " ").map(String.init)
        return all.filter { entry in
            terms.allSatisfy { entry.searchKeyLower.contains($0) }
        }
    }

    var body: some View {
        Button {
            searchText = ""
            cachedIndexedFolders = Self.buildIndexedFolders(folders)
            isPresented.toggle()
        } label: {
            label()
        }
        .disabled(isDisabled)
        .popover(isPresented: $isPresented, arrowEdge: arrowEdge) {
            popoverBody
                .onAppear {
                    if cachedIndexedFolders.count != folders.count {
                        cachedIndexedFolders = Self.buildIndexedFolders(folders)
                    }
                }
                .troveOnChange(of: folders) { _, next in
                    cachedIndexedFolders = Self.buildIndexedFolders(next)
                }
        }
    }

    private var popoverBody: some View {
        let all = cachedIndexedFolders.isEmpty && !folders.isEmpty
            ? Self.buildIndexedFolders(folders)
            : cachedIndexedFolders
        let matches = filteredFolders(from: all)
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 0) {
            TroveGlassTextField(
                placeholder: "搜索文件夹（共 \(folders.count) 个）…",
                text: $searchText,
                leadingIcon: "magnifyingglass",
                font: .callout,
                showsClearButton: true,
                autoFocusOnAppear: true,
                paddingH: 8,
                paddingV: 5,
                onSubmit: {
                    if let first = matches.first {
                        onSelect(first.folder)
                        isPresented = false
                    }
                }
            )
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            TroveGlassDivider()

            if matches.isEmpty && (noneOptionTitle == nil || isSearching) {
                Text(folders.isEmpty ? "当前资源库暂无文件夹" : "未找到匹配的文件夹")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if let noneTitle = noneOptionTitle, !isSearching {
                            Button {
                                onSelectNone?()
                                isPresented = false
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: isNoneSelected ? "checkmark.circle.fill" : "minus.circle")
                                        .font(.caption)
                                        .foregroundStyle(isNoneSelected ? Color.accentColor : Color.secondary)
                                        .frame(width: 14)
                                    Text(noneTitle)
                                        .font(.callout)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    hoveredRowId == "__none__" ? TroveGlassTokens.rowSelectedFill : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .onHover { hoveredRowId = $0 ? "__none__" : (hoveredRowId == "__none__" ? nil : hoveredRowId) }

                            if !matches.isEmpty {
                                TroveGlassDivider(inset: 6)
                                    .padding(.vertical, 3)
                            }
                        }

                        ForEach(matches) { entry in
                            let f = entry.folder
                            let isChecked = checkedFolderIds?.contains(f.id) == true
                            let isHovered = hoveredRowId == f.id
                            let indent = isSearching ? 0.0 : CGFloat(min(f.depth, 5)) * 12.0

                            Button {
                                onSelect(f)
                                isPresented = false
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: isChecked ? "checkmark.circle.fill" : "folder")
                                        .font(.caption)
                                        .foregroundStyle(isChecked ? Color.accentColor : Color.secondary)
                                        .frame(width: 14)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(f.name)
                                            .font(.callout)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        if isSearching && !entry.parentPath.isEmpty {
                                            Text(entry.parentPath)
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                                .lineLimit(1)
                                        }
                                    }

                                    Spacer(minLength: 6)

                                    Text("\(f.count)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.leading, 8 + indent)
                                .padding(.trailing, 8)
                                .padding(.vertical, 5)
                                .background(
                                    isHovered ? TroveGlassTokens.rowSelectedFill : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .onHover { hoveredRowId = $0 ? f.id : (hoveredRowId == f.id ? nil : hoveredRowId) }
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 300)
                .troveMotion(TroveMotion.hover, value: hoveredRowId)
            }
        }
        .frame(width: 268)
        .troveGlassPanel(edge: .floating)
    }
}

/// Backward-compatible wrapper around `SearchableFolderPicker` with all truncation removed.
struct FolderPickerMenu<Label: View>: View {
    let folders: [FlatFolderItem]
    var checkedFolderIds: Set<String>? = nil
    var arrowEdge: Edge = .bottom
    var isDisabled: Bool = false
    let onSelect: (FlatFolderItem) -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        SearchableFolderPicker(
            folders: folders,
            checkedFolderIds: checkedFolderIds,
            arrowEdge: arrowEdge,
            isDisabled: isDisabled,
            onSelect: onSelect,
            label: label
        )
    }
}

// MARK: - Shared Single-Field Modal Text Input Sheet

struct TextInputSheet: View {
    let title: String
    let placeholder: String
    let confirmTitle: String
    var width: CGFloat = 320
    var allowEmpty: Bool = false
    @Binding var text: String
    let onCancel: () -> Void
    let onConfirm: () -> Void

    private var canSubmit: Bool {
        allowEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.headline)

            TroveGlassTextField(
                placeholder: placeholder,
                text: $text,
                font: .callout,
                showsClearButton: true,
                onSubmit: {
                    if canSubmit {
                        onConfirm()
                    }
                }
            )

            HStack(spacing: 8) {
                Spacer()
                TroveGlassPillButton(title: TroveL10n.t("action.cancel", fallback: "取消"), style: .subtle, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                TroveGlassPillButton(title: confirmTitle, style: .accent, isDisabled: !canSubmit, action: onConfirm)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: width)
    }
}

// MARK: - Shared Async Item Thumbnail View (Zero Main-Thread Disk I/O or GPU Sync)

struct AsyncItemThumbnailView: View {
    let itemId: String
    let path: String?
    var maxPixel: Int = 256
    var placeholderIcon: String? = "photo"
    @ViewState private var loaded: (key: AsyncThumbnailCache.Key, image: NSImage)?

    var body: some View {
        let key = AsyncThumbnailCache.Key.image(itemId: itemId, path: path ?? "", maxPixel: maxPixel, fileIcon: false)
        let displayImage = loaded?.key == key ? loaded?.image
            : AsyncThumbnailCache.shared.cachedImage(itemId: itemId, path: path, maxPixel: maxPixel)
        Group {
            if let img = displayImage {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Color.primary.opacity(0.08)
                    if let icon = placeholderIcon {
                        Image(systemName: icon)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .task(id: key) {
            if let displayImage {
                loaded = (key, displayImage)
                return
            }
            loaded = nil
            let image = await AsyncThumbnailCache.shared.loadThumbnail(itemId: itemId, path: path, maxPixel: maxPixel)
            if !Task.isCancelled, let image {
                loaded = (key, image)
            }
        }
    }
}

// MARK: - Shared Frequent-Tag Autocomplete Suggestion Bar

struct TagAutocompleteSuggestionBar: View {
    let query: String
    let allTags: [SidebarTag]
    var excludedTags: Set<String> = []
    var maxSuggestions: Int = 8
    let onSelect: (String) -> Void

    var suggestions: [SidebarTag] {
        let fragment = query.suffix(from: query.lastIndex(where: { $0 == "," || $0 == "，" })
            .map { query.index(after: $0) } ?? query.startIndex)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let excluded = Set(excludedTags.map { $0.lowercased() })
        // Only 6–8 chips fit. Keep ties in source order, without sorting the entire tag list.
        var best: [(rank: (Int, Int), tag: SidebarTag)] = []
        best.reserveCapacity(maxSuggestions)
        for tag in allTags {
            let name = fragment.isEmpty && excluded.isEmpty ? "" : tag.name.lowercased()
            if excluded.contains(name) { continue }
            let prefix = fragment.isEmpty || name.hasPrefix(fragment)
            if !prefix && !name.contains(fragment) { continue }
            let rank = (prefix ? 1 : 0, tag.count)
            if best.count == maxSuggestions, let last = best.last {
                if rank <= last.rank { continue }
                best.removeLast()
            }
            let index = best.firstIndex { rank > $0.rank } ?? best.endIndex
            best.insert((rank, tag), at: index)
        }
        return best.map(\.tag)
    }

    var body: some View {
        let items = suggestions
        if !items.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(items) { tag in
                        TagSuggestionButton(tag: tag, onSelect: onSelect)
                    }
                }
            }
        }
    }
}

private struct TagSuggestionButton: View {
    let tag: SidebarTag
    let onSelect: (String) -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button {
            onSelect(tag.name)
        } label: {
            HStack(spacing: 3) {
                Text("#\(tag.name)")
                    .font(.caption2.weight(.medium))
                Text("\(tag.count)")
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 7.5)
            .padding(.vertical, 3)
            .background(hovered ? TroveGlassTokens.rowSelectedFill : TroveGlassTokens.recessedWellFill, in: Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .troveMotion(TroveMotion.hover, value: hovered)
        .accessibilityLabel(TroveL10n.f("a11y.tag.choose", fallback: "选择建议标签%@", tag.name))
    }
}

// MARK: - Shared View Formatters, Pasteboard & File Panels (Zero Per-Render Allocations)

enum TroveViewFormatters {
    private static let lock = NSLock()

    private static let ymdFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd"
        return df
    }()

    private static let ymdDashedFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        return df
    }()

    private static let compactTimestampFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd_HHmmss"
        return df
    }()

    private static let shortDateTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .short
        df.timeStyle = .medium
        return df
    }()

    private static let shortTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private static let ymdHmFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()

    nonisolated static func ymd(_ date: Date = Date()) -> String { lock.withLock { ymdFormatter.string(from: date) } }
    nonisolated static func ymdDashed(_ date: Date = Date()) -> String { lock.withLock { ymdDashedFormatter.string(from: date) } }
    nonisolated static func compactTimestamp(_ date: Date = Date()) -> String { lock.withLock { compactTimestampFormatter.string(from: date) } }
    nonisolated static func shortDateTime(_ date: Date) -> String { lock.withLock { shortDateTimeFormatter.string(from: date) } }
    nonisolated static func shortTime(_ date: Date) -> String { lock.withLock { shortTimeFormatter.string(from: date) } }
    nonisolated static func ymdHm(_ date: Date = Date()) -> String { lock.withLock { ymdHmFormatter.string(from: date) } }

    /// Replaces user's home directory prefix with `~` for clean path display.
    nonisolated static func abbreviatedPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }

    /// Formats playback time as `m:ss.d` (tenths precision) for audio/video stages.
    static func preciseTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00.0" }
        let whole = Int(seconds)
        let tenths = Int(((seconds - Double(whole)) * 10.0).rounded(.down)) % 10
        return String(format: "%d:%02d.%d", whole / 60, whole % 60, max(0, tenths))
    }

    /// Formats playback time as `h:mm:ss` or `m:ss` for inspector / compare bars.
    static func timestamp(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// Formats playback speed preset (`1×`, `1.25×`, `0.5×`).
    static func speedLabel(_ rate: Float) -> String {
        if abs(rate - rate.rounded()) < 0.01 {
            return "\(Int(rate.rounded()))×"
        }
        if abs(rate * 10.0 - (rate * 10.0).rounded()) < 0.01 {
            return String(format: "%.1f×", rate)
        }
        return String(format: "%.2f×", rate)
    }

    /// Formats audio bitrate (`320 kbps` or `1.4 Mbps`).
    static func bitrate(_ kbps: Int) -> String {
        kbps >= 1000 ? String(format: "%.1f Mbps", Double(kbps) / 1000.0) : "\(kbps) kbps"
    }
}

@MainActor
enum TrovePasteboard {
    static func copy(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    static func copy(_ text: String, appState: AppState, toastMessage: String? = nil) {
        copy(text)
        appState.showToast(
            toastMessage ?? TroveL10n.t("stage.toast.copied", fallback: "已复制到剪贴板"),
            severity: .success
        )
    }

    static func copy(_ text: String, onToast: ((String, ToastSeverity) -> Void)?, toastMessage: String? = nil) {
        copy(text)
        onToast?(
            toastMessage ?? TroveL10n.t("stage.toast.copied", fallback: "已复制到剪贴板"),
            .success
        )
    }
}

@MainActor
enum TroveFilePanel {
    static func chooseDirectory(
        title: String? = nil,
        message: String? = nil,
        prompt: String? = nil,
        initialDirectory: URL? = nil,
        canCreateDirectories: Bool = true
    ) -> URL? {
        let panel = NSOpenPanel()
        if let title { panel.title = title }
        if let message { panel.message = message }
        if let prompt { panel.prompt = prompt }
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = canCreateDirectories
        if let initialDirectory { panel.directoryURL = initialDirectory }
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func chooseFile(
        title: String? = nil,
        message: String? = nil,
        prompt: String? = nil,
        allowedContentTypes: [UTType] = [],
        canChooseDirectories: Bool = false,
        initialDirectory: URL? = nil
    ) -> URL? {
        let panel = NSOpenPanel()
        if let title { panel.title = title }
        if let message { panel.message = message }
        if let prompt { panel.prompt = prompt }
        panel.canChooseFiles = true
        panel.canChooseDirectories = canChooseDirectories
        panel.allowsMultipleSelection = false
        if !allowedContentTypes.isEmpty { panel.allowedContentTypes = allowedContentTypes }
        if let initialDirectory { panel.directoryURL = initialDirectory }
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func saveFile(
        title: String? = nil,
        message: String? = nil,
        prompt: String? = nil,
        defaultName: String? = nil,
        allowedContentTypes: [UTType] = [],
        initialDirectory: URL? = nil
    ) -> URL? {
        let panel = makeSavePanel(
            title: title,
            message: message,
            prompt: prompt,
            defaultName: defaultName,
            allowedContentTypes: allowedContentTypes,
            initialDirectory: initialDirectory
        )
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func beginChooseFile(
        title: String? = nil,
        message: String? = nil,
        prompt: String? = nil,
        allowedContentTypes: [UTType] = [],
        canChooseDirectories: Bool = false,
        initialDirectory: URL? = nil,
        onSelect: @escaping @MainActor (URL) -> Void
    ) {
        let panel = NSOpenPanel()
        if let title { panel.title = title }
        if let message { panel.message = message }
        if let prompt { panel.prompt = prompt }
        panel.canChooseFiles = true
        panel.canChooseDirectories = canChooseDirectories
        panel.allowsMultipleSelection = false
        if !allowedContentTypes.isEmpty { panel.allowedContentTypes = allowedContentTypes }
        if let initialDirectory { panel.directoryURL = initialDirectory }
        panel.begin { resp in
            guard resp == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated { onSelect(url) }
        }
    }

    static func beginSaveFile(
        title: String? = nil,
        message: String? = nil,
        prompt: String? = nil,
        defaultName: String? = nil,
        allowedContentTypes: [UTType] = [],
        initialDirectory: URL? = nil,
        onSave: @escaping @MainActor (URL) -> Void
    ) {
        let panel = makeSavePanel(
            title: title,
            message: message,
            prompt: prompt,
            defaultName: defaultName,
            allowedContentTypes: allowedContentTypes,
            initialDirectory: initialDirectory
        )
        panel.begin { resp in
            guard resp == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated { onSave(url) }
        }
    }

    private static func makeSavePanel(
        title: String?,
        message: String?,
        prompt: String?,
        defaultName: String?,
        allowedContentTypes: [UTType],
        initialDirectory: URL?
    ) -> NSSavePanel {
        let panel = NSSavePanel()
        if let title { panel.title = title }
        if let message { panel.message = message }
        if let prompt { panel.prompt = prompt }
        if let defaultName { panel.nameFieldStringValue = defaultName }
        panel.canCreateDirectories = true
        if !allowedContentTypes.isEmpty { panel.allowedContentTypes = allowedContentTypes }
        if let initialDirectory { panel.directoryURL = initialDirectory }
        return panel
    }
}

// MARK: - Reusable Equatable Chrome Primitives (Feedback Banner, Badges, Empty State, Stage Header)

/// Dismissible status/warning feedback banner shared across sheets (`BatchRename`, `Duplicates`, `TagManager`, etc.).
struct TroveFeedbackBanner: View, Equatable {
    let message: String
    let isWarning: Bool
    var cornerRadius: CGFloat = 9
    var verticalPadding: CGFloat = 7
    var lineLimit: Int? = nil
    var dismissAccessibilityLabel: String? = nil
    let onDismiss: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message == rhs.message
            && lhs.isWarning == rhs.isWarning
            && lhs.cornerRadius == rhs.cornerRadius
            && lhs.verticalPadding == rhs.verticalPadding
            && lhs.lineLimit == rhs.lineLimit
    }

    var body: some View {
        let tint: Color = isWarning ? .orange : .green
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        HStack(spacing: 8) {
            Image(systemName: isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(tint)
            Text(message)
                .font(.caption.weight(.medium))
                .lineLimit(lineLimit)
            Spacer()
            let dismissLabel = dismissAccessibilityLabel ?? TroveL10n.t("dup.ui.dismiss_notice", fallback: "关闭提示条")
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 24, minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(dismissLabel)
            .accessibilityLabel(dismissLabel)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, verticalPadding)
        .background(tint.opacity(0.10), in: shape)
        .overlay(shape.strokeBorder(tint.opacity(0.28), lineWidth: 0.6))
    }
}

/// Lightweight equatable capsule badge for stage headers, inspector tags & technical specs.
struct TroveStageBadge: View, Equatable {
    let text: String
    var systemImage: String? = nil
    var tint: Color = .secondary
    var tintedFill: Bool = false
    var monospaced: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text
            && lhs.systemImage == rhs.systemImage
            && lhs.tint == rhs.tint
            && lhs.tintedFill == rhs.tintedFill
            && lhs.monospaced == rhs.monospaced
    }

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 9.5, weight: .semibold))
            }
            Text(text)
                .font(monospaced ? .caption2.monospaced().weight(.semibold) : .caption2.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .foregroundStyle(tintedFill ? tint : .primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            tintedFill ? tint.opacity(0.16) : TroveGlassTokens.darkStageSurfaceFill,
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(tintedFill ? tint.opacity(0.32) : TroveGlassTokens.darkStageBorder, lineWidth: 0.5)
        )
    }
}

/// Reusable centered empty / unavailable / error state card for stages & sheets.
struct TroveEmptyStateCard<Actions: View>: View {
    let systemImage: String
    let title: String
    var message: String? = nil
    var tint: Color = .secondary
    var maxWidth: CGFloat = 460
    @ViewBuilder let actions: () -> Actions

    init(
        systemImage: String,
        title: String,
        message: String? = nil,
        tint: Color = .secondary,
        maxWidth: CGFloat = 460,
        @ViewBuilder actions: @escaping () -> Actions
    ) {
        self.systemImage = systemImage
        self.title = title
        self.message = message
        self.tint = tint
        self.maxWidth = maxWidth
        self.actions = actions
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(tint)
            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
            if let message, !message.isEmpty {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: maxWidth)
            }
            actions()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension TroveEmptyStateCard where Actions == EmptyView {
    init(
        systemImage: String,
        title: String,
        message: String? = nil,
        tint: Color = .secondary,
        maxWidth: CGFloat = 460
    ) {
        self.init(systemImage: systemImage, title: title, message: message, tint: tint, maxWidth: maxWidth) {
            EmptyView()
        }
    }
}
