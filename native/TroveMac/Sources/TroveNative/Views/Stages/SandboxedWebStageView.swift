import AppKit
import Foundation
import Security
import SwiftUI
import WebKit

/// Asset kinds supported by Trove's offline zero-network `WKWebView` inspection sandbox.
enum SandboxedWebKind: String, Equatable, Sendable {
    case lottieJSON
    case dotLottie
    case rive
    case htmlSnippet
    case webArchive

    var requiresExternalRuntime: Bool {
        switch self {
        case .lottieJSON, .dotLottie, .rive:
            return true
        case .htmlSnippet, .webArchive:
            return false
        }
    }

    var runtimePackId: String? {
        switch self {
        case .lottieJSON, .dotLottie:
            return "lottie-web"
        case .rive:
            return "rive-wasm"
        case .htmlSnippet, .webArchive:
            return nil
        }
    }

    var displayLabel: String {
        switch self {
        case .lottieJSON: return "Lottie JSON"
        case .dotLottie: return "dotLottie"
        case .rive: return "Rive"
        case .htmlSnippet: return "HTML"
        case .webArchive: return "WebArchive"
        }
    }

    var sfSymbol: String {
        switch self {
        case .lottieJSON, .dotLottie: return "sparkles.rectangle.stack"
        case .rive: return "wand.and.stars"
        case .htmlSnippet: return "chevron.left.forwardslash.chevron.right"
        case .webArchive: return "doc.richtext"
        }
    }
}

/// Immutable security policy for Trove's offline `WKWebView` sandbox.
///
/// Guarantees:
/// - `WKWebsiteDataStore.nonPersistent()` (zero persistent cookies / storage / caches)
/// - Zero `loadFileURL` usage; all assets served read-only through `trove-sandbox://asset/<perLoadRandomToken>/...`
/// - Both `staticCSP` and `interactiveCSP` hard-enforce `connect-src 'none'`, `frame-src 'none'`, `object-src 'none'`
/// - `WKContentRuleList` hard-blocks all `http`, `https`, `ws`, `wss`, `ftp`, and `file` traffic (fail-closed!)
enum SandboxedWebPolicy {
    static let schemeName = "trove-sandbox"
    static let virtualHost = "asset"

    /// Zero-script, zero-network CSP for HTML snippets, MHTML & WebArchive snapshots.
    static let staticCSP: String =
        "default-src 'none'; " +
        "img-src trove-sandbox: data:; " +
        "style-src 'unsafe-inline' trove-sandbox:; " +
        "font-src trove-sandbox: data:; " +
        "media-src trove-sandbox:; " +
        "script-src 'none'; " +
        "connect-src 'none'; " +
        "frame-src 'none'; " +
        "object-src 'none'; " +
        "base-uri 'none'; " +
        "form-action 'none';"

    /// Zero-network CSP for local on-demand Lottie JS / Rive WASM runtimes (loaded from `STATE_DIR/runtimes/`).
    /// Animation payloads & WASM bytes are pre-delivered via read-only `trove-sandbox:` script bundles,
    /// keeping `connect-src 'none'` strictly enforced with zero `fetch`/`XHR`/`WebSocket` surface.
    static let interactiveCSP: String =
        "default-src 'none'; " +
        "script-src trove-sandbox: 'wasm-unsafe-eval'; " +
        "style-src 'unsafe-inline' trove-sandbox:; " +
        "img-src trove-sandbox: data: blob:; " +
        "font-src trove-sandbox: data:; " +
        "media-src trove-sandbox: blob:; " +
        "worker-src trove-sandbox: blob:; " +
        "connect-src 'none'; " +
        "frame-src 'none'; " +
        "object-src 'none'; " +
        "base-uri 'none'; " +
        "form-action 'none';"

    /// WebKit `WKContentRuleList` JSON rules hard-blocking all external & file network schemes
    /// (`http`, `https`, `ws`, `wss`, `ftp`, `file`). Uses simple finite-automaton prefixes guaranteed
    /// to compile across all macOS WebKit builds.
    static let blockedNetworkRuleJSON: String = """
    [
      { "trigger": { "url-filter": "^http:" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "^https:" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "^ws:" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "^wss:" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "^ftp:" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "^file:" }, "action": { "type": "block" } }
    ]
    """

    static func csp(for kind: SandboxedWebKind) -> String {
        kind.requiresExternalRuntime ? interactiveCSP : staticCSP
    }

    /// Generates a cryptographically random 128-bit per-load path token.
    static func generateLoadToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// Only `http`/`https` links with a non-empty host may be offered to open in the user's external browser.
    static func isSafeExternalBrowserURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty
        else { return false }
        return true
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }
}

// MARK: - Local On-Demand External Runtime Resolver (`STATE_DIR/runtimes/`, Zero App-Bundle Bloat)

private struct ResolvedLocalRuntime: Equatable, Sendable {
    let packId: String
    let scriptURL: URL
    let wasmURL: URL?
}

private enum SandboxedRuntimeResolver {
    static func runtimeDir(for packId: String) -> URL {
        AIModelManager.runtimesRootDir
            .appendingPathComponent(packId, isDirectory: true)
            .appendingPathComponent("compiled", isDirectory: true)
    }

    static func resolve(for kind: SandboxedWebKind) -> ResolvedLocalRuntime? {
        guard let packId = kind.runtimePackId else { return nil }
        let root = AIModelManager.runtimesRootDir
        let fm = FileManager.default

        let candidateDirs: [URL] = [
            root.appendingPathComponent(packId, isDirectory: true).appendingPathComponent("compiled", isDirectory: true),
            root.appendingPathComponent(packId, isDirectory: true),
            root.appendingPathComponent(kind == .rive ? "rive" : "lottie", isDirectory: true),
        ]

        switch kind {
        case .lottieJSON, .dotLottie:
            let names = ["lottie.min.js", "lottie.js", "lottie_svg.min.js", "lottie_canvas.min.js", "dotlottie.min.js"]
            for dir in candidateDirs {
                for name in names {
                    let u = dir.appendingPathComponent(name)
                    if isReadableNonEmptyFile(u, fm: fm) {
                        return ResolvedLocalRuntime(packId: packId, scriptURL: u, wasmURL: nil)
                    }
                }
            }
            return nil

        case .rive:
            let jsNames = ["rive.min.js", "rive.js", "rive-canvas.min.js", "rive-canvas.js"]
            let wasmNames = ["rive.wasm", "rive_fallback.wasm"]
            for dir in candidateDirs {
                var foundJS: URL?
                for name in jsNames {
                    let u = dir.appendingPathComponent(name)
                    if isReadableNonEmptyFile(u, fm: fm) {
                        foundJS = u
                        break
                    }
                }
                guard let js = foundJS else { continue }
                var foundWasm: URL?
                for name in wasmNames {
                    let u = dir.appendingPathComponent(name)
                    if isReadableNonEmptyFile(u, fm: fm) {
                        foundWasm = u
                        break
                    }
                }
                if let wasm = foundWasm {
                    return ResolvedLocalRuntime(packId: packId, scriptURL: js, wasmURL: wasm)
                }
            }
            return nil

        case .htmlSnippet, .webArchive:
            return nil
        }
    }

    /// Copies user-selected local runtime files (`.js`, `.mjs`, `.wasm`) into `<STATE_DIR>/runtimes/<packId>/compiled/`.
    /// Never accesses the network.
    static func importLocalRuntime(urls: [URL], for kind: SandboxedWebKind) throws -> Bool {
        guard let packId = kind.runtimePackId else { return false }
        let destDir = TrovePaths.ensureDirectory(runtimeDir(for: packId))
        let fm = FileManager.default
        let allowedExts: Set<String> = ["js", "mjs", "wasm", "json"]

        var copiedCount = 0
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if let children = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey]) {
                    for child in children {
                        let ext = child.pathExtension.lowercased()
                        guard allowedExts.contains(ext) else { continue }
                        let dst = destDir.appendingPathComponent(child.lastPathComponent)
                        if fm.fileExists(atPath: dst.path) { try? fm.removeItem(at: dst) }
                        try fm.copyItem(at: child, to: dst)
                        copiedCount += 1
                    }
                }
            } else {
                let ext = url.pathExtension.lowercased()
                guard allowedExts.contains(ext) else { continue }
                let dst = destDir.appendingPathComponent(url.lastPathComponent)
                if fm.fileExists(atPath: dst.path) { try? fm.removeItem(at: dst) }
                try fm.copyItem(at: url, to: dst)
                copiedCount += 1
            }
        }
        return copiedCount > 0 && resolve(for: kind) != nil
    }

    private static func isReadableNonEmptyFile(_ url: URL, fm: FileManager) -> Bool {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let sz = attrs[.size] as? Int64,
              sz > 64,
              sz <= 32 * 1024 * 1024
        else { return false }
        return fm.isReadableFile(atPath: url.path)
    }
}

// MARK: - Pure-Swift Motion Metadata & Still-Frame Probe (Backed by ZipEmbeddedDecoder SSoT)

private struct DotLottieImageResource: Sendable {
    let relPath: String
    let fileName: String
    let data: Data
    let mime: String
}

private struct LottieLayerSummary: Identifiable, Sendable {
    let id: Int
    let name: String
    let kindLabel: String
    let inFrame: Double?
    let outFrame: Double?
}

private struct ProbedMotionAsset: @unchecked Sendable {
    let formatName: String
    let width: Int?
    let height: Int?
    let fps: Double?
    let frameCount: Double?
    let durationSec: Double?
    let layerCount: Int?
    let assetCount: Int?
    let versionString: String?
    let fileSizeBytes: Int64
    let stillPreviewImage: NSImage?
    let animationJSONData: Data?
    let dotLottieImages: [DotLottieImageResource]
    var lottieLayers: [LottieLayerSummary] = []
    var lottieColors: [String] = []
}

private enum PureSwiftMotionProbe {
    private static let maxInspectBytes: Int64 = 32 * 1024 * 1024
    private static let maxZipEntryBytes: Int = 16 * 1024 * 1024

