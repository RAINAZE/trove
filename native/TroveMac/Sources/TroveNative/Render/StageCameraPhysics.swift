import CoreGraphics
import Foundation
import QuartzCore

// MARK: - Native 120 Hz Stage Camera Physics Engine (Zero @Published Storm)

/// Pure-Swift 120 Hz critically-damped log-zoom & pan physics kernel for `MetalMediaStageNSView`.
/// Handles pointer-anchored logarithmic pinch/wheel zoom, hyperbolic rubber-band bounds,
/// ±2.2% Fit/1:1 magnetic detents with `TroveHaptics(.zoomDetent)`, smart double-click/hotkey springs,
/// and smooth pan inertia (τ = 0.12s) while keeping SwiftUI HUD sync throttled to <= 20 Hz.
struct StageCameraPhysics {
    var liveLogZoom: Double = 0.0
    var livePan: CGPoint = .zero
    var velLogZoom: Double = 0.0
    var velPan: CGPoint = .zero

    // Critically-damped spring target
    var springTargetLogZoom: Double? = nil
    var springTargetPan: CGPoint? = nil
    var springMarkOneToOne: Bool? = nil
    var springOmega: Double = 24.0
    // Optional exact optical anchor curve: when zooming around a specific viewport point (e.g. double-click),
    // pinning pan(z) = anchorCenter - anchorImgOffset * z guarantees < 0.01 pt drift on every frame.
    var springAnchorCenterOffset: CGPoint? = nil
    var springAnchorImageOffset: CGPoint? = nil

    // Pan inertia (mouse drag release)
    var panInertiaActive: Bool = false

    // Active gesture tracking
    var isPinching: Bool = false
    var rawPinchLogZoom: Double = 0.0
    var lastDetentBand: Int = 0 // 0=none, 1=Fit(1.0), 2=1:1

    // Drag velocity estimation
    var isDraggingPan: Bool = false
    var rawDragPan: CGPoint = .zero
    var lastDragPoint: CGPoint = .zero
    var lastDragTime: CFTimeInterval = 0

    // Scroll zoom settle timer
    var scrollZoomSettleDeadline: CFTimeInterval = 0

    var liveZoom: CGFloat { CGFloat(exp(liveLogZoom)) }
    var livePanSize: CGSize { CGSize(width: livePan.x, height: livePan.y) }

    var isAnimating: Bool {
        springTargetLogZoom != nil || springTargetPan != nil || panInertiaActive
    }

    var activeTargetOrLiveZoom: CGFloat {
        if let tgtLog = springTargetLogZoom {
            return CGFloat(exp(tgtLog))
        }
        return liveZoom
    }

    static func rubberBand(_ raw: Double, min lo: Double, max hi: Double, maxGive: Double, coeff: Double = 0.55) -> Double {
        if raw < lo {
            let d = lo - raw
            return lo - (coeff * d * maxGive) / (coeff * d + maxGive)
        }
        if raw > hi {
            let d = raw - hi
            return hi + (coeff * d * maxGive) / (coeff * d + maxGive)
        }
        return raw
    }

    static func smoothstep01(_ t: Double) -> Double {
        let x = max(0.0, min(1.0, t))
        return x * x * (3.0 - 2.0 * x)
    }

    mutating func resetToFit() {
        liveLogZoom = 0.0
        livePan = .zero
        velLogZoom = 0.0
        velPan = .zero
        springTargetLogZoom = nil
        springTargetPan = nil
        springMarkOneToOne = nil
        springAnchorCenterOffset = nil
        springAnchorImageOffset = nil
        panInertiaActive = false
        isPinching = false
        rawPinchLogZoom = 0.0
        lastDetentBand = 1
        isDraggingPan = false
        scrollZoomSettleDeadline = 0
    }

    mutating func syncImmediate(zoom: CGFloat, pan: CGSize) {
        let clampedZ = max(0.05, Double(zoom))
        liveLogZoom = log(clampedZ)
        livePan = CGPoint(x: pan.width, y: pan.height)
        velLogZoom = 0.0
        velPan = .zero
        springTargetLogZoom = nil
        springTargetPan = nil
        springMarkOneToOne = nil
        springAnchorCenterOffset = nil
        springAnchorImageOffset = nil
        panInertiaActive = false
        rawPinchLogZoom = liveLogZoom
    }

    mutating func syncImmediatePan(_ pan: CGSize) {
        livePan = CGPoint(x: pan.width, y: pan.height)
        velPan = .zero
        springTargetPan = nil
        springAnchorCenterOffset = nil
        springAnchorImageOffset = nil
        panInertiaActive = false
    }

