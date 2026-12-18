#if TROVE_VERIFY
import AppKit
import CTroveFFI
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Suite: storage (M2 .trovelib + Migration, M3 In-Place + Privacy + EXIF/AI + SQLite Workflows, M4 Sync-Safe + XMP + pHash/Export)

@MainActor
func runStorageLifecycleProbeSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runTrovelibLifecycleBatchUndoRedoRelocate(tempRoot: tempRoot),
        await runFilingCommitProbe(tempRoot: tempRoot),
        await runEagleMigrationAPFSCloneCancelAndParity(tempRoot: tempRoot),
        await runInPlaceMount3LevelIgnoreZeroPollution(tempRoot: tempRoot),
        await runInPlaceExternalMoveRenameReconcile50(tempRoot: tempRoot),
        await runInPlaceSafeDeleteHideRescanRestoreUndo(tempRoot: tempRoot),
        await runPrivacyInheritanceMCPZeroLeakAndAIGuard(tempRoot: tempRoot),
        await runExifJpegAndAiPngFilterAndSearch(tempRoot: tempRoot),
        await runSQLiteExtendedMetadataRoundtrip(tempRoot: tempRoot),
        await runTrovelibSyncSafeAndConflictProtection(tempRoot: tempRoot),
        await runInPlaceXmpSidecarRoundtrip(tempRoot: tempRoot),
        await runNetworkInPlaceOfflineAndTrashGuard(tempRoot: tempRoot),
    ]
}

// MARK: - Case 1: .trovelib Create -> Import -> 500-Item Batch (0 cold reload) -> Undo/Redo -> Relocate

@MainActor
private func runTrovelibLifecycleBatchUndoRedoRelocate(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "storage", name: "storage_trovelib_lifecycle_batch500_undo_redo_relocate") {
        let caseDir = try E2EProbeUtil.makeTempDir("storage_trovelib_lifecycle", under: tempRoot)
        let assetsDir = try E2EProbeUtil.makeTempDir("SeedAssets500", under: caseDir)
        let cacheDir = try E2EProbeUtil.makeTempDir("cache", under: caseDir)
        let journalDir = try E2EProbeUtil.makeTempDir("journal", under: caseDir)
        let fm = FileManager.default

        // 1. Create managed .trovelib via C-ABI wrapper
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "LifecycleVault")
        let probeBefore = TroveLibraryHandle.probeLibrary(path: libURL.path, stateDir: TrovePaths.stateRoot().path)
        try E2EProbeUtil.expect(
            AppState.detectLibraryKind(libURL.path) == .troveManaged
                && probeBefore?.kind == .troveManaged
                && fm.fileExists(atPath: libURL.appendingPathComponent("manifest.json").path)
                && fm.fileExists(atPath: libURL.appendingPathComponent("catalog.sqlite").path),
            "createManagedLibrary probe check failed: probe=\(String(describing: probeBefore))"
        )

        // 2. Synthesize 500 distinct lightweight PNGs
        let basePNG = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 16, height: 16, r: 72, g: 148, b: 224, type: .png),
            "failed to encode base 16x16 PNG"
        )

        let itemTotal = 500
        var seedPaths: [String] = []
        seedPaths.reserveCapacity(itemTotal)
        for i in 0..<itemTotal {
            var bytes = basePNG
            bytes.appendBE(UInt32(i + 1))
            let fileURL = assetsDir.appendingPathComponent(String(format: "asset_%03d.png", i))
            try bytes.write(to: fileURL)
            seedPaths.append(fileURL.path)
        }

        // Open in scoped block so SQLite handle is deterministically released before relocating directory.
        var originalLibraryKey = ""
        var firstId = ""
        var origFirstName = ""
        var batchUpdateMs = 0.0
        var batchUpdateOk = false
        var zeroColdReloadOk = false
        var undoRenameOk = false
        var undoBatch500Ok = false
        var redoBatch500Ok = false
        var redoRenameOk = false
        var undoMs = 0.0
        var redoMs = 0.0
        var checkpointOk = false
        var failureHint = ""

        do {
            let lib = try E2EProbeUtil.unwrap(
                TroveLibraryHandle(path: libURL.path, cacheDir: cacheDir.path),
                "failed to open newly created .trovelib"
            )

            // Import all 500 items
            let impRes = lib.runAction(
                name: "import.files",
                params: ["paths": seedPaths],
                dryRun: false,
                journalDir: journalDir.path
            )
            try E2EProbeUtil.expect(
                (impRes?["status"] as? String) == "success" && lib.itemCount == itemTotal,
                "import 500 items failed: count=\(lib.itemCount) res=\(String(describing: impRes))"
            )

            let initSummary = try E2EProbeUtil.unwrap(lib.summaryDict(), "missing initial .trovelib summary")
            let key = try E2EProbeUtil.unwrap(
                (initSummary["library_key"] as? String).flatMap { $0.hasPrefix("trv_") ? $0 : nil },
                "invalid initial library_key in .trovelib summary"
            )
            originalLibraryKey = key
            TrovePaths.registerAndMigrateLibraryKey(fromSummary: initSummary, for: libURL)

            let allIds = lib.allItemIds()
            try E2EProbeUtil.expect(allIds.count == itemTotal, "allItemIds count mismatch (\(allIds.count))")
            let b0 = try E2EProbeUtil.unwrap(lib.itemBrief(itemIdx: 0), "missing itemBrief(0)")
            firstId = b0.id
            origFirstName = b0.name

            func findBrief(id: String) -> ItemBrief? {
                let ids = lib.allItemIds()
                guard let pos = ids.firstIndex(of: id) else { return nil }
                return lib.itemBrief(itemIdx: UInt32(pos))
            }

            func tagCount(_ name: String, in sum: [String: Any]?) -> Int {
                let tags = (sum?["tags"] as? [[String: Any]]) ?? []
                return tags.first(where: { ($0["name"] as? String) == name })?["count"] as? Int ?? 0
            }

            func starCounts(in sum: [String: Any]?) -> [Int] {
                if let arr = sum?["starCounts"] as? [Int], arr.count == 6 { return arr }
                if let arr = sum?["starCounts"] as? [NSNumber], arr.count == 6 { return arr.map(\.intValue) }
                return [0, 0, 0, 0, 0, 0]
            }

            // 3. Batch update all 500 items -> record timing and verify incremental refresh
            let revBefore = lib.rev
            let tBatch0 = CFAbsoluteTimeGetCurrent()
            let updRes = lib.updateItems(
                ids: allIds,
                spec: ["star": 4, "addTags": ["batch500", "m2-verified"]],
                journalDir: journalDir.path
            )
            batchUpdateMs = (CFAbsoluteTimeGetCurrent() - tBatch0) * 1000.0
            let revAfter = lib.rev
            let sumAfterBatch = lib.summaryDict()
            let scAfterBatch = starCounts(in: sumAfterBatch)
            let batchTagCnt = tagCount("batch500", in: sumAfterBatch)
            let verTagCnt = tagCount("m2-verified", in: sumAfterBatch)
            let coldReloadFlag = ((updRes?["data"] as? [String: Any])?["coldReload"] as? Bool) ?? false

            batchUpdateOk = (updRes?["status"] as? String) == "success"
                && scAfterBatch[4] == itemTotal
                && batchTagCnt == itemTotal
                && verTagCnt == itemTotal
            zeroColdReloadOk = !coldReloadFlag && revAfter > revBefore

            // 4. Rename item 0 to test title Undo/Redo alongside batch star/tag Undo/Redo
            let renameRes = lib.runAction(
                name: "rename.item",
                params: ["iid": firstId, "new_name": "HeroRenamedV1"],
                dryRun: false,
                journalDir: journalDir.path
            )
            let renameOk = (renameRes?["status"] as? String) == "success"
                && findBrief(id: firstId)?.name == "HeroRenamedV1"
            if !renameOk { failureHint += "renameFailed=\(String(describing: renameRes)); " }

            // 5. Undo #1 (rename) -> title reverts, batch star/tag intact
            let histBeforeUndo = lib.historyState()
            let u1Res = lib.undo(journalDir: journalDir.path)
            let histAfterU1 = lib.historyState()
            undoRenameOk = renameOk
                && histBeforeUndo?.canUndo == true
                && histBeforeUndo?.canRedo == false
                && (u1Res?["status"] as? String) == "success"
                && findBrief(id: firstId)?.name == origFirstName
                && histAfterU1?.canRedo == true

            // 6. Undo #2 (batch 500) -> all 500 stars & tags revert cleanly
            let tU0 = CFAbsoluteTimeGetCurrent()
            let u2Res = lib.undo(journalDir: journalDir.path)
            undoMs = (CFAbsoluteTimeGetCurrent() - tU0) * 1000.0
            let sumAfterU2 = lib.summaryDict()
            let scAfterU2 = starCounts(in: sumAfterU2)
            let histAfterU2 = lib.historyState()
            undoBatch500Ok = (u2Res?["status"] as? String) == "success"
                && scAfterU2[0] == itemTotal
                && scAfterU2[4] == 0
                && tagCount("batch500", in: sumAfterU2) == 0
                && (findBrief(id: firstId)?.star ?? 0) == 0
                && histAfterU2?.canRedo == true

            // 7. Redo #1 (batch 500) -> all 500 stars & tags restored cleanly
            let tR0 = CFAbsoluteTimeGetCurrent()
            let r1Res = lib.redo()
            redoMs = (CFAbsoluteTimeGetCurrent() - tR0) * 1000.0
            let sumAfterR1 = lib.summaryDict()
            let scAfterR1 = starCounts(in: sumAfterR1)
            let brief0AfterR1 = findBrief(id: firstId)
            redoBatch500Ok = (r1Res?["status"] as? String) == "success"
                && scAfterR1[4] == itemTotal
                && scAfterR1[0] == 0
                && tagCount("batch500", in: sumAfterR1) == itemTotal
                && brief0AfterR1?.star == 4
                && (brief0AfterR1?.tags.contains("batch500") == true)

            // 8. Redo #2 (rename) -> title restored to "HeroRenamedV1"
            let r2Res = lib.redo()
            let histAfterR2 = lib.historyState()
            redoRenameOk = (r2Res?["status"] as? String) == "success"
                && findBrief(id: firstId)?.name == "HeroRenamedV1"
                && histAfterR2?.canRedo == false

            // 9. Persist out-of-library derived metadata keyed by immutable library_key, then checkpoint & close
            let extStore = ExtendedMetadataStore()
            extStore.load(for: libURL)
            extStore.setTriage(.pick, for: [firstId])
            _ = extStore.addItemsToMoodboard([firstId])
            extStore.mergeOCRResults([firstId: "RELOCATE_OCR_NEEDLE_77"])
            extStore.flushSync()

            checkpointOk = lib.checkpoint(truncate: true)
        }

        // 10. Move and rename .trovelib directory to a brand-new location
        let relocatedParent = try E2EProbeUtil.makeTempDir("RelocatedSubdir", under: caseDir)
        let relocatedURL = relocatedParent.appendingPathComponent("MovedAndRenamed.trovelib", isDirectory: true)
        try fm.moveItem(at: libURL, to: relocatedURL)

        // 11. Reopen relocated .trovelib -> assert immutable library_key & zero metadata loss
        let reopened = try E2EProbeUtil.unwrap(
            TroveLibraryHandle(path: relocatedURL.path, cacheDir: cacheDir.path),
            "failed reopening relocated .trovelib"
        )
        let reopenedSum = try E2EProbeUtil.unwrap(reopened.summaryDict(), "missing summary on relocated .trovelib")

        let reopenedKey = (reopenedSum["library_key"] as? String) ?? ""
        TrovePaths.registerAndMigrateLibraryKey(fromSummary: reopenedSum, for: relocatedURL)
        let keyPreservedOk = reopenedKey == originalLibraryKey
            && TrovePaths.libraryKey(for: relocatedURL) == originalLibraryKey

        let reopenedIds = reopened.allItemIds()
        let reopenedFirstBrief = reopenedIds.firstIndex(of: firstId).flatMap { reopened.itemBrief(itemIdx: UInt32($0)) }
        let reopenedStar4: Int = {
            if let sc = reopenedSum["starCounts"] as? [Int], sc.count == 6 { return sc[4] }
            if let sc = reopenedSum["starCounts"] as? [NSNumber], sc.count == 6 { return sc[4].intValue }
            return -1
        }()
        let reopenedDataOk = reopened.itemCount == itemTotal
            && reopenedStar4 == itemTotal
            && reopenedFirstBrief?.name == "HeroRenamedV1"
            && reopenedFirstBrief?.star == 4
            && (reopenedFirstBrief?.tags.contains("batch500") == true)

        let reopenedExt = ExtendedMetadataStore()
        reopenedExt.load(for: relocatedURL)
        let reopenedDerivedOk = reopenedExt.currentLibraryKey == originalLibraryKey
            && reopenedExt.triageFlag(for: firstId) == .pick
            && !reopenedExt.doc.moodboards.isEmpty
            && reopenedExt.ocrCache[firstId] == "RELOCATE_OCR_NEEDLE_77"

        let passed = batchUpdateOk && zeroColdReloadOk
            && undoRenameOk && undoBatch500Ok && redoBatch500Ok && redoRenameOk
            && checkpointOk && keyPreservedOk && reopenedDataOk && reopenedDerivedOk

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? String(
                    format: "500-item batch=%.2fms (0 cold reload), undo=%.2fms, redo=%.2fms, star/tag/title/counts exact round-trip, relocated library_key=%@ & derived metadata 100%% intact",
                    batchUpdateMs, undoMs, redoMs, originalLibraryKey
                )
                : "batchOk=\(batchUpdateOk) zeroCold=\(zeroColdReloadOk)(ms=\(String(format: "%.2f", batchUpdateMs))) uRen=\(undoRenameOk) u500=\(undoBatch500Ok) r500=\(redoBatch500Ok) rRen=\(redoRenameOk) ckpt=\(checkpointOk) keyOk=\(keyPreservedOk)(\(reopenedKey)==\(originalLibraryKey)) dataOk=\(reopenedDataOk) derivedOk=\(reopenedDerivedOk) \(failureHint)",
            metrics: [
                "items": itemTotal,
                "batch500_ms": (batchUpdateMs * 100.0).rounded() / 100.0,
                "undo500_ms": (undoMs * 100.0).rounded() / 100.0,
                "redo500_ms": (redoMs * 100.0).rounded() / 100.0,
            ]
        )
    }
}

