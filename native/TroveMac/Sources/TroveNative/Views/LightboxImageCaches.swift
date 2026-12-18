import AppKit

final class LightboxPreloadCache: @unchecked Sendable {
    static let shared = LightboxPreloadCache()
    private let lock = NSLock()
    private var entries: [String: NSImage] = [:]
    private var order: [String] = []
    private let maxEntries = 6

    func image(forKey key: String) -> NSImage? {
        lock.lock()
        defer { lock.unlock() }
        return entries[key]
    }

    func store(_ img: NSImage, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        if entries[key] != nil { return }
        entries[key] = img
        order.append(key)
        while order.count > maxEntries {
            let victim = order.removeFirst()
            entries.removeValue(forKey: victim)
        }
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        order.removeAll()
        lock.unlock()
        MetalStageTextureCache.shared.clear()
    }
}

/// Bounded full-resolution cache for 1:1 original-pixel inspection (max 2 items to bound RAM on 45MP+ assets).
final class LightboxFullResCache: @unchecked Sendable {
    static let shared = LightboxFullResCache()
    private let lock = NSLock()
    private var entries: [String: NSImage] = [:]
    private var order: [String] = []
    private let maxEntries = 2

    func image(forKey key: String) -> NSImage? {
        lock.lock()
        defer { lock.unlock() }
        return entries[key]
    }

    func store(_ img: NSImage, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        if entries[key] != nil {
            entries[key] = img
            return
        }
        entries[key] = img
        order.append(key)
        while order.count > maxEntries {
            let victim = order.removeFirst()
            entries.removeValue(forKey: victim)
        }
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        order.removeAll()
        lock.unlock()
        MetalStageTextureCache.shared.clear()
    }
}
