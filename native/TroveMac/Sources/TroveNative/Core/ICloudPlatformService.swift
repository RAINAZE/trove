import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import QuickLookThumbnailing

// MARK: - Cloud Domain Models (Zero @Observable, Pure Swift + Foundation)

enum CloudStorageProviderKind: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case local
    case iCloudDrive
    case iCloudPhotos
    case dropbox
    case oneDrive
    case googleDrive
    case box
    case nextcloud
    case pCloud
    case genericFileProvider
    case smbNAS
    case remoteWebDAV
    case remoteS3

    var isFileProvider: Bool {
        switch self {
        case .iCloudDrive, .dropbox, .oneDrive, .googleDrive, .box, .nextcloud, .pCloud, .genericFileProvider:
            return true
        case .local, .iCloudPhotos, .smbNAS, .remoteWebDAV, .remoteS3:
            return false
        }
    }

    var defaultDisplayName: String {
        switch self {
        case .local: return "Local"
        case .iCloudDrive: return "iCloud Drive"
        case .iCloudPhotos: return "iCloud Photos"
        case .dropbox: return "Dropbox"
        case .oneDrive: return "OneDrive"
        case .googleDrive: return "Google Drive"
        case .box: return "Box"
        case .nextcloud: return "Nextcloud"
        case .pCloud: return "pCloud"
        case .genericFileProvider: return "CloudStorage"
        case .smbNAS: return "NAS / SMB"
        case .remoteWebDAV: return "WebDAV"
        case .remoteS3: return "S3"
        }
    }

    var sfSymbol: String {
        switch self {
        case .local: return "internaldrive"
        case .iCloudDrive, .iCloudPhotos: return "icloud"
        case .dropbox, .oneDrive, .googleDrive, .box, .nextcloud, .pCloud, .genericFileProvider:
            return "cloud"
        case .smbNAS: return "externaldrive.connected.to.line.below"
        case .remoteWebDAV, .remoteS3: return "server.rack"
        }
    }

    static func fromProviderName(_ raw: String?) -> CloudStorageProviderKind {
        guard let raw else { return .local }
        let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if low.isEmpty || low == "local" { return .local }
        if low.contains("icloud photos") || low.contains("apple photos") || low == "apple_photos" {
            return .iCloudPhotos
        }
        if low.contains("icloud") { return .iCloudDrive }
        if low.contains("dropbox") { return .dropbox }
        if low.contains("onedrive") { return .oneDrive }
        if low.contains("google drive") || low.contains("googledrive") { return .googleDrive }
        if low == "box" || low.hasPrefix("box-") || low.hasPrefix("box ") { return .box }
        if low.contains("nextcloud") { return .nextcloud }
        if low.contains("pcloud") { return .pCloud }
        if low.contains("cloudstorage") { return .genericFileProvider }
        if low.contains("smb") || low.contains("nas") || low.contains("nfs") { return .smbNAS }
        if low.contains("webdav") { return .remoteWebDAV }
        if low == "s3" || low.contains(" s3") || low.hasPrefix("s3:") { return .remoteS3 }
        return .local
    }
}

struct CloudProviderCapabilities: OptionSet, Codable, Equatable, Hashable, Sendable {
    let rawValue: UInt32

    init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    static let datalessHydration      = CloudProviderCapabilities(rawValue: 1 << 0)
    static let eviction               = CloudProviderCapabilities(rawValue: 1 << 1)
    static let nsFileVersionConflicts = CloudProviderCapabilities(rawValue: 1 << 2)
    static let softLease              = CloudProviderCapabilities(rawValue: 1 << 3)
    static let lightweightPreviews    = CloudProviderCapabilities(rawValue: 1 << 4)
    static let filePresenter          = CloudProviderCapabilities(rawValue: 1 << 5)
    static let autoSyncSafe           = CloudProviderCapabilities(rawValue: 1 << 6)

    static let iCloudDriveDefaults: CloudProviderCapabilities = [
        .datalessHydration,
        .eviction,
        .nsFileVersionConflicts,
        .softLease,
        .lightweightPreviews,
        .filePresenter,
        .autoSyncSafe,
    ]

    static let thirdPartyFileProviderDefaults: CloudProviderCapabilities = [
        .datalessHydration,
        .eviction,
        .softLease,
        .lightweightPreviews,
        .filePresenter,
        .autoSyncSafe,
    ]

    static let iCloudPhotosDefaults: CloudProviderCapabilities = [
        .datalessHydration,
    ]

    static func defaults(for kind: CloudStorageProviderKind) -> CloudProviderCapabilities {
        switch kind {
        case .iCloudDrive:
            return .iCloudDriveDefaults
        case .dropbox, .oneDrive, .googleDrive, .box, .nextcloud, .pCloud, .genericFileProvider:
            return .thirdPartyFileProviderDefaults
        case .iCloudPhotos:
            return .iCloudPhotosDefaults
        case .local, .smbNAS, .remoteWebDAV, .remoteS3:
            return []
        }
    }
}

struct DiscoveredCloudRoot: Identifiable, Equatable, Hashable, Sendable {
    let kind: CloudStorageProviderKind
    let name: String
    let rootURL: URL

    var id: String { rootURL.standardizedFileURL.path }

    var defaultTroveFolderURL: URL {
        rootURL.standardizedFileURL.appendingPathComponent("Trove", isDirectory: true)
    }
}

enum CloudItemResidency: Equatable, Hashable, Sendable {
    case localOnly
    case downloadedSynced
    case cloudOnly(bytes: Int64)
    case downloading(progress: Double)
    case uploading
    case conflicted
    case error(String)

    var isCloudOnly: Bool {
        if case .cloudOnly = self { return true }
        return false
    }

    var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }

    var isLocallyAvailable: Bool {
        switch self {
        case .localOnly, .downloadedSynced, .uploading, .conflicted:
            return true
        case .cloudOnly, .downloading, .error:
            return false
        }
    }

    var downloadProgress: Double? {
        if case .downloading(let p) = self { return p }
        return nil
    }

    var sfSymbol: String {
        switch self {
        case .localOnly: return "internaldrive"
        case .downloadedSynced: return "checkmark.icloud"
        case .cloudOnly: return "icloud.and.arrow.down"
        case .downloading: return "arrow.down.circle"
        case .uploading: return "icloud.and.arrow.up"
        case .conflicted: return "exclamationmark.icloud.fill"
        case .error: return "xmark.icloud"
        }
    }

    var label: String {
        switch self {
        case .localOnly:
            return TroveL10n.t("icloud.svc.s2.item.local_only", fallback: "本地文件")
        case .downloadedSynced:
            return TroveL10n.t("icloud.svc.s2.item.downloaded_synced", fallback: "已在本地且已同步")
        case .cloudOnly(let bytes):
            if bytes > 0 {
                return TroveL10n.f("icloud.svc.s2.item.cloud_only_size", fallback: "仅在 iCloud（%@）", TroveFormat.formatStorageBytes(bytes))
            }
            return TroveL10n.t("icloud.svc.s2.item.cloud_only", fallback: "仅在 iCloud")
        case .downloading(let progress):
            if progress > 0 && progress < 1 {
                return TroveL10n.f("icloud.svc.s2.item.downloading_pct", fallback: "正在从 iCloud 下载（%lld%%）", Int((progress * 100).rounded()))
            }
            return TroveL10n.t("icloud.svc.s2.item.downloading", fallback: "正在从 iCloud 下载…")
        case .uploading:
            return TroveL10n.t("icloud.svc.s2.item.uploading", fallback: "正在上传到 iCloud…")
        case .conflicted:
            return TroveL10n.t("icloud.svc.s2.item.conflicted", fallback: "存在云同步冲突版本")
        case .error(let msg):
            return msg.isEmpty
                ? TroveL10n.t("icloud.svc.s2.item.sync_error", fallback: "iCloud 同步错误")
                : TroveL10n.f("icloud.svc.s2.item.error_detail", fallback: "iCloud 错误：%@", msg)
        }
    }
}

enum CloudFilterMode: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable, Codable {
    case all = "all"
    case localOnly = "local_only"
    case cloudOnly = "cloud_only"
    case downloading = "downloading"
    case conflicted = "conflicted"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("icloud.svc.s2.filter.all", fallback: "全部状态")
        case .localOnly: return TroveL10n.t("icloud.svc.s2.filter.local_only", fallback: "已下载到本地")
        case .cloudOnly: return TroveL10n.t("icloud.svc.s2.filter.cloud_only", fallback: "仅云端占位")
        case .downloading: return TroveL10n.t("icloud.svc.s2.filter.downloading", fallback: "下载中")
        case .conflicted: return TroveL10n.t("icloud.svc.s2.filter.conflicted", fallback: "存在冲突")
        }
    }

    var sfSymbol: String {
        switch self {
        case .all: return "icloud"
        case .localOnly: return "checkmark.icloud"
        case .cloudOnly: return "icloud.and.arrow.down"
        case .downloading: return "arrow.down.circle"
        case .conflicted: return "exclamationmark.icloud"
        }
    }
}

struct CloudSoftLeaseInfo: Codable, Equatable, Hashable, Sendable, Identifiable {
    var id: String { deviceId }
    let deviceId: String
    let hostName: String
    let appVersion: String
    let pid: Int32
    let updatedAtMs: Int64

    func isStale(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0), thresholdMs: Int64 = ICloudSoftLeaseManager.staleThresholdMs) -> Bool {
        if updatedAtMs <= 0 { return true }
        return (nowMs - updatedAtMs) > thresholdMs
    }
}

enum CloudSyncState: Equatable, Sendable {
    case local
    case hydratingIndex(Double)
    case idleSynced
    case transferring(activeDownloads: Int, activeUploads: Int)
    case remoteReloading
    case leaseContended(CloudSoftLeaseInfo)
    case conflicted(Int)
    case offlineOrPaused(String)

    var label: String {
        switch self {
        case .local:
            return TroveL10n.t("icloud.svc.s2.sync.local", fallback: "本地资源库")
        case .hydratingIndex(let frac):
            if frac > 0 && frac < 1 {
                return TroveL10n.f("icloud.svc.s2.sync.hydrating_pct", fallback: "正在下载资源库索引（%lld%%）", Int((frac * 100).rounded()))
            }
            return TroveL10n.t("icloud.svc.s2.sync.hydrating", fallback: "正在从 iCloud 获取资源库索引…")
        case .idleSynced:
            return TroveL10n.t("icloud.svc.s2.sync.idle_synced", fallback: "iCloud 已同步")
        case .transferring(let dl, let ul):
            if dl > 0 && ul > 0 {
                return TroveL10n.f("icloud.svc.s2.sync.transferring_both", fallback: "正在同步（下载 %lld · 上传 %lld）", dl, ul)
            } else if dl > 0 {
                return TroveL10n.f("icloud.svc.s2.sync.downloading_items", fallback: "正在下载 %lld 项素材…", dl)
            } else {
                return TroveL10n.f("icloud.svc.s2.sync.uploading_items", fallback: "正在上传 %lld 项更改…", ul)
            }
        case .remoteReloading:
            return TroveL10n.t("icloud.svc.s2.sync.remote_reloading", fallback: "正在应用来自其他 Mac 的更新…")
        case .leaseContended(let peer):
            return TroveL10n.f("icloud.svc.s2.sync.lease_contended", fallback: "%@ 正在写入此资源库（只读保护）", peer.hostName)
        case .conflicted(let cnt):
            return TroveL10n.f("icloud.svc.s2.sync.conflicted_count", fallback: "检测到 %lld 处云同步冲突", max(1, cnt))
        case .offlineOrPaused(let reason):
            return reason.isEmpty ? TroveL10n.t("icloud.svc.s2.sync.paused", fallback: "iCloud 同步已暂停") : reason
        }
    }

