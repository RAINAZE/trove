import AppKit
import Combine
import Foundation

// MARK: - SP-1 Branchable Memex Visual Trails Models (Schema v4 `visual_trails` & `trail_steps`)

struct VisualTrailStep: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var trailId: String
    var parentStepId: String?
    var assetId: String?
    var refId: String?
    var anchorUri: String
    var note: String
    var sortOrder: Int
    var createdAtMs: Int64

    init(
        id: String = "ts_\(UUID().uuidString.prefix(10))",
        trailId: String,
        parentStepId: String? = nil,
        assetId: String? = nil,
        refId: String? = nil,
        anchorUri: String = "",
        note: String = "",
        sortOrder: Int = 0,
        createdAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0)
    ) {
        self.id = id
        self.trailId = trailId
        self.parentStepId = parentStepId
        self.assetId = assetId
        self.refId = refId
        self.anchorUri = anchorUri
        self.note = note
        self.sortOrder = sortOrder
        self.createdAtMs = createdAtMs
    }

    struct QuerySnapshot: Equatable, Sendable {
        var searchText: String = ""
        var isSemantic: Bool = false
        var colorHex: String? = nil
        var harmonyHexes: [String] = []
        var minRating: Int? = nil
        var exactRating: Int? = nil
        var triageRaw: String? = nil
        var formatKey: String? = nil
        var domainRaw: String? = nil
        var dateRangeRaw: String? = nil
        var scopeKind: String? = nil
        var scopeValue: String? = nil

        var summaryLabel: String {
            var parts: [String] = []
            if !searchText.isEmpty {
                parts.append(isSemantic ? "~\(searchText)" : searchText)
            }
            if let r = exactRating {
                parts.append(r == 0 ? TroveL10n.t("filterbar.rating.unrated", fallback: "未评分") : "★\(r)")
            } else if let r = minRating {
                parts.append("★\(r)+")
            }
            if let c = colorHex, !c.isEmpty {
                parts.append(c)
            }
            for h in harmonyHexes where !h.isEmpty {
                parts.append("+\(h)")
            }
            if let t = triageRaw, !t.isEmpty {
                let parsedFlag: TriageFlag? = Int(t).flatMap(TriageFlag.init(rawValue:))
                    ?? (t == "pick" ? TriageFlag.pick : (t == "reject" ? TriageFlag.reject : (t == "none" ? TriageFlag.none : nil)))
                switch parsedFlag {
                case .some(.pick):
                    parts.append(TroveL10n.t("filterbar.triage.pick", fallback: "精选"))
                case .some(.reject):
                    parts.append(TroveL10n.t("filterbar.triage.reject", fallback: "淘汰"))
                case .some(.none):
                    parts.append(TroveL10n.t("filterbar.triage.unflagged", fallback: "未标记"))
                case nil:
                    break
                }
            }
            if let f = formatKey, !f.isEmpty {
                parts.append(f.uppercased())
            }
            if let d = domainRaw, !d.isEmpty {
                parts.append(d)
            }
            if let dr = dateRangeRaw, !dr.isEmpty {
                parts.append(dr)
            }
            return parts.joined(separator: " · ")
        }
    }

    var isQueryStep: Bool {
        (assetId?.isEmpty ?? true) && anchorUri.hasPrefix("trove://query")
    }

    var parsedQuerySnapshot: QuerySnapshot? {
        guard anchorUri.hasPrefix("trove://query") else { return nil }
        guard let comps = URLComponents(string: anchorUri) else {
            if anchorUri.hasPrefix("trove://query?q=") {
                let raw = String(anchorUri.dropFirst("trove://query?q=".count))
                return QuerySnapshot(searchText: raw.removingPercentEncoding ?? raw)
            }
            return nil
        }
        var snap = QuerySnapshot()
        for item in comps.queryItems ?? [] {
            let val = item.value ?? ""
            switch item.name {
            case "q": snap.searchText = val
            case "mode": snap.isSemantic = (val == "semantic")
            case "color": snap.colorHex = val.isEmpty ? nil : val
            case "harmony":
                snap.harmonyHexes = val.split(separator: ",").map(String.init).filter { !$0.isEmpty }
            case "minRating": snap.minRating = Int(val)
            case "exactRating": snap.exactRating = Int(val)
            case "triage": snap.triageRaw = val.isEmpty ? nil : val
            case "format": snap.formatKey = val.isEmpty ? nil : val
            case "domain": snap.domainRaw = val.isEmpty ? nil : val
            case "date": snap.dateRangeRaw = val.isEmpty ? nil : val
            case "scopeKind": snap.scopeKind = val.isEmpty ? nil : val
            case "scopeVal": snap.scopeValue = val.isEmpty ? nil : val
            default: break
            }
        }
        return snap
    }

    var queryTextFromAnchor: String? {
        if let snap = parsedQuerySnapshot {
            let summary = snap.summaryLabel
            if !summary.isEmpty { return summary }
            if !snap.searchText.isEmpty { return snap.searchText }
        }
        guard anchorUri.hasPrefix("trove://query?q=") else { return nil }
        let raw = String(anchorUri.dropFirst("trove://query?q=".count))
        return raw.removingPercentEncoding ?? raw
    }

    @MainActor
    static func buildQueryAnchorURI(from appState: AppState) -> String? {
        let q = appState.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let f = appState.filters
        let harmony = appState.searchDSL.harmonyColorHexes
        let hasAnyState = !q.isEmpty
            || appState.searchMode == .semantic
            || f.isActive
            || !harmony.isEmpty || appState.scope != .all || appState.cloudFilterMode != .all
            || appState.hasActiveSemanticExclusion || appState.videoLensState.isAnyFilterActive
            || appState.fontLensState.hasActiveFontFilters
        guard hasAnyState, appState.supportsLocalQuery,
              let encoded = SavedQuerySnapshot(appState).anchorValue() else { return nil }

        var comps = URLComponents()
        comps.scheme = "trove"
        comps.host = "query"
        var items: [URLQueryItem] = []
        if !q.isEmpty { items.append(URLQueryItem(name: "q", value: q)) }
        if appState.searchMode == .semantic { items.append(URLQueryItem(name: "mode", value: "semantic")) }
        if let c = f.colorHex, !c.isEmpty { items.append(URLQueryItem(name: "color", value: c)) }
        if !harmony.isEmpty { items.append(URLQueryItem(name: "harmony", value: harmony.joined(separator: ","))) }
        if let mr = f.minRating { items.append(URLQueryItem(name: "minRating", value: "\(mr)")) }
        if let er = f.exactRating { items.append(URLQueryItem(name: "exactRating", value: "\(er)")) }
        if let tr = f.triageFilter { items.append(URLQueryItem(name: "triage", value: String(tr.rawValue))) }
        if let fk = f.formatKey, !fk.isEmpty { items.append(URLQueryItem(name: "format", value: fk)) }
        if let dom = f.domain { items.append(URLQueryItem(name: "domain", value: dom.wireKey)) }
        if let dr = f.dateRange { items.append(URLQueryItem(name: "date", value: dr.rawValue)) }
        switch appState.scope {
        case .folder(let fid):
            items.append(URLQueryItem(name: "scopeKind", value: "folder"))
            items.append(URLQueryItem(name: "scopeVal", value: fid))
        case .tag(let t):
            items.append(URLQueryItem(name: "scopeKind", value: "tag"))
            items.append(URLQueryItem(name: "scopeVal", value: t))
        case .smartFolder(let sfid):
            items.append(URLQueryItem(name: "scopeKind", value: "smart"))
            items.append(URLQueryItem(name: "scopeVal", value: sfid))
        default:
            break
        }
        items.append(URLQueryItem(name: "state", value: encoded))
        comps.queryItems = items
        return comps.url?.absoluteString
    }

    static func parse(dict: [String: Any], fallbackTrailId: String) -> VisualTrailStep? {
        guard let id = FFIJSON.nonEmptyStr(dict, "id") else { return nil }
        let trailId = FFIJSON.nonEmptyStr(dict, "trailId", "trail_id") ?? fallbackTrailId
        let parentId = FFIJSON.nonEmptyStr(dict, "parentStepId", "parent_step_id")
        let assetId = FFIJSON.nonEmptyStr(dict, "assetId", "asset_id")
        let refId = FFIJSON.nonEmptyStr(dict, "refId", "ref_id")
        let anchorUri = FFIJSON.str(dict, "anchorUri", "anchor_uri") ?? ""
        let note = FFIJSON.str(dict, "note") ?? ""
        let sortOrder = FFIJSON.int(dict, "sortOrder", "sort_order") ?? 0
        let createdAt = FFIJSON.int64(dict, "createdAtMs", "created_at_ms") ?? Int64(Date().timeIntervalSince1970 * 1000.0)
        return VisualTrailStep(
            id: id,
            trailId: trailId,
            parentStepId: parentId,
            assetId: assetId,
            refId: refId,
            anchorUri: anchorUri,
            note: note,
            sortOrder: sortOrder,
            createdAtMs: createdAt
        )
    }
}

