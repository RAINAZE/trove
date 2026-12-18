import AppKit
import Foundation
import Metal
import QuartzCore
import SwiftUI

// MARK: - Optical Scope Modes & Dual-LUT Configuration

enum MetalScopeMode: Int32, CaseIterable, Identifiable, Sendable {
    case off = 0
    case lumaWaveform = 1
    case rgbParade = 2
    case vectorscope = 3
    case cieChromaticity = 4

    var id: Int32 { rawValue }

    var shortLabel: String {
        switch self {
        case .off:
            return TroveL10n.t("scope.mode.off", fallback: "关闭")
        case .lumaWaveform:
            return TroveL10n.t("scope.mode.waveform", fallback: "Waveform")
        case .rgbParade:
            return TroveL10n.t("scope.mode.parade", fallback: "RGB Parade")
        case .vectorscope:
            return TroveL10n.t("scope.mode.vectorscope", fallback: "Vectorscope")
        case .cieChromaticity:
            return TroveL10n.t("scope.mode.cie_uv", fallback: "CIE u'v'")
        }
    }

    /// Compact single-line HUD tab title that never wraps mid-word.
    var compactLabel: String {
        switch self {
        case .off: return shortLabel
        case .lumaWaveform: return "Luma"
        case .rgbParade: return "Parade"
        case .vectorscope: return "Vector"
        case .cieChromaticity: return "CIE"
        }
    }

    var shortcutBadge: String {
        switch self {
        case .off: return ""
        case .lumaWaveform: return "⌥W"
        case .rgbParade: return "⌥P"
        case .vectorscope: return "⌥D"
        case .cieChromaticity: return "⌥D"
        }
    }

    var tooltipWithShortcut: String {
        let badge = shortcutBadge
        return badge.isEmpty ? shortLabel : "\(shortLabel) (\(badge))"
    }

    /// Toggles `⌥W` (Waveform), `⌥P` (Parade), or cycles `⌥D` (Vectorscope -> CIE 1976 u'v' -> Off).
    mutating func handleShortcutKey(_ key: Character) {
        switch key {
        case "w":
            self = (self == .lumaWaveform) ? .off : .lumaWaveform
        case "p":
            self = (self == .rgbParade) ? .off : .rgbParade
        case "d":
            switch self {
            case .vectorscope: self = .cieChromaticity
            case .cieChromaticity: self = .off
            default: self = .vectorscope
            }
        default:
            break
        }
    }
}

/// Source color encoding hint for `MetalScopeEngine` compute analysis.
enum MetalScopeInputEncoding: Int32, Sendable {
    /// Texture already contains linear Display P3 (e.g. `.bgra8Unorm_srgb` hardware-linearized or `.rgba16Float` Extended Linear P3).
    case linearDisplayP3 = 0
    /// Texture contains gamma-encoded Display P3 bytes (e.g. `.bgra8Unorm` / `.rgba8Unorm`).
    case encodedDisplayP3 = 1
    /// Texture contains gamma-encoded sRGB / Rec.709 bytes (e.g. LUT stage source plate).
    case encodedSRGB = 2
}

/// Optional GPU LUT evaluation parameters so LUTGrade / DualLUT stages can analyze graded pixels
/// directly on GPU without allocating an intermediate offscreen render target.
struct MetalScopeLUTParams {
    let lutA: MTLTexture?
    let domainMinA: SIMD3<Float>
    let domainMaxA: SIMD3<Float>
    let sizeA: Float
    let intensityA: Float

    let lutB: MTLTexture?
    let domainMinB: SIMD3<Float>
    let domainMaxB: SIMD3<Float>
    let sizeB: Float
    let intensityB: Float

    let isDualOverlay: Bool
    let bypass: Bool
    let interpMode: Int32
    let inputSpace: Int32
    let logDirection: Int32
}

// MARK: - GPU Uniform Structs (16-Byte Aligned)

private struct ScopeComputeUniformsGPU {
    var srcSize: SIMD2<UInt32>
    var strideXY: SIMD2<UInt32>
    var mode: Int32                  // MetalScopeMode.rawValue
    var inputEncoding: Int32         // MetalScopeInputEncoding.rawValue
    var isHDR: Int32                 // 0 = SDR (IRE), 1 = HDR (PQ nits)
    var isDualOverlay: Int32         // 0 = single source, 1 = Dual-LUT A(cyan) vs B(amber)
    var headroom: Float              // display/content EDR headroom (1.0 = 203 nits)
    var bypass: Int32
    var interpMode: Int32
    var inputSpace: Int32
    var logDirection: Int32
    var _pad0: Int32 = 0
    var _pad1: Int32 = 0
    var _pad2: Int32 = 0
    var domMinAIntensity: SIMD4<Float>
    var domMaxASize: SIMD4<Float>
    var domMinBIntensity: SIMD4<Float>
    var domMaxBSize: SIMD4<Float>
}

private struct ScopeResolveUniformsGPU {
    var viewportSize: SIMD2<Float>
    var mode: Int32
    var isHDR: Int32
    var isDualOverlay: Int32
    var gain: Float
    var _pad0: Float = 0
    var _pad1: Float = 0
}

// MARK: - Process-Wide Shared Metal Scope Shader Library & PSO Cache

final class MetalScopeEngine: @unchecked Sendable {
    static let shared = MetalScopeEngine()

    /// Strictly <= 1.28 MiB total intermediate GPU buffer footprint per active scope session:
    /// 4 planes × 256 × 256 × 4 B = 1,048,576 B (1.00 MiB) + 64 B atomic stats = 1,048,640 B (<= 1.28 MiB).
    static let scatterGridDim: Int = 256
    static let scatterPlanes: Int = 4
    static let scatterBufferBytes: Int = scatterPlanes * scatterGridDim * scatterGridDim * MemoryLayout<UInt32>.stride
    static let statsBufferBytes: Int = 16 * MemoryLayout<UInt32>.stride
    static let maxBudgetBytes: Int = 1_342_177 // 1.28 MiB hard cap

    /// Reusable MSL 2.4 EL Zone ±6 EV Exposure False Color helper (0 extra pass, 0 B VRAM).
    /// Anchored at Scene-Linear Display P3 18% middle gray (`Y_P3 = 0.18 -> 0 EV`).
    nonisolated static let elZoneMSL: String = """
    // Ed Lachman ASC EL Zone ±6 EV exposure false color anchored at 18% middle gray (Y_P3 = 0.18 -> 0 EV).
    // Expects linear Display P3 RGB; returns linear Display P3 false-color RGB for both SDR and EDR targets.
    inline float3 troveELZoneColorEncoded(float ev) {
        if (ev < -5.5) return float3(0.08, 0.04, 0.15); // <= -6 EV (Black / Deep Violet)
        if (ev < -4.5) return float3(0.30, 0.14, 0.56); // -5 EV (Violet)
        if (ev < -3.5) return float3(0.11, 0.30, 0.86); // -4 EV (Royal Blue)
        if (ev < -2.5) return float3(0.14, 0.56, 0.92); // -3 EV (Sky Blue)
        if (ev < -1.5) return float3(0.12, 0.78, 0.84); // -2 EV (Cyan)
        if (ev < -0.5) return float3(0.39, 0.44, 0.49); // -1 EV (Cool Shadow Gray)
        if (ev <  0.5) return float3(0.50, 0.50, 0.50); //  0 EV (18% Middle Gray)
        if (ev <  1.5) return float3(0.26, 0.72, 0.30); // +1 EV (Skin / Highlight Green)
        if (ev <  2.5) return float3(0.72, 0.88, 0.20); // +2 EV (Chartreuse)
        if (ev <  3.5) return float3(0.96, 0.84, 0.14); // +3 EV (Yellow)
        if (ev <  4.5) return float3(0.96, 0.52, 0.12); // +4 EV (Orange)
        if (ev <  5.5) return float3(0.88, 0.16, 0.16); // +5 EV (Red)
        if (ev <  6.5) return float3(0.92, 0.24, 0.62); // +6 EV (Magenta)
        return float3(1.00, 1.00, 1.00);                // > +6 EV (Over-Clip White)
    }

    inline float3 troveELZoneFalseColorLinearP3(float3 linP3) {
        float y = max(dot(max(linP3, float3(0.0)), kDisplayP3Luma), 1e-5);
        float ev = log2(y / 0.18);
        return troveSrgbToLinear(troveELZoneColorEncoded(ev));
    }

    inline float3 troveELZoneFalseColorEncodedP3(float3 encodedP3) {
        float3 linP3 = troveSrgbToLinear(clamp(encodedP3, float3(0.0), float3(1.0)));
        float y = max(dot(linP3, kDisplayP3Luma), 1e-5);
        float ev = log2(y / 0.18);
        return troveELZoneColorEncoded(ev);
    }
    """

