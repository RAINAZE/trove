import AppKit
import SwiftUI

// MARK: - Inspector controls

struct InspectorReviewRow<Control: View>: View {
    let title: String
    let mixed: Bool
    @ViewBuilder let control: () -> Control

    private var heading: some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if mixed {
                Text(TroveL10n.t("inspector.s2.batch.mixed_badge", fallback: "混合"))
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            }
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                heading
                Spacer(minLength: 8)
                control().fixedSize()
            }
            VStack(alignment: .leading, spacing: 5) {
                heading
                control()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct InspectorHeroActionPill: View, Equatable {
    let itemIdx: UInt32
    let title: String
    let systemImage: String
    var isDisabled: Bool = false
    let action: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.itemIdx == rhs.itemIdx
            && lhs.title == rhs.title
            && lhs.systemImage == rhs.systemImage
            && lhs.isDisabled == rhs.isDisabled
    }

    @ViewState private var isHovered: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6.5, style: .continuous)
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .medium))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity)
            .frame(height: 24)
            .background(
                (isHovered && !isDisabled) ? TroveGlassTokens.controlSurfaceHoverFill : TroveGlassTokens.controlSurfaceFill,
                in: shape
            )
            .contentShape(shape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle())
        .accessibilityLabel(title)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.42 : 1.0)
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered)
    }
}

struct InspectorClickableInfoRow: View, Equatable {
    let label: String
    let value: String
    var systemImage: String = "line.3.horizontal.decrease.circle"
    var monospaced: Bool = false
    let tooltip: String
    var animationsEnabled: Bool = true
    var actionKey: String = ""
    let action: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.label == rhs.label
            && lhs.value == rhs.value
            && lhs.systemImage == rhs.systemImage
            && lhs.monospaced == rhs.monospaced
            && lhs.tooltip == rhs.tooltip
            && lhs.animationsEnabled == rhs.animationsEnabled
            && lhs.actionKey == rhs.actionKey
    }

    @ViewState private var isHovered: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(minWidth: 58, alignment: .leading)
            Spacer(minLength: 4)
            Button(action: action) {
                HStack(spacing: 4) {
                    Text(value)
                        .font(monospaced ? .caption.monospacedDigit() : .caption)
                        .foregroundStyle(Color.accentColor)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                    Image(systemName: systemImage)
                        .font(.system(size: 10))
                        .foregroundStyle(Color.accentColor.opacity(isHovered ? 1.0 : 0.78))
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(isHovered ? TroveGlassTokens.rowHoverFill : Color.clear, in: shape)
                .contentShape(shape)
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .onHover { isHovered = $0 }
            .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
            .help(tooltip)
            .accessibilityLabel("\(label) \(value)")
            .accessibilityHint(tooltip)
        }
        .padding(.vertical, 1)
    }
}
