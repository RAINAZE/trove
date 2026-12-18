import AppKit
import CoreSpotlight
import CTroveFFI
import Foundation
import SwiftUI

#if !TROVE_VERIFY
@main
enum TroveNativeEntryPoint {
    static func main() {
        // In-place zero-GUI MCP 2.0 stdio mode: enters Rust JSON-RPC 2.0 loop BEFORE NSApplication
        // or WindowServer initializes (zero Dock bounce, zero window, zero extra bundle binary).
        if CommandLine.arguments.dropFirst().contains("--mcp") {
            let code: Int32 = CommandLine.unsafeArgv.withMemoryRebound(
                to: UnsafePointer<CChar>?.self,
                capacity: Int(CommandLine.argc)
            ) { argvPtr in
                trove_mcp_run_stdio(CommandLine.argc, argvPtr)
            }
            Foundation.exit(code)
        }
        LegacyDefaultsMigrator.migrateIfNeeded()
        TroveNativeApp.main()
    }
}
#endif

@MainActor
final class TroveAppDelegate: NSObject, NSApplicationDelegate {
    static var initialArgLib: String?
    #if TROVE_VERIFY
    static var liveUITestOutDir: String?
    static var liveUITestRunner: ((String, AppState) -> Void)?
    #endif

    var appState: AppState {
        WorkspaceWindowManager.shared.primaryAppState
    }

    private var hasFinishedLaunching: Bool = false
    private var pendingExternalURLs: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.troveActivate()
        let st = appState
        #if TROVE_VERIFY
        if Self.liveUITestOutDir != nil {
            st.isLiveUITestMode = true
        }
        #endif
        st.applyAppearance()
        st.applyAppIcon()
        _ = FontActivationService.shared.reconcileStaleSessionOnLaunch()
        let initialCandidateLib = st.resolveInitialLibraryPath(cliPath: Self.initialArgLib)
        let triggeredCrashLoopRecovery = LaunchSentinel.shared.recordLaunchStart(lastLibraryPath: initialCandidateLib)
        if triggeredCrashLoopRecovery {
            st.isSafeModeActive = true
        }
        let safeMode = st.isSafeModeActive
        Task.detached(priority: .background) {
            TrovePaths.cleanupStaleClipboardStaging()
            TrovePaths.applyBackupExclusionsIfNeeded()
            let statePath = TrovePaths.stateRoot().path
            TroveDiagnostics.shared.log(
                "Startup hygiene ready (stateDir=\(statePath), safeMode=\(safeMode))",
                level: .info,
                category: .app
            )
        }
        if safeMode {
            TroveDiagnostics.shared.log(
                "Safe Mode active: skipping auto-open library and pausing background HTTP/Watch startup.",
                level: .warning,
                category: .app
            )
        }
        #if TROVE_VERIFY
        SystemServicesProvider.shared.install(refreshDynamicServices: false)
        if Self.liveUITestOutDir == nil && !safeMode {
            st.ingestManager.shouldAutoStartHTTP = true
            st.ingestManager.startIfNeeded()
        }
        #else
        SystemServicesProvider.shared.install(refreshDynamicServices: true)
        if !safeMode {
            st.ingestManager.shouldAutoStartHTTP = true
            st.ingestManager.startIfNeeded()
            TroveUpdateChecker.shared.startBackgroundScheduleIfEnabled()
        }
        #endif
        CoreSpotlightIndexer.shared.startObserving()
        ExternalEditWatcher.shared.startObserving()
        let hasPendingLibraryOpen = pendingExternalURLs.contains { url in
            if TroveURLSchemeRouter.isTroveURL(url) {
                return (url.host ?? "").lowercased() == "open"
            }
            return url.isFileURL && AppState.detectLibraryKind(url.path) != nil
        }
        if !hasPendingLibraryOpen {
            if !safeMode {
                if let lib = st.resolveInitialLibraryPath(cliPath: Self.initialArgLib) {
                    st.openLibrary(path: lib)
                }
            } else if let explicitCLI = Self.initialArgLib, AppState.detectLibraryKind(explicitCLI) != nil {
                st.openLibrary(path: explicitCLI)
            }
        }
        hasFinishedLaunching = true
        if !pendingExternalURLs.isEmpty {
            let queued = pendingExternalURLs
            pendingExternalURLs.removeAll()
            handleExternalURLs(queued)
        }
        DispatchQueue.main.async {
            LaunchSentinel.shared.scheduleStableClearance(delaySeconds: LaunchSentinel.defaultStableClearanceSeconds)
        }
        #if TROVE_VERIFY
        if let outDir = Self.liveUITestOutDir {
            Self.liveUITestRunner?(outDir, st)
        }
        #endif
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard hasFinishedLaunching else {
            pendingExternalURLs.append(contentsOf: urls)
            return
        }
        handleExternalURLs(urls)
    }

    func application(
        _ application: NSApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        if TroveHandoffController.shared.handleIncomingUserActivity(userActivity) {
            return true
        }
        return CoreSpotlightIndexer.shared.handleUserActivity(userActivity)
    }

    private func handleExternalURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }

        let schemeURLs = urls.filter { TroveURLSchemeRouter.isTroveURL($0) }
        for url in schemeURLs {
            TroveURLSchemeRouter.handle(url)
        }

        if let dir = urls.first(where: { $0.isFileURL && AppState.detectLibraryKind($0.path) != nil }) {
            let active = WorkspaceWindowManager.shared.activeAppState
            if active.libHandle != nil && active.libraryPath != dir.path {
                _ = WorkspaceWindowManager.shared.openNewWindow(libraryPath: dir.path)
            } else {
                active.openLibrary(path: dir.path)
            }
        }

        let packURLs = urls.filter { $0.isFileURL && TroveAssetPackHandler.isAssetPackURL($0) }
        if !packURLs.isEmpty {
            TroveAssetPackHandler.handleOpenedPackURLs(packURLs)
        }

        // Ordinary media files or folders dropped onto Dock icon / opened via Finder "Open With"
        let mediaURLs = urls.filter { url in
            guard url.isFileURL,
                  !TroveURLSchemeRouter.isTroveURL(url),
                  AppState.detectLibraryKind(url.path) == nil,
                  !TroveAssetPackHandler.isAssetPackURL(url)
            else { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }
        guard !mediaURLs.isEmpty else { return }
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return }

        let active = WorkspaceWindowManager.shared.activeAppState
        if let win = WorkspaceWindowManager.shared.existingMainLibraryWindow(includeMiniaturized: true) {
            if win.isMiniaturized { win.deminiaturize(nil) }
            win.makeKeyAndOrderFront(nil)
            NSApp.troveActivate()
        }

        if active.libHandle != nil {
            guard active.guardWritableForLibraryMutation() else { return }
            let targetFolderId: String? = {
                if case .folder(let fid) = active.scope {
                    let isReadOnlyPhysicalInPlace = (active.libraryKind == .inPlaceFolder)
                        && (active.flatFolders.first(where: { $0.id == fid })?.isPhysicalFS == true)
                    return isReadOnlyPhysicalInPlace ? nil : fid
                }
                return nil
            }()
            active.importExternalURLs(mediaURLs, targetFolderId: targetFolderId, preserveFolderStructure: true)
        } else if mediaURLs.count == 1 {
            let stdURL = mediaURLs[0].standardizedFileURL
            let path = stdURL.path
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                WorkspaceWindowManager.shared.pendingInPlaceMountPath = path
                active.openSetupWizardWithMountURL(stdURL)
            } else {
                active.showToast(
                    TroveL10n.f("day0.drop.import_ready_toast", fallback: "已就绪 %lld 项素材，新建资源库后将自动导入", 1),
                    severity: .info
                )
                active.openSetupWizardWithImportURLs([stdURL])
            }
        } else {
            let stdURLs = mediaURLs.map(\.standardizedFileURL)
            active.showToast(
                TroveL10n.f("day0.drop.import_ready_toast", fallback: "已就绪 %lld 项素材，新建资源库后将自动导入", stdURLs.count),
                severity: .info
            )
            active.openSetupWizardWithImportURLs(stdURLs)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        TroveDiagnostics.shared.log("Application terminating; unregistering temporary session fonts, flushing metadata & checkpointing WAL.", level: .info, category: .app)
        LaunchSentinel.shared.markCleanTermination()
        ExternalEditWatcher.shared.stopAll()
        TroveUpdateChecker.shared.stopBackgroundSchedule()
        _ = FontActivationService.shared.unregisterAllOnTerminate()
        WorkspaceWindowManager.shared.shutdownAllSessionsForTermination()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        #if TROVE_VERIFY
        return true
        #else
        let mgr = WorkspaceWindowManager.shared
        return !mgr.keepMenuBarResident && !mgr.hasAnyActiveLongRunningTasks
        #endif
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let mgr = WorkspaceWindowManager.shared
        if let win = mgr.existingMainLibraryWindow(includeMiniaturized: true) {
            if !flag || win.isMiniaturized {
                if win.isMiniaturized {
                    win.deminiaturize(nil)
                }
                win.makeKeyAndOrderFront(nil)
                NSApp.troveActivate()
            }
        } else {
            // Reopen the preferred main library session whenever no live library window exists
            // (including when only Settings, Library Manager, or a detached-stage window remains open).
            mgr.openWindowInvoker?(mgr.preferredMainWindowSessionId)
            NSApp.troveActivate()
        }
        return true
    }
}

