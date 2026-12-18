import Foundation

// MARK: - Metal Stage Shader Source (Stage Quad + Tiled Overlay + Compare + Zebras + Focus Peaking + Compute Histogram)

let kMetalMediaStageShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct StageUniforms {
    float4 viewportAndScale;   // vw, vh, backingScale, timeSec
    float4 imageRect;          // centerX, centerY, drawW, drawH (in screen pt, unrotated)
    float4 uvSubRect;          // u0, v0, uSpan, vSpan (for tiled chunk draws; (0,0,1,1) for full image)
    float4 colorParams;        // isSRGBPrimary, isHDRPrimary, isSRGBSecondary, isHDRSecondary
    float4 compareParams;      // mode (0=single,1=split,2=onion,3=diff), splitPos, onionAlpha, hasSecondary
    float4 toolParams;         // showZebras, showFocusPeaking, peakingSens, backdropKind (0=black,1=mid,2=light,3=checker,4=lightCanvas,5=lightChecker)
    float4 edrParams;          // edrHeadroom, isEDRTarget, rotationRad, isTileOverlay
    float4 inspectParams;      // channelMode (0=RGB,1=R,2=G,3=B,4=A,5=Luma), tileMode3x3 (0/1), showSeamCrosshair (0/1), filterMode (0=linearMip,1=catmullRom,2=sharpPixelBox)
    float4 tileParams;         // tileOffsetU, tileOffsetV, diffMetric (0=CIEDE2000,1=AbsRGB), elZoneEnabled (0/1)
    float4 proofParams;        // softProofEnabled (0/1), showOutOfGamut (0/1), gamutThresholdDE, tileFadeAlpha (0..1)
    float4 opticalParams;      // physicalMagRatio (m), tileApronInsetU, tileApronInsetV, showPixelGrid (0/1)
};

struct StageVertOut {
    float4 position [[position]];
    float2 screenPt;
    float2 uv;
    float2 fullUV;
};

constant float2 kStageQuad[4] = {
    float2(0.0, 0.0),
    float2(1.0, 0.0),
    float2(0.0, 1.0),
    float2(1.0, 1.0)
};

constant float3x3 kStageSRGBToP3 = float3x3(
    float3(0.8224621, 0.0331942, 0.0170827),
    float3(0.1775380, 0.9668058, 0.0723974),
    float3(0.0000000, 0.0000000, 0.9105199)
);

\(RenderColorSpace.mslColorScienceHelpers)
\(MetalScopeEngine.elZoneMSL)
\(ColorSyncSoftProofEngine.ciede2000AndProofMSL)

// P0-06: Perceptual ITU-R BT.2390-11 ICtCp Hermite roll-off (replaces hard EDR clamp & scalar knee).
inline float3 stageTonemap(float3 rgb, bool isHDR, float headroom, bool isEDRTarget) {
    if (!isHDR) { return rgb; }
    return troveTonemapBT2390P3(rgb, isEDRTarget ? max(1.0, headroom) : 1.0);
}

vertex StageVertOut troveStageBackdropVertex(
    uint vid [[vertex_id]],
    constant StageUniforms &u [[buffer(0)]]
) {
    StageVertOut out;
    float2 unit = kStageQuad[vid];
    out.screenPt = unit * u.viewportAndScale.xy;
    out.position = float4(unit.x * 2.0 - 1.0, 1.0 - unit.y * 2.0, 0.0, 1.0);
    out.uv = unit;
    out.fullUV = unit;
    return out;
}

