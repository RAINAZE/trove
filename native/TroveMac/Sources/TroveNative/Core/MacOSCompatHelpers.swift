import AppKit
import AVFoundation
import CoreVideo
import Foundation
import QuartzCore
import SwiftUI

// MARK: - 1. Cross-Architecture IEEE-754 Half-Precision Float (`Float16` unavailable on x86_64 macOS)

/// Portable IEEE-754 binary16 ↔ binary32 conversion.
/// Uses hardware `Float16` on Apple Silicon (`arm64`) and exact round-to-nearest-even bit math on `x86_64`.
enum TroveFloat16 {
    @inline(__always)
    static func toBits(_ value: Float) -> UInt16 {
        #if arch(arm64)
        return Float16(value).bitPattern
        #else
        return softwareFloatToHalfBits(value)
        #endif
    }

    @inline(__always)
    static func fromBits(_ bits: UInt16) -> Float {
        #if arch(arm64)
        return Float(Float16(bitPattern: bits))
        #else
        return softwareHalfBitsToFloat(bits)
        #endif
    }

    /// Pure IEEE-754 binary32 -> binary16 conversion with round-to-nearest-even, subnormals, Inf, and quiet NaN.
    @inline(__always)
    static func softwareFloatToHalfBits(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exp = Int((bits >> 23) & 0xFF)
        let mant = bits & 0x007F_FFFF

        // Inf or NaN
        if exp == 0xFF {
            if mant == 0 {
                return sign | 0x7C00
            }
            let payload = UInt16((mant >> 13) & 0x03FF)
            return sign | 0x7E00 | (payload == 0 ? 1 : payload)
        }

        // Zero or binary32 subnormal -> always underflows to +/-0.0 in binary16
        if exp == 0 {
            return sign
        }

        let unbiased = exp - 127

        // Overflow to +/-Inf
        if unbiased > 15 {
            return sign | 0x7C00
        }

        // Binary16 subnormal or underflow to +/-0.0
        if unbiased < -14 {
            if unbiased < -25 {
                return sign
            }
            let fullMant = mant | 0x0080_0000
            let shift = UInt32(-14 - unbiased) + 13 // 14...24
            let halfBit: UInt32 = 1 << (shift - 1)
            let lowMask: UInt32 = (1 << shift) - 1
            let rem = fullMant & lowMask
            var sub = fullMant >> shift
            if rem > halfBit || (rem == halfBit && (sub & 1) != 0) {
                sub += 1
            }
            // Note: if rounding carries out of 10 bits (sub == 0x0400), it naturally forms exp16=1, mant=0.
            return sign | UInt16(sub)
        }

        // Binary16 normal (-14...15)
        let exp16 = UInt32(unbiased + 15)
        let rem = mant & 0x1FFF
        var m10 = mant >> 13
        if rem > 0x1000 || (rem == 0x1000 && (m10 & 1) != 0) {
            m10 += 1
            if m10 == 0x0400 {
                m10 = 0
                let nextExp = exp16 + 1
                if nextExp >= 31 {
                    return sign | 0x7C00
                }
                return sign | UInt16(nextExp << 10)
            }
        }
        return sign | UInt16((exp16 << 10) | m10)
    }

    /// Pure IEEE-754 binary16 -> binary32 conversion handling +/-0, subnormals, normals, +/-Inf, and quiet NaN.
    @inline(__always)
    static func softwareHalfBitsToFloat(_ bits: UInt16) -> Float {
        let sign = UInt32(bits & 0x8000) << 16
        let exp = UInt32((bits >> 10) & 0x1F)
        let mant = UInt32(bits & 0x03FF)

        if exp == 0 {
            if mant == 0 {
                return Float(bitPattern: sign)
            }
            var m = mant
            var e: UInt32 = 127 - 14
            while (m & 0x0400) == 0 {
                m <<= 1
                e -= 1
            }
            m &= 0x03FF
            return Float(bitPattern: sign | (e << 23) | (m << 13))
        }

        if exp == 31 {
            if mant == 0 {
                return Float(bitPattern: sign | 0x7F80_0000)
            }
            return Float(bitPattern: sign | 0x7FC0_0000 | (mant << 13))
        }

        let e32 = exp + (127 - 15)
        return Float(bitPattern: sign | (e32 << 23) | (mant << 13))
    }
}

// MARK: - 2. NSApplication Activation Compatibility (macOS 13–15+)

