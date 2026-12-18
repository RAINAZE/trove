import CTroveFFI
import Foundation

extension TroveLibraryHandle {
    // MARK: - Writes, Actions & Undo/Redo

    private static func normalizeUpdateSpec(_ spec: [String: Any]) -> [String: Any] {
        var out = spec
        let aliasPairs: [(String, String)] = [
            ("tagsAdd", "addTags"), ("tags_add", "addTags"),
            ("tagsRemove", "removeTags"), ("tags_remove", "removeTags"),
            ("foldersAdd", "addFolders"), ("folders_add", "addFolders"),
            ("foldersRemove", "removeFolders"), ("folders_remove", "removeFolders"),
        ]
        for (alias, canonical) in aliasPairs {
            guard let val = out.removeValue(forKey: alias) else { continue }
            if let existing = out[canonical] as? [String], let extra = val as? [String] {
                var seen = Set(existing)
                var merged = existing
                for item in extra where seen.insert(item).inserted { merged.append(item) }
                out[canonical] = merged
            } else if out[canonical] == nil {
                out[canonical] = val
            }
        }
        return out
    }

    func updateItems(ids: [String], spec: [String: Any], journalDir: String?) -> [String: Any]? {
        let normalizedSpec = Self.normalizeUpdateSpec(spec)
        guard let idsStr = FFIJSON.encode(ids, context: "updateItems.ids"),
              let specStr = FFIJSON.encode(normalizedSpec, context: "updateItems.spec")
        else { return nil }
        let raw = idsStr.withCString { iPtr in
            specStr.withCString { sPtr in
                FFIJSON.withOptionalCString(journalDir) { trove_item_update_json(ptr, iPtr, sPtr, $0) }
            }
        }
        return FFIJSON.decodeDict(raw)
    }

    func updateItemsBatch(
        ids: [String],
        tagsAdd: [String]? = nil,
        tagsRemove: [String]? = nil,
        foldersAdd: [String]? = nil,
        foldersRemove: [String]? = nil,
        annotation: String? = nil,
        url: String? = nil,
        star: Int? = nil,
        name: String? = nil,
        journalDir: String? = nil
    ) -> [String: Any]? {
        var spec: [String: Any] = [:]
        if let tagsAdd, !tagsAdd.isEmpty { spec["addTags"] = tagsAdd }
        if let tagsRemove, !tagsRemove.isEmpty { spec["removeTags"] = tagsRemove }
        if let foldersAdd, !foldersAdd.isEmpty { spec["addFolders"] = foldersAdd }
        if let foldersRemove, !foldersRemove.isEmpty { spec["removeFolders"] = foldersRemove }
        if let annotation { spec["annotation"] = annotation }
        if let url { spec["url"] = url }
        if let star { spec["star"] = star }
        if let name { spec["name"] = name }
        guard !spec.isEmpty else { return ["status": "success", "updated": 0] }
        return updateItems(ids: ids, spec: spec, journalDir: journalDir)
    }

    func undo(journalDir: String?) -> [String: Any]? {
        FFIJSON.decodeDict(FFIJSON.withOptionalCString(journalDir) { trove_undo_json(ptr, $0) })
    }

    func redo() -> [String: Any]? { FFIJSON.decodeDict(trove_redo_json(ptr)) }
    func historyStateDict() -> [String: Any]? { FFIJSON.decodeDict(trove_lib_history_state_json(ptr)) }

    func historyState() -> LibraryHistoryState? {
        guard let top = historyStateDict() else { return nil }
        let d = FFIJSON.unwrapData(top)
        return LibraryHistoryState(
            cursor: FFIJSON.int64(d, "cursor") ?? 0,
            canUndo: FFIJSON.bool(d, "canUndo", "can_undo") ?? false,
            canRedo: FFIJSON.bool(d, "canRedo", "can_redo") ?? false,
            undoLabel: FFIJSON.str(d, "undoLabel", "undo_label") ?? "",
            redoLabel: FFIJSON.str(d, "redoLabel", "redo_label") ?? ""
        )
    }

    func runAction(
        name: String,
        params: [String: Any],
        dryRun: Bool = false,
        journalDir: String?
    ) -> [String: Any]? {
        guard let paramsStr = FFIJSON.encode(params, context: "runAction.\(name)") else { return nil }
        let raw = name.withCString { aPtr in
            paramsStr.withCString { pPtr in
                FFIJSON.withOptionalCString(journalDir) { trove_action_run_json(ptr, aPtr, pPtr, dryRun, $0) }
            }
        }
        return FFIJSON.decodeDict(raw)
    }

