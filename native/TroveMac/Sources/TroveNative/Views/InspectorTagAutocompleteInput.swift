import AppKit
import SwiftUI

// MARK: - Tag Autocomplete Dropdown Input (Single & Batch Inspector, Borderless Liquid Glass)

struct InspectorTagAutocompleteInput: View {
    @ObservedObject var appState: AppState
    @Binding var text: String
    let excludingTags: Set<String>
    let placeholder: String
    let isDisabled: Bool
    let helpText: String
    let onCommitTags: ([String]) -> Void

    @FocusState private var isFocused: Bool
    @ViewState private var isHovered: Bool = false
    @ViewState private var highlightedIndex: Int = -1
    @ViewState private var dismissedForText: String? = nil

    private var activeToken: String {
        let separators = CharacterSet(charactersIn: ",，\n")
        if let range = text.rangeOfCharacter(from: separators, options: .backwards) {
            return String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var precedingTags: [String] {
        let separators = CharacterSet(charactersIn: ",，\n")
        guard let range = text.rangeOfCharacter(from: separators, options: .backwards) else {
            return []
        }
        return TroveFormat.parseTags(String(text[..<range.lowerBound]))
    }

    private var suggestions: [TagCount] {
        guard isFocused, !isDisabled, dismissedForText != text else { return [] }
        let q = activeToken
        guard !q.isEmpty else { return [] }
        let combinedExclude = excludingTags.union(precedingTags)
        return appState.tagAutocompleteSuggestions(for: q, excluding: combinedExclude, limit: 8)
    }

    var body: some View {
        let currentSuggestions = suggestions
        let showDropdown = !currentSuggestions.isEmpty
        let inputShape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "number")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isFocused ? Color.accentColor : Color.secondary.opacity(0.75))
                    .frame(width: 12)

                TextField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .font(.caption)
                    .focused($isFocused)
                    .disabled(isDisabled)
                    .troveNoFocusRing()
                    .troveOnChange(of: text) { _, _ in
                        dismissedForText = nil
                        highlightedIndex = -1
                    }
                    .troveOnChange(of: isFocused) { _, focused in
                        if !focused {
                            highlightedIndex = -1
                        }
                    }
                    .troveOnKeyPress(.downArrow) {
                        guard showDropdown else { return .ignored }
                        if highlightedIndex < currentSuggestions.count - 1 {
                            highlightedIndex += 1
                        } else {
                            highlightedIndex = 0
                        }
                        return .handled
                    }
                    .troveOnKeyPress(.upArrow) {
                        guard showDropdown else { return .ignored }
                        if highlightedIndex > 0 {
                            highlightedIndex -= 1
                        } else {
                            highlightedIndex = currentSuggestions.count - 1
                        }
                        return .handled
                    }
                    .troveOnKeyPress(.escape) {
                        guard showDropdown else { return .ignored }
                        dismissedForText = text
                        highlightedIndex = -1
                        return .handled
                    }
                    .onSubmit {
                        if showDropdown, highlightedIndex >= 0, highlightedIndex < currentSuggestions.count {
                            selectSuggestion(currentSuggestions[highlightedIndex].name)
                        } else {
                            let parsed = TroveFormat.parseTags(text)
                            if !parsed.isEmpty {
                                onCommitTags(parsed)
                                highlightedIndex = -1
                            }
                        }
                    }

                // Fixed 24x24 clear slot avoids horizontal jitter while typing and meets >=24pt hit target floor.
                ZStack {
                    if !text.isEmpty && !isDisabled {
                        Button {
                            text = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("inspector.s2.tags.clear_input_a11y", fallback: "清空标签输入"))
                        .accessibilityLabel(TroveL10n.t("inspector.s2.tags.clear_input_a11y", fallback: "清空标签输入"))
                    }
                }
                .frame(width: 24, height: 24)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                isFocused
                    ? TroveGlassTokens.inputWellFocusedFill
                    : (isHovered ? TroveGlassTokens.recessedWellHoverFill : TroveGlassTokens.inputWellFill),
                in: inputShape
            )
            .troveFocusHairline(
                isFocused: isFocused,
                cornerRadius: TroveGlassTokens.controlRadius
            )
            .opacity(isDisabled ? 0.55 : 1.0)
            .onHover { isHovered = $0 }
            .troveMotion(TroveMotion.hover, value: isFocused, enabled: appState.displayOptions.enableAnimations)
            .troveMotion(TroveMotion.hover, value: isHovered, enabled: appState.displayOptions.enableAnimations)
            .help(helpText)

            if showDropdown {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(currentSuggestions.enumerated()), id: \.element.id) { idx, tag in
                        let isHighlighted = idx == highlightedIndex
                        Button {
                            selectSuggestion(tag.name)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "number")
                                    .font(.system(size: 10))
                                    .foregroundStyle(isHighlighted ? Color.accentColor : Color.secondary)
                                Text(tag.name)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text("\(tag.count)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                isHighlighted ? TroveGlassTokens.rowSelectedFill : Color.clear,
                                in: RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            if hovering {
                                highlightedIndex = idx
                            }
                        }
                    }
                }
                .padding(4)
                .troveGlassRoundedRect(cornerRadius: TroveGlassTokens.cardRadius, interactive: false)
                .troveMotion(TroveMotion.hover, value: highlightedIndex, enabled: appState.displayOptions.enableAnimations)
            }
        }
    }

    private func selectSuggestion(_ tagName: String) {
        var all = precedingTags
        if !all.contains(where: { $0.lowercased() == tagName.lowercased() }) {
            all.append(tagName)
        }
        onCommitTags(all)
        highlightedIndex = -1
        dismissedForText = nil
    }
}
