import Foundation

struct TagGroupItem: Identifiable, Hashable, Codable, Sendable {
    let id: String
    var name: String
    var color: String?
    var tags: [String]
    var description: String?

    init(
        id: String,
        name: String,
        color: String? = nil,
        tags: [String] = [],
        description: String? = nil
    ) {
        self.id = id
        self.name = name
        self.color = color?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.tags = tags
        self.description = description?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    init?(dict: [String: Any]) {
        guard let id = FFIJSON.nonEmptyStr(dict, "id"),
              let name = FFIJSON.str(dict, "name") else { return nil }
        self.id = id
        self.name = name
        self.color = FFIJSON.trimmedStr(dict, "color")
        self.tags = FFIJSON.strArray(dict, "tags") ?? []
        self.description = FFIJSON.trimmedStr(dict, "description")
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

struct DuplicateItemEntry: Identifiable, Hashable, Decodable, Sendable {
    let id: String
    let name: String
    let ext: String
    let path: String
    let width: Int
    let height: Int
    let size: Int64
    let star: Int
    let tags: [String]
    let folders: [String]
    let btime: Int64
    let isDeleted: Bool

    var pixelArea: Int64 {
        Int64(max(0, width)) * Int64(max(0, height))
    }

    init(
        id: String,
        name: String,
        ext: String,
        path: String,
        width: Int,
        height: Int,
        size: Int64,
        star: Int,
        tags: [String],
        folders: [String],
        btime: Int64,
        isDeleted: Bool
    ) {
        self.id = id
        self.name = name
        self.ext = ext
        self.path = path
        self.width = width
        self.height = height
        self.size = size
        self.star = star
        self.tags = tags
        self.folders = folders
        self.btime = btime
        self.isDeleted = isDeleted
    }

    init?(dict: [String: Any], fallbackSize: Int64 = 0) {
        guard let id = FFIJSON.nonEmptyStr(dict, "id") else { return nil }
        self.id = id
        self.name = FFIJSON.str(dict, "name") ?? id
        self.ext = FFIJSON.str(dict, "ext") ?? ""
        self.path = FFIJSON.str(dict, "path") ?? ""
        self.width = FFIJSON.int(dict, "width") ?? 0
        self.height = FFIJSON.int(dict, "height") ?? 0
        self.size = FFIJSON.int64(dict, "size") ?? fallbackSize
        self.star = FFIJSON.int(dict, "star") ?? 0
        self.tags = FFIJSON.strArray(dict, "tags") ?? []
        self.folders = FFIJSON.strArray(dict, "folders") ?? []
        self.btime = FFIJSON.int64(dict, "btime") ?? 0
        self.isDeleted = FFIJSON.bool(dict, "isDeleted", "is_deleted") ?? false
    }
}

struct DuplicateGroupInfo: Identifiable, Hashable, Sendable {
    let id: String
    let key: String
    let mode: String
    let distance: Int
    let size: UInt64
    let wastedBytes: UInt64
    let recommendedKeepId: String
    let items: [DuplicateItemEntry]

    var count: Int { items.count }

    static func chooseRecommendedKeepId(from items: [DuplicateItemEntry], fallback: String = "") -> String {
        guard !items.isEmpty else { return fallback }
        let sorted = items.sorted { a, b in
            if a.isDeleted != b.isDeleted { return !a.isDeleted }
            if a.pixelArea != b.pixelArea { return a.pixelArea > b.pixelArea }
            if a.size != b.size { return a.size > b.size }
            if a.star != b.star { return a.star > b.star }
            if a.tags.count != b.tags.count { return a.tags.count > b.tags.count }
            if a.btime != b.btime { return a.btime < b.btime }
            return a.id < b.id
        }
        return sorted.first?.id ?? fallback
    }
}

struct DuplicateScanResult: Equatable, Sendable {
    let mode: String
    let threshold: Int
    let groups: [DuplicateGroupInfo]
    let duplicateItemCount: Int
    let totalGroupedItems: Int
    let wastedBytes: UInt64
    let scannedCount: Int
    let hashedCount: Int
    let cachedCount: Int
    let capped: Bool
}

enum ExportFormatOption: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case original = "original"
    case jpeg = "jpeg"
    case png = "png"
    case webp = "webp"
    case heic = "heic"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: return TroveL10n.t("model.export.original", fallback: "原图（无损复制）")
        case .jpeg: return "JPEG (.jpg)"
        case .png: return "PNG (.png)"
        case .webp: return "WebP (.webp)"
        case .heic: return "HEIC (.heic)"
        }
    }