    /// Runs an action and returns the unwrapped `data` payload when `status == "success"`.
    func runActionOK(
        name: String,
        params: [String: Any] = [:],
        dryRun: Bool = false,
        journalDir: String? = nil
    ) -> [String: Any]? {
        guard let res = runAction(name: name, params: params, dryRun: dryRun, journalDir: journalDir),
              FFIJSON.isSuccess(res)
        else { return nil }
        return FFIJSON.unwrapData(res)
    }

    // MARK: - Typed Action Wrappers (Virtual, Compound, Duplicates, Export, Tags, SmartFolders, Folders, Maintenance)

    func createVirtualAsset(
        kind: VirtualPayloadKind,
        name: String,
        bodyText: String,
        bodyJson: [String: Any]? = nil,
        tags: [String] = [],
        folders: [String] = [],
        url: String? = nil,
        journalDir: String?
    ) -> [String: Any]? {
        var params: [String: Any] = [
            "payload_kind": kind.rawValue,
            "name": name,
            "body_text": bodyText,
            "domain": kind.defaultDomain.wireKey,
        ]
        if let bodyJson, let encoded = FFIJSON.encode(bodyJson, context: "virtual.create.bodyJson") {
            params["body_json"] = encoded
        }
        if !tags.isEmpty { params["tags"] = tags }
        if !folders.isEmpty { params["folders"] = folders }
        if let url, !url.isEmpty { params["url"] = url }
        return runAction(name: "virtual.create", params: params, journalDir: journalDir)
    }

    func updateVirtualAsset(
        id: String,
        bodyText: String? = nil,
        bodyJson: [String: Any]? = nil,
        name: String? = nil,
        journalDir: String?
    ) -> [String: Any]? {
        var params: [String: Any] = ["id": id]
        if let bodyText { params["body_text"] = bodyText }
        if let bodyJson, let encoded = FFIJSON.encode(bodyJson, context: "virtual.update.bodyJson") {
            params["body_json"] = encoded
        }
        if let name { params["name"] = name }
        return runAction(name: "virtual.update", params: params, journalDir: journalDir)
    }

