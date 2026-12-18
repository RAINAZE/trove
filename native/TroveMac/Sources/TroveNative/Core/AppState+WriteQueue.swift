import AppKit
import Foundation
import UniformTypeIdentifiers

extension AppState {
    // MARK: - Unified Serialized Write Queue (Zero Main-Thread Disk IO, Zero Concurrent Write Races)

    /// Core single-queue serialized write primitive shared by callback and async write wrappers.
    /// Brackets work on `writeQueue` with `LibraryWatcher.markSelfWrite()` and records iCloud soft-lease mutation.
    func enqueueOnWriteQueue<T>(
        lib: TroveLibraryHandle,
        operation: @escaping (TroveLibraryHandle, String) -> (result: T, didMutate: Bool),
        completion: @escaping (T, Bool, [String: Any]?) -> Void
    ) {
        let jdir = journalDir
        let pathSnap = libraryPath
        let watcher = libraryWatcher
        let isCloudManaged = (supportsCloudSoftLease && !pathSnap.isEmpty)
        let leaseMgr = cloudSoftLease
        watcher?.markSelfWrite()
        writeQueue.async {
            watcher?.markSelfWrite()
            let (res, didMutate) = operation(lib, jdir)
            if didMutate && isCloudManaged {
                leaseMgr.noteLocalMutation(libraryURL: URL(fileURLWithPath: pathSnap))
            }
            watcher?.markSelfWrite()
            let sum = didMutate ? lib.summaryDict() : nil
            completion(res, didMutate, sum)
        }
    }

    func executeOnWriteQueue<T>(
        lib: TroveLibraryHandle,
        operation: @escaping (TroveLibraryHandle, String) -> (result: T, didMutate: Bool)
    ) async -> (result: T, didMutate: Bool, summary: [String: Any]?) {
        await withCheckedContinuation { cont in
            enqueueOnWriteQueue(lib: lib, operation: operation) { res, didMutate, sum in
                cont.resume(returning: (res, didMutate, sum))
            }
        }
    }

    /// Executes a mutating Rust FFI operation on the single serial `writeQueue`, bracketed by
    /// `LibraryWatcher.markSelfWrite()` before and after completion, then applies UI refresh
    /// back on `@MainActor` only if the same library handle is still active.
    @discardableResult
    func performSerializedWrite(
        showBusySpinner: Bool = false,
        operation: @escaping (TroveLibraryHandle, String) -> [String: Any]?,
        onComplete: @escaping @MainActor (AppState, TroveLibraryHandle, Bool, [String: Any]?, [String: Any]?) -> Void
    ) -> Bool {
        guard let lib = libHandle, guardWritableForLibraryMutation() else { return false }
        if showBusySpinner {
            isLoadingLibrary = true
        }
        enqueueOnWriteQueue(
            lib: lib,
            operation: { lib, jdir in
                let res = operation(lib, jdir)
                return (res, FFIJSON.didCommit(res))
            },
            completion: { [weak self] res, _, sum in
                DispatchQueue.main.async {
                    guard let self, self.libHandle === lib else { return }
                    if showBusySpinner {
                        self.isLoadingLibrary = false
                    }
                    let ok = FFIJSON.isSuccess(res)
                    onComplete(self, lib, ok, res, ok ? sum : nil)
                    if !ok && self.libHandle === lib {
                        self.handleWriteFailure(res, lib: lib)
                    }
                }
            }
        )
        return true
    }

    func handleWriteFailure(_ response: [String: Any]?, lib: TroveLibraryHandle) {
        if FFIJSON.committedRefreshFailed(response) {
            // Re-read only. A committed edit must never trigger another mutation or an In-Place rescan.
            reloadLibraryProjection(lib)
        } else {
            refreshWritableStatus(silent: true)
        }
    }

    @discardableResult
    func updateSelectedItems(
        spec: [String: Any],
        successToast: String? = nil,
        viewActionTitle: String? = nil,
        onView: (@MainActor () -> Void)? = nil
    ) -> Bool {
        let ids = selectedItemIds()
        let resolvedToast: String = {
            if let successToast { return successToast }
            if spec.count == 1, let star = spec["star"] as? Int {
                if ids.count == 1, let index = primarySelectedIndex, !isItemHiddenInLockedVault(itemIdx: index),
                   let name = libHandle?.itemBrief(itemIdx: index)?.name {
                    return star > 0
                        ? TroveL10n.f("toast.star.rated_one", fallback: "「%@」已评为 %d 星", name, star)
                        : TroveL10n.f("toast.star.cleared_one", fallback: "已清除「%@」的评分", name)
                }
                if star <= 0 {
                    return TroveL10n.f("toast.star.cleared_fmt", fallback: "已清除 %lld 项评分", ids.count)
                }
                return TroveL10n.f("toast.star.rated_fmt", fallback: "已为 %lld 项评为 %d 星", ids.count, star)
            }
            return TroveL10n.f("libio.s2.toast.updated_items", fallback: "已更新 %lld 项", ids.count)
        }()

        guard updateItems(
            ids: ids, spec: spec, successToast: resolvedToast, viewActionTitle: viewActionTitle, onView: onView
        ) else { return false }

        // Only show an optimistic edit once the queue has accepted it. Completion reloads the inspector.
        if ids.count == 1, var detail = inspector.selectedDetail, detail["id"] as? String == ids[0] {
            for key in ["star", "annotation", "url"] where spec[key] != nil {
                detail[key] = spec[key]
            }
            inspector.selectedDetail = detail
        }
        return true
    }

