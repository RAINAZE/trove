import AppKit
import Combine
import CoreServices
import Foundation

// MARK: - Managed-Library External Edit Auto-Revision Watcher

private final class WeakExternalEditStreamBox: @unchecked Sendable {
    weak var streamOwner: ManagedMediaFSEventStream?
    init(_ owner: ManagedMediaFSEventStream) {
        self.streamOwner = owner
    }
}

private let externalEditBoxRetain: CFAllocatorRetainCallBack = { ptr in
    guard let ptr else { return nil }
    _ = Unmanaged<WeakExternalEditStreamBox>.fromOpaque(ptr).retain()
    return ptr
}

private let externalEditBoxRelease: CFAllocatorReleaseCallBack = { ptr in
    guard let ptr else { return }
    Unmanaged<WeakExternalEditStreamBox>.fromOpaque(ptr).release()
}

/// Focused FSEvents stream strictly watching `<managedLibrary.trovelib>/media/` for external editor saves.
/// Never created for In-Place libraries, EagleLegacy libraries, or read-only libraries.
private final class ManagedMediaFSEventStream: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.trove.external-edit.fsevents", qos: .utility)
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    let mediaDirPath: String
    private let onCandidatePaths: @Sendable ([String]) -> Void

    init(mediaDirPath: String, onCandidatePaths: @escaping @Sendable ([String]) -> Void) {
        self.mediaDirPath = mediaDirPath
        self.onCandidatePaths = onCandidatePaths
    }

    deinit {
        stop()
    }

    func start() {
        let alreadyRunning = lock.withLock { stream != nil }
        guard !alreadyRunning else { return }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: mediaDirPath, isDirectory: &isDir),
              isDir.boolValue
        else { return }

        let paths = [mediaDirPath] as CFArray
        let weakBox = WeakExternalEditStreamBox(self)
        let ref: FSEventStreamRef? = withExtendedLifetime(weakBox) {
            var ctx = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(weakBox).toOpaque(),
                retain: externalEditBoxRetain,
                release: externalEditBoxRelease,
                copyDescription: nil
            )
            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
            )
            let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, _, _ in
                guard let info, numEvents > 0 else { return }
                let box = Unmanaged<WeakExternalEditStreamBox>.fromOpaque(info).takeUnretainedValue()
                guard let owner = box.streamOwner else { return }
                let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
                if !cfPaths.isEmpty {
                    owner.onCandidatePaths(cfPaths)
                }
            }
            return FSEventStreamCreate(
                kCFAllocatorDefault,
                callback,
                &ctx,
                paths,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                0.35,
                flags
            )
        }
        guard let ref else { return }

        let installed = lock.withLock { () -> Bool in
            guard stream == nil else { return false }
            stream = ref
            return true
        }
        if !installed {
            FSEventStreamRelease(ref)
            return
        }
        FSEventStreamSetDispatchQueue(ref, queue)
        FSEventStreamStart(ref)
    }

    func stop() {
        let refToStop: FSEventStreamRef? = lock.withLock {
            let r = stream
            stream = nil
            return r
        }
        if let ref = refToStop {
            FSEventStreamStop(ref)
            FSEventStreamInvalidate(ref)
            FSEventStreamRelease(ref)
        }
    }
}

/// Automatically snapshots revisions and refreshes thumbnails/metadata when a `.trovelib` managed-library
/// asset opened in an external editor (Photoshop, Pixelmator, Affinity, Preview, etc.) is saved back to disk.
///
/// Hard data-safety guarantees:
/// - **In-Place (`.inPlaceFolder`), EagleLegacy (`.library`), and Read-Only / Sync-Conflicted libraries
///   are 100% skipped with zero watchers and zero disk/catalog mutations.**
/// - Suppresses Trove's own catalog/media writes via `libHandle.lastSelfWriteMs` and self-revision timestamps.
/// - Waits for file write quiescence (mtime + size stable across two probes) before calling
///   `TroveLibraryHandle.createRevision(assetId:label:source: .externalEdit)` on `appState.writeQueue`.
@MainActor
final class ExternalEditWatcher: ObservableObject {
    static let shared = ExternalEditWatcher()