extension NSApplication {
    /// Activates the app using macOS 14+ `activate()` when available, falling back to `activate(ignoringOtherApps: true)` on macOS 13.
    @MainActor
    func troveActivate() {
        if #available(macOS 14.0, *) {
            activate()
        } else {
            activate(ignoringOtherApps: true)
        }
    }
}

// MARK: - 3. Display-Synced Render Link (`CADisplayLink` on macOS 14+, `CVDisplayLink` on macOS 13)

@available(macOS 14.0, *)
private final class TroveCADisplayLinkTrampoline: NSObject {
    var onTick: (@MainActor () -> Void)?

    @objc
    func handleTick(_ sender: CADisplayLink) {
        MainActor.assumeIsolated {
            onTick?()
        }
    }
}

@available(macOS 14.0, *)
private final class TroveCADisplayLinkHolder {
    let trampoline = TroveCADisplayLinkTrampoline()
    var link: CADisplayLink?

    init(view: NSView, paused: Bool, onTick: @escaping @MainActor () -> Void) {
        trampoline.onTick = onTick
        let dl = view.displayLink(target: trampoline, selector: #selector(TroveCADisplayLinkTrampoline.handleTick(_:)))
        dl.isPaused = paused
        dl.add(to: .main, forMode: .common)
        self.link = dl
    }

    func setPaused(_ paused: Bool) {
        link?.isPaused = paused
    }

    func updateDisplay(for view: NSView, paused: Bool) {
        link?.invalidate()
        let dl = view.displayLink(target: trampoline, selector: #selector(TroveCADisplayLinkTrampoline.handleTick(_:)))
        dl.isPaused = paused
        dl.add(to: .main, forMode: .common)
        self.link = dl
    }

    func invalidate() {
        trampoline.onTick = nil
        link?.invalidate()
        link = nil
    }

    deinit {
        trampoline.onTick = nil
        if let dl = link {
            if Thread.isMainThread {
                dl.invalidate()
            } else {
                DispatchQueue.main.async { dl.invalidate() }
            }
        }
    }
}

private final class TroveCVDisplayLinkHolder {
    private var cvLink: CVDisplayLink?
    private var source: DispatchSourceUserDataAdd?
    private var isRunning: Bool = false
    private var isInvalidated: Bool = false

    init?(displayID: CGDirectDisplayID, paused: Bool, onTick: @escaping @MainActor () -> Void) {
        var created: CVDisplayLink?
        guard CVDisplayLinkCreateWithCGDisplay(displayID, &created) == kCVReturnSuccess,
              let link = created
        else {
            return nil
        }

        let src = DispatchSource.makeUserDataAddSource(queue: .main)
        src.setEventHandler { [weak self] in
            guard let self, !self.isInvalidated else { return }
            MainActor.assumeIsolated {
                onTick()
            }
        }
        src.resume()

        let userInfo = Unmanaged.passUnretained(src).toOpaque()
        let cbStatus = CVDisplayLinkSetOutputCallback(
            link,
            { _, _, _, _, _, userInfo -> CVReturn in
                if let userInfo {
                    let s = Unmanaged<DispatchSourceUserDataAdd>.fromOpaque(userInfo).takeUnretainedValue()
                    s.add(data: 1)
                }
                return kCVReturnSuccess
            },
            userInfo
        )
        guard cbStatus == kCVReturnSuccess else {
            src.cancel()
            return nil
        }

        self.cvLink = link
        self.source = src
        if !paused {
            if CVDisplayLinkStart(link) == kCVReturnSuccess {
                self.isRunning = true
            }
        }
    }

    func setPaused(_ paused: Bool) {
        guard !isInvalidated, let link = cvLink else { return }
        if paused {
            if isRunning {
                CVDisplayLinkStop(link)
                isRunning = false
            }
        } else {
            if !isRunning {
                if CVDisplayLinkStart(link) == kCVReturnSuccess {
                    isRunning = true
                }
            }
        }
    }

    func updateDisplay(displayID: CGDirectDisplayID) {
        guard !isInvalidated, let link = cvLink else { return }
        CVDisplayLinkSetCurrentCGDisplay(link, displayID)
    }

    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        if let link = cvLink {
            if isRunning {
                CVDisplayLinkStop(link)
                isRunning = false
            }
            CVDisplayLinkSetOutputCallback(link, nil, nil)
            cvLink = nil
        }
        source?.cancel()
        source = nil
    }

    deinit {
        invalidate()
    }
}

/// Unified display-refresh driver backed by `NSView.displayLink` (`CADisplayLink`) on macOS 14+
/// and `CVDisplayLink` + coalesced `DispatchSourceUserDataAdd` on macOS 13.
@MainActor
final class TroveDisplayLink {
    private var caHolder: AnyObject?
    private var cvHolder: TroveCVDisplayLinkHolder?
    private var pausedState: Bool