    func dissolveCompound(id: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "compound.dissolve", params: ["id": id], journalDir: journalDir)
    }

    func setCompoundPrimary(parentId: String, memberId: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "compound.set_primary", params: ["id": parentId, "member_id": memberId], journalDir: journalDir)
    }

    func groupCompound(ids: [String], kind: CompoundKind, primaryId: String? = nil, journalDir: String?) -> [String: Any]? {
        var params: [String: Any] = ["ids": ids, "compound_kind": kind.wireKey]
        if let primaryId, !primaryId.isEmpty { params["primary_id"] = primaryId }
        return runAction(name: "compound.group", params: params, journalDir: journalDir)
    }

    func findDuplicates(mode: String = "exact", threshold: Int = 3, minSize: Int = 1024) -> DuplicateScanResult? {
        let normMode = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "similar" ? "similar" : "exact"
        var params: [String: Any] = ["mode": normMode, "min_size": max(0, minSize)]
        if normMode == "similar" { params["threshold"] = max(0, min(7, threshold)) }
        guard let data = runActionOK(name: "dup.find", params: params) else { return nil }
        return Self.parseDuplicateScanResult(from: data, requestedMode: normMode, requestedThreshold: threshold)
    }

    static func parseDuplicateScanResult(
        from data: [String: Any],
        requestedMode: String,
        requestedThreshold: Int
    ) -> DuplicateScanResult {
        let mode = FFIJSON.str(data, "mode") ?? requestedMode
        let threshold = FFIJSON.int(data, "threshold") ?? requestedThreshold
        let rawGroups = FFIJSON.dictArray(data, "groups") ?? []

        var parsedGroups: [DuplicateGroupInfo] = []
        parsedGroups.reserveCapacity(rawGroups.count)
        for (idx, g) in rawGroups.enumerated() {
            let groupSize = FFIJSON.uint64(g, "size") ?? 0
            let perItemSizes = FFIJSON.numArray(g, "sizes")?.map(\.int64Value) ?? []
            let rawItems = FFIJSON.dictArray(g, "items") ?? []

            var entries: [DuplicateItemEntry] = []
            entries.reserveCapacity(rawItems.count)
            for (itemPos, itemDict) in rawItems.enumerated() {
                let fallbackSz = itemPos < perItemSizes.count ? perItemSizes[itemPos] : Int64(min(groupSize, UInt64(Int64.max)))
                if let entry = DuplicateItemEntry(dict: itemDict, fallbackSize: fallbackSz) {
                    entries.append(entry)
                }
            }
            guard entries.count >= 2 else { continue }
            let key = FFIJSON.str(g, "sha1", "hash") ?? "dup_\(idx)"
            let fallbackKeep = FFIJSON.str(g, "keep") ?? entries.first?.id ?? ""
            parsedGroups.append(DuplicateGroupInfo(
                id: "\(mode):\(key):\(idx)",
                key: key,
                mode: mode,
                distance: FFIJSON.int(g, "dist") ?? 0,
                size: groupSize,
                wastedBytes: FFIJSON.uint64(g, "wasted") ?? 0,
                recommendedKeepId: DuplicateGroupInfo.chooseRecommendedKeepId(from: entries, fallback: fallbackKeep),
                items: entries
            ))
        }

        return DuplicateScanResult(
            mode: mode,
            threshold: threshold,
            groups: parsedGroups,
            duplicateItemCount: parsedGroups.reduce(0) { $0 + max(0, $1.items.count - 1) },
            totalGroupedItems: parsedGroups.reduce(0) { $0 + $1.items.count },
            wastedBytes: FFIJSON.uint64(data, "wasted") ?? parsedGroups.reduce(0) { $0 &+ $1.wastedBytes },
            scannedCount: FFIJSON.int(data, "scanned") ?? 0,
            hashedCount: FFIJSON.int(data, "hashed") ?? 0,
            cachedCount: FFIJSON.int(data, "cached") ?? 0,
            capped: FFIJSON.bool(data, "capped") ?? false
        )
    }

    func mergeDuplicates(
        keepId: String,
        dropIds: [String],
        mergeTags: Bool = true,
        mergeFolders: Bool = true,
        journalDir: String?
    ) -> [String: Any]? {
        runAction(
            name: "dup.merge",
            params: ["keep": keepId, "ids": dropIds, "merge_tags": mergeTags, "merge_folders": mergeFolders],
            journalDir: journalDir
        )
    }

    func exportTransform(
        ids: [String],
        request: ExportTransformRequest,
        sequence: [Int]? = nil,
        dryRun: Bool = false,
        journalDir: String? = nil
    ) -> [String: Any]? {
        var params: [String: Any] = [
            "out_dir": request.outDir.standardizedFileURL.path,
            "ids": ids,
            "format": request.format.rawValue,
            "preserve_folders": request.preserveFolders,
            "strip_metadata": request.stripMetadata,
            "color_profile": request.colorProfile,
            "keep_original_format_on_resize": request.keepOriginalFormatOnResize,
            "force": true,
        ]
        if let sequence { params["sequence"] = sequence }
        if let maxSize = request.maxSize, maxSize > 0 { params["max_size"] = min(65_535, maxSize) }
        if request.format.supportsQuality || request.keepOriginalFormatOnResize {
            params["quality"] = max(1, min(100, request.quality))
        }
        if let tpl = request.filenameTemplate?.trimmingCharacters(in: .whitespacesAndNewlines), !tpl.isEmpty {
            params["filename_template"] = tpl
        }
        return runAction(name: "export.transform", params: params, dryRun: dryRun, journalDir: journalDir)
    }

    static func parseExportTransformResult(from res: [String: Any]?) -> ExportTransformResult? {
        guard let res, FFIJSON.isSuccess(res), let d = res["data"] as? [String: Any] else { return nil }
        let parsedItems: [ExportedItemEntry] = (FFIJSON.dictArray(d, "items") ?? []).compactMap { row in
            guard let id = FFIJSON.nonEmptyStr(row, "id") else { return nil }
            return ExportedItemEntry(
                id: id,
                name: FFIJSON.str(row, "name") ?? id,
                targetPath: FFIJSON.str(row, "target") ?? "",
                bytes: FFIJSON.uint64(row, "bytes") ?? 0,
                mode: FFIJSON.str(row, "mode") ?? "original",
                srcWidth: FFIJSON.int(row, "src_w") ?? 0,
                srcHeight: FFIJSON.int(row, "src_h") ?? 0,
                dstWidth: FFIJSON.int(row, "dst_w") ?? 0,
                dstHeight: FFIJSON.int(row, "dst_h") ?? 0
            )
        }
        let parsedErrors: [String] = ((d["errors"] as? [Any]) ?? []).compactMap { entry in
            if let s = entry as? String, !s.isEmpty { return s }
            if let dict = entry as? [String: Any],
               let msg = FFIJSON.nonEmptyStr(dict, "error", "reason", "message")
            {
                if let iid = FFIJSON.nonEmptyStr(dict, "id") { return "\(iid)：\(msg)" }
                return msg
            }
            return nil
        }
        return ExportTransformResult(
            exportedCount: FFIJSON.int(d, "exported") ?? parsedItems.count,
            failedCount: FFIJSON.int(d, "failed") ?? parsedErrors.count,
            skippedCount: FFIJSON.int(d, "skipped") ?? 0,
            totalBytes: FFIJSON.uint64(d, "bytes") ?? 0,
            outDir: FFIJSON.str(d, "out_dir", "outDir") ?? "",
            files: FFIJSON.strArray(d, "files") ?? parsedItems.map(\.targetPath),
            items: parsedItems,
            errors: parsedErrors,
            notes: FFIJSON.strArray(d, "notes") ?? []
        )
    }

    // MARK: - Tags, Batch Rename, Folders & Maintenance

    func renameGlobalTag(from oldName: String, to newName: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "tag.rename", params: ["old": oldName, "new": newName], journalDir: journalDir)
    }

    func mergeGlobalTag(source: String, into target: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "tag.merge", params: ["src": source, "dst": target], journalDir: journalDir)
    }

    func mergeGlobalTags(sources: [String], into target: String, journalDir: String?) -> [String: Any]? {
        if sources.count == 1, let single = sources.first {
            return mergeGlobalTag(source: single, into: target, journalDir: journalDir)
        }
        return runAction(name: "tag.merge", params: ["sources": sources, "dst": target], journalDir: journalDir)
    }

    func deleteGlobalTag(_ name: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "tag.delete", params: ["name": name], journalDir: journalDir)
    }

    func createTagGroup(
        name: String,
        color: String?,
        tags: [String],
        description: String? = nil,
        journalDir: String?
    ) -> [String: Any]? {
        var params: [String: Any] = ["name": name, "tags": tags]
        if let color, !color.isEmpty { params["color"] = color }
        if let description, !description.isEmpty { params["description"] = description }
        return runAction(name: "taggroup.create", params: params, journalDir: journalDir)
    }

    func updateTagGroup(
        id: String,
        name: String?,
        color: String?,
        tags: [String]?,
        description: String? = nil,
        journalDir: String?
    ) -> [String: Any]? {
        var patch: [String: Any] = [:]
        if let name { patch["name"] = name }
        if let color { patch["color"] = color }
        if let tags { patch["tags"] = tags }
        if let description { patch["description"] = description }
        return runAction(name: "taggroup.update", params: ["id": id, "patch": patch], journalDir: journalDir)
    }

    func deleteTagGroup(id: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "taggroup.delete", params: ["id": id], journalDir: journalDir)
    }

    func previewRenameBatch(
        ids: [String], request: BatchRenameRequest, renameDisk: Bool, indexMap: [String: UInt32]?
    ) -> [BatchRenamePreviewRow] {
        var params: [String: Any] = [
            "ids": ids, "template": request.wireTemplate,
            "prefix": request.prefix, "suffix": request.suffix,
            "seq_start": request.startNumber, "seq_pad": request.digits,
            "case": request.caseTransform.rawValue, "rename_disk": renameDisk
        ]
        func failure(_ message: String) -> [BatchRenamePreviewRow] {
            ids.map { BatchRenamePreviewRow(id: $0, oldName: "", newName: "", ext: "", changed: false, conflict: message) }
        }
        // Only native text replacement needs original names. Preserve Foundation's
        // Unicode and ICU capture semantics, fetching the names in a single slab.
        if !request.findText.isEmpty {
            let indices: [UInt32]
            if let indexMap {
                indices = ids.compactMap { indexMap[$0] }
            } else {
                let targets = Set(ids)
                var selected: [String: UInt32] = [:]
                for (i, id) in allItemIds().enumerated() where targets.contains(id) {
                    selected[id] = UInt32(i)
                }
                indices = ids.compactMap { selected[$0] }
            }
            guard indices.count == ids.count, !Task.isCancelled else { return [] }
            let names = itemCaptionsSlab(itemIndices: indices, includeName: true, includeDims: false, includeSize: false)
            if request.useRegex {
                do {
                    let regex = try NSRegularExpression(pattern: request.findText,
                                                        options: request.caseSensitive ? [] : [.caseInsensitive])
                    params["base_names"] = names.map { name in
                        regex.stringByReplacingMatches(in: name, range: NSRange(name.startIndex..., in: name),
                                                       withTemplate: request.replaceText)
                    }
                } catch {
                    return failure(TroveL10n.f("batchops.s2.rename.invalid_regex", fallback: "正则表达式无效：%@", error.localizedDescription))
                }
            } else {
                params["base_names"] = names.map {
                    $0.replacingOccurrences(of: request.findText, with: request.replaceText,
                                            options: request.caseSensitive ? [] : [.caseInsensitive])
                }
            }
        }
        guard !Task.isCancelled else { return [] }
        let response = runAction(name: "rename.batch", params: params, dryRun: true, journalDir: nil)
        guard let data = response?["data"] as? [String: Any],
              let items = data["items"] as? [[String: Any]] else {
            return failure(response?["message"] as? String ?? TroveL10n.t("rename.s2.error.incomplete", fallback: "批量重命名未完成，请检查校验提示或资源库写入权限。"))
        }
        return items.compactMap { item in
            guard let id = item["id"] as? String, let old = item["old"] as? String,
                  let new = item["new"] as? String, let ext = item["ext"] as? String else { return nil }
            let conflict: String?
            if item["unchanged"] as? Bool == true {
                conflict = nil
            } else if let reason = item["reason"] as? String {
                let code = item["reasonCode"] as? String
                conflict = code.map { TroveL10n.t("batchops.s2.rename.conflict.\($0)", fallback: reason) } ?? reason
            } else if new.count > 200 {
                conflict = TroveL10n.t("batchops.s2.rename.conflict.too_long", fallback: "名称过长（最多 200 字符）")
            } else {
                conflict = nil
            }
            return BatchRenamePreviewRow(id: id, oldName: old, newName: new, ext: ext,
                                        changed: item["changed"] as? Bool == true, conflict: conflict)
        }
    }

    func executeRenameBatch(pairs: [(String, String)], renameDisk: Bool = false, journalDir: String?) -> [String: Any]? {
        runAction(
            name: "rename.batch",
            params: ["pairs": pairs.map { [$0.0, $0.1] }, "rename_disk": renameDisk],
            journalDir: journalDir
        )
    }

    func createSmartFolder(
        name: String,
        conditions: [[String: Any]],
        icon: String = "",
        iconColor: String = "",
        journalDir: String?
    ) -> [String: Any]? {
        runAction(
            name: "smartfolder.create",
            params: ["name": name, "conditions": conditions, "icon": icon, "icon_color": iconColor],
            journalDir: journalDir
        )
    }

    func updateSmartFolder(id: String, patch: [String: Any], journalDir: String?) -> [String: Any]? {
        runAction(name: "smartfolder.update", params: ["sfid": id, "patch": patch], journalDir: journalDir)
    }

    func deleteSmartFolder(id: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "smartfolder.delete", params: ["sfid": id], journalDir: journalDir)
    }

    func moveFolder(id: String, newParentId: String?, index: Int? = nil, journalDir: String?) -> [String: Any]? {
        var params: [String: Any] = [
            "fid": id,
            "parent_id": (newParentId?.isEmpty == false) ? newParentId! : NSNull(),
        ]
        if let index { params["index"] = index }
        return runAction(name: "folder.move", params: params, journalDir: journalDir)
    }

    func sortFolders(parentId: String?, orderedIds: [String], journalDir: String?) -> [String: Any]? {
        var params: [String: Any] = ["order": orderedIds]
        if let parentId, !parentId.isEmpty { params["parent_id"] = parentId }
        return runAction(name: "folder.sort", params: params, journalDir: journalDir)
    }

    func setFolderOrderBy(id: String, orderBy: String, increasing: Bool, journalDir: String?) -> [String: Any]? {
        runAction(
            name: "folder.set_order_by",
            params: ["fid": id, "order_by": orderBy, "sort_increase": increasing],
            journalDir: journalDir
        )
    }

    func emptyTrash(ids: [String]? = nil, journalDir: String?) -> [String: Any]? {
        var params: [String: Any] = [:]
        if let ids, !ids.isEmpty { params["ids"] = ids }
        return runAction(name: "trash.empty", params: params, journalDir: journalDir)
    }

    func relinkMissingItem(id: String, newPath: String, journalDir: String?) -> [String: Any]? {
        runAction(name: "missing.relink", params: ["iid": id, "path": newPath], journalDir: journalDir)
    }

    func createSnapshot(destinationPath: String, journalDir: String? = nil) -> [String: Any]? {
        runAction(name: "snapshot.create", params: ["path": destinationPath], journalDir: journalDir)
    }
}
