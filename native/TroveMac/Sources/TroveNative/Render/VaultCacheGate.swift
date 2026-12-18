import Foundation

/// Centralized, lock-protected, zero-MainActor-hop privacy gate for Private Vault assets across
/// all `Render/` (`L0AstcAtlasStore`, `MediaDecodePipeline`, `L1PageArrayPool`, `VideoSkimCache`,
/// `VideoFilmstripCache`, `AudioWaveformStore`) and `AI/` (`SemanticSearchEngine`,
/// `FaceRecognitionEngine`, `FeaturePrintBinaryStore`, `VisionIntelligence`) subsystems.
///
/// P0-03 invariants:
/// - **Zero disk cache leakage**: Private Vault assets are NEVER written to L0 ASTC/BC7 disk atlases,
///   slow-path disk thumbnails, `.trovelib/attachments/previews/`, waveform `.wf` caches, face crop JPEGs,
///   FeaturePrint `VecIndex`, or semantic `VecIndex` (preventing global centroid / statistical pollution).
/// - **Instant RAM/GPU purge on lock**: the moment `PrivacyVaultController.lockVault()` fires (or a folder
///   is newly moved into the Vault), every registered render pipeline, GPU atlas/pool, waveform cache, and
///   AI vector/face cache purges matching Private Vault entries immediately.
final class VaultCacheGate: @unchecked Sendable {
    static let shared = VaultCacheGate()

    private struct LibraryEntry {
        var libraryPath: String
        var allVaultFolderIds: Set<String>
        var isLocked: Bool
        var vaultItemIds: Set<String>
    }

    private let lock = NSLock()
    private var entriesByPath: [String: LibraryEntry] = [:]
    private var unionAllVaultItemIds: Set<String> = []
    private var unionLockedVaultItemIds: Set<String> = []
    private var unionAllVaultFolderIds: Set<String> = []
    private var observersInstalled: Bool = false
    private let listenerId = UUID()
    private var purgeHandlers: [UUID: @Sendable (String, Set<String>, Bool) -> Void] = [:]

    private init() {}

    // MARK: - Observer Lifecycle

    /// Idempotently binds `VaultCacheGate` to `PrivacyVaultController.shared` on `@MainActor`
    /// so every vault lock/unlock/membership mutation propagates instantaneously to Render & AI caches.
    func installObserversIfNeeded() {
        let needsInstall: Bool = lock.withLock {
            if observersInstalled { return false }
            observersInstalled = true
            return true
        }
        guard needsInstall else { return }

        // Always defer observer attachment to the next MainActor turn: `installObserversIfNeeded()`
        // is called from `MediaDecodePipeline.init` inside `WorkspaceWindowManager.shared -> AppState.init`,
        // so synchronously touching `WorkspaceWindowManager.shared` here deadlocks `dispatch_once` (SIGTRAP).
        Task { @MainActor [weak self] in
            self?.attachMainActorObservers()
        }
    }

    @MainActor
    private func attachMainActorObservers() {
        let vault = PrivacyVaultController.shared
        vault.addVaultStateListener(id: listenerId) { [weak self] in
            self?.reconcileAllOpenSessionsOnMain(triggerPurge: true)
        }
        reconcileAllOpenSessionsOnMain(triggerPurge: false)
    }

    /// Registers a weak/custom purge callback invoked whenever a library locks its Private Vault
    /// or expands its Private Vault membership.
    @discardableResult
    func registerPurgeHandler(_ handler: @escaping @Sendable (String, Set<String>, Bool) -> Void) -> UUID {
        let token = UUID()
        lock.withLock {
            purgeHandlers[token] = handler
        }
        return token
    }

    func unregisterPurgeHandler(_ token: UUID) {
        _ = lock.withLock {
            purgeHandlers.removeValue(forKey: token)
        }
    }

    // MARK: - Fast O(1) Off-Main Gate Queries

    /// Returns `true` if `itemId` belongs to a Private Vault folder (regardless of current unlock state).
    /// Used to enforce **zero disk persistence** across L0 ASTC, slow thumb cache, previews, waveforms, and AI indices.
    func isVaultAsset(itemId: String, libraryPath: String? = nil) -> Bool {
        guard !itemId.isEmpty else { return false }
        return lock.withLock {
            if let lp = libraryPath, !lp.isEmpty, let entry = entriesByPath[Self.normalizePath(lp)] {
                if entry.vaultItemIds.contains(itemId) {
                    return true
                }
            }
            return unionAllVaultItemIds.contains(itemId)
        }
    }

