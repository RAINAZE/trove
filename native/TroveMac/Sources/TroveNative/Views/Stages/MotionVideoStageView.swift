import AppKit
import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Metal
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Video Stage Keyboard Shortcut Dispatch

enum VideoStageShortcutAction: String, Sendable {
    case toggleLUTBypass
    case cycleGuides
    case toggleFlipHorizontal
    case toggleZoom
    case copyCurrentFrame
    case rotateClockwise
}

extension Notification.Name {
    static let troveVideoStageAction = Notification.Name("trove.videoStageAction")
}

// MARK: - VFX Blend Modes, Channel Inspection & Backdrops

enum MotionChannelMode: Int32, CaseIterable, Identifiable, Sendable {
    case normal = 0
    case rgbOnly = 1
    case alphaMatte = 2

    var id: Int32 { rawValue }

    var label: String {
        switch self {
        case .normal: return TroveL10n.t("video.channel.normal", fallback: "标准 RGBA")
        case .rgbOnly: return TroveL10n.t("video.channel.rgb_only", fallback: "仅 RGB（忽略透明）")
        case .alphaMatte: return TroveL10n.t("video.channel.alpha_matte", fallback: "Alpha 灰度遮罩")
        }
    }

    var shortBadge: String {
        switch self {
        case .normal: return "RGBA"
        case .rgbOnly: return "RGB"
        case .alphaMatte: return "ALPHA"
        }
    }
}

enum MotionVFXBlendMode: Int32, CaseIterable, Identifiable, Sendable {
    case normal = 0
    case screen = 1
    case add = 2
    case lumaMatte = 3

    var id: Int32 { rawValue }

    var label: String {
        switch self {
        case .normal: return TroveL10n.t("motion.vfx.blend_normal", fallback: "Normal")
        case .screen: return TroveL10n.t("motion.vfx.blend_screen", fallback: "Screen")
        case .add: return TroveL10n.t("motion.vfx.blend_add", fallback: "Add")
        case .lumaMatte: return TroveL10n.t("motion.vfx.blend_luma_matte", fallback: "Luma Matte")
        }
    }
}

enum MotionVFXBackdrop: Int32, CaseIterable, Identifiable, Sendable {
    case dark = 0
    case light = 1
    case checkerboard = 2
    case testPlate = 3

    var id: Int32 { rawValue }

    var label: String {
        switch self {
        case .dark: return TroveL10n.t("motion.vfx.bg_dark", fallback: "暗底")
        case .light: return TroveL10n.t("motion.vfx.bg_light", fallback: "亮底")
        case .checkerboard: return TroveL10n.t("motion.vfx.bg_checker", fallback: "棋盘格")
        case .testPlate: return TroveL10n.t("motion.vfx.bg_test_plate", fallback: "测试图底")
        }
    }
}

// MARK: - Unified Pro Metal VFX / 3D LUT / EDR HDR / Transform Shader Surface
// (CubeLUT3DData unified as typealias to LUT3DAsset in StageSharedPrimitives.swift)

private struct MotionStageUniformsGPU {
    var viewportSize: SIMD2<Float>        // offset 0
    var sourceSize: SIMD2<Float>          // offset 8
    var domainMinIntensity: SIMD4<Float>  // offset 16: xyz = domainMin, w = lutIntensity
    var domainMaxSize: SIMD4<Float>       // offset 32: xyz = domainMax, w = lutSize
    var zoomPanSplit: SIMD4<Float>        // offset 48: x = zoomScale, y = panX (norm), z = panY (norm), w = lutSplitX (<0 off, 0..1 wipe)
    var blendMode: Int32                  // offset 64: 0=Normal, 1=Screen, 2=Add, 3=LumaMatte
    var backdropMode: Int32               // offset 68: 0=Dark, 1=Light, 2=Checker, 3=TestPlate
    var lutEnabled: Int32                 // offset 72
    var channelMode: Int32                // offset 76: 0=Normal, 1=RGB Only, 2=Alpha Matte
    var totalRotationTurns: Int32         // offset 80: (preferredTurns + userTurns) % 4
    var flipHorizontal: Int32             // offset 84: 0 or 1
    var isHDRDrawable: Int32              // offset 88: 1 when EDR rgba16Float linear Display P3 drawable
    var elZoneEnabled: Int32 = 0          // offset 92 -> 96 bytes (16B aligned)
}

final class MotionMetalPipelineCache: @unchecked Sendable {
    static let shared = MotionMetalPipelineCache()

    final class DeviceBundle {
        let device: MTLDevice
        let commandQueue: MTLCommandQueue?
        let shaderLibrary: MTLLibrary?
        let pipelineStateSDR: MTLRenderPipelineState?
        let linearSampler: MTLSamplerState?
        let identityLUTTex: MTLTexture?

        var edrCompiled: Bool = false
        var pipelineStateEDR: MTLRenderPipelineState?

        init(device: MTLDevice, mslSource: String) {
            self.device = device
            self.commandQueue = device.makeCommandQueue()
            self.linearSampler = TroveStageMetalHelpers.makeLinearClampSampler(device: device, includeR: true)
            self.identityLUTTex = CubeLUT3DData.makeIdentity(size: 2).makeMetal3DTexture(device: device)
            do {
                let lib = try device.makeLibrary(source: mslSource, options: nil)
                self.shaderLibrary = lib
                self.pipelineStateSDR = TroveStageMetalHelpers.makeRenderPipeline(
                    device: device,
                    library: lib,
                    fragmentName: "motion_fs"
                )
            } catch {
                let msg = "[MotionVideoStageView] Metal shader compile failed: \(error.localizedDescription)"
                fputs("\(msg)\n", stderr)
                TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
                self.shaderLibrary = nil
                self.pipelineStateSDR = nil
            }
        }
    }

    private let lock = NSLock()
    private var bundles: [ObjectIdentifier: DeviceBundle] = [:]

    func bundle(for device: MTLDevice, mslSource: String) -> DeviceBundle {
        let key = ObjectIdentifier(device)
        lock.lock()
        if let existing = bundles[key] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let created = DeviceBundle(device: device, mslSource: mslSource)
        lock.lock()
        if let raced = bundles[key] {
            lock.unlock()
            return raced
        }
        bundles[key] = created
        lock.unlock()
        return created
    }

    func edrPipeline(for device: MTLDevice, mslSource: String) -> MTLRenderPipelineState? {
        let b = bundle(for: device, mslSource: mslSource)
        lock.lock()
        if b.edrCompiled {
            let pso = b.pipelineStateEDR
            lock.unlock()
            return pso
        }
        lock.unlock()

        let built: MTLRenderPipelineState?
        if let lib = b.shaderLibrary {
            built = TroveStageMetalHelpers.makeRenderPipeline(
                device: device,
                library: lib,
                fragmentName: "motion_fs",
                pixelFormat: .rgba16Float
            )
        } else {
            built = nil
        }

        lock.lock()
        if !b.edrCompiled {
            b.pipelineStateEDR = built
            b.edrCompiled = true
        }
        let result = b.pipelineStateEDR
        lock.unlock()
        return result
    }
}

final class MotionMetalPreviewNSView: NSView {
    nonisolated static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct MotionUniforms {
        float2 viewportSize;
        float2 sourceSize;
        float4 domainMinIntensity;
        float4 domainMaxSize;
        float4 zoomPanSplit;
        int    blendMode;
        int    backdropMode;
        int    lutEnabled;
        int    channelMode;
        int    totalRotationTurns;
        int    flipHorizontal;
        int    isHDRDrawable;
        int    elZoneEnabled;
    };

    \(TroveStageMetalHelpers.fullscreenQuadVertexMSL)
    \(RenderColorSpace.mslColorScienceHelpers)
    \(MetalScopeEngine.elZoneMSL)