    var shortLabel: String {
        switch self {
        case .original: return TroveL10n.t("model.export.original_short", fallback: "原图")
        case .jpeg: return "JPEG"
        case .png: return "PNG"
        case .webp: return "WebP"
        case .heic: return "HEIC"
        }
    }

    var supportsQuality: Bool {
        switch self {
        case .jpeg, .webp, .heic: return true
        case .original, .png: return false
        }
    }
}

struct ExportTransformRequest: Equatable, Hashable, Sendable {
    var outDir: URL
    var format: ExportFormatOption
    var maxSize: Int?
    var quality: Int
    var preserveFolders: Bool
    var stripMetadata: Bool
    var colorProfile: String
    var keepOriginalFormatOnResize: Bool
    var filenameTemplate: String?
    var applePhotosVersion: ApplePhotosVersionMode

    init(
        outDir: URL,
        format: ExportFormatOption = .original,
        maxSize: Int? = nil,
        quality: Int = 88,
        preserveFolders: Bool = false,
        stripMetadata: Bool = false,
        colorProfile: String = "preserve",
        keepOriginalFormatOnResize: Bool = true,
        filenameTemplate: String? = nil,
        applePhotosVersion: ApplePhotosVersionMode = .edited
    ) {
        self.outDir = outDir
        self.format = format
        self.maxSize = maxSize
        self.quality = quality
        self.preserveFolders = preserveFolders
        self.stripMetadata = stripMetadata
        self.colorProfile = colorProfile
        self.keepOriginalFormatOnResize = keepOriginalFormatOnResize
        self.filenameTemplate = filenameTemplate
        self.applePhotosVersion = applePhotosVersion
    }
}

struct ExportedItemEntry: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let name: String
    let targetPath: String
    let bytes: UInt64
    let mode: String
    let srcWidth: Int
    let srcHeight: Int
    let dstWidth: Int
    let dstHeight: Int
}

struct ExportTransformResult: Equatable, Sendable {
    let exportedCount: Int
    let failedCount: Int
    let skippedCount: Int
    let totalBytes: UInt64
    let outDir: String
    let files: [String]
    let items: [ExportedItemEntry]
    let errors: [String]
    let notes: [String]
}

enum BatchRenameMode: String, CaseIterable, Identifiable, Hashable, Sendable {
    case affixAndReplace
    case sequenceTemplate

    var id: String { rawValue }

    var label: String {
        switch self {
        case .affixAndReplace: return TroveL10n.t("model.rename.affix", fallback: "前后缀与查找替换")
        case .sequenceTemplate: return TroveL10n.t("model.rename.seq", fallback: "序号模板编号")
        }
    }
}

enum BatchRenameCaseTransform: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case none
    case lowercase
    case uppercase
    case titleCase

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: return TroveL10n.t("model.case.none", fallback: "保持原样")
        case .lowercase: return TroveL10n.t("model.case.lower", fallback: "全部小写")
        case .uppercase: return TroveL10n.t("model.case.upper", fallback: "全部大写")
        case .titleCase: return TroveL10n.t("model.case.title", fallback: "首字母大写")
        }
    }
}

struct BatchRenameRequest: Equatable, Hashable, Sendable {
    var mode: BatchRenameMode
    var prefix: String
    var suffix: String
    var findText: String
    var replaceText: String
    var useRegex: Bool
    var caseSensitive: Bool
    var enableNumbering: Bool
    var startNumber: Int
    var digits: Int
    var template: String
    var renameDiskFile: Bool
    var caseTransform: BatchRenameCaseTransform

