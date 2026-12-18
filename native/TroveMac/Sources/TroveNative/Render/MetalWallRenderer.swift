import AppKit
import CTroveFFI
import Foundation
import Metal
import QuartzCore

final class MetalWallRenderer {
    private struct PipelineBundle {
        let pixelFormat: MTLPixelFormat
        let shadowPipeline: MTLRenderPipelineState?
        let instancedPipeline: MTLRenderPipelineState?
        let microTilePipeline: MTLRenderPipelineState?
        let microOpaquePipeline: MTLRenderPipelineState?
        let singlePipeline: MTLRenderPipelineState
        let overlayShapePipeline: MTLRenderPipelineState
        let overlayTextPipeline: MTLRenderPipelineState
        let marqueePipeline: MTLRenderPipelineState
        let zoomCompositePipeline: MTLRenderPipelineState
    }

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let supportsBindless: Bool
    let loadedPrecompiledMetallib: Bool
    let shaderCompileMs: Double

    private let shaderLibrary: MTLLibrary
    private let sdrPipelines: PipelineBundle
    private var hdrPipelines: PipelineBundle?
    private let hdrBuildLock = NSLock()
    private var hdrPrewarmStarted: Bool = false

    private(set) var isHDRPipelineActive: Bool = false

    var activeColorPixelFormat: MTLPixelFormat {
        isHDRPipelineActive ? .rgba16Float : .bgra8Unorm_srgb
    }

    // Active pipeline accessors (follows current target pixel format / HDR mode)
    var instancedPipeline: MTLRenderPipelineState? { activeBundle.instancedPipeline }
    var microTilePipeline: MTLRenderPipelineState? { activeBundle.microTilePipeline }
    var singlePipeline: MTLRenderPipelineState { activeBundle.singlePipeline }
    var overlayShapePipeline: MTLRenderPipelineState { activeBundle.overlayShapePipeline }
    var overlayTextPipeline: MTLRenderPipelineState { activeBundle.overlayTextPipeline }
    var marqueePipeline: MTLRenderPipelineState { activeBundle.marqueePipeline }

    /// Active render target pixel format (`.bgra8Unorm_srgb` for SDR / offscreen Verify; `.rgba16Float` for EDR).
    var activeTargetPixelFormat: MTLPixelFormat = .bgra8Unorm_srgb {
        didSet {
            if activeTargetPixelFormat == .rgba16Float {
                _ = ensureHDRPipelinesBuilt()
            }
        }
    }
    /// Current display EDR headroom (`>= 1.0`, e.g. `2.0..16.0` on Apple XDR displays).
    var activeEDRHeadroom: Float = 1.0
    /// Enables subtle hover micro-lift & top-edge specular highlight (gated by Reduce Motion / displayOptions).
    var enableHoverLift: Bool = true
    /// Window key/active state packed into `FrameUniforms.hdrParams.w` bit 0 for calm inactive-window selection dimming.
    var isWindowActive: Bool = true
    /// Accessibility Increase Contrast state packed into `FrameUniforms.hdrParams.w` bit 1.
    var isHighContrast: Bool = false

    let sampler: MTLSamplerState
    private(set) var l0Sampler: MTLSamplerState
    private var l0SamplerLodMax: Float = 3.0
    let l1Sampler: MTLSamplerState
    let nearestSampler: MTLSamplerState
    let textSampler: MTLSamplerState
    let fallbackTexture: MTLTexture
    let fallbackArrayTexture: MTLTexture

    /// Opt-in visual audit collection (disabled in production to eliminate 120Hz per-card audit allocations/hashing).
    var enableVisualAudit: Bool = false

    private let maxFramesInFlight = 3
    private let frameSemaphore = DispatchSemaphore(value: 3)
    private var ringIndex = 0
    private var currentFrameSeq: UInt64 = 1
    private var completedFrameSeq: UInt64 = 0
    private let frameSeqLock = NSLock()

    private var instanceBuffers: [MTLBuffer] = []
    private var resourceIDBuffers: [MTLBuffer] = []
    private var ringCapacity: Int = 4096
    private var retiredBuffers: [(buf: MTLBuffer, expireAfterFrame: UInt64)] = []

    private var overlayShapeBuffers: [MTLBuffer] = []
    private var overlayShapeCapacity: Int = 4096
    private var overlayTextBuffers: [MTLBuffer] = []
    private var overlayTextCapacity: Int = 4096
    private var zoomCompositeTexture: MTLTexture?
    private let reusableZoomOffscreenPass: MTLRenderPassDescriptor = {
        let p = MTLRenderPassDescriptor()
        p.colorAttachments[0].loadAction = .clear
        p.colorAttachments[0].storeAction = .store
        return p
    }()

    private static let srgbLut: [Float] = (0..<256).map { i in
        let c = Float(i) / 255.0
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    // Reusable scratch buffers per frame (zero per-frame heap churn)
    var scratchHeroInstances: [CardInstance] = []
    var scratchMicroInstances: [CardInstance] = []
    private var scratchCombinedInstances: [CardInstance] = []
    var scratchResourceIDs: [MTLResourceID] = []
    var scratchTextures: [MTLTexture] = []
    var scratchTextureMap: [ObjectIdentifier: Int32] = [:]
    private var scratchOverlayShapes: [OverlayShapeInstance] = []
    private var scratchOverlayTexts: [OverlayTextInstance] = []
    private var scratchEmittedOverrideItems: Set<UInt32> = []

    // Frame telemetry (populated only when `enableVisualAudit == true`)
    private(set) var lastFrameAudit = FrameVisualAudit()
    private var hadTextureByItemIdx: Set<UInt32> = []

    var completedFrameNumber: UInt64 {
        frameSeqLock.lock()
        let v = completedFrameSeq
        frameSeqLock.unlock()
        return v
    }

    var currentFrameNumber: UInt64 {
        frameSeqLock.lock()
        let v = currentFrameSeq
        frameSeqLock.unlock()
        return v
    }

    var activeRingSlot: Int {
        ringIndex % maxFramesInFlight
    }

    private var activeBundle: PipelineBundle {
        if activeTargetPixelFormat == .rgba16Float {
            hdrBuildLock.lock()
            let edr = hdrPipelines
            hdrBuildLock.unlock()
            if let edr {
                return edr
            }
        }
        return sdrPipelines
    }

    private static let baseRequiredShaderFunctions = [
        "troveCardShadowVertex",
        "troveCardShadowFragment",
        "troveCardVertexInstanced",
        "troveCardFragmentAtlasInstanced",
        "troveMicroVertexInstanced",
        "troveMicroFragmentAtlasInstanced",
        "troveMicroOpaqueVertexInstanced",
        "troveMicroOpaqueFragmentAtlasInstanced",
        "troveCardVertexSingle",
        "troveCardFragmentSingle",
        "troveOverlayShapeVertex",
        "troveOverlayShapeFragment",
        "troveOverlayTextVertex",
        "troveOverlayTextFragment",
        "troveMarqueeVertex",
        "troveMarqueeFragment",
        "troveZoomCompositeVertex",
        "troveZoomCompositeFragment",
    ]

    private static let bindlessRequiredShaderFunctions = [
        "troveCardFragmentBindless",
        "troveMicroFragmentBindless",
        "troveMicroOpaqueFragmentBindless",
    ]

    private static func loadShaderLibrary(device: MTLDevice, requiresBindless: Bool) -> (library: MTLLibrary, precompiled: Bool)? {
        let requiredFns = requiresBindless
            ? (baseRequiredShaderFunctions + bindlessRequiredShaderFunctions)
            : baseRequiredShaderFunctions
        // 1. Prefer precompiled `.metallib` inside app bundle (`TroveWall.metallib` -> `default.metallib`)
        for name in ["TroveWall", "default"] {
            if let url = Bundle.main.url(forResource: name, withExtension: "metallib"),
               let lib = try? device.makeLibrary(URL: url)
            {
                let hasAll = requiredFns.allSatisfy { lib.makeFunction(name: $0) != nil }
                if hasAll {
                    return (lib, true)
                }
            }
        }
        // 2. Automatic CLT-safe fallback: runtime MSL compilation (3.0 for Tier-2 bindless, 2.4 for Tier-1)
        let opts = MTLCompileOptions()
        opts.languageVersion = requiresBindless ? .version3_0 : .version2_4
        do {
            let lib = try device.makeLibrary(source: kMetalWallShaderSource, options: opts)
            return (lib, false)
        } catch {
            fputs("[TroveNative] Metal shader compile failed: \(error)\n", stderr)
            return nil
        }
    }

    private static func buildPipelineBundle(
        device: MTLDevice,
        library: MTLLibrary,
        pixelFormat: MTLPixelFormat,
        bindlessTier2: Bool
    ) -> PipelineBundle? {
        func makePSO(vName: String, fName: String, blending: Bool = true) -> MTLRenderPipelineState? {
            guard let vfn = library.makeFunction(name: vName),
                  let ffn = library.makeFunction(name: fName) else {
                fputs("[TroveNative] Missing Metal function: \(vName) / \(fName)\n", stderr)
                return nil
            }
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = vfn
            d.fragmentFunction = ffn
            d.colorAttachments[0].pixelFormat = pixelFormat
            d.colorAttachments[0].isBlendingEnabled = blending
            if blending {
                d.colorAttachments[0].sourceRGBBlendFactor = .one
                d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                d.colorAttachments[0].sourceAlphaBlendFactor = .one
                d.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            do {
                return try device.makeRenderPipelineState(descriptor: d)
            } catch {
                fputs("[TroveNative] Metal PSO compile failed (\(vName)/\(fName), fmt=\(pixelFormat.rawValue)): \(error)\n", stderr)
                return nil
            }
        }

        let shadowPSO = makePSO(vName: "troveCardShadowVertex", fName: "troveCardShadowFragment", blending: true)
        let instancedPSO = makePSO(
            vName: "troveCardVertexInstanced",
            fName: bindlessTier2 ? "troveCardFragmentBindless" : "troveCardFragmentAtlasInstanced",
            blending: true
        )
        let microPSO = makePSO(
            vName: "troveMicroVertexInstanced",
            fName: bindlessTier2 ? "troveMicroFragmentBindless" : "troveMicroFragmentAtlasInstanced",
            blending: true
        )
        let microOpaquePSO = makePSO(
            vName: "troveMicroOpaqueVertexInstanced",
            fName: bindlessTier2 ? "troveMicroOpaqueFragmentBindless" : "troveMicroOpaqueFragmentAtlasInstanced",
            blending: false
        )

        guard let singlePSO = makePSO(vName: "troveCardVertexSingle", fName: "troveCardFragmentSingle", blending: true),
              let shapePSO = makePSO(vName: "troveOverlayShapeVertex", fName: "troveOverlayShapeFragment", blending: true),
              let textPSO = makePSO(vName: "troveOverlayTextVertex", fName: "troveOverlayTextFragment", blending: true),
              let marqPSO = makePSO(vName: "troveMarqueeVertex", fName: "troveMarqueeFragment", blending: true),
              let zoomCompPSO = makePSO(vName: "troveZoomCompositeVertex", fName: "troveZoomCompositeFragment", blending: true)
        else { return nil }

        return PipelineBundle(
            pixelFormat: pixelFormat,
            shadowPipeline: shadowPSO,
            instancedPipeline: instancedPSO,
            microTilePipeline: microPSO,
            microOpaquePipeline: microOpaquePSO,
            singlePipeline: singlePSO,
            overlayShapePipeline: shapePSO,
            overlayTextPipeline: textPSO,
            marqueePipeline: marqPSO,
            zoomCompositePipeline: zoomCompPSO
        )
    }

    init?(device: MTLDevice) {
        self.device = device
        guard let queue = device.makeCommandQueue() else { return nil }
        self.commandQueue = queue

        let bindlessTier2 = TroveMetalCapabilities.supportsBindless(for: device)
        self.supportsBindless = bindlessTier2

        let t0 = CFAbsoluteTimeGetCurrent()
        guard let loaded = Self.loadShaderLibrary(device: device, requiresBindless: bindlessTier2) else {
            return nil
        }
        let library = loaded.library
        self.loadedPrecompiledMetallib = loaded.precompiled
        self.shaderCompileMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        self.shaderLibrary = library

        guard let sdr = Self.buildPipelineBundle(
            device: device,
            library: library,
            pixelFormat: .bgra8Unorm_srgb,
            bindlessTier2: bindlessTier2
        ) else { return nil }
        self.sdrPipelines = sdr

        func makeSampler(lodMax: Float, mip: MTLSamplerMipFilter = .linear, maxAnisotropy: Int = 1) -> MTLSamplerState? {
            let sDesc = MTLSamplerDescriptor()
            sDesc.minFilter = .linear
            sDesc.magFilter = .linear
            sDesc.mipFilter = mip
            sDesc.maxAnisotropy = max(1, maxAnisotropy)
            sDesc.sAddressMode = .clampToEdge
            sDesc.tAddressMode = .clampToEdge
            sDesc.lodMinClamp = 0.0
            sDesc.lodMaxClamp = lodMax
            return device.makeSamplerState(descriptor: sDesc)
        }

        let nearestDesc = MTLSamplerDescriptor()
        nearestDesc.minFilter = .nearest
        nearestDesc.magFilter = .nearest
        nearestDesc.mipFilter = .notMipmapped
        nearestDesc.maxAnisotropy = 1
        nearestDesc.sAddressMode = .clampToEdge
        nearestDesc.tAddressMode = .clampToEdge

        // Standalone L2 textures have no atlas neighbors: 4x anisotropic + full mipmaps eliminates zoom-out moiré!
        // L0/L1 array atlases strictly keep maxAnisotropy = 1 to guarantee zero cross-tile bleed on extruded borders.
        guard let samp = makeSampler(lodMax: 16.0, mip: .linear, maxAnisotropy: 4),
              let l0Samp = makeSampler(lodMax: 3.0, mip: .linear, maxAnisotropy: 1),
              let l1Samp = makeSampler(lodMax: 2.0, mip: .linear, maxAnisotropy: 1),
              let nSamp = device.makeSamplerState(descriptor: nearestDesc),
              let tSamp = makeSampler(lodMax: 0.0, mip: .notMipmapped, maxAnisotropy: 1)
        else { return nil }

        self.sampler = samp
        self.l0Sampler = l0Samp
        self.l1Sampler = l1Samp
        self.nearestSampler = nSamp
        self.textSampler = tSamp

        let cpuTexMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        let fDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 1, height: 1, mipmapped: false
        )
        fDesc.storageMode = cpuTexMode
        guard let fb = device.makeTexture(descriptor: fDesc) else { return nil }
        var px: [UInt8] = [0, 0, 0, 0]
        fb.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
        self.fallbackTexture = fb

        let arrDesc = MTLTextureDescriptor()
        arrDesc.textureType = .type2DArray
        arrDesc.pixelFormat = .bgra8Unorm_srgb
        arrDesc.width = 4
        arrDesc.height = 4
        arrDesc.arrayLength = 1
        arrDesc.mipmapLevelCount = 1
        arrDesc.storageMode = cpuTexMode
        guard let fbArr = device.makeTexture(descriptor: arrDesc) else { return nil }
        var px4 = [UInt8](repeating: 0, count: 4 * 4 * 4)
        fbArr.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0, slice: 0, withBytes: &px4, bytesPerRow: 16, bytesPerImage: 64)
        self.fallbackArrayTexture = fbArr

        scratchHeroInstances.reserveCapacity(1024)
        scratchMicroInstances.reserveCapacity(2048)
        scratchCombinedInstances.reserveCapacity(3072)
        scratchResourceIDs.reserveCapacity(1024)
        scratchTextures.reserveCapacity(1024)
        scratchOverlayShapes.reserveCapacity(1024)
        scratchOverlayTexts.reserveCapacity(1024)
        allocateRingBuffers(capacity: ringCapacity)
        allocateOverlayRingBuffers(shapeCap: overlayShapeCapacity, textCap: overlayTextCapacity)
    }

