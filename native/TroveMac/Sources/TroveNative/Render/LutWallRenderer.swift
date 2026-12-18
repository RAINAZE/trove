import CoreGraphics
import Foundation
import ImageIO
import Metal

// MARK: - 3D LUT Error & Data Model

enum LUT3DError: LocalizedError, Equatable, Sendable {
    case fileTooLarge(actualBytes: Int64, maxBytes: Int64)
    case unreadableFile
    case invalidSize(Int)
    case invalidDomain
    case truncatedData(expected: Int, actual: Int)

    var errorDescription: String? {
        switch self {
        case .fileTooLarge(let actual, let limit):
            return TroveL10n.f(
                "lut.error.file_too_large",
                fallback: "LUT 文件过大（%lld B > 上限 %lld B）",
                actual,
                limit
            )
        case .unreadableFile:
            return TroveL10n.t("lut.error.unreadable", fallback: "无法读取 LUT 文件")
        case .invalidSize(let n):
            return TroveL10n.f(
                "lut.error.invalid_size",
                fallback: "无效的 LUT 尺寸（%d，允许范围 2..65）",
                n
            )
        case .invalidDomain:
            return TroveL10n.t("lut.error.invalid_domain", fallback: "无效的 LUT DOMAIN_MIN / DOMAIN_MAX 范围")
        case .truncatedData(let expected, let actual):
            return TroveL10n.f(
                "lut.error.truncated_data",
                fallback: "LUT 数据不完整（期望 %d 项，实得 %d 项）",
                expected,
                actual
            )
        }
    }
}

enum LUTSourceKind: String, Equatable, Sendable {
    case cube3D
    case cube1D
    case autodesk3DL
    case adobeLook
}

/// Standard camera Log input color spaces for accurate 3D LUT color management.
enum LUTInputColorSpace: Int32, CaseIterable, Identifiable, Hashable, Sendable {
    case sRGB = 0
    case sonySLog3 = 1
    case canonCLog2 = 2
    case appleLog = 3
    case panasonicVLog = 4

    var id: Int32 { rawValue }

    var shortLabel: String {
        switch self {
        case .sRGB: return "Rec.709 / sRGB"
        case .sonySLog3: return "S-Log3"
        case .canonCLog2: return "C-Log2"
        case .appleLog: return "Apple Log"
        case .panasonicVLog: return "V-Log"
        }
    }

    var displayLabel: String {
        switch self {
        case .sRGB: return TroveL10n.t("lut.log.srgb", fallback: "Rec.709 / sRGB（直通）")
        case .sonySLog3: return "Sony S-Log3 / S-Gamut3.Cine"
        case .canonCLog2: return "Canon C-Log2 / Cinema Gamut"
        case .appleLog: return "Apple Log / Rec.2020"
        case .panasonicVLog: return "Panasonic V-Log / V-Gamut"
        }
    }

    /// Infers a likely camera Log input color space from a LUT's filename or TITLE metadata.
    static func detectHint(from text: String) -> LUTInputColorSpace? {
        let low = text.lowercased()
        if low.contains("slog3") || low.contains("s-log3") || low.contains("s_log3") || low.contains("sgamut3") {
            return .sonySLog3
        }
        if low.contains("clog2") || low.contains("c-log2") || low.contains("c_log2") || low.contains("canonlog2") {
            return .canonCLog2
        }
        if low.contains("applelog") || low.contains("apple_log") || low.contains("apple-log") || low.contains("apple log") {
            return .appleLog
        }
        if low.contains("vlog") || low.contains("v-log") || low.contains("v_log") || low.contains("vgamut") {
            return .panasonicVLog
        }
        return nil
    }
}

/// 3D LUT lattice interpolation algorithm (Tetrahedral default for cinema grading accuracy).
enum LUTInterpolationMode: Int32, CaseIterable, Identifiable, Hashable, Sendable {
    case tetrahedral = 0
    case trilinear = 1

    var id: Int32 { rawValue }

    var label: String {
        switch self {
        case .tetrahedral: return TroveL10n.t("lut.interp.tetrahedral", fallback: "四面体插值")
        case .trilinear: return TroveL10n.t("lut.interp.trilinear", fallback: "三线性插值")
        }
    }

    var shortLabel: String {
        switch self {
        case .tetrahedral: return "Tetra"
        case .trilinear: return "Trilin"
        }
    }
}

/// Direction for camera Log color management relative to the 3D LUT.
enum LUTLogPipelineDirection: Int32, CaseIterable, Identifiable, Hashable, Sendable {
    /// Converts an sRGB/Rec.709 reference image into the selected Camera Log space before applying a Log-input LUT.
    case encodeRefToLog = 0
    /// Decodes a Log-encoded camera reference image to Rec.709/sRGB before applying a Rec.709 creative LUT.
    case decodeLogRefToRec709 = 1

    var id: Int32 { rawValue }

    var label: String {
        switch self {
        case .encodeRefToLog:
            return TroveL10n.t("lut.log_dir.encode_ref", fallback: "底图转 Log 输入")
        case .decodeLogRefToRec709:
            return TroveL10n.t("lut.log_dir.decode_ref", fallback: "Log 底图还原 Rec.709")
        }
    }
}

struct LUT3DAsset: Equatable, Sendable {
    let title: String
    let size: Int
    let domainMin: SIMD3<Float>
    let domainMax: SIMD3<Float>
    /// Packed RGBA16Float (`4 * size^3` half-float bit patterns, R fastest -> G -> B).
    let rgbaHalfPixels: [UInt16]
    let sourceKind: LUTSourceKind
    let source1DSize: Int?

    init(
        title: String,
        size: Int,
        domainMin: SIMD3<Float>,
        domainMax: SIMD3<Float>,
        rgbaHalfPixels: [UInt16],
        sourceKind: LUTSourceKind = .cube3D,
        source1DSize: Int? = nil
    ) {
        self.title = title
        self.size = size
        self.domainMin = domainMin
        self.domainMax = domainMax
        self.rgbaHalfPixels = rgbaHalfPixels
        self.sourceKind = sourceKind
        self.source1DSize = source1DSize
    }

    var entryCount: Int { size * size * size }
    var byteSize3D: Int { entryCount * 4 * MemoryLayout<UInt16>.stride }
    var byteSize2DSlice: Int { (size * size) * size * 4 * MemoryLayout<UInt16>.stride }
}

// MARK: - Pure-Swift LUT Loader (.cube 3D & 1D, .3dl Autodesk, .look Adobe XML; <= 8 MiB Guard)

enum LUT3DLoader {
    static let maxFileBytes: Int64 = 8 * 1024 * 1024
    static let validSizeRange: ClosedRange<Int> = 2...65
    static let valid1DSizeRange: ClosedRange<Int> = 2...65536
    static let resampled1DTo3DSize: Int = 33

    static func load(fromFileURL url: URL) throws -> LUT3DAsset {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sizeNum = attrs[.size] as? NSNumber
        else {
            throw LUT3DError.unreadableFile
        }
        let fileBytes = sizeNum.int64Value
        if fileBytes <= 0 { throw LUT3DError.unreadableFile }
        if fileBytes > maxFileBytes {
            throw LUT3DError.fileTooLarge(actualBytes: fileBytes, maxBytes: maxFileBytes)
        }
        guard !ICloudPlatformService.isDataless(path: url.path) else {
            throw LUT3DError.unreadableFile
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            throw LUT3DError.unreadableFile
        }
        let ext = url.pathExtension.lowercased()
        let fallbackTitle = url.deletingPathExtension().lastPathComponent

        if ext == "look" || looksLikeXMLData(data) {
            return try parseLook(data: data, fallbackTitle: fallbackTitle)
        }

        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) else {
            throw LUT3DError.unreadableFile
        }

