import Accelerate
import Foundation

extension FaceRecognitionEngine {
    // MARK: - Person & Face Curation Operations

    /// Checks whether another person already owns `name` (case-insensitive) so callers can avoid silent merges.
    func existingPerson(matchingName name: String, excludingPid pid: String? = nil) -> FacePersonRecord? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return people.first {
            $0.id != pid && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }

    /// Renames `pid` to `newName`. By default (`allowMergeOnCollision == false`), refuses accidental silent
    /// merges when another person already has the same name, surfacing an actionable warning toast with an
    /// explicit one-click merge button instead of silently fusing two identities.
    @discardableResult
    func renamePerson(
        pid: String,
        newName: String,
        appState: AppState,
        allowMergeOnCollision: Bool = false,
        showCollisionToast: Bool = true
    ) -> FaceRenameOutcome {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unchanged }
        if let cur = people.first(where: { $0.id == pid }), cur.name.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed {
            return .unchanged
        }

        if let existing = existingPerson(matchingName: trimmed, excludingPid: pid) {
            if allowMergeOnCollision {
                mergePeople(sourcePids: [pid], targetPid: existing.id, appState: appState)
                return .mergedInto(targetPid: existing.id, name: existing.displayLabel)
            }
            if showCollisionToast {
                appState.showToast(
                    TroveL10n.f(
                        "people.toast.name_collision",
                        fallback: "已存在名为「%@」的人物（%d 张），未自动合并；如需合并请点按右侧按钮或使用「合并」功能",
                        existing.displayLabel,
                        existing.n
                    ),
                    severity: .warning,
                    viewActionTitle: TroveL10n.t("people.merge.action", fallback: "合并到此人")
                ) { [weak self, weak appState] in
                    guard let self, let appState else { return }
                    self.mergePeople(sourcePids: [pid], targetPid: existing.id, appState: appState)
                }
            }
            return .nameCollision(
                existingPid: existing.id,
                existingName: existing.displayLabel,
                existingFaceCount: existing.n
            )
        }

        let oldLabel = people.first(where: { $0.id == pid })?.displayLabel
        let remap: [String: String] = (oldLabel != nil && oldLabel != trimmed) ? [oldLabel!: trimmed] : [:]

