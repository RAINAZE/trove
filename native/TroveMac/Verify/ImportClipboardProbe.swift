#if TROVE_VERIFY
import AppKit
import Foundation
import UniformTypeIdentifiers

// MARK: - Suite: import

@MainActor
func runImportProbeSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runImportMixedTreePackageDedupSelfGuard(tempRoot: tempRoot),
        await runImportStreamingCancel(tempRoot: tempRoot),
    ]
}

@MainActor
private func runImportMixedTreePackageDedupSelfGuard(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "import", name: "import_mixed_tree_package_dedup_self_guard") {
        let caseDir = tempRoot.appendingPathComponent("import_mixed_tree", isDirectory: true)
        let libURL = caseDir.appendingPathComponent("MixedImport.library", isDirectory: true)
        let srcDir = caseDir.appendingPathComponent("SourceDrop", isDirectory: true)
        let projectDir = srcDir.appendingPathComponent("ProjectA", isDirectory: true)
        let subDir = try E2EProbeUtil.makeTempDir("Sub", under: projectDir)
        let sketchPkg = try E2EProbeUtil.makeTempDir("MockDesign.sketch", under: projectDir)
        try E2EProbeUtil.createEmptyEagleLibrary(at: libURL)

        let rootFile = srcDir.appendingPathComponent("root_file.png")
        let heroFile = projectDir.appendingPathComponent("hero.png")
        let detailFile = subDir.appendingPathComponent("detail.jpg")
        let pkgInternalPreview = sketchPkg.appendingPathComponent("preview.png")
        let pkgInternalDoc = sketchPkg.appendingPathComponent("document.json")

        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: rootFile, width: 80, height: 60, r: 220, g: 80, b: 80, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: heroFile, width: 100, height: 80, r: 80, g: 200, b: 100, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: detailFile, width: 90, height: 90, r: 70, g: 120, b: 230, type: .jpeg)
                && E2EProbeUtil.writeSyntheticImage(to: pkgInternalPreview, width: 48, height: 48, r: 200, g: 200, b: 50, type: .png),
            "failed to generate synthetic source assets"
        )
        try? "{\"sketch\":true}".data(using: .utf8)?.write(to: pkgInternalDoc)

        // 1) Classify URLs: verify self-library rejection and macOS package detection
        let classified = ImportPipelineController.classifyURLs(
            [libURL, libURL.appendingPathComponent("images"), rootFile, projectDir],
            currentLibraryPath: libURL.path
        )
        let selfRejectedOk = classified.rejectedSelfPaths.count == 2
        let pkgDetectedOk = classified.packagePaths.contains { $0.hasSuffix("MockDesign.sketch") }

        // 2) Open temp library in AppState and run mixed tree import
        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, timeout: 5.0)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        // Refuse importing library itself
        let selfSummary = await appState.importController.importURLs(
            [libURL, libURL.appendingPathComponent("images")],
            appState: appState, preserveFolderStructure: true, skipDuplicates: true, showToastOnComplete: false
        )
        let selfImportBlocked = selfSummary.imported == 0 && selfSummary.failed >= 2

        // Mixed file + directory tree import (with package inside)
        let firstSummary = await appState.importController.importURLs(
            [rootFile, projectDir],
            appState: appState, preserveFolderStructure: true, skipDuplicates: true, showToastOnComplete: false
        )

        var importedNames: Set<String> = []
        for i in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(i)) { importedNames.insert(b.name) }
        }
        let hasExpectedAssets = importedNames.contains("root_file") && importedNames.contains("hero") && importedNames.contains("detail")
        let packageNotExploded = !importedNames.contains("preview") && !importedNames.contains("document")
        let folderNames = Set(appState.flatFolders.map(\.name))
        let hierarchyCreated = folderNames.contains("ProjectA") && folderNames.contains("Sub")

        // Re-importing the exact same tree with skipDuplicates=true must skip duplicates
        let dedupSummary = await appState.importController.importURLs(
            [rootFile, projectDir],
            appState: appState, preserveFolderStructure: true, skipDuplicates: true, showToastOnComplete: false
        )
        let dedupOk = dedupSummary.imported == 0 && dedupSummary.skippedDuplicates >= 3

        let passed = selfRejectedOk && pkgDetectedOk && selfImportBlocked
            && firstSummary.imported >= 3 && hasExpectedAssets && packageNotExploded
            && hierarchyCreated && dedupOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "imported=\(firstSummary.imported), folders=\(firstSummary.createdFolders), pkg intact (no internal explode), dedup skipped=\(dedupSummary.skippedDuplicates), self-import rejected"
                : "selfRej=\(selfRejectedOk) pkgDet=\(pkgDetectedOk) selfBlock=\(selfImportBlocked) imp=\(firstSummary.imported) names=\(importedNames) pkgIntact=\(packageNotExploded) folders=\(folderNames) dedupImp=\(dedupSummary.imported) dedupSkip=\(dedupSummary.skippedDuplicates)",
            metrics: [
                "imported": firstSummary.imported,
                "folders_created": firstSummary.createdFolders,
                "dedup_skipped": dedupSummary.skippedDuplicates,
            ]
        )
    }
}

