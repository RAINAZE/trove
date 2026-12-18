import AppKit
import Combine
import Foundation
import ImageIO
import Metal
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Metal Split-Wipe 3D LUT Preview Surface

private struct LUTStageUniformsGPU {
    var viewportSize: SIMD2<Float>
    var sourceSize: SIMD2<Float>
    var domainMinIntensity: SIMD4<Float> // xyz = domainMin, w = intensity
    var domainMaxSize: SIMD4<Float>      // xyz = domainMax, w = lutSize
    var splitPosition: Float
    var splitEnabled: Int32
    var bypass: Int32
    var interpMode: Int32                // 0 = tetrahedral, 1 = trilinear
    var inputSpace: Int32                // LUTInputColorSpace.rawValue
    var logDirection: Int32              // LUTLogPipelineDirection.rawValue
    var elZoneEnabled: Int32 = 0
    var _pad1: Int32 = 0
}

final class LUTGradePipelineCache: @unchecked Sendable {
    static let shared = LUTGradePipelineCache()

    final class DeviceBundle {
        let device: MTLDevice
        let commandQueue: MTLCommandQueue?
        let library: MTLLibrary?
        let pipelineState: MTLRenderPipelineState?
        let sampler: MTLSamplerState?
        let compileError: String?

        init(device: MTLDevice, mslSource: String) {
            self.device = device
            self.commandQueue = device.makeCommandQueue()
            self.sampler = TroveStageMetalHelpers.makeLinearClampSampler(device: device, includeR: true)
            do {
                let lib = try device.makeLibrary(source: mslSource, options: nil)
                self.library = lib
                let pso = TroveStageMetalHelpers.makeRenderPipeline(
                    device: device,
                    library: lib,
                    fragmentName: "lut_fs"
                )
                self.pipelineState = pso
                if pso == nil {
                    let msg = "[LUTGradeStageView] Metal PSO creation returned nil for fragment 'lut_fs'"
                    self.compileError = msg
                    fputs("\(msg)\n", stderr)
                    TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
                } else {
                    self.compileError = nil
                }
            } catch {
                let msg = "[LUTGradeStageView] Metal shader compile failed: \(error.localizedDescription)"
                self.library = nil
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

final class LUTGradeMetalNSView: NSView {
    nonisolated static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct LUTUniforms {
        float2 viewportSize;
        float2 sourceSize;
        float4 domainMinIntensity;
        float4 domainMaxSize;
        float  splitPosition;
        int    splitEnabled;
        int    bypass;
        int    interpMode;
        int    inputSpace;
        int    logDirection;
        int    elZoneEnabled;
        int    _pad1;
    };

    \(TroveStageMetalHelpers.fullscreenQuadVertexMSL)
    \(RenderColorSpace.mslColorScienceHelpers)
    \(LutWallRenderer.tetrahedralAndLogMSL)
    \(MetalScopeEngine.elZoneMSL)

    fragment float4 lut_fs(
        TroveStageQuadVSOut in [[stage_in]],
        constant LUTUniforms& u [[buffer(0)]],
        texture2d<float> srcTex [[texture(0)]],
        texture3d<float> lutTex [[texture(1)]],
        sampler samp [[sampler(0)]]
    ) {
        float2 vp = max(u.viewportSize, float2(1.0));
        float2 src = max(u.sourceSize, float2(1.0));
        float2 fragPx = in.uv * vp;

        float scale = min(vp.x / src.x, vp.y / src.y);
        float2 drawSize = src * scale;
        float2 origin = (vp - drawSize) * 0.5;
        float2 imgUV = (fragPx - origin) / max(drawSize, float2(1.0));

        if (imgUV.x < 0.0 || imgUV.x > 1.0 || imgUV.y < 0.0 || imgUV.y > 1.0) {
            return float4(0.055, 0.055, 0.065, 1.0);
        }

        float4 orig = srcTex.sample(samp, imgUV);
        bool showOriginal = (u.bypass != 0) || (u.splitEnabled != 0 && imgUV.x < u.splitPosition);

        float3 srgbColor = orig.rgb;
        if (!showOriginal && u.domainMaxSize.w >= 2.0) {
            srgbColor = evalLUT3DManaged(
                orig.rgb,
                u.domainMinIntensity.xyz,
                u.domainMaxSize.xyz,
                u.domainMaxSize.w,
                u.domainMinIntensity.w,
                u.inputSpace,
                u.interpMode,
                u.logDirection,
                lutTex,
                samp
            );
        }

        // Convert sRGB/Rec.709 stage output accurately into Display P3 OETF for `.bgra8Unorm` Display P3 layer
        // (eliminates ~25% oversaturation caused by writing sRGB code values directly to a Display P3 surface).
        float3 color = troveSRGBEncodedToDisplayP3Encoded(srgbColor);
        if (u.elZoneEnabled != 0) {
            color = troveELZoneFalseColorEncodedP3(color);
        }

        // Crisp 2px split divider hairline aligned strictly to image-space splitPosition
        float splitPxX = origin.x + u.splitPosition * drawSize.x;
        if (u.splitEnabled != 0 && u.bypass == 0 && abs(fragPx.x - splitPxX) < 1.25) {
            color = float3(1.0, 1.0, 1.0);
        }

        return float4(color, 1.0);
    }
    """

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var sampler: MTLSamplerState?
    private let renderer: LutWallRenderer?
    private let usesSharedRenderer: Bool

    private var activeLUTEntry: LutWallRenderer.CachedLUTEntry? = nil
    private var activeLUTKey: String = ""
    private var activeRefTex: MTLTexture? = nil
    private var ownsActiveRefTex: Bool = false
    private var appliedReferencePath: String? = "__uninitialized__"
    private var refDecodeGeneration: UInt64 = 0

    private var intensity: Float = 1.0
    private var splitPosition: Float = 0.5
    private var splitEnabled: Bool = true
    private var bypass: Bool = false
    private var interpMode: LUTInterpolationMode = .tetrahedral
    private var inputSpace: LUTInputColorSpace = .sRGB
    private var logDirection: LUTLogPipelineDirection = .encodeRefToLog
    private var elZoneEnabled: Bool = false
    private var lastScopeMode: MetalScopeMode = .off
    weak var scopeController: MetalScopeSurfaceController? = nil
    private var needsRender: Bool = false
    private var renderScheduled: Bool = false
    private var lastReportedSourceSize: CGSize = .zero

    var onSourceSizeChanged: ((CGSize) -> Void)?

    private let refDecodeQueue = DispatchQueue(label: "com.trove.lut.stage.ref.decode", qos: .userInitiated)

    init(frame frameRect: NSRect, sharedRenderer: LutWallRenderer?) {
        let resolvedDevice = sharedRenderer?.device ?? TroveMetalCapabilities.sharedDevice
        self.device = resolvedDevice
        if let resolvedDevice {
            let cached = LUTGradePipelineCache.shared.bundle(for: resolvedDevice, mslSource: Self.mslSource)
            self.commandQueue = cached.commandQueue
            self.pipelineState = cached.pipelineState
            self.sampler = cached.sampler
        } else {
            self.commandQueue = nil
        }
        if let sharedRenderer {
            self.renderer = sharedRenderer
            self.usesSharedRenderer = true
        } else if let resolvedDevice {
            self.renderer = LutWallRenderer(device: resolvedDevice, maxEntries: 8, maxMemoryBytes: 16 * 1024 * 1024)
            self.usesSharedRenderer = false
        } else {
            self.renderer = nil
            self.usesSharedRenderer = false
        }
        super.init(frame: frameRect)
        wantsLayer = true
        setupPipeline()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        TroveStageMetalHelpers.makeCAMetalLayer(device: device, pixelFormat: .bgra8Unorm, colorSpaceName: CGColorSpace.displayP3)
    }

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    private func setupPipeline() {
        guard let device else { return }
        if let ml = metalLayer {
            ml.device = device
            ml.colorspace = RenderColorSpace.displayP3
        }
        if let builtIn = renderer?.sharedReferenceTexture() {
            activeRefTex = builtIn
            ownsActiveRefTex = false
            reportSourceSizeIfChanged(builtIn)
        }
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
        scheduleRender()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let ml = metalLayer {
            ml.colorspace = RenderColorSpace.displayP3
        }
        updateDrawableSize()
        scheduleRender()
    }

    private func updateDrawableSize() {
        TroveStageMetalHelpers.syncDrawableSize(of: metalLayer, in: self)
    }

    /// Single coalesced state sync called once per SwiftUI update — eliminates 6× synchronous `nextDrawable()` stalls.
    func syncState(
        lutAsset: LUT3DAsset?,
        lutKey: String,
        referencePath: String?,
        intensity: Float,
        splitPosition: Float,
        splitEnabled: Bool,
        bypass: Bool,
        interpMode: LUTInterpolationMode,
        inputSpace: LUTInputColorSpace,
        logDirection: LUTLogPipelineDirection,
        elZoneEnabled: Bool,
        scopeMode: MetalScopeMode,
        scopeController: MetalScopeSurfaceController?
    ) {
        var changed = false
        self.scopeController = scopeController

        if abs(self.intensity - intensity) > 0.0001 {
            self.intensity = intensity
            changed = true
        }
        if abs(self.splitPosition - splitPosition) > 0.0001 {
            self.splitPosition = splitPosition
            changed = true
        }
        if self.splitEnabled != splitEnabled {
            self.splitEnabled = splitEnabled
            changed = true
        }
        if self.bypass != bypass {
            self.bypass = bypass
            changed = true
        }
        if self.interpMode != interpMode {
            self.interpMode = interpMode
            changed = true
        }
        if self.inputSpace != inputSpace {
            self.inputSpace = inputSpace
            changed = true
        }
        if self.logDirection != logDirection {
            self.logDirection = logDirection
            changed = true
        }
        if self.elZoneEnabled != elZoneEnabled {
            self.elZoneEnabled = elZoneEnabled
            changed = true
        }
        if self.lastScopeMode != scopeMode {
            self.lastScopeMode = scopeMode
            if scopeMode != .off { changed = true }
        }

        if let renderer {
            if let lutAsset {
                if activeLUTEntry?.asset != lutAsset || activeLUTKey != lutKey {
                    activeLUTEntry = try? renderer.storeAsset(lutAsset, forKey: lutKey, include2DSlice: false)
                    activeLUTKey = lutKey
                    changed = true
                }
            } else if activeLUTEntry != nil {
                activeLUTEntry = nil
                activeLUTKey = ""
                changed = true
            }
        }

        if appliedReferencePath != referencePath {
            appliedReferencePath = referencePath
            loadReferenceAsync(path: referencePath)
            changed = true
        }

        if changed {
            scheduleRender()
        }
    }

    private func loadReferenceAsync(path: String?) {
        refDecodeGeneration &+= 1
        let targetGen = refDecodeGeneration

        guard let renderer else { return }
        guard let path, !path.isEmpty else {
            replaceLocalRefTextureIfOwned()
            if !usesSharedRenderer {
                renderer.resetReferenceToBuiltIn()
            }
            if let chart = renderer.sharedReferenceTexture() {
                if usesSharedRenderer && renderer.currentReferencePath != nil, let device {
                    // Shared renderer holds a custom wall ref, while user explicitly reset stage to built-in chart
                    refDecodeQueue.async { [weak self] in
                        let builtIn = LutWallRenderer.makeStudioColorChartTexture(device: device, width: 640, height: 420)
                        DispatchQueue.main.async {
                            guard let self, targetGen == self.refDecodeGeneration else { return }
                            self.replaceLocalRefTextureIfOwned()
                            self.activeRefTex = builtIn
                            self.ownsActiveRefTex = true
                            if let builtIn { self.reportSourceSizeIfChanged(builtIn) }
                            self.scheduleRender()
                        }
                    }
                    return
                }
                activeRefTex = chart
                ownsActiveRefTex = false
                reportSourceSizeIfChanged(chart)
                scheduleRender()
            }
            return
        }

        // Fast path: reuse shared renderer's already-resident texture if path matches!
        if renderer.currentReferencePath == path, let sharedTex = renderer.sharedReferenceTexture() {
            replaceLocalRefTextureIfOwned()
            activeRefTex = sharedTex
            ownsActiveRefTex = false
            reportSourceSizeIfChanged(sharedTex)
            scheduleRender()
            return
        }

        guard !ICloudPlatformService.isDataless(path: path), let dev = device else { return }
        refDecodeQueue.async { [weak self] in
            let decoded = LutWallRenderer.loadImageTexture(atPath: path, maxPixelSize: 1600, device: dev)
            DispatchQueue.main.async {
                guard let self else {
                    _ = decoded?.setPurgeableState(.empty)
                    return
                }
                guard targetGen == self.refDecodeGeneration else {
                    _ = decoded?.setPurgeableState(.empty)
                    return
                }
                if let decoded {
                    self.replaceLocalRefTextureIfOwned()
                    self.activeRefTex = decoded
                    self.ownsActiveRefTex = true
                    self.reportSourceSizeIfChanged(decoded)
                    self.scheduleRender()
                }
            }
        }
    }

    private func replaceLocalRefTextureIfOwned() {
        if ownsActiveRefTex, let old = activeRefTex {
            _ = old.setPurgeableState(.empty)
        }
        ownsActiveRefTex = false
    }

    private func reportSourceSizeIfChanged(_ tex: MTLTexture) {
        let sz = CGSize(width: tex.width, height: tex.height)
        guard sz != lastReportedSourceSize, sz.width > 0, sz.height > 0 else { return }
        lastReportedSourceSize = sz
        let cb = onSourceSizeChanged
        DispatchQueue.main.async {
            cb?(sz)
        }
    }

    func scheduleRender() {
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

    func releaseGPU() {
        refDecodeGeneration &+= 1
        activeLUTEntry = nil
        replaceLocalRefTextureIfOwned()
        activeRefTex = nil
        if !usesSharedRenderer {
            renderer?.releaseAll()
        }
    }

    private func renderNow() {
        guard let ml = metalLayer,
              let pipelineState,
              let commandQueue,
              let sampler,
              let srcTex = activeRefTex ?? renderer?.sharedReferenceTexture(),
              let lutEntry = activeLUTEntry
        else { return }
        reportSourceSizeIfChanged(srcTex)
        updateDrawableSize()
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
        let dMin = lutEntry.asset.domainMin
        let dMax = lutEntry.asset.domainMax
        var uniforms = LUTStageUniformsGPU(
            viewportSize: SIMD2<Float>(Float(ml.drawableSize.width), Float(ml.drawableSize.height)),
            sourceSize: SIMD2<Float>(Float(srcTex.width), Float(srcTex.height)),
            domainMinIntensity: SIMD4<Float>(dMin.x, dMin.y, dMin.z, intensity),
            domainMaxSize: SIMD4<Float>(dMax.x, dMax.y, dMax.z, Float(lutEntry.asset.size)),
            splitPosition: splitPosition,
            splitEnabled: splitEnabled ? 1 : 0,
            bypass: bypass ? 1 : 0,
            interpMode: interpMode.rawValue,
            inputSpace: inputSpace.rawValue,
            logDirection: logDirection.rawValue,
            elZoneEnabled: elZoneEnabled ? 1 : 0
        )
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<LUTStageUniformsGPU>.stride, index: 0)
        enc.setFragmentTexture(srcTex, index: 0)
        enc.setFragmentTexture(lutEntry.texture3D, index: 1)
        enc.setFragmentSamplerState(sampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()

        if let sc = scopeController, sc.mode != .off {
            let params = MetalScopeLUTParams(
                lutA: lutEntry.texture3D,
                domainMinA: dMin,
                domainMaxA: dMax,
                sizeA: Float(lutEntry.asset.size),
                intensityA: intensity,
                lutB: nil,
                domainMinB: .zero,
                domainMaxB: SIMD3<Float>(1, 1, 1),
                sizeB: 0,
                intensityB: 0,
                isDualOverlay: false,
                bypass: bypass,
                interpMode: interpMode.rawValue,
                inputSpace: inputSpace.rawValue,
                logDirection: logDirection.rawValue
            )
            sc.updateFrameSource(texture: srcTex, encoding: .encodedSRGB, isHDR: false, lutParams: params)
        }
    }

    deinit {
        replaceLocalRefTextureIfOwned()
        if !usesSharedRenderer {
            renderer?.releaseAll()
        }
    }
}

private struct LUTGradeMetalRepresentable: NSViewRepresentable {
    let lutAsset: LUT3DAsset?
    let lutKey: String
    let referenceImagePath: String?
    let sharedRenderer: LutWallRenderer?
    let intensity: Float
    let splitPosition: Float
    let splitEnabled: Bool
    let bypass: Bool
    let interpMode: LUTInterpolationMode
    let inputSpace: LUTInputColorSpace
    let logDirection: LUTLogPipelineDirection
    let elZoneEnabled: Bool
    let scopeMode: MetalScopeMode
    let scopeController: MetalScopeSurfaceController
    let onSourceSizeChanged: (CGSize) -> Void

    func makeNSView(context: Context) -> LUTGradeMetalNSView {
        let v = LUTGradeMetalNSView(frame: .zero, sharedRenderer: sharedRenderer)
        v.onSourceSizeChanged = onSourceSizeChanged
        v.syncState(
            lutAsset: lutAsset,
            lutKey: lutKey,
            referencePath: referenceImagePath,
            intensity: intensity,
            splitPosition: splitPosition,
            splitEnabled: splitEnabled,
            bypass: bypass,
            interpMode: interpMode,
            inputSpace: inputSpace,
            logDirection: logDirection,
            elZoneEnabled: elZoneEnabled,
            scopeMode: scopeMode,
            scopeController: scopeController
        )
        return v
    }

    func updateNSView(_ nsView: LUTGradeMetalNSView, context: Context) {
        nsView.onSourceSizeChanged = onSourceSizeChanged
        nsView.syncState(
            lutAsset: lutAsset,
            lutKey: lutKey,
            referencePath: referenceImagePath,
            intensity: intensity,
            splitPosition: splitPosition,
            splitEnabled: splitEnabled,
            bypass: bypass,
            interpMode: interpMode,
            inputSpace: inputSpace,
            logDirection: logDirection,
            elZoneEnabled: elZoneEnabled,
            scopeMode: scopeMode,
            scopeController: scopeController
        )
    }

    static func dismantleNSView(_ nsView: LUTGradeMetalNSView, coordinator: ()) {
        nsView.releaseGPU()
    }
}

private final class LUTStageHostWindowRef: ObservableObject, @unchecked Sendable {
    weak var window: NSWindow?
}

private struct LUTStageWindowAccessor: NSViewRepresentable {
    let windowRef: LUTStageHostWindowRef

    func makeNSView(context: Context) -> TroveSafeWindowObserverView {
        let view = TroveSafeWindowObserverView(frame: .zero)
        view.onWindowChanged = { [weak windowRef] win in
            windowRef?.window = win
        }
        return view
    }

    func updateNSView(_ nsView: TroveSafeWindowObserverView, context: Context) {
        nsView.onWindowChanged = { [weak windowRef] win in
            windowRef?.window = win
        }
        let liveWin = nsView.liveWindow
        if windowRef.window !== liveWin {
            windowRef.window = liveWin
        }
    }

    static func dismantleNSView(_ nsView: TroveSafeWindowObserverView, coordinator: ()) {
        nsView.teardownObserver()
    }
}

/// Manages the local Space / B hold-to-bypass `NSEvent` monitor cleanly across appear/disappear lifecycle.
@MainActor
private final class LUTBypassMonitorController: ObservableObject {
    private let keyMonitor = TroveLocalKeyMonitor()
    private var resignKeyObserver: NSObjectProtocol? = nil

    func install(
        hostWindowRef: LUTStageHostWindowRef,
        onHoldChanged: @escaping @MainActor (Bool) -> Void
    ) {
        teardown()
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { note in
            Task { @MainActor in
                if let win = hostWindowRef.window, (note.object as? NSWindow) === win {
                    onHoldChanged(false)
                }
            }
        }
        keyMonitor.attach(mask: [.keyDown, .keyUp]) { event in
            // Only intercept when our hosting window is the active key window (never Settings, panels, or sheets).
            guard let eventWin = event.window,
                  eventWin.isKeyWindow,
                  !(eventWin is NSPanel),
                  eventWin.attachedSheet == nil,
                  let ownWin = hostWindowRef.window,
                  eventWin === ownWin
            else {
                return event
            }

            // Ignore shortcuts with modifiers (⌘C, ⌥Space, etc.)
            let mods = event.modifierFlags.intersection([.command, .control, .option])
            guard mods.isEmpty else { return event }

            // Never hijack keystrokes while typing into any text input
            if ClipboardService.isTextInputFirstResponder() || TroveLocalKeyMonitor.isTextInputFocused(in: eventWin) {
                return event
            }

            let isSpace = (event.keyCode == 49)
            let isB = (event.keyCode == 11) || (event.charactersIgnoringModifiers?.lowercased() == "b")
            guard isSpace || isB else { return event }

            if event.type == .keyDown {
                onHoldChanged(true)
            } else if event.type == .keyUp {
                onHoldChanged(false)
            }
            return nil
        }
    }

    func teardown() {
        keyMonitor.detach()
        if let obs = resignKeyObserver {
            NotificationCenter.default.removeObserver(obs)
            resignKeyObserver = nil
        }
    }
}

// MARK: - Phase 3 Interactive 3D LUT Grade Stage View

struct LUTGradeStageView: View {
    /// P0-06 self-test hook for `TroveVerify` to assert non-nil Metal PSO compilation with explicit error diagnostics.
    nonisolated static func verifyMetalPipeline(device: MTLDevice? = TroveMetalCapabilities.sharedDevice) -> (ok: Bool, error: String?) {
        guard let dev = device else { return (false, "No MTLDevice available") }
        let bundle = LUTGradePipelineCache.shared.bundle(for: dev, mslSource: LUTGradeMetalNSView.mslSource)
        let ok = (bundle.pipelineState != nil && bundle.sampler != nil && bundle.commandQueue != nil)
        return (ok, bundle.compileError ?? (ok ? nil : "LUTGradeStageView PSO bundle incomplete"))
    }
    let lutURL: URL
    let title: String
    let lutLensState: LUTLensState?
    let sharedRenderer: LutWallRenderer?
    var onToast: ((String, ToastSeverity) -> Void)? = nil

    @StateObject private var bypassMonitor = LUTBypassMonitorController()
    @StateObject private var hostWindowRef = LUTStageHostWindowRef()
    @StateObject private var stageWindowRef = StageHostWindowRef()
    @StateObject private var scopeController = MetalScopeSurfaceController()
    @StateObject private var scopeShortcutMonitor = StageScopeShortcutMonitor()

    @ViewState private var lutAsset: LUT3DAsset? = nil
    @ViewState private var loadError: String? = nil
    @ViewState private var isLoading: Bool = true
    @ViewState private var referenceImagePath: String? = nil
    @ViewState private var intensity: Double = 1.0
    @ViewState private var splitPosition: Double = 0.5
    @ViewState private var splitEnabled: Bool = true
    @ViewState private var bypass: Bool = false
    @ViewState private var isHoldBypassing: Bool = false
    @ViewState private var interpMode: LUTInterpolationMode = .tetrahedral
    @ViewState private var inputSpace: LUTInputColorSpace = .sRGB
    @ViewState private var logDirection: LUTLogPipelineDirection = .encodeRefToLog
    @ViewState private var sourcePixelSize: CGSize = CGSize(width: 640, height: 420)
    @ViewState private var isExporting: Bool = false
    @ViewState private var loadTask: Task<Void, Never>? = nil

    /// Backward-compatible initializer preserving `LUTGradeStageView(lutURL:title:onToast:)` while allowing
    /// optional `lutLensState` and `sharedRenderer` injection.
    init(
        lutURL: URL,
        title: String,
        lutLensState: LUTLensState? = nil,
        sharedRenderer: LutWallRenderer? = nil,
        onToast: ((String, ToastSeverity) -> Void)? = nil
    ) {
        self.lutURL = lutURL
        self.title = title
        self.lutLensState = lutLensState
        self.sharedRenderer = sharedRenderer
        self.onToast = onToast
        self._referenceImagePath = ViewState(wrappedValue: lutLensState?.referenceSource.filePath)
        self._intensity = ViewState(wrappedValue: lutLensState?.intensity ?? 1.0)
    }

    /// Context-based initializer for Wave 2 Lightbox integration (callable as `LUTGradeStageView(context:)`).
    init(
        context: AssetStageContext,
        lutLensState: LUTLensState? = nil,
        sharedRenderer: LutWallRenderer? = nil,
        onToast: ((String, ToastSeverity) -> Void)? = nil
    ) {
        let url = URL(fileURLWithPath: context.originalPath ?? "")
        self.init(
            lutURL: url,
            title: context.name,
            lutLensState: lutLensState,
            sharedRenderer: sharedRenderer,
            onToast: onToast
        )
    }

    private var effectiveBypass: Bool {
        bypass || isHoldBypassing
    }

    private func formatSpecBadge(for asset: LUT3DAsset) -> String {
        switch asset.sourceKind {
        case .cube3D:
            return "\(asset.size)×\(asset.size)×\(asset.size) 3D LUT"
        case .cube1D:
            let orig = asset.source1DSize ?? asset.size
            return "1D (\(orig)) → \(asset.size)³ LUT"
        case .autodesk3DL:
            return "\(asset.size)×\(asset.size)×\(asset.size) .3dl"
        case .adobeLook:
            return "\(asset.size)×\(asset.size)×\(asset.size) .look"
        }
    }

    private static func aspectFitRect(sourceSize: CGSize, in containerSize: CGSize) -> CGRect {
        let sw = max(1.0, sourceSize.width)
        let sh = max(1.0, sourceSize.height)
        let cw = max(1.0, containerSize.width)
        let ch = max(1.0, containerSize.height)
        let scale = min(cw / sw, ch / sh)
        let dw = sw * scale
        let dh = sh * scale
        return CGRect(x: (cw - dw) * 0.5, y: (ch - dh) * 0.5, width: dw, height: dh)
    }

    var body: some View {
        VStack(spacing: 12) {
            headerBar
            canvasStage
            bottomControlsBar
        }
        .padding(20)
        .frame(maxWidth: 960, maxHeight: 700)
        .troveDarkStageGlassCard(cornerRadius: 18, interactive: false)
        .shadow(color: TroveGlassTokens.panelShadow, radius: 24, y: 10)
        .background(
            ZStack {
                LUTStageWindowAccessor(windowRef: hostWindowRef)
                StageHostWindowAccessor(ref: stageWindowRef) { win in
                    scopeShortcutMonitor.hostWindow = win
                }
            }
            .allowsHitTesting(false)
        )
        .onAppear {
            if let lens = lutLensState {
                if referenceImagePath != lens.referenceSource.filePath {
                    referenceImagePath = lens.referenceSource.filePath
                }
                if abs(intensity - lens.intensity) >= 0.005 {
                    intensity = lens.intensity
                }
            }
            loadLUT()
            bypassMonitor.install(hostWindowRef: hostWindowRef) { holding in
                isHoldBypassing = holding
            }
            scopeShortcutMonitor.hostWindow = stageWindowRef.window ?? hostWindowRef.window ?? NSApp.keyWindow
            scopeShortcutMonitor.attach(scopeController: scopeController)
        }
        .onReceive(
            (lutLensState?.$intensity.eraseToAnyPublisher())
                ?? Empty<Double, Never>().eraseToAnyPublisher()
        ) { nextIntensity in
            if abs(intensity - nextIntensity) >= 0.005 {
                intensity = nextIntensity
            }
        }
        .onReceive(
            (lutLensState?.$referenceSource.eraseToAnyPublisher())
                ?? Empty<LUTReferenceSource, Never>().eraseToAnyPublisher()
        ) { nextSource in
            let nextPath = nextSource.filePath
            if referenceImagePath != nextPath {
                referenceImagePath = nextPath
            }
        }
        .troveOnChange(of: intensity) { _, nextIntensity in
            if let lens = lutLensState, abs(lens.intensity - nextIntensity) >= 0.005 {
                lens.intensity = nextIntensity
            }
        }
        .troveOnChange(of: lutURL) { _, _ in loadLUT() }
        .onReceive(NotificationCenter.default.publisher(for: .troveLightboxEscapePressed)) { note in
            guard let box = note.object as? LightboxEscapeConsumeBox, !box.consumed else { return }
            if scopeController.mode != .off || scopeController.elZoneEnabled {
                scopeController.mode = .off
                scopeController.elZoneEnabled = false
                box.consumed = true
            } else if bypass {
                bypass = false
                box.consumed = true
            }
        }
        .onDisappear {
            loadTask?.cancel()
            isHoldBypassing = false
            bypassMonitor.teardown()
            scopeShortcutMonitor.detach()
            scopeController.releaseGPU()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "camera.filters")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text(lutAsset?.title ?? (title.isEmpty ? lutURL.deletingPathExtension().lastPathComponent : title))
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if let asset = lutAsset {
                        TroveStageBadge(text: formatSpecBadge(for: asset), tint: .orange, tintedFill: true, monospaced: true).equatable()
                        TroveStageBadge(
                            text: String(format: "Domain [%.1f..%.1f]", asset.domainMin.x, asset.domainMax.x),
                            tint: .secondary,
                            tintedFill: true,
                            monospaced: true
                        ).equatable()
                    }
                    if let ref = referenceImagePath {
                        TroveStageBadge(text: URL(fileURLWithPath: ref).lastPathComponent, tint: .cyan, tintedFill: true, monospaced: true).equatable()
                    } else {
                        TroveStageBadge(
                            text: TroveL10n.t("lut.stage.builtin_chart_badge", fallback: "内置色卡"),
                            tint: .secondary,
                            tintedFill: true,
                            monospaced: true
                        ).equatable()
                    }
                }
            }

            Spacer(minLength: 6)

            Button {
                pickReferenceImage()
            } label: {
                Label(TroveL10n.t("lut.stage.pick_ref", fallback: "更换测试图…"), systemImage: "photo")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)

            if referenceImagePath != nil {
                Button {
                    referenceImagePath = nil
                    lutLensState?.resetToBuiltInChart()
                } label: {
                    Text(TroveL10n.t("lut.stage.reset_chart", fallback: "恢复色卡"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
            }

            // Copy Graded Image button (note: ⌘C in Lightbox copies the LUT asset file, so never advertise ⌘C here)
            Button {
                copyGradedImage()
            } label: {
                Label(TroveL10n.t("lut.stage.copy_graded_image", fallback: "复制调色图"), systemImage: "photo.on.rectangle.angled")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .disabled(lutAsset == nil || isExporting)
            .help(
                TroveL10n.t("lut.stage.copy_graded_image_tip", fallback: "将当前强度调色后的参考图复制为图像")
                    .replacingOccurrences(of: "（⌘C）", with: "")
                    .replacingOccurrences(of: " (⌘C)", with: "")
                    .replacingOccurrences(of: "(⌘C)", with: "")
            )

            // Export / Copy Outbound Menu (Export Graded PNG, Export Baked .cube, Copy Path, Copy Params)
            Menu {
                Button { exportGradedPNG() } label: {
                    Label(TroveL10n.t("lut.stage.export_png", fallback: "导出调色后 PNG…"), systemImage: "square.and.arrow.up")
                }
                .disabled(lutAsset == nil || isExporting)

                Button { exportBakedCube() } label: {
                    Label(
                        TroveL10n.f("lut.stage.export_baked_cube", fallback: "导出烘焙 .cube（%d%% 强度）…", Int((intensity * 100).rounded())),
                        systemImage: "cube"
                    )
                }
                .disabled(lutAsset == nil || isExporting)

                Divider()

                Button { copyLUTPath() } label: {
                    Label(TroveL10n.t("lut.stage.copy_path", fallback: "复制路径"), systemImage: "doc.on.doc")
                }

                Button { copyLUTParams() } label: {
                    Label(TroveL10n.t("lut.stage.copy_params", fallback: "复制参数"), systemImage: "slider.horizontal.3")
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.and.arrow.up").font(.caption2.weight(.semibold))
                    Text(TroveL10n.t("lut.stage.export_menu", fallback: "导出")).font(.caption.weight(.semibold))
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.accentColor, in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private var canvasStage: some View {
        ZStack {
            Color(red: 0.055, green: 0.055, blue: 0.065)

            if isLoading {
                ProgressView(TroveL10n.t("lut.stage.loading", fallback: "正在解析 3D LUT…"))
                    .controlSize(.large)
                    .tint(.white)
                    .foregroundStyle(.white)
            } else if let loadError {
                TroveEmptyStateCard(systemImage: "exclamationmark.triangle.fill", title: loadError, tint: .orange)
            } else {
                GeometryReader { geo in
                    let imgRect = Self.aspectFitRect(sourceSize: sourcePixelSize, in: geo.size)
                    ZStack {
                        LUTGradeMetalRepresentable(
                            lutAsset: lutAsset,
                            lutKey: lutURL.path,
                            referenceImagePath: referenceImagePath,
                            sharedRenderer: sharedRenderer,
                            intensity: Float(intensity),
                            splitPosition: Float(splitPosition),
                            splitEnabled: splitEnabled,
                            bypass: effectiveBypass,
                            interpMode: interpMode,
                            inputSpace: inputSpace,
                            logDirection: logDirection,
                            elZoneEnabled: scopeController.elZoneEnabled,
                            scopeMode: scopeController.mode,
                            scopeController: scopeController,
                            onSourceSizeChanged: { sourcePixelSize = $0 }
                        )

                        if splitEnabled && !effectiveBypass {
                            let rawX = imgRect.minX + imgRect.width * CGFloat(splitPosition)
                            let handleX = max(imgRect.minX + 12, min(imgRect.maxX - 12, rawX))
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
                            .position(x: handleX, y: imgRect.midY)
                            .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { val in
                                guard splitEnabled, !effectiveBypass else { return }
                                let f = Double((val.location.x - imgRect.minX) / max(1.0, imgRect.width))
                                splitPosition = max(0.02, min(0.98, f))
                            }
                    )
                }
                .overlay(alignment: .topLeading) {
                    if splitEnabled || effectiveBypass {
                        Text(TroveL10n.t("lut.stage.before_badge", fallback: "Before · 原图"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(Color.black.opacity(0.60), in: Capsule())
                            .padding(10)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if !effectiveBypass {
                        Text(TroveL10n.f("lut.stage.after_badge", fallback: "After · %d%%", Int((intensity * 100).rounded())))
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(Color.black.opacity(0.60), in: Capsule())
                            .padding(10)
                    }
                }
                .overlay {
                    MetalScopeOverlayHUD(controller: scopeController, alignment: .bottomLeading)
                }
            }
        }
        .frame(minHeight: 320, maxHeight: 540)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.75)
        )
    }

    private var bottomControlsBar: some View {
        let controlsRow = HStack(spacing: 10) {
            Button { splitEnabled.toggle() } label: {
                Label(
                    TroveL10n.t("lut.stage.split_compare", fallback: "卷帘对比"),
                    systemImage: "rectangle.lefthalf.inset.filled.arrow.left"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(splitEnabled ? Color.white : Color.primary.opacity(0.82))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    splitEnabled ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)

            if splitEnabled {
                HStack(spacing: 5) {
                    Text(TroveL10n.t("lut.stage.split_label", fallback: "分割"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Slider(value: $splitPosition, in: 0.02...0.98)
                        .controlSize(.mini)
                        .frame(width: 88)
                }
            }

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            Picker("", selection: $interpMode) {
                ForEach(LUTInterpolationMode.allCases) { m in
                    Text(m.shortLabel).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 112)
            .help(TroveL10n.t("lut.color.interp_help", fallback: "四面体 (Tetrahedral) 行业标准 3D LUT 精确插值 / 三线性插值"))

            Picker("", selection: $inputSpace) {
                ForEach(LUTInputColorSpace.allCases) { sp in
                    Text(sp.shortLabel).tag(sp)
                }
            }
            .pickerStyle(.menu)
            .frame(width: 100)
            .help(TroveL10n.t("lut.color.input_space_help", fallback: "输入色彩管理：支持标准 sRGB 及 S-Log3 / C-Log2 / Apple Log / V-Log 转换"))

            if inputSpace != .sRGB {
                Picker("", selection: $logDirection) {
                    ForEach(LUTLogPipelineDirection.allCases) { dir in
                        Text(dir.label).tag(dir)
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 120)
            }

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            HStack(spacing: 6) {
                Text(TroveL10n.t("lut.control.intensity", fallback: "强度"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                Slider(value: $intensity, in: 0...1)
                    .controlSize(.small)
                    .frame(width: 104)
                Text("\(Int((intensity * 100).rounded()))%")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.orange)
                    .frame(minWidth: 36, alignment: .trailing)
            }

            Menu {
                Button {
                    scopeController.mode = (scopeController.mode == .lumaWaveform) ? .off : .lumaWaveform
                } label: {
                    Label("\(TroveL10n.t("scope.mode.waveform", fallback: "Waveform")) (⌥W)", systemImage: scopeController.mode == .lumaWaveform ? "checkmark" : "waveform.path.ecg")
                }
                Button {
                    scopeController.mode = (scopeController.mode == .rgbParade) ? .off : .rgbParade
                } label: {
                    Label("\(TroveL10n.t("scope.mode.parade", fallback: "RGB Parade")) (⌥P)", systemImage: scopeController.mode == .rgbParade ? "checkmark" : "chart.bar.xaxis")
                }
                Button {
                    scopeController.mode = (scopeController.mode == .vectorscope) ? .off : .vectorscope
                } label: {
                    Label("\(TroveL10n.t("scope.mode.vectorscope", fallback: "Vectorscope")) (⌥D)", systemImage: scopeController.mode == .vectorscope ? "checkmark" : "circle.circle")
                }
                Button {
                    scopeController.mode = (scopeController.mode == .cieChromaticity) ? .off : .cieChromaticity
                } label: {
                    Label("\(TroveL10n.t("scope.mode.cie", fallback: "CIE Chromaticity")) (⌥D)", systemImage: scopeController.mode == .cieChromaticity ? "checkmark" : "triangle")
                }
                if scopeController.mode != .off {
                    Divider()
                    Button(TroveL10n.t("lut.stage.scopes_off", fallback: "关闭示波器")) {
                        scopeController.mode = .off
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.caption2.weight(.semibold))
                    Text(scopeController.mode == .off ? TroveL10n.t("lut.stage.scopes_btn", fallback: "示波器") : scopeController.mode.shortLabel)
                        .font(.caption2.weight(.medium))
                }
                .foregroundStyle(scopeController.mode != .off ? Color.white : Color.primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(scopeController.mode != .off ? Color.cyan.opacity(0.84) : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(TroveL10n.t("lut.stage.scopes_help", fallback: "开启实时视频示波器：Waveform (⌥W) / RGB Parade (⌥P) / Vectorscope (⌥D)"))

            Spacer(minLength: 4)

            Button { bypass.toggle() } label: {
                Text(
                    effectiveBypass
                        ? TroveL10n.t("lut.stage.bypass_active", fallback: "原图 Bypass")
                        : TroveL10n.t("lut.stage.bypass_idle", fallback: "对比原图")
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(effectiveBypass ? Color.black : Color.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(effectiveBypass ? Color.orange : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(
                        effectiveBypass ? Color.orange.opacity(0.6) : TroveGlassTokens.darkStageBorder,
                        lineWidth: 0.5
                    )
                )
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("lut.stage.bypass_hold_tip", fallback: "按住 Space 或 B 键临时预览原图，点按锁定切换"))
        }

        return ViewThatFits(in: .horizontal) {
            controlsRow
            ScrollView(.horizontal, showsIndicators: false) {
                controlsRow
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(TroveGlassTokens.darkStageSurfaceFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5)
        )
    }

    private func loadLUT() {
        loadTask?.cancel()
        isLoading = true
        loadError = nil
        let url = lutURL
        if ICloudPlatformService.isDataless(path: url.path) {
            self.lutAsset = nil
            self.loadError = TroveL10n.t("icloud.dataless.stub_notice", fallback: "此文件目前仅存储在 iCloud 云端，请先下载原文件后再预览")
            self.isLoading = false
            return
        }
        loadTask = Task.detached(priority: .userInitiated) {
            do {
                let parsed = try LUT3DLoader.load(fromFileURL: url)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.lutAsset = parsed
                    if let hint = LUTInputColorSpace.detectHint(from: "\(parsed.title) \(url.lastPathComponent)") {
                        self.inputSpace = hint
                    } else {
                        self.inputSpace = .sRGB
                    }
                    self.isLoading = false
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.lutAsset = nil
                    self.loadError = error.localizedDescription
                    self.isLoading = false
                }
            }
        }
    }

    private func pickReferenceImage() {
        TroveFilePanel.beginChooseFile(
            title: TroveL10n.t("lut.stage.panel_pick_ref", fallback: "选择 LUT 预览测试参考图"),
            allowedContentTypes: [.png, .jpeg, .tiff, .heic, .bmp, .gif, .webP, .image]
        ) { url in
            if ICloudPlatformService.isDataless(path: url.path) {
                onToast?(
                    TroveL10n.t("icloud.dataless.stub_notice", fallback: "所选文件仅存储在 iCloud 云端，请先下载后再使用"),
                    .warning
                )
                return
            }
            let ext = AssetTaxonomy.normalizeExt(url.pathExtension)
            if LUTLensState.excludedHDRReferenceExtensions.contains(ext) {
                onToast?(
                    TroveL10n.t(
                        "lut.toast.hdr_ref_unsupported",
                        fallback: "HDR / EXR 浮点全景图不支持作为 8-bit LUT 测试底图，请选择常规 2D 图片"
                    ),
                    .warning
                )
                return
            }
            referenceImagePath = url.path
            lutLensState?.setCustomReferenceURL(url)
        }
    }

    // MARK: - Outbound Colorist Exports

    private func renderGradedImageOffMain(completion: @escaping @MainActor (CGImage?) -> Void) {
        guard let asset = lutAsset else {
            completion(nil)
            return
        }
        let refPath = referenceImagePath
        let currentIntensity = Float(intensity)
        let curInterp = interpMode
        let curSpace = inputSpace
        let curDir = logDirection
        let existingRenderer = sharedRenderer
        let lutPathKey = lutURL.path
        isExporting = true

        Task.detached(priority: .userInitiated) {
            let cgOut: CGImage? = {
                guard let dev = existingRenderer?.device ?? TroveMetalCapabilities.sharedDevice else { return nil }
                let worker = existingRenderer ?? LutWallRenderer(device: dev, maxEntries: 2, maxMemoryBytes: 8 * 1024 * 1024)
                defer {
                    if existingRenderer == nil {
                        worker.releaseAll()
                    }
                }
                guard let entry = try? worker.storeAsset(asset, forKey: lutPathKey, include2DSlice: false) else {
                    return nil
                }
                let srcTex: MTLTexture?
                var ownedTempRef = false
                if let refPath, !refPath.isEmpty, !ICloudPlatformService.isDataless(path: refPath) {
                    srcTex = LutWallRenderer.loadImageTexture(atPath: refPath, maxPixelSize: 4096, device: dev)
                    ownedTempRef = true
                } else {
                    if existingRenderer != nil && worker.currentReferencePath != nil {
                        let tempChartOwner = LutWallRenderer(device: dev, maxEntries: 1, maxMemoryBytes: 4 * 1024 * 1024)
                        let chart = tempChartOwner.sharedReferenceTexture()
                        let result = chart.flatMap {
                            worker.renderGradedCGImage(
                                srcTex: $0,
                                lutEntry: entry,
                                intensity: currentIntensity,
                                inputColorSpace: curSpace,
                                interpolationMode: curInterp,
                                logDirection: curDir
                            )
                        }
                        tempChartOwner.releaseAll()
                        return result
                    }
                    srcTex = worker.sharedReferenceTexture()
                }
                guard let srcTex else { return nil }
                defer {
                    if ownedTempRef {
                        _ = srcTex.setPurgeableState(.empty)
                    }
                }
                return worker.renderGradedCGImage(
                    srcTex: srcTex,
                    lutEntry: entry,
                    intensity: currentIntensity,
                    inputColorSpace: curSpace,
                    interpolationMode: curInterp,
                    logDirection: curDir
                )
            }()

            await MainActor.run {
                self.isExporting = false
                completion(cgOut)
            }
        }
    }

    private func encodePNGData(from cgImage: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private func copyGradedImage() {
        renderGradedImageOffMain { cgImage in
            guard let cgImage, let pngData = encodePNGData(from: cgImage) else {
                onToast?(TroveL10n.t("lut.toast.export_failed", fallback: "渲染调色结果失败"), .error)
                return
            }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setData(pngData, forType: .png)
            let nsImg = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            if let tiff = nsImg.tiffRepresentation {
                pb.setData(tiff, forType: .tiff)
            }
            onToast?(TroveL10n.t("lut.toast.copied_image", fallback: "已复制调色结果图像到剪贴板"), .success)
        }
    }

    private func exportGradedPNG() {
        guard lutAsset != nil else { return }
        let baseName = lutURL.deletingPathExtension().lastPathComponent
        let pct = Int((intensity * 100).rounded())
        TroveFilePanel.beginSaveFile(
            title: TroveL10n.t("lut.stage.panel_export_png", fallback: "导出调色结果 PNG"),
            defaultName: "\(baseName)_\(pct)pct.png",
            allowedContentTypes: [.png]
        ) { destURL in
            renderGradedImageOffMain { cgImage in
                guard let cgImage, let pngData = encodePNGData(from: cgImage) else {
                    onToast?(TroveL10n.t("lut.toast.export_failed", fallback: "渲染调色结果失败"), .error)
                    return
                }
                do {
                    try pngData.write(to: destURL, options: .atomic)
                    onToast?(
                        TroveL10n.f("lut.toast.exported_png", fallback: "已导出调色 PNG：%@", destURL.lastPathComponent),
                        .success
                    )
                } catch {
                    onToast?(error.localizedDescription, .error)
                }
            }
        }
    }

    private func exportBakedCube() {
        guard let asset = lutAsset else { return }
        let baseName = lutURL.deletingPathExtension().lastPathComponent
        let pct = Int((intensity * 100).rounded())
        let currentIntensity = Float(intensity)
        TroveFilePanel.beginSaveFile(
            title: TroveL10n.t("lut.stage.panel_export_cube", fallback: "导出烘焙 3D LUT (.cube)"),
            defaultName: "\(baseName)_baked_\(pct)pct.cube"
        ) { destURL in
            isExporting = true
            Task.detached(priority: .userInitiated) {
                let cubeText = LUT3DLoader.exportBakedCubeString(from: asset, intensity: currentIntensity)
                do {
                    try cubeText.write(to: destURL, atomically: true, encoding: .utf8)
                    await MainActor.run {
                        self.isExporting = false
                        self.onToast?(
                            TroveL10n.f("lut.toast.exported_cube", fallback: "已导出烘焙 .cube：%@", destURL.lastPathComponent),
                            .success
                        )
                    }
                } catch {
                    await MainActor.run {
                        self.isExporting = false
                        self.onToast?(error.localizedDescription, .error)
                    }
                }
            }
        }
    }

    private func copyLUTPath() {
        TrovePasteboard.copy(
            lutURL.path,
            onToast: onToast,
            toastMessage: TroveL10n.t("lut.toast.copied_path", fallback: "已复制 LUT 文件路径到剪贴板")
        )
    }

    private func copyLUTParams() {
        let name = lutAsset?.title ?? lutURL.deletingPathExtension().lastPathComponent
        let sizeStr = lutAsset.map { formatSpecBadge(for: $0) } ?? "unknown"
        let domMin = lutAsset?.domainMin ?? .zero
        let domMax = lutAsset?.domainMax ?? SIMD3<Float>(1, 1, 1)
        let summary = """
        LUT: \(name)
        Path: \(lutURL.path)
        Spec: \(sizeStr)
        Domain: [\(domMin.x), \(domMin.y), \(domMin.z)] .. [\(domMax.x), \(domMax.y), \(domMax.z)]
        Intensity: \(Int((intensity * 100).rounded()))%
        """
        TrovePasteboard.copy(
            summary,
            onToast: onToast,
            toastMessage: TroveL10n.t("lut.toast.copied_params", fallback: "已复制 LUT 参数摘要到剪贴板")
        )
    }
}