    /// Full runtime-compilable MSL 2.4 compute + resolve shader suite (pure CLT compatible).
    nonisolated static let mslSource: String = """
    #include <metal_stdlib>
    using namespace metal;

    \(TroveStageMetalHelpers.fullscreenQuadVertexMSL)
    \(RenderColorSpace.mslColorScienceHelpers)
    \(LutWallRenderer.tetrahedralAndLogMSL)

    struct ScopeComputeUniforms {
        uint2  srcSize;
        uint2  strideXY;
        int    mode;
        int    inputEncoding;
        int    isHDR;
        int    isDualOverlay;
        float  headroom;
        int    bypass;
        int    interpMode;
        int    inputSpace;
        int    logDirection;
        int    _pad0;
        int    _pad1;
        int    _pad2;
        float4 domMinAIntensity;
        float4 domMaxASize;
        float4 domMinBIntensity;
        float4 domMaxBSize;
    };

    struct ScopeResolveUniforms {
        float2 viewportSize;
        int    mode;
        int    isHDR;
        int    isDualOverlay;
        float  gain;
        float  _pad0;
        float  _pad1;
    };

    // Exact Display P3 (D65) linear -> CIE XYZ (D65) 3x3 matrix (column-major)
    constant float3x3 kTroveP3LinearToXYZ = float3x3(
        float3(0.48657095, 0.22897456, 0.00000000),
        float3(0.26566769, 0.69173852, 0.04511338),
        float3(0.19821729, 0.07928691, 1.04394437)
    );

    inline float troveLinearToSrgbScalar(float x) {
        float c = clamp(x, 0.0, 1.0);
        return (c <= 0.0031308) ? (c * 12.92) : (1.055 * pow(c, 1.0 / 2.4) - 0.055);
    }

    inline float3 scopeToLinearP3(float3 raw, int encoding) {
        if (encoding == 1) {
            return troveSrgbToLinear(clamp(raw, float3(0.0), float3(1.0)));
        } else if (encoding == 2) {
            float3 lin709 = troveSrgbToLinear(clamp(raw, float3(0.0), float3(1.0)));
            return max(kTroveSRGBLinearToDisplayP3 * lin709, float3(0.0));
        }
        return max(raw, float3(0.0));
    }

    inline float3 scopeDisplayEncode(float3 linP3, int isHDR) {
        if (isHDR != 0) {
            // Map linear Display P3 (1.0 = 203 nits BT.2408) onto ST.2084 PQ [0..1] (0..10,000 nits)
            float3 nitsNorm = clamp(linP3 * (203.0 / 10000.0), float3(0.0), float3(1.0));
            return trovePQEncode(nitsNorm);
        }
        return troveLinearToSrgb(clamp(linP3, float3(0.0), float3(1.0)));
    }

    inline float scopeLumaEncode(float3 linP3, int isHDR) {
        float y = max(0.0, dot(linP3, kDisplayP3Luma));
        if (isHDR != 0) {
            return trovePQEncodeScalar(clamp(y * (203.0 / 10000.0), 0.0, 1.0));
        }
        return troveLinearToSrgbScalar(clamp(y, 0.0, 1.0));
    }

    inline void scatterSample(
        float3 linP3,
        float uNorm,
        int mode,
        int isHDR,
        int dualSlot, // 0 = single/A, 1 = dual B
        int isDualOverlay,
        device atomic_uint* scatter,
        device atomic_uint* stats
    ) {
        const uint N = 256u;
        const uint planeStride = N * N;

        if (mode == 1) {
            // Luma Waveform
            uint xBin = min(N - 1u, uint(clamp(uNorm, 0.0, 0.9999) * float(N)));
            float yVal = scopeLumaEncode(linP3, isHDR);
            uint yBin = min(N - 1u, uint(clamp(yVal, 0.0, 0.9999) * float(N)));
            uint plane = (isDualOverlay != 0 && dualSlot == 1) ? 1u : 0u;
            uint c = atomic_fetch_add_explicit(&scatter[plane * planeStride + yBin * N + xBin], 1u, memory_order_relaxed) + 1u;
            atomic_fetch_max_explicit(&stats[plane], c, memory_order_relaxed);
            if (isDualOverlay == 0) {
                float3 enc = scopeDisplayEncode(linP3, isHDR);
                uint qR = uint(enc.r * 255.0 + 0.5);
                uint qG = uint(enc.g * 255.0 + 0.5);
                uint qB = uint(enc.b * 255.0 + 0.5);
                atomic_fetch_add_explicit(&scatter[1u * planeStride + yBin * N + xBin], qR, memory_order_relaxed);
                atomic_fetch_add_explicit(&scatter[2u * planeStride + yBin * N + xBin], qG, memory_order_relaxed);
                atomic_fetch_add_explicit(&scatter[3u * planeStride + yBin * N + xBin], qB, memory_order_relaxed);
            }
        } else if (mode == 2) {
            // RGB Parade
            float3 enc = scopeDisplayEncode(linP3, isHDR);
            uint yR = min(N - 1u, uint(clamp(enc.r, 0.0, 0.9999) * float(N)));
            uint yG = min(N - 1u, uint(clamp(enc.g, 0.0, 0.9999) * float(N)));
            uint yB = min(N - 1u, uint(clamp(enc.b, 0.0, 0.9999) * float(N)));
            if (isDualOverlay != 0) {
                // Pack A in x=[0..127] and B in x=[128..255] across planes 0(R), 1(G), 2(B)
                uint xHalf = min(127u, uint(clamp(uNorm, 0.0, 0.9999) * 128.0));
                uint xBin = (dualSlot == 1) ? (128u + xHalf) : xHalf;
                uint cR = atomic_fetch_add_explicit(&scatter[0u * planeStride + yR * N + xBin], 1u, memory_order_relaxed) + 1u;
                uint cG = atomic_fetch_add_explicit(&scatter[1u * planeStride + yG * N + xBin], 1u, memory_order_relaxed) + 1u;
                uint cB = atomic_fetch_add_explicit(&scatter[2u * planeStride + yB * N + xBin], 1u, memory_order_relaxed) + 1u;
                uint statIdx = (dualSlot == 1) ? 1u : 0u;
                atomic_fetch_max_explicit(&stats[statIdx], max(cR, max(cG, cB)), memory_order_relaxed);
            } else {
                uint xBin = min(N - 1u, uint(clamp(uNorm, 0.0, 0.9999) * float(N)));
                uint cR = atomic_fetch_add_explicit(&scatter[0u * planeStride + yR * N + xBin], 1u, memory_order_relaxed) + 1u;
                uint cG = atomic_fetch_add_explicit(&scatter[1u * planeStride + yG * N + xBin], 1u, memory_order_relaxed) + 1u;
                uint cB = atomic_fetch_add_explicit(&scatter[2u * planeStride + yB * N + xBin], 1u, memory_order_relaxed) + 1u;
                atomic_fetch_max_explicit(&stats[0], max(cR, max(cG, cB)), memory_order_relaxed);
            }
        } else if (mode == 3) {
            // Vectorscope (BT.709/P3 Cb-Cr polar plane, scaled to [-0.55, +0.55])
            float3 enc = scopeDisplayEncode(linP3, isHDR);
            float cb = -0.114572 * enc.r - 0.385428 * enc.g + 0.500000 * enc.b;
            float cr =  0.500000 * enc.r - 0.454153 * enc.g - 0.045847 * enc.b;
            float nx = clamp(cb / 1.12 + 0.5, 0.0, 0.9999);
            float ny = clamp(cr / 1.12 + 0.5, 0.0, 0.9999);
            uint xBin = min(N - 1u, uint(nx * float(N)));
            uint yBin = min(N - 1u, uint(ny * float(N)));
            uint plane = (isDualOverlay != 0 && dualSlot == 1) ? 1u : 0u;
            uint c = atomic_fetch_add_explicit(&scatter[plane * planeStride + yBin * N + xBin], 1u, memory_order_relaxed) + 1u;
            atomic_fetch_max_explicit(&stats[plane], c, memory_order_relaxed);
            if (isDualOverlay == 0) {
                atomic_fetch_add_explicit(&scatter[1u * planeStride + yBin * N + xBin], uint(enc.r * 255.0 + 0.5), memory_order_relaxed);
                atomic_fetch_add_explicit(&scatter[2u * planeStride + yBin * N + xBin], uint(enc.g * 255.0 + 0.5), memory_order_relaxed);
                atomic_fetch_add_explicit(&scatter[3u * planeStride + yBin * N + xBin], uint(enc.b * 255.0 + 0.5), memory_order_relaxed);
            }
        } else if (mode == 4) {
            // CIE 1976 u'v' Uniform Chromaticity Diagram
            float3 xyz = max(kTroveP3LinearToXYZ * linP3, float3(0.0));
            float denom = xyz.x + 15.0 * xyz.y + 3.0 * xyz.z;
            if (denom > 1e-5) {
                float uPrime = (4.0 * xyz.x) / denom;
                float vPrime = (9.0 * xyz.y) / denom;
                float nx = clamp(uPrime / 0.65, 0.0, 0.9999);
                float ny = clamp(vPrime / 0.65, 0.0, 0.9999);
                uint xBin = min(N - 1u, uint(nx * float(N)));
                uint yBin = min(N - 1u, uint(ny * float(N)));
                uint plane = (isDualOverlay != 0 && dualSlot == 1) ? 1u : 0u;
                uint c = atomic_fetch_add_explicit(&scatter[plane * planeStride + yBin * N + xBin], 1u, memory_order_relaxed) + 1u;
                atomic_fetch_max_explicit(&stats[plane], c, memory_order_relaxed);
                if (isDualOverlay == 0) {
                    float3 enc = scopeDisplayEncode(linP3, isHDR);
                    atomic_fetch_add_explicit(&scatter[1u * planeStride + yBin * N + xBin], uint(enc.r * 255.0 + 0.5), memory_order_relaxed);
                    atomic_fetch_add_explicit(&scatter[2u * planeStride + yBin * N + xBin], uint(enc.g * 255.0 + 0.5), memory_order_relaxed);
                    atomic_fetch_add_explicit(&scatter[3u * planeStride + yBin * N + xBin], uint(enc.b * 255.0 + 0.5), memory_order_relaxed);
                }
            }
        }
    }

    kernel void troveScopeClearKernel(
        device uint* scatter [[buffer(0)]],
        device uint* stats [[buffer(1)]],
        uint gid [[thread_position_in_grid]]
    ) {
        if (gid < 4u * 256u * 256u) {
            scatter[gid] = 0u;
        }
        if (gid < 16u) {
            stats[gid] = 0u;
        }
    }

    kernel void troveScopeAccumulate2DKernel(
        texture2d<float, access::read> srcTex [[texture(0)]],
        device atomic_uint* scatter [[buffer(0)]],
        device atomic_uint* stats [[buffer(1)]],
        constant ScopeComputeUniforms& u [[buffer(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint2 coord = gid * max(u.strideXY, uint2(1u));
        if (coord.x >= u.srcSize.x || coord.y >= u.srcSize.y) {
            return;
        }
        float4 px = srcTex.read(coord);
        float3 linP3 = scopeToLinearP3(px.rgb, u.inputEncoding);
        float uNorm = float(coord.x) / float(max(1u, u.srcSize.x - 1u));
        scatterSample(linP3, uNorm, u.mode, u.isHDR, 0, 0, scatter, stats);
    }

    kernel void troveScopeAccumulateLUTKernel(
        texture2d<float, access::read> srcTex [[texture(0)]],
        texture3d<float> lutATex [[texture(1)]],
        texture3d<float> lutBTex [[texture(2)]],
        sampler samp [[sampler(0)]],
        device atomic_uint* scatter [[buffer(0)]],
        device atomic_uint* stats [[buffer(1)]],
        constant ScopeComputeUniforms& u [[buffer(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint2 coord = gid * max(u.strideXY, uint2(1u));
        if (coord.x >= u.srcSize.x || coord.y >= u.srcSize.y) {
            return;
        }
        float3 origSRGB = srcTex.read(coord).rgb;
        float uNorm = float(coord.x) / float(max(1u, u.srcSize.x - 1u));

        float3 gradedA = origSRGB;
        if (u.bypass == 0 && u.domMaxASize.w >= 2.0) {
            gradedA = evalLUT3DManaged(
                origSRGB,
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
        }
        float3 linP3A = max(kTroveSRGBLinearToDisplayP3 * troveSrgbToLinear(clamp(gradedA, 0.0, 1.0)), float3(0.0));
        scatterSample(linP3A, uNorm, u.mode, u.isHDR, 0, u.isDualOverlay, scatter, stats);

        if (u.isDualOverlay != 0) {
            float3 gradedB = origSRGB;
            if (u.bypass == 0 && u.domMaxBSize.w >= 2.0) {
                gradedB = evalLUT3DManaged(
                    origSRGB,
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
            float3 linP3B = max(kTroveSRGBLinearToDisplayP3 * troveSrgbToLinear(clamp(gradedB, 0.0, 1.0)), float3(0.0));
            scatterSample(linP3B, uNorm, u.mode, u.isHDR, 1, 1, scatter, stats);
        }
    }

    // SDF helper: distance from point p to segment a..b
    inline float sdSegment(float2 p, float2 a, float2 b) {
        float2 pa = p - a;
        float2 ba = b - a;
        float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
        return length(pa - ba * h);
    }

    // SDF helper: hollow square target box centered at c with half-extent r
    inline float sdTargetBox(float2 p, float2 c, float r) {
        float2 d = abs(p - c) - float2(r);
        float outer = length(max(d, float2(0.0))) + min(max(d.x, d.y), 0.0);
        return abs(outer);
    }

    inline float logExposure(uint rawCount, uint maxCount, float gain) {
        if (rawCount == 0u) return 0.0;
        float normMax = max(8.0, float(maxCount));
        float num = log(1.0 + gain * float(rawCount));
        float den = log(1.0 + gain * normMax);
        return clamp(num / max(den, 1e-4), 0.0, 1.0);
    }

    fragment float4 troveScopeResolveFragment(
        TroveStageQuadVSOut in [[stage_in]],
        device const uint* scatter [[buffer(0)]],
        device const uint* stats [[buffer(1)]],
        constant ScopeResolveUniforms& u [[buffer(2)]]
    ) {
        const uint N = 256u;
        const uint planeStride = N * N;
        float2 uv = in.uv; // (0,0) top-left, (1,1) bottom-right
        float2 plotUV = float2(uv.x, 1.0 - uv.y); // (0,0) bottom-left, (1,1) top-right
        float2 px = in.uv * max(u.viewportSize, float2(1.0));
        float2 pxSize = 1.0 / max(u.viewportSize, float2(1.0));
        float aa = max(pxSize.x, pxSize.y) * 1.45;

        float3 bg = float3(0.045, 0.048, 0.058);
        float3 outCol = bg;
        float gain = max(1.0, u.gain);
        uint maxA = max(1u, stats[0]);
        uint maxB = max(1u, stats[1]);

        if (u.mode == 1) {
            // 1. Luma Waveform with IRE (SDR) or PQ nits (HDR) graticule
            // Horizontal graticules: SDR 0, 25, 50, 75, 100 IRE + 18% middle gray (~46 IRE)
            // HDR PQ ticks: 100 nits (0.508), 203 nits (0.581), 1000 nits (0.752), 4000 nits (0.903)
            float ticksSDR[5] = { 0.02, 0.25, 0.50, 0.75, 0.98 };
            float ticksHDR[5] = { 0.02, 0.508, 0.581, 0.752, 0.903 };
            for (int i = 0; i < 5; i++) {
                float ty = (u.isHDR != 0) ? ticksHDR[i] : ticksSDR[i];
                float d = abs(plotUV.y - ty);
                float line = 1.0 - smoothstep(0.0, pxSize.y * 1.25, d);
                float3 gridTint = (i == 2 && u.isHDR != 0) ? float3(0.32, 0.28, 0.16) : float3(0.18, 0.20, 0.24);
                outCol = mix(outCol, gridTint, line * 0.65);
            }
            // 18% middle-gray subtle dashed marker for SDR (~46 IRE)
            if (u.isHDR == 0) {
                float dMid = abs(plotUV.y - 0.461);
                float dash = step(0.5, fract(px.x / 10.0));
                float line = (1.0 - smoothstep(0.0, pxSize.y * 1.1, dMid)) * dash;
                outCol = mix(outCol, float3(0.28, 0.28, 0.20), line * 0.55);
            }

            uint xBin = min(N - 1u, uint(clamp(plotUV.x, 0.0, 0.9999) * float(N)));
            uint yBin = min(N - 1u, uint(clamp(plotUV.y, 0.0, 0.9999) * float(N)));
            uint idx = yBin * N + xBin;
            if (u.isDualOverlay != 0) {
                float eA = logExposure(scatter[0u * planeStride + idx], maxA, gain);
                float eB = logExposure(scatter[1u * planeStride + idx], maxB, gain);
                float3 colA = float3(0.12, 0.86, 0.98) * eA; // Cyan = LUT A
                float3 colB = float3(1.00, 0.62, 0.14) * eB; // Amber = LUT B
                outCol += colA + colB;
            } else {
                uint cnt = scatter[0u * planeStride + idx];
                float e = logExposure(cnt, maxA, gain);
                if (cnt > 0u) {
                    float inv = 1.0 / (float(cnt) * 255.0);
                    float3 avgRGB = clamp(float3(
                        float(scatter[1u * planeStride + idx]) * inv,
                        float(scatter[2u * planeStride + idx]) * inv,
                        float(scatter[3u * planeStride + idx]) * inv
                    ), float3(0.15), float3(1.0));
                    float3 phosphor = mix(float3(0.22, 0.94, 0.62), avgRGB, 0.45);
                    outCol += phosphor * (0.28 + 0.95 * e) * step(0.001, e);
                }
            }
        } else if (u.mode == 2) {
            // 2. RGB Parade (3 separated columns: R | G | B)
            float ticks[5] = { 0.02, 0.25, 0.50, 0.75, 0.98 };
            for (int i = 0; i < 5; i++) {
                float d = abs(plotUV.y - ticks[i]);
                float line = 1.0 - smoothstep(0.0, pxSize.y * 1.2, d);
                outCol = mix(outCol, float3(0.18, 0.20, 0.24), line * 0.6);
            }
            // Column separators at 1/3 and 2/3
            for (int c = 1; c <= 2; c++) {
                float d = abs(plotUV.x - float(c) / 3.0);
                float line = 1.0 - smoothstep(0.0, pxSize.x * 1.4, d);
                outCol = mix(outCol, float3(0.28, 0.30, 0.36), line * 0.8);
            }

            float scaledX = plotUV.x * 3.0;
            uint ch = min(2u, uint(floor(scaledX)));
            float localX = fract(scaledX);
            uint yBin = min(N - 1u, uint(clamp(plotUV.y, 0.0, 0.9999) * float(N)));

            if (u.isDualOverlay != 0) {
                uint xHalf = min(127u, uint(clamp(localX, 0.0, 0.9999) * 128.0));
                float eA = logExposure(scatter[ch * planeStride + yBin * N + xHalf], maxA, gain);
                float eB = logExposure(scatter[ch * planeStride + yBin * N + (128u + xHalf)], maxB, gain);
                outCol += float3(0.12, 0.86, 0.98) * eA + float3(1.00, 0.62, 0.14) * eB;
            } else {
                uint xBin = min(N - 1u, uint(clamp(localX, 0.0, 0.9999) * float(N)));
                float e = logExposure(scatter[ch * planeStride + yBin * N + xBin], maxA, gain);
                float3 chTint = (ch == 0u) ? float3(1.0, 0.26, 0.24)
                              : ((ch == 1u) ? float3(0.24, 0.96, 0.42)
                                            : float3(0.28, 0.56, 1.0));
                outCol += chTint * e * 1.15;
            }
        } else if (u.mode == 3) {
            // 3. Vectorscope (square-aspect centered polar plot with I-Line + Rec.709/P3 75% & 100% target boxes)
            float aspect = u.viewportSize.x / max(u.viewportSize.y, 1.0);
            float2 centered = (plotUV - 0.5) * float2(max(aspect, 1.0), max(1.0 / aspect, 1.0));
            float2 vUV = centered + 0.5;
            float r = length(centered);

            // Outer 100% & 75% circles + crosshairs
            float ring100 = 1.0 - smoothstep(0.0, aa * 1.1, abs(r - 0.446));
            float ring75  = 1.0 - smoothstep(0.0, aa * 1.1, abs(r - 0.335));
            float axisH   = (1.0 - smoothstep(0.0, aa, abs(centered.y))) * step(r, 0.455);
            float axisV   = (1.0 - smoothstep(0.0, aa, abs(centered.x))) * step(r, 0.455);
            outCol = mix(outCol, float3(0.22, 0.25, 0.30), max(max(ring100, ring75 * 0.7), max(axisH, axisV) * 0.45) * 0.75);

            // Skin-Tone I-Line (123 deg in Cb/Cr plane -> (-0.5446, +0.8387)) & Q-Line
            float2 iDir = float2(-0.544639, 0.838671);
            float dILine = sdSegment(centered, float2(0.0), iDir * 0.445);
            float iLineMask = 1.0 - smoothstep(0.0, aa * 1.2, dILine);
            outCol = mix(outCol, float3(0.95, 0.68, 0.42), iLineMask * 0.78);

            // Rec.709 / P3 75% primary & secondary target boxes (Cb, Cr scaled by 1/1.12)
            float2 targets75[6] = {
                float2(-0.086,  0.375) / 1.12, // R
                float2( 0.289,  0.341) / 1.12, // Mg
                float2( 0.375, -0.034) / 1.12, // B
                float2( 0.086, -0.375) / 1.12, // Cy
                float2(-0.289, -0.341) / 1.12, // G
                float2(-0.375,  0.034) / 1.12  // Yl
            };
            float3 targetCols[6] = {
                float3(0.95, 0.28, 0.28),
                float3(0.92, 0.32, 0.88),
                float3(0.32, 0.56, 0.98),
                float3(0.22, 0.88, 0.94),
                float3(0.28, 0.90, 0.42),
                float3(0.96, 0.88, 0.24)
            };
            for (int t = 0; t < 6; t++) {
                float dBox = sdTargetBox(centered, targets75[t], 0.022);
                float boxMask = 1.0 - smoothstep(0.0, aa * 1.1, dBox);
                outCol = mix(outCol, targetCols[t], boxMask * 0.78);
                float dBox100 = sdTargetBox(centered, targets75[t] * (1.0 / 0.75), 0.015);
                float box100Mask = 1.0 - smoothstep(0.0, aa * 1.0, dBox100);
                outCol = mix(outCol, targetCols[t] * 0.65, box100Mask * 0.45);
            }

            if (vUV.x >= 0.0 && vUV.x < 1.0 && vUV.y >= 0.0 && vUV.y < 1.0) {
                uint xBin = min(N - 1u, uint(vUV.x * float(N)));
                uint yBin = min(N - 1u, uint(vUV.y * float(N)));
                uint idx = yBin * N + xBin;
                if (u.isDualOverlay != 0) {
                    float eA = logExposure(scatter[0u * planeStride + idx], maxA, gain * 1.4);
                    float eB = logExposure(scatter[1u * planeStride + idx], maxB, gain * 1.4);
                    outCol += float3(0.12, 0.86, 0.98) * eA + float3(1.00, 0.62, 0.14) * eB;
                } else {
                    uint cnt = scatter[0u * planeStride + idx];
                    float e = logExposure(cnt, maxA, gain * 1.4);
                    if (cnt > 0u) {
                        float inv = 1.0 / (float(cnt) * 255.0);
                        float3 avgRGB = clamp(float3(
                            float(scatter[1u * planeStride + idx]) * inv,
                            float(scatter[2u * planeStride + idx]) * inv,
                            float(scatter[3u * planeStride + idx]) * inv
                        ), float3(0.18), float3(1.0));
                        outCol += mix(float3(0.25, 0.95, 0.75), avgRGB, 0.75) * (0.25 + 0.95 * e);
                    }
                }
            }
        } else if (u.mode == 4) {
            // 4. CIE 1976 u'v' Uniform Chromaticity Diagram
            float aspect = u.viewportSize.x / max(u.viewportSize.y, 1.0);
            float2 centered = (plotUV - 0.5) * float2(max(aspect, 1.0), max(1.0 / aspect, 1.0));
            float2 uvBox = centered + 0.5;
            float2 upvp = uvBox * 0.65; // u', v' in [0, 0.65]

            // Subtle 0.1 u'v' grid
            float gx = abs(fract(upvp.x * 10.0) - 0.5);
            float gy = abs(fract(upvp.y * 10.0) - 0.5);
            if (uvBox.x >= 0.0 && uvBox.x <= 1.0 && uvBox.y >= 0.0 && uvBox.y <= 1.0) {
                float gl = max(1.0 - smoothstep(0.0, aa * 6.5, abs(gx - 0.5)), 1.0 - smoothstep(0.0, aa * 6.5, abs(gy - 0.5)));
                outCol = mix(outCol, float3(0.13, 0.15, 0.19), gl * 0.45);
            }

            // Gamut triangles in CIE 1976 (u', v'):
            // Rec.709 / sRGB: R(0.4507, 0.5229), G(0.1250, 0.5625), B(0.1754, 0.1579)
            float2 sR = float2(0.4507, 0.5229), sG = float2(0.1250, 0.5625), sB = float2(0.1754, 0.1579);
            // Display P3:     R(0.4962, 0.5256), G(0.0987, 0.5777), B(0.1754, 0.1579)
            float2 pR = float2(0.4962, 0.5256), pG = float2(0.0987, 0.5777), pB = float2(0.1754, 0.1579);
            // Rec.2020:       R(0.5566, 0.5165), G(0.0556, 0.5868), B(0.1593, 0.1258)
            float2 rR = float2(0.5566, 0.5165), rG = float2(0.0556, 0.5868), rB = float2(0.1593, 0.1258);
            // D65 White Point: (0.1978, 0.4683)
            float2 d65 = float2(0.1978, 0.4683);

            float dRec2020 = min(sdSegment(upvp, rR, rG), min(sdSegment(upvp, rG, rB), sdSegment(upvp, rB, rR)));
            float dP3      = min(sdSegment(upvp, pR, pG), min(sdSegment(upvp, pG, pB), sdSegment(upvp, pB, pR)));
            float dSRGB    = min(sdSegment(upvp, sR, sG), min(sdSegment(upvp, sG, sB), sdSegment(upvp, sB, sR)));
            float dWhite   = min(sdSegment(upvp, d65 - float2(0.012, 0.0), d65 + float2(0.012, 0.0)),
                                 sdSegment(upvp, d65 - float2(0.0, 0.012), d65 + float2(0.0, 0.012)));

            float aaUV = aa * 0.65;
            outCol = mix(outCol, float3(0.56, 0.42, 0.88), (1.0 - smoothstep(0.0, aaUV * 1.15, dRec2020)) * 0.55);
            outCol = mix(outCol, float3(0.95, 0.68, 0.22), (1.0 - smoothstep(0.0, aaUV * 1.25, dP3)) * 0.80);
            outCol = mix(outCol, float3(0.24, 0.82, 0.96), (1.0 - smoothstep(0.0, aaUV * 1.25, dSRGB)) * 0.85);
            outCol = mix(outCol, float3(0.96, 0.96, 0.98), (1.0 - smoothstep(0.0, aaUV * 1.1, dWhite)) * 0.90);

            if (uvBox.x >= 0.0 && uvBox.x < 1.0 && uvBox.y >= 0.0 && uvBox.y < 1.0) {
                uint xBin = min(N - 1u, uint(uvBox.x * float(N)));
                uint yBin = min(N - 1u, uint(uvBox.y * float(N)));
                uint idx = yBin * N + xBin;
                if (u.isDualOverlay != 0) {
                    float eA = logExposure(scatter[0u * planeStride + idx], maxA, gain * 1.6);
                    float eB = logExposure(scatter[1u * planeStride + idx], maxB, gain * 1.6);
                    outCol += float3(0.12, 0.86, 0.98) * eA + float3(1.00, 0.62, 0.14) * eB;
                } else {
                    uint cnt = scatter[0u * planeStride + idx];
                    float e = logExposure(cnt, maxA, gain * 1.6);
                    if (cnt > 0u) {
                        float inv = 1.0 / (float(cnt) * 255.0);
                        float3 avgRGB = clamp(float3(
                            float(scatter[1u * planeStride + idx]) * inv,
                            float(scatter[2u * planeStride + idx]) * inv,
                            float(scatter[3u * planeStride + idx]) * inv
                        ), float3(0.20), float3(1.0));
                        outCol += mix(float3(0.95, 0.95, 0.98), avgRGB, 0.82) * (0.28 + 0.92 * e);
                    }
                }
            }
        }

        return float4(clamp(outCol, float3(0.0), float3(1.0)), 1.0);
    }
    """

