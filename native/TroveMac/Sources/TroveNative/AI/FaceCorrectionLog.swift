import Foundation

/// Persist a bounded inverse log, not embeddings or a copy of the entire index
/// per edit. Row positions are meaningful only at the exact saved revision.
struct FaceCorrectionLog: Codable, Sendable {
    struct Change: Codable, Sendable {
        let kind: FaceEditKind
        let date: Date
        let before: [Int: FaceRecord]
        let people: [FacePersonRecord]
        let affected: Set<String>

        init(edit: FaceEditRecord, from old: FaceIndexMeta, to new: FaceIndexMeta) {
            kind = edit.kind
            date = edit.date
            var rows = [Int: FaceRecord]()
            var touched = Set<String>()
            for row in old.faces.indices where old.faces[row] != new.faces[row] {
                rows[row] = old.faces[row]
                touched.insert(old.faces[row].p)
                touched.insert(new.faces[row].p)
            }
            let prior = Dictionary(uniqueKeysWithValues: old.people.map { ($0.id, $0) })
            let remaining = Set(new.people.map(\.id))
            for person in new.people {
                if prior[person.id] != person { touched.insert(person.id) }
            }
            touched.formUnion(prior.keys.filter { !remaining.contains($0) })
            touched.remove("")
            before = rows
            affected = touched
            people = old.people.filter { touched.contains($0.id) }
        }

        func restore(_ meta: inout FaceIndexMeta) {
            for (row, old) in before { meta.faces[row] = old }
            meta.people.removeAll { affected.contains($0.id) }
            meta.people += people
        }
    }

    var stamp: TimeInterval
    var changes: [Change]

    static func file(_ dir: URL) -> URL { dir.appendingPathComponent("corrections.json") }

    static func load(_ dir: URL, stamp: TimeInterval) -> Self {
        guard let data = try? Data(contentsOf: file(dir)),
              let log = try? JSONDecoder().decode(Self.self, from: data),
              log.stamp == stamp else { return Self(stamp: stamp, changes: []) }
        return log
    }

    static func record(dir: URL, old: FaceIndexMeta, new: FaceIndexMeta, edit: FaceEditRecord) throws -> Self {
        var log = load(dir, stamp: old.updatedAt)
        if edit.kind == .undo {
            _ = log.changes.popLast()
        } else if old.faces.count == new.faces.count {
            let item = Change(edit: edit, from: old, to: new)
            if !item.before.isEmpty || !item.affected.isEmpty {
                log.changes.append(item)
                log.changes = Array(log.changes.suffix(10))
            }
        }
        log.stamp = new.updatedAt
        try AICoreMLSupport.writeAtomicJSON(log, to: file(dir))
        return log
    }
}

extension FaceRecognitionEngine {
    var lastCorrection: FaceCorrectionLog.Change? {
        guard let log = correctionLog, withFaceMetadata({ $0?.updatedAt }) == log.stamp else { return nil }
        return log.changes.last
    }

    func undoCorrection(appState: AppState) {
        guard !isScanning, !appState.visiblePeopleCatalog.locked, let change = lastCorrection,
              withFaceMetadata({ meta in
                  guard let meta else { return false }
                  return change.before.allSatisfy { row, face in
                      meta.faces.indices.contains(row) && meta.faces[row].resolvedFaceId(row: row) == face.resolvedFaceId(row: row)
                  }
              }) else {
            appState.showToast(PeopleText.t("edit.stale"), severity: .warning)
            return
        }
        let labels = Dictionary(uniqueKeysWithValues: change.people.map { ($0.id, $0.displayLabel) })
        var remap = [String: String]()
        for p in people {
            if let old = labels[p.id], p.displayLabel != old { remap[p.displayLabel] = old }
        }
        mutateAndPersist(appState: appState, writeEmbeddings: true, scopeRemap: remap,
                         fallbackRemovedPersonScope: true, edit: .undo) { meta, matrix, index in
            change.restore(&meta)
            if let index {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &meta, vecIndex: index, touchedPids: change.affected)
            } else {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &meta, embs: &matrix)
            }
        }
        if let dir = editingDirectory {
            for p in change.people { ensureCoverCrop(pid: p.id, dir: dir) }
        }
    }
}

/// Human decisions survive replacement of the derived model files. Keep only
/// anchors that were explicitly assigned, ignored or chosen as a cover.
struct FaceManualArchive: Codable, Sendable {
    struct Asset: Codable, Sendable {
        let stamp: FaceItemRecord
        let faces: [FaceRecord]
    }
    var items = [String: Asset]()
    var people = [FacePersonRecord]()
    let model: String

    static func file(_ dir: URL) -> URL {
        AIIndexStore(dir).root.appendingPathComponent("manual-faces.json")
    }

    init(_ meta: FaceIndexMeta) {
        model = meta.modelId
        let named = Set(meta.people.filter(\.isNamed).map(\.id))
        var ids = Set<String>()
        for (id, stamp) in meta.items {
            let faces = stamp.r.compactMap { row -> FaceRecord? in
                guard meta.faces.indices.contains(row) else { return nil }
                let f = meta.faces[row]
                guard f.pinned == true || f.ignored == true || (f.cover == true && named.contains(f.p)) else { return nil }
                ids.insert(f.p)
                return f
            }
            if !faces.isEmpty { items[id] = Asset(stamp: stamp, faces: faces) }
        }
        people = meta.people.filter { ids.contains($0.id) }
    }

    func save(_ dir: URL) throws {
        try AICoreMLSupport.writeAtomicJSON(self, to: Self.file(dir))
    }

    static func read(_ dir: URL) -> Self? {
        guard let data = try? Data(contentsOf: file(dir)) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    /// The two directions must both be unique. Never assign a name by proximity
    /// to a different photo, a changed file or an ambiguous overlapping face.
    func restore(items current: [String: FaceItemRecord], faces: inout [FaceRecord], people: inout [FacePersonRecord]) -> Int {
        var restored = Set<String>()
        var covers = [String: Int]()
        var missing = 0
        for (id, old) in items {
            guard let stamp = current[id] else { continue }
            // A replaced file is still in scope, but the old assignment is unsafe.
            // Count it as unresolved so a rebuild cannot retire the named original.
            guard old.stamp.m == stamp.m && old.stamp.s == stamp.s else {
                missing += old.faces.count
                continue
            }
            let pairs = FaceModelTransfer.uniquePairs(old: old.faces, prior: Array(old.faces.indices), current: faces, rows: stamp.r)
            missing += old.faces.count - pairs.count
            for (row, original) in pairs {
                let anchor = old.faces[original]
                faces[row].p = anchor.p
                faces[row].pinned = anchor.pinned
                faces[row].ignored = anchor.ignored
                restored.insert(anchor.p)
                if anchor.cover == true { covers[anchor.p] = row }
            }
        }
        let existing = Set(people.map(\.id))
        people += self.people.filter { !existing.contains($0.id) && restored.contains($0.id) }
        for i in people.indices {
            if let row = covers[people[i].id] { people[i].cover = row }
        }
        return missing
    }
}
