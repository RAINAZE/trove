import AppKit
import Combine
import Foundation
import ImageIO
import Metal
import MetalKit
import ModelIO
import SceneKit
import simd
import SwiftUI

// MARK: - MaterialX (.mtlx) XML & Substance (.sbsar) Inspectors

enum MaterialXParser {
    private static let maxXMLBytes: Int64 = 8 * 1024 * 1024

    private final class XMLDelegate: NSObject, XMLParserDelegate {
        var version: String?
        var colorSpace: String?
        var materialNames: [String] = []
        var shaderTypes: [String] = []
        var nodeTypeCounts: [String: Int] = [:]
        var imageInputs: [(nodeName: String, fileValue: String)] = []
        var scalarParams: [SpatialKeyValue] = []

        private var currentElementStack: [(tag: String, name: String)] = []
        private var seenMaterials = Set<String>()
        private var seenShaders = Set<String>()

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String]
        ) {
            let tag = elementName.lowercased()
            let nodeName = attributeDict["name"] ?? ""
            currentElementStack.append((tag, nodeName))

            if tag == "materialx" {
                version = attributeDict["version"]
                colorSpace = attributeDict["colorspace"]
                return
            }

            if tag == "surfacematerial" || tag == "material" {
                if !nodeName.isEmpty && seenMaterials.insert(nodeName).inserted {
                    materialNames.append(nodeName)
                }
            } else if tag == "standard_surface" || tag == "usdpreviewsurface" || tag == "open_pbr_surface" || tag == "gltf_pbr" || tag == "disney_brdf_2012" {
                if seenShaders.insert(elementName).inserted {
                    shaderTypes.append(elementName)
                }
            }

            if tag != "input" && tag != "output" && tag != "token" {
                nodeTypeCounts[elementName, default: 0] += 1
            }

            if tag == "input" {
                let inputName = (attributeDict["name"] ?? "").lowercased()
                let inputVal = attributeDict["value"] ?? ""
                let inputType = (attributeDict["type"] ?? "").lowercased()
                let parent: (tag: String, name: String) = currentElementStack.count >= 2
                    ? currentElementStack[currentElementStack.count - 2]
                    : (tag: "", name: "")

                if (inputName == "file" || inputType == "filename"), !inputVal.isEmpty {
                    imageInputs.append((parent.name.isEmpty ? parent.tag : parent.name, inputVal))
                } else if !inputVal.isEmpty,
                          scalarParams.count < 16,
                          ["base_color", "basecolor", "metalness", "metallic", "specular_roughness", "roughness", "emission_color", "coat", "opacity", "ior"].contains(inputName)
                {
                    scalarParams.append(SpatialKeyValue(key: inputName, value: inputVal))
                }
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            if !currentElementStack.isEmpty {
                currentElementStack.removeLast()
            }
        }
    }

    static func inspect(url: URL) -> MaterialXInspectionResult {
        guard !ICloudPlatformService.isDataless(path: url.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64,
              size > 0, size <= maxXMLBytes,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe)
        else {
            return MaterialXInspectionResult(
                version: nil,
                colorSpace: nil,
                materialNames: [],
                shaderTypes: [],
                nodeSummary: [],
                referencedImages: [],
                missingImages: [],
                scalarParams: [],
                resolvedMaps: SpatialPBRTextureSet()
            )
        }

        let delegate = XMLDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        parser.parse()

        let baseDir = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        var resolvedMaps = SpatialPBRTextureSet()
        var foundRefs: [String] = []
        var missingRefs: [String] = []

        for img in delegate.imageInputs {
            let raw = img.fileValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { continue }
            if let safePath = resolveSafeSiblingPath(raw, inside: baseDir) {
                foundRefs.append(raw)
                assignTextureSlot(nodeHint: img.nodeName, path: safePath, into: &resolvedMaps)
            } else {
                missingRefs.append(raw)
            }
        }

        resolvedMaps.finalizeORMChannels()

        let nodeSummary = delegate.nodeTypeCounts
            .sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
            .prefix(12)
            .map { "\($0.key) ×\($0.value)" }

        return MaterialXInspectionResult(
            version: delegate.version,
            colorSpace: delegate.colorSpace,
            materialNames: delegate.materialNames,
            shaderTypes: delegate.shaderTypes,
            nodeSummary: nodeSummary,
            referencedImages: foundRefs,
            missingImages: missingRefs,
            scalarParams: delegate.scalarParams,
            resolvedMaps: resolvedMaps
        )
    }

    /// Strict fail-closed boundary check ensuring `.mtlx` `<input name="file">` stays strictly inside
    /// the `.mtlx` asset directory with zero `..`, absolute-path, or symlink escape.
    private static func resolveSafeSiblingPath(_ rawValue: String, inside canonicalBaseDir: URL) -> String? {
        let decoded = rawValue.removingPercentEncoding ?? rawValue
        guard !decoded.isEmpty,
              !decoded.hasPrefix("/"),
              !decoded.hasPrefix("~"),
              !decoded.contains("\\"),
              !decoded.contains("\0")
        else { return nil }

        for seg in decoded.split(separator: "/") where seg == ".." {
            return nil
        }

        let candidate = canonicalBaseDir.appendingPathComponent(decoded).resolvingSymlinksInPath().standardizedFileURL
        guard candidate.path.hasPrefix(canonicalBaseDir.path + "/") else {
            return nil
        }
        guard !ICloudPlatformService.isDataless(path: candidate.path),
              FileManager.default.fileExists(atPath: candidate.path)
        else { return nil }
        return candidate.path
    }

    private static func assignTextureSlot(nodeHint: String, path: String, into set: inout SpatialPBRTextureSet) {
        let stem = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent.lowercased()
        let token = nodeHint.lowercased() + " " + stem

        if set.ormPacked == nil && SpatialPBRTextureSet.isORMFilename(path) {
            set.ormPacked = path
        } else if set.normal == nil && (token.contains("normal") || token.contains("_nrm") || token.contains("_nor")) {
            set.normal = path
        } else if set.roughness == nil && (token.contains("rough") || token.contains("_rgh")) {
            set.roughness = path
        } else if set.metallic == nil && (token.contains("metal") || token.contains("_met")) {
            set.metallic = path
        } else if set.ao == nil && (token.contains("occlusion") || token.contains("_ao")) {
            set.ao = path
        } else if set.emissive == nil && SpatialPBRTextureSet.isEmissiveToken(token) {
            set.emissive = path
        } else if set.height == nil && (token.contains("disp") || token.contains("height") || token.contains("bump")) {
            set.height = path
        } else if set.albedo == nil {
            set.albedo = path
        }
    }
}

enum SubstanceArchiveInspector {
    private final class SBSARXMLDelegate: NSObject, XMLParserDelegate {
        var packageName: String?
        var graphNames: [String] = []
        private var seenGraphs = Set<String>()

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String]
        ) {
            let tag = elementName.lowercased()
            if tag == "package" || tag == "sbsdescription" {
                if packageName == nil, let label = attributeDict["label"] ?? attributeDict["identifier"], !label.isEmpty {
                    packageName = label
                }
            } else if tag == "graph" {
                if let label = attributeDict["label"] ?? attributeDict["identifier"] ?? attributeDict["pkgurl"],
                   !label.isEmpty,
                   seenGraphs.insert(label).inserted
                {
                    graphNames.append(label)
                }
            }
        }
    }

    static func inspect(url: URL) -> SubstanceArchiveInspectionResult {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs?[.size] as? Int64) ?? 0
        guard !ICloudPlatformService.isDataless(path: url.path),
              FileManager.default.fileExists(atPath: url.path)
        else {
            return SubstanceArchiveInspectionResult(
                fileSizeBytes: fileSize,
                entryCount: 0,
                packageName: nil,
                graphNames: [],
                sampleEntries: [],
                embeddedPreviewData: nil
            )
        }

        let entries = ZipEmbeddedDecoder.listEntries(atPath: url.path, maxEntries: 512)
        let fileEntries = entries.filter { !$0.isDirectory }
        var previewData: Data? = ZipEmbeddedDecoder.extractPreferredCoverData(
            atPath: url.path,
            ext: "sbsar",
            maxBytes: 8 * 1024 * 1024
        )
        if previewData == nil {
            let imgExts: Set<String> = ["png", "jpg", "jpeg", "webp"]
            let preferredImage = fileEntries.first(where: {
                let low = $0.name.lowercased()
                let ext = URL(fileURLWithPath: low).pathExtension
                return imgExts.contains(ext) && (low.contains("thumb") || low.contains("preview") || low.contains("icon"))
            }) ?? fileEntries.first(where: {
                let ext = URL(fileURLWithPath: $0.name.lowercased()).pathExtension
                return imgExts.contains(ext)
            })
            if let hit = preferredImage {
                previewData = ZipEmbeddedDecoder.extractEntryData(
                    atPath: url.path,
                    entryName: hit.name,
                    maxBytes: 8 * 1024 * 1024
                )
            }
        }

        var packageName: String? = nil
        var graphNames: [String] = []
        if let xmlEntry = fileEntries.first(where: { $0.name.lowercased().hasSuffix(".xml") }),
           let xmlData = ZipEmbeddedDecoder.extractEntryData(atPath: url.path, entryName: xmlEntry.name, maxBytes: 512 * 1024)
        {
            let delegate = SBSARXMLDelegate()
            let parser = XMLParser(data: xmlData)
            parser.shouldResolveExternalEntities = false
            parser.delegate = delegate
            parser.parse()
            packageName = delegate.packageName
            graphNames = delegate.graphNames
        }

        return SubstanceArchiveInspectionResult(
            fileSizeBytes: fileSize,
            entryCount: fileEntries.count,
            packageName: packageName,
            graphNames: graphNames,
            sampleEntries: fileEntries.prefix(10).map(\.name),
            embeddedPreviewData: previewData
        )
    }
}

// MARK: - Pure-Swift Radiance `.hdr` (RLE RGBE -> Float32 RGBA) Fallback Decoder

enum RadianceHDRDecoder {
    private static let maxFileSizeBytes: Int64 = 128 * 1024 * 1024
    private static let maxPixelCount: Int = 64_000_000

    static func decodeToFloatRGBA(url: URL, maxPixel: Int = 2048) -> (width: Int, height: Int, floats: [Float])? {
        guard !ICloudPlatformService.isDataless(path: url.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attrs[.size] as? Int64,
              fileSize >= 16, fileSize <= maxFileSizeBytes,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe)
        else { return nil }

        return data.withUnsafeBytes { rawBuf -> (width: Int, height: Int, floats: [Float])? in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let count = data.count
            var pos = 0

            func readLine() -> String? {
                guard pos < count else { return nil }
                let start = pos
                while pos < count && base[pos] != 0x0A { // '\n'
                    pos += 1
                }
                var end = pos
                if end > start && base[end - 1] == 0x0D { // '\r'
                    end -= 1
                }
                if pos < count { pos += 1 }
                return String(bytes: UnsafeBufferPointer(start: base + start, count: end - start), encoding: .ascii)
            }

            guard let firstLine = readLine() else { return nil }
            let isMagic = firstLine.hasPrefix("#?RADIANCE") || firstLine.hasPrefix("#?RGBE")
            var formatValid = isMagic

            // Read header lines until empty line
            var headerLines = 0
            while headerLines < 256, let line = readLine() {
                headerLines += 1
                if line.isEmpty { break }
                if line.hasPrefix("FORMAT=") {
                    if line.contains("32-bit_rle_rgbe") {
                        formatValid = true
                    } else {
                        return nil
                    }
                }
            }
            guard formatValid, let resLine = readLine() else { return nil }

            // Parse resolution line, e.g. "-Y 1024 +X 2048"
            let parts = resLine.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count == 4,
                  let n0 = Int(parts[1]),
                  let n1 = Int(parts[3])
            else { return nil }

            let width: Int
            let height: Int
            let flipY: Bool
            let flipX: Bool

            if (parts[0] == "-Y" || parts[0] == "+Y") && (parts[2] == "+X" || parts[2] == "-X") {
                height = n0
                width = n1
                flipY = (parts[0] == "+Y")
                flipX = (parts[2] == "-X")
            } else {
                return nil
            }

            guard width > 0, height > 0, width <= 16384, height <= 16384, width * height <= maxPixelCount else {
                return nil
            }

            let targetScale: Double
            let maxDim = max(width, height)
            if maxPixel > 0 && maxDim > maxPixel {
                targetScale = Double(maxPixel) / Double(maxDim)
            } else {
                targetScale = 1.0
            }
            let outW = max(1, Int((Double(width) * targetScale).rounded()))
            let outH = max(1, Int((Double(height) * targetScale).rounded()))

            var rgbe = [UInt8](repeating: 0, count: width * height * 4)
            var scanline = [UInt8](repeating: 0, count: width * 4)

            for y in 0..<height {
                guard pos + 4 <= count else { return nil }
                let b0 = base[pos]
                let b1 = base[pos + 1]
                let b2 = base[pos + 2]
                let b3 = base[pos + 3]

                let isNewRLE = (width >= 8 && width <= 0x7FFF && b0 == 2 && b1 == 2 && ((Int(b2) << 8) | Int(b3)) == width)
                if isNewRLE {
                    pos += 4
                    for ch in 0..<4 {
                        var x = 0
                        while x < width {
                            guard pos < count else { return nil }
                            let code = Int(base[pos])
                            pos += 1
                            if code > 128 {
                                let runLen = code - 128
                                guard runLen > 0, x + runLen <= width, pos < count else { return nil }
                                let val = base[pos]
                                pos += 1
                                for _ in 0..<runLen {
                                    scanline[x * 4 + ch] = val
                                    x += 1
                                }
                            } else {
                                let litLen = code
                                guard litLen > 0, x + litLen <= width, pos + litLen <= count else { return nil }
                                for _ in 0..<litLen {
                                    scanline[x * 4 + ch] = base[pos]
                                    pos += 1
                                    x += 1
                                }
                            }
                        }
                    }
                } else {
                    // Uncompressed or legacy RLE scanline
                    var x = 0
                    var rshift = 0
                    while x < width {
                        guard pos + 4 <= count else { return nil }
                        let r = base[pos]
                        let g = base[pos + 1]
                        let b = base[pos + 2]
                        let e = base[pos + 3]
                        pos += 4
                        if r == 1 && g == 1 && b == 1 {
                            let runLen = Int(e) << rshift
                            guard x > 0, runLen > 0, x + runLen <= width else { return nil }
                            let prevOff = (x - 1) * 4
                            let pr = scanline[prevOff]
                            let pg = scanline[prevOff + 1]
                            let pb = scanline[prevOff + 2]
                            let pe = scanline[prevOff + 3]
                            for _ in 0..<runLen {
                                let o = x * 4
                                scanline[o] = pr
                                scanline[o + 1] = pg
                                scanline[o + 2] = pb
                                scanline[o + 3] = pe
                                x += 1
                            }
                            rshift += 8
                        } else {
                            let o = x * 4
                            scanline[o] = r
                            scanline[o + 1] = g
                            scanline[o + 2] = b
                            scanline[o + 3] = e
                            x += 1
                            rshift = 0
                        }
                    }
                }

                let dstY = flipY ? (height - 1 - y) : y
                let rowBase = dstY * width * 4
                if flipX {
                    for x in 0..<width {
                        let sOff = (width - 1 - x) * 4
                        let dOff = rowBase + x * 4
                        rgbe[dOff] = scanline[sOff]
                        rgbe[dOff + 1] = scanline[sOff + 1]
                        rgbe[dOff + 2] = scanline[sOff + 2]
                        rgbe[dOff + 3] = scanline[sOff + 3]
                    }
                } else {
                    rgbe.replaceSubrange(rowBase..<(rowBase + width * 4), with: scanline)
                }
            }

            var floats = [Float](repeating: 0, count: outW * outH * 4)
            let scaleX = Double(width) / Double(outW)
            let scaleY = Double(height) / Double(outH)

            for dy in 0..<outH {
                let sy = min(height - 1, Int((Double(dy) + 0.5) * scaleY))
                for dx in 0..<outW {
                    let sx = min(width - 1, Int((Double(dx) + 0.5) * scaleX))
                    let sOff = (sy * width + sx) * 4
                    let dOff = (dy * outW + dx) * 4
                    let e = Int(rgbe[sOff + 3])
                    if e == 0 {
                        floats[dOff] = 0
                        floats[dOff + 1] = 0
                        floats[dOff + 2] = 0
                        floats[dOff + 3] = 1
                    } else {
                        let mult = scalbn(Float(1.0), e - 136)
                        floats[dOff] = min(65504.0, Float(rgbe[sOff]) * mult)
                        floats[dOff + 1] = min(65504.0, Float(rgbe[sOff + 1]) * mult)
                        floats[dOff + 2] = min(65504.0, Float(rgbe[sOff + 2]) * mult)
                        floats[dOff + 3] = 1.0
                    }
                }
            }

            return (outW, outH, floats)
        }
    }

