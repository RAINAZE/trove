import AppKit
import Combine
import CTroveFFI
import Foundation
import SwiftUI

// MARK: - Macro Terrain Scrollbar Notifications & Precomputed Smoothed Profile

extension Notification.Name {
    /// Posted by `MacroTerrainScrollbarView` when the user clicks or scrubs the 256-bucket topography rail.
    /// `userInfo`: `["targetY64": Double, "hostObjectId": UInt]` (optional `hostObjectId`).
    static let troveWallTerrainJumpRequested = Notification.Name("com.trove.wallTerrainJumpRequested")
}

struct MacroTerrainHoverPreview: Equatable, Sendable {
    let bucketIndex: Int
    let totalBuckets: Int
    let approxRank: Int
    let totalItems: Int
    let itemId: String
    let itemName: String
    let sectionLabel: String?
    let thumbPath: String?
    let flags: UInt8
    let dominantColor: SIMD3<UInt8>
    let bucketCount: UInt32
}

/// Precomputed smoothed density contour, chromatic palette detection, and semantic coverage metrics.
/// Recomputed strictly when layout buckets change (zero per-frame allocation on Canvas draw).
struct SmoothedTerrainProfile: Sendable {
    let densities: [Double]
    let bucketFlags: [UInt8]
    let hasChromaticPalette: Bool
    let colorStops: [SIMD3<Double>]
    let star4Coverage: Double
    let hdrCoverage: Double

    static let empty = SmoothedTerrainProfile(
        densities: [],
        bucketFlags: [],
        hasChromaticPalette: false,
        colorStops: [],
        star4Coverage: 0.0,
        hdrCoverage: 0.0
    )

    /// Rust default fallback color in `trove-core/src/layout.rs` when an asset has no extracted palette.
    private static let fallbackR = 48
    private static let fallbackG = 52
    private static let fallbackB = 60

    static func build(from buckets: [TroveTerrainBucketV4]) -> SmoothedTerrainProfile {
        let n = buckets.count
        guard n > 0 else { return .empty }

        var rawCounts = [Double](repeating: 0.0, count: n)
        var flags = [UInt8](repeating: 0, count: n)
        var rawR = [Double](repeating: 0.0, count: n)
        var rawG = [Double](repeating: 0.0, count: n)
        var rawB = [Double](repeating: 0.0, count: n)

        var maxCount = 1.0
        var nonEmptyCount = 0
        var chromaticCount = 0
        var star4Count = 0
        var hdrCount = 0

        for i in 0..<n {
            let b = buckets[i]
            let c = Double(b.count)
            rawCounts[i] = c
            flags[i] = b.flags
            if c > maxCount { maxCount = c }
            if b.count > 0 {
                nonEmptyCount += 1
                let r = Int(b.avg_r)
                let g = Int(b.avg_g)
                let bl = Int(b.avg_b)
                rawR[i] = Double(r) / 255.0
                rawG[i] = Double(g) / 255.0
                rawB[i] = Double(bl) / 255.0
                let dist = abs(r - fallbackR) + abs(g - fallbackG) + abs(bl - fallbackB)
                if dist > 8 {
                    chromaticCount += 1
                }
                if (b.flags & 4) != 0 { star4Count += 1 }
                if (b.flags & 2) != 0 { hdrCount += 1 }
            }
        }

        guard nonEmptyCount > 0 else { return .empty }

        // 2-pass 5-tap Gaussian smoothing eliminates high-frequency masonry sawtooth noise
        let kernel: [Double] = [0.10, 0.22, 0.36, 0.22, 0.10]
        var normalized = rawCounts.map { $0 / maxCount }
        var scratch = [Double](repeating: 0.0, count: n)
        for _ in 0..<2 {
            for i in 0..<n {
                var acc = 0.0
                var wSum = 0.0
                for k in -2...2 {
                    let j = i + k
                    if j >= 0 && j < n {
                        let w = kernel[k + 2]
                        acc += normalized[j] * w
                        wSum += w
                    }
                }
                scratch[i] = wSum > 0.0 ? (acc / wSum) : normalized[i]
            }
            normalized = scratch
        }

        // Gentle dynamic range compression [0.44, 0.96] yields a serene organic contour
        let smoothedPeak = max(0.001, normalized.max() ?? 1.0)
        let densities = normalized.map { v -> Double in
            if v <= 0.0005 { return 0.0 }
            let ratio = max(0.0, min(1.0, v / smoothedPeak))
            return 0.44 + 0.52 * pow(ratio, 0.72)
        }

        let hasChromatic = (Double(chromaticCount) / Double(nonEmptyCount)) >= 0.12
        var colorStops: [SIMD3<Double>] = []
        if hasChromatic {
            // Fill any empty gaps by nearest non-empty neighbor before sampling 32 smooth gradient stops
            var filledR = rawR
            var filledG = rawG
            var filledB = rawB
            var lastValid = -1
            for i in 0..<n {
                if buckets[i].count > 0 {
                    lastValid = i
                } else if lastValid >= 0 {
                    filledR[i] = filledR[lastValid]
                    filledG[i] = filledG[lastValid]
                    filledB[i] = filledB[lastValid]
                }
            }
            lastValid = -1
            for i in stride(from: n - 1, through: 0, by: -1) {
                if buckets[i].count > 0 {
                    lastValid = i
                } else if lastValid >= 0 && filledR[i] == 0.0 && filledG[i] == 0.0 && filledB[i] == 0.0 {
                    filledR[i] = filledR[lastValid]
                    filledG[i] = filledG[lastValid]
                    filledB[i] = filledB[lastValid]
                }
            }

            let stopCount = min(32, max(2, n))
            colorStops.reserveCapacity(stopCount)
            for s in 0..<stopCount {
                let center = Double(s) / Double(stopCount - 1) * Double(n - 1)
                let lo = max(0, Int(floor(center)) - 3)
                let hi = min(n - 1, Int(ceil(center)) + 3)
                var sr = 0.0
                var sg = 0.0
                var sb = 0.0
                var sw = 0.0
                for j in lo...hi {
                    let d = abs(Double(j) - center)
                    let w = max(0.05, 1.0 - d / 4.2)
                    sr += filledR[j] * w
                    sg += filledG[j] * w
                    sb += filledB[j] * w
                    sw += w
                }
                if sw > 0.0 {
                    colorStops.append(SIMD3<Double>(sr / sw, sg / sw, sb / sw))
                } else {
                    colorStops.append(SIMD3<Double>(0.5, 0.5, 0.5))
                }
            }
        }

        let denom = Double(nonEmptyCount)
        return SmoothedTerrainProfile(
            densities: densities,
            bucketFlags: flags,
            hasChromaticPalette: hasChromatic,
            colorStops: colorStops,
            star4Coverage: Double(star4Count) / denom,
            hdrCoverage: Double(hdrCount) / denom
        )
    }
}

