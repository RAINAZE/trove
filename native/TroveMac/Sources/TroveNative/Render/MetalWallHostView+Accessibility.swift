import AppKit
import CTroveFFI
import Foundation
import ObjectiveC

// MARK: - O(Visible) Viewport NSAccessibility Proxy Pool for 500k Metal Asset Wall

/// Lightweight `NSAccessibilityElement` proxy representing a single currently-visible asset card
/// on the Metal wall. Materialized strictly on demand when VoiceOver / Assistive Technologies
/// query the viewport — **zero render-loop overhead** and **O(Visible)** bounded memory (`<= 120` cards).
final class WallCardAccessibilityElement: NSAccessibilityElement {
    private(set) var itemIdx: UInt32
    private(set) var rectV4: TroveCardRectV4
    private weak var hostView: MetalWallHostView?
    private weak var containerView: WallDocumentView?

    private var cachedTitle: String = ""
    private var cachedTypeSummary: String = ""
    private var cachedTagCount: Int = 0
    private var cachedMetaRev: UInt64 = UInt64.max

    init(
        itemIdx: UInt32,
        rectV4: TroveCardRectV4,
        hostView: MetalWallHostView,
        containerView: WallDocumentView
    ) {
        self.itemIdx = itemIdx
        self.rectV4 = rectV4
        self.hostView = hostView
        self.containerView = containerView
        super.init()
        setAccessibilityParent(containerView)
        setAccessibilityRole(.cell)
        setAccessibilityIdentifier("trove.wall.card.\(itemIdx)")
    }

    func update(
        rectV4: TroveCardRectV4,
        hostView: MetalWallHostView,
        containerView: WallDocumentView
    ) {
        self.rectV4 = rectV4
        self.hostView = hostView
        self.containerView = containerView
        setAccessibilityParent(containerView)
    }

    @MainActor
    private func refreshBriefMetadataIfNeeded() {
        guard let st = hostView?.appState, let lib = st.libHandle else { return }
        let rev = lib.rev
        guard cachedMetaRev != rev else { return }
        cachedMetaRev = rev

        if let brief = lib.itemBrief(itemIdx: itemIdx) {
            cachedTitle = brief.name.isEmpty
                ? TroveL10n.f("a11y.wall.card.untitled", fallback: "未命名素材 #%u", itemIdx + 1)
                : brief.name
            cachedTagCount = brief.tags.count
            let ext = brief.ext.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let domainLabel = rectV4.assetDomain.displayName
            cachedTypeSummary = ext.isEmpty ? domainLabel : "\(domainLabel) · \(ext)"
        } else {
            cachedTitle = TroveL10n.f("a11y.wall.card.untitled", fallback: "未命名素材 #%u", itemIdx + 1)
            cachedTagCount = 0
            cachedTypeSummary = rectV4.assetDomain.displayName
        }
    }

    override func isAccessibilityElement() -> Bool {
        true
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .cell
    }

    override func accessibilityRoleDescription() -> String? {
        TroveL10n.t("a11y.wall.card.role_desc", fallback: "素材卡片")
    }

    override func accessibilityIdentifier() -> String {
        "trove.wall.card.\(itemIdx)"
    }

    override func accessibilityFrame() -> NSRect {
        MainActor.assumeIsolated {
            guard let docView = containerView, let window = docView.window else {
                return .zero
            }
            let localRect = NSRect(
                x: CGFloat(rectV4.x),
                y: CGFloat(rectV4.y),
                width: CGFloat(max(1.0, rectV4.w)),
                height: CGFloat(max(1.0, rectV4.h))
            )
            let inWindow = docView.convert(localRect, to: nil)
            return window.convertToScreen(inWindow)
        }
    }

    override func accessibilityLabel() -> String? {
        MainActor.assumeIsolated {
            refreshBriefMetadataIfNeeded()
            var parts: [String] = [cachedTitle]
            if !cachedTypeSummary.isEmpty {
                parts.append(cachedTypeSummary)
            }
            let star = Int(rectV4.star)
            if star > 0 {
                parts.append(TroveL10n.f("a11y.wall.card.stars", fallback: "%d 星", star))
            }
            if rectV4.triage_flag == 1 {
                parts.append(TroveL10n.t("scope.pick", fallback: "精选"))
            } else if rectV4.triage_flag == 2 {
                parts.append(TroveL10n.t("scope.reject", fallback: "淘汰"))
            }
            if cachedTagCount > 0 {
                parts.append(TroveL10n.f("a11y.wall.card.tag_count", fallback: "%d 个标签", cachedTagCount))
            }
            return parts.joined(separator: "，")
        }
    }

    override func accessibilityValue() -> Any? {
        let star = Int(rectV4.star)
        return star > 0 ? TroveL10n.f("a11y.wall.card.stars", fallback: "%d 星", star) : nil
    }

    override func isAccessibilitySelected() -> Bool {
        MainActor.assumeIsolated {
            guard let st = hostView?.appState else { return false }
            return st.selectedItemIndices.contains(itemIdx)
        }
    }

