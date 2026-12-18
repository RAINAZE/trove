import AppKit
import AVFoundation
import Combine
import CoreText
import Foundation
import Metal
import QuartzCore
import SceneKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Private Vault Defense-in-Depth Filter for Multimodal Stage Pickers & Recommenders

/// Carries both the SQLite `runQueryV2` exclusion clause and the exact locked Vault folder IDs
/// so every library-wide picker and recommendation strip excludes Private Vault items fail-closed.
struct StageVaultFilter: Equatable, Sendable {
    let exclusionQuery: String
    let hiddenFolderIds: Set<String>

    static let none = StageVaultFilter(exclusionQuery: "", hiddenFolderIds: [])

    var queryArg: String? {
        let trimmed = exclusionQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Defense-in-depth check on `ItemBrief.folders` (fail-closed when vault is locked and brief is unavailable).
    func isAllowed(brief: ItemBrief?) -> Bool {
        guard !hiddenFolderIds.isEmpty else { return true }
        guard let brief else { return false }
        return !brief.folders.contains(where: { hiddenFolderIds.contains($0) })
    }

    @MainActor
    static func from(_ appState: AppState) -> StageVaultFilter {
        let hidden = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )
        let clause = appState.vaultExclusionQueryClause(hiddenIds: hidden)
        return StageVaultFilter(exclusionQuery: clause, hiddenFolderIds: hidden)
    }
}

// MARK: - 1. Dual-LUT Live Metal Split-Wipe Grading Stage (LUT A vs LUT B on Shared Plate)

private struct DualLUTStageUniformsGPU {
    var viewportSize: SIMD2<Float>        // offset 0
    var sourceSize: SIMD2<Float>          // offset 8
    var domMinAIntensity: SIMD4<Float>    // offset 16: xyz = domMinA, w = intensityA
    var domMaxASize: SIMD4<Float>         // offset 32: xyz = domMaxA, w = sizeA
    var domMinBIntensity: SIMD4<Float>    // offset 48: xyz = domMinB, w = intensityB
    var domMaxBSize: SIMD4<Float>         // offset 64: xyz = domMaxB, w = sizeB
    var splitPosition: Float              // offset 80
    var bypass: Int32                     // offset 84
    var interpMode: Int32                 // offset 88: 0 = tetrahedral, 1 = trilinear
    var inputSpace: Int32                 // offset 92: LUTInputColorSpace.rawValue
    var logDirection: Int32               // offset 96: 0 = encodeRefToLog, 1 = decodeLogRefToRec709
    var elZoneEnabled: Int32 = 0          // offset 100
    var zoomScale: Float = 1.0            // offset 104
    var _pad0: Float = 0.0                // offset 108
    var panOffsetPx: SIMD2<Float> = .zero // offset 112 (drawable pixels, flipped Y-down)
    var _pad1: SIMD2<Float> = .zero       // offset 120 -> 128 bytes (16B aligned)
}

final class DualLUTMetalPipelineCache: @unchecked Sendable {
    static let shared = DualLUTMetalPipelineCache()

    final class DeviceBundle {
        let device: MTLDevice
        let commandQueue: MTLCommandQueue?
        let pipelineState: MTLRenderPipelineState?
        let sampler: MTLSamplerState?
        let compileError: String?