        mutateAndPersist(appState: appState, writeEmbeddings: false, scopeRemap: remap, edit: .rename) { m, _ in
            guard let idx = m.people.firstIndex(where: { $0.id == pid }) else { return }
            m.people[idx].name = trimmed
            for fIdx in m.faces.indices where m.faces[fIdx].p == pid && !(m.faces[fIdx].ignored ?? false) {
                m.faces[fIdx].pinned = true
            }
        }
        appState.showToast(TroveL10n.f("people.toast.renamed", fallback: "已将人物命名为「%@」", trimmed))
        return .renamed(pid: pid, name: trimmed)
    }

    /// Clears a named person's custom name back to its unnamed fallback label (`人物 <seq>`),
    /// keeping `.person(...)` scope and navigation history in sync.
    @discardableResult
    func clearPersonName(pid: String, appState: AppState) -> FaceRenameOutcome {
        guard let current = people.first(where: { $0.id == pid }), current.isNamed else {
            return .unchanged
        }
        let oldLabel = current.displayLabel
        var updated = current
        updated.name = ""
        let fallbackLabel = updated.displayLabel

        let remap: [String: String] = (oldLabel != fallbackLabel) ? [oldLabel: fallbackLabel] : [:]
        mutateAndPersist(appState: appState, writeEmbeddings: false, scopeRemap: remap, edit: .rename) { m, _ in
            guard let idx = m.people.firstIndex(where: { $0.id == pid }) else { return }
            m.people[idx].name = ""
        }
        appState.showToast(TroveL10n.f("people.toast.name_cleared", fallback: "已清除「%@」的姓名", oldLabel))
        return .cleared(pid: pid, fallbackLabel: fallbackLabel)
    }

    func mergePeople(sourcePids: [String], targetPid: String, appState: AppState) {
        let srcSet = Set(sourcePids).subtracting([targetPid])
        guard !srcSet.isEmpty, !isScanning,
              let snapshot = withFaceMetadata({ FaceMergeSnapshot(meta: $0, source: srcSet, target: targetPid) })
        else {
            appState.showToast(PeopleText.t("edit.busy"), severity: .warning)
            return
        }

        var remap: [String: String] = [:]
        if let targetLabel = people.first(where: { $0.id == targetPid })?.displayLabel {
            for p in people where srcSet.contains(p.id) {
                remap[p.displayLabel] = targetLabel
            }
        }

        mutateAndPersist(appState: appState, writeEmbeddings: true, scopeRemap: remap, edit: .merge, merge: snapshot) { m, embs, vh in
            guard m.people.contains(where: { $0.id == targetPid }) else { return }
            for idx in m.faces.indices where srcSet.contains(m.faces[idx].p) {
                m.faces[idx].p = targetPid
                m.faces[idx].pinned = true
            }
            if let vh {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, vecIndex: vh, touchedPids: srcSet.union([targetPid]))
            } else {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, embs: &embs)
            }
        }
        appState.didMergePeople(sources: srcSet, target: targetPid)
    }

    func splitFaces(fromPid: String, faceRows: [Int], newName: String = "", appState: AppState) {
        let rowSet = Set(faceRows)
        guard !rowSet.isEmpty else { return }
        var createdPid = ""
        let trimmedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)

        mutateAndPersist(appState: appState, writeEmbeddings: true, fallbackRemovedPersonScope: true, edit: .split) { m, embs, vh in
            let nextNum = (m.people.compactMap { p -> Int? in
                p.id.hasPrefix("p") ? Int(p.id.dropFirst()) : nil
            }.max() ?? 0) + 1
            let nextSeq = (m.people.map(\.seq).max() ?? 0) + 1
            createdPid = "p\(nextNum)"

            var validRows: [Int] = []
            for r in rowSet where r >= 0 && r < m.faces.count && m.faces[r].p == fromPid {
                m.faces[r].p = createdPid
                // Always pin manually split faces (even when unnamed) so the next recluster never sucks them back.
                m.faces[r].pinned = true
                validRows.append(r)
            }
            guard !validRows.isEmpty else {
                createdPid = ""
                return
            }

            let cover = validRows.max { FaceClustering.coverScore(for: m.faces[$0]) < FaceClustering.coverScore(for: m.faces[$1]) } ?? validRows[0]
            m.people.append(FacePersonRecord(
                id: createdPid,
                name: trimmedName,
                seq: nextSeq,
                n: validRows.count,
                row: m.faces.count + m.people.count,
                cover: cover,
                favorite: false,
                hidden: false
            ))
            if !fromPid.isEmpty {
                let pairKey = fromPid < createdPid ? "\(fromPid)|\(createdPid)" : "\(createdPid)|\(fromPid)"
                var dismissed = m.dismissedMerges ?? []
                if !dismissed.contains(pairKey) {
                    dismissed.append(pairKey)
                }
                m.dismissedMerges = dismissed
            }
            if let vh {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, vecIndex: vh, touchedPids: [fromPid, createdPid])
            } else {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, embs: &embs)
            }
        }
        if !createdPid.isEmpty, let dir = editingDirectory {
            ensureCoverCrop(pid: createdPid, dir: dir)
            appState.showToast("已拆分出新人物")
        }
    }

    func moveFaces(fromPid: String, faceRows: [Int], toPid: String, appState: AppState) {
        let rowSet = Set(faceRows)
        guard !rowSet.isEmpty, fromPid != toPid else { return }
        mutateAndPersist(appState: appState, writeEmbeddings: true, fallbackRemovedPersonScope: true, edit: .move) { m, embs, vh in
            guard m.people.contains(where: { $0.id == toPid }) else { return }
            var touched: Set<String> = [fromPid, toPid]
            for r in rowSet where r >= 0 && r < m.faces.count {
                if !m.faces[r].p.isEmpty { touched.insert(m.faces[r].p) }
                m.faces[r].ignored = false
                m.faces[r].p = toPid
                m.faces[r].pinned = true
            }
            if let vh {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, vecIndex: vh, touchedPids: touched)
            } else {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, embs: &embs)
            }
        }
        appState.showToast("已移动 \(rowSet.count) 张人脸")
    }

    func assignFace(faceRow: Int, toNameOrExistingPid: String, appState: AppState) {
        let trimmed = toNameOrExistingPid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let match = people.first(where: { $0.id == trimmed || $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            let curPid = withFaceMetadata { meta -> String? in
                guard let m = meta, faceRow >= 0 && faceRow < m.faces.count else { return nil }
                return m.faces[faceRow].p
            }
            if curPid == match.id { return }
            moveFaces(fromPid: curPid ?? "", faceRows: [faceRow], toPid: match.id, appState: appState)
            return
        }

        let (curPid, curCount) = withFaceMetadata { meta -> (String, Int) in
            guard let m = meta, faceRow >= 0 && faceRow < m.faces.count else { return ("", 0) }
            let pid = m.faces[faceRow].p
            let pCount = m.people.first(where: { $0.id == pid })?.n ?? 0
            return (pid, pCount)
        }
        if curCount <= 1, !curPid.isEmpty {
            renamePerson(pid: curPid, newName: trimmed, appState: appState)
        } else {
            splitFaces(fromPid: curPid, faceRows: [faceRow], newName: trimmed, appState: appState)
        }
    }

    func ignoreFaces(faceRows: [Int], appState: AppState) {
        let rowSet = Set(faceRows)
        guard !rowSet.isEmpty else { return }
        mutateAndPersist(appState: appState, writeEmbeddings: true, fallbackRemovedPersonScope: true, edit: .ignore) { m, embs, vh in
            var touched = Set<String>()
            for r in rowSet where r >= 0 && r < m.faces.count {
                if !m.faces[r].p.isEmpty { touched.insert(m.faces[r].p) }
                m.faces[r].ignored = true
                m.faces[r].p = ""
                m.faces[r].pinned = false
            }
            if let vh {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, vecIndex: vh, touchedPids: touched)
            } else {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, embs: &embs)
            }
        }
        appState.showToast("已忽略 \(rowSet.count) 张人脸（可在已忽略回收站随时恢复）")
    }

    /// Restores ignored faces either into `targetPid` or by matching to the closest person centroid
    /// (creating a new unnamed person when no centroid exceeds the clustering threshold).
    func restoreIgnoredFaces(faceRows: [Int], targetPid: String? = nil, appState: AppState) {
        let rowSet = Set(faceRows)
        guard !rowSet.isEmpty else { return }
        var createdPids: [String] = []
        var restoredCount = 0

        mutateAndPersist(appState: appState, writeEmbeddings: true, edit: .restore) { m, embs, vh in
            var nextNum = (m.people.compactMap { p -> Int? in
                p.id.hasPrefix("p") ? Int(p.id.dropFirst()) : nil
            }.max() ?? 0) + 1
            var nextSeq = (m.people.map(\.seq).max() ?? 0) + 1
            let dim = m.dim
            let hasEmbs = dim > 0 && embs.count >= (m.faces.count + m.people.count) * dim

            // When Rust VecIndex is active, batch-fetch ONLY the restored face vectors + active person centroids.
            var vecMap: [UInt64: [Float]] = [:]
            if let vh, dim > 0 {
                var needUids: [UInt64] = []
                for r in rowSet where r >= 0 && r < m.faces.count {
                    needUids.append(m.faces[r].vecUid(row: r))
                }
                for p in m.people where !(p.hidden ?? false) {
                    needUids.append(Self.centroidUid(forPersonId: p.id))
                }
                vecMap = vh.getVectorsBatch(uids: needUids)
            }
            var touched = Set<String>()

            for r in rowSet.sorted() where r >= 0 && r < m.faces.count && (m.faces[r].ignored ?? false) {
                m.faces[r].ignored = false
                if let explicit = targetPid, m.people.contains(where: { $0.id == explicit }) {
                    m.faces[r].p = explicit
                    m.faces[r].pinned = true
                    touched.insert(explicit)
                    restoredCount += 1
                    continue
                }

                // Auto-match to closest existing person centroid if >= clusterThreshold.
                var bestPid: String?
                var bestSim: Float = m.clusterThreshold
                if let vh, dim > 0 {
                    _ = vh
                    if let fVec = vecMap[m.faces[r].vecUid(row: r)], fVec.count == dim {
                        for p in m.people where !(p.hidden ?? false) {
                            guard let pVec = vecMap[Self.centroidUid(forPersonId: p.id)], pVec.count == dim else { continue }
                            var dot: Float = 0
                            vDSP_dotpr(fVec, 1, pVec, 1, &dot, vDSP_Length(dim))
                            if dot >= bestSim {
                                bestSim = dot
                                bestPid = p.id
                            }
                        }
                    }
                } else if hasEmbs {
                    let fOff = r * dim
                    embs.withUnsafeBufferPointer { ep in
                        guard let base = ep.baseAddress else { return }
                        for p in m.people where !(p.hidden ?? false) {
                            let pOff = p.row * dim
                            guard pOff + dim <= embs.count else { continue }
                            var dot: Float = 0
                            vDSP_dotpr(base.advanced(by: fOff), 1, base.advanced(by: pOff), 1, &dot, vDSP_Length(dim))
                            if dot >= bestSim {
                                bestSim = dot
                                bestPid = p.id
                            }
                        }
                    }
                }

                if let matched = bestPid {
                    m.faces[r].p = matched
                    touched.insert(matched)
                } else {
                    let newPid = "p\(nextNum)"
                    nextNum += 1
                    m.faces[r].p = newPid
                    m.people.append(FacePersonRecord(
                        id: newPid,
                        name: "",
                        seq: nextSeq,
                        n: 1,
                        row: m.faces.count + m.people.count,
                        cover: r,
                        favorite: false,
                        hidden: false
                    ))
                    nextSeq += 1
                    createdPids.append(newPid)
                    touched.insert(newPid)
                }
                restoredCount += 1
            }

            if restoredCount > 0 {
                if let vh {
                    FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, vecIndex: vh, touchedPids: touched)
                } else {
                    FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, embs: &embs)
                }
            }
        }

        if let dir = editingDirectory {
            for pid in createdPids {
                ensureCoverCrop(pid: pid, dir: dir)
            }
        }
        if restoredCount > 0 {
            appState.showToast("已恢复 \(restoredCount) 张人脸")
        }
    }

    func setCoverFace(pid: String, faceRow: Int, appState: AppState) {
        let canSetCover: Bool = withFaceMetadata { meta in
            guard let m = meta,
                  m.people.contains(where: { $0.id == pid }),
                  faceRow >= 0 && faceRow < m.faces.count,
                  m.faces[faceRow].p == pid
            else { return false }
            return true
        }
        guard canSetCover else { return }

        // Write updated cover crop and bust avatar cache BEFORE publishMeta triggers SwiftUI reload,
        // preventing stale-image / missing-file races.
        if let dir = editingDirectory {
            let cropsDir = dir.appendingPathComponent("crops", isDirectory: true)
            _ = TrovePaths.ensureDirectory(cropsDir)
            let src = dir.appendingPathComponent("face_crops/\(faceRow).jpg")
            let dst = cropsDir.appendingPathComponent("\(pid).jpg")
            if let data = try? Data(contentsOf: src) {
                try? data.write(to: dst, options: .atomic)
                PersonAvatarCache.shared.invalidate(path: dst.path)
            }
        }

        mutateAndPersist(appState: appState, writeEmbeddings: false, edit: .cover) { m, _ in
            guard let pIdx = m.people.firstIndex(where: { $0.id == pid }),
                  faceRow >= 0 && faceRow < m.faces.count,
                  m.faces[faceRow].p == pid
            else { return }
            for i in m.faces.indices where m.faces[i].p == pid {
                m.faces[i].cover = (i == faceRow) ? true : nil
            }
            m.people[pIdx].cover = faceRow
        }
        appState.showToast("已更新人物封面头像")
    }

    func toggleFavorite(pid: String, appState: AppState) {
        mutateAndPersist(appState: appState, writeEmbeddings: false) { m, _ in
            guard let idx = m.people.firstIndex(where: { $0.id == pid }) else { return }
            m.people[idx].favorite = !(m.people[idx].favorite ?? false)
        }
    }

    func toggleHidden(pid: String, appState: AppState) {
        var didToggle = false
        var nowHidden = false
        var personLabel = ""
        mutateAndPersist(appState: appState, writeEmbeddings: false) { m, _ in
            guard let idx = m.people.firstIndex(where: { $0.id == pid }) else { return }
            nowHidden = !(m.people[idx].hidden ?? false)
            m.people[idx].hidden = nowHidden
            personLabel = m.people[idx].displayLabel
            didToggle = true
        }
        guard didToggle else { return }
        if nowHidden {
            appState.showToast(
                TroveL10n.f("people.toast.hidden_one", fallback: "已隐藏「%@」（可在「⋯ → 查看已隐藏人物」中恢复）", personLabel)
            )
        } else {
            appState.showToast(
                TroveL10n.f("people.toast.unhidden_one", fallback: "已恢复显示「%@」", personLabel)
            )
        }
    }

    /// Single-transaction batch hide/unhide across multiple selected people (eliminates N disk writes & N UI refreshes).
    func setHiddenBatch(pids: [String], hidden: Bool? = nil, appState: AppState) {
        let pidSet = Set(pids)
        guard !pidSet.isEmpty else { return }
        var targetState = hidden ?? true

        mutateAndPersist(appState: appState, writeEmbeddings: false) { m, _ in
            if hidden == nil {
                let anyVisible = m.people.contains { pidSet.contains($0.id) && !($0.hidden ?? false) }
                targetState = anyVisible
            }
            for idx in m.people.indices where pidSet.contains(m.people[idx].id) {
                m.people[idx].hidden = targetState
            }
        }
        appState.showToast(targetState ? "已隐藏 \(pidSet.count) 位人物" : "已恢复显示 \(pidSet.count) 位人物")
    }

    func dismissMergeSuggestion(pidA: String, pidB: String, appState: AppState) {
        let key = pidA < pidB ? "\(pidA)|\(pidB)" : "\(pidB)|\(pidA)"
        mutateAndPersist(appState: appState, writeEmbeddings: false) { m, _ in
            var arr = m.dismissedMerges ?? []
            if !arr.contains(key) {
                arr.append(key)
            }
            m.dismissedMerges = arr
        }
        mergeSuggestions.removeAll { pair in
            (pair.pidA == pidA && pair.pidB == pidB) || (pair.pidA == pidB && pair.pidB == pidA)
        }
    }

    func writePersonTagToLibrary(pid: String, appState: AppState) {
        guard let person = people.first(where: { $0.id == pid }) else { return }
        let ids = itemIds(forPersonId: pid).filter { !appState.isItemHiddenInLockedVault(itemId: $0) }
        guard !ids.isEmpty else { return }
        appState.appendTags([person.displayLabel], toItemIds: ids)
    }
}
