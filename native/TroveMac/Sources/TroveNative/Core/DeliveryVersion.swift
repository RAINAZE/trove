import Foundation

enum DeliveryText {
    static func t(_ key: String) -> String {
        TroveL10n.t("customerDelivery." + key, fallback: key)
    }
}

enum CustomerDeliveryError: LocalizedError {
    case problem(String)
    var errorDescription: String? {
        switch self {
        case .problem(let key): return DeliveryText.t(key)
        }
    }
}

struct DeliveryStamp: Codable, Sendable {
    enum Status: String, Codable, Sendable { case delivered, retained }
    let id: String
    let sequence: Int
    let signature: String
    var status: Status = .delivered
    var boardIDs: [String]?
}

/// Failures never persist a path, an output signature or a human-readable diagnostic.
struct DeliveryFailure: Codable, Sendable, Equatable {
    enum Reason: String, Codable, Sendable { case missing, cloud, blocked, cancelled, output }
    let id: String
    let sequence: Int
    let reason: Reason
}

extension DeliveryManifest {
    func deliveryFailures(_ entries: [TaskEntry]) -> [DeliveryFailure] {
        let cloud = Set(cloudIDs)
        return entries.compactMap { entry in
            // A stamp is only made for a known non-vault asset, even when the
            // preflight fails before the first file can be written.
            guard let id = entry.assetID, let stamp = stamps[id] else { return nil }
            let reason: DeliveryFailure.Reason
            switch entry.status {
            case .missing: reason = .missing
            case .needsReview: reason = cloud.contains(id) ? .cloud : .blocked
            case .cancelled, .interrupted: reason = .cancelled
            case .failed: reason = .output
            default: return nil
            }
            return DeliveryFailure(id: id, sequence: stamp.sequence, reason: reason)
        }
    }
}

struct DeliveryCandidate: Codable, Sendable {
    let id: String
    let signature: String?
    var mark: Int = 0
    var name: String?
}

struct DeliveryChange: Decodable, Identifiable, Sendable {
    enum State: String, Decodable, Sendable { case added, modified, unchanged, unavailable, removed, failed }
    let id: String
    let sequence: Int
    let signature: String?
    let name: String?
    let state: State
    let reason: DeliveryFailure.Reason?
    var exportable: Bool { state != .removed && state != .unavailable }
}

/// Only references and signatures live here. Transfer paths stay in short-lived task receipts.
struct DeliveryVersion: Codable, Identifiable, Sendable {
    let id: String
    let projectID: String?
    let parentID: String?
    let date: Date
    let specification: DeliverySpecification
    var format: String { specification.format.rawValue }
    let items: [DeliveryStamp]
    var failures: [DeliveryFailure]?

    var orderedIDs: [String] {
        guard let failures, !failures.isEmpty else { return items.map(\.id) }
        let pairs = items.map { ($0.sequence, $0.id) } + failures.map { ($0.sequence, $0.id) }
        return pairs.sorted { $0.0 < $1.0 }.map { $0.1 }
    }

    func originalOptions(to folder: URL) -> BackgroundExportController.FileExportParams {
        specification.options(to: folder)
    }

    var label: String {
        "\(date.formatted(date: .abbreviated, time: .shortened)) · \(format) · \(items.count) · \(id.prefix(6))"
    }

    static func load(_ db: WorkRecordDB) throws -> [Self] {
        try db.all(Self.self, kind: "deliveryVersion").sorted { $0.date > $1.date }
    }

    /// Retries share a task receipt but never overwrite its earlier manifests.
    /// Publish the new version and advance the retry pointer in one transaction.
    static func record(
        db: WorkRecordDB, receipt: TaskReceipt, params: BackgroundExportController.FileExportParams,
        completed: [DeliveryStamp], failures: [DeliveryFailure]
    ) throws {
        guard !completed.isEmpty || !failures.isEmpty else { return }
        struct RetryHead: Codable { let version: String }
        let head = try db.page(RetryHead.self, kind: "deliveryHead", id: receipt.id).first
        let prior = try db.page(Self.self, kind: "deliveryVersion", id: head?.version ?? receipt.id).first
        var retained = prior?.items ?? params.followup?.retained ?? []
        for index in retained.indices { retained[index].status = .retained }
        var byID = Dictionary(uniqueKeysWithValues: retained.map { ($0.id, $0) })
        for stamp in completed { byID[stamp.id] = stamp }
        let remaining = failures.filter { byID[$0.id] == nil }.sorted { $0.sequence < $1.sequence }
        let snapshot = Self(id: prior == nil ? receipt.id : UUID().uuidString,
                            projectID: prior?.projectID ?? params.projectID,
                            parentID: prior?.id ?? params.followup?.version,
                            date: prior == nil ? receipt.date : Date(),
                            specification: prior?.specification ?? DeliverySpecification(params),
                            items: byID.values.sorted { $0.sequence < $1.sequence },
                            failures: remaining.isEmpty ? nil : remaining)
        var changes = [try WorkRecordDB.Change(snapshot, kind: "deliveryVersion", id: snapshot.id)]
        if prior != nil {
            changes.append(try .init(RetryHead(version: snapshot.id), kind: "deliveryHead", id: receipt.id))
        }
        try db.write(changes)
    }
}

struct DeliveryFollowup: Codable, Sendable {
    let version: String
    let positions: [String: Int]
    let retained: [DeliveryStamp]
}