struct MacroTerrainHostSnapshot {
    var hostId: UInt
    var buckets: [TroveTerrainBucketV4]
    var profile: SmoothedTerrainProfile
    var totalHeight64: Double
    var minScrollY64: Double
    var maxScrollY64: Double
    var scrollY64: Double
    var viewportHeight: Double
    var totalCount: Int
    var sortMode: String
    var sectionTicks: [(fraction: Double, label: String)]
    var isActivelyScrolling: Bool
    var lastActivitySeq: UInt64

    var scrollableSpan64: Double {
        max(0.0, maxScrollY64 - minScrollY64)
    }

    var shouldShowAutoRail: Bool {
        totalCount >= MacroTerrainStateStore.autoActivationMinItems
            && !buckets.isEmpty
            && scrollableSpan64 > max(120.0, viewportHeight * 0.35)
    }

    var scrollFraction: Double {
        let span = max(1.0, maxScrollY64 - minScrollY64)
        return max(0.0, min(1.0, (scrollY64 - minScrollY64) / span))
    }
}

/// Lightweight standalone store bridging `#76 trove_layout_compute_v4_ex` 256-bucket terrain summaries
/// from `MetalWallHostView` to `MacroTerrainScrollbarView` without adding any `@Published` to `AppState`.
/// Isolated per `MetalWallHostView` (`hostId`) so multi-window workspaces never cross-contaminate.
@MainActor
final class MacroTerrainStateStore: ObservableObject {
    static let shared = MacroTerrainStateStore()

    @Published private(set) var buckets: [TroveTerrainBucketV4] = []
    @Published private(set) var totalHeight64: Double = 0.0
    @Published private(set) var scrollY64: Double = 0.0
    @Published private(set) var viewportHeight: Double = 600.0
    @Published private(set) var totalCount: Int = 0
    @Published private(set) var sortMode: String = ""
    @Published private(set) var sectionTicks: [(fraction: Double, label: String)] = []
    @Published private(set) var activeHostId: UInt = 0

    /// Per-window / per-host terrain snapshots preventing multi-window overwrite (`[P0-11]`).
    @Published private(set) var snapshotsByHostId: [UInt: MacroTerrainHostSnapshot] = [:]

    /// Windows currently showing `VisualTrailsDrawerView` so the trailing terrain rail yields cleanly.
    @Published private(set) var openVisualTrailsWindowIds: Set<ObjectIdentifier> = []

    private var previewProvidersByHostId: [UInt: (_ bucketIndex: Int) -> MacroTerrainHoverPreview?] = [:]
    private var lastUpdatedHostId: UInt = 0
    private var nextActivitySeq: UInt64 = 1

    /// Optional callback registered by the active `MetalWallHostView` for instant L0/thumb bucket preview lookup.
    /// Automatically scoped to the most recently updated `hostId` to prevent cross-window clobbering.
    var previewProvider: ((_ bucketIndex: Int) -> MacroTerrainHoverPreview?)? {
        get {
            previewProvidersByHostId[activeHostId] ?? _fallbackPreviewProvider
        }
        set {
            _fallbackPreviewProvider = newValue
            if lastUpdatedHostId != 0 {
                if let cb = newValue {
                    previewProvidersByHostId[lastUpdatedHostId] = cb
                } else {
                    previewProvidersByHostId.removeValue(forKey: lastUpdatedHostId)
                }
            }
        }
    }
    private var _fallbackPreviewProvider: ((_ bucketIndex: Int) -> MacroTerrainHoverPreview?)? = nil

    private init() {}

    /// Minimum item count before the Macro Terrain Rail auto-activates (Day-0 zero default chrome tax).
    nonisolated static let autoActivationMinItems = 200

    var shouldShowAutoRail: Bool {
        if let snap = snapshotsByHostId[activeHostId] {
            return snap.shouldShowAutoRail
        }
        return totalCount >= Self.autoActivationMinItems && !buckets.isEmpty && totalHeight64 > viewportHeight * 1.35
    }

    func setVisualTrailsDrawerOpen(_ isOpen: Bool, forWindow windowId: ObjectIdentifier) {
        if isOpen {
            openVisualTrailsWindowIds.insert(windowId)
        } else {
            openVisualTrailsWindowIds.remove(windowId)
        }
        // Immediately synchronize native vertical scroller suppression for affected wall hosts
        for win in NSApp.windows where ObjectIdentifier(win) == windowId {
            if let root = win.contentView {
                Self.syncWallHostsScrollerSuppression(in: root)
            }
        }
    }

    func isVisualTrailsDrawerOpen(forWindow windowId: ObjectIdentifier?) -> Bool {
        guard let windowId else { return false }
        return openVisualTrailsWindowIds.contains(windowId)
    }

    func unregister(hostId: UInt) {
        guard hostId != 0 else { return }
        snapshotsByHostId.removeValue(forKey: hostId)
        previewProvidersByHostId.removeValue(forKey: hostId)
        if activeHostId == hostId {
            activeHostId = snapshotsByHostId.keys.first ?? 0
        }
        if lastUpdatedHostId == hostId {
            lastUpdatedHostId = activeHostId
        }
    }

    func snapshot(forHostId hostId: UInt?) -> MacroTerrainHostSnapshot? {
        if let hostId, hostId != 0, let snap = snapshotsByHostId[hostId] {
            return snap
        }
        if hostId == nil || hostId == 0 {
            if let snap = snapshotsByHostId[activeHostId] {
                return snap
            }
        }
        return nil
    }

    func previewProvider(forHostId hostId: UInt?) -> ((_ bucketIndex: Int) -> MacroTerrainHoverPreview?)? {
        if let hostId, hostId != 0 {
            return previewProvidersByHostId[hostId]
        }
        return previewProvider
    }

