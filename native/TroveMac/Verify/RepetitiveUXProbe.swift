#if TROVE_VERIFY
import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Suite: repetitive_ux

private struct RepetitiveUXCheck {
    let name: String
    let passed: Bool
    let detail: String
}

private struct RepetitiveUXComfortMetrics {
    let scenario: String
    let score: Int
    let maxScore: Int
    let checks: [RepetitiveUXCheck]
    let extra: [String: Any]

    init(
        scenario: String,
        checks: [(String, Bool, String)],
        extra: [String: Any] = [:]
    ) {
        self.scenario = scenario
        let items = checks.map { RepetitiveUXCheck(name: $0.0, passed: $0.1, detail: $0.2) }
        self.checks = items
        self.maxScore = 100
        let passedCount = items.reduce(0) { $0 + ($1.passed ? 1 : 0) }
        self.score = items.isEmpty ? 100 : Int((Double(passedCount) / Double(items.count) * 100.0).rounded())
        self.extra = extra
    }

    var allPassed: Bool {
        checks.allSatisfy(\.passed)
    }

    func toOutcome() -> ProbeCaseOutcome {
        let passedCount = checks.filter(\.passed).count
        let failedSummary = checks.filter { !$0.passed }.map { "\($0.name)(\($0.detail))" }.joined(separator: "; ")
        let detailText = allPassed
            ? "comfort=\(score)/\(maxScore) checks=\(passedCount)/\(checks.count) ALL_OK"
            : "comfort=\(score)/\(maxScore) checks=\(passedCount)/\(checks.count) FRICTION: \(failedSummary)"
        var m = extra
        m["comfort_score"] = score
        m["comfort_max"] = maxScore
        m["checks_passed"] = passedCount
        m["checks_total"] = checks.count
        m["checks"] = checks.map { ["name": $0.name, "passed": $0.passed, "detail": $0.detail] }
        return ProbeCaseOutcome(passed: allPassed, detail: detailText, metrics: m)
    }
}

@MainActor
private final class RepetitiveUXHarness {
    let appState: AppState
    let lib: TroveLibraryHandle
    let window: NSWindow
    let hostVC: NSHostingController<ContentView>

    private init(appState: AppState, lib: TroveLibraryHandle, window: NSWindow, hostVC: NSHostingController<ContentView>) {
        self.appState = appState
        self.lib = lib
        self.window = window
        self.hostVC = hostVC
    }

    static func mount(
        name: String,
        itemCount: Int,
        folderNames: [String] = ["Design", "Archive", "Hero"],
        tempRoot: URL,
        enableInspector: Bool = false
    ) async throws -> (harness: RepetitiveUXHarness, itemIds: [String], folderIds: [String: String]) {
        let dir = try E2EProbeUtil.makeTempDir(name, under: tempRoot)
        let libURL = dir.appendingPathComponent("\(name).trovelib", isDirectory: true)
        let (st, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, name: name)
        st.displayOptions.enableAnimations = false
        st.displayOptions.cardWidth = 220.0
        st.showInspector = enableInspector

        var paths: [String] = []
        paths.reserveCapacity(itemCount)
        for i in 0..<itemCount {
            let prefix = (i % 2 == 0) ? "hero" : "icon"
            let fileURL = dir.appendingPathComponent(String(format: "%@_%03d.png", prefix, i))
            let r = UInt8((40 + i * 17) % 240)
            let g = UInt8((70 + i * 29) % 240)
            let b = UInt8((110 + i * 43) % 240)
            try E2EProbeUtil.expect(
                E2EProbeUtil.writeSyntheticImage(to: fileURL, width: 96, height: 72 + (i % 4) * 18, r: r, g: g, b: b, type: .png),
                "writeSyntheticImage failed for item \(i)"
            )
            paths.append(fileURL.path)
        }
        let importedIds = E2EProbeUtil.importFiles(paths, into: st)
        try E2EProbeUtil.expect(importedIds.count == itemCount, "expected \(itemCount) imported items, got \(importedIds.count)")

        var folderMap: [String: String] = [:]
        for fname in folderNames {
            if let fid = E2EProbeUtil.createFolder(name: fname, in: st) {
                folderMap[fname] = fid
            }
        }
        st.runQueryAndLayout()

        return (try await present(st, lib: lib), importedIds, folderMap)
    }

    static func present(_ st: AppState, lib: TroveLibraryHandle) async throws -> RepetitiveUXHarness {
        let hostVC = NSHostingController(rootView: ContentView(appState: st))
        let win = E2EProbeUtil.makeOffscreenWindow(width: 1280, height: 800)
        win.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        win.toolbarStyle = .unified
        win.titlebarSeparatorStyle = .none
        win.contentViewController = hostVC
        win.orderBack(nil)

        let wallReady = await E2EProbeUtil.waitUntil(timeout: 5.0) {
            win.contentView?.layoutSubtreeIfNeeded()
            return st.wallView != nil && st.layoutHandle != nil && (st.wallView?.bounds.width ?? 0) > 200
        }
        try E2EProbeUtil.expect(wallReady, "ContentView offscreen wall did not initialize in time")
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.08)

        let harness = RepetitiveUXHarness(appState: st, lib: lib, window: win, hostVC: hostVC)
        harness.focusWall()
        return harness
    }

    var wall: MetalWallHostView? { appState.wallView }

    func focusWall() {
        if let doc = appState.wallView?.documentView {
            _ = window.makeFirstResponder(doc)
        }
    }

    func isCanvasFocused() -> Bool {
        guard let fr = window.firstResponder as? NSView else { return false }
        if let wall = appState.wallView {
            if fr === wall || fr === wall.documentView || fr.isDescendant(of: wall) {
                return true
            }
        }
        if let list = appState.listView {
            if fr === list || fr.isDescendant(of: list) {
                return true
            }
        }
        return false
    }

    func makeKeyEvent(
        chars: String,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = []
    ) -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: chars,
            charactersIgnoringModifiers: chars,
            isARepeat: false,
            keyCode: keyCode
        )
    }

    @discardableResult
    func waitForWriteRevision(from prevRev: UInt64, timeout: TimeInterval = 4.0) async -> Bool {
        let ok = await E2EProbeUtil.waitUntil(timeout: timeout, pollInterval: 0.015) {
            (appState.libHandle?.rev ?? prevRev) != prevRev
        }
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.03)
        return ok
    }

    func findToolbarSearchField() -> TroveBorderlessSearchInput.BorderlessField? {
        if let tb = window.toolbar {
            for item in tb.items {
                if let iv = item.view,
                   let tf = E2EProbeUtil.findSubviews(ofType: TroveBorderlessSearchInput.BorderlessField.self, in: iv).first
                {
                    return tf
                }
            }
        }
        if let root = window.contentView?.superview ?? window.contentView {
            return E2EProbeUtil.findSubviews(ofType: TroveBorderlessSearchInput.BorderlessField.self, in: root).first
        }
        return nil
    }

    func teardown() {
        appState.cancelPendingSearch()
        appState.wallView?.teardownForRemoval()
        appState.wallView = nil
        appState.listView?.teardownForRemoval()
        appState.listView = nil
        appState.ingestManager.shutdown()
        appState.libraryWatcher?.stop()
        window.orderOut(nil)
        window.contentViewController = nil
        window.close()
    }
}

// MARK: - Top-Level Suite & CLI Entry

@MainActor
func runRepetitiveUXProbeSuite(tempRoot: URL) async -> [E2ECaseResult] {
    var results: [E2ECaseResult] = []
    results.append(await runScenario1InboxTriageContinuity(tempRoot: tempRoot))
    results.append(await runScenario2LightboxCullingLoop(tempRoot: tempRoot))
    results.append(await runScenario3QuickJumpMRUAndRepeat(tempRoot: tempRoot))
    results.append(await runScenario4SearchFilterNavRoundtrip(tempRoot: tempRoot))
    results.append(await runScenario5InspectorContinuousEditing(tempRoot: tempRoot))
    results.append(await runScenario6CrossViewShortcutParity(tempRoot: tempRoot))
    results.append(await runScenario7ShelfCrossFolderWorkflow(tempRoot: tempRoot))
    results.append(await runScenario8UndoRedoScrollStability(tempRoot: tempRoot))
    results.append(await runScenario9MultiItemDrag(tempRoot: tempRoot))
    results.append(await runScenario10LargeDrag(tempRoot: tempRoot))
    return results
}

@MainActor
func runRepetitiveUXCLI(outPath: String?) async -> Int32 {
    let probeRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("trove_repux_\(ProcessInfo.processInfo.processIdentifier)_\(UUID().uuidString.prefix(8))", isDirectory: true)
    let isolatedStateDir = probeRoot.appendingPathComponent("state", isDirectory: true)
    try? FileManager.default.createDirectory(at: isolatedStateDir, withIntermediateDirectories: true)
    setenv("TROVE_STATE_DIR", isolatedStateDir.path, 1)

    E2EProbeUtil.ensureHeadlessAppKit()

    let t0 = CFAbsoluteTimeGetCurrent()
    let cases = await runRepetitiveUXProbeSuite(tempRoot: probeRoot)
    let totalMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
    let passedCount = cases.filter(\.passed).count
    let failedCount = cases.count - passedCount
    let allPassed = !cases.isEmpty && failedCount == 0

    let totalScore = cases.reduce(0) { $0 + (($1.metrics["comfort_score"] as? Int) ?? 0) }
    let maxScore = cases.reduce(0) { $0 + (($1.metrics["comfort_max"] as? Int) ?? 100) }
    let overallPct = maxScore > 0 ? Int((Double(totalScore) / Double(maxScore) * 100.0).rounded()) : 0

    let report: [String: Any] = [
        "passed": allPassed,
        "suite": "repetitive_ux",
        "overall_comfort_score": overallPct,
        "total_comfort_points": totalScore,
        "max_comfort_points": maxScore,
        "total": cases.count,
        "passed_count": passedCount,
        "failed_count": failedCount,
        "total_duration_ms": (totalMs * 1000.0).rounded() / 1000.0,
        "cases": cases.map { $0.toDict() },
    ]
    if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
        if let outPath, !outPath.isEmpty {
            let outURL = URL(fileURLWithPath: outPath)
            try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: outURL, options: .atomic)
        }
        if let text = String(data: data, encoding: .utf8) {
            print(text)
        }
    }
    if !allPassed {
        for c in cases where !c.passed {
            fputs("[FRICTION] \(c.suite)/\(c.name): \(c.detail)\n", stderr)
        }
    }
    try? FileManager.default.removeItem(at: probeRoot)
    return allPassed ? 0 : 1
}

// MARK: - Scenario 1: Inbox / Unfiled / Untagged / Delete Continuous Triage Continuity