    var isPaused: Bool {
        get { pausedState }
        set {
            guard newValue != pausedState else { return }
            pausedState = newValue
            if #available(macOS 14.0, *) {
                (caHolder as? TroveCADisplayLinkHolder)?.setPaused(newValue)
            } else {
                cvHolder?.setPaused(newValue)
            }
        }
    }

    init?(view: NSView, paused: Bool = true, onTick: @escaping @MainActor () -> Void) {
        self.pausedState = paused
        if #available(macOS 14.0, *) {
            self.caHolder = TroveCADisplayLinkHolder(view: view, paused: paused, onTick: onTick)
        } else {
            let did = Self.displayID(for: view)
            guard let holder = TroveCVDisplayLinkHolder(displayID: did, paused: paused, onTick: onTick) else {
                return nil
            }
            self.cvHolder = holder
        }
    }

    func updateDisplay(for view: NSView) {
        if #available(macOS 14.0, *) {
            (caHolder as? TroveCADisplayLinkHolder)?.updateDisplay(for: view, paused: pausedState)
        } else {
            cvHolder?.updateDisplay(displayID: Self.displayID(for: view))
        }
    }

    func invalidate() {
        pausedState = true
        if #available(macOS 14.0, *) {
            (caHolder as? TroveCADisplayLinkHolder)?.invalidate()
            caHolder = nil
        }
        cvHolder?.invalidate()
        cvHolder = nil
    }

    private static func displayID(for view: NSView) -> CGDirectDisplayID {
        if let screen = view.window?.screen ?? NSScreen.main,
           let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        {
            return CGDirectDisplayID(num.uint32Value)
        }
        return CGMainDisplayID()
    }
}

// MARK: - 4. SwiftUI `onChange` Compatibility (macOS 13–15+, opaque return types, ViewState-backed)

private struct TroveLegacyOnChangeModifier<V: Equatable>: ViewModifier {
    let value: V
    let initial: Bool
    let action: (V, V) -> Void
    @ViewState private var previousValue: V? = nil
    @ViewState private var hasAppeared: Bool = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                if previousValue == nil {
                    previousValue = value
                }
                guard initial, !hasAppeared else { return }
                hasAppeared = true
                action(value, value)
            }
            .onChange(of: value) { newValue in
                let old = previousValue ?? newValue
                previousValue = newValue
                action(old, newValue)
            }
    }
}

extension View {
    @ViewBuilder
    func troveOnChange<V: Equatable>(
        of value: V,
        initial: Bool = false,
        _ action: @escaping (_ oldValue: V, _ newValue: V) -> Void
    ) -> some View {
        if #available(macOS 14.0, *) {
            onChange(of: value, initial: initial, action)
        } else {
            modifier(TroveLegacyOnChangeModifier(value: value, initial: initial, action: action))
        }
    }

    @ViewBuilder
    func troveOnChange<V: Equatable>(
        of value: V,
        initial: Bool = false,
        _ action: @escaping () -> Void
    ) -> some View {
        if #available(macOS 14.0, *) {
            onChange(of: value, initial: initial, action)
        } else {
            modifier(TroveLegacyOnChangeModifier(value: value, initial: initial) { _, _ in action() })
        }
    }
}

// MARK: - 5. SwiftUI `onKeyPress` Compatibility (macOS 14+ native, macOS 13 window-scoped NSEvent monitor)

/// macOS 13+-safe hashable key identifier (SwiftUI `KeyEquivalent: Hashable` requires macOS 14+).
enum TroveKeyEquivalent: Hashable, Sendable {
    case escape
    case `return`
    case space
    case tab
    case delete
    case leftArrow
    case rightArrow
    case upArrow
    case downArrow
    case character(Character)

    var swiftUIKey: KeyEquivalent {
        switch self {
        case .escape: return .escape
        case .return: return .return
        case .space: return .space
        case .tab: return .tab
        case .delete: return .delete
        case .leftArrow: return .leftArrow
        case .rightArrow: return .rightArrow
        case .upArrow: return .upArrow
        case .downArrow: return .downArrow
        case .character(let ch): return KeyEquivalent(ch)
        }
    }

