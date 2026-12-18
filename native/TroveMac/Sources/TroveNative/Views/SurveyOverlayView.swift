import AppKit
import SwiftUI

// MARK: - Focused Survey Overlay (Preserves Candidate Queue on Lightbox, Pick/Reject Filter & One-Click Stack)

struct SurveyOverlayView: View {
    @ObservedObject var appState: AppState
    let itemIndices: [UInt32]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.appearsActive) private var appearsActive

    private var effectiveStageColorScheme: ColorScheme {
        appState.lightboxStageBackground.resolvedColorScheme(for: systemColorScheme)
    }

    /// 100% opaque darkroom / gallery stage backdrop for focused Survey mode.
    private var stageBackgroundColor: Color {
        switch appState.lightboxStageBackground {
        case .auto:
            return systemColorScheme == .dark
                ? Color(red: 0.067, green: 0.067, blue: 0.075)
                : Color(red: 0.953, green: 0.953, blue: 0.961)
        case .black:
            return Color(red: 0.047, green: 0.047, blue: 0.055)
        case .midGray:
            return Color(red: 0.175, green: 0.175, blue: 0.185)
        case .lightGray:
            return Color(red: 0.925, green: 0.925, blue: 0.935)
        }
    }

    private var filterMode: Binding<ReviewSession.Filter> {
        Binding(get: { appState.review.session?.filter ?? .all }, set: { filter in
            appState.review.setFilter(filter, meta: appState.extendedMeta)
            appState.showReviewPage()
        })
    }

    @ViewState private var activeIdx: UInt32?
    @ViewState private var hoveredIdx: UInt32?
    @ViewState private var thumbs: [UInt32: NSImage] = [:]
    @ViewState private var failedThumbIds: Set<UInt32> = []
    @ViewState private var briefs: [UInt32: ItemBrief] = [:]
    @ViewState private var loadTask: Task<Void, Never>?
    @FocusState private var isFocused: Bool

    private var rejectedSurveyIndices: [UInt32] {
        return itemIndices.filter { idx in
            guard let iid = briefs[idx]?.id ?? appState.libHandle?.itemId(itemIdx: idx) else { return false }
            return appState.displayTriage(for: iid) == .reject
        }
    }

    var body: some View {
        let shown = itemIndices
        let cols = shown.count <= 2 ? 2 : (shown.count <= 4 ? 2 : 3)

        ZStack {
            stageBackgroundColor.ignoresSafeArea()

            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    TroveGlassContainer(spacing: 8) {
                        HStack(spacing: 10) {
                            TroveGlassIconButton(
                                systemImage: "xmark",
                                size: 26,
                                iconSize: 12,
                                iconWeight: .semibold,
                                isCircular: true,
                                darkStage: true
                            ) {
                                appState.dismissReviewStage(.survey)
                            }
                            .help(TroveL10n.f("compare.s2.survey.close_help", fallback: "关闭%@ (Esc)", TroveL10n.termSurvey))
                            .accessibilityLabel(TroveL10n.t("compare.s2.survey.close_a11y", fallback: "关闭集中审视"))

                            Text(TroveL10n.f("compare.s2.survey.header_count", fallback: "%@（%lld 项）", TroveL10n.termSurvey, shown.count))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            TroveGlassSegmentedControl(
                                options: ReviewSession.Filter.allCases,
                                selection: filterMode,
                                title: { $0.label },
                                compact: true,
                                darkStage: true,
                                animationsEnabled: appState.displayOptions.enableAnimations
                            )
                            .fixedSize()
                            .accessibilityLabel(TroveL10n.t("compare.s2.survey.filter_a11y", fallback: "按审片状态筛选候选集"))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .troveDarkStageGlassPill(interactive: true)
                    }

                    Spacer()

                    TroveGlassContainer(spacing: 8) {
                        HStack(spacing: 6) {
                            if shown.count >= 2 {
                                TroveGlassPillButton(
                                    title: TroveL10n.f("review.winner", fallback: "独选 · 淘汰 %lld", shown.count - 1),
                                    systemImage: "crown.fill",
                                    style: .darkStage,
                                    isDisabled: !appState.canMarkReview || activeIdx == nil,
                                    compact: true
                                ) {
                                    pickSurveyWinnerAndRejectOthers(in: shown)
                                }
                                .help(
                                    appState.canMarkReview
                                        ? ReviewText.t("winnerHelp")
                                        : appState.readOnlyReasonMessage
                                )
                            }

                            let rejectedList = rejectedSurveyIndices
                            if !appState.reviewingTask && !rejectedList.isEmpty && appState.scope != .trash {
                                TroveGlassPillButton(
                                    title: TroveL10n.f("compare.survey.trash_rejected_btn", fallback: "清理淘汰 (%lld)", rejectedList.count),
                                    systemImage: appState.isInPlaceLibrary ? "eye.slash" : "trash",
                                    style: .destructive,
                                    isDisabled: !appState.isWritable,
                                    compact: true
                                ) {
                                    trashRejectedSurveyItems(rejectedList)
                                }
                                .help(
                                    appState.isWritable
                                        ? TroveL10n.t("compare.survey.trash_rejected_help", fallback: "将当前审视队列中已标记淘汰的素材移至废纸篓或隐藏")
                                        : appState.readOnlyReasonMessage
                                )
                            }

                            TroveGlassPillButton(
                                title: TroveL10n.t("compare.s2.survey.stack_btn", fallback: "转为叠放组"),
                                systemImage: "square.stack.3d.up",
                                style: .darkStage,
                                isDisabled: shown.count < 2 || !appState.isWritable,
                                compact: true
                            ) {
                                guard appState.isWritable else {
                                    appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                                    return
                                }
                                let memberIds = shown.compactMap { idx in
                                    briefs[idx]?.id ?? appState.libHandle?.itemId(itemIdx: idx)
                                }
                                guard memberIds.count >= 2 else {
                                    appState.showToast(TroveL10n.t("compare.s2.survey.stack_min2", fallback: "至少需要 2 项才可创建叠放组"))
                                    return
                                }
                                if let stk = appState.extendedMeta.createStack(memberIds: memberIds, leadItemId: memberIds.first) {
                                    appState.recomputeLayoutOnly()
                                    appState.showToast(TroveL10n.f("compare.s2.survey.stack_created", fallback: "已将当前 %1$lld 项转为叠放组「%2$@」", memberIds.count, stk.name))
                                }
                            }
                            .help(appState.isWritable ? TroveL10n.t("compare.s2.survey.stack_help", fallback: "将当前审视项一键转为叠放组") : appState.readOnlyReasonMessage)
                            .accessibilityLabel(TroveL10n.t("compare.s2.survey.stack_help", fallback: "将当前审视项一键转为叠放组"))

                            TroveGlassPillButton(
                                title: "\(TroveL10n.termCompare) (C)",
                                systemImage: "rectangle.split.2x1",
                                style: .darkStage,
                                isDisabled: shown.count < 2,
                                compact: true
                            ) {
                                appState.switchReviewStage(.compare)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .troveDarkStageGlassPill(interactive: true)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)

                ReviewSessionBar(appState: appState, review: appState.review, current: activeIdx) { idx in
                    if appState.compareItemIndices == nil && appState.lightboxItemIdx == nil, shown.contains(idx) {
                        activeIdx = idx
                    }
                }

                if shown.isEmpty {
                    VStack(spacing: 10) {
                        Spacer()
                        Text(TroveL10n.t("compare.s2.survey.empty_filtered", fallback: "当前筛选条件下暂无候选素材"))
                            .foregroundStyle(.secondary)
                        TroveGlassPillButton(title: TroveL10n.t("compare.s2.survey.show_all_btn", fallback: "显示全部候选"), style: .darkStage) {
                            filterMode.wrappedValue = .all
                        }
                        Spacer()
                    }
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVGrid(
                                columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: cols),
                                spacing: 14
                            ) {
                                ForEach(shown, id: \.self) { idx in
                                    surveyCell(idx)
                                        .id(idx)
                                }
                            }
                            .padding(.top, 6)
                            .padding(.horizontal, 20)
                            .padding(.bottom, 16)
                        }
                        .troveOnChange(of: activeIdx) { _, next in
                            if let next {
                                troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .easeOut(duration: 0.14)) {
                                    proxy.scrollTo(next, anchor: .center)
                                }
                            }
                        }
                    }
                }

                Text(TroveL10n.t("compare.s2.survey.shortcuts", fallback: "双击 / Return / Space 看大图（返回保留队列）· 方向键切换 · P 精选 · X 淘汰 · U 清除 · 0–5 评分 · Del 移出审视"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 10)
            }
        }
        .environment(\.colorScheme, effectiveStageColorScheme)
        .focusable()
        .focused($isFocused)
        .troveFocusEffectDisabled()
        .onAppear {
            isFocused = true
            loadPage()
        }
        .troveOnChange(of: itemIndices) { _, _ in loadPage() }
        .troveOnChange(of: activeIdx) { _, next in
            if let next, appState.compareItemIndices == nil, appState.lightboxItemIdx == nil {
                appState.focusReviewItem(next)
            }
        }
        .troveOnChange(of: appState.compareItemIndices) { _, next in
            if next == nil { restoreSurveyFocus() }
        }
        .troveOnChange(of: appState.lightboxItemIdx) { _, next in
            if next == nil && appState.compareItemIndices == nil { restoreSurveyFocus() }
        }
        .troveOnChange(of: appState.layoutRevision) { _, _ in
            refreshBriefs()
        }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
        }
        .troveOnKeyPress(.escape) {
            appState.dismissReviewStage(.survey)
            return .handled
        }
        .troveOnKeyPress(.return) {
            if let cur = activeIdx ?? shown.first {
                appState.openReviewLightbox(cur)
                return .handled
            }
            return .ignored
        }
        .troveOnKeyPress(.space) {
            if let cur = activeIdx ?? shown.first {
                appState.openReviewLightbox(cur)
                return .handled
            }
            return .ignored
        }
        .troveOnKeyPress(.leftArrow) {
            moveSurveyFocus(dx: -1, dy: 0, in: shown, cols: cols)
            return .handled
        }
        .troveOnKeyPress(.rightArrow) {
            moveSurveyFocus(dx: 1, dy: 0, in: shown, cols: cols)
            return .handled
        }
        .troveOnKeyPress(.upArrow) {
            moveSurveyFocus(dx: 0, dy: -1, in: shown, cols: cols)
            return .handled
        }
        .troveOnKeyPress(.downArrow) {
            moveSurveyFocus(dx: 0, dy: 1, in: shown, cols: cols)
            return .handled
        }
        .troveOnKeyPress(.delete) {
            if let cur = activeIdx, let id = appState.libHandle?.itemId(itemIdx: cur) {
                appState.removeReviewIDs([id])
            }
            return .handled
        }
        .troveOnKeyPress(characters: CharacterSet(charactersIn: "012345pPxXuUcCaAsSdDqQeEbB[]")) { press in
            handleSurveyKey(press, shown: shown, cols: cols)
        }
    }

    private func loadPage() {
        thumbs.removeAll()
        failedThumbIds.removeAll()
        restoreSurveyFocus()
        refreshBriefs()
        loadThumbs()
    }

    private func restoreSurveyFocus() {
        guard appState.compareItemIndices == nil, appState.lightboxItemIdx == nil else { return }
        isFocused = true
        activeIdx = appState.reviewFocus(in: itemIndices)
    }

    private func handleSurveyKey(_ press: TroveKeyPressEvent, shown: [UInt32], cols: Int) -> TroveKeyPressResult {
        guard press.modifiers.intersection([.command, .control, .option]).isEmpty,
              !ClipboardService.isTextInputFirstResponder(),
              appState.compareItemIndices == nil, appState.lightboxItemIdx == nil else { return .ignored }
        let shifted = press.modifiers.contains(.shift)
        let ch = appState.review.reviewKey(press.characters.lowercased(), shifted: shifted)
        if ch == "c", shown.count >= 2 {
            appState.switchReviewStage(.compare)
            return .handled
        }
        if ch == "[" || ch == "]" {
            appState.changeReviewPage(ch == "[" ? -1 : 1)
            return .handled
        }
        if appState.review.oneHanded, !shifted, ch == "q" || ch == "e" {
            moveSurveyFocus(dx: ch == "q" ? -1 : 1, dy: 0, in: shown, cols: cols)
            return .handled
        }
        guard let cur = activeIdx, let iid = briefs[cur]?.id ?? appState.libHandle?.itemId(itemIdx: cur)
        else { return .ignored }
        if let digit = Int(ch), (0...5).contains(digit) {
            if appState.rateReviewItem(iid, stars: digit) {
                appState.jumpInReview(to: appState.review.position + 1)
            }
            return .handled
        }
        switch ch {
        case "p" where shifted: pickSurveyWinnerAndRejectOthers(in: shown)
        case "p": markSurveyItem(.pick, id: iid)
        case "x": markSurveyItem(.reject, id: iid)
        case "u": markSurveyItem(.none, id: iid)
        case "b": appState.toggleShelf(itemIdx: cur)
        default: return .ignored
        }
        return .handled
    }

    private func markSurveyItem(_ flag: TriageFlag, id: String) {
        appState.review.focus(id: id)
        guard appState.setTriage(flag, forItemIds: [id]) else { return }
        if appState.cullAdvance == .flag, appState.review.session?.filter == .all, flag != .none {
            appState.jumpInReview(to: appState.review.position + 1)
        }
    }

    private func pickSurveyWinnerAndRejectOthers(in shown: [UInt32]) {
        guard let winnerIdx = activeIdx ?? shown.first else { return }
        appState.pickReviewWinner(winnerIdx, among: shown)
    }

    private func trashRejectedSurveyItems(_ rejected: [UInt32]) {
        guard !rejected.isEmpty, appState.scope != .trash, appState.guardWritableForLibraryMutation() else { return }
        let ids = Set(rejected.compactMap { appState.libHandle?.itemId(itemIdx: $0) })
        appState.setSelection(Set(rejected), primary: rejected.first)
        appState.moveSelectedToTrash { appState.removeReviewIDs(ids) }
    }

    private func moveSurveyFocus(dx: Int, dy: Int, in shown: [UInt32], cols: Int) {
        guard !shown.isEmpty else { return }
        let curPos = activeIdx.flatMap { shown.firstIndex(of: $0) } ?? 0
        if dx != 0, !shown.indices.contains(curPos + dx) {
            appState.jumpInReview(to: appState.review.position + dx)
            return
        }
        let nextPos: Int
        if dx != 0 {
            nextPos = max(0, min(shown.count - 1, curPos + dx))
        } else if dy < 0 {
            let cand = curPos - cols
            nextPos = cand >= 0 ? cand : curPos
        } else if dy > 0 {
            let cand = curPos + cols
            if cand < shown.count {
                nextPos = cand
            } else {
                let curRow = curPos / cols
                let lastRow = (shown.count - 1) / cols
                nextPos = curRow < lastRow ? (shown.count - 1) : curPos
            }
        } else {
            nextPos = curPos
        }
        activeIdx = shown[nextPos]
    }

    @ViewBuilder
    private func surveyCell(_ idx: UInt32) -> some View {
        let brief = briefs[idx]
        let iid = brief?.id
        let triage = iid.map { appState.displayTriage(for: $0) } ?? .none
        let isActive = activeIdx == idx

        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 10)
                    .fill(TroveGlassTokens.stageWellFill)

                if let img = thumbs[idx] {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .opacity(triage == .reject ? 0.45 : 1.0)
                        .padding(6)
                } else if failedThumbIds.contains(idx) {
                    VStack(spacing: 6) {
                        Image(systemName: TroveFormat.sfSymbol(forExt: brief?.ext ?? ""))
                            .font(.system(size: 32))
                            .foregroundStyle(.secondary)
                        Text(brief?.ext.uppercased() ?? TroveL10n.t("compare.s2.preview_unavailable", fallback: "无法预览"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView()
                }

                if triage != .none {
                    CompareTriageStatusCapsule(triage: triage)
                        .padding(8)
                }

                if (hoveredIdx == idx || isActive), let iid {
                    VStack {
                        Spacer()
                        HStack(spacing: 5) {
                            Button {
                                activeIdx = idx
                                guard appState.canMarkReview else {
                                    appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                                    return
                                }
                                markSurveyItem(.pick, id: iid)
                            } label: {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(triage == .pick ? Color.green : Color.primary)
                                    .frame(width: 28, height: 28)
                            }
                            .buttonStyle(.plain)
                            .disabled(!appState.canMarkReview)
                            .help(TroveL10n.t("compare.s2.triage.pick_help", fallback: "标记为精选 (P)"))

                            Button {
                                activeIdx = idx
                                guard appState.canMarkReview else {
                                    appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                                    return
                                }
                                markSurveyItem(.reject, id: iid)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(triage == .reject ? Color.red : Color.primary)
                                    .frame(width: 28, height: 28)
                            }
                            .buttonStyle(.plain)
                            .disabled(!appState.canMarkReview)
                            .help(TroveL10n.t("compare.s2.triage.reject_help", fallback: "标记为淘汰 (X)"))

                            Divider()
                                .frame(height: 12)
                                .overlay(TroveGlassTokens.stageDivider)

                            let curStar = brief?.star ?? 0
                            ForEach(1...5, id: \.self) { n in
                                Button {
                                    activeIdx = idx
                                    guard appState.isWritable else {
                                        appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                                        return
                                    }
                                    appState.updateItems(ids: [iid], spec: ["star": curStar == n ? 0 : n])
                                } label: {
                                    Image(systemName: n <= curStar ? "star.fill" : "star")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(n <= curStar ? Color.yellow : Color.secondary)
                                        .frame(width: 24, height: 28)
                                }
                                .buttonStyle(.plain)
                                .disabled(!appState.isWritable)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .troveDarkStageGlassPill(interactive: true)
                        .padding(.bottom, 8)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .onHover { isOver in
                if isOver {
                    hoveredIdx = idx
                } else if hoveredIdx == idx {
                    hoveredIdx = nil
                }
            }
            .frame(maxWidth: .infinity, minHeight: 160, maxHeight: 340)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.8)
            )
            .overlay {
                if isActive {
                    let isHighContrast = colorSchemeContrast == .increased
                    let lw: CGFloat = isHighContrast ? 2.0 : 1.5
                    let gap: CGFloat = 2.0
                    let keylineColor: Color = {
                        if !appearsActive {
                            return effectiveStageColorScheme == .dark
                                ? Color.white.opacity(0.38)
                                : Color.black.opacity(0.38)
                        }
                        if isHighContrast {
                            return effectiveStageColorScheme == .dark ? Color.white : Color.black
                        }
                        return effectiveStageColorScheme == .dark
                            ? Color.white.opacity(0.92)
                            : Color.black.opacity(0.84)
                    }()
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(keylineColor, lineWidth: lw)
                        .padding(-(gap + lw))
                        .allowsHitTesting(false)
                }
            }
            .onTapGesture(count: 2) {
                // Preserve `surveyItemIndices` queue so pressing Esc in Lightbox returns seamlessly to Survey!
                appState.openReviewLightbox(idx)
            }
            .simultaneousGesture(
                TapGesture(count: 1).onEnded {
                    activeIdx = idx
                    isFocused = true
                }
            )

            HStack {
                Text(brief?.name ?? "")
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                if let st = brief?.star, st > 0 {
                    Text(String(repeating: "★", count: st))
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                }
            }
        }
    }

    private func refreshBriefs() {
        guard let lib = appState.libHandle else { return }
        var map: [UInt32: ItemBrief] = [:]
        map.reserveCapacity(itemIndices.count)
        for idx in itemIndices {
            if let b = lib.itemBrief(itemIdx: idx) {
                map[idx] = b
            }
        }
        briefs = map
    }

    private nonisolated static func decodeSurveyThumb(origPath: String?, thumbPath: String?) -> NSImage? {
        if let op = origPath, !op.isEmpty, !ICloudPlatformService.isDataless(path: op) {
            if let img = MediaImageDecoder.loadNSImage(atPath: op, maxPixelSize: 1600) {
                return img
            }
        }
        if let tp = thumbPath, !tp.isEmpty, !ICloudPlatformService.isDataless(path: tp) {
            if let img = MediaImageDecoder.loadNSImage(atPath: tp, maxPixelSize: 1600) {
                return img
            }
        }
        if let op = origPath, !op.isEmpty, !ICloudPlatformService.isDataless(path: op) {
            return MediaImageDecoder.decodeQuickLookNSImage(atPath: op, maxPixelSize: 1200)
        }
        return nil
    }

    private func loadThumbs() {
        loadTask?.cancel()
        guard let lib = appState.libHandle else { return }

        var specs: [(idx: UInt32, orig: String?, thumb: String?)] = []
        for idx in itemIndices {
            let op = lib.originalPath(itemIdx: idx)
            let tp = lib.thumbPath(itemIdx: idx)
            if let iid = briefs[idx]?.id ?? lib.itemId(itemIdx: idx),
               let cached = AsyncThumbnailCache.shared.cachedImage(itemId: iid, path: tp ?? op, maxPixel: 256)
                   ?? AsyncThumbnailCache.shared.cachedImage(itemId: iid, path: tp ?? op, maxPixel: 128)
            {
                thumbs[idx] = cached
            }
            if op != nil || tp != nil {
                specs.append((idx, op, tp))
            } else {
                failedThumbIds.insert(idx)
            }
        }
        guard !specs.isEmpty else { return }

        loadTask = Task.detached(priority: .userInitiated) {
            for spec in specs {
                if Task.isCancelled { break }
                let img = Self.decodeSurveyThumb(origPath: spec.orig, thumbPath: spec.thumb)
                guard !Task.isCancelled else { break }
                await MainActor.run {
                    guard !Task.isCancelled, appState.libHandle === lib else { return }
                    if let img {
                        thumbs[spec.idx] = img
                        failedThumbIds.remove(spec.idx)
                    } else if thumbs[spec.idx] == nil {
                        failedThumbIds.insert(spec.idx)
                    }
                }
            }
        }
    }
}
