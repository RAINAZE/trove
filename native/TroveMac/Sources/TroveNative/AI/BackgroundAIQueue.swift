import Combine
import Foundation

/// Lightweight session-scoped O(k) silent incremental AI executor governed by
/// `TroveBackgroundScheduler.shared` (zero dual-queue contention).
///
/// Anti-goal #4 & v0.8.0 invariants:
/// - NEVER pops up model download sheets, toasts, or error modals.
/// - Every item cooperatively acquires a compute slot via
///   `TroveBackgroundScheduler.shared.waitForComputeSlot(kind: .silentIncremental)`,
///   yielding to 120Hz scrolling, Low Power Mode, `.serious`/`.critical` thermal pressure,
///   Safe Mode (`appState.isSafeModeActive`), and active foreground batch jobs.
/// - Registers a single `ActivityTask(id: "ai.bg.silent.\(sessionId.uuidString)")` with
///   pause/resume/cancel support in `TroveBackgroundScheduler.shared`.
/// - Auto-OCR runs built-in Apple Vision / PDFKit / AVFoundation text extraction without external models.
/// - Auto-Semantic and Auto-Face run SILENTLY only when the corresponding CoreML pack is
///   already installed on disk (`AIModelManager.isPackReady`), skipping silently otherwise.
/// - Strictly respects `appState.isAIIndexingAllowed(itemIdx:)` (`ai_indexing_allowed = 0`
///   assets and folders are never indexed).
@MainActor
final class BackgroundAIQueue: ObservableObject {
    let sessionId: UUID
    private let scheduler: TroveBackgroundScheduler

    var schedulerTaskId: String {
        "ai.bg.silent.\(sessionId.uuidString)"
    }

    @Published var isEnabled: Bool {
        didSet {
            if !isSyncingFromScheduler && shouldWriteThroughToScheduler && scheduler.autoEnqueueAfterIngest != isEnabled {
                scheduler.autoEnqueueAfterIngest = isEnabled
            }
            if !isEnabled {
                stopWorkerPreservingQueue()
                activeTaskLabel = ""
                scheduler.finishTask(id: schedulerTaskId)
            } else if !isPaused && !pendingOrder.isEmpty {
                startLoopIfNeeded()
            }
        }
    }

    @Published var isPaused: Bool = false {
        didSet {
            guard isPaused != oldValue else { return }
            if isPaused {
                stopWorkerPreservingQueue()
                if pendingOrder.isEmpty {
                    activeTaskLabel = ""
                    scheduler.finishTask(id: schedulerTaskId)
                } else {
                    activeTaskLabel = TroveL10n.f("ai.queue.paused", fallback: "已暂停（剩余 %d 项）", pendingOrder.count)
                    ensureSchedulerTaskRegistered(state: .pausedUser)
                }
            } else {
                if isEnabled && !pendingOrder.isEmpty {
                    startLoopIfNeeded()
                } else {
                    activeTaskLabel = ""
                    scheduler.finishTask(id: schedulerTaskId)
                }
            }
        }
    }

    @Published private(set) var pendingCount: Int = 0
    @Published private(set) var activeTaskLabel: String = ""
    @Published private(set) var processedSessionCount: Int = 0
    @Published private(set) var skippedPrivacySessionCount: Int = 0
    @Published private(set) var isRunning: Bool = false

    @Published var autoOCREnabled: Bool {
        didSet {
            if !isSyncingFromScheduler && shouldWriteThroughToScheduler && scheduler.autoEnqueueOCR != autoOCREnabled {
                scheduler.autoEnqueueOCR = autoOCREnabled
            }
        }
    }

    @Published var autoSemanticEnabled: Bool {
        didSet {
            if !isSyncingFromScheduler && shouldWriteThroughToScheduler && scheduler.autoEnqueueSemantic != autoSemanticEnabled {
                scheduler.autoEnqueueSemantic = autoSemanticEnabled
            }
        }
    }

    /// Defaults to `true` (silently gated by `AIModelManager.isPackReady(facePackId)` + thermal/120Hz throttling).
    @Published var autoFaceEnabled: Bool {
        didSet {
            if !isSyncingFromScheduler && shouldWriteThroughToScheduler && scheduler.autoEnqueueFace != autoFaceEnabled {
                scheduler.autoEnqueueFace = autoFaceEnabled
            }
        }
    }

    /// Optional zero-download single-item Smart Culling incremental evaluation (defaults to `false`).
    @Published var autoSmartCullingEnabled: Bool {
        didSet {
            if !isSyncingFromScheduler && shouldWriteThroughToScheduler && scheduler.autoEnqueueSmartCulling != autoSmartCullingEnabled {
                scheduler.autoEnqueueSmartCulling = autoSmartCullingEnabled
            }
        }
    }

