import AppKit
import Combine
import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

// MARK: - CoreSpotlight Incremental Indexer (Strict Private Vault Zero-Leak)

/// Incrementally indexes non-private assets of the active library into macOS Spotlight
/// (`CoreSpotlight`), indexing title, tags, annotations, OCR text, and VLM enrichment while
/// strictly excluding every Private Vault folder and all of its descendants.
///
/// Data-safety & privacy invariants:
/// - Zero third-party dependencies (pure system `CoreSpotlight` + `UniformTypeIdentifiers`).
/// - All fingerprint state is stored strictly out-of-library under `STATE_DIR/spotlight/`.
/// - Private Vault assets are **never** indexed (regardless of temporary unlock state) and are
///   purged immediately whenever vault membership changes, privacy lock toggles, or libraries switch.
/// - Never reads dataless iCloud files or Apple Photos virtual URIs when attaching thumbnail/file URLs.
@MainActor
final class CoreSpotlightIndexer: ObservableObject {
    static let shared = CoreSpotlightIndexer()

    private static let enabledDefaultsKey = "trove.spotlight.indexingEnabled"
    private nonisolated static let domainPrefix = "com.trove.native.library."
    private nonisolated static let itemSchemePrefix = "trove://item/"
    private nonisolated static let batchSize = 200
    private nonisolated static let maxIndexedTextChars = 4096
    private nonisolated static let maxSyncItemsPerPass = 25_000

    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledDefaultsKey)
            let active = WorkspaceWindowManager.shared.activeAppState
            if isEnabled {
                scheduleIncrementalSync(for: active, reason: "user_enabled")
            } else {
                cancelPendingWork()
                clearIndex(for: active)
            }
        }
    }

    @Published private(set) var isIndexing: Bool = false
    @Published private(set) var indexedItemCount: Int = 0
    @Published private(set) var excludedPrivateCount: Int = 0
    @Published private(set) var lastIndexedAt: Date? = nil
    @Published private(set) var lastStatusMessage: String? = nil

    private struct PersistedSpotlightState: Codable, Sendable {
        var schemaVersion: Int = 1
        var libraryKey: String
        var fingerprints: [String: UInt64] // itemId -> FNV-1a content fingerprint
        var updatedAt: TimeInterval
    }

    struct AssetIndexInput: Sendable {
        let itemId: String
        let libraryKey: String
        let libraryName: String
        let title: String
        let ext: String
        let tags: [String]
        let folderNames: [String]
        let annotation: String
        let ocrText: String
        let vlmCaption: String
        let vlmStyle: String
        let vlmLighting: String
        let vlmMood: String
        let vlmShadowTags: [String]
        let rating: Int?
        let mtimeMs: Int64?
        let thumbPath: String?
        let originalPath: String?
        let isNoAI: Bool
    }

    private var hasStartedObserving: Bool = false
    private var cancellables: Set<AnyCancellable> = []
    private var activeAppCancellables: Set<AnyCancellable> = []
    private var observedSessionId: UUID? = nil
    private var lastObservedLibraryKey: String? = nil
    private var syncDebounceTask: Task<Void, Never>? = nil
    private var activeSyncTask: Task<Void, Never>? = nil
    private let vaultListenerId = UUID()

    // Deduplicate dual NSApplicationDelegate + SwiftUI `.onContinueUserActivity` delivery
    private var lastHandledActivityKey: String = ""
    private var lastHandledActivityTime: CFAbsoluteTime = 0

    nonisolated static var isSystemIndexingAvailable: Bool {
        CSSearchableIndex.isIndexingAvailable()
    }

    private init() {
        let ud = UserDefaults.standard
        if ud.object(forKey: Self.enabledDefaultsKey) != nil {
            self.isEnabled = ud.bool(forKey: Self.enabledDefaultsKey)
        } else {
            self.isEnabled = true
        }
    }

    // MARK: - Pure Static Identifier & Privacy Filter Helpers

    nonisolated static func domainIdentifier(forLibraryKey libraryKey: String) -> String {
        "\(domainPrefix)\(sanitizeKey(libraryKey))"
    }

    nonisolated static func searchableIdentifier(itemId: String, libraryKey: String) -> String {
        let cleanId = itemId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLib = sanitizeKey(libraryKey)
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#")
        let encodedLib = cleanLib.addingPercentEncoding(withAllowedCharacters: allowed) ?? cleanLib
        return "\(itemSchemePrefix)\(cleanId)?lib=\(encodedLib)"
    }

    nonisolated static func parseSearchableIdentifier(_ uniqueIdentifier: String) -> (itemId: String, libraryKey: String?)? {
        let trimmed = uniqueIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix(itemSchemePrefix),
           let url = URL(string: trimmed),
           let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        {
            let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
            let queryId = comps.queryItems?.first(where: { $0.name.lowercased() == "id" })?.value
            let rawId = (parts.first ?? queryId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawId.isEmpty else { return nil }
            let rawLib = comps.queryItems?.first(where: { $0.name.lowercased() == "lib" })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (rawId, (rawLib?.isEmpty == false) ? rawLib : nil)
        }
        return (trimmed, nil)
    }

    /// Strict zero-leak predicate: rejects deleted assets and ANY asset assigned to a Private Vault
    /// folder or any descendant of a Private Vault folder.
    nonisolated static func shouldIndexAsset(
        isDeleted: Bool,
        folders: [String],
        vaultFolderIds: Set<String>
    ) -> Bool {
        guard !isDeleted else { return false }
        if !vaultFolderIds.isEmpty && folders.contains(where: { vaultFolderIds.contains($0) }) {
            return false
        }
        return true
    }

    nonisolated static func buildSearchableItem(from input: AssetIndexInput) -> CSSearchableItem? {
        let cleanId = input.itemId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return nil }

        let contentType = resolvedUTType(forExt: input.ext)
        let attrs = CSSearchableItemAttributeSet(contentType: contentType)

        let displayTitle = input.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTitle = displayTitle.isEmpty ? cleanId : displayTitle
        attrs.title = effectiveTitle
        attrs.displayName = effectiveTitle
        attrs.creator = "Trove"

        var keywords: [String] = []
        var seenKeywords = Set<String>()
        func addKeyword(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let low = trimmed.lowercased()
            if seenKeywords.insert(low).inserted {
                keywords.append(trimmed)
            }
        }
        for tag in input.tags { addKeyword(tag) }
        for folderName in input.folderNames { addKeyword(folderName) }
        if !input.ext.isEmpty { addKeyword(input.ext.lowercased()) }
        if !input.isNoAI {
            for sTag in input.vlmShadowTags { addKeyword(sTag) }
            addKeyword(input.vlmStyle)
            addKeyword(input.vlmLighting)
            addKeyword(input.vlmMood)
        }
        if !keywords.isEmpty {
            attrs.keywords = keywords
        }

        var descriptionParts: [String] = []
        let cleanNote = input.annotation.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanNote.isEmpty {
            descriptionParts.append(cleanNote)
        }
        if !input.isNoAI {
            let cleanCaption = input.vlmCaption.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanCaption.isEmpty {
                descriptionParts.append(cleanCaption)
            }
            let vlmMeta = [input.vlmStyle, input.vlmLighting, input.vlmMood]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !vlmMeta.isEmpty {
                descriptionParts.append(vlmMeta.joined(separator: " · "))
            }
        }
        if !input.libraryName.isEmpty {
            descriptionParts.append("Trove · \(input.libraryName)")
        }
        if !descriptionParts.isEmpty {
            attrs.contentDescription = String(descriptionParts.joined(separator: "\n").prefix(1024))
        }

        var textBlocks: [String] = []
        if !cleanNote.isEmpty { textBlocks.append(cleanNote) }
        let cleanOCR = input.ocrText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanOCR.isEmpty { textBlocks.append(cleanOCR) }
        if !input.isNoAI {
            let cleanCaption = input.vlmCaption.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanCaption.isEmpty { textBlocks.append(cleanCaption) }
        }
        if !textBlocks.isEmpty {
            attrs.textContent = String(textBlocks.joined(separator: "\n").prefix(maxIndexedTextChars))
        }

        if let star = input.rating, star > 0 {
            attrs.rating = NSNumber(value: min(5, star))
        }
        if let mtimeMs = input.mtimeMs, mtimeMs > 0 {
            attrs.contentModificationDate = Date(timeIntervalSince1970: Double(mtimeMs) / 1000.0)
        }

        // Attach local thumbnail URL strictly when already on disk (never trigger iCloud download storm).
        let fm = FileManager.default
        if let thumb = input.thumbPath,
           !thumb.isEmpty,
           !ApplePhotosURI.isApplePhotosPath(thumb),
           !ICloudPlatformService.isDataless(path: thumb),
           fm.fileExists(atPath: thumb)
        {
            attrs.thumbnailURL = URL(fileURLWithPath: thumb)
        }

        if let orig = input.originalPath,
           !orig.isEmpty,
           !ApplePhotosURI.isApplePhotosPath(orig),
           !ICloudPlatformService.isDataless(path: orig),
           fm.fileExists(atPath: orig)
        {
            attrs.contentURL = URL(fileURLWithPath: orig)
        }

        let uniqueId = searchableIdentifier(itemId: cleanId, libraryKey: input.libraryKey)
        let domainId = domainIdentifier(forLibraryKey: input.libraryKey)
        let item = CSSearchableItem(
            uniqueIdentifier: uniqueId,
            domainIdentifier: domainId,
            attributeSet: attrs
        )
        // Keep entries valid for 90 days; incremental sync refreshes live assets automatically.
        item.expirationDate = Date().addingTimeInterval(90 * 86_400)
        return item
    }

    // MARK: - Lifecycle Observation (Library Switch + Private Vault Instant Purge)

    func startObserving() {
        guard !hasStartedObserving else { return }
        hasStartedObserving = true

        let mgr = WorkspaceWindowManager.shared
        bindActiveAppState(mgr.activeAppState)

        mgr.$activeAppState
            .receive(on: RunLoop.main)
            .sink { [weak self] nextState in
                self?.bindActiveAppState(nextState)
            }
            .store(in: &cancellables)

        let vault = PrivacyVaultController.shared
        vault.addVaultStateListener(id: vaultListenerId) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let active = WorkspaceWindowManager.shared.activeAppState
                self.handleVaultOrPrivacyChanged(appState: active)
            }
        }

        vault.$isPrivacyShieldActive
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] shieldActive in
                guard let self else { return }
                if shieldActive {
                    self.cancelPendingWork()
                    let active = WorkspaceWindowManager.shared.activeAppState
                    self.purgePrivateItemsImmediately(for: active)
                }
            }
            .store(in: &cancellables)

        vault.$stateRevision
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let active = WorkspaceWindowManager.shared.activeAppState
                self.handleVaultOrPrivacyChanged(appState: active)
            }
            .store(in: &cancellables)
    }

    private func bindActiveAppState(_ appState: AppState) {
        if observedSessionId == appState.windowSessionId {
            return
        }
        observedSessionId = appState.windowSessionId
        activeAppCancellables.removeAll()

        appState.$libraryPath
            .receive(on: RunLoop.main)
            .sink { [weak self, weak appState] nextPath in
                guard let self, let appState else { return }
                self.handleLibrarySwitched(appState: appState, newPath: nextPath)
            }
            .store(in: &activeAppCancellables)

        appState.$summary
            .dropFirst()
            .debounce(for: .milliseconds(900), scheduler: RunLoop.main)
            .sink { [weak self, weak appState] _ in
                guard let self, let appState, appState.libHandle != nil else { return }
                self.purgePrivateItemsImmediately(for: appState)
                if self.isEnabled {
                    self.scheduleIncrementalSync(for: appState, reason: "summary_updated")
                }
            }
            .store(in: &activeAppCancellables)

        if appState.libHandle != nil && !appState.libraryPath.isEmpty {
            handleLibrarySwitched(appState: appState, newPath: appState.libraryPath)
        }
    }

    private func handleLibrarySwitched(appState: AppState, newPath: String) {
        cancelPendingWork()
        let nextKey = Self.resolvedLibraryKey(for: appState)
        if let prevKey = lastObservedLibraryKey, prevKey != nextKey {
            // Immediately purge any private items on switch; keep previously indexed non-private items
            // unless Spotlight indexing is disabled.
            if !isEnabled {
                deleteDomain(libraryKey: prevKey)
            }
        }
        lastObservedLibraryKey = nextKey
        refreshCachedMetrics(forLibraryKey: nextKey)

        guard appState.libHandle != nil, !newPath.isEmpty else {
            return
        }
        // Always immediately purge Private Vault items of the newly opened library even if indexing is off.
        purgePrivateItemsImmediately(for: appState)

        if isEnabled {
            scheduleIncrementalSync(for: appState, reason: "library_switched")
        }
    }

    private func handleVaultOrPrivacyChanged(appState: AppState) {
        cancelPendingWork()
        guard appState.libHandle != nil else { return }
        // Instant purge of every item belonging to any Private Vault folder (locked or unlocked).
        purgePrivateItemsImmediately(for: appState)
        if isEnabled && !PrivacyVaultController.shared.isPrivacyShieldActive {
            scheduleIncrementalSync(for: appState, reason: "vault_changed")
        }
    }

    // MARK: - Public Controls (Settings UI & Programmatic API)

    func scheduleIncrementalSync(for appState: AppState, reason: String) {
        #if TROVE_VERIFY
        if reason != "manual_rebuild" && reason != "explicit_sync" {
            return
        }
        #endif
        guard isEnabled,
              Self.isSystemIndexingAvailable,
              !appState.isSafeModeActive,
              appState.shouldPersistUserPreferences,
              !PrivacyVaultController.shared.isPrivacyShieldActive,
              appState.libHandle != nil,
              !appState.libraryPath.isEmpty
        else { return }

        syncDebounceTask?.cancel()
        syncDebounceTask = Task { @MainActor [weak self, weak appState] in
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled, let self, let appState else { return }
            self.startSync(for: appState, fullRebuild: false, reason: reason)
        }
    }

    func rebuildIndex(for appState: AppState) {
        guard Self.isSystemIndexingAvailable else {
            lastStatusMessage = TroveL10n.t(
                "spotlight.status.unavailable",
                fallback: "当前系统环境不支持 Spotlight 索引"
            )
            return
        }
        guard appState.libHandle != nil, !appState.libraryPath.isEmpty else {
            lastStatusMessage = TroveL10n.t(
                "spotlight.status.no_library",
                fallback: "请先打开资源库再重建 Spotlight 索引"
            )
            return
        }
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return }

        if !isEnabled {
            isEnabled = true
        }
        cancelPendingWork()
        startSync(for: appState, fullRebuild: true, reason: "manual_rebuild")
    }

    func clearIndex(for appState: AppState? = nil) {
        cancelPendingWork()
        let libKey = appState.flatMap { Self.resolvedLibraryKey(for: $0) } ?? lastObservedLibraryKey
        if let libKey, !libKey.isEmpty {
            deleteDomain(libraryKey: libKey)
            let stateFile = Self.stateFileURL(forLibraryKey: libKey)
            try? FileManager.default.removeItem(at: stateFile)
        } else {
            clearAllIndexes()
            return
        }
        indexedItemCount = 0
        lastStatusMessage = TroveL10n.t(
            "spotlight.status.cleared",
            fallback: "已清除当前资源库的 Spotlight 索引"
        )
        TroveDiagnostics.shared.log("Cleared CoreSpotlight index for libraryKey=\(libKey ?? "all")", level: .info, category: .app)
    }

    func clearAllIndexes() {
        cancelPendingWork()
        if Self.isSystemIndexingAvailable {
            CSSearchableIndex.default().deleteAllSearchableItems { error in
                if let error {
                    TroveDiagnostics.shared.log(
                        "CoreSpotlight deleteAllSearchableItems failed: \(error.localizedDescription)",
                        level: .warning,
                        category: .app
                    )
                }
            }
        }
        let dir = Self.spotlightStateDir()
        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "json" {
                try? FileManager.default.removeItem(at: file)
            }
        }
        indexedItemCount = 0
        excludedPrivateCount = 0
        lastStatusMessage = TroveL10n.t(
            "spotlight.status.cleared_all",
            fallback: "已清除全部 Trove Spotlight 索引"
        )
    }

    /// Immediately removes all Private Vault items (both currently-vaulted assets and any previously
    /// indexed asset now belonging to a Private Vault folder) from macOS Spotlight.
    func purgePrivateItemsImmediately(for appState: AppState) {
        guard let lib = appState.libHandle,
              let libKey = Self.resolvedLibraryKey(for: appState),
              !libKey.isEmpty
        else { return }

        let vaultFolders = PrivacyVaultController.shared.allVaultFolderIds(
            folderTree: appState.folderTree,
            libraryKey: libKey
        )
        guard !vaultFolders.isEmpty else {
            excludedPrivateCount = 0
            return
        }

        let stateURL = Self.stateFileURL(forLibraryKey: libKey)
        let total = lib.itemCount
        Task.detached(priority: .userInitiated) { [weak self] in
            var privateIdentifiers: [String] = []
            var privateItemIds = Set<String>()
            var privateCount = 0

            for idx in 0..<total {
                let uIdx = UInt32(idx)
                guard let brief = lib.itemBrief(itemIdx: uIdx) else { continue }
                if brief.folders.contains(where: { vaultFolders.contains($0) }) {
                    privateCount += 1
                    privateItemIds.insert(brief.id)
                    privateIdentifiers.append(Self.searchableIdentifier(itemId: brief.id, libraryKey: libKey))
                }
            }

            if !privateIdentifiers.isEmpty && Self.isSystemIndexingAvailable {
                await Self.deleteIdentifiersAsync(privateIdentifiers)
            }

            let finalPrivateCount = privateCount
            if !privateItemIds.isEmpty, var saved = Self.loadState(from: stateURL) {
                var removedAny = false
                for iid in privateItemIds {
                    if saved.fingerprints.removeValue(forKey: iid) != nil {
                        removedAny = true
                    }
                }
                if removedAny {
                    saved.updatedAt = Date().timeIntervalSince1970
                    Self.saveState(saved, to: stateURL)
                }
                let remaining = saved.fingerprints.count
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.excludedPrivateCount = finalPrivateCount
                    self.indexedItemCount = remaining
                }
            } else {
                await MainActor.run { [weak self] in
                    self?.excludedPrivateCount = finalPrivateCount
                }
            }
        }
    }

    // MARK: - Spotlight Click-Through Activity Handler

    @discardableResult
    func handleUserActivity(_ userActivity: NSUserActivity) -> Bool {
        if userActivity.activityType == CSSearchableItemActionType {
            guard let rawId = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                  let parsed = Self.parseSearchableIdentifier(rawId)
            else { return false }

            let dedupKey = "item|\(parsed.itemId)|\(parsed.libraryKey ?? "")"
            let now = CFAbsoluteTimeGetCurrent()
            if dedupKey == lastHandledActivityKey && (now - lastHandledActivityTime) < 0.6 {
                return true
            }
            lastHandledActivityKey = dedupKey
            lastHandledActivityTime = now

            Task { @MainActor in
                await Self.navigateToSpotlightItem(itemId: parsed.itemId, libraryKey: parsed.libraryKey)
            }
            return true
        }

        if userActivity.activityType == CSQueryContinuationActionType {
            guard let query = (userActivity.userInfo?[CSSearchQueryString] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !query.isEmpty
            else { return false }

            let dedupKey = "query|\(query)"
            let now = CFAbsoluteTimeGetCurrent()
            if dedupKey == lastHandledActivityKey && (now - lastHandledActivityTime) < 0.6 {
                return true
            }
            lastHandledActivityKey = dedupKey
            lastHandledActivityTime = now

            if let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               let url = URL(string: "trove://search?q=\(encoded)")
            {
                TroveURLSchemeRouter.handle(url)
                return true
            }
        }
        return false
    }

    private static func navigateToSpotlightItem(itemId: String, libraryKey: String?) async {
        let mgr = WorkspaceWindowManager.shared
        let active = mgr.activeAppState

        if PrivacyVaultController.shared.isPrivacyShieldActive {
            focusWindow(for: active)
            return
        }

        // Wait briefly if a library is mid-load on cold Spotlight launch.
        var attempts = 0
        while active.isLoadingLibrary && attempts < 60 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            attempts += 1
        }

        // 1) Prefer an open session whose libraryKey matches (if specified).
        let candidateSessions: [AppState] = {
            var ordered: [AppState] = []
            if let targetKey = libraryKey, !targetKey.isEmpty {
                for s in mgr.sessions.values where resolvedLibraryKey(for: s) == targetKey {
                    ordered.append(s)
                }
            }
            if !ordered.contains(where: { $0 === active }) {
                ordered.append(active)
            }
            for s in mgr.sessions.values where !ordered.contains(where: { $0 === s }) {
                ordered.append(s)
            }
            return ordered
        }()

        for session in candidateSessions where session.libHandle != nil {
            if let idx = session.itemIndex(forItemId: itemId) {
                focusWindow(for: session)
                let sessionVaultFolders = PrivacyVaultController.shared.allVaultFolderIds(
                    folderTree: session.folderTree,
                    libraryKey: resolvedLibraryKey(for: session)
                )
                let isVaultItem = session.isItemHiddenInLockedVault(itemIdx: idx)
                    || (session.libHandle?.itemBrief(itemIdx: idx)?.folders.contains(where: { sessionVaultFolders.contains($0) }) == true
                        && !PrivacyVaultController.shared.isVaultUnlocked(forLibraryKey: resolvedLibraryKey(for: session)))
                if isVaultItem {
                    session.showLockedVaultBlockedToast()
                    CoreSpotlightIndexer.shared.purgePrivateItemsImmediately(for: session)
                    return
                }
                session.compareItemIndices = nil
                session.surveyItemIndices = nil
                session.revealAndSelectItem(itemId: itemId)
                session.openLightbox(itemIdx: idx)
                return
            }
        }

        // 2) If target libraryKey matches a closed recent library on disk, open it then reveal item.
        if let targetKey = libraryKey, !targetKey.isEmpty,
           let matchedRecent = active.recentLibraries.first(where: { rec in
               let recKey = sanitizeKey(TrovePaths.libraryKey(for: URL(fileURLWithPath: rec.path)))
               return recKey == targetKey && FileManager.default.fileExists(atPath: rec.path)
           })
        {
            focusWindow(for: active)
            active.openLibrary(path: matchedRecent.path) { opened in
                guard opened else { return }
                guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return }
                if let idx = active.itemIndex(forItemId: itemId) {
                    if active.isItemHiddenInLockedVault(itemIdx: idx) {
                        active.showLockedVaultBlockedToast()
                        CoreSpotlightIndexer.shared.purgePrivateItemsImmediately(for: active)
                        return
                    }
                    active.compareItemIndices = nil
                    active.surveyItemIndices = nil
                    active.revealAndSelectItem(itemId: itemId)
                    active.openLightbox(itemIdx: idx)
                }
            }
            return
        }

        focusWindow(for: active)
        if active.libHandle == nil {
            active.showToast(
                TroveL10n.t("deeplink.error.no_library", fallback: "请先打开一个资源库"),
                severity: .warning
            )
        } else {
            active.showToast(
                TroveL10n.f("deeplink.error.item_not_found", fallback: "未在当前资源库中找到素材 %@", itemId),
                severity: .warning
            )
        }
    }

    private static func focusWindow(for session: AppState) {
        let mgr = WorkspaceWindowManager.shared
        if let win = mgr.window(for: session.windowSessionId) ?? mgr.existingMainLibraryWindow(includeMiniaturized: true) {
            if win.isMiniaturized { win.deminiaturize(nil) }
            win.makeKeyAndOrderFront(nil)
            NSApp.troveActivate()
        } else {
            mgr.openWindowInvoker?(session.windowSessionId)
            NSApp.troveActivate()
        }
    }

    // MARK: - Incremental Sync Implementation

    private func cancelPendingWork() {
        syncDebounceTask?.cancel()
        syncDebounceTask = nil
        activeSyncTask?.cancel()
        activeSyncTask = nil
        if isIndexing {
            isIndexing = false
        }
    }

    private func startSync(for appState: AppState, fullRebuild: Bool, reason: String) {
        guard let lib = appState.libHandle,
              let libKey = Self.resolvedLibraryKey(for: appState),
              !libKey.isEmpty
        else { return }

        activeSyncTask?.cancel()
        isIndexing = true
        lastStatusMessage = TroveL10n.t("spotlight.status.indexing", fallback: "正在增量同步 Spotlight 索引…")

        let libName = appState.libraryName
        let vaultFolders = PrivacyVaultController.shared.allVaultFolderIds(
            folderTree: appState.folderTree,
            libraryKey: libKey
        )
        let folderNameById: [String: String] = Dictionary(
            uniqueKeysWithValues: appState.flatFolders.map { ($0.id, $0.name) }
        )
        let noAIFolders: Set<String> = Set(
            appState.folderPrivacy.compactMap { fid, state in
                !state.aiIndexingAllowed ? fid : nil
            }
        )
        let ocrSnapshot = appState.extendedMeta.ocrCache
        let vlmSnapshot = LocalVLMHub.shared.recordsByItemId
        let stateURL = Self.stateFileURL(forLibraryKey: libKey)
        let domainId = Self.domainIdentifier(forLibraryKey: libKey)

        activeSyncTask = Task.detached(priority: .utility) { [weak self] in
            if fullRebuild {
                await Self.deleteDomainAsync(domainId)
                try? FileManager.default.removeItem(at: stateURL)
            }

            let priorFingerprints: [String: UInt64] = fullRebuild
                ? [:]
                : (Self.loadState(from: stateURL)?.fingerprints ?? [:])

            let total = min(lib.itemCount, Self.maxSyncItemsPerPass)
            var nextFingerprints: [String: UInt64] = [:]
            nextFingerprints.reserveCapacity(total)

            var privateExcluded = 0
            var upsertedCount = 0
            var pendingBatch: [CSSearchableItem] = []
            pendingBatch.reserveCapacity(Self.batchSize)

            // Process in windows matching batchSize so `#78` AI enrichment slab stays O(1) RAM.
            var startIdx = 0
            while startIdx < total {
                if Task.isCancelled {
                    await MainActor.run { [weak self] in self?.isIndexing = false }
                    return
                }
                let endIdx = min(total, startIdx + Self.batchSize)
                let windowIndices = (startIdx..<endIdx).map { UInt32($0) }
                let extMetaSlab = lib.itemsCardExtendedMetaSlab(
                    itemIndices: windowIndices,
                    fieldsMask: CardMetaSlabMask.aiEnrichment
                )

                for (offset, uIdx) in windowIndices.enumerated() {
                    guard let brief = lib.itemBrief(itemIdx: uIdx) else { continue }
                    let isDel = brief.isDeleted == true
                    if !isDel && !vaultFolders.isEmpty && brief.folders.contains(where: { vaultFolders.contains($0) }) {
                        privateExcluded += 1
                        continue
                    }
                    guard Self.shouldIndexAsset(
                        isDeleted: isDel,
                        folders: brief.folders,
                        vaultFolderIds: vaultFolders
                    ) else { continue }

                    let iid = brief.id
                    let isNoAI = brief.folders.contains(where: { noAIFolders.contains($0) })
                        || ((brief.privacyFlags ?? 0) & 0x01 != 0)
                    let ocr = ocrSnapshot[iid] ?? ""
                    let swiftVLM = vlmSnapshot[iid]
                    let slabAI = (offset < extMetaSlab.count) ? extMetaSlab[offset]?.aiEnrichment : nil

                    let vlmCaption = swiftVLM?.caption ?? slabAI?.caption ?? ""
                    let vlmStyle = swiftVLM?.style ?? slabAI?.style ?? ""
                    let vlmLighting = swiftVLM?.lighting ?? slabAI?.lighting ?? ""
                    let vlmMood = swiftVLM?.mood ?? slabAI?.mood ?? ""
                    let vlmShadowTags = swiftVLM?.shadowTags ?? []

                    let folderNames = brief.folders.compactMap { folderNameById[$0] }
                    let fp = Self.computeFingerprint(
                        name: brief.name,
                        ext: brief.ext,
                        tags: brief.tags,
                        folderNames: folderNames,
                        annotation: brief.annotation ?? "",
                        ocrText: ocr,
                        vlmCaption: isNoAI ? "" : vlmCaption,
                        vlmStyle: isNoAI ? "" : vlmStyle,
                        vlmLighting: isNoAI ? "" : vlmLighting,
                        vlmMood: isNoAI ? "" : vlmMood,
                        vlmShadowTags: isNoAI ? [] : vlmShadowTags,
                        star: brief.star ?? 0,
                        mtime: brief.mtime ?? 0
                    )
                    nextFingerprints[iid] = fp

                    if priorFingerprints[iid] != fp {
                        let input = AssetIndexInput(
                            itemId: iid,
                            libraryKey: libKey,
                            libraryName: libName,
                            title: brief.name,
                            ext: brief.ext,
                            tags: brief.tags,
                            folderNames: folderNames,
                            annotation: brief.annotation ?? "",
                            ocrText: ocr,
                            vlmCaption: vlmCaption,
                            vlmStyle: vlmStyle,
                            vlmLighting: vlmLighting,
                            vlmMood: vlmMood,
                            vlmShadowTags: vlmShadowTags,
                            rating: brief.star,
                            mtimeMs: brief.mtime,
                            thumbPath: lib.thumbPath(itemIdx: uIdx),
                            originalPath: lib.originalPath(itemIdx: uIdx),
                            isNoAI: isNoAI
                        )
                        if let csItem = Self.buildSearchableItem(from: input) {
                            pendingBatch.append(csItem)
                        }
                    }
                }

                if pendingBatch.count >= Self.batchSize {
                    let batch = pendingBatch
                    pendingBatch.removeAll(keepingCapacity: true)
                    await Self.indexItemsAsync(batch)
                    upsertedCount += batch.count
                    await Task.yield()
                }
                startIdx = endIdx
            }

            if Task.isCancelled {
                await MainActor.run { [weak self] in self?.isIndexing = false }
                return
            }

            if !pendingBatch.isEmpty {
                await Self.indexItemsAsync(pendingBatch)
                upsertedCount += pendingBatch.count
            }

            // Delete stale identifiers (deleted assets, newly vaulted private assets, removed items).
            var staleIdentifiers: [String] = []
            for oldId in priorFingerprints.keys where nextFingerprints[oldId] == nil {
                staleIdentifiers.append(Self.searchableIdentifier(itemId: oldId, libraryKey: libKey))
            }
            if !staleIdentifiers.isEmpty {
                await Self.deleteIdentifiersAsync(staleIdentifiers)
            }

            let savedState = PersistedSpotlightState(
                libraryKey: libKey,
                fingerprints: nextFingerprints,
                updatedAt: Date().timeIntervalSince1970
            )
            Self.saveState(savedState, to: stateURL)

            let finalIndexedCount = nextFingerprints.count
            let finalPrivateCount = privateExcluded
            let finalUpserted = upsertedCount
            let finalDeleted = staleIdentifiers.count
            let completedAt = Date()

            TroveDiagnostics.shared.log(
                "CoreSpotlight sync done (reason=\(reason), indexed=\(finalIndexedCount), upserted=\(finalUpserted), removed=\(finalDeleted), privateExcluded=\(finalPrivateCount))",
                level: .info,
                category: .app
            )

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isIndexing = false
                self.indexedItemCount = finalIndexedCount
                self.excludedPrivateCount = finalPrivateCount
                self.lastIndexedAt = completedAt
                self.lastStatusMessage = TroveL10n.f(
                    "spotlight.status.synced_fmt",
                    fallback: "已索引 %d 项非私密素材（已隔离 %d 项私密素材）",
                    finalIndexedCount,
                    finalPrivateCount
                )
            }
        }
    }

    // MARK: - CoreSpotlight Async Wrappers & Persistence

    private func deleteDomain(libraryKey: String) {
        guard Self.isSystemIndexingAvailable else { return }
        let domainId = Self.domainIdentifier(forLibraryKey: libraryKey)
        Task.detached(priority: .utility) {
            await Self.deleteDomainAsync(domainId)
        }
    }

    private func refreshCachedMetrics(forLibraryKey key: String?) {
        guard let key, !key.isEmpty else {
            indexedItemCount = 0
            excludedPrivateCount = 0
            lastIndexedAt = nil
            return
        }
        let url = Self.stateFileURL(forLibraryKey: key)
        if let saved = Self.loadState(from: url) {
            indexedItemCount = saved.fingerprints.count
            lastIndexedAt = saved.updatedAt > 0 ? Date(timeIntervalSince1970: saved.updatedAt) : nil
        } else {
            indexedItemCount = 0
            lastIndexedAt = nil
        }
    }

    private nonisolated static func indexItemsAsync(_ items: [CSSearchableItem]) async {
        guard !items.isEmpty, isSystemIndexingAvailable else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            CSSearchableIndex.default().indexSearchableItems(items) { error in
                if let error {
                    TroveDiagnostics.shared.log(
                        "CoreSpotlight indexSearchableItems error: \(error.localizedDescription)",
                        level: .warning,
                        category: .app
                    )
                }
                cont.resume()
            }
        }
    }

    private nonisolated static func deleteIdentifiersAsync(_ identifiers: [String]) async {
        guard !identifiers.isEmpty, isSystemIndexingAvailable else { return }
        // Chunk deletions to avoid oversized XPC payloads on large vault toggles.
        let chunkSize = 512
        var start = 0
        while start < identifiers.count {
            let end = min(identifiers.count, start + chunkSize)
            let chunk = Array(identifiers[start..<end])
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: chunk) { error in
                    if let error {
                        TroveDiagnostics.shared.log(
                            "CoreSpotlight deleteSearchableItems error: \(error.localizedDescription)",
                            level: .warning,
                            category: .app
                        )
                    }
                    cont.resume()
                }
            }
            start = end
        }
    }

    private nonisolated static func deleteDomainAsync(_ domainId: String) async {
        guard !domainId.isEmpty, isSystemIndexingAvailable else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [domainId]) { error in
                if let error {
                    TroveDiagnostics.shared.log(
                        "CoreSpotlight deleteDomain error: \(error.localizedDescription)",
                        level: .warning,
                        category: .app
                    )
                }
                cont.resume()
            }
        }
    }

    private static func resolvedLibraryKey(for appState: AppState) -> String? {
        if let key = appState.currentVaultLibraryKey, !key.isEmpty {
            return sanitizeKey(key)
        }
        guard !appState.libraryPath.isEmpty else { return nil }
        return sanitizeKey(TrovePaths.libraryKey(for: URL(fileURLWithPath: appState.libraryPath)))
    }

    private nonisolated static func sanitizeKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "..", with: "_")
    }

    private nonisolated static func spotlightStateDir() -> URL {
        TrovePaths.ensureDirectory(
            TrovePaths.stateRoot().appendingPathComponent("spotlight", isDirectory: true)
        )
    }

    private nonisolated static func stateFileURL(forLibraryKey key: String) -> URL {
        spotlightStateDir().appendingPathComponent("\(sanitizeKey(key)).json")
    }

    private nonisolated static func loadState(from url: URL) -> PersistedSpotlightState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PersistedSpotlightState.self, from: data)
    }

    private nonisolated static func saveState(_ state: PersistedSpotlightState, to url: URL) {
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private nonisolated static func resolvedUTType(forExt ext: String) -> UTType {
        let lower = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lower.isEmpty, let ut = UTType(filenameExtension: lower) {
            return ut
        }
        return .item
    }

    private nonisolated static func computeFingerprint(
        name: String,
        ext: String,
        tags: [String],
        folderNames: [String],
        annotation: String,
        ocrText: String,
        vlmCaption: String,
        vlmStyle: String,
        vlmLighting: String,
        vlmMood: String,
        vlmShadowTags: [String],
        star: Int,
        mtime: Int64
    ) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01b3
        func feed(_ str: String) {
            for b in str.utf8 {
                h ^= UInt64(b)
                h &*= prime
            }
            h ^= 0x1F
            h &*= prime
        }
        feed(name)
        feed(ext)
        for t in tags { feed(t) }
        for f in folderNames { feed(f) }
        feed(annotation)
        feed(ocrText)
        feed(vlmCaption)
        feed(vlmStyle)
        feed(vlmLighting)
        feed(vlmMood)
        for st in vlmShadowTags { feed(st) }
        feed(String(star))
        feed(String(mtime))
        return h
    }
}
