import AppKit
import SwiftUI

// MARK: - App-Wide UI Notifications

extension Notification.Name {
    /// Posted by Cmd+F menu command / responder chain to focus the top-bar Leading-Left Search & Semantic Bar.
    static let troveFocusSearchField = Notification.Name("com.trove.focusSearchField")
}

// MARK: - Zero-Macro ViewState Wrapper (Compatible with CLT without SwiftUIMacros)

@propertyWrapper
struct ViewState<Value>: DynamicProperty {
    private var storage: SwiftUI.State<Value>

    init(wrappedValue: Value) {
        self.storage = SwiftUI.State(wrappedValue: wrappedValue)
    }

    init() where Value: ExpressibleByNilLiteral {
        self.storage = SwiftUI.State(wrappedValue: nil)
    }

    var wrappedValue: Value {
        get { storage.wrappedValue }
        nonmutating set { storage.wrappedValue = newValue }
    }

    var projectedValue: Binding<Value> {
        storage.projectedValue
    }
}

// MARK: - Unified Liquid Glass Design Tokens (Light & Dark Parity)

enum TroveGlassTokens {
    /// Explicitly resolved sRGB ink keyed off SwiftUI `colorScheme` & `colorSchemeContrast`
    /// so icons inside macOS 26 `.glassEffect` / offscreen Light & Dark renders never suffer
    /// AppKit vibrancy / `NSAppearance` tint inversion.
    static func searchChromeInk(_ colorScheme: ColorScheme, _ colorSchemeContrast: ColorSchemeContrast) -> Color {
        if colorScheme == .dark {
            return colorSchemeContrast == .increased
                ? Color(red: 214.0 / 255.0, green: 218.0 / 255.0, blue: 228.0 / 255.0)
                : Color(red: 184.0 / 255.0, green: 189.0 / 255.0, blue: 199.0 / 255.0)
        } else {
            return colorSchemeContrast == .increased
                ? Color(red: 54.0 / 255.0, green: 58.0 / 255.0, blue: 66.0 / 255.0)
                : Color(red: 82.0 / 255.0, green: 87.0 / 255.0, blue: 96.0 / 255.0)
        }
    }

    // Concentric corner radii (macOS 26 HIG: outerR = innerR + inset)
    static let panelRadius: CGFloat = 16
    static let popoverRadius: CGFloat = 16
    static let cardRadius: CGFloat = 12
    static let controlRadius: CGFloat = 8
    static let chipRadius: CGFloat = 8
    static let thumbRadius: CGFloat = 8

    // Panel & rhythm metrics (4pt spatial grid)
    static let panelOuterInset: CGFloat = 8
    static let panelInnerEdgeInset: CGFloat = 4
    static let panelContentPaddingH: CGFloat = 12
    static let panelContentPaddingV: CGFloat = 12
    static let cardPaddingH: CGFloat = 12
    static let cardPaddingV: CGFloat = 12
    static let sectionSpacing: CGFloat = 12

    // Fixed-slot layout discipline (prevents hover-jump & layout jitter; >=24pt interactive slots)
    static let sidebarRowHeight: CGFloat = 28
    static let sidebarChevronSlot: CGFloat = 14
    static let sidebarActionSlot: CGFloat = 24
    static let sidebarIconSlot: CGFloat = 18
    static let toolbarPillHeight: CGFloat = 34
    static let toolbarSearchMinWidth: CGFloat = 260
    static let toolbarSearchIdealWidth: CGFloat = 300
    static let toolbarSearchMaxWidth: CGFloat = 340

    // Column width contracts (kept stable across all filter/fullscreen transitions)
    static let sidebarMinWidth: CGFloat = 204
    static let sidebarIdealWidth: CGFloat = 236
    static let sidebarMaxWidth: CGFloat = 300
    static let inspectorMinWidth: CGFloat = 272
    static let inspectorIdealWidth: CGFloat = 300
    static let inspectorMaxWidth: CGFloat = 360

