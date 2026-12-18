import Foundation

enum ReferenceText {
    static func t(_ key: String) -> String { TroveL10n.t("reference." + key, fallback: key) }
}

struct DuplicateAdvice: Decodable, Sendable {
    let keep: [String: String]
    let relations: [String]
    let protected: [String: [String]]
    let sharpness: [String: Float]
    let items: [DuplicateItemEntry]

    var canMerge: Bool {
        protected.isEmpty && relations.allSatisfy { !["raw", "design", "burst"].contains($0) }
    }

    func canMergeKeeping(_ id: String) -> Bool {
        canMerge || (relations == ["exact"] && protected.keys.allSatisfy { $0 == id })
    }

    func canPair(primaryID: String) -> Bool {
        protected.keys.allSatisfy { $0 == primaryID }
    }
}

struct DuplicateAdviceRequest: Encodable, Sendable {
    struct Group: Encodable, Sendable {
        let id: String
        let ids: [String]
        let recommended: String
    }
    let revision: UInt64
    let hidden: Set<String>
    let protected: Set<String>
    let mode: String
    let groups: [Group]
}

extension AppState {
    var hiddenReferenceFolders: Set<String> {
        privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
    }

    func duplicateReferenceTitles(_ groups: [DuplicateGroupInfo]) -> [String: [String]] {
        var titles = projectReferenceIndex()
        if !groups.isEmpty {
            let ids = Set(groups.flatMap { $0.items.map(\.id) })
            titles = titles.filter { ids.contains($0.key) }
        }
        return titles
    }

    func readDuplicateAdvice(_ groups: [DuplicateGroupInfo], mode: DuplicateScanModeOption,
                             revision: UInt64) async throws -> [String: DuplicateAdvice] {
        guard let lib = libHandle else { throw CancellationError() }
        let vault = privacyVault.stateRevision
        let request = DuplicateAdviceRequest(revision: revision, hidden: hiddenReferenceFolders,
            protected: Set(duplicateReferenceTitles(groups).keys), mode: mode.rawValue,
            groups: groups.map { .init(id: $0.id, ids: $0.items.map(\.id), recommended: $0.recommendedKeepId) })
        let result = try await Task.detached(priority: .userInitiated) {
            let advice: [String: DuplicateAdvice] = try lib.readWorkflow("duplicate_advice", payload: request)
            return advice
        }.value
        guard !Task.isCancelled, libHandle === lib, lib.rev == revision,
              privacyVault.stateRevision == vault else { throw CancellationError() }
        return result
    }

    func pairCompanions(_ group: DuplicateGroupInfo, advice: DuplicateAdvice, revision: UInt64,
                        completed: @escaping @MainActor (Bool) -> Void) {
        guard group.mode == "companions", let primary = group.items.first?.id, group.items.count == 2,
              libHandle?.rev == revision, advice.canPair(primaryID: primary),
              duplicateReferenceTitles([group])[group.items[1].id] == nil,
              group.items.allSatisfy({ !isItemHiddenInLockedVault(itemId: $0.id) }) else {
            completed(false)
            return
        }
        let raw = advice.relations.contains("raw")
        let kind: CompoundKind = raw ? .rawJpgPair : .projectPreviewPair
        let preview = group.items[1].id
        let path = libraryPath
        let started = performSerializedWrite(operation: { lib, journal in
            guard lib.rev == revision else { return nil }
            return lib.runAction(name: "compound.group", params: [
                "primary_id": primary, "member_ids": [preview], "compound_kind": kind.wireKey,
                "roles": [primary: raw ? "raw" : "project", preview: "preview"]
            ], journalDir: journal)
        }) { state, lib, ok, _, summary in
            if ok {
                if let summary { state.applySummaryDict(summary, fallbackPath: path, itemCount: lib.itemCount) }
                state.runQueryAndLayout()
                state.showToast(ReferenceText.t("paired"), severity: .success, undoable: true)
            }
            completed(ok)
        }
        if !started { completed(false) }
    }
}