@MainActor
private func runScenario1InboxTriageContinuity(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "repetitive_ux", name: "s1_inbox_triage_continuity") {
        let (h, _, folders) = try await RepetitiveUXHarness.mount(
            name: "s1_inbox",
            itemCount: 36,
            folderNames: ["Design", "Archive"],
            tempRoot: tempRoot
        )
        defer { h.teardown() }

        let st = h.appState
        let wall = try E2EProbeUtil.unwrap(h.wall, "wallView missing")
        let designFid = try E2EProbeUtil.unwrap(folders["Design"], "Design folder missing")

        var checks: [(String, Bool, String)] = []
        var latenciesMs: [Double] = []

        // 1A: `.inbox` 5x triage Pick (`P`) from slot pos 3 — selection must advance to slot 3 (zero ghost, zero jump to 0)
        st.setScope(.inbox)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.05)
        let startTotal1A = st.queryHandle?.total ?? 0
        guard startTotal1A >= 12, let startIdx = st.queryHandle?.itemIdx(at: 3) else {
            throw ProbeFailure("inbox has too few items: \(startTotal1A)")
        }
        st.setSelection([startIdx], primary: startIdx)
        h.focusWall()

        var inboxGhostCount = 0
        var inboxWrongPosCount = 0
        for _ in 0..<5 {
            guard let qhBefore = st.queryHandle,
                  let curPrimary = st.primarySelectedIndex,
                  let prevPos = qhBefore.pos(for: curPrimary)
            else {
                inboxGhostCount += 1
                break
            }
            let expectedNextIdx = qhBefore.itemIdx(at: prevPos + 1)
            let t0 = CFAbsoluteTimeGetCurrent()
            if let ev = h.makeKeyEvent(chars: "p", keyCode: 35) {
                _ = wall.handleKeyDown(ev)
            }
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.03)
            latenciesMs.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)

            guard let qhAfter = st.queryHandle,
                  let afterPrimary = st.primarySelectedIndex,
                  let afterPos = qhAfter.pos(for: afterPrimary)
            else {
                inboxGhostCount += 1
                continue
            }
            if afterPos != prevPos || (expectedNextIdx != nil && afterPrimary != expectedNextIdx) {
                inboxWrongPosCount += 1
            }
        }
        // Verify immediate Right arrow moves to slot 4 (not slot 0)
        let posBeforeArrow = st.primarySelectedIndex.flatMap { st.queryHandle?.pos(for: $0) }
        if let evRight = h.makeKeyEvent(chars: "", keyCode: 124) {
            _ = wall.handleKeyDown(evRight)
        }
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.02)
        let posAfterArrow = st.primarySelectedIndex.flatMap { st.queryHandle?.pos(for: $0) }
        let arrowFromSlotOK = (posBeforeArrow == 3 && posAfterArrow == 4)
        checks.append(("inbox_triage_no_ghost", inboxGhostCount == 0, "ghosts=\(inboxGhostCount)"))
        checks.append(("inbox_triage_advances_in_place", inboxWrongPosCount == 0 && arrowFromSlotOK, "wrongPos=\(inboxWrongPosCount) arrow=\(String(describing: posBeforeArrow))->\(String(describing: posAfterArrow))"))

        // 1B: `.inbox` 4x rating (`4`) — async write must also advance selection cleanly
        if let slot3 = st.queryHandle?.itemIdx(at: 3) {
            st.setSelection([slot3], primary: slot3)
        }
        var rateGhostCount = 0
        for _ in 0..<4 {
            guard let qhBefore = st.queryHandle,
                  let cur = st.primarySelectedIndex,
                  let prevPos = qhBefore.pos(for: cur)
            else {
                rateGhostCount += 1
                break
            }
            let expectedNext = qhBefore.itemIdx(at: prevPos + 1)
            let revBefore = st.libHandle?.rev ?? 0
            if let ev = h.makeKeyEvent(chars: "4", keyCode: 21) {
                _ = wall.handleKeyDown(ev)
            }
            _ = await h.waitForWriteRevision(from: revBefore)
            guard let qhAfter = st.queryHandle,
                  let afterPrimary = st.primarySelectedIndex,
                  qhAfter.pos(for: afterPrimary) == prevPos,
                  (expectedNext == nil || afterPrimary == expectedNext)
            else {
                rateGhostCount += 1
                continue
            }
        }
        checks.append(("inbox_rating_advances_in_place", rateGhostCount == 0, "rateGhostsOrMisaligned=\(rateGhostCount)"))

        // Repeat a full pass on one asset, leaving the live Inbox count independent of the pinned view.
        let pinned = try E2EProbeUtil.unwrap(st.primarySelectedIndex, "missing inbox selection")
        let pinnedID = try E2EProbeUtil.unwrap(h.lib.itemId(itemIdx: pinned), "missing inbox ID")
        let liveTotal = st.queryHandle?.total ?? 0
        await st.toggleInboxBatch()
        let beforeRating = h.lib.rev
        st.updateSelectedItems(spec: ["star": 4])
        _ = await h.waitForWriteRevision(from: beforeRating)
        st.setTriageForSelection(.pick)
        let beforeFiling = h.lib.rev
        st.addSelectedToFolder(folderId: designFid)
        _ = await h.waitForWriteRevision(from: beforeFiling)
        let brief = h.lib.itemBrief(itemIdx: pinned)
        let kept = st.primarySelectedIndex == pinned && st.queryHandle?.total == liveTotal
            && brief?.star == 4 && brief?.folders.contains(designFid) == true
            && st.extendedMeta.triageFlag(for: pinnedID) == .pick
        checks.append(("pinned_inbox_keeps_target", kept, "current=\(String(describing: st.primarySelectedIndex))"))
        await st.toggleInboxBatch()
        checks.append(("unpin_resumes_inbox", st.queryHandle?.total == liveTotal - 1
                       && st.queryHandle?.pos(for: pinned) == nil, "before=\(liveTotal)"))
        await st.toggleInboxBatch()

        // 1C: `.unfiled` 5x filing (`addSelectedToFolder`) from pos 4
        st.setScope(.unfiled)
        checks.append(("leaving_inbox_ends_batch", st.workbench.inboxBatch == nil, "scope=unfiled"))
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
        if let idx4 = st.queryHandle?.itemIdx(at: 4) {
            st.setSelection([idx4], primary: idx4)
        }
        var unfiledBreakCount = 0
        for _ in 0..<5 {
            guard let qhBefore = st.queryHandle,
                  let cur = st.primarySelectedIndex,
                  let prevPos = qhBefore.pos(for: cur)
            else {
                unfiledBreakCount += 1
                break
            }
            let expectedNext = qhBefore.itemIdx(at: prevPos + 1)
            let revBefore = st.libHandle?.rev ?? 0
            st.addSelectedToFolder(folderId: designFid)
            _ = await h.waitForWriteRevision(from: revBefore)
            guard let qhAfter = st.queryHandle,
                  let afterPrimary = st.primarySelectedIndex,
                  qhAfter.pos(for: afterPrimary) == prevPos,
                  (expectedNext == nil || afterPrimary == expectedNext)
            else {
                unfiledBreakCount += 1
                continue
            }
        }
        checks.append(("unfiled_filing_advances_in_place", unfiledBreakCount == 0, "breaks=\(unfiledBreakCount)"))

        // 1D: `.untagged` 5x tagging (`appendTags`) from pos 3
        st.setScope(.untagged)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
        if let idx3 = st.queryHandle?.itemIdx(at: 3) {
            st.setSelection([idx3], primary: idx3)
        }
        var untaggedBreakCount = 0
        for _ in 0..<5 {
            guard let qhBefore = st.queryHandle,
                  let cur = st.primarySelectedIndex,
                  let prevPos = qhBefore.pos(for: cur)
            else {
                untaggedBreakCount += 1
                break
            }
            let expectedNext = qhBefore.itemIdx(at: prevPos + 1)
            let revBefore = st.libHandle?.rev ?? 0
            st.appendTags(["ui-sprint"], toItemIds: st.selectedItemIds())
            _ = await h.waitForWriteRevision(from: revBefore)
            guard let qhAfter = st.queryHandle,
                  let afterPrimary = st.primarySelectedIndex,
                  qhAfter.pos(for: afterPrimary) == prevPos,
                  (expectedNext == nil || afterPrimary == expectedNext)
            else {
                untaggedBreakCount += 1
                continue
            }
        }
        checks.append(("untagged_tagging_advances_in_place", untaggedBreakCount == 0, "breaks=\(untaggedBreakCount)"))

        // 1E: `.all` 4x `⌘⌫` continuous delete from pos 5 + specific Trash toast with interactive Undo
        st.setScope(.all)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
        if let idx5 = st.queryHandle?.itemIdx(at: 5) {
            st.setSelection([idx5], primary: idx5)
        }
        var deleteEmptySelectionCount = 0
        var lastDeleteToast: InteractiveToastItem? = nil
        for _ in 0..<4 {
            guard let qhBefore = st.queryHandle,
                  let cur = st.primarySelectedIndex,
                  let prevPos = qhBefore.pos(for: cur)
            else {
                deleteEmptySelectionCount += 1
                break
            }
            let expectedNext = qhBefore.itemIdx(at: prevPos + 1)
            let revBefore = st.libHandle?.rev ?? 0
            if let ev = h.makeKeyEvent(chars: "\u{7F}", keyCode: 51, modifiers: .command) {
                _ = wall.handleKeyDown(ev)
            }
            _ = await h.waitForWriteRevision(from: revBefore)
            lastDeleteToast = st.toastHud.toastQueue.last
            guard let qhAfter = st.queryHandle,
                  let afterPrimary = st.primarySelectedIndex,
                  qhAfter.pos(for: afterPrimary) == prevPos,
                  (expectedNext == nil || afterPrimary == expectedNext)
            else {
                deleteEmptySelectionCount += 1
                continue
            }
        }
        let trashMsg = lastDeleteToast?.message ?? ""
        let trashToastClear = (trashMsg.contains("废纸篓") || trashMsg.lowercased().contains("trash")) && !trashMsg.hasPrefix("已更新")
        let trashToastHasUndo = (lastDeleteToast?.showsUndo == true) && (lastDeleteToast?.onUndo != nil)
        checks.append(("continuous_delete_advances_selection", deleteEmptySelectionCount == 0, "emptyOrMisaligned=\(deleteEmptySelectionCount)"))
        checks.append(("delete_toast_semantic_with_undo", trashToastClear && trashToastHasUndo, "msg='\(trashMsg)' showsUndo=\(lastDeleteToast?.showsUndo ?? false)"))

        let sortedLat = latenciesMs.sorted()
        return RepetitiveUXComfortMetrics(
            scenario: "s1_inbox_triage_continuity",
            checks: checks,
            extra: [
                "inbox_ghost_count": inboxGhostCount,
                "rate_ghost_count": rateGhostCount,
                "unfiled_break_count": unfiledBreakCount,
                "untagged_break_count": untaggedBreakCount,
                "delete_empty_sel_count": deleteEmptySelectionCount,
                "p95_ms": verifyPercentile(sortedLat, 0.95),
            ]
        ).toOutcome()
    }
}

// MARK: - Scenario 2: Lightbox High-Frequency Culling Loop

