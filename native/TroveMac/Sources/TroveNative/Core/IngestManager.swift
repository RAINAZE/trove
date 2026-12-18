import AppKit
import Darwin
import Foundation
import Security

/// Manages Trove's embedded zero-Python Rust loopback capture server (for the MV3 browser
/// extension and clipboard P4 URL collection) and native FSEvents Watch Folder rules.
@MainActor
final class IngestManager: ObservableObject {
    enum WatchRuleValidationError: LocalizedError, Equatable, Sendable {
        case emptyPath
        case notDirectory
        case insideCurrentLibrary
        case containsCurrentLibrary
        case duplicatePath

        var errorDescription: String? {
            switch self {
            case .emptyPath:
                return "请选择要监控的文件夹路径"
            case .notDirectory:
                return "所选路径不存在或不是普通文件夹"
            case .insideCurrentLibrary:
                return "不能监控当前资源库自身或其内部子目录（防循环导入）"
            case .containsCurrentLibrary:
                return "不能监控包含当前资源库的祖先目录（防循环导入）"
            case .duplicatePath:
                return "该文件夹已在监控规则列表中"
            }
        }
    }

    // MARK: - Published HTTP Capture State
    @Published var httpEnabled: Bool = true
    @Published var preferredPort: UInt16 = 8770
    @Published var fallbackSpan: UInt16 = 9
    @Published var tokenRequired: Bool = false
    @Published var authToken: String = ""
    @Published var defaultFolderId: String? = nil
    @Published var defaultTags: [String] = []

    @Published private(set) var serverState: IngestServerState = .stopped
    @Published private(set) var activePort: UInt16 = 0
    @Published private(set) var isFallbackPort: Bool = false
    @Published private(set) var lastHealthResult: IngestHealthResult? = nil
    @Published private(set) var isTestingConnection: Bool = false
    @Published private(set) var lastErrorMessage: String? = nil

    // MARK: - Published Watch Folder State
    @Published var watchEnabled: Bool = false
    @Published var watchRules: [WatchFolderRule] = []
    @Published private(set) var isScanningWatch: Bool = false
    @Published private(set) var isInPlaceWatching: Bool = false
    @Published private(set) var inPlaceWatchedRoot: String? = nil

    // MARK: - Published Activity & Recent Auto-Ingests
    @Published private(set) var recentIngests: [RecentIngestRecord] = []
    @Published private(set) var lastIngestPulseAt: Date? = nil
    @Published private(set) var sessionIngestedCount: Int = 0

    // MARK: - Published 6-Digit Pairing PIN State (Live from Rust `EVENT_PAIRING_PIN_ISSUED`)
    @Published private(set) var activePairingPIN: String? = nil
    @Published private(set) var pairingPINSecondsRemaining: Int = 0
    @Published private(set) var pairingPINClient: String? = nil
    private var pairingPINTimerTask: Task<Void, Never>? = nil

    /// Set to `true` by `TroveAppDelegate` on interactive app launch so headless probes can
    /// explicitly choose random ports without colliding with port 8770.
    var shouldAutoStartHTTP: Bool = false

    /// Multi-window single-port guard: only the primary/promoted HTTP port owner binds `127.0.0.1:8770`.
    /// Secondary windows keep `isPrimaryHTTPPortOwner = false` so opening multiple windows never causes port conflicts.
    var isPrimaryHTTPPortOwner: Bool = true

    private weak var appState: AppState?
    private weak var activeBridgeAppState: AppState?
    private var runtime: TroveIngestRuntimeHandle?
    private weak var boundLib: TroveLibraryHandle?
    private var boundLibraryPath: String = ""
    private var defaultFolderIdByLibraryKey: [String: String] = [:]
    private var watchRulesByLibraryKey: [String: [WatchFolderRule]] = [:]
    private var watchEnabledByLibraryKey: [String: Bool] = [:]
    private var legacyUnscopedWatchRules: [WatchFolderRule] = []
    private var legacyGlobalWatchEnabled: Bool = false
    private var hasMigratedLegacyGlobalWatch: Bool = false
    private var recentIngestLibraryPathByRecordId: [String: String] = [:]

    #if TROVE_VERIFY
    private let semanticBridgeOverrideLock = NSLock()
    nonisolated(unsafe) private var _semanticBridgeOverrideForTest: (@Sendable ([String: Any]) -> [String: Any]?)? = nil

    func setSemanticBridgeOverrideForTest(_ handler: (@Sendable ([String: Any]) -> [String: Any]?)?) {
        semanticBridgeOverrideLock.withLock {
            _semanticBridgeOverrideForTest = handler
        }
    }

    nonisolated private func semanticBridgeOverrideSnapshot() -> (@Sendable ([String: Any]) -> [String: Any]?)? {
        semanticBridgeOverrideLock.withLock { _semanticBridgeOverrideForTest }
    }
    #endif

    // 250ms coalesced incremental refresh state
    private struct PendingRefresh {
        var work: DispatchWorkItem?
        var count = 0
        var ids: [String] = []
    }
    private var pendingRefreshes: [String: PendingRefresh] = [:]

    private struct PersistedIngestConfig: Codable {
        var httpEnabled: Bool = true
        var preferredPort: UInt16 = 8770
        var tokenRequired: Bool = false
        var defaultTags: [String] = []
        var defaultFolderIdByLibraryKey: [String: String] = [:]
    }

    /// Per-library wire/disk wrapper around `WatchFolderRule` carrying `"libraryId"` (`TrovePaths.libraryKey`)
    /// matching Rust `trove-ingest::watch::WatchRule` (with aliases `"library_id"`, `"libraryKey"`, `"library_key"`).
    private struct PersistedWatchRuleRecord: Codable {
        var id: String
        var dir: String
        var enabled: Bool
        var mode: WatchImportMode
        var folderId: String?
        var preserveSubdirs: Bool
        var autoTags: [String]
        var importExisting: Bool
        var libraryId: String?

        init(rule: WatchFolderRule, libraryId: String?) {
            self.id = rule.id
            self.dir = rule.dir
            self.enabled = rule.enabled
            self.mode = rule.mode
            self.folderId = rule.folderId
            self.preserveSubdirs = rule.preserveSubdirs
            self.autoTags = rule.autoTags
            self.importExisting = rule.importExisting
            self.libraryId = libraryId.flatMap { $0.isEmpty ? nil : $0 }
        }

        var asWatchFolderRule: WatchFolderRule {
            WatchFolderRule(
                id: id,
                dir: dir,
                enabled: enabled,
                mode: mode,
                folderId: folderId,
                preserveSubdirs: preserveSubdirs,
                autoTags: autoTags,
                importExisting: importExisting
            )
        }

        enum CodingKeys: String, CodingKey {
            case id, dir, enabled, mode, folderId, preserveSubdirs, autoTags, importExisting
            case libraryId, library_id, libraryKey, library_key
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
            let primaryLib: String? =
                (try? c.decodeIfPresent(String.self, forKey: .libraryId))
                ?? (try? c.decodeIfPresent(String.self, forKey: .library_id))
            let rawLib: String? =
                primaryLib
                ?? (try? c.decodeIfPresent(String.self, forKey: .libraryKey))
                ?? (try? c.decodeIfPresent(String.self, forKey: .library_key))
            let trimmed: String? = rawLib?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
            self.libraryId = (trimmed?.isEmpty == false) ? trimmed : nil
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(dir, forKey: .dir)
            try c.encode(enabled, forKey: .enabled)
            try c.encode(mode, forKey: .mode)
            try c.encodeIfPresent(folderId, forKey: .folderId)
            try c.encode(preserveSubdirs, forKey: .preserveSubdirs)
            try c.encode(autoTags, forKey: .autoTags)
            try c.encode(importExisting, forKey: .importExisting)
            if let libId = libraryId, !libId.isEmpty {
                try c.encode(libId, forKey: .libraryId)
            }
        }
    }

    /// Unified `watch-rules.json` schema shared with Rust `WatchEngine::save_config_file()`:
    /// carries all libraries' rules (each tagged with `"libraryId"`) plus `enabledByLibraryKey`
    /// so Swift and Rust never overwrite each other's per-library rules on library switch.
    private struct PersistedWatchRulesFile: Codable {
        var enabled: Bool = false
        var enabledByLibraryKey: [String: Bool]? = nil
        var collectDefaultFolderId: String? = nil
        var collectDefaultTags: [String]? = nil
        var rules: [PersistedWatchRuleRecord] = []
        var rulesByLibraryKey: [String: [WatchFolderRule]]? = nil

