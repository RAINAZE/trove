import Foundation

/// Portable user-preference bundle shared across Tier 1 (JSON file export/import in iCloud Drive)
/// and Tier 2 (`NSUbiquitousKeyValueStore`, strictly gated by `ICloudEntitlements.current.hasKeyValueStore`).
struct TrovePortablePreferencesDocument: Codable, Equatable, Sendable {
    var schemaVersion: Int = 1
    var updatedAt: TimeInterval = Date().timeIntervalSince1970
    var sourceHostName: String = ICloudPlatformService.currentHostName()
    var appearanceMode: String
    var languagePreference: String
    var semanticSensitivity: String
    var lightboxStageBackground: String
    var syncPolicy: ICloudSyncPolicy
    var displayOptions: CanvasDisplayOptions
    var assetOpenPreferences: AssetOpenPreferences? = nil
}

@MainActor
final class ICloudKVSBridge: ObservableObject {
    @Published private(set) var isKVSEnabled: Bool
    @Published private(set) var lastSyncedAt: Date? = nil
    @Published private(set) var statusDescription: String

    private static let kvsBlobKey = LegacyDefaultsMigrator.portablePreferencesKVSKey
    private var observerToken: NSObjectProtocol?
    private weak var boundAppState: AppState?

    init() {
        let entitled = ICloudEntitlements.current.hasKeyValueStore
        self.isKVSEnabled = entitled
        self.statusDescription = entitled
            ? "已启用 iCloud 键值云同步（NSUbiquitousKeyValueStore）"
            : "标准构建模式：可使用便携偏好配置文件（JSON）在多台 Mac 间导入/导出同步偏好"
    }

    deinit {
        if let token = observerToken {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func attach(appState: AppState) {
        self.boundAppState = appState
        guard isKVSEnabled else { return }
        installExternalChangeObserverIfNeeded()
        _ = NSUbiquitousKeyValueStore.default.synchronize()
    }

    func detach() {
        if let token = observerToken {
            NotificationCenter.default.removeObserver(token)
            observerToken = nil
        }
        boundAppState = nil
    }

    // MARK: - Tier 2: Runtime-Gated NSUbiquitousKeyValueStore

    /// Pushes lightweight preferences to `NSUbiquitousKeyValueStore` ONLY when entitled.
    @discardableResult
    func pushPreferencesToKVSIfEntitled(from appState: AppState) -> Bool {
        guard isKVSEnabled, ICloudEntitlements.current.hasKeyValueStore else {
            return false
        }
        guard let data = encodePortablePreferences(from: appState),
              data.count <= 900 * 1024
        else { return false }
        let store = NSUbiquitousKeyValueStore.default
        store.set(data, forKey: Self.kvsBlobKey)
        let ok = store.synchronize()
        if ok {
            lastSyncedAt = Date()
        }
        return ok
    }

    /// Pulls lightweight preferences from `NSUbiquitousKeyValueStore` ONLY when entitled.
    @discardableResult
    func pullPreferencesFromKVSIfEntitled(into appState: AppState) -> Bool {
        guard isKVSEnabled, ICloudEntitlements.current.hasKeyValueStore else {
            return false
        }
        let store = NSUbiquitousKeyValueStore.default
        _ = store.synchronize()
        guard let data = store.data(forKey: Self.kvsBlobKey)
            ?? store.data(forKey: LegacyDefaultsMigrator.legacyPortablePreferencesKVSKey)
        else { return false }
        let applied = applyPortablePreferences(data, to: appState)
        if applied {
            lastSyncedAt = Date()
        }
        return applied
    }

    private func installExternalChangeObserverIfNeeded() {
        guard observerToken == nil, isKVSEnabled else { return }
        observerToken = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let st = self.boundAppState else { return }
                _ = self.pullPreferencesFromKVSIfEntitled(into: st)
            }
        }
    }

    // MARK: - Tier 1: Portable Sync-Preset JSON (Works on 100% of Builds Without Entitlements)

    func defaultPortablePresetURL(provider: CloudStorageProvider) -> URL? {
        provider.defaultTroveCloudFolderURL?.appendingPathComponent("TrovePreferences.json")
    }

