#if TROVE_VERIFY
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Suite: actions (Batch A / P0-3 End-to-End Probe)

@MainActor
func runBatchActionsProbeSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runActionsDupExactSimilarMergeInherit(tempRoot: tempRoot),
        await runActionsExportTransformJpegPngTree(tempRoot: tempRoot),
        await runActionsGlobalTagsGroupsAndAutocomplete(tempRoot: tempRoot),
        await runActionsBatchEditRenamePreviewExecUndoRedo(tempRoot: tempRoot),
        await runActionsSmartFolderFoldersTrashMissingSnapshot(tempRoot: tempRoot),
    ]
}

// MARK: - Suite-Specific Image Fixture Helpers

private func actionsWritePatternedImage(
    to url: URL,
    width: Int,
    height: Int,
    variant: Int,
    type: UTType,
    jpegQuality: Double = 0.92
) -> Bool {
    let bpr = width * 4
    var bytes = [UInt8](repeating: 0, count: bpr * height)
    for y in 0..<height {
        let rowBand = (y * 8) / max(1, height)
        for x in 0..<width {
            let colBand = (x * 9) / max(1, width)
            let baseRamp = Double(x) / Double(max(1, width - 1))
            let vertRamp = Double(y) / Double(max(1, height - 1))
            let lum: Double
            if variant == 0 {
                let blockBit = ((rowBand * 3 + colBand * 5 + (rowBand ^ colBand)) % 3 == 0) ? 0.88 : 0.14
                let rowDir = (rowBand % 2 == 0) ? baseRamp : (1.0 - baseRamp)
                lum = 0.55 * blockBit + 0.35 * rowDir + 0.10 * vertRamp
            } else {
                let blockBit = ((rowBand * 7 + colBand * 2 + 1) % 3 == 0) ? 0.12 : 0.90
                let rowDir = (rowBand % 2 == 0) ? (1.0 - baseRamp) : baseRamp
                lum = 0.55 * blockBit + 0.35 * rowDir + 0.10 * (1.0 - vertRamp)
            }
            let r = UInt8(min(255, max(0, Int((lum * 240.0 + (variant == 0 ? 15.0 : 0.0)).rounded()))))
            let g = UInt8(min(255, max(0, Int((lum * 220.0 + 18.0).rounded()))))
            let b = UInt8(min(255, max(0, Int((lum * 200.0 + (variant == 0 ? 10.0 : 45.0)).rounded()))))
            let off = y * bpr + x * 4
            bytes[off] = r
            bytes[off + 1] = g
            bytes[off + 2] = b
            bytes[off + 3] = 255
        }
    }

    guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
          let provider = CGDataProvider(data: Data(bytes) as CFData),
          let cg = CGImage(
              width: width,
              height: height,
              bitsPerComponent: 8,
              bitsPerPixel: 32,
              bytesPerRow: bpr,
              space: cs,
              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
              provider: provider,
              decode: nil,
              shouldInterpolate: false,
              intent: .defaultIntent
          )
    else { return false }

    let mutable = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(mutable, type.identifier as CFString, 1, nil) else {
        return false
    }
    var props: [CFString: Any] = [:]
    if type == .jpeg {
        props[kCGImageDestinationLossyCompressionQuality] = jpegQuality
    }
    CGImageDestinationAddImage(dest, cg, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return false }
    do {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (mutable as Data).write(to: url, options: .atomic)
        return true
    } catch {
        return false
    }
}

private func actionsProbeImagePixelSize(at url: URL) -> (width: Int, height: Int)? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
          let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
          w > 0, h > 0
    else { return nil }
    return (w, h)
}

// MARK: - Case 1: Exact & Similar Duplicates (dup.find + dup.merge + tag/folder inheritance)

