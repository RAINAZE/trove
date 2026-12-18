#if TROVE_VERIFY
import AppKit
import CoreGraphics
import CTroveFFI
import Foundation
import ImageIO
import Metal
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Offscreen Visual Matrix Probe (`--visual-matrix`)

enum VisualMatrixSurface: String, CaseIterable {
    case people = "people"
    case wall = "wall"
    case toolbarSearch = "toolbar_search"
    case sidebarInspector = "sidebar_inspector"
    case settings = "settings"
    case viewOptions = "view_options"
    case controlClickMenus = "control_click_menus"

    var title: String {
        switch self {
        case .people: return "People and face management"
        case .wall:
            return "Main Wall (Light + Dark)"
        case .toolbarSearch:
            return "Toolbar Search Bar (Empty vs Populated + Clear)"
        case .sidebarInspector:
            return "Sidebar + Inspector (Light + Dark)"
        case .settings:
            return "All 6 Settings Tabs (Light + Dark)"
        case .viewOptions:
            return "View Options Popover"
        case .controlClickMenus:
            return "Synthetic Control-Click Context Menu Contract"
        }
    }

    static var canonicalListText: String {
        allCases.map(\.rawValue).joined(separator: ",")
    }

    static func resolve(tokens: [String]) -> (surfaces: [VisualMatrixSurface], unknown: [String]) {
        var resolved: [VisualMatrixSurface] = []
        var unknown: [String] = []
        for raw in tokens {
            let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            if key == "all" {
                for s in allCases where !resolved.contains(s) {
                    resolved.append(s)
                }
                continue
            }
            let mapped: VisualMatrixSurface?
            switch key {
            case "people": mapped = .people
            case "wall", "main_wall", "mainwall":
                mapped = .wall
            case "toolbar_search", "toolbar", "search", "chrome":
                mapped = .toolbarSearch
            case "sidebar_inspector", "sidebar", "inspector":
                mapped = .sidebarInspector
            case "settings", "settings_tabs", "preferences":
                mapped = .settings
            case "view_options", "view_options_popover", "popover":
                mapped = .viewOptions
            case "control_click_menus", "control_click", "context_menus", "menus", "stages":
                mapped = .controlClickMenus
            default:
                mapped = nil
            }
            if let s = mapped {
                if !resolved.contains(s) {
                    resolved.append(s)
                }
            } else {
                unknown.append(raw)
            }
        }
        return (resolved, unknown)
    }
}

private struct VisualInvariantCheck {
    let name: String
    let passed: Bool
    let actual: Any
    let threshold: String

    func toDict() -> [String: Any] {
        [
            "name": name,
            "passed": passed,
            "actual": actual,
            "threshold": threshold,
        ]
    }
}

private struct VisualMatrixSurfaceReport {
    let id: String
    let title: String
    let passed: Bool
    let durationMs: Double
    let contactSheet: String?
    let detail: String
    let invariants: [VisualInvariantCheck]
    let metrics: [String: Any]

    func toDict() -> [String: Any] {
        var dict: [String: Any] = [
            "id": id,
            "title": title,
            "passed": passed,
            "duration_ms": (durationMs * 1000.0).rounded() / 1000.0,
            "detail": detail,
            "invariants": invariants.map { $0.toDict() },
            "metrics": metrics,
        ]
        if let contactSheet {
            dict["contact_sheet"] = contactSheet
        }
        return dict
    }
}

private struct VisualPixelStats {
    let width: Int
    let height: Int
    let meanLuma: Double
    let lumaStdDev: Double
    let p01RelLum: Double
    let p25RelLum: Double
    let p50RelLum: Double
    let p75RelLum: Double
    let p99RelLum: Double
    let contrastRatio: Double

    func toDict() -> [String: Any] {
        [
            "width": width,
            "height": height,
            "mean_luma": round4(meanLuma),
            "luma_stddev": round4(lumaStdDev),
            "p01_rel_lum": round4(p01RelLum),
            "p25_rel_lum": round4(p25RelLum),
            "p50_rel_lum": round4(p50RelLum),
            "p75_rel_lum": round4(p75RelLum),
            "p99_rel_lum": round4(p99RelLum),
            "contrast_ratio": round3(contrastRatio),
        ]
    }
}

private func round3(_ v: Double) -> Double {
    (v * 1000.0).rounded() / 1000.0
}

private func round4(_ v: Double) -> Double {
    (v * 10000.0).rounded() / 10000.0
}

private func srgbChannelToLinear(_ c: Double) -> Double {
    c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
}

private func wcagContrastRatio(_ l1: Double, _ l2: Double) -> Double {
    let hi = max(l1, l2)
    let lo = min(l1, l2)
    return (hi + 0.05) / (lo + 0.05)
}

/// Normalizes any CGImage into canonical 8-bit sRGB RGBA bytes (top-left origin) so pixel statistics
/// are 100% deterministic across color spaces, displays, and GPUs.
private func extractCanonicalSRGBBytes(from image: CGImage) -> (width: Int, height: Int, bytes: [UInt8])? {
    let w = image.width
    let h = image.height
    guard w > 0, h > 0, let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    let bpr = w * 4
    var bytes = [UInt8](repeating: 0, count: bpr * h)
    let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
        guard let base = raw.baseAddress,
              let ctx = CGContext(
                  data: base,
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bytesPerRow: bpr,
                  space: cs,
                  bitmapInfo: bitmapInfo.rawValue
              )
        else { return false }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    return ok ? (w, h, bytes) : nil
}

private func computePixelStats(
    from image: CGImage,
    isDark: Bool,
    cropPx: CGRect? = nil
) -> VisualPixelStats? {
    guard let raw = extractCanonicalSRGBBytes(from: image) else { return nil }
    let w = raw.width
    let h = raw.height
    let x0: Int
    let y0: Int
    let x1: Int
    let y1: Int
    if let crop = cropPx {
        x0 = max(0, min(w, Int(crop.minX.rounded(.down))))
        y0 = max(0, min(h, Int(crop.minY.rounded(.down))))
        x1 = max(x0, min(w, Int(crop.maxX.rounded(.up))))
        y1 = max(y0, min(h, Int(crop.maxY.rounded(.up))))
    } else {
        x0 = 0
        y0 = 0
        x1 = w
        y1 = h
    }
    let cropW = x1 - x0
    let cropH = y1 - y0
    guard cropW > 0, cropH > 0 else { return nil }

    let totalPixels = cropW * cropH
    // Deterministic stride keeps percentile sorting fast (< 10 ms) while sampling >= 60k pixels on large surfaces.
    let stride: Int = totalPixels > 200_000 ? 2 : 1
    var sumLuma: Double = 0.0
    var sumLumaSq: Double = 0.0
    var sampleCount: Int = 0
    var relLums: [Double] = []
    relLums.reserveCapacity((cropW / stride + 1) * (cropH / stride + 1))

    let bpr = w * 4
    raw.bytes.withUnsafeBufferPointer { buf in
        var y = y0
        while y < y1 {
            let rowOff = y * bpr
            var x = x0
            while x < x1 {
                let off = rowOff + x * 4
                let r = Double(buf[off]) / 255.0
                let g = Double(buf[off + 1]) / 255.0
                let b = Double(buf[off + 2]) / 255.0
                let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                sumLuma += luma
                sumLumaSq += luma * luma
                sampleCount += 1

                let rl = 0.2126 * srgbChannelToLinear(r)
                    + 0.7152 * srgbChannelToLinear(g)
                    + 0.0722 * srgbChannelToLinear(b)
                relLums.append(rl)
                x += stride
            }
            y += stride
        }
    }
    guard sampleCount > 0 else { return nil }
    let mean = sumLuma / Double(sampleCount)
    let variance = max(0.0, (sumLumaSq / Double(sampleCount)) - mean * mean)
    let stddev = sqrt(variance)

    relLums.sort()
    func pct(_ p: Double) -> Double {
        let idx = min(relLums.count - 1, max(0, Int((Double(relLums.count - 1) * p).rounded())))
        return relLums[idx]
    }
    let p01 = pct(0.01)
    let p25 = pct(0.25)
    let p50 = pct(0.50)
    let p75 = pct(0.75)
    let p99 = pct(0.99)

    // Compare dominant background luminance against opposite-tail foreground ink/text luminance.
    let bgLum = isDark ? p25 : p75
    let fgLum = isDark ? p99 : p01
    let contrast = wcagContrastRatio(bgLum, fgLum)

    return VisualPixelStats(
        width: cropW,
        height: cropH,
        meanLuma: mean,
        lumaStdDev: stddev,
        p01RelLum: p01,
        p25RelLum: p25,
        p50RelLum: p50,
        p75RelLum: p75,
        p99RelLum: p99,
        contrastRatio: contrast
    )
}

/// Computes mean sRGB luma strictly over non-card wall canvas pixels (gutters, outer margins, and open space),
/// excluding every visible card rect expanded by `shadowPadPt` so dark/vivid assets never distort canvas luma.
private func computeCanvasMeanLuma(
    from image: CGImage,
    excludedCardRectsPt: [CGRect],
    scale: CGFloat,
    shadowPadPt: CGFloat = 6.0
) -> (meanLuma: Double, pixelCount: Int)? {
    guard let raw = extractCanonicalSRGBBytes(from: image) else { return nil }
    let w = raw.width
    let h = raw.height
    let scaledExcluded: [CGRect] = excludedCardRectsPt.map { r in
        CGRect(
            x: (r.minX - shadowPadPt) * scale,
            y: (r.minY - shadowPadPt) * scale,
            width: (r.width + shadowPadPt * 2.0) * scale,
            height: (r.height + shadowPadPt * 2.0) * scale
        )
    }

    let bpr = w * 4
    let step = 2
    var sumLuma: Double = 0.0
    var count: Int = 0
    raw.bytes.withUnsafeBufferPointer { buf in
        var y = 0
        while y < h {
            let yf = CGFloat(y) + 0.5
            let rowOff = y * bpr
            var x = 0
            while x < w {
                let xf = CGFloat(x) + 0.5
                var insideCard = false
                for rect in scaledExcluded {
                    if xf >= rect.minX && xf <= rect.maxX && yf >= rect.minY && yf <= rect.maxY {
                        insideCard = true
                        break
                    }
                }
                if !insideCard {
                    let off = rowOff + x * 4
                    let r = Double(buf[off]) / 255.0
                    let g = Double(buf[off + 1]) / 255.0
                    let b = Double(buf[off + 2]) / 255.0
                    sumLuma += 0.2126 * r + 0.7152 * g + 0.0722 * b
                    count += 1
                }
                x += step
            }
            y += step
        }
    }

    // Fallback: sample outer 6pt border ring if cards cover 100% of interior.
    if count == 0 {
        let borderPx = max(2, Int((6.0 * scale).rounded()))
        raw.bytes.withUnsafeBufferPointer { buf in
            for y in 0..<h {
                let rowOff = y * bpr
                let isVertEdge = (y < borderPx || y >= h - borderPx)
                for x in 0..<w {
                    if !isVertEdge && x >= borderPx && x < w - borderPx { continue }
                    let off = rowOff + x * 4
                    let r = Double(buf[off]) / 255.0
                    let g = Double(buf[off + 1]) / 255.0
                    let b = Double(buf[off + 2]) / 255.0
                    sumLuma += 0.2126 * r + 0.7152 * g + 0.0722 * b
                    count += 1
                }
            }
        }
    }
    guard count > 0 else { return nil }
    return (sumLuma / Double(count), count)
}

// MARK: - Offscreen Window & Deterministic Capture Helpers (Zero Focus Stealing, Zero TCC)

private final class VisualMatrixOffscreenWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
private func makeVisualMatrixOffscreenWindow(
    width: CGFloat,
    height: CGFloat,
    styleMask: NSWindow.StyleMask = [.borderless],
    isDark: Bool
) -> VisualMatrixOffscreenWindow {
    E2EProbeUtil.ensureHeadlessAppKit()
    let win = VisualMatrixOffscreenWindow(
        contentRect: NSRect(x: -20000, y: -20000, width: width, height: height),
        styleMask: styleMask,
        backing: .buffered,
        defer: false
    )
    win.isReleasedWhenClosed = false
    win.collectionBehavior = [.transient, .ignoresCycle]
    win.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
    win.setFrameOrigin(NSPoint(x: -20000, y: -20000))
    return win
}

@MainActor
private func teardownVisualMatrixOffscreenWindow(_ win: NSWindow) {
    win.contentViewController = nil
    win.contentView = nil
    win.orderOut(nil)
}

@MainActor
private func captureViewDeterministicCGImage(
    view: NSView,
    window: NSWindow,
    isDark: Bool,
    scale: CGFloat = 2.0
) -> CGImage? {
    let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua) ?? NSAppearance.currentDrawing()
    window.appearance = appearance
    view.appearance = appearance

    let bounds = view.bounds
    guard bounds.width >= 2.0, bounds.height >= 2.0 else { return nil }

    var cachedRep: NSBitmapImageRep?
    appearance.performAsCurrentDrawingAppearance {
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        if let rep = view.bitmapImageRepForCachingDisplay(in: bounds) {
            view.cacheDisplay(in: bounds, to: rep)
            cachedRep = rep
        }
    }
    guard let rep = cachedRep else { return nil }

    let pxW = max(2, Int((bounds.width * scale).rounded()))
    let pxH = max(2, Int((bounds.height * scale).rounded()))
    guard let outRep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pxW,
        pixelsHigh: pxH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }
    outRep.size = bounds.size

    guard let nsCtx = NSGraphicsContext(bitmapImageRep: outRep) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    defer { NSGraphicsContext.restoreGraphicsState() }

    let bgVal: CGFloat = isDark ? (16.0 / 255.0) : (243.0 / 255.0)
    nsCtx.cgContext.setFillColor(NSColor(srgbRed: bgVal, green: bgVal, blue: bgVal, alpha: 1.0).cgColor)
    nsCtx.cgContext.fill(CGRect(origin: .zero, size: bounds.size))
    rep.draw(in: NSRect(origin: .zero, size: bounds.size))

    return outRep.cgImage
}

@discardableResult
private func writeCGImagePNG(_ image: CGImage, to url: URL) -> Bool {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        return false
    }
    CGImageDestinationAddImage(dest, image, nil)
    return CGImageDestinationFinalize(dest)
}

