import SwiftUI

struct PeopleSelectionRequest: Identifiable {
    let id = UUID()
    let ids: [String]
    let primary: String
    let model: String
}

/// The resulting filter lives in ActiveFilters, so users can save it from the
/// regular workspace menu, combine it with other filters or remove its chip.
struct PeopleSearchSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject var engine: FaceRecognitionEngine
    let request: PeopleSelectionRequest
    @Environment(\.dismiss) private var dismiss
    @ViewState private var match = PeopleQuery.Match.all
    @ViewState private var count = PeopleQuery.Count.unrestricted
    @ViewState private var included: String?
    @ObservedObject private var privacy = PrivacyVaultController.shared
    @ViewState private var edits: ShootTimeline?
    @ViewState private var editing: ShootEditRequest?
    @ViewState private var loadedVault: UInt64?
    @ViewState private var refresh = 0
    @ViewState private var insights: PersonInsights?
    @ViewState private var error: String?

    private var primary: String { included ?? request.primary }
    private var query: PeopleQuery {
        let ids = match == .except ? [primary] + request.ids.filter { $0 != primary } : request.ids
        return PeopleQuery(model: request.model, ids: ids, match: match, count: count)
    }

    var body: some View {
        let catalog = appState.visiblePeopleCatalog
        let selected = request.ids.compactMap { catalog.byID[$0] }
        VStack(alignment: .leading, spacing: 14) {
            Text(request.ids.count == 1 ? AIRecoveryText.t("timeline") : PeopleText.t("find.title")).font(.headline)
            if selected.count == request.ids.count, request.model == engine.activeModelId {
                HStack {
                    ForEach(selected.prefix(5)) { person in
                        PersonAvatarView(path: appState.peopleCover(person.id), size: 38, reloadToken: person.cover)
                            .help(person.displayLabel)
                    }
                    Text(selected.prefix(3).map(\.displayLabel).joined(separator: " · ")).lineLimit(2)
                    if selected.count > 3 { Text("+\(selected.count - 3)").foregroundStyle(.secondary) }
                }
                if selected.count > 1 {
                    Picker(PeopleText.t("find.match"), selection: $match) {
                        ForEach(PeopleQuery.Match.allCases, id: \.self) { Text($0.label).tag($0) }
                    }.troveTabPicker()
                    if match == .except {
                        Picker(PeopleText.t("find.keep"), selection: Binding(get: { primary }, set: { included = $0 })) {
                            ForEach(selected) { Text($0.displayLabel).tag($0.id) }
                        }
                    }
                }
                Picker(PeopleText.t("find.count"), selection: $count) {
                    ForEach(PeopleQuery.Count.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Text(PeopleText.t("find.hint")).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if selected.count == 1, let person = selected.first {
                    Divider()
                    if let insights, loadedVault == privacy.stateRevision {
                        timeline(insights, catalog: catalog)
                    } else if let error {
                        Text(error).foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Color.clear.frame(height: 0)
                        .task(id: [engine.catalogRevision, privacy.stateRevision, UInt64(refresh)]) {
                            await loadInsights(person)
                        }
                }
            } else {
                Text(PeopleText.t("find.unavailable")).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(PeopleText.t("grid.view_assets")) { appState.findPeople(query) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(query.labels(in: appState) == nil)
            }
        }
        .padding(20).frame(width: 470)
        .sheet(item: $editing) { request in
            ShootEditor(app: appState, request: request) { refresh += 1 }
        }
    }

    @ViewBuilder private func timeline(_ data: PersonInsights, catalog: PeopleCatalog) -> some View {
        let peers = catalog.people.filter { $0.hidden != true && data.peers[$0.displayLabel] != nil }
            .sorted { data.peers[$0.displayLabel, default: 0] > data.peers[$1.displayLabel, default: 0] }
        if !peers.isEmpty {
            Text(PeopleText.t("find.peers")).font(.subheadline.weight(.medium))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(peers.prefix(10)) { peer in
                        Button {
                            appState.findPeople(PeopleQuery(model: request.model, ids: [primary, peer.id], count: count))
                        } label: {
                            VStack(spacing: 4) {
                                PersonAvatarView(path: appState.peopleCover(peer.id), size: 40, reloadToken: peer.cover)
                                Text(peer.displayLabel).lineLimit(1).frame(width: 69)
                                Text("\(data.peers[peer.displayLabel, default: 0])").foregroundStyle(.secondary)
                            }.font(.caption)
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
        if !data.days.isEmpty {
            Text(PeopleText.t("find.dates")).font(.subheadline.weight(.medium))
            let years = Dictionary(grouping: data.days.keys) { String($0.prefix(4)) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(years.keys.sorted(by: >), id: \.self) { year in
                        let days = years[year, default: []].sorted(by: >)
                        let months = Dictionary(grouping: days) { String($0.prefix(7)) }
                        DisclosureGroup {
                            ForEach(months.keys.sorted(by: >), id: \.self) { month in
                                let dates = months[month, default: []]
                                DisclosureGroup {
                                    ForEach(dates, id: \.self) { day in
                                        dayRows(day, data: data)
                                    }
                                } label: {
                                    let number = dates.reduce(0) { $0 + data.days[$1, default: 0] }
                                    Button("\(month)  ·  \(number)") { showDate(month) }
                                }
                            }
                        } label: {
                            Button("\(year)  ·  \(days.reduce(0) { $0 + data.days[$1, default: 0] })") { showDate(year) }
                        }
                    }
                }.padding(.trailing, 10).buttonStyle(.borderless)
            }.frame(height: 196)
            Text(AIRecoveryText.t("grouping")).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func dayRows(_ day: String, data: PersonInsights) -> some View {
        HStack {
            Button("\(day)  ·  \(data.days[day, default: 0])") { showDate(day) }
            Spacer()
            Button(PeopleText.t("find.wholeDay")) {
                appState.findPeople(PeopleQuery(model: request.model, ids: [], shot: day))
            }
        }.padding(.vertical, 2)
        let sessions = data.sessions[day, default: []]
        ForEach(sessions) { shoot in
            HStack {
                let name = edits?.days[day]?.names[String(shoot.start)]
                Button { showDate(shoot.range) } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        if let name { Text(name).lineLimit(1).fontWeight(.medium) }
                        Text("\(shoot.label)  ·  \(shoot.count)")
                    }
                }
                Spacer()
                Button(AIRecoveryText.t("shoot") + " · \(shoot.total)") {
                    appState.findPeople(PeopleQuery(model: request.model, ids: [], shot: shoot.range))
                }
                if let edits {
                    Button {
                        editing = ShootEditRequest(day: day, shoot: shoot, next: sessions.first { $0.start > shoot.end },
                                                   prior: edits, vault: privacy.stateRevision)
                    } label: { Image(systemName: "pencil") }
                    .help(AIRecoveryText.t("editShoot"))
                    .accessibilityLabel(AIRecoveryText.t("editShoot"))
                }
            }.font(.caption).padding(.leading, 8)
        }
    }

    private func showDate(_ date: String) {
        var current = query
        current.shot = date
        appState.findPeople(current)
    }

    @MainActor private func loadInsights(_ person: FacePersonRecord) async {
        guard let lib = appState.libHandle else { return }
        if loadedVault != privacy.stateRevision { insights = nil }
        error = nil
        let visibility = appState.privacyVault.stateRevision
        let revision = engine.catalogRevision
        let db = appState.visiblePeopleCatalog.locked ? nil : appState.workRecordDB
        let input = PersonInsights.Request(revision: lib.rev, person: person.displayLabel, hidden:
            appState.privacyVault.hiddenFolderIds(folderTree: appState.folderTree, libraryKey: appState.currentVaultLibraryKey))
        do {
            let result = try await Task.detached(priority: .userInitiated) { () -> (PersonInsights, ShootTimeline?) in
                let edits = try db.map(ShootTimeline.load)
                var scoped = input
                scoped.rules = edits?.days ?? [:]
                return (try lib.readWorkflow("people_insights", payload: scoped), edits)
            }.value
            guard !Task.isCancelled, appState.libHandle === lib, visibility == appState.privacyVault.stateRevision,
                  revision == engine.catalogRevision else { return }
            edits = result.1
            loadedVault = visibility
            insights = result.0
        } catch {
            if !Task.isCancelled, appState.libHandle === lib, visibility == privacy.stateRevision {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct ShootEditRequest: Identifiable {
    let id = UUID()
    let day: String
    let shoot: PersonInsights.Shoot
    let next: PersonInsights.Shoot?
    let prior: ShootTimeline
    let vault: UInt64
}

private struct ShootEditor: View {
    @ObservedObject var app: AppState
    let request: ShootEditRequest
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var privacy = PrivacyVaultController.shared
    @ViewState private var name = ""
    @ViewState private var splitPosition = 0.0
    @ViewState private var mode = "name"
    @ViewState private var error: String?

    var body: some View {
        let shoot = request.shoot
        VStack(alignment: .leading, spacing: 12) {
            Text(AIRecoveryText.t("editShoot")).font(.headline)
            if request.vault == privacy.stateRevision, request.prior.libraryID == app.workbench.libraryID,
               !app.visiblePeopleCatalog.locked {
                Text(request.day + " · " + shoot.label).foregroundStyle(.secondary)
                Picker(AIRecoveryText.t("editShoot"), selection: $mode) {
                    Text(AIRecoveryText.t("name")).tag("name")
                    if !shoot.cuts.isEmpty { Text(AIRecoveryText.t("split")).tag("split") }
                    if request.next != nil { Text(AIRecoveryText.t("join")).tag("join") }
                    if request.prior.days[request.day] != nil { Text(AIRecoveryText.t("resetDay")).tag("reset") }
                }.pickerStyle(.segmented).labelsHidden()
                switch mode {
                case "split":
                    let instant = shoot.cuts[Int(splitPosition)]
                    let date = Date(timeIntervalSince1970: Double(instant) / 1000)
                    Text(AIRecoveryText.t("cut") + " · " + date.formatted(date: .omitted, time: .standard))
                    if shoot.cuts.count > 1 {
                        Slider(value: $splitPosition, in: 0...Double(shoot.cuts.count - 1), step: 1)
                    }
                case "join":
                    if let next = request.next { Text(AIRecoveryText.t("joinWith") + " · " + next.label) }
                case "reset":
                    Text(AIRecoveryText.t("resetWarning"))
                default:
                    TextField(AIRecoveryText.t("name"), text: $name)
                }
                Text(AIRecoveryText.t("shared")).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let error { Text(error).foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button(TroveL10n.t("common.cancel", fallback: "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(TroveL10n.t("common.save", fallback: "保存")) { save() }.keyboardShortcut(.defaultAction)
                }
            } else {
                Button(TroveL10n.t("common.cancel", fallback: "取消")) { dismiss() }
            }
        }.padding(18).frame(width: 380)
        .onAppear { name = request.prior.days[request.day]?.names[String(shoot.start)] ?? "" }
    }

    private func save() {
        guard let db = app.workRecordDB, db.libraryID == request.prior.libraryID,
              request.vault == privacy.stateRevision, !app.visiblePeopleCatalog.locked else { return }
        do {
            var value = try ShootTimeline.load(db)
            let day = request.day
            guard value.days[day] == request.prior.days[day] else {
                error = PeopleText.t("edit.stale")
                return
            }
            var rules = value.days[day] ?? ShootTimeline.Day()
            switch mode {
            case "join":
                if let next = request.next { rules.join(request.shoot, next) }
            case "split":
                rules.splits.insert(request.shoot.cuts[Int(splitPosition)])
            case "reset":
                rules = ShootTimeline.Day()
            default:
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                rules.names[String(request.shoot.start)] = trimmed.isEmpty ? nil : trimmed
            }
            value.days[day] = rules == ShootTimeline.Day() ? nil : rules
            try db.save(value, kind: "shoots", id: "timeline")
            saved()
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