    override func setAccessibilitySelected(_ selected: Bool) {
        MainActor.assumeIsolated {
            guard let host = hostView, let st = host.appState else { return }
            if selected {
                st.setSelection([itemIdx], primary: itemIdx)
                host.scrollItemIntoView(rectV4: rectV4, smooth: true)
            } else if st.selectedItemIndices.contains(itemIdx) {
                var next = st.selectedItemIndices
                next.remove(itemIdx)
                let nextPrimary = (st.primarySelectedIndex == itemIdx) ? next.min() : st.primarySelectedIndex
                st.setSelection(next, primary: nextPrimary)
            }
            if let doc = containerView {
                NSAccessibility.post(element: doc, notification: .selectedChildrenChanged)
            }
        }
    }

    override func accessibilityPerformPress() -> Bool {
        MainActor.assumeIsolated {
            guard let host = hostView, let st = host.appState else { return false }
            st.setSelection([itemIdx], primary: itemIdx)
            host.scrollItemIntoView(rectV4: rectV4, smooth: false)
            st.openLightbox(itemIdx: itemIdx)
            return true
        }
    }

    override func accessibilityPerformPick() -> Bool {
        MainActor.assumeIsolated {
            guard let host = hostView, let st = host.appState else { return false }
            st.setSelection([itemIdx], primary: itemIdx)
            host.scrollItemIntoView(rectV4: rectV4, smooth: true)
            if let doc = containerView {
                NSAccessibility.post(element: doc, notification: .selectedChildrenChanged)
            }
            return true
        }
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        let hostAndWritable: (MetalWallHostView, Bool)? = MainActor.assumeIsolated {
            guard let host = hostView, let st = host.appState else { return nil }
            return (host, st.isWritable)
        }
        guard let (host, isWritable) = hostAndWritable else { return nil }
        var actions: [NSAccessibilityCustomAction] = []

        let selectTitle = isAccessibilitySelected()
            ? TroveL10n.t("a11y.wall.action.deselect", fallback: "取消选中")
            : TroveL10n.t("a11y.wall.action.select", fallback: "选中素材")
        actions.append(NSAccessibilityCustomAction(name: selectTitle) { [weak self] in
            guard let self else { return false }
            self.setAccessibilitySelected(!self.isAccessibilitySelected())
            return true
        })

        actions.append(NSAccessibilityCustomAction(
            name: TroveL10n.t("a11y.wall.action.open_preview", fallback: "打开预览")
        ) { [weak self] in
            self?.accessibilityPerformPress() ?? false
        })

        if isWritable {
            actions.append(NSAccessibilityCustomAction(
                name: TroveL10n.t("a11y.wall.action.mark_pick", fallback: "标记为精选")
            ) { [weak self, weak host] in
                MainActor.assumeIsolated {
                    guard let self, let st = host?.appState else { return false }
                    st.setSelection([self.itemIdx], primary: self.itemIdx)
                    st.setTriageForSelection(.pick)
                    return true
                }
            })

            let starTarget = rectV4.star == 5 ? 0 : 5
            let rateName = starTarget == 5
                ? TroveL10n.t("a11y.wall.action.rate_5", fallback: "评为 5 星")
                : TroveL10n.t("a11y.wall.action.clear_rating", fallback: "清除星级")
            actions.append(NSAccessibilityCustomAction(name: rateName) { [weak self, weak host] in
                MainActor.assumeIsolated {
                    guard let self, let st = host?.appState else { return false }
                    st.setSelection([self.itemIdx], primary: self.itemIdx)
                    st.updateSelectedItems(spec: ["star": starTarget])
                    return true
                }
            })
        }
        return actions
    }
}

/// Bounded viewport proxy pool attached lazily to `MetalWallHostView` via associated object.
/// Guarantees strict `O(Visible)` memory (`<= 120` active elements) and zero impact on the
/// 120 Hz Metal render loop.
@MainActor
final class WallAccessibilityProxyPool {
    static let maxVisibleProxies = 120

    private var poolByItemIdx: [UInt32: WallCardAccessibilityElement] = [:]
    private var orderedVisibleElements: [WallCardAccessibilityElement] = []

    func clear() {
        poolByItemIdx.removeAll(keepingCapacity: false)
        orderedVisibleElements.removeAll(keepingCapacity: false)
    }