    var sfSymbol: String {
        switch self {
        case .local: return "internaldrive"
        case .hydratingIndex: return "icloud.and.arrow.down"
        case .idleSynced: return "checkmark.icloud.fill"
        case .transferring(let dl, _): return dl > 0 ? "icloud.and.arrow.down" : "icloud.and.arrow.up"
        case .remoteReloading: return "arrow.triangle.2.circlepath.icloud"
        case .leaseContended: return "lock.icloud.fill"
        case .conflicted: return "exclamationmark.icloud.fill"
        case .offlineOrPaused: return "icloud.slash"
        }
    }

    var isBusy: Bool {
        switch self {
        case .hydratingIndex, .transferring, .remoteReloading:
            return true
        default:
            return false
        }
    }
}

struct CloudVersionDescriptor: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let fileURL: URL
    let targetPath: String
    let displayName: String
    let savingComputerName: String?
    let modificationDate: Date?
    let byteSize: Int64
    let isConflict: Bool
    let isResolved: Bool
    let isNSFileVersion: Bool
}

struct CloudStorageSummary: Equatable, Sendable {
    let isCloudLibrary: Bool
    let cloudProviderName: String
    let isAccountAvailable: Bool
    let localItemCount: Int
    let localBytes: Int64
    let cloudOnlyItemCount: Int
    let cloudOnlyBytes: Int64
    let downloadingItemCount: Int
    let uploadingItemCount: Int
    let conflictCount: Int
    let lightweightPreviewBytes: Int64
    let lastSyncedAt: Date?

    static let empty = CloudStorageSummary(
        isCloudLibrary: false,
        cloudProviderName: "Local",
        isAccountAvailable: false,
        localItemCount: 0,
        localBytes: 0,
        cloudOnlyItemCount: 0,
        cloudOnlyBytes: 0,
        downloadingItemCount: 0,
        uploadingItemCount: 0,
        conflictCount: 0,
        lightweightPreviewBytes: 0,
        lastSyncedAt: nil
    )

    var totalTrackedItems: Int {
        localItemCount + cloudOnlyItemCount + downloadingItemCount
    }
}

struct CloudSyncLogEntry: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    let timestamp: Date
    let level: String
    let category: String
    let message: String

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        level: String = "info",
        category: String = "sync",
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
    }
}

enum CloudMigrationPhase: Equatable, Sendable {
    case idle
    case preflight
    case checkpointing
    case copying(fraction: Double, detail: String)
    case verifying
    case switching
    case completed(destinationPath: String)
    case failed(String)
    case cancelled

    var isActive: Bool {
        switch self {
        case .preflight, .checkpointing, .copying, .verifying, .switching:
            return true
        default:
            return false
        }
    }

    var fraction: Double {
        switch self {
        case .idle: return 0
        case .preflight: return 0.05
        case .checkpointing: return 0.12
        case .copying(let f, _): return 0.15 + max(0, min(1, f)) * 0.70
        case .verifying: return 0.90
        case .switching: return 0.96
        case .completed: return 1.0
        case .failed, .cancelled: return 0
        }
    }

    var label: String {
        switch self {
        case .idle: return TroveL10n.t("icloud.svc.s2.migrate.phase.idle", fallback: "就绪")
        case .preflight: return TroveL10n.t("icloud.svc.s2.migrate.phase.preflight", fallback: "检查磁盘空间与资源库状态…")
        case .checkpointing: return TroveL10n.t("icloud.svc.s2.migrate.phase.checkpointing", fallback: "执行 SQLite 检查点并准备安全迁移…")
        case .copying(_, let detail): return detail.isEmpty ? TroveL10n.t("icloud.svc.s2.migrate.phase.copying", fallback: "正在复制资源库文件…") : detail
        case .verifying: return TroveL10n.t("icloud.svc.s2.migrate.phase.verifying", fallback: "校验目标 SQLite 完整性与条目数…")
        case .switching: return TroveL10n.t("icloud.svc.s2.migrate.phase.switching", fallback: "切换至新位置并保持缓存绑定…")
        case .completed: return TroveL10n.t("icloud.svc.s2.migrate.phase.completed", fallback: "资源库迁移完成")
        case .failed(let msg): return TroveL10n.f("icloud.svc.s2.migrate.phase.failed", fallback: "迁移失败：%@", msg)
        case .cancelled: return TroveL10n.t("icloud.svc.s2.migrate.phase.cancelled", fallback: "已取消迁移")
        }
    }
}

struct ICloudSyncPolicy: Codable, Equatable, Sendable {
    var autoSyncSafeOnICloud: Bool = true
    var autoHydrateOnLightbox: Bool = true
    var skipCloudOnlyInBackgroundAI: Bool = true
    var skipCloudOnlyInNeighborPreload: Bool = true
    var syncLightweightPreviews: Bool = false

    static let defaultsKey = "trove.icloud.syncPolicy"

