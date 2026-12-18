import SwiftUI

struct DuplicateRebindSheet: Identifiable {
    var id = UUID()
    let plan: DuplicateRebindPlan?
    let revision: UInt64
}

struct DuplicateRebindView: View {
    let state: AppState
    let request: DuplicateRebindSheet
    let refresh: () -> Void
    @ObservedObject private var vault = PrivacyVaultController.shared
    @Environment(\.dismiss) private var dismiss
    @ViewState private var history = [DuplicateRebindPlan]()
    @ViewState private var failure = ""
    @ViewState private var working = false
    private var restore: Bool { request.plan == nil }
    private func t(_ key: String) -> String { ReferenceText.t(key) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(t(restore ? "restore" : "remap")).font(.title3.bold())
            Text(t(restore ? "restoreHint" : "remapHint")).foregroundStyle(.secondary)
            if restore && history.isEmpty && failure.isEmpty { Text(t("noHistory")) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(request.plan.map { [$0] } ?? history) { plan in
                        VStack(alignment: .leading, spacing: 7) {
                            Text(t("primary") + " " + title(plan.keep)).font(.headline)
                            Text(plan.drops.sorted().map(title).joined(separator: " · ")).lineLimit(3)
                            ForEach(plan.targets.indices, id: \.self) { i in
                                let target = plan.targets[i]
                                let affected = target.before.filter { plan.drops.contains($0) }.count
                                Label(target.name + " · \(affected)", systemImage: target.kind == "list" ? "list.bullet" : "folder")
                            }
                            Button(t(restore ? "restoreOne" : "confirmRemap")) { apply(plan) }
                                .disabled(working)
                        }
                        Divider()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button(t("close")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
            }
        }.padding(22).frame(width: 520, height: 400)
        .task {
            if restore {
                do { history = try await state.rebindHistory() }
                catch { failure = error.localizedDescription }
            }
        }
        .troveOnChange(of: vault.stateRevision) { _, _ in dismiss() }
    }

    private func title(_ id: String) -> String {
        guard let index = state.itemIndex(forItemId: id), !state.isItemHiddenInLockedVault(itemIdx: index),
              let item = state.libHandle?.itemBrief(itemIdx: index) else { return t("missing") }
        return item.name + "." + item.ext + " · " + String(id.prefix(8))
    }

    private func apply(_ plan: DuplicateRebindPlan) {
        working = true
        Task { @MainActor in
            defer { working = false }
            do {
                try await state.commitDuplicateRebind(plan, restore: restore, revision: request.revision)
                dismiss()
                refresh()
            } catch { failure = error.localizedDescription }
        }
    }
}
