import AppKit
import SwiftUI

// MARK: - Unified Liquid Glass Safe-Area Filter Bar

struct CollapsibleFilterGlassBar: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var fontLensState: FontLensState
    @ObservedObject private var scentStore: FilterScentAndMUSStore
    @ObservedObject private var aiModels: AIModelManager
    @ObservedObject private var semanticEngine: SemanticSearchEngine
    let availableWidth: CGFloat
    @Binding var showSaveSmartFolderSheet: Bool
    @Binding var smartFolderDraftName: String

    init(
        appState: AppState,
        availableWidth: CGFloat,
        showSaveSmartFolderSheet: Binding<Bool>,
        smartFolderDraftName: Binding<String>
    ) {
        self.appState = appState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._fontLensState = ObservedObject(wrappedValue: appState.fontLensState)
        self._scentStore = ObservedObject(wrappedValue: appState.filterScent)
        self._aiModels = ObservedObject(wrappedValue: appState.aiModels)
        self._semanticEngine = ObservedObject(wrappedValue: appState.semanticEngine)
        self.availableWidth = availableWidth
        self._showSaveSmartFolderSheet = showSaveSmartFolderSheet
        self._smartFolderDraftName = smartFolderDraftName
    }

    enum ActiveFilterPopover: Equatable {
        case rating
        case shape
        case format
        case resolution
        case date
        case triage
        case exclude
        case color
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var reqTagDraft: String = ""
    @ViewState private var exclTagDraft: String = ""
    @ViewState private var semanticExcludeDraft: String = ""
    @ViewState private var openPopover: ActiveFilterPopover? = nil
    @ViewState private var lastDismissedPopover: ActiveFilterPopover? = nil
    @ViewState private var lastPopoverDismissTime: CFAbsoluteTime = 0
    private static let drawerLimit: CGFloat = 280
    @ViewState private var drawerHeight: CGFloat = CollapsibleFilterGlassBar.drawerLimit
    @ViewState private var cameraDraft: String = ""
    @ViewState private var lensDraft: String = ""
    @ViewState private var aiModelDraft: String = ""
    @ViewState private var aiLoraDraft: String = ""
    @ViewState private var textFilterDebounceTask: Task<Void, Never>? = nil

    func popoverBinding(for target: ActiveFilterPopover) -> Binding<Bool> {
        Binding(
            get: { openPopover == target },
            set: { isOpen in
                if isOpen {
                    openPopover = target
                } else if openPopover == target {
                    lastDismissedPopover = target
                    lastPopoverDismissTime = CFAbsoluteTimeGetCurrent()
                    openPopover = nil
                }
            }
        )
    }

    func togglePopover(_ target: ActiveFilterPopover) {
        if openPopover == target {
            lastDismissedPopover = target
            lastPopoverDismissTime = CFAbsoluteTimeGetCurrent()
            openPopover = nil
        } else {
            // If AppKit's transient NSPopover just dismissed on the same click's mouseDown,
            // treat this mouseUp as a clean close instead of immediately re-opening.
            if lastDismissedPopover == target && (CFAbsoluteTimeGetCurrent() - lastPopoverDismissTime) < 0.22 {
                lastDismissedPopover = nil
                return
            }
            if target == .exclude {
                semanticExcludeDraft = appState.semanticNegativeQuery
            }
            openPopover = target
        }
    }

    var activeFormats: [FormatStat] {
        let f = appState.currentFacets.formatCounts
        return f.isEmpty ? appState.formatCounts : f
    }

    var safeWidth: CGFloat {
        max(320.0, availableWidth)
    }

    private var customExcludedColorHexes: [String] {
        appState.filters.excludedColorHexes.filter { hex in
            !PaletteFilterPreset.presets.contains(where: { $0.hex.caseInsensitiveCompare(hex) == .orderedSame })
                && TroveFormat.colorFromName(hex) != nil
        }
    }

    private var isVideoLensFilterEffective: Bool {
        appState.lensState.resolvedLens == .videoWall && appState.videoLensState.isAnyFilterActive
    }

    private var isFontLensFilterEffective: Bool {
        appState.lensState.resolvedLens == .fontTryoutWall && appState.fontLensState.hasActiveFontFilters
    }

    private func hasAnyActiveFilter(domainTokenCount: Int) -> Bool {
        appState.filters.isActive
            || appState.hasActiveSemanticExclusion
            || appState.cloudFilterMode != .all
            || domainTokenCount > 0
            || isVideoLensFilterEffective
            || isFontLensFilterEffective
    }

    private var shouldShowActiveExclusionsStrip: Bool {
        appState.filters.hasAnyExclusion || appState.hasActiveSemanticExclusion
    }

    // Keep the advanced control and the actions outside the fitting group. Only the
    // criteria fold into More as swatches, localized labels and active counts vary.
    private func criteriaCapsule(advancedCount: Int, showTitles: Bool) -> some View {
        let facets = appState.currentFacets
        let showFormat = shouldShowFormatMenu
        let rating = ratingMenu(facets: facets)
        let shape = shapeMenu(facets: facets)
        let format = formatMenu()
        let date = dateMenu()

        return HStack(spacing: 3) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 2) {
                    rating
                    shape
                    if showFormat { format }
                    resolutionMenu(facets: facets)
                    date
                    stripDivider
                    triageMenu()
                    excludeMenu()
                    if appState.supportsCloudHydration { cloudStatusMenu() }
                }
                HStack(spacing: 2) {
                    rating
                    shape
                    if showFormat { format }
                    date
                    overflowMoreMenu(facets: facets, includeRating: false, includeShape: false, includeFormat: false, includeDate: false)
                }
                HStack(spacing: 2) {
                    rating
                    if showFormat { format }
                    overflowMoreMenu(facets: facets, includeRating: false, includeShape: true, includeFormat: false, includeDate: true)
                }
                overflowMoreMenu(facets: facets, includeRating: true, includeShape: true, includeFormat: showFormat, includeDate: true)
            }
            stripDivider
            advancedDrawerToggleButton(advCount: advancedCount, showTitle: showTitles)
        }
        .padding(.horizontal, 6)
        .frame(height: TroveGlassTokens.toolbarPillHeight)
        .troveFilterBarGlassCapsule(interactive: true)
    }

    var body: some View {
        let domainTokenCount = Self.countDomainSearchTokens(in: appState.searchText)
        let anyFilterActive = hasAnyActiveFilter(domainTokenCount: domainTokenCount)
        let showMUS = shouldShowMUSRelaxationStrip(anyFilterActive: anyFilterActive)
        let showTitles = safeWidth >= (anyFilterActive ? 560 : 420)
        let animOn = appState.displayOptions.enableAnimations

        VStack(spacing: 6) {
            HStack(spacing: 8) {
                criteriaCapsule(
                    advancedCount: appState.filters.advancedFilterCount + domainTokenCount,
                    showTitles: showTitles
                )

                if safeWidth >= (anyFilterActive ? 900 : 720) {
                    inlinePaletteCapsule(animOn: animOn)
                        .fixedSize()
                } else {
                    compactPaletteCapsule(animOn: animOn, showTitle: showTitles)
                        .fixedSize()
                }

                if anyFilterActive {
                    activeActionsCapsule
                        .fixedSize()
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .frame(maxWidth: safeWidth, alignment: .center)
            .troveAnimation(
                TroveMotion.subtleState,
                value: anyFilterActive,
                enabled: animOn,
                reduceMotion: reduceMotion
            )

            if shouldShowActiveExclusionsStrip {
                activeExclusionsSummaryStrip
                    .frame(maxWidth: min(safeWidth, 980.0), alignment: .center)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if showMUS {
                musRelaxationStrip
                    .frame(maxWidth: min(safeWidth, 980.0), alignment: .center)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if appState.showAdvancedFilterDrawer {
                advancedFilterDrawer
                    .frame(maxWidth: min(safeWidth, 980.0), alignment: .leading)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .frame(maxWidth: safeWidth, alignment: .center)
        .troveAnimation(
            TroveMotion.panelReveal,
            value: appState.showAdvancedFilterDrawer,
            enabled: animOn,
            reduceMotion: reduceMotion
        )
        .troveAnimation(
            TroveMotion.subtleState,
            value: shouldShowActiveExclusionsStrip,
            enabled: animOn,
            reduceMotion: reduceMotion
        )
        .troveAnimation(
            TroveMotion.subtleState,
            value: showMUS,
            enabled: animOn,
            reduceMotion: reduceMotion
        )
        .onAppear {
            syncTextDraftsFromFilters()
            scentStore.refreshScentIfNeeded(appState: appState)
            scentStore.refreshMUSIfNeeded(appState: appState)
        }
        .troveOnChange(of: scentTriggerFingerprint) { _, _ in
            scentStore.refreshScentIfNeeded(appState: appState)
            scentStore.refreshMUSIfNeeded(appState: appState)
        }
        .troveOnChange(of: appState.filters.cameraFilter) { _, next in
            if cameraDraft != next { cameraDraft = next }
        }
        .troveOnChange(of: appState.filters.lensFilter) { _, next in
            if lensDraft != next { lensDraft = next }
        }
        .troveOnChange(of: appState.filters.aiModel) { _, next in
            if aiModelDraft != next { aiModelDraft = next }
        }
        .troveOnChange(of: appState.filters.aiLora) { _, next in
            if aiLoraDraft != next { aiLoraDraft = next }
        }
        .onDisappear {
            textFilterDebounceTask?.cancel()
            textFilterDebounceTask = nil
        }
    }

    private func syncTextDraftsFromFilters() {
        cameraDraft = appState.filters.cameraFilter
        lensDraft = appState.filters.lensFilter
        aiModelDraft = appState.filters.aiModel
        aiLoraDraft = appState.filters.aiLora
    }

    private func commitTextDraftsNow() {
        textFilterDebounceTask?.cancel()
        textFilterDebounceTask = nil
        var changed = false
        if appState.filters.cameraFilter != cameraDraft {
            appState.filters.cameraFilter = cameraDraft
            changed = true
        }
        if appState.filters.lensFilter != lensDraft {
            appState.filters.lensFilter = lensDraft
            changed = true
        }
        if appState.filters.aiModel != aiModelDraft {
            appState.filters.aiModel = aiModelDraft
            changed = true
        }
        if appState.filters.aiLora != aiLoraDraft {
            appState.filters.aiLora = aiLoraDraft
            changed = true
        }
        if changed {
            appState.runQueryAndLayout()
        }
    }

    private func scheduleTextDraftsCommit() {
        textFilterDebounceTask?.cancel()
        let cam = cameraDraft
        let lens = lensDraft
        let mdl = aiModelDraft
        let lora = aiLoraDraft
        textFilterDebounceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            textFilterDebounceTask = nil
            var changed = false
            if appState.filters.cameraFilter != cam {
                appState.filters.cameraFilter = cam
                changed = true
            }
            if appState.filters.lensFilter != lens {
                appState.filters.lensFilter = lens
                changed = true
            }
            if appState.filters.aiModel != mdl {
                appState.filters.aiModel = mdl
                changed = true
            }
            if appState.filters.aiLora != lora {
                appState.filters.aiLora = lora
                changed = true
            }
            if changed {
                appState.runQueryAndLayout()
            }
        }
    }

    // MARK: - Scented Bar & <1 ms MUS Counterfactual Relaxation Strip

    private func shouldShowMUSRelaxationStrip(anyFilterActive: Bool) -> Bool {
        appState.matchedTotal == 0
            && !appState.isLoadingLibrary
            && !appState.isSemanticSearching
            && !appState.isSemanticExcluding
            && (anyFilterActive || !appState.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var scentTriggerFingerprint: String {
        let f = appState.filters
        var parts: [String] = []
        parts.reserveCapacity(22)
        parts.append(appState.libraryPath)
        parts.append(String(describing: appState.scope))
        parts.append(appState.searchText)
        parts.append("\(appState.matchedTotal):\(appState.totalItems)")
        parts.append("\(f.minRating ?? -1):\(f.exactRating ?? -1)")
        parts.append(f.formatKey ?? "")
        parts.append(f.domain?.wireKey ?? "")
        parts.append(f.representation?.wireKey ?? "")
        parts.append(f.colorHex ?? "")
        parts.append(f.shape?.rawValue ?? "")
        parts.append(f.resolution?.rawValue ?? "")
        parts.append(f.dateRange?.rawValue ?? "")
        parts.append(f.triageFilter.map { String(describing: $0) } ?? "")
        parts.append("\(f.cameraFilter)|\(f.lensFilter)|\(f.aiGenerator)|\(f.aiModel)|\(f.aiLora)|\(f.hasAIPromptOnly)|\(f.excludeAIPrompt)")
        parts.append("\(f.excludedTags.count):\(f.excludedExts.count):\(f.excludedShapes.count):\(f.excludedRatings.count):\(f.excludedDomains.count):\(f.excludedRepresentations.count):\(f.excludedFormatKeys.count):\(f.excludedResolutions.count):\(f.excludedDateRanges.count):\(f.excludedTriageFlags.count):\(f.excludedColorHexes.count):\(f.excludedTraits.count):\(f.excludedAIGenerators.count)")
        parts.append("\(appState.semanticNegativeQuery):\(appState.semanticExcludedIds.count):\(appState.semanticSensitivity.rawValue)")
        parts.append(appState.cloudFilterMode.rawValue)
        return parts.joined(separator: "|")
    }

    private var musRelaxationStrip: some View {
        let suggestions = scentStore.musSuggestions

        return HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "wand.and.stars")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.orange)
                Text(TroveL10n.t("filterbar.v100.mus.title_plain", fallback: "试试放宽一项条件"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
            }
            .fixedSize()

            if suggestions.isEmpty {
                if scentStore.isProbingMUS {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Text(TroveL10n.t("filterbar.v100.mus.multi_conflict", fallback: "多重条件同时冲突，可一键重置当前筛选"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button {
                        scentStore.apply(
                            FilterMUSRelaxation(
                                id: "reset_all",
                                label: TroveL10n.t("filterbar.v100.mus.reset_all", fallback: "重置筛选"),
                                detail: "",
                                icon: "arrow.counterclockwise",
                                projectedCount: appState.totalItems,
                                isThresholdRelax: false,
                                actionKind: .clearAllFilters
                            ),
                            appState: appState
                        )
                    } label: {
                        Label(
                            TroveL10n.t("filterbar.v100.mus.reset_all", fallback: "重置筛选"),
                            systemImage: "arrow.counterclockwise"
                        )
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.13), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(suggestions) { suggestion in
                            Button {
                                scentStore.apply(suggestion, appState: appState)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: suggestion.icon)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(suggestion.isThresholdRelax ? Color.accentColor : Color.orange)
                                    Text(suggestion.label)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text("+\(TroveFormat.count(suggestion.projectedCount))")
                                        .font(.caption2.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(Color.green)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.green.opacity(0.14), in: Capsule())
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            (suggestion.isThresholdRelax ? Color.accentColor : Color.orange).opacity(0.28),
                                            lineWidth: 0.6
                                        )
                                        .allowsHitTesting(false)
                                )
                            }
                            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                            .help(suggestion.detail.isEmpty ? suggestion.label : suggestion.detail)
                        }
                    }
                    .padding(.vertical, 1)
                }
                .frame(minWidth: 0, maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .troveFilterBarGlassCapsule()
    }

    // MARK: - Active Exclusions & Library-Wide Semantic Exclusion Summary Strip

    private struct ActiveExclusionChipItem: Identifiable {
        let id: String
        let icon: String
        let swatchColor: Color?
        let label: String
        let canInvert: Bool
        let onInvert: (() -> Void)?
        let onRemove: () -> Void
    }

    private func colorDisplayName(for hex: String) -> String {
        if let preset = PaletteFilterPreset.presets.first(where: { $0.hex.caseInsensitiveCompare(hex) == .orderedSame }) {
            return preset.label
        }
        return hex.uppercased()
    }

    func ratingDisplayLabel(for star: Int) -> String {
        star == 0 ? TroveL10n.t("filterbar.rating.unrated", fallback: "未评分") : "★\(star)"
    }

    func triageDisplayLabel(for tf: TriageFlag) -> String {
        switch tf {
        case .pick: return TroveL10n.t("inspector.triage.pick", fallback: "精选")
        case .reject: return TroveL10n.t("inspector.triage.reject", fallback: "淘汰")
        case .none: return TroveL10n.t("filterbar.triage.unflagged", fallback: "未标记")
        }
    }

    private var activeExclusionChipItems: [ActiveExclusionChipItem] {
        var items: [ActiveExclusionChipItem] = []
        let f = appState.filters

        for hex in f.excludedColorHexes {
            let preset = PaletteFilterPreset.presets.first(where: { $0.hex.caseInsensitiveCompare(hex) == .orderedSame })
            let col = preset?.color ?? TroveFormat.colorFromName(hex) ?? .orange
            items.append(ActiveExclusionChipItem(
                id: "ex.col.\(hex)",
                icon: "paintpalette",
                swatchColor: col,
                label: colorDisplayName(for: hex),
                canInvert: true,
                onInvert: {
                    appState.filters.toggleIncludeColor(hex)
                    appState.runQueryAndLayout()
                },
                onRemove: {
                    appState.filters.toggleExcludeColor(hex)
                    appState.runQueryAndLayout()
                }
            ))
        }

        for r in f.excludedRatings {
            items.append(ActiveExclusionChipItem(
                id: "ex.rat.\(r)",
                icon: "star.slash",
                swatchColor: nil,
                label: ratingDisplayLabel(for: r),
                canInvert: true,
                onInvert: {
                    appState.filters.toggleIncludeExactRating(r)
                    appState.runQueryAndLayout()
                },
                onRemove: {
                    appState.filters.toggleExcludeRating(r)
                    appState.runQueryAndLayout()
                }
            ))
        }

        for sh in f.excludedShapes {
            items.append(ActiveExclusionChipItem(
                id: "ex.shp.\(sh.rawValue)",
                icon: "aspectratio",
                swatchColor: nil,
                label: sh.label,
                canInvert: true,
                onInvert: {
                    appState.filters.toggleIncludeShape(sh)
                    appState.runQueryAndLayout()
                },
                onRemove: {
                    appState.filters.toggleExcludeShape(sh)
                    appState.runQueryAndLayout()
                }
            ))
        }

        for dom in f.excludedDomains where dom != .unknown {
            items.append(ActiveExclusionChipItem(
                id: "ex.dom.\(dom.wireKey)",
                icon: dom.sfSymbol,
                swatchColor: nil,
                label: dom.displayName,
                canInvert: pinnedScopeDomain == nil,
                onInvert: pinnedScopeDomain == nil ? {
                    appState.filters.toggleIncludeDomain(dom)
                    appState.runQueryAndLayout()
                } : nil,
                onRemove: {
                    appState.filters.toggleExcludeDomain(dom)
                    appState.runQueryAndLayout()
                }
            ))
        }

        for rep in f.excludedRepresentations {
            items.append(ActiveExclusionChipItem(
                id: "ex.rep.\(rep.wireKey)",
                icon: rep.sfSymbol,
                swatchColor: nil,
                label: rep.displayName,
                canInvert: true,
                onInvert: {
                    appState.filters.toggleIncludeRepresentation(rep)
                    appState.runQueryAndLayout()
                },
                onRemove: {
                    appState.filters.toggleExcludeRepresentation(rep)
                    appState.runQueryAndLayout()
                }
            ))
        }

        for fk in f.excludedFormatKeys {
            items.append(ActiveExclusionChipItem(
                id: "ex.fmt.\(fk)",
                icon: "square.stack.3d.up",
                swatchColor: nil,
                label: formatBucketLabel(for: fk),
                canInvert: pinnedScopeFormatKey == nil,
                onInvert: pinnedScopeFormatKey == nil ? {
                    appState.filters.toggleIncludeFormatKey(fk)
                    appState.runQueryAndLayout()
                } : nil,
                onRemove: {
                    appState.filters.toggleExcludeFormatKey(fk)
                    appState.runQueryAndLayout()
                }
            ))
        }

        for ext in f.excludedExts {
            items.append(ActiveExclusionChipItem(
                id: "ex.ext.\(ext)",
                icon: "doc",
                swatchColor: nil,
                label: ".\(ext.uppercased())",
                canInvert: false,
                onInvert: nil,
                onRemove: {
                    appState.filters.toggleExcludeExt(ext)
                    appState.runQueryAndLayout()
                }
            ))
        }

        for res in f.excludedResolutions {
            items.append(ActiveExclusionChipItem(
                id: "ex.res.\(res.rawValue)",
                icon: "viewfinder",
                swatchColor: nil,
                label: res.label,
                canInvert: true,
                onInvert: {
                    appState.filters.toggleIncludeResolution(res)
                    appState.runQueryAndLayout()
                },
                onRemove: {
                    appState.filters.toggleExcludeResolution(res)
                    appState.runQueryAndLayout()
                }
            ))
        }

        for dr in f.excludedDateRanges {
            items.append(ActiveExclusionChipItem(
                id: "ex.dt.\(dr.rawValue)",
                icon: "calendar",
                swatchColor: nil,
                label: dr.label,
                canInvert: true,
                onInvert: {
                    appState.filters.toggleIncludeDateRange(dr)
                    appState.runQueryAndLayout()
                },
                onRemove: {
                    appState.filters.toggleExcludeDateRange(dr)
                    appState.runQueryAndLayout()
                }
            ))
        }

        for tf in f.excludedTriageFlags {
            items.append(ActiveExclusionChipItem(
                id: "ex.tri.\(tf.rawValue)",
                icon: "checklist",
                swatchColor: nil,
                label: triageDisplayLabel(for: tf),
                canInvert: true,
                onInvert: {
                    appState.filters.toggleIncludeTriage(tf)
                    appState.runQueryAndLayout()
                },
                onRemove: {
                    appState.filters.toggleExcludeTriage(tf)
                    appState.runQueryAndLayout()
                }
            ))
        }

        for tag in f.excludedTags {
            items.append(ActiveExclusionChipItem(
                id: "ex.tag.\(tag)",
                icon: "number",
                swatchColor: nil,
                label: "#\(tag)",
                canInvert: true,
                onInvert: {
                    appState.filters.toggleIncludeTag(tag)
                    appState.runQueryAndLayout()
                },
                onRemove: {
                    appState.filters.toggleExcludeTag(tag)
                    appState.runQueryAndLayout()
                }
            ))
        }

        for tr in f.excludedTraits {
            items.append(ActiveExclusionChipItem(
                id: "ex.tr.\(tr)",
                icon: "sparkle",
                swatchColor: nil,
                label: tr,
                canInvert: true,
                onInvert: {
                    appState.filters.toggleIncludeTrait(tr)
                    appState.runQueryAndLayout()
                },
                onRemove: {
                    appState.filters.toggleExcludeTrait(tr)
                    appState.runQueryAndLayout()
                }
            ))
        }

        for gen in f.excludedAIGenerators {
            items.append(ActiveExclusionChipItem(
                id: "ex.aig.\(gen)",
                icon: "wand.and.stars",
                swatchColor: nil,
                label: gen,
                canInvert: true,
                onInvert: {
                    appState.filters.toggleIncludeAIGenerator(gen)
                    appState.runQueryAndLayout()
                },
                onRemove: {
                    appState.filters.toggleExcludeAIGenerator(gen)
                    appState.runQueryAndLayout()
                }
            ))
        }

        if f.excludeAIPrompt {
            items.append(ActiveExclusionChipItem(
                id: "ex.aiprompt",
                icon: "text.badge.minus",
                swatchColor: nil,
                label: TroveL10n.t("filterbar.has_prompt", fallback: "含 Prompt"),
                canInvert: true,
                onInvert: {
                    appState.filters.excludeAIPrompt = false
                    appState.filters.hasAIPromptOnly = true
                    appState.runQueryAndLayout()
                },
                onRemove: {
                    appState.filters.excludeAIPrompt = false
                    appState.runQueryAndLayout()
                }
            ))
        }

        return items
    }

    private var activeExclusionsSummaryStrip: some View {
        let chips = activeExclusionChipItems
        let semActive = appState.hasActiveSemanticExclusion
        let totalChips = chips.count + (semActive ? 1 : 0)

        return HStack(spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "minus.circle.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.orange)
                Text(TroveL10n.t("filterbar.excl.strip_title", fallback: "已排除"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .fixedSize()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    if semActive {
                        semanticExclusionSummaryChip
                    }

                    ForEach(chips) { chip in
                        HStack(spacing: 4) {
                            Button {
                                if let invert = chip.onInvert {
                                    invert()
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    if let sc = chip.swatchColor {
                                        Circle()
                                            .fill(sc)
                                            .frame(width: 9, height: 9)
                                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.5))
                                    } else {
                                        Image(systemName: chip.icon)
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(Color.orange)
                                    }
                                    Text("− \(chip.label)")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(!chip.canInvert)
                            .help(
                                chip.canInvert
                                    ? TroveL10n.f("filterbar.excl.chip_invert_help", fallback: "点按切换为仅包含「%@」", chip.label)
                                    : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", chip.label)
                            )

                            Button(action: chip.onRemove) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(TroveL10n.f("filterbar.excl.chip_remove_help", fallback: "取消排除「%@」", chip.label))
                            .accessibilityLabel(TroveL10n.f("filterbar.excl.chip_remove_help", fallback: "取消排除「%@」", chip.label))
                        }
                        .padding(.leading, 7)
                        .padding(.trailing, 5)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.12), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.orange.opacity(0.26), lineWidth: 0.6)
                                .allowsHitTesting(false)
                        )
                    }
                }
                .padding(.vertical, 1)
            }
            .frame(minWidth: 0, maxWidth: .infinity)

            if totalChips >= 2 {
                Button(TroveL10n.t("filterbar.excl.clear_short", fallback: "清空排除")) {
                    appState.filters.clearAllExclusions()
                    if appState.hasActiveSemanticExclusion {
                        appState.clearSemanticExclusion(runQuery: false)
                    }
                    appState.runQueryAndLayout()
                }
                .buttonStyle(.plain)
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.orange)
                .fixedSize()
                .help(TroveL10n.t("filterbar.excl.clear_all_help", fallback: "清除全部结构化与语义排除条件"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .troveFilterBarGlassCapsule()
    }

    private var semanticExclusionSummaryChip: some View {
        let neg = appState.semanticNegativeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let excludedCnt = appState.semanticExcludedIds.count
        let isBusy = appState.isSemanticExcluding
        let statusMsg = appState.semanticExclusionStatusMessage
        let isTrunc = searchDSL.isSemanticExclusionTruncated

        return HStack(spacing: 4) {
            Button {
                semanticExcludeDraft = appState.semanticNegativeQuery
                openPopover = .exclude
            } label: {
                HStack(spacing: 4) {
                    if isBusy {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 11, height: 11)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.orange)
                    }
                    Text(TroveL10n.f("filterbar.sem_excl.chip_fmt", fallback: "语义排除: %@", neg))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: 168)
                    if !isBusy {
                        if let statusMsg, !statusMsg.isEmpty {
                            Text(statusMsg)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text(
                                isTrunc
                                    ? "−\(TroveFormat.count(excludedCnt))+"
                                    : "−\(TroveFormat.count(excludedCnt))"
                            )
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(Color.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 0.5)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                        }
                    }
                }
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("filterbar.sem_excl.chip_edit_help", fallback: "点按编辑全库语义排除词或调整排除强度"))

            Button {
                appState.clearSemanticExclusion()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 14)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("filterbar.sem_excl.clear_help", fallback: "清除语义排除"))
            .accessibilityLabel(TroveL10n.t("filterbar.sem_excl.clear_help", fallback: "清除语义排除"))
        }
        .padding(.leading, 7)
        .padding(.trailing, 5)
        .padding(.vertical, 3)
        .background(Color.orange.opacity(0.15), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.orange.opacity(0.34), lineWidth: 0.7)
                .allowsHitTesting(false)
        )
    }

    // MARK: - Pill 2: Inline & Compact Palette Capsules

    private func inlinePaletteCapsule(animOn: Bool) -> some View {
        let maxColor = max(1, scentStore.maxColorCount)
        return HStack(spacing: 0) {
            ForEach(PaletteFilterPreset.presets) { preset in
                let isSel = appState.filters.colorHex == preset.hex
                let isExcl = appState.filters.excludedColorHexes.contains(where: { $0.caseInsensitiveCompare(preset.hex) == .orderedSame })
                let cnt = scentStore.colorCounts[preset.hex]
                let ratio: Double? = cnt.map { min(1.0, Double($0) / Double(maxColor)) }
                let helpLabel: String = {
                    if isExcl {
                        return TroveL10n.f("filterbar.color.excluded_help_fmt", fallback: "已排除 %@（右键 / ⌥点按取消排除）", preset.label)
                    }
                    if let cnt {
                        return TroveL10n.f("filterbar.v100.scent.color_help_dual", fallback: "%@ · %@ 项（点按筛选 · 右键 / ⌥ 排除）", preset.label, TroveFormat.count(cnt))
                    }
                    return TroveL10n.f("filterbar.color.help_dual", fallback: "%@（点按筛选 · 右键 / ⌥ 排除）", preset.label)
                }()
                FilterColorSwatchButton(
                    color: preset.color,
                    isSelected: isSel,
                    isExcluded: isExcl,
                    useDarkCheckmark: preset.id == "yellow",
                    animationsEnabled: animOn,
                    scentRatio: ratio,
                    scentCount: cnt,
                    accessibilityLabelText: isExcl
                        ? TroveL10n.f("filterbar.color.excluded_a11y_fmt", fallback: "已排除色彩：%@", preset.label)
                        : TroveL10n.f("filterbar.color.a11y_fmt", fallback: "按色彩筛选：%@", preset.label),
                    helpText: helpLabel,
                    onInclude: {
                        if NSEvent.modifierFlags.contains(.shift), appState.filters.colorHex != nil {
                            appState.searchDSL.toggleHarmonyColor(preset.hex, primaryHex: appState.filters.colorHex)
                        } else {
                            appState.filters.toggleIncludeColor(preset.hex)
                            if appState.filters.colorHex == nil {
                                appState.searchDSL.clearHarmonyColors()
                            } else {
                                appState.searchDSL.removeHarmonyColor(preset.hex)
                            }
                        }
                        appState.runQueryAndLayout()
                    },
                    onExclude: {
                        TroveHaptics.perform(.cullDecision)
                        appState.filters.toggleExcludeColor(preset.hex)
                        appState.runQueryAndLayout()
                    }
                )
                .accessibilityAddTraits(isSel ? .isSelected : [])
            }

            if let customHex = appState.filters.colorHex,
               !PaletteFilterPreset.presets.contains(where: { $0.hex.caseInsensitiveCompare(customHex) == .orderedSame }),
               let customColor = TroveFormat.colorFromName(customHex)
            {
                let clearCustomLabel = TroveL10n.f("filterbar.color.clear_custom_fmt", fallback: "清除自定义吸色 %@", customHex)
                FilterColorSwatchButton(
                    color: customColor,
                    isSelected: true,
                    isExcluded: false,
                    useDarkCheckmark: false,
                    animationsEnabled: animOn,
                    scentRatio: nil,
                    scentCount: nil,
                    accessibilityLabelText: clearCustomLabel,
                    helpText: clearCustomLabel,
                    onInclude: {
                        appState.filters.colorHex = nil
                        appState.runQueryAndLayout()
                    },
                    onExclude: {
                        TroveHaptics.perform(.cullDecision)
                        appState.filters.toggleExcludeColor(customHex)
                        appState.runQueryAndLayout()
                    }
                )
            }

            ForEach(customExcludedColorHexes.prefix(2), id: \.self) { exHex in
                if let exColor = TroveFormat.colorFromName(exHex) {
                    let clearExLabel = TroveL10n.f("filterbar.color.clear_custom_excl_fmt", fallback: "取消排除自定义吸色 %@", exHex)
                    FilterColorSwatchButton(
                        color: exColor,
                        isSelected: false,
                        isExcluded: true,
                        useDarkCheckmark: false,
                        animationsEnabled: animOn,
                        scentRatio: nil,
                        scentCount: nil,
                        accessibilityLabelText: clearExLabel,
                        helpText: clearExLabel,
                        onInclude: {
                            appState.filters.toggleIncludeColor(exHex)
                            appState.runQueryAndLayout()
                        },
                        onExclude: {
                            TroveHaptics.perform(.cullDecision)
                            appState.filters.toggleExcludeColor(exHex)
                            appState.runQueryAndLayout()
                        }
                    )
                }
            }

            stripDivider
                .padding(.horizontal, 2)

            let toneActive = appState.filters.toneOptics.isActive
            let toneBadge = appState.filters.toneOptics.toneSummaryLabel
                ?? appState.filters.toneOptics.opticsColorSummaryLabel
                ?? TroveL10n.t("tone.pill.label", fallback: "影调")
            Button {
                togglePopover(.color)
            } label: {
                HStack(spacing: 4) {
                    if let swCol = appState.filters.toneOptics.activeOpticsSwatchColor {
                        Circle()
                            .fill(swCol)
                            .frame(width: 9.5, height: 9.5)
                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.6))
                    } else {
                        Image(systemName: "circle.lefthalf.filled")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    Text(toneBadge)
                        .font(.system(size: 11, weight: toneActive ? .semibold : .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(toneActive ? Color.accentColor : Color.primary)
                .padding(.horizontal, 6.5)
                .padding(.vertical, 3.5)
                .background(
                    toneActive ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05),
                    in: Capsule()
                )
                .contentShape(Capsule())
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .help(TroveL10n.t("tone.pill.help", fallback: "摄影影调矩阵与 OKLCH 矢量示波器筛选"))
            .accessibilityLabel(TroveL10n.t("tone.pill.help", fallback: "摄影影调矩阵与 OKLCH 矢量示波器筛选"))
            .popover(isPresented: popoverBinding(for: .color), arrowEdge: .bottom) {
                compactColorPopover(animOn: animOn)
            }

            stripDivider
                .padding(.horizontal, 2)

            eyedropperButton
        }
        .padding(.horizontal, 8)
        .frame(height: TroveGlassTokens.toolbarPillHeight)
        .troveFilterBarGlassCapsule(interactive: true)
    }

    private func compactPaletteCapsule(animOn: Bool, showTitle: Bool) -> some View {
        let activeColor: Color? = {
            if let hex = appState.filters.colorHex {
                if let preset = PaletteFilterPreset.presets.first(where: { $0.hex.caseInsensitiveCompare(hex) == .orderedSame }) {
                    return preset.color
                }
                return TroveFormat.colorFromName(hex)
            }
            return appState.filters.toneOptics.activeOpticsSwatchColor
        }()
        let toneOpticsActive = appState.filters.toneOptics.isActive
        let excludedCount = appState.filters.excludedColorHexes.count
        let hasColorActivity = activeColor != nil || toneOpticsActive || excludedCount > 0
        let warningOnly = activeColor == nil && !toneOpticsActive && excludedCount > 0
        let pillLabel: String = {
            if warningOnly {
                return TroveL10n.f("filterbar.color.excl_n", fallback: "排色 %d", excludedCount)
            }
            if let t = appState.filters.toneOptics.toneSummaryLabel {
                return t
            }
            if let c = appState.filters.toneOptics.opticsColorSummaryLabel {
                return c
            }
            return TroveL10n.t("tone.pill.combined_label", fallback: "光影 / 色彩")
        }()

        return HStack(spacing: 3) {
            Button {
                togglePopover(.color)
            } label: {
                HStack(spacing: 4.5) {
                    if let activeColor {
                        Circle()
                            .fill(activeColor)
                            .frame(width: 11, height: 11)
                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.6))
                    } else if toneOpticsActive {
                        Image(systemName: "circle.lefthalf.filled")
                            .font(.system(size: 11.5, weight: .medium))
                    } else {
                        Image(systemName: warningOnly ? "minus.circle" : "paintpalette")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    if showTitle {
                        Text(pillLabel)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                            .frame(maxWidth: 108)
                        if (activeColor != nil || toneOpticsActive) && excludedCount > 0 {
                            Text("−\(excludedCount)")
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(Color.orange)
                        }
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .foregroundStyle(warningOnly ? Color.orange : ((activeColor != nil || toneOpticsActive) ? Color.accentColor : Color.primary))
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(
                    warningOnly
                        ? Color.orange.opacity(0.14)
                        : ((activeColor != nil || toneOpticsActive) ? Color.accentColor.opacity(0.14) : Color.clear),
                    in: Capsule()
                )
                .contentShape(Capsule())
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .help(TroveL10n.t("tone.pill.help", fallback: "摄影影调矩阵与 OKLCH 矢量示波器筛选"))
            .accessibilityLabel(TroveL10n.t("tone.pill.help", fallback: "摄影影调矩阵与 OKLCH 矢量示波器筛选"))
            .popover(isPresented: popoverBinding(for: .color), arrowEdge: .bottom) {
                compactColorPopover(animOn: animOn)
            }
            .accessibilityValue(hasColorActivity ? pillLabel : "")
            .contextMenu {
                if let hex = appState.filters.colorHex {
                    Button(TroveL10n.f("filterbar.excl.invert_to_excl", fallback: "改为排除「%@」", colorDisplayName(for: hex))) {
                        appState.filters.toggleExcludeColor(hex)
                        appState.runQueryAndLayout()
                    }
                }
                if hasColorActivity {
                    Button(TroveL10n.t("filterbar.color.clear_all", fallback: "清除色彩筛选与排除")) {
                        appState.filters.colorHex = nil
                        appState.filters.toneOptics.clearAll()
                        appState.filters.excludedColorHexes.removeAll()
                        appState.runQueryAndLayout()
                    }
                } else {
                    ForEach(PaletteFilterPreset.presets) { preset in
                        Button(TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", preset.label)) {
                            appState.filters.toggleExcludeColor(preset.hex)
                            appState.runQueryAndLayout()
                        }
                    }
                }
            }

            stripDivider

            eyedropperButton
        }
        .padding(.horizontal, 7)
        .frame(height: TroveGlassTokens.toolbarPillHeight)
        .troveFilterBarGlassCapsule(interactive: true)
    }

    private var eyedropperButton: some View {
        TroveGlassIconButton(
            systemImage: "eyedropper",
            size: 24,
            iconSize: 11.5,
            isCircular: true
        ) {
            let excludeMode = NSEvent.modifierFlags.contains(.option)
            pickColorWithEyedropper(exclude: excludeMode)
        }
        .overlay(
            FilterSecondaryClickOverlay {
                pickColorWithEyedropper(exclude: true)
            }
        )
        .help(TroveL10n.t("filterbar.color.eyedropper_dual", fallback: "屏幕吸色筛图（右键 / ⌥点按吸色排除）"))
        .accessibilityLabel(TroveL10n.t("filterbar.color.eyedropper", fallback: "屏幕吸色筛图"))
    }

    private func compactColorPopover(animOn: Bool) -> some View {
        ToneOpticsFilterPopoverView(
            appState: appState,
            searchDSL: searchDSL,
            scentStore: scentStore,
            animationsEnabled: animOn,
            onExtractFromItem: { idx in
                extractPaletteHarmonyFromItem(itemIdx: idx)
            },
            onDismiss: {
                openPopover = nil
            }
        )
    }

    private func extractPaletteHarmonyFromItem(itemIdx: UInt32) {
        guard let lib = appState.libHandle,
              let detail = lib.itemDetailDict(itemIdx: itemIdx)
        else { return }
        var hexes: [String] = []
        if let palettes = detail["palettes"] as? [[String: Any]] {
            for p in palettes.prefix(3) {
                if let rgb = p["color"] as? [Any], rgb.count >= 3,
                   let r = (rgb[0] as? NSNumber)?.intValue,
                   let g = (rgb[1] as? NSNumber)?.intValue,
                   let b = (rgb[2] as? NSNumber)?.intValue
                {
                    let rr = max(0, min(255, r))
                    let gg = max(0, min(255, g))
                    let bb = max(0, min(255, b))
                    let hex = String(format: "#%02X%02X%02X", rr, gg, bb)
                    if !hexes.contains(hex) {
                        hexes.append(hex)
                    }
                }
            }
        }
        guard let first = hexes.first else {
            appState.showToast(TroveL10n.t("filterbar.color.no_palette_toast", fallback: "该素材暂无可提取的主色调信息"), severity: .info)
            return
        }
        appState.filters.colorHex = first
        appState.searchDSL.harmonyColorHexes = Array(hexes.dropFirst().prefix(2))
        appState.runQueryAndLayout()
    }

    // MARK: - Pill 3: Active Filter Actions Capsule

    private var activeActionsCapsule: some View {
        let saveTitle = WorkText.t("save")
        let clearHelp = TroveL10n.t("filterbar.clear_all", fallback: "清除全部筛选条件")

        return HStack(spacing: 2) {
            FilterActionCapsuleButton(
                title: safeWidth >= 800 ? saveTitle : nil,
                systemImage: "bookmark",
                isDisabled: appState.queryHandle == nil
            ) {
                commitTextDraftsNow()
                smartFolderDraftName = ""
                showSaveSmartFolderSheet = true
            }
            .help(WorkText.t("saveHelp"))
            .accessibilityLabel(saveTitle)
            .accessibilityIdentifier("trove.filter.save")

            stripDivider

            FilterActionCapsuleButton(
                title: safeWidth >= 400 ? TroveL10n.t("action.clear", fallback: "清除") : nil,
                systemImage: "xmark.circle",
                isDisabled: false
            ) {
                textFilterDebounceTask?.cancel()
                textFilterDebounceTask = nil
                cameraDraft = ""
                lensDraft = ""
                aiModelDraft = ""
                aiLoraDraft = ""
                appState.resetActiveFilters()
                stripDomainSearchTokens()
                appState.runQueryAndLayout()
            }
            .help(clearHelp)
            .accessibilityLabel(clearHelp)
            .accessibilityIdentifier("trove.filter.clear")
        }
        .padding(.horizontal, 4)
        .frame(height: TroveGlassTokens.toolbarPillHeight)
        .troveFilterBarGlassCapsule(interactive: true)
    }

    // MARK: - Domain / Video Search-Token Filter Tracking (ROUTE-08 & ROUTE-09)

    private static let domainSearchTokenFields: Set<String> = [
        "font", "fontstyle", "cjk", "license",
        "pbr", "tris", "arch",
        "bpm", "key", "ucs", "lufs",
        "fps", "log", "codec", "ratio", "res", "bitrate", "hasaudio", "silent", "mute", "markers", "duration",
        "lang", "pages", "site",
        "has", "trait", "is",
        "aesthetic", "sharp", "blur", "vlm", "style", "lighting", "mood",
        "link", "revs", "rev", "revisions", "c2pa", "cam", "comments",
    ]

    static func isDomainFilterSearchToken(_ raw: String) -> Bool {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("-") { s.removeFirst() }
        guard !s.isEmpty else { return false }
        var idx = s.startIndex
        while idx < s.endIndex && s[idx].isASCII && s[idx].isLetter {
            idx = s.index(after: idx)
        }
        guard idx > s.startIndex, idx < s.endIndex else { return false }
        let field = String(s[s.startIndex..<idx])
        guard domainSearchTokenFields.contains(field) else { return false }
        let rest = s[idx...]
        return rest.hasPrefix(":") || rest.hasPrefix(">=") || rest.hasPrefix("<=")
            || rest.hasPrefix("!=") || rest.hasPrefix(">") || rest.hasPrefix("<") || rest.hasPrefix("=")
    }

    static func countDomainSearchTokens(in text: String) -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        return trimmed.split(whereSeparator: \.isWhitespace)
            .filter { isDomainFilterSearchToken(String($0)) }
            .count
    }

    private func stripDomainSearchTokens() {
        let trimmed = appState.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let kept = trimmed.split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { !Self.isDomainFilterSearchToken($0) }
        let next = kept.joined(separator: " ")
        if next != appState.searchText {
            appState.searchText = next
        }
    }

    private var shouldShowFormatMenu: Bool {
        !activeFormats.isEmpty
            || appState.filters.domain != nil
            || appState.filters.representation != nil
            || !appState.domainCounts.isEmpty
    }

    // MARK: - Advanced Filter Drawer Toggle & Responsive Wrapping Drawer

    private func advancedDrawerToggleButton(advCount: Int, showTitle: Bool) -> some View {
        let isOpen = appState.showAdvancedFilterDrawer
        return Button {
            appState.showAdvancedFilterDrawer.toggle()
        } label: {
            FilterChipVisual(
                title: showTitle ? (advCount > 0
                    ? TroveL10n.f("filterbar.adv_count", fallback: "高级 %d", advCount)
                    : TroveL10n.t("filterbar.adv", fallback: "高级")) : nil,
                systemImage: "slider.horizontal.3",
                chevronImage: isOpen ? "chevron.up" : "chevron.down",
                isActive: isOpen || advCount > 0
            )
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .fixedSize()
        .accessibilityIdentifier("trove.filter.advanced")
        .help(TroveL10n.t("filterbar.adv.help", fallback: "展开或收起高级筛选（EXIF / AIGC / 视频时长 / 日期区间 / 多标签）"))
        .accessibilityLabel(TroveL10n.t("filterbar.adv.a11y", fallback: "高级筛选抽屉"))
        .accessibilityValue(isOpen
            ? TroveL10n.t("filterbar.state.expanded", fallback: "已展开")
            : TroveL10n.t("filterbar.state.collapsed", fallback: "已收起"))
    }

    private var advancedFilterDrawer: some View {
        let animOn = appState.displayOptions.enableAnimations
        return ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 9) {
                advancedDrawerExifAIGCSection
                TroveGlassDivider()
                advancedDrawerDurationDateTagSection(animOn: animOn)
                TroveGlassDivider()
                advancedDrawerAudioMotionSection
                TroveGlassDivider()
                advancedDrawerDomainDSLSection
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                min(Self.drawerLimit, ceil(proxy.size.height))
            } action: { drawerHeight = $0 }
        }
        .frame(maxWidth: .infinity, maxHeight: drawerHeight, alignment: .topLeading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .trovePaletteSurface()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(TroveL10n.t("filterbar.adv.a11y", fallback: "高级筛选抽屉"))
    }

    private var advancedDrawerExifAIGCSection: some View {
        FlowLayout(spacing: 8, lineSpacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "camera")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)

                TroveGlassTextField(
                    placeholder: TroveL10n.t("filterbar.camera", fallback: "相机"),
                    text: $cameraDraft,
                    font: .caption,
                    paddingH: 7,
                    paddingV: 4,
                    accessibilityLabelText: TroveL10n.t("filterbar.camera.a11y", fallback: "按相机型号筛选"),
                    onSubmit: { commitTextDraftsNow() }
                )
                .frame(width: 96)
                .troveOnChange(of: cameraDraft) { _, _ in scheduleTextDraftsCommit() }

                TroveGlassTextField(
                    placeholder: TroveL10n.t("filterbar.lens", fallback: "镜头"),
                    text: $lensDraft,
                    font: .caption,
                    paddingH: 7,
                    paddingV: 4,
                    accessibilityLabelText: TroveL10n.t("filterbar.lens.a11y", fallback: "按镜头型号筛选"),
                    onSubmit: { commitTextDraftsNow() }
                )
                .frame(width: 96)
                .troveOnChange(of: lensDraft) { _, _ in scheduleTextDraftsCommit() }
            }

            HStack(spacing: 5) {
                Menu {
                    Button(TroveL10n.t("filterbar.iso.any", fallback: "不限 ISO")) {
                        appState.filters.minISO = nil
                        appState.filters.maxISO = nil
                        appState.runQueryAndLayout()
                    }
                    Button("ISO ≤ 400") {
                        appState.filters.minISO = nil
                        appState.filters.maxISO = 400
                        appState.runQueryAndLayout()
                    }
                    Button("ISO 400–1600") {
                        appState.filters.minISO = 400
                        appState.filters.maxISO = 1600
                        appState.runQueryAndLayout()
                    }
                    Button("ISO ≥ 3200") {
                        appState.filters.minISO = 3200
                        appState.filters.maxISO = nil
                        appState.runQueryAndLayout()
                    }
                } label: {
                    drawerMenuChip(
                        isoChipLabel,
                        isActive: appState.filters.minISO != nil || appState.filters.maxISO != nil
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)

                Menu {
                    Button(TroveL10n.t("filterbar.aperture.any", fallback: "不限光圈")) {
                        appState.filters.maxAperture = nil
                        appState.runQueryAndLayout()
                    }
                    ForEach([1.4, 2.0, 2.8, 4.0, 5.6, 8.0], id: \.self) { ap in
                        Button("≤ f/\(String(format: ap == floor(ap) ? "%.0f" : "%.1f", ap))") {
                            appState.filters.maxAperture = ap
                            appState.runQueryAndLayout()
                        }
                    }
                } label: {
                    drawerMenuChip(
                        appState.filters.maxAperture.map { String(format: "≤f/%.1f", $0) }
                            ?? TroveL10n.t("filterbar.aperture", fallback: "光圈"),
                        isActive: appState.filters.maxAperture != nil
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
            }

            HStack(spacing: 5) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)

                Menu {
                    Button(TroveL10n.t("filterbar.ai_gen.all", fallback: "全部生成器")) {
                        appState.filters.aiGenerator = ""
                        appState.filters.excludedAIGenerators.removeAll()
                        appState.runQueryAndLayout()
                    }
                    Divider()
                    ForEach(["ComfyUI", "Automatic1111", "Midjourney", "NovelAI", "Draw Things", "InvokeAI"], id: \.self) { g in
                        let isInc = appState.filters.aiGenerator.caseInsensitiveCompare(g) == .orderedSame
                        let isEx = appState.filters.excludedAIGenerators.contains(where: { $0.caseInsensitiveCompare(g) == .orderedSame })
                        Button {
                            if NSEvent.modifierFlags.contains(.option) {
                                TroveHaptics.perform(.cullDecision)
                                appState.filters.toggleExcludeAIGenerator(g)
                            } else {
                                appState.filters.toggleIncludeAIGenerator(g)
                            }
                            appState.runQueryAndLayout()
                        } label: {
                            if isInc {
                                Label(g, systemImage: "checkmark")
                            } else if isEx {
                                Label(TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", g), systemImage: "minus.circle.fill")
                            } else {
                                Text(g)
                            }
                        }
                    }
                    Divider()
                    Menu(TroveL10n.t("filterbar.ai_gen.exclude_sub", fallback: "排除 AI 生成器")) {
                        ForEach(["ComfyUI", "Automatic1111", "Midjourney", "NovelAI", "Draw Things", "InvokeAI"], id: \.self) { g in
                            let isEx = appState.filters.excludedAIGenerators.contains(where: { $0.caseInsensitiveCompare(g) == .orderedSame })
                            Button(
                                isEx
                                    ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", g)
                                    : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", g)
                            ) {
                                appState.filters.toggleExcludeAIGenerator(g)
                                appState.runQueryAndLayout()
                            }
                        }
                    }
                } label: {
                    let hasInc = !appState.filters.aiGenerator.isEmpty
                    let exCnt = appState.filters.excludedAIGenerators.count
                    let genLabel: String = {
                        if hasInc { return appState.filters.aiGenerator }
                        if exCnt == 1, let first = appState.filters.excludedAIGenerators.first {
                            return "− \(first)"
                        }
                        if exCnt > 1 {
                            return TroveL10n.f("filterbar.excl_n", fallback: "排除 %d", exCnt)
                        }
                        return TroveL10n.t("filterbar.ai_gen", fallback: "AI 工具")
                    }()
                    drawerMenuChip(
                        genLabel,
                        isActive: hasInc || exCnt > 0,
                        isWarning: !hasInc && exCnt > 0
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .help(TroveL10n.t("filterbar.ai_gen.help_dual", fallback: "按 AI 生成器筛选（按住 ⌥ 点按选项可直接排除）"))
            }

            HStack(spacing: 5) {
                TroveGlassTextField(
                    placeholder: TroveL10n.t("filterbar.ai_model", fallback: "模型/Checkpoint"),
                    text: $aiModelDraft,
                    font: .caption,
                    paddingH: 7,
                    paddingV: 4,
                    accessibilityLabelText: TroveL10n.t("filterbar.ai_model.a11y", fallback: "按 AI 模型名称筛选"),
                    onSubmit: { commitTextDraftsNow() }
                )
                .frame(width: 112)
                .troveOnChange(of: aiModelDraft) { _, _ in scheduleTextDraftsCommit() }

                TroveGlassTextField(
                    placeholder: TroveL10n.t("filterbar.ai_lora", fallback: "LoRA/关键词"),
                    text: $aiLoraDraft,
                    font: .caption,
                    paddingH: 7,
                    paddingV: 4,
                    accessibilityLabelText: TroveL10n.t("filterbar.ai_lora.a11y", fallback: "按 LoRA 或 Prompt 筛选"),
                    onSubmit: { commitTextDraftsNow() }
                )
                .frame(width: 96)
                .troveOnChange(of: aiLoraDraft) { _, _ in scheduleTextDraftsCommit() }
            }

            drawerPromptTriStateChip

            TroveGlassPillButton(
                title: TroveL10n.t("common.apply", fallback: "应用"),
                style: .accent,
                compact: true
            ) {
                commitTextDraftsNow()
                appState.runQueryAndLayout()
            }
        }
    }

    private func advancedDrawerDurationDateTagSection(animOn: Bool) -> some View {
        FlowLayout(spacing: 8, lineSpacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "film")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)

                Menu {
                    Button(TroveL10n.t("filterbar.dur.any", fallback: "不限时长")) {
                        appState.filters.minDurationSec = nil
                        appState.filters.maxDurationSec = nil
                        appState.runQueryAndLayout()
                    }
                    Button(TroveL10n.t("filterbar.dur.short", fallback: "短视频 (≤ 15s)")) {
                        appState.filters.minDurationSec = 0.1
                        appState.filters.maxDurationSec = 15
                        appState.runQueryAndLayout()
                    }
                    Button("15s – 60s") {
                        appState.filters.minDurationSec = 15
                        appState.filters.maxDurationSec = 60
                        appState.runQueryAndLayout()
                    }
                    Button(TroveL10n.t("filterbar.dur.med", fallback: "1 分钟 – 5 分钟")) {
                        appState.filters.minDurationSec = 60
                        appState.filters.maxDurationSec = 300
                        appState.runQueryAndLayout()
                    }
                    Button(TroveL10n.t("filterbar.dur.long", fallback: "长视频 (≥ 5 分钟)")) {
                        appState.filters.minDurationSec = 300
                        appState.filters.maxDurationSec = nil
                        appState.runQueryAndLayout()
                    }
                } label: {
                    drawerMenuChip(
                        durationChipLabel,
                        isActive: appState.filters.minDurationSec != nil || appState.filters.maxDurationSec != nil
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
            }

            // Custom Date Range
            HStack(spacing: 5) {
                Toggle(TroveL10n.t("filterbar.date.from", fallback: "起"), isOn: Binding(
                    get: { appState.filters.customDateFrom != nil },
                    set: { on in
                        appState.filters.customDateFrom = on ? Calendar.current.date(byAdding: .day, value: -30, to: Date()) : nil
                        appState.runQueryAndLayout()
                    }
                ))
                .toggleStyle(.checkbox)
                .controlSize(.mini)
                .font(.caption)

                if let from = appState.filters.customDateFrom {
                    DatePicker(
                        "",
                        selection: Binding(
                            get: { from },
                            set: { next in
                                appState.filters.customDateFrom = next
                                appState.runQueryAndLayout()
                            }
                        ),
                        displayedComponents: .date
                    )
                    .labelsHidden()
                    .controlSize(.mini)
                    .frame(width: 92)
                }

                Toggle(TroveL10n.t("filterbar.date.to", fallback: "止"), isOn: Binding(
                    get: { appState.filters.customDateTo != nil },
                    set: { on in
                        appState.filters.customDateTo = on ? Date() : nil
                        appState.runQueryAndLayout()
                    }
                ))
                .toggleStyle(.checkbox)
                .controlSize(.mini)
                .font(.caption)

                if let to = appState.filters.customDateTo {
                    DatePicker(
                        "",
                        selection: Binding(
                            get: { to },
                            set: { next in
                                appState.filters.customDateTo = next
                                appState.runQueryAndLayout()
                            }
                        ),
                        displayedComponents: .date
                    )
                    .labelsHidden()
                    .controlSize(.mini)
                    .frame(width: 92)
                }
            }

            // Multi-tag AND / OR
            HStack(spacing: 6) {
                TroveGlassSegmentedControl(
                    options: TagFilterMatchMode.allCases,
                    selection: Binding(
                        get: { appState.filters.tagMatchMode },
                        set: { next in
                            appState.filters.tagMatchMode = next
                            appState.runQueryAndLayout()
                        }
                    ),
                    title: { $0.rawValue },
                    compact: true,
                    animationsEnabled: animOn
                )

                TroveGlassTextField(
                    placeholder: TroveL10n.t("filterbar.req_tag.ph_dual", fallback: "+标签 / -排除标签 (回车)"),
                    text: $reqTagDraft,
                    font: .caption,
                    paddingH: 7,
                    paddingV: 4,
                    accessibilityLabelText: TroveL10n.t("filterbar.req_tag.a11y", fallback: "添加必需标签"),
                    onSubmit: {
                        let raw = reqTagDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if raw.hasPrefix("-") {
                            let clean = String(raw.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
                            if !clean.isEmpty {
                                appState.filters.toggleExcludeTag(clean)
                                appState.runQueryAndLayout()
                            }
                        } else if !raw.isEmpty {
                            let clean = raw.hasPrefix("#") ? String(raw.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) : raw
                            if !clean.isEmpty && !appState.filters.requiredTags.contains(clean) {
                                appState.filters.excludedTags.removeAll { $0 == clean }
                                appState.filters.requiredTags.append(clean)
                                appState.runQueryAndLayout()
                            }
                        }
                        reqTagDraft = ""
                    }
                )
                .frame(width: 148)
            }

            ForEach(appState.filters.requiredTags, id: \.self) { t in
                HStack(spacing: 4) {
                    Button {
                        appState.filters.toggleExcludeTag(t)
                        appState.runQueryAndLayout()
                    } label: {
                        Text("#\(t)")
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.f("filterbar.excl.invert_to_excl", fallback: "改为排除「%@」", "#\(t)"))

                    Button {
                        appState.filters.requiredTags.removeAll { $0 == t }
                        appState.runQueryAndLayout()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(TroveL10n.f("filterbar.tag.remove_a11y", fallback: "移除标签 %@", t))
                    .help(TroveL10n.f("filterbar.tag.remove_a11y", fallback: "移除标签 %@", t))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(TroveGlassTokens.rowSelectedFill, in: Capsule())
                .overlay(
                    FilterSecondaryClickOverlay {
                        TroveHaptics.perform(.cullDecision)
                        appState.filters.toggleExcludeTag(t)
                        appState.runQueryAndLayout()
                    }
                )
            }

            ForEach(appState.filters.excludedTags, id: \.self) { t in
                HStack(spacing: 4) {
                    Button {
                        appState.filters.toggleIncludeTag(t)
                        appState.runQueryAndLayout()
                    } label: {
                        Text("−#\(t)")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Color.orange)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.f("filterbar.excl.chip_invert_help", fallback: "点按切换为仅包含「%@」", "#\(t)"))

                    Button {
                        appState.filters.excludedTags.removeAll { $0 == t }
                        appState.runQueryAndLayout()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(TroveL10n.f("filterbar.excl.chip_remove_help", fallback: "取消排除「%@」", "#\(t)"))
                    .help(TroveL10n.f("filterbar.excl.chip_remove_help", fallback: "取消排除「%@」", "#\(t)"))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.orange.opacity(0.14), in: Capsule())
            }
        }
    }

    private var advancedDrawerAudioMotionSection: some View {
        FlowLayout(spacing: 7, lineSpacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: "waveform")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.pink)
                    .frame(width: 14)

                Menu {
                    Button(TroveL10n.t("filter.audio.bpm_all", fallback: "不限 BPM")) {
                        replaceSearchTokens(prefixes: ["bpm"], with: [])
                    }
                    Button("< 90 BPM") {
                        replaceSearchTokens(prefixes: ["bpm"], with: ["bpm<90"])
                    }
                    Button("90 – 115 BPM") {
                        replaceSearchTokens(prefixes: ["bpm"], with: ["bpm>=90", "bpm<=115"])
                    }
                    Button("115 – 130 BPM") {
                        replaceSearchTokens(prefixes: ["bpm"], with: ["bpm>=115", "bpm<=130"])
                    }
                    Button("130 – 160 BPM") {
                        replaceSearchTokens(prefixes: ["bpm"], with: ["bpm>=130", "bpm<=160"])
                    }
                    Button("≥ 160 BPM") {
                        replaceSearchTokens(prefixes: ["bpm"], with: ["bpm>=160"])
                    }
                } label: {
                    let bpmActive = hasSearchToken(prefix: "bpm")
                    drawerMenuChip(
                        bpmActive ? activeSearchTokenSummary(prefix: "bpm", fallback: "BPM") : "BPM",
                        isActive: bpmActive,
                        isWarning: hasNegatedSearchToken(prefix: "bpm")
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .overlay(FilterSecondaryClickOverlay { invertSearchTokens(prefix: "bpm") })

                Menu {
                    Button(TroveL10n.t("filter.audio.key_all", fallback: "不限调性")) {
                        replaceSearchTokens(prefixes: ["key"], with: [])
                    }
                    Divider()
                    Menu(TroveL10n.t("filterbar.key.minor", fallback: "小调 (1A – 12A)")) {
                        ForEach(1...12, id: \.self) { n in
                            Button("\(n)A") {
                                replaceSearchTokens(prefixes: ["key"], with: ["key:\(n)A"])
                            }
                        }
                    }
                    Menu(TroveL10n.t("filterbar.key.major", fallback: "大调 (1B – 12B)")) {
                        ForEach(1...12, id: \.self) { n in
                            Button("\(n)B") {
                                replaceSearchTokens(prefixes: ["key"], with: ["key:\(n)B"])
                            }
                        }
                    }
                } label: {
                    let keyActive = hasSearchToken(prefix: "key")
                    drawerMenuChip(
                        keyActive ? activeSearchTokenSummary(prefix: "key", fallback: TroveL10n.t("audio.strip.col.key", fallback: "调性")) : TroveL10n.t("audio.strip.col.key", fallback: "调性"),
                        isActive: keyActive,
                        isWarning: hasNegatedSearchToken(prefix: "key")
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .overlay(FilterSecondaryClickOverlay { invertSearchTokens(prefix: "key") })
            }

            HStack(spacing: 5) {
                Menu {
                    Button(TroveL10n.t("filter.audio.lufs_all", fallback: "不限响度")) {
                        replaceSearchTokens(prefixes: ["lufs"], with: [])
                    }
                    Button(TroveL10n.t("filterbar.lufs.stream", fallback: "≤ -14 LUFS (流媒体标准)")) {
                        replaceSearchTokens(prefixes: ["lufs"], with: ["lufs<=-14"])
                    }
                    Button(TroveL10n.t("filterbar.lufs.loud", fallback: "> -14 LUFS (高响度)")) {
                        replaceSearchTokens(prefixes: ["lufs"], with: ["lufs>-14"])
                    }
                    Button(TroveL10n.t("filterbar.lufs.ambient", fallback: "≤ -20 LUFS (环境/低噪)")) {
                        replaceSearchTokens(prefixes: ["lufs"], with: ["lufs<=-20"])
                    }
                } label: {
                    let lufsActive = hasSearchToken(prefix: "lufs")
                    drawerMenuChip(
                        lufsActive ? activeSearchTokenSummary(prefix: "lufs", fallback: "LUFS") : "LUFS",
                        isActive: lufsActive,
                        isWarning: hasNegatedSearchToken(prefix: "lufs")
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .overlay(FilterSecondaryClickOverlay { invertSearchTokens(prefix: "lufs") })

                Menu {
                    Button(TroveL10n.t("filter.audio.ucs_all", fallback: "不限 UCS 分类")) {
                        replaceSearchTokens(prefixes: ["ucs"], with: [])
                    }
                    Divider()
                    ForEach(["AMB", "FOLEY", "WHOOSH", "UI", "MUS", "WATR", "WIND", "WEAP"], id: \.self) { cat in
                        Button(cat) {
                            replaceSearchTokens(prefixes: ["ucs"], with: ["ucs:\(cat)"])
                        }
                    }
                } label: {
                    let ucsActive = hasSearchToken(prefix: "ucs")
                    drawerMenuChip(
                        ucsActive ? activeSearchTokenSummary(prefix: "ucs", fallback: "UCS") : "UCS",
                        isActive: ucsActive,
                        isWarning: hasNegatedSearchToken(prefix: "ucs")
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .overlay(FilterSecondaryClickOverlay { invertSearchTokens(prefix: "ucs") })

                drawerTraitToggleChip(title: TroveL10n.t("filter.audio.stems", fallback: "Stems"), traitKey: "audio_stems")
            }

            HStack(spacing: 5) {
                Image(systemName: "film.stack")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.purple)
                    .frame(width: 14)

                drawerTraitToggleChip(title: TroveL10n.t("filter.motion.sequence", fallback: "图像序列"), traitKey: "image_sequence")
                drawerTraitToggleChip(title: TroveL10n.t("compound.kind.live_photo", fallback: "实况照片"), traitKey: "live_photo")
            }

            HStack(spacing: 5) {
                drawerTraitToggleChip(title: "VFX", traitKey: "vfx_overlay")
                drawerTraitToggleChip(title: "Log", traitKey: "log_color_space")
                drawerTraitToggleChip(title: "Lottie / Rive", traitKey: "interactive_motion")
            }
        }
    }

    private var advancedDrawerDomainDSLSection: some View {
        FlowLayout(spacing: 7, lineSpacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: "cube.transparent")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.cyan)
                    .frame(width: 14)

                Menu {
                    Button(TroveL10n.t("filter.spatial3d.tris_all", fallback: "不限面数")) {
                        replaceSearchTokens(prefixes: ["tris"], with: [])
                    }
                    Button("< 10k") { replaceSearchTokens(prefixes: ["tris"], with: ["tris<10000"]) }
                    Button("10k – 100k") { replaceSearchTokens(prefixes: ["tris"], with: ["tris>=10000", "tris<=100000"]) }
                    Button("≥ 100k") { replaceSearchTokens(prefixes: ["tris"], with: ["tris>=100000"]) }
                } label: {
                    let on = hasSearchToken(prefix: "tris")
                    drawerMenuChip(on ? activeSearchTokenSummary(prefix: "tris", fallback: "Tris") : TroveL10n.t("filter.spatial3d.tris", fallback: "面数"), isActive: on, isWarning: hasNegatedSearchToken(prefix: "tris"))
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .overlay(FilterSecondaryClickOverlay { invertSearchTokens(prefix: "tris") })

                Menu {
                    Button(TroveL10n.t("filter.spatial3d.pbr_all", fallback: "不限 PBR 槽位")) {
                        replaceSearchTokens(prefixes: ["pbr"], with: [])
                    }
                    ForEach(["albedo", "normal", "roughness", "metallic", "ao", "height"], id: \.self) { slot in
                        Button(slot.capitalized) { replaceSearchTokens(prefixes: ["pbr"], with: ["pbr:\(slot)"]) }
                    }
                } label: {
                    let on = hasSearchToken(prefix: "pbr")
                    drawerMenuChip(on ? activeSearchTokenSummary(prefix: "pbr", fallback: "PBR") : "PBR", isActive: on, isWarning: hasNegatedSearchToken(prefix: "pbr"))
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .overlay(FilterSecondaryClickOverlay { invertSearchTokens(prefix: "pbr") })

                drawerTraitToggleChip(title: "HDRI", traitKey: "hdri_360")
            }

            HStack(spacing: 5) {
                Menu {
                    Button(TroveL10n.t("filter.tools.arch_all", fallback: "不限模型架构")) {
                        replaceSearchTokens(prefixes: ["arch"], with: [])
                    }
                    ForEach(["flux", "sdxl", "sd3", "sd15", "lora"], id: \.self) { a in
                        Button(a.uppercased()) { replaceSearchTokens(prefixes: ["arch"], with: ["arch:\(a)"]) }
                    }
                } label: {
                    let on = hasSearchToken(prefix: "arch")
                    drawerMenuChip(on ? activeSearchTokenSummary(prefix: "arch", fallback: "Arch") : TroveL10n.t("filter.tools.arch", fallback: "基模"), isActive: on, isWarning: hasNegatedSearchToken(prefix: "arch"))
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .overlay(FilterSecondaryClickOverlay { invertSearchTokens(prefix: "arch") })

                drawerTraitToggleChip(title: "3D LUT", traitKey: "lut_3d")
                drawerTraitToggleChip(title: "Shader", traitKey: "shader_live")
            }

            HStack(spacing: 5) {
                Menu {
                    Button(TroveL10n.t("filter.textdoc.lang_all", fallback: "不限代码语言")) {
                        replaceSearchTokens(prefixes: ["lang"], with: [])
                    }
                    ForEach(["swift", "rust", "ts", "js", "python", "glsl", "metal", "css", "html", "json"], id: \.self) { l in
                        Button(l.uppercased()) { replaceSearchTokens(prefixes: ["lang"], with: ["lang:\(l)"]) }
                    }
                } label: {
                    let on = hasSearchToken(prefix: "lang")
                    drawerMenuChip(on ? activeSearchTokenSummary(prefix: "lang", fallback: "Lang") : TroveL10n.t("filter.textdoc.lang", fallback: "语言"), isActive: on, isWarning: hasNegatedSearchToken(prefix: "lang"))
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .overlay(FilterSecondaryClickOverlay { invertSearchTokens(prefix: "lang") })

                Menu {
                    Button(TroveL10n.t("filter.textdoc.pages_all", fallback: "不限页数")) {
                        replaceSearchTokens(prefixes: ["pages"], with: [])
                    }
                    Button(TroveL10n.t("filterbar.pages.le20", fallback: "≤ 20 页")) { replaceSearchTokens(prefixes: ["pages"], with: ["pages<=20"]) }
                    Button(TroveL10n.t("filterbar.pages.mid", fallback: "20 – 100 页")) { replaceSearchTokens(prefixes: ["pages"], with: ["pages>=20", "pages<=100"]) }
                    Button(TroveL10n.t("filterbar.pages.ge100", fallback: "≥ 100 页")) { replaceSearchTokens(prefixes: ["pages"], with: ["pages>=100"]) }
                } label: {
                    let on = hasSearchToken(prefix: "pages")
                    drawerMenuChip(on ? activeSearchTokenSummary(prefix: "pages", fallback: "Pages") : TroveL10n.t("filter.textdoc.pages", fallback: "页数"), isActive: on, isWarning: hasNegatedSearchToken(prefix: "pages"))
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .overlay(FilterSecondaryClickOverlay { invertSearchTokens(prefix: "pages") })
            }

            HStack(spacing: 5) {
                Menu {
                    Button(TroveL10n.t("filter.webarchive.site_all", fallback: "不限来源站点")) {
                        replaceSearchTokens(prefixes: ["site"], with: [])
                    }
                    ForEach(["github.com", "figma.com", "dribbble.com", "behance.net", "artstation.com"], id: \.self) { host in
                        Button(host) { replaceSearchTokens(prefixes: ["site"], with: ["site:\(host)"]) }
                    }
                } label: {
                    let on = hasSearchToken(prefix: "site")
                    drawerMenuChip(on ? activeSearchTokenSummary(prefix: "site", fallback: "Site") : TroveL10n.t("filter.webarchive.site", fallback: "站点"), isActive: on, isWarning: hasNegatedSearchToken(prefix: "site"))
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .overlay(FilterSecondaryClickOverlay { invertSearchTokens(prefix: "site") })

                drawerTraitToggleChip(title: TroveL10n.t("filter.webarchive.archive", fallback: "归档"), traitKey: "archive_inspectable")
            }
        }
    }

    private var drawerPromptTriStateChip: some View {
        let isInc = appState.filters.hasAIPromptOnly
        let isEx = appState.filters.excludeAIPrompt
        let title: String = {
            if isEx { return TroveL10n.t("filterbar.no_prompt", fallback: "排除 Prompt") }
            return TroveL10n.t("filterbar.has_prompt", fallback: "含 Prompt")
        }()
        return Button {
            if NSEvent.modifierFlags.contains(.option) {
                TroveHaptics.perform(.cullDecision)
                appState.filters.excludeAIPrompt.toggle()
                if appState.filters.excludeAIPrompt { appState.filters.hasAIPromptOnly = false }
            } else {
                appState.filters.hasAIPromptOnly.toggle()
                if appState.filters.hasAIPromptOnly { appState.filters.excludeAIPrompt = false }
            }
            appState.runQueryAndLayout()
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: isEx ? "minus.circle.fill" : (isInc ? "checkmark.circle.fill" : "text.quote"))
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.caption.weight((isInc || isEx) ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isEx ? Color.orange : (isInc ? Color.accentColor : Color.primary))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                isEx
                    ? Color.orange.opacity(0.15)
                    : (isInc ? TroveGlassTokens.rowSelectedFill : TroveGlassTokens.recessedWellFill),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .overlay(
            FilterSecondaryClickOverlay {
                TroveHaptics.perform(.cullDecision)
                appState.filters.excludeAIPrompt.toggle()
                if appState.filters.excludeAIPrompt { appState.filters.hasAIPromptOnly = false }
                appState.runQueryAndLayout()
            }
        )
        .help(TroveL10n.t("filterbar.has_prompt.help_dual", fallback: "点按筛选含 AI 提示词素材 · 右键 / ⌥点按排除含提示词素材"))
    }

    private func drawerTraitToggleChip(title: String, traitKey: String) -> some View {
        let isOn = appState.filters.requiredTraits.contains(traitKey)
        let isEx = appState.filters.excludedTraits.contains(traitKey)
        return Button {
            if NSEvent.modifierFlags.contains(.option) {
                TroveHaptics.perform(.cullDecision)
                appState.filters.toggleExcludeTrait(traitKey)
            } else {
                appState.filters.toggleIncludeTrait(traitKey)
            }
            appState.runQueryAndLayout()
        } label: {
            HStack(spacing: 3) {
                if isEx {
                    Image(systemName: "minus")
                        .font(.system(size: 8.5, weight: .bold))
                }
                Text(title)
                    .font(.caption.weight((isOn || isEx) ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isEx ? Color.orange : (isOn ? Color.accentColor : Color.primary))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                isEx
                    ? Color.orange.opacity(0.15)
                    : (isOn ? TroveGlassTokens.rowSelectedFill : TroveGlassTokens.recessedWellFill),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .overlay(
            FilterSecondaryClickOverlay {
                TroveHaptics.perform(.cullDecision)
                appState.filters.toggleExcludeTrait(traitKey)
                appState.runQueryAndLayout()
            }
        )
        .help(TroveL10n.f("filterbar.trait.help_dual", fallback: "点按筛选「%@」· 右键 / ⌥点按排除", title))
    }

    private func tokenMatchesPrefix(_ token: String, prefix: String) -> Bool {
        var lower = token.lowercased()
        if lower.hasPrefix("-") { lower.removeFirst() }
        guard lower.hasPrefix(prefix) else { return false }
        let rest = lower.dropFirst(prefix.count)
        return rest.hasPrefix(":") || rest.hasPrefix("=") || rest.hasPrefix(">") || rest.hasPrefix("<") || rest.hasPrefix("!")
    }

    private func hasSearchToken(prefix: String) -> Bool {
        appState.searchText
            .split(whereSeparator: \.isWhitespace)
            .contains { tokenMatchesPrefix(String($0), prefix: prefix) }
    }

    private func hasNegatedSearchToken(prefix: String) -> Bool {
        appState.searchText
            .split(whereSeparator: \.isWhitespace)
            .contains { tok in
                let s = String(tok)
                return s.hasPrefix("-") && tokenMatchesPrefix(s, prefix: prefix)
            }
    }

    private func activeSearchTokenSummary(prefix: String, fallback: String) -> String {
        let matches = appState.searchText
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { tokenMatchesPrefix($0, prefix: prefix) }
        guard !matches.isEmpty else { return fallback }
        if matches.count == 1 {
            return matches[0]
        }
        return "\(prefix.uppercased())(\(matches.count))"
    }

    private func replaceSearchTokens(prefixes: [String], with replacements: [String]) {
        let negateByOption = !replacements.isEmpty && NSEvent.modifierFlags.contains(.option)
        let effectiveReplacements: [String] = negateByOption
            ? replacements.map { $0.hasPrefix("-") ? $0 : "-\($0)" }
            : replacements
        var kept = appState.searchText
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { tok in !prefixes.contains { tokenMatchesPrefix(tok, prefix: $0) } }
        kept.append(contentsOf: effectiveReplacements)
        appState.searchText = kept.joined(separator: " ")
        appState.runQueryAndLayout()
    }

    private func invertSearchTokens(prefix: String) {
        var updated = appState.searchText
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        var changed = false
        for i in updated.indices where tokenMatchesPrefix(updated[i], prefix: prefix) {
            if updated[i].hasPrefix("-") {
                updated[i].removeFirst()
            } else {
                updated[i] = "-\(updated[i])"
            }
            changed = true
        }
        guard changed else { return }
        TroveHaptics.perform(.cullDecision)
        appState.searchText = updated.joined(separator: " ")
        appState.runQueryAndLayout()
    }

    private func drawerMenuChip(_ title: String, isActive: Bool, isWarning: Bool = false) -> some View {
        let tint: Color = isWarning ? .orange : .accentColor
        return HStack(spacing: 3) {
            Text(title)
                .font(.caption.weight(isActive ? .semibold : .medium))
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 7.5, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .foregroundStyle(isActive ? tint : Color.primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            isActive
                ? (isWarning ? Color.orange.opacity(0.15) : TroveGlassTokens.rowSelectedFill)
                : TroveGlassTokens.recessedWellFill,
            in: Capsule()
        )
        .contentShape(Capsule())
        .help(title)
    }

    private var isoChipLabel: String {
        switch (appState.filters.minISO, appState.filters.maxISO) {
        case (let lo?, let hi?): return "ISO \(lo)-\(hi)"
        case (let lo?, nil): return "ISO ≥\(lo)"
        case (nil, let hi?): return "ISO ≤\(hi)"
        case (nil, nil): return "ISO"
        }
    }

    private var durationChipLabel: String {
        switch (appState.filters.minDurationSec, appState.filters.maxDurationSec) {
        case (let lo?, let hi?): return "\(Int(lo))-\(Int(hi))s"
        case (let lo?, nil): return "≥\(Int(lo))s"
        case (nil, let hi?): return "≤\(Int(hi))s"
        case (nil, nil): return TroveL10n.t("filterbar.dur.label", fallback: "视频时长")
        }
    }

    private func pickColorWithEyedropper(exclude: Bool = false) {
        let sampler = NSColorSampler()
        sampler.show { picked in
            guard let srgb = picked?.usingColorSpace(.sRGB) else { return }
            let r = Int(round(max(0, min(1, srgb.redComponent)) * 255.0))
            let g = Int(round(max(0, min(1, srgb.greenComponent)) * 255.0))
            let b = Int(round(max(0, min(1, srgb.blueComponent)) * 255.0))
            let hex = String(format: "#%02X%02X%02X", r, g, b)
            Task { @MainActor in
                if exclude {
                    appState.filters.toggleExcludeColor(hex)
                    appState.runQueryAndLayout()
                    appState.showToast(TroveL10n.f("filterbar.color.sampled_excl_toast", fallback: "已排除吸色 %@ 相近色调", hex))
                } else {
                    appState.filters.toggleIncludeColor(hex)
                    appState.runQueryAndLayout()
                    appState.showToast(TroveL10n.f("filterbar.color.sampled_toast", fallback: "已按吸色 %@ 筛选相近色调", hex))
                }
            }
        }
    }

    private var stripDivider: some View {
        Rectangle()
            .fill(TroveGlassTokens.hairlineDivider)
            .frame(width: 1, height: 14)
            .accessibilityHidden(true)
    }

    // MARK: - Exclusion Menu

    private func excludeMenu() -> some View {
        let structCnt = appState.filters.totalExclusionCount
        let semActive = appState.hasActiveSemanticExclusion
        let totalCnt = structCnt + (semActive ? max(1, appState.semanticNegativeTerms.count) : 0)
        let title: String = {
            if semActive && structCnt == 0 {
                return TroveL10n.t("filterbar.sem_excl.pill_short", fallback: "语义排除")
            }
            if totalCnt > 0 {
                return TroveL10n.f("filterbar.excl_n", fallback: "排除 %d", totalCnt)
            }
            return TroveL10n.t("filterbar.excl", fallback: "排除")
        }()
        return Button {
            togglePopover(.exclude)
        } label: {
            FilterChipVisual(
                title: title,
                systemImage: semActive ? "sparkles" : "minus.circle",
                isActive: totalCnt > 0,
                warningTint: true
            )
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .fixedSize()
        .help(TroveL10n.t("filterbar.excl.hub_help", fallback: "全库语义排除、标签/扩展名排除及全部排除项管理"))
        .popover(isPresented: popoverBinding(for: .exclude), arrowEdge: .bottom) {
            excludeHubPopover()
        }
        .contextMenu {
            if semActive {
                Button(TroveL10n.t("filterbar.sem_excl.clear_help", fallback: "清除语义排除")) {
                    appState.clearSemanticExclusion()
                }
            }
            if totalCnt > 0 {
                Button(TroveL10n.f("filterbar.excl.clear_n", fallback: "清除全部排除项 (%d)", totalCnt)) {
                    appState.filters.clearAllExclusions()
                    if appState.hasActiveSemanticExclusion {
                        appState.clearSemanticExclusion(runQuery: false)
                    }
                    appState.runQueryAndLayout()
                }
                Divider()
            }
            Button(
                appState.filters.excludedTriageFlags.contains(.reject)
                    ? TroveL10n.t("filterbar.triage.unexcl_reject", fallback: "✓ 已隐藏淘汰项")
                    : TroveL10n.t("filterbar.triage.excl_reject", fallback: "排除已淘汰素材")
            ) {
                appState.filters.toggleExcludeTriage(.reject)
                appState.runQueryAndLayout()
            }
            Button(
                appState.filters.excludedResolutions.contains(.small)
                    ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", ResolutionFilter.small.label)
                    : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", ResolutionFilter.small.label)
            ) {
                appState.filters.toggleExcludeResolution(.small)
                appState.runQueryAndLayout()
            }
            Button(
                appState.filters.excludedColorHexes.contains("grayscale")
                    ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", TroveL10n.t("model.color.gray", fallback: "黑白灰"))
                    : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", TroveL10n.t("model.color.gray", fallback: "黑白灰"))
            ) {
                appState.filters.toggleExcludeColor("grayscale")
                appState.runQueryAndLayout()
            }
        }
    }

    func excludeHubPopover() -> some View {
        let totalStruct = appState.filters.totalExclusionCount
        let semActive = appState.hasActiveSemanticExclusion
        let hasSemanticReady = aiModels.isSemanticReady && (semanticEngine.indexedCount > 0 || semanticEngine.indexedVideoKeyframeCount > 0)
        let hasVLM = appState.localVLM.enrichedCount > 0
        let canRunSemanticExclusion = hasSemanticReady || hasVLM
        let negTerms = appState.semanticNegativeTerms
        let tagCandidates: [String] = {
            var list = appState.tags.prefix(12).map(\.name)
            for ex in appState.filters.excludedTags where !list.contains(ex) {
                list.insert(ex, at: 0)
            }
            return list
        }()
        let extCandidates: [String] = {
            var list = appState.exts.prefix(10).map(\.ext)
            for ex in appState.filters.excludedExts where !list.contains(ex) {
                list.insert(ex, at: 0)
            }
            return list
        }()

        return VStack(alignment: .leading, spacing: 10) {
            FilterPopoverHeader(
                title: TroveL10n.t("filterbar.excl.hub_title", fallback: "排除与全库语义过滤"),
                canClear: totalStruct > 0 || semActive
            ) {
                semanticExcludeDraft = ""
                appState.filters.clearAllExclusions()
                if appState.hasActiveSemanticExclusion {
                    appState.clearSemanticExclusion(runQuery: false)
                }
                appState.runQueryAndLayout()
            }

            // Section 1: Library-Wide Semantic Exclusion (works WITHOUT any positive semantic search!)
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.orange)
                    Text(TroveL10n.t("filterbar.sem_excl.section_title", fallback: "全库语义排除画面内容"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    if appState.isSemanticExcluding {
                        ProgressView()
                            .controlSize(.mini)
                    } else if semActive && appState.semanticExclusionStatusMessage == nil {
                        Text(
                            searchDSL.isSemanticExclusionTruncated
                                ? TroveL10n.f("filterbar.sem_excl.count_trunc_fmt", fallback: "已排 %@+", TroveFormat.count(appState.semanticExcludedIds.count))
                                : TroveL10n.f("filterbar.sem_excl.count_fmt", fallback: "已排 %@", TroveFormat.count(appState.semanticExcludedIds.count))
                        )
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Color.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                    }
                }

                Text(TroveL10n.t("filterbar.sem_excl.section_desc", fallback: "无需输入语义搜索词，可直接对全库或当前筛选生效；多词用逗号或顿号分隔（如：文字、水印、黑白）"))
                    .font(.caption2)
                    .foregroundStyle(TroveGlassTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)

                if canRunSemanticExclusion {
                    HStack(spacing: 6) {
                        TroveGlassTextField(
                            placeholder: TroveL10n.t("hud.sem.excl_ph", fallback: "输入排除词…"),
                            text: $semanticExcludeDraft,
                            leadingIcon: "minus.circle",
                            font: .caption,
                            showsClearButton: true,
                            paddingH: 8,
                            paddingV: 5,
                            accessibilityLabelText: TroveL10n.t("filterbar.sem_excl.input_a11y", fallback: "全库语义排除输入框"),
                            onSubmit: {
                                appState.applySemanticNegativeQuery(semanticExcludeDraft)
                            }
                        )

                        TroveGlassPillButton(
                            title: TroveL10n.t("common.apply", fallback: "应用"),
                            style: .accent,
                            compact: true
                        ) {
                            appState.applySemanticNegativeQuery(semanticExcludeDraft)
                        }
                    }

                    if !negTerms.isEmpty {
                        FlowLayout(spacing: 5, lineSpacing: 5) {
                            ForEach(negTerms, id: \.self) { term in
                                HStack(spacing: 4) {
                                    Text("− \(term)")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(Color.orange)
                                    Button {
                                        appState.removeSemanticNegativeTerm(term)
                                        semanticExcludeDraft = appState.semanticNegativeQuery
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 8, weight: .bold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(TroveL10n.f("filterbar.excl.chip_remove_help", fallback: "取消排除「%@」", term))
                                    .help(TroveL10n.f("filterbar.excl.chip_remove_help", fallback: "取消排除「%@」", term))
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        Text(TroveL10n.t("filterbar.sem_excl.strength", fallback: "排除强度"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        TroveGlassSegmentedControl(
                            options: SemanticSensitivity.allCases,
                            selection: Binding(
                                get: { appState.semanticSensitivity },
                                set: { next in
                                    appState.semanticSensitivity = next
                                    appState.refreshActiveSemanticSearch()
                                }
                            ),
                            title: { $0.label },
                            compact: true,
                            animationsEnabled: appState.displayOptions.enableAnimations
                        )
                    }

                    if let statusMsg = appState.semanticExclusionStatusMessage, !statusMsg.isEmpty {
                        Text(statusMsg)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                } else {
                    HStack(spacing: 8) {
                        Text(
                            !aiModels.isSemanticReady
                                ? TroveL10n.t("filterbar.sem_excl.need_model", fallback: "安装本地语义模型后即可开启全库语义排除")
                                : TroveL10n.t("filterbar.sem_excl.need_index", fallback: "建立语义索引后即可全库排除指定画面内容")
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        if !aiModels.isSemanticReady {
                            TroveGlassPillButton(
                                title: TroveL10n.t("hud.sem.install_model", fallback: "安装模型…"),
                                style: .accent,
                                compact: true
                            ) {
                                openPopover = nil
                                appState.openAIStudio(tab: .models)
                            }
                        } else if !semanticEngine.isBuilding {
                            TroveGlassPillButton(
                                title: TroveL10n.t("hud.sem.start_index", fallback: "开始分析"),
                                style: .accent,
                                compact: true
                            ) {
                                semanticEngine.buildIndex(appState: appState, packId: aiModels.activeSemanticPackId)
                            }
                        } else {
                            ProgressView()
                                .controlSize(.mini)
                        }
                    }
                    .padding(8)
                    .background(TroveGlassTokens.recessedWellFill, in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
                }
            }

            TroveGlassDivider()

            // Section 2: Quick Tag & Extension Exclusions
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(TroveL10n.t("filterbar.excl.tags", fallback: "排除标签"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    TroveGlassTextField(
                        placeholder: TroveL10n.t("filterbar.excl.tag_input_ph", fallback: "输入标签回车…"),
                        text: $exclTagDraft,
                        font: .caption2,
                        paddingH: 7,
                        paddingV: 3,
                        accessibilityLabelText: TroveL10n.t("filterbar.excl.tags", fallback: "排除标签"),
                        onSubmit: {
                            let clean = exclTagDraft
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                                .trimmingCharacters(in: CharacterSet(charactersIn: "#-"))
                            if !clean.isEmpty {
                                appState.filters.toggleExcludeTag(clean)
                                appState.runQueryAndLayout()
                            }
                            exclTagDraft = ""
                        }
                    )
                    .frame(width: 120)
                }

                if !tagCandidates.isEmpty {
                    FlowLayout(spacing: 5, lineSpacing: 5) {
                        ForEach(tagCandidates, id: \.self) { tag in
                            let ex = appState.filters.excludedTags.contains(tag)
                            Button {
                                TroveHaptics.perform(.cullDecision)
                                appState.filters.toggleExcludeTag(tag)
                                appState.runQueryAndLayout()
                            } label: {
                                Text(ex ? "−#\(tag)" : "#\(tag)")
                                    .font(.caption2.weight(ex ? .semibold : .medium))
                                    .foregroundStyle(ex ? Color.orange : Color.primary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(
                                        ex ? Color.orange.opacity(0.16) : TroveGlassTokens.recessedWellFill,
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if !extCandidates.isEmpty {
                TroveGlassDivider()
                VStack(alignment: .leading, spacing: 6) {
                    Text(TroveL10n.t("filterbar.excl.exts", fallback: "排除扩展名"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    FlowLayout(spacing: 5, lineSpacing: 5) {
                        ForEach(extCandidates, id: \.self) { ext in
                            let ex = appState.filters.excludedExts.contains(where: { $0.caseInsensitiveCompare(ext) == .orderedSame })
                            Button {
                                TroveHaptics.perform(.cullDecision)
                                appState.filters.toggleExcludeExt(ext)
                                appState.runQueryAndLayout()
                            } label: {
                                Text(ex ? "−.\(ext.uppercased())" : ".\(ext.uppercased())")
                                    .font(.caption2.weight(ex ? .semibold : .medium).monospaced())
                                    .foregroundStyle(ex ? Color.orange : Color.primary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(
                                        ex ? Color.orange.opacity(0.16) : TroveGlassTokens.recessedWellFill,
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 316)
        .troveGlassPanel(edge: .floating)
    }

    @ViewBuilder
    func excludeMenuItems() -> some View {
        let totalEx = appState.filters.totalExclusionCount + (appState.hasActiveSemanticExclusion ? 1 : 0)
        Button {
            semanticExcludeDraft = appState.semanticNegativeQuery
            // Defer popover presentation one runloop tick so NSMenu teardown never swallows it.
            DispatchQueue.main.async {
                openPopover = .exclude
            }
        } label: {
            Label(
                appState.hasActiveSemanticExclusion
                    ? TroveL10n.f("filterbar.sem_excl.chip_fmt", fallback: "语义排除: %@", appState.semanticNegativeQuery)
                    : TroveL10n.t("filterbar.sem_excl.open_menu", fallback: "全库语义排除画面内容…"),
                systemImage: "sparkles"
            )
        }
        Divider()
        if totalEx > 0 {
            Button(TroveL10n.f("filterbar.excl.clear_n", fallback: "清除全部排除项 (%d)", totalEx)) {
                appState.filters.clearAllExclusions()
                if appState.hasActiveSemanticExclusion {
                    appState.clearSemanticExclusion(runQuery: false)
                }
                appState.runQueryAndLayout()
            }
            Divider()
        }

        Menu(TroveL10n.t("filterbar.excl.shapes", fallback: "排除版式")) {
            if let curShape = appState.filters.shape {
                Button(TroveL10n.f("filterbar.excl.switch_shape", fallback: "改为排除「%@」", curShape.label)) {
                    appState.filters.toggleExcludeShape(curShape)
                    appState.runQueryAndLayout()
                }
                Divider()
            }
            ForEach(ShapeFilter.allCases) { sh in
                let ex = appState.filters.excludedShapes.contains(sh)
                Button(
                    ex
                        ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", sh.label)
                        : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", sh.label)
                ) {
                    appState.filters.toggleExcludeShape(sh)
                    appState.runQueryAndLayout()
                }
            }
        }

        Menu(TroveL10n.t("filterbar.excl.exts", fallback: "排除扩展名")) {
            let extCandidates: [String] = {
                var list = appState.exts.prefix(16).map(\.ext)
                for ex in appState.filters.excludedExts where !list.contains(ex) {
                    list.insert(ex, at: 0)
                }
                return list
            }()
            if extCandidates.isEmpty {
                Text(TroveL10n.t("filterbar.excl.no_exts", fallback: "暂无可用扩展名"))
            } else {
                ForEach(extCandidates, id: \.self) { ext in
                    let ex = appState.filters.excludedExts.contains(where: { $0.caseInsensitiveCompare(ext) == .orderedSame })
                    let extTok = ".\(ext.uppercased())"
                    Button(
                        ex
                            ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", extTok)
                            : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", extTok)
                    ) {
                        appState.filters.toggleExcludeExt(ext)
                        appState.runQueryAndLayout()
                    }
                }
            }
        }

        Menu(TroveL10n.t("filterbar.excl.tags", fallback: "排除标签")) {
            let tagCandidates: [String] = {
                var list = appState.tags.prefix(20).map(\.name)
                for ex in appState.filters.excludedTags where !list.contains(ex) {
                    list.insert(ex, at: 0)
                }
                return list
            }()
            if tagCandidates.isEmpty {
                Text(TroveL10n.t("filterbar.excl.no_tags", fallback: "暂无可用标签"))
            } else {
                ForEach(tagCandidates, id: \.self) { tag in
                    let ex = appState.filters.excludedTags.contains(tag)
                    let tagTok = "#\(tag)"
                    Button(
                        ex
                            ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", tagTok)
                            : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", tagTok)
                    ) {
                        appState.filters.toggleExcludeTag(tag)
                        appState.runQueryAndLayout()
                    }
                }
            }
        }
    }
}