    private static let enabledDefaultsKey = "trove.externalEdit.autoRevisionEnabled"
    private static let legacyEnabledDefaultsKey = "trove.v095.externalEditAutoRevisionEnabled"
    nonisolated private static let preEditSourceWire = "external_edit_pre"
    private static let preEditSyncTimeoutMs: Int = 450
    private static let registrationTTLSeconds: TimeInterval = 12 * 3600
    private static let selfWriteSuppressionMs: UInt64 = 2_800
    private static let selfRevisionCooldownSec: TimeInterval = 4.5

    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledDefaultsKey)
            reconcileActiveStreams()
        }
    }

    @Published private(set) var watchedAssetCount: Int = 0
    @Published private(set) var lastCapturedSummary: String? = nil

    struct FileSnapshot: Equatable, Sendable {
        let mtimeSec: TimeInterval
        let sizeBytes: UInt64
    }

    private struct WatchedAssetRecord {
        let assetId: String
        let canonicalPath: String
        let libraryPath: String
        let sessionId: UUID
        var baseline: FileSnapshot
        let registeredAt: Date
        var preferredEditorName: String?
    }

    private var hasStartedObserving: Bool = false
    private var cancellables: Set<AnyCancellable> = []
    private var sessionCancellables: [UUID: Set<AnyCancellable>] = [:]
    private var mediaStreamsBySessionId: [UUID: (libraryPath: String, stream: ManagedMediaFSEventStream)] = [:]
    private var watchedByCanonicalPath: [String: WatchedAssetRecord] = [:]
    private var pendingDebounceTasks: [String: Task<Void, Never>] = [:]
    private var lastSelfRevisionUptimeByAssetId: [String: TimeInterval] = [:]
    private var preEditCapturedBaselineByKey: [String: FileSnapshot] = [:]
    private var preEditInFlightKeys: Set<String> = []
    private var recentExternalAppName: String? = nil
    private var workspaceObservers: [NSObjectProtocol] = []

    private init() {
        let ud = UserDefaults.standard
        if ud.object(forKey: Self.enabledDefaultsKey) != nil {
            self.isEnabled = ud.bool(forKey: Self.enabledDefaultsKey)
        } else if ud.object(forKey: Self.legacyEnabledDefaultsKey) != nil {
            self.isEnabled = ud.bool(forKey: Self.legacyEnabledDefaultsKey)
        } else {
            self.isEnabled = true
        }
    }

    // MARK: - Pure Eligibility & Filename Guards

    /// Returns `true` ONLY for writable, conflict-free native `.trovelib` managed libraries.
    /// In-Place, EagleLegacy, and read-only libraries ALWAYS return `false`.
    static func isEligibleManagedLibrary(_ appState: AppState) -> Bool {
        guard let lib = appState.libHandle,
              appState.libraryKind == .troveManaged,
              appState.isWritable,
              lib.isWritable,
              !appState.hasSyncConflict,
              appState.cloudConflictVersions.isEmpty,
              !appState.isSafeModeActive,
              appState.shouldPersistUserPreferences
        else { return false }
        return !appState.libraryPath.isEmpty
    }

    /// Rejects revision snapshot files (`<parentId>__rev<N>__<stem>.<ext>`), hidden/temp/partial files,
    /// and iCloud placeholder files so they never trigger self-recursive snapshots.
    nonisolated static func isIgnoredMediaFilename(_ filename: String) -> Bool {
        let name = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return true }
        if name.hasPrefix(".") || name.hasSuffix("~") { return true }
        let lower = name.lowercased()
        if lower == ".ds_store"
            || lower.hasSuffix(".tmp")
            || lower.hasSuffix(".temp")
            || lower.hasSuffix(".part")
            || lower.hasSuffix(".crdownload")
            || lower.hasSuffix(".download")
            || lower.hasSuffix(".icloud")
            || lower.hasSuffix(".sb-")
            || lower.contains(".sb-")
        {
            return true
        }
        if isRevisionFilename(name) {
            return true
        }
        return false
    }

    nonisolated static func isRevisionFilename(_ filename: String) -> Bool {
        guard let revRange = filename.range(of: "__rev") else { return false }
        let after = filename[revRange.upperBound...]
        guard let endRange = after.range(of: "__") else { return false }
        let token = after[..<endRange.lowerBound]
        guard !token.isEmpty else { return false }
        // Legacy sequential naming: `<id>__rev<N>__<stem>.<ext>`
        if token.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return true
        }
        // v1.0 HLC collision-free naming: `<id>__rev_<hlc_b32>__<stem>.<ext>`
        if token.hasPrefix("_") {
            let hlc = token.dropFirst()
            return !hlc.isEmpty && hlc.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
        return false
    }

    nonisolated static func sampleFileSnapshot(atPath path: String) -> FileSnapshot? {
        guard !path.isEmpty,
              !ApplePhotosURI.isApplePhotosPath(path),
              !ICloudPlatformService.isDataless(path: path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileType = attrs[.type] as? FileAttributeType,
              fileType == .typeRegular
        else { return nil }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return FileSnapshot(mtimeSec: mtime, sizeBytes: size)
    }

    // MARK: - Lifecycle Observation

    func startObserving() {
        guard !hasStartedObserving else { return }
        hasStartedObserving = true

        let myBundleId = Bundle.main.bundleIdentifier
        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                    return
                }
                let appBundleId = app.bundleIdentifier
                let appName = app.localizedName
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let appBundleId, appBundleId != myBundleId,
                       let appName, !appName.isEmpty
                    {
                        self.recentExternalAppName = appName
                    }
                }
            }
        )

        let mgr = WorkspaceWindowManager.shared
        mgr.$sessions
            .receive(on: RunLoop.main)
            .sink { [weak self] sessions in
                self?.syncSessionObservers(sessions)
                self?.reconcileActiveStreams()
            }
            .store(in: &cancellables)

        syncSessionObservers(mgr.sessions)
        reconcileActiveStreams()
    }

    func stopAll() {
        for task in pendingDebounceTasks.values {
            task.cancel()
        }
        pendingDebounceTasks.removeAll()
        for entry in mediaStreamsBySessionId.values {
            entry.stream.stop()
        }
        mediaStreamsBySessionId.removeAll()
        watchedByCanonicalPath.removeAll()
        preEditCapturedBaselineByKey.removeAll()
        preEditInFlightKeys.removeAll()
        watchedAssetCount = 0
        sessionCancellables.removeAll()
        cancellables.removeAll()
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            wsCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        hasStartedObserving = false
    }

    // MARK: - Explicit Registration (Called When Opening Asset in External App)

    func watchOpenedItems(
        appState: AppState,
        indices: [UInt32],
        editorAppName: String? = nil
    ) {
        guard isEnabled, Self.isEligibleManagedLibrary(appState), let lib = appState.libHandle else {
            return
        }
        for idx in indices {
            watchOpenedAsset(appState: appState, itemIdx: idx, lib: lib, editorAppName: editorAppName)
        }
        reconcileStream(for: appState)
    }

    func watchOpenedAsset(
        appState: AppState,
        itemIdx: UInt32,
        lib: TroveLibraryHandle? = nil,
        editorAppName: String? = nil
    ) {
        guard isEnabled,
              Self.isEligibleManagedLibrary(appState),
              let handle = lib ?? appState.libHandle,
              !appState.isItemHiddenInLockedVault(itemIdx: itemIdx),
              let assetId = handle.itemId(itemIdx: itemIdx),
              !assetId.isEmpty,
              let origPath = handle.originalPath(itemIdx: itemIdx),
              !origPath.isEmpty,
              !ApplePhotosURI.isApplePhotosPath(origPath),
              !ICloudPlatformService.isDataless(path: origPath)
        else { return }

        let fileURL = URL(fileURLWithPath: origPath)
        guard !Self.isIgnoredMediaFilename(fileURL.lastPathComponent) else { return }

        // Ensure file strictly resides inside the managed `.trovelib/media/` tree.
        let canonFile = ImportPipelineController.canonicalNormalizedPath(fileURL)
        let mediaDir = URL(fileURLWithPath: appState.libraryPath).appendingPathComponent("media", isDirectory: true)
        let canonMedia = ImportPipelineController.canonicalNormalizedPath(mediaDir)
        guard canonFile.hasPrefix(canonMedia + "/") else { return }

        guard let snap = Self.sampleFileSnapshot(atPath: origPath) else { return }

        pruneExpiredRegistrations()
        watchedByCanonicalPath[canonFile] = WatchedAssetRecord(
            assetId: assetId,
            canonicalPath: canonFile,
            libraryPath: appState.libraryPath,
            sessionId: appState.windowSessionId,
            baseline: snap,
            registeredAt: Date(),
            preferredEditorName: editorAppName
        )
        watchedAssetCount = watchedByCanonicalPath.count
        reconcileStream(for: appState)

        // P0-01: Capture an APFS CoW baseline revision (`source: "external_edit_pre"`) BEFORE the
        // external editor opens the managed file so an in-place overwrite never destroys v0.
        ensurePreEditCoWSnapshotBeforeOpen(
            appState: appState,
            itemIdx: itemIdx,
            assetId: assetId,
            baseline: snap,
            lib: handle,
            editorAppName: editorAppName
        )
    }

    /// Async entry point for creating a pre-edit APFS CoW snapshot (`source: "external_edit_pre"`)
    /// on a writable managed `.trovelib` asset. Strictly fail-closed (0 disk writes) for In-Place / EagleLegacy / Read-Only libraries.
    @discardableResult
    func capturePreEditSnapshotIfNeeded(
        appState: AppState,
        itemIdx: UInt32,
        lib: TroveLibraryHandle? = nil,
        editorAppName: String? = nil
    ) async -> AssetRevisionCreateResult? {
        guard isEnabled,
              Self.isEligibleManagedLibrary(appState),
              let handle = lib ?? appState.libHandle,
              !appState.isItemHiddenInLockedVault(itemIdx: itemIdx),
              let assetId = handle.itemId(itemIdx: itemIdx),
              !assetId.isEmpty,
              let origPath = handle.originalPath(itemIdx: itemIdx),
              !origPath.isEmpty,
              !ApplePhotosURI.isApplePhotosPath(origPath),
              !ICloudPlatformService.isDataless(path: origPath),
              let snap = Self.sampleFileSnapshot(atPath: origPath)
        else { return nil }

        let fileURL = URL(fileURLWithPath: origPath)
        guard !Self.isIgnoredMediaFilename(fileURL.lastPathComponent) else { return nil }
        let canonFile = ImportPipelineController.canonicalNormalizedPath(fileURL)
        let mediaDir = URL(fileURLWithPath: appState.libraryPath).appendingPathComponent("media", isDirectory: true)
        let canonMedia = ImportPipelineController.canonicalNormalizedPath(mediaDir)
        guard canonFile.hasPrefix(canonMedia + "/") else { return nil }

        let dedupKey = Self.preEditDedupKey(libraryPath: appState.libraryPath, assetId: assetId)
        if preEditCapturedBaselineByKey[dedupKey] == snap || preEditInFlightKeys.contains(dedupKey) {
            return nil
        }
        preEditInFlightKeys.insert(dedupKey)
        let label = Self.preEditRevisionLabel(editorAppName: editorAppName)
        let wq = appState.writeQueue
        let result: (created: AssetRevisionCreateResult?, alreadyBackedUp: Bool) = await withCheckedContinuation { cont in
            wq.async {
                let outcome = Self.createPreEditRevisionIfNeededSync(
                    lib: handle,
                    itemIdx: itemIdx,
                    assetId: assetId,
                    baseline: snap,
                    label: label
                )
                cont.resume(returning: outcome)
            }
        }
        preEditInFlightKeys.remove(dedupKey)
        if result.created != nil || result.alreadyBackedUp {
            preEditCapturedBaselineByKey[dedupKey] = snap
        }
        if let created = result.created {
            TroveDiagnostics.shared.log(
                "ExternalEditWatcher captured pre-edit CoW snapshot v\(created.revNum) for asset \(assetId) (source=\(Self.preEditSourceWire))",
                level: .info,
                category: .library
            )
        }
        return result.created
    }

    private func ensurePreEditCoWSnapshotBeforeOpen(
        appState: AppState,
        itemIdx: UInt32,
        assetId: String,
        baseline: FileSnapshot,
        lib: TroveLibraryHandle,
        editorAppName: String?
    ) {
        let dedupKey = Self.preEditDedupKey(libraryPath: appState.libraryPath, assetId: assetId)
        guard preEditCapturedBaselineByKey[dedupKey] != baseline,
              !preEditInFlightKeys.contains(dedupKey)
        else { return }

        preEditInFlightKeys.insert(dedupKey)
        let label = Self.preEditRevisionLabel(editorAppName: editorAppName)
        let wq = appState.writeQueue
        let sem = DispatchSemaphore(value: 0)

        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var created: AssetRevisionCreateResult? = nil
            var alreadyBackedUp: Bool = false
            var completed: Bool = false
        }
        let box = Box()

        wq.async { [weak self] in
            let outcome = Self.createPreEditRevisionIfNeededSync(
                lib: lib,
                itemIdx: itemIdx,
                assetId: assetId,
                baseline: baseline,
                label: label
            )
            box.lock.withLock {
                box.created = outcome.created
                box.alreadyBackedUp = outcome.alreadyBackedUp
                box.completed = true
            }
            sem.signal()

            if let created = outcome.created {
                TroveDiagnostics.shared.log(
                    "ExternalEditWatcher captured pre-edit CoW snapshot v\(created.revNum) for asset \(assetId) (source=\(Self.preEditSourceWire))",
                    level: .info,
                    category: .library
                )
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.preEditInFlightKeys.remove(dedupKey)
                if outcome.created != nil || outcome.alreadyBackedUp {
                    self.preEditCapturedBaselineByKey[dedupKey] = baseline
                }
            }
        }

        // Wait briefly so APFS clonefile(2) finishes strictly BEFORE NSWorkspace launches the external editor,
        // without risking a main-thread stall on multi-GB files or busy write queues.
        _ = sem.wait(timeout: .now() + .milliseconds(Self.preEditSyncTimeoutMs))
        let doneNow = box.lock.withLock { (box.completed, box.created, box.alreadyBackedUp) }
        if doneNow.0 {
            preEditInFlightKeys.remove(dedupKey)
            if doneNow.1 != nil || doneNow.2 {
                preEditCapturedBaselineByKey[dedupKey] = baseline
            }
        }
    }

    private nonisolated static func preEditDedupKey(libraryPath: String, assetId: String) -> String {
        "\(libraryPath)|\(assetId)"
    }

    private nonisolated static func preEditRevisionLabel(editorAppName: String?) -> String {
        if let editor = editorAppName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !editor.isEmpty
        {
            return TroveL10n.f("sysops.ext_edit.pre_edit_label_app", fallback: "外部编辑前原版快照 · %@", editor)
        }
        return TroveL10n.t("sysops.ext_edit.pre_edit_label", fallback: "外部编辑前原版快照")
    }

    private nonisolated static func createPreEditRevisionIfNeededSync(
        lib: TroveLibraryHandle,
        itemIdx: UInt32,
        assetId: String,
        baseline: FileSnapshot,
        label: String
    ) -> (created: AssetRevisionCreateResult?, alreadyBackedUp: Bool) {
        guard lib.isWritable else { return (nil, false) }

        // If the newest archived revision already matches the active file's SHA-256 and byte length,
        // v0 is already safely preserved and we avoid redundant duplicate snapshots.
        if let existingRevs = lib.listRevisions(assetId: assetId),
           let latest = existingRevs.first,
           latest.sizeBytes == Int64(baseline.sizeBytes),
           let latestSha = latest.sha256Hex?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !latestSha.isEmpty
        {
            let detail = lib.itemDetailDict(itemIdx: itemIdx)
            let activeSha = (
                (detail?["contentSha256"] as? String)
                ?? (detail?["content_sha256"] as? String)
                ?? (detail?["sha256"] as? String)
            )?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let activeSha, !activeSha.isEmpty, activeSha == latestSha {
                return (nil, true)
            }
        }

        let payload: [String: Any] = [
            "assetId": assetId,
            "label": label,
            "source": preEditSourceWire,
        ]
        if let res = lib.workflowMutate(op: "revision.create", payload: payload),
           let created = parseRevisionCreateResult(from: res)
        {
            return (created, false)
        }

        // Graceful fallback ONLY if paired with a pre-v1.0 Rust binary whose VALID_SOURCES does not yet
        // list `"external_edit_pre"`. Never bypasses read-only / In-Place / dataless rejections.
        if let errText = TroveLibraryHandle.lastError()?.displayText.lowercased(),
           errText.contains("invalid revision source")
        {
            let fallback = lib.createRevision(assetId: assetId, label: label, source: .preRestore)
            return (fallback, false)
        }
        return (nil, false)
    }

    private nonisolated static func parseRevisionCreateResult(from response: [String: Any]) -> AssetRevisionCreateResult? {
        if let status = response["status"] as? String, status == "error" {
            return nil
        }
        let d = (response["data"] as? [String: Any]) ?? response
        if let ok = d["ok"] as? Bool, !ok {
            return nil
        }
        guard let memberId = ((d["memberId"] as? String) ?? (d["member_id"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
              !memberId.isEmpty
        else { return nil }
        func int64Val(_ v: Any?) -> Int64? {
            if let n = v as? NSNumber { return n.int64Value }
            if let i = v as? Int64 { return i }
            if let i = v as? Int { return Int64(i) }
            return nil
        }
        let shaRaw = ((d["sha256Hex"] as? String) ?? (d["sha256_hex"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return AssetRevisionCreateResult(
            memberId: memberId,
            revNum: int64Val(d["revNum"] ?? d["rev_num"]) ?? 0,
            relPath: (d["relPath"] as? String) ?? (d["rel_path"] as? String) ?? "",
            sizeBytes: int64Val(d["sizeBytes"] ?? d["size_bytes"]) ?? 0,
            sha256Hex: (shaRaw?.isEmpty == false) ? shaRaw : nil
        )
    }

    // MARK: - Stream Management Per Session

    private func syncSessionObservers(_ sessions: [UUID: AppState]) {
        let liveIds = Set(sessions.keys)
        for staleId in sessionCancellables.keys where !liveIds.contains(staleId) {
            sessionCancellables.removeValue(forKey: staleId)
            stopStream(forSessionId: staleId)
        }
        for (sid, appState) in sessions where sessionCancellables[sid] == nil {
            var bag = Set<AnyCancellable>()
            appState.$libraryPath
                .receive(on: RunLoop.main)
                .sink { [weak self, weak appState] _ in
                    guard let self, let appState else { return }
                    self.purgeWatches(forSessionId: appState.windowSessionId, excludingLibraryPath: appState.libraryPath)
                    self.reconcileStream(for: appState)
                }
                .store(in: &bag)
            appState.$summary
                .dropFirst()
                .receive(on: RunLoop.main)
                .sink { [weak self, weak appState] _ in
                    guard let self, let appState else { return }
                    self.reconcileStream(for: appState)
                }
                .store(in: &bag)
            sessionCancellables[sid] = bag
        }
    }

    private func reconcileActiveStreams() {
        let sessions = WorkspaceWindowManager.shared.sessions
        let liveIds = Set(sessions.keys)
        for staleId in Array(mediaStreamsBySessionId.keys) where !liveIds.contains(staleId) {
            stopStream(forSessionId: staleId)
        }
        for appState in sessions.values {
            reconcileStream(for: appState)
        }
    }

    private func reconcileStream(for appState: AppState) {
        let sid = appState.windowSessionId
        #if TROVE_VERIFY
        // In verification runs, only keep a stream when explicit assets are watched so headless probes stay deterministic.
        let hasExplicitForSession = watchedByCanonicalPath.values.contains(where: { $0.sessionId == sid })
        guard isEnabled, Self.isEligibleManagedLibrary(appState), hasExplicitForSession else {
            stopStream(forSessionId: sid)
            return
        }
        #else
        guard isEnabled, Self.isEligibleManagedLibrary(appState) else {
            stopStream(forSessionId: sid)
            return
        }
        #endif

        let libPath = appState.libraryPath
        if let existing = mediaStreamsBySessionId[sid], existing.libraryPath == libPath {
            return
        }
        stopStream(forSessionId: sid)

        let mediaDirPath = URL(fileURLWithPath: libPath)
            .appendingPathComponent("media", isDirectory: true)
            .standardizedFileURL.path
        let stream = ManagedMediaFSEventStream(mediaDirPath: mediaDirPath) { [weak self] paths in
            Task { @MainActor [weak self] in
                self?.handleMediaEvents(paths: paths, sessionId: sid, expectedLibraryPath: libPath)
            }
        }
        stream.start()
        mediaStreamsBySessionId[sid] = (libPath, stream)
    }

    private func stopStream(forSessionId sid: UUID) {
        if let existing = mediaStreamsBySessionId.removeValue(forKey: sid) {
            existing.stream.stop()
        }
        purgeWatches(forSessionId: sid, excludingLibraryPath: nil)
    }

    private func purgeWatches(forSessionId sid: UUID, excludingLibraryPath keepLibPath: String?) {
        var changed = false
        for (key, rec) in watchedByCanonicalPath where rec.sessionId == sid {
            if keepLibPath == nil || rec.libraryPath != keepLibPath {
                watchedByCanonicalPath.removeValue(forKey: key)
                pendingDebounceTasks.removeValue(forKey: key)?.cancel()
                let dedupKey = Self.preEditDedupKey(libraryPath: rec.libraryPath, assetId: rec.assetId)
                preEditCapturedBaselineByKey.removeValue(forKey: dedupKey)
                preEditInFlightKeys.remove(dedupKey)
                changed = true
            }
        }
        if changed {
            watchedAssetCount = watchedByCanonicalPath.count
        }
    }

    private func pruneExpiredRegistrations() {
        let cutoff = Date().addingTimeInterval(-Self.registrationTTLSeconds)
        var changed = false
        for (key, rec) in watchedByCanonicalPath where rec.registeredAt < cutoff {
            watchedByCanonicalPath.removeValue(forKey: key)
            changed = true
        }
        if changed {
            watchedAssetCount = watchedByCanonicalPath.count
        }
    }

    // MARK: - Event Debouncing, Quiescence & Auto-Revision Snapshot

    private func handleMediaEvents(paths: [String], sessionId: UUID, expectedLibraryPath: String) {
        guard isEnabled,
              let appState = WorkspaceWindowManager.shared.sessions[sessionId],
              appState.libraryPath == expectedLibraryPath,
              Self.isEligibleManagedLibrary(appState),
              let lib = appState.libHandle
        else { return }

        // Suppress FSEvents generated by Trove's own recent writes.
        let rustSelfMs = lib.lastSelfWriteMs
        if Self.isWithinWindow(rustMs: rustSelfMs, windowMs: Self.selfWriteSuppressionMs) {
            return
        }

        let uniquePaths = Array(Set(paths))
        for rawPath in uniquePaths {
            let url = URL(fileURLWithPath: rawPath)
            guard !Self.isIgnoredMediaFilename(url.lastPathComponent) else { continue }
            guard FileManager.default.fileExists(atPath: rawPath) else { continue }

            let canonPath = ImportPipelineController.canonicalNormalizedPath(url)
            pendingDebounceTasks[canonPath]?.cancel()
            pendingDebounceTasks[canonPath] = Task { @MainActor [weak self] in
                // Debounce bursty editor saves (0.9s) and verify write quiescence (0.3s).
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard !Task.isCancelled, let self else { return }

                let snap1 = await Task.detached(priority: .utility) {
                    Self.sampleFileSnapshot(atPath: rawPath)
                }.value
                guard let snap1, !Task.isCancelled else { return }

                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }

                let snap2 = await Task.detached(priority: .utility) {
                    Self.sampleFileSnapshot(atPath: rawPath)
                }.value
                guard let snap2, snap1 == snap2, !Task.isCancelled else { return }

                self.pendingDebounceTasks.removeValue(forKey: canonPath)
                await self.processStableExternalWrite(
                    rawPath: rawPath,
                    canonicalPath: canonPath,
                    snapshot: snap2,
                    sessionId: sessionId,
                    expectedLibraryPath: expectedLibraryPath
                )
            }
        }
    }

    private func processStableExternalWrite(
        rawPath: String,
        canonicalPath: String,
        snapshot: FileSnapshot,
        sessionId: UUID,
        expectedLibraryPath: String
    ) async {
        guard isEnabled,
              let appState = WorkspaceWindowManager.shared.sessions[sessionId],
              appState.libraryPath == expectedLibraryPath,
              Self.isEligibleManagedLibrary(appState),
              let lib = appState.libHandle
        else { return }

        // Re-check Trove self-write window right before snapshotting.
        if Self.isWithinWindow(rustMs: lib.lastSelfWriteMs, windowMs: Self.selfWriteSuppressionMs) {
            return
        }

        // Resolve target assetId: prefer explicit watch registration; otherwise locate existing managed asset.
        let resolved: (assetId: String, editorName: String?)?
        if let watched = watchedByCanonicalPath[canonicalPath] {
            guard snapshot.mtimeSec > watched.baseline.mtimeSec + 0.01
                    || snapshot.sizeBytes != watched.baseline.sizeBytes
            else { return }
            resolved = (watched.assetId, watched.preferredEditorName ?? recentExternalAppName)
        } else {
            // Unregistered edit in `<trovelib>/media/`: require a genuine mtime advance past catalog mtime
            // so freshly imported or restored files never false-trigger.
            let found: (assetId: String, catalogMtimeSec: TimeInterval)? = await Task.detached(priority: .utility) {
                let count = lib.itemCount
                for i in 0..<count {
                    let uIdx = UInt32(i)
                    guard let orig = lib.originalPath(itemIdx: uIdx), !orig.isEmpty else { continue }
                    let candCanon = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: orig))
                    if candCanon == canonicalPath,
                       let iid = lib.itemId(itemIdx: uIdx),
                       !iid.isEmpty
                    {
                        let mtimeNs = lib.itemMediaInfo(itemIdx: uIdx)?.mtimeNs ?? 0
                        let catalogSec = mtimeNs > 0 ? (Double(mtimeNs) / 1_000_000_000.0) : 0
                        return (iid, catalogSec)
                    }
                }
                return nil
            }.value

            guard let found else { return }
            guard found.catalogMtimeSec > 0, snapshot.mtimeSec > found.catalogMtimeSec + 1.5 else {
                return
            }
            // Register baseline now so subsequent saves in the same session are O(1) lookup.
            watchedByCanonicalPath[canonicalPath] = WatchedAssetRecord(
                assetId: found.assetId,
                canonicalPath: canonicalPath,
                libraryPath: expectedLibraryPath,
                sessionId: sessionId,
                baseline: snapshot,
                registeredAt: Date(),
                preferredEditorName: recentExternalAppName
            )
            watchedAssetCount = watchedByCanonicalPath.count
            resolved = (found.assetId, recentExternalAppName)
        }

        guard let target = resolved else { return }

        // Per-asset cooldown prevents duplicate snapshots from multi-step external save sequences.
        let nowUptime = ProcessInfo.processInfo.systemUptime
        if let lastRev = lastSelfRevisionUptimeByAssetId[target.assetId],
           (nowUptime - lastRev) < Self.selfRevisionCooldownSec
        {
            return
        }
        lastSelfRevisionUptimeByAssetId[target.assetId] = nowUptime

        // Update baseline immediately so concurrent save bursts compare against latest snapshot.
        if var rec = watchedByCanonicalPath[canonicalPath] {
            rec.baseline = snapshot
            watchedByCanonicalPath[canonicalPath] = rec
        }

        let label: String = {
            if let editor = target.editorName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !editor.isEmpty
            {
                return TroveL10n.f("sysops.ext_edit.rev_label_app", fallback: "外部编辑 · %@", editor)
            }
            return TroveL10n.t("sysops.ext_edit.rev_label_default", fallback: "外部编辑自动留痕")
        }()

        let assetId = target.assetId
        let wq = appState.writeQueue
        let outcome: (rev: AssetRevisionCreateResult?, reloaded: Bool) = await withCheckedContinuation { cont in
            wq.async {
                let created = lib.createRevision(
                    assetId: assetId,
                    label: label,
                    source: .externalEdit
                )
                let didReload = lib.reload()
                cont.resume(returning: (created, didReload))
            }
        }
        lastSelfRevisionUptimeByAssetId[assetId] = ProcessInfo.processInfo.systemUptime

        guard appState.libHandle === lib else { return }

        let dedupKey = Self.preEditDedupKey(libraryPath: expectedLibraryPath, assetId: assetId)
        if outcome.rev != nil {
            preEditCapturedBaselineByKey[dedupKey] = snapshot
        } else {
            preEditCapturedBaselineByKey.removeValue(forKey: dedupKey)
        }

        // Always refresh thumbnail & metadata caches when an external edit lands on a managed asset.
        appState.mediaPipeline?.invalidateItem(itemId: assetId)
        if outcome.reloaded {
            appState.mediaPipeline?.rebindItemIndices(lib: lib)
            appState.refreshSummary()
            appState.runQueryAndLayout()
        }
        appState.loadPrimaryInspector()
        appState.wallView?.requestRender()
        CoreSpotlightIndexer.shared.scheduleIncrementalSync(for: appState, reason: "external_edit")

        if let rev = outcome.rev {
            let displayName = appState.itemIndex(forItemId: assetId)
                .flatMap { lib.itemBrief(itemIdx: $0)?.name }
                ?? URL(fileURLWithPath: rawPath).lastPathComponent
            let msg = TroveL10n.f(
                "sysops.ext_edit.toast_saved",
                fallback: "已自动留存外部编辑版本 v%lld（%@）",
                rev.revNum,
                displayName
            )
            lastCapturedSummary = msg
            TroveDiagnostics.shared.log(
                "ExternalEditWatcher recorded revision v\(rev.revNum) for asset \(assetId) (source=external_edit)",
                level: .info,
                category: .library
            )
            if !PrivacyVaultController.shared.isPrivacyShieldActive {
                appState.showToast(
                    msg,
                    severity: .success,
                    viewActionTitle: TroveL10n.t("sysops.ext_edit.view_asset", fallback: "定位素材")
                ) { [weak appState] in
                    appState?.revealAndSelectItem(itemId: assetId)
                }
            }
        } else {
            TroveDiagnostics.shared.log(
                "ExternalEditWatcher refreshed thumbnail/metadata for edited managed asset \(assetId) (revision.create unavailable or declined)",
                level: .info,
                category: .library
            )
        }
    }

    private nonisolated static func isWithinWindow(rustMs: UInt64, windowMs: UInt64) -> Bool {
        guard rustMs > 0 else { return false }
        let nowMs = UInt64(max(0.0, Date().timeIntervalSince1970 * 1000.0))
        if nowMs <= rustMs { return true }
        return (nowMs - rustMs) < windowMs
    }
}
