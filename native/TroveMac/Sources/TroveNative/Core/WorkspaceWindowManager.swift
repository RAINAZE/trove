import AppKit
import Combine
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Manages independent per-window `AppState` sessions, enabling both same-library dual views
/// and side-by-side multi-library workspaces while keeping a single conflict-free `127.0.0.1:8770`
/// embedded HTTP capture & MCP semantic bridge server bound to the active focused window.
@MainActor
final class WorkspaceWindowManager: ObservableObject {
    static let shared = WorkspaceWindowManager()

    private final class WeakWindowBox {
        weak var window: NSWindow?
        init(_ window: NSWindow) { self.window = window }
    }

    /// Canonical deterministic session ID for the primary window so macOS persistent window
    /// restoration across launches matches `primarySessionId` directly instead of restoring
    /// an orphan random UUID.
    static let primaryWindowSessionId = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!

    /// Single-instance SwiftUI `Window` scene identifier for the macOS 27 Library Manager.
    static let libraryManagerWindowID = "library-manager"

    let primarySessionId: UUID
    let primaryAppState: AppState

    @Published private(set) var sessions: [UUID: AppState] = [:]
    @Published private(set) var orderedSessionIds: [UUID] = []
    @Published private(set) var activeSessionId: UUID
    @Published private(set) var activeAppState: AppState
    @Published private(set) var libraryManagerTargetSessionId: UUID?

    private static let detachedFollowSelectionDefaultsKey = "trove.window.detachedFollowSelection"

    // Decoupled Dual-Monitor Detached Stage state (never hijacks main window full-screen overlays).
    @Published private(set) var isDetachedStageOpen: Bool = false
    @Published private(set) var detachedLightboxWindowCount: Int = 0
    @Published private(set) var detachedCompareWindowCount: Int = 0
    @Published var detachedStageFollowsSelection: Bool = {
        if UserDefaults.standard.object(forKey: WorkspaceWindowManager.detachedFollowSelectionDefaultsKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: WorkspaceWindowManager.detachedFollowSelectionDefaultsKey)
    }() {
        didSet {
            if primaryAppState.shouldPersistUserPreferences {
                UserDefaults.standard.set(detachedStageFollowsSelection, forKey: Self.detachedFollowSelectionDefaultsKey)
            }
            if detachedStageFollowsSelection {
                syncDetachedStageToActiveSelection()
            }
        }
    }
    @Published private var _detachedLightboxItemIdx: UInt32? = nil
    @Published private var _detachedCompareIndices: [UInt32]? = nil
    private var isExplicitDetachedStageWrite: Bool = false
    private var registeredDetachedWindows: [UUID: DetachedStageKind] = [:]
    private var detachedWindowBoxes: [UUID: WeakWindowBox] = [:]

    var detachedLightboxItemIdx: UInt32? {
        get { _detachedLightboxItemIdx }
        set {
            let allowDirect = isExplicitDetachedStageWrite
                || newValue == nil
                || _detachedLightboxItemIdx == nil
                || isKeyWindowDetachedStage
            if !allowDirect && !detachedStageFollowsSelection {
                return
            }
            if let idx = newValue, !allowDirect, activeAppState.isItemHiddenInLockedVault(itemIdx: idx) {
                return
            }
            if _detachedLightboxItemIdx != newValue {
                _detachedLightboxItemIdx = newValue
            }
        }
    }

    var detachedCompareIndices: [UInt32]? {
        get { _detachedCompareIndices }
        set {
            let allowDirect = isExplicitDetachedStageWrite
                || newValue == nil
                || _detachedCompareIndices == nil
                || isKeyWindowDetachedStage
            if !allowDirect && !detachedStageFollowsSelection {
                return
            }
            let sanitized = newValue.map { list in
                allowDirect ? list : list.filter { !activeAppState.isItemHiddenInLockedVault(itemIdx: $0) }
            }
            if _detachedCompareIndices != sanitized {
                _detachedCompareIndices = sanitized
            }
        }
    }

    private var isKeyWindowDetachedStage: Bool {
        guard let keyWin = NSApp?.keyWindow else { return false }
        return isDetachedStageNSWindow(keyWin)
    }

    func toggleDetachedStageFollowSelection() {
        detachedStageFollowsSelection.toggle()
        let msg = detachedStageFollowsSelection
            ? TroveL10n.t("detached.v095.toast.follow_on", fallback: "副屏已开启「跟随主墙选区」")
            : TroveL10n.t("detached.v095.toast.follow_off", fallback: "副屏已锁定当前画面（暂停跟随主墙选区）")
        activeAppState.showToast(msg)
    }

    func setDetachedStageFollowSelection(_ enabled: Bool) {
        guard detachedStageFollowsSelection != enabled else { return }
        detachedStageFollowsSelection = enabled
    }

    func syncDetachedStageToActiveSelection() {
        guard detachedStageFollowsSelection,
              !PrivacyVaultController.shared.isPrivacyShieldActive
        else { return }
        if isDetachedLightboxOpen, activeAppState.review.lightboxIDs == nil,
           let primaryIdx = activeAppState.primarySelectedIndex,
           !activeAppState.isItemHiddenInLockedVault(itemIdx: primaryIdx)
        {
            if _detachedLightboxItemIdx != primaryIdx {
                _detachedLightboxItemIdx = primaryIdx
            }
        }
        if isDetachedCompareOpen {
            let ordered = activeAppState.orderedSelectedIndices()
                .filter { !activeAppState.isItemHiddenInLockedVault(itemIdx: $0) }
            if ordered.count >= 2, activeAppState.review.lightboxIDs == nil,
               activeAppState.compareItemIndices == nil, activeAppState.surveyItemIndices == nil {
                activeAppState.startReview(.compare, indices: ordered, detached: true)
            }
        }
    }

    /// Pre-filled folder path queued by Day-0 Welcome / Dock folder drop for `.mountInPlace` setup wizard.
    var pendingInPlaceMountPath: String? = nil

    func consumePendingInPlaceMountPath() -> String? {
        defer { pendingInPlaceMountPath = nil }
        return pendingInPlaceMountPath
    }

    private struct HTTPBindSnapshot {
        let ownerSessionId: UUID
        let sourceSessionId: UUID
        let canonicalLibraryPath: String
        let libHandleId: ObjectIdentifier?
    }

    /// Minimal coarse-grained command-menu snapshot so `TroveMainScene` `.commands` only
    /// rebuilds when menu enablement/labels actually change — never on single-item clicks,
    /// arrow scrubbing between items, search keystrokes, hover, scroll, or sync status ticks.
    private struct CommandMenuSnapshot: Equatable {
        let hasLib: Bool
        let libraryPath: String
        let libraryKind: LibraryKind
        let isApplePhotosLibrary: Bool
        let isInPlaceLibrary: Bool
        let isICloudLibrary: Bool
        let isFileProviderCloudLibrary: Bool
        let supportsCloudHydration: Bool
        let supportsCloudEviction: Bool
        let isWritable: Bool
        let isInPlaceOfflineReadOnly: Bool
        let hasSyncConflict: Bool
        let hasCloudConflictVersions: Bool
        let canUndo: Bool
        let canRedo: Bool
        let undoLabel: String
        let redoLabel: String
        let hasSelection: Bool
        let hasShelfItems: Bool
        let hasMultiSelection: Bool
        let hasPrimarySelection: Bool
        let hasLightbox: Bool
        let hasCompare: Bool
        let hasSurvey: Bool
        let isNonWallScope: Bool
        let isTrashScope: Bool
        let hasMatches: Bool
        let hasDeleted: Bool
        let canGoBack: Bool
        let canGoForward: Bool
        let keepMenuBarResident: Bool
        let skipInPlaceHideConfirm: Bool
        let languagePreference: TroveLanguagePreference
        let recentLibrariesSignature: [String]

