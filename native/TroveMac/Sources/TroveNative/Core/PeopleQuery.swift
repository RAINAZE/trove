import Foundation

/// Persist identity references in local dynamic queries. Resolve names at replay time,
/// so renames are followed and a missing member cannot broaden a saved exclusion.
struct PeopleQuery: Codable, Equatable, Sendable {
    enum Match: String, Codable, CaseIterable, Sendable {
        case all, any, except
        var label: String { PeopleText.t("find." + rawValue) }
    }

    enum Count: String, Codable, CaseIterable, Sendable {
        case unrestricted, single, pair, group
        var label: String { PeopleText.t("find." + rawValue) }
        var clause: String? {
            switch self {
            case .unrestricted: nil
            case .single: "peoplecount:1"
            case .pair: "peoplecount:2"
            case .group: "peoplecount>=3"
            }
        }
    }

    let model: String
    let ids: [String]
    var match: Match = .all
    var count: Count = .unrestricted
    var shot: String?

    @MainActor
    func labels(in app: AppState) -> [String]? {
        if ids.isEmpty { return [] }
        guard model == app.faceEngine.activeModelId, model == app.aiModels.activeFacePackId else { return nil }
        let catalog = app.visiblePeopleCatalog
        let names = ids.compactMap { catalog.byID[$0]?.displayLabel }
        return names.count == ids.count ? names : nil
    }

    @MainActor
    func tokens(in app: AppState) -> String? {
        guard let names = labels(in: app) else { return nil }
        var parts: [String] = []
        if !names.isEmpty {
            let tests = names.enumerated().map { i, name in
                let quoted = name.replacingOccurrences(of: "\"", with: "\"\"")
                let prefix = match == .except && i > 0 ? "-" : ""
                return "\(prefix)person:\"\(quoted)\""
            }
            parts.append("(" + tests.joined(separator: match == .any ? " OR " : " ") + ")")
        }
        if let clause = count.clause { parts.append(clause) }
        if let shot { parts.append("shot:" + shot) }
        return parts.joined(separator: " ")
    }

    @MainActor
    func title(in app: AppState) -> String {
        guard let names = labels(in: app) else { return PeopleText.t("find.unavailable") }
        var items: [String] = []
        if names.count > 1 { items.append(match.label) }
        items += names.prefix(3)
        if names.count > 3 { items.append("+\(names.count - 3)") }
        if count != .unrestricted { items.append(count.label) }
        if let shot {
            let times = shot.components(separatedBy: "..").compactMap(Int64.init)
            if times.count == 2 {
                items.append(times.map { Date(timeIntervalSince1970: Double($0) / 1000)
                    .formatted(date: .abbreviated, time: .shortened) }.joined(separator: " – "))
            } else { items.append(shot) }
        }
        return items.joined(separator: " · ")
    }
}

extension AppState {
    func findPeople(_ query: PeopleQuery) {
        guard query.labels(in: self) != nil else {
            showToast(PeopleText.t("find.unavailable"), severity: .warning)
            return
        }
        navigation.capture(currentNavigationEntry())
        if scope == .all {
            cancelPendingSearch()
            clearSelection()
        } else {
            setScope(.all, pushHistory: false, runQuery: false)
        }
        pendingScrollAnchor = nil
        wallView?.scrollToTop()
        if !searchText.isEmpty {
            queryLifecycle.appliedText = ""
            searchText = ""
        }
        resetActiveFilters()
        filters.peopleQuery = query
        searchDSL.showFilterBar = false
        if isSemanticInputActive || activeWhitelistIds != nil || activeSimilarityBanner != nil {
            exitSemanticSearch()
        } else {
            runQueryAndLayout()
        }
        recordNavigationStateSnapshot(captureScrollAnchor: false)
        restoreCanvasFocus()
    }
}

struct PersonInsights: Decodable, Sendable {
    struct Request: Encodable, Sendable {
        let revision: UInt64
        let person: String
        let hidden: Set<String>
        var rules: [String: ShootTimeline.Day] = [:]
    }

    let peers: [String: Int]
    struct Shoot: Decodable, Sendable, Identifiable {
        let start: Int64
        let end: Int64
        let count: Int
        let total: Int
        let cuts: [Int64]
        var id: Int64 { start }
        var range: String { "\(start)..\(end)" }
        var label: String {
            let times = [start, end].map {
                Date(timeIntervalSince1970: Double($0) / 1000).formatted(date: .omitted, time: .shortened)
            }
            return times[0] == times[1] ? times[0] : times.joined(separator: " – ")
        }
    }
    let sessions: [String: [Shoot]]
    let days: [String: Int]
}

extension PeopleQuery {
    func rebound(from source: String, to destination: String, using mapping: [String: String]) -> PeopleQuery? {
        guard model == source, !ids.isEmpty else { return nil }
        let result = ids.compactMap { mapping[$0] }
        guard result.count == ids.count, Set(result).count == ids.count else { return nil }
        return PeopleQuery(model: destination, ids: result, match: match, count: count, shot: shot)
    }
}

extension SavedQuerySnapshot {
    /// Both scope and filter have to resolve together. Never lose the excluded
    /// members or reinterpret an ID in the destination model by coincidence.
    func rebound(using plan: FaceModelTransfer, selected: Set<String>) -> Self? {
        let mapping = Dictionary(uniqueKeysWithValues: plan.candidates.filter { selected.contains($0.id) }.map { ($0.old.id, $0.id) })
        var result = self
        if let person, !person.ids.isEmpty {
            guard let scope = person.rebound(from: plan.sourceModel, to: plan.destinationModel, using: mapping) else { return nil }
            result.person = scope
        }
        if let query = filters.peopleQuery, !query.ids.isEmpty {
            guard let updated = query.rebound(from: plan.sourceModel, to: plan.destinationModel, using: mapping) else { return nil }
            result.filters.peopleQuery = updated
        }
        return result == self ? nil : result
    }
}

/// Shared boundaries describe visible capture times, never an asset list,
/// face assignment or coordinate. Rust applies them before filtering by person.
struct ShootTimeline: Codable, Sendable, Equatable {
    struct Join: Codable, Sendable, Equatable {
        let start: Int64
        let end: Int64
    }

    struct Day: Codable, Sendable, Equatable {
        var splits: Set<Int64> = []
        var joins: [Join] = []
        var names: [String: String] = [:]

        mutating func join(_ shoot: PersonInsights.Shoot, _ other: PersonInsights.Shoot) {
            let span = Join(start: shoot.start, end: other.end)
            splits = splits.filter { $0 <= span.start || $0 > span.end }
            joins.removeAll { $0.start >= span.start && $0.end <= span.end }
            joins.append(span)
            let left = String(shoot.start)
            let right = String(other.start)
            if let secondName = names.removeValue(forKey: right) {
                names[left] = [names[left], secondName].compactMap { $0 }.joined(separator: " · ")
            }
        }
    }

    let libraryID: String
    var days: [String: Day] = [:]

    static func load(_ db: WorkRecordDB) throws -> Self {
        try db.page(Self.self, kind: "shoots", id: "timeline").first ?? Self(libraryID: db.libraryID)
    }
}