    static func load() -> ICloudSyncPolicy {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(ICloudSyncPolicy.self, from: data)
        else {
            return ICloudSyncPolicy()
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

enum ICloudPlatformError: LocalizedError, Equatable, Sendable {
    case catalogEvictionForbidden(String)
    case notUploadedYet(String)
    case packageEvictionRestricted(String)
    case downloadFailed(String)
    case cloudUnavailable(String)
    case migrationFailed(String)
    case conflictResolutionFailed(String)

    var errorDescription: String? {
        switch self {
        case .catalogEvictionForbidden(let name):
            return TroveL10n.f("icloud.svc.s2.err.catalog_eviction_forbidden", fallback: "出于数据安全保护，禁止释放核心索引文件「%@」的本地副本。", name)
        case .notUploadedYet(let name):
            return TroveL10n.f("icloud.svc.s2.err.not_uploaded_yet", fallback: "「%@」尚未完成上传到 iCloud，暂不允许释放本地副本，以防数据丢失。", name)
        case .packageEvictionRestricted(let name):
            return TroveL10n.f("icloud.svc.s2.err.package_eviction_restricted", fallback: "macOS File Provider 限制对 .trovelib 软件包内的单个文件「%@」执行独立释放；原位文件夹模式或 Finder 整包优化可释放空间。", name)
        case .downloadFailed(let msg):
            return TroveL10n.f("icloud.svc.s2.err.download_failed", fallback: "从 iCloud 下载失败：%@", msg)
        case .cloudUnavailable(let msg):
            return TroveL10n.f("icloud.svc.s2.err.cloud_unavailable", fallback: "iCloud Drive 当前不可用：%@", msg)
        case .migrationFailed(let msg):
            return TroveL10n.f("icloud.svc.s2.err.migration_failed", fallback: "资源库迁移失败：%@", msg)
        case .conflictResolutionFailed(let msg):
            return TroveL10n.f("icloud.svc.s2.err.conflict_resolution_failed", fallback: "云同步冲突恢复失败：%@", msg)
        }
    }
}

// MARK: - Injectable Cloud Storage Provider Protocol (Test-Friendly Architecture)

protocol CloudStorageProvider: AnyObject, Sendable {
    var isAccountAvailable: Bool { get }
    var cloudDriveRootURL: URL? { get }
    var defaultTroveCloudFolderURL: URL? { get }

    func isUbiquitousPath(_ url: URL) -> Bool
    func discoverCloudLibraries() -> [URL]
    func isDataless(path: String) -> Bool
    func residency(for path: String) -> CloudItemResidency

    func startDownloading(url: URL) throws
    func cancelDownload(url: URL)
    func evictLocalCopy(url: URL) throws

    func unresolvedConflictVersions(at url: URL) -> [CloudVersionDescriptor]
    func stageConflictVersion(_ version: CloudVersionDescriptor, to destinationURL: URL) throws
    func markConflictVersionsResolved(at url: URL, keepURL: URL?) throws

    func detectProvider(for url: URL) -> (kind: CloudStorageProviderKind, displayName: String, capabilities: CloudProviderCapabilities)
    func isCloudManagedPath(_ url: URL) -> Bool
    func discoveredCloudRoots() -> [(kind: CloudStorageProviderKind, name: String, rootURL: URL)]
}

extension CloudStorageProvider {
    func detectProvider(for url: URL) -> (kind: CloudStorageProviderKind, displayName: String, capabilities: CloudProviderCapabilities) {
        if isUbiquitousPath(url) {
            return (.iCloudDrive, "iCloud Drive", .iCloudDriveDefaults)
        }
        return (.local, "Local", [])
    }

    func isCloudManagedPath(_ url: URL) -> Bool {
        detectProvider(for: url).kind.isFileProvider || isUbiquitousPath(url)
    }

    func discoveredCloudRoots() -> [(kind: CloudStorageProviderKind, name: String, rootURL: URL)] {
        if let root = cloudDriveRootURL {
            return [(.iCloudDrive, "iCloud Drive", root)]
        }
        return []
    }

    /// Returns `true` when `dirURL` is `defaultTroveCloudFolderURL` (e.g. `CloudDocs/Trove`, which
    /// may not exist yet on Day-0) or any subdirectory inside an existing iCloud Drive or
    /// `~/Library/CloudStorage/*` File Provider root, provided no non-directory file already occupies `dirURL`.
    func canAutoCreateCloudParentDirectory(_ dirURL: URL) -> Bool {
        let fm = FileManager.default
        var targetIsDir: ObjCBool = false
        if fm.fileExists(atPath: dirURL.path, isDirectory: &targetIsDir), !targetIsDir.boolValue {
            return false
        }
        func clean(_ p: String) -> String {
            let nfc = p.precomposedStringWithCanonicalMapping
            return (nfc.count > 1 && nfc.hasSuffix("/")) ? String(nfc.dropLast()) : nfc
        }
        let targetStd = clean(dirURL.standardizedFileURL.path)
        let targetCanon = ImportPipelineController.canonicalNormalizedPath(dirURL)

        var candidateRoots: [URL] = []
        if let icloudRoot = cloudDriveRootURL {
            candidateRoots.append(icloudRoot)
        }
        for root in discoveredCloudRoots() {
            candidateRoots.append(root.rootURL)
        }
        guard !candidateRoots.isEmpty else { return false }

        if let defDir = defaultTroveCloudFolderURL, let icloudRoot = cloudDriveRootURL {
            var rootIsDir: ObjCBool = false
            if fm.fileExists(atPath: icloudRoot.path, isDirectory: &rootIsDir), rootIsDir.boolValue {
                let defStd = clean(defDir.standardizedFileURL.path)
                let defCanon = ImportPipelineController.canonicalNormalizedPath(defDir)
                if targetStd == defStd || targetCanon == defCanon {
                    return true
                }
            }
        }

        for root in candidateRoots {
            var rootIsDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
                continue
            }
            let rootStd = clean(root.standardizedFileURL.path)
            let rootCanon = ImportPipelineController.canonicalNormalizedPath(root)
            if targetStd == rootStd
                || targetStd.hasPrefix(rootStd + "/")
                || targetCanon == rootCanon
                || targetCanon.hasPrefix(rootCanon + "/")
            {
                return true
            }
        }
        return false
    }
}

// MARK: - Production System iCloud Drive Provider (Tier 1 Zero-Entitlement)

final class SystemICloudDriveProvider: CloudStorageProvider, @unchecked Sendable {
    static let shared = SystemICloudDriveProvider()

    /// macOS `<sys/stat.h>`: `#define SF_DATALESS 0x40000000`
    static let sfDatalessFlag: UInt32 = 0x4000_0000

    private let activeDownloadLock = NSLock()
    private var cancelledDownloadPaths: Set<String> = []

    var cloudDriveRootURL: URL? {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
            .standardizedFileURL
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue {
            return root
        }
        return nil
    }

    var defaultTroveCloudFolderURL: URL? {
        cloudDriveRootURL?.appendingPathComponent("Trove", isDirectory: true)
    }

    var isAccountAvailable: Bool {
        if FileManager.default.ubiquityIdentityToken != nil {
            return true
        }
        if let root = cloudDriveRootURL, FileManager.default.isUbiquitousItem(at: root) {
            return true
        }
        return false
    }

    func isUbiquitousPath(_ url: URL) -> Bool {
        let std = url.standardizedFileURL
        if FileManager.default.isUbiquitousItem(at: std) {
            return true
        }
        // Handle not-yet-created destinations inside iCloud Drive by inspecting existing ancestor.
        var probe = std
        for _ in 0..<4 {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
            if FileManager.default.fileExists(atPath: probe.path) {
                if FileManager.default.isUbiquitousItem(at: probe) {
                    return true
                }
                break
            }
        }
        let low = std.path.lowercased()
        if low.contains("/library/mobile documents/com~apple~clouddocs")
            || low.contains("/library/mobile documents/icloud~")
        {
            return true
        }
        return false
    }

    func discoverCloudLibraries() -> [URL] {
        guard let root = cloudDriveRootURL else { return [] }
        let fm = FileManager.default
        var found: [URL] = []
        var seen = Set<String>()

        func scanDirectory(_ dir: URL, depth: Int) {
            guard depth <= 2 else { return }
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
                options: [.skipsHiddenFiles]
            ) else { return }

            for item in items {
                let ext = item.pathExtension.lowercased()
                let std = item.standardizedFileURL
                if ext == "trovelib" || ext == "library" {
                    if seen.insert(std.path).inserted {
                        found.append(std)
                    }
                    continue
                }
                if depth < 2 {
                    let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                    if vals?.isDirectory == true && vals?.isPackage != true {
                        scanDirectory(std, depth: depth + 1)
                    }
                }
            }
        }

        if let troveDir = defaultTroveCloudFolderURL, fm.fileExists(atPath: troveDir.path) {
            scanDirectory(troveDir, depth: 0)
        }
        scanDirectory(root, depth: 1)

        return found.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Ultra-fast zero-I/O dataless check (`< 1 µs`, NEVER opens content or triggers download).
    /// Handles both modern APFS FileProvider `SF_DATALESS` files and legacy `.name.icloud` placeholders.
    static func fastIsDataless(path: String) -> Bool {
        guard !path.isEmpty else { return false }
        var st = stat()
        if lstat(path, &st) == 0 {
            return (st.st_flags & sfDatalessFlag) != 0
        }
        // Check legacy `.filename.ext.icloud` sibling placeholder without directory listing.
        let url = URL(fileURLWithPath: path)
        let placeholder = icloudPlaceholderURL(for: url)
        var phSt = stat()
        if lstat(placeholder.path, &phSt) == 0 {
            return true
        }
        return false
    }

    static func icloudPlaceholderURL(for url: URL) -> URL {
        let name = url.lastPathComponent
        if name.hasPrefix(".") && name.hasSuffix(".icloud") {
            return url
        }
        return url.deletingLastPathComponent().appendingPathComponent(".\(name).icloud")
    }

    static func logicalURL(fromPlaceholder url: URL) -> URL? {
        let name = url.lastPathComponent
        guard name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > ".icloud".count + 1 else {
            return nil
        }
        let start = name.index(after: name.startIndex)
        let end = name.index(name.endIndex, offsetBy: -".icloud".count)
        let logical = String(name[start..<end])
        guard !logical.isEmpty, logical != ".", logical != ".." else { return nil }
        return url.deletingLastPathComponent().appendingPathComponent(logical)
    }

    static func isProtectedCatalogPath(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        if name == "catalog.sqlite"
            || name == "catalog.sqlite-wal"
            || name == "catalog.sqlite-shm"
            || name == "catalog.sqlite-journal"
            || name == "manifest.json"
            || name == ".stignore"
            || name == "metadata.json"
        {
            return true
        }
        let normPath = url.standardizedFileURL.path.lowercased()
        if normPath.contains("/attachments/sync-leases/") {
            return true
        }
        return false
    }

    func isDataless(path: String) -> Bool {
        Self.fastIsDataless(path: path)
    }

    func residency(for path: String) -> CloudItemResidency {
        guard !path.isEmpty else { return .localOnly }
        let url = URL(fileURLWithPath: path).standardizedFileURL

        var st = stat()
        let existsDirect = (lstat(url.path, &st) == 0)
        let datalessDirect = existsDirect && ((st.st_flags & Self.sfDatalessFlag) != 0)
        let targetURL: URL
        if existsDirect {
            targetURL = url
        } else {
            let ph = Self.icloudPlaceholderURL(for: url)
            var phSt = stat()
            if lstat(ph.path, &phSt) == 0 {
                targetURL = ph
            } else {
                return .localOnly
            }
        }

        let keys: Set<URLResourceKey> = [
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemIsDownloadingKey,
            .ubiquitousItemIsUploadedKey,
            .ubiquitousItemIsUploadingKey,
            .ubiquitousItemHasUnresolvedConflictsKey,
            .ubiquitousItemDownloadingErrorKey,
            .ubiquitousItemUploadingErrorKey,
            .fileSizeKey,
        ]
        guard let vals = try? targetURL.resourceValues(forKeys: keys) else {
            if datalessDirect || targetURL != url {
                return .cloudOnly(bytes: existsDirect ? Int64(st.st_size) : 0)
            }
            return .localOnly
        }

        if vals.ubiquitousItemHasUnresolvedConflicts == true {
            return .conflicted
        }
        if let dlErr = vals.ubiquitousItemDownloadingError {
            return .error(dlErr.localizedDescription)
        }
        if let ulErr = vals.ubiquitousItemUploadingError {
            return .error(ulErr.localizedDescription)
        }
        if vals.ubiquitousItemIsDownloading == true {
            return .downloading(progress: 0.0)
        }

        let isUbiq = vals.isUbiquitousItem ?? isUbiquitousPath(targetURL)
        let dlStatus = vals.ubiquitousItemDownloadingStatus
        if datalessDirect || targetURL != url || dlStatus == .notDownloaded {
            let logicalSize = Int64(vals.fileSize ?? (existsDirect ? Int(st.st_size) : 0))
            return .cloudOnly(bytes: max(0, logicalSize))
        }
        if !isUbiq {
            return .localOnly
        }
        if vals.ubiquitousItemIsUploading == true || vals.ubiquitousItemIsUploaded == false {
            return .uploading
        }
        return .downloadedSynced
    }

    func startDownloading(url: URL) throws {
        let std = url.standardizedFileURL
        activeDownloadLock.withLock {
            _ = cancelledDownloadPaths.remove(std.path)
        }
        let target: URL
        if FileManager.default.fileExists(atPath: std.path) {
            target = std
        } else {
            let ph = Self.icloudPlaceholderURL(for: std)
            if FileManager.default.fileExists(atPath: ph.path) {
                target = ph
            } else {
                target = std
            }
        }
        do {
            try FileManager.default.startDownloadingUbiquitousItem(at: target)
        } catch {
            throw ICloudPlatformError.downloadFailed(error.localizedDescription)
        }
    }

    func cancelDownload(url: URL) {
        let std = url.standardizedFileURL
        activeDownloadLock.withLock {
            _ = cancelledDownloadPaths.insert(std.path)
        }
    }

    func isDownloadCancelled(url: URL) -> Bool {
        let std = url.standardizedFileURL
        return activeDownloadLock.withLock {
            cancelledDownloadPaths.contains(std.path)
        }
    }

    func evictLocalCopy(url: URL) throws {
        let std = url.standardizedFileURL
        let name = std.lastPathComponent
        if Self.isProtectedCatalogPath(std) {
            throw ICloudPlatformError.catalogEvictionForbidden(name)
        }
        guard isUbiquitousPath(std) else {
            throw ICloudPlatformError.cloudUnavailable(
                TroveL10n.f("icloud.svc.s2.err.not_in_icloud_drive", fallback: "「%@」不在 iCloud Drive 同步目录中", name)
            )
        }

        let vals = try? std.resourceValues(forKeys: [
            .isUbiquitousItemKey,
            .ubiquitousItemIsUploadedKey,
            .ubiquitousItemIsUploadingKey,
            .ubiquitousItemDownloadingStatusKey,
        ])
        guard vals?.ubiquitousItemIsUploaded == true, vals?.ubiquitousItemIsUploading != true else {
            throw ICloudPlatformError.notUploadedYet(name)
        }
        if vals?.ubiquitousItemDownloadingStatus == .notDownloaded || Self.fastIsDataless(path: std.path) {
            return
        }

        do {
            // Apple NSFileManager.h:817: NEVER wrap `evictUbiquitousItem` in a coordinated write.
            try FileManager.default.evictUbiquitousItem(at: std)
        } catch let nsErr as NSError {
            let isInTrovelib = std.path.lowercased().contains(".trovelib/")
            if isInTrovelib && (
                nsErr.code == NSFileWriteNoPermissionError
                || nsErr.code == Int(EPERM)
                || nsErr.code == Int(ENOTSUP)
                || nsErr.domain == NSCocoaErrorDomain
            ) {
                throw ICloudPlatformError.packageEvictionRestricted(name)
            }
            throw ICloudPlatformError.downloadFailed(
                TroveL10n.f("icloud.svc.s2.err.evict_failed", fallback: "释放本地副本失败（%@）：%@", name, nsErr.localizedDescription)
            )
        }
    }

    func unresolvedConflictVersions(at url: URL) -> [CloudVersionDescriptor] {
        let std = url.standardizedFileURL
        guard let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: std), !versions.isEmpty else {
            return []
        }
        var out: [CloudVersionDescriptor] = []
        out.reserveCapacity(versions.count)
        for v in versions {
            let vURL = v.url.standardizedFileURL
            var st = stat()
            let byteSize: Int64 = (lstat(vURL.path, &st) == 0) ? Int64(st.st_size) : 0
            let pid = "\(v.persistentIdentifier)"
            out.append(CloudVersionDescriptor(
                id: "nsfv:\(pid):\(vURL.lastPathComponent)",
                fileURL: vURL,
                targetPath: std.path,
                displayName: v.localizedName ?? vURL.lastPathComponent,
                savingComputerName: v.localizedNameOfSavingComputer,
                modificationDate: v.modificationDate,
                byteSize: byteSize,
                isConflict: v.isConflict,
                isResolved: v.isResolved,
                isNSFileVersion: true
            ))
        }
        return out
    }

    func stageConflictVersion(_ version: CloudVersionDescriptor, to destinationURL: URL) throws {
        let fm = FileManager.default
        let dstDir = destinationURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dstDir.path) {
            try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
        }
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        var coordError: NSError?
        var copyError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: version.fileURL, options: .withoutChanges, error: &coordError) { readURL in
            do {
                var isDir: ObjCBool = false
                let copySource: URL
                if fm.fileExists(atPath: readURL.path, isDirectory: &isDir), isDir.boolValue {
                    let pkgCatalog = readURL.appendingPathComponent("catalog.sqlite")
                    var catIsDir: ObjCBool = false
                    if fm.fileExists(atPath: pkgCatalog.path, isDirectory: &catIsDir), !catIsDir.boolValue {
                        copySource = pkgCatalog
                    } else {
                        copySource = readURL
                    }
                } else {
                    copySource = readURL
                }
                try fm.copyItem(at: copySource, to: destinationURL)
            } catch {
                copyError = error
            }
        }
        if let copyError { throw copyError }
        if let coordError { throw coordError }
    }

    func markConflictVersionsResolved(at url: URL, keepURL: URL?) throws {
        let std = url.standardizedFileURL
        guard let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: std), !versions.isEmpty else {
            return
        }
        // Fail-closed: replace target item BEFORE marking resolved or removing any conflict version.
        // If `replaceItem` throws, preserve all conflict versions untouched so the user's chosen copy is never lost.
        if let keepURL {
            let keepStd = keepURL.standardizedFileURL
            if let chosen = versions.first(where: { $0.url.standardizedFileURL == keepStd }) {
                _ = try chosen.replaceItem(at: std, options: [])
            }
        }
        var firstRemoveError: Error?
        for v in versions {
            v.isResolved = true
            do {
                try v.remove()
            } catch {
                firstRemoveError = firstRemoveError ?? error
            }
        }
        if let firstRemoveError {
            throw firstRemoveError
        }
    }
}

