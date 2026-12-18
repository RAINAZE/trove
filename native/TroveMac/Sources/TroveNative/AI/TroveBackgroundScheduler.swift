import AppKit
import Combine
import Foundation

/// Categories of background compute and long-running I/O tasks managed by `TroveBackgroundScheduler`.
enum BackgroundTaskKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case semanticIndex
    case faceScan
    case ocr
    case featurePrint
    case smartCulling
    case vlmEnrichment
    case modelDownload
    case l0Bake
    case inPlaceReconcile
    case silentIncremental
    case libraryCreate
    case libraryOpen
    case libraryMount
    case libraryMigrate
    case importAssets
    case applePhotosSync
    case applePhotosImport
    case exportAssets
    case duplicateScan
    case duplicateMerge
    case cloudHydrate
    case cloudMigrate
    case cloudConflict
    case audioTranscribe
    case maintenance
    case batchOperation
    case custom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .semanticIndex: return TroveL10n.t("aistudio.store.sem_title", fallback: "语义索引")
        case .faceScan: return TroveL10n.t("intelligence.popover.people.title", fallback: "人物识别")
        case .ocr: return TroveL10n.t("aistudio.ocr.title", fallback: "图内文字识别 (OCR)")
        case .featurePrint: return TroveL10n.t("task.vision", fallback: "视觉特征指纹")
        case .smartCulling: return TroveL10n.t("aistudio.sched.opt_cull", fallback: "AI 辅助审片")
        case .vlmEnrichment: return TroveL10n.t("ai.task.vlm", fallback: "Local VLM 理解")
        case .modelDownload: return TroveL10n.t("task.model_download", fallback: "下载本地 AI 模型")
        case .l0Bake: return TroveL10n.t("ai.task.thumbnails", fallback: "L0 缩略图烘焙")
        case .inPlaceReconcile: return TroveL10n.t("task.reconcile", fallback: "原位目录对账")
        case .silentIncremental: return TroveL10n.t("ai.task.incremental", fallback: "后台静默增量索引")
        case .libraryCreate: return TroveL10n.t("task.library_create", fallback: "新建资源库")
        case .libraryOpen: return TroveL10n.t("task.library_open", fallback: "正在打开与索引资源库")
        case .libraryMount: return TroveL10n.t("task.library_mount", fallback: "挂载并扫描本地文件夹")
        case .libraryMigrate: return TroveL10n.t("ai.task.migrate", fallback: "迁移资源库")
        case .importAssets: return TroveL10n.t("libio.s2.reason.import_assets", fallback: "导入素材")
        case .applePhotosSync: return TroveL10n.t("task.apple_photos_sync", fallback: "同步 Apple 照片索引")
        case .applePhotosImport: return TroveL10n.t("task.apple_photos_import", fallback: "从 Apple 照片导入相簿")
        case .exportAssets: return TroveL10n.t("task.export_files", fallback: "导出素材文件")
        case .duplicateScan: return TroveL10n.t("task.dup_scan", fallback: "扫描重复与相似素材")
        case .duplicateMerge: return TroveL10n.t("task.dup_merge", fallback: "合并重复素材组")
        case .cloudHydrate: return TroveL10n.t("task.cloud_hydrate", fallback: "从 iCloud 下载素材")
        case .cloudMigrate: return TroveL10n.t("task.cloud_migrate", fallback: "iCloud 资源库迁移")
        case .cloudConflict: return TroveL10n.t("task.cloud_conflict", fallback: "恢复云同步冲突")
        case .audioTranscribe: return TroveL10n.t("task.audio_transcribe", fallback: "端侧语音转写")
        case .maintenance: return TroveL10n.t("ai.task.maintenance", fallback: "资源库维护")
        case .batchOperation: return TroveL10n.t("ai.task.batch", fallback: "批量处理")
        case .custom: return TroveL10n.t("ai.task.background", fallback: "后台任务")
        }
    }

    var sfSymbol: String {
        switch self {
        case .semanticIndex: return "sparkle.magnifyingglass"
        case .faceScan: return "person.2"
        case .ocr: return "text.viewfinder"
        case .featurePrint: return "eye"
        case .smartCulling: return "wand.and.stars"
        case .vlmEnrichment: return "brain.head.profile"
        case .modelDownload: return "arrow.down.circle"
        case .l0Bake: return "square.grid.3x3"
        case .inPlaceReconcile: return "folder.badge.gearshape"
        case .silentIncremental: return "bolt.horizontal.circle"
        case .libraryCreate: return "folder.badge.plus"
        case .libraryOpen: return "shippingbox"
        case .libraryMount: return "externaldrive.badge.plus"
        case .libraryMigrate: return "arrow.triangle.2.circlepath"
        case .importAssets: return "square.and.arrow.down"
        case .applePhotosSync: return "photo.on.rectangle.angled"
        case .applePhotosImport: return "square.and.arrow.down.on.square"
        case .exportAssets: return "square.and.arrow.up"
        case .duplicateScan: return "doc.on.doc"
        case .duplicateMerge: return "rectangle.compress.vertical"
        case .cloudHydrate: return "icloud.and.arrow.down"
        case .cloudMigrate: return "icloud.and.arrow.up"
        case .cloudConflict: return "exclamationmark.triangle"
        case .audioTranscribe: return "waveform.badge.mic"
        case .maintenance: return "wrench.and.screwdriver"
        case .batchOperation: return "bolt.badge.clock"
        case .custom: return "gearshape.2"
        }
    }

    /// True for heavy AI/compute tasks subject to thermal & 120Hz scroll pacing.
    /// User-initiated I/O jobs (library create/mount/migrate/import/export/cloud) run unthrottled.
    var isComputeThrottledKind: Bool {
        switch self {
        case .semanticIndex, .faceScan, .ocr, .featurePrint,
             .smartCulling, .vlmEnrichment, .l0Bake, .silentIncremental, .audioTranscribe:
            return true
        default:
            return false
        }
    }

    /// True for AI / intelligence compute & model download tasks.
    var isAITask: Bool {
        switch self {
        case .semanticIndex, .faceScan, .ocr, .featurePrint,
             .smartCulling, .vlmEnrichment, .modelDownload, .silentIncremental, .audioTranscribe:
            return true
        default:
            return false
        }
    }
}