@MainActor
@discardableResult
private func writeGridContactSheet(
    title: String,
    rows: [(rowTitle: String, leftLabel: String, left: CGImage, rightLabel: String, right: CGImage)],
    maxCellWidthPx: Int = 960,
    to url: URL
) -> Bool {
    guard !rows.isEmpty else { return false }

    let pad: CGFloat = 16.0
    let titleBarH: CGFloat = 40.0
    let rowLabelH: CGFloat = 24.0
    let colGap: CGFloat = 14.0
    let rowGap: CGFloat = 16.0

    struct ScaledRow {
        let rowTitle: String
        let leftLabel: String
        let left: CGImage
        let rightLabel: String
        let right: CGImage
        let leftW: CGFloat
        let leftH: CGFloat
        let rightW: CGFloat
        let rightH: CGFloat
        var contentH: CGFloat { max(leftH, rightH) }
    }

    var scaledRows: [ScaledRow] = []
    var maxRowContentW: CGFloat = 640.0
    for r in rows {
        let lwRaw = CGFloat(r.left.width)
        let lhRaw = CGFloat(r.left.height)
        let rwRaw = CGFloat(r.right.width)
        let rhRaw = CGFloat(r.right.height)
        let lScale = lwRaw > CGFloat(maxCellWidthPx) ? (CGFloat(maxCellWidthPx) / lwRaw) : 1.0
        let rScale = rwRaw > CGFloat(maxCellWidthPx) ? (CGFloat(maxCellWidthPx) / rwRaw) : 1.0
        let lw = (lwRaw * lScale).rounded()
        let lh = (lhRaw * lScale).rounded()
        let rw = (rwRaw * rScale).rounded()
        let rh = (rhRaw * rScale).rounded()
        maxRowContentW = max(maxRowContentW, lw + colGap + rw)
        scaledRows.append(ScaledRow(
            rowTitle: r.rowTitle,
            leftLabel: r.leftLabel,
            left: r.left,
            rightLabel: r.rightLabel,
            right: r.right,
            leftW: lw,
            leftH: lh,
            rightW: rw,
            rightH: rh
        ))
    }

    let totalW = Int((pad * 2.0 + maxRowContentW).rounded())
    var totalHF: CGFloat = titleBarH + pad
    for (idx, r) in scaledRows.enumerated() {
        totalHF += rowLabelH + r.contentH + (idx + 1 < scaledRows.count ? rowGap : pad)
    }
    let totalH = max(64, Int(totalHF.rounded()))

    guard let outRep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: totalW,
        pixelsHigh: totalH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return false }
    outRep.size = NSSize(width: totalW, height: totalH)

    guard let nsCtx = NSGraphicsContext(bitmapImageRep: outRep) else { return false }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    defer { NSGraphicsContext.restoreGraphicsState() }

    let cg = nsCtx.cgContext
    // Dark neutral slate canvas behind contact-sheet frames so Light & Dark edges are unmistakably visible.
    cg.setFillColor(NSColor(srgbRed: 0.11, green: 0.115, blue: 0.125, alpha: 1.0).cgColor)
    cg.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))

    // Top title banner (AppKit NSGraphicsContext origin is bottom-left)
    let bannerRect = CGRect(x: 0, y: CGFloat(totalH) - titleBarH, width: CGFloat(totalW), height: titleBarH)
    cg.setFillColor(NSColor(srgbRed: 0.08, green: 0.085, blue: 0.095, alpha: 1.0).cgColor)
    cg.fill(bannerRect)

    let titleAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
        .foregroundColor: NSColor(srgbRed: 0.94, green: 0.95, blue: 0.97, alpha: 1.0),
    ]
    let subAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium),
        .foregroundColor: NSColor(srgbRed: 0.72, green: 0.76, blue: 0.82, alpha: 1.0),
    ]
    NSAttributedString(string: title, attributes: titleAttrs)
        .draw(at: NSPoint(x: pad, y: CGFloat(totalH) - titleBarH + 10.0))

    var cursorTopY = CGFloat(totalH) - titleBarH - pad
    for r in scaledRows {
        let labelY = cursorTopY - rowLabelH + 5.0
        let leftHeader = r.rowTitle.isEmpty ? r.leftLabel : "\(r.rowTitle) — \(r.leftLabel)"
        let rightHeader = r.rowTitle.isEmpty ? r.rightLabel : "\(r.rowTitle) — \(r.rightLabel)"
        NSAttributedString(string: leftHeader, attributes: subAttrs)
            .draw(at: NSPoint(x: pad, y: labelY))
        NSAttributedString(string: rightHeader, attributes: subAttrs)
            .draw(at: NSPoint(x: pad + r.leftW + colGap, y: labelY))

        let imgBottomY = cursorTopY - rowLabelH - r.contentH
        let leftRect = CGRect(x: pad, y: imgBottomY + (r.contentH - r.leftH), width: r.leftW, height: r.leftH)
        let rightRect = CGRect(x: pad + r.leftW + colGap, y: imgBottomY + (r.contentH - r.rightH), width: r.rightW, height: r.rightH)

        cg.interpolationQuality = .high
        cg.draw(r.left, in: leftRect)
        cg.draw(r.right, in: rightRect)

        cg.setStrokeColor(NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.18).cgColor)
        cg.setLineWidth(1.0)
        cg.stroke(leftRect.insetBy(dx: 0.5, dy: 0.5))
        cg.stroke(rightRect.insetBy(dx: 0.5, dy: 0.5))

        cursorTopY = imgBottomY - rowGap
    }

    guard let cgOut = outRep.cgImage else { return false }
    return writeCGImagePNG(cgOut, to: url)
}

@MainActor
@discardableResult
private func writeSideBySideContactSheet(
    title: String,
    leftLabel: String = "LIGHT (.aqua)",
    left: CGImage,
    rightLabel: String = "DARK (.darkAqua)",
    right: CGImage,
    maxCellWidthPx: Int = 960,
    to url: URL
) -> Bool {
    writeGridContactSheet(
        title: title,
        rows: [(rowTitle: "", leftLabel: leftLabel, left: left, rightLabel: rightLabel, right: right)],
        maxCellWidthPx: maxCellWidthPx,
        to: url
    )
}

/// Renders a crisp Light or Dark diagnostic status card CGImage (used for Surface 6 contract visual summary).
@MainActor
private func renderDiagnosticSummaryCardCGImage(
    heading: String,
    lines: [(label: String, passed: Bool, detail: String)],
    isDark: Bool,
    width: CGFloat = 540,
    height: CGFloat = 320,
    scale: CGFloat = 2.0
) -> CGImage? {
    let pxW = max(2, Int((width * scale).rounded()))
    let pxH = max(2, Int((height * scale).rounded()))
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pxW,
        pixelsHigh: pxH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }
    rep.size = NSSize(width: width, height: height)
    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    defer { NSGraphicsContext.restoreGraphicsState() }

    let cg = nsCtx.cgContext
    let bg = isDark
        ? NSColor(srgbRed: 16.0 / 255.0, green: 16.0 / 255.0, blue: 16.0 / 255.0, alpha: 1.0)
        : NSColor(srgbRed: 243.0 / 255.0, green: 243.0 / 255.0, blue: 243.0 / 255.0, alpha: 1.0)
    let cardBg = isDark
        ? NSColor(srgbRed: 0.14, green: 0.145, blue: 0.16, alpha: 1.0)
        : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    let fgPrimary = isDark
        ? NSColor(srgbRed: 0.94, green: 0.95, blue: 0.97, alpha: 1.0)
        : NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 1.0)
    let fgSecondary = isDark
        ? NSColor(srgbRed: 0.68, green: 0.71, blue: 0.76, alpha: 1.0)
        : NSColor(srgbRed: 0.36, green: 0.38, blue: 0.42, alpha: 1.0)

    cg.setFillColor(bg.cgColor)
    cg.fill(CGRect(x: 0, y: 0, width: width, height: height))

    let headAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
        .foregroundColor: fgPrimary,
    ]
    NSAttributedString(string: heading, attributes: headAttrs)
        .draw(at: NSPoint(x: 18, y: height - 34))

    var y = height - 56
    let rowH: CGFloat = 76
    for entry in lines {
        let box = CGRect(x: 16, y: y - rowH, width: width - 32, height: rowH - 8)
        let path = CGPath(roundedRect: box, cornerWidth: 10, cornerHeight: 10, transform: nil)
        cg.setFillColor(cardBg.cgColor)
        cg.addPath(path)
        cg.fillPath()

        let accent = entry.passed
            ? NSColor(srgbRed: 0.16, green: 0.72, blue: 0.38, alpha: 1.0)
            : NSColor(srgbRed: 0.90, green: 0.24, blue: 0.22, alpha: 1.0)
        cg.setStrokeColor(accent.withAlphaComponent(0.55).cgColor)
        cg.setLineWidth(1.0)
        cg.addPath(path)
        cg.strokePath()

        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .bold),
            .foregroundColor: accent,
        ]
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: fgPrimary,
        ]
        let detailAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular),
            .foregroundColor: fgSecondary,
        ]
        NSAttributedString(string: entry.passed ? "PASS" : "FAIL", attributes: badgeAttrs)
            .draw(at: NSPoint(x: box.minX + 12, y: box.maxY - 24))
        NSAttributedString(string: entry.label, attributes: labelAttrs)
            .draw(at: NSPoint(x: box.minX + 58, y: box.maxY - 25))
        NSAttributedString(string: entry.detail, attributes: detailAttrs)
            .draw(in: CGRect(x: box.minX + 12, y: box.minY + 8, width: box.width - 24, height: 32))
        y -= rowH
    }
    return rep.cgImage
}

// MARK: - Scroll-Aware Clipped Subview Auditor

/// Walks visible AppKit subviews rooted at `rootView` and detects subviews protruding outside
/// window bounds (while cleanly respecting intentional vertical overflow inside `NSScrollView`
/// clip viewports and ignoring private AppKit backdrop/shadow/scroller chrome).
@MainActor
private func findClippedSubviews(in rootView: NSView, tolerance: CGFloat = 2.5) -> [String] {
    let rootBounds = rootView.bounds
    guard rootBounds.width >= 2.0, rootBounds.height >= 2.0 else { return [] }
    let allowedRoot = rootBounds.insetBy(dx: -tolerance, dy: -tolerance)
    var clipped: [String] = []

    struct ScrollClipContext {
        let clipRectInRoot: NSRect
        let allowsHorizontalScroll: Bool
    }

    func shouldSkipChrome(_ view: NSView) -> Bool {
        if view is NSScroller { return true }
        let name = String(describing: type(of: view))
        if name.hasPrefix("_")
            || name.contains("Backdrop")
            || name.contains("Pocket")
            || name.contains("Shadow")
            || name.contains("FocusRing")
            || name.contains("EffectView")
            || name.contains("GlassEffect")
        {
            return true
        }
        return false
    }

    func visit(_ view: NSView, scrollCtx: ScrollClipContext?) {
        guard !view.isHidden, view.alphaValue > 0.01 else { return }
        if shouldSkipChrome(view) { return }

        let b = view.bounds
        let hasArea = b.width >= 1.0 && b.height >= 1.0 && !b.isNull && !b.isInfinite
        if view !== rootView && hasArea {
            let rectInRoot = view.convert(b, to: rootView)
            let finite = rectInRoot.origin.x.isFinite && rectInRoot.origin.y.isFinite
                && rectInRoot.size.width.isFinite && rectInRoot.size.height.isFinite
            if finite {
                if let sc = scrollCtx {
                    // Inside a vertical NSScrollView, vertical overflow is expected; check horizontal clipping on leaf controls.
                    if !sc.allowsHorizontalScroll,
                       view is NSControl,
                       (rectInRoot.minX < sc.clipRectInRoot.minX - tolerance
                        || rectInRoot.maxX > sc.clipRectInRoot.maxX + tolerance)
                    {
                        let name = String(describing: type(of: view))
                        clipped.append(
                            "\(name) horiz-overflow x=[\(Int(rectInRoot.minX.rounded()))..\(Int(rectInRoot.maxX.rounded()))] vs clip=[\(Int(sc.clipRectInRoot.minX.rounded()))..\(Int(sc.clipRectInRoot.maxX.rounded()))]"
                        )
                    }
                } else {
                    let name = String(describing: type(of: view))
                    // macOS 26/27 SwiftUI NavigationSplitView intentionally extends its backing NSSplitView
                    // container vertically (~40pt) behind the titlebar safe area; skip the split chrome wrapper
                    // itself when horizontally flush while still checking every child view/control inside.
                    let isSplitTitlebarBleed = (view is NSSplitView
                        || name.contains("NavigationSplitRepresentable")
                        || (name == "NSView" && view.subviews.contains(where: { $0 is NSSplitView })))
                        && rectInRoot.minX >= allowedRoot.minX
                        && rectInRoot.maxX <= allowedRoot.maxX
                    if !isSplitTitlebarBleed,
                       (rectInRoot.minX < allowedRoot.minX
                        || rectInRoot.maxX > allowedRoot.maxX
                        || rectInRoot.minY < allowedRoot.minY
                        || rectInRoot.maxY > allowedRoot.maxY)
                    {
                        clipped.append(
                            "\(name) rect=(\(Int(rectInRoot.minX.rounded())),\(Int(rectInRoot.minY.rounded())),\(Int(rectInRoot.width.rounded()))x\(Int(rectInRoot.height.rounded()))) vs root=(\(Int(rootBounds.width.rounded()))x\(Int(rootBounds.height.rounded())))"
                        )
                    }
                }
            }
        }

        if let sv = view as? NSScrollView {
            let clipRect = sv.contentView.convert(sv.contentView.bounds, to: rootView)
            let nextCtx = ScrollClipContext(
                clipRectInRoot: clipRect,
                allowsHorizontalScroll: sv.hasHorizontalScroller
            )
            for sub in sv.subviews {
                if sub === sv.contentView {
                    for child in sub.subviews {
                        visit(child, scrollCtx: nextCtx)
                    }
                } else {
                    visit(sub, scrollCtx: scrollCtx)
                }
            }
            return
        }

        for sub in view.subviews {
            visit(sub, scrollCtx: scrollCtx)
        }
    }

    visit(rootView, scrollCtx: nil)
    return clipped
}

// MARK: - Synthetic Rich Image Generator & Shared Fixture

