import AppKit
import AVFoundation
import Foundation
import SwiftUI

private final class ListNameCellView: NSTableCellView {
    let thumbView = NSImageView()
    let titleField = NSTextField(labelWithString: "")
    let subtitleField = NSTextField(labelWithString: "")
    var representedItemId: String = ""

    private var titleTopConstraint: NSLayoutConstraint?
    private var titleCenterYConstraint: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .none

        thumbView.translatesAutoresizingMaskIntoConstraints = false
        thumbView.focusRingType = .none
        thumbView.imageScaling = .scaleProportionallyUpOrDown
        thumbView.wantsLayer = true
        thumbView.layer?.cornerRadius = 7
        thumbView.layer?.cornerCurve = .continuous
        thumbView.layer?.masksToBounds = true
        thumbView.layer?.borderWidth = 0.5

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.focusRingType = .none
        titleField.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1

        subtitleField.translatesAutoresizingMaskIntoConstraints = false
        subtitleField.focusRingType = .none
        subtitleField.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        subtitleField.textColor = .secondaryLabelColor
        subtitleField.lineBreakMode = .byTruncatingTail
        subtitleField.maximumNumberOfLines = 1

        addSubview(thumbView)
        addSubview(titleField)
        addSubview(subtitleField)

        let topC = titleField.topAnchor.constraint(equalTo: topAnchor, constant: 8)
        let centerC = titleField.centerYAnchor.constraint(equalTo: centerYAnchor)
        centerC.isActive = false
        titleTopConstraint = topC
        titleCenterYConstraint = centerC

        NSLayoutConstraint.activate([
            thumbView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            thumbView.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumbView.widthAnchor.constraint(equalToConstant: 38),
            thumbView.heightAnchor.constraint(equalToConstant: 38),

            titleField.leadingAnchor.constraint(equalTo: thumbView.trailingAnchor, constant: 10),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            topC,

            subtitleField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            subtitleField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            subtitleField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 2),
        ])

        refreshThumbAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshThumbAppearance()
    }

    private func refreshThumbAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            thumbView.layer?.backgroundColor = NSColor(white: isDark ? 1.0 : 0.0, alpha: isDark ? 0.055 : 0.04).cgColor
            thumbView.layer?.borderColor = NSColor(white: isDark ? 1.0 : 0.0, alpha: isDark ? 0.10 : 0.06).cgColor
        }
    }

    func configure(title: String, subtitle: String) {
        titleField.stringValue = title
        subtitleField.stringValue = subtitle
        let hasSubtitle = !subtitle.isEmpty
        subtitleField.isHidden = !hasSubtitle
        titleTopConstraint?.isActive = hasSubtitle
        titleCenterYConstraint?.isActive = !hasSubtitle
    }
}

private final class ListStarCellView: NSTableCellView {
    private let labelField = NSTextField(labelWithString: "")
    private var currentStar: Int = 0
    private var hoveredStar: Int? = nil
    private var trackingArea: NSTrackingArea?
    var onRate: ((Int) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .none
        labelField.translatesAutoresizingMaskIntoConstraints = false
        labelField.focusRingType = .none
        labelField.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        labelField.lineBreakMode = .byClipping
        labelField.maximumNumberOfLines = 1
        addSubview(labelField)
        textField = labelField
        NSLayoutConstraint.activate([
            labelField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            labelField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            labelField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(star: Int, onRate: @escaping (Int) -> Void) {
        self.currentStar = max(0, min(5, star))
        self.hoveredStar = nil
        self.onRate = onRate
        refreshText()
    }

    private func refreshText() {
        let display = hoveredStar ?? currentStar
        labelField.textColor = display > 0 ? .systemYellow : .tertiaryLabelColor
        labelField.stringValue = display > 0
            ? String(repeating: "★", count: display) + String(repeating: "☆", count: 5 - display)
            : "☆☆☆☆☆"
    }

    private func starIndex(at point: NSPoint) -> Int? {
        let textRect = labelField.frame
        let startX = textRect.minX
        let totalW = max(55.0, textRect.width)
        let relX = point.x - startX
        guard relX >= -4 && relX <= totalW + 6 else { return nil }
        let slotW = totalW / 5.0
        let idx = Int(floor(max(0, relX) / slotW)) + 1
        return max(1, min(5, idx))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let next = starIndex(at: pt)
        if next != hoveredStar {
            hoveredStar = next
            refreshText()
        }
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredStar != nil {
            hoveredStar = nil
            refreshText()
        }
        super.mouseExited(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let clicked = starIndex(at: pt) {
            let nextStar = (clicked == currentStar) ? 0 : clicked
            currentStar = nextStar
            hoveredStar = nil
            refreshText()
            onRate?(nextStar)
            return
        }
        super.mouseDown(with: event)
    }
}

private final class TroveTableRowView: NSTableRowView {
    var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered {
                needsDisplay = true
            }
        }
    }

    var isAlternateRow: Bool = false {
        didSet {
            if oldValue != isAlternateRow {
                needsDisplay = true
            }
        }
    }

    override var focusRingType: NSFocusRingType {
        get { .none }
        set {}
    }

    /// Keeps semantic star/triage/metadata colors crisp over translucent tinted Liquid Glass selection capsules.
    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        .normal
    }

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private var pillRect: NSRect {
        bounds.insetBy(dx: 8, dy: 1.5)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard !isSelected else { return }
        let isDark = isDarkAppearance
        let rect = pillRect
        guard rect.width > 4, rect.height > 4 else { return }

        if isHovered {
            let path = NSBezierPath(roundedRect: rect, xRadius: TroveGlassTokens.controlRadius, yRadius: TroveGlassTokens.controlRadius)
            let fill = isDark ? NSColor(white: 1.0, alpha: 0.06) : NSColor(white: 0.0, alpha: 0.04)
            fill.setFill()
            path.fill()
        } else if isAlternateRow {
            let path = NSBezierPath(roundedRect: rect, xRadius: TroveGlassTokens.controlRadius, yRadius: TroveGlassTokens.controlRadius)
            let fill = isDark ? NSColor(white: 1.0, alpha: 0.02) : NSColor(white: 0.0, alpha: 0.015)
            fill.setFill()
            path.fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let isDark = isDarkAppearance
        let rect = pillRect
        guard rect.width > 4, rect.height > 4 else { return }

        let path = NSBezierPath(roundedRect: rect, xRadius: TroveGlassTokens.controlRadius, yRadius: TroveGlassTokens.controlRadius)
        let active = window?.isKeyWindow ?? true

        let fillColor: NSColor
        if active {
            fillColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.22 : 0.13)
        } else {
            fillColor = isDark ? NSColor(white: 1.0, alpha: 0.08) : NSColor(white: 0.0, alpha: 0.06)
        }

        fillColor.setFill()
        path.fill()
    }
}

final class TroveTableView: AssetDragTableView {
    weak var coordinator: NativeListTableHostView?
    private var hoverTrackingArea: NSTrackingArea?
    private(set) var hoveredRow: Int = -1

    override var focusRingType: NSFocusRingType {
        get { .none }
        set {}
    }

    override var focusRingMaskBounds: NSRect {
        .zero
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let nextRow = row(at: pt)
        updateHoveredRow(nextRow)
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        clearHoveredRow()
        super.mouseExited(with: event)
    }

    func clearHoveredRow() {
        updateHoveredRow(-1)
    }

    private func updateHoveredRow(_ nextRow: Int) {
        guard nextRow != hoveredRow else { return }
        let prev = hoveredRow
        hoveredRow = nextRow
        if prev >= 0, prev < numberOfRows, let prevView = rowView(atRow: prev, makeIfNecessary: false) as? TroveTableRowView {
            prevView.isHovered = false
        }
        if nextRow >= 0, nextRow < numberOfRows, let nextView = rowView(atRow: nextRow, makeIfNecessary: false) as? TroveTableRowView {
            nextView.isHovered = true
        }
    }

    override func keyDown(with event: NSEvent) {
        if coordinator?.handleKeyDown(event) == true {
            return
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        coordinator?.buildContextMenu(for: event)
    }

    @objc func copy(_ sender: Any?) {
        coordinator?.handleCopy(sender)
    }

    @objc func paste(_ sender: Any?) {
        coordinator?.handlePaste(sender)
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard let action = item.action else { return false }
        if action == #selector(copy(_:)) {
            return coordinator?.canCopySelection() ?? false
        }
        if action == #selector(paste(_:)) {
            return coordinator?.canPasteFromClipboard() ?? false
        }
        if action == #selector(selectAll(_:)) {
            return numberOfRows > 0
        }
        return super.validateUserInterfaceItem(item)
    }
}