    /// Optional idle shot-cut video keyframe encoding into Rust `VecIndex` + `video_keyframes.replace` (defaults to `false`).
    @Published var autoVideoKeyframesEnabled: Bool {
        didSet {
            if !isSyncingFromScheduler && shouldWriteThroughToScheduler && scheduler.autoEnqueueVideoKeyframes != autoVideoKeyframesEnabled {
                scheduler.autoEnqueueVideoKeyframes = autoVideoKeyframesEnabled
            }
        }
    }

    /// Optional idle local loopback VLM enrichment into `asset_ai_enrichment` (defaults to `false`).
    @Published var autoLocalVLMEnabled: Bool {
        didSet {
            if !isSyncingFromScheduler && shouldWriteThroughToScheduler && scheduler.autoEnqueueLocalVLM != autoLocalVLMEnabled {
                scheduler.autoEnqueueLocalVLM = autoLocalVLMEnabled
            }
        }
    }

    @Published private(set) var lastAIGCLinksReconciledCount: Int = 0

    /// Pacing interval between consecutive items to keep UI/Metal rendering responsive.
    var throttleNanoseconds: UInt64 = 50_000_000

    private var pendingOrder: ArraySlice<String> = []
    private var processingID: String?
    let journal = IdleIndexJournal()
    private var pendingSet: Set<String> = []
    private var forcedVideoKeyframeIds: Set<String> = []
    private var forcedVLMEnrichIds: Set<String> = []
    private var pendingAIGCReconcileIds: Set<String> = []
    private var pendingOCR = [String: (stamp: String, text: String)]()
    private var ocrBatchStarted: TimeInterval = 0
    /// Bounded exponential-backoff retry state (+15s, +60s, +300s, max 3 attempts) for iCloud/PhotoKit
    /// assets whose local preview was not ready yet during incremental Face/Semantic indexing.
    private var deferredRetryAttempts: [String: Int] = [:]
    private var deferredRetryTasks: [String: Task<Void, Never>] = [:]
    private static let deferredRetryDelaysSeconds: [UInt64] = [15, 60, 300]
    private static let maxDeferredRetryItems: Int = 256
    /// Lazily hydrated cache of asset IDs that already have persisted `focal_x`/`focal_y` coordinates.
    private var knownFocalItemIds: Set<String>? = nil
    private var pendingFocalLayoutRefresh: Bool = false
    private var batchProcessed: Int = 0
    private var batchTotal: Int = 0
    private weak var boundAppState: AppState?
    private var workerTask: Task<Void, Never>?
    private var queueGeneration: UInt64 = 0
    private var isSyncingFromScheduler: Bool = false
    private var cancellables: Set<AnyCancellable> = []

    private nonisolated static let aigcCandidateExts: Set<String> = [
        "png", "webp", "jpg", "jpeg", "avif",
        "safetensors", "ckpt", "pt", "pth", "gguf", "onnx",
        "prompt", "json", "workflow",
    ]

    var hasPendingWork: Bool {
        pendingCount > 0 || isRunning
    }

    var statusBadgeText: String {
        if !isEnabled {
            return TroveL10n.t("ai.queue.off", fallback: "已关闭")
        }
        if boundAppState?.isSafeModeActive == true {
            return TroveL10n.t("ai.queue.safe_mode", fallback: "安全模式已暂停")
        }
        if isPaused {
            return pendingCount > 0 ? TroveL10n.f("ai.queue.paused_count", fallback: "已暂停 · %d", pendingCount) : TroveL10n.t("ai.task.paused", fallback: "已暂停")
        }
        if scheduler.throttleLevel == .memoryPressure && (isRunning || pendingCount > 0) {
            return scheduler.throttleLevel.label
        }
        if scheduler.throttleLevel == .paused && (isRunning || pendingCount > 0) {
            return TroveL10n.t("intelligence.popover.thermal_paused", fallback: "高温暂停")
        }
        if isRunning {
            return pendingCount > 0 ? TroveL10n.f("ai.queue.processing_count", fallback: "处理中 · 剩余 %d", pendingCount) : TroveL10n.t("ai.queue.processing", fallback: "处理中")
        }
        if pendingCount > 0 {
            return TroveL10n.f("ai.queue.queued_count", fallback: "排队 · %d", pendingCount)
        }
        return TroveL10n.t("ai.queue.idle", fallback: "待机中")
    }

    private var shouldWriteThroughToScheduler: Bool {
        #if TROVE_VERIFY
        if let appState = boundAppState {
            return appState.shouldPersistUserPreferences
        }
        return false
        #else
        return boundAppState?.shouldPersistUserPreferences ?? true
        #endif
    }