    static func decodeToCGImage(url: URL, maxPixel: Int = 1024) -> CGImage? {
        guard let decoded = decodeToFloatRGBA(url: url, maxPixel: maxPixel) else { return nil }
        let data = decoded.floats.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let cs = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue
        )
        return CGImage(
            width: decoded.width,
            height: decoded.height,
            bitsPerComponent: 32,
            bitsPerPixel: 128,
            bytesPerRow: decoded.width * 16,
            space: cs,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

// MARK: - Orbit Interaction MTKView & SCNView Subclasses

final class InteractiveOrbitMTKView: MTKView {
    var onDragDelta: ((CGFloat, CGFloat) -> Void)?
    var onPanDelta: ((CGFloat, CGFloat) -> Void)?
    var onScrollDelta: ((CGFloat) -> Void)?
    var onDoubleClick: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDragged(with event: NSEvent) {
        if onPanDelta != nil && event.modifierFlags.contains(.shift) {
            onPanDelta?(event.deltaX, event.deltaY)
        } else {
            onDragDelta?(event.deltaX, event.deltaY)
        }
    }

    override func rightMouseDragged(with event: NSEvent) {
        if let onPanDelta {
            onPanDelta(event.deltaX, event.deltaY)
        } else {
            onDragDelta?(event.deltaX, event.deltaY)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        onScrollDelta?(event.scrollingDeltaY)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
        } else {
            super.mouseDown(with: event)
        }
    }
}

final class InteractiveSpatialSCNView: SCNView {
    var onUserInteractionActiveChanged: ((Bool) -> Void)?
    var onCameraInteractionChanged: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onUserInteractionActiveChanged?(true)
        super.mouseDown(with: event)
        onCameraInteractionChanged?()
        onUserInteractionActiveChanged?(false)
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        onCameraInteractionChanged?()
    }

    override func rightMouseDown(with event: NSEvent) {
        onUserInteractionActiveChanged?(true)
        super.rightMouseDown(with: event)
        onCameraInteractionChanged?()
        onUserInteractionActiveChanged?(false)
    }

    override func rightMouseDragged(with event: NSEvent) {
        super.rightMouseDragged(with: event)
        onCameraInteractionChanged?()
    }

    override func otherMouseDragged(with event: NSEvent) {
        super.otherMouseDragged(with: event)
        onCameraInteractionChanged?()
    }

    override func scrollWheel(with event: NSEvent) {
        super.scrollWheel(with: event)
        onCameraInteractionChanged?()
    }

    override func magnify(with event: NSEvent) {
        super.magnify(with: event)
        onCameraInteractionChanged?()
    }
}

// MARK: - Shared Metal Math & Off-Thread Texture Loader Helpers

private enum SpatialMetalUtil {
    /// Right-handed perspective projection mapped to Metal NDC depth range `[0, +1]`.
    static func perspective(fovYRad: Float, aspect: Float, nearZ: Float, farZ: Float) -> simd_float4x4 {
        let yScale = 1.0 / tan(fovYRad * 0.5)
        let xScale = yScale / max(0.01, aspect)
        let zRange = farZ - nearZ
        let m22 = -farZ / zRange
        let m32 = -(farZ * nearZ) / zRange
        return simd_float4x4(columns: (
            SIMD4<Float>(xScale, 0, 0, 0),
            SIMD4<Float>(0, yScale, 0, 0),
            SIMD4<Float>(0, 0, m22, -1),
            SIMD4<Float>(0, 0, m32, 0)
        ))
    }

    static func lookAt(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let z = simd_normalize(eye - target)
        let x = simd_normalize(simd_cross(up, z))
        let y = simd_cross(z, x)
        return simd_float4x4(columns: (
            SIMD4<Float>(x.x, y.x, z.x, 0),
            SIMD4<Float>(x.y, y.y, z.y, 0),
            SIMD4<Float>(x.z, y.z, z.z, 0),
            SIMD4<Float>(-simd_dot(x, eye), -simd_dot(y, eye), -simd_dot(z, eye), 1)
        ))
    }

    static func makeSolidTexture(device: MTLDevice, rgba: [UInt8]) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: 1,
            height: 1,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        rgba.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: base, bytesPerRow: 4)
            }
        }
        return tex
    }

    static func loadSRGBOrLinearTexture(
        device: MTLDevice,
        path: String?,
        maxPixel: Int = 1024,
        asSRGB: Bool = false
    ) -> MTLTexture? {
        guard let path, !path.isEmpty,
              !ICloudPlatformService.isDataless(path: path),
              FileManager.default.fileExists(atPath: path),
              let cg = MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: maxPixel)
        else { return nil }

        let w = max(1, cg.width)
        let h = max(1, cg.height)
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ok: Bool = bytes.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  )
            else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: asSRGB ? .rgba8Unorm_srgb : .rgba8Unorm,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        bytes.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: w * 4)
            }
        }
        return tex
    }

    static func loadHDRTexture(device: MTLDevice, url: URL, maxPixel: Int = 2048) -> MTLTexture? {
        guard !ICloudPlatformService.isDataless(path: url.path),
              FileManager.default.fileExists(atPath: url.path)
        else { return nil }

        if let cg = MediaImageDecoder.loadHDRCGImage(atPath: url.path, maxPixelSize: maxPixel)
            ?? MediaImageDecoder.loadCGImage(atPath: url.path, maxPixelSize: maxPixel)
        {
            let w = max(1, cg.width)
            let h = max(1, cg.height)
            var floatData = [Float](repeating: 0, count: w * h * 4)
            let linCS = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
                | CGImageAlphaInfo.premultipliedLast.rawValue

            let ok: Bool = floatData.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress,
                      let ctx = CGContext(
                        data: base,
                        width: w,
                        height: h,
                        bitsPerComponent: 32,
                        bytesPerRow: w * 16,
                        space: linCS,
                        bitmapInfo: bitmapInfo
                      )
                else { return false }
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            if ok, let tex = makeFloat32Texture(device: device, width: w, height: h, floats: floatData) {
                return tex
            }
        }

        // Pure-Swift Radiance `.hdr` (RLE RGBE) fallback when ImageIO cannot decode non-standard headers
        if url.pathExtension.lowercased() == "hdr",
           let decoded = RadianceHDRDecoder.decodeToFloatRGBA(url: url, maxPixel: maxPixel)
        {
            return makeFloat32Texture(device: device, width: decoded.width, height: decoded.height, floats: decoded.floats)
        }

        return nil
    }

    private static func makeFloat32Texture(device: MTLDevice, width: Int, height: Int, floats: [Float]) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba32Float,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        floats.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: width * 16)
            }
        }
        return tex
    }
}

// MARK: - Sub-Stage A: Metal Real-Time PBR Material Ball Viewport (Emissive + ORM + Normal Y-Flip)

private struct MetalPBRVertex {
    var position: SIMD3<Float>
    var normal: SIMD3<Float>
    var tangent: SIMD3<Float>
    var uv: SIMD2<Float>
}

private struct MetalPBRUniforms {
    var mvp: simd_float4x4
    var cameraPos: SIMD4<Float>
    var lightDir: SIMD4<Float>
    var params: SIMD4<Float>      // x=tiling, y=channel, z=hasEnvTex, w=hasNormalTex
    var extraParams: SIMD4<Float> // x=flipNormalY, y=hasEmissive, z=roughChan(0=R,1=G), w=metalChan(0=R,2=B)
}

final class Spatial3DMetalPipelineCache: @unchecked Sendable {
    static let shared = Spatial3DMetalPipelineCache()

    struct FormatKey: Hashable {
        let colorFormat: UInt
        let depthFormat: UInt
    }

    final class DeviceBundle {
        let device: MTLDevice
        let commandQueue: MTLCommandQueue?
        var pbrLibrary: MTLLibrary?
        var pbrLibraryCompiled: Bool = false
        var pbrPipelines: [FormatKey: MTLRenderPipelineState] = [:]
        var pbrDepthState: MTLDepthStencilState?

        var hdriLibrary: MTLLibrary?
        var hdriLibraryCompiled: Bool = false
        var hdriPipelines: [UInt: MTLRenderPipelineState] = [:]

        var splatLibrary: MTLLibrary?
        var splatLibraryCompiled: Bool = false
        var splatPipelines: [FormatKey: MTLRenderPipelineState] = [:]
        var splatDepthState: MTLDepthStencilState?

        init(device: MTLDevice) {
            self.device = device
            self.commandQueue = device.makeCommandQueue()
        }
    }

    private let lock = NSLock()
    private var bundles: [ObjectIdentifier: DeviceBundle] = [:]

    private func bundle(for device: MTLDevice) -> DeviceBundle {
        let key = ObjectIdentifier(device)
        lock.lock()
        if let existing = bundles[key] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let created = DeviceBundle(device: device)
        lock.lock()
        if let raced = bundles[key] {
            lock.unlock()
            return raced
        }
        bundles[key] = created
        lock.unlock()
        return created
    }

    func commandQueue(for device: MTLDevice) -> MTLCommandQueue? {
        bundle(for: device).commandQueue
    }

    func pbrResources(
        for device: MTLDevice,
        colorPixelFormat: MTLPixelFormat,
        depthStencilPixelFormat: MTLPixelFormat
    ) -> (queue: MTLCommandQueue?, pipeline: MTLRenderPipelineState?, depthState: MTLDepthStencilState?) {
        let b = bundle(for: device)
        let fmtKey = FormatKey(colorFormat: colorPixelFormat.rawValue, depthFormat: depthStencilPixelFormat.rawValue)

        lock.lock()
        if let existingPSO = b.pbrPipelines[fmtKey], let existingDepth = b.pbrDepthState {
            let q = b.commandQueue
            lock.unlock()
            return (q, existingPSO, existingDepth)
        }
        let needLib = !b.pbrLibraryCompiled
        let cachedLib = b.pbrLibrary
        let existingDepth = b.pbrDepthState
        lock.unlock()

        let lib: MTLLibrary?
        if needLib {
            let compiled: MTLLibrary?
            do {
                compiled = try device.makeLibrary(source: kMetalPBRShaderSource, options: nil)
            } catch {
                let msg = "[Spatial3DMetalRenderers] PBR Metal shader compile failed: \(error.localizedDescription)"
                fputs("\(msg)\n", stderr)
                TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
                compiled = nil
            }
            lock.lock()
            if !b.pbrLibraryCompiled {
                b.pbrLibrary = compiled
                b.pbrLibraryCompiled = true
            }
            lib = b.pbrLibrary
            lock.unlock()
        } else {
            lib = cachedLib
        }

        let builtPSO: MTLRenderPipelineState?
        if let lib, let vf = lib.makeFunction(name: "pbr_vertex"), let ff = lib.makeFunction(name: "pbr_fragment") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vf
            desc.fragmentFunction = ff
            desc.colorAttachments[0].pixelFormat = colorPixelFormat
            desc.depthAttachmentPixelFormat = depthStencilPixelFormat
            builtPSO = try? device.makeRenderPipelineState(descriptor: desc)
        } else {
            builtPSO = nil
        }

        let builtDepth: MTLDepthStencilState?
        if let existingDepth {
            builtDepth = existingDepth
        } else {
            let dDesc = MTLDepthStencilDescriptor()
            dDesc.depthCompareFunction = .less
            dDesc.isDepthWriteEnabled = true
            builtDepth = device.makeDepthStencilState(descriptor: dDesc)
        }

        lock.lock()
        if let builtPSO, b.pbrPipelines[fmtKey] == nil {
            b.pbrPipelines[fmtKey] = builtPSO
        }
        if b.pbrDepthState == nil {
            b.pbrDepthState = builtDepth
        }
        let res = (b.commandQueue, b.pbrPipelines[fmtKey], b.pbrDepthState)
        lock.unlock()
        return res
    }

    func hdriResources(
        for device: MTLDevice,
        colorPixelFormat: MTLPixelFormat
    ) -> (queue: MTLCommandQueue?, pipeline: MTLRenderPipelineState?) {
        let b = bundle(for: device)
        let fmtKey = colorPixelFormat.rawValue

        lock.lock()
        if let existingPSO = b.hdriPipelines[fmtKey] {
            let q = b.commandQueue
            lock.unlock()
            return (q, existingPSO)
        }
        let needLib = !b.hdriLibraryCompiled
        let cachedLib = b.hdriLibrary
        lock.unlock()

        let lib: MTLLibrary?
        if needLib {
            let compiled: MTLLibrary?
            do {
                compiled = try device.makeLibrary(source: kMetalHDRI360ShaderSource, options: nil)
            } catch {
                let msg = "[Spatial3DMetalRenderers] HDRI360 Metal shader compile failed: \(error.localizedDescription)"
                fputs("\(msg)\n", stderr)
                TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
                compiled = nil
            }
            lock.lock()
            if !b.hdriLibraryCompiled {
                b.hdriLibrary = compiled
                b.hdriLibraryCompiled = true
            }
            lib = b.hdriLibrary
            lock.unlock()
        } else {
            lib = cachedLib
        }

        let builtPSO: MTLRenderPipelineState?
        if let lib, let vf = lib.makeFunction(name: "hdri_vertex"), let ff = lib.makeFunction(name: "hdri_fragment") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vf
            desc.fragmentFunction = ff
            desc.colorAttachments[0].pixelFormat = colorPixelFormat
            builtPSO = try? device.makeRenderPipelineState(descriptor: desc)
        } else {
            builtPSO = nil
        }

        lock.lock()
        if let builtPSO, b.hdriPipelines[fmtKey] == nil {
            b.hdriPipelines[fmtKey] = builtPSO
        }
        let res = (b.commandQueue, b.hdriPipelines[fmtKey])
        lock.unlock()
        return res
    }

    func splatResources(
        for device: MTLDevice,
        colorPixelFormat: MTLPixelFormat,
        depthStencilPixelFormat: MTLPixelFormat
    ) -> (queue: MTLCommandQueue?, pipeline: MTLRenderPipelineState?, depthState: MTLDepthStencilState?) {
        let b = bundle(for: device)
        let fmtKey = FormatKey(colorFormat: colorPixelFormat.rawValue, depthFormat: depthStencilPixelFormat.rawValue)

        lock.lock()
        if let existingPSO = b.splatPipelines[fmtKey], let existingDepth = b.splatDepthState {
            let q = b.commandQueue
            lock.unlock()
            return (q, existingPSO, existingDepth)
        }
        let needLib = !b.splatLibraryCompiled
        let cachedLib = b.splatLibrary
        let existingDepth = b.splatDepthState
        lock.unlock()

        let lib: MTLLibrary?
        if needLib {
            let compiled: MTLLibrary?
            do {
                compiled = try device.makeLibrary(source: kMetalGaussianSplatShaderSource, options: nil)
            } catch {
                let msg = "[Spatial3DMetalRenderers] GaussianSplat Metal shader compile failed: \(error.localizedDescription)"
                fputs("\(msg)\n", stderr)
                TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
                compiled = nil
            }
            lock.lock()
            if !b.splatLibraryCompiled {
                b.splatLibrary = compiled
                b.splatLibraryCompiled = true
            }
            lib = b.splatLibrary
            lock.unlock()
        } else {
            lib = cachedLib
        }

        let builtPSO: MTLRenderPipelineState?
        if let lib, let vf = lib.makeFunction(name: "splat_vertex"), let ff = lib.makeFunction(name: "splat_fragment") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vf
            desc.fragmentFunction = ff
            desc.colorAttachments[0].pixelFormat = colorPixelFormat
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            desc.colorAttachments[0].sourceAlphaBlendFactor = .one
            desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            desc.depthAttachmentPixelFormat = depthStencilPixelFormat
            builtPSO = try? device.makeRenderPipelineState(descriptor: desc)
        } else {
            builtPSO = nil
        }

        let builtDepth: MTLDepthStencilState?
        if let existingDepth {
            builtDepth = existingDepth
        } else {
            // Disable depth writes for back-to-front alpha-blended Gaussian splats (prevents black edge punch-through)
            let dDesc = MTLDepthStencilDescriptor()
            dDesc.depthCompareFunction = .always
            dDesc.isDepthWriteEnabled = false
            builtDepth = device.makeDepthStencilState(descriptor: dDesc)
        }

        lock.lock()
        if let builtPSO, b.splatPipelines[fmtKey] == nil {
            b.splatPipelines[fmtKey] = builtPSO
        }
        if b.splatDepthState == nil {
            b.splatDepthState = builtDepth
        }
        let res = (b.commandQueue, b.splatPipelines[fmtKey], b.splatDepthState)
        lock.unlock()
        return res
    }
}

