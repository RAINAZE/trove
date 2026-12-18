import AppKit
import SwiftUI

// MARK: - Contract B (W9 + W10): Slim Active Filter Chip Strip & Quick Cull Session Bar

struct ActiveFilterSummaryStripView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var searchDSL: SearchDSLStore
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var fontLensState: FontLensState

    init(appState: AppState, searchDSL: SearchDSLStore) {
        self.appState = appState
        self.searchDSL = searchDSL
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._fontLensState = ObservedObject(wrappedValue: appState.fontLensState)
    }

    private struct SummaryChip: Identifiable {
        let id: String
        let icon: String
        let swatchHex: String?
        let title: String
        let tint: Color
        let onRemove: () -> Void
    }

    private var shouldShowFilterChips: Bool {
        !searchDSL.showFilterBar && appState.activeFilterChipCount > 0
    }

    private var shouldShowCullBar: Bool {
        searchDSL.showCullSessionBar && !appState.scope.isNonWallScope && appState.libHandle != nil
    }

    private var activeSummaryChips: [SummaryChip] {
        let f = searchDSL.filters
        var chips: [SummaryChip] = []

        if let exact = f.exactRating {
            let lbl = exact == 0
                ? TroveL10n.t("filterbar.rating.unrated", fallback: "未评分")
                : String(repeating: "★", count: exact)
            chips.append(SummaryChip(id: "rating.exact", icon: "star.fill", swatchHex: nil, title: lbl, tint: .orange) {
                appState.filters.exactRating = nil
                appState.runQueryAndLayout()
            })
        } else if let minR = f.minRating {
            chips.append(SummaryChip(id: "rating.min", icon: "star.fill", swatchHex: nil, title: "★\(minR)+", tint: .orange) {
                appState.filters.minRating = nil
                appState.runQueryAndLayout()
            })
        }

        if let hex = f.colorHex {
            chips.append(SummaryChip(id: "color.primary", icon: "paintpalette", swatchHex: hex, title: hex.uppercased(), tint: .accentColor) {
                if let next = appState.searchDSL.harmonyColorHexes.first {
                    appState.filters.colorHex = next
                    appState.searchDSL.harmonyColorHexes.removeFirst()
                } else {
                    appState.filters.colorHex = nil
                }
                appState.runQueryAndLayout()
            })
        }

        if let toneLabel = f.toneOptics.toneSummaryLabel {
            chips.append(SummaryChip(id: "tone.optics.tone", icon: "circle.lefthalf.filled", swatchHex: nil, title: toneLabel, tint: .accentColor) {
                appState.filters.toneOptics.clearTone()
                appState.runQueryAndLayout()
            })
        }

        if let optColorLabel = f.toneOptics.opticsColorSummaryLabel {
            chips.append(SummaryChip(id: "tone.optics.color", icon: "dial.medium", swatchHex: nil, title: optColorLabel, tint: .accentColor) {
                appState.filters.toneOptics.clearOpticsColor()
                appState.runQueryAndLayout()
            })
        }

        for hHex in searchDSL.harmonyColorHexes {
            chips.append(SummaryChip(id: "color.harmony.\(hHex)", icon: "paintpalette", swatchHex: hHex, title: "+\(hHex.uppercased())", tint: .accentColor) {
                appState.searchDSL.removeHarmonyColor(hHex)
                appState.runQueryAndLayout()
            })
        }

        if let dom = f.domain, dom != .unknown {
            chips.append(SummaryChip(id: "domain", icon: dom.sfSymbol, swatchHex: nil, title: dom.displayName, tint: .accentColor) {
                appState.filters.domain = nil
                appState.runQueryAndLayout()
            })
        }

        if let rep = f.representation {
            chips.append(SummaryChip(id: "rep", icon: rep.sfSymbol, swatchHex: nil, title: rep.displayName, tint: .accentColor) {
                appState.filters.representation = nil
                appState.runQueryAndLayout()
            })
        }

        if let fk = f.formatKey, !fk.isEmpty {
            chips.append(SummaryChip(id: "format", icon: "doc", swatchHex: nil, title: fk.uppercased(), tint: .accentColor) {
                appState.filters.formatKey = nil
                appState.runQueryAndLayout()
            })
        }

        if let sh = f.shape {
            chips.append(SummaryChip(id: "shape", icon: "aspectratio", swatchHex: nil, title: sh.label, tint: .accentColor) {
                appState.filters.shape = nil
                appState.runQueryAndLayout()
            })
        }

        if let res = f.resolution {
            chips.append(SummaryChip(id: "res", icon: "viewfinder", swatchHex: nil, title: res.label, tint: .accentColor) {
                appState.filters.resolution = nil
                appState.runQueryAndLayout()
            })
        }

        if let dr = f.dateRange {
            chips.append(SummaryChip(id: "date", icon: "calendar", swatchHex: nil, title: dr.label, tint: .accentColor) {
                appState.filters.dateRange = nil
                appState.runQueryAndLayout()
            })
        }

        if let tr = f.triageFilter {
            let lbl: String = {
                switch tr {
                case .pick: return TroveL10n.t("inspector.triage.pick", fallback: "精选")
                case .reject: return TroveL10n.t("inspector.triage.reject", fallback: "淘汰")
                case .none: return TroveL10n.t("filterbar.triage.unflagged", fallback: "未标记")
                }
            }()
            let tint: Color = (tr == .pick) ? .green : (tr == .reject ? .red : .secondary)
            chips.append(SummaryChip(id: "triage", icon: "checklist", swatchHex: nil, title: lbl, tint: tint) {
                appState.filters.triageFilter = nil
                appState.runQueryAndLayout()
            })
        }

        if let query = f.peopleQuery {
            chips.append(SummaryChip(id: "people", icon: "person.2", swatchHex: nil,
                                     title: query.title(in: appState), tint: .accentColor) {
                appState.filters.peopleQuery = nil
                appState.runQueryAndLayout()
            })
        }
        if let p = f.person, !p.isEmpty {
            chips.append(SummaryChip(id: "person", icon: "person", swatchHex: nil, title: "@\(p)", tint: .accentColor) {
                appState.filters.person = nil
                appState.runQueryAndLayout()
            })
        }

        if !f.cameraFilter.trimmingCharacters(in: .whitespaces).isEmpty {
            chips.append(SummaryChip(id: "camera", icon: "camera", swatchHex: nil, title: f.cameraFilter, tint: .accentColor) {
                appState.filters.cameraFilter = ""
                appState.runQueryAndLayout()
            })
        }

        if !f.lensFilter.trimmingCharacters(in: .whitespaces).isEmpty {
            chips.append(SummaryChip(id: "lens", icon: "camera.aperture", swatchHex: nil, title: f.lensFilter, tint: .accentColor) {
                appState.filters.lensFilter = ""
                appState.runQueryAndLayout()
            })
        }

        if f.minISO != nil || f.maxISO != nil {
            let lbl = "ISO \(f.minISO.map(String.init) ?? "")–\(f.maxISO.map(String.init) ?? "")"
            chips.append(SummaryChip(id: "iso", icon: "dial.medium", swatchHex: nil, title: lbl, tint: .accentColor) {
                appState.filters.minISO = nil
                appState.filters.maxISO = nil
                appState.runQueryAndLayout()
            })
        }

        if let ap = f.maxAperture {
            chips.append(SummaryChip(id: "aperture", icon: "camera.aperture", swatchHex: nil, title: String(format: "≤ f/%.1f", ap), tint: .accentColor) {
                appState.filters.maxAperture = nil
                appState.runQueryAndLayout()
            })
        }

        if !f.aiGenerator.trimmingCharacters(in: .whitespaces).isEmpty {
            chips.append(SummaryChip(id: "aigen", icon: "wand.and.stars", swatchHex: nil, title: f.aiGenerator, tint: .purple) {
                appState.filters.aiGenerator = ""
                appState.runQueryAndLayout()
            })
        }

        if !f.aiModel.trimmingCharacters(in: .whitespaces).isEmpty {
            chips.append(SummaryChip(id: "aimodel", icon: "cpu", swatchHex: nil, title: f.aiModel, tint: .purple) {
                appState.filters.aiModel = ""
                appState.runQueryAndLayout()
            })
        }

        if !f.aiLora.trimmingCharacters(in: .whitespaces).isEmpty {
            chips.append(SummaryChip(id: "ailora", icon: "sparkles", swatchHex: nil, title: "LoRA: \(f.aiLora)", tint: .purple) {
                appState.filters.aiLora = ""
                appState.runQueryAndLayout()
            })
        }

        if f.hasAIPromptOnly {
            chips.append(SummaryChip(id: "aiprompt", icon: "text.quote", swatchHex: nil, title: TroveL10n.t("filterbar.adv.has_prompt", fallback: "含 AI 提示词"), tint: .purple) {
                appState.filters.hasAIPromptOnly = false
                appState.runQueryAndLayout()
            })
        }

        if !f.requiredTags.isEmpty {
            chips.append(SummaryChip(id: "reqtags", icon: "number", swatchHex: nil, title: f.requiredTags.map { "#\($0)" }.joined(separator: " "), tint: .accentColor) {
                appState.filters.requiredTags.removeAll()
                appState.runQueryAndLayout()
            })
        }

        if !f.requiredTraits.isEmpty {
            chips.append(SummaryChip(id: "traits", icon: "sparkles", swatchHex: nil, title: f.requiredTraits.joined(separator: ", "), tint: .accentColor) {
                appState.filters.requiredTraits.removeAll()
                appState.runQueryAndLayout()
            })
        }

        if appState.hasActiveSemanticExclusion && !appState.isSemanticInputActive {
            let neg = appState.semanticNegativeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let semLabel: String = {
                if appState.isSemanticExcluding {
                    return TroveL10n.f("filterbar.sem_excl.computing_chip", fallback: "语义排除: %@…", neg)
                }
                if !appState.semanticExcludedIds.isEmpty {
                    let cntStr = searchDSL.isSemanticExclusionTruncated
                        ? "\(TroveFormat.count(appState.semanticExcludedIds.count))+"
                        : TroveFormat.count(appState.semanticExcludedIds.count)
                    return TroveL10n.f("filterbar.sem_excl.chip_count_fmt", fallback: "语义排除: %@ (%@)", neg, cntStr)
                }
                return TroveL10n.f("filterbar.sem_excl.chip_fmt", fallback: "语义排除: %@", neg)
            }()
            chips.append(SummaryChip(
                id: "sem_excl",
                icon: "sparkles",
                swatchHex: nil,
                title: semLabel,
                tint: .orange
            ) {
                appState.clearSemanticExclusion()
            })
        }

        if f.totalExclusionCount > 0 {
            chips.append(SummaryChip(
                id: "exclusions",
                icon: "minus.circle.fill",
                swatchHex: nil,
                title: TroveL10n.f("filterbar.excl_n", fallback: "排除 %d", f.totalExclusionCount),
                tint: .orange
            ) {
                appState.filters.clearAllExclusions()
                appState.runQueryAndLayout()
            })
        }

        if appState.cloudFilterMode != .all {
            chips.append(SummaryChip(id: "cloud", icon: appState.cloudFilterMode.sfSymbol, swatchHex: nil, title: appState.cloudFilterMode.label, tint: .blue) {
                appState.setCloudFilterMode(.all)
            })
        }

        if appState.lensState.resolvedLens == .videoWall && appState.videoLensState.isAnyFilterActive {
            chips.append(SummaryChip(
                id: "videolens",
                icon: "film",
                swatchHex: nil,
                title: TroveL10n.t("filterbar.chip.video_lens", fallback: "视频筛选"),
                tint: .accentColor
            ) {
                appState.videoLensState.resetFilters()
            })
        }

        if appState.lensState.resolvedLens == .fontTryoutWall && fontLensState.hasActiveFontFilters {
            chips.append(SummaryChip(
                id: "fontlens",
                icon: "textformat",
                swatchHex: nil,
                title: TroveL10n.t("filterbar.chip.font_lens", fallback: "字体筛选"),
                tint: .accentColor
            ) {
                appState.fontLensState.resetFilters()
                appState.runQueryAndLayout()
            })
        }

        return chips
    }

    var body: some View {
        let chips = shouldShowFilterChips ? activeSummaryChips : []
        if !chips.isEmpty || shouldShowCullBar {
            VStack(spacing: 6) {
                if !chips.isEmpty {
                    HStack(spacing: 6) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 5) {
                                ForEach(chips) { chip in
                                    HStack(spacing: 4) {
                                        if chip.id == "sem_excl" && appState.isSemanticExcluding {
                                            ProgressView()
                                                .controlSize(.mini)
                                                .frame(width: 10, height: 10)
                                        } else if let hex = chip.swatchHex {
                                            Circle()
                                                .fill(TroveFormat.colorFromName(hex) ?? chip.tint)
                                                .frame(width: 9, height: 9)
                                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.5))
                                        } else {
                                            Image(systemName: chip.icon)
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(chip.tint)
                                        }
                                        Text(chip.title)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Button(action: chip.onRemove) {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 8.5, weight: .bold))
                                                .foregroundStyle(.secondary)
                                                .frame(width: 14, height: 14)
                                                .contentShape(Circle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(TroveL10n.f("filterbar.chip.remove_a11y", fallback: "移除筛选条件 %@", chip.title))
                                    }
                                    .padding(.leading, 8)
                                    .padding(.trailing, 5)
                                    .padding(.vertical, 3.5)
                                    .background(chip.tint.opacity(0.11), in: Capsule())
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(chip.tint.opacity(0.24), lineWidth: 0.6)
                                            .allowsHitTesting(false)
                                    )
                                }
                            }
                            .padding(.vertical, 1)
                        }
                        .frame(minWidth: 0, maxWidth: .infinity)

                        Divider()
                            .frame(height: 14)

                        FilterActionCapsuleButton(
                            title: TroveL10n.t("filterbar.summary.expand", fallback: "筛选栏"),
                            systemImage: "line.3.horizontal.decrease",
                            isDisabled: false
                        ) {
                            appState.showFilterBar = true
                        }

                        FilterActionCapsuleButton(
                            title: TroveL10n.t("action.clear", fallback: "清除"),
                            systemImage: "xmark.circle",
                            isDisabled: false
                        ) {
                            appState.resetActiveFilters()
                            appState.runQueryAndLayout()
                        }
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, 4)
                    .frame(height: TroveGlassTokens.toolbarPillHeight)
                    .frame(maxWidth: 940, alignment: .leading)
                    .troveFilterBarGlassCapsule(interactive: true)
                }

                if shouldShowCullBar {
                    cullSessionBar
                }
            }
        }
    }

    private var cullSessionBar: some View {
        let counts = appState.activeQueryTriageCounts()
        let activeTriage = searchDSL.filters.triageFilter
        return HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "checklist")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("cull.bar.title", fallback: "快速审片"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            cullFilterPill(
                title: TroveL10n.f("cull.bar.all_n", fallback: "全部 %d", counts.total),
                isSelected: activeTriage == nil && searchDSL.filters.excludedTriageFlags.isEmpty,
                isExcluded: false,
                tint: .accentColor
            ) {
                appState.filters.triageFilter = nil
                appState.filters.excludedTriageFlags.removeAll()
                appState.runQueryAndLayout()
            }

            cullFilterPill(
                title: TroveL10n.f("cull.bar.untriaged_n", fallback: "未标 %d", counts.untriaged),
                isSelected: activeTriage == TriageFlag.none,
                isExcluded: searchDSL.filters.excludedTriageFlags.contains(TriageFlag.none),
                tint: .secondary,
                onExclude: {
                    appState.filters.toggleExcludeTriage(TriageFlag.none)
                    appState.runQueryAndLayout()
                }
            ) {
                appState.filters.toggleIncludeTriage(TriageFlag.none)
                appState.runQueryAndLayout()
            }

            cullFilterPill(
                title: TroveL10n.f("cull.bar.pick_n", fallback: "精选 %d", counts.picks),
                isSelected: activeTriage == .pick,
                isExcluded: searchDSL.filters.excludedTriageFlags.contains(.pick),
                tint: .green,
                onExclude: {
                    appState.filters.toggleExcludeTriage(.pick)
                    appState.runQueryAndLayout()
                }
            ) {
                appState.filters.toggleIncludeTriage(.pick)
                appState.runQueryAndLayout()
            }

            cullFilterPill(
                title: TroveL10n.f("cull.bar.reject_n", fallback: "淘汰 %d", counts.rejects),
                isSelected: activeTriage == .reject,
                isExcluded: searchDSL.filters.excludedTriageFlags.contains(.reject),
                tint: .red,
                onExclude: {
                    appState.filters.toggleExcludeTriage(.reject)
                    appState.runQueryAndLayout()
                }
            ) {
                appState.filters.toggleIncludeTriage(.reject)
                appState.runQueryAndLayout()
            }

            Divider().frame(height: 12)

            CullAdvanceMenu(search: searchDSL)

            if counts.rejects > 0 && appState.scope != .trash {
                Button {
                    appState.selectAndTrashRejectedInActiveQuery()
                } label: {
                    Label(
                        TroveL10n.f("cull.bar.trash_rejects", fallback: "移出淘汰项 (%d)", counts.rejects),
                        systemImage: "trash"
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.red)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.red.opacity(0.11), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!appState.isWritable)
                .help(appState.isWritable
                    ? TroveL10n.t("cull.bar.trash_rejects_help", fallback: "选中当前视图全部淘汰项并执行安全移出")
                    : appState.readOnlyReasonMessage)
            }

            Button {
                searchDSL.showCullSessionBar = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("common.close", fallback: "关闭"))
            .help(TroveL10n.t("common.close", fallback: "关闭"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .troveFilterBarGlassCapsule(interactive: true)
    }

    private func cullFilterPill(
        title: String,
        isSelected: Bool,
        isExcluded: Bool = false,
        tint: Color,
        onExclude: (() -> Void)? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            if let onExclude, NSEvent.modifierFlags.contains(.option) {
                onExclude()
            } else {
                action()
            }
        } label: {
            Text(isExcluded ? "−\(title)" : title)
                .font(.caption2.monospacedDigit().weight((isSelected || isExcluded) ? .semibold : .medium))
                .strikethrough(isExcluded, color: Color.orange.opacity(0.75))
                .foregroundStyle(isExcluded ? Color.orange : (isSelected ? tint : .primary))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    isExcluded
                        ? Color.orange.opacity(0.16)
                        : (isSelected ? tint.opacity(0.16) : TroveGlassTokens.recessedWellFill.opacity(0.6)),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .overlay(
            Group {
                if let onExclude {
                    FilterSecondaryClickOverlay {
                        onExclude()
                    }
                    .accessibilityHidden(true)
                }
            }
        )
    }
}
