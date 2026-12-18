import Foundation

/// The stored manifest always includes previously indexed videos outside this
/// pass. An absent path means offline, never deleted.
struct SemanticVideoCheckpoint: Sendable {
    var byItem: [String: [VideoKeyframeRecord]]
    var stamps: [String: String]
    var order: [String]
    var retired: [UInt64] = []
    var pending: [UInt64] = []

    init(frames: [VideoKeyframeRecord], byItem: [String: [VideoKeyframeRecord]], stamps: [String: String]) {
        self.byItem = byItem
        self.stamps = stamps
        var seen = Set<String>()
        order = frames.compactMap { seen.insert($0.itemId).inserted ? $0.itemId : nil }
    }

    mutating func replace(_ id: String, stamp: String, with frames: [VideoKeyframeRecord]) {
        if let old = byItem[id] {
            retired += old.map(\.vecUid)
        } else {
            order.append(id)
        }
        byItem[id] = frames
        stamps[id] = stamp
        pending += frames.map(\.vecUid)
    }

    mutating func prune(active: Set<String>, full: Bool, finished: Bool, failed: Bool) {
        guard full, finished, !failed, !active.isEmpty else { return }
        for id in order where !active.contains(id) {
            retired += byItem.removeValue(forKey: id)?.map(\.vecUid) ?? []
            stamps[id] = nil
        }
        order.removeAll { !active.contains($0) }
    }

    struct Snapshot: Sendable {
        let meta: VideoKeyframeIndexMeta
        let byItem: [String: [VideoKeyframeRecord]]
        let byUID: [UInt64: VideoKeyframeRecord]
    }

    func snapshot(model: String, dim: Int) throws -> Snapshot {
        var frames: [VideoKeyframeRecord] = []
        var grouped = [String: [VideoKeyframeRecord]]()
        var map = [UInt64: VideoKeyframeRecord]()
        for id in order {
            for var frame in byItem[id] ?? [] {
                frame.frameIdx = frame.resolvedFrameIdx
                frame.row = frames.count
                guard map.updateValue(frame, forKey: frame.vecUid) == nil else { throw CocoaError(.fileWriteUnknown) }
                grouped[id, default: []].append(frame)
                frames.append(frame)
            }
        }
        let meta = VideoKeyframeIndexMeta(modelId: model, dim: dim, frames: frames, indexedVideoStamps: stamps,
                                          updatedAt: Date().timeIntervalSince1970)
        return Snapshot(meta: meta, byItem: grouped, byUID: map)
    }

    // Prepare JSON off the main thread. A same-directory atomic rename is the
    // only publication operation and runs after the final owner check.
    static func publish(_ staged: URL, in root: URL) throws {
        let destination = root.appendingPathComponent("video_keyframes.json")
        if rename(staged.path, destination.path) != 0 { throw CocoaError(.fileWriteUnknown) }
    }

    mutating func commit(root: URL, model: String, dim: Int, handle: TroveVecIndexHandle, revision: UInt64,
                         publish: @MainActor @Sendable (Snapshot, TroveVecIndexHandle, URL, UInt64) throws -> Void) async throws {
        guard !pending.isEmpty || !retired.isEmpty else { return }
        let next = try snapshot(model: model, dim: dim)
        guard let stats = handle.stats(), stats.dim == dim, stats.aliveCount >= next.meta.frames.count else {
            throw CocoaError(.fileWriteUnknown)
        }
        let staged = root.appendingPathComponent(".video-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: staged) }
        try AICoreMLSupport.writeAtomicJSON(next.meta, to: staged)
        try await publish(next, handle, staged, revision)
        pending.removeAll(keepingCapacity: true)
        if !retired.isEmpty { _ = handle.removeBatch(itemUids: retired) }
        retired.removeAll(keepingCapacity: true)
    }
}