    func canonicalTags(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        return tags.map { extendedMeta.canonicalTag($0) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    @discardableResult
    func updateItems(
        ids: [String],
        spec: [String: Any],
        triage: TriageFlag? = nil,
        successToast: String? = nil,
        viewActionTitle: String? = nil,
        onView: (@MainActor () -> Void)? = nil
    ) -> Bool {
        var normalized = spec
        if let tags = spec["addTags"] as? [String] {
            normalized["addTags"] = canonicalTags(tags)
        }
        return submitItemUpdate(
            ids: ids, spec: normalized, triage: triage, successToast: successToast, viewActionTitle: viewActionTitle, onView: onView
        )
    }

    @discardableResult
    private func submitItemUpdate(
        ids: [String],
        spec: [String: Any],
        triage: TriageFlag? = nil,
        successToast: String?,
        viewActionTitle: String? = nil,
        onView: (@MainActor () -> Void)? = nil,
        onSuccess: (@MainActor (AppState, [String]) -> Void)? = nil,
        unchangedToast: ((Int) -> String)? = nil,
        completion: (@MainActor ([String]) -> Void)? = nil
    ) -> Bool {
        guard !ids.isEmpty else { return false }
        let pathSnap = libraryPath
        let payload = itemUpdatePayload(spec, triage: triage)
        return performSerializedWrite(
            operation: { handle, jdir in
                handle.updateItems(ids: ids, spec: payload, journalDir: jdir)
            },
            onComplete: { st, handle, ok, res, sum in
                guard ok else {
                    completion?([])
                    st.loadPrimaryInspector()
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.write_denied", fallback: "写入被拒绝"))
                    return
                }
                if let sum {
                    st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                } else {
                    st.refreshSummary()
                }
                let update = st.reflectItemUpdate(res, submitted: ids, triage: triage)
                if !update.completed.isEmpty {
                    onSuccess?(st, update.completed)
                }
                completion?(update.completed)
                st.pendingScrollAnchor = st.captureActiveScrollAnchor()
                st.runQueryAndLayout()
                st.loadPrimaryInspector()
                if let successToast {
                    let partial = update.completed.count != ids.count
                    let message: String
                    if partial {
                        message = TroveL10n.f("toast.items.partial_result", fallback: "已完成 %lld 项，另有 %lld 项未能确认，请核对后重试。", update.completed.count, ids.count - update.completed.count)
                    } else if let unchangedToast, update.changedCount < ids.count {
                        message = unchangedToast(ids.count - update.changedCount)
                    } else {
                        message = successToast
                    }
                    st.showToast(
                        message,
                        severity: partial ? .warning : .info,
                        undoable: update.changedCount > 0 && st.canUndo,
                        viewActionTitle: viewActionTitle,
                        onView: onView
                    )
                }
            }
        )
    }

    func itemUpdatePayload(_ spec: [String: Any], triage: TriageFlag?) -> [String: Any] {
        var payload = spec
        if libraryKind != .eagleLegacy, let triage {
            payload["triage"] = triage.rawValue
        }
        return payload
    }

    @discardableResult
    func reflectItemUpdate(
        _ result: [String: Any]?, submitted: [String], triage: TriageFlag?
    ) -> (changedCount: Int, completed: [String]) {
        let data = result?["data"] as? [String: Any]
        let changed = data?["ids"] as? [String] ?? []
        if let triage, !changed.isEmpty {
            extendedMeta.reflectCommittedTriage(triage, for: changed)
            recomputeInboxCount()
        }
        // Existing members are successfully filed too, but only modified rows are undoable.
        let completed = data?["skipped"] as? Int == 0 ? submitted : changed
        return (changed.count, completed)
    }

    @discardableResult
    func appendTags(_ tags: [String], toItemIds ids: [String], completion: (@MainActor ([String]) -> Void)? = nil) -> Bool {
        let canon = canonicalTags(tags)
        guard !canon.isEmpty else { return false }
        return submitItemUpdate(
            ids: ids,
            spec: ["addTags": canon],
            successToast: TroveL10n.f("libio.s2.toast.tags_added", fallback: "已添加标签 #%@", canon.joined(separator: ", #")),
            onSuccess: { st, _ in
                for tag in canon { st.recordQuickJumpRecent(id: "sel.t.\(tag)") }
                st.lastRepeatableQuickAction = .addTags(canon)
            },
            completion: completion
        )
    }

    @discardableResult
    func removeTags(_ tags: [String], fromItemIds ids: [String]) -> Bool {
        let cleaned = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return false }
        return submitItemUpdate(
            ids: ids,
            spec: ["removeTags": cleaned],
            successToast: TroveL10n.f("quickjump.v095.toast.tags_removed", fallback: "已移除标签 #%@", cleaned.joined(separator: ", #")),
            onSuccess: { st, _ in
                for tag in cleaned { st.recordQuickJumpRecent(id: "sel.t.\(tag)") }
                st.lastRepeatableQuickAction = .removeTags(cleaned)
            }
        )
    }

    @discardableResult
    func addSelectedToFolder(folderId: String) -> Bool {
        addItems(ids: selectedItemIds(), toFolder: folderId)
    }

    func removeSelectedFromFolder(folderId: String) {
        let count = selectedItemIndices.count
        let folderName = summary.folderById[folderId]?.name ?? TroveL10n.t("scope.folder_fallback", fallback: "文件夹")
        updateSelectedItems(
            spec: ["removeFolders": [folderId]],
            successToast: TroveL10n.f("toast.folder.removed_items_fmt", fallback: "已从「%@」移出 %lld 项", folderName, count)
        )
    }

    enum FilingMode { case add, moveSelection, moveFromShelf }

    @discardableResult
    func addItems(ids: [String], toFolder folderId: String, mode: FilingMode = .add,
                  addingTags: [String] = [], onFiled: (@MainActor ([String]) -> Void)? = nil) -> Bool {
        guard !ids.isEmpty, let lib = libHandle else { return false }
        if libraryKind == .inPlaceFolder, summary.folderById[folderId]?.isPhysicalFS == true {
            showToast(
                TroveL10n.t("libio.s2.toast.inplace_physical_readonly_move", fallback: "原位模式下磁盘物理目录为只读镜像，请归档至虚拟合集或在 Finder 中移动文件"),
                severity: .warning
            )
            return false
        }
        var removals = Set(extendedMeta.siblingFolderIdsToRemove(whenAdding: folderId))
        if mode == .moveSelection, let current = activeWritableScopeFolderId {
            if current != folderId { removals.insert(current) }
        } else if mode != .add {
            let indices = itemIndexMap(for: lib)
            var previous = Set<String>()
            for id in ids {
                guard let idx = indices[id] else { continue }
                for fid in lib.itemBrief(itemIdx: idx)?.folders ?? [] where fid != folderId {
                    if libraryKind == .inPlaceFolder, summary.folderById[fid]?.isPhysicalFS == true { continue }
                    previous.insert(fid)
                }
            }
            if previous.count > 1 {
                let hidden = privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
                let names = flatFolders.lazy.filter { previous.contains($0.id) && !hidden.contains($0.id) }
                    .prefix(6).map(\.name)
                let destination = summary.folderById[folderId]?.name ?? ""
                let alert = NSAlert()
                alert.messageText = TroveL10n.f("filing.replace.title", fallback: "将 %lld 项移到「%@」？", ids.count, destination)
                alert.informativeText = TroveL10n.f("filing.replace.detail", fallback: "将从 %lld 个文件夹移出所选素材。按 ⌘↩ 确认移动，按 Esc 取消。若想保留原归属，请取消后用普通回车添加。", previous.count)
                    + "\n\n" + names.joined(separator: "\n") + (names.count < previous.count ? "\n…" : "")
                let cancel = alert.addButton(withTitle: TroveL10n.t("common.cancel", fallback: "取消"))
                let move = alert.addButton(withTitle: TroveL10n.t("filing.replace.move", fallback: "移出并归档"))
                alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
                cancel.keyEquivalent = "\u{1b}"
                move.keyEquivalent = "\r"
                move.keyEquivalentModifierMask = .command
                guard alert.runModal() == .alertSecondButtonReturn, libHandle === lib else { return false }
            }
            removals.formUnion(previous)
        }

        let blueprint = extendedMeta.blueprint(for: folderId)
        var spec: [String: Any] = ["addFolders": [folderId]]
        if !removals.isEmpty { spec["removeFolders"] = Array(removals) }
        let filingTags = canonicalTags((blueprint?.autoTags ?? []) + addingTags)
        if !filingTags.isEmpty { spec["addTags"] = filingTags }
        if let star = blueprint?.autoStar { spec["star"] = star }

        let folderName = summary.folderById[folderId]?.name ?? TroveL10n.t("scope.folder_fallback", fallback: "文件夹")
        let toast: String
        switch mode {
        case .add:
            toast = removals.isEmpty
                ? TroveL10n.f("toast.folder.filed_named_fmt", fallback: "已归档 %lld 项到「%@」", ids.count, folderName)
                : TroveL10n.f("libio.s2.toast.filed_items_exclusive", fallback: "已归档 %lld 项（已触发互斥组切换）", ids.count)
        case .moveSelection:
            toast = TroveL10n.f("quickjump.v095.toast.moved_to_folder", fallback: "已移动 %lld 项到「%@」", ids.count, folderName)
        case .moveFromShelf:
            toast = TroveL10n.f("toast.shelf.moved_out_fmt", fallback: "已移动 %lld 项到「%@」并从暂存架移出", ids.count, folderName)
        }
        let alreadyInTarget: Bool = {
            if case .folder(let cur) = scope { return cur == folderId }
            return false
        }()
        return submitItemUpdate(
            ids: ids,
            spec: spec,
            triage: blueprint?.autoTriage,
            successToast: toast,
            viewActionTitle: alreadyInTarget ? nil : TroveL10n.t("toast.action.open_folder", fallback: "打开文件夹"),
            onView: alreadyInTarget ? nil : { @MainActor [weak self] in
                self?.setScope(.folder(folderId))
            },
            onSuccess: { st, completed in
                if mode == .moveFromShelf {
                    let moved = Set(completed)
                    st.shelfItemIds.removeAll { moved.contains($0) }
                    st.persistShelfItemIds()
                    return
                }
                st.recordQuickJumpRecent(id: "sel.f.\(folderId)")
                st.lastRepeatableQuickAction = mode == .add
                    ? .addToFolder(folderId: folderId, folderName: folderName)
                    : .moveToFolder(folderId: folderId, folderName: folderName)
            },
            unchangedToast: { unchanged in
                let changed = ids.count - unchanged
                if mode == .moveFromShelf {
                    return TroveL10n.f("toast.shelf.filed_existing", fallback: "「%@」中更新 %lld 项，%lld 项无需更改。已从暂存架移出这批素材。", folderName, changed, unchanged)
                }
                return changed == 0
                    ? TroveL10n.f("toast.folder.already_filed", fallback: "%lld 项已在「%@」中，无需更改。", unchanged, folderName)
                    : TroveL10n.f("toast.folder.filed_existing", fallback: "归档到「%@」时更新了 %lld 项，另有 %lld 项无需更改。", folderName, changed, unchanged)
            },
            completion: onFiled
        )
    }

    func moveSelectedToTrash(onConfirmed: (@MainActor () -> Void)? = nil) {
        guard let lib = libHandle, !selectedItemIndices.isEmpty else { return }

        if libraryKind == .inPlaceFolder {
            let ordered = orderedSelectedIndices()
            let targets: [InPlaceDeleteItem] = ordered.compactMap { idx in
                guard let iid = lib.itemId(itemIdx: idx), !iid.isEmpty else { return nil }
                let name = lib.itemBrief(itemIdx: idx)?.name ?? iid
                let diskPath = lib.originalPath(itemIdx: idx)
                return InPlaceDeleteItem(id: iid, itemIdx: idx, name: name, diskPath: diskPath)
            }
            guard !targets.isEmpty else { return }
            if skipInPlaceHideConfirm {
                performInPlaceHide(items: targets, onConfirmed: onConfirmed)
                return
            }
            guard guardWritableForLibraryMutation() else { return }
            inPlaceDeleteErrorMessage = nil
            pendingInPlaceDeleteOnConfirmed = onConfirmed
            pendingInPlaceDeleteItems = targets
            return
        }

        let movedCount = selectedItemIndices.count
        let removalSelPos = primarySelectedIndex.flatMap { queryHandle?.pos(for: $0) }
            ?? selectedItemIndices.compactMap { queryHandle?.pos(for: $0) }.min()
        let removalLbPos: Int? = {
            guard let lb = lightboxItemIdx, selectedItemIndices.contains(lb) else { return nil }
            return queryHandle?.pos(for: lb)
        }()
        guard updateSelectedItems(
            spec: ["isDeleted": true],
            successToast: TroveL10n.f("toast.trash.moved_fmt", fallback: "已将 %lld 项移入废纸篓", movedCount),
            viewActionTitle: TroveL10n.t("toast.action.view_trash", fallback: "查看废纸篓"),
            onView: { @MainActor [weak self] in
                self?.setScope(.trash)
            }
        ) else { return }
        pendingPostRemovalSelectionPos = removalSelPos
        pendingPostRemovalLightboxPos = removalLbPos
        clearSelection()
        onConfirmed?()
    }

    /// Always opens `InPlaceDeleteConfirmSheet` so users can explicitly inspect disk paths
    /// and confirm moving In-Place files to macOS System Trash, even when `skipInPlaceHideConfirm` is enabled.
    func promptMoveSelectedToSystemTrash(onConfirmed: (@MainActor () -> Void)? = nil) {
        guard let lib = libHandle, !selectedItemIndices.isEmpty else { return }
        guard libraryKind == .inPlaceFolder else {
            moveSelectedToTrash(onConfirmed: onConfirmed)
            return
        }
        if isApplePhotosLibrary {
            showToast(
                TroveL10n.t("apple_photos.delete.readonly_guard", fallback: "Apple 照片原位索引严格只读，绝不改动或删除系统「照片」原库"),
                severity: .warning
            )
            return
        }
        guard guardWritableForLibraryMutation() else { return }
        let ordered = orderedSelectedIndices()
        let targets: [InPlaceDeleteItem] = ordered.compactMap { idx in
            guard let iid = lib.itemId(itemIdx: idx), !iid.isEmpty else { return nil }
            let name = lib.itemBrief(itemIdx: idx)?.name ?? iid
            let diskPath = lib.originalPath(itemIdx: idx)
            return InPlaceDeleteItem(id: iid, itemIdx: idx, name: name, diskPath: diskPath)
        }
        guard !targets.isEmpty else { return }
        inPlaceDeleteErrorMessage = nil
        pendingInPlaceDeleteOnConfirmed = onConfirmed
        pendingInPlaceDeleteItems = targets
    }

    func restoreSelectedFromTrash() {
        guard let lib = libHandle, !selectedItemIndices.isEmpty else { return }
        let restoreSelPos = primarySelectedIndex.flatMap { queryHandle?.pos(for: $0) }
            ?? selectedItemIndices.compactMap { queryHandle?.pos(for: $0) }.min()
        let restoreLbPos: Int? = {
            guard let lb = lightboxItemIdx, selectedItemIndices.contains(lb) else { return nil }
            return queryHandle?.pos(for: lb)
        }()
        if libraryKind == .inPlaceFolder {
            let ids = selectedItemIndices.compactMap { lib.itemId(itemIdx: $0) }
            guard !ids.isEmpty else { return }
            let pathSnap = libraryPath
            guard performSerializedWrite(
                operation: { handle, jdir in
                    handle.runAction(
                        name: "trash.restore",
                        params: ["ids": ids],
                        dryRun: false,
                        journalDir: jdir
                    )
                },
                onComplete: { st, handle, ok, res, sum in
                    if ok {
                        if let sum {
                            st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                        } else {
                            st.refreshSummary()
                        }
                        st.pendingScrollAnchor = st.captureActiveScrollAnchor()
                        st.runQueryAndLayout()
                        st.loadPrimaryInspector()
                        st.showToast(
                            TroveL10n.f("libio.s2.toast.restored_hidden", fallback: "已还原 %lld 项隐藏素材", ids.count),
                            severity: .info,
                            undoable: st.canUndo
                        )
                    } else {
                        st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.restore_failed", fallback: "还原失败"))
                    }
                }
            ) else { return }
        } else {
            guard updateSelectedItems(
                spec: ["isDeleted": false],
                successToast: TroveL10n.f("toast.trash.restored_fmt", fallback: "已从废纸篓还原 %lld 项", selectedItemIndices.count)
            ) else { return }
        }
        pendingPostRemovalSelectionPos = restoreSelPos
        pendingPostRemovalLightboxPos = restoreLbPos
        clearSelection()
    }

    func promptRenamePrimaryItem() {
        guard guardWritableForLibraryMutation() else { return }
        guard let idx = primarySelectedIndex,
              let detail = inspector.selectedDetail ?? libHandle?.itemDetailDict(itemIdx: idx)
        else { return }
        renameTargetItemIdx = idx
        renameItemDraft = (detail["name"] as? String) ?? ""
        renameItemAlsoRenameDiskFile = false
    }

    func commitRenameItem(newName: String, renameDiskFile: Bool = false) {
        guard let idx = renameTargetItemIdx else { return }
        renameTargetItemIdx = nil
        renameItemAlsoRenameDiskFile = false
        renameItem(itemIdx: idx, newName: newName, renameDiskFile: renameDiskFile)
    }

    func renameItem(itemIdx: UInt32, newName: String, renameDiskFile: Bool = false) {
        guard let lib = libHandle,
              let iid = lib.itemId(itemIdx: itemIdx) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let isInPlace = (libraryKind == .inPlaceFolder)
        let effectiveRenameDisk = isInPlace ? renameDiskFile : false
        var params: [String: Any] = ["iid": iid, "new_name": trimmed]
        if isInPlace {
            params["rename_disk"] = effectiveRenameDisk
        }
        let paramsCopy = params
        let pathSnap = libraryPath
        performSerializedWrite(
            operation: { handle, jdir in
                handle.runAction(
                    name: "rename.item",
                    params: paramsCopy,
                    dryRun: false,
                    journalDir: jdir
                )
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    st.mediaPipeline?.invalidateItem(itemId: iid)
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.pendingScrollAnchor = st.captureActiveScrollAnchor()
                    st.runQueryAndLayout()
                    st.loadPrimaryInspector()
                    if isInPlace {
                        st.showToast(
                            effectiveRenameDisk
                                ? TroveL10n.f("libio.s2.toast.renamed_item_and_disk", fallback: "已重命名条目及磁盘文件为「%@」", trimmed)
                                : TroveL10n.f("libio.s2.toast.renamed_alias_only", fallback: "已重命名显示标题为「%@」（原磁盘文件名未变动）", trimmed)
                        )
                    } else {
                        st.showToast(TroveL10n.f("libio.s2.toast.renamed_item", fallback: "已重命名为「%@」", trimmed))
                    }
                } else {
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.rename_failed", fallback: "重命名失败"))
                }
            }
        )
    }