    func update(
        hostId: UInt,
        buckets incomingBuckets: [TroveTerrainBucketV4],
        totalHeight64: Double,
        minScrollY64: Double,
        maxScrollY64: Double,
        scrollY64: Double,
        viewportHeight: Double,
        totalCount: Int,
        sortMode: String,
        sections: [LayoutSectionHeader],
        isActivelyScrolling: Bool
    ) {
        lastUpdatedHostId = hostId
        let existing = snapshotsByHostId[hostId]

        // Defensive guard: never overwrite valid non-empty buckets with an accidentally empty array
        // for the same non-empty layout (prevents transient disappearance races).
        let effectiveBuckets: [TroveTerrainBucketV4]
        if incomingBuckets.isEmpty && totalCount > 0, let ex = existing, !ex.buckets.isEmpty, ex.totalCount == totalCount {
            effectiveBuckets = ex.buckets
        } else {
            effectiveBuckets = incomingBuckets
        }

        let bucketsChanged: Bool = {
            guard let ex = existing else { return true }
            if ex.buckets.count != effectiveBuckets.count { return true }
            if ex.totalCount != totalCount || abs(ex.totalHeight64 - totalHeight64) > 1.0 || ex.sortMode != sortMode {
                return true
            }
            return false
        }()

        let boundsChanged = (existing == nil)
            || (abs(existing!.minScrollY64 - minScrollY64) > 1.0)
            || (abs(existing!.maxScrollY64 - maxScrollY64) > 1.0)
            || (abs(existing!.viewportHeight - viewportHeight) > 1.0)
        let scrollMoved = (existing == nil) || (abs(existing!.scrollY64 - scrollY64) > 0.5)
        let scrollStateChanged = (existing == nil) || (existing!.isActivelyScrolling != isActivelyScrolling)

        guard bucketsChanged || boundsChanged || scrollMoved || scrollStateChanged else { return }

        let safeMinY = minScrollY64.isFinite ? minScrollY64 : 0.0
        let safeMaxY = max(safeMinY, maxScrollY64.isFinite ? maxScrollY64 : max(0.0, totalHeight64 - viewportHeight))
        let safeScrollY = min(safeMaxY, max(safeMinY, scrollY64.isFinite ? scrollY64 : safeMinY))

        let shouldBumpActivity = bucketsChanged || scrollMoved || isActivelyScrolling
        if shouldBumpActivity {
            nextActivitySeq &+= 1
        }
        let seq = shouldBumpActivity ? nextActivitySeq : (existing?.lastActivitySeq ?? nextActivitySeq)

        var snap: MacroTerrainHostSnapshot
        if bucketsChanged || existing == nil {
            let denom = max(1.0, totalHeight64)
            var ticks: [(Double, String)] = []
            ticks.reserveCapacity(min(28, sections.count))
            let strideStep = max(1, sections.count / 28)
            var idx = 0
            while idx < sections.count {
                let s = sections[idx]
                let frac = max(0.0, min(1.0, s.y64 / denom))
                ticks.append((frac, s.label))
                idx += strideStep
            }
            let profile = SmoothedTerrainProfile.build(from: effectiveBuckets)
            snap = MacroTerrainHostSnapshot(
                hostId: hostId,
                buckets: effectiveBuckets,
                profile: profile,
                totalHeight64: max(1.0, totalHeight64),
                minScrollY64: safeMinY,
                maxScrollY64: safeMaxY,
                scrollY64: safeScrollY,
                viewportHeight: max(1.0, viewportHeight),
                totalCount: totalCount,
                sortMode: sortMode,
                sectionTicks: ticks,
                isActivelyScrolling: isActivelyScrolling,
                lastActivitySeq: seq
            )
        } else {
            snap = existing!
            snap.minScrollY64 = safeMinY
            snap.maxScrollY64 = safeMaxY
            snap.scrollY64 = safeScrollY
            snap.viewportHeight = max(1.0, viewportHeight)
            snap.isActivelyScrolling = isActivelyScrolling
            snap.lastActivitySeq = seq
        }

        snapshotsByHostId[hostId] = snap

        // Keep legacy top-level properties synchronized for single-window / legacy callers
        self.activeHostId = hostId
        self.scrollY64 = snap.scrollY64
        self.viewportHeight = snap.viewportHeight
        if bucketsChanged {
            self.buckets = snap.buckets
            self.totalHeight64 = snap.totalHeight64
            self.totalCount = snap.totalCount
            self.sortMode = snap.sortMode
            self.sectionTicks = snap.sectionTicks
        }

        // Bound map size defensively if many transient windows were opened/closed
        if snapshotsByHostId.count > 12 {
            let liveHostIds = Self.discoverLiveWallHostIds()
            if !liveHostIds.isEmpty {
                snapshotsByHostId = snapshotsByHostId.filter { liveHostIds.contains($0.key) || $0.key == hostId }
                previewProvidersByHostId = previewProvidersByHostId.filter { liveHostIds.contains($0.key) || $0.key == hostId }
            }
        }
    }

    func requestJump(toFraction fraction: Double, hostId: UInt? = nil) {
        let targetHost = (hostId != nil && hostId != 0) ? hostId! : activeHostId
        let snap = snapshotsByHostId[targetHost]
        let clamped = max(0.0, min(1.0, fraction))
        let minY = snap?.minScrollY64 ?? 0.0
        let maxY = snap?.maxScrollY64 ?? max(0.0, totalHeight64 - viewportHeight)
        let targetY = minY + clamped * max(0.0, maxY - minY)

        nextActivitySeq &+= 1
        if var s = snap {
            s.scrollY64 = targetY
            s.isActivelyScrolling = true
            s.lastActivitySeq = nextActivitySeq
            snapshotsByHostId[targetHost] = s
        }
        if targetHost == activeHostId {
            scrollY64 = targetY
        }
        NotificationCenter.default.post(
            name: .troveWallTerrainJumpRequested,
            object: nil,
            userInfo: [
                "targetY64": targetY,
                "hostObjectId": targetHost,
            ]
        )
    }

    private static func discoverLiveWallHostIds() -> Set<UInt> {
        var ids = Set<UInt>()
        for win in NSApp.windows {
            if let root = win.contentView {
                collectWallHostIds(in: root, into: &ids)
            }
        }
        return ids
    }

    private static func collectWallHostIds(in view: NSView, into ids: inout Set<UInt>) {
        if view is MetalWallHostView {
            ids.insert(UInt(bitPattern: ObjectIdentifier(view)))
        }
        for sub in view.subviews {
            collectWallHostIds(in: sub, into: &ids)
        }
    }

    private static func syncWallHostsScrollerSuppression(in view: NSView) {
        if let wall = view as? MetalWallHostView {
            wall.syncTerrainScrollerSuppressionIfNeeded()
        }
        for sub in view.subviews {
            syncWallHostsScrollerSuppression(in: sub)
        }
    }
}

// MARK: - Three-Tier Liquid Glass Surfaces (macOS 26/27 -> macOS 15 -> Reduce Transparency)

