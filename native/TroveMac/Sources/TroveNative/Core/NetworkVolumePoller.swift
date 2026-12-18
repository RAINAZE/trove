import AppKit
import Foundation

// MARK: - Rust FFI Wire DTOs (zero new C-ABI slots; registered in ffi_dto_contracts_v1.json)

/// Decoded snapshot from `workflowGet(section: "storage_mount_status")`,
/// with local `URLResourceValues`/`statfs` fallback when the Rust endpoint is unavailable.
struct NetworkMountStatusSnapshot: Equatable, Sendable {
    enum MountKind: String, Equatable, Sendable {
        case local = "local"
        case network = "network"
        case cloudSync = "cloud_sync"
        case offline = "offline"

        static func fromWireString(_ raw: String?) -> MountKind {
            guard let low = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !low.isEmpty
            else { return .local }
            return MountKind(rawValue: low) ?? .local
        }
    }

    let mountKind: MountKind
    let isNetworkMount: Bool
    let fsType: String?
    let volumeIdentity: String?
    let mountPoint: String?
    let serverDisplay: String?
    let networkMountReadonly: Bool
    let netProfile: NetworkVolumeProfileMode
    let pollingFallback: Bool
    let pollIntervalSecs: TimeInterval
    let fromRustBackend: Bool

    init(
        mountKind: MountKind,
        isNetworkMount: Bool,
        fsType: String?,
        volumeIdentity: String?,
        mountPoint: String?,
        serverDisplay: String?,
        networkMountReadonly: Bool,
        netProfile: NetworkVolumeProfileMode,
        pollingFallback: Bool,
        pollIntervalSecs: TimeInterval = 45.0,
        fromRustBackend: Bool = false
    ) {
        self.mountKind = mountKind
        self.isNetworkMount = isNetworkMount
        self.fsType = fsType
        self.volumeIdentity = volumeIdentity
        self.mountPoint = mountPoint
        self.serverDisplay = serverDisplay
        self.networkMountReadonly = networkMountReadonly
        self.netProfile = netProfile
        self.pollingFallback = pollingFallback
        self.pollIntervalSecs = Self.clampPollInterval(pollIntervalSecs)
        self.fromRustBackend = fromRustBackend
    }

    init?(ffiResponse: [String: Any]) {
        guard FFIJSON.isSuccess(ffiResponse) else { return nil }
        let d = FFIJSON.unwrapData(ffiResponse)
        guard FFIJSON.str(d, "mountKind") != nil || FFIJSON.bool(d, "isNetworkMount") != nil else {
            return nil
        }

        let mk = MountKind.fromWireString(FFIJSON.str(d, "mountKind"))
        let isNet = FFIJSON.bool(d, "isNetworkMount") ?? (mk == .network)
        let fs = FFIJSON.nonEmptyStr(d, "fsType")
        let volId = FFIJSON.nonEmptyStr(d, "volumeIdentity")
        let mp = FFIJSON.nonEmptyStr(d, "mountPoint")
        let server = FFIJSON.nonEmptyStr(d, "serverDisplay")
        let netRO = FFIJSON.bool(d, "networkMountReadonly") ?? false
        let profile = NetworkVolumeProfileMode.fromWireString(FFIJSON.str(d, "netProfile"))
        let polling = FFIJSON.bool(d, "pollingFallback") ?? (isNet && profile != .off)
        let interval = Double(FFIJSON.int(d, "pollIntervalSecs") ?? 45)

        self.init(
            mountKind: mk,
            isNetworkMount: isNet,
            fsType: fs,
            volumeIdentity: volId,
            mountPoint: mp,
            serverDisplay: server,
            networkMountReadonly: netRO,
            netProfile: profile,
            pollingFallback: polling,
            pollIntervalSecs: interval,
            fromRustBackend: true
        )
    }

    static func clampPollInterval(_ secs: TimeInterval) -> TimeInterval {
        let fallback = secs.isFinite && secs > 0 ? secs : 45.0
        return min(max(fallback, 15.0), 300.0)
    }