// MARK: - Generalized macOS File Provider Storage Adapter (iCloud Drive + ~/Library/CloudStorage/*)

/// Unified production `CloudStorageProvider` supporting both Apple iCloud Drive
/// (`~/Library/Mobile Documents/com~apple~CloudDocs`) and every macOS File Provider domain
/// under `~/Library/CloudStorage/*` (Dropbox, OneDrive, Google Drive, Box, Nextcloud, pCloud,
/// and generic FPFS domains).
final class FileProviderStorageAdapter: CloudStorageProvider, @unchecked Sendable {
    static let shared = FileProviderStorageAdapter()

    private let cloudDocsRootOverride: URL?
    private let cloudStorageParentOverride: URL?

    private let activeDownloadLock = NSLock()
    private var cancelledDownloadPaths: Set<String> = []
    private var fallbackDownloadErrorsByPath: [String: String] = [:]
    private let fallbackHydrationQueue = DispatchQueue(
        label: "com.trove.fileprovider.fallback.hydration",
        qos: .userInitiated,
        attributes: .concurrent
    )

    init(cloudDocsRootURL: URL? = nil, cloudStorageParentURL: URL? = nil) {
        self.cloudDocsRootOverride = cloudDocsRootURL?.standardizedFileURL
        self.cloudStorageParentOverride = cloudStorageParentURL?.standardizedFileURL
    }

    var cloudDriveRootURL: URL? {
        let root = cloudDocsRootOverride
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
                .standardizedFileURL
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue {
            return root
        }
        return nil
    }

    var defaultTroveCloudFolderURL: URL? {
        cloudDriveRootURL?.appendingPathComponent("Trove", isDirectory: true)
    }

    var cloudStorageParentURL: URL? {
        let root = cloudStorageParentOverride
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/CloudStorage", isDirectory: true)
                .standardizedFileURL
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue {
            return root
        }
        return nil
    }

    var isAccountAvailable: Bool {
        if cloudDocsRootOverride != nil {
            return cloudDriveRootURL != nil
        }
        if FileManager.default.ubiquityIdentityToken != nil {
            return true
        }
        if let root = cloudDriveRootURL, FileManager.default.isUbiquitousItem(at: root) {
            return true
        }
        return false
    }

    static func classifyCloudStorageDomain(_ domainName: String) -> (kind: CloudStorageProviderKind, displayName: String) {
        let trimmed = domainName.trimmingCharacters(in: .whitespacesAndNewlines)
        let low = trimmed.lowercased()
        if low.hasPrefix("dropbox") {
            return (.dropbox, "Dropbox")
        }
        if low.hasPrefix("onedrive") {
            return (.oneDrive, "OneDrive")
        }
        if low.hasPrefix("googledrive") || low.hasPrefix("google drive") {
            return (.googleDrive, "Google Drive")
        }
        if low.hasPrefix("box-box") || low == "box" || low.hasPrefix("box-") || low.hasPrefix("box ") {
            return (.box, "Box")
        }
        if low.hasPrefix("nextcloud") {
            return (.nextcloud, "Nextcloud")
        }
        if low.hasPrefix("pcloud") {
            return (.pCloud, "pCloud")
        }
        let fallbackName = trimmed.isEmpty ? "CloudStorage" : trimmed
        return (.genericFileProvider, fallbackName)
    }

    private static func normalizedPathKey(_ url: URL) -> String {
        let std = url.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        if std.count > 1 && std.hasSuffix("/") {
            return String(std.dropLast())
        }
        return std
    }

    private static func resolvedPathKey(_ url: URL) -> String {
        let res = ImportPipelineController.canonicalNormalizedPath(url)
        if res.count > 1 && res.hasSuffix("/") {
            return String(res.dropLast())
        }
        return res
    }

    private static func extractCloudStorageDomain(from path: String, cloudStorageParent: URL?) -> String? {
        let normPath = path.precomposedStringWithCanonicalMapping
        if let parent = cloudStorageParent {
            let parentKeys = [normalizedPathKey(parent), resolvedPathKey(parent)]
            for pk in parentKeys where !pk.isEmpty {
                let prefix = pk + "/"
                if normPath.hasPrefix(prefix) {
                    let rest = normPath.dropFirst(prefix.count)
                    if let first = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true).first {
                        return String(first)
                    }
                }
            }
        }
        let lower = normPath.lowercased()
        let marker = "/library/cloudstorage/"
        if let range = lower.range(of: marker) {
            let offset = lower.distance(from: lower.startIndex, to: range.upperBound)
            if let idx = normPath.index(normPath.startIndex, offsetBy: offset, limitedBy: normPath.endIndex) {
                let rest = normPath[idx...]
                if let first = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true).first {
                    return String(first)
                }
            }
        }
        return nil
    }

    func detectProvider(for url: URL) -> (kind: CloudStorageProviderKind, displayName: String, capabilities: CloudProviderCapabilities) {
        let std = url.standardizedFileURL
        let stdPath = Self.normalizedPathKey(std)
        let canonPath = Self.resolvedPathKey(std)

        // 1. Check ~/Library/CloudStorage/<Domain> FIRST because macOS 13+ reports
        // `FileManager.isUbiquitousItem == true` for third-party FPFS domains too.
        let csParent = cloudStorageParentURL
        if let domain = Self.extractCloudStorageDomain(from: stdPath, cloudStorageParent: csParent)
            ?? Self.extractCloudStorageDomain(from: canonPath, cloudStorageParent: csParent)
        {
            let (kind, displayName) = Self.classifyCloudStorageDomain(domain)
            return (kind, displayName, .thirdPartyFileProviderDefaults)
        }

        // 2. Check custom iCloud Docs override (used by tests) or standard Mobile Documents paths.
        if let docsOverride = cloudDocsRootOverride {
            let oStd = Self.normalizedPathKey(docsOverride)
            let oCanon = Self.resolvedPathKey(docsOverride)
            if stdPath == oStd || stdPath.hasPrefix(oStd + "/")
                || canonPath == oCanon || canonPath.hasPrefix(oCanon + "/")
            {
                return (.iCloudDrive, "iCloud Drive", .iCloudDriveDefaults)
            }
        }
        let low = stdPath.lowercased()
        if low.contains("/library/mobile documents/com~apple~clouddocs")
            || low.contains("/library/mobile documents/icloud~")
        {
            return (.iCloudDrive, "iCloud Drive", .iCloudDriveDefaults)
        }

        // 3. Fallback to FileManager ubiquity check (handles iCloud aliases / containers).
        let fm = FileManager.default
        if fm.isUbiquitousItem(at: std) {
            return (.iCloudDrive, "iCloud Drive", .iCloudDriveDefaults)
        }
        var probe = std
        for _ in 0..<4 {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
            if fm.fileExists(atPath: probe.path) {
                if fm.isUbiquitousItem(at: probe) {
                    return (.iCloudDrive, "iCloud Drive", .iCloudDriveDefaults)
                }
                break
            }
        }
        return (.local, "Local", [])
    }

    func isUbiquitousPath(_ url: URL) -> Bool {
        detectProvider(for: url).kind == .iCloudDrive
    }

    func isCloudManagedPath(_ url: URL) -> Bool {
        detectProvider(for: url).kind.isFileProvider
    }

    func discoveredCloudRoots() -> [(kind: CloudStorageProviderKind, name: String, rootURL: URL)] {
        var roots: [(kind: CloudStorageProviderKind, name: String, rootURL: URL)] = []
        if let icloudRoot = cloudDriveRootURL {
            roots.append((.iCloudDrive, "iCloud Drive", icloudRoot))
        }
        if let csParent = cloudStorageParentURL,
           let children = try? FileManager.default.contentsOfDirectory(
            at: csParent,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
           )
        {
            var rawEntries: [(kind: CloudStorageProviderKind, baseName: String, domainName: String, url: URL)] = []
            var countByKind: [CloudStorageProviderKind: Int] = [:]
            for child in children {
                let vals = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard vals?.isDirectory == true else { continue }
                let std = child.standardizedFileURL
                let domainName = std.lastPathComponent
                let (kind, baseName) = Self.classifyCloudStorageDomain(domainName)
                rawEntries.append((kind, baseName, domainName, std))
                countByKind[kind, default: 0] += 1
            }

            let thirdParty = rawEntries.map { entry -> (kind: CloudStorageProviderKind, name: String, rootURL: URL) in
                let label: String
                if (countByKind[entry.kind] ?? 0) > 1, entry.kind != .genericFileProvider {
                    let parts = entry.domainName.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: true)
                    if parts.count == 2 {
                        label = "\(entry.baseName) (\(parts[1]))"
                    } else {
                        label = entry.domainName
                    }
                } else {
                    label = entry.baseName
                }
                return (entry.kind, label, entry.url)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

            roots.append(contentsOf: thirdParty)
        }
        return roots
    }

    func discoverCloudLibraries() -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []
        var seen = Set<String>()
        let maxDirsPerRoot = 256

        func scanDirectory(_ dir: URL, depth: Int, visitedDirs: inout Int) {
            guard depth <= 2, visitedDirs < maxDirsPerRoot else { return }
            visitedDirs += 1
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
                options: [.skipsHiddenFiles]
            ) else { return }

            for item in items {
                let ext = item.pathExtension.lowercased()
                let std = item.standardizedFileURL
                if ext == "trovelib" || ext == "library" {
                    let key = Self.resolvedPathKey(std)
                    if seen.insert(key).inserted {
                        found.append(std)
                    }
                    continue
                }
                if depth < 2, visitedDirs < maxDirsPerRoot {
                    let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                    if vals?.isDirectory == true && vals?.isPackage != true {
                        scanDirectory(std, depth: depth + 1, visitedDirs: &visitedDirs)
                    }
                }
            }
        }

        // 1. iCloud Drive (`CloudDocs/Trove` first, then `CloudDocs` depth <= 2)
        if let icloudRoot = cloudDriveRootURL {
            var visited = 0
            if let troveDir = defaultTroveCloudFolderURL, fm.fileExists(atPath: troveDir.path) {
                scanDirectory(troveDir, depth: 0, visitedDirs: &visited)
            }
            scanDirectory(icloudRoot, depth: 1, visitedDirs: &visited)
        }

        // 2. Every discovered ~/Library/CloudStorage/<Provider> root (depth <= 2, zero hydration)
        for root in discoveredCloudRoots() where root.kind != .iCloudDrive {
            var visited = 0
            let troveSubdir = root.rootURL.appendingPathComponent("Trove", isDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: troveSubdir.path, isDirectory: &isDir), isDir.boolValue {
                scanDirectory(troveSubdir, depth: 0, visitedDirs: &visited)
            }
            scanDirectory(root.rootURL, depth: 1, visitedDirs: &visited)
        }

        return found.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    func isDataless(path: String) -> Bool {
        SystemICloudDriveProvider.fastIsDataless(path: path)
    }

    func residency(for path: String) -> CloudItemResidency {
        guard !path.isEmpty else { return .localOnly }
        let url = URL(fileURLWithPath: path).standardizedFileURL

        if let fallbackErr = activeDownloadLock.withLock({ fallbackDownloadErrorsByPath[url.path] }) {
            return .error(fallbackErr)
        }

        var st = stat()
        let existsDirect = (lstat(url.path, &st) == 0)
        let datalessDirect = existsDirect && ((st.st_flags & SystemICloudDriveProvider.sfDatalessFlag) != 0)
        let targetURL: URL
        if existsDirect {
            targetURL = url
        } else {
            let ph = SystemICloudDriveProvider.icloudPlaceholderURL(for: url)
            var phSt = stat()
            if lstat(ph.path, &phSt) == 0 {
                targetURL = ph
            } else {
                return .localOnly
            }
        }

        let keys: Set<URLResourceKey> = [
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemIsDownloadingKey,
            .ubiquitousItemIsUploadedKey,
            .ubiquitousItemIsUploadingKey,
            .ubiquitousItemHasUnresolvedConflictsKey,
            .ubiquitousItemDownloadingErrorKey,
            .ubiquitousItemUploadingErrorKey,
            .fileSizeKey,
        ]
        guard let vals = try? targetURL.resourceValues(forKeys: keys) else {
            if datalessDirect || targetURL != url {
                return .cloudOnly(bytes: existsDirect ? Int64(st.st_size) : 0)
            }
            return isCloudManagedPath(targetURL) ? .downloadedSynced : .localOnly
        }

        if vals.ubiquitousItemHasUnresolvedConflicts == true {
            return .conflicted
        }
        if let dlErr = vals.ubiquitousItemDownloadingError {
            return .error(dlErr.localizedDescription)
        }
        if let ulErr = vals.ubiquitousItemUploadingError {
            return .error(ulErr.localizedDescription)
        }
        if vals.ubiquitousItemIsDownloading == true {
            return .downloading(progress: 0.0)
        }

        let isCloud = (vals.isUbiquitousItem == true) || isCloudManagedPath(targetURL)
        let dlStatus = vals.ubiquitousItemDownloadingStatus
        if datalessDirect || targetURL != url || dlStatus == .notDownloaded {
            let logicalSize = Int64(vals.fileSize ?? (existsDirect ? Int(st.st_size) : 0))
            return .cloudOnly(bytes: max(0, logicalSize))
        }
        if !isCloud {
            return .localOnly
        }
        if vals.ubiquitousItemIsUploading == true || vals.ubiquitousItemIsUploaded == false {
            return .uploading
        }
        return .downloadedSynced
    }

    private static func isFeatureUnsupportedError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && error.code == NSFeatureUnsupportedError {
            return true
        }
        if error.domain == NSPOSIXErrorDomain && (error.code == Int(ENOTSUP) || error.code == Int(EOPNOTSUPP)) {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isFeatureUnsupportedError(underlying)
        }
        return false
    }

    func startDownloading(url: URL) throws {
        let std = url.standardizedFileURL
        activeDownloadLock.withLock {
            _ = cancelledDownloadPaths.remove(std.path)
            _ = fallbackDownloadErrorsByPath.removeValue(forKey: std.path)
        }
        let target: URL
        if FileManager.default.fileExists(atPath: std.path) {
            target = std
        } else {
            let ph = SystemICloudDriveProvider.icloudPlaceholderURL(for: std)
            target = FileManager.default.fileExists(atPath: ph.path) ? ph : std
        }
        do {
            try FileManager.default.startDownloadingUbiquitousItem(at: target)
        } catch let nsErr as NSError {
            if Self.isFeatureUnsupportedError(nsErr) && isCloudManagedPath(std) {
                // Third-party FPFS domains that decline `startDownloadingUbiquitousItem` materialize
                // gracefully on a background coordinated read without blocking the caller.
                let stdPath = std.path
                fallbackHydrationQueue.async { [weak self] in
                    guard let self, !self.isDownloadCancelled(url: std) else { return }
                    var coordErr: NSError?
                    var readErr: Error?
                    let coordinator = NSFileCoordinator(filePresenter: nil)
                    coordinator.coordinate(readingItemAt: target, options: [], error: &coordErr) { readURL in
                        if self.isDownloadCancelled(url: std) { return }
                        do {
                            let fh = try FileHandle(forReadingFrom: readURL)
                            _ = try? fh.read(upToCount: 1)
                            try? fh.close()
                        } catch {
                            readErr = error
                        }
                    }
                    if let err = readErr ?? coordErr {
                        self.activeDownloadLock.withLock {
                            if !self.cancelledDownloadPaths.contains(stdPath) {
                                self.fallbackDownloadErrorsByPath[stdPath] = err.localizedDescription
                            }
                        }
                    }
                }
                return
            }
            throw ICloudPlatformError.downloadFailed(nsErr.localizedDescription)
        }
    }

    func cancelDownload(url: URL) {
        let std = url.standardizedFileURL
        activeDownloadLock.withLock {
            _ = cancelledDownloadPaths.insert(std.path)
            _ = fallbackDownloadErrorsByPath.removeValue(forKey: std.path)
        }
    }

    func isDownloadCancelled(url: URL) -> Bool {
        let std = url.standardizedFileURL
        return activeDownloadLock.withLock {
            cancelledDownloadPaths.contains(std.path)
        }
    }

    func evictLocalCopy(url: URL) throws {
        let std = url.standardizedFileURL
        let name = std.lastPathComponent
        if SystemICloudDriveProvider.isProtectedCatalogPath(std) {
            throw ICloudPlatformError.catalogEvictionForbidden(name)
        }
        let detected = detectProvider(for: std)
        guard detected.capabilities.contains(.eviction) else {
            throw ICloudPlatformError.cloudUnavailable(
                TroveL10n.f("icloud.svc.s2.err.not_in_cloud_provider", fallback: "「%@」不在支持按需释放的云盘同步目录中", name)
            )
        }

        let vals = try? std.resourceValues(forKeys: [
            .isUbiquitousItemKey,
            .ubiquitousItemIsUploadedKey,
            .ubiquitousItemIsUploadingKey,
            .ubiquitousItemDownloadingStatusKey,
        ])
        guard vals?.ubiquitousItemIsUploaded == true, vals?.ubiquitousItemIsUploading != true else {
            throw ICloudPlatformError.notUploadedYet(name)
        }
        if vals?.ubiquitousItemDownloadingStatus == .notDownloaded || SystemICloudDriveProvider.fastIsDataless(path: std.path) {
            return
        }

        do {
            // Apple NSFileManager.h:817: NEVER wrap `evictUbiquitousItem` in a coordinated write.
            try FileManager.default.evictUbiquitousItem(at: std)
        } catch let nsErr as NSError {
            let isInTrovelib = std.path.lowercased().contains(".trovelib/")
            if isInTrovelib && (
                nsErr.code == NSFileWriteNoPermissionError
                || nsErr.code == Int(EPERM)
                || nsErr.code == Int(ENOTSUP)
                || nsErr.domain == NSCocoaErrorDomain
            ) {
                throw ICloudPlatformError.packageEvictionRestricted(name)
            }
            throw ICloudPlatformError.downloadFailed(
                TroveL10n.f("icloud.svc.s2.err.evict_failed", fallback: "释放本地副本失败（%@）：%@", name, nsErr.localizedDescription)
            )
        }
    }

    func unresolvedConflictVersions(at url: URL) -> [CloudVersionDescriptor] {
        guard detectProvider(for: url).capabilities.contains(.nsFileVersionConflicts) else {
            return []
        }
        return SystemICloudDriveProvider.shared.unresolvedConflictVersions(at: url)
    }

    func stageConflictVersion(_ version: CloudVersionDescriptor, to destinationURL: URL) throws {
        try SystemICloudDriveProvider.shared.stageConflictVersion(version, to: destinationURL)
    }

    func markConflictVersionsResolved(at url: URL, keepURL: URL?) throws {
        try SystemICloudDriveProvider.shared.markConflictVersionsResolved(at: url, keepURL: keepURL)
    }
}

