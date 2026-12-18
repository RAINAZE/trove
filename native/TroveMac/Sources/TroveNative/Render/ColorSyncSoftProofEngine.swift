import ColorSync
import CoreGraphics
import Foundation
import Metal

// MARK: - ColorSync Soft-Proofing Profile & Rendering Intent Types

enum SoftProofRenderingIntent: String, CaseIterable, Identifiable, Sendable {
    case relativeColorimetric = "relative"
    case perceptual = "perceptual"
    case saturation = "saturation"
    case absoluteColorimetric = "absolute"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .relativeColorimetric:
            return TroveL10n.t("softproof.intent.relative", fallback: "相对色度")
        case .perceptual:
            return TroveL10n.t("softproof.intent.perceptual", fallback: "感知")
        case .saturation:
            return TroveL10n.t("softproof.intent.saturation", fallback: "饱和度")
        case .absoluteColorimetric:
            return TroveL10n.t("softproof.intent.absolute", fallback: "绝对色度")
        }
    }

    var colorSyncConstant: CFString {
        switch self {
        case .relativeColorimetric: return kColorSyncRenderingIntentRelative.takeUnretainedValue()
        case .perceptual: return kColorSyncRenderingIntentPerceptual.takeUnretainedValue()
        case .saturation: return kColorSyncRenderingIntentSaturation.takeUnretainedValue()
        case .absoluteColorimetric: return kColorSyncRenderingIntentAbsolute.takeUnretainedValue()
        }
    }
}

enum SoftProofColorSpaceKind: String, Sendable {
    case rgb = "RGB "
    case cmyk = "CMYK"
    case gray = "GRAY"
    case other = "OTHR"

    var channelCount: Int {
        switch self {
        case .cmyk: return 4
        case .gray: return 1
        case .rgb, .other: return 3
        }
    }

    var badgeText: String {
        switch self {
        case .rgb: return "RGB"
        case .cmyk: return "CMYK"
        case .gray: return "GRAY"
        case .other: return "ICC"
        }
    }
}

struct SoftProofProfileDescriptor: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let path: String
    let colorSpace: SoftProofColorSpaceKind
    let isCurated: Bool

    var url: URL { URL(fileURLWithPath: path) }
}

struct SoftProofBakedLUT {
    static let gridDimension: Int = 33
    static let expectedVRAMBytes: Int = gridDimension * gridDimension * gridDimension * 4 * MemoryLayout<UInt16>.stride // 287,496 B (~280.8 KiB)

    let profile: SoftProofProfileDescriptor
    let intent: SoftProofRenderingIntent
    let blackPointCompensation: Bool
    let simulatePaperWhite: Bool
    let texture3D: MTLTexture
    let outOfGamutLatticeRatio: Float
    let bakeDurationMs: Double

    func releaseGPU() {
        _ = texture3D.setPurgeableState(.empty)
    }
}

/// Real-time optical cursor readout (Linear Display P3 nits, relative EV, OKLCH, sRGB, and A/B ΔE00).
struct StageOpticalProbeReadout: Equatable, Sendable {
    let pixelCoord: SIMD2<Int>
    let linearP3: SIMD3<Float>
    let nits: Float               // Linear P3 CIE Y * 203.0 nits (ITU-R BT.2408)
    let relativeEV: Float         // log2(max(Y, 1e-5) / 0.18)
    let oklch: SIMD3<Float>       // (L in 0..1, C >= 0, H in 0..360 deg)
    let encodedP3: SIMD3<Float>
    let hexCode: String

    // Optional Compare B values when comparing two images
    let hasSecondary: Bool
    let secondaryNits: Float
    let secondaryEV: Float
    let deltaE2000: Float
    let deltaEV: Float
}

// MARK: - ColorSync Real-Time 33³ 3D LUT Baker & CIEDE2000 / OKLCH Color Science Engine

final class ColorSyncSoftProofEngine: @unchecked Sendable {
    static let shared = ColorSyncSoftProofEngine()

    private let lock = NSLock()
    private var cachedProfiles: [SoftProofProfileDescriptor]? = nil

    private init() {}

    // MARK: - Shared MSL 2.4 CIEDE2000 (Sharma 2005) + Magma Heatmap + Soft-Proof Tetrahedral Sampling