    static func localFallback(
        libraryPath: String,
        libraryKind: LibraryKind,
        isOffline: Bool,
        isWritable: Bool,
        bookmark: NetworkVolumeBookmarkRecord?,
        probe: NetworkVolumeProbeInfo? = nil,
        overrideProfile: NetworkVolumeProfileMode = .auto
    ) -> NetworkMountStatusSnapshot {
        let effectiveProbe: NetworkVolumeProbeInfo = {
            if let probe { return probe }
            guard !libraryPath.isEmpty else { return .localDefault }
            return NetworkVolumeBookmarkStore.probeVolume(at: URL(fileURLWithPath: libraryPath))
        }()

        let detectedNetwork: Bool
        switch overrideProfile {
        case .on:
            detectedNetwork = true
        case .off:
            detectedNetwork = false
        case .auto:
            detectedNetwork = effectiveProbe.isNetworkVolume || (isOffline && bookmark != nil)
        }

        let mk: MountKind
        if isOffline {
            mk = .offline
        } else if detectedNetwork {
            mk = .network
        } else {
            mk = .local
        }

        let serverDisplay = effectiveProbe.serverDisplayName
            ?? bookmark?.serverDisplayName
            ?? bookmark?.volumeName
        let netRO = (libraryKind == .troveManaged) && detectedNetwork && !isWritable
        let polling = (libraryKind == .inPlaceFolder) && detectedNetwork && overrideProfile != .off && !isOffline

        return NetworkMountStatusSnapshot(
            mountKind: mk,
            isNetworkMount: detectedNetwork,
            fsType: effectiveProbe.fsType ?? bookmark?.fsType,
            volumeIdentity: nil,
            mountPoint: effectiveProbe.mountPoint,
            serverDisplay: serverDisplay,
            networkMountReadonly: netRO,
            netProfile: overrideProfile,
            pollingFallback: polling,
            pollIntervalSecs: 45.0,
            fromRustBackend: false
        )
    }
}

/// Decoded result from `workflowMutate(op: "inplace.scan_network_changes")`.
struct NetworkChangesScanResult: Equatable, Sendable {
    let changedPaths: [String]
    let fullScan: Bool
    let scannedDirs: Int
    let offline: Bool

    init(changedPaths: [String], fullScan: Bool, scannedDirs: Int, offline: Bool = false) {
        self.changedPaths = changedPaths
        self.fullScan = fullScan
        self.scannedDirs = scannedDirs
        self.offline = offline
    }

    init?(ffiResponse: [String: Any]) {
        guard FFIJSON.isSuccess(ffiResponse) else { return nil }
        let d = FFIJSON.unwrapData(ffiResponse)
        guard d["changedPaths"] != nil || d["fullScan"] != nil || d["scannedDirs"] != nil else {
            return nil
        }
        self.changedPaths = FFIJSON.strArray(d, "changedPaths") ?? []
        self.fullScan = FFIJSON.bool(d, "fullScan") ?? false
        self.scannedDirs = FFIJSON.int(d, "scannedDirs") ?? 0
        self.offline = FFIJSON.bool(d, "offline") ?? false
    }
}

// MARK: - Per-Window Network Volume Coordinator & Low-Overhead Poller

/// Decoupled coordinator owning per-window network mount status, active/background polling lifecycle,
/// and reconnect progress so `AppState` needs zero extra stored `@Published` properties.
@MainActor
final class NetworkVolumeCoordinator: ObservableObject {
    static let shared = NetworkVolumeCoordinator()

    private struct SessionEntry {
        weak var appState: AppState?
        var libraryPath: String = ""
        var libraryId: String = ""
        var status: NetworkMountStatusSnapshot? = nil
        var bookmark: NetworkVolumeBookmarkRecord? = nil
        var isReconnecting: Bool = false
        var pollTask: Task<Void, Never>? = nil
        var lastPollCompletedAt: Date? = nil
        var statusFetchGeneration: UInt64 = 0
    }

    @Published private(set) var revision: UInt64 = 0