    static func probe(path: String, kind: SandboxedWebKind) -> ProbedMotionAsset {
        let fm = FileManager.default
        let fileSize = ((try? fm.attributesOfItem(atPath: path))?[.size] as? Int64) ?? 0
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        guard !path.isEmpty,
              !ICloudPlatformService.isDataless(path: path),
              fileSize > 0,
              fileSize <= maxInspectBytes
        else {
            return emptyProbe(formatName: kind.displayLabel, size: fileSize)
        }

        // Honest lightweight probe for binary proprietary motion formats (.svga / .pag)
        if ext == "svga" {
            return probeSVGA(path: path, fileSize: fileSize)
        }
        if ext == "pag" {
            return probePAG(path: path, fileSize: fileSize)
        }

        switch kind {
        case .lottieJSON:
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
                return emptyProbe(formatName: kind.displayLabel, size: fileSize)
            }
            return probeLottieJSON(data: data, fileSize: fileSize, formatName: "Lottie JSON", images: [])

        case .dotLottie:
            return probeDotLottie(path: path, fileSize: fileSize)

        case .rive:
            return probeRive(path: path, fileSize: fileSize)

        case .htmlSnippet, .webArchive:
            return emptyProbe(formatName: ext == "mhtml" || ext == "mht" ? "MHTML" : kind.displayLabel, size: fileSize)
        }
    }

    private static func emptyProbe(formatName: String, size: Int64) -> ProbedMotionAsset {
        ProbedMotionAsset(
            formatName: formatName,
            width: nil, height: nil, fps: nil, frameCount: nil,
            durationSec: nil, layerCount: nil, assetCount: nil,
            versionString: nil, fileSizeBytes: size,
            stillPreviewImage: nil, animationJSONData: nil,
            dotLottieImages: []
        )
    }

    private static func probeLottieJSON(
        data: Data,
        fileSize: Int64,
        formatName: String,
        images: [DotLottieImageResource]
    ) -> ProbedMotionAsset {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ProbedMotionAsset(
                formatName: formatName,
                width: nil, height: nil, fps: nil, frameCount: nil,
                durationSec: nil, layerCount: nil, assetCount: nil,
                versionString: nil, fileSizeBytes: fileSize,
                stillPreviewImage: nil, animationJSONData: data,
                dotLottieImages: images
            )
        }
        let w = (obj["w"] as? NSNumber)?.intValue
        let h = (obj["h"] as? NSNumber)?.intValue
        let fr = (obj["fr"] as? NSNumber)?.doubleValue
        let ip = (obj["ip"] as? NSNumber)?.doubleValue ?? 0
        let op = (obj["op"] as? NSNumber)?.doubleValue
        let frames: Double? = op.map { max(0, $0 - ip) }
        let dur: Double? = {
            guard let f = frames, let fps = fr, fps > 0 else { return nil }
            return f / fps
        }()
        let rawLayers = obj["layers"] as? [[String: Any]]
        let layers = rawLayers?.count
        let assets = obj["assets"] as? [[String: Any]]
        let version = obj["v"] as? String

        var layerSummaries: [LottieLayerSummary] = []
        var extractedHexes: [String] = []
        var seenHex = Set<String>()

        func recordColor(_ r: Double, _ g: Double, _ b: Double) {
            guard extractedHexes.count < 16 else { return }
            let scale = (r > 1.0 || g > 1.0 || b > 1.0) ? (1.0 / 255.0) : 1.0
            let rgb = DesignAtomColorMath.RGB(
                r: max(0, min(1, r * scale)),
                g: max(0, min(1, g * scale)),
                b: max(0, min(1, b * scale))
            )
            let hex = DesignAtomColorMath.formatHex(rgb)
            if seenHex.insert(hex).inserted {
                extractedHexes.append(hex)
            }
        }

        func walkShapes(_ items: [[String: Any]]) {
            guard extractedHexes.count < 16 else { return }
            for item in items {
                let ty = (item["ty"] as? String) ?? ""
                if (ty == "fl" || ty == "st"),
                   let cDict = item["c"] as? [String: Any]
                {
                    if let arr = cDict["k"] as? [NSNumber], arr.count >= 3 {
                        recordColor(arr[0].doubleValue, arr[1].doubleValue, arr[2].doubleValue)
                    } else if let kfArr = cDict["k"] as? [[String: Any]],
                              let firstKF = kfArr.first,
                              let startArr = firstKF["s"] as? [NSNumber], startArr.count >= 3
                    {
                        recordColor(startArr[0].doubleValue, startArr[1].doubleValue, startArr[2].doubleValue)
                    }
                } else if let nested = item["it"] as? [[String: Any]] {
                    walkShapes(nested)
                }
            }
        }

        func lottieLayerKindName(_ ty: Int) -> String {
            switch ty {
            case 0: return "Precomp"
            case 1: return "Solid"
            case 2: return "Image"
            case 3: return "Null"
            case 4: return "Shape"
            case 5: return "Text"
            case 6: return "Audio"
            case 13: return "Camera"
            default: return "Layer \(ty)"
            }
        }

        if let rawLayers {
            for (idx, layer) in rawLayers.enumerated() {
                let ty = (layer["ty"] as? NSNumber)?.intValue ?? -1
                if idx < 24 {
                    let nm = (layer["nm"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    layerSummaries.append(LottieLayerSummary(
                        id: idx,
                        name: (nm?.isEmpty == false) ? nm! : "Layer #\(idx + 1)",
                        kindLabel: lottieLayerKindName(ty),
                        inFrame: (layer["ip"] as? NSNumber)?.doubleValue,
                        outFrame: (layer["op"] as? NSNumber)?.doubleValue
                    ))
                }
                if let sc = layer["sc"] as? String, let rgb = DesignAtomColorMath.parseHex(sc) {
                    recordColor(rgb.r, rgb.g, rgb.b)
                }
                if let shapes = layer["shapes"] as? [[String: Any]] {
                    walkShapes(shapes)
                }
            }
        }

        var stillImg: NSImage? = nil
        if let assets {
            for asset in assets {
                if let p = asset["p"] as? String, p.hasPrefix("data:image/"),
                   let commaIdx = p.firstIndex(of: ",")
                {
                    let b64 = String(p[p.index(after: commaIdx)...])
                    if let imgData = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
                       let cg = MediaImageDecoder.loadCGImage(fromData: imgData, maxPixelSize: 1024)
                    {
                        stillImg = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                        break
                    }
                }
                if let nestedLayers = asset["layers"] as? [[String: Any]] {
                    for nl in nestedLayers {
                        if let shapes = nl["shapes"] as? [[String: Any]] {
                            walkShapes(shapes)
                        }
                    }
                }
            }
        }

        return ProbedMotionAsset(
            formatName: formatName,
            width: w,
            height: h,
            fps: fr,
            frameCount: frames,
            durationSec: dur,
            layerCount: layers,
            assetCount: assets?.count,
            versionString: version,
            fileSizeBytes: fileSize,
            stillPreviewImage: stillImg,
            animationJSONData: data,
            dotLottieImages: images,
            lottieLayers: layerSummaries,
            lottieColors: extractedHexes
        )
    }

    /// Bounded read-only ZIP inspection for `.lottie` (dotLottie) packages backed by `ZipEmbeddedDecoder` SSoT.
    /// Extracts both the primary animation JSON and any external `images/*` raster assets for sandboxed playback.
    private static func probeDotLottie(path: String, fileSize: Int64) -> ProbedMotionAsset {
        guard !ICloudPlatformService.isDataless(path: path),
              let reader = try? ZipArchiveReader(url: URL(fileURLWithPath: path), maxEntries: 512)
        else {
            return emptyProbe(formatName: "dotLottie", size: fileSize)
        }
        let safeFiles = reader.entries.filter { !$0.isDir && !$0.isSymlink && !$0.isEncrypted }

        var animJSON: Data?
        var stillImg: NSImage?
        var extractedImages: [DotLottieImageResource] = []

        // Prefer manifest.json-referenced animation or animations/*.json
        if let animEntry = safeFiles.first(where: {
            let lower = $0.name.lowercased()
            return lower.hasSuffix(".json") && lower != "manifest.json" && lower.contains("animation")
        }) ?? safeFiles.first(where: {
            let lower = $0.name.lowercased()
            return lower.hasSuffix(".json") && lower != "manifest.json"
        }) {
            animJSON = try? reader.extract(animEntry, maxBytes: maxZipEntryBytes)
        }

        // Mount external raster assets (`images/*`, `i/*`, `previews/*`) up to 128 images / 4 MiB each
        for entry in safeFiles where extractedImages.count < 128 {
            let lower = entry.name.lowercased()
            let ext = URL(fileURLWithPath: lower).pathExtension
            guard let mime = Self.imageMime(for: ext) else { continue }
            guard let imgData = try? reader.extract(entry, maxBytes: 4 * 1024 * 1024) else { continue }
            if stillImg == nil,
               let cg = MediaImageDecoder.loadCGImage(fromData: imgData, maxPixelSize: 1024)
            {
                stillImg = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            extractedImages.append(DotLottieImageResource(
                relPath: entry.name,
                fileName: URL(fileURLWithPath: entry.name).lastPathComponent,
                data: imgData,
                mime: mime
            ))
        }

        if let animJSON {
            let parsed = probeLottieJSON(data: animJSON, fileSize: fileSize, formatName: "dotLottie", images: extractedImages)
            return ProbedMotionAsset(
                formatName: "dotLottie",
                width: parsed.width,
                height: parsed.height,
                fps: parsed.fps,
                frameCount: parsed.frameCount,
                durationSec: parsed.durationSec,
                layerCount: parsed.layerCount,
                assetCount: parsed.assetCount,
                versionString: parsed.versionString,
                fileSizeBytes: fileSize,
                stillPreviewImage: stillImg ?? parsed.stillPreviewImage,
                animationJSONData: animJSON,
                dotLottieImages: extractedImages,
                lottieLayers: parsed.lottieLayers,
                lottieColors: parsed.lottieColors
            )
        }

        return ProbedMotionAsset(
            formatName: "dotLottie",
            width: nil, height: nil, fps: nil, frameCount: nil,
            durationSec: nil, layerCount: nil, assetCount: nil,
            versionString: nil, fileSizeBytes: fileSize,
            stillPreviewImage: stillImg, animationJSONData: nil,
            dotLottieImages: extractedImages
        )
    }

    private static func probeRive(path: String, fileSize: Int64) -> ProbedMotionAsset {
        var ver: String? = nil
        if !ICloudPlatformService.isDataless(path: path),
           let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        {
            defer { try? fh.close() }
            if let hdr = try? fh.read(upToCount: 16), hdr.count >= 6 {
                let magic = String(bytes: hdr.prefix(4), encoding: .ascii)
                if magic == "RIVE" {
                    let major = hdr[hdr.startIndex + 4]
                    let minor = hdr[hdr.startIndex + 5]
                    ver = "v\(major).\(minor)"
                }
            }
        }
        return ProbedMotionAsset(
            formatName: "Rive",
            width: nil, height: nil, fps: nil, frameCount: nil,
            durationSec: nil, layerCount: nil, assetCount: nil,
            versionString: ver, fileSizeBytes: fileSize,
            stillPreviewImage: nil, animationJSONData: nil,
            dotLottieImages: []
        )
    }

    private static func probeSVGA(path: String, fileSize: Int64) -> ProbedMotionAsset {
        var ver = "SVGA"
        if !ICloudPlatformService.isDataless(path: path),
           let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        {
            defer { try? fh.close() }
            if let hdr = try? fh.read(upToCount: 4), hdr.count >= 2 {
                if hdr[0] == 0x50 && hdr[1] == 0x4B {
                    ver = "SVGA 1.x (ZIP)"
                } else if hdr[0] == 0x78 && (hdr[1] == 0x9C || hdr[1] == 0xDA || hdr[1] == 0x01) {
                    ver = "SVGA 2.x (zlib Protobuf)"
                }
            }
        }
        return ProbedMotionAsset(
            formatName: "SVGA",
            width: nil, height: nil, fps: nil, frameCount: nil,
            durationSec: nil, layerCount: nil, assetCount: nil,
            versionString: ver, fileSizeBytes: fileSize,
            stillPreviewImage: nil, animationJSONData: nil,
            dotLottieImages: []
        )
    }

    private static func probePAG(path: String, fileSize: Int64) -> ProbedMotionAsset {
        var ver = "PAG"
        if !ICloudPlatformService.isDataless(path: path),
           let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        {
            defer { try? fh.close() }
            if let hdr = try? fh.read(upToCount: 8), hdr.count >= 4 {
                if hdr[0] == 0x50 && hdr[1] == 0x41 && hdr[2] == 0x47 { // "PAG"
                    ver = "PAG v\(hdr[3])"
                }
            }
        }
        return ProbedMotionAsset(
            formatName: "PAG",
            width: nil, height: nil, fps: nil, frameCount: nil,
            durationSec: nil, layerCount: nil, assetCount: nil,
            versionString: ver, fileSizeBytes: fileSize,
            stillPreviewImage: nil, animationJSONData: nil,
            dotLottieImages: []
        )
    }

    private static func imageMime(for ext: String) -> String? {
        switch ext {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "avif": return "image/avif"
        default: return nil
        }
    }
}

// MARK: - MHTML (RFC 2557 MIME Multipart) Parser

private enum MHTMLArchiveParser {
    struct ParsedMHTML {
        let html: String
        let mainURL: String?
        let resources: [(relPath: String, data: Data, mime: String, contentLocation: String?, contentId: String?)]
    }

    static func looksLikeMHTML(data: Data, path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if ext == "mhtml" || ext == "mht" { return true }
        let head = String(data: data.prefix(1024), encoding: .isoLatin1)?.lowercased() ?? ""
        return head.contains("multipart/related") && (head.contains("mime-version:") || head.contains("content-type:"))
    }

    static func parse(data: Data) -> ParsedMHTML? {
        guard let rawStr = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }
        let normalized = rawStr.replacingOccurrences(of: "\r\n", with: "\n")
        guard let headerEndRange = normalized.range(of: "\n\n") else { return nil }
        let topHeaders = parseHeaders(String(normalized[..<headerEndRange.lowerBound]))
        let topCT = topHeaders["content-type"] ?? ""
        guard let boundary = extractBoundary(from: topCT), !boundary.isEmpty else { return nil }

        let body = String(normalized[headerEndRange.upperBound...])
        let delimiter = "--\(boundary)"
        let rawParts = body.components(separatedBy: delimiter)

        var mainHTML: String? = nil
        var mainURL: String? = nil
        var subResources: [(String, Data, String, String?, String?)] = []
        var resIndex = 0

        for part in rawParts.dropFirst().prefix(256) {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == "--" || trimmed.hasPrefix("--\n") { continue }
            var work = part
            if work.hasPrefix("\n") { work.removeFirst() }
            guard let split = work.range(of: "\n\n") else { continue }
            let headers = parseHeaders(String(work[..<split.lowerBound]))
            let payloadText = String(work[split.upperBound...])

            let rawCT = headers["content-type"] ?? "application/octet-stream"
            let mime = rawCT.split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces).lowercased() } ?? "application/octet-stream"
            let encoding = (headers["content-transfer-encoding"] ?? "8bit").lowercased().trimmingCharacters(in: .whitespaces)
            let contentLocation = headers["content-location"]?.trimmingCharacters(in: .whitespaces)
            let contentId = headers["content-id"]?
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))

            // Never serve scripts inside static MHTML sandbox
            if mime.contains("javascript") || mime.contains("ecmascript") { continue }

            let decodedData = decodeTransferBody(payloadText, encoding: encoding)
            guard decodedData.count <= 4 * 1024 * 1024 else { continue }

            if mainHTML == nil && (mime.contains("text/html") || mime.contains("application/xhtml")) {
                mainHTML = String(data: decodedData, encoding: .utf8)
                    ?? String(data: decodedData, encoding: .isoLatin1)
                mainURL = contentLocation
            } else {
                let rel = "res/m_\(resIndex)"
                resIndex += 1
                subResources.append((rel, decodedData, mime, contentLocation, contentId))
            }
        }

        guard let mainHTML else { return nil }
        return ParsedMHTML(html: mainHTML, mainURL: mainURL, resources: subResources)
    }

    private static func parseHeaders(_ block: String) -> [String: String] {
        var out: [String: String] = [:]
        var lastKey: String? = nil
        for line in block.components(separatedBy: "\n") {
            if (line.hasPrefix(" ") || line.hasPrefix("\t")), let k = lastKey {
                out[k] = (out[k] ?? "") + " " + line.trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                out[k] = v
                lastKey = k
            }
        }
        return out
    }

    private static let boundaryRegex = try? NSRegularExpression(
        pattern: #"boundary\s*=\s*(?:"([^"]+)"|([^\s;]+))"#,
        options: [.caseInsensitive]
    )

    private static func extractBoundary(from contentType: String) -> String? {
        guard let re = boundaryRegex else {
            return nil
        }
        let ns = contentType as NSString
        guard let m = re.firstMatch(in: contentType, range: NSRange(location: 0, length: ns.length)) else { return nil }
        if m.range(at: 1).location != NSNotFound { return ns.substring(with: m.range(at: 1)) }
        if m.range(at: 2).location != NSNotFound { return ns.substring(with: m.range(at: 2)) }
        return nil
    }

    private static func decodeTransferBody(_ text: String, encoding: String) -> Data {
        if encoding == "base64" {
            let cleaned = text.filter { !$0.isWhitespace }
            return Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters) ?? Data()
        }
        if encoding == "quoted-printable" {
            return decodeQuotedPrintable(text)
        }
        return Data(text.utf8)
    }

    private static func decodeQuotedPrintable(_ input: String) -> Data {
        let bytes = Array(input.utf8)
        var out = Data()
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x3D { // '='
                if i + 1 < bytes.count && bytes[i + 1] == 0x0A { // soft line break =\n
                    i += 2
                    continue
                }
                if i + 2 < bytes.count && bytes[i + 1] == 0x0D && bytes[i + 2] == 0x0A {
                    i += 3
                    continue
                }
                if i + 2 < bytes.count,
                   let hi = hexVal(bytes[i + 1]),
                   let lo = hexVal(bytes[i + 2])
                {
                    out.append((hi << 4) | lo)
                    i += 3
                    continue
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return out
    }

    private static func hexVal(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39: return b - 0x30
        case 0x41...0x46: return b - 0x41 + 10
        case 0x61...0x66: return b - 0x61 + 10
        default: return nil
        }
    }
}