private let kMetalPBRShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct PBRVert {
    float3 position;
    float3 normal;
    float3 tangent;
    float2 uv;
};

struct PBRUniforms {
    float4x4 mvp;
    float4 cameraPos;
    float4 lightDir;
    float4 params;
    float4 extraParams;
};

struct PBRFragIn {
    float4 position [[position]];
    float3 worldPos;
    float3 normal;
    float3 tangent;
    float2 uv;
};

vertex PBRFragIn pbr_vertex(
    const device PBRVert* verts [[buffer(0)]],
    constant PBRUniforms& u [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    PBRVert v = verts[vid];
    PBRFragIn o;
    o.position = u.mvp * float4(v.position, 1.0);
    o.worldPos = v.position;
    o.normal = normalize(v.normal);
    o.tangent = normalize(v.tangent);
    o.uv = v.uv;
    return o;
}

static float3 aces_tonemap(float3 x) {
    return clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), 0.0, 1.0);
}

static float3 sample_env(float3 dir, texture2d<float> envTex, sampler s, bool hasEnv) {
    float3 d = normalize(dir);
    if (hasEnv) {
        float u = 0.5 + atan2(d.x, d.z) / (2.0 * M_PI_F);
        float v = 0.5 - asin(clamp(d.y, -1.0, 1.0)) / M_PI_F;
        return envTex.sample(s, float2(u, v)).rgb;
    }
    float sky = smoothstep(-0.2, 0.85, d.y);
    float3 base = mix(float3(0.08, 0.09, 0.11), float3(0.55, 0.62, 0.74), sky);
    float softbox = pow(max(0.0, dot(d, normalize(float3(0.55, 0.72, 0.42)))), 18.0) * 2.2;
    float rim = pow(max(0.0, dot(d, normalize(float3(-0.65, 0.35, -0.68)))), 10.0) * 0.9;
    return base + float3(softbox + rim);
}