    private var sessions: [UUID: SessionEntry] = [:]
    private var pendingMountNetProfiles: [String: NetworkVolumeProfileMode] = [:]
    private var isAppActive: Bool = true
    private var lifecycleObservers: [NSObjectProtocol] = []

    private init() {
        isAppActive = NSApp?.isActive ?? true
        installAppLifecycleObservers()
    }

    private func installAppLifecycleObservers() {
        let nc = NotificationCenter.default
        let becameActive = nc.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppActiveChanged(true)
            }
        }
        let resignedActive = nc.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppActiveChanged(false)
            }
        }
        lifecycleObservers = [becameActive, resignedActive]
    }

    private func handleAppActiveChanged(_ active: Bool) {
        guard isAppActive != active else { return }
        isAppActive = active
        pruneDeadSessions()
        for (sid, entry) in sessions {
            if active {
                if let st = entry.appState {
                    syncPoller(for: st)
                }
            } else {
                sessions[sid]?.pollTask?.cancel()
                sessions[sid]?.pollTask = nil
            }
        }
    }

    private func pruneDeadSessions() {
        let deadIds = sessions.compactMap { (sid, entry) -> UUID? in
            if entry.appState == nil {
                entry.pollTask?.cancel()
                return sid
            }
            return nil
        }
        for sid in deadIds {
            sessions.removeValue(forKey: sid)
        }
    }

    // MARK: - Pending Wizard Net-Profile Handoff

    func setPendingMountNetProfile(_ mode: NetworkVolumeProfileMode, forPath path: String) {
        let key = URL(fileURLWithPath: path).standardizedFileURL.path
        if mode == .auto {
            pendingMountNetProfiles.removeValue(forKey: key)
        } else {
            pendingMountNetProfiles[key] = mode
        }
    }

    func consumePendingMountNetProfile(forPath path: String) -> NetworkVolumeProfileMode {
        let key = URL(fileURLWithPath: path).standardizedFileURL.path
        return pendingMountNetProfiles.removeValue(forKey: key) ?? .auto
    }

    // MARK: - Session Accessors

    func status(for sessionId: UUID) -> NetworkMountStatusSnapshot? {
        sessions[sessionId]?.status
    }

    func bookmark(for sessionId: UUID) -> NetworkVolumeBookmarkRecord? {
        sessions[sessionId]?.bookmark
    }

    func isReconnecting(for sessionId: UUID) -> Bool {
        sessions[sessionId]?.isReconnecting ?? false
    }

    func isPollerRunning(for sessionId: UUID) -> Bool {
        sessions[sessionId]?.pollTask != nil
    }

    func setStatus(
        _ snapshot: NetworkMountStatusSnapshot?,
        bookmark: NetworkVolumeBookmarkRecord? = nil,
        for appState: AppState,
        libraryPath: String,
        libraryId: String
    ) {
        let sid = appState.windowSessionId
        var entry = sessions[sid] ?? SessionEntry()
        entry.appState = appState
        entry.libraryPath = libraryPath
        entry.libraryId = libraryId
        entry.status = snapshot
        if let bookmark {
            entry.bookmark = bookmark
        } else if !libraryId.isEmpty {
            entry.bookmark = NetworkVolumeBookmarkStore.shared.record(forLibraryId: libraryId)
                ?? NetworkVolumeBookmarkStore.shared.record(forLibraryPath: libraryPath)
        } else if !libraryPath.isEmpty {
            entry.bookmark = NetworkVolumeBookmarkStore.shared.record(forLibraryPath: libraryPath)
        }
        sessions[sid] = entry
        revision &+= 1
    }

    func setReconnecting(_ reconnecting: Bool, for appState: AppState) {
        let sid = appState.windowSessionId
        var entry = sessions[sid] ?? SessionEntry()
        entry.appState = appState
        entry.isReconnecting = reconnecting
        sessions[sid] = entry
        revision &+= 1
    }

    func nextFetchGeneration(for appState: AppState) -> UInt64 {
        let sid = appState.windowSessionId
        var entry = sessions[sid] ?? SessionEntry()
        entry.appState = appState
        entry.statusFetchGeneration &+= 1
        let gen = entry.statusFetchGeneration
        sessions[sid] = entry
        return gen
    }

    func currentFetchGeneration(for sessionId: UUID) -> UInt64 {
        sessions[sessionId]?.statusFetchGeneration ?? 0
    }

    func stopPoller(for sessionId: UUID) {
        sessions[sessionId]?.pollTask?.cancel()
        sessions[sessionId]?.pollTask = nil
    }

    func clearSession(_ sessionId: UUID) {
        sessions[sessionId]?.pollTask?.cancel()
        sessions.removeValue(forKey: sessionId)
        revision &+= 1
    }

    // MARK: - Active-Only Low-Overhead Polling Loop (≈45s)

    func shouldPoll(appState: AppState, status: NetworkMountStatusSnapshot?) -> Bool {
        guard appState.libHandle != nil,
              appState.libraryKind == .inPlaceFolder,
              !appState.isApplePhotosLibrary,
              !appState.libraryPath.isEmpty,
              !appState.isInPlaceOfflineReadOnly
        else {
            return false
        }
        #if TROVE_VERIFY
        if appState.isLiveUITestMode {
            return false
        }
        #endif
        guard isAppActive else { return false }
        guard let status else { return false }
        guard status.mountKind != .offline, status.netProfile != .off else { return false }
        return status.pollingFallback || status.isNetworkMount || status.netProfile == .on
    }

    func syncPoller(for appState: AppState) {
        let sid = appState.windowSessionId
        let currentStatus = sessions[sid]?.status
        guard shouldPoll(appState: appState, status: currentStatus) else {
            stopPoller(for: sid)
            return
        }
        if sessions[sid]?.pollTask != nil {
            return
        }

        let intervalSecs = currentStatus?.pollIntervalSecs ?? 45.0
        let libPathSnap = appState.libraryPath

        var entry = sessions[sid] ?? SessionEntry()
        entry.appState = appState
        entry.pollTask = Task { @MainActor [weak self, weak appState] in
            while !Task.isCancelled {
                let sleepNs = UInt64(NetworkMountStatusSnapshot.clampPollInterval(intervalSecs) * 1_000_000_000.0)
                try? await Task.sleep(nanoseconds: sleepNs)
                guard !Task.isCancelled, let self, let appState else { break }
                guard appState.libraryPath == libPathSnap else { break }

                let latestStatus = self.sessions[sid]?.status
                guard self.shouldPoll(appState: appState, status: latestStatus) else { break }
                if appState.isReconcilingInPlace { continue }

                _ = await self.pollOnce(for: appState)
            }
            self?.sessions[sid]?.pollTask = nil
        }
        sessions[sid] = entry
    }

    /// Executes a single `inplace.scan_network_changes` poll and feeds any changed paths
    /// into `AppState.reconcileInPlaceLibrary(changedPaths:fullScan:silent:)`.
    @discardableResult
    func pollOnce(for appState: AppState) async -> NetworkChangesScanResult? {
        guard let lib = appState.libHandle,
              appState.libraryKind == .inPlaceFolder,
              !appState.isApplePhotosLibrary,
              !appState.isInPlaceOfflineReadOnly,
              !appState.isReconcilingInPlace
        else {
            return nil
        }

        let sid = appState.windowSessionId
        let pathSnap = appState.libraryPath
        let wq = appState.writeQueue

        // Check volume reachability off-main before invoking Rust dir scan.
        let reachable: Bool = await Task.detached(priority: .utility) {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: pathSnap, isDirectory: &isDir) && isDir.boolValue
        }.value

        guard appState.libHandle === lib, appState.libraryPath == pathSnap else { return nil }
        if !reachable {
            await appState.refreshNetworkMountStatusAsync()
            stopPoller(for: sid)
            return nil
        }

        let rawResponse: [String: Any]? = await withCheckedContinuation { cont in
            wq.async {
                let res = lib.workflowMutate(op: "inplace.scan_network_changes", payload: [:])
                cont.resume(returning: res)
            }
        }

        guard appState.libHandle === lib, appState.libraryPath == pathSnap else { return nil }
        sessions[sid]?.lastPollCompletedAt = Date()

        guard let rawResponse, let scanResult = NetworkChangesScanResult(ffiResponse: rawResponse) else {
            return nil
        }

        if scanResult.offline {
            await appState.refreshNetworkMountStatusAsync()
            stopPoller(for: sid)
            return scanResult
        }

        if scanResult.fullScan || !scanResult.changedPaths.isEmpty {
            _ = await appState.reconcileInPlaceLibrary(
                changedPaths: scanResult.fullScan ? [] : scanResult.changedPaths,
                fullScan: scanResult.fullScan,
                silent: true
            )
        }
        return scanResult
    }
}