    static float3 makeBackdrop(float2 fragPx, float2 uv, int mode) {
        if (mode == 1) {
            return float3(0.94, 0.94, 0.96); // Light
        } else if (mode == 2) {
            int2 cell = int2(floor(fragPx / 16.0));
            bool odd = ((cell.x + cell.y) & 1) != 0;
            return odd ? float3(0.24, 0.24, 0.26) : float3(0.14, 0.14, 0.16);
        } else if (mode == 3) {
            // Studio test plate: top 22% color bars, bottom 78% tonal gradient + calibration grid
            if (uv.y < 0.22) {
                float idx = floor(uv.x * 7.0);
                if (idx < 1.0) return float3(0.78, 0.78, 0.78);
                if (idx < 2.0) return float3(0.82, 0.78, 0.16);
                if (idx < 3.0) return float3(0.16, 0.76, 0.80);
                if (idx < 4.0) return float3(0.18, 0.72, 0.24);
                if (idx < 5.0) return float3(0.76, 0.18, 0.76);
                if (idx < 6.0) return float3(0.80, 0.18, 0.18);
                return float3(0.16, 0.24, 0.80);
            }
            float3 grad = mix(float3(0.08, 0.11, 0.16), float3(0.32, 0.36, 0.44), uv.x);
            grad *= mix(0.65, 1.15, 1.0 - uv.y);
            float gx = fmod(fragPx.x, 48.0);
            float gy = fmod(fragPx.y, 48.0);
            if (gx < 1.0 || gy < 1.0) {
                grad += float3(0.10, 0.11, 0.13);
            }
            return clamp(grad, 0.0, 1.0);
        }
        return float3(0.055, 0.055, 0.065); // Dark
    }

