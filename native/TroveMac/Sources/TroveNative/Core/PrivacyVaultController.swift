import AppKit
import Combine
import Foundation
import LocalAuthentication
import QuickLookUI
import SwiftUI

// MARK: - Media Silencing Notifications

extension Notification.Name {
    /// Posted when Privacy Shield activates or Private Vault re-locks to immediately pause any active video playback.
    static let trovePauseActiveVideo = Notification.Name("trove.pauseActiveVideo")
    /// Posted to immediately halt wall live video / animated image hover streams.
    static let troveStopWallHoverMedia = Notification.Name("trove.stopWallHoverMedia")
}

// MARK: - Privacy Vault & Boss-Key Controller

/// Manages the instant Boss-Key Privacy Shield (`⌘⇧H`) and Touch ID / Password-protected Private Vault folders.
///
/// Security & Data Safety guarantees:
/// - Vault always starts **LOCKED** (`isVaultUnlocked == false`) whenever a library opens or switches.
/// - For `.trovelib` and `In-Place` libraries, vault folder membership is persisted in Rust SQLite
///   `workflow_kv` (`vault_folders`) so Rust query & MCP surfaces isolate private assets consistently.
/// - For `.eagleLegacy` (`.library`), vault folder membership falls back strictly to out-of-library
///   `<STATE_DIR>/vault-folders/<library_key>.json` — **0 bytes** ever written inside `.library`.
/// - Auto-relocks on display sleep, macOS session lock, and configurable background idle timeout.
@MainActor
final class PrivacyVaultController: ObservableObject {
    static let shared = PrivacyVaultController()

    /// Supported auto-lock durations (in minutes) after the app resigns active. `0` means manual lock only.
    static let autoLockMinuteOptions: [Int] = [0, 1, 5, 15]
    private static let autoLockDefaultsKey = "trove.vault.autoLockMinutes"

    private struct LibraryVaultState: Equatable {
        var folderIds: Set<String> = []
        var isUnlocked: Bool = false
    }

    private static let defaultLibraryKey = "__default__"

    // MARK: - Published State

    /// Instant full-window blur shield (`⌘⇧H`).
    @Published var isPrivacyShieldActive: Bool = false

    /// Root folder IDs marked as Private Vault folders for the currently active library.
    /// Per-library isolated storage lives in `statesByLibraryKey` so multi-window sessions never overwrite each other.
    @Published private(set) var vaultFolderIds: Set<String> = []

    /// Whether the Private Vault for the currently active library is authenticated & unlocked in this session.
    @Published private(set) var isVaultUnlocked: Bool = false

    /// Monotonic revision incremented on any library's vault lock/unlock or folder-membership mutation.
    @Published private(set) var stateRevision: UInt64 = 0

    /// Minutes in background before an unlocked vault automatically re-locks (`0` = Manual, default `5`).
    @Published var autoLockMinutes: Int {
        didSet {
            let clamped = Self.sanitizeAutoLockMinutes(autoLockMinutes)
            if clamped != autoLockMinutes {
                autoLockMinutes = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Self.autoLockDefaultsKey)
            if clamped == 0 {
                cancelBackgroundLockTimer()
            } else if resignedActiveAt != nil, hasAnyUnlockedVault {
                scheduleBackgroundLockTimerIfNeeded()
            }
        }
    }

    /// Backwards-compatible single callback property routed through the multicast listener registry.
    /// Prefer `addVaultStateListener(id:libraryKey:handler:)` for multi-window sessions.
    var onVaultStateChanged: (() -> Void)? {
        get {
            legacyVaultStateListenerId.flatMap { vaultStateListeners[$0]?.handler }
        }
        set {
            if let oldId = legacyVaultStateListenerId {
                vaultStateListeners.removeValue(forKey: oldId)
                legacyVaultStateListenerId = nil
            }
            if let handler = newValue {
                let id = UUID()
                legacyVaultStateListenerId = id
                vaultStateListeners[id] = (nil, handler)
            }
        }
    }

    var hasVaultFolders: Bool {
        !vaultFolderIds.isEmpty
    }