@MainActor
private func runFilingCommitProbe(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "storage", name: "storage_filing_commit_and_history") {
        let dir = try E2EProbeUtil.makeTempDir("filing", under: tempRoot)
        let url = try E2EProbeUtil.makeTempManagedLib(under: dir, name: "Filing")
        let (st, lib) = try await E2EProbeUtil.openManagedAppState(at: url)
        defer {
            st.ingestManager.shutdown()
            st.libraryWatcher?.stop()
            NetworkVolumeCoordinator.shared.clearSession(st.windowSessionId)
        }
        let png = dir.appendingPathComponent("one.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: png, width: 32, height: 32, r: 90, g: 80, b: 70, type: .png),
            "seed image missing"
        )
        let id = try E2EProbeUtil.unwrap(E2EProbeUtil.importFiles([png.path], into: st).first, "import failed")
        let folder = try E2EProbeUtil.unwrap(E2EProbeUtil.createFolder(name: "Editorial", in: st), "folder missing")
        let history = st.quickJumpRecentOrder
        func drainWrites() async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                st.writeQueue.async { DispatchQueue.main.async { done.resume() } }
            }
        }
        st.isHydratingLibraryIndex = true
        try E2EProbeUtil.expect(!st.appendTags(["blocked"], toItemIds: [id]), "read-only edit submitted")
        st.isHydratingLibraryIndex = false
        try E2EProbeUtil.expect(st.isWritable && st.quickJumpRecentOrder == history && st.lastRepeatableQuickAction == nil,
                               "temporary hydration changed history or left stale read-only state")

        // A rating outside 0...5 forces the underlying item update to fail.
        st.shelfItemIds = [id]
        let invalid = FolderBlueprint(autoStar: 6, autoTriage: .reject)
        try E2EProbeUtil.expect(st.extendedMeta.setBlueprint(invalid, for: folder), "cannot set test blueprint")
        st.fileShelfToFolder(folderId: folder, moveAndClear: true)
        await drainWrites()
        try E2EProbeUtil.expect(st.shelfItemIds == [id] && st.extendedMeta.triageFlag(for: id) == .none,
                               "rejected filing cleared the shelf or changed triage")
        let valid = FolderBlueprint(autoTags: ["Editorial"], autoStar: 4, autoTriage: .pick)
        try E2EProbeUtil.expect(st.extendedMeta.setBlueprint(valid, for: folder), "cannot set valid blueprint")
        st.addItems(ids: [id], toFolder: folder)
        try E2EProbeUtil.expect(st.quickJumpRecentOrder == history, "history changed before completion")
        await drainWrites()
        let brief = try E2EProbeUtil.unwrap(E2EProbeUtil.itemBrief(id: id, in: st), "missing filed item")
        try E2EProbeUtil.expect(brief.folders.contains(folder) && brief.star == 4
            && st.extendedMeta.triageFlag(for: id) == .pick && st.quickJumpRecentOrder.first == "sel.f.\(folder)",
            "folder, star, triage and recent action did not commit together")
        st.undoLast()
        await drainWrites()
        try E2EProbeUtil.expect(E2EProbeUtil.itemBrief(id: id, in: st)?.folders.contains(folder) == false
            && st.extendedMeta.triageFlag(for: id) == .none, "one undo must restore both folder and triage")
        st.redoLast()
        await drainWrites()
        try E2EProbeUtil.expect(st.extendedMeta.triageFlag(for: id) == .pick, "redo lost triage")

        // An item already filed in the target needs no database edit. Only this submission leaves the shelf.
        st.fileShelfToFolder(folderId: folder, moveAndClear: true)
        st.shelfItemIds.append("added-during-filing")
        await drainWrites()
        try E2EProbeUtil.expect(st.shelfItemIds == ["added-during-filing"],
                               "filing an existing member should clear only the submitted shelf entries")
        st.appendTags(["paper"], toItemIds: [id])
        await drainWrites()
        try E2EProbeUtil.expect(st.lastRepeatableQuickAction == .addTags(["paper"]), "missing committed tag history")

        let recent = st.quickJumpRecentOrder
        st.appendTags(["old-window"], toItemIds: [id])
        st.libHandle = nil
        await drainWrites()
        st.libHandle = lib
        try E2EProbeUtil.expect(st.quickJumpRecentOrder == recent, "stale write changed another window's history")
        let saved = await st.setNetworkVolumeProfileAsync(.on, silent: true)
        try E2EProbeUtil.expect(saved && st.activeNetworkVolumeProfileMode == .on && !st.isWritable, "read-only network profile was not applied")
        let denied = await st.setNetworkVolumeProfileAsync(.off, silent: true)
        try E2EProbeUtil.expect(!denied && st.activeNetworkVolumeProfileMode == .on, "failed profile save replaced confirmed state")
        return ProbeCaseOutcome(detail: "Rejected and committed writes, one-step undo/redo, stale callbacks and profile persistence verified")
    }
}

// MARK: - Case 2: Synthetic Eagle .library -> APFS Clone Migration + Cancel Cleanup + 100% Parity

@MainActor
private func runEagleMigrationAPFSCloneCancelAndParity(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "storage", name: "storage_eagle_migration_apfs_clone_cancel_and_parity") {
        let caseDir = try E2EProbeUtil.makeTempDir("storage_eagle_migrate", under: tempRoot)
        let eagleURL = caseDir.appendingPathComponent("SourceEagle.library", isDirectory: true)
        let migratedURL = caseDir.appendingPathComponent("MigratedNative.trovelib", isDirectory: true)
        let assetsDir = try E2EProbeUtil.makeTempDir("EagleSeeds", under: caseDir)
        let cacheDir = try E2EProbeUtil.makeTempDir("cache", under: caseDir)
        let journalDir = try E2EProbeUtil.makeTempDir("journal", under: caseDir)
        let fm = FileManager.default

        try E2EProbeUtil.createEmptyEagleLibrary(at: eagleURL)
        try E2EProbeUtil.expect(
            LibrarySetupWizardSheet.isEagleSource(eagleURL) && !LibrarySetupWizardSheet.isEagleSource(assetsDir),
            "Eagle source recognition must work before item enumeration"
        )

        // 1. Build synthetic Eagle .library with nested folders, tags, stars, annotations, URL, deleted item, smart folder
        let seedCount = 12
        var seedPaths: [String] = []
        for i in 0..<seedCount {
            let isJpg = (i % 3 == 2)
            let ext = isJpg ? "jpg" : "png"
            let ut: UTType = isJpg ? .jpeg : .png
            let p = assetsDir.appendingPathComponent(String(format: "eagle_item_%02d.%@", i, ext))
            let r = UInt8((40 + i * 19) % 255)
            let g = UInt8((80 + i * 31) % 255)
            let b = UInt8((120 + i * 23) % 255)
            try E2EProbeUtil.expect(
                E2EProbeUtil.writeSyntheticImage(to: p, width: 64 + i * 4, height: 64, r: r, g: g, b: b, type: ut),
                "failed creating seed image \(i)"
            )
            seedPaths.append(p.path)
        }

        var itemIdsByName: [String: String] = [:]
        var parentFolderId = ""
        var childFolderId = ""
        var typoFolderId = ""
        var eagleStableKey = ""

        do {
            let eagleLib = try E2EProbeUtil.unwrap(
                TroveLibraryHandle(path: eagleURL.path, cacheDir: cacheDir.path),
                "failed opening synthetic Eagle library"
            )

            parentFolderId = E2EProbeUtil.extractId(from: eagleLib.runAction(name: "folder.create", params: ["name": "Architecture"], dryRun: false, journalDir: journalDir.path))
            childFolderId = E2EProbeUtil.extractId(from: eagleLib.runAction(
                name: "folder.create",
                params: ["name": "Brutalism", "parent_id": parentFolderId],
                dryRun: false,
                journalDir: journalDir.path
            ))
            typoFolderId = E2EProbeUtil.extractId(from: eagleLib.runAction(name: "folder.create", params: ["name": "Typography"], dryRun: false, journalDir: journalDir.path))

            let impRes = eagleLib.runAction(
                name: "import.files",
                params: ["paths": seedPaths],
                dryRun: false,
                journalDir: journalDir.path
            )
            try E2EProbeUtil.expect(
                (impRes?["status"] as? String) == "success" && eagleLib.itemCount == seedCount
                    && !parentFolderId.isEmpty && !childFolderId.isEmpty && !typoFolderId.isEmpty,
                "failed seeding synthetic Eagle items/folders: count=\(eagleLib.itemCount) folders=[\(parentFolderId),\(childFolderId),\(typoFolderId)]"
            )

            for i in 0..<eagleLib.itemCount {
                if let b = eagleLib.itemBrief(itemIdx: UInt32(i)) { itemIdsByName[b.name] = b.id }
            }

            let archIds = (0..<4).compactMap { itemIdsByName[String(format: "eagle_item_%02d", $0)] }
            let typoIds = (4..<8).compactMap { itemIdsByName[String(format: "eagle_item_%02d", $0)] }
            let deletedId = itemIdsByName["eagle_item_11"] ?? ""

            _ = eagleLib.updateItems(
                ids: archIds,
                spec: [
                    "star": 5,
                    "addTags": ["arch", "concrete"],
                    "addFolders": [childFolderId],
                    "annotation": "Brutalist concrete study",
                    "url": "https://example.com/brutalism",
                ],
                journalDir: journalDir.path
            )
            _ = eagleLib.updateItems(
                ids: typoIds,
                spec: ["star": 3, "addTags": ["type", "swiss"], "addFolders": [typoFolderId]],
                journalDir: journalDir.path
            )
            if !deletedId.isEmpty {
                _ = eagleLib.updateItems(ids: [deletedId], spec: ["isDeleted": true], journalDir: journalDir.path)
            }

            if let sum = eagleLib.summaryDict(), let k = sum["library_key"] as? String {
                eagleStableKey = k
                TrovePaths.registerAndMigrateLibraryKey(fromSummary: sum, for: eagleURL)
            }
        }

        // Inject a smart folder into Eagle metadata.json so smart folder parity is exercised end-to-end
        let eagleMetaURL = eagleURL.appendingPathComponent("metadata.json")
        if let raw = try? Data(contentsOf: eagleMetaURL),
           var metaObj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
        {
            let smartFolder: [String: Any] = [
                "id": "SF_HIGH_RATED",
                "name": "HighRated",
                "icon": "star",
                "iconColor": "yellow",
                "description": "4+ stars",
                "modificationTime": Int64(Date().timeIntervalSince1970 * 1000),
                "conditions": [[
                    "match": "AND",
                    "rules": [["property": "rating", "method": "contain", "value": "4"]],
                ]],
            ]
            metaObj["smartFolders"] = [smartFolder]
            if let updated = try? JSONSerialization.data(withJSONObject: metaObj, options: [.prettyPrinted]) {
                try? updated.write(to: eagleMetaURL, options: .atomic)
            }
        }

        let item0Id = try E2EProbeUtil.unwrap(itemIdsByName["eagle_item_00"], "missing expected seeded item IDs")
        let item1Id = try E2EProbeUtil.unwrap(itemIdsByName["eagle_item_01"], "missing expected seeded item IDs")
        let item2Id = try E2EProbeUtil.unwrap(itemIdsByName["eagle_item_02"], "missing expected seeded item IDs")
        let item3Id = try E2EProbeUtil.unwrap(itemIdsByName["eagle_item_03"], "missing expected seeded item IDs")
        let item4Id = try E2EProbeUtil.unwrap(itemIdsByName["eagle_item_04"], "missing expected seeded item IDs")
        let item11Id = try E2EProbeUtil.unwrap(itemIdsByName["eagle_item_11"], "missing expected seeded item IDs")

        // 2. Seed v7_meta (triage pick/reject, stack, tag synonym, moodboard) and OCR JSON in isolated STATE_DIR
        let extStore = ExtendedMetadataStore()
        extStore.load(for: eagleURL)
        extStore.setTriage(.pick, for: [item0Id])
        extStore.setTriage(.reject, for: [item1Id])
        _ = extStore.createStack(name: "MigrateStack", memberIds: [item2Id, item3Id], leadItemId: item2Id)
        extStore.addTagSynonym(alias: "typo", canonical: "type")
        _ = extStore.addItemsToMoodboard([item0Id, item4Id])
        extStore.mergeOCRResults([
            item0Id: "EAGLE_OCR_PARITY_ALPHA_99",
            item4Id: "EAGLE_OCR_PARITY_BETA_88",
        ])
        extStore.mergeOCREmptyStamps([item1Id: "1000:64"])
        extStore.flushSync()

        let detectedCaches = TrovePaths.detectDerivedCaches(
            for: eagleURL,
            extraCandidateKeys: eagleStableKey.isEmpty ? [] : [eagleStableKey]
        )
        let cachesDetectedOk = detectedCaches.hasV7Meta && detectedCaches.hasOCR

        // 3. Snapshot every single file + exact bytes of SourceEagle.library before migration
        let sourceSnapshotBefore = snapshotDirectoryBytes(at: eagleURL)
        try E2EProbeUtil.expect(!sourceSnapshotBefore.isEmpty, "failed snapshotting source Eagle library bytes")

        // 4. Run APFS clonefile migration via TroveMigrateHandle (trove_migrate_eagle_start)
        let tMig0 = CFAbsoluteTimeGetCurrent()
        let opts = MigrationStartOptions(fileMode: .clonefile, migrateAICache: true, verifySHA256: true, dryRun: false)
        let migHandle = try E2EProbeUtil.unwrap(
            TroveMigrateHandle.start(
                sourcePath: eagleURL.path,
                destinationPath: migratedURL.path,
                stateDir: TrovePaths.stateRoot().path,
                options: opts
            ),
            "trove_migrate_eagle_start returned nil"
        )

        var finalSnap: MigrationPollSnapshot? = migHandle.poll()
        let migDeadline = Date().addingTimeInterval(25.0)
        while (finalSnap?.isDone != true) && Date() < migDeadline {
            try? await Task.sleep(nanoseconds: 25_000_000)
            finalSnap = migHandle.poll()
        }
        let migrateMs = (CFAbsoluteTimeGetCurrent() - tMig0) * 1000.0

        let volSupportsCloning = (try? eagleURL.resourceValues(forKeys: [.volumeSupportsFileCloningKey]).volumeSupportsFileCloning) == true
        let migSucceeded = (finalSnap?.isDone == true) && (finalSnap?.succeeded == true) && (finalSnap?.cancelled == false)
        let clonedCountOk = volSupportsCloning
            ? ((finalSnap?.clonedFiles ?? 0) >= seedCount)
            : (((finalSnap?.clonedFiles ?? 0) + (finalSnap?.copiedFiles ?? 0)) >= seedCount)

        let migratingLeftoversAfterSuccess = ((try? fm.contentsOfDirectory(atPath: caseDir.path)) ?? [])
            .filter { $0.contains(".migrating") }
        let noMigratingAfterSuccess = migratingLeftoversAfterSuccess.isEmpty

        // Verify source Eagle .library is 100% byte-for-byte untouched!
        let sourceSnapshotAfterMig = snapshotDirectoryBytes(at: eagleURL)
        let sourceUnchangedAfterMig = (sourceSnapshotBefore == sourceSnapshotAfterMig)

        // 5. Verify 100% parity on target .trovelib (items, folders, tags, smartFolders, triage, stacks, moodboards, OCR)
        var targetParityOk = false
        var targetParityDiag = ""

        if let migLib = TroveLibraryHandle(path: migratedURL.path, cacheDir: cacheDir.path),
           let migSum = migLib.summaryDict()
        {
            let kindOk = (migSum["libraryKind"] as? String) == "trove_managed"
            let keyStr = (migSum["library_key"] as? String) ?? ""
            let keyOk = keyStr.hasPrefix("trv_")
            let countOk = migLib.itemCount == seedCount
                && (migSum["aliveCount"] as? Int) == (seedCount - 1)
                && (migSum["deletedCount"] as? Int) == 1

            let rawTree = (migSum["folderTree"] as? [[String: Any]]) ?? []
            let parsedTree = rawTree.compactMap(FolderTreeNode.init(dict:))
            let hasNestedFolder = parsedTree.contains { node in
                node.name == "Architecture" && node.children.contains(where: { $0.name == "Brutalism" })
            }
            let hasTypoFolder = parsedTree.contains(where: { $0.name == "Typography" })
            let foldersOk = hasNestedFolder && hasTypoFolder

            let rawTags = (migSum["tags"] as? [[String: Any]]) ?? []
            var tagCounts: [String: Int] = [:]
            for t in rawTags {
                if let n = t["name"] as? String { tagCounts[n] = t["count"] as? Int ?? 0 }
            }
            let tagsOk = tagCounts["arch"] == 4 && tagCounts["concrete"] == 4
                && tagCounts["type"] == 4 && tagCounts["swiss"] == 4

            let rawSmarts = (migSum["smartFolders"] as? [[String: Any]]) ?? []
            let smartOk = rawSmarts.contains(where: { ($0["name"] as? String) == "HighRated" })

            let migIds = migLib.allItemIds()
            let b0 = migIds.firstIndex(of: item0Id).flatMap { migLib.itemBrief(itemIdx: UInt32($0)) }
            let b11 = migIds.firstIndex(of: item11Id).flatMap { migLib.itemBrief(itemIdx: UInt32($0)) }
            let itemFieldsOk = b0?.star == 5
                && b0?.annotation == "Brutalist concrete study"
                && b0?.url == "https://example.com/brutalism"
                && (b0?.tags.contains("arch") == true)
                && (b11?.isDeleted == true)

            let dbPath = migratedURL.appendingPathComponent("catalog.sqlite").path
            let sqlCheck = inspectMigratedCatalogSQLite(
                dbPath: dbPath, pickItemId: item0Id, rejectItemId: item1Id, ocrItem0Id: item0Id, ocrItem4Id: item4Id
            )

            targetParityOk = kindOk && keyOk && countOk && foldersOk && tagsOk && smartOk && itemFieldsOk && sqlCheck.allOk
            if !targetParityOk {
                targetParityDiag = "kind=\(kindOk) key=\(keyOk) cnt=\(countOk)(n=\(migLib.itemCount),alive=\(String(describing: migSum["aliveCount"])),del=\(String(describing: migSum["deletedCount"]))) folders=\(foldersOk) tags=\(tagsOk)(\(tagCounts)) smart=\(smartOk) itemFields=\(itemFieldsOk) sql=(\(sqlCheck.detail))"
            }
        } else {
            targetParityDiag = "failed to open MigratedNative.trovelib"
        }

        // 6. Mid-flight cancellation & `.migrating` zero-residue test
        let cancelSrcURL = caseDir.appendingPathComponent("CancelSource.library", isDirectory: true)
        let cancelDstURL = caseDir.appendingPathComponent("CancelTarget.trovelib", isDirectory: true)
        var cancelCleanOk = false
        var cancelDiag = ""

        if prepareCancelTestEagleLibrary(from: eagleURL, to: cancelSrcURL, extraCopies: 180) {
            let cancelOpts = MigrationStartOptions(fileMode: .copy, migrateAICache: false, verifySHA256: true, dryRun: false)
            var wasCancelled = false
            var cancelDone = false
            do {
                if let cancelHandle = TroveMigrateHandle.start(
                    sourcePath: cancelSrcURL.path,
                    destinationPath: cancelDstURL.path,
                    stateDir: TrovePaths.stateRoot().path,
                    options: cancelOpts
                ) {
                    cancelHandle.cancel()
                    let cDeadline = Date().addingTimeInterval(10.0)
                    var cSnap = cancelHandle.poll()
                    while (cSnap?.isDone != true) && Date() < cDeadline {
                        try? await Task.sleep(nanoseconds: 15_000_000)
                        cSnap = cancelHandle.poll()
                    }
                    cancelDone = (cSnap?.isDone == true)
                    wasCancelled = (cSnap?.cancelled == true)
                }
            }
            let leftoverMigrating = ((try? fm.contentsOfDirectory(atPath: caseDir.path)) ?? [])
                .filter { $0.contains(".migrating") }
            let dstAbsentIfCancelled = !wasCancelled || !fm.fileExists(atPath: cancelDstURL.path)
            cancelCleanOk = cancelDone && leftoverMigrating.isEmpty && dstAbsentIfCancelled
            if !cancelCleanOk {
                cancelDiag = "done=\(cancelDone) cancelled=\(wasCancelled) leftovers=\(leftoverMigrating) dstExists=\(fm.fileExists(atPath: cancelDstURL.path))"
            }
        } else {
            cancelDiag = "failed creating cancel test library"
        }

        let sourceStillUnchanged = (sourceSnapshotBefore == snapshotDirectoryBytes(at: eagleURL))
        let passed = cachesDetectedOk && migSucceeded && clonedCountOk
            && noMigratingAfterSuccess && sourceUnchangedAfterMig && sourceStillUnchanged
            && targetParityOk && cancelCleanOk

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? String(
                    format: "APFS clone migration %.1fms (cloned=%d, copied=%d, v7Meta=%@, ocr=%d), source .library 0 bytes changed, target .trovelib 100%% parity (items/folders/tags/smart/triage/ocr), cancel cleanup 0 .migrating residue",
                    migrateMs,
                    finalSnap?.clonedFiles ?? 0,
                    finalSnap?.copiedFiles ?? 0,
                    (finalSnap?.v7MetaMigrated == true) ? "yes" : "no",
                    finalSnap?.ocrMigratedCount ?? 0
                )
                : "cachesDet=\(cachesDetectedOk) migOk=\(migSucceeded)(err=\(finalSnap?.errorMessage ?? "nil")) cloneOk=\(clonedCountOk)(cloned=\(finalSnap?.clonedFiles ?? -1),copied=\(finalSnap?.copiedFiles ?? -1)) noMigTmp=\(noMigratingAfterSuccess) srcUnchanged=\(sourceUnchangedAfterMig && sourceStillUnchanged) parity=\(targetParityOk)[\(targetParityDiag)] cancel=\(cancelCleanOk)[\(cancelDiag)]",
            metrics: [
                "migrate_ms": (migrateMs * 100.0).rounded() / 100.0,
                "cloned_files": finalSnap?.clonedFiles ?? 0,
                "copied_files": finalSnap?.copiedFiles ?? 0,
                "ocr_migrated": finalSnap?.ocrMigratedCount ?? 0,
            ]
        )
    }
}

