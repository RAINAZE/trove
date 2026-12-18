#if TROVE_VERIFY
import AppKit
import CTroveFFI
import Darwin
import Foundation
import Metal
import UniformTypeIdentifiers

// MARK: - Deterministic Simulated iCloud Drive Provider (Verify-Only, Zero Apple ID Required)

final class SimulatedICloudDriveProvider: CloudStorageProvider, @unchecked Sendable {
    let simulatedHomeRoot: URL
    let simulatedCloudDocsRoot: URL
    let simulatedTroveFolder: URL
    let simulatedCloudStorageRoot: URL
    private let backingStoreRoot: URL

    private let lock = NSLock()
    private let downloadQueue = DispatchQueue(
        label: "com.trove.verify.sim_icloud.downloads",
        qos: .userInitiated
    )

    private var _isAccountAvailable: Bool = true
    private var simulatedDatalessBytesByPath: [String: Int64] = [:]
    private var cloudBackedDataByPath: [String: Data] = [:]
    private var uploadedByPath: [String: Bool] = [:]
    private var uploadingPaths: Set<String> = []
    private var downloadDelayMsByPath: [String: UInt64] = [:]
    private var defaultDownloadDelayMs: UInt64 = 100
    private var downloadProgressByPath: [String: Double] = [:]
    private var cancelledDownloadPaths: Set<String> = []
    private var activeDownloadWorkByPath: [String: [DispatchWorkItem]] = [:]
    private var _downloadRequestCountByPath: [String: Int] = [:]
    private var conflictVersionsByTarget: [String: [CloudVersionDescriptor]] = [:]

    init(rootDir: URL) throws {
        let stdRoot = rootDir.standardizedFileURL
        self.simulatedHomeRoot = stdRoot
        self.simulatedCloudDocsRoot = stdRoot
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Mobile Documents", isDirectory: true)
            .appendingPathComponent("com~apple~CloudDocs", isDirectory: true)
            .standardizedFileURL
        self.simulatedTroveFolder = simulatedCloudDocsRoot
            .appendingPathComponent("Trove", isDirectory: true)
            .standardizedFileURL
        self.simulatedCloudStorageRoot = stdRoot
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("CloudStorage", isDirectory: true)
            .standardizedFileURL
        self.backingStoreRoot = stdRoot
            .appendingPathComponent(".sim_icloud_backing", isDirectory: true)
            .standardizedFileURL

        let fm = FileManager.default
        try fm.createDirectory(at: simulatedTroveFolder, withIntermediateDirectories: true)
        try fm.createDirectory(at: backingStoreRoot, withIntermediateDirectories: true)
    }

    @discardableResult
    func createSimulatedCloudStorageRoot(domainName: String) throws -> URL {
        let dir = simulatedCloudStorageRoot
            .appendingPathComponent(domainName, isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Canonical Key Helper (Bridges /var vs /private/var on macOS)

    static func canonicalKey(for url: URL) -> String {
        let std = url.standardizedFileURL
        let fm = FileManager.default
        if fm.fileExists(atPath: std.path) {
            return std.resolvingSymlinksInPath().path
        }
        // Resolve the nearest existing ancestor so evicted/non-existent paths normalize `/var` -> `/private/var`.
        var missingComponents: [String] = []
        var cur = std
        while !fm.fileExists(atPath: cur.path) {
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path { break }
            missingComponents.append(cur.lastPathComponent)
            cur = parent
        }
        var resolved = cur.resolvingSymlinksInPath()
        for comp in missingComponents.reversed() {
            resolved.appendPathComponent(comp)
        }
        return resolved.path
    }

    static func canonicalKey(forPath path: String) -> String {
        guard !path.isEmpty else { return "" }
        return canonicalKey(for: URL(fileURLWithPath: path))
    }

    // MARK: - Test Control Knobs & Telemetry

    var isAccountAvailable: Bool {
        get { lock.withLock { _isAccountAvailable } }
        set { lock.withLock { _isAccountAvailable = newValue } }
    }

    var cloudDriveRootURL: URL? {
        simulatedCloudDocsRoot
    }

    var defaultTroveCloudFolderURL: URL? {
        simulatedTroveFolder
    }

    var downloadRequestCountByPath: [String: Int] {
        lock.withLock { _downloadRequestCountByPath }
    }

    var totalDownloadRequests: Int {
        lock.withLock { _downloadRequestCountByPath.values.reduce(0, +) }
    }

    func downloadRequestCount(forPath path: String) -> Int {
        let key = Self.canonicalKey(forPath: path)
        return lock.withLock { _downloadRequestCountByPath[key] ?? 0 }
    }

    func resetDownloadCounters() {
        lock.withLock {
            _downloadRequestCountByPath.removeAll()
        }
    }

    func setDownloadDelay(ms: UInt64, for url: URL? = nil) {
        lock.withLock {
            if let url {
                downloadDelayMsByPath[Self.canonicalKey(for: url)] = ms
            } else {
                defaultDownloadDelayMs = ms
            }
        }
    }

    func setUploadState(for url: URL, isUploaded: Bool, isUploading: Bool = false) {
        let key = Self.canonicalKey(for: url)
        lock.withLock {
            uploadedByPath[key] = isUploaded
            if isUploading {
                uploadingPaths.insert(key)
            } else {
                uploadingPaths.remove(key)
            }
        }
    }

    /// Plants a real legacy `.name.ext.icloud` sibling placeholder on disk (removing the direct file
    /// and preserving `backingData` in the simulated cloud backing store for byte-exact hydration).
    @discardableResult
    func plantLegacyPlaceholder(
        forLogicalURL logicalURL: URL,
        backingData: Data,
        reportedBytes: Int64? = nil
    ) throws -> URL {
        let std = logicalURL.standardizedFileURL
        let fm = FileManager.default
        let dir = std.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: std.path) {
            try fm.removeItem(at: std)
        }
        let phURL = SystemICloudDriveProvider.icloudPlaceholderURL(for: std)
        let plistDict: [String: Any] = [
            "NSURLNameKey": std.lastPathComponent,
            "NSURLFileSizeKey": Int(reportedBytes ?? Int64(backingData.count)),
        ]
        let phData = (try? PropertyListSerialization.data(fromPropertyList: plistDict, format: .binary, options: 0))
            ?? Data("icloud-placeholder".utf8)
        try phData.write(to: phURL, options: .atomic)

        let key = Self.canonicalKey(for: std)
        let bytes = reportedBytes ?? Int64(backingData.count)
        lock.withLock {
            cloudBackedDataByPath[key] = backingData
            simulatedDatalessBytesByPath[key] = bytes
            uploadedByPath[key] = true
            uploadingPaths.remove(key)
            downloadProgressByPath.removeValue(forKey: key)
        }
        return phURL
    }

    /// Marks an existing or logical path as simulated APFS `SF_DATALESS` inside the provider state.
    func markSimulatedDataless(
        url: URL,
        backingData: Data? = nil,
        reportedBytes: Int64? = nil
    ) {
        let std = url.standardizedFileURL
        let key = Self.canonicalKey(for: std)
        let resolvedData: Data? = backingData ?? (try? Data(contentsOf: std))
        let bytes = reportedBytes ?? Int64(resolvedData?.count ?? 0)
        lock.withLock {
            if let resolvedData {
                cloudBackedDataByPath[key] = resolvedData
            }
            simulatedDatalessBytesByPath[key] = bytes
            uploadedByPath[key] = true
            uploadingPaths.remove(key)
        }
    }

    /// Plants a controllable peer lease file inside `.trovelib/attachments/sync-leases/<deviceId>.json`.
    @discardableResult
    func plantPeerLease(
        libraryURL: URL,
        deviceId: String,
        hostName: String,
        ageSeconds: TimeInterval,
        appVersion: String = "0.8.0"
    ) throws -> URL {
        let dir = libraryURL.standardizedFileURL
            .appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent("sync-leases", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let tsMs = nowMs - Int64(ageSeconds * 1000.0)
        let doc = CloudSoftLeaseInfo(
            deviceId: deviceId,
            hostName: hostName,
            appVersion: appVersion,
            pid: 99_999,
            updatedAtMs: tsMs
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let data = try enc.encode(doc)
        let leaseURL = dir.appendingPathComponent("\(deviceId).json")
        try data.write(to: leaseURL, options: .atomic)
        return leaseURL
    }

    /// Registers a synthetic `NSFileVersion` conflict version for `targetURL` backed by `conflictSourceURL`.
    @discardableResult
    func registerConflictVersion(
        targetURL: URL,
        conflictSourceURL: URL,
        savingComputerName: String,
        modificationDate: Date = Date()
    ) -> CloudVersionDescriptor {
        let targetKey = Self.canonicalKey(for: targetURL)
        let srcStd = conflictSourceURL.standardizedFileURL
        var st = stat()
        let byteSize: Int64 = (lstat(srcStd.path, &st) == 0) ? Int64(st.st_size) : 0
        let desc = CloudVersionDescriptor(
            id: "sim_nsfv:\(UUID().uuidString.prefix(8)):\(srcStd.lastPathComponent)",
            fileURL: srcStd,
            targetPath: targetURL.standardizedFileURL.path,
            displayName: srcStd.lastPathComponent,
            savingComputerName: savingComputerName,
            modificationDate: modificationDate,
            byteSize: byteSize,
            isConflict: true,
            isResolved: false,
            isNSFileVersion: true
        )
        lock.withLock {
            conflictVersionsByTarget[targetKey, default: []].append(desc)
        }
        return desc
    }

    // MARK: - CloudStorageProvider Conformance

    func isUbiquitousPath(_ url: URL) -> Bool {
        let key = Self.canonicalKey(for: url)
        let rootKey = Self.canonicalKey(for: simulatedCloudDocsRoot)
        if key == rootKey || key.hasPrefix(rootKey + "/") {
            return true
        }
        let low = key.lowercased()
        return low.contains("/library/mobile documents/com~apple~clouddocs")
    }

    func detectProvider(for url: URL) -> (kind: CloudStorageProviderKind, displayName: String, capabilities: CloudProviderCapabilities) {
        let key = Self.canonicalKey(for: url)
        let csRootKey = Self.canonicalKey(for: simulatedCloudStorageRoot)
        if key.hasPrefix(csRootKey + "/") {
            let rest = key.dropFirst(csRootKey.count + 1)
            if let domain = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true).first {
                let (kind, displayName) = FileProviderStorageAdapter.classifyCloudStorageDomain(String(domain))
                return (kind, displayName, .thirdPartyFileProviderDefaults)
            }
        }
        if isUbiquitousPath(url) {
            return (.iCloudDrive, "iCloud Drive", .iCloudDriveDefaults)
        }
        return (.local, "Local", [])
    }

    func isCloudManagedPath(_ url: URL) -> Bool {
        detectProvider(for: url).kind.isFileProvider
    }

    func discoveredCloudRoots() -> [(kind: CloudStorageProviderKind, name: String, rootURL: URL)] {
        var roots: [(kind: CloudStorageProviderKind, name: String, rootURL: URL)] = [
            (.iCloudDrive, "iCloud Drive", simulatedCloudDocsRoot)
        ]
        let fm = FileManager.default
        if fm.fileExists(atPath: simulatedCloudStorageRoot.path),
           let children = try? fm.contentsOfDirectory(
            at: simulatedCloudStorageRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
           )
        {
            let thirdParty = children.compactMap { child -> (kind: CloudStorageProviderKind, name: String, rootURL: URL)? in
                let vals = try? child.resourceValues(forKeys: [.isDirectoryKey])
                guard vals?.isDirectory == true else { return nil }
                let std = child.standardizedFileURL
                let (kind, name) = FileProviderStorageAdapter.classifyCloudStorageDomain(std.lastPathComponent)
                return (kind, name, std)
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

        func scan(_ dir: URL, depth: Int) {
            guard depth <= 2 else { return }
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for item in items {
                let ext = item.pathExtension.lowercased()
                let std = item.standardizedFileURL
                let key = Self.canonicalKey(for: std)
                if ext == "trovelib" || ext == "library" {
                    if seen.insert(key).inserted {
                        found.append(std)
                    }
                    continue
                }
                if depth < 2 {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: std.path, isDirectory: &isDir), isDir.boolValue {
                        scan(std, depth: depth + 1)
                    }
                }
            }
        }

        if fm.fileExists(atPath: simulatedTroveFolder.path) {
            scan(simulatedTroveFolder, depth: 0)
        }
        if fm.fileExists(atPath: simulatedCloudDocsRoot.path) {
            scan(simulatedCloudDocsRoot, depth: 1)
        }
        for root in discoveredCloudRoots() where root.kind != .iCloudDrive {
            let troveSub = root.rootURL.appendingPathComponent("Trove", isDirectory: true)
            if fm.fileExists(atPath: troveSub.path) {
                scan(troveSub, depth: 0)
            }
            scan(root.rootURL, depth: 1)
        }
        return found.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    func isDataless(path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let key = Self.canonicalKey(forPath: path)
        let tracked: Bool = lock.withLock {
            simulatedDatalessBytesByPath[key] != nil
        }
        if tracked {
            return true
        }
        return SystemICloudDriveProvider.fastIsDataless(path: path)
    }

    func residency(for path: String) -> CloudItemResidency {
        guard !path.isEmpty else { return .localOnly }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let key = Self.canonicalKey(for: url)
        let snapshot: (
            hasConflict: Bool,
            dlProgress: Double?,
            simBytes: Int64?,
            backedCount: Int?,
            isUploaded: Bool,
            isUploading: Bool
        ) = lock.withLock {
            let hasConf = !(conflictVersionsByTarget[key]?.filter { !$0.isResolved }.isEmpty ?? true)
            return (
                hasConf,
                downloadProgressByPath[key],
                simulatedDatalessBytesByPath[key],
                cloudBackedDataByPath[key]?.count,
                uploadedByPath[key] ?? true,
                uploadingPaths.contains(key)
            )
        }

        if snapshot.hasConflict {
            return .conflicted
        }
        if let pct = snapshot.dlProgress {
            return .downloading(progress: pct)
        }
        if let bytes = snapshot.simBytes {
            return .cloudOnly(bytes: max(0, bytes))
        }
        if SystemICloudDriveProvider.fastIsDataless(path: path) {
            return .cloudOnly(bytes: Int64(snapshot.backedCount ?? 0))
        }
        if !isCloudManagedPath(url) {
            return .localOnly
        }
        if snapshot.isUploading || !snapshot.isUploaded {
            return .uploading
        }
        return .downloadedSynced
    }

    func startDownloading(url: URL) throws {
        let std = url.standardizedFileURL
        let key = Self.canonicalKey(for: std)

        let (accountOk, delayMs, alreadyLocal): (Bool, UInt64, Bool) = lock.withLock {
            _downloadRequestCountByPath[key, default: 0] += 1
            cancelledDownloadPaths.remove(key)
            if let oldItems = activeDownloadWorkByPath.removeValue(forKey: key) {
                for w in oldItems { w.cancel() }
            }
            let isEvicted = (simulatedDatalessBytesByPath[key] != nil)
                || SystemICloudDriveProvider.fastIsDataless(path: std.path)
            if !isEvicted {
                return (_isAccountAvailable, 0, true)
            }
            downloadProgressByPath[key] = 0.25
            let delay = downloadDelayMsByPath[key] ?? defaultDownloadDelayMs
            return (_isAccountAvailable, delay, false)
        }

        let isICloudTarget = (detectProvider(for: std).kind == .iCloudDrive)
        guard !isICloudTarget || accountOk else {
            lock.withLock { _ = downloadProgressByPath.removeValue(forKey: key) }
            throw ICloudPlatformError.cloudUnavailable("模拟 iCloud 账号未登录")
        }
        if alreadyLocal {
            return
        }

        let midDelayNs = max(15_000_000, (delayMs * 1_000_000) / 2)
        let fullDelayNs = max(35_000_000, delayMs * 1_000_000)

        let midWork = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                guard !self.cancelledDownloadPaths.contains(key),
                      self.downloadProgressByPath[key] != nil
                else { return }
                self.downloadProgressByPath[key] = 0.65
            }
        }

        let doneWork = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let payload: Data? = self.lock.withLock {
                guard !self.cancelledDownloadPaths.contains(key) else {
                    self.downloadProgressByPath.removeValue(forKey: key)
                    self.activeDownloadWorkByPath.removeValue(forKey: key)
                    return nil
                }
                return self.cloudBackedDataByPath[key]
            }
            let cancelledNow: Bool = self.lock.withLock {
                self.cancelledDownloadPaths.contains(key)
            }
            if cancelledNow { return }

            let fm = FileManager.default
            if let payload {
                try? fm.createDirectory(at: std.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? payload.write(to: std, options: .atomic)
            }
            let phURL = SystemICloudDriveProvider.icloudPlaceholderURL(for: std)
            if fm.fileExists(atPath: phURL.path) {
                try? fm.removeItem(at: phURL)
            }

            self.lock.withLock {
                guard !self.cancelledDownloadPaths.contains(key) else {
                    // Race guard: if cancelled right as we finished, revert materialization cleanly.
                    if let backed = self.cloudBackedDataByPath[key] {
                        try? fm.removeItem(at: std)
                        try? Data("icloud-placeholder".utf8).write(to: phURL, options: .atomic)
                        self.simulatedDatalessBytesByPath[key] = Int64(backed.count)
                    }
                    self.downloadProgressByPath.removeValue(forKey: key)
                    self.activeDownloadWorkByPath.removeValue(forKey: key)
                    return
                }
                self.simulatedDatalessBytesByPath.removeValue(forKey: key)
                self.downloadProgressByPath.removeValue(forKey: key)
                self.activeDownloadWorkByPath.removeValue(forKey: key)
                self.uploadedByPath[key] = true
            }
        }

        lock.withLock {
            activeDownloadWorkByPath[key] = [midWork, doneWork]
        }
        downloadQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(midDelayNs)), execute: midWork)
        downloadQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(fullDelayNs)), execute: doneWork)
    }

    func cancelDownload(url: URL) {
        let key = Self.canonicalKey(for: url)
        let worksToCancel: [DispatchWorkItem] = lock.withLock {
            cancelledDownloadPaths.insert(key)
            downloadProgressByPath.removeValue(forKey: key)
            return activeDownloadWorkByPath.removeValue(forKey: key) ?? []
        }
        for w in worksToCancel {
            w.cancel()
        }
    }

    func evictLocalCopy(url: URL) throws {
        let std = url.standardizedFileURL
        let name = std.lastPathComponent
        if SystemICloudDriveProvider.isProtectedCatalogPath(std) {
            throw ICloudPlatformError.catalogEvictionForbidden(name)
        }
        guard isCloudManagedPath(std) else {
            throw ICloudPlatformError.cloudUnavailable("「\(name)」不在模拟云盘目录中")
        }

        let key = Self.canonicalKey(for: std)
        let (isUploaded, isUploading, alreadyEvicted): (Bool, Bool, Bool) = lock.withLock {
            let up = uploadedByPath[key] ?? true
            let uing = uploadingPaths.contains(key)
            let ev = (simulatedDatalessBytesByPath[key] != nil)
                || SystemICloudDriveProvider.fastIsDataless(path: std.path)
            return (up, uing, ev)
        }
        guard isUploaded && !isUploading else {
            throw ICloudPlatformError.notUploadedYet(name)
        }
        if alreadyEvicted {
            return
        }

        let data = (try? Data(contentsOf: std)) ?? Data()
        try plantLegacyPlaceholder(forLogicalURL: std, backingData: data, reportedBytes: Int64(data.count))
    }

    func unresolvedConflictVersions(at url: URL) -> [CloudVersionDescriptor] {
        let key = Self.canonicalKey(for: url)
        return lock.withLock {
            (conflictVersionsByTarget[key] ?? []).filter { !$0.isResolved }
        }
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
        try fm.copyItem(at: version.fileURL, to: destinationURL)
    }

    func markConflictVersionsResolved(at url: URL, keepURL: URL?) throws {
        let std = url.standardizedFileURL
        let key = Self.canonicalKey(for: std)
        let fm = FileManager.default
        if let keepURL, fm.fileExists(atPath: keepURL.path) {
            if fm.fileExists(atPath: std.path) {
                try fm.removeItem(at: std)
            }
            try fm.copyItem(at: keepURL, to: std)
        }
        _ = lock.withLock {
            conflictVersionsByTarget.removeValue(forKey: key)
        }
    }
}