enum BackgroundTaskState: String, Equatable, Codable, Sendable {
    case queued
    case running
    case pausedUser
    case pausedThermal
    case pausedMemory
    case pausedInteraction
    case pausedLowPower
    case completed
    case cancelled
    case failed

    var statusLabel: String {
        switch self {
        case .queued: return TroveL10n.t("aistudio.pack.queued", fallback: "排队中")
        case .running: return TroveL10n.t("ai.task.running", fallback: "运行中")
        case .pausedUser: return TroveL10n.t("ai.task.paused", fallback: "已暂停")
        case .pausedThermal: return TroveL10n.t("intelligence.popover.thermal_paused", fallback: "高温暂停")
        case .pausedMemory: return TroveL10n.t("ai.task.memory_pause", fallback: "内存压力较高，已暂停")
        case .pausedInteraction: return TroveL10n.t("ai.task.interaction", fallback: "交互降速")
        case .pausedLowPower: return TroveL10n.t("ai.task.low_power", fallback: "低电量降速")
        case .completed: return TroveL10n.t("ai.task.completed", fallback: "已完成")
        case .cancelled: return TroveL10n.t("workbench.cancelled", fallback: "已取消")
        case .failed: return TroveL10n.t("workbench.failed", fallback: "失败")
        }
    }
}

enum ThermalThrottleLevel: String, Equatable, Sendable {
    case normal
    case elevated
    case memoryPressure
    case paused

    var isPaused: Bool { self == .paused || self == .memoryPressure }

    var label: String {
        switch self {
        case .normal: return TroveL10n.t("ai.task.full_speed", fallback: "全速运行")
        case .elevated: return TroveL10n.t("ai.task.power_saving", fallback: "节能限速")
        case .memoryPressure: return BackgroundTaskState.pausedMemory.statusLabel
        case .paused: return TroveL10n.t("ai.task.cooling", fallback: "高温自动暂停")
        }
    }

    var sfSymbol: String {
        switch self {
        case .normal: return "bolt.fill"
        case .elevated: return "leaf.fill"
        case .memoryPressure: return "memorychip"
        case .paused: return "thermometer.high"
        }
    }
}

/// One policy drives the status badge, queue state, batch width and per-item waits.
enum ComputePacing: Equatable, Sendable {
    case unrestricted, warm, lowPower, interaction, thermalPause, memoryPause

    static func resolve(
        thermal: ProcessInfo.ThermalState, fullSpeed: Bool, pauseOnHeat: Bool,
        limitForPower: Bool, yieldToInteraction: Bool, memoryPressure: Bool = false
    ) -> Self {
        if pauseOnHeat && (thermal == .serious || thermal == .critical) { return .thermalPause }
        if memoryPressure { return .memoryPause }
        if yieldToInteraction { return .interaction }
        if fullSpeed { return .unrestricted }
        if limitForPower { return .lowPower }
        return thermal == .fair ? .warm : .unrestricted
    }

    var level: ThermalThrottleLevel {
        switch self {
        case .unrestricted: return .normal
        case .thermalPause: return .paused
        case .memoryPause: return .memoryPressure
        case .warm, .lowPower, .interaction: return .elevated
        }
    }

    var taskState: BackgroundTaskState {
        switch self {
        case .memoryPause: return .pausedMemory
        case .thermalPause: return .pausedThermal
        case .interaction: return .pausedInteraction
        case .lowPower: return .pausedLowPower
        case .unrestricted, .warm: return .running
        }
    }

    func concurrency(base: Int) -> Int {
        switch self {
        case .unrestricted: return base
        case .thermalPause, .memoryPause: return 0
        case .interaction, .lowPower: return 1
        case .warm: return max(1, base / 2)
        }
    }
}

/// Unified activity task snapshot exposed to Sidebar Activity Queue, AI Studio, and Intelligence Popover.
struct ActivityTask: Identifiable, Equatable, Sendable {
    let id: String
    let kind: BackgroundTaskKind
    var title: String
    var detail: String
    var progress: Double?
    var processed: Int
    var total: Int
    var state: BackgroundTaskState
    let startedAt: TimeInterval
    var canCancel: Bool
    var canPause: Bool = false
    var canOpenUI: Bool = false
}

