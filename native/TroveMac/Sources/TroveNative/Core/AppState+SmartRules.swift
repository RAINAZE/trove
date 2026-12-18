import Foundation

/// These values form both the Rust planner input and the write payload.
struct RuleActions: Encodable, Sendable {
    let extensions: [String]
    let minWidth: Int
    let minStar: Int
    let maxSize: Double
    let conditions: String?
    let folder: String?
    let removals: [String]
    let tags: [String]
    let star: Int?
    let flag: TriageFlag?
    let blocked: Bool

    @MainActor init(_ rule: AutoTriageRule, state: AppState, hidden: Set<String>) {
        extensions = AppState.parseAutoRuleExtensions(rule.extMatch)
        minWidth = rule.minWidth
        minStar = rule.minStar
        maxSize = rule.maxSizeMB
        conditions = rule.conditionsJSON
        let target = rule.targetFolderId
        let blueprint = target.isEmpty ? nil : state.extendedMeta.blueprint(for: target)
        folder = target.isEmpty ? nil : target
        removals = target.isEmpty ? [] : state.extendedMeta.siblingFolderIdsToRemove(whenAdding: target)
        tags = state.canonicalTags(rule.addTags + (blueprint?.autoTags ?? []))
        star = blueprint?.autoStar
        flag = rule.setTriage ?? blueprint?.autoTriage
        let unavailable = !target.isEmpty && (!state.writableFolders.contains { $0.id == target } || hidden.contains(target))
        let physical = state.isInPlaceLibrary && removals.contains { state.summary.folderById[$0]?.isPhysicalFS == true }
        blocked = unavailable || physical || (target.isEmpty && tags.isEmpty && flag == nil)
    }

    var payload: [String: Any] {
        var spec: [String: Any] = [:]
        if let folder { spec["addFolders"] = [folder] }
        if !removals.isEmpty { spec["removeFolders"] = removals }
        if !tags.isEmpty { spec["addTags"] = tags }
        if let star { spec["star"] = star }
        return spec
    }
}

struct RuleDiff: Decodable, Identifiable, Sendable {
    let id: String
    let name: String
    let tags: [String]
    let folder: String?
    let removals: [String]
    let oldStar: Int?
    let oldFlag: TriageFlag?
    let conflict: Bool
    let blocked: Bool
    let risky: Bool
    let changed: Bool
    var canApply: Bool { changed && !blocked }
    var isSafe: Bool { canApply && !risky }

    @MainActor func details(actions: RuleActions, state: AppState) -> String {
        if blocked { return TroveL10n.t("organize.blocked", fallback: "不可执行，请检查目标文件夹、动作或废纸篓状态。") }
        if !changed { return TroveL10n.t("organize.same", fallback: "已一致") }
        var changes = tags.map { "＋ #\($0)" }
        if let folder { changes.append("＋ \(state.summary.folderById[folder]?.name ?? folder)") }
        for other in removals { changes.append("− \(state.summary.folderById[other]?.name ?? other)") }
        if let oldStar, let star = actions.star { changes.append("\(oldStar) ★ → \(star) ★") }
        if let oldFlag, let flag = actions.flag {
            changes.append("\(InspectorTriagePicker.label(for: oldFlag)) → \(InspectorTriagePicker.label(for: flag))")
        }
        if conflict { changes.append(TroveL10n.t("organize.conflict", fallback: "与其他规则冲突")) }
        return changes.joined(separator: "  ·  ")
    }
}

struct RulePreview: Identifiable, Sendable {
    let id = UUID()
    let lib: TroveLibraryHandle
    let revision: UInt64
    let metadataRevision: UInt64
    let vaultRevision: UInt64
    let rule: AutoTriageRule
    let actions: RuleActions
    let rows: [RuleDiff]
    let receipt: TaskReceipt?
    var safeIDs: Set<String> { Set(rows.lazy.filter(\.isSafe).map(\.id)) }
}

private struct RuleRequest: Encodable, Sendable {
    let revision: UInt64
    let rules: [RuleActions]
    let hidden: Set<String>
    let flags: [String: Int]?
    var ids: [String]?
    var indices: [UInt32]?

    // A query handle retains its ordered index array. Read the array off the main thread.
    func evaluate(lib: TroveLibraryHandle, query: TroveQueryHandle?) async throws -> [[RuleDiff]] {
        var request = self
        let total = ids?.count ?? query?.total ?? 0
        var result = Array(repeating: [RuleDiff](), count: rules.count)
        for offset in stride(from: 0, to: total, by: 8192) {
            try Task.checkCancellation()
            let page = offset..<min(offset + 8192, total)
            if let ids {
                request.ids = Array(ids[page])
            } else if let query {
                request.indices = page.compactMap { query.itemIdx(at: $0) }
            }
            let diffs: [[RuleDiff]] = try lib.readWorkflow("organize_rules", payload: request)
            for i in diffs.indices { result[i].append(contentsOf: diffs[i]) }
        }
        return result
    }
}

extension AppState {
    func previewRules(
        _ rules: [AutoTriageRule], itemIDs: [String]? = nil, receipt: TaskReceipt? = nil
    ) async throws -> [RulePreview] {
        guard let lib = libHandle else { throw WorkflowReadFailure(message: nil) }
        let query = queryHandle
        let revision = lib.rev
        let metadataRevision = extendedMeta.revision
        let vaultRevision = privacyVault.stateRevision
        let hidden = privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        let actions = rules.map { RuleActions($0, state: self, hidden: hidden) }
        let request = RuleRequest(
            revision: revision, rules: actions, hidden: hidden,
            flags: libraryKind == .eagleLegacy ? extendedMeta.allTriageFlagsRaw : nil,
            ids: itemIDs.map { OrderedAssetSet($0).ids }
        )
        let plans = try await request.evaluate(lib: lib, query: query)
        try Task.checkCancellation()
        guard lib === libHandle, revision == lib.rev, metadataRevision == extendedMeta.revision,
              vaultRevision == privacyVault.stateRevision, itemIDs != nil || query === queryHandle else {
            throw WorkflowReadFailure(message: "selection_changed")
        }
        return rules.indices.map { idx in
            RulePreview(
                lib: lib, revision: revision, metadataRevision: metadataRevision, vaultRevision: vaultRevision,
                rule: rules[idx], actions: actions[idx], rows: plans[idx], receipt: receipt
            )
        }
    }

