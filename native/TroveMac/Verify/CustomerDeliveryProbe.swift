import Foundation
import ImageIO

@MainActor
func verifyCustomerDelivery(_ st: AppState, ids: [String], destination: URL) async throws {
    let db = try E2EProbeUtil.unwrap(st.workRecordDB, "customer workspace missing")
    let root = destination.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let controller = st.exportController
    let assets = Array(ids.prefix(2))
    try E2EProbeUtil.expect(assets.count == 2, "customer fixture needs two assets")
    let first = assets[0], second = assets[1]
    let files = root.appendingPathComponent("version", isDirectory: true)
    let options = BackgroundExportController.FileExportParams(
        outDir: files, targetItemIds: [first], explicitItemIds: nil, format: .original, maxEdge: nil,
        keepOriginalFormatOnResize: false, qualityPercent: 90, preserveFolders: false, filenameTemplate: "{seq}",
        stripEXIF: false, stripGPS: false, stripAIPrompt: false, privacyPolicy: .undecided, colorProfile: .preserve,
        overwriteExisting: false, applePhotosVersion: .edited
    )
    func finish(_ params: BackgroundExportController.FileExportParams) async throws -> DeliveryVersion {
        controller.startFileExport(params: params, appState: st)
        let done = await E2EProbeUtil.waitUntil(timeout: 20) { !controller.checkingDelivery && !controller.isExporting }
        try E2EProbeUtil.expect(done && controller.pendingDelivery == nil, "version delivery stalled")
        let receipt = try E2EProbeUtil.unwrap(controller.lastDelivery, "missing version receipt")
        try E2EProbeUtil.expect(receipt.entries.allSatisfy { $0.status == .success }, "version delivery failed")
        let version = try db.page(DeliveryVersion.self, kind: "deliveryVersion", id: receipt.id).first
        return try E2EProbeUtil.unwrap(version, "version not persisted")
    }
    let version = try await finish(options)
    let board = MoodboardDoc(id: "test-board", name: "References", items: [
        MoodboardNode(id: "node", itemId: first, x: 0, y: 0, w: 100, h: 100, zIndex: 0)
    ])
    let index = DeliveryBoardIndex(boards: [board], assets: [first])
    let linkedVersion = DeliveryVersion(id: version.id, projectID: version.projectID, parentID: version.parentID,
        date: version.date, specification: version.specification, items: index.snapshot(version.items))
    let replay = version.originalOptions(to: files)
    let scope = DeliveryManifest.Sources(st, lib: db.library)
    let changes = try db.library.compareDelivery(version: version, ids: [second, first], options: replay, sources: scope)
    try E2EProbeUtil.expect(changes.map(\.state) == [.added, .unchanged] && changes.map(\.sequence) == [2, 1],
                           "version lost an original number or misclassified membership")
    var adjusted = replay
    adjusted.targetItemIds = assets
    let delta = adjusted.redelivery(from: linkedVersion, changes: changes, onlyChanges: true)
    let updated = try await finish(delta)
    let chain = DeliveryTraceStep.chain(version: updated, asset: first, versions: [linkedVersion, updated])
    try E2EProbeUtil.expect(chain.map { $0.item.status } == [.retained, .delivered] &&
        chain.allSatisfy { $0.item.boardIDs == [board.id] }, "supplement lost historical board references")
    let names = try fm.contentsOfDirectory(atPath: files.path)
    try E2EProbeUtil.expect(updated.parentID == version.id && updated.items.map(\.id) == assets &&
                           Set(names) == ["001.png", "002.png"], "supplement overwrote prior output or lost unchanged membership")
    let project = UUID().uuidString
    for original in [linkedVersion, updated] {
        let linked = DeliveryVersion(id: original.id, projectID: project, parentID: original.parentID,
            date: original.date, specification: original.specification, items: original.items)
        try db.save(linked, kind: "deliveryVersion", id: original.id)
    }
    let stored = try DeliveryVersion.load(db)
    let uses = BoardDeliveryUse.matches(versions: stored, projects: [project], board: board.id, visible: [first])
    let hidden = BoardDeliveryUse.matches(versions: stored, projects: [project], board: board.id, visible: [second])
    try E2EProbeUtil.expect(uses.map(\.retained) == [1, 0] && hidden.isEmpty, "board references ignored project or visibility")
    let publicOnly = try st.portableDeliveries(projectID: project, visibleIDs: [first])
    let encoded = String(decoding: try JSONEncoder().encode(publicOnly), as: UTF8.self)
    try E2EProbeUtil.expect(publicOnly.count == 2 && publicOnly.last?.parentVersion == 1 &&
        publicOnly.last?.items.first?.status == .retained && !encoded.contains(version.id) &&
        !encoded.contains(board.id) && !encoded.contains(second) && !encoded.contains("outDir"), "portable delivery leaked identifiers or lost lineage")
    let target = UUID().uuidString
    let unrelated = try? st.deliveryImports(publicOnly, projectID: target, permitted: [second], boardIDs: [])
    try E2EProbeUtil.expect(unrelated == nil, "import accepted unrelated delivery")
    let imports = try st.deliveryImports(publicOnly, projectID: target, permitted: [first], boardIDs: [])
    try db.write(imports)
    let restored = try DeliveryVersion.load(db).filter { $0.projectID == target }
    try E2EProbeUtil.expect(restored.count == 2 && restored[0].parentID == restored[1].id &&
        restored[0].id != updated.id && restored[0].items.map(\.id) == [first],
        "portable delivery did not remap the imported chain")
    let resumed = try db.library.compareDelivery(version: restored[0], ids: assets, options: replay,
        sources: DeliveryManifest.Sources(st, lib: db.library))
    try E2EProbeUtil.expect(resumed.map(\.state) == [.unchanged, .added], "restored delivery cannot continue")

    try await verifyPartialDelivery(st, db: db, assets: assets, options: options,
                                    folder: root.appendingPathComponent("partial", isDirectory: true))

    let review = root.appendingPathComponent("review", isDirectory: true)
    let package = try await st.createCustomerPackage(ids: assets, to: review, watermark: "Proof")
    let page = try String(contentsOf: review.appendingPathComponent("index.html"), encoding: .utf8)
    let generated = try fm.contentsOfDirectory(atPath: review.path)
    let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: review.appendingPathComponent("manifest.json"))) as? [String:Any]
    try E2EProbeUtil.expect(catalog?["numbers"] as? [Int] == [1,2] &&
        Set(catalog?.keys.map { $0 } ?? []) == ["schema","package","count","numbers"], "anonymous manifest")
    try E2EProbeUtil.expect(Set(generated) == ["index.html", "previews", "thumbnails", "manifest.json"] && page.contains(package.id) &&
                           !page.contains(st.libraryPath) && !page.contains(first) && !page.contains(second),
                           "review package leaked library metadata")
    let jpg = review.appendingPathComponent("previews/1.jpg")
    let image = try E2EProbeUtil.unwrap(CGImageSourceCreateWithURL(jpg as CFURL, nil), "no JPEG preview")
    let props = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any]
    try E2EProbeUtil.expect(CGImageSourceCreateImageAtIndex(image, 0, nil) != nil && props != nil &&
                           props?[kCGImagePropertyGPSDictionary] == nil &&
                           props?[kCGImagePropertyExifDictionary] == nil, "review contains original EXIF or GPS")
    let file = root.appendingPathComponent("feedback.json")
    let mark: TriageFlag = st.extendedMeta.triageFlag(for: first) == .pick ? .reject : .pick
    let other = st.extendedMeta.triageFlag(for: second)
    try await verifyCustomerBrowser(package: review, token: package.id, count: assets.count,
                                    mark: mark.rawValue, destination: file)
    let preview = try await st.previewCustomerReview(file)
    try E2EProbeUtil.expect(preview.rows.map(\.id) == assets && preview.rows.map(\.state) == [.ready, .ready]
                           && st.extendedMeta.triageFlag(for: first) != mark, "feedback applied before confirmation")
    try preview.apply(to: st, selected: Set(assets))
    let task = try E2EProbeUtil.unwrap(st.review.session, "feedback did not create a review task")
    try E2EProbeUtil.expect(task.decisions?[first] == mark && task.decisions?[second] == nil &&
                           task.comments?[second] == "Note only" &&
                           st.extendedMeta.triageFlag(for: first) != mark &&
                           st.extendedMeta.triageFlag(for: second) == other,
                           "feedback lost notes or replaced the library marks before approval")
}