    /// Defense-in-depth check that inspects both the O(1) `itemId` set AND live `lib.itemBrief(itemIdx:)`
    /// folder membership when vault folders exist (catching newly imported/moved vault items immediately).
    func isVaultAsset(
        itemIdx: UInt32,
        itemId: String? = nil,
        lib: TroveLibraryHandle?,
        libraryPath: String? = nil
    ) -> Bool {
        let normPath = libraryPath.map(Self.normalizePath)
        let (knownHit, folderSet): (Bool, Set<String>) = lock.withLock {
            if let iid = itemId, !iid.isEmpty {
                if let np = normPath, let entry = entriesByPath[np], entry.vaultItemIds.contains(iid) {
                    return (true, [])
                }
                if unionAllVaultItemIds.contains(iid) {
                    return (true, [])
                }
            }
            if let np = normPath, let entry = entriesByPath[np] {
                return (false, entry.allVaultFolderIds)
            }
            return (false, unionAllVaultFolderIds)
        }
        if knownHit { return true }
        guard !folderSet.isEmpty, let lib, let brief = lib.itemBrief(itemIdx: itemIdx) else {
            return false
        }
        let matched = brief.folders.contains(where: { folderSet.contains($0) })
        if matched, !brief.id.isEmpty {
            lock.withLock {
                if let np = normPath, var entry = entriesByPath[np] {
                    entry.vaultItemIds.insert(brief.id)
                    entriesByPath[np] = entry
                }
                rebuildUnionsLocked()
            }
        }
        return matched
    }

    /// Returns `true` if the Private Vault for `libraryPath` is currently locked (and has vault folders).
    func isVaultLocked(forLibraryPath libraryPath: String?) -> Bool {
        guard let lp = libraryPath, !lp.isEmpty else {
            return lock.withLock { !unionLockedVaultItemIds.isEmpty }
        }
        let np = Self.normalizePath(lp)
        return lock.withLock {
            guard let entry = entriesByPath[np] else { return false }
            return entry.isLocked && !entry.allVaultFolderIds.isEmpty
        }
    }

    /// Returns `true` when `itemId` is in a Private Vault that is currently LOCKED (must block decode & RAM/GPU load).
    func isLockedVaultAsset(
        itemId: String,
        itemIdx: UInt32? = nil,
        lib: TroveLibraryHandle? = nil,
        libraryPath: String? = nil
    ) -> Bool {
        guard !itemId.isEmpty else { return false }
        let fastLocked: Bool = lock.withLock {
            if let lp = libraryPath, !lp.isEmpty, let entry = entriesByPath[Self.normalizePath(lp)] {
                return entry.isLocked && entry.vaultItemIds.contains(itemId)
            }
            return unionLockedVaultItemIds.contains(itemId)
        }
        if fastLocked { return true }
        guard let itemIdx, let lib, isVaultLocked(forLibraryPath: libraryPath) else {
            return false
        }
        return isVaultAsset(itemIdx: itemIdx, itemId: itemId, lib: lib, libraryPath: libraryPath)
    }

    /// Returns `true` when writing any thumbnail, preview, waveform, or AI feature for `itemId` to disk is forbidden.
    func shouldBlockDiskWrite(
        itemId: String,
        itemIdx: UInt32? = nil,
        lib: TroveLibraryHandle? = nil,
        libraryPath: String? = nil
    ) -> Bool {
        if isVaultAsset(itemId: itemId, libraryPath: libraryPath) {
            return true
        }
        if let itemIdx, let lib {
            return isVaultAsset(itemIdx: itemIdx, itemId: itemId, lib: lib, libraryPath: libraryPath)
        }
        return false
    }

    func vaultItemIds(forLibraryPath libraryPath: String? = nil) -> Set<String> {
        lock.withLock {
            if let lp = libraryPath, !lp.isEmpty {
                return entriesByPath[Self.normalizePath(lp)]?.vaultItemIds ?? []
            }
            return unionAllVaultItemIds
        }
    }

    func allVaultFolderIds(forLibraryPath libraryPath: String? = nil) -> Set<String> {
        lock.withLock {
            if let lp = libraryPath, !lp.isEmpty {
                return entriesByPath[Self.normalizePath(lp)]?.allVaultFolderIds ?? []
            }
            return unionAllVaultFolderIds
        }
    }

    // MARK: - State Synchronization & Explicit Purge

