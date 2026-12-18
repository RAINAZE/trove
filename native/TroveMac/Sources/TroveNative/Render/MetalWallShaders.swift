import CTroveFFI
import Foundation
import Metal

// MARK: - Dual-Texture Tier Types

enum TextureSlotKind: UInt8 {
    case none = 0
    case l0Array = 1
    case l1Array = 2
    case l2Bindless = 3
}

struct TextureRef {
    let kind: TextureSlotKind
    let uvRect: SIMD4<Float>      // L0/L1 array: (u0, v0, uSpan, vSpan); L2 bindless: (0,0,1,1)
    let texOrSliceIndex: Int32    // L0/L1 array: sliceIndex; L2: runtime bindless slot index
    let texture: MTLTexture?      // L2 standalone texture (or video skim/live preview texture)
    let pixelWidth: Int
    let pixelHeight: Int
    let isSRGBSource: Bool        // true => apply kSRGBLinearToDisplayP3 in fragment shader
    let firstLoadedAt: CFTimeInterval
    let isHDR: Bool               // true => extended linear Display P3 rgba16Float (>1.0 headroom)
    let rotationQuarterTurns: UInt8 // 0=0°, 1=90° CW, 2=180°, 3=270° CW (for live rotated video CVPixelBuffers)

    init(
        kind: TextureSlotKind,
        uvRect: SIMD4<Float>,
        texOrSliceIndex: Int32,
        texture: MTLTexture?,
        pixelWidth: Int,
        pixelHeight: Int,
        isSRGBSource: Bool,
        firstLoadedAt: CFTimeInterval,
        isHDR: Bool = false,
        rotationQuarterTurns: UInt8 = 0
    ) {
        self.kind = kind
        self.uvRect = uvRect
        self.texOrSliceIndex = texOrSliceIndex
        self.texture = texture
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.isSRGBSource = isSRGBSource
        self.firstLoadedAt = firstLoadedAt
        self.isHDR = isHDR
        self.rotationQuarterTurns = rotationQuarterTurns & 3
    }
}

struct CardTextureBinding {
    var base: TextureRef
    var hi: TextureRef
    var hiLoadedAt: CFTimeInterval
    var desiredPhysPx: Int

    var primaryTexture: MTLTexture? { hi.texture ?? base.texture }
    var primaryRotationQuarterTurns: UInt8 {
        (hi.kind != .none ? hi.rotationQuarterTurns : base.rotationQuarterTurns) & 3
    }
    var primaryPixelWidth: Int {
        let ref = hi.kind != .none ? hi : base
        return (ref.rotationQuarterTurns & 1) == 1 ? ref.pixelHeight : ref.pixelWidth
    }
    var primaryPixelHeight: Int {
        let ref = hi.kind != .none ? hi : base
        return (ref.rotationQuarterTurns & 1) == 1 ? ref.pixelWidth : ref.pixelHeight
    }
    var firstLoadedAt: CFTimeInterval {
        if base.kind != .none { return base.firstLoadedAt }
        return hi.firstLoadedAt
    }

    init(base: TextureRef, hi: TextureRef, hiLoadedAt: CFTimeInterval = 0.0, desiredPhysPx: Int = 256) {
        self.base = base
        self.hi = hi
        self.hiLoadedAt = hiLoadedAt
        self.desiredPhysPx = desiredPhysPx
    }

    /// Convenience initializer for standalone single-texture bindings (video skim / live playback / tests).
    /// Textures labeled `VideoSkim_DisplayP3` are already rasterized in Display P3, so sRGB->P3 conversion is suppressed.
    init(
        texture: MTLTexture,
        pixelWidth: Int,
        pixelHeight: Int,
        atlasUv: SIMD4<Float>,
        uploadedAt: CFTimeInterval,
        isSRGBSource: Bool = false,
        isHDR: Bool = false,
        rotationQuarterTurns: UInt8 = 0
    ) {
        let effectiveSRGB = (texture.label == VideoSkimCache.p3TextureLabel) ? false : isSRGBSource
        let ref = TextureRef(
            kind: .l2Bindless,
            uvRect: atlasUv,
            texOrSliceIndex: 0,
            texture: texture,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            isSRGBSource: effectiveSRGB,
            firstLoadedAt: uploadedAt,
            isHDR: isHDR,
            rotationQuarterTurns: rotationQuarterTurns
        )
        self.base = ref
        self.hi = TextureRef(kind: .none, uvRect: .zero, texOrSliceIndex: -1, texture: nil, pixelWidth: 0, pixelHeight: 0, isSRGBSource: false, firstLoadedAt: 0)
        self.hiLoadedAt = 0.0
        self.desiredPhysPx = max(pixelWidth, pixelHeight)
    }
}

struct FrameVisualAudit {
    var totalCards: Int = 0
    var hasTexCards: Int = 0
    var l0HitCards: Int = 0
    var l1HitCards: Int = 0
    var l2HitCards: Int = 0
    var blankCards: Int = 0
    var fadeBackRegressions: Int = 0
    var steadySharpnessSamples: [Double] = []

    var blankRatio: Double {
        totalCards > 0 ? Double(blankCards) / Double(totalCards) : 0.0
    }
}

// MARK: - 32-Bit Card Flag Bits (Zero Float32 Precision Loss)

enum CardPackedFlags {
    static let isDeleted: UInt32         = 1 << 0
    static let isHDR: UInt32             = 1 << 1
    static let isLiveAnimated: UInt32    = 1 << 2
    static let hasAlpha: UInt32          = 1 << 3
    static let triageShift: UInt32       = 4       // 2 bits (4..5)
    static let isStacked: UInt32         = 1 << 6
    static let baseSRGB: UInt32          = 1 << 7
    static let hiSRGB: UInt32            = 1 << 8
    static let alphaDeficitShift: UInt32 = 9       // 8 bits (9..16)
    static let edrAllowed: UInt32        = 1 << 17
    static let hoverLiftDisabled: UInt32 = 1 << 18
    // v0.9.0 heterogeneous card bits (19..29) — CardInstance stays exact 128 B
    static let cardGrammarShift: UInt32  = 19      // 3 bits (19..21)
    static let nearestFilter: UInt32     = 1 << 22 // pixel-art crisp nearest sampler
    static let isCompound: UInt32        = 1 << 23 // multi-file compound bundle
    static let isVirtual: UInt32         = 1 << 24 // virtual inline asset (Prompt/Swatch/Code/Curve)
    static let compoundKindShift: UInt32 = 25      // 4 bits (25..28)
    static let isLutLiveCard: UInt32     = 1 << 29 // 3D LUT live preview card
    static let uvRotationShift: UInt32   = 30      // 2 bits (30..31): 0=0°, 1=90° CW, 2=180°, 3=270° CW
}

// MARK: - GPU Buffer Structs (16-Byte Aligned)

/// 128-byte dual-texture card instance (cache-line aligned) with true 32-bit `UInt32 packedFlags`.
struct CardInstance {
    var rect: SIMD4<Float>        // x, screenY, w, h
    var uvRect: SIMD4<Float>      // u0, v0, u1, v1 (aspect crop / fit)
    var baseAtlasUv: SIMD4<Float> // u0, v0, uSpan, vSpan
    var hiAtlasUv: SIMD4<Float>   // u0, v0, uSpan, vSpan
    var tintAndFade: SIMD4<Float> // linear r, g, b, cardRevealAlpha
    var cornerRadius: Float       // squircle corner radius (pt)
    var packedFlags: UInt32       // full 32-bit unsigned bitmask (zero Float32 24-bit cliff!)
    var hoverT: Float             // 0..1 hover interpolation
    var selectT: Float            // signed 0..1 selection interpolation (<0 = primary focused card)
    var texIndices: SIMD4<Float>  // baseKind, baseIdx, hiKind, hiIdx
    var extra: SIMD4<Float>       // promoteT, shadowScale, checkerboardAlpha, skimProgress

    init(
        rect: SIMD4<Float>,
        uvRect: SIMD4<Float>,
        baseAtlasUv: SIMD4<Float>,
        hiAtlasUv: SIMD4<Float>,
        tintAndFade: SIMD4<Float>,
        cornerRadius: Float,
        packedFlags: UInt32,
        hoverT: Float,
        selectT: Float,
        texIndices: SIMD4<Float>,
        extra: SIMD4<Float>
    ) {
        self.rect = rect
        self.uvRect = uvRect
        self.baseAtlasUv = baseAtlasUv
        self.hiAtlasUv = hiAtlasUv
        self.tintAndFade = tintAndFade
        self.cornerRadius = cornerRadius
        self.packedFlags = packedFlags
        self.hoverT = hoverT
        self.selectT = selectT
        self.texIndices = texIndices
        self.extra = extra
    }

    /// Backward-compatible initializer accepting legacy `params: SIMD4<Float>(cornerRadius, flags, hoverT, selectT)`.
    init(
        rect: SIMD4<Float>,
        uvRect: SIMD4<Float>,
        baseAtlasUv: SIMD4<Float>,
        hiAtlasUv: SIMD4<Float>,
        tintAndFade: SIMD4<Float>,
        params: SIMD4<Float>,
        texIndices: SIMD4<Float>,
        extra: SIMD4<Float>
    ) {
        self.rect = rect
        self.uvRect = uvRect
        self.baseAtlasUv = baseAtlasUv
        self.hiAtlasUv = hiAtlasUv
        self.tintAndFade = tintAndFade
        self.cornerRadius = params.x
        self.packedFlags = UInt32(max(0.0, params.y.rounded()))
        self.hoverT = params.z
        self.selectT = params.w
        self.texIndices = texIndices
        self.extra = extra
    }
}

struct OverlayShapeInstance {
    var rect: SIMD4<Float>        // x, y, w, h (screen pt)
    var fillColor: SIMD4<Float>   // linear r, g, b, a (straight)
    var strokeColor: SIMD4<Float> // linear r, g, b, a (straight)
    var params: SIMD4<Float>      // cornerRadius, strokeWidth/progress, shapeKind (0=squircle,1=circleCheck,2=circleCross,3=divider,4=swatchGrad,5=bezierCurve,6=radialProgress), clipTopY
}