    final class DeviceBundle {
        let device: MTLDevice
        let commandQueue: MTLCommandQueue?
        let library: MTLLibrary?
        let clearPSO: MTLComputePipelineState?
        let accumulate2DPSO: MTLComputePipelineState?
        let accumulateLUTPSO: MTLComputePipelineState?
        let resolvePSO: MTLRenderPipelineState?
        let sampler3D: MTLSamplerState?
        let identityLUTTex: MTLTexture?
        let compileError: String?

        init(device: MTLDevice) {
            self.device = device
            self.commandQueue = device.makeCommandQueue()
            self.sampler3D = TroveStageMetalHelpers.makeLinearClampSampler(device: device, includeR: true)
            self.identityLUTTex = LUT3DAsset.makeIdentity(size: 2).makeMetal3DTexture(device: device)

            let opts = MTLCompileOptions()
            opts.languageVersion = .version2_4
            do {
                let lib = try device.makeLibrary(source: MetalScopeEngine.mslSource, options: opts)
                self.library = lib
                self.clearPSO = lib.makeFunction(name: "troveScopeClearKernel").flatMap {
                    try? device.makeComputePipelineState(function: $0)
                }
                self.accumulate2DPSO = lib.makeFunction(name: "troveScopeAccumulate2DKernel").flatMap {
                    try? device.makeComputePipelineState(function: $0)
                }
                self.accumulateLUTPSO = lib.makeFunction(name: "troveScopeAccumulateLUTKernel").flatMap {
                    try? device.makeComputePipelineState(function: $0)
                }
                self.resolvePSO = TroveStageMetalHelpers.makeRenderPipeline(
                    device: device,
                    library: lib,
                    fragmentName: "troveScopeResolveFragment",
                    pixelFormat: .bgra8Unorm
                )
                if clearPSO != nil && accumulate2DPSO != nil && accumulateLUTPSO != nil && resolvePSO != nil {
                    self.compileError = nil
                } else {
                    let msg = "[MetalScopeEngine] One or more scope PSOs returned nil"
                    self.compileError = msg
                    fputs("\(msg)\n", stderr)
                    TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
                }
            } catch {
                let msg = "[MetalScopeEngine] Metal shader compile failed: \(error.localizedDescription)"
                self.library = nil
                self.clearPSO = nil
                self.accumulate2DPSO = nil
                self.accumulateLUTPSO = nil
                self.resolvePSO = nil
                self.compileError = msg
                fputs("\(msg)\n", stderr)
                TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
            }
        }