// MARK: - Helpers for StorageLifecycleProbe

private func snapshotDirectoryBytes(at root: URL) -> [String: Data] {
    let fm = FileManager.default
    let basePath = root.standardizedFileURL.path
    var out: [String: Data] = [:]
    guard let enumerator = fm.enumerator(
        at: root.standardizedFileURL,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: []
    ) else { return out }
    for case let fileURL as URL in enumerator {
        let isReg = (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
        guard isReg else { continue }
        let full = fileURL.standardizedFileURL.path
        let rel = full.hasPrefix(basePath + "/") ? String(full.dropFirst(basePath.count + 1)) : full
        if let data = try? Data(contentsOf: fileURL) { out[rel] = data }
    }
    return out
}

private func prepareCancelTestEagleLibrary(from baseEagle: URL, to dstEagle: URL, extraCopies: Int) -> Bool {
    let fm = FileManager.default
    try? fm.removeItem(at: dstEagle)
    do {
        try fm.copyItem(at: baseEagle, to: dstEagle)
        let imagesDir = dstEagle.appendingPathComponent("images", isDirectory: true)
        let entries = try fm.contentsOfDirectory(at: imagesDir, includingPropertiesForKeys: nil)
        guard let templateInfo = entries.first(where: { $0.pathExtension == "info" }),
              let templateMetaData = try? Data(contentsOf: templateInfo.appendingPathComponent("metadata.json")),
              var templateMeta = (try? JSONSerialization.jsonObject(with: templateMetaData)) as? [String: Any]
        else { return false }
        let padPayload = Data(repeating: 0xAB, count: 64 * 1024)
        for i in 0..<extraCopies {
            let newId = String(format: "CANCELITEM%04d", i)
            let infoDir = imagesDir.appendingPathComponent("\(newId).info", isDirectory: true)
            try fm.createDirectory(at: infoDir, withIntermediateDirectories: true)
            templateMeta["id"] = newId
            templateMeta["name"] = "cancel_img_\(i)"
            templateMeta["ext"] = "bin"
            try JSONSerialization.data(withJSONObject: templateMeta).write(to: infoDir.appendingPathComponent("metadata.json"))
            try padPayload.write(to: infoDir.appendingPathComponent("cancel_img_\(i).bin"))
        }
        return true
    } catch {
        return false
    }
}

private struct SQLiteMigrationCheck {
    let allOk: Bool
    let detail: String
}

private func inspectMigratedCatalogSQLite(
    dbPath: String,
    pickItemId: String,
    rejectItemId: String,
    ocrItem0Id: String,
    ocrItem4Id: String
) -> SQLiteMigrationCheck {
    let pickTriage = E2EProbeUtil.sqliteScalarInt64(dbPath: dbPath, sql: "SELECT triage FROM assets WHERE id = ?1", bindText: pickItemId).map(Int.init)
    let rejectTriage = E2EProbeUtil.sqliteScalarInt64(dbPath: dbPath, sql: "SELECT triage FROM assets WHERE id = ?1", bindText: rejectItemId).map(Int.init)
    let stacksCnt = Int(E2EProbeUtil.sqliteScalarInt64(dbPath: dbPath, sql: "SELECT COUNT(*) FROM stacks") ?? 0)
    let moodboardsCnt = Int(E2EProbeUtil.sqliteScalarInt64(dbPath: dbPath, sql: "SELECT COUNT(*) FROM moodboards") ?? 0)
    let synonymsCnt = Int(E2EProbeUtil.sqliteScalarInt64(dbPath: dbPath, sql: "SELECT COUNT(*) FROM tag_synonyms") ?? 0)
    let ocr0 = E2EProbeUtil.sqliteScalarString(dbPath: dbPath, sql: "SELECT text FROM asset_ocr WHERE asset_id = ?1", bindText: ocrItem0Id)
    let ocr4 = E2EProbeUtil.sqliteScalarString(dbPath: dbPath, sql: "SELECT text FROM asset_ocr WHERE asset_id = ?1", bindText: ocrItem4Id)

    let triageOk = (pickTriage == 1 && rejectTriage == 2)
    let workflowOk = (stacksCnt >= 1 && moodboardsCnt >= 1 && synonymsCnt >= 1)
    let ocrOk = (ocr0 == "EAGLE_OCR_PARITY_ALPHA_99" && ocr4 == "EAGLE_OCR_PARITY_BETA_88")
    let detail = "triage=(\(String(describing: pickTriage)),\(String(describing: rejectTriage))) stacks=\(stacksCnt) mood=\(moodboardsCnt) syn=\(synonymsCnt) ocr0=\(ocr0 ?? "nil") ocr4=\(ocr4 ?? "nil")"
    return SQLiteMigrationCheck(allOk: triageOk && workflowOk && ocrOk, detail: detail)
}

// MARK: - M3 Case 3: In-Place Mount (3-Level Tree + .git/node_modules/target Ignore + 0 Private Files)

@MainActor
private func runInPlaceMount3LevelIgnoreZeroPollution(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "storage", name: "storage_inplace_mount_3level_ignore_zero_pollution") {
        let caseDir = try E2EProbeUtil.makeTempDir("m3_inplace_mount_3level", under: tempRoot)
        let rootDir = caseDir.appendingPathComponent("StudioProject", isDirectory: true)
        let lvl1Dir = rootDir.appendingPathComponent("Photos", isDirectory: true)
        let lvl2Dir = lvl1Dir.appendingPathComponent("Studio", isDirectory: true)
        let lvl3Dir = lvl2Dir.appendingPathComponent("Final", isDirectory: true)
        let gitDir = rootDir.appendingPathComponent(".git/objects", isDirectory: true)
        let nmDir = rootDir.appendingPathComponent("node_modules/pkg", isDirectory: true)
        let targetDir = rootDir.appendingPathComponent("target/debug", isDirectory: true)
        let hiddenDir = rootDir.appendingPathComponent(".hidden_cache", isDirectory: true)
        let fm = FileManager.default

        for dir in [lvl3Dir, gitDir, nmDir, targetDir, hiddenDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let validFiles: [(URL, UTType, UInt8, UInt8, UInt8)] = [
            (rootDir.appendingPathComponent("root_hero.png"), .png, 210, 60, 60),
            (lvl1Dir.appendingPathComponent("day1.jpg"), .jpeg, 60, 190, 90),
            (lvl2Dir.appendingPathComponent("portrait.png"), .png, 60, 120, 220),
            (lvl3Dir.appendingPathComponent("deliverable.png"), .png, 220, 180, 40),
        ]
        for (u, ut, r, g, b) in validFiles {
            try E2EProbeUtil.expect(
                E2EProbeUtil.writeSyntheticImage(to: u, width: 48, height: 48, r: r, g: g, b: b, type: ut),
                "failed creating valid image \(u.lastPathComponent)"
            )
        }

        // Plant ignored media & dotfiles that must never be indexed
        _ = E2EProbeUtil.writeSyntheticImage(to: gitDir.appendingPathComponent("ignored_git.png"), width: 32, height: 32, r: 10, g: 10, b: 10, type: .png)
        _ = E2EProbeUtil.writeSyntheticImage(to: nmDir.appendingPathComponent("ignored_nm.png"), width: 32, height: 32, r: 20, g: 20, b: 20, type: .png)
        _ = E2EProbeUtil.writeSyntheticImage(to: targetDir.appendingPathComponent("ignored_target.png"), width: 32, height: 32, r: 30, g: 30, b: 30, type: .png)
        _ = E2EProbeUtil.writeSyntheticImage(to: hiddenDir.appendingPathComponent("ignored_hidden.png"), width: 32, height: 32, r: 40, g: 40, b: 40, type: .png)
        try? "ref: refs/heads/main\n".data(using: .utf8)?.write(to: rootDir.appendingPathComponent(".git/HEAD"))
        try? Data([0x00, 0x01, 0x02]).write(to: rootDir.appendingPathComponent(".DS_Store"))

        // 1. Validate system directory protection
        func isForbidden(_ p: String) -> Bool {
            if case .forbiddenSystemDirectory = AppState.validateInPlaceMountPath(p) { return true }
            return false
        }
        let sysGuardOk = isForbidden("/") && isForbidden("/System") && isForbidden("/Applications") && isForbidden(NSHomeDirectory())
        let validCheckOk: Bool = {
            if case .valid = AppState.validateInPlaceMountPath(rootDir.path) { return true }
            return false
        }()

        // 2. Snapshot every single directory & file byte inside rootDir BEFORE mount
        let snapBefore = snapshotDirectoryEntriesAndBytes(at: rootDir)

        let appState = AppState()
        appState.isLiveUITestMode = true
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let mountInfo: InPlaceMountResult
        switch await appState.mountInPlaceFolder(path: rootDir.path, name: "StudioProject", ignoreGlobs: InPlaceMountOptions.defaultIgnoreGlobs) {
        case .success(let info): mountInfo = info
        case .failure(let err): throw ProbeFailure("mountInPlaceFolder failed: \(err.localizedDescription)")
        }

        // 3. Snapshot rootDir AFTER mount & scan -> must have 0 added/modified files or dirs!
        let snapAfter = snapshotDirectoryEntriesAndBytes(at: rootDir)
        let addedDirs = snapAfter.dirs.subtracting(snapBefore.dirs)
        let addedFiles = Set(snapAfter.files.keys).subtracting(Set(snapBefore.files.keys))
        let zeroPollutionOk = (snapBefore.dirs == snapAfter.dirs) && (snapBefore.files == snapAfter.files)

        // 4. Verify indexed items == 4 (ignoring .git / node_modules / target / .hidden_cache / .DS_Store)
        var indexedNames = Set<String>()
        if let lib = appState.libHandle {
            for i in 0..<lib.itemCount {
                if let b = lib.itemBrief(itemIdx: UInt32(i)) { indexedNames.insert(b.name) }
            }
        }
        let expectedNames: Set<String> = ["root_hero", "day1", "portrait", "deliverable"]
        let itemsExactOk = (mountInfo.itemCount == 4) && (appState.aliveCount == 4) && (indexedNames == expectedNames)

        // 5. Verify 3-level physical directory hierarchy (Photos -> Studio -> Final) with source == "fs"
        let physTree = appState.physicalFolderTree
        let level1Node = physTree.first(where: { $0.name == "Photos" && $0.isPhysicalFS })
        let level2Node = level1Node?.children.first(where: { $0.name == "Studio" && $0.isPhysicalFS })
        let level3Node = level2Node?.children.first(where: { $0.name == "Final" && $0.isPhysicalFS })
        let hierarchyOk = (level1Node != nil) && (level2Node != nil) && (level3Node != nil)

        // 6. Verify single Rust FSEvents architecture (LibraryWatcher.swift disabled for In-Place) & catalog outside root
        let watcherDisabledOk = (appState.libraryWatcher == nil) && appState.isInPlaceLibrary
        let externalCatalogDir = TrovePaths.stateRoot().appendingPathComponent("inplace", isDirectory: true)
        let externalCatalogOk = fm.fileExists(atPath: externalCatalogDir.path)

        let passed = sysGuardOk && validCheckOk && zeroPollutionOk && itemsExactOk && hierarchyOk && watcherDisabledOk && externalCatalogOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? String(
                    format: "In-Place mounted 3-level tree (4 assets, .git/node_modules/target/hidden ignored), 0 private files added to user dir, LibraryWatcher disabled, scan=%.1fms",
                    mountInfo.elapsedMs
                )
                : "sysGuard=\(sysGuardOk) valid=\(validCheckOk) zeroPoll=\(zeroPollutionOk)(+dirs=\(addedDirs),+files=\(addedFiles)) itemsOk=\(itemsExactOk)(cnt=\(mountInfo.itemCount),names=\(indexedNames)) treeOk=\(hierarchyOk) watcherOff=\(watcherDisabledOk) extCat=\(externalCatalogOk)",
            metrics: [
                "indexed_items": mountInfo.itemCount,
                "physical_folders": mountInfo.folderCount,
                "added_private_files": addedFiles.count + addedDirs.count,
                "initial_scan_ms": (mountInfo.elapsedMs * 100.0).rounded() / 100.0,
            ]
        )
    }
}

