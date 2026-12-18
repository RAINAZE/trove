#if TROVE_VERIFY
import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import CTroveFFI
import Foundation
import ImageIO
import Metal
import QuartzCore
import SQLite3
import UniformTypeIdentifiers

// MARK: - MetalWallHostView Live UI Test Hooks

extension MetalWallHostView {
    var isPresentsWithTransactionActive: Bool {
        canvasView.metalLayer.presentsWithTransaction
    }

    func resetLiveTelemetry() {
        displayLinkPauseCountDuringSession = 0
        lastFrameTickTime = 0.0
    }

    @discardableResult
    func zoomToMaxColsImmediate() -> Int {
        guard let st = appState, st.layoutMode != .list else { return 1 }
        let vw = max(240.0, Float(bounds.width))
        let gx = Float(st.displayOptions.gapX)
        let maxC = Self.columnRange(forViewportWidth: vw, gapX: gx).upperBound
        let cw = Self.cardWidthForExactCols(maxC, vw: vw, gx: gx)
        zoomSession = nil
        resizeSession?.settleWork?.cancel()
        resizeSession = nil
        st.commitCardWidth(cw)
        requestRender()
        return st.layoutCols
    }

    func simulateLiveFastScrollStep(deltaY: Float) {
        let minSY = -Float(scrollView.contentInsets.top)
        let maxSY = max(minSY, Float(documentView.frame.height + scrollView.contentInsets.bottom - bounds.height))
        let nextY = min(maxSY, max(minSY, currentScrollY + deltaY))
        isProgrammaticScroll = false
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: CGFloat(nextY)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func snapshotCanvasCGImage() -> CGImage? {
        guard let renderer,
              let pipeline = mediaPipeline,
              bounds.width >= 2.0,
              bounds.height >= 2.0
        else { return nil }

        let scale = canvasView.metalLayer.contentsScale > 0
            ? canvasView.metalLayer.contentsScale
            : (window?.backingScaleFactor ?? 2.0)
        let pxW = max(2, Int((bounds.width * scale).rounded()))
        let pxH = max(2, Int((bounds.height * scale).rounded()))

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: pxW,
            height: pxH,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: renderer.device)
        guard let target = renderer.device.makeTexture(descriptor: desc) else { return nil }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MetalWallRenderer.linearClearColor(isDark: isDarkAppearance)

        renderer.beginFrameWait()
        guard let cb = renderer.commandQueue.makeCommandBuffer() else {
            renderer.cancelFrameWait()
            return nil
        }
        let fSeq = renderer.nextFrameNumber()
        let ringSlot = renderer.activeRingSlot

        if activeLayout == nil {
            renderer.beginOverlayChromeCollection()
        } else if let st = appState, let lay = activeLayout, let lib = st.libHandle, resizeSession == nil && zoomSession == nil {
            prepareNormalWallOverlaysBeforeBlit(
                renderer: renderer,
                layout: lay,
                scrollY: currentScrollY,
                viewportSize: bounds.size,
                scale: scale,
                options: st.displayOptions,
                isDark: isDarkAppearance,
                lib: lib,
                frameSeq: fSeq
            )
        }

        pipeline.encodeFrameUploadsAndSync(
            commandBuffer: cb,
            ringSlot: ringSlot,
            currentFrame: fSeq,
            completedFrame: renderer.completedFrameNumber
        )
        textAtlas?.encodePendingUploads(
            commandBuffer: cb,
            ringSlot: ringSlot,
            completedFrame: renderer.completedFrameNumber
        )
        let snapNowT = CACurrentMediaTime()
        let preparedZoomComp = encodeZoomOffscreenTopLayerIfNeeded(
            commandBuffer: cb,
            targetTexture: target,
            renderer: renderer,
            pipeline: pipeline,
            renderViewportSize: bounds.size,
            visibleViewportSize: bounds.size,
            scale: scale,
            nowT: snapNowT,
            ringSlot: ringSlot,
            updateSideEffects: false
        )
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else {
            renderer.signalFrameCompletion(commandBuffer: cb, frameNumber: fSeq)
            cb.commit()
            return nil
        }
        renderer.signalFrameCompletion(commandBuffer: cb, frameNumber: fSeq)

        _ = encodeWallPass(
            encoder: enc,
            renderer: renderer,
            pipeline: pipeline,
            renderViewportSize: bounds.size,
            visibleViewportSize: bounds.size,
            scale: scale,
            nowT: snapNowT,
            ringSlot: ringSlot,
            updateSideEffects: false,
            preparedZoomComposite: preparedZoomComp
        )
        enc.endEncoding()
        TroveMetalCapabilities.synchronizeForCPUReadback(texture: target, on: cb)
        cb.commit()
        cb.waitUntilCompleted()

        let bytesPerRow = pxW * 4
        var bytes = Data(count: bytesPerRow * pxH)
        bytes.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress {
                target.getBytes(base, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, pxW, pxH), mipmapLevel: 0)
            }
        }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let cs = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