private struct TroveTerrainExpandedRailSurface: ViewModifier {
    let isExpanded: Bool
    let isDark: Bool
    let contrast: ColorSchemeContrast
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        let shape = Capsule(style: .continuous)
        if !isExpanded {
            // Compact scroll-active rail: calm recessed whisper-thin track fitting inside the 16 pt gutter
            content
                .background(
                    shape.fill(
                        reduceTransparency
                            ? Color(nsColor: .controlBackgroundColor)
                            : Color.primary.opacity(isDark ? 0.085 : 0.055)
                    )
                )
                .overlay(
                    shape.strokeBorder(
                        contrast == .increased
                            ? Color.primary.opacity(0.38)
                            : TroveGlassTokens.specularBorder,
                        lineWidth: contrast == .increased ? 1.0 : 0.5
                    )
                )
        } else if reduceTransparency {
            content
                .background(shape.fill(Color(nsColor: .windowBackgroundColor)))
                .overlay(
                    shape.strokeBorder(
                        Color.primary.opacity(contrast == .increased ? 0.55 : 0.24),
                        lineWidth: contrast == .increased ? 1.5 : 1.0
                    )
                )
        } else {
            #if TROVE_SDK_26
            if #available(macOS 26.0, *) {
                content.glassEffect(Glass.regular.interactive(true), in: .capsule)
            } else {
                legacyExpandedSurface(content: content, shape: shape)
            }
            #else
            legacyExpandedSurface(content: content, shape: shape)
            #endif
        }
    }

    private func legacyExpandedSurface(content: Content, shape: Capsule) -> some View {
        content
            .background(.ultraThinMaterial, in: shape)
            .overlay(
                shape.strokeBorder(
                    contrast == .increased
                        ? Color.primary.opacity(0.45)
                        : TroveGlassTokens.specularBorder,
                    lineWidth: contrast == .increased ? 1.2 : 0.75
                )
            )
            .shadow(color: TroveGlassTokens.panelShadow, radius: 8, y: 2)
    }
}

private struct TroveTerrainPreviewPopoverSurface: ViewModifier {
    let cornerRadius: CGFloat
    let contrast: ColorSchemeContrast
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if reduceTransparency {
            content
                .background(shape.fill(Color(nsColor: .windowBackgroundColor)))
                .overlay(
                    shape.strokeBorder(
                        Color.primary.opacity(contrast == .increased ? 0.52 : 0.22),
                        lineWidth: contrast == .increased ? 1.5 : 1.0
                    )
                )
        } else {
            #if TROVE_SDK_26
            if #available(macOS 26.0, *) {
                content.glassEffect(
                    Glass.regular,
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
            } else {
                legacyPopoverSurface(content: content, shape: shape)
            }
            #else
            legacyPopoverSurface(content: content, shape: shape)
            #endif
        }
    }

    private func legacyPopoverSurface(content: Content, shape: RoundedRectangle) -> some View {
        content
            .background(.ultraThinMaterial, in: shape)
            .overlay(
                shape.strokeBorder(
                    contrast == .increased
                        ? Color.primary.opacity(0.42)
                        : TroveGlassTokens.specularBorder,
                    lineWidth: contrast == .increased ? 1.2 : 0.75
                )
            )
            .shadow(color: TroveGlassTokens.panelShadow, radius: 14, y: 5)
    }
}

// MARK: - Macro Terrain Scrollbar View (Architectural Fluid Rail + Gentle Idle Fade + Liquid Glass Scrub)