@MainActor
private func runActionsDupExactSimilarMergeInherit(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "actions", name: "actions_dup_exact_similar_merge_inherit") {
        let caseDir = try E2EProbeUtil.makeTempDir("actions_dup_exact_similar_merge_inherit", under: tempRoot)
        let libURL = caseDir.appendingPathComponent("DupVault.trovelib", isDirectory: true)
        let srcDir = try E2EProbeUtil.makeTempDir("src", under: caseDir)
        let fm = FileManager.default

        let exactA = srcDir.appendingPathComponent("exact_a.png")
        let exactB = srcDir.appendingPathComponent("exact_b.png")
        let simHq = srcDir.appendingPathComponent("sim_hq.jpg")
        let simLq = srcDir.appendingPathComponent("sim_lq.jpg")
        let distinctC = srcDir.appendingPathComponent("distinct_c.png")

        try E2EProbeUtil.expect(
            actionsWritePatternedImage(to: exactA, width: 160, height: 120, variant: 0, type: .png)
                && (try? fm.copyItem(at: exactA, to: exactB)) != nil
                && actionsWritePatternedImage(to: simHq, width: 240, height: 180, variant: 0, type: .jpeg, jpegQuality: 0.95)
                && actionsWritePatternedImage(to: simLq, width: 120, height: 90, variant: 0, type: .jpeg, jpegQuality: 0.65)
                && actionsWritePatternedImage(to: distinctC, width: 160, height: 120, variant: 1, type: .png),
            "failed generating synthetic duplicate fixtures"
        )

        let (appState, _) = try await E2EProbeUtil.openManagedAppState(at: libURL, name: "DupVault")
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let inheritFolderId = try E2EProbeUtil.unwrap(
            E2EProbeUtil.createFolder(name: "InheritedFolder", in: appState),
            "failed creating InheritedFolder"
        )

        let importedIds = E2EProbeUtil.importFiles([exactA.path, exactB.path, simHq.path, simLq.path, distinctC.path], into: appState)
        try E2EProbeUtil.expect(importedIds.count == 5, "expected 5 imported items, got \(importedIds.count)")

        let idExactA = importedIds[0]
        let idExactB = importedIds[1]
        let idSimHq = importedIds[2]
        let idSimLq = importedIds[3]
        let idDistinct = importedIds[4]

        let tagAOk = await appState.updateItemsAsync(ids: [idExactA], spec: ["addTags": ["keep-origin", "shared-tag"]])
        let tagBOk = await appState.updateItemsAsync(
            ids: [idExactB],
            spec: ["addTags": ["drop-inherited", "shared-tag"], "addFolders": [inheritFolderId]]
        )

        // 1) Exact scan
        let exactRes = await appState.scanDuplicates(mode: "exact", threshold: 0, minSize: 0)
        let exactGroup = exactRes?.groups.first { grp in
            let ids = Set(grp.items.map(\.id))
            return ids.contains(idExactA) && ids.contains(idExactB) && !ids.contains(idDistinct)
        }
        let exactScanOk = exactGroup != nil && (exactRes?.groups.count == 1)

        // 2) Similar scan (dHash)
        let simRes = await appState.scanDuplicates(mode: "similar", threshold: 5, minSize: 0)
        let simGroup = simRes?.groups.first { grp in
            let ids = Set(grp.items.map(\.id))
            return ids.contains(idSimHq) && ids.contains(idSimLq) && !ids.contains(idDistinct)
        }
        let simScanOk = simGroup != nil && simGroup?.recommendedKeepId == idSimHq

        // 3) Merge exact group and assert kept item inherits dropped item's tags + folder
        let mergeExactOk = await appState.mergeDuplicateGroup(
            keepId: idExactA, dropIds: [idExactB], mergeTags: true, mergeFolders: true
        )

        let keptBrief = E2EProbeUtil.itemBrief(id: idExactA, in: appState)
        let droppedBrief = E2EProbeUtil.itemBrief(id: idExactB, in: appState)
        let keptTags = Set(keptBrief?.tags ?? [])
        let keptFolders = Set(keptBrief?.folders ?? [])
        let inheritedOk = keptTags.contains("keep-origin")
            && keptTags.contains("shared-tag")
            && keptTags.contains("drop-inherited")
            && keptFolders.contains(inheritFolderId)
            && (droppedBrief?.isDeleted == true)

        // 4) Batch merge remaining similar group (keep highest-res sim_hq)
        let simResAfter = await appState.scanDuplicates(mode: "similar", threshold: 5, minSize: 0)
        let remainingGroups = simResAfter?.groups ?? []
        let mergedAllCount = await appState.mergeAllDuplicateGroups(remainingGroups, mergeTags: true, mergeFolders: true)
        let simMergedOk = mergedAllCount >= 1
            && (E2EProbeUtil.itemBrief(id: idSimHq, in: appState)?.isDeleted != true)
            && (E2EProbeUtil.itemBrief(id: idSimLq, in: appState)?.isDeleted == true)

        let passed = tagAOk && tagBOk && exactScanOk && simScanOk && mergeExactOk && inheritedOk && simMergedOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "exact(1 group) & similar(dHash recommendedKeep=\(simGroup?.recommendedKeepId ?? "")) merged; kept item inherited drop-inherited tag & InheritedFolder; dropped copies trashed"
                : "tagA=\(tagAOk) tagB=\(tagBOk) exactOk=\(exactScanOk)(cnt=\(exactRes?.groups.count ?? -1)) simOk=\(simScanOk)(rec=\(simGroup?.recommendedKeepId ?? "nil") vs \(idSimHq)) mergeExact=\(mergeExactOk) inherit=\(inheritedOk)(tags=\(keptTags),folders=\(keptFolders),dropDel=\(String(describing: droppedBrief?.isDeleted))) simMerge=\(simMergedOk)(cnt=\(mergedAllCount))",
            metrics: [
                "exact_groups": exactRes?.groups.count ?? 0,
                "similar_groups": simRes?.groups.count ?? 0,
                "merged_all_groups": mergedAllCount,
            ]
        )
    }
}

// MARK: - Case 2: Export Transform (JPEG 128px + PNG + Original with Folder Tree)

