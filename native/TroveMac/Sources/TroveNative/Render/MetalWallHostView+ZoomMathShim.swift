import Foundation

// MARK: - MetalWallHostView -> WallZoomMath Forwarding Shims

extension MetalWallHostView {
    typealias EffectiveLayoutMetrics = WallZoomMath.EffectiveLayoutMetrics

    static var minMicroCardWidth: Float { WallZoomMath.minMicroCardWidth }
    static var maxSupportedCols: Int { WallZoomMath.maxSupportedCols }

    @inline(__always)
    static func effectiveLayoutMetrics(
        viewportWidth vw: Float,
        cardWidth cw: Float,
        baseGapX gx: Float,
        baseGapY gy: Float,
        baseCaptionH capH: Float
    ) -> EffectiveLayoutMetrics {
        WallZoomMath.effectiveLayoutMetrics(
            viewportWidth: vw,
            cardWidth: cw,
            baseGapX: gx,
            baseGapY: gy,
            baseCaptionH: capH
        )
    }

    @inline(__always)
    static func columnRange(forViewportWidth vw: Float, gapX gx: Float) -> ClosedRange<Int> {
        WallZoomMath.columnRange(forViewportWidth: vw, gapX: gx)
    }

    @inline(__always)
    static func colsForCardWidth(_ cw: Float, vw: Float, gx: Float) -> Int {
        WallZoomMath.colsForCardWidth(cw, vw: vw, gx: gx)
    }

    @inline(__always)
    static func cardWidthForExactCols(_ cols: Int, vw: Float, gx: Float) -> Float {
        WallZoomMath.cardWidthForExactCols(cols, vw: vw, gx: gx)
    }

    @inline(__always)
    static func zoomRungs(for range: ClosedRange<Int>) -> [Int] {
        WallZoomMath.zoomRungs(for: range)
    }

    @inline(__always)
    static func nearestZoomRung(for fc: Float, in range: ClosedRange<Int>) -> Int {
        WallZoomMath.nearestZoomRung(for: fc, in: range)
    }

    @inline(__always)
    static func bracketRungs(for fc: Float, in range: ClosedRange<Int>) -> (lo: Int, hi: Int) {
        WallZoomMath.bracketRungs(for: fc, in: range)
    }

    @inline(__always)
    static func floatCols(forNormalized t: Float, range: ClosedRange<Int>) -> Float {
        WallZoomMath.floatCols(forNormalized: t, range: range)
    }

    @inline(__always)
    static func normalizedZoom(forFloatCols fc: Float, range: ClosedRange<Int>) -> Double {
        WallZoomMath.normalizedZoom(forFloatCols: fc, range: range)
    }

    @inline(__always)
    static func normalizedZoom(forCols cols: Int, range: ClosedRange<Int>) -> Double {
        WallZoomMath.normalizedZoom(forCols: cols, range: range)
    }

    @inline(__always)
    static func smoothstep01(_ t: Float) -> Float {
        WallZoomMath.smoothstep01(t)
    }

    @inline(__always)
    static func visualUnitSize(forCols cols: Int, vw: Float, gx: Float, mode: WallLayoutMode) -> Float {
        WallZoomMath.visualUnitSize(forCols: cols, vw: vw, gx: gx, mode: mode)
    }

    @inline(__always)
    static func targetVisualUnitSize(
        forFloatCols fc: Float,
        in range: ClosedRange<Int>,
        vw: Float,
        gx: Float,
        mode: WallLayoutMode
    ) -> Float {
        WallZoomMath.targetVisualUnitSize(forFloatCols: fc, in: range, vw: vw, gx: gx, mode: mode)
    }
}