struct VisualTrailRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String
    var name: String
    var description: String
    var createdAtMs: Int64
    var updatedAtMs: Int64
    var steps: [VisualTrailStep]

    init(
        id: String = "tr_\(UUID().uuidString.prefix(10))",
        name: String,
        description: String = "",
        createdAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0),
        updatedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0),
        steps: [VisualTrailStep] = []
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.steps = steps
    }

    static func parse(dict: [String: Any]) -> VisualTrailRecord? {
        guard let id = FFIJSON.nonEmptyStr(dict, "id") else { return nil }
        let name = FFIJSON.nonEmptyStr(dict, "name", "title") ?? id
        let desc = FFIJSON.str(dict, "description") ?? ""
        let created = FFIJSON.int64(dict, "createdAtMs", "created_at_ms") ?? Int64(Date().timeIntervalSince1970 * 1000.0)
        let updated = FFIJSON.int64(dict, "updatedAtMs", "updated_at_ms") ?? created
        let rawSteps = FFIJSON.dictArray(dict, "steps", "trail_steps", "trailSteps") ?? []
        let parsedSteps = rawSteps.compactMap { VisualTrailStep.parse(dict: $0, fallbackTrailId: id) }
            .sorted { a, b in
                if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
                return a.createdAtMs < b.createdAtMs
            }
        return VisualTrailRecord(
            id: id,
            name: name,
            description: desc,
            createdAtMs: created,
            updatedAtMs: updated,
            steps: parsedSteps
        )
    }
}