// MARK: - Virtual Read-Only Sandbox Payload Builder (`trove-sandbox://asset/<token>/...`)

private struct SandboxedVirtualSite: Sendable {
    let token: String
    let csp: String
    let allowsJS: Bool
    let resources: [String: (data: Data, mime: String)] // normalized relative path e.g. "index.html"

    var indexURL: URL {
        URL(string: "\(SandboxedWebPolicy.schemeName)://\(SandboxedWebPolicy.virtualHost)/\(token)/index.html")!
    }
}

private enum SandboxedVirtualSiteBuilder {
    private static let maxDocumentBytes = 16 * 1024 * 1024

    static func buildStaticDocument(assetPath: String, kind: SandboxedWebKind) -> SandboxedVirtualSite? {
        guard !assetPath.isEmpty,
              !ICloudPlatformService.isDataless(path: assetPath),
              let attrs = try? FileManager.default.attributesOfItem(atPath: assetPath),
              let sz = attrs[.size] as? Int64,
              sz > 0, sz <= Int64(maxDocumentBytes),
              let rawData = try? Data(contentsOf: URL(fileURLWithPath: assetPath))
        else { return nil }

        let token = SandboxedWebPolicy.generateLoadToken()
        let basePrefix = "\(SandboxedWebPolicy.schemeName)://\(SandboxedWebPolicy.virtualHost)/\(token)"
        let csp = SandboxedWebPolicy.staticCSP
        var resources: [String: (Data, String)] = [:]

        // Check MHTML first (handles .mhtml / .mht even when routed under .htmlSnippet)
        if MHTMLArchiveParser.looksLikeMHTML(data: rawData, path: assetPath),
           let parsed = MHTMLArchiveParser.parse(data: rawData)
        {
            let mainURLObj = parsed.mainURL.flatMap(URL.init(string:))
            var urlRewriteMap: [(orig: String, sandbox: String)] = []
            var cssEntries: [(relPath: String, data: Data, mime: String, origURL: String?)] = []

            for sub in parsed.resources {
                let sandboxURL = "\(basePrefix)/\(sub.relPath)"
                if let loc = sub.contentLocation, !loc.isEmpty {
                    appendRewriteVariants(origURL: loc, mainURL: mainURLObj, sandboxURL: sandboxURL, into: &urlRewriteMap)
                }
                if let cid = sub.contentId, !cid.isEmpty {
                    urlRewriteMap.append(("cid:\(cid)", sandboxURL))
                }
                if sub.mime.contains("text/css") {
                    cssEntries.append((sub.relPath, sub.data, sub.mime, sub.contentLocation))
                } else {
                    resources[sub.relPath] = (sub.data, sub.mime)
                }
            }
            // Rewrite CSS url(...) references inside subresource stylesheets
            for css in cssEntries {
                let rewritten = rewriteCSSSubresource(css.data, cssBaseURL: css.origURL.flatMap(URL.init(string:)), rewrites: urlRewriteMap)
                resources[css.relPath] = (rewritten, css.mime)
            }
            let rewrittenHTML = applyURLRewrites(to: parsed.html, rewrites: urlRewriteMap)
            let cleaned = stripActiveTags(from: rewrittenHTML)
            let wrapped = wrapStaticHTML(cleaned, csp: csp)
            resources["index.html"] = (Data(wrapped.utf8), "text/html; charset=utf-8")
            return SandboxedVirtualSite(token: token, csp: csp, allowsJS: false, resources: resources)
        }

        switch kind {
        case .htmlSnippet:
            let htmlText = String(data: rawData, encoding: .utf8)
                ?? String(data: rawData, encoding: .isoLatin1)
                ?? ""
            let cleaned = stripActiveTags(from: htmlText)
            let wrapped = wrapStaticHTML(cleaned, csp: csp)
            resources["index.html"] = (Data(wrapped.utf8), "text/html; charset=utf-8")

        case .webArchive:
            guard let plist = (try? PropertyListSerialization.propertyList(from: rawData, options: [], format: nil)) as? [String: Any],
                  let mainRes = plist["WebMainResource"] as? [String: Any],
                  let mainData = mainRes["WebResourceData"] as? Data
            else {
                return nil
            }
            let mainMime = (mainRes["WebResourceMIMEType"] as? String) ?? "text/html"
            let mainURLObj = (mainRes["WebResourceURL"] as? String).flatMap(URL.init(string:))
            var urlRewriteMap: [(orig: String, sandbox: String)] = []
            var cssEntries: [(relPath: String, data: Data, mime: String, origURL: String?)] = []
            var subIdx = 0

            func collectSubresources(from dict: [String: Any], depth: Int) {
                guard depth < 4, subIdx < 256 else { return }
                if let subresources = dict["WebSubresources"] as? [[String: Any]] {
                    for sub in subresources where subIdx < 256 {
                        guard let sData = sub["WebResourceData"] as? Data,
                              sData.count <= 4 * 1024 * 1024,
                              let sURL = sub["WebResourceURL"] as? String
                        else { continue }
                        let sMime = ((sub["WebResourceMIMEType"] as? String) ?? "application/octet-stream").lowercased()
                        if sMime.contains("javascript") || sMime.contains("ecmascript") { continue }
                        let relPath = "res/r_\(subIdx)"
                        subIdx += 1
                        let sandboxURL = "\(basePrefix)/\(relPath)"
                        appendRewriteVariants(origURL: sURL, mainURL: mainURLObj, sandboxURL: sandboxURL, into: &urlRewriteMap)
                        if sMime.contains("text/css") {
                            cssEntries.append((relPath, sData, sMime, sURL))
                        } else {
                            resources[relPath] = (sData, sMime)
                        }
                    }
                }
                if let subframes = dict["WebSubframeArchives"] as? [[String: Any]] {
                    for sf in subframes {
                        collectSubresources(from: sf, depth: depth + 1)
                    }
                }
            }
            collectSubresources(from: plist, depth: 0)

            for css in cssEntries {
                let rewritten = rewriteCSSSubresource(css.data, cssBaseURL: css.origURL.flatMap(URL.init(string:)), rewrites: urlRewriteMap)
                resources[css.relPath] = (rewritten, css.mime)
            }

            if mainMime.lowercased().contains("html") {
                let htmlText = String(data: mainData, encoding: .utf8)
                    ?? String(data: mainData, encoding: .isoLatin1)
                    ?? ""
                let rewritten = applyURLRewrites(to: htmlText, rewrites: urlRewriteMap)
                let cleaned = stripActiveTags(from: rewritten)
                let wrapped = wrapStaticHTML(cleaned, csp: csp)
                resources["index.html"] = (Data(wrapped.utf8), "text/html; charset=utf-8")
            } else {
                resources["index.html"] = (mainData, mainMime)
            }

        case .lottieJSON, .dotLottie, .rive:
            return nil
        }

        return SandboxedVirtualSite(token: token, csp: csp, allowsJS: false, resources: resources)
    }