struct OverlayTextInstance {
    var rect: SIMD4<Float>        // x, y, w, h (screen pt)
    var uvRect: SIMD4<Float>      // u0, v0, u1, v1 in R8Unorm (or RGBA8 color) text atlas
    var color: SIMD4<Float>       // linear r, g, b, a (straight; white for color sub-atlas glyphs)
    var params: SIMD4<Float>      // clipTopY, clipBottomY, isColorAtlas (0/1), 0
}

struct FrameUniforms {
    var viewportAndScale: SIMD4<Float> // vw, vh, invScale, shadowPad
    var accentLinear: SIMD4<Float>     // r, g, b, a
    var themeParams: SIMD4<Float>      // isDark (0/1), borderAlpha, shadowStrength, sliceAlpha
    var hdrParams: SIMD4<Float>        // edrHeadroom, isEDRTarget (0/1), hoverLiftScale, selectionFlagsBitmask (bit0=winActive, bit1=highContrast, bit2=multiSelect)
}

struct MarqueeUniforms {
    var rect: SIMD4<Float>             // x, y, w, h
    var viewport: SIMD4<Float>         // vw, vh, radius, invScale
    var accentLinear: SIMD4<Float>     // r, g, b, a
}

struct ZoomLayerPassSpec {
    let layout: TroveLayoutHandle
    let alpha: Float
    let scale: Float
    let anchorScreen: SIMD2<Float>
    let anchorContent: SIMD2<Float>
    let anchorContentY64: Double?
    let extraOffsetX: Float
    let excludedItemIdx: UInt32?
    let screenRectOverrides: [UInt32: SIMD4<Float>]?
    let cardAlphaOverrides: [UInt32: Float]?
    let focalTopItemIdx: UInt32?

    init(
        layout: TroveLayoutHandle,
        alpha: Float,
        scale: Float,
        anchorScreen: SIMD2<Float>,
        anchorContent: SIMD2<Float>,
        anchorContentY64: Double? = nil,
        extraOffsetX: Float,
        excludedItemIdx: UInt32?,
        screenRectOverrides: [UInt32: SIMD4<Float>]? = nil,
        cardAlphaOverrides: [UInt32: Float]? = nil,
        focalTopItemIdx: UInt32? = nil
    ) {
        self.layout = layout
        self.alpha = alpha
        self.scale = scale
        self.anchorScreen = anchorScreen
        self.anchorContent = anchorContent
        self.anchorContentY64 = anchorContentY64
        self.extraOffsetX = extraOffsetX
        self.excludedItemIdx = excludedItemIdx
        self.screenRectOverrides = screenRectOverrides
        self.cardAlphaOverrides = cardAlphaOverrides
        self.focalTopItemIdx = focalTopItemIdx
    }
}

struct ZoomFocalCardSpec {
    let rect: TroveCardRect
    let screenRect: SIMD4<Float>
}

// MARK: - Metal 3 Shader Library (Runtime Fallback + Precompiled `.metallib` Source of Truth)

let kMetalWallShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct CardInstance {
    float4 rect;
    float4 uvRect;
    float4 baseAtlasUv;
    float4 hiAtlasUv;
    float4 tintAndFade;
    float  cornerRadius;
    uint   packedFlags;
    float  hoverT;
    float  selectT;
    float4 texIndices;
    float4 extra;
};

struct OverlayShapeInstance {
    float4 rect;
    float4 fillColor;
    float4 strokeColor;
    float4 params;
};

struct OverlayTextInstance {
    float4 rect;
    float4 uvRect;
    float4 color;
    float4 params;
};

struct FrameUniforms {
    float4 viewportAndScale;
    float4 accentLinear;
    float4 themeParams;
    float4 hdrParams;
};

struct MarqueeUniforms {
    float4 rect;
    float4 viewport;
    float4 accentLinear;
};

#if __METAL_VERSION__ >= 300
struct TextureSlot {
    texture2d<float> tex;
};
#endif

struct CardVertexOut {
    float4 position     [[position]];
    float2 localPos;
    float2 size         [[flat]];
    float2 uv;
    float4 baseAtlasUv  [[flat]];
    float4 hiAtlasUv    [[flat]];
    float4 tintAndFade  [[flat]];
    float  cornerRadius [[flat]];
    uint   packedFlags  [[flat]];
    float  hoverT       [[flat]];
    float  selectT      [[flat]];
    float4 texIndices   [[flat]];
    float4 extra        [[flat]];
};

struct ShadowVertexOut {
    float4 position     [[position]];
    float2 localPos;
    float2 size         [[flat]];
    float  cornerRadius [[flat]];
    uint   packedFlags  [[flat]];
    float  hoverT       [[flat]];
    float  shadowScale  [[flat]];
};

constant float2 kQuad[4] = {
    float2(0.0, 0.0),
    float2(1.0, 0.0),
    float2(0.0, 1.0),
    float2(1.0, 1.0)
};

// D65 Linear sRGB -> Linear Display P3 conversion matrix (column-major)
constant float3x3 kSRGBLinearToDisplayP3 = float3x3(
    float3(0.8224621, 0.0331942, 0.0170827),
    float3(0.1775380, 0.9668058, 0.0723974),
    float3(0.0000000, 0.0000000, 0.9105199)
);

// Apple Continuous-Curvature G2 Squircle SDF (superellipse n = 4.2 with gradient-normalized AA distance).
// Falls back to exact crisp rectangle when r <= 0.5 (preserves 0-bleed square atlas verification).
inline float sdSquircleBox(float2 p, float2 b, float r) {
    if (r <= 0.5) {
        float2 q = abs(p) - b;
        return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0);
    }
    float rc = min(r * 1.16, min(b.x, b.y));
    float2 q = abs(p) - b + float2(rc);
    if (q.x > 0.0 && q.y > 0.0) {
        float2 u = q / max(rc, 0.001);
        const float n = 4.2;
        float2 uSafe = max(u, float2(1e-5));
        float2 un = pow(uSafe, float2(n));
        float s = un.x + un.y;
        float lenN = pow(s, 1.0 / n);
        float2 grad = pow(uSafe, float2(n - 1.0)) * pow(s, (1.0 / n) - 1.0);
        float gLen = max(0.7071, length(grad));
        return (lenN - 1.0) * rc / gLen;
    }
    return max(q.x, q.y) - rc;
}

inline float4 overPremul(float4 top, float4 bottom) {
    return top + bottom * (1.0 - top.a);
}

inline float3 applyHoverMicroLift(float2 cardPos, float2 cardSize, float hoverT, uint flags, constant FrameUniforms &frame) {
    // Returns (dx, dy, scale) for subtle Liquid Glass physical elevation on hovered hero cards.
    float minSide = min(cardSize.x, cardSize.y);
    if (hoverT <= 0.005 || minSide < 56.0 || (flags & (1u << 18)) != 0u || frame.hdrParams.z <= 0.001) {
        return float3(0.0, 0.0, 1.0);
    }
    float liftWeight = smoothstep(56.0, 110.0, minSide) * frame.hdrParams.z;
    float s = 1.0 + 0.011 * hoverT * liftWeight;
    float dy = -1.65 * hoverT * liftWeight;
    return float3(0.0, dy, s);
}

// ITU-R BT.2390-11 ICtCp C^1 Hermite highlight roll-off for Display P3 Linear EDR/HDR cards (1.0 = 203 nits BT.2408).
// Kept self-contained (literal MSL without Swift interpolation) so `tools/build_native_mac_app.sh` `.metallib` precompilation succeeds cleanly.
constant float3x3 kWallP3LinearToBT2100LMS = float3x3(
    float3(0.3345506, 0.1585202, 0.0205812),
    float3(0.5763911, 0.7136129, 0.0916957),
    float3(0.0890583, 0.1278668, 0.8877231)
);

constant float3x3 kWallBT2100LMSToP3Linear = float3x3(
    float3( 4.8422404, -1.0754322, -0.0011790),
    float3(-3.9212731,  2.2986360, -0.1465214),
    float3( 0.0790327, -0.2232038,  1.1477004)
);

inline float wallPQEncodeScalar(float y) {
    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;
    float ym = pow(clamp(y, 0.0, 1.0), m1);
    return pow(max(0.0, (c1 + c2 * ym) / (1.0 + c3 * ym)), m2);
}

inline float3 wallPQEncode(float3 y) {
    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;
    float3 ym = pow(clamp(y, float3(0.0), float3(1.0)), float3(m1));
    return pow(max(float3(0.0), (c1 + c2 * ym) / (1.0 + c3 * ym)), float3(m2));
}

inline float3 wallPQDecode(float3 e) {
    const float invM1 = 1.0 / 0.1593017578125;
    const float invM2 = 1.0 / 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;
    float3 ep = pow(clamp(e, float3(0.0), float3(1.0)), float3(invM2));
    return pow(max(ep - c1, float3(0.0)) / max(c2 - c3 * ep, float3(1e-6)), float3(invM1));
}

