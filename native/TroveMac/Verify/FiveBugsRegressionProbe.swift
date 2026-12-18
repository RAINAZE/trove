#if TROVE_VERIFY
import AppKit
import Combine
import CoreGraphics
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Suite: five_bugs (Regression Probes for Bug #1 HUD, Bug #2 IME, Bug #3 10k Cap, Issue #4a Palette, Issue #4b Face/Scheduler)

@MainActor
func runFiveBugsRegressionSuite(tempRoot: URL) async -> [E2ECaseResult] {
    var results: [E2ECaseResult] = []
    results.append(await runFiveBugsIMEMarkedTextAndWindowSafetyProbe())
    results.append(await runFiveBugsHudSingleSelectionProbe(tempRoot: tempRoot))
    results.append(await runFiveBugsSemanticCapAndBinaryProbe(tempRoot: tempRoot))
    results.append(await runFiveBugsApplePhotosPaletteProbe(tempRoot: tempRoot))
    results.append(await runFiveBugsFaceAntiPoisonAndSchedulerProbe())
    results.append(await runFiveBugsFacePortraitCropZeroStretchProbe())
    return results
}

@MainActor
func runFiveBugsRegressionCLI(outPath: String?) async -> Int32 {
    let probeRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("trove_five_bugs_\(ProcessInfo.processInfo.processIdentifier)_\(UUID().uuidString.prefix(8))", isDirectory: true)
    let isolatedStateDir = probeRoot.appendingPathComponent("state", isDirectory: true)
    try? FileManager.default.createDirectory(at: isolatedStateDir, withIntermediateDirectories: true)
    setenv("TROVE_STATE_DIR", isolatedStateDir.path, 1)

    E2EProbeUtil.ensureHeadlessAppKit()

    let t0 = CFAbsoluteTimeGetCurrent()
    let cases = await runFiveBugsRegressionSuite(tempRoot: probeRoot)
    let totalMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
    let passedCount = cases.filter(\.passed).count
    let failedCount = cases.count - passedCount
    let allPassed = !cases.isEmpty && failedCount == 0

    let report: [String: Any] = [
        "passed": allPassed,
        "suite": "five_bugs",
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
            fputs("[FAIL] \(c.suite)/\(c.name): \(c.detail)\n", stderr)
        }
    }
    try? FileManager.default.removeItem(at: probeRoot)
    return allPassed ? 0 : 1
}

// MARK: - 1. Bug #2: IME Marked Text, Focus Transitions & Window-Dealloc Safety

@MainActor
private final class FiveBugsIMEHostModel: ObservableObject {
    @Published var text: String = ""
    @Published var tick: Int = 0
    var focusEvents: [Bool] = []
    var submitCount: Int = 0
    var escapeCount: Int = 0
}

private struct FiveBugsIMEHostView: View {
    @ObservedObject var model: FiveBugsIMEHostModel

    var body: some View {
        VStack(spacing: 4) {
            TroveBorderlessSearchInput(
                text: $model.text,
                placeholder: "Search…",
                font: .systemFont(ofSize: 13),
                accessibilityLabelText: "IME Regression Input",
                onFocusChange: { focused in
                    model.focusEvents.append(focused)
                },
                onSubmit: {
                    model.submitCount += 1
                },
                onEscape: {
                    model.escapeCount += 1
                }
            )
            .frame(width: 240, height: 24)
            Text("\(model.tick)")
                .font(.caption2)
        }
        .padding(8)
    }
}

