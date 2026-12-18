import AppKit
import SwiftUI

// MARK: - Filter Bar Micro-Components (Secondary-Click Bridge, Tri-State Rows, Hover-Aware Slots)

/// Non-intrusive AppKit bridge that intercepts mouse right-click, trackpad two-finger click/tap,
/// and Control+Left-click while passing all normal left clicks, hover tracking, scroll wheel events,
/// and VoiceOver accessibility directly through to the underlying SwiftUI controls.
struct FilterSecondaryClickOverlay: NSViewRepresentable {
    let onSecondaryClick: () -> Void

    final class InterceptView: NSView {
        var onSecondaryClick: (() -> Void)?
        private var trackingControlClick = false

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            let isSecondary = event.type == .rightMouseDown
                || event.type == .rightMouseUp
                || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
                || (event.type == .leftMouseUp && trackingControlClick)
            guard isSecondary else { return nil }
            let local = convert(point, from: superview)
            return bounds.contains(local) ? self : nil
        }

        override func rightMouseDown(with event: NSEvent) {
            // Claim the gesture so parent menus do not hijack; action fires cleanly on rightMouseUp inside bounds.
        }

        override func rightMouseUp(with event: NSEvent) {
            let pt = convert(event.locationInWindow, from: nil)
            if bounds.contains(pt) {
                onSecondaryClick?()
            }
        }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) {
                trackingControlClick = true
                return
            }
            super.mouseDown(with: event)
        }

        override func mouseUp(with event: NSEvent) {
            if trackingControlClick {
                trackingControlClick = false
                let pt = convert(event.locationInWindow, from: nil)
                if bounds.contains(pt) {
                    onSecondaryClick?()
                }
                return
            }
            super.mouseUp(with: event)
        }
    }

    func makeNSView(context: Context) -> InterceptView {
        let v = InterceptView(frame: .zero)
        v.onSecondaryClick = onSecondaryClick
        v.setAccessibilityElement(false)
        return v
    }

    func updateNSView(_ nsView: InterceptView, context: Context) {
        nsView.onSecondaryClick = onSecondaryClick
    }
}

enum FilterRowSelectionState: Equatable {
    case none
    case included
    case excluded
}

struct FilterPopoverHeader: View {
    let title: String
    let canClear: Bool
    let onClear: () -> Void

    var body: some View {
        HStack {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            if canClear {
                Button(TroveL10n.t("action.clear", fallback: "清除"), action: onClear)
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
            }
        }
    }
}

struct FilterPopoverHintFooter: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "hand.tap")
                .font(.system(size: 9.5, weight: .medium))
            Text(TroveL10n.t("filterbar.dual_click_hint", fallback: "左键包含 · 右键 / ⌥点按排除"))
                .font(.caption2)
        }
        .foregroundStyle(.tertiary)
        .padding(.top, 2)
    }
}

struct FilterColorHarmonyFooter: View {
    let appState: AppState
    @ObservedObject var searchDSL: SearchDSLStore
    @ObservedObject var selectionState: SelectionState
    let harmonyHexes: [String]
    let onExtractFromItem: (UInt32) -> Void