func writeStructuredSyntheticPNG(
    to url: URL,
    width: Int,
    height: Int,
    seed: Int
) -> Bool {
    let bpr = width * 4
    var bytes = [UInt8](repeating: 0, count: bpr * height)
    let r1 = UInt8(42 + (seed * 53) % 170)
    let g1 = UInt8(36 + (seed * 79) % 165)
    let b1 = UInt8(52 + (seed * 107) % 175)
    let r2 = UInt8(min(255, Int(r1) + 58))
    let g2 = UInt8(min(255, Int(g1) + 46))
    let b2 = UInt8(max(20, Int(b1) - 34))
    let accentR = UInt8(215 - (seed * 29) % 90)
    let accentG = UInt8(120 + (seed * 41) % 110)
    let accentB = UInt8(70 + (seed * 61) % 150)

    for y in 0..<height {
        let rowOff = y * bpr
        let ny = Double(y) / Double(max(1, height - 1))
        for x in 0..<width {
            let off = rowOff + x * 4
            let nx = Double(x) / Double(max(1, width - 1))
            let inBand = (nx > 0.14 && nx < 0.86 && ny > 0.56 && ny < 0.84)
            let inCircle = ((nx - 0.5) * (nx - 0.5) + (ny - 0.34) * (ny - 0.34)) < 0.045
            if inCircle {
                bytes[off] = accentR
                bytes[off + 1] = accentG
                bytes[off + 2] = accentB
                bytes[off + 3] = 255
            } else if inBand {
                bytes[off] = r2
                bytes[off + 1] = g2
                bytes[off + 2] = b2
                bytes[off + 3] = 255
            } else {
                let mix = 0.65 + 0.35 * ny
                bytes[off] = UInt8(min(255.0, Double(r1) * mix))
                bytes[off + 1] = UInt8(min(255.0, Double(g1) * mix))
                bytes[off + 2] = UInt8(min(255.0, Double(b1) * mix))
                bytes[off + 3] = 255
            }
        }
    }

    guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
          let provider = CGDataProvider(data: Data(bytes) as CFData),
          let cg = CGImage(
              width: width,
              height: height,
              bitsPerComponent: 8,
              bitsPerPixel: 32,
              bytesPerRow: bpr,
              space: cs,
              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
              provider: provider,
              decode: nil,
              shouldInterpolate: false,
              intent: .defaultIntent
          )
    else { return false }

    return writeCGImagePNG(cg, to: url)
}

@MainActor
final class VisualMatrixFixture {
    let tmpRoot: URL
    let libURL: URL
    let appState: AppState
    let lib: TroveLibraryHandle
    let firstRasterIdx: UInt32
    let firstRasterId: String

    private init(
        tmpRoot: URL,
        libURL: URL,
        appState: AppState,
        lib: TroveLibraryHandle,
        firstRasterIdx: UInt32,
        firstRasterId: String
    ) {
        self.tmpRoot = tmpRoot
        self.libURL = libURL
        self.appState = appState
        self.lib = lib
        self.firstRasterIdx = firstRasterIdx
        self.firstRasterId = firstRasterId
    }

    static func build(under tmpRoot: URL) async throws -> VisualMatrixFixture {
        let srcDir = tmpRoot.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)

        let dims: [(Int, Int)] = [
            (640, 480), (480, 640), (720, 420), (520, 520),
            (600, 400), (460, 620), (680, 440), (540, 540),
        ]
        var pathsA: [String] = []
        var pathsB: [String] = []
        for i in 0..<16 {
            let (w, h) = dims[i % dims.count]
            let url = srcDir.appendingPathComponent(String(format: "studio_frame_%02d.png", i))
            let ok = writeStructuredSyntheticPNG(to: url, width: w, height: h, seed: i + 3)
            try E2EProbeUtil.expect(ok, "Failed to generate synthetic PNG \(i)")
            if i < 8 {
                pathsA.append(url.path)
            } else {
                pathsB.append(url.path)
            }
        }

        let libURL = tmpRoot.appendingPathComponent("VisualMatrix20.trovelib", isDirectory: true)
        let createRes = TroveLibraryHandle.createManagedLibrary(path: libURL.path, name: "Visual Matrix Studio")
        try E2EProbeUtil.expect(
            (createRes?["status"] as? String) == "success",
            "createManagedLibrary failed: \(String(describing: createRes))"
        )

        // Use secondary session with HTTP ingest disabled so parallel worktrees never collide on port 8770.
        let st = AppState(isPrimaryWindowSession: false)
        st.isLiveUITestMode = true
        st.ingestManager.isPrimaryHTTPPortOwner = false
        st.ingestManager.shouldAutoStartHTTP = false
        st.openLibrary(path: libURL.path)

        let opened = await E2EProbeUtil.waitUntil(timeout: 8.0) {
            st.libHandle != nil && !st.isLoadingLibrary
        }
        guard opened, let lib = st.libHandle else {
            st.shutdownSession(synchronousCheckpoint: false)
            throw ProbeFailure("Failed to open VisualMatrix fixture library at \(libURL.path)")
        }

        let folderEditorial = E2EProbeUtil.createFolder(name: "Editorial", in: st)
        let folderMotion = E2EProbeUtil.createFolder(name: "Motion", in: st)
        _ = E2EProbeUtil.importFiles(pathsA, into: st, folderId: folderEditorial, tags: ["hero", "studio"])
        _ = E2EProbeUtil.importFiles(pathsB, into: st, folderId: folderMotion, tags: ["lighting", "color"])

        for v in 0..<4 {
            if v % 2 == 0 {
                _ = lib.runAction(
                    name: "virtual.create",
                    params: [
                        "payload_kind": "prompt_template",
                        "name": "Key Light Prompt \(v + 1)",
                        "body_text": "# Double-Scrim Editorial Key\nSoft overhead wrap with negative fill black flags.",
                        "star": 4,
                        "force": true,
                    ],
                    dryRun: false,
                    journalDir: st.journalDir
                )
            } else {
                _ = lib.runAction(
                    name: "virtual.create",
                    params: [
                        "payload_kind": "palette",
                        "name": "Color Grade Swatch \(v + 1)",
                        "body_json": ["colors": ["#1E2D3D", "#3B6978", "#84A9AC", "#E4E3E3", "#C85A32"]],
                        "star": 5,
                        "force": true,
                    ],
                    dryRun: false,
                    journalDir: st.journalDir
                )
            }
        }

        st.refreshSummary()
        st.runQueryAndLayout()
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.08)

        var rasterIdx: UInt32 = 0
        var rasterId: String = ""
        let total = max(0, st.matchedTotal)
        for i in 0..<total {
            let idx = UInt32(i)
            if let brief = lib.itemBrief(itemIdx: idx),
               brief.ext.lowercased() == "png"
            {
                rasterIdx = idx
                rasterId = brief.id
                break
            }
        }
        if rasterId.isEmpty {
            rasterId = lib.itemId(itemIdx: 0) ?? ""
        }
        try E2EProbeUtil.expect(total >= 16 && !rasterId.isEmpty, "Fixture library has insufficient assets (total=\(total))")

        return VisualMatrixFixture(
            tmpRoot: tmpRoot,
            libURL: libURL,
            appState: st,
            lib: lib,
            firstRasterIdx: rasterIdx,
            firstRasterId: rasterId
        )
    }

    func teardown() {
        appState.cloudStatusRefreshTask?.cancel()
        appState.closeLightbox()
        appState.shutdownSession(synchronousCheckpoint: false)
    }
}

// MARK: - Surface 1: Main Wall (Light + Dark Offscreen Metal Readback)

@MainActor
private func runWallSurface(fixture: VisualMatrixFixture, outDir: URL) async -> VisualMatrixSurfaceReport {
    let t0 = CFAbsoluteTimeGetCurrent()
    let st = fixture.appState
    let lib = fixture.lib
    let widthPt = 960
    let heightPt = 600
    let scale: CGFloat = 1.0

    guard let dev = TroveMetalCapabilities.sharedDevice ?? MTLCreateSystemDefaultDevice() else {
        return VisualMatrixSurfaceReport(
            id: VisualMatrixSurface.wall.rawValue,
            title: VisualMatrixSurface.wall.title,
            passed: false,
            durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
            contactSheet: nil,
            detail: "Metal device unavailable",
            invariants: [VisualInvariantCheck(name: "metal_device_available", passed: false, actual: false, threshold: "== true")],
            metrics: [:]
        )
    }

    let wall = MetalWallHostView(appState: st, pipeline: st.mediaPipeline)
    wall.frame = NSRect(x: 0, y: 0, width: widthPt, height: heightPt)
    wall.appearance = NSAppearance(named: .aqua)
    st.wallView = wall

    let win = makeVisualMatrixOffscreenWindow(width: CGFloat(widthPt), height: CGFloat(heightPt), styleMask: [.titled, .resizable], isDark: false)
    win.contentView = wall
    win.orderBack(nil)
    wall.layoutSubtreeIfNeeded()
    wall.suppressAutoDisplayLink = true
    wall.teardownDisplayLink()

    defer {
        wall.teardownForRemoval()
        st.wallView = nil
        teardownVisualMatrixOffscreenWindow(win)
    }

    let desc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm_srgb,
        width: widthPt,
        height: heightPt,
        mipmapped: false
    )
    desc.usage = [.renderTarget, .shaderRead]
    desc.storageMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: dev)

    guard let targetTex = dev.makeTexture(descriptor: desc),
          let renderer = wall.renderer,
          let pipeline = wall.mediaPipeline
    else {
        return VisualMatrixSurfaceReport(
            id: VisualMatrixSurface.wall.rawValue,
            title: VisualMatrixSurface.wall.title,
            passed: false,
            durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
            contactSheet: nil,
            detail: "Failed to initialize Metal offscreen target/renderer/pipeline",
            invariants: [VisualInvariantCheck(name: "metal_renderer_ready", passed: false, actual: false, threshold: "== true")],
            metrics: [:]
        )
    }

    renderer.enableVisualAudit = true
    pipeline.bindLibrary(lib, libPath: fixture.libURL.path, clearDiskCache: false)
    st.displayOptions.layoutMode = .justified
    st.displayOptions.enableAnimations = false
    st.viewportWidth = Float(widthPt)
    let gx = Float(st.displayOptions.gapX)
    let cw = MetalWallHostView.cardWidthForExactCols(4, vw: Float(widthPt), gx: gx)
    st.displayOptions.cardWidth = Double(cw)
    if let built = st.computeLayoutDirect(viewportWidth: Float(widthPt), cardWidth: cw) {
        st.layoutHandle = built
        st.layoutCols = built.cols
        wall.zoomSession = nil
        wall.clearZoomResiduals()
        wall.clearAnimatedRects()
        wall.lastLayoutIdentity = ObjectIdentifier(built)
        wall.liveCardWidth = cw
        wall.syncDocumentSize()
        let (minY, _) = wall.scrollYBounds64(forContentHeight64: built.totalHeight64)
        wall.setScrollY64(minY)
        wall.overlayChromeAlpha = 1.0
    }

    @MainActor
    func renderOffscreenWall(isDark: Bool, captureImage: Bool) -> (image: CGImage?, cardRects: [CGRect], blankCards: Int) {
        let app = NSAppearance(named: isDark ? .darkAqua : .aqua)
        win.appearance = app
        wall.appearance = app

        renderer.beginFrameWait()
        guard let cb = renderer.commandQueue.makeCommandBuffer() else {
            renderer.cancelFrameWait()
            return (nil, [], 0)
        }
        let fSeq = renderer.nextFrameNumber()
        let ringSlot = renderer.activeRingSlot
        let doneSeq = renderer.completedFrameNumber
        let vpSize = CGSize(width: widthPt, height: heightPt)
        let nowT = CACurrentMediaTime()

        renderer.activeTargetPixelFormat = .bgra8Unorm_srgb
        renderer.activeEDRHeadroom = 1.0

        if let curLay = wall.activeLayout {
            wall.prepareNormalWallOverlaysBeforeBlit(
                renderer: renderer,
                layout: curLay,
                scrollY64: wall.currentScrollY64,
                viewportSize: vpSize,
                scale: scale,
                options: st.displayOptions,
                isDark: isDark,
                lib: lib,
                frameSeq: fSeq
            )
        } else {
            renderer.beginOverlayChromeCollection()
        }

        renderer.configureL0Sampler(lodMaxClamp: pipeline.l0LodMaxClamp)
        pipeline.encodeFrameUploadsAndSync(
            commandBuffer: cb,
            ringSlot: ringSlot,
            currentFrame: fSeq,
            completedFrame: doneSeq,
            skipHeavyUploads: false
        )
        wall.textAtlas?.encodePendingUploads(
            commandBuffer: cb,
            ringSlot: ringSlot,
            completedFrame: doneSeq
        )

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targetTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MetalWallRenderer.linearClearColor(isDark: isDark)

        let preparedZoomComp = wall.encodeZoomOffscreenTopLayerIfNeeded(
            commandBuffer: cb,
            targetTexture: targetTex,
            renderer: renderer,
            pipeline: pipeline,
            renderViewportSize: vpSize,
            visibleViewportSize: vpSize,
            scale: scale,
            nowT: nowT,
            ringSlot: ringSlot,
            updateSideEffects: true
        )
        if let enc = cb.makeRenderCommandEncoder(descriptor: pass) {
            renderer.signalFrameCompletion(commandBuffer: cb, frameNumber: fSeq)
            _ = wall.encodeWallPass(
                encoder: enc,
                renderer: renderer,
                pipeline: pipeline,
                renderViewportSize: vpSize,
                visibleViewportSize: vpSize,
                scale: scale,
                nowT: nowT,
                ringSlot: ringSlot,
                updateSideEffects: true,
                preparedZoomComposite: preparedZoomComp
            )
            enc.endEncoding()
        } else {
            renderer.signalFrameCompletion(commandBuffer: cb, frameNumber: fSeq)
        }

        if captureImage {
            TroveMetalCapabilities.synchronizeForCPUReadback(texture: targetTex, on: cb)
        }
        cb.commit()
        cb.waitUntilCompleted()

        var rects: [CGRect] = []
        if let lay = wall.activeLayout {
            let sy64 = wall.currentScrollY64
            let vwF = Float(widthPt)
            let vhF = Float(heightPt)
            lay.forEachVisibleRectV4(minY: sy64 - 40.0, maxY: sy64 + Double(vhF) + 40.0) { _, r in
                let sy = Float(r.y - sy64)
                guard sy + r.h > 0 && sy < vhF && r.x + r.w > 0 && r.x < vwF else { return }
                rects.append(CGRect(x: CGFloat(r.x), y: CGFloat(sy), width: CGFloat(r.w), height: CGFloat(r.h)))
            }
        }

        let blankCards = renderer.lastFrameAudit.blankCards
        guard captureImage else { return (nil, rects, blankCards) }

        let bpr = widthPt * 4
        var bytes = Data(count: bpr * heightPt)
        bytes.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress {
                targetTex.getBytes(base, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, widthPt, heightPt), mipmapLevel: 0)
            }
        }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let cs = CGColorSpace(name: CGColorSpace.sRGB)
        else { return (nil, rects, blankCards) }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        let cg = CGImage(
            width: widthPt,
            height: heightPt,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bpr,
            space: cs,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
        return (cg, rects, blankCards)
    }

    // Pre-warm decoded L1/L2 textures so visible cards render crisply before Light/Dark capture.
    for _ in 0..<60 {
        let warm = renderOffscreenWall(isDark: false, captureImage: false)
        try? await Task.sleep(nanoseconds: 15_000_000)
        if !warm.cardRects.isEmpty && warm.blankCards == 0 { break }
    }

    let lightRes = renderOffscreenWall(isDark: false, captureImage: true)
    let darkRes = renderOffscreenWall(isDark: true, captureImage: true)

    guard let lightCG = lightRes.image,
          let darkCG = darkRes.image,
          let lightStats = computePixelStats(from: lightCG, isDark: false),
          let darkStats = computePixelStats(from: darkCG, isDark: true),
          let lightCanvas = computeCanvasMeanLuma(from: lightCG, excludedCardRectsPt: lightRes.cardRects, scale: scale),
          let darkCanvas = computeCanvasMeanLuma(from: darkCG, excludedCardRectsPt: darkRes.cardRects, scale: scale)
    else {
        return VisualMatrixSurfaceReport(
            id: VisualMatrixSurface.wall.rawValue,
            title: VisualMatrixSurface.wall.title,
            passed: false,
            durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
            contactSheet: nil,
            detail: "Offscreen Metal wall readback failed",
            invariants: [VisualInvariantCheck(name: "wall_readback_ok", passed: false, actual: false, threshold: "== true")],
            metrics: [:]
        )
    }

    let sheetName = "01_wall_light_dark.png"
    let sheetOk = writeSideBySideContactSheet(
        title: "Surface 1 · Main Wall (Metal Offscreen Readback) — Light vs Dark",
        leftLabel: String(format: "LIGHT (.aqua) · canvas=%.3f std=%.3f", lightCanvas.meanLuma, lightStats.lumaStdDev),
        left: lightCG,
        rightLabel: String(format: "DARK (.darkAqua) · canvas=%.3f std=%.3f", darkCanvas.meanLuma, darkStats.lumaStdDev),
        right: darkCG,
        to: outDir.appendingPathComponent(sheetName)
    )

    let canvasDelta = lightCanvas.meanLuma - darkCanvas.meanLuma
    let invariants: [VisualInvariantCheck] = [
        VisualInvariantCheck(name: "light_non_blank_stddev", passed: lightStats.lumaStdDev > 0.015, actual: round4(lightStats.lumaStdDev), threshold: "> 0.015"),
        VisualInvariantCheck(name: "dark_non_blank_stddev", passed: darkStats.lumaStdDev > 0.015, actual: round4(darkStats.lumaStdDev), threshold: "> 0.015"),
        VisualInvariantCheck(name: "dark_canvas_mean_luma", passed: darkCanvas.meanLuma < 0.20, actual: round4(darkCanvas.meanLuma), threshold: "< 0.20"),
        VisualInvariantCheck(name: "light_canvas_mean_luma", passed: lightCanvas.meanLuma > 0.80, actual: round4(lightCanvas.meanLuma), threshold: "> 0.80"),
        VisualInvariantCheck(name: "canvas_light_dark_delta", passed: canvasDelta > 0.60, actual: round4(canvasDelta), threshold: "> 0.60"),
        VisualInvariantCheck(name: "cards_rendered", passed: !lightRes.cardRects.isEmpty && !darkRes.cardRects.isEmpty, actual: lightRes.cardRects.count, threshold: "> 0"),
        VisualInvariantCheck(name: "contact_sheet_written", passed: sheetOk, actual: sheetOk, threshold: "== true"),
    ]
    let passed = invariants.allSatisfy(\.passed)
    let detail = String(
        format: "cards=%d (blank L=%d D=%d), canvasLuma L=%.3f D=%.3f (Δ=%.3f), stdDev L=%.3f D=%.3f",
        lightRes.cardRects.count, lightRes.blankCards, darkRes.blankCards,
        lightCanvas.meanLuma, darkCanvas.meanLuma, canvasDelta,
        lightStats.lumaStdDev, darkStats.lumaStdDev
    )
    return VisualMatrixSurfaceReport(
        id: VisualMatrixSurface.wall.rawValue,
        title: VisualMatrixSurface.wall.title,
        passed: passed,
        durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
        contactSheet: sheetOk ? sheetName : nil,
        detail: detail,
        invariants: invariants,
        metrics: [
            "visible_card_count": lightRes.cardRects.count,
            "light_blank_cards": lightRes.blankCards,
            "dark_blank_cards": darkRes.blankCards,
            "light_canvas_mean_luma": round4(lightCanvas.meanLuma),
            "dark_canvas_mean_luma": round4(darkCanvas.meanLuma),
            "canvas_pixel_count": lightCanvas.pixelCount,
            "light_full_frame": lightStats.toDict(),
            "dark_full_frame": darkStats.toDict(),
        ]
    )
}