// MARK: - Suite: icloud (10 Deterministic End-to-End iCloud Drive & Tier 2 Safety Probes)

@MainActor
func runICloudSyncProbeSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runICloud01DetectAutoSyncSafeAndBackupExclude(tempRoot: tempRoot),
        await runICloud02EvictedNonDestructiveScanAndAIGuard(tempRoot: tempRoot),
        await runICloud03OnDemandHydrationLightboxAndExport(tempRoot: tempRoot),
        await runICloud04EvictFailClosedUploadGuard(tempRoot: tempRoot),
        await runICloud05GuidedMoveLocalToCloudAndBack(tempRoot: tempRoot),
        await runICloud06MultiDeviceSoftLeaseGuard(tempRoot: tempRoot),
        await runICloud07ConflictMacPatternsAndFileVersionResolve(tempRoot: tempRoot),
        await runICloud08FilePresenterRelinquishAndDeltaReload(tempRoot: tempRoot),
        await runICloud09Tier2EntitlementProbeNoCrash(tempRoot: tempRoot),
        await runICloud10InPlaceRootGuardAndZeroPollution(tempRoot: tempRoot),
        await runICloud11CloudStorageFileProviderParity(tempRoot: tempRoot),
    ]
}

@MainActor
private func icloudMakeDeterministicAppState(provider: SimulatedICloudDriveProvider) -> AppState {
    let st = AppState(cloudProvider: provider)
    st.isLiveUITestMode = true
    return st
}

// MARK: - Case 1: iCloud Detection + Auto Sync-Safe (DELETE, 0 WAL/SHM) + TrovePaths Backup Exclusions

