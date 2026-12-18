import AppKit
import CTroveFFI
import Foundation
import Metal
import QuartzCore
import SwiftUI

// MARK: - SP-1 Shared Metal 2D Spatial Atlas Engine (10k+ Nodes @ 120 Hz, Shared L0/L1/L2 Pool)

/// Runtime-compiled MSL 2.4 shaders for Spatial Atlas:
/// 1. Single-pass multi-octave Figma-grade fading dot grid (zero drift, 1 draw call).
/// 2. Background SDF rounded-rect pass for `.frame` grouping boxes (strictly behind connectors & photos).
/// 3. Background text pass for `.frame` header titles (strictly behind photos).
/// 4. Analytical SDF anti-aliased Bezier connectors & SDF arrowheads (node-edge clipped).
private let kMetalAtlasShaderSource = """
#include <metal_stdlib>
using namespace metal;

constant float2 kAtlasQuad[4] = {
    float2(0.0, 0.0),
    float2(1.0, 0.0),
    float2(0.0, 1.0),
    float2(1.0, 1.0)
};

// MARK: 1. Single-Pass Multi-Octave Dot Grid

struct AtlasDotGridUniforms {
    float2 viewport;
    float2 majorOrigin;   // f64-derived modulo origin in screen pt
    float4 stepAndRadii;  // x=majorStepPt, y=minorAlpha, z=invScale, w=majorDotRadius
    float4 dotColor;      // linear RGB + major alpha
};

struct AtlasDotGridOut {
    float4 position [[position]];
    float2 screenPos;
};

vertex AtlasDotGridOut troveAtlasDotGridVertex(
    uint vid [[vertex_id]],
    constant AtlasDotGridUniforms &u [[buffer(0)]]
) {
    float2 unit = kAtlasQuad[vid];
    float2 pos = unit * u.viewport;
    float ndcX = unit.x * 2.0 - 1.0;
    float ndcY = 1.0 - unit.y * 2.0;
    AtlasDotGridOut out;
    out.position = float4(ndcX, ndcY, 0.0, 1.0);
    out.screenPos = pos;
    return out;
}

fragment float4 troveAtlasDotGridFragment(
    AtlasDotGridOut in [[stage_in]],
    constant AtlasDotGridUniforms &u [[buffer(0)]]
) {
    float majorStep = max(8.0, u.stepAndRadii.x);
    float minorStep = majorStep * 0.5;
    float minorAlpha = u.stepAndRadii.y;
    float aa = max(0.35, u.stepAndRadii.z * 0.75);
    float rMaj = u.stepAndRadii.w;

    float2 rel = in.screenPos - u.majorOrigin;
    float2 dMaj = abs(fract(rel / majorStep + 0.5) - 0.5) * majorStep;
    float distMaj = length(dMaj);
    float covMaj = 1.0 - smoothstep(rMaj - aa, rMaj + aa, distMaj);

    float covMin = 0.0;
    if (minorAlpha > 0.004) {
        float2 dMin = abs(fract(rel / minorStep + 0.5) - 0.5) * minorStep;
        float distMin = length(dMin);
        float rMin = rMaj * 0.78;
        covMin = (1.0 - smoothstep(rMin - aa, rMin + aa, distMin)) * minorAlpha;
    }

    float cov = max(covMaj, covMin);
    if (cov <= 0.002) { discard_fragment(); }
    float outA = u.dotColor.a * cov;
    return float4(u.dotColor.rgb * outA, outA);
}

// MARK: 2. Background SDF Rounded-Rect Pass (`.frame` Grouping Boxes)

struct AtlasBgShapeInstance {
    float4 rect;        // x, y, w, h in screen pt
    float4 fillColor;   // linear RGBA
    float4 strokeColor; // linear RGBA
    float4 params;      // x=cornerRadius, y=strokeWidth, z=topOnlyRound (>0.5), w=0
};

struct AtlasBgUniforms {
    float2 viewport;
    float  invScale;
    float  alpha;
};

struct AtlasBgShapeOut {
    float4 position [[position]];
    float2 localPos;
    float2 size        [[flat]];
    float4 fillColor   [[flat]];
    float4 strokeColor [[flat]];
    float4 params      [[flat]];
};

inline float atlasSdRoundBox(float2 p, float2 b, float4 r) {
    // r: x=topRight, y=bottomRight, z=topLeft, w=bottomLeft
    float2 rx = (p.x > 0.0) ? r.xy : r.zw;
    float rad = (p.y > 0.0) ? rx.y : rx.x;
    float2 q = abs(p) - b + rad;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - rad;
}

vertex AtlasBgShapeOut troveAtlasBgShapeVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device AtlasBgShapeInstance *instances [[buffer(0)]],
    constant AtlasBgUniforms &u [[buffer(1)]]
) {
    AtlasBgShapeInstance inst = instances[iid];
    float2 unit = kAtlasQuad[vid];
    float pad = 1.5;
    float2 drawPos = (inst.rect.xy - pad) + unit * (inst.rect.zw + pad * 2.0);
    float ndcX = (drawPos.x / max(u.viewport.x, 1.0)) * 2.0 - 1.0;
    float ndcY = 1.0 - (drawPos.y / max(u.viewport.y, 1.0)) * 2.0;

    AtlasBgShapeOut out;
    out.position = float4(ndcX, ndcY, 0.0, 1.0);
    out.localPos = drawPos - (inst.rect.xy + inst.rect.zw * 0.5);
    out.size = inst.rect.zw;
    out.fillColor = float4(inst.fillColor.rgb, inst.fillColor.a * u.alpha);
    out.strokeColor = float4(inst.strokeColor.rgb, inst.strokeColor.a * u.alpha);
    out.params = inst.params;
    return out;
}

fragment float4 troveAtlasBgShapeFragment(
    AtlasBgShapeOut in [[stage_in]],
    constant AtlasBgUniforms &u [[buffer(1)]]
) {
    float2 halfSize = max(in.size * 0.5, float2(0.5));
    float rad = clamp(in.params.x, 0.0, min(halfSize.x, halfSize.y));
    float4 radii = (in.params.z > 0.5)
        ? float4(rad, 0.0, rad, 0.0)
        : float4(rad, rad, rad, rad);
    float d = atlasSdRoundBox(in.localPos, halfSize, radii);
    float aa = max(0.45, u.invScale * 0.85);
    float mask = 1.0 - smoothstep(-aa, aa, d);
    if (mask <= 0.002) { discard_fragment(); }

    float4 col = float4(in.fillColor.rgb * in.fillColor.a, in.fillColor.a) * mask;
    float strokeW = in.params.y;
    if (strokeW > 0.05 && in.strokeColor.a > 0.01) {
        float ring = smoothstep(-(strokeW + aa), -(strokeW - aa), d) * mask;
        float4 st = float4(in.strokeColor.rgb * in.strokeColor.a, in.strokeColor.a);
        col = mix(col, st, ring);
    }
    return col;
}

// MARK: 3. Background Text Pass (`.frame` Header Titles)

struct AtlasBgTextInstance {
    float4 rect;
    float4 uvRect;
    float4 color;
    float4 params; // x=isColor
};

struct AtlasBgTextOut {
    float4 position [[position]];
    float2 uv;
    float4 color  [[flat]];
    float  isCol  [[flat]];
};

vertex AtlasBgTextOut troveAtlasBgTextVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device AtlasBgTextInstance *instances [[buffer(0)]],
    constant AtlasBgUniforms &u [[buffer(1)]]
) {
    AtlasBgTextInstance inst = instances[iid];
    float2 unit = kAtlasQuad[vid];
    float2 pos = inst.rect.xy + unit * inst.rect.zw;
    float ndcX = (pos.x / max(u.viewport.x, 1.0)) * 2.0 - 1.0;
    float ndcY = 1.0 - (pos.y / max(u.viewport.y, 1.0)) * 2.0;

    AtlasBgTextOut out;
    out.position = float4(ndcX, ndcY, 0.0, 1.0);
    out.uv = mix(inst.uvRect.xy, inst.uvRect.zw, unit);
    out.color = float4(inst.color.rgb, inst.color.a * u.alpha);
    out.isCol = inst.params.x;
    return out;
}

fragment float4 troveAtlasBgTextFragment(
    AtlasBgTextOut in [[stage_in]],
    texture2d<float> textAtlas [[texture(0)]],
    texture2d<float> colorTextAtlas [[texture(1)]],
    sampler textSamp [[sampler(0)]]
) {
    if (in.isCol > 0.5) {
        float4 cSample = colorTextAtlas.sample(textSamp, in.uv);
        float outA = cSample.a * in.color.a;
        if (outA <= 0.002) { discard_fragment(); }
        return float4(cSample.rgb * in.color.a, outA);
    }
    float glyphA = textAtlas.sample(textSamp, in.uv).r;
    float outA = in.color.a * glyphA;
    if (outA <= 0.002) { discard_fragment(); }
    return float4(in.color.rgb * outA, outA);
}

// MARK: 4. Analytical SDF Anti-Aliased Bezier Ribbons & Arrowheads

struct AtlasRibbonVertex {
    float2 pos;
    float2 sdf;    // ribbon: (signedDist, segPos/unused); arrow: (uFromTip, vPerp)
    float4 color;
    float2 params; // ribbon: (halfWidth > 0, 0); arrow: (-headLen < 0, headHalfW)
    float2 _pad;
};

struct AtlasRibbonUniforms {
    float2 viewport;
    float  alpha;
    float  invScale;
};

struct AtlasRibbonOut {
    float4 position [[position]];
    float2 sdf;
    float4 color  [[flat]];
    float2 params [[flat]];
};

vertex AtlasRibbonOut troveAtlasRibbonVertex(
    uint vid [[vertex_id]],
    const device AtlasRibbonVertex *verts [[buffer(0)]],
    constant AtlasRibbonUniforms &u [[buffer(1)]]
) {
    AtlasRibbonVertex v = verts[vid];
    float ndcX = (v.pos.x / max(u.viewport.x, 1.0)) * 2.0 - 1.0;
    float ndcY = 1.0 - (v.pos.y / max(u.viewport.y, 1.0)) * 2.0;
    AtlasRibbonOut out;
    out.position = float4(ndcX, ndcY, 0.0, 1.0);
    out.sdf = v.sdf;
    out.color = float4(v.color.rgb, v.color.a * u.alpha);
    out.params = v.params;
    return out;
}

fragment float4 troveAtlasRibbonFragment(
    AtlasRibbonOut in [[stage_in]],
    constant AtlasRibbonUniforms &u [[buffer(1)]]
) {
    float aa = max(0.45, u.invScale * 0.85);
    float cov = 1.0;
    if (in.params.x > 0.0) {
        // Analytical SDF ribbon edge AA
        float halfW = in.params.x;
        cov = 1.0 - smoothstep(halfW - aa, halfW + aa, abs(in.sdf.x));
    } else if (in.params.x < -0.001) {
        // Analytical SDF isosceles arrowhead: u = distance behind tip [0..L], v = signed perp offset
        float L = -in.params.x;
        float W = max(0.5, in.params.y);
        float uCoord = in.sdf.x;
        float vCoord = abs(in.sdf.y);
        float slope = W / max(L, 0.001);
        float invNorm = rsqrt(1.0 + slope * slope);
        float dSide = (vCoord - slope * uCoord) * invNorm;
        float dBase = uCoord - L;
        float dTip = -uCoord;
        float d = max(dSide, max(dBase, dTip));
        cov = 1.0 - smoothstep(-aa, aa, d);
    }
    if (cov <= 0.002) { discard_fragment(); }
    float a = in.color.a * cov;
    return float4(in.color.rgb * a, a);
}
"""

private struct AtlasDotGridUniforms {
    var viewport: SIMD2<Float>
    var majorOrigin: SIMD2<Float>
    var stepAndRadii: SIMD4<Float>
    var dotColor: SIMD4<Float>
}

private struct AtlasBgShapeInstance {
    var rect: SIMD4<Float>
    var fillColor: SIMD4<Float>
    var strokeColor: SIMD4<Float>
    var params: SIMD4<Float>
}

private struct AtlasBgTextInstance {
    var rect: SIMD4<Float>
    var uvRect: SIMD4<Float>
    var color: SIMD4<Float>
    var params: SIMD4<Float>
}

private struct AtlasBgUniforms {
    var viewport: SIMD2<Float>
    var invScale: Float
    var alpha: Float
}

private struct AtlasRibbonVertex {
    var pos: SIMD2<Float>
    var sdf: SIMD2<Float>
    var color: SIMD4<Float>
    var params: SIMD2<Float>
    var _pad: SIMD2<Float> = .zero
}

private struct AtlasRibbonUniforms {
    var viewport: SIMD2<Float>
    var alpha: Float
    var invScale: Float
}

// MARK: - Isolated 15 Hz Zoom Readout Store & One-Way Camera Command

/// Lightweight leaf ObservableObject for the Atlas zoom percentage readout.
/// Updated at <= 15 Hz directly from `MetalAtlasHostView` so 120 Hz pinch/pan/scroll
/// causes ZERO rebuilds of `MoodboardCanvasView`.
@MainActor
final class AtlasZoomReadoutStore: ObservableObject {
    @Published var zoomPercent: Int = 100
    @Published var minimapCameraTick: UInt64 = 0

    // Live camera state updated O(1) directly from MetalAtlasHostView (zero SwiftUI body rebuilds!)
    var liveCamX: Double = 0.0
    var liveCamY: Double = 0.0
    var liveZoom: Double = 1.0
    var liveViewportSize: CGSize = CGSize(width: 960.0, height: 640.0)
    var hasLiveCamera: Bool = false
    var isMinimapObserving: Bool = false

    func syncLiveCamera(camX: Double, camY: Double, zoom: Double, viewportSize: CGSize, tickMinimap: Bool) {
        liveCamX = camX
        liveCamY = camY
        liveZoom = zoom
        if viewportSize.width > 1.0 && viewportSize.height > 1.0 {
            liveViewportSize = viewportSize
        }
        hasLiveCamera = true
        if tickMinimap && isMinimapObserving {
            minimapCameraTick &+= 1
        }
    }
}

enum AtlasCameraCommand: Equatable {
    case zoomBy(Double)
    case reset100
    case fitAll(topInset: Double, padding: Double, animated: Bool)
    case setCamera(camX: Double, camY: Double, zoom: Double, animated: Bool)
}

// MARK: - 2D Uniform Grid Spatial Hash (O(K_visible) Frustum Culling for 10k+ Nodes)

private struct AtlasSpatialHash2D {
    private let cellSize: Double = 1024.0
    private var cells: [UInt64: [Int]] = [:]

    mutating func rebuild(nodes: [MoodboardNode]) {
        cells.removeAll(keepingCapacity: true)
        for (i, n) in nodes.enumerated() {
            let minCX = Int32(floor(n.x / cellSize))
            let maxCX = Int32(floor((n.x + max(40.0, n.w)) / cellSize))
            let minCY = Int32(floor(n.y / cellSize))
            let maxCY = Int32(floor((n.y + max(40.0, n.h)) / cellSize))
            for cy in minCY...maxCY {
                for cx in minCX...maxCX {
                    let key = (UInt64(UInt32(bitPattern: cx)) << 32) | UInt64(UInt32(bitPattern: cy))
                    cells[key, default: []].append(i)
                }
            }
        }
    }

    func query(
        minX: Double,
        minY: Double,
        maxX: Double,
        maxY: Double,
        stamp: inout [UInt32],
        stampGen: inout UInt32,
        totalNodes: Int,
        into outIndices: inout [Int]
    ) {
        outIndices.removeAll(keepingCapacity: true)
        guard totalNodes > 0 else { return }
        if stamp.count < totalNodes {
            stamp = Array(repeating: 0, count: totalNodes)
        }
        stampGen &+= 1
        if stampGen == 0 {
            for i in stamp.indices { stamp[i] = 0 }
            stampGen = 1
        }
        let minCX = Int32(floor(minX / cellSize))
        let maxCX = Int32(floor(maxX / cellSize))
        let minCY = Int32(floor(minY / cellSize))
        let maxCY = Int32(floor(maxY / cellSize))
        for cy in minCY...maxCY {
            for cx in minCX...maxCX {
                let key = (UInt64(UInt32(bitPattern: cx)) << 32) | UInt64(UInt32(bitPattern: cy))
                guard let bucket = cells[key] else { continue }
                for idx in bucket {
                    if idx < totalNodes && stamp[idx] != stampGen {
                        stamp[idx] = stampGen
                        outIndices.append(idx)
                    }
                }
            }
        }
        outIndices.sort()
    }
}

// MARK: - Atlas Host Interaction Callbacks

struct MetalAtlasCallbacks {
    var onSelectionChange: (Set<String>) -> Void
    var onCameraChange: (_ camX: Double, _ camY: Double, _ zoom: Double, _ settled: Bool) -> Void
    var onCommitMove: (_ movingIds: Set<String>, _ dx: Double, _ dy: Double) -> Void
    var onCommitResize: (_ nodeId: String, _ newW: Double, _ newH: Double) -> Void
    var onOpenLightbox: (_ itemId: String) -> Void
    var onDoubleClickImage: (_ itemId: String) -> Void
    var onEditNode: (_ node: MoodboardNode) -> Void
    var onJumpBackToBook: (_ node: MoodboardNode) -> Void
    var onToggleAnchor: (_ nodeId: String) -> Void
    var onCrystallizeFrame: (_ frame: MoodboardNode, _ target: AtlasCrystallizeTarget) -> Void
    var onToggleEdgeBetweenSelected: (_ fromId: String, _ toId: String) -> Void
    var onNodeAction: (_ action: MoodboardCanvasView.NodeAction, _ nodeIds: [String]) -> Void
    var onCopySwatchHex: (_ hex: String) -> Void
    var onRevealInWall: (_ itemId: String) -> Void = { _ in }
    var onAddToVisualTrail: (_ itemId: String) -> Void = { _ in }
    var onEmptyCanvasAddNote: (_ worldPoint: CGPoint) -> Void = { _ in }
    var onEmptyCanvasAddFrame: (_ worldPoint: CGPoint) -> Void = { _ in }
    var onEmptyCanvasPaste: () -> Void = {}
    var onEmptyCanvasSaveLandmark: () -> Void = {}
}

