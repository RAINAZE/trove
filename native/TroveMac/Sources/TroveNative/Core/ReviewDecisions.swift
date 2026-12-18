import Foundation

struct ReviewChange: Identifiable {
    let id: String
    let current, proposed: TriageFlag
    let conflict: Bool
}

extension AppState {
    var reviewingTask: Bool {
        review.session != nil && (compareItemIndices != nil || surveyItemIndices != nil ||
            review.lightboxFromStage || (review.detached && WorkspaceWindowManager.shared.detachedCompareIndices != nil))
    }

    var canMarkReview: Bool { reviewingTask ? workbench.db != nil : isWritable }

    func displayTriage(for id: String) -> TriageFlag {
        reviewingTask ? review.flag(id) : extendedMeta.triageFlag(for: id)
    }

    @discardableResult
    func stepTaskHistory(_ redo: Bool) -> Bool {
        guard review.stepHistory(redoing: redo, meta: extendedMeta) else { return false }
        if review.session?.filter != .all && review.lightboxIDs == nil { showReviewPage() }
        objectWillChange.send()
        return true
    }

    func importCustomerReview(name: String, ids: [String], marks: [String:TriageFlag], notes: [String:String], projectID: String? = nil) {
        let ordered = OrderedAssetSet(ids).ids.filter(usableAsset)
        guard !ordered.isEmpty else { return }
        let valid = Set(ordered)
        let task = ReviewSession(taskID: UUID().uuidString, name: name, projectID: projectID,
            decisions: marks.filter { valid.contains($0.key) },
            baseline: Dictionary(uniqueKeysWithValues: ordered.map { ($0, extendedMeta.triageFlag(for: $0)) }),
            comments: notes.filter { valid.contains($0.key) }, modified: Date(),
            libraryID: workbench.libraryID, source: .group, rounds: [ordered], stage: .survey, focusID: ordered.first)
        review.saveRecord(task)
        review.select(task, meta: extendedMeta)
    }

    func reviewChanges(_ task: ReviewSession) -> [ReviewChange] {
        guard task.libraryID == workbench.libraryID else { return [] }
        return task.members.compactMap { id in
            guard let proposed = task.decisions?[id], usableAsset(id) else { return nil }
            let current = extendedMeta.triageFlag(for: id)
            guard current != proposed else { return nil }
            return ReviewChange(id: id, current: current, proposed: proposed,
                conflict: current != (task.baseline?[id] ?? .none))
        }
    }

    func applyReview(_ task: ReviewSession, changes: [ReviewChange], includeConflicts: Bool) -> Bool {
        let accepted = changes.filter { !$0.conflict || includeConflicts }
        guard !accepted.isEmpty, !reviewingTask, let db = workbench.db, task.libraryID == db.libraryID else { return false }
        // Drain queued saves from every window. Notifications may still be pending on
        // the main actor, so the in-memory preview cannot certify its own revision.
        review.flush()
        do {
            try db.checkReview(task)
        } catch {
            review.writeFailed(id: task.key, message: error.localizedDescription)
            workbench.onError?(error.localizedDescription)
            workbench.reloadRecords()
            return false
        }
        guard let live = review.sessions.first(where: { $0.key == task.key }),
              live.archived != true, live.revision == task.revision, accepted.allSatisfy({
                  usableAsset($0.id) && extendedMeta.triageFlag(for: $0.id) == $0.current && live.decisions?[$0.id] == $0.proposed
              }) else {
            showToast(WorkText.t("changed"), severity: .warning)
            return false
        }
        var flags: [String:TriageFlag] = [:]
        for row in accepted { flags[row.id] = row.proposed }
        return commitTriage(flags, message: ReviewText.t("triage"), global: true)
    }
}