struct MacroTerrainScrollbarView: View {
    @ObservedObject private var terrainStore: MacroTerrainStateStore
    var isEnabled: Bool = true
    var enableAnimations: Bool = true
    var forceVisible: Bool = false
    var onJumpToY64: ((Double) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var appearsActive

    @ViewState private var hoveredFraction: Double? = nil
    @ViewState private var isPointerInsideRail: Bool = false
    @ViewState private var isScrubbing: Bool = false
    @ViewState private var isExpandedVisual: Bool = false
    @ViewState private var isIdleFaded: Bool = false
    @ViewState private var hoverPreview: MacroTerrainHoverPreview? = nil
    @ViewState private var hoverThumbImage: NSImage? = nil
    @ViewState private var hoverThumbTask: Task<Void, Never>? = nil
    @ViewState private var idleFadeTask: Task<Void, Never>? = nil
    @ViewState private var hoverExitTask: Task<Void, Never>? = nil
    @ViewState private var lastScrubSectionLabel: String? = nil
    @ViewState private var lastHapticTime: CFTimeInterval = 0.0
    @ViewState private var boundHostId: UInt = 0
    @ViewState private var boundWindowId: ObjectIdentifier? = nil

    /// Generous dwell duration after scrolling & momentum fully stop before starting gentle fade-out.
    private static let idleDwellSeconds: Double = 3.5
    /// Slow, non-abrupt dissolve duration so resting exit feels tranquil and never jarring.
    private static let fadeOutDuration: Double = 1.2
    /// Responsive wake-in duration when scrolling resumes or pointer enters the edge zone.
    private static let wakeInDuration: Double = 0.20
    /// Debounce before collapsing expanded rail on hover exit to eliminate accidental edge twitching.
    private static let hoverExitDebounceSeconds: Double = 0.14

    @MainActor
    init(
        store: MacroTerrainStateStore? = nil,
        isEnabled: Bool = true,
        enableAnimations: Bool = true,
        forceVisible: Bool = false,
        onJumpToY64: ((Double) -> Void)? = nil
    ) {
        self._terrainStore = ObservedObject(wrappedValue: store ?? .shared)
        self.isEnabled = isEnabled
        self.enableAnimations = enableAnimations
        self.forceVisible = forceVisible
        self.onJumpToY64 = onJumpToY64
    }

    private var animationsAllowed: Bool {
        enableAnimations && !reduceMotion
    }

    private var activeSnapshot: MacroTerrainHostSnapshot? {
        if boundHostId != 0, let snap = terrainStore.snapshot(forHostId: boundHostId) {
            return snap
        }
        // Fallback only when a single window is active (or before initial probe resolves)
        if terrainStore.snapshotsByHostId.count <= 1 {
            return terrainStore.snapshot(forHostId: nil)
        }
        return nil
    }

    private var isRailEligible: Bool {
        guard isEnabled || forceVisible else { return false }
        guard !terrainStore.isVisualTrailsDrawerOpen(forWindow: boundWindowId) else { return false }
        guard let snap = activeSnapshot else { return false }
        return (forceVisible && !snap.buckets.isEmpty) || snap.shouldShowAutoRail
    }

    private var effectiveRailOpacity: Double {
        if isScrubbing || hoveredFraction != nil || isExpandedVisual {
            return appearsActive ? 1.0 : 0.72
        }
        if isIdleFaded && !forceVisible {
            // W7: Keep a quiet resting hairline cue instead of vanishing to 0.0 so MacroTerrain remains discoverable
            return appearsActive ? 0.18 : 0.08
        }
        return appearsActive ? 0.94 : 0.56
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            // 0x0 non-hit-testing window probe binds this rail strictly to its own window's MetalWallHostView
            MacroTerrainWindowHostProbe(
                snapshotKey: terrainStore.snapshotsByHostId.count,
                boundHostValid: boundHostId != 0 && terrainStore.snapshotsByHostId[boundHostId] != nil
            ) { winId, wallHostId in
                if boundWindowId != winId {
                    boundWindowId = winId
                }
                if wallHostId != 0 && boundHostId != wallHostId {
                    boundHostId = wallHostId
                }
            }
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)

            if isRailEligible, let snap = activeSnapshot {
                GeometryReader { geo in
                    let railH = max(64.0, geo.size.height)
                    let railW: CGFloat = isExpandedVisual ? 18.0 : 10.0

                    topographyRail(snapshot: snap, railWidth: railW, railHeight: railH)
                        .frame(width: railW, height: railH)
                        .opacity(effectiveRailOpacity)
                        .animation(
                            animationsAllowed
                                ? (isIdleFaded
                                    ? .easeInOut(duration: Self.fadeOutDuration)
                                    : .easeOut(duration: Self.wakeInDuration))
                                : nil,
                            value: isIdleFaded
                        )
                        .animation(
                            animationsAllowed
                                ? .spring(response: 0.26, dampingFraction: 0.86)
                                : nil,
                            value: isExpandedVisual
                        )
                        .animation(
                            animationsAllowed ? .easeOut(duration: 0.18) : nil,
                            value: appearsActive
                        )
                        .frame(width: 20.0, height: railH, alignment: .trailing)
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let loc):
                                isPointerInsideRail = true
                                cancelHoverExitDebounce()
                                wakeRailImmediately()
                                if !isExpandedVisual {
                                    isExpandedVisual = true
                                }
                                let frac = max(0.0, min(1.0, Double(loc.y / max(1.0, railH))))
                                updateHover(fraction: frac, snapshot: snap)
                            case .ended:
                                isPointerInsideRail = false
                                if !isScrubbing {
                                    scheduleHoverExitCleanup(snapshot: snap)
                                }
                            }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { val in
                                    cancelHoverExitDebounce()
                                    wakeRailImmediately()
                                    isScrubbing = true
                                    if !isExpandedVisual {
                                        isExpandedVisual = true
                                    }
                                    let frac = max(0.0, min(1.0, Double(val.location.y / max(1.0, railH))))
                                    updateHover(fraction: frac, snapshot: snap)
                                    jumpToFraction(frac, snapshot: snap)
                                }
                                .onEnded { val in
                                    let frac = max(0.0, min(1.0, Double(val.location.y / max(1.0, railH))))
                                    jumpToFraction(frac, snapshot: snap)
                                    isScrubbing = false
                                    lastScrubSectionLabel = nil
                                    if !isPointerInsideRail {
                                        scheduleHoverExitCleanup(snapshot: snap)
                                    } else {
                                        reconcileIdleFadeTimer(snapshot: snap)
                                    }
                                }
                        )
                        // Floating preview capsule sits strictly in a non-hit-testing overlay to the LEFT of the 20pt rail
                        .overlay(alignment: .topTrailing) {
                            if let frac = hoveredFraction, let preview = hoverPreview {
                                let capsuleHalfH: CGFloat = 35.0
                                let clampedY = max(capsuleHalfH, min(railH - capsuleHalfH, CGFloat(frac) * railH))
                                hoverPreviewCapsule(preview: preview, fraction: frac, hasChromatic: snap.profile.hasChromaticPalette)
                                    .fixedSize()
                                    .offset(x: -28.0, y: clampedY - capsuleHalfH)
                                    .allowsHitTesting(false)
                                    .transition(.opacity)
                            }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(TroveL10n.t("terrain.scrollbar.a11y", fallback: "宏观地形滚动轨"))
                        .accessibilityValue(
                            TroveL10n.f(
                                "terrain.scrollbar.a11y_val",
                                fallback: "%lld%% · 共 %lld 项",
                                Int((snap.scrollFraction * 100.0).rounded()),
                                snap.totalCount
                            )
                        )
                        .accessibilityAdjustableAction { dir in
                            wakeRailImmediately()
                            let step = 0.05
                            let cur = snap.scrollFraction
                            switch dir {
                            case .increment:
                                jumpToFraction(min(1.0, cur + step), snapshot: snap)
                            case .decrement:
                                jumpToFraction(max(0.0, cur - step), snapshot: snap)
                            @unknown default:
                                break
                            }
                        }
                }
                .frame(width: 20.0)
                .troveOnChange(of: snap.lastActivitySeq, initial: true) { _, _ in
                    wakeRailImmediately()
                    reconcileIdleFadeTimer(snapshot: snap)
                }
                .troveOnChange(of: snap.isActivelyScrolling) { _, scrolling in
                    if scrolling {
                        wakeRailImmediately()
                    } else {
                        reconcileIdleFadeTimer(snapshot: snap)
                    }
                }
                .onDisappear {
                    cancelAllTransientTasks()
                }
            }
        }
    }

    // MARK: - Smooth Idle Dwell & Hover Exit Debounce (Zero Twitch / Zero Mid-Scroll Fade)

    private func wakeRailImmediately() {
        idleFadeTask?.cancel()
        idleFadeTask = nil
        if isIdleFaded {
            isIdleFaded = false
        }
    }

    private func reconcileIdleFadeTimer(snapshot snap: MacroTerrainHostSnapshot) {
        idleFadeTask?.cancel()
        idleFadeTask = nil

        guard !forceVisible else {
            isIdleFaded = false
            return
        }
        // Never begin dwell countdown while scrolling, momentum coasting, hovering, or scrubbing
        guard !snap.isActivelyScrolling, !isScrubbing, hoveredFraction == nil, !isExpandedVisual else {
            if isIdleFaded { isIdleFaded = false }
            return
        }

        let dwellNs = UInt64(Self.idleDwellSeconds * 1_000_000_000)
        idleFadeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: dwellNs)
            guard !Task.isCancelled else { return }
            guard !isScrubbing, hoveredFraction == nil, !isExpandedVisual else { return }
            if let latest = activeSnapshot, latest.isActivelyScrolling {
                return
            }
            isIdleFaded = true
        }
    }

    private func cancelHoverExitDebounce() {
        hoverExitTask?.cancel()
        hoverExitTask = nil
    }

    private func scheduleHoverExitCleanup(snapshot snap: MacroTerrainHostSnapshot) {
        cancelHoverExitDebounce()
        let debounceNs = UInt64(Self.hoverExitDebounceSeconds * 1_000_000_000)
        hoverExitTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: debounceNs)
            guard !Task.isCancelled, !isScrubbing else { return }
            clearHover()
            isExpandedVisual = false
            reconcileIdleFadeTimer(snapshot: activeSnapshot ?? snap)
        }
    }

    private func cancelAllTransientTasks() {
        hoverThumbTask?.cancel()
        hoverThumbTask = nil
        idleFadeTask?.cancel()
        idleFadeTask = nil
        hoverExitTask?.cancel()
        hoverExitTask = nil
    }

    // MARK: - Architectural Fluid Topography Rail

    private func topographyRail(
        snapshot snap: MacroTerrainHostSnapshot,
        railWidth: CGFloat,
        railHeight: CGFloat
    ) -> some View {
        let profile = snap.profile
        let isDark = (colorScheme == .dark)
        let isExpanded = isExpandedVisual
        let capInsetV: CGFloat = 3.5
        let usableH = max(24.0, railHeight - capInsetV * 2.0)

        let thumbRatio = max(0.04, min(1.0, snap.viewportHeight / max(1.0, snap.totalHeight64)))
        let thumbH = min(usableH, max(24.0, CGFloat(thumbRatio) * usableH))
        let thumbY = capInsetV + CGFloat(snap.scrollFraction) * max(0.0, usableH - thumbH)
        let thumbW = max(5.0, railWidth - 4.0)

        return ZStack(alignment: .top) {
            Canvas(opaque: false, rendersAsynchronously: true) { ctx, size in
                let innerTop: CGFloat = capInsetV
                let innerBottom: CGFloat = max(innerTop + 4.0, size.height - capInsetV)
                let innerH = innerBottom - innerTop
                guard innerH > 4.0 else { return }

                let densities = profile.densities
                let n = densities.count
                guard n > 0 else { return }

                // 1. Smooth organic fluid contour path (eliminates raw 256-row barcode teeth)
                let padLeft: CGFloat = 2.0
                let padRight: CGFloat = 2.0
                let rightEdge = size.width - padRight
                let maxRibbonW = max(2.5, size.width - padLeft - padRight)
                let contourSamples = min(72, max(16, n))

                var leftPoints: [CGPoint] = []
                leftPoints.reserveCapacity(contourSamples)
                for s in 0..<contourSamples {
                    let t = CGFloat(s) / CGFloat(max(1, contourSamples - 1))
                    let idxF = Double(t) * Double(n - 1)
                    let i0 = max(0, min(n - 1, Int(floor(idxF))))
                    let i1 = max(0, min(n - 1, i0 + 1))
                    let frac = idxF - Double(i0)
                    let d = densities[i0] * (1.0 - frac) + densities[i1] * frac
                    // Soft organic taper at top and bottom tips to harmonize with capsule caps
                    let endTaper = min(1.0, min(t * 14.0, (1.0 - t) * 14.0))
                    let w = max(1.5, maxRibbonW * CGFloat(d) * (0.65 + 0.35 * endTaper))
                    let y = innerTop + t * innerH
                    leftPoints.append(CGPoint(x: max(padLeft, rightEdge - w), y: y))
                }

                var contour = Path()
                contour.move(to: CGPoint(x: rightEdge, y: innerTop))
                contour.addLine(to: CGPoint(x: rightEdge, y: innerBottom))
                if let lastPt = leftPoints.last {
                    contour.addLine(to: lastPt)
                }
                if leftPoints.count >= 2 {
                    for idx in stride(from: leftPoints.count - 1, through: 1, by: -1) {
                        let cur = leftPoints[idx]
                        let prev = leftPoints[idx - 1]
                        let mid = CGPoint(x: (cur.x + prev.x) * 0.5, y: (cur.y + prev.y) * 0.5)
                        contour.addQuadCurve(to: mid, control: cur)
                    }
                    contour.addLine(to: leftPoints[0])
                }
                contour.closeSubpath()

                if profile.hasChromaticPalette && profile.colorStops.count >= 2 {
                    let ribbonAlpha: Double = isExpanded
                        ? (isDark ? 0.74 : 0.66)
                        : (isDark ? 0.52 : 0.44)
                    let stops: [Gradient.Stop] = profile.colorStops.enumerated().map { idx, rgb in
                        let loc = CGFloat(idx) / CGFloat(profile.colorStops.count - 1)
                        // Gently lift dark colors in Light Mode so ribbon stays luminous instead of muddy
                        let lift: Double = isDark ? 0.06 : 0.16
                        let r = min(1.0, rgb.x * (1.0 - lift) + (isDark ? 0.08 : 0.85) * lift)
                        let g = min(1.0, rgb.y * (1.0 - lift) + (isDark ? 0.08 : 0.85) * lift)
                        let b = min(1.0, rgb.z * (1.0 - lift) + (isDark ? 0.10 : 0.88) * lift)
                        return Gradient.Stop(
                            color: Color(.displayP3, red: r, green: g, blue: b, opacity: ribbonAlpha),
                            location: loc
                        )
                    }
                    ctx.fill(
                        contour,
                        with: .linearGradient(
                            Gradient(stops: stops),
                            startPoint: CGPoint(x: size.width * 0.5, y: innerTop),
                            endPoint: CGPoint(x: size.width * 0.5, y: innerBottom)
                        )
                    )
                } else {
                    // Uncolored library: clean adaptive semantic neutral gradient (zero muddy fallback gray)
                    let baseAlpha: Double = isExpanded
                        ? (isDark ? 0.22 : 0.15)
                        : (isDark ? 0.15 : 0.10)
                    let edgeAlpha: Double = baseAlpha * 0.65
                    ctx.fill(
                        contour,
                        with: .linearGradient(
                            Gradient(colors: [
                                Color.primary.opacity(edgeAlpha),
                                Color.primary.opacity(baseAlpha),
                                Color.primary.opacity(edgeAlpha),
                            ]),
                            startPoint: CGPoint(x: size.width * 0.5, y: innerTop),
                            endPoint: CGPoint(x: size.width * 0.5, y: innerBottom)
                        )
                    )
                }

                // 2. Subtle grouped section ticks (only when grouping is active)
                if snap.sectionTicks.count > 1 {
                    let tickAlpha = isExpanded ? (isDark ? 0.26 : 0.20) : (isDark ? 0.14 : 0.10)
                    let tickColor = Color.primary.opacity(tickAlpha)
                    for tick in snap.sectionTicks where tick.fraction > 0.01 && tick.fraction < 0.99 {
                        let y = innerTop + CGFloat(tick.fraction) * innerH
                        let tickRect = CGRect(x: padLeft + 0.5, y: y - 0.5, width: max(2.0, maxRibbonW - 1.0), height: 1.0)
                        ctx.fill(Path(roundedRect: tickRect, cornerRadius: 0.5), with: .color(tickColor))
                    }
                }

                // 3. Quantized semantic micro-jewel pips (★4+ warm amber & HDR glacial cyan)
                // Always spaced on a fixed >= 6.5 pt pitch with >= 3.9 pt breathing gaps so pips NEVER fuse into a glitch stripe.
                let showStar4Pips = profile.star4Coverage > 0.0 && profile.star4Coverage <= 0.72
                let showHDRPips = profile.hdrCoverage > 0.0 && profile.hdrCoverage <= 0.72
                if showStar4Pips || showHDRPips {
                    let slotPitch: CGFloat = 6.5
                    let slotCount = max(1, Int(floor(innerH / slotPitch)))
                    let flags = profile.bucketFlags
                    let hoverY: CGFloat? = hoveredFraction.map { innerTop + CGFloat($0) * innerH }
                    let basePipW: CGFloat = isExpanded ? 2.2 : 1.5
                    let basePipH: CGFloat = isExpanded ? 2.5 : 1.9
                    let baseAlpha: Double = isExpanded
                        ? (isDark ? 0.88 : 0.82)
                        : (isDark ? 0.56 : 0.46)

                    for s in 0..<slotCount {
                        let slotY0 = innerTop + CGFloat(s) * slotPitch
                        let slotCenterY = slotY0 + slotPitch * 0.5
                        let f0 = Double(s) / Double(slotCount)
                        let f1 = Double(s + 1) / Double(slotCount)
                        let b0 = max(0, min(flags.count - 1, Int(floor(f0 * Double(flags.count)))))
                        let b1 = max(b0, min(flags.count - 1, Int(ceil(f1 * Double(flags.count))) - 1))

                        var hasStar4 = false
                        var hasHDR = false
                        for bi in b0...b1 {
                            let fl = flags[bi]
                            if showStar4Pips && (fl & 4) != 0 { hasStar4 = true }
                            if showHDRPips && (fl & 2) != 0 { hasHDR = true }
                            if hasStar4 && hasHDR { break }
                        }
                        guard hasStar4 || hasHDR else { continue }

                        let isNearHover: Bool = {
                            guard let hy = hoverY else { return false }
                            return abs(slotCenterY - hy) <= slotPitch * 0.75
                        }()
                        let pipW = isNearHover ? (basePipW + 0.5) : basePipW
                        let pipH = isNearHover ? (basePipH + 0.8) : basePipH
                        let pipAlpha = isNearHover ? 0.96 : baseAlpha

                        let rightPipX = rightEdge - pipW - 0.5
                        if hasStar4 {
                            let rect = CGRect(x: rightPipX, y: slotCenterY - pipH * 0.5, width: pipW, height: pipH)
                            ctx.fill(
                                Path(roundedRect: rect, cornerRadius: pipW * 0.5),
                                with: .color(Color.orange.opacity(pipAlpha))
                            )
                        }
                        if hasHDR {
                            let hdrX = (hasStar4 && isExpanded) ? (rightPipX - pipW - 1.5) : rightPipX
                            if !hasStar4 || isExpanded {
                                let rect = CGRect(x: hdrX, y: slotCenterY - pipH * 0.5, width: pipW, height: pipH)
                                ctx.fill(
                                    Path(roundedRect: rect, cornerRadius: pipW * 0.5),
                                    with: .color(Color.cyan.opacity(pipAlpha))
                                )
                            }
                        }
                    }
                }
            }
            .clipShape(Capsule(style: .continuous))
            .modifier(
                TroveTerrainExpandedRailSurface(
                    isExpanded: isExpanded,
                    isDark: isDark,
                    contrast: contrast,
                    reduceTransparency: reduceTransparency
                )
            )

            // Concentric Capsule viewport indicator thumb
            Capsule(style: .continuous)
                .fill(
                    isExpanded
                        ? Color.accentColor.opacity(isScrubbing ? 0.28 : 0.16)
                        : Color.primary.opacity(isDark ? 0.42 : 0.30)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            isExpanded
                                ? Color.accentColor.opacity(isScrubbing ? 0.96 : 0.86)
                                : Color.primary.opacity(contrast == .increased ? 0.48 : 0.14),
                            lineWidth: isExpanded ? (isScrubbing ? 1.5 : 1.2) : 0.5
                        )
                )
                .frame(width: thumbW, height: thumbH)
                .offset(y: thumbY)
                .allowsHitTesting(false)

            // Crisp hover cursor hairline
            if let frac = hoveredFraction {
                let cursorY = capInsetV + CGFloat(frac) * usableH
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(isDark ? 0.82 : 0.72))
                    .frame(width: max(6.0, railWidth - 4.0), height: 1.5)
                    .offset(y: cursorY - 0.75)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Liquid Glass Hover Preview Capsule

    private func hoverPreviewCapsule(
        preview: MacroTerrainHoverPreview,
        fraction: Double,
        hasChromatic: Bool
    ) -> some View {
        let swatch = Color(
            .displayP3,
            red: Double(preview.dominantColor.x) / 255.0,
            green: Double(preview.dominantColor.y) / 255.0,
            blue: Double(preview.dominantColor.z) / 255.0
        )
        let pct = Int((max(0.0, min(1.0, fraction)) * 100.0).rounded())

        return HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: TroveGlassTokens.thumbRadius, style: .continuous)
                    .fill(hasChromatic ? swatch.opacity(0.28) : TroveGlassTokens.recessedWellFill)
                if let img = hoverThumbImage {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "photo")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: TroveGlassTokens.thumbRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: TroveGlassTokens.thumbRadius, style: .continuous)
                    .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.6)
            )

            VStack(alignment: .leading, spacing: 4) {
                if let sec = preview.sectionLabel, !sec.isEmpty {
                    Text(sec)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                } else {
                    Text(preview.itemName.isEmpty ? "#\(preview.approxRank)" : preview.itemName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }

                Text("#\(TroveFormat.count(preview.approxRank)) / \(TroveFormat.count(preview.totalItems)) · \(pct)%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)

                HStack(spacing: 4) {
                    if hasChromatic {
                        Circle()
                            .fill(swatch)
                            .frame(width: 8, height: 8)
                            .overlay(
                                Circle()
                                    .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.5)
                            )
                            .accessibilityHidden(true)
                    }
                    Text(TroveL10n.f("terrain.bucket.count", fallback: "本区 %lld 项", Int(preview.bucketCount)))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if (preview.flags & 4) != 0 {
                        terrainSemanticChip(text: "★4+", tint: .orange)
                    }
                    if (preview.flags & 2) != 0 {
                        terrainSemanticChip(text: "HDR", tint: .cyan)
                    }
                    if (preview.flags & 1) != 0 {
                        terrainSemanticChip(text: "VID", tint: .secondary)
                    }
                }

                // W7: Compact micro-legend explaining the amber (★4+) and cyan (HDR) jewel pips on the rail
                HStack(spacing: 8) {
                    HStack(spacing: 3) {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 5, height: 5)
                        Text("★4+")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.tertiary)
                    }
                    HStack(spacing: 3) {
                        Circle()
                            .fill(Color.cyan)
                            .frame(width: 5, height: 5)
                        Text("HDR")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.top, 1)
            }
            .frame(maxWidth: 168, alignment: .leading)
        }
        .padding(8)
        .modifier(
            TroveTerrainPreviewPopoverSurface(
                cornerRadius: TroveGlassTokens.popoverRadius,
                contrast: contrast,
                reduceTransparency: reduceTransparency
            )
        )
    }

    private func terrainSemanticChip(text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule(style: .continuous))
    }

    // MARK: - Hover & Scrub Coordination

    private func updateHover(fraction: Double, snapshot snap: MacroTerrainHostSnapshot) {
        let count = snap.buckets.count
        guard count > 0 else { return }
        hoveredFraction = fraction
        let bucketIdx = max(0, min(count - 1, Int(floor(fraction * Double(count)))))
        if hoverPreview?.bucketIndex == bucketIdx { return }

        let nextPreview: MacroTerrainHoverPreview
        let provider = terrainStore.previewProvider(forHostId: snap.hostId)
        if let provided = provider?(bucketIdx) {
            nextPreview = provided
        } else {
            let b = snap.buckets[bucketIdx]
            let rank = max(1, min(snap.totalCount, Int((fraction * Double(snap.totalCount)).rounded())))
            let secLabel = snap.sectionTicks.last(where: { $0.fraction <= fraction + 0.005 })?.label
            nextPreview = MacroTerrainHoverPreview(
                bucketIndex: bucketIdx,
                totalBuckets: count,
                approxRank: rank,
                totalItems: snap.totalCount,
                itemId: "",
                itemName: secLabel ?? "#\(rank)",
                sectionLabel: secLabel,
                thumbPath: nil,
                flags: b.flags,
                dominantColor: SIMD3<UInt8>(b.avg_r, b.avg_g, b.avg_b),
                bucketCount: b.count
            )
        }

        // Tactile detent when scrubbing across grouped section boundaries
        if isScrubbing,
           let nextSec = nextPreview.sectionLabel,
           !nextSec.isEmpty,
           lastScrubSectionLabel != nil,
           lastScrubSectionLabel != nextSec
        {
            let now = CACurrentMediaTime()
            if (now - lastHapticTime) >= 0.09 {
                lastHapticTime = now
                TroveHaptics.perform(.snapAlignment)
            }
        }
        lastScrubSectionLabel = nextPreview.sectionLabel

        hoverPreview = nextPreview
        loadHoverThumb(path: nextPreview.thumbPath)
    }

    private func loadHoverThumb(path: String?) {
        hoverThumbTask?.cancel()
        guard let path, !path.isEmpty, !ICloudPlatformService.isDataless(path: path) else {
            hoverThumbImage = nil
            return
        }
        hoverThumbTask = Task.detached(priority: .userInitiated) {
            let cg = AICoreMLSupport.loadCGImage(path: path, maxSide: 128)
            let img = cg.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.hoverThumbImage = img
            }
        }
    }

    private func clearHover() {
        hoverThumbTask?.cancel()
        hoverThumbTask = nil
        hoveredFraction = nil
        hoverPreview = nil
        hoverThumbImage = nil
        lastScrubSectionLabel = nil
    }

    private func jumpToFraction(_ fraction: Double, snapshot snap: MacroTerrainHostSnapshot) {
        let clamped = max(0.0, min(1.0, fraction))
        if let onJumpToY64 {
            let targetY = snap.minScrollY64 + clamped * max(0.0, snap.maxScrollY64 - snap.minScrollY64)
            onJumpToY64(targetY)
        } else {
            terrainStore.requestJump(toFraction: clamped, hostId: snap.hostId)
        }
    }
}