@MainActor
private func runFiveBugsIMEMarkedTextAndWindowSafetyProbe() async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "five_bugs", name: "bug2_ime_marked_text_and_window_safety") {
        var focusOnFirstResponder = false
        var markedNPreserved = false
        var committedNi = false
        var markedNiSPreserved = false
        var escNotSwallowedWhileMarked = false
        var externalClearWorked = false
        var blurWithoutTypingResetFocus = false
        var closedWindowDeallocated = false
        var directDeallocSurvived = false

        // Path A: Full IME marked-text + focus + close() dealloc lifecycle
        do {
            weak var weakWin: NSWindow? = nil
            let model = FiveBugsIMEHostModel()
            do {
                let win = NSWindow(
                    contentRect: NSRect(x: -5400, y: -5400, width: 320, height: 120),
                    styleMask: [.titled, .closable],
                    backing: .buffered,
                    defer: false
                )
                win.isReleasedWhenClosed = false
                weakWin = win

                let host = NSHostingView(rootView: FiveBugsIMEHostView(model: model))
                win.contentView = host
                win.orderBack(nil)
                host.layoutSubtreeIfNeeded()
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)

                let fields = E2EProbeUtil.findSubviews(ofType: TroveBorderlessSearchInput.BorderlessField.self, in: host)
                guard let field = fields.first else {
                    throw ProbeFailure("BorderlessField not found in NSHostingView")
                }

                // 1) makeFirstResponder updates focus BEFORE any keypress
                _ = win.makeFirstResponder(field)
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
                focusOnFirstResponder = (model.focusEvents.last == true)

                guard let editor = field.currentEditor() as? NSTextView else {
                    throw ProbeFailure("field.currentEditor() was nil after makeFirstResponder")
                }

                // 2) Start IME composition "n" on empty field, trigger SwiftUI updateNSView with text == ""
                editor.setMarkedText(
                    "n",
                    selectedRange: NSRange(location: 1, length: 0),
                    replacementRange: NSRange(location: NSNotFound, length: 0)
                )
                model.tick += 1
                host.layoutSubtreeIfNeeded()
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.03)
                markedNPreserved = editor.hasMarkedText() && editor.string == "n" && model.text.isEmpty

                // 3) Commit "你"
                editor.insertText("你", replacementRange: NSRange(location: NSNotFound, length: 0))
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.03)
                committedNi = !editor.hasMarkedText() && editor.string == "你" && model.text == "你"

                // 4) Start second syllable "s" -> editor has "你s", trigger SwiftUI updateNSView with text == "你"
                editor.setMarkedText(
                    "s",
                    selectedRange: NSRange(location: 1, length: 0),
                    replacementRange: NSRange(location: NSNotFound, length: 0)
                )
                model.tick += 1
                host.layoutSubtreeIfNeeded()
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.03)
                markedNiSPreserved = editor.hasMarkedText() && editor.string == "你s" && model.text == "你"

                // 5) Esc (cancelOperation:) must NOT be swallowed while hasMarkedText() == true
                if let delegate = field.delegate {
                    let handled = delegate.control?(
                        field,
                        textView: editor,
                        doCommandBy: #selector(NSResponder.cancelOperation(_:))
                    ) ?? true
                    escNotSwallowedWhileMarked = (!handled) && (model.escapeCount == 0)
                }

                // 6) External clear (`model.text = ""`) discards marked text cleanly
                model.text = ""
                host.layoutSubtreeIfNeeded()
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.03)
                let activeEd = field.currentEditor() as? NSTextView
                externalClearWorked = !(activeEd?.hasMarkedText() ?? false)
                    && field.stringValue.isEmpty
                    && (activeEd?.string.isEmpty ?? true)

                // 7) Focus & blur WITHOUT typing resets focus cleanly via firstResponder KVO
                _ = win.makeFirstResponder(nil)
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
                _ = win.makeFirstResponder(field)
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
                let refocused = (model.focusEvents.last == true)
                _ = win.makeFirstResponder(nil)
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
                blurWithoutTypingResetFocus = refocused && (model.focusEvents.last == false)

                // 8) Close window + post-close SwiftUI update must not crash or leak NSWindow
                win.close()
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.03)
                model.tick += 1
                host.layoutSubtreeIfNeeded()
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.03)
            }
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.06)
            closedWindowDeallocated = (weakWin == nil)
        }

        // Path B: Direct dealloc WITHOUT calling close() while focused
        do {
            weak var weakWin2: NSWindow? = nil
            let model2 = FiveBugsIMEHostModel()
            do {
                let win2 = NSWindow(
                    contentRect: NSRect(x: -5600, y: -5600, width: 320, height: 120),
                    styleMask: [.titled, .closable],
                    backing: .buffered,
                    defer: false
                )
                win2.isReleasedWhenClosed = false
                weakWin2 = win2

                let host2 = NSHostingView(rootView: FiveBugsIMEHostView(model: model2))
                win2.contentView = host2
                win2.orderBack(nil)
                host2.layoutSubtreeIfNeeded()
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.03)
                if let field2 = E2EProbeUtil.findSubviews(ofType: TroveBorderlessSearchInput.BorderlessField.self, in: host2).first {
                    _ = win2.makeFirstResponder(field2)
                }
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.03)
                win2.orderOut(nil)
            }
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.06)
            directDeallocSurvived = (weakWin2 == nil)
        }

        try E2EProbeUtil.expect(focusOnFirstResponder, "becomeFirstResponder did not notify focus before keypress")
        try E2EProbeUtil.expect(markedNPreserved, "updateNSView clobbered marked text 'n' when text==''")
        try E2EProbeUtil.expect(committedNi, "commit '你' did not sync cleanly")
        try E2EProbeUtil.expect(markedNiSPreserved, "updateNSView clobbered marked text '你s' when text=='你'")
        try E2EProbeUtil.expect(escNotSwallowedWhileMarked, "Esc was swallowed while IME hasMarkedText() == true")
        try E2EProbeUtil.expect(externalClearWorked, "external clear did not discard marked text and reset string")
        try E2EProbeUtil.expect(blurWithoutTypingResetFocus, "blur without typing did not reset focus to false")
        try E2EProbeUtil.expect(closedWindowDeallocated, "closed NSWindow with TroveBorderlessSearchInput leaked")
        try E2EProbeUtil.expect(directDeallocSurvived, "direct NSWindow dealloc with TroveBorderlessSearchInput leaked")

        return ProbeCaseOutcome(
            detail: "focus=OK markedN=OK commitNi=OK markedNiS=OK escPass=OK clear=OK blurNoType=OK winCloseDealloc=OK directDealloc=OK",
            metrics: [
                "focus_before_keypress": focusOnFirstResponder,
                "marked_n_preserved": markedNPreserved,
                "committed_ni": committedNi,
                "marked_nis_preserved": markedNiSPreserved,
                "esc_not_swallowed": escNotSwallowedWhileMarked,
                "external_clear": externalClearWorked,
                "blur_without_typing": blurWithoutTypingResetFocus,
                "closed_window_deallocated": closedWindowDeallocated,
                "direct_dealloc_survived": directDeallocSurvived,
            ]
        )
    }
}

