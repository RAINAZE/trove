import CoreGraphics
import CoreText
import Darwin
import Foundation
import Metal

/// Viewport-scoped off-main-thread Display P3 `MTLTexture` cache for the Phase 1 Live Font Tryout Wall.
///
/// Hard GPU lifecycle guarantees (aligned with the 500k Metal wall VRAM budget):
/// - Lazily allocates zero `MTLTexture`s until the first `.fontTryoutWall` request arrives.
/// - Dual-bounded LRU: at most `256` slots AND strictly `<= 32 MiB` total GPU bytes.
/// - `releaseAll()` marks all cached textures `.empty` and drops VRAM footprint to `0 B` immediately
///   when leaving `.fontTryoutWall` or under critical system memory pressure.
/// - Zero system font registration: loads font faces purely in-memory via
///   `CTFontManagerCreateFontDescriptorsFromData` (with WOFF1 decompression and CJK anti-tofu fallback).
final class FontLiveWallCache: @unchecked Sendable {
    static let defaultTileWidth: Int = 512
    static let defaultTileHeight: Int = 196
    static let defaultMaxEntries: Int = 256
    static let defaultMaxMemoryBytes: Int = 32 * 1024 * 1024 // 32 MiB hard VRAM ceiling
    private static let maxFontFileBytes: Int64 = 64 * 1024 * 1024

    struct CacheKey: Hashable, Sendable {
        let fontPath: String
        let fileMtimeNs: Int64
        let text: String
        let quantizedPointSizeTenths: Int
        let darkMode: Bool

        init(fontPath: String, text: String, pointSize: CGFloat, darkMode: Bool, fileMtimeNs: Int64 = 0) {
            self.fontPath = fontPath
            self.fileMtimeNs = fileMtimeNs
            self.text = text
            let clamped = max(10.0, min(144.0, Double(pointSize)))
            self.quantizedPointSizeTenths = Int((clamped * 10.0).rounded())
            self.darkMode = darkMode
        }
    }

    let device: MTLDevice
    let tileWidth: Int
    let tileHeight: Int
    let maxEntries: Int
    let maxMemoryBytes: Int

    private let lock = NSLock()
    private let cache: BoundedLRUCache<CacheKey, MTLTexture>
    private var latestKeyByPathDark: [String: CacheKey] = [:]
    private var activeGeneration: UInt64 = 0
    private var inFlightKeys: Set<CacheKey> = []
    private var mtimeCache: [String: (mtimeNs: Int64, checkedAt: CFAbsoluteTime)] = [:]
    private static let mtimeCacheTTLSeconds: CFAbsoluteTime = 1.0
    private static let mtimeCacheMaxEntries: Int = 1024
    private var readyNotifyScheduled: Bool = false
    private var _onTextureReady: (() -> Void)?

