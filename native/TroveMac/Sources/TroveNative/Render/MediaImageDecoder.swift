import AppKit
import AVFoundation
import Compression
import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO
import QuickLookThumbnailing

/// Seven-way Lightbox media presentation router.
enum LightboxMediaKind: String, Equatable, Hashable, Sendable {
    case animatedImage
    case video
    case audio
    case pdf
    case font
    case model3d
    case staticImage

    static let animatedCandidateExts: Set<String> = [
        "gif", "apng", "webp", "png", "avif", "heics",
    ]

    /// True video containers (excludes TypeScript `.ts` which is sniffed via `domain == .motionVideo`,
    /// and excludes interactive vector motion `.lottie`/`.riv`/`.svga`/`.pag`).
    static let videoExts: Set<String> = AssetTaxonomy.videoContainerExts

    static let audioExts: Set<String> = AssetTaxonomy.audioExts

    static let pdfExts: Set<String> = ["pdf"]

    static let fontExts: Set<String> = [
        "ttf", "otf", "ttc", "otc", "woff", "woff2", "dfont", "eot",
    ]

    /// Native SceneKit / ModelIO 3D extensions (kept distinct from GLB/glTF for probe compatibility).
    static let model3dNativeExts: Set<String> = [
        "usdz", "usdc", "usda", "usd", "obj", "stl", "dae", "scn", "ply", "abc",
    ]

    /// glTF 2.0 binary/JSON extensions supported via Trove's pure-Swift `GlbModelLoader`.
    static let model3dGlbExts: Set<String> = [
        "glb", "gltf",
    ]

    static let model3dFallbackExts: Set<String> = [
        "glb", "gltf", "fbx", "blend", "c4d", "3mf", "vdb", "mtlx", "sbsar",
    ]

    static let model3dExts: Set<String> = model3dNativeExts.union(model3dFallbackExts)

    static func normalizedExt(_ raw: String, fallbackPath: String? = nil) -> String {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if !cleaned.isEmpty {
            return cleaned
        }
        if let fallbackPath, !fallbackPath.isEmpty {
            return URL(fileURLWithPath: fallbackPath).pathExtension.lowercased()
        }
        return ""
    }

    static func isAnimatedCandidateExt(_ ext: String) -> Bool {
        animatedCandidateExts.contains(normalizedExt(ext))
    }

    static func isNativeModel3DExt(_ ext: String) -> Bool {
        model3dNativeExts.contains(normalizedExt(ext))
    }

    static func isGlbModel3DExt(_ ext: String) -> Bool {
        model3dGlbExts.contains(normalizedExt(ext))
    }

    /// True for any 3D extension Trove renders interactively in SceneKit (ModelIO/SceneKit + GlbModelLoader).
    static func isInteractiveModel3DExt(_ ext: String) -> Bool {
        let norm = normalizedExt(ext)
        return model3dNativeExts.contains(norm) || model3dGlbExts.contains(norm)
    }

    /// Zero-I/O extension-only classification (treats animated image candidates as `.staticImage`
    /// until off-main `CGImageSourceGetCount > 1` check confirms multi-frame animation).
    static func fastClassify(ext: String, fallbackPath: String? = nil) -> LightboxMediaKind {
        let norm = normalizedExt(ext, fallbackPath: fallbackPath)
        if videoExts.contains(norm) { return .video }
        if audioExts.contains(norm) { return .audio }
        if pdfExts.contains(norm) { return .pdf }
        if fontExts.contains(norm) { return .font }
        if model3dExts.contains(norm) { return .model3d }
        return .staticImage
    }

    /// Full classification including dynamic `CGImageSourceGetCount > 1` probe for GIF/APNG/WebP/PNG/AVIF/HEICS.
    /// Call off the main thread when `filePath` is provided for animated candidates.
    static func classify(ext: String, filePath: String?) -> LightboxMediaKind {
        let norm = normalizedExt(ext, fallbackPath: filePath)
        let fast = fastClassify(ext: norm)
        if fast != .staticImage {
            return fast
        }
        if animatedCandidateExts.contains(norm),
           let filePath, !filePath.isEmpty,
           MediaImageDecoder.imageFrameCount(atPath: filePath) > 1
        {
            return .animatedImage
        }
        return .staticImage
    }

    var badgeLabel: String? {
        switch self {
        case .animatedImage: return TroveL10n.t("media.badge.animated", fallback: "动图")
        case .video: return TroveL10n.t("media.badge.video", fallback: "视频")
        case .audio: return TroveL10n.t("media.badge.audio", fallback: "音频")
        case .pdf: return "PDF"
        case .font: return TroveL10n.t("media.badge.font", fallback: "字体")
        case .model3d: return "3D"
        case .staticImage: return nil
        }
    }

    var sfSymbol: String {
        switch self {
        case .animatedImage: return "play.square.stack"
        case .video: return "film"
        case .audio: return "waveform"
        case .pdf: return "doc.richtext"
        case .font: return "textformat"
        case .model3d: return "cube.transparent"
        case .staticImage: return "photo"
        }
    }
}

/// Exact scale metrics uniting Fit-to-Viewport and true 1:1 Original Pixel modes.
struct LightboxScaleMetrics: Equatable, Sendable {
    /// Post-rotation aspect-fit display size in AppKit points inside `viewportSize`.
    let fittedPointSize: CGSize
    /// Pre-rotation base frame size in AppKit points (swapped for 90°/270° rotation).
    let unrotatedFittedPointSize: CGSize
    /// Target 1:1 display size in AppKit points (`orientedPixelSize / backingScaleFactor`).
    let oneToOnePointSize: CGSize
    /// Ratio of Fit display size to 1:1 pixel size (`< 1.0` when image is larger than viewport).
    let fitToActualRatio: CGFloat
    /// Multiplier over Fit (`zoomScale`) required to render exact 1:1 original pixels.
    let oneToOneZoomScale: CGFloat

    static let identity = LightboxScaleMetrics(
        fittedPointSize: CGSize(width: 1, height: 1),
        unrotatedFittedPointSize: CGSize(width: 1, height: 1),
        oneToOnePointSize: CGSize(width: 1, height: 1),
        fitToActualRatio: 1.0,
        oneToOneZoomScale: 1.0
    )
}

/// Location of an embedded JPEG/PNG preview inside a host container file
/// (e.g. PSD `8BIM` thumbnail resource, RAW embedded JPEG IFD, or ZIP-packaged entry inside
/// `.procreate`/`.sketch`/`.fig`/`.kra`/`.brushset`/`.cbz`/`.epub`/`.docx`/`.pptx`).
enum EmbeddedPreviewLoc: Equatable, Hashable, Sendable {
    /// Contiguous byte slice `[offset, offset + length)` inside the host asset file.
    case byteRange(offset: UInt64, length: UInt64)
    /// Named file entry inside a ZIP / ZIP64 host archive (extracted safely via `ZipEmbeddedDecoder`).
    case zipEntry(name: String)

