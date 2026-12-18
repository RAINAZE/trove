import Foundation

struct SyncStoreSuspendResult: Equatable, Sendable {
    let ok: Bool
    let suspended: Bool
    let dataVersion: UInt64
    let ino: UInt64
}

struct SyncStoreResumeResult: Equatable, Sendable {
    let ok: Bool
    let resumed: Bool
    let reloaded: Bool
    let inodeChanged: Bool
    let dataVersionChanged: Bool
    let hasSyncConflict: Bool
    let conflictFiles: [String]
    let itemCount: Int
    let dataVersion: UInt64
}

struct SyncStatusSnapshot: Equatable, Sendable {
    let isCloudPath: Bool
    let cloudProvider: String?
    let syncSafeMode: Bool
    let storeSuspended: Bool
    let hasSyncConflict: Bool
    let conflictFiles: [String]
    let dataVersion: UInt64
    let lastWriterDevice: String?
    let lastWriterHost: String?
    let lastWriterTsMs: Int64?
    let isCatalogDataless: Bool
}

struct SyncDatalessStats: Equatable, Sendable {
    let evictedCount: Int
    let evictedBytes: Int64
    let localCount: Int
    let localBytes: Int64
    let evictedItemIds: [String]
    let truncated: Bool

    static let empty = SyncDatalessStats(
        evictedCount: 0,
        evictedBytes: 0,
        localCount: 0,
        localBytes: 0,
        evictedItemIds: [],
        truncated: false
    )
}

struct SyncConflictSqliteDiff: Identifiable, Sendable {
    var id: String { conflictFile }
    let conflictFile: String
    let primaryCount: Int
    let conflictCount: Int
    let onlyInPrimary: Int
    let onlyInConflict: Int
    let modifiedBoth: Int
    let conflictNewerCount: Int
    let error: String?
    var samples: [SyncConflictSample] = []
}

struct SyncConflictInspectReport: Sendable {
    let hasConflict: Bool
    let conflictFiles: [String]
    let sqliteDiffs: [SyncConflictSqliteDiff]
}

struct SyncConflictResolveReport: Sendable {
    let strategy: String
    let archivedFiles: [String]
    let archiveDir: String
    let mergedInserted: Int
    let mergedUpdated: Int
    let remainingConflicts: [String]
}