@MainActor
private func runICloud01DetectAutoSyncSafeAndBackupExclude(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "icloud", name: "icloud_detect_auto_sync_safe_and_backup_exclude") {
        let caseDir = tempRoot.appendingPathComponent("icloud_01_detect_syncsafe", isDirectory: true)
        let fm = FileManager.default
        let sim = try SimulatedICloudDriveProvider(rootDir: caseDir)

        // 1. Verify TrovePaths backup exclusions on isolated STATE_DIR
        let stateRoot = TrovePaths.stateRoot()
        _ = TrovePaths.nativeThumbCacheDir()
        _ = TrovePaths.modelsDir()
        _ = TrovePaths.indexCacheDir()
        _ = TrovePaths.semanticDir()
        _ = TrovePaths.faceCacheDir()
        _ = TrovePaths.visionDir()
        _ = TrovePaths.clipboardStagingDir()
        _ = TrovePaths.logsDir()
        let backupsDir = stateRoot.appendingPathComponent("backups", isDirectory: true)
        let inplaceDir = stateRoot.appendingPathComponent("inplace", isDirectory: true)
        try? fm.createDirectory(at: backupsDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: inplaceDir, withIntermediateDirectories: true)
        TrovePaths.applyBackupExclusionsIfNeeded(force: true)

        var excludedMissing: [String] = []
        for sub in TrovePaths.backupExcludedSubdirectoryNames {
            let dirURL = stateRoot.appendingPathComponent(sub, isDirectory: true)
            let isExcl = (try? dirURL.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup ?? false
            if !isExcl { excludedMissing.append(sub) }
        }
        let backupsStillBackedUp = ((try? backupsDir.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup ?? false) == false
        let inplaceStillBackedUp = ((try? inplaceDir.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup ?? false) == false

        // 2. Create managed `.trovelib` under simulated iCloud Drive -> verify discovery + auto Sync-Safe
        let cloudLibURL = sim.simulatedTroveFolder.appendingPathComponent("CloudStudio.trovelib", isDirectory: true)
        let createRes = TroveLibraryHandle.createManagedLibrary(path: cloudLibURL.path, name: "CloudStudio")
        let createOk = (createRes?["status"] as? String) == "success"
        let discovered = sim.discoverCloudLibraries()
        let discoveredOk = discovered.contains { SimulatedICloudDriveProvider.canonicalKey(for: $0) == SimulatedICloudDriveProvider.canonicalKey(for: cloudLibURL) }

        let st = icloudMakeDeterministicAppState(provider: sim)
        defer { st.shutdownSession(synchronousCheckpoint: true) }

        st.openLibrary(path: cloudLibURL.path)
        let opened = await E2EProbeUtil.waitUntil(timeout: 5.0) { st.libHandle != nil && !st.isLoadingLibrary }
        _ = await E2EProbeUtil.waitUntil(timeout: 2.0) { st.isICloudLibrary && st.syncSafeMode }

        let catalogPath = cloudLibURL.appendingPathComponent("catalog.sqlite").path
        let journalMode = (E2EProbeUtil.sqliteScalarString(dbPath: catalogPath, sql: "PRAGMA journal_mode;") ?? "").lowercased()
        let walExists = fm.fileExists(atPath: catalogPath + "-wal")
        let shmExists = fm.fileExists(atPath: catalogPath + "-shm")
        let syncStatus = st.libHandle?.syncStatus()

        let passed = createOk && discoveredOk && opened
            && st.isICloudLibrary
            && st.isCloudSyncedPath
            && st.syncSafeMode
            && (syncStatus?.syncSafeMode == true)
            && (syncStatus?.isCloudPath == true)
            && journalMode == "delete"
            && !walExists && !shmExists
            && excludedMissing.isEmpty
            && backupsStillBackedUp
            && inplaceStillBackedUp

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "iCloud .trovelib detected (provider=\(st.cloudProviderName)), auto Sync-Safe journal_mode=delete, 0 -wal/-shm, \(TrovePaths.backupExcludedSubdirectoryNames.count) cache dirs excluded from backup (backups/inplace preserved)"
                : "createOk=\(createOk) discovered=\(discoveredOk) opened=\(opened) isICloud=\(st.isICloudLibrary) syncSafe=\(st.syncSafeMode) journal=\(journalMode) wal=\(walExists) shm=\(shmExists) missingExcl=\(excludedMissing) backupsOk=\(backupsStillBackedUp) inplaceOk=\(inplaceStillBackedUp)",
            metrics: [
                "excluded_cache_dirs": TrovePaths.backupExcludedSubdirectoryNames.count - excludedMissing.count,
                "wal_exists": walExists ? 1 : 0,
                "shm_exists": shmExists ? 1 : 0,
            ]
        )
    }
}

// MARK: - Case 2: Evicted Non-Destructive Scan (In-Place & .trovelib) + Passive Reader / AI 0-Download Guard

@MainActor
private func runICloud02EvictedNonDestructiveScanAndAIGuard(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "icloud", name: "icloud_evicted_non_destructive_scan_and_ai_guard") {
        let caseDir = tempRoot.appendingPathComponent("icloud_02_evicted_scan_ai", isDirectory: true)
        let fm = FileManager.default

        let sim = try SimulatedICloudDriveProvider(rootDir: caseDir)
        let pngA = try E2EProbeUtil.unwrap(E2EProbeUtil.encodeImageData(width: 96, height: 64, r: 210, g: 70, b: 60, type: .png), "setup failed")
        let pngB = try E2EProbeUtil.unwrap(E2EProbeUtil.encodeImageData(width: 80, height: 80, r: 60, g: 180, b: 90, type: .png), "setup failed")
        let pngC = try E2EProbeUtil.unwrap(E2EProbeUtil.encodeImageData(width: 112, height: 72, r: 50, g: 110, b: 225, type: .png), "setup failed")

        // Part A: In-Place folder under simulated iCloud Drive with pre-mount & post-mount `.icloud` placeholders
        let shootDir = sim.simulatedTroveFolder.appendingPathComponent("InPlaceCloudShoot", isDirectory: true)
        try? fm.createDirectory(at: shootDir, withIntermediateDirectories: true)
        let localFile = shootDir.appendingPathComponent("local_stay.png")
        let evictedPreFile = shootDir.appendingPathComponent("evicted_pre.png")
        let evictedPostFile = shootDir.appendingPathComponent("evicted_post.png")
        try? pngA.write(to: localFile)
        try? pngC.write(to: evictedPostFile)
        _ = try? sim.plantLegacyPlaceholder(forLogicalURL: evictedPreFile, backingData: pngB)

        let ipState = icloudMakeDeterministicAppState(provider: sim)
        let mountRes = await ipState.mountInPlaceFolder(path: shootDir.path, name: "InPlaceCloudShoot")
        let mountOk: Bool = {
            if case .success = mountRes { return true }
            return false
        }()
        let countAfterMount = ipState.totalItems
        let missingAfterMount = ipState.missingCount

        // Evict a previously-local known file into `.icloud`, then run full reconcile -> MUST NOT become is_missing=1
        _ = try? sim.plantLegacyPlaceholder(forLogicalURL: evictedPostFile, backingData: pngC)
        _ = await ipState.reconcileInPlaceLibrary(changedPaths: [], fullScan: true, silent: true)
        ipState.refreshCloudStatus(silent: true)
        let ipEvictedSettled = await E2EProbeUtil.waitUntil(timeout: 3.0) { ipState.cloudOnlyCount >= 2 }
        let ipMissingAfterReconcile = ipState.missingCount
        let ipCountAfterReconcile = ipState.totalItems
        let ipCloudOnlyCount = ipState.cloudOnlyCount
        ipState.shutdownSession(synchronousCheckpoint: true)

        // Part B: `.trovelib` evicted media + passive readers / AI download-storm gates (0 startDownloading calls!)
        let managedLibURL = sim.simulatedTroveFolder.appendingPathComponent("EvictedGuard.trovelib", isDirectory: true)
        let seedDir = try E2EProbeUtil.makeTempDir("ManagedSeeds", under: caseDir)
        let s1 = seedDir.appendingPathComponent("managed_local.png")
        let s2 = seedDir.appendingPathComponent("managed_evicted.png")
        let s3 = seedDir.appendingPathComponent("managed_sim_dataless.png")
        try? pngA.write(to: s1)
        try? pngB.write(to: s2)
        try? pngC.write(to: s3)

        let (st, lib) = try await E2EProbeUtil.openManagedAppState(
            at: managedLibURL, name: "EvictedGuard", cloudProvider: sim, timeout: 5.0
        )
        defer { st.shutdownSession(synchronousCheckpoint: true) }

        let imp = lib.runAction(
            name: "import.files",
            params: ["paths": [s1.path, s2.path, s3.path]],
            dryRun: false,
            journalDir: st.journalDir
        )
        try E2EProbeUtil.expect((imp?["status"] as? String) == "success" && lib.itemCount == 3, "failed importing managed seeds: count=\(lib.itemCount)")
        st.refreshSummary()

        var pathByName: [String: (id: String, path: String)] = [:]
        for i in 0..<lib.itemCount {
            let idx = UInt32(i)
            if let brief = lib.itemBrief(itemIdx: idx), let p = lib.originalPath(itemIdx: idx) {
                pathByName[brief.name] = (brief.id, p)
            }
        }
        let evictedEntry = try E2EProbeUtil.unwrap(pathByName["managed_evicted"], "could not locate imported item paths: \(pathByName.keys)")
        let simDatalessEntry = try E2EProbeUtil.unwrap(pathByName["managed_sim_dataless"], "could not locate imported item paths: \(pathByName.keys)")

        // Plant real `.icloud` placeholder for item 2 + simulated SF_DATALESS marker for item 3
        let evictedURL = URL(fileURLWithPath: evictedEntry.path)
        let evictedBytes = (try? Data(contentsOf: evictedURL)) ?? pngB
        _ = try? sim.plantLegacyPlaceholder(forLogicalURL: evictedURL, backingData: evictedBytes)
        sim.markSimulatedDataless(url: URL(fileURLWithPath: simDatalessEntry.path), backingData: pngC)
        sim.resetDownloadCounters()

        st.refreshCloudStatus(silent: true)
        let managedEvictedSettled = await E2EProbeUtil.waitUntil(timeout: 3.0) { st.cloudOnlyCount >= 1 }

        // Exercise ALL passive readers & AI download-storm gates against the evicted item!
        let platformDataless = ICloudPlatformService.isDataless(path: evictedEntry.path)
        let providerSimDataless = sim.isDataless(path: simDatalessEntry.path)
        let aiPreferredNil = (AICoreMLSupport.preferredLocalAssetPath(primary: evictedEntry.path, fallback: nil, skipDataless: true) == nil)
        let aiLoadNil = (AICoreMLSupport.loadCGImage(path: evictedEntry.path, maxSide: 256) == nil)
        let pipelinePickNil: Bool = {
            guard let pipe = st.mediaPipeline else { return true }
            let pick = pipe.chooseImageSourcePath(
                thumbPath: evictedEntry.path,
                originalPath: evictedEntry.path,
                bucketPx: 512,
                thumbMaxDimHint: 0,
                mediaKind: MediaKind.image.rawValue
            )
            return pick.chosenPath == nil
        }()
        let videoSkimSafe: Bool = {
            guard let dev = MTLCreateSystemDefaultDevice() else { return true }
            let skim = VideoSkimCache(device: dev)
            skim.noteVideoHover(itemId: evictedEntry.id) { evictedEntry.path }
            skim.stopLiveVideoHover()
            return true
        }()

        // Exercise BackgroundAIQueue gate (auto-OCR enabled, skips dataless without downloading)
        let bgGateDefault = TroveBackgroundScheduler.shouldSkipCloudOnlyAssets
        st.backgroundAIQueue.isEnabled = true
        st.backgroundAIQueue.autoOCREnabled = true
        st.backgroundAIQueue.autoSemanticEnabled = false
        st.backgroundAIQueue.autoFaceEnabled = false
        st.backgroundAIQueue.enqueue(itemIds: [evictedEntry.id], appState: st)
        _ = await E2EProbeUtil.waitUntil(timeout: 2.0) { !st.backgroundAIQueue.hasPendingWork }
        st.backgroundAIQueue.cancelAll()

        let downloadsTriggered = sim.totalDownloadRequests
        let stillNotMaterialized = !fm.fileExists(atPath: evictedEntry.path) && ICloudPlatformService.isDataless(path: evictedEntry.path)

        let passed = mountOk
            && countAfterMount == 3 && missingAfterMount == 0
            && ipCountAfterReconcile == 3 && ipMissingAfterReconcile == 0
            && ipEvictedSettled && ipCloudOnlyCount >= 2
            && managedEvictedSettled && st.cloudOnlyCount >= 1
            && platformDataless && providerSimDataless
            && aiPreferredNil && aiLoadNil && pipelinePickNil && videoSkimSafe
            && bgGateDefault
            && downloadsTriggered == 0 && stillNotMaterialized

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "In-Place kept 3 items (missing=0, cloudOnly=\(ipCloudOnlyCount)) across pre/post .icloud eviction; .trovelib cloudOnly=\(st.cloudOnlyCount); passive readers & BackgroundAIQueue triggered 0 downloads"
                : "mountOk=\(mountOk) ipCnt=\(countAfterMount)->\(ipCountAfterReconcile) ipMiss=\(missingAfterMount)->\(ipMissingAfterReconcile) ipCloud=\(ipCloudOnlyCount) mCloud=\(st.cloudOnlyCount) gates=(plat:\(platformDataless),sim:\(providerSimDataless),aiPref:\(aiPreferredNil),aiLoad:\(aiLoadNil),pipe:\(pipelinePickNil),bg:\(bgGateDefault)) dl=\(downloadsTriggered) stillEvicted=\(stillNotMaterialized)",
            metrics: [
                "inplace_items": ipCountAfterReconcile,
                "inplace_missing": ipMissingAfterReconcile,
                "inplace_cloud_only": ipCloudOnlyCount,
                "managed_cloud_only": st.cloudOnlyCount,
                "passive_download_requests": downloadsTriggered,
            ]
        )
    }
}

// MARK: - Case 3: On-Demand Hydration (Single Lightbox + Mid-Download Cancel + Export Preflight & Byte-Identical Export)