/// Zero-size window probe locating this window's own `MetalWallHostView` for multi-window isolation.
private struct MacroTerrainWindowHostProbe: NSViewRepresentable {
    let snapshotKey: Int
    let boundHostValid: Bool
    let onResolve: (ObjectIdentifier?, UInt) -> Void

    @MainActor
    final class Coordinator {
        var onResolve: ((ObjectIdentifier?, UInt) -> Void)?
        private var lastWindowId: ObjectIdentifier?
        private var lastHostId: UInt = 0

        func resolve(window: NSWindow?, force: Bool = false) {
            let winId = window.map(ObjectIdentifier.init)
            var foundHostId: UInt = 0
            if let root = window?.contentView {
                foundHostId = Self.findWallHostId(in: root)
            }
            guard force || winId != lastWindowId || foundHostId != lastHostId else { return }
            lastWindowId = winId
            lastHostId = foundHostId
            DispatchQueue.main.async { [weak self] in
                self?.onResolve?(winId, foundHostId)
            }
        }

        private static func findWallHostId(in view: NSView) -> UInt {
            if view is MetalWallHostView {
                return UInt(bitPattern: ObjectIdentifier(view))
            }
            for sub in view.subviews {
                let hit = findWallHostId(in: sub)
                if hit != 0 { return hit }
            }
            return 0
        }
    }

    func makeCoordinator() -> Coordinator {
        let c = Coordinator()
        c.onResolve = onResolve
        return c
    }

    func makeNSView(context: Context) -> TroveSafeWindowObserverView {
        let v = TroveSafeWindowObserverView(frame: .zero)
        let coordinator = context.coordinator
        coordinator.onResolve = onResolve
        v.onWindowChanged = { [weak coordinator] win in
            coordinator?.resolve(window: win, force: true)
        }
        return v
    }

    func updateNSView(_ nsView: TroveSafeWindowObserverView, context: Context) {
        let _ = snapshotKey
        context.coordinator.onResolve = onResolve
        context.coordinator.resolve(window: nsView.liveWindow, force: !boundHostValid)
    }

    static func dismantleNSView(_ nsView: TroveSafeWindowObserverView, coordinator: Coordinator) {
        nsView.teardownObserver()
        coordinator.onResolve = nil
    }
}