@MainActor
private func runScenario2LightboxCullingLoop(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "repetitive_ux", name: "s2_lightbox_culling_loop") {
        let (h, _, _) = try await RepetitiveUXHarness.mount(
            name: "s2_lightbox",
            itemCount: 20,
            folderNames: ["Selects", "Refs"],
            tempRoot: tempRoot
        )
        defer { h.teardown() }

        let st = h.appState
        var checks: [(String, Bool, String)] = []

        // 2A: In `.inbox`, open Lightbox at pos 2 with autoAdvance=true, triage P 4x
        st.searchDSL.shouldPersistPreferences = { false }
        st.searchDSL.cullAdvance = .flag
        st.setScope(.inbox)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
        guard let startIdx = st.queryHandle?.itemIdx(at: 2) else {
            throw ProbeFailure("inbox missing item at pos 2")
        }
        st.openLightbox(itemIdx: startIdx)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.12)

        var lbAutoAdvanceDeadEnds = 0
        for _ in 0..<4 {
            guard let curIdx = st.lightboxItemIdx,
                  let curId = st.libHandle?.itemId(itemIdx: curIdx)
            else {
                lbAutoAdvanceDeadEnds += 1
                break
            }
            // Simulate exact Lightbox P triage handler path
            st.setTriage(.pick, forItemIds: [curId])
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
            guard let afterIdx = st.lightboxItemIdx,
                  afterIdx != curIdx,
                  st.queryHandle?.pos(for: afterIdx) != nil
            else {
                lbAutoAdvanceDeadEnds += 1
                continue
            }
        }
        checks.append(("lightbox_inbox_triage_advances_cleanly", lbAutoAdvanceDeadEnds == 0, "deadEnds=\(lbAutoAdvanceDeadEnds) cur=\(String(describing: st.lightboxItemIdx))"))

        // 2B: In `.inbox`, rating `5` removes current item from `.inbox` — Lightbox MUST NOT get trapped on a ghost item (arrow keys must stay alive!)
        let curBeforeRate = try E2EProbeUtil.unwrap(st.lightboxItemIdx, "lightbox closed prematurely")
        let rateId = try E2EProbeUtil.unwrap(st.libHandle?.itemId(itemIdx: curBeforeRate), "missing id")
        let revBeforeRate = st.libHandle?.rev ?? 0
        st.updateItems(ids: [rateId], spec: ["star": 5])
        _ = await h.waitForWriteRevision(from: revBeforeRate)
        let lbAfterRate = st.lightboxItemIdx
        let stillInQueryAfterRate = lbAfterRate.flatMap { st.queryHandle?.pos(for: $0) } != nil
        let canStepAfterRate = st.canStepLightbox(1) || st.canStepLightbox(-1)
        checks.append(("lightbox_inbox_rate_no_ghost_trap", stillInQueryAfterRate && canStepAfterRate, "lbIdx=\(String(describing: lbAfterRate)) inQuery=\(stillInQueryAfterRate) canStep=\(canStepAfterRate)"))

        // 2C: Quick-File `M` while Lightbox is open (static 2D image)
        // Route directly to the offscreen window so SwiftUI receives its focused shortcut.
        let mEv = try E2EProbeUtil.unwrap(h.makeKeyEvent(chars: "m", keyCode: 46), "cannot synthesize M")
        h.window.sendEvent(mEv)
        let canOpenQuickFileInLightbox = await E2EProbeUtil.waitUntil(timeout: 1) {
            st.showQuickJump && st.quickJumpLaunchMode == .quickFileFolder
        }
        checks.append(("lightbox_supports_m_quick_file", canOpenQuickFileInLightbox,
                       "key=\(h.window.isKeyWindow) showQuickJump=\(st.showQuickJump) mode=\(st.quickJumpLaunchMode.rawValue)"))
        st.showQuickJump = false
        st.quickJumpLaunchMode = .standard

        // 2D: Lightbox delete on the LAST item in queue must step back cleanly to new last item after write completes
        st.closeLightbox()
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
        st.setScope(.all)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
        let totalAll = st.queryHandle?.total ?? 0
        let lastIdx = try E2EProbeUtil.unwrap(st.queryHandle?.itemIdx(at: totalAll - 1), "missing last item")
        let prevLastIdx = try E2EProbeUtil.unwrap(st.queryHandle?.itemIdx(at: totalAll - 2), "missing second-last item")
        st.openLightbox(itemIdx: lastIdx)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.08)

        let revBeforeDel = st.libHandle?.rev ?? 0
        st.moveSelectedToTrash()
        _ = await h.waitForWriteRevision(from: revBeforeDel)
        let lbAfterLastDel = st.lightboxItemIdx
        let lastDelOK = (lbAfterLastDel == prevLastIdx) && (st.queryHandle?.pos(for: prevLastIdx) != nil)
        checks.append(("lightbox_delete_last_item_steps_to_neighbor", lastDelOK, "expected=\(prevLastIdx) actual=\(String(describing: lbAfterLastDel))"))

        // 2E: Closing Lightbox restores firstResponder back to Wall canvas so immediate arrow keys work!
        _ = h.window.makeFirstResponder(nil)
        st.closeLightbox()
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.06)
        let focusReturnedAfterClose = h.isCanvasFocused()
        checks.append(("lightbox_close_restores_canvas_focus", focusReturnedAfterClose, "firstResponder=\(String(describing: h.window.firstResponder))"))

        return RepetitiveUXComfortMetrics(
            scenario: "s2_lightbox_culling_loop",
            checks: checks,
            extra: [
                "auto_advance_dead_ends": lbAutoAdvanceDeadEnds,
                "still_in_query_after_rate": stillInQueryAfterRate,
                "focus_returned_after_close": focusReturnedAfterClose,
            ]
        ).toOutcome()
    }
}

// MARK: - Scenario 3: QuickJump M/T Recency-First MRU, Focus Return & Repeat Last

@MainActor
private func runScenario3QuickJumpMRUAndRepeat(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "repetitive_ux", name: "s3_quickjump_mru_and_repeat") {
        let (h, _, folders) = try await RepetitiveUXHarness.mount(
            name: "s3_quickjump",
            itemCount: 16,
            folderNames: ["OldPopular", "TodaySprint", "ClientA"],
            tempRoot: tempRoot
        )
        defer { h.teardown() }

        let st = h.appState
        let oldFid = try E2EProbeUtil.unwrap(folders["OldPopular"], "OldPopular missing")
        let todayFid = try E2EProbeUtil.unwrap(folders["TodaySprint"], "TodaySprint missing")
        var checks: [(String, Bool, String)] = []

        // 3A: Seed OldPopular with 120 stale legacy uses, then file 1 item to TodaySprint RIGHT NOW.
        // Recency-first MRU must promote TodaySprint to #1 when pressing M next!
        st.quickJumpUseCounts["sel.f.\(oldFid)"] = 120
        if let idx0 = st.queryHandle?.itemIdx(at: 0) {
            st.setSelection([idx0], primary: idx0)
        }
        let revBefore = st.libHandle?.rev ?? 0
        st.addSelectedToFolder(folderId: todayFid)
        _ = await h.waitForWriteRevision(from: revBefore)

        // Accept the first result on a second asset. Sidebar labels do not establish the menu order.
        let next = try E2EProbeUtil.unwrap(st.queryHandle?.itemIdx(at: 1), "missing second asset")
        let nextID = try E2EProbeUtil.unwrap(h.lib.itemId(itemIdx: next), "missing second ID")
        st.setSelection([next], primary: next)
        st.openQuickJump(mode: .quickFileFolder)
        let folderFocused = await E2EProbeUtil.waitUntil(timeout: 2) { h.window.firstResponder is NSTextView }
        checks.append(("filing_field_focus", folderFocused, "firstResponder=\(String(describing: h.window.firstResponder))"))
        let enter = try E2EProbeUtil.unwrap(h.makeKeyEvent(chars: "\r", keyCode: 36), "cannot synthesize Return")
        h.window.sendEvent(enter)
        let firstFolderRankedIsToday = await E2EProbeUtil.waitUntil(timeout: 2) {
            E2EProbeUtil.itemBrief(id: nextID, in: st)?.folders.contains(todayFid) == true
        }
        let actual = E2EProbeUtil.itemBrief(id: nextID, in: st)?.folders ?? []
        checks.append(("quickjump_recency_beats_stale_count", firstFolderRankedIsToday,
                       "expected=\(todayFid) actual=\(actual) recent=\(st.quickJumpRecentOrder.first ?? "-") open=\(st.showQuickJump)"))

        let focusRestoredAfterQJ = await E2EProbeUtil.waitUntil(timeout: 2) { !st.showQuickJump && h.isCanvasFocused() }
        checks.append(("quickjump_dismiss_restores_canvas_focus", focusRestoredAfterQJ, "firstResponder=\(String(describing: h.window.firstResponder))"))

        // 3C: Repeat-last quick action (`⇧M` / `.` on wall) applies last folder to 5 scattered items with ZERO overlay re-opens
        var repeatSucceeded = 0
        if let wall = h.wall {
            for pos in [2, 5, 7, 9, 11] {
                guard let idx = st.queryHandle?.itemIdx(at: pos),
                      let iid = st.libHandle?.itemId(itemIdx: idx)
                else { continue }
                st.setSelection([idx], primary: idx)
                let rBefore = st.libHandle?.rev ?? 0
                if let dotEv = h.makeKeyEvent(chars: ".", keyCode: 47), wall.handleKeyDown(dotEv) {
                    _ = await h.waitForWriteRevision(from: rBefore)
                    if E2EProbeUtil.itemBrief(id: iid, in: st)?.folders.contains(todayFid) == true {
                        repeatSucceeded += 1
                    }
                }
            }
        }
        checks.append(("repeat_last_quick_action_5_items", repeatSucceeded == 5, "succeeded=\(repeatSucceeded)/5"))

        h.window.makeKey()
        st.openQuickJump(mode: .quickTag)
        let tagFocused = await E2EProbeUtil.waitUntil(timeout: 2) { h.window.firstResponder is NSTextView }
        checks.append(("tag_field_focus", tagFocused, "firstResponder=\(String(describing: h.window.firstResponder))"))
        let taggedID = try E2EProbeUtil.unwrap(st.selectedItemIds().first, "missing tag target")
        @MainActor func submit(_ text: String) async throws {
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.08)
            let input = try E2EProbeUtil.unwrap(h.makeKeyEvent(chars: text, keyCode: 0), "cannot synthesize text")
            h.window.sendEvent(input)
            let received = await E2EProbeUtil.waitUntil(timeout: 1) {
                (h.window.firstResponder as? NSTextView)?.string == text
            }
            try E2EProbeUtil.expect(received, "expected \(text), field=\((h.window.firstResponder as? NSTextView)?.string ?? "-") responder=\(String(describing: h.window.firstResponder)) open=\(st.showQuickJump) mode=\(st.quickJumpLaunchMode.rawValue)")
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.1)
            let submit = try E2EProbeUtil.unwrap(h.makeKeyEvent(chars: "\r", keyCode: 36), "cannot synthesize Return")
            h.window.sendEvent(submit)
        }
        try await submit("候选,逆光")
        let tagged = await E2EProbeUtil.waitUntil(timeout: 2) {
            let tags = E2EProbeUtil.itemBrief(id: taggedID, in: st)?.tags ?? []
            return tags.contains("候选") && tags.contains("逆光") && !st.showQuickJump
        }
        checks.append(("tag_return_only_tags", tagged && st.lightboxItemIdx == nil,
                       "open=\(st.showQuickJump) tags=\(E2EProbeUtil.itemBrief(id: taggedID, in: st)?.tags ?? [])"))
        try E2EProbeUtil.expect(!st.showQuickJump, "tag did not submit, field=\((h.window.firstResponder as? NSTextView)?.string ?? "-") key=\(h.window.isKeyWindow)")
        try E2EProbeUtil.expect(tagged, "tag result \(E2EProbeUtil.itemBrief(id: taggedID, in: st)?.tags ?? []) message=\(st.toastHud.toastMessage ?? "-")")

        st.setSelection([next], primary: next)
        st.openQuickJump(mode: .quickFileFolder)
        let reopened = await E2EProbeUtil.waitUntil(timeout: 2) { h.window.firstResponder is NSTextView }
        try E2EProbeUtil.expect(reopened, "reopen focus failed, open=\(st.showQuickJump) mode=\(st.quickJumpLaunchMode.rawValue) responder=\(String(describing: h.window.firstResponder))")
        try await submit("水岸新建")
        let filed = await E2EProbeUtil.waitUntil(timeout: 3) {
            guard let folder = st.flatFolders.first(where: { $0.name == "水岸新建" }),
                  let brief = E2EProbeUtil.itemBrief(id: nextID, in: st) else { return false }
            return Set(brief.folders) == [folder.id, todayFid]
        }
        checks.append(("create_and_file_keeps_membership", filed && st.lightboxItemIdx == nil,
                       "open=\(st.showQuickJump) folders=\(st.flatFolders.map(\.name)) membership=\(h.lib.itemBrief(itemIdx: next)?.folders ?? [])"))

        let last = try E2EProbeUtil.unwrap(st.queryHandle?.itemIdx(at: 3), "missing range end")
        st.setTriage(.pick, forItemIds: [nextID])
        st.setSelection([next, last], primary: last)
        st.createStackFromSelection()
        let lead = st.extendedMeta.stack(containing: nextID)?.leadItemId
        checks.append(("stack_uses_unique_pick", lead == nextID && st.primarySelectedIndex == next,
                       "lead=\(lead ?? "-") expected=\(nextID)"))

        let target = try E2EProbeUtil.unwrap(st.queryHandle?.itemIdx(at: 10), "lightbox target")
        let untouched = try E2EProbeUtil.unwrap(st.queryHandle?.itemIdx(at: 11), "other selection")
        let targetID = try E2EProbeUtil.unwrap(h.lib.itemId(itemIdx: target), "target ID")
        let untouchedID = try E2EProbeUtil.unwrap(h.lib.itemId(itemIdx: untouched), "untouched ID")
        let client = try E2EProbeUtil.unwrap(folders["ClientA"], "client folder")
        st.recordQuickJumpRecent(id: "sel.f.\(client)")
        st.setSelection([target, untouched], primary: untouched)
        st.openLightbox(itemIdx: target)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.08)
        st.openQuickJump(mode: .quickFileFolder, itemIdx: target)
        let ready = await E2EProbeUtil.waitUntil(timeout: 2) { h.window.firstResponder is NSTextView }
        if ready { h.window.sendEvent(enter) }
        let lightboxFiled = await E2EProbeUtil.waitUntil(timeout: 2) {
            E2EProbeUtil.itemBrief(id: targetID, in: st)?.folders.contains(client) == true
        }
        let extra = E2EProbeUtil.itemBrief(id: untouchedID, in: st)?.folders.contains(client) == true
        checks.append(("lightbox_file_only_current", lightboxFiled && !extra, "lightboxFiled=\(lightboxFiled) other=\(extra)"))
        checks.append(("lightbox_keeps_wall_selection", st.selectedItemIndices == [target, untouched]
            && st.review.lightboxIDs?.count == 2, "count=\(st.selectedItemIndices.count)"))
        st.lastRepeatableQuickAction = .addTags(["LightboxOnly"])
        let repeatedSingle = st.repeatLastQuickAction(itemID: targetID)
        let taggedSingle = await E2EProbeUtil.waitUntil(timeout: 3) {
            E2EProbeUtil.itemBrief(id: targetID, in: st)?.tags.contains("LightboxOnly") == true
        }
        checks.append(("lightbox_repeat_only_current", repeatedSingle && taggedSingle &&
            E2EProbeUtil.itemBrief(id: untouchedID, in: st)?.tags.contains("LightboxOnly") == false, "tagged current only"))
        st.closeLightbox()
        st.setSelection([target, untouched], primary: target)
        let repeatedGroup = st.repeatLastQuickAction()
        let taggedGroup = await E2EProbeUtil.waitUntil(timeout: 3) {
            E2EProbeUtil.itemBrief(id: untouchedID, in: st)?.tags.contains("LightboxOnly") == true
        }
        checks.append(("wall_repeat_whole_selection", repeatedGroup && taggedGroup &&
            st.sheetRouter.quickJumpItemID == nil, "wall action covers both targets"))

        return RepetitiveUXComfortMetrics(
            scenario: "s3_quickjump_mru_and_repeat",
            checks: checks,
            extra: [
                "recency_ranked_first": firstFolderRankedIsToday,
                "focus_restored_after_qj": focusRestoredAfterQJ,
                "repeat_succeeded": repeatSucceeded,
            ]
        ).toOutcome()
    }
}