    private static func dynamicNSColor(
        light: @escaping @Sendable () -> NSColor,
        dark: @escaping @Sendable () -> NSColor,
        highContrastLight: (@Sendable () -> NSColor)? = nil,
        highContrastDark: (@Sendable () -> NSColor)? = nil
    ) -> NSColor {
        NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [
                .accessibilityHighContrastDarkAqua,
                .accessibilityHighContrastAqua,
                .darkAqua,
                .aqua,
            ]) {
            case .accessibilityHighContrastDarkAqua:
                return (highContrastDark ?? dark)()
            case .accessibilityHighContrastAqua:
                return (highContrastLight ?? light)()
            case .darkAqua:
                return dark()
            default:
                return light()
            }
        }
    }

    /// Unified canvas backdrop shared by center stage & margins behind floating glass sidebars.
    static let canvasNSColor: NSColor = dynamicNSColor(
        light: { NSColor(srgbRed: 243.0 / 255.0, green: 243.0 / 255.0, blue: 243.0 / 255.0, alpha: 1.0) },
        dark: { NSColor(srgbRed: 16.0 / 255.0, green: 16.0 / 255.0, blue: 16.0 / 255.0, alpha: 1.0) }
    )

    static let canvasBackground = Color(nsColor: canvasNSColor)

    /// APCA-calibrated secondary metadata/header/count ink on canvas & frosted glass surfaces:
    /// Light `#595E66` (WCAG 5.88:1 on `#F3F3F3`, 6.53:1 on `#FFFFFF`; APCA Lc +75.2 / +82.4),
    /// Dark `#B4B8C2` (WCAG 9.58:1 on `#101010`, 8.57:1 on `#1C1C1E`; APCA Lc -63.5 / -62.4).
    /// Automatically boosts legibility under macOS Increase Contrast (`#3E424A` / `#D4D8E2`).
    static let secondaryText = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(srgbRed: 89.0 / 255.0, green: 94.0 / 255.0, blue: 102.0 / 255.0, alpha: 1.0) },
            dark: { NSColor(srgbRed: 180.0 / 255.0, green: 184.0 / 255.0, blue: 194.0 / 255.0, alpha: 1.0) },
            highContrastLight: { NSColor(srgbRed: 62.0 / 255.0, green: 66.0 / 255.0, blue: 74.0 / 255.0, alpha: 1.0) },
            highContrastDark: { NSColor(srgbRed: 212.0 / 255.0, green: 216.0 / 255.0, blue: 226.0 / 255.0, alpha: 1.0) }
        )
    )

    static let secondaryTextHighContrast = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(srgbRed: 62.0 / 255.0, green: 66.0 / 255.0, blue: 74.0 / 255.0, alpha: 1.0) },
            dark: { NSColor(srgbRed: 212.0 / 255.0, green: 216.0 / 255.0, blue: 226.0 / 255.0, alpha: 1.0) }
        )
    )

    static func secondaryText(for contrast: ColorSchemeContrast) -> Color {
        contrast == .increased ? secondaryTextHighContrast : secondaryText
    }

    /// Luminous inner card fill for genuinely distinct standalone cards (Day-0 welcome, conflict callouts).
    static let innerCardFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 1.0, alpha: 0.48) },
            dark: { NSColor(white: 1.0, alpha: 0.048) }
        )
    )

    static let innerCardHoverFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 1.0, alpha: 0.68) },
            dark: { NSColor(white: 1.0, alpha: 0.082) }
        )
    )

    /// Borderless quiet recessed well fill (histogram, code/OCR blocks, tag/color pills, frameless Inspector groups).
    static let recessedWellFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 0.0, alpha: 0.036) },
            dark: { NSColor(white: 1.0, alpha: 0.056) }
        )
    )

    static let recessedWellHoverFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 0.0, alpha: 0.068) },
            dark: { NSColor(white: 1.0, alpha: 0.092) }
        )
    )

    /// Subtle wash over `.ultraThinMaterial` for the flush native Right Inspector surface.
    static let inspectorSurfaceWash = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 1.0, alpha: 0.26) },
            dark: { NSColor(white: 0.08, alpha: 0.22) }
        )
    )

    /// Whisper-soft borderless translucent input well fill (replaces legacy Aqua roundedBorder boxes).
    static let inputWellFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 0.0, alpha: 0.045) },
            dark: { NSColor(white: 1.0, alpha: 0.065) }
        )
    )

    static let inputWellFocusedFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 1.0, alpha: 0.56) },
            dark: { NSColor(white: 1.0, alpha: 0.095) }
        )
    )

    /// Subtle interactive row / pill hover fill.
    static let rowHoverFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 0.0, alpha: 0.045) },
            dark: { NSColor(white: 1.0, alpha: 0.068) }
        )
    )

    /// Quiet borderless translucent control surface (action pills, compact buttons).
    static let controlSurfaceFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 0.0, alpha: 0.048) },
            dark: { NSColor(white: 1.0, alpha: 0.075) }
        )
    )

    static let controlSurfaceHoverFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 0.0, alpha: 0.088) },
            dark: { NSColor(white: 1.0, alpha: 0.125) }
        )
    )

    /// Active segment thumb inside recessed `TroveGlassSegmentedControl`.
    static let segmentedActiveFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 1.0, alpha: 0.90) },
            dark: { NSColor(white: 1.0, alpha: 0.17) }
        )
    )

    static let rowSelectedFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor.controlAccentColor.withAlphaComponent(0.13) },
            dark: { NSColor.controlAccentColor.withAlphaComponent(0.22) }
        )
    )

    static let rowSelectedBorder = Color(
        nsColor: dynamicNSColor(
            light: { NSColor.controlAccentColor.withAlphaComponent(0.24) },
            dark: { NSColor.controlAccentColor.withAlphaComponent(0.38) }
        )
    )

    /// High-contrast opaque accent pill fill calibrated for WCAG 2.2 AA (>=4.5:1 w/ #FFF, >=3.0:1 vs surfaces) & APCA (|Lc|>=76).
    static let accentPillFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(srgbRed: 0.0 / 255.0, green: 95.0 / 255.0, blue: 204.0 / 255.0, alpha: 1.0) },
            dark: { NSColor(srgbRed: 20.0 / 255.0, green: 112.0 / 255.0, blue: 224.0 / 255.0, alpha: 1.0) }
        )
    )

    static let accentPillHoverFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(srgbRed: 0.0 / 255.0, green: 79.0 / 255.0, blue: 168.0 / 255.0, alpha: 1.0) },
            dark: { NSColor(srgbRed: 24.0 / 255.0, green: 115.0 / 255.0, blue: 227.0 / 255.0, alpha: 1.0) }
        )
    )

    static let specularBorder = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 0.0, alpha: 0.11) },
            dark: { NSColor(white: 1.0, alpha: 0.14) }
        )
    )

    static let specularHoverBorder = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 0.0, alpha: 0.18) },
            dark: { NSColor(white: 1.0, alpha: 0.22) }
        )
    )

    static let specularTopHighlight = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 1.0, alpha: 0.72) },
            dark: { NSColor(white: 1.0, alpha: 0.14) }
        )
    )

    /// High-contrast 1.5pt focus stroke for active inputs (WCAG 1.4.11 >=3.0:1 in both Light & Dark modes).
    static let focusHairline = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(srgbRed: 0.0 / 255.0, green: 95.0 / 255.0, blue: 204.0 / 255.0, alpha: 0.90) },
            dark: { NSColor(srgbRed: 59.0 / 255.0, green: 155.0 / 255.0, blue: 255.0 / 255.0, alpha: 0.92) }
        )
    )

    static let hairlineDivider = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 0.0, alpha: 0.07) },
            dark: { NSColor(white: 1.0, alpha: 0.085) }
        )
    )

    static let footerDockFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 1.0, alpha: 0.24) },
            dark: { NSColor(white: 1.0, alpha: 0.03) }
        )
    )

    static let panelShadow = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 0.0, alpha: 0.065) },
            dark: { NSColor(white: 0.0, alpha: 0.34) }
        )
    )

    // Adaptive stage (Lightbox / Compare / Survey) glass tokens (Light & Dark parity)
    static let darkStageSurfaceFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 0.0, alpha: 0.055) },
            dark: { NSColor(white: 1.0, alpha: 0.085) }
        )
    )
    static let darkStageHoverFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 0.0, alpha: 0.11) },
            dark: { NSColor(white: 1.0, alpha: 0.16) }
        )
    )
    static let darkStageBorder = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 0.0, alpha: 0.10) },
            dark: { NSColor(white: 1.0, alpha: 0.18) }
        )
    )
    static let darkStageTint = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 1.0, alpha: 0.34) },
            dark: { NSColor(white: 0.0, alpha: 0.24) }
        )
    )
    static let stageDivider = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 0.0, alpha: 0.11) },
            dark: { NSColor(white: 1.0, alpha: 0.18) }
        )
    )
    static let stageWellFill = Color(
        nsColor: dynamicNSColor(
            light: { NSColor(white: 0.0, alpha: 0.036) },
            dark: { NSColor(white: 1.0, alpha: 0.04) }
        )
    )
}