struct VisualTrailTreeRow: Identifiable, Equatable, Sendable {
    var id: String { step.id }
    let step: VisualTrailStep
    let depth: Int
    let childCount: Int
    let isBranchRoot: Bool
}

// MARK: - Standalone ObservableObject Store (Zero New AppState @Published)

@MainActor
final class VisualTrailsStore: ObservableObject {
    static let shared = VisualTrailsStore()

    private final class WeakWindowEntry {
        weak var appState: AppState?
        let store: VisualTrailsStore
        init(appState: AppState, store: VisualTrailsStore) {
            self.appState = appState
            self.store = store
        }
    }
    private static var perAppStateStores: [ObjectIdentifier: WeakWindowEntry] = [:]

    /// Returns a per-window `VisualTrailsStore` isolated to `appState` so multi-window workspaces never cross-contaminate.
    static func store(for appState: AppState) -> VisualTrailsStore {
        let key = ObjectIdentifier(appState)
        if let entry = perAppStateStores[key], entry.appState === appState {
            return entry.store
        }
        // Reclaim dead entries opportunistically
        perAppStateStores = perAppStateStores.filter { $0.value.appState != nil }
        let created = VisualTrailsStore()
        perAppStateStores[key] = WeakWindowEntry(appState: appState, store: created)
        return created
    }

    @Published private(set) var trails: [VisualTrailRecord] = []
    @Published var activeTrailId: String? = nil
    @Published var branchParentStepId: String? = nil
    @Published var isAutoRecording: Bool = false
    @Published var isLoading: Bool = false
    @Published var lastError: String? = nil
    @Published private(set) var revision: UInt64 = 0

    private var autoRecordQueryWork: DispatchWorkItem? = nil

    private struct FetchFailure: Error, Sendable {
        let message: String
    }

    private var boundLibKey: String = ""
    private var loadTask: Task<Void, Never>? = nil
    private static var didPurgeLegacyDefaults: Bool = false
    private static let legacyDefaultsPrefix = "trove.visualTrails.cache.v1."

    private static var cacheDirectoryURL: URL {
        TrovePaths.stateRoot().appendingPathComponent("visual_trails_cache", isDirectory: true)
    }