    @available(macOS 14.0, *)
    init(_ key: KeyEquivalent) {
        switch key.character {
        case KeyEquivalent.escape.character: self = .escape
        case KeyEquivalent.return.character: self = .return
        case KeyEquivalent.space.character: self = .space
        case KeyEquivalent.tab.character: self = .tab
        case KeyEquivalent.delete.character: self = .delete
        case KeyEquivalent.leftArrow.character: self = .leftArrow
        case KeyEquivalent.rightArrow.character: self = .rightArrow
        case KeyEquivalent.upArrow.character: self = .upArrow
        case KeyEquivalent.downArrow.character: self = .downArrow
        default: self = .character(key.character)
        }
    }

    fileprivate func matches(event: NSEvent) -> Bool {
        switch self {
        case .escape:
            return event.keyCode == 53
        case .return:
            return event.keyCode == 36 || event.keyCode == 76
        case .space:
            return event.keyCode == 49
        case .tab:
            return event.keyCode == 48
        case .delete:
            return event.keyCode == 51 || event.keyCode == 117
        case .leftArrow:
            return event.keyCode == 123
        case .rightArrow:
            return event.keyCode == 124
        case .downArrow:
            return event.keyCode == 125
        case .upArrow:
            return event.keyCode == 126
        case .character(let ch):
            let chars = event.charactersIgnoringModifiers ?? event.characters ?? ""
            return chars == String(ch)
        }
    }

    fileprivate static func from(event: NSEvent) -> TroveKeyEquivalent {
        switch event.keyCode {
        case 53: return .escape
        case 36, 76: return .return
        case 49: return .space
        case 48: return .tab
        case 51, 117: return .delete
        case 123: return .leftArrow
        case 124: return .rightArrow
        case 125: return .downArrow
        case 126: return .upArrow
        default:
            if let ch = (event.charactersIgnoringModifiers ?? event.characters)?.first {
                return .character(ch)
            }
            return .character("\0")
        }
    }
}

enum TroveKeyPressResult: Equatable, Sendable {
    case handled
    case ignored

    @available(macOS 14.0, *)
    var swiftUIResult: KeyPress.Result {
        switch self {
        case .handled: return .handled
        case .ignored: return .ignored
        }
    }
}

struct TroveKeyPressPhase: OptionSet, Sendable {
    let rawValue: UInt8

    init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    static let down = TroveKeyPressPhase(rawValue: 1 << 0)
    static let `repeat` = TroveKeyPressPhase(rawValue: 1 << 1)
    static let up = TroveKeyPressPhase(rawValue: 1 << 2)
    static let all: TroveKeyPressPhase = [.down, .repeat, .up]

    @available(macOS 14.0, *)
    var swiftUIPhases: KeyPress.Phases {
        var out: KeyPress.Phases = []
        if contains(.down) { out.insert(.down) }
        if contains(.repeat) { out.insert(.repeat) }
        if contains(.up) { out.insert(.up) }
        return out
    }

    @available(macOS 14.0, *)
    init(_ phase: KeyPress.Phases) {
        var raw: UInt8 = 0
        if phase.contains(.down) { raw |= TroveKeyPressPhase.down.rawValue }
        if phase.contains(.repeat) { raw |= TroveKeyPressPhase.repeat.rawValue }
        if phase.contains(.up) { raw |= TroveKeyPressPhase.up.rawValue }
        self.rawValue = raw
    }
}

struct TroveKeyPressEvent: Sendable {
    let key: TroveKeyEquivalent
    let characters: String
    let modifiers: EventModifiers
    let phase: TroveKeyPressPhase

    init(
        key: TroveKeyEquivalent,
        characters: String,
        modifiers: EventModifiers,
        phase: TroveKeyPressPhase
    ) {
        self.key = key
        self.characters = characters
        self.modifiers = modifiers
        self.phase = phase
    }

    @available(macOS 14.0, *)
    init(_ press: KeyPress) {
        self.key = TroveKeyEquivalent(press.key)
        self.characters = press.characters
        self.modifiers = press.modifiers
        self.phase = TroveKeyPressPhase(press.phase)
    }

    fileprivate static func modifiers(from flags: NSEvent.ModifierFlags) -> EventModifiers {
        var mods: EventModifiers = []
        if flags.contains(.command) { mods.insert(.command) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.option) { mods.insert(.option) }
        if flags.contains(.shift) { mods.insert(.shift) }
        if flags.contains(.capsLock) { mods.insert(.capsLock) }
        if flags.contains(.numericPad) { mods.insert(.numericPad) }
        return mods
    }
}

