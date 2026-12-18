import Combine
import Foundation

struct VisualRecipeEntry: Identifiable, Hashable, Sendable {
    var id: String { itemId }
    let itemId: String
    var itemIdx: UInt32?
    var displayName: String
    var thumbPath: String?
    /// Signed weight in `[-1.5, +1.5]` (positive adds visual traits, negative suppresses them).
    var weight: Float

    var isPositive: Bool { weight >= 0 }
    var magnitude: Float { abs(weight) }
}

struct VisualRecipeSearchOutput: Sendable {
    let hits: [SemanticHit]
    let missingItemIds: [String]
}

/// Per-window session state holding active positive/negative visual recipe terms (`w₁·A + w₂·B - w₃·C`).
@MainActor
final class VisualRecipeSessionStore: ObservableObject {
    @Published var entries: [VisualRecipeEntry] = []
    @Published var textOverlay: String = ""
    @Published var textWeight: Float = 0.35
    @Published var excludeInputItems: Bool = true
    @Published var isSearching: Bool = false
    @Published var lastMissingCount: Int = 0
    @Published var lastResultCount: Int? = nil

    var hasActiveTerms: Bool {
        entries.contains { abs($0.weight) > 0.01 }
            || !textOverlay.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func upsertEntry(itemId: String, itemIdx: UInt32?, displayName: String, thumbPath: String?, weight: Float) {
        let clamped = max(-1.5, min(1.5, weight))
        if let idx = entries.firstIndex(where: { $0.itemId == itemId }) {
            entries[idx].weight = clamped
            entries[idx].itemIdx = itemIdx ?? entries[idx].itemIdx
            if !displayName.isEmpty { entries[idx].displayName = displayName }
            if let thumbPath, !thumbPath.isEmpty { entries[idx].thumbPath = thumbPath }
        } else {
            entries.append(VisualRecipeEntry(
                itemId: itemId,
                itemIdx: itemIdx,
                displayName: displayName.isEmpty ? itemId : displayName,
                thumbPath: thumbPath,
                weight: clamped
            ))
        }
    }

    func setSign(itemId: String, positive: Bool) {
        guard let idx = entries.firstIndex(where: { $0.itemId == itemId }) else { return }
        let mag = max(0.1, abs(entries[idx].weight))
        entries[idx].weight = positive ? mag : -mag
    }

    func setMagnitude(itemId: String, magnitude: Float) {
        guard let idx = entries.firstIndex(where: { $0.itemId == itemId }) else { return }
        let mag = max(0.1, min(1.5, magnitude))
        entries[idx].weight = entries[idx].isPositive ? mag : -mag
    }

    func removeEntry(itemId: String) {
        entries.removeAll { $0.itemId == itemId }
    }

    func clear() {
        entries.removeAll()
        textOverlay = ""
        textWeight = 0.35
        excludeInputItems = true
        isSearching = false
        lastMissingCount = 0
        lastResultCount = nil
    }

    var formulaSummary: String {
        let letters = ["A", "B", "C", "D", "E", "F", "G", "H"]
        var parts: [String] = []
        for (i, entry) in entries.prefix(8).enumerated() {
            let sym = i < letters.count ? letters[i] : "#\(i + 1)"
            let sign = entry.isPositive ? "+" : "-"
            parts.append(String(format: "%@%.1f·%@", sign, entry.magnitude, sym))
        }
        let cleanText = textOverlay.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanText.isEmpty && textWeight > 0.01 {
            parts.append(String(format: "+%.2f·\"%@\"", textWeight, String(cleanText.prefix(16))))
        }
        return parts.joined(separator: " ")
    }
}

/// Persist the reusable search intent, never filesystem paths, cache indexes or thumbnails.
struct VisualRecipePreset: Codable, Identifiable {
    struct Term: Codable {
        let id: String
        let weight: Float
    }
    let id: UUID
    let name: String
    let libraryID: String
    let terms: [Term]
    let text: String
    let textWeight: Float
    let excludeInputs: Bool

    @MainActor init(name: String, app: AppState) {
        id = UUID()
        libraryID = app.workbench.libraryID
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let recipe = app.visualRecipe
        terms = recipe.entries.map { Term(id: $0.itemId, weight: $0.weight) }
        text = recipe.textOverlay
        textWeight = recipe.textWeight
        excludeInputs = recipe.excludeInputItems
    }

    @MainActor func restore(in app: AppState) -> Bool {
        guard !libraryID.isEmpty, libraryID == app.workbench.libraryID, let lib = app.libHandle else { return false }
        let blocked = app.restrictedAIFolderIds()
        var entries = [VisualRecipeEntry]()
        for term in terms {
            guard let idx = app.itemIndex(forItemId: term.id), let item = lib.itemBrief(itemIdx: idx),
                  item.id == term.id, item.isDeleted != true,
                  AppState.isAIIndexingAllowed(brief: item, restrictedAIFolderIds: blocked) else { return false }
            let thumb = AICoreMLSupport.preferredLocalAssetPath(primary: lib.thumbPath(itemIdx: idx),
                fallback: lib.originalPath(itemIdx: idx), skipDataless: true)
            entries.append(VisualRecipeEntry(itemId: term.id, itemIdx: idx, displayName: item.name,
                                             thumbPath: thumb, weight: term.weight))
        }
        app.visualRecipe.clear()
        app.visualRecipe.entries = entries
        app.visualRecipe.textOverlay = text
        app.visualRecipe.textWeight = textWeight
        app.visualRecipe.excludeInputItems = excludeInputs
        return true
    }

    private static func file(_ libraryID: String) throws -> URL {
        guard !libraryID.isEmpty, libraryID != ".", libraryID != "..", !libraryID.contains("/") else {
            throw WorkflowReadFailure(message: "selection_changed")
        }
        return TrovePaths.stateRoot().appendingPathComponent("workspaces", isDirectory: true)
            .appendingPathComponent(libraryID, isDirectory: true).appendingPathComponent("visual-recipes.json")
    }

    static func load(_ libraryID: String) throws -> [Self] {
        let url = try file(libraryID)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([Self].self, from: Data(contentsOf: url)).filter { $0.libraryID == libraryID }
    }

    @MainActor func store(remove: Bool = false) throws -> [Self] {
        var list = try Self.load(libraryID)
        list.removeAll { $0.id == id }
        if !remove { list.insert(self, at: 0) }
        let url = try Self.file(libraryID)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(list).write(to: url, options: .atomic)
        return list
    }
}
