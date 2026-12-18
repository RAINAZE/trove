import AppKit
import Foundation

@MainActor
func verifyThumbnailCache(under root: URL) async throws {
    let dir = try E2EProbeUtil.makeTempDir("thumbnails", under: root)
    let a = dir.appendingPathComponent("first.png")
    let b = dir.appendingPathComponent("second.png")
    try E2EProbeUtil.expect(writeStructuredSyntheticPNG(to: a, width: 64, height: 32, seed: 1), "first image")
    try E2EProbeUtil.expect(writeStructuredSyntheticPNG(to: b, width: 32, height: 64, seed: 2), "second image")

    let cache = AsyncThumbnailCache()
    let first = try E2EProbeUtil.unwrap(
        await cache.loadThumbnail(itemId: "same-id", path: a.path, maxPixel: 64), "first decode")
    let second = try E2EProbeUtil.unwrap(
        await cache.loadThumbnail(itemId: "same-id", path: b.path, maxPixel: 64), "second decode")
    try E2EProbeUtil.expect(first.size.width > first.size.height && second.size.width < second.size.height,
                            "same ID in different libraries reused a preview")
    try E2EProbeUtil.expect(cache.cachedImage(itemId: "same-id", path: a.path, maxPixel: 64) === first,
                            "path-specific thumbnail was not cached")

    let pending = dir.appendingPathComponent("pending.png")
    let icon = await cache.loadThumbnail(itemId: "pending", path: pending.path, maxPixel: 64, fallbackToFileIcon: true)
    try E2EProbeUtil.expect(writeStructuredSyntheticPNG(to: pending, width: 64, height: 32, seed: 3), "download image")
    let downloaded = try E2EProbeUtil.unwrap(
        await cache.loadThumbnail(itemId: "pending", path: pending.path, maxPixel: 64, fallbackToFileIcon: true),
        "missing downloaded image")
    try E2EProbeUtil.expect(icon != nil && downloaded !== icon && downloaded.size.width > downloaded.size.height,
                           "a transient file icon hid the downloaded image")

    let tiny = AsyncThumbnailCache(maxBytes: 128)
    let oversize = await tiny.loadThumbnail(itemId: "large", path: a.path, maxPixel: 64)
    try E2EProbeUtil.expect(oversize != nil && tiny.cachedImage(itemId: "large", path: a.path, maxPixel: 64) == nil,
                            "over-budget preview should be displayed without being retained")

    // Hold a decode across a purge and issue the same key again. The two old subscribers
    // must each get nil exactly once, and only the fresh request can publish a preview.
    let key = AsyncThumbnailCache.Key.image(itemId: "reload", path: b.path, maxPixel: 64, fileIcon: false)
    let release = DispatchSemaphore(value: 0)
    var oldCallbacks: [NSImage?] = []
    await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
        _ = cache.request(key, decode: {
            started.resume()
            release.wait()
            return MediaImageDecoder.loadNSImage(atPath: a.path, maxPixelSize: 64)
        }, completion: { oldCallbacks.append($0) })
    }
    _ = cache.request(key, decode: { nil }, completion: { oldCallbacks.append($0) })
    cache.clear()
    release.signal()
    try E2EProbeUtil.expect(cache.cachedImage(itemId: "same-id", path: a.path, maxPixel: 64) == nil,
                           "purge left old images behind")
    let fresh = try E2EProbeUtil.unwrap(
        await cache.loadThumbnail(itemId: "reload", path: b.path, maxPixel: 64), "missing replacement")
    try E2EProbeUtil.expect(fresh.size.width < fresh.size.height && oldCallbacks.count == 2
                            && oldCallbacks.allSatisfy { $0 == nil }, "purge delivered stale pixels or lost a callback")
}
