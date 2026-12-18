import Foundation

// MARK: - Pure Viewport Column & Zoom Rung Math

/// Pure-Foundation zoom rung, layout metric, and visual unit size math (zero AppKit/Metal dependency).
/// `MetalWallHostView` forwards all legacy static call sites via `MetalWallHostView+ZoomMathShim.swift`.
enum WallZoomMath {
    struct EffectiveLayoutMetrics {
        let gapX: Float
        let gapY: Float
        let padX: Float
        let captionHeight: Float
    }

    static let minMicroCardWidth: Float = 20.0
    static let maxSupportedCols: Int = 64

    static func effectiveLayoutMetrics(
        viewportWidth vw: Float,
        cardWidth cw: Float,
        baseGapX gx: Float,
        baseGapY gy: Float,
        baseCaptionH capH: Float
    ) -> EffectiveLayoutMetrics {
        let t = min(1.0, max(0.0, (cw - 24.0) / (72.0 - 24.0)))
        let minGX = min(gx, 2.0)
        let minGY = min(gy, 2.0)
        let effGX = minGX + (gx - minGX) * t
        let effGY = minGY + (gy - minGY) * t
        let effPadX: Float = 6.0 + (16.0 - 6.0) * t
        let effCapH: Float = capH * smoothstep01((cw - 64.0) / 32.0)
        return EffectiveLayoutMetrics(gapX: effGX, gapY: effGY, padX: effPadX, captionHeight: effCapH)
    }

    static func columnRange(forViewportWidth vw: Float, gapX gx: Float) -> ClosedRange<Int> {
        let minGapX = min(gx, 2.0)
        let avail = max(64.0, vw - 12.0)
        let maxC = max(2, min(maxSupportedCols, Int(floor((avail + minGapX) / (minMicroCardWidth + minGapX)))))
        return 1...maxC
    }

    static func colsForCardWidth(_ cw: Float, vw: Float, gx: Float) -> Int {
        let m = effectiveLayoutMetrics(viewportWidth: vw, cardWidth: cw, baseGapX: gx, baseGapY: gx, baseCaptionH: 0)
        let avail = max(64.0, vw - m.padX * 2.0)
        return max(1, Int(floor((avail + m.gapX) / (max(16.0, cw) + m.gapX))))
    }

    static func cardWidthForExactCols(_ cols: Int, vw: Float, gx: Float) -> Float {
        let c = max(1, cols)
        var cw = max(16.0, (max(64.0, vw - 32.0) - gx * Float(c - 1)) / Float(c) - 0.5)
        for _ in 0..<2 {
            let m = effectiveLayoutMetrics(viewportWidth: vw, cardWidth: cw, baseGapX: gx, baseGapY: gx, baseCaptionH: 0)
            let avail = max(64.0, vw - m.padX * 2.0)
            let exact = (avail - m.gapX * Float(c - 1)) / Float(c)
            let eps = max(0.05, min(0.35, exact * 0.004))
            cw = min(2600.0, max(16.0, exact - eps))
        }
        return cw
    }

    static func zoomRungs(for range: ClosedRange<Int>) -> [Int] {
        let lo = max(1, range.lowerBound)
        let hi = max(lo, range.upperBound)
        var rungs: [Int] = []
        let denseMax = min(hi, 12)
        if lo <= denseMax {
            for c in lo...denseMax { rungs.append(c) }
        }
        var cur = denseMax
        while cur < hi {
            let next = max(cur + 1, Int((Double(cur) * 1.18).rounded()))
            if next >= hi {
                if rungs.last != hi { rungs.append(hi) }
                break
            }
            rungs.append(next)
            cur = next
        }
        if rungs.isEmpty { rungs = [lo] }
        return rungs
    }

    static func nearestZoomRung(for fc: Float, in range: ClosedRange<Int>) -> Int {
        let rungs = zoomRungs(for: range)
        let targetLog = logf(max(1.0, fc))
        var best = rungs[0]
        var bestDiff = Float.greatestFiniteMagnitude
        for r in rungs {
            let diff = abs(logf(Float(r)) - targetLog)
            if diff < bestDiff {
                bestDiff = diff
                best = r
            }
        }
        return best
    }

