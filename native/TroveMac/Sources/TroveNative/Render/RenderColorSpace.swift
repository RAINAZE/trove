import CoreGraphics
import Foundation

/// Shared Display P3 color spaces and CoreGraphics bitmap context builders across `Render/`, `Core/`, and `AI/`.
enum RenderColorSpace {
    /// Exact Display P3 (D65) CIE Y luminance weights (`0.22897456, 0.69173852, 0.07928691`).
    static let displayP3LumaWeights = SIMD3<Float>(0.22897456, 0.69173852, 0.07928691)

    static let displayP3: CGColorSpace = CGColorSpace(name: CGColorSpace.displayP3)
        ?? CGColorSpace(name: CGColorSpace.sRGB)
        ?? CGColorSpaceCreateDeviceRGB()

    static let sRGB: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        ?? CGColorSpaceCreateDeviceRGB()

    static let extendedLinearDisplayP3: CGColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        ?? displayP3

    /// IEEE-754 half-float premultiplied-last RGBA16F layout for `.rgba16Float` Extended Linear Display P3 textures.
    static let rgba16FloatBitmapInfo: UInt32 =
        CGBitmapInfo.floatComponents.rawValue
        | CGBitmapInfo.byteOrder16Little.rawValue
        | CGImageAlphaInfo.premultipliedLast.rawValue

    /// `bgra8Unorm` / `bgra8Unorm_srgb` premultiplied-first little-endian layout used by Metal textures.
    static let bgra32BitmapInfo: UInt32 =
        CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

    /// Standard premultiplied-last RGBA8 layout for CGImage rendering.
    static let rgba32BitmapInfo: UInt32 =
        CGImageAlphaInfo.premultipliedLast.rawValue

    /// Creates a Display P3 BGRA32 `CGContext` backed by caller-owned memory (or CoreGraphics-managed when `data == nil`).
    static func makeP3BGRAContext(
        data: UnsafeMutableRawPointer? = nil,
        width: Int,
        height: Int,
        bytesPerRow: Int? = nil
    ) -> CGContext? {
        CGContext(
            data: data,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow ?? (width * 4),
            space: displayP3,
            bitmapInfo: bgra32BitmapInfo
        )
    }