// MARK: - Fast Static Utility Namespace

enum ICloudPlatformService {
    private static let deviceIdDefaultsKey = "trove.icloud.deviceId"

    /// Fast zero-I/O dataless gate safe to call on decode, AI, and background threads (`< 1 µs`).
    @inline(__always)
    static func isDataless(path: String?) -> Bool {
        guard let path, !path.isEmpty else { return false }
        return SystemICloudDriveProvider.fastIsDataless(path: path)
    }

    /// Returns true if `path` is locally readable without triggering a cloud download.
    @inline(__always)
    static func isLocallyReadable(path: String?) -> Bool {
        guard let path, !path.isEmpty else { return false }
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_flags & SystemICloudDriveProvider.sfDatalessFlag) == 0
    }

    static func isProtectedCatalogPath(_ url: URL) -> Bool {
        SystemICloudDriveProvider.isProtectedCatalogPath(url)
    }

    static func isICloudPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        return FileProviderStorageAdapter.shared.isUbiquitousPath(URL(fileURLWithPath: path))
    }

    static func isCloudManagedPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        return FileProviderStorageAdapter.shared.isCloudManagedPath(URL(fileURLWithPath: path))
    }

    static func detectProvider(forPath path: String) -> (kind: CloudStorageProviderKind, displayName: String, capabilities: CloudProviderCapabilities) {
        guard !path.isEmpty else { return (.local, "Local", []) }
        return FileProviderStorageAdapter.shared.detectProvider(for: URL(fileURLWithPath: path))
    }

    static func currentDeviceId() -> String {
        let ud = UserDefaults.standard
        if let existing = ud.string(forKey: deviceIdDefaultsKey), !existing.isEmpty {
            return existing
        }
        let fresh = "mac_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())"
        ud.set(fresh, forKey: deviceIdDefaultsKey)
        return fresh
    }

    static func currentHostName() -> String {
        if let localized = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !localized.isEmpty
        {
            return localized
        }
        let raw = ProcessInfo.processInfo.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "This Mac" : raw
    }

    /// Optional lightweight preview path inside `.trovelib/attachments/previews/<shard2>/<itemId>.jpg`.
    /// Strictly allowed ONLY for `.troveManaged` (`.trovelib`) packages — NEVER used for In-Place or Eagle!
    static func lightweightPreviewURL(libraryPath: String, itemId: String) -> URL? {
        guard !libraryPath.isEmpty, !itemId.isEmpty else { return nil }
        let libURL = URL(fileURLWithPath: libraryPath, isDirectory: true).standardizedFileURL
        guard libURL.pathExtension.lowercased() == "trovelib" else { return nil }
        let safeId = itemId.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "..", with: "_")
        let shard = previewShardHex(for: safeId)
        return libURL
            .appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent("previews", isDirectory: true)
            .appendingPathComponent(shard, isDirectory: true)
            .appendingPathComponent("\(safeId).jpg")
    }

    static func existingLightweightPreviewPath(libraryPath: String, itemId: String) -> String? {
        guard let url = lightweightPreviewURL(libraryPath: libraryPath, itemId: itemId) else { return nil }
        guard isLocallyReadable(path: url.path) else { return nil }
        return url.path
    }

    /// Writes a compact (~256px JPEG, quality 0.72) preview into `.trovelib/attachments/previews/`
    /// when the user explicitly opts into `ICloudSyncPolicy.syncLightweightPreviews`.
    @discardableResult
    static func writeLightweightPreview(cgImage: CGImage, libraryPath: String, itemId: String) -> Bool {
        guard let destURL = lightweightPreviewURL(libraryPath: libraryPath, itemId: itemId) else {
            return false
        }
        let dir = destURL.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let tmpURL = dir.appendingPathComponent(".\(destURL.lastPathComponent).tmp")
        guard let dest = CGImageDestinationCreateWithURL(tmpURL as CFURL, "public.jpeg" as CFString, 1, nil) else {
            return false
        }
        let opts: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.72,
            kCGImageDestinationImageMaxPixelSize: 256,
        ]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? fm.removeItem(at: tmpURL)
            return false
        }
        if fm.fileExists(atPath: destURL.path) {
            _ = try? fm.replaceItemAt(destURL, withItemAt: tmpURL)
        } else {
            try? fm.moveItem(at: tmpURL, to: destURL)
        }
        return true
    }

    static func lightweightPreviewsDiskBytes(libraryPath: String) -> Int64 {
        guard !libraryPath.isEmpty else { return 0 }
        let libURL = URL(fileURLWithPath: libraryPath, isDirectory: true).standardizedFileURL
        guard libURL.pathExtension.lowercased() == "trovelib" else { return 0 }
        let root = libURL
            .appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent("previews", isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path),
              let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
              )
        else { return 0 }
        var total: Int64 = 0
        for case let u as URL in enumerator {
            if let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               v.isRegularFile == true
            {
                total += Int64(v.fileSize ?? 0)
            }
        }
        return total
    }

    /// Requests a cloud-provided QuickLook thumbnail WITHOUT materializing an evicted file.
    /// Uses `.thumbnail` representation type (skipping full-file `.lowQualityThumbnail` fallbacks).
    static func nonMaterializingQuickLookThumbnail(atPath path: String, maxPixelSize: Int) -> CGImage? {
        guard !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path)
        let side = max(64, min(512, maxPixelSize))
        let req = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: side, height: side),
            scale: 1.0,
            representationTypes: .thumbnail
        )
        final class Box: @unchecked Sendable {
            let cond = NSCondition()
            var done = false
            var img: CGImage?
        }
        let box = Box()
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
            box.cond.lock()
            box.img = rep?.cgImage
            box.done = true
            box.cond.broadcast()
            box.cond.unlock()
        }
        let deadline = Date(timeIntervalSinceNow: 1.2)
        box.cond.lock()
        while !box.done {
            if !box.cond.wait(until: deadline) { break }
        }
        let timedOut = !box.done
        let result = box.img
        box.cond.unlock()
        if timedOut {
            QLThumbnailGenerator.shared.cancel(req)
        }
        return result
    }

    private static func previewShardHex(for itemId: String) -> String {
        var h: UInt64 = 1469598103934665603
        for b in itemId.utf8 {
            h ^= UInt64(b)
            h &*= 1099511628211
        }
        return String(format: "%02x", UInt8(h & 0xFF))
    }
}