@MainActor
private func runActionsExportTransformJpegPngTree(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "actions", name: "actions_export_transform_jpeg128_png_original_tree") {
        let caseDir = tempRoot.appendingPathComponent("actions_export_transform_jpeg128_png_original_tree", isDirectory: true)
        let libURL = caseDir.appendingPathComponent("ExportVault.trovelib", isDirectory: true)
        let srcDir = caseDir.appendingPathComponent("src", isDirectory: true)
        let outJpegDir = caseDir.appendingPathComponent("out_jpeg", isDirectory: true)
        let outPngDir = caseDir.appendingPathComponent("out_png", isDirectory: true)
        let outTreeDir = caseDir.appendingPathComponent("out_tree", isDirectory: true)
        let fm = FileManager.default

        let heroFile = srcDir.appendingPathComponent("hero_landscape.png")
        try E2EProbeUtil.expect(
            actionsWritePatternedImage(to: heroFile, width: 320, height: 200, variant: 0, type: .png),
            "failed creating 320x200 PNG fixture"
        )
        let origBytes = try Data(contentsOf: heroFile)

        let (appState, _) = try await E2EProbeUtil.openManagedAppState(at: libURL, name: "ExportVault")
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let rootFolderId = try E2EProbeUtil.unwrap(E2EProbeUtil.createFolder(name: "CampaignA", in: appState), "failed creating folder hierarchy")
        let subFolderId = try E2EProbeUtil.unwrap(E2EProbeUtil.createFolder(name: "Deliverables", parentId: rootFolderId, in: appState), "failed creating folder hierarchy")

        let heroId = try E2EProbeUtil.unwrap(
            E2EProbeUtil.importFiles([heroFile.path], into: appState, folderId: subFolderId).first,
            "failed importing hero_landscape.png"
        )

        func resolveFirstFile(res: ExportTransformResult?, in dir: URL) -> URL? {
            if let first = res?.files.first, !first.isEmpty {
                let u = first.hasPrefix("/") ? URL(fileURLWithPath: first) : dir.appendingPathComponent(first)
                if fm.fileExists(atPath: u.path) { return u }
            }
            if let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) {
                for case let u as URL in enumerator {
                    if (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                       !u.lastPathComponent.hasPrefix(".")
                    {
                        return u
                    }
                }
            }
            return nil
        }

        // 1) JPEG max_size=128
        let jpegRes = await appState.exportItems(
            ids: [heroId],
            request: ExportTransformRequest(outDir: outJpegDir, format: .jpeg, maxSize: 128, quality: 85, preserveFolders: false)
        )
        let jpegFile = resolveFirstFile(res: jpegRes, in: outJpegDir)
        let jpegBytes = jpegFile.flatMap { try? Data(contentsOf: $0) }
        let jpegMagicOk = (jpegBytes?.count ?? 0) >= 3 && jpegBytes?[0] == 0xFF && jpegBytes?[1] == 0xD8 && jpegBytes?[2] == 0xFF
        let jpegSize = jpegFile.flatMap { actionsProbeImagePixelSize(at: $0) }
        let jpegOk = jpegRes?.exportedCount == 1 && jpegMagicOk && jpegSize?.width == 128 && jpegSize?.height == 80

        // 2) PNG full size
        let pngRes = await appState.exportItems(
            ids: [heroId],
            request: ExportTransformRequest(outDir: outPngDir, format: .png, maxSize: nil, quality: 90, preserveFolders: false)
        )
        let pngFile = resolveFirstFile(res: pngRes, in: outPngDir)
        let pngBytes = pngFile.flatMap { try? Data(contentsOf: $0) }
        let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        let pngMagicOk = (pngBytes?.count ?? 0) >= pngMagic.count && Array(pngBytes!.prefix(pngMagic.count)) == pngMagic
        let pngSize = pngFile.flatMap { actionsProbeImagePixelSize(at: $0) }
        let pngOk = pngRes?.exportedCount == 1 && pngMagicOk && pngSize?.width == 320 && pngSize?.height == 200

        // 3) Original preserving folder tree
        let treeRes = await appState.exportItems(
            ids: [heroId],
            request: ExportTransformRequest(outDir: outTreeDir, format: .original, maxSize: nil, quality: 88, preserveFolders: true)
        )
        let treeFile = resolveFirstFile(res: treeRes, in: outTreeDir)
        let treeBytes = treeFile.flatMap { try? Data(contentsOf: $0) }
        let relPath = treeFile.map { $0.path.replacingOccurrences(of: outTreeDir.path, with: "") } ?? ""
        let hasSubfolder = relPath.contains("Deliverables") || relPath.contains("CampaignA")
        let treeOk = treeRes?.exportedCount == 1 && hasSubfolder && treeBytes == origBytes

        let passed = jpegOk && pngOk && treeOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "JPEG 128x80 (FF D8 FF), PNG 320x200 (89 50 4E 47), and Original folder-tree export (\(relPath)) byte-exact verified"
                : "jpegOk=\(jpegOk)(magic=\(jpegMagicOk),size=\(String(describing: jpegSize))) pngOk=\(pngOk)(magic=\(pngMagicOk),size=\(String(describing: pngSize))) treeOk=\(treeOk)(rel=\(relPath),bytesMatch=\(treeBytes == origBytes))",
            metrics: [
                "jpeg_width": jpegSize?.width ?? 0,
                "jpeg_height": jpegSize?.height ?? 0,
                "png_width": pngSize?.width ?? 0,
                "png_height": pngSize?.height ?? 0,
            ]
        )
    }
}