private enum TroveLegacyKeyMatcher {
    case singleKey(TroveKeyEquivalent)
    case keys(Set<TroveKeyEquivalent>)
    case characters(CharacterSet)
}

private struct TroveLegacyKeyMonitorBridge: NSViewRepresentable {
    let matcher: TroveLegacyKeyMatcher
    let phases: TroveKeyPressPhase
    let action: (TroveKeyPressEvent) -> TroveKeyPressResult

    @MainActor
    final class Coordinator {
        var matcher: TroveLegacyKeyMatcher
        var phases: TroveKeyPressPhase
        var action: (TroveKeyPressEvent) -> TroveKeyPressResult
        weak var anchorView: NSView?
        var monitor: Any?

        init(
            matcher: TroveLegacyKeyMatcher,
            phases: TroveKeyPressPhase,
            action: @escaping (TroveKeyPressEvent) -> TroveKeyPressResult
        ) {
            self.matcher = matcher
            self.phases = phases
            self.action = action
        }

        func installIfNeeded() {
            guard monitor == nil else { return }
            var mask: NSEvent.EventTypeMask = []
            if phases.contains(.down) || phases.contains(.repeat) {
                mask.insert(.keyDown)
            }
            if phases.contains(.up) {
                mask.insert(.keyUp)
            }
            guard !mask.isEmpty else { return }

            monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }

        func removeMonitor() {
            if let m = monitor {
                NSEvent.removeMonitor(m)
                monitor = nil
            }
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let hostWindow = anchorView?.window,
                  hostWindow.isVisible,
                  event.window === hostWindow,
                  hostWindow.isKeyWindow
            else {
                return event
            }

            let evPhase: TroveKeyPressPhase
            if event.type == .keyUp {
                evPhase = .up
            } else if event.isARepeat {
                evPhase = .repeat
            } else {
                evPhase = .down
            }
            guard phases.contains(evPhase) else { return event }

            let mods = TroveKeyPressEvent.modifiers(from: event.modifierFlags)
            if !mods.contains(.command),
               !mods.contains(.control),
               let inputClient = hostWindow.firstResponder as? NSTextInputClient,
               inputClient.hasMarkedText()
            {
                return event
            }
            let isTextInputActive: Bool = {
                guard let fr = hostWindow.firstResponder else { return false }
                return (fr is NSTextView) || (fr is NSText)
            }()

            let matched: Bool
            switch matcher {
            case .singleKey(let target):
                if isTextInputActive && Self.shouldDeferKeyToTextEditor(target, modifiers: mods) {
                    return event
                }
                matched = target.matches(event: event)
            case .keys(let set):
                let hit = set.first(where: { $0.matches(event: event) })
                if let hit, isTextInputActive && Self.shouldDeferKeyToTextEditor(hit, modifiers: mods) {
                    return event
                }
                matched = (hit != nil)
            case .characters(let charSet):
                // Do not steal plain typing from NSTextField / NSTextView unless Command/Control is held.
                if isTextInputActive && !mods.contains(.command) && !mods.contains(.control) {
                    return event
                }
                let chars = event.charactersIgnoringModifiers ?? event.characters ?? ""
                matched = !chars.isEmpty && chars.unicodeScalars.allSatisfy { charSet.contains($0) }
            }

            guard matched else { return event }

            let pressEvent = TroveKeyPressEvent(
                key: TroveKeyEquivalent.from(event: event),
                characters: event.charactersIgnoringModifiers ?? event.characters ?? "",
                modifiers: mods,
                phase: evPhase
            )
            return action(pressEvent) == .handled ? nil : event
        }

        private static func shouldDeferKeyToTextEditor(
            _ key: TroveKeyEquivalent,
            modifiers: EventModifiers
        ) -> Bool {
            if modifiers.contains(.command) || modifiers.contains(.control) {
                return false
            }
            switch key {
            case .escape, .tab, .upArrow, .downArrow, .return:
                // Allow overlay/search-list navigation & dismissal; handlers return `.ignored` if not applicable.
                return false
            case .space, .delete, .leftArrow, .rightArrow, .character:
                return true
            }
        }