    init?(jsonDict: [String: Any]) {
        // Support Rust serde externally tagged shapes: `{"ZipEntry": {"entry": ...}}` or `{"ByteRange": ...}`
        if let innerZip = jsonDict["ZipEntry"] as? [String: Any] {
            if let name = ((innerZip["name"] as? String)
                ?? (innerZip["entry"] as? String)
                ?? (innerZip["entry_name"] as? String)
                ?? (innerZip["entryName"] as? String)
                ?? (innerZip["path"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty
            {
                self = .zipEntry(name: name)
                return
            }
        } else if let name = (jsonDict["ZipEntry"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            self = .zipEntry(name: name)
            return
        }
        if let innerBR = jsonDict["ByteRange"] as? [String: Any] {
            if let off = (innerBR["offset"] as? NSNumber)?.uint64Value,
               let len = ((innerBR["length"] as? NSNumber) ?? (innerBR["len"] as? NSNumber))?.uint64Value,
               len > 0
            {
                self = .byteRange(offset: off, length: len)
                return
            }
        }

        let kind = ((jsonDict["kind"] as? String) ?? (jsonDict["type"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if kind == "zip_entry" || kind == "zipentry" || kind == "zip"
            || (kind.isEmpty && (jsonDict["entry_name"] != nil || jsonDict["entryName"] != nil || jsonDict["entry"] != nil))
        {
            guard let name = ((jsonDict["name"] as? String)
                ?? (jsonDict["entry_name"] as? String)
                ?? (jsonDict["entryName"] as? String)
                ?? (jsonDict["entry"] as? String)
                ?? (jsonDict["path"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty
            else { return nil }
            self = .zipEntry(name: name)
            return
        }

        guard kind == "byte_range" || kind == "byterange" || (kind.isEmpty && jsonDict["offset"] != nil) else {
            return nil
        }
        guard let off = (jsonDict["offset"] as? NSNumber)?.uint64Value,
              let len = ((jsonDict["length"] as? NSNumber) ?? (jsonDict["len"] as? NSNumber))?.uint64Value,
              len > 0
        else { return nil }
        self = .byteRange(offset: off, length: len)
    }

    init?(jsonString: String) {
        guard let data = jsonString.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        self.init(jsonDict: obj)
    }
}

/// Decoded animated image frame with validated playback duration.
struct AnimatedImageFrame: @unchecked Sendable {
    let image: NSImage
    let duration: TimeInterval
}

/// Decoded animated image sequence (GIF / APNG / WebP / AVIF / HEICS) with memory-bounded safety metadata.
struct AnimatedImageSequence: @unchecked Sendable {
    let frames: [AnimatedImageFrame]
    let totalFrameCount: Int
    let pixelSize: CGSize
    let isSubsampled: Bool
    let loopCount: Int
}

/// Streaming ring-buffer animated image decoder (GIF / APNG / WebP / AVIF / HEICS).
/// Decodes frame 0 immediately (< 15 ms) and prefetches a 3–4 frame sliding window off-main,
/// holding decoded memory strictly below `maxRingMemoryBytes` (default 12 MiB).
final class StreamingAnimatedImageDecoder: @unchecked Sendable {
    let path: String
    let frameCount: Int
    let loopCount: Int
    let pixelSize: CGSize
    let effectiveMaxPixelSize: Int
    let isSubsampled: Bool
    let ringCapacity: Int
    let durations: [TimeInterval]

    private let source: CGImageSource
    private let sourceLock = NSLock()
    private let needsDownscale: Bool
    private let thumbOpts: CFDictionary
    private let fullOpts: CFDictionary
    private let lock = NSLock()
    private let decodeQueue = DispatchQueue(label: "com.trove.native.anim.stream", qos: .userInitiated)
    private var ringBuffer: [Int: CGImage] = [:]
    private var ringOrder: [Int] = []
    private var invalidated: Bool = false

    init?(
        path: String,
        maxPixelSize: Int = 2048,
        maxRingMemoryBytes: Int = 12 * 1024 * 1024,
        ringCapacity: Int = 4
    ) {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let src = CGImageSourceCreateWithURL(url, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let count = CGImageSourceGetCount(src)
        guard count > 1 else { return nil }

        self.path = path
        self.source = src
        self.frameCount = count
        self.ringCapacity = max(2, min(6, ringCapacity))
        self.loopCount = MediaImageDecoder.animatedLoopCount(from: src)

        // Probe natural oriented size directly from the already-opened `src` (eliminates duplicate disk open).
        let natSize: CGSize = {
            if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let pw = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
               let ph = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
               pw > 0, ph > 0
            {
                let orient = MediaImageDecoder.extractOrientation(from: props)
                if orient >= 5 && orient <= 8 {
                    return CGSize(width: ph, height: pw)
                }
                return CGSize(width: pw, height: ph)
            }
            return CGSize(width: 512, height: 512)
        }()
        self.pixelSize = natSize

        let natW = max(1.0, natSize.width)
        let natH = max(1.0, natSize.height)
        let natMaxDim = max(natW, natH)

        // Ensure `ringCapacity` RGBA frames always fit inside `maxRingMemoryBytes` (default 12 MiB).
        let budgetPerFrame = max(192 * 192 * 4, maxRingMemoryBytes / self.ringCapacity)
        let allowedPixels = Double(budgetPerFrame / 4)
        let natPixels = natW * natH
        let scaleForBudget = natPixels > allowedPixels ? sqrt(allowedPixels / natPixels) : 1.0
        let targetLongEdge = min(
            Double(max(128, maxPixelSize)),
            max(192.0, floor(natMaxDim * scaleForBudget))
        )
        self.effectiveMaxPixelSize = Int(targetLongEdge)
        self.needsDownscale = targetLongEdge < natMaxDim - 1.0
        self.isSubsampled = self.needsDownscale

        self.thumbOpts = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: self.effectiveMaxPixelSize,
        ] as CFDictionary

        self.fullOpts = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
        ] as CFDictionary

        // Extract durations lazily for huge animations? Reading frame property dict is lightweight
        // metadata-only; cap initial probe at 2000 frames and fill remainder lazily if needed.
        var durs: [TimeInterval] = []
        durs.reserveCapacity(count)
        let probeCap = min(count, 2000)
        for i in 0..<probeCap {
            durs.append(MediaImageDecoder.animatedFrameDuration(from: src, at: i))
        }
        if probeCap < count {
            let fallbackDur = durs.last ?? 0.04
            for _ in probeCap..<count {
                durs.append(fallbackDur)
            }
        }
        self.durations = durs

        // Decode frame 0 synchronously for instant (<15ms) first-frame presentation, then warm next frames.
        if let first = decodeFrameRaw(at: 0) {
            storeInRing(frame: first, index: 0)
        }
        prefetch(around: 0)
    }

    deinit {
        invalidate()
    }

    func invalidate() {
        lock.lock()
        invalidated = true
        ringBuffer.removeAll()
        ringOrder.removeAll()
        lock.unlock()
    }

    func frameDuration(at index: Int) -> TimeInterval {
        guard frameCount > 0 else { return 0.10 }
        let idx = ((index % frameCount) + frameCount) % frameCount
        return durations[idx]
    }

    func cgImage(at index: Int) -> CGImage? {
        guard frameCount > 0 else { return nil }
        let idx = ((index % frameCount) + frameCount) % frameCount

        lock.lock()
        if invalidated {
            lock.unlock()
            return nil
        }
        if let cached = ringBuffer[idx] {
            lock.unlock()
            prefetch(around: idx)
            return cached
        }
        lock.unlock()

        // Cache miss (e.g. fast scrubbing): decode synchronously and refill prefetch window.
        guard let decoded = decodeFrameRaw(at: idx) else { return nil }
        storeInRing(frame: decoded, index: idx)
        prefetch(around: idx)
        return decoded
    }

    func nsImage(at index: Int) -> NSImage? {
        guard let cg = cgImage(at: index) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    func prefetch(around index: Int) {
        guard frameCount > 1 else { return }
        let aheadCount = max(1, ringCapacity - 1)
        var targets: [Int] = []
        targets.reserveCapacity(aheadCount)
        lock.lock()
        if invalidated {
            lock.unlock()
            return
        }
        for offset in 1...aheadCount {
            let nextIdx = (index + offset) % frameCount
            if ringBuffer[nextIdx] == nil {
                targets.append(nextIdx)
            }
        }
        lock.unlock()
        guard !targets.isEmpty else { return }

        decodeQueue.async { [weak self] in
            guard let self else { return }
            for target in targets {
                self.lock.lock()
                let stop = self.invalidated || self.ringBuffer[target] != nil
                self.lock.unlock()
                if stop { continue }
                if let img = self.decodeFrameRaw(at: target) {
                    self.storeInRing(frame: img, index: target)
                }
            }
        }
    }

    private func decodeFrameRaw(at index: Int) -> CGImage? {
        sourceLock.lock()
        defer { sourceLock.unlock() }
        if needsDownscale {
            return CGImageSourceCreateThumbnailAtIndex(source, index, thumbOpts)
                ?? CGImageSourceCreateImageAtIndex(source, index, fullOpts)
        }
        guard let raw = CGImageSourceCreateImageAtIndex(source, index, fullOpts) else {
            return nil
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let orient = MediaImageDecoder.extractOrientation(from: props)
        return MediaImageDecoder.applyEXIFOrientation(raw, orientation: orient)
    }

    private func storeInRing(frame: CGImage, index: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated else { return }
        ringBuffer[index] = frame
        if let pos = ringOrder.firstIndex(of: index) {
            ringOrder.remove(at: pos)
        }
        ringOrder.append(index)
        while ringOrder.count > ringCapacity {
            let victim = ringOrder.removeFirst()
            ringBuffer.removeValue(forKey: victim)
        }
    }
}

/// Unified ImageIO / CoreImage / CoreText / QuickLook / AVFoundation decoder shared across Render, Views, and AI.
enum MediaImageDecoder {
    /// Complete camera RAW extensions supported for fast embedded JPEG wall previews & 16-bit CIRAWFilter decode.
    static let rawExts: Set<String> = [
        "raw", "cr2", "cr3", "nef", "arw", "dng", "orf", "rw2", "raf", "pef",
        "iiq", "3fr", "srw", "gpr", "x3f",
    ]

    /// High-dynamic-range native container extensions.
    static let hdrNativeExts: Set<String> = [
        "exr", "hdr", "jxl",
    ]

    private static let sharedCIContext: CIContext = {
        let opts: [CIContextOption: Any] = [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? CGColorSpaceCreateDeviceRGB(),
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
            .useSoftwareRenderer: false,
        ]
        return CIContext(options: opts)
    }()

    private static let svgRasterLock = NSLock()

    static func isRAWExt(_ ext: String) -> Bool {
        let norm = ext.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return rawExts.contains(norm)
    }

    static func imageFrameCount(atPath path: String) -> Int {
        if ApplePhotosURI.isApplePhotosPath(path) {
            return 1
        }
        guard !ICloudPlatformService.isDataless(path: path) else { return 0 }
        let url = URL(fileURLWithPath: path) as CFURL
        guard let src = CGImageSourceCreateWithURL(url, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return 0
        }
        return CGImageSourceGetCount(src)
    }

    static func probeOrientedPixelSize(atPath path: String) -> CGSize? {
        if ApplePhotosURI.isApplePhotosPath(path) {
            return ApplePhotosBridge.shared.probePixelSize(forPath: path)
        }
        guard !ICloudPlatformService.isDataless(path: path) else { return nil }
        if URL(fileURLWithPath: path).pathExtension.lowercased() == "qoi",
           let qoiSize = probeQOIPixelSize(atPath: path)
        {
            return qoiSize
        }
        let url = URL(fileURLWithPath: path) as CFURL
        guard let src = CGImageSourceCreateWithURL(url, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        else { return nil }
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        guard w > 0, h > 0 else { return nil }
        let orient = extractOrientation(from: props)
        if (5...8).contains(orient) {
            return CGSize(width: h, height: w)
        }
        return CGSize(width: w, height: h)
    }

    // MARK: - Pure-Swift Zero-Dependency QOI ("Quite OK Image") Decoder

    private static func probeQOIPixelSize(atPath path: String) -> CGSize? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        guard let hdr = try? fh.read(upToCount: 14), hdr.count >= 14,
              hdr[0] == 0x71, hdr[1] == 0x6F, hdr[2] == 0x69, hdr[3] == 0x66 // "qoif"
        else { return nil }
        let w = (UInt32(hdr[4]) << 24) | (UInt32(hdr[5]) << 16) | (UInt32(hdr[6]) << 8) | UInt32(hdr[7])
        let h = (UInt32(hdr[8]) << 24) | (UInt32(hdr[9]) << 16) | (UInt32(hdr[10]) << 8) | UInt32(hdr[11])
        guard w > 0, h > 0, w <= 32_768, h <= 32_768 else { return nil }
        return CGSize(width: CGFloat(w), height: CGFloat(h))
    }

    static func decodeQOICGImage(at url: URL, maxPixelSize: Int = 0) -> CGImage? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count >= 22,
              data[0] == 0x71, data[1] == 0x6F, data[2] == 0x69, data[3] == 0x66
        else { return nil }
        let w = Int((UInt32(data[4]) << 24) | (UInt32(data[5]) << 16) | (UInt32(data[6]) << 8) | UInt32(data[7]))
        let h = Int((UInt32(data[8]) << 24) | (UInt32(data[9]) << 16) | (UInt32(data[10]) << 8) | UInt32(data[11]))
        let channels = data[12]
        let colorspace = data[13]
        guard w > 0, h > 0, w <= 16_384, h <= 16_384,
              (channels == 3 || channels == 4),
              colorspace <= 1
        else { return nil }
        let (pixelCount, overflow) = w.multipliedReportingOverflow(by: h)
        guard !overflow, pixelCount <= 67_108_864 else { return nil } // <= 64 MP safety cap

        var out = [UInt8](repeating: 0, count: pixelCount * 4)
        var index = [UInt32](repeating: 0, count: 64)
        var r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0, a: UInt8 = 255
        var run = 0
        var p = 14
        let chunksEnd = data.count - 8

        data.withUnsafeBytes { rawBuf in
            guard let src = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            out.withUnsafeMutableBufferPointer { dst in
                guard let outPtr = dst.baseAddress else { return }
                for px in 0..<pixelCount {
                    if run > 0 {
                        run -= 1
                    } else if p < chunksEnd {
                        let b1 = src[p]
                        p += 1
                        if b1 == 0xFE { // QOI_OP_RGB
                            if p + 3 <= chunksEnd {
                                r = src[p]; g = src[p + 1]; b = src[p + 2]
                                p += 3
                            }
                        } else if b1 == 0xFF { // QOI_OP_RGBA
                            if p + 4 <= chunksEnd {
                                r = src[p]; g = src[p + 1]; b = src[p + 2]; a = src[p + 3]
                                p += 4
                            }
                        } else {
                            switch b1 & 0xC0 {
                            case 0x00: // QOI_OP_INDEX
                                let c = index[Int(b1)]
                                r = UInt8((c >> 24) & 0xFF)
                                g = UInt8((c >> 16) & 0xFF)
                                b = UInt8((c >> 8) & 0xFF)
                                a = UInt8(c & 0xFF)
                            case 0x40: // QOI_OP_DIFF
                                r = r &+ ((b1 >> 4) & 0x03) &- 2
                                g = g &+ ((b1 >> 2) & 0x03) &- 2
                                b = b &+ (b1 & 0x03) &- 2
                            case 0x80: // QOI_OP_LUMA
                                if p < chunksEnd {
                                    let b2 = src[p]
                                    p += 1
                                    let vg = Int(b1 & 0x3F) - 32
                                    r = UInt8(truncatingIfNeeded: Int(r) + vg - 8 + Int((b2 >> 4) & 0x0F))
                                    g = UInt8(truncatingIfNeeded: Int(g) + vg)
                                    b = UInt8(truncatingIfNeeded: Int(b) + vg - 8 + Int(b2 & 0x0F))
                                }
                            default: // 0xC0 QOI_OP_RUN
                                run = Int(b1 & 0x3F)
                            }
                        }
                        let hash = (Int(r) * 3 + Int(g) * 5 + Int(b) * 7 + Int(a) * 11) & 63
                        index[hash] = (UInt32(r) << 24) | (UInt32(g) << 16) | (UInt32(b) << 8) | UInt32(a)
                    }
                    let o = px * 4
                    outPtr[o] = r
                    outPtr[o + 1] = g
                    outPtr[o + 2] = b
                    outPtr[o + 3] = a
                }
            }
        }

        let cs = (colorspace == 1 ? CGColorSpace(name: CGColorSpace.linearSRGB) : CGColorSpace(name: CGColorSpace.sRGB))
            ?? CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(out) as CFData),
              let fullCG = CGImage(
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: w * 4,
                  space: cs,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              )
        else { return nil }

        if maxPixelSize > 0, max(w, h) > maxPixelSize {
            let scale = Double(maxPixelSize) / Double(max(w, h))
            let tw = max(1, Int((Double(w) * scale).rounded()))
            let th = max(1, Int((Double(h) * scale).rounded()))
            if let ctx = CGContext(
                data: nil,
                width: tw,
                height: th,
                bitsPerComponent: 8,
                bytesPerRow: tw * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) {
                ctx.interpolationQuality = .high
                ctx.draw(fullCG, in: CGRect(x: 0, y: 0, width: tw, height: th))
                return ctx.makeImage() ?? fullCG
            }
        }
        return fullCG
    }

    static func pixelSize(of image: NSImage) -> CGSize {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
           cg.width > 0, cg.height > 0
        {
            return CGSize(width: cg.width, height: cg.height)
        }
        for rep in image.representations {
            if rep.pixelsWide > 0 && rep.pixelsHigh > 0 {
                return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
            }
        }
        return image.size
    }

    /// Computes exact Fit vs 1:1 original-pixel zoom scale metrics (single source of truth
    /// shared by `LightboxOverlayView`, `MetalMediaStageView`, and `LightboxMediaProbe`).
    static func computeLightboxScaleMetrics(
        imagePixelSize: CGSize,
        viewportSize: CGSize,
        backingScaleFactor: CGFloat,
        rotationDegrees: Double = 0
    ) -> LightboxScaleMetrics {
        guard imagePixelSize.width > 0, imagePixelSize.height > 0,
              viewportSize.width > 0, viewportSize.height > 0
        else {
            return .identity
        }
        let scale = max(1.0, backingScaleFactor)
        let quarterTurns = abs(Int((rotationDegrees / 90.0).rounded())) % 2
        let effPxW = quarterTurns == 1 ? imagePixelSize.height : imagePixelSize.width
        let effPxH = quarterTurns == 1 ? imagePixelSize.width : imagePixelSize.height

        let oneToOnePt = CGSize(width: effPxW / scale, height: effPxH / scale)
        let fitFactor = min(viewportSize.width / effPxW, viewportSize.height / effPxH)
        let fittedPt = CGSize(width: max(1, effPxW * fitFactor), height: max(1, effPxH * fitFactor))
        let unrotatedFitPt = quarterTurns == 1
            ? CGSize(width: fittedPt.height, height: fittedPt.width)
            : fittedPt

        let fitToActual = oneToOnePt.width > 0 ? (fittedPt.width / oneToOnePt.width) : 1.0
        let oneToOneZoom = fittedPt.width > 0 ? (oneToOnePt.width / fittedPt.width) : 1.0

        return LightboxScaleMetrics(
            fittedPointSize: fittedPt,
            unrotatedFittedPointSize: unrotatedFitPt,
            oneToOnePointSize: oneToOnePt,
            fitToActualRatio: fitToActual,
            oneToOneZoomScale: oneToOneZoom
        )
    }

    static func extractOrientation(from props: [CFString: Any]?) -> Int {
        guard let props else { return 1 }
        if let n = props[kCGImagePropertyOrientation] as? NSNumber {
            return n.intValue
        }
        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let n = tiff[kCGImagePropertyTIFFOrientation] as? NSNumber
        {
            return n.intValue
        }
        return 1
    }

    /// Applies EXIF orientation (1...8) to a full-resolution `CGImage` without size truncation,
    /// preserving 16-bit half-float / 16-bit integer depth and wide/extended color spaces (Display P3 / HDR).
    /// Orientation 1 is zero-copy.
    static func applyEXIFOrientation(_ image: CGImage, orientation: Int) -> CGImage {
        guard (2...8).contains(orientation) else { return image }
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let swaps = (5...8).contains(orientation)
        let outW = swaps ? image.height : image.width
        let outH = swaps ? image.width : image.height
        guard outW > 0, outH > 0 else { return image }

        let isFloat = image.bitmapInfo.contains(.floatComponents)
        let isDeep = image.bitsPerComponent > 8 || isFloat
        let isExtendedCS = image.colorSpace.map {
            CGColorSpaceUsesExtendedRange($0) || CGColorSpaceUsesITUR_2100TF($0)
        } ?? false

        let alphaInfo: CGImageAlphaInfo = {
            switch image.alphaInfo {
            case .none, .noneSkipFirst, .noneSkipLast:
                return (isDeep || isExtendedCS) ? .premultipliedLast : .noneSkipLast
            default:
                return .premultipliedLast
            }
        }()

        let targetCS: CGColorSpace
        let targetBPC: Int
        let targetBitmapInfo: UInt32

        if isFloat || isExtendedCS {
            targetCS = (image.colorSpace?.model == .rgb ? image.colorSpace : nil)
                ?? CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
                ?? CGColorSpaceCreateDeviceRGB()
            targetBPC = 16
            targetBitmapInfo = CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder16Little.rawValue
                | CGImageAlphaInfo.premultipliedLast.rawValue
        } else if isDeep {
            targetCS = (image.colorSpace?.model == .rgb ? image.colorSpace : nil) ?? RenderColorSpace.displayP3
            targetBPC = 16
            targetBitmapInfo = CGBitmapInfo.byteOrder16Little.rawValue | alphaInfo.rawValue
        } else {
            targetCS = (image.colorSpace?.model == .rgb ? image.colorSpace : nil) ?? RenderColorSpace.displayP3
            targetBPC = 8
            targetBitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | alphaInfo.rawValue
        }

        let ctx: CGContext? = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: targetBPC,
            bytesPerRow: 0,
            space: targetCS,
            bitmapInfo: targetBitmapInfo
        ) ?? CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: RenderColorSpace.displayP3,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        )

        guard let ctx else { return image }

        switch orientation {
        case 2: // Flip Horizontal
            ctx.translateBy(x: w, y: 0)
            ctx.scaleBy(x: -1, y: 1)
        case 3: // Rotate 180°
            ctx.translateBy(x: w, y: h)
            ctx.rotate(by: .pi)
        case 4: // Flip Vertical
            ctx.translateBy(x: 0, y: h)
            ctx.scaleBy(x: 1, y: -1)
        case 5: // Transpose
            ctx.translateBy(x: h, y: w)
            ctx.rotate(by: -.pi / 2)
            ctx.scaleBy(x: 1, y: -1)
        case 6: // Rotate 90° CW
            ctx.translateBy(x: 0, y: w)
            ctx.rotate(by: -.pi / 2)
        case 7: // Transverse
            ctx.rotate(by: .pi / 2)
            ctx.scaleBy(x: 1, y: -1)
        case 8: // Rotate 90° CCW
            ctx.translateBy(x: h, y: 0)
            ctx.rotate(by: .pi / 2)
        default:
            break
        }

        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    // MARK: - HDR / Gain Map & 16-bit Linear RAW Decoding

    /// Lightweight metadata-only probe detecting HDR Gain Maps (Apple/ISO/UltraHDR HEIC/JPG/AVIF),
    /// PQ/HLG/extended color profiles, or native HDR formats (`.exr`, `.hdr`, `.jxl`).
    static func isHDRImage(atPath path: String) -> Bool {
        if ApplePhotosURI.isApplePhotosPath(path) {
            return false
        }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if hdrNativeExts.contains(ext) {
            return true
        }
        let url = URL(fileURLWithPath: path) as CFURL
        guard let src = CGImageSourceCreateWithURL(url, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return false
        }
        if CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil {
            return true
        }
        // ISO 21496-1 Gain Map (macOS 15+ UltraHDR JPEG / AVIF / HEIC)
        if CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, "kCGImageAuxiliaryDataTypeISOGainMap" as CFString) != nil {
            return true
        }
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return false
        }
        if let headroom = (props["Headroom" as CFString] as? NSNumber)?.doubleValue, headroom > 1.05 {
            return true
        }
        if let profileName = props[kCGImagePropertyProfileName] as? String {
            let up = profileName.uppercased()
            if up.contains("PQ") || up.contains("HLG") || up.contains("2100") || up.contains("EXTENDED") || up.contains("HDR") {
                return true
            }
        }
        if let isFloat = (props[kCGImagePropertyIsFloat] as? NSNumber)?.boolValue, isFloat {
            return true
        }
        let depth = (props[kCGImagePropertyDepth] as? NSNumber)?.intValue ?? 8
        if depth >= 10 && (ext == "avif" || ext == "heic" || ext == "heif" || ext == "jxl") {
            if let namedCS = props[kCGImagePropertyNamedColorSpace] as? String {
                let up = namedCS.uppercased()
                if up.contains("PQ") || up.contains("HLG") || up.contains("2100") || up.contains("EXTENDED") {
                    return true
                }
            }
        }
        return false
    }

    /// Decodes an HDR image thumbnail applying Apple/ISO Gain Map into extended HDR pixel data.
    static func loadHDRCGImage(atPath path: String, maxPixelSize: Int) -> CGImage? {
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else {
            return nil
        }
        if maxPixelSize > 0 {
            var thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            if #available(macOS 14.0, *) {
                thumbOpts[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToHDR
            }
            if isRAWExt(ext) {
                thumbOpts[kCGImageSourceCreateThumbnailFromImageIfAbsent] = true
            } else {
                thumbOpts[kCGImageSourceCreateThumbnailFromImageAlways] = true
            }
            if let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) {
                return thumb
            }
        }
        return decodeFullResolutionHDRCGImage(atPath: path)
    }

    /// Decodes true full-resolution oriented HDR `CGImage` applying Gain Map / PQ / HLG to extended range.
    static func decodeFullResolutionHDRCGImage(atPath path: String) -> CGImage? {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let src = CGImageSourceCreateWithURL(url, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        var imgOpts: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        if #available(macOS 14.0, *) {
            imgOpts[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToHDR
        }
        guard let rawCG = CGImageSourceCreateImageAtIndex(src, 0, imgOpts as CFDictionary) else {
            return nil
        }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let orient = extractOrientation(from: props)
        return applyEXIFOrientation(rawCG, orientation: orient)
    }

    /// Full linear 16-bit half-float RAW demosaic via Apple `CIRAWFilter` into Extended Linear Display P3.
    /// Intended for Lightbox/Stage explicit full-RAW inspection mode (wall thumbnails use the fast embedded JPEG path).
    static func decodeRAWLinear16Bit(
        atPath path: String,
        exposureEV: Float = 0.0,
        boostAmount: Float = 1.0,
        draftMode: Bool = false
    ) -> CGImage? {
        let url = URL(fileURLWithPath: path)
        guard let filter = CIRAWFilter(imageURL: url) else {
            return decodeFullResolutionCGImage(atPath: path)
        }
        filter.exposure = exposureEV
        filter.boostAmount = max(0.0, min(1.0, boostAmount))
        filter.isDraftModeEnabled = draftMode
        filter.extendedDynamicRangeAmount = 1.0
        guard let ciImage = filter.outputImage, !ciImage.extent.isEmpty else {
            return decodeFullResolutionCGImage(atPath: path)
        }
        let targetCS = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? RenderColorSpace.displayP3
        return sharedCIContext.createCGImage(
            ciImage,
            from: ciImage.extent,
            format: .RGBAh,
            colorSpace: targetCS,
            deferred: false
        )
    }

    /// Decodes true full-resolution oriented `CGImage` with NO 4096px truncation.
    static func decodeFullResolutionCGImage(atPath path: String) -> CGImage? {
        if ApplePhotosURI.isApplePhotosPath(path) {
            return ApplePhotosBridge.shared.decodeCGImageForPath(
                path,
                maxPixelSize: 0,
                version: .edited,
                allowNetwork: false
            )
        }
        if URL(fileURLWithPath: path).pathExtension.lowercased() == "qoi" {
            return decodeQOICGImage(at: URL(fileURLWithPath: path), maxPixelSize: 0)
        }
        let url = URL(fileURLWithPath: path) as CFURL
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url, srcOpts as CFDictionary) else {
            return nil
        }
        let imgOpts: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let rawCG = CGImageSourceCreateImageAtIndex(src, 0, imgOpts as CFDictionary) else {
            return nil
        }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let orient = extractOrientation(from: props)
        return applyEXIFOrientation(rawCG, orientation: orient)
    }

    /// Decodes true full-resolution oriented `NSImage` (unbounded pixel size for 1:1 inspection).
    static func decodeFullResolutionNSImage(path: String) -> NSImage? {
        if let cg = decodeFullResolutionCGImage(atPath: path) {
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        return NSImage(contentsOfFile: path)
    }

    // MARK: - Animated Image Timing & Decoding (GIF / APNG / WebP / AVIF / HEICS)

    /// Extracts validated per-frame playback delay in seconds from ImageIO frame properties.
    static func animatedFrameDuration(from src: CGImageSource, at index: Int) -> TimeInterval {
        let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any]
        var delay: Double?

        if let gif = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
            if let unclamped = (gif[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber)?.doubleValue, unclamped > 0 {
                delay = unclamped
            } else if let clamped = (gif[kCGImagePropertyGIFDelayTime] as? NSNumber)?.doubleValue, clamped > 0 {
                delay = clamped
            }
        }
        if delay == nil, let png = props?[kCGImagePropertyPNGDictionary] as? [CFString: Any] {
            if let unclamped = (png[kCGImagePropertyAPNGUnclampedDelayTime] as? NSNumber)?.doubleValue, unclamped > 0 {
                delay = unclamped
            } else if let clamped = (png[kCGImagePropertyAPNGDelayTime] as? NSNumber)?.doubleValue, clamped > 0 {
                delay = clamped
            }
        }
        if delay == nil, let webp = props?[kCGImagePropertyWebPDictionary] as? [CFString: Any] {
            if let unclamped = (webp[kCGImagePropertyWebPUnclampedDelayTime] as? NSNumber)?.doubleValue, unclamped > 0 {
                delay = unclamped
            } else if let clamped = (webp[kCGImagePropertyWebPDelayTime] as? NSNumber)?.doubleValue, clamped > 0 {
                delay = clamped
            }
        }
        if delay == nil, let heics = props?[kCGImagePropertyHEICSDictionary] as? [CFString: Any] {
            if let unclamped = (heics[kCGImagePropertyHEICSUnclampedDelayTime] as? NSNumber)?.doubleValue, unclamped > 0 {
                delay = unclamped
            } else if let clamped = (heics[kCGImagePropertyHEICSDelayTime] as? NSNumber)?.doubleValue, clamped > 0 {
                delay = clamped
            }
        }
        // AVIF / future animated containers: inspect `{AVIF}` or any nested timing dictionary for standard delay keys.
        if delay == nil, let dict = props {
            if let avif = dict["{AVIF}" as CFString] as? [String: Any] {
                if let unclamped = (avif["UnclampedDelayTime"] as? NSNumber)?.doubleValue, unclamped > 0 {
                    delay = unclamped
                } else if let clamped = (avif["DelayTime"] as? NSNumber)?.doubleValue, clamped > 0 {
                    delay = clamped
                }
            }
            if delay == nil {
                for (_, val) in dict {
                    if let sub = val as? [String: Any] {
                        if let unclamped = (sub["UnclampedDelayTime"] as? NSNumber)?.doubleValue, unclamped > 0 {
                            delay = unclamped
                            break
                        }
                        if let clamped = (sub["DelayTime"] as? NSNumber)?.doubleValue, clamped > 0 {
                            delay = clamped
                            break
                        }
                    }
                }
            }
        }

        // Guard against 0ms / ultra-short delays that cause runaway CPU spin.
        guard let d = delay, d.isFinite, d >= 0.015 else {
            return 0.10
        }
        return min(10.0, d)
    }

    static func animatedLoopCount(from src: CGImageSource) -> Int {
        let containerProps = CGImageSourceCopyProperties(src, nil) as? [CFString: Any]
        if let gifProps = containerProps?[kCGImagePropertyGIFDictionary] as? [CFString: Any],
           let lc = (gifProps[kCGImagePropertyGIFLoopCount] as? NSNumber)?.intValue
        {
            return lc
        }
        if let pngProps = containerProps?[kCGImagePropertyPNGDictionary] as? [CFString: Any],
           let lc = (pngProps[kCGImagePropertyAPNGLoopCount] as? NSNumber)?.intValue
        {
            return lc
        }
        if let webpProps = containerProps?[kCGImagePropertyWebPDictionary] as? [CFString: Any],
           let lc = (webpProps[kCGImagePropertyWebPLoopCount] as? NSNumber)?.intValue
        {
            return lc
        }
        if let heicsProps = containerProps?[kCGImagePropertyHEICSDictionary] as? [CFString: Any],
           let lc = (heicsProps[kCGImagePropertyHEICSLoopCount] as? NSNumber)?.intValue
        {
            return lc
        }
        if let avifProps = containerProps?["{AVIF}" as CFString] as? [String: Any],
           let lc = (avifProps["LoopCount"] as? NSNumber)?.intValue
        {
            return lc
        }
        return 0
    }

    /// Decodes multi-frame GIF/APNG/WebP/AVIF/HEICS off-main with a bounded memory budget to prevent OOM
    /// on very large or high-frame-count animations. Retained for compatibility with batch consumers & probes;
    /// interactive playback prefers `StreamingAnimatedImageDecoder`.
    static func decodeAnimatedImage(
        atPath path: String,
        maxTotalMemoryBytes: Int = 96 * 1024 * 1024,
        maxPixelSize: Int = 2048,
        maxFrames: Int = 360
    ) -> AnimatedImageSequence? {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let src = CGImageSourceCreateWithURL(url, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let totalCount = CGImageSourceGetCount(src)
        guard totalCount > 1 else { return nil }

        let naturalSize = probeOrientedPixelSize(atPath: path) ?? CGSize(width: 512, height: 512)
        let natW = max(1.0, naturalSize.width)
        let natH = max(1.0, naturalSize.height)
        let natMaxDim = max(natW, natH)

        let loopCount = animatedLoopCount(from: src)

        let strideStep = max(1, Int(ceil(Double(totalCount) / Double(max(1, maxFrames)))))
        let sampledIndices = Array(Swift.stride(from: 0, to: totalCount, by: strideStep))
        let isSubsampled = strideStep > 1

        // Compute safe per-frame pixel cap so decoded RGBA frames stay inside `maxTotalMemoryBytes`.
        let budgetPerFrame = max(256 * 256 * 4, maxTotalMemoryBytes / max(1, sampledIndices.count))
        let pixelsAllowed = Double(budgetPerFrame / 4)
        let naturalPixels = natW * natH
        let scaleForBudget = naturalPixels > pixelsAllowed ? sqrt(pixelsAllowed / naturalPixels) : 1.0
        let targetLongEdge = min(
            Double(maxPixelSize),
            max(256.0, floor(natMaxDim * scaleForBudget))
        )
        let needsDownscale = targetLongEdge < natMaxDim - 1.0

        var frames: [AnimatedImageFrame] = []
        frames.reserveCapacity(sampledIndices.count)
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(targetLongEdge),
        ]
        let fullOpts: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
        ]

        for idx in sampledIndices {
            var duration: TimeInterval = 0
            let groupEnd = min(totalCount, idx + strideStep)
            for j in idx..<groupEnd {
                duration += animatedFrameDuration(from: src, at: j)
            }
            duration = max(0.015, min(10.0, duration))

            let cgImage: CGImage?
            if needsDownscale {
                cgImage = CGImageSourceCreateThumbnailAtIndex(src, idx, thumbOpts as CFDictionary)
                    ?? CGImageSourceCreateImageAtIndex(src, idx, fullOpts as CFDictionary)
            } else if let raw = CGImageSourceCreateImageAtIndex(src, idx, fullOpts as CFDictionary) {
                let fProps = CGImageSourceCopyPropertiesAtIndex(src, idx, nil) as? [CFString: Any]
                cgImage = applyEXIFOrientation(raw, orientation: extractOrientation(from: fProps))
            } else {
                cgImage = nil
            }

            if let cg = cgImage {
                let nsImg = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                frames.append(AnimatedImageFrame(image: nsImg, duration: duration))
            }
        }

        guard !frames.isEmpty else { return nil }
        return AnimatedImageSequence(
            frames: frames,
            totalFrameCount: totalCount,
            pixelSize: naturalSize,
            isSubsampled: isSubsampled || needsDownscale,
            loopCount: loopCount
        )
    }

    // MARK: - Fast Thumbnail / RAW Embedded Preview Loading

    static func loadCGImage(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard !ICloudPlatformService.isDataless(path: url.path) else { return nil }
        let ext = url.pathExtension.lowercased()
        if ext == "qoi" {
            return decodeQOICGImage(at: url, maxPixelSize: maxPixelSize)
        }
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else {
            return nil
        }
        let isRaw = isRAWExt(ext)

        if maxPixelSize > 0 {
            if isRaw {
                // Fast path (10–30× speedup): extract embedded camera JPEG preview without full Bayer demosaic.
                // Require at least 70% of requested bucket size so tiny 160x120/320px EXIF thumbs never lock
                // L2 512/1024/2048px wall cards at blurry resolution via `nativeMaxReachedByItemId`.
                let fastRawOpts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                ]
                let minRawAcceptable = max(240, (maxPixelSize * 70) / 100)
                if let embedded = CGImageSourceCreateThumbnailAtIndex(src, 0, fastRawOpts as CFDictionary) {
                    let embeddedLong = max(embedded.width, embedded.height)
                    if embeddedLong >= minRawAcceptable {
                        return embedded
                    }
                }
            }

            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            if let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) {
                return thumb
            }
        }
        guard let raw = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let orient = extractOrientation(from: props)
        return orient == 1 ? raw : applyEXIFOrientation(raw, orientation: orient)
    }

    static func loadCGImage(atPath path: String, maxPixelSize: Int) -> CGImage? {
        if ApplePhotosURI.isApplePhotosPath(path) {
            return ApplePhotosBridge.shared.decodeCGImageForPath(
                path,
                maxPixelSize: maxPixelSize,
                version: .edited,
                allowNetwork: false
            )
        }
        return loadCGImage(at: URL(fileURLWithPath: path), maxPixelSize: maxPixelSize)
    }

    /// Hard upper bound (16 MiB) for reading an embedded preview payload from a host container.
    static let maxEmbeddedPreviewBytes: UInt64 = 16 * 1024 * 1024

    /// Decodes an in-memory JPEG/PNG/HEIC/WebP image payload with optional thumbnail downscaling
    /// and EXIF orientation transform.
    static func loadCGImage(fromData data: Data, maxPixelSize: Int) -> CGImage? {
        guard !data.isEmpty else { return nil }
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithData(data as CFData, srcOpts as CFDictionary) else {
            return nil
        }
        if maxPixelSize > 0 {
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            if let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) {
                return thumb
            }
        }
        guard let raw = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let orient = extractOrientation(from: props)
        return orient == 1 ? raw : applyEXIFOrientation(raw, orientation: orient)
    }

    /// Decodes an embedded preview (e.g. PSD `8BIM` JPEG, RAW embedded preview, packaged thumbnail slice)
    /// directly via bounded `FileHandle` seek+read without loading the full host file.
    static func loadEmbeddedPreviewCGImage(
        at url: URL,
        loc: EmbeddedPreviewLoc,
        maxPixelSize: Int,
        maxPreviewBytes: UInt64 = maxEmbeddedPreviewBytes
    ) -> CGImage? {
        switch loc {
        case let .byteRange(offset, length):
            let hardCap = min(maxPreviewBytes, maxEmbeddedPreviewBytes)
            guard length > 0, length <= hardCap, length <= UInt64(Int.max) else {
                return nil
            }
            let (endOffset, overflow) = offset.addingReportingOverflow(length)
            guard !overflow else { return nil }

            guard let fh = try? FileHandle(forReadingFrom: url) else {
                return nil
            }
            defer { try? fh.close() }

            guard let fileEnd = try? fh.seekToEnd(), endOffset <= fileEnd else {
                return nil
            }
            do {
                try fh.seek(toOffset: offset)
                guard let slice = try fh.read(upToCount: Int(length)),
                      UInt64(slice.count) == length
                else { return nil }
                return loadCGImage(fromData: slice, maxPixelSize: maxPixelSize)
            } catch {
                return nil
            }

        case let .zipEntry(name):
            let hardCap = Int(min(maxPreviewBytes, maxEmbeddedPreviewBytes, UInt64(Int.max)))
            guard let data = ZipEmbeddedDecoder.extractEntryData(
                atPath: url.path,
                entryName: name,
                maxBytes: hardCap
            ) else { return nil }
            return loadCGImage(fromData: data, maxPixelSize: maxPixelSize)
        }
    }

    static func loadEmbeddedPreviewCGImage(
        atPath path: String,
        loc: EmbeddedPreviewLoc,
        maxPixelSize: Int,
        maxPreviewBytes: UInt64 = maxEmbeddedPreviewBytes
    ) -> CGImage? {
        loadEmbeddedPreviewCGImage(
            at: URL(fileURLWithPath: path),
            loc: loc,
            maxPixelSize: maxPixelSize,
            maxPreviewBytes: maxPreviewBytes
        )
    }

    static func loadNSImage(atPath path: String, maxPixelSize: Int) -> NSImage? {
        guard !ICloudPlatformService.isDataless(path: path) else { return nil }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if ext == "svg" {
            guard let cg = rasterizeSVG(atPath: path, targetPixelSize: max(256, maxPixelSize)) else {
                return nil
            }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        if let cg = loadCGImage(atPath: path, maxPixelSize: maxPixelSize) {
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        return NSImage(contentsOfFile: path)
    }

    static func probeMaxDim(atPath path: String) -> Int? {
        guard !ICloudPlatformService.isDataless(path: path) else { return nil }
        let url = URL(fileURLWithPath: path) as CFURL
        guard let src = CGImageSourceCreateWithURL(url, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        else { return nil }
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let m = max(w, h)
        return m > 0 ? m : nil
    }

    // MARK: - Video Poster Extraction (Async/Await + Brightness-Variance Black-Frame Avoidance)

    /// Scores a candidate video frame by luminance mean and variance to reject pure-black / fade-in frames.
    /// Higher score means richer non-black visual content.
    static func frameBrightnessVarianceScore(_ cg: CGImage) -> (mean: Double, variance: Double) {
        let sampleW = 32
        let sampleH = 32
        var gray = [UInt8](repeating: 0, count: sampleW * sampleH)
        let ok = gray.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: sampleW,
                    height: sampleH,
                    bitsPerComponent: 8,
                    bytesPerRow: sampleW,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  )
            else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
            return true
        }
        guard ok else { return (0.5, 0.05) }
        var sum: Double = 0
        var sumSq: Double = 0
        let inv = 1.0 / 255.0
        for px in gray {
            let v = Double(px) * inv
            sum += v
            sumSq += v * v
        }
        let n = Double(gray.count)
        let mean = sum / n
        let variance = max(0.0, (sumSq / n) - mean * mean)
        return (mean, variance)
    }

    /// Pure Swift Concurrency async video poster decoder that avoids black fade-in frames by sampling
    /// up to 3 candidate timestamps and scoring brightness mean & variance (zero `DispatchSemaphore`).
    /// For Matroska / WebM containers (`.mkv` / `.webm` / `.mka` / `.mks`), dispatches directly to
    /// the pure-Swift EBML demuxer + `VideoToolbox` hardware decoder (`MatroskaWebMDecoder`).
    static func decodeVideoPosterAsync(atPath path: String, maxPixelSize: Int) async -> CGImage? {
        if MatroskaWebMDecoder.isMatroskaOrWebM(path: path) {
            let decoded = await Task.detached(priority: .utility) {
                MatroskaWebMDecoder.decodePosterCGImage(atPath: path, maxPixelSize: maxPixelSize)
            }.value
            if let decoded {
                return decoded
            }
        }

        let url = URL(fileURLWithPath: path)
        let asset = AVURLAsset(url: url)
        let durSec: Double
        do {
            let cmDur = try await asset.load(.duration)
            let s = CMTimeGetSeconds(cmDur)
            durSec = (s.isFinite && s > 0) ? s : 1.0
        } catch {
            durSec = 1.0
        }

        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: max(64, maxPixelSize), height: max(64, maxPixelSize))
        let tol = CMTime(seconds: 0.35, preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol

        let candidates: [Double]
        if durSec > 2.0 {
            candidates = [min(1.5, durSec * 0.12), durSec * 0.28, durSec * 0.50]
        } else if durSec > 0.4 {
            candidates = [durSec * 0.25, durSec * 0.55]
        } else {
            candidates = [min(0.15, durSec * 0.5)]
        }

        var bestImage: CGImage?
        var bestScore: Double = -1.0

        for sec in candidates {
            if Task.isCancelled { break }
            let t = CMTime(seconds: max(0.0, sec), preferredTimescale: 600)
            do {
                let res = try await gen.image(at: t)
                let cg = res.image
                let stats = frameBrightnessVarianceScore(cg)
                // Accept immediately if bright and visually structured (not a black/flat fade frame).
                if stats.mean >= 0.08 && stats.variance >= 0.0020 {
                    return cg
                }
                let score = stats.variance * 10.0 + min(stats.mean, 0.5)
                if score > bestScore {
                    bestScore = score
                    bestImage = cg
                }
            } catch {
                continue
            }
        }
        if let bestImage {
            return bestImage
        }
        // Fallback for misnamed EBML/Matroska files that AVFoundation could not open.
        if !MatroskaWebMDecoder.isMatroskaOrWebM(path: path), !Task.isCancelled {
            return await Task.detached(priority: .utility) {
                MatroskaWebMDecoder.decodePosterCGImage(atPath: path, maxPixelSize: maxPixelSize)
            }.value
        }
        return nil
    }

    /// Synchronous wrapper for non-async background OperationQueues (uses `NSCondition` instead of
    /// `DispatchSemaphore` to avoid priority inversion and delegates to `decodeVideoPosterAsync`).
    static func decodeVideoPoster(atPath path: String, maxPixelSize: Int) -> CGImage? {
        final class Box: @unchecked Sendable {
            let cond = NSCondition()
            var finished = false
            var image: CGImage?
            func finish(with img: CGImage?) {
                cond.lock()
                image = img
                finished = true
                cond.broadcast()
                cond.unlock()
            }
        }
        let box = Box()
        let task = Task.detached(priority: .utility) {
            let img = await decodeVideoPosterAsync(atPath: path, maxPixelSize: maxPixelSize)
            box.finish(with: img)
        }
        let deadline = Date(timeIntervalSinceNow: 3.0)
        box.cond.lock()
        while !box.finished {
            if !box.cond.wait(until: deadline) {
                break
            }
        }
        let result = box.image
        let timedOut = !box.finished
        box.cond.unlock()
        if timedOut {
            task.cancel()
        }
        return result
    }

    // MARK: - Native CoreGraphics PDF / PDF-Compatible AI Fast Rasterizer

    /// Fast, thread-safe native `CGPDFDocument` first-page rasterizer for `.pdf` and PDF-compatible `.ai` files
    /// (bypasses the 2-worker QuickLook XPC bottleneck while honoring `cropBox` and page `rotationAngle`).
    static func renderPDFPageCGImage(atPath path: String, maxPixelSize: Int = 512, pageIndex: Int = 1) -> CGImage? {
        guard !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path)
        guard let doc = CGPDFDocument(url as CFURL),
              doc.numberOfPages >= pageIndex,
              let page = doc.page(at: pageIndex)
        else { return nil }

        let box = page.getBoxRect(.cropBox)
        guard box.width > 0.5, box.height > 0.5 else { return nil }
        let rot = ((page.rotationAngle % 360) + 360) % 360
        let rotatedSize = (rot == 90 || rot == 270)
            ? CGSize(width: box.height, height: box.width)
            : CGSize(width: box.width, height: box.height)
        let longEdge = max(rotatedSize.width, rotatedSize.height)
        guard longEdge > 0 else { return nil }

        let targetMax = CGFloat(max(64, min(4096, maxPixelSize)))
        let scale = targetMax / longEdge
        let outW = max(1, min(4096, Int((rotatedSize.width * scale).rounded())))
        let outH = max(1, min(4096, Int((rotatedSize.height * scale).rounded())))

        guard let ctx = RenderColorSpace.makeP3BGRAContext(width: outW, height: outH) else { return nil }

        ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
        ctx.interpolationQuality = .high
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)

        let drawRect = CGRect(x: 0, y: 0, width: outW, height: outH)
        let transform = page.getDrawingTransform(.cropBox, rect: drawRect, rotate: 0, preserveAspectRatio: true)
        ctx.concatenate(transform)
        ctx.drawPDFPage(page)
        return ctx.makeImage()
    }