    var body: some View {
        if searchDSL.filters.colorHex != nil || !harmonyHexes.isEmpty || selectionState.primarySelectedIndex != nil {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                if let primaryHex = searchDSL.filters.colorHex {
                    HStack(spacing: 6) {
                        Text(TroveL10n.t("filterbar.color.harmony_label", fallback: "配色组合"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        let allHexes = [primaryHex] + harmonyHexes
                        ForEach(allHexes, id: \.self) { hex in
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(TroveFormat.colorFromName(hex) ?? Color.accentColor)
                                    .frame(width: 9, height: 9)
                                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.5))
                                Text(hex.uppercased())
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                Button {
                                    if hex.caseInsensitiveCompare(primaryHex) == .orderedSame {
                                        if let nextFirst = appState.searchDSL.harmonyColorHexes.first {
                                            appState.filters.colorHex = nextFirst
                                            appState.searchDSL.harmonyColorHexes.removeFirst()
                                        } else {
                                            appState.filters.colorHex = nil
                                        }
                                    } else {
                                        appState.searchDSL.removeHarmonyColor(hex)
                                    }
                                    appState.runQueryAndLayout()
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(TroveL10n.f("filterbar.chip.remove_a11y", fallback: "移除筛选条件 %@", hex.uppercased()))
                                .help(TroveL10n.f("filterbar.chip.remove_a11y", fallback: "移除筛选条件 %@", hex.uppercased()))
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                        }
                        if harmonyHexes.count < 2 {
                            Text(TroveL10n.t("filterbar.color.harmony_shift_hint", fallback: "⇧点按色块可叠加"))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                if let primaryIdx = selectionState.primarySelectedIndex {
                    Button {
                        onExtractFromItem(primaryIdx)
                    } label: {
                        Label(
                            TroveL10n.t("filterbar.color.extract_selected_palette", fallback: "从选中素材吸取主色板"),
                            systemImage: "swatchpalette"
                        )
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

struct FilterTriStateRow: View {
    let title: String
    let icon: String?
    let count: Int?
    let state: FilterRowSelectionState
    var includeDisabled: Bool = false
    var excludeDisabled: Bool = false
    let onInclude: () -> Void
    let onExclude: () -> Void

    @ViewState private var isHovered: Bool = false

    private var rowFill: Color {
        switch state {
        case .included:
            return TroveGlassTokens.rowSelectedFill
        case .excluded:
            return Color.orange.opacity(isHovered ? 0.20 : 0.14)
        case .none:
            return isHovered ? TroveGlassTokens.rowHoverFill : Color.clear
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                if NSEvent.modifierFlags.contains(.option) {
                    if !excludeDisabled { onExclude() }
                } else {
                    if !includeDisabled { onInclude() }
                }
            } label: {
                HStack(spacing: 7) {
                    ZStack {
                        switch state {
                        case .included:
                            Image(systemName: "checkmark")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(Color.accentColor)
                        case .excluded:
                            Image(systemName: "minus.circle.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Color.orange)
                        case .none:
                            if let icon {
                                Image(systemName: icon)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(width: 15, height: 15)

                    Text(title)
                        .font(.callout.weight(state == .none ? .regular : .medium))
                        .strikethrough(state == .excluded, color: Color.orange.opacity(0.7))
                        .foregroundStyle(state == .excluded ? Color.orange : Color.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if let count {
                        Text(TroveFormat.count(count))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(TroveGlassTokens.secondaryText)
                    }
                }
                .padding(.leading, 6)
                .padding(.trailing, 2)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(includeDisabled && excludeDisabled)

            // Fixed-slot trailing exclude action button (zero layout jitter on hover; full keyboard/VoiceOver access)
            let exclActionText = state == .excluded
                ? TroveL10n.f("filterbar.excl.chip_remove_help", fallback: "取消排除「%@」", title)
                : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", title)
            Button {
                onExclude()
            } label: {
                Image(systemName: state == .excluded ? "minus.circle.fill" : "minus.circle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(state == .excluded ? Color.orange : Color.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(excludeDisabled)
            .opacity(excludeDisabled ? 0 : ((state == .excluded || isHovered) ? 1.0 : 0.0))
            .accessibilityLabel(exclActionText)
            .help(exclActionText)
        }
        .padding(.trailing, 4)
        .background(
            rowFill,
            in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
        )
        .overlay(
            Group {
                if !excludeDisabled {
                    FilterSecondaryClickOverlay {
                        onExclude()
                    }
                    .accessibilityHidden(true)
                }
            }
        )
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered)
    }
}

struct FilterChipVisual: View {
    let title: String?
    let systemImage: String
    var chevronImage: String = "chevron.down"
    let isActive: Bool
    var warningTint: Bool = false
    var excludeBadgeCount: Int = 0

    @ViewState private var isHovered: Bool = false

    private var activeTint: Color {
        warningTint ? Color.orange : Color.accentColor
    }

    var body: some View {
        HStack(spacing: 3.5) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
            if let title {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
            if excludeBadgeCount > 0 {
                Text("−\(excludeBadgeCount)")
                    .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                    .foregroundStyle(Color.orange)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 0.5)
                    .background(Color.orange.opacity(0.16), in: Capsule())
            }
            Image(systemName: chevronImage)
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .foregroundStyle(isActive ? activeTint : Color.primary)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 4)
        .background(
            isActive
                ? activeTint.opacity(isHovered ? 0.20 : 0.14)
                : (isHovered ? TroveGlassTokens.rowHoverFill : Color.clear),
            in: Capsule()
        )
        .contentShape(Capsule())
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered)
    }
}

struct FilterActionCapsuleButton: View {
    let title: String?
    let systemImage: String
    let isDisabled: Bool
    let action: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .medium))
                if let title {
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, title == nil ? 0 : 8)
            .frame(minWidth: 26, minHeight: 26)
            .background(
                (isHovered && !isDisabled) ? TroveGlassTokens.rowHoverFill : Color.clear,
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .disabled(isDisabled)
        .fixedSize()
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered)
    }
}

struct FilterColorSwatchButton: View {
    let color: Color
    let isSelected: Bool
    let isExcluded: Bool
    let useDarkCheckmark: Bool
    let animationsEnabled: Bool
    var scentRatio: Double? = nil
    var scentCount: Int? = nil
    let accessibilityLabelText: String
    let helpText: String
    let onInclude: () -> Void
    let onExclude: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var isHovered: Bool = false

    var body: some View {
        let clampedRatio = scentRatio.map { max(0.0, min(1.0, $0)) }
        let isDepleted = (scentCount == 0 && !isSelected && !isExcluded)

        return Button {
            if NSEvent.modifierFlags.contains(.option) {
                onExclude()
            } else {
                onInclude()
            }
        } label: {
            VStack(spacing: 2) {
                ZStack {
                    if isSelected {
                        Circle()
                            .strokeBorder(Color.accentColor, lineWidth: 1.5)
                            .frame(width: 17.5, height: 17.5)
                    } else if isExcluded {
                        Circle()
                            .strokeBorder(Color.orange, lineWidth: 1.5)
                            .frame(width: 17.5, height: 17.5)
                    }

                    Circle()
                        .fill(color)
                        .frame(width: 13, height: 13)
                        .opacity(isExcluded ? 0.42 : (isDepleted ? 0.36 : 1.0))
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    isExcluded
                                        ? Color.orange.opacity(0.85)
                                        : Color.primary.opacity(isHovered ? 0.42 : 0.28),
                                    lineWidth: 0.75
                                )
                        )
                        .overlay(
                            Group {
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 7, weight: .bold))
                                        .foregroundStyle(useDarkCheckmark ? Color.black.opacity(0.85) : Color.white)
                                } else if isExcluded {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 7, weight: .heavy))
                                        .foregroundStyle(useDarkCheckmark ? Color.black.opacity(0.9) : Color.white)
                                }
                            }
                        )
                        .scaleEffect((isHovered && !reduceMotion && animationsEnabled) ? 1.12 : 1.0)
                }
                .frame(width: 18, height: 18)

                // Scented Widget distribution micro-bar (2.5pt tall, fits cleanly inside 34pt Pill 2)
                if let ratio = clampedRatio {
                    ZStack(alignment: .leading) {
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.10))
                            .frame(width: 13, height: 2.5)
                        if ratio > 0.001 {
                            Capsule(style: .continuous)
                                .fill((isExcluded ? Color.orange : color).opacity(isSelected ? 1.0 : (isExcluded ? 0.55 : 0.85)))
                                .frame(width: max(2.5, 13.0 * CGFloat(ratio)), height: 2.5)
                        }
                    }
                    .frame(width: 13, height: 2.5)
                    .accessibilityHidden(true)
                }
            }
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(
            FilterSecondaryClickOverlay {
                onExclude()
            }
            .accessibilityHidden(true)
        )
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityValue(scentCount.map { TroveFormat.count($0) } ?? "")
        .help(helpText)
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
        .troveMotion(TroveMotion.subtleState, value: isSelected || isExcluded, enabled: animationsEnabled)
    }
}