// MARK: - Surface 2: Toolbar Search Bar (Empty vs Populated + Clear Button)

@MainActor
private final class VisualMatrixViewRefBox {
    weak var view: NSView?
}

private struct VisualMatrixFrameAnchor: NSViewRepresentable {
    let box: VisualMatrixViewRefBox

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        box.view = v
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }
}

@MainActor
private final class VisualMatrixSearchHarnessState: ObservableObject {
    @Published var text: String = ""
    @Published var isSemantic: Bool = false
}

/// Exact structural mirror of `ToolbarGlassSearchBar` hosting the real production
/// `TroveBorderlessSearchInput` (`VerticallyCenteredTextFieldCell`) and fixed trailing controls
/// so optical centering and intra-capsule sibling `dx` are measured at sub-point precision.
private struct VisualMatrixSearchBarHarnessView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @ObservedObject var state: VisualMatrixSearchHarnessState
    let capsuleAnchor: VisualMatrixViewRefBox
    let clearAnchor: VisualMatrixViewRefBox
    let filterAnchor: VisualMatrixViewRefBox
    let semanticAnchor: VisualMatrixViewRefBox

    var body: some View {
        let ink = TroveGlassTokens.searchChromeInk(colorScheme, colorSchemeContrast)
        ZStack {
            TroveGlassTokens.canvasBackground
            HStack(spacing: 6) {
                Image(systemName: state.isSemantic ? "sparkle.magnifyingglass" : "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(state.isSemantic ? Color.accentColor : ink)
                    .frame(width: 18, height: 18)

                HStack(spacing: 4) {
                    TroveBorderlessSearchInput(
                        text: $state.text,
                        placeholder: TroveL10n.t("search.placeholder.keyword", fallback: "搜索素材、标签或文字…"),
                        font: .systemFont(ofSize: 13, weight: .regular),
                        onSubmit: {}
                    )
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

                    if !state.text.isEmpty {
                        Button {
                            state.text = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13.5, weight: .regular))
                                .foregroundStyle(ink)
                                .frame(width: 18, height: 18)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .background(VisualMatrixFrameAnchor(box: clearAnchor))
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

                Button {} label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(ink)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .background(VisualMatrixFrameAnchor(box: filterAnchor))

                Button {} label: {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .font(.callout.weight(.semibold))
                        Text(TroveL10n.t("search.semantic_badge", fallback: "语义"))
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(ink)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(Capsule())
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .fixedSize()
                .background(VisualMatrixFrameAnchor(box: semanticAnchor))
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .frame(width: TroveGlassTokens.toolbarSearchIdealWidth, height: TroveGlassTokens.toolbarPillHeight)
            .troveGlassCapsule(interactive: true)
            .background(VisualMatrixFrameAnchor(box: capsuleAnchor))
        }
        .frame(width: 360, height: 76)
    }
}

@MainActor
private func runToolbarSearchSurface(fixture: VisualMatrixFixture, outDir: URL) async -> VisualMatrixSurfaceReport {
    let t0 = CFAbsoluteTimeGetCurrent()
    let harnessW: CGFloat = 360
    let harnessH: CGFloat = 76
    let scale: CGFloat = 2.0

    struct SearchGeometrySample {
        let hasCenteredCell: Bool
        let cellCenterDeltaPt: Double
        let capsuleCenterDeltaPt: Double
        let filterMinX: Double
        let semanticMinX: Double
        let clearVisible: Bool
        let fieldRectHeightPt: Double
        let drawRectHeightPt: Double
        let image: CGImage?
    }

    @MainActor
    func measureHarness(isDark: Bool) async -> (empty: SearchGeometrySample, populated: SearchGeometrySample, restored: SearchGeometrySample) {
        let state = VisualMatrixSearchHarnessState()
        let capsuleBox = VisualMatrixViewRefBox()
        let clearBox = VisualMatrixViewRefBox()
        let filterBox = VisualMatrixViewRefBox()
        let semanticBox = VisualMatrixViewRefBox()

        let root = VisualMatrixSearchBarHarnessView(
            state: state,
            capsuleAnchor: capsuleBox,
            clearAnchor: clearBox,
            filterAnchor: filterBox,
            semanticAnchor: semanticBox
        )
        .environment(\.colorScheme, isDark ? .dark : .light)

        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(x: 0, y: 0, width: harnessW, height: harnessH)
        let win = makeVisualMatrixOffscreenWindow(width: harnessW, height: harnessH, isDark: isDark)
        win.contentView = hosting
        defer { teardownVisualMatrixOffscreenWindow(win) }

        @MainActor
        func sampleCurrent(capture: Bool) async -> SearchGeometrySample {
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.06)
            hosting.layoutSubtreeIfNeeded()
            win.displayIfNeeded()
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.03)
            hosting.layoutSubtreeIfNeeded()

            let tf = E2EProbeUtil.findSubviews(ofType: TroveBorderlessSearchInput.BorderlessField.self, in: hosting).first
            let centeredCell = tf?.cell as? TroveBorderlessSearchInput.VerticallyCenteredTextFieldCell
            let hasCell = (centeredCell != nil)

            var cellDelta: Double = 999.0
            var capsuleDelta: Double = 999.0
            var fieldH: Double = 0.0
            var drawH: Double = 0.0

            if let tf, let cell = centeredCell {
                let b = tf.bounds
                let dRect = cell.drawingRect(forBounds: b)
                fieldH = Double(b.height)
                drawH = Double(dRect.height)
                cellDelta = Double(abs(dRect.midY - b.midY))
                if let cap = capsuleBox.view {
                    let drawInCap = tf.convert(dRect, to: cap)
                    capsuleDelta = Double(abs(drawInCap.midY - cap.bounds.midY))
                } else {
                    capsuleDelta = cellDelta
                }
            }

            let refView = capsuleBox.view ?? hosting
            let filterX = filterBox.view.map { Double($0.convert($0.bounds, to: refView).minX) } ?? -1.0
            let semanticX = semanticBox.view.map { Double($0.convert($0.bounds, to: refView).minX) } ?? -1.0
            let clearVis = (clearBox.view?.window != nil) && (clearBox.view?.isHiddenOrHasHiddenAncestor == false)
            let img = capture ? captureViewDeterministicCGImage(view: hosting, window: win, isDark: isDark, scale: scale) : nil

            return SearchGeometrySample(
                hasCenteredCell: hasCell,
                cellCenterDeltaPt: cellDelta,
                capsuleCenterDeltaPt: capsuleDelta,
                filterMinX: filterX,
                semanticMinX: semanticX,
                clearVisible: clearVis,
                fieldRectHeightPt: fieldH,
                drawRectHeightPt: drawH,
                image: img
            )
        }

        state.text = ""
        let empty = await sampleCurrent(capture: true)

        state.text = "studio lighting 4k"
        let populated = await sampleCurrent(capture: true)

        state.text = ""
        let restored = await sampleCurrent(capture: false)

        return (empty, populated, restored)
    }

    let lightSamples = await measureHarness(isDark: false)
    let darkSamples = await measureHarness(isDark: true)

    // Also probe the real production `ContentView` toolbar search bar in an offscreen unified window
    // when SwiftUI realizes `.principal` NSToolbarItem offscreen.
    var liveToolbarFound = false
    var liveToolbarHasCenteredCell = false
    var liveToolbarCenterDeltaPt: Double = 0.0
    var liveToolbarTrailingDxPt: Double = 0.0
    var liveToolbarTrailingFound = false

    do {
        let st = fixture.appState
        let savedSearch = st.searchText
        defer {
            st.searchText = savedSearch
            st.searchDebounceTask?.cancel()
            st.searchDebounceTask = nil
            st.runQueryAndLayout()
        }
        st.searchText = ""

        let hostVC = NSHostingController(rootView: ContentView(appState: st).environment(\.colorScheme, .light))
        let contentWin = makeVisualMatrixOffscreenWindow(
            width: 1180,
            height: 700,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            isDark: false
        )
        contentWin.toolbarStyle = .unified
        contentWin.titlebarSeparatorStyle = .none
        contentWin.contentViewController = hostVC
        contentWin.orderBack(nil)
        defer {
            st.wallView?.teardownForRemoval()
            st.wallView = nil
            teardownVisualMatrixOffscreenWindow(contentWin)
        }

        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.20)
        contentWin.contentView?.superview?.layoutSubtreeIfNeeded()
        contentWin.displayIfNeeded()

        let searchRoot = contentWin.contentView?.superview ?? contentWin.contentView
        var foundField: TroveBorderlessSearchInput.BorderlessField? = nil
        if let tb = contentWin.toolbar {
            for item in tb.items {
                if let iv = item.view,
                   let tf = E2EProbeUtil.findSubviews(ofType: TroveBorderlessSearchInput.BorderlessField.self, in: iv).first
                {
                    foundField = tf
                    break
                }
            }
        }
        if foundField == nil, let sr = searchRoot {
            foundField = E2EProbeUtil.findSubviews(ofType: TroveBorderlessSearchInput.BorderlessField.self, in: sr).first
        }

        if let tf = foundField {
            liveToolbarFound = true
            let cell = tf.cell as? TroveBorderlessSearchInput.VerticallyCenteredTextFieldCell
            liveToolbarHasCenteredCell = (cell != nil)
            if let cell {
                let d0 = cell.drawingRect(forBounds: tf.bounds)
                let delta0 = Double(abs(d0.midY - tf.bounds.midY))

                let trailingSeg = searchRoot.flatMap {
                    E2EProbeUtil.findSubviews(ofType: NSSegmentedControl.self, in: $0).first(where: { seg in
                        seg.convert(seg.bounds, to: nil).minX > tf.convert(tf.bounds, to: nil).maxX - 4.0
                    })
                }
                let segX0 = trailingSeg.map { Double($0.convert($0.bounds, to: nil).minX) }

                st.searchText = "studio lighting 4k"
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.10)
                contentWin.contentView?.superview?.layoutSubtreeIfNeeded()
                let d1 = cell.drawingRect(forBounds: tf.bounds)
                let delta1 = Double(abs(d1.midY - tf.bounds.midY))
                let segX1 = trailingSeg.map { Double($0.convert($0.bounds, to: nil).minX) }

                st.searchText = ""
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.08)
                contentWin.contentView?.superview?.layoutSubtreeIfNeeded()
                let segX2 = trailingSeg.map { Double($0.convert($0.bounds, to: nil).minX) }

                liveToolbarCenterDeltaPt = max(delta0, delta1)
                if let x0 = segX0, let x1 = segX1, let x2 = segX2 {
                    liveToolbarTrailingFound = true
                    liveToolbarTrailingDxPt = max(abs(x1 - x0), abs(x2 - x0))
                }
            }
        }
    }

    let maxEmptyCenterDelta = max(lightSamples.empty.capsuleCenterDeltaPt, darkSamples.empty.capsuleCenterDeltaPt)
    let maxPopCenterDelta = max(lightSamples.populated.capsuleCenterDeltaPt, darkSamples.populated.capsuleCenterDeltaPt)
    let worstCenterDelta = liveToolbarFound
        ? max(maxEmptyCenterDelta, maxPopCenterDelta, liveToolbarCenterDeltaPt)
        : max(maxEmptyCenterDelta, maxPopCenterDelta)

    let lightFilterDx = max(
        abs(lightSamples.populated.filterMinX - lightSamples.empty.filterMinX),
        abs(lightSamples.restored.filterMinX - lightSamples.empty.filterMinX)
    )
    let darkFilterDx = max(
        abs(darkSamples.populated.filterMinX - darkSamples.empty.filterMinX),
        abs(darkSamples.restored.filterMinX - darkSamples.empty.filterMinX)
    )
    let maxFilterDx = max(lightFilterDx, darkFilterDx)

    let lightSemanticDx = max(
        abs(lightSamples.populated.semanticMinX - lightSamples.empty.semanticMinX),
        abs(lightSamples.restored.semanticMinX - lightSamples.empty.semanticMinX)
    )
    let darkSemanticDx = max(
        abs(darkSamples.populated.semanticMinX - darkSamples.empty.semanticMinX),
        abs(darkSamples.restored.semanticMinX - darkSamples.empty.semanticMinX)
    )
    let maxSemanticDx = max(lightSemanticDx, darkSemanticDx)
    let worstTrailingDx = liveToolbarTrailingFound
        ? max(maxFilterDx, maxSemanticDx, liveToolbarTrailingDxPt)
        : max(maxFilterDx, maxSemanticDx)

    let allCellsCentered = lightSamples.empty.hasCenteredCell
        && lightSamples.populated.hasCenteredCell
        && darkSamples.empty.hasCenteredCell
        && darkSamples.populated.hasCenteredCell
        && (!liveToolbarFound || liveToolbarHasCenteredCell)

    let clearToggledCleanly = !lightSamples.empty.clearVisible
        && lightSamples.populated.clearVisible
        && !lightSamples.restored.clearVisible
        && !darkSamples.empty.clearVisible
        && darkSamples.populated.clearVisible
        && !darkSamples.restored.clearVisible

    let sheetName = "02_toolbar_search_light_dark.png"
    var sheetOk = false
    var lightEmptyStd = 0.0
    var darkPopStd = 0.0
    if let le = lightSamples.empty.image,
       let de = darkSamples.empty.image,
       let lp = lightSamples.populated.image,
       let dp = darkSamples.populated.image
    {
        lightEmptyStd = computePixelStats(from: le, isDark: false)?.lumaStdDev ?? 0.0
        darkPopStd = computePixelStats(from: dp, isDark: true)?.lumaStdDev ?? 0.0
        sheetOk = writeGridContactSheet(
            title: "Surface 2 · Toolbar Search Bar (Empty vs Populated + Clear) — Light vs Dark",
            rows: [
                (rowTitle: "Empty", leftLabel: "LIGHT (.aqua)", left: le, rightLabel: "DARK (.darkAqua)", right: de),
                (rowTitle: "Populated + Clear", leftLabel: "LIGHT (.aqua)", left: lp, rightLabel: "DARK (.darkAqua)", right: dp),
            ],
            maxCellWidthPx: 720,
            to: outDir.appendingPathComponent(sheetName)
        )
    }

    let invariants: [VisualInvariantCheck] = [
        VisualInvariantCheck(name: "cell_is_vertically_centered", passed: allCellsCentered, actual: allCellsCentered, threshold: "== true"),
        VisualInvariantCheck(name: "vertical_center_delta_pt", passed: worstCenterDelta <= 1.0, actual: round3(worstCenterDelta), threshold: "<= 1.0 pt (tight <= 0.5 pt)"),
        VisualInvariantCheck(name: "clear_button_toggled_cleanly", passed: clearToggledCleanly, actual: clearToggledCleanly, threshold: "== true"),
        VisualInvariantCheck(name: "trailing_filter_dx_pt", passed: maxFilterDx <= 0.5, actual: round3(maxFilterDx), threshold: "<= 0.5 pt"),
        VisualInvariantCheck(name: "trailing_semantic_dx_pt", passed: maxSemanticDx <= 0.5, actual: round3(maxSemanticDx), threshold: "<= 0.5 pt"),
        VisualInvariantCheck(name: "trailing_sibling_dx_pt", passed: worstTrailingDx <= 0.5, actual: round3(worstTrailingDx), threshold: "<= 0.5 pt"),
        VisualInvariantCheck(name: "non_blank_renders", passed: lightEmptyStd > 0.01 && darkPopStd > 0.01, actual: round4(min(lightEmptyStd, darkPopStd)), threshold: "> 0.01"),
        VisualInvariantCheck(name: "contact_sheet_written", passed: sheetOk, actual: sheetOk, threshold: "== true"),
    ]
    let passed = invariants.allSatisfy(\.passed)
    let detail = String(
        format: "centerDelta=%.3f pt (tight<=0.5: %@), filterDx=%.3f pt, semanticDx=%.3f pt, liveToolbar=%@ (dx=%.3f pt)",
        worstCenterDelta,
        worstCenterDelta <= 0.5 ? "yes" : "no",
        maxFilterDx,
        maxSemanticDx,
        liveToolbarFound ? "verified" : "harness-only",
        liveToolbarTrailingDxPt
    )
    return VisualMatrixSurfaceReport(
        id: VisualMatrixSurface.toolbarSearch.rawValue,
        title: VisualMatrixSurface.toolbarSearch.title,
        passed: passed,
        durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
        contactSheet: sheetOk ? sheetName : nil,
        detail: detail,
        invariants: invariants,
        metrics: [
            "vertical_center_delta_pt": round3(worstCenterDelta),
            "meets_tight_center_target_0_5pt": worstCenterDelta <= 0.5,
            "empty_center_delta_pt": round3(maxEmptyCenterDelta),
            "populated_center_delta_pt": round3(maxPopCenterDelta),
            "trailing_filter_dx_pt": round3(maxFilterDx),
            "trailing_semantic_dx_pt": round3(maxSemanticDx),
            "trailing_sibling_dx_pt": round3(worstTrailingDx),
            "live_content_view_toolbar_verified": liveToolbarFound,
            "live_toolbar_center_delta_pt": round3(liveToolbarCenterDeltaPt),
            "live_toolbar_trailing_dx_pt": round3(liveToolbarTrailingDxPt),
            "field_height_pt": round3(lightSamples.empty.fieldRectHeightPt),
            "drawing_rect_height_pt": round3(lightSamples.empty.drawRectHeightPt),
        ]
    )
}