    init(sessionId: UUID = UUID(), scheduler: TroveBackgroundScheduler? = nil) {
        let resolvedScheduler = scheduler ?? TroveBackgroundScheduler.shared
        self.sessionId = sessionId
        self.scheduler = resolvedScheduler
        self.isEnabled = resolvedScheduler.autoEnqueueAfterIngest
        self.autoOCREnabled = resolvedScheduler.autoEnqueueOCR
        self.autoSemanticEnabled = resolvedScheduler.autoEnqueueSemantic
        self.autoFaceEnabled = resolvedScheduler.autoEnqueueFace
        self.autoSmartCullingEnabled = resolvedScheduler.autoEnqueueSmartCulling
        self.autoVideoKeyframesEnabled = resolvedScheduler.autoEnqueueVideoKeyframes
        self.autoLocalVLMEnabled = resolvedScheduler.autoEnqueueLocalVLM
        bindSchedulerPreferences()
    }

    deinit {
        let taskId = "ai.bg.silent.\(sessionId.uuidString)"
        let sched = scheduler
        Task { @MainActor in
            sched.finishTask(id: taskId)
        }
    }

    private func bindSchedulerToggle(
        _ publisher: Published<Bool>.Publisher,
        to keyPath: ReferenceWritableKeyPath<BackgroundAIQueue, Bool>
    ) {
        publisher
            .dropFirst()
            .sink { [weak self] next in
                guard let self, self.shouldWriteThroughToScheduler, self[keyPath: keyPath] != next else { return }
                self.isSyncingFromScheduler = true
                self[keyPath: keyPath] = next
                self.isSyncingFromScheduler = false
            }
            .store(in: &cancellables)
    }

    private func bindSchedulerPreferences() {
        bindSchedulerToggle(scheduler.$autoEnqueueAfterIngest, to: \.isEnabled)
        bindSchedulerToggle(scheduler.$autoEnqueueOCR, to: \.autoOCREnabled)
        bindSchedulerToggle(scheduler.$autoEnqueueSemantic, to: \.autoSemanticEnabled)
        bindSchedulerToggle(scheduler.$autoEnqueueFace, to: \.autoFaceEnabled)
        bindSchedulerToggle(scheduler.$autoEnqueueSmartCulling, to: \.autoSmartCullingEnabled)
        bindSchedulerToggle(scheduler.$autoEnqueueVideoKeyframes, to: \.autoVideoKeyframesEnabled)
        bindSchedulerToggle(scheduler.$autoEnqueueLocalVLM, to: \.autoLocalVLMEnabled)
    }

    // MARK: - Public Queue Control