        if ext == "3dl" {
            return try parse3DL(string: text, fallbackTitle: fallbackTitle)
        }
        return try parse(cubeString: text, fallbackTitle: fallbackTitle)
    }

    /// Parses Adobe `.cube` text supporting both `LUT_3D_SIZE` (2..65) and `LUT_1D_SIZE` (2..65536, resampled to 33³).
    static func parse(cubeString: String, fallbackTitle: String = "3D LUT") throws -> LUT3DAsset {
        var title = fallbackTitle
        var size3D = 0
        var size1D = 0
        var hasExplicitDomainMin = false
        var hasExplicitDomainMax = false
        var domMin = SIMD3<Float>(0, 0, 0)
        var domMax = SIMD3<Float>(1, 1, 1)
        var halfs: [UInt16] = []
        var floats1D: [SIMD3<Float>] = []
        var parsedEntries = 0
        let oneHalf = TroveFloat16.toBits(1.0)

        for rawLine in cubeString.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }

            if line.hasPrefix("TITLE") {
                let rawTitle = line.dropFirst(5)
                    .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"")))
                if !rawTitle.isEmpty { title = rawTitle }
                continue
            }
            if line.hasPrefix("LUT_3D_SIZE") {
                let parts = line.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 2, let n = Int(parts[1]) else {
                    throw LUT3DError.invalidSize(0)
                }
                guard validSizeRange.contains(n) else {
                    throw LUT3DError.invalidSize(n)
                }
                size3D = n
                halfs.reserveCapacity(n * n * n * 4)
                continue
            }
            if line.hasPrefix("LUT_1D_SIZE") {
                let parts = line.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 2, let n = Int(parts[1]) else {
                    throw LUT3DError.invalidSize(0)
                }
                guard valid1DSizeRange.contains(n) else {
                    throw LUT3DError.invalidSize(n)
                }
                size1D = n
                floats1D.reserveCapacity(n)
                continue
            }
            if line.hasPrefix("LUT_1D_INPUT_RANGE") || line.hasPrefix("LUT_3D_INPUT_RANGE") {
                let p = line.split(whereSeparator: \.isWhitespace)
                if p.count >= 3, let lo = Float(p[1]), let hi = Float(p[2]), lo.isFinite, hi.isFinite {
                    if !hasExplicitDomainMin { domMin = SIMD3<Float>(lo, lo, lo) }
                    if !hasExplicitDomainMax { domMax = SIMD3<Float>(hi, hi, hi) }
                }
                continue
            }
            if line.hasPrefix("DOMAIN_MIN") {
                let p = line.split(whereSeparator: \.isWhitespace)
                if p.count >= 4, let r = Float(p[1]), let g = Float(p[2]), let b = Float(p[3]),
                   r.isFinite, g.isFinite, b.isFinite
                {
                    domMin = SIMD3<Float>(r, g, b)
                    hasExplicitDomainMin = true
                } else {
                    throw LUT3DError.invalidDomain
                }
                continue
            }
            if line.hasPrefix("DOMAIN_MAX") {
                let p = line.split(whereSeparator: \.isWhitespace)
                if p.count >= 4, let r = Float(p[1]), let g = Float(p[2]), let b = Float(p[3]),
                   r.isFinite, g.isFinite, b.isFinite
                {
                    domMax = SIMD3<Float>(r, g, b)
                    hasExplicitDomainMax = true
                } else {
                    throw LUT3DError.invalidDomain
                }
                continue
            }

            let comps = line.split(whereSeparator: \.isWhitespace)
            if comps.count >= 3,
               let r = Float(comps[0]), let g = Float(comps[1]), let b = Float(comps[2]),
               r.isFinite, g.isFinite, b.isFinite
            {
                let cr = max(-1.0, min(8.0, r))
                let cg = max(-1.0, min(8.0, g))
                let cb = max(-1.0, min(8.0, b))
                if size3D > 0 {
                    halfs.append(TroveFloat16.toBits(cr))
                    halfs.append(TroveFloat16.toBits(cg))
                    halfs.append(TroveFloat16.toBits(cb))
                    halfs.append(oneHalf)
                } else if size1D > 0 {
                    floats1D.append(SIMD3<Float>(cr, cg, cb))
                } else {
                    // Header might appear later or be absent; keep entries for fallback handling
                    halfs.append(TroveFloat16.toBits(cr))
                    halfs.append(TroveFloat16.toBits(cg))
                    halfs.append(TroveFloat16.toBits(cb))
                    halfs.append(oneHalf)
                    floats1D.append(SIMD3<Float>(cr, cg, cb))
                }
                parsedEntries += 1
            }
        }

        guard domMax.x > domMin.x && domMax.y > domMin.y && domMax.z > domMin.z else {
            throw LUT3DError.invalidDomain
        }

        // Branch 1: 3D .cube
        if size3D > 0 {
            guard validSizeRange.contains(size3D) else {
                throw LUT3DError.invalidSize(size3D)
            }
            let expected = size3D * size3D * size3D
            let actual3DEntries = halfs.count / 4
            guard actual3DEntries >= expected, halfs.count >= expected * 4 else {
                throw LUT3DError.truncatedData(expected: expected, actual: actual3DEntries)
            }
            if halfs.count > expected * 4 {
                halfs.removeSubrange((expected * 4)..<halfs.count)
            }
            return LUT3DAsset(
                title: title,
                size: size3D,
                domainMin: domMin,
                domainMax: domMax,
                rgbaHalfPixels: halfs,
                sourceKind: .cube3D,
                source1DSize: nil
            )
        }

        // Branch 2: 1D .cube -> resampled cleanly into 33³ 3D LUT (independent R, G, B curves)
        if size1D > 0 {
            guard valid1DSizeRange.contains(size1D) else {
                throw LUT3DError.invalidSize(size1D)
            }
            guard floats1D.count >= size1D else {
                throw LUT3DError.truncatedData(expected: size1D, actual: floats1D.count)
            }
            let table1D = Array(floats1D.prefix(size1D))
            let outN = resampled1DTo3DSize
            var cubeHalfs: [UInt16] = []
            cubeHalfs.reserveCapacity(outN * outN * outN * 4)

            @inline(__always)
            func sampleChannel(_ u: Float, extract: (SIMD3<Float>) -> Float) -> Float {
                let pos = max(0.0, min(1.0, u)) * Float(size1D - 1)
                let i0 = Int(floor(pos))
                let i1 = min(size1D - 1, i0 + 1)
                let t = pos - Float(i0)
                return extract(table1D[i0]) * (1.0 - t) + extract(table1D[i1]) * t
            }

            let denom = Float(outN - 1)
            for b in 0..<outN {
                let outB = TroveFloat16.toBits(sampleChannel(Float(b) / denom, extract: \.z))
                for g in 0..<outN {
                    let outG = TroveFloat16.toBits(sampleChannel(Float(g) / denom, extract: \.y))
                    for r in 0..<outN {
                        let outR = TroveFloat16.toBits(sampleChannel(Float(r) / denom, extract: \.x))
                        cubeHalfs.append(outR)
                        cubeHalfs.append(outG)
                        cubeHalfs.append(outB)
                        cubeHalfs.append(oneHalf)
                    }
                }
            }

            return LUT3DAsset(
                title: title,
                size: outN,
                domainMin: domMin,
                domainMax: domMax,
                rgbaHalfPixels: cubeHalfs,
                sourceKind: .cube1D,
                source1DSize: size1D
            )
        }

        throw LUT3DError.invalidSize(0)
    }

    /// Parses Autodesk Lustre / Flame / Assimilate `.3dl` files (B-fastest integer or float 3D LUTs
    /// with optional `#` comments, `Mesh <inBits> <outBits>` header, and optional 1D shaper header row).
    static func parse3DL(string: String, fallbackTitle: String = "3D LUT") throws -> LUT3DAsset {
        var meshSizeHint: Int? = nil
        var meshOutBitsHint: Int? = nil
        var shaperSizeHint: Int? = nil
        var triplets: [SIMD3<Float>] = []
        triplets.reserveCapacity(33 * 33 * 33)
        var maxVal: Float = 0.0

        for rawLine in string.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            // Strip inline `#` comments if present
            let cleanLine: String
            if let hashIdx = trimmed.firstIndex(of: "#") {
                cleanLine = trimmed[..<hashIdx].trimmingCharacters(in: .whitespaces)
            } else {
                cleanLine = trimmed
            }
            if cleanLine.isEmpty { continue }

            let tokens = cleanLine.split(whereSeparator: \.isWhitespace)
            guard !tokens.isEmpty else { continue }

            let firstLow = tokens[0].lowercased()
            if firstLow == "mesh" && tokens.count >= 3,
               let inBits = Int(tokens[1]), let outBits = Int(tokens[2]),
               inBits >= 1, inBits <= 6, outBits >= 8, outBits <= 16
            {
                let inferredN = (1 << inBits) + 1
                if validSizeRange.contains(inferredN) {
                    meshSizeHint = inferredN
                }
                meshOutBitsHint = outBits
                continue
            }

            // Try parsing every token as a finite number
            var nums: [Float] = []
            nums.reserveCapacity(tokens.count)
            var allNumeric = true
            for tok in tokens {
                if let v = Float(tok), v.isFinite {
                    nums.append(v)
                } else {
                    allNumeric = false
                    break
                }
            }
            if !allNumeric {
                // Skip keywords such as `3DMESH`, `LUT8`, `LUT16`, etc.
                continue
            }

            // Optional 1D input shaper header row (e.g., 17 or 33 or 65 values on one line before triplets)
            if nums.count >= 4 {
                if triplets.isEmpty && shaperSizeHint == nil && validSizeRange.contains(nums.count) {
                    shaperSizeHint = nums.count
                }
                continue
            }

            if nums.count == 3 {
                let r = nums[0]
                let g = nums[1]
                let b = nums[2]
                maxVal = max(maxVal, max(r, max(g, b)))
                triplets.append(SIMD3<Float>(r, g, b))
            }
        }

        guard !triplets.isEmpty else {
            throw LUT3DError.invalidSize(0)
        }

        // Determine cube size N from triplet count (preferring exact cube root, with mesh/shaper hints for truncation errors)
        let cbrtN = Int(round(cbrt(Double(triplets.count))))
        let size: Int
        if validSizeRange.contains(cbrtN) && cbrtN * cbrtN * cbrtN == triplets.count {
            size = cbrtN
        } else if let hinted = meshSizeHint ?? shaperSizeHint, validSizeRange.contains(hinted) {
            let expected = hinted * hinted * hinted
            if triplets.count < expected {
                throw LUT3DError.truncatedData(expected: expected, actual: triplets.count)
            }
            size = hinted
        } else {
            throw LUT3DError.invalidSize(cbrtN)
        }

        // Infer normalization denominator (10-bit 1023, 12-bit 4095, 16-bit 65535, or normalized floats)
        let scale: Float
        if let outBits = meshOutBitsHint {
            let hintScale = Float((1 << outBits) - 1)
            scale = (maxVal <= hintScale + 0.5) ? hintScale : inferBitDepthScale(maxVal: maxVal)
        } else {
            scale = inferBitDepthScale(maxVal: maxVal)
        }
        let invScale: Float = (scale > 0.0) ? (1.0 / scale) : 1.0

        // Transpose Autodesk `.3dl` B-fastest `(r * N + g) * N + b` -> Metal R-fastest `(b * N + g) * N + r`
        let total = size * size * size
        var halfs = [UInt16](repeating: 0, count: total * 4)
        let oneHalf = TroveFloat16.toBits(1.0)

        for r in 0..<size {
            for g in 0..<size {
                for b in 0..<size {
                    let srcIdx = (r * size + g) * size + b
                    let v = triplets[srcIdx]
                    let dstOff = ((b * size + g) * size + r) * 4
                    halfs[dstOff + 0] = TroveFloat16.toBits(max(-1.0, min(8.0, v.x * invScale)))
                    halfs[dstOff + 1] = TroveFloat16.toBits(max(-1.0, min(8.0, v.y * invScale)))
                    halfs[dstOff + 2] = TroveFloat16.toBits(max(-1.0, min(8.0, v.z * invScale)))
                    halfs[dstOff + 3] = oneHalf
                }
            }
        }

        return LUT3DAsset(
            title: fallbackTitle,
            size: size,
            domainMin: .zero,
            domainMax: SIMD3<Float>(1, 1, 1),
            rgbaHalfPixels: halfs,
            sourceKind: .autodesk3DL,
            source1DSize: nil
        )
    }

    /// Parses Adobe SpeedGrade / Lumetri `.look` XML files via `XMLParser` (hex IEEE-754 float tables or float triplets).
    static func parseLook(data: Data, fallbackTitle: String = "3D LUT") throws -> LUT3DAsset {
        let delegate = LookXMLParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        guard parser.parse(), !delegate.abortedForUnsafeEntity else {
            throw LUT3DError.unreadableFile
        }

        let title = delegate.parsedTitle.isEmpty ? fallbackTitle : delegate.parsedTitle
        let size = delegate.lutSize
        guard validSizeRange.contains(size) else {
            throw LUT3DError.invalidSize(size)
        }

        let domMin = delegate.domainMin
        let domMax = delegate.domainMax
        guard domMax.x > domMin.x && domMax.y > domMin.y && domMax.z > domMin.z else {
            throw LUT3DError.invalidDomain
        }

        let expected = size * size * size
        let rawPayload = delegate.lutDataText
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))
        guard !rawPayload.isEmpty else {
            throw LUT3DError.truncatedData(expected: expected, actual: 0)
        }

        let oneHalf = TroveFloat16.toBits(1.0)
        var halfs: [UInt16] = []
        halfs.reserveCapacity(expected * 4)

        // Distinguish ASCII decimal float triplets vs Iridas/SpeedGrade hex-encoded IEEE-754 floats
        let looksLikeDecimalFloats = rawPayload.contains(".")
        if looksLikeDecimalFloats {
            let tokens = rawPayload.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "\"" })
            var parsedEntries = 0
            var idx = 0
            while idx + 2 < tokens.count && parsedEntries < expected {
                if let r = Float(tokens[idx]), let g = Float(tokens[idx + 1]), let b = Float(tokens[idx + 2]),
                   r.isFinite, g.isFinite, b.isFinite
                {
                    halfs.append(TroveFloat16.toBits(max(-1.0, min(8.0, r))))
                    halfs.append(TroveFloat16.toBits(max(-1.0, min(8.0, g))))
                    halfs.append(TroveFloat16.toBits(max(-1.0, min(8.0, b))))
                    halfs.append(oneHalf)
                    parsedEntries += 1
                    idx += 3
                } else {
                    idx += 1
                }
            }
            guard parsedEntries >= expected else {
                throw LUT3DError.truncatedData(expected: expected, actual: parsedEntries)
            }
        } else {
            // Decode hex bytes (ignoring quotes/whitespace)
            let bytes = decodeHexBytes(from: rawPayload)
            let floatsCount = bytes.count / 4
            let strideFloats: Int
            if floatsCount >= expected * 4 && floatsCount % 4 == 0 && (floatsCount / 4) == expected {
                strideFloats = 4
            } else {
                strideFloats = 3
            }
            let actualEntries = floatsCount / strideFloats
            guard actualEntries >= expected else {
                throw LUT3DError.truncatedData(expected: expected, actual: actualEntries)
            }

            // Detect endianness: Iridas/SpeedGrade `.look` spec is little-endian IEEE-754 float32;
            // auto-fallback to big-endian only if LE produces non-finite/out-of-range values at white corner while BE is sane.
            let useBigEndian = shouldUseBigEndianFloats(bytes: bytes, entryCount: expected, strideFloats: strideFloats)

            for i in 0..<expected {
                let base = i * strideFloats * 4
                let r = readFloat32(bytes, offset: base, bigEndian: useBigEndian)
                let g = readFloat32(bytes, offset: base + 4, bigEndian: useBigEndian)
                let b = readFloat32(bytes, offset: base + 8, bigEndian: useBigEndian)
                let cr = r.isFinite ? max(-1.0, min(8.0, r)) : 0.0
                let cg = g.isFinite ? max(-1.0, min(8.0, g)) : 0.0
                let cb = b.isFinite ? max(-1.0, min(8.0, b)) : 0.0
                halfs.append(TroveFloat16.toBits(cr))
                halfs.append(TroveFloat16.toBits(cg))
                halfs.append(TroveFloat16.toBits(cb))
                halfs.append(oneHalf)
            }
        }

        return LUT3DAsset(
            title: title,
            size: size,
            domainMin: domMin,
            domainMax: domMax,
            rgbaHalfPixels: halfs,
            sourceKind: .adobeLook,
            source1DSize: nil
        )
    }

    /// Exports an Adobe `.cube` 3D LUT with the given `intensity` (`0...1`) baked against the identity cube.
    static func exportBakedCubeString(from asset: LUT3DAsset, intensity: Float) -> String {
        let n = asset.size
        let t = max(0.0, min(1.0, intensity))
        let denom = Float(max(1, n - 1))
        let safeTitle = asset.title
            .replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "\n", with: " ")
        let pct = Int((t * 100.0).rounded())

        var lines: [String] = []
        lines.reserveCapacity(n * n * n + 8)
        lines.append("# Exported by Trove (Baked Intensity: \(pct)%)")
        lines.append("TITLE \"\(safeTitle) (\(pct)%)\"")
        lines.append("LUT_3D_SIZE \(n)")
        lines.append(String(format: "DOMAIN_MIN %.6f %.6f %.6f", asset.domainMin.x, asset.domainMin.y, asset.domainMin.z))
        lines.append(String(format: "DOMAIN_MAX %.6f %.6f %.6f", asset.domainMax.x, asset.domainMax.y, asset.domainMax.z))
        lines.append("")

        let pixels = asset.rgbaHalfPixels
        guard validSizeRange.contains(n), pixels.count >= n * n * n * 4 else {
            return lines.joined(separator: "\n") + "\n"
        }
        for b in 0..<n {
            let idB = Float(b) / denom
            for g in 0..<n {
                let idG = Float(g) / denom
                for r in 0..<n {
                    let idR = Float(r) / denom
                    let off = ((b * n + g) * n + r) * 4
                    let lutR = TroveFloat16.fromBits(pixels[off + 0])
                    let lutG = TroveFloat16.fromBits(pixels[off + 1])
                    let lutB = TroveFloat16.fromBits(pixels[off + 2])
                    let outR = idR + (lutR - idR) * t
                    let outG = idG + (lutG - idG) * t
                    let outB = idB + (lutB - idB) * t
                    lines.append(String(format: "%.6f %.6f %.6f", outR, outG, outB))
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func looksLikeXMLData(_ data: Data) -> Bool {
        let prefixBytes = data.prefix(64)
        guard let prefix = String(data: prefixBytes, encoding: .utf8) ?? String(data: prefixBytes, encoding: .ascii) else {
            return false
        }
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix("<?xml") || trimmed.hasPrefix("<look")
    }

    private static func inferBitDepthScale(maxVal: Float) -> Float {
        if maxVal <= 1.05 { return 1.0 }
        if maxVal <= 255.5 { return 255.0 }
        if maxVal <= 1023.5 { return 1023.0 }
        if maxVal <= 4095.5 { return 4095.0 }
        if maxVal <= 16383.5 { return 16383.0 }
        if maxVal <= 65535.5 { return 65535.0 }
        return maxVal
    }

    private static func decodeHexBytes(from text: String) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count / 2)
        var highNibble: UInt8? = nil
        for byte in text.utf8 {
            let nibble: UInt8
            switch byte {
            case 48...57: nibble = byte - 48           // '0'...'9'
            case 65...70: nibble = byte - 55           // 'A'...'F'
            case 97...102: nibble = byte - 87          // 'a'...'f'
            default: continue
            }
            if let hi = highNibble {
                bytes.append((hi << 4) | nibble)
                highNibble = nil
            } else {
                highNibble = nibble
            }
        }
        return bytes
    }

    @inline(__always)
    private static func readFloat32(_ bytes: [UInt8], offset: Int, bigEndian: Bool) -> Float {
        let b0 = UInt32(bytes[offset])
        let b1 = UInt32(bytes[offset + 1])
        let b2 = UInt32(bytes[offset + 2])
        let b3 = UInt32(bytes[offset + 3])
        let bits: UInt32 = bigEndian
            ? ((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
            : (b0 | (b1 << 8) | (b2 << 16) | (b3 << 24))
        return Float(bitPattern: bits)
    }

    private static func shouldUseBigEndianFloats(bytes: [UInt8], entryCount: Int, strideFloats: Int) -> Bool {
        guard entryCount > 0 else { return false }
        let lastBase = (entryCount - 1) * strideFloats * 4
        guard lastBase + 12 <= bytes.count else { return false }
        let leR = readFloat32(bytes, offset: lastBase, bigEndian: false)
        let leG = readFloat32(bytes, offset: lastBase + 4, bigEndian: false)
        let leB = readFloat32(bytes, offset: lastBase + 8, bigEndian: false)
        let leSane = leR.isFinite && leG.isFinite && leB.isFinite
            && leR >= -2.0 && leR <= 16.0
            && leG >= -2.0 && leG <= 16.0
            && leB >= -2.0 && leB <= 16.0
            && (abs(leR) > 1e-4 || abs(leG) > 1e-4 || abs(leB) > 1e-4)
        if leSane { return false }

        let beR = readFloat32(bytes, offset: lastBase, bigEndian: true)
        let beG = readFloat32(bytes, offset: lastBase + 4, bigEndian: true)
        let beB = readFloat32(bytes, offset: lastBase + 8, bigEndian: true)
        let beSane = beR.isFinite && beG.isFinite && beB.isFinite
            && beR >= -2.0 && beR <= 16.0
            && beG >= -2.0 && beG <= 16.0
            && beB >= -2.0 && beB <= 16.0
            && (abs(beR) > 1e-4 || abs(beG) > 1e-4 || abs(beB) > 1e-4)
        return beSane
    }

    private final class LookXMLParserDelegate: NSObject, XMLParserDelegate {
        var parsedTitle: String = ""
        var lutSize: Int = 0
        var lutDataText: String = ""
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)

        private var elementStack: [String] = []
        private var currentBuffer: String = ""
        private var insideLUT: Bool = false

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let low = elementName.lowercased()
            elementStack.append(low)
            currentBuffer = ""
            if low == "lut" || low == "lut3d" {
                insideLUT = true
                if let szAttr = attributeDict["size"], let parsed = Int(szAttr.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"")))) {
                    lutSize = parsed
                }
            }
        }

        var abortedForUnsafeEntity: Bool = false

        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
            abortedForUnsafeEntity = true
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
            abortedForUnsafeEntity = true
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if currentBuffer.utf8.count + string.utf8.count > LUT3DLoader.maxFileBytes {
                abortedForUnsafeEntity = true
                parser.abortParsing()
                return
            }
            currentBuffer.append(string)
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let low = elementName.lowercased()
            let trimmed = currentBuffer
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))

            if (low == "title" || low == "name") && parsedTitle.isEmpty && !trimmed.isEmpty {
                parsedTitle = trimmed
            } else if insideLUT && low == "size" {
                if let n = Int(trimmed) {
                    lutSize = n
                }
            } else if insideLUT && low == "data" {
                if !trimmed.isEmpty {
                    lutDataText = trimmed
                }
            } else if insideLUT && low == "inputrange" {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2, let lo = Float(parts[0]), let hi = Float(parts[1]), lo.isFinite, hi.isFinite {
                    domainMin = SIMD3<Float>(lo, lo, lo)
                    domainMax = SIMD3<Float>(hi, hi, hi)
                }
            }

            if low == "lut" || low == "lut3d" {
                insideLUT = false
            }
            if !elementStack.isEmpty {
                elementStack.removeLast()
            }
            currentBuffer = ""
        }
    }

    static func makeIdentity(size n: Int = 2) -> LUT3DAsset {
        let clamped = max(2, min(65, n))
        var halfs: [UInt16] = []
        halfs.reserveCapacity(clamped * clamped * clamped * 4)
        let oneHalf = TroveFloat16.toBits(1.0)
        let denom = Float(clamped - 1)
        for b in 0..<clamped {
            for g in 0..<clamped {
                for r in 0..<clamped {
                    halfs.append(TroveFloat16.toBits(Float(r) / denom))
                    halfs.append(TroveFloat16.toBits(Float(g) / denom))
                    halfs.append(TroveFloat16.toBits(Float(b) / denom))
                    halfs.append(oneHalf)
                }
            }
        }
        return LUT3DAsset(
            title: "Identity",
            size: clamped,
            domainMin: .zero,
            domainMax: SIMD3<Float>(1, 1, 1),
            rgbaHalfPixels: halfs
        )
    }

    static func makeBuiltInRec709() -> LUT3DAsset {
        let n = 17
        var halfs: [UInt16] = []
        halfs.reserveCapacity(n * n * n * 4)
        let oneHalf = TroveFloat16.toBits(1.0)
        let denom = Float(n - 1)
        func curve(_ x: Float) -> Float {
            let s = max(0, min(1, (x - 0.07) / 0.86))
            let smooth = s * s * (3.0 - 2.0 * s)
            return max(0, min(1, 0.25 * s + 0.75 * smooth))
        }
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    var rv = curve(Float(r) / denom)
                    var gv = curve(Float(g) / denom)
                    var bv = curve(Float(b) / denom)
                    let luma = 0.2126 * rv + 0.7152 * gv + 0.0722 * bv
                    rv = max(0, min(1, luma + (rv - luma) * 1.16))
                    gv = max(0, min(1, luma + (gv - luma) * 1.16))
                    bv = max(0, min(1, luma + (bv - luma) * 1.16))
                    halfs.append(TroveFloat16.toBits(rv))
                    halfs.append(TroveFloat16.toBits(gv))
                    halfs.append(TroveFloat16.toBits(bv))
                    halfs.append(oneHalf)
                }
            }
        }
        return LUT3DAsset(
            title: "Built-in Log → Rec.709",
            size: n,
            domainMin: .zero,
            domainMax: SIMD3<Float>(1, 1, 1),
            rgbaHalfPixels: halfs
        )
    }

    /// Creates a hardware trilinear-filterable `MTLTexture(.type3D)` (`rgba16Float`).
    static func makeTexture3D(from asset: LUT3DAsset, device: MTLDevice) -> MTLTexture? {
        let n = asset.size
        guard validSizeRange.contains(n), asset.rgbaHalfPixels.count >= n * n * n * 4 else { return nil }
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = n
        desc.height = n
        desc.depth = n
        desc.mipmapLevelCount = 1
        desc.usage = [.shaderRead]
        desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        let bytesPerRow = n * 4 * MemoryLayout<UInt16>.stride
        let bytesPerImage = bytesPerRow * n
        asset.rgbaHalfPixels.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count >= bytesPerImage * n else { return }
            tex.replace(
                region: MTLRegionMake3D(0, 0, 0, n, n, n),
                mipmapLevel: 0,
                slice: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerImage
            )
        }
        return tex
    }

    /// Creates a 2D horizontal slice-strip LUT (`width = N*N`, `height = N`, `.rgba16Float`)
    /// when explicitly requested via `include2DSlice: true`.
    static func makeTexture2DSliceStrip(from asset: LUT3DAsset, device: MTLDevice) -> MTLTexture? {
        let n = asset.size
        guard validSizeRange.contains(n), asset.rgbaHalfPixels.count >= n * n * n * 4 else { return nil }
        let stripW = n * n
        let stripH = n
        var strip = [UInt16](repeating: 0, count: stripW * stripH * 4)

        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let srcOff = ((b * n + g) * n + r) * 4
                    let dstX = b * n + r
                    let dstOff = (g * stripW + dstX) * 4
                    strip[dstOff + 0] = asset.rgbaHalfPixels[srcOff + 0]
                    strip[dstOff + 1] = asset.rgbaHalfPixels[srcOff + 1]
                    strip[dstOff + 2] = asset.rgbaHalfPixels[srcOff + 2]
                    strip[dstOff + 3] = asset.rgbaHalfPixels[srcOff + 3]
                }
            }
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: stripW,
            height: stripH,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        let bytesPerRow = stripW * 4 * MemoryLayout<UInt16>.stride
        strip.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake2D(0, 0, stripW, stripH),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow
            )
        }
        return tex
    }
}

