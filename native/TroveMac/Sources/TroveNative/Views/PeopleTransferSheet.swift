import SwiftUI

struct PeopleTransferSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject var engine: FaceRecognitionEngine
    @Environment(\.dismiss) private var dismiss
    @ViewState private var plan: FaceModelTransfer?
    @ViewState private var selected = Set<String>()
    @ViewState private var queries = Set<String>()
    @ViewState private var ignored = Set<Int>()
    @ViewState private var loading = true
    @ViewState private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(PeopleText.t("transfer.open")).font(.headline)
            Text(PeopleText.t("transfer.hint")).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if loading {
                ProgressView().controlSize(.small)
            } else if let plan, (!plan.candidates.isEmpty || !plan.unresolved.isEmpty || !plan.ignored.isEmpty),
                      plan.revision == engine.catalogRevision, plan.vault == appState.privacyVault.stateRevision,
                      !appState.visiblePeopleCatalog.locked {
                Text((AIModelManager.spec(for: plan.sourceModel)?.displayName ?? plan.sourceModel)
                     + " → " + appState.aiModels.activeFaceSpec.displayName).font(.callout.weight(.medium))
                List(plan.candidates) { choice in
                    if let person = appState.visiblePeopleCatalog.byID[choice.id] {
                        Toggle(isOn: Binding(get: { selected.contains(choice.id) }, set: { enabled in
                            if enabled { selected.insert(choice.id) } else { selected.remove(choice.id) }
                        })) {
                            HStack {
                                PersonAvatarView(path: plan.sourceCrops.appendingPathComponent("\(choice.sample).jpg").path,
                                                 size: 42, reloadToken: choice.sample)
                                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                                PersonAvatarView(path: appState.peopleCover(person.id), size: 42, reloadToken: person.cover)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(choice.old.displayLabel + " → " + person.displayLabel).lineLimit(1)
                                    Text(TroveL10n.f("people.transfer.pins", fallback: "可沿用 %d 条人工归属", choice.rows.count))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }.toggleStyle(.checkbox)
                    }
                }.frame(height: plan.candidates.isEmpty ? 0 : 184)
                if !plan.ignored.isEmpty {
                    ignoredMatches(plan)
                }
                if !plan.unresolved.isEmpty {
                    DisclosureGroup(AIRecoveryText.t("conflict") + " · \(plan.unresolved.count)") {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(plan.unresolved) { person in
                                    HStack {
                                        Text(person.name).lineLimit(1)
                                        Spacer()
                                        Text(AIRecoveryText.t(person.reason)).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }.frame(maxHeight: 74)
                    }.font(.caption)
                }
                let saved = appState.workbench.queries.filter { $0.rebound(using: plan, selected: selected) != nil }
                if !saved.isEmpty {
                    Text(AIRecoveryText.t("rebind")).font(.caption).foregroundStyle(.secondary)
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(saved) { query in
                                Toggle(query.name, isOn: Binding(get: { queries.contains(query.id) }, set: { enabled in
                                    if enabled { queries.insert(query.id) } else { queries.remove(query.id) }
                                })).toggleStyle(.checkbox)
                            }
                        }
                    }.frame(maxHeight: 76)
                }
            } else {
                Text(error ?? PeopleText.t("transfer.empty")).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(PeopleText.t("transfer.apply")) {
                    guard let plan else { return }
                    engine.applyTransfer(plan, selected: selected, queries: queries, ignored: ignored, appState: appState)
                    dismiss()
                }.disabled((selected.isEmpty && ignored.isEmpty) || engine.isScanning ||
                            plan?.revision != engine.catalogRevision || plan?.vault != appState.privacyVault.stateRevision)
            }
        }
        .padding(20).frame(width: 450)
        .task {
            defer { loading = false }
            do { plan = try await engine.prepareTransfer(appState) }
            catch { self.error = error.localizedDescription }
        }
    }

    @ViewBuilder private func ignoredMatches(_ plan: FaceModelTransfer) -> some View {
        DisclosureGroup(AIRecoveryText.t("ignored") + " · \(ignored.count)/\(plan.ignored.count)") {
            ScrollView(.horizontal, showsIndicators: true) {
                LazyHStack {
                    ForEach(plan.ignored, id: \.self) { row in
                        let path = engine.editingDirectory?.appendingPathComponent("face_crops/\(row).jpg").path
                        Toggle(isOn: Binding(get: { ignored.contains(row) }, set: { enabled in
                            if enabled { ignored.insert(row) } else { ignored.remove(row) }
                        })) {
                            PersonAvatarView(path: path, size: 48, reloadToken: row)
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityLabel(AIRecoveryText.t("ignored") + " \(row + 1)")
                    }
                }
            }.frame(height: 62)
        }.font(.caption)
    }
}