/// Centralized compute & thermal throttle scheduler for all background AI, indexing, and asset tasks.
///
/// Subscribes to `ProcessInfo.thermalState`, `isLowPowerModeEnabled`, and Metal wall interaction
/// signals (`setUserInteracting(_:)`). Automatically pauses background workers at `.serious`/`.critical`
/// thermal states. Full speed skips power and warmth limits while preserving UI and memory protection.
@MainActor
final class TroveBackgroundScheduler: ObservableObject {
    static let shared: TroveBackgroundScheduler = {
        let scheduler = TroveBackgroundScheduler()
        scheduler.observeMemoryPressure()
        return scheduler
    }()

    @Published private(set) var activeTasks: [ActivityTask] = []
    @Published private(set) var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    @Published private(set) var isLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published private(set) var isUserInteracting: Bool = false
    @Published private(set) var throttleLevel: ThermalThrottleLevel = .normal

    @Published var fullSpeed: Bool {
        didSet {
            UserDefaults.standard.set(fullSpeed, forKey: Self.keyFullSpeed)
            syncSharedPolicyState()
        }
    }

    @Published var autoPauseOnThermalPressure: Bool {
        didSet {
            UserDefaults.standard.set(autoPauseOnThermalPressure, forKey: Self.keyAutoPauseThermal)
            syncSharedPolicyState()
        }
    }

    @Published var throttleDuringLowPower: Bool {
        didSet {
            UserDefaults.standard.set(throttleDuringLowPower, forKey: Self.keyThrottleLowPower)
            syncSharedPolicyState()
        }
    }

    @Published var throttleDuringInteraction: Bool {
        didSet {
            UserDefaults.standard.set(throttleDuringInteraction, forKey: Self.keyThrottleInteraction)
            syncSharedPolicyState()
        }
    }

    /// Automatic incremental indexing after import / Watch Folder / browser collection.
    /// Unified single source of truth shared with every session's `BackgroundAIQueue` (Anti-Goal #4:
    /// never triggers model download modals).
    @Published var autoEnqueueAfterIngest: Bool {
        didSet { UserDefaults.standard.set(autoEnqueueAfterIngest, forKey: Self.keyAutoEnqueueIngest) }
    }
    @Published var autoEnqueueSemantic: Bool {
        didSet { UserDefaults.standard.set(autoEnqueueSemantic, forKey: Self.keyAutoEnqueueSemantic) }
    }
    @Published var autoEnqueueOCR: Bool {
        didSet { UserDefaults.standard.set(autoEnqueueOCR, forKey: Self.keyAutoEnqueueOCR) }
    }
    @Published var autoEnqueueFace: Bool {
        didSet { UserDefaults.standard.set(autoEnqueueFace, forKey: Self.keyAutoEnqueueFace) }
    }
    @Published var autoEnqueueSmartCulling: Bool {
        didSet { UserDefaults.standard.set(autoEnqueueSmartCulling, forKey: Self.keyAutoEnqueueCulling) }
    }
    @Published var autoEnqueueVideoKeyframes: Bool {
        didSet { UserDefaults.standard.set(autoEnqueueVideoKeyframes, forKey: Self.keyAutoEnqueueVideoKeyframes) }
    }
    @Published var autoEnqueueLocalVLM: Bool {
        didSet { UserDefaults.standard.set(autoEnqueueLocalVLM, forKey: Self.keyAutoEnqueueLocalVLM) }
    }

    /// Session queue resolver hook wired by Wave M2 (`AppState` / `WorkspaceWindowManager`) so
    /// `enqueuePostIngestWork(appState:itemIds:reason:)` dispatches O(k) work to `appState.backgroundAIQueue`.
    var resolveSessionQueue: ((AppState) -> BackgroundAIQueue?)?

    private static let keyFullSpeed = "trove.ai.scheduler.fullSpeed"
    private static let keyAutoPauseThermal = "trove.ai.scheduler.autoPauseThermal"
    private static let keyThrottleLowPower = "trove.ai.scheduler.throttleLowPower"
    private static let keyThrottleInteraction = "trove.ai.scheduler.throttleInteraction"
    private static let keyAutoEnqueueIngest = "trove.ai.scheduler.autoEnqueueIngest"
    private static let keyAutoEnqueueSemantic = "trove.ai.scheduler.autoEnqueueSemantic"
    private static let keyAutoEnqueueOCR = "trove.ai.scheduler.autoEnqueueOCR"
    private static let keyAutoEnqueueFace = "trove.ai.scheduler.autoEnqueueFace"
    private static let keyAutoEnqueueCulling = "trove.ai.scheduler.autoEnqueueCulling"
    private static let keyAutoEnqueueVideoKeyframes = "trove.ai.scheduler.autoEnqueueVideoKeyframes"
    private static let keyAutoEnqueueLocalVLM = "trove.ai.scheduler.autoEnqueueLocalVLM"

    // Legacy `BackgroundAIQueue` keys migrated automatically on first launch.
    private static let legacyBgQueueEnabledKey = "trove.ai.bgQueue.enabled"
    private static let legacyBgQueueAutoOCRKey = "trove.ai.bgQueue.autoOCR"
    private static let legacyBgQueueAutoSemanticKey = "trove.ai.bgQueue.autoSemantic"
    private static let legacyBgQueueAutoFaceKey = "trove.ai.bgQueue.autoFace"