    // MARK: - Dynamic High-DPI SVG Rasterization (Zero Third-Party Deps)

    /// Extracts `<svg ... viewBox="minX minY width height">` dimensions as fallback sizing for viewBox-only SVGs.
    private static func parseSVGViewBoxSize(from data: Data) -> CGSize? {
        let prefixBytes = min(data.count, 4096)
        guard prefixBytes > 12,
              let head = String(data: data.prefix(prefixBytes), encoding: .utf8)
                ?? String(data: data.prefix(prefixBytes), encoding: .ascii),
              let vbRange = head.range(of: "viewBox", options: .caseInsensitive)
        else { return nil }
        let tail = head[vbRange.upperBound...]
        guard let q1 = tail.firstIndex(where: { $0 == "\"" || $0 == "'" }) else { return nil }
        let quoteChar = tail[q1]
        let afterQ1 = tail.index(after: q1)
        guard let q2 = tail[afterQ1...].firstIndex(of: quoteChar) else { return nil }
        let nums = tail[afterQ1..<q2]
            .replacingOccurrences(of: ",", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .compactMap { Double($0) }
        guard nums.count == 4, nums[2] > 0.01, nums[3] > 0.01 else { return nil }
        return CGSize(width: nums[2], height: nums[3])
    }

    /// Rasterizes an SVG file at exact `targetPixelSize` preserving aspect ratio using macOS native
    /// CoreSVG/AppKit **after mandatory `SVGSanitizer.sanitize(_:)` cleaning** (fail-closed against
    /// `<script>`, `on*`, XXE `<!ENTITY`, external URIs, and `<use>` expansion bombs).
    static func rasterizeSVG(atPath path: String, targetPixelSize: Int) -> CGImage? {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let fileSize = attrs[.size] as? NSNumber,
           fileSize.int64Value <= 0 || fileSize.int64Value > Int64(SVGSanitizer.defaultMaxBytes)
        {
            return nil
        }
        guard let rawData = try? Data(contentsOf: URL(fileURLWithPath: path)), !rawData.isEmpty else {
            return nil
        }
        return rasterizeSVG(data: rawData, targetPixelSize: targetPixelSize)
    }

    /// Rasterizes raw SVG bytes after mandatory `SVGSanitizer.sanitize(_:)` cleaning.
    static func rasterizeSVG(data rawData: Data, targetPixelSize: Int) -> CGImage? {
        let clampedMax = max(64, min(8192, targetPixelSize))
        guard let sanitizedData = SVGSanitizer.sanitize(rawData) else {
            return nil
        }
        let viewBoxFallback = parseSVGViewBoxSize(from: sanitizedData)
        svgRasterLock.lock()
        defer { svgRasterLock.unlock() }

        return autoreleasepool { () -> CGImage? in
            guard let nsImg = NSImage(data: sanitizedData) else { return nil }
            var natSize = nsImg.size
            if natSize.width <= 0 || natSize.height <= 0 {
                if let vb = viewBoxFallback {
                    natSize = vb
                } else if let rep = nsImg.representations.first, rep.size.width > 0 && rep.size.height > 0 {
                    natSize = rep.size
                } else {
                    natSize = NSSize(width: clampedMax, height: clampedMax)
                }
            } else if let vb = viewBoxFallback,
                      abs(natSize.width - natSize.height) < 0.5,
                      abs(vb.width - vb.height) > max(vb.width, vb.height) * 0.05
            {
                // ViewBox-only SVGs lacking explicit width/height often report a square default NSImage.size;
                // honor the declared viewBox aspect ratio so icons/banners never stretch.
                natSize = vb
            }
            let longEdge = max(natSize.width, natSize.height)
            guard longEdge > 0 else { return nil }
            let scale = CGFloat(clampedMax) / longEdge
            let outW = max(1, min(8192, Int((natSize.width * scale).rounded())))
            let outH = max(1, min(8192, Int((natSize.height * scale).rounded())))

            guard let ctx = RenderColorSpace.makeP3BGRAContext(width: outW, height: outH) else { return nil }

            ctx.clear(CGRect(x: 0, y: 0, width: outW, height: outH))
            ctx.interpolationQuality = .high
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = nsCtx
            nsImg.draw(
                in: NSRect(x: 0, y: 0, width: outW, height: outH),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0
            )
            return ctx.makeImage()
        }
    }

    // MARK: - WOFF1 Decompression (Apple Compression) & CoreText Font Specimen Wall Card

    /// If `data` is a WOFF 1.0 file (`"wOFF"` magic `0x774F4646`), decompresses its zlib tables via
    /// Apple's system `Compression` framework and reassembles an in-memory SFNT (TTF/OTF) `Data` buffer.
    /// Returns original `data` untouched for TTF/OTF/TTC/DFONT, or `nil` for malformed WOFF1.
    static func decompressWOFF1IfNeeded(_ data: Data) -> Data? {
        guard data.count >= 44 else { return data }
        let sig = readBEUInt32(data, at: 0)
        // Only handle WOFF 1.0 ("wOFF" = 0x774F4646). WOFF2 ("wOF2") requires Brotli table reconstruction.
        guard sig == 0x774F_4646 else { return data }

        let flavor = readBEUInt32(data, at: 4)
        let numTables = Int(readBEUInt16(data, at: 12))
        let totalSfntSize = Int(readBEUInt32(data, at: 16))
        let maxSfntBytes = 128 * 1024 * 1024
        guard numTables > 0, numTables <= 512,
              totalSfntSize >= 12 + numTables * 16,
              totalSfntSize <= maxSfntBytes,
              44 + numTables * 20 <= data.count
        else { return nil }

        struct WoffTable {
            let tag: UInt32
            let offset: Int
            let compLength: Int
            let origLength: Int
            let origChecksum: UInt32
        }

        var tables: [WoffTable] = []
        tables.reserveCapacity(numTables)
        var cumulativeSfntBytes = 12 + numTables * 16
        for i in 0..<numTables {
            let base = 44 + i * 20
            let tag = readBEUInt32(data, at: base)
            let off = Int(readBEUInt32(data, at: base + 4))
            let compLen = Int(readBEUInt32(data, at: base + 8))
            let origLen = Int(readBEUInt32(data, at: base + 12))
            let csum = readBEUInt32(data, at: base + 16)
            let (endOff, endOverflow) = off.addingReportingOverflow(compLen)
            guard off >= 44, compLen > 0, origLen > 0, compLen <= origLen,
                  origLen <= maxSfntBytes, !endOverflow, endOff <= data.count
            else {
                return nil
            }
            let paddedOrig = (origLen + 3) & ~3
            let (nextTotal, totalOverflow) = cumulativeSfntBytes.addingReportingOverflow(paddedOrig)
            guard !totalOverflow, nextTotal <= maxSfntBytes else {
                return nil
            }
            cumulativeSfntBytes = nextTotal
            tables.append(WoffTable(tag: tag, offset: off, compLength: compLen, origLength: origLen, origChecksum: csum))
        }

        // Compute SFNT offset table parameters (searchRange, entrySelector, rangeShift).
        var maxPow2 = 1
        var entrySelector = 0
        while (maxPow2 << 1) <= numTables {
            maxPow2 <<= 1
            entrySelector += 1
        }
        let searchRange = UInt16(maxPow2 * 16)
        let rangeShift = UInt16(numTables * 16 - Int(searchRange))

        var sfnt = Data()
        sfnt.reserveCapacity(totalSfntSize + 64)
        appendBEUInt32(&sfnt, flavor)
        appendBEUInt16(&sfnt, UInt16(numTables))
        appendBEUInt16(&sfnt, searchRange)
        appendBEUInt16(&sfnt, UInt16(entrySelector))
        appendBEUInt16(&sfnt, rangeShift)

        // Reserve directory entries; fill actual offsets as we emit 4-byte aligned table payloads.
        let dirStart = sfnt.count
        sfnt.append(Data(count: numTables * 16))

        var decodedPayloads: [(table: WoffTable, payload: Data)] = []
        decodedPayloads.reserveCapacity(numTables)

        for t in tables {
            let rawSlice = data.subdata(in: t.offset..<(t.offset + t.compLength))
            if t.compLength == t.origLength {
                decodedPayloads.append((t, rawSlice))
            } else {
                guard let inflated = inflateZlibStream(rawSlice, expectedLength: t.origLength) else {
                    return nil
                }
                decodedPayloads.append((t, inflated))
            }
        }

        for (idx, item) in decodedPayloads.enumerated() {
            // 4-byte align each table in SFNT
            while (sfnt.count & 3) != 0 {
                sfnt.append(0)
            }
            guard sfnt.count <= maxSfntBytes else { return nil }
            let tableOffset = UInt32(sfnt.count)
            sfnt.append(item.payload)

            let entryPos = dirStart + idx * 16
            writeBEUInt32(&sfnt, item.table.tag, at: entryPos)
            writeBEUInt32(&sfnt, item.table.origChecksum, at: entryPos + 4)
            writeBEUInt32(&sfnt, tableOffset, at: entryPos + 8)
            writeBEUInt32(&sfnt, UInt32(item.table.origLength), at: entryPos + 12)
        }
        while (sfnt.count & 3) != 0 {
            sfnt.append(0)
        }
        return sfnt
    }

    /// Inflates an RFC-1950 zlib-wrapped deflate buffer using Apple's `COMPRESSION_ZLIB` (raw RFC-1951).
    private static func inflateZlibStream(_ zlibData: Data, expectedLength: Int) -> Data? {
        guard zlibData.count > 6, expectedLength > 0, expectedLength <= 128 * 1024 * 1024 else { return nil }
        let cmf = zlibData[zlibData.startIndex]
        let flg = zlibData[zlibData.startIndex + 1]
        // Validate zlib header check bits & deflate compression method (8).
        guard (cmf & 0x0F) == 8, ((UInt16(cmf) << 8) | UInt16(flg)) % 31 == 0 else {
            return nil
        }
        let hasDict = (flg & 0x20) != 0
        let headerBytes = hasDict ? 6 : 2
        let trailerBytes = 4
        guard zlibData.count > headerBytes + trailerBytes else { return nil }

        let deflateStart = zlibData.startIndex + headerBytes
        let deflateCount = zlibData.count - headerBytes - trailerBytes
        var out = Data(count: expectedLength)
        let decodedSize: Int = out.withUnsafeMutableBytes { dstPtr in
            zlibData.withUnsafeBytes { srcPtr in
                guard let dstBase = dstPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let srcBase = srcPtr.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return 0 }
                return compression_decode_buffer(
                    dstBase,
                    expectedLength,
                    srcBase.advanced(by: deflateStart - zlibData.startIndex),
                    deflateCount,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedSize == expectedLength else { return nil }
        return out
    }

    private static func readBEUInt16(_ data: Data, at offset: Int) -> UInt16 {
        let b0 = UInt16(data[data.startIndex + offset])
        let b1 = UInt16(data[data.startIndex + offset + 1])
        return (b0 << 8) | b1
    }

    private static func readBEUInt32(_ data: Data, at offset: Int) -> UInt32 {
        let b0 = UInt32(data[data.startIndex + offset])
        let b1 = UInt32(data[data.startIndex + offset + 1])
        let b2 = UInt32(data[data.startIndex + offset + 2])
        let b3 = UInt32(data[data.startIndex + offset + 3])
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    private static func appendBEUInt16(_ data: inout Data, _ v: UInt16) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendBEUInt32(_ data: inout Data, _ v: UInt32) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func writeBEUInt32(_ data: inout Data, _ v: UInt32, at offset: Int) {
        let i = data.startIndex + offset
        data[i] = UInt8((v >> 24) & 0xFF)
        data[i + 1] = UInt8((v >> 16) & 0xFF)
        data[i + 2] = UInt8((v >> 8) & 0xFF)
        data[i + 3] = UInt8(v & 0xFF)
    }

    /// Renders a studio-quality CoreText typographic specimen card (`"Aa"`, `"Bb Cc 123"`, family name)
    /// for font assets (`.ttf`, `.otf`, `.ttc`, `.dfont`, and `.woff` via in-memory decompression)
    /// with zero system font registration.
    static func renderFontSpecimenCGImage(atPath path: String, pixelSize: Int) -> CGImage? {
        let side = max(128, min(1024, pixelSize))
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        guard let rawData = try? Data(contentsOf: url), !rawData.isEmpty else {
            return nil
        }

        let fontData: Data
        if ext == "woff" {
            guard let sfnt = decompressWOFF1IfNeeded(rawData) else { return nil }
            fontData = sfnt
        } else {
            fontData = rawData
        }

        guard let cfDescs = CTFontManagerCreateFontDescriptorsFromData(fontData as CFData) as? [CTFontDescriptor],
              let primaryDesc = cfDescs.first
        else { return nil }

        let s = CGFloat(side)
        let heroFont = CTFontCreateWithFontDescriptor(primaryDesc, s * 0.42, nil)
        let subFont = CTFontCreateWithFontDescriptor(primaryDesc, s * 0.11, nil)
        let labelFont = CTFontCreateUIFontForLanguage(.system, s * 0.068, nil)
            ?? CTFontCreateWithName("HelveticaNeue" as CFString, s * 0.068, nil)

        let familyName = (CTFontCopyFamilyName(heroFont) as String?)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? url.deletingPathExtension().lastPathComponent
        let styleName = (CTFontDescriptorCopyAttribute(primaryDesc, kCTFontStyleNameAttribute) as? String) ?? ""

        let cs = RenderColorSpace.displayP3
        guard let ctx = RenderColorSpace.makeP3BGRAContext(width: side, height: side) else { return nil }

        // Subtle studio dark gradient background
        let gradColors = [
            CGColor(colorSpace: cs, components: [0.115, 0.122, 0.140, 1.0])!,
            CGColor(colorSpace: cs, components: [0.068, 0.072, 0.086, 1.0])!,
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: gradColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: s), end: CGPoint(x: 0, y: 0), options: [])
        } else {
            ctx.setFillColor(red: 0.09, green: 0.095, blue: 0.11, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: s, height: s))
        }

        // Baseline hairline rule
        ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.09])!)
        ctx.setLineWidth(max(1.0, s * 0.004))
        ctx.move(to: CGPoint(x: s * 0.10, y: s * 0.42))
        ctx.addLine(to: CGPoint(x: s * 0.90, y: s * 0.42))
        ctx.strokePath()

        ctx.textMatrix = .identity

        // Draw "Aa" hero specimen centered above baseline
        let heroAttrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): heroFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(colorSpace: cs, components: [0.96, 0.97, 0.99, 1.0])!,
        ]
        let heroLine = CTLineCreateWithAttributedString(NSAttributedString(string: "Aa", attributes: heroAttrs))
        let heroBounds = CTLineGetBoundsWithOptions(heroLine, [.useGlyphPathBounds])
        let heroX = max(s * 0.08, (s - heroBounds.width) * 0.5 - heroBounds.origin.x)
        ctx.textPosition = CGPoint(x: heroX, y: s * 0.46)
        CTLineDraw(heroLine, ctx)

        // Draw secondary glyph preview "Bb Cc 123"
        let subAttrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): subFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(colorSpace: cs, components: [0.70, 0.74, 0.82, 0.92])!,
        ]
        let subLine = CTLineCreateWithAttributedString(NSAttributedString(string: "Bb Cc 123", attributes: subAttrs))
        let subBounds = CTLineGetBoundsWithOptions(subLine, [])
        let subX = max(s * 0.08, (s - subBounds.width) * 0.5)
        ctx.textPosition = CGPoint(x: subX, y: s * 0.27)
        CTLineDraw(subLine, ctx)

        // Draw family + style caption at bottom
        let captionText = styleName.isEmpty ? familyName : "\(familyName) · \(styleName)"
        let capAttrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): labelFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(colorSpace: cs, components: [0.56, 0.62, 0.72, 0.85])!,
        ]
        let capLine = CTLineCreateWithAttributedString(NSAttributedString(string: captionText, attributes: capAttrs))
        let capBounds = CTLineGetBoundsWithOptions(capLine, [])
        let capX = max(s * 0.08, (s - capBounds.width) * 0.5)
        ctx.textPosition = CGPoint(x: capX, y: s * 0.11)
        CTLineDraw(capLine, ctx)

        return ctx.makeImage()
    }

    // MARK: - Phase 2: Audio 64-Bar Waveform Cover, Image Sequence First/Middle Cover & Live Photo Still Priority

    static let livePhotoStillExts: Set<String> = [
        "heic", "heif", "jpg", "jpeg", "dng", "png", "tif", "tiff",
    ]

    /// Renders a studio Display P3 64-bar waveform cover card for audio assets using pre-extracted peaks.
    static func renderAudioWaveformCoverCGImage(
        peaks: [UInt8],
        extLabel: String? = nil,
        pixelSize: Int = 512
    ) -> CGImage? {
        guard !peaks.isEmpty else { return nil }
        let barCount = 64
        let normalizedPeaks = peaks.count == barCount ? peaks : AudioWaveformStore.resamplePeaks(peaks, to: barCount)
        let width = max(128, min(1024, pixelSize))
        let height = max(96, (width * 3) / 4)

        let cs = RenderColorSpace.displayP3
        guard let ctx = RenderColorSpace.makeP3BGRAContext(width: width, height: height) else { return nil }

        let w = CGFloat(width)
        let h = CGFloat(height)

        // Subtle studio dark gradient background
        let bgColors = [
            CGColor(colorSpace: cs, components: [0.11, 0.115, 0.145, 1.0])!,
            CGColor(colorSpace: cs, components: [0.062, 0.066, 0.088, 1.0])!,
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: h), end: CGPoint(x: 0, y: 0), options: [])
        } else {
            ctx.setFillColor(red: 0.08, green: 0.085, blue: 0.11, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }

        // Center zero-crossing hairline
        let midY = h * 0.50
        let padX = w * 0.07
        let usableW = w - padX * 2.0
        ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.10])!)
        ctx.setLineWidth(max(1.0, h * 0.004))
        ctx.move(to: CGPoint(x: padX, y: midY))
        ctx.addLine(to: CGPoint(x: w - padX, y: midY))
        ctx.strokePath()

        // 64-bar mirrored studio waveform with pink -> violet -> cyan gradient
        let maxHalfH = h * 0.34
        let minHalfH = max(1.5, h * 0.012)
        let slotW = usableW / CGFloat(barCount)
        let barW = max(1.5, slotW * 0.62)
        let cornerR = min(barW * 0.5, 2.5)

        let maxByte = max(UInt8(1), normalizedPeaks.max() ?? 1)
        let normScale: CGFloat = maxByte >= 24 ? (1.0 / CGFloat(maxByte)) : (1.0 / 255.0)

        for i in 0..<barCount {
            let t = CGFloat(i) / CGFloat(max(1, barCount - 1))
            let amp = min(1.0, max(0.0, CGFloat(normalizedPeaks[i]) * normScale))
            let halfH = max(minHalfH, amp * maxHalfH)
            let x = padX + CGFloat(i) * slotW + (slotW - barW) * 0.5
            let rect = CGRect(x: x, y: midY - halfH, width: barW, height: halfH * 2.0)

            // Smooth 3-stop gradient: Coral Pink -> Indigo Violet -> Studio Cyan
            let r: CGFloat
            let g: CGFloat
            let b: CGFloat
            if t < 0.5 {
                let u = t * 2.0
                r = 0.96 * (1.0 - u) + 0.62 * u
                g = 0.28 * (1.0 - u) + 0.38 * u
                b = 0.54 * (1.0 - u) + 0.98 * u
            } else {
                let u = (t - 0.5) * 2.0
                r = 0.62 * (1.0 - u) + 0.22 * u
                g = 0.38 * (1.0 - u) + 0.78 * u
                b = 0.98 * (1.0 - u) + 0.96 * u
            }

            let alpha: CGFloat = 0.55 + 0.45 * amp
            ctx.setFillColor(CGColor(colorSpace: cs, components: [r, g, b, alpha])!)
            let barPath = CGPath(roundedRect: rect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)
            ctx.addPath(barPath)
            ctx.fillPath()
        }

        // Subtle extension label at bottom-left for immediate format readability
        if let rawExt = extLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !rawExt.isEmpty {
            let fontSize = max(9.0, h * 0.075)
            let labelFont = CTFontCreateUIFontForLanguage(.system, fontSize, nil)
                ?? CTFontCreateWithName("HelveticaNeue-Medium" as CFString, fontSize, nil)
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): labelFont,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(colorSpace: cs, components: [0.76, 0.80, 0.88, 0.72])!,
            ]
            ctx.textMatrix = .identity
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: rawExt.uppercased(), attributes: attrs))
            ctx.textPosition = CGPoint(x: padX, y: h * 0.08)
            CTLineDraw(line, ctx)
        }

        return ctx.makeImage()
    }

    /// Bakes a wall cover for audio assets: prefers embedded album cover artwork (`ID3 APIC`,
    /// `MP4 covr`, `FLAC PICTURE`) when available, otherwise renders a clean 64-bar studio waveform
    /// using cached/extracted peaks from `AudioWaveformStore.shared` (with `extLabel: nil` so GPU
    /// format/star/BPM badges never collide with baked text).
    static func renderAudioWaveformCoverCGImage(
        atPath path: String,
        assetId: String,
        cachedPeaks: [UInt8]? = nil,
        isWritable: Bool = false,
        pixelSize: Int = 512,
        preferEmbeddedArtwork: Bool = true
    ) -> CGImage? {
        guard !path.isEmpty else { return nil }
        if preferEmbeddedArtwork,
           let artwork = AudioWaveformStore.extractEmbeddedArtworkCGImage(filePath: path, maxPixelSize: pixelSize)
        {
            if let cachedPeaks, !cachedPeaks.isEmpty {
                AudioWaveformStore.shared.seedMemoryPeaks(for: assetId, u8Peaks: cachedPeaks)
            }
            return artwork
        }
        let peaks = AudioWaveformStore.shared.loadPeaksSync(
            assetId: assetId,
            filePath: path,
            barCount: 64,
            cachedPeaks: cachedPeaks,
            isWritable: isWritable
        )
        guard !peaks.isEmpty else { return nil }
        return renderAudioWaveformCoverCGImage(peaks: peaks, extLabel: nil, pixelSize: pixelSize)
    }

    /// Decodes an image sequence cover preferring the first frame when visually structured,
    /// or promoting the middle frame when frame 0 is a black/empty fade-in frame.
    static func decodeImageSequenceCoverCGImage(
        framePaths: [String],
        maxPixelSize: Int,
        preferHDR: Bool = false
    ) -> CGImage? {
        let safeFrames = framePaths.filter {
            !$0.isEmpty
                && !ICloudPlatformService.isDataless(path: $0)
                && FileManager.default.fileExists(atPath: $0)
        }
        guard !safeFrames.isEmpty else { return nil }

        var candidatePaths: [String] = [safeFrames[0]]
        if safeFrames.count >= 3 {
            let midPath = safeFrames[safeFrames.count / 2]
            if midPath != candidatePaths[0] {
                candidatePaths.append(midPath)
            }
        }

        var bestImage: CGImage?
        var bestScore: Double = -1.0

        for path in candidatePaths {
            let decoded: CGImage?
            if preferHDR && isHDRImage(atPath: path),
               let hdrCG = loadHDRCGImage(atPath: path, maxPixelSize: maxPixelSize)
            {
                decoded = hdrCG
            } else {
                decoded = loadCGImage(atPath: path, maxPixelSize: maxPixelSize)
            }
            guard let cg = decoded else {
                continue
            }
            let stats = frameBrightnessVarianceScore(cg)
            if stats.mean >= 0.08 && stats.variance >= 0.0020 {
                return cg
            }
            let score = stats.variance * 10.0 + min(stats.mean, 0.5)
            if score > bestScore {
                bestScore = score
                bestImage = cg
            }
        }
        return bestImage
    }

    /// Decodes a Live Photo cover strictly prioritizing the high-resolution still image (`HEIC/JPG/DNG`)
    /// before ever falling back to decoding the companion `motion_video` `.mov`.
    static func decodeLivePhotoStillCoverCGImage(
        primaryPath: String?,
        memberPaths: [(role: String, path: String)],
        maxPixelSize: Int,
        preferHDR: Bool = false
    ) -> CGImage? {
        var stillCandidates: [String] = []
        var videoFallback: String?

        func classifyCandidate(role: String, path: String) {
            guard !path.isEmpty,
                  !ICloudPlatformService.isDataless(path: path),
                  FileManager.default.fileExists(atPath: path)
            else { return }
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            let lowerRole = role.lowercased()
            if livePhotoStillExts.contains(ext)
                || lowerRole == "still"
                || lowerRole == "primary"
                || lowerRole == "photo"
                || lowerRole == "key_still"
            {
                if !stillCandidates.contains(path) {
                    stillCandidates.append(path)
                }
            } else if videoFallback == nil && (TroveFormat.isVideoExt(ext) || lowerRole == "motion_video") {
                videoFallback = path
            }
        }

        if let primaryPath {
            classifyCandidate(role: "primary", path: primaryPath)
        }
        for member in memberPaths {
            classifyCandidate(role: member.role, path: member.path)
        }

        for stillPath in stillCandidates {
            if preferHDR && isHDRImage(atPath: stillPath),
               let hdrCG = loadHDRCGImage(atPath: stillPath, maxPixelSize: maxPixelSize)
            {
                return hdrCG
            }
            if let cg = loadCGImage(atPath: stillPath, maxPixelSize: maxPixelSize) {
                return cg
            }
        }
        if let videoPath = videoFallback {
            return decodeVideoPoster(atPath: videoPath, maxPixelSize: maxPixelSize)
        }
        return nil
    }

    // MARK: - Phase 3/4: ZIP-Packaged Container Covers & Lightweight `.abr` Brush Fallback

    static let zipPackagedCoverExts: Set<String> = [
        "procreate", "sketch", "fig", "kra", "brushset", "cbz", "epub", "docx", "pptx", "xlsx", "lottie",
    ]

    /// Fast direct embedded cover extraction for ZIP-packaged creative formats
    /// (`.procreate`, `.sketch`, `.fig`, `.kra`, `.brushset`, `.cbz`, `.epub`, `.docx`, `.pptx`, `.xlsx`, `.lottie`)
    /// bypassing slow QuickLook entirely while obeying four-tier zip-bomb & zip-slip guards.
    static func decodeZipContainerCoverCGImage(atPath path: String, maxPixelSize: Int) -> CGImage? {
        guard !path.isEmpty, !ICloudPlatformService.isDataless(path: path) else { return nil }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()

        // For `.brushset`, prefer a 2x2 studio brush contact grid when multiple sub-brush thumbnails exist
        if ext == "brushset" {
            let thumbs = ZipEmbeddedDecoder.extractBrushsetThumbnails(atPath: path, limit: 4)
            if thumbs.count >= 2 {
                let imgs = thumbs.compactMap { loadCGImage(fromData: $0, maxPixelSize: max(128, maxPixelSize / 2)) }
                if let grid = compositeBrushGrid(images: imgs, badge: "BRUSHSET", pixelSize: max(256, min(512, maxPixelSize))) {
                    return grid
                }
            }
        }

        if let data = ZipEmbeddedDecoder.extractPreferredCoverData(
            atPath: path,
            ext: ext,
            maxBytes: Int(maxEmbeddedPreviewBytes)
        ) {
            return loadCGImage(fromData: data, maxPixelSize: maxPixelSize)
        }
        return nil
    }

    /// Lightweight Adobe Photoshop `.abr` brush preview baker: parses bounded `8BIMsamp` brush tip bitmaps
    /// (raw & PackBits RLE 8-bit grayscale) onto a studio dark contact card, falling back cleanly to a
    /// version/count studio card on unsupported legacy formats without invoking QuickLook.
    static func renderABRBrushPreviewCGImage(atPath path: String, pixelSize: Int = 512) -> CGImage? {
        guard !path.isEmpty,
              !ICloudPlatformService.isDataless(path: path),
              let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)),
              let data = try? fh.read(upToCount: 4 * 1024 * 1024),
              data.count >= 4
        else { return nil }
        try? fh.close()

        let majorVer = Int(readBEUInt16(data, at: 0))
        let subVer = Int(readBEUInt16(data, at: 2))
        guard majorVer >= 1 && majorVer <= 10 else { return nil }

        var tipImages: [CGImage] = []
        if majorVer >= 6 {
            tipImages = extractABR6SampledTips(from: data, limit: 4)
        }

        if !tipImages.isEmpty {
            return compositeBrushGrid(
                images: tipImages,
                badge: "ABR v\(majorVer).\(subVer)",
                pixelSize: max(256, min(512, pixelSize))
            )
        }

        // Studio fallback badge card when `.abr` contains procedural/legacy tips without embedded bitmaps
        let side = max(256, min(512, pixelSize))
        let s = CGFloat(side)
        let cs = RenderColorSpace.displayP3
        guard let ctx = RenderColorSpace.makeP3BGRAContext(width: side, height: side) else { return nil }

        let bgColors = [
            CGColor(colorSpace: cs, components: [0.12, 0.115, 0.145, 1.0])!,
            CGColor(colorSpace: cs, components: [0.065, 0.068, 0.088, 1.0])!,
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: s), end: CGPoint(x: 0, y: 0), options: [])
        }
        // Stylized soft brush stroke arc
        ctx.setStrokeColor(CGColor(colorSpace: cs, components: [0.95, 0.62, 0.28, 0.85])!)
        ctx.setLineCap(.round)
        ctx.setLineWidth(s * 0.085)
        ctx.move(to: CGPoint(x: s * 0.20, y: s * 0.44))
        ctx.addQuadCurve(to: CGPoint(x: s * 0.80, y: s * 0.60), control: CGPoint(x: s * 0.50, y: s * 0.80))
        ctx.strokePath()

        let titleFont = CTFontCreateUIFontForLanguage(.system, s * 0.09, nil)
            ?? CTFontCreateWithName("HelveticaNeue-Bold" as CFString, s * 0.09, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): titleFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(colorSpace: cs, components: [0.92, 0.94, 0.98, 0.92])!,
        ]
        ctx.textMatrix = .identity
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "ABR v\(majorVer).\(subVer)", attributes: attrs))
        let bounds = CTLineGetBoundsWithOptions(line, [])
        ctx.textPosition = CGPoint(x: max(s * 0.08, (s - bounds.width) * 0.5), y: s * 0.16)
        CTLineDraw(line, ctx)
        return ctx.makeImage()
    }

    private static func compositeBrushGrid(images: [CGImage], badge: String, pixelSize: Int) -> CGImage? {
        guard !images.isEmpty else { return nil }
        let side = max(256, min(512, pixelSize))
        let s = CGFloat(side)
        let cs = RenderColorSpace.displayP3
        guard let ctx = RenderColorSpace.makeP3BGRAContext(width: side, height: side) else { return nil }

        let bgColors = [
            CGColor(colorSpace: cs, components: [0.115, 0.12, 0.145, 1.0])!,
            CGColor(colorSpace: cs, components: [0.068, 0.072, 0.090, 1.0])!,
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: s), end: CGPoint(x: 0, y: 0), options: [])
        }

        let pad = s * 0.07
        let gap = s * 0.04
        let cols = images.count == 1 ? 1 : 2
        let rows = images.count <= 2 ? 1 : 2
        let cellW = (s - pad * 2 - gap * CGFloat(cols - 1)) / CGFloat(cols)
        let cellH = (s - pad * 2 - gap * CGFloat(rows - 1)) / CGFloat(rows)

        ctx.interpolationQuality = .high
        for (idx, img) in images.prefix(4).enumerated() {
            let col = idx % cols
            let row = (rows - 1) - (idx / cols)
            let cellRect = CGRect(
                x: pad + CGFloat(col) * (cellW + gap),
                y: pad + CGFloat(row) * (cellH + gap),
                width: cellW,
                height: cellH
            )
            ctx.setFillColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.05])!)
            let bgPath = CGPath(roundedRect: cellRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
            ctx.addPath(bgPath)
            ctx.fillPath()

            let iw = max(1.0, CGFloat(img.width))
            let ih = max(1.0, CGFloat(img.height))
            let scale = min((cellW * 0.86) / iw, (cellH * 0.86) / ih)
            let dw = iw * scale
            let dh = ih * scale
            let drawRect = CGRect(
                x: cellRect.midX - dw * 0.5,
                y: cellRect.midY - dh * 0.5,
                width: dw,
                height: dh
            )
            ctx.draw(img, in: drawRect)
        }

        if !badge.isEmpty {
            let fontSize = max(9.0, s * 0.05)
            let font = CTFontCreateUIFontForLanguage(.system, fontSize, nil)
                ?? CTFontCreateWithName("HelveticaNeue-Medium" as CFString, fontSize, nil)
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(colorSpace: cs, components: [0.80, 0.84, 0.92, 0.72])!,
            ]
            ctx.textMatrix = .identity
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: badge, attributes: attrs))
            ctx.textPosition = CGPoint(x: pad, y: s * 0.025)
            CTLineDraw(line, ctx)
        }
        return ctx.makeImage()
    }

    /// Scans ABR v6+ `8BIMsamp` sampled-brush section for up to `limit` 8-bit grayscale tip images.
    private static func extractABR6SampledTips(from data: Data, limit: Int) -> [CGImage] {
        let subVer = Int(readBEUInt16(data, at: 2))
        let sampMarker = Data("8BIMsamp".utf8)
        guard let markerRange = data.range(of: sampMarker),
              markerRange.upperBound + 4 <= data.count
        else { return [] }

        let sectionLen = Int(readBEUInt32(data, at: markerRange.upperBound))
        var cursor = markerRange.upperBound + 4
        let sectionEnd = min(data.count, cursor + sectionLen)
        var out: [CGImage] = []

        while cursor + 4 <= sectionEnd && out.count < limit {
            let brushLen = Int(readBEUInt32(data, at: cursor))
            cursor += 4
            guard brushLen > 40, cursor + brushLen <= sectionEnd else { break }
            let brushEnd = cursor + brushLen
            let nextAligned = brushEnd + ((4 - (brushLen % 4)) % 4)

            // Skip Pascal/C tag string (fixed 37-byte UUID header in v6.2, or 1+len in v6.1) + misc header
            let headerSkip = (subVer == 1) ? 47 : 301
            let boundsPos = cursor + headerSkip
            if boundsPos + 19 <= brushEnd {
                let top = Int(Int32(bitPattern: readBEUInt32(data, at: boundsPos)))
                let left = Int(Int32(bitPattern: readBEUInt32(data, at: boundsPos + 4)))
                let bottom = Int(Int32(bitPattern: readBEUInt32(data, at: boundsPos + 8)))
                let right = Int(Int32(bitPattern: readBEUInt32(data, at: boundsPos + 12)))
                let depth = Int(readBEUInt16(data, at: boundsPos + 16))
                let comp = data[data.startIndex + boundsPos + 18]
                let w = right - left
                let h = bottom - top

                if depth == 8, w >= 8, h >= 8, w <= 2048, h <= 2048 {
                    let pixelPos = boundsPos + 19
                    if let gray = decodeABRGray8(data, start: pixelPos, end: brushEnd, width: w, height: h, compression: comp),
                       let cg = makeGrayscaleBrushCGImage(gray: gray, width: w, height: h)
                    {
                        out.append(cg)
                    }
                }
            }
            cursor = min(sectionEnd, nextAligned)
        }
        return out
    }

    private static func decodeABRGray8(
        _ data: Data,
        start: Int,
        end: Int,
        width: Int,
        height: Int,
        compression: UInt8
    ) -> [UInt8]? {
        let pixelCount = width * height
        if compression == 0 {
            guard start + pixelCount <= end else { return nil }
            return Array(data[(data.startIndex + start)..<(data.startIndex + start + pixelCount)])
        } else if compression == 1 {
            // PackBits RLE preceded by `height` big-endian uint16 row byte counts
            let countsBytes = height * 2
            guard start + countsBytes <= end else { return nil }
            var out = [UInt8](repeating: 0, count: pixelCount)
            var src = start + countsBytes
            for row in 0..<height {
                let rowBytes = Int(readBEUInt16(data, at: start + row * 2))
                let rowEnd = min(end, src + rowBytes)
                var dstCol = 0
                let rowBase = row * width
                while src < rowEnd && dstCol < width {
                    let hdr = Int8(bitPattern: data[data.startIndex + src])
                    src += 1
                    if hdr >= 0 {
                        let n = Int(hdr) + 1
                        for _ in 0..<n where src < rowEnd && dstCol < width {
                            out[rowBase + dstCol] = data[data.startIndex + src]
                            src += 1
                            dstCol += 1
                        }
                    } else if hdr != -128 {
                        let n = 1 - Int(hdr)
                        guard src < rowEnd else { break }
                        let val = data[data.startIndex + src]
                        src += 1
                        for _ in 0..<n where dstCol < width {
                            out[rowBase + dstCol] = val
                            dstCol += 1
                        }
                    }
                }
                src = rowEnd
            }
            return out
        }
        return nil
    }

    private static func makeGrayscaleBrushCGImage(gray: [UInt8], width: Int, height: Int) -> CGImage? {
        guard gray.count == width * height else { return nil }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<gray.count {
            let a = gray[i]
            let o = i * 4
            rgba[o] = a
            rgba[o + 1] = a
            rgba[o + 2] = a
            rgba[o + 3] = a
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        return rgba.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  )
            else { return nil }
            return ctx.makeImage()
        }
    }

    static func decodeQuickLookCGImage(atPath path: String, maxPixelSize: Int) -> CGImage? {
        let url = URL(fileURLWithPath: path)
        let req = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: maxPixelSize, height: maxPixelSize),
            scale: 1.0,
            representationTypes: .all
        )
        final class QLBox: @unchecked Sendable {
            let cond = NSCondition()
            var done = false
            var img: CGImage?
        }
        let box = QLBox()
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
            box.cond.lock()
            box.img = rep?.cgImage
            box.done = true
            box.cond.broadcast()
            box.cond.unlock()
        }
        let deadline = Date(timeIntervalSinceNow: 2.5)
        box.cond.lock()
        while !box.done {
            if !box.cond.wait(until: deadline) {
                break
            }
        }
        let timedOut = !box.done
        let result = box.img
        box.cond.unlock()
        if timedOut {
            QLThumbnailGenerator.shared.cancel(req)
        }
        return result
    }

    static func decodeQuickLookNSImage(atPath path: String, maxPixelSize: Int) -> NSImage? {
        guard let cg = decodeQuickLookCGImage(atPath: path, maxPixelSize: maxPixelSize) else {
            return nil
        }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

/// Shared by list rows, drag previews, Quick Jump and the media stages. Different libraries
/// can reuse an item ID, so every request also identifies the source of its pixels.
final class AsyncThumbnailCache: @unchecked Sendable {
    static let shared = AsyncThumbnailCache()

    enum Key: Hashable, Sendable {
        case image(itemId: String, path: String, maxPixel: Int, fileIcon: Bool)
        case video(itemId: String, path: String, poster: String?)
        case virtual(itemId: String, library: String, revision: UInt64)
    }

    private let cache: BoundedLRUCache<Key, NSImage>
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.trove.native.thumbcache"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 4
        return q
    }()
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var inFlight: [Key: [@MainActor (NSImage?) -> Void]] = [:]

    init(maxBytes: Int = 48 * 1024 * 1024) {
        cache = BoundedLRUCache(maxCount: 400, maxBytes: maxBytes)
    }

    func cachedImage(itemId: String, path: String?, maxPixel: Int) -> NSImage? {
        guard let path else { return nil }
        return lock.withLock {
            cache.get(.image(itemId: itemId, path: path, maxPixel: maxPixel, fileIcon: false))
        }
    }

    func clear() {
        let pending = lock.withLock {
            generation &+= 1
            queue.cancelAllOperations()
            cache.removeAll()
            let pending = inFlight
            inFlight = [:]
            return pending
        }
        if !pending.isEmpty {
            DispatchQueue.main.async {
                for callbacks in pending.values {
                    for cb in callbacks { cb(nil) }
                }
            }
        }
    }

    func loadThumbnail(
        itemId: String,
        path: String?,
        maxPixel: Int,
        fallbackToFileIcon: Bool = false
    ) async -> NSImage? {
        guard let path, !path.isEmpty, !Task.isCancelled else { return nil }
        return await withCheckedContinuation { cont in
            if let hit = requestThumbnail(itemId: itemId, path: path, maxPixel: maxPixel, fallbackToFileIcon: fallbackToFileIcon, completion: { img in
                cont.resume(returning: img)
            }) {
                cont.resume(returning: hit)
            }
        }
    }

    func requestThumbnail(
        itemId: String,
        path: String,
        maxPixel: Int,
        fallbackToFileIcon: Bool = false,
        completion: @escaping @MainActor (NSImage?) -> Void
    ) -> NSImage? {
        let key = Key.image(itemId: itemId, path: path, maxPixel: maxPixel, fileIcon: fallbackToFileIcon)
        return request(key, decode: {
            MediaImageDecoder.loadNSImage(atPath: path, maxPixelSize: maxPixel)
        }, completion: completion)
    }

    /// A cache hit is returned immediately. Only asynchronous requests invoke completion.
    func request(
        _ key: Key,
        decode: @escaping @Sendable () -> NSImage?,
        completion: @escaping @MainActor (NSImage?) -> Void
    ) -> NSImage? {
        lock.withLock {
            if let hit = cache.get(key) { return hit }
            if inFlight[key] != nil {
                inFlight[key]?.append(completion)
                return nil
            }
            inFlight[key] = [completion]
            let requestedGeneration = generation
            queue.addOperation { [self] in
                let image: NSImage?
                let cost: Int
                if let decoded = decode() {
                    image = decoded
                    let cg = decoded.cgImage(forProposedRect: nil, context: nil, hints: nil)
                    cost = cg.map { $0.bytesPerRow * $0.height } ?? 0
                } else {
                    // A file icon is transient. The next request can pick up a downloaded original.
                    if case .image(_, let path, _, true) = key {
                        image = NSWorkspace.shared.icon(forFile: path)
                    } else {
                        image = nil
                    }
                    cost = 0
                }
                DispatchQueue.main.async {
                    // A purge owns all earlier callbacks, even if a new request has the same key.
                    let callbacks = self.lock.withLock { () -> [@MainActor (NSImage?) -> Void] in
                        guard self.generation == requestedGeneration else { return [] }
                        if let image, cost > 0, cost <= self.cache.maxBytes {
                            self.cache.set(key, value: image, cost: cost)
                        }
                        return self.inFlight.removeValue(forKey: key) ?? []
                    }
                    for cb in callbacks { cb(image) }
                }
            }
            return nil
        }
    }
}
