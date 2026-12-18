import Foundation

/// A partial run patches the existing index. Only a complete, revision-consistent
/// manifest can be used to evict stale rows.
struct SemanticIndexPlan: Sendable {
    struct Job: Decodable, Sendable {
        struct Source: Decodable, Sendable {
            let original: String?
            let thumb: String?
            let ext: String
        }
        let index: UInt32
        let id: String
        let size: Int64
        let mtime: Int64
        let source: Source
        var cardMeta: WallCardMeta?
        enum CodingKeys: String, CodingKey { case index, id, size, mtime, source }
    }

    let jobs: [Job]
    let skipped: Int

    struct IDPage: Encodable {
        let revision: UInt64
        let indices: [UInt32] = []
        let hidden: Set<String>
        let ai_scope: Set<String>
        let ai_ids: [String]
        var ai_sources = false
    }

    /// Resolve a saved scope against the current catalog. Absent IDs are skipped,
    /// never replaced by the asset now occupying an old row. Keep caller order.
    static func indices(for ids: [String], in catalog: [String]) -> [UInt32] {
        let wanted = Set(ids)
        var byID: [String: UInt32] = [:]
        for (offset, id) in catalog.enumerated() where wanted.contains(id) && !id.isEmpty {
            byID[id] = UInt32(offset)
        }
        return ids.compactMap { byID.removeValue(forKey: $0) }
    }

    static func read(
        library: TroveLibraryHandle, revision: UInt64, libraryPath: String,
        blocked: Set<String>, targets: [SemanticCandidate]?, limit: Int, targetIDs: [String]? = nil,
        facesOnly: Bool = false, videosOnly: Bool = false
    ) throws -> Self {
        let count = targets?.count ?? targetIDs?.count ?? library.itemCount
        let pageSize = SelectionPageRequest.pageSize
        var seen = Set<String>()
        var jobs = [Job]()
        jobs.reserveCapacity(limit > 0 ? min(limit, count) : count)
        var skipped = 0
        let vault = VaultCacheGate.shared.vaultItemIds(forLibraryPath: libraryPath)
        let changed = WorkflowReadFailure(message: "selection_changed")
        for start in stride(from: 0, to: count, by: pageSize) {
            try Task.checkCancellation()
            let range = start..<min(count, start + pageSize)
            let page: [Job]
            if targets == nil, let targetIDs {
                // Rust resolves stable IDs in the current catalog. Suppress duplicates
                // across page boundaries without loading the whole library's ID slab.
                let ids = targetIDs[range].filter { !$0.isEmpty && seen.insert($0).inserted }
                if ids.isEmpty { continue }
                let request = IDPage(revision: revision, hidden: [], ai_scope: blocked, ai_ids: ids, ai_sources: true)
                page = try library.readWorkflow("selection", payload: request)
                skipped += ids.count - page.count
            } else {
                let indices = range.map { targets?[$0].index ?? UInt32($0) }
                let request = SemanticCoverage.Page(revision: revision, indices: indices, hidden: [], ai_scope: blocked, ai_sources: true)
                page = try library.readWorkflow("selection", payload: request)
                if let targets {
                    guard page.count == indices.count,
                          zip(page, targets[range]).allSatisfy({ $0.id == $1.id && $0.index == $1.index }) else { throw changed }
                }
                skipped += indices.count - page.count
            }
            for job in page {
                if videosOnly && !SemanticSearchEngine.supportedVideoExts.contains(AICoreMLSupport.normalizedExtension(job.source.ext)) { continue }
                if facesOnly && !FaceRecognitionEngine.isFaceSupportedExtension(job.source.ext) { continue }
                if vault.contains(job.id) { skipped += 1; continue }
                jobs.append(job)
                if limit > 0 && jobs.count == limit { break }
            }
            if limit > 0 && jobs.count == limit { break }
        }
        guard library.rev == revision else { throw changed }
        return Self(jobs: jobs, skipped: skipped)
    }
}