// MARK: - M3 Case 4: In-Place External Rename/Move 50 Files -> reconcilePaths Preserves asset_id, Tags, Triage & Workflows

@MainActor
private func runInPlaceExternalMoveRenameReconcile50(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "storage", name: "storage_inplace_external_move_rename_reconcile_50") {
        let caseDir = try E2EProbeUtil.makeTempDir("m3_inplace_reconcile50", under: tempRoot)
        let rootDir = caseDir.appendingPathComponent("MoveTrackRoot", isDirectory: true)
        let incomingDir = try E2EProbeUtil.makeTempDir("Incoming", under: rootDir)
        let archiveDir = try E2EProbeUtil.makeTempDir("Archive", under: rootDir)
        let journalDir = try E2EProbeUtil.makeTempDir("journal", under: caseDir)
        let fm = FileManager.default

        let basePNG = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 24, height: 24, r: 90, g: 165, b: 230, type: .png),
            "failed encoding base PNG"
        )

        let fileTotal = 50
        var origURLs: [URL] = []
        origURLs.reserveCapacity(fileTotal)
        for i in 0..<fileTotal {
            var bytes = basePNG
            bytes.appendBE(UInt32(0x5000 + i))
            let fileURL = incomingDir.appendingPathComponent(String(format: "batch_%02d.png", i))
            try bytes.write(to: fileURL)
            origURLs.append(fileURL)
        }

        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle.openInPlace(
                rootDir: rootDir.path,
                stateDir: TrovePaths.stateRoot().path,
                options: InPlaceMountOptions(name: "MoveTrackRoot", ignoreGlobs: InPlaceMountOptions.defaultIgnoreGlobs, fullScan: true)
            ),
            "TroveLibraryHandle.openInPlace returned nil"
        )
        try E2EProbeUtil.expect(lib.itemCount == fileTotal, "initial scan expected \(fileTotal) items, got \(lib.itemCount)")

        var idByName: [String: String] = [:]
        for i in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(i)) { idByName[b.name] = b.id }
        }
        let id0 = try E2EProbeUtil.unwrap(idByName["batch_00"], "missing tracked batch_00/batch_01 IDs")
        let id1 = try E2EProbeUtil.unwrap(idByName["batch_01"], "missing tracked batch_00/batch_01 IDs")

        // Apply tags, star & SQLite workflow metadata (triage + stack + moodboard) before external moves
        _ = lib.updateItems(
            ids: [id0, id1],
            spec: ["star": 5, "addTags": ["hero-keep", "reconcile-track"]],
            journalDir: journalDir.path
        )
        let extStore = ExtendedMetadataStore()
        extStore.load(for: rootDir, libraryKind: .inPlaceFolder, libHandle: lib)
        extStore.setTriage(.pick, for: [id0])
        extStore.setTriage(.reject, for: [id1])
        _ = extStore.createStack(name: "InPlaceKeepStack", memberIds: [id0, id1], leadItemId: id0)
        _ = extStore.addItemsToMoodboard([id0, id1])
        extStore.flushSync()

        // Externally rename batch_00 in-place and move batch_01..49 into Archive/ (50 files total)
        var changedPaths: [String] = []
        changedPaths.reserveCapacity(fileTotal * 2)
        let renamed0URL = incomingDir.appendingPathComponent("batch_00_renamed.png")
        let moved1URL = archiveDir.appendingPathComponent("batch_01_moved.png")
        try fm.moveItem(at: origURLs[0], to: renamed0URL)
        changedPaths.append(contentsOf: [origURLs[0].path, renamed0URL.path])

        try fm.moveItem(at: origURLs[1], to: moved1URL)
        changedPaths.append(contentsOf: [origURLs[1].path, moved1URL.path])

        for i in 2..<fileTotal {
            let dst = archiveDir.appendingPathComponent(String(format: "batch_%02d_moved.png", i))
            try fm.moveItem(at: origURLs[i], to: dst)
            changedPaths.append(contentsOf: [origURLs[i].path, dst.path])
        }

        // Deterministic synchronous incremental reconcile
        let tRec0 = CFAbsoluteTimeGetCurrent()
        let report = lib.reconcilePaths(changedPaths, fullScan: false)
        let reconcileMs = (CFAbsoluteTimeGetCurrent() - tRec0) * 1000.0

        let allIdsAfter = lib.allItemIds()
        let idx0After = allIdsAfter.firstIndex(of: id0).map { UInt32($0) }
        let idx1After = allIdsAfter.firstIndex(of: id1).map { UInt32($0) }
        let brief0After = idx0After.flatMap { lib.itemBrief(itemIdx: $0) }
        let brief1After = idx1After.flatMap { lib.itemBrief(itemIdx: $0) }
        let path0After = idx0After.flatMap { lib.originalPath(itemIdx: $0) } ?? ""
        let path1After = idx1After.flatMap { lib.originalPath(itemIdx: $0) } ?? ""

        let countExactOk = (lib.itemCount == fileTotal)
        let idsPreservedOk = (idx0After != nil) && (idx1After != nil)
        let pathsUpdatedOk = path0After.hasSuffix("Incoming/batch_00_renamed.png")
            && path1After.hasSuffix("Archive/batch_01_moved.png")
        let tagsAndStarOk = brief0After?.star == 5
            && brief1After?.star == 5
            && (brief0After?.tags.contains("hero-keep") == true)
            && (brief1After?.tags.contains("reconcile-track") == true)
            && (brief0After?.missing != true)
            && (brief1After?.missing != true)

        // Reload ExtendedMetadataStore freshly from SQLite and assert 100% workflow retention
        let extAfter = ExtendedMetadataStore()
        extAfter.load(for: rootDir, libraryKind: .inPlaceFolder, libHandle: lib)
        let workflowsOk = extAfter.triageFlag(for: id0) == .pick
            && extAfter.triageFlag(for: id1) == .reject
            && extAfter.stack(containing: id0)?.memberIds.contains(id1) == true
            && (extAfter.doc.moodboards.first?.items.contains(where: { $0.itemId == id0 }) == true)
            && (extAfter.doc.moodboards.first?.items.contains(where: { $0.itemId == id1 }) == true)

        let passed = (report != nil) && countExactOk && idsPreservedOk && pathsUpdatedOk && tagsAndStarOk && workflowsOk

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? String(
                    format: "50-file external rename/move reconciled in %.2fms (moved=%d), asset_id/tags/star/triage/stack/moodboard 100%% preserved",
                    reconcileMs, report?.moved ?? 0
                )
                : "rep=\(report != nil) cnt=\(lib.itemCount)/\(fileTotal) idsOk=\(idsPreservedOk) pathsOk=\(pathsUpdatedOk)(p0=\(path0After),p1=\(path1After)) tagsStar=\(tagsAndStarOk) wfOk=\(workflowsOk) ms=\(String(format: "%.2f", reconcileMs))",
            metrics: [
                "files_moved": fileTotal,
                "reconcile_50_ms": (reconcileMs * 100.0).rounded() / 100.0,
                "report_moved": report?.moved ?? 0,
            ]
        )
    }
}

// MARK: - M3 Case 5: In-Place Safe Delete -> Confirm State -> Hide (is_deleted=1) -> Rescan Stays Hidden -> Undo & Restore

@MainActor
private func runInPlaceSafeDeleteHideRescanRestoreUndo(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "storage", name: "storage_inplace_safe_delete_hide_rescan_restore_undo") {
        let caseDir = try E2EProbeUtil.makeTempDir("m3_inplace_safe_delete", under: tempRoot)
        let rootDir = try E2EProbeUtil.makeTempDir("SafeDeleteRoot", under: caseDir)
        let fm = FileManager.default

        let alphaURL = rootDir.appendingPathComponent("alpha.png")
        let betaURL = rootDir.appendingPathComponent("beta.png")
        let gammaURL = rootDir.appendingPathComponent("gamma.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: alphaURL, width: 32, height: 32, r: 220, g: 70, b: 70, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: betaURL, width: 32, height: 32, r: 70, g: 220, b: 90, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: gammaURL, width: 32, height: 32, r: 70, g: 110, b: 230, type: .png),
            "failed seeding test PNGs"
        )
        let alphaBytesBefore = try Data(contentsOf: alphaURL)

        let appState = AppState()
        appState.isLiveUITestMode = true
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let mountRes = await appState.mountInPlaceFolder(path: rootDir.path, name: "SafeDeleteRoot")
        guard case .success = mountRes, let lib = appState.libHandle, appState.aliveCount == 3 else {
            throw ProbeFailure("failed mounting SafeDeleteRoot (alive=\(appState.aliveCount))")
        }

        var alphaIdx: UInt32? = nil
        var alphaId = ""
        for i in 0..<lib.itemCount {
            let idx = UInt32(i)
            if let b = lib.itemBrief(itemIdx: idx), b.name == "alpha" {
                alphaIdx = idx
                alphaId = b.id
                break
            }
        }
        let targetIdx = try E2EProbeUtil.unwrap(
            alphaId.isEmpty ? nil : alphaIdx,
            "could not locate alpha item in mounted in-place library"
        )

        // 1. Trigger moveSelectedToTrash() -> MUST pause in safe confirmation state (not delete immediately!)
        var confirmedCallbackFired = false
        appState.setSelection([targetIdx], primary: targetIdx)
        appState.moveSelectedToTrash { confirmedCallbackFired = true }

        let confirmStateOk = appState.pendingInPlaceDeleteItems.count == 1
            && appState.pendingInPlaceDeleteItems[0].id == alphaId
            && appState.aliveCount == 3
            && appState.deletedCount == 0
            && !confirmedCallbackFired

        // 2. Execute default safe hide (is_deleted = 1) -> disk untouched + callback fires
        appState.hideInPlaceSelectedItems()
        let hideDone = await E2EProbeUtil.waitUntil(timeout: 5.0) {
            appState.pendingInPlaceDeleteItems.isEmpty && appState.deletedCount == 1 && appState.aliveCount == 2
        }
        let diskIntactAfterHide = fm.fileExists(atPath: alphaURL.path)
            && ((try? Data(contentsOf: alphaURL)) == alphaBytesBefore)

        // 3. Full reconcile rescan -> hidden item MUST NOT reappear!
        _ = await appState.reconcileInPlaceLibrary(changedPaths: [], fullScan: true, silent: true)
        let hiddenBriefAfterRescan = appState.itemIndex(forItemId: alphaId).flatMap { lib.itemBrief(itemIdx: $0) }
        let rescanKeepsHiddenOk = appState.aliveCount == 2
            && appState.deletedCount == 1
            && (hiddenBriefAfterRescan?.isDeleted == true)
            && fm.fileExists(atPath: alphaURL.path)

        // 4. Cmd+Z Undo restores hidden item cleanly
        appState.undoLast()
        let undoRestoredOk = await E2EProbeUtil.waitUntil(timeout: 5.0) {
            appState.aliveCount == 3 && appState.deletedCount == 0
        }

        // 5. Re-hide then restore explicitly via restoreSelectedFromTrash() from .trash ("已隐藏") scope
        if let reIdx = appState.itemIndex(forItemId: alphaId) {
            appState.setSelection([reIdx], primary: reIdx)
            appState.moveSelectedToTrash()
            appState.hideInPlaceSelectedItems()
        }
        let reHideDone = await E2EProbeUtil.waitUntil(timeout: 5.0) {
            appState.deletedCount == 1 && appState.aliveCount == 2
        }
        appState.setScope(.trash)
        if let trashIdx = appState.itemIndex(forItemId: alphaId) {
            appState.setSelection([trashIdx], primary: trashIdx)
            appState.restoreSelectedFromTrash()
        }
        let restoredAfterExplicit = await E2EProbeUtil.waitUntil(timeout: 5.0) {
            appState.aliveCount == 3 && appState.deletedCount == 0
        }
        let explicitRestoreOk = reHideDone && restoredAfterExplicit

        // 6. Verify alias-only rename default in In-Place mode does not touch disk filename
        appState.setScope(.all)
        var aliasRenameOk = false
        if let curIdx = appState.itemIndex(forItemId: alphaId) {
            appState.setSelection([curIdx], primary: curIdx)
            appState.renameItem(itemIdx: curIdx, newName: "AlphaDisplayAlias", renameDiskFile: false)
            let renamed = await E2EProbeUtil.waitUntil(timeout: 5.0) {
                guard let idx = appState.itemIndex(forItemId: alphaId) else { return false }
                return lib.itemBrief(itemIdx: idx)?.name == "AlphaDisplayAlias"
            }
            aliasRenameOk = renamed && fm.fileExists(atPath: alphaURL.path)
        }

        // 7. Verify opt-in "don't ask again" skip-confirm preference for index-only hide,
        // while `promptMoveSelectedToSystemTrash()` STILL enforces confirmation sheet.
        var skipConfirmPrefOk = false
        if let curIdx = appState.itemIndex(forItemId: alphaId) {
            appState.setSelection([curIdx], primary: curIdx)
            appState.moveSelectedToTrash()
            let enteredConfirmBeforeOptIn = (appState.pendingInPlaceDeleteItems.count == 1)
            appState.hideInPlaceSelectedItems(rememberSkipConfirm: true)
            let hiddenWithRemember = await E2EProbeUtil.waitUntil(timeout: 5.0) {
                appState.skipInPlaceHideConfirm && appState.deletedCount == 1 && appState.aliveCount == 2
            }
            appState.undoLast()
            let undoneForSkipCheck = await E2EProbeUtil.waitUntil(timeout: 5.0) {
                appState.aliveCount == 3 && appState.deletedCount == 0
            }
            if undoneForSkipCheck, let idx2 = appState.itemIndex(forItemId: alphaId) {
                var immediateCallbackFired = false
                appState.setSelection([idx2], primary: idx2)
                appState.moveSelectedToTrash { immediateCallbackFired = true }
                let bypassedConfirmSheet = appState.pendingInPlaceDeleteItems.isEmpty
                let immediateHidden = await E2EProbeUtil.waitUntil(timeout: 5.0) {
                    appState.deletedCount == 1 && appState.aliveCount == 2 && immediateCallbackFired
                }
                let diskStillIntact = fm.fileExists(atPath: alphaURL.path)
                appState.undoLast()
                let undoneAgain = await E2EProbeUtil.waitUntil(timeout: 5.0) {
                    appState.aliveCount == 3 && appState.deletedCount == 0
                }
                var directSystemTrashStillPrompts = false
                if undoneAgain, let idx3 = appState.itemIndex(forItemId: alphaId) {
                    appState.setSelection([idx3], primary: idx3)
                    appState.promptMoveSelectedToSystemTrash()
                    directSystemTrashStillPrompts = (appState.pendingInPlaceDeleteItems.count == 1
                        && appState.pendingInPlaceDeleteItems[0].id == alphaId)
                    appState.cancelPendingInPlaceDelete()
                }
                appState.setSkipInPlaceHideConfirm(false)
                var reEnabledPrompts = false
                if let idx4 = appState.itemIndex(forItemId: alphaId) {
                    appState.setSelection([idx4], primary: idx4)
                    appState.moveSelectedToTrash()
                    reEnabledPrompts = (appState.pendingInPlaceDeleteItems.count == 1)
                    appState.cancelPendingInPlaceDelete()
                }
                skipConfirmPrefOk = enteredConfirmBeforeOptIn
                    && hiddenWithRemember
                    && bypassedConfirmSheet
                    && immediateHidden
                    && diskStillIntact
                    && directSystemTrashStillPrompts
                    && reEnabledPrompts
            }
        }

        let passed = confirmStateOk && hideDone && confirmedCallbackFired && diskIntactAfterHide
            && rescanKeepsHiddenOk && undoRestoredOk && explicitRestoreOk && aliasRenameOk
            && skipConfirmPrefOk

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "In-Place moveSelectedToTrash entered safe confirm -> hide (is_deleted=1) kept disk intact -> fullScan reconcile did NOT resurrect -> Cmd+Z undo, explicit restore, alias-only rename, opt-in skip-confirm direct hide & forced system-trash confirm all passed"
                : "confirm=\(confirmStateOk) hideDone=\(hideDone) cb=\(confirmedCallbackFired) diskIntact=\(diskIntactAfterHide) rescanHidden=\(rescanKeepsHiddenOk)(alive=\(appState.aliveCount),del=\(appState.deletedCount)) undo=\(undoRestoredOk) restore=\(explicitRestoreOk) aliasRen=\(aliasRenameOk) skipPref=\(skipConfirmPrefOk)",
            metrics: [
                "alive_final": appState.aliveCount,
                "deleted_final": appState.deletedCount,
            ]
        )
    }
}