fragment float4 troveStageBackdropFragment(
    StageVertOut in [[stage_in]],
    constant StageUniforms &u [[buffer(0)]]
) {
    int bg = int(u.toolParams.w + 0.5);
    if (bg == 0) {
        return float4(0.006, 0.006, 0.008, 1.0);
    } else if (bg == 1) {
        return float4(0.214, 0.214, 0.214, 1.0); // 50% perceptual neutral gray in linear
    } else if (bg == 2) {
        return float4(0.74, 0.74, 0.75, 1.0);    // light gallery backdrop
    } else if (bg == 4) {
        return float4(0.8963, 0.8963, 0.8963, 1.0); // matches TroveGlassTokens.canvasNSColor light (243/255)
    } else if (bg == 5) {
        float2 cell = floor(in.screenPt / 12.0);
        float chk = fmod(cell.x + cell.y, 2.0);
        float3 c = mix(float3(0.76), float3(0.92), chk);
        return float4(c, 1.0);
    }
    float2 cell = floor(in.screenPt / 12.0);
    float chk = fmod(cell.x + cell.y, 2.0);
    float3 c = mix(float3(0.040), float3(0.074), chk);
    return float4(c, 1.0);
}

vertex StageVertOut troveStageImageVertex(
    uint vid [[vertex_id]],
    constant StageUniforms &u [[buffer(0)]]
) {
    StageVertOut out;
    float2 unit = kStageQuad[vid];
    float2 subUV = u.uvSubRect.xy + unit * u.uvSubRect.zw;

    // Local coordinates centered on full image
    float2 local = (subUV - 0.5) * u.imageRect.zw;
    float rad = u.edrParams.z;
    float cs = cos(rad);
    float sn = sin(rad);
    float2 rot = float2(local.x * cs - local.y * sn, local.x * sn + local.y * cs);
    float2 screenPt = u.imageRect.xy + rot;

    float ndcX = (screenPt.x / max(u.viewportAndScale.x, 1.0)) * 2.0 - 1.0;
    float ndcY = 1.0 - (screenPt.y / max(u.viewportAndScale.y, 1.0)) * 2.0;

    out.position = float4(ndcX, ndcY, 0.0, 1.0);
    out.screenPt = screenPt;
    out.fullUV = subUV;
    if (u.edrParams.w > 0.5) {
        // Map tile content quad strictly inside the 2-texel overlap apron so Catmull-Rom & Sobel
        // read real neighboring pixels across tile boundaries with 0 seams and 0 false peaking lines.
        float2 apronMin = u.opticalParams.yz;
        float2 apronSpan = max(float2(1e-4), float2(1.0) - apronMin * 2.0);
        out.uv = apronMin + unit * apronSpan;
    } else if (u.inspectParams.y > 0.5) {
        // 3x3 seamless tile inspection with identical 4-vertex quad: expand UV to [-1, 2] + wrap offset
        out.uv = (subUV * 3.0 - float2(1.0)) + u.tileParams.xy;
    } else {
        out.uv = subUV;
    }
    return out;
}

// 5-Tap Optimized Catmull-Rom Bicubic Reconstruction (uses 5 hardware bilinear taps ~= 16-tap cubic)
// Clamped at >= 0.0 to preserve HDR > 1.0 highlights while eliminating negative-ringing dark halos.
inline float4 sampleCatmullRom5Tap(texture2d<float> tex, sampler linearSamp, float2 uv) {
    float2 texSize = float2(max(1u, tex.get_width()), max(1u, tex.get_height()));
    float2 invSize = 1.0 / texSize;
    float2 samplePos = uv * texSize;
    float2 tc1 = floor(samplePos - 0.5) + 0.5;
    float2 f = samplePos - tc1;
    float2 f2 = f * f;
    float2 f3 = f2 * f;

    float2 w0 = f2 - 0.5 * (f3 + f);
    float2 w1 = 1.5 * f3 - 2.5 * f2 + 1.0;
    float2 w3 = 0.5 * (f3 - f2);
    float2 w2 = 1.0 - w0 - w1 - w3;

    float2 w12 = w1 + w2;
    float2 tc0 = (tc1 - 1.0) * invSize;
    float2 tc3 = (tc1 + 2.0) * invSize;
    float2 tc12 = (tc1 + w2 / max(w12, float2(1e-5))) * invSize;

    float4 result = float4(0.0);
    result += tex.sample(linearSamp, float2(tc12.x, tc0.y))  * (w12.x * w0.y);
    result += tex.sample(linearSamp, float2(tc0.x,  tc12.y)) * (w0.x  * w12.y);
    result += tex.sample(linearSamp, float2(tc12.x, tc12.y)) * (w12.x * w12.y);
    result += tex.sample(linearSamp, float2(tc3.x,  tc12.y)) * (w3.x  * w12.y);
    result += tex.sample(linearSamp, float2(tc12.x, tc3.y))  * (w12.x * w3.y);
    float wSum = w12.x * w0.y + w0.x * w12.y + w12.x * w12.y + w3.x * w12.y + w12.x * w3.y;
    return max(result / max(wSum, 1e-5), float4(0.0));
}