// MARK: - 2. Bug #1: WallHudState Single-Selection Transitions & Zero Arrow-Scrub Churn

@MainActor
private func runFiveBugsHudSingleSelectionProbe(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "five_bugs", name: "bug1_hud_single_selection_state") {
        let dir = try E2EProbeUtil.makeTempDir("bug1_hud", under: tempRoot)
        let libURL = dir.appendingPathComponent("HudProbe.trovelib", isDirectory: true)
        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, name: "HudProbe")

        let imgA = dir.appendingPathComponent("a.png")
        let imgB = dir.appendingPathComponent("b.png")
        try E2EProbeUtil.expect(E2EProbeUtil.writeSyntheticImage(to: imgA, width: 64, height: 64, r: 220, g: 40, b: 40, type: .png), "write imgA failed")
        try E2EProbeUtil.expect(E2EProbeUtil.writeSyntheticImage(to: imgB, width: 64, height: 64, r: 40, g: 80, b: 220, type: .png), "write imgB failed")
        let imported = try await E2EProbeUtil.importFiles([imgA.path, imgB.path], into: appState)
        try E2EProbeUtil.expect(imported.count == 2, "expected 2 imported items, got \(imported.count)")

        appState.runQueryAndLayout()
        guard let idx0 = appState.itemIndex(forItemId: imported[0]),
              let idx1 = appState.itemIndex(forItemId: imported[1])
        else {
            throw ProbeFailure("failed to resolve item indices for imported items")
        }

        // State 0: empty selection
        appState.clearSelection()
        try E2EProbeUtil.expect(!appState.hudState.hasSelection, "0-sel: hasSelection must be false")
        try E2EProbeUtil.expect(!appState.hudState.hasBatchSelection, "0-sel: hasBatchSelection must be false")
        try E2EProbeUtil.expect(appState.hudState.selectedCount == 0, "0-sel: selectedCount must be 0")
        try E2EProbeUtil.expect(appState.hudState.primarySelectionStar == 0, "0-sel: star must be 0")
        try E2EProbeUtil.expect(appState.hudState.primarySelectionTriage == 0, "0-sel: triage must be 0")

        // State 1: single selection on idx0 (star=0, triage=0)
        appState.setSelection([idx0], primary: idx0)
        try E2EProbeUtil.expect(appState.hudState.hasSelection, "1-sel: hasSelection must be true")
        try E2EProbeUtil.expect(!appState.hudState.hasBatchSelection, "1-sel: hasBatchSelection must be false")
        try E2EProbeUtil.expect(appState.hudState.selectedCount == 1, "1-sel: selectedCount must be 1")
        try E2EProbeUtil.expect(appState.hudState.primarySelectionStar == 0, "1-sel(idx0): star must be 0")
        try E2EProbeUtil.expect(appState.hudState.primarySelectionTriage == 0, "1-sel(idx0): triage must be 0")

        // Arrow-scrub 1 -> 1 between two unrated/untriaged items must emit ZERO WallHudState invalidations
        var hudChangeCount = 0
        let cancellable = appState.hudState.objectWillChange.sink { _ in
            hudChangeCount += 1
        }
        appState.setSelection([idx1], primary: idx1)
        cancellable.cancel()
        try E2EProbeUtil.expect(hudChangeCount == 0, "1->1 arrow-scrub with identical star/triage emitted \(hudChangeCount) WallHudState invalidations (expected 0)")

        // Update star=4 and triage=.pick on idx1 and verify WallHudState reflects both
        _ = lib.updateItems(ids: [imported[1]], spec: ["star": 4], journalDir: appState.journalDir)
        appState.setTriage(.pick, forItemIds: [imported[1]])
        appState.syncHudState()
        try E2EProbeUtil.expect(appState.hudState.primarySelectionStar == 4, "1-sel(idx1): expected star=4, got \(appState.hudState.primarySelectionStar)")
        try E2EProbeUtil.expect(appState.hudState.primarySelectionTriage == TriageFlag.pick.rawValue, "1-sel(idx1): expected triage=.pick, got \(appState.hudState.primarySelectionTriage)")

        // State 2: multi-selection (idx0, idx1)
        appState.setSelection([idx0, idx1], primary: idx1)
        try E2EProbeUtil.expect(appState.hudState.hasSelection, "2-sel: hasSelection must be true")
        try E2EProbeUtil.expect(appState.hudState.hasBatchSelection, "2-sel: hasBatchSelection must be true")
        try E2EProbeUtil.expect(appState.hudState.selectedCount == 2, "2-sel: selectedCount must be 2")
        try E2EProbeUtil.expect(appState.hudState.primarySelectionStar == 0, "2-sel: single-item star resets to 0")
        try E2EProbeUtil.expect(appState.hudState.primarySelectionTriage == 0, "2-sel: single-item triage resets to 0")

        // State 2 -> 1 back to idx1
        appState.setSelection([idx1], primary: idx1)
        try E2EProbeUtil.expect(appState.hudState.hasSelection, "2->1: hasSelection must be true")
        try E2EProbeUtil.expect(!appState.hudState.hasBatchSelection, "2->1: hasBatchSelection must be false")
        try E2EProbeUtil.expect(appState.hudState.primarySelectionStar == 4, "2->1: star must restore to 4")
        try E2EProbeUtil.expect(appState.hudState.primarySelectionTriage == TriageFlag.pick.rawValue, "2->1: triage must restore to .pick")

        // State 1 -> 0
        appState.clearSelection()
        try E2EProbeUtil.expect(!appState.hudState.hasSelection, "1->0: hasSelection must be false")
        try E2EProbeUtil.expect(!appState.hudState.hasBatchSelection, "1->0: hasBatchSelection must be false")
        try E2EProbeUtil.expect(appState.hudState.selectedCount == 0, "1->0: selectedCount must be 0")
        try E2EProbeUtil.expect(appState.hudState.primarySelectionStar == 0, "1->0: star must reset to 0")
        try E2EProbeUtil.expect(appState.hudState.primarySelectionTriage == 0, "1->0: triage must reset to 0")

        return ProbeCaseOutcome(
            detail: "transitions 0->1->1(0 invalidations)->2->1->0 OK; star=4 triage=pick verified",
            metrics: [
                "arrow_scrub_invalidations": hudChangeCount,
            ]
        )
    }
}