    private static func appendRewriteVariants(
        origURL: String,
        mainURL: URL?,
        sandboxURL: String,
        into map: inout [(orig: String, sandbox: String)]
    ) {
        map.append((origURL, sandboxURL))
        if origURL.contains("&") {
            map.append((origURL.replacingOccurrences(of: "&", with: "&amp;"), sandboxURL))
        }
        if let u = URL(string: origURL) {
            if let main = mainURL, main.host?.lowercased() == u.host?.lowercased() {
                let pathAndQuery = u.query.map { "\(u.path)?\($0)" } ?? u.path
                if pathAndQuery.hasPrefix("/") && pathAndQuery.count > 1 {
                    map.append((pathAndQuery, sandboxURL))
                    if pathAndQuery.contains("&") {
                        map.append((pathAndQuery.replacingOccurrences(of: "&", with: "&amp;"), sandboxURL))
                    }
                }
            }
        }
    }

    private static func applyURLRewrites(to text: String, rewrites: [(orig: String, sandbox: String)]) -> String {
        // Sort longest-first so full URLs rewrite before shorter relative path prefixes
        let sorted = rewrites.sorted { $0.orig.count > $1.orig.count }
        var out = text
        for pair in sorted where !pair.orig.isEmpty {
            out = out.replacingOccurrences(of: pair.orig, with: pair.sandbox)
        }
        return out
    }

    private static let cssUrlRegex = try? NSRegularExpression(
        pattern: #"url\(\s*(['"]?)([^'")]+)\1\s*\)"#,
        options: [.caseInsensitive]
    )

