@preconcurrency import Foundation

/// Per-library `NSFilePresenter` running strictly on a dedicated serial background `OperationQueue`
/// (never on the MainActor) to coordinate remote iCloud Drive updates, `NSFileVersion` conflict
/// discovery, package moves, and safe SQLite suspend/resume across `filecoordinationd` writers.
final class ICloudLibraryFilePresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    struct Callbacks: Sendable {
        let onSuspendStore: @Sendable () -> Void
        let onResumeStoreAndReload: @Sendable (_ reason: String) -> Void
        let onExternalChange: @Sendable () -> Void
        let onConflictVersionsChanged: @Sendable () -> Void
        let onMoved: @Sendable (_ newURL: URL) -> Void
        let onDeleted: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var _presentedItemURL: URL?
    private let _operationQueue: OperationQueue
    private let debounceQueue = DispatchQueue(label: "com.trove.icloud.presenter.debounce", qos: .utility)
    private var changeDebounceWork: DispatchWorkItem?
    private var isRegistered: Bool = false
    private let callbacks: Callbacks

    var presentedItemURL: URL? {
        lock.withLock { _presentedItemURL }
    }

    var presentedItemOperationQueue: OperationQueue {
        _operationQueue
    }

    init(presentedURL: URL, callbacks: Callbacks) {
        self._presentedItemURL = presentedURL.standardizedFileURL
        let q = OperationQueue()
        q.name = "com.trove.icloud.filepresenter"
        q.qualityOfService = .utility
        q.maxConcurrentOperationCount = 1
        self._operationQueue = q
        self.callbacks = callbacks
        super.init()
    }

    deinit {
        unregister()
    }

    func register() {
        let shouldRegister: Bool = lock.withLock {
            guard !isRegistered, _presentedItemURL != nil else { return false }
            isRegistered = true
            return true
        }
        guard shouldRegister else { return }
        NSFileCoordinator.addFilePresenter(self)
    }

    func unregister() {
        let shouldUnregister: Bool = lock.withLock {
            changeDebounceWork?.cancel()
            changeDebounceWork = nil
            guard isRegistered else { return false }
            isRegistered = false
            return true
        }
        guard shouldUnregister else { return }
        NSFileCoordinator.removeFilePresenter(self)
    }

    // MARK: - NSFilePresenter Protocol

    func relinquishPresentedItem(toWriter writer: @escaping ((() -> Void)?) -> Void) {
        // Suspend Rust SQLite file descriptor BEFORE handing the file to iCloud/Finder writer
        // so `fileproviderd` can replace `catalog.sqlite` atomically without corruption or deadlocks.
        callbacks.onSuspendStore()
        writer { [weak self] in
            guard let self else { return }
            self.callbacks.onResumeStoreAndReload("relinquish_writer_complete")
        }
    }

    func presentedItemDidChange() {
        scheduleDebouncedChange()
    }

    func presentedSubitemDidChange(at url: URL) {
        let name = url.lastPathComponent.lowercased()
        if name.contains("catalog.sqlite")
            || name.contains("manifest.json")
            || name.contains("sync-conflict")
            || name.contains("conflicted copy")
            || name.contains("sqlite-conflict")
        {
            scheduleDebouncedChange()
        }
    }

    func presentedItemDidGain(_ version: NSFileVersion) {
        callbacks.onConflictVersionsChanged()
    }

    func presentedItemDidLose(_ version: NSFileVersion) {
        callbacks.onConflictVersionsChanged()
    }

    func presentedItemDidResolveConflict(_ version: NSFileVersion) {
        callbacks.onConflictVersionsChanged()
    }

    func presentedItemDidMove(to newURL: URL) {
        let std = newURL.standardizedFileURL
        lock.withLock {
            _presentedItemURL = std
        }
        callbacks.onMoved(std)
    }

    func accommodatePresentedItemDeletion(completionHandler: @escaping (Error?) -> Void) {
        callbacks.onSuspendStore()
        callbacks.onDeleted()
        completionHandler(nil)
    }

    private func scheduleDebouncedChange() {
        let work = DispatchWorkItem { [weak self] in
            self?.callbacks.onExternalChange()
        }
        lock.withLock {
            changeDebounceWork?.cancel()
            changeDebounceWork = work
        }
        debounceQueue.asyncAfter(deadline: .now() + 0.40, execute: work)
    }
}

/// Ref-counted registry shared across `WorkspaceWindowManager` windows so two windows inspecting
/// the same iCloud Drive `.trovelib` register exactly ONE `NSFilePresenter` per canonical path.
final class ICloudFilePresenterRegistry: @unchecked Sendable {
    static let shared = ICloudFilePresenterRegistry()

    private struct Entry {
        let id: UUID
        let presenter: ICloudLibraryFilePresenter
        var canonPath: String
        var subscribers: [UUID: ICloudLibraryFilePresenter.Callbacks]
    }

    private let lock = NSLock()
    private var entriesById: [UUID: Entry] = [:]
    private var entryIdByCanonPath: [String: UUID] = [:]