// MARK: - 3. Bug #3: Semantic 10k Cap & #77 Binary Transfer Above 5,000

@MainActor
private func runFiveBugsSemanticCapAndBinaryProbe(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "five_bugs", name: "bug3_semantic_10k_cap_and_binary") {
        try E2EProbeUtil.expect(SemanticSensitivity.safetyCap == 10_000, "safetyCap != 10_000")
        try E2EProbeUtil.expect(SemanticSensitivity.strict.maxResults == 10_000, "strict.maxResults != 10_000")
        try E2EProbeUtil.expect(SemanticSensitivity.balanced.maxResults == 10_000, "balanced.maxResults != 10_000")
        try E2EProbeUtil.expect(SemanticSensitivity.broad.maxResults == 10_000, "broad.maxResults != 10_000")

        let dsl = SearchDSLStore()
        try E2EProbeUtil.expect(!dsl.isSemanticResultTruncated, "isSemanticResultTruncated should default false")
        dsl.isSemanticResultTruncated = true
        try E2EProbeUtil.expect(dsl.isSemanticResultTruncated, "isSemanticResultTruncated failed to toggle true")

        let ranked = try TroveVecIndexHandle.fuseRankedHits(
            keywords: ["A", "B", "C", "A"],
            semantic: [
                SemanticHit(id: "D", cosine: 0.91, probability: 0.98, matchedTimestampSeconds: 12.5),
                SemanticHit(id: "C", cosine: 0.78, probability: 0.65),
                SemanticHit(id: "D", cosine: 0.64, probability: 0.41, matchedTimestampSeconds: 83),
                SemanticHit(id: "E", cosine: 0.62, probability: 0.39)
            ], limit: 4
        )
        try E2EProbeUtil.expect(ranked.map(\.id) == ["C", "D", "A", "B"], "calibrated ranking changed")
        try E2EProbeUtil.expect(ranked[1].matchedTimestampSeconds == 12.5 && ranked[1].probability == 0.98,
                                "fusion lost the first video hit")
        let lexical = try TroveVecIndexHandle.fuseRankedHits(keywords: ["A", "B"], semantic: [], limit: 1)
        try E2EProbeUtil.expect(lexical.map(\.id) == ["A"], "keyword-only fusion failed")

        let vecDir = try E2EProbeUtil.makeTempDir("bug3_vec", under: tempRoot)
        let dim: Int = 16
        let n: Int = 5_600
        let handle = try E2EProbeUtil.unwrap(
            TroveVecIndexHandle(indexDir: vecDir.path, dim: UInt32(dim)),
            "failed to open TroveVecIndexHandle"
        )
        defer { handle.close() }

        var uids: [UInt64] = []
        uids.reserveCapacity(n)
        var flat: [Float] = []
        flat.reserveCapacity(n * dim)
        var qVec = [Float](repeating: 0, count: dim)
        qVec[0] = 1.0

        for i in 0..<n {
            uids.append(UInt64(i + 1))
            var v = [Float](repeating: 0, count: dim)
            var s = UInt64(i &+ 101) &* 6364136223846793005 &+ 1442695040888963407
            var normSq: Float = 0
            for d in 0..<dim {
                s = s &* 6364136223846793005 &+ 1442695040888963407
                let f = Float(Int32(bitPattern: UInt32(s >> 32))) / Float(Int32.max)
                let val = (d == 0) ? (0.8 + 0.15 * f) : (0.15 * f)
                v[d] = val
                normSq += val * val
            }
            let inv = 1.0 / max(1e-6, sqrt(normSq))
            for d in 0..<dim {
                flat.append(v[d] * inv)
            }
        }

        let upserted = handle.upsertBatch(itemUids: uids, vectorsFlat: flat)
        try E2EProbeUtil.expect(upserted == Int32(n), "upsertBatch returned \(upserted), expected \(n)")
        let compacted = handle.compact()
        try E2EProbeUtil.expect(compacted == Int32(n), "compact returned \(compacted), expected \(n)")

        let hits = handle.searchScopedBitmap(
            queryVec: qVec,
            scopeUids: nil,
            lexicalUids: nil,
            topK: 10_000,
            coarseK: 20_000,
            minScore: nil,
            rrfK: 60.0,
            vecWeight: 1.15,
            lexWeight: 0.85
        )
        try E2EProbeUtil.expect(hits.count == n, "#77 binary searchScopedBitmap returned \(hits.count) hits, expected full \(n) without 240/5000 truncation")

        return ProbeCaseOutcome(
            detail: "all 3 sensitivities == 10_000; #77 binary search returned \(hits.count)/\(n) hits",
            metrics: [
                "strict_cap": SemanticSensitivity.strict.maxResults,
                "balanced_cap": SemanticSensitivity.balanced.maxResults,
                "broad_cap": SemanticSensitivity.broad.maxResults,
                "binary_hits": hits.count,
            ]
        )
    }
}