// MARK: - AppState Network Volume Lifecycle, Read-Only Reason & Reconnect Actions

extension AppState {
    /// Current cached mount status for this window's active library.
    var networkMountStatus: NetworkMountStatusSnapshot? {
        NetworkVolumeCoordinator.shared.status(for: windowSessionId)
    }

    /// Recorded remount bookmark for the active library, if it lives on a network share.
    var activeNetworkVolumeBookmark: NetworkVolumeBookmarkRecord? {
        if let cached = NetworkVolumeCoordinator.shared.bookmark(for: windowSessionId) {
            return cached
        }
        guard !libraryPath.isEmpty else { return nil }
        let libKey = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
        return NetworkVolumeBookmarkStore.shared.record(forLibraryId: libKey)
            ?? NetworkVolumeBookmarkStore.shared.record(forLibraryPath: libraryPath)
    }

    /// True when the active library is detected or configured as residing on a network volume (SMB/NFS/NAS).
    var isActiveLibraryNetworkVolume: Bool {
        if let status = networkMountStatus {
            if status.netProfile == .off { return false }
            if status.isNetworkMount || status.netProfile == .on || status.mountKind == .network {
                return true
            }
        }
        if activeNetworkVolumeBookmark != nil {
            return true
        }
        return false
    }

    /// Human-readable server/share display string for UI banners and toasts (never contains credentials).
    var activeNetworkVolumeServerDisplay: String? {
        networkMountStatus?.serverDisplay
            ?? activeNetworkVolumeBookmark?.serverDisplayName
            ?? activeNetworkVolumeBookmark?.volumeName
    }