    private final class WeakFallbackQueueEntry {
        weak var appState: AppState?
        let queue: BackgroundAIQueue

        init(appState: AppState, queue: BackgroundAIQueue) {
            self.appState = appState
            self.queue = queue
        }
    }

    private final class AtomicPolicyBox: @unchecked Sendable {
        let lock = NSLock()
        var pacing: ComputePacing = .unrestricted
    }

    /// Returns true when background AI jobs should skip `SF_DATALESS` / `.icloud` cloud-only stubs
    /// to avoid triggering an iCloud Drive download storm. Safe to call from any thread.
    nonisolated static var shouldSkipCloudOnlyAssets: Bool {
        ICloudSyncPolicy.load().skipCloudOnlyInBackgroundAI
    }

    private nonisolated let policyBox = AtomicPolicyBox()
    private var cancelHandlers: [String: @MainActor () -> Void] = [:]
    private var pauseHandlers: [String: @MainActor () -> Void] = [:]
    private var resumeHandlers: [String: @MainActor () -> Void] = [:]
    private var openUIHandlers: [String: @MainActor () -> Void] = [:]
    private var fallbackSessionQueues: [ObjectIdentifier: WeakFallbackQueueEntry] = [:]
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var memoryRecoveryTask: Task<Void, Never>?
    private var memoryPressure = false
    private var interactionCooldownTask: Task<Void, Never>?
    private var postIngestDebounceTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var externalActivityLeases: Set<String> = []
    private nonisolated let activityTokenLock = NSLock()
    private nonisolated(unsafe) var processActivityToken: NSObjectProtocol? = nil

    var hasActiveTasks: Bool {
        !activeTasks.isEmpty
    }

    var hasActiveAITasks: Bool {
        activeTasks.contains { $0.kind.isAITask }
    }

    /// True while a macOS `ProcessInfo.beginActivity` assertion is held to prevent App Nap
    /// and idle system sleep while long-running tasks run out of sight.
    var isPreventingAppNap: Bool {
        activityTokenLock.withLock { processActivityToken != nil }
    }

    func acquireBackgroundActivityLease(id: String) {
        guard !id.isEmpty else { return }
        if externalActivityLeases.insert(id).inserted {
            syncProcessActivityAssertion()
        }
    }

    func releaseBackgroundActivityLease(id: String) {
        if externalActivityLeases.remove(id) != nil {
            syncProcessActivityAssertion()
        }
    }