// MARK: - M3 Case 6: Folder Privacy (mcp_visible=0 & ai_indexing_allowed=0) Downward Inheritance + MCP 0-Leak & AI Guard

@MainActor
private func runPrivacyInheritanceMCPZeroLeakAndAIGuard(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "storage", name: "storage_privacy_inheritance_mcp_zero_leak_and_ai_guard") {
        let caseDir = try E2EProbeUtil.makeTempDir("m3_privacy_mcp_ai", under: tempRoot)
        let libURL = caseDir.appendingPathComponent("PrivacyVault.trovelib", isDirectory: true)
        let seedsDir = try E2EProbeUtil.makeTempDir("Seeds", under: caseDir)
        let journalDir = try E2EProbeUtil.makeTempDir("journal", under: caseDir)

        let secretParentImg = seedsDir.appendingPathComponent("secret_parent_doc.png")
        let secretChildImg = seedsDir.appendingPathComponent("secret_child_blueprint.png")
        let publicImg = seedsDir.appendingPathComponent("public_showcase.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: secretParentImg, width: 40, height: 40, r: 200, g: 50, b: 50, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: secretChildImg, width: 40, height: 40, r: 180, g: 40, b: 90, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: publicImg, width: 40, height: 40, r: 40, g: 180, b: 120, type: .png),
            "failed creating synthetic images"
        )

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, name: "PrivacyVault", timeout: 5.0)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let parentFolderId = E2EProbeUtil.extractId(from: lib.runAction(name: "folder.create", params: ["name": "Confidential"], dryRun: false, journalDir: journalDir.path))
        let childFolderId = E2EProbeUtil.extractId(from: lib.runAction(name: "folder.create", params: ["name": "SubSecret", "parent_id": parentFolderId], dryRun: false, journalDir: journalDir.path))
        let publicFolderId = E2EProbeUtil.extractId(from: lib.runAction(name: "folder.create", params: ["name": "PublicDocs"], dryRun: false, journalDir: journalDir.path))

        let impRes = lib.runAction(
            name: "import.files",
            params: ["paths": [secretParentImg.path, secretChildImg.path, publicImg.path]],
            dryRun: false,
            journalDir: journalDir.path
        )
        try E2EProbeUtil.expect(
            (impRes?["status"] as? String) == "success"
                && !parentFolderId.isEmpty && !childFolderId.isEmpty && !publicFolderId.isEmpty
                && lib.itemCount == 3,
            "failed seeding folders/items: folders=[\(parentFolderId),\(childFolderId),\(publicFolderId)] cnt=\(lib.itemCount)"
        )

        var idByName: [String: String] = [:]
        for i in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(i)) { idByName[b.name] = b.id }
        }
        let parentItemId = try E2EProbeUtil.unwrap(idByName["secret_parent_doc"], "missing seeded item IDs: \(idByName)")
        let childItemId = try E2EProbeUtil.unwrap(idByName["secret_child_blueprint"], "missing seeded item IDs: \(idByName)")
        let publicItemId = try E2EProbeUtil.unwrap(idByName["public_showcase"], "missing seeded item IDs: \(idByName)")

        _ = lib.updateItems(ids: [parentItemId], spec: ["addFolders": [parentFolderId]], journalDir: journalDir.path)
        _ = lib.updateItems(ids: [childItemId], spec: ["addFolders": [childFolderId]], journalDir: journalDir.path)
        _ = lib.updateItems(ids: [publicItemId], spec: ["addFolders": [publicFolderId]], journalDir: journalDir.path)
        appState.refreshSummary()

        // Set privacy ONLY on parent folder `Confidential` (NOT directly on `SubSecret`) to verify downward inheritance!
        appState.setFolderPrivacy(folderId: parentFolderId, aiIndexingAllowed: false, mcpVisible: false)
        let privacyApplied = await E2EProbeUtil.waitUntil(timeout: 5.0) {
            let childEff = appState.effectiveFolderPrivacy(for: childFolderId)
            return !childEff.aiIndexingAllowed && !childEff.mcpVisible
        }

        let parentIdx = appState.itemIndex(forItemId: parentItemId)
        let childIdx = appState.itemIndex(forItemId: childItemId)
        let publicIdx = appState.itemIndex(forItemId: publicItemId)

        let childFlags = childIdx.map { lib.itemPrivacyFlags(itemIdx: $0) } ?? ItemPrivacyFlags(rawValue: 0)
        let publicFlags = publicIdx.map { lib.itemPrivacyFlags(itemIdx: $0) } ?? ItemPrivacyFlags(rawValue: 0)

        let aiGuardOk = privacyApplied
            && (parentIdx.map { !appState.isAIIndexingAllowed(itemIdx: $0) } ?? false)
            && (childIdx.map { !appState.isAIIndexingAllowed(itemIdx: $0) } ?? false)
            && (publicIdx.map { appState.isAIIndexingAllowed(itemIdx: $0) } ?? false)
            && childFlags.noAI && childFlags.noMCP
            && !publicFlags.noAI && !publicFlags.noMCP

        let swiftMCPVisibilityOk = (parentIdx.map { !appState.isMCPVisible(itemIdx: $0) } ?? false)
            && (childIdx.map { !appState.isMCPVisible(itemIdx: $0) } ?? false)
            && (publicIdx.map { appState.isMCPVisible(itemIdx: $0) } ?? false)

        // Flush SQLite WAL so external trove-mcp process reads latest privacy flags immediately
        _ = lib.checkpoint(truncate: true)

        // End-to-end MCP server `mcp_context = true` zero-leak check via in-place `TroveVerify --mcp`
        var mcpZeroLeakOk = false
        var mcpDiag = ""
        let requests: [[String: Any]] = [
            [
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": "2024-11-05", "capabilities": [:], "clientInfo": ["name": "TroveVerify", "version": "1.0"]],
            ],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "search_items", "arguments": [:]]],
            ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "search_items", "arguments": ["q": "secret"]]],
            ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "item_get", "arguments": ["id": childItemId]]],
            ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "list_folders", "arguments": [:]]],
        ]
        let mcpRun = E2EProbeUtil.runInPlaceMCP(libraryPath: libURL.path, requests: requests)
        if mcpRun.exitCode == 0 {
            let rAll = E2EProbeUtil.parseMCPToolResult(mcpRun.responses[2])
            let rSecret = E2EProbeUtil.parseMCPToolResult(mcpRun.responses[3])
            let rGetChild = E2EProbeUtil.parseMCPToolResult(mcpRun.responses[4])
            let rFolders = E2EProbeUtil.parseMCPToolResult(mcpRun.responses[5])

            let allSearchClean = !rAll.isError
                && rAll.text.contains("public_showcase")
                && !rAll.text.contains("secret_parent_doc")
                && !rAll.text.contains("secret_child_blueprint")
                && !rAll.text.contains(parentItemId)
                && !rAll.text.contains(childItemId)

            let secretQueryZero: Bool = {
                guard !rSecret.isError, let obj = rSecret.obj else { return false }
                let total = (obj["total"] as? NSNumber)?.intValue ?? -1
                let items = (obj["items"] as? [[String: Any]]) ?? []
                return total == 0 && items.isEmpty
            }()

            let childItemGetBlocked = rGetChild.isError
                || (!rGetChild.text.contains("secret_child_blueprint") && !rGetChild.text.contains(childItemId))

            let foldersClean = !rFolders.isError
                && rFolders.text.contains("PublicDocs")
                && !rFolders.text.contains("Confidential")
                && !rFolders.text.contains("SubSecret")
                && !rFolders.text.contains(parentFolderId)
                && !rFolders.text.contains(childFolderId)

            mcpZeroLeakOk = allSearchClean && secretQueryZero && childItemGetBlocked && foldersClean
            if !mcpZeroLeakOk {
                mcpDiag = "allClean=\(allSearchClean) secZero=\(secretQueryZero) getBlk=\(childItemGetBlocked) fldClean=\(foldersClean)"
            }
        } else {
            mcpDiag = "in-place --mcp exited \(mcpRun.exitCode)"
        }

        let passed = aiGuardOk && swiftMCPVisibilityOk && mcpZeroLeakOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Downward folder privacy inheritance verified (Confidential -> SubSecret): ai_indexing_allowed=false, mcp_visible=false, trove-mcp search/item_get/list_folders 0-byte leak"
                : "aiGuard=\(aiGuardOk)(privApp=\(privacyApplied),childFlags=\(childFlags.rawValue)) swiftMCP=\(swiftMCPVisibilityOk) mcpZeroLeak=\(mcpZeroLeakOk)[\(mcpDiag)]",
            metrics: [
                "child_privacy_flags": Int(childFlags.rawValue),
                "mcp_zero_leak": mcpZeroLeakOk ? 1 : 0,
            ]
        )
    }
}

// MARK: - M3 Case 7: Synthetic EXIF JPEG + ComfyUI/A1111 PNG -> EXIF Condition Filter & AI Prompt Search

