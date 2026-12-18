import SwiftUI

// MARK: - Contract B (W2): Zero-Result MUS Counterfactual Relaxation View (Works Even When Filter Bar Collapsed)

struct MUSZeroResultRelaxationView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var searchDSL: SearchDSLStore
    @ObservedObject private var scentStore: FilterScentAndMUSStore

    init(appState: AppState, searchDSL: SearchDSLStore) {
        self.appState = appState
        self.searchDSL = searchDSL
        self._scentStore = ObservedObject(wrappedValue: appState.filterScent)
    }

    private var shouldEvaluate: Bool {
        appState.matchedTotal == 0
            && !appState.isLoadingLibrary
            && !appState.isSemanticSearching
            && !appState.isSemanticExcluding
            && (appState.activeFilterChipCount > 0 || !searchDSL.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var evaluationKey: String {
        let f = searchDSL.filters
        return "\(appState.libraryPath)|\(appState.scope)|\(appState.matchedTotal)|\(searchDSL.searchText)|\(f.activeCount)|\(f.colorHex ?? "")|\(f.totalExclusionCount)|\(searchDSL.semanticNegativeQuery)|\(searchDSL.semanticExcludedIds.count)|\(searchDSL.harmonyColorHexes.joined(separator: ","))|\(appState.cloudFilterMode.rawValue)"
    }

    var body: some View {
        if shouldEvaluate {
            let suggestions = scentStore.musSuggestions
            VStack(spacing: 8) {
                if scentStore.isProbingMUS {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(TroveL10n.t("filterbar.v100.mus.probing", fallback: "正在分析可放宽的条件…"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if !suggestions.isEmpty {
                    HStack(spacing: 5) {
                        Image(systemName: "wand.and.stars")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.orange)
                        Text(TroveL10n.t("filterbar.v100.mus.title_plain", fallback: "试试放宽一项条件"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }

                    FlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(suggestions) { suggestion in
                            Button {
                                scentStore.apply(suggestion, appState: appState)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: suggestion.icon)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(suggestion.isThresholdRelax ? Color.accentColor : Color.orange)
                                    Text(suggestion.label)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text("+\(TroveFormat.count(suggestion.projectedCount))")
                                        .font(.caption2.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(Color.green)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.green.opacity(0.14), in: Capsule())
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            (suggestion.isThresholdRelax ? Color.accentColor : Color.orange).opacity(0.30),
                                            lineWidth: 0.7
                                        )
                                        .allowsHitTesting(false)
                                )
                            }
                            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                            .help(suggestion.detail.isEmpty ? suggestion.label : suggestion.detail)
                        }
                    }
                    .frame(maxWidth: 520)
                }
            }
            .padding(.top, 4)
            .onAppear {
                scentStore.refreshMUSIfNeeded(appState: appState)
            }
            .troveOnChange(of: evaluationKey) { _, _ in
                scentStore.refreshMUSIfNeeded(appState: appState)
            }
        }
    }
}
