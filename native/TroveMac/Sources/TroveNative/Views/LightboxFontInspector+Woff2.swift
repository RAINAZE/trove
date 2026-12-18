import CoreText
import Foundation

// MARK: - WOFF2-Enabled Font Inspector Bridge (Zero Temp Files, Zero System Registration)

extension LightboxFontInspector {
    /// Inspects any desktop or web font including `.woff2` (decoded strictly in memory via
    /// `Woff2FontDecoder` + `COMPRESSION_BROTLI` -> `CTFontManagerCreateFontDescriptorsFromData`).
    static func inspectIncludingWOFF2(url: URL, maxFaces: Int = 32) -> FontCollectionInfo? {
        guard !ICloudPlatformService.isDataless(path: url.path) else { return nil }
        let ext = url.pathExtension.lowercased()
        guard ext == "woff2" else {
            return inspect(url: url, maxFaces: maxFaces)
        }
        guard let descriptors = Woff2FontDecoder.createFontDescriptors(fromURL: url), !descriptors.isEmpty else {
            return nil
        }

        var faces: [FontFaceDescriptorInfo] = []
        let limit = min(descriptors.count, max(1, maxFaces))
        faces.reserveCapacity(limit)

        for idx in 0..<limit {
            let desc = descriptors[idx]
            let ctFont = CTFontCreateWithFontDescriptor(desc, 24.0, nil)
            let family = CTFontCopyFamilyName(ctFont) as String
            let display = CTFontCopyDisplayName(ctFont) as String
            let psName = CTFontCopyPostScriptName(ctFont) as String
            let style = (CTFontCopyAttribute(ctFont, kCTFontStyleNameAttribute) as? String)
                ?? (CTFontCopyName(ctFont, kCTFontSubFamilyNameKey) as String?)
                ?? "Regular"
            let glyphs = CTFontGetGlyphCount(ctFont)
            let upm = CTFontGetUnitsPerEm(ctFont)
            let ascent = CTFontGetAscent(ctFont)
            let descent = CTFontGetDescent(ctFont)
            let axes = extractWoff2VariationAxes(from: ctFont)
            let otFeaturesCount = (CTFontCopyFeatures(ctFont) as? [[String: Any]])?.count ?? 0

            faces.append(FontFaceDescriptorInfo(
                id: idx,
                descriptor: desc,
                familyName: family.isEmpty ? url.deletingPathExtension().lastPathComponent : family,
                displayName: display.isEmpty ? family : display,
                styleName: style,
                postScriptName: psName,
                glyphCount: glyphs,
                unitsPerEm: upm,
                ascent: ascent,
                descent: descent,
                variationAxes: axes,
                openTypeFeatureCount: otFeaturesCount
            ))
        }
        return FontCollectionInfo(url: url, faces: faces)
    }

    private static func extractWoff2VariationAxes(from ctFont: CTFont) -> [FontVariationAxisInfo] {
        guard let rawAxes = CTFontCopyVariationAxes(ctFont) as? [[CFString: Any]], !rawAxes.isEmpty else {
            return []
        }
        var out: [FontVariationAxisInfo] = []
        for dict in rawAxes {
            guard let idNum = dict[kCTFontVariationAxisIdentifierKey] as? NSNumber,
                  let minNum = dict[kCTFontVariationAxisMinimumValueKey] as? NSNumber,
                  let maxNum = dict[kCTFontVariationAxisMaximumValueKey] as? NSNumber,
                  let defNum = dict[kCTFontVariationAxisDefaultValueKey] as? NSNumber
            else { continue }
            let axisId = idNum.intValue
            let code = UInt32(bitPattern: Int32(truncatingIfNeeded: axisId))
            let bytes: [UInt8] = [
                UInt8((code >> 24) & 0xFF),
                UInt8((code >> 16) & 0xFF),
                UInt8((code >> 8) & 0xFF),
                UInt8(code & 0xFF),
            ]
            let tag = String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "axis"
            let name = (dict[kCTFontVariationAxisNameKey] as? String) ?? tag
            let minV = minNum.doubleValue
            let maxV = maxNum.doubleValue
            guard maxV > minV else { continue }
            out.append(FontVariationAxisInfo(
                id: axisId,
                tag: tag,
                name: name,
                minValue: minV,
                defaultValue: defNum.doubleValue,
                maxValue: maxV
            ))
        }
        return out
    }
}
