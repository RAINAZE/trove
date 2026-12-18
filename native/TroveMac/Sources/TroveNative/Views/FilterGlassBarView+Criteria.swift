import AppKit
import SwiftUI

extension CollapsibleFilterGlassBar {
    // MARK: - Filter Criteria Tri-State Popovers (Left-Click Include · Right-Click / ⌥ Exclude)

    func ratingMenu(facets: QueryFacets) -> some View {
        let hasInclude = appState.filters.minRating != nil || appState.filters.exactRating != nil
        let exCnt = appState.filters.excludedRatings.count
        let ratingActive = hasInclude || exCnt > 0
        let warningOnly = !hasInclude && exCnt > 0
        let label: String = {
            if let e = appState.filters.exactRating {
                return e == 0 ? TroveL10n.t("filterbar.rating.unrated", fallback: "未评分") : "★\(e)"
            }
            if let m = appState.filters.minRating {
                return "≥★\(m)"
            }
            if exCnt == 1, let only = appState.filters.excludedRatings.first {
                return TroveL10n.f("filterbar.excl.chip_short_fmt", fallback: "排%@", ratingDisplayLabel(for: only))
            }
            if exCnt > 1 {
                return TroveL10n.f("filterbar.rating.excl_n", fallback: "排星 %d", exCnt)
            }
            return TroveL10n.t("filterbar.rating", fallback: "评分")
        }()
        return Button {
            togglePopover(.rating)
        } label: {
            FilterChipVisual(
                title: label,
                systemImage: warningOnly ? "star.slash" : (hasInclude ? "star.fill" : "star"),
                isActive: ratingActive,
                warningTint: warningOnly,
                excludeBadgeCount: hasInclude ? exCnt : 0
            )
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .fixedSize()
        .help(TroveL10n.t("filterbar.rating.help_dual", fallback: "按星级筛选（弹窗内左键包含 · 右键 / ⌥点按排除）"))
        .popover(isPresented: popoverBinding(for: .rating), arrowEdge: .bottom) {
            ratingPopover(facets: facets)
        }
        .contextMenu {
            if let e = appState.filters.exactRating {
                Button(TroveL10n.f("filterbar.excl.invert_to_excl", fallback: "改为排除「%@」", ratingDisplayLabel(for: e))) {
                    appState.filters.toggleExcludeRating(e)
                    appState.runQueryAndLayout()
                }
                Divider()
            } else if let m = appState.filters.minRating, m > 0 {
                Button(TroveL10n.f("filterbar.excl.invert_to_excl", fallback: "改为排除「%@」", "≥★\(m)")) {
                    appState.filters.minRating = nil
                    appState.filters.toggleExcludeRatingAtLeast(m)
                    appState.runQueryAndLayout()
                }
                Divider()
            }
            let unratedEx = appState.filters.excludedRatings.contains(0)
            Button(
                unratedEx
                    ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", TroveL10n.t("filterbar.rating.unrated", fallback: "未评分"))
                    : TroveL10n.t("filterbar.rating.excl_unrated", fallback: "排除未评分（仅看已评分）")
            ) {
                appState.filters.toggleExcludeRating(0)
                appState.runQueryAndLayout()
            }
            ForEach([1, 2, 3, 4, 5], id: \.self) { star in
                let ex = appState.filters.excludedRatings.contains(star)
                Button(
                    ex
                        ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", "★\(star)")
                        : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", "★\(star)")
                ) {
                    appState.filters.toggleExcludeRating(star)
                    appState.runQueryAndLayout()
                }
            }
            if ratingActive {
                Divider()
                Button(TroveL10n.t("filterbar.rating.clear_all", fallback: "清除评分筛选与排除")) {
                    appState.filters.minRating = nil
                    appState.filters.exactRating = nil
                    appState.filters.excludedRatings.removeAll()
                    appState.runQueryAndLayout()
                }
            }
        }
    }

    private func ratingPopover(facets: QueryFacets) -> some View {
        let hasAny = appState.filters.minRating != nil
            || appState.filters.exactRating != nil
            || !appState.filters.excludedRatings.isEmpty

        return VStack(alignment: .leading, spacing: 8) {
            FilterPopoverHeader(
                title: TroveL10n.t("filterbar.rating", fallback: "评分"),
                canClear: hasAny
            ) {
                appState.filters.minRating = nil
                appState.filters.exactRating = nil
                appState.filters.excludedRatings.removeAll()
                appState.runQueryAndLayout()
            }

            // Quick exact-star strip (0 = unrated, 1..5 = exact star; left-click include, right/⌥-click exclude)
            HStack(spacing: 4) {
                ForEach([0, 1, 2, 3, 4, 5], id: \.self) { star in
                    let isInc = appState.filters.exactRating == star
                    let isEx = appState.filters.excludedRatings.contains(star)
                    let cnt = star < facets.starCounts.count ? facets.starCounts[star] : 0
                    let label = star == 0
                        ? TroveL10n.t("filterbar.rating.unrated_short", fallback: "未评")
                        : "★\(star)"
                    Button {
                        if NSEvent.modifierFlags.contains(.option) {
                            TroveHaptics.perform(.cullDecision)
                            appState.filters.toggleExcludeRating(star)
                        } else {
                            appState.filters.toggleIncludeExactRating(star)
                        }
                        appState.runQueryAndLayout()
                    } label: {
                        Text(isEx ? "−\(label)" : label)
                            .font(.caption2.weight((isInc || isEx) ? .semibold : .medium).monospacedDigit())
                            .foregroundStyle(isEx ? Color.orange : (isInc ? Color.accentColor : Color.primary))
                            .frame(minWidth: 32, minHeight: 24)
                            .padding(.horizontal, 4)
                            .background(
                                isEx
                                    ? Color.orange.opacity(0.16)
                                    : (isInc ? TroveGlassTokens.rowSelectedFill : TroveGlassTokens.recessedWellFill),
                                in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .overlay(
                        FilterSecondaryClickOverlay {
                            TroveHaptics.perform(.cullDecision)
                            appState.filters.toggleExcludeRating(star)
                            appState.runQueryAndLayout()
                        }
                    )
                    .help(
                        TroveL10n.f(
                            "filterbar.rating.pill_help_fmt",
                            fallback: "%@ (%d) · 左键仅看此星级 · 右键 / ⌥点按排除",
                            ratingDisplayLabel(for: star),
                            cnt
                        )
                    )
                }
            }

            TroveGlassDivider()

            VStack(spacing: 2) {
                let unratedCnt = facets.starCounts.first ?? 0
                FilterTriStateRow(
                    title: TroveL10n.t("filterbar.rating.unrated", fallback: "未评分"),
                    icon: "star.slash",
                    count: unratedCnt,
                    state: appState.filters.exactRating == 0
                        ? .included
                        : (appState.filters.excludedRatings.contains(0) ? .excluded : .none),
                    onInclude: {
                        appState.filters.toggleIncludeExactRating(0)
                        appState.runQueryAndLayout()
                    },
                    onExclude: {
                        TroveHaptics.perform(.cullDecision)
                        appState.filters.toggleExcludeRating(0)
                        appState.runQueryAndLayout()
                    }
                )

                ForEach([5, 4, 3, 2, 1] as [Int], id: \.self) { (n: Int) in
                    let atLeast = (n..<facets.starCounts.count).reduce(0) { $0 + facets.starCounts[$1] }
                    let isInc = appState.filters.exactRating == nil && appState.filters.minRating == n
                    let isEx = (n...5).allSatisfy { appState.filters.excludedRatings.contains($0) }
                    FilterTriStateRow(
                        title: "≥ \(String(repeating: "★", count: n))",
                        icon: nil,
                        count: atLeast,
                        state: isInc ? .included : (isEx ? .excluded : .none),
                        onInclude: {
                            appState.filters.toggleIncludeMinRating(n)
                            appState.runQueryAndLayout()
                        },
                        onExclude: {
                            TroveHaptics.perform(.cullDecision)
                            appState.filters.toggleExcludeRatingAtLeast(n)
                            appState.runQueryAndLayout()
                        }
                    )
                }
            }

            FilterPopoverHintFooter()
        }
        .padding(12)
        .frame(width: 248)
        .troveGlassPanel(edge: .floating)
    }

    @ViewBuilder
    private func ratingMenuItems(facets: QueryFacets) -> some View {
        Button(TroveL10n.t("filterbar.rating.all", fallback: "全部评分")) {
            appState.filters.minRating = nil
            appState.filters.exactRating = nil
            appState.filters.excludedRatings.removeAll()
            appState.runQueryAndLayout()
        }
        let unratedCnt = facets.starCounts.first ?? 0
        Button(TroveL10n.f("filterbar.rating.unrated_n", fallback: "未评分 (%d)", unratedCnt)) {
            if NSEvent.modifierFlags.contains(.option) {
                appState.filters.toggleExcludeRating(0)
            } else {
                appState.filters.toggleIncludeExactRating(0)
            }
            appState.runQueryAndLayout()
        }
        Divider()
        ForEach([5, 4, 3, 2, 1] as [Int], id: \.self) { (n: Int) in
            let atLeast = (n..<facets.starCounts.count).reduce(0) { $0 + facets.starCounts[$1] }
            Button("≥ \(String(repeating: "★", count: n)) (\(atLeast))") {
                if NSEvent.modifierFlags.contains(.option) {
                    appState.filters.toggleExcludeRatingAtLeast(n)
                } else {
                    appState.filters.toggleIncludeMinRating(n)
                }
                appState.runQueryAndLayout()
            }
        }
        Divider()
        Menu(TroveL10n.t("filterbar.rating.exclude_sub", fallback: "排除评分")) {
            ForEach([0, 1, 2, 3, 4, 5], id: \.self) { s in
                let ex = appState.filters.excludedRatings.contains(s)
                let lbl = ratingDisplayLabel(for: s)
                Button(
                    ex
                        ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", lbl)
                        : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", lbl)
                ) {
                    appState.filters.toggleExcludeRating(s)
                    appState.runQueryAndLayout()
                }
            }
        }
    }

    private func shapeIcon(for sh: ShapeFilter) -> String {
        switch sh {
        case .landscape: return "rectangle"
        case .portrait: return "rectangle.portrait"
        case .square: return "square"
        case .panoLandscape: return "pano"
        case .panoPortrait: return "rectangle.portrait.tophalf.inset.filled"
        }
    }

    func shapeMenu(facets: QueryFacets) -> some View {
        let hasInc = appState.filters.shape != nil
        let exCnt = appState.filters.excludedShapes.count
        let shapeActive = hasInc || exCnt > 0
        let warningOnly = !hasInc && exCnt > 0
        let title: String = {
            if let sh = appState.filters.shape { return sh.label }
            if exCnt == 1, let first = appState.filters.excludedShapes.first {
                return TroveL10n.f("filterbar.excl.chip_short_fmt", fallback: "排%@", first.label)
            }
            if exCnt > 1 {
                return TroveL10n.f("filterbar.shape.excl_n", fallback: "排比例 %d", exCnt)
            }
            return TroveL10n.t("filterbar.shape", fallback: "比例")
        }()
        return Button {
            togglePopover(.shape)
        } label: {
            FilterChipVisual(
                title: title,
                systemImage: "aspectratio",
                isActive: shapeActive,
                warningTint: warningOnly,
                excludeBadgeCount: hasInc ? exCnt : 0
            )
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .fixedSize()
        .help(TroveL10n.t("filterbar.shape.help_dual", fallback: "按画面比例筛选（弹窗内左键包含 · 右键 / ⌥点按排除）"))
        .popover(isPresented: popoverBinding(for: .shape), arrowEdge: .bottom) {
            shapePopover(facets: facets)
        }
        .contextMenu {
            if let cur = appState.filters.shape {
                Button(TroveL10n.f("filterbar.excl.invert_to_excl", fallback: "改为排除「%@」", cur.label)) {
                    appState.filters.toggleExcludeShape(cur)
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
            if shapeActive {
                Divider()
                Button(TroveL10n.t("filterbar.shape.clear_all", fallback: "清除比例筛选与排除")) {
                    appState.filters.shape = nil
                    appState.filters.excludedShapes.removeAll()
                    appState.runQueryAndLayout()
                }
            }
        }
    }

    private func shapePopover(facets: QueryFacets) -> some View {
        let hasAny = appState.filters.shape != nil || !appState.filters.excludedShapes.isEmpty
        return VStack(alignment: .leading, spacing: 8) {
            FilterPopoverHeader(
                title: TroveL10n.t("filterbar.shape", fallback: "比例"),
                canClear: hasAny
            ) {
                appState.filters.shape = nil
                appState.filters.excludedShapes.removeAll()
                appState.runQueryAndLayout()
            }

            VStack(spacing: 2) {
                ForEach(ShapeFilter.allCases) { sh in
                    let cnt = facets.shapeCounts.first(where: { $0.key == sh.rawValue })?.count ?? 0
                    let state: FilterRowSelectionState = appState.filters.shape == sh
                        ? .included
                        : (appState.filters.excludedShapes.contains(sh) ? .excluded : .none)
                    FilterTriStateRow(
                        title: sh.label,
                        icon: shapeIcon(for: sh),
                        count: cnt,
                        state: state,
                        onInclude: {
                            appState.filters.toggleIncludeShape(sh)
                            appState.runQueryAndLayout()
                        },
                        onExclude: {
                            TroveHaptics.perform(.cullDecision)
                            appState.filters.toggleExcludeShape(sh)
                            appState.runQueryAndLayout()
                        }
                    )
                }
            }

            FilterPopoverHintFooter()
        }
        .padding(12)
        .frame(width: 226)
        .troveGlassPanel(edge: .floating)
    }

    @ViewBuilder
    private func shapeMenuItems(facets: QueryFacets) -> some View {
        Button(TroveL10n.t("filterbar.shape.all", fallback: "全部比例")) {
            appState.filters.shape = nil
            appState.filters.excludedShapes.removeAll()
            appState.runQueryAndLayout()
        }
        Divider()
        ForEach(ShapeFilter.allCases) { sh in
            let cnt = facets.shapeCounts.first(where: { $0.key == sh.rawValue })?.count ?? 0
            Button("\(sh.label) (\(cnt))") {
                if NSEvent.modifierFlags.contains(.option) {
                    appState.filters.toggleExcludeShape(sh)
                } else {
                    appState.filters.toggleIncludeShape(sh)
                }
                appState.runQueryAndLayout()
            }
        }
    }

    private var activeDomains: [DomainStat] {
        let d = appState.currentFacets.domainCounts.filter { $0.count > 0 }
        return d.isEmpty ? appState.domainCounts.filter { $0.count > 0 } : d
    }

    var pinnedScopeDomain: AssetDomain? {
        if case .domain(let d) = appState.scope { return d }
        return nil
    }

    var pinnedScopeFormatKey: String? {
        if case .format(let fk) = appState.scope { return fk }
        return nil
    }

    func formatBucketLabel(for key: String) -> String {
        activeFormats.first(where: { $0.key == key })?.label
            ?? appState.formatCounts.first(where: { $0.key == key })?.label
            ?? key.uppercased()
    }

    private var formatDimensionExclusionCount: Int {
        appState.filters.excludedDomains.count
            + appState.filters.excludedRepresentations.count
            + appState.filters.excludedFormatKeys.count
            + appState.filters.excludedExts.count
    }

    func formatMenu() -> some View {
        let pinnedDom = pinnedScopeDomain
        let pinnedFmt = pinnedScopeFormatKey
        let filterDom = (pinnedDom == nil) ? appState.filters.domain.flatMap { $0 == .unknown ? nil : $0 } : nil
        let filterFmt = (pinnedFmt == nil) ? appState.filters.formatKey : nil
        let filterRep = appState.filters.representation
        let hasInclude = (filterDom != nil || filterFmt != nil || filterRep != nil)
        let exCnt = formatDimensionExclusionCount
        let fmtActive = hasInclude || exCnt > 0
        let warningOnly = !hasInclude && exCnt > 0

        let fLabel: String = {
            if let dom = filterDom, let rep = filterRep {
                return "\(dom.displayName) · \(rep.displayName)"
            }
            if let dom = filterDom {
                return dom.displayName
            }
            if let fk = filterFmt {
                return formatBucketLabel(for: fk)
            }
            if let rep = filterRep {
                return rep.displayName
            }
            if warningOnly {
                if exCnt == 1 {
                    if let d = appState.filters.excludedDomains.first {
                        return TroveL10n.f("filterbar.excl.chip_short_fmt", fallback: "排%@", d.displayName)
                    }
                    if let r = appState.filters.excludedRepresentations.first {
                        return TroveL10n.f("filterbar.excl.chip_short_fmt", fallback: "排%@", r.displayName)
                    }
                    if let fk = appState.filters.excludedFormatKeys.first {
                        return TroveL10n.f("filterbar.excl.chip_short_fmt", fallback: "排%@", formatBucketLabel(for: fk))
                    }
                    if let ext = appState.filters.excludedExts.first {
                        return "−.\(ext.uppercased())"
                    }
                }
                return TroveL10n.f("filterbar.fmt.excl_n", fallback: "排格式 %d", exCnt)
            }
            if let pinnedDom {
                return pinnedDom.displayName
            }
            if let pinnedFmt {
                return formatBucketLabel(for: pinnedFmt)
            }
            return TroveL10n.t("filter.domain_or_format", fallback: "域 / 格式")
        }()

        let chipIcon: String = {
            if let dom = filterDom ?? pinnedDom {
                return dom.sfSymbol
            }
            if let rep = filterRep {
                return rep.sfSymbol
            }
            return "square.stack.3d.up"
        }()

        let chipHelp: String = {
            if let pinnedDom {
                return TroveL10n.f(
                    "filterbar.fmt.pinned_dom_help",
                    fallback: "侧边栏已固定资产域「%@」，可继续按载体形态或格式桶细分",
                    pinnedDom.displayName
                )
            }
            if let pinnedFmt {
                return TroveL10n.f(
                    "filterbar.fmt.pinned_fmt_help",
                    fallback: "侧边栏已固定格式「%@」，可继续按资产域或载体形态细分",
                    formatBucketLabel(for: pinnedFmt)
                )
            }
            return TroveL10n.t("filterbar.fmt.help_dual", fallback: "按资产域、载体形态或格式桶筛选（弹窗内左键包含 · 右键 / ⌥点按排除）")
        }()

        return Button {
            togglePopover(.format)
        } label: {
            FilterChipVisual(
                title: fLabel,
                systemImage: chipIcon,
                isActive: fmtActive,
                warningTint: warningOnly,
                excludeBadgeCount: hasInclude ? exCnt : 0
            )
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .fixedSize()
        .help(chipHelp)
        .popover(isPresented: popoverBinding(for: .format), arrowEdge: .bottom) {
            formatPopover()
        }
        .contextMenu {
            if let dom = filterDom {
                Button(TroveL10n.f("filterbar.excl.invert_to_excl", fallback: "改为排除「%@」", dom.displayName)) {
                    appState.filters.toggleExcludeDomain(dom)
                    appState.runQueryAndLayout()
                }
            }
            if let fk = filterFmt {
                Button(TroveL10n.f("filterbar.excl.invert_to_excl", fallback: "改为排除「%@」", formatBucketLabel(for: fk))) {
                    appState.filters.toggleExcludeFormatKey(fk)
                    appState.runQueryAndLayout()
                }
            }
            if let rep = filterRep {
                Button(TroveL10n.f("filterbar.excl.invert_to_excl", fallback: "改为排除「%@」", rep.displayName)) {
                    appState.filters.toggleExcludeRepresentation(rep)
                    appState.runQueryAndLayout()
                }
            }
            if !activeDomains.isEmpty {
                Divider()
                ForEach(activeDomains.prefix(8)) { stat in
                    let ex = appState.filters.excludedDomains.contains(stat.domain)
                    Button(
                        ex
                            ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", stat.label)
                            : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", stat.label)
                    ) {
                        appState.filters.toggleExcludeDomain(stat.domain)
                        appState.runQueryAndLayout()
                    }
                    .disabled(pinnedDom == stat.domain)
                }
            }
            if fmtActive {
                Divider()
                Button(TroveL10n.t("filterbar.fmt.clear_all", fallback: "清除域与格式筛选与排除")) {
                    appState.filters.formatKey = nil
                    appState.filters.domain = nil
                    appState.filters.representation = nil
                    appState.filters.excludedDomains.removeAll()
                    appState.filters.excludedRepresentations.removeAll()
                    appState.filters.excludedFormatKeys.removeAll()
                    appState.filters.excludedExts.removeAll()
                    appState.runQueryAndLayout()
                }
            }
        }
    }

    private func formatPopover() -> some View {
        let pinnedDom = pinnedScopeDomain
        let pinnedFmt = pinnedScopeFormatKey
        let hasAny = appState.filters.formatKey != nil
            || appState.filters.domain != nil
            || appState.filters.representation != nil
            || formatDimensionExclusionCount > 0
        let extCandidates: [SidebarExt] = {
            var seen = Set<String>()
            var list: [SidebarExt] = []
            for ex in appState.filters.excludedExts {
                let low = ex.lowercased()
                if seen.insert(low).inserted {
                    let c = appState.exts.first(where: { $0.ext.lowercased() == low })?.count ?? 0
                    list.append(SidebarExt(ext: low, count: c))
                }
            }
            for e in appState.exts.prefix(12) {
                let low = e.ext.lowercased()
                if seen.insert(low).inserted {
                    list.append(e)
                }
            }
            return list
        }()

        return VStack(alignment: .leading, spacing: 8) {
            FilterPopoverHeader(
                title: TroveL10n.t("filter.domain_or_format", fallback: "域 / 格式"),
                canClear: hasAny
            ) {
                appState.filters.formatKey = nil
                appState.filters.domain = nil
                appState.filters.representation = nil
                appState.filters.excludedDomains.removeAll()
                appState.filters.excludedRepresentations.removeAll()
                appState.filters.excludedFormatKeys.removeAll()
                appState.filters.excludedExts.removeAll()
                appState.runQueryAndLayout()
            }

            if let pinnedDom {
                Label(
                    TroveL10n.f("filterbar.fmt.pinned_fmt", fallback: "侧边栏已固定：%@", pinnedDom.displayName),
                    systemImage: "pin.fill"
                )
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            } else if let pinnedFmt {
                Label(
                    TroveL10n.f("filterbar.fmt.pinned_fmt", fallback: "侧边栏已固定：%@", formatBucketLabel(for: pinnedFmt)),
                    systemImage: "pin.fill"
                )
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !activeDomains.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(TroveL10n.t("sidebar.section.domains", fallback: "资产域"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                            ForEach(activeDomains) { stat in
                                let isPinned = (pinnedDom == stat.domain)
                                let isSelected = isPinned || (pinnedDom == nil && appState.filters.domain == stat.domain)
                                let isExcluded = appState.filters.excludedDomains.contains(stat.domain)
                                FilterTriStateRow(
                                    title: stat.label,
                                    icon: stat.sfSymbol,
                                    count: stat.count,
                                    state: isSelected ? .included : (isExcluded ? .excluded : .none),
                                    includeDisabled: pinnedDom != nil,
                                    excludeDisabled: isPinned,
                                    onInclude: {
                                        appState.filters.toggleIncludeDomain(stat.domain)
                                        appState.runQueryAndLayout()
                                    },
                                    onExclude: {
                                        TroveHaptics.perform(.cullDecision)
                                        appState.filters.toggleExcludeDomain(stat.domain)
                                        appState.runQueryAndLayout()
                                    }
                                )
                            }
                        }
                    }

                    TroveGlassDivider()

                    VStack(alignment: .leading, spacing: 2) {
                        Text(TroveL10n.t("groupby.representation", fallback: "载体形态"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                        ForEach(AssetRepresentation.allCases) { rep in
                            let isSelected = (appState.filters.representation == rep)
                            let isExcluded = appState.filters.excludedRepresentations.contains(rep)
                            FilterTriStateRow(
                                title: rep.displayName,
                                icon: rep.sfSymbol,
                                count: nil,
                                state: isSelected ? .included : (isExcluded ? .excluded : .none),
                                onInclude: {
                                    appState.filters.toggleIncludeRepresentation(rep)
                                    appState.runQueryAndLayout()
                                },
                                onExclude: {
                                    TroveHaptics.perform(.cullDecision)
                                    appState.filters.toggleExcludeRepresentation(rep)
                                    appState.runQueryAndLayout()
                                }
                            )
                        }
                    }

                    if !activeFormats.isEmpty {
                        TroveGlassDivider()
                        VStack(alignment: .leading, spacing: 2) {
                            Text(TroveL10n.t("filter.formats", fallback: "格式桶"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                            ForEach(activeFormats) { fmt in
                                let isPinned = (pinnedFmt == fmt.key)
                                let isSelected = isPinned || (pinnedFmt == nil && appState.filters.formatKey == fmt.key)
                                let isExcluded = appState.filters.excludedFormatKeys.contains(fmt.key)
                                FilterTriStateRow(
                                    title: fmt.label,
                                    icon: TroveFormat.sfSymbol(forFormatKey: fmt.key),
                                    count: fmt.count,
                                    state: isSelected ? .included : (isExcluded ? .excluded : .none),
                                    includeDisabled: pinnedFmt != nil,
                                    excludeDisabled: isPinned,
                                    onInclude: {
                                        appState.filters.toggleIncludeFormatKey(fmt.key)
                                        appState.runQueryAndLayout()
                                    },
                                    onExclude: {
                                        TroveHaptics.perform(.cullDecision)
                                        appState.filters.toggleExcludeFormatKey(fmt.key)
                                        appState.runQueryAndLayout()
                                    }
                                )
                            }
                        }
                    }

                    if !extCandidates.isEmpty {
                        TroveGlassDivider()
                        VStack(alignment: .leading, spacing: 6) {
                            Text(TroveL10n.t("filterbar.fmt.quick_excl_ext", fallback: "按扩展名快速排除"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                            FlowLayout(spacing: 5, lineSpacing: 5) {
                                ForEach(extCandidates, id: \.ext) { item in
                                    let ex = appState.filters.excludedExts.contains(where: { $0.caseInsensitiveCompare(item.ext) == .orderedSame })
                                    Button {
                                        TroveHaptics.perform(.cullDecision)
                                        appState.filters.toggleExcludeExt(item.ext)
                                        appState.runQueryAndLayout()
                                    } label: {
                                        HStack(spacing: 3) {
                                            if ex {
                                                Image(systemName: "minus.circle.fill")
                                                    .font(.system(size: 9.5, weight: .semibold))
                                            }
                                            Text(".\(item.ext.uppercased())")
                                                .font(.caption2.weight(ex ? .semibold : .medium).monospaced())
                                        }
                                        .foregroundStyle(ex ? Color.orange : Color.primary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(
                                            ex ? Color.orange.opacity(0.16) : TroveGlassTokens.recessedWellFill,
                                            in: Capsule()
                                        )
                                        .contentShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .help(
                                        ex
                                            ? TroveL10n.f("filterbar.excl.chip_remove_help", fallback: "取消排除「%@」", ".\(item.ext.uppercased())")
                                            : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", ".\(item.ext.uppercased())")
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 372)

            FilterPopoverHintFooter()
        }
        .padding(12)
        .frame(width: 262)
        .troveGlassPanel(edge: .floating)
    }

    @ViewBuilder
    private func formatMenuItems() -> some View {
        let pinnedDom = pinnedScopeDomain
        let pinnedFmt = pinnedScopeFormatKey
        let hasFilterSelection = (appState.filters.formatKey != nil
            || appState.filters.domain != nil
            || appState.filters.representation != nil
            || formatDimensionExclusionCount > 0)

        Button {
            appState.filters.formatKey = nil
            appState.filters.domain = nil
            appState.filters.representation = nil
            appState.filters.excludedDomains.removeAll()
            appState.filters.excludedRepresentations.removeAll()
            appState.filters.excludedFormatKeys.removeAll()
            appState.filters.excludedExts.removeAll()
            appState.runQueryAndLayout()
        } label: {
            let allTitle = TroveL10n.t("filter.all_domains_formats", fallback: "全部域与格式")
            if !hasFilterSelection {
                Label(allTitle, systemImage: "checkmark")
            } else {
                Text(allTitle)
            }
        }

        if !activeDomains.isEmpty {
            Divider()
            Section(TroveL10n.t("sidebar.section.domains", fallback: "资产域")) {
                ForEach(activeDomains) { stat in
                    let isPinned = (pinnedDom == stat.domain)
                    let isSelected = isPinned || (pinnedDom == nil && appState.filters.domain == stat.domain)
                    let isExcluded = appState.filters.excludedDomains.contains(stat.domain)
                    Button {
                        if NSEvent.modifierFlags.contains(.option) && !isPinned {
                            appState.filters.toggleExcludeDomain(stat.domain)
                        } else if pinnedDom == nil {
                            appState.filters.toggleIncludeDomain(stat.domain)
                        }
                        appState.runQueryAndLayout()
                    } label: {
                        let title = "\(stat.label) (\(stat.count))"
                        if isSelected {
                            Label(title, systemImage: "checkmark")
                        } else if isExcluded {
                            Label(TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", stat.label), systemImage: "minus.circle.fill")
                        } else {
                            Label(title, systemImage: stat.sfSymbol)
                        }
                    }
                    .disabled(pinnedDom != nil && isPinned)
                }
            }
        }
        Divider()
        Section(TroveL10n.t("groupby.representation", fallback: "载体形态")) {
            ForEach(AssetRepresentation.allCases) { rep in
                let isSelected = (appState.filters.representation == rep)
                let isExcluded = appState.filters.excludedRepresentations.contains(rep)
                Button {
                    if NSEvent.modifierFlags.contains(.option) {
                        appState.filters.toggleExcludeRepresentation(rep)
                    } else {
                        appState.filters.toggleIncludeRepresentation(rep)
                    }
                    appState.runQueryAndLayout()
                } label: {
                    if isSelected {
                        Label(rep.displayName, systemImage: "checkmark")
                    } else if isExcluded {
                        Label(TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", rep.displayName), systemImage: "minus.circle.fill")
                    } else {
                        Label(rep.displayName, systemImage: rep.sfSymbol)
                    }
                }
            }
        }
        if !activeFormats.isEmpty {
            Divider()
            Section(TroveL10n.t("filter.formats", fallback: "格式桶")) {
                ForEach(activeFormats) { fmt in
                    let isPinned = (pinnedFmt == fmt.key)
                    let isSelected = isPinned || (pinnedFmt == nil && appState.filters.formatKey == fmt.key)
                    let isExcluded = appState.filters.excludedFormatKeys.contains(fmt.key)
                    Button {
                        if NSEvent.modifierFlags.contains(.option) && !isPinned {
                            appState.filters.toggleExcludeFormatKey(fmt.key)
                        } else if pinnedFmt == nil {
                            appState.filters.toggleIncludeFormatKey(fmt.key)
                        }
                        appState.runQueryAndLayout()
                    } label: {
                        let title = "\(fmt.label) (\(fmt.count))"
                        if isSelected {
                            Label(title, systemImage: "checkmark")
                        } else if isExcluded {
                            Label(TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", fmt.label), systemImage: "minus.circle.fill")
                        } else {
                            Text(title)
                        }
                    }
                    .disabled(pinnedFmt != nil && isPinned)
                }
            }
        }
    }

    func resolutionMenu(facets: QueryFacets) -> some View {
        let hasInc = appState.filters.resolution != nil
        let exCnt = appState.filters.excludedResolutions.count
        let resActive = hasInc || exCnt > 0
        let warningOnly = !hasInc && exCnt > 0
        let title: String = {
            if let r = appState.filters.resolution { return r.label }
            if exCnt == 1, let first = appState.filters.excludedResolutions.first {
                return TroveL10n.f("filterbar.excl.chip_short_fmt", fallback: "排%@", first.label)
            }
            if exCnt > 1 {
                return TroveL10n.f("filterbar.res.excl_n", fallback: "排尺寸 %d", exCnt)
            }
            return TroveL10n.t("inspector.motion.resolution", fallback: "分辨率")
        }()
        return Button {
            togglePopover(.resolution)
        } label: {
            FilterChipVisual(
                title: title,
                systemImage: "viewfinder",
                isActive: resActive,
                warningTint: warningOnly,
                excludeBadgeCount: hasInc ? exCnt : 0
            )
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .fixedSize()
        .help(TroveL10n.t("filterbar.res.help_dual", fallback: "按分辨率筛选（弹窗内左键包含 · 右键 / ⌥点按排除）"))
        .popover(isPresented: popoverBinding(for: .resolution), arrowEdge: .bottom) {
            resolutionPopover(facets: facets)
        }
        .contextMenu {
            if let cur = appState.filters.resolution {
                Button(TroveL10n.f("filterbar.excl.invert_to_excl", fallback: "改为排除「%@」", cur.label)) {
                    appState.filters.toggleExcludeResolution(cur)
                    appState.runQueryAndLayout()
                }
                Divider()
            }
            ForEach(ResolutionFilter.allCases) { res in
                let ex = appState.filters.excludedResolutions.contains(res)
                Button(
                    ex
                        ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", res.label)
                        : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", res.label)
                ) {
                    appState.filters.toggleExcludeResolution(res)
                    appState.runQueryAndLayout()
                }
            }
            if resActive {
                Divider()
                Button(TroveL10n.t("filterbar.res.clear_all", fallback: "清除分辨率筛选与排除")) {
                    appState.filters.resolution = nil
                    appState.filters.excludedResolutions.removeAll()
                    appState.runQueryAndLayout()
                }
            }
        }
    }

    private func resolutionPopover(facets: QueryFacets) -> some View {
        let hasAny = appState.filters.resolution != nil || !appState.filters.excludedResolutions.isEmpty
        let rows: [(res: ResolutionFilter, label: String, count: Int)] = [
            (.uhd, "4K+", facets.uhdCount),
            (.hd, "HD+", facets.hdCount),
            (.small, TroveL10n.t("model.res.small", fallback: "小图 (<1280)"), facets.smallCount),
        ]
        return VStack(alignment: .leading, spacing: 8) {
            FilterPopoverHeader(
                title: TroveL10n.t("inspector.motion.resolution", fallback: "分辨率"),
                canClear: hasAny
            ) {
                appState.filters.resolution = nil
                appState.filters.excludedResolutions.removeAll()
                appState.runQueryAndLayout()
            }

            VStack(spacing: 2) {
                ForEach(rows, id: \.res) { row in
                    let state: FilterRowSelectionState = appState.filters.resolution == row.res
                        ? .included
                        : (appState.filters.excludedResolutions.contains(row.res) ? .excluded : .none)
                    FilterTriStateRow(
                        title: row.label,
                        icon: "viewfinder",
                        count: row.count,
                        state: state,
                        onInclude: {
                            appState.filters.toggleIncludeResolution(row.res)
                            appState.runQueryAndLayout()
                        },
                        onExclude: {
                            TroveHaptics.perform(.cullDecision)
                            appState.filters.toggleExcludeResolution(row.res)
                            appState.runQueryAndLayout()
                        }
                    )
                }
            }

            FilterPopoverHintFooter()
        }
        .padding(12)
        .frame(width: 236)
        .troveGlassPanel(edge: .floating)
    }

    @ViewBuilder
    private func resolutionMenuItems(facets: QueryFacets) -> some View {
        Button(TroveL10n.t("filterbar.res.all", fallback: "全部分辨率")) {
            appState.filters.resolution = nil
            appState.filters.excludedResolutions.removeAll()
            appState.runQueryAndLayout()
        }
        Divider()
        Button("4K+ (\(facets.uhdCount))") {
            if NSEvent.modifierFlags.contains(.option) {
                appState.filters.toggleExcludeResolution(.uhd)
            } else {
                appState.filters.toggleIncludeResolution(.uhd)
            }
            appState.runQueryAndLayout()
        }
        Button("HD+ (\(facets.hdCount))") {
            if NSEvent.modifierFlags.contains(.option) {
                appState.filters.toggleExcludeResolution(.hd)
            } else {
                appState.filters.toggleIncludeResolution(.hd)
            }
            appState.runQueryAndLayout()
        }
        Button(TroveL10n.f("filterbar.res.small_n", fallback: "小图 <1280 (%d)", facets.smallCount)) {
            if NSEvent.modifierFlags.contains(.option) {
                appState.filters.toggleExcludeResolution(.small)
            } else {
                appState.filters.toggleIncludeResolution(.small)
            }
            appState.runQueryAndLayout()
        }
    }

    func dateMenu() -> some View {
        let hasInc = appState.filters.dateRange != nil
        let exCnt = appState.filters.excludedDateRanges.count
        let dateActive = hasInc || exCnt > 0
        let warningOnly = !hasInc && exCnt > 0
        let title: String = {
            if let dr = appState.filters.dateRange { return dr.label }
            if exCnt == 1, let first = appState.filters.excludedDateRanges.first {
                return TroveL10n.f("filterbar.excl.chip_short_fmt", fallback: "排%@", first.label)
            }
            if exCnt > 1 {
                return TroveL10n.f("filterbar.date.excl_n", fallback: "排时间 %d", exCnt)
            }
            return TroveL10n.t("filterbar.date", fallback: "时间")
        }()
        return Button {
            togglePopover(.date)
        } label: {
            FilterChipVisual(
                title: title,
                systemImage: "calendar",
                isActive: dateActive,
                warningTint: warningOnly,
                excludeBadgeCount: hasInc ? exCnt : 0
            )
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .fixedSize()
        .help(TroveL10n.t("filterbar.date.help_dual", fallback: "按导入时间筛选（弹窗内左键包含 · 右键 / ⌥点按排除）"))
        .popover(isPresented: popoverBinding(for: .date), arrowEdge: .bottom) {
            datePopover()
        }
        .contextMenu {
            if let cur = appState.filters.dateRange {
                Button(TroveL10n.f("filterbar.excl.invert_to_excl", fallback: "改为排除「%@」", cur.label)) {
                    appState.filters.toggleExcludeDateRange(cur)
                    appState.runQueryAndLayout()
                }
                Divider()
            }
            ForEach(DateRangeFilter.allCases) { dr in
                let ex = appState.filters.excludedDateRanges.contains(dr)
                Button(
                    ex
                        ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", dr.label)
                        : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", dr.label)
                ) {
                    appState.filters.toggleExcludeDateRange(dr)
                    appState.runQueryAndLayout()
                }
            }
            if dateActive {
                Divider()
                Button(TroveL10n.t("filterbar.date.clear_all", fallback: "清除时间筛选与排除")) {
                    appState.filters.dateRange = nil
                    appState.filters.excludedDateRanges.removeAll()
                    appState.runQueryAndLayout()
                }
            }
        }
    }

    private func datePopover() -> some View {
        let hasAny = appState.filters.dateRange != nil || !appState.filters.excludedDateRanges.isEmpty
        return VStack(alignment: .leading, spacing: 8) {
            FilterPopoverHeader(
                title: TroveL10n.t("filterbar.date", fallback: "时间"),
                canClear: hasAny
            ) {
                appState.filters.dateRange = nil
                appState.filters.excludedDateRanges.removeAll()
                appState.runQueryAndLayout()
            }

            VStack(spacing: 2) {
                ForEach(DateRangeFilter.allCases) { dr in
                    let state: FilterRowSelectionState = appState.filters.dateRange == dr
                        ? .included
                        : (appState.filters.excludedDateRanges.contains(dr) ? .excluded : .none)
                    FilterTriStateRow(
                        title: dr.label,
                        icon: "calendar",
                        count: nil,
                        state: state,
                        onInclude: {
                            appState.filters.toggleIncludeDateRange(dr)
                            appState.runQueryAndLayout()
                        },
                        onExclude: {
                            TroveHaptics.perform(.cullDecision)
                            appState.filters.toggleExcludeDateRange(dr)
                            appState.runQueryAndLayout()
                        }
                    )
                }
            }

            FilterPopoverHintFooter()
        }
        .padding(12)
        .frame(width: 218)
        .troveGlassPanel(edge: .floating)
    }

    @ViewBuilder
    private func dateMenuItems() -> some View {
        Button(TroveL10n.t("filterbar.date.all", fallback: "全部时间")) {
            appState.filters.dateRange = nil
            appState.filters.excludedDateRanges.removeAll()
            appState.runQueryAndLayout()
        }
        Divider()
        ForEach(DateRangeFilter.allCases) { dr in
            Button(dr.label) {
                if NSEvent.modifierFlags.contains(.option) {
                    appState.filters.toggleExcludeDateRange(dr)
                } else {
                    appState.filters.toggleIncludeDateRange(dr)
                }
                appState.runQueryAndLayout()
            }
        }
    }

    func cloudStatusMenu() -> some View {
        let active = appState.cloudFilterMode != .all
        return Menu {
            ForEach(CloudFilterMode.allCases) { mode in
                Button {
                    appState.setCloudFilterMode(mode)
                } label: {
                    if appState.cloudFilterMode == mode {
                        Label(mode.label, systemImage: "checkmark")
                    } else {
                        Label(mode.label, systemImage: mode.sfSymbol)
                    }
                }
            }
        } label: {
            FilterChipVisual(
                title: active ? appState.cloudFilterMode.label : TroveL10n.t("filterbar.cloud", fallback: "云端"),
                systemImage: appState.cloudFilterMode.sfSymbol,
                isActive: active
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(TroveL10n.t("filterbar.cloud.help", fallback: "按 iCloud 本地/云端驻留状态筛选"))
        .contextMenu {
            if active {
                Button(TroveL10n.t("filterbar.cloud.clear", fallback: "显示全部本地与云端素材")) {
                    appState.setCloudFilterMode(.all)
                }
            } else {
                Button(CloudFilterMode.localOnly.label) {
                    appState.setCloudFilterMode(.localOnly)
                }
            }
        }
    }

    func triageMenu() -> some View {
        let tf = appState.filters.triageFilter
        let hasInc = tf != nil
        let exCnt = appState.filters.excludedTriageFlags.count
        let active = hasInc || exCnt > 0
        let warningOnly = !hasInc && exCnt > 0
        let triageTitle: String = {
            if let tf { return triageDisplayLabel(for: tf) }
            if exCnt == 1, let first = appState.filters.excludedTriageFlags.first {
                return TroveL10n.f("filterbar.excl.chip_short_fmt", fallback: "排%@", triageDisplayLabel(for: first))
            }
            if exCnt > 1 {
                return TroveL10n.f("filterbar.triage.excl_n", fallback: "排审片 %d", exCnt)
            }
            return TroveL10n.t("filterbar.triage", fallback: "审片")
        }()
        return Button {
            togglePopover(.triage)
        } label: {
            FilterChipVisual(
                title: triageTitle,
                systemImage: tf == .pick ? "checkmark.circle.fill" : "checklist",
                isActive: active,
                warningTint: warningOnly,
                excludeBadgeCount: hasInc ? exCnt : 0
            )
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .fixedSize()
        .help(TroveL10n.t("filterbar.triage.help_dual", fallback: "按审片状态筛选（弹窗内左键包含 · 右键 / ⌥点按排除，如隐藏已淘汰）"))
        .popover(isPresented: popoverBinding(for: .triage), arrowEdge: .bottom) {
            triagePopover()
        }
        .contextMenu {
            if let tf {
                Button(TroveL10n.f("filterbar.excl.invert_to_excl", fallback: "改为排除「%@」", triageDisplayLabel(for: tf))) {
                    appState.filters.toggleExcludeTriage(tf)
                    appState.runQueryAndLayout()
                }
                Divider()
            }
            let rejectEx = appState.filters.excludedTriageFlags.contains(.reject)
            Button(
                rejectEx
                    ? TroveL10n.t("filterbar.triage.unexcl_reject", fallback: "✓ 已隐藏淘汰项")
                    : TroveL10n.t("filterbar.triage.excl_reject", fallback: "排除已淘汰素材")
            ) {
                appState.filters.toggleExcludeTriage(.reject)
                appState.runQueryAndLayout()
            }
            let pickEx = appState.filters.excludedTriageFlags.contains(.pick)
            Button(
                pickEx
                    ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", triageDisplayLabel(for: .pick))
                    : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", triageDisplayLabel(for: .pick))
            ) {
                appState.filters.toggleExcludeTriage(.pick)
                appState.runQueryAndLayout()
            }
            let unflaggedEx = appState.filters.excludedTriageFlags.contains(.none)
            Button(
                unflaggedEx
                    ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", triageDisplayLabel(for: .none))
                    : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", triageDisplayLabel(for: .none))
            ) {
                appState.filters.toggleExcludeTriage(.none)
                appState.runQueryAndLayout()
            }
            if active {
                Divider()
                Button(TroveL10n.t("filterbar.triage.clear_all", fallback: "清除审片筛选与排除")) {
                    appState.filters.triageFilter = nil
                    appState.filters.excludedTriageFlags.removeAll()
                    appState.runQueryAndLayout()
                }
            }
        }
    }

    private func triagePopover() -> some View {
        let hasAny = appState.filters.triageFilter != nil || !appState.filters.excludedTriageFlags.isEmpty
        let rows: [(flag: TriageFlag, label: String, icon: String, count: Int?)] = [
            (.pick, TroveL10n.t("inspector.triage.pick", fallback: "精选"), "checkmark.circle", appState.extendedMeta.triagePickIds.count),
            (.reject, TroveL10n.t("inspector.triage.reject", fallback: "淘汰"), "xmark.circle", appState.extendedMeta.triageRejectIds.count),
            (.none, TroveL10n.t("filterbar.triage.unflagged", fallback: "未标记"), "circle.dashed", nil),
        ]
        return VStack(alignment: .leading, spacing: 8) {
            FilterPopoverHeader(
                title: TroveL10n.t("filterbar.triage", fallback: "审片"),
                canClear: hasAny
            ) {
                appState.filters.triageFilter = nil
                appState.filters.excludedTriageFlags.removeAll()
                appState.runQueryAndLayout()
            }

            VStack(spacing: 2) {
                ForEach(rows, id: \.flag) { row in
                    let state: FilterRowSelectionState = appState.filters.triageFilter == row.flag
                        ? .included
                        : (appState.filters.excludedTriageFlags.contains(row.flag) ? .excluded : .none)
                    FilterTriStateRow(
                        title: row.label,
                        icon: row.icon,
                        count: row.count,
                        state: state,
                        onInclude: {
                            appState.filters.toggleIncludeTriage(row.flag)
                            appState.runQueryAndLayout()
                        },
                        onExclude: {
                            TroveHaptics.perform(.cullDecision)
                            appState.filters.toggleExcludeTriage(row.flag)
                            appState.runQueryAndLayout()
                        }
                    )
                }
            }

            FilterPopoverHintFooter()
        }
        .padding(12)
        .frame(width: 224)
        .troveGlassPanel(edge: .floating)
    }

    @ViewBuilder
    private func triageMenuItems() -> some View {
        Button(TroveL10n.t("filterbar.triage.all", fallback: "全部审片状态")) {
            appState.filters.triageFilter = nil
            appState.filters.excludedTriageFlags.removeAll()
            appState.runQueryAndLayout()
        }
        Divider()
        Button(TroveL10n.f("filterbar.triage.pick_n", fallback: "仅精选 (%d)", appState.extendedMeta.triagePickIds.count)) {
            if NSEvent.modifierFlags.contains(.option) {
                appState.filters.toggleExcludeTriage(.pick)
            } else {
                appState.filters.toggleIncludeTriage(.pick)
            }
            appState.runQueryAndLayout()
        }
        Button(TroveL10n.f("filterbar.triage.reject_n", fallback: "仅淘汰 (%d)", appState.extendedMeta.triageRejectIds.count)) {
            if NSEvent.modifierFlags.contains(.option) {
                appState.filters.toggleExcludeTriage(.reject)
            } else {
                appState.filters.toggleIncludeTriage(.reject)
            }
            appState.runQueryAndLayout()
        }
        Button(TroveL10n.t("filterbar.triage.unflagged_only", fallback: "仅未标记")) {
            if NSEvent.modifierFlags.contains(.option) {
                appState.filters.toggleExcludeTriage(.none)
            } else {
                appState.filters.toggleIncludeTriage(.none)
            }
            appState.runQueryAndLayout()
        }
        Divider()
        Button(
            appState.filters.excludedTriageFlags.contains(.reject)
                ? TroveL10n.t("filterbar.triage.unexcl_reject", fallback: "✓ 已隐藏淘汰项")
                : TroveL10n.t("filterbar.triage.excl_reject", fallback: "排除已淘汰素材")
        ) {
            appState.filters.toggleExcludeTriage(.reject)
            appState.runQueryAndLayout()
        }
    }

    // MARK: - Overflow Menu

    func overflowMoreMenu(
        facets: QueryFacets,
        includeRating: Bool,
        includeShape: Bool,
        includeFormat: Bool,
        includeDate: Bool
    ) -> some View {
        let exCnt = appState.filters.totalExclusionCount + (appState.hasActiveSemanticExclusion ? 1 : 0)
        var overflowActiveCount = 0
        if includeRating && (appState.filters.minRating != nil || appState.filters.exactRating != nil || !appState.filters.excludedRatings.isEmpty) { overflowActiveCount += 1 }
        if includeShape && (appState.filters.shape != nil || !appState.filters.excludedShapes.isEmpty) { overflowActiveCount += 1 }
        if includeFormat && (appState.filters.formatKey != nil || appState.filters.domain != nil || appState.filters.representation != nil || formatDimensionExclusionCount > 0) { overflowActiveCount += 1 }
        if includeDate && (appState.filters.dateRange != nil || !appState.filters.excludedDateRanges.isEmpty) { overflowActiveCount += 1 }
        if appState.filters.resolution != nil || !appState.filters.excludedResolutions.isEmpty { overflowActiveCount += 1 }
        if appState.filters.triageFilter != nil || !appState.filters.excludedTriageFlags.isEmpty { overflowActiveCount += 1 }
        if exCnt > 0 { overflowActiveCount += 1 }
        if appState.supportsCloudHydration && appState.cloudFilterMode != .all { overflowActiveCount += 1 }

        let baseTitle = includeRating
            ? TroveL10n.t("filterbar.criteria", fallback: "条件")
            : TroveL10n.t("filterbar.more", fallback: "更多")
        let title = overflowActiveCount > 0 ? "\(baseTitle) \(overflowActiveCount)" : baseTitle

        return Menu {
            if includeRating {
                Menu(TroveL10n.t("filterbar.rating", fallback: "评分")) {
                    ratingMenuItems(facets: facets)
                }
            }
            if includeShape {
                Menu(TroveL10n.t("filterbar.shape", fallback: "比例")) {
                    shapeMenuItems(facets: facets)
                }
            }
            if includeFormat {
                Menu(TroveL10n.t("filter.domain_or_format", fallback: "域 / 格式")) {
                    formatMenuItems()
                }
            }
            Menu(TroveL10n.t("inspector.motion.resolution", fallback: "分辨率")) {
                resolutionMenuItems(facets: facets)
            }
            if includeDate {
                Menu(TroveL10n.t("filterbar.date", fallback: "时间")) {
                    dateMenuItems()
                }
            }
            Menu(TroveL10n.t("filterbar.triage", fallback: "审片")) {
                triageMenuItems()
            }
            Menu(TroveL10n.t("filterbar.excl", fallback: "排除")) {
                excludeMenuItems()
            }
            if appState.supportsCloudHydration {
                Menu(TroveL10n.t("filterbar.cloud.status", fallback: "云端状态")) {
                    ForEach(CloudFilterMode.allCases) { mode in
                        Button {
                            appState.setCloudFilterMode(mode)
                        } label: {
                            if appState.cloudFilterMode == mode {
                                Label(mode.label, systemImage: "checkmark")
                            } else {
                                Label(mode.label, systemImage: mode.sfSymbol)
                            }
                        }
                    }
                }
            }
        } label: {
            FilterChipVisual(
                title: safeWidth < 352 && overflowActiveCount > 0 ? String(overflowActiveCount) : title,
                systemImage: includeRating ? "line.3.horizontal.decrease" : "ellipsis.circle",
                isActive: overflowActiveCount > 0
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(title)
        .help(title)
        .accessibilityIdentifier("trove.filter.more")
        .popover(isPresented: popoverBinding(for: .exclude), arrowEdge: .bottom) {
            excludeHubPopover()
        }
    }
}