    /// Updates tracked Private Vault membership for `libraryPath` and optionally fires immediate cache purges.
    func updateLibraryState(
        libraryPath: String,
        allVaultFolderIds: Set<String>,
        isLocked: Bool,
        vaultItemIds: Set<String>,
        triggerPurgeIfLocked: Bool = true
    ) {
        let np = Self.normalizePath(libraryPath)
        guard !np.isEmpty else { return }

        let (shouldPurge, purgeIds, handlers): (Bool, Set<String>, [@Sendable (String, Set<String>, Bool) -> Void]) = lock.withLock {
            let prev = entriesByPath[np]
            let newlyAddedItems = vaultItemIds.subtracting(prev?.vaultItemIds ?? [])
            let transitionedToLocked = isLocked && !(prev?.isLocked ?? false)
            entriesByPath[np] = LibraryEntry(
                libraryPath: np,
                allVaultFolderIds: allVaultFolderIds,
                isLocked: isLocked,
                vaultItemIds: vaultItemIds
            )
            rebuildUnionsLocked()

            let needsPurge = triggerPurgeIfLocked && (
                (isLocked && !vaultItemIds.isEmpty && (transitionedToLocked || !newlyAddedItems.isEmpty || prev == nil))
                    || !newlyAddedItems.isEmpty
            )
            let idsToPurge = isLocked ? vaultItemIds : newlyAddedItems
            return (needsPurge, idsToPurge, Array(purgeHandlers.values))
        }

        if shouldPurge && !purgeIds.isEmpty {
            let purgeDisk = true
            for handler in handlers {
                handler(np, purgeIds, purgeDisk)
            }
        }
    }

    /// Hydrates Private Vault folder & item membership directly from `TroveLibraryHandle`
    /// (works both in live multi-window App sessions and headless `TroveVerify` probes).
    func syncFromLibraryHandle(
        _ lib: TroveLibraryHandle,
        libraryPath: String,
        isLockedOverride: Bool? = nil,
        summary: [String: Any]? = nil
    ) {
        installObserversIfNeeded()
        let effectivePath = libraryPath.isEmpty ? lib.path : libraryPath
        guard !effectivePath.isEmpty else { return }

        let rootIds = Self.loadVaultRootFolderIds(lib: lib)
        guard !rootIds.isEmpty else {
            let np = Self.normalizePath(effectivePath)
            lock.withLock {
                if let prev = entriesByPath[np], !prev.allVaultFolderIds.isEmpty {
                    entriesByPath[np] = LibraryEntry(
                        libraryPath: np,
                        allVaultFolderIds: [],
                        isLocked: false,
                        vaultItemIds: []
                    )
                    rebuildUnionsLocked()
                }
            }
            return
        }

        let allFolders = Self.expandVaultDescendants(rootIds: rootIds, summaryDict: summary ?? lib.summaryDict())
        let vaultItems = Self.collectVaultItemIds(lib: lib, allVaultFolderIds: allFolders)
        let resolvedLocked: Bool = {
            if let explicit = isLockedOverride { return explicit }
            let np = Self.normalizePath(effectivePath)
            return lock.withLock { entriesByPath[np]?.isLocked ?? true }
        }()

        updateLibraryState(
            libraryPath: effectivePath,
            allVaultFolderIds: allFolders,
            isLocked: resolvedLocked,
            vaultItemIds: vaultItems,
            triggerPurgeIfLocked: resolvedLocked
        )
    }

