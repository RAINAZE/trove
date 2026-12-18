import SwiftUI

extension ReviewSession.Filter {
    var label: String {
        switch self {
        case .all: return TroveL10n.t("compare.s2.survey.filter_all", fallback: "全部")
        case .pick: return TroveL10n.t("compare.s2.survey.filter_pick", fallback: "仅精选")
        case .unflagged: return TroveL10n.t("compare.s2.survey.filter_unflagged", fallback: "未标记")
        case .reject: return TroveL10n.t("compare.s2.survey.filter_reject", fallback: "仅淘汰")
        }
    }
}

struct ReviewWorkspaceActions: View {
    let appState: AppState
    @ObservedObject private var review: ReviewSessionStore
    @ObservedObject private var selection: SelectionState

    let targetSize: CGFloat
    let hasResults: Bool
    let lists: [TaskContext]

    init(appState: AppState, targetSize: CGFloat, hasResults: Bool, lists: [TaskContext]) {
        self.targetSize = targetSize
        self.hasResults = hasResults
        self.lists = lists
        self.appState = appState
        self.review = appState.review
        self.selection = appState.selectionState
    }

    var body: some View {
        HStack(spacing: 6) {
            if let task = review.session, !task.ids.isEmpty {
                Button {
                    appState.resumeReview()
                } label: {
                    Label(ReviewText.t("resume"), systemImage: "play.fill")
                        .frame(minWidth: targetSize, minHeight: targetSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(TroveL10n.f("review.resumeHelp", fallback: "继续第 %lld 轮，共 %lld 项", task.rounds.count, task.ids.count))
                Divider().frame(height: 16)
            }

            Menu {
                Button(ReviewText.t("selection")) {
                    appState.startReview(.survey, indices: appState.orderedSelectedIndices())
                }
                .disabled(selection.selectedItemIndices.isEmpty)
                Button(ReviewText.t("results")) { appState.startResultsReview() }
                    .disabled(!hasResults)
                WorkspaceShelfButton(shelf: appState.toastHud, title: ReviewText.t("shelf")) {
                    appState.startReview(.survey, itemIds: $0, source: .shelf)
                }
                ForEach(lists) { list in
                    Button(list.name) { appState.openSurvey(itemIds: list.assets.ids) }
                }
                Divider()
                ReviewPreferences(review: review, search: appState.searchDSL)
                if let error = review.storageError { Text(error) }
            } label: {
                Label(ReviewText.t("start"), systemImage: "rectangle.stack.badge.play")
                    .frame(minWidth: targetSize, minHeight: targetSize)
            }
            .menuStyle(.borderlessButton)
            .help(ReviewText.t("start"))
            .accessibilityLabel(ReviewText.t("start"))
            .fixedSize()
        }
        .lineLimit(1)
    }
}

private extension CullAdvanceMode {
    var title: String {
        switch self {
        case .off: return TroveL10n.t("cull.advance.off", fallback: "手动前进")
        case .rating: return TroveL10n.t("cull.advance.rating", fallback: "评分后前进")
        case .flag: return TroveL10n.t("cull.advance.flag", fallback: "标记后前进")
        }
    }

    static var help: String {
        TroveL10n.t("viewopt.cull_auto_advance.help", fallback: "连续打分选评分后前进（1–5）。同一张先评分再按 P/X，选标记后前进。")
    }
}

struct CullAdvancePicker: View {
    @ObservedObject var search: SearchDSLStore

    var body: some View {
        Picker(TroveL10n.t("lightbox.triage.auto_advance", fallback: "自动下一张"), selection: $search.cullAdvance) {
            ForEach(CullAdvanceMode.allCases, id: \.self) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .help(CullAdvanceMode.help)
    }
}

struct CullAdvanceMenu: View {
    @ObservedObject var search: SearchDSLStore
    var compact = false

    var body: some View {
        Menu {
            CullAdvancePicker(search: search).pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: search.cullAdvance == .off ? "arrow.right.circle" : "arrow.right.circle.fill")
                if !compact { Text(search.cullAdvance.title) }
            }
            .font(.caption.weight(.medium))
            .frame(minHeight: 28)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(CullAdvanceMode.help)
        .accessibilityLabel(search.cullAdvance.title)
    }
}

private struct ReviewPreferences: View {
    @ObservedObject var review: ReviewSessionStore
    @ObservedObject var search: SearchDSLStore

    var body: some View {
        Toggle(ReviewText.t("oneHand"), isOn: $review.oneHanded)
        Text(ReviewText.t("oneHandKeys"))
        CullAdvancePicker(search: search).pickerStyle(.inline)
    }
}

/// Uses the same page bounds, focus and counts in both inspection stages.
struct ReviewSessionBar: View {
    let appState: AppState
    @ObservedObject var review: ReviewSessionStore
    let current: UInt32?
    let onFocus: (UInt32) -> Void

    var body: some View {
        if let task = review.session {
            HStack(spacing: 10) {
                Menu {
                    Text(ReviewText.t(task.source.rawValue))
                    if task.rounds.count < 3 {
                        Button(ReviewText.t(task.rounds.count == 1 ? "nextRound" : "finalRound")) {
                            appState.changeReviewRound(forward: true)
                        }
                    }
                    if task.rounds.count > 1 {
                        Button(ReviewText.t("previousRound")) { appState.changeReviewRound(forward: false) }
                    }
                    Button(ReviewText.t("savePicks")) { appState.saveReviewPicks() }
                    Divider()
                    Button(ReviewText.t("first")) { appState.jumpInReview(to: 0) }
                        .disabled(review.page == 0)
                    Button(ReviewText.t("last")) {
                        appState.jumpInReview(to: (review.pageCount - 1) * review.pageSize)
                    }
                    .disabled(review.page + 1 >= review.pageCount)
                    Divider()
                    ReviewPreferences(review: review, search: appState.searchDSL)
                    if let error = review.storageError { Text(error) }
                } label: {
                    Label(TroveL10n.f("review.round", fallback: "第 %lld 轮", task.rounds.count), systemImage: "square.stack")
                }
                .fixedSize()

                pageButton(-1)
                Text("\(review.pageCount == 0 ? 0 : review.page + 1) / \(review.pageCount)")
                    .monospacedDigit()
                    .accessibilityLabel(TroveL10n.f("review.page", fallback: "第 %lld 页，共 %lld 页", review.page + 1, review.pageCount))
                pageButton(1)
                if review.pageCount > 1 {
                    let first = review.page * review.pageSize + 1
                    let last = min(review.ids.count, first + review.pageSize - 1)
                    Text(TroveL10n.f("review.range", fallback: "第 %lld–%lld 项 · 余 %lld 项", first, last, review.ids.count - last))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                Divider().frame(height: 18)
                Button { appState.jumpToUnmarked() } label: {
                    HStack(spacing: 7) {
                        Label("\(review.counts.picks)", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        Label("\(review.counts.rejects)", systemImage: "xmark.circle.fill").foregroundStyle(.red)
                        Label("\(review.counts.remaining)", systemImage: "circle.dashed")
                        Text("/ \(review.counts.total)")
                    }
                    .monospacedDigit()
                    .frame(minHeight: 28)
                }
                .buttonStyle(.plain)
                .help(ReviewText.t("unmarked"))
                .accessibilityLabel(TroveL10n.f("review.progress", fallback: "精选 %lld，淘汰 %lld，未标记 %lld，跳到下一项未标记素材",
                                                 review.counts.picks, review.counts.rejects, review.counts.remaining))
                if let current {
                    Divider().frame(height: 18)
                    Button {
                        if let id = appState.libHandle?.itemId(itemIdx: current) {
                            appState.setTriage(.none, forItemIds: [id])
                        }
                    } label: {
                        Label(ReviewText.t("clear"), systemImage: "minus.circle")
                    }
                    .disabled(!appState.isWritable)
                    .help(appState.isWritable ? ReviewText.t("clear") : appState.readOnlyReasonMessage)
                    Button {
                        appState.toggleShelf(itemIdx: current)
                    } label: {
                        Image(systemName: "tray")
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .help(ReviewText.t("shelfToggle"))
                    .accessibilityLabel(ReviewText.t("shelfToggle"))
                }
                if review.oneHanded {
                    Text(ReviewText.t("oneHandKeys"))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if review.storageError != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .help(review.storageError ?? "")
                }
            }
            .font(.callout)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .troveOnChange(of: task.focusID) { _, next in
                guard let next, task.stage == review.session?.stage, let idx = review.resolve(next, in: appState) else { return }
                onFocus(idx)
            }
            .troveOnChange(of: appState.extendedMeta.revision) { _, _ in
                appState.refreshReviewIfNeeded()
            }
        }
    }

    private func pageButton(_ delta: Int) -> some View {
        Button {
            appState.changeReviewPage(delta)
        } label: {
            Image(systemName: delta < 0 ? "chevron.left" : "chevron.right")
                .frame(width: 30, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(delta < 0 ? review.page == 0 : review.page + 1 >= review.pageCount)
        .help(ReviewText.t(delta < 0 ? "prevPage" : "nextPage"))
        .accessibilityLabel(ReviewText.t(delta < 0 ? "prevPage" : "nextPage"))
    }
}