    var isVaultEffectivelyLocked: Bool {
        hasVaultFolders && !isVaultUnlocked
    }

    // MARK: - Private State

    private var statesByLibraryKey: [String: LibraryVaultState] = [:]
    private var activeLibraryKey: String = defaultLibraryKey
    private var vaultStateListeners: [UUID: (libraryKey: String?, handler: () -> Void)] = [:]
    private var legacyVaultStateListenerId: UUID? = nil
    private var resignedActiveAt: Date? = nil
    private var backgroundLockTask: Task<Void, Never>? = nil
    private var workspaceObservers: [NSObjectProtocol] = []
    private var appObservers: [NSObjectProtocol] = []

    private var hasAnyUnlockedVault: Bool {
        statesByLibraryKey.values.contains(where: \.isUnlocked)
    }

    private static func normalizedKey(_ raw: String?) -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return defaultLibraryKey
        }
        return trimmed
    }

    private func resolvedKey(_ explicit: String?) -> String {
        if let trimmed = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return trimmed
        }
        return activeLibraryKey
    }

    private func syncActivePublishedMirror() {
        let st = statesByLibraryKey[activeLibraryKey] ?? LibraryVaultState()
        if vaultFolderIds != st.folderIds {
            vaultFolderIds = st.folderIds
        }
        if isVaultUnlocked != st.isUnlocked {
            isVaultUnlocked = st.isUnlocked
        }
        stateRevision &+= 1
    }

    // MARK: - Multi-Window Listener Registry & Active Library Context

    /// Registers a per-window vault state listener so opening a second window never severs Window 1's lock callbacks.
    func addVaultStateListener(id: UUID, libraryKey: String? = nil, handler: @escaping () -> Void) {
        let normalized: String? = {
            guard let raw = libraryKey?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return nil
            }
            return raw
        }()
        vaultStateListeners[id] = (normalized, handler)
    }

    func removeVaultStateListener(id: UUID) {
        vaultStateListeners.removeValue(forKey: id)
    }

    /// Updates which library's vault state is mirrored in the legacy active-library `@Published` properties.
    func setActiveLibraryKey(_ libraryKey: String?) {
        let key = Self.normalizedKey(libraryKey)
        guard key != activeLibraryKey else { return }
        activeLibraryKey = key
        syncActivePublishedMirror()
    }

    private func notifyVaultStateChanged(forLibraryKey changedKey: String? = nil) {
        let listeners = Array(vaultStateListeners.values)
        for entry in listeners {
            if let changedKey, let scopedKey = entry.libraryKey, scopedKey != changedKey {
                continue
            }
            entry.handler()
        }
    }

    // MARK: - Per-Library Accessors

    func vaultFolderIds(forLibraryKey libraryKey: String?) -> Set<String> {
        let key = resolvedKey(libraryKey)
        return statesByLibraryKey[key]?.folderIds ?? []
    }

    func isVaultUnlocked(forLibraryKey libraryKey: String?) -> Bool {
        let key = resolvedKey(libraryKey)
        return statesByLibraryKey[key]?.isUnlocked ?? false
    }

    func hasVaultFolders(forLibraryKey libraryKey: String?) -> Bool {
        !vaultFolderIds(forLibraryKey: libraryKey).isEmpty
    }

    func isVaultEffectivelyLocked(forLibraryKey libraryKey: String?) -> Bool {
        hasVaultFolders(forLibraryKey: libraryKey) && !isVaultUnlocked(forLibraryKey: libraryKey)
    }

    private init() {
        let ud = UserDefaults.standard
        if ud.object(forKey: Self.autoLockDefaultsKey) != nil {
            self.autoLockMinutes = Self.sanitizeAutoLockMinutes(ud.integer(forKey: Self.autoLockDefaultsKey))
        } else {
            self.autoLockMinutes = 5
        }
        installAutoRelockObservers()
    }

    deinit {
        backgroundLockTask?.cancel()
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            wsCenter.removeObserver(obs)
        }
        let appCenter = NotificationCenter.default
        for obs in appObservers {
            appCenter.removeObserver(obs)
        }
    }

    // MARK: - Boss Key / Privacy Shield (`⌘⇧H`)

    func togglePrivacyShield() {
        if isPrivacyShieldActive {
            deactivatePrivacyShield()
        } else {
            activatePrivacyShield()
        }
    }

    func activatePrivacyShield() {
        silenceAllActiveMedia()
        if !isPrivacyShieldActive {
            isPrivacyShieldActive = true
        }
    }

    func deactivatePrivacyShield() {
        if isPrivacyShieldActive {
            isPrivacyShieldActive = false
        }
    }

    private func silenceAllActiveMedia() {
        AudioHoverPreviewController.shared.stopImmediately()
        AmbientAudioEngine.shared.silenceAndCancelPending()
        if QLPreviewPanel.sharedPreviewPanelExists(),
           let panel = QLPreviewPanel.shared(),
           panel.isVisible
        {
            panel.orderOut(nil)
        }
        NotificationCenter.default.post(name: .troveStopWallHoverMedia, object: nil)
        NotificationCenter.default.post(name: .trovePauseActiveVideo, object: nil)
    }

    // MARK: - Vault Folder Membership (SQLite SSoT + STATE_DIR Legacy Fallback)

    /// Reloads private vault folder IDs when a library opens or switches.
    /// Scoped strictly to `libraryKey` so opening another window never overwrites other open libraries' vault folders.
    /// Always resets that library's `isUnlocked = false` so private folders start locked.
    func reloadVaultFolders(lib: TroveLibraryHandle?, libraryKey: String?) {
        let key = Self.normalizedKey(libraryKey)
        let prev = statesByLibraryKey[key]
        let wasUnlocked = prev?.isUnlocked ?? false

        let loadedIds: Set<String>
        if let lib, let loadedFromSQLite = Self.loadVaultFoldersFromSQLite(lib: lib) {
            loadedIds = loadedFromSQLite
        } else if key != Self.defaultLibraryKey {
            loadedIds = Self.loadVaultFoldersFromStateDir(libraryKey: key)
        } else {
            loadedIds = []
        }

        statesByLibraryKey[key] = LibraryVaultState(folderIds: loadedIds, isUnlocked: false)
        activeLibraryKey = key
        if !hasAnyUnlockedVault {
            resignedActiveAt = nil
            cancelBackgroundLockTimer()
        }
        syncActivePublishedMirror()

        if wasUnlocked || prev?.folderIds != loadedIds {
            notifyVaultStateChanged(forLibraryKey: key)
        }
    }

    /// Marks or unmarks `folderId` as a Private Vault folder for `libraryKey`.
    /// Returns `true` if persisted successfully, `false` if blocked (e.g., read-only library or storage failure).
    @discardableResult
    func setFolderInVault(
        _ folderId: String,
        inVault: Bool,
        lib: TroveLibraryHandle?,
        libraryKey: String?,
        isReadOnly: Bool
    ) -> Bool {
        let cleanId = folderId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return false }
        guard !isReadOnly else { return false }

        let key = resolvedKey(libraryKey)
        var currentState = statesByLibraryKey[key] ?? LibraryVaultState()
        var next = currentState.folderIds
        if inVault {
            next.insert(cleanId)
        } else {
            next.remove(cleanId)
        }
        let sortedIds = Array(next).sorted()

        let effectiveStateDirKey: String? = (key != Self.defaultLibraryKey) ? key : nil

        var persisted = false
        if let lib {
            if let res = lib.workflowMutate(op: "vault_folders.set", payload: ["folderIds": sortedIds]),
               Self.isWorkflowSuccess(res)
            {
                persisted = true
            } else if let stateKey = effectiveStateDirKey, Self.isLegacyUnsupportedError(lib: lib) {
                persisted = Self.saveVaultFoldersToStateDir(sortedIds, libraryKey: stateKey)
            }
        } else if let stateKey = effectiveStateDirKey {
            persisted = Self.saveVaultFoldersToStateDir(sortedIds, libraryKey: stateKey)
        }

        guard persisted else { return false }

        currentState.folderIds = next
        if next.isEmpty {
            currentState.isUnlocked = false
        }
        statesByLibraryKey[key] = currentState
        activeLibraryKey = key
        if !hasAnyUnlockedVault {
            cancelBackgroundLockTimer()
        }
        syncActivePublishedMirror()
        notifyVaultStateChanged(forLibraryKey: key)
        return true
    }

    /// Returns the complete set of folder IDs that must be hidden from browsing/search/shuffle
    /// while the Private Vault for `libraryKey` is locked, expanding every vault folder to include all descendants.
    func hiddenFolderIds(folderTree: [FolderTreeNode], libraryKey: String? = nil) -> Set<String> {
        let key = resolvedKey(libraryKey)
        guard let st = statesByLibraryKey[key], !st.isUnlocked, !st.folderIds.isEmpty else { return [] }
        var hidden = st.folderIds
        for node in folderTree {
            Self.collectHiddenDescendants(node: node, vaultRoots: st.folderIds, ancestorHidden: false, into: &hidden)
        }
        return hidden
    }

    /// Returns ALL vault root folder IDs and their descendants for `libraryKey` regardless of unlock state.
    /// Used by AI / MCP privacy guards so vault folders (including on EagleLegacy `.library`) are never scanned by AI.
    func allVaultFolderIds(folderTree: [FolderTreeNode], libraryKey: String? = nil) -> Set<String> {
        let key = resolvedKey(libraryKey)
        guard let st = statesByLibraryKey[key], !st.folderIds.isEmpty else { return [] }
        var allIds = st.folderIds
        for node in folderTree {
            Self.collectHiddenDescendants(node: node, vaultRoots: st.folderIds, ancestorHidden: false, into: &allIds)
        }
        return allIds
    }

    /// Returns `true` if `folderId` is directly in the vault or nested inside a vault folder for `libraryKey`.
    func isFolderOrAncestorInVault(_ folderId: String, folderTree: [FolderTreeNode], libraryKey: String? = nil) -> Bool {
        let roots = vaultFolderIds(forLibraryKey: libraryKey)
        guard !roots.isEmpty, !folderId.isEmpty else { return false }
        if roots.contains(folderId) { return true }
        var allVaultBranchIds = roots
        for node in folderTree {
            Self.collectHiddenDescendants(node: node, vaultRoots: roots, ancestorHidden: false, into: &allVaultBranchIds)
        }
        return allVaultBranchIds.contains(folderId)
    }

    private static func collectHiddenDescendants(
        node: FolderTreeNode,
        vaultRoots: Set<String>,
        ancestorHidden: Bool,
        into result: inout Set<String>
    ) {
        let isHidden = ancestorHidden || vaultRoots.contains(node.id)
        if isHidden {
            result.insert(node.id)
        }
        for child in node.children {
            collectHiddenDescendants(node: child, vaultRoots: vaultRoots, ancestorHidden: isHidden, into: &result)
        }
    }

    // MARK: - Touch ID / macOS Login Password Unlock & Re-Lock

    /// Authenticates the current macOS user via Touch ID, Apple Watch, or system login password
    /// (`.deviceOwnerAuthentication`) and unlocks the Private Vault for `libraryKey` on success.
    ///
    /// Returns `(true, nil)` on unlock, `(false, nil)` when the user explicitly cancelled the prompt,
    /// or `(false, localizedErrorMessage)` on authentication failure.
    func authenticateAndUnlock(reason: String, libraryKey: String? = nil) async -> (Bool, String?) {
        let key = resolvedKey(libraryKey)
        var st = statesByLibraryKey[key] ?? LibraryVaultState()
        if st.isUnlocked {
            return (true, nil)
        }
        if st.folderIds.isEmpty {
            st.isUnlocked = true
            statesByLibraryKey[key] = st
            activeLibraryKey = key
            syncActivePublishedMirror()
            notifyVaultStateChanged(forLibraryKey: key)
            return (true, nil)
        }

        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let localizedReason = trimmedReason.isEmpty
            ? TroveL10n.t("privacy.vault.auth_reason", fallback: "验证身份以解锁私密保险箱文件夹")
            : trimmedReason

        let evalResult: (Bool, NSError?) = await Task.detached(priority: .userInitiated) {
            let context = LAContext()
            var policyError: NSError?
            guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
                return (false, policyError)
            }
            return await withCheckedContinuation { cont in
                context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: localizedReason) { ok, err in
                    cont.resume(returning: (ok, err as NSError?))
                }
            }
        }.value

        if evalResult.0 {
            var updated = statesByLibraryKey[key] ?? LibraryVaultState()
            updated.isUnlocked = true
            statesByLibraryKey[key] = updated
            activeLibraryKey = key
            resignedActiveAt = nil
            cancelBackgroundLockTimer()
            syncActivePublishedMirror()
            notifyVaultStateChanged(forLibraryKey: key)
            return (true, nil)
        }

        if let err = evalResult.1 {
            let code = LAError.Code(rawValue: err.code)
            if code == .userCancel || code == .appCancel || code == .systemCancel {
                return (false, nil)
            }
            return (false, Self.friendlyAuthErrorMessage(err))
        }

        return (false, TroveL10n.t("privacy.vault.auth_failed", fallback: "身份验证未通过，保险箱仍保持锁定"))
    }

    /// Immediately locks the Private Vault and silences active media playback.
    /// Pass `libraryKey` to lock only that library (preserving other open windows); pass `nil` to lock all libraries.
    func lockVault(libraryKey: String? = nil) {
        if let rawKey = libraryKey?.trimmingCharacters(in: .whitespacesAndNewlines), !rawKey.isEmpty {
            var st = statesByLibraryKey[rawKey] ?? LibraryVaultState()
            let wasUnlocked = st.isUnlocked
            st.isUnlocked = false
            statesByLibraryKey[rawKey] = st
            if !hasAnyUnlockedVault {
                resignedActiveAt = nil
                cancelBackgroundLockTimer()
            }
            if wasUnlocked || !st.folderIds.isEmpty {
                silenceAllActiveMedia()
            }
            syncActivePublishedMirror()
            if wasUnlocked {
                notifyVaultStateChanged(forLibraryKey: rawKey)
            }
            return
        }

        var anyUnlocked = false
        var anyVaultFolders = false
        for (k, var st) in statesByLibraryKey {
            if st.isUnlocked { anyUnlocked = true }
            if !st.folderIds.isEmpty { anyVaultFolders = true }
            if st.isUnlocked {
                st.isUnlocked = false
                statesByLibraryKey[k] = st
            }
        }
        resignedActiveAt = nil
        cancelBackgroundLockTimer()
        if anyUnlocked || anyVaultFolders {
            silenceAllActiveMedia()
        }
        syncActivePublishedMirror()
        if anyUnlocked {
            notifyVaultStateChanged(forLibraryKey: nil)
        }
    }

    /// Localized display label for an auto-lock timeout option (`0 / 1 / 5 / 15`).
    static func autoLockLabel(for minutes: Int) -> String {
        switch minutes {
        case 0:
            return TroveL10n.t("privacy.vault.autolock.manual", fallback: "仅手动锁定")
        case 1:
            return TroveL10n.t("privacy.vault.autolock.1m", fallback: "切出 1 分钟后自动锁定")
        case 5:
            return TroveL10n.t("privacy.vault.autolock.5m", fallback: "切出 5 分钟后自动锁定")
        case 15:
            return TroveL10n.t("privacy.vault.autolock.15m", fallback: "切出 15 分钟后自动锁定")
        default:
            return TroveL10n.f("privacy.vault.autolock.custom", fallback: "切出 %d 分钟后自动锁定", minutes)
        }
    }

    // MARK: - Auto-Relock Observers

    private func installAutoRelockObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsCenter.addObserver(
                forName: NSWorkspace.screensDidSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.hasAnyUnlockedVault else { return }
                    self.lockVault()
                }
            }
        )
        workspaceObservers.append(
            wsCenter.addObserver(
                forName: NSWorkspace.sessionDidResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.hasAnyUnlockedVault else { return }
                    self.lockVault()
                }
            }
        )

        let appCenter = NotificationCenter.default
        appObservers.append(
            appCenter.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleAppDidResignActive()
                }
            }
        )
        appObservers.append(
            appCenter.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleAppDidBecomeActive()
                }
            }
        )
    }

    private func handleAppDidResignActive() {
        guard hasAnyUnlockedVault else { return }
        resignedActiveAt = Date()
        scheduleBackgroundLockTimerIfNeeded()
    }

    private func handleAppDidBecomeActive() {
        cancelBackgroundLockTimer()
        defer { resignedActiveAt = nil }
        guard hasAnyUnlockedVault, autoLockMinutes > 0, let since = resignedActiveAt else { return }
        let elapsed = Date().timeIntervalSince(since)
        if elapsed >= Double(autoLockMinutes) * 60.0 {
            lockVault()
        }
    }

    private func scheduleBackgroundLockTimerIfNeeded() {
        cancelBackgroundLockTimer()
        guard hasAnyUnlockedVault, autoLockMinutes > 0 else { return }
        let waitSeconds = max(1, autoLockMinutes * 60)
        backgroundLockTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(waitSeconds) * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.hasAnyUnlockedVault, self.resignedActiveAt != nil, self.autoLockMinutes > 0 else { return }
            self.lockVault()
        }
    }

    private func cancelBackgroundLockTimer() {
        backgroundLockTask?.cancel()
        backgroundLockTask = nil
    }

    // MARK: - Persistence Helpers

    private static func sanitizeAutoLockMinutes(_ value: Int) -> Int {
        if value <= 0 { return 0 }
        if autoLockMinuteOptions.contains(value) { return value }
        return min(240, value)
    }

    private static func isWorkflowSuccess(_ res: [String: Any]) -> Bool {
        if let status = res["status"] as? String {
            if status == "error" { return false }
        }
        if let ok = res["ok"] as? Bool, !ok { return false }
        if let data = res["data"] as? [String: Any], let ok = data["ok"] as? Bool, !ok {
            return false
        }
        return true
    }

    private static func isLegacyUnsupportedError(lib: TroveLibraryHandle) -> Bool {
        if let err = TroveLibraryHandle.lastError() {
            let low = err.displayText.lowercased()
            if low.contains("legacy") || low.contains("unsupported") || low.contains("eagle") || low.contains("sqlite") {
                return true
            }
        }
        if let sum = lib.summaryDict(),
           let kind = (sum["libraryKind"] as? String) ?? (sum["library_kind"] as? String)
        {
            let low = kind.lowercased()
            if low.contains("eagle") || low.contains("legacy") {
                return true
            }
        }
        return false
    }

    private static func loadVaultFoldersFromSQLite(lib: TroveLibraryHandle) -> Set<String>? {
        guard let top = lib.workflowGet(section: "vault_folders"),
              isWorkflowSuccess(top)
        else { return nil }
        let payload = (top["data"] as? [String: Any]) ?? top
        guard let rawList = (payload["folderIds"] as? [String])
            ?? (payload["folderIds"] as? [Any])?.compactMap({ $0 as? String })
            ?? (payload["folder_ids"] as? [String])
            ?? (payload["folder_ids"] as? [Any])?.compactMap({ $0 as? String })
        else {
            // Valid SQLite response with empty list or key absent
            if (payload["ok"] as? Bool) == true || (top["status"] as? String) == "success" {
                return []
            }
            return nil
        }
        return Set(rawList.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    private static func stateDirVaultFileURL(forLibraryKey key: String) -> URL {
        let dir = TrovePaths.ensureDirectory(
            TrovePaths.stateRoot().appendingPathComponent("vault-folders", isDirectory: true)
        )
        let safeKey = key.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "..", with: "_")
        return dir.appendingPathComponent("\(safeKey).json")
    }

    private static func loadVaultFoldersFromStateDir(libraryKey: String) -> Set<String> {
        let file = stateDirVaultFileURL(forLibraryKey: libraryKey)
        guard let data = try? Data(contentsOf: file),
              let list = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Set(list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    private static func saveVaultFoldersToStateDir(_ folderIds: [String], libraryKey: String) -> Bool {
        let file = stateDirVaultFileURL(forLibraryKey: libraryKey)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(folderIds)
            try data.write(to: file, options: .atomic)
            return true
        } catch {
            fputs("[PrivacyVaultController] failed writing vault folders to \(file.path): \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    private static func friendlyAuthErrorMessage(_ error: NSError) -> String {
        switch LAError.Code(rawValue: error.code) {
        case .passcodeNotSet:
            return TroveL10n.t("privacy.vault.err.passcode_not_set", fallback: "当前 Mac 未设置登录密码，无法启用系统认证解锁")
        case .biometryNotAvailable:
            return TroveL10n.t("privacy.vault.err.biometry_unavailable", fallback: "当前设备不支持触控 ID，请使用系统密码重试")
        case .biometryLockout:
            return TroveL10n.t("privacy.vault.err.biometry_lockout", fallback: "触控 ID 尝试次数过多，请输入 macOS 登录密码解锁")
        case .authenticationFailed:
            return TroveL10n.t("privacy.vault.auth_failed", fallback: "身份验证未通过，保险箱仍保持锁定")
        default:
            let desc = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            return desc.isEmpty
                ? TroveL10n.t("privacy.vault.auth_failed", fallback: "身份验证未通过，保险箱仍保持锁定")
                : desc
        }
    }
}

// MARK: - Privacy Shield Full-Window Frosted Overlay

/// Serene Liquid Glass full-window privacy veil triggered by Boss Key (`⌘⇧H`).
/// Blocks all pointer clicks, hover tracking, and scroll wheel events from reaching the underlying gallery wall.
struct PrivacyShieldOverlayView: View {
    var onDeactivate: () -> Void = { PrivacyVaultController.shared.deactivatePrivacyShield() }

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var isPillHovered: Bool = false

    var body: some View {
        ZStack {
            // Native AppKit event-swallowing shield prevents Metal wall hover/scroll bleed-through
            PrivacyShieldEventBlockerView()
                .ignoresSafeArea()

            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()

            (colorScheme == .dark ? Color.black.opacity(0.36) : Color.white.opacity(0.18))
                .ignoresSafeArea()

            Button {
                onDeactivate()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .symbolRenderingMode(.hierarchical)

                    Text(TroveL10n.t("privacy.shield.pill", fallback: "隐私保护已开启 · ⌘⇧H 恢复"))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 11)
                .background(
                    Capsule(style: .continuous)
                        .fill(.regularMaterial)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            Color.primary.opacity(isPillHovered ? 0.22 : 0.12),
                            lineWidth: isPillHovered ? 1.0 : 0.6
                        )
                )
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.32 : 0.10), radius: 18, y: 8)
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isPillHovered = hovering
            }
            .help(TroveL10n.t("privacy.shield.restore_hint", fallback: "点按或按 ⌘⇧H 退出隐私保护"))
            .accessibilityLabel(TroveL10n.t("privacy.shield.pill", fallback: "隐私保护已开启 · ⌘⇧H 恢复"))
            .accessibilityHint(TroveL10n.t("privacy.shield.restore_hint", fallback: "点按或按 ⌘⇧H 退出隐私保护"))
        }
        .contentShape(Rectangle())
        .allowsHitTesting(true)
        .onHover { _ in }
        .accessibilityElement(children: .contain)
    }
}

/// Lightweight AppKit hit-testing catcher that stops mouse movement, clicks, and scroll wheels
/// from leaking into underlying `MTKView` / `NSView` surfaces while the Privacy Shield is raised.
private struct PrivacyShieldEventBlockerView: NSViewRepresentable {
    func makeNSView(context: Context) -> BlockerNSView {
        BlockerNSView()
    }

    func updateNSView(_ nsView: BlockerNSView, context: Context) {}

    final class BlockerNSView: NSView {
        override var isOpaque: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { self }
        override func mouseDown(with event: NSEvent) {}
        override func rightMouseDown(with event: NSEvent) {}
        override func otherMouseDown(with event: NSEvent) {}
        override func mouseMoved(with event: NSEvent) {}
        override func scrollWheel(with event: NSEvent) {}
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for area in trackingAreas {
                removeTrackingArea(area)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
        }
    }
}