final class NativeListTableHostView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    weak var appState: AppState?
    private let scrollView = NSScrollView()
    private let tableView = TroveTableView()
    private let briefCache = BoundedLRUCache<UInt32, ItemBrief>(maxCount: 1024)
    // Keep negative EXIF results under the same limit as successful lookups.
    private let exifCameraCache = BoundedLRUCache<UInt32, String?>(maxCount: 2048)
    private var exifCameraInFlight: Set<UInt32> = []
    private var columnResizePersistWorkItem: DispatchWorkItem?
    private var cachedFlatFolders: [FlatFolderItem] = []
    private var lastQueryPtr: OpaquePointer?
    private var lastRev: UInt64 = UInt64.max
    private var lastMetaRev: UInt64 = UInt64.max
    private var lastScopeForScroll: SidebarScope?
    private var lastCloudSignature: CloudVisibleSignature?
    private var isSyncingSelection = false
    private var isSyncingSortDescriptors = false
    private var didCompleteInitialTopPin = false
    private var hasUserCustomizedColumnWidths = false

    private struct CloudVisibleSignature: Equatable {
        let isICloud: Bool
        let trackedCount: Int
        let cloudOnlyCount: Int
        let activeDownloadCount: Int
        let visibleResidencies: [String: CloudItemResidency]
    }

    override var focusRingType: NSFocusRingType {
        get { .none }
        set {}
    }

    var topContentInset: CGFloat = 58.0 {
        didSet {
            if abs(topContentInset - oldValue) > 0.5 {
                applyScrollInsets(previousEffectiveTop: oldValue + floatingTopExtra)
            }
        }
    }

    var floatingTopExtra: CGFloat = 0.0 {
        didSet {
            if abs(floatingTopExtra - oldValue) > 0.5 {
                applyScrollInsets(previousEffectiveTop: topContentInset + oldValue)
            }
        }
    }

    var floatingBottomExtra: CGFloat = 0.0 {
        didSet {
            if abs(floatingBottomExtra - oldValue) > 0.5 {
                applyScrollInsets(previousEffectiveTop: topContentInset + floatingTopExtra)
            }
        }
    }

    private static let hiddenColumnsDefaultsKey = "trove.list.hiddenColumns"
    private static let columnWidthsDefaultsKey = "trove.list.columnWidths"
    private static let columnOrderDefaultsKey = "trove.list.columnOrder"

    private struct ColumnSpec {
        let id: String
        let titleKey: String
        let titleFallback: String
        let width: CGFloat
        let minW: CGFloat
        let maxW: CGFloat
        let sortKey: String?
        let defaultHidden: Bool
        let alwaysVisible: Bool

        var title: String {
            TroveL10n.t(titleKey, fallback: titleFallback)
        }
    }

    private static let allColumnSpecs: [ColumnSpec] = [
        ColumnSpec(id: "name", titleKey: "list.col.name", titleFallback: "名称", width: 224, minW: 160, maxW: 900, sortKey: "name", defaultHidden: false, alwaysVisible: true),
        ColumnSpec(id: "ext", titleKey: "list.col.ext", titleFallback: "格式", width: 54, minW: 46, maxW: 96, sortKey: "ext", defaultHidden: false, alwaysVisible: false),
        ColumnSpec(id: "dims", titleKey: "list.col.dims", titleFallback: "分辨率", width: 96, minW: 80, maxW: 160, sortKey: "px", defaultHidden: false, alwaysVisible: false),
        ColumnSpec(id: "size", titleKey: "list.col.size", titleFallback: "大小", width: 68, minW: 56, maxW: 120, sortKey: "size", defaultHidden: false, alwaysVisible: false),
        ColumnSpec(id: "star", titleKey: "list.col.star", titleFallback: "评分", width: 74, minW: 66, maxW: 110, sortKey: "star", defaultHidden: false, alwaysVisible: false),
        ColumnSpec(id: "triage", titleKey: "list.col.triage", titleFallback: "审片", width: 54, minW: 46, maxW: 92, sortKey: nil, defaultHidden: false, alwaysVisible: false),
        ColumnSpec(id: "cloud", titleKey: "list.col.cloud", titleFallback: "iCloud 状态", width: 88, minW: 68, maxW: 140, sortKey: nil, defaultHidden: true, alwaysVisible: false),
        ColumnSpec(id: "tags", titleKey: "list.col.tags", titleFallback: "标签", width: 156, minW: 90, maxW: 500, sortKey: nil, defaultHidden: false, alwaysVisible: false),
        ColumnSpec(id: "folders", titleKey: "list.col.folders", titleFallback: "文件夹", width: 140, minW: 80, maxW: 320, sortKey: nil, defaultHidden: true, alwaysVisible: false),
        ColumnSpec(id: "camera", titleKey: "list.col.camera", titleFallback: "相机", width: 130, minW: 80, maxW: 260, sortKey: nil, defaultHidden: true, alwaysVisible: false),
        ColumnSpec(id: "duration", titleKey: "list.col.duration", titleFallback: "时长", width: 72, minW: 56, maxW: 110, sortKey: "duration", defaultHidden: true, alwaysVisible: false),
        ColumnSpec(id: "btime", titleKey: "list.col.btime", titleFallback: "导入时间", width: 118, minW: 96, maxW: 200, sortKey: "btime", defaultHidden: false, alwaysVisible: false),
    ]

    /// True top scroll origin accounting for both `scrollView.contentInsets.top` AND the sticky `NSTableHeaderView`.
    /// Note: `scrollView.contentView.contentInsets.top` already sums `scrollView.contentInsets.top + headerHeight`,
    /// whereas using `-effectiveTop` directly shifts Row 0 underneath the sticky table header!
    private func resolvedClipTopInset(fallbackEffectiveTop: CGFloat) -> CGFloat {
        let clipTop = scrollView.contentView.contentInsets.top
        if clipTop > fallbackEffectiveTop + 1.0 {
            return clipTop
        }
        let headerH = max(0.0, tableView.headerView?.frame.height ?? 28.0)
        return fallbackEffectiveTop + headerH
    }

    private func scrollToTopFlush() {
        scrollView.tile()
        let effectiveTop = topContentInset + floatingTopExtra
        let fullTop = resolvedClipTopInset(fallbackEffectiveTop: effectiveTop)
        scrollView.contentView.setBoundsOrigin(NSPoint(x: scrollView.contentView.bounds.origin.x, y: -fullTop))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func applyScrollInsets(previousEffectiveTop: CGFloat) {
        let effectiveTop = topContentInset + floatingTopExtra
        let effectiveBottom = 72.0 + floatingBottomExtra
        let prevFullTop = resolvedClipTopInset(fallbackEffectiveTop: previousEffectiveTop)
        let curY = scrollView.contentView.bounds.origin.y
        let wasAtTop = !didCompleteInitialTopPin || (curY <= -prevFullTop + 12.0)
        scrollView.contentInsets = NSEdgeInsets(top: effectiveTop, left: 0, bottom: effectiveBottom, right: 0)
        scrollView.scrollerInsets = NSEdgeInsets(top: effectiveTop, left: 0, bottom: max(16.0, floatingBottomExtra * 0.25), right: 0)
        if wasAtTop {
            scrollToTopFlush()
        }
    }

    init(appState: AppState) {
        self.appState = appState
        super.init(frame: .zero)
        focusRingType = .none

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.focusRingType = .none
        scrollView.contentView.focusRingType = .none
        scrollView.contentView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: topContentInset + floatingTopExtra, left: 0, bottom: 72 + floatingBottomExtra, right: 0)
        scrollView.scrollerInsets = NSEdgeInsets(top: topContentInset + floatingTopExtra, left: 0, bottom: 16, right: 0)

        tableView.coordinator = self
        tableView.style = .inset
        tableView.backgroundColor = .clear
        tableView.focusRingType = .none
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.gridStyleMask = []
        tableView.intercellSpacing = NSSize(width: 8, height: 2)
        tableView.rowHeight = 52
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(tableDoubleClicked(_:))
        tableView.setDraggingSourceOperationMask(.copy, forLocal: false)
        tableView.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        tableView.registerForDraggedTypes([.fileURL])
        tableView.setAccessibilityLabel(TroveL10n.t("list.a11y.table", fallback: "素材列表"))

        let savedHidden: Set<String> = {
            if let arr = UserDefaults.standard.stringArray(forKey: Self.hiddenColumnsDefaultsKey) {
                return Set(arr)
            }
            return Set(Self.allColumnSpecs.filter(\.defaultHidden).map(\.id))
        }()
        let savedWidths = (UserDefaults.standard.dictionary(forKey: Self.columnWidthsDefaultsKey) as? [String: Double]) ?? [:]
        self.hasUserCustomizedColumnWidths = !savedWidths.isEmpty
        let savedOrder = UserDefaults.standard.stringArray(forKey: Self.columnOrderDefaultsKey) ?? []
        let specById = Dictionary(uniqueKeysWithValues: Self.allColumnSpecs.map { ($0.id, $0) })
        var orderedSpecs: [ColumnSpec] = []
        var seenSpecIds = Set<String>()
        for cid in savedOrder {
            if let spec = specById[cid], seenSpecIds.insert(cid).inserted {
                orderedSpecs.append(spec)
            }
        }
        for spec in Self.allColumnSpecs where seenSpecIds.insert(spec.id).inserted {
            orderedSpecs.append(spec)
        }

        for c in orderedSpecs {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(c.id))
            col.title = c.title
            let w = savedWidths[c.id].map { CGFloat($0) } ?? c.width
            col.width = min(c.maxW, max(c.minW, w))
            col.minWidth = c.minW
            col.maxWidth = c.maxW
            col.isHidden = !c.alwaysVisible && savedHidden.contains(c.id)
            if let sk = c.sortKey {
                col.sortDescriptorPrototype = NSSortDescriptor(key: sk, ascending: sk == "name")
            }
            tableView.addTableColumn(col)
        }

        // Right-click header menu for column visibility customization
        let headerMenu = NSMenu(title: TroveL10n.t("list.header_menu.title", fallback: "显示列"))
        for c in Self.allColumnSpecs where !c.alwaysVisible {
            let item = headerMenu.addItem(withTitle: c.title, action: #selector(toggleTableColumn(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = c.id
            item.state = savedHidden.contains(c.id) ? .off : .on
        }
        tableView.headerView?.menu = headerMenu

        scrollView.documentView = tableView
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @objc private func toggleTableColumn(_ sender: NSMenuItem) {
        guard let colId = sender.representedObject as? String,
              let col = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(colId))
        else { return }
        col.isHidden.toggle()
        sender.state = col.isHidden ? .off : .on
        persistColumnPreferences()
    }

    private func persistColumnPreferences() {
        guard appState?.shouldPersistUserPreferences == true else { return }
        let order = tableView.tableColumns.map(\.identifier.rawValue)
        let hidden = tableView.tableColumns.filter(\.isHidden).map(\.identifier.rawValue)
        var widths: [String: Double] = [:]
        for col in tableView.tableColumns {
            widths[col.identifier.rawValue] = Double(col.width)
        }
        UserDefaults.standard.set(order, forKey: Self.columnOrderDefaultsKey)
        UserDefaults.standard.set(hidden, forKey: Self.hiddenColumnsDefaultsKey)
        UserDefaults.standard.set(widths, forKey: Self.columnWidthsDefaultsKey)
    }

    func tableViewColumnDidMove(_ notification: Notification) {
        persistColumnPreferences()
    }

    func tableViewColumnDidResize(_ notification: Notification) {
        if window != nil && didCompleteInitialTopPin {
            hasUserCustomizedColumnWidths = true
        }
        columnResizePersistWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.columnResizePersistWorkItem = nil
            self?.persistColumnPreferences()
        }
        columnResizePersistWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        // Adaptively compress Name column in compact windows when user hasn't manually resized columns
        // so Resolution, Size, Rating, Triage, and Tags stay crisp and readable.
        if !hasUserCustomizedColumnWidths, bounds.width > 120,
           let nameCol = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("name"))
        {
            let targetNameW: CGFloat = bounds.width < 680 ? 172 : (bounds.width < 920 ? 216 : 244)
            if abs(nameCol.width - targetNameW) > 4 {
                nameCol.width = targetNameW
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            QuickLookPresenter.shared.detachIfOwner(self)
        } else if !didCompleteInitialTopPin {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                self.scrollToTopFlush()
                self.didCompleteInitialTopPin = true
            }
        }
    }

    func focusTableView() {
        window?.makeFirstResponder(tableView)
    }

    func teardownForRemoval() {
        if let pending = columnResizePersistWorkItem {
            pending.cancel()
            columnResizePersistWorkItem = nil
            persistColumnPreferences()
        }
        QuickLookPresenter.shared.detachIfOwner(self)
        briefCache.removeAll(keepingCapacity: false)
        exifCameraCache.removeAll(keepingCapacity: false)
        exifCameraInFlight.removeAll(keepingCapacity: false)
        cachedFlatFolders.removeAll(keepingCapacity: false)
    }

    private func computeCloudVisibleSignature(for st: AppState) -> CloudVisibleSignature {
        guard st.supportsCloudHydration else {
            return CloudVisibleSignature(
                isICloud: false,
                trackedCount: 0,
                cloudOnlyCount: 0,
                activeDownloadCount: 0,
                visibleResidencies: [:]
            )
        }
        var visibleResidencies: [String: CloudItemResidency] = [:]
        let rowCount = tableView.numberOfRows
        if rowCount > 0, let qh = st.queryHandle, let lib = st.libHandle {
            let vis = tableView.rows(in: tableView.visibleRect)
            let start = max(0, vis.location)
            let end = vis.length > 0 ? min(rowCount, vis.location + vis.length) : min(rowCount, 32)
            if start < end {
                visibleResidencies.reserveCapacity(end - start)
                for row in start..<end {
                    if let idx = qh.itemIdx(at: row), let iid = lib.itemId(itemIdx: idx) {
                        visibleResidencies[iid] = st.cloudResidency(forItemId: iid)
                    }
                }
            }
        }
        return CloudVisibleSignature(
            isICloud: true,
            trackedCount: st.cloudItemResidencyById.count,
            cloudOnlyCount: st.cloudOnlyCount,
            activeDownloadCount: st.cloudHydration.activeItemIds.count,
            visibleResidencies: visibleResidencies
        )
    }

    private func reloadVisibleRows(columnIds: [String]) {
        let rowCount = tableView.numberOfRows
        guard rowCount > 0 else { return }
        var colSet = IndexSet()
        for cid in columnIds {
            let colIdx = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier(cid))
            if colIdx >= 0 {
                colSet.insert(colIdx)
            }
        }
        guard !colSet.isEmpty else { return }
        let vis = tableView.rows(in: tableView.visibleRect)
        let start = max(0, vis.location)
        let end = vis.length > 0 ? min(rowCount, vis.location + vis.length) : min(rowCount, 32)
        guard start < end else { return }
        tableView.reloadData(forRowIndexes: IndexSet(integersIn: start..<end), columnIndexes: colSet)
    }

    private func syncSortDescriptorsFromAppState() {
        guard let st = appState else { return }
        let desired: [NSSortDescriptor]
        if st.videoShuffleSeed != nil || st.watchSortOverride != nil {
            desired = []
        } else if Self.allColumnSpecs.contains(where: { $0.sortKey == st.sortField.rawValue }) {
            desired = [NSSortDescriptor(key: st.sortField.rawValue, ascending: st.sortDirection == .asc)]
        } else {
            desired = []
        }
        let current = tableView.sortDescriptors
        let matches: Bool = {
            guard current.count == desired.count else { return false }
            if current.isEmpty { return true }
            return current[0].key == desired[0].key && current[0].ascending == desired[0].ascending
        }()
        guard !matches else { return }
        isSyncingSortDescriptors = true
        tableView.sortDescriptors = desired
        isSyncingSortDescriptors = false
    }

    // MARK: - Contract A (W1): Scroll Anchor Capture & Restore (Exact Wall Parity)

    func captureScrollAnchor() -> (itemIdx: UInt32, offsetY: Float)? {
        guard let qh = appState?.queryHandle, tableView.numberOfRows > 0 else { return nil }
        let visRect = tableView.visibleRect
        let visRows = tableView.rows(in: visRect)
        guard visRows.length > 0, visRows.location >= 0, visRows.location < qh.total else { return nil }
        let topRow = visRows.location
        guard let idx = qh.itemIdx(at: topRow) else { return nil }
        let rowOriginY = tableView.rect(ofRow: topRow).origin.y
        let effectiveTop = topContentInset + floatingTopExtra
        let fullTop = resolvedClipTopInset(fallbackEffectiveTop: effectiveTop)
        let clipOriginY = scrollView.contentView.bounds.origin.y
        let visibleTopInTable = clipOriginY + fullTop
        return (idx, Float(visibleTopInTable - rowOriginY))
    }

    func restoreScrollAnchor(_ anchor: (itemIdx: UInt32, offsetY: Float)?) {
        guard let anchor, let qh = appState?.queryHandle, tableView.numberOfRows > 0 else { return }
        guard let pos = qh.pos(for: anchor.itemIdx), pos >= 0, pos < tableView.numberOfRows else { return }
        scrollView.tile()
        let effectiveTop = topContentInset + floatingTopExtra
        let fullTop = resolvedClipTopInset(fallbackEffectiveTop: effectiveTop)
        let rowY = tableView.rect(ofRow: pos).origin.y
        let rawY = rowY + CGFloat(anchor.offsetY) - fullTop
        let minY = -fullTop
        let docH = tableView.frame.height
        let botIns = scrollView.contentInsets.bottom
        let maxY = max(minY, docH + botIns - scrollView.contentView.bounds.height)
        let clampedY = min(maxY, max(minY, rawY))
        scrollView.contentView.setBoundsOrigin(NSPoint(x: scrollView.contentView.bounds.origin.x, y: clampedY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func syncState(anchor: (itemIdx: UInt32, offsetY: Float)? = nil) {
        guard let st = appState else { return }
        let curQ = st.queryHandle?.ptr
        let curRev = st.libHandle?.rev ?? 0
        let curMetaRev = st.extendedMeta.revision
        let curScope = st.scope
        let foldersChanged = cachedFlatFolders != st.flatFolders
        if foldersChanged { cachedFlatFolders = st.flatFolders }

        if curRev != lastRev {
            // W1: Preserve current scroll position across metadata mutations (star/tag/rename)
            let sameScope = (lastScopeForScroll == curScope)
            let preservedAnchor = anchor ?? (sameScope ? captureScrollAnchor() : nil)
            lastRev = curRev
            lastQueryPtr = curQ
            lastMetaRev = curMetaRev
            lastScopeForScroll = curScope
            briefCache.removeAll(keepingCapacity: true)
            exifCameraCache.removeAll(keepingCapacity: true)
            exifCameraInFlight.removeAll(keepingCapacity: true)
            tableView.clearHoveredRow()
            tableView.reloadData()
            lastCloudSignature = computeCloudVisibleSignature(for: st)
            if let preservedAnchor,
               let qh = st.queryHandle,
               qh.pos(for: preservedAnchor.itemIdx) != nil
            {
                restoreScrollAnchor(preservedAnchor)
            } else if !sameScope || lastRev == UInt64.max {
                scrollToTopFlush()
            }
        } else if curQ != lastQueryPtr {
            let sameScope = (lastScopeForScroll == curScope)
            let preservedAnchor = anchor ?? (sameScope ? captureScrollAnchor() : nil)
            lastQueryPtr = curQ
            lastMetaRev = curMetaRev
            lastScopeForScroll = curScope
            tableView.clearHoveredRow()
            tableView.reloadData()
            lastCloudSignature = computeCloudVisibleSignature(for: st)
            if let explicit = anchor,
               let qh = st.queryHandle,
               qh.pos(for: explicit.itemIdx) != nil
            {
                restoreScrollAnchor(explicit)
            } else if sameScope,
                      let preservedAnchor,
                      let qh = st.queryHandle,
                      qh.pos(for: preservedAnchor.itemIdx) != nil
            {
                restoreScrollAnchor(preservedAnchor)
            } else {
                scrollToTopFlush()
            }
        } else {
            lastScopeForScroll = curScope
            var colsToReload: [String] = []
            if curMetaRev != lastMetaRev {
                lastMetaRev = curMetaRev
                colsToReload.append("triage")
            }
            let curCloudSig = computeCloudVisibleSignature(for: st)
            if curCloudSig != lastCloudSignature {
                // Only redraw previews as files become readable, never on progress ticks.
                if let previous = lastCloudSignature,
                   curCloudSig.visibleResidencies.contains(where: { id, state in
                       state.isLocallyAvailable && previous.visibleResidencies[id]?.isLocallyAvailable == false
                   }) {
                    colsToReload.append("name")
                }
                lastCloudSignature = curCloudSig
                colsToReload.append("cloud")
            }
            if foldersChanged {
                colsToReload.append("folders")
            }
            if !colsToReload.isEmpty {
                reloadVisibleRows(columnIds: colsToReload)
            }
        }
        lastQueryPtr = curQ
        syncSortDescriptorsFromAppState()
        syncSelectionFromAppState()
    }

    func resetForLibraryChange() {
        briefCache.removeAll(keepingCapacity: true)
        exifCameraCache.removeAll(keepingCapacity: true)
        exifCameraInFlight.removeAll(keepingCapacity: true)
        cachedFlatFolders.removeAll(keepingCapacity: true)
        AsyncThumbnailCache.shared.clear()
        lastQueryPtr = nil
        lastRev = UInt64.max
        lastMetaRev = UInt64.max
        lastCloudSignature = nil
        didCompleteInitialTopPin = false
        tableView.clearHoveredRow()
        tableView.reloadData()
        scrollToTopFlush()
    }

    private func syncSelectionFromAppState() {
        guard let st = appState, let qh = st.queryHandle else { return }
        var targetSet = IndexSet()
        for idx in st.selectedItemIndices {
            if let row = qh.pos(for: idx) {
                targetSet.insert(row)
            }
        }
        if tableView.selectedRowIndexes != targetSet {
            isSyncingSelection = true
            tableView.selectRowIndexes(targetSet, byExtendingSelection: false)
            isSyncingSelection = false
        }
    }

    private func brief(forRow row: Int) -> (idx: UInt32, brief: ItemBrief)? {
        guard let st = appState,
              let qh = st.queryHandle,
              let lib = st.libHandle,
              let itemIdx = qh.itemIdx(at: row)
        else { return nil }

        if let cached = briefCache.get(itemIdx) {
            return (itemIdx, cached)
        }
        if let loaded = lib.itemBrief(itemIdx: itemIdx) {
            briefCache.set(itemIdx, value: loaded)
            return (itemIdx, loaded)
        }
        return nil
    }

    /// Non-blocking EXIF camera reader: returns cached value immediately and hydrates missing rows off-main
    /// so 120Hz scrolling never executes synchronous SQLite/FFI `itemExif` queries on `@MainActor`.
    private func cachedCameraOrScheduleLoad(forItemIdx idx: UInt32) -> String? {
        if let cached = exifCameraCache.get(idx) { return cached }
        guard let lib = appState?.libHandle, exifCameraInFlight.insert(idx).inserted else { return nil }
        let targetRev = lib.rev

        Task.detached(priority: .utility) { [weak self] in
            let camera = lib.itemExif(itemIdx: idx)?.camera
            await MainActor.run { [weak self] in
                guard let self, self.appState?.libHandle === lib, lib.rev == targetRev else { return }
                self.exifCameraInFlight.remove(idx)
                self.exifCameraCache.set(idx, value: camera)
                if let camera, !camera.isEmpty {
                    if let row = self.appState?.queryHandle?.pos(for: idx) {
                        let colIdx = self.tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("camera"))
                        if colIdx >= 0 {
                            self.tableView.reloadData(
                                forRowIndexes: IndexSet(integer: row),
                                columnIndexes: IndexSet(integer: colIdx)
                            )
                        }
                    }
                }
            }
        }
        return nil
    }

    // MARK: - NSTableViewDataSource

    func numberOfRows(in tableView: NSTableView) -> Int {
        appState?.queryHandle?.total ?? 0
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard let st = appState, let qh = st.queryHandle, let lib = st.libHandle else { return nil }
        if self.tableView.usesBatchDrag {
            return self.tableView.batchWriter(for: row, in: st, index: qh.itemIdx(at:))
        }
        guard let idx = qh.itemIdx(at: row) else { return nil }
        let itemId = lib.itemId(itemIdx: idx)
        let rawOrig = lib.originalPath(itemIdx: idx)
        let rawThumb = lib.thumbPath(itemIdx: idx)
        let localDiskPath: String? = {
            if let p = rawOrig, !p.isEmpty, !ApplePhotosURI.isApplePhotosPath(p) { return p }
            if let p = rawThumb, !p.isEmpty, !ApplePhotosURI.isApplePhotosPath(p) { return p }
            return nil
        }()
        guard itemId != nil || localDiskPath != nil else { return nil }
        let pbItem = NSPasteboardItem()
        if let path = localDiskPath {
            let url = URL(fileURLWithPath: path)
            pbItem.setString(url.absoluteString, forType: .fileURL)
        }
        if let itemId {
            pbItem.setString(itemId, forType: TroveDragPasteboardType.itemId)
        }
        return pbItem
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !isSyncingSortDescriptors else { return }
        guard let first = tableView.sortDescriptors.first,
              let key = first.key,
              let field = SortField(rawValue: key)
        else { return }
        let dir: SortDirection = first.ascending ? .asc : .desc
        appState?.setSort(field: field, direction: dir)
    }

    private func droppedLibraryPackage(from urls: [URL], currentLibraryPath: String) -> (url: URL, kind: LibraryKind)? {
        guard urls.count == 1 else { return nil }
        let cand = urls[0].standardizedFileURL
        if !currentLibraryPath.isEmpty,
           ImportPipelineController.isSameOrInsideLibrary(cand, libraryPath: currentLibraryPath)
        {
            return nil
        }
        guard let kind = AppState.detectLibraryKind(cand.path) else {
            return nil
        }
        return (cand, kind)
    }

    private func promptHandleDroppedLibraryPackage(url: URL, kind: LibraryKind, appState st: AppState) {
        // macos-ui-lint:disable-next-line UI-SURFACE-006 -- non-blocking NSAlert.beginSheetModal(for:) in AppKit drop delegate
        let alert = NSAlert()
        alert.alertStyle = .informational
        switch kind {
        case .troveManaged, .inPlaceFolder:
            alert.messageText = TroveL10n.t("wall.drop_library.title", fallback: "切换打开资源库？")
            alert.informativeText = TroveL10n.f("wall.drop_library.body", fallback: "检测到「%@」是 Trove 资源库包体，是否切换打开该资源库（而非作为普通素材导入）？", url.lastPathComponent)
            alert.addButton(withTitle: TroveL10n.t("wall.drop_library.switch_open", fallback: "切换打开"))
            let cancelBtn = alert.addButton(withTitle: TroveL10n.t("common.cancel", fallback: "取消"))
            cancelBtn.keyEquivalent = "\u{1b}"
        case .eagleLegacy:
            alert.messageText = TroveL10n.t("wall.drop_eagle.title", fallback: "检测到 Eagle 资源库")
            alert.informativeText = TroveL10n.f("wall.drop_eagle.body", fallback: "「%@」是 Eagle .library 资源库。推荐一键迁移为 .trovelib 原生库（同卷 APFS 零占盘），也可以兼容模式直接切换打开。", url.lastPathComponent)
            alert.addButton(withTitle: TroveL10n.t("wall.drop_eagle.migrate", fallback: "一键迁移为原生库"))
            alert.addButton(withTitle: TroveL10n.t("wall.drop_eagle.compat_open", fallback: "兼容模式打开"))
            let cancelBtn = alert.addButton(withTitle: TroveL10n.t("common.cancel", fallback: "取消"))
            cancelBtn.keyEquivalent = "\u{1b}"
        }

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            switch kind {
            case .troveManaged, .inPlaceFolder:
                if response == .alertFirstButtonReturn {
                    st.openLibrary(path: url.path)
                }
            case .eagleLegacy:
                if response == .alertFirstButtonReturn {
                    st.openSetupWizard(.migrate(preselectedSource: url.path))
                } else if response == .alertSecondButtonReturn {
                    st.openLibrary(path: url.path)
                }
            }
        }

        if let hostWindow = window
            ?? NSApp.keyWindow
            ?? NSApp.mainWindow
            ?? WorkspaceWindowManager.shared.existingMainLibraryWindow(includeMiniaturized: false)
        {
            alert.beginSheetModal(for: hostWindow, completionHandler: handleResponse)
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let host = self?.window ?? NSApp.keyWindow ?? NSApp.mainWindow else { return }
                alert.beginSheetModal(for: host, completionHandler: handleResponse)
            }
        }
    }

    func tableView(
        _ tableView: NSTableView,
        validateDrop info: NSDraggingInfo,
        proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        if info.draggingSource is TroveTableView || info.draggingSource is MetalWallHostView {
            return []
        }
        guard let st = appState, st.libHandle != nil else {
            return []
        }
        guard let urls = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else {
            return []
        }
        if droppedLibraryPackage(from: urls, currentLibraryPath: st.libraryPath) != nil {
            tableView.setDropRow(-1, dropOperation: .on)
            return .copy
        }
        guard st.isWritable else {
            return []
        }
        if !st.libraryPath.isEmpty,
           urls.allSatisfy({ ImportPipelineController.isSameOrInsideLibrary($0, libraryPath: st.libraryPath) })
        {
            return []
        }
        tableView.setDropRow(-1, dropOperation: .on)
        return .copy
    }

    func tableView(
        _ tableView: NSTableView,
        acceptDrop info: NSDraggingInfo,
        row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        if info.draggingSource is TroveTableView || info.draggingSource is MetalWallHostView {
            return false
        }
        guard let st = appState, st.libHandle != nil else {
            return false
        }
        guard let urls = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else {
            return false
        }
        if let pkg = droppedLibraryPackage(from: urls, currentLibraryPath: st.libraryPath) {
            promptHandleDroppedLibraryPackage(url: pkg.url, kind: pkg.kind, appState: st)
            return true
        }
        guard st.isWritable else {
            return false
        }
        if !st.libraryPath.isEmpty,
           urls.allSatisfy({ ImportPipelineController.isSameOrInsideLibrary($0, libraryPath: st.libraryPath) })
        {
            return false
        }
        st.importExternalURLs(urls)
        return true
    }

    // MARK: - NSTableViewDelegate

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowId = NSUserInterfaceItemIdentifier("TroveGlassRow")
        let rowView = (tableView.makeView(withIdentifier: rowId, owner: self) as? TroveTableRowView)
            ?? TroveTableRowView(frame: .zero)
        rowView.identifier = rowId
        rowView.isAlternateRow = (row % 2 == 1)
        rowView.isHovered = (row == self.tableView.hoveredRow)
        return rowView
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let colId = tableColumn?.identifier.rawValue,
              let info = brief(forRow: row)
        else { return nil }
        let item = info.brief

        if colId == "name" {
            let cellId = NSUserInterfaceItemIdentifier("NameCell")
            let cell = (tableView.makeView(withIdentifier: cellId, owner: self) as? ListNameCellView)
                ?? ListNameCellView(frame: .zero)
            cell.identifier = cellId
            cell.representedItemId = item.id

            let isVirtual = (item.resolvedRepresentation == .virtual) || item.resolvedTraits.contains(.isVirtual)
            var subParts: [String] = []
            if isVirtual {
                subParts.append(TroveL10n.t("list.subtitle.inline_virtual", fallback: "轻量内联"))
            }
            if let dur = item.duration, dur > 0.5 {
                subParts.append("▶ \(TroveFormat.duration(dur))")
            }
            if !item.folders.isEmpty {
                subParts.append(TroveL10n.f("list.subtitle.folders_count", fallback: "%d 个文件夹", item.folders.count))
            }
            if !isVirtual && item.missing == true {
                subParts.append(TroveL10n.t("list.subtitle.missing_file", fallback: "原文件缺失"))
            }
            cell.configure(title: item.name, subtitle: subParts.joined(separator: " · "))

            if let lib = appState?.libHandle {
                configurePreview(cell, item: item, itemIdx: info.idx, isVirtual: isVirtual, lib: lib)
            } else {
                cell.thumbView.image = nil
            }
            return cell
        }

        if colId == "star" {
            let cellId = NSUserInterfaceItemIdentifier("StarCell")
            let cell = (tableView.makeView(withIdentifier: cellId, owner: self) as? ListStarCellView)
                ?? ListStarCellView(frame: .zero)
            cell.identifier = cellId
            let itemIdx = info.idx
            let itemId = item.id
            cell.configure(star: item.star ?? 0) { [weak self] nextStar in
                guard let self, let st = self.appState else { return }
                guard st.isWritable else {
                    st.showToast(st.readOnlyReasonMessage, severity: .warning)
                    self.reloadVisibleRows(columnIds: ["star"])
                    return
                }
                self.briefCache.remove(itemIdx)
                st.updateItems(ids: [itemId], spec: ["star": nextStar])
            }
            return cell
        }

        let cellId = NSUserInterfaceItemIdentifier("TextCell_\(colId)")
        let cell: NSTableCellView
        let field: NSTextField
        if let existing = tableView.makeView(withIdentifier: cellId, owner: self) as? NSTableCellView,
           let tf = existing.textField {
            cell = existing
            field = tf
        } else {
            cell = NSTableCellView(frame: .zero)
            cell.identifier = cellId
            cell.focusRingType = .none
            field = NSTextField(labelWithString: "")
            field.translatesAutoresizingMaskIntoConstraints = false
            field.focusRingType = .none
            field.lineBreakMode = .byTruncatingTail
            field.maximumNumberOfLines = 1
            cell.addSubview(field)
            cell.textField = field
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }

        switch colId {
        case "ext":
            field.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
            field.textColor = .secondaryLabelColor
            field.stringValue = item.ext.isEmpty ? "—" : item.ext.uppercased()
        case "dims":
            field.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            field.textColor = .secondaryLabelColor
            if let w = item.width, let h = item.height, w > 0, h > 0 {
                field.stringValue = "\(Int(w)) × \(Int(h))"
            } else {
                field.stringValue = "—"
            }
        case "size":
            field.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            field.textColor = .secondaryLabelColor
            field.stringValue = item.size.map { TroveFormat.bytes($0) } ?? "—"
        case "star":
            let s = max(0, min(5, item.star ?? 0))
            field.font = NSFont.systemFont(ofSize: 12, weight: .regular)
            field.textColor = s > 0 ? .systemYellow : .tertiaryLabelColor
            field.stringValue = s > 0 ? String(repeating: "★", count: s) + String(repeating: "☆", count: 5 - s) : "☆☆☆☆☆"
        case "triage":
            let flag = appState?.extendedMeta.triageFlag(for: item.id) ?? .none
            field.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
            switch flag {
            case .pick:
                field.textColor = .systemGreen
                field.stringValue = TroveL10n.t("list.triage.pick", fallback: "精选")
            case .reject:
                field.textColor = .systemRed
                field.stringValue = TroveL10n.t("list.triage.reject", fallback: "淘汰")
            case .none:
                field.textColor = .tertiaryLabelColor
                field.stringValue = "—"
            }
        case "tags":
            field.font = NSFont.systemFont(ofSize: 12, weight: .regular)
            field.textColor = .secondaryLabelColor
            field.stringValue = item.tags.isEmpty ? "—" : item.tags.joined(separator: ", ")
        case "cloud":
            field.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
            if let st = appState, st.supportsCloudHydration {
                let res = st.cloudResidency(forItemId: item.id)
                switch res {
                case .downloadedSynced:
                    field.textColor = .systemGreen
                    field.stringValue = TroveL10n.t("list.cloud.downloaded", fallback: "☁ 已下载")
                case .cloudOnly:
                    field.textColor = .controlAccentColor
                    field.stringValue = TroveL10n.t("list.cloud.cloud_only", fallback: "☁ 仅云端")
                case .downloading(let pct):
                    field.textColor = .controlAccentColor
                    field.stringValue = "↓ \(Int((pct * 100).rounded()))%"
                case .uploading:
                    field.textColor = .controlAccentColor
                    field.stringValue = TroveL10n.t("list.cloud.uploading", fallback: "↑ 上传中")
                case .conflicted:
                    field.textColor = .systemRed
                    field.stringValue = TroveL10n.t("list.cloud.conflicted", fallback: "⚠ 冲突")
                case .error:
                    field.textColor = .systemOrange
                    field.stringValue = TroveL10n.t("list.cloud.error", fallback: "⚠ 异常")
                case .localOnly:
                    field.textColor = .secondaryLabelColor
                    field.stringValue = TroveL10n.t("list.cloud.local_only", fallback: "本地")
                }
            } else {
                field.textColor = .tertiaryLabelColor
                field.stringValue = "—"
            }
        case "folders":
            field.font = NSFont.systemFont(ofSize: 12, weight: .regular)
            field.textColor = .secondaryLabelColor
            if let st = appState, !item.folders.isEmpty {
                let folders = st.summary.folderById
                let names = item.folders.compactMap { folders[$0]?.name }
                field.stringValue = names.isEmpty ? "—" : names.joined(separator: ", ")
            } else {
                field.stringValue = "—"
            }
        case "camera":
            field.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
            field.textColor = .secondaryLabelColor
            field.stringValue = cachedCameraOrScheduleLoad(forItemIdx: info.idx) ?? "—"
        case "duration":
            field.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
            field.textColor = .secondaryLabelColor
            if let dur = item.duration, dur > 0.1 {
                field.stringValue = TroveFormat.duration(dur)
            } else {
                field.stringValue = "—"
            }
        case "btime":
            field.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
            field.textColor = .secondaryLabelColor
            field.stringValue = TroveFormat.dateMs(item.btime)
        default:
            field.stringValue = ""
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if isSyncingSelection { return }
        guard let st = appState, let qh = st.queryHandle else { return }
        var nextSel = Set<UInt32>()
        var lastIdx: UInt32?
        for row in tableView.selectedRowIndexes {
            if let idx = qh.itemIdx(at: row) {
                nextSel.insert(idx)
                lastIdx = idx
            }
        }
        if tableView.clickedRow >= 0, let clickedIdx = qh.itemIdx(at: tableView.clickedRow), nextSel.contains(clickedIdx) {
            lastIdx = clickedIdx
        }
        st.setSelection(nextSel, primary: lastIdx)
    }

    @objc private func tableDoubleClicked(_ sender: Any?) {
        let row = tableView.clickedRow
        guard row >= 0, let st = appState, let idx = st.queryHandle?.itemIdx(at: row) else { return }
        if let iid = st.libHandle?.itemId(itemIdx: idx), !iid.isEmpty {
            VisualTrailsStore.store(for: st).autoRecordAssetIfActive(assetId: iid, appState: st)
        }
        st.performAssetOpenTrigger(.doubleClick, targetItemIdx: idx, quickLookOwner: self)
    }

    private func advanceListSelectionAfterCullIfEnabled(after trigger: CullAdvanceMode) {
        guard let st = appState, st.cullAdvance == trigger, st.selectedItemIndices.count == 1 else { return }
        stepReviewRow(1, in: st)
    }

    private func stepReviewRow(_ delta: Int, in st: AppState) {
        guard let qh = st.queryHandle, tableView.numberOfRows > 0 else { return }
        guard let primary = st.primarySelectedIndex,
              let curRow = qh.pos(for: primary)
        else { return }
        let nextRow = max(0, min(tableView.numberOfRows - 1, curRow + delta))
        guard nextRow != curRow, let nextIdx = qh.itemIdx(at: nextRow) else { return }
        st.setSelection([nextIdx], primary: nextIdx)
        tableView.scrollRowToVisible(nextRow)
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard let st = appState else { return false }
        if st.showQuickJump { return true }
        if PrivacyVaultController.shared.isPrivacyShieldActive {
            return false
        }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // Esc -> LIFO aligned with S1 / Contract A
        if event.keyCode == 53 && mods.isEmpty {
            if st.lightboxItemIdx != nil {
                st.closeLightbox()
                return true
            }
            if st.painterSourceItemIdx != nil {
                st.painterSourceItemIdx = nil
                return true
            }
            if st.activeSimilarityBanner != nil {
                st.clearSimilarityMode()
                return true
            }
            if !st.selectedItemIndices.isEmpty {
                st.clearSelection()
                return true
            }
            return false
        }
        // ⌥⌘R -> Reveal in Finder
        if mods == [.command, .option] && event.charactersIgnoringModifiers?.lowercased() == "r" {
            if let p = st.primarySelectedIndex {
                st.libHandle?.revealItem(itemIdx: p)
            }
            return true
        }
        // ⌘⌫ / ⌘⌦ -> Trash / Hide (NEVER restores in Trash scope, matching MainApp.swift)
        if mods == .command && (event.keyCode == 51 || event.keyCode == 117) {
            if st.scope == .trash {
                return false
            }
            if !st.selectedItemIndices.isEmpty && st.isWritable {
                st.moveSelectedToTrash()
                return true
            }
            return false
        }
        // ⇧⌘E -> Export
        if mods == [.command, .shift] && event.charactersIgnoringModifiers?.lowercased() == "e" {
            if !st.selectedItemIndices.isEmpty && !st.isInPlaceOfflineReadOnly {
                st.openExportSheet()
                return true
            }
            return false
        }
        // ⌘G / ⇧⌘G -> Stack / Dissolve
        if mods == .command && event.charactersIgnoringModifiers?.lowercased() == "g" {
            st.createStackFromSelection()
            return true
        }
        if mods == [.command, .shift] && event.charactersIgnoringModifiers?.lowercased() == "g" {
            st.dissolveStackContainingSelection()
            return true
        }

        // ⌥Space -> Always QuickLook
        if mods == .option && event.keyCode == 49 {
            toggleQuickLook()
            return true
        }

        guard mods.isEmpty else { return false }

        if event.keyCode == 49 { // Space -> Configured action (default: Trove Lightbox)
            if let p = st.primarySelectedIndex, let iid = st.libHandle?.itemId(itemIdx: p), !iid.isEmpty {
                VisualTrailsStore.store(for: st).autoRecordAssetIfActive(assetId: iid, appState: st)
            }
            return st.performAssetOpenTrigger(.space, quickLookOwner: self)
        }
        if event.keyCode == 36 || event.keyCode == 76 { // Return -> Configured action
            if let p = st.primarySelectedIndex, let iid = st.libHandle?.itemId(itemIdx: p), !iid.isEmpty {
                VisualTrailsStore.store(for: st).autoRecordAssetIfActive(assetId: iid, appState: st)
            }
            if st.performAssetOpenTrigger(.enter, quickLookOwner: self) {
                return true
            }
        }

        if let raw = event.charactersIgnoringModifiers?.lowercased() {
            let oneHanded = st.workbench.mode == .review && st.review.oneHanded
            if oneHanded, raw == "q" || raw == "e" {
                stepReviewRow(raw == "q" ? -1 : 1, in: st)
                return true
            }
            let ch = oneHanded ? st.review.reviewKey(raw) : raw
            if ch == "b" {
                if !st.selectedItemIndices.isEmpty {
                    st.toggleShelfForSelection()
                } else {
                    st.showShelf.toggle()
                }
                return true
            }
            if !st.selectedItemIndices.isEmpty {
                switch ch {
                case "0", "1", "2", "3", "4", "5":
                    if let star = Int(ch) {
                        let single = st.selectedItemIndices.count == 1
                        if st.updateSelectedItems(spec: ["star": star]), star > 0, single {
                            advanceListSelectionAfterCullIfEnabled(after: .rating)
                        }
                        return true
                    }
                case "p":
                    let single = st.selectedItemIndices.count == 1
                    let origPrimary = st.primarySelectedIndex
                    if st.setTriageForSelection(.pick) && single && st.primarySelectedIndex == origPrimary { advanceListSelectionAfterCullIfEnabled(after: .flag) }
                    return true
                case "x":
                    let single = st.selectedItemIndices.count == 1
                    let origPrimary = st.primarySelectedIndex
                    if st.setTriageForSelection(.reject) && single && st.primarySelectedIndex == origPrimary { advanceListSelectionAfterCullIfEnabled(after: .flag) }
                    return true
                case "u":
                    st.setTriageForSelection(.none)
                    return true
                case ".":
                    _ = st.repeatLastQuickAction()
                    return true
                case "c":
                    st.openCompare()
                    return true
                case "n":
                    st.openSurvey()
                    return true
                default:
                    break
                }
            }
        }
        return false
    }

    func buildContextMenu(for event: NSEvent) -> NSMenu? {
        guard let st = appState, let qh = st.queryHandle else { return nil }
        let pt = tableView.convert(event.locationInWindow, from: nil)
        let row = tableView.row(at: pt)
        if row >= 0 && !tableView.isRowSelected(row) {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        guard !st.selectedItemIndices.isEmpty else { return nil }

        let menu = NSMenu()
        menu.autoenablesItems = false
        let writable = st.isWritable
        let roReason = st.readOnlyReasonMessage

        let targetIdx: UInt32? = (st.selectedItemIndices.count == 1)
            ? st.primarySelectedIndex
            : (row >= 0 ? qh.itemIdx(at: row) : nil)
        if let targetIdx {
            let openItem = menu.addItem(withTitle: TroveL10n.t("list.menu.view_lightbox", fallback: "查看大图"), action: #selector(ctxOpenLightbox), keyEquivalent: "")
            openItem.target = self
            openItem.representedObject = NSNumber(value: targetIdx)

            if let ext = st.libHandle?.itemBrief(itemIdx: targetIdx)?.ext,
               AssetTaxonomy.videoExts.contains(AssetTaxonomy.normalizeExt(ext))
            {
                let peekItem = menu.addItem(
                    withTitle: TroveL10n.t("video.peek.context_menu", fallback: "全片 16 帧速览"),
                    action: #selector(ctxOpenVideoContactPeek(_:)),
                    keyEquivalent: ""
                )
                peekItem.target = self
                peekItem.representedObject = NSNumber(value: targetIdx)
            }
        }

        let ql = menu.addItem(withTitle: TroveL10n.termQuickLook, action: #selector(ctxQuickLook), keyEquivalent: "")
        ql.target = self

        let openExt = menu.addItem(withTitle: TroveL10n.t("menu.open_default_app", fallback: "用默认应用打开"), action: #selector(ctxOpenExternal), keyEquivalent: "")
        openExt.target = self

        let cmpItem = menu.addItem(withTitle: "\(TroveL10n.termCompare) (C)", action: #selector(ctxOpenCompare), keyEquivalent: "")
        cmpItem.target = self

        let srvItem = menu.addItem(withTitle: "\(TroveL10n.termSurvey) (N)", action: #selector(ctxOpenSurvey), keyEquivalent: "")
        srvItem.target = self

        menu.addItem(.separator())

        // Rating submenu
        let starSub = NSMenu()
        starSub.autoenablesItems = false
        for n in 0...5 {
            let title = n == 0 ? TroveL10n.t("list.menu.clear_rating", fallback: "清除评分 (0)") : String(repeating: "★", count: n) + " (\(n))"
            let mi = starSub.addItem(withTitle: title, action: #selector(ctxSetStar(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = n
            mi.isEnabled = writable
            if !writable { mi.toolTip = roReason }
        }
        let starRoot = menu.addItem(withTitle: TroveL10n.t("list.menu.rating", fallback: "星级评分"), action: nil, keyEquivalent: "")
        starRoot.submenu = starSub

        // Triage submenu
        let triSub = NSMenu()
        triSub.autoenablesItems = false
        let tPick = triSub.addItem(withTitle: TroveL10n.t("list.menu.triage_pick", fallback: "标记为精选 (P)"), action: #selector(ctxTriagePick), keyEquivalent: "")
        tPick.target = self
        tPick.isEnabled = writable
        if !writable { tPick.toolTip = roReason }
        let tRej = triSub.addItem(withTitle: TroveL10n.t("list.menu.triage_reject", fallback: "标记为淘汰 (X)"), action: #selector(ctxTriageReject), keyEquivalent: "")
        tRej.target = self
        tRej.isEnabled = writable
        if !writable { tRej.toolTip = roReason }
        let tClr = triSub.addItem(withTitle: TroveL10n.t("list.menu.triage_clear", fallback: "清除审片标记 (U)"), action: #selector(ctxTriageClear), keyEquivalent: "")
        tClr.target = self
        tClr.isEnabled = writable
        if !writable { tClr.toolTip = roReason }
        let triRoot = menu.addItem(withTitle: TroveL10n.t("list.menu.triage", fallback: "审片标记"), action: nil, keyEquivalent: "")
        triRoot.submenu = triSub

        // Writable folders archive submenu (excludes read-only physical FS folders; overflows > 40 into "More folders…")
        let writableFolders = st.writableFolders
        if !writableFolders.isEmpty {
            let fSub = NSMenu()
            fSub.autoenablesItems = false
            let directLimit = 40
            for f in writableFolders.prefix(directLimit) {
                let indent = String(repeating: "  ", count: min(f.depth, 4))
                let mi = fSub.addItem(withTitle: "\(indent)\(f.name)", action: #selector(ctxAddToFolder(_:)), keyEquivalent: "")
                mi.target = self
                mi.representedObject = f.id
                mi.isEnabled = writable
                if !writable { mi.toolTip = roReason }
            }
            if writableFolders.count > directLimit {
                fSub.addItem(.separator())
                let overflow = Array(writableFolders.dropFirst(directLimit))
                let moreSub = NSMenu()
                moreSub.autoenablesItems = false
                for f in overflow {
                    let indent = String(repeating: "  ", count: min(f.depth, 4))
                    let mi = moreSub.addItem(withTitle: "\(indent)\(f.name)", action: #selector(ctxAddToFolder(_:)), keyEquivalent: "")
                    mi.target = self
                    mi.representedObject = f.id
                    mi.isEnabled = writable
                    if !writable { mi.toolTip = roReason }
                }
                let moreTitle = TroveL10n.f("list.menu.more_folders", fallback: "更多文件夹（%d）…", overflow.count)
                let moreRoot = fSub.addItem(withTitle: moreTitle, action: nil, keyEquivalent: "")
                moreRoot.submenu = moreSub
            }
            let fRoot = menu.addItem(
                withTitle: st.isInPlaceLibrary
                    ? TroveL10n.t("list.menu.archive_collection", fallback: "归档到虚拟合集")
                    : TroveL10n.t("list.menu.archive_folder", fallback: "归档到文件夹"),
                action: nil,
                keyEquivalent: ""
            )
            fRoot.submenu = fSub
        }

        menu.addItem(.separator())

        let shelfItem = menu.addItem(withTitle: TroveL10n.t("list.menu.toggle_shelf", fallback: "加入 / 移出暂存架 (B)"), action: #selector(ctxToggleShelf), keyEquivalent: "")
        shelfItem.target = self

        if st.selectedItemIndices.count >= 2 {
            let stackItem = menu.addItem(withTitle: TroveL10n.t("list.menu.create_stack", fallback: "创建叠放组 (⌘G)"), action: #selector(ctxCreateStack), keyEquivalent: "")
            stackItem.target = self
            stackItem.isEnabled = writable
            if !writable { stackItem.toolTip = roReason }
        }

        let boards = st.extendedMeta.doc.moodboards
        if boards.count > 1 {
            let moodSub = NSMenu()
            moodSub.autoenablesItems = false
            for b in boards {
                let title = b.id == st.activeMoodboardId
                    ? TroveL10n.f("canvas.ctx.moodboard_current", fallback: "%@（当前）", b.name)
                    : b.name
                let mi = moodSub.addItem(withTitle: title, action: #selector(ctxAddToMoodboard(_:)), keyEquivalent: "")
                mi.target = self
                mi.representedObject = b.id
                mi.isEnabled = writable
                if !writable { mi.toolTip = roReason }
            }
            let moodRoot = menu.addItem(withTitle: TroveL10n.t("list.menu.add_moodboard", fallback: "加入情绪板"), action: nil, keyEquivalent: "")
            moodRoot.submenu = moodSub
            moodRoot.isEnabled = writable
            if !writable { moodRoot.toolTip = roReason }
        } else {
            let moodItem = menu.addItem(withTitle: TroveL10n.t("list.menu.add_moodboard", fallback: "加入情绪板"), action: #selector(ctxAddToMoodboard(_:)), keyEquivalent: "")
            moodItem.target = self
            moodItem.representedObject = st.activeMoodboardId ?? boards.first?.id
            moodItem.isEnabled = writable
            if !writable { moodItem.toolTip = roReason }
        }

        let trailItem = menu.addItem(
            withTitle: TroveL10n.t("canvas.ctx.add_to_trail", fallback: "加入当前探索轨迹"),
            action: #selector(ctxAddToVisualTrail),
            keyEquivalent: ""
        )
        trailItem.target = self
        trailItem.isEnabled = writable
        if !writable { trailItem.toolTip = roReason }

        // W8 & W3 Parity: "Explore Visually" submenu & Format Painter
        if st.selectedItemIndices.count == 1, let primary = st.primarySelectedIndex {
            let exploreMenu = NSMenu()
            exploreMenu.autoenablesItems = false

            let simCol = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.find_color_similar", fallback: "查找相近色调"),
                action: #selector(ctxFindColorSimilar(_:)),
                keyEquivalent: ""
            )
            simCol.target = self
            simCol.representedObject = NSNumber(value: primary)

            let simVis = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.find_visual_similar", fallback: "查找相似画面"),
                action: #selector(ctxFindVisualSimilar(_:)),
                keyEquivalent: ""
            )
            simVis.target = self
            simVis.representedObject = NSNumber(value: primary)

            let imgText = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.image_plus_text", fallback: "以图加词语义搜图…"),
                action: #selector(ctxStartImagePlusText(_:)),
                keyEquivalent: ""
            )
            imgText.target = self
            imgText.representedObject = NSNumber(value: primary)

            let radarItem = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.visual_radar", fallback: "多维视觉雷达搜图"),
                action: #selector(ctxVisualRadarSimilar(_:)),
                keyEquivalent: ""
            )
            radarItem.target = self
            radarItem.representedObject = NSNumber(value: primary)

            exploreMenu.addItem(.separator())

            let recipePos = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.recipe_add_pos", fallback: "+ 加入视觉配方（正向参考）"),
                action: #selector(ctxAddVisualRecipePos(_:)),
                keyEquivalent: ""
            )
            recipePos.target = self
            recipePos.representedObject = NSNumber(value: primary)

            let recipeNeg = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.recipe_add_neg", fallback: "− 加入视觉配方（负向排除）"),
                action: #selector(ctxAddVisualRecipeNeg(_:)),
                keyEquivalent: ""
            )
            recipeNeg.target = self
            recipeNeg.representedObject = NSNumber(value: primary)

            let exploreParent = menu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.explore_visually", fallback: "以图探索"),
                action: nil,
                keyEquivalent: ""
            )
            exploreParent.submenu = exploreMenu

            let paintSrc = menu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.set_painter_source", fallback: "设为格式刷源"),
                action: #selector(ctxStartPainter(_:)),
                keyEquivalent: ""
            )
            paintSrc.target = self
            paintSrc.representedObject = NSNumber(value: primary)
            paintSrc.isEnabled = writable || st.painterSourceItemIdx == primary
            if !paintSrc.isEnabled { paintSrc.toolTip = roReason }
        } else if st.selectedItemIndices.count >= 2 {
            let exploreMenu = NSMenu()
            exploreMenu.autoenablesItems = false
            let batchPos = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.recipe_batch_pos", fallback: "+ 将选中项加入视觉配方"),
                action: #selector(ctxAddSelectedToVisualRecipePos),
                keyEquivalent: ""
            )
            batchPos.target = self
            let batchNeg = exploreMenu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.recipe_batch_neg", fallback: "− 将选中项排除出视觉配方"),
                action: #selector(ctxAddSelectedToVisualRecipeNeg),
                keyEquivalent: ""
            )
            batchNeg.target = self
            let exploreParent = menu.addItem(
                withTitle: TroveL10n.t("canvas.ctx.explore_visually", fallback: "以图探索"),
                action: nil,
                keyEquivalent: ""
            )
            exploreParent.submenu = exploreMenu
        }

        if st.selectedItemIndices.count == 1 {
            let renameSingle = menu.addItem(withTitle: TroveL10n.t("canvas.ctx.rename", fallback: "重命名…"), action: #selector(ctxRename), keyEquivalent: "")
            renameSingle.target = self
            renameSingle.isEnabled = writable
            if !writable { renameSingle.toolTip = roReason }
        } else {
            let renameItem = menu.addItem(withTitle: TroveL10n.t("menu.batch_rename", fallback: "批量重命名…"), action: #selector(ctxBatchRename), keyEquivalent: "")
            renameItem.target = self
            renameItem.isEnabled = writable
            if !writable { renameItem.toolTip = roReason }
        }

        let exportItem = menu.addItem(withTitle: TroveL10n.t("list.menu.export_selected", fallback: "导出选中素材… (⇧⌘E)"), action: #selector(ctxExport), keyEquivalent: "")
        exportItem.target = self
        exportItem.isEnabled = !st.isInPlaceOfflineReadOnly

        menu.addItem(.separator())

        let reveal = menu.addItem(withTitle: TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示"), action: #selector(ctxReveal), keyEquivalent: "")
        reveal.target = self
        let copyAssets = menu.addItem(withTitle: TroveL10n.t("list.menu.copy_assets", fallback: "复制素材"), action: #selector(ctxCopyAssets), keyEquivalent: "c")
        copyAssets.keyEquivalentModifierMask = .command
        copyAssets.target = self
        let copyPaths = menu.addItem(withTitle: TroveL10n.t("menu.copy_file_paths", fallback: "复制文件路径"), action: #selector(ctxCopyPaths), keyEquivalent: "c")
        copyPaths.keyEquivalentModifierMask = [.command, .option]
        copyPaths.target = self

        let selectedIds = st.selectedItemIds()
        let beforeCloudCount = menu.items.count
        ICloudContextMenuBuilder.appendCloudSubmenuIfRelevant(
            to: menu,
            appState: st,
            itemIds: selectedIds,
            target: self,
            downloadAction: #selector(ctxCloudDownload),
            evictAction: #selector(ctxCloudEvict),
            resolveConflictAction: #selector(ctxCloudResolveConflict)
        )
        if menu.items.count > beforeCloudCount, let cloudSub = menu.items.last?.submenu {
            let downloadingCount = selectedIds.reduce(0) { $0 + (st.cloudResidency(forItemId: $1).isDownloading ? 1 : 0) }
            if downloadingCount > 0 {
                let cancelTitle = downloadingCount > 1
                    ? TroveL10n.f("list.menu.cancel_download_n", fallback: "取消下载（%d 项）", downloadingCount)
                    : TroveL10n.t("list.menu.cancel_download", fallback: "取消下载")
                let cancelItem = NSMenuItem(title: cancelTitle, action: #selector(ctxCloudCancelDownload), keyEquivalent: "")
                cancelItem.target = self
                cancelItem.isEnabled = true
                cloudSub.insertItem(cancelItem, at: min(1, cloudSub.items.count))
            }
        }

        menu.addItem(.separator())
        if st.scope == .trash {
            let restore = menu.addItem(withTitle: st.restoreFromTrashActionTitle, action: #selector(ctxRestore), keyEquivalent: "")
            restore.target = self
            restore.isEnabled = writable
            if !writable { restore.toolTip = roReason }
        } else {
            let trash = menu.addItem(withTitle: st.moveToTrashActionTitle, action: #selector(ctxTrash), keyEquivalent: "")
            trash.target = self
            trash.isEnabled = writable
            if !writable { trash.toolTip = roReason }

            if st.canMoveInPlaceToSystemTrash && st.skipInPlaceHideConfirm {
                let sysTrash = menu.addItem(withTitle: st.moveToSystemTrashActionTitle, action: #selector(ctxSystemTrash), keyEquivalent: "")
                sysTrash.target = self
                sysTrash.isEnabled = writable
                if !writable { sysTrash.toolTip = roReason }
            }
        }
        return menu
    }

    @objc private func ctxOpenLightbox(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            appState?.openLightbox(itemIdx: n.uint32Value)
        }
    }

    @objc private func ctxOpenVideoContactPeek(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            appState?.openVideoContactPeek(itemIdx: Int(n.uint32Value))
        }
    }

    @objc private func ctxOpenCompare() { appState?.openCompare() }
    @objc private func ctxOpenSurvey() { appState?.openSurvey() }
    @objc private func ctxCloudDownload() {
        guard let st = appState else { return }
        let ids = st.selectedItemIds()
        Task { @MainActor in
            _ = await st.hydrateItems(ids: ids)
        }
    }
    @objc private func ctxCloudCancelDownload() {
        guard let st = appState else { return }
        let downloadingIds = st.selectedItemIds().filter { st.cloudResidency(forItemId: $0).isDownloading }
        if !downloadingIds.isEmpty {
            st.cancelHydration(ids: downloadingIds)
        }
    }
    @objc private func ctxCloudEvict() {
        guard let st = appState else { return }
        let ids = st.selectedItemIds()
        Task { @MainActor in
            _ = await st.evictItems(ids: ids)
        }
    }
    @objc private func ctxCloudResolveConflict() {
        appState?.openBatchSheet(.syncConflict)
    }
    @objc private func ctxSetStar(_ sender: NSMenuItem) { appState?.updateSelectedItems(spec: ["star": sender.tag]) }
    @objc private func ctxTriagePick() { appState?.setTriageForSelection(.pick) }
    @objc private func ctxTriageReject() { appState?.setTriageForSelection(.reject) }
    @objc private func ctxTriageClear() { appState?.setTriageForSelection(.none) }
    @objc private func ctxAddToFolder(_ sender: NSMenuItem) {
        if let fid = sender.representedObject as? String {
            appState?.addSelectedToFolder(folderId: fid)
        }
    }
    @objc private func ctxToggleShelf() { appState?.toggleShelfForSelection() }
    @objc private func ctxCreateStack() { appState?.createStackFromSelection() }
    @objc private func ctxRename() { appState?.promptRenamePrimaryItem() }
    @objc private func ctxBatchRename() { appState?.openBatchSheet(.batchRename) }
    @objc private func ctxExport() { appState?.openExportSheet() }

    @objc private func ctxAddToMoodboard(_ sender: NSMenuItem) {
        let boardId = sender.representedObject as? String ?? appState?.activeMoodboardId
        _ = appState?.addSelectedToMoodboard(boardId: boardId)
    }

    @objc private func ctxAddToVisualTrail() {
        guard let st = appState, let lib = st.libHandle else { return }
        let ids = st.orderedSelectedIndices().compactMap { lib.itemId(itemIdx: $0) }.filter { !$0.isEmpty }
        guard !ids.isEmpty else { return }
        let store = VisualTrailsStore.store(for: st)
        store.ensureLoaded(for: st)
        var added = 0
        for iid in ids.prefix(12) {
            if store.addStep(assetId: iid, note: "", appState: st) != nil {
                added += 1
            }
        }
        if added > 0 {
            st.showToast(
                TroveL10n.f("trails.toast.added_assets", fallback: "已将 %d 项加入当前探索轨迹", added),
                severity: .success
            )
        }
    }

    @objc private func ctxFindColorSimilar(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            let idx = n.uint32Value
            if let st = appState, let iid = st.libHandle?.itemId(itemIdx: idx), !iid.isEmpty {
                VisualTrailsStore.store(for: st).autoRecordAssetIfActive(assetId: iid, appState: st)
            }
            appState?.findColorSimilar(itemIdx: idx)
        }
    }

    @objc private func ctxFindVisualSimilar(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            let idx = n.uint32Value
            if let st = appState, let iid = st.libHandle?.itemId(itemIdx: idx), !iid.isEmpty {
                VisualTrailsStore.store(for: st).autoRecordAssetIfActive(assetId: iid, appState: st)
            }
            appState?.findVisualSimilar(itemIdx: idx)
        }
    }

    @objc private func ctxStartImagePlusText(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            appState?.startImagePlusTextSemanticSearch(itemIdx: n.uint32Value)
        }
    }

    @objc private func ctxVisualRadarSimilar(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            appState?.findVisualRadarSimilar(itemIdx: n.uint32Value)
        }
    }

    @objc private func ctxAddVisualRecipePos(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            _ = appState?.addItemToVisualRecipe(itemIdx: n.uint32Value, positive: true)
        }
    }

    @objc private func ctxAddVisualRecipeNeg(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            _ = appState?.addItemToVisualRecipe(itemIdx: n.uint32Value, positive: false)
        }
    }

    @objc private func ctxAddSelectedToVisualRecipePos() {
        _ = appState?.addSelectedItemsToVisualRecipe(positive: true)
    }

    @objc private func ctxAddSelectedToVisualRecipeNeg() {
        _ = appState?.addSelectedItemsToVisualRecipe(positive: false)
    }

    @objc private func ctxStartPainter(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            appState?.togglePainterSource(itemIdx: n.uint32Value)
        }
    }

    @objc private func ctxQuickLook() { toggleQuickLook() }
    @objc private func ctxOpenExternal() { appState?.openSelectedInDefaultApp() }

    @objc private func ctxReveal() {
        if let p = appState?.primarySelectedIndex { appState?.libHandle?.revealItem(itemIdx: p) }
    }

    @objc private func ctxCopyAssets() {
        handleCopy(nil)
    }

    @objc private func ctxCopyPaths() {
        appState?.copySelectedFilePaths()
    }

    @objc private func ctxTrash() { appState?.moveSelectedToTrash() }
    @objc private func ctxSystemTrash() { appState?.promptMoveSelectedToSystemTrash() }
    @objc private func ctxRestore() { appState?.restoreSelectedFromTrash() }

    func canCopySelection() -> Bool {
        guard let st = appState else { return false }
        return ClipboardService.canCopy(from: st)
    }

    func canPasteFromClipboard() -> Bool {
        guard let st = appState, st.libHandle != nil, st.isWritable else { return false }
        return ClipboardService.canPaste()
    }

    func handleCopy(_ sender: Any?) {
        guard let st = appState else { return }
        _ = ClipboardService.copySelection(from: st)
    }

    func handlePaste(_ sender: Any?) {
        guard let st = appState, st.libHandle != nil, st.isWritable else { return }
        let allowDup = NSApp.currentEvent?.modifierFlags.contains([.option, .shift]) == true
        ClipboardService.triggerPaste(into: st, allowSelfDuplicate: allowDup)
    }

    func toggleQuickLook() {
        appState?.toggleQuickLook(owner: self)
    }

    // MARK: - Virtual Asset & Rich Media Thumbnail Synthesis (Zero Blank Grey Boxes / Zero Dark-Mode White Paper Icons)

    private func configurePreview(
        _ cell: ListNameCellView,
        item: ItemBrief,
        itemIdx: UInt32,
        isVirtual: Bool,
        lib: TroveLibraryHandle
    ) {
        let itemId = item.id
        let ext = item.ext
        let domain = item.resolvedDomain
        let revision = lastRev
        let apply: @MainActor (NSImage?) -> Void = { [weak self, weak cell, weak lib] image in
            guard let image, let lib, self?.appState?.libHandle === lib, self?.lastRev == revision,
                  let cell, cell.representedItemId == itemId else { return }
            cell.thumbView.image = image
        }
        let cache = AsyncThumbnailCache.shared
        let isVideo = AssetTaxonomy.videoContainerExts.contains(ext.lowercased())
        let usesPlaceholder = isVirtual || isVideo || domain == .motionVideo || domain == .audioSound || domain == .spatial3d
        let hit: NSImage?
        if isVirtual {
            hit = cache.request(.virtual(itemId: itemId, library: lib.path, revision: revision), decode: {
                let payload = TroveLibraryHandle.parsePayload(from: lib.itemDetailDict(itemIdx: itemIdx))
                return Self.renderVirtualPayloadThumbnail(payload: payload, ext: ext, domain: domain)
            }, completion: apply)
        } else if isVideo, let video = lib.originalPath(itemIdx: itemIdx) {
            let thumb = lib.thumbPath(itemIdx: itemIdx)
            hit = cache.request(.video(itemId: itemId, path: video, poster: thumb), decode: {
                // A supplied poster wins. Only extract a frame if the poster is unavailable.
                if let thumb, thumb != video, let poster = MediaImageDecoder.loadNSImage(atPath: thumb, maxPixelSize: 96) {
                    return poster
                }
                return Self.videoFrameThumbnail(path: video)
            }, completion: apply)
        } else if let path = lib.thumbPath(itemIdx: itemIdx) ?? lib.originalPath(itemIdx: itemIdx) {
            hit = cache.requestThumbnail(
                itemId: itemId, path: path, maxPixel: 96, fallbackToFileIcon: !usesPlaceholder, completion: apply
            )
        } else {
            hit = nil
        }
        cell.thumbView.image = hit ?? (usesPlaceholder
            ? Self.makeModalityPlaceholderTile(ext: ext, domain: domain, isVirtual: isVirtual) : nil)
    }

    private nonisolated static func videoFrameThumbnail(path: String) -> NSImage? {
        guard ICloudPlatformService.isLocallyReadable(path: path) else { return nil }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: path)))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 96, height: 96)
        for time in [CMTime(seconds: 0.2, preferredTimescale: 600), .zero] {
            if let frame = try? generator.copyCGImage(at: time, actualTime: nil) {
                return NSImage(cgImage: frame, size: NSSize(width: 38, height: 38))
            }
        }
        return nil
    }

    private nonisolated static func parseHexNSColor(_ hex: String) -> NSColor? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let val = UInt32(cleaned, radix: 16) else { return nil }
        let r = CGFloat((val >> 16) & 0xFF) / 255.0
        let g = CGFloat((val >> 8) & 0xFF) / 255.0
        let b = CGFloat(val & 0xFF) / 255.0
        return NSColor(displayP3Red: r, green: g, blue: b, alpha: 1.0)
    }

    private nonisolated static func renderVirtualPayloadThumbnail(
        payload: AssetPayloadRecord?,
        ext: String,
        domain: AssetDomain
    ) -> NSImage {
        let size = NSSize(width: 76, height: 76)
        if let payload {
            let swatches = payload.swatchHexColors.compactMap(parseHexNSColor)
            if !swatches.isEmpty {
                return NSImage(size: size, flipped: false) { rect in
                    let clip = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 12, yRadius: 12)
                    clip.addClip()
                    let count = CGFloat(swatches.count)
                    let stripeW = rect.width / max(1, count)
                    for (idx, col) in swatches.enumerated() {
                        col.setFill()
                        let r = NSRect(x: CGFloat(idx) * stripeW, y: 0, width: stripeW + 1, height: rect.height)
                        r.fill()
                    }
                    NSColor.black.withAlphaComponent(0.14).setStroke()
                    clip.lineWidth = 1.5
                    clip.stroke()
                    return true
                }
            }

            if payload.typedKind == .easingCurve, let pts = payload.easingControlPoints, pts.count == 4 {
                return NSImage(size: size, flipped: false) { rect in
                    let bg = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 12, yRadius: 12)
                    NSColor(calibratedRed: 0.13, green: 0.16, blue: 0.24, alpha: 1.0).setFill()
                    bg.fill()
                    let pad: CGFloat = 14
                    let w = rect.width - pad * 2
                    let h = rect.height - pad * 2
                    NSColor.white.withAlphaComponent(0.18).setStroke()
                    let axis = NSBezierPath()
                    axis.move(to: NSPoint(x: pad, y: pad))
                    axis.line(to: NSPoint(x: pad + w, y: pad))
                    axis.move(to: NSPoint(x: pad, y: pad))
                    axis.line(to: NSPoint(x: pad, y: pad + h))
                    axis.lineWidth = 1.5
                    axis.stroke()
                    let p0 = NSPoint(x: pad, y: pad)
                    let p1 = NSPoint(x: pad + CGFloat(pts[0]) * w, y: pad + CGFloat(max(0, min(1.15, pts[1]))) * h)
                    let p2 = NSPoint(x: pad + CGFloat(pts[2]) * w, y: pad + CGFloat(max(0, min(1.15, pts[3]))) * h)
                    let p3 = NSPoint(x: pad + w, y: pad + h)
                    let curve = NSBezierPath()
                    curve.move(to: p0)
                    curve.curve(to: p3, controlPoint1: p1, controlPoint2: p2)
                    NSColor(calibratedRed: 0.32, green: 0.78, blue: 0.98, alpha: 1.0).setStroke()
                    curve.lineWidth = 4.0
                    curve.lineCapStyle = .round
                    curve.stroke()
                    return true
                }
            }

            if payload.typedKind == .promptTemplate {
                return makeBadgeCardImage(
                    topColor: NSColor(calibratedRed: 0.25, green: 0.20, blue: 0.44, alpha: 1.0),
                    bottomColor: NSColor(calibratedRed: 0.15, green: 0.13, blue: 0.28, alpha: 1.0),
                    symbolName: "sparkles",
                    tint: NSColor(calibratedRed: 0.76, green: 0.66, blue: 1.0, alpha: 1.0),
                    tagText: "PROMPT"
                )
            }

            if payload.typedKind == .markdownNote {
                return makeBadgeCardImage(
                    topColor: NSColor(calibratedRed: 0.14, green: 0.24, blue: 0.34, alpha: 1.0),
                    bottomColor: NSColor(calibratedRed: 0.10, green: 0.17, blue: 0.25, alpha: 1.0),
                    symbolName: "doc.text.fill",
                    tint: NSColor(calibratedRed: 0.54, green: 0.80, blue: 0.98, alpha: 1.0),
                    tagText: "NOTE"
                )
            }
        }
        return makeModalityPlaceholderTile(ext: ext, domain: domain, isVirtual: true)
    }

    private nonisolated static func makeModalityPlaceholderTile(
        ext: String,
        domain: AssetDomain,
        isVirtual: Bool
    ) -> NSImage {
        let extUpper = ext.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let tag = extUpper.isEmpty ? (isVirtual ? "NOTE" : "FILE") : String(extUpper.prefix(5))
        switch domain {
        case .motionVideo:
            return makeBadgeCardImage(
                topColor: NSColor(calibratedRed: 0.23, green: 0.16, blue: 0.34, alpha: 1.0),
                bottomColor: NSColor(calibratedRed: 0.14, green: 0.10, blue: 0.22, alpha: 1.0),
                symbolName: "film.fill",
                tint: NSColor(calibratedRed: 0.78, green: 0.60, blue: 1.0, alpha: 1.0),
                tagText: tag
            )
        case .audioSound:
            return makeBadgeCardImage(
                topColor: NSColor(calibratedRed: 0.34, green: 0.14, blue: 0.24, alpha: 1.0),
                bottomColor: NSColor(calibratedRed: 0.20, green: 0.09, blue: 0.15, alpha: 1.0),
                symbolName: "waveform",
                tint: NSColor(calibratedRed: 1.0, green: 0.56, blue: 0.74, alpha: 1.0),
                tagText: tag
            )
        case .spatial3d:
            return makeBadgeCardImage(
                topColor: NSColor(calibratedRed: 0.12, green: 0.25, blue: 0.28, alpha: 1.0),
                bottomColor: NSColor(calibratedRed: 0.08, green: 0.16, blue: 0.19, alpha: 1.0),
                symbolName: "cube.transparent.fill",
                tint: NSColor(calibratedRed: 0.44, green: 0.90, blue: 0.86, alpha: 1.0),
                tagText: tag
            )
        default:
            if extUpper == "MD" {
                return makeBadgeCardImage(
                    topColor: NSColor(calibratedRed: 0.14, green: 0.24, blue: 0.34, alpha: 1.0),
                    bottomColor: NSColor(calibratedRed: 0.10, green: 0.17, blue: 0.25, alpha: 1.0),
                    symbolName: "doc.text.fill",
                    tint: NSColor(calibratedRed: 0.54, green: 0.80, blue: 0.98, alpha: 1.0),
                    tagText: "MD"
                )
            }
            return makeBadgeCardImage(
                topColor: NSColor(calibratedRed: 0.20, green: 0.22, blue: 0.26, alpha: 1.0),
                bottomColor: NSColor(calibratedRed: 0.14, green: 0.15, blue: 0.18, alpha: 1.0),
                symbolName: isVirtual ? "paintpalette.fill" : "doc.fill",
                tint: NSColor(calibratedRed: 0.78, green: 0.82, blue: 0.88, alpha: 1.0),
                tagText: tag
            )
        }
    }

    private nonisolated static func makeBadgeCardImage(
        topColor: NSColor,
        bottomColor: NSColor,
        symbolName: String,
        tint: NSColor,
        tagText: String
    ) -> NSImage {
        let size = NSSize(width: 76, height: 76)
        return NSImage(size: size, flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 12, yRadius: 12)
            if let grad = NSGradient(starting: topColor, ending: bottomColor) {
                grad.draw(in: path, angle: -90)
            } else {
                topColor.setFill()
                path.fill()
            }
            if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 24, weight: .medium)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
                let configured = sym.withSymbolConfiguration(cfg) ?? sym
                let symSize = configured.size
                let targetRect = NSRect(
                    x: (rect.width - symSize.width) * 0.5,
                    y: rect.height * 0.42 - symSize.height * 0.35,
                    width: symSize.width,
                    height: symSize.height
                )
                configured.draw(in: targetRect)
            }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .bold),
                .foregroundColor: NSColor.white.withAlphaComponent(0.84),
            ]
            let attrStr = NSAttributedString(string: tagText, attributes: attrs)
            let strSize = attrStr.size()
            attrStr.draw(at: NSPoint(x: (rect.width - strSize.width) * 0.5, y: 8))
            return true
        }
    }
}