    func visibleElements(for hostView: MetalWallHostView) -> [WallCardAccessibilityElement] {
        guard let layout = hostView.activeLayout, layout.count > 0 else {
            if !poolByItemIdx.isEmpty { clear() }
            return []
        }

        let scrollY = hostView.currentScrollY64
        let viewH = Double(max(1.0, hostView.bounds.height))
        let minY = scrollY
        let maxY = scrollY + viewH

        var visibleRects: [TroveCardRectV4] = []
        visibleRects.reserveCapacity(min(layout.count, Self.maxVisibleProxies))

        layout.visitVisibleRectsV4(minY: minY, maxY: maxY) { _, rect in
            visibleRects.append(rect)
            return visibleRects.count < Self.maxVisibleProxies
        }

        // Deterministic reading order for VoiceOver: top-to-bottom rows, left-to-right columns.
        visibleRects.sort { lhs, rhs in
            if abs(lhs.y - rhs.y) > 4.0 {
                return lhs.y < rhs.y
            }
            return lhs.x < rhs.x
        }

        let docView = hostView.documentView
        var nextOrdered: [WallCardAccessibilityElement] = []
        nextOrdered.reserveCapacity(visibleRects.count)
        var activeIds = Set<UInt32>(minimumCapacity: visibleRects.count)

        for rect in visibleRects {
            let idx = rect.item_idx
            activeIds.insert(idx)
            if let existing = poolByItemIdx[idx] {
                existing.update(rectV4: rect, hostView: hostView, containerView: docView)
                nextOrdered.append(existing)
            } else {
                let created = WallCardAccessibilityElement(
                    itemIdx: idx,
                    rectV4: rect,
                    hostView: hostView,
                    containerView: docView
                )
                poolByItemIdx[idx] = created
                nextOrdered.append(created)
            }
        }

        // Prune off-screen proxies to keep memory strictly O(Visible).
        if poolByItemIdx.count > activeIds.count {
            poolByItemIdx = poolByItemIdx.filter { activeIds.contains($0.key) }
        }
        orderedVisibleElements = nextOrdered
        return orderedVisibleElements
    }

    func selectedVisibleElements(for hostView: MetalWallHostView) -> [WallCardAccessibilityElement] {
        guard let selected = hostView.appState?.selectedItemIndices, !selected.isEmpty else {
            return []
        }
        let elements = visibleElements(for: hostView)
        return elements.filter { selected.contains($0.itemIdx) }
    }

    func hitTest(screenPoint: NSPoint, for hostView: MetalWallHostView) -> WallCardAccessibilityElement? {
        let docView = hostView.documentView
        guard let window = docView.window else { return nil }
        let inWindow = window.convertPoint(fromScreen: screenPoint)
        let localPt = docView.convert(inWindow, from: nil)
        let px = Float(localPt.x)
        let py = Double(localPt.y)

        let elements = visibleElements(for: hostView)
        for el in elements {
            let r = el.rectV4
            if px >= r.x && px <= (r.x + r.w) && py >= r.y && py <= (r.y + Double(r.h)) {
                return el
            }
        }
        return nil
    }
}

// MARK: - Associated Proxy Pool on MetalWallHostView

private var kWallAccessibilityPoolKey: UInt8 = 0

extension MetalWallHostView {
    @MainActor
    var wallAccessibilityPool: WallAccessibilityProxyPool {
        if let existing = objc_getAssociatedObject(self, &kWallAccessibilityPoolKey) as? WallAccessibilityProxyPool {
            return existing
        }
        let created = WallAccessibilityProxyPool()
        objc_setAssociatedObject(self, &kWallAccessibilityPoolKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }

    /// Returns the O(Visible) accessibility proxies currently intersecting the viewport (for VoiceOver & probes).
    @MainActor
    func accessibilityVisibleCardElements() -> [WallCardAccessibilityElement] {
        wallAccessibilityPool.visibleElements(for: self)
    }

    /// Posts a lightweight VoiceOver selection-change notification only when VoiceOver is active.
    @MainActor
    func postAccessibilitySelectionChangedIfNeeded() {
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        NSAccessibility.post(element: documentView, notification: .selectedChildrenChanged)
    }

    override func isAccessibilityElement() -> Bool {
        false
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .group
    }

    override func accessibilityLabel() -> String? {
        guard let st = appState else {
            return TroveL10n.t("a11y.wall.grid.label", fallback: "素材画布")
        }
        return TroveL10n.f(
            "a11y.wall.grid.summary",
            fallback: "%@，共 %@ 项素材",
            st.currentScopeTitle,
            TroveFormat.count(st.matchedTotal)
        )
    }
}

// MARK: - O(Visible) Grid Accessibility on WallDocumentView & Backing Canvas Suppression

extension MetalCanvasView {
    override func isAccessibilityElement() -> Bool {
        false
    }

    override func accessibilityChildren() -> [Any]? {
        []
    }
}

extension WallDocumentView {
    override func isAccessibilityElement() -> Bool {
        false
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .grid
    }

    override func accessibilityRoleDescription() -> String? {
        TroveL10n.t("a11y.wall.grid.role_desc", fallback: "素材网格")
    }

    override func accessibilityLabel() -> String? {
        hostView?.accessibilityLabel() ?? TroveL10n.t("a11y.wall.grid.label", fallback: "素材画布")
    }

    override func accessibilityChildren() -> [Any]? {
        guard let host = hostView else { return [] }
        return host.wallAccessibilityPool.visibleElements(for: host)
    }

    override func accessibilityVisibleChildren() -> [Any]? {
        accessibilityChildren()
    }

    override func accessibilitySelectedChildren() -> [Any]? {
        guard let host = hostView else { return [] }
        return host.wallAccessibilityPool.selectedVisibleElements(for: host)
    }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard let host = hostView else { return super.accessibilityHitTest(point) }
        if let hit = host.wallAccessibilityPool.hitTest(screenPoint: point, for: host) {
            return hit
        }
        return self
    }
}