    private static func rewriteCSSSubresource(
        _ cssData: Data,
        cssBaseURL: URL?,
        rewrites: [(orig: String, sandbox: String)]
    ) -> Data {
        guard var cssText = String(data: cssData, encoding: .utf8) ?? String(data: cssData, encoding: .isoLatin1) else {
            return cssData
        }
        let lookup = Dictionary(rewrites.map { ($0.orig, $0.sandbox) }, uniquingKeysWith: { first, _ in first })
        if let re = cssUrlRegex {
            let ns = cssText as NSString
            let matches = re.matches(in: cssText, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() where m.numberOfRanges > 2 {
                let rawRef = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                if rawRef.isEmpty || rawRef.hasPrefix("data:") || rawRef.hasPrefix("trove-sandbox:") { continue }
                var replacement: String? = lookup[rawRef]
                if replacement == nil, let cssBaseURL, let resolved = URL(string: rawRef, relativeTo: cssBaseURL)?.absoluteURL.absoluteString {
                    replacement = lookup[resolved]
                }
                if let replacement, let fullRange = Range(m.range, in: cssText) {
                    cssText.replaceSubrange(fullRange, with: "url(\"\(replacement)\")")
                }
            }
        }
        cssText = applyURLRewrites(to: cssText, rewrites: rewrites)
        return Data(cssText.utf8)
    }

    static func buildInteractiveRuntime(
        assetPath: String,
        kind: SandboxedWebKind,
        runtime: ResolvedLocalRuntime,
        probed: ProbedMotionAsset
    ) -> SandboxedVirtualSite? {
        guard let runtimeJS = try? Data(contentsOf: runtime.scriptURL), !runtimeJS.isEmpty else {
            return nil
        }
        let token = SandboxedWebPolicy.generateLoadToken()
        let base = "\(SandboxedWebPolicy.schemeName)://\(SandboxedWebPolicy.virtualHost)/\(token)"
        let csp = SandboxedWebPolicy.interactiveCSP
        var resources: [String: (Data, String)] = [:]
        resources["runtime.js"] = (runtimeJS, "application/javascript; charset=utf-8")

        switch kind {
        case .lottieJSON, .dotLottie:
            let jsonData: Data
            if let pre = probed.animationJSONData {
                jsonData = pre
            } else if kind == .lottieJSON,
                      !ICloudPlatformService.isDataless(path: assetPath),
                      let d = try? Data(contentsOf: URL(fileURLWithPath: assetPath))
            {
                jsonData = d
            } else {
                return nil
            }
            // Mount external dotLottie images into `site.resources` (both `images/<file>` and original relPath)
            for img in probed.dotLottieImages {
                resources[img.relPath] = (img.data, img.mime)
                let canonicalImgPath = "images/\(img.fileName)"
                if resources[canonicalImgPath] == nil {
                    resources[canonicalImgPath] = (img.data, img.mime)
                }
            }
            let payloadB64 = jsonData.base64EncodedString()
            let assetsBaseURL = "\(base)/images/"
            let bootstrapJS = """
            window.__TROVE_LOTTIE_B64__ = "\(payloadB64)";
            (function() {
              function b64ToText(b64) {
                var bin = atob(b64);
                var bytes = new Uint8Array(bin.length);
                for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
                return new TextDecoder('utf-8').decode(bytes);
              }
              var container = document.getElementById('stage');
              var status = document.getElementById('status');
              try {
                var data = JSON.parse(b64ToText(window.__TROVE_LOTTIE_B64__));
                if (data && Array.isArray(data.assets)) {
                  for (var a = 0; a < data.assets.length; a++) {
                    var asset = data.assets[a];
                    if (asset && typeof asset.p === 'string' && !asset.p.startsWith('data:')) {
                      asset.u = "\(assetsBaseURL)";
                    }
                  }
                }
                if (window.lottie && typeof window.lottie.loadAnimation === 'function') {
                  var anim = window.lottie.loadAnimation({
                    container: container,
                    renderer: 'svg',
                    loop: true,
                    autoplay: true,
                    assetsPath: "\(assetsBaseURL)",
                    animationData: data
                  });
                  window.__troveAnim = anim;
                  var lastEmit = 0;
                  anim.addEventListener('enterFrame', function(ev) {
                    var now = performance.now();
                    if (now - lastEmit < 65) return;
                    lastEmit = now;
                    try {
                      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.troveAnimProgress) {
                        window.webkit.messageHandlers.troveAnimProgress.postMessage({
                          frame: anim.currentFrame || 0,
                          totalFrames: anim.totalFrames || 0
                        });
                      }
                    } catch (_) {}
                  });
                  status.style.display = 'none';
                } else {
                  status.textContent = 'Lottie runtime loaded without global lottie.loadAnimation.';
                }
              } catch (e) {
                status.textContent = 'Sandbox render error: ' + String(e);
              }
            })();
            """
            resources["bootstrap.js"] = (Data(bootstrapJS.utf8), "application/javascript; charset=utf-8")

        case .rive:
            guard !ICloudPlatformService.isDataless(path: assetPath),
                  let wasmURL = runtime.wasmURL,
                  let wasmData = try? Data(contentsOf: wasmURL),
                  let rivData = try? Data(contentsOf: URL(fileURLWithPath: assetPath))
            else { return nil }
            let rivB64 = rivData.base64EncodedString()
            let wasmB64 = wasmData.base64EncodedString()
            let bootstrapJS = """
            window.__TROVE_RIV_B64__ = "\(rivB64)";
            window.__TROVE_WASM_B64__ = "\(wasmB64)";
            (function() {
              function b64ToBytes(b64) {
                var bin = atob(b64);
                var bytes = new Uint8Array(bin.length);
                for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
                return bytes;
              }
              var canvas = document.getElementById('rive-canvas');
              var status = document.getElementById('status');
              try {
                var rivBytes = b64ToBytes(window.__TROVE_RIV_B64__);
                var wasmBytes = b64ToBytes(window.__TROVE_WASM_B64__);
                if (window.rive && window.rive.RuntimeLoader && typeof window.rive.RuntimeLoader.setWasmUrl === 'function') {
                  var blob = new Blob([wasmBytes], { type: 'application/wasm' });
                  window.rive.RuntimeLoader.setWasmUrl(URL.createObjectURL(blob));
                }
                if (window.rive && typeof window.rive.Rive === 'function') {
                  var r = new window.rive.Rive({
                    buffer: rivBytes.buffer,
                    canvas: canvas,
                    autoplay: true,
                    onLoad: function() {
                      r.resizeDrawingSurfaceToCanvas();
                      // Auto-activate first State Machine if present (fixes frozen state-machine-only .riv assets!)
                      try {
                        var sms = r.stateMachineNames;
                        if (Array.isArray(sms) && sms.length > 0) {
                          r.play(sms[0]);
                          window.__troveRiveStateMachine = sms[0];
                        } else if (Array.isArray(r.animationNames) && r.animationNames.length > 0) {
                          r.play(r.animationNames[0]);
                        }
                        if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.troveAnimProgress) {
                          window.webkit.messageHandlers.troveAnimProgress.postMessage({
                            riveStateMachine: window.__troveRiveStateMachine || ''
                          });
                        }
                      } catch (_) {}
                      status.style.display = 'none';
                    }
                  });
                  window.__troveRive = r;
                } else {
                  status.textContent = 'Rive runtime loaded without global rive.Rive.';
                }
              } catch (e) {
                status.textContent = 'Sandbox render error: ' + String(e);
              }
            })();
            """
            resources["bootstrap.js"] = (Data(bootstrapJS.utf8), "application/javascript; charset=utf-8")

        case .htmlSnippet, .webArchive:
            return nil
        }

        let stageElement = (kind == .rive)
            ? "<canvas id=\"rive-canvas\" width=\"960\" height=\"960\"></canvas>"
            : "<div id=\"stage\"></div>"
        let indexHTML = """
        <!DOCTYPE html>
        <html>
        <head>
          <meta charset="utf-8">
          <meta http-equiv="Content-Security-Policy" content="\(csp)">
          <style>
            html, body { margin: 0; padding: 0; width: 100%; height: 100%; overflow: hidden; background: transparent; display: flex; align-items: center; justify-content: center; font-family: -apple-system, sans-serif; color: rgba(255,255,255,0.75); }
            #stage, #rive-canvas { width: 100%; height: 100%; max-width: 100%; max-height: 100%; object-fit: contain; }
            #status { position: absolute; font-size: 13px; text-align: center; padding: 12px 16px; }
          </style>
        </head>
        <body>
          \(stageElement)
          <div id="status">Loading offline sandbox…</div>
          <script src="\(base)/runtime.js"></script>
          <script src="\(base)/bootstrap.js"></script>
        </body>
        </html>
        """
        resources["index.html"] = (Data(indexHTML.utf8), "text/html; charset=utf-8")

        return SandboxedVirtualSite(token: token, csp: csp, allowsJS: true, resources: resources)
    }

    private static let activeTagStripRegexes: [NSRegularExpression] = [
        "(?is)<script\\b[^>]*>.*?</script>",
        "(?is)<iframe\\b[^>]*>.*?</iframe>",
        "(?is)<object\\b[^>]*>.*?</object>",
        "(?is)<embed\\b[^>]*>",
        "(?is)<base\\b[^>]*/?>",
        "(?is)<meta\\b[^>]*http-equiv\\s*=\\s*[\"']?refresh[\"']?[^>]*>",
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static let htmlHeadTagRegex = try? NSRegularExpression(pattern: #"(?is)<!--.*?-->|(<head\b[^>]*>)"#)

    private static func stripActiveTags(from html: String) -> String {
        activeTagStripRegexes.reduce(html) { out, re in
            let range = NSRange(location: 0, length: (out as NSString).length)
            return re.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "")
        }
    }

    private static func wrapStaticHTML(_ html: String, csp: String) -> String {
        let meta = "<meta http-equiv=\"Content-Security-Policy\" content=\"\(csp)\">"
        // Strip HTML comments when searching for real <head> tag so `<!-- <head> -->` is never matched
        if let headRe = htmlHeadTagRegex {
            let ns = html as NSString
            for m in headRe.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
                if m.range(at: 1).location != NSNotFound,
                   let r = Range(m.range(at: 1), in: html)
                {
                    var copy = html
                    copy.insert(contentsOf: "\n\(meta)\n", at: r.upperBound)
                    return copy
                }
            }
        }
        return """
        <!DOCTYPE html>
        <html>
        <head>
          <meta charset="utf-8">
          \(meta)
          <style>
            html, body { margin: 0; padding: 16px; font-family: -apple-system, BlinkMacSystemFont, sans-serif; color: #EAECEF; background: #14161B; line-height: 1.55; }
            a { color: #60A5FA; }
            img { max-width: 100%; height: auto; }
          </style>
        </head>
        <body>\(html)</body>
        </html>
        """
    }
}

// MARK: - Custom Read-Only WKURLSchemeHandler (`trove-sandbox://asset/<token>/...`)

@MainActor
private final class TroveSandboxSchemeHandler: NSObject, WKURLSchemeHandler {
    private var site: SandboxedVirtualSite
    private var activeTasks: Set<ObjectIdentifier> = []

    init(site: SandboxedVirtualSite) {
        self.site = site
        super.init()
    }

    func updateSite(_ newSite: SandboxedVirtualSite) {
        self.site = newSite
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let taskKey = ObjectIdentifier(urlSchemeTask as AnyObject)
        activeTasks.insert(taskKey)

        guard let url = urlSchemeTask.request.url,
              url.scheme?.lowercased() == SandboxedWebPolicy.schemeName,
              url.host?.lowercased() == SandboxedWebPolicy.virtualHost
        else {
            failIfActive(urlSchemeTask, key: taskKey, code: NSURLErrorUnsupportedURL)
            return
        }

        let trimmedPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parts = trimmedPath.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            failIfActive(urlSchemeTask, key: taskKey, code: NSURLErrorFileDoesNotExist)
            return
        }

        let reqToken = String(parts[0])
        let rawRelPath = String(parts[1])
        let relPath = rawRelPath.removingPercentEncoding ?? rawRelPath
        guard SandboxedWebPolicy.constantTimeEqual(reqToken, site.token),
              !relPath.isEmpty,
              !relPath.contains(".."),
              !relPath.contains("\\"),
              !relPath.contains("\0"),
              let entry = site.resources[relPath]
        else {
            failIfActive(urlSchemeTask, key: taskKey, code: NSURLErrorNoPermissionsToReadFile)
            return
        }

        let headers: [String: String] = [
            "Content-Type": entry.mime,
            "Content-Length": "\(entry.data.count)",
            "Content-Security-Policy": site.csp,
            "X-Content-Type-Options": "nosniff",
            "Referrer-Policy": "no-referrer",
            "Cache-Control": "no-store",
        ]
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            failIfActive(urlSchemeTask, key: taskKey, code: NSURLErrorCannotParseResponse)
            return
        }

        guard activeTasks.contains(taskKey) else { return }
        urlSchemeTask.didReceive(response)
        guard activeTasks.contains(taskKey) else { return }
        urlSchemeTask.didReceive(entry.data)
        guard activeTasks.contains(taskKey) else { return }
        activeTasks.remove(taskKey)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        activeTasks.remove(ObjectIdentifier(urlSchemeTask as AnyObject))
    }

    private func failIfActive(_ task: any WKURLSchemeTask, key: ObjectIdentifier, code: Int) {
        guard activeTasks.remove(key) != nil else { return }
        task.didFailWithError(NSError(domain: NSURLErrorDomain, code: code))
    }
}

// MARK: - NSViewRepresentable Offline WKWebView Host (Fail-Closed Rule List + Scrubber Bridge)

