import AppKit
import Foundation
import SwiftUI

@MainActor
func runWorkspaceProbe(outPath: String?) async -> Int32 {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("Trove-work-\(UUID().uuidString)")
    let previous = ProcessInfo.processInfo.environment["TROVE_STATE_DIR"]
    setenv("TROVE_STATE_DIR", root.appendingPathComponent("state").path, 1)
    defer {
        if let previous { setenv("TROVE_STATE_DIR", previous, 1) } else { unsetenv("TROVE_STATE_DIR") }
        try? FileManager.default.removeItem(at: root)
    }
    E2EProbeUtil.ensureHeadlessAppKit()
    let checks: [(String, @MainActor (AppState) async throws -> Void)] = [
        ("workspace", verifyWorkspaces), ("workspace canvas", verifyWorkspaceCanvas),
        ("navigation", verifyNavigationAndReplay), ("semantic scope", verifySemanticScope),
        ("review", verifyReviewSession), ("people", verifyPeopleWorkspace),
        ("AI recovery", { st in
            try verifyAIRecovery()
            try verifyIncrementalPeopleSearch(st)
        }), ("idle recovery", verifyIdleRecovery),
        ("projects", verifyStudioProjects), ("filing", verifyFilingInbox), ("references", verifyReferenceWorkflows),
        ("organize", verifyOrganize), ("delivery", verifyDelivery), ("maintenance", verifyMaintenance)
    ]
    var failures = 0
    do {
        try verifyWorkspaceMigration(root)
        print("[workspace] migration PASS")
    } catch {
        failures += 1
        fputs("[workspace] migration FAILED \(error)\n", stderr)
    }
    do {
        try await verifyContinuousWorkflow(root)
        print("[workspace] continuity PASS")
    } catch {
        failures += 1
        fputs("[workspace] continuity FAILED \(error)\n", stderr)
    }
    for (name, check) in checks {
        do {
            let fixture = try await VisualMatrixFixture.build(under: root.appendingPathComponent(name))
            defer { fixture.teardown() }
            let ready = await E2EProbeUtil.waitUntil(timeout: 8) { !fixture.appState.workbench.loading }
            try E2EProbeUtil.expect(ready && fixture.appState.workbench.db != nil, "workspace storage failed to load")
            try await check(fixture.appState)
            if let outPath, name == "workspace" {
                try await renderWorkspaceControls(fixture.appState, output: URL(fileURLWithPath: outPath))
            }
            print("[workspace] \(name) PASS")
        } catch {
            failures += 1
            fputs("[workspace] \(name) FAILED \(error)\n", stderr)
        }
    }
    do {
        try await verifyThumbnailCache(under: root)
        print("[workspace] thumbnails PASS")
    } catch {
        failures += 1
        fputs("[workspace] thumbnails FAILED \(error)\n", stderr)
    }
    do {
        try await verifyPrecisionClips()
        print("[workspace] precision PASS")
    } catch {
        failures += 1
        fputs("[workspace] precision FAILED \(error)\n", stderr)
    }
    return failures == 0 ? 0 : 1
}