// MARK: - MetalAtlasHostView (AppKit NSView + Shared L0/L1/L2 Metal Renderer)

final class MetalAtlasHostView: NSView {
    private static let minZoom: Double = 0.08
    private static let maxZoom: Double = 6.0
    private static let minLogZoom: Double = log(0.08)
    private static let maxLogZoom: Double = log(6.0)

    weak var appState: AppState?
    weak var zoomReadoutStore: AtlasZoomReadoutStore?
    let renderer: MetalWallRenderer?
    let mediaPipeline: MediaDecodePipeline?
    let textAtlas: WallGpuTextAtlas?

    private let dotGridPipeline: MTLRenderPipelineState?
    private let bgShapePipeline: MTLRenderPipelineState?
    private let bgTextPipeline: MTLRenderPipelineState?
    private let ribbonPipeline: MTLRenderPipelineState?
    private let bgTextSampler: MTLSamplerState?

    private var bgShapeBuffers: [MTLBuffer] = []
    private var bgShapeCapacity: Int = 512
    private var bgTextBuffers: [MTLBuffer] = []
    private var bgTextCapacity: Int = 1024
    private var ribbonVertexBuffers: [MTLBuffer] = []
    private var ribbonVertexCapacity: Int = 8192

    private let metalCanvas: MetalCanvasView
    private var displayLink: TroveDisplayLink?
    private var trackingAreaRef: NSTrackingArea?
    private(set) var needsRender: Bool = true
    private var reusableRenderPass: MTLRenderPassDescriptor = {
        let p = MTLRenderPassDescriptor()
        p.colorAttachments[0].loadAction = .clear
        p.colorAttachments[0].storeAction = .store
        return p
    }()

    // Bounded decode settle (zero 22 FPS idle polling!)
    private struct DecodeAttemptState {
        var bucket: Int
        var texFingerprint: UInt64
        var attempts: Int
    }
    private var decodeRetryWork: DispatchWorkItem?
    private var decodeBackoffStep: Int = 0
    private var decodeAttemptsByItem: [UInt32: DecodeAttemptState] = [:]
    private var nativeSizeCacheByItem: [UInt32: (w: Int, h: Int)] = [:]

    // Dedicated `.pageExcerpt` PNG texture cache (renders real excerpt PNGs instead of book covers)
    private struct ExcerptTexEntry {
        let texture: MTLTexture
        let width: Int
        let height: Int
    }
    private var excerptTextureCache: [String: ExcerptTexEntry] = [:]
    private var excerptCacheOrder: [String] = []
    private var excerptLoadingPaths: Set<String> = []
    private var excerptFailedPaths: Set<String> = []

    // Board snapshot & O(1) revision diffing (zero 120 Hz O(N) Hasher storms!)
    private(set) var boardId: String = ""
    private(set) var lastBoardRevision: UInt64 = .max
    private(set) var lastBoardNodeCount: Int = -1
    private(set) var boardRebuildCount: Int = 0
    private var sortedNodes: [MoodboardNode] = []
    private var nodeIndexById: [String: Int] = [:]
    private var itemIdxByItemId: [String: UInt32] = [:]
    private var edges: [AtlasEdgeRecord] = []
    private var anchorNodeIds: Set<String> = []
    private var dimMatchedNodeIds: Set<String>? = nil
    private var selectedNodeIds: Set<String> = []
    private var isMarqueeMode: Bool = false
    private var isWritable: Bool = true
    private var spatialHash = AtlasSpatialHash2D()
    private var queryStamp: [UInt32] = []
    private var queryStampGen: UInt32 = 0
    private var visibleNodeIndicesScratch: [Int] = []
    private var pendingDecodeScratch: [DecodeRequest] = []
    private var bgShapesScratch: [AtlasBgShapeInstance] = []
    private var bgTextsScratch: [AtlasBgTextInstance] = []
    private var ribbonVerticesScratch: [AtlasRibbonVertex] = []
    private var autoFittedBoardIds: Set<String> = []
    private var pendingInitialAutoFit: Bool = false

    // f64 Camera, Log-Zoom Physics, Rubber-Band, 100% Magnetic Detent & Van Wijk-Nuij Geodesic Flight
    private(set) var camX: Double = 0.0
    private(set) var camY: Double = 0.0
    private(set) var zoom: Double = 1.0

    private var isGestureZooming: Bool = false
    private var rawPinchLogZoom: Double = 0.0
    private var lastZoomAnchorScreen: CGPoint = .zero
    private var lastZoomAnchorCanvas: CGPoint = .zero
    private var crossed100DetentSide: Int = 0 // -1 below 1.0, 0 in detent, +1 above 1.0

    private struct LogZoomSpring {
        var targetLogZoom: Double
        var velLogZoom: Double
        var anchorScreen: CGPoint
        var anchorCanvas: CGPoint
    }
    private var zoomSpring: LogZoomSpring? = nil

    struct VanWijkFlight {
        let startTime: CFTimeInterval
        let duration: CFTimeInterval
        let u0: SIMD2<Double>   // start viewport center in canvas coords
        let u1: SIMD2<Double>   // end viewport center in canvas coords
        let w0: Double          // start viewport width in canvas coords (vw / zoom0)
        let w1: Double          // end viewport width in canvas coords (vw / zoom1)
        let dist: Double
        let rho: Double
        let r0: Double
        let totalS: Double
        let targetCamX: Double
        let targetCamY: Double
        let targetZoom: Double
    }
    private(set) var geodesicFlight: VanWijkFlight? = nil

    private var lastFrameTime: CFTimeInterval = 0.0
    private var lastZoomReadoutPushTime: CFTimeInterval = 0.0
    private var lastPushedZoomPercent: Int = 100
    private var pendingScrollSettleWork: DispatchWorkItem?

    // Interactive pointer state
    private enum DragInteraction {
        case none
        case panning(startScreen: CGPoint, startCamX: Double, startCamY: Double, lastScreen: CGPoint, lastTime: CFTimeInterval, velCanvasX: Double, velCanvasY: Double)
        case marquee(startScreen: CGPoint, currentScreen: CGPoint)
        case movingNodes(leadId: String, movingIds: Set<String>, startCanvas: CGPoint, dx: Double, dy: Double, guideX: Double?, guideY: Double?)
        case resizingNode(nodeId: String, startCanvas: CGPoint, origW: Double, origH: Double, aspectLocked: Bool, curW: Double, curH: Double)
    }

