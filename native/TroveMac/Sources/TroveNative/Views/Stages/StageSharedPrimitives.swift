import AppKit
import Foundation
import Metal
import QuickLookUI
import SwiftUI

// MARK: - Shared Embedded QuickLook Preview (Replaces 3 Duplicated QLPreviewView Wrappers)

struct TroveEmbeddedQuickLookView: NSViewRepresentable {
    let url: URL
    var autoStarts: Bool = true

    final class Coordinator {
        var lastURL: URL?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.autostarts = autoStarts
        view.shouldCloseWithWindow = false
        view.previewItem = url as NSURL
        context.coordinator.lastURL = url
        return view
    }

    func updateNSView(_ nsView: QLPreviewView, context: Context) {
        if context.coordinator.lastURL != url {
            context.coordinator.lastURL = url
            nsView.previewItem = url as NSURL
            nsView.refreshPreviewItem()
        }
    }

    static func dismantleNSView(_ nsView: QLPreviewView, coordinator: Coordinator) {
        nsView.previewItem = nil
        nsView.close()
        coordinator.lastURL = nil
    }
}

// MARK: - Lifecycle-Safe Scoped Local Key Monitor (Replaces 5 Duplicated NSEvent Monitors)

@MainActor
final class TroveLocalKeyMonitor: ObservableObject {
    private var token: Any?
    private var handler: ((NSEvent) -> NSEvent?)?

    func attach(mask: NSEvent.EventTypeMask = .keyDown, _ handler: @escaping (NSEvent) -> NSEvent?) {
        self.handler = handler
        guard token == nil else { return }
        token = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self, let cb = self.handler else { return event }
            return cb(event)
        }
    }

    func updateHandler(_ handler: @escaping (NSEvent) -> NSEvent?) {
        self.handler = handler
    }

    func detach() {
        if let token {
            NSEvent.removeMonitor(token)
            self.token = nil
        }
        handler = nil
    }

    /// Returns `true` when focus is currently inside a text editor / text field so stage shortcuts yield cleanly.
    static func isTextInputFocused(in window: NSWindow? = nil) -> Bool {
        guard let responder = (window ?? NSApp.keyWindow)?.firstResponder else { return false }
        if responder is NSTextView || responder is NSTextField { return true }
        let name = String(describing: type(of: responder))
        return name.contains("TextView") || name.contains("TextField") || name.contains("TextEditor")
    }

    deinit {
        if let token {
            let captured = token
            if Thread.isMainThread {
                NSEvent.removeMonitor(captured)
            } else {
                DispatchQueue.main.async {
                    NSEvent.removeMonitor(captured)
                }
            }
        }
    }
}

// MARK: - Safe Zero-Copy Binary Cursor (Shared by DesignAtom & Spatial3D Parsers)

struct BinaryCursor {
    let data: Data
    var offset: Int

    init(_ data: Data, offset: Int = 0) {
        self.data = data
        self.offset = max(0, offset)
    }

    var count: Int { data.count }
    var remaining: Int { max(0, data.count - offset) }
    var isAtEnd: Bool { offset >= data.count }

    @discardableResult
    mutating func skip(_ n: Int) -> Bool {
        guard n >= 0, n <= remaining else { return false }
        offset += n
        return true
    }

    mutating func readUInt8() -> UInt8? {
        guard 1 <= remaining else { return nil }
        let v = data[data.startIndex + offset]
        offset += 1
        return v
    }

    mutating func readUInt16BE() -> UInt16? {
        guard 2 <= remaining else { return nil }
        let i = data.startIndex + offset
        let v = (UInt16(data[i]) << 8) | UInt16(data[i + 1])
        offset += 2
        return v
    }

    mutating func readUInt16LE() -> UInt16? {
        guard 2 <= remaining else { return nil }
        let i = data.startIndex + offset
        let v = UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
        offset += 2
        return v
    }

