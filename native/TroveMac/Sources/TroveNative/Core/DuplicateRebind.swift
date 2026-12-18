import Foundation

/// Historical review decisions and deliveries stay bound to their original files.
struct DuplicateRebindPlan: Identifiable, Codable, Sendable {
    struct Target: Codable, Sendable {
        let kind, id, name: String
        let before: [String]
    }
    var id = UUID().uuidString
    let keep: String
    let drops: Set<String>
    let targets: [Target]
}

extension AppState {
    func duplicateRebindPlan(_ group: DuplicateGroupInfo, keep: String) -> DuplicateRebindPlan? {
        guard group.mode == "exact", group.items.contains(where: { $0.id == keep }) else { return nil }
        let drops = Set(group.items.map(\.id)).subtracting([keep])
        var targets: [DuplicateRebindPlan.Target] = []
        for list in workbench.lists where !drops.isDisjoint(with: list.assets.ids) {
            targets.append(.init(kind: "list", id: list.id, name: list.name, before: list.assets.ids))
        }
        for project in workbench.projects where !drops.isDisjoint(with: project.members) {
            targets.append(.init(kind: "project", id: project.id, name: project.name, before: project.members))
        }
        guard !targets.isEmpty else { return nil }
        return DuplicateRebindPlan(keep: keep, drops: drops, targets: targets)
    }

    func rebindHistory() async throws -> [DuplicateRebindPlan] {
        guard let db = workbench.db else { return [] }
        let history = try await Task.detached(priority: .userInitiated) {
            try db.page(DuplicateRebindPlan.self, kind: "duplicate_rebind")
        }.value
        guard db.library === libHandle else { throw CancellationError() }
        return history.filter { plan in
            !isItemHiddenInLockedVault(itemId: plan.keep) &&
                !plan.drops.contains { isItemHiddenInLockedVault(itemId: $0) }
        }
    }

    func commitDuplicateRebind(_ plan: DuplicateRebindPlan, restore: Bool, revision: UInt64) async throws {
        guard let db = workbench.db, db.library === libHandle, db.library.rev == revision,
              usableAsset(plan.keep), plan.drops.allSatisfy(usableAsset) else {
            throw WorkflowReadFailure(message: ReferenceText.t("restoreMissing"))
        }
        let data = try JSONEncoder().encode(plan)
        let generation = workbench.generation
        let result: ([TaskContext], [StudioProject]) = try await withCheckedThrowingContinuation { continuation in
            WorkspaceStorage.io.async {
                do {
                    guard db.library.rev == revision else { throw CancellationError() }
                    let decoded = try JSONSerialization.jsonObject(with: data)
                    let result = db.library.workflowMutate(op: "workspace.records", payload: [
                        "library": db.libraryID, "rebind": ["plan": decoded, "restore": restore]
                    ])
                    guard result?["status"] as? String == "success" else {
                        throw WorkflowReadFailure(message: ReferenceText.t("rebindFailed"))
                    }
                    let lists = try db.all(TaskContext.self, kind: "list").sorted { $0.date > $1.date }
                    let projects = try db.all(StudioProject.self, kind: "project")
                    continuation.resume(returning: (lists, projects))
                } catch { continuation.resume(throwing: error) }
            }
        }
        guard db.library === libHandle else { throw CancellationError() }
        if generation == workbench.generation {
            workbench.generation &+= 1
            workbench.lists = result.0
            workbench.projects = result.1
        } else {
            workbench.reloadRecords()
        }
        NotificationCenter.default.post(name: WorkspaceStorage.changed, object: workbench, userInfo: ["library": db.libraryID])
    }
}