inline float3 tonemapForTarget(float3 rgb, uint flags, constant FrameUniforms &frame) {
    bool isHDR = (flags & 2u) != 0u;
    if (!isHDR) {
        return rgb;
    }
    bool isEDRTarget = frame.hdrParams.y > 0.5;
    float hr = isEDRTarget ? max(1.0, frame.hdrParams.x) : 1.0;
    float3 clean = max(rgb, float3(0.0));
    float peak = max(clean.r, max(clean.g, clean.b));
    if (peak <= 1e-6) {
        return float3(0.0);
    }

    float targetNits = clamp(hr * 203.0, 203.0, 10000.0);
    float srcPeakNits = min(10000.0, max(1600.0, targetNits * 1.5));
    float eMaxSrc = max(1e-5, wallPQEncodeScalar(srcPeakNits / 10000.0));
    float eMaxTgt = wallPQEncodeScalar(targetNits / 10000.0);
    float maxLum = eMaxTgt / eMaxSrc;
    float ks = max(0.0, 1.5 * maxLum - 0.5);

    float3 lms = max(kWallP3LinearToBT2100LMS * (clean * (203.0 / 10000.0)), float3(0.0));
    float3 lmsPQ = wallPQEncode(lms);

    float I  = 0.5 * lmsPQ.x + 0.5 * lmsPQ.y;
    float Ct = 1.61376953 * lmsPQ.x - 3.32348633 * lmsPQ.y + 1.70971680 * lmsPQ.z;
    float Cp = 4.37817383 * lmsPQ.x - 4.24560547 * lmsPQ.y - 0.13256836 * lmsPQ.z;

    float E1 = I / eMaxSrc;
    float E2 = E1;
    if (E1 > ks) {
        float t = clamp((E1 - ks) / max(1.0 - ks, 1e-5), 0.0, 1.0);
        float t2 = t * t;
        float t3 = t2 * t;
        E2 = (2.0 * t3 - 3.0 * t2 + 1.0) * ks
           + (t3 - 2.0 * t2 + t) * (1.0 - ks)
           + (-2.0 * t3 + 3.0 * t2) * maxLum;
    }
    float Inew = E2 * eMaxSrc;
    float chromaScale = (I > 1e-6) ? min(1.0, Inew / I) : 1.0;
    float CtNew = Ct * chromaScale;
    float CpNew = Cp * chromaScale;

    float3 lmsPQNew = float3(
        Inew + 0.0086090 * CtNew + 0.1110296 * CpNew,
        Inew - 0.0086090 * CtNew - 0.1110296 * CpNew,
        Inew + 0.5600313 * CtNew - 0.3206272 * CpNew
    );
    float3 lmsNew = wallPQDecode(lmsPQNew);
    float3 outP3 = max((kWallBT2100LMSToP3Linear * lmsNew) * (10000.0 / 203.0), float3(0.0));
    float maxOut = max(outP3.r, max(outP3.g, outP3.b));
    if (maxOut > hr) {
        outP3 *= (hr / maxOut);
    }
    return outP3;
}

inline float2 applyQuarterTurnUV(float2 uv, uint qTurns) {
    if (qTurns == 1u) { return float2(uv.y, 1.0 - uv.x); }
    if (qTurns == 2u) { return float2(1.0 - uv.x, 1.0 - uv.y); }
    if (qTurns == 3u) { return float2(1.0 - uv.y, uv.x); }
    return uv;
}

#if __METAL_VERSION__ >= 300
inline float4 sampleTierBindless(
    int kind,
    int idx,
    float2 uv,
    float4 atlasUv,
    bool convertSRGBToP3,
    bool useNearest,
    uint uvRot,
    texture2d_array<float> l0Atlas,
    texture2d_array<float> l1Atlas,
    const device TextureSlot *texSlots,
    sampler texSamp,
    sampler l0Samp,
    sampler l1Samp,
    sampler nearestSamp
) {
    float4 s = float4(0.0);
    if (kind == 1) {
        // L0 ASTC 8x8 / BC7 tiles are rasterized natively in Display P3 (sRGB transfer -> Linear Display P3).
        float2 suv = atlasUv.xy + clamp(uv, 0.0, 1.0) * atlasUv.zw;
        s = l0Atlas.sample(useNearest ? nearestSamp : l0Samp, suv, uint(max(0, idx)));
    } else if (kind == 2) {
        // L1 Page Array tiles are rasterized natively in Display P3 (sRGB transfer -> Linear Display P3).
        float2 suv = atlasUv.xy + clamp(uv, 0.0, 1.0) * atlasUv.zw;
        s = l1Atlas.sample(useNearest ? nearestSamp : l1Samp, suv, uint(max(0, idx)));
    } else if (kind == 3 && idx >= 0) {
        float2 ruv = applyQuarterTurnUV(clamp(uv, 0.0, 1.0), uvRot);
        float2 suv = atlasUv.xy + ruv * atlasUv.zw;
        s = texSlots[idx].tex.sample(useNearest ? nearestSamp : texSamp, suv);
        // Only zero-copy 8-bit sRGB / Rec.709 L2 textures require Linear sRGB -> Linear Display P3 matrix conversion.
        // Display P3 L2, VideoSkim P3, and 16-bit float Extended Linear Display P3 HDR textures pass straight through.
        if (convertSRGBToP3) {
            s.rgb = max(kSRGBLinearToDisplayP3 * s.rgb, float3(0.0));
        }
    }
    return s;
}
#endif

inline float4 sampleTierAtlasOnly(
    int kind,
    int idx,
    float2 uv,
    float4 atlasUv,
    bool useNearest,
    texture2d_array<float> l0Atlas,
    texture2d_array<float> l1Atlas,
    sampler l0Samp,
    sampler l1Samp,
    sampler nearestSamp
) {
    float2 suv = atlasUv.xy + clamp(uv, 0.0, 1.0) * atlasUv.zw;
    if (kind == 1) {
        return l0Atlas.sample(useNearest ? nearestSamp : l0Samp, suv, uint(max(0, idx)));
    }
    if (kind == 2) {
        return l1Atlas.sample(useNearest ? nearestSamp : l1Samp, suv, uint(max(0, idx)));
    }
    return float4(0.0);
}

// MARK: - Pass 1: Lightweight Separated Analytic Shadow Pass (Zero Texture Sampling)

vertex ShadowVertexOut troveCardShadowVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device CardInstance *instances [[buffer(0)]],
    constant FrameUniforms &frame [[buffer(2)]]
) {
    CardInstance inst = instances[iid];
    ShadowVertexOut out;
    float2 unit = kQuad[vid];
    float2 cardPos = inst.rect.xy;
    float2 cardSize = inst.rect.zw;
    float minSide = min(cardSize.x, cardSize.y);
    float shadowLod = smoothstep(42.0, 80.0, minSide);
    float shadowStrength = inst.extra.y * frame.themeParams.z * shadowLod;

    if (shadowStrength <= 0.002) {
        // Degenerate zero-area triangle -> instantly culled before rasterization!
        out.position = float4(-2.0, -2.0, 0.0, 1.0);
        out.localPos = float2(0.0);
        out.size = float2(1.0);
        out.cornerRadius = 0.0;
        out.packedFlags = 0u;
        out.hoverT = 0.0;
        out.shadowScale = 0.0;
        return out;
    }

    float3 lift = applyHoverMicroLift(cardPos, cardSize, clamp(inst.hoverT, 0.0, 1.0), inst.packedFlags, frame);
    float2 liftedSize = cardSize * lift.z;
    float2 liftedPos = cardPos - (liftedSize - cardSize) * 0.5 + float2(lift.x, lift.y);

    float pad = frame.viewportAndScale.w * (1.0 + 0.25 * clamp(inst.hoverT, 0.0, 1.0));
    float2 expandedPos = liftedPos - float2(pad);
    float2 expandedSize = liftedSize + float2(pad * 2.0);
    float2 px = expandedPos + unit * expandedSize;

    float ndcX = (px.x / max(frame.viewportAndScale.x, 1.0)) * 2.0 - 1.0;
    float ndcY = 1.0 - (px.y / max(frame.viewportAndScale.y, 1.0)) * 2.0;
    out.position = float4(ndcX, ndcY, 0.0, 1.0);
    out.localPos = unit * expandedSize - float2(pad);
    out.size = liftedSize;
    out.cornerRadius = inst.cornerRadius;
    out.packedFlags = inst.packedFlags;
    out.hoverT = clamp(inst.hoverT, 0.0, 1.0);
    out.shadowScale = inst.extra.y;
    return out;
}

fragment float4 troveCardShadowFragment(
    ShadowVertexOut in [[stage_in]],
    constant FrameUniforms &frame [[buffer(2)]]
) {
    float2 halfSize = in.size * 0.5;
    float minSide = min(in.size.x, in.size.y);
    float radius = min(in.cornerRadius, minSide * 0.45);
    float2 p = in.localPos - halfSize;

    // Fast skip inside solid card interior where card pass covers 100%
    float dCard = sdSquircleBox(p, halfSize, radius);
    float aa = max(0.35, frame.viewportAndScale.z * 0.78);
    if (dCard < -aa * 1.5) {
        discard_fragment();
    }
    float cardMask = 1.0 - smoothstep(-aa, aa, dCard);

    float shadowLod = smoothstep(42.0, 80.0, minSide);
    float shadowStrength = in.shadowScale * frame.themeParams.z * shadowLod;
    float2 pShadow = p - float2(0.0, 2.4 + in.hoverT * 3.0);
    float sdSh = sdSquircleBox(pShadow, halfSize, radius);
    float shBlur = 7.5 + in.hoverT * 5.8;
    float shadowA = exp(-max(sdSh, 0.0) / shBlur * 1.85) * shadowStrength * (1.0 - cardMask);
    if (shadowA <= 0.002) {
        discard_fragment();
    }

    uint alphaDeficit = (in.packedFlags >> 9u) & 255u;
    float cardAlpha = 1.0 - float(alphaDeficit) * (1.0 / 255.0);
    float finalA = shadowA * clamp(frame.themeParams.w * cardAlpha, 0.0, 1.0);
    return float4(0.0, 0.0, 0.0, finalA);
}

// MARK: - Pass 2: Tight Card Vertex (No 14pt Shadow Apron -> ~55% Less Fragment Overdraw!)