@MainActor
private func runExifJpegAndAiPngFilterAndSearch(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "storage", name: "storage_exif_jpeg_and_ai_png_filter_and_search") {
        let caseDir = try E2EProbeUtil.makeTempDir("m3_exif_ai_probe", under: tempRoot)
        let seedsDir = try E2EProbeUtil.makeTempDir("Seeds", under: caseDir)
        let cacheDir = try E2EProbeUtil.makeTempDir("cache", under: caseDir)
        let journalDir = try E2EProbeUtil.makeTempDir("journal", under: caseDir)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "MetaProbeVault")

        // 1. Synthesize 2 EXIF JPEGs (Leica Q3 28mm ISO 800 vs Sony A7RV 85mm ISO 100)
        let leicaURL = seedsDir.appendingPathComponent("street_leica.jpg")
        let sonyURL = seedsDir.appendingPathComponent("portrait_sony.jpg")
        let a1111URL = seedsDir.appendingPathComponent("render_a1111.png")
        let comfyURL = seedsDir.appendingPathComponent("render_comfy.png")

        let a1111Params = """
        cyberpunk neon rain alley, cinematic volumetric fog, masterpiece
        Negative prompt: blurry, lowres, watermark
        Steps: 28, Sampler: DPM++ 2M Karras, CFG scale: 7.5, Seed: 314159265, Size: 512x512, Model: JuggernautXL_v9
        """
        let comfyPromptJSON = """
        {"1":{"class_type":"CheckpointLoaderSimple","inputs":{"ckpt_name":"flux1-dev-fp8.safetensors"}},"2":{"class_type":"CLIPTextEncode","inputs":{"text":"ethereal botanical glasshouse morning mist"}},"3":{"class_type":"CLIPTextEncode","inputs":{"text":"plastic artifacts"}},"4":{"class_type":"KSampler","inputs":{"seed":987654321,"steps":24,"cfg":3.5,"sampler_name":"euler","scheduler":"normal","positive":["2",0],"negative":["3",0]}}}
        """

        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticExifJPEG(
                to: leicaURL, width: 64, height: 48, r: 190, g: 130, b: 80,
                make: "Leica Camera AG", model: "LEICA Q3", lens: "SUMMILUX 1:1.7/28 ASPH.",
                iso: 800, aperture: 1.7, focalLength: 28.0, shutterSec: 0.004
            )
            && E2EProbeUtil.writeSyntheticExifJPEG(
                to: sonyURL, width: 64, height: 48, r: 80, g: 130, b: 190,
                make: "SONY", model: "ILCE-7RM5", lens: "FE 85mm F1.4 GM",
                iso: 100, aperture: 4.0, focalLength: 85.0, shutterSec: 0.01
            )
            && writeSyntheticPNGWithTextChunk(
                to: a1111URL, width: 48, height: 48, r: 160, g: 60, b: 220,
                keyword: "parameters", value: a1111Params
            )
            && writeSyntheticPNGWithTextChunk(
                to: comfyURL, width: 48, height: 48, r: 50, g: 195, b: 140,
                keyword: "prompt", value: comfyPromptJSON
            ),
            "failed generating synthetic EXIF JPEG / AI PNG fixtures"
        )

        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle(path: libURL.path, cacheDir: cacheDir.path),
            "failed opening MetaProbeVault.trovelib"
        )

        let impRes = lib.runAction(
            name: "import.files",
            params: ["paths": [leicaURL.path, sonyURL.path, a1111URL.path, comfyURL.path]],
            dryRun: false,
            journalDir: journalDir.path
        )
        try E2EProbeUtil.expect(
            (impRes?["status"] as? String) == "success" && lib.itemCount == 4,
            "import failed: cnt=\(lib.itemCount) res=\(String(describing: impRes))"
        )

        var idxByName: [String: UInt32] = [:]
        for i in 0..<lib.itemCount {
            let idx = UInt32(i)
            if let b = lib.itemBrief(itemIdx: idx) { idxByName[b.name] = idx }
        }

        // 2. Verify extracted EXIF & AI metadata on item detail JSON
        let leicaExif = idxByName["street_leica"].flatMap { lib.itemExif(itemIdx: $0) }
        let a1111Meta = idxByName["render_a1111"].flatMap { lib.itemAIMeta(itemIdx: $0) }
        let comfyMeta = idxByName["render_comfy"].flatMap { lib.itemAIMeta(itemIdx: $0) }

        let exifParsedOk = (leicaExif?.camera?.localizedCaseInsensitiveContains("LEICA Q3") == true)
            && ((leicaExif?.iso ?? 0) == 800.0)
            && abs((leicaExif?.aperture ?? 0) - 1.7) < 0.05
            && abs((leicaExif?.focalLength ?? 0) - 28.0) < 0.5
            && (leicaExif?.colorSpace == "sRGB")

        let aiParsedOk = (a1111Meta?.generator?.lowercased() == "a1111")
            && (a1111Meta?.modelName == "JuggernautXL_v9")
            && (a1111Meta?.seed == "314159265")
            && (a1111Meta?.prompt.contains("volumetric fog") == true)
            && (a1111Meta?.negativePrompt.contains("watermark") == true)
            && (comfyMeta?.generator?.lowercased() == "comfyui")
            && (comfyMeta?.modelName == "flux1-dev-fp8.safetensors")
            && (comfyMeta?.seed == "987654321")
            && (comfyMeta?.prompt.contains("botanical glasshouse") == true)

        // 3. Camera EXIF condition filtering via runQueryV2
        let leicaCondJSON = #"[{"match":"AND","rules":[{"property":"camera","method":"contain","value":"LEICA Q3"},{"property":"iso","method":">=","value":[400,0]}]}]"#
        let teleCondJSON = #"[{"match":"AND","rules":[{"property":"focalLength","method":">=","value":[50,0]}]}]"#

        let qLeica = lib.runQueryV2(conditionsJSON: leicaCondJSON)
        let qTele = lib.runQueryV2(conditionsJSON: teleCondJSON)

        let leicaHitName = qLeica?.itemIdx(at: 0).flatMap { lib.itemBrief(itemIdx: $0)?.name }
        let teleHitName = qTele?.itemIdx(at: 0).flatMap { lib.itemBrief(itemIdx: $0)?.name }
        let exifFilterOk = (qLeica?.total == 1) && (leicaHitName == "street_leica")
            && (qTele?.total == 1) && (teleHitName == "portrait_sony")

        // 4. AI Prompt & Model search via runQueryV2
        let qA1111Free = lib.runQueryV2(q: "volumetric fog")
        let qComfyFree = lib.runQueryV2(q: "botanical glasshouse")
        let qPromptPrefix = lib.runQueryV2(q: "prompt:glasshouse")
        let qModelPrefix = lib.runQueryV2(q: "model:JuggernautXL")

        let a1111FreeName = qA1111Free?.itemIdx(at: 0).flatMap { lib.itemBrief(itemIdx: $0)?.name }
        let comfyFreeName = qComfyFree?.itemIdx(at: 0).flatMap { lib.itemBrief(itemIdx: $0)?.name }
        let promptPrefixName = qPromptPrefix?.itemIdx(at: 0).flatMap { lib.itemBrief(itemIdx: $0)?.name }
        let modelPrefixName = qModelPrefix?.itemIdx(at: 0).flatMap { lib.itemBrief(itemIdx: $0)?.name }

        let aiSearchOk = (qA1111Free?.total == 1) && (a1111FreeName == "render_a1111")
            && (qComfyFree?.total == 1) && (comfyFreeName == "render_comfy")
            && (qPromptPrefix?.total == 1) && (promptPrefixName == "render_comfy")
            && (qModelPrefix?.total == 1) && (modelPrefixName == "render_a1111")

        let passed = exifParsedOk && aiParsedOk && exifFilterOk && aiSearchOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "EXIF JPEG (Leica Q3/Sony A7RV) condition filters & A1111/ComfyUI PNG prompt/model search all hit with 100% precision"
                : "exifParsed=\(exifParsedOk)(\(String(describing: leicaExif))) aiParsed=\(aiParsedOk)(a1111=\(String(describing: a1111Meta)),comfy=\(String(describing: comfyMeta))) exifFilter=\(exifFilterOk)(leica=\(qLeica?.total ?? -1)/\(leicaHitName ?? "nil"),tele=\(qTele?.total ?? -1)/\(teleHitName ?? "nil")) aiSearch=\(aiSearchOk)(a1111=\(qA1111Free?.total ?? -1),comfy=\(qComfyFree?.total ?? -1),pPref=\(qPromptPrefix?.total ?? -1),mPref=\(qModelPrefix?.total ?? -1))",
            metrics: [
                "exif_leica_hits": qLeica?.total ?? 0,
                "exif_tele_hits": qTele?.total ?? 0,
                "ai_prompt_hits": qPromptPrefix?.total ?? 0,
                "ai_model_hits": qModelPrefix?.total ?? 0,
            ]
        )
    }
}

// MARK: - M3 Case 8: ExtendedMetadataStore SQLite Round-Trip Persistence on .trovelib & In-Place

@MainActor
private func runSQLiteExtendedMetadataRoundtrip(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "storage", name: "storage_sqlite_extended_metadata_roundtrip") {
        let caseDir = try E2EProbeUtil.makeTempDir("m3_sqlite_ext_meta", under: tempRoot)
        let inPlaceURL = try E2EProbeUtil.makeTempDir("WorkflowInPlace", under: caseDir)
        let seedsDir = try E2EProbeUtil.makeTempDir("Seeds", under: caseDir)
        let cacheDir = try E2EProbeUtil.makeTempDir("cache", under: caseDir)
        let journalDir = try E2EProbeUtil.makeTempDir("journal", under: caseDir)
        let fm = FileManager.default

        @MainActor func verifyRoundtrip(
            label: String,
            libURL: URL,
            kind: LibraryKind,
            openHandle: () -> TroveLibraryHandle?,
            seedAssets: (TroveLibraryHandle) -> Bool
        ) -> (ok: Bool, diag: String) {
            var id0 = ""
            var id1 = ""
            var id2 = ""
            var folderA = ""
            var folderB = ""

            // Write phase (scoped so handle closes before reopen)
            do {
                guard let lib = openHandle() else { return (false, "\(label): initial open failed") }
                guard seedAssets(lib), lib.itemCount >= 3 else {
                    return (false, "\(label): seedAssets failed (count=\(lib.itemCount))")
                }
                folderA = E2EProbeUtil.extractId(from: lib.runAction(name: "folder.create", params: ["name": "StageDraft"], dryRun: false, journalDir: journalDir.path))
                folderB = E2EProbeUtil.extractId(from: lib.runAction(name: "folder.create", params: ["name": "StageFinal"], dryRun: false, journalDir: journalDir.path))
                let ids = lib.allItemIds()
                guard ids.count >= 3, !folderA.isEmpty, !folderB.isEmpty else {
                    return (false, "\(label): missing ids/folders")
                }
                id0 = ids[0]
                id1 = ids[1]
                id2 = ids[2]

                let store = ExtendedMetadataStore()
                store.load(for: libURL, libraryKind: kind, libHandle: lib)
                store.setTriage(.pick, for: [id0])
                store.setTriage(.reject, for: [id1])
                _ = store.createStack(name: "PersistStack_\(label)", memberIds: [id0, id1], leadItemId: id0)
                store.addTagSynonym(alias: "uiux", canonical: "design")
                store.addTagParent(child: "brutalism", parent: "architecture")
                store.addShadowTags(["private-review"], for: id2)
                store.upsertExclusiveGroup(ExclusiveFolderGroup(id: "ex_\(label)", name: "Stage", folderIds: [folderA, folderB]))
                store.setBlueprint(FolderBlueprint(autoTags: ["bp-auto"], autoStar: 4, autoTriage: .pick), for: folderA)
                store.upsertAutoRule(AutoTriageRule(id: "rule_\(label)", name: "AutoPNG", extMatch: "png", minWidth: 16, addTags: ["auto-rule"]))
                _ = store.addItemsToMoodboard([id0, id2])
                store.mergeOCRResults([id0: "SQLITE_OCR_\(label)_99"])
                store.flushSync()
                _ = lib.checkpoint(truncate: true)
            }

            // Remove any legacy JSON file under v7_meta/ or ocr/ so reopening MUST read strictly from Rust SQLite!
            let key = TrovePaths.libraryKey(for: libURL)
            try? fm.removeItem(at: TrovePaths.v7MetaDir().appendingPathComponent("\(key).json"))
            try? fm.removeItem(at: TrovePaths.ocrDir().appendingPathComponent("\(key).json"))

            // Reopen phase
            guard let reopened = openHandle() else { return (false, "\(label): reopen failed") }
            let reloaded = ExtendedMetadataStore()
            reloaded.load(for: libURL, libraryKind: kind, libHandle: reopened)

            let triageOk = reloaded.triageFlag(for: id0) == .pick && reloaded.triageFlag(for: id1) == .reject
            let stackOk = reloaded.stack(containing: id0)?.name == "PersistStack_\(label)"
                && reloaded.stack(containing: id0)?.memberIds.contains(id1) == true
            let synOk = reloaded.canonicalTag("uiux") == "design"
            let parentOk = reloaded.ancestorTags(of: "brutalism").contains("architecture")
            let shadowOk = reloaded.shadowTags(for: id2).contains("private-review")
            let exclOk = reloaded.doc.exclusiveFolderGroups.contains(where: { $0.id == "ex_\(label)" && $0.folderIds.contains(folderA) && $0.folderIds.contains(folderB) })
            let bp = reloaded.blueprint(for: folderA)
            let bpOk = (bp?.autoTags.contains("bp-auto") == true) && (bp?.autoStar == 4)
            let ruleOk = reloaded.doc.autoTriageRules.contains(where: { $0.id == "rule_\(label)" && $0.name == "AutoPNG" })
            let moodOk = reloaded.doc.moodboards.first?.items.contains(where: { $0.itemId == id0 }) == true
                && reloaded.doc.moodboards.first?.items.contains(where: { $0.itemId == id2 }) == true
            let ocrOk = reloaded.ocrCache[id0] == "SQLITE_OCR_\(label)_99"

            let ok = triageOk && stackOk && synOk && parentOk && shadowOk && exclOk && bpOk && ruleOk && moodOk && ocrOk
            let diag = ok
                ? "\(label)=OK"
                : "\(label)(tri=\(triageOk) stk=\(stackOk) syn=\(synOk) par=\(parentOk) shd=\(shadowOk) exc=\(exclOk) bp=\(bpOk) rul=\(ruleOk) mb=\(moodOk) ocr=\(ocrOk))"
            return (ok, diag)
        }

        // Prepare seed files for managed & in-place libraries
        var managedSeeds: [String] = []
        for i in 0..<3 {
            let mImg = seedsDir.appendingPathComponent("managed_\(i).png")
            let ipImg = inPlaceURL.appendingPathComponent("inplace_\(i).png")
            _ = E2EProbeUtil.writeSyntheticImage(to: mImg, width: 32, height: 32, r: UInt8(60 + i * 50), g: 120, b: 180, type: .png)
            _ = E2EProbeUtil.writeSyntheticImage(to: ipImg, width: 32, height: 32, r: 180, g: UInt8(60 + i * 50), b: 120, type: .png)
            managedSeeds.append(mImg.path)
        }
        let managedURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "WorkflowManaged")

        let rManaged = verifyRoundtrip(
            label: "trovelib",
            libURL: managedURL,
            kind: .troveManaged,
            openHandle: { TroveLibraryHandle(path: managedURL.path, cacheDir: cacheDir.path) },
            seedAssets: { lib in
                let res = lib.runAction(name: "import.files", params: ["paths": managedSeeds], dryRun: false, journalDir: journalDir.path)
                return (res?["status"] as? String) == "success"
            }
        )

        let rInPlace = verifyRoundtrip(
            label: "inplace",
            libURL: inPlaceURL,
            kind: .inPlaceFolder,
            openHandle: {
                TroveLibraryHandle.openInPlace(
                    rootDir: inPlaceURL.path,
                    stateDir: TrovePaths.stateRoot().path,
                    options: InPlaceMountOptions(name: "WorkflowInPlace", ignoreGlobs: InPlaceMountOptions.defaultIgnoreGlobs, fullScan: true)
                )
            },
            seedAssets: { lib in lib.itemCount >= 3 }
        )

        let passed = rManaged.ok && rInPlace.ok
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "ExtendedMetadataStore persisted 100% via Rust SQLite across close/reopen on both .trovelib & In-Place (triage/stacks/synonyms/parents/shadow/exclusive/blueprint/rules/moodboards/OCR)"
                : "\(rManaged.diag); \(rInPlace.diag)",
            metrics: [
                "trovelib_ok": rManaged.ok ? 1 : 0,
                "inplace_ok": rInPlace.ok ? 1 : 0,
            ]
        )
    }
}

// MARK: - M3 Probe Helpers (Zero-Pollution Snapshot, PNG tEXt Chunk)

private func snapshotDirectoryEntriesAndBytes(at root: URL) -> (dirs: Set<String>, files: [String: Data]) {
    let fm = FileManager.default
    let stdRoot = root.standardizedFileURL
    let basePath = stdRoot.path
    var dirs = Set<String>()
    var files: [String: Data] = [:]
    guard let enumerator = fm.enumerator(
        at: stdRoot,
        includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
        options: []
    ) else { return (dirs, files) }
    for case let itemURL as URL in enumerator {
        let vals = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        let full = itemURL.standardizedFileURL.path
        let rel = full.hasPrefix(basePath + "/") ? String(full.dropFirst(basePath.count + 1)) : full
        if vals?.isDirectory == true {
            dirs.insert(rel)
        } else if vals?.isRegularFile == true, let data = try? Data(contentsOf: itemURL) {
            files[rel] = data
        }
    }
    return (dirs, files)
}