fragment float4 pbr_fragment(
    PBRFragIn in [[stage_in]],
    constant PBRUniforms& u [[buffer(0)]],
    texture2d<float> albedoTex [[texture(0)]],
    texture2d<float> normalTex [[texture(1)]],
    texture2d<float> roughTex [[texture(2)]],
    texture2d<float> metalTex [[texture(3)]],
    texture2d<float> aoTex [[texture(4)]],
    texture2d<float> envTex [[texture(5)]],
    texture2d<float> emissiveTex [[texture(6)]],
    texture2d<float> heightTex [[texture(7)]]
) {
    constexpr sampler s(address::repeat, filter::linear);
    constexpr sampler envS(address::clamp_to_edge, filter::linear);

    float2 uv = in.uv * u.params.x;
    int channel = int(u.params.y + 0.5);
    bool flipNormalY = u.extraParams.x > 0.5;
    bool roughUsesGreen = u.extraParams.z > 0.5;
    bool metalUsesBlue = u.extraParams.w > 1.5;
    bool hasHeight = u.lightDir.w > 0.5;

    float3 Ngeom = normalize(in.normal);
    float3 T = normalize(in.tangent - Ngeom * dot(Ngeom, in.tangent));
    float3 B = cross(Ngeom, T);
    float3 V = normalize(u.cameraPos.xyz - in.worldPos);

    // Subtle tangent-space parallax UV offset when a height/displacement map is present
    if (hasHeight && channel == 0) {
        float h = heightTex.sample(s, uv).r - 0.5;
        float3 Vtan = float3(dot(V, T), dot(V, B), max(0.25, dot(V, Ngeom)));
        uv -= (Vtan.xy / Vtan.z) * (h * 0.022);
    }

    float3 albedo = albedoTex.sample(s, uv).rgb;
    float3 nMap = normalTex.sample(s, uv).rgb;
    float4 roughSample = roughTex.sample(s, uv);
    float4 metalSample = metalTex.sample(s, uv);
    float rough = clamp(roughUsesGreen ? roughSample.g : roughSample.r, 0.04, 1.0);
    float metal = clamp(metalUsesBlue ? metalSample.b : metalSample.r, 0.0, 1.0);
    float ao = clamp(aoTex.sample(s, uv).r, 0.0, 1.0);
    float3 emissive = (u.extraParams.y > 0.5) ? emissiveTex.sample(s, uv).rgb : float3(0.0);

    if (channel == 1) return float4(pow(max(albedo, 0.0), 1.0 / 2.2), 1.0);
    if (channel == 2) {
        float3 nPreview = flipNormalY ? float3(nMap.r, 1.0 - nMap.g, nMap.b) : nMap;
        return float4(nPreview, 1.0);
    }
    if (channel == 3) return float4(float3(rough), 1.0);
    if (channel == 4) return float4(float3(metal), 1.0);
    if (channel == 5) return float4(float3(ao), 1.0);
    if (channel == 6) return float4(pow(max(emissive, 0.0), 1.0 / 2.2), 1.0);

    float3 N = Ngeom;
    if (u.params.w > 0.5) {
        float3 tn = nMap * 2.0 - 1.0;
        if (flipNormalY) {
            tn.y = -tn.y;
        }
        tn = normalize(tn);
        N = normalize(T * tn.x + B * tn.y + N * tn.z);
    } else if (hasHeight) {
        float eps = 1.0 / max(256.0, float(heightTex.get_width()));
        float hL = heightTex.sample(s, uv - float2(eps, 0.0)).r;
        float hR = heightTex.sample(s, uv + float2(eps, 0.0)).r;
        float hD = heightTex.sample(s, uv - float2(0.0, eps)).r;
        float hU = heightTex.sample(s, uv + float2(0.0, eps)).r;
        float3 bumpN = normalize(float3((hL - hR) * 2.4, (hD - hU) * 2.4, 1.0));
        N = normalize(T * bumpN.x + B * bumpN.y + N * bumpN.z);
    }

    float3 L = normalize(u.lightDir.xyz);
    float3 H = normalize(V + L);

    float NdotL = max(dot(N, L), 0.0);
    float NdotV = max(dot(N, V), 0.001);
    float NdotH = max(dot(N, H), 0.0);
    float HdotV = max(dot(H, V), 0.0);

    float3 F0 = mix(float3(0.04), albedo, metal);
    float3 F = F0 + (1.0 - F0) * pow(1.0 - HdotV, 5.0);

    float a = rough * rough;
    float a2 = a * a;
    float denom = NdotH * NdotH * (a2 - 1.0) + 1.0;
    float D = a2 / max(1e-5, M_PI_F * denom * denom);

    float k = (rough + 1.0) * (rough + 1.0) / 8.0;
    float G = (NdotV / (NdotV * (1.0 - k) + k)) * (NdotL / (NdotL * (1.0 - k) + k));

    float3 spec = (D * G * F) / max(1e-4, 4.0 * NdotV * NdotL);
    float3 kD = (1.0 - F) * (1.0 - metal);
    float3 direct = (kD * albedo / M_PI_F + spec) * float3(2.8, 2.74, 2.66) * NdotL;

    bool hasEnv = u.params.z > 0.5;
    float3 R = reflect(-V, N);
    float3 envSpec = sample_env(R, envTex, envS, hasEnv) * (1.0 - rough * 0.72);
    float3 envDiff = sample_env(N, envTex, envS, hasEnv) * 0.42;
    float3 Fenv = F0 + (max(float3(1.0 - rough), F0) - F0) * pow(1.0 - NdotV, 5.0);
    float3 ambient = ((1.0 - Fenv) * (1.0 - metal) * albedo * envDiff + Fenv * envSpec) * ao;

    float3 color = aces_tonemap(direct + ambient + emissive);
    color = pow(color, 1.0 / 2.2);
    return float4(color, 1.0);
}
"""

private struct DecodedPBRTextures: @unchecked Sendable {
    let albedo: MTLTexture?
    let normal: MTLTexture?
    let hasCustomNormal: Bool
    let roughness: MTLTexture?
    let metallic: MTLTexture?
    let ao: MTLTexture?
    let emissive: MTLTexture?
    let hasCustomEmissive: Bool
    let height: MTLTexture?
    let hasCustomHeight: Bool
    let roughnessUsesGreen: Bool
    let metallicUsesBlue: Bool
}

struct MetalPBRMaterialViewport: NSViewRepresentable {
    let maps: SpatialPBRTextureSet
    let shape: PBRPrimitiveShape
    let channel: PBRChannelInspect
    let tiling: Float
    let flipNormalY: Bool
    var lightAzimuthDeg: Float = 42.0
    let envHDRIPath: String?
    let onLoadingChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> InteractiveOrbitMTKView {
        let view = InteractiveOrbitMTKView()
        view.device = TroveMetalCapabilities.sharedDevice
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.clearColor = MTLClearColor(red: 0.08, green: 0.085, blue: 0.105, alpha: 1.0)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = context.coordinator
        context.coordinator.setup(view: view)
        context.coordinator.update(
            maps: maps,
            shape: shape,
            channel: channel,
            tiling: tiling,
            flipNormalY: flipNormalY,
            lightAzimuthDeg: lightAzimuthDeg,
            envPath: envHDRIPath,
            onLoadingChanged: onLoadingChanged
        )
        return view
    }

    func updateNSView(_ view: InteractiveOrbitMTKView, context: Context) {
        context.coordinator.update(
            maps: maps,
            shape: shape,
            channel: channel,
            tiling: tiling,
            flipNormalY: flipNormalY,
            lightAzimuthDeg: lightAzimuthDeg,
            envPath: envHDRIPath,
            onLoadingChanged: onLoadingChanged
        )
    }

    static func dismantleNSView(_ nsView: InteractiveOrbitMTKView, coordinator: Coordinator) {
        coordinator.teardown(view: nsView)
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        private weak var mtkView: InteractiveOrbitMTKView?
        private var device: MTLDevice?
        private var queue: MTLCommandQueue?
        private var pipeline: MTLRenderPipelineState?
        private var depthState: MTLDepthStencilState?

        private var meshes: [PBRPrimitiveShape: (vb: MTLBuffer, ib: MTLBuffer, count: Int)] = [:]
        private var currentShape: PBRPrimitiveShape = .sphere
        private var currentChannel: PBRChannelInspect = .final
        private var currentTiling: Float = 1.0
        private var currentFlipNormalY: Bool = false
        private var lastAppliedLightAzimuthDeg: Float = 42.0
        private var loadedMaps: SpatialPBRTextureSet? = nil
        private var loadedEnvPath: String? = nil

        private var albedoTex: MTLTexture?
        private var normalTex: MTLTexture?
        private var roughTex: MTLTexture?
        private var metalTex: MTLTexture?
        private var aoTex: MTLTexture?
        private var emissiveTex: MTLTexture?
        private var heightTex: MTLTexture?
        private var envTex: MTLTexture?
        private var hasCustomNormal: Bool = false
        private var hasCustomEmissive: Bool = false
        private var hasCustomHeight: Bool = false
        private var hasCustomEnv: Bool = false
        private var roughnessUsesGreen: Bool = false
        private var metallicUsesBlue: Bool = false

        private var textureLoadTask: Task<Void, Never>? = nil
        private var envLoadTask: Task<Void, Never>? = nil

        private var yaw: Float = 0.42
        private var pitch: Float = 0.25
        private var lightYaw: Float = 42.0 * .pi / 180.0
        private var distance: Float = 2.85

        func setup(view: InteractiveOrbitMTKView) {
            self.mtkView = view
            guard let dev = view.device else { return }
            self.device = dev

            // Seed lightweight 1x1 fallback textures so draws never block waiting for 4K decodes
            albedoTex = SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [185, 190, 200, 255])
            normalTex = SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [128, 128, 255, 255])
            roughTex = SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [115, 115, 115, 255])
            metalTex = SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [12, 12, 12, 255])
            aoTex = SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [255, 255, 255, 255])
            emissiveTex = SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [0, 0, 0, 255])
            heightTex = SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [128, 128, 128, 255])
            envTex = SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [32, 34, 42, 255])

            view.onDragDelta = { [weak self] dx, dy in
                guard let self else { return }
                if NSEvent.modifierFlags.contains(.option) {
                    self.lightYaw += Float(dx) * 0.012
                } else {
                    self.yaw += Float(dx) * 0.01
                    self.pitch = max(-1.35, min(1.35, self.pitch + Float(dy) * 0.01))
                }
                self.mtkView?.needsDisplay = true
            }
            view.onScrollDelta = { [weak self] dy in
                guard let self else { return }
                self.distance = max(1.6, min(5.2, self.distance - Float(dy) * 0.03))
                self.mtkView?.needsDisplay = true
            }
            view.onDoubleClick = { [weak self] in
                guard let self else { return }
                self.yaw = 0.42; self.pitch = 0.25; self.lightYaw = self.lastAppliedLightAzimuthDeg * .pi / 180.0; self.distance = 2.85
                self.mtkView?.needsDisplay = true
            }

            let cached = Spatial3DMetalPipelineCache.shared.pbrResources(
                for: dev,
                colorPixelFormat: view.colorPixelFormat,
                depthStencilPixelFormat: view.depthStencilPixelFormat
            )
            self.queue = cached.queue
            self.pipeline = cached.pipeline
            self.depthState = cached.depthState

            buildPrimitives(device: dev)
        }

        func update(
            maps: SpatialPBRTextureSet,
            shape: PBRPrimitiveShape,
            channel: PBRChannelInspect,
            tiling: Float,
            flipNormalY: Bool,
            lightAzimuthDeg: Float,
            envPath: String?,
            onLoadingChanged: @escaping (Bool) -> Void
        ) {
            let clampedTiling = max(1.0, min(4.0, tiling))
            var needsRedraw = false
            if currentShape != shape { currentShape = shape; needsRedraw = true }
            if currentChannel != channel { currentChannel = channel; needsRedraw = true }
            if abs(currentTiling - clampedTiling) > 0.001 { currentTiling = clampedTiling; needsRedraw = true }
            if currentFlipNormalY != flipNormalY { currentFlipNormalY = flipNormalY; needsRedraw = true }
            if abs(lastAppliedLightAzimuthDeg - lightAzimuthDeg) > 0.1 {
                lastAppliedLightAzimuthDeg = lightAzimuthDeg
                lightYaw = lightAzimuthDeg * .pi / 180.0
                needsRedraw = true
            }

            if let dev = device {
                if loadedMaps != maps {
                    loadedMaps = maps
                    textureLoadTask?.cancel()
                    onLoadingChanged(true)
                    textureLoadTask = Task { @MainActor [weak self] in
                        let decoded = await Task.detached(priority: .userInitiated) { () -> DecodedPBRTextures in
                            var texCache: [String: MTLTexture] = [:]

                            func loadCached(_ path: String?, asSRGB: Bool) -> MTLTexture? {
                                guard let path, !path.isEmpty else { return nil }
                                let key = "\(asSRGB ? "s" : "l")|\(path)"
                                if let hit = texCache[key] { return hit }
                                if let loaded = SpatialMetalUtil.loadSRGBOrLinearTexture(device: dev, path: path, maxPixel: 2048, asSRGB: asSRGB) {
                                    texCache[key] = loaded
                                    return loaded
                                }
                                return nil
                            }

                            let albedo = loadCached(maps.albedo, asSRGB: true)
                                ?? SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [185, 190, 200, 255])
                            let loadedNorm = loadCached(maps.normal, asSRGB: false)
                            let normal = loadedNorm ?? SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [128, 128, 255, 255])
                            let rough = loadCached(maps.roughness, asSRGB: false)
                                ?? SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [115, 115, 115, 255])
                            let metal = loadCached(maps.metallic, asSRGB: false)
                                ?? SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [12, 12, 12, 255])
                            let ao = loadCached(maps.ao, asSRGB: false)
                                ?? SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [255, 255, 255, 255])
                            let loadedEmissive = loadCached(maps.emissive, asSRGB: true)
                            let emissive = loadedEmissive ?? SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [0, 0, 0, 255])
                            let loadedHeight = loadCached(maps.height, asSRGB: false)
                            let height = loadedHeight ?? SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [128, 128, 128, 255])

                            return DecodedPBRTextures(
                                albedo: albedo,
                                normal: normal,
                                hasCustomNormal: loadedNorm != nil,
                                roughness: rough,
                                metallic: metal,
                                ao: ao,
                                emissive: emissive,
                                hasCustomEmissive: loadedEmissive != nil,
                                height: height,
                                hasCustomHeight: loadedHeight != nil,
                                roughnessUsesGreen: maps.roughnessUsesGreen && (maps.roughness != nil),
                                metallicUsesBlue: maps.metallicUsesBlue && (maps.metallic != nil)
                            )
                        }.value
                        guard !Task.isCancelled, let self else { return }
                        self.albedoTex = decoded.albedo
                        self.normalTex = decoded.normal
                        self.hasCustomNormal = decoded.hasCustomNormal
                        self.roughTex = decoded.roughness
                        self.metalTex = decoded.metallic
                        self.aoTex = decoded.ao
                        self.emissiveTex = decoded.emissive
                        self.hasCustomEmissive = decoded.hasCustomEmissive
                        self.heightTex = decoded.height
                        self.hasCustomHeight = decoded.hasCustomHeight
                        self.roughnessUsesGreen = decoded.roughnessUsesGreen
                        self.metallicUsesBlue = decoded.metallicUsesBlue
                        onLoadingChanged(false)
                        self.mtkView?.needsDisplay = true
                    }
                }

                if loadedEnvPath != envPath {
                    loadedEnvPath = envPath
                    envLoadTask?.cancel()
                    if let envPath, !envPath.isEmpty {
                        let envURL = URL(fileURLWithPath: envPath)
                        envLoadTask = Task { @MainActor [weak self] in
                            let tex = await Task.detached(priority: .userInitiated) {
                                SpatialMetalUtil.loadHDRTexture(device: dev, url: envURL, maxPixel: 1024)
                            }.value
                            guard !Task.isCancelled, let self else { return }
                            if let tex {
                                self.envTex = tex
                                self.hasCustomEnv = true
                            } else {
                                self.envTex = SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [32, 34, 42, 255])
                                self.hasCustomEnv = false
                            }
                            self.mtkView?.needsDisplay = true
                        }
                    } else {
                        envTex = SpatialMetalUtil.makeSolidTexture(device: dev, rgba: [32, 34, 42, 255])
                        hasCustomEnv = false
                        needsRedraw = true
                    }
                }
            }

            if needsRedraw {
                mtkView?.needsDisplay = true
            }
        }

        func teardown(view: InteractiveOrbitMTKView) {
            textureLoadTask?.cancel()
            textureLoadTask = nil
            envLoadTask?.cancel()
            envLoadTask = nil
            view.isPaused = true
            view.delegate = nil
            view.onDragDelta = nil
            view.onPanDelta = nil
            view.onScrollDelta = nil
            view.onDoubleClick = nil
            albedoTex = nil
            normalTex = nil
            roughTex = nil
            metalTex = nil
            aoTex = nil
            emissiveTex = nil
            heightTex = nil
            envTex = nil
            meshes.removeAll()
            pipeline = nil
            depthState = nil
            queue = nil
            device = nil
            mtkView = nil
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.needsDisplay = true
        }

        func draw(in view: MTKView) {
            guard let pipe = pipeline,
                  let q = queue,
                  let mesh = meshes[currentShape],
                  let pass = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let cb = q.makeCommandBuffer(),
                  let enc = cb.makeRenderCommandEncoder(descriptor: pass)
            else { return }

            let aspect = Float(max(1, view.drawableSize.width) / max(1, view.drawableSize.height))
            let proj = SpatialMetalUtil.perspective(fovYRad: 40.0 * .pi / 180.0, aspect: aspect, nearZ: 0.1, farZ: 50.0)
            let eye = SIMD3<Float>(
                distance * cos(pitch) * sin(yaw),
                distance * sin(pitch),
                distance * cos(pitch) * cos(yaw)
            )
            let viewM = SpatialMetalUtil.lookAt(eye: eye, target: .zero, up: SIMD3<Float>(0, 1, 0))
            let lightDir = simd_normalize(SIMD3<Float>(cos(lightYaw) * 1.4, 1.35, sin(lightYaw) * 1.4))

            var uniforms = MetalPBRUniforms(
                mvp: proj * viewM,
                cameraPos: SIMD4<Float>(eye, 1),
                lightDir: SIMD4<Float>(lightDir, hasCustomHeight ? 1.0 : 0.0),
                params: SIMD4<Float>(
                    currentTiling,
                    Float(currentChannel.rawValue),
                    hasCustomEnv ? 1.0 : 0.0,
                    hasCustomNormal ? 1.0 : 0.0
                ),
                extraParams: SIMD4<Float>(
                    currentFlipNormalY ? 1.0 : 0.0,
                    hasCustomEmissive ? 1.0 : 0.0,
                    roughnessUsesGreen ? 1.0 : 0.0,
                    metallicUsesBlue ? 2.0 : 0.0
                )
            )

            enc.setRenderPipelineState(pipe)
            if let ds = depthState { enc.setDepthStencilState(ds) }
            enc.setVertexBuffer(mesh.vb, offset: 0, index: 0)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<MetalPBRUniforms>.stride, index: 1)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<MetalPBRUniforms>.stride, index: 0)
            enc.setFragmentTexture(albedoTex, index: 0)
            enc.setFragmentTexture(normalTex, index: 1)
            enc.setFragmentTexture(roughTex, index: 2)
            enc.setFragmentTexture(metalTex, index: 3)
            enc.setFragmentTexture(aoTex, index: 4)
            enc.setFragmentTexture(envTex, index: 5)
            enc.setFragmentTexture(emissiveTex, index: 6)
            enc.setFragmentTexture(heightTex, index: 7)
            enc.drawIndexedPrimitives(
                type: .triangle,
                indexCount: mesh.count,
                indexType: .uint32,
                indexBuffer: mesh.ib,
                indexBufferOffset: 0
            )
            enc.endEncoding()
            cb.present(drawable)
            cb.commit()
        }

        private func buildPrimitives(device: MTLDevice) {
            // 1. UV Sphere (48 x 28)
            var sVerts: [MetalPBRVertex] = []
            var sIdx: [UInt32] = []
            let segU = 48, segV = 28
            for iv in 0...segV {
                let v = Float(iv) / Float(segV)
                let phi = v * .pi
                for iu in 0...segU {
                    let u = Float(iu) / Float(segU)
                    let theta = u * 2.0 * .pi
                    let x = sin(phi) * cos(theta)
                    let y = cos(phi)
                    let z = sin(phi) * sin(theta)
                    let n = SIMD3<Float>(x, y, z)
                    let t = simd_normalize(SIMD3<Float>(-sin(theta), 0, cos(theta)))
                    sVerts.append(MetalPBRVertex(position: n, normal: n, tangent: t, uv: SIMD2<Float>(u * 2.0, v)))
                }
            }
            for iv in 0..<segV {
                for iu in 0..<segU {
                    let a = UInt32(iv * (segU + 1) + iu)
                    let b = a + UInt32(segU + 1)
                    sIdx.append(contentsOf: [a, b, a + 1, b, b + 1, a + 1])
                }
            }
            storeMesh(device: device, shape: .sphere, verts: sVerts, indices: sIdx)

            // 2. Unit Cube (6 faces with tangents)
            let faces: [(n: SIMD3<Float>, t: SIMD3<Float>, b: SIMD3<Float>)] = [
                (SIMD3(0, 0, 1), SIMD3(1, 0, 0), SIMD3(0, 1, 0)),
                (SIMD3(0, 0, -1), SIMD3(-1, 0, 0), SIMD3(0, 1, 0)),
                (SIMD3(1, 0, 0), SIMD3(0, 0, -1), SIMD3(0, 1, 0)),
                (SIMD3(-1, 0, 0), SIMD3(0, 0, 1), SIMD3(0, 1, 0)),
                (SIMD3(0, 1, 0), SIMD3(1, 0, 0), SIMD3(0, 0, -1)),
                (SIMD3(0, -1, 0), SIMD3(1, 0, 0), SIMD3(0, 0, 1)),
            ]
            var cVerts: [MetalPBRVertex] = []
            var cIdx: [UInt32] = []
            let hs: Float = 0.78
            for f in faces {
                let base = UInt32(cVerts.count)
                let corners: [(Float, Float, Float, Float)] = [(-1, -1, 0, 1), (1, -1, 1, 1), (1, 1, 1, 0), (-1, 1, 0, 0)]
                for c in corners {
                    let pos = (f.n + f.t * c.0 + f.b * c.1) * hs
                    cVerts.append(MetalPBRVertex(position: pos, normal: f.n, tangent: f.t, uv: SIMD2<Float>(c.2, c.3)))
                }
                cIdx.append(contentsOf: [base, base + 1, base + 2, base, base + 2, base + 3])
            }
            storeMesh(device: device, shape: .cube, verts: cVerts, indices: cIdx)

            // 3. Studio Tiled Plane
            let pVerts: [MetalPBRVertex] = [
                MetalPBRVertex(position: SIMD3(-1.15, -1.15, 0), normal: SIMD3(0, 0, 1), tangent: SIMD3(1, 0, 0), uv: SIMD2(0, 1)),
                MetalPBRVertex(position: SIMD3(1.15, -1.15, 0), normal: SIMD3(0, 0, 1), tangent: SIMD3(1, 0, 0), uv: SIMD2(1, 1)),
                MetalPBRVertex(position: SIMD3(1.15, 1.15, 0), normal: SIMD3(0, 0, 1), tangent: SIMD3(1, 0, 0), uv: SIMD2(1, 0)),
                MetalPBRVertex(position: SIMD3(-1.15, 1.15, 0), normal: SIMD3(0, 0, 1), tangent: SIMD3(1, 0, 0), uv: SIMD2(0, 0)),
            ]
            storeMesh(device: device, shape: .plane, verts: pVerts, indices: [0, 1, 2, 0, 2, 3])
        }

        private func storeMesh(device: MTLDevice, shape: PBRPrimitiveShape, verts: [MetalPBRVertex], indices: [UInt32]) {
            guard let vb = device.makeBuffer(bytes: verts, length: verts.count * MemoryLayout<MetalPBRVertex>.stride, options: .storageModeShared),
                  let ib = device.makeBuffer(bytes: indices, length: indices.count * MemoryLayout<UInt32>.stride, options: .storageModeShared)
            else { return }
            meshes[shape] = (vb, ib, indices.count)
        }
    }
}

// MARK: - Sub-Stage B: Metal 360° Equirectangular / 2D Flat HDRI Panorama & Light-Probe Spheres

private struct MetalHDRIUniforms {
    var yawPitchFovExp: SIMD4<Float> // x=yaw, y=pitch, z=tanHalfFov, w=exposureMult
    var viewportParams: SIMD4<Float> // x=aspect, y=showProbes(0/1), z=isFlat2D(0/1), w=imageAspect
}

private let kMetalHDRI360ShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct HDRIUniforms {
    float4 yawPitchFovExp;
    float4 viewportParams;
};

struct HDRIFragIn {
    float4 position [[position]];
    float2 uv;
};

vertex HDRIFragIn hdri_vertex(uint vid [[vertex_id]]) {
    float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    HDRIFragIn o;
    o.position = float4(pos[vid], 0.0, 1.0);
    o.uv = pos[vid] * 0.5 + 0.5;
    return o;
}

static float3 aces_tonemap(float3 x) {
    return clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), 0.0, 1.0);
}

static float3 sample_equirect(texture2d<float> tex, sampler s, float3 d) {
    float3 dir = normalize(d);
    float u = fract(0.5 + atan2(dir.x, dir.z) / (2.0 * M_PI_F));
    float v = clamp(0.5 - asin(clamp(dir.y, -1.0, 1.0)) / M_PI_F, 0.001, 0.999);
    return tex.sample(s, float2(u, v)).rgb;
}

fragment float4 hdri_fragment(
    HDRIFragIn in [[stage_in]],
    constant HDRIUniforms& u [[buffer(0)]],
    texture2d<float> hdriTex [[texture(0)]]
) {
    constexpr sampler s(address::repeat, filter::linear);

    float aspect = u.viewportParams.x;
    float yaw = u.yawPitchFovExp.x;
    float pitch = u.yawPitchFovExp.y;
    float tanHalfFov = u.yawPitchFovExp.z;
    float exposure = u.yawPitchFovExp.w;
    bool isFlat2D = u.viewportParams.z > 0.5;
    float imageAspect = max(0.2, u.viewportParams.w);

    float cy = cos(yaw), sy = sin(yaw);
    float3 hdr = float3(0.055, 0.06, 0.075);

    if (isFlat2D) {
        // Aspect-fitted 2D equirectangular unwrap with horizontal longitude offset via yaw
        float2 fittedUV = in.uv;
        if (aspect > imageAspect) {
            float scale = aspect / imageAspect;
            fittedUV.x = (in.uv.x - 0.5) * scale + 0.5;
        } else {
            float scale = imageAspect / aspect;
            fittedUV.y = (in.uv.y - 0.5) * scale + 0.5;
        }
        if (fittedUV.x >= 0.0 && fittedUV.x <= 1.0 && fittedUV.y >= 0.0 && fittedUV.y <= 1.0) {
            float uCoord = fract(fittedUV.x + yaw / (2.0 * M_PI_F));
            float vCoord = clamp(1.0 - fittedUV.y, 0.001, 0.999);
            hdr = hdriTex.sample(s, float2(uCoord, vCoord)).rgb * exposure;
        }
    } else {
        float2 ndc = float2(in.uv.x * 2.0 - 1.0, in.uv.y * 2.0 - 1.0);
        float3 localRay = normalize(float3(ndc.x * aspect * tanHalfFov, ndc.y * tanHalfFov, 1.0));

        // Rotate by pitch (X) then yaw (Y)
        float cp = cos(pitch), sp = sin(pitch);
        float3 rPitch = float3(localRay.x, localRay.y * cp - localRay.z * sp, localRay.y * sp + localRay.z * cp);
        float3 worldRay = float3(rPitch.x * cy + rPitch.z * sy, rPitch.y, -rPitch.x * sy + rPitch.z * cy);

        hdr = sample_equirect(hdriTex, s, worldRay) * exposure;
    }

    // Real-time analytical Chrome + Matte Diffuse light-probe spheres in bottom-left inset
    if (u.viewportParams.y > 0.5) {
        float2 pCoord = float2(in.uv.x * aspect, in.uv.y);
        float radius = 0.095;
        float2 cChrome = float2(0.13, 0.14);
        float2 cDiffuse = float2(0.35, 0.14);

        float2 dC = (pCoord - cChrome) / radius;
        float r2C = dot(dC, dC);
        if (r2C <= 1.0) {
            float nz = sqrt(max(0.0, 1.0 - r2C));
            float3 nLocal = normalize(float3(dC.x, dC.y, nz));
            float3 refl = reflect(float3(0.0, 0.0, -1.0), nLocal);
            float3 reflWorld = float3(refl.x * cy + refl.z * sy, refl.y, -refl.x * sy + refl.z * cy);
            hdr = sample_equirect(hdriTex, s, reflWorld) * exposure;
            float border = smoothstep(0.92, 1.0, r2C);
            hdr = mix(hdr, float3(0.9, 0.94, 1.0), border * 0.55);
        }

        float2 dD = (pCoord - cDiffuse) / radius;
        float r2D = dot(dD, dD);
        if (r2D <= 1.0) {
            float nz = sqrt(max(0.0, 1.0 - r2D));
            float3 nLocal = normalize(float3(dD.x, dD.y, nz));
            float3 nWorld = normalize(float3(nLocal.x * cy + nLocal.z * sy, nLocal.y, -nLocal.x * sy + nLocal.z * cy));
            // 5-tap hemisphere irradiance estimate for smooth matte diffuse probe
            float3 up = abs(nWorld.y) < 0.9 ? float3(0, 1, 0) : float3(1, 0, 0);
            float3 tx = normalize(cross(up, nWorld));
            float3 ty = cross(nWorld, tx);
            float3 irr = sample_equirect(hdriTex, s, nWorld) * 0.40
                + sample_equirect(hdriTex, s, normalize(nWorld + tx * 0.65)) * 0.15
                + sample_equirect(hdriTex, s, normalize(nWorld - tx * 0.65)) * 0.15
                + sample_equirect(hdriTex, s, normalize(nWorld + ty * 0.65)) * 0.15
                + sample_equirect(hdriTex, s, normalize(nWorld - ty * 0.65)) * 0.15;
            hdr = irr * 0.55 * exposure;
            float border = smoothstep(0.92, 1.0, r2D);
            hdr = mix(hdr, float3(0.9, 0.94, 1.0), border * 0.55);
        }
    }

    float3 ldr = pow(aces_tonemap(max(hdr, 0.0)), 1.0 / 2.2);
    return float4(ldr, 1.0);
}
"""