    private init() {}

    func register(
        sessionId: UUID,
        presentedURL: URL,
        callbacks: ICloudLibraryFilePresenter.Callbacks
    ) {
        let canon = ImportPipelineController.canonicalNormalizedPath(presentedURL)
        guard !canon.isEmpty else { return }

        var presenterToStart: ICloudLibraryFilePresenter?
        lock.withLock {
            if let existingId = entryIdByCanonPath[canon], var existing = entriesById[existingId] {
                existing.subscribers[sessionId] = callbacks
                entriesById[existingId] = existing
                return
            }

            let entryId = UUID()
            let fanout = ICloudLibraryFilePresenter.Callbacks(
                onSuspendStore: { [weak self] in
                    for cb in self?.subscriberCallbacks(forEntryId: entryId) ?? [] {
                        cb.onSuspendStore()
                    }
                },
                onResumeStoreAndReload: { [weak self] reason in
                    for cb in self?.subscriberCallbacks(forEntryId: entryId) ?? [] {
                        cb.onResumeStoreAndReload(reason)
                    }
                },
                onExternalChange: { [weak self] in
                    for cb in self?.subscriberCallbacks(forEntryId: entryId) ?? [] {
                        cb.onExternalChange()
                    }
                },
                onConflictVersionsChanged: { [weak self] in
                    for cb in self?.subscriberCallbacks(forEntryId: entryId) ?? [] {
                        cb.onConflictVersionsChanged()
                    }
                },
                onMoved: { [weak self] newURL in
                    let cbs = self?.rekeyEntry(entryId: entryId, movedTo: newURL) ?? []
                    for cb in cbs {
                        cb.onMoved(newURL)
                    }
                },
                onDeleted: { [weak self] in
                    for cb in self?.subscriberCallbacks(forEntryId: entryId) ?? [] {
                        cb.onDeleted()
                    }
                }
            )
            let presenter = ICloudLibraryFilePresenter(presentedURL: presentedURL, callbacks: fanout)
            entriesById[entryId] = Entry(
                id: entryId,
                presenter: presenter,
                canonPath: canon,
                subscribers: [sessionId: callbacks]
            )
            entryIdByCanonPath[canon] = entryId
            presenterToStart = presenter
        }
        presenterToStart?.register()
    }

    func unregister(sessionId: UUID, presentedURL: URL? = nil) {
        var presentersToStop: [ICloudLibraryFilePresenter] = []
        lock.withLock {
            var matched = false
            if let presentedURL {
                let canon = ImportPipelineController.canonicalNormalizedPath(presentedURL)
                if let eid = entryIdByCanonPath[canon], var entry = entriesById[eid],
                   entry.subscribers.removeValue(forKey: sessionId) != nil
                {
                    matched = true
                    if entry.subscribers.isEmpty {
                        entriesById.removeValue(forKey: eid)
                        entryIdByCanonPath.removeValue(forKey: entry.canonPath)
                        presentersToStop.append(entry.presenter)
                    } else {
                        entriesById[eid] = entry
                    }
                }
            }
            // Fallback scan by `sessionId` covers both nil URL and entries re-keyed after `presentedItemDidMove`.
            if !matched {
                var emptyIds: [UUID] = []
                for (eid, var entry) in entriesById {
                    if entry.subscribers.removeValue(forKey: sessionId) != nil {
                        if entry.subscribers.isEmpty {
                            emptyIds.append(eid)
                            presentersToStop.append(entry.presenter)
                        } else {
                            entriesById[eid] = entry
                        }
                    }
                }
                for eid in emptyIds {
                    if let removed = entriesById.removeValue(forKey: eid) {
                        if entryIdByCanonPath[removed.canonPath] == eid {
                            entryIdByCanonPath.removeValue(forKey: removed.canonPath)
                        }
                    }
                }
            }
        }
        for p in presentersToStop {
            p.unregister()
        }
    }

    var activePresenterCount: Int {
        lock.withLock { entriesById.count }
    }

    private func rekeyEntry(entryId: UUID, movedTo newURL: URL) -> [ICloudLibraryFilePresenter.Callbacks] {
        let nextCanon = ImportPipelineController.canonicalNormalizedPath(newURL)
        return lock.withLock {
            guard var entry = entriesById[entryId] else { return [] }
            if !nextCanon.isEmpty && nextCanon != entry.canonPath {
                if entryIdByCanonPath[entry.canonPath] == entryId {
                    entryIdByCanonPath.removeValue(forKey: entry.canonPath)
                }
                entry.canonPath = nextCanon
                entryIdByCanonPath[nextCanon] = entryId
                entriesById[entryId] = entry
            }
            return Array(entry.subscribers.values)
        }
    }

    private func subscriberCallbacks(forEntryId entryId: UUID) -> [ICloudLibraryFilePresenter.Callbacks] {
        lock.withLock {
            Array(entriesById[entryId]?.subscribers.values ?? [:].values)
        }
    }
}