// MARK: - Case 3: Global Tag Rename / Merge / Delete + Tag Group CRUD + Autocomplete Ranking

@MainActor
private func runActionsGlobalTagsGroupsAndAutocomplete(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "actions", name: "actions_tags_global_ops_groups_crud_autocomplete") {
        let caseDir = tempRoot.appendingPathComponent("actions_tags_global_ops_groups_crud_autocomplete", isDirectory: true)
        let libURL = caseDir.appendingPathComponent("TagsVault.trovelib", isDirectory: true)
        let srcDir = caseDir.appendingPathComponent("src", isDirectory: true)

        var paths: [String] = []
        for i in 0..<5 {
            let u = srcDir.appendingPathComponent("tag_item_\(i).png")
            try E2EProbeUtil.expect(
                E2EProbeUtil.writeSyntheticImage(
                    to: u, width: 48, height: 48,
                    r: UInt8(40 + i * 35), g: UInt8(100 + i * 20), b: UInt8(210 - i * 25),
                    type: .png
                ),
                "failed generating synthetic image \(i)"
            )
            paths.append(u.path)
        }

        let (appState, _) = try await E2EProbeUtil.openManagedAppState(at: libURL, name: "TagsVault")
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let ids = E2EProbeUtil.importFiles(paths, into: appState)
        try E2EProbeUtil.expect(ids.count == 5, "expected 5 imported items, got \(ids.count)")

        // Seed controlled frequencies for autocomplete & global ops
        _ = await appState.updateItemsAsync(ids: ids, spec: ["addTags": ["xalpha"]]) // count 5 (contains "alp")
        _ = await appState.updateItemsAsync(ids: Array(ids[0...2]), spec: ["addTags": ["alpha"]]) // count 3 (prefix "alp")
        _ = await appState.updateItemsAsync(ids: [ids[0]], spec: ["addTags": ["alpine"]]) // count 1 (prefix "alp")
        _ = await appState.updateItemsAsync(ids: [ids[0], ids[1]], spec: ["addTags": ["old_tag"]]) // count 2
        _ = await appState.updateItemsAsync(ids: [ids[1], ids[2]], spec: ["addTags": ["merge_src"]]) // count 2
        _ = await appState.updateItemsAsync(ids: [ids[2], ids[3]], spec: ["addTags": ["merge_dst"]]) // count 2
        _ = await appState.updateItemsAsync(ids: [ids[3], ids[4]], spec: ["addTags": ["temp_del"]]) // count 2

        // 1) Autocomplete ranking: prefix matches (freq desc) MUST precede higher-frequency substring match
        let sugs = appState.tagAutocompleteSuggestions(for: "alp", excluding: [], limit: 10).map(\.name)
        let sugsExcl = appState.tagAutocompleteSuggestions(for: "alp", excluding: ["alpha"], limit: 10).map(\.name)
        let autocompleteOk = sugs.prefix(3).elementsEqual(["alpha", "alpine", "xalpha"])
            && !sugsExcl.contains("alpha")
            && sugsExcl.prefix(2).elementsEqual(["alpine", "xalpha"])

        // 2) Global rename
        let renameOk = await appState.renameGlobalTag(from: "old_tag", to: "renamed_tag")
        let renameVerified = renameOk
            && !appState.tags.contains(where: { $0.name == "old_tag" })
            && appState.tags.first(where: { $0.name == "renamed_tag" })?.count == 2

        // 3) Global merge
        let mergeOk = await appState.mergeGlobalTags(sources: ["merge_src"], into: "merge_dst")
        let mergeVerified = mergeOk
            && !appState.tags.contains(where: { $0.name == "merge_src" })
            && appState.tags.first(where: { $0.name == "merge_dst" })?.count == 3

        // 4) Global delete
        let deleteOk = await appState.deleteGlobalTag("temp_del")
        let deleteVerified = deleteOk && !appState.tags.contains(where: { $0.name == "temp_del" })

        // 5) Tag Group CRUD
        let createdGroup = await appState.createTagGroup(name: "DesignStyle", color: "blue", tags: ["alpha", "renamed_tag"])
        let createGrpOk: Bool = {
            guard let g = createdGroup else { return false }
            return appState.tagGroups.contains {
                $0.id == g.id && $0.name == "DesignStyle" && $0.color == "blue" && Set($0.tags) == Set(["alpha", "renamed_tag"])
            }
        }()

        var updateGrpOk = false
        var deleteGrpOk = false
        if let gid = createdGroup?.id {
            let updRes = await appState.updateTagGroup(id: gid, name: "VisualSystem", color: "purple", tags: ["alpha", "merge_dst"])
            updateGrpOk = updRes && appState.tagGroups.contains {
                $0.id == gid && $0.name == "VisualSystem" && $0.color == "purple" && Set($0.tags) == Set(["alpha", "merge_dst"])
            }
            let delRes = await appState.deleteTagGroup(id: gid)
            deleteGrpOk = delRes && !appState.tagGroups.contains(where: { $0.id == gid })
        }

        let passed = autocompleteOk && renameVerified && mergeVerified && deleteVerified && createGrpOk && updateGrpOk && deleteGrpOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "autocomplete prefix>freq>contains (\(sugs.prefix(3).joined(separator: ","))), global tag rename/merge/delete, and tagGroup CRUD verified"
                : "auto=\(autocompleteOk)(sugs=\(sugs)) ren=\(renameVerified) mrg=\(mergeVerified) del=\(deleteVerified) grpCreate=\(createGrpOk) grpUpd=\(updateGrpOk) grpDel=\(deleteGrpOk)",
            metrics: [
                "tags_after_ops": appState.tags.count,
                "autocomplete_hits": sugs.count,
            ]
        )
    }
}