extension LightboxStageBackground {
    /// Resolves the local SwiftUI `ColorScheme` for the review stage (Lightbox / Compare / Survey).
    /// Always applied via `.environment(\.colorScheme, ...)` so it NEVER mutates host `NSWindow.appearance`.
    func resolvedColorScheme(for systemScheme: ColorScheme) -> ColorScheme {
        switch self {
        case .auto:
            return systemScheme
        case .black:
            return .dark
        case .midGray:
            return systemScheme
        case .lightGray:
            return .light
        }
    }

    func resolvedBackdropColor(for systemScheme: ColorScheme) -> Color {
        switch self {
        case .auto:
            return systemScheme == .dark ? Color.black.opacity(0.94) : TroveGlassTokens.canvasBackground
        case .black:
            return Color.black.opacity(0.94)
        case .midGray:
            return Color(white: 0.50)
        case .lightGray:
            return Color(white: 0.88)
        }
    }

    func resolvedMetalBackdropStyle(for systemScheme: ColorScheme, checkerboard: Bool) -> StageBackdropStyle {
        if checkerboard {
            return resolvedColorScheme(for: systemScheme) == .dark ? .checkerboard : .lightCheckerboard
        }
        switch self {
        case .auto:
            return systemScheme == .dark ? .black : .lightCanvas
        case .black:
            return .black
        case .midGray:
            return .midGray
        case .lightGray:
            return .lightGray
        }
    }
}