// MARK: - Scenario 4: Search -> Canvas Drill-Down -> Filter -> Back/Forward Roundtrip

@MainActor
private func runScenario4SearchFilterNavRoundtrip(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "repetitive_ux", name: "s4_search_filter_nav_roundtrip") {
        let (h, ids, folders) = try await RepetitiveUXHarness.mount(
            name: "s4_search_nav",
            itemCount: 24,
            folderNames: ["FolderOne", "FolderTwo"],
            tempRoot: tempRoot
        )
        defer { h.teardown() }

        let st = h.appState
        let f1 = try E2EProbeUtil.unwrap(folders["FolderOne"], "FolderOne missing")
        let f2 = try E2EProbeUtil.unwrap(folders["FolderTwo"], "FolderTwo missing")
        var checks: [(String, Bool, String)] = []

        // Populate F1 and F2
        let r1 = st.libHandle?.rev ?? 0
        st.addItems(ids: Array(ids.prefix(12)), toFolder: f1)
        _ = await h.waitForWriteRevision(from: r1)
        let r2 = st.libHandle?.rev ?? 0
        st.addItems(ids: Array(ids.suffix(12)), toFolder: f2)
        _ = await h.waitForWriteRevision(from: r2)

        // 4A: Search submit (`Return`) moves focus to canvas AND selects first result if none selected
        st.clearSelection()
        let searchField = h.findToolbarSearchField()
        var submitFocusedCanvas = false
        var submitSelectedFirst = false
        if let field = searchField {
            _ = h.window.makeFirstResponder(field)
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
            st.searchText = "hero"
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
            if let ed = field.currentEditor() as? NSTextView, let del = field.delegate {
                _ = del.control?(field, textView: ed, doCommandBy: #selector(NSResponder.insertNewline(_:)))
            }
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.08)
            submitFocusedCanvas = h.isCanvasFocused()
            submitSelectedFirst = !st.selectedItemIndices.isEmpty
        }
        checks.append(("search_submit_focuses_canvas_and_selects", submitFocusedCanvas && submitSelectedFirst, "foundField=\(searchField != nil) canvasFocused=\(submitFocusedCanvas) hasSel=\(submitSelectedFirst)"))

        // 4B: Pressing Esc in empty search bar returns focus to canvas (NOT nil/NSWindow)
        var escFocusedCanvas = false
        if let field = searchField {
            st.searchText = ""
            st.showDSLAssistPopover = false
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
            _ = h.window.makeFirstResponder(field)
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
            if let ed = field.currentEditor() as? NSTextView, let del = field.delegate {
                _ = del.control?(field, textView: ed, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
            }
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.06)
            escFocusedCanvas = h.isCanvasFocused()
        }
        checks.append(("search_esc_restores_canvas_focus", escFocusedCanvas, "firstResponder=\(String(describing: h.window.firstResponder))"))

        // 4C: Back/Forward (`⌘[` / `⌘]`) restores scope AND previous selection!
        st.searchText = ""
        st.setScope(.folder(f1))
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.05)
        let rememberedIdx = try E2EProbeUtil.unwrap(st.queryHandle?.itemIdx(at: 4), "F1 missing item at pos 4")
        let rememberedId = try E2EProbeUtil.unwrap(st.libHandle?.itemId(itemIdx: rememberedIdx), "missing id")
        st.setSelection([rememberedIdx], primary: rememberedIdx)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.03)

        st.setScope(.folder(f2))
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.05)
        st.navBack()
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.06)

        let backScopeOK = (st.scope == .folder(f1))
        let backPrimaryId = st.primarySelectedIndex.flatMap { st.libHandle?.itemId(itemIdx: $0) }
        let backSelectionRestored = (backPrimaryId == rememberedId)
        checks.append(("nav_back_restores_selection", backScopeOK && backSelectionRestored, "scopeOK=\(backScopeOK) expected=\(rememberedId) actual=\(String(describing: backPrimaryId))"))

        // Drive real split-view changes and the history menu without manually setting
        // wall layout or focus between switches.
        let zoom = st.cardWidth
        for (mode, width) in [(WorkspaceMode.browse, 1330), (.organize, 1140), (.review, 940), (.deliver, 1170), (.browse, 1330)] {
            h.window.setContentSize(NSSize(width: CGFloat(width), height: 760))
            st.workbench.mode = mode
            h.window.contentView?.layoutSubtreeIfNeeded()
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.16)
            let liveId = st.primarySelectedIndex.flatMap { h.lib.itemId(itemIdx: $0) }
            checks.append(("workspace_\(mode.rawValue)_\(width)", liveId == rememberedId && st.cardWidth == zoom,
                           "primary=\(liveId ?? "-") zoom=\(st.cardWidth)"))
        }
        st.setScope(.people)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.08)
        let home = try E2EProbeUtil.unwrap(st.backHistoryEntries().first?.index, "asset history")
        st.navJump(to: home)
        let restored = await E2EProbeUtil.waitUntil(timeout: 3.0) { st.wallView != nil && st.primarySelectedIndex == rememberedIdx }
        checks.append(("people_history_jump", restored && st.scope == .folder(f1), "scope=\(st.scope)"))

        return RepetitiveUXComfortMetrics(
            scenario: "s4_search_filter_nav_roundtrip",
            checks: checks,
            extra: [
                "submit_focused_canvas": submitFocusedCanvas,
                "esc_focused_canvas": escFocusedCanvas,
                "nav_back_restored_selection": backSelectionRestored,
            ]
        ).toOutcome()
    }
}

// MARK: - Scenario 5: Inspector Continuous Editing (Zero Draft Loss, Zero Cross-Item Corruption)