    fragment float4 motion_fs(
        TroveStageQuadVSOut in [[stage_in]],
        constant MotionUniforms& u [[buffer(0)]],
        texture2d<float> srcTex [[texture(0)]],
        texture3d<float> lutTex [[texture(1)]],
        sampler samp [[sampler(0)]]
    ) {
        float2 vp = max(u.viewportSize, float2(1.0));
        float2 src = max(u.sourceSize, float2(1.0));
        float2 fragPx = in.uv * vp;
        float3 bg = makeBackdrop(fragPx, in.uv, u.backdropMode);
        if (u.isHDRDrawable != 0) {
            bg = pow(max(bg, float3(0.0)), float3(2.2));
        }

        // Apply rotation (preferredTransform + user rotation) before aspect-fit
        int turns = ((u.totalRotationTurns % 4) + 4) % 4;
        float2 rotSrc = (turns == 1 || turns == 3) ? float2(src.y, src.x) : src;

        float fitScale = min(vp.x / rotSrc.x, vp.y / rotSrc.y);
        float zoom = max(1.0, u.zoomPanSplit.x);
        float2 drawSize = rotSrc * fitScale * zoom;
        float2 panPx = u.zoomPanSplit.yz * vp;
        float2 origin = (vp - drawSize) * 0.5 + panPx;
        float2 viewUV = (fragPx - origin) / max(drawSize, float2(1.0));

        if (viewUV.x < 0.0 || viewUV.x > 1.0 || viewUV.y < 0.0 || viewUV.y > 1.0) {
            return float4(bg, 1.0);
        }

        // Flip horizontally in viewer space (after rotation, so portrait flips intuitively left/right)
        float2 sampleUV = viewUV;
        if (u.flipHorizontal != 0) {
            sampleUV.x = 1.0 - sampleUV.x;
        }

        // Un-rotate viewer UV back into raw decoded video buffer UV
        float2 texUV = sampleUV;
        if (turns == 1) {
            texUV = float2(sampleUV.y, 1.0 - sampleUV.x);
        } else if (turns == 2) {
            texUV = float2(1.0 - sampleUV.x, 1.0 - sampleUV.y);
        } else if (turns == 3) {
            texUV = float2(1.0 - sampleUV.y, sampleUV.x);
        }

        float4 fg = srcTex.sample(samp, texUV);

        // Channel Mode 2: Alpha Matte grayscale inspection
        if (u.channelMode == 2) {
            float a = clamp(fg.a, 0.0, 1.0);
            float matte = (u.isHDRDrawable != 0) ? pow(a, 2.2) : a;
            return float4(float3(matte), 1.0);
        }

        // Optional 3D LUT with Before/After Split-Wipe (splitX < 0 => full frame; >= 0 => LUT on right of splitX)
        float splitX = u.zoomPanSplit.w;
        bool applyLUTHere = (splitX < 0.0) || (in.uv.x >= splitX);
        if (u.lutEnabled != 0 && applyLUTHere && u.domainMaxSize.w >= 2.0) {
            float3 domMin = u.domainMinIntensity.xyz;
            float3 domMax = u.domainMaxSize.xyz;
            float lutSz = u.domainMaxSize.w;
            float3 span = max(domMax - domMin, float3(0.0001));
            float3 baseRGB = fg.rgb;
            float3 headroom = (u.isHDRDrawable != 0) ? max(baseRGB - float3(1.0), float3(0.0)) : float3(0.0);
            float3 normRGB = clamp((baseRGB - domMin) / span, 0.0, 1.0);
            float halfTexel = 0.5 / lutSz;
            float3 lutCoord = normRGB * ((lutSz - 1.0) / lutSz) + halfTexel;
            float3 graded = lutTex.sample(samp, lutCoord).rgb + headroom;
            fg.rgb = mix(fg.rgb, graded, clamp(u.domainMinIntensity.w, 0.0, 1.0));
        }

        // Channel Mode 1: Raw RGB ignoring alpha channel / blend compositing
        if (u.channelMode == 1) {
            return float4(fg.rgb, 1.0);
        }

        float3 composed = fg.rgb;
        float alpha = clamp(fg.a, 0.0, 1.0);
        if (u.blendMode == 1) {
            // Screen
            float3 srcPremul = clamp(fg.rgb * alpha, 0.0, 1.0);
            composed = 1.0 - (1.0 - clamp(bg, 0.0, 1.0)) * (1.0 - srcPremul);
        } else if (u.blendMode == 2) {
            // Add
            float3 added = bg + fg.rgb * alpha;
            composed = (u.isHDRDrawable != 0) ? max(added, float3(0.0)) : clamp(added, 0.0, 1.0);
        } else if (u.blendMode == 3) {
            // Luma Matte (Display P3 CIE Y luminance weights)
            float luma = clamp(dot(fg.rgb, float3(0.22897456, 0.69173852, 0.07928691)), 0.0, 1.0);
            composed = mix(bg, fg.rgb, luma);
        } else {
            // Normal alpha-over
            composed = mix(bg, fg.rgb, alpha);
        }

        if (u.elZoneEnabled != 0) {
            composed = (u.isHDRDrawable != 0)
                ? troveELZoneFalseColorLinearP3(composed)
                : troveELZoneFalseColorEncodedP3(composed);
        }

        return float4(composed, 1.0);
    }
    """

    private struct LiveTextureSlot {
        let cvTexture: CVMetalTexture
        let mtlTexture: MTLTexture
    }

    private enum HDROutputTier: Int {
        case rgba64Half = 0
        case ycbcr10BiPlanar = 1
        case bgra32 = 2
    }

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var shaderLibrary: MTLLibrary?
    private var pipelineStateSDR: MTLRenderPipelineState?
    private var pipelineStateEDR: MTLRenderPipelineState?
    private var linearSampler: MTLSamplerState?
    private var textureCache: CVMetalTextureCache?

    private var identityLUTTex: MTLTexture?
    private var activeLUTTex: MTLTexture?
    private var activeLUTData: CubeLUT3DData? = nil
    private var currentSourceTex: MTLTexture? = nil
    private var currentSourceSize: SIMD2<Float> = SIMD2<Float>(16, 9)
    private var lastUploadedCGImageId: ObjectIdentifier? = nil
    /// Retain 3 in-flight `CVMetalTexture` slots so GPU command buffers finish before
    /// CoreVideo recycles the backing IOSurface (prevents tearing on discrete AMD GPUs).
    private var liveTextureRing: [LiveTextureSlot] = []
    private var hdrOutputTier: HDROutputTier = .rgba64Half
    private var hasReceivedVideoFrame: Bool = false
    private var hdrWaitingSince: CFTimeInterval?
    private var hdrFallbackCIContext: CIContext? = nil
    private var ciFallbackTextures: [MTLTexture] = []
    private var ciFallbackCursor: Int = 0
    private var ciFallbackSpec: (width: Int, height: Int, pixelFormat: MTLPixelFormat) = (0, 0, .rgba16Float)

    private weak var attachedPlayer: AVPlayer? = nil
    private var attachedItem: AVPlayerItem? = nil
    private var attachedOutputIsHDR: Bool = false
    private var videoOutput: AVPlayerItemVideoOutput? = nil
    private var playbackLink: TroveDisplayLink?
    private var isApplyingState = false
    private var renderPending = false
    private var pausedSeekTask: Task<Void, Never>? = nil
    private var rateObservation: NSKeyValueObservation? = nil
    private var timeControlObservation: NSKeyValueObservation? = nil
    private var lastRefreshToken: UInt64 = 0

    var blendMode: MotionVFXBlendMode = .normal { didSet { if blendMode != oldValue { renderNow() } } }
    var backdropMode: MotionVFXBackdrop = .dark { didSet { if backdropMode != oldValue { renderNow() } } }
    var channelMode: MotionChannelMode = .normal { didSet { if channelMode != oldValue { renderNow() } } }
    var lutEnabled: Bool = false { didSet { if lutEnabled != oldValue { renderNow() } } }
    var lutIntensity: Float = 1.0 { didSet { if lutIntensity != oldValue { renderNow() } } }
    var lutSplitX: Float = -1.0 { didSet { if lutSplitX != oldValue { renderNow() } } }
    var totalRotationTurns: Int32 = 0 { didSet { if totalRotationTurns != oldValue { renderNow() } } }
    var flipHorizontal: Bool = false { didSet { if flipHorizontal != oldValue { renderNow() } } }
    var zoomScale: Float = 1.0 { didSet { if zoomScale != oldValue { renderNow() } } }
    var panNormalized: SIMD2<Float> = .zero { didSet { if panNormalized != oldValue { renderNow() } } }
    var elZoneEnabled: Bool = false { didSet { if elZoneEnabled != oldValue { renderNow() } } }
    var scopeMode: MetalScopeMode = .off { didSet { if scopeMode != oldValue && scopeMode != .off { renderNow() } } }
    weak var scopeController: MetalScopeSurfaceController? = nil
    var isHDR: Bool = false {
        didSet {
            if isHDR != oldValue {
                configureMetalLayerFormat()
                if let p = attachedPlayer {
                    attachPlayer(p, forceReattachOutput: true)
                }
                renderNow()
            }
        }
    }

    override init(frame frameRect: NSRect) {
        let dev = TroveMetalCapabilities.sharedDevice
        self.device = dev
        if let dev {
            let cached = MotionMetalPipelineCache.shared.bundle(for: dev, mslSource: Self.mslSource)
            self.commandQueue = cached.commandQueue
            self.shaderLibrary = cached.shaderLibrary
            self.pipelineStateSDR = cached.pipelineStateSDR
            self.linearSampler = cached.linearSampler
            self.identityLUTTex = cached.identityLUTTex
        } else {
            self.commandQueue = nil
        }
        super.init(frame: frameRect)
        wantsLayer = true
        setupMetal()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        TroveStageMetalHelpers.makeCAMetalLayer(device: device, pixelFormat: .bgra8Unorm, colorSpaceName: CGColorSpace.displayP3)
    }

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    private func setupMetal() {
        guard let device else { return }
        metalLayer?.device = device
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        configureMetalLayerFormat()
    }

    private func activePipelineState(for pixelFormat: MTLPixelFormat) -> MTLRenderPipelineState? {
        if pixelFormat == .rgba16Float {
            if pipelineStateEDR == nil, let device {
                pipelineStateEDR = MotionMetalPipelineCache.shared.edrPipeline(for: device, mslSource: Self.mslSource)
            }
            // NEVER fall back to SDR `.bgra8Unorm` PSO on an `.rgba16Float` drawable.
            return pipelineStateEDR
        }
        return pipelineStateSDR
    }

    private func configureMetalLayerFormat() {
        guard let ml = metalLayer else { return }
        if isHDR {
            if ml.pixelFormat != .rgba16Float { ml.pixelFormat = .rgba16Float }
            if !ml.wantsExtendedDynamicRangeContent { ml.wantsExtendedDynamicRangeContent = true }
            if ml.colorspace?.name != CGColorSpace.extendedLinearDisplayP3 {
                ml.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
                    ?? CGColorSpace(name: CGColorSpace.extendedSRGB)
            }
        } else {
            if ml.pixelFormat != .bgra8Unorm { ml.pixelFormat = .bgra8Unorm }
            if ml.wantsExtendedDynamicRangeContent { ml.wantsExtendedDynamicRangeContent = false }
            if ml.colorspace?.name != CGColorSpace.displayP3 {
                ml.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
                    ?? CGColorSpace(name: CGColorSpace.sRGB)
            }
        }
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
        renderNow()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        renderNow()
    }

    private func updateDrawableSize() {
        TroveStageMetalHelpers.syncDrawableSize(of: metalLayer, in: self)
    }

    func setLUT(_ lut: CubeLUT3DData?) {
        if activeLUTData == lut { return }
        activeLUTData = lut
        if let lut, let device {
            activeLUTTex = lut.makeMetal3DTexture(device: device)
        } else {
            activeLUTTex = nil
        }
        renderNow()
    }

    func setStaticImage(_ cgImage: CGImage?) {
        if videoOutput != nil { detachPlayerOutput() }
        guard let cgImage, let device else {
            currentSourceTex = nil
            lastUploadedCGImageId = nil
            return
        }
        let imgId = ObjectIdentifier(cgImage)
        if lastUploadedCGImageId == imgId && currentSourceTex != nil { return }
        lastUploadedCGImageId = imgId
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return }
        let bytesPerRow = w * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * h)
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        guard let tex = device.makeTexture(descriptor: desc) else { return }
        rgba.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
            }
        }
        currentSourceTex = tex
        currentSourceSize = SIMD2<Float>(Float(w), Float(h))
        renderNow()
    }

    private var prefersSingle64RGBAHalfHDR: Bool {
        if #available(macOS 14.0, *) {
            if let device, !TroveMetalCapabilities.simulateNonAppleGPU && device.supportsFamily(.apple1) {
                return true
            }
        }
        return false
    }

    func attachPlayer(_ player: AVPlayer?, forceReattachOutput: Bool = false) {
        let nextItem = player?.currentItem
        if !forceReattachOutput,
           attachedPlayer === player,
           attachedItem === nextItem,
           attachedOutputIsHDR == isHDR,
           videoOutput != nil
        {
            return
        }
        lastUploadedCGImageId = nil
        let isNewItem = (attachedItem !== nextItem)
        detachPlayerOutput()
        if isNewItem || !isHDR {
            hdrOutputTier = .rgba64Half
        }
        guard let player, let item = nextItem else { return }

        let pixelFormatAttr: Any
        if isHDR {
            switch hdrOutputTier {
            case .rgba64Half:
                if prefersSingle64RGBAHalfHDR {
                    pixelFormatAttr = kCVPixelFormatType_64RGBAHalf
                } else {
                    // Intel / AMD / macOS 13: request 64RGBAHalf with ordered VideoToolbox fallbacks
                    // when direct 64RGBAHalf output is unsupported by the hardware decoder.
                    pixelFormatAttr = [
                        NSNumber(value: kCVPixelFormatType_64RGBAHalf),
                        NSNumber(value: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
                        NSNumber(value: kCVPixelFormatType_32BGRA),
                    ]
                }
            case .ycbcr10BiPlanar:
                pixelFormatAttr = [
                    NSNumber(value: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
                    NSNumber(value: kCVPixelFormatType_32BGRA),
                ]
            case .bgra32:
                pixelFormatAttr = kCVPixelFormatType_32BGRA
            }
        } else {
            pixelFormatAttr = kCVPixelFormatType_32BGRA
        }
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormatAttr,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        item.add(output)
        attachedPlayer = player
        attachedItem = item
        attachedOutputIsHDR = isHDR
        videoOutput = output

        // Only drive the preview while the player is running in an attached window.
        rateObservation = player.observe(\.rate, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.syncPlaybackLink()
            }
        }
        timeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.syncPlaybackLink()
            }
        }
        pumpForPausedSeek()
    }

    func bumpRefreshToken(_ token: UInt64) {
        guard token != lastRefreshToken else { return }
        lastRefreshToken = token
        pumpForPausedSeek()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        playbackLink?.invalidate()
        playbackLink = nil
        hdrWaitingSince = nil
        syncPlaybackLink()
    }

    private func syncPlaybackLink() {
        guard let player = attachedPlayer, videoOutput != nil, window != nil else { return }
        let playing = abs(player.rate) > 0.001 || player.timeControlStatus == .playing
        if playing {
            guard playbackLink == nil else { return }
            pausedSeekTask?.cancel()
            playbackLink = TroveDisplayLink(view: self, paused: false) { [weak self] in
                self?.pumpVideoFrame()
            }
        } else if let link = playbackLink {
            link.invalidate()
            playbackLink = nil
            hdrWaitingSince = nil
            pumpForPausedSeek()
        }
    }

    private func pumpForPausedSeek() {
        pumpVideoFrame()
        pausedSeekTask?.cancel()
        pausedSeekTask = Task { @MainActor [weak self] in
            for delayNs in [35_000_000 as UInt64, 70_000_000 as UInt64] {
                try? await Task.sleep(nanoseconds: delayNs)
                if Task.isCancelled { return }
                self?.pumpVideoFrame()
            }
        }
    }

    func detachPlayerOutput() {
        playbackLink?.invalidate()
        playbackLink = nil
        pausedSeekTask?.cancel()
        pausedSeekTask = nil
        rateObservation?.invalidate()
        rateObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let out = videoOutput, let item = attachedItem {
            item.remove(out)
        }
        videoOutput = nil
        attachedItem = nil
        attachedPlayer = nil
        liveTextureRing.removeAll(keepingCapacity: false)
        ciFallbackTextures.removeAll(keepingCapacity: false)
        ciFallbackCursor = 0
        ciFallbackSpec = (0, 0, .rgba16Float)
        hasReceivedVideoFrame = false
        hdrWaitingSince = nil
    }

    private func advanceHDROutputFallbackTier() {
        guard let player = attachedPlayer else { return }
        switch hdrOutputTier {
        case .rgba64Half:
            hdrOutputTier = .ycbcr10BiPlanar
        case .ycbcr10BiPlanar:
            hdrOutputTier = .bgra32
        case .bgra32:
            return
        }
        hdrWaitingSince = nil
        attachPlayer(player, forceReattachOutput: true)
    }

    private func convertFallbackPixelBufferToMetal(_ pb: CVPixelBuffer, width w: Int, height h: Int) -> MTLTexture? {
        guard let device, let commandQueue else { return nil }
        let ciCtx: CIContext
        if let existing = hdrFallbackCIContext {
            ciCtx = existing
        } else {
            let created = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
            hdrFallbackCIContext = created
            ciCtx = created
        }
        let targetFmt: MTLPixelFormat = (isHDR && metalLayer?.pixelFormat == .rgba16Float)
            ? .rgba16Float
            : .bgra8Unorm
        if ciFallbackSpec.width != w || ciFallbackSpec.height != h || ciFallbackSpec.pixelFormat != targetFmt {
            ciFallbackTextures.removeAll(keepingCapacity: false)
            ciFallbackCursor = 0
            ciFallbackSpec = (w, h, targetFmt)
        }
        let targetTex: MTLTexture
        if ciFallbackTextures.count < 3 {
            let td = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: targetFmt,
                width: w,
                height: h,
                mipmapped: false
            )
            td.usage = [.shaderRead, .shaderWrite]
            td.storageMode = .private
            guard let created = device.makeTexture(descriptor: td) else { return nil }
            ciFallbackTextures.append(created)
            targetTex = created
        } else {
            ciFallbackCursor = (ciFallbackCursor + 1) % ciFallbackTextures.count
            targetTex = ciFallbackTextures[ciFallbackCursor]
        }
        guard let cmdBuf = commandQueue.makeCommandBuffer() else { return nil }
        let ciImage = CIImage(cvPixelBuffer: pb)
        let dest = CIRenderDestination(mtlTexture: targetTex, commandBuffer: cmdBuf)
        dest.isFlipped = true
        if targetFmt == .rgba16Float {
            dest.colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
                ?? CGColorSpace(name: CGColorSpace.extendedSRGB)
        } else {
            dest.colorSpace = CGColorSpace(name: CGColorSpace.displayP3)
                ?? CGColorSpace(name: CGColorSpace.sRGB)
        }
        guard (try? ciCtx.startTask(toRender: ciImage, to: dest)) != nil else { return nil }
        cmdBuf.commit()
        return targetTex
    }

    private func pumpVideoFrame() {
        guard let output = videoOutput, let cache = textureCache else { return }
        let hostTime = CACurrentMediaTime()
        var itemTime = output.itemTime(forHostTime: hostTime)
        if !itemTime.isValid, let cur = attachedPlayer?.currentTime(), cur.isValid {
            itemTime = cur
        }
        guard output.hasNewPixelBuffer(forItemTime: itemTime),
              let pb = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil)
        else {
            if isHDR,
               !hasReceivedVideoFrame,
               playbackLink != nil,
               hdrOutputTier != .bgra32
            {
                // Keep the same 400 ms grace period on both 60 Hz and ProMotion displays.
                if let since = hdrWaitingSince {
                    if hostTime - since >= 0.4 { advanceHDROutputFallbackTier() }
                } else {
                    hdrWaitingSince = hostTime
                }
            }
            return
        }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        guard w > 0, h > 0 else { return }
        let pbFmt = CVPixelBufferGetPixelFormatType(pb)

        if pbFmt == kCVPixelFormatType_64RGBAHalf || pbFmt == kCVPixelFormatType_32BGRA {
            let fmt: MTLPixelFormat
            if pbFmt == kCVPixelFormatType_64RGBAHalf {
                fmt = .rgba16Float
            } else if isHDR && metalLayer?.pixelFormat == .rgba16Float {
                fmt = .bgra8Unorm_srgb
            } else {
                fmt = .bgra8Unorm
            }
            var cvTex: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                cache,
                pb,
                nil,
                fmt,
                w,
                h,
                0,
                &cvTex
            )
            if status == kCVReturnSuccess, let cvTex, let mtlTex = CVMetalTextureGetTexture(cvTex) {
                hasReceivedVideoFrame = true
                hdrWaitingSince = nil
                liveTextureRing.append(LiveTextureSlot(cvTexture: cvTex, mtlTexture: mtlTex))
                // Retain 3 frames in flight so GPU command buffers finish before IOSurface is recycled.
                if liveTextureRing.count > 3 {
                    liveTextureRing.removeFirst(liveTextureRing.count - 3)
                }
                currentSourceTex = mtlTex
                currentSourceSize = SIMD2<Float>(Float(w), Float(h))
                renderNow()
                return
            }
            if pbFmt == kCVPixelFormatType_64RGBAHalf, isHDR {
                advanceHDROutputFallbackTier()
                return
            }
        }

        // Bi-planar 10-bit YCbCr fallback (`kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange`, etc.)
        if let converted = convertFallbackPixelBufferToMetal(pb, width: w, height: h) {
            hasReceivedVideoFrame = true
            hdrWaitingSince = nil
            currentSourceTex = converted
            currentSourceSize = SIMD2<Float>(Float(w), Float(h))
            renderNow()
        } else if isHDR, hdrOutputTier != .bgra32 {
            advanceHDROutputFallbackTier()
        }
    }

    // One SwiftUI update can change zoom, channels, LUT and source together.
    func applyPresentation(_ update: () -> Void) {
        isApplyingState = true
        update()
        isApplyingState = false
        if renderPending { renderNow() }
    }

    private func renderNow() {
        if isApplyingState {
            renderPending = true
            return
        }
        renderPending = false
        guard let ml = metalLayer,
              let commandQueue,
              let linearSampler,
              let srcTex = currentSourceTex,
              let lutTex = (lutEnabled ? activeLUTTex : nil) ?? identityLUTTex
        else { return }
        updateDrawableSize()
        guard ml.drawableSize.width >= 1, ml.drawableSize.height >= 1,
              let drawable = ml.nextDrawable(),
              let pipelineState = activePipelineState(for: drawable.texture.pixelFormat),
              let cmdBuf = commandQueue.makeCommandBuffer()
        else { return }

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0.02, green: 0.02, blue: 0.025, alpha: 1.0)

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else { return }
        enc.setRenderPipelineState(pipelineState)

        let activeLut = lutEnabled ? activeLUTData : nil
        let dMin = activeLut?.domainMin ?? .zero
        let dMax = activeLut?.domainMax ?? SIMD3<Float>(1, 1, 1)
        let usingEDR = (drawable.texture.pixelFormat == .rgba16Float)
        var uniforms = MotionStageUniformsGPU(
            viewportSize: SIMD2<Float>(Float(ml.drawableSize.width), Float(ml.drawableSize.height)),
            sourceSize: currentSourceSize,
            domainMinIntensity: SIMD4<Float>(dMin.x, dMin.y, dMin.z, lutIntensity),
            domainMaxSize: SIMD4<Float>(dMax.x, dMax.y, dMax.z, Float(activeLut?.size ?? 2)),
            zoomPanSplit: SIMD4<Float>(zoomScale, panNormalized.x, panNormalized.y, lutSplitX),
            blendMode: blendMode.rawValue,
            backdropMode: backdropMode.rawValue,
            lutEnabled: (lutEnabled && activeLUTTex != nil) ? 1 : 0,
            channelMode: channelMode.rawValue,
            totalRotationTurns: totalRotationTurns,
            flipHorizontal: flipHorizontal ? 1 : 0,
            isHDRDrawable: usingEDR ? 1 : 0,
            elZoneEnabled: elZoneEnabled ? 1 : 0
        )
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<MotionStageUniformsGPU>.stride, index: 0)
        enc.setFragmentTexture(srcTex, index: 0)
        enc.setFragmentTexture(lutTex, index: 1)
        enc.setFragmentSamplerState(linearSampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()

        if let sc = scopeController, sc.mode != .off {
            let encHint: MetalScopeInputEncoding = (srcTex.pixelFormat == .rgba16Float || srcTex.pixelFormat == .bgra8Unorm_srgb)
                ? .linearDisplayP3
                : .encodedDisplayP3
            let headroom = Float(max(1.0, window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0))
            let scopeLUT: MetalScopeLUTParams? = (lutEnabled && activeLUTTex != nil && activeLut != nil)
                ? MetalScopeLUTParams(
                    lutA: activeLUTTex,
                    domainMinA: dMin,
                    domainMaxA: dMax,
                    sizeA: Float(activeLut!.size),
                    intensityA: lutIntensity,
                    lutB: nil,
                    domainMinB: .zero,
                    domainMaxB: SIMD3<Float>(1, 1, 1),
                    sizeB: 0,
                    intensityB: 0,
                    isDualOverlay: false,
                    bypass: false,
                    interpMode: 0,
                    inputSpace: 0,
                    logDirection: 0
                )
                : nil
            sc.updateFrameSource(
                texture: srcTex,
                encoding: encHint,
                isHDR: usingEDR,
                headroom: headroom,
                lutParams: scopeLUT
            )
        }
    }

    deinit {
        rateObservation?.invalidate()
        timeControlObservation?.invalidate()
    }
}

struct MotionMetalPreviewRepresentable: NSViewRepresentable {
    var player: AVPlayer?
    var cgImage: CGImage?
    var blendMode: MotionVFXBlendMode
    var backdropMode: MotionVFXBackdrop
    var channelMode: MotionChannelMode = .normal
    var lutData: CubeLUT3DData?
    var lutEnabled: Bool
    var lutIntensity: Float
    var lutSplitX: Float = -1.0
    var totalRotationTurns: Int32 = 0
    var flipHorizontal: Bool = false
    var zoomScale: Float = 1.0
    var panNormalized: SIMD2<Float> = .zero
    var isHDR: Bool = false
    var renderRefreshToken: UInt64 = 0
    var elZoneEnabled: Bool = false
    var scopeMode: MetalScopeMode = .off
    var scopeController: MetalScopeSurfaceController? = nil

    func makeNSView(context: Context) -> MotionMetalPreviewNSView {
        let view = MotionMetalPreviewNSView(frame: .zero)
        applyState(to: view)
        return view
    }

    func updateNSView(_ nsView: MotionMetalPreviewNSView, context: Context) {
        applyState(to: nsView)
    }

    static func dismantleNSView(_ nsView: MotionMetalPreviewNSView, coordinator: ()) {
        nsView.detachPlayerOutput()
    }

    private func applyState(to view: MotionMetalPreviewNSView) {
        view.applyPresentation {
            view.scopeController = scopeController
            view.isHDR = isHDR
            view.blendMode = blendMode
            view.backdropMode = backdropMode
            view.channelMode = channelMode
            view.lutEnabled = lutEnabled
            view.lutIntensity = lutIntensity
            view.lutSplitX = lutSplitX
            view.totalRotationTurns = totalRotationTurns
            view.flipHorizontal = flipHorizontal
            view.zoomScale = zoomScale
            view.panNormalized = panNormalized
            view.elZoneEnabled = elZoneEnabled
            view.scopeMode = scopeMode
            view.setLUT(lutData)
            if let player {
                view.attachPlayer(player)
                view.bumpRefreshToken(renderRefreshToken)
            } else {
                view.setStaticImage(cgImage)
            }
        }
    }
}

// MARK: - Phase 2 D2 Professional Motion & Video Inspection Stage

/// Unified Pro Video & Motion Inspection Stage supporting:
/// 1. **Image Sequence Player** (`members(role="frame")` sorted by `frame_index`, 24/25/30/60 fps, step, loop)
/// 2. **Live Photo Stage** (crisp still image + press-and-hold / toggle playback of companion `motion_video`)
/// 3. **Unified Pro Video Stage** (single persistent viewport + waveform timeline + pro transport; seamless GPU Metal surface for VFX blend, Alpha/RGB channel inspection, EDR HDR, 6 Camera Log curves + Library 3D LUTs with Before/After split-wipe & `\` bypass, Mirror/Rotate/Zoom, 8 Composition Guides, Shot Markers & Transcript drawers, and native Outbound Exports)
struct MotionVideoStageView: View {
    enum VideoSideDrawer: Equatable {
        case markers
        case transcript
    }

    let context: AssetStageContext
    let primaryURL: URL
    @ObservedObject var videoController: LightboxVideoController
    let canImportFrame: Bool
    let readOnlyReason: String
    let onCaptureFrame: () -> Void
    let onOpenQuickLook: () -> Void
    let onOpenDefaultApp: () -> Void
    let onToast: (String, ToastSeverity) -> Void
    var appState: AppState? = nil
    var aiPrivacy: Int = 0
    var folderAllowed: Bool = true
    var onSaveFrameImage: ((CGImage, Double) -> Void)? = nil

    @StateObject var seqController = ImageSequencePlayerController()
    @StateObject var scopeController = MetalScopeSurfaceController()
    @StateObject private var scopeShortcutMonitor = StageScopeShortcutMonitor()
    @StateObject private var hostWindowRef = StageHostWindowRef()

    // Live Photo state
    @ViewState var liveStillImage: NSImage? = nil
    @ViewState var livePlayer: AVPlayer? = nil
    @ViewState var liveEndObserver: NSObjectProtocol? = nil
    @ViewState var isLivePlaying: Bool = false
    @ViewState var isLiveLoopToggleOn: Bool = false
    @ViewState var isLiveMuted: Bool = false

    // Unified Pro Video / VFX / 3D LUT / Transform / Guides / Drawer state
    @ViewState var showMotionTools: Bool = false
    @ViewState var vfxBlendMode: MotionVFXBlendMode = .normal
    @ViewState var vfxBackdrop: MotionVFXBackdrop = .dark
    @ViewState var channelMode: MotionChannelMode = .normal
    @ViewState var mountedLUT: CubeLUT3DData? = nil
    @ViewState var lutEnabled: Bool = false
    @ViewState var lutIntensity: Double = 1.0
    @ViewState var lutSplitEnabled: Bool = false
    @ViewState var lutSplitPosition: Double = 0.5

    @ViewState var flipHorizontal: Bool = false
    @ViewState var userRotationTurns: Int = 0
    @ViewState var zoomScale: Double = 1.0
    @ViewState var panNormalized: SIMD2<Float> = .zero
    @ViewState private var panDragOrigin: SIMD2<Float> = .zero
    @ViewState private var isPanning: Bool = false

    @ViewState var activeGuide: VideoCompositionGuide = .none
    @ViewState private var timecodeMode: VideoTimecodeDisplayMode = .smpte
    @ViewState var activeSideDrawer: VideoSideDrawer? = nil
    @ViewState var showVFXPopover: Bool = false
    @ViewState var showLUTPopover: Bool = false
    @ViewState var showVolumePopover: Bool = false
    @ViewState var didUserChangeBackdrop: Bool = false
    @ViewState var isSavingFrameQuick: Bool = false
    @ViewState var showContactPeekSheet: Bool = false

    // Pure-Swift Matroska/WebM EBML + VideoToolbox hardware preview state
    @ViewState private var mkvPreviewResult: MatroskaWebMDecoder.PreviewResult? = nil
    @ViewState private var mkvSelectedFrameIdx: Int = 0
    @ViewState private var mkvIsDecoding: Bool = false
    @ViewState private var mkvDecodedPath: String = ""

    private var isImageSequence: Bool {
        context.compoundKind == .imageSequence
            || context.traits.contains(.imageSequence)
            || context.members.contains(where: { $0.role.lowercased() == "frame" })
    }

    var companionMotionURL: URL? {
        if let m = context.members.first(where: { member in
            let r = member.role.lowercased()
            let e = AssetTaxonomy.normalizeExt(member.ext)
            guard let p = member.resolvedPath, !p.isEmpty, p != primaryURL.path else { return false }
            return r.contains("motion") || r.contains("video") || r.contains("live") || e == "mov" || e == "mp4"
        }), let p = m.resolvedPath {
            return URL(fileURLWithPath: p)
        }
        return nil
    }

    private var isLivePhoto: Bool {
        !isImageSequence && (context.compoundKind == .livePhoto || context.traits.contains(.livePhoto)) && companionMotionURL != nil
    }

    var detectedLogProfileHint: String? {
        let probe = "\(context.name) \(primaryURL.lastPathComponent)"
        if let curve = BuiltInCameraLogCurve.detect(fromProfile: probe) {
            return curve.title
        }
        return context.traits.contains(.logColorSpace) ? "Log" : nil
    }

    /// True whenever the GPU Metal surface should render instead of plain borderless AVPlayerView.
    /// Keeping Metal mounted while `mountedLUT != nil` makes `\` bypass 0-flicker & instant.
    var isMetalFXActive: Bool {
        vfxBlendMode != .normal
            || vfxBackdrop != .dark
            || channelMode != .normal
            || mountedLUT != nil
            || flipHorizontal
            || userRotationTurns != 0
            || zoomScale > 1.001
            || videoController.hasAlphaChannel
            || scopeController.mode != .off
            || scopeController.elZoneEnabled
    }

    var hasNonDefaultVFXOrChannel: Bool {
        vfxBlendMode != .normal || vfxBackdrop != .dark || channelMode != .normal
    }

    private var totalMetalRotationTurns: Int32 {
        Int32((Int(videoController.preferredRotationQuarterTurns) + userRotationTurns) % 4)
    }

    private var effectiveMediaAspect: CGFloat {
        let sz = videoController.naturalPixelSize
        var aspect: CGFloat = (sz.width > 1 && sz.height > 1) ? (sz.width / sz.height) : (16.0 / 9.0)
        if userRotationTurns % 2 != 0 {
            aspect = 1.0 / max(0.05, aspect)
        }
        return aspect
    }

    var body: some View {
        Group {
            if isImageSequence {
                imageSequenceStage
            } else if isLivePhoto {
                livePhotoStage
            } else {
                proVideoVFXLUTStage
            }
        }
        .background(
            StageHostWindowAccessor(ref: hostWindowRef) { win in
                scopeShortcutMonitor.hostWindow = win
            }
            .allowsHitTesting(false)
        )
        .onAppear {
            configureInitialTools()
            scopeShortcutMonitor.hostWindow = hostWindowRef.window ?? NSApp.keyWindow
            scopeShortcutMonitor.attach(scopeController: scopeController)
        }
        .troveOnChange(of: context.itemId) { _, _ in
            configureInitialTools()
        }
        .troveOnChange(of: videoController.hasAlphaChannel) { _, hasAlpha in
            if hasAlpha && !didUserChangeBackdrop {
                vfxBackdrop = .checkerboard
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveVideoStageAction)) { note in
            guard !isImageSequence && !isLivePhoto,
                  let raw = note.userInfo?["action"] as? String,
                  let action = VideoStageShortcutAction(rawValue: raw)
            else { return }
            handleVideoStageShortcut(action)
        }
        .onReceive(NotificationCenter.default.publisher(for: .trovePauseActiveVideo)) { _ in
            stopLiveMotionPlayback()
            if seqController.isPlaying {
                seqController.togglePlayPause()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveStageTogglePlayPause)) { _ in
            if isImageSequence {
                seqController.togglePlayPause()
            } else if isLivePhoto {
                if isLivePlaying || isLiveLoopToggleOn {
                    isLiveLoopToggleOn = false
                    stopLiveMotionPlayback()
                } else {
                    isLiveLoopToggleOn = true
                    startLiveMotionPlayback(loop: true)
                }
            }
        }
        .sheet(isPresented: $showContactPeekSheet) {
            VideoContactPeekSheet(
                itemId: context.itemId,
                title: context.name,
                filePath: primaryURL.path,
                fallbackDuration: videoController.durationSeconds,
                fallbackWidth: Int(videoController.naturalPixelSize.width.rounded()),
                fallbackHeight: Int(videoController.naturalPixelSize.height.rounded()),
                onSelectTimestamp: { sec in
                    videoController.seek(toSeconds: sec)
                },
                onDownloadCloudFile: appState != nil ? {
                    let iid = context.itemId
                    Task { @MainActor in
                        _ = await appState?.hydrateItem(id: iid)
                    }
                } : nil
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveLightboxEscapePressed)) { note in
            guard let box = note.object as? LightboxEscapeConsumeBox, !box.consumed else { return }
            if showVFXPopover {
                showVFXPopover = false
                box.consumed = true
            } else if showLUTPopover {
                showLUTPopover = false
                box.consumed = true
            } else if showVolumePopover {
                showVolumePopover = false
                box.consumed = true
            } else if activeSideDrawer != nil {
                activeSideDrawer = nil
                box.consumed = true
            } else if scopeController.mode != .off {
                scopeController.mode = .off
                box.consumed = true
            }
        }
        .onDisappear {
            scopeShortcutMonitor.detach()
            scopeController.releaseGPU()
            seqController.teardown()
            teardownLivePhoto()
        }
    }

    private func configureInitialTools() {
        let shouldExpand = context.traits.contains(.vfxOverlay) || context.traits.contains(.logColorSpace)
        showMotionTools = shouldExpand
        didUserChangeBackdrop = false
        vfxBackdrop = context.traits.contains(.vfxOverlay) ? .checkerboard : .dark
        vfxBlendMode = .normal
        channelMode = .normal
        flipHorizontal = false
        userRotationTurns = 0
        zoomScale = 1.0
        panNormalized = .zero
        lutSplitEnabled = false
        lutSplitPosition = 0.5

        if context.traits.contains(.logColorSpace) {
            let probe = "\(context.name) \(primaryURL.lastPathComponent)"
            if let cam = BuiltInCameraLogCurve.detect(fromProfile: probe) {
                mountedLUT = cam.makeLUT()
            } else {
                mountedLUT = CubeLUT3DData.makeBuiltInRec709LogCurve()
            }
            lutEnabled = true
            lutIntensity = 1.0
        } else {
            mountedLUT = nil
            lutEnabled = false
            lutIntensity = 1.0
        }
    }

    private func handleVideoStageShortcut(_ action: VideoStageShortcutAction) {
        switch action {
        case .toggleLUTBypass:
            if mountedLUT != nil {
                lutEnabled.toggle()
                onToast(
                    lutEnabled
                        ? TroveL10n.t("video.lut.bypass_active_on", fallback: "3D LUT 预览：开")
                        : TroveL10n.t("video.lut.bypass_active_off", fallback: "3D LUT 预览：原片直通"),
                    .info
                )
            } else {
                // Convenient fallback: mount built-in Rec.709 Log restoration curve
                mountedLUT = CubeLUT3DData.makeBuiltInRec709LogCurve()
                lutEnabled = true
                lutIntensity = 1.0
                onToast(TroveL10n.t("video.lut.mounted_rec709", fallback: "已快速挂载内置 Log → Rec.709"), .info)
            }
        case .cycleGuides:
            activeGuide = activeGuide.next
            onToast(activeGuide.label, .info)
        case .toggleFlipHorizontal:
            flipHorizontal.toggle()
        case .toggleZoom:
            if zoomScale > 1.05 {
                zoomScale = 1.0
                panNormalized = .zero
            } else {
                zoomScale = 2.0
                panNormalized = .zero
            }
        case .rotateClockwise:
            userRotationTurns = (userRotationTurns + 1) % 4
            panNormalized = .zero
        case .copyCurrentFrame:
            copyCurrentFrameQuick()
        }
    }

    // MARK: - C. Unified Pro Video Inspection Stage (Single Persistent Viewport + Waveform Timeline + Drawers)

    private struct PlaybackSource: Equatable {
        let id: String
        let url: URL
    }

    private var proVideoVFXLUTStage: some View {
        VStack(spacing: 8) {
            proVideoTopToolbar

            HStack(spacing: 10) {
                proVideoViewport
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let drawer = activeSideDrawer {
                    Group {
                        switch drawer {
                        case .markers:
                            VideoMarkersDrawerView(
                                primaryURL: primaryURL,
                                assetTitle: context.name,
                                controller: videoController,
                                isWritable: appState?.isWritable ?? true,
                                readOnlyReason: appState?.readOnlyReasonMessage ?? "",
                                onToast: onToast,
                                onClose: { activeSideDrawer = nil }
                            )
                        case .transcript:
                            VideoTranscriptDrawerView(
                                itemId: context.itemId,
                                canMark: canImportFrame,
                                readOnlyReason: readOnlyReason,
                                primaryURL: primaryURL,
                                aiPrivacy: aiPrivacy,
                                folderAllowed: folderAllowed,
                                controller: videoController,
                                onToast: onToast,
                                onClose: { activeSideDrawer = nil }
                            )
                        }
                    }
                    .frame(width: 280)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !videoController.playbackFailed {
                VideoStageTimelineView(
                    itemId: context.itemId,
                    primaryURL: primaryURL,
                    controller: videoController,
                    timecodeMode: $timecodeMode,
                    libHandle: appState?.libHandle,
                    itemIdx: context.itemIdx,
                    assetTitle: context.name,
                    searchQuery: appState?.searchText ?? "",
                    highlightReel: appState?.highlightReel,
                    onToast: onToast
                )

                proVideoTransportBar
            }
        }
        .onAppear {
            loadCurrentVideoAsset()
        }
        .troveOnChange(of: PlaybackSource(id: context.itemId, url: primaryURL)) { _, _ in
            loadCurrentVideoAsset()
        }
    }

    private func loadCurrentVideoAsset() {
        if let state = appState {
            videoController.watchTrackingLib = state.libHandle
            videoController.watchTrackingIsReadOnly = (state.activeReadOnlyReason != nil)
        }
        var initialSeek: Double? = nil
        if let reel = appState?.highlightReel,
           reel.isActive,
           let entry = reel.currentEntry,
           (entry.itemId == context.itemId || (entry.itemIdx >= 0 && UInt32(entry.itemIdx) == context.itemIdx))
        {
            initialSeek = entry.startSeconds
        }
        videoController.load(url: primaryURL, itemId: context.itemId, initialSeekSeconds: initialSeek)
    }

    // MARK: - Single Persistent Video Viewport (Surface Swap Only, Zero Reloads)

    private var proVideoViewport: some View {
        GeometryReader { geo in
            ZStack {
                if videoController.playbackFailed {
                    videoPlaybackFailureView
                } else {
                    if isMetalFXActive {
                        MotionMetalPreviewRepresentable(
                            player: videoController.player,
                            cgImage: nil,
                            blendMode: vfxBlendMode,
                            backdropMode: vfxBackdrop,
                            channelMode: channelMode,
                            lutData: mountedLUT,
                            lutEnabled: lutEnabled,
                            lutIntensity: Float(lutIntensity),
                            lutSplitX: (lutEnabled && mountedLUT != nil && lutSplitEnabled) ? Float(lutSplitPosition) : -1.0,
                            totalRotationTurns: totalMetalRotationTurns,
                            flipHorizontal: flipHorizontal,
                            zoomScale: Float(zoomScale),
                            panNormalized: panNormalized,
                            isHDR: videoController.isHDRContent,
                            renderRefreshToken: videoController.renderRefreshToken,
                            elZoneEnabled: scopeController.elZoneEnabled,
                            scopeMode: scopeController.mode,
                            scopeController: scopeController
                        )
                    } else {
                        LightboxAVPlayerHostView(controller: videoController, controlsStyle: .none)
                    }

                    // Non-interactive Composition & Safe-Area Guides Overlay
                    VideoCompositionGuidesOverlay(
                        guide: activeGuide,
                        mediaAspect: effectiveMediaAspect
                    )

                    // Interactive Before / After LUT Split-Wipe Divider
                    if lutEnabled, mountedLUT != nil, lutSplitEnabled {
                        lutSplitWipeOverlay(size: geo.size)
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        guard zoomScale > 1.05 else { return }
                        if !isPanning {
                            panDragOrigin = panNormalized
                            isPanning = true
                        }
                        let w = max(1, geo.size.width)
                        let h = max(1, geo.size.height)
                        let limit = Float(max(0.0, (zoomScale - 1.0) * 0.5))
                        let nx = max(-limit, min(limit, panDragOrigin.x + Float(value.translation.width / w)))
                        let ny = max(-limit, min(limit, panDragOrigin.y + Float(value.translation.height / h)))
                        panNormalized = SIMD2<Float>(nx, ny)
                    }
                    .onEnded { _ in
                        isPanning = false
                    }
            )
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    if zoomScale > 1.05 {
                        zoomScale = 1.0
                        panNormalized = .zero
                    } else {
                        videoController.togglePlayPause()
                    }
                }
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.75)
        )
        .overlay(alignment: .topLeading) {
            viewportStatusBadges
                .padding(10)
        }
        .overlay {
            MetalScopeOverlayHUD(controller: scopeController, alignment: .bottomLeading)
        }
        .overlay(alignment: .top) {
            if let state = appState {
                HighlightReelStageOverlay(
                    appState: state,
                    highlightReel: state.highlightReel,
                    videoController: videoController,
                    currentItemId: context.itemId,
                    currentItemIdx: context.itemIdx
                )
                .padding(.top, 10)
                .padding(.horizontal, 12)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if zoomScale > 1.05 {
                Button {
                    zoomScale = 1.0
                    panNormalized = .zero
                } label: {
                    Text(String(format: "%.0f× · %@", zoomScale, TroveL10n.t("video.zoom.reset_hint", fallback: "重置 (Z)")))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.66), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(10)
            }
        }
    }

    private func lutSplitWipeOverlay(size: CGSize) -> some View {
        let x = max(16, min(size.width - 16, size.width * CGFloat(lutSplitPosition)))
        return ZStack(alignment: .topLeading) {
            // Vertical divider line
            Rectangle()
                .fill(Color.white.opacity(0.88))
                .frame(width: 1.5, height: size.height)
                .shadow(color: .black.opacity(0.6), radius: 2)
                .position(x: x, y: size.height * 0.5)
                .allowsHitTesting(false)

            // BEFORE / AFTER micro labels
            HStack(spacing: 12) {
                Text(TroveL10n.t("video.lut.split_before", fallback: "原片"))
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.62), in: Capsule())
                Text(TroveL10n.t("video.lut.split_after", fallback: "LUT"))
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.62), in: Capsule())
            }
            .position(x: x, y: 20)
            .allowsHitTesting(false)

            // Draggable circular grabber
            ZStack {
                Circle()
                    .fill(Color.black.opacity(0.72))
                    .frame(width: 28, height: 28)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.9), lineWidth: 1.2))
                Image(systemName: "arrow.left.and.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
            }
            .position(x: x, y: size.height * 0.5)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        let frac = Double(val.location.x / max(1, size.width))
                        lutSplitPosition = max(0.04, min(0.96, frac))
                    }
            )
        }
    }

    private var viewportStatusBadges: some View {
        HStack(spacing: 6) {
            if abs(videoController.shuttleRate) > 0.05 {
                let isRev = videoController.shuttleRate < 0
                let mag = Int(abs(videoController.shuttleRate).rounded())
                Text(isRev ? "◄◄ \(mag)×" : "►► \(mag)×")
                    .font(.caption2.monospacedDigit().weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.85), in: Capsule())
            }
            if let lut = mountedLUT {
                Text(
                    lutEnabled
                        ? "3D LUT · \(lut.title) (\(Int((lutIntensity * 100).rounded()))%)"
                        : TroveL10n.t("video.hud.lut_bypassed", fallback: "原片直通 (\\)")
                )
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(lutEnabled ? .orange : .white.opacity(0.88))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.65), in: Capsule())
            }
            if channelMode != .normal {
                Text(channelMode.label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.65), in: Capsule())
            }
            if vfxBlendMode != .normal {
                Text(vfxBlendMode.label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.purple)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.65), in: Capsule())
            }
            if flipHorizontal {
                Text(TroveL10n.t("video.hud.mirrored", fallback: "镜像"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.65), in: Capsule())
            }
            if userRotationTurns != 0 {
                Text("\(userRotationTurns * 90)°")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.65), in: Capsule())
            }
        }
        .allowsHitTesting(false)
    }

    private var videoPlaybackFailureView: some View {
        let isMatroska = MatroskaWebMDecoder.isMatroskaOrWebM(path: primaryURL.path)
        return Group {
            if isMatroska, let preview = mkvPreviewResult, !preview.keyframes.isEmpty, mkvDecodedPath == primaryURL.path {
                mkvVideoToolboxPreviewView(preview: preview)
            } else {
                VStack(spacing: 14) {
                    if isMatroska && mkvIsDecoding {
                        ProgressView()
                            .controlSize(.regular)
                        Text(TroveL10n.t("video.mkv.vt_decoding", fallback: "正在通过 VideoToolbox 硬解 MKV/WebM 关键帧…"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "film.stack")
                            .font(.system(size: 38, weight: .light))
                            .foregroundStyle(.secondary)

                        if let ext = videoController.unsupportedContainerExt, !ext.isEmpty {
                            Text(ext)
                                .font(.caption.monospaced().weight(.bold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)
                                .background(Color.orange.opacity(0.16), in: Capsule())
                        }

                        Text(
                            videoController.failureReason
                                ?? TroveL10n.t("video.error.decode_failed", fallback: "系统 AVFoundation 无法播放该视频编码，可尝试 QuickLook 或默认应用打开。")
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                    }

                    HStack(spacing: 10) {
                        Button {
                            onOpenQuickLook()
                        } label: {
                            Label(TroveL10n.t("video.outbound.quicklook", fallback: "系统 QuickLook 预览"), systemImage: "eye")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button {
                            onOpenDefaultApp()
                        } label: {
                            Label(TroveL10n.t("video.outbound.open_default", fallback: "使用默认应用打开"), systemImage: "arrow.up.forward.app")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([primaryURL])
                        } label: {
                            Label(TroveL10n.t("video.outbound.reveal_finder", fallback: "在 Finder 中显示"), systemImage: "folder")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.35))
            }
        }
        .task(id: "\(primaryURL.path)|\(videoController.playbackFailed)") {
            guard videoController.playbackFailed,
                  MatroskaWebMDecoder.isMatroskaOrWebM(path: primaryURL.path)
            else { return }
            if mkvDecodedPath == primaryURL.path && mkvPreviewResult != nil {
                return
            }
            let targetPath = primaryURL.path
            mkvIsDecoding = true
            mkvPreviewResult = nil
            mkvSelectedFrameIdx = 0
            let decoded = await Task.detached(priority: .userInitiated) {
                MatroskaWebMDecoder.probeAndDecodePreview(
                    atPath: targetPath,
                    maxKeyframes: 6,
                    maxPixelSize: 2048
                )
            }.value
            guard !Task.isCancelled, targetPath == primaryURL.path else { return }
            mkvDecodedPath = targetPath
            mkvPreviewResult = decoded
            mkvSelectedFrameIdx = 0
            mkvIsDecoding = false
        }
    }

    @ViewBuilder
    private func mkvVideoToolboxPreviewView(preview: MatroskaWebMDecoder.PreviewResult) -> some View {
        let clampedIdx = max(0, min(preview.keyframes.count - 1, mkvSelectedFrameIdx))
        let activeFrame = preview.keyframes[clampedIdx]
        let containerLabel = primaryURL.pathExtension.isEmpty ? "MKV" : primaryURL.pathExtension.uppercased()
        let activeNSImage = NSImage(
            cgImage: activeFrame.image,
            size: NSSize(width: activeFrame.image.width, height: activeFrame.image.height)
        )

        VStack(spacing: 10) {
            ZStack {
                Color.black.opacity(0.88)

                Image(nsImage: activeNSImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(alignment: .topLeading) {
                HStack(spacing: 6) {
                    Text(TroveL10n.t("video.mkv.vt_badge", fallback: "VideoToolbox 硬解预览"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.88), in: Capsule())

                    Text("\(containerLabel) · \(preview.codecName)")
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.66), in: Capsule())

                    if preview.pixelWidth > 0 && preview.pixelHeight > 0 {
                        Text("\(preview.pixelWidth)×\(preview.pixelHeight)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.66), in: Capsule())
                    }

                    if let dur = preview.durationSeconds, dur > 0.05 {
                        Text(formatMKVTimestamp(dur))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.66), in: Capsule())
                    }

                    if preview.isHDR {
                        Text("HDR")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.yellow)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.yellow.opacity(0.20), in: Capsule())
                    }
                }
                .padding(10)
            }
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: 8) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.writeObjects([activeNSImage])
                        onToast(TroveL10n.t("video.mkv.frame_copied", fallback: "已复制当前硬解关键帧到剪贴板"), .success)
                    } label: {
                        Label(TroveL10n.t("video.mkv.copy_frame", fallback: "复制帧"), systemImage: "doc.on.doc")
                            .font(.caption2.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        onOpenQuickLook()
                    } label: {
                        Label(TroveL10n.t("video.outbound.quicklook", fallback: "系统 QuickLook 预览"), systemImage: "eye")
                            .font(.caption2.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        onOpenDefaultApp()
                    } label: {
                        Label(TroveL10n.t("video.outbound.open_default", fallback: "使用默认应用打开"), systemImage: "arrow.up.forward.app")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(10)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(10)
            }

            if preview.keyframes.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(preview.keyframes.enumerated()), id: \.offset) { idx, kf in
                            let selected = (idx == clampedIdx)
                            let thumb = NSImage(
                                cgImage: kf.image,
                                size: NSSize(width: kf.image.width, height: kf.image.height)
                            )
                            Button {
                                mkvSelectedFrameIdx = idx
                            } label: {
                                VStack(spacing: 3) {
                                    Image(nsImage: thumb)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 88, height: 50)
                                        .clipped()
                                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                .strokeBorder(selected ? Color.accentColor : Color.white.opacity(0.18), lineWidth: selected ? 2 : 0.75)
                                        )
                                    Text(formatMKVTimestamp(kf.timestampSeconds))
                                        .font(.system(size: 9.5, weight: selected ? .semibold : .regular).monospacedDigit())
                                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                }
                .frame(height: 68)
                .padding(.vertical, 4)
                .troveDarkStageGlassCard(cornerRadius: 8, interactive: false)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.32))
    }

    private func formatMKVTimestamp(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}