        var isComplete: Bool {
            commandQueue != nil
                && clearPSO != nil
                && accumulate2DPSO != nil
                && accumulateLUTPSO != nil
                && resolvePSO != nil
                && sampler3D != nil
        }
    }

    private let lock = NSLock()
    private var bundles: [ObjectIdentifier: DeviceBundle] = [:]

    private init() {}

    func bundle(for device: MTLDevice) -> DeviceBundle {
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

    /// Public static self-test entrypoint for `TroveVerify` asserting non-nil runtime MSL compilation
    /// of all `MetalScopeEngine` Compute & Resolve PSOs + strict VRAM budget compliance.
    nonisolated static func verifyMetalPipelines(
        device: MTLDevice? = TroveMetalCapabilities.sharedDevice
    ) -> (ok: Bool, error: String?) {
        guard let dev = device else { return (false, "No MTLDevice available") }
        guard scatterBufferBytes + statsBufferBytes <= maxBudgetBytes else {
            return (false, "Scope buffer budget \(scatterBufferBytes + statsBufferBytes) exceeds \(maxBudgetBytes) B")
        }
        let b = MetalScopeEngine.shared.bundle(for: dev)
        if b.isComplete {
            return (true, nil)
        }
        return (false, b.compileError ?? "MetalScopeEngine PSO bundle incomplete")
    }
}

// MARK: - Lazy-Allocated Per-Stage GPU Scope Session (0 B VRAM When Off / Purged On Exit)

final class MetalScopeSession {
    let device: MTLDevice
    private var scatterBuf: MTLBuffer? = nil
    private var statsBuf: MTLBuffer? = nil