// MARK: - Restrained Micro-Interaction Motion Tokens

enum TroveMotion {
    /// Crisp hover highlight & subtle opacity shifts.
    static let hover: Animation = .easeOut(duration: 0.12)
    /// Tactile micro-press feedback.
    static let press: Animation = .easeOut(duration: 0.08)
    /// Fast, critically-damped selection & segmented highlight transitions (zero gimmicky bounce).
    static let selection: Animation = .spring(response: 0.22, dampingFraction: 0.88)
    /// Smooth accordion / section disclosure rotation & reveal.
    static let disclosure: Animation = .spring(response: 0.24, dampingFraction: 0.90)
    /// Floating panel / filter bar / shelf / toast enter & exit.
    static let panelReveal: Animation = .spring(response: 0.26, dampingFraction: 0.90)
    /// Calm state badge / copy checkmark confirmation transitions.
    static let subtleState: Animation = .easeInOut(duration: 0.16)

    static func resolve(_ animation: Animation, enabled: Bool = true, reduceMotion: Bool) -> Animation? {
        (enabled && !reduceMotion) ? animation : nil
    }
}

// MARK: - Window Chrome & macOS 26/27 Liquid Glass Helpers

struct WindowChromeConfigurator: NSViewRepresentable {
    final class Coordinator {
        weak var configuredWindow: NSWindow?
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
                Self.applyChrome(win, coordinator: coordinator)
            } else {
                coordinator.configuredWindow = nil
            }
        }
        return v
    }

    func updateNSView(_ nsView: TroveSafeWindowObserverView, context: Context) {
        if let win = nsView.liveWindow {
            Self.applyChrome(win, coordinator: context.coordinator)
        } else {
            context.coordinator.configuredWindow = nil
        }
    }

    static func dismantleNSView(_ nsView: TroveSafeWindowObserverView, coordinator: Coordinator) {
        nsView.teardownObserver()
        coordinator.configuredWindow = nil
    }

    @MainActor
    private static func applyChrome(_ win: NSWindow, coordinator: Coordinator) {
        guard coordinator.configuredWindow !== win else { return }
        coordinator.configuredWindow = win

        if win.titlebarSeparatorStyle != .none {
            win.titlebarSeparatorStyle = .none
        }
        if win.toolbarStyle != .unified {
            win.toolbarStyle = .unified
        }

        if let rootVC = win.contentViewController {
            harmonizeSplitViewControllers(from: rootVC)
            DispatchQueue.main.async { [weak win] in
                guard let w = win, let vc = w.contentViewController else { return }
                harmonizeSplitViewControllers(from: vc)
            }
        }
    }

    @MainActor
    private static func harmonizeSplitViewControllers(from vc: NSViewController, depth: Int = 0) {
        guard depth < 8 else { return }
        if let svc = vc as? NSSplitViewController {
            for item in svc.splitViewItems {
                if item.titlebarSeparatorStyle != .none {
                    item.titlebarSeparatorStyle = .none
                }
            }
        }
        for child in vc.children {
            harmonizeSplitViewControllers(from: child, depth: depth + 1)
        }
    }
}

