import Foundation

/// Persisted client settings for offloading VLM tagging, Embedding, and Rerank
/// to an external LAN GPU Worker (or Cloud API fallback), keeping macOS clients
/// thin and memory-flat on 8 GB / older Apple Silicon & Intel Macs.
enum RemoteWorkerMode: String, Codable, CaseIterable, Sendable {
    case lanWorker = "lan_worker"
    case cloudApi = "cloud_api"
    case disabled = "disabled"
}

struct RemoteWorkerSettings: Codable, Equatable, Sendable {
    var mode: RemoteWorkerMode = .disabled
    var lanWorkerURL: String = "http://127.0.0.1:8790"
    var lanWorkerToken: String = ""
    var cloudAPIURL: String = ""
    var cloudAPIToken: String = ""
    var cloudFallbackEnabled: Bool = true
    var timeoutMs: Int = 30_000

    static let `default` = RemoteWorkerSettings()

    static func configFileURL() -> URL {
        TrovePaths.appSupportDir().appendingPathComponent("remote-worker-config.json")
    }

    static func load() -> RemoteWorkerSettings {
        let url = configFileURL()
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(RemoteWorkerSettings.self, from: data)
        else {
            return .default
        }
        return decoded
    }

    @discardableResult
    func save() -> Bool {
        let url = Self.configFileURL()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }
}