inline CardVertexOut buildCardVertex(uint vid, CardInstance inst, constant FrameUniforms &frame, bool microOnly, bool opaqueNoPad) {
    CardVertexOut out;
    float2 unit = kQuad[vid];
    float2 cardPos = inst.rect.xy;
    float2 cardSize = inst.rect.zw;
    float hoverT = clamp(inst.hoverT, 0.0, 1.0);
    float rawSelectT = inst.selectT;
    float selT = clamp(abs(rawSelectT), 0.0, 1.0);
    float signedSelectT = (rawSelectT < 0.0) ? -selT : selT;

    float3 lift = microOnly ? float3(0.0, 0.0, 1.0) : applyHoverMicroLift(cardPos, cardSize, hoverT, inst.packedFlags, frame);
    float2 liftedSize = cardSize * lift.z;
    float2 liftedPos = cardPos - (liftedSize - cardSize) * 0.5 + float2(lift.x, lift.y);

    float pad;
    if (opaqueNoPad) {
        pad = 0.0;
    } else if (microOnly) {
        pad = (selT > 0.01) ? 3.25 : 0.75;
    } else {
        // Tight pad ONLY for AA + detached concentric selection keyline + soft halo (shadow already drawn in Pass 1!)
        pad = (selT > 0.01) ? 4.75 : 1.5;
    }

    float2 expandedPos = liftedPos - float2(pad);
    float2 expandedSize = liftedSize + float2(pad * 2.0);
    float2 px = expandedPos + unit * expandedSize;

    float ndcX = (px.x / max(frame.viewportAndScale.x, 1.0)) * 2.0 - 1.0;
    float ndcY = 1.0 - (px.y / max(frame.viewportAndScale.y, 1.0)) * 2.0;
    out.position = float4(ndcX, ndcY, 0.0, 1.0);
    out.localPos = unit * expandedSize - float2(pad);
    out.size = liftedSize;

    float2 norm = out.localPos / max(liftedSize, float2(1.0));
    out.uv = mix(inst.uvRect.xy, inst.uvRect.zw, norm);
    out.baseAtlasUv = inst.baseAtlasUv;
    out.hiAtlasUv = inst.hiAtlasUv;
    out.tintAndFade = inst.tintAndFade;
    out.cornerRadius = inst.cornerRadius;
    out.packedFlags = inst.packedFlags;
    out.hoverT = hoverT;
    out.selectT = signedSelectT;
    out.texIndices = inst.texIndices;
    out.extra = inst.extra;
    return out;
}

vertex CardVertexOut troveCardVertexInstanced(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device CardInstance *instances [[buffer(0)]],
    constant FrameUniforms &frame [[buffer(2)]]
) {
    return buildCardVertex(vid, instances[iid], frame, false, false);
}

vertex CardVertexOut troveMicroVertexInstanced(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device CardInstance *instances [[buffer(0)]],
    constant FrameUniforms &frame [[buffer(2)]]
) {
    return buildCardVertex(vid, instances[iid], frame, true, false);
}

vertex CardVertexOut troveMicroOpaqueVertexInstanced(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device CardInstance *instances [[buffer(0)]],
    constant FrameUniforms &frame [[buffer(2)]]
) {
    return buildCardVertex(vid, instances[iid], frame, true, true);
}

vertex CardVertexOut troveCardVertexSingle(
    uint vid [[vertex_id]],
    constant CardInstance &instance [[buffer(0)]],
    constant FrameUniforms &frame [[buffer(2)]]
) {
    return buildCardVertex(vid, instance, frame, false, false);
}

#if __METAL_VERSION__ >= 300
inline float4 sampleDualTextureBindless(
    CardVertexOut in,
    uint flags,
    texture2d_array<float> l0Atlas,
    texture2d_array<float> l1Atlas,
    const device TextureSlot *texSlots,
    sampler texSamp,
    sampler l0Samp,
    sampler l1Samp,
    sampler nearestSamp,
    thread bool &hasTexture
) {
    int baseKind = int(in.texIndices.x + 0.5);
    int baseIdx  = int(in.texIndices.y + 0.5);
    int hiKind   = int(in.texIndices.z + 0.5);
    int hiIdx    = int(in.texIndices.w + 0.5);
    float promoteT = clamp(in.extra.x, 0.0, 1.0);
    bool baseP3 = (flags & 128u) != 0u;
    bool hiP3   = (flags & 256u) != 0u;
    bool useNearest = (flags & (1u << 22)) != 0u;
    uint uvRot  = (flags >> 30u) & 3u;

    bool hasBase = (baseKind > 0);
    bool hasHi   = (hiKind > 0);
    hasTexture = hasBase || hasHi;
    if (!hasTexture) {
        return float4(0.0);
    }

    if (hasHi && (!hasBase || promoteT >= 0.995)) {
        return sampleTierBindless(hiKind, hiIdx, in.uv, in.hiAtlasUv, hiP3, useNearest, uvRot, l0Atlas, l1Atlas, texSlots, texSamp, l0Samp, l1Samp, nearestSamp);
    }
    float4 sBase = sampleTierBindless(baseKind, baseIdx, in.uv, in.baseAtlasUv, baseP3, useNearest, uvRot, l0Atlas, l1Atlas, texSlots, texSamp, l0Samp, l1Samp, nearestSamp);
    if (!hasHi || promoteT <= 0.005) {
        return sBase;
    }
    float4 sHi = sampleTierBindless(hiKind, hiIdx, in.uv, in.hiAtlasUv, hiP3, useNearest, uvRot, l0Atlas, l1Atlas, texSlots, texSamp, l0Samp, l1Samp, nearestSamp);
    return mix(sBase, sHi, smoothstep(0.0, 1.0, promoteT));
}
#endif

inline float4 sampleDualTextureAtlasOnly(
    CardVertexOut in,
    uint flags,
    texture2d_array<float> l0Atlas,
    texture2d_array<float> l1Atlas,
    sampler l0Samp,
    sampler l1Samp,
    sampler nearestSamp,
    thread bool &hasTexture
) {
    int baseKind = int(in.texIndices.x + 0.5);
    int baseIdx  = int(in.texIndices.y + 0.5);
    int hiKind   = int(in.texIndices.z + 0.5);
    int hiIdx    = int(in.texIndices.w + 0.5);
    float promoteT = clamp(in.extra.x, 0.0, 1.0);
    bool useNearest = (flags & (1u << 22)) != 0u;

    bool hasBase = (baseKind == 1 || baseKind == 2);
    bool hasHi   = (hiKind == 1 || hiKind == 2);
    hasTexture = hasBase || hasHi;
    if (!hasTexture) {
        return float4(0.0);
    }

    if (hasHi && (!hasBase || promoteT >= 0.995)) {
        return sampleTierAtlasOnly(hiKind, hiIdx, in.uv, in.hiAtlasUv, useNearest, l0Atlas, l1Atlas, l0Samp, l1Samp, nearestSamp);
    }
    float4 sBase = sampleTierAtlasOnly(baseKind, baseIdx, in.uv, in.baseAtlasUv, useNearest, l0Atlas, l1Atlas, l0Samp, l1Samp, nearestSamp);
    if (!hasHi || promoteT <= 0.005) {
        return sBase;
    }
    float4 sHi = sampleTierAtlasOnly(hiKind, hiIdx, in.uv, in.hiAtlasUv, useNearest, l0Atlas, l1Atlas, l0Samp, l1Samp, nearestSamp);
    return mix(sBase, sHi, smoothstep(0.0, 1.0, promoteT));
}

inline float4 evalSelectionOuterChrome(
    float d,
    float aa,
    float rawSelectT,
    float minSide,
    constant FrameUniforms &frame
) {
    float selT = clamp(abs(rawSelectT), 0.0, 1.0);
    if (selT <= 0.01) {
        return float4(0.0);
    }
    uint selFlags = uint(frame.hdrParams.w + 0.5);
    bool isWindowActive = (selFlags & 1u) != 0u;
    bool isHighContrast = (selFlags & 2u) != 0u;
    bool isMultiSelect  = (selFlags & 4u) != 0u;
    bool isPrimary      = (rawSelectT < -0.005) || !isMultiSelect;
    bool isDark         = frame.themeParams.x > 0.5;

    // Continuous size-driven selection geometry (zero step pop across Hero <-> Micro boundary!):
    float microT = 1.0 - smoothstep(38.0, 58.0, minSide);
    float ringCenter = mix(
        isHighContrast ? 2.50 : 2.25,
        isHighContrast ? 1.55 : 1.375,
        microT
    );
    float ringHalfW = mix(
        isHighContrast ? 1.00 : 0.75,
        isHighContrast ? 0.80 : 0.625,
        microT
    );
    float ringMask = 1.0 - smoothstep(ringHalfW - aa * 0.35, ringHalfW + aa * 0.95, abs(d - ringCenter));

    float3 ringRgb;
    float ringAlpha;
    if (!isWindowActive) {
        ringRgb = isDark ? float3(0.52, 0.52, 0.55) : float3(0.18, 0.18, 0.20);
        ringAlpha = isPrimary ? 0.38 : 0.28;
    } else if (isHighContrast) {
        ringRgb = isDark ? float3(1.0) : float3(0.0);
        ringAlpha = isPrimary ? 1.0 : 0.84;
    } else if (isDark) {
        // Luminous frosted pearl/ivory (#F2F2F7 in linear Display P3)
        ringRgb = float3(0.888, 0.888, 0.930);
        ringAlpha = isPrimary ? 0.92 : 0.62;
    } else {
        // Editorial obsidian/graphite (#1D1D1F in linear Display P3)
        ringRgb = float3(0.0123, 0.0123, 0.0137);
        ringAlpha = isPrimary ? 0.86 : 0.54;
    }

    float rA = ringMask * ringAlpha * selT;
    float4 outCol = float4(ringRgb * rA, rA);

    if (isHighContrast && isWindowActive) {
        float gapCenter = mix(0.82, 0.42, microT);
        float gapHalfW  = mix(0.50, 0.35, microT);
        float gapMask = 1.0 - smoothstep(gapHalfW - aa * 0.30, gapHalfW + aa * 0.80, abs(d - gapCenter));
        float3 gapRgb = isDark ? float3(0.0) : float3(1.0);
        float gapA = gapMask * (isDark ? 0.85 : 0.90) * selT;
        outCol = overPremul(outCol, float4(gapRgb * gapA, gapA));
    } else if (isWindowActive && isDark && isPrimary && microT < 0.995) {
        // Ultra-subtle luminous gallery ambient halo (~10%) smoothly tapering out as cards shrink
        float halo = exp(-max(d - 2.9, 0.0) / 1.15) * smoothstep(1.3, 2.3, d) * (1.0 - smoothstep(4.0, 4.65, d));
        float haloA = halo * 0.105 * selT * (1.0 - microT);
        outCol = overPremul(outCol, float4(ringRgb * haloA, haloA));
    }
    return outCol;
}