// MARK: - Deduplicated Concurrent On-Demand Hydration Coordinator

@MainActor
final class ICloudHydrationManager: ObservableObject {
    @Published private(set) var activeItemIds: Set<String> = []
    @Published private(set) var progressByItemId: [String: Double] = [:]
    @Published private(set) var totalQueuedCount: Int = 0
    @Published private(set) var completedCount: Int = 0
    @Published private(set) var currentFileName: String = ""

    var isHydrating: Bool { !activeItemIds.isEmpty }

    var overallFraction: Double {
        guard totalQueuedCount > 0 else { return 0 }
        let activePartial = activeItemIds.reduce(0.0) { $0 + (progressByItemId[$1] ?? 0.0) }
        return max(0.0, min(1.0, (Double(completedCount) + activePartial) / Double(totalQueuedCount)))
    }

    struct Target: Equatable, Sendable {
        let library: ObjectIdentifier
        let itemId: String
        // URL standardization may drop /private only after a placeholder materializes.
        // The catalog path stays stable throughout the transfer.
        let path: String
        var url: URL { URL(fileURLWithPath: path, isDirectory: false) }
    }

    private struct Transfer {
        let target: Target
        let provider: CloudStorageProvider
        let task: Task<Bool, Never>
        let update: @MainActor (Target, CloudItemResidency) -> Void
    }
    private var transfers: [String: Transfer] = [:]
    private let maxConcurrentDownloads = 4
    private var schedulerTaskId: String {
        "cloud.hydrate.\(ObjectIdentifier(self).hashValue)"
    }

    private func syncSchedulerProgress(provider: CloudStorageProvider) {
        if activeItemIds.isEmpty {
            TroveBackgroundScheduler.shared.finishTask(id: schedulerTaskId)
            return
        }
        let done = completedCount
        let total = max(1, totalQueuedCount)
        let detail = currentFileName.isEmpty ? "\(done) / \(total)" : "\(done)/\(total) · \(currentFileName)"
        let frac = overallFraction
        if TroveBackgroundScheduler.shared.activeTasks.contains(where: { $0.id == schedulerTaskId }) {
            TroveBackgroundScheduler.shared.updateTask(
                id: schedulerTaskId,
                detail: detail,
                processed: done,
                total: total,
                progress: frac > 0 ? frac : nil
            )
        } else {
            TroveBackgroundScheduler.shared.registerTask(
                id: schedulerTaskId,
                kind: .cloudHydrate,
                title: TroveL10n.t("task.cloud_hydrate", fallback: "从 iCloud 下载素材"),
                detail: detail,
                total: total,
                canCancel: true
            ) { [weak self] in
                self?.cancelAll(provider: provider)
            }
        }
    }

    func hydrate(
        target: Target,
        provider: CloudStorageProvider,
        timeoutSeconds: TimeInterval = 180.0,
        onStart: () -> Void = {},
        onFinish: @escaping @MainActor (Target, Bool) -> Void,
        onResidencyUpdate: @escaping @MainActor (Target, CloudItemResidency) -> Void
    ) async -> Bool {
        let itemId = target.itemId
        if let existing = transfers[itemId] {
            if existing.target == target { return await existing.task.value }
            cancel(itemIds: [itemId], provider: existing.provider)
        }

        let stdURL = target.url
        if !provider.isDataless(path: stdURL.path) {
            onResidencyUpdate(target, provider.residency(for: stdURL.path))
            return true
        }

        onStart()
        if activeItemIds.isEmpty {
            completedCount = 0
            totalQueuedCount = 0
        }
        totalQueuedCount += 1
        activeItemIds.insert(itemId)
        // 0.0 represents honest indeterminate downloading until macOS reports real NSMetadata progress.
        progressByItemId[itemId] = 0.0
        currentFileName = stdURL.lastPathComponent
        onResidencyUpdate(target, .downloading(progress: 0.0))
        syncSchedulerProgress(provider: provider)

        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard !Task.isCancelled else { return false }
            let worker = Task.detached(priority: .userInitiated) { () -> Bool in
                if Task.isCancelled { return false }
                do {
                    try provider.startDownloading(url: stdURL)
                } catch {
                    return false
                }
                let deadline = Date().addingTimeInterval(max(10.0, timeoutSeconds))
                var sleepNs: UInt64 = 150_000_000
                var lastReportedPct: Double = 0.0
                while !Task.isCancelled && Date() < deadline {
                    if !provider.isDataless(path: stdURL.path) {
                        return true
                    }
                    let res = provider.residency(for: stdURL.path)
                    if Task.isCancelled { return false }
                    switch res {
                    case .downloadedSynced, .localOnly, .uploading:
                        return true
                    case .error:
                        return false
                    case .downloading(let reported):
                        // Query real macOS NSMetadata percent-downloaded if URLResourceValues didn't expose it;
                        // NEVER fabricate linear fake ticks.
                        let metaPct: Double = {
                            if reported > 0.01 { return min(1.0, max(0.0, reported)) }
                            if let md = NSMetadataItem(url: stdURL),
                               let raw = md.value(forAttribute: NSMetadataUbiquitousItemPercentDownloadedKey) as? NSNumber
                            {
                                let v = raw.doubleValue
                                if v > 0 { return min(1.0, max(0.0, v > 1.0 ? v / 100.0 : v)) }
                            }
                            return 0.0
                        }()
                        if abs(metaPct - lastReportedPct) >= 0.01 || (metaPct == 0.0 && lastReportedPct != 0.0) {
                            lastReportedPct = metaPct
                            await MainActor.run { [weak self] in
                                guard let self, !Task.isCancelled, self.activeItemIds.contains(itemId) else { return }
                                self.progressByItemId[itemId] = metaPct
                                onResidencyUpdate(target, .downloading(progress: metaPct))
                            }
                        }
                    default:
                        if lastReportedPct != 0.0 {
                            lastReportedPct = 0.0
                            await MainActor.run { [weak self] in
                                guard let self, !Task.isCancelled, self.activeItemIds.contains(itemId) else { return }
                                self.progressByItemId[itemId] = 0.0
                                onResidencyUpdate(target, .downloading(progress: 0.0))
                            }
                        }
                    }
                    do {
                        try await Task.sleep(nanoseconds: sleepNs)
                    } catch {
                        return false
                    }
                    sleepNs = min(500_000_000, sleepNs + 50_000_000)
                }
                return !Task.isCancelled && !provider.isDataless(path: stdURL.path)
            }

            let ok = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            // Cancellation already retired this transfer. A replacement can own the same ID.
            guard !Task.isCancelled, let self else { return false }
            self.transfers.removeValue(forKey: itemId)
            self.activeItemIds.remove(itemId)
            self.progressByItemId.removeValue(forKey: itemId)
            if ok {
                self.completedCount += 1
            }
            onResidencyUpdate(target, provider.residency(for: stdURL.path))
            if self.activeItemIds.isEmpty {
                self.currentFileName = ""
            }
            self.syncSchedulerProgress(provider: provider)
            onFinish(target, ok)
            return ok
        }

        transfers[itemId] = Transfer(target: target, provider: provider, task: task, update: onResidencyUpdate)
        return await task.value
    }

    func hydrateBatch(
        items: [Target],
        provider: CloudStorageProvider,
        isCurrent: @escaping @MainActor (Target) -> Bool,
        onFinish: @escaping @MainActor (Target, Bool) -> Void,
        onResidencyUpdate: @escaping @MainActor (Target, CloudItemResidency) -> Void
    ) async -> (succeeded: Int, failed: Int) {
        guard !items.isEmpty else { return (0, 0) }
        var succeeded = 0
        var failed = 0

        var cursor = 0
        while cursor < items.count {
            let chunkEnd = min(items.count, cursor + maxConcurrentDownloads)
            let chunk = Array(items[cursor..<chunkEnd])
            cursor = chunkEnd

            await withTaskGroup(of: Bool.self) { group in
                for entry in chunk {
                    group.addTask { @MainActor [weak self] in
                        guard let self, isCurrent(entry) else { return false }
                        let ok = await self.hydrate(
                            target: entry,
                            provider: provider,
                            onFinish: onFinish,
                            onResidencyUpdate: onResidencyUpdate
                        )
                        return ok && isCurrent(entry)
                    }
                }
                for await ok in group {
                    if ok { succeeded += 1 } else { failed += 1 }
                }
            }
        }
        return (succeeded, failed)
    }

    func cancel(itemIds: [String], provider: CloudStorageProvider) {
        for iid in itemIds {
            guard let transfer = transfers.removeValue(forKey: iid) else { continue }
            transfer.task.cancel()
            transfer.provider.cancelDownload(url: transfer.target.url)
            activeItemIds.remove(iid)
            progressByItemId.removeValue(forKey: iid)
            transfer.update(transfer.target, transfer.provider.residency(for: transfer.target.path))
        }
        if activeItemIds.isEmpty {
            currentFileName = ""
            totalQueuedCount = 0
            completedCount = 0
            TroveBackgroundScheduler.shared.finishTask(id: schedulerTaskId)
        } else {
            syncSchedulerProgress(provider: provider)
        }
    }

    func cancelAll(provider: CloudStorageProvider) {
        cancel(itemIds: Array(transfers.keys), provider: provider)
    }
}

// MARK: - Event-Driven Soft Multi-Device Lease Manager (Zero Background Polling Timer!)

final class ICloudSoftLeaseManager: @unchecked Sendable {
    /// Peer lease older than 90s is treated as stale (crashed/offline peer) and ignored.
    static let staleThresholdMs: Int64 = 90_000
    /// Minimum interval between lease heartbeat writes during active editing (20s, well below
    /// `staleThresholdMs = 90_000`, eliminating the 210s blind window while avoiding per-keystroke disk churn).
    static let mutationThrottleSeconds: TimeInterval = 20.0

    private let lock = NSLock()
    private var lastWriteUptimeByLibrary: [String: TimeInterval] = [:]
    private var lastWriteWallMsByLibrary: [String: Int64] = [:]
    private var activeLeaseURLByLibrary: [String: URL] = [:]
    private var takeoverFloorMsByLibrary: [String: Int64] = [:]

    let deviceId: String
    let hostName: String
    let appVersion: String