    init(device: MTLDevice) {
        self.device = device
    }

    var allocatedVRAMBytes: Int {
        var total = 0
        if let s = scatterBuf { total += s.length }
        if let st = statsBuf { total += st.length }
        return total
    }

    /// Lazily allocates `1.00 MiB` (`<= 1.28 MiB` budget) GPU-private scatter buffers ONLY when an optical scope is open.
    private func ensureBuffersAllocated() -> (scatter: MTLBuffer, stats: MTLBuffer)? {
        if let s = scatterBuf, let st = statsBuf {
            return (s, st)
        }
        guard let s = device.makeBuffer(
            length: MetalScopeEngine.scatterBufferBytes,
            options: [.storageModePrivate]
        ),
        let st = device.makeBuffer(
            length: MetalScopeEngine.statsBufferBytes,
            options: [.storageModePrivate]
        ) else {
            return nil
        }
        s.label = "TroveScopeScatter1MiB"
        st.label = "TroveScopeStats64B"
        scatterBuf = s
        statsBuf = st
        return (s, st)
    }

    /// Immediately marks intermediate GPU buffers `.empty` and drops references so VRAM drops to `0 B`.
    func releaseGPU() {
        if let s = scatterBuf {
            _ = s.setPurgeableState(.empty)
            scatterBuf = nil
        }
        if let st = statsBuf {
            _ = st.setPurgeableState(.empty)
            statsBuf = nil
        }
    }