    /// Active network volume profile mode (`auto`, `on`, or `off`).
    var activeNetworkVolumeProfileMode: NetworkVolumeProfileMode {
        networkMountStatus?.netProfile ?? .auto
    }

    /// True while a user-initiated NetFS remount is in progress for this window.
    var isReconnectingNetworkVolume: Bool {
        NetworkVolumeCoordinator.shared.isReconnecting(for: windowSessionId)
    }

    /// Derives network-volume read-only reasons for `AppState.activeReadOnlyReason`:
    /// - `.trovelibOnNetworkVolumeForbidden` when a `.troveManaged` library on SMB/NFS is opened read-only
    /// - `.networkVolumeOffline(serverName:)` when a network-backed In-Place root is disconnected
    var networkVolumeReadOnlyReason: ReadOnlyReason? {
        let status = networkMountStatus
        if libraryKind == .troveManaged {
            if status?.networkMountReadonly == true {
                return .trovelibOnNetworkVolumeForbidden
            }
            if !summary.storageWritable, status?.isNetworkMount == true {
                return .trovelibOnNetworkVolumeForbidden
            }
        }
        if isInPlaceOfflineReadOnly {
            let bookmark = NetworkVolumeCoordinator.shared.bookmark(for: windowSessionId)
            let isNet = (status?.isNetworkMount == true)
                || (status?.mountKind == .network)
                || (bookmark != nil)
            if isNet {
                let server = status?.serverDisplay
                    ?? bookmark?.serverDisplayName
                    ?? bookmark?.volumeName
                return .networkVolumeOffline(serverName: server)
            }
        }
        return nil
    }