struct MetalHDRI360Viewport: NSViewRepresentable {
    let hdriURL: URL
    let exposureEV: Float
    let showLightProbes: Bool
    let viewMode: HDRIViewMode
    let onLoadingChanged: (Bool) -> Void
    let onLoadFailed: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> InteractiveOrbitMTKView {
        let view = InteractiveOrbitMTKView()
        view.device = TroveMetalCapabilities.sharedDevice
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.06, green: 0.065, blue: 0.08, alpha: 1.0)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = context.coordinator
        context.coordinator.setup(view: view)
        context.coordinator.update(
            url: hdriURL,
            exposureEV: exposureEV,
            showProbes: showLightProbes,
            viewMode: viewMode,
            onLoadingChanged: onLoadingChanged,
            onLoadFailed: onLoadFailed
        )
        return view
    }

    func updateNSView(_ view: InteractiveOrbitMTKView, context: Context) {
        context.coordinator.update(
            url: hdriURL,
            exposureEV: exposureEV,
            showProbes: showLightProbes,
            viewMode: viewMode,
            onLoadingChanged: onLoadingChanged,
            onLoadFailed: onLoadFailed
        )
    }

    static func dismantleNSView(_ nsView: InteractiveOrbitMTKView, coordinator: Coordinator) {
        coordinator.teardown(view: nsView)
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        private weak var mtkView: InteractiveOrbitMTKView?
        private var device: MTLDevice?
        private var queue: MTLCommandQueue?
        private var pipeline: MTLRenderPipelineState?
        private var hdriTex: MTLTexture?
        private var imageAspect: Float = 2.0
        private var loadedPath: String = ""
        private var loadTask: Task<Void, Never>? = nil

        private var yaw: Float = 0.0
        private var pitch: Float = 0.0
        private var fovDeg: Float = 72.0
        private var exposureEV: Float = 0.0
        private var showProbes: Bool = true
        private var viewMode: HDRIViewMode = .sphere360

        func setup(view: InteractiveOrbitMTKView) {
            self.mtkView = view
            guard let dev = view.device else { return }
            self.device = dev

            view.onDragDelta = { [weak self] dx, dy in
                guard let self else { return }
                self.yaw -= Float(dx) * 0.007
                // Natural grab-pan direction: dragging downward pulls the sky down
                self.pitch = max(-1.45, min(1.45, self.pitch - Float(dy) * 0.007))
                self.mtkView?.needsDisplay = true
            }
            view.onScrollDelta = { [weak self] dy in
                guard let self else { return }
                self.fovDeg = max(28.0, min(115.0, self.fovDeg - Float(dy) * 0.6))
                self.mtkView?.needsDisplay = true
            }
            view.onDoubleClick = { [weak self] in
                guard let self else { return }
                self.yaw = 0; self.pitch = 0; self.fovDeg = 72.0
                self.mtkView?.needsDisplay = true
            }

            let cached = Spatial3DMetalPipelineCache.shared.hdriResources(
                for: dev,
                colorPixelFormat: view.colorPixelFormat
            )
            self.queue = cached.queue
            self.pipeline = cached.pipeline
        }

        func update(
            url: URL,
            exposureEV: Float,
            showProbes: Bool,
            viewMode: HDRIViewMode,
            onLoadingChanged: @escaping (Bool) -> Void,
            onLoadFailed: @escaping (String) -> Void
        ) {
            var needsRedraw = false
            if abs(self.exposureEV - exposureEV) > 0.001 { self.exposureEV = exposureEV; needsRedraw = true }
            if self.showProbes != showProbes { self.showProbes = showProbes; needsRedraw = true }
            if self.viewMode != viewMode { self.viewMode = viewMode; needsRedraw = true }

            if loadedPath != url.path, let dev = device {
                loadedPath = url.path
                hdriTex = nil
                loadTask?.cancel()
                onLoadingChanged(true)
                loadTask = Task { @MainActor [weak self] in
                    let tex = await Task.detached(priority: .userInitiated) {
                        SpatialMetalUtil.loadHDRTexture(device: dev, url: url, maxPixel: 2048)
                    }.value
                    guard !Task.isCancelled, let self else { return }
                    onLoadingChanged(false)
                    if let tex {
                        self.hdriTex = tex
                        self.imageAspect = Float(max(1, tex.width)) / Float(max(1, tex.height))
                        self.mtkView?.needsDisplay = true
                    } else {
                        onLoadFailed(TroveL10n.t("spatial.hdri.error.decode_failed", fallback: "无法解码此 HDRI 全景文件，请确认文件完整或使用默认应用打开"))
                    }
                }
            } else if needsRedraw {
                mtkView?.needsDisplay = true
            }
        }

        func teardown(view: InteractiveOrbitMTKView) {
            loadTask?.cancel()
            loadTask = nil
            view.isPaused = true
            view.delegate = nil
            view.onDragDelta = nil
            view.onScrollDelta = nil
            view.onDoubleClick = nil
            hdriTex = nil
            pipeline = nil
            queue = nil
            device = nil
            mtkView = nil
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.needsDisplay = true
        }

        func draw(in view: MTKView) {
            guard let pipe = pipeline,
                  let q = queue,
                  let tex = hdriTex,
                  let pass = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let cb = q.makeCommandBuffer(),
                  let enc = cb.makeRenderCommandEncoder(descriptor: pass)
            else { return }

            let aspect = Float(max(1, view.drawableSize.width) / max(1, view.drawableSize.height))
            let tanHalf = tan((fovDeg * .pi / 180.0) * 0.5)
            let expMult = pow(2.0, exposureEV)
            var uniforms = MetalHDRIUniforms(
                yawPitchFovExp: SIMD4<Float>(yaw, pitch, tanHalf, expMult),
                viewportParams: SIMD4<Float>(
                    aspect,
                    showProbes ? 1.0 : 0.0,
                    viewMode == .flat2D ? 1.0 : 0.0,
                    imageAspect
                )
            )

            enc.setRenderPipelineState(pipe)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<MetalHDRIUniforms>.stride, index: 0)
            enc.setFragmentTexture(tex, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cb.present(drawable)
            cb.commit()
        }
    }
}

// MARK: - Sub-Stage C: Enhanced 3D Model Viewport (Shaded / Wireframe / Clay / Normals + Turntable + Animations + Reset)

private struct OffThreadLoaded3DPackage: @unchecked Sendable {
    let result: Loaded3DSceneResult
    let stats: Spatial3DGeometryStats
}

private enum OffThread3DLoadOutcome: @unchecked Sendable {
    case loaded(OffThreadLoaded3DPackage)
    case fallbackQuickLook(reason: String)
    case failed(reason: String)
}

struct SpatialEnhanced3DViewport: NSViewRepresentable {
    let modelURL: URL
    let shadingMode: Model3DShadingMode
    let autoRotate: Bool
    let isAnimationPlaying: Bool
    let resetCameraToken: Int
    let reduceMotion: Bool
    let envHDRIPath: String?
    var envIntensity: Float = 1.15
    var pbrTryOn: SpatialPBRTryOnSelection? = nil
    var morphWeightOverride: Float? = nil
    var cameraSync: SpatialSyncedCameraCoordinator? = nil
    var cameraSyncPeerID: String = ""
    let onLoadStateChanged: (Spatial3DLoadState) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> InteractiveSpatialSCNView {
        let view = InteractiveSpatialSCNView()
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = false
        view.antialiasingMode = .multisampling4X
        view.backgroundColor = NSColor(red: 0.085, green: 0.09, blue: 0.105, alpha: 1.0)
        context.coordinator.reduceMotion = reduceMotion
        context.coordinator.attach(to: view, cameraSync: cameraSync, peerID: cameraSyncPeerID)
        context.coordinator.load(
            url: modelURL,
            into: view,
            shading: shadingMode,
            autoRotate: autoRotate,
            isAnimationPlaying: isAnimationPlaying,
            envPath: envHDRIPath,
            envIntensity: envIntensity,
            pbrTryOn: pbrTryOn,
            morphWeightOverride: morphWeightOverride,
            onLoadStateChanged: onLoadStateChanged
        )
        return view
    }

    func updateNSView(_ view: InteractiveSpatialSCNView, context: Context) {
        context.coordinator.reduceMotion = reduceMotion
        context.coordinator.syncCameraRegistration(cameraSync: cameraSync, peerID: cameraSyncPeerID, on: view)
        if context.coordinator.loadedPath != modelURL.path {
            context.coordinator.load(
                url: modelURL,
                into: view,
                shading: shadingMode,
                autoRotate: autoRotate,
                isAnimationPlaying: isAnimationPlaying,
                envPath: envHDRIPath,
                envIntensity: envIntensity,
                pbrTryOn: pbrTryOn,
                morphWeightOverride: morphWeightOverride,
                onLoadStateChanged: onLoadStateChanged
            )
        } else {
            context.coordinator.applyPBRTryOn(pbrTryOn, on: view)
            context.coordinator.applyShading(shadingMode, on: view, force: false)
            context.coordinator.applyMorphOverride(morphWeightOverride, on: view)
            context.coordinator.applyPlaybackAndTurntable(
                autoRotate: autoRotate,
                isAnimationPlaying: isAnimationPlaying,
                on: view
            )
            context.coordinator.applyEnvironment(envPath: envHDRIPath, intensity: envIntensity, on: view)
            context.coordinator.applyResetIfNeeded(token: resetCameraToken, on: view)
        }
    }

    static func dismantleNSView(_ nsView: InteractiveSpatialSCNView, coordinator: Coordinator) {
        coordinator.teardown(view: nsView)
    }

    @MainActor
    final class Coordinator: NSObject {
        private static let turntableActionKey = "trove_turntable_rotate"

        var loadedPath: String = ""
        var reduceMotion: Bool = false
        private weak var scnView: InteractiveSpatialSCNView?
        private var doubleClickRecognizer: NSClickGestureRecognizer?

        private var originalMaterials: [ObjectIdentifier: [SCNMaterial]] = [:]
        private var originalMorphWeights: [ObjectIdentifier: [CGFloat]] = [:]
        private var defaultEnvContents: Any? = nil
        private var appliedEnvPath: String? = nil
        private var appliedEnvIntensity: Float = 1.15
        private var appliedPBRSelection: SpatialPBRTryOnSelection? = nil
        private var activePBRTryOnMaterial: SCNMaterial? = nil
        private var appliedMorphOverride: Float? = nil
        private var appliedMode: Model3DShadingMode = .shaded
        private var appliedResetToken: Int = 0
        private var desiredAutoRotate: Bool = false
        private var desiredAnimPlaying: Bool = true
        private var isUserInteracting: Bool = false

        private weak var cameraSync: SpatialSyncedCameraCoordinator?
        private var cameraSyncPeerID: String = ""
        private var isApplyingRemoteCamera: Bool = false
        private var cameraPollTimer: Timer? = nil
        private var lastBroadcastTransform: simd_float4x4? = nil

        private var modelContainer: SCNNode? = nil
        private var studioCameraNode: SCNNode? = nil
        private var initialCameraPosition: SCNVector3 = SCNVector3(0, 0.5, 3.0)
        private var animationPlayers: [SCNAnimationPlayer] = []
        private var hasAnimations: Bool = false

        private var loadTask: Task<Void, Never>? = nil
        private var envTask: Task<Void, Never>? = nil
        private var pbrTask: Task<Void, Never>? = nil
        private var resumeTurntableTask: Task<Void, Never>? = nil

        private lazy var clayMaterial: SCNMaterial = {
            let m = SCNMaterial()
            m.lightingModel = .physicallyBased
            m.diffuse.contents = NSColor(white: 0.78, alpha: 1.0)
            m.roughness.contents = NSNumber(value: 0.65)
            m.metalness.contents = NSNumber(value: 0.0)
            return m
        }()

        private lazy var normalMaterial: SCNMaterial = {
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.shaderModifiers = [
                .fragment: """
                float3 n = normalize(_surface.normal);
                _output.color = float4(n * 0.5 + 0.5, 1.0);
                """
            ]
            return m
        }()

        func attach(
            to view: InteractiveSpatialSCNView,
            cameraSync: SpatialSyncedCameraCoordinator?,
            peerID: String
        ) {
            self.scnView = view
            let click = NSClickGestureRecognizer(target: self, action: #selector(handleDoubleClick(_:)))
            click.numberOfClicksRequired = 2
            click.delaysPrimaryMouseButtonEvents = false
            view.addGestureRecognizer(click)
            self.doubleClickRecognizer = click

            view.onUserInteractionActiveChanged = { [weak self, weak view] active in
                guard let self, let view else { return }
                self.setUserInteracting(active, on: view)
                if active {
                    self.startCameraBroadcastTimer(for: view)
                } else {
                    self.broadcastCurrentCamera(from: view)
                    self.stopCameraBroadcastTimer()
                }
            }
            view.onCameraInteractionChanged = { [weak self, weak view] in
                guard let self, let view else { return }
                self.broadcastCurrentCamera(from: view)
            }
            syncCameraRegistration(cameraSync: cameraSync, peerID: peerID, on: view)
        }

        func syncCameraRegistration(
            cameraSync: SpatialSyncedCameraCoordinator?,
            peerID: String,
            on view: InteractiveSpatialSCNView
        ) {
            if self.cameraSync !== cameraSync || self.cameraSyncPeerID != peerID {
                if !self.cameraSyncPeerID.isEmpty {
                    self.cameraSync?.unregister(peerID: self.cameraSyncPeerID)
                }
                self.cameraSync = cameraSync
                self.cameraSyncPeerID = peerID
                if let cameraSync, !peerID.isEmpty {
                    cameraSync.register(peerID: peerID) { [weak self, weak view] pose in
                        guard let self, let view else { return }
                        self.applyRemoteCameraPose(pose, on: view)
                    }
                }
            }
        }

        private func startCameraBroadcastTimer(for view: InteractiveSpatialSCNView) {
            guard cameraSync != nil, !cameraSyncPeerID.isEmpty else { return }
            cameraPollTimer?.invalidate()
            cameraPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self, weak view] _ in
                Task { @MainActor [weak self, weak view] in
                    guard let self, let view else { return }
                    self.broadcastCurrentCamera(from: view)
                }
            }
        }

        private func stopCameraBroadcastTimer() {
            cameraPollTimer?.invalidate()
            cameraPollTimer = nil
        }

        private func broadcastCurrentCamera(from view: SCNView) {
            guard !isApplyingRemoteCamera,
                  let sync = cameraSync,
                  !cameraSyncPeerID.isEmpty,
                  let pov = view.pointOfView
            else { return }
            let transform = pov.presentation.simdWorldTransform
            if let prev = lastBroadcastTransform,
               simd_length(prev.columns.3 - transform.columns.3) < 1e-4,
               simd_length(prev.columns.2 - transform.columns.2) < 1e-4
            {
                return
            }
            lastBroadcastTransform = transform
            let tgt = view.defaultCameraController.target
            let fov = pov.camera?.fieldOfView ?? 45.0
            sync.broadcast(
                from: cameraSyncPeerID,
                pose: SpatialSyncedCameraCoordinator.CameraPose(
                    transform: transform,
                    target: SIMD3<Float>(Float(tgt.x), Float(tgt.y), Float(tgt.z)),
                    fieldOfView: fov
                )
            )
        }

        private func applyRemoteCameraPose(_ pose: SpatialSyncedCameraCoordinator.CameraPose, on view: SCNView) {
            guard let pov = view.pointOfView ?? studioCameraNode else { return }
            isApplyingRemoteCamera = true
            defer { isApplyingRemoteCamera = false }
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0.0
            pov.simdTransform = pose.transform
            pov.camera?.fieldOfView = pose.fieldOfView
            view.pointOfView = pov
            view.defaultCameraController.target = SCNVector3(
                CGFloat(pose.target.x),
                CGFloat(pose.target.y),
                CGFloat(pose.target.z)
            )
            SCNTransaction.commit()
            lastBroadcastTransform = pose.transform
        }

        @objc private func handleDoubleClick(_ sender: NSClickGestureRecognizer) {
            guard let view = scnView else { return }
            resetCamera(on: view)
        }

