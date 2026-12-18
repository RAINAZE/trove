import SwiftUI

struct IgnoredDuplicateGroups: View {
    @ObservedObject var appState: AppState
    let signatures: Set<String>
    let restore: (String) -> Void
    let restoreAll: () -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var search = ""

    private struct Group: Identifiable {
        let id: String
        let names: [String]
        let searchable: String
    }

    private var matches: [Group] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return signatures.sorted().compactMap { signature in
            var names: [String] = []
            var visibleIDs: [String] = []
            for token in signature.split(separator: "|") {
                let id = String(token)
                guard let idx = appState.itemIndex(forItemId: id), !appState.isItemHiddenInLockedVault(itemIdx: idx),
                      let item = appState.libHandle?.itemBrief(itemIdx: idx) else {
                    names.append(TroveL10n.t("delivery.maint.unknownItem", fallback: "素材不可用"))
                    continue
                }
                names.append(item.name)
                visibleIDs.append(id)
            }
            let text = (names + visibleIDs).joined(separator: " ")
            guard query.isEmpty || text.localizedCaseInsensitiveContains(query) else { return nil }
            return Group(id: signature, names: names, searchable: text)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(TroveL10n.f("delivery.maint.ignored", fallback: "已忽略的组 (%d)", signatures.count)).font(.title2.bold())
            TextField(TroveL10n.t("delivery.maint.search", fallback: "搜索素材名称或标识"), text: $search).textFieldStyle(.roundedBorder)
            List(matches) { group in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(group.names.joined(separator: " · ")).lineLimit(3).help(group.searchable)
                        Text(TroveL10n.f("delivery.maint.group", fallback: "%d 个素材", group.names.count)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(TroveL10n.t("delivery.maint.restore", fallback: "恢复此组")) { restore(group.id) }.buttonStyle(.bordered)
                }.padding(.vertical, 5)
            }
            HStack {
                Button(TroveL10n.t("delivery.maint.restoreAll", fallback: "恢复全部忽略组")) { restoreAll() }.disabled(signatures.isEmpty)
                Spacer()
                Button(TroveL10n.t("common.done", fallback: "完成")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(18).frame(width: 550, height: 405)
    }
}