    init(
        deviceId: String = ICloudPlatformService.currentDeviceId(),
        hostName: String = ICloudPlatformService.currentHostName(),
        appVersion: String = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.8.0"
    ) {
        self.deviceId = deviceId
        self.hostName = hostName
        self.appVersion = appVersion
    }

    private func canonicalLibraryKey(for libraryURL: URL) -> String {
        ImportPipelineController.canonicalNormalizedPath(libraryURL)
    }

    private func leasesDirectory(for libraryURL: URL) -> URL? {
        let std = libraryURL.standardizedFileURL
        // IRON LAW 3: ONLY write inside `.trovelib/attachments/sync-leases/`.
        // NEVER touch In-Place folders or Eagle `.library` bundles.
        guard std.pathExtension.lowercased() == "trovelib" else { return nil }
        return std
            .appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent("sync-leases", isDirectory: true)
    }

    /// Scans peer lease files without writing. Returns the freshest active (non-stale) peer lease
    /// that is strictly newer than our own lease / explicit takeover timestamp, if any.
    func checkPeerLease(libraryURL: URL) -> CloudSoftLeaseInfo? {
        guard let dir = leasesDirectory(for: libraryURL) else { return nil }
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path),
              let entries = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
              )
        else { return nil }

        let canonKey = canonicalLibraryKey(for: libraryURL)
        var ownFloorMs: Int64 = lock.withLock { takeoverFloorMsByLibrary[canonKey] ?? 0 }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        var peers: [CloudSoftLeaseInfo] = []
        for file in entries where file.pathExtension.lowercased() == "json" {
            guard ICloudPlatformService.isLocallyReadable(path: file.path),
                  let data = try? Data(contentsOf: file),
                  let info = try? JSONDecoder().decode(CloudSoftLeaseInfo.self, from: data)
            else { continue }
            if info.deviceId == deviceId {
                if !info.isStale(nowMs: nowMs), info.updatedAtMs > ownFloorMs {
                    ownFloorMs = info.updatedAtMs
                }
                continue
            }
            if info.isStale(nowMs: nowMs) { continue }
            peers.append(info)
        }

        var freshestPeer: CloudSoftLeaseInfo? = nil
        for info in peers {
            // Peer leases superseded by our own newer write or explicit takeover are ignored;
            // if a peer writes a *newer* lease later (`updatedAtMs > ownFloorMs`), we alert immediately.
            if ownFloorMs > 0 && info.updatedAtMs <= ownFloorMs {
                continue
            }
            if let cur = freshestPeer {
                if info.updatedAtMs > cur.updatedAtMs {
                    freshestPeer = info
                }
            } else {
                freshestPeer = info
            }
        }
        return freshestPeer
    }

    /// Checks peers first; if no active peer holds the lease, writes our own device lease on open.
    @discardableResult
    func acquireOnOpen(libraryURL: URL) -> CloudSoftLeaseInfo? {
        if let peer = checkPeerLease(libraryURL: libraryURL) {
            return peer
        }
        writeOwnLease(libraryURL: libraryURL, force: true, minUpdatedAtMs: nil)
        return nil
    }

    /// Throttled lease timestamp refresh called only when the user actually performs a write mutation.
    func noteLocalMutation(libraryURL: URL) {
        writeOwnLease(libraryURL: libraryURL, force: false, minUpdatedAtMs: nil)
    }

    /// Explicit takeover after user acknowledges peer Mac warning and triggers coordinated reload.
    /// Supersedes all currently-present peer leases (even under slight clock skew or same-ms tests)
    /// while still alerting if any peer writes a newer lease afterward.
    func forceTakeOver(libraryURL: URL) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        var maxPeerMs: Int64 = 0
        if let dir = leasesDirectory(for: libraryURL),
           let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
           )
        {
            for file in entries where file.pathExtension.lowercased() == "json" {
                guard ICloudPlatformService.isLocallyReadable(path: file.path),
                      let data = try? Data(contentsOf: file),
                      let info = try? JSONDecoder().decode(CloudSoftLeaseInfo.self, from: data),
                      info.deviceId != deviceId
                else { continue }
                if info.updatedAtMs > maxPeerMs {
                    maxPeerMs = info.updatedAtMs
                }
            }
        }
        let takeoverMs = max(nowMs, maxPeerMs + 1)
        let canonKey = canonicalLibraryKey(for: libraryURL)
        lock.withLock {
            takeoverFloorMsByLibrary[canonKey] = takeoverMs
        }
        writeOwnLease(libraryURL: libraryURL, force: true, minUpdatedAtMs: takeoverMs)
    }

    func release(libraryURL: URL) {
        let key = canonicalLibraryKey(for: libraryURL)
        let leaseURL: URL? = lock.withLock {
            lastWriteUptimeByLibrary.removeValue(forKey: key)
            lastWriteWallMsByLibrary.removeValue(forKey: key)
            takeoverFloorMsByLibrary.removeValue(forKey: key)
            return activeLeaseURLByLibrary.removeValue(forKey: key)
        } ?? leasesDirectory(for: libraryURL)?.appendingPathComponent("\(deviceId).json")

        if let leaseURL, FileManager.default.fileExists(atPath: leaseURL.path) {
            try? FileManager.default.removeItem(at: leaseURL)
        }
    }

    private func writeOwnLease(libraryURL: URL, force: Bool, minUpdatedAtMs: Int64?) {
        guard let dir = leasesDirectory(for: libraryURL) else { return }
        let key = canonicalLibraryKey(for: libraryURL)
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let throttleMs = Int64(Self.mutationThrottleSeconds * 1000.0)

        let gate: (shouldWrite: Bool, prevUptime: TimeInterval?, prevWallMs: Int64?) = lock.withLock {
            let prevUptime = lastWriteUptimeByLibrary[key]
            let prevWallMs = lastWriteWallMsByLibrary[key]
            let hasActiveLease = activeLeaseURLByLibrary[key] != nil
            if !force,
               hasActiveLease,
               let prevUptime,
               let prevWallMs,
               (nowUptime - prevUptime) < Self.mutationThrottleSeconds,
               (nowMs - prevWallMs) >= 0,
               (nowMs - prevWallMs) < throttleMs
            {
                return (false, prevUptime, prevWallMs)
            }
            lastWriteUptimeByLibrary[key] = nowUptime
            lastWriteWallMsByLibrary[key] = nowMs
            return (true, prevUptime, prevWallMs)
        }
        guard gate.shouldWrite else { return }

        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let leaseURL = dir.appendingPathComponent("\(deviceId).json")
        let effectiveTs = max(nowMs, minUpdatedAtMs ?? 0)
        let doc = CloudSoftLeaseInfo(
            deviceId: deviceId,
            hostName: hostName,
            appVersion: appVersion,
            pid: ProcessInfo.processInfo.processIdentifier,
            updatedAtMs: effectiveTs
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        do {
            let data = try enc.encode(doc)
            try data.write(to: leaseURL, options: .atomic)
            lock.withLock {
                activeLeaseURLByLibrary[key] = leaseURL
                lastWriteWallMsByLibrary[key] = effectiveTs
            }
        } catch {
            // Roll back throttle timestamps on write failure so the next mutation retries immediately.
            lock.withLock {
                if lastWriteUptimeByLibrary[key] == nowUptime {
                    if let prev = gate.prevUptime {
                        lastWriteUptimeByLibrary[key] = prev
                    } else {
                        lastWriteUptimeByLibrary.removeValue(forKey: key)
                    }
                }
                if lastWriteWallMsByLibrary[key] == nowMs {
                    if let prev = gate.prevWallMs {
                        lastWriteWallMsByLibrary[key] = prev
                    } else {
                        lastWriteWallMsByLibrary.removeValue(forKey: key)
                    }
                }
            }
        }
    }
}

// MARK: - Guided 3-Step Atomic Local <-> iCloud Drive Library Migrator

@MainActor
final class ICloudLibraryMigrator: ObservableObject {
    @Published var phase: CloudMigrationPhase = .idle
    @Published var progress: Double = 0.0
    @Published var detailText: String = ""

    private var activeTask: Task<Result<URL, ICloudPlatformError>, Never>?
    private var schedulerTaskId: String {
        "cloud.migrate.\(ObjectIdentifier(self).hashValue)"
    }

    func finishMigrationSchedulerTask() {
        TroveBackgroundScheduler.shared.finishTask(id: schedulerTaskId)
    }

    func cancel() {
        activeTask?.cancel()
        activeTask = nil
        if phase.isActive {
            phase = .cancelled
            progress = 0
            detailText = TroveL10n.t("icloud.svc.s2.migrate.phase.cancelled", fallback: "已取消迁移")
        }
        TroveBackgroundScheduler.shared.finishTask(id: schedulerTaskId)
    }