    /// Exact Sharma (2005) CIEDE2000 ΔE00, Magma perceptual colormap, and 33³ tetrahedral ColorSync soft-proof shader helpers.
    /// Designed to be concatenated after `RenderColorSpace.mslColorScienceHelpers`.
    nonisolated static let ciede2000AndProofMSL: String = """
    // Exact Display P3 (D65) Linear -> CIE XYZ (D65) 3x3 matrix (column-major)
    constant float3x3 kProofP3LinearToXYZ = float3x3(
        float3(0.48657095, 0.22897456, 0.00000000),
        float3(0.26566769, 0.69173852, 0.04511338),
        float3(0.19821729, 0.07928691, 1.04394437)
    );

    inline float troveLabF(float t) {
        const float eps = 216.0 / 24389.0;      // (6/29)^3
        const float kappa = 24389.0 / 27.0;     // (29/3)^3
        return (t > eps) ? pow(t, 1.0 / 3.0) : ((kappa * t + 16.0) / 116.0);
    }

    inline float3 troveLinearP3ToLab(float3 linP3) {
        float3 xyz = max(kProofP3LinearToXYZ * max(linP3, float3(0.0)), float3(0.0));
        // D65 reference white point (Xn=0.95047, Yn=1.00000, Zn=1.08883)
        float fx = troveLabF(xyz.x / 0.95047);
        float fy = troveLabF(xyz.y / 1.00000);
        float fz = troveLabF(xyz.z / 1.08883);
        float L = 116.0 * fy - 16.0;
        float a = 500.0 * (fx - fy);
        float b = 200.0 * (fy - fz);
        return float3(L, a, b);
    }

    // Exact Sharma, Wu, Dalal (2005) CIEDE2000 perceptual color difference (kL = kC = kH = 1.0).
    inline float troveCIEDE2000Lab(float3 lab1, float3 lab2) {
        const float deg2rad = 0.017453292519943295;
        const float rad2deg = 57.29577951308232;
        const float pow25_7 = 6103515625.0; // 25^7

        float C1 = sqrt(lab1.y * lab1.y + lab1.z * lab1.z);
        float C2 = sqrt(lab2.y * lab2.y + lab2.z * lab2.z);
        float Cbar = 0.5 * (C1 + C2);
        float Cbar7 = pow(Cbar, 7.0);
        float G = 0.5 * (1.0 - sqrt(Cbar7 / (Cbar7 + pow25_7)));

        float a1p = (1.0 + G) * lab1.y;
        float a2p = (1.0 + G) * lab2.y;
        float C1p = sqrt(a1p * a1p + lab1.z * lab1.z);
        float C2p = sqrt(a2p * a2p + lab2.z * lab2.z);

        float h1p = (C1p < 1e-6) ? 0.0 : fmod(atan2(lab1.z, a1p) * rad2deg + 360.0, 360.0);
        float h2p = (C2p < 1e-6) ? 0.0 : fmod(atan2(lab2.z, a2p) * rad2deg + 360.0, 360.0);

        float dLp = lab2.x - lab1.x;
        float dCp = C2p - C1p;

        float dhp = 0.0;
        if (C1p * C2p > 1e-10) {
            float dh = h2p - h1p;
            if (abs(dh) <= 180.0) {
                dhp = dh;
            } else if (dh > 180.0) {
                dhp = dh - 360.0;
            } else {
                dhp = dh + 360.0;
            }
        }
        float dHp = 2.0 * sqrt(max(0.0, C1p * C2p)) * sin(0.5 * dhp * deg2rad);

        float Lbarp = 0.5 * (lab1.x + lab2.x);
        float Cbarp = 0.5 * (C1p + C2p);

        float Hbarp = h1p + h2p;
        if (C1p * C2p > 1e-10) {
            if (abs(h1p - h2p) <= 180.0) {
                Hbarp = 0.5 * (h1p + h2p);
            } else if ((h1p + h2p) < 360.0) {
                Hbarp = 0.5 * (h1p + h2p + 360.0);
            } else {
                Hbarp = 0.5 * (h1p + h2p - 360.0);
            }
        }

        float T = 1.0
            - 0.17 * cos((Hbarp - 30.0) * deg2rad)
            + 0.24 * cos((2.0 * Hbarp) * deg2rad)
            + 0.32 * cos((3.0 * Hbarp + 6.0) * deg2rad)
            - 0.20 * cos((4.0 * Hbarp - 63.0) * deg2rad);

        float dTheta = 30.0 * exp(-pow((Hbarp - 275.0) / 25.0, 2.0));
        float Cbarp7 = pow(Cbarp, 7.0);
        float RC = 2.0 * sqrt(Cbarp7 / (Cbarp7 + pow25_7));

        float Lm50sq = (Lbarp - 50.0) * (Lbarp - 50.0);
        float SL = 1.0 + (0.015 * Lm50sq) / sqrt(20.0 + Lm50sq);
        float SC = 1.0 + 0.045 * Cbarp;
        float SH = 1.0 + 0.015 * Cbarp * T;
        float RT = -sin(2.0 * dTheta * deg2rad) * RC;

        float termL = dLp / SL;
        float termC = dCp / SC;
        float termH = dHp / SH;
        float dE2 = termL * termL + termC * termC + termH * termH + RT * termC * termH;
        return sqrt(max(0.0, dE2));
    }

    inline float troveCIEDE2000LinearP3(float3 linP3A, float3 linP3B) {
        return troveCIEDE2000Lab(troveLinearP3ToLab(linP3A), troveLinearP3ToLab(linP3B));
    }

    // Perceptually uniform Magma colormap (returns linear Display P3 RGB for both SDR & EDR surfaces).
    inline float3 troveMagmaColormapLinearP3(float t) {
        float x = clamp(t, 0.0, 1.0);
        float3 c0 = float3(0.001, 0.000, 0.014);
        float3 c1 = float3(0.180, 0.047, 0.340);
        float3 c2 = float3(0.550, 0.160, 0.505);
        float3 c3 = float3(0.870, 0.285, 0.410);
        float3 c4 = float3(0.992, 0.625, 0.430);
        float3 c5 = float3(0.987, 0.991, 0.749);
        float3 enc;
        if (x < 0.2) {
            enc = mix(c0, c1, x / 0.2);
        } else if (x < 0.4) {
            enc = mix(c1, c2, (x - 0.2) / 0.2);
        } else if (x < 0.6) {
            enc = mix(c2, c3, (x - 0.4) / 0.2);
        } else if (x < 0.8) {
            enc = mix(c3, c4, (x - 0.6) / 0.2);
        } else {
            enc = mix(c4, c5, (x - 0.8) / 0.2);
        }
        return troveSrgbToLinear(enc);
    }

    // Tetrahedral sampling of a 33x33x33 .rgba16Float ColorSync soft-proof LUT
    // (rgb = soft-proofed Linear Display P3, a = pre-baked round-trip CIEDE2000 ΔE00).
    inline float4 troveSampleSoftProofTetrahedral(texture3d<float> lut, float3 normP3Encoded) {
        const float maxIdx = 32.0;
        float3 scaled = clamp(normP3Encoded, float3(0.0), float3(1.0)) * maxIdx;
        uint3 p0 = uint3(min(floor(scaled), float3(maxIdx)));
        uint3 p1 = min(p0 + uint3(1u), uint3(32u));
        float3 f = scaled - float3(p0);

        float4 c000 = lut.read(uint3(p0.x, p0.y, p0.z));
        float4 c111 = lut.read(uint3(p1.x, p1.y, p1.z));

        if (f.r > f.g) {
            if (f.g > f.b) {
                float4 c100 = lut.read(uint3(p1.x, p0.y, p0.z));
                float4 c110 = lut.read(uint3(p1.x, p1.y, p0.z));
                return (1.0 - f.r) * c000 + (f.r - f.g) * c100 + (f.g - f.b) * c110 + f.b * c111;
            } else if (f.r > f.b) {
                float4 c100 = lut.read(uint3(p1.x, p0.y, p0.z));
                float4 c101 = lut.read(uint3(p1.x, p0.y, p1.z));
                return (1.0 - f.r) * c000 + (f.r - f.b) * c100 + (f.b - f.g) * c101 + f.g * c111;
            } else {
                float4 c001 = lut.read(uint3(p0.x, p0.y, p1.z));
                float4 c101 = lut.read(uint3(p1.x, p0.y, p1.z));
                return (1.0 - f.b) * c000 + (f.b - f.r) * c001 + (f.r - f.g) * c101 + f.g * c111;
            }
        } else {
            if (f.b > f.g) {
                float4 c001 = lut.read(uint3(p0.x, p0.y, p1.z));
                float4 c011 = lut.read(uint3(p0.x, p1.y, p1.z));
                return (1.0 - f.b) * c000 + (f.b - f.g) * c001 + (f.g - f.r) * c011 + f.r * c111;
            } else if (f.b > f.r) {
                float4 c010 = lut.read(uint3(p0.x, p1.y, p0.z));
                float4 c011 = lut.read(uint3(p0.x, p1.y, p1.z));
                return (1.0 - f.g) * c000 + (f.g - f.b) * c010 + (f.b - f.r) * c011 + f.r * c111;
            } else {
                float4 c010 = lut.read(uint3(p0.x, p1.y, p0.z));
                float4 c110 = lut.read(uint3(p1.x, p1.y, p0.z));
                return (1.0 - f.g) * c000 + (f.g - f.r) * c010 + (f.r - f.b) * c110 + f.b * c111;
            }
        }
    }

    inline float3 troveApplySoftProofAndGamut(
        float3 linP3,
        texture3d<float> proofLUT,
        bool showGamutHeatmap,
        float gamutThresholdDE,
        float2 screenPt
    ) {
        float3 clampedLin = clamp(linP3, float3(0.0), float3(1.0));
        float3 p3Enc = troveLinearToSrgb(clampedLin);
        float4 sampled = troveSampleSoftProofTetrahedral(proofLUT, p3Enc);
        // Any HDR energy > 1.0 automatically exceeds SDR/print target gamut.
        float hdrExcess = max(0.0, max(linP3.r, max(linP3.g, linP3.b)) - 1.0);
        float dE = sampled.a + hdrExcess * 25.0;
        float3 outLin = max(sampled.rgb, float3(0.0));

        if (showGamutHeatmap && dE >= max(0.5, gamutThresholdDE)) {
            float severity = clamp((dE - gamutThresholdDE) / 10.0, 0.0, 1.0);
            float3 heatCol = mix(
                troveSrgbToLinear(float3(0.98, 0.20, 0.68)),
                troveSrgbToLinear(float3(1.00, 0.92, 0.24)),
                severity * 0.55
            );
            float stripe = step(0.5, fract((screenPt.x + screenPt.y) / 8.0));
            float blend = mix(0.45, 0.82, severity) * mix(0.68, 1.0, stripe);
            outLin = mix(outLin, heatCol, blend);
        }
        return outLin;
    }
    """