        @MainActor
        init(from state: AppState) {
            self.hasLib = state.libHandle != nil
            self.libraryPath = state.libraryPath
            self.libraryKind = state.libraryKind
            self.isApplePhotosLibrary = state.isApplePhotosLibrary
            self.isInPlaceLibrary = state.isInPlaceLibrary
            self.isICloudLibrary = state.isICloudLibrary
            self.isFileProviderCloudLibrary = state.isFileProviderCloudLibrary
            self.supportsCloudHydration = state.supportsCloudHydration
            self.supportsCloudEviction = state.supportsCloudEviction
            self.isWritable = state.isWritable
            self.isInPlaceOfflineReadOnly = state.isInPlaceOfflineReadOnly
            self.hasSyncConflict = state.hasSyncConflict
            self.hasCloudConflictVersions = !state.cloudConflictVersions.isEmpty
            self.canUndo = state.canUndo
            self.canRedo = state.canRedo
            self.undoLabel = state.undoLabel
            self.redoLabel = state.redoLabel
            self.hasSelection = !state.selectedItemIndices.isEmpty
            self.hasShelfItems = !state.shelfItemIds.isEmpty
            self.hasMultiSelection = state.selectedItemIndices.count >= 2
            self.hasPrimarySelection = state.primarySelectedIndex != nil
            self.hasLightbox = state.lightboxItemIdx != nil
            self.hasCompare = state.compareItemIndices != nil
            self.hasSurvey = state.surveyItemIndices != nil
            self.isNonWallScope = state.scope.isNonWallScope || state.isFaceGrid
            self.isTrashScope = (state.scope == .trash)
            self.hasMatches = state.matchedTotal > 0
            self.hasDeleted = state.deletedCount > 0
            self.canGoBack = state.canGoBack
            self.canGoForward = state.canGoForward
            self.keepMenuBarResident = state.keepMenuBarResident
            self.skipInPlaceHideConfirm = state.skipInPlaceHideConfirm
            self.languagePreference = state.languagePreference
            self.recentLibrariesSignature = state.recentLibraries.map {
                "\($0.path)|\($0.name)|\($0.resolvedKind.rawValue)|\($0.pinned ? 1 : 0)|\($0.isApplePhotos ? 1 : 0)"
            }
        }
    }

    /// The session currently owning the single `127.0.0.1:8770` HTTP loopback runtime.
    private(set) var httpPortOwnerSessionId: UUID?
    private var primarySessionHostedByWindow: Bool = false
    private var pendingSecondaryWindowIds: Set<UUID> = []
    private var windowBoxes: [UUID: WeakWindowBox] = [:]
    private var pendingInitialLibraryBySession: [UUID: String] = [:]
    private var pendingInitialScopeBySession: [UUID: SidebarScope] = [:]
    private var restoredSessionAliases: [UUID: UUID] = [:]
    private var lazySessionsStorage: [UUID: AppState] = [:]
    /// Secondary sessions whose window closed while long-running background tasks were still active.
    /// Automatically torn down once their tasks settle so out-of-sight jobs never abort on window close.
    private var detachedBackgroundSessions: [UUID: AppState] = [:]
    private var detachedDrainCancellable: AnyCancellable?
    private var activeStateForwardCancellable: AnyCancellable?
    private var activeSelectionForwardCancellable: AnyCancellable?
    private var activeCloudSyncForwardCancellable: AnyCancellable?
    private var activeToastHudForwardCancellable: AnyCancellable?
    private var activePrimaryFollowCancellable: AnyCancellable?
    private var lastCommandMenuSnapshot: CommandMenuSnapshot?
    private var commandMenuSyncScheduled: Bool = false
    private var primaryResidentSyncCancellable: AnyCancellable?
    private var lastHTTPBindSnapshot: HTTPBindSnapshot?
    private weak var libraryManagerWindow: NSWindow?
    private var openLibraryManagerInvoker: (() -> Void)?
    private var libraryManagerActionTask: Task<Void, Never>?

    var hasAnyActiveLongRunningTasks: Bool {
        if TroveBackgroundScheduler.shared.hasActiveTasks {
            return true
        }
        if sessions.values.contains(where: { $0.hasActiveLongRunningTasks }) {
            return true
        }
        if detachedBackgroundSessions.values.contains(where: { $0.hasActiveLongRunningTasks }) {
            return true
        }
        return false
    }

    private func resolvedSessionId(for sessionId: UUID) -> UUID {
        restoredSessionAliases[sessionId] ?? sessionId
    }

    private var canHostPrimaryWindow: Bool {
        !primarySessionHostedByWindow && sessions[primarySessionId] != nil
    }

    private var liveLibraryWindowCount: Int {
        guard let app = NSApp else { return 0 }
        let libMgrId = Self.libraryManagerWindowID.lowercased()
        return app.windows.filter { win in
            if let mgrWin = libraryManagerWindow, mgrWin === win {
                return false
            }
            let wid = win.identifier?.rawValue.lowercased() ?? ""
            return wid.contains("library-appwindow") && !wid.contains(libMgrId)
        }.count
    }

    /// Invoked by `TroveMainScene` to bridge AppKit/menu/sidebar actions into SwiftUI `openWindow(id:value:)`.
    var openWindowInvoker: ((UUID) -> Void)?

    init() {
        let primaryId = Self.primaryWindowSessionId
        let primary = AppState(windowSessionId: primaryId, isPrimaryWindowSession: true)
        self.primarySessionId = primaryId
        self.primaryAppState = primary
        self.sessions = [primaryId: primary]
        self.orderedSessionIds = [primaryId]
        self.activeSessionId = primaryId
        self.activeAppState = primary
        self.httpPortOwnerSessionId = primaryId
        self.bindActiveStateForwarding(to: primary)
        self.bindPrimaryResidentSync()
        TroveBackgroundScheduler.shared.resolveSessionQueue = { $0.backgroundAIQueue }
    }

    /// Canonical app-wide menu-bar resident state backed by `primaryAppState` and synchronized
    /// across every open window session so toggling from any window immediately updates the
    /// `MenuBarExtra` status item, last-window-close policy, and Settings UI.
    var keepMenuBarResident: Bool {
        get { primaryAppState.keepMenuBarResident }
        set { setKeepMenuBarResident(newValue) }
    }

    func setKeepMenuBarResident(_ enabled: Bool) {
        var anyChanged = false
        let activeChanged = (activeAppState.keepMenuBarResident != enabled)
        if primaryAppState.keepMenuBarResident != enabled {
            primaryAppState.keepMenuBarResident = enabled
            anyChanged = true
        }
        syncKeepMenuBarResidentToSecondarySessions(enabled)
        if anyChanged && !activeChanged {
            objectWillChange.send()
        }
    }

    func setSkipInPlaceHideConfirm(_ skip: Bool, originatingSession: AppState? = nil) {
        var anyChanged = false
        let activeChanged = (activeAppState.skipInPlaceHideConfirm != skip)
        if let originatingSession, originatingSession.skipInPlaceHideConfirm != skip {
            originatingSession.skipInPlaceHideConfirm = skip
            anyChanged = true
        }
        if primaryAppState.skipInPlaceHideConfirm != skip {
            primaryAppState.skipInPlaceHideConfirm = skip
            anyChanged = true
        }
        for st in sessions.values where st.skipInPlaceHideConfirm != skip {
            st.skipInPlaceHideConfirm = skip
            anyChanged = true
        }
        for st in lazySessionsStorage.values where st.skipInPlaceHideConfirm != skip {
            st.skipInPlaceHideConfirm = skip
            anyChanged = true
        }
        if anyChanged && !activeChanged {
            objectWillChange.send()
        }
    }