        deinit {
            if let m = monitor {
                if Thread.isMainThread {
                    NSEvent.removeMonitor(m)
                } else {
                    DispatchQueue.main.async { NSEvent.removeMonitor(m) }
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(matcher: matcher, phases: phases, action: action)
    }

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        v.isHidden = true
        context.coordinator.anchorView = v
        context.coordinator.installIfNeeded()
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.anchorView = nsView
        context.coordinator.matcher = matcher
        context.coordinator.phases = phases
        context.coordinator.action = action
        context.coordinator.installIfNeeded()
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.removeMonitor()
    }
}

extension View {
    @ViewBuilder
    func troveOnKeyPress(
        _ key: TroveKeyEquivalent,
        action: @escaping () -> TroveKeyPressResult
    ) -> some View {
        if #available(macOS 14.0, *) {
            onKeyPress(key.swiftUIKey) {
                action().swiftUIResult
            }
        } else {
            background(
                TroveLegacyKeyMonitorBridge(matcher: .singleKey(key), phases: .down) { _ in
                    action()
                }
                .allowsHitTesting(false)
            )
        }
    }

    @ViewBuilder
    func troveOnKeyPress(
        _ key: TroveKeyEquivalent,
        phases: TroveKeyPressPhase = [.down, .repeat],
        action: @escaping (TroveKeyPressEvent) -> TroveKeyPressResult
    ) -> some View {
        if #available(macOS 14.0, *) {
            onKeyPress(key.swiftUIKey, phases: phases.swiftUIPhases) { press in
                action(TroveKeyPressEvent(press)).swiftUIResult
            }
        } else {
            background(
                TroveLegacyKeyMonitorBridge(matcher: .singleKey(key), phases: phases, action: action)
                    .allowsHitTesting(false)
            )
        }
    }

    @ViewBuilder
    func troveOnKeyPress(
        keys: Set<TroveKeyEquivalent>,
        phases: TroveKeyPressPhase = [.down, .repeat],
        action: @escaping (TroveKeyPressEvent) -> TroveKeyPressResult
    ) -> some View {
        if #available(macOS 14.0, *) {
            let swiftUIKeys = Set(keys.map(\.swiftUIKey))
            onKeyPress(keys: swiftUIKeys, phases: phases.swiftUIPhases) { press in
                action(TroveKeyPressEvent(press)).swiftUIResult
            }
        } else {
            background(
                TroveLegacyKeyMonitorBridge(matcher: .keys(keys), phases: phases, action: action)
                    .allowsHitTesting(false)
            )
        }
    }

    @ViewBuilder
    func troveOnKeyPress(
        characters: CharacterSet,
        phases: TroveKeyPressPhase = [.down, .repeat],
        action: @escaping (TroveKeyPressEvent) -> TroveKeyPressResult
    ) -> some View {
        if #available(macOS 14.0, *) {
            onKeyPress(characters: characters, phases: phases.swiftUIPhases) { press in
                action(TroveKeyPressEvent(press)).swiftUIResult
            }
        } else {
            background(
                TroveLegacyKeyMonitorBridge(matcher: .characters(characters), phases: phases, action: action)
                    .allowsHitTesting(false)
            )
        }
    }
}

// MARK: - 6. Empty State View (`ContentUnavailableView` on macOS 14+, native `VStack` on macOS 13)

private struct TroveEmptyStateLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 10) {
            configuration.icon
                .font(.system(size: 34, weight: .regular))
                .foregroundStyle(.secondary)
            configuration.title
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
        }
    }
}

struct TroveOptionalText: View {
    let text: Text?

    var body: some View {
        if let text {
            text
        }
    }
}

struct TroveEmptyStateView<LabelContent: View, DescriptionContent: View, ActionsContent: View>: View {
    private let labelContent: LabelContent
    private let descriptionContent: DescriptionContent
    private let actionsContent: ActionsContent

    init(
        @ViewBuilder label: () -> LabelContent,
        @ViewBuilder description: () -> DescriptionContent,
        @ViewBuilder actions: () -> ActionsContent
    ) {
        self.labelContent = label()
        self.descriptionContent = description()
        self.actionsContent = actions()
    }

    init(
        @ViewBuilder label: () -> LabelContent,
        @ViewBuilder description: () -> DescriptionContent
    ) where ActionsContent == EmptyView {
        self.labelContent = label()
        self.descriptionContent = description()
        self.actionsContent = EmptyView()
    }

    init(
        @ViewBuilder label: () -> LabelContent
    ) where DescriptionContent == EmptyView, ActionsContent == EmptyView {
        self.labelContent = label()
        self.descriptionContent = EmptyView()
        self.actionsContent = EmptyView()
    }

