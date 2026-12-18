import Combine
import AppKit
import Foundation
import SwiftUI

enum WorkText {
    static func t(_ key: String) -> String {
        TroveL10n.t("workbench." + key, fallback: key)
    }
}

enum WorkspaceMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case browse, organize, review, deliver
    var id: Self { self }
    var label: String { WorkText.t(rawValue) }
    var icon: String {
        switch self {
        case .browse: return "square.grid.2x2"
        case .organize: return "tag"
        case .review: return "rectangle.on.rectangle.angled"
        case .deliver: return "square.and.arrow.up"
        }
    }
}

struct OrderedAssetSet: Codable, Equatable, Sendable {
    let ids: [String]
    init(_ ids: [String]) {
        var seen = Set<String>()
        self.ids = ids.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

struct TaskContext: Identifiable, Codable, Sendable {
    var id = UUID().uuidString
    let libraryID: String
    var name: String
    let assets: OrderedAssetSet
    var date = Date()
}

struct TaskEntry: Identifiable, Codable, Sendable, Equatable {
    enum Status: String, Codable, Sendable, CaseIterable {
        case pending, running, success, duplicate, skipped, needsReview, missing, failed, cancelled, interrupted
        var requiresAttention: Bool {
            switch self {
            case .needsReview, .missing, .failed, .cancelled, .interrupted: return true
            default: return false
            }
        }
    }
    var id = UUID().uuidString
    var assetID: String? = nil
    var title = ""
    var status: Status
    var detail = ""
    var output: String? = nil
    var source: String? = nil
    var outputs: [String]? = nil
}

struct TaskReceipt: Identifiable, Codable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case delivery, rule, ingest, rename, clip, repair, capture
    }
    var id = UUID().uuidString
    var libraryID: String
    var kind: Kind
    var title: String
    var entries: [TaskEntry]
    var context: Data? = nil
    var date = Date()
    var entryCount: Int?
    var owner: String?
    var attention: Bool?
    var running: Bool?
    var needsAttention: Bool { entries.isEmpty ? attention == true : entries.contains { $0.status.requiresAttention } }
    var isActive: Bool { entries.isEmpty ? running == true : entries.contains { $0.status == .pending || $0.status == .running } }
}

struct WorkspaceLayout: Codable, Sendable {
    var sidebar: Bool
    var inspector: Bool
    var sidebarWidth: CGFloat?
    var inspectorWidth: CGFloat?
    var layout: UInt8
    var lens: WorkspaceLens
    var anchorID: String?
    var offset: Float = 0
    var scope: String?
}

enum WorkbenchPanel: String, Identifiable {
    case lists, tasks, save, savedQueries
    var id: Self { self }
    var icon: String {
        switch self {
        case .lists: return "list.bullet.rectangle"
        case .tasks: return "checklist"
        case .save: return "bookmark"
        case .savedQueries: return "text.magnifyingglass"
        }
    }
}