    private func syncKeepMenuBarResidentToSecondarySessions(_ enabled: Bool) {
        for st in sessions.values where st !== primaryAppState {
            if st.keepMenuBarResident != enabled {
                st.keepMenuBarResident = enabled
            }
        }
        for st in lazySessionsStorage.values where st !== primaryAppState {
            if st.keepMenuBarResident != enabled {
                st.keepMenuBarResident = enabled
            }
        }
    }

    private func bindPrimaryResidentSync() {
        primaryResidentSyncCancellable?.cancel()
        primaryResidentSyncCancellable = primaryAppState.$keepMenuBarResident
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard let self else { return }
                let activeWasDifferent = (self.activeAppState !== self.primaryAppState && self.activeAppState.keepMenuBarResident != enabled)
                self.syncKeepMenuBarResidentToSecondarySessions(enabled)
                if !activeWasDifferent && self.activeAppState !== self.primaryAppState {
                    self.objectWillChange.send()
                }
            }
    }

    /// Pure, side-effect-free `WindowGroup.defaultValue` provider.
    /// Returns `primarySessionId` while no window has hosted `primaryAppState` yet (even if
    /// SwiftUI evaluates `defaultValue` multiple times prior to mounting or restoring a saved window).
    /// Once `primaryAppState` is hosted by a live window, returns a fresh `UUID()` without eagerly
    /// allocating an `AppState` — `session(for:)` lazily instantiates a secondary session only if
    /// SwiftUI actually mounts a window for that UUID.
    func claimInitialWindowSessionId() -> UUID {
        if canHostPrimaryWindow {
            return primarySessionId
        }
        let nextId = UUID()
        pendingSecondaryWindowIds.insert(nextId)
        return nextId
    }

    /// Resolves an existing session or lazily creates a secondary session (e.g., macOS window restoration).
    /// Safe to invoke from SwiftUI `View.body`: never mutates `@Published` state synchronously during view evaluation.
    func session(for sessionId: UUID) -> AppState {
        let resolvedId = resolvedSessionId(for: sessionId)
        if resolvedId == primarySessionId, sessions[primarySessionId] != nil {
            primarySessionHostedByWindow = true
            return primaryAppState
        }
        if let existing = sessions[resolvedId] ?? lazySessionsStorage[resolvedId] {
            return existing
        }
        // macOS WindowGroup restoration can evaluate `defaultValue` (`primarySessionId`) first and
        // asynchronously replace the same single window's `$sessionId` binding with a stale UUID
        // persisted by a previous process. Adopt that single restored UUID onto `primaryAppState`
        // unless it was explicitly minted as a secondary window or a second library window exists.
        let isExplicitSecondary = pendingSecondaryWindowIds.remove(sessionId) != nil
        let canAdoptRestoredPrimary = !isExplicitSecondary
            && sessions[primarySessionId] != nil
            && (
                !primarySessionHostedByWindow
                    || (!restoredSessionAliases.values.contains(primarySessionId) && liveLibraryWindowCount <= 1)
            )
        if canAdoptRestoredPrimary {
            primarySessionHostedByWindow = true
            restoredSessionAliases[sessionId] = primarySessionId
            return primaryAppState
        }
        let created = AppState(windowSessionId: sessionId, isPrimaryWindowSession: false)
        created.keepMenuBarResident = primaryAppState.keepMenuBarResident
        created.skipInPlaceHideConfirm = primaryAppState.skipInPlaceHideConfirm
        if created.recentLibraries != activeAppState.recentLibraries {
            created.recentLibraries = activeAppState.recentLibraries
        }
        created.ingestManager.isPrimaryHTTPPortOwner = false
        created.ingestManager.shouldAutoStartHTTP = false
        lazySessionsStorage[sessionId] = created
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lazySessionsStorage[sessionId] === created else { return }
            self.lazySessionsStorage.removeValue(forKey: sessionId)
            if self.sessions[sessionId] == nil {
                self.sessions[sessionId] = created
            }
            if !self.orderedSessionIds.contains(sessionId) {
                self.orderedSessionIds.append(sessionId)
            }
        }
        return created
    }

    /// Allocates a new independent `AppState` window session without opening port 8770 on it.
    @discardableResult
    func createSession(
        initialLibraryPath: String? = nil,
        initialScope: SidebarScope? = nil
    ) -> (id: UUID, appState: AppState) {
        let newId = UUID()
        let state = AppState(windowSessionId: newId, isPrimaryWindowSession: false)
        state.keepMenuBarResident = primaryAppState.keepMenuBarResident
        state.skipInPlaceHideConfirm = primaryAppState.skipInPlaceHideConfirm
        if state.recentLibraries != activeAppState.recentLibraries {
            state.recentLibraries = activeAppState.recentLibraries
        }
        state.ingestManager.isPrimaryHTTPPortOwner = false
        state.ingestManager.shouldAutoStartHTTP = false
        sessions[newId] = state
        orderedSessionIds.append(newId)
        if let path = initialLibraryPath, !path.isEmpty {
            pendingInitialLibraryBySession[newId] = path
        }
        if let initialScope {
            pendingInitialScopeBySession[newId] = initialScope
        }
        return (newId, state)
    }

    /// Opens a new interactive window (duplicate view of `libraryPath` or welcome view if nil).
    @discardableResult
    func openNewWindow(libraryPath: String? = nil, initialScope: SidebarScope? = nil) -> UUID {
        let (newId, state) = createSession(initialLibraryPath: libraryPath, initialScope: initialScope)
        if let openWindowInvoker {
            openWindowInvoker(newId)
        } else {
            // Fallback for AppKit-only contexts without SwiftUI Environment openWindow.
            openFallbackAppKitWindow(sessionId: newId, appState: state)
        }
        return newId
    }

    /// Prompts the user to pick a `.trovelib`, Eagle `.library`, or mounted In-Place folder
    /// and opens it in a brand-new independent window.
    func openLibraryInNewWindowPanel() {
        let panel = NSOpenPanel()
        panel.treatsFilePackagesAsDirectories = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        var allowed: [UTType] = []
        if let troveType = UTType("com.trove.library")
            ?? UTType(filenameExtension: "trovelib", conformingTo: .package)
            ?? UTType(filenameExtension: "trovelib")
        {
            allowed.append(troveType)
        }
        if let eagleType = UTType("com.trove.eagle-library")
            ?? UTType(filenameExtension: "library", conformingTo: .package)
            ?? UTType(filenameExtension: "library")
        {
            allowed.append(eagleType)
        }
        allowed.append(.folder)
        panel.allowedContentTypes = allowed
        panel.message = TroveL10n.t(
            "window.open_library_panel.message",
            fallback: "选择要在新窗口中打开的 Trove (.trovelib)、Eagle (.library) 资源库或已挂载文件夹"
        )
        panel.prompt = TroveL10n.t("window.open_library_panel.prompt", fallback: "在新窗口打开")
        if panel.runModal() == .OK, let url = panel.url {
            if AppState.detectLibraryKind(url.path) != nil {
                _ = openNewWindow(libraryPath: url.path)
            } else {
                activeAppState.showToast(
                    TroveL10n.t("window.open_library_panel.invalid", fallback: "所选目录不是 Trove 或 Eagle 资源库")
                )
            }
        }
    }

    private func isSessionViewingLibrary(
        _ session: AppState,
        sessionId: UUID,
        canonicalTarget: String,
        rawTarget: String
    ) -> Bool {
        if session.libHandle != nil && !session.libraryPath.isEmpty {
            if AppState.libraryPathsMatch(session.libraryPath, rawTarget)
                || Self.canonicalLibraryPath(session.libraryPath) == canonicalTarget
            {
                return true
            }
        }
        if let pending = pendingInitialLibraryBySession[sessionId], !pending.isEmpty {
            if AppState.libraryPathsMatch(pending, rawTarget)
                || Self.canonicalLibraryPath(pending) == canonicalTarget
            {
                return true
            }
        }
        return false
    }

    /// Returns `true` if another live workspace session already has `libraryPath` open (or queued to open).
    func hasOtherWindowOpen(libraryPath: String, excluding current: AppState) -> Bool {
        let canonicalTarget = Self.canonicalLibraryPath(libraryPath)
        guard !canonicalTarget.isEmpty else { return false }
        for (sid, st) in sessions where st !== current && st.windowSessionId != current.windowSessionId {
            if isSessionViewingLibrary(st, sessionId: sid, canonicalTarget: canonicalTarget, rawTarget: libraryPath) {
                return true
            }
        }
        for (sid, st) in lazySessionsStorage where st !== current && st.windowSessionId != current.windowSessionId {
            if isSessionViewingLibrary(st, sessionId: sid, canonicalTarget: canonicalTarget, rawTarget: libraryPath) {
                return true
            }
        }
        return false
    }

    /// Brings an existing window viewing `path` to front if one is open; otherwise opens `path` in a new window.
    func openOrFocusLibraryInNewWindow(path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonicalTarget = Self.canonicalLibraryPath(trimmed)
        guard !canonicalTarget.isEmpty else { return }

        let candidateIds: [UUID] = orderedSessionIds.reversed().filter { $0 != activeSessionId }
            + (orderedSessionIds.contains(activeSessionId) ? [activeSessionId] : [])
            + Array(lazySessionsStorage.keys)

        for sid in candidateIds {
            guard let st = sessions[sid] ?? lazySessionsStorage[sid],
                  isSessionViewingLibrary(st, sessionId: sid, canonicalTarget: canonicalTarget, rawTarget: trimmed)
            else { continue }
            if let win = window(for: sid), win.isVisible || win.isMiniaturized {
                if win.isMiniaturized {
                    win.deminiaturize(nil)
                }
                win.makeKeyAndOrderFront(nil)
                NSApp?.troveActivate()
                noteWindowActivated(sessionId: sid, window: win)
                return
            }
            if sid == primarySessionId && !primarySessionHostedByWindow, let openWindowInvoker {
                openWindowInvoker(sid)
                NSApp?.troveActivate()
                return
            }
        }

        _ = openNewWindow(libraryPath: trimmed)
    }

    /// Synchronizes `recentLibraries` across all other live sessions so multi-window lists and menu bars stay aligned.
    func broadcastRecentLibraries(_ entries: [RecentLibraryEntry], excluding source: AppState?) {
        var activeUpdated = false
        for st in sessions.values {
            if let source, st === source { continue }
            if st.recentLibraries != entries {
                st.recentLibraries = entries
                if st === activeAppState {
                    activeUpdated = true
                }
            }
        }
        for st in lazySessionsStorage.values {
            if let source, st === source { continue }
            if st.recentLibraries != entries {
                st.recentLibraries = entries
                if st === activeAppState {
                    activeUpdated = true
                }
            }
        }
        if activeUpdated || (source != nil && source === activeAppState) {
            scheduleCommandMenuSnapshotCheck()
        }
    }

    /// Called when a session's `ContentView` appears; opens any queued initial library path.
    func consumePendingInitialLibraryIfNeeded(for sessionId: UUID) {
        let resolvedId = resolvedSessionId(for: sessionId)
        let pendingScope = pendingInitialScopeBySession.removeValue(forKey: resolvedId)
            ?? pendingInitialScopeBySession.removeValue(forKey: sessionId)
        guard let pending = pendingInitialLibraryBySession.removeValue(forKey: resolvedId)
                ?? pendingInitialLibraryBySession.removeValue(forKey: sessionId),
              let st = sessions[resolvedId] ?? lazySessionsStorage[resolvedId],
              st.libHandle == nil,
              !st.isLoadingLibrary
        else { return }
        st.openLibrary(path: pending) { opened in
            if opened, let targetScope = pendingScope {
                st.setScope(targetScope, pushHistory: false)
            }
        }
    }

    /// Returns the attached live `NSWindow` for a given session ID, if still alive.
    func window(for sessionId: UUID) -> NSWindow? {
        let resolvedId = resolvedSessionId(for: sessionId)
        return windowBoxes[resolvedId]?.window
    }

    // MARK: - Dual-Monitor Detached Stage Coordination (Non-Blocking Secondary Screen)

    var isDetachedLightboxOpen: Bool { detachedLightboxWindowCount > 0 }
    var isDetachedCompareOpen: Bool { detachedCompareWindowCount > 0 }

    func registerDetachedStageWindow(id: UUID, kind: DetachedStageKind) {
        registeredDetachedWindows[id] = kind
        if (kind == .lightbox || kind == .compare), let win = detachedWindowBoxes[id]?.window {
            installFollowSelectionTitlebarAccessoryIfNeeded(on: win)
        }
        refreshDetachedStageCounts()
    }

    func attachDetachedStageWindow(_ window: NSWindow, id: UUID) {
        detachedWindowBoxes[id] = WeakWindowBox(window)
        if let kind = registeredDetachedWindows[id], kind == .lightbox || kind == .compare {
            installFollowSelectionTitlebarAccessoryIfNeeded(on: window)
        }
    }

    private static let followSelectionAccessoryId = NSUserInterfaceItemIdentifier("trove.detached.followSelectionAccessory")

    private func installFollowSelectionTitlebarAccessoryIfNeeded(on window: NSWindow) {
        let alreadyInstalled = window.titlebarAccessoryViewControllers.contains {
            $0.view.identifier == Self.followSelectionAccessoryId
        }
        guard !alreadyInstalled else { return }
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .trailing
        let host = NSHostingView(rootView: DetachedFollowSelectionAccessoryView(windowManager: self))
        host.identifier = Self.followSelectionAccessoryId
        host.frame = NSRect(x: 0, y: 0, width: 132, height: 28)
        accessory.view = host
        window.addTitlebarAccessoryViewController(accessory)
    }

    func detachedStageWindow(id: UUID) -> NSWindow? {
        detachedWindowBoxes[id]?.window
    }

    func isDetachedStageNSWindow(_ window: NSWindow) -> Bool {
        detachedWindowBoxes.values.contains { $0.window === window }
    }

    @discardableResult
    func focusDetachedStageWindow(kind: DetachedStageKind) -> Bool {
        for (id, regKind) in registeredDetachedWindows where regKind == kind {
            if let win = detachedWindowBoxes[id]?.window, win.isVisible || win.isMiniaturized {
                if win.isMiniaturized {
                    win.deminiaturize(nil)
                }
                win.makeKeyAndOrderFront(nil)
                NSApp?.troveActivate()
                return true
            }
        }
        return false
    }

    func closeDetachedStageWindow(id: UUID, fallbackWindow: NSWindow? = nil) {
        let win = detachedWindowBoxes[id]?.window ?? fallbackWindow
        detachedWindowBoxes.removeValue(forKey: id)
        registeredDetachedWindows.removeValue(forKey: id)
        refreshDetachedStageCounts()
        if let win, win.isVisible || win.isMiniaturized {
            win.close()
        }
    }

    func unregisterDetachedStageWindow(id: UUID) {
        detachedWindowBoxes.removeValue(forKey: id)
        registeredDetachedWindows.removeValue(forKey: id)
        refreshDetachedStageCounts()
    }

    private func refreshDetachedStageCounts() {
        let lbCount = registeredDetachedWindows.values.filter { $0 == .lightbox }.count
        let cmpCount = registeredDetachedWindows.values.filter { $0 == .compare }.count
        if detachedLightboxWindowCount != lbCount {
            detachedLightboxWindowCount = lbCount
        }
        if detachedCompareWindowCount != cmpCount {
            detachedCompareWindowCount = cmpCount
        }
        let open = !registeredDetachedWindows.isEmpty
        if isDetachedStageOpen != open {
            isDetachedStageOpen = open
        }
        if lbCount == 0 {
            detachedLightboxItemIdx = nil
        }
        if cmpCount == 0 {
            detachedCompareIndices = nil
        }
    }

    /// Seeds the detached Lightbox stage from the current selection/lightbox WITHOUT blocking the main canvas.
    func prepareDetachedLightbox(for appState: AppState) {
        let targetIdx = appState.lightboxItemIdx ?? appState.primarySelectedIndex
        if appState.lightboxItemIdx == nil, appState.selectedItemIndices.count > 1 {
            appState.review.lightboxIDs = appState.selectedItemIds()
        }
        isExplicitDetachedStageWrite = true
        detachedLightboxItemIdx = targetIdx
        isExplicitDetachedStageWrite = false
        if appState.lightboxItemIdx != nil {
            appState.lightboxItemIdx = nil
        }
    }

    /// Seeds the detached Compare stage from the current selection WITHOUT blocking the main canvas.
    func prepareDetachedCompare(for appState: AppState) {
        isExplicitDetachedStageWrite = true
        defer { isExplicitDetachedStageWrite = false }
        if let existing = appState.compareItemIndices, !existing.isEmpty {
            detachedCompareIndices = existing
            appState.review.detached = true
            appState.compareItemIndices = nil
            return
        }
        appState.startReview(.compare, detached: true)
    }

    // MARK: - Single-Instance Library Manager Window

    /// Live workspace session targeted by the single-instance Library Manager window,
    /// falling back to `activeAppState` when no explicit target is set or its session closed.
    var libraryManagerTargetAppState: AppState {
        if let sid = libraryManagerTargetSessionId {
            let resolved = resolvedSessionId(for: sid)
            if let st = sessions[resolved] ?? lazySessionsStorage[resolved] {
                return st
            }
        }
        return activeAppState
    }

    /// Weakly tracks the live `NSWindow` backing the SwiftUI `library-manager` scene (zero retain cycles).
    func registerLibraryManagerWindow(_ window: NSWindow?) {
        libraryManagerWindow = window
        if let window {
            if #available(macOS 15.0, *) {} else {
                window.isRestorable = false
            }
        }
    }

    /// Registers SwiftUI's `openWindow(id: WorkspaceWindowManager.libraryManagerWindowID)` bridge.
    func registerOpenLibraryManagerInvoker(_ invoker: @escaping () -> Void) {
        openLibraryManagerInvoker = invoker
    }

    /// Opens or focuses the single-instance macOS 27 Library Manager window targeting `source`'s session.
    func openLibraryManager(from source: AppState?) {
        libraryManagerActionTask?.cancel()
        libraryManagerActionTask = nil

        let targetSessionId: UUID = {
            if let source {
                let resolved = resolvedSessionId(for: source.windowSessionId)
                if sessions[resolved] === source || lazySessionsStorage[resolved] === source {
                    return resolved
                }
            }
            return activeSessionId
        }()
        if libraryManagerTargetSessionId != targetSessionId {
            libraryManagerTargetSessionId = targetSessionId
        }

        let targetAppState = source ?? libraryManagerTargetAppState
        if targetAppState.shouldPersistUserPreferences {
            targetAppState.refreshDiscoveredICloudLibraries()
        }

        if let invoker = openLibraryManagerInvoker {
            invoker()
            if let win = resolveLibraryManagerWindow(), win.isVisible || win.isMiniaturized {
                if win.isMiniaturized {
                    win.deminiaturize(nil)
                }
                win.makeKeyAndOrderFront(nil)
            }
        } else if let win = resolveLibraryManagerWindow(), win.isVisible || win.isMiniaturized {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            win.makeKeyAndOrderFront(nil)
        } else {
            openFallbackLibraryManagerWindow()
        }
        NSApp?.troveActivate()
    }

    /// Closes the single-instance Library Manager window cleanly if open.
    func closeLibraryManagerWindow() {
        let targetId = Self.libraryManagerWindowID.lowercased()
        if let win = libraryManagerWindow {
            if win.isVisible || win.isMiniaturized {
                win.close()
            }
        }
        if let app = NSApp {
            for win in app.windows {
                guard win !== libraryManagerWindow else { continue }
                let wid = win.identifier?.rawValue.lowercased() ?? ""
                if (wid == targetId || wid.contains(targetId)), (win.isVisible || win.isMiniaturized) {
                    win.close()
                }
            }
        }
    }

    /// Closes the Library Manager window, focuses the target workspace window, and executes `action`
    /// on `MainActor` after a brief settle so sheets or AppKit panels attach cleanly to the workspace window.
    func dismissLibraryManagerAndRun(
        from source: AppState?,
        _ action: @escaping @MainActor () -> Void
    ) {
        let targetSessionId: UUID = {
            if let source {
                let resolved = resolvedSessionId(for: source.windowSessionId)
                if sessions[resolved] === source || lazySessionsStorage[resolved] === source {
                    return resolved
                }
            }
            if let sid = libraryManagerTargetSessionId {
                let resolved = resolvedSessionId(for: sid)
                if sessions[resolved] != nil || lazySessionsStorage[resolved] != nil {
                    return resolved
                }
            }
            return activeSessionId
        }()

        let targetWin = window(for: targetSessionId) ?? existingMainLibraryWindow(includeMiniaturized: true)
        closeLibraryManagerWindow()

        if let win = targetWin {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            win.makeKeyAndOrderFront(nil)
            NSApp?.troveActivate()
            if win === window(for: targetSessionId) {
                noteWindowActivated(sessionId: targetSessionId, window: win)
            }
        }

        libraryManagerActionTask?.cancel()
        libraryManagerActionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000)
            guard !Task.isCancelled, let self else { return }
            self.libraryManagerActionTask = nil
            action()
        }
    }

    private func resolveLibraryManagerWindow() -> NSWindow? {
        if let win = libraryManagerWindow, win.isVisible || win.isMiniaturized {
            return win
        }
        guard let app = NSApp else { return libraryManagerWindow }
        let targetId = Self.libraryManagerWindowID.lowercased()
        if let liveWin = app.windows.first(where: { win in
            guard win.isVisible || win.isMiniaturized else { return false }
            let wid = win.identifier?.rawValue.lowercased() ?? ""
            return wid == targetId || wid.contains(targetId)
        }) {
            return liveWin
        }
        return libraryManagerWindow
    }

    /// Returns `true` if `window` is a main library workspace window (excluding Settings,
    /// Library Manager, `detached-stage` secondary windows, popovers, and panels).
    func isMainLibraryWindow(_ window: NSWindow) -> Bool {
        guard window.canBecomeMain else { return false }
        if let mgrWin = libraryManagerWindow, mgrWin === window {
            return false
        }
        let id = window.identifier?.rawValue.lowercased() ?? ""
        if id.contains("settings")
            || id.contains("detached-stage")
            || id.contains(Self.libraryManagerWindowID)
        {
            return false
        }
        if windowBoxes.values.contains(where: { $0.window === window }) {
            return true
        }
        return id.contains("library")
    }

    /// Returns an existing live main library window (strictly excluding hidden/closed windows,
    /// Settings windows, and `detached-stage` secondary windows).
    func existingMainLibraryWindow(includeMiniaturized: Bool = true) -> NSWindow? {
        if let activeWin = window(for: activeSessionId),
           isMainLibraryWindow(activeWin),
           activeWin.isVisible || (includeMiniaturized && activeWin.isMiniaturized)
        {
            return activeWin
        }
        for sid in orderedSessionIds.reversed() {
            if let win = window(for: sid),
               isMainLibraryWindow(win),
               win.isVisible || (includeMiniaturized && win.isMiniaturized)
            {
                return win
            }
        }
        guard let app = NSApp else { return nil }
        return app.windows.first { win in
            guard isMainLibraryWindow(win) else { return false }
            return win.isVisible || (includeMiniaturized && win.isMiniaturized)
        }
    }

    func attachWindow(_ window: NSWindow, for sessionId: UUID) {
        let resolvedId = resolvedSessionId(for: sessionId)
        windowBoxes[resolvedId] = WeakWindowBox(window)
        if window.isKeyWindow || window.isMainWindow {
            noteWindowActivated(sessionId: resolvedId, window: window)
        }
    }

    func noteWindowActivated(sessionId: UUID, window: NSWindow? = nil) {
        let resolvedId = resolvedSessionId(for: sessionId)
        if let window {
            windowBoxes[resolvedId] = WeakWindowBox(window)
        }
        guard let st = sessions[resolvedId] ?? lazySessionsStorage[resolvedId] else { return }
        if activeSessionId != resolvedId || activeAppState !== st {
            activeSessionId = resolvedId
            activeAppState = st
            bindActiveStateForwarding(to: st)
            syncDetachedStageToActiveSelection()
        }
        PrivacyVaultController.shared.setActiveLibraryKey(st.currentVaultLibraryKey)
        rebindSingleHTTPServerToActiveWindow()
    }

    /// Called when any window finishes opening a library so the single HTTP capture & MCP semantic
    /// bridge immediately binds to the focused window's active library handle without needlessly
    /// tearing down an already-active `FSEventStream` on the exact same canonical library.
    func noteLibraryDidOpen(in appState: AppState) {
        guard sessions[appState.windowSessionId] === appState else { return }
        let openedPath = Self.canonicalLibraryPath(appState.libraryPath)
        let openedLibId = appState.libHandle.map(ObjectIdentifier.init)
        if httpPortOwnerSessionId == appState.windowSessionId {
            // `appState.ingestManager.bindLibrary(...)` just bound this handle directly on the port owner.
            lastHTTPBindSnapshot = HTTPBindSnapshot(
                ownerSessionId: appState.windowSessionId,
                sourceSessionId: appState.windowSessionId,
                canonicalLibraryPath: openedPath,
                libHandleId: openedLibId
            )
            if activeSessionId != appState.windowSessionId {
                rebindSingleHTTPServerToActiveWindow()
            }
            return
        }
        if activeSessionId == appState.windowSessionId {
            rebindSingleHTTPServerToActiveWindow()
        }
    }

    /// Returns the single HTTP `IngestManager` currently serving `127.0.0.1:8770`, if any.
    var sharedHTTPIngestManager: IngestManager? {
        if let ownerId = httpPortOwnerSessionId, let owner = sessions[ownerId] {
            return owner.ingestManager
        }
        return activeAppState.ingestManager
    }

    /// Returns the preferred session ID to reopen when clicking "打开主窗" from the Menu Bar assistant.
    var preferredMainWindowSessionId: UUID {
        if sessions[primarySessionId] != nil {
            return primarySessionId
        }
        return activeSessionId
    }

    /// Closes a window session, runs synchronous WAL checkpoint, releases all resources,
    /// and seamlessly transfers the single `127.0.0.1:8770` HTTP port to a surviving window.
    /// When closing the last remaining window with `keepMenuBarResident == true`, keeps the
    /// embedded HTTP capture server (`127.0.0.1:8770`) & Watch Folder alive while flushing
    /// metadata, checkpointing WAL, and releasing GPU wall caches.
    func closeSession(_ sessionId: UUID) {
        let resolvedId = resolvedSessionId(for: sessionId)
        windowBoxes.removeValue(forKey: resolvedId)
        pendingInitialLibraryBySession.removeValue(forKey: resolvedId)
        pendingInitialScopeBySession.removeValue(forKey: resolvedId)
        pendingInitialScopeBySession.removeValue(forKey: sessionId)
        pendingSecondaryWindowIds.remove(sessionId)
        pendingSecondaryWindowIds.remove(resolvedId)
        restoredSessionAliases = restoredSessionAliases.filter { $0.key != sessionId && $0.value != resolvedId }
        if resolvedId == primarySessionId {
            primarySessionHostedByWindow = false
        }

        guard let closingState = sessions[resolvedId] ?? lazySessionsStorage.removeValue(forKey: resolvedId) else { return }
        let wasPortOwner = (httpPortOwnerSessionId == resolvedId)
        let remainingIds = orderedSessionIds.filter { $0 != resolvedId && sessions[$0] != nil }

        FloatingMoodboardController.shared.closeIfBound(to: closingState)

        let keepForBackgroundTasks: Bool = {
            #if TROVE_VERIFY
            let inLiveTest = closingState.isLiveUITestMode
            #else
            let inLiveTest = false
            #endif
            return !inLiveTest && (closingState.hasActiveLongRunningTasks || (remainingIds.isEmpty && TroveBackgroundScheduler.shared.hasActiveTasks))
        }()

        if remainingIds.isEmpty && (keepMenuBarResident || keepForBackgroundTasks) {
            // Preserve `libHandle`, `ingestManager`, and all active background jobs (AI indexing,
            // import, migration, library creation/mount, export) when closing the last window.
            // Always use asynchronous checkpoint on ordinary window close so `@MainActor` never blocks on `writeQueue.sync`.
            closingState.shutdownSession(
                synchronousCheckpoint: false,
                keepIngestAlive: true
            )
            return
        }

        if lastHTTPBindSnapshot?.sourceSessionId == resolvedId || lastHTTPBindSnapshot?.ownerSessionId == resolvedId {
            lastHTTPBindSnapshot = nil
        }

        if !remainingIds.isEmpty && keepForBackgroundTasks {
            closingState.shutdownSession(synchronousCheckpoint: false, keepIngestAlive: true)
            detachedBackgroundSessions[resolvedId] = closingState
            ensureDetachedSessionDrainObserver()
        } else {
            closingState.shutdownSession(synchronousCheckpoint: false, keepIngestAlive: false)
        }

        if !remainingIds.isEmpty {
            sessions.removeValue(forKey: resolvedId)
            orderedSessionIds.removeAll { $0 == resolvedId }

            let nextId = remainingIds.last ?? remainingIds[0]
            if let nextState = sessions[nextId] {
                if activeSessionId == resolvedId {
                    activeSessionId = nextId
                    activeAppState = nextState
                    bindActiveStateForwarding(to: nextState)
                }
                if libraryManagerTargetSessionId == resolvedId || libraryManagerTargetSessionId == sessionId {
                    libraryManagerTargetSessionId = activeSessionId
                }
                if wasPortOwner {
                    promoteHTTPPortOwner(sessionId: nextId, state: nextState)
                } else {
                    rebindSingleHTTPServerToActiveWindow()
                }
            }
        } else {
            if wasPortOwner {
                httpPortOwnerSessionId = nil
            }
        }
    }

    private func ensureDetachedSessionDrainObserver() {
        guard detachedDrainCancellable == nil, !detachedBackgroundSessions.isEmpty else { return }
        detachedDrainCancellable = TroveBackgroundScheduler.shared.$activeTasks
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.reapIdleDetachedSessions()
            }
    }

    private func reapIdleDetachedSessions() {
        guard !detachedBackgroundSessions.isEmpty else {
            detachedDrainCancellable?.cancel()
            detachedDrainCancellable = nil
            return
        }
        let idleIds = detachedBackgroundSessions.compactMap { sid, st -> UUID? in
            st.hasActiveLongRunningTasks ? nil : sid
        }
        for sid in idleIds {
            if let st = detachedBackgroundSessions.removeValue(forKey: sid) {
                st.shutdownSession(synchronousCheckpoint: false, keepIngestAlive: false)
            }
        }
        if detachedBackgroundSessions.isEmpty {
            detachedDrainCancellable?.cancel()
            detachedDrainCancellable = nil
        }
    }

    /// Shuts down all open sessions cleanly during `applicationWillTerminate`.
    func shutdownAllSessionsForTermination() {
        libraryManagerActionTask?.cancel()
        libraryManagerActionTask = nil
        closeLibraryManagerWindow()
        libraryManagerTargetSessionId = nil
        FloatingMoodboardController.shared.close()
        primarySessionHostedByWindow = false
        pendingSecondaryWindowIds.removeAll()
        restoredSessionAliases.removeAll()
        detachedDrainCancellable?.cancel()
        detachedDrainCancellable = nil
        for (_, detachedSt) in detachedBackgroundSessions {
            detachedSt.shutdownSession(synchronousCheckpoint: true, keepIngestAlive: false)
        }
        detachedBackgroundSessions.removeAll()
        for (_, lazySt) in lazySessionsStorage {
            lazySt.shutdownSession(synchronousCheckpoint: true, keepIngestAlive: false)
        }
        lazySessionsStorage.removeAll()
        for sid in orderedSessionIds {
            if let st = sessions[sid] {
                st.shutdownSession(synchronousCheckpoint: true, keepIngestAlive: false)
            }
        }
        httpPortOwnerSessionId = nil
        lastHTTPBindSnapshot = nil
    }

    var openWindowCount: Int {
        orderedSessionIds.count
    }

    // MARK: - Ref-Counted iCloud Drive NSFilePresenter Coordination

    /// Registers a single shared `NSFilePresenter` per canonical iCloud `.trovelib` catalog path
    /// across all open windows, coordinating safe SQLite suspend/resume & `NSFileVersion` conflict events.
    func registerCloudPresenter(for appState: AppState, libraryURL: URL) {
        unregisterCloudPresenter(for: appState)
        let stdLib = libraryURL.standardizedFileURL
        let catalogURL = stdLib.appendingPathComponent("catalog.sqlite")
        let targetURL = FileManager.default.fileExists(atPath: catalogURL.path) ? catalogURL : stdLib
        let sessionId = appState.windowSessionId
        let writeQueue = appState.writeQueue
        let libHandle = appState.libHandle

        let callbacks = ICloudLibraryFilePresenter.Callbacks(
            onSuspendStore: { [weak libHandle] in
                guard let lib = libHandle else { return }
                let sem = DispatchSemaphore(value: 0)
                writeQueue.async {
                    _ = lib.syncSuspendStore()
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 4.0)
            },
            onResumeStoreAndReload: { [weak appState, weak libHandle] reason in
                guard let lib = libHandle else { return }
                writeQueue.async {
                    let outcome = lib.syncResumeStore()
                    DispatchQueue.main.async {
                        guard let st = appState, st.libHandle === lib else { return }
                        st.handleCloudStoreResumed(outcome, reason: reason)
                    }
                }
            },
            onExternalChange: { [weak appState] in
                DispatchQueue.main.async {
                    appState?.handleCloudExternalChange()
                }
            },
            onConflictVersionsChanged: { [weak appState] in
                DispatchQueue.main.async {
                    appState?.refreshCloudStatus(silent: true)
                }
            },
            onMoved: { [weak appState] newURL in
                DispatchQueue.main.async {
                    appState?.appendCloudSyncLog("检测到 iCloud 文件位置变更：\(newURL.lastPathComponent)", level: "warn", category: "presenter")
                    appState?.refreshCloudStatus(silent: true)
                }
            },
            onDeleted: { [weak appState] in
                DispatchQueue.main.async {
                    appState?.appendCloudSyncLog("检测到远端删除或移出当前 iCloud 资源库", level: "warn", category: "presenter")
                    appState?.refreshWritableStatus(silent: true)
                }
            }
        )

        appState.cloudPresentedURL = targetURL
        ICloudFilePresenterRegistry.shared.register(
            sessionId: sessionId,
            presentedURL: targetURL,
            callbacks: callbacks
        )
    }

    func unregisterCloudPresenter(for appState: AppState) {
        let prev = appState.cloudPresentedURL
        appState.cloudPresentedURL = nil
        ICloudFilePresenterRegistry.shared.unregister(
            sessionId: appState.windowSessionId,
            presentedURL: prev
        )
    }

    // MARK: - Single HTTP Port Coordination (Zero Port Collisions)

    private static func canonicalLibraryPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func promoteHTTPPortOwner(sessionId: UUID, state: AppState) {
        httpPortOwnerSessionId = sessionId
        lastHTTPBindSnapshot = nil
        state.ingestManager.isPrimaryHTTPPortOwner = true
        state.ingestManager.shouldAutoStartHTTP = true
        if let lib = state.libHandle {
            state.ingestManager.bindLibrary(lib, libraryPath: state.libraryPath)
            lastHTTPBindSnapshot = HTTPBindSnapshot(
                ownerSessionId: sessionId,
                sourceSessionId: sessionId,
                canonicalLibraryPath: Self.canonicalLibraryPath(state.libraryPath),
                libHandleId: ObjectIdentifier(lib)
            )
        }
        state.ingestManager.startIfNeeded()
        rebindSingleHTTPServerToActiveWindow()
    }

    /// Rebinds the single shared `127.0.0.1:8770` HTTP capture & MCP semantic bridge to `activeAppState`.
    /// Switching focus between two windows viewing the SAME canonical library (while the previously
    /// bound session & library handle remain alive) is strictly a no-op so Rust `trove_ingest_bind_library`
    /// never needlessly stops and restarts the In-Place `CoreServices` `FSEventStream`.
    private func rebindSingleHTTPServerToActiveWindow() {
        guard let ownerId = httpPortOwnerSessionId,
              let ownerState = sessions[ownerId]
        else {
            lastHTTPBindSnapshot = nil
            return
        }
        let targetState = activeAppState
        let targetPath = Self.canonicalLibraryPath(targetState.libraryPath)
        let targetLibId = targetState.libHandle.map(ObjectIdentifier.init)

        if let snap = lastHTTPBindSnapshot, snap.ownerSessionId == ownerId {
            let prevSource = sessions[snap.sourceSessionId]
            let prevHandleAlive: Bool = {
                if snap.libHandleId == nil {
                    return prevSource?.libHandle == nil
                }
                guard let prevLib = prevSource?.libHandle else { return false }
                return ObjectIdentifier(prevLib) == snap.libHandleId
            }()

            if prevHandleAlive {
                if !targetPath.isEmpty && targetLibId != nil && snap.canonicalLibraryPath == targetPath {
                    return
                }
                if targetPath.isEmpty && targetLibId == nil && snap.canonicalLibraryPath.isEmpty && snap.libHandleId == nil {
                    return
                }
            }
        }

        ownerState.ingestManager.rebindActiveWindow(appState: targetState)
        lastHTTPBindSnapshot = HTTPBindSnapshot(
            ownerSessionId: ownerId,
            sourceSessionId: targetState.windowSessionId,
            canonicalLibraryPath: targetPath,
            libHandleId: targetLibId
        )
    }

    private func bindActiveStateForwarding(to state: AppState) {
        activeStateForwardCancellable?.cancel()
        activeSelectionForwardCancellable?.cancel()
        activeCloudSyncForwardCancellable?.cancel()
        activeToastHudForwardCancellable?.cancel()
        activePrimaryFollowCancellable?.cancel()
        lastCommandMenuSnapshot = CommandMenuSnapshot(from: state)
        activeStateForwardCancellable = state.objectWillChange
            .sink { [weak self] _ in
                self?.scheduleCommandMenuSnapshotCheck()
            }
        activeSelectionForwardCancellable = state.selectionState.objectWillChange
            .sink { [weak self] _ in
                self?.scheduleCommandMenuSnapshotCheck()
            }
        activeCloudSyncForwardCancellable = state.cloudSync.objectWillChange
            .sink { [weak self] _ in
                self?.scheduleCommandMenuSnapshotCheck()
            }
        activeToastHudForwardCancellable = state.toastHud.objectWillChange
            .sink { [weak self] _ in
                self?.scheduleCommandMenuSnapshotCheck()
            }
        activePrimaryFollowCancellable = state.selectionState.$primarySelectedIndex
            .removeDuplicates()
            .sink { [weak self] nextPrimary in
                guard let self,
                      self.detachedStageFollowsSelection,
                      self.isDetachedLightboxOpen, self.activeAppState.review.lightboxIDs == nil,
                      !PrivacyVaultController.shared.isPrivacyShieldActive,
                      let nextPrimary,
                      !self.activeAppState.isItemHiddenInLockedVault(itemIdx: nextPrimary)
                else { return }
                if self._detachedLightboxItemIdx != nextPrimary {
                    self._detachedLightboxItemIdx = nextPrimary
                }
            }
    }

    /// Coalesces `objectWillChange` pulses onto the next main runloop turn (after `@Published`
    /// storage has settled) and notifies `TroveMainScene` only when the coarse menu snapshot changes.
    private func scheduleCommandMenuSnapshotCheck() {
        guard !commandMenuSyncScheduled else { return }
        commandMenuSyncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.commandMenuSyncScheduled = false
            let next = CommandMenuSnapshot(from: self.activeAppState)
            if next != self.lastCommandMenuSnapshot {
                self.lastCommandMenuSnapshot = next
                self.objectWillChange.send()
            }
        }
    }

    private func openFallbackAppKitWindow(sessionId: UUID, appState: AppState) {
        let hosting = NSHostingController(
            rootView: ContentView(appState: appState)
                .onAppear {
                    WorkspaceWindowManager.shared.consumePendingInitialLibraryIfNeeded(for: sessionId)
                }
        )
        let win = NSWindow(
            contentRect: NSRect(x: 110, y: 110, width: 1380, height: 880),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Trove"
        win.identifier = NSUserInterfaceItemIdentifier("library-fallback-\(sessionId.uuidString)")
        win.toolbarStyle = .unified
        win.titlebarSeparatorStyle = .none
        win.isReleasedWhenClosed = false
        win.contentViewController = hosting
        attachWindow(win, for: sessionId)
        win.makeKeyAndOrderFront(nil)
        NSApp.troveActivate()
    }

    private func openFallbackLibraryManagerWindow() {
        let hosting = NSHostingController(
            rootView: LibraryManagerWindowRoot(windowManager: self)
        )
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = TroveL10n.t("libmgr.title", fallback: "资源库管理")
        win.identifier = NSUserInterfaceItemIdentifier(Self.libraryManagerWindowID)
        win.toolbarStyle = .unified
        win.titlebarSeparatorStyle = .none
        win.backgroundColor = TroveGlassTokens.canvasNSColor
        win.contentMinSize = NSSize(width: 700, height: 480)
        win.isReleasedWhenClosed = false
        win.contentViewController = hosting
        registerLibraryManagerWindow(win)
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp?.troveActivate()
    }
}