    /// Checks whether the active library OR any target delete item resides on a network volume.
    func isActiveLibraryOrTargetsOnNetworkVolume(_ items: [InPlaceDeleteItem]) -> Bool {
        if isActiveLibraryNetworkVolume {
            return true
        }
        for item in items.prefix(5) {
            if let p = item.diskPath, !p.isEmpty {
                let probe = NetworkVolumeBookmarkStore.probeVolume(at: URL(fileURLWithPath: p))
                if probe.isNetworkVolume { return true }
            }
        }
        return false
    }

    func syncNetworkVolumeLifecycleOnLibraryChange(path: String, summary: [String: Any]?) {
        NetworkVolumeCoordinator.shared.clearSession(windowSessionId)
        let libId = summary.flatMap { FFIJSON.nonEmptyStr($0, "library_key", "libraryId", "library_id") }
            ?? TrovePaths.libraryKey(for: URL(fileURLWithPath: path))
        Task { @MainActor [weak self, weak lib = libHandle] in
            guard let self, let lib, self.libHandle === lib else { return }
            await self.refreshNetworkMountStatusAsync(openingLibraryId: libId)
        }
    }

    @discardableResult
    func refreshNetworkMountStatusAsync(openingLibraryId: String? = nil) async -> NetworkMountStatusSnapshot? {
        guard let lib = libHandle, !libraryPath.isEmpty else { return nil }
        let coord = NetworkVolumeCoordinator.shared
        let fetchGen = coord.nextFetchGeneration(for: self)
        let pathSnap = libraryPath
        let kindSnap = libraryKind
        let offlineSnap = isInPlaceOfflineReadOnly
        let writableSnap = summary.storageWritable
        let libId = openingLibraryId ?? TrovePaths.libraryKey(for: URL(fileURLWithPath: pathSnap))
        let existingProfile = activeNetworkVolumeProfileMode

        let outcome: (snapshot: NetworkMountStatusSnapshot, bookmark: NetworkVolumeBookmarkRecord?) =
            await Task.detached(priority: .utility) {
                let url = URL(fileURLWithPath: pathSnap)
                let store = NetworkVolumeBookmarkStore.shared
                let probe = openingLibraryId != nil && kindSnap == .inPlaceFolder
                    ? NetworkVolumeBookmarkStore.probeVolume(at: url) : nil
                let bookmark = probe.flatMap { store.recordIfNetworkVolume(libraryId: libId, libraryURL: url, probe: $0) }
                    ?? store.record(forLibraryId: libId)
                    ?? store.record(forLibraryPath: pathSnap)
                let raw = lib.workflowGet(section: "storage_mount_status")
                let status = raw.flatMap { NetworkMountStatusSnapshot(ffiResponse: $0) }
                    ?? NetworkMountStatusSnapshot.localFallback(
                        libraryPath: pathSnap,
                        libraryKind: kindSnap,
                        isOffline: offlineSnap,
                        isWritable: writableSnap,
                        bookmark: bookmark,
                        probe: probe,
                        overrideProfile: existingProfile
                    )
                return (status, bookmark)
            }.value

        guard libHandle === lib,
              libraryPath == pathSnap,
              coord.currentFetchGeneration(for: windowSessionId) == fetchGen
        else { return nil }
        let prevReason = activeReadOnlyReason
        coord.setStatus(
            outcome.snapshot,
            bookmark: outcome.bookmark,
            for: self,
            libraryPath: pathSnap,
            libraryId: libId
        )
        if activeReadOnlyReason != prevReason {
            objectWillChange.send()
        }
        coord.syncPoller(for: self)
        return outcome.snapshot
    }

    /// Updates the per-library network volume profile (`auto` / `on` / `off`) via `storage.set_net_profile`.
    func setNetworkVolumeProfile(_ mode: NetworkVolumeProfileMode, silent: Bool = false) {
        Task { @MainActor [weak self] in
            _ = await self?.setNetworkVolumeProfileAsync(mode, silent: silent)
        }
    }