@MainActor
func verifyCapturePlainWindowPNG(window: NSWindow, to path: String) -> Bool {
    guard let rootView = window.contentView?.superview ?? window.contentView else { return false }
    let rootBounds = rootView.bounds
    guard rootBounds.width >= 2, rootBounds.height >= 2 else { return false }
    rootView.layoutSubtreeIfNeeded()
    window.displayIfNeeded()

    guard let rep = rootView.bitmapImageRepForCachingDisplay(in: rootBounds) else { return false }
    rootView.cacheDisplay(in: rootBounds, to: rep)

    let scale = max(1, Int((window.backingScaleFactor).rounded()))
    let pxW = Int(rootBounds.width) * scale
    let pxH = Int(rootBounds.height) * scale

    guard let outRep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pxW,
        pixelsHigh: pxH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return false }
    outRep.size = rootBounds.size

    guard let ctx = NSGraphicsContext(bitmapImageRep: outRep) else { return false }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    defer { NSGraphicsContext.restoreGraphicsState() }

    let isDark = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    let bgVal: CGFloat = isDark ? (24.0 / 255.0) : (243.0 / 255.0)
    ctx.cgContext.setFillColor(NSColor(srgbRed: bgVal, green: bgVal, blue: bgVal, alpha: 1.0).cgColor)
    ctx.cgContext.fill(rootBounds)
    rep.draw(in: rootBounds)

    guard let pngData = outRep.representation(using: .png, properties: [:]) else { return false }
    do {
        try pngData.write(to: URL(fileURLWithPath: path))
        return true
    } catch {
        return false
    }
}

// MARK: - Shared E2E Probe Harness & Headless Utilities

struct E2ECaseResult {
    let suite: String
    let name: String
    let passed: Bool
    let durationMs: Double
    let detail: String
    let metrics: [String: Any]
    let skipped: Bool

    init(
        suite: String,
        name: String,
        passed: Bool,
        durationMs: Double,
        detail: String,
        metrics: [String: Any],
        skipped: Bool = false
    ) {
        self.suite = suite
        self.name = name
        self.passed = passed
        self.durationMs = durationMs
        self.detail = detail
        self.metrics = metrics
        self.skipped = skipped
    }

    func toDict() -> [String: Any] {
        var d: [String: Any] = [
            "suite": suite,
            "name": name,
            "passed": passed,
            "duration_ms": (durationMs * 1000.0).rounded() / 1000.0,
            "detail": detail,
        ]
        if skipped {
            d["skipped"] = true
        }
        if !metrics.isEmpty {
            d["metrics"] = metrics
        }
        return d
    }
}

struct ProbeFailure: Error {
    let detail: String
    let metrics: [String: Any]

    init(_ detail: String, metrics: [String: Any] = [:]) {
        self.detail = detail
        self.metrics = metrics
    }
}

struct ProbeCaseOutcome {
    let passed: Bool
    let detail: String
    let metrics: [String: Any]

