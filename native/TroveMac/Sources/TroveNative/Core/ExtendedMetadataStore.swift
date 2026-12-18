import Combine
import Foundation

/// Workflow metadata document (Pick/Reject triage, stacks, Hydrus tag ontology & shadow tags,
/// exclusive folder groups, folder blueprints, auto-triage rules, moodboards).
///
/// Storage backend:
/// - For `.troveManaged` (`.trovelib`) and `.inPlaceFolder`, authoritative SSoT is Rust SQLite
///   accessed via `TroveLibraryHandle.workflowGet` / `workflowMutate`.
/// - For `.eagleLegacy` (`.library`), preserved in out-of-library `<STATE_DIR>/v7_meta/<key>.json`
///   and `<STATE_DIR>/ocr/<key>.json` without mutating Eagle's `.library`.
struct V7LibraryMetadataDoc: Codable {
    var version: Int = 7
    var triageFlags: [String: Int] = [:] // itemId -> 1 (pick) | 2 (reject)
    var stacks: [AssetStack] = []
    var tagSynonyms: [String: String] = [:] // aliasLower -> canonical
    var tagParents: [String: [String]] = [:] // childLower -> [parentCanonical]
    var shadowTags: [String: [String]] = [:] // itemId -> [tags]
    var exclusiveFolderGroups: [ExclusiveFolderGroup] = []
    var folderBlueprints: [String: FolderBlueprint] = [:] // folderId -> blueprint
    var autoTriageRules: [AutoTriageRule] = []
    var moodboards: [MoodboardDoc] = []
    var updatedAt: TimeInterval = Date().timeIntervalSince1970

    enum CodingKeys: String, CodingKey {
        case version, triageFlags, stacks, tagSynonyms, tagParents, shadowTags
        case exclusiveFolderGroups, folderBlueprints, autoTriageRules, moodboards, updatedAt
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 7
        self.triageFlags = (try? c.decodeIfPresent([String: Int].self, forKey: .triageFlags)) ?? [:]
        self.stacks = (try? c.decodeIfPresent([AssetStack].self, forKey: .stacks)) ?? []
        self.tagSynonyms = (try? c.decodeIfPresent([String: String].self, forKey: .tagSynonyms)) ?? [:]
        self.tagParents = (try? c.decodeIfPresent([String: [String]].self, forKey: .tagParents)) ?? [:]
        self.shadowTags = (try? c.decodeIfPresent([String: [String]].self, forKey: .shadowTags)) ?? [:]
        self.exclusiveFolderGroups = (try? c.decodeIfPresent([ExclusiveFolderGroup].self, forKey: .exclusiveFolderGroups)) ?? []
        self.folderBlueprints = (try? c.decodeIfPresent([String: FolderBlueprint].self, forKey: .folderBlueprints)) ?? [:]
        self.autoTriageRules = (try? c.decodeIfPresent([AutoTriageRule].self, forKey: .autoTriageRules)) ?? []
        self.moodboards = (try? c.decodeIfPresent([MoodboardDoc].self, forKey: .moodboards)) ?? []
        self.updatedAt = (try? c.decodeIfPresent(TimeInterval.self, forKey: .updatedAt)) ?? Date().timeIntervalSince1970
    }
}

@MainActor
final class ExtendedMetadataStore: ObservableObject {
    @Published private(set) var doc = V7LibraryMetadataDoc()
    private(set) var ocrCache: [String: String] = [:] // itemId -> text (mutations bump `revision`)
    private(set) var ocrEmptyCache: [String: String] = [:] // itemId -> "mtime:size" negative cache (mutations bump `revision`)
    @Published private(set) var revision: UInt64 = 0

    /// Invoked whenever a SQLite-backed workflow mutation returns updated Undo/Redo history state.
    var onHistoryUpdated: ((LibraryHistoryState) -> Void)?
    /// Optional error callback invoked when a SQLite-backed mutation fails and rolls back.
    var onMutationError: ((String) -> Void)?
    /// Optional write-permission gate wired from `AppState` (checks `isWritable`, sync conflicts,
    /// iCloud soft lease, hydration, and offline state). When returning `false`, all SQLite-backed
    /// mutations fail closed without touching `catalog.sqlite`.
    var canMutateManagedStore: (() -> Bool)?

    private var libKey: String = ""
    private var libraryKind: LibraryKind = .eagleLegacy
    private weak var libHandle: TroveLibraryHandle?
    private var metaURL: URL?
    private var ocrURL: URL?
    private var ocrEmptyURL: URL?
    private var videoBookmarksURL: URL?
    private var visionDirURL: URL?
    private var videoBookmarksCache: [String: [LightboxVideoBookmark]] = [:]
    private var videoBookmarksLoadedFromSQLite: Bool = false
    private var pendingSaveWork: DispatchWorkItem?
    private var pendingOCRSaveWork: DispatchWorkItem?
    private var pendingOCREmptySaveWork: DispatchWorkItem?
    private var ontologyTermsCacheRev: UInt64 = UInt64.max
    private var ontologyTermsCacheLower: Set<String> = []
    private let ioQueue = DispatchQueue(label: "com.trove.v7meta.io", qos: .utility)

    var ocrCacheURL: URL? { ocrURL }
    var ocrEmptyCacheURL: URL? { ocrEmptyURL }
    var visionDirectoryURL: URL? { visionDirURL }
    var currentLibraryKey: String { libKey }
    var ocrScannedEmptyCount: Int { ocrEmptyCache.count }
    var isSQLiteBacked: Bool { libraryKind != .eagleLegacy && libHandle != nil }

    func load(
        for libraryURL: URL,
        libraryKind: LibraryKind = .eagleLegacy,
        libHandle: TroveLibraryHandle? = nil
    ) {
        flushSync()

        let key = TrovePaths.libraryKey(for: libraryURL)
        self.libKey = key
        self.libraryKind = libraryKind
        self.libHandle = libHandle
        self.videoBookmarksCache = [:]
        self.videoBookmarksLoadedFromSQLite = false

        let visDir = TrovePaths.ensureDirectory(
            TrovePaths.visionDir().appendingPathComponent(key, isDirectory: true)
        )
        self.visionDirURL = visDir

        if libraryKind != .eagleLegacy, libHandle != nil {
            self.metaURL = nil
            self.ocrURL = nil
            self.ocrEmptyURL = nil
            self.videoBookmarksURL = nil
            reloadFromSQLite()
            return
        }

        // Legacy Eagle `.library` keeps out-of-library JSON compatibility under `STATE_DIR`.
        let v7Dir = TrovePaths.v7MetaDir()
        let ocrDir = TrovePaths.ocrDir()
        let mURL = v7Dir.appendingPathComponent("\(key).json")
        let oURL = ocrDir.appendingPathComponent("\(key).json")
        let eURL = ocrDir.appendingPathComponent("\(key).empty.json")
        let bmDir = TrovePaths.ensureDirectory(TrovePaths.stateRoot().appendingPathComponent("video_bookmarks", isDirectory: true))
        let bmURL = bmDir.appendingPathComponent("\(key).json")
        self.metaURL = mURL
        self.ocrURL = oURL
        self.ocrEmptyURL = eURL
        self.videoBookmarksURL = bmURL

        self.doc = Self.loadJSONOrBackupCorrupt(V7LibraryMetadataDoc.self, from: mURL, fallback: V7LibraryMetadataDoc())
        self.ocrCache = Self.loadJSONOrBackupCorrupt([String: String].self, from: oURL, fallback: [:])
        self.ocrEmptyCache = Self.loadJSONOrBackupCorrupt([String: String].self, from: eURL, fallback: [:])
        self.videoBookmarksCache = Self.loadJSONOrBackupCorrupt([String: [LightboxVideoBookmark]].self, from: bmURL, fallback: [:])
        self.ontologyTermsCacheRev = UInt64.max
        self.ontologyTermsCacheLower.removeAll(keepingCapacity: true)
        self.revision &+= 1
    }