// MARK: - Surface 3: Sidebar + Inspector (Light + Dark)

@MainActor
private func runSidebarInspectorSurface(fixture: VisualMatrixFixture, outDir: URL) async -> VisualMatrixSurfaceReport {
    let t0 = CFAbsoluteTimeGetCurrent()
    let st = fixture.appState
    let sidebarW: CGFloat = 240
    let inspectorW: CGFloat = 300
    let totalW: CGFloat = sidebarW + 1 + inspectorW
    let totalH: CGFloat = 760
    let scale: CGFloat = 2.0

    // Opening the inspector enables the same lazy preview path as a visible window.
    let wasPresented = st.showInspector
    st.showInspector = true
    defer { st.showInspector = wasPresented }
    let target = fixture.firstRasterIdx
    st.handleItemClick(itemIdx: target, command: false, shift: false)
    let previewReady = await E2EProbeUtil.waitUntil(timeout: 2.0) {
        st.inspector.selectedItemIdx == target && st.inspector.selectedDetail != nil
            && st.inspector.previewLoadedForItemIdx == target && st.inspector.selectedImage != nil
    }
    await E2EProbeUtil.pumpMainRunLoop(seconds: 0.08)

    @MainActor
    func renderAppearance(isDark: Bool) async -> (image: CGImage?, clipped: [String]) {
        let root = HStack(spacing: 0) {
            SidebarView(appState: st)
                .frame(width: sidebarW, height: totalH, alignment: .topLeading)
            Divider()
            InspectorView(appState: st, inspector: st.inspector)
                .frame(width: inspectorW, height: totalH, alignment: .topLeading)
        }
        .frame(width: totalW, height: totalH, alignment: .topLeading)
        .background(TroveGlassTokens.canvasBackground)
        .environment(\.colorScheme, isDark ? .dark : .light)

        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(x: 0, y: 0, width: totalW, height: totalH)
        let win = makeVisualMatrixOffscreenWindow(width: totalW, height: totalH, isDark: isDark)
        win.contentView = hosting
        defer { teardownVisualMatrixOffscreenWindow(win) }

        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.12)
        hosting.layoutSubtreeIfNeeded()
        win.displayIfNeeded()
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)

        let clipped = findClippedSubviews(in: hosting)
        let img = captureViewDeterministicCGImage(view: hosting, window: win, isDark: isDark, scale: scale)
        return (img, clipped)
    }

    let lightRes = await renderAppearance(isDark: false)
    let darkRes = await renderAppearance(isDark: true)

    guard let lightCG = lightRes.image,
          let darkCG = darkRes.image,
          let lightFull = computePixelStats(from: lightCG, isDark: false),
          let darkFull = computePixelStats(from: darkCG, isDark: true),
          let sidebarLight = computePixelStats(from: lightCG, isDark: false, cropPx: CGRect(x: 0, y: 0, width: sidebarW * scale, height: totalH * scale)),
          let sidebarDark = computePixelStats(from: darkCG, isDark: true, cropPx: CGRect(x: 0, y: 0, width: sidebarW * scale, height: totalH * scale)),
          let inspectorLight = computePixelStats(from: lightCG, isDark: false, cropPx: CGRect(x: (sidebarW + 1) * scale, y: 0, width: inspectorW * scale, height: totalH * scale)),
          let inspectorDark = computePixelStats(from: darkCG, isDark: true, cropPx: CGRect(x: (sidebarW + 1) * scale, y: 0, width: inspectorW * scale, height: totalH * scale))
    else {
        return VisualMatrixSurfaceReport(
            id: VisualMatrixSurface.sidebarInspector.rawValue,
            title: VisualMatrixSurface.sidebarInspector.title,
            passed: false,
            durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
            contactSheet: nil,
            detail: "Failed to capture Sidebar + Inspector offscreen renders",
            invariants: [VisualInvariantCheck(name: "render_captured", passed: false, actual: false, threshold: "== true")],
            metrics: [:]
        )
    }

    let meanDelta = lightFull.meanLuma - darkFull.meanLuma
    let minContrast = min(
        sidebarLight.contrastRatio,
        sidebarDark.contrastRatio,
        inspectorLight.contrastRatio,
        inspectorDark.contrastRatio
    )
    let sheetName = "03_sidebar_inspector_light_dark.png"
    let sheetOk = writeSideBySideContactSheet(
        title: "Surface 3 · Sidebar + Inspector — Light vs Dark",
        leftLabel: String(format: "LIGHT (.aqua) · mean=%.3f CR=%.1f/%.1f", lightFull.meanLuma, sidebarLight.contrastRatio, inspectorLight.contrastRatio),
        left: lightCG,
        rightLabel: String(format: "DARK (.darkAqua) · mean=%.3f CR=%.1f/%.1f", darkFull.meanLuma, sidebarDark.contrastRatio, inspectorDark.contrastRatio),
        right: darkCG,
        to: outDir.appendingPathComponent(sheetName)
    )

    let invariants: [VisualInvariantCheck] = [
        VisualInvariantCheck(name: "selected_preview_loaded", passed: previewReady, actual: previewReady, threshold: "true"),
        VisualInvariantCheck(name: "light_non_blank_stddev", passed: lightFull.lumaStdDev > 0.015, actual: round4(lightFull.lumaStdDev), threshold: "> 0.015"),
        VisualInvariantCheck(name: "dark_non_blank_stddev", passed: darkFull.lumaStdDev > 0.015, actual: round4(darkFull.lumaStdDev), threshold: "> 0.015"),
        VisualInvariantCheck(name: "light_dark_mean_luma_delta", passed: meanDelta >= 0.35, actual: round4(meanDelta), threshold: ">= 0.35"),
        VisualInvariantCheck(name: "sidebar_light_contrast_ratio", passed: sidebarLight.contrastRatio >= 3.0, actual: round3(sidebarLight.contrastRatio), threshold: ">= 3.0"),
        VisualInvariantCheck(name: "sidebar_dark_contrast_ratio", passed: sidebarDark.contrastRatio >= 3.0, actual: round3(sidebarDark.contrastRatio), threshold: ">= 3.0"),
        VisualInvariantCheck(name: "inspector_light_contrast_ratio", passed: inspectorLight.contrastRatio >= 3.0, actual: round3(inspectorLight.contrastRatio), threshold: ">= 3.0"),
        VisualInvariantCheck(name: "inspector_dark_contrast_ratio", passed: inspectorDark.contrastRatio >= 3.0, actual: round3(inspectorDark.contrastRatio), threshold: ">= 3.0"),
        VisualInvariantCheck(name: "zero_clipped_subviews_light", passed: lightRes.clipped.isEmpty, actual: lightRes.clipped.count, threshold: "== 0"),
        VisualInvariantCheck(name: "zero_clipped_subviews_dark", passed: darkRes.clipped.isEmpty, actual: darkRes.clipped.count, threshold: "== 0"),
        VisualInvariantCheck(name: "contact_sheet_written", passed: sheetOk, actual: sheetOk, threshold: "== true"),
    ]
    let passed = invariants.allSatisfy(\.passed)
    let detail = String(
        format: "meanDelta=%.3f (L=%.3f D=%.3f), minCR=%.2f:1, clipped=(L:%d D:%d)",
        meanDelta, lightFull.meanLuma, darkFull.meanLuma, minContrast, lightRes.clipped.count, darkRes.clipped.count
    )
    return VisualMatrixSurfaceReport(
        id: VisualMatrixSurface.sidebarInspector.rawValue,
        title: VisualMatrixSurface.sidebarInspector.title,
        passed: passed,
        durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
        contactSheet: sheetOk ? sheetName : nil,
        detail: detail,
        invariants: invariants,
        metrics: [
            "light_dark_mean_luma_delta": round4(meanDelta),
            "light_full": lightFull.toDict(),
            "dark_full": darkFull.toDict(),
            "sidebar_light": sidebarLight.toDict(),
            "sidebar_dark": sidebarDark.toDict(),
            "inspector_light": inspectorLight.toDict(),
            "inspector_dark": inspectorDark.toDict(),
            "clipped_subviews_light": Array(lightRes.clipped.prefix(10)),
            "clipped_subviews_dark": Array(darkRes.clipped.prefix(10)),
        ]
    )
}

// MARK: - Surface 4: All 6 Settings Tabs (Light + Dark)