    init(passed: Bool = true, detail: String, metrics: [String: Any] = [:]) {
        self.passed = passed
        self.detail = detail
        self.metrics = metrics
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ val: T) {
        var le = val.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendBE<T: FixedWidthInteger>(_ val: T) {
        var be = val.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    mutating func appendFloatLE(_ val: Float) {
        appendLE(val.bitPattern)
    }
}

struct VerifyMCPProcessResult: @unchecked Sendable {
    let exitCode: Int32
    let rawStdout: String
    let responses: [Int: [String: Any]]
}

private final class OffscreenVerifyWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

enum E2EProbeUtil {
    /// A supplied bundle must be checked even if it is missing. Verify-only runs may have no app.
    static func appBundle(in root: URL) -> URL? {
        if let selected = ProcessInfo.processInfo.environment["TROVE_VERIFY_APP"] {
            return URL(fileURLWithPath: selected, relativeTo: root)
        }
        #if arch(x86_64)
        let app = root.appendingPathComponent("dist/x86_64/TroveNative.app")
        #else
        let app = root.appendingPathComponent("dist/TroveNative.app")
        #endif
        return FileManager.default.fileExists(atPath: app.path) ? app : nil
    }

    // MARK: - Case Runner, Filtering & Assertions

    /// Optional case filter set by `--e2e-suite --case <substr>` (supports comma-separated substrings;
    /// matched case-insensitively against `name` or `suite/name`).
    @MainActor
    static var caseFilter: String? = nil

    @MainActor
    static func matchesCaseFilter(suite: String, name: String) -> Bool {
        guard let raw = caseFilter?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        let tokens = raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return true }
        let lowerName = name.lowercased()
        let lowerFull = "\(suite.lowercased())/\(lowerName)"
        return tokens.contains { tok in
            lowerName.contains(tok) || lowerFull.contains(tok)
        }
    }

    @MainActor
    static func makeSkippedResult(suite: String, name: String) -> E2ECaseResult {
        E2ECaseResult(
            suite: suite,
            name: name,
            passed: true,
            durationMs: 0.0,
            detail: "skipped by --case filter '\(caseFilter ?? "")'",
            metrics: [:],
            skipped: true
        )
    }

    @MainActor
    static func runCase(
        suite: String,
        name: String,
        _ body: @MainActor () async throws -> ProbeCaseOutcome
    ) async -> E2ECaseResult {
        if !matchesCaseFilter(suite: suite, name: name) {
            return makeSkippedResult(suite: suite, name: name)
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        do {
            let out = try await body()
            return E2ECaseResult(
                suite: suite,
                name: name,
                passed: out.passed,
                durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                detail: out.detail,
                metrics: out.metrics
            )
        } catch let failure as ProbeFailure {
            return E2ECaseResult(
                suite: suite,
                name: name,
                passed: false,
                durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                detail: failure.detail,
                metrics: failure.metrics
            )
        } catch {
            return E2ECaseResult(
                suite: suite,
                name: name,
                passed: false,
                durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                detail: error.localizedDescription,
                metrics: [:]
            )
        }
    }

    static func expect(
        _ condition: Bool,
        _ detail: @autoclosure () -> String,
        metrics: [String: Any] = [:]
    ) throws {
        if !condition {
            throw ProbeFailure(detail(), metrics: metrics)
        }
    }

    static func unwrap<T>(
        _ value: T?,
        _ detail: @autoclosure () -> String,
        metrics: [String: Any] = [:]
    ) throws -> T {
        guard let value else {
            throw ProbeFailure(detail(), metrics: metrics)
        }
        return value
    }

    // MARK: - Temp Dirs, Managed Libraries & Action Helpers

    static func makeTempDir(_ name: String, under root: URL) throws -> URL {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeTempManagedLib(under dir: URL, name: String) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let libURL = dir.appendingPathComponent("\(name).trovelib", isDirectory: true)
        let res = TroveLibraryHandle.createManagedLibrary(path: libURL.path, name: name)
        try expect((res?["status"] as? String) == "success", "createManagedLibrary(\(name)) failed: \(String(describing: res))")
        return libURL
    }

    @MainActor
    static func openManagedAppState(
        at libURL: URL,
        name: String? = nil,
        cloudProvider: CloudStorageProvider? = nil,
        timeout: TimeInterval = 6.0
    ) async throws -> (appState: AppState, lib: TroveLibraryHandle) {
        if let name {
            try FileManager.default.createDirectory(at: libURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let res = TroveLibraryHandle.createManagedLibrary(path: libURL.path, name: name)
            try expect((res?["status"] as? String) == "success", "createManagedLibrary(\(name)) failed: \(String(describing: res))")
        }
        let appState = cloudProvider.map { AppState(cloudProvider: $0) } ?? AppState()
        appState.isLiveUITestMode = true
        appState.openLibrary(path: libURL.path)
        let opened = await waitUntil(timeout: timeout) {
            appState.libHandle != nil && !appState.isLoadingLibrary
        }
        guard opened, let lib = appState.libHandle else {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
            throw ProbeFailure("failed to open library at \(libURL.path)")
        }
        return (appState, lib)
    }

    static func extractId(from res: [String: Any]?, keys: [String] = ["result", "folder"]) -> String {
        if let data = res?["data"] as? [String: Any] {
            for k in keys {
                if let nested = data[k] as? [String: Any], let id = nested["id"] as? String, !id.isEmpty {
                    return id
                }
            }
            if let id = data["id"] as? String, !id.isEmpty { return id }
        }
        if let id = res?["id"] as? String, !id.isEmpty { return id }
        return ""
    }

    static func extractImportedIds(from res: [String: Any]?) -> [String] {
        if let data = res?["data"] as? [String: Any] {
            if let ids = data["ids"] as? [String], !ids.isEmpty { return ids }
            if let result = data["result"] as? [String: Any], let ids = result["ids"] as? [String], !ids.isEmpty { return ids }
        }
        return []
    }

    @MainActor
    static func importFiles(
        _ paths: [String],
        into appState: AppState,
        folderId: String? = nil,
        tags: [String]? = nil
    ) -> [String] {
        guard let lib = appState.libHandle else { return [] }
        var params: [String: Any] = ["paths": paths]
        if let folderId, !folderId.isEmpty { params["folder_id"] = folderId }
        if let tags, !tags.isEmpty { params["tags"] = tags }
        let res = lib.runAction(name: "import.files", params: params, dryRun: false, journalDir: appState.journalDir)
        guard (res?["status"] as? String) == "success" else { return [] }
        appState.refreshSummary()
        appState.runQueryAndLayout()
        return extractImportedIds(from: res)
    }

    @MainActor
    static func createFolder(
        name: String,
        parentId: String? = nil,
        in appState: AppState
    ) -> String? {
        guard let lib = appState.libHandle else { return nil }
        var params: [String: Any] = ["name": name]
        if let parentId, !parentId.isEmpty { params["parent_id"] = parentId }
        let res = lib.runAction(name: "folder.create", params: params, dryRun: false, journalDir: appState.journalDir)
        guard (res?["status"] as? String) == "success" else { return nil }
        appState.refreshSummary()
        let fid = extractId(from: res, keys: ["folder", "result"])
        if !fid.isEmpty { return fid }
        return appState.flatFolders.first(where: { $0.name == name })?.id
    }

    @MainActor
    static func itemBrief(id: String, in appState: AppState) -> ItemBrief? {
        guard let lib = appState.libHandle, let idx = appState.itemIndex(forItemId: id) else { return nil }
        return lib.itemBrief(itemIdx: idx)
    }

    @MainActor
    static func itemDetail(id: String, in appState: AppState) -> [String: Any]? {
        guard let lib = appState.libHandle, let idx = appState.itemIndex(forItemId: id) else { return nil }
        return lib.itemDetailDict(itemIdx: idx)
    }
    @MainActor
    static func ensureHeadlessAppKit() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        if !app.isRunning {
            app.finishLaunching()
        }
    }

    @MainActor
    static func makeOffscreenWindow(width: CGFloat = 640, height: CGFloat = 480) -> NSWindow {
        ensureHeadlessAppKit()
        let win = OffscreenVerifyWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: width, height: height),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.transient, .ignoresCycle]
        win.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        return win
    }