// MARK: - Shared LUT Wall & Stage Metal Texture Manager (Bounded LRU + releaseAll() -> 0 B)

final class LutWallRenderer: @unchecked Sendable {
    static let defaultMaxEntries: Int = 96
    static let defaultMaxMemoryBytes: Int = 32 * 1024 * 1024 // 32 MiB VRAM hard ceiling

    struct CachedLUTEntry {
        let asset: LUT3DAsset
        let texture3D: MTLTexture
        let texture2DSlice: MTLTexture?
        let byteCost: Int
    }

    let device: MTLDevice
    let maxEntries: Int
    let maxMemoryBytes: Int

    private let lock = NSLock()
    private let lutCache: BoundedLRUCache<String, CachedLUTEntry>

    private var referenceTex: MTLTexture? = nil
    private var referenceTexBytes: Int = 0
    private var referenceSourcePath: String? = nil
    private var referenceGeneration: UInt64 = 0
    private var refLoadGeneration: UInt64 = 0
    private var memoryPressureSource: DispatchSourceMemoryPressure? = nil

    // Bounded offscreen graded tile cache for `.lutFilterWall` (<= 64 tiles @ 320x210 ~= 17 MiB max; cleared on releaseAll())
    private struct TileKey: Hashable {
        let lutPath: String
        let refKey: String
        let intensityPct: Int
        let inputSpaceRaw: Int32
        let interpolationRaw: Int32
        let logDirectionRaw: Int32
    }
    private let tileCache = BoundedLRUCache<TileKey, MTLTexture>(maxCount: 64)
    private var latestTileByPath: [String: MTLTexture] = [:]
    private var tileInFlight: Set<TileKey> = []
    private var activeInputColorSpace: LUTInputColorSpace = .sRGB
    private var activeInterpolationMode: LUTInterpolationMode = .tetrahedral
    private var activeLogDirection: LUTLogPipelineDirection = .encodeRefToLog
    private var offscreenQueue: MTLCommandQueue? = nil
    private var offscreenPipelineP3: MTLRenderPipelineState? = nil
    private var offscreenPipelineSRGBExport: MTLRenderPipelineState? = nil
    private var offscreenSampler: MTLSamplerState? = nil
    private let tileRenderQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.trove.lut.wall.tiles"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 3
        return q
    }()
    private let refDecodeQueue = DispatchQueue(label: "com.trove.lut.ref.decode", qos: .userInitiated)

    init(
        device: MTLDevice,
        maxEntries: Int = defaultMaxEntries,
        maxMemoryBytes: Int = defaultMaxMemoryBytes
    ) {
        self.device = device
        let capEntries = max(4, min(256, maxEntries))
        let capBytes = max(2 * 1024 * 1024, min(64 * 1024 * 1024, maxMemoryBytes))
        self.maxEntries = capEntries
        self.maxMemoryBytes = capBytes
        self.lutCache = BoundedLRUCache<String, CachedLUTEntry>(maxCount: capEntries, maxBytes: capBytes)

        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        src.setEventHandler { [weak self, weak src] in
            guard let self, let src else { return }
            let ev = src.data
            if ev.contains(.critical) {
                self.releaseAll()
            } else if ev.contains(.warning) {
                self.trimToHalfBudget()
            }
        }
        src.resume()
        self.memoryPressureSource = src
    }

    deinit {
        memoryPressureSource?.cancel()
        releaseAll()
    }

    var cachedEntryCount: Int {
        lock.withLock { lutCache.count }
    }

    var currentGpuBytes: Int {
        lock.withLock { lutCache.totalBytes + referenceTexBytes + tileCache.totalBytes }
    }

    var currentReferencePath: String? {
        lock.withLock { referenceSourcePath }
    }

    /// Loads (or returns cached) 3D LUT texture (and optional 2D-slice strip when `include2DSlice == true`)
    /// for `.cube` (3D/1D), `.3dl`, or `.look` files. Defaults `include2DSlice` to `false` to save VRAM.
    func loadLUT(atPath path: String, include2DSlice: Bool = false) throws -> CachedLUTEntry {
        if let existing = lookupEntry(key: path) {
            if !include2DSlice || existing.texture2DSlice != nil {
                return existing
            }
        }
        let asset = try LUT3DLoader.load(fromFileURL: URL(fileURLWithPath: path))
        return try storeAsset(asset, forKey: path, include2DSlice: include2DSlice)
    }

    /// Stores a parsed or synthetic `LUT3DAsset` into the bounded GPU LRU cache.
    @discardableResult
    func storeAsset(_ asset: LUT3DAsset, forKey key: String, include2DSlice: Bool = false) throws -> CachedLUTEntry {
        guard let tex3D = LUT3DLoader.makeTexture3D(from: asset, device: device) else {
            throw LUT3DError.unreadableFile
        }
        let tex2D = include2DSlice ? LUT3DLoader.makeTexture2DSliceStrip(from: asset, device: device) : nil
        let cost = asset.byteSize3D + (tex2D != nil ? asset.byteSize2DSlice : 0)
        let entry = CachedLUTEntry(asset: asset, texture3D: tex3D, texture2DSlice: tex2D, byteCost: cost)

        lock.withLock {
            _ = lutCache.set(key, value: entry, cost: cost)
        }
        return entry
    }

    /// Returns the shared test reference image `MTLTexture` (lazily creates built-in studio color chart if unset).
    func sharedReferenceTexture() -> MTLTexture? {
        if let existing = lock.withLock({ referenceTex }) {
            return existing
        }
        guard let builtIn = Self.makeStudioColorChartTexture(device: device, width: 640, height: 420) else {
            return nil
        }
        let cost = builtIn.width * builtIn.height * 4
        return lock.withLock {
            if let raced = referenceTex {
                return raced
            }
            referenceTex = builtIn
            referenceTexBytes = cost
            referenceSourcePath = nil
            return builtIn
        }
    }

    /// Synchronously replaces the shared reference test image with a user-selected local image file (capped at 1280px)
    /// and purges stale cached wall tiles so previous reference frames never flash.
    @discardableResult
    func setReferenceImage(atPath path: String?) -> MTLTexture? {
        guard let path, !path.isEmpty else {
            resetReferenceToBuiltIn()
            return sharedReferenceTexture()
        }
        guard let tex = Self.loadImageTexture(atPath: path, maxPixelSize: 1280, device: device) else {
            return sharedReferenceTexture()
        }
        let cost = tex.width * tex.height * 4
        tileRenderQueue.cancelAllOperations()
        lock.withLock {
            refLoadGeneration &+= 1
            referenceGeneration &+= 1
            clearTileCacheLocked()
            referenceTex = tex
            referenceTexBytes = cost
            referenceSourcePath = path
        }
        return tex
    }

    /// Decodes a new reference image off `@MainActor`, clears stale graded wall tiles, and invokes `completion` once resident.
    func setReferenceImageAsync(atPath path: String?, completion: (@Sendable (MTLTexture?) -> Void)? = nil) {
        guard let path, !path.isEmpty else {
            resetReferenceToBuiltIn()
            let builtIn = sharedReferenceTexture()
            completion?(builtIn)
            return
        }

        let targetGen: UInt64 = lock.withLock {
            refLoadGeneration &+= 1
            referenceGeneration &+= 1
            clearTileCacheLocked()
            return refLoadGeneration
        }
        tileRenderQueue.cancelAllOperations()

        let dev = device
        refDecodeQueue.async { [weak self] in
            let decoded = Self.loadImageTexture(atPath: path, maxPixelSize: 1280, device: dev)
            guard let self else {
                return
            }
            let applied: MTLTexture? = self.lock.withLock {
                guard targetGen == self.refLoadGeneration else {
                    return nil
                }
                guard let tex = decoded else {
                    return self.referenceTex
                }
                self.referenceGeneration &+= 1
                self.clearTileCacheLocked()
                self.referenceTex = tex
                self.referenceTexBytes = tex.width * tex.height * 4
                self.referenceSourcePath = path
                return tex
            }
            if let applied {
                completion?(applied)
            } else {
                let fallback = self.sharedReferenceTexture()
                completion?(fallback)
            }
        }
    }

    func resetReferenceToBuiltIn() {
        tileRenderQueue.cancelAllOperations()
        lock.withLock {
            refLoadGeneration &+= 1
            referenceGeneration &+= 1
            clearTileCacheLocked()
            referenceTex = nil
            referenceTexBytes = 0
            referenceSourcePath = nil
        }
    }

    /// Immediately drops all cached LUT textures, graded wall tiles, and reference texture, resetting GPU memory to `0 B`.
    func releaseAll() {
        tileRenderQueue.cancelAllOperations()
        lock.withLock {
            refLoadGeneration &+= 1
            referenceGeneration &+= 1
            lutCache.removeAll(keepingCapacity: false)

            clearTileCacheLocked()

            referenceTex = nil
            referenceTexBytes = 0
            referenceSourcePath = nil
        }
    }

    // MARK: - Color Management Controls & Shared Tetrahedral + Camera Log MSL

    var inputColorSpace: LUTInputColorSpace {
        lock.withLock { activeInputColorSpace }
    }

    var interpolationMode: LUTInterpolationMode {
        lock.withLock { activeInterpolationMode }
    }

    var logPipelineDirection: LUTLogPipelineDirection {
        lock.withLock { activeLogDirection }
    }

    func setColorManagement(
        inputSpace: LUTInputColorSpace,
        interpolation: LUTInterpolationMode = .tetrahedral,
        logDirection: LUTLogPipelineDirection = .encodeRefToLog
    ) {
        let changed: Bool = lock.withLock {
            let diff = (activeInputColorSpace != inputSpace)
                || (activeInterpolationMode != interpolation)
                || (activeLogDirection != logDirection)
            if diff {
                activeInputColorSpace = inputSpace
                activeInterpolationMode = interpolation
                activeLogDirection = logDirection
                referenceGeneration &+= 1
                clearTileCacheLocked()
            }
            return diff
        }
        if changed {
            tileRenderQueue.cancelAllOperations()
        }
    }

    /// Reusable Metal Shading Language library implementing:
    /// 1. Exact 6-tetrahedron 3D LUT interpolation (`sampleLUT3DTetrahedral`) + trilinear fallback
    /// 2. Whitepaper-accurate Camera Log OETF/EOTF & wide-gamut matrices for Sony S-Log3, Canon C-Log2, Apple Log, Panasonic V-Log
    static let tetrahedralAndLogMSL: String = """
    // D65 Linear sRGB / Rec.709 -> Wide Camera Gamut 3x3 Matrices (column-major)
    constant float3x3 kRec709ToSGamut3Cine = float3x3(
        float3(0.5990839, 0.0956108, 0.0247228),
        float3(0.2489255, 0.7773680, 0.0987696),
        float3(0.1519906, 0.1270212, 0.8765076)
    );
    constant float3x3 kSGamut3CineToRec709 = float3x3(
        float3( 1.7713010, -0.2141417, -0.0259112),
        float3(-0.5621712,  1.3806730, -0.1419139),
        float3(-0.2091298, -0.1665313,  1.1678251)
    );

    constant float3x3 kRec709ToCanonCinema = float3x3(
        float3(0.5630100, 0.0674280, 0.0085160),
        float3(0.3401470, 0.8588930, 0.0977270),
        float3(0.0968430, 0.0736790, 0.8937570)
    );
    constant float3x3 kCanonCinemaToRec709 = float3x3(
        float3( 1.8726658, -0.1460890, -0.0018508),
        float3(-0.7330789,  1.2339447, -0.1277624),
        float3(-0.1395869, -0.0878557,  1.1296132)
    );

    constant float3x3 kRec709ToRec2020 = float3x3(
        float3(0.6274039, 0.0690973, 0.0163914),
        float3(0.3292830, 0.9195404, 0.0880133),
        float3(0.0433131, 0.0113623, 0.8955953)
    );
    constant float3x3 kRec2020ToRec709 = float3x3(
        float3( 1.6604910, -0.1245505, -0.0181508),
        float3(-0.5876411,  1.1328999, -0.1005789),
        float3(-0.0728499, -0.0083494,  1.1187297)
    );

    constant float3x3 kRec709ToVGamut = float3x3(
        float3(0.5944500, 0.0884760, 0.0258180),
        float3(0.2966820, 0.8342480, 0.0928560),
        float3(0.1088680, 0.0772760, 0.8813260)
    );
    constant float3x3 kVGamutToRec709 = float3x3(
        float3( 1.7875186, -0.1862598, -0.0327615),
        float3(-0.6305196,  1.2757438, -0.1157941),
        float3(-0.1569990, -0.0894840,  1.1485556)
    );

    inline float3 lutSrgbToLinear(float3 c) {
        float3 clamped = clamp(c, 0.0, 1.0);
        float3 lo = clamped / 12.92;
        float3 hi = pow((clamped + 0.055) / 1.055, float3(2.4));
        return select(hi, lo, clamped <= 0.04045);
    }

    inline float3 lutLinearToSrgb(float3 c) {
        float3 clamped = clamp(c, 0.0, 1.0);
        float3 lo = clamped * 12.92;
        float3 hi = 1.055 * pow(clamped, float3(1.0 / 2.4)) - 0.055;
        return select(hi, lo, clamped <= 0.0031308);
    }

    inline float encodeSLog3(float x) {
        if (x >= 0.01125) {
            return (420.0 + log10(max(1e-6, (x + 0.01) / 0.19)) * 261.5) / 1023.0;
        }
        return (x * (171.2102946929 - 95.0) / 0.01125 + 95.0) / 1023.0;
    }

    inline float decodeSLog3(float y) {
        float cut = 171.2102946929 / 1023.0;
        if (y >= cut) {
            return pow(10.0, (y * 1023.0 - 420.0) / 261.5) * 0.19 - 0.01;
        }
        return (y * 1023.0 - 95.0) * 0.01125 / (171.2102946929 - 95.0);
    }

    inline float encodeCLog2(float x) {
        const float c0 = 0.092864125;
        const float c1 = 0.24136077;
        const float c2 = 87.099375;
        if (x >= 0.0) {
            return c1 * log10(c2 * x + 1.0) + c0;
        }
        return -c1 * log10(-c2 * x + 1.0) + c0;
    }

    inline float decodeCLog2(float y) {
        const float c0 = 0.092864125;
        const float c1 = 0.24136077;
        const float c2 = 87.099375;
        if (y >= c0) {
            return (pow(10.0, (y - c0) / c1) - 1.0) / c2;
        }
        return -(pow(10.0, (c0 - y) / c1) - 1.0) / c2;
    }

    inline float encodeAppleLog(float x) {
        const float r0 = -0.05641088;
        const float rt = 0.01;
        const float c = 47.28711236;
        const float beta = 0.00964052;
        const float gamma = 0.08550479;
        const float delta = 0.69336945;
        if (x >= rt) {
            return gamma * log2(max(1e-6, x + beta)) + delta;
        }
        if (x >= r0) {
            float d = x - r0;
            return c * d * d;
        }
        return 0.0;
    }

    inline float decodeAppleLog(float y) {
        const float r0 = -0.05641088;
        const float rt = 0.01;
        const float c = 47.28711236;
        const float beta = 0.00964052;
        const float gamma = 0.08550479;
        const float delta = 0.69336945;
        const float pt = c * (rt - r0) * (rt - r0);
        if (y >= pt) {
            return pow(2.0, (y - delta) / gamma) - beta;
        }
        if (y >= 0.0) {
            return sqrt(max(0.0, y / c)) + r0;
        }
        return r0;
    }

    inline float encodeVLog(float x) {
        if (x < 0.01) {
            return 5.6 * x + 0.125;
        }
        return 0.241514 * log10(max(1e-6, x + 0.00873)) + 0.598206;
    }

    inline float decodeVLog(float y) {
        if (y < 0.181) {
            return (y - 0.125) / 5.6;
        }
        return pow(10.0, (y - 0.598206) / 0.241514) - 0.00873;
    }

    inline float3 prepareLUTInputColor(float3 srgbInput, int inputSpaceCode, int logDirection) {
        if (inputSpaceCode == 0) {
            return srgbInput;
        }
        if (logDirection == 0) {
            // Convert sRGB/Rec.709 reference image into scene-linear wide-gamut Camera Log for Log-input 3D LUTs
            float3 lin709 = lutSrgbToLinear(srgbInput);
            if (inputSpaceCode == 1) {
                float3 cam = kRec709ToSGamut3Cine * lin709;
                return clamp(float3(encodeSLog3(cam.r), encodeSLog3(cam.g), encodeSLog3(cam.b)), 0.0, 1.0);
            } else if (inputSpaceCode == 2) {
                float3 cam = kRec709ToCanonCinema * lin709;
                return clamp(float3(encodeCLog2(cam.r), encodeCLog2(cam.g), encodeCLog2(cam.b)), 0.0, 1.0);
            } else if (inputSpaceCode == 3) {
                float3 cam = kRec709ToRec2020 * lin709;
                return clamp(float3(encodeAppleLog(cam.r), encodeAppleLog(cam.g), encodeAppleLog(cam.b)), 0.0, 1.0);
            } else if (inputSpaceCode == 4) {
                float3 cam = kRec709ToVGamut * lin709;
                return clamp(float3(encodeVLog(cam.r), encodeVLog(cam.g), encodeVLog(cam.b)), 0.0, 1.0);
            }
        } else {
            // Decode Log-encoded footage into Rec.709/sRGB before applying a Rec.709 creative LUT
            float3 lin709 = srgbInput;
            if (inputSpaceCode == 1) {
                float3 cam = float3(decodeSLog3(srgbInput.r), decodeSLog3(srgbInput.g), decodeSLog3(srgbInput.b));
                lin709 = kSGamut3CineToRec709 * cam;
            } else if (inputSpaceCode == 2) {
                float3 cam = float3(decodeCLog2(srgbInput.r), decodeCLog2(srgbInput.g), decodeCLog2(srgbInput.b));
                lin709 = kCanonCinemaToRec709 * cam;
            } else if (inputSpaceCode == 3) {
                float3 cam = float3(decodeAppleLog(srgbInput.r), decodeAppleLog(srgbInput.g), decodeAppleLog(srgbInput.b));
                lin709 = kRec2020ToRec709 * cam;
            } else if (inputSpaceCode == 4) {
                float3 cam = float3(decodeVLog(srgbInput.r), decodeVLog(srgbInput.g), decodeVLog(srgbInput.b));
                lin709 = kVGamutToRec709 * cam;
            }
            // Gentle highlight roll-off to keep Log highlights smooth inside [0,1] Rec.709 domain
            float3 positive = max(lin709, float3(0.0));
            float3 mapped = positive / (positive + 1.0) * 1.18;
            return lutLinearToSrgb(clamp(mapped, 0.0, 1.0));
        }
        return srgbInput;
    }

    inline float3 sampleLUT3DTetrahedral(texture3d<float> lut, float3 normRGB, float lutSize) {
        float maxIdx = max(1.0, lutSize - 1.0);
        float3 scaled = clamp(normRGB, 0.0, 1.0) * maxIdx;
        uint3 p0 = uint3(min(floor(scaled), float3(maxIdx)));
        uint3 p1 = min(p0 + uint3(1u), uint3(uint(maxIdx)));
        float3 f = scaled - float3(p0);

        float3 c000 = lut.read(uint3(p0.x, p0.y, p0.z)).rgb;
        float3 c111 = lut.read(uint3(p1.x, p1.y, p1.z)).rgb;

        if (f.r > f.g) {
            if (f.g > f.b) {
                float3 c100 = lut.read(uint3(p1.x, p0.y, p0.z)).rgb;
                float3 c110 = lut.read(uint3(p1.x, p1.y, p0.z)).rgb;
                return (1.0 - f.r) * c000 + (f.r - f.g) * c100 + (f.g - f.b) * c110 + f.b * c111;
            } else if (f.r > f.b) {
                float3 c100 = lut.read(uint3(p1.x, p0.y, p0.z)).rgb;
                float3 c101 = lut.read(uint3(p1.x, p0.y, p1.z)).rgb;
                return (1.0 - f.r) * c000 + (f.r - f.b) * c100 + (f.b - f.g) * c101 + f.g * c111;
            } else {
                float3 c001 = lut.read(uint3(p0.x, p0.y, p1.z)).rgb;
                float3 c101 = lut.read(uint3(p1.x, p0.y, p1.z)).rgb;
                return (1.0 - f.b) * c000 + (f.b - f.r) * c001 + (f.r - f.g) * c101 + f.g * c111;
            }
        } else {
            if (f.b > f.g) {
                float3 c001 = lut.read(uint3(p0.x, p0.y, p1.z)).rgb;
                float3 c011 = lut.read(uint3(p0.x, p1.y, p1.z)).rgb;
                return (1.0 - f.b) * c000 + (f.b - f.g) * c001 + (f.g - f.r) * c011 + f.r * c111;
            } else if (f.b > f.r) {
                float3 c010 = lut.read(uint3(p0.x, p1.y, p0.z)).rgb;
                float3 c011 = lut.read(uint3(p0.x, p1.y, p1.z)).rgb;
                return (1.0 - f.g) * c000 + (f.g - f.b) * c010 + (f.b - f.r) * c011 + f.r * c111;
            } else {
                float3 c010 = lut.read(uint3(p0.x, p1.y, p0.z)).rgb;
                float3 c110 = lut.read(uint3(p1.x, p1.y, p0.z)).rgb;
                return (1.0 - f.g) * c000 + (f.g - f.r) * c010 + (f.r - f.b) * c110 + f.b * c111;
            }
        }
    }

    inline float3 evalLUT3DManaged(
        float3 origSRGB,
        float3 domMin,
        float3 domMax,
        float lutSize,
        float intensity,
        int inputSpaceCode,
        int interpMode,
        int logDirection,
        texture3d<float> lut,
        sampler s
    ) {
        float3 lutIn = prepareLUTInputColor(origSRGB, inputSpaceCode, logDirection);
        float3 span = max(domMax - domMin, float3(0.0001));
        float3 norm = clamp((lutIn - domMin) / span, 0.0, 1.0);
        float sz = max(2.0, lutSize);
        float3 graded;
        if (interpMode == 0) {
            graded = sampleLUT3DTetrahedral(lut, norm, sz);
        } else {
            float3 coord = norm * ((sz - 1.0) / sz) + (0.5 / sz);
            graded = lut.sample(s, coord).rgb;
        }
        return clamp(mix(origSRGB, graded, clamp(intensity, 0.0, 1.0)), 0.0, 1.0);
    }
    """

    // MARK: - `.lutFilterWall` Offscreen Graded Card Tile Cache

    func latestGradedTile(forLutPath path: String) -> MTLTexture? {
        lock.withLock { latestTileByPath[path] }
    }

    func gradedTileTexture(
        forLutPath path: String,
        intensity: Float,
        onReady: @escaping @Sendable () -> Void
    ) -> MTLTexture? {
        let pct = max(0, min(100, Int((intensity * 100.0).rounded())))

        enum TileLookup {
            case hit(MTLTexture)
            case schedule(TileKey, UInt64, LUTInputColorSpace, LUTInterpolationMode, LUTLogPipelineDirection)
            case alreadyInFlight
        }
        let lookup: TileLookup = lock.withLock {
            let refKey = referenceSourcePath ?? "__builtin__"
            let inSpace = activeInputColorSpace
            let interp = activeInterpolationMode
            let logDir = activeLogDirection
            let key = TileKey(
                lutPath: path,
                refKey: refKey,
                intensityPct: pct,
                inputSpaceRaw: inSpace.rawValue,
                interpolationRaw: interp.rawValue,
                logDirectionRaw: logDir.rawValue
            )
            if let hit = tileCache.get(key) { return .hit(hit) }
            if tileInFlight.insert(key).inserted { return .schedule(key, referenceGeneration, inSpace, interp, logDir) }
            return .alreadyInFlight
        }
        switch lookup {
        case .hit(let existing):
            return existing
        case .alreadyInFlight:
            return latestGradedTile(forLutPath: path)
        case let .schedule(key, capturedRefGen, inSpace, interp, logDir):
            tileRenderQueue.addOperation { [weak self] in
                guard let self else { return }
                let stillCurrent: Bool = self.lock.withLock { self.referenceGeneration == capturedRefGen }
                guard stillCurrent,
                      let refTex = self.sharedReferenceTexture(),
                      let entry = try? self.loadLUT(atPath: path, include2DSlice: false)
                else {
                    _ = self.lock.withLock { self.tileInFlight.remove(key) }
                    return
                }

                let submitted = self.enqueueOffscreenGradedTile(
                    srcTex: refTex,
                    lutEntry: entry,
                    intensity: Float(pct) / 100.0,
                    inputColorSpace: inSpace,
                    interpolationMode: interp,
                    logDirection: logDir,
                    tileWidth: 320,
                    tileHeight: 210
                ) { [weak self] rendered in
                    guard let self else {
                        return
                    }
                    guard let rendered else {
                        _ = self.lock.withLock { self.tileInFlight.remove(key) }
                        return
                    }
                    let cost = rendered.width * rendered.height * 4
                    let shouldNotify: Bool = self.lock.withLock {
                        self.tileInFlight.remove(key)
                        guard self.referenceGeneration == capturedRefGen else {
                            return false
                        }
                        _ = self.tileCache.set(key, value: rendered, cost: cost) { victimKey, victimTex, _ in
                            if self.latestTileByPath[victimKey.lutPath] === victimTex {
                                self.latestTileByPath.removeValue(forKey: victimKey.lutPath)
                            }
                        }
                        self.latestTileByPath[path] = rendered
                        return true
                    }
                    if shouldNotify {
                        onReady()
                    }
                }
                if !submitted {
                    _ = self.lock.withLock { self.tileInFlight.remove(key) }
                }
            }
            return latestGradedTile(forLutPath: path)
        }
    }

    /// Renders a full-resolution sRGB `CGImage` graded through `lutEntry` at `intensity` (`0...1`)
    /// using Tetrahedral interpolation and optional Camera Log input color management
    /// for clipboard copy (`⌘C`) and PNG export (zero letterbox bars). Call off `@MainActor`.
    func renderGradedCGImage(
        srcTex: MTLTexture,
        lutEntry: CachedLUTEntry,
        intensity: Float,
        inputColorSpace: LUTInputColorSpace? = nil,
        interpolationMode: LUTInterpolationMode? = nil,
        logDirection: LUTLogPipelineDirection? = nil
    ) -> CGImage? {
        guard let (queue, _, exportPipe, samp) = ensureOffscreenPipelines() else { return nil }
        let w = srcTex.width
        let h = srcTex.height
        guard w > 0, h > 0 else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        guard let outTex = device.makeTexture(descriptor: desc),
              let cmdBuf = queue.makeCommandBuffer()
        else { return nil }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = outTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        struct TileUniforms {
            var domMinInt: SIMD4<Float>
            var domMaxSz: SIMD4<Float>
            var colorMgmt: SIMD4<Int32> // x=inputSpace, y=interpMode, z=logDirection, w=0
        }
        let resolvedIn = inputColorSpace ?? self.inputColorSpace
        let resolvedInterp = interpolationMode ?? self.interpolationMode
        let resolvedDir = logDirection ?? self.logPipelineDirection
        let dMin = lutEntry.asset.domainMin
        let dMax = lutEntry.asset.domainMax
        var u = TileUniforms(
            domMinInt: SIMD4<Float>(dMin.x, dMin.y, dMin.z, max(0, min(1, intensity))),
            domMaxSz: SIMD4<Float>(dMax.x, dMax.y, dMax.z, Float(lutEntry.asset.size)),
            colorMgmt: SIMD4<Int32>(resolvedIn.rawValue, resolvedInterp.rawValue, resolvedDir.rawValue, 0)
        )

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        enc.setRenderPipelineState(exportPipe)
        enc.setFragmentBytes(&u, length: MemoryLayout<TileUniforms>.stride, index: 0)
        enc.setFragmentTexture(srcTex, index: 0)
        enc.setFragmentTexture(lutEntry.texture3D, index: 1)
        enc.setFragmentSamplerState(samp, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()
        TroveMetalCapabilities.synchronizeForCPUReadback(texture: outTex, on: cmdBuf)
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        guard cmdBuf.status == .completed else { return nil }

        let bytesPerRow = w * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * h)
        outTex.getBytes(&rgba, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)

        let cs = RenderColorSpace.sRGB
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    func ensureOffscreenPipelines() -> (MTLCommandQueue, MTLRenderPipelineState, MTLRenderPipelineState, MTLSamplerState)? {
        if let cached: (MTLCommandQueue, MTLRenderPipelineState, MTLRenderPipelineState, MTLSamplerState) = lock.withLock({
            if let q = offscreenQueue,
               let pP3 = offscreenPipelineP3,
               let pExport = offscreenPipelineSRGBExport,
               let s = offscreenSampler
            {
                return (q, pP3, pExport, s)
            }
            return nil
        }) {
            return cached
        }
        let msl = """
        #include <metal_stdlib>
        using namespace metal;
        struct TileU { float4 domMinInt; float4 domMaxSz; int4 colorMgmt; };
        struct VOut { float4 pos [[position]]; float2 uv; };

        // D65 Linear sRGB -> Linear Display P3 conversion matrix (column-major, identical to MetalWallShaders.swift)
        constant float3x3 kSRGBLinearToDisplayP3 = float3x3(
            float3(0.8224621, 0.0331942, 0.0170827),
            float3(0.1775380, 0.9668058, 0.0723974),
            float3(0.0000000, 0.0000000, 0.9105199)
        );

        \(Self.tetrahedralAndLogMSL)

        vertex VOut tile_vs(uint vid [[vertex_id]]) {
            float2 p[6] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(1,-1), float2(1,1), float2(-1,1) };
            float2 u[6] = { float2(0,1), float2(1,1), float2(0,0), float2(1,1), float2(1,0), float2(0,0) };
            VOut o; o.pos = float4(p[vid], 0, 1); o.uv = u[vid]; return o;
        }

        // Outputs Linear Display P3 into `.bgra8Unorm_srgb` target -> Metal hardware writes Display P3 sRGB-OETF bytes.
        // When sampled by MetalWallShaders (with isSRGBSource: false), hardware EOTF recovers exact Linear Display P3!
        fragment float4 tile_fs_p3(VOut in [[stage_in]], constant TileU& u [[buffer(0)]], texture2d<float> src [[texture(0)]], texture3d<float> lut [[texture(1)]], sampler s [[sampler(0)]]) {
            float3 orig = src.sample(s, in.uv).rgb;
            float3 srgbOut = evalLUT3DManaged(
                orig,
                u.domMinInt.xyz,
                u.domMaxSz.xyz,
                u.domMaxSz.w,
                u.domMinInt.w,
                u.colorMgmt.x,
                u.colorMgmt.y,
                u.colorMgmt.z,
                lut,
                s
            );
            float3 linearSRGB = lutSrgbToLinear(srgbOut);
            float3 linearP3 = max(kSRGBLinearToDisplayP3 * linearSRGB, float3(0.0));
            return float4(linearP3, 1.0);
        }

        // Outputs gamma-encoded sRGB directly into `.rgba8Unorm` target for crisp PNG / clipboard export.
        fragment float4 tile_fs_srgb_export(VOut in [[stage_in]], constant TileU& u [[buffer(0)]], texture2d<float> src [[texture(0)]], texture3d<float> lut [[texture(1)]], sampler s [[sampler(0)]]) {
            float3 orig = src.sample(s, in.uv).rgb;
            float3 srgbOut = evalLUT3DManaged(
                orig,
                u.domMinInt.xyz,
                u.domMaxSz.xyz,
                u.domMaxSz.w,
                u.domMinInt.w,
                u.colorMgmt.x,
                u.colorMgmt.y,
                u.colorMgmt.z,
                lut,
                s
            );
            return float4(srgbOut, 1.0);
        }
        """
        guard let q = device.makeCommandQueue() else {
            TroveDiagnostics.shared.log("[LutWallRenderer] failed creating offscreen command queue", level: .error, category: .ui)
            return nil
        }
        let lib: MTLLibrary
        do {
            lib = try device.makeLibrary(source: msl, options: nil)
        } catch {
            let msg = "[LutWallRenderer] offscreen MSL compile failed: \(error.localizedDescription)"
            fputs("\(msg)\n", stderr)
            TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
            return nil
        }
        guard let vs = lib.makeFunction(name: "tile_vs"),
              let fsP3 = lib.makeFunction(name: "tile_fs_p3"),
              let fsExport = lib.makeFunction(name: "tile_fs_srgb_export")
        else {
            let msg = "[LutWallRenderer] missing offscreen shader functions (tile_vs/tile_fs_p3/tile_fs_srgb_export)"
            fputs("\(msg)\n", stderr)
            TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
            return nil
        }

        let p3Desc = MTLRenderPipelineDescriptor()
        p3Desc.vertexFunction = vs
        p3Desc.fragmentFunction = fsP3
        p3Desc.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
        let pipeP3: MTLRenderPipelineState
        do {
            pipeP3 = try device.makeRenderPipelineState(descriptor: p3Desc)
        } catch {
            let msg = "[LutWallRenderer] offscreen P3 PSO creation failed: \(error.localizedDescription)"
            fputs("\(msg)\n", stderr)
            TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
            return nil
        }

        let expDesc = MTLRenderPipelineDescriptor()
        expDesc.vertexFunction = vs
        expDesc.fragmentFunction = fsExport
        expDesc.colorAttachments[0].pixelFormat = .rgba8Unorm
        let pipeExport: MTLRenderPipelineState
        do {
            pipeExport = try device.makeRenderPipelineState(descriptor: expDesc)
        } catch {
            let msg = "[LutWallRenderer] offscreen sRGB export PSO creation failed: \(error.localizedDescription)"
            fputs("\(msg)\n", stderr)
            TroveDiagnostics.shared.log(msg, level: .error, category: .ui)
            return nil
        }

        let sDesc = MTLSamplerDescriptor()
        sDesc.minFilter = .linear
        sDesc.magFilter = .linear
        sDesc.sAddressMode = .clampToEdge
        sDesc.tAddressMode = .clampToEdge
        sDesc.rAddressMode = .clampToEdge
        guard let samp = device.makeSamplerState(descriptor: sDesc) else { return nil }

        lock.withLock {
            offscreenQueue = q
            offscreenPipelineP3 = pipeP3
            offscreenPipelineSRGBExport = pipeExport
            offscreenSampler = samp
        }
        return (q, pipeP3, pipeExport, samp)
    }

    /// P0-06 self-test hook for `TroveVerify` to assert offscreen LUT Display P3 & sRGB export PSOs compile non-nil.
    static func verifyOffscreenPipelines(device: MTLDevice? = TroveMetalCapabilities.sharedDevice) -> (ok: Bool, error: String?) {
        guard let dev = device else { return (false, "No MTLDevice available") }
        let r = LutWallRenderer(device: dev, maxEntries: 2, maxMemoryBytes: 4 * 1024 * 1024)
        let ok = r.ensureOffscreenPipelines() != nil
        return (ok, ok ? nil : "LutWallRenderer offscreen P3/sRGB PSO compilation failed")
    }

    /// Asynchronously encodes and submits an offscreen Display-P3-accurate `.bgra8Unorm_srgb` graded wall tile
    /// using `cmdBuf.addCompletedHandler` (zero blocking `waitUntilCompleted()` on worker threads).
    private func enqueueOffscreenGradedTile(
        srcTex: MTLTexture,
        lutEntry: CachedLUTEntry,
        intensity: Float,
        inputColorSpace: LUTInputColorSpace,
        interpolationMode: LUTInterpolationMode,
        logDirection: LUTLogPipelineDirection,
        tileWidth: Int,
        tileHeight: Int,
        completion: @escaping @Sendable (MTLTexture?) -> Void
    ) -> Bool {
        guard let (queue, pipeP3, _, samp) = ensureOffscreenPipelines() else { return false }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: tileWidth,
            height: tileHeight,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        guard let outTex = device.makeTexture(descriptor: desc),
              let cmdBuf = queue.makeCommandBuffer()
        else { return false }
        outTex.label = "LutWallGradedTileP3"

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = outTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.005, green: 0.005, blue: 0.006, alpha: 1.0)

        struct TileUniforms {
            var domMinInt: SIMD4<Float>
            var domMaxSz: SIMD4<Float>
            var colorMgmt: SIMD4<Int32>
        }
        let dMin = lutEntry.asset.domainMin
        let dMax = lutEntry.asset.domainMax
        var u = TileUniforms(
            domMinInt: SIMD4<Float>(dMin.x, dMin.y, dMin.z, intensity),
            domMaxSz: SIMD4<Float>(dMax.x, dMax.y, dMax.z, Float(lutEntry.asset.size)),
            colorMgmt: SIMD4<Int32>(inputColorSpace.rawValue, interpolationMode.rawValue, logDirection.rawValue, 0)
        )
        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return false }
        enc.setRenderPipelineState(pipeP3)
        enc.setFragmentBytes(&u, length: MemoryLayout<TileUniforms>.stride, index: 0)
        enc.setFragmentTexture(srcTex, index: 0)
        enc.setFragmentTexture(lutEntry.texture3D, index: 1)
        enc.setFragmentSamplerState(samp, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()

        cmdBuf.addCompletedHandler { completed in
            if completed.status == .completed {
                completion(outTex)
            } else {
                completion(nil)
            }
        }
        cmdBuf.commit()
        return true
    }

    // MARK: - Private LRU Helpers (Caller Holds `lock`)

    private func clearTileCacheLocked() {
        tileCache.removeAll(keepingCapacity: false)
        latestTileByPath.removeAll(keepingCapacity: false)
        tileInFlight.removeAll(keepingCapacity: false)
    }

    private func lookupEntry(key: String) -> CachedLUTEntry? {
        lock.withLock { lutCache.get(key) }
    }

    private func trimToHalfBudget() {
        lock.withLock {
            _ = lutCache.evict(toMaxCount: maxEntries / 2, toMaxBytes: maxMemoryBytes / 2)
        }
    }

    // MARK: - Procedural Studio ColorChecker & Image Loader

    static func loadImageTexture(atPath path: String, maxPixelSize: Int, device: MTLDevice) -> MTLTexture? {
        guard !ICloudPlatformService.isDataless(path: path) else { return nil }
        let url = URL(fileURLWithPath: path)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(src, 0, nil)
        else { return nil }
        return make2DTexture(from: cg, device: device)
    }

    private static func make2DTexture(from cgImage: CGImage, device: MTLDevice) -> MTLTexture? {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return nil }
        let bytesPerRow = w * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * h)
        let cs = RenderColorSpace.sRGB
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: cs, bitmapInfo: info
        ) else { return nil }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        rgba.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
            }
        }
        return tex
    }

    /// Generates a rich 24-patch studio ColorChecker + skin-tone / sky gradient + 11-step neutral ramp
    /// so every 3D LUT shows immediate highlight roll-off, shadow tint, and skin-tone response.
    static func makeStudioColorChartTexture(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
        let cs = RenderColorSpace.sRGB
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: cs, bitmapInfo: info
        ) else { return nil }

        let w = CGFloat(width)
        let h = CGFloat(height)
        ctx.setFillColor(CGColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // Top band: Sky-to-sunset + warm skin-tone gradient (CoreGraphics Y=0 is bottom, so draw near top)
        let topGradRect = CGRect(x: 16, y: h * 0.64, width: w - 32, height: h * 0.31)
        let gradColors = [
            CGColor(srgbRed: 0.12, green: 0.34, blue: 0.68, alpha: 1.0),
            CGColor(srgbRed: 0.35, green: 0.62, blue: 0.78, alpha: 1.0),
            CGColor(srgbRed: 0.89, green: 0.72, blue: 0.58, alpha: 1.0),
            CGColor(srgbRed: 0.84, green: 0.44, blue: 0.28, alpha: 1.0),
            CGColor(srgbRed: 0.24, green: 0.14, blue: 0.22, alpha: 1.0),
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: gradColors, locations: [0.0, 0.28, 0.54, 0.78, 1.0]) {
            ctx.saveGState()
            ctx.clip(to: topGradRect)
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: topGradRect.minX, y: topGradRect.midY),
                end: CGPoint(x: topGradRect.maxX, y: topGradRect.midY),
                options: []
            )
            ctx.restoreGState()
        }

        // Middle band: 18 Macbeth-inspired ColorChecker patches (3 rows × 6 cols)
        let patches: [(CGFloat, CGFloat, CGFloat)] = [
            (0.45, 0.32, 0.27), (0.76, 0.58, 0.50), (0.38, 0.48, 0.62), (0.35, 0.42, 0.26), (0.52, 0.50, 0.69), (0.40, 0.74, 0.67),
            (0.84, 0.49, 0.18), (0.31, 0.36, 0.65), (0.76, 0.33, 0.39), (0.37, 0.24, 0.42), (0.62, 0.74, 0.25), (0.88, 0.64, 0.18),
            (0.22, 0.24, 0.58), (0.28, 0.58, 0.29), (0.69, 0.21, 0.24), (0.91, 0.78, 0.12), (0.73, 0.34, 0.58), (0.03, 0.52, 0.65),
        ]
        let gridOriginY = h * 0.19
        let gridH = h * 0.41
        let cols = 6
        let rows = 3
        let gap: CGFloat = 6
        let cellW = (w - 32 - gap * CGFloat(cols - 1)) / CGFloat(cols)
        let cellH = (gridH - gap * CGFloat(rows - 1)) / CGFloat(rows)
        for idx in 0..<patches.count {
            let r = idx / cols
            let c = idx % cols
            let p = patches[idx]
            let x = 16 + CGFloat(c) * (cellW + gap)
            let y = gridOriginY + CGFloat(rows - 1 - r) * (cellH + gap)
            ctx.setFillColor(CGColor(srgbRed: p.0, green: p.1, blue: p.2, alpha: 1.0))
            ctx.fill(CGRect(x: x, y: y, width: cellW, height: cellH))
        }

        // Bottom band: 11-step neutral grayscale exposure ramp
        let rampSteps = 11
        let rampY: CGFloat = 14
        let rampH = h * 0.11
        let stepW = (w - 32) / CGFloat(rampSteps)
        for i in 0..<rampSteps {
            let v = CGFloat(i) / CGFloat(rampSteps - 1)
            ctx.setFillColor(CGColor(srgbRed: v, green: v, blue: v, alpha: 1.0))
            ctx.fill(CGRect(x: 16 + CGFloat(i) * stepW, y: rampY, width: stepW + 0.5, height: rampH))
        }

        guard let cg = ctx.makeImage() else { return nil }
        return make2DTexture(from: cg, device: device)
    }
}