    private nonisolated static func computeDirectoryTotalBytes(_ root: URL) -> Int64 {
        let fm = FileManager.default
        var neededBytes: Int64 = 0
        if let en = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            for case let u as URL in en {
                if let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                   v.isRegularFile == true
                {
                    neededBytes += Int64(v.fileSize ?? 0)
                }
            }
        }
        return neededBytes
    }

    private nonisolated static func collectMigratableFiles(
        from srcStd: URL,
        creatingDirsIn stagingDestURL: URL
    ) -> [(src: URL, rel: String)] {
        let fm = FileManager.default
        var filesToCopy: [(src: URL, rel: String)] = []
        if let en = fm.enumerator(
            at: srcStd,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey]
        ) {
            let prefixLen = srcStd.path.hasSuffix("/") ? srcStd.path.count : (srcStd.path.count + 1)
            for case let u as URL in en {
                let stdU = u.standardizedFileURL
                let rel = String(stdU.path.dropFirst(prefixLen))
                let low = rel.lowercased()
                if low == "catalog.sqlite-wal"
                    || low == "catalog.sqlite-shm"
                    || low == "catalog.sqlite-journal"
                    || low.hasPrefix("attachments/sync-leases/")
                    || low == "attachments/sync-leases"
                {
                    continue
                }
                let vals = try? stdU.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                if vals?.isDirectory == true {
                    let dstDir = stagingDestURL.appendingPathComponent(rel, isDirectory: true)
                    try? fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
                } else if vals?.isRegularFile == true {
                    filesToCopy.append((stdU, rel))
                }
            }
        }
        return filesToCopy
    }

    func migrateManagedLibrary(
        sourceURL: URL,
        destinationParentURL: URL,
        targetIsICloud: Bool,
        keepSourceBackup: Bool,
        expectedItemCount: Int,
        stateDir: String,
        onOpenUI: (@MainActor () -> Void)? = nil,
        beforeCopyPrepare: @escaping @MainActor () async -> Bool,
        onAbortRestoreSource: @escaping @MainActor () async -> Void
    ) async -> Result<URL, ICloudPlatformError> {
        let srcStd = sourceURL.standardizedFileURL
        let dstParent = destinationParentURL.standardizedFileURL
        let libDirName = srcStd.lastPathComponent
        let finalDestURL = dstParent.appendingPathComponent(libDirName, isDirectory: true).standardizedFileURL
        let stagingDestURL = dstParent.appendingPathComponent(".\(libDirName).migrating", isDirectory: true).standardizedFileURL

        phase = .preflight
        progress = 0.05
        detailText = TroveL10n.t("icloud.svc.s2.migrate.detail.preflight", fallback: "检查目录边界、冲突状态与可用空间…")
        let taskId = schedulerTaskId
        TroveBackgroundScheduler.shared.registerTask(
            id: taskId,
            kind: .cloudMigrate,
            title: TroveL10n.t("task.cloud_migrate", fallback: "iCloud 资源库迁移"),
            detail: detailText,
            total: 100,
            canCancel: true,
            onOpenUI: onOpenUI
        ) { [weak self] in
            self?.cancel()
        }

        guard srcStd.pathExtension.lowercased() == "trovelib" else {
            let err = ICloudPlatformError.migrationFailed(
                TroveL10n.t("icloud.svc.s2.migrate.err.native_only", fallback: "仅原生 .trovelib 资源库支持一键迁移（Eagle 库请先转换为 .trovelib）")
            )
            phase = .failed(err.localizedDescription)
            TroveBackgroundScheduler.shared.finishTask(id: taskId)
            return .failure(err)
        }
        guard srcStd.path != finalDestURL.path else {
            let err = ICloudPlatformError.migrationFailed(
                TroveL10n.t("icloud.svc.s2.migrate.err.same_path", fallback: "源路径与目标路径相同")
            )
            phase = .failed(err.localizedDescription)
            TroveBackgroundScheduler.shared.finishTask(id: taskId)
            return .failure(err)
        }
        if finalDestURL.path.hasPrefix(srcStd.path + "/") || srcStd.path.hasPrefix(finalDestURL.path + "/") {
            let err = ICloudPlatformError.migrationFailed(
                TroveL10n.t("icloud.svc.s2.migrate.err.nested_path", fallback: "目标位置不能位于源资源库内部或祖先目录")
            )
            phase = .failed(err.localizedDescription)
            TroveBackgroundScheduler.shared.finishTask(id: taskId)
            return .failure(err)
        }

        // Preflight disk size & destination availability off-main
        let preflightErr: ICloudPlatformError? = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            if !fm.fileExists(atPath: dstParent.path) {
                do {
                    try fm.createDirectory(at: dstParent, withIntermediateDirectories: true)
                } catch {
                    return .migrationFailed(
                        TroveL10n.f("icloud.svc.s2.migrate.err.create_dest_dir", fallback: "无法创建目标目录：%@", error.localizedDescription)
                    )
                }
            }
            if fm.fileExists(atPath: finalDestURL.path) {
                return .migrationFailed(
                    TroveL10n.f("icloud.svc.s2.migrate.err.dest_exists", fallback: "目标位置已存在同名资源库「%@」", libDirName)
                )
            }
            // Compute source size (excluding volatile wal/shm/leases)
            let neededBytes = Self.computeDirectoryTotalBytes(srcStd)
            if let capVals = try? dstParent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
               let avail = capVals.volumeAvailableCapacityForImportantUsage,
               avail > 0 && neededBytes > 0 && avail < (neededBytes + 64 * 1024 * 1024)
            {
                return .migrationFailed(
                    TroveL10n.f(
                        "icloud.svc.s2.migrate.err.insufficient_space",
                        fallback: "目标磁盘可用空间不足（需要约 %@，可用 %@）",
                        TroveFormat.formatStorageBytes(neededBytes),
                        TroveFormat.formatStorageBytes(avail)
                    )
                )
            }
            return nil
        }.value

        if let preflightErr {
            phase = .failed(preflightErr.localizedDescription)
            TroveBackgroundScheduler.shared.finishTask(id: taskId)
            return .failure(preflightErr)
        }

        // Step 2: Checkpoint + Sync-Safe + Suspend SQLite handle
        phase = .checkpointing
        progress = 0.12
        detailText = targetIsICloud
            ? TroveL10n.t("icloud.svc.s2.migrate.detail.checkpoint_icloud", fallback: "开启云同步安全模式并刷新 SQLite 检查点…")
            : TroveL10n.t("icloud.svc.s2.migrate.detail.checkpoint_local", fallback: "刷新 SQLite 检查点并暂停数据库句柄…")
        TroveBackgroundScheduler.shared.updateTask(
            id: taskId,
            detail: detailText,
            processed: 12,
            total: 100,
            progress: 0.12
        )
        let prepared = await beforeCopyPrepare()
        guard prepared else {
            let err = ICloudPlatformError.migrationFailed(
                TroveL10n.t("icloud.svc.s2.migrate.err.prepare_failed", fallback: "无法安全刷新并挂起源资源库数据库")
            )
            phase = .failed(err.localizedDescription)
            TroveBackgroundScheduler.shared.finishTask(id: taskId)
            return .failure(err)
        }

        // Step 3: Atomic copy into staging `.trovelib.migrating` + SQLite probe verification + coordinated move
        let copyTask = Task<Result<URL, ICloudPlatformError>, Never> { @MainActor [weak self] in
            let copyWorker = Task.detached(priority: .userInitiated) { () -> Result<URL, ICloudPlatformError> in
                let fm = FileManager.default
                if Task.isCancelled {
                    return .failure(.migrationFailed(TroveL10n.t("icloud.svc.s2.migrate.err.user_cancelled", fallback: "用户取消迁移")))
                }
                if fm.fileExists(atPath: stagingDestURL.path) {
                    try? fm.removeItem(at: stagingDestURL)
                }
                do {
                    try fm.createDirectory(at: stagingDestURL, withIntermediateDirectories: true)
                } catch {
                    return .failure(.migrationFailed(
                        TroveL10n.f("icloud.svc.s2.migrate.err.create_staging_dir", fallback: "无法创建暂存目录：%@", error.localizedDescription)
                    ))
                }

                // Enumerate files to copy (skip transient WAL/SHM & ephemeral sync-leases)
                let filesToCopy = Self.collectMigratableFiles(from: srcStd, creatingDirsIn: stagingDestURL)

                let totalFiles = max(1, filesToCopy.count)
                for (index, item) in filesToCopy.enumerated() {
                    if Task.isCancelled {
                        try? fm.removeItem(at: stagingDestURL)
                        return .failure(.migrationFailed(TroveL10n.t("icloud.svc.s2.migrate.err.user_cancelled", fallback: "用户取消迁移")))
                    }
                    let dstFile = stagingDestURL.appendingPathComponent(item.rel)
                    let dstDir = dstFile.deletingLastPathComponent()
                    if !fm.fileExists(atPath: dstDir.path) {
                        try? fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
                    }
                    do {
                        // Coordinate read on source in case source is already in iCloud Drive.
                        var coordErr: NSError?
                        var cpErr: Error?
                        let coord = NSFileCoordinator(filePresenter: nil)
                        coord.coordinate(readingItemAt: item.src, options: [], error: &coordErr) { readable in
                            do {
                                try fm.copyItem(at: readable, to: dstFile)
                            } catch {
                                cpErr = error
                            }
                        }
                        if let cpErr { throw cpErr }
                        if let coordErr { throw coordErr }
                    } catch {
                        try? fm.removeItem(at: stagingDestURL)
                        return .failure(.migrationFailed(
                            TroveL10n.f("icloud.svc.s2.migrate.err.copy_file_failed", fallback: "复制 %@ 失败：%@", item.src.lastPathComponent, error.localizedDescription)
                        ))
                    }

                    if index == 0 || (index & 7) == 0 || index + 1 == totalFiles {
                        if Task.isCancelled {
                            try? fm.removeItem(at: stagingDestURL)
                            return .failure(.migrationFailed(TroveL10n.t("icloud.svc.s2.migrate.err.user_cancelled", fallback: "用户取消迁移")))
                        }
                        let frac = Double(index + 1) / Double(totalFiles)
                        let detail = TroveL10n.f(
                            "icloud.svc.s2.migrate.detail.copying_file",
                            fallback: "正在复制 %lld / %lld · %@",
                            index + 1,
                            totalFiles,
                            item.src.lastPathComponent
                        )
                        await MainActor.run { [weak self] in
                            guard let self, !Task.isCancelled, self.phase != .cancelled else { return }
                            self.phase = .copying(fraction: frac, detail: detail)
                            self.progress = self.phase.fraction
                            self.detailText = detail
                            TroveBackgroundScheduler.shared.updateTask(
                                id: taskId,
                                detail: detail,
                                processed: Int((self.progress * 100).rounded()),
                                total: 100,
                                progress: self.progress
                            )
                        }
                    }
                }

                if Task.isCancelled {
                    try? fm.removeItem(at: stagingDestURL)
                    return .failure(.migrationFailed(TroveL10n.t("icloud.svc.s2.migrate.err.user_cancelled", fallback: "用户取消迁移")))
                }

                await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled, self.phase != .cancelled else { return }
                    self.phase = .verifying
                    self.progress = 0.90
                    self.detailText = TroveL10n.t("icloud.svc.s2.migrate.detail.verifying", fallback: "正在校验目标资源库 SQLite 与清单完整性…")
                    TroveBackgroundScheduler.shared.updateTask(
                        id: taskId,
                        detail: self.detailText,
                        processed: 90,
                        total: 100,
                        progress: 0.90
                    )
                }

                // Probe staged `.trovelib` via Rust to verify schema & itemCount integrity
                guard let probe = TroveLibraryHandle.probeLibrary(path: stagingDestURL.path, stateDir: stateDir),
                      probe.kind == .troveManaged
                else {
                    try? fm.removeItem(at: stagingDestURL)
                    return .failure(.migrationFailed(
                        TroveL10n.t("icloud.svc.s2.migrate.err.verify_failed", fallback: "目标资源库完整性校验失败（probe 未识别为有效 .trovelib）")
                    ))
                }
                if let probedCount = probe.itemCount, expectedItemCount > 0, probedCount < expectedItemCount {
                    try? fm.removeItem(at: stagingDestURL)
                    return .failure(.migrationFailed(
                        TroveL10n.f("icloud.svc.s2.migrate.err.item_count_mismatch", fallback: "目标条目数不一致（期望 %lld，实际 %lld），已中止迁移", expectedItemCount, probedCount)
                    ))
                }

                if Task.isCancelled {
                    try? fm.removeItem(at: stagingDestURL)
                    return .failure(.migrationFailed(TroveL10n.t("icloud.svc.s2.migrate.err.user_cancelled", fallback: "用户取消迁移")))
                }

                // Atomic coordinated rename into final destination
                var moveCoordErr: NSError?
                var moveErr: Error?
                let coordinator = NSFileCoordinator(filePresenter: nil)
                coordinator.coordinate(writingItemAt: finalDestURL, options: .forReplacing, error: &moveCoordErr) { dest in
                    do {
                        try fm.moveItem(at: stagingDestURL, to: dest)
                    } catch {
                        moveErr = error
                    }
                }
                if let moveErr {
                    try? fm.removeItem(at: stagingDestURL)
                    return .failure(.migrationFailed(
                        TroveL10n.f("icloud.svc.s2.migrate.err.commit_failed", fallback: "提交目标路径失败：%@", moveErr.localizedDescription)
                    ))
                }
                if let moveCoordErr {
                    try? fm.removeItem(at: stagingDestURL)
                    return .failure(.migrationFailed(
                        TroveL10n.f("icloud.svc.s2.migrate.err.coord_commit_failed", fallback: "文件协调提交失败：%@", moveCoordErr.localizedDescription)
                    ))
                }

                if !keepSourceBackup {
                    var trashedURL: NSURL?
                    try? fm.trashItem(at: srcStd, resultingItemURL: &trashedURL)
                }

                return .success(finalDestURL)
            }

            let outcome = await withTaskCancellationHandler {
                await copyWorker.value
            } onCancel: {
                copyWorker.cancel()
            }

            guard let self else { return outcome }
            switch outcome {
            case .success:
                // Stay in `.switching` (still active!) until `AppState.migrateActiveLibrary`
                // finishes reopening the migrated library and transitions to `.completed`.
                self.phase = .switching
                self.progress = 0.96
                self.detailText = TroveL10n.t("icloud.svc.s2.migrate.detail.switching", fallback: "正在切换至新位置并保持索引与缩略图缓存绑定…")
                TroveBackgroundScheduler.shared.updateTask(
                    id: taskId,
                    detail: self.detailText,
                    processed: 96,
                    total: 100,
                    progress: 0.96
                )
            case .failure(let err):
                await onAbortRestoreSource()
                if Task.isCancelled || self.phase == .cancelled {
                    self.phase = .cancelled
                } else {
                    self.phase = .failed(err.localizedDescription)
                }
                self.progress = 0
                self.detailText = err.localizedDescription
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            return outcome
        }

        activeTask = copyTask
        let result = await copyTask.value
        activeTask = nil
        return result
    }
}
