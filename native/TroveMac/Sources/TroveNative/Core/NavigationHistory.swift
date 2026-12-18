import Foundation

/// One entry moves the search, primary selection and viewport together. Only IDs survive
/// a library refresh. Saved searches and browser history use the same query snapshot.
struct NavigationHistory {
    struct Anchor {
        let id: String
        let offset: Float
    }

    struct Entry {
        var query: SavedQuerySnapshot
        var anchor: Anchor?
        var selection: AppState.NavigationSelectionSnapshot = .empty
    }

    private(set) var entries: [Entry] = []
    private(set) var cursor = 0
    var canGoBack: Bool { cursor > 0 }
    var canGoForward: Bool { cursor + 1 < entries.count }
    var current: Entry? { entries.isEmpty ? nil : entries[cursor] }

    mutating func capture(_ entry: Entry) {
        if entries.isEmpty { entries = [entry] }
        else { entries[cursor] = entry }
    }

    mutating func push(_ entry: Entry) {
        if current?.query == entry.query {
            capture(entry)
            return
        }
        if canGoForward { entries.removeSubrange((cursor + 1)...) }
        entries.append(entry)
        if entries.count > 40 { entries.removeFirst() }
        cursor = entries.count - 1
    }

    mutating func move(to index: Int) { cursor = index }

    mutating func discard(at index: Int) {
        entries.remove(at: index)
        if index < cursor { cursor -= 1 }
    }

    /// Pruning an earlier page shifts the cursor. When two identities merge, retain the
    /// position of the most recently visited page at or before the cursor.
    mutating func reconcile(_ transform: (inout SavedQuerySnapshot) -> Bool) {
        var kept: [Entry] = []
        var nextCursor = 0
        for (index, var entry) in entries.enumerated() {
            guard transform(&entry.query) else { continue }
            if kept.last?.query == entry.query {
                if index <= cursor { kept[kept.count - 1] = entry }
            } else {
                kept.append(entry)
            }
            if index <= cursor { nextCursor = kept.count - 1 }
        }
        entries = kept
        cursor = nextCursor
    }
}