    /// Encodes a pure-GPU single-scatter + resolve scope pass onto `targetLayer` with zero CPU readback.
    @discardableResult
    func renderScope(
        into targetLayer: CAMetalLayer,
        sourceTexture: MTLTexture,
        mode: MetalScopeMode,
        inputEncoding: MetalScopeInputEncoding,
        isHDR: Bool,
        headroom: Float = 1.0,
        lutParams: MetalScopeLUTParams? = nil
    ) -> Bool {
        guard mode != .off else {
            releaseGPU()
            return false
        }
        let bundle = MetalScopeEngine.shared.bundle(for: device)
        guard bundle.isComplete,
              let queue = bundle.commandQueue,
              let clearPSO = bundle.clearPSO,
              let acc2DPSO = bundle.accumulate2DPSO,
              let accLUTPSO = bundle.accumulateLUTPSO,
              let resolvePSO = bundle.resolvePSO,
              let buffers = ensureBuffersAllocated(),
              targetLayer.drawableSize.width >= 2,
              targetLayer.drawableSize.height >= 2,
              let drawable = targetLayer.nextDrawable(),
              let cmdBuf = queue.makeCommandBuffer()
        else { return false }

        // Adaptive sampling stride keeps analysis <= ~512x288 points (~0.15M pixels, < 0.25 ms on Apple Silicon).
        let srcW = max(1, sourceTexture.width)
        let srcH = max(1, sourceTexture.height)
        let strideX = max(1, srcW / 512)
        let strideY = max(1, srcH / 288)
        let gridW = max(1, (srcW + strideX - 1) / strideX)
        let gridH = max(1, (srcH + strideY - 1) / strideY)

        let isDual = (lutParams?.isDualOverlay == true)
        var computeUniforms = ScopeComputeUniformsGPU(
            srcSize: SIMD2<UInt32>(UInt32(srcW), UInt32(srcH)),
            strideXY: SIMD2<UInt32>(UInt32(strideX), UInt32(strideY)),
            mode: mode.rawValue,
            inputEncoding: inputEncoding.rawValue,
            isHDR: isHDR ? 1 : 0,
            isDualOverlay: isDual ? 1 : 0,
            headroom: max(1.0, headroom),
            bypass: (lutParams?.bypass == true) ? 1 : 0,
            interpMode: lutParams?.interpMode ?? 0,
            inputSpace: lutParams?.inputSpace ?? 0,
            logDirection: lutParams?.logDirection ?? 0,
            domMinAIntensity: SIMD4<Float>(
                lutParams?.domainMinA.x ?? 0,
                lutParams?.domainMinA.y ?? 0,
                lutParams?.domainMinA.z ?? 0,
                lutParams?.intensityA ?? 1
            ),
            domMaxASize: SIMD4<Float>(
                lutParams?.domainMaxA.x ?? 1,
                lutParams?.domainMaxA.y ?? 1,
                lutParams?.domainMaxA.z ?? 1,
                lutParams?.sizeA ?? 0
            ),
            domMinBIntensity: SIMD4<Float>(
                lutParams?.domainMinB.x ?? 0,
                lutParams?.domainMinB.y ?? 0,
                lutParams?.domainMinB.z ?? 0,
                lutParams?.intensityB ?? 1
            ),
            domMaxBSize: SIMD4<Float>(
                lutParams?.domainMaxB.x ?? 1,
                lutParams?.domainMaxB.y ?? 1,
                lutParams?.domainMaxB.z ?? 1,
                lutParams?.sizeB ?? 0
            )
        )

        // Pass 1 & 2: Compute Clear + Compute Scatter
        guard let compEnc = cmdBuf.makeComputeCommandEncoder() else { return false }
        compEnc.label = "TroveScopeCompute"
        compEnc.setComputePipelineState(clearPSO)
        compEnc.setBuffer(buffers.scatter, offset: 0, index: 0)
        compEnc.setBuffer(buffers.stats, offset: 0, index: 1)
        let totalUints = MetalScopeEngine.scatterPlanes * MetalScopeEngine.scatterGridDim * MetalScopeEngine.scatterGridDim
        let clearTG = min(256, clearPSO.maxTotalThreadsPerThreadgroup)
        compEnc.dispatchThreadgroups(
            MTLSize(width: (totalUints + clearTG - 1) / clearTG, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: clearTG, height: 1, depth: 1)
        )

        if let lutParams, let fallbackLUT = bundle.identityLUTTex, let samp = bundle.sampler3D {
            compEnc.setComputePipelineState(accLUTPSO)
            compEnc.setTexture(sourceTexture, index: 0)
            compEnc.setTexture(lutParams.lutA ?? fallbackLUT, index: 1)
            compEnc.setTexture(lutParams.lutB ?? fallbackLUT, index: 2)
            compEnc.setSamplerState(samp, index: 0)
            compEnc.setBuffer(buffers.scatter, offset: 0, index: 0)
            compEnc.setBuffer(buffers.stats, offset: 0, index: 1)
            compEnc.setBytes(&computeUniforms, length: MemoryLayout<ScopeComputeUniformsGPU>.stride, index: 2)
            let tgW = min(16, accLUTPSO.threadExecutionWidth)
            let tgH = max(1, min(16, accLUTPSO.maxTotalThreadsPerThreadgroup / tgW))
            compEnc.dispatchThreadgroups(
                MTLSize(width: (gridW + tgW - 1) / tgW, height: (gridH + tgH - 1) / tgH, depth: 1),
                threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1)
            )
        } else {
            compEnc.setComputePipelineState(acc2DPSO)
            compEnc.setTexture(sourceTexture, index: 0)
            compEnc.setBuffer(buffers.scatter, offset: 0, index: 0)
            compEnc.setBuffer(buffers.stats, offset: 0, index: 1)
            compEnc.setBytes(&computeUniforms, length: MemoryLayout<ScopeComputeUniformsGPU>.stride, index: 2)
            let tgW = min(16, acc2DPSO.threadExecutionWidth)
            let tgH = max(1, min(16, acc2DPSO.maxTotalThreadsPerThreadgroup / tgW))
            compEnc.dispatchThreadgroups(
                MTLSize(width: (gridW + tgW - 1) / tgW, height: (gridH + tgH - 1) / tgH, depth: 1),
                threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1)
            )
        }
        compEnc.endEncoding()