extension BackgroundExportController.FileExportParams {
    /// Canonical output settings. Changing the destination or membership alone does not change the pixels.
    func recipe() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(DeliverySpecification(self)), as: UTF8.self)
    }

    func position(id: String, fallback: Int) -> Int { followup?.positions[id] ?? fallback }

    func redelivery(from version: DeliveryVersion, changes: [DeliveryChange], onlyChanges: Bool) -> Self {
        var options = self
        let batch = changes.filter { $0.exportable && (!onlyChanges || $0.state != .unchanged) }
        options.targetItemIds = batch.map(\.id)
        options.explicitItemIds = options.targetItemIds
        options.overwriteExisting = false
        options.projectID = version.projectID
        let reused = Set(changes.filter { $0.state == .unchanged }.map(\.id))
        let retained = version.items.compactMap { item -> DeliveryStamp? in
            guard onlyChanges, reused.contains(item.id) else { return nil }
            var carried = item
            carried.status = .retained
            return carried
        }
        options.followup = DeliveryFollowup(
            version: version.id, positions: Dictionary(uniqueKeysWithValues: batch.map { ($0.id, $0.sequence) }),
            retained: retained
        )
        return options
    }
}

extension TroveLibraryHandle {
    func deliveryCandidates(
        ids: [String], sources: DeliveryManifest.Sources, options: BackgroundExportController.FileExportParams? = nil,
        marks: [String: Int] = [:]
    ) throws -> [DeliveryCandidate] {
        var candidates: [DeliveryCandidate] = []
        let recipe = try options?.recipe() ?? "review"
        let pageSize = SelectionPageRequest.pageSize
        for start in stride(from: 0, to: ids.count, by: pageSize) {
            try Task.checkCancellation()
            let entries = (start..<min(start + pageSize, ids.count)).map { ExportPlanEntry(id: ids[$0], sequence: $0 + 1) }
            let page = try exportPlan(
                entries: entries, revision: sources.revision, hidden: sources.hidden.union(sources.vaultFolders),
                format: options?.format ?? .original, template: options?.filenameTemplate,
                preserveFolders: options?.preserveFolders ?? false, recipe: recipe
            )
            for e in entries {
                candidates.append(.init(id: e.id, signature: page.rows[e.id]?.signature, mark: marks[e.id] ?? 0,
                                        name: page.rows[e.id]?.name))
            }
        }
        return candidates
    }

    func compareDelivery(
        version: DeliveryVersion, ids: [String], options: BackgroundExportController.FileExportParams,
        sources: DeliveryManifest.Sources
    ) throws -> [DeliveryChange] {
        struct Compare: Encodable {
            let op = "compare"
            let previous: [DeliveryStamp]
            let failures: [DeliveryFailure]
            let current: [DeliveryCandidate]
        }
        let current = try deliveryCandidates(ids: ids, sources: sources, options: options)
        let changes: [DeliveryChange] = try readWorkflow("customer_delivery",
            payload: Compare(previous: version.items, failures: version.failures ?? [], current: current))
        let hidden = sources.hidden.union(sources.vaultFolders)
        guard !hidden.isEmpty else { return changes }
        // Historical entries may have moved into a vault since delivery. Reserve
        // their numbers during comparison but reveal neither rows nor reasons.
        let candidates = changes.filter { !$0.exportable }
        let pageSize = SelectionPageRequest.pageSize
        var locked = Set<String>()
        for start in stride(from: 0, to: candidates.count, by: pageSize) {
            try Task.checkCancellation()
            let page = candidates[start..<min(start + pageSize, candidates.count)]
            let plan = try exportPlan(entries: page.map { ExportPlanEntry(id: $0.id, sequence: $0.sequence) },
                revision: sources.revision, hidden: hidden, format: .original, template: nil, preserveFolders: false, sampleLimit: 0)
            locked.formUnion(plan.locked)
        }
        return changes.filter { !locked.contains($0.id) }
    }
}

@MainActor
extension AppState {
    func deliveryReferenceIndex() -> [String: [String]] {
        guard let db = workRecordDB else { return [:] }
        var result: [String: [String]] = [:]
        for version in (try? DeliveryVersion.load(db)) ?? [] {
            let label = version.label
            for item in version.items { result[item.id, default: []].append(label) }
            for item in version.failures ?? [] { result[item.id, default: []].append(label) }
        }
        for package in (try? db.all(CustomerPackage.self, kind: "selectionPackage")) ?? [] {
            let label = package.label
            for item in package.sent { result[item.id, default: []].append(label) }
        }
        return result
    }

    func deliveryReferenceTitles(for id: String) -> [String] {
        guard let db = workRecordDB else { return [] }
        let versions = (try? DeliveryVersion.load(db)) ?? []
        let packages = (try? db.all(CustomerPackage.self, kind: "selectionPackage")) ?? []
        return versions.filter { $0.items.contains { $0.id == id } || $0.failures?.contains { $0.id == id } == true }.map(\.label) +
            packages.filter { $0.sent.contains { $0.id == id } }.map(\.label)
    }

    func deliveryProjectSummary(projectID: String, visibleIDs: Set<String>) -> [[String: String]] {
        guard let db = workRecordDB else { return [] }
        let versions = (try? DeliveryVersion.load(db)) ?? []
        let packages = (try? db.all(CustomerPackage.self, kind: "selectionPackage")) ?? []
        var results: [[String: String]] = []
        func append(_ kind: String, _ date: Date, _ count: Int) {
            if count > 0 {
                results.append(["version": String(results.count + 1), "kind": kind, "date": date.ISO8601Format(), "count": String(count)])
            }
        }
        for version in versions.reversed() where version.projectID == projectID {
            append(version.format, version.date, version.items.filter { visibleIDs.contains($0.id) }.count +
                (version.failures?.filter { visibleIDs.contains($0.id) }.count ?? 0))
        }
        for package in packages where package.projectID == projectID {
            append("review", package.date, package.sent.filter { visibleIDs.contains($0.id) }.count)
        }
        return results
    }
}