    // MARK: - Profile Discovery

    /// Scans system and user ColorSync ICC directories (cached in memory; supports FOGRA39 / Japan Color / sRGB / P3 / Rec.709 / CMYK).
    func availableProfiles(forceRefresh: Bool = false) -> [SoftProofProfileDescriptor] {
        if !forceRefresh, let hit = lock.withLock({ cachedProfiles }) {
            return hit
        }

        let curatedOrder: [(matchSubstr: String, displayName: String)] = [
            ("srgb profile.icc", "sRGB IEC61966-2.1"),
            ("generic cmyk profile.icc", "Generic CMYK"),
            ("fogra39", "Coated FOGRA39 (CMYK)"),
            ("japancolor", "Japan Color (CMYK)"),
            ("swop", "US Web Coated SWOP (CMYK)"),
            ("itu-709.icc", "Rec.709 (ITU-R BT.709)"),
            ("adobergb1998.icc", "Adobe RGB (1998)"),
            ("display p3.icc", "Display P3"),
            ("itu-2020.icc", "Rec.2020 (ITU-R BT.2020)"),
            ("generic gray gamma 2.2", "Grayscale Gamma 2.2"),
        ]

        let searchDirs = [
            "/System/Library/ColorSync/Profiles",
            "/Library/ColorSync/Profiles",
            (NSHomeDirectory() as NSString).appendingPathComponent("Library/ColorSync/Profiles"),
            "/Library/Application Support/Adobe/Color/Profiles/Recommended",
        ]

        let fm = FileManager.default
        var found: [SoftProofProfileDescriptor] = []
        var seenPaths = Set<String>()

        for dir in searchDirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue,
                  let items = try? fm.contentsOfDirectory(atPath: dir)
            else { continue }
            for name in items.sorted() {
                let low = name.lowercased()
                guard low.hasSuffix(".icc") || low.hasSuffix(".icm") else { continue }
                let fullPath = (dir as NSString).appendingPathComponent(name)
                guard seenPaths.insert(fullPath).inserted else { continue }
                guard let desc = inspectProfile(at: URL(fileURLWithPath: fullPath), curatedHint: curatedOrder) else {
                    continue
                }
                found.append(desc)
            }
        }