inline float4 shadeCardHeroBody(
    CardVertexOut in,
    float d,
    float aa,
    float cardMask,
    float4 outerChrome,
    float4 sampled,
    bool hasTexture,
    uint flags,
    constant FrameUniforms &frame
) {
    float minSide = min(in.size.x, in.size.y);
    float hoverT = in.hoverT;
    float selT = clamp(abs(in.selectT), 0.0, 1.0);
    float isDark = frame.themeParams.x;

    float3 tintLin = in.tintAndFade.rgb;
    float3 neutralBase = isDark > 0.5 ? float3(0.036, 0.039, 0.047) : float3(0.955, 0.960, 0.972);
    float3 cardBg = mix(neutralBase, tintLin, isDark > 0.5 ? 0.18 : 0.14);

    float3 cardRgb = cardBg;
    if (hasTexture) {
        float insideUV = step(0.0, in.uv.x) * step(in.uv.x, 1.0) * step(0.0, in.uv.y) * step(in.uv.y, 1.0);
        if (in.extra.z > 0.01 && insideUV > 0.5) {
            float2 cell = floor(in.localPos / 8.0);
            float checker = fmod(cell.x + cell.y, 2.0);
            float3 c0 = isDark > 0.5 ? float3(0.040) : float3(0.90);
            float3 c1 = isDark > 0.5 ? float3(0.062) : float3(0.97);
            cardBg = mix(cardBg, mix(c0, c1, checker), in.extra.z);
        }

        float4 sPremul = sampled * insideUV;
        sPremul.rgb = tonemapForTarget(sPremul.rgb, flags, frame);
        float3 composited = sPremul.rgb + cardBg * (1.0 - clamp(sPremul.a, 0.0, 1.0));
        cardRgb = mix(cardBg, composited, clamp(in.tintAndFade.a, 0.0, 1.0));
    } else {
        float sheen = (1.0 - clamp(in.localPos.y / max(in.size.y, 1.0), 0.0, 1.0)) * (isDark > 0.5 ? 0.012 : 0.035);
        cardRgb += sheen;
    }

    uint triageFlag = (flags >> 4u) & 3u;
    bool isStacked = (flags & 64u) != 0u;
    uint cardGrammar = (flags >> 19u) & 7u;
    bool isCompound = (flags & (1u << 23)) != 0u;
    bool isVirtual = (flags & (1u << 24)) != 0u;

    // Distinct tactile paper/editorial surface for non-visual virtual/text/code/swatch cards when untextured
    if (!hasTexture && (isVirtual || cardGrammar == 2u || cardGrammar == 3u || cardGrammar == 4u)) {
        float3 paperDark = (cardGrammar == 3u) ? float3(0.024, 0.028, 0.036) : float3(0.044, 0.046, 0.054);
        float3 paperLight = (cardGrammar == 3u) ? float3(0.942, 0.950, 0.964) : float3(0.985, 0.984, 0.978);
        float3 paper = isDark > 0.5 ? paperDark : paperLight;
        float topAccent = (1.0 - smoothstep(2.0, 4.0, in.localPos.y));
        cardRgb = mix(paper, mix(paper, frame.accentLinear.rgb, 0.35), topAccent * (cardGrammar == 2u || cardGrammar == 3u ? 0.55 : 0.20));
    }

    if ((flags & 1u) != 0u) {
        cardRgb *= 0.55;
    }
    if (triageFlag == 2u) {
        cardRgb *= 0.62;
    }
    if (hoverT > 0.01) {
        // Subtle surface brightening + top-edge Liquid Glass grazing specular highlight
        cardRgb += float3(isDark > 0.5 ? 0.020 : 0.010) * hoverT;
        float topRim = smoothstep(-(1.8 + aa), -aa * 0.25, d)
            * (1.0 - smoothstep(0.0, max(8.0, in.size.y * 0.22), in.localPos.y));
        float grazingBoost = isDark > 0.5 ? 0.28 : 0.36;
        cardRgb += float3(1.0, 0.995, 0.99) * (topRim * hoverT * grazingBoost);
    }

    float stackLod = isStacked ? smoothstep(38.0, 56.0, minSide) : 0.0;
    if (stackLod > 0.005) {
        float edgeMask = (1.0 - smoothstep(1.5, 3.2, in.localPos.y))
            * step(6.0, in.localPos.x) * step(in.localPos.x, in.size.x - 6.0);
        float3 stackTint = isDark > 0.5 ? float3(0.95) : float3(0.18);
        cardRgb = mix(cardRgb, stackTint, edgeMask * 0.42 * stackLod);
    }

    float compoundLod = isCompound ? smoothstep(42.0, 62.0, minSide) : 0.0;
    if (compoundLod > 0.005) {
        // Subtle twin-leaf micro-deck edge cue along bottom-left to distinguish compound bundles from manual stacks
        float deckMask = (1.0 - smoothstep(1.2, 2.8, in.size.y - in.localPos.y))
            * step(10.0, in.localPos.x) * step(in.localPos.x, in.size.x - 10.0);
        float3 deckTint = mix(frame.accentLinear.rgb, float3(1.0), 0.35);
        cardRgb = mix(cardRgb, deckTint, deckMask * 0.48 * compoundLod);
    }

    // Video hover skim scrub bar along bottom
    float skimP = in.extra.w;
    if (skimP > 0.001 && in.size.x >= 56.0 && in.size.y >= 42.0) {
        float barX0 = 8.0;
        float barX1 = in.size.x - 8.0;
        if (in.localPos.x >= barX0 && in.localPos.x <= barX1
            && in.localPos.y >= in.size.y - 8.0 && in.localPos.y <= in.size.y - 4.2) {
            float fillX = barX0 + (barX1 - barX0) * clamp(skimP, 0.0, 1.0);
            float3 trackCol = float3(0.05);
            float3 fillCol = mix(float3(0.95), frame.accentLinear.rgb, 0.35);
            cardRgb = (in.localPos.x <= fillX) ? mix(cardRgb, fillCol, 0.92) : mix(cardRgb, trackCol, 0.65);
        }
    }

    float rimLod = smoothstep(24.0, 42.0, minSide);
    if (rimLod > 0.005) {
        float rim = smoothstep(-aa * 2.0, -aa * 0.25, d);
        float3 rimColor = isDark > 0.5 ? float3(1.0) : float3(0.0);
        cardRgb = mix(cardRgb, rimColor * (isDark > 0.5 ? 0.16 : 0.08) + cardRgb * 0.90, rim * frame.themeParams.y * rimLod);
    }

    if (selT > 0.01) {
        uint selFlags = uint(frame.hdrParams.w + 0.5);
        bool isWindowActive = (selFlags & 1u) != 0u;
        // Delicate 0.5pt adaptive inner edge rim (0px artwork intrusion; crisp separation on white/black photos)
        float innerEdge = smoothstep(-(0.55 + aa), -(0.55 - aa * 0.5), d);
        float3 edgeCol = isDark > 0.5 ? float3(1.0) : float3(0.0);
        float edgeAlpha = (isDark > 0.5 ? 0.18 : 0.10) * (isWindowActive ? 1.0 : 0.55);
        cardRgb = mix(cardRgb, edgeCol, innerEdge * selT * edgeAlpha);
    }

    float4 cardCol = float4(cardRgb * cardMask, cardMask);
    float4 result = overPremul(outerChrome, cardCol);
    uint alphaDeficit = (flags >> 9u) & 255u;
    float cardAlpha = 1.0 - float(alphaDeficit) * (1.0 / 255.0);
    return result * clamp(frame.themeParams.w * cardAlpha, 0.0, 1.0);
}

inline float3 compositeCardRgb(
    float3 cardBg,
    float4 sampled,
    bool hasTexture,
    float2 uv,
    float fadeAlpha,
    uint flags,
    constant FrameUniforms &frame
) {
    if (!hasTexture) {
        return cardBg;
    }
    float insideUV = step(0.0, uv.x) * step(uv.x, 1.0) * step(0.0, uv.y) * step(uv.y, 1.0);
    float4 sPremul = sampled * insideUV;
    sPremul.rgb = tonemapForTarget(sPremul.rgb, flags, frame);
    float3 composited = sPremul.rgb + cardBg * (1.0 - clamp(sPremul.a, 0.0, 1.0));
    return mix(cardBg, composited, clamp(fadeAlpha, 0.0, 1.0));
}

inline bool evalCardMaskAndRing(
    CardVertexOut in,
    float maxRadiusFrac,
    bool isMicro,
    constant FrameUniforms &frame,
    thread float &outD,
    thread float &outAA,
    thread float &outCardMask,
    thread float4 &outOuterChrome
) {
    float2 halfSize = in.size * 0.5;
    float minSide = min(in.size.x, in.size.y);
    float radius = min(in.cornerRadius, minSide * maxRadiusFrac);
    float2 p = in.localPos - halfSize;
    float d = sdSquircleBox(p, halfSize, radius);
    float aa = max(0.35, frame.viewportAndScale.z * 0.78);
    float cardMask = 1.0 - smoothstep(-aa, aa, d);

    float4 outerChrome = evalSelectionOuterChrome(d, aa, in.selectT, minSide, frame);
    outD = d;
    outAA = aa;
    outCardMask = cardMask;
    outOuterChrome = outerChrome;
    return (cardMask > 0.002 || outerChrome.a > 0.002);
}