private func writeSyntheticPNGWithTextChunk(
    to url: URL,
    width: Int,
    height: Int,
    r: UInt8,
    g: UInt8,
    b: UInt8,
    keyword: String,
    value: String
) -> Bool {
    guard let basePNG = E2EProbeUtil.encodeImageData(width: width, height: height, r: r, g: g, b: b, type: .png),
          basePNG.count > 20
    else { return false }

    // Locate IEND chunk start offset
    var pos = 8
    var iendOffset = basePNG.count
    while pos + 12 <= basePNG.count {
        let len = (Int(basePNG[pos]) << 24) | (Int(basePNG[pos + 1]) << 16) | (Int(basePNG[pos + 2]) << 8) | Int(basePNG[pos + 3])
        if basePNG[pos + 4] == 0x49 && basePNG[pos + 5] == 0x45 && basePNG[pos + 6] == 0x4E && basePNG[pos + 7] == 0x44 {
            iendOffset = pos
            break
        }
        let next = pos + 12 + len
        if next <= pos || next > basePNG.count { break }
        pos = next
    }
    guard iendOffset < basePNG.count else { return false }

    var payload = Data(keyword.utf8)
    payload.append(0x00)
    payload.append(contentsOf: value.utf8)

    var chunkTypeAndData = Data("tEXt".utf8)
    chunkTypeAndData.append(payload)

    var chunk = Data()
    chunk.appendBE(UInt32(payload.count))
    chunk.append(chunkTypeAndData)
    chunk.appendBE(E2EProbeUtil.crc32(chunkTypeAndData))

    var out = Data()
    out.append(basePNG.prefix(iendOffset))
    out.append(chunk)
    out.append(basePNG.suffix(from: iendOffset))

    do {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try out.write(to: url, options: .atomic)
        return true
    } catch {
        return false
    }
}

// MARK: - M4 Case 9: Sync-Safe Mode (journal_mode=DELETE, 0 -wal) + Conflict Read-Only Protection

@MainActor
private func runTrovelibSyncSafeAndConflictProtection(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "storage", name: "storage_m4_sync_safe_and_conflict_protection") {
        let caseDir = try E2EProbeUtil.makeTempDir("m4_sync_safe_conflict", under: tempRoot)
        _ = try E2EProbeUtil.makeTempDir(".stfolder", under: caseDir)
        let seedsDir = try E2EProbeUtil.makeTempDir("Seeds", under: caseDir)
        let journalDir = try E2EProbeUtil.makeTempDir("journal", under: caseDir)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "CloudVault")
        let fm = FileManager.default

        var seedPaths: [String] = []
        for i in 0..<3 {
            let p = seedsDir.appendingPathComponent("cloud_\(i).png")
            try E2EProbeUtil.expect(
                E2EProbeUtil.writeSyntheticImage(
                    to: p, width: 48, height: 48,
                    r: UInt8(60 + i * 60), g: UInt8(120 + i * 30), b: UInt8(210 - i * 40),
                    type: .png
                ),
                "failed generating seed image \(i)"
            )
            seedPaths.append(p.path)
        }

        let dbPath = libURL.appendingPathComponent("catalog.sqlite").path
        let walPath = libURL.appendingPathComponent("catalog.sqlite-wal").path
        var firstId = ""
        var cloudPathDetectedOk = false
        var syncSafeSwitchedOk = false
        var deleteJournalModeOk = false
        var noResidualWalOk = false
        var writeUnderSyncSafeOk = false
        var observedJournalMode = ""

        // Phase 1: Open in AppState, verify cloud path auto-enables syncSafeMode (v0.9.5),
        // then exercise explicit opt-out -> WAL and re-enable -> journal_mode=DELETE & 0 -wal
        do {
            let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, timeout: 5.0)
            defer {
                appState.ingestManager.shutdown()
                appState.libraryWatcher?.stop()
            }

            let impRes = lib.runAction(
                name: "import.files",
                params: ["paths": seedPaths],
                dryRun: false,
                journalDir: journalDir.path
            )
            try E2EProbeUtil.expect(
                (impRes?["status"] as? String) == "success" && lib.itemCount == 3,
                "import failed: cnt=\(lib.itemCount) res=\(String(describing: impRes))"
            )
            appState.refreshSummary()
            firstId = lib.allItemIds().first ?? ""
            try E2EProbeUtil.expect(!firstId.isEmpty, "missing first item ID")

            let initialJournalMode = E2EProbeUtil.sqliteScalarString(dbPath: dbPath, sql: "PRAGMA journal_mode;") ?? ""
            cloudPathDetectedOk = appState.isCloudSyncedPath
                && appState.syncSafeMode
                && (initialJournalMode.lowercased() == "delete")
                && !fm.fileExists(atPath: walPath)
                && !appState.hasSyncConflict
                && appState.isWritable

            // Verify explicit Sync-Safe toggle round-trip (opt-out -> WAL, re-enable -> DELETE)
            appState.setSyncSafeMode(false)
            let optOutOk = await E2EProbeUtil.waitUntil(timeout: 5.0) { appState.syncSafeMode == false }
            let walModeOnOptOut = (E2EProbeUtil.sqliteScalarString(dbPath: dbPath, sql: "PRAGMA journal_mode;") ?? "").lowercased() == "wal"

            appState.setSyncSafeMode(true)
            let reEnableOk = await E2EProbeUtil.waitUntil(timeout: 5.0) { appState.syncSafeMode == true }
            syncSafeSwitchedOk = optOutOk && walModeOnOptOut && reEnableOk

            observedJournalMode = E2EProbeUtil.sqliteScalarString(dbPath: dbPath, sql: "PRAGMA journal_mode;") ?? ""
            deleteJournalModeOk = (observedJournalMode.lowercased() == "delete")
            noResidualWalOk = !fm.fileExists(atPath: walPath)

            // Mutate item 0 while in Sync-Safe mode and verify write persists with zero -wal artifact
            let updRes = lib.updateItems(
                ids: [firstId],
                spec: ["star": 4, "addTags": ["syncsafe-ok"]],
                journalDir: journalDir.path
            )
            let b0 = lib.allItemIds().firstIndex(of: firstId).flatMap { lib.itemBrief(itemIdx: UInt32($0)) }
            writeUnderSyncSafeOk = (updRes?["status"] as? String) == "success"
                && b0?.star == 4
                && (b0?.tags.contains("syncsafe-ok") == true)
                && !fm.fileExists(atPath: walPath)
        }

        // Phase 2: Plant simulated cloud sync conflict file & reopen -> assert read-only protection & write rejection
        let conflictName = "catalog.sqlite.sync-conflict-20261130"
        let conflictURL = libURL.appendingPathComponent(conflictName)
        if let dbBytes = try? Data(contentsOf: URL(fileURLWithPath: dbPath)), !dbBytes.isEmpty {
            try dbBytes.write(to: conflictURL, options: .atomic)
        } else {
            try Data("sync-conflict-snapshot".utf8).write(to: conflictURL, options: .atomic)
        }

        let probeConflict = TroveLibraryHandle.probeLibrary(path: libURL.path, stateDir: TrovePaths.stateRoot().path)
        let probeDetectedOk = (probeConflict?.hasSyncConflict == true)
            && (probeConflict?.conflictFiles.contains(where: { $0.contains(conflictName) }) == true)

        var reopenStateOk = false
        var writesBlockedOk = false
        var integrityZeroDamageOk = false
        var conflictDiag = ""

        do {
            let (conflictApp, cLib) = try await E2EProbeUtil.openManagedAppState(at: libURL, timeout: 5.0)
            defer {
                conflictApp.ingestManager.shutdown()
                conflictApp.libraryWatcher?.stop()
            }

            reopenStateOk = conflictApp.hasSyncConflict
                && !conflictApp.isWritable
                && !cLib.isWritable
                && conflictApp.syncSafeMode
                && conflictApp.syncConflictFiles.contains(where: { $0.contains(conflictName) })

            let blockedUpdate = cLib.updateItems(
                ids: [firstId],
                spec: ["star": 1, "addTags": ["should-never-write"]],
                journalDir: journalDir.path
            )
            let blockedFolder = cLib.runAction(
                name: "folder.create",
                params: ["name": "BlockedConflictFolder"],
                dryRun: false,
                journalDir: journalDir.path
            )
            let blockedToggle = cLib.workflowMutate(op: "library.set_sync_safe_mode", payload: ["enabled": false])
            let updateRejected = (blockedUpdate?["status"] as? String) != "success"
            let folderRejected = (blockedFolder?["status"] as? String) != "success"
            let toggleRejected = (blockedToggle?["status"] as? String) != "success"
            writesBlockedOk = updateRejected && folderRejected && toggleRejected

            let integrity = E2EProbeUtil.sqliteScalarString(dbPath: dbPath, sql: "PRAGMA integrity_check;") ?? ""
            let b0After = cLib.allItemIds().firstIndex(of: firstId).flatMap { cLib.itemBrief(itemIdx: UInt32($0)) }
            integrityZeroDamageOk = (integrity.lowercased() == "ok")
                && cLib.itemCount == 3
                && b0After?.star == 4
                && (b0After?.tags.contains("syncsafe-ok") == true)
                && (b0After?.tags.contains("should-never-write") == false)
                && conflictApp.flatFolders.isEmpty

            if !reopenStateOk || !writesBlockedOk || !integrityZeroDamageOk {
                conflictDiag = "reopen(conflict=\(conflictApp.hasSyncConflict),writable=\(conflictApp.isWritable)/\(cLib.isWritable),syncSafe=\(conflictApp.syncSafeMode),files=\(conflictApp.syncConflictFiles)) blocked(upd=\(updateRejected),fld=\(folderRejected),tog=\(toggleRejected)) integrity=\(integrity) star=\(String(describing: b0After?.star)) cnt=\(cLib.itemCount)"
            }
        }

        let passed = cloudPathDetectedOk && syncSafeSwitchedOk && deleteJournalModeOk
            && noResidualWalOk && writeUnderSyncSafeOk && probeDetectedOk
            && reopenStateOk && writesBlockedOk && integrityZeroDamageOk

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Sync-Safe switched to journal_mode=DELETE (0 -wal, isCloudSyncedPath=true); conflict file \(conflictName) triggered hasSyncConflict=true & isWritable=false, blocked update/folder/workflow writes, PRAGMA integrity_check=ok"
                : "cloudPath=\(cloudPathDetectedOk) syncSafe=\(syncSafeSwitchedOk) deleteMode=\(deleteJournalModeOk)(\(observedJournalMode)) noWal=\(noResidualWalOk) writeSafe=\(writeUnderSyncSafeOk) probeDet=\(probeDetectedOk) reopen=\(reopenStateOk) blocked=\(writesBlockedOk) intact=\(integrityZeroDamageOk) [\(conflictDiag)]",
            metrics: [
                "journal_mode_delete": deleteJournalModeOk ? 1 : 0,
                "no_wal_residue": noResidualWalOk ? 1 : 0,
                "conflict_blocked_writes": writesBlockedOk ? 1 : 0,
            ]
        )
    }
}

// MARK: - M4 Case 10: In-Place XMP Sidecar Read/Write Round-Trip (xmp:Rating / dc:subject / dc:description)

@MainActor
private func runInPlaceXmpSidecarRoundtrip(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "storage", name: "storage_m4_inplace_xmp_sidecar_roundtrip") {
        let caseDir = try E2EProbeUtil.makeTempDir("m4_xmp_sidecar", under: tempRoot)
        let rootDir = try E2EProbeUtil.makeTempDir("XmpPhotoShoot", under: caseDir)
        let journalDir = try E2EProbeUtil.makeTempDir("journal", under: caseDir)
        let fm = FileManager.default

        let heroURL = rootDir.appendingPathComponent("hero_shot.jpg")
        let secondaryURL = rootDir.appendingPathComponent("studio_ref.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: heroURL, width: 64, height: 48, r: 210, g: 140, b: 85, type: .jpeg)
                && E2EProbeUtil.writeSyntheticImage(to: secondaryURL, width: 48, height: 48, r: 75, g: 165, b: 215, type: .png),
            "failed generating test images"
        )

        let appState = AppState()
        appState.isLiveUITestMode = true
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let mountRes = await appState.mountInPlaceFolder(path: rootDir.path, name: "XmpPhotoShoot")
        guard case .success = mountRes, let lib = appState.libHandle, appState.aliveCount == 2 else {
            throw ProbeFailure("failed mounting XmpPhotoShoot (alive=\(appState.aliveCount))")
        }

        let initialOffOk = (appState.xmpMode == .off)
            && ((try? fm.contentsOfDirectory(atPath: rootDir.path)) ?? []).filter({ $0.lowercased().hasSuffix(".xmp") }).isEmpty

        // 1. Enable xmp_mode = "readwrite" via AppState.setXmpMode(.readwrite)
        appState.setXmpMode(.readwrite)
        let switchedRWOk = await E2EProbeUtil.waitUntil(timeout: 5.0) { appState.xmpMode == .readwrite }
        let summaryXmpOk = (lib.summaryDict()?["xmpMode"] as? String) == "readwrite"

        var heroId = ""
        for i in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(i)), b.name == "hero_shot" {
                heroId = b.id
                break
            }
        }
        try E2EProbeUtil.expect(!heroId.isEmpty, "missing hero_shot item ID")

        // 2. Set star=4 + tags + annotation -> verify .xmp sidecar emitted with xmp:Rating="4", dc:subject, dc:description
        let updRes = lib.updateItems(
            ids: [heroId],
            spec: ["star": 4, "addTags": ["editorial", "golden-hour"], "annotation": "Sunset portrait frame"],
            journalDir: journalDir.path
        )
        let updateOk = (updRes?["status"] as? String) == "success"

        let stemXmpURL = heroURL.deletingPathExtension().appendingPathExtension("xmp")
        let fullXmpURL = URL(fileURLWithPath: heroURL.path + ".xmp")
        let xmpURL: URL? = fm.fileExists(atPath: stemXmpURL.path)
            ? stemXmpURL
            : (fm.fileExists(atPath: fullXmpURL.path) ? fullXmpURL : nil)

        let xmpText = xmpURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let hasRating4 = xmpText.contains("xmp:Rating=\"4\"") || xmpText.contains("<xmp:Rating>4</xmp:Rating>")
        let hasSubject = xmpText.contains("dc:subject") && xmpText.contains("editorial") && xmpText.contains("golden-hour")
        let hasDescription = xmpText.contains("dc:description") && xmpText.contains("Sunset portrait frame")
        let xmpWrittenOk = (xmpURL != nil) && hasRating4 && hasSubject && hasDescription

        // 3. Externally modify .xmp rating from 4 -> 5, rescan, and assert rating 5 is read back!
        var readBackStar5Ok = false
        var readBackStarValue = -1
        if let targetXmpURL = xmpURL, xmpWrittenOk {
            var edited = xmpText
                .replacingOccurrences(of: "xmp:Rating=\"4\"", with: "xmp:Rating=\"5\"")
                .replacingOccurrences(of: "<xmp:Rating>4</xmp:Rating>", with: "<xmp:Rating>5</xmp:Rating>")
            if edited == xmpText {
                edited = xmpText.replacingOccurrences(of: "Rating=\"4\"", with: "Rating=\"5\"")
            }
            do {
                try edited.write(to: targetXmpURL, atomically: true, encoding: .utf8)
                let bumpedDate = Date().addingTimeInterval(2.0)
                try? fm.setAttributes([.modificationDate: bumpedDate], ofItemAtPath: targetXmpURL.path)
                _ = await appState.reconcileInPlaceLibrary(
                    changedPaths: [heroURL.path, targetXmpURL.path],
                    fullScan: true,
                    silent: true
                )
                if let idx = appState.itemIndex(forItemId: heroId),
                   let brief = lib.itemBrief(itemIdx: idx)
                {
                    readBackStarValue = brief.star ?? -1
                    readBackStar5Ok = (brief.star == 5)
                }
            } catch {
                readBackStar5Ok = false
            }
        }

        let passed = initialOffOk && switchedRWOk && summaryXmpOk && updateOk && xmpWrittenOk && readBackStar5Ok
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "In-Place XMP readwrite emitted \(xmpURL?.lastPathComponent ?? ".xmp") with xmp:Rating=\"4\" / dc:subject / dc:description, external edit to 5 stars read back cleanly after reconcile"
                : "initOff=\(initialOffOk) rw=\(switchedRWOk) sumXmp=\(summaryXmpOk) upd=\(updateOk) xmpExists=\(xmpURL != nil) r4=\(hasRating4) subj=\(hasSubject) desc=\(hasDescription) readBack5=\(readBackStar5Ok)(star=\(readBackStarValue))",
            metrics: [
                "xmp_written": xmpWrittenOk ? 1 : 0,
                "readback_star": readBackStarValue,
            ]
        )
    }
}