@MainActor
private func runScenario5InspectorContinuousEditing(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "repetitive_ux", name: "s5_inspector_continuous_editing") {
        let (h, ids, _) = try await RepetitiveUXHarness.mount(
            name: "s5_inspector",
            itemCount: 6,
            folderNames: ["EditFolder"],
            tempRoot: tempRoot,
            enableInspector: true
        )
        defer { h.teardown() }

        let st = h.appState
        var checks: [(String, Bool, String)] = []

        // Seed distinct initial annotations & URLs on A (ids[0]) and B (ids[1])
        let rA = st.libHandle?.rev ?? 0
        st.updateItems(ids: [ids[0]], spec: ["annotation": "orig_A", "url": "https://a.example.com"])
        _ = await h.waitForWriteRevision(from: rA)
        let rB = st.libHandle?.rev ?? 0
        st.updateItems(ids: [ids[1]], spec: ["annotation": "orig_B", "url": "https://b.example.com"])
        _ = await h.waitForWriteRevision(from: rB)

        let idxA = try E2EProbeUtil.unwrap(st.itemIndex(forItemId: ids[0]), "idxA missing")
        let idxB = try E2EProbeUtil.unwrap(st.itemIndex(forItemId: ids[1]), "idxB missing")

        // Select A and wait for Inspector to load A
        st.setSelection([idxA], primary: idxA)
        let loadedA = await E2EProbeUtil.waitUntil(timeout: 3.0) {
            (st.inspector.selectedDetail?["id"] as? String) == ids[0]
        }
        try E2EProbeUtil.expect(loadedA, "Inspector did not load item A")
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.08)

        // Find the Annotation text view in Inspector (if materialized) and focus it
        let root = h.window.contentView
        let noteField: NSView? = root.flatMap { r in
            E2EProbeUtil.findSubviews(ofType: NSTextView.self, in: r).first {
                let lbl = $0.accessibilityLabel() ?? ""
                return lbl.contains("注释") || lbl.lowercased().contains("annotation")
            } ?? E2EProbeUtil.findSubviews(ofType: NSTextField.self, in: r).first {
                let lbl = $0.accessibilityLabel() ?? ""
                return lbl.contains("注释") || lbl.lowercased().contains("annotation")
            }
        }
        if let nf = noteField {
            _ = h.window.makeFirstResponder(nf)
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
        }

        // Simulate user editing A's annotation draft and URL draft, then IMMEDIATELY clicking B on the Wall!
        st.inspector.annotationDraft = "edited_for_A_only"
        st.inspector.urlDraft = "https://edited-a.example.com"
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.03)

        let revBeforeSwitch = st.libHandle?.rev ?? 0
        // Mirror exact WallDocumentView.mouseDown order: resign responder -> handleItemClick(B)
        if let doc = h.wall?.documentView {
            _ = h.window.makeFirstResponder(doc)
        }
        st.handleItemClick(itemIdx: idxB, command: false, shift: false)
        _ = await h.waitForWriteRevision(from: revBeforeSwitch, timeout: 1.5)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.15)

        let detA = E2EProbeUtil.itemDetail(id: ids[0], in: st)
        let detB = E2EProbeUtil.itemDetail(id: ids[1], in: st)
        let annA = (detA?["annotation"] as? String) ?? ""
        let annB = (detB?["annotation"] as? String) ?? ""
        let urlA = (detA?["url"] as? String) ?? ""
        let urlB = (detB?["url"] as? String) ?? ""

        let annASaved = (annA == "edited_for_A_only")
        let annBUnspoiled = (annB == "orig_B")
        let urlASaved = (urlA == "https://edited-a.example.com")
        let urlBUnspoiled = (urlB == "https://b.example.com")

        checks.append(("annotation_draft_saved_to_A_on_switch", annASaved, "annA='\(annA)'"))
        checks.append(("annotation_zero_cross_item_corruption_on_B", annBUnspoiled, "annB='\(annB)'"))
        checks.append(("url_draft_saved_to_A_on_switch", urlASaved, "urlA='\(urlA)'"))
        checks.append(("url_zero_cross_item_corruption_on_B", urlBUnspoiled, "urlB='\(urlB)'"))

        // A background metadata refresh for the same asset must not replace text still being typed.
        let readyB = await E2EProbeUtil.waitUntil(timeout: 2) { st.inspector.selectedItemIdx == idxB && st.inspector.selectedDetail != nil }
        try E2EProbeUtil.expect(readyB, "Inspector B not ready")
        st.inspector.annotationDraft = "B typing"
        st.inspector.urlDraft = "https://draft.example.com"
        st.loadPrimaryInspector(immediate: true)
        await st.inspectorLoadTask?.value
        checks.append(("same_item_refresh_keeps_dirty_fields", st.inspector.annotationDraft == "B typing"
            && st.inspector.urlDraft == "https://draft.example.com", "draft=\(st.inspector.annotationDraft)"))
        let lastRev = h.lib.rev
        st.clearSelection()
        _ = await h.waitForWriteRevision(from: lastRev, timeout: 1)
        let persistedB = E2EProbeUtil.itemDetail(id: ids[1], in: st)
        checks.append(("refreshed_draft_committed_on_exit", (persistedB?["annotation"] as? String) == "B typing"
            && (persistedB?["url"] as? String) == "https://draft.example.com", "committed on deselection"))

        return RepetitiveUXComfortMetrics(
            scenario: "s5_inspector_continuous_editing",
            checks: checks,
            extra: [
                "ann_a": annA,
                "ann_b": annB,
                "url_a": urlA,
                "url_b": urlB,
                "found_note_field": noteField != nil,
            ]
        ).toOutcome()
    }
}

// MARK: - Scenario 6: Cross-View Shortcut Parity & Misclick Guards

@MainActor
private func runScenario6CrossViewShortcutParity(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "repetitive_ux", name: "s6_cross_view_shortcut_parity") {
        let (h, ids, _) = try await RepetitiveUXHarness.mount(
            name: "s6_shortcuts",
            itemCount: 10,
            folderNames: ["Main"],
            tempRoot: tempRoot
        )
        defer { h.teardown() }

        let st = h.appState
        let wall = try E2EProbeUtil.unwrap(h.wall, "wallView missing")
        var checks: [(String, Bool, String)] = []

        let idx0 = try E2EProbeUtil.unwrap(st.queryHandle?.itemIdx(at: 0), "idx0 missing")
        st.setSelection([idx0], primary: idx0)

        // 6A: Esc exits Format Painter mode BEFORE clearing selection
        st.togglePainterSource(itemIdx: idx0)
        try E2EProbeUtil.expect(st.painterSourceItemIdx == idx0, "painter mode failed to activate")
        if let escEv = h.makeKeyEvent(chars: "\u{1B}", keyCode: 53) {
            _ = wall.handleKeyDown(escEv)
        }
        let painterExitedOnEsc = (st.painterSourceItemIdx == nil)
        let selectionKeptWhenExitingPainter = !st.selectedItemIndices.isEmpty
        checks.append(("esc_exits_format_painter", painterExitedOnEsc && selectionKeptWhenExitingPainter, "painter=\(String(describing: st.painterSourceItemIdx)) selCount=\(st.selectedItemIndices.count)"))
        st.painterSourceItemIdx = nil

        // 6B: Wall single-item `C` (Compare) and `N` (Survey) parity with List & Lightbox
        st.setSelection([idx0], primary: idx0)
        if let cEv = h.makeKeyEvent(chars: "c", keyCode: 8) {
            _ = wall.handleKeyDown(cEv)
        }
        let singleCompareOpened = (st.compareItemIndices?.count ?? 0) >= 2
        st.compareItemIndices = nil
        if let nEv = h.makeKeyEvent(chars: "n", keyCode: 45) {
            _ = wall.handleKeyDown(nEv)
        }
        let singleSurveyOpened = (st.surveyItemIndices?.count ?? 0) >= 2
        st.surveyItemIndices = nil
        checks.append(("wall_single_item_compare_and_survey_parity", singleCompareOpened && singleSurveyOpened, "compare=\(singleCompareOpened) survey=\(singleSurveyOpened)"))

        // 6C: `⌘1` / `⌘5` / `⌘0` must NOT be hijacked by wall keyDown to overwrite star ratings!
        let rZero = st.libHandle?.rev ?? 0
        st.updateItems(ids: [ids[0]], spec: ["star": 0])
        _ = await h.waitForWriteRevision(from: rZero)
        let idxCheck = try E2EProbeUtil.unwrap(st.itemIndex(forItemId: ids[0]), "idxCheck missing")
        st.setSelection([idxCheck], primary: idxCheck)
        var cmdDigitHandledByWall = false
        if let cmd5 = h.makeKeyEvent(chars: "5", keyCode: 23, modifiers: .command) {
            cmdDigitHandledByWall = wall.handleKeyDown(cmd5)
        }
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.10)
        let starAfterCmd5 = E2EProbeUtil.itemBrief(id: ids[0], in: st)?.star ?? 0
        checks.append(("cmd_digit_does_not_corrupt_star", !cmdDigitHandledByWall && starAfterCmd5 == 0, "handled=\(cmdDigitHandledByWall) star=\(starAfterCmd5)"))

        // 6D: Trash `⌘⌫` parity — Wall must NOT silently restore items in `.trash` (matches List & Lightbox)
        let rTrash = st.libHandle?.rev ?? 0
        st.updateItems(ids: [ids[1]], spec: ["isDeleted": true])
        _ = await h.waitForWriteRevision(from: rTrash)
        st.setScope(.trash)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
        let trashCountBefore = st.queryHandle?.total ?? 0
        if let tIdx = st.queryHandle?.itemIdx(at: 0) {
            st.setSelection([tIdx], primary: tIdx)
        }
        var trashCmdDelHandled = false
        if let cmdDel = h.makeKeyEvent(chars: "\u{7F}", keyCode: 51, modifiers: .command) {
            trashCmdDelHandled = wall.handleKeyDown(cmdDel)
        }
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.12)
        let trashCountAfter = st.queryHandle?.total ?? 0
        checks.append(("trash_cmd_delete_never_silently_restores", !trashCmdDelHandled && trashCountBefore == trashCountAfter, "handled=\(trashCmdDelHandled) before=\(trashCountBefore) after=\(trashCountAfter)"))

        return RepetitiveUXComfortMetrics(
            scenario: "s6_cross_view_shortcut_parity",
            checks: checks,
            extra: [
                "painter_exited_on_esc": painterExitedOnEsc,
                "single_compare_opened": singleCompareOpened,
                "cmd_digit_hijacked": cmdDigitHandledByWall,
                "trash_cmd_del_restored": trashCountBefore != trashCountAfter,
            ]
        ).toOutcome()
    }
}

// MARK: - Scenario 7: Cross-Folder Drop-Shelf Collection & Accidental Clear Undo