// Anti-aliased sharp pixel-box reconstruction (uniform pixel widths at non-integer zoom, zero nearest shimmer)
inline float4 sampleSharpPixelBox(texture2d<float> tex, sampler linearSamp, float2 uv) {
    float2 texSize = float2(max(1u, tex.get_width()), max(1u, tex.get_height()));
    float2 pixelPos = uv * texSize;
    float2 seam = floor(pixelPos + 0.5);
    float2 dist = pixelPos - seam;
    float2 fw = max(fwidth(pixelPos), float2(1e-4));
    float2 sharpPos = seam + clamp(dist / fw, float2(-0.5), float2(0.5));
    return tex.sample(linearSamp, sharpPos / texSize);
}

inline float4 sampleStageTex(
    texture2d<float> tex,
    sampler samp,
    float2 uv,
    bool isSRGB,
    int filterMode,
    float magRatio
) {
    float4 c;
    if (filterMode == 2) {
        c = sampleSharpPixelBox(tex, samp, uv);
    } else if (filterMode == 1) {
        if (magRatio <= 4.5) {
            c = sampleCatmullRom5Tap(tex, samp, uv);
        } else if (magRatio < 6.5) {
            float t = smoothstep(4.5, 6.5, magRatio);
            c = mix(sampleCatmullRom5Tap(tex, samp, uv), sampleSharpPixelBox(tex, samp, uv), t);
        } else {
            c = sampleSharpPixelBox(tex, samp, uv);
        }
    } else {
        c = tex.sample(samp, uv);
    }
    if (isSRGB) {
        c.rgb = max(kStageSRGBToP3 * c.rgb, float3(0.0));
    }
    return c;
}