private struct SandboxedWKWebViewHost: NSViewRepresentable {
    let site: SandboxedVirtualSite
    let isPlaying: Bool
    let playbackSpeed: Double
    let isLooping: Bool
    let seekRequest: (token: UInt64, frame: Double, resumePlaying: Bool)?
    let onFrameProgress: ((Double, Double) -> Void)?
    let onRiveStateMachineDetected: ((String) -> Void)?
    let onRuleListFailure: ((String) -> Void)?
    let onRequestExternalURL: ((URL) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            site: site,
            onFrameProgress: onFrameProgress,
            onRiveStateMachineDetected: onRiveStateMachineDetected,
            onRuleListFailure: onRuleListFailure,
            onRequestExternalURL: onRequestExternalURL
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.defaultWebpagePreferences.allowsContentJavaScript = site.allowsJS
        config.setURLSchemeHandler(context.coordinator.schemeHandler, forURLScheme: SandboxedWebPolicy.schemeName)
        config.userContentController.add(context.coordinator, name: "troveAnimProgress")

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.webView = webView
        context.coordinator.pendingPlaying = isPlaying
        context.coordinator.pendingSpeed = playbackSpeed
        context.coordinator.pendingLoop = isLooping
        context.coordinator.installRulesAndLoad(site: site, in: webView)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let coord = context.coordinator
        coord.onFrameProgress = onFrameProgress
        coord.onRiveStateMachineDetected = onRiveStateMachineDetected
        coord.onRuleListFailure = onRuleListFailure
        coord.onRequestExternalURL = onRequestExternalURL
        coord.pendingPlaying = isPlaying
        coord.pendingSpeed = playbackSpeed
        coord.pendingLoop = isLooping

        if coord.loadedToken != site.token {
            coord.updateAndLoad(site: site, in: webView)
        }
        if site.allowsJS && coord.didFinishMainLoad {
            coord.applyPlaybackState(
                isPlaying: isPlaying,
                speed: playbackSpeed,
                isLooping: isLooping,
                in: webView
            )
            if let req = seekRequest, coord.lastSeekToken != req.token {
                coord.lastSeekToken = req.token
                coord.seekLottieFrame(req.frame, resumePlaying: req.resumePlaying, in: webView)
            }
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.stopLoading()
        nsView.navigationDelegate = nil
        nsView.uiDelegate = nil
        nsView.configuration.userContentController.removeScriptMessageHandler(forName: "troveAnimProgress")
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let schemeHandler: TroveSandboxSchemeHandler
        weak var webView: WKWebView?
        var loadedToken: String = ""
        var didFinishMainLoad: Bool = false
        var pendingPlaying: Bool = true
        var pendingSpeed: Double = 1.0
        var pendingLoop: Bool = true
        var lastSeekToken: UInt64 = 0
        var onFrameProgress: ((Double, Double) -> Void)?
        var onRiveStateMachineDetected: ((String) -> Void)?
        var onRuleListFailure: ((String) -> Void)?
        var onRequestExternalURL: ((URL) -> Void)?

        private var currentSite: SandboxedVirtualSite
        private var lastAppliedPlaying: Bool?
        private var lastAppliedSpeed: Double?
        private var lastAppliedLoop: Bool?

        init(
            site: SandboxedVirtualSite,
            onFrameProgress: ((Double, Double) -> Void)?,
            onRiveStateMachineDetected: ((String) -> Void)?,
            onRuleListFailure: ((String) -> Void)?,
            onRequestExternalURL: ((URL) -> Void)?
        ) {
            self.currentSite = site
            self.schemeHandler = TroveSandboxSchemeHandler(site: site)
            self.onFrameProgress = onFrameProgress
            self.onRiveStateMachineDetected = onRiveStateMachineDetected
            self.onRuleListFailure = onRuleListFailure
            self.onRequestExternalURL = onRequestExternalURL
            super.init()
        }

        func installRulesAndLoad(site: SandboxedVirtualSite, in webView: WKWebView) {
            currentSite = site
            loadedToken = site.token
            didFinishMainLoad = false
            schemeHandler.updateSite(site)
            webView.configuration.defaultWebpagePreferences.allowsContentJavaScript = site.allowsJS

            let targetURL = site.indexURL
            let controller = webView.configuration.userContentController
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "com.trove.sandbox.block-all-network.v1",
                encodedContentRuleList: SandboxedWebPolicy.blockedNetworkRuleJSON
            ) { [weak self, weak webView] ruleList, error in
                Task { @MainActor in
                    guard let self, let webView else { return }
                    // Fail-closed: refuse loading if network-blocking rule list failed to compile!
                    guard let ruleList, error == nil else {
                        self.onRuleListFailure?(
                            error?.localizedDescription
                                ?? TroveL10n.t("sandbox.err.rule_compile_failed", fallback: "离线禁网规则编译失败，沙箱已按 fail-closed 原则中止加载")
                        )
                        return
                    }
                    controller.removeAllContentRuleLists()
                    controller.add(ruleList)
                    webView.load(URLRequest(url: targetURL))
                }
            }
        }

        func updateAndLoad(site: SandboxedVirtualSite, in webView: WKWebView) {
            lastAppliedPlaying = nil
            lastAppliedSpeed = nil
            lastAppliedLoop = nil
            installRulesAndLoad(site: site, in: webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            didFinishMainLoad = true
            lastAppliedPlaying = nil
            lastAppliedSpeed = nil
            lastAppliedLoop = nil
            if currentSite.allowsJS {
                applyPlaybackState(
                    isPlaying: pendingPlaying,
                    speed: pendingSpeed,
                    isLooping: pendingLoop,
                    in: webView
                )
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "troveAnimProgress",
                  let dict = message.body as? [String: Any]
            else { return }
            if let f = (dict["frame"] as? NSNumber)?.doubleValue,
               let total = (dict["totalFrames"] as? NSNumber)?.doubleValue,
               total > 0
            {
                onFrameProgress?(f, total)
            }
            if let sm = dict["riveStateMachine"] as? String, !sm.isEmpty {
                onRiveStateMachineDetected?(sm)
            }
        }

        func applyPlaybackState(isPlaying: Bool, speed: Double, isLooping: Bool, in webView: WKWebView) {
            guard lastAppliedPlaying != isPlaying || lastAppliedSpeed != speed || lastAppliedLoop != isLooping else {
                return
            }
            lastAppliedPlaying = isPlaying
            lastAppliedSpeed = speed
            lastAppliedLoop = isLooping

            let js = """
            (function() {
              if (window.__troveAnim) {
                window.__troveAnim.loop = \(isLooping ? "true" : "false");
                window.__troveAnim.setSpeed(\(speed));
                if (\(isPlaying ? "true" : "false")) { window.__troveAnim.play(); } else { window.__troveAnim.pause(); }
              }
              if (window.__troveRive) {
                if (\(isPlaying ? "true" : "false")) {
                  if (window.__troveRiveStateMachine) { window.__troveRive.play(window.__troveRiveStateMachine); }
                  else { window.__troveRive.play(); }
                } else {
                  window.__troveRive.pause();
                }
              }
            })();
            """
            webView.evaluateJavaScript(js, completionHandler: nil)
        }

        func seekLottieFrame(_ frame: Double, resumePlaying: Bool, in webView: WKWebView) {
            let clamped = max(0, frame)
            let js = """
            (function() {
              if (window.__troveAnim) {
                if (\(resumePlaying ? "true" : "false")) {
                  window.__troveAnim.goToAndPlay(\(clamped), true);
                } else {
                  window.__troveAnim.goToAndStop(\(clamped), true);
                }
              }
            })();
            """
            webView.evaluateJavaScript(js, completionHandler: nil)
        }

        // MARK: WKNavigationDelegate — Hard Block External Navigations & Prompt Before Opening Browser

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            if url.scheme?.lowercased() == SandboxedWebPolicy.schemeName,
               url.host?.lowercased() == SandboxedWebPolicy.virtualHost
            {
                let trimmed = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let firstSeg = trimmed.split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
                if SandboxedWebPolicy.constantTimeEqual(firstSeg, currentSite.token) {
                    decisionHandler(.allow)
                    return
                }
            }

            decisionHandler(.cancel)
            if navigationAction.navigationType == .linkActivated {
                promptOpenExternalURL(url, in: webView.window)
            }
        }

        // MARK: WKUIDelegate — Intercept All Popups / target="_blank" Windows

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = navigationAction.request.url {
                promptOpenExternalURL(url, in: webView.window)
            }
            return nil
        }

        private func promptOpenExternalURL(_ url: URL, in window: NSWindow?) {
            guard SandboxedWebPolicy.isSafeExternalBrowserURL(url) else { return }
            _ = window
            onRequestExternalURL?(url)
        }
    }
}

// MARK: - Public SandboxedWebStageView

/// Offline zero-network inspection stage for interactive motion (`Lottie JSON`, `.lottie`, `Rive`)
/// and active web documents (`HTML`, `MHTML`, `WebArchive`), plus honest unsupported-format cards
/// for proprietary binary motion packages (`.svga`, `.pag`).
struct SandboxedWebStageView: View {
    let assetPath: String
    let kind: SandboxedWebKind
    let title: String
    let subtitle: String?

    private enum BackdropStyle: String, CaseIterable, Identifiable {
        case dark
        case light
        case checker

        var id: String { rawValue }

        var label: String {
            switch self {
            case .dark: return TroveL10n.t("sandbox.backdrop.dark", fallback: "深色")
            case .light: return TroveL10n.t("sandbox.backdrop.light", fallback: "浅色")
            case .checker: return TroveL10n.t("sandbox.backdrop.checker", fallback: "棋盘格")
            }
        }
    }

    @ViewState private var probed: ProbedMotionAsset? = nil
    @ViewState private var localRuntime: ResolvedLocalRuntime? = nil
    @ViewState private var virtualSite: SandboxedVirtualSite? = nil
    @ViewState private var ruleListFailureReason: String? = nil
    @ViewState private var isLoading: Bool = true
    @ViewState private var isPlaying: Bool = true
    @ViewState private var playbackSpeed: Double = 1.0
    @ViewState private var isLooping: Bool = true
    @ViewState private var currentFrame: Double = 0
    @ViewState private var totalFrames: Double = 0
    @ViewState private var seekRequest: (token: UInt64, frame: Double, resumePlaying: Bool)? = nil
    @ViewState private var seekSeq: UInt64 = 0
    @ViewState private var activeRiveStateMachine: String? = nil
    @ViewState private var backdrop: BackdropStyle = .dark
    @ViewState private var showRuntimeGuide: Bool = false
    @ViewState private var statusNotice: String? = nil
    @ViewState private var pendingExternalURL: URL? = nil
    @ViewState private var loadTask: Task<Void, Never>? = nil

    init(assetPath: String, kind: SandboxedWebKind, title: String, subtitle: String? = nil) {
        self.assetPath = assetPath
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
    }

    private var fileExt: String {
        URL(fileURLWithPath: assetPath).pathExtension.lowercased()
    }

    private var isUnsupportedBinaryMotion: Bool {
        fileExt == "svga" || fileExt == "pag"
    }

    private var effectiveDisplayLabel: String {
        if fileExt == "svga" { return "SVGA" }
        if fileExt == "pag" { return "PAG" }
        if fileExt == "mhtml" || fileExt == "mht" { return "MHTML" }
        return kind.displayLabel
    }