// MARK: - 4. Issue #4a: Apple Photos Palette Extractor & Rust Round-Trip Color Query

private func makeSplitRedBlueCGImage(width: Int, height: Int, redFraction: Double) -> CGImage? {
    guard width > 0, height > 0 else { return nil }
    let splitX = max(1, min(width - 1, Int((Double(width) * redFraction).rounded())))
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let off = (y * width + x) * 4
            if x < splitX {
                rgba[off] = 230
                rgba[off + 1] = 32
                rgba[off + 2] = 32
                rgba[off + 3] = 255
            } else {
                rgba[off] = 24
                rgba[off + 1] = 72
                rgba[off + 2] = 230
                rgba[off + 3] = 255
            }
        }
    }
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    )
}

@MainActor
private func runFiveBugsApplePhotosPaletteProbe(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "five_bugs", name: "issue4a_apple_photos_palette_extractor") {
        // 1) Solid red CGImage
        let solidRed = try E2EProbeUtil.unwrap(
            E2EProbeUtil.makeSolidCGImage(width: 64, height: 64, r: 230, g: 32, b: 32),
            "failed to create solid red CGImage"
        )
        let redSwatches = ApplePhotosPaletteExtractor.extractPalette(from: solidRed)
        try E2EProbeUtil.expect(redSwatches.count == 1, "solid red expected 1 swatch, got \(redSwatches.count)")
        let s0 = redSwatches[0]
        try E2EProbeUtil.expect(
            abs(Int(s0.r) - 230) <= 2 && abs(Int(s0.g) - 32) <= 2 && abs(Int(s0.b) - 32) <= 2,
            "solid red RGB mismatch: (\(s0.r),\(s0.g),\(s0.b))"
        )
        try E2EProbeUtil.expect(s0.ratio >= 99.5 && s0.ratio <= 100.5, "solid red ratio \(s0.ratio) not ~100%")

        // 2) 60% red / 40% blue split CGImage (64x64 avoids fractional bilinear seam)
        let splitImg = try E2EProbeUtil.unwrap(
            makeSplitRedBlueCGImage(width: 64, height: 64, redFraction: 0.60),
            "failed to create split red/blue CGImage"
        )
        let splitSwatches = ApplePhotosPaletteExtractor.extractPalette(from: splitImg)
        try E2EProbeUtil.expect(splitSwatches.count == 2, "split image expected 2 swatches, got \(splitSwatches.count)")
        let ratioSum = splitSwatches.reduce(0.0) { $0 + $1.ratio }
        try E2EProbeUtil.expect(abs(ratioSum - 100.0) <= 0.5, "split ratio sum \(ratioSum) not ~100%")
        try E2EProbeUtil.expect(splitSwatches[0].r > 200 && splitSwatches[0].b < 60, "dominant swatch should be red, got \(splitSwatches[0])")
        try E2EProbeUtil.expect(splitSwatches[1].b > 200 && splitSwatches[1].r < 60, "secondary swatch should be blue, got \(splitSwatches[1])")
        try E2EProbeUtil.expect(splitSwatches[0].ratio > 55.0 && splitSwatches[0].ratio < 65.0, "red ratio \(splitSwatches[0].ratio) outside 55..65%")

        // 3) End-to-end Rust FFI round-trip via apple_photos_missing_palettes + apple_photos.set_palettes + color:#e62020
        let dir = try E2EProbeUtil.makeTempDir("issue4a_ap", under: tempRoot)
        let rootDir = dir.appendingPathComponent("ap_root", isDirectory: true)
        let stateDir = dir.appendingPathComponent("ap_state", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        var opts = InPlaceMountOptions()
        opts.name = "Apple 照片"
        opts.ignoreGlobs = ["**"]
        opts.fullScan = false
        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle.openInPlace(rootDir: rootDir.path, stateDir: stateDir.path, options: opts),
            "failed to open virtual Apple Photos in-place store"
        )

        let cfgRes = lib.workflowMutate(op: "apple_photos.configure", payload: ["name": "Apple 照片"])
        try E2EProbeUtil.expect((cfgRes?["status"] as? String) == "success", "apple_photos.configure failed")

        let nowMs: Int64 = 1_700_000_500_000
        let batchRes = lib.workflowMutate(op: "apple_photos.sync_batch", payload: [
            "items": [
                [
                    "id": "ap_red_1",
                    "localId": "UUID-RED-1/L0/001",
                    "name": "Red Card",
                    "ext": "heic",
                    "btimeMs": nowMs,
                    "mtimeMs": nowMs,
                ],
                [
                    "id": "ap_blue_1",
                    "localId": "UUID-BLUE-1/L0/001",
                    "name": "Blue Card",
                    "ext": "heic",
                    "btimeMs": nowMs + 1000,
                    "mtimeMs": nowMs + 1000,
                ],
            ]
        ])
        try E2EProbeUtil.expect((batchRes?["status"] as? String) == "success", "apple_photos.sync_batch failed")

        let missBefore = lib.workflowGet(section: "apple_photos_missing_palettes:10")
        let missBeforeCount = ((missBefore?["data"] as? [String: Any])?["missingCount"] as? NSNumber)?.intValue ?? -1
        try E2EProbeUtil.expect(missBeforeCount == 2, "expected missingCount==2 before backfill, got \(missBeforeCount)")

        let solidBlue = try E2EProbeUtil.unwrap(
            E2EProbeUtil.makeSolidCGImage(width: 64, height: 64, r: 24, g: 72, b: 230),
            "failed to create solid blue CGImage"
        )
        let redPayload = try E2EProbeUtil.unwrap(
            ApplePhotosPaletteExtractor.makeExtractedPayload(itemId: "ap_red_1", cgImage: solidRed),
            "red payload nil"
        )
        let bluePayload = try E2EProbeUtil.unwrap(
            ApplePhotosPaletteExtractor.makeExtractedPayload(itemId: "ap_blue_1", cgImage: solidBlue),
            "blue payload nil"
        )

        let setRes = lib.workflowMutate(
            op: "apple_photos.set_palettes",
            payload: ["items": [redPayload.toJSONDict(), bluePayload.toJSONDict()]]
        )
        try E2EProbeUtil.expect((setRes?["status"] as? String) == "success", "apple_photos.set_palettes failed")
        let updated = ((setRes?["data"] as? [String: Any])?["updated"] as? NSNumber)?.intValue ?? -1
        try E2EProbeUtil.expect(updated == 2, "expected updated==2, got \(updated)")

        let missAfter = lib.workflowGet(section: "apple_photos_missing_palettes:10")
        let missAfterCount = ((missAfter?["data"] as? [String: Any])?["missingCount"] as? NSNumber)?.intValue ?? -1
        try E2EProbeUtil.expect(missAfterCount == 0, "expected missingCount==0 after backfill, got \(missAfterCount)")

        let qRed = try E2EProbeUtil.unwrap(lib.runQueryV2(q: "color:#e62020"), "color query returned nil")
        try E2EProbeUtil.expect(qRed.total == 1, "color:#e62020 expected 1 hit after delta sync, got \(qRed.total)")

        return ProbeCaseOutcome(
            detail: "solidRed=(\(s0.r),\(s0.g),\(s0.b)) splitRatioSum=\(String(format: "%.2f", ratioSum))% ffiRoundTrip missing 2->0 colorMatch=1",
            metrics: [
                "solid_red_ratio": s0.ratio,
                "split_ratio_sum": ratioSum,
                "ffi_missing_before": missBeforeCount,
                "ffi_missing_after": missAfterCount,
                "color_query_hits": qRed.total,
            ]
        )
    }
}

