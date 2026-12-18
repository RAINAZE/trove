import Foundation

enum MigrationFileCopyMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case clonefile = "clonefile"
    case hardlink = "hardlink"
    case copy = "copy"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .clonefile: return TroveL10n.t("model.migrate.clonefile", fallback: "APFS 写时复制克隆")
        case .hardlink: return TroveL10n.t("model.migrate.hardlink", fallback: "硬链接")
        case .copy: return TroveL10n.t("model.migrate.copy", fallback: "安全完整复制")
        }
    }
}

struct MigrationStartOptions: Equatable, Sendable {
    var fileMode: MigrationFileCopyMode
    var migrateAICache: Bool
    var verifySHA256: Bool
    var dryRun: Bool

    init(
        fileMode: MigrationFileCopyMode = .clonefile,
        migrateAICache: Bool = true,
        verifySHA256: Bool = false,
        dryRun: Bool = false
    ) {
        self.fileMode = fileMode
        self.migrateAICache = migrateAICache
        self.verifySHA256 = verifySHA256
        self.dryRun = dryRun
    }

    func toJSONObject() -> [String: Any] {
        [
            "fileMode": fileMode.rawValue,
            "migrateAICache": migrateAICache,
            "verifySHA256": verifySHA256,
            "dryRun": dryRun,
        ]
    }
}

struct MigrationPollSnapshot: Equatable, Sendable {
    let status: String
    let phase: String
    let message: String
    let isDone: Bool
    let succeeded: Bool
    let cancelled: Bool
    let errorMessage: String?
    let totalItems: Int
    let processedItems: Int
    let clonedFiles: Int
    let copiedFiles: Int
    let hardlinkedFiles: Int
    let skippedFiles: Int
    let folderCount: Int
    let tagCount: Int
    let smartFolderCount: Int
    let v7MetaMigrated: Bool
    let ocrMigratedCount: Int
    let aiCacheMigrated: Bool
    let dstPath: String?
    let libraryId: String?

    var fraction: Double {
        if succeeded { return 1.0 }
        guard totalItems > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(processedItems) / Double(totalItems)))
    }
}

enum ImportJobPhase: String, Codable, Equatable, Sendable {
    case scanning
    case importing
    case finalizing
    case completed
    case cancelled
    case failed
}

struct ImportJobSummary: Codable, Equatable, Sendable {
    var imported: Int = 0
    var createdFolders: Int = 0
    var skippedDuplicates: Int = 0
    var skippedUnsupported: Int = 0
    var failed: Int = 0
    var cancelled: Bool = false
    var errors: [String] = []
    var importedIds: [String] = []
    var targetFolderName: String? = nil
    var results: [TaskEntry]? = nil

    var totalProcessed: Int {
        imported + skippedDuplicates + skippedUnsupported + failed
    }
}

struct ImportJobProgress: Equatable, Sendable {
    var jobId: String
    var phase: ImportJobPhase
    var totalFiles: Int
    var processedFiles: Int
    var importedCount: Int
    var createdFoldersCount: Int
    var skippedDuplicates: Int
    var skippedUnsupported: Int
    var failedCount: Int
    var currentFileName: String
    var preserveFolderStructure: Bool
    var targetFolderId: String?
    var isCancelling: Bool

    var fraction: Double {
        guard totalFiles > 0 else { return 0 }
        return min(1.0, max(0.0, Double(processedFiles) / Double(totalFiles)))
    }

    var isActive: Bool {
        phase == .scanning || phase == .importing || phase == .finalizing
    }
}

enum IngestServerState: Equatable, Sendable {
    case stopped
    case running(port: UInt16, isFallback: Bool)
    case failed(String)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var activePort: UInt16? {
        if case .running(let p, _) = self { return p }
        return nil
    }
}

struct IngestHealthResult: Equatable, Sendable {
    let ok: Bool
    let port: UInt16
    let latencyMs: Double
    let engine: String
    let libraryName: String?
    let errorMessage: String?
}

struct RecentIngestRecord: Identifiable, Equatable, Sendable {
    let id: String
    let itemId: String?
    let name: String
    let source: String
    let folderId: String?
    let folderName: String?
    let timestamp: Date
}

enum WatchImportMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case copy
    case move

    var id: String { rawValue }

    var label: String {
        switch self {
        case .copy: return TroveL10n.t("model.watch.copy", fallback: "复制入库")
        case .move: return TroveL10n.t("model.watch.move", fallback: "移动入库")
        }
    }
}

struct WatchFolderRule: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var dir: String
    var enabled: Bool
    var mode: WatchImportMode
    var folderId: String?
    var preserveSubdirs: Bool
    var autoTags: [String]
    var importExisting: Bool

    var displayName: String {
        let trimmed = dir.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return TroveL10n.t("model.watch.no_dir", fallback: "未选择目录") }
        return URL(fileURLWithPath: trimmed).lastPathComponent
    }

    init(
        id: String = UUID().uuidString,
        dir: String,
        enabled: Bool = true,
        mode: WatchImportMode = .copy,
        folderId: String? = nil,
        preserveSubdirs: Bool = true,
        autoTags: [String] = [],
        importExisting: Bool = false
    ) {
        self.id = id
        self.dir = dir
        self.enabled = enabled
        self.mode = mode
        self.folderId = folderId
        self.preserveSubdirs = preserveSubdirs
        self.autoTags = autoTags
        self.importExisting = importExisting
    }

    enum CodingKeys: String, CodingKey {
        case id, dir, enabled, mode, folderId, preserveSubdirs, autoTags, importExisting
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.dir = (try? c.decode(String.self, forKey: .dir)) ?? ""
        self.enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        self.mode = (try? c.decode(WatchImportMode.self, forKey: .mode)) ?? .copy
        self.folderId = try? c.decodeIfPresent(String.self, forKey: .folderId)
        self.preserveSubdirs = (try? c.decode(Bool.self, forKey: .preserveSubdirs)) ?? true
        self.autoTags = (try? c.decode([String].self, forKey: .autoTags)) ?? []
        self.importExisting = (try? c.decode(Bool.self, forKey: .importExisting)) ?? false
    }
}

enum ClipboardPasteSource: String, Equatable, Sendable {
    case localFiles
    case bitmapImage
    case svg
    case pdf
    case remoteURL
}

struct ClipboardPasteResult: Equatable, Sendable {
    let handled: Bool
    let source: ClipboardPasteSource?
    let importedCount: Int
    let skippedCount: Int
    let message: String?
    var importedIds: [String] = []
}

struct ClipboardCopyResult: Equatable, Sendable {
    let copiedCount: Int
    let wroteImageRepresentation: Bool
    let wroteSVG: Bool
    let wrotePDF: Bool
    let message: String?
}