@MainActor
private func runImportStreamingCancel(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "import", name: "import_streaming_cancel") {
        let caseDir = tempRoot.appendingPathComponent("import_cancel", isDirectory: true)
        let libURL = caseDir.appendingPathComponent("CancelImport.library", isDirectory: true)
        let batchDir = try E2EProbeUtil.makeTempDir("Batch", under: caseDir)
        try E2EProbeUtil.createEmptyEagleLibrary(at: libURL)

        // Create 260 distinct PNG files (~256x256) so chunked streaming import spans multiple chunks.
        let basePNG = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 256, height: 256, r: 40, g: 130, b: 210, type: .png),
            "failed to encode base PNG"
        )
        let totalFiles = 260
        for i in 0..<totalFiles {
            var bytes = basePNG
            bytes.appendBE(UInt32(i))
            try? bytes.write(to: batchDir.appendingPathComponent(String(format: "img_%04d.png", i)))
        }

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, timeout: 5.0)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let importTask = Task { @MainActor in
            await appState.importController.importURLs(
                [batchDir],
                appState: appState, preserveFolderStructure: true, skipDuplicates: false, showToastOnComplete: false
            )
        }

        _ = await E2EProbeUtil.waitUntil(timeout: 1.0, pollInterval: 0.005) {
            if let p = appState.importController.progress {
                return p.phase == .importing || p.processedFiles > 0
            }
            return false
        }
        appState.importController.cancelCurrentImport()

        let summary = await importTask.value
        let stillImporting = appState.importController.isImporting
        let queryAfter = lib.runQueryV2(sort: "btime_desc")
        let libHealthy = queryAfter != nil && queryAfter!.total == lib.itemCount

        // Also deterministically verify low-level TroveImportJobHandle immediate cancellation path.
        final class CancelWaitBox: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false
            private var cont: CheckedContinuation<Bool, Never>?
            private var finishedValue: Bool?

            func attach(_ continuation: CheckedContinuation<Bool, Never>) {
                lock.lock()
                if let v = finishedValue, !resumed {
                    resumed = true
                    lock.unlock()
                    continuation.resume(returning: v)
                    return
                }
                cont = continuation
                lock.unlock()
            }

            func finish(cancelled: Bool) {
                lock.lock()
                finishedValue = cancelled
                if !resumed, let c = cont {
                    resumed = true
                    cont = nil
                    lock.unlock()
                    c.resume(returning: cancelled)
                    return
                }
                lock.unlock()
            }
        }

        let waitBox = CancelWaitBox()
        let job = TroveImportJobHandle(
            library: lib,
            request: ["paths": [batchDir.path], "preserveHierarchy": false, "skipDuplicates": false],
            journalDir: appState.journalDir
        ) { ev in
            if ev.kind == .importFinished {
                let dict = ev.decodedPayloadDict() ?? [:]
                waitBox.finish(cancelled: (dict["cancelled"] as? Bool) ?? false)
            }
        }
        job?.cancel()
        let immediateCancelled: Bool
        if job != nil {
            immediateCancelled = await withCheckedContinuation { cont in waitBox.attach(cont) }
        } else {
            immediateCancelled = false
        }
        job?.close()

        let cancelVerified = summary.cancelled || immediateCancelled
        let passed = !stillImporting && libHealthy && cancelVerified
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "cancel handled cleanly without hang/corruption (controllerCancelled=\(summary.cancelled), imported=\(summary.imported)/\(totalFiles), handleCancelled=\(immediateCancelled), libCount=\(lib.itemCount))"
                : "stillImporting=\(stillImporting) libHealthy=\(libHealthy) summaryCancelled=\(summary.cancelled) immediateCancelled=\(immediateCancelled)",
            metrics: [
                "controller_cancelled": summary.cancelled,
                "controller_imported": summary.imported,
                "handle_cancelled": immediateCancelled,
            ]
        )
    }
}