    static func bracketRungs(for fc: Float, in range: ClosedRange<Int>) -> (lo: Int, hi: Int) {
        let rungs = zoomRungs(for: range)
        if fc <= Float(rungs[0]) {
            return (rungs[0], rungs[0])
        }
        if fc >= Float(rungs[rungs.count - 1]) {
            let last = rungs[rungs.count - 1]
            return (last, last)
        }
        var loIdx = 0
        for i in 0..<(rungs.count - 1) {
            if Float(rungs[i]) <= fc {
                loIdx = i
            } else {
                break
            }
        }
        let hiIdx = min(rungs.count - 1, loIdx + 1)
        return (rungs[loIdx], rungs[hiIdx])
    }

    static func floatCols(forNormalized t: Float, range: ClosedRange<Int>) -> Float {
        let lo = Float(max(1, range.lowerBound))
        let hi = Float(max(range.lowerBound, range.upperBound))
        guard hi > lo else { return lo }
        let clampedT = min(1.0, max(0.0, t))
        return lo * powf(hi / lo, 1.0 - clampedT)
    }

    static func normalizedZoom(forFloatCols fc: Float, range: ClosedRange<Int>) -> Double {
        let lo = Float(max(1, range.lowerBound))
        let hi = Float(max(range.lowerBound, range.upperBound))
        guard hi > lo else { return 0.5 }
        let clamped = min(hi, max(lo, fc))
        let norm = 1.0 - logf(clamped / lo) / logf(hi / lo)
        return Double(min(1.0, max(0.0, norm)))
    }

    static func normalizedZoom(forCols cols: Int, range: ClosedRange<Int>) -> Double {
        let clampedC = min(range.upperBound, max(range.lowerBound, cols))
        return normalizedZoom(forFloatCols: Float(clampedC), range: range)
    }

    static func smoothstep01(_ t: Float) -> Float {
        let x = min(1.0, max(0.0, t))
        return x * x * (3.0 - 2.0 * x)
    }

    /// Mode-safe strictly decreasing visual unit size across column rungs (Grid, Masonry, Justified).
    static func visualUnitSize(forCols cols: Int, vw: Float, gx: Float, mode: WallLayoutMode) -> Float {
        let c = max(1, cols)
        let cw = cardWidthForExactCols(c, vw: vw, gx: gx)
        let m = effectiveLayoutMetrics(viewportWidth: vw, cardWidth: cw, baseGapX: gx, baseGapY: gx, baseCaptionH: 0)
        switch mode {
        case .justified:
            let avail = max(120.0, vw - m.padX * 2.0)
            let maxH = max(420.0, avail * 0.72)
            return min(maxH, max(20.0, cw))
        case .grid, .masonry, .list:
            let avail = max(64.0, vw - m.padX * 2.0)
            return max(16.0, (avail - m.gapX * Float(c - 1)) / Float(c))
        }
    }

    /// Log-interpolated continuous target unit size between bracketing zoom rungs (strictly monotonic).
    static func targetVisualUnitSize(
        forFloatCols fc: Float,
        in range: ClosedRange<Int>,
        vw: Float,
        gx: Float,
        mode: WallLayoutMode
    ) -> Float {
        let (loCols, hiCols) = bracketRungs(for: fc, in: range)
        let wHi = max(1.0, visualUnitSize(forCols: hiCols, vw: vw, gx: gx, mode: mode))
        if hiCols == loCols {
            return wHi
        }
        let wLo = max(1.0, visualUnitSize(forCols: loCols, vw: vw, gx: gx, mode: mode))
        let rawBlend = min(
            1.0,
            max(
                0.0,
                (logf(Float(hiCols)) - logf(max(1.0, fc))) / max(1e-4, logf(Float(hiCols)) - logf(Float(loCols)))
            )
        )
        return wHi * powf(wLo / wHi, rawBlend)
    }
}