fragment float4 troveStageImageFragment(
    StageVertOut in [[stage_in]],
    texture2d<float> primaryTex [[texture(0)]],
    texture2d<float> secondaryTex [[texture(1)]],
    texture3d<float> softProofLUT [[texture(2)]],
    constant StageUniforms &u [[buffer(0)]],
    sampler samp [[sampler(0)]]
) {
    bool primSRGB = u.colorParams.x > 0.5;
    bool primHDR  = u.colorParams.y > 0.5;
    bool secSRGB  = u.colorParams.z > 0.5;
    bool secHDR   = u.colorParams.w > 0.5;
    bool isEDR    = u.edrParams.y > 0.5;
    float headroom = max(1.0, u.edrParams.x);
    int filterMode = int(u.inspectParams.w + 0.5);
    float magRatio = max(0.01, u.opticalParams.x);

    float4 pSample = sampleStageTex(primaryTex, samp, in.uv, primSRGB, filterMode, magRatio);
    pSample.rgb = stageTonemap(pSample.rgb, primHDR, headroom, isEDR);

    float4 activeCol = pSample;
    int cmpMode = int(u.compareParams.x + 0.5);
    bool hasSec = (u.compareParams.w > 0.5);

    if (hasSec && cmpMode > 0) {
        float2 secUV = (u.inspectParams.y > 0.5) ? in.uv : in.fullUV;
        float secMagRatio = (u.imageRect.z * u.viewportAndScale.z) / float(max(1u, secondaryTex.get_width()));
        int secFilterMode = (filterMode == 2) ? 2 : (secMagRatio > 1.02 ? 1 : 0);
        float4 sSample = sampleStageTex(secondaryTex, samp, secUV, secSRGB, secFilterMode, secMagRatio);
        sSample.rgb = stageTonemap(sSample.rgb, secHDR, headroom, isEDR);
        if (cmpMode == 1) {
            float splitX = u.viewportAndScale.x * clamp(u.compareParams.y, 0.0, 1.0);
            activeCol = (in.screenPt.x <= splitX) ? pSample : sSample;
            if (abs(in.screenPt.x - splitX) < 1.0) {
                return float4(1.0, 1.0, 1.0, 0.95);
            }
        } else if (cmpMode == 2) {
            activeCol = mix(pSample, sSample, clamp(u.compareParams.z, 0.0, 1.0));
        } else if (cmpMode == 3) {
            int diffMetric = int(u.tileParams.z + 0.5);
            if (diffMetric == 0) {
                // Compare 2.0: Exact Sharma (2005) CIEDE2000 ΔE00 Perceptual Difference Magma Heatmap
                // Scale: 0 = identical, 2.3 = JND, 6 = prominent shift, >= 12 = saturated incandescent peak.
                float dE00 = troveCIEDE2000LinearP3(pSample.rgb, sSample.rgb);
                float3 heat = troveMagmaColormapLinearP3(clamp(dE00 / 12.0, 0.0, 1.0));
                activeCol = float4(heat, max(pSample.a, sSample.a));
            } else {
                float3 diff = abs(pSample.rgb - sSample.rgb) * 3.0;
                activeCol = float4(diff, max(pSample.a, sSample.a));
            }
        }
    }

    // Real-Time ColorSync 33^3 Soft-Proofing & Out-of-Gamut Heatmap (skipped in diff heatmap mode)
    if (u.proofParams.x > 0.5 && !(hasSec && cmpMode == 3)) {
        activeCol.rgb = troveApplySoftProofAndGamut(
            activeCol.rgb,
            softProofLUT,
            u.proofParams.y > 0.5,
            u.proofParams.z,
            in.screenPt
        );
    }

    // EL Zone +-6 EV Calibrated False Color Exposure Map (Linear Display P3 CIE Y anchored at 0.18 = 0 EV)
    if (u.tileParams.w > 0.5 && !(hasSec && cmpMode == 3)) {
        activeCol.rgb = troveELZoneFalseColorLinearP3(activeCol.rgb);
    }

    // Phase 1 Channel Isolation (0=RGB, 1=R, 2=G, 3=B, 4=Alpha Matte, 5=Rec.709 Luma)
    int chMode = int(u.inspectParams.x + 0.5);
    if (chMode == 4) {
        float aVal = clamp(activeCol.a, 0.0, 1.0);
        activeCol = float4(float3(aVal), 1.0);
    } else {
        // Transparent checkerboard composite behind alpha pixels
        if (activeCol.a < 0.998) {
            float2 cell = floor(in.screenPt / 10.0);
            float chk = fmod(cell.x + cell.y, 2.0);
            float3 chkCol = mix(float3(0.05), float3(0.095), chk);
            activeCol.rgb = activeCol.rgb + chkCol * (1.0 - activeCol.a);
            activeCol.a = 1.0;
        }
        if (chMode == 1) {
            activeCol.rgb = float3(activeCol.r);
        } else if (chMode == 2) {
            activeCol.rgb = float3(activeCol.g);
        } else if (chMode == 3) {
            activeCol.rgb = float3(activeCol.b);
        } else if (chMode == 5) {
            float y = dot(activeCol.rgb, kDisplayP3Luma);
            activeCol.rgb = float3(y);
        }
    }

    // Optional 3x3 Seamless Tile Seam Crosshair Guides along wrapped UV integer boundaries
    if (u.inspectParams.y > 0.5 && u.inspectParams.z > 0.5) {
        float2 fuv = fract(in.uv);
        float2 edgeDist = min(fuv, 1.0 - fuv);
        float2 dU = max(fwidth(in.uv), float2(1e-5));
        float2 pxDist = edgeDist / dU;
        float lineX = 1.0 - smoothstep(0.45, 1.15, pxDist.x);
        float lineY = 1.0 - smoothstep(0.45, 1.15, pxDist.y);
        float seamMask = max(lineX, lineY);
        if (seamMask > 0.01) {
            activeCol.rgb = mix(activeCol.rgb, float3(0.22, 0.85, 1.0), seamMask * 0.48);
        }
    }

    // Optional Focus Peaking (Sobel edge magnitude on Display P3 CIE Y luminance)
    if (u.toolParams.y > 0.5) {
        float2 texSize = float2(max(1u, primaryTex.get_width()), max(1u, primaryTex.get_height()));
        float2 stepUV = 1.0 / texSize;
        const float3 lumaW = kDisplayP3Luma;
        float tl = dot(primaryTex.sample(samp, in.uv + float2(-stepUV.x, -stepUV.y)).rgb, lumaW);
        float tc = dot(primaryTex.sample(samp, in.uv + float2( 0.0,      -stepUV.y)).rgb, lumaW);
        float tr = dot(primaryTex.sample(samp, in.uv + float2( stepUV.x, -stepUV.y)).rgb, lumaW);
        float ml = dot(primaryTex.sample(samp, in.uv + float2(-stepUV.x,  0.0)).rgb, lumaW);
        float mr = dot(primaryTex.sample(samp, in.uv + float2( stepUV.x,  0.0)).rgb, lumaW);
        float bl = dot(primaryTex.sample(samp, in.uv + float2(-stepUV.x,  stepUV.y)).rgb, lumaW);
        float bc = dot(primaryTex.sample(samp, in.uv + float2( 0.0,       stepUV.y)).rgb, lumaW);
        float br = dot(primaryTex.sample(samp, in.uv + float2( stepUV.x,  stepUV.y)).rgb, lumaW);
        float gx = -tl - 2.0 * ml - bl + tr + 2.0 * mr + br;
        float gy = -tl - 2.0 * tc - tr + bl + 2.0 * bc + br;
        float edge = sqrt(gx * gx + gy * gy);
        float thresh = mix(0.42, 0.08, clamp(u.toolParams.z, 0.0, 1.0));
        float peak = smoothstep(thresh, thresh * 1.8, edge);
        activeCol.rgb = mix(activeCol.rgb, float3(0.08, 0.96, 0.32), peak * 0.82);
    }

    // Optional Highlight / Shadow Clipping Zebras
    if (u.toolParams.x > 0.5) {
        float hiThresh = isEDR ? max(0.985, headroom * 0.985) : 0.985;
        float maxC = max(activeCol.r, max(activeCol.g, activeCol.b));
        float minC = min(activeCol.r, min(activeCol.g, activeCol.b));
        float stripe = step(0.5, fract((in.screenPt.x + in.screenPt.y + u.viewportAndScale.w * 28.0) / 10.0));
        if (maxC >= hiThresh && stripe > 0.5) {
            activeCol.rgb = mix(activeCol.rgb, float3(0.98, 0.16, 0.12), 0.78);
        } else if (minC <= 0.004 && stripe > 0.5) {
            activeCol.rgb = mix(activeCol.rgb, float3(0.10, 0.65, 0.98), 0.72);
        }
    }

    // Subtle adaptive 0.5px pixel grid at ultra-macro magnification (>= 6.5x physical pixels)
    if (u.opticalParams.w > 0.5 && u.inspectParams.y < 0.5 && magRatio > 6.5) {
        float gridFade = smoothstep(6.5, 10.0, magRatio);
        if (gridFade > 0.005) {
            float2 texSize = float2(max(1u, primaryTex.get_width()), max(1u, primaryTex.get_height()));
            float2 pxCoord = in.uv * texSize;
            float2 edgePx = min(fract(pxCoord), 1.0 - fract(pxCoord));
            float2 screenDist = edgePx * magRatio;
            float gx = 1.0 - smoothstep(0.25, 0.85, screenDist.x);
            float gy = 1.0 - smoothstep(0.25, 0.85, screenDist.y);
            float gMask = max(gx, gy) * gridFade * 0.13;
            float lum = dot(activeCol.rgb, kDisplayP3Luma);
            float3 gridCol = (lum > 0.35) ? float3(0.0) : float3(1.0);
            activeCol.rgb = mix(activeCol.rgb, gridCol, gMask);
        }
    }

    float tileFadeAlpha = (u.edrParams.w > 0.5) ? clamp(u.proofParams.w, 0.0, 1.0) : 1.0;
    return float4(activeCol.rgb, tileFadeAlpha);
}