    /// Critically-damped spring integration step (`dt` in seconds). Returns `true` if camera moved.
    mutating func step(
        dt: Double,
        boundsMaxPan: (Double) -> (maxX: Double, maxY: Double),
        legalZoomRange: (minZ: Double, maxZ: Double)
    ) -> Bool {
        var moved = false

        // 1. Critically-damped log-zoom + pan spring
        if let tgtLog = springTargetLogZoom {
            let w = springOmega
            let d0 = liveLogZoom - tgtLog
            let c2 = velLogZoom + w * d0
            let e = exp(-w * dt)
            liveLogZoom = tgtLog + e * (d0 + c2 * dt)
            velLogZoom = e * (velLogZoom - w * c2 * dt)
            moved = true

            let zNow = exp(liveLogZoom)
            if let anchorC = springAnchorCenterOffset, let imgOff = springAnchorImageOffset {
                // Exact cursor-anchored optical trajectory (< 0.01 pt drift)
                let rawX = Double(anchorC.x) - Double(imgOff.x) * zNow
                let rawY = Double(anchorC.y) - Double(imgOff.y) * zNow
                let lim = boundsMaxPan(zNow)
                if lim.maxX <= 0.001 && lim.maxY <= 0.001 {
                    livePan = .zero
                } else {
                    livePan = CGPoint(
                        x: max(-lim.maxX, min(lim.maxX, rawX)),
                        y: max(-lim.maxY, min(lim.maxY, rawY))
                    )
                }
            } else if let tgtPan = springTargetPan {
                let dx0 = Double(livePan.x - tgtPan.x)
                let dy0 = Double(livePan.y - tgtPan.y)
                let cx2 = Double(velPan.x) + w * dx0
                let cy2 = Double(velPan.y) + w * dy0
                livePan.x = CGFloat(Double(tgtPan.x) + e * (dx0 + cx2 * dt))
                livePan.y = CGFloat(Double(tgtPan.y) + e * (dy0 + cy2 * dt))
                velPan.x = CGFloat(e * (Double(velPan.x) - w * cx2 * dt))
                velPan.y = CGFloat(e * (Double(velPan.y) - w * cy2 * dt))
            }

            let zoomDone = abs(liveLogZoom - tgtLog) < 0.0005 && abs(velLogZoom) < 0.008
            let panDone: Bool = {
                guard let tgtPan = springTargetPan, springAnchorCenterOffset == nil else { return true }
                return abs(livePan.x - tgtPan.x) < 0.25
                    && abs(livePan.y - tgtPan.y) < 0.25
                    && abs(velPan.x) < 4.0
                    && abs(velPan.y) < 4.0
            }()
            if zoomDone && panDone {
                liveLogZoom = tgtLog
                velLogZoom = 0.0
                if let tgtPan = springTargetPan {
                    livePan = tgtPan
                }
                velPan = .zero
                springTargetLogZoom = nil
                springTargetPan = nil
                springAnchorCenterOffset = nil
                springAnchorImageOffset = nil
            }
        } else if let tgtPan = springTargetPan {
            // Pure pan rebound spring (rubber-band snap-back)
            let w = springOmega
            let e = exp(-w * dt)
            let dx0 = Double(livePan.x - tgtPan.x)
            let dy0 = Double(livePan.y - tgtPan.y)
            let cx2 = Double(velPan.x) + w * dx0
            let cy2 = Double(velPan.y) + w * dy0
            livePan.x = CGFloat(Double(tgtPan.x) + e * (dx0 + cx2 * dt))
            livePan.y = CGFloat(Double(tgtPan.y) + e * (dy0 + cy2 * dt))
            velPan.x = CGFloat(e * (Double(velPan.x) - w * cx2 * dt))
            velPan.y = CGFloat(e * (Double(velPan.y) - w * cy2 * dt))
            moved = true

            if abs(livePan.x - tgtPan.x) < 0.25 && abs(livePan.y - tgtPan.y) < 0.25
                && abs(velPan.x) < 4.0 && abs(velPan.y) < 4.0
            {
                livePan = tgtPan
                velPan = .zero
                springTargetPan = nil
            }
        }

        // 2. Short exponential pan inertia (τ = 0.12s) with smooth edge rebound
        if panInertiaActive {
            let decay = exp(-dt / 0.12)
            livePan.x += velPan.x * CGFloat(dt)
            livePan.y += velPan.y * CGFloat(dt)
            velPan.x *= CGFloat(decay)
            velPan.y *= CGFloat(decay)
            moved = true

            let zNow = max(legalZoomRange.minZ, min(legalZoomRange.maxZ, exp(liveLogZoom)))
            let lim = boundsMaxPan(zNow)
            let overX = Double(livePan.x) < -lim.maxX || Double(livePan.x) > lim.maxX
            let overY = Double(livePan.y) < -lim.maxY || Double(livePan.y) > lim.maxY
            if overX || overY {
                // Soft rubber-band clamp & hand off smoothly to rebound spring
                livePan.x = CGFloat(Self.rubberBand(Double(livePan.x), min: -lim.maxX, max: lim.maxX, maxGive: 42.0))
                livePan.y = CGFloat(Self.rubberBand(Double(livePan.y), min: -lim.maxY, max: lim.maxY, maxGive: 42.0))
                panInertiaActive = false
                springTargetPan = CGPoint(
                    x: max(-lim.maxX, min(lim.maxX, Double(livePan.x))),
                    y: max(-lim.maxY, min(lim.maxY, Double(livePan.y)))
                )
                springOmega = 24.0
            } else if hypot(Double(velPan.x), Double(velPan.y)) < 12.0 {
                velPan = .zero
                panInertiaActive = false
            }
        }

        return moved
    }
}

