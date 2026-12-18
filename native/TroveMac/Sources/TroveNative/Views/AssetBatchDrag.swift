import AppKit
import UniformTypeIdentifiers

/// A large selection is a single ordered ID list while it travels through Trove.
/// Only an external destination needs a separate file URL for each local item.
@MainActor
final class AssetBatchDrag {
    static let individualLimit = 64

    private weak var library: TroveLibraryHandle?
    private let ids: [String]
    private var offeredFiles = false

    init?(indices: [UInt32], in state: AppState) {
        guard let lib = state.libHandle, !state.privacyVault.isPrivacyShieldActive else { return nil }
        let selection = OrderedItemIDs(state, library: lib)
        guard let ids = selection.read(indices: indices), !ids.isEmpty else {
            AssetDrop.reportIncomplete(in: state)
            return nil
        }
        self.library = lib
        self.ids = ids
    }

    func pasteboardItem() -> NSPasteboardItem {
        let writer = NSPasteboardItem()
        writer.setString(ids.joined(separator: "\n"), forType: TroveDragPasteboardType.itemId)
        return writer
    }

    func draggingItem(at point: NSPoint, preview: NSImage? = nil) -> NSDraggingItem {
        let item = NSDraggingItem(pasteboardWriter: pasteboardItem())
        setPreview(on: item, at: point, preview: preview)
        return item
    }

    func setPreview(on item: NSDraggingItem, at point: NSPoint, preview: NSImage? = nil) {
        let image = badgeImage(preview: preview)
        item.setDraggingFrame(NSRect(x: point.x - 28, y: point.y - 28,
                                     width: image.size.width, height: image.size.height), contents: image)
    }

    private func badgeImage(preview: NSImage?) -> NSImage {
        let icon = preview ?? NSWorkspace.shared.icon(for: .image)
        let label = ids.count.formatted()
        let size = NSSize(width: max(60, CGFloat(label.count) * 8 + 18), height: 68)
        return NSImage(size: size, flipped: false) { bounds in
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold),
                .foregroundColor: NSColor.white,
            ]
            let text = (label as NSString).size(withAttributes: attributes)
            let scale = 56 / max(1, icon.size.width, icon.size.height)
            let w = icon.size.width * scale, h = icon.size.height * scale
            icon.draw(in: NSRect(x: 28 - w / 2, y: 28 - h / 2, width: w, height: h))
            let badge = NSRect(x: bounds.width - text.width - 13, y: bounds.height - 21, width: text.width + 12, height: 20)
            NSColor.systemRed.setFill()
            NSBezierPath(roundedRect: badge, xRadius: 10, yRadius: 10).fill()
            (label as NSString).draw(at: NSPoint(x: badge.minX + 6, y: badge.midY - text.height / 2), withAttributes: attributes)
            return true
        }
    }

    func moved(to point: NSPoint, from view: NSView, session: NSDraggingSession, state: AppState?) {
        guard !offeredFiles, let window = view.window, !window.frame.contains(point) || !NSApp.isActive,
              let state else { return }
        offerFiles(to: session.draggingPasteboard, in: state)
    }

    func offerFiles(to pasteboard: NSPasteboard, in state: AppState) {
        guard !offeredFiles, let library, state.libHandle === library,
              !state.privacyVault.isPrivacyShieldActive, !state.containsLockedItems(ids) else { return }
        offeredFiles = true
        let index = state.itemIndexMap(for: library)
        var files: [NSPasteboardItem] = []
        files.reserveCapacity(ids.count)
        for id in ids {
            guard let idx = index[id] else { continue }
            guard let path = localFile(library.originalPath(itemIdx: idx))
                ?? localFile(library.thumbPath(itemIdx: idx)) else { continue }
            let file = NSPasteboardItem()
            file.setString(URL(fileURLWithPath: path).absoluteString, forType: .fileURL)
            // Returning to Trove must never re-import a file. Receivers deduplicate by ID.
            file.setString(id, forType: TroveDragPasteboardType.itemId)
            files.append(file)
        }
        if !files.isEmpty { pasteboard.writeObjects(files) }
    }

    private func localFile(_ path: String?) -> String? {
        guard let path, !path.isEmpty, !ApplePhotosURI.isApplePhotosPath(path),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }
}

/// NSTableView calls its data source once per row. Only the pressed row supplies
/// a writer for a large selection. The table retains its normal click handling.
class AssetDragTableView: NSTableView {
    private var batchRows = IndexSet()
    private var leadRow = -1
    private weak var dragState: AppState?
    private var batch: AssetBatchDrag?

    var usesBatchDrag: Bool { !batchRows.isEmpty }

    override func canDragRows(with rows: IndexSet, at point: NSPoint) -> Bool {
        let allowed = super.canDragRows(with: rows, at: point)
        batch = nil
        batchRows = allowed && rows.count > AssetBatchDrag.individualLimit ? rows : []
        leadRow = row(at: point)
        if !rows.contains(leadRow) { leadRow = rows.first ?? -1 }
        return allowed
    }

    func batchWriter(for row: Int, in state: AppState, index: (Int) -> UInt32?) -> NSPasteboardItem? {
        guard row == leadRow, let lead = index(row) else { return nil }
        var indices = [lead]
        indices.reserveCapacity(batchRows.count)
        for other in batchRows where other != row {
            guard let idx = index(other) else { AssetDrop.reportIncomplete(in: state); return nil }
            indices.append(idx)
        }
        dragState = state
        batch = AssetBatchDrag(indices: indices, in: state)
        return batch?.pasteboardItem()
    }

    override func beginDraggingSession(with items: [NSDraggingItem], event: NSEvent, source: NSDraggingSource) -> NSDraggingSession {
        if let item = items.first {
            batch?.setPreview(on: item, at: convert(event.locationInWindow, from: nil))
        }
        return super.beginDraggingSession(with: items, event: event, source: source)
    }

    @available(macOS 27.0, *)
    override func beginDraggingSession(items: [NSDraggingItem], gesture: NSGestureRecognizer, source: NSDraggingSource) -> NSDraggingSession? {
        let point = gesture.location(in: self)
        // A fast first move can already be over the sidebar. Start at that event
        // so the drop doesn't depend on a second gesture update inside the table.
        if !visibleRect.contains(point), let event = NSApp.currentEvent,
           event.type == .leftMouseDragged, event.window === window {
            return beginDraggingSession(with: items, event: event, source: source)
        }
        if let item = items.first { batch?.setPreview(on: item, at: point) }
        return super.beginDraggingSession(items: items, gesture: gesture, source: source)
    }

    override func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        batch?.moved(to: screenPoint, from: self, session: session, state: dragState)
    }

    override func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        batch = nil
        batchRows = []
        super.draggingSession(session, endedAt: screenPoint, operation: operation)
    }
}