@MainActor
private func runICloud03OnDemandHydrationLightboxAndExport(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "icloud", name: "icloud_on_demand_hydration_lightbox_and_export") {
        let caseDir = tempRoot.appendingPathComponent("icloud_03_hydration_export", isDirectory: true)
        let exportOutDir = try E2EProbeUtil.makeTempDir("ExportedOut", under: caseDir)
        let seedsDir = try E2EProbeUtil.makeTempDir("Seeds", under: caseDir)
        let fm = FileManager.default

        let sim = try SimulatedICloudDriveProvider(rootDir: caseDir)
        let dataA = try E2EProbeUtil.unwrap(E2EProbeUtil.encodeImageData(width: 96, height: 64, r: 220, g: 55, b: 45, type: .png), "setup failed")
        let dataB = try E2EProbeUtil.unwrap(E2EProbeUtil.encodeImageData(width: 88, height: 88, r: 45, g: 195, b: 85, type: .png), "setup failed")
        let dataC = try E2EProbeUtil.unwrap(E2EProbeUtil.encodeImageData(width: 120, height: 76, r: 50, g: 95, b: 230, type: .png), "setup failed")

        let seedA = seedsDir.appendingPathComponent("hydrate_alpha.png")
        let seedB = seedsDir.appendingPathComponent("hydrate_beta.png")
        let seedC = seedsDir.appendingPathComponent("hydrate_gamma.png")
        try? dataA.write(to: seedA)
        try? dataB.write(to: seedB)
        try? dataC.write(to: seedC)

        let libURL = sim.simulatedTroveFolder.appendingPathComponent("HydrationVault.trovelib", isDirectory: true)
        let (st, lib) = try await E2EProbeUtil.openManagedAppState(
            at: libURL, name: "HydrationVault", cloudProvider: sim, timeout: 5.0
        )
        defer { st.shutdownSession(synchronousCheckpoint: true) }

        let imp = lib.runAction(
            name: "import.files",
            params: ["paths": [seedA.path, seedB.path, seedC.path]],
            dryRun: false,
            journalDir: st.journalDir
        )
        try E2EProbeUtil.expect((imp?["status"] as? String) == "success" && lib.itemCount == 3, "import failed: count=\(lib.itemCount)")
        st.refreshSummary()

        var entries: [String: (id: String, url: URL, bytes: Data)] = [:]
        for i in 0..<lib.itemCount {
            let idx = UInt32(i)
            if let b = lib.itemBrief(itemIdx: idx), let p = lib.originalPath(itemIdx: idx) {
                let u = URL(fileURLWithPath: p)
                entries[b.name] = (b.id, u, (try? Data(contentsOf: u)) ?? Data())
            }
        }
        let eA = try E2EProbeUtil.unwrap(entries["hydrate_alpha"], "missing imported items: \(entries.keys)")
        let eB = try E2EProbeUtil.unwrap(entries["hydrate_beta"], "missing imported items: \(entries.keys)")
        let eC = try E2EProbeUtil.unwrap(entries["hydrate_gamma"], "missing imported items: \(entries.keys)")

        // Evict all 3 to cloud-only placeholders
        for item in [eA, eB, eC] {
            _ = try? sim.plantLegacyPlaceholder(forLogicalURL: item.url, backingData: item.bytes)
        }
        sim.resetDownloadCounters()
        st.refreshCloudStatus(silent: true)
        _ = await E2EProbeUtil.waitUntil(timeout: 3.0) { st.cloudOnlyCount == 3 }
        let initialCloudOnlyOk = (st.cloudOnlyCount == 3) && st.cloudResidency(forItemId: eA.id).isCloudOnly

        // A) The inspector and lightbox await the same transfer and both receive its result.
        sim.setDownloadDelay(ms: 140, for: eA.url)
        var sawDownloadingState = false
        let priorHydrationLogs = st.cloudSyncLogs.filter { $0.category == "hydrate" }.count
        let alphaTask = Task { @MainActor in await st.hydrateItem(id: eA.id) }
        let inspectorTask = Task { @MainActor in await st.hydrateItem(id: eA.id) }
        _ = await E2EProbeUtil.waitUntil(timeout: 1.0, pollInterval: 0.01) {
            if st.cloudResidency(forItemId: eA.id).isDownloading {
                sawDownloadingState = true
                return true
            }
            return !sim.isDataless(path: eA.url.path)
        }
        let alphaHydrated = await alphaTask.value
        let inspectorHydrated = await inspectorTask.value
        let emitted = st.cloudSyncLogs.filter { $0.category == "hydrate" }.dropFirst(priorHydrationLogs)
        try E2EProbeUtil.expect(
            alphaHydrated && inspectorHydrated && emitted.count == 2 && st.cloudOnlyCount == 2,
            "Shared download results=\(alphaHydrated)/\(inspectorHydrated), events=\(emitted.count), remaining=\(st.cloudOnlyCount)"
        )
        let alphaResidencySynced = (st.cloudResidency(forItemId: eA.id) == .downloadedSynced)
        let alphaBytesMatch = ((try? Data(contentsOf: eA.url)) == eA.bytes)
        let alphaReqCount = sim.downloadRequestCount(forPath: eA.url.path)

        // B) Mid-download cancellation cleanly aborts & leaves file unmaterialized
        sim.setDownloadDelay(ms: 1500, for: eB.url)
        let betaTask = Task { @MainActor in await st.hydrateItem(id: eB.id) }
        let betaStarted = await E2EProbeUtil.waitUntil(timeout: 1.5, pollInterval: 0.01) {
            st.cloudHydration.activeItemIds.contains(eB.id)
        }
        st.cancelHydration(ids: [eB.id])
        let betaCancelledResult = await betaTask.value
        try? await Task.sleep(nanoseconds: 120_000_000)
        let betaCleanedUp = betaStarted
            && !betaCancelledResult
            && !st.cloudHydration.activeItemIds.contains(eB.id)
            && sim.isDataless(path: eB.url.path)
            && !fm.fileExists(atPath: eB.url.path)

        // C) Export preflight (dryRun: true) detects 2 dataless items -> hydrateItems -> byte-identical export
        let expReq = ExportTransformRequest(outDir: exportOutDir, format: .original, colorProfile: "preserve")
        let dryRes = lib.exportTransform(ids: [eB.id, eC.id], request: expReq, dryRun: true)
        let dryData = (dryRes?["data"] as? [String: Any]) ?? dryRes
        let dryDatalessItems = (dryData?["datalessItems"] as? [[String: Any]]) ?? []
        let dryDatalessBytes = (dryData?["datalessBytes"] as? NSNumber)?.int64Value ?? 0
        let preflightOk = (dryDatalessItems.count == 2) && (dryDatalessBytes > 0)

        sim.setDownloadDelay(ms: 80, for: eB.url)
        sim.setDownloadDelay(ms: 80, for: eC.url)
        let batchRes = await st.hydrateItems(ids: [eB.id, eC.id])
        let batchOk = (batchRes.succeeded == 2 && batchRes.failed == 0)
            && (st.cloudResidency(forItemId: eB.id) == .downloadedSynced)
            && (st.cloudResidency(forItemId: eC.id) == .downloadedSynced)

        let expRes = TroveLibraryHandle.parseExportTransformResult(
            from: lib.exportTransform(ids: [eB.id, eC.id], request: expReq, dryRun: false)
        )
        var exportByteExact = false
        if let expRes, expRes.exportedCount == 2 {
            let exportedById = Dictionary(uniqueKeysWithValues: expRes.items.map { ($0.id, $0.targetPath) })
            if let pB = exportedById[eB.id], let pC = exportedById[eC.id],
               let outB = try? Data(contentsOf: URL(fileURLWithPath: pB)),
               let outC = try? Data(contentsOf: URL(fileURLWithPath: pC))
            {
                exportByteExact = (outB == eB.bytes) && (outC == eC.bytes)
            }
        }

        // D) Reuse the same item ID and URL with a different library handle while the
        // first provider request is in flight. The old completion cannot retire the new one.
        let otherURL = sim.simulatedTroveFolder.appendingPathComponent("NextVault.trovelib", isDirectory: true)
        let (other, otherLib) = try await E2EProbeUtil.openManagedAppState(
            at: otherURL, name: "NextVault", cloudProvider: sim
        )
        defer { other.shutdownSession(synchronousCheckpoint: true) }
        let sharedURL = sim.simulatedTroveFolder.appendingPathComponent("shared.png")
        try sim.plantLegacyPlaceholder(forLogicalURL: sharedURL, backingData: dataA)
        sim.setDownloadDelay(ms: 30_000, for: sharedURL)
        let old = ICloudHydrationManager.Target(library: ObjectIdentifier(lib), itemId: eA.id, path: sharedURL.path)
        let current = ICloudHydrationManager.Target(library: ObjectIdentifier(otherLib), itemId: eA.id, path: sharedURL.path)
        let manager = st.cloudHydration
        var deliveries: [ICloudHydrationManager.Target] = []
        let oldTask = Task { @MainActor in
            await manager.hydrate(
                target: old, provider: sim,
                onFinish: { target, _ in deliveries.append(target) },
                onResidencyUpdate: { _, _ in }
            )
        }
        let oldStarted = await E2EProbeUtil.waitUntil(timeout: 2) {
            sim.downloadRequestCount(forPath: sharedURL.path) > 0
        }
        try E2EProbeUtil.expect(oldStarted, "first library download did not start")
        sim.setDownloadDelay(ms: 80, for: sharedURL)
        let currentResult = await manager.hydrate(
            target: current, provider: sim,
            onFinish: { target, _ in deliveries.append(target) },
            onResidencyUpdate: { _, _ in }
        )
        let staleResult = await oldTask.value
        try E2EProbeUtil.expect(
            !staleResult && currentResult && deliveries == [current] && !manager.isHydrating
                && (try? Data(contentsOf: sharedURL)) == dataA,
            "a stale transfer completed for another library sharing an item ID and source path"
        )

        let passed = initialCloudOnlyOk
            && alphaHydrated && alphaResidencySynced && alphaBytesMatch && alphaReqCount == 1
            && betaCleanedUp
            && preflightOk && batchOk && exportByteExact

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Single hydration->.downloadedSynced (progressObserved=\(sawDownloadingState)), mid-download cancel cleaned up, export dryRun flagged 2 dataless items (\(dryDatalessBytes)B), batch hydrated & exported byte-identical originals"
                : "initCloud=\(initialCloudOnlyOk) alpha=(ok:\(alphaHydrated),sync:\(alphaResidencySynced),bytes:\(alphaBytesMatch),reqs:\(alphaReqCount)) cancelOk=\(betaCleanedUp) preflight=(\(preflightOk),cnt:\(dryDatalessItems.count),bytes:\(dryDatalessBytes)) batch=\(batchOk) exportExact=\(exportByteExact)",
            metrics: [
                "preflight_dataless_items": dryDatalessItems.count,
                "preflight_dataless_bytes": dryDatalessBytes,
                "batch_hydrated": batchRes.succeeded,
                "saw_progress": sawDownloadingState ? 1 : 0,
            ]
        )
    }
}

// MARK: - Case 4: Evict Fail-Closed Upload Guard + Hard-Block catalog.sqlite / manifest.json

@MainActor
private func runICloud04EvictFailClosedUploadGuard(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "icloud", name: "icloud_evict_fail_closed_upload_guard") {
        let caseDir = tempRoot.appendingPathComponent("icloud_04_evict_guard", isDirectory: true)
        let seedsDir = try E2EProbeUtil.makeTempDir("Seeds", under: caseDir)
        let fm = FileManager.default
        let sim = try SimulatedICloudDriveProvider(rootDir: caseDir)

        let sUploaded = seedsDir.appendingPathComponent("uploaded_ok.png")
        let sPending = seedsDir.appendingPathComponent("pending_upload.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: sUploaded, width: 64, height: 64, r: 80, g: 190, b: 120, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: sPending, width: 64, height: 64, r: 210, g: 120, b: 50, type: .png),
            "failed generating seed PNGs"
        )

        let libURL = sim.simulatedTroveFolder.appendingPathComponent("EvictGuard.trovelib", isDirectory: true)
        let (st, lib) = try await E2EProbeUtil.openManagedAppState(
            at: libURL, name: "EvictGuard", cloudProvider: sim, timeout: 5.0
        )
        defer { st.shutdownSession(synchronousCheckpoint: true) }

        _ = lib.runAction(
            name: "import.files",
            params: ["paths": [sUploaded.path, sPending.path]],
            dryRun: false,
            journalDir: st.journalDir
        )
        st.refreshSummary()

        var byName: [String: (id: String, url: URL)] = [:]
        for i in 0..<lib.itemCount {
            let idx = UInt32(i)
            if let b = lib.itemBrief(itemIdx: idx), let p = lib.originalPath(itemIdx: idx) {
                byName[b.name] = (b.id, URL(fileURLWithPath: p))
            }
        }
        let uploaded = try E2EProbeUtil.unwrap(byName["uploaded_ok"], "failed resolving imported items: \(byName.keys)")
        let pending = try E2EProbeUtil.unwrap(byName["pending_upload"], "failed resolving imported items: \(byName.keys)")

        sim.setUploadState(for: pending.url, isUploaded: false, isUploading: true)
        sim.setUploadState(for: uploaded.url, isUploaded: true, isUploading: false)

        // 1. Un-uploaded item MUST be rejected (file stays safely on disk)
        let unuploadedRes = await st.evictItems(ids: [pending.id])
        let unuploadedBlocked = (unuploadedRes.evicted == 0)
            && (unuploadedRes.skipped == 1)
            && (unuploadedRes.firstError != nil)
            && fm.fileExists(atPath: pending.url.path)
            && !sim.isDataless(path: pending.url.path)

        // 2. catalog.sqlite & manifest.json MUST be hard-blocked on BOTH simulated & system providers
        let catalogURL = libURL.appendingPathComponent("catalog.sqlite")
        let manifestURL = libURL.appendingPathComponent("manifest.json")
        func throwsCatalogForbidden(_ provider: CloudStorageProvider, _ url: URL) -> Bool {
            do {
                try provider.evictLocalCopy(url: url)
                return false
            } catch ICloudPlatformError.catalogEvictionForbidden {
                return true
            } catch {
                return false
            }
        }
        let simCatalogBlocked = throwsCatalogForbidden(sim, catalogURL)
        let simManifestBlocked = throwsCatalogForbidden(sim, manifestURL)
        let sysCatalogBlocked = throwsCatalogForbidden(SystemICloudDriveProvider.shared, catalogURL)
        let sysManifestBlocked = throwsCatalogForbidden(SystemICloudDriveProvider.shared, manifestURL)
        let coreFilesIntact = fm.fileExists(atPath: catalogURL.path) && fm.fileExists(atPath: manifestURL.path)

        // 3. Uploaded media succeeds and updates residency to .cloudOnly
        let uploadedRes = await st.evictItems(ids: [uploaded.id])
        let uploadedEvictedOk = (uploadedRes.evicted == 1)
            && (uploadedRes.skipped == 0)
            && st.cloudResidency(forItemId: uploaded.id).isCloudOnly
            && sim.isDataless(path: uploaded.url.path)
            && !fm.fileExists(atPath: uploaded.url.path)

        let passed = unuploadedBlocked
            && simCatalogBlocked && simManifestBlocked
            && sysCatalogBlocked && sysManifestBlocked
            && coreFilesIntact
            && uploadedEvictedOk

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Un-uploaded item rejected safely on disk; catalog.sqlite & manifest.json hard-blocked (sim+system); uploaded media evicted to .cloudOnly"
                : "unuploadedBlocked=\(unuploadedBlocked) catalogBlocked=(sim:\(simCatalogBlocked),sys:\(sysCatalogBlocked)) manifestBlocked=(sim:\(simManifestBlocked),sys:\(sysManifestBlocked)) intact=\(coreFilesIntact) uploadedEvicted=\(uploadedEvictedOk)",
            metrics: [
                "unuploaded_skipped": unuploadedRes.skipped,
                "uploaded_evicted": uploadedRes.evicted,
            ]
        )
    }
}

// MARK: - Case 5: Guided Move Local <-> iCloud Drive (WAL Checkpoint, Sync-Safe, library_id, Integrity, Keep Source)