    var body: some View {
        VStack(spacing: 12) {
            headerBar

            ZStack {
                backdropCanvas
                if isLoading {
                    ProgressView(TroveL10n.t("sandbox.loading", fallback: "正在构建离线安全沙箱…"))
                        .controlSize(.regular)
                        .foregroundStyle(.primary)
                } else if isUnsupportedBinaryMotion {
                    unsupportedBinaryMotionView
                } else if let ruleErr = ruleListFailureReason {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(.orange)
                        Text(TroveL10n.t("sandbox.rule_fail_closed", fallback: "离线沙箱安全规则加载失败（已安全阻断）"))
                            .font(.headline)
                        Text(ruleErr)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 440)
                    }
                    .padding(24)
                } else if let site = virtualSite {
                    SandboxedWKWebViewHost(
                        site: site,
                        isPlaying: isPlaying,
                        playbackSpeed: playbackSpeed,
                        isLooping: isLooping,
                        seekRequest: seekRequest,
                        onFrameProgress: { frame, total in
                            currentFrame = frame
                            if total > 0 { totalFrames = total }
                        },
                        onRiveStateMachineDetected: { sm in
                            activeRiveStateMachine = sm
                        },
                        onRuleListFailure: { reason in
                            ruleListFailureReason = reason
                        },
                        onRequestExternalURL: { url in
                            pendingExternalURL = url
                        }
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else if kind.requiresExternalRuntime {
                    missingRuntimeFallbackView
                } else {
                    staticUnavailableView
                }
            }
            .environment(\.colorScheme, backdrop == .light ? .light : .dark)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 1)
            )

