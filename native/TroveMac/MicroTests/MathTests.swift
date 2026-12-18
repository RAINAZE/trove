import Foundation

@main
enum MathMicroTests {
    static func main() {
        let runner = MicroTestRunner(suite: "math")

runner.test("columnRange_and_cardWidth_roundtrip") {
    let viewports: [Float] = [360, 800, 1280, 1920, 3440]
    for vw in viewports {
        let range = WallZoomMath.columnRange(forViewportWidth: vw, gapX: 12)
        try expectEqual(range.lowerBound, 1, "min cols must always be 1")
        try expect(range.upperBound >= 2 && range.upperBound <= WallZoomMath.maxSupportedCols, "upperBound in [2, 64]")

        // For every rung in range, cardWidthForExactCols -> colsForCardWidth must return exact same col count!
        let rungs = WallZoomMath.zoomRungs(for: range)
        for c in rungs {
            let cw = WallZoomMath.cardWidthForExactCols(c, vw: vw, gx: 12)
            try expect(cw >= 16.0 && cw <= 2600.0, "cardWidth finite & clamped for c=\(c)")
            let back = WallZoomMath.colsForCardWidth(cw, vw: vw, gx: 12)
            try expectEqual(back, c, "roundtrip failed vw=\(vw) c=\(c) cw=\(cw)")
        }
    }
}

runner.test("zoomRungs_dense_then_geometric_monotonic") {
    let range = 1...48
    let rungs = WallZoomMath.zoomRungs(for: range)
    try expectEqual(rungs.first, 1)
    try expectEqual(rungs.last, 48)
    // Dense 1..12
    for c in 1...12 {
        try expectEqual(rungs[c - 1], c, "rungs[0..11] must be dense 1..12")
    }
    // Strictly increasing everywhere
    for i in 1..<rungs.count {
        try expect(rungs[i] > rungs[i - 1], "rungs must be strictly increasing at idx \(i)")
        if rungs[i - 1] >= 12 && rungs[i] < 48 {
            let ratio = Double(rungs[i]) / Double(rungs[i - 1])
            try expect(ratio >= 1.05 && ratio <= 1.30, "geometric step ratio reasonable: \(ratio)")
        }
    }
}

runner.test("nearestZoomRung_and_bracketRungs_log_midpoint_invariants") {
    let range = 1...40
    let rungs = WallZoomMath.zoomRungs(for: range)

    // Clamping outside bounds
    try expectEqual(WallZoomMath.bracketRungs(for: 0.5, in: range).lo, 1)
    try expectEqual(WallZoomMath.bracketRungs(for: 0.5, in: range).hi, 1)
    try expectEqual(WallZoomMath.bracketRungs(for: 99.0, in: range).lo, 40)
    try expectEqual(WallZoomMath.bracketRungs(for: 99.0, in: range).hi, 40)

    // For every consecutive pair (a, b), geometric midpoint sqrt(a*b) separates nearest rung
    for i in 0..<(rungs.count - 1) {
        let a = rungs[i]
        let b = rungs[i + 1]
        let geoMid = sqrtf(Float(a) * Float(b))
        let below = geoMid * 0.999
        let above = geoMid * 1.001

        try expectEqual(WallZoomMath.nearestZoomRung(for: below, in: range), a, "just below log midpoint selects lower rung (\(a),\(b))")
        try expectEqual(WallZoomMath.nearestZoomRung(for: above, in: range), b, "just above log midpoint selects upper rung (\(a),\(b))")

        let br = WallZoomMath.bracketRungs(for: geoMid, in: range)
        try expectEqual(br.lo, a, "bracket lo")
        try expectEqual(br.hi, b, "bracket hi")
    }
}

runner.test("normalizedZoom_and_floatCols_bijection") {
    let range = 1...36
    for step in 0...40 {
        let t = Float(step) / 40.0
        let fc = WallZoomMath.floatCols(forNormalized: t, range: range)
        let backT = WallZoomMath.normalizedZoom(forFloatCols: fc, range: range)
        try expectApprox(backT, Double(t), tolerance: 1e-4, "t=\(t) fc=\(fc)")
    }
    // t=0 => max cols (zoomed out), t=1 => min cols (zoomed in)
    try expectApprox(WallZoomMath.floatCols(forNormalized: 0.0, range: range), 36.0, tolerance: 1e-4)
    try expectApprox(WallZoomMath.floatCols(forNormalized: 1.0, range: range), 1.0, tolerance: 1e-4)
    // Out-of-range clamping
    try expectEqual(WallZoomMath.normalizedZoom(forFloatCols: 0.2, range: range), 1.0)
    try expectEqual(WallZoomMath.normalizedZoom(forFloatCols: 999.0, range: range), 0.0)
    // Degenerate single-col range
    try expectEqual(WallZoomMath.normalizedZoom(forFloatCols: 1.0, range: 1...1), 0.5)
    try expectEqual(WallZoomMath.floatCols(forNormalized: 0.7, range: 1...1), 1.0)
}

runner.test("smoothstep01_dissolve_symmetry_and_monotonicity") {
    try expectEqual(WallZoomMath.smoothstep01(-0.5), 0.0)
    try expectEqual(WallZoomMath.smoothstep01(0.0), 0.0)
    try expectEqual(WallZoomMath.smoothstep01(0.5), 0.5)
    try expectEqual(WallZoomMath.smoothstep01(1.0), 1.0)
    try expectEqual(WallZoomMath.smoothstep01(1.5), 1.0)

    var prev: Float = -1.0
    for i in 0...100 {
        let t = Float(i) / 100.0
        let s = WallZoomMath.smoothstep01(t)
        let mirror = WallZoomMath.smoothstep01(1.0 - t)
        try expect(s >= prev, "smoothstep01 must be monotonically non-decreasing at t=\(t)")
        try expectApprox(s + mirror, 1.0, tolerance: 1e-5, "dissolve symmetry s(t)+s(1-t)==1")
        prev = s
    }
}

runner.test("effectiveLayoutMetrics_micro_to_macro_transition") {
    let micro = WallZoomMath.effectiveLayoutMetrics(viewportWidth: 1440, cardWidth: 22, baseGapX: 14, baseGapY: 16, baseCaptionH: 26)
    let macro = WallZoomMath.effectiveLayoutMetrics(viewportWidth: 1440, cardWidth: 220, baseGapX: 14, baseGapY: 16, baseCaptionH: 26)

    try expectApprox(micro.gapX, 2.0, tolerance: 1e-4, "micro gapX clamps to min(gx,2)")
    try expectApprox(micro.gapY, 2.0, tolerance: 1e-4, "micro gapY clamps to min(gy,2)")
    try expectApprox(micro.padX, 6.0, tolerance: 1e-4, "micro padX == 6")
    try expectApprox(micro.captionHeight, 0.0, tolerance: 1e-4, "micro hides captions")

    try expectApprox(macro.gapX, 14.0, tolerance: 1e-4)
    try expectApprox(macro.gapY, 16.0, tolerance: 1e-4)
    try expectApprox(macro.padX, 16.0, tolerance: 1e-4)
    try expectApprox(macro.captionHeight, 26.0, tolerance: 1e-4)
}

runner.test("visualUnitSize_and_targetVisualUnitSize_strict_monotonicity_all_modes") {
    let vw: Float = 1440.0
    let gx: Float = 12.0
    let range = WallZoomMath.columnRange(forViewportWidth: vw, gapX: gx)
    let rungs = WallZoomMath.zoomRungs(for: range)

    for mode in WallLayoutMode.allCases {
        var prevUnit = Float.greatestFiniteMagnitude
        for c in rungs {
            let u = WallZoomMath.visualUnitSize(forCols: c, vw: vw, gx: gx, mode: mode)
            try expect(u > 0, "positive unit size for mode=\(mode) c=\(c)")
            try expect(u < prevUnit, "visualUnitSize must strictly decrease as cols increase: mode=\(mode) c=\(c) u=\(u) prev=\(prevUnit)")
            prevUnit = u
        }

        // Continuous pinch trajectory across normalized zoom [0, 1] -> targetVisualUnitSize strictly increases as user pinches in (more zoomed in)
        var prevTarget: Float = 0
        for i in 0...60 {
            let t = Float(i) / 60.0
            let fc = WallZoomMath.floatCols(forNormalized: t, range: range)
            let target = WallZoomMath.targetVisualUnitSize(forFloatCols: fc, in: range, vw: vw, gx: gx, mode: mode)
            try expect(target > prevTarget - 1e-4, "targetVisualUnitSize monotonic along pinch-in for mode=\(mode) t=\(t)")
            prevTarget = target
        }

        // Anchor scale invariance check: at exact rung `r`, targetVisualUnitSize == visualUnitSize(r)
        for c in rungs {
            let exact = WallZoomMath.visualUnitSize(forCols: c, vw: vw, gx: gx, mode: mode)
            let target = WallZoomMath.targetVisualUnitSize(forFloatCols: Float(c), in: range, vw: vw, gx: gx, mode: mode)
            try expectApprox(target, exact, tolerance: 1e-3, "exact rung anchor match mode=\(mode) c=\(c)")
        }
    }
}

        runner.finishAndExit()
    }
}