@MainActor
private func runICloud05GuidedMoveLocalToCloudAndBack(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "icloud", name: "icloud_guided_move_local_to_cloud_and_back") {
        let caseDir = tempRoot.appendingPathComponent("icloud_05_guided_move", isDirectory: true)
        let localDir = try E2EProbeUtil.makeTempDir("LocalOrigin", under: caseDir)
        let localReturnDir = try E2EProbeUtil.makeTempDir("LocalReturned", under: caseDir)
        let seedsDir = try E2EProbeUtil.makeTempDir("Seeds", under: caseDir)
        let fm = FileManager.default
        let sim = try SimulatedICloudDriveProvider(rootDir: caseDir)

        var seedPaths: [String] = []
        for i in 0..<4 {
            let u = seedsDir.appendingPathComponent("move_\(i).png")
            try E2EProbeUtil.expect(
                E2EProbeUtil.writeSyntheticImage(
                    to: u, width: 64 + i * 8, height: 64,
                    r: UInt8(50 + i * 40), g: UInt8(180 - i * 25), b: UInt8(100 + i * 30),
                    type: .png
                ),
                "failed generating seed PNG \(i)"
            )
            seedPaths.append(u.path)
        }

        let localLibURL = localDir.appendingPathComponent("GuidedVault.trovelib", isDirectory: true)
        let (st, initLib) = try await E2EProbeUtil.openManagedAppState(
            at: localLibURL, name: "GuidedVault", cloudProvider: sim, timeout: 5.0
        )
        defer { st.shutdownSession(synchronousCheckpoint: true) }

        _ = initLib.runAction(name: "import.files", params: ["paths": seedPaths], dryRun: false, journalDir: st.journalDir)
        st.refreshSummary()
        let origLibKey = (initLib.summaryDict()?["library_key"] as? String) ?? ""
        let startsLocalOk = !st.isICloudLibrary && !st.syncSafeMode && st.totalItems == 4 && origLibKey.hasPrefix("trv_")

        // A) Move Local -> iCloud Drive (`keepSourceBackup: true`)
        let moveToCloudRes = await st.migrateActiveLibrary(
            toICloud: true,
            destinationDir: sim.defaultTroveCloudFolderURL,
            keepSourceBackup: true
        )
        guard case .success(let cloudURL) = moveToCloudRes else {
            throw ProbeFailure("Local -> iCloud migration failed: \(String(describing: moveToCloudRes))")
        }
        _ = await E2EProbeUtil.waitUntil(timeout: 3.0) { st.isICloudLibrary && st.syncSafeMode }

        let cloudKey = (st.libHandle?.summaryDict()?["library_key"] as? String) ?? ""
        let cloudCatalog = cloudURL.appendingPathComponent("catalog.sqlite").path
        let cloudJournal = (E2EProbeUtil.sqliteScalarString(dbPath: cloudCatalog, sql: "PRAGMA journal_mode;") ?? "").lowercased()
        let cloudIntegrity = E2EProbeUtil.sqliteIntegrityCheckOk(dbPath: cloudCatalog)
        let cloudNoWalShm = !fm.fileExists(atPath: cloudCatalog + "-wal") && !fm.fileExists(atPath: cloudCatalog + "-shm")
        let localSourcePreserved = fm.fileExists(atPath: localLibURL.appendingPathComponent("catalog.sqlite").path)
        let toCloudOk = st.isICloudLibrary
            && st.syncSafeMode
            && st.totalItems == 4
            && cloudKey == origLibKey
            && cloudJournal == "delete"
            && cloudIntegrity
            && cloudNoWalShm
            && localSourcePreserved

        // B) Move iCloud Drive -> Local (`keepSourceBackup: true`)
        let moveToLocalRes = await st.migrateActiveLibrary(
            toICloud: false,
            destinationDir: localReturnDir,
            keepSourceBackup: true
        )
        guard case .success(let backURL) = moveToLocalRes else {
            throw ProbeFailure("iCloud -> Local migration failed: \(String(describing: moveToLocalRes))")
        }

        let backKey = (st.libHandle?.summaryDict()?["library_key"] as? String) ?? ""
        let backCatalog = backURL.appendingPathComponent("catalog.sqlite").path
        let backIntegrity = E2EProbeUtil.sqliteIntegrityCheckOk(dbPath: backCatalog)
        let cloudSourcePreserved = fm.fileExists(atPath: cloudCatalog)
        let toLocalOk = !st.isICloudLibrary
            && st.totalItems == 4
            && backKey == origLibKey
            && backIntegrity
            && cloudSourcePreserved

        let passed = startsLocalOk && toCloudOk && toLocalOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Guided round-trip Local->iCloud->Local preserved library_id=\(origLibKey), 4 items, Sync-Safe DELETE in cloud, integrity=ok, sources untouched"
                : "startsLocal=\(startsLocalOk) toCloud=\(toCloudOk)(ic:\(st.isICloudLibrary),ss:\(st.syncSafeMode),j:\(cloudJournal),int:\(cloudIntegrity),noWal:\(cloudNoWalShm),src:\(localSourcePreserved)) toLocal=\(toLocalOk)(keyEq:\(backKey == origLibKey),int:\(backIntegrity),src:\(cloudSourcePreserved))",
            metrics: [
                "item_count": st.totalItems,
                "library_id_preserved": (cloudKey == origLibKey && backKey == origLibKey) ? 1 : 0,
            ]
        )
    }
}

// MARK: - Case 6: Multi-Device Soft Lease Guard (Fresh <90s RO + Bilingual Message + TakeOver + Stale >90s Recovery)

@MainActor
private func runICloud06MultiDeviceSoftLeaseGuard(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "icloud", name: "icloud_multi_device_soft_lease_guard") {
        let caseDir = tempRoot.appendingPathComponent("icloud_06_soft_lease", isDirectory: true)
        let seedsDir = try E2EProbeUtil.makeTempDir("Seeds", under: caseDir)
        let fm = FileManager.default

        let savedPref = TroveL10n.preference
        defer { TroveL10n.preference = savedPref }

        let sim = try SimulatedICloudDriveProvider(rootDir: caseDir)
        let seedImg = seedsDir.appendingPathComponent("lease_item.png")
        _ = E2EProbeUtil.writeSyntheticImage(to: seedImg, width: 64, height: 64, r: 90, g: 130, b: 220, type: .png)
        let libURL = sim.simulatedTroveFolder.appendingPathComponent("LeaseVault.trovelib", isDirectory: true)
        _ = TroveLibraryHandle.createManagedLibrary(path: libURL.path, name: "LeaseVault")

        // Seed 1 item before testing leases
        if let seedLib = TroveLibraryHandle(path: libURL.path, cacheDir: caseDir.appendingPathComponent("seed_cache").path) {
            _ = seedLib.runAction(name: "import.files", params: ["paths": [seedImg.path]], dryRun: false, journalDir: nil)
        }

        // A) Plant fresh peer lease (< 90s)
        let peerHost = "MacBook-Pro-Studio"
        _ = try? sim.plantPeerLease(libraryURL: libURL, deviceId: "mac_remote_peer_fresh", hostName: peerHost, ageSeconds: 15.0)

        let st1 = icloudMakeDeterministicAppState(provider: sim)
        st1.openLibrary(path: libURL.path)
        let opened1 = await E2EProbeUtil.waitUntil(timeout: 5.0) { st1.libHandle != nil && !st1.isLoadingLibrary }
        _ = await E2EProbeUtil.waitUntil(timeout: 2.0) { st1.cloudSoftLeasePeer != nil }

        let freshBlocked = opened1
            && !st1.isWritable
            && st1.activeReadOnlyReason == .icloudSoftLease(hostName: peerHost)
            && st1.cloudSoftLeasePeer?.hostName == peerHost
            && !st1.guardWritableForLibraryMutation()

        TroveL10n.preference = .zhHans
        let zhLeaseMsg = st1.readOnlyReasonMessage
        TroveL10n.preference = .en
        let enLeaseMsg = st1.readOnlyReasonMessage
        let bilingualOk = zhLeaseMsg.contains(peerHost) && zhLeaseMsg.contains("只读")
            && enLeaseMsg.contains(peerHost) && enLeaseMsg.lowercased().contains("read-only")
            && zhLeaseMsg != enLeaseMsg

        // B) Explicit takeover restores writability and allows a real mutation
        st1.takeOverCloudSoftLease()
        let tookOver = await E2EProbeUtil.waitUntil(timeout: 5.0) { st1.isWritable && st1.cloudSoftLeasePeer == nil }
        var writeAfterTakeOverOk = false
        if tookOver, let lib1 = st1.libHandle, let iid = lib1.itemId(itemIdx: 0) {
            st1.updateItems(ids: [iid], spec: ["star": 5])
            writeAfterTakeOverOk = await E2EProbeUtil.waitUntil(timeout: 4.0) { lib1.itemBrief(itemIdx: 0)?.star == 5 }
        }
        st1.shutdownSession(synchronousCheckpoint: true)

        // C) Plant stale peer lease (> 90s) -> auto-recovery on open (isWritable == true)
        let leasesDir = libURL.appendingPathComponent("attachments/sync-leases", isDirectory: true)
        try? fm.removeItem(at: leasesDir)
        _ = try? sim.plantPeerLease(libraryURL: libURL, deviceId: "mac_remote_peer_stale", hostName: "Crashed-Old-Mac", ageSeconds: 180.0)

        let st2 = icloudMakeDeterministicAppState(provider: sim)
        defer { st2.shutdownSession(synchronousCheckpoint: true) }
        st2.openLibrary(path: libURL.path)
        let opened2 = await E2EProbeUtil.waitUntil(timeout: 5.0) { st2.libHandle != nil && !st2.isLoadingLibrary }
        let staleAutoRecovered = opened2 && st2.isWritable && st2.cloudSoftLeasePeer == nil && st2.activeReadOnlyReason == nil

        let passed = freshBlocked && bilingualOk && tookOver && writeAfterTakeOverOk && staleAutoRecovered
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Fresh peer lease (<90s) enforced read-only (.icloudSoftLease) with bilingual zh/en messages; takeOver restored writes (star=5); stale lease (>90s) auto-recovered"
                : "freshBlocked=\(freshBlocked) bilingual=\(bilingualOk) tookOver=\(tookOver) writeOk=\(writeAfterTakeOverOk) staleRecovered=\(staleAutoRecovered)",
            metrics: [
                "fresh_blocked": freshBlocked ? 1 : 0,
                "takeover_ok": (tookOver && writeAfterTakeOverOk) ? 1 : 0,
                "stale_auto_recovered": staleAutoRecovered ? 1 : 0,
            ]
        )
    }
}

// MARK: - Case 7: Conflict Detection (catalog 2.sqlite + NSFileVersion) & All 4 Resolution Strategies