// MARK: - Suite: clipboard

@MainActor
func runClipboardProbeSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runClipboardPaste4TierAndSelfGuard(tempRoot: tempRoot),
        await runClipboardCopySingleAndMultiOrdered(tempRoot: tempRoot),
        await runClipboardHeadlessFocusGuard(tempRoot: tempRoot),
    ]
}

@MainActor
private func runClipboardPaste4TierAndSelfGuard(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "clipboard", name: "clipboard_paste_4tier_and_self_guard") {
        let caseDir = tempRoot.appendingPathComponent("cb_paste_4tier", isDirectory: true)
        let libURL = caseDir.appendingPathComponent("Paste4Tier.library", isDirectory: true)
        try E2EProbeUtil.createEmptyEagleLibrary(at: libURL)

        let prevAllowPrivate = getenv("TROVE_ALLOW_PRIVATE_FETCH").map { String(cString: $0) }
        setenv("TROVE_ALLOW_PRIVATE_FETCH", "1", 1)
        defer {
            if let prevAllowPrivate { setenv("TROVE_ALLOW_PRIVATE_FETCH", prevAllowPrivate, 1) }
            else { unsetenv("TROVE_ALLOW_PRIVATE_FETCH") }
        }

        let mockServer = VerifyLoopbackHTTPServer()
        let remotePNGData = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 96, height: 72, r: 50, g: 185, b: 230, type: .png),
            "failed to encode remote PNG"
        )
        try E2EProbeUtil.expect(mockServer.start(), "failed to start mock loopback HTTP server")
        mockServer.register(path: "/p4_direct.png", contentType: "image/png", body: remotePNGData)
        defer { mockServer.stop() }

        let pb = NSPasteboard(name: NSPasteboard.Name("com.trove.verify.paste.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, timeout: 5.0)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        // === P1: Local File URL ===
        let localFile = caseDir.appendingPathComponent("p1_local.png")
        _ = E2EProbeUtil.writeSyntheticImage(to: localFile, width: 80, height: 80, r: 230, g: 60, b: 60, type: .png)
        pb.clearContents()
        pb.writeObjects([localFile as NSURL])
        let rP1 = await ClipboardService.paste(into: appState, pasteboard: pb, showToast: false)
        let p1Ok = rP1.handled && rP1.source == .localFiles && rP1.importedCount == 1

        // === Self-Paste Guard (default block + allowSelfDuplicate force copy) ===
        let firstIdx: UInt32 = 0
        _ = ClipboardService.copySelection(from: appState, itemIndices: [firstIdx], pasteboard: pb, showToast: false)
        let rSelfBlocked = await ClipboardService.paste(into: appState, pasteboard: pb, allowSelfDuplicate: false, showToast: false)
        let selfBlockOk = rSelfBlocked.handled && rSelfBlocked.importedCount == 0 && rSelfBlocked.skippedCount >= 1

        let rSelfDup = await ClipboardService.paste(into: appState, pasteboard: pb, allowSelfDuplicate: true, showToast: false)
        let selfDupOk = rSelfDup.handled && rSelfDup.importedCount == 1

        // === P2a: Raw PNG bitmap on pasteboard ===
        let pngBytes = E2EProbeUtil.encodeImageData(width: 72, height: 72, r: 60, g: 210, b: 90, type: .png) ?? Data()
        pb.clearContents()
        pb.setData(pngBytes, forType: .png)
        let rP2Png = await ClipboardService.paste(into: appState, pasteboard: pb, showToast: false)
        let p2PngOk = rP2Png.handled && rP2Png.source == .bitmapImage && rP2Png.importedCount == 1

        // === P2b: Raw TIFF bitmap -> lossless PNG conversion ===
        let countBeforeTiff = lib.itemCount
        let tiffBytes = E2EProbeUtil.encodeImageData(width: 96, height: 64, r: 240, g: 160, b: 40, type: .tiff) ?? Data()
        pb.clearContents()
        pb.setData(tiffBytes, forType: .tiff)
        let rP2Tiff = await ClipboardService.paste(into: appState, pasteboard: pb, showToast: false)
        let tiffImportedExt = lib.itemCount > countBeforeTiff ? (lib.itemBrief(itemIdx: UInt32(lib.itemCount - 1))?.ext.lowercased() ?? "") : ""
        let p2TiffOk = rP2Tiff.handled && rP2Tiff.source == .bitmapImage && rP2Tiff.importedCount == 1 && tiffImportedExt == "png"

        // === P3: Plain-text `<svg>...</svg>` (Figma Copy as SVG) ===
        let countBeforeSvg = lib.itemCount
        let svgMarkup = ##"<svg xmlns="http://www.w3.org/2000/svg" width="120" height="80"><rect width="120" height="80" fill="#ff3366"/></svg>"##
        pb.clearContents()
        pb.setString(svgMarkup, forType: .string)
        let rP3Svg = await ClipboardService.paste(into: appState, pasteboard: pb, showToast: false)
        let svgImportedExt = lib.itemCount > countBeforeSvg ? (lib.itemBrief(itemIdx: UInt32(lib.itemCount - 1))?.ext.lowercased() ?? "") : ""
        let p3SvgOk = rP3Svg.handled && rP3Svg.source == .svg && rP3Svg.importedCount == 1 && svgImportedExt == "svg"

        // === P4: Local loopback HTTP direct image URL ===
        let directURL = "http://127.0.0.1:\(mockServer.port)/p4_direct.png"
        pb.clearContents()
        pb.setString(directURL, forType: .string)
        let rP4Url = await ClipboardService.paste(into: appState, pasteboard: pb, showToast: false)
        let p4UrlOk = rP4Url.handled && rP4Url.source == .remoteURL && rP4Url.importedCount == 1

        let receipts = [rP1, rSelfDup, rP2Png, rP2Tiff, rP3Svg, rP4Url]
        let actual = receipts.flatMap(\.importedIds)
        try E2EProbeUtil.expect(receipts.allSatisfy { $0.importedIds.count == $0.importedCount }
            && Set(actual).count == actual.count && Set(actual) == Set(lib.allItemIds()) && rSelfBlocked.importedIds.isEmpty,
            "paste returned a missing, duplicate or unrelated asset ID")
        let passed = p1Ok && selfBlockOk && selfDupOk && p2PngOk && p2TiffOk && p3SvgOk && p4UrlOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "P1 fileURL ok, self-paste blocked & force-dup ok, P2 PNG & TIFF->PNG ok, P3 <svg> text ok, P4 loopback URL ok (total=\(lib.itemCount))"
                : "p1=\(p1Ok) selfBlock=\(selfBlockOk) selfDup=\(selfDupOk) p2Png=\(p2PngOk) p2Tiff=\(p2TiffOk)(ext=\(tiffImportedExt)) p3Svg=\(p3SvgOk)(ext=\(svgImportedExt)) p4Url=\(p4UrlOk)(msg=\(rP4Url.message ?? "nil"))",
            metrics: ["final_item_count": lib.itemCount]
        )
    }
}