        // Pass 3: Pure GPU Fragment Resolve straight onto CAMetalLayer (0 CPU readback)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.045, green: 0.048, blue: 0.058, alpha: 1.0)
        guard let renEnc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return false }
        renEnc.label = "TroveScopeResolve"
        renEnc.setRenderPipelineState(resolvePSO)
        var resolveUniforms = ScopeResolveUniformsGPU(
            viewportSize: SIMD2<Float>(Float(targetLayer.drawableSize.width), Float(targetLayer.drawableSize.height)),
            mode: mode.rawValue,
            isHDR: isHDR ? 1 : 0,
            isDualOverlay: isDual ? 1 : 0,
            gain: 6.5
        )
        renEnc.setFragmentBuffer(buffers.scatter, offset: 0, index: 0)
        renEnc.setFragmentBuffer(buffers.stats, offset: 0, index: 1)
        renEnc.setFragmentBytes(&resolveUniforms, length: MemoryLayout<ScopeResolveUniformsGPU>.stride, index: 2)
        renEnc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        renEnc.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()
        return true
    }

    deinit {
        releaseGPU()
    }
}

// MARK: - Live Shared Scope Surface Host (Bridged Into All 4 Optical Stages)

@MainActor
final class MetalScopeSurfaceController: ObservableObject {
    var onStateChanged: (() -> Void)? = nil

    @Published var mode: MetalScopeMode = .off {
        didSet {
            if mode == .off {
                releaseGPU()
            } else {
                triggerScopeRedraw()
            }
            onStateChanged?()
        }
    }
    @Published var elZoneEnabled: Bool = false {
        didSet {
            onStateChanged?()
        }
    }
    @Published var isHDR: Bool = false
    @Published var isDualLUT: Bool = false
    @Published var labelA: String = "A"
    @Published var labelB: String = "B"

    fileprivate weak var scopeNSView: MetalScopeDisplayNSView?
    private var latestSourceTexture: MTLTexture? = nil
    private var latestEncoding: MetalScopeInputEncoding = .linearDisplayP3
    private var latestHeadroom: Float = 1.0
    private var latestLUTParams: MetalScopeLUTParams? = nil

    var currentAllocatedVRAMBytes: Int {
        scopeNSView?.allocatedVRAMBytes ?? 0
    }

    func updateFrameSource(
        texture: MTLTexture?,
        encoding: MetalScopeInputEncoding,
        isHDR: Bool,
        headroom: Float = 1.0,
        lutParams: MetalScopeLUTParams? = nil
    ) {
        self.latestSourceTexture = texture
        self.latestEncoding = encoding
        self.latestHeadroom = headroom
        self.latestLUTParams = lutParams
        if self.isHDR != isHDR { self.isHDR = isHDR }
        let dual = (lutParams?.isDualOverlay == true)
        if self.isDualLUT != dual { self.isDualLUT = dual }
        if mode != .off {
            triggerScopeRedraw()
        }
    }

    func triggerScopeRedraw() {
        guard mode != .off, let view = scopeNSView, let tex = latestSourceTexture else { return }
        view.render(
            sourceTexture: tex,
            mode: mode,
            inputEncoding: latestEncoding,
            isHDR: isHDR,
            headroom: latestHeadroom,
            lutParams: latestLUTParams
        )
    }

    func handleScopeKey(_ key: Character) -> Bool {
        switch key {
        case "w", "p", "d":
            mode.handleShortcutKey(key)
            return true
        case "e":
            elZoneEnabled.toggle()
            return true
        default:
            return false
        }
    }

    func releaseGPU() {
        latestSourceTexture = nil
        latestLUTParams = nil
        scopeNSView?.releaseGPU()
    }
}

final class MetalScopeDisplayNSView: NSView {
    private let device: MTLDevice?
    private var session: MetalScopeSession?

    override init(frame frameRect: NSRect) {
        let dev = TroveMetalCapabilities.sharedDevice
        self.device = dev
        self.session = dev.map { MetalScopeSession(device: $0) }
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        TroveStageMetalHelpers.makeCAMetalLayer(
            device: device,
            pixelFormat: .bgra8Unorm,
            colorSpaceName: CGColorSpace.displayP3
        )
    }

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    var allocatedVRAMBytes: Int {
        session?.allocatedVRAMBytes ?? 0
    }

    override func layout() {
        super.layout()
        TroveStageMetalHelpers.syncDrawableSize(of: metalLayer, in: self)
    }

    func render(
        sourceTexture: MTLTexture,
        mode: MetalScopeMode,
        inputEncoding: MetalScopeInputEncoding,
        isHDR: Bool,
        headroom: Float,
        lutParams: MetalScopeLUTParams?
    ) {
        guard let ml = metalLayer else { return }
        TroveStageMetalHelpers.syncDrawableSize(of: ml, in: self)
        if session == nil, let dev = device {
            session = MetalScopeSession(device: dev)
        }
        _ = session?.renderScope(
            into: ml,
            sourceTexture: sourceTexture,
            mode: mode,
            inputEncoding: inputEncoding,
            isHDR: isHDR,
            headroom: headroom,
            lutParams: lutParams
        )
    }

    func releaseGPU() {
        session?.releaseGPU()
    }

    deinit {
        session?.releaseGPU()
    }
}

private struct MetalScopeDisplayRepresentable: NSViewRepresentable {
    @ObservedObject var controller: MetalScopeSurfaceController

    func makeNSView(context: Context) -> MetalScopeDisplayNSView {
        let v = MetalScopeDisplayNSView(frame: .zero)
        controller.scopeNSView = v
        DispatchQueue.main.async { [weak controller] in
            controller?.triggerScopeRedraw()
        }
        return v
    }

    func updateNSView(_ nsView: MetalScopeDisplayNSView, context: Context) {
        if controller.scopeNSView !== nsView {
            controller.scopeNSView = nsView
        }
        if controller.mode == .off {
            nsView.releaseGPU()
        } else {
            controller.triggerScopeRedraw()
        }
    }

