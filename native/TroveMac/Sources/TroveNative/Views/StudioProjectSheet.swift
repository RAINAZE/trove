import AppKit
import SwiftUI

struct StudioProjectSheet: View {
    let app: AppState
    @ObservedObject var store: WorkspaceTaskStore
    @ObservedObject var reviews: ReviewSessionStore
    @ViewState private var tab = "overview"
    @ViewState private var name = ""
    @ViewState private var preview: ProjectPreview?
    @ViewState private var error = ""
    @ViewState private var deleteProject: StudioProject?
    @ViewState private var comparing: ReviewSession?
    @ViewState private var changes = [ReviewChange]()
    @ViewState private var conflicts = false
    @ViewState private var busy = false
    private func t(_ key: String) -> String { StudioText.t(key) }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Label(t("title"), systemImage: "folder").font(.headline)
                Spacer()
                if busy || store.loading { ProgressView().controlSize(.small) }
                Button(t("import")) { readPackage() }
                Button(t("done")) { store.showStudio = false }.keyboardShortcut(.cancelAction)
            }
            Divider()
            HStack(spacing: 14) {
                projects.frame(width: 188)
                Divider()
                VStack {
                    Picker("", selection: $tab) {
                        ForEach(["overview","reviews","inbox"], id: \.self) { Text(t($0)).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented)
                    if tab == "reviews" { tasks }
                    else if tab == "inbox" { FilingInboxView(app: app, store: store) }
                    else if let project = store.currentProject {
                        overview(project).id(project.id)
                    } else {
                        VStack(spacing: 16) {
                            Image(systemName: "folder.badge.plus").font(.largeTitle)
                            Text(t("intro")).multilineTextAlignment(.center)
                            Button(t("reviews")) { tab = "reviews" }
                        }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }.disabled(store.loading || store.db == nil || busy)
            if store.db == nil || !error.isEmpty {
                Text(store.db == nil ? WorkText.t("localError") : error).foregroundStyle(.red)
            } else if let message = reviews.storageError {
                Text(message).foregroundStyle(.red)
            }
        }.padding(20).frame(minWidth: 710, idealWidth: 790, minHeight: 435, idealHeight: 540)
        .sheet(item: $comparing) { task in comparison(task) }
        .sheet(item: $preview) { item in importPanel(item) }
        .alert(t("remove"), isPresented: Binding(get: { deleteProject != nil }, set: { if !$0 { deleteProject = nil } }), presenting: deleteProject) { p in
            Button(t("remove"), role: .destructive) { store.removeProject(p.id) }
            Button(t("cancel"), role: .cancel) {}
        } message: { _ in Text(t("removeHelp")) }
    }

    private var projects: some View {
        VStack {
            HStack {
                TextField(t("newProject"), text: $name).onSubmit { create() }
                Button { create() } label: { Image(systemName: "plus") }.help(t("newProject"))
            }
            List {
                Button(t("allTasks")) { store.activeProject = nil; tab = "reviews" }
                ForEach(store.projects) { p in
                    HStack {
                        Button {
                            if p.archived { var copy = p; copy.archived = false; store.saveProject(copy) }
                            store.activeProject = p.id
                            tab = "overview"
                        } label: {
                            Label(p.name, systemImage: p.archived ? "archivebox" : (p.id == store.activeProject ? "folder.fill" : "folder"))
                                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain).help(p.archived ? t("restore") : p.name)
                        Menu {
                            Button(t(p.archived ? "restore" : "archive")) {
                                var copy = p; copy.archived.toggle(); store.saveProject(copy)
                            }
                            Button(t("export")) { savePackage(p) }
                            Button(t("remove"), role: .destructive) { deleteProject = p }
                        } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).fixedSize()
                    }
                }
            }
        }
    }

    private func create() {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        let p = StudioProject(libraryID: store.libraryID, name: title)
        store.saveProject(p)
        store.activeProject = p.id
        name = ""; tab = "overview"
    }

    private func field(_ p: StudioProject, _ key: WritableKeyPath<StudioProject,String>) -> Binding<String> {
        Binding(get: { p[keyPath: key] }, set: { text in
            guard var current = store.currentProject, current.id == p.id else { return }
            current[keyPath: key] = text
            store.saveProject(current)
        })
    }

    private func linked(_ key: WritableKeyPath<StudioProject,[String]>, _ id: String) -> Binding<Bool> {
        Binding(get: { store.currentProject?[keyPath: key].contains(id) == true }, set: { link in
            guard var p = store.currentProject else { return }
            p[keyPath: key].removeAll { $0 == id }
            if link { p[keyPath: key].append(id) }
            store.saveProject(p)
        })
    }

    private func overview(_ p: StudioProject) -> some View {
        let ids = app.activeProjectIDs
        return VStack {
            TextField(t("newProject"), text: field(p, \.name)).font(.headline)
            TextField(t("output"), text: field(p, \.output))
            HStack {
                Button(WorkText.t("addSelection")) {
                    var copy = p
                    copy.members = OrderedAssetSet(copy.members + app.selectedItemIds().filter(app.usableAsset)).ids
                    store.saveProject(copy)
                }
                Button(t("show") + " (\(ids.count))") { leave { app.browseWorkIDs(ids, title: p.name) } }.disabled(ids.isEmpty)
                Button(WorkText.t("review")) { begin(ids) }.disabled(ids.isEmpty)
                Button(t("deliver")) { leave { app.openExportSheet(itemIds: ids) } }
            }
            List {
                Section(WorkText.t("lists")) {
                    ForEach(store.lists) { list in Toggle(list.name, isOn: linked(\.lists, list.id)) }
                }
                Section(WorkText.t("savedQueries")) {
                    ForEach(store.queries) { q in
                        HStack {
                            Toggle(q.name, isOn: linked(\.queries, q.id))
                            Spacer()
                            Button(WorkText.t("run")) { leave { app.replaySavedQuery(q) } }.disabled(!app.queryAvailable(q))
                        }
                    }
                }
                Section(t("boards")) {
                    ForEach(app.extendedMeta.doc.moodboards) { board in
                        HStack {
                            Toggle(board.name, isOn: linked(\.boards, board.id))
                            Spacer()
                            Button(t("open")) { leave { app.setScope(.moodboards); app.activeMoodboardId = board.id } }
                        }
                    }
                }
                Section(t("deliver")) {
                    Button(DeliveryText.t("customer")) { leave { app.openExportSheet(itemIds: []) } }
                    ForEach(p.deliveries.indices, id: \.self) { i in
                        Text(["version","date","kind","count"].compactMap { p.deliveries[i][$0] }.joined(separator: " · "))
                    }
                }
            }
        }
    }

    private var tasks: some View {
        VStack {
            HStack {
                Button(t("selection")) { begin(app.selectedItemIds()) }.disabled(app.selectedItemIndices.isEmpty)
                Button(t("results")) { leave { app.startResultsReview() } }
                if store.currentProject != nil { Button(t("fromProject")) { begin(app.activeProjectIDs) } }
            }
            List {
                ForEach(reviews.sessions.filter { store.currentProject == nil || $0.projectID == store.activeProject }) { task in
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            TextField(t("review"), text: Binding(get: { task.title }, set: { text in
                                guard var copy = reviews.sessions.first(where: { $0.key == task.key }) else { return }
                                copy.name = text
                                reviews.saveRecord(copy)
                            }))
                            Text("\(task.progress) / \(task.members.count)  ·  " + t("round") + " \(task.rounds.count)").foregroundStyle(.secondary)
                        }
                        HStack {
                            if task.archived != true {
                                Button(t("open")) {
                                    leave { if reviews.select(task, meta: app.extendedMeta) { app.resumeReview() } }
                                }
                                Button(t("apply")) {
                                    reviews.flush()
                                    guard let latest = reviews.sessions.first(where: { $0.key == task.key }) else { return }
                                    error = ""
                                    changes = app.reviewChanges(latest)
                                    conflicts = false
                                    comparing = latest
                                }
                            }
                            Button(t("copy")) {
                                var copy = task; copy.taskID = UUID().uuidString; copy.archived = false
                                copy.revision = nil
                                copy.name = task.title + " · " + t("copy"); copy.modified = Date()
                                reviews.saveRecord(copy)
                            }
                            Button(t(task.archived == true ? "restore" : "archive")) { reviews.archive(task, archived: task.archived != true) }
                        }.controlSize(.small)
                        if let notes = task.comments, !notes.isEmpty {
                            DisclosureGroup(DeliveryText.t("responses")) {
                                ForEach(task.members.filter { notes[$0] != nil && app.usableAsset($0) }, id: \.self) { id in
                                    Text(app.workspaceTitle(id) + " · " + (notes[id] ?? ""))
                                }
                            }
                        }
                    }.padding(.vertical, 5)
                }
            }
        }
    }

    private func comparison(_ task: ReviewSession) -> some View {
        VStack(alignment: .leading) {
            Text(task.title).font(.headline)
            Text(t("difference") + " · \(changes.count)")
            List(changes) { row in
                HStack {
                    if row.conflict { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                    Text(app.workspaceTitle(row.id)).lineLimit(1)
                    Spacer()
                    Text(row.current.label + " → " + row.proposed.label)
                }
            }
            HStack {
                Toggle(t("conflicts") + " (\(changes.filter(\.conflict).count))", isOn: $conflicts)
                Spacer()
                Button(t("cancel")) { comparing = nil }
                Button(t("apply")) {
                    if app.applyReview(task, changes: changes, includeConflicts: conflicts) {
                        comparing = nil; store.showStudio = false
                    } else {
                        error = reviews.storageError ?? (app.isWritable ? WorkText.t("changed") : app.readOnlyReasonMessage)
                        comparing = nil
                    }
                }.disabled(!changes.contains { !$0.conflict || conflicts })
            }
        }.padding().frame(width: 560, height: 390)
    }

    private func begin(_ ids: [String]) {
        leave { app.startReview(.survey, itemIds: ids.filter(app.usableAsset), source: .group) }
    }

    private func leave(_ action: @escaping @MainActor () -> Void) {
        let handle = app.libHandle
        store.showStudio = false
        DispatchQueue.main.async {
            guard handle === app.libHandle, !app.privacyVault.isPrivacyShieldActive else { return }
            action()
        }
    }

    private func savePackage(_ p: StudioProject) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Project.troveproject"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let root = URL(fileURLWithPath: app.libraryPath).resolvingSymlinksInPath().path
            guard !url.resolvingSymlinksInPath().path.hasPrefix(root + "/") else { throw CocoaError(.fileWriteNoPermission) }
            guard let latest = store.projects.first(where: { $0.id == p.id }) else {
                throw WorkflowReadFailure(message: "selection_changed")
            }
            let package = try app.packageProject(latest)
            try JSONEncoder().encode(package).write(to: url, options: .atomic)
        } catch { self.error = error.localizedDescription }
    }

    private func readPackage() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let db = app.workRecordDB
        busy = true
        Task {
            defer { busy = false }
            do {
                let value = try await Task.detached {
                    let values = try url.resourceValues(forKeys: [.fileSizeKey,.isRegularFileKey])
                    guard values.isRegularFile == true, (values.fileSize ?? 0) <= 128 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
                    return try JSONDecoder().decode(ProjectPackage.self, from: Data(contentsOf: url))
                }.value
                guard db?.library === app.libHandle, store.showStudio else { return }
                preview = try app.previewProject(value)
            } catch { self.error = error.localizedDescription }
        }
    }

    private func importPanel(_ item: ProjectPreview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(item.package.project.name).font(.headline)
            Text(t("missing") + "  \(item.missing)")
            Text(t("invalid") + "  \(item.invalid)")
            if item.changedBoards > 0 { Text(t("boardChanges") + "  \(item.changedBoards)") }
            if item.duplicate { Text(t("duplicate")) }
            HStack {
                Button(t("cancel")) { preview = nil }
                Button(t("import")) {
                    busy = true
                    preview = nil
                    Task {
                        defer { busy = false }
                        do { try await app.importProject(item); tab = "overview" }
                        catch { self.error = error.localizedDescription }
                    }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24)
    }
}
