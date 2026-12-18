import SwiftUI

struct DeliveryBoardTraceView: View {
    @ObservedObject var app: AppState
    @ObservedObject private var vault = PrivacyVaultController.shared
    let version: DeliveryVersion
    let versions: [DeliveryVersion]
    let row: DeliveryChange
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let linked = app.workbench.projects.first { $0.id == version.projectID }?.boards ?? []
        let boards = app.extendedMeta.doc.moodboards.filter { linked.contains($0.id) }
        let chain = DeliveryTraceStep.chain(version: version, asset: row.id, versions: versions)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(DeliveryText.t("trace")).font(.title3.bold())
                Spacer()
                Button(ReferenceText.t("close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if !vault.isPrivacyShieldActive, app.usableAsset(row.id) {
                Text(row.name ?? "").font(.headline).lineLimit(1).truncationMode(.middle)
                List(chain) { step in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(String(format: "#%03d", step.item.sequence)).font(.body.monospacedDigit())
                            Text(step.version.label).lineLimit(1)
                            Spacer()
                            Text(DeliveryText.t(step.item.status.rawValue)).foregroundStyle(.secondary)
                        }
                        let matches = boards.filter { step.item.boardIDs?.contains($0.id) == true }
                        if matches.isEmpty { Text(DeliveryText.t("noBoards")).font(.caption).foregroundStyle(.secondary) }
                        ForEach(matches) { board in
                            let visible = MoodboardNodeCacheBuilder.sortedVisibleNodes(for: board, appState: app)
                            let assets = visible.filter { $0.itemId == row.id }
                            let sections = visible.filter { frame in
                                frame.kind == .frame && !frame.title.isEmpty &&
                                assets.contains { MoodboardLayout.includes(frame, $0) }
                            }.map(\.title)
                            if assets.isEmpty {
                                Text(DeliveryText.t("moved")).font(.caption).foregroundStyle(.secondary)
                            } else {
                                Button {
                                    dismiss()
                                    app.openFloatingMoodboard(boardId: board.id)
                                } label: {
                                    Label(([board.name] + sections).joined(separator: " · "), systemImage: "rectangle.3.group")
                                        .lineLimit(1).truncationMode(.middle)
                                }.buttonStyle(.link)
                            }
                        }
                    }.padding(.vertical, 4)
                }
            }
        }
        .padding(18)
        .frame(width: 550, height: 390)
        .troveOnChange(of: vault.stateRevision) { _, _ in dismiss() }
        .troveOnChange(of: app.libraryPath) { _, _ in dismiss() }
    }
}

struct BoardDeliveryHistory: View {
    @ObservedObject var app: AppState
    let boardID: String
    let ids: [String]
    let highlight: (Set<String>) -> Void
    @ViewState private var expanded = false
    @ViewState private var history: [BoardDeliveryUse]?
    @ViewState private var failed = false

    var body: some View {
        DisclosureGroup(DeliveryText.t("trace"), isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if let history {
                        if history.isEmpty {
                            Text(DeliveryText.t("noUses")).font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(history) { use in
                            Button {
                                highlight(use.assets)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(use.title).lineLimit(1).truncationMode(.middle)
                                    Text("\(DeliveryText.t("delivered")) \(use.assets.count - use.retained) · \(DeliveryText.t("retained")) \(use.retained)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }.buttonStyle(.link).help(DeliveryText.t("selectRefs"))
                        }
                    } else if failed {
                        Text(DeliveryText.t("changed")).font(.caption).foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .task(id: ids) { await reload() }
            }
        }
    }

    private func reload() async {
        history = nil
        failed = false
        guard let db = app.workRecordDB else { failed = true; return }
        let projects = Set(app.workbench.projects.filter { $0.boards.contains(boardID) }.map(\.id))
        guard !projects.isEmpty, !ids.isEmpty else { history = []; return }
        let scope = DeliveryManifest.Sources(app, lib: db.library)
        do {
            let visible = try app.visibleDeliveryIDs(Set(ids), library: db.library)
            let result = try await Task.detached(priority: .userInitiated) { [boardID] in
                BoardDeliveryUse.matches(versions: try DeliveryVersion.load(db), projects: projects,
                                         board: boardID, visible: visible)
            }.value
            guard !Task.isCancelled else { return }
            guard scope.isCurrent(in: app, lib: db.library), !app.privacyVault.isPrivacyShieldActive
            else { failed = true; return }
            history = result
        } catch { if !Task.isCancelled { failed = true } }
    }
}