        enum CodingKeys: String, CodingKey {
            case enabled
            case enabledByLibraryKey
            case collectDefaultFolderId
            case collectDefaultTags
            case rules
            case rulesByLibraryKey
        }

        init(
            enabled: Bool = false,
            enabledByLibraryKey: [String: Bool]? = nil,
            collectDefaultFolderId: String? = nil,
            collectDefaultTags: [String]? = nil,
            rules: [PersistedWatchRuleRecord] = [],
            rulesByLibraryKey: [String: [WatchFolderRule]]? = nil
        ) {
            self.enabled = enabled
            self.enabledByLibraryKey = enabledByLibraryKey
            self.collectDefaultFolderId = collectDefaultFolderId
            self.collectDefaultTags = collectDefaultTags
            self.rules = rules
            self.rulesByLibraryKey = rulesByLibraryKey
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
            self.enabledByLibraryKey = try? c.decodeIfPresent([String: Bool].self, forKey: .enabledByLibraryKey)
            self.collectDefaultFolderId = try? c.decodeIfPresent(String.self, forKey: .collectDefaultFolderId)
            self.collectDefaultTags = try? c.decodeIfPresent([String].self, forKey: .collectDefaultTags)
            self.rules = (try? c.decode([PersistedWatchRuleRecord].self, forKey: .rules)) ?? []
            self.rulesByLibraryKey = try? c.decodeIfPresent([String: [WatchFolderRule]].self, forKey: .rulesByLibraryKey)
        }
    }

    init() {
        loadPersistedState()
    }

    func attach(appState: AppState) {
        self.appState = appState
        self.activeBridgeAppState = appState
    }

    // MARK: - Runtime Lifecycle & Library Binding

    private func ensureRuntime() -> TroveIngestRuntimeHandle? {
        if let runtime { return runtime }
        let stateDir = TrovePaths.stateRoot().path
        let created = TroveIngestRuntimeHandle(stateDir: stateDir) { [weak self] event in
            DispatchQueue.main.async {
                self?.handleRuntimeEvent(event)
            }
        }
        if let created {
            _ = created.setSemanticBridge(makeSemanticBridgeHandler())
        }
        self.runtime = created
        return created
    }

    private func resolvedDefaultFolderId(
        forLibraryPath path: String,
        folders: [FlatFolderItem]?
    ) -> String? {
        guard !path.isEmpty else { return nil }
        let key = TrovePaths.libraryKey(for: URL(fileURLWithPath: path))
        guard let savedFolder = defaultFolderIdByLibraryKey[key], !savedFolder.isEmpty else {
            return nil
        }
        if let folders, !folders.isEmpty {
            return folders.contains(where: { $0.id == savedFolder }) ? savedFolder : nil
        }
        return savedFolder
    }

    private func activeLibraryKey(for pathOverride: String? = nil) -> String? {
        let path: String = {
            if let p = pathOverride, !p.isEmpty { return p }
            if let activePath = activeBridgeAppState?.libraryPath, !activePath.isEmpty {
                return activePath
            }
            return boundLibraryPath
        }()
        guard !path.isEmpty else { return nil }
        return TrovePaths.libraryKey(for: URL(fileURLWithPath: path))
    }