@MainActor
private enum TroveNativeAppBootstrap {
    static func parseInitialArgLibIfNeeded() {
        LegacyDefaultsMigrator.migrateIfNeeded()
        #if !TROVE_VERIFY
        let args = CommandLine.arguments
        TroveAppDelegate.initialArgLib = args.dropFirst().first {
            !$0.hasPrefix("-") && AppState.detectLibraryKind($0) != nil
        }
        #endif
    }
}

@available(macOS 15.0, *)
private struct TroveLibraryManagerScene15: Scene {
    @ObservedObject var windowManager: WorkspaceWindowManager

    var body: some Scene {
        Window(
            TroveL10n.t("libmgr.title", fallback: "资源库管理"),
            id: WorkspaceWindowManager.libraryManagerWindowID
        ) {
            LibraryManagerWindowRoot(windowManager: windowManager)
        }
        .defaultSize(width: 820, height: 580)
        .windowToolbarStyle(.unified(showsTitle: true))
        .windowResizability(.contentMinSize)
        .troveSuppressLaunchAndRestoration()
    }
}

private struct TroveLibraryManagerSceneLegacy: Scene {
    @ObservedObject var windowManager: WorkspaceWindowManager

    var body: some Scene {
        Window(
            TroveL10n.t("libmgr.title", fallback: "资源库管理"),
            id: WorkspaceWindowManager.libraryManagerWindowID
        ) {
            LibraryManagerWindowRoot(windowManager: windowManager)
        }
        .defaultSize(width: 820, height: 580)
        .windowToolbarStyle(.unified(showsTitle: true))
        .windowResizability(.contentMinSize)
    }
}

@available(macOS 15.0, *)
private struct TroveNativeApp15: App {
    @NSApplicationDelegateAdaptor(TroveAppDelegate.self) var appDelegate

    init() {
        TroveNativeAppBootstrap.parseInitialArgLibIfNeeded()
    }

    var body: some Scene {
        TroveMainScene(
            windowManager: WorkspaceWindowManager.shared,
            libraryManagerScene: TroveLibraryManagerScene15(windowManager: WorkspaceWindowManager.shared)
        )
    }
}

private struct TroveNativeAppLegacy: App {
    @NSApplicationDelegateAdaptor(TroveAppDelegate.self) var appDelegate

    init() {
        TroveNativeAppBootstrap.parseInitialArgLibIfNeeded()
    }

    var body: some Scene {
        TroveMainScene(
            windowManager: WorkspaceWindowManager.shared,
            libraryManagerScene: TroveLibraryManagerSceneLegacy(windowManager: WorkspaceWindowManager.shared)
        )
    }
}

struct TroveNativeApp: App {
    @NSApplicationDelegateAdaptor(TroveAppDelegate.self) var appDelegate

    init() {
        TroveNativeAppBootstrap.parseInitialArgLibIfNeeded()
    }

    static func main() {
        if #available(macOS 15.0, *) {
            TroveNativeApp15.main()
        } else {
            TroveNativeAppLegacy.main()
        }
    }

    var body: some Scene {
        TroveMainScene(
            windowManager: WorkspaceWindowManager.shared,
            libraryManagerScene: TroveLibraryManagerSceneLegacy(windowManager: WorkspaceWindowManager.shared)
        )
    }
}

private struct WorkspaceWindowSceneRoot: View {
    @Binding var sessionId: UUID
    let windowManager: WorkspaceWindowManager
    let openWindowAction: (UUID) -> Void
    let openLibraryManagerAction: () -> Void
    @ObservedObject private var onboarding = FirstRunOnboardingController.shared
    @ObservedObject private var launchSentinel = LaunchSentinel.shared

    var body: some View {
        let currentId = sessionId
        let sessionState = windowManager.session(for: currentId)
        ContentView(appState: sessionState)
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                _ = CoreSpotlightIndexer.shared.handleUserActivity(activity)
            }
            .onContinueUserActivity(CSQueryContinuationActionType) { activity in
                _ = CoreSpotlightIndexer.shared.handleUserActivity(activity)
            }
            .onContinueUserActivity(TroveHandoffController.inspectAssetActivityType) { activity in
                _ = TroveHandoffController.shared.handleIncomingUserActivity(activity)
            }
            .onContinueUserActivity(TroveHandoffController.browseScopeActivityType) { activity in
                _ = TroveHandoffController.shared.handleIncomingUserActivity(activity)
            }
            .sheet(
                isPresented: Binding(
                    get: {
                        launchSentinel.isRecoverySheetPresented
                            && sessionState.windowSessionId == windowManager.activeSessionId
                            && !PrivacyVaultController.shared.isPrivacyShieldActive
                    },
                    set: { next in
                        if !next {
                            launchSentinel.isRecoverySheetPresented = false
                        }
                    }
                )
            ) {
                LaunchRecoveryCapsuleView(
                    appState: sessionState,
                    sentinel: launchSentinel,
                    onContinueInSafeMode: {
                        launchSentinel.isRecoverySheetPresented = false
                    },
                    onAttemptNormalOpen: { targetPath in
                        launchSentinel.clearRecoveryAndSentinel()
                        sessionState.isSafeModeActive = false
                        sessionState.ingestManager.shouldAutoStartHTTP = true
                        sessionState.ingestManager.startIfNeeded()
                        if let lib = targetPath ?? sessionState.resolveInitialLibraryPath(cliPath: nil) {
                            sessionState.openLibrary(path: lib)
                        }
                    }
                )
            }
            .sheet(
                isPresented: Binding(
                    get: {
                        onboarding.isPresented
                            && !launchSentinel.isRecoverySheetPresented
                            && sessionState.windowSessionId == windowManager.activeSessionId
                            && !PrivacyVaultController.shared.isPrivacyShieldActive
                    },
                    set: { next in
                        if !next {
                            onboarding.markCompletedAndDismiss()
                        }
                    }
                ),
                onDismiss: {
                    onboarding.consumePendingPostDismissAction()
                }
            ) {
                FirstRunOnboardingSheet(appState: sessionState) {
                    onboarding.markCompletedAndDismiss()
                }
            }
            .onAppear {
                windowManager.openWindowInvoker = openWindowAction
                windowManager.registerOpenLibraryManagerInvoker(openLibraryManagerAction)
                windowManager.consumePendingInitialLibraryIfNeeded(for: currentId)
                onboarding.presentOnFirstLaunchIfNeeded(appState: sessionState)
                launchSentinel.scheduleStableClearance(delaySeconds: LaunchSentinel.defaultStableClearanceSeconds)
                if sessionState.windowSessionId != currentId {
                    let canonicalId = sessionState.windowSessionId
                    DispatchQueue.main.async {
                        if sessionId != canonicalId {
                            sessionId = canonicalId
                        }
                    }
                }
            }
            .troveOnChange(of: sessionId) { _, nextId in
                let resolved = windowManager.session(for: nextId)
                if resolved.windowSessionId != nextId {
                    let canonicalId = resolved.windowSessionId
                    DispatchQueue.main.async {
                        if sessionId != canonicalId {
                            sessionId = canonicalId
                        }
                    }
                }
            }
    }
}