inline float4 sampleSingleTier(
    int kind,
    int idx,
    float2 uv,
    float4 atlasUv,
    uint uvRot,
    bool applyP3,
    bool useNearest,
    texture2d_array<float> l0Atlas,
    texture2d_array<float> l1Atlas,
    texture2d<float> tex,
    sampler texSamp,
    sampler l0Samp,
    sampler l1Samp,
    sampler nearestSamp
) {
    float2 clamped = clamp(uv, 0.0, 1.0);
    float2 u = (kind == 3) ? applyQuarterTurnUV(clamped, uvRot) : clamped;
    float2 suv = atlasUv.xy + u * atlasUv.zw;
    if (kind == 1) {
        return l0Atlas.sample(useNearest ? nearestSamp : l0Samp, suv, uint(max(0, idx)));
    }
    if (kind == 2) {
        return l1Atlas.sample(useNearest ? nearestSamp : l1Samp, suv, uint(max(0, idx)));
    }
    float4 s = tex.sample(useNearest ? nearestSamp : texSamp, suv);
    if (applyP3) {
        s.rgb = max(kSRGBLinearToDisplayP3 * s.rgb, float3(0.0));
    }
    return s;
}

inline float4 shadeCardMicroBody(
    CardVertexOut in,
    float d,
    float aa,
    float cardMask,
    float4 outerChrome,
    float4 sampled,
    bool hasTexture,
    uint flags,
    constant FrameUniforms &frame
) {
    float hoverT = in.hoverT;
    float selT = clamp(abs(in.selectT), 0.0, 1.0);
    float isDark = frame.themeParams.x;
    float3 neutralBase = isDark > 0.5 ? float3(0.036, 0.039, 0.047) : float3(0.955, 0.960, 0.972);
    float3 cardBg = mix(neutralBase, in.tintAndFade.rgb, isDark > 0.5 ? 0.18 : 0.14);
    float3 cardRgb = compositeCardRgb(cardBg, sampled, hasTexture, in.uv, in.tintAndFade.a, flags, frame);

    if ((flags & 1u) != 0u) {
        cardRgb *= 0.55;
    }
    if (((flags >> 4u) & 3u) == 2u) {
        cardRgb *= 0.62;
    }
    if (hoverT > 0.01) {
        cardRgb += float3(isDark > 0.5 ? 0.024 : 0.012) * hoverT;
    }
    float microMinSide = min(in.size.x, in.size.y);
    float microRimLod = smoothstep(24.0, 42.0, microMinSide);
    if (microRimLod > 0.005) {
        float rim = smoothstep(-aa * 2.0, -aa * 0.25, d);
        float3 rimColor = isDark > 0.5 ? float3(1.0) : float3(0.0);
        cardRgb = mix(cardRgb, rimColor * (isDark > 0.5 ? 0.16 : 0.08) + cardRgb * 0.90, rim * frame.themeParams.y * microRimLod);
    }
    if (selT > 0.01) {
        uint selFlags = uint(frame.hdrParams.w + 0.5);
        bool isWindowActive = (selFlags & 1u) != 0u;
        float innerEdge = smoothstep(-(0.55 + aa), -(0.55 - aa * 0.5), d);
        float3 edgeCol = isDark > 0.5 ? float3(1.0) : float3(0.0);
        float edgeAlpha = (isDark > 0.5 ? 0.18 : 0.10) * (isWindowActive ? 1.0 : 0.55);
        cardRgb = mix(cardRgb, edgeCol, innerEdge * selT * edgeAlpha);
    }

    float4 cardCol = float4(cardRgb * cardMask, cardMask);
    float4 result = overPremul(outerChrome, cardCol);
    uint alphaDeficit = (flags >> 9u) & 255u;
    float cardAlpha = 1.0 - float(alphaDeficit) * (1.0 / 255.0);
    return result * clamp(frame.themeParams.w * cardAlpha, 0.0, 1.0);
}

// Early-SDF-Reject Hero Fragment: rejects outer AA/ring-less pixels BEFORE sampling textures!
#if __METAL_VERSION__ >= 300
fragment float4 troveCardFragmentBindless(
    CardVertexOut in [[stage_in]],
    texture2d_array<float> l0Atlas [[texture(0)]],
    texture2d_array<float> l1Atlas [[texture(1)]],
    const device TextureSlot *texSlots [[buffer(1)]],
    constant FrameUniforms &frame [[buffer(2)]],
    sampler texSamp [[sampler(0)]],
    sampler l0Samp [[sampler(1)]],
    sampler l1Samp [[sampler(2)]],
    sampler nearestSamp [[sampler(3)]]
) {
    float d, aa, cardMask;
    float4 outerChrome;
    if (!evalCardMaskAndRing(in, 0.45, false, frame, d, aa, cardMask, outerChrome)) {
        discard_fragment();
    }

    uint flags = in.packedFlags;
    bool hasTexture = false;
    float4 sampled = float4(0.0);
    if (cardMask > 0.002) {
        sampled = sampleDualTextureBindless(in, flags, l0Atlas, l1Atlas, texSlots, texSamp, l0Samp, l1Samp, nearestSamp, hasTexture);
    }
    return shadeCardHeroBody(in, d, aa, cardMask, outerChrome, sampled, hasTexture, flags, frame);
}

fragment float4 troveMicroFragmentBindless(
    CardVertexOut in [[stage_in]],
    texture2d_array<float> l0Atlas [[texture(0)]],
    texture2d_array<float> l1Atlas [[texture(1)]],
    const device TextureSlot *texSlots [[buffer(1)]],
    constant FrameUniforms &frame [[buffer(2)]],
    sampler texSamp [[sampler(0)]],
    sampler l0Samp [[sampler(1)]],
    sampler l1Samp [[sampler(2)]],
    sampler nearestSamp [[sampler(3)]]
) {
    float d, aa, cardMask;
    float4 outerChrome;
    if (!evalCardMaskAndRing(in, 0.40, true, frame, d, aa, cardMask, outerChrome)) {
        discard_fragment();
    }

    uint flags = in.packedFlags;
    bool hasTexture = false;
    float4 sampled = float4(0.0);
    if (cardMask > 0.002) {
        sampled = sampleDualTextureBindless(in, flags, l0Atlas, l1Atlas, texSlots, texSamp, l0Samp, l1Samp, nearestSamp, hasTexture);
    }
    return shadeCardMicroBody(in, d, aa, cardMask, outerChrome, sampled, hasTexture, flags, frame);
}

// Early-Z / Zero-Blend Opaque Micro Tile Fragment (50-col macro view fast path — NO discard_fragment!)
[[early_fragment_tests]]
fragment float4 troveMicroOpaqueFragmentBindless(
    CardVertexOut in [[stage_in]],
    texture2d_array<float> l0Atlas [[texture(0)]],
    texture2d_array<float> l1Atlas [[texture(1)]],
    const device TextureSlot *texSlots [[buffer(1)]],
    constant FrameUniforms &frame [[buffer(2)]],
    sampler texSamp [[sampler(0)]],
    sampler l0Samp [[sampler(1)]],
    sampler l1Samp [[sampler(2)]],
    sampler nearestSamp [[sampler(3)]]
) {
    uint flags = in.packedFlags;
    bool hasTexture = false;
    float4 sampled = sampleDualTextureBindless(in, flags, l0Atlas, l1Atlas, texSlots, texSamp, l0Samp, l1Samp, nearestSamp, hasTexture);
    float isDark = frame.themeParams.x;
    float3 neutralBase = isDark > 0.5 ? float3(0.036, 0.039, 0.047) : float3(0.955, 0.960, 0.972);
    float3 cardBg = mix(neutralBase, in.tintAndFade.rgb, isDark > 0.5 ? 0.18 : 0.14);
    float3 cardRgb = compositeCardRgb(cardBg, sampled, hasTexture, in.uv, in.tintAndFade.a, flags, frame);
    if ((flags & 1u) != 0u) { cardRgb *= 0.55; }
    if (((flags >> 4u) & 3u) == 2u) { cardRgb *= 0.62; }
    if (in.hoverT > 0.01) { cardRgb += float3(isDark > 0.5 ? 0.024 : 0.012) * in.hoverT; }
    return float4(cardRgb, 1.0);
}
#endif

// Tier 1 Non-Bindless Instanced L0/L1 Atlas Fragments (Intel UHD/Iris iGPUs & non-bindless fallback — ZERO TextureSlot buffer!)
fragment float4 troveCardFragmentAtlasInstanced(
    CardVertexOut in [[stage_in]],
    texture2d_array<float> l0Atlas [[texture(0)]],
    texture2d_array<float> l1Atlas [[texture(1)]],
    constant FrameUniforms &frame [[buffer(2)]],
    sampler l0Samp [[sampler(1)]],
    sampler l1Samp [[sampler(2)]],
    sampler nearestSamp [[sampler(3)]]
) {
    float d, aa, cardMask;
    float4 outerChrome;
    if (!evalCardMaskAndRing(in, 0.45, false, frame, d, aa, cardMask, outerChrome)) {
        discard_fragment();
    }

    uint flags = in.packedFlags;
    bool hasTexture = false;
    float4 sampled = float4(0.0);
    if (cardMask > 0.002) {
        sampled = sampleDualTextureAtlasOnly(in, flags, l0Atlas, l1Atlas, l0Samp, l1Samp, nearestSamp, hasTexture);
    }
    return shadeCardHeroBody(in, d, aa, cardMask, outerChrome, sampled, hasTexture, flags, frame);
}

fragment float4 troveMicroFragmentAtlasInstanced(
    CardVertexOut in [[stage_in]],
    texture2d_array<float> l0Atlas [[texture(0)]],
    texture2d_array<float> l1Atlas [[texture(1)]],
    constant FrameUniforms &frame [[buffer(2)]],
    sampler l0Samp [[sampler(1)]],
    sampler l1Samp [[sampler(2)]],
    sampler nearestSamp [[sampler(3)]]
) {
    float d, aa, cardMask;
    float4 outerChrome;
    if (!evalCardMaskAndRing(in, 0.40, true, frame, d, aa, cardMask, outerChrome)) {
        discard_fragment();
    }

    uint flags = in.packedFlags;
    bool hasTexture = false;
    float4 sampled = float4(0.0);
    if (cardMask > 0.002) {
        sampled = sampleDualTextureAtlasOnly(in, flags, l0Atlas, l1Atlas, l0Samp, l1Samp, nearestSamp, hasTexture);
    }
    return shadeCardMicroBody(in, d, aa, cardMask, outerChrome, sampled, hasTexture, flags, frame);
}