    /// Loads per-library watch rules for `libraryPath`, safely migrating any legacy v0.9.0
    /// unscoped global `watch-rules.json` rules once onto the first bound library so switching
    /// libraries never leaks rules across libraries.
    private func reloadWatchStateForLibrary(path libraryPath: String) {
        guard let key = activeLibraryKey(for: libraryPath) else {
            watchEnabled = false
            watchRules = []
            return
        }

        var didMigrateLegacy = false
        if !legacyUnscopedWatchRules.isEmpty {
            var existing = watchRulesByLibraryKey[key] ?? []
            var seenIds = Set(existing.map(\.id))
            var seenDirs = Set(existing.map {
                ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: $0.dir))
            })
            for rule in legacyUnscopedWatchRules {
                let canonDir = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: rule.dir))
                if seenIds.insert(rule.id).inserted && seenDirs.insert(canonDir).inserted {
                    existing.append(rule)
                }
            }
            watchRulesByLibraryKey[key] = existing
            if watchEnabledByLibraryKey[key] == nil {
                watchEnabledByLibraryKey[key] = legacyGlobalWatchEnabled
            }
            legacyUnscopedWatchRules.removeAll()
            legacyGlobalWatchEnabled = false
            hasMigratedLegacyGlobalWatch = true
            didMigrateLegacy = true
        } else if !hasMigratedLegacyGlobalWatch && legacyGlobalWatchEnabled {
            if watchEnabledByLibraryKey[key] == nil {
                watchEnabledByLibraryKey[key] = true
            }
            legacyGlobalWatchEnabled = false
            hasMigratedLegacyGlobalWatch = true
            didMigrateLegacy = true
        }

        watchRules = watchRulesByLibraryKey[key] ?? []
        watchEnabled = watchEnabledByLibraryKey[key] ?? false
        if didMigrateLegacy {
            saveWatchRules()
        }
    }

    private func commitCurrentLibraryWatchState() {
        if let key = activeLibraryKey() {
            if watchRules.isEmpty {
                watchRulesByLibraryKey.removeValue(forKey: key)
            } else {
                watchRulesByLibraryKey[key] = watchRules
            }
            watchEnabledByLibraryKey[key] = watchEnabled
        } else {
            legacyUnscopedWatchRules = watchRules
            legacyGlobalWatchEnabled = watchEnabled
        }
    }

    private func allPersistedWatchRuleRecords() -> [PersistedWatchRuleRecord] {
        var out: [PersistedWatchRuleRecord] = []
        for key in watchRulesByLibraryKey.keys.sorted() {
            guard let rules = watchRulesByLibraryKey[key] else { continue }
            for r in rules {
                out.append(PersistedWatchRuleRecord(rule: r, libraryId: key))
            }
        }
        for r in legacyUnscopedWatchRules {
            out.append(PersistedWatchRuleRecord(rule: r, libraryId: nil))
        }
        return out
    }

    /// Rebinds the single shared `127.0.0.1:8770` HTTP runtime and MCP semantic bridge
    /// to whichever window is currently focused, without restarting the listening TCP socket.
    /// Also reloads the active library's `defaultFolderId` and per-library watch rules, then syncs
    /// to Rust so browser captures and FSEvents watchers never target another window's library.
    func rebindActiveWindow(appState active: AppState) {
        guard isPrimaryHTTPPortOwner else { return }
        let lib = active.libHandle
        let nextPath = active.libraryPath
        let nextDefaultFolder = resolvedDefaultFolderId(forLibraryPath: nextPath, folders: active.flatFolders)
        let libraryChanged = (boundLib !== lib) || (boundLibraryPath != nextPath)
        let folderChanged = (defaultFolderId != nextDefaultFolder)

        activeBridgeAppState = active
        boundLib = lib
        boundLibraryPath = nextPath
        if libraryChanged {
            reloadWatchStateForLibrary(path: nextPath)
        }
        if folderChanged {
            defaultFolderId = nextDefaultFolder
        }

        guard let rt = runtime else { return }
        if libraryChanged {
            let jdir = active.journalDir
            _ = rt.bindLibrary(lib, journalDir: lib != nil ? jdir : nil)
            _ = rt.setSemanticBridge(makeSemanticBridgeHandler())
        }
        if libraryChanged || folderChanged {
            syncWatchAndCollectConfigToRust()
        } else {
            refreshStatusFromRuntime()
        }
    }

    func bindLibrary(_ handle: TroveLibraryHandle?, libraryPath: String) {
        boundLib = handle
        boundLibraryPath = libraryPath
        defaultFolderId = resolvedDefaultFolderId(forLibraryPath: libraryPath, folders: appState?.flatFolders)
        reloadWatchStateForLibrary(path: libraryPath)

        // Secondary windows never spin up a duplicate HTTP loopback server or competing FSEventStream.
        guard isPrimaryHTTPPortOwner else { return }

        guard let rt = ensureRuntime() else {
            lastErrorMessage = "无法初始化采集运行时"
            return
        }
        if activeBridgeAppState == nil {
            activeBridgeAppState = appState
        }
        let jdir = appState?.journalDir ?? TrovePaths.journalDir().path
        _ = rt.bindLibrary(handle, journalDir: handle != nil ? jdir : nil)
        _ = rt.setSemanticBridge(makeSemanticBridgeHandler())
        syncWatchAndCollectConfigToRust()

        if shouldAutoStartHTTP && httpEnabled && !serverState.isRunning {
            startIfNeeded()
        } else {
            refreshStatusFromRuntime()
        }
    }

    func startIfNeeded() {
        guard isPrimaryHTTPPortOwner else { return }
        guard httpEnabled else {
            stopHTTPServer()
            return
        }
        if serverState.isRunning {
            refreshStatusFromRuntime()
            return
        }
        let effectiveToken = tokenRequired ? ensuredAuthToken() : nil
        _ = startHTTPServer(
            preferredPort: preferredPort,
            fallbackSpan: fallbackSpan,
            authToken: effectiveToken
        )
    }

    @discardableResult
    func startHTTPServer(
        preferredPort: UInt16,
        fallbackSpan: UInt16 = 9,
        authToken: String? = nil
    ) -> Bool {
        guard let rt = ensureRuntime() else {
            serverState = .failed("采集运行时未就绪")
            lastErrorMessage = "采集运行时未就绪"
            return false
        }
        _ = rt.setSemanticBridge(makeSemanticBridgeHandler())
        let ok = rt.startHTTP(
            preferredPort: preferredPort,
            fallbackSpan: fallbackSpan,
            authToken: authToken
        )
        refreshStatusFromRuntime()
        if !ok && !serverState.isRunning {
            let err = lastErrorMessage ?? "无法启动本地采集服务（端口 \(preferredPort) 被占用）"
            serverState = .failed(err)
            lastErrorMessage = err
        }
        return ok
    }

    func stopHTTPServer() {
        runtime?.stopHTTP()
        activePort = 0
        isFallbackPort = false
        serverState = .stopped
    }

    func restartHTTPServer() {
        stopHTTPServer()
        if httpEnabled {
            startIfNeeded()
        }
    }

    func shutdown() {
        for pending in pendingRefreshes.values { pending.work?.cancel() }
        pendingRefreshes.removeAll()
        if let rt = runtime {
            _ = rt.setSemanticBridge(nil)
            rt.close()
            runtime = nil
        }
        activeBridgeAppState = nil
        boundLib = nil
        activePort = 0
        isFallbackPort = false
        isInPlaceWatching = false
        inPlaceWatchedRoot = nil
        isScanningWatch = false
        TroveBackgroundScheduler.shared.finishTask(id: "ingest.watch.scan")
        serverState = .stopped
    }

    // MARK: - Local MCP Semantic Bridge (`POST /api/ai/semantic-search`)

    private func makeSemanticBridgeHandler() -> @Sendable (String) -> String? {
        return { [weak self] requestJSON in
            guard let self else {
                return Self.encodeSemanticBridgeError(code: "no_library", message: "Trove 采集服务已关闭")
            }
            guard let reqData = requestJSON.data(using: .utf8),
                  let reqObj = (try? JSONSerialization.jsonObject(with: reqData)) as? [String: Any]
            else {
                return Self.encodeSemanticBridgeError(code: "search_failed", message: "无效的语义搜索请求 JSON")
            }

            #if TROVE_VERIFY
            if let overrideFn = self.semanticBridgeOverrideSnapshot(),
               let overrideResp = overrideFn(reqObj),
               let encoded = try? JSONSerialization.data(withJSONObject: overrideResp),
               let str = String(data: encoded, encoding: .utf8)
            {
                return str
            }
            #endif

            let query = (reqObj["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let negQuery = ((reqObj["negativeQuery"] as? String) ?? (reqObj["negative_query"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let limit = max(1, min(200, (reqObj["limit"] as? NSNumber)?.intValue ?? 20))

            if query.isEmpty {
                return Self.encodeSemanticBridgeError(code: "search_failed", message: "语义搜索 query 不能为空")
            }
            if Thread.isMainThread {
                return Self.encodeSemanticBridgeError(code: "search_failed", message: "semantic bridge must run off MainActor")
            }

            final class BridgeResultBox: @unchecked Sendable {
                var json: String? = nil
            }
            let box = BridgeResultBox()
            let sem = DispatchSemaphore(value: 0)

            Task { @MainActor [weak self] in
                defer { sem.signal() }
                guard let self else {
                    box.json = Self.encodeSemanticBridgeError(code: "no_library", message: "Trove 采集服务已关闭")
                    return
                }
                guard let targetState = self.activeBridgeAppState ?? self.appState else {
                    box.json = Self.encodeSemanticBridgeError(code: "no_library", message: "当前没有活跃的资源库窗口")
                    return
                }
                guard targetState.libHandle != nil else {
                    box.json = Self.encodeSemanticBridgeError(code: "no_library", message: "当前窗口尚未打开资源库")
                    return
                }
                let rawPayload = await targetState.semanticEngine.searchBridgePayload(
                    query: query,
                    negativeQuery: negQuery,
                    limit: limit,
                    appState: targetState
                )
                let normalized = Self.normalizeSemanticBridgePayload(rawPayload, appState: targetState)
                if let data = try? JSONSerialization.data(withJSONObject: normalized),
                   let str = String(data: data, encoding: .utf8)
                {
                    box.json = str
                }
            }

            if sem.wait(timeout: .now() + 15.0) == .timedOut {
                return Self.encodeSemanticBridgeError(code: "search_failed", message: "语义检索超时")
            }
            return box.json ?? Self.encodeSemanticBridgeError(code: "search_failed", message: "语义检索未返回有效结果")
        }
    }

    @MainActor
    private static func normalizeSemanticBridgePayload(
        _ payload: [String: Any],
        appState: AppState
    ) -> [String: Any] {
        let ok = (payload["ok"] as? Bool) ?? false
        let indexedCount = (payload["indexedCount"] as? NSNumber)?.intValue ?? appState.semanticEngine.indexedCount
        let modelReady = (payload["modelReady"] as? Bool) ?? appState.aiModels.isSemanticReady

        if ok {
            let items = (payload["items"] as? [[String: Any]]) ?? []
            return [
                "ok": true,
                "items": items,
                "model": appState.semanticEngine.modelId,
                "indexedCount": indexedCount,
            ]
        }

        let rawReason = ((payload["code"] as? String) ?? (payload["reason"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let code: String
        if !rawReason.isEmpty {
            code = rawReason
        } else if appState.libHandle == nil {
            code = "no_library"
        } else if !modelReady {
            code = "model_not_installed"
        } else if indexedCount == 0 {
            code = "index_empty"
        } else {
            code = "search_failed"
        }
        let message = (payload["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? "本地语义搜索暂不可用"
        return [
            "ok": false,
            "code": code,
            "message": message,
            "indexedCount": indexedCount,
        ]
    }

    private nonisolated static func encodeSemanticBridgeError(code: String, message: String) -> String? {
        let obj: [String: Any] = [
            "ok": false,
            "code": code,
            "message": message,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func statusSnapshot() -> [String: Any]? {
        runtime?.statusDict()
    }

    func refreshStatusFromRuntime() {
        guard let status = runtime?.statusDict() else {
            if runtime == nil {
                activePort = 0
                isFallbackPort = false
                serverState = .stopped
            }
            return
        }
        applyStatusDict(status)
    }

    private func applyStatusDict(_ status: [String: Any]) {
        if let http = status["http"] as? [String: Any] {
            let running = (http["running"] as? Bool) ?? false
            let port = UInt16((http["port"] as? NSNumber)?.intValue ?? 0)
            let fallbackUsed = (http["fallbackUsed"] as? Bool) ?? false
            let httpErr = (http["lastError"] as? String).flatMap { $0.isEmpty ? nil : $0 }

            if running && port > 0 {
                let nextState: IngestServerState = .running(port: port, isFallback: fallbackUsed)
                if activePort != port { activePort = port }
                if isFallbackPort != fallbackUsed { isFallbackPort = fallbackUsed }
                if serverState != nextState { serverState = nextState }
                if httpErr == nil, lastErrorMessage != nil {
                    lastErrorMessage = nil
                }
            } else if let httpErr {
                let nextState: IngestServerState = .failed(httpErr)
                if activePort != 0 { activePort = 0 }
                if isFallbackPort { isFallbackPort = false }
                if serverState != nextState { serverState = nextState }
                if lastErrorMessage != httpErr { lastErrorMessage = httpErr }
            } else {
                if activePort != 0 { activePort = 0 }
                if isFallbackPort { isFallbackPort = false }
                if serverState != .stopped { serverState = .stopped }
                clearPairingPIN()
            }
        }

        if let pairing = status["pairing"] as? [String: Any] {
            applyPairingStatusDict(pairing, notifyExternal: false)
        }

        if let watch = status["watch"] as? [String: Any] {
            if let watchErr = (watch["lastError"] as? String), !watchErr.isEmpty, lastErrorMessage != watchErr {
                lastErrorMessage = watchErr
            }
            let nextWatching = (watch["inplaceWatching"] as? Bool)
                ?? (watch["inplace_watching"] as? Bool)
                ?? false
            if isInPlaceWatching != nextWatching {
                isInPlaceWatching = nextWatching
            }
            let rawRoot = (watch["inplaceRoot"] as? String)
                ?? (watch["inplace_root"] as? String)
            let nextRoot = rawRoot.flatMap { $0.isEmpty ? nil : $0 }
            if inPlaceWatchedRoot != nextRoot {
                inPlaceWatchedRoot = nextRoot
            }
        } else {
            if isInPlaceWatching { isInPlaceWatching = false }
            if inPlaceWatchedRoot != nil { inPlaceWatchedRoot = nil }
        }

        if let recentArr = status["recentImports"] as? [[String: Any]], !recentArr.isEmpty {
            mergeRecentImports(from: recentArr, fromStatusSnapshot: true)
        }
    }

    // MARK: - HTTP Capture Configuration

    func setHTTPEnabled(_ enabled: Bool) {
        guard httpEnabled != enabled || (enabled && !serverState.isRunning) else { return }
        httpEnabled = enabled
        saveIngestConfig()
        if enabled {
            startIfNeeded()
        } else {
            stopHTTPServer()
        }
    }

    func setPreferredPort(_ port: UInt16) {
        let clamped = max(1024, min(65535, port))
        let portChanged = (preferredPort != clamped)
        guard portChanged || (httpEnabled && !serverState.isRunning) else { return }
        if portChanged {
            preferredPort = clamped
            saveIngestConfig()
        }
        guard isPrimaryHTTPPortOwner else { return }
        if httpEnabled {
            if serverState.isRunning {
                restartHTTPServer()
            } else {
                lastErrorMessage = nil
                startIfNeeded()
            }
        }
    }

    func setTokenRequired(_ required: Bool) {
        tokenRequired = required
        if required && authToken.isEmpty {
            authToken = Self.generateCryptographicTokenHex(byteCount: 32)
            saveAuthTokenSecurely(authToken)
        }
        if !required {
            clearPairingPIN()
        }
        saveIngestConfig()
        _ = runtime?.setHTTPToken(required ? authToken : nil)
        refreshStatusFromRuntime()
    }

    func regenerateAuthToken() {
        let next = Self.generateCryptographicTokenHex(byteCount: 32)
        authToken = next
        saveAuthTokenSecurely(next)
        if tokenRequired {
            _ = runtime?.setHTTPToken(next)
            refreshStatusFromRuntime()
        }
        appState?.showToast("已重新生成采集配对 Token")
    }

    func copyAuthTokenToPasteboard() {
        let tok = tokenRequired ? ensuredAuthToken() : authToken
        guard !tok.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(tok, forType: .string)
        appState?.showToast("已复制配对 Token")
    }

    func setDefaultFolderId(_ folderId: String?) {
        let clean = folderId.flatMap { $0.isEmpty ? nil : $0 }
        defaultFolderId = clean
        let activeLibPath: String = {
            if let activePath = activeBridgeAppState?.libraryPath, !activePath.isEmpty {
                return activePath
            }
            return boundLibraryPath
        }()
        if !activeLibPath.isEmpty {
            let key = TrovePaths.libraryKey(for: URL(fileURLWithPath: activeLibPath))
            if let clean {
                defaultFolderIdByLibraryKey[key] = clean
            } else {
                defaultFolderIdByLibraryKey.removeValue(forKey: key)
            }
        }
        saveIngestConfig()
        syncWatchAndCollectConfigToRust()
    }

    func setDefaultTags(_ tags: [String]) {
        var seen = Set<String>()
        let cleaned = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        defaultTags = cleaned
        saveIngestConfig()
        syncWatchAndCollectConfigToRust()
    }

    func testConnection() async -> IngestHealthResult {
        isTestingConnection = true
        defer { isTestingConnection = false }

        let targetPort = activePort > 0 ? activePort : preferredPort
        guard targetPort > 0 else {
            let res = IngestHealthResult(
                ok: false,
                port: 0,
                latencyMs: 0,
                engine: "",
                libraryName: nil,
                errorMessage: "采集服务未启动"
            )
            lastHealthResult = res
            return res
        }

        guard let url = URL(string: "http://127.0.0.1:\(targetPort)/api/health") else {
            let res = IngestHealthResult(
                ok: false,
                port: targetPort,
                latencyMs: 0,
                engine: "",
                libraryName: nil,
                errorMessage: "无效的本地端口"
            )
            lastHealthResult = res
            return res
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3.0
        cfg.timeoutIntervalForResource = 3.0
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if tokenRequired && !authToken.isEmpty {
            req.setValue(authToken, forHTTPHeaderField: "X-Trove-Token")
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        do {
            let (data, resp) = try await session.data(for: req)
            let latencyMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            let statusCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let payload = (dict?["data"] as? [String: Any]) ?? dict
            let engine = (payload?["engine"] as? String)
                ?? (dict?["engine"] as? String)
                ?? ""
            let libName = (payload?["libraryName"] as? String)
                ?? (payload?["library"] as? String)
                ?? ((payload?["library"] as? [String: Any])?["name"] as? String)
                ?? (dict?["libraryName"] as? String)
                ?? (dict?["library"] as? String)
                ?? ((dict?["library"] as? [String: Any])?["name"] as? String)
            let serverTokenRequired = (payload?["tokenRequired"] as? Bool)
                ?? (dict?["tokenRequired"] as? Bool)
                ?? tokenRequired
            let serverAuthenticated = (payload?["authenticated"] as? Bool)
                ?? (dict?["authenticated"] as? Bool)

            let httpOk = (200...299).contains(statusCode)
            let authFailed = (statusCode == 401) || (serverTokenRequired && serverAuthenticated == false)
            let ok = httpOk && !authFailed
            let errorMessage: String? = {
                if ok { return nil }
                if authFailed {
                    return "配对码校验失败（X-Trove-Token 不匹配）"
                }
                return "HTTP \(statusCode)"
            }()
            let res = IngestHealthResult(
                ok: ok,
                port: targetPort,
                latencyMs: latencyMs,
                engine: engine,
                libraryName: libName,
                errorMessage: errorMessage
            )
            lastHealthResult = res
            return res
        } catch {
            let latencyMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            let res = IngestHealthResult(
                ok: false,
                port: targetPort,
                latencyMs: latencyMs,
                engine: "",
                libraryName: nil,
                errorMessage: error.localizedDescription
            )
            lastHealthResult = res
            return res
        }
    }

    // MARK: - Remote URL Direct Collection (Clipboard P4)

    func collectRemoteURL(
        _ urlString: String,
        targetFolderId: String? = nil,
        tags: [String]? = nil,
        inPlaceDestDir: String? = nil
    ) async -> [String: Any]? {
        guard let rt = ensureRuntime() else { return nil }
        if boundLib == nil, let lib = appState?.libHandle {
            let jdir = appState?.journalDir ?? TrovePaths.journalDir().path
            _ = rt.bindLibrary(lib, journalDir: jdir)
            boundLib = lib
        }
        var req: [String: Any] = [
            "items": [["url": urlString]],
        ]
        if let fid = targetFolderId ?? defaultFolderId, !fid.isEmpty {
            req["folderId"] = fid
        }
        let effTags = tags ?? defaultTags
        if !effTags.isEmpty {
            req["tags"] = effTags
        }
        if let dest = inPlaceDestDir, !dest.isEmpty {
            req["inPlaceDestDir"] = dest
        }
        appState?.libraryWatcher?.markSelfWrite()
        let result = await Task.detached(priority: .userInitiated) {
            rt.collect(request: req)
        }.value
        appState?.libraryWatcher?.markSelfWrite()
        return result
    }

    // MARK: - Watch Folder Management & Anti-Loop Validation

    func setWatchEnabled(_ enabled: Bool) {
        watchEnabled = enabled
        commitCurrentLibraryWatchState()
        saveWatchRules()
        syncWatchAndCollectConfigToRust()
    }

    func validateWatchFolderPath(
        _ rawPath: String,
        currentLibraryPath: String? = nil
    ) -> Result<String, WatchRuleValidationError> {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.emptyPath) }

        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              isDir.boolValue
        else {
            return .failure(.notDirectory)
        }

        // Check anti-loop self/inside/ancestor library guards BEFORE package check,
        // because macOS treats `.library` / `.trovelib` bundles as file packages.
        let candCanon = ImportPipelineController.canonicalNormalizedPath(url)
        let effectiveLibPath = currentLibraryPath ?? (boundLibraryPath.isEmpty ? (appState?.libraryPath ?? "") : boundLibraryPath)
        if !effectiveLibPath.isEmpty {
            let libCanon = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: effectiveLibPath))
            if candCanon == libCanon || candCanon.hasPrefix(libCanon + "/") {
                return .failure(.insideCurrentLibrary)
            }
            if libCanon.hasPrefix(candCanon + "/") {
                return .failure(.containsCurrentLibrary)
            }
        }

        guard !ImportPipelineController.isPackageDirectory(url) else {
            return .failure(.notDirectory)
        }

        let alreadyExists = watchRules.contains { existing in
            ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: existing.dir)) == candCanon
        }
        if alreadyExists {
            return .failure(.duplicatePath)
        }

        return .success(url.path)
    }

    @discardableResult
    func addWatchRule(
        dir: String,
        mode: WatchImportMode = .copy,
        folderId: String? = nil,
        preserveSubdirs: Bool = true,
        autoTags: [String] = [],
        importExisting: Bool = false,
        autoEnableIfDisabled: Bool = false
    ) -> Result<WatchFolderRule, WatchRuleValidationError> {
        switch validateWatchFolderPath(dir) {
        case .failure(let err):
            return .failure(err)
        case .success(let normalizedPath):
            let rule = WatchFolderRule(
                dir: normalizedPath,
                enabled: true,
                mode: mode,
                folderId: folderId.flatMap { $0.isEmpty ? nil : $0 },
                preserveSubdirs: preserveSubdirs,
                autoTags: autoTags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
                importExisting: importExisting
            )
            watchRules.append(rule)
            if autoEnableIfDisabled && !watchEnabled {
                watchEnabled = true
            }
            commitCurrentLibraryWatchState()
            saveWatchRules()
            syncWatchAndCollectConfigToRust()
            return .success(rule)
        }
    }

    func updateWatchRule(_ updated: WatchFolderRule) {
        guard let idx = watchRules.firstIndex(where: { $0.id == updated.id }) else { return }
        watchRules[idx] = updated
        commitCurrentLibraryWatchState()
        saveWatchRules()
        syncWatchAndCollectConfigToRust()
    }

    func removeWatchRule(id: String) {
        watchRules.removeAll { $0.id == id }
        commitCurrentLibraryWatchState()
        saveWatchRules()
        syncWatchAndCollectConfigToRust()
    }

    @discardableResult
    func configureWatchRules(enabled: Bool, rules: [WatchFolderRule]) -> [String: Any]? {
        watchEnabled = enabled
        watchRules = rules
        commitCurrentLibraryWatchState()
        saveWatchRules()
        return syncWatchAndCollectConfigToRust()
    }

    @discardableResult
    func scanWatchFoldersNow() -> Bool {
        guard let rt = runtime else { return false }
        isScanningWatch = true
        TroveBackgroundScheduler.shared.registerTask(
            id: "ingest.watch.scan",
            kind: .importAssets,
            title: TroveL10n.t("task.watch_scan", fallback: "扫描监听文件夹"),
            detail: TroveL10n.t("task.watch_scan.detail", fallback: "自动导入新增素材"),
            total: 0,
            canCancel: false
        )
        let ok = rt.watchScanNow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.isScanningWatch = false
            TroveBackgroundScheduler.shared.finishTask(id: "ingest.watch.scan")
            self?.refreshStatusFromRuntime()
        }
        return ok
    }

    func promptAddWatchFolderPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.message = "选择要自动监控并导入新素材的文件夹"
        panel.prompt = "添加监控"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let wasWatchDisabled = !watchEnabled
        switch addWatchRule(dir: url.path, autoEnableIfDisabled: true) {
        case .success(let rule):
            let targetToastState = activeBridgeAppState ?? appState
            if wasWatchDisabled {
                targetToastState?.showToast("已添加监控目录「\(rule.displayName)」并自动启用目录监控")
            } else {
                targetToastState?.showToast("已添加监控目录「\(rule.displayName)」")
            }
        case .failure(let err):
            let msg = err.localizedDescription
            lastErrorMessage = msg
            (activeBridgeAppState ?? appState)?.showToast(msg)
        }
    }

    @discardableResult
    private func syncWatchAndCollectConfigToRust() -> [String: Any]? {
        guard let rt = runtime else { return nil }
        let allRecords = allPersistedWatchRuleRecords()
        var rulesPayload: [[String: Any]] = []
        rulesPayload.reserveCapacity(allRecords.count)
        for r in allRecords {
            var obj: [String: Any] = [
                "id": r.id,
                "dir": r.dir,
                "enabled": r.enabled,
                "mode": r.mode.rawValue,
                "preserveSubdirs": r.preserveSubdirs,
                "autoTags": r.autoTags,
                "importExisting": r.importExisting,
            ]
            if let fid = r.folderId, !fid.isEmpty {
                obj["folderId"] = fid
            }
            if let libId = r.libraryId, !libId.isEmpty {
                obj["libraryId"] = libId
            }
            rulesPayload.append(obj)
        }
        var cfg: [String: Any] = [
            "enabled": watchEnabled,
            "enabledByLibraryKey": watchEnabledByLibraryKey,
            "rules": rulesPayload,
        ]
        if let dfid = defaultFolderId, !dfid.isEmpty {
            cfg["collectDefaultFolderId"] = dfid
        }
        if !defaultTags.isEmpty {
            cfg["collectDefaultTags"] = defaultTags
        }
        let res = rt.configureWatch(config: cfg)
        if (res?["status"] as? String) == "error", let msg = res?["message"] as? String, !msg.isEmpty {
            lastErrorMessage = msg
        }
        refreshStatusFromRuntime()
        return res
    }

    // MARK: - Rust Event Handling (250ms Coalesced Incremental Refresh)

    private func handleRuntimeEvent(_ event: TroveIngestEvent) {
        guard let kind = event.kind else { return }
        let dict = event.decodedPayloadDict() ?? [:]

        switch kind {
        case .httpStatus:
            refreshStatusFromRuntime()

        case .watchError:
            let msg = (dict["message"] as? String)
                ?? (dict["error"] as? String)
                ?? "监控目录发生错误"
            lastErrorMessage = msg
            appState?.showToast(msg)

        case .httpCollect, .watchImport, .libraryChanged:
            let source: String = {
                if let s = dict["source"] as? String, !s.isEmpty { return s }
                switch kind {
                case .httpCollect: return "browser"
                case .watchImport: return "watch"
                default: return "ingest"
                }
            }()

            let importedCount = (dict["imported"] as? NSNumber)?.intValue
                ?? (dict["added"] as? NSNumber)?.intValue
                ?? ((dict["ids"] as? [Any])?.count ?? 0)
            let changedCount = importedCount
                + ((dict["updated"] as? NSNumber)?.intValue ?? 0)
                + ((dict["moved"] as? NSNumber)?.intValue ?? 0)
                + ((dict["missing"] as? NSNumber)?.intValue ?? 0)

            recordRecentFromEventPayload(dict, defaultSource: source)
            if importedCount > 0 {
                sessionIngestedCount += importedCount
                lastIngestPulseAt = Date()
            } else if kind == .httpCollect || kind == .watchImport || (source == "inplace_watch" && changedCount > 0) {
                lastIngestPulseAt = Date()
            }

            if (activeBridgeAppState ?? appState)?.libraryKind == .eagleLegacy {
                (activeBridgeAppState ?? appState)?.libraryWatcher?.markSelfWrite()
            }
            let eventIds = Self.extractItemIds(from: dict)
            scheduleCoalescedLibraryRefresh(
                importedDelta: max(0, importedCount),
                importedIds: eventIds,
                source: source
            )

        case .importProgress, .importFinished:
            break

        case .pairingPinIssued:
            applyPairingStatusDict(dict, notifyExternal: true)
        }
    }

    // MARK: - 6-Digit Pairing PIN Lifecycle (Cross-Worker Contract F)

    static let pairingPinIssuedNotification = Notification.Name("trove.pairingPinIssued")

    static func formatPairingPIN(_ pin: String) -> String {
        let digits = pin.filter(\.isNumber)
        guard digits.count == 6 else { return pin }
        return "\(digits.prefix(3)) \(digits.suffix(3))"
    }

    func syncActivePairingPINFromRuntime() {
        guard let snap = statusSnapshot() else { return }
        let root = (snap["data"] as? [String: Any]) ?? snap
        guard let pairing = root["pairing"] as? [String: Any] else { return }
        applyPairingStatusDict(pairing, notifyExternal: false)
    }

    func clearPairingPIN() {
        pairingPINTimerTask?.cancel()
        pairingPINTimerTask = nil
        if activePairingPIN != nil { activePairingPIN = nil }
        if pairingPINSecondsRemaining != 0 { pairingPINSecondsRemaining = 0 }
        if pairingPINClient != nil { pairingPINClient = nil }
    }

    func applyPairingStatusDict(_ dict: [String: Any], notifyExternal: Bool) {
        let explicitlyInactive = (dict["active"] as? Bool) == false
        guard !explicitlyInactive,
              let rawPin = dict["pin"] as? String
        else {
            if explicitlyInactive {
                clearPairingPIN()
            }
            return
        }
        let pin = rawPin.filter(\.isNumber)
        guard pin.count == 6 else { return }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let expiresAtMs = (dict["expiresAtMs"] as? NSNumber)?.int64Value ?? 0
        let remaining: Int = {
            if expiresAtMs > nowMs {
                return max(1, Int((expiresAtMs - nowMs) / 1000))
            }
            let ttl = (dict["ttlSeconds"] as? NSNumber)?.intValue
                ?? (dict["ttl_seconds"] as? NSNumber)?.intValue
                ?? 120
            return max(1, ttl)
        }()
        let client = (dict["client"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        activePairingPIN = pin
        pairingPINSecondsRemaining = remaining
        pairingPINClient = client
        startPairingPINCountdown()

        if notifyExternal {
            let formattedPin = Self.formatPairingPIN(pin)
            NotificationCenter.default.post(
                name: Self.pairingPinIssuedNotification,
                object: nil,
                userInfo: [
                    "pin": formattedPin,
                    "rawPin": pin,
                    "ttlSeconds": remaining,
                    "client": client ?? "",
                ]
            )
        }
    }

    private func startPairingPINCountdown() {
        pairingPINTimerTask?.cancel()
        pairingPINTimerTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled && self.pairingPINSecondsRemaining > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                self.pairingPINSecondsRemaining = max(0, self.pairingPINSecondsRemaining - 1)
            }
            if let self, !Task.isCancelled && self.pairingPINSecondsRemaining == 0 {
                self.activePairingPIN = nil
                self.pairingPINClient = nil
            }
        }
    }

    private static func extractItemIds(from dict: [String: Any]) -> [String] {
        var ids: [String] = []
        var seen = Set<String>()
        func append(_ id: String?) {
            guard let id, !id.isEmpty, seen.insert(id).inserted else { return }
            ids.append(id)
        }
        if let arr = dict["ids"] as? [String] {
            for id in arr { append(id) }
        }
        if let items = dict["items"] as? [[String: Any]] {
            for obj in items { append(obj["id"] as? String) }
        }
        append(dict["id"] as? String)
        return ids
    }

    private func scheduleCoalescedLibraryRefresh(importedDelta: Int, importedIds: [String], source: String) {
        guard let st = activeBridgeAppState ?? appState, let lib = st.libHandle else { return }
        let key = "\(st.windowSessionId).\(st.workbench.libraryID).\(source)"
        var pending = pendingRefreshes[key] ?? PendingRefresh()
        pending.count += importedDelta
        pending.ids.append(contentsOf: importedIds)
        pending.work?.cancel()

        let work = DispatchWorkItem { [weak self, weak st, weak lib] in
            guard let self, let batch = self.pendingRefreshes.removeValue(forKey: key),
                  let st, let lib, lib === st.libHandle else { return }
            self.refreshStatusFromRuntime()
            Task { @MainActor in
                await st.applyIncrementalIngestRefresh(
                    lib: lib,
                    importedCount: batch.count,
                    source: source,
                    importedIds: batch.ids
                )
            }
        }
        pending.work = work
        pendingRefreshes[key] = pending
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func recordRecentFromEventPayload(_ dict: [String: Any], defaultSource: String) {
        let targetState = activeBridgeAppState ?? appState
        let originLibPath: String? = {
            if let explicit = (dict["libraryPath"] as? String), !explicit.isEmpty {
                return explicit
            }
            if let stPath = targetState?.libraryPath, !stPath.isEmpty {
                return stPath
            }
            return boundLibraryPath.isEmpty ? nil : boundLibraryPath
        }()
        if let arr = dict["recentImports"] as? [[String: Any]], !arr.isEmpty {
            mergeRecentImports(from: arr, libraryPath: originLibPath)
            return
        }
        if let items = dict["items"] as? [[String: Any]], !items.isEmpty {
            mergeRecentImports(from: items, defaultSource: defaultSource, libraryPath: originLibPath)
            return
        }
        let ids = (dict["ids"] as? [String]) ?? []
        let folderId = (dict["folderId"] as? String) ?? (dict["folder"] as? String)
        let folderName = folderId.flatMap { fid in
            targetState?.flatFolders.first(where: { $0.id == fid })?.name
        }
        let now = Date()
        if !ids.isEmpty {
            for iid in ids.reversed() {
                let name = resolveDisplayName(forItemId: iid) ?? iid
                insertRecentRecord(RecentIngestRecord(
                    id: iid,
                    itemId: iid,
                    name: name,
                    source: defaultSource,
                    folderId: folderId,
                    folderName: folderName,
                    timestamp: now
                ), libraryPath: originLibPath)
            }
        } else if let name = dict["name"] as? String, !name.isEmpty {
            let iid = dict["id"] as? String
            insertRecentRecord(RecentIngestRecord(
                id: iid ?? UUID().uuidString,
                itemId: iid,
                name: name,
                source: defaultSource,
                folderId: folderId,
                folderName: folderName,
                timestamp: now
            ), libraryPath: originLibPath)
        }
    }

    private func mergeRecentImports(
        from array: [[String: Any]],
        defaultSource: String = "browser",
        libraryPath: String? = nil,
        fromStatusSnapshot: Bool = false
    ) {
        let targetState = activeBridgeAppState ?? appState
        let fallbackLibPath: String? = {
            if let lp = libraryPath, !lp.isEmpty { return lp }
            if let stPath = targetState?.libraryPath, !stPath.isEmpty { return stPath }
            return boundLibraryPath.isEmpty ? nil : boundLibraryPath
        }()

        // Iterate oldest-to-newest if array is newest-first so newest stays at index 0.
        for obj in array.reversed() {
            let iid = (obj["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let timeMs = (obj["timeMs"] as? NSNumber)?.doubleValue
            let ts = timeMs.map { Date(timeIntervalSince1970: $0 > 1e11 ? $0 / 1000.0 : $0) } ?? Date()
            let source = (obj["source"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? defaultSource
            let rawName = (obj["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let recId = iid ?? "\(source)-\(rawName ?? "新素材")-\(Int(ts.timeIntervalSince1970 * 1000))"

            if fromStatusSnapshot {
                let alreadyTracked = recentIngests.contains { existing in
                    if let a = existing.itemId, let b = iid, !a.isEmpty, a == b {
                        return true
                    }
                    return existing.id == recId
                }
                if alreadyTracked {
                    continue
                }
            }

            let name = rawName
                ?? iid.flatMap { resolveDisplayName(forItemId: $0) }
                ?? "新素材"
            let folderId = (obj["folderId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let folderName = folderId.flatMap { fid in
                targetState?.flatFolders.first(where: { $0.id == fid })?.name
            }
            let recLibPath = (obj["libraryPath"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? fallbackLibPath
            let rec = RecentIngestRecord(
                id: recId,
                itemId: iid,
                name: name,
                source: source,
                folderId: folderId,
                folderName: folderName,
                timestamp: ts
            )
            insertRecentRecord(rec, libraryPath: recLibPath)
        }
    }

    private func insertRecentRecord(_ record: RecentIngestRecord, libraryPath: String? = nil) {
        var preservedLibPath = recentIngestLibraryPathByRecordId[record.id]
        recentIngests.removeAll { existing in
            let isDup: Bool
            if let a = existing.itemId, let b = record.itemId, !a.isEmpty, a == b {
                isDup = true
            } else {
                isDup = (existing.id == record.id)
            }
            if isDup, preservedLibPath == nil, let prevPath = recentIngestLibraryPathByRecordId[existing.id], !prevPath.isEmpty {
                preservedLibPath = prevPath
            }
            return isDup
        }
        recentIngests.insert(record, at: 0)
        if recentIngests.count > 20 {
            recentIngests = Array(recentIngests.prefix(20))
        }
        let effectivePath = (libraryPath?.isEmpty == false ? libraryPath : nil) ?? preservedLibPath
        if let effectivePath, !effectivePath.isEmpty {
            recentIngestLibraryPathByRecordId[record.id] = effectivePath
        }
        let validIds = Set(recentIngests.map(\.id))
        recentIngestLibraryPathByRecordId = recentIngestLibraryPathByRecordId.filter { validIds.contains($0.key) }
    }

    func libraryPath(forRecentIngest record: RecentIngestRecord) -> String? {
        let p = recentIngestLibraryPathByRecordId[record.id]
        return (p?.isEmpty == false) ? p : nil
    }

    func libraryDisplayName(forRecentIngest record: RecentIngestRecord) -> String? {
        guard let p = libraryPath(forRecentIngest: record) else { return nil }
        let name = URL(fileURLWithPath: p).deletingPathExtension().lastPathComponent
        return name.isEmpty ? URL(fileURLWithPath: p).lastPathComponent : name
    }

    func isRecentIngest(_ record: RecentIngestRecord, matchingLibraryPath currentPath: String) -> Bool {
        guard let recPath = libraryPath(forRecentIngest: record), !recPath.isEmpty else {
            return true
        }
        guard !currentPath.isEmpty else { return false }
        let recCanon = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: recPath))
        let curCanon = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: currentPath))
        return recCanon == curCanon
    }

    @discardableResult
    func revealRecentIngest(_ record: RecentIngestRecord, in targetAppState: AppState) -> Bool {
        guard let iid = record.itemId, !iid.isEmpty else { return false }
        if let recPath = libraryPath(forRecentIngest: record), !recPath.isEmpty {
            let recCanon = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: recPath))
            let curCanon = targetAppState.libraryPath.isEmpty
                ? ""
                : ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: targetAppState.libraryPath))
            if recCanon != curCanon {
                if let matchedSession = WorkspaceWindowManager.shared.sessions.values.first(where: { session in
                    !session.libraryPath.isEmpty
                        && ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: session.libraryPath)) == recCanon
                }) {
                    (matchedSession.wallView?.window ?? matchedSession.listView?.window)?.makeKeyAndOrderFront(nil)
                    matchedSession.revealAndSelectItem(itemId: iid)
                    return true
                }
                let recLibName = libraryDisplayName(forRecentIngest: record) ?? URL(fileURLWithPath: recPath).lastPathComponent
                targetAppState.showToast("该素材入库于「\(recLibName)」，与当前窗口资源库不一致，请先切换资源库")
                return false
            }
        }
        guard targetAppState.itemIndex(forItemId: iid) != nil else {
            targetAppState.showToast("未在当前资源库中找到该素材（可能已移出或位于其他资源库）")
            return false
        }
        targetAppState.revealAndSelectItem(itemId: iid)
        return true
    }

    private func resolveDisplayName(forItemId iid: String) -> String? {
        guard let st = activeBridgeAppState ?? appState,
              let lib = st.libHandle,
              let idx = st.itemIndex(forItemId: iid),
              let brief = lib.itemBrief(itemIdx: idx)
        else { return nil }
        return brief.name
    }

    // MARK: - Browser Extension Directory Discovery & Bundled Zip Extraction

    private static func bundledExtensionVersionStamp(zipURL: URL) -> String {
        let shortVer = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0"
        let buildVer = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0"
        let attrs = try? FileManager.default.attributesOfItem(atPath: zipURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(shortVer)-\(buildVer)-\(size)-\(Int64(mtime))"
    }

    private static func locateDevSourceExtensionDirectory() -> URL? {
        let fm = FileManager.default
        var searchBases: [URL] = [
            Bundle.main.bundleURL,
            URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true),
        ]
        if let execURL = Bundle.main.executableURL {
            searchBases.append(execURL.deletingLastPathComponent())
        }
        for base in searchBases {
            var cur = base.standardizedFileURL
            for _ in 0..<7 {
                let cand = cur.appendingPathComponent("extension", isDirectory: true)
                if fm.fileExists(atPath: cand.appendingPathComponent("manifest.json").path) {
                    return cand
                }
                let parent = cur.deletingLastPathComponent()
                if parent.path == cur.path { break }
                cur = parent
            }
        }
        return nil
    }

    /// Extracts bundled `Contents/Resources/TroveExtension.zip` via `/usr/bin/ditto -xk` into
    /// a stable version-stamped directory under `STATE_DIR/extension` so DMG/Applications users
    /// can load the unpacked extension in Chrome/Arc/Edge and receive automatic refreshes on upgrade.
    static func ensureExtractedBundledExtensionDirectory() -> URL? {
        guard let zipURL = Bundle.main.url(forResource: "TroveExtension", withExtension: "zip") else {
            return nil
        }
        let fm = FileManager.default
        let stateRoot = TrovePaths.stateRoot()
        let destDir = stateRoot.appendingPathComponent("extension", isDirectory: true)
        let stampFile = stateRoot.appendingPathComponent(".extension-version")
        let expectedStamp = bundledExtensionVersionStamp(zipURL: zipURL)

        if fm.fileExists(atPath: destDir.appendingPathComponent("manifest.json").path),
           let existingStamp = try? String(contentsOf: stampFile, encoding: .utf8)
               .trimmingCharacters(in: .whitespacesAndNewlines),
           existingStamp == expectedStamp
        {
            return destDir
        }

        do {
            try fm.createDirectory(at: stateRoot, withIntermediateDirectories: true)
            let stageDir = stateRoot.appendingPathComponent(".extension-stage-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: stageDir) }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            proc.arguments = ["-xk", zipURL.path, stageDir.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }

            let extractedRoot: URL? = {
                if fm.fileExists(atPath: stageDir.appendingPathComponent("manifest.json").path) {
                    return stageDir
                }
                let nestedExt = stageDir.appendingPathComponent("extension", isDirectory: true)
                if fm.fileExists(atPath: nestedExt.appendingPathComponent("manifest.json").path) {
                    return nestedExt
                }
                if let entries = try? fm.contentsOfDirectory(at: stageDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                    for entry in entries where entry.lastPathComponent != "__MACOSX" {
                        if fm.fileExists(atPath: entry.appendingPathComponent("manifest.json").path) {
                            return entry
                        }
                    }
                }
                return nil
            }()
            guard let sourceRoot = extractedRoot else { return nil }

            if fm.fileExists(atPath: destDir.path) {
                _ = try fm.replaceItemAt(destDir, withItemAt: sourceRoot, backupItemName: nil, options: [])
            } else {
                try fm.moveItem(at: sourceRoot, to: destDir)
            }
            try expectedStamp.write(to: stampFile, atomically: true, encoding: .utf8)
            return destDir
        } catch {
            fputs("[IngestManager] failed to extract TroveExtension.zip: \(error.localizedDescription)\n", stderr)
            if fm.fileExists(atPath: destDir.appendingPathComponent("manifest.json").path) {
                return destDir
            }
            return nil
        }
    }

    /// Lightweight side-effect-free availability check for SwiftUI rendering (never spawns subprocesses).
    static func hasBundledOrLocalExtension() -> Bool {
        let fm = FileManager.default
        if let resExt = Bundle.main.resourceURL?.appendingPathComponent("extension", isDirectory: true),
           fm.fileExists(atPath: resExt.appendingPathComponent("manifest.json").path)
        {
            return true
        }
        if Bundle.main.url(forResource: "TroveExtension", withExtension: "zip") != nil {
            return true
        }
        return locateDevSourceExtensionDirectory() != nil
    }

    static func locateExtensionDirectory() -> URL? {
        let fm = FileManager.default
        if let resExt = Bundle.main.resourceURL?.appendingPathComponent("extension", isDirectory: true),
           fm.fileExists(atPath: resExt.appendingPathComponent("manifest.json").path)
        {
            return resExt
        }
        if let extracted = ensureExtractedBundledExtensionDirectory() {
            return extracted
        }
        return locateDevSourceExtensionDirectory()
    }

    func revealExtensionDirectory() {
        if let dir = Self.locateExtensionDirectory() {
            NSWorkspace.shared.activateFileViewerSelecting([dir])
        } else {
            (activeBridgeAppState ?? appState)?.showToast(
                TroveL10n.t("ingest.pair.no_ext", fallback: "当前安装包未包含内置浏览器扩展，请重新安装或更新官方 Trove 安装包。")
            )
        }
    }

    static func locateRaycastExtensionDirectory() -> URL? {
        let fm = FileManager.default
        if let resDir = Bundle.main.resourceURL?.appendingPathComponent("raycast", isDirectory: true),
           fm.fileExists(atPath: resDir.appendingPathComponent("package.json").path)
        {
            return resDir
        }
        var searchBases: [URL] = [
            Bundle.main.bundleURL,
            URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true),
        ]
        if let execURL = Bundle.main.executableURL {
            searchBases.append(execURL.deletingLastPathComponent())
        }
        for base in searchBases {
            var cur = base.standardizedFileURL
            for _ in 0..<7 {
                let cand = cur.appendingPathComponent("integrations/raycast", isDirectory: true)
                if fm.fileExists(atPath: cand.appendingPathComponent("package.json").path) {
                    return cand
                }
                let parent = cur.deletingLastPathComponent()
                if parent.path == cur.path { break }
                cur = parent
            }
        }
        return nil
    }

    static func hasBundledOrLocalRaycastExtension() -> Bool {
        locateRaycastExtensionDirectory() != nil
    }

    func revealRaycastExtensionDirectory() {
        if let dir = Self.locateRaycastExtensionDirectory() {
            NSWorkspace.shared.activateFileViewerSelecting([dir])
        } else {
            (activeBridgeAppState ?? appState)?.showToast(
                TroveL10n.t("ingest.raycast.no_dir", fallback: "未在当前安装包旁找到 Raycast 扩展源码目录，可使用下方自动化 URL 路由接入。")
            )
        }
    }

    // MARK: - Persistence (`STATE_DIR` isolated: ingest-config.json, watch-rules.json, 0600 ingest-token.txt)

    private func loadPersistedState() {
        let decoder = JSONDecoder()

        if let data = try? Data(contentsOf: TrovePaths.ingestConfigFile()),
           let cfg = try? decoder.decode(PersistedIngestConfig.self, from: data)
        {
            self.httpEnabled = cfg.httpEnabled
            self.preferredPort = cfg.preferredPort >= 1024 ? cfg.preferredPort : 8770
            self.tokenRequired = cfg.tokenRequired
            self.defaultTags = cfg.defaultTags
            self.defaultFolderIdByLibraryKey = cfg.defaultFolderIdByLibraryKey
        }

        if let tokStr = try? String(contentsOf: TrovePaths.ingestTokenFile(), encoding: .utf8) {
            let trimmed = tokStr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                self.authToken = trimmed
            }
        }

        if let data = try? Data(contentsOf: TrovePaths.watchRulesFile()),
           let wf = try? decoder.decode(PersistedWatchRulesFile.self, from: data)
        {
            var scopedRules: [String: [WatchFolderRule]] = [:]
            var unscopedRules: [WatchFolderRule] = []
            for rec in wf.rules {
                let rule = rec.asWatchFolderRule
                if let libId = rec.libraryId, !libId.isEmpty {
                    scopedRules[libId, default: []].append(rule)
                } else {
                    unscopedRules.append(rule)
                }
            }
            if let byKey = wf.rulesByLibraryKey {
                for (rawKey, rules) in byKey {
                    let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !key.isEmpty else { continue }
                    var existing = scopedRules[key] ?? []
                    var seenIds = Set(existing.map(\.id))
                    for r in rules where seenIds.insert(r.id).inserted {
                        existing.append(r)
                    }
                    scopedRules[key] = existing
                }
            }
            self.watchRulesByLibraryKey = scopedRules
            self.watchEnabledByLibraryKey = wf.enabledByLibraryKey ?? [:]
            self.legacyUnscopedWatchRules = unscopedRules
            let hasPerLibraryData = !self.watchRulesByLibraryKey.isEmpty || !self.watchEnabledByLibraryKey.isEmpty
            self.hasMigratedLegacyGlobalWatch = hasPerLibraryData
            self.legacyGlobalWatchEnabled = hasPerLibraryData ? false : wf.enabled
            self.watchEnabled = self.legacyGlobalWatchEnabled
            self.watchRules = unscopedRules
        }
    }

    private func saveIngestConfig() {
        let cfg = PersistedIngestConfig(
            httpEnabled: httpEnabled,
            preferredPort: preferredPort,
            tokenRequired: tokenRequired,
            defaultTags: defaultTags,
            defaultFolderIdByLibraryKey: defaultFolderIdByLibraryKey
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(cfg) {
            try? data.write(to: TrovePaths.ingestConfigFile(), options: .atomic)
        }
    }

    private func saveWatchRules() {
        let doc = PersistedWatchRulesFile(
            enabled: watchEnabled,
            enabledByLibraryKey: watchEnabledByLibraryKey,
            collectDefaultFolderId: defaultFolderId,
            collectDefaultTags: defaultTags,
            rules: allPersistedWatchRuleRecords(),
            rulesByLibraryKey: nil
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(doc) {
            try? data.write(to: TrovePaths.watchRulesFile(), options: .atomic)
        }
    }

    private func ensuredAuthToken() -> String {
        if !authToken.isEmpty { return authToken }
        let generated = Self.generateCryptographicTokenHex(byteCount: 32)
        authToken = generated
        saveAuthTokenSecurely(generated)
        return generated
    }

    private func saveAuthTokenSecurely(_ token: String) {
        let url = TrovePaths.ingestTokenFile()
        let fm = FileManager.default
        do {
            if token.isEmpty {
                if fm.fileExists(atPath: url.path) {
                    try fm.removeItem(at: url)
                }
                return
            }
            let data = Data((token + "\n").utf8)
            let tmpURL = url.deletingLastPathComponent()
                .appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
            let created = fm.createFile(
                atPath: tmpURL.path,
                contents: data,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o600))]
            )
            if created {
                _ = chmod(tmpURL.path, 0o600)
                if fm.fileExists(atPath: url.path) {
                    _ = try fm.replaceItemAt(url, withItemAt: tmpURL)
                } else {
                    try fm.moveItem(at: tmpURL, to: url)
                }
                _ = chmod(url.path, 0o600)
            } else {
                try data.write(to: url, options: .atomic)
                _ = chmod(url.path, 0o600)
            }
        } catch {
            fputs("[IngestManager] failed to save token file: \(error.localizedDescription)\n", stderr)
        }
    }

    nonisolated static func generateCryptographicTokenHex(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: max(16, byteCount))
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in 0..<bytes.count {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