@MainActor
private func runICloud07ConflictMacPatternsAndFileVersionResolve(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "icloud", name: "icloud_conflict_mac_patterns_and_file_version_resolve") {
        let caseDir = tempRoot.appendingPathComponent("icloud_07_conflicts", isDirectory: true)
        let seedsDir = try E2EProbeUtil.makeTempDir("Seeds", under: caseDir)
        let fm = FileManager.default
        let sim = try SimulatedICloudDriveProvider(rootDir: caseDir)

        let seedA = seedsDir.appendingPathComponent("conflict_a.png")
        let seedB = seedsDir.appendingPathComponent("conflict_b.png")
        _ = E2EProbeUtil.writeSyntheticImage(to: seedA, width: 64, height: 64, r: 220, g: 80, b: 80, type: .png)
        _ = E2EProbeUtil.writeSyntheticImage(to: seedB, width: 64, height: 64, r: 80, g: 80, b: 220, type: .png)

        struct ConflictedFixture {
            let libURL: URL
            let itemAId: String
            let itemBId: String
        }

        func makeConflictedFixture(name: String) -> ConflictedFixture? {
            let libURL = sim.simulatedTroveFolder.appendingPathComponent("\(name).trovelib", isDirectory: true)
            try? fm.removeItem(at: libURL)
            guard let created = TroveLibraryHandle.createManagedLibrary(path: libURL.path, name: name),
                  (created["status"] as? String) == "success"
            else { return nil }

            var idA = ""
            var idB = ""
            do {
                guard let seedLib = TroveLibraryHandle(path: libURL.path, cacheDir: caseDir.appendingPathComponent("cache_\(name)").path) else {
                    return nil
                }
                _ = seedLib.runAction(name: "import.files", params: ["paths": [seedA.path, seedB.path]], dryRun: false, journalDir: nil)
                for i in 0..<seedLib.itemCount {
                    if let b = seedLib.itemBrief(itemIdx: UInt32(i)) {
                        if b.name == "conflict_a" { idA = b.id }
                        if b.name == "conflict_b" { idB = b.id }
                    }
                }
                guard !idA.isEmpty, !idB.isEmpty else { return nil }
                _ = seedLib.updateItems(
                    ids: [idA],
                    spec: ["star": 2, "addTags": ["primary_tag"], "url": "https://primary.example"],
                    journalDir: nil
                )
                _ = seedLib.checkpoint(truncate: true)
            }

            let primaryDB = libURL.appendingPathComponent("catalog.sqlite")
            let dupDB = libURL.appendingPathComponent("catalog 2.sqlite")
            let nsfvDir = caseDir.appendingPathComponent("nsfv_\(name)", isDirectory: true)
            try? fm.createDirectory(at: nsfvDir, withIntermediateDirectories: true)
            let nsfvDB = nsfvDir.appendingPathComponent("catalog_remote_mac.sqlite")

            do {
                try fm.copyItem(at: primaryDB, to: dupDB)
                try fm.copyItem(at: primaryDB, to: nsfvDB)
            } catch {
                return nil
            }

            let futureTs = Int64(Date().timeIntervalSince1970 * 1000.0) + 60_000
            let mutateDupSQL = """
            UPDATE assets
               SET star = 5,
                   annotation = 'conflict_v2_annotation',
                   url = 'https://conflict-v2.example',
                   rotation_deg = 90,
                   focal_x = 0.25,
                   focal_y = 0.75,
                   extra_json = '{"v2_meta":"preserved"}',
                   mtime_ms = \(futureTs)
             WHERE id = '\(idA)';
            INSERT OR IGNORE INTO tags(name, name_lower, updated_at_ms) VALUES ('ConflictTag', 'conflicttag', \(futureTs));
            INSERT OR IGNORE INTO asset_tags(asset_id, tag_id)
            SELECT '\(idA)', id FROM tags WHERE name_lower = 'conflicttag';
            INSERT INTO assets(id, name, ext, rel_path, btime_ms, mtime_ms, star, is_deleted)
            VALUES ('conflict_only_c', 'ConflictOnlyC', 'png', 'media/00/conflict_only_c.png', \(futureTs), \(futureTs), 4, 0);
            """
            guard E2EProbeUtil.sqliteExec(dbPath: dupDB.path, sql: mutateDupSQL) else { return nil }

            let mutateNsfvSQL = """
            INSERT INTO assets(id, name, ext, rel_path, btime_ms, mtime_ms, star, is_deleted)
            VALUES ('nsfv_only_d', 'NSFVOnlyD', 'png', 'media/01/nsfv_only_d.png', \(futureTs + 1000), \(futureTs + 1000), 3, 0);
            """
            guard E2EProbeUtil.sqliteExec(dbPath: nsfvDB.path, sql: mutateNsfvSQL) else { return nil }

            _ = sim.registerConflictVersion(targetURL: primaryDB, conflictSourceURL: nsfvDB, savingComputerName: "Mac-Studio-Remote")
            return ConflictedFixture(libURL: libURL, itemAId: idA, itemBId: idB)
        }

        // --- Strategy 1: `merge_latest` (with full inspect verification + Schema v2 columns + both conflict sources) ---
        let fxMerge = try E2EProbeUtil.unwrap(makeConflictedFixture(name: "ConflictMerge"), "failed setting up ConflictMerge fixture")
        let stMerge = icloudMakeDeterministicAppState(provider: sim)
        stMerge.openLibrary(path: fxMerge.libURL.path)
        let mOpened = await E2EProbeUtil.waitUntil(timeout: 5.0) { stMerge.libHandle != nil && !stMerge.isLoadingLibrary }
        let inspectRep = await stMerge.inspectUnifiedConflicts()
        let inspectOk = mOpened
            && stMerge.hasSyncConflict
            && !stMerge.isWritable
            && (inspectRep?.hasConflict == true)
            && ((inspectRep?.sqliteDiffs.count ?? 0) >= 2)
            && (inspectRep?.sqliteDiffs.contains(where: { $0.onlyInConflict >= 1 }) == true)
            && (inspectRep?.sqliteDiffs.contains(where: { $0.conflictNewerCount >= 1 }) == true)

        let (mergeRep, mergeErr) = await stMerge.resolveUnifiedConflicts(strategy: "merge_latest")
        let mergeDB = fxMerge.libURL.appendingPathComponent("catalog.sqlite").path
        let mergeCount = E2EProbeUtil.sqliteScalarInt64(dbPath: mergeDB, sql: "SELECT COUNT(*) FROM assets WHERE is_deleted = 0;") ?? -1
        let mergeStarA = E2EProbeUtil.sqliteScalarInt64(dbPath: mergeDB, sql: "SELECT star FROM assets WHERE id = ?1;", bindText: fxMerge.itemAId) ?? -1
        let mergeRotA = E2EProbeUtil.sqliteScalarInt64(dbPath: mergeDB, sql: "SELECT rotation_deg FROM assets WHERE id = ?1;", bindText: fxMerge.itemAId) ?? -1
        let mergeUrlA = E2EProbeUtil.sqliteScalarString(dbPath: mergeDB, sql: "SELECT url FROM assets WHERE id = ?1;", bindText: fxMerge.itemAId) ?? ""
        let mergeExtraA = E2EProbeUtil.sqliteScalarString(dbPath: mergeDB, sql: "SELECT extra_json FROM assets WHERE id = ?1;", bindText: fxMerge.itemAId) ?? ""
        let mergeHasTag = (E2EProbeUtil.sqliteScalarInt64(
            dbPath: mergeDB,
            sql: "SELECT COUNT(*) FROM asset_tags at JOIN tags t ON t.id = at.tag_id WHERE at.asset_id = ?1 AND t.name_lower = 'conflicttag';",
            bindText: fxMerge.itemAId
        ) ?? 0) >= 1
        let mergeOk = (mergeErr == nil)
            && (mergeRep != nil)
            && (mergeRep?.remainingConflicts.isEmpty == true)
            && (mergeRep?.archiveDir.contains("conflict-archive") == true)
            && fm.fileExists(atPath: mergeRep?.archiveDir ?? "")
            && !stMerge.hasSyncConflict
            && stMerge.isWritable
            && stMerge.cloudConflictVersions.isEmpty
            && E2EProbeUtil.sqliteIntegrityCheckOk(dbPath: mergeDB)
            && mergeCount == 4 // A, B, C (catalog 2.sqlite), D (NSFileVersion)
            && mergeStarA == 5 && mergeRotA == 90
            && mergeUrlA == "https://conflict-v2.example"
            && mergeExtraA.contains("v2_meta")
            && mergeHasTag
        stMerge.shutdownSession(synchronousCheckpoint: true)

        // --- Strategy 2: `keep_primary` ---
        var keepPrimaryOk = false
        if let fxPrimary = makeConflictedFixture(name: "ConflictKeepPrimary") {
            let st = icloudMakeDeterministicAppState(provider: sim)
            st.openLibrary(path: fxPrimary.libURL.path)
            _ = await E2EProbeUtil.waitUntil(timeout: 5.0) { st.libHandle != nil && !st.isLoadingLibrary }
            let (rep, err) = await st.resolveUnifiedConflicts(strategy: "keep_primary")
            let db = fxPrimary.libURL.appendingPathComponent("catalog.sqlite").path
            let starA = E2EProbeUtil.sqliteScalarInt64(dbPath: db, sql: "SELECT star FROM assets WHERE id = ?1;", bindText: fxPrimary.itemAId) ?? -1
            let cnt = E2EProbeUtil.sqliteScalarInt64(dbPath: db, sql: "SELECT COUNT(*) FROM assets WHERE is_deleted = 0;") ?? -1
            keepPrimaryOk = (err == nil) && (rep?.remainingConflicts.isEmpty == true)
                && (rep?.archiveDir.contains("conflict-archive") == true)
                && !st.hasSyncConflict && st.isWritable
                && starA == 2 && cnt == 2 && E2EProbeUtil.sqliteIntegrityCheckOk(dbPath: db)
            st.shutdownSession(synchronousCheckpoint: true)
        }

        // --- Strategy 3: `keep_conflict` ---
        var keepConflictOk = false
        if let fxConf = makeConflictedFixture(name: "ConflictKeepConflict") {
            let st = icloudMakeDeterministicAppState(provider: sim)
            st.openLibrary(path: fxConf.libURL.path)
            _ = await E2EProbeUtil.waitUntil(timeout: 5.0) { st.libHandle != nil && !st.isLoadingLibrary }
            let (rep, err) = await st.resolveUnifiedConflicts(strategy: "keep_conflict", conflictFile: "catalog 2.sqlite")
            let db = fxConf.libURL.appendingPathComponent("catalog.sqlite").path
            let starA = E2EProbeUtil.sqliteScalarInt64(dbPath: db, sql: "SELECT star FROM assets WHERE id = ?1;", bindText: fxConf.itemAId) ?? -1
            let hasC = (E2EProbeUtil.sqliteScalarInt64(dbPath: db, sql: "SELECT COUNT(*) FROM assets WHERE id = 'conflict_only_c';") ?? 0) == 1
            keepConflictOk = (err == nil) && (rep?.remainingConflicts.isEmpty == true)
                && (rep?.archiveDir.contains("conflict-archive") == true)
                && !st.hasSyncConflict && st.isWritable
                && starA == 5 && hasC && E2EProbeUtil.sqliteIntegrityCheckOk(dbPath: db)
            st.shutdownSession(synchronousCheckpoint: true)
        }

        // --- Strategy 4: `keep_both` ---
        var keepBothOk = false
        if let fxBoth = makeConflictedFixture(name: "ConflictKeepBoth") {
            let st = icloudMakeDeterministicAppState(provider: sim)
            st.openLibrary(path: fxBoth.libURL.path)
            _ = await E2EProbeUtil.waitUntil(timeout: 5.0) { st.libHandle != nil && !st.isLoadingLibrary }
            let (rep, err) = await st.resolveUnifiedConflicts(strategy: "keep_both")
            let db = fxBoth.libURL.appendingPathComponent("catalog.sqlite").path
            let starA = E2EProbeUtil.sqliteScalarInt64(dbPath: db, sql: "SELECT star FROM assets WHERE id = ?1;", bindText: fxBoth.itemAId) ?? -1
            let archiveContents = (try? fm.contentsOfDirectory(atPath: rep?.archiveDir ?? "")) ?? []
            let hasKeptCopy = archiveContents.contains { $0.hasPrefix("kept_conflict_") }
            keepBothOk = (err == nil) && (rep?.strategy == "keep_both")
                && (rep?.remainingConflicts.isEmpty == true)
                && (rep?.archiveDir.contains("conflict-archive") == true)
                && hasKeptCopy
                && !st.hasSyncConflict && st.isWritable
                && starA == 2 && E2EProbeUtil.sqliteIntegrityCheckOk(dbPath: db)
            st.shutdownSession(synchronousCheckpoint: true)
        }

        let passed = inspectOk && mergeOk && keepPrimaryOk && keepConflictOk && keepBothOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Unified conflict inspect (macOS duplicate + NSFileVersion) & all 4 strategies (merge_latest v2=4 items, keep_primary, keep_conflict, keep_both) passed with conflict-archive + integrity=ok"
                : "inspectOk=\(inspectOk)(diffs=\(inspectRep?.sqliteDiffs.count ?? 0)) mergeOk=\(mergeOk)(cnt=\(mergeCount),star=\(mergeStarA),rot=\(mergeRotA),tag=\(mergeHasTag),err=\(mergeErr ?? "nil")) keepPrimary=\(keepPrimaryOk) keepConflict=\(keepConflictOk) keepBoth=\(keepBothOk)",
            metrics: [
                "inspect_diffs": inspectRep?.sqliteDiffs.count ?? 0,
                "merged_items": mergeCount,
                "strategies_passed": [mergeOk, keepPrimaryOk, keepConflictOk, keepBothOk].filter { $0 }.count,
            ]
        )
    }
}

// MARK: - Case 8: FilePresenter Relinquish (Suspend/Resume) + External Write + Inode Replacement Delta Reload

@MainActor
private func runICloud08FilePresenterRelinquishAndDeltaReload(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "icloud", name: "icloud_file_presenter_relinquish_and_delta_reload") {
        let caseDir = tempRoot.appendingPathComponent("icloud_08_presenter_reload", isDirectory: true)
        let seedsDir = try E2EProbeUtil.makeTempDir("Seeds", under: caseDir)
        let fm = FileManager.default
        let sim = try SimulatedICloudDriveProvider(rootDir: caseDir)

        let s1 = seedsDir.appendingPathComponent("pres_01.png")
        let s2 = seedsDir.appendingPathComponent("pres_02.png")
        _ = E2EProbeUtil.writeSyntheticImage(to: s1, width: 64, height: 64, r: 100, g: 180, b: 220, type: .png)
        _ = E2EProbeUtil.writeSyntheticImage(to: s2, width: 64, height: 64, r: 220, g: 140, b: 80, type: .png)

        let libURL = sim.simulatedTroveFolder.appendingPathComponent("PresenterVault.trovelib", isDirectory: true)
        let (st, lib) = try await E2EProbeUtil.openManagedAppState(
            at: libURL, name: "PresenterVault", cloudProvider: sim, timeout: 5.0
        )
        defer { st.shutdownSession(synchronousCheckpoint: true) }

        _ = lib.runAction(name: "import.files", params: ["paths": [s1.path, s2.path]], dryRun: false, journalDir: st.journalDir)
        st.refreshSummary()
        let initialItems = st.totalItems
        let catalogURL = libURL.appendingPathComponent("catalog.sqlite")

        // Part A: Explicit `syncSuspendStore()` -> external SQLite writer inserts 2 rows -> `syncResumeStore()` + `handleCloudStoreResumed`
        let suspA = lib.syncSuspendStore()
        let suspendedStatusA = lib.syncStatus()?.storeSuspended ?? false
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let extInsertA = E2EProbeUtil.sqliteExec(
            dbPath: catalogURL.path,
            sql: """
            INSERT INTO assets(id, name, ext, rel_path, btime_ms, mtime_ms, star, is_deleted)
            VALUES ('remote_ext_01', 'RemoteExt01', 'png', 'media/0a/remote_ext_01.png', \(nowMs), \(nowMs), 3, 0),
                   ('remote_ext_02', 'RemoteExt02', 'png', 'media/0b/remote_ext_02.png', \(nowMs), \(nowMs), 4, 0);
            """
        )
        let resumeA = lib.syncResumeStore()
        st.handleCloudStoreResumed(resumeA, reason: "test_same_inode_external_write")
        let partAOk = (suspA?.ok == true) && (suspA?.suspended == true) && suspendedStatusA
            && extInsertA
            && (resumeA?.ok == true) && (resumeA?.resumed == true)
            && ((resumeA?.dataVersionChanged == true) || (resumeA?.reloaded == true))
            && (resumeA?.itemCount == 4)
            && (st.totalItems == 4)
            && E2EProbeUtil.sqliteIntegrityCheckOk(dbPath: catalogURL.path)

        // Part B: Simulate `ICloudLibraryFilePresenter.relinquishPresentedItem(toWriter:)` with atomic NEW-INODE replacement!
        final class PresenterOutcomeBox: @unchecked Sendable {
            let lock = NSLock()
            var suspended = false
            var resumeResult: SyncStoreResumeResult? = nil
        }
        let box = PresenterOutcomeBox()
        let presenter = ICloudLibraryFilePresenter(
            presentedURL: libURL,
            callbacks: ICloudLibraryFilePresenter.Callbacks(
                onSuspendStore: {
                    let s = lib.syncSuspendStore()
                    box.lock.withLock { box.suspended = (s?.suspended == true) }
                },
                onResumeStoreAndReload: { reason in
                    let r = lib.syncResumeStore()
                    box.lock.withLock { box.resumeResult = r }
                    DispatchQueue.main.async {
                        st.handleCloudStoreResumed(r, reason: reason)
                    }
                },
                onExternalChange: {},
                onConflictVersionsChanged: {},
                onMoved: { _ in },
                onDeleted: {}
            )
        )

        var oldStat = stat()
        _ = lstat(catalogURL.path, &oldStat)
        var replacedInodeOk = false
        presenter.relinquishPresentedItem { reacquire in
            let replacementURL = libURL.appendingPathComponent(".catalog.remote_atomic_new.sqlite")
            try? fm.removeItem(at: replacementURL)
            if (try? fm.copyItem(at: catalogURL, to: replacementURL)) != nil {
                let inserted = E2EProbeUtil.sqliteExec(
                    dbPath: replacementURL.path,
                    sql: """
                    INSERT INTO assets(id, name, ext, rel_path, btime_ms, mtime_ms, star, is_deleted)
                    VALUES ('remote_inode_03', 'RemoteInode03', 'png', 'media/0c/remote_inode_03.png', \(nowMs + 5000), \(nowMs + 5000), 5, 0);
                    """
                )
                if inserted && rename(replacementURL.path, catalogURL.path) == 0 {
                    var newStat = stat()
                    if lstat(catalogURL.path, &newStat) == 0 {
                        replacedInodeOk = (newStat.st_ino != oldStat.st_ino)
                    }
                }
            }
            reacquire?()
        }

        let partBSettled = await E2EProbeUtil.waitUntil(timeout: 3.0) { st.totalItems == 5 }
        let (wasSuspendedB, resumeB) = box.lock.withLock { (box.suspended, box.resumeResult) }
        let partBOk = wasSuspendedB
            && replacedInodeOk
            && partBSettled
            && (resumeB?.ok == true)
            && (resumeB?.inodeChanged == true)
            && (resumeB?.reloaded == true)
            && (resumeB?.itemCount == 5)
            && (lib.itemCount == 5)
            && E2EProbeUtil.sqliteIntegrityCheckOk(dbPath: catalogURL.path)

        let passed = (initialItems == 2) && partAOk && partBOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "FilePresenter relinquish suspend/resume verified: external write (2->4, dataVersionChanged=\(resumeA?.dataVersionChanged ?? false)) & atomic new-inode replace (4->5, inodeChanged=\(resumeB?.inodeChanged ?? false)), integrity=ok"
                : "init=\(initialItems) partA=\(partAOk)(dv=\(resumeA?.dataVersionChanged ?? false),cnt=\(resumeA?.itemCount ?? -1)) partB=\(partBOk)(susp=\(wasSuspendedB),inoRep=\(replacedInodeOk),inoChg=\(resumeB?.inodeChanged ?? false),cnt=\(st.totalItems))",
            metrics: [
                "initial_items": initialItems,
                "after_external_write_items": resumeA?.itemCount ?? -1,
                "after_inode_replace_items": st.totalItems,
                "inode_changed": (resumeB?.inodeChanged == true) ? 1 : 0,
            ]
        )
    }
}