            if virtualSite != nil && kind.requiresExternalRuntime && !isUnsupportedBinaryMotion && ruleListFailureReason == nil {
                interactiveTransportBar
            }
        }
        .padding(18)
        .onAppear { reloadSandbox() }
        .troveOnChange(of: assetPath) { _, _ in reloadSandbox() }
        .troveOnChange(of: kind) { _, _ in reloadSandbox() }
        .onReceive(NotificationCenter.default.publisher(for: .troveStageTogglePlayPause)) { _ in
            if virtualSite != nil && kind.requiresExternalRuntime && !isUnsupportedBinaryMotion {
                isPlaying.toggle()
            }
        }
        .onDisappear { loadTask?.cancel() }
        .alert(
            TroveL10n.t("sandbox.external_link.title", fallback: "在外部浏览器中打开链接？"),
            isPresented: Binding(
                get: { pendingExternalURL != nil },
                set: { if !$0 { pendingExternalURL = nil } }
            ),
            presenting: pendingExternalURL
        ) { url in
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                pendingExternalURL = nil
            }
            Button(TroveL10n.t("sandbox.external_link.open", fallback: "在浏览器打开")) {
                pendingExternalURL = nil
                NSWorkspace.shared.open(url)
            }
        } message: { url in
            Text(
                TroveL10n.f(
                    "sandbox.external_link.body",
                    fallback: "Trove 预览沙箱已完全断网并拦截了外部跳转。是否信任并在默认浏览器中打开：\n%@",
                    url.absoluteString
                )
            )
        }
    }

    // MARK: - Subviews

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: kind.sfSymbol)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.purple)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(title.isEmpty ? URL(fileURLWithPath: assetPath).lastPathComponent : title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(effectiveDisplayLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.purple.opacity(0.75), in: Capsule())
                }

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 5) {
                Image(systemName: "lock.shield.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                Text(
                    (kind.requiresExternalRuntime && !isUnsupportedBinaryMotion)
                        ? TroveL10n.t("sandbox.badge.offline_runtime", fallback: "离线沙箱 · 禁网")
                        : TroveL10n.t("sandbox.badge.offline_static", fallback: "离线沙箱 · 禁网禁脚本")
                )
                .font(.caption2.weight(.medium))
                .foregroundStyle(.primary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Color.green.opacity(0.16), in: Capsule())

            if kind.requiresExternalRuntime && !isUnsupportedBinaryMotion {
                Picker("", selection: $backdrop) {
                    ForEach(BackdropStyle.allCases) { style in
                        Text(style.label).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 170)
            }
        }
    }

    @ViewBuilder
    private var backdropCanvas: some View {
        switch backdrop {
        case .dark:
            Color(red: 0.08, green: 0.085, blue: 0.105)
        case .light:
            Color(red: 0.94, green: 0.945, blue: 0.96)
        case .checker:
            Canvas { ctx, size in
                let cell: CGFloat = 14
                let cols = Int(ceil(size.width / cell))
                let rows = Int(ceil(size.height / cell))
                for r in 0..<rows {
                    for c in 0..<cols {
                        let isLight = ((r + c) & 1) == 0
                        ctx.fill(
                            Path(CGRect(x: CGFloat(c) * cell, y: CGFloat(r) * cell, width: cell, height: cell)),
                            with: .color(isLight ? Color(white: 0.22) : Color(white: 0.14))
                        )
                    }
                }
            }
        }
    }

    private var interactiveTransportBar: some View {
        let isRive = (kind == .rive)
        let effectiveTotal = max(totalFrames, probed?.frameCount ?? 0)

        return HStack(spacing: 10) {
            Button {
                isPlaying.toggle()
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 28, height: 24)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .accessibilityLabel(
                isPlaying
                    ? TroveL10n.t("sandbox.transport.pause", fallback: "暂停播放")
                    : TroveL10n.t("sandbox.transport.play", fallback: "开始播放")
            )
            .help(
                isPlaying
                    ? TroveL10n.t("sandbox.transport.pause", fallback: "暂停播放")
                    : TroveL10n.t("sandbox.transport.play", fallback: "开始播放")
            )

            if !isRive {
                let loopLabel = TroveL10n.t("sandbox.loop_toggle", fallback: "切换循环播放")
                Button {
                    isLooping.toggle()
                } label: {
                    Image(systemName: "repeat")
                        .foregroundStyle(isLooping ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(loopLabel)
                .help(loopLabel)

                HStack(spacing: 4) {
                    ForEach([0.5, 1.0, 2.0], id: \.self) { spd in
                        Button {
                            playbackSpeed = spd
                        } label: {
                            Text(spd == 1.0 ? "1×" : String(format: "%.1f×", spd))
                                .font(.caption.monospacedDigit())
                        }
                        .buttonStyle(.bordered)
                        .tint(playbackSpeed == spd ? .accentColor : .secondary)
                        .controlSize(.small)
                    }
                }

                if effectiveTotal > 1 {
                    Slider(
                        value: Binding(
                            get: { min(effectiveTotal, max(0, currentFrame)) },
                            set: { nextFrame in
                                currentFrame = nextFrame
                                seekSeq &+= 1
                                seekRequest = (token: seekSeq, frame: nextFrame, resumePlaying: isPlaying)
                            }
                        ),
                        in: 0...effectiveTotal
                    )
                    .controlSize(.small)
                    .frame(minWidth: 110, maxWidth: 240)
                    .help(TroveL10n.t("sandbox.lottie.scrub", fallback: "拖动帧时间轴"))

                    Text("\(Int(currentFrame.rounded())) / \(Int(effectiveTotal.rounded()))f")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 64, alignment: .trailing)
                }
            } else {
                // Honest Rive capabilities: show active state machine rather than fake Loop/Speed no-op buttons
                if let sm = activeRiveStateMachine, !sm.isEmpty {
                    Label(sm, systemImage: "point.3.connected.trianglepath.dotted")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.cyan.opacity(0.14), in: Capsule())
                } else {
                    Text(TroveL10n.t("sandbox.rive.realtime_hint", fallback: "Rive 实时交互画布（点按画布触发状态机）"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 6)

            if let p = probed {
                metadataInlinePills(p)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .troveDarkStageGlassCard(cornerRadius: 10, interactive: false)
    }

    private var unsupportedBinaryMotionView: some View {
        let fmt = fileExt.uppercased()
        let url = URL(fileURLWithPath: assetPath)
        return ScrollView {
            VStack(spacing: 16) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.cyan.opacity(0.14))
                        .frame(width: 80, height: 80)
                    Image(systemName: "film.stack")
                        .font(.system(size: 32, weight: .medium))
                        .foregroundStyle(.cyan)
                }

                VStack(spacing: 6) {
                    Text(TroveL10n.f("sandbox.unsupported_motion.title", fallback: "%@ 动效元数据预览卡", fmt))
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text(
                        TroveL10n.f(
                            "sandbox.unsupported_motion.subtitle",
                            fallback: "%@ 采用专有二进制编码格式，当前以轻量元数据卡片展示基础信息；如需逐帧播放请使用默认应用打开。",
                            fmt
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                }

                if let p = probed {
                    metadataGrid(p)
                }

                HStack(spacing: 10) {
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        Label(TroveL10n.t("common.open_default_app", fallback: "默认应用打开"), systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } label: {
                        Label(TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示"), systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
    }

    private var missingRuntimeFallbackView: some View {
        let packId = kind.runtimePackId ?? "runtime"
        let expectedDir = SandboxedRuntimeResolver.runtimeDir(for: packId)
        let expectedFilesHint = (kind == .rive) ? "rive.js + rive.wasm" : "lottie.min.js"

        return ScrollView {
            VStack(spacing: 16) {
                if let still = probed?.stillPreviewImage {
                    Image(nsImage: still)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: 360, maxHeight: 210)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                        )
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.purple.opacity(0.14))
                            .frame(width: 72, height: 72)
                        Image(systemName: kind.sfSymbol)
                            .font(.system(size: 30, weight: .medium))
                            .foregroundStyle(.purple)
                    }
                }

                VStack(spacing: 5) {
                    Text(
                        TroveL10n.f(
                            "sandbox.runtime_missing.title",
                            fallback: "%@ 静态结构摘要（离线探针）",
                            kind.displayLabel
                        )
                    )
                    .font(.headline)
                    .foregroundStyle(.primary)

                    Text(
                        TroveL10n.t(
                            "sandbox.runtime_missing.subtitle",
                            fallback: "当前以纯原生探针展示画布尺寸、色板与图层结构；导入本地离线运行时后即可启用逐帧交互播放。"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
                }

                if let p = probed {
                    metadataGrid(p)

                    // Native Lottie Color Palette Swatches extracted from shape fills/strokes
                    if !p.lottieColors.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(TroveL10n.f("sandbox.lottie.palette_title", fallback: "提取色板 (%d · 点按复制)", p.lottieColors.count))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 94), spacing: 6)], spacing: 6) {
                                ForEach(p.lottieColors, id: \.self) { hex in
                                    Button {
                                        TrovePasteboard.copy(hex)
                                        statusNotice = TroveL10n.f("common.copied_value", fallback: "已复制 %@", hex)
                                    } label: {
                                        HStack(spacing: 6) {
                                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                .fill(DesignAtomColorMath.color(fromHex: hex))
                                                .frame(width: 16, height: 16)
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                        .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.5)
                                                )
                                            Text(hex)
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(.primary)
                                        }
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 5)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(TroveGlassTokens.darkStageSurfaceFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .frame(maxWidth: 500, alignment: .leading)
                    }

                    // Native Lottie Layer Tree Summary
                    if !p.lottieLayers.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(TroveL10n.f("sandbox.lottie.layers_title", fallback: "图层结构 (%d)", p.layerCount ?? p.lottieLayers.count))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            VStack(spacing: 4) {
                                ForEach(p.lottieLayers.prefix(12)) { layer in
                                    HStack(spacing: 8) {
                                        Text(layer.kindLabel)
                                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(.cyan)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.cyan.opacity(0.14), in: Capsule())
                                        Text(layer.name)
                                            .font(.caption)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer()
                                        if let ip = layer.inFrame, let op = layer.outFrame {
                                            Text("\(Int(ip.rounded()))–\(Int(op.rounded()))f")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(TroveGlassTokens.darkStageSurfaceFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                }
                            }
                        }
                        .frame(maxWidth: 500, alignment: .leading)
                    }
                }

                let downloadLinks: [(label: String, fileName: String, urlString: String)] = (kind == .rive)
                    ? [
                        ("rive.js (v2.24.0)", "rive.js", "https://cdn.jsdelivr.net/npm/@rive-app/canvas@2.24.0/rive.js"),
                        ("rive.wasm (v2.24.0)", "rive.wasm", "https://cdn.jsdelivr.net/npm/@rive-app/canvas@2.24.0/rive.wasm"),
                    ]
                    : [
                        ("lottie.min.js (v5.12.2)", "lottie.min.js", "https://cdn.jsdelivr.net/npm/lottie-web@5.12.2/build/player/lottie.min.js"),
                    ]

                VStack(alignment: .leading, spacing: 8) {
                    Text(
                        TroveL10n.f(
                            "sandbox.runtime.download_card_title",
                            fallback: "获取官方离线运行时（%@）",
                            expectedFilesHint
                        )
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                    ForEach(downloadLinks, id: \.fileName) { item in
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.down.doc")
                                .font(.caption)
                                .foregroundStyle(.purple)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.label)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(item.urlString)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 6)
                            Button {
                                TrovePasteboard.copy(item.urlString)
                                statusNotice = TroveL10n.f("common.copied_value", fallback: "已复制 %@", item.fileName)
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.caption2)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .help(TroveL10n.t("sandbox.runtime.copy_url", fallback: "复制下载链接"))
                            .accessibilityLabel(TroveL10n.t("sandbox.runtime.copy_url", fallback: "复制下载链接"))

                            Button {
                                if let u = URL(string: item.urlString) {
                                    NSWorkspace.shared.open(u)
                                }
                            } label: {
                                Text(TroveL10n.t("sandbox.runtime.download_btn", fallback: "下载"))
                                    .font(.caption2.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(TroveGlassTokens.darkStageSurfaceFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .frame(maxWidth: 500, alignment: .leading)

                HStack(spacing: 10) {
                    Button {
                        pickAndImportLocalRuntime()
                    } label: {
                        Label(
                            TroveL10n.t("sandbox.runtime.import_local", fallback: "一键导入已下载运行时…"),
                            systemImage: "square.and.arrow.down.on.square"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)

                    Button {
                        showRuntimeGuide = true
                    } label: {
                        Label(
                            TroveL10n.t("sandbox.runtime.enable_guide", fallback: "查看安装步骤"),
                            systemImage: "questionmark.circle"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }

                if let statusNotice, !statusNotice.isEmpty {
                    Text(statusNotice)
                        .font(.caption)
                        .foregroundStyle(.cyan)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $showRuntimeGuide) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: "play.square.stack")
                        .font(.title2)
                        .foregroundStyle(.purple)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(TroveL10n.f("sandbox.runtime.sheet_title", fallback: "启用 %@ 离线交互播放", kind.displayLabel))
                            .font(.headline)
                        Text(TroveL10n.t("sandbox.runtime.sheet_subtitle", fallback: "100% 离线禁网沙箱加载，不污染素材库"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text(TroveL10n.f("sandbox.runtime.step1", fallback: "1. 准备本地运行时文件：%@", expectedFilesHint))
                        .font(.callout)
                    Text(TroveL10n.t("sandbox.runtime.step2", fallback: "2. 放置目录（或直接点按下方「导入本地运行时…」自动复制）："))
                        .font(.callout)
                    Text(expectedDir.path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Text(TroveL10n.t("sandbox.runtime.step3", fallback: "3. 导入完成后会自动刷新沙箱，立即支持播放控制、倍速与帧时间轴拖动。"))
                        .font(.callout)
                }

                Spacer(minLength: 8)

                HStack(spacing: 10) {
                    Button {
                        let dir = TrovePaths.ensureDirectory(expectedDir)
                        NSWorkspace.shared.activateFileViewerSelecting([dir])
                    } label: {
                        Label(TroveL10n.t("sandbox.runtime.open_dir", fallback: "打开 runtimes 目录"), systemImage: "folder")
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button(TroveL10n.t("common.close", fallback: "关闭")) {
                        showRuntimeGuide = false
                    }
                    .buttonStyle(.bordered)

                    Button {
                        showRuntimeGuide = false
                        pickAndImportLocalRuntime()
                    } label: {
                        Label(TroveL10n.t("sandbox.runtime.import_local", fallback: "导入本地运行时…"), systemImage: "square.and.arrow.down.on.square")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(22)
            .frame(width: 480)
        }
    }

    private var staticUnavailableView: some View {
        VStack(spacing: 10) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text(TroveL10n.t("sandbox.static.unavailable", fallback: "无法在离线沙箱中加载此文档（文件不存在、位于云端或超过 16 MB 限制）"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .padding(24)
    }

    @ViewBuilder
    private func metadataGrid(_ p: ProbedMotionAsset) -> some View {
        let items: [(String, String)] = {
            var out: [(String, String)] = []
            if let w = p.width, let h = p.height, w > 0, h > 0 {
                out.append((TroveL10n.t("sandbox.meta.canvas_size", fallback: "画布尺寸"), "\(w) × \(h)"))
            }
            if let fps = p.fps, fps > 0 {
                out.append((TroveL10n.t("sandbox.meta.fps", fallback: "帧率"), String(format: "%.1f fps", fps)))
            }
            if let dur = p.durationSec, dur > 0 {
                out.append((TroveL10n.t("sandbox.meta.duration", fallback: "时长"), String(format: "%.2f s", dur)))
            }
            if let layers = p.layerCount {
                out.append((TroveL10n.t("sandbox.meta.layers", fallback: "图层数"), "\(layers)"))
            }
            if let ver = p.versionString, !ver.isEmpty {
                out.append((TroveL10n.t("sandbox.meta.format_version", fallback: "格式版本"), ver))
            }
            if p.fileSizeBytes > 0 {
                out.append((TroveL10n.t("sandbox.meta.file_size", fallback: "文件大小"), TroveFormat.formatStorageBytes(p.fileSizeBytes)))
            }
            return out
        }()

        if !items.isEmpty {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 8)], spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, pair in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pair.0)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(pair.1)
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(TroveGlassTokens.darkStageSurfaceFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .frame(maxWidth: 500)
        }
    }

    @ViewBuilder
    private func metadataInlinePills(_ p: ProbedMotionAsset) -> some View {
        HStack(spacing: 8) {
            if let w = p.width, let h = p.height, w > 0, h > 0 {
                Text("\(w)×\(h)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let fps = p.fps, fps > 0 {
                Text(String(format: "%.0f fps", fps))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let dur = p.durationSec, dur > 0 {
                Text(String(format: "%.2fs", dur))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Loading & Runtime Import Actions

    private func reloadSandbox() {
        loadTask?.cancel()
        isLoading = true
        statusNotice = nil
        ruleListFailureReason = nil
        activeRiveStateMachine = nil
        currentFrame = 0
        totalFrames = 0
        let targetPath = assetPath
        let targetKind = kind
        let skipRuntime = isUnsupportedBinaryMotion

        loadTask = Task {
            let result = await Task.detached(priority: .userInitiated) {
                () -> (ProbedMotionAsset, ResolvedLocalRuntime?, SandboxedVirtualSite?) in
                let probe = PureSwiftMotionProbe.probe(path: targetPath, kind: targetKind)
                if skipRuntime {
                    return (probe, nil, nil)
                }
                if targetKind.requiresExternalRuntime {
                    let runtime = SandboxedRuntimeResolver.resolve(for: targetKind)
                    let site = runtime.flatMap {
                        SandboxedVirtualSiteBuilder.buildInteractiveRuntime(
                            assetPath: targetPath,
                            kind: targetKind,
                            runtime: $0,
                            probed: probe
                        )
                    }
                    return (probe, runtime, site)
                } else {
                    let site = SandboxedVirtualSiteBuilder.buildStaticDocument(assetPath: targetPath, kind: targetKind)
                    return (probe, nil, site)
                }
            }.value

            guard !Task.isCancelled else { return }
            probed = result.0
            totalFrames = result.0.frameCount ?? 0
            localRuntime = result.1
            virtualSite = result.2
            isLoading = false
        }
    }

    private func pickAndImportLocalRuntime() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.title = TroveL10n.t("sandbox.runtime.panel_title", fallback: "选择本地沙箱运行时文件或目录")
        panel.message = kind == .rive
            ? TroveL10n.t("sandbox.runtime.pick_rive_msg", fallback: "请选择本地 rive.js 与 rive.wasm（或包含它们的文件夹），将安全存放在本机应用支持目录中。")
            : TroveL10n.t("sandbox.runtime.pick_lottie_msg", fallback: "请选择本地 lottie.min.js（或包含它的文件夹），将安全存放在本机应用支持目录中。")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        do {
            let ready = try SandboxedRuntimeResolver.importLocalRuntime(urls: panel.urls, for: kind)
            if ready {
                statusNotice = nil
                reloadSandbox()
            } else {
                statusNotice = kind == .rive
                    ? TroveL10n.t("sandbox.runtime.missing_rive_err", fallback: "未在所选内容中同时找到 rive.js 与 rive.wasm。")
                    : TroveL10n.t("sandbox.runtime.missing_lottie_err", fallback: "未在所选内容中找到 lottie.min.js。")
            }
        } catch {
            statusNotice = error.localizedDescription
        }
    }
}
