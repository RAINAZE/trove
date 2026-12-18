import SwiftUI

struct RuleReviewTarget: Identifiable {
    let id = UUID()
    let rule: AutoTriageRule
    var receipt: TaskReceipt? = nil

    var itemIDs: [String]? {
        receipt?.entries.filter { $0.status.requiresAttention }.compactMap(\.assetID)
    }
}

struct RuleReviewSheet: View {
    @ObservedObject var appState: AppState
    let target: RuleReviewTarget
    let feedback: (String, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @ViewState private var preview: RulePreview?
    @ViewState private var selected = Set<String>()
    @ViewState private var query = ""
    @ViewState private var scope = 0
    @ViewState private var working = false
    @ViewState private var error: String?
    @ViewState private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading) {
                    Text(target.rule.name).font(.headline)
                    Text(target.receipt == nil
                         ? TroveL10n.t("organize.manual", fallback: "当前视图试运行 · 仅勾选的素材会写入，风险项默认不勾选。")
                         : TroveL10n.t("organize.pending_scope", fallback: "仅重新核对上次待处理的素材。应用后，未勾选的修改将跳过。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(TroveL10n.t("organize.rerun", fallback: "重新试运行")) { revision += 1 }
                    .disabled(working)
            }
            if let error { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            if let plan = preview {
                content(plan)
            } else {
                Spacer()
                if error == nil { ProgressView().frame(maxWidth: .infinity) }
                Spacer()
            }
            Divider()
            HStack {
                if !appState.isWritable { Text(appState.readOnlyReasonMessage).font(.caption).foregroundStyle(.orange) }
                if let receipt = target.receipt {
                    Button(TroveL10n.t("organize.dismiss_review", fallback: "跳过待处理项")) {
                        var resolved = receipt
                        for i in resolved.entries.indices where resolved.entries[i].status.requiresAttention {
                            resolved.entries[i].status = .skipped
                        }
                        appState.workbench.record(resolved)
                        dismiss()
                    }
                    .disabled(working)
                }
                Spacer()
                Button(TroveL10n.t("organize.cancel", fallback: "取消")) { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(working)
                Button(TroveL10n.f("organize.approve_rule", fallback: "应用勾选的 %lld 项", selected.count)) {
                    guard let plan = preview else { return }
                    working = true
                    appState.libraryOps.runSmartRule(plan, selected: selected, appState: appState) { outcome in
                        working = false
                        if let failure = outcome.errorMessage {
                            error = failure
                        } else {
                            let text = TroveL10n.f("batchops.s2.rule.processed", fallback: "规则「%@」已处理 %lld 项素材", target.rule.name, outcome.matched)
                            feedback(text, false)
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(working || !appState.isWritable || selected.isEmpty || preview == nil)
            }
        }
        .frame(width: 654, height: 478)
        .padding(20)
        .interactiveDismissDisabled(working)
        .task(id: revision) {
            error = nil
            preview = nil
            selected = []
            do {
                let result = try await appState.previewRules([target.rule], itemIDs: target.itemIDs, receipt: target.receipt)
                preview = result.first
                if target.receipt == nil { selected = preview?.safeIDs ?? [] }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .troveOnChange(of: appState.privacyVault.stateRevision) { _, _ in revision += 1 }
    }

    private func content(_ plan: RulePreview) -> some View {
        let risk = plan.rows.filter { $0.canApply && $0.risky }.count
        let same = plan.rows.filter { !$0.changed && !$0.blocked }.count
        let blocked = plan.rows.filter(\.blocked).count
        let unavailable = (target.itemIDs?.count ?? plan.rows.count) - plan.rows.count
        let visible = plan.rows.filter { row in
            if scope == 1 && !row.isSafe { return false }
            if scope == 2 && (!row.risky || !row.canApply) { return false }
            if scope == 3 && row.canApply { return false }
            return query.isEmpty || row.name.localizedCaseInsensitiveContains(query)
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text(TroveL10n.f("organize.counts", fallback: "命中 %1$lld · 可直接应用 %2$lld · 需确认 %3$lld · 已一致 %4$lld · 不可执行 %5$lld",
                             plan.rows.count, plan.rows.count - same - blocked - risk, risk, same, blocked))
                .font(.callout.monospacedDigit())
            if unavailable > 0 {
                Text(TroveL10n.f("organize.unavailable", fallback: "%lld 项已不匹配、锁定或不可用，将跳过。", unavailable))
                    .foregroundStyle(.orange).font(.caption)
            }
            HStack {
                Picker("", selection: $scope) {
                    Text(TroveL10n.t("organize.all", fallback: "全部")).tag(0)
                    Text(TroveL10n.t("organize.safe", fallback: "可直接应用")).tag(1)
                    Text(TroveL10n.t("organize.risk", fallback: "需确认")).tag(2)
                    Text(TroveL10n.t("organize.no_write", fallback: "不写入")).tag(3)
                }.pickerStyle(.segmented).labelsHidden()
                TextField(TroveL10n.t("organize.find", fallback: "查找素材"), text: $query).textFieldStyle(.roundedBorder)
            }
            List(visible) { row in
                Toggle(isOn: Binding(get: { selected.contains(row.id) }, set: { enabled in
                    if enabled { selected.insert(row.id) } else { selected.remove(row.id) }
                })) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(row.name).lineLimit(1)
                            if row.risky && row.canApply {
                                Text(TroveL10n.t("organize.risk", fallback: "需确认")).font(.caption).foregroundStyle(.orange)
                            }
                        }
                        Text(row.details(actions: plan.actions, state: appState)).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                .toggleStyle(.checkbox).disabled(!row.canApply || working || !appState.isWritable)
            }
            HStack {
                Button(TroveL10n.t("organize.select_visible", fallback: "勾选列表可执行项")) {
                    selected.formUnion(visible.filter(\.canApply).map(\.id))
                }
                Button(TroveL10n.t("organize.unselect", fallback: "取消所有勾选")) { selected = [] }
                Spacer()
                Button(TroveL10n.t("organize.save_list", fallback: "将列表保存为工作清单")) {
                    _ = appState.workbench.addList(name: plan.rule.name, ids: visible.map(\.id))
                }.disabled(visible.isEmpty)
            }
            .controlSize(.small).disabled(working)
        }
    }
}
