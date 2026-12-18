import Foundation

enum FilingText {
    static func t(_ key: String) -> String { TroveL10n.t("filingInbox." + key, fallback: key) }
}

enum FilingGroupMode: String, CaseIterable, Codable, Sendable {
    case batch, source, time, similar
}

struct FilingPlan: Decodable, Sendable {
    struct Card: Decodable, Identifiable, Sendable {
        let ids: [String]
        let batch: String?
        let source: String
        let date: Int64?
        let color: String?
        let aspect: String
        let folder: String?
        let reason: String
        let evidence: String
        let evidence_shape: String
        let confirmations: Int
        let ignored: Bool
        let examples: Int
        let matches: Int
        let tags: [String]
        var id: String { ids[0] }
    }
    let total: Int
    let suggested: Int
    let pages: Int
    let groups: [Card]
}

private struct FilingRequest: Encodable, Sendable {
    struct Batch: Encodable, Sendable {
        let id: String
        let ids: [String]
    }
    let revision: UInt64
    let hidden: Set<String>
    let excluded: [String]
    let batches: [Batch]
    let untagged: Bool
    let mode: FilingGroupMode
    let page: Int
    let people: Set<String>
    let blocked: Set<String>
    var confirmed: [String: String] = [:]
    var ignored: [String: String] = [:]
}

/// Keep only the most recent decision for each asset. Rust checks the current
/// assignment again before using it, so undo and moves remove its influence.
private struct FilingChoice: Codable, Sendable {
    static let confirmation = "filingChoice"
    static let suppression = "filingIgnore"
    let asset, folder: String
}

extension AppState {
    var filingPrivateFolders: Set<String> {
        privacyVault.allVaultFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
    }

    func saveFilingChoice(ids: [String], folder: String?, ignored: Bool = false) async throws {
        guard let db = workbench.db, db.library === libHandle else {
            throw WorkflowReadFailure(message: FilingText.t("choiceFailed"))
        }
        try await Task.detached(priority: .userInitiated) {
            var changes: [WorkRecordDB.Change] = []
            for id in ids {
                guard let folder else {
                    changes.append(.init(remove: FilingChoice.suppression, id: id))
                    continue
                }
                let choice = FilingChoice(asset: id, folder: folder)
                let kind = ignored ? FilingChoice.suppression : FilingChoice.confirmation
                let clear = ignored ? FilingChoice.confirmation : FilingChoice.suppression
                changes.append(.init(remove: clear, id: id))
                changes.append(try .init(choice, kind: kind, id: id))
            }
            try db.write(changes)
        }.value
    }

    func filingPlan(mode: FilingGroupMode, page: Int, untagged: Bool = false) async throws -> FilingPlan {
        guard let lib = libHandle, !privacyVault.isPrivacyShieldActive else { throw CancellationError() }
        let revision = lib.rev
        let vault = privacyVault.stateRevision
        let hidden = filingPrivateFolders
        let blocked = restrictedAIFolderIds()
        let catalog = faceEngine.catalogRevision
        let people = Set(visiblePeopleCatalog.people.compactMap { person in
            person.isNamed && person.hidden != true ? person.displayLabel : nil
        })
        let db = workbench.db
        let excluded = extendedMeta.isSQLiteBacked ? [:] : extendedMeta.allTriageFlagsRaw
        let receipts = mode == .batch ? workbench.receipts : []
        let plan = try await Task.detached(priority: .userInitiated) {
            let batches = receipts.compactMap { receipt -> FilingRequest.Batch? in
                guard receipt.kind == .ingest || receipt.kind == .capture else { return nil }
                let ids = receipt.entries.compactMap { $0.status == .success ? $0.assetID : nil }
                return ids.isEmpty ? nil : .init(id: receipt.id, ids: ids)
            }
            var request = FilingRequest(revision: revision, hidden: hidden,
                excluded: excluded.compactMap { $0.value == TriageFlag.none.rawValue ? nil : $0.key },
                batches: batches, untagged: untagged, mode: mode, page: page, people: people, blocked: blocked)
            if let db {
                let recent = try db.page(FilingChoice.self, kind: FilingChoice.confirmation, limit: 4096)
                for choice in recent where !hidden.contains(choice.folder) {
                    request.confirmed[choice.asset] = choice.folder
                }
                // Ignored destinations must not reappear as the confirmation window moves.
                if !untagged {
                    let ignored = try db.all(FilingChoice.self, kind: FilingChoice.suppression)
                    for choice in ignored where !hidden.contains(choice.folder) {
                        request.ignored[choice.asset] = choice.folder
                    }
                }
            }
            let response: FilingPlan = try lib.readWorkflow("filing_suggestions", payload: request)
            return response
        }.value
        guard !Task.isCancelled, libHandle === lib, lib.rev == revision, faceEngine.catalogRevision == catalog,
              !privacyVault.isPrivacyShieldActive, privacyVault.stateRevision == vault,
              restrictedAIFolderIds() == blocked else { throw CancellationError() }
        return plan
    }
}