    private var dragState: DragInteraction = .none
    private var panInertiaVel: SIMD2<Double> = .zero
    private var hoveredNodeId: String? = nil
    private var cachedAccentLinear = SIMD4<Float>(0.0, 0.48, 1.0, 1.0)
    private var isDarkAppearance: Bool {
        (effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) ?? .aqua) == .darkAqua
    }

    var callbacks: MetalAtlasCallbacks?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    /// Verifies that all Atlas Metal pipelines (dot grid, background frames/text, SDF ribbons) compile cleanly (callable by `TroveVerify`).
    static func verifyRibbonPipelineCompiles(device: MTLDevice) -> Bool {
        let pipes = Self.makePipelines(device: device, pixelFormat: .bgra8Unorm_srgb)
        return pipes.dotGrid != nil && pipes.bgShape != nil && pipes.bgText != nil && pipes.ribbon != nil
    }

    private struct AtlasPipelines {
        let dotGrid: MTLRenderPipelineState?
        let bgShape: MTLRenderPipelineState?
        let bgText: MTLRenderPipelineState?
        let ribbon: MTLRenderPipelineState?
    }

    private static func makePipelines(device: MTLDevice, pixelFormat: MTLPixelFormat) -> AtlasPipelines {
        let opts = MTLCompileOptions()
        opts.languageVersion = .version2_4
        let lib: MTLLibrary
        do {
            lib = try device.makeLibrary(source: kMetalAtlasShaderSource, options: opts)
        } catch {
            let msg = "[MetalAtlasHostView] Metal shader compile failed: \(error.localizedDescription)"
            fputs("\(msg)\n", stderr)
            TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
            return AtlasPipelines(dotGrid: nil, bgShape: nil, bgText: nil, ribbon: nil)
        }

        func build(_ vName: String, _ fName: String) -> MTLRenderPipelineState? {
            guard let vf = lib.makeFunction(name: vName),
                  let ff = lib.makeFunction(name: fName)
            else { return nil }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vf
            desc.fragmentFunction = ff
            desc.colorAttachments[0].pixelFormat = pixelFormat
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].sourceRGBBlendFactor = .one
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            desc.colorAttachments[0].sourceAlphaBlendFactor = .one
            desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try? device.makeRenderPipelineState(descriptor: desc)
        }

        return AtlasPipelines(
            dotGrid: build("troveAtlasDotGridVertex", "troveAtlasDotGridFragment"),
            bgShape: build("troveAtlasBgShapeVertex", "troveAtlasBgShapeFragment"),
            bgText: build("troveAtlasBgTextVertex", "troveAtlasBgTextFragment"),
            ribbon: build("troveAtlasRibbonVertex", "troveAtlasRibbonFragment")
        )
    }

    init(appState: AppState, pipeline: MediaDecodePipeline?) {
        self.appState = appState
        let resolvedDevice = pipeline?.device ?? TroveMetalCapabilities.sharedDevice
        self.mediaPipeline = pipeline
        if let dev = resolvedDevice {
            self.renderer = MetalWallRenderer(device: dev)
            self.textAtlas = WallGpuTextAtlas(device: dev)
            let pipes = Self.makePipelines(device: dev, pixelFormat: .bgra8Unorm_srgb)
            self.dotGridPipeline = pipes.dotGrid
            self.bgShapePipeline = pipes.bgShape
            self.bgTextPipeline = pipes.bgText
            self.ribbonPipeline = pipes.ribbon
            let sd = MTLSamplerDescriptor()
            sd.minFilter = .linear
            sd.magFilter = .linear
            sd.sAddressMode = .clampToEdge
            sd.tAddressMode = .clampToEdge
            self.bgTextSampler = dev.makeSamplerState(descriptor: sd)
        } else {
            self.renderer = nil
            self.textAtlas = nil
            self.dotGridPipeline = nil
            self.bgShapePipeline = nil
            self.bgTextPipeline = nil
            self.ribbonPipeline = nil
            self.bgTextSampler = nil
        }
        self.metalCanvas = MetalCanvasView(frame: .zero, device: resolvedDevice)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        metalCanvas.wantsLayer = true
        metalCanvas.layer?.masksToBounds = true
        metalCanvas.metalLayer.masksToBounds = true
        metalCanvas.frame = bounds
        metalCanvas.autoresizingMask = [.width, .height]
        addSubview(metalCanvas)
        refreshAccentColor()
        allocateBgShapeBuffers(capacity: bgShapeCapacity)
        allocateBgTextBuffers(capacity: bgTextCapacity)
        allocateRibbonBuffers(capacity: ribbonVertexCapacity)
        visibleNodeIndicesScratch.reserveCapacity(512)
        pendingDecodeScratch.reserveCapacity(256)
        bgShapesScratch.reserveCapacity(128)
        bgTextsScratch.reserveCapacity(256)
        ribbonVerticesScratch.reserveCapacity(2048)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        decodeRetryWork?.cancel()
        pendingScrollSettleWork?.cancel()
        if let dl = displayLink {
            Task { @MainActor in
                dl.invalidate()
            }
        }
        renderer?.drainInFlightFrames()
    }

    private func allocateBgShapeBuffers(capacity: Int) {
        guard let dev = renderer?.device else { return }
        bgShapeCapacity = max(256, capacity)
        bgShapeBuffers.removeAll(keepingCapacity: true)
        let bytes = bgShapeCapacity * MemoryLayout<AtlasBgShapeInstance>.stride
        for _ in 0..<3 {
            if let buf = dev.makeBuffer(length: bytes, options: [.storageModeShared]) {
                bgShapeBuffers.append(buf)
            }
        }
    }

    private func allocateBgTextBuffers(capacity: Int) {
        guard let dev = renderer?.device else { return }
        bgTextCapacity = max(512, capacity)
        bgTextBuffers.removeAll(keepingCapacity: true)
        let bytes = bgTextCapacity * MemoryLayout<AtlasBgTextInstance>.stride
        for _ in 0..<3 {
            if let buf = dev.makeBuffer(length: bytes, options: [.storageModeShared]) {
                bgTextBuffers.append(buf)
            }
        }
    }

    private func allocateRibbonBuffers(capacity: Int) {
        guard let dev = renderer?.device else { return }
        ribbonVertexCapacity = max(4096, capacity)
        ribbonVertexBuffers.removeAll(keepingCapacity: true)
        let bytes = ribbonVertexCapacity * MemoryLayout<AtlasRibbonVertex>.stride
        for _ in 0..<3 {
            if let buf = dev.makeBuffer(length: bytes, options: [.storageModeShared]) {
                ribbonVertexBuffers.append(buf)
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            if displayLink == nil {
                displayLink = TroveDisplayLink(view: self, paused: true) { [weak self] in
                    self?.onDisplayLinkTick()
                }
            } else {
                displayLink?.updateDisplay(for: self)
            }
            updateDrawableSize()
            applyPendingInitialAutoFitIfReady()
            requestRender()
        } else {
            displayLink?.invalidate()
            displayLink = nil
            decodeRetryWork?.cancel()
            decodeRetryWork = nil
            pendingScrollSettleWork?.cancel()
            pendingScrollSettleWork = nil
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAccentColor()
        requestRender()
    }

    override func layout() {
        super.layout()
        layer?.masksToBounds = true
        metalCanvas.layer?.masksToBounds = true
        metalCanvas.metalLayer.masksToBounds = true
        metalCanvas.frame = bounds
        updateDrawableSize()
        applyPendingInitialAutoFitIfReady()
        requestRender()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingAreaRef {
            removeTrackingArea(old)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private func refreshAccentColor() {
        var resolved = NSColor.controlAccentColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = NSColor.controlAccentColor
        }
        cachedAccentLinear = MetalWallRenderer.accentLinearVector(from: resolved)
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let ml = metalCanvas.metalLayer
        if ml.contentsScale != scale {
            ml.contentsScale = scale
        }
        let target = CGSize(
            width: max(2.0, (bounds.width * scale).rounded()),
            height: max(2.0, (bounds.height * scale).rounded())
        )
        if ml.drawableSize != target {
            ml.drawableSize = target
        }
    }

    // MARK: - O(1) Revision-Diffed State Synchronization (Zero 120 Hz O(N) Hasher Storms)

    func updateContent(
        boardId: String,
        boardRevision: UInt64,
        nodes: [MoodboardNode],
        edges: [AtlasEdgeRecord],
        anchorNodeIds: Set<String>,
        dimMatchedNodeIds: Set<String>?,
        selectedNodeIds: Set<String>,
        isMarqueeMode: Bool,
        isWritable: Bool
    ) {
        let isNewBoard = (self.boardId != boardId)
        let boardChanged = isNewBoard
            || (self.lastBoardRevision != boardRevision)
            || (self.lastBoardNodeCount != nodes.count)

        if boardChanged {
            self.boardId = boardId
            self.lastBoardRevision = boardRevision
            self.lastBoardNodeCount = nodes.count
            self.boardRebuildCount &+= 1
            self.sortedNodes = nodes
            self.nodeIndexById = Dictionary(uniqueKeysWithValues: nodes.enumerated().map { ($0.element.id, $0.offset) })
            self.spatialHash.rebuild(nodes: nodes)
            resolveItemIndices()
            resetDecodeSettleWindow()
            if isNewBoard {
                nativeSizeCacheByItem.removeAll(keepingCapacity: true)
                if !autoFittedBoardIds.contains(boardId) && !nodes.isEmpty {
                    pendingInitialAutoFit = true
                }
            }
        }

        let visualChanged = boardChanged
            || self.edges != edges
            || self.anchorNodeIds != anchorNodeIds
            || self.dimMatchedNodeIds != dimMatchedNodeIds
            || self.selectedNodeIds != selectedNodeIds
            || self.isMarqueeMode != isMarqueeMode
            || self.isWritable != isWritable

        self.edges = edges
        self.anchorNodeIds = anchorNodeIds
        self.dimMatchedNodeIds = dimMatchedNodeIds
        self.selectedNodeIds = selectedNodeIds
        self.isMarqueeMode = isMarqueeMode
        self.isWritable = isWritable

        if pendingInitialAutoFit {
            applyPendingInitialAutoFitIfReady()
        }

        if visualChanged {
            requestRender()
        }
    }

    func executeCameraCommand(_ cmd: AtlasCameraCommand) {
        let reduceMotion = isReduceMotionActive
        switch cmd {
        case .zoomBy(let factor):
            let center = CGPoint(x: max(1.0, bounds.width * 0.5), y: max(1.0, bounds.height * 0.5))
            let baseLog = zoomSpring?.targetLogZoom ?? log(max(Self.minZoom, zoom))
            let targetLog = max(Self.minLogZoom, min(Self.maxLogZoom, baseLog + log(max(0.1, factor))))
            startLogZoomSpring(targetLog: targetLog, anchorScreen: center, animated: !reduceMotion)
        case .reset100:
            let vw = max(1.0, Double(bounds.width))
            let vh = max(1.0, Double(bounds.height))
            let centerCanvasX = camX + vw / (2.0 * max(Self.minZoom, zoom))
            let centerCanvasY = camY + vh / (2.0 * max(Self.minZoom, zoom))
            let targetX = centerCanvasX - vw * 0.5
            let targetY = centerCanvasY - vh * 0.5
            flyGeodesicTo(camX: targetX, camY: targetY, zoom: 1.0, animated: !reduceMotion)
        case .fitAll(let topInset, let padding, let animated):
            fitAllNodes(topInset: topInset, padding: padding, animated: animated && !reduceMotion)
        case .setCamera(let targetX, let targetY, let targetZoom, let animated):
            flyGeodesicTo(camX: targetX, camY: targetY, zoom: max(Self.minZoom, min(Self.maxZoom, targetZoom)), animated: animated && !reduceMotion)
        }
    }

    private var isReduceMotionActive: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            || (appState?.displayOptions.enableAnimations == false)
    }

    private func applyPendingInitialAutoFitIfReady() {
        guard pendingInitialAutoFit,
              !boardId.isEmpty,
              !sortedNodes.isEmpty,
              bounds.width >= 60.0,
              bounds.height >= 60.0
        else { return }
        pendingInitialAutoFit = false
        autoFittedBoardIds.insert(boardId)
        fitAllNodes(topInset: 64.0, padding: 36.0, animated: false)
    }

    /// Computes bounding box of all nodes and centers them inside the safe canvas area below the floating toolbar.
    func fitAllNodes(topInset: Double = 64.0, padding: Double = 36.0, animated: Bool) {
        guard !sortedNodes.isEmpty, bounds.width >= 40.0, bounds.height >= 40.0 else { return }
        var minX = Double.greatestFiniteMagnitude
        var minY = Double.greatestFiniteMagnitude
        var maxX = -Double.greatestFiniteMagnitude
        var maxY = -Double.greatestFiniteMagnitude
        for n in sortedNodes {
            let r = effectiveFrame(for: n)
            minX = min(minX, Double(r.minX))
            minY = min(minY, Double(r.minY))
            maxX = max(maxX, Double(r.maxX))
            maxY = max(maxY, Double(r.maxY))
        }
        guard minX.isFinite && maxX > minX && maxY > minY else { return }
        let contentW = max(120.0, maxX - minX)
        let contentH = max(120.0, maxY - minY)
        let vw = Double(bounds.width)
        let vh = Double(bounds.height)
        let safeTop = min(topInset, vh * 0.28)
        let availW = max(80.0, vw - padding * 2.0)
        let availH = max(80.0, vh - safeTop - padding * 2.0)
        // Fit comfortably inside the viewport without blowing up small boards beyond 100%
        let targetZoom = max(Self.minZoom, min(1.0, min(availW / contentW, availH / contentH)))
        let contentMidX = (minX + maxX) * 0.5
        let contentMidY = (minY + maxY) * 0.5
        let screenCenterX = vw * 0.5
        let screenCenterY = safeTop + (vh - safeTop) * 0.5
        let targetCamX = contentMidX - screenCenterX / targetZoom
        let targetCamY = contentMidY - screenCenterY / targetZoom
        flyGeodesicTo(camX: targetCamX, camY: targetCamY, zoom: targetZoom, animated: animated)
    }

    private func resolveItemIndices() {
        itemIdxByItemId.removeAll(keepingCapacity: true)
        guard let st = appState else { return }
        for n in sortedNodes where (n.kind == .image || n.kind == .pageExcerpt) && !n.itemId.isEmpty {
            if itemIdxByItemId[n.itemId] == nil, let idx = st.itemIndex(forItemId: n.itemId) {
                itemIdxByItemId[n.itemId] = idx
            }
        }
    }

    func flyToLandmark(_ landmark: AtlasViewportLandmark, animated: Bool) {
        flyGeodesicTo(
            camX: landmark.camX,
            camY: landmark.camY,
            zoom: max(Self.minZoom, min(Self.maxZoom, landmark.zoom)),
            animated: animated && !isReduceMotionActive
        )
    }

    // MARK: - Van Wijk & Nuij (2003) Smooth Zoom-Pan Geodesic Flight

    private func flyGeodesicTo(camX targetCamX: Double, camY targetCamY: Double, zoom targetZoom: Double, animated: Bool) {
        zoomSpring = nil
        panInertiaVel = .zero
        let clampedZoom = max(Self.minZoom, min(Self.maxZoom, targetZoom))
        if !animated || bounds.width < 10.0 || bounds.height < 10.0 {
            geodesicFlight = nil
            self.camX = targetCamX
            self.camY = targetCamY
            self.zoom = clampedZoom
            pushZoomReadoutIfNeeded(force: true)
            resetDecodeSettleWindow()
            callbacks?.onCameraChange(camX, camY, zoom, true)
            requestRender()
            return
        }

        let vw = max(1.0, Double(bounds.width))
        let vh = max(1.0, Double(bounds.height))
        let z0 = max(Self.minZoom, zoom)
        let z1 = clampedZoom
        let u0 = SIMD2<Double>(camX + vw / (2.0 * z0), camY + vh / (2.0 * z0))
        let u1 = SIMD2<Double>(targetCamX + vw / (2.0 * z1), targetCamY + vh / (2.0 * z1))
        let w0 = vw / z0
        let w1 = vw / z1
        let dist = hypot(u1.x - u0.x, u1.y - u0.y)
        let rho = 1.42

        let r0: Double
        let totalS: Double
        if dist < 1.0 {
            r0 = 0.0
            totalS = abs(log(max(1e-4, w1 / max(1e-4, w0)))) / rho
        } else {
            let rho2 = rho * rho
            let rho4 = rho2 * rho2
            let b0 = (w1 * w1 - w0 * w0 + rho4 * dist * dist) / (2.0 * w0 * rho2 * dist)
            let b1 = (w1 * w1 - w0 * w0 - rho4 * dist * dist) / (2.0 * w1 * rho2 * dist)
            r0 = log(max(1e-9, sqrt(b0 * b0 + 1.0) - b0))
            let r1 = log(max(1e-9, sqrt(b1 * b1 + 1.0) - b1))
            totalS = max(0.001, abs(r1 - r0) / rho)
        }
        let duration = max(0.28, min(0.55, 0.26 + 0.09 * totalS))
        let now = CACurrentMediaTime()
        geodesicFlight = VanWijkFlight(
            startTime: now,
            duration: duration,
            u0: u0,
            u1: u1,
            w0: w0,
            w1: w1,
            dist: dist,
            rho: rho,
            r0: r0,
            totalS: totalS,
            targetCamX: targetCamX,
            targetCamY: targetCamY,
            targetZoom: z1
        )
        lastFrameTime = now
        requestRender()
    }

    private func startLogZoomSpring(targetLog: Double, anchorScreen: CGPoint, animated: Bool) {
        geodesicFlight = nil
        panInertiaVel = .zero
        let clampedTarget = max(Self.minLogZoom, min(Self.maxLogZoom, targetLog))
        let anchorCanvas = screenToCanvas(anchorScreen)
        if !animated {
            zoomSpring = nil
            let nextZ = exp(clampedTarget)
            zoom = nextZ
            camX = Double(anchorCanvas.x) - Double(anchorScreen.x) / nextZ
            camY = Double(anchorCanvas.y) - Double(anchorScreen.y) / nextZ
            pushZoomReadoutIfNeeded(force: true)
            resetDecodeSettleWindow()
            callbacks?.onCameraChange(camX, camY, zoom, true)
            requestRender()
            return
        }
        let prevVel = zoomSpring?.velLogZoom ?? 0.0
        zoomSpring = LogZoomSpring(
            targetLogZoom: clampedTarget,
            velLogZoom: prevVel,
            anchorScreen: anchorScreen,
            anchorCanvas: anchorCanvas
        )
        lastFrameTime = CACurrentMediaTime()
        requestRender()
    }

    private func pushZoomReadoutIfNeeded(force: Bool = false) {
        let pct = max(1, Int((zoom * 100.0).rounded()))
        let now = CACurrentMediaTime()
        let throttleDue = force || (now - lastZoomReadoutPushTime) >= 0.066
        zoomReadoutStore?.syncLiveCamera(
            camX: camX,
            camY: camY,
            zoom: zoom,
            viewportSize: bounds.size,
            tickMinimap: throttleDue
        )
        guard force || pct != lastPushedZoomPercent else {
            if throttleDue { lastZoomReadoutPushTime = now }
            return
        }
        // Throttle live HUD percentage updates to <= 15 Hz during continuous 120 Hz interaction
        guard throttleDue else { return }
        lastZoomReadoutPushTime = now
        lastPushedZoomPercent = pct
        if let store = zoomReadoutStore, store.zoomPercent != pct {
            store.zoomPercent = pct
        }
    }

    private func resetDecodeSettleWindow() {
        decodeBackoffStep = 0
        decodeRetryWork?.cancel()
        decodeRetryWork = nil
    }

    func requestRender() {
        needsRender = true
        if window != nil {
            displayLink?.isPaused = false
        }
    }

    // MARK: - Coordinate Conversion & Rubber-Band Math

    private func canvasToScreen(_ pt: CGPoint) -> CGPoint {
        CGPoint(
            x: (Double(pt.x) - camX) * zoom,
            y: (Double(pt.y) - camY) * zoom
        )
    }

    private func screenToCanvas(_ pt: CGPoint) -> CGPoint {
        let safeZoom = max(0.05, zoom)
        return CGPoint(
            x: Double(pt.x) / safeZoom + camX,
            y: Double(pt.y) / safeZoom + camY
        )
    }

    private static func rubberBandLog(_ raw: Double, min lo: Double, max hi: Double, maxGive: Double = 0.25, coeff: Double = 0.55) -> Double {
        if raw < lo {
            let d = lo - raw
            return lo - (coeff * d * maxGive) / (coeff * d + maxGive)
        }
        if raw > hi {
            let d = raw - hi
            return hi + (coeff * d * maxGive) / (coeff * d + maxGive)
        }
        return raw
    }

    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        guard edge1 > edge0 else { return x >= edge1 ? 1.0 : 0.0 }
        let t = max(0.0, min(1.0, (x - edge0) / (edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }

    private func effectiveFrame(for node: MoodboardNode) -> CGRect {
        switch dragState {
        case .movingNodes(_, let movingIds, _, let dx, let dy, _, _):
            if movingIds.contains(node.id) {
                return CGRect(x: node.x + dx, y: node.y + dy, width: max(40.0, node.w), height: max(40.0, node.h))
            }
        case .resizingNode(let nodeId, _, _, _, _, let curW, let curH):
            if nodeId == node.id {
                return CGRect(x: node.x, y: node.y, width: max(60.0, curW), height: max(48.0, curH))
            }
        default:
            break
        }
        return CGRect(x: node.x, y: node.y, width: max(40.0, node.w), height: max(40.0, node.h))
    }

    // MARK: - 120 Hz Metal Render Loop (Physics + 5-Pass Ordered Rendering)

    func stepCameraPhysics(now: CFTimeInterval, dt: Double) -> Bool {
        var stillAnimating = false

        // 1. Van Wijk & Nuij Geodesic Flight
        if let f = geodesicFlight {
            let rawP = min(1.0, max(0.0, (now - f.startTime) / max(0.01, f.duration)))
            // Smooth cubic-sine easing along geodesic arc length
            let easedP = rawP < 0.5
                ? 4.0 * rawP * rawP * rawP
                : 1.0 - pow(-2.0 * rawP + 2.0, 3.0) * 0.5
            let vw = max(1.0, Double(bounds.width))
            let vh = max(1.0, Double(bounds.height))

            if rawP >= 0.999 {
                camX = f.targetCamX
                camY = f.targetCamY
                zoom = f.targetZoom
                geodesicFlight = nil
                pushZoomReadoutIfNeeded(force: true)
                resetDecodeSettleWindow()
                callbacks?.onCameraChange(camX, camY, zoom, true)
            } else {
                let s = easedP * f.totalS
                let curCenter: SIMD2<Double>
                let curW: Double
                if f.dist < 1.0 {
                    curCenter = f.u0 + (f.u1 - f.u0) * easedP
                    curW = f.w0 * pow(max(1e-4, f.w1 / max(1e-4, f.w0)), easedP)
                } else {
                    let arg = f.rho * s + f.r0
                    let coshR0 = cosh(f.r0)
                    let sinhR0 = sinh(f.r0)
                    curW = f.w0 * (coshR0 / max(1e-6, cosh(arg)))
                    let uDist = (f.w0 / (f.rho * f.rho)) * (coshR0 * tanh(arg) - sinhR0)
                    let frac = max(0.0, min(1.0, uDist / max(1e-6, f.dist)))
                    curCenter = f.u0 + (f.u1 - f.u0) * frac
                }
                let nextZ = max(Self.minZoom, min(Self.maxZoom, vw / max(1.0, curW)))
                zoom = nextZ
                camX = curCenter.x - vw / (2.0 * nextZ)
                camY = curCenter.y - vh / (2.0 * nextZ)
                pushZoomReadoutIfNeeded(force: false)
                stillAnimating = true
            }
        }

        // 2. Critically-Damped Log-Space Zoom Spring (ω = 24 rad/s)
        if var sp = zoomSpring {
            let omega = 24.0
            let curLog = log(max(0.05, zoom))
            let d0 = curLog - sp.targetLogZoom
            let c2 = sp.velLogZoom + omega * d0
            let e = exp(-omega * dt)
            let nextLog = sp.targetLogZoom + e * (d0 + c2 * dt)
            let nextVel = e * (sp.velLogZoom - omega * c2 * dt)

            if abs(nextLog - sp.targetLogZoom) < 0.0008 && abs(nextVel) < 0.008 {
                let finalZ = exp(sp.targetLogZoom)
                zoom = max(Self.minZoom, min(Self.maxZoom, finalZ))
                camX = Double(sp.anchorCanvas.x) - Double(sp.anchorScreen.x) / zoom
                camY = Double(sp.anchorCanvas.y) - Double(sp.anchorScreen.y) / zoom
                zoomSpring = nil
                pushZoomReadoutIfNeeded(force: true)
                resetDecodeSettleWindow()
                callbacks?.onCameraChange(camX, camY, zoom, true)
            } else {
                let nextZ = exp(nextLog)
                zoom = nextZ
                camX = Double(sp.anchorCanvas.x) - Double(sp.anchorScreen.x) / nextZ
                camY = Double(sp.anchorCanvas.y) - Double(sp.anchorScreen.y) / nextZ
                sp.velLogZoom = nextVel
                zoomSpring = sp
                pushZoomReadoutIfNeeded(force: false)
                stillAnimating = true
            }
        }

        // 3. Gentle Mouse-Drag Pan Inertia (exponential decay τ = 0.13 s)
        let speed = hypot(panInertiaVel.x, panInertiaVel.y)
        if speed > 0.5 {
            let decay = exp(-dt / 0.13)
            camX += panInertiaVel.x * dt
            camY += panInertiaVel.y * dt
            panInertiaVel *= decay
            if hypot(panInertiaVel.x, panInertiaVel.y) <= 8.0 / max(0.2, zoom) {
                panInertiaVel = .zero
                resetDecodeSettleWindow()
                callbacks?.onCameraChange(camX, camY, zoom, true)
            } else {
                stillAnimating = true
            }
        }

        return stillAnimating
    }

    private func onDisplayLinkTick() {
        let hasPhysics = (geodesicFlight != nil) || (zoomSpring != nil) || (hypot(panInertiaVel.x, panInertiaVel.y) > 0.5)
        guard needsRender || hasPhysics else {
            displayLink?.isPaused = true
            return
        }
        let now = CACurrentMediaTime()
        let dt = min(0.05, max(0.001, lastFrameTime > 0 ? (now - lastFrameTime) : 0.0083))
        lastFrameTime = now

        let stillAnimating = stepCameraPhysics(now: now, dt: dt)
        let frameAnimating = renderFrame(nowT: now)
        needsRender = stillAnimating || frameAnimating
        if !needsRender {
            displayLink?.isPaused = true
        }
    }

    private func registerBindless(_ tex: MTLTexture, in renderer: MetalWallRenderer) -> Int32 {
        let oid = ObjectIdentifier(tex)
        if let existing = renderer.scratchTextureMap[oid] {
            return existing
        }
        let nextIdx = Int32(renderer.scratchTextures.count)
        renderer.scratchTextures.append(tex)
        if renderer.supportsBindless {
            renderer.scratchResourceIDs.append(tex.gpuResourceID)
        }
        renderer.scratchTextureMap[oid] = nextIdx
        return nextIdx
    }

    @discardableResult
    private func renderFrame(nowT: CFTimeInterval) -> Bool {
        guard let renderer,
              let pipeline = mediaPipeline,
              bounds.width >= 4.0,
              bounds.height >= 4.0
        else { return false }

        let ml = metalCanvas.metalLayer
        if ml.drawableSize.width < 2 || ml.drawableSize.height < 2 {
            updateDrawableSize()
        }

        renderer.beginFrameWait()
        guard let drawable = ml.nextDrawable() else {
            renderer.cancelFrameWait()
            return true
        }
        let pass = reusableRenderPass
        pass.colorAttachments[0].texture = drawable.texture
        let isDark = isDarkAppearance
        pass.colorAttachments[0].clearColor = MetalWallRenderer.linearClearColor(isDark: isDark)
        defer { pass.colorAttachments[0].texture = nil }

        guard let cb = renderer.commandQueue.makeCommandBuffer() else {
            renderer.cancelFrameWait()
            return true
        }

        let fSeq = renderer.nextFrameNumber()
        let ringSlot = renderer.activeRingSlot
        let doneSeq = renderer.completedFrameNumber
        let scale = max(1.0, ml.contentsScale)
        let vpSize = CGSize(
            width: CGFloat(drawable.texture.width) / scale,
            height: CGFloat(drawable.texture.height) / scale
        )
        let vw = Float(max(1.0, vpSize.width))
        let vh = Float(max(1.0, vpSize.height))
        let safeZoom = max(0.05, zoom)

        renderer.activeTargetPixelFormat = drawable.texture.pixelFormat
        renderer.activeEDRHeadroom = 1.0
        renderer.enableHoverLift = false
        renderer.isWindowActive = (window == nil) ? true : (window!.isKeyWindow && NSApp.isActive)
        renderer.isHighContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast

        // 1. O(K_visible) frustum query from 2D spatial hash
        let marginCanvas = 200.0 / safeZoom
        let minVisX = camX - marginCanvas
        let minVisY = camY - marginCanvas
        let maxVisX = camX + Double(vw) / safeZoom + marginCanvas
        let maxVisY = camY + Double(vh) / safeZoom + marginCanvas
        spatialHash.query(
            minX: minVisX,
            minY: minVisY,
            maxX: maxVisX,
            maxY: maxVisY,
            stamp: &queryStamp,
            stampGen: &queryStampGen,
            totalNodes: sortedNodes.count,
            into: &visibleNodeIndicesScratch
        )

        // 2. Collect Background Frames (Pass 2), Edge-Clipped SDF Ribbons (Pass 3), & Foreground Overlays (Pass 5)
        let zeroCol = SIMD4<Float>(0, 0, 0, 0)
        let accentLin = cachedAccentLinear
        let dimActive = (dimMatchedNodeIds != nil)
        let matchedSet = dimMatchedNodeIds

        func collectAllPasses() {
            bgShapesScratch.removeAll(keepingCapacity: true)
            bgTextsScratch.removeAll(keepingCapacity: true)
            ribbonVerticesScratch.removeAll(keepingCapacity: true)
            renderer.beginOverlayChromeCollection()
            textAtlas?.beginCollectPass()
            collectOrderedAtlasGeometry(
                renderer: renderer,
                isDark: isDark,
                vw: vw,
                vh: vh,
                scale: scale,
                frameSeq: fSeq,
                dimActive: dimActive,
                matchedSet: matchedSet,
                zeroCol: zeroCol,
                accentLin: accentLin
            )
        }
        collectAllPasses()
        if textAtlas?.didRotateDuringCollect == true {
            collectAllPasses()
        }

        // 3. Flush shared pipeline uploads (L0/L1/L2) + text atlas uploads BEFORE render encoder
        renderer.configureL0Sampler(lodMaxClamp: pipeline.l0LodMaxClamp)
        pipeline.encodeFrameUploadsAndSync(
            commandBuffer: cb,
            ringSlot: ringSlot,
            currentFrame: fSeq,
            completedFrame: doneSeq,
            skipHeavyUploads: false
        )
        textAtlas?.encodePendingUploads(
            commandBuffer: cb,
            ringSlot: ringSlot,
            completedFrame: doneSeq
        )

        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else {
            renderer.signalFrameCompletion(commandBuffer: cb, frameNumber: fSeq)
            cb.commit()
            return true
        }
        renderer.signalFrameCompletion(commandBuffer: cb, frameNumber: fSeq)

        // 4. Build CardInstance batch for visible image & `.pageExcerpt` nodes (with real excerpt PNG textures!)
        renderer.scratchHeroInstances.removeAll(keepingCapacity: true)
        renderer.scratchMicroInstances.removeAll(keepingCapacity: true)
        renderer.scratchTextures.removeAll(keepingCapacity: true)
        renderer.scratchResourceIDs.removeAll(keepingCapacity: true)
        renderer.scratchTextureMap.removeAll(keepingCapacity: true)
        pendingDecodeScratch.removeAll(keepingCapacity: true)

        var anyFading = false
        var anyTextureImproved = false
        let lib = appState?.libHandle
        let centerX = vw * 0.5
        let centerY = vh * 0.5
        let baseCornerRadius: Float = Float(min(14.0, max(3.0, 10.0 * safeZoom)))

        pipeline.beginFrameIndexLookup { lookupByIdx in
            for idx in visibleNodeIndicesScratch {
                let node = sortedNodes[idx]
                guard node.kind == .image || node.kind == .pageExcerpt else { continue }
                let rect = effectiveFrame(for: node)
                let sx = Float((Double(rect.origin.x) - camX) * safeZoom)
                let sy = Float((Double(rect.origin.y) - camY) * safeZoom)
                let sw = Float(Double(rect.size.width) * safeZoom)
                let sh = Float(Double(rect.size.height) * safeZoom)
                if sx + sw < -32.0 || sx > vw + 32.0 || sy + sh < -32.0 || sy > vh + 32.0 {
                    continue
                }

                let isDimmed = dimActive && !(matchedSet?.contains(node.id) ?? false)
                let dimFadeW: Float = isDimmed ? 0.22 : 1.0
                let cardAlpha: Float = isDimmed ? 0.34 : 1.0

                let desiredBucket = TextureKey.bucket(
                    forDisplayMaxSide: max(sw, sh),
                    backingScale: scale,
                    l0CellPx: pipeline.l0CellPx
                )
                let targetBucket = min(desiredBucket, 2048)

                var baseKind: Float = 0
                var baseIdx: Float = -1
                var hiKind: Float = 0
                var hiIdx: Float = -1
                var baseAtlasUv = SIMD4<Float>(0, 0, 1, 1)
                var hiAtlasUv = SIMD4<Float>(0, 0, 1, 1)
                var uvRect = SIMD4<Float>(0, 0, 1, 1)
                var baseSRGB = false
                var hiSRGB = false
                var promoteT: Float = 1.0
                var revealAlpha: Float = dimFadeW
                var boundExcerptTexture = false

                // Fix [P0-07]: `.pageExcerpt` nodes render their real cropped excerpt PNG first!
                if node.kind == .pageExcerpt,
                   let excerptPath = node.excerptImagePath,
                   !excerptPath.isEmpty
                {
                    if let cached = excerptTextureCache[excerptPath] {
                        baseKind = Float(TextureSlotKind.l2Bindless.rawValue)
                        baseIdx = Float(registerBindless(cached.texture, in: renderer))
                        baseSRGB = true
                        uvRect = Self.aspectFillUV(cardW: sw, cardH: sh, texW: cached.width, texH: cached.height)
                        boundExcerptTexture = true
                    } else if !excerptFailedPaths.contains(excerptPath) {
                        requestExcerptTextureLoad(path: excerptPath)
                    }
                }

                if !boundExcerptTexture, let itemIdx = itemIdxByItemId[node.itemId] {
                    if let hit = lookupByIdx(itemIdx, targetBucket) {
                        let binding = hit.binding
                        let bRef = binding.base
                        let hRef = binding.hi
                        if bRef.kind != .none {
                            baseKind = Float(bRef.kind.rawValue)
                            baseAtlasUv = bRef.uvRect
                            baseSRGB = (bRef.kind == .l2Bindless) && bRef.isSRGBSource
                            if bRef.kind == .l2Bindless, let t = bRef.texture {
                                baseIdx = Float(registerBindless(t, in: renderer))
                            } else {
                                baseIdx = Float(bRef.texOrSliceIndex)
                            }
                        }
                        if hRef.kind != .none {
                            hiKind = Float(hRef.kind.rawValue)
                            hiAtlasUv = hRef.uvRect
                            hiSRGB = (hRef.kind == .l2Bindless) && hRef.isSRGBSource
                            if hRef.kind == .l2Bindless, let t = hRef.texture {
                                hiIdx = Float(registerBindless(t, in: renderer))
                            } else {
                                hiIdx = Float(hRef.texOrSliceIndex)
                            }
                        }
                        let firstAt = binding.firstLoadedAt
                        if firstAt > 0.0 && (nowT - firstAt) < 0.075 {
                            let fade = Float(max(0.0, min(1.0, (nowT - firstAt) / 0.075)))
                            revealAlpha = fade * dimFadeW
                            anyFading = true
                        }
                        if bRef.kind != .none && hRef.kind != .none && binding.hiLoadedAt > 0.0 && (nowT - binding.hiLoadedAt) < 0.14 {
                            promoteT = Self.smoothstep(0.0, 1.0, Float((nowT - binding.hiLoadedAt) / 0.14))
                            anyFading = true
                        }
                        uvRect = Self.aspectFillUV(
                            cardW: sw,
                            cardH: sh,
                            texW: binding.primaryPixelWidth,
                            texH: binding.primaryPixelHeight
                        )

                        let texFP = (UInt64(bRef.kind.rawValue) << 48)
                            | (UInt64(hRef.kind.rawValue) << 32)
                            | (UInt64(max(0, binding.primaryPixelWidth)) << 16)
                            | UInt64(max(0, binding.primaryPixelHeight))

                        if let prev = decodeAttemptsByItem[itemIdx], prev.texFingerprint != texFP {
                            anyTextureImproved = true
                            decodeAttemptsByItem[itemIdx] = DecodeAttemptState(bucket: targetBucket, texFingerprint: texFP, attempts: 0)
                        }

                        // Skip upgrade requests if texture already covers native pixel dimensions
                        let alreadyAtNativeMax: Bool = {
                            guard binding.primaryPixelWidth > 0 && binding.primaryPixelHeight > 0 else { return false }
                            let native = nativePixelSize(for: itemIdx, lib: lib)
                            guard native.w > 0 && native.h > 0 else { return false }
                            return binding.primaryPixelWidth >= native.w && binding.primaryPixelHeight >= native.h
                        }()

                        if !hit.isExact && !alreadyAtNativeMax && pendingDecodeScratch.count < 240 {
                            let prev = decodeAttemptsByItem[itemIdx]
                            let sameRequestAttempts = (prev?.bucket == targetBucket && prev?.texFingerprint == texFP) ? (prev?.attempts ?? 0) : 0
                            if sameRequestAttempts < 5 {
                                decodeAttemptsByItem[itemIdx] = DecodeAttemptState(
                                    bucket: targetBucket,
                                    texFingerprint: texFP,
                                    attempts: sameRequestAttempts + 1
                                )
                                let dist = hypotf((sx + sw * 0.5) - centerX, (sy + sh * 0.5) - centerY)
                                pendingDecodeScratch.append(DecodeRequest(
                                    itemIdx: itemIdx,
                                    bucketPx: targetBucket,
                                    mediaKind: MediaKind.image.rawValue,
                                    priority: 0,
                                    sortScore: dist
                                ))
                            }
                        }
                    } else if pendingDecodeScratch.count < 240 {
                        let prev = decodeAttemptsByItem[itemIdx]
                        let sameAttempts = (prev?.bucket == targetBucket && prev?.texFingerprint == 0) ? (prev?.attempts ?? 0) : 0
                        if sameAttempts < 5 {
                            decodeAttemptsByItem[itemIdx] = DecodeAttemptState(
                                bucket: targetBucket,
                                texFingerprint: 0,
                                attempts: sameAttempts + 1
                            )
                            let dist = hypotf((sx + sw * 0.5) - centerX, (sy + sh * 0.5) - centerY)
                            pendingDecodeScratch.append(DecodeRequest(
                                itemIdx: itemIdx,
                                bucketPx: targetBucket,
                                mediaKind: MediaKind.image.rawValue,
                                priority: 0,
                                sortScore: dist
                            ))
                        }
                    }
                }

                let isSel = selectedNodeIds.contains(node.id)
                let isHov = (hoveredNodeId == node.id)
                var packedFlags: UInt32 = 0
                if baseSRGB { packedFlags |= CardPackedFlags.baseSRGB }
                if hiSRGB { packedFlags |= CardPackedFlags.hiSRGB }
                if cardAlpha < 0.998 {
                    let def = UInt32(min(255, max(0, Int(((1.0 - cardAlpha) * 255.0).rounded()))))
                    packedFlags |= (def << CardPackedFlags.alphaDeficitShift)
                }

                let isMicro = min(sw, sh) < 44.0
                let inst = CardInstance(
                    rect: SIMD4<Float>(sx, sy, sw, sh),
                    uvRect: uvRect,
                    baseAtlasUv: baseAtlasUv,
                    hiAtlasUv: hiAtlasUv,
                    tintAndFade: SIMD4<Float>(0.18, 0.20, 0.24, revealAlpha),
                    cornerRadius: isMicro ? min(baseCornerRadius, min(sw, sh) * 0.22) : baseCornerRadius,
                    packedFlags: packedFlags,
                    hoverT: isHov ? 1.0 : 0.0,
                    selectT: isSel ? -1.0 : 0.0,
                    texIndices: SIMD4<Float>(baseKind, baseIdx, hiKind, hiIdx),
                    extra: SIMD4<Float>(promoteT, isDimmed ? 0.35 : 1.0, 0.0, 0.0)
                )
                if isMicro {
                    renderer.scratchMicroInstances.append(inst)
                } else {
                    renderer.scratchHeroInstances.append(inst)
                }
            }
        }

        // Submit genuine pending decodes & bounded exponential settle (NEVER infinite 22 FPS loop!)
        if anyTextureImproved {
            decodeBackoffStep = 0
        }
        if !pendingDecodeScratch.isEmpty, let lib {
            pipeline.submitBatch(
                visible: pendingDecodeScratch,
                prefetch: [],
                lib: lib,
                preservePendingVisibleL2: true
            )
            scheduleBoundedDecodeSettle()
        }

        // === STRICT 5-PASS LAYER ORDER ([P0-06], [V-P0-03]) ===
        // Pass 1: Single-Pass Multi-Octave Fading Dot Grid Background
        encodeDotGridPass(encoder: enc, viewportSize: vpSize, backingScale: scale, isDark: isDark)

        // Pass 2: `.frame` Grouping Boxes & Frame Header Titles (strictly behind connectors & photos)
        encodeBackgroundFramesPass(encoder: enc, viewportSize: vpSize, backingScale: scale, ringSlot: ringSlot)

        // Pass 3: Node-Edge-Clipped Analytical SDF Bezier Connectors & Arrowheads (never stab card centers!)
        encodeRibbonsPass(encoder: enc, viewportSize: vpSize, backingScale: scale, ringSlot: ringSlot)

        // Pass 4: Photo & `.pageExcerpt` Cards + Marquee via shared MetalWallRenderer
        let marqueeRect: CGRect? = {
            if case .marquee(let a, let b) = dragState {
                return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
            }
            return nil
        }()
        let slice = MetalWallRenderer.LayerSliceGroup(
            microRange: 0..<renderer.scratchMicroInstances.count,
            heroRange: 0..<renderer.scratchHeroInstances.count,
            alpha: 1.0
        )
        renderer.uploadAndDrawSlices(
            encoder: enc,
            viewportSize: vpSize,
            backingScale: scale,
            isDark: isDark,
            accentLinear: accentLin,
            l0ArrayTexture: pipeline.l0ArrayTexture,
            l1ArrayTexture: pipeline.l1ArrayTexture,
            slices: [slice],
            marqueeViewportRect: marqueeRect,
            isMultiSelect: selectedNodeIds.count >= 2
        )

        // Pass 5: Notes, Swatches, Selection Rings, Resize Grips, Anchor Badges, Captions, Edge Labels & Snap Guides
        renderer.encodeOverlayChromePass(
            encoder: enc,
            viewportSize: vpSize,
            backingScale: scale,
            isDark: isDark,
            accentLinear: accentLin,
            textAtlas: textAtlas,
            ringSlot: ringSlot,
            overlayAlpha: 1.0
        )

        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
        return anyFading
    }

    private static func aspectFillUV(cardW: Float, cardH: Float, texW: Int, texH: Int) -> SIMD4<Float> {
        let cardAsp = cardW / max(1.0, cardH)
        let tw = max(1, texW)
        let th = max(1, texH)
        let texAsp = Float(tw) / Float(th)
        if texAsp > cardAsp {
            let sxSpan = cardAsp / texAsp
            let u0 = (1.0 - sxSpan) * 0.5
            return SIMD4<Float>(u0, 0, u0 + sxSpan, 1)
        } else {
            let sySpan = texAsp / cardAsp
            let v0 = (1.0 - sySpan) * 0.5
            return SIMD4<Float>(0, v0, 1, v0 + sySpan)
        }
    }

    private func nativePixelSize(for itemIdx: UInt32, lib: TroveLibraryHandle?) -> (w: Int, h: Int) {
        if let cached = nativeSizeCacheByItem[itemIdx] { return cached }
        guard let brief = lib?.itemBrief(itemIdx: itemIdx) else { return (0, 0) }
        let pair = (Int(brief.width ?? 0), Int(brief.height ?? 0))
        nativeSizeCacheByItem[itemIdx] = pair
        return pair
    }

    /// Bounded exponential backoff wake after submitting genuine decode requests — converges to 0 FPS when idle.
    private func scheduleBoundedDecodeSettle() {
        guard decodeRetryWork == nil else { return }
        let delays: [TimeInterval] = [0.035, 0.065, 0.120, 0.220, 0.360]
        guard decodeBackoffStep < delays.count else { return }
        let delay = delays[decodeBackoffStep]
        decodeBackoffStep += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.decodeRetryWork = nil
            self.requestRender()
        }
        decodeRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func requestExcerptTextureLoad(path: String) {
        guard !excerptLoadingPaths.contains(path),
              !excerptFailedPaths.contains(path),
              let device = renderer?.device
        else { return }
        guard !ICloudPlatformService.isDataless(path: path),
              FileManager.default.fileExists(atPath: path)
        else {
            excerptFailedPaths.insert(path)
            return
        }
        excerptLoadingPaths.insert(path)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let cg = AICoreMLSupport.loadCGImage(path: path, maxSide: 2048) else {
                DispatchQueue.main.async { [weak self] in
                    self?.excerptLoadingPaths.remove(path)
                    self?.excerptFailedPaths.insert(path)
                }
                return
            }
            let w = cg.width
            let h = cg.height
            guard w > 0, h > 0 else {
                DispatchQueue.main.async { [weak self] in
                    self?.excerptLoadingPaths.remove(path)
                    self?.excerptFailedPaths.insert(path)
                }
                return
            }
            let bytesPerRow = w * 4
            var pixels = [UInt8](repeating: 0, count: bytesPerRow * h)
            let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            var tex: MTLTexture? = nil
            pixels.withUnsafeMutableBytes { rawBuf in
                if let base = rawBuf.baseAddress,
                   let ctx = CGContext(
                       data: base,
                       width: w,
                       height: h,
                       bitsPerComponent: 8,
                       bytesPerRow: bytesPerRow,
                       space: cs,
                       bitmapInfo: bitmapInfo.rawValue
                   )
                {
                    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                    let desc = MTLTextureDescriptor.texture2DDescriptor(
                        pixelFormat: .rgba8Unorm_srgb,
                        width: w,
                        height: h,
                        mipmapped: false
                    )
                    desc.usage = [.shaderRead]
                    desc.storageMode = .shared
                    if let t = device.makeTexture(descriptor: desc) {
                        t.replace(
                            region: MTLRegionMake2D(0, 0, w, h),
                            mipmapLevel: 0,
                            withBytes: base,
                            bytesPerRow: bytesPerRow
                        )
                        tex = t
                    }
                }
            }
            let builtTex = tex
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.excerptLoadingPaths.remove(path)
                if let builtTex {
                    self.excerptTextureCache[path] = ExcerptTexEntry(texture: builtTex, width: w, height: h)
                    self.excerptCacheOrder.removeAll { $0 == path }
                    self.excerptCacheOrder.append(path)
                    while self.excerptCacheOrder.count > 64 {
                        let evict = self.excerptCacheOrder.removeFirst()
                        self.excerptTextureCache.removeValue(forKey: evict)
                    }
                    self.requestRender()
                } else {
                    self.excerptFailedPaths.insert(path)
                }
            }
        }
    }

    // MARK: - Pass 1 / Pass 2 / Pass 3 Encoders

    private func encodeDotGridPass(
        encoder: MTLRenderCommandEncoder,
        viewportSize: CGSize,
        backingScale: CGFloat,
        isDark: Bool
    ) {
        guard let dotGridPipeline else { return }
        let safeZoom = max(0.05, zoom)
        // Figma-grade continuous power-of-two octave dot grid: major spacing always ∈ [24, 48] pt
        let rawOctave = log2(max(1e-4, 24.0 / (28.0 * safeZoom)))
        let k = floor(rawOctave)
        let frac = rawOctave - k // 0..1
        let majorWorldStep = 28.0 * pow(2.0, k)
        let majorStepPt = majorWorldStep * safeZoom
        // f64-derived modulo origin prevents any drift even at deep canvas coordinates
        let rawOx = (-camX.truncatingRemainder(dividingBy: majorWorldStep)) * safeZoom
        let rawOy = (-camY.truncatingRemainder(dividingBy: majorWorldStep)) * safeZoom
        let ox = rawOx < 0 ? rawOx + majorStepPt : rawOx
        let oy = rawOy < 0 ? rawOy + majorStepPt : rawOy
        let minorAlpha = Self.smoothstep(0.15, 0.85, Float(1.0 - frac)) * 0.52
        let dotCol = isDark ? SIMD4<Float>(1.0, 1.0, 1.0, 0.10) : SIMD4<Float>(0.0, 0.0, 0.0, 0.11)

        var u = AtlasDotGridUniforms(
            viewport: SIMD2<Float>(Float(max(1.0, viewportSize.width)), Float(max(1.0, viewportSize.height))),
            majorOrigin: SIMD2<Float>(Float(ox), Float(oy)),
            stepAndRadii: SIMD4<Float>(Float(majorStepPt), minorAlpha, Float(1.0 / max(1.0, backingScale)), 1.05),
            dotColor: dotCol
        )
        encoder.setRenderPipelineState(dotGridPipeline)
        encoder.setVertexBytes(&u, length: MemoryLayout<AtlasDotGridUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&u, length: MemoryLayout<AtlasDotGridUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func encodeBackgroundFramesPass(
        encoder: MTLRenderCommandEncoder,
        viewportSize: CGSize,
        backingScale: CGFloat,
        ringSlot: Int
    ) {
        let slot = ((ringSlot % 3) + 3) % 3
        var u = AtlasBgUniforms(
            viewport: SIMD2<Float>(Float(max(1.0, viewportSize.width)), Float(max(1.0, viewportSize.height))),
            invScale: Float(1.0 / max(1.0, backingScale)),
            alpha: 1.0
        )

        if let bgShapePipeline, !bgShapesScratch.isEmpty {
            if bgShapesScratch.count > bgShapeCapacity {
                allocateBgShapeBuffers(capacity: bgShapesScratch.count * 2)
            }
            if slot < bgShapeBuffers.count {
                let buf = bgShapeBuffers[slot]
                _ = bgShapesScratch.withUnsafeBytes { raw in
                    memcpy(buf.contents(), raw.baseAddress!, raw.count)
                }
                encoder.setRenderPipelineState(bgShapePipeline)
                encoder.setVertexBuffer(buf, offset: 0, index: 0)
                encoder.setVertexBytes(&u, length: MemoryLayout<AtlasBgUniforms>.stride, index: 1)
                encoder.setFragmentBytes(&u, length: MemoryLayout<AtlasBgUniforms>.stride, index: 1)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: bgShapesScratch.count)
            }
        }

        if let bgTextPipeline,
           !bgTextsScratch.isEmpty,
           let tex = textAtlas?.texture,
           let samp = bgTextSampler
        {
            if bgTextsScratch.count > bgTextCapacity {
                allocateBgTextBuffers(capacity: bgTextsScratch.count * 2)
            }
            if slot < bgTextBuffers.count {
                let buf = bgTextBuffers[slot]
                _ = bgTextsScratch.withUnsafeBytes { raw in
                    memcpy(buf.contents(), raw.baseAddress!, raw.count)
                }
                let colorTex = textAtlas?.colorTexture ?? tex
                encoder.setRenderPipelineState(bgTextPipeline)
                encoder.setVertexBuffer(buf, offset: 0, index: 0)
                encoder.setVertexBytes(&u, length: MemoryLayout<AtlasBgUniforms>.stride, index: 1)
                encoder.setFragmentTexture(tex, index: 0)
                encoder.setFragmentTexture(colorTex, index: 1)
                encoder.setFragmentSamplerState(samp, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: bgTextsScratch.count)
            }
        }
    }

    private func encodeRibbonsPass(
        encoder: MTLRenderCommandEncoder,
        viewportSize: CGSize,
        backingScale: CGFloat,
        ringSlot: Int
    ) {
        guard let ribbonPipeline, !ribbonVerticesScratch.isEmpty else { return }
        if ribbonVerticesScratch.count > ribbonVertexCapacity {
            allocateRibbonBuffers(capacity: ribbonVerticesScratch.count * 2)
        }
        let slot = ((ringSlot % 3) + 3) % 3
        guard slot < ribbonVertexBuffers.count else { return }
        let buf = ribbonVertexBuffers[slot]
        _ = ribbonVerticesScratch.withUnsafeBytes { raw in
            memcpy(buf.contents(), raw.baseAddress!, raw.count)
        }
        var u = AtlasRibbonUniforms(
            viewport: SIMD2<Float>(Float(max(1.0, viewportSize.width)), Float(max(1.0, viewportSize.height))),
            alpha: 1.0,
            invScale: Float(1.0 / max(1.0, backingScale))
        )
        encoder.setRenderPipelineState(ribbonPipeline)
        encoder.setVertexBuffer(buf, offset: 0, index: 0)
        encoder.setVertexBytes(&u, length: MemoryLayout<AtlasRibbonUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&u, length: MemoryLayout<AtlasRibbonUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: ribbonVerticesScratch.count)
    }

    // MARK: - Ordered Geometry Collection (Pass 2 Frames, Pass 3 Edge-Clipped SDF Ribbons, Pass 5 Overlays)

    private func collectOrderedAtlasGeometry(
        renderer: MetalWallRenderer,
        isDark: Bool,
        vw: Float,
        vh: Float,
        scale: CGFloat,
        frameSeq: UInt64,
        dimActive: Bool,
        matchedSet: Set<String>?,
        zeroCol: SIMD4<Float>,
        accentLin: SIMD4<Float>
    ) {
        let safeZoom = max(0.05, zoom)
        let invScale = Float(1.0 / max(1.0, scale))
        let whiteText = SIMD4<Float>(0.98, 0.98, 0.99, 1.0)
        let darkInk = SIMD4<Float>(0.02, 0.02, 0.03, 0.90)
        let titleCol = isDark ? whiteText : darkInk

        // Quantize text layout widths to 16pt steps so smooth zoom never thrashes CoreText shapedCache
        func quantizedWidth(_ raw: Float, minW: Float = 24.0) -> CGFloat {
            let clamped = max(minW, raw)
            return CGFloat(max(minW, floor(clamped / 16.0) * 16.0))
        }

        // A. Nodes: `.frame` -> Pass 2 (background); `.note` / `.swatch` / badges / captions -> Pass 5 (foreground)
        for idx in visibleNodeIndicesScratch {
            let node = sortedNodes[idx]
            let rect = effectiveFrame(for: node)
            let sx = Float((Double(rect.origin.x) - camX) * safeZoom)
            let sy = Float((Double(rect.origin.y) - camY) * safeZoom)
            let sw = Float(Double(rect.size.width) * safeZoom)
            let sh = Float(Double(rect.size.height) * safeZoom)
            if sx + sw < -32.0 || sx > vw + 32.0 || sy + sh < -32.0 || sy > vh + 32.0 { continue }

            let isSel = selectedNodeIds.contains(node.id)
            let isDimmed = dimActive && !(matchedSet?.contains(node.id) ?? false)
            let alphaMul: Float = isDimmed ? 0.28 : 1.0

            switch node.kind {
            case .frame:
                // Drawn strictly in Pass 2 (BEHIND connectors and photo cards!)
                let tint = linearColor(fromHex: node.colorHex.isEmpty ? "#BAE6FD" : node.colorHex)
                let headerH = min(sh, max(20.0, Float(30.0 * min(1.3, safeZoom))))
                let radius = Float(min(12.0, max(4.0, 10.0 * safeZoom)))
                bgShapesScratch.append(
                    AtlasBgShapeInstance(
                        rect: SIMD4<Float>(sx, sy, sw, sh),
                        fillColor: SIMD4<Float>(tint.x, tint.y, tint.z, (isDark ? 0.08 : 0.07) * alphaMul),
                        strokeColor: isSel
                            ? SIMD4<Float>(accentLin.x, accentLin.y, accentLin.z, 0.92 * alphaMul)
                            : SIMD4<Float>(tint.x, tint.y, tint.z, 0.56 * alphaMul),
                        params: SIMD4<Float>(radius, isSel ? 1.8 : 1.15, 0.0, 0.0)
                    )
                )
                bgShapesScratch.append(
                    AtlasBgShapeInstance(
                        rect: SIMD4<Float>(sx + 1.0, sy + 1.0, max(4.0, sw - 2.0), headerH),
                        fillColor: SIMD4<Float>(tint.x, tint.y, tint.z, (isDark ? 0.18 : 0.20) * alphaMul),
                        strokeColor: zeroCol,
                        params: SIMD4<Float>(max(2.0, radius - 1.0), 0.0, 1.0, 0.0)
                    )
                )
                let titleFade = Self.smoothstep(48.0, 76.0, sw)
                if titleFade > 0.01, let ta = textAtlas {
                    let frameTitle = node.title.isEmpty
                        ? TroveL10n.t("moodboard.s2.frame.default_title", fallback: "分组区域")
                        : node.title
                    if let shaped = ta.shapedQuads(
                        text: frameTitle,
                        fontKind: .cardTitle,
                        maxWidthPt: quantizedWidth(sw - 20.0, minW: 24.0),
                        scale: scale,
                        currentFrame: frameSeq
                    ) {
                        let tc = SIMD4<Float>(titleCol.x, titleCol.y, titleCol.z, titleCol.w * alphaMul * titleFade)
                        emitBgText(shaped, x: sx + 10.0, y: sy + (headerH - Float(shaped.totalSizePt.height)) * 0.5, color: tc)
                    }
                }

            case .note:
                let bg = linearColor(fromHex: node.colorHex.isEmpty ? "#FEF08A" : node.colorHex)
                let radius = Float(min(12.0, max(4.0, 10.0 * safeZoom)))
                renderer.appendOverlayShape(
                    OverlayShapeInstance(
                        rect: SIMD4<Float>(sx, sy, sw, sh),
                        fillColor: SIMD4<Float>(bg.x, bg.y, bg.z, 0.96 * alphaMul),
                        strokeColor: isSel
                            ? SIMD4<Float>(accentLin.x, accentLin.y, accentLin.z, 0.95)
                            : SIMD4<Float>(0.0, 0.0, 0.0, 0.16 * alphaMul),
                        params: SIMD4<Float>(radius, isSel ? 2.0 : 0.8, 0.0, 0.0)
                    )
                )
                let noteTitleFade = Self.smoothstep(44.0, 68.0, sw) * Self.smoothstep(28.0, 44.0, sh)
                if noteTitleFade > 0.01, let ta = textAtlas {
                    let titleStr = node.title.isEmpty ? TroveL10n.t("moodboard.s2.note.default_title", fallback: "便签") : node.title
                    let ink = SIMD4<Float>(0.02, 0.02, 0.03, 0.88 * alphaMul * noteTitleFade)
                    let qW = quantizedWidth(sw - 20.0, minW: 24.0)
                    if let st = ta.shapedQuads(text: titleStr, fontKind: .cardTitle, maxWidthPt: qW, scale: scale, currentFrame: frameSeq) {
                        emitShaped(st, x: sx + 10.0, y: sy + 9.0, color: ink, vh: vh, renderer: renderer)
                    }
                    let noteBodyFade = Self.smoothstep(52.0, 78.0, sh) * noteTitleFade
                    if !node.note.isEmpty && noteBodyFade > 0.01,
                       let sb = ta.shapedQuads(text: node.note, fontKind: .cardBody, maxWidthPt: qW, scale: scale, maxLines: 4, currentFrame: frameSeq)
                    {
                        emitShaped(sb, x: sx + 10.0, y: sy + 28.0, color: SIMD4<Float>(0.04, 0.04, 0.05, 0.78 * alphaMul * noteBodyFade), vh: vh, renderer: renderer)
                    }
                }

            case .swatch:
                let hexes = node.colorHex
                    .split(separator: ",")
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let radius = Float(min(12.0, max(4.0, 10.0 * safeZoom)))
                let cardBg = isDark
                    ? SIMD4<Float>(0.05, 0.055, 0.065, 0.94 * alphaMul)
                    : SIMD4<Float>(0.93, 0.94, 0.96, 0.96 * alphaMul)
                let borderCol = isSel
                    ? accentLin
                    : (isDark ? SIMD4<Float>(1, 1, 1, 0.16 * alphaMul) : SIMD4<Float>(0, 0, 0, 0.12 * alphaMul))
                renderer.appendOverlayShape(
                    OverlayShapeInstance(
                        rect: SIMD4<Float>(sx, sy, sw, sh),
                        fillColor: cardBg,
                        strokeColor: borderCol,
                        params: SIMD4<Float>(radius, isSel ? 1.8 : 0.75, 0.0, 0.0)
                    )
                )
                let swFade = Self.smoothstep(40.0, 62.0, sw) * Self.smoothstep(24.0, 38.0, sh)
                if !hexes.isEmpty && swFade > 0.01 {
                    let pad: Float = 8.0
                    let gap: Float = 4.0
                    let count = min(8, hexes.count)
                    let topY = sy + min(24.0, sh * 0.28)
                    let bandH = max(12.0, sh - (topY - sy) - pad)
                    let bandW = max(6.0, (sw - pad * 2.0 - gap * Float(count - 1)) / Float(count))
                    let swatchRim = isDark ? SIMD4<Float>(1, 1, 1, 0.14 * alphaMul * swFade) : SIMD4<Float>(0, 0, 0, 0.12 * alphaMul * swFade)
                    for i in 0..<count {
                        let c = linearColor(fromHex: hexes[i])
                        renderer.appendOverlayShape(
                            OverlayShapeInstance(
                                rect: SIMD4<Float>(sx + pad + Float(i) * (bandW + gap), topY, bandW, bandH),
                                fillColor: SIMD4<Float>(c.x, c.y, c.z, 0.98 * alphaMul * swFade),
                                strokeColor: swatchRim,
                                params: SIMD4<Float>(4.0, 0.5, 0.0, 0.0)
                            )
                        )
                    }
                }

            case .image, .pageExcerpt:
                let isAnchored = anchorNodeIds.contains(node.id)
                let anchorFade = Self.smoothstep(30.0, 50.0, min(sw, sh))
                if isAnchored && anchorFade > 0.01 {
                    let amber = SIMD4<Float>(
                        MetalWallRenderer.srgbToLinear(0.96),
                        MetalWallRenderer.srgbToLinear(0.62),
                        MetalWallRenderer.srgbToLinear(0.08),
                        0.96 * alphaMul * anchorFade
                    )
                    if let ta = textAtlas,
                       let shaped = ta.shapedQuads(text: "⚓", fontKind: .badgePill, maxWidthPt: 20, scale: scale, currentFrame: frameSeq)
                    {
                        let pw: Float = max(20.0, Float(shaped.totalSizePt.width) + 8.0)
                        let ph: Float = 18.0
                        renderer.appendOverlayShape(
                            OverlayShapeInstance(
                                rect: SIMD4<Float>(sx + 6.0, sy + 6.0, pw, ph),
                                fillColor: SIMD4<Float>(0.02, 0.02, 0.025, 0.80 * alphaMul * anchorFade),
                                strokeColor: amber,
                                params: SIMD4<Float>(6.0, 1.0, 0.0, 0.0)
                            )
                        )
                        emitShaped(shaped, x: sx + 6.0 + (pw - Float(shaped.totalSizePt.width)) * 0.5, y: sy + 6.0 + (ph - Float(shaped.totalSizePt.height)) * 0.5, color: amber, vh: vh, renderer: renderer)
                    }
                }

                if dimActive && !isDimmed && !isSel && sw >= 24.0 {
                    renderer.appendOverlayShape(
                        OverlayShapeInstance(
                            rect: SIMD4<Float>(sx - 1.0, sy - 1.0, sw + 2.0, sh + 2.0),
                            fillColor: zeroCol,
                            strokeColor: SIMD4<Float>(accentLin.x, accentLin.y, accentLin.z, 0.65),
                            params: SIMD4<Float>(min(12.0, Float(10.0 * safeZoom)), 1.4, 0.0, 0.0)
                        )
                    )
                }

                if sw >= 32, sh >= 32 {
                    for (offset, pin) in node.annotations.enumerated() {
                        let x = sx + sw * Float(pin.x)
                        let y = sy + sh * Float(pin.y)
                        renderer.appendOverlayShape(OverlayShapeInstance(
                            rect: SIMD4<Float>(x - 9, y - 9, 18, 18),
                            fillColor: SIMD4<Float>(accentLin.x, accentLin.y, accentLin.z, alphaMul),
                            strokeColor: whiteText, params: SIMD4<Float>(9, 1, 0, 0)
                        ))
                        if let label = textAtlas?.shapedQuads(text: String(offset + 1), fontKind: .badgePill,
                            maxWidthPt: 18, scale: scale, currentFrame: frameSeq) {
                            emitShaped(label, x: x - Float(label.totalSizePt.width) * 0.5,
                                y: y - Float(label.totalSizePt.height) * 0.5, color: whiteText, vh: vh, renderer: renderer)
                        }
                    }
                }

                let captionStr: String = {
                    if node.kind == .pageExcerpt {
                        return node.title.isEmpty ? "P.\(node.sourcePageNumber ?? 1)" : node.title
                    }
                    return node.note.trimmingCharacters(in: .whitespacesAndNewlines)
                }()
                let captionFade = Self.smoothstep(68.0, 96.0, sw) * Self.smoothstep(44.0, 68.0, sh)
                if !captionStr.isEmpty && captionFade > 0.01, let ta = textAtlas,
                   let shaped = ta.shapedQuads(
                       text: captionStr,
                       fontKind: .badgePill,
                       maxWidthPt: quantizedWidth(sw - 22.0, minW: 32.0),
                       scale: scale,
                       currentFrame: frameSeq
                   )
                {
                    let pw = min(sw - 12.0, Float(shaped.totalSizePt.width) + 12.0)
                    let ph: Float = 18.0
                    let px = sx + 6.0
                    let py = sy + sh - ph - 6.0
                    renderer.appendOverlayShape(
                        OverlayShapeInstance(
                            rect: SIMD4<Float>(px, py, pw, ph),
                            fillColor: SIMD4<Float>(0.015, 0.018, 0.025, 0.76 * alphaMul * captionFade),
                            strokeColor: zeroCol,
                            params: SIMD4<Float>(5.5, 0.0, 0.0, 0.0)
                        )
                    )
                    emitShaped(shaped, x: px + 6.0, y: py + (ph - Float(shaped.totalSizePt.height)) * 0.5, color: SIMD4<Float>(0.98, 0.98, 0.99, alphaMul * captionFade), vh: vh, renderer: renderer)
                }
            }

            // Resize grip handle on single selected unlocked node
            if isWritable && selectedNodeIds.count == 1 && isSel && !node.locked,
               let grip = MoodboardLayout.grip(in: CGRect(x: CGFloat(sx), y: CGFloat(sy), width: CGFloat(sw), height: CGFloat(sh))) {
                renderer.appendOverlayShape(
                    OverlayShapeInstance(
                        rect: SIMD4<Float>(Float(grip.midX) - 7, Float(grip.midY) - 7, 14, 14),
                        fillColor: accentLin,
                        strokeColor: whiteText,
                        params: SIMD4<Float>(3.5, 0.8, 0.0, 0.0)
                    )
                )
            }
        }

        // B. Node-Edge-Clipped SDF Bezier Connectors (Pass 3) + Midpoint Labels (Pass 5)
        let edgeThickness = max(1.0, min(3.0, Float(1.45 * pow(safeZoom, 0.35))))
        let labelFade = Self.smoothstep(0.35, 0.58, Float(safeZoom))
        let edgeGap = CGFloat(max(3.0, min(6.0, 4.0 * pow(safeZoom, 0.25))))

        for edge in edges {
            guard let ia = nodeIndexById[edge.fromNodeId], let ib = nodeIndexById[edge.toNodeId] else { continue }
            let raCanvas = effectiveFrame(for: sortedNodes[ia])
            let rbCanvas = effectiveFrame(for: sortedNodes[ib])
            let raScreen = CGRect(
                x: (Double(raCanvas.origin.x) - camX) * safeZoom,
                y: (Double(raCanvas.origin.y) - camY) * safeZoom,
                width: Double(raCanvas.size.width) * safeZoom,
                height: Double(raCanvas.size.height) * safeZoom
            )
            let rbScreen = CGRect(
                x: (Double(rbCanvas.origin.x) - camX) * safeZoom,
                y: (Double(rbCanvas.origin.y) - camY) * safeZoom,
                width: Double(rbCanvas.size.width) * safeZoom,
                height: Double(rbCanvas.size.height) * safeZoom
            )

            let unionMinX = min(raScreen.minX, rbScreen.minX)
            let unionMaxX = max(raScreen.maxX, rbScreen.maxX)
            let unionMinY = min(raScreen.minY, rbScreen.minY)
            let unionMaxY = max(raScreen.maxY, rbScreen.maxY)
            if unionMaxX < -60 || unionMinX > Double(vw) + 60 || unionMaxY < -60 || unionMinY > Double(vh) + 60 {
                continue
            }

            let clipped = Self.clipBezierBetweenRects(from: raScreen, to: rbScreen, gap: edgeGap)
            let bothDimmed = dimActive
                && !(matchedSet?.contains(edge.fromNodeId) ?? false)
                && !(matchedSet?.contains(edge.toNodeId) ?? false)
            let edgeAlpha: Float = bothDimmed ? 0.20 : 0.90
            let rgb = linearColor(fromHex: edge.colorHex)
            let col = SIMD4<Float>(rgb.x, rgb.y, rgb.z, edgeAlpha)

            let midpoint = appendCubicBezierSDFRibbon(
                p0: clipped.p0,
                cp1: clipped.cp1,
                cp2: clipped.cp2,
                p1: clipped.p1,
                thickness: edgeThickness,
                invScale: invScale,
                color: col
            )

            let cleanLabel = edge.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanLabel.isEmpty, labelFade > 0.01, let ta = textAtlas,
               let shaped = ta.shapedQuads(text: cleanLabel, fontKind: .badgePill, maxWidthPt: 144, scale: scale, currentFrame: frameSeq)
            {
                let la = edgeAlpha * labelFade
                let pw = Float(shaped.totalSizePt.width) + 12.0
                let ph: Float = 18.0
                let pillBg = isDark
                    ? SIMD4<Float>(0.03, 0.035, 0.048, 0.88 * la)
                    : SIMD4<Float>(0.97, 0.975, 0.985, 0.94 * la)
                let pillText = isDark
                    ? SIMD4<Float>(0.98, 0.98, 0.99, la)
                    : SIMD4<Float>(0.06, 0.07, 0.09, la)
                renderer.appendOverlayShape(
                    OverlayShapeInstance(
                        rect: SIMD4<Float>(midpoint.x - pw * 0.5, midpoint.y - ph * 0.5, pw, ph),
                        fillColor: pillBg,
                        strokeColor: SIMD4<Float>(rgb.x, rgb.y, rgb.z, 0.65 * la),
                        params: SIMD4<Float>(6.0, 0.85, 0.0, 0.0)
                    )
                )
                emitShaped(shaped, x: midpoint.x - Float(shaped.totalSizePt.width) * 0.5, y: midpoint.y - Float(shaped.totalSizePt.height) * 0.5, color: pillText, vh: vh, renderer: renderer)
            }
        }

        // C. Snap Alignment Guides during active node drag (Pass 5 foreground overlay so always visible above cards)
        if case .movingNodes(_, _, _, _, _, let gx, let gy) = dragState {
            let guideCol = SIMD4<Float>(
                MetalWallRenderer.srgbToLinear(0.22),
                MetalWallRenderer.srgbToLinear(0.74),
                MetalWallRenderer.srgbToLinear(0.97),
                0.88
            )
            if let gx {
                let sx = Float((gx - camX) * safeZoom)
                renderer.appendOverlayShape(
                    OverlayShapeInstance(
                        rect: SIMD4<Float>(sx - 0.6, 0, 1.2, vh),
                        fillColor: guideCol,
                        strokeColor: zeroCol,
                        params: .zero
                    )
                )
            }
            if let gy {
                let sy = Float((gy - camY) * safeZoom)
                renderer.appendOverlayShape(
                    OverlayShapeInstance(
                        rect: SIMD4<Float>(0, sy - 0.6, vw, 1.2),
                        fillColor: guideCol,
                        strokeColor: zeroCol,
                        params: .zero
                    )
                )
            }
        }
    }

    /// Computes edge-clipped start/end points on the outer perimeter (+ `gap` pt breathing room) of two node rects
    /// and face-normal-aligned cubic Bezier control points so connectors NEVER stab into photo interiors.
    private static func clipBezierBetweenRects(
        from ra: CGRect,
        to rb: CGRect,
        gap: CGFloat
    ) -> (p0: CGPoint, cp1: CGPoint, cp2: CGPoint, p1: CGPoint) {
        let ca = CGPoint(x: ra.midX, y: ra.midY)
        let cb = CGPoint(x: rb.midX, y: rb.midY)

        // Inflate bounding boxes by breathing gap unless nodes already overlap
        let effectiveGap: CGFloat = ra.intersects(rb) ? 0.0 : gap
        let expA = ra.insetBy(dx: -effectiveGap, dy: -effectiveGap)
        let expB = rb.insetBy(dx: -effectiveGap, dy: -effectiveGap)

        let exitA = rayBoxIntersection(center: ca, target: cb, box: expA)
        let enterB = rayBoxIntersection(center: cb, target: ca, box: expB)

        let segDist = hypot(enterB.point.x - exitA.point.x, enterB.point.y - exitA.point.y)
        let ctrl = max(20.0, min(140.0, segDist * 0.36))

        // Align control handles gently along exit/entry face normals for clean Figma/Milanote curves
        let cp1 = CGPoint(
            x: exitA.point.x + exitA.normal.x * ctrl,
            y: exitA.point.y + exitA.normal.y * ctrl
        )
        let cp2 = CGPoint(
            x: enterB.point.x + enterB.normal.x * ctrl,
            y: enterB.point.y + enterB.normal.y * ctrl
        )
        return (exitA.point, cp1, cp2, enterB.point)
    }

    private static func rayBoxIntersection(center: CGPoint, target: CGPoint, box: CGRect) -> (point: CGPoint, normal: CGPoint) {
        let dx = target.x - center.x
        let dy = target.y - center.y
        let halfW = max(1.0, box.width * 0.5)
        let halfH = max(1.0, box.height * 0.5)

        if abs(dx) < 0.001 && abs(dy) < 0.001 {
            return (CGPoint(x: box.maxX, y: center.y), CGPoint(x: 1, y: 0))
        }

        let tx = abs(dx) > 0.0001 ? halfW / abs(dx) : CGFloat.greatestFiniteMagnitude
        let ty = abs(dy) > 0.0001 ? halfH / abs(dy) : CGFloat.greatestFiniteMagnitude

        if tx <= ty {
            let sgnX: CGFloat = dx >= 0 ? 1.0 : -1.0
            let hitX = center.x + sgnX * halfW
            let hitY = max(box.minY + 4.0, min(box.maxY - 4.0, center.y + dy * tx))
            return (CGPoint(x: hitX, y: hitY), CGPoint(x: sgnX, y: 0))
        } else {
            let sgnY: CGFloat = dy >= 0 ? 1.0 : -1.0
            let hitX = max(box.minX + 4.0, min(box.maxX - 4.0, center.x + dx * ty))
            let hitY = center.y + sgnY * halfH
            return (CGPoint(x: hitX, y: hitY), CGPoint(x: 0, y: sgnY))
        }
    }

    private func emitBgText(
        _ shaped: ShapedTextQuads,
        x originX: Float,
        y originY: Float,
        color: SIMD4<Float>
    ) {
        for q in shaped.quads {
            let qColor = q.isColor ? SIMD4<Float>(1, 1, 1, color.w) : color
            bgTextsScratch.append(
                AtlasBgTextInstance(
                    rect: SIMD4<Float>(
                        originX + Float(q.offsetPt.x),
                        originY + Float(q.offsetPt.y),
                        Float(q.sizePt.width),
                        Float(q.sizePt.height)
                    ),
                    uvRect: q.uvRect,
                    color: qColor,
                    params: SIMD4<Float>(q.isColor ? 1.0 : 0.0, 0.0, 0.0, 0.0)
                )
            )
        }
    }

    private func emitShaped(
        _ shaped: ShapedTextQuads,
        x originX: Float,
        y originY: Float,
        color: SIMD4<Float>,
        vh: Float,
        renderer: MetalWallRenderer
    ) {
        for q in shaped.quads {
            let qColor = q.isColor ? SIMD4<Float>(1, 1, 1, color.w) : color
            renderer.appendOverlayText(
                OverlayTextInstance(
                    rect: SIMD4<Float>(
                        originX + Float(q.offsetPt.x),
                        originY + Float(q.offsetPt.y),
                        Float(q.sizePt.width),
                        Float(q.sizePt.height)
                    ),
                    uvRect: q.uvRect,
                    color: qColor,
                    params: SIMD4<Float>(0.0, vh, q.isColor ? 1.0 : 0.0, 0.0)
                )
            )
        }
    }

    private func appendSDFRibbonSegment(
        from a: SIMD2<Float>,
        to b: SIMD2<Float>,
        halfWidth: Float,
        aaPad: Float,
        color: SIMD4<Float>
    ) {
        let d = b - a
        let len = hypotf(d.x, d.y)
        guard len > 0.25 else { return }
        let outerHalfW = halfWidth + aaPad
        let nUnit = SIMD2<Float>(-d.y / len, d.x / len)
        let n = nUnit * outerHalfW
        let params = SIMD2<Float>(halfWidth, 0.0)

        let v0 = AtlasRibbonVertex(pos: a - n, sdf: SIMD2<Float>(-outerHalfW, 0), color: color, params: params)
        let v1 = AtlasRibbonVertex(pos: a + n, sdf: SIMD2<Float>(+outerHalfW, 0), color: color, params: params)
        let v2 = AtlasRibbonVertex(pos: b - n, sdf: SIMD2<Float>(-outerHalfW, 0), color: color, params: params)
        let v3 = AtlasRibbonVertex(pos: b + n, sdf: SIMD2<Float>(+outerHalfW, 0), color: color, params: params)

        ribbonVerticesScratch.append(v0)
        ribbonVerticesScratch.append(v1)
        ribbonVerticesScratch.append(v2)
        ribbonVerticesScratch.append(v2)
        ribbonVerticesScratch.append(v1)
        ribbonVerticesScratch.append(v3)
    }

    /// Emits an adaptive-segment SDF anti-aliased cubic Bezier ribbon + analytical SDF arrowhead,
    /// returning the curve's true `t = 0.5` screen midpoint for accurate pill placement.
    private func appendCubicBezierSDFRibbon(
        p0: CGPoint,
        cp1: CGPoint,
        cp2: CGPoint,
        p1: CGPoint,
        thickness: Float,
        invScale: Float,
        color: SIMD4<Float>
    ) -> SIMD2<Float> {
        let sp0 = SIMD2<Float>(Float(p0.x), Float(p0.y))
        let scp1 = SIMD2<Float>(Float(cp1.x), Float(cp1.y))
        let scp2 = SIMD2<Float>(Float(cp2.x), Float(cp2.y))
        let sp1 = SIMD2<Float>(Float(p1.x), Float(p1.y))

        let midpoint = 0.125 * sp0 + 0.375 * scp1 + 0.375 * scp2 + 0.125 * sp1
        let chord = hypotf(sp1.x - sp0.x, sp1.y - sp0.y)
        guard chord > 4.0 else { return midpoint }

        // Estimate curve arc length via control polygon for adaptive tessellation [16..64]
        let polyLen = hypotf(scp1.x - sp0.x, scp1.y - sp0.y)
            + hypotf(scp2.x - scp1.x, scp2.y - scp1.y)
            + hypotf(sp1.x - scp2.x, sp1.y - scp2.y)
        let arcLenPt = 0.5 * (chord + polyLen)
        let segments = max(16, min(64, Int((arcLenPt / 9.0).rounded())))

        let headLen: Float = max(7.5, min(12.5, thickness * 4.4))
        let headHalfW: Float = headLen * 0.44
        let tanRaw = sp1 - scp2
        let tanLen = hypotf(tanRaw.x, tanRaw.y)
        let dir: SIMD2<Float> = tanLen > 0.001
            ? (tanRaw / tanLen)
            : ((sp1 - sp0) / max(0.001, chord))
        let perp = SIMD2<Float>(-dir.y, dir.x)

        // Shorten ribbon slightly so shaft joins cleanly into arrowhead base without poking past tip
        let shaftEnd = sp1 - dir * (headLen * 0.72)
        let halfW = thickness * 0.5
        let aaPad = max(1.0, invScale * 1.6)

        var prev = sp0
        for i in 1...segments {
            let t = Float(i) / Float(segments)
            let u = 1.0 - t
            let cur = (i == segments)
                ? shaftEnd
                : (u*u*u * sp0 + 3*u*u*t * scp1 + 3*u*t*t * scp2 + t*t*t * shaftEnd)
            appendSDFRibbonSegment(from: prev, to: cur, halfWidth: halfW, aaPad: aaPad, color: color)
            prev = cur
        }

        // Analytical SDF anti-aliased arrowhead quad
        let pad = aaPad
        let uMin = -pad
        let uMax = headLen + pad
        let vMax = headHalfW + pad
        let arrowParams = SIMD2<Float>(-headLen, headHalfW)

        let q0 = sp1 - dir * uMin - perp * vMax
        let q1 = sp1 - dir * uMin + perp * vMax
        let q2 = sp1 - dir * uMax - perp * vMax
        let q3 = sp1 - dir * uMax + perp * vMax

        let av0 = AtlasRibbonVertex(pos: q0, sdf: SIMD2<Float>(uMin, -vMax), color: color, params: arrowParams)
        let av1 = AtlasRibbonVertex(pos: q1, sdf: SIMD2<Float>(uMin, +vMax), color: color, params: arrowParams)
        let av2 = AtlasRibbonVertex(pos: q2, sdf: SIMD2<Float>(uMax, -vMax), color: color, params: arrowParams)
        let av3 = AtlasRibbonVertex(pos: q3, sdf: SIMD2<Float>(uMax, +vMax), color: color, params: arrowParams)

        ribbonVerticesScratch.append(av0)
        ribbonVerticesScratch.append(av1)
        ribbonVerticesScratch.append(av2)
        ribbonVerticesScratch.append(av2)
        ribbonVerticesScratch.append(av1)
        ribbonVerticesScratch.append(av3)

        return midpoint
    }

    private func linearColor(fromHex hex: String) -> SIMD3<Float> {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var intVal: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&intVal)
        let r: Float
        let g: Float
        let b: Float
        if cleaned.count == 6 {
            r = Float((intVal >> 16) & 0xFF) / 255.0
            g = Float((intVal >> 8) & 0xFF) / 255.0
            b = Float(intVal & 0xFF) / 255.0
        } else {
            r = 0.22; g = 0.74; b = 0.97
        }
        return SIMD3<Float>(
            MetalWallRenderer.srgbToLinear(r),
            MetalWallRenderer.srgbToLinear(g),
            MetalWallRenderer.srgbToLinear(b)
        )
    }

    // MARK: - Hit Testing & Frame Grouping

    private func hitTestNode(atScreen pt: CGPoint) -> MoodboardNode? {
        let cp = screenToCanvas(pt)
        var hitFrame: MoodboardNode? = nil
        for node in sortedNodes.reversed() {
            let r = effectiveFrame(for: node)
            if r.contains(cp) {
                if node.kind == .frame {
                    if hitFrame == nil { hitFrame = node }
                } else {
                    return node
                }
            }
        }
        return hitFrame
    }

    private func isOverResizeHandle(node: MoodboardNode, screenPt: CGPoint) -> Bool {
        guard isWritable, selectedNodeIds.count == 1, selectedNodeIds.contains(node.id), !node.locked else { return false }
        let r = effectiveFrame(for: node)
        let frame = CGRect(origin: canvasToScreen(r.origin), size: CGSize(width: r.width * zoom, height: r.height * zoom))
        return MoodboardLayout.grip(in: frame)?.contains(screenPt) == true
    }

    private func movingSetExpandingFrames(_ baseSelection: Set<String>) -> Set<String> {
        MoodboardLayout.movingIDs(baseSelection, nodes: sortedNodes)
    }

    // MARK: - Keyboard Handling (`Space` Lightbox, `Delete` Remove, `Esc` Deselect — Zero NSBeep!)

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods.isEmpty {
            // Space -> open selected image in Lightbox or jump back to book page
            if event.keyCode == 49 || event.charactersIgnoringModifiers == " " {
                if let selId = selectedNodeIds.first,
                   let idx = nodeIndexById[selId]
                {
                    let node = sortedNodes[idx]
                    if node.kind == .image, !node.itemId.isEmpty {
                        callbacks?.onOpenLightbox(node.itemId)
                        return
                    } else if node.kind == .pageExcerpt, !node.itemId.isEmpty {
                        callbacks?.onJumpBackToBook(node)
                        return
                    }
                }
                return
            }
            // Backspace / Forward Delete -> remove selected nodes (when writable)
            if event.keyCode == 51 || event.keyCode == 117 {
                if isWritable && !selectedNodeIds.isEmpty {
                    callbacks?.onNodeAction(.remove, Array(selectedNodeIds))
                    return
                }
                return
            }
            // Escape -> clear selection
            if event.keyCode == 53 {
                if !selectedNodeIds.isEmpty {
                    selectedNodeIds.removeAll()
                    callbacks?.onSelectionChange([])
                    requestRender()
                }
                return
            }
        }
        // Forward unhandled keys cleanly along responder chain without spurious NSBeep
        nextResponder?.keyDown(with: event)
    }

    // MARK: - Mouse, Trackpad & Authoritative 120 Hz Zoom Gestures

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let nextHover = hitTestNode(atScreen: pt)?.id
        if nextHover != hoveredNodeId {
            hoveredNodeId = nextHover
            requestRender()
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredNodeId != nil {
            hoveredNodeId = nil
            requestRender()
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let coreMods = event.modifierFlags.intersection([.control, .command, .option, .shift])
        if coreMods == .control && event.clickCount == 1 {
            if let contextMenu = menu(for: event) {
                NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
            }
            return
        }
        geodesicFlight = nil
        zoomSpring = nil
        panInertiaVel = .zero
        let pt = convert(event.locationInWindow, from: nil)
        let canvasPt = screenToCanvas(pt)
        let flags = event.modifierFlags
        let multiMod = flags.contains(.command) || flags.contains(.shift)

        if let hit = hitTestNode(atScreen: pt) {
            if event.clickCount == 2 {
                switch hit.kind {
                case .image:
                    callbacks?.onDoubleClickImage(hit.itemId)
                case .pageExcerpt:
                    callbacks?.onJumpBackToBook(hit)
                case .note, .frame:
                    callbacks?.onEditNode(hit)
                case .swatch:
                    if let firstHex = hit.colorHex.split(separator: ",").first {
                        callbacks?.onCopySwatchHex(String(firstHex).trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                }
                return
            }

            if isOverResizeHandle(node: hit, screenPt: pt) {
                dragState = .resizingNode(
                    nodeId: hit.id,
                    startCanvas: canvasPt,
                    origW: hit.w,
                    origH: hit.h,
                    aspectLocked: hit.aspectLocked,
                    curW: hit.w,
                    curH: hit.h
                )
                return
            }

            var nextSelection = selectedNodeIds
            if multiMod {
                if nextSelection.contains(hit.id) {
                    nextSelection.remove(hit.id)
                } else {
                    nextSelection.insert(hit.id)
                }
            } else if !nextSelection.contains(hit.id) {
                nextSelection = [hit.id]
            }
            if nextSelection != selectedNodeIds {
                selectedNodeIds = nextSelection
                callbacks?.onSelectionChange(nextSelection)
            }
            if isWritable && hit.canMove && nextSelection.contains(hit.id) {
                let moving = movingSetExpandingFrames(nextSelection)
                dragState = .movingNodes(
                    leadId: hit.id,
                    movingIds: moving,
                    startCanvas: canvasPt,
                    dx: 0,
                    dy: 0,
                    guideX: nil,
                    guideY: nil
                )
            } else {
                dragState = .none
            }
            requestRender()
        } else {
            if !selectedNodeIds.isEmpty && !multiMod {
                selectedNodeIds.removeAll()
                callbacks?.onSelectionChange([])
            }
            if isMarqueeMode || flags.contains(.shift) {
                dragState = .marquee(startScreen: pt, currentScreen: pt)
            } else {
                dragState = .panning(
                    startScreen: pt,
                    startCamX: camX,
                    startCamY: camY,
                    lastScreen: pt,
                    lastTime: CACurrentMediaTime(),
                    velCanvasX: 0,
                    velCanvasY: 0
                )
            }
            requestRender()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let canvasPt = screenToCanvas(pt)
        let safeZoom = max(0.05, zoom)

        switch dragState {
        case .panning(let startScreen, let startCamX, let startCamY, let lastScreen, let lastTime, let prevVx, let prevVy):
            let now = CACurrentMediaTime()
            let dt = max(0.004, now - lastTime)
            let instVx = -Double(pt.x - lastScreen.x) / (safeZoom * dt)
            let instVy = -Double(pt.y - lastScreen.y) / (safeZoom * dt)
            let vx = prevVx * 0.55 + instVx * 0.45
            let vy = prevVy * 0.55 + instVy * 0.45
            camX = startCamX - Double(pt.x - startScreen.x) / safeZoom
            camY = startCamY - Double(pt.y - startScreen.y) / safeZoom
            dragState = .panning(
                startScreen: startScreen,
                startCamX: startCamX,
                startCamY: startCamY,
                lastScreen: pt,
                lastTime: now,
                velCanvasX: vx,
                velCanvasY: vy
            )
            requestRender()

        case .marquee(let startScreen, _):
            dragState = .marquee(startScreen: startScreen, currentScreen: pt)
            let minScreen = CGPoint(x: min(startScreen.x, pt.x), y: min(startScreen.y, pt.y))
            let maxScreen = CGPoint(x: max(startScreen.x, pt.x), y: max(startScreen.y, pt.y))
            let cMin = screenToCanvas(minScreen)
            let cMax = screenToCanvas(maxScreen)
            let cRect = CGRect(x: cMin.x, y: cMin.y, width: max(1.0, cMax.x - cMin.x), height: max(1.0, cMax.y - cMin.y))
            var hits = Set<String>()
            for n in sortedNodes where !n.locked {
                if cRect.intersects(CGRect(x: n.x, y: n.y, width: n.w, height: n.h)) {
                    hits.insert(n.id)
                }
            }
            if hits != selectedNodeIds {
                selectedNodeIds = hits
                callbacks?.onSelectionChange(hits)
            }
            requestRender()

        case .movingNodes(let leadId, let movingIds, let startCanvas, _, _, _, _):
            let rawDx = Double(canvasPt.x - startCanvas.x)
            let rawDy = Double(canvasPt.y - startCanvas.y)
            var snappedDx = rawDx
            var snappedDy = rawDy
            var gX: Double? = nil
            var gY: Double? = nil
            if let leadIdx = nodeIndexById[leadId] {
                let lead = sortedNodes[leadIdx]
                let tol = 6.0 / max(0.35, safeZoom)
                var bestDx = tol
                var bestDy = tol
                let cx = lead.x + rawDx
                let cy = lead.y + rawDy
                for otherIdx in visibleNodeIndicesScratch {
                    let o = sortedNodes[otherIdx]
                    if movingIds.contains(o.id) { continue }
                    for ox in [o.x, o.x + o.w * 0.5, o.x + o.w] {
                        for lx in [cx, cx + lead.w * 0.5, cx + lead.w] {
                            let d = abs(ox - lx)
                            if d < bestDx {
                                bestDx = d
                                snappedDx = rawDx + (ox - lx)
                                gX = ox
                            }
                        }
                    }
                    for oy in [o.y, o.y + o.h * 0.5, o.y + o.h] {
                        for ly in [cy, cy + lead.h * 0.5, cy + lead.h] {
                            let d = abs(oy - ly)
                            if d < bestDy {
                                bestDy = d
                                snappedDy = rawDy + (oy - ly)
                                gY = oy
                            }
                        }
                    }
                }
            }
            dragState = .movingNodes(
                leadId: leadId,
                movingIds: movingIds,
                startCanvas: startCanvas,
                dx: snappedDx,
                dy: snappedDy,
                guideX: gX,
                guideY: gY
            )
            requestRender()

        case .resizingNode(let nodeId, let startCanvas, let origW, let origH, let aspectLocked, _, _):
            let dw = Double(canvasPt.x - startCanvas.x)
            let dh = Double(canvasPt.y - startCanvas.y)
            let size = MoodboardLayout.size(width: origW, height: origH, delta: CGSize(width: dw, height: dh), aspectLocked: aspectLocked)
            let newW = size.width
            let newH = size.height
            dragState = .resizingNode(
                nodeId: nodeId,
                startCanvas: startCanvas,
                origW: origW,
                origH: origH,
                aspectLocked: aspectLocked,
                curW: newW,
                curH: newH
            )
            requestRender()

        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        let state = dragState
        dragState = .none
        switch state {
        case .panning(_, _, _, _, let lastTime, let vx, let vy):
            let fresh = (CACurrentMediaTime() - lastTime) < 0.06
            let speed = hypot(vx, vy)
            if fresh && !isReduceMotionActive && speed > 45.0 / max(0.25, zoom) {
                let maxSpeed = 3200.0 / max(0.25, zoom)
                let scaleDown = speed > maxSpeed ? (maxSpeed / speed) : 1.0
                panInertiaVel = SIMD2<Double>(vx * scaleDown * 0.65, vy * scaleDown * 0.65)
                lastFrameTime = CACurrentMediaTime()
            } else {
                panInertiaVel = .zero
                resetDecodeSettleWindow()
                callbacks?.onCameraChange(camX, camY, zoom, true)
            }
        case .movingNodes(_, let movingIds, _, let dx, let dy, _, _):
            if abs(dx) > 0.5 || abs(dy) > 0.5 {
                callbacks?.onCommitMove(movingIds, dx, dy)
            }
        case .resizingNode(let nodeId, _, let origW, let origH, _, let curW, let curH):
            if abs(curW - origW) > 0.5 || abs(curH - origH) > 0.5 {
                callbacks?.onCommitResize(nodeId, curW, curH)
            }
        case .marquee, .none:
            break
        }
        requestRender()
    }

    override func scrollWheel(with event: NSEvent) {
        geodesicFlight = nil
        panInertiaVel = .zero
        let flags = event.modifierFlags
        let pt = convert(event.locationInWindow, from: nil)

        if flags.contains(.option) || flags.contains(.command) {
            let dy = Double(event.scrollingDeltaY)
            guard abs(dy) > 0.001 else { return }
            if event.hasPreciseScrollingDeltas {
                // Continuous trackpad ⌘/⌥+scroll -> log-space pointer-anchored zoom
                zoomSpring = nil
                let deltaLog = max(-0.35, min(0.35, dy * 0.0055))
                applyPointerAnchoredLogZoom(deltaLog: deltaLog, screenPt: pt, allowRubberBand: event.phase != .ended && event.momentumPhase != .ended)
                if event.phase == .ended || event.momentumPhase == .ended {
                    settleZoomBoundsIfNeeded(screenPt: pt)
                } else {
                    scheduleScrollSettle(screenPt: pt)
                }
            } else {
                // Discrete mouse scroll wheel -> smooth 120 Hz critically-damped log-zoom spring (~18% per notch)
                let steps = dy > 0 ? max(1.0, min(3.0, dy)) : min(-1.0, max(-3.0, dy))
                let baseLog = zoomSpring?.targetLogZoom ?? log(max(Self.minZoom, zoom))
                let targetLog = max(Self.minLogZoom, min(Self.maxLogZoom, baseLog + steps * 0.165))
                startLogZoomSpring(targetLog: targetLog, anchorScreen: pt, animated: !isReduceMotionActive)
            }
        } else {
            zoomSpring = nil
            let safeZoom = max(0.05, zoom)
            let mul: Double = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
            camX -= Double(event.scrollingDeltaX) * mul / safeZoom
            camY -= Double(event.scrollingDeltaY) * mul / safeZoom
            let isEnded = (event.phase == .ended || event.momentumPhase == .ended)
            pushZoomReadoutIfNeeded(force: isEnded)
            if isEnded {
                resetDecodeSettleWindow()
                callbacks?.onCameraChange(camX, camY, zoom, true)
            }
            requestRender()
        }
    }

    override func magnify(with event: NSEvent) {
        geodesicFlight = nil
        zoomSpring = nil
        panInertiaVel = .zero
        let pt = convert(event.locationInWindow, from: nil)

        if event.phase == .began || !isGestureZooming {
            isGestureZooming = true
            rawPinchLogZoom = log(max(Self.minZoom, zoom))
            lastZoomAnchorScreen = pt
            lastZoomAnchorCanvas = screenToCanvas(pt)
            crossed100DetentSide = zoom < 0.975 ? -1 : (zoom > 1.025 ? 1 : 0)
        }

        let deltaLog = max(-0.35, min(0.35, Double(event.magnification)))
        rawPinchLogZoom += deltaLog
        var effectiveLog = Self.rubberBandLog(rawPinchLogZoom, min: Self.minLogZoom, max: Self.maxLogZoom)

        // Subtle ±2.5% magnetic detent around 100% zoom (log == 0) + restrained haptic tap
        let detentHalfWidth = 0.0247 // ~±2.5%
        if abs(effectiveLog) < detentHalfWidth {
            if crossed100DetentSide != 0 {
                TroveHaptics.perform(.zoomDetent)
                crossed100DetentSide = 0
            }
            effectiveLog *= 0.25
        } else {
            crossed100DetentSide = effectiveLog < 0 ? -1 : 1
        }

        let anchorCanvas = screenToCanvas(pt)
        let nextZoom = exp(effectiveLog)
        zoom = nextZoom
        camX = Double(anchorCanvas.x) - Double(pt.x) / nextZoom
        camY = Double(anchorCanvas.y) - Double(pt.y) / nextZoom
        lastZoomAnchorScreen = pt
        lastZoomAnchorCanvas = anchorCanvas
        pushZoomReadoutIfNeeded(force: false)
        requestRender()

        if event.phase == .ended || event.phase == .cancelled {
            isGestureZooming = false
            settleZoomBoundsIfNeeded(screenPt: pt)
        }
    }

    private func applyPointerAnchoredLogZoom(deltaLog: Double, screenPt: CGPoint, allowRubberBand: Bool) {
        let curLog = log(max(0.05, zoom))
        let rawNext = curLog + deltaLog
        let effLog = allowRubberBand
            ? Self.rubberBandLog(rawNext, min: Self.minLogZoom, max: Self.maxLogZoom)
            : max(Self.minLogZoom, min(Self.maxLogZoom, rawNext))
        let prevSide = curLog < -0.0247 ? -1 : (curLog > 0.0247 ? 1 : 0)
        let nextSide = effLog < -0.0247 ? -1 : (effLog > 0.0247 ? 1 : 0)
        if prevSide != 0 && nextSide != prevSide {
            TroveHaptics.perform(.zoomDetent)
        }
        let anchorCanvas = screenToCanvas(screenPt)
        let nextZoom = exp(effLog)
        zoom = nextZoom
        camX = Double(anchorCanvas.x) - Double(screenPt.x) / nextZoom
        camY = Double(anchorCanvas.y) - Double(screenPt.y) / nextZoom
        pushZoomReadoutIfNeeded(force: false)
        requestRender()
    }

    private func settleZoomBoundsIfNeeded(screenPt: CGPoint) {
        pendingScrollSettleWork?.cancel()
        pendingScrollSettleWork = nil
        if zoom < Self.minZoom {
            startLogZoomSpring(targetLog: Self.minLogZoom, anchorScreen: screenPt, animated: !isReduceMotionActive)
        } else if zoom > Self.maxZoom {
            startLogZoomSpring(targetLog: Self.maxLogZoom, anchorScreen: screenPt, animated: !isReduceMotionActive)
        } else if abs(zoom - 1.0) < 0.015 {
            startLogZoomSpring(targetLog: 0.0, anchorScreen: screenPt, animated: !isReduceMotionActive)
        } else {
            pushZoomReadoutIfNeeded(force: true)
            resetDecodeSettleWindow()
            callbacks?.onCameraChange(camX, camY, zoom, true)
        }
    }

    private func scheduleScrollSettle(screenPt: CGPoint) {
        pendingScrollSettleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.settleZoomBoundsIfNeeded(screenPt: screenPt)
        }
        pendingScrollSettleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
    }

    // MARK: - Native Right-Click Context Menu (Respects Read-Only Guard `[P1-19]`)

    override func menu(for event: NSEvent) -> NSMenu? {
        let pt = convert(event.locationInWindow, from: nil)
        guard let hit = hitTestNode(atScreen: pt) else {
            // W5: Empty-canvas context menu (Paste / Add Note / Add Frame / Save Landmark / Fit All)
            let worldPt = screenToCanvas(pt)
            let emptyMenu = NSMenu()
            emptyMenu.autoenablesItems = false
            let writable = isWritable
            let roReason = appState?.readOnlyReasonMessage ?? ""

            if !writable && !roReason.isEmpty {
                let banner = NSMenuItem(title: roReason, action: nil, keyEquivalent: "")
                banner.isEnabled = false
                emptyMenu.addItem(banner)
                emptyMenu.addItem(.separator())
            }

            if ClipboardService.canPaste() {
                let pasteItem = AtlasContextMenuItem(title: TroveL10n.t("atlas.ctx.paste", fallback: "粘贴素材到画布")) { [weak self] in
                    self?.callbacks?.onEmptyCanvasPaste()
                }
                pasteItem.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
                pasteItem.isEnabled = writable
                emptyMenu.addItem(pasteItem)
                emptyMenu.addItem(.separator())
            }

            let addNote = AtlasContextMenuItem(title: TroveL10n.t("atlas.ctx.add_note_here", fallback: "在此添加便签")) { [weak self] in
                self?.callbacks?.onEmptyCanvasAddNote(worldPt)
            }
            addNote.image = NSImage(systemSymbolName: "note.text.badge.plus", accessibilityDescription: nil)
            addNote.isEnabled = writable
            emptyMenu.addItem(addNote)

            let addFrame = AtlasContextMenuItem(title: TroveL10n.t("atlas.ctx.add_frame_here", fallback: "在此添加分组框")) { [weak self] in
                self?.callbacks?.onEmptyCanvasAddFrame(worldPt)
            }
            addFrame.image = NSImage(systemSymbolName: "rectangle.dashed.badge.record", accessibilityDescription: nil)
            addFrame.isEnabled = writable
            emptyMenu.addItem(addFrame)

            emptyMenu.addItem(.separator())

            let saveLm = AtlasContextMenuItem(title: TroveL10n.t("atlas.ctx.save_landmark_here", fallback: "将当前视口存为地标")) { [weak self] in
                self?.callbacks?.onEmptyCanvasSaveLandmark()
            }
            saveLm.image = NSImage(systemSymbolName: "bookmark.fill", accessibilityDescription: nil)
            saveLm.isEnabled = writable
            emptyMenu.addItem(saveLm)

            let fitItem = AtlasContextMenuItem(title: TroveL10n.t("atlas.ctx.fit_all", fallback: "适应全部节点 (⌘0)")) { [weak self] in
                self?.fitAllNodes(topInset: 64.0, padding: 36.0, animated: true)
            }
            fitItem.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: nil)
            emptyMenu.addItem(fitItem)

            return emptyMenu
        }
        if !selectedNodeIds.contains(hit.id) {
            selectedNodeIds = [hit.id]
            callbacks?.onSelectionChange([hit.id])
            requestRender()
        }

        let menu = NSMenu()
        menu.autoenablesItems = false
        let actionIds = Array(selectedNodeIds)
        let writable = isWritable
        let roReason = appState?.readOnlyReasonMessage ?? ""

        if !writable && !roReason.isEmpty {
            let banner = NSMenuItem(title: roReason, action: nil, keyEquivalent: "")
            banner.isEnabled = false
            menu.addItem(banner)
            menu.addItem(.separator())
        }

        if hit.kind == .frame {
            let crystMenu = NSMenu()
            crystMenu.autoenablesItems = false
            for target in AtlasCrystallizeTarget.allCases {
                let item = AtlasContextMenuItem(title: target.title) { [weak self] in
                    self?.callbacks?.onCrystallizeFrame(hit, target)
                }
                item.image = NSImage(systemSymbolName: target.systemImage, accessibilityDescription: target.title)
                item.isEnabled = writable
                crystMenu.addItem(item)
            }
            let crystRoot = NSMenuItem(
                title: TroveL10n.t("atlas.ctx.crystallize_frame", fallback: "一键结晶分组框…"),
                action: nil,
                keyEquivalent: ""
            )
            crystRoot.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
            crystRoot.isEnabled = writable
            crystRoot.submenu = crystMenu
            menu.addItem(crystRoot)
            menu.addItem(.separator())
            let editItem = AtlasContextMenuItem(title: TroveL10n.t("moodboard.s2.ctx.edit_text", fallback: "编辑标题与正文…")) { [weak self] in
                self?.callbacks?.onEditNode(hit)
            }
            editItem.isEnabled = writable
            menu.addItem(editItem)
            menu.addItem(.separator())
        } else if hit.kind == .image, !hit.itemId.isEmpty {
            menu.addItem(AtlasContextMenuItem(title: TroveL10n.t("moodboard.s2.ctx.open_lightbox", fallback: "在灯箱中查看")) { [weak self] in
                self?.callbacks?.onOpenLightbox(hit.itemId)
            })
            let revealWall = AtlasContextMenuItem(title: TroveL10n.t("atlas.ctx.reveal_in_wall", fallback: "在图墙中定位")) { [weak self] in
                self?.callbacks?.onRevealInWall(hit.itemId)
            }
            revealWall.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
            menu.addItem(revealWall)

            let addTrail = AtlasContextMenuItem(title: TroveL10n.t("canvas.ctx.add_to_trail", fallback: "加入当前探索轨迹")) { [weak self] in
                self?.callbacks?.onAddToVisualTrail(hit.itemId)
            }
            addTrail.image = NSImage(systemSymbolName: "point.topleft.down.curvedto.point.bottomright.up", accessibilityDescription: nil)
            addTrail.isEnabled = writable
            menu.addItem(addTrail)
            menu.addItem(.separator())
        } else if hit.kind == .pageExcerpt, !hit.itemId.isEmpty {
            menu.addItem(AtlasContextMenuItem(title: TroveL10n.t("moodboard.s2.node.jump_book", fallback: "回跳原书页码")) { [weak self] in
                self?.callbacks?.onJumpBackToBook(hit)
            })
            menu.addItem(.separator())
        } else if hit.kind == .note {
            let editItem = AtlasContextMenuItem(title: TroveL10n.t("moodboard.s2.ctx.edit_text", fallback: "编辑标题与正文…")) { [weak self] in
                self?.callbacks?.onEditNode(hit)
            }
            editItem.isEnabled = writable
            menu.addItem(editItem)
            menu.addItem(.separator())
        }

        if hit.kind == .image || hit.kind == .pageExcerpt {
            let anchored = anchorNodeIds.contains(hit.id)
            let anchorTitle = anchored
                ? TroveL10n.t("atlas.ctx.unlock_anchor", fallback: "解除空间锚点")
                : TroveL10n.t("atlas.ctx.lock_anchor", fallback: "锁定为空间锚点")
            let anchorItem = AtlasContextMenuItem(title: anchorTitle) { [weak self] in
                self?.callbacks?.onToggleAnchor(hit.id)
            }
            anchorItem.image = NSImage(systemSymbolName: anchored ? "pin.slash" : "pin.fill", accessibilityDescription: nil)
            anchorItem.isEnabled = writable
            menu.addItem(anchorItem)
        }

        if selectedNodeIds.count == 2 {
            let pair = Array(selectedNodeIds)
            let connectTitle = TroveL10n.t("moodboard.connector.connect", fallback: "切换节点连线")
            let connItem = AtlasContextMenuItem(title: connectTitle) { [weak self] in
                self?.callbacks?.onToggleEdgeBetweenSelected(pair[0], pair[1])
            }
            connItem.isEnabled = writable
            menu.addItem(connItem)
        }

        menu.addItem(.separator())
        let lockItem = AtlasContextMenuItem(
            title: hit.locked
                ? TroveL10n.t("moodboard.s2.hud.unlock_node", fallback: "解锁节点")
                : TroveL10n.t("delivery.board.lock", fallback: "完全锁定")
        ) { [weak self] in
            self?.callbacks?.onNodeAction(.toggleLock, actionIds)
        }
        lockItem.isEnabled = writable
        menu.addItem(lockItem)
        let position = AtlasContextMenuItem(title: hit.positionLocked ? TroveL10n.t("delivery.board.unlockPos", fallback: "解锁位置") : TroveL10n.t("delivery.board.position", fallback: "锁定位置")) { [weak self] in
            self?.callbacks?.onNodeAction(.togglePositionLock, actionIds)
        }
        position.isEnabled = writable && !hit.locked
        menu.addItem(position)

        let frontItem = AtlasContextMenuItem(title: TroveL10n.t("moodboard.s2.action.bring_front", fallback: "置于顶层")) { [weak self] in
            self?.callbacks?.onNodeAction(.bringToFront, actionIds)
        }
        frontItem.isEnabled = writable
        menu.addItem(frontItem)

        let backItem = AtlasContextMenuItem(title: TroveL10n.t("moodboard.s2.action.send_back", fallback: "置于底层")) { [weak self] in
            self?.callbacks?.onNodeAction(.sendToBack, actionIds)
        }
        backItem.isEnabled = writable
        menu.addItem(backItem)

        menu.addItem(.separator())
        let removeItem = AtlasContextMenuItem(title: TroveL10n.t("moodboard.s2.node.remove", fallback: "从画板移除")) { [weak self] in
            self?.callbacks?.onNodeAction(.remove, actionIds)
        }
        removeItem.isEnabled = writable
        menu.addItem(removeItem)
        return menu
    }
}

private final class AtlasContextMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invokeAction), keyEquivalent: "")
        self.target = self
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func invokeAction() {
        handler()
    }
}