        func load(
            url: URL,
            into view: InteractiveSpatialSCNView,
            shading: Model3DShadingMode,
            autoRotate: Bool,
            isAnimationPlaying: Bool,
            envPath: String?,
            envIntensity: Float,
            pbrTryOn: SpatialPBRTryOnSelection?,
            morphWeightOverride: Float?,
            onLoadStateChanged: @escaping (Spatial3DLoadState) -> Void
        ) {
            loadTask?.cancel()
            envTask?.cancel()
            pbrTask?.cancel()
            resumeTurntableTask?.cancel()
            loadedPath = url.path
            originalMaterials.removeAll()
            originalMorphWeights.removeAll()
            appliedEnvPath = nil
            appliedEnvIntensity = envIntensity
            appliedPBRSelection = nil
            activePBRTryOnMaterial = nil
            appliedMorphOverride = nil
            modelContainer = nil
            studioCameraNode = nil
            animationPlayers.removeAll()
            hasAnimations = false
            desiredAutoRotate = autoRotate
            desiredAnimPlaying = isAnimationPlaying

            // Unconditionally clear wireframe/debug flags before loading next scene
            view.debugOptions = []
            view.isPlaying = false
            view.scene = nil
            onLoadStateChanged(.loading)

            loadTask = Task { @MainActor [weak self, weak view] in
                let outcome = await Task.detached(priority: .userInitiated) {
                    Self.loadAndAnalyzeOffThread(url: url)
                }.value
                guard !Task.isCancelled, let self, let view else { return }

                switch outcome {
                case .loaded(let pkg):
                    let loaded = pkg.result
                    loaded.scene.rootNode.enumerateChildNodes { node, _ in
                        if let geom = node.geometry {
                            self.originalMaterials[ObjectIdentifier(geom)] = geom.materials
                        }
                        if let morpher = node.morpher, !morpher.targets.isEmpty {
                            let saved = (0..<morpher.targets.count).map { morpher.weight(forTargetAt: $0) }
                            self.originalMorphWeights[ObjectIdentifier(node)] = saved
                        }
                    }
                    self.defaultEnvContents = loaded.scene.lightingEnvironment.contents
                    self.modelContainer = loaded.modelContainer
                    self.initialCameraPosition = loaded.initialCameraPosition
                    self.animationPlayers = loaded.animationPlayers
                    self.hasAnimations = pkg.stats.hasAnimations

                    view.scene = loaded.scene
                    if let cam = loaded.scene.rootNode.childNode(withName: "trove_studio_camera", recursively: true) {
                        self.studioCameraNode = cam
                        view.pointOfView = cam
                    }
                    if let latest = self.cameraSync?.latestPose {
                        self.applyRemoteCameraPose(latest, on: view)
                    }

                    // Always force-sync debugOptions and materials on new scene load (fixes sticky wireframe bug)
                    self.applyShading(shading, on: view, force: true)
                    self.applyPBRTryOn(pbrTryOn, on: view)
                    self.applyMorphOverride(morphWeightOverride, on: view)
                    self.applyPlaybackAndTurntable(
                        autoRotate: self.desiredAutoRotate,
                        isAnimationPlaying: self.desiredAnimPlaying,
                        on: view
                    )
                    self.applyEnvironment(envPath: envPath, intensity: envIntensity, on: view)
                    onLoadStateChanged(.loaded(pkg.stats))

                case .fallbackQuickLook(let reason):
                    view.debugOptions = []
                    view.isPlaying = false
                    view.scene = nil
                    onLoadStateChanged(.fallbackQuickLook(reason: reason))

                case .failed(let reason):
                    view.debugOptions = []
                    view.isPlaying = false
                    view.scene = nil
                    onLoadStateChanged(.failed(reason: reason))
                }
            }
        }

        private nonisolated static func loadAndAnalyzeOffThread(url: URL) -> OffThread3DLoadOutcome {
            guard FileManager.default.fileExists(atPath: url.path) else {
                return .failed(reason: TroveL10n.t("spatial.3d.error.file_missing", fallback: "模型文件不存在或所在磁盘已离线"))
            }
            if ICloudPlatformService.isDataless(path: url.path) {
                return .failed(reason: TroveL10n.t("spatial.3d.error.icloud_stub", fallback: "模型文件尚未从 iCloud Drive 下载到本地"))
            }

            let ext = url.pathExtension.lowercased()
            let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            if fileSize <= 0 {
                return .failed(reason: TroveL10n.t("spatial.3d.error.empty_file", fallback: "模型文件为空或已损坏"))
            }

            if (ext == "glb" || ext == "gltf") && fileSize > GlbModelLoader.maxFileSizeBytes {
                return .fallbackQuickLook(
                    reason: TroveL10n.t("spatial.3d.fallback.too_large", fallback: "模型体积超过 256 MB 交互上限，已切换系统 QuickLook 预览")
                )
            }

            // Early check for unsupported required glTF extensions before full load
            if ext == "glb" || ext == "gltf",
               let unsupportedExt = GlbModelLoader.detectUnsupportedExtension(atPath: url.path)
            {
                return .fallbackQuickLook(reason: diagnosticMessage(forUnsupportedGltfExt: unsupportedExt))
            }

            if let loaded = Lightbox3DSceneLoader.loadScene(from: url) {
                let stats = computeGeometryStats(loaded: loaded)
                return .loaded(OffThreadLoaded3DPackage(result: loaded, stats: stats))
            }

            // Classify fallback reason accurately
            let quickLookFriendlyExts: Set<String> = ["fbx", "blend", "c4d", "3mf", "vdb", "max", "ma", "mb", "lwo", "ztl", "zpr"]
            if quickLookFriendlyExts.contains(ext) {
                return .fallbackQuickLook(
                    reason: TroveL10n.f(
                        "spatial.3d.fallback.format",
                        fallback: "%@ 格式暂不支持原生交互网格解析，已切换系统 QuickLook 预览",
                        ext.uppercased()
                    )
                )
            }

            return .fallbackQuickLook(
                reason: TroveL10n.f(
                    "spatial.3d.fallback.unparseable",
                    fallback: "无法直接解析此 %@ 模型，已切换系统 QuickLook 预览",
                    ext.isEmpty ? "3D" : ext.uppercased()
                )
            )
        }

        private nonisolated static func diagnosticMessage(forUnsupportedGltfExt extName: String) -> String {
            switch extName {
            case "KHR_draco_mesh_compression":
                return TroveL10n.t("spatial.3d.fallback.draco", fallback: "检测到 Draco 网格压缩（KHR_draco_mesh_compression），已切换系统 QuickLook 预览")
            case "EXT_meshopt_compression":
                return TroveL10n.t("spatial.3d.fallback.meshopt", fallback: "检测到 Meshopt 压缩（EXT_meshopt_compression），已切换系统 QuickLook 预览")
            case "KHR_texture_basisu":
                return TroveL10n.t("spatial.3d.fallback.ktx2", fallback: "检测到 KTX2 / BasisU 压缩纹理（KHR_texture_basisu），已切换系统 QuickLook 预览")
            default:
                return TroveL10n.f("spatial.3d.fallback.gltf_ext", fallback: "检测到未支持的 glTF 扩展（%@），已切换系统 QuickLook 预览", extName)
            }
        }

        private nonisolated static func computeGeometryStats(loaded: Loaded3DSceneResult) -> Spatial3DGeometryStats {
            var triCount = 0
            var vertCount = 0
            var uniqueMaterials = Set<ObjectIdentifier>()
            var distinctAnimKeys = Set<String>()
            var skinnedNodeCount = 0
            var uniqueBones = Set<ObjectIdentifier>()
            var morphTargetCount = 0

            loaded.modelContainer.enumerateChildNodes { node, _ in
                if let geom = node.geometry {
                    for mat in geom.materials {
                        uniqueMaterials.insert(ObjectIdentifier(mat))
                    }
                    if let vSrc = geom.sources(for: .vertex).first {
                        vertCount += vSrc.vectorCount
                    }
                    for elem in geom.elements {
                        switch elem.primitiveType {
                        case .triangles, .triangleStrip, .polygon:
                            triCount += elem.primitiveCount
                        default:
                            break
                        }
                    }
                }
                if let skinner = node.skinner {
                    skinnedNodeCount += 1
                    for bone in skinner.bones {
                        uniqueBones.insert(ObjectIdentifier(bone))
                    }
                }
                if let morpher = node.morpher {
                    morphTargetCount += morpher.targets.count
                }
                for key in node.animationKeys {
                    distinctAnimKeys.insert(key)
                }
            }

            let (minV, maxV) = loaded.modelContainer.boundingBox
            let w = Float(abs(maxV.x - minV.x))
            let h = Float(abs(maxV.y - minV.y))
            let d = Float(abs(maxV.z - minV.z))
            let animCount = !distinctAnimKeys.isEmpty ? distinctAnimKeys.count : (loaded.hasAnimations ? 1 : 0)

            return Spatial3DGeometryStats(
                meshNodeCount: loaded.meshNodeCount,
                triangleCount: triCount,
                vertexCount: max(vertCount, loaded.vertexEstimate),
                materialCount: uniqueMaterials.count,
                animationCount: animCount,
                maxAnimationDuration: loaded.maxAnimationDuration,
                boundsWidth: w.isFinite ? w : 0,
                boundsHeight: h.isFinite ? h : 0,
                boundsDepth: d.isFinite ? d : 0,
                skinnedNodeCount: skinnedNodeCount,
                boneCount: uniqueBones.count,
                morphTargetCount: morphTargetCount
            )
        }

        func applyPBRTryOn(_ selection: SpatialPBRTryOnSelection?, on view: SCNView) {
            guard appliedPBRSelection != selection else { return }
            appliedPBRSelection = selection
            pbrTask?.cancel()
            pbrTask = nil

            guard let selection else {
                activePBRTryOnMaterial = nil
                applyShading(appliedMode, on: view, force: true)
                return
            }

            pbrTask = Task { @MainActor [weak self, weak view] in
                let material = await Task.detached(priority: .userInitiated) {
                    SpatialStageEnvironment.buildPBRTryOnSCNMaterialOffThread(selection, maxPixelSize: 1024)
                }.value
                guard !Task.isCancelled, let self, let view, self.appliedPBRSelection == selection else {
                    return
                }
                self.activePBRTryOnMaterial = material
                self.applyShading(self.appliedMode, on: view, force: true)
            }
        }

        func applyMorphOverride(_ overrideWeight: Float?, on view: SCNView) {
            guard appliedMorphOverride != overrideWeight, let scene = view.scene else { return }
            appliedMorphOverride = overrideWeight

            scene.rootNode.enumerateChildNodes { node, _ in
                guard let morpher = node.morpher, !morpher.targets.isEmpty else { return }
                if let w = overrideWeight {
                    let clamped = CGFloat(max(0.0, min(1.0, w)))
                    for idx in 0..<morpher.targets.count {
                        morpher.setWeight(clamped, forTargetAt: idx)
                    }
                } else if let saved = originalMorphWeights[ObjectIdentifier(node)] {
                    for idx in 0..<min(saved.count, morpher.targets.count) {
                        morpher.setWeight(saved[idx], forTargetAt: idx)
                    }
                }
            }
        }

        func applyShading(_ mode: Model3DShadingMode, on view: SCNView, force: Bool) {
            // Unconditionally sync wireframe debugOptions so switching models can never leave wireframe stuck ON
            view.debugOptions = (mode == .wireframe) ? [.renderAsWireframe] : []

            guard let scene = view.scene else { return }
            guard force || appliedMode != mode else { return }
            appliedMode = mode

            scene.rootNode.enumerateChildNodes { node, _ in
                guard let geom = node.geometry else { return }
                let orig = originalMaterials[ObjectIdentifier(geom)]
                switch mode {
                case .shaded:
                    if let tryOnMat = activePBRTryOnMaterial {
                        geom.materials = [tryOnMat]
                    } else if let orig {
                        geom.materials = orig
                    }
                case .wireframe:
                    if let orig { geom.materials = orig }
                case .clay:
                    geom.materials = [clayMaterial]
                case .normals:
                    geom.materials = [normalMaterial]
                }
            }
        }

        func applyPlaybackAndTurntable(autoRotate: Bool, isAnimationPlaying: Bool, on view: SCNView) {
            desiredAutoRotate = autoRotate
            desiredAnimPlaying = isAnimationPlaying
            syncPlaybackAndTurntable(on: view)
        }

        private func setUserInteracting(_ active: Bool, on view: SCNView) {
            isUserInteracting = active
            resumeTurntableTask?.cancel()
            resumeTurntableTask = nil
            if active {
                modelContainer?.removeAction(forKey: Self.turntableActionKey)
            } else if desiredAutoRotate {
                resumeTurntableTask = Task { @MainActor [weak self, weak view] in
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    guard !Task.isCancelled, let self, let view, !self.isUserInteracting else { return }
                    self.syncPlaybackAndTurntable(on: view)
                }
            }
        }

        private func syncPlaybackAndTurntable(on view: SCNView) {
            guard view.scene != nil else {
                view.isPlaying = false
                return
            }

            if hasAnimations {
                for player in animationPlayers {
                    player.paused = !desiredAnimPlaying
                }
            }

            if let container = modelContainer {
                if desiredAutoRotate && !isUserInteracting {
                    if container.action(forKey: Self.turntableActionKey) == nil {
                        let spin = SCNAction.repeatForever(SCNAction.rotateBy(x: 0, y: .pi * 2, z: 0, duration: 14.0))
                        container.runAction(spin, forKey: Self.turntableActionKey)
                    }
                } else {
                    container.removeAction(forKey: Self.turntableActionKey)
                }
            }

            view.isPlaying = (hasAnimations && desiredAnimPlaying) || (desiredAutoRotate && !isUserInteracting)
        }

        func applyResetIfNeeded(token: Int, on view: SCNView) {
            guard token != appliedResetToken else { return }
            appliedResetToken = token
            resetCamera(on: view)
        }

        func resetCamera(on view: SCNView) {
            guard view.scene != nil else { return }
            SCNTransaction.begin()
            SCNTransaction.animationDuration = reduceMotion ? 0.0 : 0.30
            modelContainer?.eulerAngles = SCNVector3Zero
            if let cam = studioCameraNode {
                cam.position = initialCameraPosition
                cam.look(at: SCNVector3Zero)
                view.pointOfView = cam
            }
            view.defaultCameraController.target = SCNVector3Zero
            SCNTransaction.commit()
            broadcastCurrentCamera(from: view)
        }

        func applyEnvironment(envPath: String?, intensity: Float, on view: SCNView) {
            guard let scene = view.scene else { return }
            if appliedEnvPath == envPath {
                if abs(appliedEnvIntensity - intensity) > 0.005 {
                    appliedEnvIntensity = intensity
                    scene.lightingEnvironment.intensity = CGFloat(intensity)
                }
                return
            }
            appliedEnvPath = envPath
            appliedEnvIntensity = intensity
            envTask?.cancel()
            envTask = nil

            guard let envPath, !envPath.isEmpty else {
                scene.lightingEnvironment.contents = defaultEnvContents
                scene.lightingEnvironment.intensity = CGFloat(intensity)
                return
            }

            if let cached = SpatialStageEnvironment.shared.cachedEnvironmentCGImage(for: envPath) {
                scene.lightingEnvironment.contents = cached
                scene.lightingEnvironment.intensity = CGFloat(intensity)
                return
            }

            let targetIntensity = CGFloat(intensity)
            envTask = Task { @MainActor [weak self, weak view] in
                let decoded = await Task.detached(priority: .userInitiated) {
                    SpatialStageEnvironment.decodeEnvironmentCGImageOffThread(path: envPath, maxPixelSize: 1024)
                }.value
                guard !Task.isCancelled, let self, let view, let activeScene = view.scene, self.appliedEnvPath == envPath else {
                    return
                }
                if let img = decoded {
                    SpatialStageEnvironment.shared.storeCachedEnvironmentCGImage(img, for: envPath)
                    activeScene.lightingEnvironment.contents = img
                    activeScene.lightingEnvironment.intensity = targetIntensity
                } else {
                    activeScene.lightingEnvironment.contents = self.defaultEnvContents
                    activeScene.lightingEnvironment.intensity = targetIntensity
                }
            }
        }

        func teardown(view: InteractiveSpatialSCNView) {
            loadTask?.cancel()
            loadTask = nil
            envTask?.cancel()
            envTask = nil
            pbrTask?.cancel()
            pbrTask = nil
            resumeTurntableTask?.cancel()
            resumeTurntableTask = nil
            stopCameraBroadcastTimer()
            if !cameraSyncPeerID.isEmpty {
                cameraSync?.unregister(peerID: cameraSyncPeerID)
                cameraSyncPeerID = ""
            }
            cameraSync = nil
            view.onUserInteractionActiveChanged = nil
            view.onCameraInteractionChanged = nil
            if let rec = doubleClickRecognizer {
                view.removeGestureRecognizer(rec)
                doubleClickRecognizer = nil
            }
            view.isPlaying = false
            view.debugOptions = []
            for player in animationPlayers {
                player.stop()
            }
            view.scene?.rootNode.enumerateChildNodes { node, _ in
                node.removeAllActions()
                node.removeAllAnimations()
            }
            view.scene = nil
            view.pointOfView = nil
            animationPlayers.removeAll()
            originalMaterials.removeAll()
            originalMorphWeights.removeAll()
            activePBRTryOnMaterial = nil
            defaultEnvContents = nil
            modelContainer = nil
            studioCameraNode = nil
            scnView = nil
        }
    }
}