    @MainActor
    private static func drainMainRunLoopOnce() {
        _ = CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.01, false)
    }

    @MainActor
    static func pumpMainRunLoop(seconds: TimeInterval) async {
        let end = Date().addingTimeInterval(max(0.005, seconds))
        while Date() < end {
            drainMainRunLoopOnce()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        drainMainRunLoopOnce()
    }

    @MainActor
    static func waitUntil(timeout: TimeInterval, pollInterval: TimeInterval = 0.02, condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        let stepNs = UInt64(max(0.005, pollInterval) * 1_000_000_000)
        while Date() < deadline {
            if condition() { return true }
            drainMainRunLoopOnce()
            try? await Task.sleep(nanoseconds: stepNs)
        }
        drainMainRunLoopOnce()
        return condition()
    }

    /// Creates a minimal valid empty Eagle `.library` directory.
    static func createEmptyEagleLibrary(at url: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        try fm.createDirectory(at: url.appendingPathComponent("images"), withIntermediateDirectories: true)
        let meta: [String: Any] = [
            "folders": [],
            "smartFolders": [],
            "quickAccess": [],
            "tagsGroups": [],
            "modificationTime": Int64(Date().timeIntervalSince1970 * 1000),
            "applicationVersion": "4.0.0",
        ]
        let data = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted])
        try data.write(to: url.appendingPathComponent("metadata.json"), options: .atomic)
        try "{}".data(using: .utf8)!.write(to: url.appendingPathComponent("mtime.json"), options: .atomic)
    }

    static func makeSolidCGImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) -> CGImage? {
        let bpr = width * 4
        var bytes = [UInt8](repeating: 0, count: bpr * height)
        var i = 0
        while i < bytes.count {
            bytes[i] = r
            bytes[i + 1] = g
            bytes[i + 2] = b
            bytes[i + 3] = a
            i += 4
        }
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(bytes) as CFData)
        else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bpr,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    static func encodeImageData(
        width: Int,
        height: Int,
        r: UInt8,
        g: UInt8,
        b: UInt8,
        type: UTType,
        orientation: Int? = nil
    ) -> Data? {
        guard let cg = makeSolidCGImage(width: width, height: height, r: r, g: g, b: b) else {
            return nil
        }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, type.identifier as CFString, 1, nil) else {
            return nil
        }
        var props: [CFString: Any] = [:]
        if let orientation {
            props[kCGImagePropertyOrientation] = orientation
            props[kCGImagePropertyTIFFDictionary] = [
                kCGImagePropertyTIFFOrientation: orientation,
            ]
        }
        if type == .jpeg {
            props[kCGImageDestinationLossyCompressionQuality] = 0.95
        }
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutable as Data
    }

    @discardableResult
    static func writeSyntheticImage(
        to url: URL,
        width: Int,
        height: Int,
        r: UInt8,
        g: UInt8,
        b: UInt8,
        type: UTType,
        orientation: Int? = nil
    ) -> Bool {
        guard let data = encodeImageData(
            width: width, height: height, r: r, g: g, b: b, type: type, orientation: orientation
        ) else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func findSubviews<T: NSView>(ofType type: T.Type, in root: NSView) -> [T] {
        var out: [T] = []
        if let matched = root as? T {
            out.append(matched)
        }
        for sub in root.subviews {
            out.append(contentsOf: findSubviews(ofType: type, in: sub))
        }
        return out
    }

    // MARK: - Shared Binary & Media Fixture Helpers

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? ((crc >> 1) ^ 0xEDB8_8320) : (crc >> 1)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    @discardableResult
    static func writeSyntheticExifJPEG(
        to url: URL,
        width: Int,
        height: Int,
        r: UInt8,
        g: UInt8,
        b: UInt8,
        make: String,
        model: String,
        lens: String = "FE 35mm F1.4 GM",
        iso: Int = 400,
        aperture: Double = 2.8,
        focalLength: Double = 35.0,
        shutterSec: Double = 1.0 / 250.0,
        quality: Double = 0.92
    ) -> Bool {
        guard let cg = makeSolidCGImage(width: width, height: height, r: r, g: g, b: b) else {
            return false
        }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.jpeg.identifier as CFString, 1, nil) else {
            return false
        }
        let tiffDict: [CFString: Any] = [
            kCGImagePropertyTIFFMake: make,
            kCGImagePropertyTIFFModel: model,
        ]
        let exifDict: [CFString: Any] = [
            kCGImagePropertyExifLensModel: lens,
            kCGImagePropertyExifISOSpeedRatings: [iso],
            kCGImagePropertyExifFNumber: aperture,
            kCGImagePropertyExifFocalLength: focalLength,
            kCGImagePropertyExifExposureTime: shutterSec,
            kCGImagePropertyExifColorSpace: 1,
        ]
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImagePropertyTIFFDictionary: tiffDict,
            kCGImagePropertyExifDictionary: exifDict,
        ]
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (mutable as Data).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func writeSyntheticWAV(
        to url: URL,
        sampleRate: UInt32,
        durationSeconds: Double,
        frequencyHz: Double,
        amplitude: Double = 0.72,
        modulated: Bool = false
    ) throws {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let sampleCount = Int(Double(sampleRate) * durationSeconds)
        let dataByteCount = UInt32(sampleCount * Int(channels) * Int(bitsPerSample / 8))
        let riffChunkSize = UInt32(36) + dataByteCount
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)

        var wav = Data()
        wav.reserveCapacity(44 + Int(dataByteCount))
        wav.append(contentsOf: "RIFF".utf8)
        wav.appendLE(riffChunkSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        wav.appendLE(UInt32(16))
        wav.appendLE(UInt16(1))
        wav.appendLE(channels)
        wav.appendLE(sampleRate)
        wav.appendLE(byteRate)
        wav.appendLE(blockAlign)
        wav.appendLE(bitsPerSample)
        wav.append(contentsOf: "data".utf8)
        wav.appendLE(dataByteCount)

        for i in 0..<sampleCount {
            let t = Double(i) / Double(sampleRate)
            let env = modulated ? (0.35 + 0.65 * abs(sin(t * .pi * 2.0))) : 1.0
            let sample = sin(2.0 * .pi * frequencyHz * t) * amplitude * env
            let pcm = Int16(max(-32767.0, min(32767.0, sample * 32767.0)))
            wav.appendLE(pcm)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try wav.write(to: url, options: .atomic)
    }

    static func writeSyntheticMP4(
        to url: URL,
        width: Int,
        height: Int,
        frameCount: Int,
        fps: Int32
    ) async -> Bool {
        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return false }
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = false
        let bufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: bufferAttrs
        )
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

        for f in 0..<frameCount {
            var waited = 0
            while !input.isReadyForMoreMediaData && waited < 200 {
                try? await Task.sleep(nanoseconds: 5_000_000)
                waited += 1
            }
            guard input.isReadyForMoreMediaData else {
                writer.cancelWriting()
                return false
            }
            var pb: CVPixelBuffer? = nil
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, bufferAttrs as CFDictionary, &pb
            )
            guard status == kCVReturnSuccess, let pixelBuffer = pb else {
                writer.cancelWriting()
                return false
            }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                let r = UInt8((40 + f * 14) % 255)
                let g = UInt8((180 + 255 - (f * 8) % 255) % 255)
                let b = UInt8((90 + f * 10) % 255)
                for y in 0..<height {
                    let row = ptr.advanced(by: y * bpr)
                    for x in 0..<width {
                        let off = x * 4
                        row[off] = b
                        row[off + 1] = g
                        row[off + 2] = r
                        row[off + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            let pts = CMTime(value: CMTimeValue(f), timescale: fps)
            if !adaptor.append(pixelBuffer, withPresentationTime: pts) {
                writer.cancelWriting()
                return false
            }
        }

        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { return false }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let sz = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        return sz > 0
    }

    // MARK: - Shared SQLite Helpers

    enum SQLiteBindValue {
        case text(String)
        case int64(Int64)
    }

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    static func sqliteExec(dbPath: String, sql: String) -> Bool {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return false
        }
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "PRAGMA busy_timeout=5000;", nil, nil, nil)
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    static func sqliteExecBatch(
        dbPath: String,
        statements: [(sql: String, bindings: [SQLiteBindValue])]
    ) -> Bool {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return false
        }
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "PRAGMA busy_timeout=5000;", nil, nil, nil)
        for item in statements {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, item.sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }
            for (idx, val) in item.bindings.enumerated() {
                let pos = Int32(idx + 1)
                switch val {
                case .text(let s):
                    s.withCString { _ = sqlite3_bind_text(stmt, pos, $0, -1, sqliteTransient) }
                case .int64(let n):
                    _ = sqlite3_bind_int64(stmt, pos, n)
                }
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        }
        return true
    }

    private static func sqliteScalar<T>(
        dbPath: String,
        sql: String,
        bindText: String? = nil,
        extract: (OpaquePointer) -> T?
    ) -> T? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        if let bindText {
            bindText.withCString { _ = sqlite3_bind_text(stmt, 1, $0, -1, sqliteTransient) }
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return extract(stmt)
    }

    static func sqliteScalarString(dbPath: String, sql: String, bindText: String? = nil) -> String? {
        sqliteScalar(dbPath: dbPath, sql: sql, bindText: bindText) { stmt in
            guard let cStr = sqlite3_column_text(stmt, 0) else { return nil }
            return String(cString: cStr)
        }
    }

    static func sqliteScalarInt64(dbPath: String, sql: String, bindText: String? = nil) -> Int64? {
        sqliteScalar(dbPath: dbPath, sql: sql, bindText: bindText) { stmt in
            guard sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
            return sqlite3_column_int64(stmt, 0)
        }
    }

    static func sqliteScalarDouble(dbPath: String, sql: String, bindText: String? = nil) -> Double? {
        sqliteScalar(dbPath: dbPath, sql: sql, bindText: bindText) { stmt in
            guard sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
            return sqlite3_column_double(stmt, 0)
        }
    }

    static func sqliteScalarBlob(dbPath: String, sql: String, bindText: String? = nil) -> Data? {
        sqliteScalar(dbPath: dbPath, sql: sql, bindText: bindText) { stmt in
            let byteCount = Int(sqlite3_column_bytes(stmt, 0))
            guard byteCount > 0, let rawPtr = sqlite3_column_blob(stmt, 0) else { return nil }
            return Data(bytes: rawPtr, count: byteCount)
        }
    }

    static func sqliteIntegrityCheckOk(dbPath: String) -> Bool {
        (sqliteScalarString(dbPath: dbPath, sql: "PRAGMA integrity_check;") ?? "").lowercased() == "ok"
    }

    // MARK: - Shared Directory Snapshot & In-Place MCP Helpers

    static func snapshotDirectoryTree(root: URL) -> [String: Int64] {
        var map: [String: Int64] = [:]
        let fm = FileManager.default
        let basePath = root.resolvingSymlinksInPath().standardizedFileURL.path
        if let en = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) {
            while let u = en.nextObject() as? URL {
                let vals = try? u.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if vals?.isRegularFile == true {
                    let full = u.resolvingSymlinksInPath().standardizedFileURL.path
                    let rel = full.hasPrefix(basePath + "/") ? String(full.dropFirst(basePath.count + 1)) : u.lastPathComponent
                    map[rel] = Int64(vals?.fileSize ?? 0)
                }
            }
        }
        return map
    }

    static func runMCPProcess(
        executablePath: String,
        arguments: [String],
        requests: [[String: Any]]
    ) -> VerifyMCPProcessResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        proc.environment = ProcessInfo.processInfo.environment

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return VerifyMCPProcessResult(exitCode: -1, rawStdout: "", responses: [:])
        }

        var outData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            _ = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        var inputPayload = Data()
        for req in requests {
            if let d = try? JSONSerialization.data(withJSONObject: req) {
                inputPayload.append(d)
                inputPayload.append(0x0A)
            }
        }
        inPipe.fileHandleForWriting.write(inputPayload)
        try? inPipe.fileHandleForWriting.close()

        proc.waitUntilExit()
        group.wait()

        let stdoutStr = String(data: outData, encoding: .utf8) ?? ""
        var parsed: [Int: [String: Any]] = [:]
        for line in stdoutStr.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let d = trimmed.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let idNum = obj["id"] as? NSNumber
            else { continue }
            parsed[idNum.intValue] = obj
        }
        return VerifyMCPProcessResult(exitCode: proc.terminationStatus, rawStdout: stdoutStr, responses: parsed)
    }

    static func runInPlaceMCP(
        libraryPath: String,
        requests: [[String: Any]],
        allowWrite: Bool = false,
        stateDir: String? = nil,
        guiUrl: String? = nil
    ) -> VerifyMCPProcessResult {
        var args = ["--mcp", "--lib", libraryPath]
        if allowWrite { args.append("--allow-write") }
        if let stateDir { args.append(contentsOf: ["--state-dir", stateDir]) }
        if let guiUrl { args.append(contentsOf: ["--gui-url", guiUrl]) }
        let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        return runMCPProcess(executablePath: selfPath, arguments: args, requests: requests)
    }

    static func parseMCPToolResult(_ resp: [String: Any]?) -> (obj: [String: Any]?, text: String, isError: Bool) {
        guard let resp else { return (nil, "", true) }
        if resp["error"] != nil { return (nil, String(describing: resp["error"]), true) }
        guard let result = resp["result"] as? [String: Any] else { return (nil, "", true) }
        let isErr = (result["isError"] as? Bool) ?? false
        let content = (result["content"] as? [[String: Any]]) ?? []
        let text = (content.first?["text"] as? String) ?? ""
        let obj = text.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        return (obj, text, isErr)
    }
}