    static func dismantleNSView(_ nsView: MetalScopeDisplayNSView, coordinator: ()) {
        nsView.releaseGPU()
    }
}

// MARK: - On-Demand Zero-Default-Chrome Optical Scope & EL Zone HUD Overlay

struct MetalScopeOverlayHUD: View {
    @ObservedObject var controller: MetalScopeSurfaceController
    var alignment: Alignment = .bottomLeading

    private static let elZoneStops: [(label: String, color: Color)] = [
        ("-6", Color(red: 0.08, green: 0.04, blue: 0.15)),
        ("-5", Color(red: 0.30, green: 0.14, blue: 0.56)),
        ("-4", Color(red: 0.11, green: 0.30, blue: 0.86)),
        ("-3", Color(red: 0.14, green: 0.56, blue: 0.92)),
        ("-2", Color(red: 0.12, green: 0.78, blue: 0.84)),
        ("-1", Color(red: 0.39, green: 0.44, blue: 0.49)),
        ("0",  Color(red: 0.50, green: 0.50, blue: 0.50)),
        ("+1", Color(red: 0.26, green: 0.72, blue: 0.30)),
        ("+2", Color(red: 0.72, green: 0.88, blue: 0.20)),
        ("+3", Color(red: 0.96, green: 0.84, blue: 0.14)),
        ("+4", Color(red: 0.96, green: 0.52, blue: 0.12)),
        ("+5", Color(red: 0.88, green: 0.16, blue: 0.16)),
        ("+6", Color(red: 0.92, green: 0.24, blue: 0.62)),
    ]

    var body: some View {
        // Strict Day-0 / Zero-Chrome invariant: render nothing when both scopes and EL Zone are off.
        if controller.mode != .off || controller.elZoneEnabled {
            VStack(alignment: .leading, spacing: 8) {
                if controller.elZoneEnabled {
                    elZoneLegendStrip
                }
                if controller.mode != .off {
                    scopeCard
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        }
    }

    private var elZoneLegendStrip: some View {
        let closeTip = TroveL10n.t("scope.elzone.close", fallback: "关闭 EL Zone 曝光伪色 (⌥E)")
            .replacingOccurrences(of: "(E)", with: "(⌥E)")
        return HStack(spacing: 4) {
            Text(TroveL10n.t("scope.elzone.title", fallback: "EL Zone ±6 EV"))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.trailing, 4)

            HStack(spacing: 2) {
                ForEach(Self.elZoneStops, id: \.label) { stop in
                    VStack(spacing: 2) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(stop.color)
                            .frame(width: 14, height: 7)
                        Text(stop.label)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }

            Button {
                controller.elZoneEnabled = false
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help(closeTip)
            .accessibilityLabel(closeTip)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .troveDarkStageGlassCard(cornerRadius: 10, interactive: false)
    }

    private var scopeCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                HStack(spacing: 2) {
                    ForEach([MetalScopeMode.lumaWaveform, .rgbParade, .vectorscope, .cieChromaticity]) { m in
                        let active = (controller.mode == m)
                        Button {
                            controller.mode = m
                        } label: {
                            Text(m.compactLabel)
                                .font(.caption2.weight(active ? .semibold : .medium))
                                .foregroundStyle(active ? Color.white : Color.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .background(active ? Color.accentColor : Color.clear, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                        .help(m.tooltipWithShortcut)
                        .accessibilityLabel(m.tooltipWithShortcut)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 4)

                if controller.isHDR {
                    Text(TroveL10n.t("scope.scale.pq_nits", fallback: "PQ nits"))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } else if controller.mode == .lumaWaveform || controller.mode == .rgbParade {
                    Text(TroveL10n.t("scope.scale.ire", fallback: "0–100 IRE"))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                Button {
                    controller.mode = .off
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("scope.action.close", fallback: "关闭示波器并释放显存"))
                .accessibilityLabel(TroveL10n.t("scope.action.close", fallback: "关闭示波器并释放显存"))
            }

            MetalScopeDisplayRepresentable(controller: controller)
                .frame(width: 276, height: 156)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5)
                )

            if controller.isDualLUT {
                HStack(spacing: 10) {
                    Label(controller.labelA, systemImage: "circle.fill")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.cyan)
                        .lineLimit(1)
                    Label(controller.labelB, systemImage: "circle.fill")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(TroveL10n.t("scope.dual.hint", fallback: "双色叠加对比"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            } else if controller.mode == .cieChromaticity {
                HStack(spacing: 8) {
                    Text(TroveL10n.t("scope.cie.srgb", fallback: "sRGB"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.cyan)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Text(TroveL10n.t("scope.cie.p3", fallback: "Display P3"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Text(TroveL10n.t("scope.cie.rec2020", fallback: "Rec.2020"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.purple)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 4)
                    Text("CIE 1976 u'v'")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(10)
        .frame(width: 296)
        .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)
    }
}

// MARK: - Scoped Non-Conflicting Option-Key Scope Monitor (⌥W / ⌥P / ⌥E / ⌥D + Optional Extended Keys)

@MainActor
final class StageScopeShortcutMonitor: ObservableObject {
    private let keyMonitor = TroveLocalKeyMonitor()
    weak var hostWindow: NSWindow?

    func attach(
        scopeController: MetalScopeSurfaceController,
        shouldYield: (() -> Bool)? = nil,
        onExtendedKey: ((NSEvent) -> Bool)? = nil
    ) {
        keyMonitor.attach(mask: .keyDown) { [weak self, weak scopeController] event in
            guard let self,
                  !PrivacyVaultController.shared.isPrivacyShieldActive,
                  !WorkspaceWindowManager.shared.activeAppState.showQuickJump,
                  let eventWin = event.window,
                  eventWin.isKeyWindow,
                  !(eventWin is NSPanel),
                  eventWin.attachedSheet == nil
            else { return event }

            if let own = self.hostWindow, eventWin !== own {
                return event
            }
            if shouldYield?() == true {
                return event
            }
            if ClipboardService.isTextInputFirstResponder() || TroveLocalKeyMonitor.isTextInputFocused(in: eventWin) {
                return event
            }

            let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])

            // Use explicit Option-modified scope shortcuts (⌥W / ⌥P / ⌥E / ⌥D) so single-key
            // triage Pick (P), Compare sync lock (W), and editor keys are NEVER hijacked.
            // Match charactersIgnoringModifiers first, then Option-produced Unicode glyphs and
            // physical ANSI keyCode (13=W, 35=P, 14=E, 2=D) so ⌥P / dead-key ⌥E work across all
            // macOS keyboard layouts, IMEs, and synthesized events (NEW-P1-02).
            if mods == .option, let scopeController {
                let resolvedKey: Character? = {
                    if let rawChar = event.charactersIgnoringModifiers?.lowercased(),
                       rawChar.count == 1,
                       let ch = rawChar.first
                    {
                        if ch == "w" || ch == "p" || ch == "e" || ch == "d" {
                            return ch
                        }
                        switch ch {
                        case "∑": return "w"
                        case "π": return "p"
                        case "´": return "e"
                        case "∂": return "d"
                        default: break
                        }
                    }
                    switch event.keyCode {
                    case 13: return "w" // kVK_ANSI_W
                    case 35: return "p" // kVK_ANSI_P
                    case 14: return "e" // kVK_ANSI_E
                    case 2:  return "d" // kVK_ANSI_D
                    default: return nil
                    }
                }()
                if let ch = resolvedKey, scopeController.handleScopeKey(ch) {
                    return nil
                }
            }

            // Extended stage instrument shortcuts (e.g. ⇧S Soft Proof, ⇧O Optical Probe, ⇧D Diff Metric)
            if mods.intersection([.command, .control, .option]).isEmpty,
               let onExtendedKey,
               onExtendedKey(event)
            {
                return nil
            }
            return event
        }
    }

    func detach() {
        keyMonitor.detach()
    }
}
