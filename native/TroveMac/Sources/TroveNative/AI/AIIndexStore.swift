import Foundation

/// The model root may contain a second model and its own task. Never swap or
/// delete that root. Only the image index is versioned. Video stays in place.
struct AIIndexStore: Sendable {
    let root: URL
    init(_ directory: URL) {
        root = Self.isGeneration(directory.lastPathComponent) ? directory.deletingLastPathComponent() : directory
    }

    static func isGeneration(_ name: String) -> Bool {
        name.hasPrefix("index-") && name.count == 42 && UUID(uuidString: String(name.dropFirst(6))) != nil
    }

    private var pointer: URL { root.appendingPathComponent("active-index") }
    // A video task lives alongside its own vectors, independently of the
    // image generation pointer and image task in the model root.
    var video: AIIndexStore { AIIndexStore(root.appendingPathComponent("keyframes", isDirectory: true)) }
    var receipt: URL { root.appendingPathComponent("index-task.json") }

    func directory(_ id: UUID) -> URL {
        root.appendingPathComponent("index-" + id.uuidString, isDirectory: true)
    }

    var current: URL {
        guard let name = try? String(contentsOf: pointer, encoding: .utf8), Self.isGeneration(name) else { return root }
        return root.appendingPathComponent(name, isDirectory: true)
    }

    /// Called synchronously at the final MainActor generation check, after the
    /// worker has persisted both metadata and vectors and validated their count.
    func activate(_ id: UUID) throws {
        let target = directory(id)
        guard FileManager.default.fileExists(atPath: target.appendingPathComponent("index.json").path)
        else { throw CocoaError(.fileReadNoSuchFile) }
        try target.lastPathComponent.write(to: pointer, atomically: true, encoding: .utf8)
    }

    func retire(_ old: URL, face: Bool) {
        guard old != current else { return }
        if Self.isGeneration(old.lastPathComponent) {
            try? FileManager.default.removeItem(at: old)
            return
        }
        let files = ["index.json", "embs.bin"] + (face ? ["vec", "crops", "face_crops", "corrections.json"] : [])
        for file in files { try? FileManager.default.removeItem(at: old.appendingPathComponent(file)) }
        if !face { SemanticSearchEngine.removeVecIndexFiles(in: old) }
    }

    func load() -> AIIndexReceipt? {
        guard let data = try? Data(contentsOf: receipt),
              let task = try? JSONDecoder().decode(AIIndexReceipt.self, from: data),
              task.stage.map({ directory($0) != current }) ?? true else { return nil }
        return task
    }

    func discard(_ task: AIIndexReceipt?) {
        if let id = task?.stage, directory(id) != current {
            try? FileManager.default.removeItem(at: directory(id))
        }
        try? FileManager.default.removeItem(at: receipt)
    }
}

struct AIIndexReceipt: Codable, Sendable {
    var stage: UUID?
    var targets: [String]?
    var priority: [String] = []
    var limit = 0
    var mode: SemanticIndexMode = .update
    var failures: [String: String] = [:]
    var interrupted = true
    var error: String?
    var completed: Int?
    var total: Int?
    var faceQuality: Float?
    var videoFrameCount: Int?
    var videoModel: String?

    /// Only the Rust-approved IDs may be persisted. An empty list means no
    /// eligible items. Only a nil scope permits walking the whole library.
    func resolved(in plan: SemanticIndexPlan, keeping failures: [String: String]) -> Self {
        var saved = self
        saved.failures = failures
        if targets != nil || (stage == nil && limit > 0) { saved.targets = plan.jobs.map(\.id) }
        if !priority.isEmpty {
            let eligible = Set(plan.jobs.map(\.id))
            saved.priority = priority.filter(eligible.contains)
        }
        return saved
    }

    func progressMessage(completed: Int, total: Int, failed: Int, paused: Bool) -> String {
        if paused {
            return TroveL10n.f("ai.recovery.scopePaused", fallback: "已暂停。本次已处理 %d / %d 项。", completed, total)
        }
        return TroveL10n.f("ai.recovery.scopeDone", fallback: "本次范围内共 %d 项，已完成 %d 项，未完成 %d 项。",
                           total, total - failed, failed)
    }

    func checkpoint(completed: Int, total: Int, failures: [String: String]) -> Self {
        var latest = self
        latest.failures = failures
        latest.completed = completed
        latest.total = total
        latest.interrupted = true
        latest.error = nil
        return latest
    }

    func save(_ store: AIIndexStore) throws {
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
        if interrupted || !failures.isEmpty {
            try AICoreMLSupport.writeAtomicJSON(self, to: store.receipt)
        } else if FileManager.default.fileExists(atPath: store.receipt.path) {
            try FileManager.default.removeItem(at: store.receipt)
        }
    }

    func prioritize<T>(_ jobs: inout [T], id: KeyPath<T, String>) {
        guard !priority.isEmpty else { return }
        let preferred = Set(priority)
        jobs = jobs.filter { preferred.contains($0[keyPath: id]) } + jobs.filter { !preferred.contains($0[keyPath: id]) }
    }
}

enum AIRecoveryText {
    static func t(_ key: String) -> String {
        TroveL10n.t("ai.recovery." + key, fallback: key)
    }
}