@MainActor
private func verifyWorkspaceCanvas(_ st: AppState) async throws {
    st.resizeWorkspace(to: 1380)
    st.showInspector = true
    st.setLayoutMode(.masonry)
    st.setCardWidth(216)
    let wall = MetalWallHostView(appState: st, pipeline: nil)
    st.wallView = wall
    wall.suppressAutoDisplayLink = true
    defer {
        wall.teardownForRemoval()
        st.wallView = nil
    }
    wall.frame = NSRect(x: 0, y: 0, width: 874, height: 540)
    wall.layoutSubtreeIfNeeded()
    wall.syncDocumentSize()
    wall.scrollToTop()
    st.workbench.mode = .organize
    st.workbench.mode = .browse
    wall.setScrollY64(204)
    let initial = try E2EProbeUtil.unwrap(wall.activeLayout, "missing workspace layout")
    try verifyWallPrefetch(wall, layout: initial)
    let y = wall.currentScrollY64
    try E2EProbeUtil.expect(y > 0, "workspace fixture cannot scroll")
    st.pendingScrollAnchor = nil
    st.workbench.mode = .organize
    try E2EProbeUtil.expect(wall.activeLayout === initial && st.pendingScrollAnchor == nil && wall.currentScrollY64 == y,
                            "tool-only switch replaced the wall or restored an old scroll position")

    let focus = try E2EProbeUtil.unwrap(wall.captureViewportFocalAnchor64(
        layout: initial, scrollY64: y, preferSelected: true, extraOffsetX: 0
    ), "missing visible card")
    let zoom = st.cardWidth
    func resize(to widths: [CGFloat]) throws {
        for width in widths {
            wall.setFrameSize(NSSize(width: width, height: wall.bounds.height))
            wall.layoutSubtreeIfNeeded()
            wall.resizeSession?.settleRequested = width == widths.last
            _ = wall.stepResizeReflow(st: st)
            let layout = try E2EProbeUtil.unwrap(wall.activeLayout, "missing resized layout")
            let rect = try E2EProbeUtil.unwrap(focus.rect(in: layout), "lost focused asset")
            let scroll = wall.resizeSession.map { Double($0.liveScrollY) } ?? wall.currentScrollY64
            let screenY = rect.y + Double(rect.h * focus.normY) - scroll
            try E2EProbeUtil.expect(layout.cols == initial.cols && abs(screenY - Double(focus.targetScreenY)) <= 0.5,
                                    "review displaced the focused card at width \(width)")
        }
        try E2EProbeUtil.expect(wall.resizeSession == nil && st.cardWidth == zoom, "panel resize changed saved zoom")
    }
    st.workbench.mode = .review
    try E2EProbeUtil.expect(st.workbench.sidebarVisible != false, "wide review unexpectedly hid the sidebar")
    try resize(to: [960, 1100, 1260, 1380])
    st.recomputeLayoutOnly(animateTransition: false)
    try E2EProbeUtil.expect(st.layoutHandle?.cols == initial.cols, "refresh discarded review columns")
    st.workbench.mode = .organize
    try resize(to: [1250, 1040, 874])
    try E2EProbeUtil.expect(abs(wall.currentScrollY64 - y) <= 0.5, "review round trip changed scroll position")

    // A navigation jump may arrive after the last frame but before the split view settles.
    st.workbench.mode = .review
    wall.setFrameSize(NSSize(width: 1080, height: wall.bounds.height))
    wall.layoutSubtreeIfNeeded()
    _ = wall.stepResizeReflow(st: st)
    try E2EProbeUtil.expect(wall.resizeSession != nil, "missing in-flight panel resize")
    try E2EProbeUtil.expect(!wall.stepResizeReflow(st: st),
                            "unchanged workspace width requested another frame while waiting for settlement")
    wall.scrollToTop()
    let jumped = wall.currentScrollY64
    wall.resizeSession?.settleRequested = true
    _ = wall.stepResizeReflow(st: st)
    try E2EProbeUtil.expect(wall.resizeSession == nil && abs(wall.currentScrollY64 - jumped) <= 0.5,
                            "panel completion restored the old scroll position after a jump to top")
    st.workbench.mode = .organize
    wall.setFrameSize(NSSize(width: 874, height: wall.bounds.height))
    wall.layoutSubtreeIfNeeded()
    _ = wall.stepResizeReflow(st: st)
    wall.setScrollY64(y)
    wall.resizeSession?.settleRequested = true
    _ = wall.stepResizeReflow(st: st)
    try E2EProbeUtil.expect(wall.resizeSession == nil && abs(wall.currentScrollY64 - y) <= 0.5,
                            "panel completion discarded a new scroll anchor")
    // No display link is running here. A final width still has to reach the model.
    for (mode, width) in [(WorkspaceMode.review, CGFloat(1080)), (.organize, 874)] {
        st.workbench.mode = mode
        wall.setFrameSize(NSSize(width: width, height: wall.bounds.height))
        wall.layoutSubtreeIfNeeded()
        let settled = await E2EProbeUtil.waitUntil(timeout: 1) {
            wall.resizeSession == nil && abs(st.viewportWidth - Float(width)) <= 0.5
        }
        try E2EProbeUtil.expect(settled, "workspace required another display tick to finish at \(width)")
    }
    st.setCardWidth(144)
    try E2EProbeUtil.expect(st.layoutHandle?.cols != initial.cols, "workspace prevented manual zoom")

    st.setLayoutMode(.grid)
    st.workbench.mode = .review
    try E2EProbeUtil.expect(st.layoutMode == .grid && !st.showInspector, "review replaced the active grid")
    st.workbench.mode = .browse
    try E2EProbeUtil.expect(!st.showInspector, "reversed the inspector before its first resize")
    wall.setFrameSize(NSSize(width: 1080, height: wall.bounds.height))
    wall.layoutSubtreeIfNeeded()
    st.workbench.mode = .organize
    wall.setFrameSize(NSSize(width: 1380, height: wall.bounds.height))
    wall.layoutSubtreeIfNeeded()
    wall.resizeSession?.settleRequested = true
    _ = wall.stepResizeReflow(st: st)
    let restored = await E2EProbeUtil.waitUntil(timeout: 2) {
        st.showInspector && st.workbench.sidebarVisible == true
    }
    try E2EProbeUtil.expect(restored && st.layoutMode == .grid, "interrupted review lost the last workspace's panels")

    var activity: [Bool] = []
    wall.onInteractionActivityChanged = { activity.append($0) }
    wall.notifyInteractionActivity(true)
    wall.notifyInteractionActivity(true)
    let resumed = await E2EProbeUtil.waitUntil(timeout: 2) {
        wall.notifyInteractionActivity(false) // unrelated redraws continue
        return !wall.isInteractionActive
    }
    try E2EProbeUtil.expect(resumed && activity == [true, false], "idle redraws kept the wall in interaction mode")
    wall.notifyInteractionActivity(true)
    wall.pauseForScopeExit()
    try E2EProbeUtil.expect(!wall.isInteractionActive && activity == [true, false, true, false],
                            "leaving the wall stranded the scheduler in interaction mode")
}