// Compute Shader: Real-Time 256-Bin RGB + Luminance Histogram (1024 uint atomic counters)
kernel void troveStageHistogramKernel(
    texture2d<float, access::read> srcTex [[texture(0)]],
    device atomic_uint *bins [[buffer(0)]],
    constant float4 &params [[buffer(1)]], // x=sampleStride, y=headroom, z=0, w=0
    uint2 gid [[thread_position_in_grid]]
) {
    uint stride = max(1u, uint(params.x + 0.5));
    uint2 coord = gid * stride;
    if (coord.x >= srcTex.get_width() || coord.y >= srcTex.get_height()) {
        return;
    }
    float4 px = srcTex.read(coord);
    float norm = max(1.0, params.y);
    // Display P3 sRGB-OETF encode with exact Display P3 CIE Y linear luminance
    float3 c = clamp(px.rgb / norm, float3(0.0), float3(1.0));
    float3 enc = troveLinearToSrgb(c);
    float linY = clamp(dot(c, kDisplayP3Luma), 0.0, 1.0);
    float luma = troveLinearToSrgb(float3(linY)).x;

    uint rBin = min(255u, uint(enc.r * 255.0 + 0.5));
    uint gBin = min(255u, uint(enc.g * 255.0 + 0.5));
    uint bBin = min(255u, uint(enc.b * 255.0 + 0.5));
    uint yBin = min(255u, uint(luma  * 255.0 + 0.5));

    atomic_fetch_add_explicit(&bins[rBin], 1u, memory_order_relaxed);
    atomic_fetch_add_explicit(&bins[256u + gBin], 1u, memory_order_relaxed);
    atomic_fetch_add_explicit(&bins[512u + bBin], 1u, memory_order_relaxed);
    atomic_fetch_add_explicit(&bins[768u + yBin], 1u, memory_order_relaxed);
}