        found.sort { a, b in
            if a.isCurated != b.isCurated { return a.isCurated }
            let idxA = curatedOrder.firstIndex(where: { a.path.lowercased().contains($0.matchSubstr) }) ?? 999
            let idxB = curatedOrder.firstIndex(where: { b.path.lowercased().contains($0.matchSubstr) }) ?? 999
            if idxA != idxB { return idxA < idxB }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        lock.withLock { cachedProfiles = found }
        return found
    }

    func inspectProfile(at url: URL) -> SoftProofProfileDescriptor? {
        inspectProfile(at: url, curatedHint: [])
    }

    private func inspectProfile(
        at url: URL,
        curatedHint: [(matchSubstr: String, displayName: String)]
    ) -> SoftProofProfileDescriptor? {
        guard let prof = ColorSyncProfileCreateWithURL(url as CFURL, nil)?.takeRetainedValue() else {
            return nil
        }
        let space = Self.colorSpaceKind(for: prof)
        // Soft-proofing targets RGB, CMYK, and Grayscale output/display profiles.
        guard space == .rgb || space == .cmyk || space == .gray else {
            return nil
        }
        let lowPath = url.path.lowercased()
        let curatedMatch = curatedHint.first(where: { lowPath.contains($0.matchSubstr) })
        let descStr = (ColorSyncProfileCopyDescriptionString(prof)?.takeRetainedValue() as String?)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = curatedMatch?.displayName
            ?? ((descStr?.isEmpty == false) ? descStr! : url.deletingPathExtension().lastPathComponent)
        return SoftProofProfileDescriptor(
            id: url.path,
            name: title,
            path: url.path,
            colorSpace: space,
            isCurated: curatedMatch != nil
        )
    }

    /// Reads the host-endian ICC header color space signature (bytes 16..<20 of `ColorSyncProfileCopyHeader`).
    static func colorSpaceKind(for profile: ColorSyncProfile) -> SoftProofColorSpaceKind {
        guard let hdr = ColorSyncProfileCopyHeader(profile)?.takeRetainedValue() as Data?,
              hdr.count >= 20
        else { return .rgb }
        let rawVal = hdr.subdata(in: 16..<20).withUnsafeBytes { $0.load(as: UInt32.self) }
        let bytes: [UInt8] = [
            UInt8((rawVal >> 24) & 0xFF),
            UInt8((rawVal >> 16) & 0xFF),
            UInt8((rawVal >> 8) & 0xFF),
            UInt8(rawVal & 0xFF),
        ]
        let tag = String(bytes: bytes, encoding: .ascii) ?? "RGB "
        switch tag {
        case "RGB ": return .rgb
        case "CMYK": return .cmyk
        case "GRAY": return .gray
        default: return .other
        }
    }

    // MARK: - Real-Time 33³ Float16 3D LUT Baking (`~280.8 KiB` VRAM)