    @MainActor
    func reconcileSessionOnMain(_ appState: AppState, triggerPurge: Bool) {
        guard let lib = appState.libHandle, !appState.libraryPath.isEmpty else { return }
        let libKey = appState.currentVaultLibraryKey
        let allFolders = appState.privacyVault.allVaultFolderIds(
            folderTree: appState.folderTree,
            libraryKey: libKey
        )
        let isLocked = !appState.privacyVault.isVaultUnlocked(forLibraryKey: libKey) && !allFolders.isEmpty
        let vaultItems: Set<String> = allFolders.isEmpty
            ? []
            : Self.collectVaultItemIds(lib: lib, allVaultFolderIds: allFolders)

        let prevState = lock.withLock { entriesByPath[Self.normalizePath(appState.libraryPath)] }
        let newlyProtected = vaultItems.subtracting(prevState?.vaultItemIds ?? [])
        let becameLocked = isLocked && !(prevState?.isLocked ?? false)

        updateLibraryState(
            libraryPath: appState.libraryPath,
            allVaultFolderIds: allFolders,
            isLocked: isLocked,
            vaultItemIds: vaultItems,
            triggerPurgeIfLocked: triggerPurge
        )

        let purgeSet: Set<String> = {
            if isLocked { return vaultItems }
            return newlyProtected
        }()

        guard triggerPurge, !purgeSet.isEmpty, (isLocked || becameLocked || !newlyProtected.isEmpty) else {
            return
        }

        // Instant RAM/GPU + disk-residue purge across Render, Audio, and AI caches.
        appState.mediaPipeline?.purgeVaultAssets(itemIds: purgeSet, purgeDiskResidue: true)
        AudioWaveformStore.shared.purgeVaultItems(purgeSet)
        if isLocked {
            appState.wallView?.skimCache?.clear(resumePausedAmbientAudio: false)
            appState.wallView?.videoFilmstripCache?.releaseAll()
        }
        appState.semanticEngine.purgeVaultAssets(itemIds: purgeSet)
        appState.faceEngine.purgeVaultAssets(itemIds: purgeSet)
        appState.vision.purgeVaultAssets(itemIds: purgeSet)
        appState.wallView?.requestRender()
    }

    @MainActor
    func reconcileAllOpenSessionsOnMain(triggerPurge: Bool) {
        let sessions = WorkspaceWindowManager.shared.sessions.values
        for session in sessions {
            reconcileSessionOnMain(session, triggerPurge: triggerPurge)
        }
    }

    /// Removes all tracked state (for tests / clean shutdown).
    func resetForTesting() {
        lock.withLock {
            entriesByPath.removeAll()
            unionAllVaultItemIds.removeAll()
            unionLockedVaultItemIds.removeAll()
            unionAllVaultFolderIds.removeAll()
        }
    }

    // MARK: - Helpers

    private func rebuildUnionsLocked() {
        var allItems = Set<String>()
        var lockedItems = Set<String>()
        var allFolders = Set<String>()
        for entry in entriesByPath.values {
            allItems.formUnion(entry.vaultItemIds)
            allFolders.formUnion(entry.allVaultFolderIds)
            if entry.isLocked {
                lockedItems.formUnion(entry.vaultItemIds)
            }
        }
        unionAllVaultItemIds = allItems
        unionLockedVaultItemIds = lockedItems
        unionAllVaultFolderIds = allFolders
    }

    private static func normalizePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }

    private static func loadVaultRootFolderIds(lib: TroveLibraryHandle) -> Set<String> {
        guard let top = lib.workflowGet(section: "vault_folders") else { return [] }
        if let status = top["status"] as? String, status == "error" { return [] }
        let payload = (top["data"] as? [String: Any]) ?? top
        let rawList = (payload["folderIds"] as? [String])
            ?? (payload["folderIds"] as? [Any])?.compactMap { $0 as? String }
            ?? (payload["folder_ids"] as? [String])
            ?? (payload["folder_ids"] as? [Any])?.compactMap { $0 as? String }
            ?? []
        return Set(rawList.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    private static func expandVaultDescendants(rootIds: Set<String>, summaryDict: [String: Any]?) -> Set<String> {
        guard !rootIds.isEmpty else { return [] }
        var out = rootIds
        guard let folders = (summaryDict?["folders"] as? [[String: Any]])
            ?? (summaryDict?["folderTree"] as? [[String: Any]])
        else {
            return out
        }

        func walk(_ list: [[String: Any]], ancestorInVault: Bool) {
            for node in list {
                let fid = ((node["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let inVault = ancestorInVault || (!fid.isEmpty && rootIds.contains(fid))
                if inVault && !fid.isEmpty {
                    out.insert(fid)
                }
                if let children = node["children"] as? [[String: Any]], !children.isEmpty {
                    walk(children, ancestorInVault: inVault)
                }
            }
        }
        walk(folders, ancestorInVault: false)
        return out
    }

    private static func collectVaultItemIds(lib: TroveLibraryHandle, allVaultFolderIds: Set<String>) -> Set<String> {
        guard !allVaultFolderIds.isEmpty else { return [] }
        var ids = Set<String>()
        let total = lib.itemCount
        for i in 0..<total {
            let idx = UInt32(i)
            guard let brief = lib.itemBrief(itemIdx: idx), !brief.id.isEmpty else { continue }
            if brief.folders.contains(where: { allVaultFolderIds.contains($0) }) {
                ids.insert(brief.id)
            }
        }
        return ids
    }
}
