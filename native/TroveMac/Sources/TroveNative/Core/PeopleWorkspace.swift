import AppKit
import Combine

/// Preferences are local to this window and reset on library change.
struct PeopleBrowseState: Equatable {
    var activeTab: PeopleFilterTab = .all
    var filterText = ""
    var sortMode: PeopleSortMode = .count
    var expandSingletons = false
    var grouped = true
    var showCounts = true
    var reviewing = false
    var facePersonID: String?
    var faceSort: PersonFacesSortMode = .quality
    var showFaceBadges = true
    var portraitSize: CGFloat = 112
    var faceSize: CGFloat = 112
}

struct PeopleCatalog {
    let people: [FacePersonRecord]
    let byID: [String: FacePersonRecord]
    let faceCount: Int
    let ignoredCount: Int
    let locked: Bool
    private var counts: [PeopleFilterTab: Int] = [:]

    init(people: [FacePersonRecord], ignored: Int, locked: Bool) {
        self.people = people
        self.ignoredCount = ignored
        self.locked = locked
        byID = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
        faceCount = people.reduce(0) { $0 + $1.n }
        for p in people {
            if p.hidden == true { counts[.hidden, default: 0] += 1; continue }
            counts[.all, default: 0] += 1
            counts[p.isNamed ? .named : .unnamed, default: 0] += 1
            if p.favorite == true { counts[.favorite, default: 0] += 1 }
            if p.n == 1 { counts[.single, default: 0] += 1 }
        }
    }

    func count(_ tab: PeopleFilterTab) -> Int { counts[tab, default: 0] }

    func person(named name: String) -> FacePersonRecord? {
        people.first { $0.displayLabel == name }
            ?? people.first { $0.displayLabel.caseInsensitiveCompare(name) == .orderedSame }
    }

    func suggestions(_ list: [FaceMergeSuggestion]) -> [FaceMergeSuggestion] {
        list.filter { pair in
            guard let a = byID[pair.pidA], let b = byID[pair.pidB] else { return false }
            return a.hidden != true && b.hidden != true
        }
    }
}

struct PeopleSection: Identifiable {
    let id: PeopleFilterTab
    let people: [FacePersonRecord]
    let folded: Bool
}

struct PeopleResults {
    var sections: [PeopleSection] = []
    var order: [String] = []
    var count = 0

    init(_ catalog: PeopleCatalog, _ options: PeopleBrowseState) {
        let q = options.filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        var matches = catalog.people.filter { p in
            guard (p.hidden == true) == (options.activeTab == .hidden) else { return false }
            if !q.isEmpty && !p.displayLabel.localizedCaseInsensitiveContains(q)
                && !p.id.localizedCaseInsensitiveContains(q) { return false }
            switch options.activeTab {
            case .all, .hidden: return true
            case .favorite: return p.favorite == true
            case .named: return p.isNamed
            case .unnamed: return !p.isNamed
            case .single: return p.n == 1
            }
        }
        matches.sort {
            switch options.sortMode {
            case .count:
                if $0.n != $1.n { return $0.n > $1.n }
            case .name:
                if $0.isNamed != $1.isNamed { return $0.isNamed }
                let cmp = $0.displayLabel.localizedStandardCompare($1.displayLabel)
                if cmp != .orderedSame { return cmp == .orderedAscending }
            case .seq: break
            }
            return $0.seq < $1.seq
        }
        count = matches.count
        if options.activeTab == .all && options.grouped {
            let buckets = Dictionary(grouping: matches) { p -> PeopleFilterTab in
                if p.favorite == true { return .favorite }
                if p.isNamed { return .named }
                return p.n == 1 ? .single : .unnamed
            }
            for tab in [PeopleFilterTab.favorite, .named, .unnamed, .single] {
                guard let rows = buckets[tab] else { continue }
                let folded = tab == .single && buckets.count > 1 && q.isEmpty && !options.expandSingletons
                sections.append(PeopleSection(id: tab, people: rows, folded: folded))
            }
        } else if !matches.isEmpty {
            sections = [PeopleSection(id: .all, people: matches, folded: false)]
        }
        order = sections.flatMap { $0.folded ? [] : $0.people.map(\.id) }
    }
}

struct PeopleSelection: Equatable {
    var ids: Set<String> = []
    var primary: String?
    var anchor: String?

