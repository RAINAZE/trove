import Foundation

@MainActor
extension AppState {
    func startReview(_ stage: ReviewSession.Stage, itemIds: [String]? = nil, indices: [UInt32]? = nil,
                     source: ReviewSession.Source = .selection, detached: Bool = false, slots: Int = 4) {
        guard let lib = libHandle else { return }
        var hints: [String: UInt32] = [:]
        var ordered: [String]
        if let itemIds {
            ordered = itemIds
        } else {
            var targets = indices ?? orderedSelectedIndices()
            if indices == nil, targets.count == 1, let p = targets.first {
                if stage == .compare {
                    if let neighbor = neighborItemIndices(around: p).first { targets.append(neighbor) }
                } else if let query = queryHandle, let pos = query.pos(for: p) {
                    for next in (pos + 1)..<min(query.total, pos + 6) {
                        if let index = query.itemIdx(at: next) { targets.append(index) }
                    }
                }
            }
            guard let ids = OrderedItemIDs(self, library: lib).read(indices: targets) else {
                showToast(WorkText.t("changed"), severity: .warning)
                return
            }
            ordered = ids
            hints.reserveCapacity(ids.count)
            for (id, idx) in zip(ids, targets) { hints[id] = idx }
        }
        guard !ordered.isEmpty else {
            showToast(ReviewText.t("empty"), severity: .warning)
            return
        }
        review.defaultProject = activeProjectID
        review.start(ids: ordered, source: source, stage: stage, hints: hints, meta: extendedMeta, slots: slots)
        review.detached = detached
        if !detached {
            compareItemIndices = nil
            surveyItemIndices = nil
        }
        showReviewPage()
    }

    func startResultsReview() {
        guard let query = queryHandle else { return }
        let ordered = (0..<query.total).compactMap { query.itemIdx(at: $0) }
        startReview(.survey, indices: ordered, source: .results)
    }

    func resumeReview() {
        guard let task = review.session, task.libraryID == workbench.libraryID, !task.ids.isEmpty else { return }
        review.detached = false
        review.lightboxIDs = nil
        review.rebuild(extendedMeta)
        showReviewPage()
    }

    func showReviewPage() {
        guard let task = review.session else { return }
        let ids = review.pageIDs
        let indices = ids.compactMap { review.resolve($0, in: self) }
        if indices.count != ids.count {
            let valid = Set(indices.compactMap { libHandle?.itemId(itemIdx: $0) })
            if let pin = task.pin, !valid.contains(pin) {
                review.setReference(nil, meta: extendedMeta)
            }
            showToast(TroveL10n.f("review.skipped", fallback: "已跳过 %lld 项不可用素材", ids.count - indices.count), severity: .warning)
        }
        if let first = indices.first, !indices.contains(where: { libHandle?.itemId(itemIdx: $0) == task.focusID }),
           let id = libHandle?.itemId(itemIdx: first) {
            review.focus(id: id)
        }
        switch task.stage {
        case .compare:
            if review.detached {
                WorkspaceWindowManager.shared.detachedCompareIndices = indices
            } else {
                compareItemIndices = indices
            }
        case .survey:
            surveyItemIndices = indices
        }
    }

    func focusReviewItem(_ idx: UInt32) {
        guard let id = libHandle?.itemId(itemIdx: idx) else { return }
        review.focus(id: id)
    }

    func reviewFocus(in indices: [UInt32]) -> UInt32? {
        guard let id = review.session?.focusID else { return indices.first }
        return indices.first(where: { libHandle?.itemId(itemIdx: $0) == id }) ?? indices.first
    }

    func jumpInReview(to position: Int) {
        guard review.ids.indices.contains(position) else { return }
        review.focus(at: position)
        showReviewPage()
    }

    /// Return whether the invoking stage should advance its own cursor.
    func rateReviewItem(_ id: String, stars: Int) -> Bool {
        guard updateItems(ids: [id], spec: ["star": stars]) else { return false }
        return stars > 0 && cullAdvance == .rating && id != review.session?.pin
    }

    func changeReviewPage(_ delta: Int) {
        jumpInReview(to: (review.page + delta) * review.pageSize)
    }