@MainActor
private func runScenario7ShelfCrossFolderWorkflow(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "repetitive_ux", name: "s7_shelf_cross_folder_workflow") {
        let (h, ids, folders) = try await RepetitiveUXHarness.mount(
            name: "s7_shelf",
            itemCount: 12,
            folderNames: ["F1", "F2", "F3"],
            tempRoot: tempRoot
        )
        defer { h.teardown() }

        let st = h.appState
        let f1 = try E2EProbeUtil.unwrap(folders["F1"], "F1 missing")
        let f2 = try E2EProbeUtil.unwrap(folders["F2"], "F2 missing")
        let f3 = try E2EProbeUtil.unwrap(folders["F3"], "F3 missing")
        var checks: [(String, Bool, String)] = []

        for (slice, fid) in [(Array(ids[0..<4]), f1), (Array(ids[4..<8]), f2), (Array(ids[8..<12]), f3)] {
            let r = st.libHandle?.rev ?? 0
            st.addItems(ids: slice, toFolder: fid)
            _ = await h.waitForWriteRevision(from: r)
        }

        // Collect 2 items from each folder via `B` (`toggleShelfForSelection`)
        for fid in [f1, f2, f3] {
            st.setScope(.folder(fid))
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
            if let a = st.queryHandle?.itemIdx(at: 0), let b = st.queryHandle?.itemIdx(at: 1) {
                st.setSelection([a, b], primary: a)
                st.toggleShelfForSelection()
            }
        }
        let collected = st.shelfItemIds
        try E2EProbeUtil.expect(collected.count == 6, "incomplete shelf fixture")
        checks.append(("shelf_collects_across_3_folders", collected.count == 6, "count=\(collected.count)"))

        // Accidental `clearShelf()` must provide an interactive Undo toast that restores all 6 items in exact order!
        st.clearShelf()
        let clearedOK = st.shelfItemIds.isEmpty
        let clearToast = st.toastHud.toastQueue.last
        let hasUndo = (clearToast?.showsUndo == true) && (clearToast?.onUndo != nil)
        if let undo = clearToast?.onUndo {
            undo()
        }
        let restoredExactOrder = (st.shelfItemIds == collected)
        checks.append(("shelf_clear_has_undo_and_restores_exact_order", clearedOK && hasUndo && restoredExactOrder, "cleared=\(clearedOK) hasUndo=\(hasUndo) restored=\(restoredExactOrder)"))

        st.reorderShelfItem(id: collected[0], before: collected[3])
        let right = [collected[1], collected[2], collected[0]] + Array(collected.dropFirst(3))
        checks.append(("shelf_forward_before", st.shelfItemIds == Array(right), "order=\(st.shelfItemIds)"))
        st.restoreShelfSnapshot(collected)
        st.reorderShelfItem(id: collected[0], before: collected[1])
        checks.append(("shelf_adjacent_no_op", st.shelfItemIds == collected, "order=\(st.shelfItemIds)"))
        st.restoreShelfSnapshot(collected)
        st.reorderShelfItem(id: collected[5], before: collected[0])
        checks.append(("shelf_backward_before", st.shelfItemIds == [collected[5]] + Array(collected.dropLast()), "order=\(st.shelfItemIds)"))
        st.clearShelf()
        let staleUndo = st.toastHud.toastQueue.last?.onUndo
        let newID = try E2EProbeUtil.unwrap(ids.first { !collected.contains($0) }, "no fresh item")
        st.addIdsToShelf([newID, newID])
        staleUndo?()
        checks.append(("shelf_undo_preserves_later_additions", st.shelfItemIds == [newID], "remaining=\(st.shelfItemIds.count)"))

        let board = MoodboardDoc(id: "s7-board", name: "Temporary", items: [])
        try E2EProbeUtil.expect(st.extendedMeta.upsertMoodboard(board), "cannot create board")
        let target = st.extendedMeta.addItemsToMoodboard([ids[0], ids[0], ids[1]], boardId: board.id)
        let saved = st.extendedMeta.doc.moodboards.first { $0.id == board.id }?.items.map(\.itemId) ?? []
        checks.append(("board_first_occurrence_only", target == board.id && saved == [ids[0], ids[1]], "members=\(saved.count)"))
        let before = st.extendedMeta.revision
        _ = st.extendedMeta.addItemsToMoodboard([ids[1]], boardId: board.id)
        checks.append(("board_repeated_add_no_write", before == st.extendedMeta.revision, "revision=\(before)->\(st.extendedMeta.revision)"))
        let lostTarget = st.addItemIdsToMoodboard([ids[2]], boardId: "deleted")
        let redirected = st.extendedMeta.doc.moodboards.contains { $0.items.contains { $0.itemId == ids[2] } }
        checks.append(("board_deleted_target_never_redirects", lostTarget == 0 && !redirected, "added=\(lostTarget) redirected=\(redirected)"))
        let singleRedirect = st.addMoodboardItem(ids[3], boardId: "deleted")
        checks.append(("board_deleted_single_target", !singleRedirect, "added=\(singleRedirect)"))

        st.setScope(.all)
        let pair = Array(ids.prefix(2))
        st.restoreShelfSnapshot(pair)
        let group = ExclusiveFolderGroup(id: "delivery", name: "Stage", folderIds: [f1, f2])
        try E2EProbeUtil.expect(st.extendedMeta.upsertExclusiveGroup(group), "exclusive folder group")
        var confirmed: [String]?
        let submitted = st.addItems(ids: pair, toFolder: f2, mode: .moveFromShelf) { confirmed = $0 }
        st.addIdsToShelf([ids[7]])
        let other = try E2EProbeUtil.unwrap(st.itemIndex(forItemId: ids[7]), "other asset unavailable")
        st.setSelection([other], primary: other)
        let finished = await E2EProbeUtil.waitUntil(timeout: 4) { confirmed != nil }
        let onlyTarget = pair.allSatisfy { E2EProbeUtil.itemBrief(id: $0, in: st)?.folders == [f2] }
        checks.append(("shelf_move_leaves_new_arrivals", submitted && finished && confirmed == pair && onlyTarget
            && st.shelfItemIds == [ids[7]] && st.primarySelectedIndex == other, "remaining=\(st.shelfItemIds.count)"))
        st.undoLast()
        let undone = await E2EProbeUtil.waitUntil(timeout: 4) {
            pair.allSatisfy { E2EProbeUtil.itemBrief(id: $0, in: st)?.folders == [f1] }
        }
        checks.append(("shelf_move_batch_undo", undone && st.shelfItemIds == [ids[7]], "undo restores both sources"))
        confirmed = nil
        _ = st.addItems(ids: pair, toFolder: f2) { confirmed = $0 }
        let switched = await E2EProbeUtil.waitUntil(timeout: 4) { confirmed == pair }
        checks.append(("exclusive_replaces_sibling", switched && pair.allSatisfy {
            E2EProbeUtil.itemBrief(id: $0, in: st)?.folders == [f2]
        }, "both assets in the new group only"))
        confirmed = nil
        _ = st.addItems(ids: pair, toFolder: f2) { confirmed = $0 }
        let reused = await E2EProbeUtil.waitUntil(timeout: 4) { confirmed == pair }
        checks.append(("already_present_confirms_members", reused && pair.allSatisfy {
            E2EProbeUtil.itemBrief(id: $0, in: st)?.folders == [f2]
        }, "idempotent filing"))
        let unchanged = st.toastHud.toastQueue.last
        checks.append(("repeat_filing_no_undo", unchanged?.showsUndo == false &&
            unchanged?.message == TroveL10n.f("toast.folder.already_filed", fallback: "%lld 项已在「%@」中，无需更改。", 2, "F2"),
            unchanged?.message ?? "missing receipt"))
        let mixed = pair + [ids[2]]
        confirmed = nil
        _ = st.addItems(ids: mixed, toFolder: f2) { confirmed = $0 }
        let mixedDone = await E2EProbeUtil.waitUntil(timeout: 4) { confirmed == mixed }
        let receipt = st.toastHud.toastQueue.last
        checks.append(("mixed_filing_counts_only_changes", mixedDone && receipt?.showsUndo == true &&
            receipt?.message == TroveL10n.f("toast.folder.filed_existing", fallback: "归档到「%@」时更新了 %lld 项，另有 %lld 项无需更改。", "F2", 1, 2),
            receipt?.message ?? "missing receipt"))
        st.undoLast()
        let mixedUndone = await E2EProbeUtil.waitUntil(timeout: 4) {
            E2EProbeUtil.itemBrief(id: ids[2], in: st)?.folders == [f1]
        }
        checks.append(("mixed_filing_undo_only_change", mixedUndone && pair.allSatisfy {
            E2EProbeUtil.itemBrief(id: $0, in: st)?.folders == [f2]
        }, "existing members remain in target"))
        return RepetitiveUXComfortMetrics(
            scenario: "s7_shelf_cross_folder_workflow",
            checks: checks,
            extra: [
                "collected_count": collected.count,
                "clear_has_undo": hasUndo,
                "restored_exact": restoredExactOrder,
            ]
        ).toOutcome()
    }
}

// MARK: - Scenario 8: Deep-Scroll Undo / Redo / Rename / Triage Anchor & Feedback Clarity

@MainActor
private func runScenario8UndoRedoScrollStability(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "repetitive_ux", name: "s8_undo_redo_scroll_stability") {
        let (h, _, _) = try await RepetitiveUXHarness.mount(
            name: "s8_scroll_undo",
            itemCount: 72,
            folderNames: ["BigPool"],
            tempRoot: tempRoot
        )
        defer { h.teardown() }

        let st = h.appState
        let wall = try E2EProbeUtil.unwrap(h.wall, "wallView missing")
        var checks: [(String, Bool, String)] = []

        // Force narrow-ish card width or compact rows so total height > 2000pt -> real deep scroll
        st.commitCardWidth(260.0)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.08)
        let docH = Float(wall.documentView.frame.height)
        let targetScrollY = max(450.0, min(docH - 850.0, docH * 0.50))
        wall.scrollToY(targetScrollY, smooth: false)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.06)
        let baseY = wall.currentScrollY

        // Pick an item visible near middle of viewport
        let midIdx: UInt32 = {
            if let lay = wall.activeLayout {
                for i in 0..<lay.count {
                    if let r = lay.rectV4(at: i), Float(r.y) >= baseY + 120.0 {
                        return r.item_idx
                    }
                }
            }
            return st.queryHandle?.itemIdx(at: 30) ?? 0
        }()
        let midId = try E2EProbeUtil.unwrap(st.libHandle?.itemId(itemIdx: midIdx), "missing midId")
        st.setSelection([midIdx], primary: midIdx)

        // 8A: Rename preserves scroll anchor
        let rRen = st.libHandle?.rev ?? 0
        st.renameItem(itemIdx: midIdx, newName: "renamed_anchor_probe")
        _ = await h.waitForWriteRevision(from: rRen)
        let driftAfterRename = abs(wall.currentScrollY - baseY)
        checks.append(("rename_preserves_scroll_anchor", driftAfterRename < 90.0, "drift=\(String(format: "%.1f", driftAfterRename))pt baseY=\(String(format: "%.1f", baseY))"))

        // 8B: Undo (`⌘Z`) preserves scroll anchor
        let rUndo = st.libHandle?.rev ?? 0
        st.undoLast()
        _ = await h.waitForWriteRevision(from: rUndo)
        let driftAfterUndo = abs(wall.currentScrollY - baseY)
        checks.append(("undo_preserves_scroll_anchor", driftAfterUndo < 90.0, "drift=\(String(format: "%.1f", driftAfterUndo))pt"))

        // 8C: Redo (`⇧⌘Z`) preserves scroll anchor
        let rRedo = st.libHandle?.rev ?? 0
        st.redoLast()
        _ = await h.waitForWriteRevision(from: rRedo)
        let driftAfterRedo = abs(wall.currentScrollY - baseY)
        checks.append(("redo_preserves_scroll_anchor", driftAfterRedo < 90.0, "drift=\(String(format: "%.1f", driftAfterRedo))pt"))

        // 8D: Triage Reject preserves scroll anchor AND offers one-click Undo toast that actually reverts triage!
        st.setTriage(.reject, forItemIds: [midId])
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.05)
        let driftAfterTriage = abs(wall.currentScrollY - baseY)
        let triageToast = st.toastHud.toastQueue.last
        let triageHasUndo = (triageToast?.showsUndo == true) && (triageToast?.onUndo != nil)
        if let undoFn = triageToast?.onUndo {
            undoFn()
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
        }
        let triageReverted = (st.extendedMeta.triageFlag(for: midId) == .none)
        checks.append(("triage_scroll_stable_and_undoable", driftAfterTriage < 90.0 && triageHasUndo && triageReverted, "drift=\(String(format: "%.1f", driftAfterTriage))pt hasUndo=\(triageHasUndo) reverted=\(triageReverted)"))

        // 8E: Star rating toast gives clear semantic feedback (e.g. mentions star/★/评分, NOT vague "已更新 1 项")
        let rStar = st.libHandle?.rev ?? 0
        st.updateSelectedItems(spec: ["star": 5])
        _ = await h.waitForWriteRevision(from: rStar)
        let starMsg = st.toastHud.toastQueue.last?.message ?? ""
        let starToastClear = (starMsg.contains("5") || starMsg.contains("★") || starMsg.contains("星")) && !starMsg.hasPrefix("已更新")
        checks.append(("rating_toast_is_semantically_clear", starToastClear, "msg='\(starMsg)'"))

        return RepetitiveUXComfortMetrics(
            scenario: "s8_undo_redo_scroll_stability",
            checks: checks,
            extra: [
                "doc_height": docH,
                "base_scroll_y": baseY,
                "drift_rename_pt": driftAfterRename,
                "drift_undo_pt": driftAfterUndo,
                "drift_redo_pt": driftAfterRedo,
                "drift_triage_pt": driftAfterTriage,
                "triage_undoable": triageHasUndo && triageReverted,
                "star_toast_msg": starMsg,
            ]
        ).toOutcome()
    }
}

// MARK: - Scenario 9: Multi-item drag from the wall to the sidebar and shelf