    func applyAutomaticRules(_ rules: [AutoTriageRule], itemIDs: [String]) async {
        guard let lib = libHandle else { return }
        do {
            // Re-evaluate after a previous rule writes. All trigger rules participate in
            // conflict detection, including actions that match but are already satisfied.
            var plans = try await previewRules(rules, itemIDs: itemIDs)
            var review = 0
            for i in plans.indices {
                if plans[i].revision != lib.rev || plans[i].metadataRevision != extendedMeta.revision {
                    plans = try await previewRules(rules, itemIDs: itemIDs)
                }
                let plan = plans[i]
                guard !plan.rows.isEmpty else { continue }
                let outcome = await commitRule(plan, selected: plan.safeIDs, automatic: true)
                guard lib === libHandle else { return }
                review += plan.rows.filter { ($0.risky && $0.canApply) || $0.blocked }.count
                if let error = outcome.errorMessage { showToast(error, severity: .warning) }
            }
            if review > 0 {
                showToast(TroveL10n.f("organize.waiting", fallback: "规则中有 %lld 项修改需要确认，请在智能规则中查看。", review))
            }
        } catch {
            if lib === libHandle { showToast(error.localizedDescription, severity: .warning) }
        }
    }

    func commitRule(
        _ plan: RulePreview, selected: Set<String>, automatic: Bool = false
    ) async -> (matched: Int, succeeded: Bool, errorMessage: String?) {
        let stale = TroveL10n.t("organize.changed", fallback: "素材已变化，请刷新后重试。")
        guard plan.lib === libHandle, plan.lib.rev == plan.revision,
              plan.metadataRevision == extendedMeta.revision, plan.vaultRevision == privacyVault.stateRevision
        else { return (0, false, stale) }
        guard isWritable else { return (0, false, readOnlyReasonMessage) }
        let ids = plan.rows.filter { $0.canApply && selected.contains($0.id) && (!automatic || $0.isSafe) }.map(\.id)
        let action = plan.actions
        let fallback = TroveL10n.f("batchops.s2.rule.apply_failed", fallback: "应用规则「%@」写入失败", plan.rule.name)
        var completed = Set<String>()
        var failure: String?
        if !ids.isEmpty {
            let spec = itemUpdatePayload(action.payload, triage: action.flag)
            if spec.isEmpty, let flag = action.flag {
                // Eagle stores triage separately outside of the library.
                if extendedMeta.setTriage(flag, for: ids) { completed = Set(ids) } else { failure = fallback }
                recomputeInboxCount()
                runQueryAndLayout()
            } else {
                let outcome = await runSerializedWriteAsync(refreshQuery: action.flag == nil) { handle, journal in
                    guard handle.rev == plan.revision else { return ["status": "error", "message": stale] }
                    return handle.updateItems(ids: ids, spec: spec, journalDir: journal)
                }
                guard plan.lib === libHandle else { return (0, false, stale) }
                if let outcome, outcome.ok {
                    let data = FFIJSON.unwrapData(outcome.response ?? [:])
                    completed = Set((data["ids"] as? [String]) ?? [])
                    if let flag = action.flag {
                        if libraryKind == .eagleLegacy {
                            if extendedMeta.setTriage(flag, for: ids) { completed = Set(ids) } else { failure = fallback }
                        } else {
                            _ = reflectItemUpdate(outcome.response, submitted: ids, triage: flag)
                        }
                        recomputeInboxCount()
                        runQueryAndLayout()
                    }
                    if completed.count < ids.count { failure = failure ?? fallback }
                } else {
                    failure = outcome?.errorMessage ?? fallback
                }
            }
        }

        var receipt = plan.receipt ?? TaskReceipt(
            libraryID: workbench.libraryID, kind: .rule, title: plan.rule.name,
            entries: [], context: try? JSONEncoder().encode(plan.rule)
        )
        let attempted = Set(ids)
        let entries = plan.rows.map { row -> TaskEntry in
            let status: TaskEntry.Status
            if row.blocked { status = .failed }
            else if completed.contains(row.id) { status = .success }
            else if attempted.contains(row.id) { status = .failed }
            else if automatic && row.risky && row.changed { status = .needsReview }
            else { status = .skipped }
            let detail = row.details(actions: action, state: self)
            return TaskEntry(assetID: row.id, title: row.name, status: status,
                             detail: status == .failed ? (failure ?? detail) : detail)
        }
        if plan.receipt != nil {
            let replacements = Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
                entry.assetID.map { ($0, entry) }
            })
            for i in receipt.entries.indices where receipt.entries[i].status.requiresAttention {
                let saved = receipt.entries[i]
                if let id = saved.assetID, var updated = replacements[id] {
                    updated.id = saved.id
                    receipt.entries[i] = updated
                } else {
                    receipt.entries[i].status = .skipped
                    receipt.entries[i].detail = TroveL10n.t("organize.no_longer", fallback: "素材已不匹配、锁定或不可用。")
                }
            }
        } else {
            receipt.entries = entries
        }
        receipt.date = Date()
        workbench.record(receipt)
        return (completed.count, failure == nil, failure)
    }
}