    /// Reloads all workflow sections and OCR caches from the bound Rust SQLite catalog.
    /// Avoids re-serializing giant OCR maps when decoding `V7LibraryMetadataDoc` on `@MainActor`.
    func reloadFromSQLite() {
        guard libraryKind != .eagleLegacy, let lib = libHandle else { return }
        guard let top = lib.workflowGet(section: "all"),
              (top["status"] as? String) != "error"
        else {
            doc = V7LibraryMetadataDoc()
            ocrCache = [:]
            ocrEmptyCache = [:]
            videoBookmarksCache = [:]
            videoBookmarksLoadedFromSQLite = false
            ontologyTermsCacheRev = UInt64.max
            ontologyTermsCacheLower.removeAll(keepingCapacity: true)
            revision &+= 1
            return
        }

        let payload = (top["data"] as? [String: Any]) ?? top

        // Extract heavy/auxiliary maps directly BEFORE encoding the lightweight `V7LibraryMetadataDoc` subset
        // so tens of megabytes of OCR text are NEVER double-serialized through `JSONSerialization.data`!
        ocrCache = (payload["ocr"] as? [String: String]) ?? [:]
        ocrEmptyCache = (payload["ocrEmpty"] as? [String: String]) ?? [:]
        if let rawBM = payload["videoBookmarks"] as? [String: Any] {
            videoBookmarksCache = Self.parseVideoBookmarksMap(rawBM)
            videoBookmarksLoadedFromSQLite = true
        } else {
            videoBookmarksCache = [:]
            videoBookmarksLoadedFromSQLite = false
        }

        let docKeys: [String] = [
            "version", "triageFlags", "stacks", "tagSynonyms", "tagParents", "shadowTags",
            "exclusiveFolderGroups", "folderBlueprints", "autoTriageRules", "moodboards", "updatedAt",
        ]
        var lightDict: [String: Any] = [:]
        lightDict.reserveCapacity(docKeys.count)
        for k in docKeys {
            if let v = payload[k] {
                lightDict[k] = v
            }
        }
        if let jsonData = try? JSONSerialization.data(withJSONObject: lightDict),
           let decoded = try? JSONDecoder().decode(V7LibraryMetadataDoc.self, from: jsonData)
        {
            doc = decoded
        } else {
            doc = V7LibraryMetadataDoc()
        }

        ontologyTermsCacheRev = UInt64.max
        ontologyTermsCacheLower.removeAll(keepingCapacity: true)
        revision &+= 1
    }

    @discardableResult
    private func mutateSQLite(op: String, payload: [String: Any]) -> Bool {
        guard libraryKind != .eagleLegacy, let lib = libHandle else { return false }
        if let canMutate = canMutateManagedStore, !canMutate() {
            fputs("[ExtendedMetadataStore] workflowMutate(\(op)) blocked: managed store is read-only\n", stderr)
            return false
        }
        guard let res = lib.workflowMutate(op: op, payload: payload) else {
            let msg = TroveLibraryHandle.lastError()?.displayText ?? "workflowMutate(\(op)) returned nil"
            fputs("[ExtendedMetadataStore] workflowMutate(\(op)) failed: \(msg)\n", stderr)
            onMutationError?(msg)
            return false
        }
        if (res["status"] as? String) == "error" {
            let msg = (res["message"] as? String) ?? "unknown error"
            fputs("[ExtendedMetadataStore] workflowMutate(\(op)) failed: \(msg)\n", stderr)
            onMutationError?(msg)
            return false
        }
        if let data = res["data"] as? [String: Any],
           let hist = data["history"] as? [String: Any]
        {
            let state = LibraryHistoryState(
                cursor: (hist["cursor"] as? NSNumber)?.int64Value ?? 0,
                canUndo: (hist["canUndo"] as? Bool) ?? (hist["can_undo"] as? Bool) ?? false,
                canRedo: (hist["canRedo"] as? Bool) ?? (hist["can_redo"] as? Bool) ?? false,
                undoLabel: (hist["undoLabel"] as? String) ?? (hist["undo_label"] as? String) ?? "",
                redoLabel: (hist["redoLabel"] as? String) ?? (hist["redo_label"] as? String) ?? ""
            )
            onHistoryUpdated?(state)
        }
        return true
    }

    /// Commits a SQLite-backed mutation FIRST before accepting the local `doc` change, or rolls back
    /// cleanly on failure so Swift memory NEVER silently diverges from SQLite!
    @discardableResult
    private func commitDocMutation(
        sqliteOp: String,
        payload: [String: Any],
        mutateLocal: () -> Void
    ) -> Bool {
        if isSQLiteBacked {
            guard mutateSQLite(op: sqliteOp, payload: payload) else {
                return false
            }
            mutateLocal()
            bumpRevision()
            return true
        } else {
            mutateLocal()
            scheduleSave()
            return true
        }
    }

