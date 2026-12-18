import Foundation

/// Membership before fusion. A displayed probability alone cannot identify what matched.
struct SearchMatchSources {
    var lexical: Set<String> = []
    var dense: Set<String> = []
    var descriptions: Set<String> = []
    var scenes: Set<String> = []
    var reference: String?
    var visual: String?

    func channels(for id: String) -> [String] {
        if id == reference { return ["reference"] }
        if let visual { return [visual] }
        var result: [String] = []
        if dense.contains(id) { result.append("dense") }
        if descriptions.contains(id) { result.append("vlm") }
        if scenes.contains(id) { result.append("scene") }
        return result
    }
}

/// Rust filters before returning IDs, even for unlocked vault folders. The stamp matches
/// the source of itemMediaInfo.mtimeNs used by the incremental indexer.
struct SemanticCandidate: Decodable, Sendable, Identifiable, Equatable {
    let index: UInt32
    let id: String
    let size: Int64
    let mtime: Int64

    func isCurrent(in entries: [String: SemanticIndexEntry]) -> Bool {
        guard let entry = entries[id] else { return false }
        return size == entry.size && mtime == entry.mtime
    }
}

struct SemanticCoverage: Sendable {
    let total: Int
    let missing: [SemanticCandidate]
    let failed: [SemanticCandidate]
    var indexed: Int { total - missing.count }
    let pending: [SemanticCandidate]

    struct Page: Encodable {
        let revision: UInt64
        let indices: [UInt32]
        let hidden: Set<String>
        let ai_scope: Set<String>
        var ai_sources = false
    }

    static func measure(
        library: TroveLibraryHandle,
        revision: UInt64,
        query: TroveQueryHandle?,
        selected: [UInt32]?,
        blocked: Set<String>,
        entries: [String: SemanticIndexEntry],
        failures: [String: String]
    ) throws -> Self {
        let changed = WorkflowReadFailure(message: "selection_changed")
        guard let count = selected?.count ?? query?.total else { throw changed }
        if let query, query.library != ObjectIdentifier(library) || query.revision != revision { throw changed }
        var total = 0
        var missing = [SemanticCandidate]()
        var failed = [SemanticCandidate]()
        let pageSize = SelectionPageRequest.pageSize
        for start in stride(from: 0, to: count, by: pageSize) {
            try Task.checkCancellation()
            let range = start..<min(count, start + pageSize)
            let indices = range.compactMap { selected?[$0] ?? query?.itemIdx(at: $0) }
            guard indices.count == range.count else { throw changed }
            let request = Page(revision: revision, indices: indices, hidden: [], ai_scope: blocked)
            let rows: [SemanticCandidate] = try library.readWorkflow("selection", payload: request)
            total += rows.count
            for row in rows {
                if !row.isCurrent(in: entries) { missing.append(row) }
                if failures[row.id] != nil { failed.append(row) }
            }
        }
        guard library.rev == revision else { throw changed }
        let pending = failed.isEmpty ? missing : missing.filter { failures[$0.id] == nil }
        return Self(total: total, missing: missing, failed: failed, pending: pending)
    }
}

extension AppState {
    /// For a semantic query count the eligible *input* scope, not its top-ranked output.
    /// For keyword and saved list views the current result is already the desired scope.
    func semanticCoverage(selectionOnly: Bool) async throws -> SemanticCoverage {
        let changed = WorkflowReadFailure(message: "selection_changed")
        guard let library = libHandle else { throw changed }
        let revision = library.rev
        let generation = queryLifecycle.generation
        let model = aiModels.activeSemanticPackId
        let blocked = restrictedAIFolderIds()
        let selected = selectionOnly ? orderedSelectedIndices() : nil
        let prepared: PreparedScopeQuery?
        if !selectionOnly && hasPositiveSemanticQuery {
            let split = Self.splitSemanticQueryAndFilterTokens(effectiveSemanticQueryText)
            prepared = prepareScopeQuery(baseQ: split.filterTokens.joined(separator: " "), lib: library, applyActiveWhitelist: false)
        } else {
            prepared = nil
        }
        let current = selectionOnly ? nil : queryHandle
        let entries = semanticEngine.scopeEntries()
        let failures = semanticEngine.indexFailures
        let work = Task.detached(priority: .utility) {
            let query: TroveQueryHandle?
            if let prepared { query = library.runScopeQuery(prepared) } else { query = current }
            return try SemanticCoverage.measure(library: library, revision: revision, query: query, selected: selected,
                                                blocked: blocked, entries: entries, failures: failures)
        }
        let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        guard libHandle === library, library.rev == revision, queryLifecycle.generation == generation,
              aiModels.activeSemanticPackId == model, restrictedAIFolderIds() == blocked else { throw changed }
        return result
    }

    /// Query only the inspected row. The lexical evidence comes from the same Rust parser
    /// and term frequencies used by search. Dense-only results never claim keyword matches.
    func resultEvidence(index: UInt32, id: String) -> [String] {
        guard let lib = libHandle, let query = queryHandle, query.pos(for: index) != nil,
              query.revision == lib.rev, queryLifecycle.layout == nil, !isSemanticSearching else { return [] }
        let semantic = isSemanticOrSimilarityActive && semanticScoreById[id] != nil
        let sources = searchDSL.matchSources
        var reasons = semantic ? sources.channels(for: id) : []
        let lexical = semantic ? sources.lexical.contains(id) : !isSemanticOrSimilarityActive
        let text = effectiveSemanticQueryText
        if lexical && !text.isEmpty {
            struct Explanation: Encodable {
                let revision: UInt64
                let indices: [UInt32]
                let hidden: Set<String>
                let explain: String
            }
            let request = Explanation(
                revision: query.revision, indices: [index],
                hidden: privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey),
                explain: text
            )
            if let fields: [String] = try? lib.readWorkflow("selection", payload: request) {
                reasons.append(contentsOf: fields.isEmpty && semantic ? ["keyword"] : fields)
            }
        }
        if filters.person != nil || filters.peopleQuery != nil || scope.isSinglePerson { reasons.append("person") }
        return OrderedAssetSet(reasons).ids
    }
}

private extension SidebarScope {
    var isSinglePerson: Bool {
        if case .person = self { return true }
        return false
    }
}