struct NativeListTableRepresentable: NSViewRepresentable {
    let appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var cloudHydration: ICloudHydrationManager
    var topContentInset: CGFloat
    var floatingTopExtra: CGFloat = 0
    var floatingBottomExtra: CGFloat = 0
    var layoutRevision: UInt64
    var selection: Set<UInt32>

    init(
        appState: AppState,
        topContentInset: CGFloat,
        floatingTopExtra: CGFloat = 0,
        floatingBottomExtra: CGFloat = 0,
        layoutRevision: UInt64,
        selection: Set<UInt32>
    ) {
        self.appState = appState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._cloudHydration = ObservedObject(wrappedValue: appState.cloudHydration)
        self.topContentInset = topContentInset
        self.floatingTopExtra = floatingTopExtra
        self.floatingBottomExtra = floatingBottomExtra
        self.layoutRevision = layoutRevision
        self.selection = selection
    }

    final class Coordinator {
        var lastTopInset: CGFloat = -1
        var lastFloatingTopExtra: CGFloat = -1
        var lastFloatingBottomExtra: CGFloat = -1
        var lastLayoutRevision: UInt64 = UInt64.max
        var lastMetaRevision: UInt64 = UInt64.max
        var lastSortKey: String = ""
        var lastCloudStamp: (Bool, Int, Int, Int) = (false, -1, -1, -1)
        var lastSelection: Set<UInt32> = []
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NativeListTableHostView {
        let v = NativeListTableHostView(appState: appState)
        v.topContentInset = topContentInset
        v.floatingTopExtra = floatingTopExtra
        v.floatingBottomExtra = floatingBottomExtra
        appState.listView = v
        context.coordinator.lastTopInset = topContentInset
        context.coordinator.lastFloatingTopExtra = floatingTopExtra
        context.coordinator.lastFloatingBottomExtra = floatingBottomExtra
        context.coordinator.lastLayoutRevision = layoutRevision
        context.coordinator.lastMetaRevision = appState.extendedMeta.revision
        context.coordinator.lastSortKey = appState.sortKey
        context.coordinator.lastCloudStamp = (
            appState.supportsCloudHydration,
            appState.cloudItemResidencyById.count,
            appState.cloudOnlyCount,
            cloudHydration.activeItemIds.count
        )
        context.coordinator.lastSelection = selection
        v.syncState()
        return v
    }