/// Minimal POSIX loopback HTTP/1.1 mock server for deterministic local image/asset fetching,
/// byte-level `Range` 206 resumption with optional deterministic mid-stream drop, and custom raw handlers.
final class VerifyLoopbackHTTPServer: @unchecked Sendable {
    struct MockRoute {
        let status: Int
        let contentType: String
        let body: Data
        let supportRange: Bool
        let firstAttemptCutBytes: Int
    }

    struct RequestContext: Sendable {
        let clientFd: Int32
        let method: String
        let path: String
        let headers: [String: String]
        let rawRequest: String
    }

    struct Stats: Sendable {
        let requestCount: Int
        let saw206: Bool
        let lastRangeHeader: String
    }

    private let lock = NSLock()
    private var routes: [String: MockRoute] = [:]
    private var rawHandler: (@Sendable (RequestContext) -> Bool)? = nil
    private var listenFd: Int32 = -1
    private var running = false
    private(set) var port: UInt16 = 0
    private var acceptThread: Thread?

    private var requestCount = 0
    private var pathHitCounts: [String: Int] = [:]
    private var saw206 = false
    private var lastRangeHeader = ""

    func setRawHandler(_ handler: (@Sendable (RequestContext) -> Bool)?) {
        lock.lock()
        rawHandler = handler
        lock.unlock()
    }

