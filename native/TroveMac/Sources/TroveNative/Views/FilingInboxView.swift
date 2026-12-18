import SwiftUI

struct FilingInboxView: View {
    let app: AppState
    @ObservedObject var store: WorkspaceTaskStore
    @ObservedObject private var vault = PrivacyVaultController.shared
    private enum Issue: String, CaseIterable { case inbox, untagged, duplicates, people, indexing }
    @ViewState private var issue = Issue.inbox
    private var tagsOnly: Bool { issue == .untagged }
    @ViewState private var mode: FilingGroupMode = .batch
    @ViewState private var page = 0
    @ViewState private var plan: FilingPlan?
    @ViewState private var proposed: FilingPlan.Card?
    @ViewState private var included = Set<String>()
    @ViewState private var planLibrary = ""
    @ViewState private var planVault: UInt64 = 0
    @ViewState private var planCatalog: UInt64 = 0
    @ViewState private var target = ""
    @ViewState private var tags = ""
    @ViewState private var problem = ""
    @ViewState private var working = false
    @ViewState private var reload = 0
    @ViewState private var revision: UInt64 = 0
    @ViewState private var filed = 0
    @ViewState private var skipped = 0
    private func t(_ key: String) -> String { FilingText.t(key) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker(t("reason"), selection: $issue) {
                ForEach(Issue.allCases, id: \.self) { option in Text(t(option.rawValue)).tag(option) }
            }.pickerStyle(.menu).disabled(working)
            switch issue {
            case .inbox, .untagged: filing
            case .duplicates: InboxDuplicateEvidence(app: app, controller: app.duplicateController)
            case .people: InboxPeopleEvidence(app: app, engine: app.faceEngine)
            case .indexing: InboxIndexEvidence(app: app, semantic: app.semanticEngine, faces: app.faceEngine)
            }
        }
        .troveOnChange(of: issue) { _, _ in
            page = 0
            filed = 0
            skipped = 0
        }
        .id(vault.stateRevision)
    }

    private var filing: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Picker(t("group"), selection: $mode) {
                    ForEach(FilingGroupMode.allCases, id: \.self) { value in
                        Text(t(value.rawValue)).tag(value)
                    }
                }.labelsHidden().pickerStyle(.segmented)
                Button { refresh() } label: { Image(systemName: "arrow.clockwise") }.help(t("reload"))
            }.disabled(working)
            Text(t(tagsOnly ? "tagReason" : "why")).font(.caption).foregroundStyle(.secondary)
            if !problem.isEmpty { Text(problem).font(.caption).foregroundStyle(.red) }
            if let plan, planIsCurrent {
                HStack {
                    Text(t("pending") + " \(plan.total) · " + t("suggested") + " \(plan.suggested)")
                    Spacer()
                    if plan.pages > 1 {
                        Button { page -= 1 } label: { Image(systemName: "chevron.left") }.disabled(page == 0)
                        Text("\(page + 1) / \(plan.pages)").monospacedDigit()
                        Button { page += 1 } label: { Image(systemName: "chevron.right") }.disabled(page + 1 >= plan.pages)
                    }
                }.font(.caption)
                if plan.groups.isEmpty {
                    Text(t("empty")).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(plan.groups) { card in row(card) }
                        }.padding(.trailing, 8)
                    }.disabled(working)
                }
            } else {
                if problem.isEmpty { ProgressView().controlSize(.small) }
                Spacer()
            }
            if working { ProgressView().controlSize(.small) }
            if filed + skipped > 0 {
                Text(t(tagsOnly ? "tagSummary" : "summary") + " \(filed) · " + t(tagsOnly ? "noTags" : "skipped") + " \(skipped)")
                    .font(.callout.weight(.medium))
            }
        }
        .task(id: "\(store.libraryID)|\(issue.rawValue)|\(mode.rawValue)|\(page)|\(vault.stateRevision)|\(vault.isPrivacyShieldActive)|\(reload)") {
            proposed = nil
            plan = nil
            problem = ""
            do {
                let result = try await app.filingPlan(mode: mode, page: page, untagged: tagsOnly)
                if page >= result.pages { page = max(0, result.pages - 1) }
                revision = app.libHandle?.rev ?? 0
                planLibrary = store.libraryID
                planVault = vault.stateRevision
                planCatalog = app.faceEngine.catalogRevision
                plan = result
            } catch is CancellationError {
                if !Task.isCancelled { problem = t("stale") }
            } catch { problem = error.localizedDescription }
        }
        .onReceive(app.faceEngine.$catalogRevision) { revision in
            guard plan != nil, revision != planCatalog else { return }
            proposed = nil
            plan = nil
            refresh()
        }
        .troveOnChange(of: mode) { _, _ in page = 0 }
        .sheet(item: $proposed) { card in confirmation(card) }
    }

    private func refresh() { reload += 1 }

    private var planIsCurrent: Bool {
        planLibrary == store.libraryID && planVault == vault.stateRevision &&
        !vault.isPrivacyShieldActive && planCatalog == app.faceEngine.catalogRevision
    }

    private func heading(_ card: FilingPlan.Card) -> String {
        var labels: [String] = []
        if let id = card.batch, let receipt = store.receipts.first(where: { $0.id == id }) {
            labels.append(receipt.title)
            labels.append(receipt.date.formatted(date: .abbreviated, time: .shortened))
        } else if let date = card.date {
            labels.append(t(mode == .time ? "taken" : "byDate") + " " + Date(timeIntervalSince1970: Double(date) / 1000).formatted(date: .abbreviated, time: .omitted))
        }
        if let color = card.color { labels.append(t(color)) }
        if !card.aspect.isEmpty { labels.append(t(card.aspect)) }
        if !card.source.isEmpty { labels.append(card.source) }
        return labels.isEmpty ? t("other") : labels.joined(separator: " · ")
    }

    private func row(_ card: FilingPlan.Card) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(heading(card)).lineLimit(1).font(.headline)
                Spacer()
                Text("\(card.ids.count)").monospacedDigit()
            }
            HStack(spacing: 6) {
                ForEach(Array(card.ids.prefix(5)), id: \.self) { id in
                    let path = app.itemIndex(forItemId: id).flatMap { app.libHandle?.thumbPath(itemIdx: $0) }
                    AsyncItemThumbnailView(itemId: id, path: path, maxPixel: 144)
                        .frame(width: 42, height: 42).clipShape(RoundedRectangle(cornerRadius: 6))
                }
                Spacer()
                Button(t("view")) {
                    store.showStudio = false
                    app.browseWorkIDs(card.ids, title: heading(card))
                }
                Button(t(tagsOnly ? "editTags" : "file")) {
                    tags = ""
                    included = Set(card.ids)
                    target = card.folder ?? ""
                    proposed = card
                }.disabled(!app.isWritable)
            }
            if tagsOnly {
                Text(card.tags.isEmpty ? t("tagManual") : t("tagHint") + " · " + card.tags.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            } else if card.ignored {
                HStack {
                    Text(t("ignored")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(t("restore")) { changeSuggestion(card, folder: nil) }
                }
            } else if let folder = card.folder, let dest = app.summary.folderById[folder] {
                HStack {
                    Text(explanation(card, destination: dest.name))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if store.db != nil {
                        Button(t("ignore")) { changeSuggestion(card, folder: folder) }
                    }
                }
            } else {
                Text(t("manual")).font(.caption).foregroundStyle(.secondary)
            }
        }.padding(10).background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }

    private func explanation(_ card: FilingPlan.Card, destination: String) -> String {
        let evidence = card.reason == "visual"
            ? t(card.evidence) + " · " + t(card.evidence_shape) : card.evidence
        let confirmations = card.confirmations > 0 ? " · \(t("confirmed")) \(card.confirmations)" : ""
        return "\(destination) · \(t(card.reason)) \(evidence) · \(t("examples")) \(card.examples)/\(card.matches)\(confirmations)"
    }

    private func changeSuggestion(_ card: FilingPlan.Card, folder: String?) {
        guard app.libHandle?.rev == revision, planIsCurrent else { problem = t("stale"); return }
        saveChoice(card.ids, folder: folder, ignored: true)
    }

    private func saveChoice(_ ids: [String], folder: String?, ignored: Bool) {
        let library = app.libHandle
        working = true
        Task { @MainActor in
            defer { working = false }
            guard app.libHandle === library else { return }
            do {
                try await app.saveFilingChoice(ids: ids, folder: folder, ignored: ignored)
                if app.libHandle === library { refresh() }
            } catch {
                guard app.libHandle === library else { return }
                if !ignored { plan = nil }
                problem = t("choiceFailed") + " " + error.localizedDescription
            }
        }
    }

    private func subset(_ card: FilingPlan.Card) -> some View {
        DisclosureGroup(t("members") + " \(included.count)/\(card.ids.count)") {
            HStack {
                Button(t("all")) { included = Set(card.ids) }
                Button(t("noneSelected")) { included = [] }
                Spacer()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(card.ids, id: \.self) { id in
                        if let index = app.itemIndex(forItemId: id), let item = app.libHandle?.itemBrief(itemIdx: index) {
                            Toggle(isOn: Binding(get: { included.contains(id) }, set: { value in
                                if value { included.insert(id) } else { included.remove(id) }
                            })) {
                                HStack {
                                    AsyncItemThumbnailView(itemId: id, path: app.libHandle?.thumbPath(itemIdx: index), maxPixel: 100)
                                        .frame(width: 30, height: 30).clipShape(RoundedRectangle(cornerRadius: 4))
                                    Text(item.name).lineLimit(1).truncationMode(.middle)
                                }
                            }.toggleStyle(.checkbox)
                        }
                    }
                }
            }.frame(maxHeight: 180)
        }
    }

    @ViewBuilder
    private func confirmation(_ card: FilingPlan.Card) -> some View {
        if planIsCurrent {
            options(card)
        } else {
            Button(t("cancel")) { proposed = nil }.padding()
        }
    }

    private func options(_ card: FilingPlan.Card) -> some View {
        let hidden = app.filingPrivateFolders
        let destinations = app.flatFolders.filter { !$0.isPhysicalFS && !hidden.contains($0.id) }
        return VStack(alignment: .leading, spacing: 14) {
            Text(heading(card) + " · \(card.ids.count)").font(.headline)
            Text(t(tagsOnly ? "tagConfirm" : "confirmText")).font(.callout)
            if card.ids.count > 1 { subset(card) }
            if !tagsOnly {
                Picker(t("folder"), selection: $target) {
                    Text(t("choose")).tag("")
                    ForEach(destinations) { dest in
                        Text(String(repeating: "  ", count: dest.depth) + dest.name).tag(dest.id)
                    }
                }
            }
            if target == card.folder && !card.tags.isEmpty {
                Text(t("tagHint")).font(.caption).foregroundStyle(.secondary)
                HStack {
                    ForEach(card.tags, id: \.self) { suggestion in
                        Button(suggestion) {
                            var values = editedTags
                            if values.contains(suggestion) { values.removeAll { $0 == suggestion } }
                            else { values.append(suggestion) }
                            tags = values.joined(separator: ", ")
                        }.lineLimit(1).tint(editedTags.contains(suggestion) ? .accentColor : .secondary)
                    }
                }
            }
            TextField(t("extraTags"), text: $tags)
            if !tagsOnly, let blueprint = app.extendedMeta.blueprint(for: target) {
                let labels = blueprint.autoTags + [blueprint.autoStar.map { "★\($0)" }, blueprint.autoTriage?.label].compactMap { $0 }
                Text(t("defaults") + " " + labels.joined(separator: " · ")).font(.caption)
            }
            HStack {
                Button(t("save")) {
                    _ = store.addList(name: heading(card), ids: card.ids.filter(included.contains))
                    proposed = nil
                }.disabled(included.isEmpty)
                Spacer()
                Button(t("cancel")) { proposed = nil }.keyboardShortcut(.cancelAction)
                Button(t(tagsOnly ? "applyTags" : "confirm")) { confirm(card) }
                    .disabled(included.isEmpty || (tagsOnly ? editedTags.isEmpty : !destinations.contains(where: { $0.id == target })))
                    .keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 450)
    }

    private var editedTags: [String] {
        let values = tags.split(whereSeparator: { $0 == "," || $0 == "，" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return app.canonicalTags(values)
    }

    private func confirm(_ card: FilingPlan.Card) {
        proposed = nil
        let ids = card.ids.filter(included.contains)
        let folder = target
        let updateTags = tagsOnly
        guard let lib = app.libHandle, lib.rev == revision, planIsCurrent,
              updateTags || !app.filingPrivateFolders.contains(folder),
              !ids.isEmpty, ids.allSatisfy(app.usableAsset) else {
            problem = t("stale")
            return
        }
        working = true
        let complete: @MainActor ([String]) -> Void = { completed in
            working = false
            guard app.libHandle === lib else { return }
            filed += completed.count
            skipped += ids.count - completed.count
            if completed.isEmpty {
                problem = t("failed")
            } else if !updateTags && store.db != nil {
                saveChoice(completed, folder: folder, ignored: false)
            } else {
                refresh()
            }
        }
        let accepted = updateTags
            ? app.appendTags(editedTags, toItemIds: ids, completion: complete)
            : app.addItems(ids: ids, toFolder: folder, addingTags: editedTags, onFiled: complete)
        if !accepted {
            working = false
            problem = app.isWritable ? t("failed") : app.readOnlyReasonMessage
        }
    }
}
