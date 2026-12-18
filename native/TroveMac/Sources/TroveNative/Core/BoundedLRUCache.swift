import Foundation

/// Unified O(1) intrusive doubly-linked LRU cache supporting both entry-count and byte-cost budgets,
/// partial eviction predicates (e.g. GPU in-flight frame safety), and zero-sort eviction.
/// Thread-safety is owned by the caller (e.g. main-thread-only or caller's `NSLock`).
final class BoundedLRUCache<Key: Hashable, Value> {
    final class Node {
        let key: Key
        var value: Value
        var cost: Int
        fileprivate var prev: Node?
        fileprivate var next: Node?

        fileprivate init(key: Key, value: Value, cost: Int) {
            self.key = key
            self.value = value
            self.cost = cost
        }
    }

    var maxCount: Int
    var maxBytes: Int
    private var nodes: [Key: Node] = [:]
    private var lruHead: Node?
    private var lruTail: Node?
    private(set) var totalBytes: Int = 0

    init(maxCount: Int = .max, maxBytes: Int = .max) {
        self.maxCount = max(1, maxCount)
        self.maxBytes = max(0, maxBytes)
    }

    deinit {
        // Both links are strong so hot-path promotions avoid weak-reference traffic.
        removeAll()
    }

    var count: Int { nodes.count }
    var isEmpty: Bool { nodes.isEmpty }
    var head: Node? { lruHead }
    var tail: Node? { lruTail }

    func contains(_ key: Key) -> Bool {
        nodes[key] != nil
    }

    func peek(_ key: Key) -> Value? {
        nodes[key]?.value
    }

    func node(for key: Key) -> Node? {
        nodes[key]
    }

    /// O(1) lookup that promotes the hit node to MRU head.
    func get(_ key: Key) -> Value? {
        guard let node = nodes[key] else { return nil }
        touch(node)
        return node.value
    }

    /// O(1) promotion to MRU head.
    func touch(_ node: Node) {
        if lruHead === node { return }
        unlink(node)
        prepend(node)
    }

    /// Inserts or replaces `key` at MRU head and enforces `maxCount` / `maxBytes` in O(1) amortized.
    @discardableResult
    func set(
        _ key: Key,
        value: Value,
        cost: Int = 0,
        onEvict: ((Key, Value, Int) -> Void)? = nil
    ) -> (replaced: (Value, Int)?, evictedCount: Int) {
        let (_, replaced) = insertWithoutAutoEvict(key, value: value, cost: cost)
        let evicted = evict(toMaxCount: maxCount, toMaxBytes: maxBytes, onEvict: onEvict)
        return (replaced, evicted)
    }

    /// Inserts or replaces `key` at MRU head without running eviction (useful when callers need
    /// custom frame-safety predicates via `evict(...)`).
    @discardableResult
    func insertWithoutAutoEvict(
        _ key: Key,
        value: Value,
        cost: Int = 0
    ) -> (node: Node, replaced: (Value, Int)?) {
        let safeCost = max(0, cost)
        var replaced: (Value, Int)? = nil
        if let existing = nodes[key] {
            replaced = (existing.value, existing.cost)
            totalBytes = max(0, totalBytes - existing.cost)
            existing.value = value
            existing.cost = safeCost
            totalBytes += safeCost
            touch(existing)
            return (existing, replaced)
        }
        let node = Node(key: key, value: value, cost: safeCost)
        nodes[key] = node
        totalBytes += safeCost
        prepend(node)
        return (node, nil)
    }

    @discardableResult
    func remove(_ key: Key) -> (Value, Int)? {
        guard let node = nodes[key] else { return nil }
        let out = (node.value, node.cost)
        remove(node)
        return out
    }

    func remove(_ node: Node) {
        guard nodes[node.key] === node else { return }
        unlink(node)
        nodes.removeValue(forKey: node.key)
        totalBytes = max(0, totalBytes - node.cost)
    }

    /// Evicts LRU tail nodes until `count <= targetCount` and `totalBytes <= targetBytes`.
    /// When `shouldEvict` is provided, stops at the first non-evictable tail node if `stopOnBlocked == true`
    /// or skips past non-evictable nodes otherwise.
    @discardableResult
    func evict(
        toMaxCount targetCount: Int? = nil,
        toMaxBytes targetBytes: Int? = nil,
        maxSteps: Int = .max,
        stopOnBlocked: Bool = true,
        shouldEvict: ((Node) -> Bool)? = nil,
        onEvict: ((Key, Value, Int) -> Void)? = nil
    ) -> Int {
        let capCount = targetCount ?? maxCount
        let capBytes = targetBytes ?? maxBytes
        var evicted = 0
        var steps = 0
        var cursor = lruTail
        while (nodes.count > capCount || totalBytes > capBytes), let victim = cursor, steps < maxSteps {
            steps += 1
            let prev = victim.prev
            if let shouldEvict, !shouldEvict(victim) {
                if stopOnBlocked { break }
                cursor = prev
                continue
            }
            let k = victim.key
            let v = victim.value
            let c = victim.cost
            remove(victim)
            onEvict?(k, v, c)
            evicted += 1
            cursor = prev
        }
        return evicted
    }

    /// Walks from LRU tail toward head, evicting nodes matching `shouldEvict` until at least `targetFreeBytes`
    /// have been reclaimed. Returns total freed bytes.
    @discardableResult
    func evictUntilFreed(
        targetFreeBytes: Int,
        shouldEvict: (Node) -> Bool,
        onEvict: (Key, Value, Int) -> Void
    ) -> Int {
        var freed = 0
        var cursor = lruTail
        while freed < targetFreeBytes, let victim = cursor {
            let prev = victim.prev
            if shouldEvict(victim) {
                let k = victim.key
                let v = victim.value
                let c = victim.cost
                freed += c
                remove(victim)
                onEvict(k, v, c)
            }
            cursor = prev
        }
        return freed
    }

    func trim(
        targetFraction: Double,
        onEvict: ((Key, Value, Int) -> Void)? = nil
    ) {
        let clamped = max(0.0, min(1.0, targetFraction))
        if clamped <= 0.01 {
            removeAll(keepingCapacity: false, onEvict: onEvict)
            return
        }
        let tgtBytes = maxBytes == .max ? Int.max : Int(Double(maxBytes) * clamped)
        let tgtCount = maxCount == .max ? Int.max : max(1, Int(Double(maxCount) * clamped))
        evict(toMaxCount: tgtCount, toMaxBytes: tgtBytes, onEvict: onEvict)
    }

    func removeAll(
        keepingCapacity: Bool = false,
        onEvict: ((Key, Value, Int) -> Void)? = nil
    ) {
        var cursor = lruHead
        while let node = cursor {
            cursor = node.next
            node.prev = nil
            node.next = nil
            onEvict?(node.key, node.value, node.cost)
        }
        nodes.removeAll(keepingCapacity: keepingCapacity)
        lruHead = nil
        lruTail = nil
        totalBytes = 0
    }

    func forEachValue(_ body: (Key, Value) -> Void) {
        var cursor = lruHead
        while let node = cursor {
            body(node.key, node.value)
            cursor = node.next
        }
    }

    // MARK: - Intrusive List Primitives

    private func prepend(_ node: Node) {
        node.prev = nil
        node.next = lruHead
        lruHead?.prev = node
        lruHead = node
        if lruTail == nil {
            lruTail = node
        }
    }

    private func unlink(_ node: Node) {
        let p = node.prev
        let n = node.next
        if let p { p.next = n } else { lruHead = n }
        if let n { n.prev = p } else { lruTail = p }
        node.prev = nil
        node.next = nil
    }
}