@MainActor
private func runClipboardCopySingleAndMultiOrdered(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "clipboard", name: "clipboard_copy_single_and_multi_ordered") {
        let caseDir = tempRoot.appendingPathComponent("cb_copy_matrix", isDirectory: true)
        let libURL = caseDir.appendingPathComponent("CopyMatrix.library", isDirectory: true)
        try E2EProbeUtil.createEmptyEagleLibrary(at: libURL)

        let pngURL = caseDir.appendingPathComponent("01_alpha.png")
        let jpgURL = caseDir.appendingPathComponent("02_beta.jpg")
        let svgURL = caseDir.appendingPathComponent("03_gamma.svg")

        _ = E2EProbeUtil.writeSyntheticImage(to: pngURL, width: 100, height: 100, r: 220, g: 50, b: 80, type: .png)
        _ = E2EProbeUtil.writeSyntheticImage(to: jpgURL, width: 120, height: 80, r: 40, g: 160, b: 220, type: .jpeg)
        let svgText = ##"<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80"><circle cx="40" cy="40" r="32" fill="#22cc66"/></svg>"##
        try? svgText.data(using: .utf8)?.write(to: svgURL)

        let pb = NSPasteboard(name: NSPasteboard.Name("com.trove.verify.copy.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, timeout: 5.0)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        _ = await appState.importController.importURLs(
            [pngURL, jpgURL, svgURL],
            appState: appState, preserveFolderStructure: false, skipDuplicates: false, showToastOnComplete: false
        )
        appState.setSort(field: .name, direction: .asc)

        var idxByName: [String: UInt32] = [:]
        for i in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(i)) { idxByName[b.name] = UInt32(i) }
        }
        let pngIdx = try E2EProbeUtil.unwrap(idxByName["01_alpha"], "missing imported test assets: \(idxByName)")
        let jpgIdx = try E2EProbeUtil.unwrap(idxByName["02_beta"], "missing imported test assets: \(idxByName)")
        let svgIdx = try E2EProbeUtil.unwrap(idxByName["03_gamma"], "missing imported test assets: \(idxByName)")

        // 1) Single PNG: .fileURL + source-library-key + item-id + direct .png, NO .string path pollution
        let rPng = ClipboardService.copySelection(from: appState, itemIndices: [pngIdx], pasteboard: pb, showToast: false)
        let pngItem = pb.pasteboardItems?.first
        let pngHasFileURL = pngItem?.string(forType: .fileURL) != nil
        let pngHasLibKey = pngItem?.string(forType: ClipboardService.sourceLibraryKeyType) != nil
        let pngHasImage = (pb.data(forType: .png)?.count ?? 0) > 16
        let pngNoStringPollution = pb.string(forType: .string) == nil
        let singlePngOk = rPng.copiedCount == 1 && rPng.wroteImageRepresentation && pngHasFileURL && pngHasLibKey && pngHasImage && pngNoStringPollution

        // 2) Single JPEG: lazy DataProvider yields valid PNG header bytes, NO .string path pollution
        let rJpg = ClipboardService.copySelection(from: appState, itemIndices: [jpgIdx], pasteboard: pb, showToast: false)
        let lazyPngData = pb.data(forType: .png)
        let lazyValidPng = (lazyPngData?.prefix(4).elementsEqual([0x89, 0x50, 0x4E, 0x47]) == true)
        let jpgNoStringPollution = pb.string(forType: .string) == nil
        let singleJpgOk = rJpg.copiedCount == 1 && rJpg.wroteImageRepresentation && lazyValidPng && jpgNoStringPollution

        // 3) Single SVG: public.svg-image + .fileURL, NO .string pollution
        let rSvg = ClipboardService.copySelection(from: appState, itemIndices: [svgIdx], pasteboard: pb, showToast: false)
        let svgData = pb.data(forType: ClipboardService.svgType)
        let svgValid = svgData.flatMap { String(data: $0, encoding: .utf8) }?.contains("<svg") == true
        let svgNoStringPollution = pb.string(forType: .string) == nil
        let singleSvgOk = rSvg.copiedCount == 1 && rSvg.wroteSVG && svgValid && svgNoStringPollution

        // 4) Multi-select ordered .fileURL (sorted by name_asc: 01_alpha, 02_beta, 03_gamma)
        appState.setSelection([svgIdx, pngIdx, jpgIdx], primary: pngIdx)
        let rMulti = ClipboardService.copySelection(from: appState, pasteboard: pb, showToast: false)
        let multiURLs: [URL] = (pb.pasteboardItems ?? []).compactMap { item in
            guard let raw = item.string(forType: .fileURL) else { return nil }
            return URL(string: raw)
        }
        let multiStems = multiURLs.map { $0.deletingPathExtension().lastPathComponent }
        let multiOrderedOk = rMulti.copiedCount == 3
            && multiStems == ["01_alpha", "02_beta", "03_gamma"]
            && pb.string(forType: .string) == nil

        let passed = singlePngOk && singleJpgOk && singleSvgOk && multiOrderedOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "single PNG direct + JPEG lazy PNG + SVG multi-rep (0 .string pollution); multi-select ordered \(multiStems)"
                : "singlePng=\(singlePngOk) singleJpg=\(singleJpgOk)(lazyPng=\(lazyValidPng)) singleSvg=\(singleSvgOk) multi=\(multiOrderedOk)(stems=\(multiStems))"
        )
    }
}