    private let renderQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.trove.font.livewall.render"
        q.qualityOfService = .userInitiated
        let cores = ProcessInfo.processInfo.activeProcessorCount
        q.maxConcurrentOperationCount = min(6, max(2, cores / 2))
        return q
    }()

    /// Bounded in-memory `CTFontDescriptor` cache (zero system registration; cleared on `releaseAll()`).
    private let descriptorCache: NSCache<NSString, CTFontDescriptor> = {
        let c = NSCache<NSString, CTFontDescriptor>()
        c.countLimit = 128
        return c
    }()

    private var colorSpaceP3: CGColorSpace { RenderColorSpace.displayP3 }

    /// CJK + Latin cascade descriptors preventing tofu boxes (`□`) when Latin fonts preview Chinese/Japanese/Korean text.
    private static let cjkFallbackDescriptors: [CTFontDescriptor] = {
        let families = [
            "PingFang SC",
            "PingFang TC",
            "Hiragino Sans",
            "Apple SD Gothic Neo",
            "Helvetica Neue",
        ]
        return families.map { name in
            CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: name] as CFDictionary)
        }
    }()

    private var memoryPressureSource: DispatchSourceMemoryPressure?

    init(
        device: MTLDevice,
        tileWidth: Int = defaultTileWidth,
        tileHeight: Int = defaultTileHeight,
        maxEntries: Int = defaultMaxEntries,
        maxMemoryBytes: Int = defaultMaxMemoryBytes,
        onTextureReady: (() -> Void)? = nil
    ) {
        self.device = device
        self.tileWidth = max(128, tileWidth)
        self.tileHeight = max(64, tileHeight)
        let capEntries = max(1, min(Self.defaultMaxEntries, maxEntries))
        let capBytes = max(1024 * 1024, min(Self.defaultMaxMemoryBytes, maxMemoryBytes))
        self.maxEntries = capEntries
        self.maxMemoryBytes = capBytes
        self.cache = BoundedLRUCache<CacheKey, MTLTexture>(maxCount: capEntries, maxBytes: capBytes)
        self._onTextureReady = onTextureReady

        let pressureQueue = DispatchQueue(label: "com.trove.font.livewall.pressure", qos: .utility)
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: pressureQueue)
        src.setEventHandler { [weak self, weak src] in
            guard let self, let src else { return }
            let flags = src.data
            if flags.contains(.critical) {
                self.releaseAll()
            } else if flags.contains(.warning) {
                self.trimMemory(targetFraction: 0.25)
            }
        }
        src.resume()
        self.memoryPressureSource = src
    }

    deinit {
        memoryPressureSource?.cancel()
        releaseAll()
    }

    var onTextureReady: (() -> Void)? {
        get { lock.withLock { _onTextureReady } }
        set { lock.withLock { _onTextureReady = newValue } }
    }

    var cachedCount: Int {
        lock.withLock { cache.count }
    }

    var currentGpuBytes: Int {
        lock.withLock { cache.totalBytes }
    }

    var currentGeneration: UInt64 {
        lock.withLock { activeGeneration }
    }

    /// Returns a Display P3 `MTLTexture` for `(fontPath, text, pointSize, darkMode)` if resident in LRU;
    /// otherwise schedules an asynchronous off-main CoreText render tagged with `generation` and returns `nil`.
    /// Incrementing `generation` automatically drops stale in-flight renders when the user types new text.
    func texture(
        forFontPath fontPath: String,
        text: String,
        pointSize: CGFloat,
        darkMode: Bool,
        generation: UInt64
    ) -> MTLTexture? {
        guard !fontPath.isEmpty else { return nil }
        let sampleText = text.isEmpty
            ? TroveL10n.t("font.tryout.default_sample", fallback: "Aa 永字八法 0123")
            : text
        let fileMtimeNs = cachedFileMtimeNs(forPath: fontPath)
        let key = CacheKey(
            fontPath: fontPath,
            text: sampleText,
            pointSize: pointSize,
            darkMode: darkMode,
            fileMtimeNs: fileMtimeNs
        )

        var shouldEnqueue = false
        var effectiveGen: UInt64 = generation

        lock.lock()
        if generation > activeGeneration {
            activeGeneration = generation
            inFlightKeys.removeAll(keepingCapacity: true)
        }
        effectiveGen = activeGeneration

        if let tex = cache.get(key) {
            lock.unlock()
            return tex
        }

        if generation >= activeGeneration && !inFlightKeys.contains(key) {
            inFlightKeys.insert(key)
            shouldEnqueue = true
        }
        lock.unlock()

        if shouldEnqueue {
            let clampedPt = max(14.0, min(144.0, pointSize))
            renderQueue.addOperation { [weak self] in
                self?.renderAndStore(
                    key: key,
                    pointSize: clampedPt,
                    generation: effectiveGen
                )
            }
        }
        return nil
    }

    /// Optional zero-flicker helper returning the most recent cached texture for `(fontPath, darkMode)`
    /// while a new `generation` render for updated tryout text is in flight.
    func latestTexture(forFontPath fontPath: String, darkMode: Bool) -> MTLTexture? {
        let lookup = Self.pathDarkKey(fontPath: fontPath, darkMode: darkMode)
        return lock.withLock {
            guard let k = latestKeyByPathDark[lookup] else { return nil }
            return cache.peek(k)
        }
    }

    /// Advances the active generation so any queued or running renders from older text inputs discard on completion.
    func invalidateGeneration(_ newGeneration: UInt64) {
        lock.lock()
        if newGeneration > activeGeneration {
            activeGeneration = newGeneration
            inFlightKeys.removeAll(keepingCapacity: true)
        }
        lock.unlock()
    }

    /// Evicts oldest LRU entries down to `targetFraction` of `maxMemoryBytes`.
    func trimMemory(targetFraction: Double) {
        let clamped = max(0.0, min(1.0, targetFraction))
        let targetBytes = Int(Double(maxMemoryBytes) * clamped)
        lock.withLock {
            _ = cache.evict(toMaxCount: .max, toMaxBytes: targetBytes, onEvict: { k, tex, _ in
                self.cleanupEvictedLocked(key: k, texture: tex)
            })
        }
    }

    /// Immediately cancels pending renders and releases ALL `MTLTexture`s + descriptor cache (`0 B` VRAM).
    /// Must be invoked when leaving `.fontTryoutWall` or on critical memory pressure.
    func releaseAll() {
        renderQueue.cancelAllOperations()
        lock.withLock {
            activeGeneration &+= 1
            inFlightKeys.removeAll(keepingCapacity: false)
            cache.removeAll(keepingCapacity: false)
            latestKeyByPathDark.removeAll(keepingCapacity: false)
            mtimeCache.removeAll(keepingCapacity: false)
        }
        descriptorCache.removeAllObjects()
    }

    // MARK: - Lightweight Cached `stat` mtime Helper

    private func cachedFileMtimeNs(forPath path: String) -> Int64 {
        let now = CFAbsoluteTimeGetCurrent()
        if let cached: Int64 = lock.withLock({
            if let entry = mtimeCache[path], (now - entry.checkedAt) < Self.mtimeCacheTTLSeconds {
                return entry.mtimeNs
            }
            return nil
        }) {
            return cached
        }

        var st = stat()
        let mtimeNs: Int64
        if stat(path, &st) == 0 {
            mtimeNs = Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec)
        } else {
            mtimeNs = 0
        }

        lock.withLock {
            if mtimeCache.count >= Self.mtimeCacheMaxEntries {
                mtimeCache.removeAll(keepingCapacity: true)
            }
            mtimeCache[path] = (mtimeNs: mtimeNs, checkedAt: now)
        }
        return mtimeNs
    }

    // MARK: - Off-Main CoreText Display P3 Rasterization & Metal Texture Upload

    private func renderAndStore(key: CacheKey, pointSize: CGFloat, generation: UInt64) {
        // Early cancellation check before touching disk or CoreText.
        let isStaleBeforeWork: Bool = lock.withLock { generation < activeGeneration }
        if isStaleBeforeWork {
            lock.withLock { _ = inFlightKeys.remove(key) }
            return
        }

        guard let descriptor = loadPrimaryFontDescriptor(atPath: key.fontPath, mtimeNs: key.fileMtimeNs) else {
            lock.withLock { _ = inFlightKeys.remove(key) }
            return
        }

        // Re-check staleness after font load.
        let isStaleAfterLoad: Bool = lock.withLock { generation < activeGeneration }
        if isStaleAfterLoad {
            lock.withLock { _ = inFlightKeys.remove(key) }
            return
        }

        guard let bgra = rasterizeTryoutTileBGRA(
            descriptor: descriptor,
            fontPath: key.fontPath,
            sampleText: key.text,
            pointSize: pointSize,
            darkMode: key.darkMode
        ) else {
            lock.withLock { _ = inFlightKeys.remove(key) }
            return
        }

        // Final staleness check before allocating GPU `MTLTexture`.
        let isStaleBeforeUpload: Bool = lock.withLock { generation < activeGeneration }
        if isStaleBeforeUpload {
            lock.withLock { _ = inFlightKeys.remove(key) }
            return
        }

        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: tileWidth,
            height: tileHeight,
            mipmapped: false
        )
        texDesc.usage = [.shaderRead]
        texDesc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        guard let tex = device.makeTexture(descriptor: texDesc) else {
            lock.withLock { _ = inFlightKeys.remove(key) }
            return
        }
        tex.label = "FontLiveWallTile"

        let bpr = tileWidth * 4
        bgra.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, tileWidth, tileHeight),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: bpr
                )
            }
        }

        let byteCost = tileWidth * tileHeight * 4
        var notifyHandler: (() -> Void)? = nil

        lock.lock()
        inFlightKeys.remove(key)
        if generation < activeGeneration {
            lock.unlock()
            return
        }

        let (insertedNode, _) = cache.insertWithoutAutoEvict(key, value: tex, cost: byteCost)
        latestKeyByPathDark[Self.pathDarkKey(fontPath: key.fontPath, darkMode: key.darkMode)] = key
        cache.evict(shouldEvict: { $0 !== insertedNode }, onEvict: { k, evictedTex, _ in
            self.cleanupEvictedLocked(key: k, texture: evictedTex)
        })

        if !readyNotifyScheduled, let cb = _onTextureReady {
            readyNotifyScheduled = true
            notifyHandler = cb
        }
        lock.unlock()

        if let cb = notifyHandler {
            DispatchQueue.main.async { [weak self] in
                self?.lock.withLock { self?.readyNotifyScheduled = false }
                cb()
            }
        }
    }

    private func loadPrimaryFontDescriptor(atPath path: String, mtimeNs: Int64) -> CTFontDescriptor? {
        let cacheKey = "\(path)#\(mtimeNs)" as NSString
        if let cached = descriptorCache.object(forKey: cacheKey) {
            return cached
        }

        guard !ICloudPlatformService.isDataless(path: path) else {
            return nil
        }

        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: path),
           let sz = attrs[.size] as? NSNumber,
           sz.int64Value <= 0 || sz.int64Value > Self.maxFontFileBytes
        {
            return nil
        }

        let url = URL(fileURLWithPath: path)
        guard let rawData = try? Data(contentsOf: url), !rawData.isEmpty else {
            return nil
        }

        let ext = url.pathExtension.lowercased()
        let descs: [CTFontDescriptor]?
        if ext == "woff2" || Woff2FontDecoder.isWoff2(rawData) {
            descs = Woff2FontDecoder.createFontDescriptors(fromData: rawData)
        } else if ext == "woff" {
            if let sfnt = MediaImageDecoder.decompressWOFF1IfNeeded(rawData) {
                descs = CTFontManagerCreateFontDescriptorsFromData(sfnt as CFData) as? [CTFontDescriptor]
            } else {
                descs = nil
            }
        } else {
            descs = CTFontManagerCreateFontDescriptorsFromData(rawData as CFData) as? [CTFontDescriptor]
        }

        guard let descs, let primary = descs.first else { return nil }

        descriptorCache.setObject(primary, forKey: cacheKey)
        return primary
    }

    private func rasterizeTryoutTileBGRA(
        descriptor: CTFontDescriptor,
        fontPath: String,
        sampleText: String,
        pointSize: CGFloat,
        darkMode: Bool
    ) -> [UInt8]? {
        let w = tileWidth
        let h = tileHeight
        let bpr = w * 4
        var buf = [UInt8](repeating: 0, count: h * bpr)
        let ok: Bool = buf.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = RenderColorSpace.makeP3BGRAContext(data: base, width: w, height: h, bytesPerRow: bpr)
            else { return false }

            let cw = CGFloat(w)
            let ch = CGFloat(h)

            // 1. Studio Display P3 card background
            let bgComponents: [CGFloat] = darkMode
                ? [0.110, 0.116, 0.132, 1.0]
                : [0.968, 0.970, 0.978, 1.0]
            if let bgColor = CGColor(colorSpace: colorSpaceP3, components: bgComponents) {
                ctx.setFillColor(bgColor)
                ctx.fill(CGRect(x: 0, y: 0, width: cw, height: ch))
            }

            // 2. Subtle baseline divider above family footer
            let dividerComponents: [CGFloat] = darkMode
                ? [1.0, 1.0, 1.0, 0.08]
                : [0.0, 0.0, 0.0, 0.07]
            if let divColor = CGColor(colorSpace: colorSpaceP3, components: dividerComponents) {
                ctx.setStrokeColor(divColor)
                ctx.setLineWidth(1.0)
                let divY = ch * 0.24
                ctx.move(to: CGPoint(x: 20, y: divY))
                ctx.addLine(to: CGPoint(x: cw - 20, y: divY))
                ctx.strokePath()
            }

            // 3. Build CoreText font with metric-aware clamping & CJK anti-tofu cascade fallback
            //    (never mutates system font registry; never produces blank cards across 14..144 pt).
            let textBox = CGRect(x: 20, y: ch * 0.28, width: cw - 40, height: ch * 0.64)
            let requestedPt = max(14.0, min(144.0, pointSize * 1.4))
            let probeBase = CTFontCreateWithFontDescriptor(descriptor, requestedPt, nil)
            let probeMetricHeight = CTFontGetAscent(probeBase) + CTFontGetDescent(probeBase)
            let maxMetricHeight = textBox.height * 0.94
            let renderPt: CGFloat
            if probeMetricHeight > maxMetricHeight && probeMetricHeight > 1.0 {
                renderPt = max(14.0, requestedPt * (maxMetricHeight / probeMetricHeight))
            } else {
                renderPt = requestedPt
            }

            let baseFont = (abs(renderPt - requestedPt) < 0.01)
                ? probeBase
                : CTFontCreateWithFontDescriptor(descriptor, renderPt, nil)
            let cascadeAttrs: [CFString: Any] = [
                kCTFontCascadeListAttribute: Self.cjkFallbackDescriptors,
            ]
            let cascadeDesc = CTFontDescriptorCreateWithAttributes(cascadeAttrs as CFDictionary)
            let specimenFont = CTFontCreateCopyWithAttributes(baseFont, renderPt, nil, cascadeDesc)

            let fgComponents: [CGFloat] = darkMode
                ? [0.955, 0.962, 0.985, 1.0]
                : [0.095, 0.105, 0.130, 1.0]
            let fgColor = CGColor(colorSpace: colorSpaceP3, components: fgComponents)
                ?? CGColor(gray: darkMode ? 0.96 : 0.10, alpha: 1.0)

            var lineBreak = CTLineBreakMode.byTruncatingTail
            var lineSpacing: CGFloat = 4.0
            let paragraphStyle = withUnsafePointer(to: &lineBreak) { lbPtr in
                withUnsafePointer(to: &lineSpacing) { lsPtr in
                    var settings = [
                        CTParagraphStyleSetting(
                            spec: .lineBreakMode,
                            valueSize: MemoryLayout<CTLineBreakMode>.size,
                            value: lbPtr
                        ),
                        CTParagraphStyleSetting(
                            spec: .lineSpacingAdjustment,
                            valueSize: MemoryLayout<CGFloat>.size,
                            value: lsPtr
                        ),
                    ]
                    return CTParagraphStyleCreate(&settings, settings.count)
                }
            }

            let sampleAttrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): specimenFont,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): fgColor,
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraphStyle,
            ]
            let attrStr = NSAttributedString(string: sampleText, attributes: sampleAttrs)
            let framesetter = CTFramesetterCreateWithAttributedString(attrStr)

            // Draw wrapped tryout text inside upper specimen viewport; fall back to clipped vertically-centered
            // `CTLineDraw` whenever tall display / cascade metrics cause `CTFramesetterCreateFrame` to lay out 0 lines.
            let framePath = CGMutablePath()
            framePath.addRect(textBox)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), framePath, nil)
            let lineCount = CFArrayGetCount(CTFrameGetLines(frame))
            ctx.textMatrix = .identity
            if lineCount > 0 {
                CTFrameDraw(frame, ctx)
            } else {
                let singleAttrs: [NSAttributedString.Key: Any] = [
                    NSAttributedString.Key(kCTFontAttributeName as String): specimenFont,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): fgColor,
                ]
                let singleLine = CTLineCreateWithAttributedString(
                    NSAttributedString(string: sampleText, attributes: singleAttrs)
                )
                let ellipsisLine = CTLineCreateWithAttributedString(
                    NSAttributedString(string: "…", attributes: singleAttrs)
                )
                let drawLine = CTLineCreateTruncatedLine(singleLine, Double(textBox.width), .end, ellipsisLine)
                    ?? singleLine
                var lineAscent: CGFloat = 0
                var lineDescent: CGFloat = 0
                var lineLeading: CGFloat = 0
                _ = CTLineGetTypographicBounds(drawLine, &lineAscent, &lineDescent, &lineLeading)
                let baselineY = textBox.midY - (lineAscent - lineDescent) * 0.5
                ctx.saveGState()
                ctx.clip(to: textBox)
                ctx.textPosition = CGPoint(x: textBox.minX, y: baselineY)
                CTLineDraw(drawLine, ctx)
                ctx.restoreGState()
            }

            // 4. Draw family + style caption footer
            let rawFamily = (CTFontCopyFamilyName(baseFont) as String?)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let familyName = (rawFamily?.isEmpty == false)
                ? rawFamily!
                : URL(fileURLWithPath: fontPath).deletingPathExtension().lastPathComponent
            let styleName = ((CTFontDescriptorCopyAttribute(descriptor, kCTFontStyleNameAttribute) as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let caption = styleName.isEmpty ? familyName : "\(familyName) · \(styleName)"

            let metaFont = CTFontCreateUIFontForLanguage(.system, 16.0, nil)
                ?? CTFontCreateWithName("HelveticaNeue" as CFString, 16.0, nil)
            let metaComponents: [CGFloat] = darkMode
                ? [0.58, 0.63, 0.72, 0.88]
                : [0.40, 0.44, 0.52, 0.88]
            let metaColor = CGColor(colorSpace: colorSpaceP3, components: metaComponents)
                ?? CGColor(gray: 0.5, alpha: 0.88)
            let capAttrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): metaFont,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): metaColor,
            ]
            let capLine = CTLineCreateWithAttributedString(NSAttributedString(string: caption, attributes: capAttrs))
            ctx.textPosition = CGPoint(x: 20, y: ch * 0.08)
            CTLineDraw(capLine, ctx)

            return true
        }

        return ok ? buf : nil
    }

    // MARK: - LRU Cleanup Helpers (Caller Holds `lock`)

    private static func pathDarkKey(fontPath: String, darkMode: Bool) -> String {
        "\(darkMode ? "D" : "L")|\(fontPath)"
    }

    private func cleanupEvictedLocked(key: CacheKey, texture: MTLTexture) {
        let pdKey = Self.pathDarkKey(fontPath: key.fontPath, darkMode: key.darkMode)
        if latestKeyByPathDark[pdKey] == key {
            latestKeyByPathDark.removeValue(forKey: pdKey)
        }
        _ = texture
    }
}
