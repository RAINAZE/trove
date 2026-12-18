import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Audio Strip Sort Column

private enum AudioStripSortColumn: String {
    case name
    case duration
    case bpm
    case key
    case lufs
    case ucs
}

// MARK: - Interactive 64-Bar Waveform Cell View (CoreGraphics 120Hz, Hover-Audition + I..O Slice + WAV Drag-Out)

private final class AudioStripWaveformView: NSView, NSDraggingSource {
    var itemIdx: UInt32 = 0
    var assetId: String = ""
    var assetTitle: String = ""
    var filePath: String? = nil
    var durationSec: Double = 0
    var peaks: [UInt8] = [] {
        didSet { needsDisplay = true }
    }
    var isCurrentTrack: Bool = false {
        didSet {
            if oldValue != isCurrentTrack { needsDisplay = true }
        }
    }
    var isPlaying: Bool = false {
        didSet {
            if oldValue != isPlaying { needsDisplay = true }
        }
    }
    var progress: Double = 0 {
        didSet {
            if abs(oldValue - progress) > 0.0015 { needsDisplay = true }
        }
    }
    var isHoverAuditioning: Bool = false {
        didSet {
            if oldValue != isHoverAuditioning { needsDisplay = true }
        }
    }
    var hoverAuditionProgress: Double = 0 {
        didSet {
            if abs(oldValue - hoverAuditionProgress) > 0.0015 { needsDisplay = true }
        }
    }
    /// Selected `I..O` slice in normalized `[0, 1]` coordinates.
    var selectionRange: ClosedRange<Double>? = nil {
        didSet {
            if oldValue != selectionRange { needsDisplay = true }
        }
    }

    var onSeekFraction: ((Double) -> Void)?
    var onSelectionChanged: ((ClosedRange<Double>?) -> Void)?
    var onRequestSliceDragProvider: ((Double, Double) -> NSFilePromiseProvider?)?
    var onHoverMoved: ((CGFloat, CGFloat, Bool) -> Void)?
    var onHoverExited: (() -> Void)?

    private var dragStartPoint: NSPoint? = nil
    private var dragStartFrac: Double = 0
    private var isSelectingRange: Bool = false
    private var isDraggingSliceOut: Bool = false
    private var hoverFrac: Double? = nil
    private var trackingAreaRef: NSTrackingArea? = nil

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        hoverFrac = normalizedFraction(forX: pt.x)
        if !isSelectingRange && !isDraggingSliceOut {
            onHoverMoved?(pt.x, bounds.width, event.modifierFlags.contains(.option))
        }
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hoverFrac = nil
        onHoverExited?()
        needsDisplay = true
    }

    private func normalizedFraction(forX x: CGFloat) -> Double {
        let inset: CGFloat = 4
        let usable = max(1, bounds.width - inset * 2)
        return max(0.0, min(1.0, Double((x - inset) / usable)))
    }

    private func dragHandleRect(for range: ClosedRange<Double>) -> NSRect {
        let inset: CGFloat = 4
        let usable = max(1, bounds.width - inset * 2)
        let x1 = inset + CGFloat(range.lowerBound) * usable
        let x2 = inset + CGFloat(range.upperBound) * usable
        let badgeW: CGFloat = min(max(76, x2 - x1), 96)
        let badgeX = min(bounds.width - inset - badgeW, max(inset, (x1 + x2 - badgeW) * 0.5))
        return NSRect(x: badgeX, y: 2, width: badgeW, height: 20)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let frac = normalizedFraction(forX: pt.x)
        dragStartPoint = pt
        dragStartFrac = frac
        isSelectingRange = false
        isDraggingSliceOut = false
        AudioHoverPreviewController.shared.cancelHover(fadeOut: false)

        if let range = selectionRange {
            isDraggingSliceOut = dragHandleRect(for: range).contains(pt)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startPt = dragStartPoint else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let dx = abs(pt.x - startPt.x)
        let dy = abs(pt.y - startPt.y)

        // The badge is the only WAV drag source. A vertical drag over the
        // waveform never becomes an export gesture.
        if isDraggingSliceOut {
            guard dx >= 3 || dy >= 3 else { return }
            if let range = selectionRange, durationSec > 0.05 {
                let inSec = range.lowerBound * durationSec
                let outSec = range.upperBound * durationSec
                if outSec > inSec + 0.02,
                   let provider = onRequestSliceDragProvider?(inSec, outSec)
                {
                    let dragItem = NSDraggingItem(pasteboardWriter: provider)
                    let badge = makeDragPreviewImage(inSec: inSec, outSec: outSec)
                    let frame = NSRect(x: pt.x - badge.size.width * 0.5, y: pt.y - badge.size.height * 0.5, width: badge.size.width, height: badge.size.height)
                    dragItem.setDraggingFrame(frame, contents: badge)
                    beginDraggingSession(with: [dragItem], event: event, source: self)
                    dragStartPoint = nil
                    isDraggingSliceOut = false
                    return
                }
            }
            return
        }

        if dy > 4 && dy > dx && !isSelectingRange {
            dragStartPoint = nil
            return
        }
        if dx >= 4.0 {
            let curFrac = normalizedFraction(forX: pt.x)
            let lo = min(dragStartFrac, curFrac)
            let hi = max(dragStartFrac, curFrac)
            if (hi - lo) * durationSec > 0.02 {
                isSelectingRange = true
                let nextRange = lo...hi
                selectionRange = nextRange
                onSelectionChanged?(nextRange)
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard dragStartPoint != nil else { return }
        defer {
            dragStartPoint = nil
            isSelectingRange = false
            isDraggingSliceOut = false
        }
        let pt = convert(event.locationInWindow, from: nil)
        let frac = normalizedFraction(forX: pt.x)

        if isDraggingSliceOut {
            // Single click on badge without drag seeks to slice start & plays.
            if let range = selectionRange {
                onSeekFraction?(range.lowerBound)
            }
            return
        }

        if isSelectingRange {
            if let range = selectionRange {
                onSeekFraction?(range.lowerBound)
            }
            return
        }

        // Single click without drag: clear stale range if clicking outside, then audition & seek!
        if let range = selectionRange, !range.contains(frac) {
            selectionRange = nil
            onSelectionChanged?(nil)
        }
        onSeekFraction?(frac)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    /// Retina-sharp drag pill using `NSImage(size:flipped:drawingHandler:)` (replaces deprecated 1x `lockFocus`).
    private func makeDragPreviewImage(inSec: Double, outSec: Double) -> NSImage {
        let text = "WAV \(TroveFormat.duration(inSec))–\(TroveFormat.duration(outSec))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let size = NSSize(width: ceil(textSize.width) + 20, height: 24)
        return NSImage(size: size, flipped: false) { rect in
            let pill = NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12)
            NSColor.controlAccentColor.withAlphaComponent(0.92).setFill()
            pill.fill()
            (text as NSString).draw(
                at: NSPoint(x: 10, y: (rect.height - textSize.height) * 0.5),
                withAttributes: attrs
            )
            return true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let inset: CGFloat = 4
        let drawW = max(1, bounds.width - inset * 2)
        let drawH = max(8, bounds.height - 8)
        let midY = bounds.height * 0.5

        // Subtle recessed waveform track backdrop
        let trackRect = NSRect(x: inset, y: 4, width: drawW, height: drawH)
        let trackPath = NSBezierPath(roundedRect: trackRect, xRadius: 6, yRadius: 6)
        (isDark ? NSColor(white: 1.0, alpha: 0.04) : NSColor(white: 0.0, alpha: 0.032)).setFill()
        trackPath.fill()

        // Active I..O slice highlight region
        if let range = selectionRange {
            let x1 = inset + CGFloat(range.lowerBound) * drawW
            let x2 = inset + CGFloat(range.upperBound) * drawW
            let selRect = NSRect(x: x1, y: 4, width: max(2, x2 - x1), height: drawH)
            NSColor.systemOrange.withAlphaComponent(isDark ? 0.24 : 0.18).setFill()
            NSBezierPath(roundedRect: selRect, xRadius: 4, yRadius: 4).fill()

            NSColor.systemOrange.withAlphaComponent(0.85).setFill()
            NSRect(x: x1, y: 4, width: 1.5, height: drawH).fill()
            NSRect(x: max(x1, x2 - 1.5), y: 4, width: 1.5, height: drawH).fill()
        }

        // 64-bar waveform peaks
        let barCount = peaks.isEmpty ? 64 : peaks.count
        let gap: CGFloat = 1.5
        let totalGap = gap * CGFloat(max(0, barCount - 1))
        let barW = max(1.2, (drawW - 8 - totalGap) / CGFloat(max(1, barCount)))
        let startX = inset + 4
        let maxHalfH = (drawH - 6) * 0.5

        let accent = NSColor.controlAccentColor
        let playedColor = isPlaying ? accent : accent.withAlphaComponent(0.78)
        let hoverPlayedColor = NSColor.systemTeal.withAlphaComponent(0.92)
        let unplayedColor = isDark ? NSColor(white: 1.0, alpha: 0.26) : NSColor(white: 0.0, alpha: 0.22)
        let sliceBarColor = NSColor.systemOrange.withAlphaComponent(0.95)
        let placeholderColor = isDark ? NSColor(white: 1.0, alpha: 0.10) : NSColor(white: 0.0, alpha: 0.09)

        for i in 0..<barCount {
            let frac = Double(i) / Double(max(1, barCount - 1))
            let amp: CGFloat = peaks.isEmpty ? 0.14 : max(0.08, CGFloat(peaks[i]) / 255.0)
            let h = max(3.0, amp * maxHalfH * 2.0)
            let x = startX + CGFloat(i) * (barW + gap)
            let rect = NSRect(x: x, y: midY - h * 0.5, width: barW, height: h)
            let barPath = NSBezierPath(roundedRect: rect, xRadius: barW * 0.5, yRadius: barW * 0.5)

            if peaks.isEmpty {
                placeholderColor.setFill()
            } else if let range = selectionRange, range.contains(frac) {
                sliceBarColor.setFill()
            } else if isCurrentTrack && frac <= progress {
                playedColor.setFill()
            } else if isHoverAuditioning && frac <= hoverAuditionProgress {
                hoverPlayedColor.setFill()
            } else {
                unplayedColor.setFill()
            }
            barPath.fill()
        }

        // Hover hairline
        if let hf = hoverFrac {
            let hx = inset + CGFloat(hf) * drawW
            (isDark ? NSColor(white: 1.0, alpha: 0.30) : NSColor(white: 0.0, alpha: 0.24)).setFill()
            NSRect(x: hx - 0.5, y: 4, width: 1, height: drawH).fill()
        }

        // Playhead hairline for current active track or active hover-audition
        if isCurrentTrack {
            let px = inset + CGFloat(max(0, min(1, progress))) * drawW
            (isDark ? NSColor.white : NSColor.controlAccentColor).setFill()
            NSBezierPath(roundedRect: NSRect(x: px - 1, y: 3, width: 2, height: drawH + 2), xRadius: 1, yRadius: 1).fill()
        } else if isHoverAuditioning {
            let px = inset + CGFloat(max(0, min(1, hoverAuditionProgress))) * drawW
            (isDark ? NSColor.white : NSColor.systemTeal).setFill()
            NSBezierPath(roundedRect: NSRect(x: px - 1, y: 3, width: 2, height: drawH + 2), xRadius: 1, yRadius: 1).fill()
        }

        // Interactive I..O drag-export badge
        if let range = selectionRange {
            let badgeRect = dragHandleRect(for: range)
            let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: 7, yRadius: 7)
            NSColor.systemOrange.withAlphaComponent(0.92).setFill()
            badgePath.fill()
            let label = durationSec > 0.05
                ? String(format: TroveL10n.t("audio.strip.drag_slice_badge", fallback: "%.1fs 拖出"), max(0.1, (range.upperBound - range.lowerBound) * durationSec))
                : "I..O WAV"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .bold),
                .foregroundColor: NSColor.white,
            ]
            let sz = (label as NSString).size(withAttributes: attrs)
            (label as NSString).draw(
                at: NSPoint(x: badgeRect.midX - sz.width * 0.5, y: badgeRect.midY - sz.height * 0.5),
                withAttributes: attrs
            )
        }
    }
}