    func register(
        path: String,
        contentType: String,
        body: Data,
        status: Int = 200,
        supportRange: Bool = false,
        firstAttemptCutBytes: Int = 0
    ) {
        lock.lock()
        routes[path] = MockRoute(
            status: status,
            contentType: contentType,
            body: body,
            supportRange: supportRange,
            firstAttemptCutBytes: firstAttemptCutBytes
        )
        lock.unlock()
    }

    func snapshotStats() -> Stats {
        lock.lock()
        defer { lock.unlock() }
        return Stats(requestCount: requestCount, saw206: saw206, lastRangeHeader: lastRangeHeader)
    }

    static func sendAll(_ fd: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let w = send(fd, base.advanced(by: sent), data.count - sent, 0)
                if w <= 0 { break }
                sent += w
            }
        }
    }

    func start() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindOk = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bindOk, listen(fd, 16) == 0 else {
            close(fd)
            return false
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameOk = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &addrLen) == 0
            }
        }
        guard nameOk else {
            close(fd)
            return false
        }
        port = UInt16(bigEndian: boundAddr.sin_port)
        listenFd = fd
        running = true

        let t = Thread { [weak self] in
            self?.acceptLoop()
        }
        t.name = "VerifyLoopbackHTTPServer"
        t.start()
        acceptThread = t
        return port > 0
    }

    func stop() {
        lock.lock()
        running = false
        let fd = listenFd
        listenFd = -1
        lock.unlock()
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    deinit {
        stop()
    }

    private func acceptLoop() {
        while true {
            lock.lock()
            let active = running
            let fd = listenFd
            lock.unlock()
            guard active, fd >= 0 else { break }

            var clientAddr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(fd, sa, &len)
                }
            }
            if cfd < 0 { continue }
            handleClient(cfd)
            close(cfd)
        }
    }

    private func handleClient(_ cfd: Int32) {
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buf = [UInt8](repeating: 0, count: 4096)
        let n = recv(cfd, &buf, buf.count, 0)
        guard n > 0 else { return }
        let reqText = String(decoding: buf.prefix(n), as: UTF8.self)
        let lines = reqText.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        let method = parts.count >= 1 ? String(parts[0]) : "GET"
        let rawPath = parts.count >= 2 ? String(parts[1]) : "/"
        let cleanPath = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if !key.isEmpty { headers[key] = val }
            }
        }
        let rangeHeader = headers["range"]

        lock.lock()
        requestCount += 1
        let hitIdx = (pathHitCounts[cleanPath] ?? 0) + 1
        pathHitCounts[cleanPath] = hitIdx
        let route = routes[cleanPath]
        let handler = rawHandler
        if let route, route.supportRange, let rangeHeader {
            lastRangeHeader = rangeHeader
        }
        lock.unlock()

        if let handler {
            let ctx = RequestContext(clientFd: cfd, method: method, path: cleanPath, headers: headers, rawRequest: reqText)
            if handler(ctx) { return }
        }

        if let route, route.supportRange {
            let total = route.body.count
            if let rangeHeader, rangeHeader.lowercased().hasPrefix("bytes=") {
                let spec = String(rangeHeader.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
                if let start = Int(bounds.first ?? ""), start >= 0, start < total {
                    let end = (bounds.count > 1 && !bounds[1].isEmpty) ? min(total - 1, Int(bounds[1]) ?? (total - 1)) : (total - 1)
                    let slice = route.body[start...end]
                    lock.lock()
                    saw206 = true
                    lock.unlock()
                    let hdr = "HTTP/1.1 206 Partial Content\r\nAccept-Ranges: bytes\r\nContent-Type: \(route.contentType)\r\nContent-Range: bytes \(start)-\(end)/\(total)\r\nContent-Length: \(slice.count)\r\nConnection: close\r\n\r\n"
                    Self.sendAll(cfd, data: Data(hdr.utf8))
                    Self.sendAll(cfd, data: Data(slice))
                    return
                }
                let hdr = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(total)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                Self.sendAll(cfd, data: Data(hdr.utf8))
                return
            }

            var noDelay: Int32 = 1
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))
            let hdr = "HTTP/1.1 200 OK\r\nAccept-Ranges: bytes\r\nContent-Type: \(route.contentType)\r\nContent-Length: \(total)\r\nConnection: close\r\n\r\n"
            Self.sendAll(cfd, data: Data(hdr.utf8))
            if hitIdx == 1 && route.firstAttemptCutBytes > 0 && route.firstAttemptCutBytes < total {
                Thread.sleep(forTimeInterval: 0.02)
                Self.sendAll(cfd, data: Data(route.body[0..<route.firstAttemptCutBytes]))
                Thread.sleep(forTimeInterval: 0.15)
                shutdown(cfd, SHUT_WR)
                return
            }
            Self.sendAll(cfd, data: route.body)
            return
        }

        let status = route?.status ?? 404
        let reason = status == 200 ? "OK" : "Not Found"
        let ct = route?.contentType ?? "text/plain"
        let body = route?.body ?? Data("not found".utf8)
        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(ct)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var resp = Data(header.utf8)
        resp.append(body)
        Self.sendAll(cfd, data: resp)
    }
}

