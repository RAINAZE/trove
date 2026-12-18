import AppKit
import Combine
import Foundation

final class PersonAvatarCache: @unchecked Sendable {
    static let shared = PersonAvatarCache()

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 600
        return c
    }()
    private let lock = NSLock()
    private var mtimes: [String: Int64] = [:]
    private let invalidationSubject = PassthroughSubject<Set<String>, Never>()

    var invalidationPublisher: AnyPublisher<Set<String>, Never> {
        invalidationSubject.eraseToAnyPublisher()
    }

    /// Fast MainActor-safe memory lookup with zero filesystem syscalls.
    func cachedImage(forPath path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
    }

    func clear() {
        cache.removeAllObjects()
        lock.lock()
        let prevPaths = Set(mtimes.keys)
        mtimes.removeAll()
        lock.unlock()
        if !prevPaths.isEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.invalidationSubject.send(prevPaths)
            }
        }
    }

    func invalidate(path: String) {
        invalidateBatch(paths: [path])
    }

    func invalidateBatch(paths: Set<String>) {
        guard !paths.isEmpty else { return }
        for path in paths {
            cache.removeObject(forKey: path as NSString)
        }
        lock.lock()
        for path in paths {
            mtimes.removeValue(forKey: path)
        }
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.invalidationSubject.send(paths)
        }
    }

    /// Loads or refreshes an avatar off the main thread, validating file mtime off-main.
    func loadImage(atPath path: String) -> NSImage? {
        guard !ICloudPlatformService.isDataless(path: path) else { return nil }
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let modMs = Int64(((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000.0)

        lock.lock()
        let prevMod = mtimes[path]
        lock.unlock()

        if prevMod == modMs, let hit = cache.object(forKey: path as NSString) {
            return hit
        }

        let decoded = MediaImageDecoder.loadNSImage(atPath: path, maxPixelSize: 256)
        if let decoded {
            cache.setObject(decoded, forKey: path as NSString)
            lock.lock()
            mtimes[path] = modMs
            lock.unlock()
        }
        return decoded
    }
}
