import Foundation

/// Different models' vector spaces are unrelated. Only compare normalized boxes
/// on the same unchanged asset, and require an unambiguous pairing both ways.
struct FaceModelTransfer: Sendable {
    struct Candidate: Identifiable, Sendable {
        let id: String
        let old: FacePersonRecord
        let rows: [Int]
        let sample: Int
    }

    struct Issue: Identifiable, Sendable {
        let id: String
        let name: String
        let reason: String
    }

    struct Comparison: Sendable {
        var candidates = [Candidate]()
        var unresolved = [Issue]()
        var ignored = [Int]()
    }

    let sourceModel: String
    let destinationModel: String
    let revision: UInt64
    let vault: UInt64
    let candidates: [Candidate]
    let unresolved: [Issue]
    let ignored: [Int]
    let sourceCrops: URL

    static func match(old: FaceIndexMeta, current: FaceIndexMeta) -> [Candidate] {
        compare(old: old, current: current).candidates
    }

    static func compare(old: FaceIndexMeta, current: FaceIndexMeta) -> Comparison {
        var result = Comparison()
        guard old.modelId != current.modelId, old.library == current.library else { return result }
        let sources = Dictionary(uniqueKeysWithValues: old.people.filter { $0.hidden != true }.map { ($0.id, $0) })
        let targets = Dictionary(uniqueKeysWithValues: current.people.filter { $0.hidden != true }.map { ($0.id, $0) })
        let usedNames = Set(current.people.filter(\.isNamed).map { $0.name.lowercased() })
        var bySource: [String: Set<String>] = [:]
        var byTarget: [String: Set<String>] = [:]
        var rows: [String: [Int]] = [:]
        var samples = [String: Int]()
        for (itemID, now) in current.items {
            guard !Task.isCancelled else { return Comparison() }
            guard let prior = old.items[itemID], now.m == prior.m, now.s == prior.s else { continue }
            let pairs = uniquePairs(old: old.faces, prior: prior.r, current: current.faces, rows: now.r)
            for (r, index) in pairs {
                guard old.faces[index].i == itemID, current.faces[r].i == itemID,
                      current.faces[r].ignored != true,
                      targets[current.faces[r].p] != nil else { continue }
                let source = old.faces[index]
                let target = current.faces[r]
                if source.ignored == true {
                    if target.pinned != true && targets[target.p]?.isNamed == false { result.ignored.append(r) }
                    continue
                }
                if samples[target.p] == nil || sources[source.p]?.cover == index { samples[target.p] = index }
                bySource[source.p, default: []].insert(target.p)
                byTarget[target.p, default: []].insert(source.p)
                if source.pinned == true && target.pinned != true {
                    rows[target.p, default: []].append(r)
                }
            }
        }

        result.candidates = byTarget.compactMap { id, identities -> Candidate? in
            guard identities.count == 1, let oldID = identities.first,
                  bySource[oldID]?.count == 1, let source = sources[oldID],
                  let target = targets[id], let sample = samples[id] else { return nil }
            if source.isNamed {
                guard target.isNamed ? source.name == target.name : !usedNames.contains(source.name.lowercased()) else { return nil }
            } else if target.isNamed { return nil }
            let pins = rows[id] ?? []
            guard source.isNamed || !pins.isEmpty else { return nil }
            return Candidate(id: id, old: source, rows: pins, sample: sample)
        }.sorted { $0.old.seq < $1.old.seq }
        let matched = Set(result.candidates.map { $0.old.id })
        for p in old.people where p.isNamed && p.hidden != true && !matched.contains(p.id) {
            let linked = bySource[p.id] ?? []
            let reason: String
            if linked.isEmpty { reason = "noMatch" }
            else if linked.count != 1 || linked.contains(where: { byTarget[$0]?.count != 1 }) { reason = "ambiguous" }
            else { reason = "occupied" }
            result.unresolved.append(Issue(id: p.id, name: p.displayLabel, reason: reason))
        }
        result.ignored.sort()
        return result
    }

    static func uniquePairs(old: [FaceRecord], prior: [Int], current: [FaceRecord], rows: [Int]) -> [Int: Int] {
        var matched = [Int: [Int]]()
        var usage = [Int: Int]()
        for r in rows where current.indices.contains(r) {
            guard let box = rect(current[r]) else { continue }
            for previous in prior where old.indices.contains(previous) {
                guard let prevBox = rect(old[previous]), box.intersects(prevBox) else { continue }
                let intersection = box.intersection(prevBox)
                let area = intersection.width * intersection.height
                let union = box.width * box.height + prevBox.width * prevBox.height - area
                guard area >= 0.75 * union else { continue }
                matched[r, default: []].append(previous)
                usage[previous, default: 0] += 1
            }
        }
        return matched.compactMapValues { candidates in
            guard candidates.count == 1, let index = candidates.first, usage[index] == 1 else { return nil }
            return index
        }
    }