struct VerifyRawHTTPResponse {
    let statusCode: Int
    let headers: [String: String]
    let body: Data

    var bodyString: String {
        String(data: body, encoding: .utf8) ?? ""
    }

    var jsonDict: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }
}

func verifySendRawHTTP(
    host: String = "127.0.0.1",
    port: UInt16,
    method: String,
    path: String,
    headers: [(String, String)] = [],
    body: Data? = nil,
    timeoutSec: Int = 5
) -> VerifyRawHTTPResponse? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr(host))

    let connected = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
    guard connected else { return nil }

    var reqStr = "\(method) \(path) HTTP/1.1\r\n"
    var hasHost = false
    var hasLength = false
    var hasConn = false
    for (k, v) in headers {
        let low = k.lowercased()
        if low == "host" { hasHost = true }
        if low == "content-length" { hasLength = true }
        if low == "connection" { hasConn = true }
        reqStr += "\(k): \(v)\r\n"
    }
    if !hasHost {
        reqStr += "Host: \(host):\(port)\r\n"
    }
    if let body, !hasLength {
        reqStr += "Content-Length: \(body.count)\r\n"
    }
    if !hasConn {
        reqStr += "Connection: close\r\n"
    }
    reqStr += "\r\n"

    var payload = Data(reqStr.utf8)
    if let body {
        payload.append(body)
    }

    let sendOk = payload.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return false }
        var sent = 0
        while sent < payload.count {
            let w = send(fd, base.advanced(by: sent), payload.count - sent, 0)
            if w <= 0 { return false }
            sent += w
        }
        return true
    }
    guard sendOk else { return nil }

    var received = Data()
    var buf = [UInt8](repeating: 0, count: 8192)
    while true {
        let n = recv(fd, &buf, buf.count, 0)
        if n > 0 {
            received.append(contentsOf: buf[0..<n])
        } else {
            break
        }
    }
    guard !received.isEmpty else { return nil }
    let sep = Data("\r\n\r\n".utf8)
    guard let range = received.range(of: sep) else { return nil }
    let headData = received[..<range.lowerBound]
    let bodyData = Data(received[range.upperBound...])
    let headStr = String(decoding: headData, as: UTF8.self)
    let lines = headStr.components(separatedBy: "\r\n")
    guard let statusLine = lines.first else { return nil }
    let statusParts = statusLine.split(separator: " ")
    guard statusParts.count >= 2, let code = Int(statusParts[1]) else { return nil }

    var hdrs: [String: String] = [:]
    for line in lines.dropFirst() {
        if let colon = line.firstIndex(of: ":") {
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            hdrs[k] = v
        }
    }
    return VerifyRawHTTPResponse(statusCode: code, headers: hdrs, body: bodyData)
}