    private static func cacheFileURL(libKey: String) -> URL {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let safe = String(libKey.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return cacheDirectoryURL.appendingPathComponent("\(safe.isEmpty ? "default" : safe).json")
    }

    /// One-time migration/purge of stale pre-v1.0 `UserDefaults` cache entries into `STATE_DIR/visual_trails_cache/`.
    /// Strictly skipped when `TROVE_STATE_DIR` is overridden so isolated/test runs never touch host `UserDefaults`.
    private static func purgeLegacyUserDefaultsCacheIfAppropriate() {
        guard !didPurgeLegacyDefaults else { return }
        didPurgeLegacyDefaults = true
        if let customState = ProcessInfo.processInfo.environment["TROVE_STATE_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !customState.isEmpty
        {
            return
        }
        let ud = UserDefaults.standard
        let legacyKeys = ud.dictionaryRepresentation().keys.filter { $0.hasPrefix(legacyDefaultsPrefix) }
        guard !legacyKeys.isEmpty else { return }
        let fm = FileManager.default
        let dir = cacheDirectoryURL
        for key in legacyKeys {
            let libKey = String(key.dropFirst(legacyDefaultsPrefix.count))
            if !libKey.isEmpty,
               let data = ud.data(forKey: key),
               let decoded = try? JSONDecoder().decode([VisualTrailRecord].self, from: data),
               !decoded.isEmpty
            {
                let dst = cacheFileURL(libKey: libKey)
                if !fm.fileExists(atPath: dst.path) {
                    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    TrovePaths.markExcludedFromBackup(dir)
                    try? data.write(to: dst, options: .atomic)
                }
            }
            ud.removeObject(forKey: key)
        }
    }

    init() {}

    var activeTrail: VisualTrailRecord? {
        if let aid = activeTrailId, let hit = trails.first(where: { $0.id == aid }) {
            return hit
        }
        return trails.first
    }

    // MARK: - Load & Sync from Rust Schema v4 (`trails` / `trail:<id>`)

    func reload(for appState: AppState, force: Bool = false) {
        let libKey = appState.libraryPath.isEmpty
            ? "default"
            : TrovePaths.libraryKey(for: URL(fileURLWithPath: appState.libraryPath))
        let libChanged = (boundLibKey != libKey)
        if !force && !libChanged && !trails.isEmpty && lastError == nil {
            return
        }
        boundLibKey = libKey
        loadTask?.cancel()
        lastError = nil

        if let cached = loadLocalFallback(libKey: libKey), !cached.isEmpty {
            trails = cached
            if libChanged || activeTrailId == nil || !cached.contains(where: { $0.id == activeTrailId }) {
                activeTrailId = cached.first?.id
                branchParentStepId = nil
            }
        } else if libChanged || force {
            // Immediately clear previous library's trails so cross-library data never leaks!
            trails = []
            activeTrailId = nil
            branchParentStepId = nil
        }

        guard let lib = appState.libHandle else {
            isLoading = false
            mirrorToSharedIfNeeded(libKey: libKey)
            return
        }
        isLoading = true
        mirrorToSharedIfNeeded(libKey: libKey)
        let loadErrFallback = TroveL10n.t("trails.error.load_failed", fallback: "无法从资源库读取视觉轨迹。")
        loadTask = Task.detached(priority: .userInitiated) {
            let result = Self.fetchAllTrailsFromSQLite(lib: lib, fallbackError: loadErrFallback)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self.boundLibKey == libKey else { return }
                self.isLoading = false
                switch result {
                case .success(let fetched):
                    self.lastError = nil
                    self.trails = fetched
                    if self.activeTrailId == nil || !fetched.contains(where: { $0.id == self.activeTrailId }) {
                        self.activeTrailId = fetched.first?.id
                    }
                    self.saveLocalFallback(fetched, libKey: libKey)
                    self.revision &+= 1
                    self.mirrorToSharedIfNeeded(libKey: libKey)
                case .failure(let err):
                    self.lastError = err.message
                    self.mirrorToSharedIfNeeded(libKey: libKey)
                }
            }
        }
    }

    /// Keeps `VisualTrailsStore.shared` synced for legacy observers (e.g., `SidebarView` trail count badge).
    private func mirrorToSharedIfNeeded(libKey: String) {
        guard self !== Self.shared else { return }
        let shared = Self.shared
        shared.boundLibKey = libKey
        shared.trails = self.trails
        shared.activeTrailId = self.activeTrailId
        shared.branchParentStepId = self.branchParentStepId
        shared.isLoading = self.isLoading
        shared.lastError = self.lastError
        shared.revision &+= 1
    }

    private nonisolated static func extractErrorMessage(from res: [String: Any]?, fallback: String) -> String {
        guard let res else { return fallback }
        if let msg = FFIJSON.nonEmptyStr(res, "message", "error_message", "detail") {
            return msg
        }
        if let errStr = FFIJSON.nonEmptyStr(res, "error") {
            return errStr
        }
        if let errDict = res["error"] as? [String: Any],
           let nested = FFIJSON.nonEmptyStr(errDict, "message", "detail", "code")
        {
            return nested
        }
        return fallback
    }

    private nonisolated static func fetchAllTrailsFromSQLite(
        lib: TroveLibraryHandle,
        fallbackError: String
    ) -> Result<[VisualTrailRecord], FetchFailure> {
        let raw = lib.workflowGet(section: "trails")
        guard let raw, FFIJSON.isSuccess(raw) else {
            return .failure(FetchFailure(message: extractErrorMessage(from: raw, fallback: fallbackError)))
        }
        let data = FFIJSON.unwrapData(raw)
        guard let rows = FFIJSON.dictArray(data, "trails", "items", "visual_trails") else {
            return .failure(FetchFailure(message: fallbackError))
        }
        var results: [VisualTrailRecord] = []
        results.reserveCapacity(rows.count)
        for row in rows {
            guard var trail = VisualTrailRecord.parse(dict: row) else { continue }
            // Fetch detailed steps for each trail if the summary list omitted steps
            if trail.steps.isEmpty,
               let detailRaw = lib.workflowGet(section: "trail:\(trail.id)"),
               FFIJSON.isSuccess(detailRaw)
            {
                let dData = FFIJSON.unwrapData(detailRaw)
                if let stepsArr = FFIJSON.dictArray(dData, "steps", "trail_steps", "trailSteps") {
                    trail.steps = stepsArr.compactMap { VisualTrailStep.parse(dict: $0, fallbackTrailId: trail.id) }
                        .sorted { a, b in
                            if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
                            return a.createdAtMs < b.createdAtMs
                        }
                } else if let nested = FFIJSON.dict(dData, "trail"),
                          let full = VisualTrailRecord.parse(dict: nested)
                {
                    trail = full
                }
            }
            results.append(trail)
        }
        results.sort { $0.updatedAtMs > $1.updatedAtMs }
        return .success(results)
    }

    // MARK: - Backlink Lookup (Used by Universal Inspector Appearances Card)

    func trailsContaining(assetId: String) -> [(trail: VisualTrailRecord, stepCount: Int)] {
        guard !assetId.isEmpty else { return [] }
        var out: [(VisualTrailRecord, Int)] = []
        for t in trails {
            let cnt = t.steps.filter { $0.assetId == assetId }.count
            if cnt > 0 {
                out.append((t, cnt))
            }
        }
        return out
    }

    // MARK: - Tree Flattening for Branching Memex Display

    static func flattenedTreeRows(for trail: VisualTrailRecord) -> [VisualTrailTreeRow] {
        let steps = trail.steps
        guard !steps.isEmpty else { return [] }
        let idSet = Set(steps.map(\.id))
        var childrenByParent: [String: [VisualTrailStep]] = [:]
        var roots: [VisualTrailStep] = []

        for step in steps {
            if let pid = step.parentStepId, !pid.isEmpty, idSet.contains(pid), pid != step.id {
                childrenByParent[pid, default: []].append(step)
            } else {
                roots.append(step)
            }
        }

        var rows: [VisualTrailTreeRow] = []
        rows.reserveCapacity(steps.count)
        var visited = Set<String>()

        func dfs(_ node: VisualTrailStep, depth: Int, isBranchRoot: Bool) {
            guard visited.insert(node.id).inserted else { return }
            let kids = (childrenByParent[node.id] ?? []).sorted { a, b in
                if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
                return a.createdAtMs < b.createdAtMs
            }
            rows.append(VisualTrailTreeRow(
                step: node,
                depth: min(8, depth),
                childCount: kids.count,
                isBranchRoot: isBranchRoot
            ))
            for (idx, child) in kids.enumerated() {
                // Primary continuation stays at same visual depth unless parent forked (>= 2 children)
                let nextDepth = kids.count > 1 ? (depth + 1) : depth
                dfs(child, depth: nextDepth, isBranchRoot: kids.count > 1 && idx > 0)
            }
        }

        for r in roots.sorted(by: { $0.sortOrder < $1.sortOrder }) {
            dfs(r, depth: 0, isBranchRoot: false)
        }
        // Catch any cycle orphans defensively
        for s in steps where !visited.contains(s.id) {
            dfs(s, depth: 0, isBranchRoot: false)
        }
        return rows
    }

    // MARK: - Trail & Step Mutations (`trail.*` / `trail_step.*`)

    @discardableResult
    func createTrail(name: String, description: String = "", appState: AppState) -> VisualTrailRecord? {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return nil
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty
            ? TroveL10n.f("trails.default_name", fallback: "视觉轨迹 %d", trails.count + 1)
            : trimmed
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let trail = VisualTrailRecord(
            id: "tr_\(UUID().uuidString.prefix(10))",
            name: finalName,
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            createdAtMs: nowMs,
            updatedAtMs: nowMs,
            steps: []
        )
        trails.insert(trail, at: 0)
        activeTrailId = trail.id
        branchParentStepId = nil
        revision &+= 1
        persistLocalMirror(for: appState)

        if let lib = appState.libHandle {
            let payload: [String: Any] = [
                "id": trail.id,
                "name": trail.name,
                "description": trail.description,
                "createdAtMs": trail.createdAtMs,
                "created_at_ms": trail.createdAtMs,
                "updatedAtMs": trail.updatedAtMs,
                "updated_at_ms": trail.updatedAtMs,
            ]
            let libKey = boundLibKey
            let fallbackErr = TroveL10n.t("trails.error.save_failed", fallback: "无法保存视觉轨迹更改。")
            Task.detached(priority: .utility) {
                let res = lib.workflowMutate(op: "trail.create", payload: payload)
                let errMsg = FFIJSON.isSuccess(res) ? nil : Self.extractErrorMessage(from: res, fallback: fallbackErr)
                await MainActor.run {
                    guard self.boundLibKey == libKey else { return }
                    self.lastError = errMsg
                    self.mirrorToSharedIfNeeded(libKey: libKey)
                }
            }
        }
        return trail
    }

    func updateTrail(id: String, name: String, description: String, appState: AppState) {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard let idx = trails.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        trails[idx].name = trimmed
        trails[idx].description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        trails[idx].updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        revision &+= 1
        persistLocalMirror(for: appState)

        if let lib = appState.libHandle {
            let t = trails[idx]
            let libKey = boundLibKey
            let fallbackErr = TroveL10n.t("trails.error.save_failed", fallback: "无法保存视觉轨迹更改。")
            Task.detached(priority: .utility) {
                let res = lib.workflowMutate(
                    op: "trail.update",
                    payload: [
                        "id": t.id,
                        "trailId": t.id,
                        "trail_id": t.id,
                        "name": t.name,
                        "description": t.description,
                        "updatedAtMs": t.updatedAtMs,
                        "updated_at_ms": t.updatedAtMs,
                    ]
                )
                let errMsg = FFIJSON.isSuccess(res) ? nil : Self.extractErrorMessage(from: res, fallback: fallbackErr)
                await MainActor.run {
                    guard self.boundLibKey == libKey else { return }
                    self.lastError = errMsg
                    self.mirrorToSharedIfNeeded(libKey: libKey)
                }
            }
        }
    }

    func deleteTrail(id: String, appState: AppState) {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        trails.removeAll { $0.id == id }
        if activeTrailId == id {
            activeTrailId = trails.first?.id
            branchParentStepId = nil
        }
        revision &+= 1
        persistLocalMirror(for: appState)

        if let lib = appState.libHandle {
            let libKey = boundLibKey
            let fallbackErr = TroveL10n.t("trails.error.save_failed", fallback: "无法保存视觉轨迹更改。")
            Task.detached(priority: .utility) {
                let res = lib.workflowMutate(
                    op: "trail.delete",
                    payload: ["id": id, "trailId": id, "trail_id": id]
                )
                let errMsg = FFIJSON.isSuccess(res) ? nil : Self.extractErrorMessage(from: res, fallback: fallbackErr)
                await MainActor.run {
                    guard self.boundLibKey == libKey else { return }
                    self.lastError = errMsg
                    self.mirrorToSharedIfNeeded(libKey: libKey)
                }
            }
        }
    }

    @discardableResult
    func addStep(
        toTrailId trailId: String? = nil,
        parentStepId: String? = nil,
        assetId: String?,
        anchorUri: String? = nil,
        note: String = "",
        appState: AppState
    ) -> VisualTrailStep? {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return nil
        }
        if let aid = assetId, !aid.isEmpty, appState.isItemHiddenInLockedVault(itemId: aid) {
            appState.showLockedVaultBlockedToast()
            return nil
        }

        let targetTrail: VisualTrailRecord
        if let tid = trailId ?? activeTrailId, let hit = trails.first(where: { $0.id == tid }) {
            targetTrail = hit
        } else if let created = createTrail(
            name: TroveL10n.t("trails.default_first_name", fallback: "灵感探索轨迹"),
            appState: appState
        ) {
            targetTrail = created
        } else {
            return nil
        }

        guard let tIdx = trails.firstIndex(where: { $0.id == targetTrail.id }) else { return nil }
        let resolvedParent = parentStepId ?? branchParentStepId ?? trails[tIdx].steps.last?.id
        let nextOrder = (trails[tIdx].steps.map(\.sortOrder).max() ?? -1) + 1
        let resolvedUri: String = {
            if let u = anchorUri, !u.isEmpty { return u }
            if let aid = assetId, !aid.isEmpty { return "trove://asset/\(aid)" }
            return ""
        }()
        let step = VisualTrailStep(
            id: "ts_\(UUID().uuidString.prefix(10))",
            trailId: targetTrail.id,
            parentStepId: resolvedParent,
            assetId: assetId,
            refId: nil,
            anchorUri: resolvedUri,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            sortOrder: nextOrder
        )
        trails[tIdx].steps.append(step)
        trails[tIdx].updatedAtMs = step.createdAtMs
        branchParentStepId = step.id
        revision &+= 1
        persistLocalMirror(for: appState)

        if let lib = appState.libHandle {
            var payload: [String: Any] = [
                "id": step.id,
                "trailId": step.trailId,
                "trail_id": step.trailId,
                "anchorUri": step.anchorUri,
                "anchor_uri": step.anchorUri,
                "note": step.note,
                "sortOrder": step.sortOrder,
                "sort_order": step.sortOrder,
                "createdAtMs": step.createdAtMs,
                "created_at_ms": step.createdAtMs,
            ]
            if let pid = step.parentStepId {
                payload["parentStepId"] = pid
                payload["parent_step_id"] = pid
            }
            if let aid = step.assetId, !aid.isEmpty {
                payload["assetId"] = aid
                payload["asset_id"] = aid
            }
            let libKey = boundLibKey
            let fallbackErr = TroveL10n.t("trails.error.save_failed", fallback: "无法保存视觉轨迹更改。")
            Task.detached(priority: .utility) {
                let res = lib.workflowMutate(op: "trail_step.add", payload: payload)
                let errMsg = FFIJSON.isSuccess(res) ? nil : Self.extractErrorMessage(from: res, fallback: fallbackErr)
                await MainActor.run {
                    guard self.boundLibKey == libKey else { return }
                    self.lastError = errMsg
                    self.mirrorToSharedIfNeeded(libKey: libKey)
                }
            }
        }
        return step
    }