    @discardableResult
    private func ensureHDRPipelinesBuilt() -> Bool {
        hdrBuildLock.lock()
        let existing = hdrPipelines
        hdrBuildLock.unlock()
        if existing != nil {
            return true
        }
        guard let built = Self.buildPipelineBundle(
            device: device,
            library: shaderLibrary,
            pixelFormat: .rgba16Float,
            bindlessTier2: supportsBindless
        ) else {
            return false
        }
        hdrBuildLock.lock()
        if hdrPipelines == nil {
            hdrPipelines = built
        }
        hdrPrewarmStarted = true
        hdrBuildLock.unlock()
        return true
    }

    /// Asynchronously pre-compiles the `.rgba16Float` EDR/HDR PSO variants off the main thread
    /// so enabling HDR preview incurs zero main-thread hitch.
    func prewarmHDRPipelinesAsync() {
        hdrBuildLock.lock()
        if hdrPipelines != nil || hdrPrewarmStarted {
            hdrBuildLock.unlock()
            return
        }
        hdrPrewarmStarted = true
        hdrBuildLock.unlock()

        let dev = self.device
        let lib = self.shaderLibrary
        let bindless = self.supportsBindless
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let built = Self.buildPipelineBundle(
                device: dev,
                library: lib,
                pixelFormat: .rgba16Float,
                bindlessTier2: bindless
            )
            guard let self else { return }
            self.hdrBuildLock.lock()
            if self.hdrPipelines == nil, let built {
                self.hdrPipelines = built
            } else if built == nil {
                self.hdrPrewarmStarted = false
            }
            self.hdrBuildLock.unlock()
        }
    }

    /// Switches active render pipeline states between SDR (`.bgra8Unorm_srgb`) and EDR/HDR (`.rgba16Float`).
    /// When disabled (default), `.rgba16Float` pipelines are never compiled or bound.
    @discardableResult
    func setHDRMode(_ enabled: Bool) -> Bool {
        if !enabled {
            isHDRPipelineActive = false
            activeTargetPixelFormat = .bgra8Unorm_srgb
            return true
        }
        guard ensureHDRPipelinesBuilt() else {
            isHDRPipelineActive = false
            activeTargetPixelFormat = .bgra8Unorm_srgb
            return false
        }
        isHDRPipelineActive = true
        activeTargetPixelFormat = .rgba16Float
        return true
    }

    func configureL0Sampler(lodMaxClamp: Float) {
        guard abs(l0SamplerLodMax - lodMaxClamp) > 0.05 else { return }
        let sDesc = MTLSamplerDescriptor()
        sDesc.minFilter = .linear
        sDesc.magFilter = .linear
        sDesc.mipFilter = .linear
        sDesc.maxAnisotropy = 1
        sDesc.sAddressMode = .clampToEdge
        sDesc.tAddressMode = .clampToEdge
        sDesc.lodMinClamp = 0.0
        sDesc.lodMaxClamp = lodMaxClamp
        if let s = device.makeSamplerState(descriptor: sDesc) {
            self.l0Sampler = s
            self.l0SamplerLodMax = lodMaxClamp
        }
    }

    private func allocateRingBuffers(capacity: Int) {
        let cur = currentFrameNumber
        for b in instanceBuffers { retiredBuffers.append((b, cur + 3)) }
        for b in resourceIDBuffers { retiredBuffers.append((b, cur + 3)) }
        ringCapacity = capacity
        instanceBuffers.removeAll(keepingCapacity: true)
        resourceIDBuffers.removeAll(keepingCapacity: true)
        let instBytes = capacity * MemoryLayout<CardInstance>.stride
        let resBytes = max(256, capacity) * MemoryLayout<MTLResourceID>.stride
        for _ in 0..<maxFramesInFlight {
            guard let ib = device.makeBuffer(length: instBytes, options: [.storageModeShared]) else { continue }
            if supportsBindless {
                guard let rb = device.makeBuffer(length: resBytes, options: [.storageModeShared]) else { continue }
                instanceBuffers.append(ib)
                resourceIDBuffers.append(rb)
            } else {
                instanceBuffers.append(ib)
            }
        }
    }

    private func allocateOverlayRingBuffers(shapeCap: Int, textCap: Int) {
        let cur = currentFrameNumber
        for b in overlayShapeBuffers { retiredBuffers.append((b, cur + 3)) }
        for b in overlayTextBuffers { retiredBuffers.append((b, cur + 3)) }
        overlayShapeCapacity = shapeCap
        overlayTextCapacity = textCap
        overlayShapeBuffers.removeAll(keepingCapacity: true)
        overlayTextBuffers.removeAll(keepingCapacity: true)
        let sBytes = max(1024, shapeCap * MemoryLayout<OverlayShapeInstance>.stride)
        let tBytes = max(1024, textCap * MemoryLayout<OverlayTextInstance>.stride)
        for _ in 0..<maxFramesInFlight {
            if let sb = device.makeBuffer(length: sBytes, options: [.storageModeShared]),
               let tb = device.makeBuffer(length: tBytes, options: [.storageModeShared]) {
                overlayShapeBuffers.append(sb)
                overlayTextBuffers.append(tb)
            }
        }
    }

    func beginFrameWait() {
        frameSemaphore.wait()
        let done = completedFrameNumber
        retiredBuffers.removeAll { done >= $0.expireAfterFrame }
    }

    func cancelFrameWait() {
        frameSemaphore.signal()
    }

    func drainInFlightFrames() {
        for _ in 0..<maxFramesInFlight {
            frameSemaphore.wait()
        }
        for _ in 0..<maxFramesInFlight {
            frameSemaphore.signal()
        }
        let done = completedFrameNumber
        retiredBuffers.removeAll { done >= $0.expireAfterFrame }
    }

    deinit {
        // Do NOT call `setPurgeableState(.empty)` here: ARC safely releases MTLBuffers
        // only after any in-flight GPU command buffers referencing them finish.
    }

    func nextFrameNumber() -> UInt64 {
        ringIndex &+= 1
        frameSeqLock.lock()
        currentFrameSeq &+= 1
        let f = currentFrameSeq
        frameSeqLock.unlock()
        return f
    }

    func signalFrameCompletion(commandBuffer: MTLCommandBuffer, frameNumber: UInt64? = nil) {
        let seq = frameNumber ?? nextFrameNumber()
        let sem = frameSemaphore
        commandBuffer.addCompletedHandler { [weak self] _ in
            if let self {
                self.frameSeqLock.lock()
                if seq > self.completedFrameSeq {
                    self.completedFrameSeq = seq
                }
                self.frameSeqLock.unlock()
            }
            sem.signal()
        }
    }

    func resetFadeBackTracker() {
        hadTextureByItemIdx.removeAll(keepingCapacity: true)
    }

    static func srgbToLinear(_ c: Float) -> Float {
        c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    static func linearClearColor(isDark: Bool) -> MTLClearColor {
        let rgb = isDark ? srgbToLinear(16.0 / 255.0) : srgbToLinear(243.0 / 255.0)
        return MTLClearColor(red: Double(rgb), green: Double(rgb), blue: Double(rgb), alpha: 1.0)
    }

    static func accentLinearVector(from color: NSColor) -> SIMD4<Float> {
        let conv = color.usingColorSpace(.displayP3) ?? color.usingColorSpace(.sRGB) ?? color
        return SIMD4<Float>(
            srgbToLinear(Float(conv.redComponent)),
            srgbToLinear(Float(conv.greenComponent)),
            srgbToLinear(Float(conv.blueComponent)),
            Float(conv.alphaComponent)
        )
    }

    private func registerBindlessTexture(_ tex: MTLTexture) -> Int32 {
        let oid = ObjectIdentifier(tex)
        if let existingIdx = scratchTextureMap[oid] {
            return existingIdx
        }
        let newIdx = Int32(scratchTextures.count)
        scratchTextures.append(tex)
        if supportsBindless {
            scratchResourceIDs.append(tex.gpuResourceID)
        }
        scratchTextureMap[oid] = newIdx
        return newIdx
    }

    private func computeAspectUvRect(
        cardWidth rw: Float,
        cardHeight rh: Float,
        texW: Int,
        texH: Int,
        mode: WallLayoutMode,
        gridFitMode: GridFitMode,
        focalX: Float = 0.5,
        focalY: Float = 0.5
    ) -> SIMD4<Float> {
        let cardAspect = rw / max(rh, 1.0)
        let texAspect = Float(texW) / Float(max(texH, 1))
        guard cardAspect > 0.01 && texAspect > 0.01 else {
            return SIMD4<Float>(0, 0, 1, 1)
        }
        let useFit = (mode == .grid && gridFitMode == .fit)
        if useFit {
            if texAspect > cardAspect {
                let syScale = texAspect / cardAspect
                return SIMD4<Float>(0, 0.5 - 0.5 * syScale, 1, 0.5 + 0.5 * syScale)
            } else {
                let sxScale = cardAspect / texAspect
                return SIMD4<Float>(0.5 - 0.5 * sxScale, 0, 0.5 + 0.5 * sxScale, 1)
            }
        } else {
            let fx = max(0.0, min(1.0, focalX))
            let fy = max(0.0, min(1.0, focalY))
            if texAspect > cardAspect {
                let sx = cardAspect / texAspect
                let u0 = max(0.0, min(1.0 - sx, fx - 0.5 * sx))
                return SIMD4<Float>(u0, 0, u0 + sx, 1)
            } else {
                let syScale = texAspect / cardAspect
                let v0 = max(0.0, min(1.0 - syScale, fy - 0.5 * syScale))
                return SIMD4<Float>(0, v0, 1, v0 + syScale)
            }
        }
    }

    private func appendSingleInstance(
        rect r: TroveCardRectV4,
        screenX rx: Float,
        screenY sy: Float,
        width rw: Float,
        height rh: Float,
        mode: WallLayoutMode,
        gridFitMode: GridFitMode,
        backingScale: CGFloat,
        selected: Set<UInt32>,
        primarySelectedIndex: UInt32? = nil,
        hovered: UInt32?,
        hoverProgress: [UInt32: Float],
        selectProgress: [UInt32: Float],
        nowTime: CFTimeInterval,
        cornerRadius: Float,
        checkerboardMode: CheckerboardMode,
        showTriageBadge: Bool,
        skimProgress: (itemIdx: UInt32, progress: Float)?,
        cardAlpha: Float = 1.0,
        isHeroPass: Bool,
        audit: inout FrameVisualAudit,
        textureForCard: (TroveCardRectV4, Int) -> CardTextureBinding?
    ) -> (anyFading: Bool, isMicro: Bool) {
        var anyFading = false
        let initialRevealDuration = 0.075
        let promoteCrossfadeDuration = 0.145
        let desiredBucket = TextureKey.bucket(forDisplayMaxSide: max(rw, rh), backingScale: backingScale)

        var uvRect = SIMD4<Float>(0, 0, 1, 1)
        var baseAtlasUv = SIMD4<Float>(0, 0, 1, 1)
        var hiAtlasUv = SIMD4<Float>(0, 0, 1, 1)
        var baseKind: Float = 0
        var baseIdx: Float = -1
        var hiKind: Float = 0
        var hiIdx: Float = -1
        var cardRevealAlpha: Float = 1.0
        var promoteT: Float = 1.0
        var baseSRGB = false
        var hiSRGB = false
        var uvRotationQuarterTurns: UInt8 = 0
        var hasHDRTex = (r.media_flags & TroveMediaFlags.hdr) != 0

        let recordAudit = enableVisualAudit
        if recordAudit { audit.totalCards += 1 }

        if (r.has_thumb != 0 || r.media_kind == MediaKind.video.rawValue),
           let binding = textureForCard(r, desiredBucket) {
            let bRef = binding.base
            let hRef = binding.hi
            let hasBase = bRef.kind != .none
            let hasHi = hRef.kind != .none
            uvRotationQuarterTurns = binding.primaryRotationQuarterTurns & 3

            if hasBase {
                baseKind = Float(bRef.kind.rawValue)
                baseAtlasUv = bRef.uvRect
                baseSRGB = (bRef.kind == .l2Bindless) && bRef.isSRGBSource
                if bRef.isHDR { hasHDRTex = true }
                if bRef.kind == .l2Bindless, let t = bRef.texture {
                    baseIdx = Float(registerBindlessTexture(t))
                } else {
                    baseIdx = Float(bRef.texOrSliceIndex)
                }
            }
            if hasHi {
                hiKind = Float(hRef.kind.rawValue)
                hiAtlasUv = hRef.uvRect
                hiSRGB = (hRef.kind == .l2Bindless) && hRef.isSRGBSource
                if hRef.isHDR { hasHDRTex = true }
                if hRef.kind == .l2Bindless, let t = hRef.texture {
                    hiIdx = Float(registerBindlessTexture(t))
                } else {
                    hiIdx = Float(hRef.texOrSliceIndex)
                }
            }

            if hasBase || hasHi {
                var previouslyRendered = false
                if recordAudit {
                    audit.hasTexCards += 1
                    let desiredPhysPx = max(32, Int((max(rw, rh) * Float(max(1.0, backingScale))).rounded()))
                    let activeMaxPx = max(
                        hasHi ? max(hRef.pixelWidth, hRef.pixelHeight) : 0,
                        hasBase ? max(bRef.pixelWidth, bRef.pixelHeight) : 0
                    )
                    audit.steadySharpnessSamples.append(Double(activeMaxPx) / Double(max(1, desiredPhysPx)))
                    let topKind = hasHi ? hRef.kind : bRef.kind
                    switch topKind {
                    case .l0Array: audit.l0HitCards += 1
                    case .l1Array: audit.l1HitCards += 1
                    case .l2Bindless: audit.l2HitCards += 1
                    case .none: break
                    }
                    previouslyRendered = hadTextureByItemIdx.contains(r.item_idx)
                    hadTextureByItemIdx.insert(r.item_idx)
                }

                let firstAt = binding.firstLoadedAt
                if firstAt > 0.0 {
                    let elapsed = nowTime - firstAt
                    if elapsed < initialRevealDuration {
                        cardRevealAlpha = MetalWallHostView.smoothstep01(Float(max(0.0, min(1.0, elapsed / initialRevealDuration))))
                        anyFading = true
                    }
                } else {
                    cardRevealAlpha = 1.0
                }
                if recordAudit && previouslyRendered && cardRevealAlpha < 0.999 && hasBase && hasHi {
                    audit.fadeBackRegressions += 1
                }

                if hasBase && hasHi {
                    if binding.hiLoadedAt > 0.0 {
                        let elapsed = nowTime - binding.hiLoadedAt
                        if elapsed < promoteCrossfadeDuration {
                            promoteT = Float(max(0.0, min(1.0, elapsed / promoteCrossfadeDuration)))
                            anyFading = true
                        } else {
                            promoteT = 1.0
                        }
                    } else {
                        promoteT = 1.0
                    }
                }

                uvRect = computeAspectUvRect(
                    cardWidth: rw, cardHeight: rh,
                    texW: binding.primaryPixelWidth, texH: binding.primaryPixelHeight,
                    mode: mode, gridFitMode: gridFitMode,
                    focalX: r.normalizedFocalX,
                    focalY: r.normalizedFocalY
                )
            } else if recordAudit {
                audit.blankCards += 1
                if hadTextureByItemIdx.contains(r.item_idx) {
                    audit.fadeBackRegressions += 1
                }
            }
        } else if recordAudit && r.has_thumb != 0 {
            audit.blankCards += 1
            if hadTextureByItemIdx.contains(r.item_idx) {
                audit.fadeBackRegressions += 1
            }
        }

        let isSel = selected.contains(r.item_idx)
        let isHov = hovered == r.item_idx
        let hovT = hoverProgress[r.item_idx] ?? (isHov ? 1.0 : 0.0)
        let rawSelT = selectProgress[r.item_idx] ?? (isSel ? 1.0 : 0.0)
        let isPrimarySel = isSel && (selected.count <= 1 || primarySelectedIndex == r.item_idx)
        let signedSelT = (isPrimarySel && rawSelT > 0.005) ? -rawSelT : rawSelT

        var packedFlags: UInt32 = r.is_deleted != 0 ? CardPackedFlags.isDeleted : 0
        if hasHDRTex { packedFlags |= CardPackedFlags.isHDR }
        if (r.media_flags & TroveMediaFlags.animated) != 0 { packedFlags |= CardPackedFlags.isLiveAnimated }
        let hasAlphaFlag = ((r.media_flags & TroveMediaFlags.hasAlpha) != 0) || ((r.flags & 4) != 0)
        if hasAlphaFlag { packedFlags |= CardPackedFlags.hasAlpha }
        if showTriageBadge && r.triage_flag > 0 {
            packedFlags |= (UInt32(r.triage_flag) & 3) << CardPackedFlags.triageShift
        }
        if r.stack_count >= 2 {
            packedFlags |= CardPackedFlags.isStacked
        }
        if baseSRGB { packedFlags |= CardPackedFlags.baseSRGB }
        if hiSRGB { packedFlags |= CardPackedFlags.hiSRGB }
        if cardAlpha < 0.998 {
            let clampedA = min(1.0, max(0.0, cardAlpha))
            let alphaDeficit = UInt32(min(255, max(0, Int(((1.0 - clampedA) * 255.0).rounded()))))
            packedFlags |= (alphaDeficit << CardPackedFlags.alphaDeficitShift)
        }
        if activeTargetPixelFormat == .rgba16Float {
            packedFlags |= CardPackedFlags.edrAllowed
        }
        // v0.9.0 Heterogeneous Card Grammar & Pixel-Art / Compound / Virtual bits (19..29)
        packedFlags |= (UInt32(r.cardGrammar.rawValue) & 7) << CardPackedFlags.cardGrammarShift
        if (r.media_flags & TroveMediaFlags.pixelArt) != 0 {
            packedFlags |= CardPackedFlags.nearestFilter
        }
        if r.isCompound {
            packedFlags |= CardPackedFlags.isCompound
            packedFlags |= (UInt32(r.compoundKind.rawValue) & 15) << CardPackedFlags.compoundKindShift
        }
        if r.isVirtual {
            packedFlags |= CardPackedFlags.isVirtual
        }
        if (r.media_flags & TroveMediaFlags.lut3D) != 0 {
            packedFlags |= CardPackedFlags.isLutLiveCard
        }
        if uvRotationQuarterTurns != 0 {
            packedFlags |= (UInt32(uvRotationQuarterTurns & 3) << CardPackedFlags.uvRotationShift)
        }

        let checkerAlpha: Float
        switch checkerboardMode {
        case .never:
            checkerAlpha = 0.0
        case .always:
            checkerAlpha = 0.35
        case .auto:
            let alphaCapable = hasAlphaFlag && !(mode == .grid && gridFitMode == .fill)
            checkerAlpha = alphaCapable ? 0.32 : 0.0
        }

        let skimVal: Float
        if let sp = skimProgress, sp.itemIdx == r.item_idx {
            skimVal = max(0.01, min(1.0, sp.progress))
        } else {
            skimVal = 0.0
        }

        let minSide = min(rw, rh)
        // Aligned at 42.0 pt with Pass 1 shadow zero-crossing (`smoothstep(42.0, 80.0, minSide)`) and smooth rim fade.
        let isMicro = minSide < 42.0 && !isHeroPass
        let radiusWeight = MetalWallHostView.smoothstep01((minSide - 20.0) / 44.0)
        let effectiveRadius = min(cornerRadius * (0.35 + 0.65 * radiusWeight), minSide * 0.28)

        let inst = CardInstance(
            rect: SIMD4<Float>(rx, sy, rw, rh),
            uvRect: uvRect,
            baseAtlasUv: baseAtlasUv,
            hiAtlasUv: hiAtlasUv,
            tintAndFade: SIMD4<Float>(
                Self.srgbLut[Int(r.r)],
                Self.srgbLut[Int(r.g)],
                Self.srgbLut[Int(r.b)],
                cardRevealAlpha
            ),
            cornerRadius: effectiveRadius,
            packedFlags: packedFlags,
            hoverT: hovT,
            selectT: signedSelT,
            texIndices: SIMD4<Float>(baseKind, baseIdx, hiKind, hiIdx),
            extra: SIMD4<Float>(
                promoteT,
                1.0 + 0.35 * hovT + 0.22 * rawSelT,
                isMicro ? 0.0 : checkerAlpha,
                isMicro ? 0.0 : skimVal
            )
        )

        if isMicro {
            scratchMicroInstances.append(inst)
        } else {
            scratchHeroInstances.append(inst)
        }
        return (anyFading, isMicro)
    }

    struct LayerSliceGroup {
        let microRange: Range<Int>
        let heroRange: Range<Int>
        let alpha: Float
    }

    private func appendLayerInstances(
        layout: TroveLayoutHandle,
        viewportHeight vh: Float,
        scale: Float,
        anchorScreen: SIMD2<Float>,
        anchorContent: SIMD2<Float>,
        anchorContentY64 overrideAnchorContentY64: Double? = nil,
        extraOffsetX: Float,
        excludedItemIdx: UInt32?,
        mode: WallLayoutMode,
        gridFitMode: GridFitMode,
        backingScale: CGFloat,
        selected: Set<UInt32>,
        primarySelectedIndex: UInt32? = nil,
        hovered: UInt32?,
        hoverProgress: [UInt32: Float],
        selectProgress: [UInt32: Float],
        nowTime: CFTimeInterval,
        cornerRadius: Float,
        checkerboardMode: CheckerboardMode,
        showTriageBadge: Bool,
        rectOverrides: [UInt32: SIMD4<Float>]?,
        screenRectOverrides: [UInt32: SIMD4<Float>]? = nil,
        cardAlphaOverrides: [UInt32: Float]? = nil,
        focalTopItemIdx: UInt32? = nil,
        skimProgress: (itemIdx: UInt32, progress: Float)?,
        audit: inout FrameVisualAudit,
        textureForCard: (TroveCardRectV4, Int) -> CardTextureBinding?
    ) -> (microRange: Range<Int>, heroRange: Range<Int>, anyFading: Bool) {
        let startMicro = scratchMicroInstances.count
        let startHero = scratchHeroInstances.count
        let safeScale64 = Double(max(0.20, scale))
        let hasContentOverrides = (rectOverrides != nil)
        let hasScreenOverrides = (screenRectOverrides != nil)
        let hasAnyOverrides = hasContentOverrides || hasScreenOverrides
        let yMargin64: Double = hasAnyOverrides ? 340.0 : 140.0
        // True 64-bit camera-relative projection (`Float(rect.y - scrollY64)`) — zero Float32 16.77M cliff at 500k!
        let anchorContentY64 = overrideAnchorContentY64 ?? Double(anchorContent.y)
        let anchorScreenY64 = Double(anchorScreen.y)
        let scale64 = Double(scale)
        let minContentY64 = anchorContentY64 + (-yMargin64 - anchorScreenY64) / safeScale64
        let maxContentY64 = anchorContentY64 + (Double(vh) + yMargin64 - anchorScreenY64) / safeScale64
        var anyFading = false
        if hasAnyOverrides {
            scratchEmittedOverrideItems.removeAll(keepingCapacity: true)
        }

        // Defer focal anchor card to emit LAST in this layer so it remains visually prominent while morphing across columns.
        var deferredFocal: (rect: TroveCardRectV4, rx: Float, sy: Float, rw: Float, rh: Float, alpha: Float)? = nil

        layout.forEachVisibleRectV4(minY: minContentY64, maxY: maxContentY64) { _, r in
            if excludedItemIdx == r.item_idx { return }
            if hasAnyOverrides {
                scratchEmittedOverrideItems.insert(r.item_idx)
            }
            let rx: Float
            let sy: Float
            let rw: Float
            let rh: Float
            if let sr = screenRectOverrides?[r.item_idx] {
                rx = sr.x
                sy = sr.y
                rw = sr.z
                rh = sr.w
            } else {
                let overrideRect = rectOverrides?[r.item_idx]
                let baseX = overrideRect?.x ?? r.x
                let baseY64 = overrideRect.map { Double($0.y) } ?? r.y
                let baseW = overrideRect?.z ?? r.w
                let baseH = overrideRect?.w ?? r.h
                rx = extraOffsetX + anchorScreen.x + (baseX - anchorContent.x) * scale
                sy = Float(anchorScreenY64 + (baseY64 - anchorContentY64) * scale64)
                rw = baseW * scale
                rh = baseH * scale
            }
            if hasAnyOverrides && (sy + rh < -140.0 || sy > vh + 140.0) {
                return
            }
            let cAlpha = cardAlphaOverrides?[r.item_idx] ?? 1.0
            if let focalIdx = focalTopItemIdx, r.item_idx == focalIdx {
                deferredFocal = (r, rx, sy, rw, rh, cAlpha)
                return
            }

            let res = appendSingleInstance(
                rect: r,
                screenX: rx,
                screenY: sy,
                width: rw,
                height: rh,
                mode: mode,
                gridFitMode: gridFitMode,
                backingScale: backingScale,
                selected: selected,
                primarySelectedIndex: primarySelectedIndex,
                hovered: hovered,
                hoverProgress: hoverProgress,
                selectProgress: selectProgress,
                nowTime: nowTime,
                cornerRadius: cornerRadius,
                checkerboardMode: checkerboardMode,
                showTriageBadge: showTriageBadge,
                skimProgress: skimProgress,
                cardAlpha: cAlpha,
                isHeroPass: false,
                audit: &audit,
                textureForCard: textureForCard
            )
            if res.anyFading { anyFading = true }
        }

        if let sOverrides = screenRectOverrides {
            for (itemIdx, sr) in sOverrides where !scratchEmittedOverrideItems.contains(itemIdx) {
                if excludedItemIdx == itemIdx { continue }
                let rx = sr.x
                let sy = sr.y
                let rw = sr.z
                let rh = sr.w
                if sy + rh < -140.0 || sy > vh + 140.0 { continue }
                guard let r = layout.rectV4(for: itemIdx) else { continue }
                let cAlpha = cardAlphaOverrides?[itemIdx] ?? 1.0
                if let focalIdx = focalTopItemIdx, itemIdx == focalIdx {
                    deferredFocal = (r, rx, sy, rw, rh, cAlpha)
                    continue
                }
                let res = appendSingleInstance(
                    rect: r,
                    screenX: rx,
                    screenY: sy,
                    width: rw,
                    height: rh,
                    mode: mode,
                    gridFitMode: gridFitMode,
                    backingScale: backingScale,
                    selected: selected,
                    primarySelectedIndex: primarySelectedIndex,
                    hovered: hovered,
                    hoverProgress: hoverProgress,
                    selectProgress: selectProgress,
                    nowTime: nowTime,
                    cornerRadius: cornerRadius,
                    checkerboardMode: checkerboardMode,
                    showTriageBadge: showTriageBadge,
                    skimProgress: skimProgress,
                    cardAlpha: cAlpha,
                    isHeroPass: false,
                    audit: &audit,
                    textureForCard: textureForCard
                )
                if res.anyFading { anyFading = true }
            }
        } else if let overrides = rectOverrides {
            for (itemIdx, ov) in overrides where !scratchEmittedOverrideItems.contains(itemIdx) {
                if excludedItemIdx == itemIdx { continue }
                let rx = extraOffsetX + anchorScreen.x + (ov.x - anchorContent.x) * scale
                let sy = Float(anchorScreenY64 + (Double(ov.y) - anchorContentY64) * scale64)
                let rw = ov.z * scale
                let rh = ov.w * scale
                if sy + rh < -140.0 || sy > vh + 140.0 { continue }
                guard let r = layout.rectV4(for: itemIdx) else { continue }
                let cAlpha = cardAlphaOverrides?[itemIdx] ?? 1.0
                let res = appendSingleInstance(
                    rect: r,
                    screenX: rx,
                    screenY: sy,
                    width: rw,
                    height: rh,
                    mode: mode,
                    gridFitMode: gridFitMode,
                    backingScale: backingScale,
                    selected: selected,
                    primarySelectedIndex: primarySelectedIndex,
                    hovered: hovered,
                    hoverProgress: hoverProgress,
                    selectProgress: selectProgress,
                    nowTime: nowTime,
                    cornerRadius: cornerRadius,
                    checkerboardMode: checkerboardMode,
                    showTriageBadge: showTriageBadge,
                    skimProgress: skimProgress,
                    cardAlpha: cAlpha,
                    isHeroPass: false,
                    audit: &audit,
                    textureForCard: textureForCard
                )
                if res.anyFading { anyFading = true }
            }
        }

        if let f = deferredFocal {
            let res = appendSingleInstance(
                rect: f.rect,
                screenX: f.rx,
                screenY: f.sy,
                width: f.rw,
                height: f.rh,
                mode: mode,
                gridFitMode: gridFitMode,
                backingScale: backingScale,
                selected: selected,
                primarySelectedIndex: primarySelectedIndex,
                hovered: hovered,
                hoverProgress: hoverProgress,
                selectProgress: selectProgress,
                nowTime: nowTime,
                cornerRadius: cornerRadius,
                checkerboardMode: checkerboardMode,
                showTriageBadge: showTriageBadge,
                skimProgress: skimProgress,
                cardAlpha: f.alpha,
                isHeroPass: false,
                audit: &audit,
                textureForCard: textureForCard
            )
            if res.anyFading { anyFading = true }
        }
        return (startMicro..<scratchMicroInstances.count, startHero..<scratchHeroInstances.count, anyFading)
    }

    enum PreparedSliceKind {
        case microOpaque
        case microBlend
        case hero
    }

    struct PreparedSliceDrawOp {
        let kind: PreparedSliceKind
        let range: Range<Int>
        let alpha: Float
    }

    struct PreparedTwoLayerZoomDraw {
        let bottomOps: [PreparedSliceDrawOp]
        let topOps: [PreparedSliceDrawOp]
        let instBuf: MTLBuffer?
        let resBuf: MTLBuffer?
        let anyFading: Bool
    }

    func ensureZoomCompositeTexture(width: Int, height: Int, pixelFormat: MTLPixelFormat) -> MTLTexture? {
        guard width >= 1 && height >= 1 else { return nil }
        if let cur = zoomCompositeTexture,
           cur.width == width,
           cur.height == height,
           cur.pixelFormat == pixelFormat
        {
            return cur
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        let created = device.makeTexture(descriptor: desc)
        zoomCompositeTexture = created
        return created
    }

    func releaseZoomCompositeTexture() {
        zoomCompositeTexture = nil
    }

    func makeZoomOffscreenRenderPass(texture: MTLTexture, isDark: Bool) -> MTLRenderPassDescriptor {
        reusableZoomOffscreenPass.colorAttachments[0].texture = texture
        reusableZoomOffscreenPass.colorAttachments[0].clearColor = Self.linearClearColor(isDark: isDark)
        return reusableZoomOffscreenPass
    }

    func clearZoomOffscreenRenderPassAttachment() {
        reusableZoomOffscreenPass.colorAttachments[0].texture = nil
    }

    @inline(__always)
    private static func isOpaqueMicro(_ instance: CardInstance) -> Bool {
        instance.cornerRadius <= 1.0 && abs(instance.selectT) <= 0.01
            && ((instance.packedFlags >> CardPackedFlags.alphaDeficitShift) & 255) == 0
    }

    private func prepareAndUploadSlices(
        slices: [LayerSliceGroup],
        bundle: PipelineBundle
    ) -> (opsBySlice: [[PreparedSliceDrawOp]], instBuf: MTLBuffer?, resBuf: MTLBuffer?) {
        scratchCombinedInstances.removeAll(keepingCapacity: true)
        var opsBySlice: [[PreparedSliceDrawOp]] = []
        opsBySlice.reserveCapacity(slices.count)

        for slice in slices {
            var ops: [PreparedSliceDrawOp] = []
            if slice.alpha > 0.002 {
                if !slice.microRange.isEmpty {
                    let micro = scratchMicroInstances[slice.microRange]
                    let start = scratchCombinedInstances.count
                    if slice.alpha >= 0.998 && bundle.microOpaquePipeline != nil {
                        for inst in micro where Self.isOpaqueMicro(inst) {
                            scratchCombinedInstances.append(inst)
                        }
                    }
                    let blendStart = scratchCombinedInstances.count
                    let opaqueCount = blendStart - start
                    if opaqueCount > 0 {
                        ops.append(PreparedSliceDrawOp(kind: .microOpaque, range: start..<blendStart, alpha: slice.alpha))
                    }
                    if opaqueCount < micro.count {
                        if opaqueCount == 0 {
                            scratchCombinedInstances.append(contentsOf: micro)
                        } else {
                            for inst in micro where !Self.isOpaqueMicro(inst) {
                                scratchCombinedInstances.append(inst)
                            }
                        }
                        ops.append(PreparedSliceDrawOp(kind: .microBlend, range: blendStart..<scratchCombinedInstances.count, alpha: slice.alpha))
                    }
                }
                if !slice.heroRange.isEmpty {
                    let start = scratchCombinedInstances.count
                    if slices.count == 1, slice.microRange.isEmpty, slice.heroRange == scratchHeroInstances.indices {
                        // The whole layer is already in draw order, including for the CPU fallback.
                        swap(&scratchHeroInstances, &scratchCombinedInstances)
                    } else {
                        scratchCombinedInstances.append(contentsOf: scratchHeroInstances[slice.heroRange])
                    }
                    ops.append(PreparedSliceDrawOp(kind: .hero, range: start..<scratchCombinedInstances.count, alpha: slice.alpha))
                }
            }
            opsBySlice.append(ops)
        }

        let totalCount = scratchCombinedInstances.count
        guard totalCount > 0 else {
            return (opsBySlice, nil, nil)
        }

        let bufIdx = activeRingSlot
        let neededInstBytes = scratchCombinedInstances.count * MemoryLayout<CardInstance>.stride
        let neededResBytes = scratchResourceIDs.count * MemoryLayout<MTLResourceID>.stride
        if bundle.instancedPipeline != nil, bundle.microTilePipeline != nil {
            let neededSlots = max(totalCount, supportsBindless ? scratchResourceIDs.count : 0)
            if neededSlots > ringCapacity {
                var nextCap = ringCapacity
                while nextCap < neededSlots { nextCap *= 2 }
                allocateRingBuffers(capacity: nextCap)
            }
        }

        var uploadedInst: MTLBuffer? = nil
        var uploadedRes: MTLBuffer? = nil
        if bundle.instancedPipeline != nil,
           bundle.microTilePipeline != nil,
           bufIdx < instanceBuffers.count,
           instanceBuffers[bufIdx].length >= neededInstBytes
        {
            let ib = instanceBuffers[bufIdx]
            _ = scratchCombinedInstances.withUnsafeBytes { raw in
                memcpy(ib.contents(), raw.baseAddress!, raw.count)
            }
            uploadedInst = ib
            if supportsBindless,
               bufIdx < resourceIDBuffers.count,
               resourceIDBuffers[bufIdx].length >= neededResBytes
            {
                let rb = resourceIDBuffers[bufIdx]
                if !scratchResourceIDs.isEmpty {
                    _ = scratchResourceIDs.withUnsafeBytes { raw in
                        memcpy(rb.contents(), raw.baseAddress!, raw.count)
                    }
                }
                uploadedRes = rb
            }
        }
        return (opsBySlice, uploadedInst, uploadedRes)
    }

    func drawPreparedSliceOps(
        encoder: MTLRenderCommandEncoder,
        viewportSize: CGSize,
        backingScale: CGFloat,
        isDark: Bool,
        accentLinear accentVec: SIMD4<Float>,
        l0ArrayTexture: MTLTexture?,
        l1ArrayTexture: MTLTexture?,
        drawOps: [PreparedSliceDrawOp],
        instBuf: MTLBuffer?,
        resBuf: MTLBuffer?,
        marqueeViewportRect: CGRect?,
        isMultiSelect: Bool = false
    ) {
        let vw = Float(max(viewportSize.width, 1.0))
        let vh = Float(max(viewportSize.height, 1.0))
        let scale = Float(max(1.0, backingScale))
        let bundle = activeBundle
        let isEDR = (bundle.pixelFormat == .rgba16Float)
        let selFlags: UInt32 = (isWindowActive ? 1 : 0)
            | (isHighContrast ? 2 : 0)
            | (isMultiSelect ? 4 : 0)
        let hdrVec = SIMD4<Float>(
            max(1.0, activeEDRHeadroom),
            isEDR ? 1.0 : 0.0,
            enableHoverLift ? 1.0 : 0.0,
            Float(selFlags)
        )

        let l0Tex = l0ArrayTexture ?? fallbackArrayTexture
        let l1Tex = l1ArrayTexture ?? fallbackArrayTexture
        let hasOps = drawOps.contains { !$0.range.isEmpty }

        if hasOps {
            if let heroPSO = bundle.instancedPipeline,
               let microPSO = bundle.microTilePipeline,
               supportsBindless,
               let instBuf,
               let resBuf
            {
                if !scratchTextures.isEmpty {
                    encoder.useResources(scratchTextures, usage: .read, stages: .fragment)
                }

                encoder.setFragmentTexture(l0Tex, index: 0)
                encoder.setFragmentTexture(l1Tex, index: 1)
                encoder.setFragmentSamplerState(sampler, index: 0)
                encoder.setFragmentSamplerState(l0Sampler, index: 1)
                encoder.setFragmentSamplerState(l1Sampler, index: 2)
                encoder.setFragmentSamplerState(nearestSampler, index: 3)
                encoder.setFragmentBuffer(resBuf, offset: 0, index: 1)

                for op in drawOps where !op.range.isEmpty {
                    var frameUniforms = FrameUniforms(
                        viewportAndScale: SIMD4<Float>(vw, vh, 1.0 / scale, 14.0),
                        accentLinear: accentVec,
                        themeParams: SIMD4<Float>(
                            isDark ? 1.0 : 0.0,
                            isDark ? 0.35 : 0.30,
                            isDark ? 0.30 : 0.10,
                            op.alpha
                        ),
                        hdrParams: hdrVec
                    )
                    let byteOffset = op.range.lowerBound * MemoryLayout<CardInstance>.stride
                    encoder.setVertexBuffer(instBuf, offset: byteOffset, index: 0)
                    encoder.setVertexBytes(&frameUniforms, length: MemoryLayout<FrameUniforms>.stride, index: 2)
                    encoder.setFragmentBytes(&frameUniforms, length: MemoryLayout<FrameUniforms>.stride, index: 2)

                    switch op.kind {
                    case .hero:
                        // Pass 1: Separated lightweight analytic shadow (zero texture sampling!)
                        if let shadowPSO = bundle.shadowPipeline {
                            encoder.setRenderPipelineState(shadowPSO)
                            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: op.range.count)
                        }
                        // Pass 2: Tight squircle hero cards (early-SDF reject before any texture sampling!)
                        encoder.setRenderPipelineState(heroPSO)
                        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: op.range.count)

                    case .microOpaque:
                        if let opaquePSO = bundle.microOpaquePipeline {
                            encoder.setRenderPipelineState(opaquePSO)
                            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: op.range.count)
                        } else {
                            encoder.setRenderPipelineState(microPSO)
                            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: op.range.count)
                        }

                    case .microBlend:
                        encoder.setRenderPipelineState(microPSO)
                        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: op.range.count)
                    }
                }
            } else if let heroPSO = bundle.instancedPipeline,
                      let microPSO = bundle.microTilePipeline,
                      let instBuf
            {
                // Tier 1 non-bindless hybrid path (Intel UHD/Iris iGPUs & TROVE_GPU_SIMULATE_NON_APPLE=1)
                encoder.setFragmentTexture(l0Tex, index: 0)
                encoder.setFragmentTexture(l1Tex, index: 1)
                encoder.setFragmentSamplerState(sampler, index: 0)
                encoder.setFragmentSamplerState(l0Sampler, index: 1)
                encoder.setFragmentSamplerState(l1Sampler, index: 2)
                encoder.setFragmentSamplerState(nearestSampler, index: 3)

                for op in drawOps where !op.range.isEmpty {
                    var frameUniforms = FrameUniforms(
                        viewportAndScale: SIMD4<Float>(vw, vh, 1.0 / scale, 14.0),
                        accentLinear: accentVec,
                        themeParams: SIMD4<Float>(
                            isDark ? 1.0 : 0.0,
                            isDark ? 0.35 : 0.30,
                            isDark ? 0.30 : 0.10,
                            op.alpha
                        ),
                        hdrParams: hdrVec
                    )
                    encoder.setVertexBytes(&frameUniforms, length: MemoryLayout<FrameUniforms>.stride, index: 2)
                    encoder.setFragmentBytes(&frameUniforms, length: MemoryLayout<FrameUniforms>.stride, index: 2)

                    if op.kind == .hero, let shadowPSO = bundle.shadowPipeline {
                        encoder.setVertexBuffer(instBuf, offset: 0, index: 0)
                        encoder.setRenderPipelineState(shadowPSO)
                        encoder.drawPrimitives(
                            type: .triangleStrip,
                            vertexStart: 0,
                            vertexCount: 4,
                            instanceCount: op.range.count,
                            baseInstance: op.range.lowerBound
                        )
                    }

                    let atlasPSO: MTLRenderPipelineState = {
                        switch op.kind {
                        case .hero: return heroPSO
                        case .microOpaque: return bundle.microOpaquePipeline ?? microPSO
                        case .microBlend: return microPSO
                        }
                    }()

                    var cursor = op.range.lowerBound
                    let endIdx = op.range.upperBound
                    var boundSinglePSO = false
                    var boundAtlasPSO = false

                    while cursor < endIdx {
                        let inst = scratchCombinedInstances[cursor]
                        let baseIsL2 = Int(inst.texIndices.x) == 3
                        let hiIsL2 = Int(inst.texIndices.z) == 3
                        if !baseIsL2 && !hiIsL2 {
                            let runStart = cursor
                            cursor += 1
                            while cursor < endIdx {
                                let nextInst = scratchCombinedInstances[cursor]
                                if Int(nextInst.texIndices.x) == 3 || Int(nextInst.texIndices.z) == 3 {
                                    break
                                }
                                cursor += 1
                            }
                            if !boundAtlasPSO {
                                encoder.setVertexBuffer(instBuf, offset: 0, index: 0)
                                encoder.setRenderPipelineState(atlasPSO)
                                boundAtlasPSO = true
                                boundSinglePSO = false
                            }
                            encoder.drawPrimitives(
                                type: .triangleStrip,
                                vertexStart: 0,
                                vertexCount: 4,
                                instanceCount: cursor - runStart,
                                baseInstance: runStart
                            )
                        } else {
                            if !boundSinglePSO {
                                encoder.setRenderPipelineState(bundle.singlePipeline)
                                boundSinglePSO = true
                                boundAtlasPSO = false
                            }
                            var singleInst = inst
                            let bIdx = Int(singleInst.texIndices.y.rounded())
                            let hIdx = Int(singleInst.texIndices.w.rounded())
                            let bTex = (baseIsL2 && bIdx >= 0 && bIdx < scratchTextures.count) ? scratchTextures[bIdx] : fallbackTexture
                            let hTex = (hiIsL2 && hIdx >= 0 && hIdx < scratchTextures.count) ? scratchTextures[hIdx] : fallbackTexture
                            encoder.setVertexBytes(&singleInst, length: MemoryLayout<CardInstance>.stride, index: 0)
                            encoder.setFragmentTexture(bTex, index: 2)
                            encoder.setFragmentTexture(hTex, index: 3)
                            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                            cursor += 1
                        }
                    }
                }
            } else {
                encoder.setRenderPipelineState(bundle.singlePipeline)
                encoder.setFragmentTexture(l0Tex, index: 0)
                encoder.setFragmentTexture(l1Tex, index: 1)
                encoder.setFragmentSamplerState(sampler, index: 0)
                encoder.setFragmentSamplerState(l0Sampler, index: 1)
                encoder.setFragmentSamplerState(l1Sampler, index: 2)
                encoder.setFragmentSamplerState(nearestSampler, index: 3)

                for op in drawOps where !op.range.isEmpty {
                    var frameUniforms = FrameUniforms(
                        viewportAndScale: SIMD4<Float>(vw, vh, 1.0 / scale, 14.0),
                        accentLinear: accentVec,
                        themeParams: SIMD4<Float>(
                            isDark ? 1.0 : 0.0,
                            isDark ? 0.35 : 0.30,
                            isDark ? 0.30 : 0.10,
                            op.alpha
                        ),
                        hdrParams: hdrVec
                    )
                    encoder.setVertexBytes(&frameUniforms, length: MemoryLayout<FrameUniforms>.stride, index: 2)
                    encoder.setFragmentBytes(&frameUniforms, length: MemoryLayout<FrameUniforms>.stride, index: 2)
                    for i in op.range {
                        var inst = scratchCombinedInstances[i]
                        let bIdx = Int(inst.texIndices.y.rounded())
                        let hIdx = Int(inst.texIndices.w.rounded())
                        let bTex = (Int(inst.texIndices.x) == 3 && bIdx >= 0 && bIdx < scratchTextures.count) ? scratchTextures[bIdx] : fallbackTexture
                        let hTex = (Int(inst.texIndices.z) == 3 && hIdx >= 0 && hIdx < scratchTextures.count) ? scratchTextures[hIdx] : fallbackTexture
                        encoder.setVertexBytes(&inst, length: MemoryLayout<CardInstance>.stride, index: 0)
                        encoder.setFragmentTexture(bTex, index: 2)
                        encoder.setFragmentTexture(hTex, index: 3)
                        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                    }
                }
            }
        }

        if let marq = marqueeViewportRect, marq.width > 1.0, marq.height > 1.0 {
            let marqTint: SIMD4<Float> = isDark
                ? SIMD4<Float>(
                    0.888 * 0.82 + accentVec.x * 0.18,
                    0.888 * 0.82 + accentVec.y * 0.18,
                    0.930 * 0.82 + accentVec.z * 0.18,
                    1.0
                )
                : SIMD4<Float>(
                    0.0123 * 0.82 + accentVec.x * 0.18,
                    0.0123 * 0.82 + accentVec.y * 0.18,
                    0.0137 * 0.82 + accentVec.z * 0.18,
                    0.0
                )
            var mu = MarqueeUniforms(
                rect: SIMD4<Float>(Float(marq.origin.x), Float(marq.origin.y), Float(marq.width), Float(marq.height)),
                viewport: SIMD4<Float>(vw, vh, 5.0, 1.0 / scale),
                accentLinear: marqTint
            )
            encoder.setRenderPipelineState(bundle.marqueePipeline)
            encoder.setVertexBytes(&mu, length: MemoryLayout<MarqueeUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
    }

    func uploadAndDrawSlices(
        encoder: MTLRenderCommandEncoder,
        viewportSize: CGSize,
        backingScale: CGFloat,
        isDark: Bool,
        accentLinear accentVec: SIMD4<Float>,
        l0ArrayTexture: MTLTexture?,
        l1ArrayTexture: MTLTexture?,
        slices: [LayerSliceGroup],
        marqueeViewportRect: CGRect?,
        isMultiSelect: Bool = false
    ) {
        let prepared = prepareAndUploadSlices(slices: slices, bundle: activeBundle)
        var allOps: [PreparedSliceDrawOp]
        if prepared.opsBySlice.count == 1 {
            allOps = prepared.opsBySlice[0]
        } else {
            allOps = []
            allOps.reserveCapacity(slices.count * 3)
            for sliceOps in prepared.opsBySlice {
                allOps.append(contentsOf: sliceOps)
            }
        }
        drawPreparedSliceOps(
            encoder: encoder,
            viewportSize: viewportSize,
            backingScale: backingScale,
            isDark: isDark,
            accentLinear: accentVec,
            l0ArrayTexture: l0ArrayTexture,
            l1ArrayTexture: l1ArrayTexture,
            drawOps: allOps,
            instBuf: prepared.instBuf,
            resBuf: prepared.resBuf,
            marqueeViewportRect: marqueeViewportRect,
            isMultiSelect: isMultiSelect
        )
    }

    /// Collects and uploads BOTH bottom (`Wall_old`) and top (`Wall_new`) zoom layers in ONE ring-buffer
    /// upload so they can be rendered independently into separate render passes (offscreen + main) with
    /// zero buffer hazard, then linearly blended via `encodeZoomCompositeBlendPass`.
    func prepareZoomTwoLayerComposite(
        viewportSize: CGSize,
        backingScale: CGFloat,
        layerA: ZoomLayerPassSpec,
        layerB: ZoomLayerPassSpec,
        mode: WallLayoutMode,
        gridFitMode: GridFitMode,
        selected: Set<UInt32>,
        primarySelectedIndex: UInt32? = nil,
        hovered: UInt32?,
        hoverProgress: [UInt32: Float] = [:],
        selectProgress: [UInt32: Float] = [:],
        nowTime: CFTimeInterval,
        cornerRadius: Float = 10.0,
        checkerboardMode: CheckerboardMode = .auto,
        showTriageBadge: Bool = true,
        textureForLayerA: (TroveCardRectV4, Int) -> CardTextureBinding?,
        textureForLayerB: (TroveCardRectV4, Int) -> CardTextureBinding?
    ) -> PreparedTwoLayerZoomDraw {
        let vh = Float(max(viewportSize.height, 1.0))
        scratchHeroInstances.removeAll(keepingCapacity: true)
        scratchMicroInstances.removeAll(keepingCapacity: true)
        scratchTextures.removeAll(keepingCapacity: true)
        scratchResourceIDs.removeAll(keepingCapacity: true)
        scratchTextureMap.removeAll(keepingCapacity: true)

        var audit = FrameVisualAudit()
        let resA = appendLayerInstances(
            layout: layerA.layout,
            viewportHeight: vh,
            scale: layerA.scale,
            anchorScreen: layerA.anchorScreen,
            anchorContent: layerA.anchorContent,
            anchorContentY64: layerA.anchorContentY64,
            extraOffsetX: layerA.extraOffsetX,
            excludedItemIdx: layerA.excludedItemIdx,
            mode: mode,
            gridFitMode: gridFitMode,
            backingScale: backingScale,
            selected: selected,
            primarySelectedIndex: primarySelectedIndex,
            hovered: hovered,
            hoverProgress: hoverProgress,
            selectProgress: selectProgress,
            nowTime: nowTime,
            cornerRadius: cornerRadius,
            checkerboardMode: checkerboardMode,
            showTriageBadge: showTriageBadge,
            rectOverrides: nil,
            screenRectOverrides: layerA.screenRectOverrides,
            cardAlphaOverrides: layerA.cardAlphaOverrides,
            focalTopItemIdx: layerA.focalTopItemIdx,
            skimProgress: nil,
            audit: &audit,
            textureForCard: textureForLayerA
        )
        let resB = appendLayerInstances(
            layout: layerB.layout,
            viewportHeight: vh,
            scale: layerB.scale,
            anchorScreen: layerB.anchorScreen,
            anchorContent: layerB.anchorContent,
            anchorContentY64: layerB.anchorContentY64,
            extraOffsetX: layerB.extraOffsetX,
            excludedItemIdx: layerB.excludedItemIdx,
            mode: mode,
            gridFitMode: gridFitMode,
            backingScale: backingScale,
            selected: selected,
            primarySelectedIndex: primarySelectedIndex,
            hovered: hovered,
            hoverProgress: hoverProgress,
            selectProgress: selectProgress,
            nowTime: nowTime,
            cornerRadius: cornerRadius,
            checkerboardMode: checkerboardMode,
            showTriageBadge: showTriageBadge,
            rectOverrides: nil,
            screenRectOverrides: layerB.screenRectOverrides,
            cardAlphaOverrides: layerB.cardAlphaOverrides,
            focalTopItemIdx: layerB.focalTopItemIdx,
            skimProgress: nil,
            audit: &audit,
            textureForCard: textureForLayerB
        )
        if enableVisualAudit { lastFrameAudit = audit }

        let slices = [
            LayerSliceGroup(microRange: resA.microRange, heroRange: resA.heroRange, alpha: 1.0),
            LayerSliceGroup(microRange: resB.microRange, heroRange: resB.heroRange, alpha: 1.0),
        ]
        let uploaded = prepareAndUploadSlices(slices: slices, bundle: activeBundle)
        return PreparedTwoLayerZoomDraw(
            bottomOps: uploaded.opsBySlice.first ?? [],
            topOps: uploaded.opsBySlice.count > 1 ? uploaded.opsBySlice[1] : [],
            instBuf: uploaded.instBuf,
            resBuf: uploaded.resBuf,
            anyFading: resA.anyFading || resB.anyFading
        )
    }

    /// Blends an offscreen opaque `Wall_new` texture onto the main drawable (`Wall_old`) with exact
    /// linear interpolation `(1 - alpha) * Wall_old + alpha * Wall_new` (0% shadow bleed, 0% gutter residue).
    func encodeZoomCompositeBlendPass(
        encoder: MTLRenderCommandEncoder,
        sourceTexture: MTLTexture,
        blendAlpha: Float
    ) {
        var alpha = max(0.0, min(1.0, blendAlpha))
        guard alpha > 0.001 else { return }
        encoder.setRenderPipelineState(activeBundle.zoomCompositePipeline)
        encoder.setFragmentTexture(sourceTexture, index: 0)
        encoder.setFragmentSamplerState(nearestSampler, index: 0)
        encoder.setFragmentBytes(&alpha, length: MemoryLayout<Float>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    // MARK: - Main & Zoom Encode APIs

    @discardableResult
    func encodeZoomCrossfadePass(
        encoder: MTLRenderCommandEncoder,
        viewportSize: CGSize,
        backingScale: CGFloat,
        layerA: ZoomLayerPassSpec,
        layerB: ZoomLayerPassSpec?,
        focalCard: ZoomFocalCardSpec?,
        mode: WallLayoutMode,
        gridFitMode: GridFitMode,
        isDark: Bool,
        accentColor: NSColor = .controlAccentColor,
        accentLinear: SIMD4<Float>? = nil,
        selected: Set<UInt32>,
        primarySelectedIndex: UInt32? = nil,
        hovered: UInt32?,
        hoverProgress: [UInt32: Float] = [:],
        selectProgress: [UInt32: Float] = [:],
        marqueeViewportRect: CGRect?,
        nowTime: CFTimeInterval,
        cornerRadius: Float = 10.0,
        checkerboardMode: CheckerboardMode = .auto,
        showTriageBadge: Bool = true,
        skimProgress: (itemIdx: UInt32, progress: Float)? = nil,
        l0ArrayTexture: MTLTexture? = nil,
        l1ArrayTexture: MTLTexture? = nil,
        textureForCard: (TroveCardRectV4, Int) -> CardTextureBinding?
    ) -> Bool {
        encodeZoomCrossfadePass(
            encoder: encoder,
            viewportSize: viewportSize,
            backingScale: backingScale,
            layerA: layerA,
            layerB: layerB,
            focalCard: focalCard,
            mode: mode,
            gridFitMode: gridFitMode,
            isDark: isDark,
            accentColor: accentColor,
            accentLinear: accentLinear,
            selected: selected,
            primarySelectedIndex: primarySelectedIndex,
            hovered: hovered,
            hoverProgress: hoverProgress,
            selectProgress: selectProgress,
            marqueeViewportRect: marqueeViewportRect,
            nowTime: nowTime,
            cornerRadius: cornerRadius,
            checkerboardMode: checkerboardMode,
            showTriageBadge: showTriageBadge,
            skimProgress: skimProgress,
            l0ArrayTexture: l0ArrayTexture,
            l1ArrayTexture: l1ArrayTexture,
            textureForLayerA: textureForCard,
            textureForLayerB: textureForCard
        )
    }

    @discardableResult
    func encodeZoomCrossfadePass(
        encoder: MTLRenderCommandEncoder,
        viewportSize: CGSize,
        backingScale: CGFloat,
        layerA: ZoomLayerPassSpec,
        layerB: ZoomLayerPassSpec?,
        focalCard: ZoomFocalCardSpec?,
        mode: WallLayoutMode,
        gridFitMode: GridFitMode,
        isDark: Bool,
        accentColor: NSColor = .controlAccentColor,
        accentLinear: SIMD4<Float>? = nil,
        selected: Set<UInt32>,
        primarySelectedIndex: UInt32? = nil,
        hovered: UInt32?,
        hoverProgress: [UInt32: Float] = [:],
        selectProgress: [UInt32: Float] = [:],
        marqueeViewportRect: CGRect?,
        nowTime: CFTimeInterval,
        cornerRadius: Float = 10.0,
        checkerboardMode: CheckerboardMode = .auto,
        showTriageBadge: Bool = true,
        skimProgress: (itemIdx: UInt32, progress: Float)? = nil,
        l0ArrayTexture: MTLTexture? = nil,
        l1ArrayTexture: MTLTexture? = nil,
        textureForLayerA: (TroveCardRectV4, Int) -> CardTextureBinding?,
        textureForLayerB: (TroveCardRectV4, Int) -> CardTextureBinding?
    ) -> Bool {
        let vh = Float(max(viewportSize.height, 1.0))

        scratchHeroInstances.removeAll(keepingCapacity: true)
        scratchMicroInstances.removeAll(keepingCapacity: true)
        scratchTextures.removeAll(keepingCapacity: true)
        scratchResourceIDs.removeAll(keepingCapacity: true)
        scratchTextureMap.removeAll(keepingCapacity: true)

        var audit = FrameVisualAudit()
        var anyFading = false
        var slices: [LayerSliceGroup] = []

        if layerA.alpha > 0.002 {
            let resA = appendLayerInstances(
                layout: layerA.layout,
                viewportHeight: vh,
                scale: layerA.scale,
                anchorScreen: layerA.anchorScreen,
                anchorContent: layerA.anchorContent,
                anchorContentY64: layerA.anchorContentY64,
                extraOffsetX: layerA.extraOffsetX,
                excludedItemIdx: layerA.excludedItemIdx,
                mode: mode,
                gridFitMode: gridFitMode,
                backingScale: backingScale,
                selected: selected,
                primarySelectedIndex: primarySelectedIndex,
                hovered: hovered,
                hoverProgress: hoverProgress,
                selectProgress: selectProgress,
                nowTime: nowTime,
                cornerRadius: cornerRadius,
                checkerboardMode: checkerboardMode,
                showTriageBadge: showTriageBadge,
                rectOverrides: nil,
                screenRectOverrides: layerA.screenRectOverrides,
                cardAlphaOverrides: layerA.cardAlphaOverrides,
                focalTopItemIdx: layerA.focalTopItemIdx,
                skimProgress: skimProgress,
                audit: &audit,
                textureForCard: textureForLayerA
            )
            anyFading = anyFading || resA.anyFading
            slices.append(LayerSliceGroup(microRange: resA.microRange, heroRange: resA.heroRange, alpha: layerA.alpha))
        }

        if let layerB, layerB.alpha > 0.002 {
            let resB = appendLayerInstances(
                layout: layerB.layout,
                viewportHeight: vh,
                scale: layerB.scale,
                anchorScreen: layerB.anchorScreen,
                anchorContent: layerB.anchorContent,
                anchorContentY64: layerB.anchorContentY64,
                extraOffsetX: layerB.extraOffsetX,
                excludedItemIdx: layerB.excludedItemIdx,
                mode: mode,
                gridFitMode: gridFitMode,
                backingScale: backingScale,
                selected: selected,
                primarySelectedIndex: primarySelectedIndex,
                hovered: hovered,
                hoverProgress: hoverProgress,
                selectProgress: selectProgress,
                nowTime: nowTime,
                cornerRadius: cornerRadius,
                checkerboardMode: checkerboardMode,
                showTriageBadge: showTriageBadge,
                rectOverrides: nil,
                screenRectOverrides: layerB.screenRectOverrides,
                cardAlphaOverrides: layerB.cardAlphaOverrides,
                focalTopItemIdx: layerB.focalTopItemIdx,
                skimProgress: skimProgress,
                audit: &audit,
                textureForCard: textureForLayerB
            )
            anyFading = anyFading || resB.anyFading
            slices.append(LayerSliceGroup(microRange: resB.microRange, heroRange: resB.heroRange, alpha: layerB.alpha))
        }

        if let focalCard {
            let startF = scratchHeroInstances.count
            let startM = scratchMicroInstances.count
            let sr = focalCard.screenRect
            let focalRectV4 = layerB?.layout.rectV4(for: focalCard.rect.item_idx)
                ?? layerA.layout.rectV4(for: focalCard.rect.item_idx)
                ?? TroveCardRectV4.fromLegacy(focalCard.rect)
            let res = appendSingleInstance(
                rect: focalRectV4,
                screenX: sr.x,
                screenY: sr.y,
                width: sr.z,
                height: sr.w,
                mode: mode,
                gridFitMode: gridFitMode,
                backingScale: backingScale,
                selected: selected,
                primarySelectedIndex: primarySelectedIndex,
                hovered: hovered,
                hoverProgress: hoverProgress,
                selectProgress: selectProgress,
                nowTime: nowTime,
                cornerRadius: cornerRadius,
                checkerboardMode: checkerboardMode,
                showTriageBadge: showTriageBadge,
                skimProgress: skimProgress,
                isHeroPass: true,
                audit: &audit,
                textureForCard: textureForLayerB
            )
            if res.anyFading { anyFading = true }
            slices.append(LayerSliceGroup(
                microRange: startM..<scratchMicroInstances.count,
                heroRange: startF..<scratchHeroInstances.count,
                alpha: 1.0
            ))
        }

        if enableVisualAudit { lastFrameAudit = audit }
        let accentVec = accentLinear ?? Self.accentLinearVector(from: accentColor)
        uploadAndDrawSlices(
            encoder: encoder,
            viewportSize: viewportSize,
            backingScale: backingScale,
            isDark: isDark,
            accentLinear: accentVec,
            l0ArrayTexture: l0ArrayTexture,
            l1ArrayTexture: l1ArrayTexture,
            slices: slices,
            marqueeViewportRect: marqueeViewportRect,
            isMultiSelect: selected.count >= 2
        )
        return anyFading
    }

    @discardableResult
    func encodePass(
        encoder: MTLRenderCommandEncoder,
        viewportSize: CGSize,
        backingScale: CGFloat,
        scrollY: Float,
        scrollY64: Double? = nil,
        layout: TroveLayoutHandle,
        mode: WallLayoutMode,
        gridFitMode: GridFitMode,
        isDark: Bool,
        accentColor: NSColor = .controlAccentColor,
        accentLinear: SIMD4<Float>? = nil,
        selected: Set<UInt32>,
        primarySelectedIndex: UInt32? = nil,
        hovered: UInt32?,
        hoverProgress: [UInt32: Float] = [:],
        selectProgress: [UInt32: Float] = [:],
        marqueeViewportRect: CGRect?,
        nowTime: CFTimeInterval,
        cornerRadius: Float = 10.0,
        checkerboardMode: CheckerboardMode = .auto,
        showTriageBadge: Bool = true,
        rectOverrides: [UInt32: SIMD4<Float>]? = nil,
        cardAlphaOverrides: [UInt32: Float]? = nil,
        skimProgress: (itemIdx: UInt32, progress: Float)? = nil,
        l0ArrayTexture: MTLTexture? = nil,
        l1ArrayTexture: MTLTexture? = nil,
        textureForCard: (TroveCardRectV4, Int) -> CardTextureBinding?
    ) -> Bool {
        let vh = Float(max(viewportSize.height, 1.0))
        scratchHeroInstances.removeAll(keepingCapacity: true)
        scratchMicroInstances.removeAll(keepingCapacity: true)
        scratchTextures.removeAll(keepingCapacity: true)
        scratchResourceIDs.removeAll(keepingCapacity: true)
        scratchTextureMap.removeAll(keepingCapacity: true)

        var audit = FrameVisualAudit()
        let res = appendLayerInstances(
            layout: layout,
            viewportHeight: vh,
            scale: 1.0,
            anchorScreen: SIMD2<Float>(0.0, 0.0),
            anchorContent: SIMD2<Float>(0.0, scrollY),
            anchorContentY64: scrollY64 ?? Double(scrollY),
            extraOffsetX: 0.0,
            excludedItemIdx: nil,
            mode: mode,
            gridFitMode: gridFitMode,
            backingScale: backingScale,
            selected: selected,
            primarySelectedIndex: primarySelectedIndex,
            hovered: hovered,
            hoverProgress: hoverProgress,
            selectProgress: selectProgress,
            nowTime: nowTime,
            cornerRadius: cornerRadius,
            checkerboardMode: checkerboardMode,
            showTriageBadge: showTriageBadge,
            rectOverrides: rectOverrides,
            cardAlphaOverrides: cardAlphaOverrides,
            skimProgress: skimProgress,
            audit: &audit,
            textureForCard: textureForCard
        )

        if enableVisualAudit { lastFrameAudit = audit }
        let accentVec = accentLinear ?? Self.accentLinearVector(from: accentColor)
        uploadAndDrawSlices(
            encoder: encoder,
            viewportSize: viewportSize,
            backingScale: backingScale,
            isDark: isDark,
            accentLinear: accentVec,
            l0ArrayTexture: l0ArrayTexture,
            l1ArrayTexture: l1ArrayTexture,
            slices: [LayerSliceGroup(microRange: res.microRange, heroRange: res.heroRange, alpha: 1.0)],
            marqueeViewportRect: marqueeViewportRect,
            isMultiSelect: selected.count >= 2
        )
        return res.anyFading
    }

    // MARK: - Single-Encoder GPU Overlay Chrome Pass (Pills, Badges, Glyphs, Color Sub-Atlas, Headers)

    func beginOverlayChromeCollection() {
        scratchOverlayShapes.removeAll(keepingCapacity: true)
        scratchOverlayTexts.removeAll(keepingCapacity: true)
    }

    func appendOverlayShape(_ shape: OverlayShapeInstance) {
        scratchOverlayShapes.append(shape)
    }

    func appendOverlayText(_ text: OverlayTextInstance) {
        scratchOverlayTexts.append(text)
    }

    var currentOverlayCounts: (shapes: Int, texts: Int) {
        (scratchOverlayShapes.count, scratchOverlayTexts.count)
    }

    #if TROVE_VERIFY
    var overlayShapeCountForAudit: Int {
        scratchOverlayShapes.count + scratchOverlayTexts.count
    }
    #endif

    func uploadOverlayChromeBuffers(ringSlot: Int) {
        guard !scratchOverlayShapes.isEmpty || !scratchOverlayTexts.isEmpty else { return }
        let slot = ((ringSlot % maxFramesInFlight) + maxFramesInFlight) % maxFramesInFlight
        if scratchOverlayShapes.count > overlayShapeCapacity || scratchOverlayTexts.count > overlayTextCapacity {
            let nextS = max(overlayShapeCapacity, max(4096, scratchOverlayShapes.count * 2))
            let nextT = max(overlayTextCapacity, max(4096, scratchOverlayTexts.count * 2))
            allocateOverlayRingBuffers(shapeCap: nextS, textCap: nextT)
        }
        if !scratchOverlayShapes.isEmpty, slot < overlayShapeBuffers.count {
            let sBuf = overlayShapeBuffers[slot]
            _ = scratchOverlayShapes.withUnsafeBytes { raw in
                memcpy(sBuf.contents(), raw.baseAddress!, raw.count)
            }
        }
        if !scratchOverlayTexts.isEmpty, slot < overlayTextBuffers.count {
            let tBuf = overlayTextBuffers[slot]
            _ = scratchOverlayTexts.withUnsafeBytes { raw in
                memcpy(tBuf.contents(), raw.baseAddress!, raw.count)
            }
        }
    }

    func encodeOverlayChromePass(
        encoder: MTLRenderCommandEncoder,
        viewportSize: CGSize,
        backingScale: CGFloat,
        isDark: Bool,
        accentLinear: SIMD4<Float>,
        textAtlas: WallGpuTextAtlas?,
        ringSlot: Int,
        overlayAlpha: Float = 1.0,
        shapeRange: Range<Int>? = nil,
        textRange: Range<Int>? = nil,
        alreadyUploaded: Bool = false
    ) {
        let clampedAlpha = max(0.0, min(1.0, overlayAlpha))
        let sRange = shapeRange ?? (0..<scratchOverlayShapes.count)
        let tRange = textRange ?? (0..<scratchOverlayTexts.count)
        guard clampedAlpha > 0.002, (!sRange.isEmpty || !tRange.isEmpty) else { return }

        if !alreadyUploaded {
            uploadOverlayChromeBuffers(ringSlot: ringSlot)
        }

        let bundle = activeBundle
        let vw = Float(max(viewportSize.width, 1.0))
        let vh = Float(max(viewportSize.height, 1.0))
        let scale = Float(max(1.0, backingScale))
        var frameUniforms = FrameUniforms(
            viewportAndScale: SIMD4<Float>(vw, vh, 1.0 / scale, 0.0),
            accentLinear: accentLinear,
            themeParams: SIMD4<Float>(isDark ? 1.0 : 0.0, 0.0, 0.0, clampedAlpha),
            hdrParams: SIMD4<Float>(max(1.0, activeEDRHeadroom), bundle.pixelFormat == .rgba16Float ? 1.0 : 0.0, 0.0, 0.0)
        )

        let slot = ((ringSlot % maxFramesInFlight) + maxFramesInFlight) % maxFramesInFlight
        if !sRange.isEmpty, slot < overlayShapeBuffers.count {
            let sBuf = overlayShapeBuffers[slot]
            let sOffset = sRange.lowerBound * MemoryLayout<OverlayShapeInstance>.stride
            encoder.setRenderPipelineState(bundle.overlayShapePipeline)
            encoder.setVertexBuffer(sBuf, offset: sOffset, index: 0)
            encoder.setVertexBytes(&frameUniforms, length: MemoryLayout<FrameUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: sRange.count)
        }

        if !tRange.isEmpty, let tex = textAtlas?.texture, slot < overlayTextBuffers.count {
            let tBuf = overlayTextBuffers[slot]
            let tOffset = tRange.lowerBound * MemoryLayout<OverlayTextInstance>.stride
            let colorTex = textAtlas?.colorTexture ?? fallbackTexture
            encoder.setRenderPipelineState(bundle.overlayTextPipeline)
            encoder.setVertexBuffer(tBuf, offset: tOffset, index: 0)
            encoder.setVertexBytes(&frameUniforms, length: MemoryLayout<FrameUniforms>.stride, index: 1)
            encoder.setFragmentTexture(tex, index: 0)
            encoder.setFragmentTexture(colorTex, index: 1)
            encoder.setFragmentSamplerState(textSampler, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: tRange.count)
        }
    }
}