private struct TroveMainScene<LibraryManagerScene: Scene>: Scene {
    @ObservedObject var windowManager: WorkspaceWindowManager
    let libraryManagerScene: LibraryManagerScene
    @ObservedObject var floatingMoodboard = FloatingMoodboardController.shared
    @ObservedObject var updateChecker = TroveUpdateChecker.shared
    @ObservedObject var privacyVault = PrivacyVaultController.shared
    @Environment(\.openWindow) private var openWindow

    private var appState: AppState {
        windowManager.activeAppState
    }

    private var isPrivacyShieldActive: Bool {
        privacyVault.isPrivacyShieldActive
    }

    private var hasActiveStageOverlay: Bool {
        appState.lightboxItemIdx != nil
            || appState.compareItemIndices != nil
            || appState.surveyItemIndices != nil
    }

    private var isNonWallWorkspaceScope: Bool {
        appState.scope.isNonWallScope || appState.isFaceGrid
    }

    private var peopleInteractive: Bool {
        !isPrivacyShieldActive && appState.libHandle != nil && !hasActiveStageOverlay
            && appState.isPeopleCanvas && !appState.peopleBrowseState.reviewing
            && !appState.showQuickJump && !appState.showShortcutCheatSheet
            && NSApp.keyWindow?.sheetParent == nil && NSApp.keyWindow?.attachedSheet == nil
    }

    private var isWallCanvasInteractive: Bool {
        !isPrivacyShieldActive && appState.libHandle != nil && !hasActiveStageOverlay && !isNonWallWorkspaceScope
    }

    private var primaryMenuBarResidentBinding: Binding<Bool> {
        Binding(
            get: { windowManager.keepMenuBarResident },
            set: { newValue in
                // Guard against macOS MenuBarExtra KVO echo-backs (`_NSSetBoolValueAndNotify` ->
                // `observeValue` -> `Binding.set` with the unchanged boolean), which otherwise
                // re-trigger `@Published` `objectWillChange` -> `AppGraph.graphDidChange()` in an
                // infinite 100% CPU main-thread loop on launch.
                guard windowManager.keepMenuBarResident != newValue else { return }
                DispatchQueue.main.async {
                    guard windowManager.keepMenuBarResident != newValue else { return }
                    windowManager.setKeepMenuBarResident(newValue)
                }
            }
        )
    }