@MainActor
private func runScenario9MultiItemDrag(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "repetitive_ux", name: "s9_multi_item_drag") {
        let (h, imported, folders) = try await RepetitiveUXHarness.mount(
            name: "s9_drag", itemCount: 68, folderNames: ["Target", "Shelf"], tempRoot: tempRoot
        )
        defer { h.teardown() }
        let st = h.appState
        let wall = try E2EProbeUtil.unwrap(h.wall, "wallView missing")
        let doc = wall.documentView
        let folder = try E2EProbeUtil.unwrap(folders["Target"], "folder missing")
        var checks: [(String, Bool, String)] = []
        let indices = try (0..<5).map { try E2EProbeUtil.unwrap(st.queryHandle?.itemIdx(at: $0), "row missing") }
        let first = indices[0], lead = indices[1], last = indices[3]
        @MainActor func point(_ idx: UInt32) throws -> NSPoint {
            let rect = try E2EProbeUtil.unwrap(wall.activeLayout?.rectV4(for: idx), "card missing")
            return NSPoint(x: CGFloat(rect.x + rect.w / 2), y: rect.y + Double(rect.h) / 2)
        }
        @MainActor func event(_ type: NSEvent.EventType, _ idx: UInt32, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try E2EProbeUtil.unwrap(NSEvent.mouseEvent(
                with: type, location: doc.convert(try point(idx), to: nil), modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: h.window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
            ), "could not create mouse event")
        }
        @MainActor func click(_ idx: UInt32, _ flags: NSEvent.ModifierFlags = []) throws {
            doc.mouseDown(with: try event(.leftMouseDown, idx, flags))
            doc.mouseUp(with: try event(.leftMouseUp, idx, flags))
        }
        @MainActor func drag(_ idx: UInt32, _ flags: NSEvent.ModifierFlags = []) throws -> [NSPasteboardItem] {
            doc.mouseDown(with: try event(.leftMouseDown, idx, flags))
            var p = try point(idx)
            p.x += 12
            let items = wall.takeDragItems(at: p)
            doc.mouseUp(with: try event(.leftMouseUp, idx, flags))
            return try items.map { try E2EProbeUtil.unwrap($0.item as? NSPasteboardItem, "missing pasteboard item") }
        }
        func provider(_ data: Data, as format: UTType = AssetDrop.type) -> NSItemProvider {
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: format.identifier, visibility: .all) { finish in
                finish(data, nil)
                return nil
            }
            return provider
        }
        let type = TroveDragPasteboardType.itemId
        func unpackIDs(_ writers: [NSPasteboardItem]) -> [String] {
            writers.flatMap { $0.string(forType: type)?.components(separatedBy: "\n") ?? [] }
        }

        try click(first)
        try click(lead, .command)
        try click(last, .command)
        let selected: Set<UInt32> = [first, lead, last]
        try E2EProbeUtil.expect(st.selectedItemIndices == selected, "Command selection failed")
        let expected = Set(st.selectedItemIds())
        let items = try drag(lead)
        let ids = items.compactMap { $0.string(forType: type) }
        checks.append(("drag_non_primary", ids.count == selected.count && Set(ids) == expected
                       && ids.first == h.lib.itemId(itemIdx: lead) && st.selectedItemIndices == selected,
                       "selected=\(selected.count) dragged=\(ids.count)"))
        let urls = items.compactMap { $0.string(forType: .fileURL) }
        checks.append(("file_urls", Set(urls).count == selected.count, "files=\(urls.count)"))
        let commandItems = try drag(last, .command)
        checks.append(("command_drag", Set(commandItems.compactMap { $0.string(forType: type) }) == expected
                       && st.selectedItemIndices == selected, "items=\(commandItems.count)"))
        try click(last, .command)
        checks.append(("command_click_removes_one", st.selectedItemIndices == [first, lead], "selection=\(st.selectedItemIndices)"))

        doc.mouseDown(with: try event(.leftMouseDown, lead))
        var jitter = try point(lead)
        jitter.x += 2
        let smallMovement = wall.takeDragItems(at: jitter)
        checks.append(("hold_below_threshold", smallMovement.isEmpty && st.selectedItemIndices == [first, lead],
                       "selection=\(st.selectedItemIndices)"))
        doc.mouseUp(with: try event(.leftMouseUp, lead))
        checks.append(("plain_click_selects_one", st.selectedItemIndices == [lead], "selection=\(st.selectedItemIndices)"))
        try click(last, .shift)
        let rangeItems = try drag(lead)
        checks.append(("shift_range", rangeItems.count == 3 && st.selectedItemIndices == Set(indices[1...3]),
                       "items=\(rangeItems.count)"))
        let single = try drag(first)
        checks.append(("drag_outside_selection", single.count == 1 && st.selectedItemIndices == [first],
                       "items=\(single.count)"))
        st.selectAll()
        let all = try drag(last)
        let allIDs = unpackIDs(all)
        checks.append(("select_all_including_offscreen", allIDs.count == imported.count && Set(allIDs) == Set(imported),
                       "items=\(allIDs.count)"))
        let displayOrder = st.selectedItemIds()
        let draggedFirst = try E2EProbeUtil.unwrap(h.lib.itemId(itemIdx: last), "lead id")
        checks.append(("drag_preserves_display_order_after_lead", allIDs == [draggedFirst] + displayOrder.filter { $0 != draggedFirst },
                       "items=\(allIDs.count)"))
        doc.mouseDown(with: try event(.leftMouseDown, lead))
        st.clearSelection()
        doc.mouseUp(with: try event(.leftMouseUp, lead))
        checks.append(("release_after_cancel", st.selectedItemIndices.isEmpty, "selection=\(st.selectedItemIndices)"))

        // Feed the actual pasteboard bytes into the same provider loader used by the sidebar.
        let providers = try items.map { provider(try E2EProbeUtil.unwrap($0.data(forType: type), "missing item ID")) }
        var submitted: [[String]] = []
        let accepted = AssetDrop.receive(providers, in: st) { batch in
            submitted.append(batch)
            st.addItems(ids: batch, toFolder: folder)
        }
        st.setSelection([indices[4]], primary: indices[4])
        let filed = await E2EProbeUtil.waitUntil(timeout: 4) { st.summary.folderById[folder]?.count == expected.count }
        @MainActor func members() -> Set<String> {
            Set(imported.filter { E2EProbeUtil.itemBrief(id: $0, in: st)?.folders.contains(folder) == true })
        }
        let actual = members()
        checks.append(("folder_received_one_complete_batch", accepted && filed && submitted == [ids] && actual == expected,
                       "batches=\(submitted.count) filed=\(actual.count)"))
        let undone = filed ? await st.undoLastAsync() : false
        checks.append(("one_undo_clears_batch", undone && members().isEmpty, "undone=\(undone)"))

        let allProviders = try all.map { provider(try E2EProbeUtil.unwrap($0.data(forType: type), "missing item ID")) }
        let largeDrop = AssetDrop.receive(allProviders, in: st) { ids in
            st.addItems(ids: ids, toFolder: folder)
        }
        let complete = await E2EProbeUtil.waitUntil(timeout: 4) { st.summary.folderById[folder]?.count == imported.count }
        let allMembers = members()
        checks.append(("large_folder_drop", largeDrop && complete && allMembers == Set(imported), "filed=\(allMembers.count)"))

        let textIDs = provider(Data(ids.joined(separator: ", ").utf8), as: .plainText)
        let shelfDrop = AssetDrop.receive([textIDs] + providers, in: st, allowPlainText: true, perform: st.addIdsToShelf)
        let staged = await E2EProbeUtil.waitUntil(timeout: 2) { st.shelfItemIds == ids }
        checks.append(("shelf_batch_ignores_duplicates", shelfDrop && staged, "staged=\(st.shelfItemIds.count)"))

        // A compact drag has the same ordered IDs, including at the representation boundary.
        for size in [1, 2, 3, 63, 64, 65] {
            let rows = try (0..<size).map { try E2EProbeUtil.unwrap(st.queryHandle?.itemIdx(at: $0), "row missing") }
            st.setSelection(Set(rows), primary: first)
            let batch = try drag(first)
            let draggedIDs = unpackIDs(batch)
            checks.append(("drag_boundary_\(size)", draggedIDs == st.selectedItemIds(), "ids=\(draggedIDs.count)"))
        }

        let outgoing = try E2EProbeUtil.unwrap(wall.batchDrag, "missing file handoff")
        let fileBoard = NSPasteboard.withUniqueName()
        defer { fileBoard.releaseGlobally() }
        try E2EProbeUtil.expect(fileBoard.writeObjects([outgoing.pasteboardItem()]), "drag pasteboard failed")
        let localOnly = fileBoard.pasteboardItems?.allSatisfy { !$0.types.contains(.fileURL) } == true
        let handoffIDs = st.selectedItemIds()
        let pendingHandoff = try E2EProbeUtil.unwrap(
            AssetBatchDrag(indices: st.orderedSelectedIndices(), in: st), "pending handoff"
        )
        st.clearSelection()
        outgoing.offerFiles(to: fileBoard, in: st)
        outgoing.offerFiles(to: fileBoard, in: st)
        let dragFiles = (fileBoard.pasteboardItems ?? []).filter { $0.types.contains(.fileURL) }
        let paths = dragFiles.compactMap { $0.string(forType: .fileURL) }
        checks.append(("file_handoff_once", localOnly && unpackIDs(dragFiles) == handoffIDs
                       && Set(paths).count == handoffIDs.count, "files=\(paths.count)"))
        let returning = try (fileBoard.pasteboardItems ?? []).map {
            provider(try E2EProbeUtil.unwrap($0.data(forType: type), "missing ID on re-entry"))
        }
        var delivered: [String] = []
        _ = AssetDrop.receive(returning, in: st) { delivered = $0 }
        let reentered = await E2EProbeUtil.waitUntil(timeout: 2) { !delivered.isEmpty }
        checks.append(("return_to_window", reentered && delivered == handoffIDs, "ids=\(delivered.count)"))

        st.toastHud.dismissAllToasts()
        var partial = false
        let started = AssetDrop.receive(providers + [provider(Data([0xff]))], in: st) { _ in partial = true }
        let warned = await E2EProbeUtil.waitUntil(timeout: 2) { st.toastHud.toastQueue.last?.severity == .warning }
        checks.append(("failed_item_cancels_batch", started && warned && !partial, "warned=\(warned) partial=\(partial)"))

        let sourceURLs = [last, first, lead].compactMap { h.lib.originalPath(itemIdx: $0) }.map { URL(fileURLWithPath: $0) }
        let files = sourceURLs.map { provider($0.dataRepresentation, as: .fileURL) }
        var loaded: [URL] = []
        let acceptedFiles = AssetDrop.receiveFiles(files, in: st) { loaded = $0 }
        let allFiles = await E2EProbeUtil.waitUntil(timeout: 2) { loaded.count == 3 }
        checks.append(("file_batch_preserves_order", acceptedFiles && allFiles && loaded == sourceURLs, "loaded=\(loaded.count)"))
        let resolved = await FloatingMoodboardController.resolveExistingLibraryItemIds(
            for: sourceURLs + sourceURLs, libraryPath: st.libraryPath, lib: h.lib
        )
        checks.append(("library_paths_resolve_in_order", resolved.externalURLs.isEmpty &&
            resolved.matchedIds == [last, first, lead].compactMap { h.lib.itemId(itemIdx: $0) }, "resolved=\(resolved.matchedIds.count)"))
        st.toastHud.dismissAllToasts()
        let invalid = provider(Data("https://invalid.example/".utf8), as: .fileURL)
        var partialFiles = false
        _ = AssetDrop.receiveFiles(files + [invalid], in: st) { _ in partialFiles = true }
        let fileWarning = await E2EProbeUtil.waitUntil(timeout: 2) { st.toastHud.toastQueue.last?.severity == .warning }
        checks.append(("invalid_file_cancels_batch", fileWarning && !partialFiles, "warning=\(fileWarning)"))
        st.setSelection([last, first, lead], primary: last)
        st.handleItemClick(itemIdx: last, command: true, shift: false)
        checks.append(("command_deselect_follows_display_order", st.primarySelectedIndex == st.orderedSelectedIndices().first, "primary after removing lead"))

        // A shelf may mix photos and items that have no file to offer to Finder.
        let shelfFolder = try E2EProbeUtil.unwrap(folders["Shelf"], "shelf folder missing")
        let revision = h.lib.rev
        st.createVirtualAsset(kind: .markdownNote, name: "Notes", bodyText: "Drag this with the photos")
        _ = await h.waitForWriteRevision(from: revision)
        let note = try E2EProbeUtil.unwrap(Set(h.lib.allItemIds()).subtracting(imported).first, "note missing")
        st.addIdsToShelf([note])
        let source = ShelfBatchDragSourceRepresentable.BatchDragHostView()
        source.appState = st
        source.itemIds = st.shelfItemIds
        let mixed = source.makeDraggingItems(at: .zero).compactMap { $0.item as? NSPasteboardItem }
        let local = mixed.filter { $0.types.contains(.fileURL) }
        checks.append(("shelf_drag_preserves_non_file_items", mixed.compactMap { $0.string(forType: type) } == ids + [note]
                       && local.compactMap { $0.string(forType: type) } == ids, "items=\(mixed.count) files=\(local.count)"))
        let mixedProviders = try mixed.map { provider(try E2EProbeUtil.unwrap($0.data(forType: type), "missing shelf ID")) }
        let shelfFiling = AssetDrop.receive(mixedProviders, in: st) { st.addItems(ids: $0, toFolder: shelfFolder) }
        let mixedFiled = await E2EProbeUtil.waitUntil(timeout: 4) { st.summary.folderById[shelfFolder]?.count == ids.count + 1 }
        let allFiled = (ids + [note]).allSatisfy { E2EProbeUtil.itemBrief(id: $0, in: st)?.folders.contains(shelfFolder) == true }
        checks.append(("shelf_to_folder", shelfFiling && mixedFiled && allFiled, "allFiled=\(allFiled)"))
        // Keep the provider pending across a real library switch. The new library
        // has an empty shelf, exactly the value expected by the previous Undo.
        st.clearShelf()
        let oldUndo = try E2EProbeUtil.unwrap(st.toastHud.toastQueue.last?.onUndo, "missing shelf undo")
        let nextLibrary = tempRoot.appendingPathComponent("after-drop.trovelib")
        let created = TroveLibraryHandle.createManagedLibrary(path: nextLibrary.path, name: "New destination")
        try E2EProbeUtil.expect(created?["status"] as? String == "success", "second library")
        let delayed = NSItemProvider()
        let data = try E2EProbeUtil.unwrap(sourceURLs.first?.dataRepresentation, "file representation")
        let release = DispatchGroup()
        release.enter()
        delayed.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { finish in
            release.notify(queue: .main) { finish(data, nil) }
            return nil
        }
        var staleDelivery = false
        let requested = AssetDrop.receiveFiles([delayed], in: st) { _ in staleDelivery = true }
        st.openLibrary(path: nextLibrary.path)
        let switched = await E2EProbeUtil.waitUntil(timeout: 8) {
            st.libHandle != nil && st.libHandle !== h.lib && !st.isLoadingLibrary && !st.workbench.loading
        }
        release.leave()
        oldUndo()
        var freshDelivery: [URL] = []
        _ = AssetDrop.receiveFiles(files, in: st) { freshDelivery = $0 }
        let fresh = await E2EProbeUtil.waitUntil(timeout: 3) { freshDelivery == sourceURLs }
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.08)
        checks.append(("library_switch_ignores_old_drop", requested && switched && fresh && !staleDelivery,
                       "switched=\(switched) delivered=\(freshDelivery.count) stale=\(staleDelivery)"))
        fileBoard.clearContents()
        pendingHandoff.offerFiles(to: fileBoard, in: st)
        checks.append(("library_switch_blocks_old_files", switched && fileBoard.pasteboardItems?.isEmpty != false,
                       "files=\(fileBoard.pasteboardItems?.count ?? 0)"))
        checks.append(("library_switch_rejects_previous_shelf_undo", switched && st.shelfItemIds.isEmpty,
                       "remaining=\(st.shelfItemIds.count)"))
        return RepetitiveUXComfortMetrics(scenario: "s9_multi_item_drag", checks: checks).toOutcome()
    }
}