    private static func rect(_ face: FaceRecord) -> CGRect? {
        guard let b = face.bn, b.count == 4, b[2] > 0, b[3] > 0 else { return nil }
        return CGRect(x: CGFloat(b[0]), y: CGFloat(b[1]), width: CGFloat(b[2]), height: CGFloat(b[3]))
    }
}

extension FaceRecognitionEngine {
    func prepareTransfer(_ state: AppState) async throws -> FaceModelTransfer? {
        guard let target = withFaceMetadata({ $0 }), !state.visiblePeopleCatalog.locked,
              target.modelId == state.aiModels.activeFacePackId, !isScanning else { return nil }
        let pack = target.modelId == AIModelManager.faceKPRPEId ? AIModelManager.faceAuraFaceId : AIModelManager.faceKPRPEId
        let url = Self.cacheDirectory(for: URL(fileURLWithPath: state.libraryPath), packId: pack)
            .appendingPathComponent("index.json")
        let revision = catalogRevision
        let vault = state.privacyVault.stateRevision
        let transfer = try await Task.detached(priority: .utility) { () -> FaceModelTransfer? in
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let source = try JSONDecoder().decode(FaceIndexMeta.self, from: Data(contentsOf: url))
            guard source.library == target.library, source.modelId == pack else { return nil }
            let review = FaceModelTransfer.compare(old: source, current: target)
            return FaceModelTransfer(sourceModel: source.modelId, destinationModel: target.modelId, revision: revision,
                                     vault: vault, candidates: review.candidates, unresolved: review.unresolved,
                                     ignored: review.ignored, sourceCrops: url.deletingLastPathComponent().appendingPathComponent("face_crops"))
        }.value
        guard !Task.isCancelled, revision == catalogRevision, vault == state.privacyVault.stateRevision else { return nil }
        return transfer
    }

    func applyTransfer(_ plan: FaceModelTransfer, selected: Set<String>, queries: Set<String> = [],
                       ignored: Set<Int> = [], appState: AppState) {
        guard plan.revision == catalogRevision, plan.vault == appState.privacyVault.stateRevision,
              plan.destinationModel == appState.aiModels.activeFacePackId, !appState.visiblePeopleCatalog.locked, !isScanning else {
            appState.showToast(PeopleText.t("edit.stale"), severity: .warning)
            return
        }
        let choices = Dictionary(uniqueKeysWithValues: plan.candidates.filter { selected.contains($0.id) }.map { ($0.id, $0) })
        let ignoredRows = ignored.intersection(plan.ignored)
        guard !choices.isEmpty || !ignoredRows.isEmpty else { return }
        var remap: [String: String] = [:]
        for person in people {
            if let old = choices[person.id]?.old, old.isNamed { remap[person.displayLabel] = old.name }
        }
        let snapshots = appState.workbench.queries.filter { queries.contains($0.id) }
        mutateAndPersist(appState: appState, writeEmbeddings: !ignoredRows.isEmpty, scopeRemap: remap,
                         fallbackRemovedPersonScope: !ignoredRows.isEmpty, edit: .transfer,
                         afterSave: { state in
            for snapshot in snapshots where state.workbench.queries.contains(snapshot) {
                guard let updated = snapshot.rebound(using: plan, selected: selected) else { continue }
                state.workbench.replaceQuery(updated)
            }
        }) { meta, matrix, index in
            for i in meta.people.indices {
                guard let candidate = choices[meta.people[i].id] else { continue }
                if candidate.old.isNamed { meta.people[i].name = candidate.old.name }
                for r in candidate.rows { meta.faces[r].pinned = true }
            }
            guard !ignoredRows.isEmpty else { return }
            var touched = Set<String>()
            for row in ignoredRows {
                touched.insert(meta.faces[row].p)
                meta.faces[row].p = ""
                meta.faces[row].ignored = true
                meta.faces[row].pinned = false
            }
            if let index {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &meta, vecIndex: index, touchedPids: touched)
            } else {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &meta, embs: &matrix)
            }
        }
    }
}