// MARK: - Cell Views

private final class AudioStripPlayCellView: NSTableCellView {
    let playButton = NSButton()
    var onTogglePlay: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        playButton.translatesAutoresizingMaskIntoConstraints = false
        playButton.isBordered = false
        playButton.bezelStyle = .regularSquare
        playButton.target = self
        playButton.action = #selector(handleClick)
        playButton.wantsLayer = true
        playButton.layer?.cornerRadius = 14
        addSubview(playButton)
        NSLayoutConstraint.activate([
            playButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            playButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            playButton.widthAnchor.constraint(equalToConstant: 28),
            playButton.heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleClick() {
        onTogglePlay?()
    }

    func configure(isCurrent: Bool, isPlaying: Bool) {
        let isPlayingThisRow = isCurrent && isPlaying
        let sym = isPlayingThisRow ? "pause.fill" : "play.fill"
        let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        playButton.image = NSImage(
            systemSymbolName: sym,
            accessibilityDescription: isPlayingThisRow ? "Pause" : "Play"
        )?.withSymbolConfiguration(cfg)
        playButton.setAccessibilityLabel(
            isPlayingThisRow
                ? TroveL10n.t("audio.dock.pause", fallback: "暂停")
                : TroveL10n.t("audio.dock.play", fallback: "播放")
        )
        playButton.contentTintColor = isCurrent ? .white : .secondaryLabelColor
        playButton.layer?.backgroundColor = isCurrent
            ? NSColor.controlAccentColor.cgColor
            : NSColor.quaternaryLabelColor.withAlphaComponent(0.18).cgColor
    }
}

private final class AudioStripNameCellView: NSTableCellView {
    let titleField = NSTextField(labelWithString: "")
    let subtitleField = NSTextField(labelWithString: "")
    var representedItemId: String = ""

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .none

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.focusRingType = .none
        titleField.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1

        subtitleField.translatesAutoresizingMaskIntoConstraints = false
        subtitleField.focusRingType = .none
        subtitleField.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        subtitleField.textColor = .secondaryLabelColor
        subtitleField.lineBreakMode = .byTruncatingTail
        subtitleField.maximumNumberOfLines = 1

        addSubview(titleField)
        addSubview(subtitleField)

        NSLayoutConstraint.activate([
            titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            titleField.topAnchor.constraint(equalTo: topAnchor, constant: 10),

            subtitleField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            subtitleField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            subtitleField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 2),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(title: String, subtitle: String, isActive: Bool) {
        titleField.stringValue = title
        titleField.textColor = isActive ? .controlAccentColor : .labelColor
        subtitleField.stringValue = subtitle
    }
}

private final class AudioStripWaveformCellView: NSTableCellView {
    let waveformView = AudioStripWaveformView(frame: .zero)
    var representedItemId: String = ""

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .none
        waveformView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(waveformView)
        NSLayoutConstraint.activate([
            waveformView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            waveformView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            waveformView.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            waveformView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private final class AudioStripRowView: NSTableRowView {
    var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered { needsDisplay = true }
        }
    }
    var isAlternateRow: Bool = false {
        didSet {
            if oldValue != isAlternateRow { needsDisplay = true }
        }
    }
    var isAuditioningRow: Bool = false {
        didSet {
            if oldValue != isAuditioningRow { needsDisplay = true }
        }
    }

    override var focusRingType: NSFocusRingType {
        get { .none }
        set {}
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private var pillRect: NSRect { bounds.insetBy(dx: 8, dy: 1.5) }

    override func drawBackground(in dirtyRect: NSRect) {
        guard !isSelected else { return }
        let isDark = isDarkAppearance
        let rect = pillRect
        guard rect.width > 4, rect.height > 4 else { return }
        let path = NSBezierPath(roundedRect: rect, xRadius: TroveGlassTokens.controlRadius, yRadius: TroveGlassTokens.controlRadius)
        if isAuditioningRow {
            NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.14 : 0.08).setFill()
            path.fill()
        } else if isHovered {
            (isDark ? NSColor(white: 1.0, alpha: 0.06) : NSColor(white: 0.0, alpha: 0.04)).setFill()
            path.fill()
        } else if isAlternateRow {
            (isDark ? NSColor(white: 1.0, alpha: 0.02) : NSColor(white: 0.0, alpha: 0.015)).setFill()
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
        let fill: NSColor = active
            ? NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.22 : 0.13)
            : (isDark ? NSColor(white: 1.0, alpha: 0.08) : NSColor(white: 0.0, alpha: 0.06))
        fill.setFill()
        path.fill()
    }
}

private final class AudioStripTableView: AssetDragTableView {
    weak var coordinator: AudioWaveformStripHostView?
    private var hoverTrackingArea: NSTrackingArea?
    private(set) var hoveredRow: Int = -1

    override var focusRingType: NSFocusRingType {
        get { .none }
        set {}
    }
    override var focusRingMaskBounds: NSRect { .zero }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea { removeTrackingArea(existing) }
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
        updateHoveredRow(row(at: pt))
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        clearHoveredRow()
        AudioHoverPreviewController.shared.cancelHover(fadeOut: true)
        super.mouseExited(with: event)
    }

    func clearHoveredRow() { updateHoveredRow(-1) }

    private func updateHoveredRow(_ nextRow: Int) {
        guard nextRow != hoveredRow else { return }
        let prev = hoveredRow
        hoveredRow = nextRow
        if prev >= 0, prev < numberOfRows, let v = rowView(atRow: prev, makeIfNecessary: false) as? AudioStripRowView {
            v.isHovered = false
        }
        if nextRow >= 0, nextRow < numberOfRows, let v = rowView(atRow: nextRow, makeIfNecessary: false) as? AudioStripRowView {
            v.isHovered = true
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
}

// MARK: - Virtualized 56pt AppKit Audio Waveform Strip Host View

@MainActor
final class AudioWaveformStripHostView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private static let fixedRowHeight: CGFloat = 56.0
    private static let maxBriefCacheEntries = 512
    private static let maxMetaCacheEntries = 512
    private static let maxPeaksCacheEntries = 256
    private static let maxLocalAudioSortRows = 20_000
    private static let maxLufsSortScanRows = 4_000

    weak var appState: AppState?
    private let scrollView = NSScrollView()
    private let tableView = AudioStripTableView()

    private var briefCache: [UInt32: ItemBrief] = [:]
    private var slabMetaCache: [UInt32: WallCardMeta] = [:]
    private var lufsCache: [UInt32: Double] = [:]
    private var lufsAttempted: Set<UInt32> = []
    private var lufsInFlight: Set<UInt32> = []
    private var peaksCache: [String: [UInt8]] = [:]
    private var peaksOrder: [String] = []
    private var failedPeaksIds: Set<String> = []
    private var inFlightPeaks: Set<String> = []
    private var rowSelectionRanges: [String: ClosedRange<Double>] = [:]
    private var pendingSeekForAsset: (assetId: String, frac: Double)? = nil

    private var stemTracksCache: [UInt32: [AudioStemTrack]] = [:]
    private var stemTracksInFlight: Set<UInt32> = []
    private var auditionStemTask: Task<Void, Never>? = nil

    private var customRowIndexByItemIdx: [UInt32: Int] = [:]
    private var customRowOrder: [UInt32]? = nil {
        didSet {
            if let custom = customRowOrder {
                var map: [UInt32: Int] = [:]
                map.reserveCapacity(custom.count)
                for (row, idx) in custom.enumerated() {
                    map[idx] = row
                }
                customRowIndexByItemIdx = map
            } else {
                customRowIndexByItemIdx.removeAll(keepingCapacity: false)
            }
        }
    }
    private var activeCustomSort: (col: AudioStripSortColumn, asc: Bool)? = nil
    private var sortTask: Task<Void, Never>? = nil
    private var lastAppSortKey: String = ""

    private var lastQueryPtr: OpaquePointer? = nil
    private var lastRev: UInt64 = UInt64.max
    private var isSyncingSelection = false
    private var lastActiveAssetId: String? = nil
    private var lastHoverAuditionAssetId: String? = nil
    private var cancellables: Set<AnyCancellable> = []
    private var scrollObserver: NSObjectProtocol? = nil
    private var resignKeyObserver: NSObjectProtocol? = nil
    private var resignActiveObserver: NSObjectProtocol? = nil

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

    private struct ColumnSpec {
        let id: String
        let title: String
        let width: CGFloat
        let minW: CGFloat
        let maxW: CGFloat
        let sortKey: String?
    }

    private static var columnSpecs: [ColumnSpec] {
        [
            ColumnSpec(id: "play", title: "", width: 38, minW: 36, maxW: 42, sortKey: nil),
            ColumnSpec(id: "name", title: TroveL10n.t("audio.strip.col.name", fallback: "名称"), width: 220, minW: 150, maxW: 520, sortKey: "name"),
            ColumnSpec(id: "waveform", title: ClipText.t("column"), width: 320, minW: 180, maxW: 960, sortKey: nil),
            ColumnSpec(id: "duration", title: TroveL10n.t("audio.strip.col.duration", fallback: "时长"), width: 66, minW: 54, maxW: 96, sortKey: "duration"),
            ColumnSpec(id: "bpm", title: "BPM", width: 62, minW: 50, maxW: 92, sortKey: "bpm"),
            ColumnSpec(id: "key", title: TroveL10n.t("audio.strip.col.key", fallback: "调性"), width: 60, minW: 48, maxW: 90, sortKey: "key"),
            ColumnSpec(id: "lufs", title: "LUFS", width: 68, minW: 56, maxW: 96, sortKey: "lufs"),
            ColumnSpec(id: "ucs", title: TroveL10n.t("audio.strip.col.ucs", fallback: "UCS 分类"), width: 120, minW: 76, maxW: 220, sortKey: "ucs"),
        ]
    }

    private func applyScrollInsets(previousEffectiveTop: CGFloat) {
        let effectiveTop = topContentInset + floatingTopExtra
        let effectiveBottom = 86.0 + floatingBottomExtra
        let curY = scrollView.contentView.bounds.origin.y
        let wasAtTop = curY <= -previousEffectiveTop + 8.0
        scrollView.contentInsets = NSEdgeInsets(top: effectiveTop, left: 0, bottom: effectiveBottom, right: 0)
        scrollView.scrollerInsets = NSEdgeInsets(top: effectiveTop, left: 0, bottom: max(16.0, floatingBottomExtra * 0.25), right: 0)
        if wasAtTop {
            scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: -effectiveTop))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    init(appState: AppState) {
        self.appState = appState
        self.lastAppSortKey = "\(appState.sortField.rawValue):\(appState.sortDirection.rawValue)"
        super.init(frame: .zero)
        focusRingType = .none

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.focusRingType = .none
        scrollView.contentView.focusRingType = .none
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: topContentInset + floatingTopExtra, left: 0, bottom: 86 + floatingBottomExtra, right: 0)
        scrollView.scrollerInsets = NSEdgeInsets(top: topContentInset + floatingTopExtra, left: 0, bottom: 16, right: 0)

        tableView.coordinator = self
        tableView.style = .inset
        tableView.backgroundColor = .clear
        tableView.focusRingType = .none
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.gridStyleMask = []
        tableView.intercellSpacing = NSSize(width: 6, height: 2)
        tableView.rowHeight = Self.fixedRowHeight
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(tableDoubleClicked(_:))
        tableView.setDraggingSourceOperationMask(.copy, forLocal: false)
        tableView.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        tableView.setAccessibilityLabel(TroveL10n.t("lens.audio_strip", fallback: "声波条带"))

        for spec in Self.columnSpecs {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(spec.id))
            col.title = spec.title
            col.width = spec.width
            col.minWidth = spec.minW
            col.maxWidth = spec.maxW
            if let sk = spec.sortKey {
                col.sortDescriptorPrototype = NSSortDescriptor(key: sk, ascending: sk == "name" || sk == "ucs" || sk == "key")
            }
            tableView.addTableColumn(col)
        }

        scrollView.documentView = tableView
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        subscribeAmbientEngine()
        installLifecycleObservers()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            AudioHoverPreviewController.shared.cancelHover(fadeOut: true)
        }
    }

    func teardownForRemoval() {
        AudioHoverPreviewController.shared.cancelHover(fadeOut: false)
        sortTask?.cancel()
        sortTask = nil
        auditionStemTask?.cancel()
        auditionStemTask = nil
        customRowOrder = nil
        cancellables.removeAll()
        if let obs = scrollObserver { NotificationCenter.default.removeObserver(obs); scrollObserver = nil }
        if let obs = resignKeyObserver { NotificationCenter.default.removeObserver(obs); resignKeyObserver = nil }
        if let obs = resignActiveObserver { NotificationCenter.default.removeObserver(obs); resignActiveObserver = nil }
        briefCache.removeAll(keepingCapacity: false)
        slabMetaCache.removeAll(keepingCapacity: false)
        lufsCache.removeAll(keepingCapacity: false)
        lufsAttempted.removeAll(keepingCapacity: false)
        lufsInFlight.removeAll(keepingCapacity: false)
        stemTracksCache.removeAll(keepingCapacity: false)
        stemTracksInFlight.removeAll(keepingCapacity: false)
        peaksCache.removeAll(keepingCapacity: false)
        peaksOrder.removeAll(keepingCapacity: false)
        failedPeaksIds.removeAll(keepingCapacity: false)
        inFlightPeaks.removeAll(keepingCapacity: false)
    }

    private func installLifecycleObservers() {
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { _ in
            Task { @MainActor in
                AudioHoverPreviewController.shared.cancelHover(fadeOut: true)
            }
        }
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor [weak self] in
                guard let self, let win = self.window, (note.object as? NSWindow) === win else { return }
                AudioHoverPreviewController.shared.cancelHover(fadeOut: true)
            }
        }
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                AudioHoverPreviewController.shared.cancelHover(fadeOut: true)
            }
        }
    }

    // MARK: - Ambient Engine & Hover-Preview O(1) Visible-Row Playback Sync

    private func subscribeAmbientEngine() {
        let engine = AmbientAudioEngine.shared
        engine.$currentAssetId
            .receive(on: RunLoop.main)
            .sink { [weak self] nextId in
                guard let self else { return }
                let prev = self.lastActiveAssetId
                self.lastActiveAssetId = nextId
                if self.pendingSeekForAsset?.assetId != nextId {
                    self.pendingSeekForAsset = nil
                }
                self.refreshVisibleRows(matchingAssetIds: Set([prev, nextId].compactMap { $0 }))
            }
            .store(in: &cancellables)

        engine.$isPlaying
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, let activeId = AmbientAudioEngine.shared.currentAssetId else { return }
                self.refreshVisibleRows(matchingAssetIds: [activeId])
            }
            .store(in: &cancellables)

        engine.$duration
            .receive(on: RunLoop.main)
            .sink { [weak self] dur in
                guard let self, dur > 0.05,
                      let pending = self.pendingSeekForAsset,
                      AmbientAudioEngine.shared.currentAssetId == pending.assetId
                else { return }
                self.pendingSeekForAsset = nil
                AmbientAudioEngine.shared.seek(to: pending.frac * dur)
            }
            .store(in: &cancellables)

        engine.$currentTime
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, let activeId = AmbientAudioEngine.shared.currentAssetId else { return }
                self.updateActiveWaveformProgress(assetId: activeId)
            }
            .store(in: &cancellables)

        // Observe $inPoint / $outPoint directly so clearing or editing I..O in AmbientAudioDockView
        // immediately updates or clears selectionRange on the Audio Strip even while paused.
        Publishers.Merge(engine.$inPoint, engine.$outPoint)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, let activeId = AmbientAudioEngine.shared.currentAssetId else { return }
                self.syncActiveRegionFromEngine(assetId: activeId)
            }
            .store(in: &cancellables)

        // Live sync for wall/strip hover-audition playhead on hovered waveform cells.
        AudioHoverPreviewController.shared.$visualState
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self else { return }
                let prev = self.lastHoverAuditionAssetId
                let next = (state?.isPlaying == true) ? state?.itemId : nil
                self.lastHoverAuditionAssetId = next
                self.updateHoverAuditionVisibleRows(prevId: prev, state: state)
            }
            .store(in: &cancellables)
    }

    private func updateHoverAuditionVisibleRows(
        prevId: String?,
        state: AudioHoverPreviewController.HoverVisualState?
    ) {
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.length > 0 else { return }
        let waveCol = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("waveform"))
        guard waveCol >= 0 else { return }
        let targets = Set([prevId, state?.itemId].compactMap { $0 })
        guard !targets.isEmpty else { return }

        for r in visible.location..<(visible.location + visible.length) {
            guard let wc = tableView.view(atColumn: waveCol, row: r, makeIfNecessary: false) as? AudioStripWaveformCellView,
                  targets.contains(wc.representedItemId)
            else { continue }
            if let s = state, s.isPlaying, s.itemId == wc.representedItemId {
                wc.waveformView.isHoverAuditioning = true
                wc.waveformView.hoverAuditionProgress = Double(s.progress)
            } else {
                wc.waveformView.isHoverAuditioning = false
                wc.waveformView.hoverAuditionProgress = 0
            }
        }
    }

    private func refreshVisibleRows(matchingAssetIds targets: Set<String>) {
        guard !targets.isEmpty else { return }
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.length > 0 else { return }
        let engine = AmbientAudioEngine.shared
        let playCol = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("play"))
        let nameCol = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("name"))
        let waveCol = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("waveform"))

        for r in visible.location..<(visible.location + visible.length) {
            guard let info = brief(forRow: r), targets.contains(info.brief.id) else { continue }
            let isCur = engine.currentAssetId == info.brief.id
            if let rv = tableView.rowView(atRow: r, makeIfNecessary: false) as? AudioStripRowView {
                rv.isAuditioningRow = isCur
            }
            if playCol >= 0, let pc = tableView.view(atColumn: playCol, row: r, makeIfNecessary: false) as? AudioStripPlayCellView {
                pc.configure(isCurrent: isCur, isPlaying: engine.isPlaying)
            }
            if nameCol >= 0, let nc = tableView.view(atColumn: nameCol, row: r, makeIfNecessary: false) as? AudioStripNameCellView {
                nc.titleField.textColor = isCur ? .controlAccentColor : .labelColor
            }
            if waveCol >= 0, let wc = tableView.view(atColumn: waveCol, row: r, makeIfNecessary: false) as? AudioStripWaveformCellView {
                wc.waveformView.isCurrentTrack = isCur
                wc.waveformView.isPlaying = isCur && engine.isPlaying
                let dur = max(engine.duration, info.brief.duration ?? 0)
                wc.waveformView.progress = (isCur && dur > 0) ? (engine.currentTime / dur) : 0
            }
        }
    }

    private func syncActiveRegionFromEngine(assetId: String) {
        let engine = AmbientAudioEngine.shared
        let visible = tableView.rows(in: tableView.visibleRect)
        let waveCol = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("waveform"))

        if engine.inPoint == nil && engine.outPoint == nil {
            rowSelectionRanges.removeValue(forKey: assetId)
            guard visible.length > 0, waveCol >= 0 else { return }
            for r in visible.location..<(visible.location + visible.length) {
                if let wc = tableView.view(atColumn: waveCol, row: r, makeIfNecessary: false) as? AudioStripWaveformCellView,
                   wc.representedItemId == assetId
                {
                    wc.waveformView.selectionRange = nil
                    break
                }
            }
            return
        }

        var cellForAsset: AudioStripWaveformCellView? = nil
        if visible.length > 0, waveCol >= 0 {
            for r in visible.location..<(visible.location + visible.length) {
                if let wc = tableView.view(atColumn: waveCol, row: r, makeIfNecessary: false) as? AudioStripWaveformCellView,
                   wc.representedItemId == assetId
                {
                    cellForAsset = wc
                    break
                }
            }
        }
        let dur = max(engine.duration, cellForAsset?.waveformView.durationSec ?? 0)
        if let inPt = engine.effectiveRegionStart(),
           let outPt = engine.effectiveRegionEnd(),
           dur > 0.05,
           outPt > inPt
        {
            let lo = max(0, min(1, inPt / dur))
            let hi = max(0, min(1, outPt / dur))
            if hi > lo {
                let range = lo...hi
                rowSelectionRanges[assetId] = range
                cellForAsset?.waveformView.selectionRange = range
            }
        }
    }

    private func updateActiveWaveformProgress(assetId: String) {
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.length > 0 else { return }
        let waveCol = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("waveform"))
        guard waveCol >= 0 else { return }
        let engine = AmbientAudioEngine.shared
        for r in visible.location..<(visible.location + visible.length) {
            guard let wc = tableView.view(atColumn: waveCol, row: r, makeIfNecessary: false) as? AudioStripWaveformCellView,
                  wc.representedItemId == assetId
            else { continue }
            let dur = max(engine.duration, wc.waveformView.durationSec)
            wc.waveformView.isCurrentTrack = true
            wc.waveformView.isPlaying = engine.isPlaying
            wc.waveformView.progress = dur > 0 ? (engine.currentTime / dur) : 0
            if engine.inPoint == nil && engine.outPoint == nil {
                if rowSelectionRanges[assetId] != nil || wc.waveformView.selectionRange != nil {
                    rowSelectionRanges.removeValue(forKey: assetId)
                    wc.waveformView.selectionRange = nil
                }
            } else if let inPt = engine.effectiveRegionStart(), let outPt = engine.effectiveRegionEnd(), dur > 0, outPt > inPt {
                let lo = max(0, min(1, inPt / dur))
                let hi = max(0, min(1, outPt / dur))
                if hi > lo {
                    let range = lo...hi
                    rowSelectionRanges[assetId] = range
                    wc.waveformView.selectionRange = range
                }
            }
            break
        }
    }

    // MARK: - State Sync & Caching

    func syncState() {
        guard let st = appState else { return }
        let curQ = st.queryHandle?.ptr
        let curRev = st.libHandle?.rev ?? 0
        let curSortKey = "\(st.sortField.rawValue):\(st.sortDirection.rawValue)"
        let toolbarSortChanged = (curSortKey != lastAppSortKey)
        if toolbarSortChanged {
            lastAppSortKey = curSortKey
            if activeCustomSort != nil || customRowOrder != nil {
                sortTask?.cancel()
                sortTask = nil
                activeCustomSort = nil
                customRowOrder = nil
                if !tableView.sortDescriptors.isEmpty {
                    tableView.sortDescriptors = []
                }
            }
        }
        if curRev != lastRev {
            lastRev = curRev
            AudioHoverPreviewController.shared.cancelHover(fadeOut: false)
            auditionStemTask?.cancel()
            auditionStemTask = nil
            briefCache.removeAll(keepingCapacity: true)
            slabMetaCache.removeAll(keepingCapacity: true)
            lufsCache.removeAll(keepingCapacity: true)
            lufsAttempted.removeAll(keepingCapacity: true)
            lufsInFlight.removeAll(keepingCapacity: true)
            stemTracksCache.removeAll(keepingCapacity: true)
            stemTracksInFlight.removeAll(keepingCapacity: true)
            failedPeaksIds.removeAll(keepingCapacity: true)
            customRowOrder = nil
            tableView.clearHoveredRow()
            tableView.reloadData()
            if !toolbarSortChanged, let activeSort = activeCustomSort {
                applyLocalAudioSort(column: activeSort.col, ascending: activeSort.asc)
            }
        } else if curQ != lastQueryPtr || toolbarSortChanged {
            lastQueryPtr = curQ
            AudioHoverPreviewController.shared.cancelHover(fadeOut: true)
            customRowOrder = nil
            tableView.clearHoveredRow()
            tableView.reloadData()
            if !toolbarSortChanged, let activeSort = activeCustomSort {
                applyLocalAudioSort(column: activeSort.col, ascending: activeSort.asc)
            }
        }
        lastQueryPtr = curQ
        syncSelectionFromAppState()
    }

    private func itemIdx(forRow row: Int) -> UInt32? {
        if let custom = customRowOrder {
            guard row >= 0 && row < custom.count else { return nil }
            return custom[row]
        }
        return appState?.queryHandle?.itemIdx(at: row)
    }

    private func rowIndex(forItemIdx itemIdx: UInt32) -> Int? {
        if customRowOrder != nil {
            return customRowIndexByItemIdx[itemIdx]
        }
        return appState?.queryHandle?.pos(for: itemIdx)
    }

    private func syncSelectionFromAppState() {
        guard let st = appState else { return }
        var targetSet = IndexSet()
        for idx in st.selectedItemIndices {
            if let row = rowIndex(forItemIdx: idx) {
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
              let lib = st.libHandle,
              let idx = itemIdx(forRow: row)
        else { return nil }

        if let cached = briefCache[idx] {
            return (idx, cached)
        }
        if let loaded = lib.itemBrief(itemIdx: idx) {
            if briefCache.count >= Self.maxBriefCacheEntries {
                briefCache.removeAll(keepingCapacity: true)
            }
            briefCache[idx] = loaded
            return (idx, loaded)
        }
        return nil
    }

    private func audioMeta(forItemIdx idx: UInt32) -> WallCardMeta? {
        if let cached = slabMetaCache[idx] {
            return cached
        }
        guard let lib = appState?.libHandle else { return nil }
        // Prefetch a small viewport batch around idx so scrolling keeps 1 slab call per batch.
        var batchIndices: [UInt32] = [idx]
        if let row = rowIndex(forItemIdx: idx) {
            let total = numberOfRows(in: tableView)
            let upper = min(total, row + 24)
            for r in (row + 1)..<upper {
                if let nIdx = itemIdx(forRow: r), slabMetaCache[nIdx] == nil {
                    batchIndices.append(nIdx)
                }
            }
        }
        let fetched = lib.itemsCardMetaSlab(
            itemIndices: batchIndices,
            fieldsMask: CardMetaSlabMask.audioSummary | CardMetaSlabMask.compound
        )
        if slabMetaCache.count + fetched.count > Self.maxMetaCacheEntries {
            slabMetaCache.removeAll(keepingCapacity: true)
        }
        for (i, meta) in fetched.enumerated() where i < batchIndices.count {
            if let meta {
                slabMetaCache[batchIndices[i]] = meta
            }
        }
        return slabMetaCache[idx]
    }

    /// Non-blocking LUFS reader: returns cached value immediately and hydrates missing rows off-main
    /// so 120Hz scrolling never executes synchronous `itemDetailDict` JSON parsing on `@MainActor`.
    private func cachedLufsOrScheduleLoad(forItemIdx idx: UInt32) -> Double? {
        if let cached = lufsCache[idx] {
            return cached
        }
        if lufsAttempted.contains(idx) || lufsInFlight.contains(idx) {
            return nil
        }
        guard let lib = appState?.libHandle else { return nil }
        let targetRev = lib.rev
        lufsInFlight.insert(idx)

        Task.detached(priority: .utility) { [weak self] in
            let lufs: Double? = {
                guard let detail = lib.itemDetailDict(itemIdx: idx),
                      let dm = TroveLibraryHandle.parseDomainMeta(from: detail)
                else { return nil }
                return dm.audioLufs
            }()
            await MainActor.run { [weak self] in
                guard let self, self.appState?.libHandle?.rev == targetRev else { return }
                self.lufsInFlight.remove(idx)
                self.lufsAttempted.insert(idx)
                if let lufs {
                    if self.lufsCache.count >= Self.maxMetaCacheEntries {
                        self.lufsCache.removeAll(keepingCapacity: true)
                        self.lufsAttempted.removeAll(keepingCapacity: true)
                    }
                    self.lufsCache[idx] = lufs
                    if let row = self.rowIndex(forItemIdx: idx) {
                        let lufsCol = self.tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("lufs"))
                        if lufsCol >= 0 {
                            self.tableView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: lufsCol))
                        }
                    }
                }
            }
        }
        return nil
    }

    // MARK: - Audition & Stem Hydration

    private func mightHaveStems(forItemIdx idx: UInt32, item: ItemBrief) -> Bool {
        if item.resolvedCompoundKind == .audioStems { return true }
        if let meta = slabMetaCache[idx] {
            if meta.compoundKind == .audioStems { return true }
            if let mc = meta.memberCount, mc >= 2 { return true }
        }
        if let mc = item.memberCount, mc >= 2 { return true }
        return false
    }

    private nonisolated static func loadStemTracksOffMain(
        lib: TroveLibraryHandle,
        itemIdx idx: UInt32,
        primaryPath: String
    ) -> [AudioStemTrack] {
        guard let detail = lib.itemDetailDict(itemIdx: idx) else { return [] }
        let compoundKind = TroveLibraryHandle.parseCompoundKind(from: detail)
        let members = TroveLibraryHandle.parseMembers(from: detail)
        guard compoundKind == .audioStems || members.contains(where: { $0.role.lowercased().contains("stem") }) else {
            return []
        }
        var out: [AudioStemTrack] = []
        var seenPaths = Set<String>()
        for m in members {
            guard let p = m.resolvedPath, !p.isEmpty, seenPaths.insert(p).inserted else { continue }
            let label = m.subLabel.isEmpty ? m.displayFileName : m.subLabel
            let available = !ICloudPlatformService.isDataless(path: p) && FileManager.default.fileExists(atPath: p)
            out.append(AudioStemTrack(id: m.id, label: label, path: p, isMuted: false, isSolo: false, isAvailable: available))
        }
        if !out.isEmpty && seenPaths.insert(primaryPath).inserted {
            let mainLabel = URL(fileURLWithPath: primaryPath).deletingPathExtension().lastPathComponent
            let available = !ICloudPlatformService.isDataless(path: primaryPath) && FileManager.default.fileExists(atPath: primaryPath)
            out.insert(AudioStemTrack(id: "primary_\(idx)", label: mainLabel, path: primaryPath, isMuted: false, isSolo: false, isAvailable: available), at: 0)
        }
        return out.count >= 2 ? out : []
    }

    private func cachedStemTracksOrScheduleLoad(forItemIdx idx: UInt32, item: ItemBrief, primaryPath: String) -> [AudioStemTrack] {
        if let cached = stemTracksCache[idx] {
            return cached
        }
        guard mightHaveStems(forItemIdx: idx, item: item) else {
            return []
        }
        prefetchStemTracksIfNeeded(forItemIdx: idx, item: item, primaryPath: primaryPath)
        return []
    }

    private func prefetchStemTracksIfNeeded(forItemIdx idx: UInt32, item: ItemBrief, primaryPath: String) {
        guard stemTracksCache[idx] == nil,
              !stemTracksInFlight.contains(idx),
              mightHaveStems(forItemIdx: idx, item: item),
              let lib = appState?.libHandle
        else { return }
        let targetRev = lib.rev
        stemTracksInFlight.insert(idx)
        Task.detached(priority: .utility) { [weak self] in
            let resolved = Self.loadStemTracksOffMain(lib: lib, itemIdx: idx, primaryPath: primaryPath)
            await MainActor.run { [weak self] in
                guard let self, self.appState?.libHandle?.rev == targetRev else { return }
                self.stemTracksInFlight.remove(idx)
                if self.stemTracksCache.count >= Self.maxMetaCacheEntries {
                    self.stemTracksCache.removeAll(keepingCapacity: true)
                }
                self.stemTracksCache[idx] = resolved
            }
        }
    }

    private func startAuditionPlayback(
        item: ItemBrief,
        path: String,
        stems: [AudioStemTrack],
        seekFraction: Double?,
        hoverHandoffSec: Double?
    ) {
        let engine = AmbientAudioEngine.shared
        let knownDur = item.duration ?? 0
        let startSec: Double?
        if let frac = seekFraction {
            if knownDur > 0.05 {
                startSec = frac * knownDur
                pendingSeekForAsset = nil
            } else {
                startSec = nil
                pendingSeekForAsset = (item.id, frac)
            }
        } else {
            startSec = hoverHandoffSec
            pendingSeekForAsset = nil
        }

        engine.play(
            assetId: item.id,
            title: item.name,
            path: path,
            stems: stems,
            startAt: startSec,
            autoPlay: true,
            durationHint: knownDur
        )
        let effDur = max(engine.duration, knownDur)
        if let range = rowSelectionRanges[item.id], effDur > 0 {
            engine.inPoint = range.lowerBound * effDur
            engine.outPoint = range.upperBound * effDur
        }
    }

    private func auditionRow(_ row: Int, seekFraction: Double?, toggleIfSame: Bool = false) {
        guard let st = appState,
              let lib = st.libHandle,
              let info = brief(forRow: row),
              let path = lib.originalPath(itemIdx: info.idx),
              !path.isEmpty
        else { return }
        if ICloudPlatformService.isDataless(path: path) {
            st.showToast(
                TroveL10n.t("icloud.dataless.stub_notice", fallback: "此音频文件目前仅存储在 iCloud 云端，请先下载原文件后再试听"),
                severity: .info
            )
            return
        }
        auditionStemTask?.cancel()
        auditionStemTask = nil

        let engine = AmbientAudioEngine.shared
        let item = info.brief

        // Seamless playhead handoff if the user was hover-auditioning this exact track.
        let hoverHandoffSec = AudioHoverPreviewController.shared.handoffCurrentPosition(for: item.id)

        if engine.currentAssetId == item.id {
            if let frac = seekFraction {
                let dur = max(engine.duration, item.duration ?? 0)
                if dur > 0 {
                    engine.seek(to: frac * dur)
                } else {
                    pendingSeekForAsset = (item.id, frac)
                }
                if !engine.isPlaying { engine.togglePlayPause() }
            } else if toggleIfSame {
                engine.togglePlayPause()
            } else if !engine.isPlaying {
                engine.togglePlayPause()
            }
            return
        }

        // Fast path: non-stem assets or cached stems play immediately with zero FFI / disk I/O on MainActor.
        if let cachedStems = stemTracksCache[info.idx] {
            startAuditionPlayback(item: item, path: path, stems: cachedStems, seekFraction: seekFraction, hoverHandoffSec: hoverHandoffSec)
            return
        }
        if !mightHaveStems(forItemIdx: info.idx, item: item) {
            startAuditionPlayback(item: item, path: path, stems: [], seekFraction: seekFraction, hoverHandoffSec: hoverHandoffSec)
            return
        }

        // Multi-stem compound asset: resolve stems asynchronously off-main before starting stem mixer playback.
        let targetRev = lib.rev
        let itemIdx = info.idx
        auditionStemTask = Task.detached(priority: .userInitiated) { [weak self] in
            let stems = Self.loadStemTracksOffMain(lib: lib, itemIdx: itemIdx, primaryPath: path)
            await MainActor.run { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      self.appState?.libHandle?.rev == targetRev
                else { return }
                if self.stemTracksCache.count >= Self.maxMetaCacheEntries {
                    self.stemTracksCache.removeAll(keepingCapacity: true)
                }
                self.stemTracksCache[itemIdx] = stems
                self.startAuditionPlayback(
                    item: item,
                    path: path,
                    stems: stems,
                    seekFraction: seekFraction,
                    hoverHandoffSec: hoverHandoffSec
                )
            }
        }
    }

    private func requestWaveformPeaks(
        itemId: String,
        filePath: String,
        cachedSlabPeaks: [UInt8]?,
        isWritable: Bool,
        for cell: AudioStripWaveformCellView
    ) {
        if let mem = peaksCache[itemId], !mem.isEmpty {
            cell.waveformView.peaks = mem
            return
        }
        if failedPeaksIds.contains(itemId) {
            cell.waveformView.peaks = []
            return
        }
        if let cachedSlabPeaks, !cachedSlabPeaks.isEmpty {
            let norm = Self.resamplePeaks(cachedSlabPeaks, toCount: 64)
            storePeaks(norm, for: itemId)
            AudioWaveformStore.shared.seedMemoryPeaks(for: itemId, u8Peaks: norm)
            cell.waveformView.peaks = norm
            return
        }
        cell.waveformView.peaks = []
        guard !ICloudPlatformService.isDataless(path: filePath) else { return }
        guard inFlightPeaks.insert(itemId).inserted else { return }

        Task { [weak self, weak cell] in
            let loaded = await AudioWaveformStore.shared.loadPeaks(
                assetId: itemId,
                filePath: filePath,
                barCount: 64,
                cachedPeaks: cachedSlabPeaks,
                isWritable: isWritable
            )
            await MainActor.run {
                guard let self else { return }
                self.inFlightPeaks.remove(itemId)
                let norm = loaded.isEmpty ? [] : Self.resamplePeaks(loaded, toCount: 64)
                if !norm.isEmpty {
                    self.storePeaks(norm, for: itemId)
                } else {
                    if self.failedPeaksIds.count >= 512 {
                        self.failedPeaksIds.removeAll(keepingCapacity: true)
                    }
                    self.failedPeaksIds.insert(itemId)
                }
                if let cell, cell.representedItemId == itemId {
                    cell.waveformView.peaks = norm
                } else {
                    self.refreshVisibleRows(matchingAssetIds: [itemId])
                }
            }
        }
    }

    /// Bounded LRU eviction (evicts oldest 25% instead of cliff-evicting all 256 entries).
    private func storePeaks(_ peaks: [UInt8], for itemId: String) {
        if peaksCache[itemId] == nil {
            peaksOrder.append(itemId)
        }
        peaksCache[itemId] = peaks
        if peaksOrder.count > Self.maxPeaksCacheEntries {
            let dropCount = max(1, Self.maxPeaksCacheEntries / 4)
            for _ in 0..<min(dropCount, peaksOrder.count) {
                let victim = peaksOrder.removeFirst()
                peaksCache.removeValue(forKey: victim)
            }
        }
    }

    private static func resamplePeaks(_ raw: [UInt8], toCount target: Int) -> [UInt8] {
        guard !raw.isEmpty, target > 0 else { return [] }
        if raw.count == target { return raw }
        var out = [UInt8](repeating: 0, count: target)
        let scale = Double(raw.count) / Double(target)
        for i in 0..<target {
            let start = Int(Double(i) * scale)
            let end = max(start + 1, min(raw.count, Int(Double(i + 1) * scale)))
            var peak: UInt8 = 0
            for j in start..<end {
                if raw[j] > peak { peak = raw[j] }
            }
            out[i] = peak
        }
        return out
    }

    // MARK: - NSTableViewDataSource

    func numberOfRows(in tableView: NSTableView) -> Int {
        if let custom = customRowOrder {
            return custom.count
        }
        return appState?.queryHandle?.total ?? 0
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard let st = appState, let lib = st.libHandle else { return nil }
        if self.tableView.usesBatchDrag {
            return self.tableView.batchWriter(for: row, in: st, index: itemIdx(forRow:))
        }
        guard let info = brief(forRow: row),
              let path = lib.originalPath(itemIdx: info.idx) ?? lib.thumbPath(itemIdx: info.idx)
        else { return nil }

        // Dragging a list row always carries the asset. Only the WAV badge carries a slice.
        let url = URL(fileURLWithPath: path)
        let pbItem = NSPasteboardItem()
        pbItem.setString(url.absoluteString, forType: .fileURL)
        pbItem.setString(info.brief.id, forType: TroveDragPasteboardType.itemId)
        return pbItem
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let first = tableView.sortDescriptors.first,
              let key = first.key,
              let col = AudioStripSortColumn(rawValue: key)
        else { return }
        let asc = first.ascending

        switch col {
        case .name:
            sortTask?.cancel()
            activeCustomSort = nil
            customRowOrder = nil
            let dir: SortDirection = asc ? .asc : .desc
            lastAppSortKey = "\(SortField.name.rawValue):\(dir.rawValue)"
            appState?.setSort(field: .name, direction: dir)
        case .duration:
            sortTask?.cancel()
            activeCustomSort = nil
            customRowOrder = nil
            let dir: SortDirection = asc ? .asc : .desc
            lastAppSortKey = "\(SortField.duration.rawValue):\(dir.rawValue)"
            appState?.setSort(field: .duration, direction: dir)
        case .bpm, .key, .lufs, .ucs:
            if let st = appState {
                lastAppSortKey = "\(st.sortField.rawValue):\(st.sortDirection.rawValue)"
            }
            activeCustomSort = (col, asc)
            applyLocalAudioSort(column: col, ascending: asc)
        }
    }

    private func applyLocalAudioSort(column: AudioStripSortColumn, ascending: Bool) {
        sortTask?.cancel()
        guard let st = appState, let lib = st.libHandle, let qh = st.queryHandle else { return }
        let total = qh.total
        guard total > 1 else {
            customRowOrder = nil
            tableView.reloadData()
            return
        }

        let scanLimit = min(total, column == .lufs ? Self.maxLufsSortScanRows : Self.maxLocalAudioSortRows)
        var allIndices: [UInt32] = []
        allIndices.reserveCapacity(total)
        for r in 0..<total {
            if let idx = qh.itemIdx(at: r) {
                allIndices.append(idx)
            }
        }
        let targetRev = lib.rev
        let targetQueryPtr = qh.ptr
        let existingLufsSnapshot = lufsCache

        sortTask = Task.detached(priority: .userInitiated) { [weak self] in
            var bpmMap: [UInt32: Float] = [:]
            var keyMap: [UInt32: String] = [:]
            var ucsMap: [UInt32: String] = [:]
            var lufsMap: [UInt32: Double] = existingLufsSnapshot

            let chunkSize = 512
            var offset = 0
            while offset < scanLimit {
                if Task.isCancelled { return }
                let end = min(scanLimit, offset + chunkSize)
                let slice = Array(allIndices[offset..<end])
                if column == .lufs {
                    for idx in slice where lufsMap[idx] == nil {
                        if Task.isCancelled { return }
                        if let dict = lib.itemDetailDict(itemIdx: idx),
                           let dm = TroveLibraryHandle.parseDomainMeta(from: dict),
                           let l = dm.audioLufs
                        {
                            lufsMap[idx] = l
                        }
                    }
                } else {
                    let metas = lib.itemsCardMetaSlab(itemIndices: slice, fieldsMask: CardMetaSlabMask.audioSummary)
                    for (i, m) in metas.enumerated() where i < slice.count {
                        guard let m else { continue }
                        let idx = slice[i]
                        if let b = m.audioBpm { bpmMap[idx] = b }
                        if let k = m.audioKey { keyMap[idx] = k }
                        if let u = m.audioUcs { ucsMap[idx] = u }
                    }
                }
                offset = end
            }

            if Task.isCancelled { return }

            let sorted = allIndices.sorted { lhs, rhs in
                switch column {
                case .bpm:
                    let a = bpmMap[lhs]
                    let b = bpmMap[rhs]
                    switch (a, b) {
                    case let (va?, vb?): return ascending ? (va < vb) : (va > vb)
                    case (_?, nil): return true
                    case (nil, _?): return false
                    case (nil, nil): return lhs < rhs
                    }
                case .lufs:
                    let a = lufsMap[lhs]
                    let b = lufsMap[rhs]
                    switch (a, b) {
                    case let (va?, vb?): return ascending ? (va < vb) : (va > vb)
                    case (_?, nil): return true
                    case (nil, _?): return false
                    case (nil, nil): return lhs < rhs
                    }
                case .key:
                    let a = keyMap[lhs]
                    let b = keyMap[rhs]
                    switch (a, b) {
                    case let (va?, vb?):
                        let cmp = Self.camelotSortKey(va) < Self.camelotSortKey(vb)
                        let rev = Self.camelotSortKey(va) > Self.camelotSortKey(vb)
                        if Self.camelotSortKey(va) == Self.camelotSortKey(vb) { return lhs < rhs }
                        return ascending ? cmp : rev
                    case (_?, nil): return true
                    case (nil, _?): return false
                    case (nil, nil): return lhs < rhs
                    }
                case .ucs:
                    let a = ucsMap[lhs]
                    let b = ucsMap[rhs]
                    switch (a, b) {
                    case let (va?, vb?):
                        let order = va.localizedCaseInsensitiveCompare(vb)
                        if order == .orderedSame { return lhs < rhs }
                        return ascending ? (order == .orderedAscending) : (order == .orderedDescending)
                    case (_?, nil): return true
                    case (nil, _?): return false
                    case (nil, nil): return lhs < rhs
                    }
                case .name, .duration:
                    return lhs < rhs
                }
            }

            let lufsSnapshot = lufsMap
            await MainActor.run { [weak self] in
                // Guard against BOTH library rev change AND folder/filter queryHandle change (P1-3 fix).
                guard let self,
                      self.appState?.libHandle?.rev == targetRev,
                      self.appState?.queryHandle?.ptr == targetQueryPtr
                else { return }
                if column == .lufs && !lufsSnapshot.isEmpty {
                    for (k, v) in lufsSnapshot.prefix(Self.maxMetaCacheEntries) {
                        self.lufsCache[k] = v
                    }
                }
                self.customRowOrder = sorted
                self.tableView.reloadData()
                self.syncSelectionFromAppState()
            }
        }
    }

    private nonisolated static func camelotSortKey(_ key: String) -> (Int, Int, String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if trimmed.count >= 2, let last = trimmed.last, last == "A" || last == "B",
           let num = Int(trimmed.dropLast()), (1...12).contains(num)
        {
            return (num, last == "A" ? 0 : 1, trimmed)
        }
        return (99, 0, trimmed)
    }

    // MARK: - NSTableViewDelegate

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowId = NSUserInterfaceItemIdentifier("AudioStripGlassRow")
        let rowView = (tableView.makeView(withIdentifier: rowId, owner: self) as? AudioStripRowView)
            ?? AudioStripRowView(frame: .zero)
        rowView.identifier = rowId
        rowView.isAlternateRow = (row % 2 == 1)
        rowView.isHovered = (row == self.tableView.hoveredRow)
        if let info = brief(forRow: row) {
            rowView.isAuditioningRow = (AmbientAudioEngine.shared.currentAssetId == info.brief.id)
        } else {
            rowView.isAuditioningRow = false
        }
        return rowView
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let colId = tableColumn?.identifier.rawValue,
              let info = brief(forRow: row),
              let st = appState
        else { return nil }

        let item = info.brief
        let engine = AmbientAudioEngine.shared
        let isCurrent = engine.currentAssetId == item.id
        let meta = audioMeta(forItemIdx: info.idx)

        switch colId {
        case "play":
            let cid = NSUserInterfaceItemIdentifier("AudioPlayCell")
            let cell = (tableView.makeView(withIdentifier: cid, owner: self) as? AudioStripPlayCellView)
                ?? AudioStripPlayCellView(frame: .zero)
            cell.identifier = cid
            cell.configure(isCurrent: isCurrent, isPlaying: engine.isPlaying)
            cell.onTogglePlay = { [weak self] in
                self?.auditionRow(row, seekFraction: nil, toggleIfSame: true)
            }
            return cell

        case "name":
            let cid = NSUserInterfaceItemIdentifier("AudioNameCell")
            let cell = (tableView.makeView(withIdentifier: cid, owner: self) as? AudioStripNameCellView)
                ?? AudioStripNameCellView(frame: .zero)
            cell.identifier = cid
            cell.representedItemId = item.id
            var subParts: [String] = []
            if !item.ext.isEmpty { subParts.append(item.ext.uppercased()) }
            let mc = meta?.memberCount ?? item.memberCount ?? 0
            if item.resolvedCompoundKind == .audioStems || meta?.compoundKind == .audioStems {
                subParts.append(mc > 0 ? "STEM·\(mc)" : "STEM")
            }
            if let sz = item.size, sz > 0 {
                subParts.append(TroveFormat.bytes(sz))
            }
            if item.missing == true {
                subParts.append(TroveL10n.t("audio.strip.missing", fallback: "原文件缺失"))
            }
            cell.configure(title: item.name, subtitle: subParts.joined(separator: " · "), isActive: isCurrent)
            return cell

        case "waveform":
            let cid = NSUserInterfaceItemIdentifier("AudioWaveCell")
            let cell = (tableView.makeView(withIdentifier: cid, owner: self) as? AudioStripWaveformCellView)
                ?? AudioStripWaveformCellView(frame: .zero)
            cell.identifier = cid
            cell.representedItemId = item.id
            let filePath = st.libHandle?.originalPath(itemIdx: info.idx)
            if let filePath, !filePath.isEmpty {
                prefetchStemTracksIfNeeded(forItemIdx: info.idx, item: item, primaryPath: filePath)
            }
            let dur = max(isCurrent ? engine.duration : 0, item.duration ?? 0)
            let hoverVisual = AudioHoverPreviewController.shared.visualState
            let isHoverPlay = (hoverVisual?.isPlaying == true && hoverVisual?.itemId == item.id)

            cell.waveformView.itemIdx = info.idx
            cell.waveformView.assetId = item.id
            cell.waveformView.assetTitle = item.name
            cell.waveformView.filePath = filePath
            cell.waveformView.durationSec = dur
            cell.waveformView.isCurrentTrack = isCurrent
            cell.waveformView.isPlaying = isCurrent && engine.isPlaying
            cell.waveformView.progress = (isCurrent && dur > 0) ? (engine.currentTime / dur) : 0
            cell.waveformView.isHoverAuditioning = isHoverPlay
            cell.waveformView.hoverAuditionProgress = isHoverPlay ? Double(hoverVisual?.progress ?? 0) : 0
            cell.waveformView.selectionRange = rowSelectionRanges[item.id]

            cell.waveformView.onSeekFraction = { [weak self] frac in
                self?.auditionRow(row, seekFraction: frac, toggleIfSame: false)
            }
            cell.waveformView.onSelectionChanged = { [weak self] range in
                guard let self else { return }
                self.rowSelectionRanges[item.id] = range
                if AmbientAudioEngine.shared.currentAssetId == item.id {
                    let effDur = max(AmbientAudioEngine.shared.duration, item.duration ?? 0)
                    if let range, effDur > 0 {
                        AmbientAudioEngine.shared.inPoint = range.lowerBound * effDur
                        AmbientAudioEngine.shared.outPoint = range.upperBound * effDur
                    } else {
                        AmbientAudioEngine.shared.inPoint = nil
                        AmbientAudioEngine.shared.outPoint = nil
                    }
                }
            }
            // Non-interrupting WAV slice drag provider (P1-3 fix: never calls eng.play on inactive rows!).
            cell.waveformView.onRequestSliceDragProvider = { [weak self] inSec, outSec in
                guard let self,
                      let path = filePath,
                      !path.isEmpty,
                      !ICloudPlatformService.isDataless(path: path)
                else { return nil }
                let eng = AmbientAudioEngine.shared
                if eng.currentAssetId == item.id {
                    eng.inPoint = inSec
                    eng.outPoint = outSec
                    return eng.makeDragFilePromiseProvider(inSec: inSec, outSec: outSec)
                }
                let stems = self.cachedStemTracksOrScheduleLoad(forItemIdx: info.idx, item: item, primaryPath: path)
                return eng.makeDragFilePromiseProvider(
                    sourcePath: path,
                    baseName: item.name,
                    inSec: inSec,
                    outSec: outSec,
                    stems: stems
                )
            }
            // Integrated Audio Hover-to-Listen + Hover-Scrubbing directly on Strip waveform rows!
            let itemIdxCopy = info.idx
            let itemIdCopy = item.id
            let isSeamlessLoop = item.resolvedTraits.contains(.seamlessLoop)
            cell.waveformView.onHoverMoved = { [weak self] pointerX, width, optDown in
                guard let self, let st = self.appState else { return }
                // Block hover-audition while Lightbox/Compare/Survey/QuickJump/BatchSheet are open.
                guard st.lightboxItemIdx == nil,
                      st.compareItemIndices == nil,
                      st.surveyItemIndices == nil,
                      !st.showQuickJump,
                      st.activeBatchSheet == nil
                else {
                    AudioHoverPreviewController.shared.cancelHover(fadeOut: true)
                    return
                }
                AudioHoverPreviewController.shared.handleHover(
                    itemIdx: Int(itemIdxCopy),
                    itemId: itemIdCopy,
                    pointerX: pointerX,
                    cardMinX: 0,
                    cardWidth: width,
                    durationHint: dur,
                    isSeamlessLoop: isSeamlessLoop,
                    optionKeyDown: optDown,
                    options: st.displayOptions,
                    pathProvider: { [weak self] in
                        guard let p = self?.appState?.libHandle?.originalPath(itemIdx: itemIdxCopy),
                              !p.isEmpty,
                              !ICloudPlatformService.isDataless(path: p)
                        else { return nil }
                        return p
                    }
                )
            }
            cell.waveformView.onHoverExited = {
                AudioHoverPreviewController.shared.cancelHover(fadeOut: true)
            }

            if let filePath, !filePath.isEmpty {
                requestWaveformPeaks(
                    itemId: item.id,
                    filePath: filePath,
                    cachedSlabPeaks: meta?.audioPeaks.isEmpty == false ? meta?.audioPeaks : nil,
                    isWritable: st.isWritable,
                    for: cell
                )
            } else {
                cell.waveformView.peaks = []
            }
            return cell

        default:
            let cid = NSUserInterfaceItemIdentifier("AudioTextCell_\(colId)")
            let cell: NSTableCellView
            let field: NSTextField
            if let existing = tableView.makeView(withIdentifier: cid, owner: self) as? NSTableCellView,
               let tf = existing.textField
            {
                cell = existing
                field = tf
            } else {
                cell = NSTableCellView(frame: .zero)
                cell.identifier = cid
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
            case "duration":
                field.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
                field.textColor = .secondaryLabelColor
                if let dur = item.duration, dur > 0.05 {
                    field.stringValue = TroveFormat.duration(dur)
                } else {
                    field.stringValue = "—"
                }
            case "bpm":
                field.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
                if let bpm = meta?.audioBpm, bpm > 0 {
                    field.textColor = .labelColor
                    field.stringValue = String(format: "%.0f", bpm.rounded())
                } else {
                    field.textColor = .tertiaryLabelColor
                    field.stringValue = "—"
                }
            case "key":
                field.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold)
                if let key = meta?.audioKey, !key.isEmpty {
                    field.textColor = .systemPink
                    field.stringValue = key
                } else {
                    field.textColor = .tertiaryLabelColor
                    field.stringValue = "—"
                }
            case "lufs":
                field.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
                if let lufs = cachedLufsOrScheduleLoad(forItemIdx: info.idx) {
                    field.textColor = .secondaryLabelColor
                    field.stringValue = String(format: "%.1f", lufs)
                } else {
                    field.textColor = .tertiaryLabelColor
                    field.stringValue = "—"
                }
            case "ucs":
                field.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
                if let ucs = meta?.audioUcs, !ucs.isEmpty {
                    field.textColor = .systemCyan
                    field.stringValue = ucs
                } else {
                    field.textColor = .tertiaryLabelColor
                    field.stringValue = "—"
                }
            default:
                field.stringValue = ""
            }
            return cell
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if isSyncingSelection { return }
        guard let st = appState else { return }
        var nextSel = Set<UInt32>()
        var lastIdx: UInt32?
        for row in tableView.selectedRowIndexes {
            if let idx = itemIdx(forRow: row) {
                nextSel.insert(idx)
                lastIdx = idx
            }
        }
        if tableView.clickedRow >= 0, let clickedIdx = itemIdx(forRow: tableView.clickedRow), nextSel.contains(clickedIdx) {
            lastIdx = clickedIdx
        }
        st.setSelection(nextSel, primary: lastIdx)
    }

    @objc private func tableDoubleClicked(_ sender: Any?) {
        AudioHoverPreviewController.shared.stopImmediately()
        let row = tableView.clickedRow
        guard row >= 0, let idx = itemIdx(forRow: row) else { return }
        appState?.performAssetOpenTrigger(.doubleClick, targetItemIdx: idx, quickLookOwner: self)
    }

    // MARK: - Keyboard Navigation & Instant Audition (↑ / ↓ Zero-Popup)

    func handleKeyDown(_ event: NSEvent) -> Bool {
        if PrivacyVaultController.shared.isPrivacyShieldActive {
            return false
        }
        guard let st = appState else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // ⌘⌫ -> Trash / Hide (matches MainApp & NativeListTableView: never silently restores in Trash)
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

        // ⌥Space -> Always QuickLook
        if mods == .option && event.keyCode == 49 {
            AudioHoverPreviewController.shared.stopImmediately()
            st.toggleQuickLook(owner: self)
            return true
        }

        guard mods.isEmpty else { return false }

        let total = numberOfRows(in: tableView)

        // ↑ (126) / ↓ (125): Step row & immediately audition via AmbientAudioEngine (zero popup!)
        let oneHanded = st.workbench.mode == .review && st.review.oneHanded
        let rawKey = event.charactersIgnoringModifiers?.lowercased()
        if event.keyCode == 126 || event.keyCode == 125 || (oneHanded && (rawKey == "q" || rawKey == "e")) {
            guard total > 0 else { return true }
            let delta = (event.keyCode == 125 || rawKey == "e") ? 1 : -1
            let currentRow = tableView.selectedRow >= 0 ? tableView.selectedRow : (delta > 0 ? -1 : total)
            let nextRow = max(0, min(total - 1, currentRow + delta))
            tableView.selectRowIndexes(IndexSet(integer: nextRow), byExtendingSelection: false)
            tableView.scrollRowToVisible(nextRow)
            auditionRow(nextRow, seekFraction: nil, toggleIfSame: false)
            return true
        }

        // Space -> Promote hovered audio seamlessly OR toggle AmbientAudioEngine playback
        if event.keyCode == 49 {
            if let hoverState = AudioHoverPreviewController.shared.visualState,
               hoverState.isPlaying,
               let row = rowIndex(forItemIdx: UInt32(max(0, hoverState.itemIdx)))
            {
                auditionRow(row, seekFraction: nil, toggleIfSame: false)
                return true
            }
            let selRow = tableView.selectedRow
            if selRow >= 0, let info = brief(forRow: selRow) {
                if AmbientAudioEngine.shared.currentAssetId == info.brief.id {
                    AmbientAudioEngine.shared.togglePlayPause()
                } else {
                    auditionRow(selRow, seekFraction: nil, toggleIfSame: false)
                }
                return true
            }
            if AmbientAudioEngine.shared.currentAssetId != nil {
                AmbientAudioEngine.shared.togglePlayPause()
                return true
            }
            return false
        }

        // Return -> Configured open action (default: AudioStudioStageView in Lightbox)
        if event.keyCode == 36 || event.keyCode == 76 {
            AudioHoverPreviewController.shared.stopImmediately()
            if st.performAssetOpenTrigger(.enter, quickLookOwner: self) {
                return true
            }
        }

        // Escape -> Stop ambient audition
        if event.keyCode == 53 {
            AudioHoverPreviewController.shared.stopImmediately()
            if AmbientAudioEngine.shared.currentAssetId != nil {
                AmbientAudioEngine.shared.stop()
                return true
            }
        }

        if let rawKey {
            let ch = oneHanded ? st.review.reviewKey(rawKey) : rawKey
            switch ch {
            case "l":
                let eng = AmbientAudioEngine.shared
                if let activeId = eng.currentAssetId, !activeId.isEmpty {
                    eng.toggleLoop()
                    return true
                }
            case "i":
                let eng = AmbientAudioEngine.shared
                if let activeId = eng.currentAssetId, !activeId.isEmpty, eng.duration > 0 {
                    eng.markAudioBoundary(end: false)
                    return true
                }
            case "o":
                let eng = AmbientAudioEngine.shared
                if let activeId = eng.currentAssetId, !activeId.isEmpty, eng.duration > 0 {
                    eng.markAudioBoundary(end: true)
                    return true
                }
            case "0", "1", "2", "3", "4", "5":
                if !st.selectedItemIndices.isEmpty, let star = Int(ch) {
                    st.updateSelectedItems(spec: ["star": star])
                    return true
                }
            case "p":
                if !st.selectedItemIndices.isEmpty { st.setTriageForSelection(.pick); return true }
            case "x":
                if !st.selectedItemIndices.isEmpty { st.setTriageForSelection(.reject); return true }
            case "u":
                if !st.selectedItemIndices.isEmpty { st.setTriageForSelection(.none); return true }
            case "b":
                if !st.selectedItemIndices.isEmpty { st.toggleShelfForSelection(); return true }
            default:
                break
            }
        }
        return false
    }

    // MARK: - Context Menu

    func buildContextMenu(for event: NSEvent) -> NSMenu? {
        guard let st = appState else { return nil }
        let pt = tableView.convert(event.locationInWindow, from: nil)
        let row = tableView.row(at: pt)
        if row >= 0 && !tableView.isRowSelected(row) {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        guard row >= 0, let idx = itemIdx(forRow: row) else { return nil }

        let menu = NSMenu()
        menu.autoenablesItems = false
        let writable = st.isWritable
        let roReason = st.readOnlyReasonMessage

        let playItem = menu.addItem(
            withTitle: TroveL10n.t("audio.strip.ctx.audition", fallback: "立即试听"),
            action: #selector(ctxAudition(_:)),
            keyEquivalent: ""
        )
        playItem.target = self
        playItem.tag = row

        let openItem = menu.addItem(
            withTitle: TroveL10n.t("audio.strip.ctx.open_stage", fallback: "在声音舞台中打开"),
            action: #selector(ctxOpenLightbox(_:)),
            keyEquivalent: ""
        )
        openItem.target = self
        openItem.representedObject = NSNumber(value: idx)

        if st.selectedItemIndices.count >= 2 {
            let abItem = menu.addItem(
                withTitle: TroveL10n.t("audio.strip.ctx.compare_ab", fallback: "等响度 A/B 对比 (LUFS 自动补偿)"),
                action: #selector(ctxOpenEqualLoudnessCompare),
                keyEquivalent: ""
            )
            abItem.target = self
        }

        menu.addItem(.separator())

        let reveal = menu.addItem(
            withTitle: TroveL10n.t("audio.strip.ctx.reveal", fallback: "在 Finder 中显示"),
            action: #selector(ctxReveal(_:)),
            keyEquivalent: ""
        )
        reveal.target = self
        reveal.representedObject = NSNumber(value: idx)

        let copyPaths = menu.addItem(
            withTitle: TroveL10n.t("audio.strip.ctx.copy_paths", fallback: "复制文件路径"),
            action: #selector(ctxCopyPaths),
            keyEquivalent: ""
        )
        copyPaths.target = self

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

    @objc private func ctxAudition(_ sender: NSMenuItem) {
        auditionRow(sender.tag, seekFraction: nil, toggleIfSame: false)
    }

    @objc private func ctxOpenLightbox(_ sender: NSMenuItem) {
        AudioHoverPreviewController.shared.stopImmediately()
        if let n = sender.representedObject as? NSNumber {
            appState?.openLightbox(itemIdx: n.uint32Value)
        }
    }

    @objc private func ctxOpenEqualLoudnessCompare() {
        AudioHoverPreviewController.shared.stopImmediately()
        AmbientAudioEngine.shared.pause()
        guard let st = appState else { return }
        if st.selectedItemIndices.count >= 2 { st.startReview(.compare, slots: 2) }
    }

    @objc private func ctxReveal(_ sender: NSMenuItem) {
        if let n = sender.representedObject as? NSNumber {
            appState?.libHandle?.revealItem(itemIdx: n.uint32Value)
        }
    }

    @objc private func ctxCopyPaths() { appState?.copySelectedFilePaths() }
    @objc private func ctxTrash() { appState?.moveSelectedToTrash() }
    @objc private func ctxSystemTrash() { appState?.promptMoveSelectedToSystemTrash() }
    @objc private func ctxRestore() { appState?.restoreSelectedFromTrash() }
}

// MARK: - SwiftUI Bridge

struct AudioWaveformStripRepresentable: NSViewRepresentable {
    let appState: AppState
    var topContentInset: CGFloat
    var floatingTopExtra: CGFloat = 0
    var floatingBottomExtra: CGFloat = 0
    var layoutRevision: UInt64
    var selection: Set<UInt32>

    final class Coordinator {
        var lastTopInset: CGFloat = -1
        var lastFloatingTopExtra: CGFloat = -1
        var lastFloatingBottomExtra: CGFloat = -1
        var lastLayoutRevision: UInt64 = UInt64.max
        var lastSelection: Set<UInt32> = []
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AudioWaveformStripHostView {
        let v = AudioWaveformStripHostView(appState: appState)
        v.topContentInset = topContentInset
        v.floatingTopExtra = floatingTopExtra
        v.floatingBottomExtra = floatingBottomExtra
        context.coordinator.lastTopInset = topContentInset
        context.coordinator.lastFloatingTopExtra = floatingTopExtra
        context.coordinator.lastFloatingBottomExtra = floatingBottomExtra
        context.coordinator.lastLayoutRevision = layoutRevision
        context.coordinator.lastSelection = selection
        v.syncState()
        return v
    }

    func updateNSView(_ nsView: AudioWaveformStripHostView, context: Context) {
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
        if c.lastSelection != selection {
            c.lastSelection = selection
            needsSync = true
        }
        if needsSync {
            nsView.syncState()
        }
    }

    static func dismantleNSView(_ nsView: AudioWaveformStripHostView, coordinator: Coordinator) {
        nsView.teardownForRemoval()
    }
}