    mutating func select(_ id: String, order: [String], command: Bool = false, shift: Bool = false) {
        if shift, let anchor, let a = order.firstIndex(of: anchor), let b = order.firstIndex(of: id) {
            let span = order[min(a, b)...max(a, b)]
            ids = command ? ids.union(span) : Set(span)
            primary = id
        } else if command {
            if !ids.insert(id).inserted { ids.remove(id) }
            primary = ids.contains(id) ? id : order.first { ids.contains($0) }
            anchor = primary
        } else {
            ids = [id]
            primary = id
            anchor = id
        }
    }

    mutating func prune(_ order: [String]) {
        ids.formIntersection(order)
        if primary.map(ids.contains) != true { primary = order.first { ids.contains($0) } }
        if anchor.map(ids.contains) != true { anchor = primary }
    }
}

/// Relative position of the first fully visible row. A fraction preserves partial rows above it.
struct PeopleScrollAnchor {
    let id: String
    var fraction: CGFloat = 0
}

/// Keeps selection changes out of the asset query, renderer and navigation history.
@MainActor
final class PeopleWorkspace: ObservableObject {
    @Published var portraits = PeopleSelection()
    @Published var faces = PeopleSelection()
    @Published var revealID: String?
    @Published var renameID: String?
    @Published var previewID: String?
    @Published var mergeIDs: [String] = []
    @Published var faceAction: FaceEditRequest?
    @Published var searchRequest: PeopleSelectionRequest?
    @Published var showTransfer = false
    @Published var showIgnored = false
    @Published var showOptions = false
    var portraitAnchor: PeopleScrollAnchor?
    var faceAnchor: PeopleScrollAnchor?
    var activeFaceOwner: String?
    var assetSelection = AppState.NavigationSelectionSnapshot.empty
    var assetAnchor: (itemIdx: UInt32, offsetY: Float)?
    var fullyVisibleIDs = Set<String>()
    var columns = 1
    var sectionSizes: [Int] = []
    var order: [String] = []
    var catalogCache: (revision: UInt64, vault: UInt64, catalog: PeopleCatalog)?
    var faceCache: (id: String, sort: PersonFacesSortMode, revision: UInt64, vault: UInt64, rows: [FaceOverlayInfo])?
    var resultsCache: (revision: UInt64, vault: UInt64, options: PeopleBrowseState, results: PeopleResults)?

    func reset() {
        invalidateVisibility()
        activeFaceOwner = nil
        showOptions = false
        showIgnored = false
    }

    func invalidateVisibility() {
        assetSelection = .empty
        assetAnchor = nil
        catalogCache = nil
        faceCache = nil
        resultsCache = nil
        portraits = PeopleSelection()
        faces = PeopleSelection()
        revealID = nil
        faceAction = nil
        searchRequest = nil
        showTransfer = false
        renameID = nil
        previewID = nil
        mergeIDs = []
        portraitAnchor = nil
        faceAnchor = nil
        fullyVisibleIDs.removeAll()
        order = []
    }

    func setOrder(_ next: [String], sections: [Int], isFaces: Bool) {
        sectionSizes = sections
        order = next
        if isFaces { faces.prune(next) } else { portraits.prune(next) }
    }

    func move(_ key: UInt16, faces isFaces: Bool, shift: Bool) {
        guard !order.isEmpty else { return }
        var selection = isFaces ? faces : portraits
        var index = selection.primary.flatMap { order.firstIndex(of: $0) } ?? -1
        if index < 0 {
            index = 0
        } else if key == 123 || key == 124 {
            index += key == 123 ? -1 : 1
        } else {
            var base = 0
            for (i, size) in sectionSizes.enumerated() {
                defer { base += size }
                guard index < base + size else { continue }
                let col = (index - base) % columns
                if key == 126 {
                    if index >= base + columns { index -= columns }
                    else if i > 0 {
                        let lastWidth = (sectionSizes[i - 1] - 1) % columns + 1
                        index = base - lastWidth + min(col, lastWidth - 1)
                    }
                } else if index - col + columns < base + size {
                    index = min(index + columns, base + size - 1)
                } else if i + 1 < sectionSizes.count {
                    index = base + size + min(col, sectionSizes[i + 1] - 1)
                }
                break
            }
        }
        guard order.indices.contains(index) else { return }
        selection.select(order[index], order: order, shift: shift)
        if isFaces { faces = selection } else { portraits = selection }
        revealID = order[index]
    }
}