    @ViewBuilder
    var body: some View {
        if #available(macOS 14.0, *) {
            ContentUnavailableView {
                labelContent
            } description: {
                descriptionContent
            } actions: {
                actionsContent
            }
        } else {
            VStack(spacing: 10) {
                labelContent
                    .labelStyle(TroveEmptyStateLabelStyle())
                descriptionContent
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                actionsContent
                    .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

extension TroveEmptyStateView where LabelContent == Label<Text, Image>, DescriptionContent == TroveOptionalText, ActionsContent == EmptyView {
    init(_ title: String, systemImage: String, description: Text? = nil) {
        self.labelContent = Label(title, systemImage: systemImage)
        self.descriptionContent = TroveOptionalText(text: description)
        self.actionsContent = EmptyView()
    }
}

struct TroveSearchEmptyStateView: View {
    let text: String

    @ViewBuilder
    var body: some View {
        if #available(macOS 14.0, *) {
            ContentUnavailableView.search(text: text)
        } else {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let isZH = TroveL10n.activeLanguageCode.lowercased().hasPrefix("zh")
            let title: String = {
                if trimmed.isEmpty {
                    return isZH ? "无搜索结果" : "No Results"
                }
                return isZH ? "没有与“\(trimmed)”匹配的结果" : "No Results for \"\(trimmed)\""
            }()
            let desc = isZH ? "请检查拼写或尝试新的搜索词。" : "Check the spelling or try a new search."
            TroveEmptyStateView(
                title,
                systemImage: "magnifyingglass",
                description: Text(desc)
            )
        }
    }
}

extension TroveEmptyStateView where LabelContent == EmptyView, DescriptionContent == EmptyView, ActionsContent == EmptyView {
    static func search(text: String) -> TroveSearchEmptyStateView {
        TroveSearchEmptyStateView(text: text)
    }
}

// MARK: - 7. Minor SwiftUI Modifiers & Scene Modifiers (macOS 13–15+, opaque return types)

enum TroveToolbarDefaultItemKind: Sendable {
    case sidebarToggle
}

extension View {
    @ViewBuilder
    func troveFocusEffectDisabled(_ disabled: Bool = true) -> some View {
        if #available(macOS 14.0, *) {
            focusEffectDisabled(disabled)
        } else {
            self
        }
    }

    @ViewBuilder
    func troveToolbarRemoving(_ item: TroveToolbarDefaultItemKind) -> some View {
        if #available(macOS 14.0, *) {
            switch item {
            case .sidebarToggle:
                toolbar(removing: .sidebarToggle)
            }
        } else {
            self
        }
    }

    @ViewBuilder
    func troveSymbolPulse(isActive: Bool) -> some View {
        if #available(macOS 14.0, *) {
            symbolEffect(.pulse, options: .repeating, isActive: isActive)
        } else {
            self
        }
    }

    /// Bridges macOS 14+ `MagnifyGesture` and macOS 13 `MagnificationGesture` with opaque return types.
    @ViewBuilder
    func troveMagnifyGesture(
        simultaneous: Bool = false,
        onChanged: @escaping (CGFloat) -> Void,
        onEnded: @escaping (CGFloat) -> Void
    ) -> some View {
        if #available(macOS 14.0, *) {
            let g = MagnifyGesture()
                .onChanged { val in onChanged(val.magnification) }
                .onEnded { val in onEnded(val.magnification) }
            if simultaneous {
                simultaneousGesture(g)
            } else {
                gesture(g)
            }
        } else {
            let g = MagnificationGesture()
                .onChanged { scale in onChanged(scale) }
                .onEnded { scale in onEnded(scale) }
            if simultaneous {
                simultaneousGesture(g)
            } else {
                gesture(g)
            }
        }
    }
}

extension Scene {
    /// Applies `.defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled)` on macOS 15+.
    /// Note: SwiftUI's `SceneBuilder` does not support `if #available(...)`, so deployment targets < macOS 15
    /// branch at `App.main()` (`MainApp.swift`) and call this modifier from the `@available(macOS 15.0, *)` scene,
    /// while macOS 13–14 disable restoration via `NSWindow.isRestorable = false` in `WorkspaceWindowManager`.
    @available(macOS 15.0, *)
    func troveSuppressLaunchAndRestoration() -> some Scene {
        self
            .defaultLaunchBehavior(.suppressed)
            .restorationBehavior(.disabled)
    }
}

// MARK: - 8. `AVAssetExportSession` Async Export Compatibility (Xcode 16 / macOS 13–15+)