    @discardableResult
    func setNetworkVolumeProfileAsync(_ mode: NetworkVolumeProfileMode, silent: Bool = false) async -> Bool {
        guard let lib = libHandle, !libraryPath.isEmpty else { return false }
        let pathSnap = libraryPath
        let result: (success: Bool, message: String?) = await withCheckedContinuation { cont in
            writeQueue.async {
                let res = lib.workflowMutate(op: "storage.set_net_profile", payload: ["profile": mode.rawValue])
                let ok = FFIJSON.isSuccess(res)
                let detail = ok ? nil : (res.flatMap { FFIJSON.nonEmptyStr($0, "message", "error") }
                    ?? TroveLibraryHandle.lastError()?.displayText)
                cont.resume(returning: (ok, detail))
            }
        }

        guard libHandle === lib, libraryPath == pathSnap else { return false }
        guard result.success else {
            let message = result.message ?? TroveL10n.t("netvol.toast.no_confirmation", fallback: "未收到保存确认，已保留原设置")
            showToast(
                TroveL10n.f("netvol.toast.profile_update_failed", fallback: "更新网络卷模式失败：%@", message),
                severity: .warning
            )
            return false
        }
        await refreshNetworkMountStatusAsync()
        if !silent, libHandle === lib {
            showToast(
                TroveL10n.f("netvol.toast.profile_updated", fallback: "网络卷模式已设为「%@」", mode.label),
                severity: .info
            )
        }
        return true
    }

    /// Explicitly triggered by user action (e.g. clicking "重新连接网络卷").
    /// Uses `NetworkVolumeMounter` (`NetFSMountURLAsync`) with Keychain / interactive auth,
    /// then seamlessly reconciles or reopens the library once the share is mounted.
    func reconnectActiveNetworkVolume() {
        Task { @MainActor [weak self] in
            _ = await self?.reconnectActiveNetworkVolumeAsync()
        }
    }

    @discardableResult
    func reconnectActiveNetworkVolumeAsync() async -> Bool {
        guard !isReconnectingNetworkVolume else { return false }
        guard let bookmark = activeNetworkVolumeBookmark else {
            showToast(
                TroveL10n.t("netvol.toast.no_bookmark", fallback: "未找到此网络卷的重连书签，请在 Finder 按 ⌘K 重新挂载后点按「重新扫描」"),
                severity: .warning
            )
            return false
        }

        let displayTarget = bookmark.serverDisplayName ?? bookmark.volumeName ?? bookmark.libraryPath
        NetworkVolumeCoordinator.shared.setReconnecting(true, for: self)
        showToast(
            TroveL10n.f("netvol.toast.reconnecting", fallback: "正在重新连接网络卷「%@」…", displayTarget),
            severity: .info
        )

        let mountResult = await NetworkVolumeMounter.shared.remount(
            record: bookmark,
            userInitiated: true,
            allowAuthUI: true
        )
        NetworkVolumeCoordinator.shared.setReconnecting(false, for: self)

        switch mountResult {
        case .success(let mounted):
            let resolvedPath = mounted.resolvedLibraryURL.path
            let currentNorm = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: libraryPath))
            let resolvedNorm = ImportPipelineController.canonicalNormalizedPath(mounted.resolvedLibraryURL)

            if libraryKind == .inPlaceFolder && libHandle != nil && currentNorm == resolvedNorm {
                _ = await reconcileInPlaceLibrary(changedPaths: [], fullScan: true, silent: true)
                _ = await refreshNetworkMountStatusAsync()
            } else {
                openLibrary(path: resolvedPath)
            }
            showToast(
                TroveL10n.f("netvol.toast.reconnected", fallback: "已重新连接网络卷「%@」并恢复访问", displayTarget),
                severity: .success
            )
            return true

        case .failure(let err):
            if case .cancelled = err {
                showToast(
                    TroveL10n.t("netvol.toast.reconnect_cancelled", fallback: "已取消重新连接网络卷"),
                    severity: .info
                )
            } else {
                showToast(
                    TroveL10n.f("netvol.toast.reconnect_failed", fallback: "无法重新连接网络卷：%@", err.localizedDescription),
                    severity: .warning
                )
            }
            return false
        }
    }
}