@MainActor
private func verifyPartialDelivery(_ st: AppState, db: WorkRecordDB, assets: [String],
                                    options: BackgroundExportController.FileExportParams, folder: URL) async throws {
    let controller = st.exportController
    let fm = FileManager.default
    let previous = st.workbench.activeProject
    let fixture = StudioProject(libraryID: db.libraryID, name: "Partial delivery", members: assets)
    let project = fixture.id
    st.workbench.saveProject(fixture)
    st.workbench.activeProject = project
    defer { st.workbench.activeProject = previous }
    let a = assets[0], b = assets[1]
    let first = folder.appendingPathComponent("001.png")
    // A directory in place of the second file causes a real, reversible preflight failure.
    let blocked = folder.appendingPathComponent("002.png")
    try fm.createDirectory(at: blocked, withIntermediateDirectories: true)
    var params = options
    params.outDir = folder
    params.targetItemIds = assets
    params.explicitItemIds = assets
    params.overwriteExisting = true
    func settle() async throws {
        let done = await E2EProbeUtil.waitUntil(timeout: 20) { !controller.checkingDelivery && !controller.isExporting }
        try E2EProbeUtil.expect(done, "partial export did not finish")
    }
    controller.startFileExport(params: params, appState: st)
    try await settle()
    let plan = try E2EProbeUtil.unwrap(controller.pendingDelivery, "blocked output missed preflight")
    try E2EProbeUtil.expect(plan.issues.map(\.id) == [b] && plan.readyCount == 1, "wrong blocked output")
    controller.reviewDelivery(plan, appState: st, proceed: true)
    try await settle()
    let receipt = try E2EProbeUtil.unwrap(controller.lastDelivery, "partial export missing receipt")
    let before = try Data(contentsOf: first)
    let snapshot = try db.page(DeliveryVersion.self, kind: "deliveryVersion", id: receipt.id)
    let version = try E2EProbeUtil.unwrap(snapshot.first, "partial export missing version")
    let expected = DeliveryFailure(id: b, sequence: 2, reason: .blocked)
    try E2EProbeUtil.expect(version.projectID == project, "partial export lost the active project")
    try E2EProbeUtil.expect(version.items.map(\.id) == [a] && version.failures == [expected] &&
        version.orderedIDs == assets, "failed entry lost its number")
    let raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(expected)) as? [String: Any]
    try E2EProbeUtil.expect(Set(raw?.keys.map { $0 } ?? []) == ["id","sequence","reason"], "failure leaked a diagnostic")
    let hidden = try st.portableDeliveries(projectID: project, visibleIDs: [a])
    let full = try st.portableDeliveries(projectID: project)
    try E2EProbeUtil.expect(hidden.count == 1 && hidden.first?.items.map(\.id) == [a] &&
        hidden.first?.failures == nil && full.count == 1 && full.first?.failures == [expected],
        "failure visibility")
    var corrupt = full
    corrupt[0].failures = [DeliveryFailure(id: b, sequence: 1, reason: .output)]
    let invalid = try? st.deliveryImports(corrupt, projectID: UUID().uuidString, permitted: Set(assets), boardIDs: [])
    try E2EProbeUtil.expect(invalid == nil, "failed item reused a successful number")

    try fm.removeItem(at: blocked)
    let original = version.originalOptions(to: folder)
    let changes = try db.library.compareDelivery(version: version, ids: [b,a], options: original,
        sources: DeliveryManifest.Sources(st, lib: db.library))
    let delta = original.redelivery(from: version, changes: changes, onlyChanges: true)
    try E2EProbeUtil.expect(changes.map(\.state) == [.failed,.unchanged] && changes.first?.reason == .blocked &&
        delta.targetItemIds == [b] && delta.position(id: b, fallback: 1) == 2, "supplement lost failed number")

    st.retryDelivery(receipt)
    try await settle()
    st.activeBatchSheet = nil
    var updated = try E2EProbeUtil.unwrap(controller.lastDelivery, "retry missing receipt")
    let after = try Data(contentsOf: first)
    try E2EProbeUtil.expect(updated.id == receipt.id && updated.entries.allSatisfy { $0.status == .success } &&
        fm.fileExists(atPath: blocked.path) && before == after, "retry rewrote successful output")
    updated.date = Date().addingTimeInterval(-91 * 86_400)
    st.workbench.record(updated)
    st.workbench.flush()
    let directory = try E2EProbeUtil.unwrap(st.workbench.directory, "no workspace directory")
    let cleaned = try WorkspaceStorage.load(db, directory: directory)
    let versions = try DeliveryVersion.load(db).filter { $0.projectID == project }
    try E2EProbeUtil.expect(!cleaned.receipts.contains { $0.id == receipt.id } && versions.count == 2 &&
        versions[1].failures == [expected] && versions[1].items.map(\.id) == [a] &&
        versions[0].parentID == receipt.id && versions[0].failures == nil &&
        versions[0].items.map(\.sequence) == [1,2] &&
        versions[0].items.map(\.status) == [.retained,.delivered] &&
        versions[0].items.first?.signature == version.items.first?.signature,
        "retry or 90-day cleanup erased immutable delivery history")
}
