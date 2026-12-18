import AppKit
import Foundation

@MainActor
func verifyDelivery(_ st: AppState) async throws {
    try await verifyExportPlanning(st)
    let lib = try E2EProbeUtil.unwrap(st.libHandle, "delivery fixture did not open")
    let a = try E2EProbeUtil.unwrap(lib.itemId(itemIdx: 0), "first delivery source")
    let b = try E2EProbeUtil.unwrap(lib.itemId(itemIdx: 1), "second delivery source")
    let invalid = "unavailable-" + UUID().uuidString
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("delivery-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let controller = st.exportController

    func parameters(_ ids: [String], template: String = "{seq}", overwrite: Bool = false) -> BackgroundExportController.FileExportParams {
        .init(outDir: root, targetItemIds: ids, explicitItemIds: ids, format: .original, maxEdge: nil,
              keepOriginalFormatOnResize: false, qualityPercent: 90, preserveFolders: false, filenameTemplate: template,
              stripEXIF: false, stripGPS: false, stripAIPrompt: false, privacyPolicy: .undecided,
              colorProfile: .preserve, overwriteExisting: overwrite, applePhotosVersion: .edited)
    }
    func settle() async throws {
        let done = await E2EProbeUtil.waitUntil(timeout: 15) { !controller.checkingDelivery && !controller.isExporting }
        try E2EProbeUtil.expect(done, "delivery did not settle")
    }
    let ids = [a, invalid, b]
    controller.startFileExport(params: parameters(ids), appState: st)
    try await settle()
    let partial = try E2EProbeUtil.unwrap(controller.pendingDelivery, "missing ID bypassed preflight")
    try E2EProbeUtil.expect(partial.readyCount == 2 && partial.issues.map(\.id) == [invalid], "preflight dropped a requested ID")
    try E2EProbeUtil.expect(!fm.fileExists(atPath: root.path), "preflight created output without consent")
    controller.reviewDelivery(partial, appState: st, proceed: true)
    try await settle()
    let receipt = try E2EProbeUtil.unwrap(controller.lastDelivery, "partial delivery lacks a receipt")
    try E2EProbeUtil.expect(receipt.entries.compactMap(\.assetID) == ids && receipt.entries.map(\.status) == [.success, .missing, .success],
                           "partial receipt lost its order or missing entry")
    let files = try fm.contentsOfDirectory(atPath: root.path)
    try E2EProbeUtil.expect(Set(files) == ["001.png", "003.png"] && receipt.entries.last?.output?.hasSuffix("003.png") == true,
                           "partial delivery changed original sequence numbers or lost its output mapping")
    st.retryDelivery(receipt)
    try await settle()
    let retry = try E2EProbeUtil.unwrap(controller.pendingDelivery, "retry of missing ID skipped review")
    try E2EProbeUtil.expect(retry.id == receipt.id && retry.readyCount == 0 && retry.issues.map(\.id) == [invalid],
                           "retry attempted an already completed item")
    controller.pendingDelivery = nil
    st.activeBatchSheet = nil

    controller.startFileExport(params: parameters([a, b], template: "same", overwrite: true), appState: st)
    try await settle()
    let collision = try E2EProbeUtil.unwrap(controller.pendingDelivery, "two identical output names bypassed preflight")
    try E2EProbeUtil.expect(collision.readyCount == 1, "conflicting names can replace one another")
    controller.reviewDelivery(collision, appState: st, proceed: true)
    try await settle()
    let first = try E2EProbeUtil.unwrap(controller.lastDelivery, "collision receipt")
    let path = root.appendingPathComponent("same.png")
    let before = try Data(contentsOf: path)
    st.retryDelivery(first)
    try await settle()
    let retryCollision = try E2EProbeUtil.unwrap(controller.pendingDelivery, "retry skipped existing output review")
    controller.reviewDelivery(retryCollision, appState: st, proceed: true)
    try await settle()
    let updated = try E2EProbeUtil.unwrap(controller.lastDelivery, "missing retry receipt")
    let after = try Data(contentsOf: path)
    try E2EProbeUtil.expect(first.id == updated.id && before == after && updated.entries.allSatisfy { $0.status == .success }
        && Set(updated.entries.compactMap(\.output)).count == 2, "retry overwrote a prior output or failed to update the original receipt")
    st.activeBatchSheet = nil

    let pdf = DeliveryRequest.PDF(ids: ids, url: root.appendingPathComponent("sheet.pdf"), pageSize: CGSize(width: 500, height: 700),
                                  columns: 2, title: "Proof", showFilename: true, showRatingAndDims: false, showExif: false)
    controller.prepareDelivery(.contactSheet(pdf), appState: st)
    try await settle()
    let pdfPlan = try E2EProbeUtil.unwrap(controller.pendingDelivery, "contact sheet silently dropped an ID")
    try E2EProbeUtil.expect(!fm.fileExists(atPath: pdf.url.path), "unapproved PDF created")
    controller.reviewDelivery(pdfPlan, appState: st, proceed: true)
    try await settle()
    try E2EProbeUtil.expect(CGDataProvider(url: pdf.url as CFURL).flatMap { CGPDFDocument($0) }?.numberOfPages == 1
        && controller.lastDelivery?.entries.map(\.status) == [.success, .missing, .success], "PDF output does not match preflight")

    let missing = MoodboardNode(id: "missing", itemId: invalid, x: 0, y: 0, w: 120, h: 90, zIndex: 0)
    let blank = MoodboardNode(id: "blank", itemId: "", x: 180, y: 0, w: 120, h: 90, zIndex: 1)
    let board = MoodboardDoc(id: "links", name: "Proof", items: [missing, blank])
    let input = MoodboardCanvasExporter.collectRenderInputs(board: board, appState: st)
    try E2EProbeUtil.expect(MoodboardCanvasExporter.missingImageIDs(in: input.nodes) == [missing.id], "incorrect blank/missing distinction")
    try E2EProbeUtil.expect(MoodboardCanvasExporter.renderPNGDataSync(nodes: input.nodes) == nil
        && MoodboardCanvasExporter.renderPDFDataSync(nodes: input.nodes) == nil, "missing image rendered as a silent success")
    let allowed = MoodboardCanvasExporter.renderPNGDataSync(nodes: input.nodes, allowedBlanks: [missing.id])
    try E2EProbeUtil.expect(allowed?.isEmpty == false, "explicit blank override did not render")

    let small = CGRect(x: 30, y: 40, width: 42, height: 38)
    let normal = CGRect(x: 22, y: 10, width: 130, height: 95)
    try E2EProbeUtil.expect(MoodboardLayout.grip(in: small) == nil, "small cards expose invisible resize hit areas")
    let grip = try E2EProbeUtil.unwrap(MoodboardLayout.grip(in: normal), "missing grip")
    try E2EProbeUtil.expect(grip.contains(CGPoint(x: normal.maxX - 2, y: normal.maxY - 2))
        && !grip.contains(CGPoint(x: normal.midX, y: normal.midY)), "grip overlaps move area")
    let locked = MoodboardNode(id: "locked", itemId: a, x: -100, y: -90, w: 120, h: 60, zIndex: 3, locked: true)
    let pinned = MoodboardNode(id: "pinned", itemId: b, x: 110, y: 60, w: 160, h: 60, zIndex: 4, positionLocked: true)
    let frame = MoodboardNode(id: "frame", itemId: "", x: 0, y: 0, w: 400, h: 300, zIndex: -1, kind: .frame)
    let note = MoodboardNode(id: "note", itemId: "", x: 300, y: 200, w: 100, h: 90, zIndex: 5, note: "Stay", kind: .note)
    let layout = MoodboardDoc(id: "layout", name: "Layout", items: [missing, blank, locked, pinned, frame, note])
    let selected = Set([missing.id, blank.id, note.id, locked.id, pinned.id])
    let aligned = MoodboardLayout.align(.right, selected: selected, in: layout)
    try E2EProbeUtil.expect(aligned.items[0].x == 280 && aligned.items[1].x == 280
        && aligned.items[2] == locked && aligned.items[3] == pinned && aligned.items[5].note == "Stay",
        "align ignored locks or damaged non-layout data")
    let moved = try E2EProbeUtil.unwrap(MoodboardLayout.set(.x, value: 52, on: frame.id, in: layout), "frame position rejected")
    try E2EProbeUtil.expect(moved.items[5].x == 352 && moved.items[3] == pinned, "frame move ignored grouping or lock")
    let sized = MoodboardLayout.align(.width, selected: selected, in: layout)
    try E2EProbeUtil.expect(sized.items[0].w == 160 && sized.items[0].h == 120 && sized.items[2] == locked, "width broke aspect or lock")
    let spaced = MoodboardLayout.align(.distributeY, selected: selected, in: layout)
    try E2EProbeUtil.expect(spaced.items[1].y == 100 && spaced.items[3] == pinned, "vertical distribution failed")
    let encoded = try JSONEncoder().encode(layout)
    let decoded = try JSONDecoder().decode(MoodboardDoc.self, from: encoded)
    try E2EProbeUtil.expect(decoded.items == layout.items && !decoded.items[3].canMove, "position lock did not persist")
    try await verifyCustomerDelivery(st, ids: [a,b], destination: root)
}