        init(device: MTLDevice, mslSource: String) {
            self.device = device
            self.commandQueue = device.makeCommandQueue()
            self.sampler = TroveStageMetalHelpers.makeLinearClampSampler(device: device, includeR: true)
            do {
                let lib = try device.makeLibrary(source: mslSource, options: nil)
                let pso = TroveStageMetalHelpers.makeRenderPipeline(
                    device: device,
                    library: lib,
                    fragmentName: "dual_lut_fs"
                )
                self.pipelineState = pso
                if pso == nil {
                    let msg = "[DualLUTCompareStageView] Metal PSO creation returned nil for fragment 'dual_lut_fs'"
                    self.compileError = msg
                    fputs("\(msg)\n", stderr)
                    TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
                } else {
                    self.compileError = nil
                }
            } catch {
                let msg = "[DualLUTCompareStageView] Metal shader compile failed: \(error.localizedDescription)"
                self.pipelineState = nil
                self.compileError = msg
                fputs("\(msg)\n", stderr)
                TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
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
}

final class DualLUTMetalNSView: NSView {
    nonisolated static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct DualLUTUniforms {
        float2 viewportSize;
        float2 sourceSize;
        float4 domMinAIntensity;
        float4 domMaxASize;
        float4 domMinBIntensity;
        float4 domMaxBSize;
        float  splitPosition;
        int    bypass;
        int    interpMode;
        int    inputSpace;
        int    logDirection;
        int    elZoneEnabled;
        float  zoomScale;
        float  _pad0;
        float2 panOffsetPx;
        float2 _pad1;
    };

    \(TroveStageMetalHelpers.fullscreenQuadVertexMSL)
    \(RenderColorSpace.mslColorScienceHelpers)
    \(LutWallRenderer.tetrahedralAndLogMSL)
    \(MetalScopeEngine.elZoneMSL)

    fragment float4 dual_lut_fs(
        TroveStageQuadVSOut in [[stage_in]],
        constant DualLUTUniforms& u [[buffer(0)]],
        texture2d<float> srcTex [[texture(0)]],
        texture3d<float> lutATex [[texture(1)]],
        texture3d<float> lutBTex [[texture(2)]],
        sampler samp [[sampler(0)]]
    ) {
        float2 vp = max(u.viewportSize, float2(1.0));
        float2 src = max(u.sourceSize, float2(1.0));
        float2 fragPx = in.uv * vp;

        float fitScale = min(vp.x / src.x, vp.y / src.y);
        float z = max(1.0, u.zoomScale);
        float2 drawSize = src * fitScale * z;
        float2 origin = (vp - drawSize) * 0.5 + u.panOffsetPx;
        float2 imgUV = (fragPx - origin) / max(drawSize, float2(1.0));

        if (imgUV.x < 0.0 || imgUV.x > 1.0 || imgUV.y < 0.0 || imgUV.y > 1.0) {
            return float4(0.055, 0.055, 0.065, 1.0);
        }

        float visLeft = max(0.0, origin.x);
        float visRight = min(vp.x, origin.x + drawSize.x);
        float splitPxX = mix(visLeft, visRight, u.splitPosition);

        float3 orig = srcTex.sample(samp, imgUV).rgb;
        float3 srgbColor = orig;

        if (u.bypass == 0) {
            bool isLeft = (fragPx.x < splitPxX);
            if (isLeft && u.domMaxASize.w >= 2.0) {
                srgbColor = evalLUT3DManaged(
                    orig,
                    u.domMinAIntensity.xyz,
                    u.domMaxASize.xyz,
                    u.domMaxASize.w,
                    u.domMinAIntensity.w,
                    u.inputSpace,
                    u.interpMode,
                    u.logDirection,
                    lutATex,
                    samp
                );
            } else if (!isLeft && u.domMaxBSize.w >= 2.0) {
                srgbColor = evalLUT3DManaged(
                    orig,
                    u.domMinBIntensity.xyz,
                    u.domMaxBSize.xyz,
                    u.domMaxBSize.w,
                    u.domMinBIntensity.w,
                    u.inputSpace,
                    u.interpMode,
                    u.logDirection,
                    lutBTex,
                    samp
                );
            }
        }

        // Convert sRGB/Rec.709 LUT output accurately into Display P3 OETF for `.bgra8Unorm` Display P3 layer
        // (eliminates ~25% oversaturation caused by writing sRGB code values directly to a Display P3 surface).
        float3 color = troveSRGBEncodedToDisplayP3Encoded(srgbColor);
        if (u.elZoneEnabled != 0) {
            color = troveELZoneFalseColorEncodedP3(color);
        }

        if (u.bypass == 0 && abs(fragPx.x - splitPxX) < 1.3) {
            color = float3(1.0, 1.0, 1.0);
        }

        return float4(color, 1.0);
    }
    """

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let pipelineState: MTLRenderPipelineState?
    private let sampler: MTLSamplerState?
    private let renderer: LutWallRenderer?
    private let usesSharedRenderer: Bool

    private var entryA: LutWallRenderer.CachedLUTEntry? = nil
    private var keyA: String = ""
    private var entryB: LutWallRenderer.CachedLUTEntry? = nil
    private var keyB: String = ""
    private var identityTex: MTLTexture? = nil
    private var activeRefTex: MTLTexture? = nil
    private var ownsActiveRefTex: Bool = false
    private var appliedRefPath: String? = "__uninitialized__"
    private var refGen: UInt64 = 0

    private var intensityA: Float = 1.0
    private var intensityB: Float = 1.0
    private var splitPosition: Float = 0.5
    private var bypass: Bool = false
    private var interpMode: LUTInterpolationMode = .tetrahedral
    private var inputSpace: LUTInputColorSpace = .sRGB
    private var logDirection: LUTLogPipelineDirection = .encodeRefToLog
    private var elZoneEnabled: Bool = false
    private var lastScopeMode: MetalScopeMode = .off
    weak var scopeController: MetalScopeSurfaceController? = nil

    private var needsRender = false
    private var renderScheduled = false
    private var lastReportedSize: CGSize = .zero
    var onSourceSizeChanged: ((CGSize) -> Void)?
    var onSplitPositionChanged: ((Double) -> Void)?
    var onCameraChanged: ((CGFloat, CGSize) -> Void)?

    // Lightweight 2D inspection camera (1.0x .. 8.0x) for shadow noise & skin-tone grading review
    private var zoomScale: CGFloat = 1.0
    private var panOffsetPt: CGSize = .zero
    private var lastResetToken: Int = 0
    private var isPinching: Bool = false
    private var rawPinchLogZoom: Double = 0.0
    private var isDraggingSplit: Bool = false
    private var isDraggingPan: Bool = false
    private var dragStartPt: CGPoint = .zero
    private var dragStartPan: CGSize = .zero

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    private let refQueue = DispatchQueue(label: "com.trove.compare.duallut.ref", qos: .userInitiated)

    init(frame frameRect: NSRect, sharedRenderer: LutWallRenderer?) {
        let dev = sharedRenderer?.device ?? TroveMetalCapabilities.sharedDevice
        self.device = dev
        if let dev {
            let bundle = DualLUTMetalPipelineCache.shared.bundle(for: dev, mslSource: Self.mslSource)
            self.commandQueue = bundle.commandQueue
            self.pipelineState = bundle.pipelineState
            self.sampler = bundle.sampler
            self.identityTex = LUT3DAsset.makeIdentity(size: 2).makeMetal3DTexture(device: dev)
        } else {
            self.commandQueue = nil
            self.pipelineState = nil
            self.sampler = nil
        }
        if let sharedRenderer {
            self.renderer = sharedRenderer
            self.usesSharedRenderer = true
        } else if let dev {
            self.renderer = LutWallRenderer(device: dev, maxEntries: 8, maxMemoryBytes: 16 * 1024 * 1024)
            self.usesSharedRenderer = false
        } else {
            self.renderer = nil
            self.usesSharedRenderer = false
        }
        super.init(frame: frameRect)
        wantsLayer = true
        if let dev, let ml = metalLayer {
            ml.device = dev
            ml.colorspace = RenderColorSpace.displayP3
        }
        if let builtIn = renderer?.sharedReferenceTexture() {
            activeRefTex = builtIn
            ownsActiveRefTex = false
            reportSourceSize(builtIn)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func makeBackingLayer() -> CALayer {
        TroveStageMetalHelpers.makeCAMetalLayer(device: device, pixelFormat: .bgra8Unorm, colorSpaceName: CGColorSpace.displayP3)
    }

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    override func layout() {
        super.layout()
        TroveStageMetalHelpers.syncDrawableSize(of: metalLayer, in: self)
        scheduleRender()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        metalLayer?.colorspace = RenderColorSpace.displayP3
        TroveStageMetalHelpers.syncDrawableSize(of: metalLayer, in: self)
        scheduleRender()
    }

    func syncState(
        lutA: LUT3DAsset?, keyA: String,
        lutB: LUT3DAsset?, keyB: String,
        referencePath: String?,
        intensityA: Float,
        intensityB: Float,
        splitPosition: Float,
        bypass: Bool,
        interpMode: LUTInterpolationMode,
        inputSpace: LUTInputColorSpace,
        logDirection: LUTLogPipelineDirection,
        elZoneEnabled: Bool,
        scopeMode: MetalScopeMode,
        scopeController: MetalScopeSurfaceController?,
        resetZoomToken: Int = 0
    ) {
        var changed = false
        self.scopeController = scopeController
        if resetZoomToken != lastResetToken {
            lastResetToken = resetZoomToken
            if abs(zoomScale - 1.0) > 0.001 || panOffsetPt != .zero {
                zoomScale = 1.0
                panOffsetPt = .zero
                onCameraChanged?(1.0, .zero)
                changed = true
            }
        }
        if abs(self.intensityA - intensityA) > 0.0001 { self.intensityA = intensityA; changed = true }
        if abs(self.intensityB - intensityB) > 0.0001 { self.intensityB = intensityB; changed = true }
        if abs(self.splitPosition - splitPosition) > 0.0001 { self.splitPosition = splitPosition; changed = true }
        if self.bypass != bypass { self.bypass = bypass; changed = true }
        if self.interpMode != interpMode { self.interpMode = interpMode; changed = true }
        if self.inputSpace != inputSpace { self.inputSpace = inputSpace; changed = true }
        if self.logDirection != logDirection { self.logDirection = logDirection; changed = true }
        if self.elZoneEnabled != elZoneEnabled { self.elZoneEnabled = elZoneEnabled; changed = true }
        if self.lastScopeMode != scopeMode {
            self.lastScopeMode = scopeMode
            if scopeMode != .off { changed = true }
        }

        if let renderer {
            if let lutA {
                if self.entryA?.asset != lutA || self.keyA != keyA {
                    self.entryA = try? renderer.storeAsset(lutA, forKey: keyA, include2DSlice: false)
                    self.keyA = keyA
                    changed = true
                }
            } else if self.entryA != nil {
                self.entryA = nil
                self.keyA = ""
                changed = true
            }
            if let lutB {
                if self.entryB?.asset != lutB || self.keyB != keyB {
                    self.entryB = try? renderer.storeAsset(lutB, forKey: keyB, include2DSlice: false)
                    self.keyB = keyB
                    changed = true
                }
            } else if self.entryB != nil {
                self.entryB = nil
                self.keyB = ""
                changed = true
            }
        }

        if appliedRefPath != referencePath {
            appliedRefPath = referencePath
            loadReferenceAsync(path: referencePath)
            changed = true
        }
        if changed { scheduleRender() }
    }

    private func loadReferenceAsync(path: String?) {
        refGen &+= 1
        let targetGen = refGen
        guard let dev = device else { return }

        guard let path, !path.isEmpty else {
            replaceOwnedRef()
            if let shared = renderer?.sharedReferenceTexture(), renderer?.currentReferencePath == nil {
                activeRefTex = shared
                ownsActiveRefTex = false
                reportSourceSize(shared)
                scheduleRender()
                return
            }
            refQueue.async { [weak self] in
                let chart = LutWallRenderer.makeStudioColorChartTexture(device: dev, width: 640, height: 420)
                DispatchQueue.main.async {
                    guard let self, targetGen == self.refGen else { return }
                    self.replaceOwnedRef()
                    self.activeRefTex = chart
                    self.ownsActiveRefTex = true
                    if let chart { self.reportSourceSize(chart) }
                    self.scheduleRender()
                }
            }
            return
        }

        guard !ICloudPlatformService.isDataless(path: path) else { return }
        refQueue.async { [weak self] in
            let tex = LutWallRenderer.loadImageTexture(atPath: path, maxPixelSize: 1800, device: dev)
            DispatchQueue.main.async {
                guard let self else {
                    _ = tex?.setPurgeableState(.empty)
                    return
                }
                guard targetGen == self.refGen else {
                    _ = tex?.setPurgeableState(.empty)
                    return
                }
                if let tex {
                    self.replaceOwnedRef()
                    self.activeRefTex = tex
                    self.ownsActiveRefTex = true
                    self.reportSourceSize(tex)
                    self.scheduleRender()
                }
            }
        }
    }

    private func replaceOwnedRef() {
        if ownsActiveRefTex, let old = activeRefTex {
            _ = old.setPurgeableState(.empty)
        }
        ownsActiveRefTex = false
    }

    private func reportSourceSize(_ tex: MTLTexture) {
        let sz = CGSize(width: tex.width, height: tex.height)
        guard sz != lastReportedSize, sz.width > 0, sz.height > 0 else { return }
        lastReportedSize = sz
        let cb = onSourceSizeChanged
        DispatchQueue.main.async { cb?(sz) }
    }

    private func scheduleRender() {
        needsRender = true
        guard !renderScheduled else { return }
        renderScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.renderScheduled = false
            guard self.needsRender else { return }
            self.needsRender = false
            self.renderNow()
        }
    }

    private func renderNow() {
        guard let ml = metalLayer,
              let pipelineState,
              let commandQueue,
              let sampler,
              let srcTex = activeRefTex ?? renderer?.sharedReferenceTexture(),
              let fallbackLUT = identityTex
        else { return }
        reportSourceSize(srcTex)
        TroveStageMetalHelpers.syncDrawableSize(of: ml, in: self)
        guard ml.drawableSize.width >= 1, ml.drawableSize.height >= 1,
              let drawable = ml.nextDrawable(),
              let cmdBuf = commandQueue.makeCommandBuffer()
        else { return }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.055, green: 0.055, blue: 0.065, alpha: 1.0)
        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pipelineState)

        let dMinA = entryA?.asset.domainMin ?? .zero
        let dMaxA = entryA?.asset.domainMax ?? SIMD3<Float>(1, 1, 1)
        let szA = Float(entryA?.asset.size ?? 0)
        let dMinB = entryB?.asset.domainMin ?? .zero
        let dMaxB = entryB?.asset.domainMax ?? SIMD3<Float>(1, 1, 1)
        let szB = Float(entryB?.asset.size ?? 0)

        let backingScaleX = Float(ml.drawableSize.width / max(1.0, bounds.width))
        let backingScaleY = Float(ml.drawableSize.height / max(1.0, bounds.height))
        var uniforms = DualLUTStageUniformsGPU(
            viewportSize: SIMD2<Float>(Float(ml.drawableSize.width), Float(ml.drawableSize.height)),
            sourceSize: SIMD2<Float>(Float(srcTex.width), Float(srcTex.height)),
            domMinAIntensity: SIMD4<Float>(dMinA.x, dMinA.y, dMinA.z, intensityA),
            domMaxASize: SIMD4<Float>(dMaxA.x, dMaxA.y, dMaxA.z, szA),
            domMinBIntensity: SIMD4<Float>(dMinB.x, dMinB.y, dMinB.z, intensityB),
            domMaxBSize: SIMD4<Float>(dMaxB.x, dMaxB.y, dMaxB.z, szB),
            splitPosition: splitPosition,
            bypass: bypass ? 1 : 0,
            interpMode: interpMode.rawValue,
            inputSpace: inputSpace.rawValue,
            logDirection: logDirection.rawValue,
            elZoneEnabled: elZoneEnabled ? 1 : 0,
            zoomScale: Float(zoomScale),
            panOffsetPx: SIMD2<Float>(Float(panOffsetPt.width) * backingScaleX, Float(panOffsetPt.height) * backingScaleY)
        )
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<DualLUTStageUniformsGPU>.stride, index: 0)
        enc.setFragmentTexture(srcTex, index: 0)
        enc.setFragmentTexture(entryA?.texture3D ?? fallbackLUT, index: 1)
        enc.setFragmentTexture(entryB?.texture3D ?? fallbackLUT, index: 2)
        enc.setFragmentSamplerState(sampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()

        if let sc = scopeController, sc.mode != .off {
            let dualParams = MetalScopeLUTParams(
                lutA: entryA?.texture3D,
                domainMinA: dMinA,
                domainMaxA: dMaxA,
                sizeA: szA,
                intensityA: intensityA,
                lutB: entryB?.texture3D,
                domainMinB: dMinB,
                domainMaxB: dMaxB,
                sizeB: szB,
                intensityB: intensityB,
                isDualOverlay: !bypass,
                bypass: bypass,
                interpMode: interpMode.rawValue,
                inputSpace: inputSpace.rawValue,
                logDirection: logDirection.rawValue
            )
            sc.updateFrameSource(texture: srcTex, encoding: .encodedSRGB, isHDR: false, lutParams: dualParams)
        }
    }

    // MARK: - 2D Inspection Zoom / Pan & Split-Wipe Interactions

    private func plateMetricsInPoints(forZoom z: CGFloat) -> (drawW: CGFloat, drawH: CGFloat, originX: CGFloat, originY: CGFloat) {
        let vw = max(1.0, bounds.width)
        let vh = max(1.0, bounds.height)
        let sw = max(1.0, lastReportedSize.width > 0 ? lastReportedSize.width : vw)
        let sh = max(1.0, lastReportedSize.height > 0 ? lastReportedSize.height : vh)
        let fit = min(vw / sw, vh / sh)
        let drawW = sw * fit * z
        let drawH = sh * fit * z
        let ox = (vw - drawW) * 0.5 + panOffsetPt.width
        let oy = (vh - drawH) * 0.5 + panOffsetPt.height
        return (drawW, drawH, ox, oy)
    }

    private func clampedPan(_ raw: CGSize, forZoom z: CGFloat) -> CGSize {
        guard z > 1.001 else { return .zero }
        let vw = max(1.0, bounds.width)
        let vh = max(1.0, bounds.height)
        let sw = max(1.0, lastReportedSize.width > 0 ? lastReportedSize.width : vw)
        let sh = max(1.0, lastReportedSize.height > 0 ? lastReportedSize.height : vh)
        let fit = min(vw / sw, vh / sh)
        let drawW = sw * fit * z
        let drawH = sh * fit * z
        let maxX = max(0.0, (drawW - vw) * 0.5)
        let maxY = max(0.0, (drawH - vh) * 0.5)
        return CGSize(
            width: min(maxX, max(-maxX, raw.width)),
            height: min(maxY, max(-maxY, raw.height))
        )
    }

    private func applyAnchoredZoom(_ nextRaw: CGFloat, anchor pt: CGPoint) {
        let nextZ = min(8.0, max(1.0, nextRaw))
        let oldZ = max(1.0, zoomScale)
        let ratio = nextZ / oldZ
        let cx = pt.x - bounds.width * 0.5
        let cy = pt.y - bounds.height * 0.5
        let rawPan = CGSize(
            width: cx - (cx - panOffsetPt.width) * ratio,
            height: cy - (cy - panOffsetPt.height) * ratio
        )
        zoomScale = nextZ
        panOffsetPt = clampedPan(rawPan, forZoom: nextZ)
        onCameraChanged?(zoomScale, panOffsetPt)
        scheduleRender()
    }

    override func magnify(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if event.phase == .began || !isPinching {
            isPinching = true
            rawPinchLogZoom = log(max(1.0, Double(zoomScale)))
        }
        let deltaLog = max(-0.35, min(0.35, Double(event.magnification)))
        if abs(deltaLog) > 1e-6 {
            rawPinchLogZoom = max(0.0, min(log(8.0), rawPinchLogZoom + deltaLog))
            applyAnchoredZoom(CGFloat(exp(rawPinchLogZoom)), anchor: pt)
        }
        if event.phase == .ended || event.phase == .cancelled {
            isPinching = false
            if zoomScale <= 1.035 {
                zoomScale = 1.0
                panOffsetPt = .zero
                onCameraChanged?(1.0, .zero)
                scheduleRender()
            }
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let mods = event.modifierFlags
        if mods.contains(.command) || mods.contains(.option) {
            let pt = convert(event.locationInWindow, from: nil)
            if !event.hasPreciseScrollingDeltas {
                guard abs(event.scrollingDeltaY) > 0.001 else { return }
                let step = CGFloat(pow(2.0, 1.0 / 3.0))
                let nextZ = event.scrollingDeltaY > 0 ? zoomScale * step : zoomScale / step
                applyAnchoredZoom(nextZ, anchor: pt)
            } else {
                let deltaLog = max(-0.25, min(0.25, Double(event.scrollingDeltaY) * 0.0085))
                if abs(deltaLog) > 1e-6 {
                    applyAnchoredZoom(zoomScale * CGFloat(exp(deltaLog)), anchor: pt)
                }
            }
            return
        }
        if zoomScale > 1.01 {
            let raw = CGSize(
                width: panOffsetPt.width + event.scrollingDeltaX,
                height: panOffsetPt.height + event.scrollingDeltaY
            )
            let nextPan = clampedPan(raw, forZoom: zoomScale)
            if nextPan != panOffsetPt {
                panOffsetPt = nextPan
                onCameraChanged?(zoomScale, panOffsetPt)
                scheduleRender()
            }
            return
        }
        super.scrollWheel(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2 {
            if zoomScale > 1.04 {
                zoomScale = 1.0
                panOffsetPt = .zero
                onCameraChanged?(1.0, .zero)
                scheduleRender()
            } else {
                applyAnchoredZoom(2.0, anchor: pt)
            }
            return
        }

        let m = plateMetricsInPoints(forZoom: zoomScale)
        let visLeft = max(0.0, m.originX)
        let visRight = min(bounds.width, m.originX + m.drawW)
        let splitX = visLeft + (visRight - visLeft) * CGFloat(splitPosition)

        if !bypass && (abs(pt.x - splitX) <= 22.0 || zoomScale <= 1.01) {
            isDraggingSplit = true
            isDraggingPan = false
            let f = Float(max(0.02, min(0.98, (pt.x - visLeft) / max(1.0, visRight - visLeft))))
            splitPosition = f
            onSplitPositionChanged?(Double(f))
            scheduleRender()
            return
        }

        isDraggingSplit = false
        if zoomScale > 1.01 {
            isDraggingPan = true
            dragStartPt = pt
            dragStartPan = panOffsetPt
        } else {
            isDraggingPan = false
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if isDraggingSplit && !bypass {
            let m = plateMetricsInPoints(forZoom: zoomScale)
            let visLeft = max(0.0, m.originX)
            let visRight = min(bounds.width, m.originX + m.drawW)
            let f = Float(max(0.02, min(0.98, (pt.x - visLeft) / max(1.0, visRight - visLeft))))
            splitPosition = f
            onSplitPositionChanged?(Double(f))
            scheduleRender()
            return
        }
        if isDraggingPan && zoomScale > 1.01 {
            let raw = CGSize(
                width: dragStartPan.width + (pt.x - dragStartPt.x),
                height: dragStartPan.height + (pt.y - dragStartPt.y)
            )
            panOffsetPt = clampedPan(raw, forZoom: zoomScale)
            onCameraChanged?(zoomScale, panOffsetPt)
            scheduleRender()
        }
    }

    override func mouseUp(with event: NSEvent) {
        isDraggingSplit = false
        isDraggingPan = false
    }

    func releaseGPU() {
        refGen &+= 1
        entryA = nil
        entryB = nil
        replaceOwnedRef()
        activeRefTex = nil
        if !usesSharedRenderer { renderer?.releaseAll() }
    }

    deinit {
        replaceOwnedRef()
        if !usesSharedRenderer { renderer?.releaseAll() }
    }
}

private struct DualLUTMetalRepresentable: NSViewRepresentable {
    let lutA: LUT3DAsset?
    let keyA: String
    let lutB: LUT3DAsset?
    let keyB: String
    let referencePath: String?
    let sharedRenderer: LutWallRenderer?
    let intensityA: Float
    let intensityB: Float
    let splitPosition: Float
    let bypass: Bool
    let interpMode: LUTInterpolationMode
    let inputSpace: LUTInputColorSpace
    let logDirection: LUTLogPipelineDirection
    let elZoneEnabled: Bool
    let scopeMode: MetalScopeMode
    let scopeController: MetalScopeSurfaceController
    let resetZoomToken: Int
    let onSourceSizeChanged: (CGSize) -> Void
    let onSplitPositionChanged: (Double) -> Void
    let onCameraChanged: (CGFloat, CGSize) -> Void

    func makeNSView(context: Context) -> DualLUTMetalNSView {
        let v = DualLUTMetalNSView(frame: .zero, sharedRenderer: sharedRenderer)
        v.onSourceSizeChanged = onSourceSizeChanged
        v.onSplitPositionChanged = onSplitPositionChanged
        v.onCameraChanged = onCameraChanged
        v.syncState(
            lutA: lutA, keyA: keyA, lutB: lutB, keyB: keyB,
            referencePath: referencePath,
            intensityA: intensityA, intensityB: intensityB,
            splitPosition: splitPosition, bypass: bypass,
            interpMode: interpMode, inputSpace: inputSpace, logDirection: logDirection,
            elZoneEnabled: elZoneEnabled, scopeMode: scopeMode, scopeController: scopeController,
            resetZoomToken: resetZoomToken
        )
        return v
    }

    func updateNSView(_ nsView: DualLUTMetalNSView, context: Context) {
        nsView.onSourceSizeChanged = onSourceSizeChanged
        nsView.onSplitPositionChanged = onSplitPositionChanged
        nsView.onCameraChanged = onCameraChanged
        nsView.syncState(
            lutA: lutA, keyA: keyA, lutB: lutB, keyB: keyB,
            referencePath: referencePath,
            intensityA: intensityA, intensityB: intensityB,
            splitPosition: splitPosition, bypass: bypass,
            interpMode: interpMode, inputSpace: inputSpace, logDirection: logDirection,
            elZoneEnabled: elZoneEnabled, scopeMode: scopeMode, scopeController: scopeController,
            resetZoomToken: resetZoomToken
        )
    }

    static func dismantleNSView(_ nsView: DualLUTMetalNSView, coordinator: ()) {
        nsView.releaseGPU()
    }
}

struct DualLUTCompareStageView: View {
    /// P0-06 self-test hook for `TroveVerify` to assert non-nil Dual-LUT Metal PSO compilation.
    nonisolated static func verifyMetalPipeline(device: MTLDevice? = TroveMetalCapabilities.sharedDevice) -> (ok: Bool, error: String?) {
        guard let dev = device else { return (false, "No MTLDevice available") }
        let bundle = DualLUTMetalPipelineCache.shared.bundle(for: dev, mslSource: DualLUTMetalNSView.mslSource)
        let ok = (bundle.pipelineState != nil && bundle.sampler != nil && bundle.commandQueue != nil)
        return (ok, bundle.compileError ?? (ok ? nil : "DualLUTCompareStageView PSO bundle incomplete"))
    }
    struct LibraryImageCandidate: Identifiable, Equatable, Sendable {
        let id: String
        let itemIdx: UInt32
        let title: String
        let path: String
    }

    let lutAId: String
    let lutAURL: URL
    let lutATitle: String
    let lutBId: String
    let lutBURL: URL
    let lutBTitle: String
    let libHandle: TroveLibraryHandle?
    let sharedRenderer: LutWallRenderer?
    let isWritable: Bool
    let readOnlyReason: String
    let journalDir: String?
    var writeQueue: DispatchQueue? = nil
    var vaultFilter: StageVaultFilter = .none
    let onToast: (String, ToastSeverity) -> Void

    @StateObject private var scopeController = MetalScopeSurfaceController()
    @StateObject private var scopeShortcutMonitor = StageScopeShortcutMonitor()
    @StateObject private var hostWindowRef = StageHostWindowRef()

    @ViewState private var lutAAsset: LUT3DAsset? = nil
    @ViewState private var lutBAsset: LUT3DAsset? = nil
    @ViewState private var isLoading: Bool = true
    @ViewState private var loadError: String? = nil

    @ViewState private var splitPosition: Double = 0.5
    @ViewState private var zoomScale: CGFloat = 1.0
    @ViewState private var panOffsetPt: CGSize = .zero
    @ViewState private var resetZoomToken: Int = 0
    @ViewState private var intensityA: Double = 1.0
    @ViewState private var intensityB: Double = 1.0
    @ViewState private var bypass: Bool = false
    @ViewState private var interpMode: LUTInterpolationMode = .tetrahedral
    @ViewState private var inputSpace: LUTInputColorSpace = .sRGB
    @ViewState private var logDirection: LUTLogPipelineDirection = .encodeRefToLog

    @ViewState private var referencePath: String? = nil
    @ViewState private var referenceAssetId: String? = nil
    @ViewState private var referenceTitle: String? = nil
    @ViewState private var sourcePixelSize: CGSize = CGSize(width: 640, height: 420)

    @ViewState private var showLibraryPlatePopover: Bool = false
    @ViewState private var libraryPlates: [LibraryImageCandidate] = []
    @ViewState private var isLoadingPlates: Bool = false
    @ViewState private var isLinkingReference: Bool = false
    @ViewState private var didLinkReference: Bool = false

    private static func aspectFitRect(sourceSize: CGSize, in containerSize: CGSize) -> CGRect {
        let sw = max(1.0, sourceSize.width)
        let sh = max(1.0, sourceSize.height)
        let cw = max(1.0, containerSize.width)
        let ch = max(1.0, containerSize.height)
        let s = min(cw / sw, ch / sh)
        let dw = sw * s
        let dh = sh * s
        return CGRect(x: (cw - dw) * 0.5, y: (ch - dh) * 0.5, width: dw, height: dh)
    }

    var body: some View {
        VStack(spacing: 10) {
            // Header: LUT A vs LUT B badges + Shared Plate Pickers + One-Click lut_reference Link
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("A")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor, in: Capsule())
                    Text(lutAAsset?.title ?? lutATitle)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    if let a = lutAAsset {
                        Text("\(a.size)³")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())

                Text("vs")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    Text("B")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange, in: Capsule())
                    Text(lutBAsset?.title ?? lutBTitle)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    if let b = lutBAsset {
                        Text("\(b.size)³")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())

                Spacer(minLength: 6)

                if libHandle != nil {
                    Button {
                        showLibraryPlatePopover.toggle()
                        if showLibraryPlatePopover { loadLibraryPlates() }
                    } label: {
                        Label(
                            referenceTitle ?? TroveL10n.t("compare.lut.pick_library_plate", fallback: "库内底图"),
                            systemImage: "photo.stack"
                        )
                        .font(.caption2.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .popover(isPresented: $showLibraryPlatePopover, arrowEdge: .bottom) {
                        libraryPlatePickerPopover
                    }
                }

                Button {
                    pickLocalPlate()
                } label: {
                    Label(TroveL10n.t("lut.stage.pick_ref", fallback: "更换测试图…"), systemImage: "photo")
                        .font(.caption2.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if referencePath != nil {
                    Button(TroveL10n.t("lut.stage.reset_chart", fallback: "恢复色卡")) {
                        referencePath = nil
                        referenceAssetId = nil
                        referenceTitle = nil
                        didLinkReference = false
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button {
                    recordLUTReferenceLink()
                } label: {
                    Label(
                        didLinkReference
                            ? TroveL10n.t("compare.lut.linked_ref", fallback: "已记录 LUT 参考")
                            : TroveL10n.t("compare.lut.link_ref", fallback: "记录 LUT 参考关联"),
                        systemImage: didLinkReference ? "checkmark.circle.fill" : "link.badge.plus"
                    )
                    .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(didLinkReference ? .green : .orange)
                .controlSize(.small)
                .disabled(isLinkingReference || libHandle == nil || lutAId.isEmpty)
                .help(
                    referenceAssetId != nil
                        ? TroveL10n.t("compare.lut.link_ref_plate_tip", fallback: "通过 asset.link 为当前底图记录 LUT A/B 参考关联 (lut_reference)")
                        : TroveL10n.t("compare.lut.link_ref_pair_tip", fallback: "通过 asset.link 记录 LUT A 与 LUT B 的调色参考关联 (lut_reference)")
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)

            // Live Metal Split-Wipe Viewport
            ZStack {
                Color(red: 0.055, green: 0.055, blue: 0.065)
                if isLoading {
                    ProgressView(TroveL10n.t("compare.lut.loading", fallback: "正在加载双 3D LUT 着色管线…"))
                        .tint(.white)
                        .foregroundStyle(.white)
                } else if let loadError {
                    TroveEmptyStateCard(systemImage: "exclamationmark.triangle.fill", title: loadError, tint: .orange)
                } else {
                    GeometryReader { geo in
                        let baseRect = Self.aspectFitRect(sourceSize: sourcePixelSize, in: geo.size)
                        let zoomedW = baseRect.width * zoomScale
                        let originX = (geo.size.width - zoomedW) * 0.5 + panOffsetPt.width
                        let visLeft = max(0.0, originX)
                        let visRight = min(geo.size.width, originX + zoomedW)
                        ZStack {
                            DualLUTMetalRepresentable(
                                lutA: lutAAsset,
                                keyA: lutAURL.path,
                                lutB: lutBAsset,
                                keyB: lutBURL.path,
                                referencePath: referencePath,
                                sharedRenderer: sharedRenderer,
                                intensityA: Float(intensityA),
                                intensityB: Float(intensityB),
                                splitPosition: Float(splitPosition),
                                bypass: bypass,
                                interpMode: interpMode,
                                inputSpace: inputSpace,
                                logDirection: logDirection,
                                elZoneEnabled: scopeController.elZoneEnabled,
                                scopeMode: scopeController.mode,
                                scopeController: scopeController,
                                resetZoomToken: resetZoomToken,
                                onSourceSizeChanged: { sourcePixelSize = $0 },
                                onSplitPositionChanged: { splitPosition = $0 },
                                onCameraChanged: { z, pan in
                                    zoomScale = z
                                    panOffsetPt = pan
                                }
                            )

                            if !bypass {
                                let rawX = visLeft + max(1.0, visRight - visLeft) * CGFloat(splitPosition)
                                let handleX = max(visLeft + 14, min(visRight - 14, rawX))
                                VStack {
                                    Spacer()
                                    HStack(spacing: 4) {
                                        Image(systemName: "chevron.left")
                                        Image(systemName: "chevron.right")
                                    }
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.92), in: Capsule())
                                    .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                                    Spacer()
                                }
                                .position(x: handleX, y: geo.size.height * 0.5)
                                .allowsHitTesting(false)
                            }
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if zoomScale > 1.01 {
                            Button {
                                resetZoomToken &+= 1
                            } label: {
                                HStack(spacing: 5) {
                                    Text(String(format: "%.1f×", zoomScale))
                                        .font(.caption2.monospacedDigit().weight(.semibold))
                                    Text(TroveL10n.t("compare.s2.fit.title", fallback: "适应"))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(0.65), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .padding(10)
                            .help(TroveL10n.t("compare.s2.fit.help", fallback: "恢复适应窗口缩放 (双击画布可切换 2× / 适应)"))
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        Text(
                            bypass
                                ? TroveL10n.t("lut.stage.bypass_active", fallback: "原图 Bypass")
                                : "A · \(lutAAsset?.title ?? lutATitle) (\(Int((intensityA * 100).rounded()))%)"
                        )
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.65), in: Capsule())
                        .padding(10)
                    }
                    .overlay(alignment: .topTrailing) {
                        if !bypass {
                            Text("B · \(lutBAsset?.title ?? lutBTitle) (\(Int((intensityB * 100).rounded()))%)")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(0.65), in: Capsule())
                                .padding(10)
                        }
                    }
                    .overlay {
                        MetalScopeOverlayHUD(controller: scopeController, alignment: .bottomLeading)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.75)
            )

            // Bottom Grading Controls: Interpolation + Camera Log Input + Intensities A/B + Bypass
            HStack(spacing: 10) {
                Picker("", selection: $interpMode) {
                    ForEach(LUTInterpolationMode.allCases) { m in
                        Text(m.shortLabel).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 118)
                .help(TroveL10n.t("lut.color.interp_help", fallback: "四面体 (Tetrahedral) 行业标准 3D LUT 精确插值 / 三线性插值"))

                Picker("", selection: $inputSpace) {
                    ForEach(LUTInputColorSpace.allCases) { sp in
                        Text(sp.shortLabel).tag(sp)
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 106)
                .help(TroveL10n.t("lut.color.input_space_help", fallback: "输入色彩管理：支持标准 sRGB 及 S-Log3 / C-Log2 / Apple Log / V-Log 转换"))

                if inputSpace != .sRGB {
                    Picker("", selection: $logDirection) {
                        ForEach(LUTLogPipelineDirection.allCases) { dir in
                            Text(dir.label).tag(dir)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 132)
                }

                Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

                HStack(spacing: 5) {
                    Text("A")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Color.accentColor)
                    Slider(value: $intensityA, in: 0...1)
                        .controlSize(.mini)
                        .frame(width: 82)
                    Text("\(Int((intensityA * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .frame(width: 34, alignment: .trailing)
                }

                HStack(spacing: 5) {
                    Text("B")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.orange)
                    Slider(value: $intensityB, in: 0...1)
                        .controlSize(.mini)
                        .frame(width: 82)
                    Text("\(Int((intensityB * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .frame(width: 34, alignment: .trailing)
                }

                Spacer(minLength: 4)

                Button {
                    bypass.toggle()
                } label: {
                    Text(
                        bypass
                            ? TroveL10n.t("lut.stage.bypass_active", fallback: "原图 Bypass")
                            : TroveL10n.t("lut.stage.bypass_idle", fallback: "对比原图")
                    )
                    .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(bypass ? .orange : nil)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)
        }
        .task(id: "\(lutAURL.path)|\(lutBURL.path)") {
            scopeController.labelA = "A · \(lutATitle)"
            scopeController.labelB = "B · \(lutBTitle)"
            await loadBothLUTs()
            if let a = lutAAsset { scopeController.labelA = "A · \(a.title)" }
            if let b = lutBAsset { scopeController.labelB = "B · \(b.title)" }
        }
        .background(
            StageHostWindowAccessor(ref: hostWindowRef) { win in
                scopeShortcutMonitor.hostWindow = win
            }
            .allowsHitTesting(false)
        )
        .onAppear {
            scopeShortcutMonitor.hostWindow = hostWindowRef.window ?? NSApp.keyWindow
            scopeShortcutMonitor.attach(scopeController: scopeController)
        }
        .onDisappear {
            scopeShortcutMonitor.detach()
            scopeController.releaseGPU()
        }
        .troveOnChange(of: vaultFilter) { _, _ in
            libraryPlates = []
            if showLibraryPlatePopover { loadLibraryPlates() }
        }
    }

    private var libraryPlatePickerPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(TroveL10n.t("compare.lut.library_plate_title", fallback: "选择库内底图（可一键记录 lut_reference）"))
                    .font(.caption.weight(.semibold))
                Spacer()
                if isLoadingPlates { ProgressView().controlSize(.small) }
            }
            if libraryPlates.isEmpty {
                Text(TroveL10n.t("compare.lut.library_plate_empty", fallback: "当前库暂无可用的常规 2D 图片"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(libraryPlates) { plate in
                            let selected = (referenceAssetId == plate.id)
                            Button {
                                referencePath = plate.path
                                referenceAssetId = plate.id
                                referenceTitle = plate.title
                                didLinkReference = false
                                showLibraryPlatePopover = false
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "photo")
                                        .foregroundStyle(selected ? .green : .cyan)
                                    Text(plate.title)
                                        .font(.caption)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.04),
                                    in: RoundedRectangle(cornerRadius: 6)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
        }
        .padding(12)
        .frame(width: 280)
    }

    private func loadBothLUTs() async {
        isLoading = true
        loadError = nil
        didLinkReference = false
        let urlA = lutAURL
        let urlB = lutBURL
        let outcome: Result<(LUT3DAsset, LUT3DAsset), Error> = await Task.detached(priority: .userInitiated) {
            do {
                let a = try LUT3DLoader.load(fromFileURL: urlA)
                let b = try LUT3DLoader.load(fromFileURL: urlB)
                return .success((a, b))
            } catch {
                return .failure(error)
            }
        }.value
        guard !Task.isCancelled else { return }
        switch outcome {
        case .success(let (a, b)):
            lutAAsset = a
            lutBAsset = b
            if let hint = LUTInputColorSpace.detectHint(from: "\(a.title) \(b.title) \(urlA.lastPathComponent) \(urlB.lastPathComponent)") {
                inputSpace = hint
            }
            isLoading = false
        case .failure(let err):
            lutAAsset = nil
            lutBAsset = nil
            loadError = err.localizedDescription
            isLoading = false
        }
    }

    private func pickLocalPlate() {
        TroveFilePanel.beginChooseFile(
            title: TroveL10n.t("lut.stage.panel_pick_ref", fallback: "选择 LUT 预览测试参考图"),
            allowedContentTypes: [.png, .jpeg, .tiff, .heic, .bmp, .webP, .image]
        ) { url in
            guard !ICloudPlatformService.isDataless(path: url.path) else {
                onToast(TroveL10n.t("icloud.dataless.stub_notice", fallback: "所选文件仅存储在 iCloud 云端，请先下载后再使用"), .warning)
                return
            }
            referencePath = url.path
            referenceAssetId = nil
            referenceTitle = url.lastPathComponent
            didLinkReference = false
        }
    }

    private func loadLibraryPlates() {
        guard let lib = libHandle else { return }
        isLoadingPlates = true
        let filter = vaultFilter
        Task.detached(priority: .userInitiated) {
            var out: [LibraryImageCandidate] = []
            let allowed: Set<String> = ["jpg", "jpeg", "png", "webp", "heic", "tif", "tiff"]
            if let q = lib.runQueryV2(q: filter.queryArg, sort: "mtime_desc") {
                let cap = min(q.total, 200)
                for pos in 0..<cap {
                    if out.count >= 24 { break }
                    guard let idx = q.itemIdx(at: pos),
                          let brief = lib.itemBrief(itemIdx: idx),
                          filter.isAllowed(brief: brief),
                          allowed.contains(brief.ext.lowercased()),
                          let path = lib.originalPath(itemIdx: idx),
                          !path.isEmpty,
                          !ICloudPlatformService.isDataless(path: path),
                          FileManager.default.fileExists(atPath: path)
                    else { continue }
                    let id = lib.itemId(itemIdx: idx) ?? brief.id
                    out.append(LibraryImageCandidate(
                        id: id,
                        itemIdx: idx,
                        title: brief.name.isEmpty ? URL(fileURLWithPath: path).lastPathComponent : brief.name,
                        path: path
                    ))
                }
            }
            let finalPlates = out
            await MainActor.run {
                libraryPlates = finalPlates
                isLoadingPlates = false
            }
        }
    }

    private func recordLUTReferenceLink() {
        guard isWritable else {
            onToast(readOnlyReason, .warning)
            return
        }
        guard let lib = libHandle, !lutAId.isEmpty else { return }
        isLinkingReference = true
        let targetRefId = referenceAssetId
        let aId = lutAId
        let bId = lutBId
        let splitVal = splitPosition
        let intA = intensityA
        let intB = intensityB
        let spaceStr = inputSpace.rawValue
        let interpStr = interpMode.rawValue
        let jDir = journalDir
        let targetQueue = writeQueue ?? DispatchQueue.global(qos: .userInitiated)

        targetQueue.async {
            var meta: [String: Any] = [
                "source": "dual_lut_compare",
                "split_position": splitVal,
                "intensity_a": intA,
                "intensity_b": intB,
                "input_color_space": spaceStr,
                "interpolation": interpStr,
            ]
            if let refId = targetRefId, !refId.isEmpty {
                meta["plate_asset_id"] = refId
            }
            let metaJSON: String = {
                guard let data = try? JSONSerialization.data(withJSONObject: meta, options: []),
                      let s = String(data: data, encoding: .utf8)
                else { return "{}" }
                return s
            }()

            var okCount = 0
            if let refId = targetRefId, !refId.isEmpty {
                if lib.runActionOK(
                    name: "asset.link",
                    params: ["src_id": aId, "dst_id": refId, "link_kind": "lut_reference", "meta_json": metaJSON],
                    journalDir: jDir
                ) != nil {
                    okCount += 1
                }
                if !bId.isEmpty && bId != aId && bId != refId {
                    if lib.runActionOK(
                        name: "asset.link",
                        params: ["src_id": bId, "dst_id": refId, "link_kind": "lut_reference", "meta_json": metaJSON],
                        journalDir: jDir
                    ) != nil {
                        okCount += 1
                    }
                }
            } else if !bId.isEmpty && bId != aId {
                if lib.runActionOK(
                    name: "asset.link",
                    params: ["src_id": aId, "dst_id": bId, "link_kind": "lut_reference", "meta_json": metaJSON],
                    journalDir: jDir
                ) != nil {
                    okCount += 1
                }
            }

            let linked = okCount > 0
            DispatchQueue.main.async {
                isLinkingReference = false
                if linked {
                    didLinkReference = true
                    onToast(TroveL10n.t("compare.lut.toast.link_success", fallback: "已记录 lut_reference 调色参考关联"), .success)
                } else {
                    onToast(TroveL10n.t("compare.lut.toast.link_failed", fallback: "记录 lut_reference 关联失败，请检查库写权限"), .error)
                }
            }
        }
    }
}
