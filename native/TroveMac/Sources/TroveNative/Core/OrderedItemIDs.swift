import Foundation

/// Both inspector membership and ID-only reads use the same revision and privacy contract.
struct SelectionPageRequest: Encodable {
    static let pageSize = 4096
    let revision: UInt64
    let indices: [UInt32]
    let hidden: Set<String>
    var ids_only = false
}

/// Resolve only the requested slots, preserving their order. Never keep a copy of
/// the renderer's full index across pages, suspensions or subsequent library edits.
struct OrderedItemIDs {
    let library: TroveLibraryHandle
    let revision: UInt64
    let hidden: Set<String>
    private let pipeline: MediaDecodePipeline?

    init(library: TroveLibraryHandle, hidden: Set<String>, pipeline: MediaDecodePipeline? = nil) {
        self.library = library
        self.revision = library.rev
        self.hidden = hidden
        self.pipeline = pipeline
    }

    @MainActor init(_ app: AppState, library: TroveLibraryHandle) {
        self.init(library: library, hidden: app.privacyVault.hiddenFolderIds(
            folderTree: app.folderTree, libraryKey: app.currentVaultLibraryKey
        ), pipeline: app.mediaPipeline)
    }

    func read(_ query: TroveQueryHandle, limit: Int = .max) -> [String]? {
        guard query.library == ObjectIdentifier(library), query.revision == revision else { return nil }
        return read(count: min(query.total, limit), indexAt: query.itemIdx(at:))
    }

    func read(indices: [UInt32]) -> [String]? {
        read(count: indices.count) { indices[$0] }
    }

    private struct IDPage: Decodable { let ids: [String] }

    private func read(count: Int, indexAt: (Int) -> UInt32?) -> [String]? {
        let pageSize = SelectionPageRequest.pageSize
        var result: [String] = []
        result.reserveCapacity(count)
        for start in stride(from: 0, to: count, by: pageSize) {
            guard !Task.isCancelled else { return nil }
            let positions = start..<min(count, start + pageSize)
            if hidden.isEmpty, let mapping = pipeline?.itemMapping(for: library, revision: revision) {
                for pos in positions {
                    guard let idx = indexAt(pos), mapping.ids.indices.contains(Int(idx)) else { return nil }
                    let id = mapping.ids[Int(idx)]
                    guard !id.isEmpty else { return nil }
                    result.append(id)
                }
            } else {
                // Only Rust can validate folder membership. Never use the ID cache for a locked vault.
                let indices = positions.compactMap(indexAt)
                guard indices.count == positions.count else { return nil }
                let request = SelectionPageRequest(revision: revision, indices: indices, hidden: hidden, ids_only: true)
                guard let page: IDPage = try? library.readWorkflow("selection", payload: request),
                      page.ids.count == indices.count, !page.ids.contains(where: \.isEmpty) else { return nil }
                result.append(contentsOf: page.ids)
            }
        }
        guard library.rev == revision else { return nil }
        return result
    }
}

/// Capture the displayed query and reject callbacks for another library, result set or vault state.
struct VisibleQuery {
    let query: TroveQueryHandle
    let ids: OrderedItemIDs
    private let generation: UInt64

    @MainActor init?(_ app: AppState) {
        guard let library = app.libHandle, let query = app.queryHandle,
              app.queryLifecycle.layout == nil, !app.isSemanticSearching, !app.isSemanticExcluding else { return nil }
        self.query = query
        ids = OrderedItemIDs(app, library: library)
        generation = app.queryLifecycle.generation
    }

    @MainActor func isCurrent(in app: AppState) -> Bool {
        !Task.isCancelled && app.libHandle === ids.library && app.queryHandle === query
            && app.queryLifecycle.generation == generation && ids.library.rev == ids.revision
            && ids.hidden == app.privacyVault.hiddenFolderIds(folderTree: app.folderTree, libraryKey: app.currentVaultLibraryKey)
    }
}