// MARK: - 5. Issue #4b: Face Anti-Poisoning Outcome Semantics & Scheduler Default

@MainActor
private func runFiveBugsFaceAntiPoisonAndSchedulerProbe() async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "five_bugs", name: "issue4b_face_antipoison_and_scheduler") {
        let decodeFailed = FaceDetectionAligner.DetectOutcome(
            faces: [],
            embedError: nil,
            imageDecoded: false,
            isDegradedPreview: false
        )
        let decodedZeroFaces = FaceDetectionAligner.DetectOutcome(
            faces: [],
            embedError: nil
        )
        let degradedZeroFaces = FaceDetectionAligner.DetectOutcome(
            faces: [],
            embedError: nil,
            imageDecoded: true,
            isDegradedPreview: true
        )

        try E2EProbeUtil.expect(!decodeFailed.imageDecoded && !decodeFailed.isDegradedPreview, "decodeFailed flags incorrect")
        try E2EProbeUtil.expect(decodedZeroFaces.imageDecoded && !decodedZeroFaces.isDegradedPreview, "decodedZeroFaces defaults incorrect")
        try E2EProbeUtil.expect(degradedZeroFaces.imageDecoded && degradedZeroFaces.isDegradedPreview, "degradedZeroFaces flags incorrect")

        // Verify the anti-poisoning predicate separates true 0-face from decode failure / degraded 0-face
        let shouldPersistDecodeFailed = decodeFailed.imageDecoded && !(decodeFailed.isDegradedPreview && decodeFailed.faces.isEmpty)
        let shouldPersistDecodedZero = decodedZeroFaces.imageDecoded && !(decodedZeroFaces.isDegradedPreview && decodedZeroFaces.faces.isEmpty)
        let shouldPersistDegradedZero = degradedZeroFaces.imageDecoded && !(degradedZeroFaces.isDegradedPreview && degradedZeroFaces.faces.isEmpty)
        try E2EProbeUtil.expect(!shouldPersistDecodeFailed, "decode failure must NOT be persisted into FaceItemRecord cache")
        try E2EProbeUtil.expect(shouldPersistDecodedZero, "cleanly decoded 0-face image SHOULD be persisted")
        try E2EProbeUtil.expect(!shouldPersistDegradedZero, "degraded preview 0-face must NOT poison FaceItemRecord cache")

        try E2EProbeUtil.expect(FaceRecognitionEngine.SilentIndexOutcome.deferredNotReady != .skipped, "Face SilentIndexOutcome.deferredNotReady must be distinct from .skipped")
        try E2EProbeUtil.expect(SemanticSearchEngine.SilentIndexOutcome.deferredNotReady != .skipped, "Semantic SilentIndexOutcome.deferredNotReady must be distinct from .skipped")

        // Verify default autoEnqueueFace on fresh UserDefaults state is `true`
        let ud = UserDefaults.standard
        let newKey = "trove.ai.scheduler.autoEnqueueFace"
        let legacyKey = "trove.ai.bgQueue.autoFace"
        let savedNew = ud.object(forKey: newKey)
        let savedLegacy = ud.object(forKey: legacyKey)
        ud.removeObject(forKey: newKey)
        ud.removeObject(forKey: legacyKey)
        defer {
            if let savedNew { ud.set(savedNew, forKey: newKey) } else { ud.removeObject(forKey: newKey) }
            if let savedLegacy { ud.set(savedLegacy, forKey: legacyKey) } else { ud.removeObject(forKey: legacyKey) }
        }
        let freshScheduler = TroveBackgroundScheduler()
        try E2EProbeUtil.expect(
            freshScheduler.autoEnqueueFace == true,
            "fresh TroveBackgroundScheduler().autoEnqueueFace must default to true"
        )
        let freshQueue = BackgroundAIQueue(scheduler: freshScheduler)
        try E2EProbeUtil.expect(
            freshQueue.autoFaceEnabled == true,
            "fresh BackgroundAIQueue.autoFaceEnabled must default to true"
        )

        return ProbeCaseOutcome(
            detail: "anti-poisoning predicates OK; deferredNotReady distinct; fresh autoEnqueueFace=true & autoFaceEnabled=true OK",
            metrics: [
                "persist_decode_failed": shouldPersistDecodeFailed,
                "persist_decoded_zero": shouldPersistDecodedZero,
                "persist_degraded_zero": shouldPersistDegradedZero,
                "fresh_scheduler_auto_face": freshScheduler.autoEnqueueFace,
                "fresh_queue_auto_face": freshQueue.autoFaceEnabled,
            ]
        )
    }
}