@MainActor
private func runSettingsTabsSurface(fixture: VisualMatrixFixture, outDir: URL) async -> VisualMatrixSurfaceReport {
    let t0 = CFAbsoluteTimeGetCurrent()
    let st = fixture.appState
    let savedTab = st.selectedSettingsTab
    defer {
        st.selectedSettingsTab = savedTab
        st.cloudStatusRefreshTask?.cancel()
    }

    let width: CGFloat = 820
    let height: CGFloat = 620
    let scale: CGFloat = 1.5
    let allTabs = SettingsTab.allCases

    var invariants: [VisualInvariantCheck] = [
        VisualInvariantCheck(name: "settings_tab_count", passed: allTabs.count == 6, actual: allTabs.count, threshold: "== 6"),
    ]
    var sheetRows: [(rowTitle: String, leftLabel: String, left: CGImage, rightLabel: String, right: CGImage)] = []
    var perTabMetrics: [String: Any] = [:]
    var passedTabs = 0

    for tab in allTabs {
        st.selectedSettingsTab = tab

        @MainActor
        func renderTab(isDark: Bool) async -> (image: CGImage?, clipped: [String]) {
            let root = TroveSettingsView(appState: st)
                .environment(\.colorScheme, isDark ? .dark : .light)
                .frame(width: width, height: height, alignment: .topLeading)
                .background(TroveGlassTokens.canvasBackground)

            let hosting = NSHostingView(rootView: root)
            hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let win = makeVisualMatrixOffscreenWindow(width: width, height: height, isDark: isDark)
            win.contentView = hosting
            defer { teardownVisualMatrixOffscreenWindow(win) }

            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.08)
            hosting.layoutSubtreeIfNeeded()
            win.displayIfNeeded()
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.03)

            let clipped = findClippedSubviews(in: hosting)
            let img = captureViewDeterministicCGImage(view: hosting, window: win, isDark: isDark, scale: scale)
            return (img, clipped)
        }

        let lRes = await renderTab(isDark: false)
        let dRes = await renderTab(isDark: true)

        guard let lCG = lRes.image,
              let dCG = dRes.image,
              let lStats = computePixelStats(from: lCG, isDark: false),
              let dStats = computePixelStats(from: dCG, isDark: true)
        else {
            invariants.append(VisualInvariantCheck(name: "tab_\(tab.rawValue)_rendered", passed: false, actual: false, threshold: "== true"))
            continue
        }

        let delta = lStats.meanLuma - dStats.meanLuma
        let tabChecks: [VisualInvariantCheck] = [
            VisualInvariantCheck(name: "tab_\(tab.rawValue)_light_non_blank", passed: lStats.lumaStdDev > 0.015, actual: round4(lStats.lumaStdDev), threshold: "> 0.015"),
            VisualInvariantCheck(name: "tab_\(tab.rawValue)_dark_non_blank", passed: dStats.lumaStdDev > 0.015, actual: round4(dStats.lumaStdDev), threshold: "> 0.015"),
            VisualInvariantCheck(name: "tab_\(tab.rawValue)_light_dark_delta", passed: delta >= 0.35, actual: round4(delta), threshold: ">= 0.35"),
            VisualInvariantCheck(name: "tab_\(tab.rawValue)_light_contrast", passed: lStats.contrastRatio >= 3.0, actual: round3(lStats.contrastRatio), threshold: ">= 3.0"),
            VisualInvariantCheck(name: "tab_\(tab.rawValue)_dark_contrast", passed: dStats.contrastRatio >= 3.0, actual: round3(dStats.contrastRatio), threshold: ">= 3.0"),
            VisualInvariantCheck(name: "tab_\(tab.rawValue)_zero_clipped", passed: lRes.clipped.isEmpty && dRes.clipped.isEmpty, actual: lRes.clipped.count + dRes.clipped.count, threshold: "== 0"),
        ]
        if tabChecks.allSatisfy(\.passed) {
            passedTabs += 1
        }
        invariants.append(contentsOf: tabChecks)

        perTabMetrics[tab.rawValue] = [
            "light_dark_delta": round4(delta),
            "light": lStats.toDict(),
            "dark": dStats.toDict(),
            "clipped_light": Array(lRes.clipped.prefix(5)),
            "clipped_dark": Array(dRes.clipped.prefix(5)),
        ]
        sheetRows.append((
            rowTitle: "Tab: \(tab.rawValue)",
            leftLabel: String(format: "LIGHT · mean=%.2f CR=%.1f", lStats.meanLuma, lStats.contrastRatio),
            left: lCG,
            rightLabel: String(format: "DARK · mean=%.2f CR=%.1f", dStats.meanLuma, dStats.contrastRatio),
            right: dCG
        ))
    }

    let sheetName = "04_settings_tabs_light_dark.png"
    let sheetOk = writeGridContactSheet(
        title: "Surface 4 · All 6 Settings Tabs — Light vs Dark",
        rows: sheetRows,
        maxCellWidthPx: 640,
        to: outDir.appendingPathComponent(sheetName)
    )
    invariants.append(VisualInvariantCheck(name: "contact_sheet_written", passed: sheetOk, actual: sheetOk, threshold: "== true"))

    let passed = invariants.allSatisfy(\.passed)
    let detail = "tabs_passed=\(passedTabs)/\(allTabs.count) (\(allTabs.map(\.rawValue).joined(separator: ",")))"
    return VisualMatrixSurfaceReport(
        id: VisualMatrixSurface.settings.rawValue,
        title: VisualMatrixSurface.settings.title,
        passed: passed,
        durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
        contactSheet: sheetOk ? sheetName : nil,
        detail: detail,
        invariants: invariants,
        metrics: [
            "tabs_total": allTabs.count,
            "tabs_passed": passedTabs,
            "tabs": perTabMetrics,
        ]
    )
}

// MARK: - Surface 5: View Options Popover

@MainActor
private func runViewOptionsSurface(fixture: VisualMatrixFixture, outDir: URL) async -> VisualMatrixSurfaceReport {
    let t0 = CFAbsoluteTimeGetCurrent()
    let st = fixture.appState
    let visibleScreenH = NSScreen.main?.visibleFrame.height ?? 800.0
    let maxAllowedH = max(420.0, visibleScreenH - 60.0)
    let scale: CGFloat = 2.0

    @MainActor
    func measurePopover(tab: ViewArrangeTab, isDark: Bool) async -> (size: CGSize, image: CGImage?, clipped: [String], selected: String?, layout: String?, fit: String?) {
        let root = ViewAndArrangePopoverView(
            appState: st, initialTab: tab, isSidebarVisible: true,
            showVisualTrailsDrawer: .constant(false), onRequestDeletePreset: { _ in }, onClose: {}
        )
            .background(TroveGlassTokens.canvasBackground)
            .environment(\.colorScheme, isDark ? .dark : .light)
        let hosting = NSHostingView(rootView: root)
        let win = makeVisualMatrixOffscreenWindow(width: 320, height: 640, isDark: isDark)
        win.contentView = hosting
        defer { teardownVisualMatrixOffscreenWindow(win) }

        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.08)
        hosting.layoutSubtreeIfNeeded()
        let fitted = hosting.fittingSize
        let w = max(304.0, ceil(fitted.width))
        let h = max(180.0, ceil(fitted.height))
        win.setContentSize(NSSize(width: w, height: h))
        hosting.frame = NSRect(x: 0, y: 0, width: w, height: h)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.05)
        hosting.layoutSubtreeIfNeeded()
        win.displayIfNeeded()

        let clipped = findClippedSubviews(in: hosting)
        let img = captureViewDeterministicCGImage(view: hosting, window: win, isDark: isDark, scale: scale)
        let controls = E2EProbeUtil.findSubviews(ofType: NSSegmentedControl.self, in: hosting)
        func selection(startingWith first: String) -> String? {
            guard let control = controls.first(where: { $0.label(forSegment: 0) == first }) else { return nil }
            return control.selectedSegment >= 0 ? control.label(forSegment: control.selectedSegment) : ""
        }
        return (CGSize(width: w, height: h), img, clipped, selection(startingWith: ViewArrangeTab.display.label),
                selection(startingWith: WallLayoutMode.masonry.label), selection(startingWith: GridFitMode.fit.label))
    }

    let previous = st.displayOptions
    defer {
        st.setLayoutMode(previous.layoutMode)
        st.updateDisplayOptions(previous, relayout: true)
    }
    var checks: [VisualInvariantCheck] = []
    var pages: [String: Any] = [:]
    var rows: [(rowTitle: String, leftLabel: String, left: CGImage, rightLabel: String, right: CGImage)] = []
    let cases = ViewArrangeTab.allCases.map { ($0, WallLayoutMode.justified) }
        + [(.display, WallLayoutMode.grid), (.display, .list), (.display, .masonry)]
    for (tab, mode) in cases {
        st.setLayoutMode(mode)
        if mode == .masonry { st.displayOptions.gapX = 11 }
        let name = tab == .display ? "layout_\(mode)" : tab.rawValue
        let light = await measurePopover(tab: tab, isDark: false)
        let dark = await measurePopover(tab: tab, isDark: true)
        guard let l = light.image, let d = dark.image,
              let ls = computePixelStats(from: l, isDark: false), let ds = computePixelStats(from: d, isDark: true)
        else {
            checks.append(VisualInvariantCheck(name: "\(name)_rendered", passed: false, actual: false, threshold: "true"))
            continue
        }
        let heights = [light.size.height, dark.size.height]
        let selected = [light.selected, dark.selected].compactMap { $0 }
        let clipped = light.clipped + dark.clipped
        let delta = ls.meanLuma - ds.meanLuma
        if tab == .display {
            let layouts = [light.layout, dark.layout].compactMap { $0 }
            let fits = [light.fit, dark.fit].compactMap { $0 }
            let expectedFit = mode == .grid ? [st.gridFitMode.label, st.gridFitMode.label] : []
            checks.append(VisualInvariantCheck(name: "\(name)_mode", passed: layouts == [mode.label, mode.label], actual: layouts, threshold: mode.label))
            checks.append(VisualInvariantCheck(name: "\(name)_fit", passed: fits == expectedFit, actual: fits, threshold: String(describing: expectedFit)))
        }
        checks.append(contentsOf: [
            VisualInvariantCheck(name: "\(name)_tab", passed: selected == [tab.label, tab.label], actual: selected, threshold: tab.label),
            VisualInvariantCheck(name: "\(name)_fits_screen", passed: heights.allSatisfy { $0 > 100 && $0 <= maxAllowedH }, actual: heights, threshold: "100…\(maxAllowedH) pt"),
            VisualInvariantCheck(name: "\(name)_zero_clipped", passed: clipped.isEmpty, actual: clipped.count, threshold: "== 0"),
            VisualInvariantCheck(name: "\(name)_non_blank", passed: min(ls.lumaStdDev, ds.lumaStdDev) > 0.015, actual: [ls.lumaStdDev, ds.lumaStdDev], threshold: "> 0.015"),
            VisualInvariantCheck(name: "\(name)_luma_delta", passed: delta >= 0.30, actual: round4(delta), threshold: ">= 0.30"),
            VisualInvariantCheck(name: "\(name)_contrast", passed: min(ls.contrastRatio, ds.contrastRatio) >= 3, actual: [ls.contrastRatio, ds.contrastRatio], threshold: ">= 3"),
        ])
        pages[name] = ["height_pt": heights, "light": ls.toDict(), "dark": ds.toDict(), "clipped": clipped]
        let title = tab == .display ? "\(tab.label) · \(mode.label)" : tab.label
        rows.append((title, "LIGHT · \(Int(light.size.height)) pt", l, "DARK · \(Int(dark.size.height)) pt", d))
    }
    let sheetName = "05_view_options_popover_light_dark.png"
    let sheetOK = writeGridContactSheet(
        title: "Surface 5 · View & Arrange — Light vs Dark", rows: rows,
        to: outDir.appendingPathComponent(sheetName)
    )
    checks.append(VisualInvariantCheck(name: "contact_sheet_written", passed: sheetOK, actual: sheetOK, threshold: "true"))
    return VisualMatrixSurfaceReport(
        id: VisualMatrixSurface.viewOptions.rawValue,
        title: VisualMatrixSurface.viewOptions.title,
        passed: checks.allSatisfy(\.passed),
        durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
        contactSheet: sheetOK ? sheetName : nil,
        detail: "Rendered \(pages.count)/\(cases.count) view and arrangement states in both appearances",
        invariants: checks,
        metrics: ["visible_screen_height_pt": visibleScreenH, "pages": pages]
    )
}

// MARK: - Surface 6: Synthetic Control-Click Context Menu Contract

private func makeSyntheticControlClickEvent(windowPoint: NSPoint, windowNumber: Int) -> NSEvent? {
    NSEvent.mouseEvent(
        with: .leftMouseDown,
        location: windowPoint,
        modifierFlags: [.control],
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: windowNumber,
        context: nil,
        eventNumber: 1,
        clickCount: 1,
        pressure: 1.0
    )
}

private func summarizeMenuTitles(_ menu: NSMenu?) -> [String] {
    guard let menu else { return [] }
    return menu.items
        .filter { !$0.isSeparatorItem && !$0.title.isEmpty }
        .prefix(6)
        .map(\.title)
}