// MARK: - Sub-Stage D: 3DGS `.splat` / `.ply` Point-Cloud Splat Preview (Scale + Opacity + Back-to-Front Radix Sort)

struct GaussianSplatPoint: Sendable {
    var positionAndScale: SIMD4<Float> // xyz = normalized position, w = normalized world radiusScale
    var color: SIMD4<Float>            // rgba (alpha = sigmoid opacity)
}

struct LoadedGaussianCloud: Sendable {
    let points: [GaussianSplatPoint]
    let totalInFile: Int
    let boundingRadius: Float
}

enum GaussianSplatLoader {
    /// Hard point cap to guarantee bounded GPU/RAM footprint even on multi-million-splat `.ply`/`.splat` files.
    static let maxRenderedPoints = 180_000
    private static let shC0: Float = 0.28209479177387814

    static func looksLikeGaussianPLY(url: URL) -> Bool {
        guard !ICloudPlatformService.isDataless(path: url.path),
              let fh = try? FileHandle(forReadingFrom: url)
        else { return false }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 2048),
              let txt = String(data: head, encoding: .ascii)
        else { return false }
        return txt.hasPrefix("ply") && (txt.contains("f_dc_0") || txt.contains("opacity") || txt.contains("scale_0"))
    }

    static func load(from url: URL) -> LoadedGaussianCloud? {
        guard !ICloudPlatformService.isDataless(path: url.path),
              FileManager.default.fileExists(atPath: url.path)
        else { return nil }
        let ext = url.pathExtension.lowercased()
        if ext == "splat" {
            return loadSplatBinary(url: url)
        }
        if ext == "ply" {
            return loadPLY(url: url)
        }
        return nil
    }

    /// Parses standard 32-byte Antimatter15 `.splat` records with streaming stride subsampling.
    private static func loadSplatBinary(url: URL) -> LoadedGaussianCloud? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileBytes = attrs[.size] as? Int64,
              fileBytes >= 32
        else { return nil }

        let total = Int(fileBytes / 32)
        let strideStep = max(1, Int(ceil(Double(total) / Double(maxRenderedPoints))))
        let targetCount = min(maxRenderedPoints, (total + strideStep - 1) / strideStep)

        guard !ICloudPlatformService.isDataless(path: url.path),
              let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }

        var rawPts: [GaussianSplatPoint] = []
        rawPts.reserveCapacity(targetCount)

        let recordsPerChunk = 16_384
        var globalIdx = 0
        while globalIdx < total && rawPts.count < maxRenderedPoints {
            let chunkBytes = min(recordsPerChunk, total - globalIdx) * 32
            guard let data = try? fh.read(upToCount: chunkBytes), data.count >= 32 else { break }
            let countInChunk = data.count / 32
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                for i in 0..<countInChunk {
                    defer { globalIdx += 1 }
                    if (globalIdx % strideStep) != 0 { continue }
                    let off = i * 32
                    let px = readF32(base, off)
                    let py = readF32(base, off + 4)
                    let pz = readF32(base, off + 8)
                    guard px.isFinite && py.isFinite && pz.isFinite else { continue }
                    let sx = abs(readF32(base, off + 12))
                    let sy = abs(readF32(base, off + 16))
                    let sz = abs(readF32(base, off + 20))
                    let rawAvg = (sx.isFinite && sy.isFinite && sz.isFinite) ? ((sx + sy + sz) / 3.0) : 0.015
                    let avgScale = max(0.0005, min(10.0, rawAvg))
                    let u8 = base.advanced(by: off + 24).assumingMemoryBound(to: UInt8.self)
                    let col = SIMD4<Float>(
                        Float(u8[0]) / 255.0,
                        Float(u8[1]) / 255.0,
                        Float(u8[2]) / 255.0,
                        max(0.04, Float(u8[3]) / 255.0)
                    )
                    rawPts.append(GaussianSplatPoint(positionAndScale: SIMD4(px, -py, -pz, avgScale), color: col))
                }
            }
        }
        return normalizeCloud(rawPts, totalInFile: total, hasExplicitWorldScale: true)
    }

    /// Parses binary_little_endian or ASCII `.ply` Gaussian Splat / point cloud files with OOM stride cap,
    /// `scale_0/1/2` (`exp` clamped) and `opacity` (sigmoid) extraction.
    private static func loadPLY(url: URL) -> LoadedGaussianCloud? {
        guard !ICloudPlatformService.isDataless(path: url.path),
              let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let headerBuf = try? fh.read(upToCount: 8192), !headerBuf.isEmpty else { return nil }

        let marker = Data("end_header\n".utf8)
        let crlfMarker = Data("end_header\r\n".utf8)
        let headerRange: Range<Data.Index>
        if let r = headerBuf.range(of: marker) {
            headerRange = r
        } else if let r = headerBuf.range(of: crlfMarker) {
            headerRange = r
        } else {
            return nil
        }

        let headerEndOffset = UInt64(headerRange.upperBound)
        guard let headerStr = String(data: headerBuf.subdata(in: 0..<headerRange.lowerBound), encoding: .ascii) else {
            return nil
        }

        var isBinaryLE = false
        var isAscii = false
        var vertexCount = 0
        var inVertexElement = false
        var props: [(name: String, type: String, byteOffset: Int, byteSize: Int)] = []
        var rowStride = 0

        for rawLine in headerStr.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !parts.isEmpty else { continue }
            if parts[0] == "format" && parts.count >= 2 {
                if parts[1] == "binary_little_endian" { isBinaryLE = true }
                else if parts[1] == "ascii" { isAscii = true }
            } else if parts[0] == "element" && parts.count >= 3 {
                if parts[1] == "vertex" {
                    vertexCount = Int(parts[2]) ?? 0
                    inVertexElement = true
                } else {
                    inVertexElement = false
                }
            } else if parts[0] == "property" && inVertexElement && parts.count >= 3 && parts[1] != "list" {
                let sz = plyTypeSize(parts[1])
                props.append((parts[2], parts[1], rowStride, sz))
                rowStride += sz
            }
        }

        guard vertexCount > 0 else { return nil }
        let propMap = Dictionary(
            props.enumerated().map { ($0.element.name, ($0.offset, $0.element)) },
            uniquingKeysWith: { first, _ in first }
        )
        guard let pxProp = propMap["x"], let pyProp = propMap["y"], let pzProp = propMap["z"] else {
            return nil
        }

        let scale0Prop = propMap["scale_0"]
        let scale1Prop = propMap["scale_1"]
        let scale2Prop = propMap["scale_2"]
        let opacityProp = propMap["opacity"]
        let hasExplicitScale = (scale0Prop != nil && scale1Prop != nil && scale2Prop != nil)

        let strideStep = max(1, Int(ceil(Double(vertexCount) / Double(maxRenderedPoints))))
        var rawPts: [GaussianSplatPoint] = []
        rawPts.reserveCapacity(min(maxRenderedPoints, vertexCount))

        if isBinaryLE && rowStride >= 12 {
            try? fh.seek(toOffset: headerEndOffset)
            let rowsPerChunk = max(1, (512 * 1024) / rowStride)
            var idx = 0
            while idx < vertexCount && rawPts.count < maxRenderedPoints {
                let wantRows = min(rowsPerChunk, vertexCount - idx)
                guard let chunk = try? fh.read(upToCount: wantRows * rowStride), chunk.count >= rowStride else { break }
                let gotRows = chunk.count / rowStride
                chunk.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    for i in 0..<gotRows {
                        defer { idx += 1 }
                        if (idx % strideStep) != 0 { continue }
                        let off = i * rowStride
                        let x = readPLYFloat(base, off: off, prop: pxProp.1)
                        let y = readPLYFloat(base, off: off, prop: pyProp.1)
                        let z = readPLYFloat(base, off: off, prop: pzProp.1)
                        guard x.isFinite && y.isFinite && z.isFinite else { continue }

                        let alpha: Float = opacityProp.map {
                            let rawOp = readPLYFloat(base, off: off, prop: $0.1)
                            let clamped = max(-12.0, min(12.0, rawOp.isFinite ? rawOp : 0.0))
                            return max(0.04, min(1.0, 1.0 / (1.0 + exp(-clamped))))
                        } ?? 0.92

                        let radiusScale: Float
                        if let s0p = scale0Prop, let s1p = scale1Prop, let s2p = scale2Prop {
                            let l0 = max(-10.0, min(4.0, readPLYFloat(base, off: off, prop: s0p.1)))
                            let l1 = max(-10.0, min(4.0, readPLYFloat(base, off: off, prop: s1p.1)))
                            let l2 = max(-10.0, min(4.0, readPLYFloat(base, off: off, prop: s2p.1)))
                            let avg = (exp(l0) + exp(l1) + exp(l2)) / 3.0
                            radiusScale = max(0.0005, min(10.0, avg.isFinite ? avg : 0.012))
                        } else {
                            radiusScale = 0.012
                        }

                        let col: SIMD4<Float>
                        if let dc0 = propMap["f_dc_0"], let dc1 = propMap["f_dc_1"], let dc2 = propMap["f_dc_2"] {
                            let r = max(0, min(1, 0.5 + shC0 * readPLYFloat(base, off: off, prop: dc0.1)))
                            let g = max(0, min(1, 0.5 + shC0 * readPLYFloat(base, off: off, prop: dc1.1)))
                            let b = max(0, min(1, 0.5 + shC0 * readPLYFloat(base, off: off, prop: dc2.1)))
                            col = SIMD4(r, g, b, alpha)
                        } else if let rp = propMap["red"], let gp = propMap["green"], let bp = propMap["blue"] {
                            let div: Float = rp.1.byteSize == 1 ? 255.0 : 1.0
                            col = SIMD4(
                                readPLYFloat(base, off: off, prop: rp.1) / div,
                                readPLYFloat(base, off: off, prop: gp.1) / div,
                                readPLYFloat(base, off: off, prop: bp.1) / div,
                                alpha
                            )
                        } else {
                            col = SIMD4(0.75, 0.82, 0.92, alpha)
                        }
                        rawPts.append(GaussianSplatPoint(positionAndScale: SIMD4(x, -y, -z, radiusScale), color: col))
                    }
                }
            }
        } else if isAscii {
            // Bounded ASCII read (up to 32 MiB)
            try? fh.seek(toOffset: headerEndOffset)
            guard let bodyData = try? fh.read(upToCount: 32 * 1024 * 1024),
                  let text = String(data: bodyData, encoding: .ascii)
            else { return nil }
            var idx = 0
            for line in text.split(whereSeparator: \.isNewline) {
                if idx >= vertexCount || rawPts.count >= maxRenderedPoints { break }
                defer { idx += 1 }
                if (idx % strideStep) != 0 { continue }
                let cols = line.split(whereSeparator: \.isWhitespace)
                guard cols.count > max(pxProp.0, max(pyProp.0, pzProp.0)),
                      let x = Float(cols[pxProp.0]),
                      let y = Float(cols[pyProp.0]),
                      let z = Float(cols[pzProp.0]),
                      x.isFinite, y.isFinite, z.isFinite
                else { continue }

                let alpha: Float = {
                    if let op = opacityProp, cols.count > op.0, let rawOp = Float(cols[op.0]), rawOp.isFinite {
                        let clamped = max(-12.0, min(12.0, rawOp))
                        return max(0.04, min(1.0, 1.0 / (1.0 + exp(-clamped))))
                    }
                    return 0.92
                }()

                let radiusScale: Float = {
                    if let s0p = scale0Prop, let s1p = scale1Prop, let s2p = scale2Prop,
                       cols.count > max(s0p.0, max(s1p.0, s2p.0)),
                       let v0 = Float(cols[s0p.0]), let v1 = Float(cols[s1p.0]), let v2 = Float(cols[s2p.0])
                    {
                        let avg = (exp(max(-10, min(4, v0))) + exp(max(-10, min(4, v1))) + exp(max(-10, min(4, v2)))) / 3.0
                        return max(0.0005, min(10.0, avg.isFinite ? avg : 0.012))
                    }
                    return 0.012
                }()

                var col = SIMD4<Float>(0.75, 0.82, 0.92, alpha)
                if let dc0 = propMap["f_dc_0"], let dc1 = propMap["f_dc_1"], let dc2 = propMap["f_dc_2"],
                   cols.count > max(dc0.0, max(dc1.0, dc2.0)),
                   let c0 = Float(cols[dc0.0]), let c1 = Float(cols[dc1.0]), let c2 = Float(cols[dc2.0])
                {
                    col = SIMD4(
                        max(0, min(1, 0.5 + shC0 * c0)),
                        max(0, min(1, 0.5 + shC0 * c1)),
                        max(0, min(1, 0.5 + shC0 * c2)),
                        alpha
                    )
                } else if let rp = propMap["red"], let gp = propMap["green"], let bp = propMap["blue"],
                          cols.count > max(rp.0, max(gp.0, bp.0)),
                          let r = Float(cols[rp.0]), let g = Float(cols[gp.0]), let b = Float(cols[bp.0])
                {
                    let div: Float = (r > 1 || g > 1 || b > 1) ? 255.0 : 1.0
                    col = SIMD4(r / div, g / div, b / div, alpha)
                }
                rawPts.append(GaussianSplatPoint(positionAndScale: SIMD4(x, -y, -z, radiusScale), color: col))
            }
        }

        return normalizeCloud(rawPts, totalInFile: vertexCount, hasExplicitWorldScale: hasExplicitScale)
    }

    private static func normalizeCloud(
        _ rawPts: [GaussianSplatPoint],
        totalInFile: Int,
        hasExplicitWorldScale: Bool
    ) -> LoadedGaussianCloud? {
        let finitePts = rawPts.filter {
            $0.positionAndScale.x.isFinite && $0.positionAndScale.y.isFinite && $0.positionAndScale.z.isFinite
        }
        guard !finitePts.isEmpty else { return nil }
        var minP = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxP = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for p in finitePts {
            let pos = SIMD3<Float>(p.positionAndScale.x, p.positionAndScale.y, p.positionAndScale.z)
            minP = simd_min(minP, pos)
            maxP = simd_max(maxP, pos)
        }
        let center = (minP + maxP) * 0.5
        let extent = maxP - minP
        let rawRadius = simd_length(extent) * 0.5
        let radius = (rawRadius.isFinite && rawRadius > 0.05) ? rawRadius : 0.05
        let invScale = (1.25 / radius).isFinite ? (1.25 / radius) : 1.0

        let centered = finitePts.map { p -> GaussianSplatPoint in
            let pos = (SIMD3<Float>(p.positionAndScale.x, p.positionAndScale.y, p.positionAndScale.z) - center) * invScale
            let rawNormRadius = p.positionAndScale.w * invScale
            let normRadius = (hasExplicitWorldScale && rawNormRadius.isFinite)
                ? max(0.002, min(0.18, rawNormRadius))
                : 0.011
            return GaussianSplatPoint(
                positionAndScale: SIMD4<Float>(
                    pos.x.isFinite ? pos.x : 0,
                    pos.y.isFinite ? pos.y : 0,
                    pos.z.isFinite ? pos.z : 0,
                    normRadius
                ),
                color: p.color
            )
        }
        return LoadedGaussianCloud(points: centered, totalInFile: totalInFile, boundingRadius: 1.25)
    }

    /// Fast O(N) 16-bit 2-pass radix sort ordering splat indices back-to-front along `viewForward`.
    static func sortIndicesBackToFront(positions: [SIMD3<Float>], viewForward: SIMD3<Float>) -> [UInt32] {
        let n = positions.count
        guard n > 1 else { return n == 1 ? [0] : [] }

        var depths = [Float](repeating: 0, count: n)
        var minD: Float = .greatestFiniteMagnitude
        var maxD: Float = -.greatestFiniteMagnitude
        for i in 0..<n {
            let rawD = simd_dot(positions[i], viewForward)
            let d: Float = rawD.isFinite ? rawD : 0.0
            depths[i] = d
            if d < minD { minD = d }
            if d > maxD { maxD = d }
        }

        let rawSpan = maxD - minD
        let span = (rawSpan.isFinite && rawSpan > 1e-5) ? rawSpan : 1e-5
        let invSpan: Float = (65535.0 / span).isFinite ? (65535.0 / span) : 0.0

        // Farther points (larger dot(p, viewForward)) receive smaller keys so they draw first (back-to-front)
        var keysA = [UInt16](repeating: 0, count: n)
        var idxA = [UInt32](repeating: 0, count: n)
        for i in 0..<n {
            let scaled = (maxD - depths[i]) * invSpan
            let clamped = scaled.isFinite ? max(Float(0), min(Float(65535), scaled)) : 0
            keysA[i] = UInt16(Int(clamped))
            idxA[i] = UInt32(i)
        }

        var keysB = [UInt16](repeating: 0, count: n)
        var idxB = [UInt32](repeating: 0, count: n)

        // Pass 1: low byte (bits 0..7)
        var counts = [Int](repeating: 0, count: 256)
        for i in 0..<n {
            counts[Int(keysA[i] & 0xFF)] += 1
        }
        var sum = 0
        for b in 0..<256 {
            let c = counts[b]
            counts[b] = sum
            sum += c
        }
        for i in 0..<n {
            let k = keysA[i]
            let bucket = Int(k & 0xFF)
            let dst = counts[bucket]
            counts[bucket] = dst + 1
            keysB[dst] = k
            idxB[dst] = idxA[i]
        }

        // Pass 2: high byte (bits 8..15)
        for b in 0..<256 { counts[b] = 0 }
        for i in 0..<n {
            counts[Int(keysB[i] >> 8)] += 1
        }
        sum = 0
        for b in 0..<256 {
            let c = counts[b]
            counts[b] = sum
            sum += c
        }
        for i in 0..<n {
            let k = keysB[i]
            let bucket = Int(k >> 8)
            let dst = counts[bucket]
            counts[bucket] = dst + 1
            idxA[dst] = idxB[i]
        }

        return idxA
    }

    private static func plyTypeSize(_ t: String) -> Int {
        switch t {
        case "char", "uchar", "int8", "uint8": return 1
        case "short", "ushort", "int16", "uint16": return 2
        case "double", "float64": return 8
        default: return 4
        }
    }

    private static func readF32(_ base: UnsafeRawPointer, _ offset: Int) -> Float {
        var bits: UInt32 = 0
        memcpy(&bits, base.advanced(by: offset), 4)
        return Float(bitPattern: UInt32(littleEndian: bits))
    }

    private static func readPLYFloat(
        _ base: UnsafeRawPointer,
        off: Int,
        prop: (name: String, type: String, byteOffset: Int, byteSize: Int)
    ) -> Float {
        let pOff = off + prop.byteOffset
        switch prop.byteSize {
        case 1:
            return Float(base.advanced(by: pOff).assumingMemoryBound(to: UInt8.self).pointee)
        case 2:
            var v: UInt16 = 0
            memcpy(&v, base.advanced(by: pOff), 2)
            return Float(UInt16(littleEndian: v))
        case 8:
            var v: UInt64 = 0
            memcpy(&v, base.advanced(by: pOff), 8)
            return Float(Double(bitPattern: UInt64(littleEndian: v)))
        default:
            return readF32(base, pOff)
        }
    }
}

