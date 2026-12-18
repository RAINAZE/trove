import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

// MARK: - Transfer Models

struct ApplePhotosScannedAlbum: Sendable {
    let id: String
    let parentId: String?
    let name: String
    let fsRelDir: String
    let icon: String
    let sortOrder: Int
}

struct ApplePhotosScannedAsset: Sendable {
    let id: String
    let localId: String
    let name: String
    let ext: String
    let mime: String?
    let width: Double
    let height: Double
    let sizeBytes: Int64
    let durationSec: Double?
    let btimeMs: Int64
    let mtimeMs: Int64
    let takenAtMs: Int64?
    let gpsLat: Double?
    let gpsLon: Double?
    let isFavorite: Bool
    let isCloudOnly: Bool
    let hasAdjustments: Bool
    let isLivePhoto: Bool
    let isHdr: Bool
    let isRaw: Bool
    let isVideo: Bool
    let isTimelapse: Bool
    let isSpatial: Bool
    let originalFilename: String?
    let uti: String?
    let subtypes: [String]
    let albumIds: [String]

    func toJSONDict() -> [String: Any] {
        var d: [String: Any] = [
            "id": id,
            "localId": localId,
            "name": name,
            "ext": ext,
            "width": width,
            "height": height,
            "sizeBytes": sizeBytes,
            "btimeMs": btimeMs,
            "mtimeMs": mtimeMs,
            "isFavorite": isFavorite,
            "isCloudOnly": isCloudOnly,
            "hasAdjustments": hasAdjustments,
            "isLivePhoto": isLivePhoto,
            "isHdr": isHdr,
            "isRaw": isRaw,
            "isVideo": isVideo,
            "isTimelapse": isTimelapse,
            "isSpatial": isSpatial,
            "subtypes": subtypes,
            "albumIds": albumIds,
        ]
        if let mime, !mime.isEmpty { d["mime"] = mime }
        if let durationSec, durationSec > 0 { d["durationSec"] = durationSec }
        if let takenAtMs { d["takenAtMs"] = takenAtMs }
        if let gpsLat, let gpsLon {
            d["gpsLat"] = gpsLat
            d["gpsLon"] = gpsLon
        }
        if let originalFilename, !originalFilename.isEmpty { d["originalFilename"] = originalFilename }
        if let uti, !uti.isEmpty { d["uti"] = uti }
        return d
    }
}

struct ApplePhotosScanSnapshot: Sendable {
    let albums: [ApplePhotosScannedAlbum]
    let assets: [ApplePhotosScannedAsset]
    let summary: ApplePhotosLibrarySnapshotSummary
    let changeTokenBase64: String?
}

struct ApplePhotosAlbumsSnapshot: Sendable {
    let albums: [ApplePhotosScannedAlbum]
    let assetToAlbums: [String: [String]]
    let albumToAssetLocalIds: [String: Set<String>]
    let userAlbumCount: Int
}

struct ApplePhotosIncrementalDelta: Sendable {
    let latestTokenBase64: String
    let insertedOrUpdatedAssetLocalIds: Set<String>
    let deletedAssetLocalIds: Set<String>
    let changedAlbumCollectionLocalIds: Set<String>
    let albumsChanged: Bool
}

enum ApplePhotosPersistentChangeProbe: Sendable {
    case unchanged(latestTokenBase64: String)
    case delta(ApplePhotosIncrementalDelta)
    case needsFullSync(reason: String)
}

struct ApplePhotosImageDecodeResult: @unchecked Sendable {
    let image: CGImage?
    let isDegraded: Bool
    let isInCloud: Bool
    let hasAdjustments: Bool
}

struct ApplePhotosVideoLoadResult: @unchecked Sendable {
    let avAsset: AVAsset?
    let isInCloud: Bool
    let errorMessage: String?
}

enum ApplePhotosMaterializeError: LocalizedError, Sendable {
    case unauthorized
    case assetNotFound(String)
    case cloudOnlyDownloadDisabled(String)
    case noExportableResource(String)
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .unauthorized:
            return TroveL10n.t("apple_photos.err.unauthorized", fallback: "尚未获得系统「照片」访问权限")
        case .assetNotFound:
            return TroveL10n.t("apple_photos.err.not_found", fallback: "在系统「照片」中找不到该资源")
        case .cloudOnlyDownloadDisabled:
            return TroveL10n.t("apple_photos.err.cloud_only", fallback: "原片仅在 iCloud 云端，已按策略跳过下载")
        case .noExportableResource:
            return TroveL10n.t("apple_photos.err.no_resource", fallback: "该照片缺少可读取的媒体资源")
        case .exportFailed(let msg):
            return msg
        }
    }
}

// MARK: - Thread-Safe Read-Only PhotoKit Bridge