// MARK: - 6. Face Portrait Avatar Crop: Zero Edge Stretching & Smart Centering

@MainActor
private func runFiveBugsFacePortraitCropZeroStretchProbe() async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "five_bugs", name: "face_portrait_crop_zero_stretch") {
        func assertInBounds(_ r: CGRect, w: Int, h: Int, label: String) throws {
            try E2EProbeUtil.expect(r.width > 0 && abs(r.width - r.height) < 1e-6, "\(label): crop must be square (got \(r))")
            try E2EProbeUtil.expect(r.minX >= -1e-6 && r.minY >= -1e-6, "\(label): crop min out of bounds (\(r))")
            try E2EProbeUtil.expect(r.maxX <= Double(w) + 1e-6 && r.maxY <= Double(h) + 1e-6, "\(label): crop max out of bounds for \(w)x\(h) (\(r))")
        }

        // 1. Well-centered face preserves ideal 1.65x headroom framing identically.
        let rCentered = FaceDetectionAligner.computePortraitCropRect(width: 1000, height: 1500, x1: 350, y1: 300, x2: 650, y2: 600)
        try assertInBounds(rCentered, w: 1000, h: 1500, label: "well_centered")
        try E2EProbeUtil.expect(abs(rCentered.width - 495.0) < 0.01, "well_centered should keep 1.65x side=495, got \(rCentered.width)")
        try E2EProbeUtil.expect(abs(rCentered.midX - 500.0) < 0.01 && abs(rCentered.midY - 438.0) < 0.01, "well_centered center mismatch: \(rCentered)")
        try E2EProbeUtil.expect(
            !FaceDetectionAligner.legacyPortraitCropExceededBounds(width: 1000, height: 1500, x1: 350, y1: 300, x2: 650, y2: 600),
            "well_centered should NOT be flagged by legacyPortraitCropExceededBounds"
        )

        // 2. Near-top-edge portrait that CAN stay 100% centered by tightening zoom smoothly without stretching.
        let rTightCenter = FaceDetectionAligner.computePortraitCropRect(width: 800, height: 1000, x1: 250, y1: 70, x2: 550, y2: 370)
        try assertInBounds(rTightCenter, w: 800, h: 1000, label: "near_top_centerable")
        try E2EProbeUtil.expect(abs(rTightCenter.minY) < 0.01, "near_top_centerable should align top to 0, got \(rTightCenter.minY)")
        try E2EProbeUtil.expect(abs(rTightCenter.width - 440.0) < 0.01, "near_top_centerable should tighten side to 440, got \(rTightCenter.width)")
        try E2EProbeUtil.expect(abs(rTightCenter.midX - 400.0) < 0.01 && abs(rTightCenter.midY - 220.0) < 0.01, "near_top_centerable must stay centered at (400,220), got (\(rTightCenter.midX),\(rTightCenter.midY))")
        try E2EProbeUtil.expect(
            FaceDetectionAligner.legacyPortraitCropExceededBounds(width: 800, height: 1000, x1: 250, y1: 70, x2: 550, y2: 370),
            "near_top_centerable must be flagged by legacyPortraitCropExceededBounds"
        )

        // 3. Extreme top-edge forehead close-up: stays in bounds, never stretches, keeps entire face unclipped.
        let rForeheadEdge = FaceDetectionAligner.computePortraitCropRect(width: 600, height: 800, x1: 150, y1: 10, x2: 450, y2: 350)
        try assertInBounds(rForeheadEdge, w: 600, h: 800, label: "extreme_top_edge")
        try E2EProbeUtil.expect(abs(rForeheadEdge.minY) < 0.01, "extreme_top_edge minY should be 0, got \(rForeheadEdge.minY)")
        try E2EProbeUtil.expect(abs(rForeheadEdge.midX - 300.0) < 0.01, "extreme_top_edge should stay horizontally centered, got \(rForeheadEdge.midX)")
        try E2EProbeUtil.expect(rForeheadEdge.maxY >= 350.0, "extreme_top_edge must not clip chin (maxY=\(rForeheadEdge.maxY))")

        // 4. Full-frame close-up, corner face, panoramic strip, and out-of-range Vision box.
        let rFull = FaceDetectionAligner.computePortraitCropRect(width: 500, height: 500, x1: 60, y1: 50, x2: 440, y2: 450)
        try assertInBounds(rFull, w: 500, h: 500, label: "full_frame")
        try E2EProbeUtil.expect(abs(rFull.width - 500.0) < 0.01, "full_frame should clamp side to 500")

        let rCorner = FaceDetectionAligner.computePortraitCropRect(width: 1000, height: 1000, x1: 750, y1: 760, x2: 980, y2: 990)
        try assertInBounds(rCorner, w: 1000, h: 1000, label: "bottom_right_corner")
        try E2EProbeUtil.expect(rCorner.minX <= 750.0 && rCorner.minY <= 760.0, "bottom_right_corner must enclose face")

        let rWide = FaceDetectionAligner.computePortraitCropRect(width: 1200, height: 320, x1: 440, y1: -12, x2: 760, y2: 330)
        try assertInBounds(rWide, w: 1200, h: 320, label: "wide_clamped_box")

        // 5. Pixel-level verification: row y=0 is bright magenta (255,0,255), all rows y>=4 are solid teal (20,180,210).
        // Under the old unbounded crop, rows 0..25 of the 160x160 JPEG were smeared magenta; with the fix, row 10 must be teal.
        let w = 600
        let h = 800
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            let isTopEdge = y < 2
            let r: UInt8 = isTopEdge ? 255 : 20
            let g: UInt8 = isTopEdge ? 0 : 180
            let b: UInt8 = isTopEdge ? 255 : 210
            let rowOff = y * w * 4
            for x in 0..<w {
                let p = rowOff + x * 4
                rgba[p] = r
                rgba[p + 1] = g
                rgba[p + 2] = b
                rgba[p + 3] = 255
            }
        }
        let jpegData = try E2EProbeUtil.unwrap(
            FaceDetectionAligner.cropPortrait160JPEG(rgba: rgba, width: w, height: h, x1: 150, y1: 10, x2: 450, y2: 350),
            "cropPortrait160JPEG returned nil"
        )
        let rep = try E2EProbeUtil.unwrap(NSBitmapImageRep(data: jpegData), "failed to decode cropped portrait JPEG")
        try E2EProbeUtil.expect(rep.pixelsWide == 160 && rep.pixelsHigh == 160, "expected 160x160 portrait JPEG, got \(rep.pixelsWide)x\(rep.pixelsHigh)")
        let sampleColor = try E2EProbeUtil.unwrap(rep.colorAt(x: 80, y: 12)?.usingColorSpace(.deviceRGB), "missing pixel color at (80,12)")
        try E2EProbeUtil.expect(
            sampleColor.greenComponent > 0.55 && sampleColor.redComponent < 0.25,
            "top region at y=12 must be real teal image content, not smeared magenta edge (got r=\(sampleColor.redComponent), g=\(sampleColor.greenComponent), b=\(sampleColor.blueComponent))"
        )

        // 6. Prefilter accuracy on FaceRecord (in-bounds vs near-edge).
        let okFace = FaceRecord(i: "a", b: [350, 300, 650, 600], bn: [0.35, 0.20, 0.30, 0.20], q: 0.9, w: 300, yaw: 0, p: "p1", pinned: nil, ignored: nil, cover: nil)
        let edgeFace = FaceRecord(i: "b", b: [150, 10, 450, 350], bn: [0.25, 0.0125, 0.50, 0.425], q: 0.9, w: 300, yaw: 0, p: "p2", pinned: nil, ignored: nil, cover: nil)
        try E2EProbeUtil.expect(!FaceDetectionAligner.legacyPortraitCropMayExceedBounds(face: okFace), "in-bounds FaceRecord must not trigger migration")
        try E2EProbeUtil.expect(FaceDetectionAligner.legacyPortraitCropMayExceedBounds(face: edgeFace), "near-edge FaceRecord must trigger migration")

        return ProbeCaseOutcome(
            detail: "zero-stretch portrait crop bounds, centering, pixel non-smear, and migration prefilter verified",
            metrics: [
                "tight_center_side": rTightCenter.width,
                "forehead_edge_side": rForeheadEdge.width,
                "y12_green": sampleColor.greenComponent,
                "y12_red": sampleColor.redComponent,
            ]
        )
    }
}
#endif