    func encodePortablePreferences(from appState: AppState) -> Data? {
        let doc = TrovePortablePreferencesDocument(
            appearanceMode: appState.appearanceMode.rawValue,
            languagePreference: appState.languagePreference.rawValue,
            semanticSensitivity: appState.semanticSensitivity.rawValue,
            lightboxStageBackground: appState.lightboxStageBackground.rawValue,
            syncPolicy: appState.cloudSyncPolicy,
            displayOptions: appState.displayOptions,
            assetOpenPreferences: appState.assetOpenPreferences
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? enc.encode(doc)
    }

    @discardableResult
    func applyPortablePreferences(_ data: Data, to appState: AppState) -> Bool {
        guard let doc = try? JSONDecoder().decode(TrovePortablePreferencesDocument.self, from: data) else {
            return false
        }
        if let mode = AppearanceMode(rawValue: doc.appearanceMode) {
            appState.appearanceMode = mode
        }
        if let lang = TroveLanguagePreference(rawValue: doc.languagePreference) {
            appState.languagePreference = lang
        }
        if let sens = SemanticSensitivity(rawValue: doc.semanticSensitivity) {
            appState.semanticSensitivity = sens
        }
        if let bg = LightboxStageBackground(rawValue: doc.lightboxStageBackground) {
            appState.lightboxStageBackground = bg
        }
        if let openPrefs = doc.assetOpenPreferences {
            appState.assetOpenPreferences = openPrefs
        }
        appState.updateCloudSyncPolicy { $0 = doc.syncPolicy }
        appState.updateDisplayOptions(doc.displayOptions, relayout: appState.libHandle != nil)
        lastSyncedAt = Date()
        return true
    }

    func exportPortablePreset(from appState: AppState, to url: URL) throws {
        guard let data = encodePortablePreferences(from: appState) else {
            throw ICloudPlatformError.cloudUnavailable("编码偏好配置失败")
        }
        try Self.writeCoordinatedPresetData(data, to: url)
        lastSyncedAt = Date()
    }

    func importPortablePreset(from url: URL, into appState: AppState) throws {
        let data = try Self.readCoordinatedPresetData(from: url)
        guard applyPortablePreferences(data, to: appState) else {
            throw ICloudPlatformError.cloudUnavailable("无效的 Trove 偏好配置文件")
        }
    }

    /// Off-MainActor coordinated preset export suitable for SwiftUI button actions on iCloud Drive paths.
    func exportPortablePresetAsync(from appState: AppState, to url: URL) async throws {
        guard let data = encodePortablePreferences(from: appState) else {
            throw ICloudPlatformError.cloudUnavailable("编码偏好配置失败")
        }
        let targetURL = url.standardizedFileURL
        try await Task.detached(priority: .userInitiated) {
            try Self.writeCoordinatedPresetData(data, to: targetURL)
        }.value
        lastSyncedAt = Date()
    }

    /// Off-MainActor coordinated preset import suitable for SwiftUI button actions on iCloud Drive paths.
    func importPortablePresetAsync(from url: URL, into appState: AppState) async throws {
        let sourceURL = url.standardizedFileURL
        let data = try await Task.detached(priority: .userInitiated) {
            try Self.readCoordinatedPresetData(from: sourceURL)
        }.value
        guard applyPortablePreferences(data, to: appState) else {
            throw ICloudPlatformError.cloudUnavailable("无效的 Trove 偏好配置文件")
        }
    }

    private nonisolated static func writeCoordinatedPresetData(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var coordErr: NSError?
        var writeErr: Error?
        let coord = NSFileCoordinator(filePresenter: nil)
        coord.coordinate(writingItemAt: url, options: .forReplacing, error: &coordErr) { writable in
            do {
                try data.write(to: writable, options: .atomic)
            } catch {
                writeErr = error
            }
        }
        if let writeErr { throw writeErr }
        if let coordErr { throw coordErr }
    }

    private nonisolated static func readCoordinatedPresetData(from url: URL) throws -> Data {
        var coordErr: NSError?
        var readErr: Error?
        var loadedData: Data?
        let coord = NSFileCoordinator(filePresenter: nil)
        coord.coordinate(readingItemAt: url, options: [], error: &coordErr) { readable in
            do {
                loadedData = try Data(contentsOf: readable)
            } catch {
                readErr = error
            }
        }
        if let readErr { throw readErr }
        if let coordErr { throw coordErr }
        guard let data = loadedData else {
            throw ICloudPlatformError.cloudUnavailable("无法读取 Trove 偏好配置文件")
        }
        return data
    }
}