// MARK: - Case 9: Tier 2 Entitlement Probe (Zero Crash/SIGKILL on Bare Mach-O) + Tier 1 Portable Preset Round-Trip

@MainActor
private func runICloud09Tier2EntitlementProbeNoCrash(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "icloud", name: "icloud_tier2_entitlement_probe_no_crash") {
        let caseDir = tempRoot.appendingPathComponent("icloud_09_tier2_entitlements", isDirectory: true)
        let savedSyncPolicyData = UserDefaults.standard.data(forKey: ICloudSyncPolicy.defaultsKey)
        let savedLangPref = TroveL10n.preference
        defer {
            if let savedSyncPolicyData {
                UserDefaults.standard.set(savedSyncPolicyData, forKey: ICloudSyncPolicy.defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: ICloudSyncPolicy.defaultsKey)
            }
            TroveL10n.preference = savedLangPref
        }

        let sim = try SimulatedICloudDriveProvider(rootDir: caseDir)

        // 1. Bare Mach-O entitlement inspection MUST return false for all restricted Tier 2 capabilities without SIGKILL/exceptions
        let ent = ICloudEntitlements.current
        let freshEnt = ICloudEntitlements.inspectCurrentProcess()
        let entOk = !ent.hasCloudDocuments
            && !ent.hasKeyValueStore
            && !ent.hasCloudKit
            && !ent.hasEmbeddedProvisioningProfile
            && !ent.supportsTierB
            && ent == freshEnt
            && !ent.activeTierSummary.isEmpty
            && !ent.provisioningStatusText.isEmpty

        // 2. ICloudKVSBridge safely gates Tier 2 KVS & round-trips Tier 1 portable JSON preset
        let stSrc = icloudMakeDeterministicAppState(provider: sim)
        let stDst = icloudMakeDeterministicAppState(provider: sim)
        defer {
            stSrc.shutdownSession(synchronousCheckpoint: false)
            stDst.shutdownSession(synchronousCheckpoint: false)
        }

        let kvsDisabledOk = !stSrc.cloudKVS.isKVSEnabled
            && !stSrc.cloudKVS.pushPreferencesToKVSIfEntitled(from: stSrc)
            && !stSrc.cloudKVS.pullPreferencesFromKVSIfEntitled(into: stSrc)

        stSrc.appearanceMode = .dark
        stSrc.lightboxStageBackground = .midGray
        stSrc.spaceOpenAction = .quickLook
        stSrc.enterOpenAction = .defaultApp
        stSrc.doubleClickOpenAction = .revealInFinder
        stSrc.updateCloudSyncPolicy { p in
            p.autoSyncSafeOnICloud = true
            p.autoHydrateOnLightbox = false
            p.skipCloudOnlyInBackgroundAI = true
            p.skipCloudOnlyInNeighborPreload = false
            p.syncLightweightPreviews = true
        }
        var srcDisp = stSrc.displayOptions
        srcDisp.showCloudBadge = false
        srcDisp.cardWidth = 276
        stSrc.updateDisplayOptions(srcDisp, relayout: false)

        stDst.appearanceMode = .light
        stDst.lightboxStageBackground = .black
        stDst.resetAssetOpenActions()
        stDst.updateCloudSyncPolicy { p in
            p.autoSyncSafeOnICloud = false
            p.autoHydrateOnLightbox = true
            p.skipCloudOnlyInBackgroundAI = false
            p.skipCloudOnlyInNeighborPreload = true
            p.syncLightweightPreviews = false
        }
        var dstDisp = stDst.displayOptions
        dstDisp.showCloudBadge = true
        dstDisp.cardWidth = 216
        stDst.updateDisplayOptions(dstDisp, relayout: false)

        let presetURL = try E2EProbeUtil.unwrap(
            stSrc.cloudKVS.defaultPortablePresetURL(provider: sim),
            "defaultPortablePresetURL returned nil"
        )

        var presetRoundTripOk = false
        do {
            try stSrc.cloudKVS.exportPortablePreset(from: stSrc, to: presetURL)
            try stDst.cloudKVS.importPortablePreset(from: presetURL, into: stDst)
            presetRoundTripOk = (stDst.appearanceMode == .dark)
                && (stDst.lightboxStageBackground == .midGray)
                && (stDst.assetOpenPreferences == AssetOpenPreferences(space: .quickLook, enter: .defaultApp, doubleClick: .revealInFinder))
                && (stDst.cloudSyncPolicy == stSrc.cloudSyncPolicy)
                && (stDst.displayOptions.showCloudBadge == false)
                && (abs(stDst.displayOptions.cardWidth - 276) < 0.5)
            stDst.resetAssetOpenActions()
            presetRoundTripOk = presetRoundTripOk
                && stDst.assetOpenPreferences.isDefault
                && (stDst.spaceOpenAction == .lightbox)
                && (stDst.enterOpenAction == .lightbox)
                && (stDst.doubleClickOpenAction == .lightbox)
        } catch {
            presetRoundTripOk = false
        }

        let passed = entOk && kvsDisabledOk && presetRoundTripOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Bare Mach-O Tier 2 probe safe (docs=false, kvs=false, ck=false, profile=false); KVS calls no-op safely; Tier 1 portable JSON preset round-tripped cleanly"
                : "entOk=\(entOk) kvsDisabledOk=\(kvsDisabledOk) presetRoundTripOk=\(presetRoundTripOk)",
            metrics: [
                "has_cloud_docs": ent.hasCloudDocuments ? 1 : 0,
                "has_kvs": ent.hasKeyValueStore ? 1 : 0,
                "has_cloudkit": ent.hasCloudKit ? 1 : 0,
                "preset_roundtrip_ok": presetRoundTripOk ? 1 : 0,
            ]
        )
    }
}

// MARK: - Case 10: In-Place Root Guard (`~/Library/Mobile Documents`), Zero Pollution, & STATE_DIR Conflict Boundary

@MainActor
private func runICloud10InPlaceRootGuardAndZeroPollution(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "icloud", name: "icloud_in_place_root_guard_and_zero_pollution") {
        let caseDir = tempRoot.appendingPathComponent("icloud_10_inplace_guard", isDirectory: true)
        let fm = FileManager.default
        let sim = try SimulatedICloudDriveProvider(rootDir: caseDir)

        // 1. Exact `~/Library/Mobile Documents` root MUST be rejected for In-Place mount
        let mobileDocsRoot = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Mobile Documents", isDirectory: true)
        let mobileDocsExists = fm.fileExists(atPath: mobileDocsRoot.path)
        let validation = AppState.validateInPlaceMountPath(mobileDocsRoot.path)
        let exactRootRejected: Bool = {
            switch validation {
            case .forbiddenSystemDirectory: return true
            case .invalid: return !mobileDocsExists
            case .valid, .existingLibrary: return false
            }
        }()

        let st = icloudMakeDeterministicAppState(provider: sim)
        defer { st.shutdownSession(synchronousCheckpoint: true) }

        let mountRootRes = await st.mountInPlaceFolder(path: mobileDocsRoot.path)
        let mountRootFailed: Bool = {
            if case .failure = mountRootRes { return true }
            return false
        }()

        // 2. Subdirectory under simulated iCloud Drive succeeds with 0 Trove private file pollution (Iron Law #3)
        let userSubDir = sim.simulatedTroveFolder.appendingPathComponent("DesignRefsInPlace", isDirectory: true)
        try? fm.createDirectory(at: userSubDir, withIntermediateDirectories: true)
        let img1 = userSubDir.appendingPathComponent("ref_01.png")
        let img2 = userSubDir.appendingPathComponent("ref_02.png")
        _ = E2EProbeUtil.writeSyntheticImage(to: img1, width: 80, height: 64, r: 65, g: 155, b: 225, type: .png)
        _ = E2EProbeUtil.writeSyntheticImage(to: img2, width: 72, height: 72, r: 225, g: 120, b: 65, type: .png)

        let subMountRes = await st.mountInPlaceFolder(path: userSubDir.path, name: "DesignRefsInPlace")
        let subMountOk: Bool = {
            if case .success = subMountRes { return true }
            return false
        }()

        func findTrovePrivateFiles(in root: URL) -> [String] {
            var found: [String] = []
            if let en = fm.enumerator(at: root, includingPropertiesForKeys: nil) {
                while let u = en.nextObject() as? URL {
                    let n = u.lastPathComponent.lowercased()
                    if n.hasSuffix(".sqlite") || n.hasSuffix(".sqlite-wal") || n.hasSuffix(".sqlite-shm")
                        || n.hasSuffix(".lock") || n == "manifest.json" || n == "metadata.json"
                        || n.hasPrefix(".trove") || n == ".stignore" || n == "sync-leases"
                    {
                        found.append(u.lastPathComponent)
                    }
                }
            }
            return found
        }

        let privateBefore = findTrovePrivateFiles(in: userSubDir)
        let inPlaceCloudDetected = subMountOk && st.libraryKind == .inPlaceFolder && st.isICloudLibrary && st.totalItems == 2

        // 3. v0.9.5 In-Place conflict scan boundary:
        //    - User-folder `*conflicted copy*` files MUST NOT falsely lock read-only or be moved/deleted.
        //    - ONLY out-of-library `STATE_DIR/inplace/<id>/` catalog conflict copies are detected & archived.
        let userConflictURL = userSubDir.appendingPathComponent("ref_01 (conflicted copy).png")
        let userConflictBytes = (try? Data(contentsOf: img1)) ?? Data("user-conflict-bytes".utf8)
        try? userConflictBytes.write(to: userConflictURL, options: .atomic)

        let inspectUserRep = await st.inspectUnifiedConflicts()
        let userConflictIgnored = (inspectUserRep?.hasConflict == false)
            && (inspectUserRep?.conflictFiles.isEmpty == true)
            && !st.hasSyncConflict
            && st.isWritable

        let probeInfo = TroveLibraryHandle.probeLibrary(path: userSubDir.path, stateDir: TrovePaths.stateRoot().path)
        let catalogURL = probeInfo?.catalogPath.map { URL(fileURLWithPath: $0) }
        let stateConflictName = "catalog 2.sqlite"
        let stateConflictURL = catalogURL?.deletingLastPathComponent().appendingPathComponent(stateConflictName)
        var stateConflictPlanted = false
        if let src = catalogURL, let dst = stateConflictURL {
            try? fm.copyItem(at: src, to: dst)
            stateConflictPlanted = fm.fileExists(atPath: dst.path)
        }

        let inspectRep = await st.inspectUnifiedConflicts()
        let inPlaceInspectDetected = stateConflictPlanted
            && (inspectRep?.hasConflict == true)
            && (inspectRep?.conflictFiles == [stateConflictName])

        let (resolveRep, resolveErr) = await st.resolveUnifiedConflicts(strategy: "keep_primary")
        let privateAfter = findTrovePrivateFiles(in: userSubDir)
        let stateConflictArchived = stateConflictURL.map { !fm.fileExists(atPath: $0.path) } ?? false
        let userConflictUntouched = fm.fileExists(atPath: userConflictURL.path)
            && ((try? Data(contentsOf: userConflictURL)) == userConflictBytes)
        let inPlaceResolveOk = (resolveErr == nil)
            && (resolveRep != nil)
            && (resolveRep?.remainingConflicts.isEmpty == true)
            && (resolveRep?.archiveDir.contains("conflict-archive") == true)
            && stateConflictArchived
            && userConflictUntouched
            && !st.hasSyncConflict
            && st.isWritable

        let passed = exactRootRejected && mountRootFailed
            && inPlaceCloudDetected
            && privateBefore.isEmpty && privateAfter.isEmpty
            && userConflictIgnored && inPlaceInspectDetected && inPlaceResolveOk

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "~/Library/Mobile Documents root blocked; iCloud Drive In-Place subdir mounted (2 items, 0 private files); user *conflicted copy* untouched & writable; STATE_DIR/inplace catalog conflict detected & archived"
                : "exactRootRej=\(exactRootRejected) mountRootFail=\(mountRootFailed) subMount=\(inPlaceCloudDetected) privBefore=\(privateBefore) privAfter=\(privateAfter) userIgnored=\(userConflictIgnored) inspect=\(inPlaceInspectDetected)(files=\(inspectRep?.conflictFiles ?? [])) resolve=\(inPlaceResolveOk)(err=\(resolveErr ?? "nil"),stateArch=\(stateConflictArchived),userIntact=\(userConflictUntouched))",
            metrics: [
                "private_files_before": privateBefore.count,
                "private_files_after": privateAfter.count,
                "inplace_conflicts_found": inspectRep?.conflictFiles.count ?? 0,
                "user_conflict_untouched": userConflictUntouched ? 1 : 0,
            ]
        )
    }
}