    /// Creates an RGBA8 Display P3 `CGContext`, runs `draw`, and returns the resulting `CGImage`.
    static func makeP3CGImage(
        width: Int,
        height: Int,
        draw: (CGContext) -> Void
    ) -> CGImage? {
        guard width > 0, height > 0,
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: displayP3,
                  bitmapInfo: rgba32BitmapInfo
              )
        else { return nil }
        draw(ctx)
        return ctx.makeImage()
    }

    /// Shared MSL 2.4+ colorimetric primitives for Display P3 stages:
    /// - Display P3 (D65) CIE Y luminance weights (`kDisplayP3Luma`)
    /// - D65 Linear sRGB -> Linear Display P3 3×3 matrix (`kTroveSRGBLinearToDisplayP3`) & sRGB OETF/EOTF
    /// - ITU-R BT.2390-11 ICtCp Hermite perceptual EDR/HDR highlight roll-off (`troveTonemapBT2390P3`)
    static let mslColorScienceHelpers: String = """
    // Exact Display P3 (D65) CIE Y luminance coefficients
    constant float3 kDisplayP3Luma = float3(0.22897456, 0.69173852, 0.07928691);

    // D65 Linear sRGB -> Linear Display P3 conversion matrix (column-major)
    constant float3x3 kTroveSRGBLinearToDisplayP3 = float3x3(
        float3(0.8224621, 0.0331942, 0.0170827),
        float3(0.1775380, 0.9668058, 0.0723974),
        float3(0.0000000, 0.0000000, 0.9105199)
    );

    // D65 Linear Display P3 -> ITU-R BT.2100 Crosstalk-Compensated LMS (column-major)
    constant float3x3 kTroveP3LinearToBT2100LMS = float3x3(
        float3(0.3345506, 0.1585202, 0.0205812),
        float3(0.5763911, 0.7136129, 0.0916957),
        float3(0.0890583, 0.1278668, 0.8877231)
    );

    // Inverse ITU-R BT.2100 LMS -> D65 Linear Display P3 (column-major)
    constant float3x3 kTroveBT2100LMSToP3Linear = float3x3(
        float3( 4.8422404, -1.0754322, -0.0011790),
        float3(-3.9212731,  2.2986360, -0.1465214),
        float3( 0.0790327, -0.2232038,  1.1477004)
    );

    inline float3 troveSrgbToLinear(float3 c) {
        float3 clamped = clamp(c, 0.0, 1.0);
        float3 lo = clamped / 12.92;
        float3 hi = pow((clamped + 0.055) / 1.055, float3(2.4));
        return select(hi, lo, clamped <= 0.04045);
    }

    inline float3 troveLinearToSrgb(float3 c) {
        float3 clamped = clamp(c, 0.0, 1.0);
        float3 lo = clamped * 12.92;
        float3 hi = 1.055 * pow(clamped, float3(1.0 / 2.4)) - 0.055;
        return select(hi, lo, clamped <= 0.0031308);
    }

    // Converts gamma-encoded sRGB into Display P3 OETF bytes for `.bgra8Unorm` Display P3 layers.
    inline float3 troveSRGBEncodedToDisplayP3Encoded(float3 srgbEncoded) {
        float3 linSRGB = troveSrgbToLinear(srgbEncoded);
        float3 linP3 = max(kTroveSRGBLinearToDisplayP3 * linSRGB, float3(0.0));
        return troveLinearToSrgb(linP3);
    }

    inline float trovePQEncodeScalar(float y) {
        const float m1 = 0.1593017578125;
        const float m2 = 78.84375;
        const float c1 = 0.8359375;
        const float c2 = 18.8515625;
        const float c3 = 18.6875;
        float ym = pow(clamp(y, 0.0, 1.0), m1);
        return pow(max(0.0, (c1 + c2 * ym) / (1.0 + c3 * ym)), m2);
    }

    inline float3 trovePQEncode(float3 y) {
        const float m1 = 0.1593017578125;
        const float m2 = 78.84375;
        const float c1 = 0.8359375;
        const float c2 = 18.8515625;
        const float c3 = 18.6875;
        float3 ym = pow(clamp(y, float3(0.0), float3(1.0)), float3(m1));
        return pow(max(float3(0.0), (c1 + c2 * ym) / (1.0 + c3 * ym)), float3(m2));
    }

    inline float3 trovePQDecode(float3 e) {
        const float invM1 = 1.0 / 0.1593017578125;
        const float invM2 = 1.0 / 78.84375;
        const float c1 = 0.8359375;
        const float c2 = 18.8515625;
        const float c3 = 18.6875;
        float3 ep = pow(clamp(e, float3(0.0), float3(1.0)), float3(invM2));
        return pow(max(ep - c1, float3(0.0)) / max(c2 - c3 * ep, float3(1e-6)), float3(invM1));
    }

    // ITU-R BT.2390-11 ICtCp C^1 Hermite highlight roll-off anchored at BT.2408 diffuse white (1.0 = 203 nits).
    // Preserves constant hue under EDR/SDR compression and keeps shadow/midtone pixels strictly 1:1 below KS.
    inline float3 troveTonemapBT2390P3(float3 linP3, float targetHeadroom) {
        float hr = max(1.0, targetHeadroom);
        float3 rgb = max(linP3, float3(0.0));
        float peak = max(rgb.r, max(rgb.g, rgb.b));
        if (peak <= 1e-6) {
            return float3(0.0);
        }

        float targetNits = clamp(hr * 203.0, 203.0, 10000.0);
        float srcPeakNits = min(10000.0, max(1600.0, targetNits * 1.5));
        float eMaxSrc = max(1e-5, trovePQEncodeScalar(srcPeakNits / 10000.0));
        float eMaxTgt = trovePQEncodeScalar(targetNits / 10000.0);
        float maxLum = eMaxTgt / eMaxSrc;
        float ks = max(0.0, 1.5 * maxLum - 0.5);

        float3 lms = max(kTroveP3LinearToBT2100LMS * (rgb * (203.0 / 10000.0)), float3(0.0));
        float3 lmsPQ = trovePQEncode(lms);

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
        float3 lmsNew = trovePQDecode(lmsPQNew);
        float3 outP3 = max((kTroveBT2100LMSToP3Linear * lmsNew) * (10000.0 / 203.0), float3(0.0));
        float maxOut = max(outP3.r, max(outP3.g, outP3.b));
        if (maxOut > hr) {
            outP3 *= (hr / maxOut);
        }
        return outP3;
    }
    """
}