// MARK: - Scenario 10: Full-library drag, including offscreen cards

@MainActor
private func runScenario10LargeDrag(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "repetitive_ux", name: "s10_large_drag") {
        let count = 9_474
        let library = try E2EProbeUtil.makeTempManagedLib(under: tempRoot, name: "LargeDrag")
        let seed = """
        PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA fullfsync=OFF;
        PRAGMA checkpoint_fullfsync=OFF; PRAGMA busy_timeout=5000; PRAGMA foreign_keys=ON;
        WITH RECURSIVE photos(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM photos WHERE n<\(count))
        INSERT INTO assets(id,root_id,rel_path,name,ext,width,height,size_bytes,btime_ms,mtime_ms,file_mtime_ns)
        SELECT printf('T%012d',n),'managed',printf('aa/%d.jpg',n),printf('Photo %d',n),'jpg',
               1280,960,618000,1700000000000+n,1700000000000+n,1700000000000000000+n FROM photos;
        """
        let ok = E2EProbeUtil.sqliteExec(dbPath: library.appendingPathComponent("catalog.sqlite").path, sql: seed)
        try E2EProbeUtil.expect(ok, "failed to seed drag library")
        let (st, lib) = try await E2EProbeUtil.openManagedAppState(at: library)
        let folder = try E2EProbeUtil.unwrap(E2EProbeUtil.createFolder(name: "Target", in: st), "folder")
        st.displayOptions.enableAnimations = false
        st.showInspector = true
        st.runQueryAndLayout()
        let h = try await RepetitiveUXHarness.present(st, lib: lib)
        defer { h.teardown() }
        let wall = try E2EProbeUtil.unwrap(h.wall, "wall")
        let doc = wall.documentView
        st.selectAll()
        let ids = st.selectedItemIds()
        try E2EProbeUtil.expect(ids.count == count, "incomplete selection \(ids.count)")
        let lead = try E2EProbeUtil.unwrap(st.queryHandle?.itemIdx(at: 2), "lead")
        let rect = try E2EProbeUtil.unwrap(wall.activeLayout?.rectV4(for: lead), "rect")
        let origin = NSPoint(x: CGFloat(rect.x + rect.w / 2), y: rect.y + Double(rect.h) / 2)
        let event = try E2EProbeUtil.unwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: doc.convert(origin, to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: h.window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ), "mouse down")
        let t0 = CACurrentMediaTime()
        doc.mouseDown(with: event)
        let items = wall.takeDragItems(at: NSPoint(x: origin.x + 12, y: origin.y))
        let t1 = CACurrentMediaTime()
        let writers = items.compactMap { $0.item as? NSPasteboardItem }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        try E2EProbeUtil.expect(!writers.isEmpty && pasteboard.writeObjects(writers), "write drag pasteboard")
        let t2 = CACurrentMediaTime()
        let providers = try (pasteboard.pasteboardItems ?? []).map { item in
            let data = try E2EProbeUtil.unwrap(item.data(forType: TroveDragPasteboardType.itemId), "missing drag payload")
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: AssetDrop.type.identifier, visibility: .all) { finish in
                finish(data, nil)
                return nil
            }
            return provider
        }
        let t3 = CACurrentMediaTime()
        var received: [String] = []
        var deliveredAt = t3
        var submitted = 0
        let accepted = AssetDrop.receive(providers, in: st) { batch in
            deliveredAt = CACurrentMediaTime()
            received = batch
            submitted += 1
            st.addItems(ids: batch, toFolder: folder)
        }
        let t4 = CACurrentMediaTime()
        let complete = await E2EProbeUtil.waitUntil(timeout: 25) { st.summary.folderById[folder]?.count == count }
        let t5 = CACurrentMediaTime()
        let expected = [ids[2]] + ids.filter { $0 != ids[2] }
        var checks: [(String, Bool, String)] = []
        checks.append(("compact_drag", items.count == 1 && providers.count == 1 && writers.first?.types.contains(.fileURL) == false,
                       "writers=\(items.count) providers=\(providers.count)"))
        checks.append(("ordered_drag", received == expected, "items=\(received.count)"))
        checks.append(("exact_folder_members", accepted && submitted == 1 && complete &&
                       lib.runQueryV2(folder: folder)?.total == count, "batches=\(submitted) filed=\(complete)"))
        let undone = complete ? await st.undoLastAsync() : false
        checks.append(("single_undo", undone && lib.runQueryV2(folder: folder)?.total == 0, "undone=\(undone)"))
        let shelf = ShelfBatchDragSourceRepresentable.BatchDragHostView()
        shelf.appState = st
        shelf.itemIds = ids
        let staged = shelf.makeDraggingItems(at: .zero)
        let shelfPayload = (staged.first?.item as? NSPasteboardItem)?.string(forType: TroveDragPasteboardType.itemId)
        checks.append(("compact_shelf", staged.count == 1 && shelfPayload == ids.joined(separator: "\n"),
                       "writers=\(staged.count)"))

        // Exercise the actual NSTableView data sources, including offscreen rows.
        let list = NativeListTableHostView(appState: st)
        let audio = AudioWaveformStripHostView(appState: st)
        defer { list.teardownForRemoval(); audio.teardownForRemoval() }
        for (name, host) in [("list", list as NSView), ("audio", audio as NSView)] {
            host.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
            host.layoutSubtreeIfNeeded()
            let table = try E2EProbeUtil.unwrap(
                E2EProbeUtil.findSubviews(ofType: AssetDragTableView.self, in: host).first, name
            )
            table.reloadData()
            let rows = IndexSet(integersIn: 0..<count)
            let press = NSPoint(x: 48, y: table.rect(ofRow: 2).midY)
            let allowed = table.canDragRows(with: rows, at: press)
            let writers = rows.compactMap { table.dataSource?.tableView?(table, pasteboardWriterForRow: $0) as? NSPasteboardItem }
            let payload = writers.first?.string(forType: TroveDragPasteboardType.itemId)
            checks.append(("compact_\(name)", allowed && writers.count == 1 && payload == expected.joined(separator: "\n"),
                           "writers=\(writers.count)"))
        }

        let target = try E2EProbeUtil.unwrap(ids.last, "last photo")
        _ = st.addItems(ids: [target], toFolder: folder)
        let filed = await E2EProbeUtil.waitUntil(timeout: 4) { st.summary.folderById[folder]?.count == 1 }
        let locked = st.privacyVault.setFolderInVault(folder, inVault: true, lib: lib,
                                                       libraryKey: st.currentVaultLibraryKey, isReadOnly: false)
        checks.append(("locked_last_page", filed && locked && st.containsLockedItems(ids)
                       && !st.containsLockedItems(Array(ids.dropLast())), "locked=\(locked)"))
        return RepetitiveUXComfortMetrics(scenario: "s10_large_drag", checks: checks, extra: [
            "drag_items": items.count, "providers": providers.count, "prepare_ms": (t1 - t0) * 1000,
            "pasteboard_write_ms": (t2 - t1) * 1000, "pasteboard_read_ms": (t3 - t2) * 1000,
            "receive_start_ms": (t4 - t3) * 1000, "delivery_ms": (deliveredAt - t3) * 1000,
            "await_filing_ms": (t5 - t4) * 1000,
        ]).toOutcome()
    }
}
#endif