// MARK: - Case 11: Generalized ~/Library/CloudStorage/* File Provider Parity (Dropbox, OneDrive, Google Drive, Box, Nextcloud, pCloud)

@MainActor
private func runICloud11CloudStorageFileProviderParity(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "icloud", name: "icloud_11_cloudstorage_fileprovider_parity") {
        let caseDir = tempRoot.appendingPathComponent("icloud_11_cloudstorage_fp_parity", isDirectory: true)
        let fm = FileManager.default
        let sim = try SimulatedICloudDriveProvider(rootDir: caseDir)

        // 1. Create simulated ~/Library/CloudStorage/* roots and verify FileProviderStorageAdapter directly
        let dropboxRoot = try sim.createSimulatedCloudStorageRoot(domainName: "Dropbox")
        let oneDriveRoot = try sim.createSimulatedCloudStorageRoot(domainName: "OneDrive-Personal")
        let googleDriveRoot = try sim.createSimulatedCloudStorageRoot(domainName: "GoogleDrive-studio@example.com")
        let boxRoot = try sim.createSimulatedCloudStorageRoot(domainName: "Box-Box")
        let nextcloudRoot = try sim.createSimulatedCloudStorageRoot(domainName: "Nextcloud")
        let pCloudRoot = try sim.createSimulatedCloudStorageRoot(domainName: "pCloud Drive")
        let genericRoot = try sim.createSimulatedCloudStorageRoot(domainName: "AcmeCloudSync")

        let prodAdapter = FileProviderStorageAdapter(
            cloudDocsRootURL: sim.simulatedCloudDocsRoot,
            cloudStorageParentURL: sim.simulatedCloudStorageRoot
        )
        let detectedKindsOk =
            prodAdapter.detectProvider(for: dropboxRoot.appendingPathComponent("A.trovelib")).kind == .dropbox
            && prodAdapter.detectProvider(for: oneDriveRoot.appendingPathComponent("B.trovelib")).kind == .oneDrive
            && prodAdapter.detectProvider(for: googleDriveRoot.appendingPathComponent("C.trovelib")).kind == .googleDrive
            && prodAdapter.detectProvider(for: boxRoot.appendingPathComponent("D.trovelib")).kind == .box
            && prodAdapter.detectProvider(for: nextcloudRoot.appendingPathComponent("E.trovelib")).kind == .nextcloud
            && prodAdapter.detectProvider(for: pCloudRoot.appendingPathComponent("F.trovelib")).kind == .pCloud
            && prodAdapter.detectProvider(for: genericRoot.appendingPathComponent("G.trovelib")).kind == .genericFileProvider
            && prodAdapter.detectProvider(for: sim.simulatedTroveFolder.appendingPathComponent("H.trovelib")).kind == .iCloudDrive
            && prodAdapter.detectProvider(for: caseDir.appendingPathComponent("Local.trovelib")).kind == .local
        let rootsCount = prodAdapter.discoveredCloudRoots().count
        let canAutoCreateDropboxTrove = prodAdapter.canAutoCreateCloudParentDirectory(
            dropboxRoot.appendingPathComponent("Trove", isDirectory: true)
        )

        // 2. Create `.trovelib` inside Dropbox/Trove and open with iCloud account SIGNED OUT
        //    Proves third-party File Providers work with zero Apple ID coupling!
        sim.isAccountAvailable = false
        let dropboxTroveDir = dropboxRoot.appendingPathComponent("Trove", isDirectory: true)
        try fm.createDirectory(at: dropboxTroveDir, withIntermediateDirectories: true)
        let dropboxLibURL = dropboxTroveDir.appendingPathComponent("DropboxStudio.trovelib", isDirectory: true)
        let createDropboxRes = TroveLibraryHandle.createManagedLibrary(path: dropboxLibURL.path, name: "DropboxStudio")
        let createDropboxOk = (createDropboxRes?["status"] as? String) == "success"

        let discoveredByProd = prodAdapter.discoverCloudLibraries()
        let discoveredDropbox = discoveredByProd.contains {
            SimulatedICloudDriveProvider.canonicalKey(for: $0) == SimulatedICloudDriveProvider.canonicalKey(for: dropboxLibURL)
        }

        let st = icloudMakeDeterministicAppState(provider: sim)
        defer { st.shutdownSession(synchronousCheckpoint: true) }

        st.openLibrary(path: dropboxLibURL.path)
        let dropboxOpened = await E2EProbeUtil.waitUntil(timeout: 5.0) { st.libHandle != nil && !st.isLoadingLibrary }
        _ = await E2EProbeUtil.waitUntil(timeout: 2.5) { st.isFileProviderCloudLibrary && st.syncSafeMode }

        let dropboxCatalogPath = dropboxLibURL.appendingPathComponent("catalog.sqlite").path
        let dropboxJournal = (E2EProbeUtil.sqliteScalarString(dbPath: dropboxCatalogPath, sql: "PRAGMA journal_mode;") ?? "").lowercased()
        let dropboxCapsOk = dropboxOpened
            && st.cloudStorageKind == .dropbox
            && st.cloudProviderName == "Dropbox"
            && st.isFileProviderCloudLibrary
            && !st.isICloudLibrary
            && st.supportsCloudHydration
            && st.supportsCloudEviction
            && st.supportsCloudSoftLease
            && st.supportsCloudFilePresenter
            && !st.supportsNSFileVersionConflicts
            && st.syncSafeMode
            && dropboxJournal == "delete"
            && st.cloudSyncState == .idleSynced
            && ICloudFilePresenterRegistry.shared.activePresenterCount >= 1

        // 3. Soft-lease contention & takeover on Dropbox `.trovelib`
        let leasesDir = dropboxLibURL.appendingPathComponent("attachments/sync-leases", isDirectory: true)
        try fm.createDirectory(at: leasesDir, withIntermediateDirectories: true)
        let peerLease = CloudSoftLeaseInfo(
            deviceId: "peer_dropbox_mac_01",
            hostName: "Remote-Dropbox-Mac",
            appVersion: "1.0.0",
            pid: 4242,
            updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000.0) + 5_000
        )
        let peerLeaseData = try JSONEncoder().encode(peerLease)
        try peerLeaseData.write(to: leasesDir.appendingPathComponent("peer_dropbox_mac_01.json"), options: .atomic)
        st.refreshCloudStatus(silent: true)
        let leaseDetected = await E2EProbeUtil.waitUntil(timeout: 3.0) {
            st.cloudSoftLeasePeer?.hostName == "Remote-Dropbox-Mac" && !st.isWritable
        }
        st.takeOverCloudSoftLease()
        let leaseTakenOver = await E2EProbeUtil.waitUntil(timeout: 3.0) {
            st.cloudSoftLeasePeer == nil && st.isWritable
        }

        // 4. Lightweight preview write/read inside Dropbox `.trovelib/attachments/previews/`
        st.updateCloudSyncPolicy { $0.syncLightweightPreviews = true }
        let previewImgData = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 96, height: 64, r: 90, g: 165, b: 230, type: .png),
            "preview png encode failed"
        )
        let previewCG: CGImage? = {
            guard let src = CGImageSourceCreateWithData(previewImgData as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(src, 0, nil)
        }()
        let previewWritten = previewCG.map {
            ICloudPlatformService.writeLightweightPreview(cgImage: $0, libraryPath: dropboxLibURL.path, itemId: "fp_item_01")
        } ?? false
        let previewReadBack = ICloudPlatformService.existingLightweightPreviewPath(libraryPath: dropboxLibURL.path, itemId: "fp_item_01") != nil
        st.updateCloudSyncPolicy { $0.syncLightweightPreviews = false }

        // 5. Catalog eviction guard on FileProviderStorageAdapter (always fail-closed)
        var prodCatalogBlocked = false
        do {
            try prodAdapter.evictLocalCopy(url: URL(fileURLWithPath: dropboxCatalogPath))
        } catch ICloudPlatformError.catalogEvictionForbidden {
            prodCatalogBlocked = true
        } catch {
            prodCatalogBlocked = false
        }

        // 6. OneDrive In-Place mount -> fail-closed eviction (upload guard) + eviction + on-demand hydration
        let oneDriveRefs = oneDriveRoot.appendingPathComponent("Refs", isDirectory: true)
        try fm.createDirectory(at: oneDriveRefs, withIntermediateDirectories: true)
        let ref1URL = oneDriveRefs.appendingPathComponent("od_01.png")
        let ref2URL = oneDriveRefs.appendingPathComponent("od_02.png")
        let ref1Data = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 88, height: 64, r: 220, g: 90, b: 70, type: .png),
            "od_01 encode failed"
        )
        try ref1Data.write(to: ref1URL, options: .atomic)
        _ = E2EProbeUtil.writeSyntheticImage(to: ref2URL, width: 80, height: 80, r: 70, g: 195, b: 120, type: .png)

        let mountRes = await st.mountInPlaceFolder(path: oneDriveRefs.path, name: "OneDriveRefs")
        let oneDriveMounted: Bool = {
            if case .success = mountRes { return true }
            return false
        }()
        let oneDriveCapsOk = oneDriveMounted
            && st.libraryKind == .inPlaceFolder
            && st.cloudStorageKind == .oneDrive
            && st.cloudProviderName == "OneDrive"
            && st.isFileProviderCloudLibrary
            && !st.isICloudLibrary
            && st.supportsCloudHydration
            && st.supportsCloudEviction
            && !st.supportsCloudSoftLease
            && st.totalItems == 2

        let id1: String = {
            guard let lib = st.libHandle else { return "" }
            for i in 0..<UInt32(lib.itemCount) {
                if let p = lib.originalPath(itemIdx: i), p.hasSuffix("od_01.png"), let iid = lib.itemId(itemIdx: i) {
                    return iid
                }
            }
            return ""
        }()

        sim.setUploadState(for: ref1URL, isUploaded: false, isUploading: true)
        let blockedEvict = await st.evictItems(ids: [id1])
        let evictBlockedWhileUploading = !id1.isEmpty && blockedEvict.evicted == 0 && blockedEvict.skipped == 1

        sim.setUploadState(for: ref1URL, isUploaded: true, isUploading: false)
        let okEvict = await st.evictItems(ids: [id1])
        let evictedNow = okEvict.evicted == 1
            && sim.isDataless(path: ref1URL.path)
            && st.cloudResidency(forItemId: id1).isCloudOnly

        let hydratedNow = await st.hydrateItem(id: id1)
        let hydratedBytesMatch = hydratedNow
            && !sim.isDataless(path: ref1URL.path)
            && ((try? Data(contentsOf: ref1URL)) == ref1Data)

        // 7. Guided migration from local `.trovelib` -> simulated Google Drive root
        let localLibURL = caseDir.appendingPathComponent("LocalSeed.trovelib", isDirectory: true)
        _ = TroveLibraryHandle.createManagedLibrary(path: localLibURL.path, name: "LocalSeed")
        st.openLibrary(path: localLibURL.path)
        let localOpened = await E2EProbeUtil.waitUntil(timeout: 5.0) { st.libHandle != nil && !st.isLoadingLibrary && !st.isFileProviderCloudLibrary }
        let gdriveDestParent = googleDriveRoot.appendingPathComponent("Trove", isDirectory: true)
        let migrateRes = await st.migrateActiveLibrary(
            toICloud: true,
            destinationDir: gdriveDestParent,
            keepSourceBackup: true
        )
        let migratedToGDrive: Bool = {
            if case .success = migrateRes {
                return localOpened
                    && st.cloudStorageKind == .googleDrive
                    && st.cloudProviderName == "Google Drive"
                    && st.isFileProviderCloudLibrary
                    && !st.isICloudLibrary
                    && st.syncSafeMode
            }
            return false
        }()

        let passed = detectedKindsOk
            && rootsCount >= 8
            && canAutoCreateDropboxTrove
            && createDropboxOk
            && discoveredDropbox
            && dropboxCapsOk
            && leaseDetected
            && leaseTakenOver
            && previewWritten && previewReadBack
            && prodCatalogBlocked
            && oneDriveCapsOk
            && evictBlockedWhileUploading
            && evictedNow
            && hydratedBytesMatch
            && migratedToGDrive

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Detected \(rootsCount) File Provider roots (iCloud+7 CloudStorage); Dropbox .trovelib full parity w/ iCloud signed out (Sync-Safe DELETE, soft-lease contention+takeover, NSFilePresenter, previews, catalog evict guard); OneDrive In-Place upload-guarded evict+hydrate; Local->GoogleDrive guided move OK"
                : "kinds=\(detectedKindsOk) roots=\(rootsCount) autoCreate=\(canAutoCreateDropboxTrove) createDB=\(createDropboxOk) discDB=\(discoveredDropbox) dbCaps=\(dropboxCapsOk)(kind=\(st.cloudStorageKind),sync=\(st.cloudSyncState)) lease=\(leaseDetected)/\(leaseTakenOver) prev=\(previewWritten)/\(previewReadBack) catBlock=\(prodCatalogBlocked) odCaps=\(oneDriveCapsOk) evictBlk=\(evictBlockedWhileUploading) evict=\(evictedNow) hyd=\(hydratedBytesMatch) gdrive=\(migratedToGDrive) localOpened=\(localOpened) migrate=\(migrateRes) syncSafe=\(st.syncSafeMode)",
            metrics: [
                "discovered_cloud_roots": rootsCount,
                "dropbox_lease_takeover": leaseTakenOver ? 1 : 0,
                "onedrive_hydrated": hydratedBytesMatch ? 1 : 0,
                "gdrive_migrated": migratedToGDrive ? 1 : 0,
            ]
        )
    }
}
#endif
