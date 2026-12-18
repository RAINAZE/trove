import Foundation

enum FaceEditKind: String, Codable, Sendable {
    case rename, merge, split, move, ignore, restore, cover, confirm, undo, transfer
}

struct FaceEditRecord: Identifiable, Sendable {
    let id = UUID()
    var date = Date()
    let kind: FaceEditKind
    let revision: UInt64
    let vault: UInt64
}

/// Retain the affected identities and assignments only. The current catalog
/// revision must still match before these row indices may be used.
struct FaceMergeSnapshot: Sendable {
    struct Assignment: Sendable {
        let row: Int
        let person: String
        let pinned: Bool?
    }

    let source: [FacePersonRecord]
    let target: String
    let assignments: [Assignment]

    init?(meta: FaceIndexMeta?, source: Set<String>, target: String) {
        guard let meta, meta.people.contains(where: { $0.id == target }) else { return nil }
        self.target = target
        self.source = meta.people.filter { source.contains($0.id) }
        guard self.source.count == source.count else { return nil }
        assignments = meta.faces.enumerated().compactMap { row, f in
            source.contains(f.p) ? Assignment(row: row, person: f.p, pinned: f.pinned) : nil
        }
    }
}

extension FaceRecognitionEngine {
    func didSaveFaceEdit(_ edit: FaceEditRecord, merge: FaceMergeSnapshot?, appState: AppState) {
        if let merge, edit.revision == catalogRevision {
            undoableMerge = merge
            appState.showToast(TroveL10n.f("people.grid.merged", fallback: "已合并 %d 位人物", merge.source.count + 1),
                undoable: true, onUndo: { [weak self, weak appState] in
                    guard let self, let appState else { return }
                    self.undoMerge(edit, appState: appState)
                })
        }
        recentEdits = [edit] + recentEdits.prefix(9)
    }

    func undoMerge(_ edit: FaceEditRecord, appState: AppState) {
        guard let snapshot = undoableMerge, !isScanning,
              edit.id == recentEdits.first?.id, edit.revision == catalogRevision,
              edit.vault == appState.privacyVault.stateRevision else {
            appState.showToast(PeopleText.t("edit.stale"), severity: .warning)
            return
        }
        mutateAndPersist(appState: appState, writeEmbeddings: true, edit: .undo) { meta, matrix, index in
            meta.people.append(contentsOf: snapshot.source)
            for f in snapshot.assignments {
                meta.faces[f.row].p = f.person
                meta.faces[f.row].pinned = f.pinned
            }
            if let index {
                let touched = Set(snapshot.source.map(\.id)).union([snapshot.target])
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &meta, vecIndex: index, touchedPids: touched)
            } else {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &meta, embs: &matrix)
            }
        }
        if let dir = editingDirectory {
            for person in snapshot.source { ensureCoverCrop(pid: person.id, dir: dir) }
        }
    }

    func confirmFaces(_ ids: Set<String>, appState: AppState) {
        guard !isScanning, let pid = appState.peopleBrowseState.facePersonID else { return }
        let rows = appState.personFaces.filter { ids.contains($0.stableID) && $0.personId == pid }
        guard rows.count == ids.count, rows.contains(where: { !$0.pinned }) else { return }
        mutateAndPersist(appState: appState, writeEmbeddings: false, edit: .confirm) { meta, _ in
            for face in rows { meta.faces[face.row].pinned = true }
        }
        appState.peopleWorkspace.faces = PeopleSelection()
    }
}