#if TROVE_SDK_26
@available(macOS 26.0, *)
private final class NonHitTestingGlassEffectView: NSGlassEffectView {
    var isCapsule: Bool = true

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        layer?.cornerCurve = .continuous
        if isCapsule {
            let targetR = bounds.height * 0.5
            if abs(cornerRadius - targetR) > 0.25 {
                cornerRadius = targetR
            }
        }
    }
}

@available(macOS 26.0, *)
private struct TroveNativeGlassBackdrop: NSViewRepresentable {
    let isCapsule: Bool
    let cornerRadius: CGFloat
    let interactive: Bool
    let tint: Color?
    var glassStyle: NSGlassEffectView.Style = .regular

    final class Coordinator {
        var lastIsCapsule: Bool = true
        var lastCornerRadius: CGFloat = 0
        var lastInteractive: Bool = false
        var lastTint: Color? = nil
        var lastStyle: NSGlassEffectView.Style = .regular
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NonHitTestingGlassEffectView {
        let view = NonHitTestingGlassEffectView()
        view.isCapsule = isCapsule
        view.style = glassStyle
        view.focusRingType = .none
        let empty = NSView()
        empty.wantsLayer = true
        empty.focusRingType = .none
        view.contentView = empty
        if !isCapsule {
            view.cornerRadius = cornerRadius
        }
        view.tintColor = tint.map { NSColor($0) }
        #if TROVE_SDK_27
        if #available(macOS 27.0, *) {
            view.effectIsInteractive = interactive
        }
        #endif
        let c = context.coordinator
        c.lastIsCapsule = isCapsule
        c.lastCornerRadius = cornerRadius
        c.lastInteractive = interactive
        c.lastTint = tint
        c.lastStyle = glassStyle
        return view
    }

    func updateNSView(_ nsView: NonHitTestingGlassEffectView, context: Context) {
        let c = context.coordinator
        if c.lastStyle != glassStyle {
            c.lastStyle = glassStyle
            nsView.style = glassStyle
        }
        if c.lastIsCapsule != isCapsule {
            c.lastIsCapsule = isCapsule
            nsView.isCapsule = isCapsule
            nsView.needsLayout = true
        }
        if !isCapsule && abs(c.lastCornerRadius - cornerRadius) > 0.25 {
            c.lastCornerRadius = cornerRadius
            nsView.cornerRadius = cornerRadius
        }
        if c.lastTint != tint {
            c.lastTint = tint
            nsView.tintColor = tint.map { NSColor($0) }
        }
        if c.lastInteractive != interactive {
            c.lastInteractive = interactive
            #if TROVE_SDK_27
            if #available(macOS 27.0, *) {
                nsView.effectIsInteractive = interactive
            }
            #endif
        }
    }
}
#endif

// MARK: - Specular Rim & Panel Chrome Helpers

enum TroveGlassPanelEdge: Sendable {
    /// Left Sidebar inside NavigationSplitView.
    case leading
    /// Right Inspector inside .inspector.
    case trailing
    /// Popovers & transient floating panels.
    case floating
}

private struct TroveSpecularRimOverlay: View {
    let cornerRadius: CGFloat
    var borderTint: Color? = nil
    var lineWidth: CGFloat = 0.65
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if let borderTint {
            shape.strokeBorder(borderTint, lineWidth: lineWidth)
                .allowsHitTesting(false)
        } else {
            let isDark = colorScheme == .dark
            let topColor = isDark ? Color.white.opacity(0.20) : Color.white.opacity(0.85)
            let midColor = isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.075)
            let botColor = isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.10)
            shape.strokeBorder(
                LinearGradient(
                    colors: [topColor, midColor, botColor],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: lineWidth
            )
            .allowsHitTesting(false)
        }
    }
}