    private static func encodeToJSONDict<T: Encodable>(_ value: T) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(value),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        return obj
    }

    private static func loadJSONOrBackupCorrupt<T: Decodable>(_ type: T.Type, from url: URL, fallback: T) -> T {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return fallback }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(type, from: data)
        } catch {
            let stamp = Int(Date().timeIntervalSince1970)
            let backup = url.deletingPathExtension()
                .appendingPathExtension("corrupt.\(stamp).json")
            do {
                try fm.copyItem(at: url, to: backup)
                fputs("[ExtendedMetadataStore] corrupt JSON at \(url.path) (\(error.localizedDescription)); backed up to \(backup.path)\n", stderr)
            } catch {
                fputs("[ExtendedMetadataStore] corrupt JSON at \(url.path) and backup failed: \(error.localizedDescription)\n", stderr)
            }
            return fallback
        }
    }

    private func bumpRevision() {
        doc.updatedAt = Date().timeIntervalSince1970
        revision &+= 1
    }

    private func scheduleSave() {
        bumpRevision()
        guard !isSQLiteBacked, let url = metaURL else { return }
        let snapshot = doc
        pendingSaveWork?.cancel()
        let work = DispatchWorkItem {
            Self.writeAtomicJSON(snapshot, to: url, label: "v7_meta")
        }
        pendingSaveWork = work
        ioQueue.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    /// Synchronously flushes any pending debounced legacy JSON metadata/OCR writes on the serial IO queue.
    /// SQLite-backed libraries commit each workflow mutation synchronously inside SQLite transactions.
    func flushSync() {
        let hadMetaPending = (pendingSaveWork != nil)
        let hadOCRPending = (pendingOCRSaveWork != nil)
        let hadOCREmptyPending = (pendingOCREmptySaveWork != nil)
        pendingSaveWork?.cancel()
        pendingSaveWork = nil
        pendingOCRSaveWork?.cancel()
        pendingOCRSaveWork = nil
        pendingOCREmptySaveWork?.cancel()
        pendingOCREmptySaveWork = nil

        let mURL = metaURL
        let oURL = ocrURL
        let eURL = ocrEmptyURL
        let docSnap = hadMetaPending ? doc : nil
        let ocrSnap = hadOCRPending ? ocrCache : nil
        let ocrEmptySnap = hadOCREmptyPending ? ocrEmptyCache : nil

        ioQueue.sync {
            if let mURL, let docSnap {
                Self.writeAtomicJSON(docSnap, to: mURL, label: "v7_meta.flush")
            }
            if let oURL, let ocrSnap {
                Self.writeAtomicJSON(ocrSnap, to: oURL, label: "ocr.flush")
            }
            if let eURL, let ocrEmptySnap {
                Self.writeAtomicJSON(ocrEmptySnap, to: eURL, label: "ocr_empty.flush")
            }
        }
    }

    nonisolated private static func writeAtomicJSON<T: Encodable>(_ value: T, to url: URL, label: String) {
        do {
            let data = try JSONEncoder().encode(value)
            try data.write(to: url, options: .atomic)
        } catch {
            fputs("[ExtendedMetadataStore] failed writing \(label) to \(url.path): \(error.localizedDescription)\n", stderr)
        }
    }

    // MARK: - SQLite-Backed Video Bookmarks (With Legacy STATE_DIR Fallback)

    /// Loads timestamped video bookmarks for `itemId`.
    /// Uses SQLite `workflow_get("video_bookmarks")` for `.trovelib`/In-Place libraries (SSoT),
    /// and `<STATE_DIR>/video_bookmarks/<key>.json` for `.eagleLegacy` (zero `.library` pollution).
    func loadVideoBookmarks(lib: TroveLibraryHandle?, itemId: String) -> [LightboxVideoBookmark] {
        guard !itemId.isEmpty else { return [] }
        let activeLib = lib ?? libHandle
        if libraryKind != .eagleLegacy, let activeLib {
            if !videoBookmarksLoadedFromSQLite {
                if let top = activeLib.workflowGet(section: "video_bookmarks"),
                   (top["status"] as? String) != "error"
                {
                    let payload = (top["data"] as? [String: Any]) ?? top
                    if let rawBM = payload["videoBookmarks"] as? [String: Any] {
                        videoBookmarksCache = Self.parseVideoBookmarksMap(rawBM)
                    }
                    videoBookmarksLoadedFromSQLite = true
                }
            }
            return videoBookmarksCache[itemId] ?? []
        }
        return videoBookmarksCache[itemId] ?? []
    }

    /// Saves timestamped video bookmarks for `itemId` through SQLite `workflow_mutate("video_bookmarks.set")`
    /// (enforcing write guards, locks, and live Rust `video_bookmark_count` hydration), or to `STATE_DIR` for `.eagleLegacy`.
    @discardableResult
    func saveVideoBookmarks(
        lib: TroveLibraryHandle?,
        itemId: String,
        bookmarks: [LightboxVideoBookmark]
    ) -> Bool {
        guard !itemId.isEmpty else { return false }
        let sorted = bookmarks.sorted { $0.timestampSeconds < $1.timestampSeconds }
        let activeLib = lib ?? libHandle

        if libraryKind != .eagleLegacy, let activeLib {
            if let canMutate = canMutateManagedStore, !canMutate() {
                fputs("[ExtendedMetadataStore] saveVideoBookmarks(\(itemId)) blocked: managed store is read-only\n", stderr)
                return false
            }
            let encoded: [[String: Any]] = sorted.map { bm in
                var entry: [String: Any] = [
                    "id": bm.id,
                    "ts": bm.timestampSeconds,
                    "timestampSeconds": bm.timestampSeconds,
                    "label": bm.label,
                    "note": bm.note,
                    "color": bm.color,
                ]
                if let endTs = bm.endTimestampSeconds, endTs.isFinite, endTs > bm.timestampSeconds + 0.02 {
                    entry["endTs"] = endTs
                    entry["endTimestampSeconds"] = endTs
                }
                return entry
            }
            let payload: [String: Any] = [
                "assetId": itemId,
                "bookmarks": encoded,
            ]
            guard let res = activeLib.workflowMutate(op: "video_bookmarks.set", payload: payload),
                  (res["status"] as? String) != "error"
            else {
                let msg = TroveLibraryHandle.lastError()?.displayText ?? "video_bookmarks.set failed"
                fputs("[ExtendedMetadataStore] saveVideoBookmarks(\(itemId)) failed: \(msg)\n", stderr)
                onMutationError?(msg)
                return false
            }
            if sorted.isEmpty {
                videoBookmarksCache.removeValue(forKey: itemId)
            } else {
                videoBookmarksCache[itemId] = sorted
            }
            videoBookmarksLoadedFromSQLite = true
            revision &+= 1
            return true
        }

        // Legacy `.library`: persist out-of-library under `STATE_DIR/video_bookmarks/`
        if sorted.isEmpty {
            videoBookmarksCache.removeValue(forKey: itemId)
        } else {
            videoBookmarksCache[itemId] = sorted
        }
        revision &+= 1
        if let bmURL = videoBookmarksURL {
            let snapshot = videoBookmarksCache
            ioQueue.async {
                Self.writeAtomicJSON(snapshot, to: bmURL, label: "video_bookmarks")
            }
        }
        return true
    }

    private static func parseVideoBookmarksMap(_ rawMap: [String: Any]) -> [String: [LightboxVideoBookmark]] {
        var out: [String: [LightboxVideoBookmark]] = [:]
        out.reserveCapacity(rawMap.count)
        for (aid, val) in rawMap {
            guard let arr = val as? [[String: Any]] else { continue }
            var list: [LightboxVideoBookmark] = []
            list.reserveCapacity(arr.count)
            for row in arr {
                let ts = (row["timestampSeconds"] as? NSNumber)?.doubleValue
                    ?? (row["ts"] as? NSNumber)?.doubleValue
                    ?? (row["timestamp"] as? NSNumber)?.doubleValue
                guard let ts else { continue }
                let endTs = (row["endTimestampSeconds"] as? NSNumber)?.doubleValue
                    ?? (row["endTs"] as? NSNumber)?.doubleValue
                    ?? (row["end_ts"] as? NSNumber)?.doubleValue
                let id = (row["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
                let label = (row["label"] as? String) ?? ""
                let note = (row["note"] as? String) ?? ""
                let color = (row["color"] as? String) ?? "blue"
                list.append(LightboxVideoBookmark(
                    id: id,
                    timestampSeconds: ts,
                    endTimestampSeconds: endTs,
                    label: label,
                    note: note,
                    color: color
                ))
            }
            if !list.isEmpty {
                list.sort { $0.timestampSeconds < $1.timestampSeconds }
                out[aid] = list
            }
        }
        return out
    }

    // MARK: - Triage Flags (Pick / Reject / Unflagged)

    func triageFlag(for itemId: String) -> TriageFlag {
        TriageFlag(rawValue: doc.triageFlags[itemId] ?? 0) ?? .none
    }

    @discardableResult
    func setTriage(_ flag: TriageFlag, for itemIds: [String]) -> Bool {
        guard !itemIds.isEmpty else { return false }
        return commitDocMutation(
            sqliteOp: "triage.set",
            payload: [
                "itemIds": itemIds,
                "triage": flag.rawValue,
            ]
        ) {
            applyTriage(flag, to: itemIds)
        }
    }

    /// One Rust transaction and one undo step, even for mixed flags.
    @discardableResult
    func setTriageMap(_ changes: [String: TriageFlag], label: String) -> Bool {
        guard !changes.isEmpty else { return false }
        return commitDocMutation(
            sqliteOp: "triage.set",
            payload: ["triageMap": changes.mapValues(\.rawValue), "label": label]
        ) {
            for (id, flag) in changes {
                doc.triageFlags[id] = flag == .none ? nil : flag.rawValue
            }
        }
    }

    private func applyTriage(_ flag: TriageFlag, to itemIds: [String]) {
        for id in itemIds {
            doc.triageFlags[id] = flag == .none ? nil : flag.rawValue
        }
    }

    /// The managed store has committed the flags. Eagle persists its separate metadata here.
    func reflectCommittedTriage(_ flag: TriageFlag, for itemIds: [String]) {
        applyTriage(flag, to: itemIds)
        if isSQLiteBacked {
            bumpRevision()
        } else {
            scheduleSave()
        }
    }

    var triagePickIds: Set<String> {
        Set(doc.triageFlags.compactMap { $0.value == TriageFlag.pick.rawValue ? $0.key : nil })
    }

    var triageRejectIds: Set<String> {
        Set(doc.triageFlags.compactMap { $0.value == TriageFlag.reject.rawValue ? $0.key : nil })
    }

    var allTriageFlagsRaw: [String: Int] { doc.triageFlags }

    // MARK: - Stacks

    func stack(containing itemId: String) -> AssetStack? {
        doc.stacks.first { $0.memberIds.contains(itemId) }
    }

    func stackLayoutPayload(collapseEnabled: Bool) -> (counts: [String: Int], hidden: [String]) {
        guard collapseEnabled, !doc.stacks.isEmpty else { return ([:], []) }
        var counts: [String: Int] = [:]
        var hidden: [String] = []
        for s in doc.stacks where s.memberIds.count >= 2 {
            let lead = s.memberIds.contains(s.leadItemId) ? s.leadItemId : s.memberIds[0]
            counts[lead] = s.memberIds.count
            for m in s.memberIds where m != lead {
                hidden.append(m)
            }
        }
        return (counts, hidden)
    }

    func createStack(name: String? = nil, memberIds: [String], leadItemId: String? = nil) -> AssetStack? {
        var unique: [String] = []
        var seen = Set<String>()
        for id in memberIds where seen.insert(id).inserted {
            unique.append(id)
        }
        guard unique.count >= 2 else { return nil }

        let lead = (leadItemId.flatMap { unique.contains($0) ? $0 : nil }) ?? unique[0]
        let stk = AssetStack(
            id: "stk_\(UUID().uuidString.prefix(8))",
            name: (name?.isEmpty == false ? name! : "叠放 (\(unique.count))"),
            leadItemId: lead,
            memberIds: unique
        )
        let ok = commitDocMutation(
            sqliteOp: "stack.upsert",
            payload: [
                "id": stk.id,
                "name": stk.name,
                "leadItemId": stk.leadItemId,
                "memberIds": stk.memberIds,
            ]
        ) {
            let removeSet = Set(unique)
            for i in doc.stacks.indices.reversed() {
                doc.stacks[i].memberIds.removeAll { removeSet.contains($0) }
                if doc.stacks[i].memberIds.count < 2 {
                    doc.stacks.remove(at: i)
                } else if !doc.stacks[i].memberIds.contains(doc.stacks[i].leadItemId) {
                    doc.stacks[i].leadItemId = doc.stacks[i].memberIds[0]
                }
            }
            doc.stacks.insert(stk, at: 0)
        }
        return ok ? stk : nil
    }

    @discardableResult
    func dissolveStack(id: String) -> Bool {
        commitDocMutation(sqliteOp: "stack.dissolve", payload: ["stackId": id]) {
            doc.stacks.removeAll { $0.id == id }
        }
    }

    // MARK: - Hydrus Tag Ontology (Synonyms, Parents & Shadow Tags)

    var hasTagOntology: Bool {
        !doc.tagSynonyms.isEmpty || !doc.tagParents.isEmpty || !doc.shadowTags.isEmpty
    }

    /// O(1) membership test against all terms participating in tag synonyms, parent-child rules,
    /// or shadow tags, rebuilt lazily only when `revision` advances.
    func isKnownOntologyTerm(_ raw: String) -> Bool {
        let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !low.isEmpty, hasTagOntology else { return false }
        if ontologyTermsCacheRev != revision {
            var set = Set<String>()
            set.reserveCapacity(doc.tagSynonyms.count * 2 + doc.tagParents.count * 2 + 16)
            for (alias, target) in doc.tagSynonyms {
                let a = alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let t = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !a.isEmpty { set.insert(a) }
                if !t.isEmpty { set.insert(t) }
            }
            for (child, parents) in doc.tagParents {
                let c = child.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !c.isEmpty { set.insert(c) }
                for p in parents {
                    let pl = p.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !pl.isEmpty { set.insert(pl) }
                }
            }
            for tags in doc.shadowTags.values {
                for t in tags {
                    let tl = t.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !tl.isEmpty { set.insert(tl) }
                }
            }
            ontologyTermsCacheLower = set
            ontologyTermsCacheRev = revision
        }
        return ontologyTermsCacheLower.contains(low)
    }

    func canonicalTag(_ raw: String) -> String {
        var cur = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cur.isEmpty else { return "" }
        var visited = Set<String>()
        for _ in 0..<8 {
            let low = cur.lowercased()
            if !visited.insert(low).inserted { break }
            if let mapped = doc.tagSynonyms[low], !mapped.isEmpty {
                cur = mapped
            } else {
                break
            }
        }
        return cur
    }

    func ancestorTags(of raw: String) -> [String] {
        let start = canonicalTag(raw)
        guard !start.isEmpty else { return [] }
        var result: [String] = []
        var visited = Set<String>([start.lowercased()])
        var queue = [start.lowercased()]
        while !queue.isEmpty {
            let cur = queue.removeFirst()
            for p in (doc.tagParents[cur] ?? []) {
                let pc = canonicalTag(p)
                let pl = pc.lowercased()
                if !pc.isEmpty && visited.insert(pl).inserted {
                    result.append(pc)
                    queue.append(pl)
                }
            }
        }
        return result
    }

    func descendantAndSynonymTerms(for raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let canon = canonicalTag(trimmed)
        let canonLow = canon.lowercased()
        var out = Set<String>([canon, trimmed])
        for (alias, target) in doc.tagSynonyms where canonicalTag(target).lowercased() == canonLow {
            out.insert(alias)
        }
        var frontier = [canonLow]
        var seen = Set<String>([canonLow])
        while !frontier.isEmpty {
            let p = frontier.removeFirst()
            for (childLow, parents) in doc.tagParents {
                if parents.contains(where: { canonicalTag($0).lowercased() == p }) {
                    let childCanon = canonicalTag(childLow)
                    let childCanonLow = childCanon.lowercased()
                    out.insert(childLow)
                    if !childCanon.isEmpty {
                        out.insert(childCanon)
                    }
                    if !childCanonLow.isEmpty && seen.insert(childCanonLow).inserted {
                        frontier.append(childCanonLow)
                        for (alias, target) in doc.tagSynonyms where canonicalTag(target).lowercased() == childCanonLow {
                            out.insert(alias)
                        }
                    }
                    if seen.insert(childLow).inserted {
                        frontier.append(childLow)
                    }
                }
            }
        }
        return Array(out.filter { !$0.isEmpty })
    }

    /// Returns item IDs carrying any shadow tag matching `loweredTerms`.
    func shadowItemIds(matching loweredTerms: Set<String>) -> [String] {
        guard !doc.shadowTags.isEmpty, !loweredTerms.isEmpty else { return [] }
        var hits: [String] = []
        for (iid, sTags) in doc.shadowTags {
            if sTags.contains(where: { loweredTerms.contains($0.lowercased()) }) {
                hits.append(iid)
            }
        }
        return hits
    }

    @discardableResult
    func addTagSynonym(alias: String, canonical: String) -> Bool {
        let a = alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let c = canonical.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty, !c.isEmpty, a != c.lowercased() else { return false }
        return commitDocMutation(
            sqliteOp: "tag_synonym.set",
            payload: ["alias": a, "canonical": c]
        ) {
            doc.tagSynonyms[a] = c
        }
    }

    @discardableResult
    func removeTagSynonym(alias: String) -> Bool {
        let a = alias.lowercased()
        return commitDocMutation(sqliteOp: "tag_synonym.remove", payload: ["alias": a]) {
            doc.tagSynonyms.removeValue(forKey: a)
        }
    }

    /// Returns `true` if adding `child -> parent` would introduce a cycle (`A -> B -> A` or deeper).
    func wouldCreateParentCycle(child: String, parent: String) -> Bool {
        let c = child.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let p = parent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !c.isEmpty, !p.isEmpty else { return false }
        if c == p { return true }
        var visited = Set<String>([p])
        var frontier = [p]
        while let cur = frontier.popLast() {
            for anc in doc.tagParents[cur] ?? [] {
                let ancLow = anc.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if ancLow == c {
                    return true
                }
                if !ancLow.isEmpty && visited.insert(ancLow).inserted {
                    frontier.append(ancLow)
                }
            }
        }
        return false
    }

    @discardableResult
    func addTagParent(child: String, parent: String) -> Bool {
        let c = child.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let p = parent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty, !p.isEmpty, c != p.lowercased() else { return false }
        guard !wouldCreateParentCycle(child: c, parent: p) else { return false }
        let existing = doc.tagParents[c] ?? []
        guard !existing.contains(where: { $0.caseInsensitiveCompare(p) == .orderedSame }) else { return false }
        return commitDocMutation(
            sqliteOp: "tag_parent.add",
            payload: ["child": c, "parent": p]
        ) {
            var list = doc.tagParents[c] ?? []
            list.append(p)
            doc.tagParents[c] = list
        }
    }

    /// Cascades a global tag rename (`oldTag -> newTag`) across `tagSynonyms`, `tagParents`, and `shadowTags`.
    func cascadeGlobalTagRenamed(from oldTag: String, to newTag: String) {
        let oldLow = oldTag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let newTrim = newTag.trimmingCharacters(in: .whitespacesAndNewlines)
        let newLow = newTrim.lowercased()
        guard !oldLow.isEmpty, !newLow.isEmpty, oldLow != newLow else { return }

        // 1. tagSynonyms: redirect canonical targets & remove self-alias
        let synSnapshot = doc.tagSynonyms
        for (alias, canonical) in synSnapshot {
            if alias.lowercased() == oldLow || alias.lowercased() == newLow {
                if alias.lowercased() == newLow || canonical.lowercased() == newLow {
                    _ = removeTagSynonym(alias: alias)
                }
            } else if canonical.lowercased() == oldLow {
                _ = addTagSynonym(alias: alias, canonical: newTrim)
            }
        }

        // 2. tagParents: migrate child key & parent references without introducing cycles
        let parentsSnapshot = doc.tagParents
        if let oldParents = parentsSnapshot[oldLow] {
            for p in oldParents {
                _ = removeTagParent(child: oldLow, parent: p)
                if p.lowercased() != newLow {
                    _ = addTagParent(child: newLow, parent: p)
                }
            }
        }
        for (child, parents) in parentsSnapshot where child.lowercased() != oldLow {
            for p in parents where p.lowercased() == oldLow {
                _ = removeTagParent(child: child, parent: p)
                if child.lowercased() != newLow {
                    _ = addTagParent(child: child, parent: newTrim)
                }
            }
        }

        // 3. shadowTags: replace oldTag with newTag on any item carrying it
        let shadowSnapshot = doc.shadowTags
        for (itemId, tags) in shadowSnapshot {
            let matching = tags.filter { $0.caseInsensitiveCompare(oldTag) == .orderedSame }
            guard !matching.isEmpty else { continue }
            for m in matching {
                _ = removeShadowTag(m, from: itemId)
            }
            _ = addShadowTags([newTrim], for: itemId)
        }
    }

    /// Cascades global tag merge (`sources -> target`) across `tagSynonyms`, `tagParents`, and `shadowTags`.
    func cascadeGlobalTagsMerged(sources: [String], into target: String) {
        for src in sources {
            cascadeGlobalTagRenamed(from: src, to: target)
        }
    }

    /// Cascades global tag deletion across `tagSynonyms`, `tagParents`, and `shadowTags`.
    func cascadeGlobalTagsDeleted(_ tagNames: [String]) {
        let deletedLow = Set(tagNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        guard !deletedLow.isEmpty else { return }

        // 1. tagSynonyms: remove any entry whose alias or canonical target was deleted
        let synSnapshot = doc.tagSynonyms
        for (alias, canonical) in synSnapshot {
            if deletedLow.contains(alias.lowercased()) || deletedLow.contains(canonical.lowercased()) {
                _ = removeTagSynonym(alias: alias)
            }
        }

        // 2. tagParents: remove child entries and parent links referencing deleted tags
        let parentsSnapshot = doc.tagParents
        for (child, parents) in parentsSnapshot {
            if deletedLow.contains(child.lowercased()) {
                for p in parents {
                    _ = removeTagParent(child: child, parent: p)
                }
            } else {
                for p in parents where deletedLow.contains(p.lowercased()) {
                    _ = removeTagParent(child: child, parent: p)
                }
            }
        }

        // 3. shadowTags: remove deleted tags from all items
        let shadowSnapshot = doc.shadowTags
        for (itemId, tags) in shadowSnapshot {
            for t in tags where deletedLow.contains(t.lowercased()) {
                _ = removeShadowTag(t, from: itemId)
            }
        }
    }

    @discardableResult
    func removeTagParent(child: String, parent: String) -> Bool {
        let c = child.lowercased()
        guard doc.tagParents[c] != nil else { return false }
        return commitDocMutation(
            sqliteOp: "tag_parent.remove",
            payload: ["child": c, "parent": parent]
        ) {
            guard var list = doc.tagParents[c] else { return }
            list.removeAll { $0.caseInsensitiveCompare(parent) == .orderedSame }
            if list.isEmpty { doc.tagParents.removeValue(forKey: c) } else { doc.tagParents[c] = list }
        }
    }

    func shadowTags(for itemId: String) -> [String] {
        doc.shadowTags[itemId] ?? []
    }

    @discardableResult
    func addShadowTags(_ tags: [String], for itemId: String) -> Bool {
        let clean = tags.map { canonicalTag($0) }.filter { !$0.isEmpty }
        guard !clean.isEmpty else { return false }
        var cur = doc.shadowTags[itemId] ?? []
        var added: [String] = []
        for t in clean where !cur.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) {
            cur.append(t)
            added.append(t)
        }
        guard !added.isEmpty else { return false }
        let finalCur = cur
        return commitDocMutation(
            sqliteOp: "shadow_tags.add",
            payload: ["itemId": itemId, "tags": added]
        ) {
            doc.shadowTags[itemId] = finalCur
        }
    }

    @discardableResult
    func removeShadowTag(_ tag: String, from itemId: String) -> Bool {
        guard doc.shadowTags[itemId] != nil else { return false }
        return commitDocMutation(
            sqliteOp: "shadow_tags.remove",
            payload: ["itemId": itemId, "tags": [tag]]
        ) {
            guard var cur = doc.shadowTags[itemId] else { return }
            cur.removeAll { $0.caseInsensitiveCompare(tag) == .orderedSame }
            if cur.isEmpty { doc.shadowTags.removeValue(forKey: itemId) } else { doc.shadowTags[itemId] = cur }
        }
    }

    // MARK: - Exclusive Folder Groups & Folder Blueprints

    @discardableResult
    func upsertExclusiveGroup(_ g: ExclusiveFolderGroup) -> Bool {
        commitDocMutation(
            sqliteOp: "exclusive_group.upsert",
            payload: [
                "id": g.id,
                "name": g.name,
                "folderIds": g.folderIds,
            ]
        ) {
            if let idx = doc.exclusiveFolderGroups.firstIndex(where: { $0.id == g.id }) {
                doc.exclusiveFolderGroups[idx] = g
            } else {
                doc.exclusiveFolderGroups.append(g)
            }
        }
    }

    @discardableResult
    func deleteExclusiveGroup(id: String) -> Bool {
        commitDocMutation(sqliteOp: "exclusive_group.delete", payload: ["groupId": id]) {
            doc.exclusiveFolderGroups.removeAll { $0.id == id }
        }
    }

    func siblingFolderIdsToRemove(whenAdding targetFolderId: String) -> [String] {
        var remove = Set<String>()
        for grp in doc.exclusiveFolderGroups where grp.folderIds.contains(targetFolderId) {
            for fid in grp.folderIds where fid != targetFolderId {
                remove.insert(fid)
            }
        }
        return Array(remove)
    }

    func blueprint(for folderId: String) -> FolderBlueprint? {
        doc.folderBlueprints[folderId]
    }

    @discardableResult
    func setBlueprint(_ bp: FolderBlueprint?, for folderId: String) -> Bool {
        let effective: FolderBlueprint?
        if let bp, (!bp.autoTags.isEmpty || bp.autoStar != nil || bp.autoTriage != nil) {
            effective = bp
        } else {
            effective = nil
        }
        var payload: [String: Any] = ["folderId": folderId]
        if let effective, let dict = Self.encodeToJSONDict(effective) {
            payload["blueprint"] = dict
        } else {
            payload["blueprint"] = NSNull()
        }
        return commitDocMutation(sqliteOp: "folder_blueprint.set", payload: payload) {
            if let effective {
                doc.folderBlueprints[folderId] = effective
            } else {
                doc.folderBlueprints.removeValue(forKey: folderId)
            }
        }
    }

    // MARK: - Auto-Triage Rules

    @discardableResult
    func upsertAutoRule(_ rule: AutoTriageRule) -> Bool {
        let sortOrder = doc.autoTriageRules.firstIndex(where: { $0.id == rule.id }) ?? doc.autoTriageRules.count
        var payload: [String: Any] = ["sortOrder": sortOrder]
        if let ruleDict = Self.encodeToJSONDict(rule) {
            payload["rule"] = ruleDict
        }
        return commitDocMutation(sqliteOp: "auto_triage_rule.upsert", payload: payload) {
            if let idx = doc.autoTriageRules.firstIndex(where: { $0.id == rule.id }) {
                doc.autoTriageRules[idx] = rule
            } else {
                doc.autoTriageRules.append(rule)
            }
        }
    }

    @discardableResult
    func moveAutoRule(id: String, delta: Int) -> Bool {
        guard delta != 0,
              let fromIdx = doc.autoTriageRules.firstIndex(where: { $0.id == id })
        else { return false }
        let toIdx = fromIdx + delta
        guard toIdx >= 0 && toIdx < doc.autoTriageRules.count else { return false }
        var reordered = doc.autoTriageRules
        let moved = reordered.remove(at: fromIdx)
        reordered.insert(moved, at: toIdx)

        if isSQLiteBacked {
            for (idx, rule) in reordered.enumerated() {
                var payload: [String: Any] = ["sortOrder": idx]
                if let ruleDict = Self.encodeToJSONDict(rule) {
                    payload["rule"] = ruleDict
                }
                guard mutateSQLite(op: "auto_triage_rule.upsert", payload: payload) else {
                    return false
                }
            }
            doc.autoTriageRules = reordered
            bumpRevision()
            return true
        }
        doc.autoTriageRules = reordered
        scheduleSave()
        return true
    }

    @discardableResult
    func deleteAutoRule(id: String) -> Bool {
        commitDocMutation(sqliteOp: "auto_triage_rule.delete", payload: ["ruleId": id]) {
            doc.autoTriageRules.removeAll { $0.id == id }
        }
    }

    // MARK: - Moodboards

    func ensureDefaultMoodboard() -> MoodboardDoc {
        if let first = doc.moodboards.first { return first }
        let m = MoodboardDoc(id: "mb_\(UUID().uuidString.prefix(8))", name: TroveL10n.t("moodboard.default_name", fallback: "默认情绪板"), items: [])
        _ = upsertMoodboard(m)
        return m
    }

    @discardableResult
    func upsertMoodboard(_ board: MoodboardDoc) -> Bool {
        var stamped = board
        stamped.updatedAt = Date().timeIntervalSince1970
        guard let boardDict = Self.encodeToJSONDict(stamped) else { return false }
        return commitDocMutation(sqliteOp: "moodboard.upsert", payload: ["board": boardDict]) {
            if let idx = doc.moodboards.firstIndex(where: { $0.id == stamped.id }) {
                doc.moodboards[idx] = stamped
            } else {
                doc.moodboards.append(stamped)
            }
        }
    }

    @discardableResult
    func deleteMoodboard(id: String) -> Bool {
        commitDocMutation(sqliteOp: "moodboard.delete", payload: ["boardId": id]) {
            doc.moodboards.removeAll { $0.id == id }
        }
    }

    /// Only a request without an explicit destination can use the default board.
    func destinationBoard(_ id: String?) -> MoodboardDoc? {
        guard let id else { return doc.moodboards.first }
        return doc.moodboards.first { $0.id == id }
    }

    func addItemsToMoodboard(_ itemIds: [String], boardId: String? = nil) -> String {
        let destination = destinationBoard(boardId)
        guard boardId == nil || destination != nil else { return "" }
        var board = destination ?? MoodboardDoc(id: "mb_\(UUID().uuidString.prefix(8))", name: TroveL10n.t("moodboard.default_name", fallback: "默认情绪板"), items: [])
        var existing = Set(board.items.map(\.itemId))
        let priorCount = board.items.count
        var col = priorCount
        for id in itemIds where !id.isEmpty && existing.insert(id).inserted {
            let gx = Double(col % 5) * 230.0 + 40.0
            let gy = Double(col / 5) * 230.0 + 40.0
            board.items.append(MoodboardNode(
                id: "n_\(UUID().uuidString.prefix(8))",
                itemId: id,
                x: gx,
                y: gy,
                w: 200,
                h: 200,
                zIndex: board.items.count + 1
            ))
            col += 1
        }
        guard col != priorCount else { return destination?.id ?? "" }
        guard upsertMoodboard(board) else { return "" }
        return board.id
    }

    // MARK: - OCR Cache Persistence

    /// Coalesced off-MainActor OCR batch commit combining non-empty OCR text, Rust FTS index update,
    /// and negative empty-scan stamps into ONE background persistence pass and ONE `revision` pulse.
    func mergeOCRBatchAsync(
        results: [String: String],
        emptyStamps: [String: String],
        lib: TroveLibraryHandle?
    ) async {
        var cleaned: [String: String] = [:]
        if !results.isEmpty {
            cleaned.reserveCapacity(results.count)
            for (k, v) in results {
                let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    cleaned[k] = trimmed
                }
            }
        }
        var changedEmpty: [String: String] = [:]
        if !emptyStamps.isEmpty {
            changedEmpty.reserveCapacity(emptyStamps.count)
            for (k, stamp) in emptyStamps where !k.isEmpty && !stamp.isEmpty {
                guard cleaned[k] == nil, ocrCache[k] == nil else { continue }
                if ocrEmptyCache[k] != stamp {
                    changedEmpty[k] = stamp
                }
            }
        }
        guard !cleaned.isEmpty || !changedEmpty.isEmpty else { return }

        if isSQLiteBacked {
            guard let boundLib = lib ?? libHandle, boundLib === libHandle else { return }
            if let canMutate = canMutateManagedStore, !canMutate() {
                return
            }
            let cleanedSnap = cleaned
            let emptySnap = changedEmpty
            let writeRes = await Task.detached(priority: .utility) {
                var error: String?
                var resultsOk = cleanedSnap.isEmpty
                var emptyOk = emptySnap.isEmpty
                if !cleanedSnap.isEmpty {
                    let res = boundLib.workflowMutate(op: "ocr.merge", payload: ["entries": cleanedSnap])
                    if res?["status"] as? String == "success" {
                        resultsOk = true
                        _ = boundLib.setOCRMap(cleanedSnap)
                    } else {
                        error = res?["message"] as? String ?? TroveLibraryHandle.lastError()?.displayText ?? "ocr.merge"
                    }
                }
                if !emptySnap.isEmpty {
                    let res = boundLib.workflowMutate(op: "ocr.merge_empty", payload: ["entries": emptySnap])
                    if res?["status"] as? String == "success" {
                        emptyOk = true
                    } else {
                        error = res?["message"] as? String ?? TroveLibraryHandle.lastError()?.displayText ?? "ocr.merge_empty"
                    }
                }
                return (resultsOk: resultsOk, emptyOk: emptyOk, error: error)
            }.value

            guard libHandle === boundLib else { return }
            if let error = writeRes.error { onMutationError?(error) }
            var didMutate = false
            if writeRes.resultsOk && !cleaned.isEmpty {
                for (k, v) in cleaned {
                    ocrCache[k] = v
                    ocrEmptyCache.removeValue(forKey: k)
                }
                didMutate = true
            }
            if writeRes.emptyOk && !changedEmpty.isEmpty {
                for (k, stamp) in changedEmpty {
                    if ocrCache[k] == nil {
                        ocrEmptyCache[k] = stamp
                    }
                }
                didMutate = true
            }
            if didMutate {
                revision &+= 1
            }
            return
        }

        // Legacy Eagle `.library` JSON backing: update RAM once, push Rust OCR map off-MainActor, debounce disk writes.
        var removedFromEmpty = false
        for (k, v) in cleaned {
            ocrCache[k] = v
            if ocrEmptyCache.removeValue(forKey: k) != nil {
                removedFromEmpty = true
            }
        }
        for (k, stamp) in changedEmpty {
            ocrEmptyCache[k] = stamp
        }
        revision &+= 1

        if let lib, !cleaned.isEmpty {
            let key = libKey
            let cleanedSnap = cleaned
            await Task.detached(priority: .utility) {
                _ = lib.setOCRMap(cleanedSnap)
            }.value
            guard key == libKey else { return }
        }

        if !cleaned.isEmpty, let url = ocrURL {
            let snapshot = ocrCache
            pendingOCRSaveWork?.cancel()
            let work = DispatchWorkItem {
                Self.writeAtomicJSON(snapshot, to: url, label: "ocr")
            }
            pendingOCRSaveWork = work
            ioQueue.asyncAfter(deadline: .now() + 0.12, execute: work)
        }
        if removedFromEmpty || !changedEmpty.isEmpty {
            scheduleOCREmptySave()
        }
    }

    func mergeOCRResults(_ newEntries: [String: String]) {
        guard !newEntries.isEmpty else { return }
        var cleaned: [String: String] = [:]
        cleaned.reserveCapacity(newEntries.count)
        for (k, v) in newEntries {
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                cleaned[k] = trimmed
            }
        }
        guard !cleaned.isEmpty else { return }

        if isSQLiteBacked {
            guard mutateSQLite(op: "ocr.merge", payload: ["entries": cleaned]) else { return }
            for (k, v) in cleaned {
                ocrCache[k] = v
                ocrEmptyCache.removeValue(forKey: k)
            }
            revision &+= 1
            return
        }

        var removedFromEmpty = false
        for (k, v) in cleaned {
            ocrCache[k] = v
            if ocrEmptyCache.removeValue(forKey: k) != nil {
                removedFromEmpty = true
            }
        }
        revision &+= 1
        if let url = ocrURL {
            let snapshot = ocrCache
            pendingOCRSaveWork?.cancel()
            let work = DispatchWorkItem {
                Self.writeAtomicJSON(snapshot, to: url, label: "ocr")
            }
            pendingOCRSaveWork = work
            ioQueue.asyncAfter(deadline: .now() + 0.12, execute: work)
        }
        if removedFromEmpty {
            scheduleOCREmptySave()
        }
    }

    /// Records confirmed no-text OCR scan stamps (`itemId -> "mtime:size"`) so future OCR passes
    /// skip unchanged items without repeatedly running Vision OCR.
    func mergeOCREmptyStamps(_ newEntries: [String: String]) {
        guard !newEntries.isEmpty else { return }
        var changed: [String: String] = [:]
        for (k, stamp) in newEntries where !k.isEmpty && !stamp.isEmpty {
            guard ocrCache[k] == nil else { continue }
            if ocrEmptyCache[k] != stamp {
                changed[k] = stamp
            }
        }
        guard !changed.isEmpty else { return }
        if isSQLiteBacked {
            guard mutateSQLite(op: "ocr.merge_empty", payload: ["entries": changed]) else { return }
            for (k, stamp) in changed {
                ocrEmptyCache[k] = stamp
            }
            revision &+= 1
            return
        }
        for (k, stamp) in changed {
            ocrEmptyCache[k] = stamp
        }
        revision &+= 1
        scheduleOCREmptySave()
    }

    func isOCREmptyUpToDate(itemId: String, stamp: String) -> Bool {
        guard !stamp.isEmpty else { return false }
        return ocrEmptyCache[itemId] == stamp
    }

    private func scheduleOCREmptySave() {
        guard !isSQLiteBacked, let url = ocrEmptyURL else { return }
        let snapshot = ocrEmptyCache
        pendingOCREmptySaveWork?.cancel()
        let work = DispatchWorkItem {
            Self.writeAtomicJSON(snapshot, to: url, label: "ocr_empty")
        }
        pendingOCREmptySaveWork = work
        ioQueue.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    func ocrCacheBytes() -> Int64 {
        if isSQLiteBacked {
            var total: Int64 = 0
            for (k, v) in ocrCache {
                total += Int64(k.utf8.count + v.utf8.count)
            }
            return total
        }
        let fm = FileManager.default
        var total: Int64 = 0
        for url in [ocrURL, ocrEmptyURL].compactMap({ $0 }) {
            if fm.fileExists(atPath: url.path),
               let attrs = try? fm.attributesOfItem(atPath: url.path),
               let sz = attrs[.size] as? Int64
            {
                total += max(0, sz)
            }
        }
        return total
    }

    func clearOCRCache(lib: TroveLibraryHandle?) {
        pendingOCRSaveWork?.cancel()
        pendingOCRSaveWork = nil
        pendingOCREmptySaveWork?.cancel()
        pendingOCREmptySaveWork = nil

        let previousKeys = Array(ocrCache.keys)

        if isSQLiteBacked {
            guard mutateSQLite(op: "ocr.clear", payload: [:]) else { return }
            ocrCache = [:]
            ocrEmptyCache = [:]
            revision &+= 1
        } else {
            ocrCache = [:]
            ocrEmptyCache = [:]
            revision &+= 1
            let urlsToDelete = [ocrURL, ocrEmptyURL].compactMap { $0 }
            if !urlsToDelete.isEmpty {
                ioQueue.sync {
                    let fm = FileManager.default
                    for url in urlsToDelete where fm.fileExists(atPath: url.path) {
                        do {
                            try fm.removeItem(at: url)
                        } catch {
                            fputs("[ExtendedMetadataStore] failed removing OCR cache at \(url.path): \(error.localizedDescription)\n", stderr)
                        }
                    }
                }
            }
        }

        if let lib, !previousKeys.isEmpty {
            let clearPayload = Dictionary(uniqueKeysWithValues: previousKeys.map { ($0, "") })
            _ = lib.setOCRMap(clearPayload)
        }
    }
}