    func updateNSView(_ nsView: NativeListTableHostView, context: Context) {
        if appState.listView !== nsView {
            appState.listView = nsView
        }
        let c = context.coordinator
        var needsSync = false
        if abs(c.lastTopInset - topContentInset) > 0.5 {
            c.lastTopInset = topContentInset
            nsView.topContentInset = topContentInset
        }
        if abs(c.lastFloatingTopExtra - floatingTopExtra) > 0.5 {
            c.lastFloatingTopExtra = floatingTopExtra
            nsView.floatingTopExtra = floatingTopExtra
        }
        if abs(c.lastFloatingBottomExtra - floatingBottomExtra) > 0.5 {
            c.lastFloatingBottomExtra = floatingBottomExtra
            nsView.floatingBottomExtra = floatingBottomExtra
        }
        if c.lastLayoutRevision != layoutRevision {
            c.lastLayoutRevision = layoutRevision
            needsSync = true
        }
        if c.lastMetaRevision != appState.extendedMeta.revision {
            c.lastMetaRevision = appState.extendedMeta.revision
            needsSync = true
        }
        if c.lastSortKey != appState.sortKey {
            c.lastSortKey = appState.sortKey
            needsSync = true
        }
        let curCloudStamp = (
            appState.supportsCloudHydration,
            appState.cloudItemResidencyById.count,
            appState.cloudOnlyCount,
            cloudHydration.activeItemIds.count
        )
        if c.lastCloudStamp != curCloudStamp {
            c.lastCloudStamp = curCloudStamp
            needsSync = true
        }
        if c.lastSelection != selection {
            c.lastSelection = selection
            needsSync = true
        }
        if needsSync {
            nsView.syncState()
        }
    }

    static func dismantleNSView(_ nsView: NativeListTableHostView, coordinator: Coordinator) {
        nsView.teardownForRemoval()
        if nsView.appState?.listView === nsView {
            nsView.appState?.listView = nil
        }
    }
}