    // MARK: - W11 Auto-Record Exploration Session & Rich Query Replay

    func ensureLoaded(for appState: AppState) {
        reload(for: appState, force: false)
    }

    func autoRecordAssetIfActive(assetId: String, note: String = "", appState: AppState) {
        guard isAutoRecording, appState.isWritable, !assetId.isEmpty else { return }
        guard !appState.isItemHiddenInLockedVault(itemId: assetId) else { return }
        ensureLoaded(for: appState)
        if let active = activeTrail, active.steps.last?.assetId == assetId {
            return
        }
        _ = addStep(assetId: assetId, note: note, appState: appState)
    }

    func autoRecordQueryIfActive(appState: AppState) {
        guard isAutoRecording, appState.isWritable else { return }
        guard let uri = VisualTrailStep.buildQueryAnchorURI(from: appState) else { return }
        autoRecordQueryWork?.cancel()
        let work = DispatchWorkItem { [weak self, weak appState] in
            guard let self, let appState, self.isAutoRecording, appState.isWritable else { return }
            self.ensureLoaded(for: appState)
            guard let liveUri = VisualTrailStep.buildQueryAnchorURI(from: appState), liveUri == uri else { return }
            if let active = self.activeTrail, active.steps.last?.anchorUri == liveUri {
                return
            }
            _ = self.addStep(assetId: nil, anchorUri: liveUri, note: "", appState: appState)
        }
        autoRecordQueryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.15, execute: work)
    }

    func replayQueryStep(_ step: VisualTrailStep, on appState: AppState) {
        if let field = URLComponents(string: step.anchorUri)?.queryItems?.first(where: { $0.name == "state" }) {
            guard let encoded = field.value, let data = Data(base64Encoded: encoded),
                  let saved = try? JSONDecoder().decode(SavedQuerySnapshot.self, from: data) else {
                appState.showToast(WorkText.t("invalid"), severity: .warning)
                return
            }
            saved.apply(to: appState)
            return
        }
        guard let snap = step.parsedQuerySnapshot else {
            if let q = step.queryTextFromAnchor, !q.isEmpty {
                appState.searchMode = .keyword
                appState.searchText = q
                appState.setScope(.all, pushHistory: true)
                appState.runQueryAndLayout()
            }
            return
        }
        var nextFilters = ActiveFilters()
        nextFilters.colorHex = snap.colorHex
        nextFilters.minRating = snap.minRating
        nextFilters.exactRating = snap.exactRating
        if let tr = snap.triageRaw {
            nextFilters.triageFilter = Int(tr).flatMap(TriageFlag.init(rawValue:))
                ?? (tr == "pick" ? TriageFlag.pick : (tr == "reject" ? TriageFlag.reject : (tr == "none" ? TriageFlag.none : nil)))
        }
        nextFilters.formatKey = snap.formatKey
        if let dom = snap.domainRaw {
            nextFilters.domain = AssetDomain.allCases.first(where: { $0.wireKey == dom })
        }
        if let dr = snap.dateRangeRaw {
            nextFilters.dateRange = DateRangeFilter(rawValue: dr)
        }
        appState.filters = nextFilters
        appState.searchDSL.harmonyColorHexes = Array(snap.harmonyHexes.prefix(2))
        appState.searchText = snap.searchText
        appState.searchMode = snap.isSemantic ? .semantic : .keyword
        appState.activeWhitelistIds = nil
        appState.activeSimilarityBanner = nil

        let targetScope: SidebarScope
        switch snap.scopeKind {
        case "folder":
            if let v = snap.scopeValue, !v.isEmpty { targetScope = .folder(v) } else { targetScope = .all }
        case "tag":
            if let v = snap.scopeValue, !v.isEmpty { targetScope = .tag(v) } else { targetScope = .all }
        case "smart":
            if let v = snap.scopeValue, !v.isEmpty { targetScope = .smartFolder(v) } else { targetScope = .all }
        default:
            targetScope = .all
        }
        appState.setScope(targetScope, pushHistory: true)
        if snap.isSemantic && !snap.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            appState.runSemanticSearch()
        } else {
            appState.runQueryAndLayout()
        }
    }

    func updateStepNote(trailId: String, stepId: String, note: String, appState: AppState) {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard let tIdx = trails.firstIndex(where: { $0.id == trailId }),
              let sIdx = trails[tIdx].steps.firstIndex(where: { $0.id == stepId })
        else { return }
        let clean = note.trimmingCharacters(in: .whitespacesAndNewlines)
        trails[tIdx].steps[sIdx].note = clean
        trails[tIdx].updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        revision &+= 1
        persistLocalMirror(for: appState)

        if let lib = appState.libHandle {
            let libKey = boundLibKey
            let fallbackErr = TroveL10n.t("trails.error.save_failed", fallback: "无法保存视觉轨迹更改。")
            Task.detached(priority: .utility) {
                let res = lib.workflowMutate(
                    op: "trail_step.update",
                    payload: [
                        "id": stepId,
                        "stepId": stepId,
                        "step_id": stepId,
                        "trailId": trailId,
                        "trail_id": trailId,
                        "note": clean,
                    ]
                )
                let errMsg = FFIJSON.isSuccess(res) ? nil : Self.extractErrorMessage(from: res, fallback: fallbackErr)
                await MainActor.run {
                    guard self.boundLibKey == libKey else { return }
                    self.lastError = errMsg
                    self.mirrorToSharedIfNeeded(libKey: libKey)
                }
            }
        }
    }

    func deleteStep(trailId: String, stepId: String, appState: AppState) {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard let tIdx = trails.firstIndex(where: { $0.id == trailId }) else { return }
        trails[tIdx].steps.removeAll { $0.id == stepId }
        for i in trails[tIdx].steps.indices where trails[tIdx].steps[i].parentStepId == stepId {
            trails[tIdx].steps[i].parentStepId = nil
        }
        if branchParentStepId == stepId {
            branchParentStepId = trails[tIdx].steps.last?.id
        }
        trails[tIdx].updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        revision &+= 1
        persistLocalMirror(for: appState)

        if let lib = appState.libHandle {
            let libKey = boundLibKey
            let fallbackErr = TroveL10n.t("trails.error.save_failed", fallback: "无法保存视觉轨迹更改。")
            Task.detached(priority: .utility) {
                let res = lib.workflowMutate(
                    op: "trail_step.delete",
                    payload: ["id": stepId, "stepId": stepId, "step_id": stepId, "trailId": trailId, "trail_id": trailId]
                )
                let errMsg = FFIJSON.isSuccess(res) ? nil : Self.extractErrorMessage(from: res, fallback: fallbackErr)
                await MainActor.run {
                    guard self.boundLibKey == libKey else { return }
                    self.lastError = errMsg
                    self.mirrorToSharedIfNeeded(libKey: libKey)
                }
            }
        }
    }

    // MARK: - Convert Branching Visual Trail -> Warburg Spatial Atlas Board

    @discardableResult
    func openTrailAsAtlasBoard(trailId: String, appState: AppState) -> String? {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return nil
        }
        guard let trail = trails.first(where: { $0.id == trailId }), !trail.steps.isEmpty else { return nil }
        let rows = Self.flattenedTreeRows(for: trail)
        var nodes: [MoodboardNode] = []
        var nodeIdByStepId: [String: String] = [:]
        var stepX = 80.0
        var zOrder = 10

        for row in rows {
            let step = row.step
            let y = 96.0 + Double(row.depth) * 280.0
            let nid = "n_\(UUID().uuidString.prefix(8))"
            if let aid = step.assetId, !aid.isEmpty {
                guard !appState.isItemHiddenInLockedVault(itemId: aid) else { continue }
                nodes.append(MoodboardNode(
                    id: nid,
                    itemId: aid,
                    x: stepX,
                    y: y,
                    w: 220,
                    h: 200,
                    zIndex: zOrder,
                    note: step.note,
                    kind: .image
                ))
            } else {
                let qLabel = step.queryTextFromAnchor ?? step.anchorUri
                nodes.append(MoodboardNode(
                    id: nid,
                    itemId: "",
                    x: stepX,
                    y: y,
                    w: 210,
                    h: 130,
                    zIndex: zOrder,
                    note: step.note.isEmpty ? qLabel : "\(qLabel)\n\(step.note)",
                    kind: .note,
                    aspectLocked: false,
                    colorHex: "#BAE6FD",
                    title: TroveL10n.t("trails.step.query_title", fallback: "检索跃迁")
                ))
            }
            nodeIdByStepId[step.id] = nid
            stepX += 280.0
            zOrder += 1
        }
        guard !nodes.isEmpty else { return nil }

        let board = MoodboardDoc(
            id: "mb_\(UUID().uuidString.prefix(8))",
            name: TroveL10n.f("trails.atlas_board_name", fallback: "轨迹：%@", trail.name),
            items: nodes
        )
        _ = appState.extendedMeta.upsertMoodboard(board)

        let libKey = appState.libraryPath.isEmpty
            ? "default"
            : TrovePaths.libraryKey(for: URL(fileURLWithPath: appState.libraryPath))
        for step in trail.steps {
            guard let pid = step.parentStepId,
                  let fromNid = nodeIdByStepId[pid],
                  let toNid = nodeIdByStepId[step.id]
            else { continue }
            _ = AtlasCanvasStore.shared.toggleEdge(
                from: fromNid,
                to: toNid,
                boardId: board.id,
                relationKind: "related",
                label: step.note,
                colorHex: "#38BDF8",
                syncAssetLink: false,
                lib: appState.libHandle,
                libKey: libKey
            )
        }

        appState.activeMoodboardId = board.id
        appState.setScope(.moodboards, pushHistory: true)
        appState.showToast(
            TroveL10n.f("trails.toast.opened_as_atlas", fallback: "已将轨迹「%@」展开为空间图集", trail.name),
            severity: .success
        )
        return board.id
    }

    // MARK: - Local Cache Mirror (Strictly Inside STATE_DIR — Zero Host UserDefaults Pollution)

    private func persistLocalMirror(for appState: AppState) {
        let libKey = appState.libraryPath.isEmpty
            ? "default"
            : TrovePaths.libraryKey(for: URL(fileURLWithPath: appState.libraryPath))
        saveLocalFallback(trails, libKey: libKey)
        mirrorToSharedIfNeeded(libKey: libKey)
    }

    private func saveLocalFallback(_ list: [VisualTrailRecord], libKey: String) {
        Self.purgeLegacyUserDefaultsCacheIfAppropriate()
        guard let data = try? JSONEncoder().encode(list) else { return }
        let url = Self.cacheFileURL(libKey: libKey)
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        TrovePaths.markExcludedFromBackup(dir)
        try? data.write(to: url, options: .atomic)
    }

    private func loadLocalFallback(libKey: String) -> [VisualTrailRecord]? {
        Self.purgeLegacyUserDefaultsCacheIfAppropriate()
        let url = Self.cacheFileURL(libKey: libKey)
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([VisualTrailRecord].self, from: data)
        {
            return decoded
        }
        return nil
    }
}