@MainActor
private func runControlClickMenusSurface(fixture: VisualMatrixFixture, outDir: URL) async -> VisualMatrixSurfaceReport {
    let t0 = CFAbsoluteTimeGetCurrent()
    let st = fixture.appState

    // 1. WallDocumentView Control-Click Contract
    var wallMenuCount = 0
    var wallSelectedOnHit = false
    var wallMenuTitles: [String] = []
    do {
        let wallW: CGFloat = 960
        let wallH: CGFloat = 600
        let wall = MetalWallHostView(appState: st, pipeline: st.mediaPipeline)
        wall.frame = NSRect(x: 0, y: 0, width: wallW, height: wallH)
        st.wallView = wall
        let win = makeVisualMatrixOffscreenWindow(width: wallW, height: wallH, styleMask: [.titled, .resizable], isDark: false)
        win.contentView = wall
        win.orderBack(nil)
        wall.layoutSubtreeIfNeeded()
        wall.suppressAutoDisplayLink = true
        wall.teardownDisplayLink()
        defer {
            wall.teardownForRemoval()
            st.wallView = nil
            teardownVisualMatrixOffscreenWindow(win)
        }

        st.displayOptions.layoutMode = .justified
        st.viewportWidth = Float(wallW)
        let gx = Float(st.displayOptions.gapX)
        let cw = MetalWallHostView.cardWidthForExactCols(4, vw: Float(wallW), gx: gx)
        st.displayOptions.cardWidth = Double(cw)
        if let built = st.computeLayoutDirect(viewportWidth: Float(wallW), cardWidth: cw) {
            st.layoutHandle = built
            st.layoutCols = built.cols
            wall.lastLayoutIdentity = ObjectIdentifier(built)
            wall.liveCardWidth = cw
            wall.syncDocumentSize()
            let (minY, _) = wall.scrollYBounds64(forContentHeight64: built.totalHeight64)
            wall.setScrollY64(minY)
        }

        var targetDocPoint = NSPoint(x: 120, y: 120)
        if let lay = wall.activeLayout {
            let sy64 = wall.currentScrollY64
            var foundFirst = false
            lay.forEachVisibleRectV4(minY: sy64, maxY: sy64 + Double(wallH)) { _, r in
                if !foundFirst && r.w > 10 && r.h > 10 {
                    let cx = CGFloat(r.x) + CGFloat(r.w) * 0.5
                    let cy = CGFloat(r.y) + CGFloat(r.h) * 0.5
                    targetDocPoint = NSPoint(x: cx, y: cy)
                    foundFirst = true
                }
            }
        }

        st.clearSelection()
        let winPt = wall.documentView.convert(targetDocPoint, to: nil)
        if let ev = makeSyntheticControlClickEvent(windowPoint: winPt, windowNumber: win.windowNumber),
           let menu = wall.documentView.menu(for: ev)
        {
            wallMenuCount = menu.items.count
            wallSelectedOnHit = !st.selectedItemIndices.isEmpty
            wallMenuTitles = summarizeMenuTitles(menu)
        }
    }

    // 2. MetalAtlasHostView Control-Click Contract
    var atlasImageMenuCount = 0
    var atlasFrameMenuCount = 0
    var atlasMenuTitles: [String] = []
    do {
        let atlasW: CGFloat = 960
        let atlasH: CGFloat = 600
        let atlas = MetalAtlasHostView(appState: st, pipeline: st.mediaPipeline)
        atlas.frame = NSRect(x: 0, y: 0, width: atlasW, height: atlasH)
        let win = makeVisualMatrixOffscreenWindow(width: atlasW, height: atlasH, styleMask: [.titled, .resizable], isDark: false)
        win.contentView = atlas
        win.orderBack(nil)
        atlas.layoutSubtreeIfNeeded()
        defer { teardownVisualMatrixOffscreenWindow(win) }

        let nodes: [MoodboardNode] = [
            MoodboardNode(
                id: "vm_atlas_frame",
                itemId: "",
                x: 460,
                y: 80,
                w: 360,
                h: 260,
                zIndex: 0,
                note: "",
                kind: .frame,
                title: "Key Visuals"
            ),
            MoodboardNode(
                id: "vm_atlas_img",
                itemId: fixture.firstRasterId,
                x: 100,
                y: 100,
                w: 260,
                h: 200,
                zIndex: 1,
                note: "",
                kind: .image,
                title: ""
            ),
        ]
        atlas.updateContent(
            boardId: "visual_matrix_board",
            boardRevision: 1,
            nodes: nodes,
            edges: [],
            anchorNodeIds: [],
            dimMatchedNodeIds: nil,
            selectedNodeIds: [],
            isMarqueeMode: false,
            isWritable: true
        )
        atlas.executeCameraCommand(.setCamera(camX: 0.0, camY: 0.0, zoom: 1.0, animated: false))

        let imgWinPt = atlas.convert(NSPoint(x: 230, y: 200), to: nil)
        if let ev = makeSyntheticControlClickEvent(windowPoint: imgWinPt, windowNumber: win.windowNumber),
           let menu = atlas.menu(for: ev)
        {
            atlasImageMenuCount = menu.items.count
            atlasMenuTitles = summarizeMenuTitles(menu)
        }
        let frameWinPt = atlas.convert(NSPoint(x: 640, y: 210), to: nil)
        if let ev = makeSyntheticControlClickEvent(windowPoint: frameWinPt, windowNumber: win.windowNumber),
           let menu = atlas.menu(for: ev)
        {
            atlasFrameMenuCount = menu.items.count
        }
    }

    // 3. MetalMediaStageNSView Control-Click Contract (mounted inside real LightboxOverlayView)
    var stageViewFound = false
    var stageMenuCount = 0
    var stageMenuTitles: [String] = []
    do {
        let lbW: CGFloat = 960
        let lbH: CGFloat = 640
        st.openLightbox(itemIdx: fixture.firstRasterIdx)
        defer { st.closeLightbox() }

        let root = LightboxOverlayView(appState: st, itemIdx: fixture.firstRasterIdx)
            .frame(width: lbW, height: lbH)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(x: 0, y: 0, width: lbW, height: lbH)
        let win = makeVisualMatrixOffscreenWindow(width: lbW, height: lbH, styleMask: [.titled, .resizable], isDark: true)
        win.contentView = hosting
        win.orderBack(nil)
        defer { teardownVisualMatrixOffscreenWindow(win) }

        var stageView: MetalMediaStageNSView? = nil
        _ = await E2EProbeUtil.waitUntil(timeout: 2.5, pollInterval: 0.03) {
            hosting.layoutSubtreeIfNeeded()
            if let found = E2EProbeUtil.findSubviews(ofType: MetalMediaStageNSView.self, in: hosting).first,
               found.controller?.contextMenuBuilder != nil
            {
                stageView = found
                return true
            }
            return false
        }

        if let stage = stageView {
            stageViewFound = true
            let centerPt = NSPoint(x: stage.bounds.midX, y: stage.bounds.midY)
            let winPt = stage.convert(centerPt, to: nil)
            if let ev = makeSyntheticControlClickEvent(windowPoint: winPt, windowNumber: win.windowNumber),
               let menu = stage.menu(for: ev)
            {
                stageMenuCount = menu.items.count
                stageMenuTitles = summarizeMenuTitles(menu)
            }
        }
    }

    let wallOk = wallMenuCount > 0 && wallSelectedOnHit
    let atlasOk = atlasImageMenuCount > 0 && atlasFrameMenuCount > 0
    let stageOk = stageViewFound && stageMenuCount > 0

    let summaryRows: [(label: String, passed: Bool, detail: String)] = [
        (
            label: "WallDocumentView",
            passed: wallOk,
            detail: "items=\(wallMenuCount) selected=\(wallSelectedOnHit) · \(wallMenuTitles.prefix(4).joined(separator: " | "))"
        ),
        (
            label: "MetalAtlasHostView",
            passed: atlasOk,
            detail: "imgItems=\(atlasImageMenuCount) frameItems=\(atlasFrameMenuCount) · \(atlasMenuTitles.prefix(4).joined(separator: " | "))"
        ),
        (
            label: "MetalMediaStageNSView",
            passed: stageOk,
            detail: "mounted=\(stageViewFound) items=\(stageMenuCount) · \(stageMenuTitles.prefix(4).joined(separator: " | "))"
        ),
    ]
    let sheetName = "06_control_click_menus_light_dark.png"
    var sheetOk = false
    if let lightCard = renderDiagnosticSummaryCardCGImage(
        heading: "Control-Click Contract · LIGHT",
        lines: summaryRows,
        isDark: false
    ), let darkCard = renderDiagnosticSummaryCardCGImage(
        heading: "Control-Click Contract · DARK",
        lines: summaryRows,
        isDark: true
    ) {
        sheetOk = writeSideBySideContactSheet(
            title: "Surface 6 · Synthetic Control-Click Context Menu Contract",
            leftLabel: "LIGHT (.aqua)",
            left: lightCard,
            rightLabel: "DARK (.darkAqua)",
            right: darkCard,
            to: outDir.appendingPathComponent(sheetName)
        )
    }

    let invariants: [VisualInvariantCheck] = [
        VisualInvariantCheck(name: "wall_document_view_menu_non_empty", passed: wallMenuCount > 0, actual: wallMenuCount, threshold: "> 0"),
        VisualInvariantCheck(name: "wall_document_view_selects_hit_item", passed: wallSelectedOnHit, actual: wallSelectedOnHit, threshold: "== true"),
        VisualInvariantCheck(name: "metal_atlas_host_view_image_menu_non_empty", passed: atlasImageMenuCount > 0, actual: atlasImageMenuCount, threshold: "> 0"),
        VisualInvariantCheck(name: "metal_atlas_host_view_frame_menu_non_empty", passed: atlasFrameMenuCount > 0, actual: atlasFrameMenuCount, threshold: "> 0"),
        VisualInvariantCheck(name: "metal_media_stage_view_mounted", passed: stageViewFound, actual: stageViewFound, threshold: "== true"),
        VisualInvariantCheck(name: "metal_media_stage_view_menu_non_empty", passed: stageMenuCount > 0, actual: stageMenuCount, threshold: "> 0"),
        VisualInvariantCheck(name: "contact_sheet_written", passed: sheetOk, actual: sheetOk, threshold: "== true"),
    ]
    let passed = invariants.allSatisfy(\.passed)
    let detail = "WallDocumentView=\(wallMenuCount) items, MetalAtlasHostView=\(atlasImageMenuCount)/\(atlasFrameMenuCount) items, MetalMediaStageNSView=\(stageMenuCount) items"
    return VisualMatrixSurfaceReport(
        id: VisualMatrixSurface.controlClickMenus.rawValue,
        title: VisualMatrixSurface.controlClickMenus.title,
        passed: passed,
        durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
        contactSheet: sheetOk ? sheetName : nil,
        detail: detail,
        invariants: invariants,
        metrics: [
            "wall_menu_item_count": wallMenuCount,
            "wall_selected_on_hit": wallSelectedOnHit,
            "wall_sample_titles": wallMenuTitles,
            "atlas_image_menu_item_count": atlasImageMenuCount,
            "atlas_frame_menu_item_count": atlasFrameMenuCount,
            "atlas_sample_titles": atlasMenuTitles,
            "stage_view_mounted": stageViewFound,
            "stage_menu_item_count": stageMenuCount,
            "stage_sample_titles": stageMenuTitles,
        ]
    )
}

// MARK: - CLI Entry Point (`TroveVerify --visual-matrix`)

@MainActor
func runVisualMatrixCLI(surfacesFilter: [String]?, outDir: String?) async -> Int32 {
    let selectedSurfaces: [VisualMatrixSurface]
    if let rawFilter = surfacesFilter, !rawFilter.isEmpty {
        let resolved = VisualMatrixSurface.resolve(tokens: rawFilter)
        if !resolved.unknown.isEmpty {
            fputs(
                "[TroveVerify --visual-matrix] unknown surface(s): \(resolved.unknown.joined(separator: ", ")); valid surfaces: \(VisualMatrixSurface.canonicalListText)\n",
                stderr
            )
            return 2
        }
        if resolved.surfaces.isEmpty {
            fputs(
                "[TroveVerify --visual-matrix] --surfaces matched 0 surfaces; valid surfaces: \(VisualMatrixSurface.canonicalListText)\n",
                stderr
            )
            return 2
        }
        selectedSurfaces = resolved.surfaces
    } else {
        selectedSurfaces = VisualMatrixSurface.allCases
    }

    let resolvedOutURL: URL
    if let outDir, !outDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        resolvedOutURL = URL(fileURLWithPath: outDir, isDirectory: true)
    } else {
        resolvedOutURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("trove_visual_matrix_\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }
    do {
        try FileManager.default.createDirectory(at: resolvedOutURL, withIntermediateDirectories: true)
    } catch {
        fputs("[TroveVerify --visual-matrix] failed to create output directory \(resolvedOutURL.path): \(error.localizedDescription)\n", stderr)
        return 2
    }

    let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("trove_visual_matrix_work_\(ProcessInfo.processInfo.processIdentifier)_\(UUID().uuidString.prefix(8))", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    } catch {
        fputs("[TroveVerify --visual-matrix] failed to create temp workspace: \(error.localizedDescription)\n", stderr)
        return 2
    }
    defer { try? FileManager.default.removeItem(at: tmpRoot) }

    // Respect caller's TROVE_STATE_DIR if already set; otherwise isolate to a temp directory and restore on defer.
    let existingStateDir: String? = getenv("TROVE_STATE_DIR")
        .map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
        .flatMap { $0.isEmpty ? nil : $0 }
    let didSetStateDir = (existingStateDir == nil)
    if didSetStateDir {
        let isolatedState = tmpRoot.appendingPathComponent("state", isDirectory: true)
        try? FileManager.default.createDirectory(at: isolatedState, withIntermediateDirectories: true)
        setenv("TROVE_STATE_DIR", isolatedState.path, 1)
    }
    defer {
        if didSetStateDir {
            unsetenv("TROVE_STATE_DIR")
        }
    }

    E2EProbeUtil.ensureHeadlessAppKit()

    let tAll = CFAbsoluteTimeGetCurrent()
    let fixture: VisualMatrixFixture
    do {
        fixture = try await VisualMatrixFixture.build(under: tmpRoot)
    } catch {
        fputs("[TroveVerify --visual-matrix] fixture setup failed: \(error)\n", stderr)
        return 2
    }
    defer { fixture.teardown() }

    var reports: [VisualMatrixSurfaceReport] = []
    for surface in selectedSurfaces {
        switch surface {
        case .people:
            reports.append(await runPeopleSurface(root: tmpRoot, outDir: resolvedOutURL))
        case .wall:
            reports.append(await runWallSurface(fixture: fixture, outDir: resolvedOutURL))
        case .toolbarSearch:
            reports.append(await runToolbarSearchSurface(fixture: fixture, outDir: resolvedOutURL))
        case .sidebarInspector:
            reports.append(await runSidebarInspectorSurface(fixture: fixture, outDir: resolvedOutURL))
        case .settings:
            reports.append(await runSettingsTabsSurface(fixture: fixture, outDir: resolvedOutURL))
        case .viewOptions:
            reports.append(await runViewOptionsSurface(fixture: fixture, outDir: resolvedOutURL))
        case .controlClickMenus:
            reports.append(await runControlClickMenusSurface(fixture: fixture, outDir: resolvedOutURL))
        }
    }

    let totalMs = (CFAbsoluteTimeGetCurrent() - tAll) * 1000.0
    let passedCount = reports.filter(\.passed).count
    let failedCount = reports.count - passedCount
    let allPassed = !reports.isEmpty && failedCount == 0

    let jsonDoc: [String: Any] = [
        "passed": allPassed,
        "out_dir": resolvedOutURL.path,
        "selected_surfaces": selectedSurfaces.map(\.rawValue),
        "surface_count": reports.count,
        "passed_count": passedCount,
        "failed_count": failedCount,
        "total_duration_ms": round3(totalMs),
        "surfaces": reports.map { $0.toDict() },
    ]

    let jsonURL = resolvedOutURL.appendingPathComponent("visual_invariants.json")
    if let data = try? JSONSerialization.data(withJSONObject: jsonDoc, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: jsonURL, options: .atomic)
        if let text = String(data: data, encoding: .utf8) {
            print(text)
        }
    }

    if !allPassed {
        for r in reports where !r.passed {
            let failedInvs = r.invariants.filter { !$0.passed }.map { "\($0.name)=\($0.actual) (expected \($0.threshold))" }
            fputs("[VisualMatrix FAIL] \(r.id): \(failedInvs.joined(separator: "; "))\n", stderr)
        }
    }

    return allPassed ? 0 : 1
}