    var body: some Scene {
        WindowGroup("Trove", id: "library", for: UUID.self) { $sessionId in
            WorkspaceWindowSceneRoot(
                sessionId: $sessionId,
                windowManager: windowManager,
                openWindowAction: { id in
                    openWindow(id: "library", value: id)
                },
                openLibraryManagerAction: {
                    openWindow(id: WorkspaceWindowManager.libraryManagerWindowID)
                }
            )
        } defaultValue: {
            WorkspaceWindowManager.shared.claimInitialWindowSessionId()
        }
        .defaultSize(width: 1380, height: 880)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            CommandGroup(after: .appInfo) {
                if TroveUpdateChecker.isUpdateFeedConfigured {
                    Button(TroveL10n.t("menu.check_updates", fallback: "检查更新…")) {
                        updateChecker.triggerInteractiveCheck()
                    }
                    .disabled(updateChecker.isBusy)
                }
            }

            CommandGroup(replacing: .newItem) {
                Button(TroveL10n.t("menu.new_library", fallback: "新建资源库…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.openSetupWizard(.create)
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(isPrivacyShieldActive)

                Button(TroveL10n.t("menu.new_window", fallback: "新建独立窗口")) {
                    guard !isPrivacyShieldActive else { return }
                    let seedPath = appState.libraryPath.isEmpty ? nil : appState.libraryPath
                    _ = windowManager.openNewWindow(libraryPath: seedPath)
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(isPrivacyShieldActive)

                Menu(TroveL10n.t("menu.detach_stage", fallback: "在独立副窗打开…")) {
                    Button(TroveL10n.t("menu.detach_lightbox", fallback: "副屏灯箱")) {
                        guard !isPrivacyShieldActive else { return }
                        windowManager.prepareDetachedLightbox(for: appState)
                        openWindow(id: "detached-stage", value: DetachedStageRequest(kind: .lightbox))
                    }
                    .disabled(isPrivacyShieldActive || appState.libHandle == nil || (appState.lightboxItemIdx == nil && appState.primarySelectedIndex == nil && windowManager.detachedLightboxItemIdx == nil))

                    Button(TroveL10n.t("menu.detach_compare", fallback: "副屏对比审片")) {
                        guard !isPrivacyShieldActive else { return }
                        windowManager.prepareDetachedCompare(for: appState)
                        openWindow(id: "detached-stage", value: DetachedStageRequest(kind: .compare))
                    }
                    .disabled(isPrivacyShieldActive || appState.libHandle == nil || (appState.compareItemIndices == nil && appState.selectedItemIndices.isEmpty && (windowManager.detachedCompareIndices?.isEmpty ?? true)))

                    Button(TroveL10n.t("menu.detach_moodboard", fallback: "副屏情绪板")) {
                        guard !isPrivacyShieldActive else { return }
                        openWindow(id: "detached-stage", value: DetachedStageRequest(kind: .moodboard))
                    }
                    .disabled(isPrivacyShieldActive || appState.libHandle == nil)

                    Divider()

                    Toggle(
                        TroveL10n.t("detached.v095.follow_menu", fallback: "副屏跟随主墙选区"),
                        isOn: Binding(
                            get: { windowManager.detachedStageFollowsSelection },
                            set: { next in
                                if windowManager.detachedStageFollowsSelection != next {
                                    windowManager.toggleDetachedStageFollowSelection()
                                }
                            }
                        )
                    )
                    .disabled(isPrivacyShieldActive)
                }
                .disabled(isPrivacyShieldActive)

                Divider()

                Button(TroveL10n.t("menu.manage_libraries", fallback: "管理资源库…")) {
                    guard !isPrivacyShieldActive else { return }
                    windowManager.registerOpenLibraryManagerInvoker {
                        openWindow(id: WorkspaceWindowManager.libraryManagerWindowID)
                    }
                    appState.openLibraryManager()
                }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(isPrivacyShieldActive)

                Button(TroveL10n.t("menu.open_library", fallback: "打开资源库…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.openLibraryPanel()
                }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(isPrivacyShieldActive)

                Button(TroveL10n.t("menu.open_library_new_window", fallback: "在新窗口打开资源库…")) {
                    guard !isPrivacyShieldActive else { return }
                    windowManager.openLibraryInNewWindowPanel()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(isPrivacyShieldActive)

                Button(TroveL10n.t("menu.mount_inplace", fallback: "挂载本地文件夹…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.openSetupWizard(.mountInPlace)
                }
                .keyboardShortcut("o", modifiers: [.command, .option])
                .disabled(isPrivacyShieldActive)

                Button(TroveL10n.t("menu.mount_apple_photos", fallback: "挂载 Apple 照片…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.openSetupWizard(.mountApplePhotos)
                }
                .disabled(isPrivacyShieldActive)

                Button(TroveL10n.t("menu.import_apple_photos", fallback: "从 Apple 照片导入相簿…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.showApplePhotosImportSheet = true
                }
                .disabled(isPrivacyShieldActive || appState.libHandle == nil || appState.libraryKind != .troveManaged || appState.isApplePhotosLibrary || !appState.isWritable)

                Button(TroveL10n.t("menu.migrate_eagle", fallback: "从 Eagle 资源库迁移…")) {
                    guard !isPrivacyShieldActive else { return }
                    let preselected: String? = (appState.libraryKind == .eagleLegacy && !appState.libraryPath.isEmpty)
                        ? appState.libraryPath
                        : appState.recentLibraries.first(where: { $0.resolvedKind == .eagleLegacy })?.path
                    appState.openSetupWizard(.migrate(preselectedSource: preselected))
                }
                .disabled(isPrivacyShieldActive)

                Menu(TroveL10n.t("menu.recent_libraries", fallback: "最近打开")) {
                    if appState.recentLibraries.isEmpty {
                        Text(TroveL10n.t("menu.recent_empty", fallback: "无最近记录"))
                    } else {
                        let orderedRecents = appState.recentLibraries.filter(\.pinned)
                            + appState.recentLibraries.filter { !$0.pinned }
                        ForEach(orderedRecents.prefix(12)) { rec in
                            let badge = rec.isApplePhotos
                                ? TroveL10n.t("libmgr.badge.apple_photos", fallback: "Apple 照片")
                                : rec.resolvedKind.badgeLabel
                            Button("\(rec.name) · \(badge)") {
                                guard !isPrivacyShieldActive else { return }
                                appState.openLibrary(path: rec.path)
                            }
                        }
                        if appState.recentLibraries.count > 12 {
                            Divider()
                            Button(TroveL10n.t("menu.manage_libraries", fallback: "管理资源库…")) {
                                guard !isPrivacyShieldActive else { return }
                                windowManager.registerOpenLibraryManagerInvoker {
                                    openWindow(id: WorkspaceWindowManager.libraryManagerWindowID)
                                }
                                appState.openLibraryManager()
                            }
                        }
                    }
                }
                .disabled(isPrivacyShieldActive)

                Divider()

                Button(TroveL10n.t("menu.import_files", fallback: "导入文件或文件夹…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.importFilesPanel()
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                .disabled(isPrivacyShieldActive || appState.libHandle == nil || !appState.isWritable)

                Button(TroveL10n.t("menu.export_assets", fallback: "导出选中素材…")) {
                    guard !isPrivacyShieldActive else { return }
                    if appState.selectedItemIndices.isEmpty && !appState.shelfItemIds.isEmpty {
                        appState.openExportSheet(itemIds: appState.shelfItemIds)
                    } else {
                        appState.openExportSheet()
                    }
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(isPrivacyShieldActive || appState.libHandle == nil || (appState.selectedItemIndices.isEmpty && appState.shelfItemIds.isEmpty) || appState.isInPlaceOfflineReadOnly)

                Button(
                    appState.isInPlaceLibrary
                        ? TroveL10n.t("menu.new_virtual_collection", fallback: "新建虚拟合集…")
                        : TroveL10n.t("menu.new_folder", fallback: "新建文件夹…")
                ) {
                    guard !isPrivacyShieldActive else { return }
                    appState.newFolderParentId = nil
                    appState.newFolderNameDraft = ""
                    appState.showNewFolderSheet = true
                }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(isPrivacyShieldActive || appState.libHandle == nil || !appState.isWritable)

                Button(TroveL10n.t("toolbar.menu.new_smart_folder", fallback: "新建智能文件夹…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.openBatchSheet(.smartFolderEditor(editingId: nil))
                }
                .disabled(isPrivacyShieldActive || appState.libHandle == nil || !appState.isWritable)

                Divider()

                Button(TroveL10n.t("menu.find_duplicates", fallback: "查找重复与相似素材…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.openBatchSheet(.duplicates)
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(isPrivacyShieldActive || appState.libHandle == nil)

                Button(TroveL10n.t("menu.maintenance", fallback: "库快照与缺失文件修复…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.openBatchSheet(.maintenance)
                }
                .disabled(isPrivacyShieldActive || appState.libHandle == nil)

                if appState.libHandle != nil && appState.libraryKind == .troveManaged {
                    Button(
                        appState.isFileProviderCloudLibrary
                            ? TroveL10n.t("icloud.action.move_to_local", fallback: "移回本地磁盘…")
                            : TroveL10n.t("icloud.action.move_to_icloud", fallback: "移至 iCloud Drive…")
                    ) {
                        guard !isPrivacyShieldActive else { return }
                        appState.openBatchSheet(.cloudMove)
                    }
                    .disabled(isPrivacyShieldActive || appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty)
                }

                Button(TroveL10n.t("icloud.action.sync_settings", fallback: "iCloud 与同步设置…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.openSettings(tab: .sync)
                }
                .disabled(isPrivacyShieldActive)

                Button(TroveL10n.t("menu.ingest_and_mcp", fallback: "采集与监控设置…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.openSettings(tab: .ingest)
                }
                .disabled(isPrivacyShieldActive)

                Button(TroveL10n.t("menu.mcp_settings", fallback: "MCP 与 AI 接入设置…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.openSettings(tab: .mcp)
                }
                .disabled(isPrivacyShieldActive)

                Button(
                    appState.isInPlaceLibrary
                        ? TroveL10n.t("menu.rescan_inplace", fallback: "立即扫描对账")
                        : TroveL10n.t("menu.reload_library", fallback: "刷新资源库")
                ) {
                    guard !isPrivacyShieldActive else { return }
                    if appState.isInPlaceLibrary {
                        appState.triggerInPlaceRescan()
                    } else {
                        appState.reloadLibrary()
                    }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(isPrivacyShieldActive || appState.libHandle == nil)
            }

            CommandGroup(replacing: .undoRedo) {
                Button(appState.undoMenuTitle) {
                    guard !isPrivacyShieldActive else { return }
                    if ClipboardService.isTextInputFirstResponder() {
                        ClipboardService.handleUndoCommand(appState: appState)
                        return
                    }
                    if appState.scope == .moodboards {
                        NotificationCenter.default.post(name: .troveMoodboardUndoRequested, object: NSApp.keyWindow)
                        return
                    }
                    if appState.reviewingTask { appState.stepTaskHistory(false); return }
                    guard appState.canUndo else { return }
                    appState.undoLast()
                }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(isPrivacyShieldActive)

                Button(appState.redoMenuTitle) {
                    guard !isPrivacyShieldActive else { return }
                    if ClipboardService.isTextInputFirstResponder() {
                        ClipboardService.handleRedoCommand(appState: appState)
                        return
                    }
                    if appState.scope == .moodboards {
                        NotificationCenter.default.post(name: .troveMoodboardRedoRequested, object: NSApp.keyWindow)
                        return
                    }
                    if appState.reviewingTask { appState.stepTaskHistory(true); return }
                    guard appState.canRedo, appState.supportsRedo else { return }
                    appState.redoLast()
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(isPrivacyShieldActive)
            }

            CommandMenu(TroveL10n.t("menu.assets_title", fallback: "素材")) {
                Button(TroveL10n.t("menu.view_lightbox", fallback: "查看大图")) {
                    guard !isPrivacyShieldActive else { return }
                    if let p = appState.primarySelectedIndex {
                        appState.openLightbox(itemIdx: p)
                    }
                }
                .disabled(isPrivacyShieldActive || appState.primarySelectedIndex == nil)

                Button(TroveL10n.termQuickLook) {
                    guard !isPrivacyShieldActive else { return }
                    appState.toggleQuickLook()
                }
                .keyboardShortcut("y", modifiers: .command)
                .disabled(isPrivacyShieldActive || appState.libHandle == nil)

                Button(TroveL10n.t("menu.open_default_app", fallback: "用默认应用打开")) {
                    guard !isPrivacyShieldActive else { return }
                    let targets = appState.selectedItemIndices.isEmpty
                        ? (appState.primarySelectedIndex.map { [$0] } ?? [])
                        : Array(appState.selectedItemIndices.prefix(8))
                    ExternalEditWatcher.shared.watchOpenedItems(appState: appState, indices: targets)
                    appState.openSelectedInDefaultApp()
                }
                .disabled(isPrivacyShieldActive || (appState.selectedItemIndices.isEmpty && appState.primarySelectedIndex == nil))

                Button(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示")) {
                    guard !isPrivacyShieldActive else { return }
                    if let p = appState.primarySelectedIndex {
                        if appState.isItemHiddenInLockedVault(itemIdx: p) {
                            appState.showLockedVaultBlockedToast()
                        } else {
                            appState.libHandle?.revealItem(itemIdx: p)
                        }
                    }
                }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(isPrivacyShieldActive || appState.primarySelectedIndex == nil)

                Button(TroveL10n.t("menu.copy_file_paths", fallback: "复制文件路径")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.copySelectedFilePaths()
                }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(isPrivacyShieldActive || appState.selectedItemIndices.isEmpty)

                if appState.supportsCloudHydration {
                    Divider()
                    Button(TroveL10n.t("icloud.action.keep_downloaded", fallback: "保留本地副本")) {
                        guard !isPrivacyShieldActive else { return }
                        let ids = appState.selectedItemIds()
                        Task { @MainActor in
                            _ = await appState.hydrateItems(ids: ids)
                        }
                    }
                    .disabled(isPrivacyShieldActive || appState.selectedItemIndices.isEmpty)

                    if appState.supportsCloudEviction {
                        Button(TroveL10n.t("icloud.action.remove_download", fallback: "移除本地下载（释放空间）")) {
                            guard !isPrivacyShieldActive else { return }
                            let ids = appState.selectedItemIds()
                            Task { @MainActor in
                                _ = await appState.evictItems(ids: ids)
                            }
                        }
                        .disabled(isPrivacyShieldActive || appState.selectedItemIndices.isEmpty)
                    }
                }

                Button(TroveL10n.t("menu.paste_as_copy", fallback: "粘贴为副本")) {
                    guard !isPrivacyShieldActive, !ClipboardService.isTextInputFirstResponder() else { return }
                    appState.triggerPasteFromClipboard(allowSelfDuplicate: true)
                }
                .keyboardShortcut("v", modifiers: [.command, .option, .shift])
                .disabled(isPrivacyShieldActive || appState.libHandle == nil || !appState.isWritable)

                Divider()

                Button(TroveL10n.t("menu.create_stack", fallback: "创建叠放组")) {
                    appState.createStackFromSelection()
                }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(!isWallCanvasInteractive || !appState.isWritable || appState.selectedItemIndices.count < 2)

                Button(TroveL10n.t("menu.dissolve_stack", fallback: "拆散叠放组")) {
                    appState.dissolveStackContainingSelection()
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(!isWallCanvasInteractive || !appState.isWritable || appState.primarySelectedIndex == nil)

                Button(TroveL10n.termCompare) {
                    appState.openCompare()
                }
                .disabled(!isWallCanvasInteractive || appState.selectedItemIndices.isEmpty)

                Button(TroveL10n.termSurvey) {
                    appState.openSurvey()
                }
                .disabled(!isWallCanvasInteractive || appState.selectedItemIndices.isEmpty)

                Button(TroveL10n.t("toolbar.painter", fallback: "格式刷")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.togglePainterSource(itemIdx: nil)
                }
                .disabled(!isWallCanvasInteractive || (!appState.isWritable && appState.painterSourceItemIdx == nil))

                Divider()

                Button(TroveL10n.t("menu.select_all", fallback: "全选当前结果")) {
                    guard !isPrivacyShieldActive else { return }
                    if ClipboardService.isTextInputFirstResponder() {
                        NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil)
                        return
                    }
                    if peopleInteractive { appState.selectAllPeopleCards(); return }
                    guard isWallCanvasInteractive, appState.matchedTotal > 0 else { return }
                    appState.selectAll()
                }
                .keyboardShortcut("a", modifiers: .command)
                .disabled(isPrivacyShieldActive)

                Button(TroveL10n.t("menu.batch_rename", fallback: "批量重命名…")) {
                    appState.openBatchSheet(.batchRename)
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(!isWallCanvasInteractive || !appState.isWritable || appState.selectedItemIndices.isEmpty)

                if appState.scope == .trash {
                    Button(appState.restoreFromTrashActionTitle) {
                        appState.restoreSelectedFromTrash()
                    }
                    .disabled(!isWallCanvasInteractive || !appState.isWritable || appState.selectedItemIndices.isEmpty)
                } else {
                    Button(appState.moveToTrashActionTitle) {
                        guard !isPrivacyShieldActive else { return }
                        if ClipboardService.isTextInputFirstResponder() {
                            NSApp.sendAction(#selector(NSResponder.deleteToBeginningOfLine(_:)), to: nil, from: nil)
                            return
                        }
                        guard isWallCanvasInteractive else { return }
                        appState.moveSelectedToTrash()
                    }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(isPrivacyShieldActive)

                    if appState.canMoveInPlaceToSystemTrash && appState.skipInPlaceHideConfirm {
                        Button(appState.moveToSystemTrashActionTitle, role: .destructive) {
                            guard !isPrivacyShieldActive else { return }
                            guard isWallCanvasInteractive else { return }
                            appState.promptMoveSelectedToSystemTrash()
                        }
                        .disabled(!isWallCanvasInteractive || !appState.isWritable || appState.selectedItemIndices.isEmpty)
                    }
                }

                Divider()

                Button(TroveL10n.t("term.empty_trash", fallback: "清空废纸篓…"), role: .destructive) {
                    guard !isPrivacyShieldActive else { return }
                    TroveBatchConfirm.confirmAndEmptyTrash(appState: appState)
                }
                .disabled(isPrivacyShieldActive || appState.libHandle == nil || !appState.isWritable || appState.isInPlaceLibrary || appState.deletedCount == 0)
            }

            CommandGroup(after: .sidebar) {
                Button(TroveL10n.t("menu.nav_back", fallback: "后退")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.navBack()
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(isPrivacyShieldActive || !appState.canGoBack)

                Button(TroveL10n.t("menu.nav_forward", fallback: "前进")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.navForward()
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(isPrivacyShieldActive || !appState.canGoForward)

                Divider()

                Button(TroveL10n.t("menu.focus_search", fallback: "搜索素材…")) {
                    guard !isPrivacyShieldActive else { return }
                    NotificationCenter.default.post(
                        name: .troveFocusSearchField,
                        object: NSApp.keyWindow
                    )
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(isPrivacyShieldActive || appState.libHandle == nil || hasActiveStageOverlay
                          || appState.isFaceGrid || appState.peopleBrowseState.reviewing)

                Button(TroveL10n.t("menu.quick_jump", fallback: "快速跳转…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.showQuickJump.toggle()
                }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(isPrivacyShieldActive || appState.libHandle == nil)

                Menu(WorkText.t("workspace")) {
                    ForEach(WorkspaceMode.allCases) { mode in
                        Button(mode.label) {
                            if appState.isFaceGrid { appState.leaveFaceGrid() }
                            else if appState.scope.isNonWallScope { appState.setScope(.all) }
                            appState.workbench.mode = mode
                        }
                    }
                    Divider()
                    ForEach([WorkbenchPanel.tasks, .lists, .savedQueries, .save]) { panel in
                        Button(WorkText.t(panel.rawValue)) { appState.workbench.panel = panel }
                            .disabled(panel == .save && isNonWallWorkspaceScope)
                    }
                }.disabled(isPrivacyShieldActive || appState.libHandle == nil || hasActiveStageOverlay)

                Button(TroveL10n.t("menu.toggle_inspector", fallback: "显示或隐藏检查器")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.toggleInspector()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(isPrivacyShieldActive)

                Button(TroveL10n.t("menu.toggle_filter", fallback: "显示或隐藏筛选栏")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.showFilterBar.toggle()
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(appState.isPeopleCanvas || isPrivacyShieldActive)

                Button(TroveL10n.t("menu.view_options", fallback: "显示视图选项…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.showViewOptions.toggle()
                }
                .keyboardShortcut("j", modifiers: .command)
                .disabled(appState.peopleBrowseState.reviewing || isPrivacyShieldActive)

                Button(TroveL10n.t("toolbar.tools.trails", fallback: "视觉轨迹抽屉")) {
                    guard !isPrivacyShieldActive else { return }
                    NotificationCenter.default.post(name: .troveToggleVisualTrails, object: appState)
                }
                .disabled(isPrivacyShieldActive || appState.libHandle == nil)

                Button(
                    appState.displayOptions.showTerrainScrollbar
                        ? TroveL10n.t("terrain.scrollbar.menu_hide", fallback: "隐藏宏观地形滚动条")
                        : TroveL10n.t("terrain.scrollbar.menu_show", fallback: "显示宏观地形滚动条")
                ) {
                    guard !isPrivacyShieldActive else { return }
                    var next = appState.displayOptions
                    next.showTerrainScrollbar.toggle()
                    appState.updateDisplayOptions(next, relayout: false)
                }
                .disabled(isPrivacyShieldActive)

                Button(TroveL10n.t("menu.tag_workbench", fallback: "标签管理…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.openBatchSheet(.tagManager)
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(isPrivacyShieldActive || appState.libHandle == nil)

                Button(TroveL10n.t("menu.manual_rules", fallback: "手动规则集…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.showSmartRulesSheet.toggle()
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(isPrivacyShieldActive || appState.libHandle == nil)

                Button(TroveL10n.termMoodboard) {
                    guard !isPrivacyShieldActive else { return }
                    appState.setScope(.moodboards)
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(isPrivacyShieldActive || appState.libHandle == nil)

                Button(
                    floatingMoodboard.isClickThroughLocked
                        ? TroveL10n.t("menu.floating_moodboard_unlock", fallback: "解锁悬浮置顶参考板")
                        : TroveL10n.t("menu.floating_moodboard", fallback: "悬浮置顶参考板")
                ) {
                    guard !isPrivacyShieldActive else { return }
                    appState.toggleFloatingMoodboard()
                }
                .keyboardShortcut("p", modifiers: [.command, .option])
                .disabled(isPrivacyShieldActive || appState.libHandle == nil)

                Button(TroveL10n.t("menu.reshuffle_random", fallback: "重新随机排序")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.shuffleRandomSort()
                }
                .keyboardShortcut("r", modifiers: [.command, .option, .shift])
                .disabled(appState.isPeopleCanvas || isPrivacyShieldActive || appState.libHandle == nil)

                Divider()

                Button(TroveL10n.t("menu.semantic_search", fallback: "语义搜图")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.toggleSearchMode()
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(appState.isPeopleCanvas || isPrivacyShieldActive || appState.libHandle == nil)

                Button(TroveL10n.t("menu.ai_studio", fallback: "智能中心…")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.openAIStudio(tab: .overview)
                }
                .keyboardShortcut("a", modifiers: [.command, .option])
                .disabled(isPrivacyShieldActive)

                Button(TroveL10n.t("menu.build_semantic_index", fallback: "建立语义索引")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.semanticEngine.buildIndex(appState: appState, packId: appState.aiModels.activeSemanticPackId)
                }
                .disabled(isPrivacyShieldActive || appState.libHandle == nil)

                Button(TroveL10n.t("menu.scan_faces", fallback: "扫描人物与人脸")) {
                    guard !isPrivacyShieldActive else { return }
                    appState.faceEngine.scanLibrary(appState: appState)
                }
                .disabled(isPrivacyShieldActive || appState.libHandle == nil)

                Divider()

                Button(TroveL10n.t("menu.layout_masonry", fallback: "瀑布流布局")) {
                    guard isWallCanvasInteractive else { return }
                    appState.setLayoutMode(.masonry)
                }
                .keyboardShortcut("1", modifiers: .command)
                .disabled(!isWallCanvasInteractive)

                Button(TroveL10n.t("menu.layout_grid", fallback: "网格布局")) {
                    guard isWallCanvasInteractive else { return }
                    appState.setLayoutMode(.grid)
                }
                .keyboardShortcut("2", modifiers: .command)
                .disabled(!isWallCanvasInteractive)

                Button(TroveL10n.t("menu.layout_justified", fallback: "等高对齐布局")) {
                    guard isWallCanvasInteractive else { return }
                    appState.setLayoutMode(.justified)
                }
                .keyboardShortcut("3", modifiers: .command)
                .disabled(!isWallCanvasInteractive)

                Button(TroveL10n.t("menu.layout_list", fallback: "列表布局")) {
                    guard isWallCanvasInteractive else { return }
                    appState.setLayoutMode(.list)
                }
                .keyboardShortcut("4", modifiers: .command)
                .disabled(!isWallCanvasInteractive)

                Divider()

                Button(TroveL10n.t("menu.zoom_in_cards", fallback: "放大卡片")) {
                    if peopleInteractive { appState.changePeopleZoom(12); return }
                    guard isWallCanvasInteractive else { return }
                    if let wall = appState.wallView, appState.layoutMode != .list {
                        wall.stepZoomColumns(-1)
                    } else {
                        appState.setCardWidth(appState.cardWidth + 28)
                    }
                }
                .keyboardShortcut("=", modifiers: .command)
                .disabled(!isWallCanvasInteractive && !peopleInteractive)

                Button(TroveL10n.t("menu.zoom_out_cards", fallback: "缩小卡片")) {
                    if peopleInteractive { appState.changePeopleZoom(-12); return }
                    guard isWallCanvasInteractive else { return }
                    if let wall = appState.wallView, appState.layoutMode != .list {
                        wall.stepZoomColumns(1)
                    } else {
                        appState.setCardWidth(appState.cardWidth - 28)
                    }
                }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(!isWallCanvasInteractive && !peopleInteractive)

                Button(TroveL10n.t("menu.reset_card_size", fallback: "重置卡片大小")) {
                    if peopleInteractive { appState.changePeopleZoom(0); return }
                    guard isWallCanvasInteractive else { return }
                    if let wall = appState.wallView, appState.layoutMode != .list {
                        wall.resetZoomToDefault()
                    } else {
                        appState.setCardWidth(220)
                    }
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(!isWallCanvasInteractive && !peopleInteractive)

                Divider()

                Button(TroveL10n.t("menu.privacy_shield", fallback: "一键隐身遮罩")) {
                    PrivacyVaultController.shared.togglePrivacyShield()
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])

                Button(TroveL10n.t("menu.lock_privacy_vault", fallback: "锁定私密空间")) {
                    PrivacyVaultController.shared.lockVault(libraryKey: appState.currentVaultLibraryKey)
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(!PrivacyVaultController.shared.isVaultUnlocked(forLibraryKey: appState.currentVaultLibraryKey))
            }

            CommandGroup(after: .help) {
                Divider()
                Button(TroveL10n.t("menu.welcome_onboarding", fallback: "欢迎与快速上手引导…")) {
                    guard !isPrivacyShieldActive else { return }
                    TroveSystemIngestActions.focusMainWindow(for: appState)
                    FirstRunOnboardingController.shared.present()
                }
                .disabled(isPrivacyShieldActive)

                Button(TroveL10n.t("quickjump.v095.cmd.shortcuts", fallback: "快捷键指南…")) {
                    guard !isPrivacyShieldActive else { return }
                    if appState.showQuickJump {
                        appState.quickJumpLaunchMode = .standard
                        appState.showQuickJump = false
                    }
                    let willClose = appState.sheetRouter.showShortcutCheatSheet
                    appState.sheetRouter.showShortcutCheatSheet.toggle()
                    if willClose {
                        appState.restoreCanvasFocus()
                    }
                }
                .keyboardShortcut("/", modifiers: .command)
                .disabled(isPrivacyShieldActive)

                if TroveUpdateChecker.isUpdateFeedConfigured {
                    Button(TroveL10n.t("menu.check_updates", fallback: "检查更新…")) {
                        updateChecker.triggerInteractiveCheck()
                    }
                    .disabled(updateChecker.isBusy)
                }

                Button(TroveL10n.t("menu.export_diagnostics", fallback: "导出脱敏诊断包…")) {
                    TroveDiagnostics.shared.presentExportDiagnosticsPanel(appState: appState)
                }
                Toggle(
                    TroveL10n.t("menu.menubar_keep_running", fallback: "菜单栏常驻采集助手"),
                    isOn: primaryMenuBarResidentBinding
                )
            }
        }

        // Single-instance Library Manager window (macOS 15+: launch suppressed + restoration disabled;
        // macOS 13–14: NSWindow.isRestorable = false enforced in WorkspaceWindowManager).
        libraryManagerScene

        // Secondary WindowGroup: active-window synchronized Lightbox / Compare / Moodboard stage
        WindowGroup(TroveL10n.t("menu.detached_window_title", fallback: "Trove 副屏"), id: "detached-stage", for: DetachedStageRequest.self) { $request in
            let req = request ?? DetachedStageRequest(kind: .lightbox)
            DetachedStageWindowView(windowManager: windowManager, request: req)
        }
        .defaultSize(width: 1180, height: 780)
        .windowToolbarStyle(.unified(showsTitle: true))

        // Resident MenuBarExtra capture assistant (optional, keeps 127.0.0.1:8770 & Watch alive when main window closes).
        // Mounted identically in both production and `TroveVerify --live-ui-test` so AppGraph/KVO regressions are caught immediately.
        MenuBarExtra(isInserted: primaryMenuBarResidentBinding) {
            TroveMenuBarAssistantView(windowManager: windowManager)
        } label: {
            TroveMenuBarStatusIcon(
                ingest: windowManager.sharedHTTPIngestManager ?? windowManager.primaryAppState.ingestManager
            )
        }
        .menuBarExtraStyle(.window)

        Settings {
            TroveSettingsSceneRoot(windowManager: windowManager)
        }
        .windowToolbarStyle(.unified(showsTitle: true))
        .windowResizability(.contentMinSize)
    }
}

private struct TroveMenuBarStatusIcon: View {
    @ObservedObject var ingest: IngestManager

    var body: some View {
        Label("Trove", systemImage: ingest.serverState.isRunning ? "tray.and.arrow.down.fill" : "square.grid.2x2")
    }
}

private struct TroveSettingsSceneRoot: View {
    @ObservedObject var windowManager: WorkspaceWindowManager
    @ObservedObject private var privacyVault = PrivacyVaultController.shared

    var body: some View {
        TroveSettingsView(appState: windowManager.activeAppState)
            .overlay {
                if privacyVault.isPrivacyShieldActive {
                    PrivacyShieldOverlayView {
                        privacyVault.deactivatePrivacyShield()
                    }
                }
            }
    }
}

private struct DetachedStageWindowView: View {
    @ObservedObject var windowManager: WorkspaceWindowManager
    let request: DetachedStageRequest

    var body: some View {
        let state = windowManager.activeAppState
        DetachedStageContentView(
            windowManager: windowManager,
            appState: state,
            selectionState: state.selectionState,
            request: request
        )
    }
}

private struct DetachedStageContentView: View {
    @ObservedObject var windowManager: WorkspaceWindowManager
    @ObservedObject var appState: AppState
    @ObservedObject var selectionState: SelectionState
    @ObservedObject private var privacyVault = PrivacyVaultController.shared
    @StateObject private var hostWindowRef = StageHostWindowRef()
    let request: DetachedStageRequest

    private var kind: DetachedStageKind { request.kind }

    var body: some View {
        Group {
            switch kind {
            case .lightbox:
                let candidateIdx = windowManager.detachedLightboxItemIdx ?? selectionState.primarySelectedIndex
                if let idx = candidateIdx, !appState.isItemHiddenInLockedVault(itemIdx: idx) {
                    LightboxOverlayView(
                        appState: appState,
                        itemIdx: idx,
                        presentationMode: .detached(windowId: request.id)
                    )
                    .id(request.id)
                } else {
                    TroveEmptyStateView(
                        TroveL10n.t("menu.detached_lightbox_empty_title", fallback: "未选中素材"),
                        systemImage: "photo",
                        description: Text(TroveL10n.t("menu.detached_lightbox_empty_desc", fallback: "在主窗口选择素材后将同步显示于此副屏灯箱。"))
                    )
                }
            case .compare:
                let activeCompareList = windowManager.detachedCompareIndices?.filter {
                    !appState.isItemHiddenInLockedVault(itemIdx: $0)
                }
                if let list = activeCompareList, !list.isEmpty {
                    CompareOverlayView(
                        appState: appState,
                        itemIndices: list,
                        presentationMode: .detached(windowId: request.id)
                    )
                    .id(request.id)
                } else {
                    TroveEmptyStateView(
                        TroveL10n.t("menu.detached_compare_empty_title", fallback: "未打开对比视图"),
                        systemImage: "rectangle.split.2x1",
                        description: Text(TroveL10n.t("menu.detached_compare_empty_desc", fallback: "在主窗口选择 2 张及以上素材即可在此副屏实时对比审片。"))
                    )
                }
            case .moodboard:
                MoodboardCanvasView(appState: appState)
            }
        }
        .background(
            StageHostWindowAccessor(ref: hostWindowRef) { win in
                windowManager.attachDetachedStageWindow(win, id: request.id)
            }
            .allowsHitTesting(false)
        )
        .onAppear {
            windowManager.registerDetachedStageWindow(id: request.id, kind: kind)
            if kind == .lightbox, windowManager.detachedLightboxItemIdx == nil {
                if let p = selectionState.primarySelectedIndex, !appState.isItemHiddenInLockedVault(itemIdx: p) {
                    windowManager.detachedLightboxItemIdx = p
                }
            } else if kind == .compare, (windowManager.detachedCompareIndices?.isEmpty ?? true) {
                windowManager.prepareDetachedCompare(for: appState)
            }
        }
        .onDisappear {
            windowManager.unregisterDetachedStageWindow(id: request.id)
            if kind == .lightbox, appState.lightboxItemIdx == nil { appState.finishReviewLightbox() }
            if kind == .compare { appState.review.detached = false }
        }
        .troveOnChange(of: selectionState.primarySelectedIndex) { _, nextPrimary in
            if kind == .lightbox, appState.review.lightboxIDs == nil, let nextPrimary,
               !appState.isItemHiddenInLockedVault(itemIdx: nextPrimary) {
                windowManager.detachedLightboxItemIdx = nextPrimary
            }
        }
        .troveOnChange(of: selectionState.selectedItemIndices) { _, nextSelection in
            if kind == .compare, nextSelection.count >= 2, windowManager.detachedStageFollowsSelection,
               appState.review.lightboxIDs == nil, appState.surveyItemIndices == nil, appState.compareItemIndices == nil {
                windowManager.syncDetachedStageToActiveSelection()
            }
        }
        .troveOnChange(of: appState.libraryPath) { _, _ in
            if kind == .lightbox {
                windowManager.detachedLightboxItemIdx = nil
            } else if kind == .compare {
                windowManager.detachedCompareIndices = nil
            }
        }
        .background {
            Button("") {
                privacyVault.togglePrivacyShield()
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .opacity(0)
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .overlay {
            if privacyVault.isPrivacyShieldActive {
                PrivacyShieldOverlayView {
                    privacyVault.deactivatePrivacyShield()
                }
            }
        }
        .navigationTitle(kind.windowTitle)
    }
}

private struct TroveMenuBarAssistantView: View {
    @ObservedObject var windowManager: WorkspaceWindowManager
    @Environment(\.openWindow) private var openWindow

    private var appState: AppState {
        windowManager.activeAppState
    }

    private var ingest: IngestManager {
        windowManager.sharedHTTPIngestManager ?? windowManager.activeAppState.ingestManager
    }

    var body: some View {
        TroveMenuBarAssistantContent(
            windowManager: windowManager,
            appState: appState,
            ingest: ingest,
            openMainWindow: {
                reopenMainWindow()
            }
        )
        .onAppear {
            windowManager.registerOpenLibraryManagerInvoker {
                openWindow(id: WorkspaceWindowManager.libraryManagerWindowID)
            }
        }
    }

    private func reopenMainWindow() {
        if let win = windowManager.existingMainLibraryWindow(includeMiniaturized: true) {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            win.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "library", value: windowManager.preferredMainWindowSessionId)
        }
        NSApp.troveActivate()
    }
}

private struct TroveMenuBarAssistantContent: View {
    @ObservedObject var windowManager: WorkspaceWindowManager
    @ObservedObject var appState: AppState
    @ObservedObject var ingest: IngestManager
    let openMainWindow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "square.grid.2x2.fill")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(appState.libHandle != nil ? appState.libraryName : TroveL10n.t("menu.menubar_title", fallback: "Trove 采集助手"))
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Text(statusSubtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                ICloudStatusCompactPill(appState: appState)
                Circle()
                    .fill(ingest.serverState.isRunning ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 8, height: 8)
                    .accessibilityLabel(
                        ingest.serverState.isRunning
                            ? TroveL10n.t("menu.menubar_server_running", fallback: "采集服务运行中")
                            : TroveL10n.t("menu.menubar_server_stopped", fallback: "采集服务未启动")
                    )
            }

            TroveGlassDivider()

            HStack(spacing: 8) {
                Button {
                    appState.triggerPasteFromClipboard(allowSelfDuplicate: false)
                } label: {
                    Label(TroveL10n.t("menu.menubar_paste_import", fallback: "快捷粘贴入库"), systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(appState.libHandle == nil || !appState.isWritable)
                .accessibilityLabel(TroveL10n.t("menu.menubar_paste_a11y", fallback: "快捷粘贴剪贴板内容到当前资源库"))

                Button {
                    openMainWindow()
                } label: {
                    Label(TroveL10n.t("menu.menubar_open_short", fallback: "打开主窗"), systemImage: "macwindow")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(TroveL10n.t("menu.menubar_open_main", fallback: "打开 Trove 主窗口"))
            }

            MenuBarActiveTasksSection(openMainWindow: openMainWindow)

            if !ingest.recentIngests.isEmpty {
                TroveGlassDivider()
                Text(TroveL10n.t("menu.menubar_recent_captures", fallback: "最近采集"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)

                VStack(spacing: 4) {
                    ForEach(Array(ingest.recentIngests.prefix(6))) { rec in
                        Button {
                            openMainWindow()
                            if let iid = rec.itemId {
                                appState.revealAndSelectItem(itemId: iid)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: rec.source.contains("watch") ? "folder.badge.plus" : "globe")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 14)
                                Text(rec.name)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(rec.folderName ?? rec.source)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(TroveL10n.f("menu.menubar_reveal_a11y", fallback: "定位最近采集素材 %@", rec.name))
                    }
                }
            } else {
                Text(TroveL10n.t("menu.menubar_standby_hint", fallback: "浏览器扩展与 Watch 目录实时待命中，关闭主窗后仍保持后台采集在线。"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            TroveGlassDivider()

            HStack {
                Button(TroveL10n.t("menu.menubar_settings", fallback: "设置…")) {
                    appState.openSettings(tab: .ingest)
                }
                .buttonStyle(.borderless)
                .font(.caption)
                Spacer()
                Button(TroveL10n.t("menu.menubar_quit", fallback: "退出 Trove")) {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(width: 300)
        .troveGlassPanel(edge: .floating)
    }

    private var statusSubtitle: String {
        if let port = ingest.serverState.activePort {
            let watchCnt = ingest.watchRules.filter(\.enabled).count
            return TroveL10n.f("menu.menubar_status_running", fallback: "127.0.0.1:%@ · %d 个监视目录", String(port), watchCnt)
        }
        return TroveL10n.t("menu.menubar_status_stopped", fallback: "内嵌采集服务未启动")
    }
}

/// Isolated Menu Bar section displaying active out-of-sight background tasks so idle `TroveMenuBarAssistantContent`
/// never triggers unnecessary SwiftUI invalidations when no task is running.
private struct MenuBarActiveTasksSection: View {
    @ObservedObject private var scheduler = TroveBackgroundScheduler.shared
    let openMainWindow: () -> Void

    var body: some View {
        let tasks = scheduler.activeTasks
        if !tasks.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                TroveGlassDivider()
                HStack(spacing: 6) {
                    Text(TroveL10n.f("menu.menubar_bg_tasks", fallback: "后台运行中（%d 项）", tasks.count))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                ForEach(tasks.prefix(4)) { task in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: task.kind.sfSymbol)
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 14)
                            Text(task.title)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                            if !task.detail.isEmpty {
                                Text(task.detail)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            if task.canOpenUI {
                                Button {
                                    openMainWindow()
                                    scheduler.openTaskUI(id: task.id)
                                } label: {
                                    Image(systemName: "arrow.up.forward.square")
                                        .font(.caption2)
                                        .frame(width: 24, height: 24)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .help(TroveL10n.t("sidebar.activity.open_ui_help", fallback: "查看任务详情"))
                                .accessibilityLabel(TroveL10n.f("sidebar.activity.open_ui_a11y", fallback: "查看任务 %@", task.title))
                            }
                            if task.canCancel {
                                Button {
                                    scheduler.cancelTask(id: task.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 24, height: 24)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .help(TroveL10n.t("sidebar.activity.cancel_help", fallback: "取消此任务"))
                                .accessibilityLabel(TroveL10n.f("sidebar.activity.cancel_a11y", fallback: "取消任务 %@", task.title))
                            }
                        }
                        if let frac = task.progress {
                            ProgressView(value: min(1.0, max(0.0, frac)))
                                .progressViewStyle(.linear)
                                .controlSize(.small)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
                if tasks.count > 4 {
                    Text(TroveL10n.f("menu.menubar_more_tasks", fallback: "还有 %d 项后台任务运行中…", tasks.count - 4))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}