[[early_fragment_tests]]
fragment float4 troveMicroOpaqueFragmentAtlasInstanced(
    CardVertexOut in [[stage_in]],
    texture2d_array<float> l0Atlas [[texture(0)]],
    texture2d_array<float> l1Atlas [[texture(1)]],
    constant FrameUniforms &frame [[buffer(2)]],
    sampler l0Samp [[sampler(1)]],
    sampler l1Samp [[sampler(2)]],
    sampler nearestSamp [[sampler(3)]]
) {
    uint flags = in.packedFlags;
    bool hasTexture = false;
    float4 sampled = sampleDualTextureAtlasOnly(in, flags, l0Atlas, l1Atlas, l0Samp, l1Samp, nearestSamp, hasTexture);
    float isDark = frame.themeParams.x;
    float3 neutralBase = isDark > 0.5 ? float3(0.036, 0.039, 0.047) : float3(0.955, 0.960, 0.972);
    float3 cardBg = mix(neutralBase, in.tintAndFade.rgb, isDark > 0.5 ? 0.18 : 0.14);
    float3 cardRgb = compositeCardRgb(cardBg, sampled, hasTexture, in.uv, in.tintAndFade.a, flags, frame);
    if ((flags & 1u) != 0u) { cardRgb *= 0.55; }
    if (((flags >> 4u) & 3u) == 2u) { cardRgb *= 0.62; }
    if (in.hoverT > 0.01) { cardRgb += float3(isDark > 0.5 ? 0.024 : 0.012) * in.hoverT; }
    return float4(cardRgb, 1.0);
}

fragment float4 troveCardFragmentSingle(
    CardVertexOut in [[stage_in]],
    texture2d_array<float> l0Atlas [[texture(0)]],
    texture2d_array<float> l1Atlas [[texture(1)]],
    texture2d<float> baseTex [[texture(2)]],
    texture2d<float> hiTex [[texture(3)]],
    constant FrameUniforms &frame [[buffer(2)]],
    sampler texSamp [[sampler(0)]],
    sampler l0Samp [[sampler(1)]],
    sampler l1Samp [[sampler(2)]],
    sampler nearestSamp [[sampler(3)]]
) {
    float d, aa, cardMask;
    float4 outerChrome;
    if (!evalCardMaskAndRing(in, 0.45, false, frame, d, aa, cardMask, outerChrome)) {
        discard_fragment();
    }

    uint flags = in.packedFlags;
    int baseKind = int(in.texIndices.x + 0.5);
    int baseIdx  = int(in.texIndices.y + 0.5);
    int hiKind   = int(in.texIndices.z + 0.5);
    int hiIdx    = int(in.texIndices.w + 0.5);
    float promoteT = clamp(in.extra.x, 0.0, 1.0);
    bool baseP3 = (flags & 128u) != 0u;
    bool hiP3   = (flags & 256u) != 0u;
    bool useNearest = (flags & (1u << 22)) != 0u;
    uint uvRot  = (flags >> 30u) & 3u;
    bool hasBase = baseKind > 0;
    bool hasHi   = hiKind > 0;
    bool hasTex = hasBase || hasHi;
    float4 s = float4(0.0);
    if (hasTex && cardMask > 0.002) {
        float4 sBase = float4(0.0);
        if (hasBase && (!hasHi || promoteT < 0.995)) {
            sBase = sampleSingleTier(baseKind, baseIdx, in.uv, in.baseAtlasUv, uvRot, baseP3, useNearest, l0Atlas, l1Atlas, baseTex, texSamp, l0Samp, l1Samp, nearestSamp);
        }
        float4 sHi = float4(0.0);
        if (hasHi && (!hasBase || promoteT > 0.005)) {
            sHi = sampleSingleTier(hiKind, hiIdx, in.uv, in.hiAtlasUv, uvRot, hiP3, useNearest, l0Atlas, l1Atlas, hiTex, texSamp, l0Samp, l1Samp, nearestSamp);
        }
        s = (hasBase && hasHi) ? mix(sBase, sHi, smoothstep(0.0, 1.0, promoteT)) : (hasHi ? sHi : sBase);
    }
    return shadeCardHeroBody(in, d, aa, cardMask, outerChrome, s, hasTex, flags, frame);
}

// MARK: - Overlay Vector Chrome Pipeline

struct OverlayShapeOut {
    float4 position [[position]];
    float2 screenPos;
    float2 localPos;
    float2 size         [[flat]];
    float4 fillColor    [[flat]];
    float4 strokeColor  [[flat]];
    float4 params       [[flat]];
    float  invScale     [[flat]];
    float  overlayAlpha [[flat]];
};

vertex OverlayShapeOut troveOverlayShapeVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device OverlayShapeInstance *instances [[buffer(0)]],
    constant FrameUniforms &frame [[buffer(1)]]
) {
    OverlayShapeInstance inst = instances[iid];
    float2 unit = kQuad[vid];
    float2 pos = inst.rect.xy + unit * inst.rect.zw;
    float ndcX = (pos.x / max(frame.viewportAndScale.x, 1.0)) * 2.0 - 1.0;
    float ndcY = 1.0 - (pos.y / max(frame.viewportAndScale.y, 1.0)) * 2.0;

    OverlayShapeOut out;
    out.position = float4(ndcX, ndcY, 0.0, 1.0);
    out.screenPos = pos;
    out.localPos = unit * inst.rect.zw;
    out.size = inst.rect.zw;
    out.fillColor = inst.fillColor;
    out.strokeColor = inst.strokeColor;
    out.params = inst.params;
    out.invScale = frame.viewportAndScale.z;
    out.overlayAlpha = clamp(frame.themeParams.w, 0.0, 1.0);
    return out;
}