@MainActor
private func verifyWorkspaces(_ st: AppState) async throws {
    let lib = try E2EProbeUtil.unwrap(st.libHandle, "missing library")
    let key = st.workbench.libraryID
    try E2EProbeUtil.expect(!key.isEmpty && key == st.extendedMeta.currentLibraryKey, "workspace not bound")
    let qh = try E2EProbeUtil.unwrap(st.queryHandle, "missing query")
    let ids = try E2EProbeUtil.unwrap(OrderedItemIDs(st, library: lib).read(qh), "missing workspace IDs")
    try E2EProbeUtil.expect(ids.count == 20, "expected 20 assets, got \(ids.count)")
    let reader = OrderedItemIDs(library: lib, hidden: [])
    let sparse = [8, 2, 0].compactMap { qh.itemIdx(at: $0) }
    let ordered = [ids[8], ids[2], ids[0]]
    try E2EProbeUtil.expect(reader.read(indices: sparse) == ordered, "selection page reordered IDs")
    try E2EProbeUtil.expect(reader.read(indices: sparse + [UInt32.max]) == nil, "partial batch accepted")
    if let folder = sparse.compactMap({ lib.itemBrief(itemIdx: $0)?.folders.first }).first {
        let locked = OrderedItemIDs(library: lib, hidden: [folder], pipeline: st.mediaPipeline)
        try E2EProbeUtil.expect(locked.read(indices: sparse) == nil, "locked batch returned hidden items")
    }
    let previous = try E2EProbeUtil.unwrap(VisibleQuery(st), "missing visible query")
    st.setSelection(Set(ordered.compactMap { st.itemIndex(forItemId: $0) }), primary: st.itemIndex(forItemId: ids[2]))
    st.resizeWorkspace(to: 1440)
    st.workbench.mode = .organize
    st.showInspector = true
    st.workbench.inspectorWidth = 340
    st.resizeWorkspace(to: 980)
    try E2EProbeUtil.expect(!st.showInspector, "narrow layout did not collapse")
    st.resizeWorkspace(to: 1440)
    try E2EProbeUtil.expect(st.showInspector, "inspector not restored")
    st.workbench.mode = .deliver
    st.workbench.mode = .organize
    try E2EProbeUtil.expect(st.showInspector && st.workbench.inspectorWidth == 340 && Set(st.selectedItemIds()) == Set(ordered), "workspace lost selection or layout")
    let oldLens = st.lensState.activeLens
    st.setWorkspaceLens(.videoWall)
    let video = VideoLensFilters(aspect: .square1x1, duration: .micro, fps: .cinema24, resolution: .uhd4k,
                                 codec: .hevc, audio: .silent, watch: .frequent, hdr: true, log: true,
                                 alpha: true, bookmarks: true, transcript: true)
    st.videoLensState.filters = video
    let savedVideo = try JSONDecoder().decode(SavedQuerySnapshot.self, from: JSONEncoder().encode(SavedQuerySnapshot(st)))
    try E2EProbeUtil.expect(savedVideo.video == video && savedVideo.font == nil
        && st.activeFilterChipCount == video.queryTokens.count, "video query, counter and saved state diverged")
    try E2EProbeUtil.expect(!previous.isCurrent(in: st), "obsolete query still current after lens filter change")
    st.filters.minRating = 4
    st.filters.excludedTags = ["hero"]
    st.searchText = "studio"
    st.resetActiveFilters()
    st.runQueryAndLayout()
    try E2EProbeUtil.expect(st.activeFilterChipCount == 0 && !st.videoLensState.isAnyFilterActive
        && st.searchText == "studio", "clearing filters must reset video attributes and preserve search")
    st.setWorkspaceLens(.fontTryoutWall)
    let font = FontLensFilters(cjk: .sc, style: .serif, commercial: true)
    st.fontLensState.filters = font
    let savedFont = try JSONDecoder().decode(SavedQuerySnapshot.self, from: JSONEncoder().encode(SavedQuerySnapshot(st)))
    try E2EProbeUtil.expect(savedFont.font == font && savedFont.video == nil
        && st.activeFilterChipCount == font.queryTokens.count, "font query, counter and saved state diverged")
    st.resetActiveFilters()
    try E2EProbeUtil.expect(!st.fontLensState.hasActiveFontFilters, "clearing filters left font restrictions")
    st.setWorkspaceLens(oldLens)
    let options = st.displayOptions
    st.setLayoutMode(.list)
    st.displayOptions.groupBy = .rating
    st.displayOptions.gapX = 11
    st.displayOptions.cardWidth = 234
    st.displayOptions.enableAnimations = false
    st.searchDSL.cullAdvance = .rating
    st.searchDSL.showCullSessionBar = true
    st.searchDSL.stickyXRayOverlay = true
    let listLens = st.lensState.activeLens
    st.resetCanvasBrowsingOptions()
    try E2EProbeUtil.expect(st.layoutMode == .list && st.lensState.activeLens == listLens && st.displayOptions.groupBy == .rating
        && st.displayOptions.spacingPreset == nil && st.displayOptions.enableAnimations
        && st.searchDSL.cullAdvance == .off && !st.searchDSL.showCullSessionBar && !st.searchDSL.stickyXRayOverlay,
        "browsing reset changed layout or left culling preferences active")
    st.displayOptions.enableAnimations = false
    st.resetCanvasLayoutOptions()
    try E2EProbeUtil.expect(!st.isListCanvasActive && st.layoutMode == CanvasDisplayOptions().layoutMode
        && st.displayOptions.cardWidth == 234 && st.displayOptions.spacingPreset == .standard
        && st.displayOptions.groupBy == .none && !st.displayOptions.enableAnimations, "layout reset changed zoom or browsing settings")
    st.setWorkspaceLens(.audioStrip)
    st.resetCanvasLayoutOptions()
    try E2EProbeUtil.expect(st.lensState.activeLens == .audioStrip, "layout reset exited the audio lens")
    st.setLayoutMode(options.layoutMode)
    st.setWorkspaceLens(oldLens)
    st.updateDisplayOptions(options, relayout: true)
    let list = try E2EProbeUtil.unwrap(st.workbench.addList(name: "Pinned", ids: ordered + ordered), "list missing")
    try E2EProbeUtil.expect(list.assets.ids == ordered, "list reordered")
    let saved: [String: Any] = ["status": "error", "committed": true, "refreshFailed": true]
    try E2EProbeUtil.expect(FFIJSON.didCommit(saved) && !FFIJSON.isSuccess(saved)
        && !FFIJSON.didCommit(["status": "error"]), "commit and refresh are distinct")
    let captured = st.workbench.recordCapture(ordered + [""] + ordered, watched: true)
    let capture = try E2EProbeUtil.unwrap(st.workbench.receipts.first, "capture receipt missing")
    try E2EProbeUtil.expect(captured == ordered && capture.kind == .capture
        && capture.entries.compactMap(\.assetID) == ordered
        && capture.entries.allSatisfy { $0.title.isEmpty && $0.status == .success },
        "capture receipt retained names or lost the original request order")
    try E2EProbeUtil.expect(st.workspaceTitle(ordered[0]) != WorkText.t("unavailable")
        && st.workspaceTitle("absent-from-this-library") == WorkText.t("unavailable"), "capture title lookup")
    let receipt = TaskReceipt(libraryID: key, kind: .ingest, title: "Resume", entries: [
        TaskEntry(status: .success), TaskEntry(status: .running), TaskEntry(status: .failed)
    ])
    st.workbench.record(receipt)
    st.workbench.record(TaskReceipt(libraryID: "unrelated", kind: .ingest, title: "Other", entries: []))
    st.scope = .all
    st.searchText = "studio"
    st.filters.excludedTags = ["hero"]
    st.runQueryAndLayout()
    let before = try E2EProbeUtil.unwrap(st.queryHandle, "search missing")
    let old = try E2EProbeUtil.unwrap(OrderedItemIDs(st, library: lib).read(before), "missing search IDs")
    try E2EProbeUtil.expect(old.count == 8, "excluded hero should leave 8 items, got \(old.count)")
    let uri = try E2EProbeUtil.unwrap(VisualTrailStep.buildQueryAnchorURI(from: st), "anchor missing")
    try E2EProbeUtil.expect(uri == VisualTrailStep.buildQueryAnchorURI(from: st), "anchor must be deterministic")
    st.workbench.saveQuery(SavedQuerySnapshot(st, name: "Exclude hero", original: old))
    st.filters.clear()
    st.searchText = ""
    st.runQueryAndLayout()
    VisualTrailsStore.store(for: st).replayQueryStep(VisualTrailStep(trailId: "probe", anchorUri: uri), on: st)
    let after = try E2EProbeUtil.unwrap(st.queryHandle, "replay missing")
    try E2EProbeUtil.expect(st.filters.excludedTags == ["hero"] && OrderedItemIDs(st, library: lib).read(after) == old, "trail replay broadened")
    let comparison = await st.compareSavedQuery()
    try E2EProbeUtil.expect(comparison?.original == old && !st.smartFolderOmissions.isEmpty, "preflight ignored text")
    st.workbench.flush()
    try st.workRecordDB?.save(receipt, kind: "task", id: receipt.id)
    let restore = WorkspaceTaskStore()
    restore.bind(libraryID: key, storage: st.workRecordDB)
    _ = await E2EProbeUtil.waitUntil(timeout: 5) { !restore.loading }
    try E2EProbeUtil.expect(restore.lists.first?.assets.ids == ordered && restore.queries.first?.original == old, "resume failed")
    try E2EProbeUtil.expect(restore.receipts.first(where: { $0.id == receipt.id })?.entries.map(\.status) == [.success, .interrupted, .failed], "interrupted item lost")
    restore.bind(libraryID: "")
    restore.bind(libraryID: key, storage: st.workRecordDB)
    _ = await E2EProbeUtil.waitUntil(timeout: 5) { !restore.loading }
    try E2EProbeUtil.expect(restore.receipts.first(where: { $0.id == receipt.id })?.entries[1].status == .interrupted, "interruption not persisted")
    restore.sidebarVisible = false
    restore.sidebarWidth = 270
    restore.bind(libraryID: "unrelated")
    try E2EProbeUtil.expect(restore.sidebarVisible == nil && restore.sidebarWidth == nil, "new library inherited sidebar preferences")
    try E2EProbeUtil.expect(restore.lists.isEmpty && restore.queries.isEmpty && restore.receipts.isEmpty, "library isolation")
    VisualTrailsStore.store(for: st).replayQueryStep(VisualTrailStep(trailId: "probe", anchorUri: "trove://query?q=studio"), on: st)
    try E2EProbeUtil.expect(st.searchText == "studio" && st.filters.excludedTags.isEmpty, "legacy trail")
    st.searchText = ""
    st.filters.minRating = 4
    st.runQueryAndLayout()
    let simple = await st.compareSavedQuery()
    try E2EProbeUtil.expect(simple?.projected?.count == 4 && simple?.changed == false, "supported native conditions changed members")
    st.filters.clear()
    st.runQueryAndLayout()
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("Trove-retry-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let good = tmp.appendingPathComponent("a.png")
    let missing = tmp.appendingPathComponent("b.png")
    _ = writeStructuredSyntheticPNG(to: good, width: 64, height: 64, seed: 321)
    let result = await st.importController.importURLs([good, missing], appState: st, showToastOnComplete: false)
    let task = try E2EProbeUtil.unwrap(st.workbench.receipts.first(where: { $0.kind == .ingest }), "import receipt missing")
    try E2EProbeUtil.expect(result.imported == 1 && task.entries.count == 2 && task.entries.contains(where: {
        $0.status == .success && $0.source == good.standardizedFileURL.path
    }), "missing source in mixed import \(task.entries)")
    _ = writeStructuredSyntheticPNG(to: missing, width: 65, height: 64, seed: 322)
    st.retryIngest(task, entries: task.entries)
    let repaired = await E2EProbeUtil.waitUntil(timeout: 8.0) {
        st.workbench.receipts.first(where: { $0.id == task.id })?.entries.allSatisfy { $0.status == .success } == true
    }
    try E2EProbeUtil.expect(repaired && st.workbench.receipts.contains(where: {
        $0.entries.count == 1 && $0.entries.first?.source == missing.standardizedFileURL.path
    }), "single-file retry must not repeat successes")
    let didRename = await st.executeBatchRename(ids: ordered, request: BatchRenameRequest(prefix: "renamed_"))
    let renamed = try E2EProbeUtil.unwrap(st.workbench.receipts.first { $0.kind == .rename }, "missing rename details")
    try E2EProbeUtil.expect(didRename && renamed.entries.map(\.assetID) == ordered.map(Optional.some)
        && renamed.entries.allSatisfy { $0.status == .success }, "rename confirmation must match committed ids \(renamed.entries)")
    let movie = tmp.appendingPathComponent("film.mp4")
    let created = await E2EProbeUtil.writeSyntheticMP4(to: movie, width: 160, height: 96, frameCount: 90, fps: 30)
    try E2EProbeUtil.expect(created, "movie fixture")
    let film = await st.importController.importURLs([movie], appState: st, showToastOnComplete: false)
    let filmID = try E2EProbeUtil.unwrap(film.importedIds.first, "film import")
    st.exportMarkedClips(itemID: filmID, source: movie, ranges: [0.1...1.0, 1.5...2.6], preset: .passthrough, folder: tmp)
    let finished = await E2EProbeUtil.waitUntil(timeout: 12) {
        st.workbench.receipts.first(where: { $0.kind == .clip })?.isActive == false
    }
    let clips = try E2EProbeUtil.unwrap(st.workbench.receipts.first { $0.kind == .clip }, "clip receipt")
    let outputs = clips.entries.compactMap(\.output)
    try E2EProbeUtil.expect(finished && outputs.count == 2 && outputs.allSatisfy(DeliveryManifest.readable)
        && outputs[0].hasSuffix("001.mp4") && outputs[1].hasSuffix("002.mp4"), "multi-range export \(clips.entries)")
}

@MainActor
private func verifyWallPrefetch(_ wall: MetalWallHostView, layout: TroveLayoutHandle) throws {
    let top = 0.0
    let height = 160.0
    let old = wall.scrollVelocity
    defer {
        wall.scrollVelocity = old
        wall.pendingDecodePrefetch.removeAll()
    }
    wall.scrollVelocity = 4300
    func plan(cap: Int) -> [DecodeRequest] {
        wall.pendingDecodePrefetch.removeAll()
        wall.planScrollPrefetch(layout: layout, top: top, height: height, scale: 3, cell: 128, cap: cap) { _,_,_ in nil }
        return wall.pendingDecodePrefetch
    }
    let flick = plan(cap: 256)
    let settled = plan(cap: 2048)
    try E2EProbeUtil.expect(!flick.isEmpty && flick.allSatisfy { $0.bucketPx <= 256 }
        && settled.contains { $0.bucketPx > 256 }, "incorrect moving or resting prefetch resolution")
    let ids = Set(flick.map(\.itemIdx))
    var overlaps = false
    layout.forEachVisibleRectV4(minY: top, maxY: top + height) { _, rect in
        if ids.contains(rect.item_idx) { overlaps = true }
    }
    try E2EProbeUtil.expect(ids.count == flick.count && !overlaps, "repeated visible or predicted decode")
}

@MainActor
private func verifyIdleRecovery(_ st: AppState) async throws {
    let db = try E2EProbeUtil.unwrap(st.workbench.db, "missing recovery DB")
    let library = db.library
    let first = try E2EProbeUtil.unwrap(library.itemBrief(itemIdx: 0), "missing queue fixture")
    let second = try E2EProbeUtil.unwrap(library.itemBrief(itemIdx: 1), "missing queue fixture")
    let group = try E2EProbeUtil.unwrap(first.folders.first, "missing privacy fixture")
    let ids = [second.id, first.id]
    let allowed = try IdleIndexBatch.eligible(ids, db: db, blocked: [group])
    try E2EProbeUtil.expect(!allowed.contains(first.id), "restricted item persisted")
    let origin = BackgroundAIQueue()
    let receiver = BackgroundAIQueue()
    defer { origin.cancelAll(); receiver.cancelAll() }
    origin.pause()
    receiver.pause()
    receiver.isEnabled = true
    origin.enqueue(itemIds: [second.id, first.id, second.id, "missing"], appState: st)
    let concurrent = try await receiver.journal.interrupted(in: st)
    try E2EProbeUtil.expect(concurrent.isEmpty, "live queue claimed by peer")
    origin.resetForLibraryChange()
    let interrupted = try await receiver.journal.interrupted(in: st)
    try E2EProbeUtil.expect(interrupted.count == 1 && interrupted.first?.ids == ids,
                           "interrupted background scope lost, reordered or expanded")
    try await receiver.journal.recover(app: st, queue: receiver)
    let claimed = try await origin.journal.interrupted(in: st)
    try E2EProbeUtil.expect(claimed.isEmpty && receiver.pendingCount == 2 && receiver.isPaused,
                           "duplicate recovery or unwanted auto-resume")
    receiver.cancelAll()
    let cancelled = try await origin.journal.interrupted(in: st)
    try E2EProbeUtil.expect(cancelled.isEmpty, "cancelled background work resurrected")
    origin.journal.checkpoint(app: st, ids: [first.id], current: second.id, force: true, buffered: [second.id])
    origin.journal.detach()
    let buffered = try await receiver.journal.interrupted(in: st)
    try E2EProbeUtil.expect(buffered.count == 1 && buffered.first?.ids == ids, "uncommitted OCR lost or duplicated")
    try await receiver.journal.recover(app: st, queue: receiver)
    try E2EProbeUtil.expect(receiver.pendingCount == 2 && receiver.isPaused, "buffered OCR did not resume safely")
}