// Compute Shader: 1x1 Calibrated Optical Cursor Probe (Exact Linear Display P3 A & B readback, 32 B)
kernel void troveOpticalProbeKernel(
    texture2d<float, access::sample> primaryTex [[texture(0)]],
    texture2d<float, access::sample> secondaryTex [[texture(1)]],
    device float4 *outRGBA [[buffer(0)]],
    constant float4 &probeUV [[buffer(1)]],   // xy = normalized uv, z = primSRGB, w = secSRGB
    constant float4 &probeFlags [[buffer(2)]] // x = hasSec, y = primHDR, z = secHDR, w = headroom
) {
    constexpr sampler nearestSamp(coord::normalized, filter::nearest, address::clamp_to_edge);
    float2 uv = clamp(probeUV.xy, float2(0.0), float2(1.0));
    float4 p = primaryTex.sample(nearestSamp, uv);
    if (probeUV.z > 0.5) {
        p.rgb = max(kStageSRGBToP3 * p.rgb, float3(0.0));
    }
    outRGBA[0] = p;
    if (probeFlags.x > 0.5) {
        float4 s = secondaryTex.sample(nearestSamp, uv);
        if (probeUV.w > 0.5) {
            s.rgb = max(kStageSRGBToP3 * s.rgb, float3(0.0));
        }
        outRGBA[1] = s;
    } else {
        outRGBA[1] = float4(0.0);
    }
}
"""

