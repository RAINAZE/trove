import AppKit
import SwiftUI

struct WorkspaceShelfButton: View {
    @ObservedObject var shelf: ToastHudStore
    let title: String
    var showCount = false
    let action: ([String]) -> Void

    var body: some View {
        Button(showCount ? "\(title) (\(shelf.shelfItemIds.count))" : title) {
            action(shelf.shelfItemIds)
        }
        .disabled(shelf.shelfItemIds.isEmpty)
    }
}

struct WorkspaceBar: View {
    let appState: AppState
    @ObservedObject var store: WorkspaceTaskStore
    @Environment(\.colorScheme) private var colorScheme

    private let hasResults: Bool
    private let isInbox: Bool

    init(appState: AppState) {
        self.appState = appState
        self.store = appState.workbench
        self.hasResults = appState.matchedTotal > 0
        self.isInbox = appState.scope == .inbox
    }

    private var targetSize: CGFloat { store.comfortable ? 36 : 28 }
    // Match the native extra-large tab strip. Keep the glass aligned when targets grow.
    private let groupHeight: CGFloat = 36

    var body: some View {
        TroveGlassContainer(spacing: 4) {
            HStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    modeTabs
                    modeMenu
                }
                .layoutPriority(1)

                ViewThatFits(in: .horizontal) {
                    tools.labelStyle(.titleOnly).fixedSize().padding(.horizontal, 10)
                    tools.labelStyle(.iconOnly).fixedSize().padding(.horizontal, 6)
                }
                .frame(height: groupHeight)
                .troveGlassCapsule()

                Spacer(minLength: 0)
                panels
            }
        }
        .controlSize(store.comfortable ? .large : .regular)
        .font(store.comfortable ? .body : .callout)
        .lineLimit(1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(WorkText.t("workspace"))
    }

    private var tabSize: ControlSize {
        if #available(macOS 14, *) { return .extraLarge }
        return .large
    }

    private var modeTabs: some View {
        Picker(WorkText.t("workspace"), selection: $store.mode) {
            ForEach(WorkspaceMode.allCases) { mode in
                Text(mode.label).tag(mode)
            }
        }
        .troveTabPicker()
        .labelsHidden()
        .controlSize(tabSize)
        .fixedSize()
        .troveGlassCapsule()
        .accessibilityIdentifier("trove.workspace.mode")
    }

    private var modeMenu: some View {
        Menu {
            Picker(WorkText.t("workspace"), selection: $store.mode) {
                ForEach(WorkspaceMode.allCases) { mode in
                    Label(mode.label, systemImage: mode.icon).tag(mode)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Text(store.mode.label)
                .frame(minHeight: targetSize)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 10)
        .frame(height: groupHeight)
        .troveGlassCapsule()
        .accessibilityLabel(WorkText.t("workspace"))
        .accessibilityValue(store.mode.label)
        .help(WorkText.t("workspace"))
    }

    private var panels: some View {
        HStack(spacing: store.comfortable ? 4 : 6) {
            if isInbox {
                let pinned = store.inboxBatch != nil
                Button {
                    Task { await appState.toggleInboxBatch() }
                } label: {
                    Label(WorkText.t(pinned ? "unpinBatch" : "pinBatch"), systemImage: pinned ? "pin.fill" : "pin")
                        .foregroundStyle(pinned ? Color.accentColor : Color.primary)
                        .frame(minHeight: targetSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .disabled(store.pinningInbox != nil || (!pinned && !hasResults))
                .help(WorkText.t(pinned ? "unpinBatchHelp" : "pinBatchHelp"))
                .accessibilityIdentifier("trove.inbox.batch")
                Divider().frame(height: 16)
            }
            panelButton(.lists)
            panelButton(.tasks)
            Menu {
                if store.mode != .browse {
                    Button(WorkText.t("save")) { store.panel = .save }
                    Button(WorkText.t("savedQueries")) { store.panel = .savedQueries }
                    Divider()
                }
                Toggle(WorkText.t("comfort"), isOn: $store.comfortable)
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: targetSize, height: targetSize)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .accessibilityLabel(WorkText.t("more"))
            .help(WorkText.t("more"))
        }
        .padding(.horizontal, 6)
        .frame(height: groupHeight)
        .fixedSize()
        .troveGlassCapsule()
    }

    private func panelButton(_ panel: WorkbenchPanel) -> some View {
        let title = WorkText.t(panel.rawValue)
        let attention = panel == .tasks && store.hasUnresolvedTasks
        let hint = attention ? title + " · " + WorkText.t("attention") : title
        return Button {
            store.panel = panel
        } label: {
            Image(systemName: attention ? "exclamationmark.circle" : panel.icon)
                .font(.system(size: store.comfortable ? 16 : 14, weight: .medium))
                .foregroundStyle(colorScheme == .dark ? Color.white.opacity(0.9) : Color.primary)
                .frame(width: targetSize, height: targetSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .accessibilityLabel(hint)
        .help(hint)
    }

    @ViewBuilder
    private var tools: some View {
        switch store.mode {
        case .review:
            ReviewWorkspaceActions(appState: appState, targetSize: targetSize, hasResults: hasResults, lists: store.lists)
        case .deliver:
            HStack(spacing: 6) {
                WorkspaceExportButton(appState: appState, selection: appState.selectionState, targetSize: targetSize)
                Divider().frame(height: 16)
                actions
            }
        case .browse, .organize:
            actions
        }
    }

    private var actions: some View {
        Menu {
            Button(StudioText.t("title")) { store.showStudio = true }
            Divider()
            switch store.mode {
            case .browse:
                Button(WorkText.t("save")) { store.panel = .save }
                Button(WorkText.t("savedQueries")) { store.panel = .savedQueries }
                Divider()
                Button(WorkText.t("trails")) {
                    NotificationCenter.default.post(name: .troveToggleVisualTrails, object: appState)
                }
            case .organize:
                Button(WorkText.t("inspector")) { appState.showInspector = true }
                Button(WorkText.t("tags")) { appState.showTagOntologySheet = true }
                WorkspaceRenameButton(appState: appState, selection: appState.selectionState)
                Divider()
                Button(WorkText.t("rules")) { appState.showSmartRulesSheet = true }
                Button(WorkText.t("proposals")) {
                    NotificationCenter.default.post(name: .troveOpenAgentProposals, object: appState)
                }
                Divider()
                Button(WorkText.t("duplicates")) { appState.openBatchSheet(.duplicates) }
                Button(WorkText.t("repair")) { appState.openBatchSheet(.maintenance) }
            case .review: EmptyView()
            case .deliver:
                Button(DeliveryText.t("customer")) { appState.openExportSheet(itemIds: []) }
                WorkspaceShelfButton(shelf: appState.toastHud, title: WorkText.t("exportShelf"), showCount: true) {
                    appState.openExportSheet(itemIds: $0)
                }
                ForEach(store.lists) { list in
                    Button(list.name + " (\(list.assets.ids.count))") { appState.openExportSheet(itemIds: list.assets.ids) }
                }
            }
        } label: {
            Label(WorkText.t(store.mode.rawValue + "Actions"), systemImage: actionIcon)
                .frame(minWidth: targetSize, minHeight: targetSize)
        }
        .menuStyle(.borderlessButton)
        .help(WorkText.t(store.mode.rawValue + "Actions"))
        .accessibilityLabel(WorkText.t(store.mode.rawValue + "Actions"))
    }

    private var actionIcon: String {
        switch store.mode {
        case .browse: return WorkbenchPanel.savedQueries.icon
        case .organize: return "folder.badge.gearshape"
        case .deliver: return "tray.full"
        case .review: return "rectangle.stack.badge.play"
        }
    }
}

struct WorkspacePanelHost: View {
    let appState: AppState
    @ObservedObject var store: WorkspaceTaskStore
    @ObservedObject var privacy: PrivacyVaultController

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .sheet(isPresented: $store.showStudio) {
                StudioProjectSheet(app: appState, store: store, reviews: appState.review)
            }
            .sheet(item: $store.panel, onDismiss: { if !privacy.isPrivacyShieldActive { appState.restoreCanvasFocus() } }) { panel in
                if panel == .save {
                    SaveQuerySheet(appState: appState)
                } else {
                    TaskBrowser(appState: appState, store: store, tab: panel)
                }
            }
            .troveOnChange(of: privacy.isPrivacyShieldActive) { _, active in
                if active { store.panel = nil; store.showStudio = false }
            }
            .troveOnChange(of: privacy.stateRevision) { _, _ in
                if privacy.isVaultEffectivelyLocked(forLibraryKey: appState.currentVaultLibraryKey) {
                    store.panel = nil
                    store.showStudio = false
                    store.lastComparison = nil
                }
            }
    }
}

// Keep selection changes local to commands that use them, including during marquee selection.
private struct WorkspaceExportButton: View {
    let appState: AppState
    @ObservedObject var selection: SelectionState
    let targetSize: CGFloat

    var body: some View {
        let count = selection.selectedItemIndices.count
        let title = WorkText.t("export") + " (\(count))"
        Button { exportSelection() } label: {
            Label(title, systemImage: "square.and.arrow.up")
                .frame(minWidth: targetSize, minHeight: targetSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(title)
        .accessibilityLabel(title)
        .disabled(count == 0)
    }

    private func exportSelection() {
        let ids = appState.selectedItemIds()
        if !ids.isEmpty { appState.openExportSheet(itemIds: ids) }
    }
}

private struct WorkspaceRenameButton: View {
    let appState: AppState
    @ObservedObject var selection: SelectionState

    var body: some View {
        Button(WorkText.t("rename")) { appState.openBatchSheet(.batchRename) }
            .disabled(selection.selectedItemIndices.isEmpty)
    }
}

private enum SaveTarget: String, CaseIterable, Identifiable {
    case local, fixed, smart
    var id: Self { self }
}

struct SaveQuerySheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ViewState private var name = ""
    @ViewState private var target = SaveTarget.local
    @ViewState private var comparison: QueryComparison?
    @ViewState private var confirmed = false
    @ViewState private var busy = false
    @ViewState private var failed = false
    @ViewState private var query: VisibleQuery?
    @ViewState private var snapshot: SavedQuerySnapshot?
    @ViewState private var omissions: [String] = []

    private var nativeAvailable: Bool { appState.isWritable && comparison?.projected != nil }
    private var reduction: Bool { comparison?.changed == true || !omissions.isEmpty }
    private var clean: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        guard !clean.isEmpty, !busy, let comparison, query?.isCurrent(in: appState) == true else { return false }
        switch target {
        case .fixed: return !comparison.original.isEmpty
        case .smart: return nativeAvailable && (!reduction || confirmed)
        case .local: return appState.supportsLocalQuery
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(WorkText.t("save")).font(.title2.bold())
            TextField(WorkText.t("name"), text: $name)
            Picker(WorkText.t("target"), selection: $target) {
                ForEach(SaveTarget.allCases) { Text(WorkText.t($0.rawValue)).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            Text(WorkText.t(target.rawValue + "Help")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let comparison, query?.isCurrent(in: appState) == true {
                Text(WorkText.t("results") + "  \(comparison.original.count)").font(.headline.monospacedDigit())
                if target == .local && !appState.supportsLocalQuery {
                    Text(WorkText.t("fixedOnly")).foregroundStyle(.orange)
                } else if target == .smart {
                    if !appState.isWritable {
                        Text(appState.readOnlyReasonMessage).foregroundStyle(.orange)
                    } else if let projected = comparison.projected {
                        Text(WorkText.t("after") + "  \(projected.count)   +\(comparison.added.count)   −\(comparison.removed.count)")
                            .monospacedDigit()
                        if !omissions.isEmpty {
                            Text(WorkText.t("omit") + "  " + omissions.joined(separator: " · ")).foregroundStyle(.orange)
                        }
                        if comparison.changed {
                            List {
                                ForEach(comparison.added, id: \.self) { id in Text("+  " + appState.workspaceTitle(id)) }
                                ForEach(comparison.removed, id: \.self) { id in Text("−  " + appState.workspaceTitle(id)) }
                            }.frame(height: 120)
                        }
                        if reduction { Toggle(WorkText.t("accept"), isOn: $confirmed) }
                    } else { Text(WorkText.t("noSmart")).foregroundStyle(.orange) }
                }
            } else if failed || comparison != nil {
                Text(WorkText.t("changed")).foregroundStyle(.orange)
            } else {
                ProgressView().controlSize(.small)
            }
            HStack {
                Spacer()
                Button(WorkText.t("cancel")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button(WorkText.t("confirm")) { save() }.keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }
        .padding(24)
        .frame(width: 520)
        .task {
            query = VisibleQuery(appState)
            snapshot = SavedQuerySnapshot(appState)
            omissions = appState.smartFolderOmissions
            comparison = await appState.compareSavedQuery()
            failed = comparison == nil
            if !appState.supportsLocalQuery { target = .fixed }
            else if nativeAvailable && !reduction { target = .smart }
        }
    }

    private func save() {
        guard valid, let comparison, var snapshot,
              snapshot.anchorValue() == SavedQuerySnapshot(appState).anchorValue() else {
            failed = true
            self.comparison = nil
            return
        }
        switch target {
        case .fixed:
            _ = appState.workbench.addList(name: clean, ids: comparison.original)
        case .local:
            snapshot.name = clean
            snapshot.id = UUID().uuidString
            snapshot.original = comparison.original
            appState.workbench.saveQuery(snapshot)
        case .smart:
            busy = true
            Task { @MainActor in
                let okay = await appState.saveCurrentFilterAsSmartFolder(name: clean)
                busy = false
                if okay { dismiss() }
            }
            return
        }
        appState.showToast(WorkText.t("saved") + "  " + clean)
        dismiss()
    }
}

extension AppState {
    func workspaceTitle(_ id: String) -> String {
        visibleWorkspaceTitle(id) ?? WorkText.t("unavailable")
    }

    fileprivate func visibleWorkspaceTitle(_ id: String) -> String? {
        guard let index = itemIndex(forItemId: id), let brief = libHandle?.itemBrief(itemIdx: index),
              brief.id == id, brief.isDeleted != true else { return nil }
        let hidden = privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        guard hidden.isDisjoint(with: brief.folders) else { return nil }
        return (brief.missing == true ? WorkText.t("missing") + " · " : "") + brief.name
    }
}

private struct TaskBrowser: View {
    let appState: AppState
    @ObservedObject var store: WorkspaceTaskStore
    @Environment(\.dismiss) private var dismiss
    @ViewState private var tab: WorkbenchPanel = .lists

    init(appState: AppState, store: WorkspaceTaskStore, tab: WorkbenchPanel) {
        self.appState = appState
        self.store = store
        _tab = ViewState(wrappedValue: tab)
    }
    @ViewState private var selectedID: String?
    @ViewState private var draft = ""
    @ViewState private var attention = false
    @ViewState private var toForget: String?

    private var currentList: TaskContext? { store.lists.first(where: { $0.id == selectedID }) ?? store.lists.first }
    private var currentTask: TaskReceipt? { store.receipts.first(where: { $0.id == selectedID }) ?? store.receipts.first }
    private var currentQuery: SavedQuerySnapshot? { store.queries.first(where: { $0.id == selectedID }) ?? store.queries.first }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Picker(WorkText.t("workspace"), selection: $tab) {
                    ForEach([WorkbenchPanel.lists, .savedQueries, .tasks]) { panel in
                        Text(WorkText.t(panel.rawValue)).tag(panel)
                    }
                }.troveTabPicker().labelsHidden()
                Spacer()
                Button(WorkText.t("close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 12) {
                List(selection: $selectedID) {
                    switch tab {
                    case .lists:
                        ForEach(store.lists) { list in
                            sidebarRow(list.name, count: list.assets.ids.count, id: list.id)
                        }
                    case .savedQueries:
                        ForEach(store.queries) { query in
                            sidebarRow(query.name, count: query.original?.count ?? 0, id: query.id)
                        }
                    case .tasks:
                        ForEach(store.receipts) { task in
                            VStack(alignment: .leading, spacing: 4) {
                                Label(task.title, systemImage: task.isActive ? "clock" : task.needsAttention ? "exclamationmark.circle" : "checkmark.circle")
                                Text(task.date, style: .date).font(.caption).foregroundStyle(.secondary)
                            }.tag(task.id)
                        }
                    case .save: EmptyView()
                    }
                }.frame(width: 192)
                VStack(alignment: .leading, spacing: 10) {
                    switch tab {
                    case .lists: listDetail
                    case .tasks: taskDetail
                    case .savedQueries: queryDetail
                    case .save: EmptyView()
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(18).frame(width: 750, height: 500)
        .environment(\.defaultMinListRowHeight, store.comfortable ? 36 : 26)
        .onAppear { selectFirst() }
        .troveOnChange(of: tab) { _, _ in selectFirst() }
        .alert(WorkText.t("forgetPrompt"), isPresented: Binding(get: { toForget != nil }, set: { if !$0 { toForget = nil } }),
               presenting: toForget) { id in
            Button(WorkText.t("forget"), role: .destructive) {
                switch tab {
                case .lists: store.removeList(id: id)
                case .tasks: store.forgetTask(id: id)
                case .savedQueries: store.removeQuery(id: id)
                case .save: break
                }
                selectFirst()
            }
            Button(WorkText.t("cancel"), role: .cancel) {}
        }
    }

    private func selectFirst() {
        attention = false
        switch tab {
        case .lists: selectedID = store.lists.first?.id
        case .tasks: selectedID = store.receipts.first?.id
        case .savedQueries: selectedID = store.queries.first?.id
        case .save: break
        }
    }

    private func sidebarRow(_ name: String, count: Int, id: String) -> some View {
        HStack { Text(name).lineLimit(2); Spacer(); Text("\(count)").foregroundStyle(.secondary) }.tag(id)
    }

    private func header(_ title: String, id: String, active: Bool = false) -> some View {
        HStack {
            Text(title).font(.headline).lineLimit(2)
            Spacer()
            Button(WorkText.t("forget")) { toForget = id }.disabled(active)
        }
    }

    private func leave(_ action: @escaping @MainActor () -> Void) {
        let library = store.libraryID
        dismiss()
        DispatchQueue.main.async {
            guard library == store.libraryID else { return }
            action()
        }
    }

    @ViewBuilder private var listDetail: some View {
        HStack {
            TextField(WorkText.t("name"), text: $draft)
            Button(WorkText.t("addSelection")) { saveList(appState.selectedItemIds()) }
                .disabled(appState.selectedItemIndices.isEmpty || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            WorkspaceShelfButton(shelf: appState.toastHud, title: WorkText.t("addShelf"), action: saveList)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        if let currentList {
            let ids = currentList.assets.ids
            header(currentList.name, id: currentList.id)
            List(ids, id: \.self) { id in
                Button { viewAsset(id) } label: {
                    Text(appState.workspaceTitle(id)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
                .contextMenu {
                    Button(WorkText.t("moveUp")) { store.move(id: id, in: currentList.id, by: -1) }.disabled(id == ids.first)
                    Button(WorkText.t("moveDown")) { store.move(id: id, in: currentList.id, by: 1) }.disabled(id == ids.last)
                    Button(WorkText.t("removeAsset")) { store.replaceList(id: currentList.id, ids: ids.filter { $0 != id }) }
                        .disabled(ids.count <= 1)
                }
            }.id(currentList.id)
            HStack {
                Button(WorkText.t("review")) { leave { appState.openSurvey(itemIds: ids) } }.disabled(ids.count < 2)
                Button(WorkText.t("exportList")) { leave { appState.openExportSheet(itemIds: ids) } }
                Button(WorkText.t("appendSelection")) {
                    store.replaceList(id: currentList.id, ids: ids + appState.selectedItemIds())
                }
                .disabled(appState.selectedItemIndices.isEmpty)
                Spacer()
                Text("\(ids.count)").foregroundStyle(.secondary)
            }
        } else { empty }
    }

    private func saveList(_ ids: [String]) {
        if let list = store.addList(name: draft.trimmingCharacters(in: .whitespacesAndNewlines), ids: ids) {
            selectedID = list.id
            draft = ""
        }
    }

    private func viewAsset(_ id: String) {
        guard let idx = appState.itemIndex(forItemId: id), !appState.isItemHiddenInLockedVault(itemIdx: idx),
              let brief = appState.libHandle?.itemBrief(itemIdx: idx), brief.id == id, brief.isDeleted != true else { return }
        leave { appState.openLightbox(itemIdx: idx) }
    }

    @ViewBuilder private var queryDetail: some View {
        if let query = currentQuery {
            header(query.name, id: query.id)
            Text(WorkText.t("localHelp")).foregroundStyle(.secondary)
            Text(WorkText.t("atSave") + "  \(query.original?.count ?? 0)")
            List {
                if let change = store.lastComparison, change.queryID == query.id {
                    Section {
                        Text(StudioText.t("current") + "  \(change.projected.count)")
                        HStack {
                            Menu(StudioText.t("added")) {
                                Button(StudioText.t("show")) { leave { appState.browseWorkIDs(change.added, title: query.name) } }
                                Button(WorkText.t("review")) { leave { appState.startReview(.survey, itemIds: change.added.filter(appState.usableAsset), source: .group) } }
                                ForEach(store.lists) { list in
                                    Button(WorkText.t("appendSelection") + " · " + list.name) { store.append(change.added, to: list) }
                                }
                            }.disabled(change.added.isEmpty)
                            Button(StudioText.t("confirm")) { appState.confirmQueryBaseline(query) }
                        }
                    }
                    Section(WorkText.t("changes") + "   +\(change.added.count)  −\(change.removed.count)") {
                        ForEach(change.added, id: \.self) { id in Text("+  " + appState.workspaceTitle(id)) }
                        ForEach(change.removed, id: \.self) { id in Text("−  " + appState.workspaceTitle(id)) }
                    }
                }
                Section(WorkText.t("atSave")) {
                    ForEach(query.original ?? [], id: \.self) { id in Text(appState.workspaceTitle(id)) }
                }
            }.id(query.id)
            HStack {
                Button(WorkText.t("run")) { leave { appState.replaySavedQuery(query) } }
                Button(WorkText.t("freeze")) {
                    if let list = store.addList(name: query.name, ids: query.original ?? []) {
                        tab = .lists
                        selectedID = list.id
                    }
                }.disabled(query.original?.isEmpty != false)
            }
        } else { empty }
    }

    @ViewBuilder private var taskDetail: some View {
        if let task = currentTask {
            header(task.title, id: task.id, active: task.isActive)
                .task(id: task.id) { store.loadDetails(task) }
            if task.kind == .capture || task.kind == .ingest {
                Text(WorkText.t("inboxHelp")).font(.caption).foregroundStyle(.secondary)
            }
            let unresolved = task.entries.filter { $0.status.requiresAttention }
            HStack {
                Text(WorkText.t("total") + " \(task.entryCount ?? task.entries.count)")
                Toggle(WorkText.t("attention") + " (\(unresolved.count))", isOn: $attention)
                Spacer()
                if task.kind == .rule {
                    Button(WorkText.t("rules")) { leave { appState.showSmartRulesSheet = true } }
                } else if !task.isActive && !unresolved.isEmpty && task.kind == .delivery {
                    Button(WorkText.t("retry")) { leave { appState.retryDelivery(task) } }
                } else if !task.isActive && !unresolved.isEmpty && task.kind == .clip {
                    Button(WorkText.t("retry")) { leave { appState.retryMarkedClips(task) } }
                } else if !task.isActive && !unresolved.isEmpty && task.kind == .ingest {
                    Button(WorkText.t("retry")) { leave { appState.retryIngest(task, entries: unresolved) } }
                }
            }
            List(attention ? unresolved : task.entries) { entry in
                taskRow(entry, task: task)
            }.id(task.id)
            if task.entries.count < (task.entryCount ?? 0) {
                Button(StudioText.t("more")) { store.loadDetails(task) }
            }
            Text(WorkText.t("retention")).font(.caption).foregroundStyle(.secondary)
        } else { empty }
    }

    private func taskRow(_ entry: TaskEntry, task: TaskReceipt) -> some View {
        let title: String?
        if task.kind == .capture {
            title = entry.assetID.flatMap { appState.visibleWorkspaceTitle($0) }
        } else {
            let hidden = entry.assetID.map { appState.isItemHiddenInLockedVault(itemId: $0) } ?? false
            title = hidden ? nil : entry.title
        }
        let locked = title == nil
        return HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title ?? WorkText.t("unavailable")).lineLimit(2)
                if !locked && !entry.detail.isEmpty {
                    Text(entry.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Spacer()
            Text(WorkText.t(entry.status.rawValue))
                .foregroundStyle(entry.status.requiresAttention ? Color.orange : Color.secondary)
            if !locked {
                if let output = entry.output ?? entry.outputs?.first {
                    Button(WorkText.t("reveal")) {
                        let paths = entry.outputs.flatMap { $0.isEmpty ? nil : $0 } ?? [output]
                        NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
                    }
                } else if let id = entry.assetID {
                    Button(WorkText.t("open")) { leave { appState.revealAndSelectItem(itemId: id) } }
                }
                if task.kind == .ingest && entry.status.requiresAttention && entry.source != nil && !task.isActive {
                    Button(WorkText.t("retryOne")) { leave { appState.retryIngest(task, entries: [entry]) } }
                }
            }
        }.buttonStyle(.borderless)
    }

    private var empty: some View {
        Text(WorkText.t(tab.rawValue + "Empty")).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