    func commitCreateFolder() {
        let name = newFolderNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let parent = newFolderParentId
        showNewFolderSheet = false
        newFolderNameDraft = ""
        newFolderParentId = nil
        createFolder(name: name, parentID: parent, filing: [])
    }

    func createFolder(name: String, parentID: String?, filing ids: [String]) {
        var params: [String: Any] = ["name": name]
        if let parentID, !parentID.isEmpty { params["parent_id"] = parentID }
        let pathSnap = libraryPath
        let paramsCopy = params
        performSerializedWrite(
            operation: { handle, jdir in
                handle.runAction(name: "folder.create", params: paramsCopy, dryRun: false, journalDir: jdir)
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    let data = res?["data"] as? [String: Any]
                    let createdId = (data?["result"] as? [String: Any])?["id"] as? String
                    if !ids.isEmpty {
                        guard let createdId, !createdId.isEmpty else {
                            st.showToast(TroveL10n.t("quickjump.create_missing_id", fallback: "已建夹，未取得新文件夹 ID，素材尚未归档。"), severity: .warning)
                            return
                        }
                        st.addItems(ids: ids, toFolder: createdId)
                        return
                    }
                    st.showToast(
                        TroveL10n.f("libio.s2.toast.folder_created", fallback: "已新建文件夹「%@」", name),
                        severity: .info,
                        undoable: st.canUndo,
                        viewActionTitle: createdId != nil ? TroveL10n.t("toast.action.open_folder", fallback: "打开文件夹") : nil,
                        onView: createdId.map { fid in
                            { @MainActor [weak st] in
                                st?.setScope(.folder(fid))
                            }
                        }
                    )
                } else {
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.folder_create_failed", fallback: "新建文件夹失败"))
                }
            }
        )
    }

    func commitRenameFolder() {
        guard let fid = renameFolderId else { return }
        if libraryKind == .inPlaceFolder,
           flatFolders.first(where: { $0.id == fid })?.isPhysicalFS == true
        {
            renameFolderId = nil
            showToast(TroveL10n.t("libio.s2.toast.inplace_physical_readonly_rename", fallback: "原位模式下磁盘物理目录为只读镜像，请在 Finder 中重命名"))
            return
        }
        let name = renameFolderDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        renameFolderId = nil
        let pathSnap = libraryPath
        performSerializedWrite(
            operation: { handle, jdir in
                handle.runAction(name: "folder.rename", params: ["fid": fid, "name": name], dryRun: false, journalDir: jdir)
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.showToast(TroveL10n.f("libio.s2.toast.folder_renamed", fallback: "文件夹已重命名为「%@」", name))
                } else {
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.rename_failed", fallback: "重命名失败"))
                }
            }
        )
    }

    func deleteFolder(id: String) {
        if libraryKind == .inPlaceFolder,
           flatFolders.first(where: { $0.id == id })?.isPhysicalFS == true
        {
            showToast(TroveL10n.t("libio.s2.toast.inplace_physical_readonly_delete", fallback: "原位模式下禁止从 Trove 删除磁盘物理目录，请在 Finder 中操作"))
            return
        }
        var deletedSubtreeIds: Set<String> = [id]
        func collectSubtree(_ nodes: [FolderTreeNode], insideTarget: Bool) {
            for node in nodes {
                let inSubtree = insideTarget || node.id == id
                if inSubtree {
                    deletedSubtreeIds.insert(node.id)
                }
                if !node.children.isEmpty {
                    collectSubtree(node.children, insideTarget: inSubtree)
                }
            }
        }
        collectSubtree(folderTree, insideTarget: false)
        let deletedIdsSnap = deletedSubtreeIds

        let pathSnap = libraryPath
        performSerializedWrite(
            operation: { handle, jdir in
                handle.runAction(name: "folder.delete", params: ["fid": id, "recursive": true], dryRun: false, journalDir: jdir)
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    if case .folder(let cur) = st.scope, deletedIdsSnap.contains(cur) {
                        st.setScope(.all)
                    }
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.runQueryAndLayout()
                    st.showToast(
                        TroveL10n.t("toast.folder.deleted", fallback: "已删除文件夹"),
                        severity: .info,
                        undoable: st.canUndo
                    )
                } else {
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.folder_delete_failed", fallback: "删除文件夹失败"))
                }
            }
        )
    }

    func importFilesPanel() {
        guard libHandle != nil else { return }
        guard guardWritableForLibraryMutation() else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = false
        panel.message = TroveL10n.t("libio.s2.panel.import_msg", fallback: "选择要导入当前资源库的文件或文件夹")
        panel.prompt = TroveL10n.t("libio.s2.panel.import_prompt", fallback: "导入")

        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 34))
        let preserveCheckbox = NSButton(
            checkboxWithTitle: TroveL10n.t("libio.s2.panel.preserve_hierarchy", fallback: "保留文件夹层级结构"),
            target: nil,
            action: nil
        )
        preserveCheckbox.state = .on
        preserveCheckbox.translatesAutoresizingMaskIntoConstraints = false
        accessory.addSubview(preserveCheckbox)
        NSLayoutConstraint.activate([
            preserveCheckbox.leadingAnchor.constraint(equalTo: accessory.leadingAnchor, constant: 12),
            preserveCheckbox.centerYAnchor.constraint(equalTo: accessory.centerYAnchor),
            preserveCheckbox.trailingAnchor.constraint(lessThanOrEqualTo: accessory.trailingAnchor, constant: -12),
        ])
        panel.accessoryView = accessory

        if panel.runModal() == .OK, !panel.urls.isEmpty {
            let preserveHierarchy = (preserveCheckbox.state == .on)
            importExternalURLs(panel.urls, targetFolderId: nil, preserveFolderStructure: preserveHierarchy)
        }
    }

    func importExternalURLs(
        _ urls: [URL],
        targetFolderId: String? = nil,
        preserveFolderStructure: Bool = true
    ) {
        guard libHandle != nil else { return }
        guard guardWritableForLibraryMutation() else { return }
        guard !urls.isEmpty else { return }
        if isDemoLibrary {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = TroveL10n.t("demo.import_guard.title", fallback: "当前处于临时演示库")
            alert.informativeText = TroveL10n.t(
                "demo.import_guard.message",
                fallback: "演示库位于系统临时目录，适合安全体验。建议新建你的专属资源库再导入真实素材，避免系统清理临时文件时丢失。"
            )
            alert.addButton(withTitle: TroveL10n.t("demo.import_guard.create_lib", fallback: "新建我的资源库并导入…"))
            alert.addButton(withTitle: TroveL10n.t("demo.import_guard.continue_demo", fallback: "仍导入演示库"))
            alert.addButton(withTitle: TroveL10n.t("common.cancel", fallback: "取消"))
            let resp = alert.runModal()
            if resp == .alertFirstButtonReturn {
                openSetupWizardWithImportURLs(urls)
                return
            }
            if resp != .alertSecondButtonReturn {
                return
            }
        }
        if libraryKind == .inPlaceFolder {
            Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await self.importExternalURLsIntoInPlace(
                    urls,
                    targetFolderId: targetFolderId,
                    preserveFolderStructure: preserveFolderStructure,
                    reason: TroveL10n.t("libio.s2.reason.import_assets", fallback: "导入素材"),
                    showToastOnComplete: true
                )
            }
            return
        }
        importController.startImport(
            urls,
            appState: self,
            targetFolderId: targetFolderId,
            preserveFolderStructure: preserveFolderStructure
        )
    }

    /// Refreshes library summary, query, and layout after a streaming or clipboard import
    /// while preserving scroll position and existing selection when possible.
    func applyPostImportRefresh(lib: TroveLibraryHandle, importedIds: [String]) async {
        guard libHandle === lib else { return }
        let pathSnap = libraryPath
        let savedSelectedIds = selectedItemIds()
        let savedPrimaryId = primarySelectedIndex.flatMap { lib.itemId(itemIdx: $0) }
        let savedAnchor = captureActiveScrollAnchor()

        let sum = await Task.detached(priority: .userInitiated) {
            lib.summaryDict()
        }.value

        guard libHandle === lib else { return }
        mediaPipeline?.rebindItemIndices(lib: lib)
        if let sum {
            applySummaryDict(sum, fallbackPath: pathSnap, itemCount: lib.itemCount)
        } else {
            refreshSummary()
        }
        pendingScrollAnchor = savedAnchor
        runQueryAndLayout()

        if !savedSelectedIds.isEmpty {
            var restored = Set<UInt32>()
            restored.reserveCapacity(savedSelectedIds.count)
            for iid in savedSelectedIds {
                if let idx = itemIndex(forItemId: iid) {
                    restored.insert(idx)
                }
            }
            let restoredPrimary = savedPrimaryId.flatMap { itemIndex(forItemId: $0) }
            if !restored.isEmpty {
                setSelection(restored, primary: restoredPrimary)
                listView?.syncState()
            }
        }

        if !importedIds.isEmpty {
            scheduleL0BakeForItems(lib: lib, itemIds: importedIds)
            if !isSafeModeActive {
                TroveBackgroundScheduler.shared.enqueuePostIngestWork(
                    appState: self,
                    itemIds: importedIds,
                    queue: backgroundAIQueue,
                    reason: "import"
                )
            }
        }
    }

    /// 250ms-coalesced incremental refresh invoked by `IngestManager` when browser extension
    /// or Watch Folder adds assets in the background, without interrupting active user selection.
    func applyIncrementalIngestRefresh(
        lib: TroveLibraryHandle,
        importedCount: Int,
        source: String,
        importedIds: [String] = []
    ) async {
        guard libHandle === lib else { return }
        let pathSnap = libraryPath
        let savedSelectedIds = selectedItemIds()
        let savedPrimaryId = primarySelectedIndex.flatMap { lib.itemId(itemIdx: $0) }
        let savedAnchor = captureActiveScrollAnchor()

        let sum = await Task.detached(priority: .userInitiated) {
            lib.summaryDict()
        }.value

        guard libHandle === lib else { return }
        mediaPipeline?.rebindItemIndices(lib: lib)
        if let sum {
            applySummaryDict(sum, fallbackPath: pathSnap, itemCount: lib.itemCount)
        } else {
            refreshSummary()
        }
        pendingScrollAnchor = savedAnchor
        runQueryAndLayout()

        if !savedSelectedIds.isEmpty {
            var restored = Set<UInt32>()
            restored.reserveCapacity(savedSelectedIds.count)
            for iid in savedSelectedIds {
                if let idx = itemIndex(forItemId: iid) {
                    restored.insert(idx)
                }
            }
            let restoredPrimary = savedPrimaryId.flatMap { itemIndex(forItemId: $0) }
            if restored != selectedItemIndices || restoredPrimary != primarySelectedIndex {
                setSelection(restored, primary: restoredPrimary)
                listView?.syncState()
            }
        }

        if importedCount > 0 || !importedIds.isEmpty {
            let watched = source.lowercased().contains("watch")
            let combinedIds = workbench.recordCapture(importedIds, watched: watched)
            if !combinedIds.isEmpty {
                scheduleL0BakeForItems(lib: lib, itemIds: combinedIds)
                if !isSafeModeActive {
                    let trigger: AutoRuleTriggerKind = watched ? .watch : .ingest
                    applyEnabledAutoRules(trigger: trigger, itemIds: combinedIds)
                }
            }
            if !isSafeModeActive {
                TroveBackgroundScheduler.shared.enqueuePostIngestWork(
                    appState: self,
                    itemIds: combinedIds,
                    queue: backgroundAIQueue,
                    reason: source
                )
            }
        }
    }

    func scheduleL0BakeForItems(lib: TroveLibraryHandle, itemIds: [String]) {
        guard let store = mediaPipeline?.l0Store, !itemIds.isEmpty else { return }
        let pipeline = mediaPipeline
        let libPathSnap = libraryPath
        let isManaged = (libraryKind == .troveManaged)
        Task.detached(priority: .utility) {
            let revision = lib.rev
            let targets: [(String, UInt32)]
            if let mapping = pipeline?.itemMapping(for: lib, revision: revision) {
                targets = itemIds.compactMap { id in mapping.indices[id].map { (id, $0) } }
            } else {
                let wanted = Set(itemIds)
                targets = lib.allItemIds().enumerated().compactMap { index, id in
                    wanted.contains(id) ? (id, UInt32(index)) : nil
                }
            }
            var candidates: [L0AstcAtlasStore.BakeCandidate] = []
            candidates.reserveCapacity(targets.count)
            for (iid, idx) in targets {
                let rawTp = lib.thumbPath(itemIdx: idx) ?? ""
                let rawOp = lib.originalPath(itemIdx: idx) ?? ""
                var safeTp = (!rawTp.isEmpty && !ICloudPlatformService.isDataless(path: rawTp)) ? rawTp : ""
                let safeOp = (!rawOp.isEmpty && !ICloudPlatformService.isDataless(path: rawOp)) ? rawOp : ""
                if safeTp.isEmpty && safeOp.isEmpty && isManaged {
                    if let previewPath = ICloudPlatformService.existingLightweightPreviewPath(libraryPath: libPathSnap, itemId: iid) {
                        safeTp = previewPath
                    }
                }
                guard !safeTp.isEmpty || !safeOp.isEmpty else { continue }
                let mtime = lib.itemMediaInfo(itemIdx: idx)?.mtimeNs ?? 1
                candidates.append(L0AstcAtlasStore.BakeCandidate(
                    itemId: iid,
                    thumbPath: safeTp,
                    origPath: safeOp,
                    mtimeNs: mtime,
                    priority: 0.05
                ))
            }
            if !candidates.isEmpty && lib.rev == revision {
                store.scheduleStreamingBake(candidates: candidates)
            }
        }
    }

    private static func extractHistoryActionLabel(from res: [String: Any]?) -> String? {
        guard let res else { return nil }
        if let data = res["data"] as? [String: Any],
           let lbl = data["label"] as? String, !lbl.isEmpty
        {
            return lbl
        }
        if let lbl = res["label"] as? String, !lbl.isEmpty {
            return lbl
        }
        return nil
    }

    private static func didPerformHistoryStep(_ res: [String: Any]?) -> Bool {
        guard let res else { return false }
        if let data = res["data"] as? [String: Any],
           let performed = data["performed"] as? Bool
        {
            return performed
        }
        if let performed = res["performed"] as? Bool {
            return performed
        }
        return (res["status"] as? String) == "success"
    }

    func refreshHistoryState() {
        guard let lib = libHandle else {
            canUndo = false
            canRedo = false
            undoLabel = ""
            redoLabel = ""
            return
        }
        Task.detached(priority: .userInitiated) {
            let state = lib.historyState()
            await MainActor.run { [weak self] in
                guard let self, self.libHandle === lib, let state else { return }
                self.canUndo = state.canUndo
                self.canRedo = state.canRedo
                self.undoLabel = state.undoLabel
                self.redoLabel = state.redoLabel
            }
        }
    }

    func undoLast() {
        if reviewingTask { _ = stepTaskHistory(false); return }
        let fallbackLabel = undoLabel
        let pathSnap = libraryPath
        performSerializedWrite(
            operation: { handle, jdir in
                handle.undo(journalDir: jdir)
            },
            onComplete: { st, handle, ok, res, sum in
                if ok && Self.didPerformHistoryStep(res) {
                    if st.libraryKind != .eagleLegacy {
                        st.extendedMeta.reloadFromSQLite()
                    }
                    st.mediaPipeline?.rebindItemIndices(lib: handle)
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.pendingScrollAnchor = st.captureActiveScrollAnchor()
                    st.runQueryAndLayout()
                    st.loadPrimaryInspector()
                    let lbl = Self.extractHistoryActionLabel(from: res) ?? fallbackLabel
                    st.showToast(
                        lbl.isEmpty
                            ? TroveL10n.t("libio.s2.toast.undone_last", fallback: "已撤销上一次修改")
                            : TroveL10n.f("libio.s2.toast.undone_label", fallback: "已撤销：%@", lbl)
                    )
                } else {
                    st.refreshHistoryState()
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.nothing_to_undo", fallback: "暂无可撤销操作"))
                }
            }
        )
    }

    func redoLast() {
        if reviewingTask { _ = stepTaskHistory(true); return }
        if libraryKind == .eagleLegacy {
            showToast(TroveL10n.t("libio.s2.toast.redo_eagle_unsupported", fallback: "Eagle 兼容库暂不支持重做（迁移为 .trovelib 后可用）"))
            return
        }
        let fallbackLabel = redoLabel
        let pathSnap = libraryPath
        performSerializedWrite(
            operation: { handle, _ in
                handle.redo()
            },
            onComplete: { st, handle, ok, res, sum in
                if ok && Self.didPerformHistoryStep(res) {
                    if st.libraryKind != .eagleLegacy {
                        st.extendedMeta.reloadFromSQLite()
                    }
                    st.mediaPipeline?.rebindItemIndices(lib: handle)
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.pendingScrollAnchor = st.captureActiveScrollAnchor()
                    st.runQueryAndLayout()
                    st.loadPrimaryInspector()
                    let lbl = Self.extractHistoryActionLabel(from: res) ?? fallbackLabel
                    st.showToast(
                        lbl.isEmpty
                            ? TroveL10n.t("libio.s2.toast.redone_last", fallback: "已重做上一次操作")
                            : TroveL10n.f("libio.s2.toast.redone_label", fallback: "已重做：%@", lbl)
                    )
                } else {
                    st.refreshHistoryState()
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.nothing_to_redo", fallback: "暂无可重做操作"))
                }
            }
        )
    }

    @discardableResult
    func saveCurrentFilterAsSmartFolder(name: String) async -> Bool {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return false }
        let groups = currentSmartFolderConditions().groups
        guard !groups.isEmpty else {
            showToast(TroveL10n.t("filterbar.save_smart.need_condition", fallback: "请先开启至少一个结构化筛选条件"))
            return false
        }
        guard let outcome = await runSerializedWriteAsync(refreshQuery: false, operation: { handle, journal in
            handle.createSmartFolder(name: cleanName, conditions: groups, journalDir: journal)
        }) else { return false }
        guard outcome.ok else {
            showToast(outcome.errorMessage ?? TroveL10n.t("filterbar.save_smart.failed_toast", fallback: "保存智能文件夹失败"))
            return false
        }
        showToast(TroveL10n.f("filterbar.save_smart.saved_toast", fallback: "已保存为智能文件夹「%@」", cleanName))
        return true
    }
}