/// Pure Apple `Photos.framework` read-only bridge.
///
/// Architectural guarantees:
/// - **Strictly read-only**: NEVER calls `PHPhotoLibrary.shared().performChanges` or deletes/modifies
///   any photo, album, or file inside `~/Pictures/Photos Library.photoslibrary`.
/// - **Zero background iCloud download storms**: every wall decode, thumbnail bake, AI pass, video
///   filmstrip, and catalog scan unconditionally sets `isNetworkAccessAllowed = false`.
/// - **Explicit hydration only**: `allowNetwork: true` is ONLY passed when the user triggers
///   on-demand hydration in Lightbox, Export, or Phase 2 Selective Import.
final class ApplePhotosBridge: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    static let shared = ApplePhotosBridge()

    private let imageManager = PHCachingImageManager()
    private let assetCacheLock = NSLock()
    private var assetCache = BoundedLRUCache<String, PHAsset>(maxCount: 4096)

    private let observerLock = NSLock()
    private var isRegisteredObserver = false
    private var changeListeners: [UUID: @Sendable () -> Void] = [:]
    private var debounceWork: DispatchWorkItem?
    private let observerQueue = DispatchQueue(label: "com.trove.apple-photos.observer", qos: .utility)

    private let authLock = NSLock()
    private var cachedAuthState: ApplePhotosAuthState?
    private var cachedAuthTimestamp: CFAbsoluteTime = 0
    private static let authCacheTTLSeconds: CFAbsoluteTime = 1.5

    private override init() {
        super.init()
        imageManager.allowsCachingHighQualityImages = false
    }

    // MARK: - Authorization

    func currentAuthState(forceRefresh: Bool = false) -> ApplePhotosAuthState {
        let now = CFAbsoluteTimeGetCurrent()
        if !forceRefresh {
            authLock.lock()
            if let cached = cachedAuthState, (now - cachedAuthTimestamp) < Self.authCacheTTLSeconds {
                authLock.unlock()
                return cached
            }
            authLock.unlock()
        }
        let fresh = Self.mapAuth(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        authLock.lock()
        cachedAuthState = fresh
        cachedAuthTimestamp = now
        authLock.unlock()
        if fresh.canReadLibrary {
            ensureChangeObserverRegisteredIfAuthorized(knownAuthorized: true)
        }
        return fresh
    }

    func requestReadOnlyAuthorization() async -> ApplePhotosAuthState {
        let cur = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let resolved: ApplePhotosAuthState
        if cur != .notDetermined {
            resolved = Self.mapAuth(cur)
        } else {
            let next = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            resolved = Self.mapAuth(next)
        }
        authLock.withLock {
            cachedAuthState = resolved
            cachedAuthTimestamp = CFAbsoluteTimeGetCurrent()
        }
        if resolved.canReadLibrary {
            ensureChangeObserverRegisteredIfAuthorized(knownAuthorized: true)
        }
        return resolved
    }

    /// Registers `PHPhotoLibrary` change observer if listeners were attached prior to authorization.
    func ensureChangeObserverRegisteredIfAuthorized(knownAuthorized: Bool = false) {
        let authorized = knownAuthorized || currentAuthState().canReadLibrary
        guard authorized else { return }
        observerLock.lock()
        let shouldRegister = !isRegisteredObserver && !changeListeners.isEmpty
        if shouldRegister {
            isRegisteredObserver = true
        }
        observerLock.unlock()
        if shouldRegister {
            PHPhotoLibrary.shared().register(self)
        }
    }

    private static func mapAuth(_ status: PHAuthorizationStatus) -> ApplePhotosAuthState {
        switch status {
        case .notDetermined: return .notDetermined
        case .authorized: return .authorized
        case .limited: return .limited
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .denied
        }
    }

    /// Open System Settings directly to Privacy & Security → Photos.
    @MainActor
    func openPhotosPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Launch or focus macOS Photos.app (read-only reveal fallback for `apple-photos://` assets).
    @MainActor
    func openApplePhotosApp() {
        let photosURL = URL(fileURLWithPath: "/System/Applications/Photos.app")
        if FileManager.default.fileExists(atPath: photosURL.path) {
            NSWorkspace.shared.openApplication(at: photosURL, configuration: NSWorkspace.OpenConfiguration())
        } else if let url = URL(string: "photos://") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Change Observation (Debounced Incremental Sync)

    @discardableResult
    func addLibraryChangeListener(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let token = UUID()
        let canRead = currentAuthState().canReadLibrary
        observerLock.lock()
        changeListeners[token] = handler
        let shouldRegister = !isRegisteredObserver && canRead
        if shouldRegister {
            isRegisteredObserver = true
        }
        observerLock.unlock()
        if shouldRegister {
            PHPhotoLibrary.shared().register(self)
        }
        return token
    }

    func removeLibraryChangeListener(_ token: UUID) {
        observerLock.lock()
        changeListeners.removeValue(forKey: token)
        let shouldUnregister = changeListeners.isEmpty && isRegisteredObserver
        if shouldUnregister {
            isRegisteredObserver = false
            debounceWork?.cancel()
            debounceWork = nil
        }
        observerLock.unlock()
        if shouldUnregister {
            PHPhotoLibrary.shared().unregisterChangeObserver(self)
        }
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        observerLock.lock()
        // Drop cached PHAssets so modified/edited assets fetch fresh metadata on next decode.
        assetCacheLock.lock()
        assetCache.removeAll()
        assetCacheLock.unlock()

        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.observerLock.lock()
            let listeners = Array(self.changeListeners.values)
            self.observerLock.unlock()
            for cb in listeners {
                cb()
            }
        }
        debounceWork = work
        observerLock.unlock()
        observerQueue.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    // MARK: - Persistent Change Token & Incremental Delta Probing (macOS 13+ / 15+)

    static func encodePersistentChangeToken(_ token: PHPersistentChangeToken) -> String? {
        guard let data = try? NSKeyedArchiver.archivedData(
            withRootObject: token,
            requiringSecureCoding: true
        ) else { return nil }
        return data.base64EncodedString()
    }

    static func decodePersistentChangeToken(base64: String) -> PHPersistentChangeToken? {
        let trimmed = base64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = Data(base64Encoded: trimmed) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(
            ofClass: PHPersistentChangeToken.self,
            from: data
        )
    }

    func currentPersistentChangeTokenBase64() -> String? {
        guard currentAuthState().canReadLibrary else { return nil }
        return Self.encodePersistentChangeToken(PHPhotoLibrary.shared().currentChangeToken)
    }

    /// Probes PhotoKit persistent change history since `sinceTokenBase64` with zero `PHAssetResource` scans.
    /// Returns `.unchanged` in <1–5ms when nothing changed, `.delta` when incremental sync can run,
    /// or `.needsFullSync` when the token is missing/expired.
    func probePersistentChanges(sinceTokenBase64: String?) -> ApplePhotosPersistentChangeProbe {
        guard currentAuthState().canReadLibrary else {
            return .needsFullSync(reason: "unauthorized")
        }
        guard let savedBase64 = sinceTokenBase64,
              let savedToken = Self.decodePersistentChangeToken(base64: savedBase64)
        else {
            return .needsFullSync(reason: "missing_or_invalid_token")
        }

        let currentToken = PHPhotoLibrary.shared().currentChangeToken
        if savedToken.isEqual(currentToken) {
            return .unchanged(latestTokenBase64: savedBase64)
        }

        let fetchResult: PHPersistentChangeFetchResult
        do {
            fetchResult = try PHPhotoLibrary.shared().fetchPersistentChanges(since: savedToken)
        } catch {
            return .needsFullSync(reason: "token_expired:\(error.localizedDescription)")
        }

        var latestToken = currentToken
        var insertedOrUpdated = Set<String>()
        var deleted = Set<String>()
        var changedCollections = Set<String>()
        var albumsChanged = false

        for change in fetchResult {
            latestToken = change.changeToken
            if let assetDetails = try? change.changeDetails(for: .asset) {
                for lid in assetDetails.insertedLocalIdentifiers {
                    deleted.remove(lid)
                    insertedOrUpdated.insert(lid)
                }
                for lid in assetDetails.updatedLocalIdentifiers {
                    if !deleted.contains(lid) {
                        insertedOrUpdated.insert(lid)
                    }
                }
                for lid in assetDetails.deletedLocalIdentifiers {
                    insertedOrUpdated.remove(lid)
                    deleted.insert(lid)
                }
            }
            if let colDetails = try? change.changeDetails(for: .assetCollection) {
                if !colDetails.insertedLocalIdentifiers.isEmpty
                    || !colDetails.updatedLocalIdentifiers.isEmpty
                    || !colDetails.deletedLocalIdentifiers.isEmpty
                {
                    albumsChanged = true
                    changedCollections.formUnion(colDetails.insertedLocalIdentifiers)
                    changedCollections.formUnion(colDetails.updatedLocalIdentifiers)
                }
            }
            if let listDetails = try? change.changeDetails(for: .collectionList) {
                if !listDetails.insertedLocalIdentifiers.isEmpty
                    || !listDetails.updatedLocalIdentifiers.isEmpty
                    || !listDetails.deletedLocalIdentifiers.isEmpty
                {
                    albumsChanged = true
                }
            }
        }

        let latestBase64 = Self.encodePersistentChangeToken(latestToken) ?? savedBase64
        if insertedOrUpdated.isEmpty && deleted.isEmpty && !albumsChanged {
            return .unchanged(latestTokenBase64: latestBase64)
        }
        return .delta(ApplePhotosIncrementalDelta(
            latestTokenBase64: latestBase64,
            insertedOrUpdatedAssetLocalIds: insertedOrUpdated,
            deletedAssetLocalIds: deleted,
            changedAlbumCollectionLocalIds: changedCollections,
            albumsChanged: albumsChanged
        ))
    }

    // MARK: - Asset Lookup

    func fetchPHAsset(localIdentifier: String) -> PHAsset? {
        guard !localIdentifier.isEmpty, currentAuthState().canReadLibrary else { return nil }
        assetCacheLock.lock()
        if let cached = assetCache.get(localIdentifier) {
            assetCacheLock.unlock()
            return cached
        }
        assetCacheLock.unlock()

        let result = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = result.firstObject else { return nil }

        assetCacheLock.lock()
        assetCache.set(localIdentifier, value: asset)
        assetCacheLock.unlock()
        return asset
    }

    /// Safe KVC probe for PhotoKit's `PHAssetResource.locallyAvailable` property whose Obj-C getter is `isLocallyAvailable`.
    private static func isResourceLocallyAvailable(_ resource: PHAssetResource) -> Bool? {
        let getterSel = NSSelectorFromString("isLocallyAvailable")
        let rawSel = NSSelectorFromString("locallyAvailable")
        guard resource.responds(to: getterSel) || resource.responds(to: rawSel) else {
            return nil
        }
        return (resource.value(forKey: "locallyAvailable") as? NSNumber)?.boolValue
    }

    /// Inspect `PHAssetResource` list for an asset with ZERO network access.
    private static func inspectResources(for asset: PHAsset) -> (
        originalFilename: String?,
        uti: String?,
        sizeBytes: Int64,
        isCloudOnly: Bool,
        hasAdjustments: Bool,
        isRaw: Bool
    ) {
        let resources = PHAssetResource.assetResources(for: asset)
        guard !resources.isEmpty else {
            return (nil, nil, 0, false, false, false)
        }

        let hasAdj = resources.contains {
            $0.type == .adjustmentData
                || $0.type == .fullSizePhoto
                || $0.type == .fullSizeVideo
                || $0.type == .fullSizePairedVideo
        }

        let isRaw = resources.contains { r in
            r.type == .alternatePhoto
                || Self.isRawUTI(r.uniformTypeIdentifier)
                || MediaImageDecoder.isRAWExt(URL(fileURLWithPath: r.originalFilename).pathExtension.lowercased())
        }

        // Choose the primary user-visible resource (prefer edited fullSize if present, else original photo/video).
        let primary: PHAssetResource? = {
            if asset.mediaType == .video {
                return resources.first(where: { $0.type == .fullSizeVideo })
                    ?? resources.first(where: { $0.type == .video })
                    ?? resources.first
            }
            return resources.first(where: { $0.type == .fullSizePhoto })
                ?? resources.first(where: { $0.type == .photo })
                ?? resources.first(where: { $0.type == .alternatePhoto })
                ?? resources.first
        }()

        let origPrimary: PHAssetResource? = {
            if asset.mediaType == .video {
                return resources.first(where: { $0.type == .video }) ?? primary
            }
            return resources.first(where: { $0.type == .photo })
                ?? resources.first(where: { $0.type == .alternatePhoto })
                ?? primary
        }()

        let displayFilename = origPrimary?.originalFilename ?? primary?.originalFilename
        let uti = primary?.uniformTypeIdentifier ?? origPrimary?.uniformTypeIdentifier

        let sizeSel = NSSelectorFromString("fileSize")

        var totalBytes: Int64 = 0
        var primaryLocallyAvailable = true

        if let p = primary {
            if p.responds(to: sizeSel), let num = p.value(forKey: "fileSize") as? NSNumber {
                totalBytes = num.int64Value
            }
            if let local = Self.isResourceLocallyAvailable(p) {
                primaryLocallyAvailable = local
            }
        }
        if totalBytes <= 0, let op = origPrimary, op !== primary {
            if op.responds(to: sizeSel), let num = op.value(forKey: "fileSize") as? NSNumber {
                totalBytes = num.int64Value
            }
        }
        // If edited fullSizePhoto isn't locally cached, check whether the unadjusted photo is also missing.
        if !primaryLocallyAvailable, let op = origPrimary, op !== primary,
           Self.isResourceLocallyAvailable(op) == true
        {
            // Unadjusted original is local, only edited render is in cloud -> still treat full render as cloud-only.
            primaryLocallyAvailable = false
        }

        return (displayFilename, uti, max(0, totalBytes), !primaryLocallyAvailable, hasAdj, isRaw)
    }

    private static func isRawUTI(_ uti: String) -> Bool {
        guard let t = UTType(uti) else { return false }
        return t.conforms(to: .rawImage)
    }

    private static func preferredExtension(filename: String?, uti: String?, isVideo: Bool) -> (stem: String, ext: String, mime: String?) {
        var (stem, ext) = ApplePhotosURI.splitFilename(filename, fallbackIsVideo: isVideo)
        var mime: String? = nil
        if let uti, let ut = UTType(uti) {
            mime = ut.preferredMIMEType
            if ext.isEmpty, let pref = ut.preferredFilenameExtension?.lowercased(), !pref.isEmpty {
                ext = pref
            }
        }
        if stem.isEmpty {
            stem = isVideo ? "Video" : "Photo"
        }
        return (stem, ext, mime)
    }

    // MARK: - Zero-Download Full Library Metadata Scan

    /// Lightweight summary for the Setup Wizard (fast metadata-only scan, zero network I/O).
    func quickPreflightSummary() -> ApplePhotosLibrarySnapshotSummary? {
        guard currentAuthState().canReadLibrary else { return nil }
        let fetchOpts = PHFetchOptions()
        fetchOpts.includeHiddenAssets = false
        let allAssets = PHAsset.fetchAssets(with: fetchOpts)

        var total = 0
        var photos = 0
        var videos = 0
        var live = 0
        var localCount = 0
        var cloudCount = 0
        var adjCount = 0
        var localBytes: Int64 = 0
        var cloudBytes: Int64 = 0

        allAssets.enumerateObjects { asset, _, _ in
            guard asset.mediaType == .image || asset.mediaType == .video else { return }
            total += 1
            if asset.mediaType == .video {
                videos += 1
            } else {
                photos += 1
                if asset.mediaSubtypes.contains(.photoLive) { live += 1 }
            }
            let info = Self.inspectResources(for: asset)
            if info.hasAdjustments { adjCount += 1 }
            if info.isCloudOnly {
                cloudCount += 1
                cloudBytes += info.sizeBytes
            } else {
                localCount += 1
                localBytes += info.sizeBytes
            }
        }

        let userAlbums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        return ApplePhotosLibrarySnapshotSummary(
            totalAssets: total,
            photoCount: photos,
            videoCount: videos,
            livePhotoCount: live,
            localCount: localCount,
            cloudOnlyCount: cloudCount,
            adjustedCount: adjCount,
            albumCount: userAlbums.count,
            localBytes: localBytes,
            cloudOnlyBytes: cloudBytes
        )
    }

    /// List selectable albums (smart + user albums) for Phase 2 Selective Album Import Sheet.
    func listSelectableAlbums() -> [ApplePhotosAlbumSummary] {
        guard currentAuthState().canReadLibrary else { return [] }
        var out: [ApplePhotosAlbumSummary] = []

        let smartSpecs: [(PHAssetCollectionSubtype, String, String)] = [
            (.smartAlbumFavorites, TroveL10n.t("apple_photos.album.favorites", fallback: "个人收藏"), "heart.fill"),
            (.smartAlbumUserLibrary, TroveL10n.t("apple_photos.album.all_photos", fallback: "全部照片"), "photo.on.rectangle.angled"),
            (.smartAlbumLivePhotos, TroveL10n.t("apple_photos.album.live_photos", fallback: "实况照片"), "livephoto"),
            (.smartAlbumVideos, TroveL10n.t("apple_photos.album.videos", fallback: "视频"), "video.fill"),
            (.smartAlbumDepthEffect, TroveL10n.t("apple_photos.album.portraits", fallback: "人像"), "person.crop.square"),
            (.smartAlbumScreenshots, TroveL10n.t("apple_photos.album.screenshots", fallback: "截屏"), "camera.viewfinder"),
            (.smartAlbumPanoramas, TroveL10n.t("apple_photos.album.panoramas", fallback: "全景照片"), "pano"),
            (.smartAlbumRAW, "RAW", "camera.aperture"),
        ]

        let countOpts = PHFetchOptions()
        countOpts.includeHiddenAssets = false

        for (sub, fallbackTitle, icon) in smartSpecs {
            let cols = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: sub, options: nil)
            if let col = cols.firstObject {
                let assets = PHAsset.fetchAssets(in: col, options: countOpts)
                if assets.count > 0 {
                    out.append(ApplePhotosAlbumSummary(
                        id: "smart:\(col.localIdentifier)",
                        localIdentifier: col.localIdentifier,
                        title: fallbackTitle,
                        assetCount: assets.count,
                        isSmartAlbum: true,
                        sfSymbol: icon
                    ))
                }
            }
        }

        let userCols = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        userCols.enumerateObjects { col, _, _ in
            let assets = PHAsset.fetchAssets(in: col, options: countOpts)
            guard assets.count > 0 else { return }
            let title = (col.localizedTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(ApplePhotosAlbumSummary(
                id: "album:\(col.localIdentifier)",
                localIdentifier: col.localIdentifier,
                title: title.isEmpty ? TroveL10n.t("apple_photos.album.untitled", fallback: "未命名相簿") : title,
                assetCount: assets.count,
                isSmartAlbum: false,
                sfSymbol: "rectangle.stack"
            ))
        }
        return out
    }

    /// Fetch `PHAsset` localIdentifiers belonging to the given `PHAssetCollection` localIdentifiers (deduplicated).
    func fetchAssetSnapshots(inCollectionLocalIds collectionIds: [String]) -> [ApplePhotosScannedAsset] {
        guard currentAuthState().canReadLibrary, !collectionIds.isEmpty else { return [] }
        let cols = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: collectionIds, options: nil)
        let opts = PHFetchOptions()
        opts.includeHiddenAssets = false
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]

        var seen = Set<String>()
        var out: [ApplePhotosScannedAsset] = []
        cols.enumerateObjects { col, _, _ in
            let assets = PHAsset.fetchAssets(in: col, options: opts)
            assets.enumerateObjects { asset, _, _ in
                guard asset.mediaType == .image || asset.mediaType == .video else { return }
                guard seen.insert(asset.localIdentifier).inserted else { return }
                out.append(Self.buildScannedAsset(asset: asset, albumIds: []))
            }
        }
        return out
    }

    /// Scans the complete smart-album + user-album + shared-album hierarchy and membership map (zero `PHAssetResource` calls).
    func scanAlbumsSnapshot() -> ApplePhotosAlbumsSnapshot? {
        guard currentAuthState().canReadLibrary else { return nil }

        let fetchOpts = PHFetchOptions()
        fetchOpts.includeHiddenAssets = false
        fetchOpts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]

        var albums: [ApplePhotosScannedAlbum] = []
        var assetToAlbums: [String: [String]] = [:]
        var albumToAssetLocalIds: [String: Set<String>] = [:]
        var nextSortOrder = 0

        // 1. Smart albums grouped under "系统相簿"
        let smartRootId = ApplePhotosURI.deterministicAlbumFolderId(forKey: "root:smart")
        let smartSpecs: [(PHAssetCollectionSubtype, String, String, String)] = [
            (.smartAlbumFavorites, "favorites", TroveL10n.t("apple_photos.album.favorites", fallback: "个人收藏"), "heart.fill"),
            (.smartAlbumLivePhotos, "live_photos", TroveL10n.t("apple_photos.album.live_photos", fallback: "实况照片"), "livephoto"),
            (.smartAlbumVideos, "videos", TroveL10n.t("apple_photos.album.videos", fallback: "视频"), "video.fill"),
            (.smartAlbumDepthEffect, "portraits", TroveL10n.t("apple_photos.album.portraits", fallback: "人像"), "person.crop.square"),
            (.smartAlbumScreenshots, "screenshots", TroveL10n.t("apple_photos.album.screenshots", fallback: "截屏"), "camera.viewfinder"),
            (.smartAlbumPanoramas, "panoramas", TroveL10n.t("apple_photos.album.panoramas", fallback: "全景照片"), "pano"),
            (.smartAlbumSlomoVideos, "slomo", TroveL10n.t("apple_photos.album.slomo", fallback: "慢动作"), "slowmo"),
            (.smartAlbumTimelapses, "timelapses", TroveL10n.t("apple_photos.album.timelapses", fallback: "延时摄影"), "timelapse"),
            (.smartAlbumRAW, "raw", "RAW", "camera.aperture"),
        ]

        var addedSmartChildren: [ApplePhotosScannedAlbum] = []
        for (subtype, slug, title, icon) in smartSpecs {
            let cols = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil)
            guard let col = cols.firstObject else { continue }
            let members = PHAsset.fetchAssets(in: col, options: fetchOpts)
            guard members.count > 0 else { continue }
            let fid = ApplePhotosURI.deterministicAlbumFolderId(forKey: "smart:\(slug)")
            addedSmartChildren.append(ApplePhotosScannedAlbum(
                id: fid,
                parentId: smartRootId,
                name: title,
                fsRelDir: "\(ApplePhotosURI.smartSchemePrefix)\(slug)",
                icon: icon,
                sortOrder: addedSmartChildren.count
            ))
            var memberSet = Set<String>()
            memberSet.reserveCapacity(members.count)
            members.enumerateObjects { a, _, _ in
                assetToAlbums[a.localIdentifier, default: []].append(fid)
                memberSet.insert(a.localIdentifier)
            }
            albumToAssetLocalIds[fid] = memberSet
        }
        if !addedSmartChildren.isEmpty {
            albums.append(ApplePhotosScannedAlbum(
                id: smartRootId,
                parentId: nil,
                name: TroveL10n.t("apple_photos.album.smart_root", fallback: "系统相簿"),
                fsRelDir: "apple-photos://smart",
                icon: "sparkles.rectangle.stack",
                sortOrder: nextSortOrder
            ))
            nextSortOrder += 1
            albums.append(contentsOf: addedSmartChildren)
        }

        // 2. Recursive user albums & folder lists under "我的相簿"
        let userRootId = ApplePhotosURI.deterministicAlbumFolderId(forKey: "root:albums")
        var userChildren: [ApplePhotosScannedAlbum] = []
        var visitedCollections = Set<String>()

        func walkCollectionList(_ list: PHCollectionList, parentFolderId: String) {
            let children = PHCollection.fetchCollections(in: list, options: nil)
            children.enumerateObjects { col, idx, _ in
                if let subList = col as? PHCollectionList {
                    guard visitedCollections.insert(subList.localIdentifier).inserted else { return }
                    let fid = ApplePhotosURI.deterministicAlbumFolderId(forKey: "folder:\(subList.localIdentifier)")
                    let title = (subList.localizedTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    userChildren.append(ApplePhotosScannedAlbum(
                        id: fid,
                        parentId: parentFolderId,
                        name: title.isEmpty ? TroveL10n.t("apple_photos.album.untitled_folder", fallback: "未命名文件夹") : title,
                        fsRelDir: "apple-photos://folder/\(subList.localIdentifier)",
                        icon: "folder",
                        sortOrder: idx
                    ))
                    walkCollectionList(subList, parentFolderId: fid)
                } else if let album = col as? PHAssetCollection {
                    guard visitedCollections.insert(album.localIdentifier).inserted else { return }
                    let members = PHAsset.fetchAssets(in: album, options: fetchOpts)
                    let fid = ApplePhotosURI.deterministicAlbumFolderId(forKey: "album:\(album.localIdentifier)")
                    let title = (album.localizedTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    userChildren.append(ApplePhotosScannedAlbum(
                        id: fid,
                        parentId: parentFolderId,
                        name: title.isEmpty ? TroveL10n.t("apple_photos.album.untitled", fallback: "未命名相簿") : title,
                        fsRelDir: "\(ApplePhotosURI.albumSchemePrefix)\(album.localIdentifier)",
                        icon: "rectangle.stack",
                        sortOrder: idx
                    ))
                    var memberSet = Set<String>()
                    memberSet.reserveCapacity(members.count)
                    members.enumerateObjects { a, _, _ in
                        assetToAlbums[a.localIdentifier, default: []].append(fid)
                        memberSet.insert(a.localIdentifier)
                    }
                    albumToAssetLocalIds[fid] = memberSet
                }
            }
        }

        let topLevel = PHCollectionList.fetchTopLevelUserCollections(with: nil)
        topLevel.enumerateObjects { col, idx, _ in
            if let subList = col as? PHCollectionList {
                guard visitedCollections.insert(subList.localIdentifier).inserted else { return }
                let fid = ApplePhotosURI.deterministicAlbumFolderId(forKey: "folder:\(subList.localIdentifier)")
                let title = (subList.localizedTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                userChildren.append(ApplePhotosScannedAlbum(
                    id: fid,
                    parentId: userRootId,
                    name: title.isEmpty ? TroveL10n.t("apple_photos.album.untitled_folder", fallback: "未命名文件夹") : title,
                    fsRelDir: "apple-photos://folder/\(subList.localIdentifier)",
                    icon: "folder",
                    sortOrder: idx
                ))
                walkCollectionList(subList, parentFolderId: fid)
            } else if let album = col as? PHAssetCollection {
                guard visitedCollections.insert(album.localIdentifier).inserted else { return }
                let members = PHAsset.fetchAssets(in: album, options: fetchOpts)
                let fid = ApplePhotosURI.deterministicAlbumFolderId(forKey: "album:\(album.localIdentifier)")
                let title = (album.localizedTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                userChildren.append(ApplePhotosScannedAlbum(
                    id: fid,
                    parentId: userRootId,
                    name: title.isEmpty ? TroveL10n.t("apple_photos.album.untitled", fallback: "未命名相簿") : title,
                    fsRelDir: "\(ApplePhotosURI.albumSchemePrefix)\(album.localIdentifier)",
                    icon: "rectangle.stack",
                    sortOrder: idx
                ))
                var memberSet = Set<String>()
                memberSet.reserveCapacity(members.count)
                members.enumerateObjects { a, _, _ in
                    assetToAlbums[a.localIdentifier, default: []].append(fid)
                    memberSet.insert(a.localIdentifier)
                }
                albumToAssetLocalIds[fid] = memberSet
            }
        }

        // Also include iCloud Shared Albums if present
        let sharedCols = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumCloudShared, options: nil)
        sharedCols.enumerateObjects { album, idx, _ in
            guard visitedCollections.insert(album.localIdentifier).inserted else { return }
            let members = PHAsset.fetchAssets(in: album, options: fetchOpts)
            guard members.count > 0 else { return }
            let fid = ApplePhotosURI.deterministicAlbumFolderId(forKey: "album:\(album.localIdentifier)")
            let title = (album.localizedTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            userChildren.append(ApplePhotosScannedAlbum(
                id: fid,
                parentId: userRootId,
                name: title.isEmpty ? TroveL10n.t("apple_photos.album.shared", fallback: "共享相簿") : title,
                fsRelDir: "\(ApplePhotosURI.albumSchemePrefix)\(album.localIdentifier)",
                icon: "person.2.fill",
                sortOrder: 10_000 + idx
            ))
            var memberSet = Set<String>()
            memberSet.reserveCapacity(members.count)
            members.enumerateObjects { a, _, _ in
                assetToAlbums[a.localIdentifier, default: []].append(fid)
                memberSet.insert(a.localIdentifier)
            }
            albumToAssetLocalIds[fid] = memberSet
        }

        if !userChildren.isEmpty {
            albums.append(ApplePhotosScannedAlbum(
                id: userRootId,
                parentId: nil,
                name: TroveL10n.t("apple_photos.album.my_albums", fallback: "我的相簿"),
                fsRelDir: "apple-photos://albums",
                icon: "photo.stack",
                sortOrder: nextSortOrder
            ))
            albums.append(contentsOf: userChildren)
        }

        return ApplePhotosAlbumsSnapshot(
            albums: albums,
            assetToAlbums: assetToAlbums,
            albumToAssetLocalIds: albumToAssetLocalIds,
            userAlbumCount: userChildren.count
        )
    }

    /// Scans only the specified `PHAsset` local identifiers for O(Δ) incremental sync.
    /// Any candidate localId that is no longer present, hidden, or non-photo/video is returned in
    /// `missingOrHiddenLocalIds` so the caller can mark it missing.
    func scanIncrementalAssets(
        localIds: Set<String>,
        precomputedAssetToAlbums: [String: [String]]?,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) -> (assets: [ApplePhotosScannedAsset], missingOrHiddenLocalIds: Set<String>) {
        guard currentAuthState().canReadLibrary, !localIds.isEmpty else {
            return ([], [])
        }
        // Invalidate cached PHAssets for touched identifiers so subsequent decodes see fresh metadata.
        assetCacheLock.lock()
        for lid in localIds {
            assetCache.remove(lid)
        }
        assetCacheLock.unlock()

        let fetchOpts = PHFetchOptions()
        fetchOpts.includeHiddenAssets = false
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: Array(localIds), options: fetchOpts)

        var survivingLocalIds = Set<String>()
        survivingLocalIds.reserveCapacity(fetched.count)
        var scanned: [ApplePhotosScannedAsset] = []
        scanned.reserveCapacity(fetched.count)
        let total = max(1, fetched.count)

        fetched.enumerateObjects { asset, idx, _ in
            guard !asset.isHidden, asset.mediaType == .image || asset.mediaType == .video else { return }
            survivingLocalIds.insert(asset.localIdentifier)
            let albumIds: [String]? = precomputedAssetToAlbums.map { $0[asset.localIdentifier] ?? [] }
            let item = Self.buildScannedAsset(asset: asset, precomputedAlbumIds: albumIds)
            scanned.append(item)
            if (idx & 31) == 0 {
                progress?(idx + 1, total)
            }
        }
        progress?(total, total)

        let missingOrHidden = localIds.subtracting(survivingLocalIds)
        return (scanned, missingOrHidden)
    }

    /// Full metadata-only snapshot of the user's Apple Photos library (ZERO network downloads).
    func scanLibrarySnapshot(progress: (@Sendable (Int, Int) -> Void)? = nil) -> ApplePhotosScanSnapshot? {
        guard currentAuthState().canReadLibrary else { return nil }

        // Capture persistent change token BEFORE enumerating so concurrent edits during a full scan
        // are always picked up on the next incremental sync.
        let snapshotTokenBase64 = Self.encodePersistentChangeToken(PHPhotoLibrary.shared().currentChangeToken)

        guard let albumSnap = scanAlbumsSnapshot() else { return nil }

        let fetchOpts = PHFetchOptions()
        fetchOpts.includeHiddenAssets = false
        fetchOpts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]

        // 3. Enumerate all assets
        let allAssets = PHAsset.fetchAssets(with: fetchOpts)
        let totalRaw = allAssets.count
        var scanned: [ApplePhotosScannedAsset] = []
        scanned.reserveCapacity(totalRaw)

        var photoCount = 0
        var videoCount = 0
        var liveCount = 0
        var localCount = 0
        var cloudCount = 0
        var adjCount = 0
        var localBytes: Int64 = 0
        var cloudBytes: Int64 = 0

        allAssets.enumerateObjects { asset, idx, _ in
            guard asset.mediaType == .image || asset.mediaType == .video else { return }
            let item = Self.buildScannedAsset(
                asset: asset,
                precomputedAlbumIds: albumSnap.assetToAlbums[asset.localIdentifier] ?? []
            )
            scanned.append(item)
            if item.isVideo {
                videoCount += 1
            } else {
                photoCount += 1
                if item.isLivePhoto { liveCount += 1 }
            }
            if item.hasAdjustments { adjCount += 1 }
            if item.isCloudOnly {
                cloudCount += 1
                cloudBytes += item.sizeBytes
            } else {
                localCount += 1
                localBytes += item.sizeBytes
            }
            if (idx & 255) == 0 {
                progress?(idx + 1, totalRaw)
            }
        }
        progress?(totalRaw, totalRaw)

        let summary = ApplePhotosLibrarySnapshotSummary(
            totalAssets: scanned.count,
            photoCount: photoCount,
            videoCount: videoCount,
            livePhotoCount: liveCount,
            localCount: localCount,
            cloudOnlyCount: cloudCount,
            adjustedCount: adjCount,
            albumCount: albumSnap.userAlbumCount,
            localBytes: localBytes,
            cloudOnlyBytes: cloudBytes
        )
        return ApplePhotosScanSnapshot(
            albums: albumSnap.albums,
            assets: scanned,
            summary: summary,
            changeTokenBase64: snapshotTokenBase64
        )
    }

    private static func resolveAlbumIdsForSingleAsset(asset: PHAsset, isRaw: Bool) -> [String] {
        var ids: [String] = []
        let st = asset.mediaSubtypes
        if asset.isFavorite {
            ids.append(ApplePhotosURI.deterministicAlbumFolderId(forKey: "smart:favorites"))
        }
        if st.contains(.photoLive) {
            ids.append(ApplePhotosURI.deterministicAlbumFolderId(forKey: "smart:live_photos"))
        }
        if asset.mediaType == .video {
            ids.append(ApplePhotosURI.deterministicAlbumFolderId(forKey: "smart:videos"))
        }
        if st.contains(.photoDepthEffect) {
            ids.append(ApplePhotosURI.deterministicAlbumFolderId(forKey: "smart:portraits"))
        }
        if st.contains(.photoScreenshot) {
            ids.append(ApplePhotosURI.deterministicAlbumFolderId(forKey: "smart:screenshots"))
        }
        if st.contains(.photoPanorama) {
            ids.append(ApplePhotosURI.deterministicAlbumFolderId(forKey: "smart:panoramas"))
        }
        if st.contains(.videoHighFrameRate) {
            ids.append(ApplePhotosURI.deterministicAlbumFolderId(forKey: "smart:slomo"))
        }
        if st.contains(.videoTimelapse) {
            ids.append(ApplePhotosURI.deterministicAlbumFolderId(forKey: "smart:timelapses"))
        }
        if isRaw {
            ids.append(ApplePhotosURI.deterministicAlbumFolderId(forKey: "smart:raw"))
        }

        let userCols = PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
        userCols.enumerateObjects { col, _, _ in
            ids.append(ApplePhotosURI.deterministicAlbumFolderId(forKey: "album:\(col.localIdentifier)"))
        }
        return ids
    }

    private static func buildScannedAsset(
        asset: PHAsset,
        albumIds: [String]? = nil,
        precomputedAlbumIds: [String]? = nil
    ) -> ApplePhotosScannedAsset {
        let isVideo = (asset.mediaType == .video)
        let info = inspectResources(for: asset)
        let resolvedAlbums = precomputedAlbumIds ?? albumIds ?? resolveAlbumIdsForSingleAsset(asset: asset, isRaw: info.isRaw)
        let (stem, ext, mime) = preferredExtension(
            filename: info.originalFilename,
            uti: info.uti,
            isVideo: isVideo
        )
        let createdMs = Int64(((asset.creationDate ?? Date()).timeIntervalSince1970 * 1000.0).rounded())
        let modMs = Int64(((asset.modificationDate ?? asset.creationDate ?? Date()).timeIntervalSince1970 * 1000.0).rounded())
        let takenMs = asset.creationDate.map { Int64(($0.timeIntervalSince1970 * 1000.0).rounded()) }
        let coord = asset.location?.coordinate

        var subtypes: [String] = []
        let st = asset.mediaSubtypes
        let isLive = st.contains(.photoLive)
        let isHdr = st.contains(.photoHDR) || st.contains(.videoHighFrameRate)
        let isTimelapse = st.contains(.videoTimelapse)
        let isSpatial: Bool = {
            if #available(macOS 15.0, *) {
                return st.contains(.spatialMedia)
            }
            return false
        }()
        if isLive { subtypes.append("livePhoto") }
        if st.contains(.photoHDR) { subtypes.append("hdr") }
        if st.contains(.photoPanorama) { subtypes.append("panorama") }
        if st.contains(.photoScreenshot) { subtypes.append("screenshot") }
        if st.contains(.photoDepthEffect) { subtypes.append("portrait") }
        if st.contains(.videoHighFrameRate) { subtypes.append("slomo") }
        if isTimelapse { subtypes.append("timelapse") }
        if st.contains(.videoCinematic) { subtypes.append("cinematic") }
        if isSpatial { subtypes.append("spatial") }

        let dedupAlbums = Array(NSOrderedSet(array: resolvedAlbums).compactMap { $0 as? String })

        return ApplePhotosScannedAsset(
            id: ApplePhotosURI.deterministicAssetId(forLocalIdentifier: asset.localIdentifier),
            localId: asset.localIdentifier,
            name: stem,
            ext: ext,
            mime: mime,
            width: Double(max(0, asset.pixelWidth)),
            height: Double(max(0, asset.pixelHeight)),
            sizeBytes: info.sizeBytes,
            durationSec: isVideo && asset.duration > 0 ? asset.duration : nil,
            btimeMs: createdMs,
            mtimeMs: modMs,
            takenAtMs: takenMs,
            gpsLat: coord?.latitude,
            gpsLon: coord?.longitude,
            isFavorite: asset.isFavorite,
            isCloudOnly: info.isCloudOnly,
            hasAdjustments: info.hasAdjustments,
            isLivePhoto: isLive,
            isHdr: isHdr,
            isRaw: info.isRaw,
            isVideo: isVideo,
            isTimelapse: isTimelapse,
            isSpatial: isSpatial,
            originalFilename: info.originalFilename,
            uti: info.uti,
            subtypes: subtypes,
            albumIds: dedupAlbums
        )
    }

    // MARK: - Zero-Download Synchronous Image Decoding (Wall L0/L1/L2, AI, Quick Preview)

    /// Synchronous off-main image decode via PhotoKit.
    ///
    /// - Default `allowNetwork = false` guarantees **zero background iCloud downloads**.
    /// - For wall thumbnails (`maxPixelSize > 0`), gracefully falls back from `.highQualityFormat`
    ///   to `.fastFormat` so even iCloud-only photos render Apple Photos' local preview immediately!
    /// - For full-resolution Lightbox (`maxPixelSize <= 0`), returns `isInCloud = true` when the
    ///   full original/edited render is not yet resident locally.
    func requestCGImageSync(
        localIdentifier: String,
        maxPixelSize: Int,
        version: ApplePhotosVersionMode = .edited,
        allowNetwork: Bool = false
    ) -> ApplePhotosImageDecodeResult {
        guard let asset = fetchPHAsset(localIdentifier: localIdentifier) else {
            return ApplePhotosImageDecodeResult(image: nil, isDegraded: false, isInCloud: false, hasAdjustments: false)
        }
        let infoMeta = Self.inspectResources(for: asset)
        let targetSize: CGSize = maxPixelSize > 0
            ? CGSize(width: CGFloat(maxPixelSize), height: CGFloat(maxPixelSize))
            : PHImageManagerMaximumSize

        let opts = PHImageRequestOptions()
        opts.isSynchronous = true
        opts.isNetworkAccessAllowed = allowNetwork
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = maxPixelSize > 0 ? .fast : .exact
        opts.version = (version == .original) ? .unadjusted : .current

        var outImage: CGImage?
        var outInCloud = false
        var outDegraded = false

        imageManager.requestImage(
            for: asset,
            targetSize: targetSize,
            contentMode: .aspectFit,
            options: opts
        ) { nsImg, info in
            if let nsImg {
                var rect = NSRect(origin: .zero, size: nsImg.size)
                outImage = nsImg.cgImage(forProposedRect: &rect, context: nil, hints: nil)
            }
            if let info {
                if (info[PHImageResultIsInCloudKey] as? Bool) == true {
                    outInCloud = true
                }
                if (info[PHImageResultIsDegradedKey] as? Bool) == true {
                    outDegraded = true
                }
            }
        }

        // If high-quality local render isn't resident (common under "Optimize Mac Storage"),
        // grab Apple Photos' locally cached fast preview WITHOUT touching the network!
        if outImage == nil && !allowNetwork {
            let fastOpts = PHImageRequestOptions()
            fastOpts.isSynchronous = true
            fastOpts.isNetworkAccessAllowed = false
            fastOpts.deliveryMode = .fastFormat
            fastOpts.resizeMode = .fast
            fastOpts.version = (version == .original) ? .unadjusted : .current
            let previewSize = maxPixelSize > 0
                ? targetSize
                : CGSize(width: 1024, height: 1024)
            imageManager.requestImage(
                for: asset,
                targetSize: previewSize,
                contentMode: .aspectFit,
                options: fastOpts
            ) { nsImg, info in
                if let nsImg {
                    var rect = NSRect(origin: .zero, size: nsImg.size)
                    outImage = nsImg.cgImage(forProposedRect: &rect, context: nil, hints: nil)
                    outDegraded = true
                }
                if let info, (info[PHImageResultIsInCloudKey] as? Bool) == true {
                    outInCloud = true
                }
            }
        }

        let effectiveInCloud = outInCloud || (maxPixelSize <= 0 && infoMeta.isCloudOnly && !allowNetwork && (outImage == nil || outDegraded))
        return ApplePhotosImageDecodeResult(
            image: outImage,
            isDegraded: outDegraded,
            isInCloud: effectiveInCloud,
            hasAdjustments: infoMeta.hasAdjustments
        )
    }

    /// Convenience helper for path-based callers (`MediaImageDecoder`, `L0AstcAtlasStore`, AI engines).
    func decodeCGImageForPath(
        _ path: String,
        maxPixelSize: Int,
        version: ApplePhotosVersionMode = .edited,
        allowNetwork: Bool = false
    ) -> CGImage? {
        guard let localId = ApplePhotosURI.localIdentifier(from: path) else { return nil }
        return requestCGImageSync(
            localIdentifier: localId,
            maxPixelSize: maxPixelSize,
            version: version,
            allowNetwork: allowNetwork
        ).image
    }

    func probePixelSize(forPath path: String) -> CGSize? {
        guard let localId = ApplePhotosURI.localIdentifier(from: path),
              let asset = fetchPHAsset(localIdentifier: localId),
              asset.pixelWidth > 0, asset.pixelHeight > 0
        else { return nil }
        return CGSize(width: CGFloat(asset.pixelWidth), height: CGFloat(asset.pixelHeight))
    }

    // MARK: - Async Video & Live Photo AVAsset Loading

    /// Load a video `AVAsset` directly from PhotoKit without copying files to disk.
    func requestAVAsset(
        localIdentifier: String,
        version: ApplePhotosVersionMode = .edited,
        allowNetwork: Bool = false,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) async -> ApplePhotosVideoLoadResult {
        guard let asset = fetchPHAsset(localIdentifier: localIdentifier) else {
            return ApplePhotosVideoLoadResult(avAsset: nil, isInCloud: false, errorMessage: "在系统「照片」中找不到该视频")
        }
        let opts = PHVideoRequestOptions()
        opts.isNetworkAccessAllowed = allowNetwork
        opts.deliveryMode = .highQualityFormat
        opts.version = (version == .original) ? .original : .current
        if let progressHandler {
            opts.progressHandler = { progress, _, _, _ in
                progressHandler(min(1.0, max(0.0, progress)))
            }
        }

        return await withCheckedContinuation { cont in
            let guardLock = NSLock()
            var resumed = false
            imageManager.requestAVAsset(forVideo: asset, options: opts) { avAsset, _, info in
                guardLock.lock()
                let shouldResume = !resumed
                resumed = true
                guardLock.unlock()
                guard shouldResume else { return }

                let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                let errMsg = (info?[PHImageErrorKey] as? Error)?.localizedDescription
                cont.resume(returning: ApplePhotosVideoLoadResult(
                    avAsset: avAsset,
                    isInCloud: inCloud && avAsset == nil,
                    errorMessage: errMsg
                ))
            }
        }
    }

    /// Load a Live Photo's paired motion video into a temporary readable file URL (or `AVAsset`)
    /// strictly respecting `allowNetwork` (default `false`, zero silent download).
    func requestLivePhotoMotionURL(
        localIdentifier: String,
        allowNetwork: Bool = false,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) async -> (url: URL?, isInCloud: Bool) {
        guard let asset = fetchPHAsset(localIdentifier: localIdentifier) else { return (nil, false) }
        let resources = PHAssetResource.assetResources(for: asset)
        let motionRes = resources.first(where: { $0.type == .fullSizePairedVideo })
            ?? resources.first(where: { $0.type == .pairedVideo })
        guard let res = motionRes else { return (nil, false) }

        if !allowNetwork, Self.isResourceLocallyAvailable(res) == false {
            return (nil, true)
        }

        let cacheDir = TrovePaths.stateRoot().appendingPathComponent("tmp/apple-photos-live", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let safeId = ApplePhotosURI.deterministicAssetId(forLocalIdentifier: localIdentifier)
        let dest = cacheDir.appendingPathComponent("\(safeId).mov")
        if FileManager.default.fileExists(atPath: dest.path) {
            // Touch mtime so LRU retains recently played Live Photos.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dest.path)
            return (dest, false)
        }
        Self.pruneLivePhotoCacheIfNeeded(in: cacheDir)

        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = allowNetwork
        if let progressHandler {
            opts.progressHandler = { progress in
                progressHandler(min(1.0, max(0.0, progress)))
            }
        }

        let tmpDest = cacheDir.appendingPathComponent(".\(safeId).\(UUID().uuidString).tmp.mov")
        let ok: Bool = await withCheckedContinuation { cont in
            let guardLock = NSLock()
            var resumed = false
            PHAssetResourceManager.default().writeData(for: res, toFile: tmpDest, options: opts) { err in
                guardLock.lock()
                let shouldResume = !resumed
                resumed = true
                guardLock.unlock()
                guard shouldResume else { return }
                let fm = FileManager.default
                if err != nil {
                    try? fm.removeItem(at: tmpDest)
                    cont.resume(returning: false)
                } else {
                    if fm.fileExists(atPath: dest.path) {
                        // A concurrent caller already materialized `dest` cleanly; discard our temp file.
                        try? fm.removeItem(at: tmpDest)
                        cont.resume(returning: true)
                    } else {
                        do {
                            try fm.moveItem(at: tmpDest, to: dest)
                            cont.resume(returning: true)
                        } catch {
                            try? fm.removeItem(at: tmpDest)
                            cont.resume(returning: fm.fileExists(atPath: dest.path))
                        }
                    }
                }
            }
        }
        return ok ? (dest, false) : (nil, !allowNetwork)
    }

    // MARK: - Explicit On-Demand iCloud Hydration

    /// Explicitly download an iCloud-only Apple Photos asset into Apple Photos' local cache
    /// (`isNetworkAccessAllowed = true`) with real-time progress reporting.
    func hydrateAsset(
        localIdentifier: String,
        version: ApplePhotosVersionMode = .edited,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async -> (succeeded: Bool, sizeBytes: Int64) {
        guard let asset = fetchPHAsset(localIdentifier: localIdentifier) else {
            return (false, 0)
        }

        if asset.mediaType == .video {
            let res = await requestAVAsset(
                localIdentifier: localIdentifier,
                version: version,
                allowNetwork: true,
                progressHandler: progressHandler
            )
            let bytes = Self.inspectResources(for: asset).sizeBytes
            return (res.avAsset != nil, bytes)
        }

        let opts = PHImageRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .highQualityFormat
        opts.version = (version == .original) ? .unadjusted : .current
        opts.progressHandler = { progress, _, _, _ in
            progressHandler(min(1.0, max(0.0, progress)))
        }

        return await withCheckedContinuation { cont in
            let guardLock = NSLock()
            var resumed = false
            imageManager.requestImageDataAndOrientation(for: asset, options: opts) { data, _, _, info in
                guardLock.lock()
                let shouldResume = !resumed
                resumed = true
                guardLock.unlock()
                guard shouldResume else { return }
                let cancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                if let data, !data.isEmpty, !cancelled {
                    cont.resume(returning: (true, Int64(data.count)))
                } else {
                    cont.resume(returning: (false, 0))
                }
            }
        }
    }

    // MARK: - Materializer (Export 2.0 & Phase 2 Selective Album Import)

    /// Write a single Apple Photos asset into `destDir` using the chosen version (`.edited` or `.original`),
    /// strictly honoring `allowNetwork` so local-only imports NEVER trigger iCloud downloads.
    func materializeToDirectory(
        localIdentifier: String,
        destDir: URL,
        version: ApplePhotosVersionMode = .edited,
        allowNetwork: Bool = false,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) async -> Result<URL, ApplePhotosMaterializeError> {
        guard currentAuthState().canReadLibrary else {
            return .failure(.unauthorized)
        }
        guard let asset = fetchPHAsset(localIdentifier: localIdentifier) else {
            return .failure(.assetNotFound(localIdentifier))
        }

        let info = Self.inspectResources(for: asset)
        if info.isCloudOnly && !allowNetwork {
            return .failure(.cloudOnlyDownloadDisabled(localIdentifier))
        }

        try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        let (stem, ext, _) = Self.preferredExtension(
            filename: info.originalFilename,
            uti: info.uti,
            isVideo: asset.mediaType == .video
        )

        // Edited image path: use `requestImageDataAndOrientation(version: .current)` so edits/crops are baked!
        if asset.mediaType == .image && version == .edited && info.hasAdjustments {
            let opts = PHImageRequestOptions()
            opts.isNetworkAccessAllowed = allowNetwork
            opts.deliveryMode = .highQualityFormat
            opts.version = .current
            if let progressHandler {
                opts.progressHandler = { progress, _, _, _ in
                    progressHandler(min(1.0, max(0.0, progress)))
                }
            }
            return await withCheckedContinuation { cont in
                let guardLock = NSLock()
                var resumed = false
                imageManager.requestImageDataAndOrientation(for: asset, options: opts) { data, dataUTI, _, reqInfo in
                    guardLock.lock()
                    let shouldResume = !resumed
                    resumed = true
                    guardLock.unlock()
                    guard shouldResume else { return }

                    let inCloud = (reqInfo?[PHImageResultIsInCloudKey] as? Bool) ?? false
                    guard let data, !data.isEmpty else {
                        if inCloud && !allowNetwork {
                            cont.resume(returning: .failure(.cloudOnlyDownloadDisabled(localIdentifier)))
                        } else {
                            let msg = (reqInfo?[PHImageErrorKey] as? Error)?.localizedDescription ?? "读取已编辑照片数据失败"
                            cont.resume(returning: .failure(.exportFailed(msg)))
                        }
                        return
                    }
                    let renderedExt = dataUTI
                        .flatMap { UTType($0)?.preferredFilenameExtension?.lowercased() }
                        ?? (ext.isEmpty ? "jpg" : ext)
                    let targetURL = Self.uniqueDestinationURL(in: destDir, stem: stem, ext: renderedExt)
                    do {
                        try data.write(to: targetURL, options: .atomic)
                        cont.resume(returning: .success(targetURL))
                    } catch {
                        cont.resume(returning: .failure(.exportFailed(error.localizedDescription)))
                    }
                }
            }
        }

        // Video with edits path: export edited video via PHImageManager.requestExportSession
        if asset.mediaType == .video && version == .edited && info.hasAdjustments {
            let opts = PHVideoRequestOptions()
            opts.isNetworkAccessAllowed = allowNetwork
            opts.deliveryMode = .highQualityFormat
            opts.version = .current
            if let progressHandler {
                opts.progressHandler = { progress, _, _, _ in
                    progressHandler(min(1.0, max(0.0, progress)))
                }
            }
            let sessionResult: (AVAssetExportSession?, Bool, String?) = await withCheckedContinuation { cont in
                let guardLock = NSLock()
                var resumed = false
                imageManager.requestExportSession(
                    forVideo: asset,
                    options: opts,
                    exportPreset: AVAssetExportPresetHighestQuality
                ) { session, reqInfo in
                    guardLock.lock()
                    let shouldResume = !resumed
                    resumed = true
                    guardLock.unlock()
                    guard shouldResume else { return }
                    let inCloud = (reqInfo?[PHImageResultIsInCloudKey] as? Bool) ?? false
                    let errMsg = (reqInfo?[PHImageErrorKey] as? Error)?.localizedDescription
                    cont.resume(returning: (session, inCloud, errMsg))
                }
            }
            guard let session = sessionResult.0 else {
                if sessionResult.1 && !allowNetwork {
                    return .failure(.cloudOnlyDownloadDisabled(localIdentifier))
                }
                return .failure(.exportFailed(sessionResult.2 ?? "无法创建已编辑视频导出会话"))
            }
            let targetURL = Self.uniqueDestinationURL(in: destDir, stem: stem, ext: "mov")
            do {
                try await session.troveExport(to: targetURL, as: .mov)
                return .success(targetURL)
            } catch {
                try? FileManager.default.removeItem(at: targetURL)
                return .failure(.exportFailed(error.localizedDescription))
            }
        }

        // Bit-for-bit original (or unedited asset) via PHAssetResourceManager
        let resources = PHAssetResource.assetResources(for: asset)
        let chosenRes: PHAssetResource? = {
            if asset.mediaType == .video {
                if version == .edited {
                    return resources.first(where: { $0.type == .fullSizeVideo })
                        ?? resources.first(where: { $0.type == .video })
                        ?? resources.first
                }
                return resources.first(where: { $0.type == .video }) ?? resources.first
            } else {
                if version == .edited {
                    return resources.first(where: { $0.type == .fullSizePhoto })
                        ?? resources.first(where: { $0.type == .photo })
                        ?? resources.first(where: { $0.type == .alternatePhoto })
                        ?? resources.first
                }
                // For RAW+JPEG originals, prefer `.alternatePhoto` (or any RAW UTI resource) over `.photo` (embedded JPEG).
                let hasRawResource = resources.contains { res in
                    if res.type == .alternatePhoto { return true }
                    if let ut = UTType(res.uniformTypeIdentifier), ut.conforms(to: .rawImage) { return true }
                    return false
                }
                if hasRawResource {
                    return resources.first(where: { $0.type == .alternatePhoto })
                        ?? resources.first(where: {
                            if let ut = UTType($0.uniformTypeIdentifier) { return ut.conforms(to: .rawImage) }
                            return false
                        })
                        ?? resources.first(where: { $0.type == .photo })
                        ?? resources.first
                }
                return resources.first(where: { $0.type == .photo })
                    ?? resources.first(where: { $0.type == .alternatePhoto })
                    ?? resources.first
            }
        }()
        guard let res = chosenRes else {
            return .failure(.noExportableResource(localIdentifier))
        }

        let (resStem, resExt, _) = Self.preferredExtension(
            filename: res.originalFilename,
            uti: res.uniformTypeIdentifier,
            isVideo: asset.mediaType == .video
        )
        let targetURL = Self.uniqueDestinationURL(in: destDir, stem: resStem, ext: resExt)
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = allowNetwork
        if let progressHandler {
            opts.progressHandler = { progress in
                progressHandler(min(1.0, max(0.0, progress)))
            }
        }

        let primaryResult: Result<URL, ApplePhotosMaterializeError> = await withCheckedContinuation { cont in
            let guardLock = NSLock()
            var resumed = false
            PHAssetResourceManager.default().writeData(for: res, toFile: targetURL, options: opts) { err in
                guardLock.lock()
                let shouldResume = !resumed
                resumed = true
                guardLock.unlock()
                guard shouldResume else { return }
                if let err {
                    try? FileManager.default.removeItem(at: targetURL)
                    cont.resume(returning: .failure(.exportFailed(err.localizedDescription)))
                } else {
                    cont.resume(returning: .success(targetURL))
                }
            }
        }

        // For Live Photos, also export the paired motion `.mov` alongside the still photo in `destDir`.
        if case .success(let primaryURL) = primaryResult,
           asset.mediaSubtypes.contains(.photoLive)
        {
            let pairedMotionRes: PHAssetResource? = (version == .edited)
                ? (resources.first(where: { $0.type == .fullSizePairedVideo })
                    ?? resources.first(where: { $0.type == .pairedVideo }))
                : (resources.first(where: { $0.type == .pairedVideo })
                    ?? resources.first(where: { $0.type == .fullSizePairedVideo }))
            if let motionRes = pairedMotionRes {
                let pairedStem = primaryURL.deletingPathExtension().lastPathComponent
                let pairedURL = Self.uniqueDestinationURL(in: destDir, stem: pairedStem, ext: "mov")
                let pairedOpts = PHAssetResourceRequestOptions()
                pairedOpts.isNetworkAccessAllowed = allowNetwork
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let guardLock = NSLock()
                    var resumed = false
                    PHAssetResourceManager.default().writeData(for: motionRes, toFile: pairedURL, options: pairedOpts) { err in
                        guardLock.lock()
                        let shouldResume = !resumed
                        resumed = true
                        guardLock.unlock()
                        guard shouldResume else { return }
                        if err != nil {
                            try? FileManager.default.removeItem(at: pairedURL)
                        }
                        cont.resume()
                    }
                }
            }
        }

        return primaryResult
    }

    /// Bounded LRU cleanup for `STATE_DIR/tmp/apple-photos-live` (max 64 files / 256 MiB).
    private static func pruneLivePhotoCacheIfNeeded(
        in cacheDir: URL,
        maxFiles: Int = 64,
        maxTotalBytes: UInt64 = 256 * 1024 * 1024
    ) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        struct Entry {
            let url: URL
            let mtime: Date
            let bytes: UInt64
        }
        var entries: [Entry] = []
        entries.reserveCapacity(urls.count)
        var totalBytes: UInt64 = 0
        for u in urls {
            let vals = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mtime = vals?.contentModificationDate ?? .distantPast
            let sz = UInt64(max(0, vals?.fileSize ?? 0))
            totalBytes += sz
            entries.append(Entry(url: u, mtime: mtime, bytes: sz))
        }
        guard entries.count > maxFiles || totalBytes > maxTotalBytes else { return }
        entries.sort { $0.mtime < $1.mtime }
        var remainingCount = entries.count
        var remainingBytes = totalBytes
        for e in entries {
            guard remainingCount > maxFiles || remainingBytes > maxTotalBytes else { break }
            try? fm.removeItem(at: e.url)
            remainingCount -= 1
            remainingBytes = remainingBytes > e.bytes ? (remainingBytes - e.bytes) : 0
        }
    }

    private static func uniqueDestinationURL(in dir: URL, stem: String, ext: String) -> URL {
        let safeStem = stem.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        let cleanExt = ext.isEmpty ? "bin" : ext
        var candidate = dir.appendingPathComponent("\(safeStem).\(cleanExt)")
        var idx = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(safeStem)_\(idx).\(cleanExt)")
            idx += 1
        }
        return candidate
    }
}