private struct MetalSplatUniforms {
    var mvp: simd_float4x4
    var pointSizeAndScale: SIMD4<Float> // x=userPointSize, y=focalPixels
}

private let kMetalGaussianSplatShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct SplatPt {
    float4 positionAndScale; // xyz = position, w = normalized world radiusScale
    float4 color;            // rgba
};

struct SplatUniforms {
    float4x4 mvp;
    float4 pointSizeAndScale; // x=userPointSize, y=focalPixels
};

struct SplatOut {
    float4 position [[position]];
    float pointSize [[point_size]];
    float4 color;
};

vertex SplatOut splat_vertex(
    const device SplatPt* pts [[buffer(0)]],
    constant SplatUniforms& u [[buffer(1)]],
    const device uint* sortedIndices [[buffer(2)]],
    uint vid [[vertex_id]]
) {
    uint idx = sortedIndices[vid];
    SplatPt pt = pts[idx];
    SplatOut o;
    float4 clip = u.mvp * float4(pt.positionAndScale.xyz, 1.0);
    if (clip.w <= 0.05) {
        o.position = float4(2.0, 2.0, 2.0, 1.0);
        o.pointSize = 0.0;
        o.color = float4(0.0);
        return o;
    }
    o.position = clip;
    float focal = max(200.0, u.pointSizeAndScale.y);
    float sizeMult = u.pointSizeAndScale.x * 0.25;
    float radiusScale = max(0.002, pt.positionAndScale.w);
    float projDiam = radiusScale * 2.4 * (focal / max(0.25, clip.w)) * sizeMult;
    o.pointSize = clamp(projDiam, 1.5, 48.0);
    o.color = pt.color;
    return o;
}

fragment float4 splat_fragment(
    SplatOut in [[stage_in]],
    float2 ptCoord [[point_coord]]
) {
    float2 d = ptCoord * 2.0 - 1.0;
    float r2 = dot(d, d);
    if (r2 > 1.0) discard_fragment();
    float w = exp(-3.2 * r2);
    float alpha = in.color.a * w;
    if (alpha < 0.004) discard_fragment();
    return float4(in.color.rgb, alpha);
}
"""

struct MetalGaussianSplatViewport: NSViewRepresentable {
    let splatURL: URL
    let pointSize: Float
    var resetCameraToken: Int = 0
    let onLoadStateChanged: (SpatialSplatLoadState) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> InteractiveOrbitMTKView {
        let view = InteractiveOrbitMTKView()
        view.device = TroveMetalCapabilities.sharedDevice
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.clearColor = MTLClearColor(red: 0.065, green: 0.07, blue: 0.088, alpha: 1.0)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = context.coordinator
        context.coordinator.setup(view: view)
        context.coordinator.update(url: splatURL, pointSize: pointSize, resetCameraToken: resetCameraToken, onLoadStateChanged: onLoadStateChanged)
        return view
    }

    func updateNSView(_ view: InteractiveOrbitMTKView, context: Context) {
        context.coordinator.update(url: splatURL, pointSize: pointSize, resetCameraToken: resetCameraToken, onLoadStateChanged: onLoadStateChanged)
    }

    static func dismantleNSView(_ nsView: InteractiveOrbitMTKView, coordinator: Coordinator) {
        coordinator.teardown(view: nsView)
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        private weak var mtkView: InteractiveOrbitMTKView?
        private var device: MTLDevice?
        private var queue: MTLCommandQueue?
        private var pipeline: MTLRenderPipelineState?
        private var depthState: MTLDepthStencilState?

        private var pointBuffer: MTLBuffer?
        private var sortedIndexBuffer: MTLBuffer?
        private var cpuPositions: [SIMD3<Float>] = []
        private var pointCount: Int = 0
        private var loadedPath: String = ""
        private var loadTask: Task<Void, Never>? = nil
        private var sortTask: Task<Void, Never>? = nil
        private var isSorting: Bool = false
        private var pendingSortAfterCurrent: Bool = false
        private var lastSortedViewForward: SIMD3<Float> = .zero

        private var yaw: Float = 0.35
        private var pitch: Float = 0.18
        private var distance: Float = 3.1
        private var panTarget: SIMD3<Float> = .zero
        private var pointSize: Float = 4.0
        private var lastResetToken: Int = 0

        func setup(view: InteractiveOrbitMTKView) {
            self.mtkView = view
            guard let dev = view.device else { return }
            self.device = dev

            view.onDragDelta = { [weak self] dx, dy in
                guard let self else { return }
                if NSEvent.modifierFlags.contains(.option) {
                    self.applyPan(dx: dx, dy: dy)
                } else {
                    self.yaw += Float(dx) * 0.01
                    self.pitch = max(-1.4, min(1.4, self.pitch + Float(dy) * 0.01))
                    self.scheduleSortIfNeeded()
                }
                self.mtkView?.needsDisplay = true
            }
            view.onPanDelta = { [weak self] dx, dy in
                guard let self else { return }
                self.applyPan(dx: dx, dy: dy)
                self.mtkView?.needsDisplay = true
            }
            view.onScrollDelta = { [weak self] dy in
                guard let self else { return }
                self.distance = max(0.5, min(10.0, self.distance - Float(dy) * 0.04))
                self.mtkView?.needsDisplay = true
            }
            view.onDoubleClick = { [weak self] in
                self?.resetCamera()
            }

            let cached = Spatial3DMetalPipelineCache.shared.splatResources(
                for: dev,
                colorPixelFormat: view.colorPixelFormat,
                depthStencilPixelFormat: view.depthStencilPixelFormat
            )
            self.queue = cached.queue
            self.pipeline = cached.pipeline
            self.depthState = cached.depthState
        }

        private func applyPan(dx: CGFloat, dy: CGFloat) {
            let orbitVec = SIMD3<Float>(
                distance * cos(pitch) * sin(yaw),
                distance * sin(pitch),
                distance * cos(pitch) * cos(yaw)
            )
            let forward = simd_normalize(-orbitVec)
            let right = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 1, 0)))
            let up = simd_cross(right, forward)
            let panSpeed = distance * 0.0022
            panTarget -= right * (Float(dx) * panSpeed)
            panTarget += up * (Float(dy) * panSpeed)
        }

        private func resetCamera() {
            yaw = 0.35
            pitch = 0.18
            distance = 3.1
            panTarget = .zero
            scheduleSortIfNeeded()
            mtkView?.needsDisplay = true
        }

        private func currentViewForward() -> SIMD3<Float> {
            let orbit = SIMD3<Float>(
                distance * cos(pitch) * sin(yaw),
                distance * sin(pitch),
                distance * cos(pitch) * cos(yaw)
            )
            return simd_normalize(-orbit)
        }

        private func scheduleSortIfNeeded(force: Bool = false) {
            guard pointCount > 1, !cpuPositions.isEmpty, let dev = device else { return }
            let forward = currentViewForward()
            if !force && simd_length(lastSortedViewForward) > 0.5 && simd_dot(forward, lastSortedViewForward) > 0.996 {
                return
            }
            if isSorting {
                pendingSortAfterCurrent = true
                return
            }
            isSorting = true
            pendingSortAfterCurrent = false
            let positionsSnapshot = cpuPositions
            sortTask?.cancel()
            sortTask = Task { @MainActor [weak self] in
                let sortedBuf = await Task.detached(priority: .userInitiated) { () -> MTLBuffer? in
                    let sorted = GaussianSplatLoader.sortIndicesBackToFront(positions: positionsSnapshot, viewForward: forward)
                    return dev.makeBuffer(
                        bytes: sorted,
                        length: sorted.count * MemoryLayout<UInt32>.stride,
                        options: .storageModeShared
                    )
                }.value
                guard !Task.isCancelled, let self else { return }
                self.isSorting = false
                if let sortedBuf {
                    self.sortedIndexBuffer = sortedBuf
                    self.lastSortedViewForward = forward
                    self.mtkView?.needsDisplay = true
                }
                if self.pendingSortAfterCurrent {
                    self.pendingSortAfterCurrent = false
                    self.scheduleSortIfNeeded(force: false)
                }
            }
        }

        func update(url: URL, pointSize: Float, resetCameraToken: Int, onLoadStateChanged: @escaping (SpatialSplatLoadState) -> Void) {
            let sizeChanged = abs(self.pointSize - pointSize) > 0.001
            self.pointSize = pointSize
            if lastResetToken != resetCameraToken {
                lastResetToken = resetCameraToken
                resetCamera()
            }

            if loadedPath != url.path {
                loadedPath = url.path
                loadTask?.cancel()
                sortTask?.cancel()
                isSorting = false
                pendingSortAfterCurrent = false
                pointBuffer = nil
                sortedIndexBuffer = nil
                cpuPositions.removeAll()
                pointCount = 0
                panTarget = .zero
                lastSortedViewForward = .zero
                onLoadStateChanged(.loading)

                let initialForward = currentViewForward()
                loadTask = Task { @MainActor [weak self] in
                    let loaded: (cloud: LoadedGaussianCloud, positions: [SIMD3<Float>], sorted: [UInt32])? = await Task.detached(priority: .userInitiated) {
                        guard let cloud = GaussianSplatLoader.load(from: url) else { return nil }
                        let positions = cloud.points.map {
                            SIMD3<Float>($0.positionAndScale.x, $0.positionAndScale.y, $0.positionAndScale.z)
                        }
                        let sorted = GaussianSplatLoader.sortIndicesBackToFront(positions: positions, viewForward: initialForward)
                        return (cloud, positions, sorted)
                    }.value
                    guard !Task.isCancelled, let self, let dev = self.device else { return }
                    guard let loaded else {
                        onLoadStateChanged(.failed(reason: TroveL10n.t("spatial.splat.error.parse_failed", fallback: "无法解析此 3DGS 点云文件")))
                        return
                    }

                    self.pointBuffer = dev.makeBuffer(
                        bytes: loaded.cloud.points,
                        length: loaded.cloud.points.count * MemoryLayout<GaussianSplatPoint>.stride,
                        options: .storageModeShared
                    )
                    self.sortedIndexBuffer = dev.makeBuffer(
                        bytes: loaded.sorted,
                        length: loaded.sorted.count * MemoryLayout<UInt32>.stride,
                        options: .storageModeShared
                    )
                    self.cpuPositions = loaded.positions
                    self.pointCount = loaded.cloud.points.count
                    self.lastSortedViewForward = initialForward

                    let summary: String
                    if loaded.cloud.totalInFile > loaded.cloud.points.count {
                        summary = TroveL10n.f(
                            "spatial.splat.summary.subsampled",
                            fallback: "3DGS 点云快速预览 · 已抽样 %@ / %@ 点",
                            loaded.cloud.points.count.formatted(.number),
                            loaded.cloud.totalInFile.formatted(.number)
                        )
                    } else {
                        summary = TroveL10n.f(
                            "spatial.splat.summary.full",
                            fallback: "3DGS 点云快速预览 · %@ 点",
                            loaded.cloud.points.count.formatted(.number)
                        )
                    }
                    onLoadStateChanged(.loaded(summary: summary))
                    self.mtkView?.needsDisplay = true
                }
            } else if sizeChanged {
                mtkView?.needsDisplay = true
            }
        }

        func teardown(view: InteractiveOrbitMTKView) {
            loadTask?.cancel()
            loadTask = nil
            sortTask?.cancel()
            sortTask = nil
            isSorting = false
            pendingSortAfterCurrent = false
            view.isPaused = true
            view.delegate = nil
            view.onDragDelta = nil
            view.onPanDelta = nil
            view.onScrollDelta = nil
            view.onDoubleClick = nil
            pointBuffer = nil
            sortedIndexBuffer = nil
            cpuPositions.removeAll()
            pointCount = 0
            pipeline = nil
            depthState = nil
            queue = nil
            device = nil
            mtkView = nil
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.needsDisplay = true
        }

        func draw(in view: MTKView) {
            guard let pipe = pipeline,
                  let q = queue,
                  let buf = pointBuffer,
                  let idxBuf = sortedIndexBuffer,
                  pointCount > 0,
                  let pass = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let cb = q.makeCommandBuffer(),
                  let enc = cb.makeRenderCommandEncoder(descriptor: pass)
            else { return }

            let fovYRad: Float = 44.0 * .pi / 180.0
            let drawW = Float(max(1, view.drawableSize.width))
            let drawH = Float(max(1, view.drawableSize.height))
            let aspect = drawW / drawH
            let focalPixels = (drawH * 0.5) / tan(fovYRad * 0.5)

            let proj = SpatialMetalUtil.perspective(fovYRad: fovYRad, aspect: aspect, nearZ: 0.05, farZ: 50.0)
            let eye = panTarget + SIMD3<Float>(
                distance * cos(pitch) * sin(yaw),
                distance * sin(pitch),
                distance * cos(pitch) * cos(yaw)
            )
            let viewM = SpatialMetalUtil.lookAt(eye: eye, target: panTarget, up: SIMD3<Float>(0, 1, 0))
            var uniforms = MetalSplatUniforms(
                mvp: proj * viewM,
                pointSizeAndScale: SIMD4<Float>(pointSize, focalPixels, 0, 0)
            )

            enc.setRenderPipelineState(pipe)
            if let ds = depthState { enc.setDepthStencilState(ds) }
            enc.setVertexBuffer(buf, offset: 0, index: 0)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<MetalSplatUniforms>.stride, index: 1)
            enc.setVertexBuffer(idxBuf, offset: 0, index: 2)
            enc.drawPrimitives(type: .point, vertexStart: 0, vertexCount: pointCount)
            enc.endEncoding()
            cb.present(drawable)
            cb.commit()
        }
    }
}