// MARK: - Case 11: Network-Aware In-Place Bookmark Persistence, Offline/Forbidden Read-Only Reasons & Trash Fail-Closed Guard

@MainActor
private func runNetworkInPlaceOfflineAndTrashGuard(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "storage", name: "storage_network_inplace_offline_and_trash_guard") {
        let caseDir = try E2EProbeUtil.makeTempDir("net_inplace_offline_trash", under: tempRoot)
        let rootDir = try E2EProbeUtil.makeTempDir("NasShareRoot", under: caseDir)
        let protectedSubdir = try E2EProbeUtil.makeTempDir("ProtectedShoot", under: rootDir)
        let fm = FileManager.default

        let heroURL = protectedSubdir.appendingPathComponent("nas_hero.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: heroURL, width: 48, height: 48, r: 90, g: 160, b: 220, type: .png),
            "failed generating nas_hero.png"
        )
        let heroBytesBefore = try Data(contentsOf: heroURL)

        // 1. Bookmark store: credential stripping, atomic STATE_DIR persistence, backup exclusion & lookup roundtrip
        let defaultStoreURL = NetworkVolumeBookmarkStore.defaultStoreFileURL()
        let defaultUnderStateRootOk = defaultStoreURL.path.hasPrefix(TrovePaths.stateRoot().path)
            && defaultStoreURL.lastPathComponent == "network-bookmarks.json"

        let sanitizedSmb = NetworkVolumeBookmarkStore.sanitizeRemountURLString(
            "smb://alice:supersecret@NAS.Local:445/DesignShare/?token=xyz#frag"
        )
        let sanitizedUnc = NetworkVolumeBookmarkStore.sanitizeRemountURLString(
            "//bob:hunter2@FileServer.Local/Studio/"
        )
        let sanitizeOk = (sanitizedSmb == "smb://nas.local:445/DesignShare")
            && (sanitizedUnc == "smb://fileserver.local/Studio")
            && (NetworkVolumeBookmarkStore.sanitizeRemountURLString("file:///tmp/local") == nil)

        let isolatedBookmarkFile = caseDir.appendingPathComponent("network-bookmarks.json")
        let bookmarkStore = NetworkVolumeBookmarkStore(fileURL: isolatedBookmarkFile)
        let syntheticRecord = NetworkVolumeBookmarkRecord(
            libraryId: "trv_net_probe_01",
            libraryPath: rootDir.path,
            volumeName: "DesignShare",
            remountURL: "smb://alice:supersecret@NAS.Local/DesignShare/",
            serverDisplayName: nil,
            fsType: "smbfs",
            mountSubpath: "Editorial/2026",
            bookmarkDataBase64: nil,
            updatedAtMs: 1_770_000_000_000
        )
        bookmarkStore.upsert(syntheticRecord)

        let rawBookmarkText = (try? String(contentsOf: isolatedBookmarkFile, encoding: .utf8)) ?? ""
        let zeroSecretsOnDiskOk = !rawBookmarkText.isEmpty
            && !rawBookmarkText.contains("alice")
            && !rawBookmarkText.contains("supersecret")
            && rawBookmarkText.contains("smb://nas.local/DesignShare")
        // Check the persisted file marker. URL resource values can report false even on an excluded file.
        let key = "com.apple.metadata:com_apple_backup_excludeItem"
        let length = getxattr(isolatedBookmarkFile.path, key, nil, 0, 0, 0)
        try E2EProbeUtil.expect(length > 0, "Missing backup exclusion on network bookmark file")
        var marker = Data(count: length)
        let bytesRead = marker.withUnsafeMutableBytes {
            getxattr(isolatedBookmarkFile.path, key, $0.baseAddress, length, 0, 0)
        }
        let excludedFromBackupOk = bytesRead == length
            && (try? PropertyListSerialization.propertyList(from: marker, format: nil) as? String) == "com.apple.backupd"
        let loadedById = bookmarkStore.record(forLibraryId: "trv_net_probe_01")
        let loadedByPath = bookmarkStore.record(forLibraryPath: rootDir.path)
        let bookmarkRoundtripOk = defaultUnderStateRootOk
            && sanitizeOk
            && zeroSecretsOnDiskOk
            && excludedFromBackupOk
            && loadedById?.remountURL == "smb://nas.local/DesignShare"
            && loadedById?.serverDisplayName == "nas.local/DesignShare"
            && loadedByPath?.libraryId == "trv_net_probe_01"

        // 2. NetworkVolumeMounter user-initiated & URL validation guardrails
        let nonUserGuardRes = await NetworkVolumeMounter.shared.remount(
            record: syntheticRecord,
            userInitiated: false,
            allowAuthUI: false
        )
        let missingUrlRecord = NetworkVolumeBookmarkRecord(
            libraryId: "trv_net_probe_missing",
            libraryPath: rootDir.path,
            volumeName: "MissingShare",
            remountURL: nil,
            serverDisplayName: "MissingShare",
            fsType: "smbfs",
            mountSubpath: nil,
            bookmarkDataBase64: nil,
            updatedAtMs: 1_770_000_000_001
        )
        let missingUrlRes = await NetworkVolumeMounter.shared.remount(
            record: missingUrlRecord,
            userInitiated: true,
            allowAuthUI: false
        )
        let mounterGuardsOk: Bool = {
            if case .failure(.userActionRequired) = nonUserGuardRes,
               case .failure(.missingRemountURL) = missingUrlRes
            {
                return true
            }
            return false
        }()

        // 3. DTO defensive decoding for storage_mount_status & inplace.scan_network_changes
        let decodedStatus = NetworkMountStatusSnapshot(ffiResponse: [
            "status": "success",
            "data": [
                "mountKind": "network",
                "isNetworkMount": true,
                "fsType": "smbfs",
                "volumeIdentity": "netvol:smbfs:0123456789abcdef",
                "mountPoint": "/Volumes/DesignShare",
                "serverDisplay": "nas.local/DesignShare",
                "networkMountReadonly": false,
                "netProfile": "on",
                "pollingFallback": true,
                "pollIntervalSecs": 45,
            ] as [String: Any],
        ])
        let decodedScan = NetworkChangesScanResult(ffiResponse: [
            "status": "success",
            "data": [
                "changedPaths": [protectedSubdir.path],
                "fullScan": false,
                "scannedDirs": 2,
            ] as [String: Any],
        ])
        let dtoDecodeOk = decodedStatus?.mountKind == .network
            && decodedStatus?.isNetworkMount == true
            && decodedStatus?.fsType == "smbfs"
            && decodedStatus?.serverDisplay == "nas.local/DesignShare"
            && decodedStatus?.netProfile == .on
            && decodedStatus?.pollIntervalSecs == 45.0
            && decodedScan?.changedPaths == [protectedSubdir.path]
            && decodedScan?.fullScan == false
            && decodedScan?.scannedDirs == 2

        // 4. Mount real In-Place folder -> verify ReadOnlyReason.networkVolumeOffline & .trovelibOnNetworkVolumeForbidden
        let appState = AppState()
        appState.isLiveUITestMode = true
        defer {
            _ = try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: protectedSubdir.path)
            NetworkVolumeCoordinator.shared.clearSession(appState.windowSessionId)
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let mountRes = await appState.mountInPlaceFolder(path: rootDir.path, name: "NasShareRoot")
        guard case .success = mountRes, let lib = appState.libHandle, appState.aliveCount == 1 else {
            throw ProbeFailure("failed mounting NasShareRoot (alive=\(appState.aliveCount))")
        }
        let libKey = TrovePaths.libraryKey(for: rootDir)

        // Simulate offline network volume state for ReadOnlyReason verification
        let offlineSnapshot = NetworkMountStatusSnapshot(
            mountKind: .offline,
            isNetworkMount: true,
            fsType: "smbfs",
            volumeIdentity: "netvol:smbfs:0123456789abcdef",
            mountPoint: "/Volumes/DesignShare",
            serverDisplay: "nas.local/DesignShare",
            networkMountReadonly: false,
            netProfile: .auto,
            pollingFallback: false,
            pollIntervalSecs: 45.0,
            fromRustBackend: false
        )
        NetworkVolumeCoordinator.shared.setStatus(
            offlineSnapshot,
            bookmark: loadedById,
            for: appState,
            libraryPath: rootDir.path,
            libraryId: libKey
        )
        appState.isInPlaceOfflineReadOnly = true
        let expectedOfflineReason = ReadOnlyReason.networkVolumeOffline(serverName: "nas.local/DesignShare")
        let offlineReasonOk = (appState.networkVolumeReadOnlyReason == expectedOfflineReason)
            && (appState.activeReadOnlyReason == expectedOfflineReason)
            && expectedOfflineReason.supportsNetworkReconnect
            && (expectedOfflineReason.networkReconnectActionTitle?.isEmpty == false)
            && appState.readOnlyReasonMessage.contains("nas.local/DesignShare")
            && !appState.readOnlyBannerShortTitle.isEmpty

        // Verify .trovelibOnNetworkVolumeForbidden derivation
        let savedKind = appState.libraryKind
        let savedWritable = appState.summary.storageWritable
        appState.isInPlaceOfflineReadOnly = false
        appState.libraryKind = .troveManaged
        appState.summary.storageWritable = false
        let forbiddenSnapshot = NetworkMountStatusSnapshot(
            mountKind: .network,
            isNetworkMount: true,
            fsType: "smbfs",
            volumeIdentity: "netvol:smbfs:0123456789abcdef",
            mountPoint: "/Volumes/DesignShare",
            serverDisplay: "nas.local/DesignShare",
            networkMountReadonly: true,
            netProfile: .auto,
            pollingFallback: false,
            pollIntervalSecs: 45.0,
            fromRustBackend: false
        )
        NetworkVolumeCoordinator.shared.setStatus(
            forbiddenSnapshot,
            bookmark: nil,
            for: appState,
            libraryPath: rootDir.path,
            libraryId: libKey
        )
        let forbiddenReasonOk = (appState.networkVolumeReadOnlyReason == .trovelibOnNetworkVolumeForbidden)
            && (appState.activeReadOnlyReason == .trovelibOnNetworkVolumeForbidden)
            && appState.readOnlyReasonMessage.contains(".trovelib")
            && !appState.readOnlyBannerShortTitle.isEmpty

        // Restore online In-Place writable state for trash fail-closed guard test
        appState.libraryKind = savedKind
        appState.summary.storageWritable = savedWritable
        appState.isInPlaceOfflineReadOnly = false
        NetworkVolumeCoordinator.shared.setStatus(
            decodedStatus,
            bookmark: loadedById,
            for: appState,
            libraryPath: rootDir.path,
            libraryId: libKey
        )
        let networkDeleteDetectOk = appState.isActiveLibraryNetworkVolume

        // 5. In-Place Delete Iron Law: trashItem failure MUST abort cleanly and NEVER delete the file on disk!
        var heroIdx: UInt32? = nil
        for i in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(i)), b.name == "nas_hero" {
                heroIdx = UInt32(i)
                break
            }
        }
        let targetIdx = try E2EProbeUtil.unwrap(heroIdx, "missing nas_hero index")

        // Lock parent directory read-only (0o555) to simulate a network volume where System Trash cannot unlink/move.
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: protectedSubdir.path)

        appState.setSelection([targetIdx], primary: targetIdx)
        appState.promptMoveSelectedToSystemTrash()
        let pendingBeforeOk = (appState.pendingInPlaceDeleteItems.count == 1)
            && appState.isActiveLibraryOrTargetsOnNetworkVolume(appState.pendingInPlaceDeleteItems)

        appState.trashInPlaceSelectedItemsToSystemTrash()
        let trashFinished = await E2EProbeUtil.waitUntil(timeout: 5.0) {
            !appState.isPerformingInPlaceSystemTrash && appState.inPlaceDeleteErrorMessage != nil
        }

        // Restore directory permissions before checking bytes so cleanup is guaranteed
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: protectedSubdir.path)

        let fileStillOnDisk = fm.fileExists(atPath: heroURL.path)
            && ((try? Data(contentsOf: heroURL)) == heroBytesBefore)
        let catalogUnchanged = (appState.aliveCount == 1) && (appState.deletedCount == 0)
        let errorSurfacedOk = !(appState.inPlaceDeleteErrorMessage ?? "").isEmpty
        let trashFailClosedOk = pendingBeforeOk && trashFinished && fileStillOnDisk && catalogUnchanged && errorSurfacedOk

        let passed = bookmarkRoundtripOk
            && mounterGuardsOk
            && dtoDecodeOk
            && offlineReasonOk
            && forbiddenReasonOk
            && networkDeleteDetectOk
            && trashFailClosedOk

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Network bookmark persisted under STATE_DIR with 0 credentials & backup exclusion; ReadOnlyReason.networkVolumeOffline + .trovelibOnNetworkVolumeForbidden verified; trashInPlaceSelectedItemsToSystemTrash aborted fail-closed on trash-blocked dir with disk file 100% intact"
                : "bookmark=\(bookmarkRoundtripOk)(state=\(defaultUnderStateRootOk),san=\(sanitizeOk),zeroSec=\(zeroSecretsOnDiskOk),excl=\(excludedFromBackupOk)) mounter=\(mounterGuardsOk) dto=\(dtoDecodeOk) offlineReason=\(offlineReasonOk)(net=\(String(describing: appState.networkVolumeReadOnlyReason)),act=\(String(describing: appState.activeReadOnlyReason))) forbiddenReason=\(forbiddenReasonOk) netDetect=\(networkDeleteDetectOk) trashGuard=\(trashFailClosedOk)(pend=\(pendingBeforeOk),fin=\(trashFinished),disk=\(fileStillOnDisk),cat=\(catalogUnchanged),err=\(errorSurfacedOk))",
            metrics: [
                "zero_secret_bookmark": zeroSecretsOnDiskOk ? 1 : 0,
                "trash_fail_closed_disk_intact": fileStillOnDisk ? 1 : 0,
            ]
        )
    }
}
#endif
