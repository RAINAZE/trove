import SwiftUI

struct MissingRelinkReview: View {
    @ObservedObject var appState: AppState
    let root: URL
    @Environment(\.dismiss) private var dismiss
    @ViewState private var sourceID = ""
    @ViewState private var plan: MissingRelinkPlan?
    @ViewState private var selected: [String: MissingRelinkPlan.Candidate] = [:]
    @ViewState private var oldFolder: String?
    @ViewState private var status: MissingRelinkPlan.Status?
    @ViewState private var working = false
    @ViewState private var results: [String: MissingRelinkResult] = [:]

    private var visible: [MissingRelinkPlan.Row] {
        (plan?.rows ?? []).filter { row in
            (oldFolder == nil || oldFolder == row.folder) && (status == nil || row.status == status)
                && !appState.isItemHiddenInLockedVault(itemId: row.id)
        }
    }
    private var selections: [(String, MissingRelinkPlan.Candidate)] {
        visible.compactMap { row in selected[row.id].map { (row.id, $0) } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(TroveL10n.t("delivery.maint.results", fallback: "重连候选")).font(.title2.bold())
            Text(TroveL10n.t("delivery.maint.review", fallback: "检查原位置和候选文件。信息不符或有多个候选时须逐项指定。")).foregroundStyle(.secondary)
            if let plan {
                HStack {
                    Picker(TroveL10n.t("delivery.maint.path", fallback: "原位置"), selection: $oldFolder) {
                        Text(TroveL10n.t("delivery.maint.allFolders", fallback: "全部原目录")).tag(String?.none)
                        ForEach(Set(plan.rows.map(\.folder)).sorted(), id: \.self) { folder in
                            Text(folder).lineLimit(1).truncationMode(.middle).tag(Optional(folder))
                        }
                    }.labelsHidden()
                    Picker(TroveL10n.t("delivery.maint.details", fallback: "依据"), selection: $status) {
                        Text(TroveL10n.t("delivery.maint.allStatus", fallback: "全部状态")).tag(MissingRelinkPlan.Status?.none)
                        ForEach(MissingRelinkPlan.Status.allCases, id: \.self) { value in
                            Text("\(value.label) (\(plan.rows.filter { $0.status == value }.count))").tag(Optional(value))
                        }
                    }.labelsHidden().frame(width: 170)
                }
                Button(TroveL10n.t("delivery.maint.onlyVisible", fallback: "仅选择当前分组中的明确匹配")) {
                    for row in visible where results[row.id]?.succeeded != true { selected[row.id] = row.suggested }
                }.controlSize(.small)
                List(visible) { row in reviewRow(row) }
            } else {
                ProgressView(TroveL10n.t("delivery.maint.pending", fallback: "扫描候选中…")).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Button(TroveL10n.t("common.done", fallback: "完成")) { dismiss() }.keyboardShortcut(.cancelAction)
                if working { ProgressView().controlSize(.small) }
                if !results.isEmpty {
                    let succeeded = results.values.filter(\.succeeded).count
                    Text(TroveL10n.f("delivery.maint.complete", fallback: "已重连 %d 项，未成功 %d 项", succeeded, results.count - succeeded)).font(.caption)
                }
                Spacer()
                Button(TroveL10n.f("delivery.maint.apply", fallback: "重连已选 %d 项", selections.count)) { apply() }
                    .buttonStyle(.borderedProminent)
                    .disabled(selections.isEmpty || !appState.isWritable)
            }
        }
        .padding(18).frame(width: 720, height: 540)
        .disabled(working).interactiveDismissDisabled(working)
        .task {
            sourceID = appState.workbench.libraryID
            let entries = await appState.loadMissingItemsAsync()
            let worker = Task.detached(priority: .userInitiated) { MissingRelinkPlan.scan(root: root, entries: entries) }
            let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, sourceID == appState.workbench.libraryID else { return }
            plan = result
        }
    }

    private func reviewRow(_ row: MissingRelinkPlan.Row) -> some View {
        let chosen = selected[row.id]
        let done = results[row.id]?.succeeded == true
        let candidates = row.candidates + (chosen.map { row.candidates.contains($0) ? [] : [$0] } ?? [])
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(row.item.name).font(.headline)
                Text(done ? TroveL10n.t("delivery.maint.updated", fallback: "已重连") : row.status.label).font(.callout)
                    .foregroundStyle(done ? Color.green : Color.secondary)
                Spacer()
                if !done {
                    Button(TroveL10n.t("delivery.maint.findAnother", fallback: "另选文件…")) {
                        guard let url = TroveFilePanel.chooseFile(message: row.item.name, prompt: TroveL10n.t("delivery.maint.select", fallback: "选择文件")) else { return }
                        guard let file = MissingRelinkPlan.Candidate(url) else {
                            appState.showToast(TroveL10n.t("delivery.maint.changed", fallback: "候选文件已更改或不可读，请重新扫描。"), severity: .warning)
                            return
                        }
                        selected[row.id] = file
                    }.controlSize(.small)
                }
            }
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(TroveL10n.t("delivery.maint.path", fallback: "原位置")).font(.caption.bold())
                    Text(row.item.expectedPath).textSelection(.enabled)
                    Text(TroveFormat.bytes(row.item.size)).foregroundStyle(.secondary)
                }.frame(width: 230, alignment: .leading)
                Divider()
                VStack(alignment: .leading, spacing: 7) {
                    if let result = results[row.id] {
                        Text(result.message ?? result.newPath).foregroundStyle(done ? Color.secondary : Color.orange)
                    }
                    if !done {
                        ForEach(candidates) { file in
                            Toggle(isOn: Binding(
                                get: { chosen == file },
                                set: { selected[row.id] = $0 ? file : nil }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(file.url.path).fixedSize(horizontal: false, vertical: true)
                                    Text(file.evidence(for: row)).foregroundStyle(file.matches(row.item) ? Color.secondary : Color.orange)
                                }
                            }
                        }
                    }
                }
            }.font(.caption.monospacedDigit())
        }.padding(.vertical, 6)
    }

    private func apply() {
        guard appState.workbench.libraryID == sourceID else { return }
        let submitted = selections
        working = true
        Task { @MainActor in
            defer { working = false }
            let completed = await appState.commitMissingMatches(submitted)
            guard appState.workbench.libraryID == sourceID else { return }
            for result in completed {
                results[result.itemId] = result
                if result.succeeded { selected.removeValue(forKey: result.itemId) }
            }
            appState.libraryOps.refreshMissingList(appState: appState)
        }
    }
}