private struct TroveGlassPanelModifier: ViewModifier {
    let edge: TroveGlassPanelEdge

    func body(content: Content) -> some View {
        switch edge {
        case .leading:
            // Let macOS 26/27 NavigationSplitView render its authentic full-height floating Liquid Glass sidebar
            // with traffic lights naturally integrated — zero fake inset box or opaque grey moat.
            content
                .scrollContentBackground(.hidden)
                .troveSoftVerticalScrollEdges()
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        case .trailing:
            // Flush, calm, seamless native translucent inspector surface filling edge-to-edge under the toolbar
            // with a single whisper-thin 0.5pt leading hairline — zero grey trench, zero white card box.
            content
                .scrollContentBackground(.hidden)
                .troveSoftVerticalScrollEdges()
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .overlay(TroveGlassTokens.inspectorSurfaceWash)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(TroveGlassTokens.hairlineDivider)
                        .frame(width: 0.5)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
        case .floating:
            content
                .scrollContentBackground(.hidden)
                .troveSoftTopScrollEdge()
        }
    }
}

private struct TroveMotionModifier<V: Equatable>: ViewModifier {
    let animation: Animation
    let value: V
    let enabled: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(TroveMotion.resolve(animation, enabled: enabled, reduceMotion: reduceMotion), value: value)
    }
}

/// Hairline separator tuned for translucent Liquid Glass panels.
struct TroveGlassDivider: View {
    var inset: CGFloat = 0

    var body: some View {
        Rectangle()
            .fill(TroveGlassTokens.hairlineDivider)
            .frame(height: 0.5)
            .padding(.horizontal, inset)
            .accessibilityHidden(true)
    }
}

/// Tactile, restrained press feedback button style (zero blue focus ring, zero layout jitter).
struct TroveRestrainedPressButtonStyle: ButtonStyle {
    var enableScale: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect((enableScale && !reduceMotion && configuration.isPressed) ? 0.97 : 1.0)
            .opacity(configuration.isPressed ? 0.82 : 1.0)
            .animation(reduceMotion ? nil : TroveMotion.press, value: configuration.isPressed)
    }
}

/// System controls draw these borders themselves. Match the preference on custom controls.
struct TroveControlOutline: View {
    let radius: CGFloat
    var focused = false
    var selected = false
    var idleColor: Color = .clear
    var idleWidth: CGFloat = 0.6

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    #if TROVE_SDK_27
    @Environment(\.accessibilityShowBorders) private var showBorders
    #else
    @Environment(\.accessibilityShowButtonShapes) private var showBorders
    #endif

    var body: some View {
        let strong = contrast == .increased || showBorders
        let emphasize = selected && (strong || differentiate)
        if focused || strong || emphasize || idleColor != .clear {
            let color = focused ? TroveGlassTokens.focusHairline
                : emphasize ? Color.primary : strong ? Color.secondary : idleColor
            let width: CGFloat = focused || emphasize ? 2 : strong ? 1 : idleWidth
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(color, lineWidth: width)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Unified Liquid Glass View Modifiers

extension View {
    /// Page navigation is distinct from a segmented choice of values on macOS 27.
    @ViewBuilder
    func troveTabPicker() -> some View {
        #if TROVE_SDK_27
        if #available(macOS 27, *) {
            pickerStyle(.tabs)
        } else {
            pickerStyle(.segmented)
        }
        #else
        pickerStyle(.segmented)
        #endif
    }

    /// Keep text and controls in the normal color scheme above the palette material.
    func trovePaletteSurface() -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return self
            .background(.regularMaterial, in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.7).allowsHitTesting(false))
            .shadow(color: .black.opacity(0.22), radius: 24, y: 10)
    }