// MARK: - SwiftUI NSViewRepresentable Bridge (Coordinator-Diffed, O(1) Revision, Weak View Ref)

struct MetalAtlasCanvasRepresentable: NSViewRepresentable {
    let appState: AppState
    let zoomReadoutStore: AtlasZoomReadoutStore
    let boardId: String
    let boardRevision: UInt64
    let nodes: [MoodboardNode]
    let edges: [AtlasEdgeRecord]
    let anchorNodeIds: Set<String>
    let dimMatchedNodeIds: Set<String>?
    let selectedNodeIds: Set<String>
    let isMarqueeMode: Bool
    let isWritable: Bool
    let pendingLandmarkFlight: AtlasViewportLandmark?
    let pendingLandmarkFlightSeq: UInt64
    let pendingCameraCommand: AtlasCameraCommand?
    let pendingCameraCommandSeq: UInt64
    let callbacks: MetalAtlasCallbacks

    final class Coordinator {
        weak var hostView: MetalAtlasHostView?
        var lastFlightSeq: UInt64 = 0
        var lastCommandSeq: UInt64 = 0
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MetalAtlasHostView {
        let host = MetalAtlasHostView(appState: appState, pipeline: appState.mediaPipeline)
        host.zoomReadoutStore = zoomReadoutStore
        host.callbacks = callbacks
        context.coordinator.hostView = host
        host.updateContent(
            boardId: boardId,
            boardRevision: boardRevision,
            nodes: nodes,
            edges: edges,
            anchorNodeIds: anchorNodeIds,
            dimMatchedNodeIds: dimMatchedNodeIds,
            selectedNodeIds: selectedNodeIds,
            isMarqueeMode: isMarqueeMode,
            isWritable: isWritable
        )
        return host
    }

    func updateNSView(_ nsView: MetalAtlasHostView, context: Context) {
        nsView.zoomReadoutStore = zoomReadoutStore
        nsView.callbacks = callbacks
        nsView.updateContent(
            boardId: boardId,
            boardRevision: boardRevision,
            nodes: nodes,
            edges: edges,
            anchorNodeIds: anchorNodeIds,
            dimMatchedNodeIds: dimMatchedNodeIds,
            selectedNodeIds: selectedNodeIds,
            isMarqueeMode: isMarqueeMode,
            isWritable: isWritable
        )
        if pendingLandmarkFlightSeq != context.coordinator.lastFlightSeq,
           let lm = pendingLandmarkFlight
        {
            context.coordinator.lastFlightSeq = pendingLandmarkFlightSeq
            nsView.flyToLandmark(lm, animated: true)
        }
        if pendingCameraCommandSeq != context.coordinator.lastCommandSeq,
           let cmd = pendingCameraCommand
        {
            context.coordinator.lastCommandSeq = pendingCameraCommandSeq
            nsView.executeCameraCommand(cmd)
        }
    }
}
