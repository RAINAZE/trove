import Accelerate
import AppKit
import AVFoundation
import CommonCrypto
import CoreGraphics
import CoreML
import CoreVideo
import Darwin
import Foundation
import Metal
import ModelIO
import PDFKit
import QuickLookThumbnailing
import SceneKit

/// Shared CoreML, Accelerate, multimodal media decoding (ImageIO, PDFKit, AVFoundation,
/// QuickLookThumbnailing), and embedding binary persistence primitives used across
/// `SemanticCoreMLRuntime`, `SemanticSearchEngine`, `FaceDetectionAligner`,
/// `FaceRecognitionEngine`, `VisionIntelligence`, `SmartCullingEngine`, `LocalVLMHub`,
/// and `BackgroundAIQueue`.
enum AICoreMLSupport {
    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T

        init(_ value: T) {
            self.value = value
        }

        func set(_ next: T) {
            lock.withLock { value = next }
        }

        func get() -> T {
            lock.withLock { value }
        }
    }

    private static let transientLock = NSLock()
    private static var transientImages: [String: CGImage] = [:]
    private static let transientSchemePrefix = "trove-cgimage://"

    static let videoExts: Set<String> = LightboxMediaKind.videoExts
    static let pdfExts: Set<String> = ["pdf"]
    static let rawExts: Set<String> = TroveFormat.rawExts.union(["iiq", "srw", "x3f"])
    static let designExts: Set<String> = ["psd", "psb", "ai", "sketch", "svg", "eps", "fig", "xd", "indd"]
    static let model3dExts: Set<String> = LightboxMediaKind.model3dExts

    /// File extensions that should not trigger QuickLook thumbnail rendering because they
    /// carry no meaningful visual artwork (audio, archives, raw code/DB binaries).
    private static let quickLookExcludedExts: Set<String> = TroveFormat.audioExts.union([
        "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar",
        "dmg", "pkg", "iso", "app", "dylib", "so", "a", "o", "bin", "exe",
        "json", "xml", "yaml", "yml", "plist", "sqlite", "sqlite3", "db", "wal", "shm",
    ])

    static var appVersionString: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.8.0"
    }

    static func normalizedExtension(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    static func isVideoExtension(_ ext: String) -> Bool {
        videoExts.contains(normalizedExtension(ext))
    }

    static func isPDFExtension(_ ext: String) -> Bool {
        pdfExts.contains(normalizedExtension(ext))
    }

    /// Registers an in-memory `CGImage` under a scoped synthetic path so `SemanticCoreMLRuntime`
    /// can encode extracted video keyframes without disk I/O or temporary files.
    static func withTransientCGImagePath<T>(_ image: CGImage, _ body: (String) throws -> T) rethrows -> T {
        let key = transientSchemePrefix + UUID().uuidString
        transientLock.withLock {
            transientImages[key] = image
        }
        defer {
            transientLock.withLock {
                _ = transientImages.removeValue(forKey: key)
            }
        }
        return try body(key)
    }

    /// Loads a compiled `.mlmodelc`:
    /// - On Apple Silicon (`arm64`), prefers `.cpuAndNeuralEngine` to avoid contending with
    ///   Trove's 120Hz Metal GPU render queue, falling back to `.all` if a model requires GPU ops.
    /// - On Intel (`x86_64`), uses `.all` directly so CoreML can utilize discrete AMD Radeon Pro
    ///   GPUs instead of forcing 100% CPU execution (Intel Macs have no Neural Engine).
    static func loadCompiledMLModel(at url: URL) throws -> MLModel {
        #if arch(arm64)
        let aneCfg = MLModelConfiguration()
        aneCfg.computeUnits = .cpuAndNeuralEngine
        if let model = try? MLModel(contentsOf: url, configuration: aneCfg) {
            return model
        }
        #endif
        let fallbackCfg = MLModelConfiguration()
        fallbackCfg.computeUnits = .all
        return try MLModel(contentsOf: url, configuration: fallbackCfg)
    }

    /// Computes lowercase hex SHA-256 digest of a file using streaming 1 MiB chunks (constant memory).
    static func sha256Hex(ofFileAt url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var ctx = CC_SHA256_CTX()
        CC_SHA256_Init(&ctx)
        while true {
            let chunk: Data = try autoreleasepool {
                try fh.read(upToCount: 1_048_576) ?? Data()
            }
            if chunk.isEmpty { break }
            chunk.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    _ = CC_SHA256_Update(&ctx, base, CC_LONG(raw.count))
                }
            }
        }
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256_Final(&digest, &ctx)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Draws `cg` into a square `targetSize x targetSize` context while preserving aspect ratio
    /// (letterbox centered with neutral mid-gray padding so posters/UI screenshots never stretch).
    static func drawLetterboxed(
        cg: CGImage,
        into ctx: CGContext,
        targetSize: Int,
        padGray: CGFloat = 0.5
    ) {
        let s = CGFloat(targetSize)
        ctx.interpolationQuality = .high
        ctx.setFillColor(CGColor(red: padGray, green: padGray, blue: padGray, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: s, height: s))

        let srcW = max(1.0, CGFloat(cg.width))
        let srcH = max(1.0, CGFloat(cg.height))
        let scale = min(s / srcW, s / srcH)
        let drawW = srcW * scale
        let drawH = srcH * scale
        let drawX = (s - drawW) * 0.5
        let drawY = (s - drawH) * 0.5
        ctx.draw(cg, in: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))
    }

    /// Crops a `CGImage` using a top-left normalized `[0, 1]` region of interest.
    static func cropNormalizedTopLeft(_ cg: CGImage, normalizedRect: CGRect) -> CGImage? {
        let w = CGFloat(cg.width)
        let h = CGFloat(cg.height)
        guard w >= 4, h >= 4 else { return nil }
        let clampedX = max(0.0, min(1.0, normalizedRect.origin.x))
        let clampedY = max(0.0, min(1.0, normalizedRect.origin.y))
        let clampedW = max(0.02, min(1.0 - clampedX, normalizedRect.width))
        let clampedH = max(0.02, min(1.0 - clampedY, normalizedRect.height))
        let pxRect = CGRect(
            x: floor(clampedX * w),
            y: floor(clampedY * h),
            width: max(4, floor(clampedW * w)),
            height: max(4, floor(clampedH * h))
        )
        return cg.cropping(to: pxRect)
    }

    // MARK: - Multimodal Decoders (Video Keyframes, PDFKit, QuickLook)

    /// Extracts up to `maxCount` representative video keyframes (defaulting to 15% / 45% / 75%
    /// of duration for `maxCount == 3`) with a strict wall-clock timeout to prevent hangs on
    /// corrupted or unsupported codecs.
    static func extractVideoKeyframes(
        url: URL,
        maxCount: Int = 3,
        maxDimension: Int = 768,
        timeoutSeconds: TimeInterval = 4.0
    ) -> [CGImage] {
        guard maxCount > 0, maxDimension > 0,
              FileManager.default.fileExists(atPath: url.path)
        else { return [] }

        let targetCount = min(maxCount, 8)
        let targetMaxDim = max(64, maxDimension)
        let deadlineSec = max(0.3, timeoutSeconds)

        let sem = DispatchSemaphore(value: 0)
        let resultBox = LockedBox<[CGImage]>([])

        let task = Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
            var durSec: Double = 0
            if let cmDur = try? await asset.load(.duration) {
                let sec = CMTimeGetSeconds(cmDur)
                if sec.isFinite && sec > 0 {
                    durSec = sec
                }
            }
            if Task.isCancelled {
                sem.signal()
                return
            }

            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: targetMaxDim, height: targetMaxDim)

            let times: [CMTime]
            if durSec <= 0.12 {
                times = [.zero]
                gen.requestedTimeToleranceBefore = .positiveInfinity
                gen.requestedTimeToleranceAfter = .positiveInfinity
            } else {
                let fractions: [Double]
                switch targetCount {
                case 1:
                    fractions = [0.15]
                case 2:
                    fractions = [0.25, 0.75]
                case 3:
                    fractions = [0.15, 0.45, 0.75]
                default:
                    fractions = (0..<targetCount).map { i in
                        0.10 + (0.80 * Double(i) / Double(max(1, targetCount - 1)))
                    }
                }
                let tolSec = min(0.8, max(0.04, durSec * 0.08))
                let tol = CMTime(seconds: tolSec, preferredTimescale: 600)
                gen.requestedTimeToleranceBefore = tol
                gen.requestedTimeToleranceAfter = tol
                let maxT = max(0.0, durSec - 0.01)
                times = fractions.map { frac in
                    CMTime(seconds: max(0.0, min(maxT, durSec * frac)), preferredTimescale: 600)
                }
            }

            var frames: [CGImage] = []
            frames.reserveCapacity(times.count)
            await withTaskCancellationHandler {
                for t in times {
                    if Task.isCancelled { break }
                    if let res = try? await gen.image(at: t) {
                        frames.append(res.image)
                    }
                }
                if frames.isEmpty && !Task.isCancelled {
                    gen.requestedTimeToleranceBefore = .positiveInfinity
                    gen.requestedTimeToleranceAfter = .positiveInfinity
                    if let res = try? await gen.image(at: .zero) {
                        frames.append(res.image)
                    }
                }
            } onCancel: {
                gen.cancelAllCGImageGeneration()
            }

            resultBox.set(frames)
            sem.signal()
        }

        if sem.wait(timeout: .now() + deadlineSec) == .timedOut {
            task.cancel()
        }
        return resultBox.get()
    }

    /// Extracts native embedded text from the first `maxPages` pages of a PDF using `PDFKit`.
    /// Returns `nil` if the PDF cannot be opened, or `""` if the PDF has no text layer.
    static func extractPDFText(url: URL, maxPages: Int = 20) -> String? {
        guard maxPages > 0,
              FileManager.default.fileExists(atPath: url.path),
              let doc = PDFDocument(url: url)
        else { return nil }

        let count = min(doc.pageCount, maxPages)
        guard count > 0 else { return "" }

        var parts: [String] = []
        parts.reserveCapacity(count)
        for i in 0..<count {
            guard let page = doc.page(at: i),
                  let raw = page.string
            else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                parts.append(trimmed)
            }
        }
        return parts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Renders a PDF page (default page 0 / cover page) into an upright sRGB `CGImage` on a
    /// white canvas for SigLIP 2 semantic embedding or scanned-PDF Vision OCR fallback.
    static func renderPDFPage(url: URL, pageIndex: Int = 0, maxDimension: Int = 1024) -> CGImage? {
        guard pageIndex >= 0,
              maxDimension > 0,
              FileManager.default.fileExists(atPath: url.path),
              let doc = PDFDocument(url: url),
              pageIndex < doc.pageCount,
              let page = doc.page(at: pageIndex)
        else { return nil }

        var boxType: PDFDisplayBox = .cropBox
        var bounds = page.bounds(for: .cropBox)
        if bounds.width <= 1 || bounds.height <= 1 {
            boxType = .mediaBox
            bounds = page.bounds(for: .mediaBox)
        }
        guard bounds.width > 1, bounds.height > 1 else { return nil }

        let rotation = ((page.rotation % 360) + 360) % 360
        let swapsAxes = (rotation == 90 || rotation == 270)
        let orientedW = swapsAxes ? bounds.height : bounds.width
        let orientedH = swapsAxes ? bounds.width : bounds.height
        let maxSide = max(orientedW, orientedH)
        let scale = min(2.0, CGFloat(maxDimension) / maxSide)
        let outW = max(1, Int((orientedW * scale).rounded()))
        let outH = max(1, Int((orientedH * scale).rounded()))

        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .high
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))

        ctx.saveGState()
        ctx.scaleBy(x: CGFloat(outW) / orientedW, y: CGFloat(outH) / orientedH)
        ctx.concatenate(page.transform(for: boxType))
        if let cgPage = page.pageRef {
            ctx.drawPDFPage(cgPage)
        } else {
            page.draw(with: boxType, to: ctx)
        }
        ctx.restoreGState()

        return ctx.makeImage()
    }

    /// Generates a real content thumbnail (never a generic system file icon) via
    /// `QLThumbnailGenerator` for non-bitmap design/vector/3D/RAW assets lacking `_thumbnail.png`.
    static func renderQuickLookThumbnail(
        url: URL,
        maxDimension: Int = 768,
        timeoutSeconds: TimeInterval = 2.5
    ) -> CGImage? {
        guard maxDimension > 0,
              FileManager.default.fileExists(atPath: url.path)
        else { return nil }

        let req = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: maxDimension, height: maxDimension),
            scale: 1.0,
            representationTypes: [.thumbnail, .lowQualityThumbnail]
        )
        let sem = DispatchSemaphore(value: 0)
        let box = LockedBox<CGImage?>(nil)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
            if let rep, rep.type != .icon {
                box.set(rep.cgImage)
            }
            sem.signal()
        }
        if sem.wait(timeout: .now() + max(0.2, timeoutSeconds)) == .timedOut {
            QLThumbnailGenerator.shared.cancel(req)
            return nil
        }
        return box.get()
    }

    /// Selects the first locally readable path (skipping `SF_DATALESS` / `.icloud` stubs when
    /// background AI cloud-skip policy is active) so background AI never triggers an iCloud download storm.
    static func preferredLocalAssetPath(
        primary: String?,
        fallback: String?,
        skipDataless: Bool = TroveBackgroundScheduler.shouldSkipCloudOnlyAssets
    ) -> String? {
        for cand in [primary, fallback] {
            guard let path = cand, !path.isEmpty else { continue }
            if skipDataless && ICloudPlatformService.isDataless(path: path) {
                continue
            }
            return path
        }
        return nil
    }

    static func loadCGImage(path: String, maxSide: Int) -> CGImage? {
        if path.hasPrefix(transientSchemePrefix) {
            return transientLock.withLock { transientImages[path] }
        }
        if ApplePhotosURI.isApplePhotosPath(path) {
            return ApplePhotosBridge.shared.decodeCGImageForPath(
                path,
                maxPixelSize: max(256, maxSide),
                version: .edited,
                allowNetwork: false
            )
        }
        guard !path.isEmpty else { return nil }
        // Download-storm Gate 6: NEVER materialize SF_DATALESS / .icloud stubs inside AI image loaders.
        if TroveBackgroundScheduler.shouldSkipCloudOnlyAssets && ICloudPlatformService.isDataless(path: path) {
            return nil
        }
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        let clampedSide = max(256, maxSide)

        // 1. PDF: render cover page via PDFKit
        if isPDFExtension(ext) {
            if let pdfImg = renderPDFPage(url: url, pageIndex: 0, maxDimension: clampedSide) {
                return pdfImg
            }
        }

        // 2. Video: extract first representative keyframe via AVFoundation
        if isVideoExtension(ext) {
            if let frame = extractVideoKeyframes(url: url, maxCount: 1, maxDimension: clampedSide).first {
                return frame
            }
        }

        // 3. Fast path: ImageIO (bitmaps, HEIC, AVIF, TIFF, GIF, RAW, composite PSD)
        if let img = MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: maxSide) {
            return img
        }

        // 4. QuickLook fallback for PSD / AI / Sketch / SVG / 3D / RAW without `_thumbnail.png`
        if !quickLookExcludedExts.contains(ext) {
            return renderQuickLookThumbnail(url: url, maxDimension: clampedSide)
        }
        return nil
    }

    static func loadCGImageAndRGBA(path: String, maxSide: Int) -> (cgImage: CGImage, rgba: [UInt8], width: Int, height: Int)? {
        guard let res = loadCGImageAndRGBAWithMeta(path: path, maxSide: maxSide) else { return nil }
        return (res.cgImage, res.rgba, res.width, res.height)
    }

    static func loadCGImageAndRGBAWithMeta(
        path: String,
        maxSide: Int
    ) -> (cgImage: CGImage, rgba: [UInt8], width: Int, height: Int, isDegraded: Bool)? {
        guard let loaded = loadCGImageWithMeta(path: path, maxSide: maxSide),
              let rgba = rgbaPixels(loaded.cgImage) else { return nil }
        return (loaded.cgImage, rgba, loaded.cgImage.width, loaded.cgImage.height, loaded.isDegraded)
    }

    static func loadCGImageWithMeta(path: String, maxSide: Int) -> (cgImage: CGImage, isDegraded: Bool)? {
        let cg: CGImage?
        let isDegraded: Bool
        if let apLocalId = ApplePhotosURI.localIdentifier(from: path) {
            let res = ApplePhotosBridge.shared.requestCGImageSync(
                localIdentifier: apLocalId,
                maxPixelSize: max(256, maxSide),
                version: .edited,
                allowNetwork: false
            )
            cg = res.image
            isDegraded = res.isDegraded
        } else {
            cg = loadCGImage(path: path, maxSide: maxSide)
            isDegraded = false
        }
        guard let cg, cg.width > 16, cg.height > 16 else { return nil }
        return (cg, isDegraded)
    }

    static func rgbaPixels(_ cg: CGImage) -> [UInt8]? {
        let w = cg.width
        let h = cg.height

        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let ok: Bool = rgba.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w * 4,
                      space: cs,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  )
            else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? rgba : nil
    }

    static func makeBGRA32PixelBuffer(from cg: CGImage, size: Int, letterbox: Bool = true) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            size,
            size,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        ) == kCVReturnSuccess, let pixelBuffer = pb else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: base,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: bpr,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        if letterbox {
            drawLetterboxed(cg: cg, into: ctx, targetSize: size, padGray: 0.5)
        } else {
            ctx.interpolationQuality = .high
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: size, height: size))
        }
        return pixelBuffer
    }

    static func makeBGRA32PixelBuffer(rgba: [UInt8], size: Int) -> CVPixelBuffer? {
        guard rgba.count >= size * size * 4 else { return nil }
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            size,
            size,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        ) == kCVReturnSuccess, let pixelBuffer = pb else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let dst = base.assumingMemoryBound(to: UInt8.self)
        rgba.withUnsafeBufferPointer { srcBuf in
            guard let src = srcBuf.baseAddress else { return }
            for y in 0..<size {
                let rowSrc = y * size * 4
                let rowDst = y * bpr
                for x in 0..<size {
                    let s = rowSrc + x * 4
                    let d = rowDst + x * 4
                    dst[d] = src[s + 2]     // B
                    dst[d + 1] = src[s + 1] // G
                    dst[d + 2] = src[s]     // R
                    dst[d + 3] = 255        // A
                }
            }
        }
        return pixelBuffer
    }

    static func extractNormalizedVector(
        from provider: MLFeatureProvider,
        preferredKey: String,
        expectedDim: Int
    ) -> [Float]? {
        var ma = provider.featureValue(for: preferredKey)?.multiArrayValue
        if ma == nil {
            for name in provider.featureNames {
                if let cand = provider.featureValue(for: name)?.multiArrayValue,
                   cand.count >= expectedDim
                {
                    ma = cand
                    break
                }
            }
        }
        guard let arr = ma, arr.count >= expectedDim else { return nil }
        let n = expectedDim
        var vec = [Float](repeating: 0, count: n)
        switch arr.dataType {
        case .float32:
            let p = arr.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<n { vec[i] = p[i] }
        case .float16:
            #if arch(arm64)
            let p = arr.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0..<n { vec[i] = Float(p[i]) }
            #else
            for i in 0..<n { vec[i] = arr[i].floatValue }
            #endif
        case .double:
            let p = arr.dataPointer.assumingMemoryBound(to: Double.self)
            for i in 0..<n { vec[i] = Float(p[i]) }
        default:
            for i in 0..<n { vec[i] = arr[i].floatValue }
        }
        return l2Normalize(vec)
    }

    static func l2Normalize(_ v: [Float]) -> [Float] {
        guard !v.isEmpty else { return v }
        var sumSq: Float = 0
        vDSP_svesq(v, 1, &sumSq, vDSP_Length(v.count))
        let norm = sqrt(sumSq)
        guard norm > 1e-7 else { return v }
        var out = [Float](repeating: 0, count: v.count)
        var denom = norm
        vDSP_vsdiv(v, 1, &denom, &out, 1, vDSP_Length(v.count))
        return out
    }

    /// Computes the element-wise arithmetic mean of equal-length vectors and L2-normalizes the result
    /// (used to pool multi-keyframe video embeddings into a single unit-length SigLIP 2 vector).
    static func meanNormalizedVector(_ vectors: [[Float]]) -> [Float]? {
        guard let first = vectors.first, !first.isEmpty else { return nil }
        if vectors.count == 1 {
            return l2Normalize(first)
        }
        let dim = first.count
        var sum = [Float](repeating: 0, count: dim)
        var validCount = 0
        for v in vectors where v.count == dim {
            vDSP_vadd(sum, 1, v, 1, &sum, 1, vDSP_Length(dim))
            validCount += 1
        }
        guard validCount > 0 else { return nil }
        var countF = Float(validCount)
        var mean = [Float](repeating: 0, count: dim)
        vDSP_vsdiv(sum, 1, &countF, &mean, 1, vDSP_Length(dim))
        return l2Normalize(mean)
    }

    // MARK: - Embedding Matrix & Index Disk Persistence

    static func readEmbeddingMatrix(from binURL: URL, expectedFloats: Int) -> [Float]? {
        guard expectedFloats > 0,
              let binData = try? Data(contentsOf: binURL, options: .mappedIfSafe)
        else { return nil }
        let needBytes = expectedFloats * MemoryLayout<Float>.size
        guard binData.count >= needBytes else { return nil }
        var mat = [Float](repeating: 0, count: expectedFloats)
        binData.withUnsafeBytes { raw in
            guard let srcBase = raw.baseAddress else { return }
            mat.withUnsafeMutableBytes { dst in
                dst.copyBytes(from: UnsafeRawBufferPointer(start: srcBase, count: needBytes))
            }
        }
        return mat
    }

    /// Writes a float matrix atomically to disk without copying the entire matrix into a heap `Data` buffer.
    static func writeEmbeddingMatrix(_ matrix: [Float], to binURL: URL) throws {
        let dir = binURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmpURL = dir.appendingPathComponent(".\(binURL.lastPathComponent).tmp.\(UUID().uuidString)")
        let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var succeeded = false
        defer {
            close(fd)
            if !succeeded {
                try? FileManager.default.removeItem(at: tmpURL)
            }
        }

        let totalBytes = matrix.count * MemoryLayout<Float>.size
        if totalBytes > 0 {
            try matrix.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < totalBytes {
                    let chunk = min(totalBytes - written, 8 * 1024 * 1024)
                    let n = Darwin.write(fd, base.advanced(by: written), chunk)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                    written += n
                }
            }
        }
        if Darwin.rename(tmpURL.path, binURL.path) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        succeeded = true
    }

    static func writeAtomicJSON<T: Encodable>(_ meta: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(meta)
        try data.write(to: url, options: .atomic)
    }

    // MARK: - Phase 3 Multimodal Zero-New-Model Offscreen Multi-View Snapshots (3D / PBR / 360° HDRI)

    private static let offscreenSceneRenderLock = NSLock()

    /// Resolved texture map paths for a PBR material compound bundle (`CompoundKind.pbrMaterialSet`).
    struct PBRMaterialTexturePaths: Equatable, Sendable {
        let albedo: String?
        let normal: String?
        let roughness: String?
        let metallic: String?
        let ao: String?
        let height: String?

        var hasAnyMap: Bool {
            albedo != nil || normal != nil || roughness != nil || metallic != nil || ao != nil || height != nil
        }

        static func fromMembers(
            _ members: [AssetMemberRecord],
            fallbackPrimaryPath: String? = nil
        ) -> PBRMaterialTexturePaths {
            var albedo: String?
            var normal: String?
            var roughness: String?
            var metallic: String?
            var ao: String?
            var height: String?

            func assign(role: String, path: String) {
                guard !path.isEmpty else { return }
                let lowerRole = role.lowercased()
                let stem = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent.lowercased()
                let token = lowerRole + " " + stem

                if normal == nil && (lowerRole == "normal" || token.contains("_nrm") || token.contains("_nor") || token.contains("normal")) {
                    normal = path
                } else if roughness == nil && (lowerRole == "roughness" || token.contains("_rough") || token.contains("_rgh") || token.contains("roughness")) {
                    roughness = path
                } else if metallic == nil && (lowerRole == "metallic" || lowerRole == "metalness" || token.contains("_metal") || token.contains("_met") || token.contains("metallic")) {
                    metallic = path
                } else if ao == nil && (lowerRole == "ao" || lowerRole == "ambient_occlusion" || token.contains("_ao") || token.contains("occlusion")) {
                    ao = path
                } else if height == nil && (lowerRole == "height" || lowerRole == "displacement" || token.contains("_disp") || token.contains("_height") || token.contains("_bump")) {
                    height = path
                } else if albedo == nil && (lowerRole == "albedo" || lowerRole == "basecolor" || lowerRole == "diffuse" || lowerRole == "color" || lowerRole == "primary" || token.contains("albedo") || token.contains("basecolor") || token.contains("diffuse") || token.contains("_col")) {
                    albedo = path
                }
            }

            for m in members where !m.isMissing {
                if let p = m.resolvedPath, !p.isEmpty {
                    assign(role: m.role, path: p)
                }
            }
            if let primary = fallbackPrimaryPath, !primary.isEmpty {
                assign(role: "primary", path: primary)
                if albedo == nil && normal == nil && roughness == nil && metallic == nil && ao == nil && height == nil {
                    albedo = primary
                }
            }

            return PBRMaterialTexturePaths(
                albedo: albedo,
                normal: normal,
                roughness: roughness,
                metallic: metallic,
                ao: ao,
                height: height
            )
        }
    }

    /// Renders 4 canonical 384×384 studio views (front 3/4, right 3/4, back, top 45°) of a 3D model
    /// (`GLB/GLTF/USDZ/OBJ/STL/...`) off-screen under three-point lighting for SigLIP 2 mean-pooling.
    /// Strictly honors `aiIndexingAllowed` and skips dataless iCloud stubs.
    static func render3DModelMultiviewSnapshots(
        url: URL,
        size: Int = 384,
        aiIndexingAllowed: Bool = true
    ) -> [CGImage] {
        guard aiIndexingAllowed,
              size >= 64,
              !ICloudPlatformService.isDataless(path: url.path),
              FileManager.default.fileExists(atPath: url.path)
        else { return [] }

        let side = max(64, min(1024, size))
        return offscreenSceneRenderLock.withLock {
            guard let loaded = Lightbox3DSceneLoader.loadScene(from: url),
                  let device = TroveMetalCapabilities.sharedDevice
            else { return [] }

            let renderer = SCNRenderer(device: device, options: nil)
            renderer.scene = loaded.scene
            renderer.autoenablesDefaultLighting = false

            let camNode = loaded.scene.rootNode.childNode(withName: "trove_studio_camera", recursively: true)
                ?? {
                    let n = SCNNode()
                    let c = SCNCamera()
                    c.fieldOfView = 42
                    c.automaticallyAdjustsZRange = true
                    n.camera = c
                    loaded.scene.rootNode.addChildNode(n)
                    return n
                }()
            renderer.pointOfView = camNode

            let dist = max(0.25, Double(loaded.boundingRadius) * 2.75)
            // 4 canonical angles: Front 3/4, Right 3/4, Back, Top 45°
            let viewAnglesDeg: [(azimuth: Double, elevation: Double)] = [
                (35.0, 18.0),
                (125.0, 18.0),
                (180.0, 15.0),
                (20.0, 45.0),
            ]

            var images: [CGImage] = []
            images.reserveCapacity(viewAnglesDeg.count)
            let renderSize = CGSize(width: side, height: side)

            for angle in viewAnglesDeg {
                let az = angle.azimuth * .pi / 180.0
                let el = angle.elevation * .pi / 180.0
                let horiz = dist * cos(el)
                let x = horiz * sin(az)
                let y = dist * sin(el)
                let z = horiz * cos(az)
                camNode.position = SCNVector3(x, y, z)
                camNode.look(at: SCNVector3Zero)

                let nsImg = renderer.snapshot(atTime: 0, with: renderSize, antialiasingMode: .multisampling4X)
                if let cg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    images.append(cg)
                }
            }
            return images
        }
    }

    /// Renders 2 canonical 384×384 views (material sphere + tiled flat plane) of a PBR material set
    /// for single-vector SigLIP 2 semantic indexing (zero row inflation).
    static func renderPBRMaterialSnapshots(
        maps: PBRMaterialTexturePaths,
        size: Int = 384,
        aiIndexingAllowed: Bool = true
    ) -> [CGImage] {
        guard aiIndexingAllowed, maps.hasAnyMap, size >= 64 else { return [] }
        let side = max(64, min(1024, size))

        func loadMap(_ path: String?) -> CGImage? {
            guard let path, !path.isEmpty,
                  !ICloudPlatformService.isDataless(path: path),
                  FileManager.default.fileExists(atPath: path)
            else { return nil }
            return MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: 512)
        }

        let albedoCG = loadMap(maps.albedo)
        let normalCG = loadMap(maps.normal)
        let roughCG = loadMap(maps.roughness)
        let metalCG = loadMap(maps.metallic)
        let aoCG = loadMap(maps.ao)
        guard albedoCG != nil || normalCG != nil || roughCG != nil || metalCG != nil || aoCG != nil else {
            return []
        }

        return offscreenSceneRenderLock.withLock {
            guard let device = TroveMetalCapabilities.sharedDevice else { return [] }

            let scene = SCNScene()
            scene.background.contents = NSColor(red: 0.09, green: 0.095, blue: 0.11, alpha: 1.0)

            let keyLight = SCNNode()
            keyLight.light = SCNLight()
            keyLight.light?.type = .directional
            keyLight.light?.intensity = 1050
            keyLight.position = SCNVector3(2.8, 3.2, 3.0)
            keyLight.look(at: SCNVector3Zero)
            scene.rootNode.addChildNode(keyLight)

            let fillLight = SCNNode()
            fillLight.light = SCNLight()
            fillLight.light?.type = .directional
            fillLight.light?.intensity = 450
            fillLight.light?.color = NSColor(calibratedRed: 0.85, green: 0.92, blue: 1.0, alpha: 1.0)
            fillLight.position = SCNVector3(-3.0, 1.2, 2.2)
            fillLight.look(at: SCNVector3Zero)
            scene.rootNode.addChildNode(fillLight)

            let ambient = SCNNode()
            ambient.light = SCNLight()
            ambient.light?.type = .ambient
            ambient.light?.intensity = 220
            scene.rootNode.addChildNode(ambient)

            let material = SCNMaterial()
            material.lightingModel = .physicallyBased
            let tileXform = SCNMatrix4MakeScale(2.0, 2.0, 1.0)
            func bindSlot(_ prop: SCNMaterialProperty, cg: CGImage?, fallback: Any) {
                if let cg {
                    prop.contents = cg
                    prop.wrapS = .repeat
                    prop.wrapT = .repeat
                    prop.contentsTransform = tileXform
                } else {
                    prop.contents = fallback
                }
            }
            bindSlot(material.diffuse, cg: albedoCG, fallback: NSColor(white: 0.62, alpha: 1.0))
            bindSlot(material.roughness, cg: roughCG, fallback: NSNumber(value: 0.45))
            bindSlot(material.metalness, cg: metalCG, fallback: NSNumber(value: 0.05))
            if let normalCG {
                bindSlot(material.normal, cg: normalCG, fallback: NSColor.clear)
            }
            if let aoCG {
                bindSlot(material.ambientOcclusion, cg: aoCG, fallback: NSNumber(value: 1.0))
            }

            let camNode = SCNNode()
            let cam = SCNCamera()
            cam.fieldOfView = 38
            cam.automaticallyAdjustsZRange = true
            camNode.camera = cam
            camNode.position = SCNVector3(0, 0.25, 3.2)
            camNode.look(at: SCNVector3Zero)
            scene.rootNode.addChildNode(camNode)

            let renderer = SCNRenderer(device: device, options: nil)
            renderer.scene = scene
            renderer.pointOfView = camNode
            let renderSize = CGSize(width: side, height: side)
            var out: [CGImage] = []
            out.reserveCapacity(2)

            // View 1: Studio PBR Material Sphere
            let sphere = SCNSphere(radius: 1.0)
            sphere.segmentCount = 48
            sphere.materials = [material]
            let sphereNode = SCNNode(geometry: sphere)
            scene.rootNode.addChildNode(sphereNode)
            let snap1 = renderer.snapshot(atTime: 0, with: renderSize, antialiasingMode: .multisampling4X)
            if let cg1 = snap1.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                out.append(cg1)
            }
            sphereNode.removeFromParentNode()

            // View 2: Tiled Flat Material Plane (raking studio angle to reveal surface micro-relief)
            let plane = SCNPlane(width: 2.1, height: 2.1)
            plane.materials = [material]
            let planeNode = SCNNode(geometry: plane)
            planeNode.eulerAngles = SCNVector3(-0.22, 0.14, 0)
            scene.rootNode.addChildNode(planeNode)
            let snap2 = renderer.snapshot(atTime: 0, with: renderSize, antialiasingMode: .multisampling4X)
            if let cg2 = snap2.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                out.append(cg2)
            }
            return out
        }
    }

    /// Renders 2 canonical 384×384 views of a 360° equirectangular HDRI:
    ///   1. ACES Filmic tonemapped center rectilinear viewport (90° FOV)
    ///   2. Chrome + Matte Diffuse dual light-probe spheres illuminated by the HDRI
    static func renderHDRI360Snapshots(
        url: URL,
        size: Int = 384,
        aiIndexingAllowed: Bool = true
    ) -> [CGImage] {
        guard aiIndexingAllowed,
              size >= 64,
              !ICloudPlatformService.isDataless(path: url.path),
              FileManager.default.fileExists(atPath: url.path)
        else { return [] }

        let side = max(64, min(1024, size))
        guard let hdriCG = MediaImageDecoder.loadHDRCGImage(atPath: url.path, maxPixelSize: 1024)
            ?? MediaImageDecoder.loadCGImage(atPath: url.path, maxPixelSize: 1024)
        else { return [] }

        var out: [CGImage] = []
        out.reserveCapacity(2)

        // View 1: ACES Filmic tonemapped rectilinear center viewport
        if let centerView = renderACESEquirectangularViewport(from: hdriCG, size: side) {
            out.append(centerView)
        }

        // View 2: Chrome + Diffuse dual light-probe spheres under HDRI environment
        let probeView: CGImage? = offscreenSceneRenderLock.withLock {
            guard let device = TroveMetalCapabilities.sharedDevice else { return nil }
            let scene = SCNScene()
            scene.background.contents = hdriCG
            scene.lightingEnvironment.contents = hdriCG
            scene.lightingEnvironment.intensity = 1.0

            let chromeMat = SCNMaterial()
            chromeMat.lightingModel = .physicallyBased
            chromeMat.diffuse.contents = NSColor(white: 0.96, alpha: 1.0)
            chromeMat.metalness.contents = NSNumber(value: 1.0)
            chromeMat.roughness.contents = NSNumber(value: 0.04)

            let diffuseMat = SCNMaterial()
            diffuseMat.lightingModel = .physicallyBased
            diffuseMat.diffuse.contents = NSColor(white: 0.55, alpha: 1.0)
            diffuseMat.metalness.contents = NSNumber(value: 0.0)
            diffuseMat.roughness.contents = NSNumber(value: 0.92)

            let leftSphere = SCNSphere(radius: 0.62)
            leftSphere.segmentCount = 40
            leftSphere.materials = [chromeMat]
            let leftNode = SCNNode(geometry: leftSphere)
            leftNode.position = SCNVector3(-0.74, 0, 0)
            scene.rootNode.addChildNode(leftNode)

            let rightSphere = SCNSphere(radius: 0.62)
            rightSphere.segmentCount = 40
            rightSphere.materials = [diffuseMat]
            let rightNode = SCNNode(geometry: rightSphere)
            rightNode.position = SCNVector3(0.74, 0, 0)
            scene.rootNode.addChildNode(rightNode)

            let camNode = SCNNode()
            let cam = SCNCamera()
            cam.fieldOfView = 40
            cam.wantsHDR = true
            cam.automaticallyAdjustsZRange = true
            camNode.camera = cam
            camNode.position = SCNVector3(0, 0.1, 3.6)
            camNode.look(at: SCNVector3Zero)
            scene.rootNode.addChildNode(camNode)

            let renderer = SCNRenderer(device: device, options: nil)
            renderer.scene = scene
            renderer.pointOfView = camNode
            let snap = renderer.snapshot(
                atTime: 0,
                with: CGSize(width: side, height: side),
                antialiasingMode: .multisampling4X
            )
            return snap.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        if let probeView {
            out.append(probeView)
        }
        return out
    }

    /// Unified multimodal snapshot dispatcher for 3D models, PBR material sets, and 360° HDRIs.
    static func renderMultimodalSnapshots(
        url: URL,
        traits: AssetTraits,
        members: [AssetMemberRecord] = [],
        size: Int = 384,
        aiIndexingAllowed: Bool = true
    ) -> [CGImage] {
        guard aiIndexingAllowed else { return [] }
        if traits.contains(.hdri360) {
            return renderHDRI360Snapshots(url: url, size: size, aiIndexingAllowed: true)
        }
        if traits.contains(.pbrMaterial) {
            let maps = PBRMaterialTexturePaths.fromMembers(members, fallbackPrimaryPath: url.path)
            return renderPBRMaterialSnapshots(maps: maps, size: size, aiIndexingAllowed: true)
        }
        let ext = url.pathExtension.lowercased()
        if traits.contains(.scene3D) || LightboxMediaKind.isInteractiveModel3DExt(ext) {
            return render3DModelMultiviewSnapshots(url: url, size: size, aiIndexingAllowed: true)
        }
        return []
    }

    /// Encodes multi-view snapshots through the existing SigLIP 2 encoder closure and aggregates them
    /// into ONE unit-length 768d vector via `meanNormalizedVector(_:)` (zero row inflation in `VecIndex`).
    static func poolMultiviewEmbedding(
        images: [CGImage],
        aiIndexingAllowed: Bool,
        encode: (CGImage) throws -> [Float]
    ) throws -> [Float]? {
        guard aiIndexingAllowed, !images.isEmpty else { return nil }
        var vecs: [[Float]] = []
        vecs.reserveCapacity(images.count)
        var lastError: Error? = nil
        for img in images {
            do {
                let v = try encode(img)
                if !v.isEmpty {
                    vecs.append(v)
                }
            } catch {
                lastError = error
            }
        }
        if let pooled = meanNormalizedVector(vecs) {
            return pooled
        }
        if let lastError {
            throw lastError
        }
        return nil
    }

    /// Projects the center 90° rectilinear viewport of an equirectangular HDRI with ACES Filmic tone mapping.
    private static func renderACESEquirectangularViewport(from src: CGImage, size: Int) -> CGImage? {
        let srcW = max(1, min(1024, src.width))
        let srcH = max(1, min(512, src.height))
        var linearRGBA = [Float](repeating: 0, count: srcW * srcH * 4)
        let linCS = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) ?? CGColorSpaceCreateDeviceRGB()
        let floatBitmapInfo = CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue

        let drew: Bool = linearRGBA.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: srcW,
                    height: srcH,
                    bitsPerComponent: 32,
                    bytesPerRow: srcW * 16,
                    space: linCS,
                    bitmapInfo: floatBitmapInfo
                  )
            else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(src, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
            return true
        }
        guard drew else { return nil }

        @inline(__always)
        func acesFilmicByte(_ x: Float) -> UInt8 {
            let v = max(0.0, x)
            let mapped = (v * (2.51 * v + 0.03)) / max(1e-6, v * (2.43 * v + 0.59) + 0.14)
            let clamped = max(0.0, min(1.0, mapped))
            let srgb = clamped <= 0.0031308 ? (12.92 * clamped) : (1.055 * pow(clamped, 1.0 / 2.4) - 0.055)
            return UInt8(max(0, min(255, Int((srgb * 255.0).rounded()))))
        }

        var outRGBA = [UInt8](repeating: 255, count: size * size * 4)
        let invHalf = 2.0 / Float(size)
        let invTwoPi = 1.0 / (2.0 * Float.pi)
        let invPi = 1.0 / Float.pi

        for y in 0..<size {
            let ndcY = 1.0 - (Float(y) + 0.5) * invHalf // +1 (top) .. -1 (bottom)
            for x in 0..<size {
                let ndcX = (Float(x) + 0.5) * invHalf - 1.0 // -1 (left) .. +1 (right)
                // 90° FOV rectilinear ray pointing along +Z
                let len = sqrt(ndcX * ndcX + ndcY * ndcY + 1.0)
                let dx = ndcX / len
                let dy = ndcY / len
                let dz = 1.0 / len

                let u = 0.5 + atan2(dx, dz) * invTwoPi
                let v = 0.5 - asin(max(-1.0, min(1.0, dy))) * invPi
                let sx = max(0, min(srcW - 1, Int(u * Float(srcW))))
                let sy = max(0, min(srcH - 1, Int(v * Float(srcH))))
                let srcOff = (sy * srcW + sx) * 4
                let dstOff = (y * size + x) * 4
                outRGBA[dstOff] = acesFilmicByte(linearRGBA[srcOff])
                outRGBA[dstOff + 1] = acesFilmicByte(linearRGBA[srcOff + 1])
                outRGBA[dstOff + 2] = acesFilmicByte(linearRGBA[srcOff + 2])
                outRGBA[dstOff + 3] = 255
            }
        }

        let srgbCS = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return outRGBA.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: size,
                    height: size,
                    bitsPerComponent: 8,
                    bytesPerRow: size * 4,
                    space: srgbCS,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  )
            else { return nil }
            return ctx.makeImage()
        }
    }
}