// MARK: - Window Focus & Close Lifecycle Bridge

struct WindowSessionLifecycleBridge: NSViewRepresentable {
    let appState: AppState

    @MainActor
    final class Coordinator: NSObject {
        weak var observedWindow: NSWindow?
        var sessionId: UUID?
        private let tokenLock = NSLock()
        nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []

        func attach(to win: NSWindow, sessionId: UUID) {
            let wid = win.identifier?.rawValue.lowercased() ?? ""
            guard !wid.contains("detached-stage") else { return }
            if observedWindow === win && self.sessionId == sessionId {
                return
            }
            detach()
            observedWindow = win
            self.sessionId = sessionId
            DispatchQueue.main.async { [weak self, weak win] in
                guard let win, self?.observedWindow === win, self?.sessionId == sessionId else { return }
                WorkspaceWindowManager.shared.attachWindow(win, for: sessionId)
            }

            let nc = NotificationCenter.default
            let becomeKey = nc.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: win,
                queue: .main
            ) { [weak win] _ in
                MainActor.assumeIsolated {
                    WorkspaceWindowManager.shared.noteWindowActivated(sessionId: sessionId, window: win)
                }
            }
            let becomeMain = nc.addObserver(
                forName: NSWindow.didBecomeMainNotification,
                object: win,
                queue: .main
            ) { [weak win] _ in
                MainActor.assumeIsolated {
                    WorkspaceWindowManager.shared.noteWindowActivated(sessionId: sessionId, window: win)
                }
            }
            tokenLock.withLock {
                tokens = [becomeKey, becomeMain]
            }
        }