    private func syncProcessActivityAssertion() {
        let shouldHold = !activeTasks.isEmpty || !externalActivityLeases.isEmpty
        activityTokenLock.withLock {
            if shouldHold && processActivityToken == nil {
                processActivityToken = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .suddenTerminationDisabled, .automaticTerminationDisabled],
                    reason: "Trove executing background indexing, import, migration, or export tasks"
                )
            } else if !shouldHold, let token = processActivityToken {
                ProcessInfo.processInfo.endActivity(token)
                processActivityToken = nil
            }
        }
    }

    init() {
        let ud = UserDefaults.standard
        func loadMigratedBool(newKey: String, legacyKey: String? = nil, defaultValue: Bool) -> Bool {
            if ud.object(forKey: newKey) != nil {
                return ud.bool(forKey: newKey)
            }
            if let legacyKey, ud.object(forKey: legacyKey) != nil {
                let migrated = ud.bool(forKey: legacyKey)
                ud.set(migrated, forKey: newKey)
                return migrated
            }
            return defaultValue
        }

        let defaultPauseThermal = ud.object(forKey: Self.keyAutoPauseThermal) as? Bool ?? true
        let defaultThrottleLP = ud.object(forKey: Self.keyThrottleLowPower) as? Bool ?? true
        let defaultThrottleInteract = ud.object(forKey: Self.keyThrottleInteraction) as? Bool ?? true

        self.fullSpeed = ud.bool(forKey: Self.keyFullSpeed)
        self.autoPauseOnThermalPressure = defaultPauseThermal
        self.throttleDuringLowPower = defaultThrottleLP
        self.throttleDuringInteraction = defaultThrottleInteract
        self.autoEnqueueAfterIngest = loadMigratedBool(
            newKey: Self.keyAutoEnqueueIngest,
            legacyKey: Self.legacyBgQueueEnabledKey,
            defaultValue: true
        )
        self.autoEnqueueSemantic = loadMigratedBool(
            newKey: Self.keyAutoEnqueueSemantic,
            legacyKey: Self.legacyBgQueueAutoSemanticKey,
            defaultValue: true
        )
        self.autoEnqueueOCR = loadMigratedBool(
            newKey: Self.keyAutoEnqueueOCR,
            legacyKey: Self.legacyBgQueueAutoOCRKey,
            defaultValue: true
        )
        self.autoEnqueueFace = loadMigratedBool(
            newKey: Self.keyAutoEnqueueFace,
            legacyKey: Self.legacyBgQueueAutoFaceKey,
            defaultValue: true
        )
        self.autoEnqueueSmartCulling = ud.object(forKey: Self.keyAutoEnqueueCulling) as? Bool ?? false
        self.autoEnqueueVideoKeyframes = ud.object(forKey: Self.keyAutoEnqueueVideoKeyframes) as? Bool ?? false
        self.autoEnqueueLocalVLM = ud.object(forKey: Self.keyAutoEnqueueLocalVLM) as? Bool ?? false

        syncSharedPolicyState()
        installSystemObservers()
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        activityTokenLock.withLock {
            if let token = processActivityToken {
                ProcessInfo.processInfo.endActivity(token)
                processActivityToken = nil
            }
        }
    }

    private func observeMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let event = source.data
            self.memoryRecoveryTask?.cancel()
            if event.contains(.warning) || event.contains(.critical) {
                self.setMemoryPressure(true)
                // The model queue completes the current inference before releasing it.
                WeMMRuntime.shared.reset()
            } else if event.contains(.normal) {
                // Avoid immediately reloading the model as pressure briefly subsides.
                self.memoryRecoveryTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    guard !Task.isCancelled else { return }
                    self?.setMemoryPressure(false)
                }
            }
        }
        memoryPressureSource = source
        source.resume()
    }

    func setMemoryPressure(_ active: Bool) {
        guard memoryPressure != active else { return }
        memoryPressure = active
        syncSharedPolicyState()
    }

    private func installSystemObservers() {
        let nc = NotificationCenter.default
        let thermalObs = nc.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSystemPowerAndThermalState()
            }
        }
        let powerObs = nc.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSystemPowerAndThermalState()
            }
        }
        // When app goes out of sight (switches away or hides), immediately clear scroll/interaction
        // throttle so background AI/indexing tasks accelerate to full throughput.
        let resignObs = nc.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clearInteractionThrottleImmediately()
            }
        }
        let hideObs = nc.addObserver(
            forName: NSApplication.didHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clearInteractionThrottleImmediately()
            }
        }
        observers.append(contentsOf: [thermalObs, powerObs, resignObs, hideObs])
    }

    private func clearInteractionThrottleImmediately() {
        interactionCooldownTask?.cancel()
        interactionCooldownTask = nil
        if isUserInteracting {
            isUserInteracting = false
            syncSharedPolicyState()
        }
    }

    func refreshSystemPowerAndThermalState() {
        thermalState = ProcessInfo.processInfo.thermalState
        isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        syncSharedPolicyState()
    }

    /// Called by MetalWallHostView / AppKit scroll & zoom handlers when the user is actively interacting.
    func setUserInteracting(_ interacting: Bool) {
        interactionCooldownTask?.cancel()
        interactionCooldownTask = nil
        if interacting {
            if !isUserInteracting {
                isUserInteracting = true
                syncSharedPolicyState()
            }
        } else {
            // Short hysteresis avoids thrashing background workers between momentum scroll events.
            interactionCooldownTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 420_000_000)
                guard !Task.isCancelled, let self else { return }
                if self.isUserInteracting {
                    self.isUserInteracting = false
                    self.syncSharedPolicyState()
                }
            }
        }
    }

    /// Discrete input (navigation, selection or list scrolling) has no end
    /// callback. Never shorten a continuous gesture owned by the Metal wall.
    func noteForegroundInput() {
        guard hasActiveAITasks, !isUserInteracting || interactionCooldownTask != nil else { return }
        setUserInteracting(true)
        setUserInteracting(false)
    }

    /// Thread-safe convenience hook for Wave 2 Metal/AppKit scroll listeners.
    nonisolated static func notifyUserInteracting(_ interacting: Bool) {
        Task { @MainActor in
            TroveBackgroundScheduler.shared.setUserInteracting(interacting)
        }
    }

    var thermalStateDisplayLabel: String {
        switch thermalState {
        case .nominal: return TroveL10n.t("settings.ai.thermal.nominal", fallback: "正常")
        case .fair: return TroveL10n.t("settings.ai.thermal.fair", fallback: "温热")
        case .serious: return TroveL10n.t("settings.ai.thermal.serious", fallback: "高热")
        case .critical: return TroveL10n.t("settings.ai.thermal.critical", fallback: "过热")
        @unknown default: return TroveL10n.t("settings.ai.thermal.unknown", fallback: "未知")
        }
    }

    private func syncSharedPolicyState() {
        let pacing = ComputePacing.resolve(
            thermal: thermalState, fullSpeed: fullSpeed, pauseOnHeat: autoPauseOnThermalPressure,
            limitForPower: throttleDuringLowPower && isLowPowerMode,
            yieldToInteraction: throttleDuringInteraction && isUserInteracting, memoryPressure: memoryPressure
        )
        let changed = policyBox.lock.withLock {
            guard policyBox.pacing != pacing else { return false }
            policyBox.pacing = pacing
            return true
        }
        guard changed else { return }
        if throttleLevel != pacing.level { throttleLevel = pacing.level }
        for i in activeTasks.indices where activeTasks[i].kind.isComputeThrottledKind {
            switch activeTasks[i].state {
            case .running, .pausedInteraction, .pausedLowPower, .pausedThermal, .pausedMemory:
                if activeTasks[i].state != pacing.taskState { activeTasks[i].state = pacing.taskState }
            case .queued, .pausedUser, .completed, .cancelled, .failed:
                break
            }
        }
    }

    private nonisolated var currentPacing: ComputePacing {
        policyBox.lock.withLock { policyBox.pacing }
    }

    nonisolated func currentThrottleLevel() -> ThermalThrottleLevel {
        currentPacing.level
    }

    /// Power-saving delays apply once per asset. A pending pause also
    /// applies between OCR, semantic analysis and face recognition.
    nonisolated var shouldYieldBetweenStages: Bool {
        switch currentPacing {
        case .interaction, .thermalPause, .memoryPause: return true
        case .unrestricted, .warm, .lowPower: return false
        }
    }

    nonisolated func isPausedForThermal() -> Bool {
        currentThrottleLevel() == .paused
    }

    /// Returns the architecture-aware base concurrency before dynamic thermal/interaction throttling.
    /// - On Apple Silicon (`arm64`): preserves caller's `base` unchanged.
    /// - On Intel (`x86_64`): caps compute-heavy CoreML/Vision concurrency conservatively
    ///   (`<= 2`, and `<= max(1, cores / 2)`) so Intel MacBooks don't immediately hit `.serious` thermal throttling.
    nonisolated static func architectureCappedBaseConcurrency(
        base: Int,
        kind: BackgroundTaskKind,
        activeProcessorCount: Int = ProcessInfo.processInfo.activeProcessorCount
    ) -> Int {
        let clampedBase = max(1, base)
        guard kind.isComputeThrottledKind else {
            return clampedBase
        }
        #if arch(x86_64)
        let cores = max(1, activeProcessorCount)
        let halfCoreCap = max(1, cores / 2)
        let intelKindCap: Int
        switch kind {
        case .semanticIndex, .faceScan, .ocr, .featurePrint, .smartCulling, .audioTranscribe, .vlmEnrichment, .silentIncremental:
            // CoreML / Vision / Speech compute on Intel (no ANE): cap to 1 on <= 4-thread Macs, 2 otherwise.
            intelKindCap = cores <= 4 ? 1 : 2
        case .l0Bake:
            // Pure CPU tile rasterization / BC7 encoding scales safely up to half logical cores (max 4).
            intelKindCap = min(4, halfCoreCap)
        default:
            intelKindCap = halfCoreCap
        }
        return min(clampedBase, halfCoreCap, intelKindCap)
        #else
        return clampedBase
        #endif
    }

    /// Returns the dynamic concurrency cap given the current thermal, power, and interaction states.
    /// Returns `0` when workers should pause cooperatively due to `.serious`/`.critical` thermal pressure.
    nonisolated func recommendedConcurrency(base: Int, kind: BackgroundTaskKind) -> Int {
        let clampedBase = Self.architectureCappedBaseConcurrency(base: base, kind: kind)
        if !kind.isComputeThrottledKind {
            return clampedBase
        }
        return currentPacing.concurrency(base: clampedBase)
    }

    /// Unified thermal- and interaction-aware concurrent batch runner shared across OCR, FeaturePrint,
    /// FaceRecognition, SmartCulling, and SemanticSearch pipelines.
    nonisolated func runAdaptiveBatch<Item: Sendable, Result: Sendable>(
        items: [Item],
        baseConcurrency: Int,
        kind: BackgroundTaskKind,
        work: @escaping @Sendable (Item) async -> Result,
        onResult: (Item, Result) async -> Void
    ) async {
        guard !items.isEmpty else { return }
        var cursor = 0
        var inFlight = 0

        await withTaskGroup(of: (Item, Result?).self) { group in
            func pumpQueue() async {
                while cursor < items.count && !Task.isCancelled {
                    let cap = self.recommendedConcurrency(base: baseConcurrency, kind: kind)
                    if cap == 0 {
                        if inFlight > 0 { return }
                        do {
                            try await self.waitForComputeSlot(kind: kind)
                        } catch {
                            return
                        }
                        continue
                    }
                    guard inFlight < cap else { return }
                    let item = items[cursor]
                    cursor += 1
                    inFlight += 1
                    group.addTask { [self] in
                        guard !Task.isCancelled else { return (item, nil) }
                        do {
                            try await self.waitForComputeSlot(kind: kind)
                        } catch {
                            return (item, nil)
                        }
                        guard !Task.isCancelled else { return (item, nil) }
                        return (item, await work(item))
                    }
                }
            }

            await pumpQueue()

            while let (item, maybeResult) = await group.next() {
                inFlight = max(0, inFlight - 1)
                if Task.isCancelled { break }
                if let result = maybeResult {
                    await onResult(item, result)
                }
                await pumpQueue()
            }
        }
    }

    /// Cooperative pacing gate for background loops: pauses while `.serious`/`.critical`,
    /// yields gently during 120Hz scrolling or Low Power Mode to preserve UI smoothness.
    nonisolated func waitForComputeSlot(kind: BackgroundTaskKind) async throws {
        try Task.checkCancellation()
        if !kind.isComputeThrottledKind { return }

        while true {
            try Task.checkCancellation()
            switch currentPacing {
            case .unrestricted:
                return
            case .thermalPause, .memoryPause:
                try await Task.sleep(nanoseconds: 500_000_000)
            case .interaction:
                try await Task.sleep(nanoseconds: 140_000_000)
            case .lowPower:
                try await Task.sleep(nanoseconds: 65_000_000)
                return
            case .warm:
                try await Task.sleep(nanoseconds: 25_000_000)
                return
            }
        }
    }

    // MARK: - Unified Activity Task Queue

    func registerTask(
        id: String,
        kind: BackgroundTaskKind,
        title: String,
        detail: String = "",
        total: Int = 0,
        canCancel: Bool = true,
        onCancel: (@MainActor () -> Void)? = nil
    ) {
        registerTaskImpl(
            id: id,
            kind: kind,
            title: title,
            detail: detail,
            total: total,
            canCancel: canCancel,
            onOpenUI: nil,
            onCancel: onCancel,
            onPause: nil,
            onResume: nil
        )
    }

    func registerTask(
        id: String,
        kind: BackgroundTaskKind,
        title: String,
        detail: String = "",
        total: Int = 0,
        canCancel: Bool = true,
        onOpenUI: (@MainActor () -> Void)?,
        onCancel: (@MainActor () -> Void)? = nil
    ) {
        registerTaskImpl(
            id: id,
            kind: kind,
            title: title,
            detail: detail,
            total: total,
            canCancel: canCancel,
            onOpenUI: onOpenUI,
            onCancel: onCancel,
            onPause: nil,
            onResume: nil
        )
    }

    func registerTask(
        id: String,
        kind: BackgroundTaskKind,
        title: String,
        detail: String = "",
        total: Int = 0,
        canCancel: Bool = true,
        onOpenUI: (@MainActor () -> Void)? = nil,
        onPause: @escaping @MainActor () -> Void,
        onResume: @escaping @MainActor () -> Void,
        onCancel: (@MainActor () -> Void)? = nil
    ) {
        registerTaskImpl(
            id: id,
            kind: kind,
            title: title,
            detail: detail,
            total: total,
            canCancel: canCancel,
            onOpenUI: onOpenUI,
            onCancel: onCancel,
            onPause: onPause,
            onResume: onResume
        )
    }

    private func registerTaskImpl(
        id: String,
        kind: BackgroundTaskKind,
        title: String,
        detail: String,
        total: Int,
        canCancel: Bool,
        onOpenUI: (@MainActor () -> Void)?,
        onCancel: (@MainActor () -> Void)?,
        onPause: (@MainActor () -> Void)?,
        onResume: (@MainActor () -> Void)?
    ) {
        let initialState: BackgroundTaskState = kind.isComputeThrottledKind ? currentPacing.taskState : .running

        let task = ActivityTask(
            id: id,
            kind: kind,
            title: title,
            detail: detail,
            progress: total > 0 ? 0.0 : nil,
            processed: 0,
            total: total,
            state: initialState,
            startedAt: Date().timeIntervalSince1970,
            canCancel: canCancel && onCancel != nil,
            canPause: onPause != nil && onResume != nil,
            canOpenUI: onOpenUI != nil
        )
        if let idx = activeTasks.firstIndex(where: { $0.id == id }) {
            activeTasks[idx] = task
        } else {
            activeTasks.append(task)
        }
        if let onOpenUI {
            openUIHandlers[id] = onOpenUI
        } else {
            openUIHandlers.removeValue(forKey: id)
        }
        if let onCancel {
            cancelHandlers[id] = onCancel
        } else {
            cancelHandlers.removeValue(forKey: id)
        }
        if let onPause {
            pauseHandlers[id] = onPause
        } else {
            pauseHandlers.removeValue(forKey: id)
        }
        if let onResume {
            resumeHandlers[id] = onResume
        } else {
            resumeHandlers.removeValue(forKey: id)
        }
        syncProcessActivityAssertion()
    }

    func updateTask(
        id: String,
        title: String? = nil,
        detail: String? = nil,
        processed: Int? = nil,
        total: Int? = nil,
        progress: Double? = nil,
        state: BackgroundTaskState? = nil
    ) {
        guard let idx = activeTasks.firstIndex(where: { $0.id == id }) else { return }
        var task = activeTasks[idx]
        if let title { task.title = title }
        if let detail { task.detail = detail }
        if let processed { task.processed = processed }
        if let total { task.total = total }
        if let progress {
            task.progress = min(1.0, max(0.0, progress))
        } else if task.total > 0 {
            task.progress = min(1.0, max(0.0, Double(task.processed) / Double(task.total)))
        }
        if let state {
            task.state = state == .running && task.kind.isComputeThrottledKind ? currentPacing.taskState : state
        }
        if task != activeTasks[idx] { activeTasks[idx] = task }
    }

    func openTaskUI(id: String) {
        openUIHandlers[id]?()
    }

    func pauseTask(id: String) {
        guard let idx = activeTasks.firstIndex(where: { $0.id == id }) else { return }
        activeTasks[idx].state = .pausedUser
        pauseHandlers[id]?()
    }

    func resumeTask(id: String) {
        guard let idx = activeTasks.firstIndex(where: { $0.id == id }) else { return }
        let kind = activeTasks[idx].kind
        activeTasks[idx].state = kind.isComputeThrottledKind ? currentPacing.taskState : .running
        resumeHandlers[id]?()
    }

    func togglePauseTask(id: String) {
        guard let task = activeTasks.first(where: { $0.id == id }) else { return }
        if task.state == .pausedUser {
            resumeTask(id: id)
        } else {
            pauseTask(id: id)
        }
    }

    func finishTask(id: String) {
        cancelHandlers.removeValue(forKey: id)
        pauseHandlers.removeValue(forKey: id)
        resumeHandlers.removeValue(forKey: id)
        openUIHandlers.removeValue(forKey: id)
        activeTasks.removeAll { $0.id == id }
        syncProcessActivityAssertion()
    }

    func cancelTask(id: String) {
        let handler = cancelHandlers.removeValue(forKey: id)
        pauseHandlers.removeValue(forKey: id)
        resumeHandlers.removeValue(forKey: id)
        openUIHandlers.removeValue(forKey: id)
        activeTasks.removeAll { $0.id == id }
        syncProcessActivityAssertion()
        handler?()
    }

    func cancelAllAITasks() {
        let aiIds = activeTasks.filter { $0.kind.isAITask && $0.canCancel }.map(\.id)
        for id in aiIds {
            cancelTask(id: id)
        }
    }

    func cancelAllTasks() {
        let handlers = Array(cancelHandlers.values)
        cancelHandlers.removeAll()
        pauseHandlers.removeAll()
        resumeHandlers.removeAll()
        openUIHandlers.removeAll()
        activeTasks.removeAll()
        syncProcessActivityAssertion()
        for h in handlers {
            h()
        }
    }

    // MARK: - Post-Ingest Incremental Auto-Enqueue Hook (Import / Watch / Collect)

    private func fallbackSessionQueue(for appState: AppState) -> BackgroundAIQueue {
        // Prune released AppState sessions before lookup.
        fallbackSessionQueues = fallbackSessionQueues.filter { $0.value.appState != nil }
        let key = ObjectIdentifier(appState)
        if let existing = fallbackSessionQueues[key] {
            return existing.queue
        }
        let created = BackgroundAIQueue(scheduler: self)
        fallbackSessionQueues[key] = WeakFallbackQueueEntry(appState: appState, queue: created)
        return created
    }

    func releaseFallbackQueue(for appState: AppState) {
        let key = ObjectIdentifier(appState)
        if let entry = fallbackSessionQueues.removeValue(forKey: key) {
            entry.queue.cancelAll()
        }
    }

    /// Preferred O(k) post-ingest incremental dispatch when the exact newly landed `itemIds` are known.
    /// Routes directly into the session's `BackgroundAIQueue` (avoiding full-library 500k scans),
    /// while preserving thermal governance, Safe Mode gating, and foreground batch mutex.
    func enqueuePostIngestWork(
        appState: AppState,
        itemIds: [String],
        queue: BackgroundAIQueue? = nil,
        reason: String = "ingest"
    ) {
        guard autoEnqueueAfterIngest else { return }
        guard !appState.isSafeModeActive else { return }
        guard let lib = appState.libHandle else { return }

        let cleanedIds = itemIds
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if !cleanedIds.isEmpty {
            let targetQueue = queue ?? resolveSessionQueue?(appState) ?? fallbackSessionQueue(for: appState)
            targetQueue.enqueue(itemIds: cleanedIds, appState: appState)
            _ = reason
            return
        }

        // Legacy fallback when caller did not provide concrete `itemIds`:
        // Never launch full-library scans on large libraries (> 5,000 items) or during Live UI / E2E tests.
        guard appState.shouldPersistUserPreferences, lib.itemCount <= 5_000 else { return }

        postIngestDebounceTask?.cancel()
        postIngestDebounceTask = Task { @MainActor [weak self, weak appState] in
            // Debounce rapid watch/import batches (2.5s) so bulk imports coalesce cleanly.
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self, let appState,
                  let curLib = appState.libHandle, curLib === lib
            else { return }
            guard self.autoEnqueueAfterIngest,
                  !appState.isSafeModeActive,
                  !self.throttleLevel.isPaused
            else { return }

            // Strictly mutex against foreground batch jobs to prevent compute contention.
            let foregroundBusy = appState.semanticEngine.isBuilding
                || appState.faceEngine.isScanning
                || appState.vision.isIndexingOCR
                || SmartCullingEngine.shared.isAnalyzing
            guard !foregroundBusy else { return }

            if self.autoEnqueueSemantic, appState.aiModels.isSemanticReady {
                appState.semanticEngine.buildIndex(
                    appState: appState,
                    packId: appState.aiModels.activeSemanticPackId,
                    forceRebuild: false
                )
            }

            if self.autoEnqueueFace, AIModelManager.isPackReady(appState.aiModels.activeFaceSpec.id) {
                appState.faceEngine.scanLibrary(appState: appState, forceRescan: false)
            }

            if self.autoEnqueueOCR {
                appState.vision.runOCR(appState: appState, allLibrary: true)
            }

            if self.autoEnqueueSmartCulling {
                SmartCullingEngine.shared.analyzeLibrary(appState: appState, allLibrary: true)
            }
            _ = reason
        }
    }

    /// Backward-compatible post-ingest hook preserved for callers without concrete `itemIds`.
    func enqueuePostIngestWork(appState: AppState, reason: String = "ingest") {
        enqueuePostIngestWork(appState: appState, itemIds: [], queue: nil, reason: reason)
    }
}