    var wireTemplate: String {
        guard mode == .sequenceTemplate || enableNumbering else { return "{name}" }
        let trimmed = template.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "{name}_{seq}" }
        if mode == .affixAndReplace && !trimmed.contains("{n}") && !trimmed.contains("{seq}") {
            return trimmed + "_{seq}"
        }
        return trimmed
    }

    init(
        mode: BatchRenameMode = .affixAndReplace,
        prefix: String = "",
        suffix: String = "",
        findText: String = "",
        replaceText: String = "",
        useRegex: Bool = false,
        caseSensitive: Bool = false,
        enableNumbering: Bool = false,
        startNumber: Int = 1,
        digits: Int = 3,
        template: String = "{name}_{n}",
        renameDiskFile: Bool = false,
        caseTransform: BatchRenameCaseTransform = .none
    ) {
        self.mode = mode
        self.prefix = prefix
        self.suffix = suffix
        self.findText = findText
        self.replaceText = replaceText
        self.useRegex = useRegex
        self.caseSensitive = caseSensitive
        self.enableNumbering = enableNumbering
        self.startNumber = startNumber
        self.digits = digits
        self.template = template
        self.renameDiskFile = renameDiskFile
        self.caseTransform = caseTransform
    }
}

struct BatchRenamePreviewRow: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let oldName: String
    let newName: String
    let ext: String
    let changed: Bool
    let conflict: String?

    var isValid: Bool { conflict == nil }
}

struct MissingItemEntry: Identifiable, Hashable, Sendable {
    let id: String
    let itemIdx: UInt32
    let name: String
    let ext: String
    let expectedPath: String
    let size: Int64
}

struct MissingRelinkResult: Equatable, Hashable, Sendable {
    let itemId: String
    let newPath: String
    let succeeded: Bool
    let message: String?
}

struct LibrarySnapshotResult: Equatable, Hashable, Sendable {
    let path: String
    let bytes: UInt64
    let libraryId: String
    let mode: String
}

struct LibraryHealthCheckResult: Equatable, Sendable {
    let ok: Bool
    let schemaVersion: Int
    let quickCheckOk: Bool
    let quickCheckMessages: [String]
    let foreignKeyViolations: Int
    let assetCount: Int
    let missingAssets: Int
    let orphanMediaCount: Int
    let dbSizeBytes: UInt64
    let freelistBytes: UInt64
    let syncConflictFiles: [String]
}

struct LibraryCompactResult: Equatable, Sendable {
    let beforeBytes: UInt64
    let afterBytes: UInt64
    let freedBytes: UInt64
    let prunedUndoEntries: Int
}

struct XmpSyncResult: Equatable, Sendable {
    let direction: String
    let scanned: Int
    let imported: Int
    let exported: Int
    let errors: [String]
}

struct VirtualMaterializeResult: Equatable, Sendable {
    let id: String
    let payloadKind: String
    let files: [String]
}

enum FolderOrderByOption: String, CaseIterable, Identifiable, Sendable {
    case global = "GLOBAL"
    case manual = "MANUAL"
    case name = "NAME"
    case fileSize = "FILESIZE"
    case btime = "BTIME"
    case mtime = "MTIME"
    case ext = "EXT"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .global: return TroveL10n.t("model.folder_sort.global", fallback: "跟随全局排序")
        case .manual: return TroveL10n.t("model.folder_sort.manual", fallback: "手动排序")
        case .name: return TroveL10n.t("model.sort.name", fallback: "名称")
        case .fileSize: return TroveL10n.t("model.sort.size", fallback: "文件大小")
        case .btime: return TroveL10n.t("model.sort.btime", fallback: "导入时间")
        case .mtime: return TroveL10n.t("model.sort.mtime", fallback: "修改时间")
        case .ext: return TroveL10n.t("model.sort.ext", fallback: "格式类型")
        }
    }
}

enum BatchSheetRoute: Identifiable, Hashable, Equatable, Sendable {
    case duplicates
    case export(itemIds: [String]?)
    case tagManager
    case batchRename
    case smartFolderEditor(editingId: String?)
    case maintenance
    case syncConflict
    case cloudMove

    var id: String {
        switch self {
        case .duplicates:
            return "duplicates"
        case .export(let ids):
            if let ids {
                return "export:\(ids.count):\(ids.first ?? "")"
            }
            return "export:selection"
        case .tagManager:
            return "tagManager"
        case .batchRename:
            return "batchRename"
        case .smartFolderEditor(let id):
            return "smartFolderEditor:\(id ?? "new")"
        case .maintenance:
            return "maintenance"
        case .syncConflict:
            return "syncConflict"
        case .cloudMove:
            return "cloudMove"
        }
    }
}