    /// Floating Liquid Glass filter capsule backed by `NSGlassEffectView` (preserves `LiveUITest` glass detection).
    @ViewBuilder
    func troveFilterBarGlassCapsule(interactive: Bool = false, tint: Color? = nil) -> some View {
        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            self.background(
                TroveNativeGlassBackdrop(
                    isCapsule: true,
                    cornerRadius: 0,
                    interactive: interactive,
                    tint: tint
                )
            )
        } else {
            self.troveLegacyGlassCapsuleFallback()
        }
        #else
        self.troveLegacyGlassCapsuleFallback()
        #endif
    }

    @ViewBuilder
    func troveGlassCapsule(interactive: Bool = false, tint: Color? = nil) -> some View {
        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            let base = interactive ? Glass.regular.interactive(true) : Glass.regular
            let styled = tint.map { base.tint($0) } ?? base
            self.glassEffect(styled, in: .capsule)
        } else {
            self.troveLegacyGlassCapsuleFallback()
        }
        #else
        self.troveLegacyGlassCapsuleFallback()
        #endif
    }

    private func troveLegacyGlassCapsuleFallback() -> some View {
        self
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.75)
            )
    }

    @ViewBuilder
    func troveGlassRoundedRect(cornerRadius: CGFloat = 16, interactive: Bool = false, tint: Color? = nil) -> some View {
        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            let base = interactive ? Glass.regular.interactive(true) : Glass.regular
            let styled = tint.map { base.tint($0) } ?? base
            self.glassEffect(styled, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            self.troveLegacyGlassRoundedRectFallback(cornerRadius: cornerRadius)
        }
        #else
        self.troveLegacyGlassRoundedRectFallback(cornerRadius: cornerRadius)
        #endif
    }

    private func troveLegacyGlassRoundedRectFallback(cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background(.ultraThinMaterial, in: shape)
            .overlay(shape.strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.75))
    }

    /// Unified floating Liquid Glass panel chrome for Left Sidebar (`.leading`), Right Inspector (`.trailing`), and Popovers (`.floating`).
    func troveGlassPanel(edge: TroveGlassPanelEdge) -> some View {
        self.modifier(TroveGlassPanelModifier(edge: edge))
    }

    /// Translucent standalone card for genuinely distinct surfaces (Day-0 welcome cards, alert callouts, popovers).
    func troveGlassCard(
        cornerRadius: CGFloat = TroveGlassTokens.cardRadius,
        tint: Color? = nil,
        borderTint: Color? = nil
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background {
                ZStack {
                    shape.fill(TroveGlassTokens.innerCardFill)
                    if let tint {
                        shape.fill(tint)
                    }
                }
            }
            .overlay(
                TroveSpecularRimOverlay(cornerRadius: cornerRadius, borderTint: borderTint, lineWidth: 0.5)
            )
    }

    /// Quiet, borderless recessed translucent well (histogram, OCR/prompt text blocks, inline banners, frameless chips).
    func troveRecessedWell(
        cornerRadius: CGFloat = TroveGlassTokens.controlRadius,
        tint: Color? = nil
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background {
                ZStack {
                    shape.fill(TroveGlassTokens.recessedWellFill)
                    if let tint {
                        shape.fill(tint)
                    }
                }
            }
    }

    /// Feather-light frosted footer dock backing (prevents scrolled rows from colliding with bottom status strips without heavy slabs).
    func troveGlassFooterDock() -> some View {
        self
            .background {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay(TroveGlassTokens.footerDockFill)
            }
            .overlay(alignment: .top) {
                TroveGlassDivider()
            }
    }

    /// Adaptive-stage Liquid Glass capsule for Lightbox / Compare / Survey overlays.
    /// Keep `interactive: false` on multi-button container bars to prevent whole-capsule Liquid Glass
    /// jelly deformation when pressing a single button inside; reserve `interactive: true` for single-action pills.
    func troveDarkStageGlassPill(interactive: Bool = false, tint: Color? = nil) -> some View {
        self.modifier(TroveStageGlassShapeModifier(shape: Capsule(), interactive: interactive, tint: tint, shadowRadius: 8, shadowY: 2))
    }

    /// Adaptive-stage Liquid Glass rounded surface for Lightbox / Compare / Survey panels & minimaps.
    func troveDarkStageGlassCard(cornerRadius: CGFloat = 16, interactive: Bool = false, tint: Color? = nil) -> some View {
        self.modifier(
            TroveStageGlassShapeModifier(
                shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
                interactive: interactive,
                tint: tint,
                shadowRadius: 10,
                shadowY: 3
            )
        )
    }

    /// For fields with a focus indicator around their entire input group.
    func troveNoFocusRing() -> some View {
        self.troveFocusEffectDisabled(true)
    }

    /// Custom input fields keep a visible focus indicator and honor Show Borders.
    func troveFocusHairline(
        isFocused: Bool,
        cornerRadius: CGFloat = TroveGlassTokens.controlRadius,
        idleBorder: Color = .clear
    ) -> some View {
        overlay {
            TroveControlOutline(radius: cornerRadius, focused: isFocused, idleColor: idleBorder, idleWidth: 0.5)
        }
    }

    @ViewBuilder
    func troveGlassID<ID: Hashable & Sendable>(_ id: ID?, in namespace: Namespace.ID) -> some View {
        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            self.glassEffectID(id, in: namespace)
        } else {
            self
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func troveSoftTopScrollEdge() -> some View {
        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func troveSoftVerticalScrollEdges() -> some View {
        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Automatically honors macOS `accessibilityReduceMotion` and optional `displayOptions.enableAnimations`.
    func troveMotion<V: Equatable>(_ animation: Animation, value: V, enabled: Bool = true) -> some View {
        self.modifier(TroveMotionModifier(animation: animation, value: value, enabled: enabled))
    }

    /// Unified animation gate honoring both `displayOptions.enableAnimations` and macOS `accessibilityReduceMotion`.
    func troveAnimation<V: Equatable>(
        _ animation: Animation?,
        value: V,
        enabled: Bool,
        reduceMotion: Bool
    ) -> some View {
        self.animation((enabled && !reduceMotion) ? animation : nil, value: value)
    }
}

@MainActor
func troveWithAnimation(_ animation: Animation, _ body: () -> Void) {
    troveWithAnimation(enabled: true, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, animation, body)
}

@MainActor
func troveWithAnimation(
    enabled: Bool,
    reduceMotion: Bool,
    _ animation: Animation? = .default,
    _ body: () -> Void
) {
    if enabled && !reduceMotion {
        withAnimation(animation, body)
    } else {
        body()
    }
}

private struct TroveStageGlassShapeModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let interactive: Bool
    let tint: Color?
    let shadowRadius: CGFloat
    let shadowY: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let isDark = (colorScheme == .dark)
        if reduceTransparency {
            content
                .background(Color(nsColor: .controlBackgroundColor), in: shape)
                .overlay(
                    shape
                        .strokeBorder(
                            Color(nsColor: .separatorColor),
                            lineWidth: contrast == .increased ? 1.5 : 1.0
                        )
                        .allowsHitTesting(false)
                )
        } else {
            #if TROVE_SDK_26
            if #available(macOS 26.0, *) {
                let base = interactive ? Glass.regular.interactive(true) : Glass.regular
                let effectiveTint: Color? = tint ?? (isDark ? Color.black.opacity(0.24) : nil)
                let styled = effectiveTint.map { base.tint($0) } ?? base
                content
                    .glassEffect(styled, in: shape)
            } else {
                legacyStageGlass(content: content, isDark: isDark)
            }
            #else
            legacyStageGlass(content: content, isDark: isDark)
            #endif
        }
    }

    private func legacyStageGlass(content: Content, isDark: Bool) -> some View {
        let fallbackTint = tint ?? (isDark ? Color.black.opacity(0.24) : Color.white.opacity(0.36))
        return content
            .background(isDark ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(.regularMaterial), in: shape)
            .background(fallbackTint, in: shape)
            .overlay(
                shape
                    .strokeBorder(
                        isDark ? Color.white.opacity(0.18) : Color.black.opacity(0.10),
                        lineWidth: contrast == .increased ? 1.25 : 0.6
                    )
                    .allowsHitTesting(false)
            )
            .shadow(color: isDark ? .clear : Color.black.opacity(0.07), radius: shadowRadius, y: shadowY)
    }
}

struct TroveGlassContainer<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat = 8, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}

// MARK: - Wrapping FlowLayout (Tags & Folder Chips)

struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? 280
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowH: CGFloat = 0
        var usedW: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(ProposedViewSize(width: maxW, height: nil))
            if x > 0 && x + sz.width > maxW {
                x = 0
                y += rowH + lineSpacing
                rowH = 0
            }
            usedW = max(usedW, x + sz.width)
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
        return CGSize(width: min(maxW, usedW), height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowH: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if x > bounds.minX && x + sz.width > bounds.maxX {
                x = bounds.minX
                y += rowH + lineSpacing
                rowH = 0
            }
            sub.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: sz.width, height: sz.height)
            )
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
    }
}