@MainActor
func renderWorkspaceControls(_ st: AppState, output: URL) async throws {
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let old = st.workbench.mode
    let density = st.workbench.comfortable
    defer {
        st.workbench.mode = old
        st.workbench.comfortable = density
    }
    for mode in WorkspaceMode.allCases {
        st.workbench.mode = mode
        for width in [960, 320, 340, 520, 620, 1024] {
            let compact = width == 340 || width == 1024
            st.workbench.comfortable = width != 960
            let w = CGFloat(width)
            let view = WorkspaceBar(appState: st)
                .frame(width: w, height: 60)
                .background(TroveGlassTokens.canvasBackground)
                .environment(\.colorScheme, compact ? .dark : .light)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: w, height: 60)
            let win = makeVisualMatrixOffscreenWindow(width: w, height: 60, isDark: compact)
            win.contentView = host
            defer { teardownVisualMatrixOffscreenWindow(win) }
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.07)
            host.layoutSubtreeIfNeeded()
            let image = try E2EProbeUtil.unwrap(captureViewDeterministicCGImage(view: host, window: win, isDark: compact), "work bar missing")
            try E2EProbeUtil.expect(findClippedSubviews(in: host).isEmpty, "clipped work bar: \(mode.rawValue), \(w)")
            try E2EProbeUtil.expect(mode.label != mode.rawValue, "missing workspace localization")
            let file = output.appendingPathComponent("\(mode.rawValue)-\(Int(w)).png")
            try E2EProbeUtil.expect(writeCGImagePNG(image, to: file), "cannot render \(file.lastPathComponent)")

            // The composited tab selection is absent from offscreen bitmaps. Exercise the native control.
            if width == 960 || width == 1024 {
                let tabs = try E2EProbeUtil.unwrap(
                    E2EProbeUtil.findSubviews(ofType: NSSegmentedControl.self, in: host).first,
                    "Missing workspace tabs at \(width)"
                )
                let labels = (0..<tabs.segmentCount).compactMap { tabs.label(forSegment: $0) }
                try E2EProbeUtil.expect(labels == WorkspaceMode.allCases.map(\.label), "Workspace tab labels: \(labels)")
                try E2EProbeUtil.expect(tabs.selectedSegment == WorkspaceMode.allCases.firstIndex(of: mode), "Selected workspace: \(mode.label)")
                if mode == .browse {
                    let origin = tabs.convert(tabs.bounds, to: host)
                    for (index, destination) in WorkspaceMode.allCases.enumerated().dropFirst() {
                        tabs.selectedSegment = index
                        tabs.sendAction(tabs.action, to: tabs.target)
                        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.08)
                        host.layoutSubtreeIfNeeded()
                        try E2EProbeUtil.expect(st.workbench.mode == destination, "Cannot switch to \(destination.label)")
                        let frame = tabs.convert(tabs.bounds, to: host)
                        try E2EProbeUtil.expect(frame == origin, "Workspace tabs moved for \(destination.label)")
                    }
                    st.workbench.mode = mode
                }
            }
        }
    }
    st.workbench.mode = old
    st.workbench.comfortable = density
    for dark in [false, true] {
        func capture<Surface: View>(_ title: String, _ width: CGFloat, _ height: CGFloat, _ surface: Surface) async throws {
            let label = title + (dark ? "-dark" : "-light")
            let view = surface
                .frame(width: width, height: height)
                .background(TroveGlassTokens.canvasBackground)
                .environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(x: 0, y: 0, width: width, height: height)
            let window = makeVisualMatrixOffscreenWindow(width: width, height: height, isDark: dark)
            window.contentView = host
            defer { teardownVisualMatrixOffscreenWindow(window) }
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.14)
            host.layoutSubtreeIfNeeded()
            // Offscreen bitmap capture omits the composited selection on macOS 27 tab pickers.
            // Inspect the selected label on the real control independently of its material.
            for picker in E2EProbeUtil.findSubviews(ofType: NSSegmentedControl.self, in: host)
                where picker.selectedSegment >= 0 && picker.image(forSegment: picker.selectedSegment) == nil {
                let text = picker.label(forSegment: picker.selectedSegment) ?? ""
                try E2EProbeUtil.expect(!text.isEmpty, "Unlabeled selection in \(label)")
                print("[workspace] \(label) selection \(text)")
            }
            let image = try E2EProbeUtil.unwrap(captureViewDeterministicCGImage(view: host, window: window, isDark: dark), label)
            try E2EProbeUtil.expect(writeCGImagePNG(image, to: output.appendingPathComponent(label + ".png")), label)
            let clipped = findClippedSubviews(in: host)
            try E2EProbeUtil.expect(clipped.isEmpty, "Clipping in \(label): \(clipped.prefix(4))")
        }
        let studio = StudioProjectSheet(app: st, store: st.workbench, reviews: st.review)
        try await capture("studio-project", dark ? 710 : 840, dark ? 440 : 540, studio)
        try await capture("sidebar-min", TroveGlassTokens.sidebarMinWidth, 760, SidebarView(appState: st))
        try await capture("inspector-empty", TroveGlassTokens.inspectorMinWidth, 640, InspectorView(appState: st, inspector: st.inspector))
        let filterState = st.filters
        for active in [false, true] {
            st.filters.clear()
            if active {
                st.filters.minRating = 4
                st.filters.excludedTags = ["hero"]
            }
            st.runQueryAndLayout()
            try E2EProbeUtil.expect((st.activeFilterChipCount > 0) == active, "filter fixture activity mismatch")
            for width: CGFloat in [320, 420, 640, 850, 1024] {
                let filter = CollapsibleFilterGlassBar(appState: st, availableWidth: width,
                    showSaveSmartFolderSheet: .constant(false), smartFolderDraftName: .constant(""))
                try await capture("filter-\(active ? "active" : "idle")-\(Int(width))", width, active ? 108 : 60, filter)
            }
        }
        st.showAdvancedFilterDrawer = true
        for width: CGFloat in [340, 850] {
            let filter = CollapsibleFilterGlassBar(appState: st, availableWidth: width,
                showSaveSmartFolderSheet: .constant(false), smartFolderDraftName: .constant(""))
            try await capture("advanced-\(Int(width))", width, 420, filter)
        }
        st.showAdvancedFilterDrawer = false
        st.filters = filterState
        st.runQueryAndLayout()
        try await capture("search-min", TroveGlassTokens.toolbarSearchMinWidth, 80, ToolbarGlassSearchBar(appState: st))
        try await capture("search", 380, 80, ToolbarGlassSearchBar(appState: st))
        try await capture("shortcuts", 740, 640, ShortcutCheatSheetOverlay(appState: st))
        try await capture("jump", 740, 640, QuickJumpOverlay(appState: st))
        let history = st.quickJumpRecentOrder
        st.quickJumpRecentOrder = ["work.review", "work.lists", "work.browse", "work.tasks"]
        st.quickJumpHistoryVersion &+= 1
        try await capture("jump-recent", 740, 640, QuickJumpOverlay(appState: st))
        st.quickJumpRecentOrder = history
        st.quickJumpHistoryVersion &+= 1
        try await capture("save", 520, 420, SaveQuerySheet(appState: st))
        try await capture("tags", 820, 610, TagManagerSheet(appState: st))
        try await capture("ontology", 620, 520, TagOntologySheet(appState: st))
        try await capture("rules", 720, 630, SmartRulesSheet(appState: st))
        let selection = st.selectedItemIndices
        let primary = st.primarySelectedIndex
        let query = try E2EProbeUtil.unwrap(st.queryHandle, "missing rename fixture")
        let items = (0..<min(5, query.total)).compactMap { query.itemIdx(at: $0) }
        try E2EProbeUtil.expect(!items.isEmpty, "empty rename fixture")
        let detail = try E2EProbeUtil.unwrap(st.libHandle?.itemDetailDict(itemIdx: items[0]), "missing metadata")
        InspectorMetadataClipboard.shared.capture(from: detail, triage: .none)
        defer { InspectorMetadataClipboard.shared.clear() }
        st.setSelection(Set(items), primary: items.first)
        try await capture("inspector-multiple", TroveGlassTokens.inspectorMinWidth, 740, InspectorView(appState: st, inspector: st.inspector))
        st.workbench.comfortable = true
        st.review.start(ids: st.selectedItemIds(), source: .selection, stage: .survey, hints: [:], meta: st.extendedMeta)
        for mode in [WorkspaceMode.review, .deliver] {
            st.workbench.mode = mode
            try await capture("\(mode.rawValue)-selection-320", 320, 60, WorkspaceBar(appState: st))
        }
        st.workbench.mode = old
        st.workbench.comfortable = density
        try await capture("jump-selection", 740, 640, QuickJumpOverlay(appState: st))
        try await capture("rename", 840, 610, BatchRenameSheet(appState: st))
        st.setSelection(Set(items.prefix(1)), primary: items.first)
        try await capture("inspector-single", TroveGlassTokens.inspectorMinWidth, 740, InspectorView(appState: st, inspector: st.inspector))
        st.setSelection(selection, primary: primary)
        try await capture("studio", 700, 600, AIStudioSheet(appState: st))
        try await capture("maintenance", 720, 640, LibraryMaintenanceSheet(appState: st))
    }
}

@MainActor
private func runPeopleSurface(root: URL, outDir: URL) async -> VisualMatrixSurfaceReport {
    let start = CFAbsoluteTimeGetCurrent()
    var captures = 0
    var problem: String?
    do {
        let fixture = try await VisualMatrixFixture.build(under: root.appendingPathComponent("people"))
        let state = fixture.appState
        defer { fixture.teardown() }
        try seedPeopleProbe(state, root: fixture.tmpRoot.appendingPathComponent("test-crops"))
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.25)
        state.dismissAllToasts()
        let live = ProcessInfo.processInfo.environment["TROVE_VERIFY_PEOPLE_WINDOW"] == "1"
        let previousPolicy = NSApp.activationPolicy()
        let previousAppearance = NSApp.appearance
        defer {
            NSApp.appearance = previousAppearance
            if live { NSApp.setActivationPolicy(previousPolicy) }
        }
        let store = state.peopleWorkspace
        let person = try E2EProbeUtil.unwrap(state.visiblePeopleCatalog.byID["p1"], "missing test person")
        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            state.showInspector = true
            state.setScope(.people)
            store.portraits = PeopleSelection()
            state.faceEngine.mergeSuggestions = [FaceMergeSuggestion(pidA: "p1", pidB: "p2", similarity: 0.51)]
            let window = makeVisualMatrixOffscreenWindow(width: 1024, height: 760,
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView], isDark: dark)
            let host = NSHostingController(rootView: ContentView(appState: state).environment(\.colorScheme, dark ? .dark : .light))
            if live { NSApp.setActivationPolicy(.accessory) }
            NSApp.appearance = window.appearance
            window.title = "Trove"
            window.toolbarStyle = .unified
            window.contentViewController = host
            window.orderBack(nil)
            defer { teardownVisualMatrixOffscreenWindow(window) }
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.55)

            func capture(_ name: String, _ width: CGFloat) async throws {
                window.setFrame(NSRect(x: live ? 40 : -20000, y: live ? 80 : -20000, width: width, height: 760), display: true)
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.48)
                host.view.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                let tag = "people-\(name)-\(Int(width))-\(scheme)"
                let url = outDir.appendingPathComponent(tag + ".png")
                if live {
                    try E2EProbeUtil.expect(captureRoundedMacOS27WindowPNG(window: window, to: url.path), tag)
                } else {
                    let image = try E2EProbeUtil.unwrap(captureViewDeterministicCGImage(view: host.view, window: window,
                        isDark: dark, scale: 1), tag)
                    try E2EProbeUtil.expect(writeCGImagePNG(image, to: url), tag)
                }
                captures += 1
            }

            try E2EProbeUtil.expect(state.visiblePeopleCatalog.suggestions(state.faceEngine.mergeSuggestions).count == 1, "review pending")
            for width: CGFloat in [1024, 1280, 1440, 1920] { try await capture("overview", width) }
            try E2EProbeUtil.expect(store.order == state.peopleResults.order && !store.order.isEmpty, "overview order")
            store.portraits.select("p1", order: store.order)
            try await capture("selected", 1024)
            state.peopleBrowseState.reviewing = true
            try await capture("review", 1280)
            state.peopleBrowseState.reviewing = false
            state.setScope(.person(person.displayLabel))
            try await capture("assets", 1280)
            state.enterFaceGrid(person)
            store.faces = PeopleSelection()
            try await capture("faces", 1280)
            try E2EProbeUtil.expect(store.order.count == 520, "face grid missing")
            _ = state.handlePeopleKey(124, shift: false)
            try await capture("face-selected", 1280)
            try E2EProbeUtil.expect(store.faces.ids.count == 1, "face selection lost")
            for _ in 0..<8 { _ = state.handlePeopleKey(125, shift: false) }
            try await capture("scrolled", 1280)
            let anchor = try E2EProbeUtil.unwrap(store.faceAnchor, "missing face scroll anchor")
            try E2EProbeUtil.expect(store.fullyVisibleIDs.isSuperset(of: store.faces.ids), "keyboard selection behind action bar")
            try E2EProbeUtil.expect(anchor.id != store.order.first, "arrow did not scroll")
            let selected = store.faces
            state.leaveFaceGrid()
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.35)
            state.enterFaceGrid(person)
            try await capture("restored", 1280)
            let restored = try E2EProbeUtil.unwrap(store.faceAnchor, "missing restored scroll position")
            try E2EProbeUtil.expect(store.faces == selected && restored.id == anchor.id &&
                                  abs(restored.fraction - anchor.fraction) < 0.003, "lost face scroll position")
            try E2EProbeUtil.expect(store.fullyVisibleIDs.isSuperset(of: selected.ids), "restored face behind action bar")
            state.selectAllPeopleCards()
            try await capture("multi", 1024)
            state.showInspector = false
            try await capture("multi-compact", 1024)
            try E2EProbeUtil.expect(store.faces.ids.count == store.order.count, "closing inspector changed selection")
            try await capture("wide", 1440)
            state.navigateToPeopleOverview()
            try E2EProbeUtil.expect(store.portraits.primary == "p1", "lost portrait on return")
        }
    } catch {
        problem = String(describing: error)
        print("[people] \(error)")
    }
    return VisualMatrixSurfaceReport(id: "people", title: VisualMatrixSurface.people.title,
        passed: problem == nil, durationMs: (CFAbsoluteTimeGetCurrent() - start) * 1000,
        contactSheet: nil, detail: problem ?? "Overview, review, single and multiple face selections",
        invariants: [VisualInvariantCheck(name: "people navigation and selection", passed: problem == nil,
                                         actual: problem ?? "ok", threshold: "kept selections")],
        metrics: ["captures": captures])
}
#endif