    /// Queues specific video assets for idle shot-cut keyframe extraction into Rust `VecIndex` + SQLite `video_keyframes`.
    func enqueueIdleVideoKeyframes(itemIds: [String], appState: AppState) {
        let cleaned = itemIds
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }
        for id in cleaned { forcedVideoKeyframeIds.insert(id) }
        if !isEnabled { isEnabled = true }
        enqueue(itemIds: cleaned, appState: appState)
    }

    /// Queues specific visual assets for idle local loopback VLM enrichment into `asset_ai_enrichment`.
    func enqueueIdleVLMEnrichment(itemIds: [String], appState: AppState) {
        let cleaned = itemIds
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }
        for id in cleaned { forcedVLMEnrichIds.insert(id) }
        if !isEnabled { isEnabled = true }
        enqueue(itemIds: cleaned, appState: appState)
    }

    func enqueue(itemIds: [String], appState: AppState) {
        enqueue(itemIds: itemIds, appState: appState, replacing: [])
    }

    func enqueue(itemIds: [String], appState: AppState, replacing old: [String]) {
        boundAppState = appState
        guard !itemIds.isEmpty else { return }

        var added = 0
        for rawId in itemIds {
            let iid = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !iid.isEmpty else { continue }
            if pendingSet.insert(iid).inserted {
                pendingOrder.append(iid)
                added += 1
            }
        }
        if added > 0 || !old.isEmpty {
            journal.checkpoint(app: appState, ids: pendingOrder, current: processingID, force: true, replacing: old, buffered: Array(pendingOCR.keys))
        }
        if added > 0 {
            if !isRunning && !isPaused {
                batchProcessed = 0
                batchTotal = pendingOrder.count
            } else {
                batchTotal += added
            }
            pendingCount = pendingOrder.count
            if isRunning {
                scheduler.updateTask(
                    id: schedulerTaskId,
                    detail: activeTaskLabel.isEmpty ? TroveL10n.f("ai.queue.pending", fallback: "待处理 %d 项", pendingCount) : activeTaskLabel,
                    processed: batchProcessed,
                    total: max(batchTotal, batchProcessed + pendingCount)
                )
            }
        }
        if appState.isSafeModeActive {
            activeTaskLabel = TroveL10n.t("ai.queue.safe_mode", fallback: "安全模式已暂停")
            return
        }
        if isEnabled && !isPaused && !pendingOrder.isEmpty {
            startLoopIfNeeded()
        } else if isEnabled && isPaused && !pendingOrder.isEmpty {
            activeTaskLabel = TroveL10n.f("ai.queue.paused", fallback: "已暂停（剩余 %d 项）", pendingOrder.count)
            ensureSchedulerTaskRegistered(state: .pausedUser)
        }
    }

    func pause() {
        guard !isPaused else { return }
        isPaused = true
    }

    func resume() {
        if isPaused {
            isPaused = false
        } else if isEnabled && !pendingOrder.isEmpty {
            startLoopIfNeeded()
        }
    }

    func cancelAll() {
        journal.save(ids: [], current: nil)
        journal.detach()
        clearPending()
    }

    private func clearPending() {
        processingID = nil
        queueGeneration &+= 1
        workerTask?.cancel()
        workerTask = nil
        pendingOrder.removeAll()
        pendingSet.removeAll()
        forcedVideoKeyframeIds.removeAll()
        forcedVLMEnrichIds.removeAll()
        pendingAIGCReconcileIds.removeAll()
        pendingOCR.removeAll()
        clearDeferredRetries()
        pendingCount = 0
        batchProcessed = 0
        batchTotal = 0
        activeTaskLabel = ""
        isRunning = false
        scheduler.finishTask(id: schedulerTaskId)
    }

    func resetForLibraryChange() {
        journal.save(ids: pendingOrder, current: processingID, buffered: Array(pendingOCR.keys))
        journal.detach()
        clearPending()
        processedSessionCount = 0
        skippedPrivacySessionCount = 0
        lastAIGCLinksReconciledCount = 0
        knownFocalItemIds = nil
        pendingFocalLayoutRefresh = false
    }

    private func clearDeferredRetries() {
        for task in deferredRetryTasks.values {
            task.cancel()
        }
        deferredRetryTasks.removeAll()
        deferredRetryAttempts.removeAll()
    }

    private func scheduleDeferredRetryIfEligible(itemId: String, appState: AppState, generation gen: UInt64) {
        let attempts = deferredRetryAttempts[itemId] ?? 0
        guard attempts < Self.deferredRetryDelaysSeconds.count else {
            deferredRetryTasks.removeValue(forKey: itemId)?.cancel()
            return
        }
        if deferredRetryAttempts[itemId] == nil && deferredRetryAttempts.count >= Self.maxDeferredRetryItems {
            return
        }
        let delaySec = Self.deferredRetryDelaysSeconds[attempts]
        deferredRetryAttempts[itemId] = attempts + 1
        deferredRetryTasks[itemId]?.cancel()
        let capturedLib = appState.libHandle
        deferredRetryTasks[itemId] = Task { @MainActor [weak self, weak appState, weak capturedLib] in
            try? await Task.sleep(nanoseconds: delaySec * 1_000_000_000)
            guard !Task.isCancelled,
                  let self,
                  self.queueGeneration == gen,
                  let appState,
                  let capturedLib,
                  appState.libHandle === capturedLib,
                  !appState.isSafeModeActive
            else { return }
            self.deferredRetryTasks.removeValue(forKey: itemId)
            self.enqueue(itemIds: [itemId], appState: appState)
        }
    }

    /// Opportunistically re-enqueues a deferred iCloud/PhotoKit item the moment L0 bake or hydration decodes it.
    func notifyItemDecodedOpportunistically(itemId: String, appState: AppState) {
        guard !itemId.isEmpty,
              !appState.isSafeModeActive,
              isEnabled,
              deferredRetryAttempts[itemId] != nil || deferredRetryTasks[itemId] != nil
        else { return }
        deferredRetryTasks.removeValue(forKey: itemId)?.cancel()
        // Reset remaining attempt budget on confirmed decode so the freshly available preview runs cleanly.
        deferredRetryAttempts[itemId] = Self.deferredRetryDelaysSeconds.count - 1
        enqueue(itemIds: [itemId], appState: appState)
    }

    /// Drains any pending deferred iCloud/PhotoKit retry items immediately (e.g. when returning to Trove).
    func drainDeferredRetriesNow(appState: AppState) {
        guard !appState.isSafeModeActive, isEnabled, !deferredRetryTasks.isEmpty else { return }
        let ids = Array(deferredRetryTasks.keys)
        for iid in ids {
            deferredRetryTasks.removeValue(forKey: iid)?.cancel()
        }
        enqueue(itemIds: ids, appState: appState)
    }

    /// Deterministically awaits queue drain (used by headless verification probes).
    @discardableResult
    func waitUntilIdle(timeoutSeconds: TimeInterval = 15.0) async -> Bool {
        let deadline = CFAbsoluteTimeGetCurrent() + max(0.1, timeoutSeconds)
        while CFAbsoluteTimeGetCurrent() < deadline {
            let safePaused = boundAppState?.isSafeModeActive ?? false
            if !isRunning && (pendingOrder.isEmpty || isPaused || !isEnabled || safePaused) {
                return true
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return !isRunning && pendingOrder.isEmpty
    }

    // MARK: - Scheduler Registration & Background Worker Loop

    private func ensureSchedulerTaskRegistered(state: BackgroundTaskState? = nil) {
        let total = max(batchTotal, batchProcessed + pendingCount)
        if !scheduler.activeTasks.contains(where: { $0.id == schedulerTaskId }) {
            scheduler.registerTask(
                id: schedulerTaskId,
                kind: .silentIncremental,
                title: TroveL10n.t("ai.task.incremental", fallback: "后台静默增量索引"),
                detail: activeTaskLabel.isEmpty ? TroveL10n.f("ai.queue.pending", fallback: "待处理 %d 项", pendingCount) : activeTaskLabel,
                total: total,
                canCancel: true,
                onPause: { [weak self] in
                    self?.pause()
                },
                onResume: { [weak self] in
                    self?.resume()
                },
                onCancel: { [weak self] in
                    self?.cancelAll()
                }
            )
        }
        scheduler.updateTask(
            id: schedulerTaskId,
            detail: activeTaskLabel.isEmpty ? TroveL10n.f("ai.queue.pending", fallback: "待处理 %d 项", pendingCount) : activeTaskLabel,
            processed: batchProcessed,
            total: total,
            state: state
        )
    }

    private func stopWorkerPreservingQueue() {
        restoreInFlightItem()
        restoreBufferedOCR()
        journal.save(ids: pendingOrder, current: nil)
        queueGeneration &+= 1
        workerTask?.cancel()
        workerTask = nil
        isRunning = false
    }

    private func startLoopIfNeeded() {
        guard isEnabled, !isPaused, workerTask == nil, !pendingOrder.isEmpty else { return }
        if boundAppState?.isSafeModeActive == true {
            activeTaskLabel = TroveL10n.t("ai.queue.safe_mode", fallback: "安全模式已暂停")
            return
        }
        queueGeneration &+= 1
        let gen = queueGeneration
        isRunning = true
        if batchTotal < batchProcessed + pendingOrder.count {
            batchTotal = batchProcessed + pendingOrder.count
        }
        ensureSchedulerTaskRegistered()

        workerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runWorkerLoop(generation: gen)
        }
    }

    private func restoreInFlightItem() {
        if let id = processingID, pendingSet.insert(id).inserted {
            pendingOrder.insert(id, at: pendingOrder.startIndex)
            pendingCount = pendingOrder.count
        }
        processingID = nil
    }

    private func restoreBufferedOCR() {
        for id in pendingOCR.keys where pendingSet.insert(id).inserted {
            pendingOrder.insert(id, at: pendingOrder.startIndex)
            batchProcessed = max(0, batchProcessed - 1)
        }
        pendingOCR.removeAll()
        pendingCount = pendingOrder.count
    }

    private func flushOCR(in app: AppState, lib: TroveLibraryHandle, generation: UInt64) async {
        guard !pendingOCR.isEmpty else { return }
        var texts = [String: String](), empty = [String: String]()
        let restricted = app.restrictedAIFolderIds()
        for (id, result) in pendingOCR {
            guard let idx = app.itemIndex(forItemId: id), let brief = lib.itemBrief(itemIdx: idx),
                  brief.id == id, brief.isDeleted != true,
                  AppState.isAIIndexingAllowed(brief: brief, restrictedAIFolderIds: restricted),
                  VisionIntelligence.ocrItemStamp(lib: lib, itemIdx: idx, brief: brief) == result.stamp else { continue }
            if result.text.isEmpty { empty[id] = result.stamp }
            else { texts[id] = result.text }
        }
        await app.extendedMeta.mergeOCRBatchAsync(results: texts, emptyStamps: empty, lib: lib)
        guard queueGeneration == generation, app.libHandle === lib else { return }
        pendingOCR.removeAll(keepingCapacity: true)
    }

    private func runWorkerLoop(generation gen: UInt64) async {
        defer {
            if queueGeneration == gen {
                isRunning = false
                workerTask = nil
                boundAppState?.semanticEngine.flushSilentPersistenceIfNeeded()
                if !pendingOCR.isEmpty { restoreBufferedOCR() }
                if isPaused && !pendingOrder.isEmpty {
                    activeTaskLabel = TroveL10n.f("ai.queue.paused", fallback: "已暂停（剩余 %d 项）", pendingOrder.count)
                    ensureSchedulerTaskRegistered(state: .pausedUser)
                } else {
                    if boundAppState?.isSafeModeActive != true {
                        activeTaskLabel = ""
                    }
                    if pendingOrder.isEmpty {
                        batchProcessed = 0
                        batchTotal = 0
                    }
                    scheduler.finishTask(id: schedulerTaskId)
                    // New imports can arrive during the final asynchronous flush.
                    if !pendingOrder.isEmpty && boundAppState?.isSafeModeActive == false { startLoopIfNeeded() }
                }
            }
        }

        while queueGeneration == gen && isEnabled && !isPaused && !Task.isCancelled && !pendingOrder.isEmpty {
            guard let appState = boundAppState, let lib = appState.libHandle else {
                pendingOrder.removeAll()
                pendingSet.removeAll()
                pendingCount = 0
                break
            }

            // Respect Safe Mode immediately.
            if appState.isSafeModeActive {
                activeTaskLabel = TroveL10n.t("ai.queue.safe_mode", fallback: "安全模式已暂停")
                break
            }

            if pendingOCR.count >= 8 || (!pendingOCR.isEmpty && ProcessInfo.processInfo.systemUptime - ocrBatchStarted >= 1) {
                await flushOCR(in: appState, lib: lib, generation: gen)
                guard gen == queueGeneration, appState.libHandle === lib else { break }
            }

            // Cooperatively yield to foreground batch indexing jobs (zero dual-queue contention).
            if appState.semanticEngine.isBuilding
                || appState.faceEngine.isScanning
                || appState.vision.isIndexingOCR
            {
                activeTaskLabel = TroveL10n.t("ai.queue.waiting", fallback: "等待前台批量索引完成…")
                ensureSchedulerTaskRegistered(state: .queued)
                try? await Task.sleep(nanoseconds: 250_000_000)
                continue
            }

            // Cooperatively acquire thermal/power/120Hz interaction slot from TroveBackgroundScheduler.
            if scheduler.throttleLevel == .paused {
                activeTaskLabel = TroveL10n.t("ai.queue.cooling", fallback: "高温自动暂停，等待降温…")
                ensureSchedulerTaskRegistered(state: .pausedThermal)
            }
            do {
                try await scheduler.waitForComputeSlot(kind: .silentIncremental)
            } catch {
                break
            }

            guard queueGeneration == gen && isEnabled && !isPaused && !Task.isCancelled && !pendingOrder.isEmpty else {
                break
            }
            guard appState.libHandle === lib && !appState.isSafeModeActive else {
                break
            }

            let itemId = pendingOrder.removeFirst()
            processingID = itemId
            defer {
                if queueGeneration == gen {
                    if appState.isSafeModeActive { restoreInFlightItem() }
                    processingID = nil
                    journal.checkpoint(app: appState, ids: pendingOrder, current: nil, force: false,
                                       buffered: Array(pendingOCR.keys))
                }
            }
            pendingSet.remove(itemId)
            pendingCount = pendingOrder.count

            guard let idx = appState.itemIndex(forItemId: itemId),
                  let brief = lib.itemBrief(itemIdx: idx),
                  brief.isDeleted != true
            else {
                batchProcessed += 1
                ensureSchedulerTaskRegistered(state: .running)
                continue
            }

            // Strictly honor folder & item-level AI privacy boundaries.
            guard appState.isAIIndexingAllowed(itemIdx: idx) else {
                skippedPrivacySessionCount += 1
                batchProcessed += 1
                ensureSchedulerTaskRegistered(state: .running)
                continue
            }

            let extLower = AICoreMLSupport.normalizedExtension(brief.ext)
            let rawOrigPath = lib.originalPath(itemIdx: idx)
            let rawThumbPath = lib.thumbPath(itemIdx: idx)
            let skipDataless = appState.cloudSyncPolicy.skipCloudOnlyInBackgroundAI
            let origPath: String? = (skipDataless && ICloudPlatformService.isDataless(path: rawOrigPath)) ? nil : rawOrigPath
            let thumbPath: String? = (skipDataless && ICloudPlatformService.isDataless(path: rawThumbPath)) ? nil : rawThumbPath
            if skipDataless && origPath == nil && thumbPath == nil {
                batchProcessed += 1
                ensureSchedulerTaskRegistered(state: .running)
                continue
            }
            let stamp = VisionIntelligence.ocrItemStamp(lib: lib, itemIdx: idx, brief: brief)

            // 1. Auto-OCR (built-in Vision + PDFKit native text + Video keyframes; zero model download)
            if autoOCREnabled
                && !appState.vision.isIndexingOCR
                && VisionIntelligence.isOCRSupportedExtension(extLower)
                && appState.extendedMeta.ocrCache[itemId] == nil
                && appState.extendedMeta.ocrEmptyCache[itemId] != stamp
            {
                activeTaskLabel = TroveL10n.f("ai.queue.ocr", fallback: "静默文字识别：%@", brief.name)
                ensureSchedulerTaskRegistered(state: .running)
                let ocrWorker = Task.detached(priority: .background) { () -> String? in
                    guard !Task.isCancelled else { return nil }
                    return try? VisionIntelligence.extractTextSync(originalPath: origPath, thumbPath: thumbPath, ext: extLower)
                }
                let ocrOutcome = await withTaskCancellationHandler {
                    await ocrWorker.value
                } onCancel: {
                    ocrWorker.cancel()
                }

                if Task.isCancelled || queueGeneration != gen {
                    break
                }

                if let text = ocrOutcome {
                    if pendingOCR.isEmpty { ocrBatchStarted = ProcessInfo.processInfo.systemUptime }
                    pendingOCR[itemId] = (stamp, text)
                }
            }

            // Interaction or memory pressure can start during a single photo.
            // Reacquire before launching the next model, not just the next photo.
            func continueItem() async -> Bool {
                let shouldWait = scheduler.shouldYieldBetweenStages
                if shouldWait {
                    do { try await scheduler.waitForComputeSlot(kind: .silentIncremental) }
                    catch { return false }
                }
                guard gen == queueGeneration, !Task.isCancelled, !appState.isSafeModeActive,
                      appState.libHandle === lib else { return false }
                if shouldWait && lib.itemId(itemIdx: idx) != itemId {
                    restoreInFlightItem()
                    return false
                }
                return true
            }
            guard await continueItem() else { break }

            // 1b. Silent zero-download Vision Attention Saliency (`focal_x`/`focal_y`) for writable SQLite libraries
            if appState.libraryKind != .eagleLegacy
                && lib.isWritable
                && SmartCullingEngine.supportedImageExts.contains(extLower)
                && appState.libHandle === lib
                && appState.isAIIndexingAllowed(itemIdx: idx)
                && !VaultCacheGate.shared.isVaultAsset(itemIdx: idx, itemId: itemId, lib: lib, libraryPath: appState.libraryPath)
            {
                if knownFocalItemIds == nil {
                    knownFocalItemIds = await Task.detached(priority: .background) {
                        VisionIntelligence.existingFocalItemIds(lib: lib)
                    }.value
                }
                if Task.isCancelled || queueGeneration != gen {
                    break
                }
                if knownFocalItemIds?.contains(itemId) != true,
                   let saliencyPath = thumbPath ?? origPath
                {
                    let focalWorker = Task.detached(priority: .background) { () -> Bool in
                        if Task.isCancelled { return false }
                        guard let pt = VisionIntelligence.computeAttentionFocalPointSync(
                            imagePath: saliencyPath,
                            maxSide: 512
                        ) else {
                            return false
                        }
                        return VisionIntelligence.persistFocalPoint(itemId: itemId, focal: pt, lib: lib)
                    }
                    let didPersistFocal = await withTaskCancellationHandler {
                        await focalWorker.value
                    } onCancel: {
                        focalWorker.cancel()
                    }
                    knownFocalItemIds?.insert(itemId)
                    if didPersistFocal {
                        pendingFocalLayoutRefresh = true
                    }
                }
            }

            guard await continueItem() else { break }

            // 2. Auto-Semantic (SILENT ONLY when SigLIP 2 is ALREADY installed; never prompts download)
            var itemDeferredNotReady = false
            let semPackId = appState.aiModels.activeSemanticPackId
            if autoSemanticEnabled
                && AIModelManager.isPackReady(semPackId)
                && !appState.semanticEngine.isBuilding
                && appState.libHandle === lib
                && appState.isAIIndexingAllowed(itemIdx: idx)
            {
                activeTaskLabel = TroveL10n.f("ai.queue.semantic", fallback: "静默语义索引：%@", brief.name)
                ensureSchedulerTaskRegistered(state: .running)
                let semOutcome = await appState.semanticEngine.indexSingleItemSilentlyWithOutcome(
                    itemIdx: idx,
                    appState: appState,
                    packId: semPackId
                )
                if semOutcome == .deferredNotReady {
                    itemDeferredNotReady = true
                }
            }

            guard await continueItem() else { break }

            // 3. Auto-Face (SILENT ONLY when face pack is ALREADY installed; never prompts download)
            let facePackId = appState.aiModels.activeFaceSpec.id
            if autoFaceEnabled
                && AIModelManager.isPackReady(facePackId)
                && !appState.faceEngine.isScanning
                && FaceRecognitionEngine.isFaceSupportedExtension(extLower)
                && appState.libHandle === lib
                && appState.isAIIndexingAllowed(itemIdx: idx)
            {
                activeTaskLabel = TroveL10n.f("ai.queue.face", fallback: "静默人物识别：%@", brief.name)
                ensureSchedulerTaskRegistered(state: .running)
                let faceOutcome = await appState.faceEngine.indexSingleItemSilentlyWithOutcome(
                    itemIdx: idx,
                    appState: appState
                )
                if faceOutcome == .deferredNotReady {
                    itemDeferredNotReady = true
                }
            }

            if itemDeferredNotReady {
                scheduleDeferredRetryIfEligible(itemId: itemId, appState: appState, generation: gen)
            } else {
                deferredRetryTasks.removeValue(forKey: itemId)?.cancel()
                deferredRetryAttempts.removeValue(forKey: itemId)
            }

            guard await continueItem() else { break }

            // 4. Optional Auto-SmartCulling (opt-in only, 0 MB weights, strictly gated on privacy)
            if autoSmartCullingEnabled
                && !SmartCullingEngine.shared.isAnalyzing
                && SmartCullingEngine.supportedImageExts.contains(extLower)
                && SmartCullingEngine.shared.metrics(for: itemId) == nil
                && appState.libHandle === lib
                && appState.isAIIndexingAllowed(itemIdx: idx)
            {
                activeTaskLabel = TroveL10n.f("ai.queue.culling", fallback: "静默审片评估：%@", brief.name)
                ensureSchedulerTaskRegistered(state: .running)
                _ = await SmartCullingEngine.shared.analyzeSingleItem(
                    itemIdx: idx,
                    appState: appState
                )
            }

            guard await continueItem() else { break }

            // 5. Optional Idle Video Keyframe Shot-Cut Indexing into Rust mmap VecIndex + SQLite video_keyframes
            let wantVideoKF = autoVideoKeyframesEnabled || forcedVideoKeyframeIds.remove(itemId) != nil
            if wantVideoKF
                && AIModelManager.isPackReady(semPackId)
                && !appState.semanticEngine.isBuilding
                && !appState.semanticEngine.isIndexingVideoKeyframes
                && SemanticSearchEngine.supportedVideoExts.contains(extLower)
                && appState.libHandle === lib
                && appState.isAIIndexingAllowed(itemIdx: idx)
            {
                activeTaskLabel = TroveL10n.f("ai.queue.video", fallback: "闲时视频关键帧编码：%@", brief.name)
                ensureSchedulerTaskRegistered(state: .running)
                _ = await appState.semanticEngine.indexSingleVideoKeyframesSilently(
                    itemIdx: idx,
                    appState: appState,
                    packId: semPackId
                )
            }

            guard await continueItem() else { break }

            // 6. Optional Idle Local VLM Enrichment (127.0.0.1 loopback only, 0 popups, falls off in O(1) when offline)
            let wantVLM = autoLocalVLMEnabled || forcedVLMEnrichIds.remove(itemId) != nil
            if wantVLM
                && !LocalVLMHub.shared.isEnriching
                && SmartCullingEngine.supportedImageExts.contains(extLower)
                && LocalVLMHub.shared.record(for: itemId) == nil
                && appState.libHandle === lib
                && appState.isAIIndexingAllowed(itemIdx: idx)
            {
                activeTaskLabel = TroveL10n.f("ai.queue.vlm", fallback: "闲时本地 VLM 理解：%@", brief.name)
                ensureSchedulerTaskRegistered(state: .running)
                _ = await LocalVLMHub.shared.enrichSingleItemSilently(
                    itemIdx: idx,
                    appState: appState
                )
            }

            if Task.isCancelled || queueGeneration != gen {
                break
            }

            if appState.libraryKind != .eagleLegacy && lib.isWritable && Self.aigcCandidateExts.contains(extLower) {
                pendingAIGCReconcileIds.insert(itemId)
                if pendingAIGCReconcileIds.count >= 32 {
                    await flushPendingAIGCLinkReconcile(lib: lib, appState: appState, generation: gen)
                }
            }

            processedSessionCount += 1
            batchProcessed += 1
            ensureSchedulerTaskRegistered(state: .running)

            if !pendingOrder.isEmpty && !scheduler.fullSpeed && throttleNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: throttleNanoseconds)
            }
        }

        if queueGeneration == gen,
           !Task.isCancelled,
           let appState = boundAppState,
           let lib = appState.libHandle
        {
            if !appState.isSafeModeActive && !pendingOCR.isEmpty {
                await flushOCR(in: appState, lib: lib, generation: gen)
                guard gen == queueGeneration, appState.libHandle === lib else { return }
                journal.checkpoint(app: appState, ids: pendingOrder, current: nil, force: true)
            }
            guard !appState.isSafeModeActive else { return }
            if !pendingAIGCReconcileIds.isEmpty {
                await flushPendingAIGCLinkReconcile(lib: lib, appState: appState, generation: gen)
            }
            guard gen == queueGeneration, appState.libHandle === lib else { return }
            if pendingOrder.isEmpty {
                await appState.faceEngine.finishSilentIndexing(appState: appState)
            }
            guard gen == queueGeneration, appState.libHandle === lib else { return }
            if pendingFocalLayoutRefresh {
                pendingFocalLayoutRefresh = false
                if appState.libHandle === lib {
                    appState.recomputeLayoutOnly(animateTransition: false)
                }
            }
        }
    }

    private func flushPendingAIGCLinkReconcile(
        lib: TroveLibraryHandle,
        appState: AppState,
        generation gen: UInt64
    ) async {
        guard appState.libraryKind != .eagleLegacy,
              lib.isWritable,
              !pendingAIGCReconcileIds.isEmpty
        else {
            pendingAIGCReconcileIds.removeAll()
            return
        }
        let ids = Array(pendingAIGCReconcileIds)
        pendingAIGCReconcileIds.removeAll(keepingCapacity: true)
        let res = await Task.detached(priority: .background) {
            lib.reconcileAIGCLinks(assetIds: ids, dryRun: false)
        }.value
        guard queueGeneration == gen, appState.libHandle === lib, let res else { return }
        if res.created > 0 {
            lastAIGCLinksReconciledCount += res.created
        }
    }
}