// MARK: - Suite: v100_zoom Real-Metal 6-Scenario Smoke Integration

@MainActor
func runV100ZoomRealMetalSmokeCase(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_zoom", name: "real_metal_zoom_branch_smoke_6_scenarios") {
        let smoke = await runZoomBranchSmoke(
            scenarioIDs: kZoomBranchDefaultSmokeScenarioIDs,
            tempRoot: tempRoot,
            outDir: nil
        )
        let metrics: [String: Any] = [
            "requested_scenarios": kZoomBranchDefaultSmokeScenarioIDs,
            "expected_count": kZoomBranchDefaultSmokeScenarioIDs.count,
            "passed_scenarios": smoke.passed,
            "failed_severe": smoke.failedSevere,
        ]
        try E2EProbeUtil.expect(
            smoke.failedSevere == 0 && smoke.passed == kZoomBranchDefaultSmokeScenarioIDs.count,
            "Real-Metal zoom branch smoke failed: \(smoke.summary)",
            metrics: metrics
        )
        return ProbeCaseOutcome(
            passed: true,
            detail: "Real-Metal zoom branch smoke passed (\(smoke.summary))",
            metrics: metrics
        )
    }
}

@MainActor
func runV100ZoomProbeSuite(tempRoot: URL) async -> [E2ECaseResult] {
    var results = await runV100ZoomCraftSuite(tempRoot: tempRoot)
    results.append(await runV100ZoomRealMetalSmokeCase(tempRoot: tempRoot))
    return results
}
#endif