fragment float4 troveOverlayShapeFragment(OverlayShapeOut in [[stage_in]]) {
    float clipTopY = in.params.w;
    float topFade = 1.0;
    if (clipTopY > 0.0) {
        topFade = smoothstep(clipTopY - 22.0, clipTopY + 6.0, in.screenPos.y);
        if (topFade <= 0.002) {
            discard_fragment();
        }
    }
    float masterA = topFade * in.overlayAlpha;
    if (masterA <= 0.002) {
        discard_fragment();
    }
    int kind = int(in.params.z + 0.5);
    float2 halfSize = in.size * 0.5;
    float aa = max(0.35, in.invScale * 0.78);
    float radius = min(in.params.x, min(halfSize.x, halfSize.y));
    float2 p = in.localPos - halfSize;

    if (kind == 3) {
        float4 col = in.fillColor;
        return float4(col.rgb * col.a, col.a) * masterA;
    }

    float d = sdSquircleBox(p, halfSize, radius);
    float mask = 1.0 - smoothstep(-aa, aa, d);
    if (mask <= 0.002) { discard_fragment(); }

    if (kind == 4) {
        // Horizontal two-stop gradient swatch band inside squircle mask (fillColor -> strokeColor)
        float t = clamp(in.localPos.x / max(in.size.x, 1.0), 0.0, 1.0);
        float4 grad = mix(in.fillColor, in.strokeColor, t);
        return float4(grad.rgb * grad.a, grad.a) * mask * masterA;
    }

    if (kind == 5) {
        // Analytic cubic Bezier easing curve SDF:
        // fillColor = (x1, y1, x2, y2) control points, strokeColor = curve RGBA, params.y = animated dot t (0..1)
        float2 uv = float2(
            clamp((in.localPos.x - 10.0) / max(in.size.x - 20.0, 1.0), -0.1, 1.1),
            clamp(1.0 - (in.localPos.y - 10.0) / max(in.size.y - 20.0, 1.0), -0.1, 1.1)
        );
        float2 p0 = float2(0.0, 0.0);
        float2 p1 = in.fillColor.xy;
        float2 p2 = in.fillColor.zw;
        float2 p3 = float2(1.0, 1.0);
        float minDist = 1e6;
        float2 prevPt = p0;
        for (int i = 1; i <= 16; ++i) {
            float t = float(i) / 16.0;
            float u = 1.0 - t;
            float2 curPt = u*u*u*p0 + 3.0*u*u*t*p1 + 3.0*u*t*t*p2 + t*t*t*p3;
            float2 pa = uv - prevPt;
            float2 ba = curPt - prevPt;
            float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
            minDist = min(minDist, length(pa - ba * h));
            prevPt = curPt;
        }
        float scalePx = max(1.0, min(in.size.x - 20.0, in.size.y - 20.0));
        float curveDistPx = minDist * scalePx - 1.65;
        float curveA = (1.0 - smoothstep(-aa, aa, curveDistPx)) * mask;
        float dotT = clamp(in.params.y, 0.0, 1.0);
        float uDot = 1.0 - dotT;
        float2 dotPt = uDot*uDot*uDot*p0 + 3.0*uDot*uDot*dotT*p1 + 3.0*uDot*dotT*dotT*p2 + dotT*dotT*dotT*p3;
        float dotDistPx = length((uv - dotPt) * float2(max(1.0, in.size.x - 20.0), max(1.0, in.size.y - 20.0))) - 3.6;
        float dotA = (1.0 - smoothstep(-aa, aa, dotDistPx)) * mask * in.strokeColor.a;
        float combinedA = clamp(max(curveA * in.strokeColor.a, dotA), 0.0, 1.0);
        float3 rgb = mix(in.strokeColor.rgb, float3(1.0), dotA * 0.65);
        return float4(rgb * combinedA, combinedA) * masterA;
    }

    if (kind == 6) {
        // Sleek circular radial progress ring on translucent dark-glass badge (cloud downloading indicator):
        // fillColor = badge backdrop RGBA, strokeColor = arc RGBA, params.y = progress (0..1).
        float rOuter = min(halfSize.x, halfSize.y);
        float dCirc = length(p) - rOuter;
        float cMask = 1.0 - smoothstep(-aa, aa, dCirc);
        if (cMask <= 0.002) { discard_fragment(); }
        float prog = clamp(in.params.y, 0.0, 1.0);
        float4 baseCol = float4(in.fillColor.rgb * in.fillColor.a, in.fillColor.a) * cMask;
        float ringR = max(2.0, rOuter - 3.2);
        float halfThick = 1.05;
        float distRing = abs(length(p) - ringR) - halfThick;
        float ringMask = (1.0 - smoothstep(-aa, aa, distRing)) * cMask;
        float4 trackCol = float4(float3(0.95) * 0.22, 0.22);
        float4 col = overPremul(trackCol * ringMask, baseCol);
        float sweepEnd = max(0.08, prog);
        float arcA = 0.0;
        if (sweepEnd >= 0.995) {
            arcA = ringMask;
        } else {
            float inArc = 0.0;
            if (ringMask > 0.001 && dot(p, p) > 1e-4) {
                float ang = atan2(p.x, -p.y);
                if (ang < 0.0) { ang += 6.2831853; }
                float frac = ang / 6.2831853;
                float angAA = aa / max(ringR * 6.2831853, 1.0);
                inArc = 1.0 - smoothstep(sweepEnd - angAA, sweepEnd + angAA, frac);
            }
            float2 cap0 = float2(0.0, -ringR);
            float endRad = sweepEnd * 6.2831853;
            float2 cap1 = float2(sin(endRad), -cos(endRad)) * ringR;
            float dCap = min(length(p - cap0), length(p - cap1)) - halfThick;
            float capMask = (1.0 - smoothstep(-aa, aa, dCap)) * cMask;
            arcA = max(ringMask * inArc, capMask);
        }
        float4 arcCol = float4(in.strokeColor.rgb * in.strokeColor.a, in.strokeColor.a) * arcA;
        col = overPremul(arcCol, col);
        float rim = smoothstep(-(0.75 + aa), -(0.75 - aa), dCirc) * cMask;
        col = overPremul(float4(float3(1.0) * 0.22, 0.22) * rim, col);
        return col * masterA;
    }

    float4 col = float4(in.fillColor.rgb * in.fillColor.a, in.fillColor.a) * mask;

    float strokeW = in.params.y;
    if (strokeW > 0.05 && in.strokeColor.a > 0.01) {
        float ring = smoothstep(-(strokeW + aa), -(strokeW - aa), d) * mask;
        float4 st = float4(in.strokeColor.rgb * in.strokeColor.a, in.strokeColor.a);
        col = mix(col, st, ring);
    }

    if (kind == 1) {
        float2 np = p / max(min(halfSize.x, halfSize.y), 1.0);
        float2 a1 = float2(-0.36, -0.02), b1 = float2(-0.10, 0.28);
        float2 a2 = float2(-0.10, 0.28), b2 = float2(0.42, -0.28);
        float2 pa1 = np - a1, ba1 = b1 - a1;
        float d1 = length(pa1 - ba1 * clamp(dot(pa1, ba1) / dot(ba1, ba1), 0.0, 1.0));
        float2 pa2 = np - a2, ba2 = b2 - a2;
        float d2 = length(pa2 - ba2 * clamp(dot(pa2, ba2) / dot(ba2, ba2), 0.0, 1.0));
        float seg = min(d1, d2) * min(halfSize.x, halfSize.y) - 1.1;
        float mark = 1.0 - smoothstep(-aa, aa, seg);
        float glyphA = clamp(in.fillColor.a * 1.15, 0.0, 1.0);
        float4 wCol = float4(float3(0.98) * glyphA, glyphA);
        col = mix(col, wCol, mark);
    } else if (kind == 2) {
        float2 np = p / max(min(halfSize.x, halfSize.y), 1.0);
        float d1 = abs(np.x - np.y) * 0.7071;
        float d2 = abs(np.x + np.y) * 0.7071;
        float rad = max(abs(np.x), abs(np.y)) - 0.36;
        float seg = max(min(d1, d2), rad) * min(halfSize.x, halfSize.y) - 1.05;
        float mark = 1.0 - smoothstep(-aa, aa, seg);
        float glyphA = clamp(in.fillColor.a * 1.15, 0.0, 1.0);
        float4 wCol = float4(float3(0.98) * glyphA, glyphA);
        col = mix(col, wCol, mark);
    }
    return col * masterA;
}

// MARK: - Dual-Format Overlay Text Atlas Pipeline (R8 Grayscale Glyphs + RGBA8 Color Sub-Atlas)

struct OverlayTextOut {
    float4 position [[position]];
    float2 screenPos;
    float2 uv;
    float4 color        [[flat]];
    float4 params       [[flat]];
    float  overlayAlpha [[flat]];
};

vertex OverlayTextOut troveOverlayTextVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device OverlayTextInstance *instances [[buffer(0)]],
    constant FrameUniforms &frame [[buffer(1)]]
) {
    OverlayTextInstance inst = instances[iid];
    float2 unit = kQuad[vid];
    float2 pos = inst.rect.xy + unit * inst.rect.zw;
    float ndcX = (pos.x / max(frame.viewportAndScale.x, 1.0)) * 2.0 - 1.0;
    float ndcY = 1.0 - (pos.y / max(frame.viewportAndScale.y, 1.0)) * 2.0;

    OverlayTextOut out;
    out.position = float4(ndcX, ndcY, 0.0, 1.0);
    out.screenPos = pos;
    out.uv = mix(inst.uvRect.xy, inst.uvRect.zw, unit);
    out.color = inst.color;
    out.params = inst.params;
    out.overlayAlpha = clamp(frame.themeParams.w, 0.0, 1.0);
    return out;
}

fragment float4 troveOverlayTextFragment(
    OverlayTextOut in [[stage_in]],
    texture2d<float> textAtlas [[texture(0)]],
    texture2d<float> colorTextAtlas [[texture(1)]],
    sampler textSamp [[sampler(0)]]
) {
    float clipTop = in.params.x;
    float clipBottom = in.params.y;
    float topFade = 1.0;
    if (clipTop > 0.0) {
        topFade = smoothstep(clipTop - 22.0, clipTop + 6.0, in.screenPos.y);
        if (topFade <= 0.002) { discard_fragment(); }
    }
    if (clipBottom > 0.0 && in.screenPos.y > clipBottom) { discard_fragment(); }

    float alphaMod = topFade * in.overlayAlpha * in.color.a;
    if (in.params.z > 0.5) {
        // RGBA8 premultiplied color sub-atlas (color Emoji, colored tag dots, multicolor SF Symbols)
        float4 cSample = colorTextAtlas.sample(textSamp, in.uv);
        float outA = cSample.a * alphaMod;
        if (outA <= 0.002) { discard_fragment(); }
        return float4(cSample.rgb * alphaMod, outA);
    }

    float glyphA = textAtlas.sample(textSamp, in.uv).r;
    float outA = alphaMod * glyphA;
    if (outA <= 0.002) { discard_fragment(); }
    return float4(in.color.rgb * outA, outA);
}

// MARK: - Marquee Selection Box

struct MarqueeOut {
    float4 position [[position]];
    float2 localPos;
    float2 size         [[flat]];
    float  radius       [[flat]];
    float  invScale     [[flat]];
    float4 accentLinear [[flat]];
};

vertex MarqueeOut troveMarqueeVertex(
    uint vid [[vertex_id]],
    constant MarqueeUniforms &u [[buffer(0)]]
) {
    MarqueeOut out;
    float2 unit = kQuad[vid];
    float2 px = u.rect.xy + unit * u.rect.zw;
    float ndcX = (px.x / max(u.viewport.x, 1.0)) * 2.0 - 1.0;
    float ndcY = 1.0 - (px.y / max(u.viewport.y, 1.0)) * 2.0;
    out.position = float4(ndcX, ndcY, 0.0, 1.0);
    out.localPos = unit * u.rect.zw;
    out.size = u.rect.zw;
    out.radius = u.viewport.z;
    out.invScale = u.viewport.w;
    out.accentLinear = u.accentLinear;
    return out;
}

fragment float4 troveMarqueeFragment(MarqueeOut in [[stage_in]]) {
    float2 halfSize = in.size * 0.5;
    float r = min(in.radius, min(halfSize.x, halfSize.y));
    float d = sdSquircleBox(in.localPos - halfSize, halfSize, r);
    float aa = max(0.35, in.invScale * 0.85);
    float mask = 1.0 - smoothstep(-aa, aa, d);
    if (mask <= 0.002) { discard_fragment(); }
    float isDark = in.accentLinear.a;
    float border = smoothstep(-(1.0 + aa), -(1.0 - aa), d) * mask;
    float3 fillRgb = in.accentLinear.rgb;
    float fillA = (isDark > 0.5 ? 0.10 : 0.08) * mask;
    float borderA = (isDark > 0.5 ? 0.62 : 0.56) * border;
    float outA = max(fillA, borderA);
    return float4(fillRgb * outA, outA);
}

// MARK: - Fullscreen Linear Wall-to-Wall Zoom Crossfade Composite (Zero Shadow Bleed, Zero Underlay Residue)

struct ZoomCompositeOut {
    float4 position [[position]];
    float2 uv;
};

vertex ZoomCompositeOut troveZoomCompositeVertex(uint vid [[vertex_id]]) {
    float2 unit = kQuad[vid];
    ZoomCompositeOut out;
    out.position = float4(unit.x * 2.0 - 1.0, 1.0 - unit.y * 2.0, 0.0, 1.0);
    out.uv = unit;
    return out;
}

fragment float4 troveZoomCompositeFragment(
    ZoomCompositeOut in [[stage_in]],
    texture2d<float> topLayerTex [[texture(0)]],
    sampler texSamp [[sampler(0)]],
    constant float &blendAlpha [[buffer(0)]]
) {
    float a = clamp(blendAlpha, 0.0, 1.0);
    float4 s = topLayerTex.sample(texSamp, in.uv);
    return float4(s.rgb * a, a);
}
"""