    mutating func readUInt32BE() -> UInt32? {
        guard 4 <= remaining else { return nil }
        let i = data.startIndex + offset
        let v = (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
        offset += 4
        return v
    }

    mutating func readUInt32LE() -> UInt32? {
        guard 4 <= remaining else { return nil }
        let i = data.startIndex + offset
        let v = UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
        offset += 4
        return v
    }

    mutating func readUInt64LE() -> UInt64? {
        guard let lo = readUInt32LE(), let hi = readUInt32LE() else { return nil }
        return UInt64(lo) | (UInt64(hi) << 32)
    }

    mutating func readFloat32BE() -> Float? {
        readUInt32BE().map(Float.init(bitPattern:))
    }

    mutating func readFloat32LE() -> Float? {
        readUInt32LE().map(Float.init(bitPattern:))
    }

    mutating func readInt32BE() -> Int32? {
        readUInt32BE().map(Int32.init(bitPattern:))
    }

    mutating func readFloat64LE() -> Double? {
        readUInt64LE().map(Double.init(bitPattern:))
    }

    mutating func readVarint() -> UInt64? {
        var res: UInt64 = 0
        var shift: UInt64 = 0
        while shift < 64, let b = readUInt8() {
            res |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 { return res }
            shift += 7
        }
        return nil
    }

    mutating func readSlice(_ n: Int) -> Data? {
        guard n >= 0, n <= remaining else { return nil }
        let s = data.startIndex + offset
        offset += n
        return data[s..<(s + n)]
    }

    mutating func readASCII(_ n: Int) -> String? {
        readSlice(n).flatMap { String(data: $0, encoding: .ascii) }
    }

    mutating func readUTF8(_ n: Int) -> String? {
        readSlice(n).flatMap { String(data: $0, encoding: .utf8) }
    }

    mutating func readUTF16BE(codeUnits: Int) -> String? {
        guard codeUnits >= 0, codeUnits <= remaining / 2, let slice = readSlice(codeUnits * 2) else { return nil }
        return String(data: slice, encoding: .utf16BigEndian)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
    }
}

// MARK: - Unified LUT3DAsset Bridge (Replaces Duplicate 250-LOC CubeLUT3DData Parser)

typealias CubeLUT3DData = LUT3DAsset

extension LUT3DAsset {
    init(from asset: LUT3DAsset) {
        self = asset
    }

    func toLUT3DAsset() -> LUT3DAsset {
        self
    }

    static func parse(fileURL: URL) throws -> LUT3DAsset {
        if ICloudPlatformService.isDataless(path: fileURL.path) {
            throw NSError(domain: "TroveLUT", code: 1, userInfo: [NSLocalizedDescriptionKey: "LUT 文件位于 iCloud 云端尚未下载"])
        }
        return try LUT3DLoader.load(fromFileURL: fileURL)
    }

    static func parse(contents: String, fallbackTitle: String = "Custom LUT") throws -> LUT3DAsset {
        try LUT3DLoader.parse(cubeString: contents, fallbackTitle: fallbackTitle)
    }

    /// Parametric 17³ Log-to-Rec.709 analytic curve builder for built-in camera Log presets.
    static func makeAnalyticLogCurve(
        title: String,
        blackLift: Float,
        whiteClip: Float,
        gammaPow: Float,
        sBlend: Float,
        saturation: Float
    ) -> LUT3DAsset {
        let n = 17
        var halfs: [UInt16] = []
        halfs.reserveCapacity(n * n * n * 4)
        let oneHalf = TroveFloat16.toBits(1.0)
        let span = max(0.1, whiteClip - blackLift)

        func toneMap(_ x: Float) -> Float {
            let norm = max(0, min(1, (x - blackLift) / span))
            let pivoted = pow(norm, max(0.3, gammaPow))
            let sCurve = pivoted * pivoted * (3.0 - 2.0 * pivoted)
            return max(0, min(1, (1.0 - sBlend) * pivoted + sBlend * sCurve))
        }

        for bIdx in 0..<n {
            for gIdx in 0..<n {
                for rIdx in 0..<n {
                    var r = toneMap(Float(rIdx) / Float(n - 1))
                    var g = toneMap(Float(gIdx) / Float(n - 1))
                    var b = toneMap(Float(bIdx) / Float(n - 1))
                    let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    r = max(0, min(1, luma + (r - luma) * saturation))
                    g = max(0, min(1, luma + (g - luma) * saturation))
                    b = max(0, min(1, luma + (b - luma) * saturation))
                    halfs.append(TroveFloat16.toBits(r))
                    halfs.append(TroveFloat16.toBits(g))
                    halfs.append(TroveFloat16.toBits(b))
                    halfs.append(oneHalf)
                }
            }
        }
        return LUT3DAsset(
            title: title,
            size: n,
            domainMin: .zero,
            domainMax: SIMD3<Float>(1, 1, 1),
            rgbaHalfPixels: halfs,
            sourceKind: .cube3D,
            source1DSize: nil
        )
    }

    /// Built-in 17³ Log-to-Rec.709 S-curve restoration preview LUT (zero external files).
    static func makeBuiltInRec709LogCurve() -> LUT3DAsset {
        makeAnalyticLogCurve(
            title: TroveL10n.t("motion.lut.builtin_rec709", fallback: "内置 Log → Rec.709"),
            blackLift: 0.08,
            whiteClip: 0.92,
            gammaPow: 1.0,
            sBlend: 0.75,
            saturation: 1.18
        )
    }

    static func makeIdentity(size n: Int = 2) -> LUT3DAsset {
        var halfs: [UInt16] = []
        halfs.reserveCapacity(n * n * n * 4)
        let oneHalf = TroveFloat16.toBits(1.0)
        let denom = Float(max(1, n - 1))
        for bIdx in 0..<n {
            for gIdx in 0..<n {
                for rIdx in 0..<n {
                    halfs.append(TroveFloat16.toBits(Float(rIdx) / denom))
                    halfs.append(TroveFloat16.toBits(Float(gIdx) / denom))
                    halfs.append(TroveFloat16.toBits(Float(bIdx) / denom))
                    halfs.append(oneHalf)
                }
            }
        }
        return LUT3DAsset(
            title: "Identity",
            size: n,
            domainMin: .zero,
            domainMax: SIMD3<Float>(1, 1, 1),
            rgbaHalfPixels: halfs,
            sourceKind: .cube3D,
            source1DSize: nil
        )
    }