extension AppState {
    var isFaceGrid: Bool {
        if case .person = scope { return peopleBrowseState.facePersonID != nil }
        return false
    }

    var isPeopleCanvas: Bool { scope == .people || isFaceGrid }

    var visiblePeopleCatalog: PeopleCatalog {
        let rev = faceEngine.catalogRevision
        let vault = privacyVault.stateRevision
        if let saved = peopleWorkspace.catalogCache, saved.revision == rev, saved.vault == vault {
            return saved.catalog
        }
        let locked = !privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey).isEmpty
        let visible = locked ? faceEngine.visiblePeople { isItemHiddenInLockedVault(itemId: $0) } : faceEngine.people
        let ignored = locked ? faceEngine.ignoredFaces { self.isItemHiddenInLockedVault(itemId: $0) }.count : faceEngine.ignoredFacesCount
        let catalog = PeopleCatalog(people: visible.filter { $0.n > 0 }, ignored: ignored, locked: locked)
        peopleWorkspace.catalogCache = (rev, vault, catalog)
        return catalog
    }

    var peopleResults: PeopleResults {
        let rev = faceEngine.catalogRevision
        let vault = privacyVault.stateRevision
        if let hit = peopleWorkspace.resultsCache, hit.revision == rev, hit.vault == vault, hit.options == peopleBrowseState {
            return hit.results
        }
        let results = PeopleResults(visiblePeopleCatalog, peopleBrowseState)
        peopleWorkspace.resultsCache = (rev, vault, peopleBrowseState, results)
        return results
    }

    func peopleCover(_ pid: String) -> String? {
        guard visiblePeopleCatalog.byID[pid] != nil else { return nil }
        return visiblePeopleCatalog.locked
            ? faceEngine.safeCoverImagePath(for: pid) { isItemHiddenInLockedVault(itemId: $0) }
            : faceEngine.coverImagePath(for: pid)
    }

    var personFaces: [FaceOverlayInfo] {
        guard let pid = peopleBrowseState.facePersonID, visiblePeopleCatalog.byID[pid] != nil else { return [] }
        let sort = peopleBrowseState.faceSort
        let rev = faceEngine.catalogRevision
        let vault = privacyVault.stateRevision
        if let hit = peopleWorkspace.faceCache, hit.id == pid, hit.sort == sort, hit.revision == rev, hit.vault == vault {
            return hit.rows
        }
        let rows = faceEngine.faces(forPersonId: pid, sortMode: sort, excludingHiddenItem: visiblePeopleCatalog.locked
            ? { self.isItemHiddenInLockedVault(itemId: $0) } : nil)
        peopleWorkspace.faceCache = (pid, sort, rev, vault, rows)
        return rows
    }

    func didMergePeople(sources: Set<String>, target: String) {
        if let owner = peopleBrowseState.facePersonID, sources.contains(owner) {
            peopleBrowseState.facePersonID = target
            peopleWorkspace.activeFaceOwner = target
        }
        if scope == .people || isFaceGrid || !sources.isDisjoint(with: peopleWorkspace.portraits.ids) {
            guard peopleResults.order.contains(target) else {
                peopleWorkspace.portraits.prune(peopleResults.order)
                return
            }
            peopleWorkspace.portraits.select(target, order: peopleResults.order)
            peopleWorkspace.portraitAnchor = PeopleScrollAnchor(id: target)
            if scope == .people && !peopleBrowseState.reviewing { peopleWorkspace.revealID = target }
        }
    }

    func enterFaceGrid(_ person: FacePersonRecord) {
        guard visiblePeopleCatalog.byID[person.id] != nil else { return }
        if lightboxItemIdx != nil { closeLightbox() }
        let target = SidebarScope.person(person.displayLabel)
        guard !isFaceGrid || peopleBrowseState.facePersonID != person.id else { return }
        let sameScope = scope == target
        if !sameScope { setScope(target) }
        peopleBrowseState.reviewing = false
        if peopleWorkspace.activeFaceOwner != person.id {
            peopleWorkspace.activeFaceOwner = person.id
            peopleWorkspace.faces = PeopleSelection()
            peopleWorkspace.faceAnchor = nil
        }
        peopleWorkspace.assetAnchor = sameScope ? captureActiveScrollAnchor() : nil
        peopleWorkspace.assetSelection = currentNavigationSelectionSnapshot()
        clearSelection()
        wallView?.pauseForScopeExit()
        showDSLAssistPopover = false
        peopleBrowseState.facePersonID = person.id
    }

    func leaveFaceGrid(restoring: Bool = true) {
        peopleBrowseState.facePersonID = nil
        if restoring {
            pendingScrollAnchor = peopleWorkspace.assetAnchor
            runQueryAndLayout()
            restoreAssetSelection(peopleWorkspace.assetSelection)
        }
        peopleWorkspace.assetSelection = .empty
        peopleWorkspace.assetAnchor = nil
    }

    func previewFace(_ face: FaceOverlayInfo, in rows: [FaceOverlayInfo]) {
        guard let idx = itemIndex(forItemId: face.itemId), !isItemHiddenInLockedVault(itemIdx: idx) else {
            showToast(TroveL10n.t("toast.item_not_found", fallback: "未在当前资源库中找到该素材"))
            return
        }
        var seen = Set<String>()
        review.lightboxIDs = rows.compactMap { seen.insert($0.itemId).inserted ? $0.itemId : nil }
        openLightbox(itemIdx: idx, highlightPersonId: face.personId)
    }

    func changePeopleZoom(_ delta: CGFloat) {
        if isFaceGrid {
            peopleBrowseState.faceSize = delta == 0 ? 112 : min(176, max(80, peopleBrowseState.faceSize + delta))
        } else {
            peopleBrowseState.portraitSize = delta == 0 ? 112 : min(176, max(80, peopleBrowseState.portraitSize + delta))
        }
    }

    func uncertainFaces(quality: Float, similarity: Float) -> [FaceOverlayInfo] {
        personFaces.filter { face in
            !face.pinned && !face.ignored && (face.quality < quality ||
                face.centroidSimilarity.map { $0 < similarity } == true)
        }
    }

    func selectUncertainFaces(quality: Float? = nil, similarity: Float? = nil) {
        let candidates = uncertainFaces(quality: quality ?? faceEngine.minQuality,
                                        similarity: similarity ?? faceEngine.clusterThreshold).map(\.stableID)
        guard let first = candidates.first else {
            showToast(PeopleText.t("edit.noUncertain"))
            return
        }
        peopleWorkspace.faces = PeopleSelection(ids: Set(candidates), primary: first, anchor: first)
        peopleWorkspace.revealID = first
    }

    @discardableResult
    func submitPeopleSearch() -> Bool {
        guard scope == .people, !peopleBrowseState.reviewing else { return false }
        let order = peopleResults.order
        guard let first = order.first else { return false }
        let target = peopleWorkspace.portraits.primary.flatMap { order.contains($0) ? $0 : nil } ?? first
        peopleWorkspace.portraits.select(target, order: order)
        peopleWorkspace.revealID = target
        return true
    }

    func selectAllPeopleCards() {
        let ids = peopleWorkspace.order
        let selection = PeopleSelection(ids: Set(ids), primary: ids.first, anchor: ids.first)
        if isFaceGrid { peopleWorkspace.faces = selection } else { peopleWorkspace.portraits = selection }
    }

    func handlePeopleKey(_ key: UInt16, shift: Bool) -> Bool {
        let store = peopleWorkspace
        if peopleBrowseState.reviewing {
            guard key == 53 else { return false }
            peopleBrowseState.reviewing = false
            return true
        }
        switch key {
        case 123...126: store.move(key, faces: isFaceGrid, shift: shift)
        case 53:
            if isFaceGrid { store.faces = PeopleSelection() } else { store.portraits = PeopleSelection() }
        case 36, 76, 49:
            if isFaceGrid, let face = personFaces.first(where: { $0.stableID == store.faces.primary }) {
                previewFace(face, in: personFaces)
            } else if !isFaceGrid, let pid = store.portraits.primary {
                if key == 49 { store.previewID = pid } else { store.renameID = pid }
            }
        default: return false
        }
        return true
    }
}