// MARK: - Case 4: Batch Remove Tags/Folders/Annotation/URL + Batch Rename Preview/Exec + Undo/Redo

@MainActor
private func runActionsBatchEditRenamePreviewExecUndoRedo(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "actions", name: "actions_batch_edit_rename_preview_exec_undo_redo") {
        let caseDir = tempRoot.appendingPathComponent("actions_batch_edit_rename_preview_exec_undo_redo", isDirectory: true)
        let libURL = caseDir.appendingPathComponent("BatchEditVault.trovelib", isDirectory: true)
        let srcDir = caseDir.appendingPathComponent("src", isDirectory: true)

        let names = ["img_one", "img_two", "img_three"]
        var paths: [String] = []
        for (i, n) in names.enumerated() {
            let u = srcDir.appendingPathComponent("\(n).png")
            try E2EProbeUtil.expect(
                E2EProbeUtil.writeSyntheticImage(
                    to: u, width: 64, height: 64,
                    r: UInt8(60 + i * 50), g: UInt8(120 + i * 30), b: UInt8(180 - i * 30),
                    type: .png
                ),
                "failed generating fixture \(n)"
            )
            paths.append(u.path)
        }

        let (appState, _) = try await E2EProbeUtil.openManagedAppState(at: libURL, name: "BatchEditVault")
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let batchFolderId = try E2EProbeUtil.unwrap(E2EProbeUtil.createFolder(name: "CommonFolder", in: appState), "failed creating CommonFolder")
        let ids = E2EProbeUtil.importFiles(paths, into: appState, folderId: batchFolderId, tags: ["shared_batch"])
        try E2EProbeUtil.expect(ids.count == 3, "expected 3 imported items, got \(ids.count)")

        for (i, iid) in ids.enumerated() {
            _ = await appState.updateItemsAsync(ids: [iid], spec: ["addTags": ["unique_\(i)"]])
        }

        let idxSet = Set(ids.compactMap { appState.itemIndex(forItemId: $0) })
        let primaryIdx = appState.itemIndex(forItemId: ids[0])
        appState.setSelection(idxSet, primary: primaryIdx)

        // 1) Common tags & folders detection + batch removal
        let commonTagsBefore = appState.commonTagsForSelection()
        let commonFoldersBefore = appState.commonFoldersForSelection()
        let commonDetectedOk = commonTagsBefore == ["shared_batch"] && commonFoldersBefore == [batchFolderId]

        let rmTagOk = await appState.batchRemoveTags(["shared_batch"])
        let tagsAfterRmOk = rmTagOk
            && appState.commonTagsForSelection().isEmpty
            && ids.enumerated().allSatisfy { i, iid in
                let t = Set(E2EProbeUtil.itemBrief(id: iid, in: appState)?.tags ?? [])
                return !t.contains("shared_batch") && t.contains("unique_\(i)")
            }

        let rmFldOk = await appState.batchRemoveFromFolders([batchFolderId])
        let foldersAfterRmOk = rmFldOk
            && appState.commonFoldersForSelection().isEmpty
            && ids.allSatisfy { !(E2EProbeUtil.itemBrief(id: $0, in: appState)?.folders.contains(batchFolderId) ?? true) }

        // 2) Batch annotation + single URL edit
        let annotOk = await appState.batchUpdateAnnotation("Batch reviewed note")
        let annotVerified = annotOk && ids.allSatisfy {
            (E2EProbeUtil.itemDetail(id: $0, in: appState)?["annotation"] as? String) == "Batch reviewed note"
        }

        if let p0 = appState.itemIndex(forItemId: ids[0]) {
            appState.setSelection([p0], primary: p0)
        }
        let urlOk = await appState.updateSelectedURL("https://trove.example.com/item/1")
        let urlVerified = urlOk && (E2EProbeUtil.itemDetail(id: ids[0], in: appState)?["url"] as? String) == "https://trove.example.com/item/1"

        // 3) Batch rename preview + execute + Undo + Redo
        let req = BatchRenameRequest(
            mode: .affixAndReplace,
            prefix: "Shot_",
            suffix: "",
            findText: "img_",
            replaceText: "",
            useRegex: false,
            caseSensitive: false,
            enableNumbering: true,
            startNumber: 10,
            digits: 2,
            template: "{name}_{n}",
            renameDiskFile: false
        )
        let expectedNewNames = ["Shot_one_10", "Shot_two_11", "Shot_three_12"]

        let previewRows = await appState.previewBatchRename(ids: ids, request: req)
        let previewOk = previewRows.count == 3
            && previewRows.allSatisfy { $0.changed && $0.isValid }
            && previewRows.map(\.newName) == expectedNewNames
            && ids.compactMap { E2EProbeUtil.itemBrief(id: $0, in: appState)?.name } == names // preview did not mutate

        let untouched = await appState.previewBatchRename(ids: ids, request: BatchRenameRequest())
        try E2EProbeUtil.expect(untouched.count == ids.count && untouched.allSatisfy { $0.isValid && !$0.changed },
                               "Unchanged names should stay neutral in preview")
        let regexRequest = BatchRenameRequest(prefix: "{w}x{h}_", findText: "^img_(.*)$", replaceText: "$1",
                                               useRegex: true, enableNumbering: true, template: "{name}_{seq}",
                                               caseTransform: .uppercase)
        let regexRows = await appState.previewBatchRename(ids: ids, request: regexRequest, maxPreviewCount: 2)
        try E2EProbeUtil.expect(regexRows.map(\.newName) == ["64X64_ONE_001", "64X64_TWO_002"],
                               "Native capture groups, metadata and Rust sequence expansion")
        let invalid = await appState.previewBatchRename(ids: ids, request: BatchRenameRequest(prefix: "/"))
        try E2EProbeUtil.expect(invalid.count == ids.count && invalid.allSatisfy { !$0.isValid },
                               "Rust rejected invalid names before writing")
        if let path = Bundle.main.path(forResource: TroveL10n.activeLanguageCode, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            let expected = bundle.localizedString(forKey: "batchops.s2.rename.conflict.invalid_chars",
                                                  value: nil, table: "Localizable")
            try E2EProbeUtil.expect(invalid.allSatisfy { $0.conflict == expected },
                                   "Invalid-name preview lost its localized conflict")
        }
        let execOk = await appState.executeBatchRename(ids: ids, request: req)
        let afterExecNames = ids.compactMap { E2EProbeUtil.itemBrief(id: $0, in: appState)?.name }
        let execVerified = execOk && afterExecNames == expectedNewNames

        let undoOk = await appState.undoLastAsync()
        let afterUndoNames = ids.compactMap { E2EProbeUtil.itemBrief(id: $0, in: appState)?.name }
        let undoVerified = undoOk && afterUndoNames == names

        let redoOk = await appState.redoLastAsync()
        let afterRedoNames = ids.compactMap { E2EProbeUtil.itemBrief(id: $0, in: appState)?.name }
        let redoVerified = redoOk && afterRedoNames == expectedNewNames

        let passed = commonDetectedOk && tagsAfterRmOk && foldersAfterRmOk && annotVerified && urlVerified
            && previewOk && execVerified && undoVerified && redoVerified
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "common tags/folders remove, batch annotation, URL save, rename.batch preview->exec->undo->redo all verified"
                : "common=\(commonDetectedOk) rmTag=\(tagsAfterRmOk) rmFld=\(foldersAfterRmOk) annot=\(annotVerified) url=\(urlVerified) prev=\(previewOk)(\(previewRows.map(\.newName))) exec=\(execVerified)(\(afterExecNames)) undo=\(undoVerified)(\(afterUndoNames)) redo=\(redoVerified)(\(afterRedoNames))",
            metrics: ["preview_rows": previewRows.count]
        )
    }
}