extension AVAssetExportSession {
    /// Cross-SDK async export helper: uses native `export(to:as:)` on macOS 15+ and
    /// `exportAsynchronously(completionHandler:)` with cancellation on macOS 13–14
    /// (ensuring clean compilation on both Xcode 16 / macOS 15 SDK and macOS 26/27 SDK).
    func troveExport(to outputURL: URL, as fileType: AVFileType) async throws {
        if #available(macOS 15.0, *) {
            try await export(to: outputURL, as: fileType)
            return
        }

        nonisolated(unsafe) let session = self
        session.outputURL = outputURL
        session.outputFileType = fileType

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    session.cancelExport()
                    cont.resume(throwing: CancellationError())
                    return
                }
                session.exportAsynchronously {
                    switch session.status {
                    case .completed:
                        cont.resume()
                    case .cancelled:
                        cont.resume(throwing: CancellationError())
                    default:
                        let err = session.error ?? NSError(
                            domain: "TroveAVAssetExport",
                            code: Int(session.status.rawValue),
                            userInfo: [NSLocalizedDescriptionKey: "AVAssetExportSession failed (status=\(session.status.rawValue))"]
                        )
                        cont.resume(throwing: err)
                    }
                }
            }
        } onCancel: {
            session.cancelExport()
        }
    }
}

// MARK: - 9. Crash-Safe AppKit Window Attachment Observer (`weak_register_no_lock` Guard)

/// Zero-size `NSView` bridge that safely tracks its enclosing `NSWindow` without ever reading
/// `nsView.window` inside SwiftUI's `updateNSView(_:context:)`.
///
/// During `-[NSWindow dealloc]`, AppKit triggers `NSHostingView.focusDidChange()` -> SwiftUI
/// `updateNSView` while `NSView._window` (an unsafe raw pointer) still points to the deallocating
/// window after Objective-C has zeroed all `weak` refs. Storing `nsView.window` into a `weak var`
/// inside `updateNSView` crashes immediately in `objc_storeWeak` -> `weak_register_no_lock` (`SIGABRT`).
///
/// This observer instead captures the live `NSWindow` exclusively in `viewDidMoveToWindow()`,
/// tears it down proactively on `NSWindow.willCloseNotification` and `viewWillMove(toWindow: nil)`,
/// and exposes `liveWindow` via a `weak var` (`objc_loadWeakRetained` atomically returns `nil`
/// if deallocation has already started).
@MainActor
final class TroveSafeWindowObserverView: NSView {
    var onWindowChanged: ((NSWindow?) -> Void)?
    var onWindowWillClose: (() -> Void)?

    private weak var trackedWindow: NSWindow?
    private var isWindowClosing: Bool = false
    private let tokenLock = NSLock()
    nonisolated(unsafe) private var willCloseToken: NSObjectProtocol?

    /// Returns the enclosing `NSWindow` only while live (never resurrects a closing/deallocating window).
    var liveWindow: NSWindow? {
        guard !isWindowClosing else { return nil }
        return trackedWindow
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            detachTrackedWindow(notify: true)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let win = self.window else {
            detachTrackedWindow(notify: true)
            return
        }
        if trackedWindow === win && !isWindowClosing {
            return
        }
        detachTrackedWindow(notify: false)
        trackedWindow = win
        isWindowClosing = false
        let token = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleTrackedWindowWillClose()
            }
        }
        tokenLock.withLock {
            willCloseToken = token
        }
        onWindowChanged?(win)
    }

    func teardownObserver() {
        onWindowChanged = nil
        onWindowWillClose = nil
        detachTrackedWindow(notify: false)
    }

    private func handleTrackedWindowWillClose() {
        isWindowClosing = true
        // A separate observer can be unregistered by onWindowChanged(nil)
        // before NotificationCenter delivers the close to it.
        onWindowWillClose?()
        detachTrackedWindow(notify: true)
    }

    private func detachTrackedWindow(notify: Bool) {
        let oldToken: NSObjectProtocol? = tokenLock.withLock {
            let t = willCloseToken
            willCloseToken = nil
            return t
        }
        if let oldToken {
            NotificationCenter.default.removeObserver(oldToken)
        }
        let hadWindow = trackedWindow != nil
        trackedWindow = nil
        if notify && hadWindow {
            onWindowChanged?(nil)
        }
    }

    deinit {
        let oldToken: NSObjectProtocol? = tokenLock.withLock {
            let t = willCloseToken
            willCloseToken = nil
            return t
        }
        if let oldToken {
            NotificationCenter.default.removeObserver(oldToken)
        }
    }
}