    /// Bakes a Display P3 -> Target ICC -> Display P3 round-trip 33³ `.rgba16Float` 3D LUT texture (`~280.8 KiB`).
    /// RGB channels store Linear Display P3 soft-proofed output; Alpha channel stores exact round-trip CIEDE2000 ΔE00
    /// for real-time Out-of-Gamut heatmap overlay on Metal GPU.
    func bakeSoftProofLUT(
        profile: SoftProofProfileDescriptor,
        intent: SoftProofRenderingIntent = .relativeColorimetric,
        blackPointCompensation: Bool = true,
        simulatePaperWhite: Bool = false,
        device: MTLDevice
    ) -> SoftProofBakedLUT? {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let p3Prof = Self.makeDisplayP3Profile(),
              let targetProf = ColorSyncProfileCreateWithURL(profile.url as CFURL, nil)?.takeRetainedValue()
        else { return nil }

        let space = Self.colorSpaceKind(for: targetProf)
        let midCh = space.channelCount
        let kProf = kColorSyncProfile.takeUnretainedValue()
        let kIntent = kColorSyncRenderingIntent.takeUnretainedValue()
        let kTag = kColorSyncTransformTag.takeUnretainedValue()
        let kD2P = kColorSyncTransformDeviceToPCS.takeUnretainedValue()
        let kP2D = kColorSyncTransformPCSToDevice.takeUnretainedValue()
        let kBPC = kColorSyncBlackPointCompensation.takeUnretainedValue()
        let kExt = kColorSyncConvertUseExtendedRange.takeUnretainedValue()

        let forwardIntent = intent.colorSyncConstant
        let returnIntent: CFString = simulatePaperWhite
            ? kColorSyncRenderingIntentAbsolute.takeUnretainedValue()
            : kColorSyncRenderingIntentRelative.takeUnretainedValue()
        let bpcVal: CFBoolean = (blackPointCompensation && !simulatePaperWhite) ? kCFBooleanTrue : kCFBooleanFalse

        let fwdSeq: [[CFString: Any]] = [
            [kProf: p3Prof, kIntent: forwardIntent, kTag: kD2P, kBPC: bpcVal],
            [kProf: targetProf, kIntent: forwardIntent, kTag: kP2D, kBPC: bpcVal],
        ]
        let revSeq: [[CFString: Any]] = [
            [kProf: targetProf, kIntent: returnIntent, kTag: kD2P, kBPC: bpcVal],
            [kProf: p3Prof, kIntent: returnIntent, kTag: kP2D, kBPC: bpcVal],
        ]

        guard let fwd = ColorSyncTransformCreate(fwdSeq as CFArray, nil)?.takeRetainedValue(),
              let rev = ColorSyncTransformCreate(revSeq as CFArray, nil)?.takeRetainedValue()
        else { return nil }

        let n = SoftProofBakedLUT.gridDimension
        let total = n * n * n // 35,937 lattice points
        var src = [Float](repeating: 0, count: total * 3)
        var mid = [Float](repeating: 0, count: total * midCh)
        var dst = [Float](repeating: 0, count: total * 3)

        let inv = 1.0 / Float(n - 1)
        var writeIdx = 0
        for b in 0..<n {
            let fb = Float(b) * inv
            for g in 0..<n {
                let fg = Float(g) * inv
                for r in 0..<n {
                    src[writeIdx] = Float(r) * inv
                    src[writeIdx + 1] = fg
                    src[writeIdx + 2] = fb
                    writeIdx += 3
                }
            }
        }

        // Pass 1: Display P3 -> Target ICC (extended range enabled for RGB matrix profiles to preserve exact out-of-gamut excursion).
        let fwdOpts: CFDictionary? = (space == .rgb) ? ([kExt: true] as CFDictionary) : nil
        let ok1 = src.withUnsafeBytes { sPtr in
            mid.withUnsafeMutableBytes { mPtr in
                guard let sb = sPtr.baseAddress, let mb = mPtr.baseAddress else { return false }
                return ColorSyncTransformConvert(
                    fwd,
                    total, 1,
                    mb, kColorSync32BitFloat, ColorSyncDataLayout(kColorSyncByteOrderDefault), total * midCh * 4,
                    sb, kColorSync32BitFloat, ColorSyncDataLayout(kColorSyncByteOrderDefault), total * 12,
                    fwdOpts
                )
            }
        }
        guard ok1 else { return nil }

        // Clamp target device channels to physical [0, 1] device gamut while tracking excursion for RGB profiles.
        var excursions = [Float](repeating: 0, count: total)
        for i in 0..<total {
            var exc: Float = 0
            let base = i * midCh
            for c in 0..<midCh {
                let v = mid[base + c]
                if v < 0.0 {
                    exc = max(exc, -v)
                    mid[base + c] = 0.0
                } else if v > 1.0 {
                    exc = max(exc, v - 1.0)
                    mid[base + c] = 1.0
                }
            }
            excursions[i] = exc
        }

        // Pass 2: Clamped Target ICC -> Display P3
        let ok2 = mid.withUnsafeBytes { mPtr in
            dst.withUnsafeMutableBytes { dPtr in
                guard let mb = mPtr.baseAddress, let db = dPtr.baseAddress else { return false }
                return ColorSyncTransformConvert(
                    rev,
                    total, 1,
                    db, kColorSync32BitFloat, ColorSyncDataLayout(kColorSyncByteOrderDefault), total * 12,
                    mb, kColorSync32BitFloat, ColorSyncDataLayout(kColorSyncByteOrderDefault), total * midCh * 4,
                    nil
                )
            }
        }
        guard ok2 else { return nil }

        // Pack (Linear Display P3 proofed RGB, exact round-trip CIEDE2000 ΔE00) into 33³ .rgba16Float (~280.8 KiB).
        var halfPixels = [UInt16](repeating: 0, count: total * 4)
        var oogPoints = 0
        for i in 0..<total {
            let sOff = i * 3
            let origLin = SIMD3<Float>(
                Self.srgbToLinearScalar(src[sOff]),
                Self.srgbToLinearScalar(src[sOff + 1]),
                Self.srgbToLinearScalar(src[sOff + 2])
            )
            let proofLin = SIMD3<Float>(
                Self.srgbToLinearScalar(min(1.0, max(0.0, dst[sOff]))),
                Self.srgbToLinearScalar(min(1.0, max(0.0, dst[sOff + 1]))),
                Self.srgbToLinearScalar(min(1.0, max(0.0, dst[sOff + 2])))
            )
            let dE = Self.ciede2000(linearP3A: origLin, linearP3B: proofLin)
            // Combine perceptual round-trip ΔE00 with direct RGB excursion so slightly out-of-gamut RGB colors flag crisply.
            let combinedDE = max(dE, excursions[i] * 35.0)
            if combinedDE >= 2.3 {
                oogPoints += 1
            }
            let hOff = i * 4
            halfPixels[hOff] = TroveFloat16.toBits(proofLin.x)
            halfPixels[hOff + 1] = TroveFloat16.toBits(proofLin.y)
            halfPixels[hOff + 2] = TroveFloat16.toBits(proofLin.z)
            halfPixels[hOff + 3] = TroveFloat16.toBits(min(100.0, combinedDE))
        }

        let td = MTLTextureDescriptor()
        td.textureType = .type3D
        td.pixelFormat = .rgba16Float
        td.width = n
        td.height = n
        td.depth = n
        td.mipmapLevelCount = 1
        td.usage = [.shaderRead]
        td.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        guard let tex = device.makeTexture(descriptor: td) else { return nil }
        tex.label = "ColorSyncSoftProof33x33x33"

        let bpr = n * 4 * MemoryLayout<UInt16>.stride
        let bpi = bpr * n
        halfPixels.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake3D(0, 0, 0, n, n, n),
                mipmapLevel: 0,
                slice: 0,
                withBytes: base,
                bytesPerRow: bpr,
                bytesPerImage: bpi
            )
        }

        let dtMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        return SoftProofBakedLUT(
            profile: profile,
            intent: intent,
            blackPointCompensation: blackPointCompensation,
            simulatePaperWhite: simulatePaperWhite,
            texture3D: tex,
            outOfGamutLatticeRatio: Float(oogPoints) / Float(total),
            bakeDurationMs: dtMs
        )
    }

    private static func makeDisplayP3Profile() -> ColorSyncProfile? {
        let p3Path = "/System/Library/ColorSync/Profiles/Display P3.icc"
        if FileManager.default.fileExists(atPath: p3Path),
           let prof = ColorSyncProfileCreateWithURL(URL(fileURLWithPath: p3Path) as CFURL, nil)?.takeRetainedValue()
        {
            return prof
        }
        return ColorSyncProfileCreateWithName(kColorSyncDisplayP3Profile.takeUnretainedValue())?.takeRetainedValue()
    }

    // MARK: - CPU Exact Color Science Primitives (CIEDE2000 ΔE00 & OKLCH Display P3)

    @inline(__always)
    static func srgbToLinearScalar(_ c: Float) -> Float {
        let x = min(1.0, max(0.0, c))
        return x <= 0.04045 ? (x / 12.92) : pow((x + 0.055) / 1.055, 2.4)
    }

    @inline(__always)
    static func linearToSrgbScalar(_ c: Float) -> Float {
        let x = min(1.0, max(0.0, c))
        return x <= 0.0031308 ? (x * 12.92) : (1.055 * pow(x, 1.0 / 2.4) - 0.055)
    }

    /// Exact Display P3 linear -> CIE L*a*b* (D65).
    static func linearP3ToLab(_ linP3: SIMD3<Float>) -> SIMD3<Float> {
        let r = max(0.0, Double(linP3.x))
        let g = max(0.0, Double(linP3.y))
        let b = max(0.0, Double(linP3.z))
        let x = 0.48657095 * r + 0.26566769 * g + 0.19821729 * b
        let y = 0.22897456 * r + 0.69173852 * g + 0.07928691 * b
        let z = 0.00000000 * r + 0.04511338 * g + 1.04394437 * b

        @inline(__always)
        func f(_ t: Double) -> Double {
            t > (216.0 / 24389.0) ? cbrt(t) : ((24389.0 / 27.0) * t + 16.0) / 116.0
        }
        let fx = f(x / 0.95047)
        let fy = f(y / 1.00000)
        let fz = f(z / 1.08883)
        return SIMD3<Float>(
            Float(116.0 * fy - 16.0),
            Float(500.0 * (fx - fy)),
            Float(200.0 * (fy - fz))
        )
    }

    /// Exact Sharma (2005) CIEDE2000 ΔE00 between two linear Display P3 colors.
    static func ciede2000(linearP3A: SIMD3<Float>, linearP3B: SIMD3<Float>) -> Float {
        ciede2000(lab1: linearP3ToLab(linearP3A), lab2: linearP3ToLab(linearP3B))
    }

    static func ciede2000(lab1: SIMD3<Float>, lab2: SIMD3<Float>) -> Float {
        let L1 = Double(lab1.x), a1 = Double(lab1.y), b1 = Double(lab1.z)
        let L2 = Double(lab2.x), a2 = Double(lab2.y), b2 = Double(lab2.z)
        let deg2rad = Double.pi / 180.0
        let rad2deg = 180.0 / Double.pi
        let pow25_7 = 6_103_515_625.0

        let C1 = hypot(a1, b1)
        let C2 = hypot(a2, b2)
        let Cbar = 0.5 * (C1 + C2)
        let Cbar7 = pow(Cbar, 7.0)
        let G = 0.5 * (1.0 - sqrt(Cbar7 / (Cbar7 + pow25_7)))

        let a1p = (1.0 + G) * a1
        let a2p = (1.0 + G) * a2
        let C1p = hypot(a1p, b1)
        let C2p = hypot(a2p, b2)

        func hueDeg(_ bp: Double, _ ap: Double, _ cp: Double) -> Double {
            if cp < 1e-9 { return 0.0 }
            let h = atan2(bp, ap) * rad2deg
            return h < 0 ? h + 360.0 : h
        }
        let h1p = hueDeg(b1, a1p, C1p)
        let h2p = hueDeg(b2, a2p, C2p)

        let dLp = L2 - L1
        let dCp = C2p - C1p
        var dhp = 0.0
        if C1p * C2p > 1e-12 {
            let dh = h2p - h1p
            if abs(dh) <= 180.0 {
                dhp = dh
            } else if dh > 180.0 {
                dhp = dh - 360.0
            } else {
                dhp = dh + 360.0
            }
        }
        let dHp = 2.0 * sqrt(max(0.0, C1p * C2p)) * sin(0.5 * dhp * deg2rad)

        let Lbarp = 0.5 * (L1 + L2)
        let Cbarp = 0.5 * (C1p + C2p)
        var Hbarp = h1p + h2p
        if C1p * C2p > 1e-12 {
            if abs(h1p - h2p) <= 180.0 {
                Hbarp = 0.5 * (h1p + h2p)
            } else if (h1p + h2p) < 360.0 {
                Hbarp = 0.5 * (h1p + h2p + 360.0)
            } else {
                Hbarp = 0.5 * (h1p + h2p - 360.0)
            }
        }

        let T = 1.0
            - 0.17 * cos((Hbarp - 30.0) * deg2rad)
            + 0.24 * cos((2.0 * Hbarp) * deg2rad)
            + 0.32 * cos((3.0 * Hbarp + 6.0) * deg2rad)
            - 0.20 * cos((4.0 * Hbarp - 63.0) * deg2rad)
        let dTheta = 30.0 * exp(-pow((Hbarp - 275.0) / 25.0, 2.0))
        let Cbarp7 = pow(Cbarp, 7.0)
        let RC = 2.0 * sqrt(Cbarp7 / (Cbarp7 + pow25_7))

        let lm50 = Lbarp - 50.0
        let SL = 1.0 + (0.015 * lm50 * lm50) / sqrt(20.0 + lm50 * lm50)
        let SC = 1.0 + 0.045 * Cbarp
        let SH = 1.0 + 0.015 * Cbarp * T
        let RT = -sin(2.0 * dTheta * deg2rad) * RC

        let tL = dLp / SL
        let tC = dCp / SC
        let tH = dHp / SH
        return Float(sqrt(max(0.0, tL * tL + tC * tC + tH * tH + RT * tC * tH)))
    }

    /// Exact Ottosson Linear Display P3 -> OKLCH `(L in 0..1, C >= 0, H in 0..360 deg)`.
    static func linearP3ToOKLCH(_ linP3: SIMD3<Float>) -> SIMD3<Float> {
        let r = max(0.0, Double(linP3.x))
        let g = max(0.0, Double(linP3.y))
        let b = max(0.0, Double(linP3.z))
        let l = 0.4813954 * r + 0.4621210 * g + 0.0564836 * b
        let m = 0.2288336 * r + 0.6532425 * g + 0.1179239 * b
        let s = 0.0840202 * r + 0.3144112 * g + 0.6015686 * b

        let l_ = cbrt(max(0.0, l))
        let m_ = cbrt(max(0.0, m))
        let s_ = cbrt(max(0.0, s))

        let L = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
        let a = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
        let bLab = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_

        let C = hypot(a, bLab)
        var H = atan2(bLab, a) * (180.0 / Double.pi)
        if H < 0 { H += 360.0 }
        if C < 1e-5 { H = 0.0 }
        return SIMD3<Float>(Float(L), Float(C), Float(H))
    }

    /// Builds a complete optical probe readout for one or two sampled Linear Display P3 pixels.
    static func makeOpticalProbeReadout(
        pixelCoord: SIMD2<Int>,
        primaryLinearP3: SIMD3<Float>,
        secondaryLinearP3: SIMD3<Float>?
    ) -> StageOpticalProbeReadout {
        let w = RenderColorSpace.displayP3LumaWeights
        let yA = max(0.0, primaryLinearP3.x * w.x + primaryLinearP3.y * w.y + primaryLinearP3.z * w.z)
        let nitsA = yA * 203.0
        let evA = log2(max(yA, 1e-5) / 0.18)
        let oklchA = linearP3ToOKLCH(primaryLinearP3)
        let encA = SIMD3<Float>(
            linearToSrgbScalar(primaryLinearP3.x),
            linearToSrgbScalar(primaryLinearP3.y),
            linearToSrgbScalar(primaryLinearP3.z)
        )
        let r8 = max(0, min(255, Int((encA.x * 255.0).rounded())))
        let g8 = max(0, min(255, Int((encA.y * 255.0).rounded())))
        let b8 = max(0, min(255, Int((encA.z * 255.0).rounded())))
        let hex = String(format: "#%02X%02X%02X", r8, g8, b8)

        if let sec = secondaryLinearP3 {
            let yB = max(0.0, sec.x * w.x + sec.y * w.y + sec.z * w.z)
            let nitsB = yB * 203.0
            let evB = log2(max(yB, 1e-5) / 0.18)
            let dE = ciede2000(linearP3A: primaryLinearP3, linearP3B: sec)
            return StageOpticalProbeReadout(
                pixelCoord: pixelCoord,
                linearP3: primaryLinearP3,
                nits: nitsA,
                relativeEV: evA,
                oklch: oklchA,
                encodedP3: encA,
                hexCode: hex,
                hasSecondary: true,
                secondaryNits: nitsB,
                secondaryEV: evB,
                deltaE2000: dE,
                deltaEV: evB - evA
            )
        }
        return StageOpticalProbeReadout(
            pixelCoord: pixelCoord,
            linearP3: primaryLinearP3,
            nits: nitsA,
            relativeEV: evA,
            oklch: oklchA,
            encodedP3: encA,
            hexCode: hex,
            hasSecondary: false,
            secondaryNits: 0,
            secondaryEV: 0,
            deltaE2000: 0,
            deltaEV: 0
        )
    }

    // MARK: - Self-Test Hook for TroveVerify

    /// Verifies ColorSync 33³ float16 3D LUT baking on sRGB and Generic CMYK profiles + CIEDE2000 Sharma (2005) pair #1.
    nonisolated static func verifySoftProofBake(
        device: MTLDevice? = TroveMetalCapabilities.sharedDevice
    ) -> (ok: Bool, detail: String) {
        guard let dev = device else { return (false, "No MTLDevice available") }
        // Sharma (2005) Table 1 pair #1: Lab1=(50, 2.6772, -79.7751), Lab2=(50, 0, -82.7485) -> ΔE00 = 2.0425
        let refDE = ciede2000(
            lab1: SIMD3<Float>(50.0, 2.6772, -79.7751),
            lab2: SIMD3<Float>(50.0, 0.0, -82.7485)
        )
        guard abs(refDE - 2.0425) < 0.005 else {
            return (false, "CIEDE2000 Sharma reference mismatch: got \(refDE), expected 2.0425")
        }

        let profiles = ColorSyncSoftProofEngine.shared.availableProfiles()
        guard let srgb = profiles.first(where: { $0.path.lowercased().contains("srgb") }),
              let bakedSRGB = ColorSyncSoftProofEngine.shared.bakeSoftProofLUT(profile: srgb, device: dev)
        else {
            return (false, "Failed baking sRGB ColorSync 33^3 3D LUT")
        }
        defer { bakedSRGB.releaseGPU() }

        guard bakedSRGB.texture3D.width == 33,
              bakedSRGB.texture3D.height == 33,
              bakedSRGB.texture3D.depth == 33,
              bakedSRGB.texture3D.pixelFormat == .rgba16Float,
              bakedSRGB.outOfGamutLatticeRatio > 0.15
        else {
            return (false, "Unexpected sRGB LUT dimensions/OOG ratio: \(bakedSRGB.outOfGamutLatticeRatio)")
        }

        var cmykMsg = "no_cmyk"
        if let cmyk = profiles.first(where: { $0.colorSpace == .cmyk }),
           let bakedCMYK = ColorSyncSoftProofEngine.shared.bakeSoftProofLUT(profile: cmyk, device: dev)
        {
            defer { bakedCMYK.releaseGPU() }
            guard bakedCMYK.outOfGamutLatticeRatio > 0.20 else {
                return (false, "Unexpected CMYK OOG ratio: \(bakedCMYK.outOfGamutLatticeRatio)")
            }
            cmykMsg = String(format: "cmyk=%.1fms/oog=%.0f%%", bakedCMYK.bakeDurationMs, bakedCMYK.outOfGamutLatticeRatio * 100)
        }
        return (
            true,
            String(
                format: "dE00_ref=%.4f srgb=%.1fms/oog=%.0f%% %@ vram=%dB",
                refDE,
                bakedSRGB.bakeDurationMs,
                bakedSRGB.outOfGamutLatticeRatio * 100,
                cmykMsg,
                SoftProofBakedLUT.expectedVRAMBytes
            )
        )
    }
}