    func jumpToUnmarked() {
        if let next = review.nextUnmarked(from: review.position, in: review.ids, meta: extendedMeta) {
            jumpInReview(to: next)
        } else {
            showToast(TroveL10n.t("lightbox.cull.all_reviewed_toast", fallback: "当前队列素材已全部审片完成"))
        }
    }

    func changeReviewRound(forward: Bool) {
        guard review.moveRound(forward: forward, meta: extendedMeta) else {
            showToast(ReviewText.t("emptyRound"), severity: .warning)
            return
        }
        showReviewPage()
    }

    func saveReviewPicks() {
        let ids = (review.session?.ids ?? []).filter { review.flag($0) == .pick }
        guard workbench.addList(name: ReviewText.t("picks"), ids: ids) != nil else {
            showToast(ReviewText.t("emptyRound"), severity: .warning)
            return
        }
        showToast(TroveL10n.f("review.saved", fallback: "已保存 %lld 项精选至固定清单", ids.count))
    }

    func switchReviewStage(_ stage: ReviewSession.Stage, detached: Bool = false) {
        review.detached = detached
        if stage == .survey { compareItemIndices = nil }
        review.setStage(stage, meta: extendedMeta)
        showReviewPage()
    }

    func dismissReviewStage(_ stage: ReviewSession.Stage) {
        if stage == .compare {
            compareItemIndices = nil
            if surveyItemIndices != nil {
                switchReviewStage(.survey)
                return
            }
        } else {
            surveyItemIndices = nil
        }
        review.flush()
        restoreCanvasFocus()
    }

    func refreshReviewIfNeeded() {
        guard review.session != nil, review.lightboxIDs == nil,
              compareItemIndices != nil || surveyItemIndices != nil || review.detached else { return }
        review.syncMetadata(extendedMeta)
        if review.session?.filter != .all { showReviewPage() }
    }

    func removeReviewIDs(_ ids: Set<String>) {
        let last = review.session?.stage
        review.remove(ids: ids, meta: extendedMeta)
        if review.session?.ids.isEmpty == true {
            if let last { dismissReviewStage(last) }
        } else {
            showReviewPage()
        }
    }

    func openReviewLightbox(_ idx: UInt32, group: [UInt32]? = nil) {
        prepareReviewLightbox(idx, group: group)
        openLightbox(itemIdx: idx)
    }

    func prepareReviewLightbox(_ idx: UInt32, group: [UInt32]? = nil) {
        review.lightboxFromStage = true
        review.lightboxIDs = group?.compactMap { libHandle?.itemId(itemIdx: $0) } ?? review.ids
        focusReviewItem(idx)
    }

    func finishReviewLightbox() {
        review.lightboxIDs = nil
        guard review.lightboxFromStage else { return }
        review.lightboxFromStage = false
        guard review.session?.ids.isEmpty == false else { return }
        if review.session?.filter != .all { review.rebuild(extendedMeta) }
        showReviewPage()
    }

    func reviewLightboxPosition(_ idx: UInt32) -> Int? {
        guard let ids = review.lightboxIDs, let id = libHandle?.itemId(itemIdx: idx) else { return nil }
        if review.session?.focusID == id, ids.indices.contains(review.position), ids[review.position] == id {
            return review.position
        }
        return ids.firstIndex(of: id)
    }

    func scopedLightboxStep(_ delta: Int, from idx: UInt32) -> UInt32? {
        guard let ids = review.lightboxIDs, let pos = reviewLightboxPosition(idx), delta != 0 else { return nil }
        var next = pos + delta
        while ids.indices.contains(next) {
            if let index = review.resolve(ids[next], in: self) { return index }
            next += delta > 0 ? 1 : -1
        }
        return nil
    }

    func reviewLightboxCounts() -> ReviewCounts {
        guard let ids = review.lightboxIDs else {
            let count = activeQueryTriageCounts()
            return ReviewCounts(total: count.total, picks: count.picks, rejects: count.rejects)
        }
        if review.lightboxFromStage, review.session?.stage == .survey { return review.counts }
        var count = ReviewCounts(total: ids.count)
        for id in ids { count.count(displayTriage(for: id), delta: 1) }
        return count
    }
}

enum ReviewText {
    static func t(_ key: String) -> String { TroveL10n.t("review." + key, fallback: key) }
}