    func makeMetal3DTexture(device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = size
        desc.height = size
        desc.depth = size
        desc.mipmapLevelCount = 1
        desc.usage = [.shaderRead]
        desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        let bytesPerRow = size * 4 * MemoryLayout<UInt16>.stride
        let bytesPerImage = bytesPerRow * size
        rgbaHalfPixels.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake3D(0, 0, 0, size, size, size),
                mipmapLevel: 0,
                slice: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerImage
            )
        }
        return tex
    }
}

// MARK: - Shared Stage Metal Host & Full-Screen Quad Helpers

enum TroveStageMetalHelpers {
    /// Shared 6-vertex fullscreen quad MSL header (`TroveStageQuadVSOut` + `trove_stage_quad_vs`).
    static let fullscreenQuadVertexMSL = """
    struct TroveStageQuadVSOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex TroveStageQuadVSOut trove_stage_quad_vs(uint vid [[vertex_id]]) {
        float2 pos[6] = {
            float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
            float2( 1.0, -1.0), float2( 1.0,  1.0), float2(-1.0,  1.0)
        };
        float2 uv[6] = {
            float2(0.0, 1.0), float2(1.0, 1.0), float2(0.0, 0.0),
            float2(1.0, 1.0), float2(1.0, 0.0), float2(0.0, 0.0)
        };
        TroveStageQuadVSOut out;
        out.position = float4(pos[vid], 0.0, 1.0);
        out.uv = uv[vid];
        return out;
    }
    """

    static func makeLinearClampSampler(device: MTLDevice, includeR: Bool = false) -> MTLSamplerState? {
        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        if includeR {
            sd.rAddressMode = .clampToEdge
        }
        return device.makeSamplerState(descriptor: sd)
    }

    static func makeRenderPipeline(
        device: MTLDevice,
        library: MTLLibrary,
        vertexName: String = "trove_stage_quad_vs",
        fragmentName: String,
        pixelFormat: MTLPixelFormat = .bgra8Unorm
    ) -> MTLRenderPipelineState? {
        guard let vs = library.makeFunction(name: vertexName) else {
            let msg = "[TroveStageMetalHelpers] missing vertex function '\(vertexName)'"
            fputs("\(msg)\n", stderr)
            TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
            return nil
        }
        guard let fs = library.makeFunction(name: fragmentName) else {
            let msg = "[TroveStageMetalHelpers] missing fragment function '\(fragmentName)'"
            fputs("\(msg)\n", stderr)
            TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
            return nil
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vs
        desc.fragmentFunction = fs
        desc.colorAttachments[0].pixelFormat = pixelFormat
        do {
            return try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            let msg = "[TroveStageMetalHelpers] failed building PSO (\(vertexName)/\(fragmentName)): \(error.localizedDescription)"
            fputs("\(msg)\n", stderr)
            TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
            return nil
        }
    }

    static func makeSolid2x2Texture(
        device: MTLDevice,
        bgra: (UInt8, UInt8, UInt8, UInt8) = (14, 14, 16, 255)
    ) -> MTLTexture? {
        let td = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: 2,
            height: 2,
            mipmapped: false
        )
        td.usage = [.shaderRead]
        td.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        guard let tex = device.makeTexture(descriptor: td) else { return nil }
        let px: [UInt8] = [
            bgra.0, bgra.1, bgra.2, bgra.3,
            bgra.0, bgra.1, bgra.2, bgra.3,
            bgra.0, bgra.1, bgra.2, bgra.3,
            bgra.0, bgra.1, bgra.2, bgra.3,
        ]
        px.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: base, bytesPerRow: 8)
            }
        }
        return tex
    }

    static func makeCAMetalLayer(
        device: MTLDevice?,
        pixelFormat: MTLPixelFormat = .bgra8Unorm,
        colorSpaceName: CFString = CGColorSpace.displayP3,
        wantsEDR: Bool = false
    ) -> CAMetalLayer {
        let ml = CAMetalLayer()
        ml.device = device
        ml.pixelFormat = pixelFormat
        ml.colorspace = CGColorSpace(name: colorSpaceName)
        ml.wantsExtendedDynamicRangeContent = wantsEDR
        ml.framebufferOnly = true
        ml.isOpaque = true
        ml.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        return ml
    }

    @MainActor
    static func syncDrawableSize(of metalLayer: CAMetalLayer?, in view: NSView) {
        guard let ml = metalLayer else { return }
        let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        ml.contentsScale = scale
        let w = max(1, Int((view.bounds.width * scale).rounded()))
        let h = max(1, Int((view.bounds.height * scale).rounded()))
        if Int(ml.drawableSize.width) != w || Int(ml.drawableSize.height) != h {
            ml.drawableSize = CGSize(width: w, height: h)
        }
    }
}