@MainActor
private func runClipboardHeadlessFocusGuard(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "clipboard", name: "clipboard_headless_focus_guard") {
        E2EProbeUtil.ensureHeadlessAppKit()

        let caseDir = tempRoot.appendingPathComponent("cb_focus_guard", isDirectory: true)
        let libURL = caseDir.appendingPathComponent("FocusGuard.library", isDirectory: true)
        try E2EProbeUtil.createEmptyEagleLibrary(at: libURL)

        let seedFile = caseDir.appendingPathComponent("focus_seed.png")
        _ = E2EProbeUtil.writeSyntheticImage(to: seedFile, width: 64, height: 64, r: 100, g: 160, b: 220, type: .png)

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, timeout: 5.0)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        _ = await appState.importController.importURLs(
            [seedFile],
            appState: appState, preserveFolderStructure: false, skipDuplicates: false, showToastOnComplete: false
        )
        try E2EProbeUtil.expect(lib.itemCount == 1, "seed import failed")
        let firstId = try E2EProbeUtil.unwrap(lib.itemId(itemIdx: 0), "seed import failed")

        // Create a library mutation (star = 5) so we can verify whether ⌘Z triggers library undo or text undo.
        let updRes = lib.updateItems(ids: [firstId], spec: ["star": 5], journalDir: appState.journalDir)
        try E2EProbeUtil.expect((updRes?["status"] as? String) == "success" && lib.itemBrief(itemIdx: 0)?.star == 5, "failed to set seed star=5")
        appState.setSelection([0], primary: 0)

        // Construct strictly offscreen headless NSWindow at (-20000, -20000) with .prohibited activation policy.
        let win = E2EProbeUtil.makeOffscreenWindow(width: 640, height: 480)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let textField = NSTextField(frame: NSRect(x: 20, y: 420, width: 260, height: 28))
        textField.isEditable = true
        textField.isSelectable = true
        textField.stringValue = "hello"

        let wall = MetalWallHostView(appState: appState, pipeline: appState.mediaPipeline)
        wall.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        container.addSubview(wall)
        container.addSubview(textField)
        win.contentView = container

        let fallback = WindowClipboardFallbackResponder(window: win, appState: appState)
        fallback.nextResponder = win.nextResponder
        win.nextResponder = fallback
        win.orderBack(nil)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.05)

        defer {
            win.nextResponder = fallback.nextResponder
            wall.teardownForRemoval()
            win.orderOut(nil)
        }

        // --- Part A: Focus NSTextField -> text focus guard MUST return true and block library hijack ---
        _ = win.makeFirstResponder(textField)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.05)
        let textFocusedFlag = ClipboardService.isTextInputFirstResponder(in: win)

        let copyMenuItem = NSMenuItem(title: "Copy", action: #selector(WallDocumentView.copy(_:)), keyEquivalent: "c")
        let pasteMenuItem = NSMenuItem(title: "Paste", action: #selector(WallDocumentView.paste(_:)), keyEquivalent: "v")
        let fallbackBlockedCopy = !fallback.validateUserInterfaceItem(copyMenuItem)
        let fallbackBlockedPaste = !fallback.validateUserInterfaceItem(pasteMenuItem)

        var textUndoRedoOk = true
        if let editor = win.firstResponder as? NSTextView {
            let um = editor.undoManager
            editor.shouldChangeText(in: NSRange(location: 0, length: editor.string.count), replacementString: "world")
            editor.string = "world"
            editor.didChangeText()
            if um?.canUndo != true, let um {
                um.registerUndo(withTarget: editor) { tv in
                    tv.string = "hello"
                    tv.undoManager?.registerUndo(withTarget: tv) { tv2 in tv2.string = "world" }
                }
            }
            _ = ClipboardService.handleUndoCommand(appState: appState, window: win)
            let afterTextUndo = editor.string
            _ = ClipboardService.handleRedoCommand(appState: appState, window: win)
            let afterTextRedo = editor.string
            textUndoRedoOk = (afterTextUndo == "hello") && (afterTextRedo == "world")
        } else {
            _ = ClipboardService.handleUndoCommand(appState: appState, window: win)
        }
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.15)
        let libNotUndoneWhileTextFocused = (lib.itemBrief(itemIdx: 0)?.star == 5)

        // --- Part B: Focus WallDocumentView -> focus guard MUST return false and allow wall copy/undo ---
        _ = win.makeFirstResponder(wall.documentView)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.05)
        let wallFocusedFlag = !ClipboardService.isTextInputFirstResponder(in: win)
        let wallCopyValid = wall.documentView.validateUserInterfaceItem(copyMenuItem)

        _ = ClipboardService.handleUndoCommand(appState: appState, window: win)
        let libUndoneWhenWallFocused = await E2EProbeUtil.waitUntil(timeout: 3.0) {
            lib.itemCount == 1 && (lib.itemBrief(itemIdx: 0)?.star ?? 0) == 0
        }

        let policyProhibited = NSApplication.shared.activationPolicy() == .prohibited
        let offscreenCoords = win.frame.origin.x <= -10000 && win.frame.origin.y <= -10000

        let passed = policyProhibited && offscreenCoords
            && textFocusedFlag && fallbackBlockedCopy && fallbackBlockedPaste
            && textUndoRedoOk && libNotUndoneWhileTextFocused
            && wallFocusedFlag && wallCopyValid && libUndoneWhenWallFocused
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "offscreen .prohibited window: NSTextField guarded copy/paste/undo/redo (lib star stayed 5); WallDocumentView enabled copy & library undo (star 5->0)"
                : "policy=\(policyProhibited) offscreen=\(offscreenCoords) textFocus=\(textFocusedFlag) blkCopy=\(fallbackBlockedCopy) blkPaste=\(fallbackBlockedPaste) textUR=\(textUndoRedoOk) libKept5=\(libNotUndoneWhileTextFocused) wallFocus=\(wallFocusedFlag) wallCopy=\(wallCopyValid) libUndone=\(libUndoneWhenWallFocused)"
        )
    }
}
#endif