// MARK: - Case 5: Smart Folder Lifecycle + Folder Move/Sort/OrderBy + Empty Trash + Missing Relink + Snapshot

@MainActor
private func runActionsSmartFolderFoldersTrashMissingSnapshot(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "actions", name: "actions_smartfolder_folders_trash_missing_snapshot") {
        let caseDir = try E2EProbeUtil.makeTempDir("actions_smartfolder_folders_trash_missing_snapshot", under: tempRoot)
        let libURL = caseDir.appendingPathComponent("MaintVault.trovelib", isDirectory: true)
        let srcDir = caseDir.appendingPathComponent("src", isDirectory: true)
        let recoveryDir = try E2EProbeUtil.makeTempDir("recovery", under: caseDir)
        let inPlaceDir = try E2EProbeUtil.makeTempDir("inplace_guard", under: caseDir)
        let snapOutsideURL = caseDir.appendingPathComponent("verified_snapshot.sqlite")
        let snapInsideURL = libURL.appendingPathComponent("forbidden_inside.sqlite")
        let fm = FileManager.default

        var paths: [String] = []
        for (i, stem) in ["sf_star5", "sf_hero", "missing_target", "trash_target"].enumerated() {
            let u = srcDir.appendingPathComponent("\(stem).png")
            try E2EProbeUtil.expect(
                E2EProbeUtil.writeSyntheticImage(
                    to: u, width: 64 + i * 8, height: 64,
                    r: UInt8(50 + i * 45), g: UInt8(90 + i * 35), b: UInt8(200 - i * 30),
                    type: .png
                ),
                "failed generating fixture \(stem)"
            )
            paths.append(u.path)
        }
        _ = E2EProbeUtil.writeSyntheticImage(
            to: inPlaceDir.appendingPathComponent("keep_safe.png"),
            width: 32, height: 32, r: 90, g: 180, b: 120, type: .png
        )

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, name: "MaintVault")
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let ids = E2EProbeUtil.importFiles(paths, into: appState)
        try E2EProbeUtil.expect(ids.count == 4, "expected 4 imported items, got \(ids.count)")
        let idStar5 = ids[0]
        let idHero = ids[1]
        let idMissing = ids[2]
        let idTrash = ids[3]

        _ = await appState.updateItemsAsync(ids: [idStar5], spec: ["star": 5])
        _ = await appState.updateItemsAsync(ids: [idHero], spec: ["addTags": ["hero_pick"]])

        // 1) Smart Folder: create -> hit verify -> edit conditions -> hit verify -> delete
        let sfCreateOk = await appState.saveSmartFolder(
            editingId: nil,
            name: "FiveStarOnly",
            conditions: [
                SmartFolderConditionGroup(
                    match: "AND",
                    rules: [SmartFolderConditionRule(property: "rating", method: "equal", stringValue: "5")]
                )
            ],
            iconColor: "orange"
        )
        let createdSF = appState.smartFolders.first(where: { $0.name == "FiveStarOnly" })
        var sfHit1Ok = false
        var sfEditOk = false
        var sfHit2Ok = false
        var sfDeleteOk = false
        if let sfId = createdSF?.id {
            appState.setScope(.smartFolder(sfId))
            sfHit1Ok = appState.matchedTotal == 1

            sfEditOk = await appState.saveSmartFolder(
                editingId: sfId,
                name: "FiveStarOrHero",
                conditions: [
                    SmartFolderConditionGroup(
                        match: "OR",
                        rules: [
                            SmartFolderConditionRule(property: "rating", method: "equal", stringValue: "5"),
                            SmartFolderConditionRule(property: "tags", method: "union", listValues: ["hero_pick"]),
                        ]
                    )
                ],
                iconColor: "purple"
            )
            appState.runQueryAndLayout()
            sfHit2Ok = appState.smartFolders.contains(where: { $0.id == sfId && $0.name == "FiveStarOrHero" })
                && appState.matchedTotal == 2

            sfDeleteOk = await appState.deleteSmartFolder(id: sfId)
                && !appState.smartFolders.contains(where: { $0.id == sfId })
        }
        appState.setScope(.all)
        let smartFolderOk = sfCreateOk && createdSF != nil && sfHit1Ok && sfEditOk && sfHit2Ok && sfDeleteOk

        // 2) Folder move + reorder + set_order_by
        let fldA = try E2EProbeUtil.unwrap(E2EProbeUtil.createFolder(name: "FldA", in: appState), "failed creating FldA/FldB/FldC")
        let fldB = try E2EProbeUtil.unwrap(E2EProbeUtil.createFolder(name: "FldB", in: appState), "failed creating FldA/FldB/FldC")
        let fldC = try E2EProbeUtil.unwrap(E2EProbeUtil.createFolder(name: "FldC", in: appState), "failed creating FldA/FldB/FldC")

        let moveOk = await appState.moveFolder(id: fldC, newParentId: fldA)
        let movedIsChild = appState.folderTree.first(where: { $0.id == fldA })?.children.contains(where: { $0.id == fldC }) == true
        let sortOk = await appState.reorderFolders(parentId: nil, orderedIds: [fldB, fldA])
        let topIds = appState.folderTree.map(\.id)
        let orderBFirst: Bool = {
            guard let iB = topIds.firstIndex(of: fldB), let iA = topIds.firstIndex(of: fldA) else { return false }
            return iB < iA
        }()
        let orderByOk = await appState.setFolderOrderBy(id: fldA, orderBy: "NAME", increasing: true)
        let foldersOk = moveOk && movedIsChild && sortOk && orderBFirst && orderByOk

        // 3) Empty Trash (+ verify In-Place blocks emptyTrash)
        let trashMoveRes = lib.runAction(name: "trash.move", params: ["ids": [idTrash]], dryRun: false, journalDir: appState.journalDir)
        appState.refreshSummary()
        let trashedOk = (trashMoveRes?["status"] as? String) == "success" && appState.deletedCount == 1
        let emptyOk = await appState.emptyTrash()
        let emptyVerified = trashedOk && emptyOk && appState.deletedCount == 0

        let inPlaceAppState = AppState()
        inPlaceAppState.isLiveUITestMode = true
        defer {
            inPlaceAppState.ingestManager.shutdown()
            inPlaceAppState.libraryWatcher?.stop()
        }
        let mounted = await inPlaceAppState.mountInPlaceFolder(path: inPlaceDir.path, name: "InPlaceTrashGuard")
        let inPlaceBlockedEmpty: Bool
        if case .success = mounted {
            inPlaceBlockedEmpty = !(await inPlaceAppState.emptyTrash())
        } else {
            inPlaceBlockedEmpty = false
        }

        // 4) Missing file detection & auto-relink
        let missingIdxBefore = appState.itemIndex(forItemId: idMissing)
        let missingOrigPathBefore = missingIdxBefore.flatMap { lib.originalPath(itemIdx: $0) } ?? ""
        var missingRelinkOk = false
        var relinkDetail = ""
        if !missingOrigPathBefore.isEmpty && fm.fileExists(atPath: missingOrigPathBefore) {
            let origFileName = URL(fileURLWithPath: missingOrigPathBefore).lastPathComponent
            let recoveredFileURL = recoveryDir.appendingPathComponent(origFileName)
            try? fm.copyItem(at: URL(fileURLWithPath: missingOrigPathBefore), to: recoveredFileURL)
            try? fm.removeItem(atPath: missingOrigPathBefore)
            let dbPath = libURL.appendingPathComponent("catalog.sqlite").path
            let escapedId = idMissing.replacingOccurrences(of: "'", with: "''")
            let sqlOk = E2EProbeUtil.sqliteExec(dbPath: dbPath, sql: "UPDATE assets SET is_missing = 1 WHERE id = '\(escapedId)';")
            let reloaded = lib.reload()
            appState.refreshSummary()
            let detectedMissing = appState.missingCount >= 1
                && appState.missingItems().contains(where: { $0.id == idMissing })

            let (relinkedCount, remainingCount) = await appState.autoRelinkMissingItems(in: recoveryDir)
            let newOrigPath = appState.itemIndex(forItemId: idMissing).flatMap { lib.originalPath(itemIdx: $0) } ?? ""
            let restoredOnDisk = !newOrigPath.isEmpty && fm.fileExists(atPath: newOrigPath)
            missingRelinkOk = sqlOk && reloaded && detectedMissing && relinkedCount == 1 && remainingCount == 0
                && appState.missingCount == 0 && restoredOnDisk
            relinkDetail = "sql=\(sqlOk) reload=\(reloaded) det=\(detectedMissing) relinked=\(relinkedCount) rem=\(remainingCount) missCnt=\(appState.missingCount) onDisk=\(restoredOnDisk)"
        } else {
            relinkDetail = "origMissingBefore=\(missingOrigPathBefore)"
        }

        // 5) Snapshot creation (refuse inside library; outside passes SQLite integrity_check)
        let insideRefused = (await appState.createLibrarySnapshot(destinationURL: snapInsideURL)) == nil
        let snapRes = await appState.createLibrarySnapshot(destinationURL: snapOutsideURL)
        let snapIntegrity = snapRes.flatMap { E2EProbeUtil.sqliteScalarString(dbPath: $0.path, sql: "PRAGMA integrity_check;") }
        let snapAssetCountStr = snapRes.flatMap { E2EProbeUtil.sqliteScalarString(dbPath: $0.path, sql: "SELECT COUNT(*) FROM assets;") }
        let snapAssetCount = snapAssetCountStr.flatMap(Int.init) ?? 0
        let snapshotOk = insideRefused
            && snapRes != nil
            && (snapRes?.bytes ?? 0) > 0
            && fm.fileExists(atPath: snapOutsideURL.path)
            && snapIntegrity?.lowercased() == "ok"
            && snapAssetCount >= 3

        let passed = smartFolderOk && foldersOk && emptyVerified && inPlaceBlockedEmpty && missingRelinkOk && snapshotOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "smartFolder CRUD(hits 1->2->del), folder move/sort/orderBy, emptyTrash(in-place safely blocked), missing autoRelink, and SQLite snapshot integrity_check=ok (\(snapAssetCount) assets)"
                : "sf=\(smartFolderOk)(c=\(sfCreateOk),h1=\(sfHit1Ok),e=\(sfEditOk),h2=\(sfHit2Ok),d=\(sfDeleteOk)) fld=\(foldersOk)(mv=\(moveOk)/\(movedIsChild),sort=\(sortOk)/\(orderBFirst),ord=\(orderByOk)) trash=\(emptyVerified) ipGuard=\(inPlaceBlockedEmpty) relink=\(missingRelinkOk)(\(relinkDetail)) snap=\(snapshotOk)(inRef=\(insideRefused),int=\(snapIntegrity ?? "nil"),cnt=\(snapAssetCount))",
            metrics: [
                "snapshot_bytes": Int(snapRes?.bytes ?? 0),
                "snapshot_assets": snapAssetCount,
            ]
        )
    }
}
#endif