// Workbench files are local resume data, never part of a user's library.
@MainActor
final class WorkspaceTaskStore: ObservableObject {
    @Published private(set) var libraryID = ""
    @Published var lists: [TaskContext] = []
    @Published var receipts: [TaskReceipt] = [] {
        didSet { hasUnresolvedTasks = receipts.contains(where: \.needsAttention) }
    }
    private(set) var hasUnresolvedTasks = false
    @Published var queries: [SavedQuerySnapshot] = []
    @Published var mode = WorkspaceMode.browse {
        didSet {
            if oldValue != mode && !binding {
                modeChanged?(oldValue, mode)
                saveSettings()
            }
        }
    }
    @Published var panel: WorkbenchPanel?
    @Published var sidebarVisible: Bool?
    @Published var inboxBatch: Set<String>?
    @Published fileprivate(set) var pinningInbox: TroveQueryHandle?
    @Published var lastComparison: (queryID: String, added: [String], removed: [String], projected: [String])?
    @Published var comfortable = false { didSet { if !binding { saveSettings() } } }
    private(set) var layouts: [String: WorkspaceLayout] = [:]
    var sidebarWidth: CGFloat?
    var inspectorWidth: CGFloat?
    var compactInspector = false
    var compactSidebar = false
    var windowWidth: CGFloat = 0
    // Retain panel-adjusted columns across query refreshes without changing the saved zoom.
    var fittedColumns: UInt8 = 0
    var panelChangePending = false
    var modeChanged: ((WorkspaceMode, WorkspaceMode) -> Void)?
    var onError: ((String) -> Void)?
    @Published var projects: [StudioProject] = []
    @Published var activeProject: String?
    @Published var showStudio = false
    @Published var loading = false
    var onSessions: (([ReviewSession]) -> Void)?
    var db: WorkRecordDB?
    var generation = 0
    private var changes: AnyCancellable?
    private var binding = false
    var directory: URL?
    private let io = DispatchQueue(label: "trove.workspace.local", qos: .utility)
    private struct Settings: Codable, Sendable {
        var mode: WorkspaceMode
        var layouts: [String: WorkspaceLayout]
        var comfortable: Bool
    }
    func write<Value: Encodable & Sendable>(_ value: Value, to name: String) {
        guard let dir = directory else { return }
        io.async { [weak self] in
            do {
                let destination = dir.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(value).write(to: destination, options: .atomic)
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, self.directory == dir else { return }
                    self.onError?(error.localizedDescription)
                }
            }
        }
    }

    private func read<Value: Decodable>(_ type: Value.Type, _ url: URL) -> Value? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return try JSONDecoder().decode(type, from: Data(contentsOf: url))
        } catch {

            onError?(error.localizedDescription)
            return nil
        }
    }

    func flush() { io.sync {}; WorkspaceStorage.io.sync {} }

    func bind(libraryID id: String, storage: WorkRecordDB? = nil) {
        guard id != libraryID || db?.library !== storage?.library else { return }
        binding = true
        defer { binding = false }
        flush()
        generation &+= 1
        db = storage
        changes = nil
        loading = false
        directory = nil
        projects = []
        activeProject = nil
        showStudio = false
        libraryID = id
        panel = nil
        lastComparison = nil
        sidebarVisible = nil
        inboxBatch = nil
        pinningInbox = nil
        sidebarWidth = nil
        inspectorWidth = nil
        fittedColumns = 0
        panelChangePending = false
        compactInspector = false
        compactSidebar = false
        mode = .browse
        layouts = [:]
        comfortable = false
        lists = []
        receipts = []
        queries = []
        guard !id.isEmpty, id != ".", id != "..", !id.contains("/") else { return }
        let folder = TrovePaths.stateRoot().appendingPathComponent("workspaces", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
        directory = folder
        if let settings = read(Settings.self, folder.appendingPathComponent("layout.json")) {
            mode = settings.mode
            layouts = settings.layouts
            comfortable = settings.comfortable
        }
        if storage != nil {
            loading = true
            changes = NotificationCenter.default.publisher(for: WorkspaceStorage.changed).sink { [weak self] note in
                guard let self, note.object as? WorkspaceTaskStore !== self,
                      note.userInfo?["library"] as? String == self.libraryID else { return }
                self.reloadRecords()
            }
            reloadRecords()
        } else { restoreLegacy(folder) }
    }

    func restoreLegacy(_ folder: URL, preserveBackup: Bool = false) {
        let id = libraryID
        lists = (read([TaskContext].self, folder.appendingPathComponent("lists.json")) ?? []).filter { $0.libraryID == id }
        queries = (read([SavedQuerySnapshot].self, folder.appendingPathComponent("queries.json")) ?? []).filter { $0.libraryID == id }
        let history = folder.appendingPathComponent("history")
        let cutoff = Date().addingTimeInterval(-90 * 86_400)
        var kept: [TaskReceipt] = []
        for url in (try? FileManager.default.contentsOfDirectory(at: history, includingPropertiesForKeys: nil)) ?? [] where url.pathExtension == "json" {
            guard var task = read(TaskReceipt.self, url), task.libraryID == id else { continue }
            if task.isActive {
                for i in task.entries.indices where [.pending, .running].contains(task.entries[i].status) {
                    task.entries[i].status = .interrupted
                }
                if !preserveBackup { write(task, to: "history/" + url.lastPathComponent) }
            }
            if task.date < cutoff && !task.needsAttention {
                if !preserveBackup { try? FileManager.default.removeItem(at: url) }
            } else {
                kept.append(task)
            }
        }
        receipts = kept.sorted { $0.date > $1.date }
    }

    func remember(_ layout: WorkspaceLayout, for mode: WorkspaceMode) {
        layouts[mode.rawValue] = layout
        // A mode switch saves the outgoing snapshot and new mode together in didSet.
        if mode == self.mode { saveSettings() }
    }

    private func saveSettings() {
        write(Settings(mode: mode, layouts: layouts, comfortable: comfortable), to: "layout.json")
    }

    @discardableResult
    func addList(name: String, ids: [String]) -> TaskContext? {
        guard !libraryID.isEmpty else { return nil }
        let assets = OrderedAssetSet(ids)
        guard !assets.ids.isEmpty else { return nil }
        let record = TaskContext(libraryID: libraryID, name: name, assets: assets)
        lists.insert(record, at: 0)
        if db != nil { persist(record, kind: "list", id: record.id) }
        else { write(lists, to: "lists.json") }
        return record
    }

    func replaceList(id: String, ids: [String]) {
        guard let index = lists.firstIndex(where: { $0.id == id && $0.libraryID == libraryID }) else { return }
        let assets = OrderedAssetSet(ids)
        guard !assets.ids.isEmpty else { return }
        lists[index] = TaskContext(id: id, libraryID: libraryID, name: lists[index].name, assets: assets)
        if db != nil { persist(lists[index], kind: "list", id: id) }
        else { write(lists, to: "lists.json") }
    }

    func move(id: String, in listID: String, by delta: Int) {
        guard var ids = lists.first(where: { $0.id == listID })?.assets.ids, let index = ids.firstIndex(of: id),
              ids.indices.contains(index + delta) else { return }
        ids.swapAt(index, index + delta)
        replaceList(id: listID, ids: ids)
    }

    func removeList(id: String) {
        lists.removeAll { $0.id == id }
        if db != nil { submit { try $0.remove("list", id: id) } }
        else { write(lists, to: "lists.json") }
    }

    func saveQuery(_ query: SavedQuerySnapshot) {
        guard query.libraryID == libraryID, !libraryID.isEmpty else { return }
        queries.insert(query, at: 0)
        if db != nil { persist(query, kind: "query", id: query.id) }
        else { write(queries, to: "queries.json") }
    }

    func removeQuery(id: String) {
        if lastComparison?.queryID == id { lastComparison = nil }
        queries.removeAll { $0.id == id }
        if db != nil { submit { try $0.remove("query", id: id) } }
        else { write(queries, to: "queries.json") }
    }

    private func historyName(_ id: String) -> String {
        "history/" + Data(id.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_") + ".json"
    }

    /// Retain only the actual request's IDs. Resolve titles against current visibility when displayed.
    func recordCapture(_ importedIDs: [String], watched: Bool) -> [String] {
        var seen = Set<String>()
        let ids = importedIDs.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !ids.isEmpty else { return [] }
        let entries = ids.map { TaskEntry(assetID: $0, status: .success) }
        record(TaskReceipt(libraryID: libraryID, kind: .capture,
                           title: WorkText.t(watched ? "watch" : "capture"), entries: entries))
        return ids
    }

    func record(_ receipt: TaskReceipt) {
        guard !libraryID.isEmpty && receipt.libraryID == libraryID else { return }
        var receipt = receipt
        receipt.owner = WorkspaceStorage.process
        if let index = receipts.firstIndex(where: { $0.id == receipt.id }) {
            receipts[index] = receipt
        } else {
            receipts.insert(receipt, at: 0)
        }
        if db != nil { persist(receipt, kind: "task", id: receipt.id) }
        else { write(receipt, to: historyName(receipt.id)) }
    }

    func forgetTask(id: String) {
        guard let dir = directory, let old = receipts.first(where: { $0.id == id }), !old.isActive else { return }
        receipts.removeAll { $0.id == id }
        if db != nil { submit { try $0.remove("task", id: id) }; return }
        let url = dir.appendingPathComponent(historyName(id))
        io.async { try? FileManager.default.removeItem(at: url) }
    }
}

@MainActor
extension AppState {
    func toggleInboxBatch() async {
        guard scope == .inbox, workbench.pinningInbox == nil else { return }
        if workbench.inboxBatch != nil {
            workbench.inboxBatch = nil
            pendingScrollAnchor = captureActiveScrollAnchor()
            runQueryAndLayout()
        } else {
            guard let visible = VisibleQuery(self), visible.query.total > 0 else { return }
            workbench.pinningInbox = visible.query
            defer {
                if workbench.pinningInbox === visible.query { workbench.pinningInbox = nil }
            }
            let batch = await Task.detached(priority: .userInitiated) {
                visible.ids.read(visible.query).map { Set($0) }
            }.value
            guard scope == .inbox, visible.isCurrent(in: self) else { return }
            guard let batch else {
                showToast(WorkText.t("changed"), severity: .warning)
                return
            }
            workbench.inboxBatch = batch
        }
        restoreCanvasFocus()
    }

    func bindWorkspace(to id: String) {
        guard id != workbench.libraryID || libHandle !== workbench.db?.library else { return }
        workbench.onError = { [weak self] detail in
            self?.showToast(WorkText.t("localError") + " " + detail, severity: .warning)
        }
        workbench.modeChanged = { [weak self] previous, next in
            guard let self, !self.workbench.panelChangePending else { return }
            self.rememberCurrentWorkspace(previous)
            // AppKit may not have delivered the first resize yet. Let the pending
            // inspector transition finish, then apply only the last selection.
            if let wall = self.wallView, wall.workspaceColumns != 0 {
                self.workbench.panelChangePending = true
            } else {
                self.restoreWorkspace(next, opening: false)
            }
        }
        let storage = libHandle.map { WorkRecordDB(library: $0, libraryID: id) }
        review.bind(libraryID: id, storage: storage)
        review.onSave = { [weak workbench, weak review] value, expected in
            let key = value.key
            workbench?.submit(onFailure: { [weak review] message in
                review?.writeFailed(id: key, message: message)
            }) { db in
                var change = try WorkRecordDB.Change(value, kind: "review", id: key)
                change.expected = expected
                try db.write([change])
            }
        }
        workbench.onSessions = { [weak self] sessions in
            guard let self else { return }
            let previous = self.review.session
            let open = self.reviewingTask
            let detached = self.review.detached
            let lightbox = self.review.lightboxFromStage
            self.review.install(sessions, meta: self.extendedMeta)
            guard open, previous?.revision != self.review.session?.revision else { return }
            if self.review.session == nil || previous?.stage != self.review.session?.stage {
                self.compareItemIndices = nil
                self.surveyItemIndices = nil
                if detached { WorkspaceWindowManager.shared.detachedCompareIndices = nil }
            }
            if lightbox { self.closeLightbox() }
            if self.review.session != nil { self.showReviewPage() }
        }
        workbench.bind(libraryID: id, storage: storage)
        if !id.isEmpty { restoreWorkspace(workbench.mode, opening: true) }
    }

    func rememberCurrentWorkspace(_ previous: WorkspaceMode? = nil) {
        guard !workbench.libraryID.isEmpty, let libHandle else { return }
        let anchor = captureActiveScrollAnchor()
        let snapshot = WorkspaceLayout(
            sidebar: workbench.compactSidebar || (workbench.sidebarVisible ?? true),
            inspector: workbench.compactInspector || showInspector,
            sidebarWidth: workbench.sidebarWidth, inspectorWidth: workbench.inspectorWidth,
            layout: layoutMode.rawValue, lens: lensState.activeLens,
            anchorID: anchor.flatMap { libHandle.itemId(itemIdx: $0.itemIdx) },
            offset: anchor?.offsetY ?? 0, scope: WorkspaceLensState.scopeKey(for: scope))
        workbench.remember(snapshot, for: previous ?? workbench.mode)
    }

    func resizeWorkspace(to width: CGFloat) {
        workbench.windowWidth = width
        guard width > 0, libHandle != nil, width < 1000 || width >= 1024 else { return }
        applyWorkspacePanels(
            sidebar: workbench.compactSidebar ? true : workbench.sidebarVisible,
            inspector: workbench.compactInspector || showInspector
        )
    }

    private func applyWorkspacePanels(sidebar: Bool?, inspector: Bool) {
        let narrow = workbench.windowWidth > 0 && workbench.windowWidth < 1000
        let hidesSidebar = workbench.mode == .review || workbench.mode == .deliver
        workbench.compactSidebar = narrow && hidesSidebar && sidebar != false
        workbench.compactInspector = narrow && inspector
        let visibleSidebar = workbench.compactSidebar ? false : sidebar
        let visibleInspector = inspector && !narrow
        if workbench.sidebarVisible != visibleSidebar { workbench.sidebarVisible = visibleSidebar }
        if showInspector != visibleInspector {
            // A nil animation alone still lets the system inspector slide.
            var transaction = Transaction()
            transaction.disablesAnimations = !displayOptions.enableAnimations || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            withTransaction(transaction) { showInspector = visibleInspector }
        }
    }

    func finishWorkspacePanelChange() {
        guard workbench.panelChangePending else { return }
        workbench.panelChangePending = false
        restoreWorkspace(workbench.mode, opening: false)
    }

    private func restoreWorkspace(_ mode: WorkspaceMode, opening: Bool) {
        let hadSidebar = workbench.sidebarVisible ?? true
        let hadInspector = showInspector
        let snapshot = workbench.layouts[mode.rawValue]
        if let snapshot {
            workbench.sidebarWidth = snapshot.sidebarWidth
            workbench.inspectorWidth = snapshot.inspectorWidth
        }
        if snapshot != nil || !opening {
            applyWorkspacePanels(
                sidebar: snapshot?.sidebar ?? (workbench.compactSidebar || hadSidebar),
                inspector: snapshot?.inspector ?? (mode == .organize)
            )
        } else {
            resizeWorkspace(to: workbench.windowWidth)
        }
        guard !scope.isNonWallScope else { return }

        // Switching tools keeps the current canvas. Only reopening a library resumes
        // its saved position, which can be unrelated to the current batch of assets.
        if let snapshot, snapshot.scope == WorkspaceLensState.scopeKey(for: scope) {
            if opening, let id = snapshot.anchorID, let index = itemIndex(forItemId: id),
               !isItemHiddenInLockedVault(itemIdx: index) {
                pendingScrollAnchor = (index, snapshot.offset)
            }
            // A shared wall keeps its current layout. Lists and distinct professional
            // lenses still restore their own presentation when switching workspaces.
            if !fontLensState.hasActiveFontFilters && !videoLensState.isAnyFilterActive,
               let layout = WallLayoutMode(rawValue: snapshot.layout),
               snapshot.lens != lensState.activeLens ||
               (layout != layoutMode && (opening || layout == .list || layoutMode == .list)) {
                if !opening { pendingScrollAnchor = captureActiveScrollAnchor() }
                let oldLens = lensState.resolvedLens
                workbench.fittedColumns = 0
                displayOptions.layoutMode = layout
                lensState.setLens(snapshot.lens, for: scope, fallbackLayoutMode: layout)
                releaseLensCachesIfExited(from: oldLens, to: lensState.resolvedLens)
                if !opening { recomputeLayoutOnly(animateTransition: false) }
            }
        }
        guard !opening else { return }
        if hadSidebar != (workbench.sidebarVisible ?? true) || hadInspector != showInspector {
            wallView?.beginWorkspaceResize()
        }
        restoreCanvasFocus()
    }
}

extension WorkspaceTaskStore {
    /// The Rust rename response identifies each completed item independently from validation failures.
    @discardableResult
    func recordRename(_ pairs: [(String, String)], skipped: [BatchRenamePreviewRow] = [],
                      response: [String: Any]?, error: String?) -> Int {
        let data = FFIJSON.unwrapData(response ?? [:])
        let succeeded = Set((data["items"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
        var failures: [String: String] = [:]
        for failure in data["failed"] as? [[String: Any]] ?? [] {
            if let id = failure["id"] as? String { failures[id] = failure["reason"] as? String ?? WorkText.t("failed") }
        }
        var entries = pairs.map { id, name in
            let success = succeeded.contains(id)
            return TaskEntry(assetID: id, title: name, status: success ? .success : .failed,
                             detail: success ? "" : (failures[id] ?? error ?? WorkText.t("noReceipt")))
        }
        entries += skipped.map {
            TaskEntry(assetID: $0.id, title: $0.oldName, status: .skipped, detail: $0.conflict ?? WorkText.t("unchanged"))
        }
        record(TaskReceipt(libraryID: libraryID, kind: .rename, title: WorkText.t("rename"), entries: entries))
        return succeeded.count
    }
}
