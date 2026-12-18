import AppKit
import CTroveFFI

extension MetalWallHostView {
    /// Visit the predicted landing area first. A tall card can intersect the viewport,
    /// the landing area and a directional strip in the same frame.
    func planScrollPrefetch(
        layout: TroveLayoutHandle, top: Double, height: Double,
        scale: CGFloat, cell: Int, cap: Int,
        lookup: (UInt32, Int, Int) -> TextureLookupHit?
    ) {
        let bottom = top + height
        let forward = lastScrollDirection >= 0
        let stripLimit = layout.cols >= 20 ? 220 : 120
        prefetchSeen.removeAll(keepingCapacity: true)

        func visit(_ lower: Double, _ upper: Double, priority: Int, target: Double, limit: Int, penalty: Double = 0) {
            guard upper > lower, pendingDecodePrefetch.count < limit else { return }
            layout.visitVisibleRectsV4(minY: lower, maxY: upper) { _, rect in
                guard pendingDecodePrefetch.count < limit else { return false }
                guard rect.has_thumb != 0,
                      rect.y > bottom || rect.y + Double(rect.h) < top,
                      prefetchSeen.insert(rect.item_idx).inserted else { return true }
                let side = max(rect.w, rect.h)
                let desired = TextureKey.bucket(forDisplayMaxSide: side, backingScale: scale, l0CellPx: cell)
                // Apply the visible queue's motion limit here too. Otherwise the background
                // queue can start a second, full-size decode for a card during a fast flick.
                let bucket = min(desired, cap)
                let physical = max(1, Int((side * Float(max(1, scale))).rounded()))
                if lookup(rect.item_idx, bucket, physical)?.isExact != true {
                    pendingDecodePrefetch.append(DecodeRequest(
                        rect: rect, bucketPx: bucket, priority: priority,
                        sortScore: Float(abs(rect.y - target) + penalty)
                    ))
                }
                return true
            }
        }

        if scrollVelocity > 1200 || isScrollMomentumActive {
            let travel = Double(min(4500, scrollVelocity)) * 0.28
            let predicted = top + (scrollSignedVelocity >= 0 ? travel : -travel)
            let landing = max(0, min(layout.totalHeight64 - height, predicted))
            visit(max(0, landing - height * 0.5), landing + height * 1.5,
                  priority: 1, target: landing, limit: 160)
        }
        let ahead = forward ? bottom + 40 : max(0, top - height * 3.5)
        let end = forward ? bottom + height * 3.5 : max(0, top - 40)
        visit(ahead, end, priority: 2, target: top, limit: stripLimit)
        let behind = forward ? max(0, top - height * 1.5) : bottom + 40
        let back = forward ? max(0, top - 40) : bottom + height * 1.5
        visit(behind, back, priority: 2, target: top, limit: stripLimit, penalty: height)
    }
}