        func windowWillClose() {
            guard let sessionId else { return }
            detach()
            WorkspaceWindowManager.shared.closeSession(sessionId)
        }

        func detach() {
            let toRemove: [NSObjectProtocol] = tokenLock.withLock {
                let copy = tokens
                tokens.removeAll()
                return copy
            }
            let nc = NotificationCenter.default
            for t in toRemove {
                nc.removeObserver(t)
            }
            observedWindow = nil
            sessionId = nil
        }

        deinit {
            let toRemove: [NSObjectProtocol] = tokenLock.withLock {
                let copy = tokens
                tokens.removeAll()
                return copy
            }
            let nc = NotificationCenter.default
            for t in toRemove {
                nc.removeObserver(t)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> TroveSafeWindowObserverView {
        let v = TroveSafeWindowObserverView(frame: .zero)
        v.onWindowWillClose = { [weak coordinator = context.coordinator] in
            coordinator?.windowWillClose()
        }
        return v
    }

    func updateNSView(_ nsView: TroveSafeWindowObserverView, context: Context) {
        let sid = appState.windowSessionId
        nsView.onWindowChanged = { [weak coordinator = context.coordinator] win in
            if let win {
                coordinator?.attach(to: win, sessionId: sid)
            } else {
                coordinator?.detach()
            }
        }
        if let win = nsView.liveWindow {
            context.coordinator.attach(to: win, sessionId: sid)
        } else {
            context.coordinator.detach()
        }
    }

    static func dismantleNSView(_ nsView: TroveSafeWindowObserverView, coordinator: Coordinator) {
        nsView.teardownObserver()
        coordinator.detach()
    }
}

// MARK: - Director Dual-Screen Titlebar Follow-Selection Toggle Pill (v0.9.5)

private struct DetachedFollowSelectionAccessoryView: View {
    @ObservedObject var windowManager: WorkspaceWindowManager

    var body: some View {
        let following = windowManager.detachedStageFollowsSelection
        Button {
            windowManager.toggleDetachedStageFollowSelection()
        } label: {
            HStack(spacing: 4.5) {
                Image(systemName: following ? "link" : "lock.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                Text(
                    following
                        ? TroveL10n.t("detached.v095.pill.following", fallback: "跟随主墙选区")
                        : TroveL10n.t("detached.v095.pill.locked", fallback: "已锁定画面")
                )
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
            }
            .foregroundStyle(following ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                following ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.08),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        following ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.14),
                        lineWidth: 0.65
                    )
                    .allowsHitTesting(false)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .padding(.trailing, 8)
        .help(
            following
                ? TroveL10n.t("detached.v095.pill.following_help", fallback: "导演双屏同步中：主墙切换选区会实时推送至本副屏（点按锁定当前画面）")
                : TroveL10n.t("detached.v095.pill.locked_help", fallback: "当前副屏画面已锁定（点按恢复跟随主墙选区）")
        )
        .accessibilityLabel(
            following
                ? TroveL10n.t("detached.v095.pill.following", fallback: "跟随主墙选区")
                : TroveL10n.t("detached.v095.pill.locked", fallback: "已锁定画面")
        )
    }
}
