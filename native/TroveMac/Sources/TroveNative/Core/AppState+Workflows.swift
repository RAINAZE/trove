import AppKit
import Foundation

extension AppState {
    // MARK: - Selection & Inspector Loading

    private func clearInspectorStateIfNeeded() {
        if inspector.selectedItemIdx != nil { inspector.selectedItemIdx = nil }
        if inspector.selectedDetail != nil { inspector.selectedDetail = nil }
        if inspector.selectedOriginalPath != nil { inspector.selectedOriginalPath = nil }
        if inspector.selectedImage != nil { inspector.selectedImage = nil }
        inspector.previewLoadedForItemIdx = nil
        if !inspector.newTagText.isEmpty { inspector.newTagText = "" }
        if !inspector.annotationDraft.isEmpty { inspector.annotationDraft = "" }
        if !inspector.urlDraft.isEmpty { inspector.urlDraft = "" }
    }

    /// Flushes any unsaved single-item Inspector annotation or URL draft to its ORIGINAL item ID
    /// BEFORE selection changes or clears — eliminating both silent draft loss and cross-item overwrites
    /// when a user rapidly clicks from Item A to Item B without manually pressing Save.
    func flushPendingInspectorDraftsIfNeeded() {
        guard isWritable,
              let detail = inspector.selectedDetail,
              let origId = detail["id"] as? String,
              !origId.isEmpty
        else { return }
        let savedAnn = (detail["annotation"] as? String) ?? ""
        let draftAnn = inspector.annotationDraft
        let savedURL = ((detail["url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let draftURL = inspector.urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)

        var spec: [String: Any] = [:]
        if draftAnn != savedAnn {
            spec["annotation"] = draftAnn
        }
        if draftURL != savedURL {
            spec["url"] = draftURL
        }
        guard !spec.isEmpty else { return }

        var syncedDetail = detail
        if let ann = spec["annotation"] as? String {
            syncedDetail["annotation"] = ann
        }
        if let u = spec["url"] as? String {
            syncedDetail["url"] = u
        }
        inspector.selectedDetail = syncedDetail
        updateItems(ids: [origId], spec: spec, successToast: nil)
    }

    /// Returns true when QuickJump or Shortcut Cheat Sheet is currently layered over the workspace.
    var isQuickPaletteOverlayOpen: Bool {
        sheetRouter.showQuickJump || sheetRouter.showShortcutCheatSheet
    }

    /// Selects and reveals the first query result when the user submits a search with no selection,
    /// enabling immediate arrow-key or Space navigation on the canvas.
    func selectFirstQueryResultIfEmpty() {
        guard selectionState.selectedItemIndices.isEmpty,
              let firstIdx = queryHandle?.itemIdx(at: 0)
        else { return }
        setSelection([firstIdx], primary: firstIdx)
        wallView?.ensureItemVisible(firstIdx, smooth: false)
    }

    func recordQuickJumpRecent(id: String) {
        guard !id.isEmpty, !id.hasPrefix("dynamic."), !id.hasPrefix("asset.") else { return }
        var next = quickJumpRecentOrder.filter { $0 != id }
        next.insert(id, at: 0)
        if next.count > 64 {
            next = Array(next.prefix(64))
        }
        quickJumpRecentOrder = next
        quickJumpUseCounts[id, default: 0] += 1
        quickJumpHistoryVersion &+= 1
        if shouldPersistUserPreferences {
            UserDefaults.standard.set(quickJumpUseCounts, forKey: "trove.quickJump.mru")
            UserDefaults.standard.set(next, forKey: "trove.quickJump.mruRecent")
        }
    }

    @discardableResult
    func repeatLastQuickAction(itemID: String? = nil) -> Bool {
        let ids = itemID.map { [$0] } ?? selectedItemIds()
        guard !ids.isEmpty else { return false }
        guard let action = lastRepeatableQuickAction else {
            showToast(TroveL10n.t("quickaction.repeat.empty", fallback: "尚无可重复的归档或打标操作（先按 M 或 T 执行一次）"))
            return false
        }
        switch action {
        case .addToFolder(let folderId, _):
            return addItems(ids: ids, toFolder: folderId)
        case .moveToFolder(let folderId, _):
            return addItems(ids: ids, toFolder: folderId, mode: .moveSelection)
        case .addTags(let tags):
            return appendTags(tags, toItemIds: ids)
        case .removeTags(let tags):
            return removeTags(tags, fromItemIds: ids)
        }
    }

    func clearSelection() {
        flushPendingInspectorDraftsIfNeeded()
        inspectorLoadTask?.cancel()
        inspectorLoadTask = nil
        inspectorPreviewTask?.cancel()
        inspectorPreviewTask = nil
        inspectorLoadGeneration &+= 1
        let hadSelection = !selectionState.selectedItemIndices.isEmpty || selectionState.primarySelectedIndex != nil
        if hadSelection {
            selectionState.selectionVersion &+= 1
            if !selectionState.selectedItemIndices.isEmpty {
                selectionState.selectedItemIndices.removeAll()
            }
            if selectionState.primarySelectedIndex != nil {
                selectionState.primarySelectedIndex = nil
            }
            syncHudState()
            wallView?.requestRender()
            listView?.syncState()
        }
        clearInspectorStateIfNeeded()
    }

    func selectAll() {
        guard let qh = queryHandle, qh.total > 0 else { return }
        var all = Set<UInt32>()
        all.reserveCapacity(qh.total)
        for p in 0..<qh.total {
            if let idx = qh.itemIdx(at: p) {
                all.insert(idx)
            }
        }
        setSelection(all, primary: qh.itemIdx(at: 0))
    }

    func setSelection(_ indices: Set<UInt32>, primary: UInt32?) {
        let nextPrimary = primary.flatMap { indices.contains($0) ? $0 : nil } ?? orderedIndices(indices, limit: 1).first
        guard selectionState.selectedItemIndices != indices || selectionState.primarySelectedIndex != nextPrimary else {
            return
        }
        let prevPrimary = selectionState.primarySelectedIndex
        if nextPrimary != prevPrimary || indices.count != 1 {
            flushPendingInspectorDraftsIfNeeded()
        }
        selectionState.selectionVersion &+= 1
        if selectionState.selectedItemIndices != indices {
            selectionState.selectedItemIndices = indices
        }
        if selectionState.primarySelectedIndex != nextPrimary {
            selectionState.primarySelectedIndex = nextPrimary
        }
        syncHudState()
        wallView?.requestRender()
        listView?.syncState()

        if indices.isEmpty {
            inspectorLoadTask?.cancel()
            inspectorLoadTask = nil
            inspectorPreviewTask?.cancel()
            inspectorPreviewTask = nil
            inspectorLoadGeneration &+= 1
            clearInspectorStateIfNeeded()
        } else if indices.count > 1 {
            // Batch Inspector renders aggregated metrics directly; skip single-item detail & 800px decode.
            inspectorLoadTask?.cancel()
            inspectorLoadTask = nil
            inspectorPreviewTask?.cancel()
            inspectorPreviewTask = nil
            inspectorLoadGeneration &+= 1
        } else if nextPrimary != prevPrimary || inspector.selectedItemIdx != nextPrimary || inspector.selectedDetail == nil {
            loadPrimaryInspector()
        }
    }

    func handleItemClick(itemIdx: UInt32, command: Bool, shift: Bool) {
        if shift, let anchor = selectionState.primarySelectedIndex,
           let qh = queryHandle,
           let aPos = qh.pos(for: anchor),
           let bPos = qh.pos(for: itemIdx)
        {
            let lo = min(aPos, bPos)
            let hi = max(aPos, bPos)
            var nextSet = selectionState.selectedItemIndices
            nextSet.reserveCapacity(nextSet.count + (hi - lo + 1))
            for p in lo...hi {
                if let idx = qh.itemIdx(at: p) {
                    nextSet.insert(idx)
                }
            }
            setSelection(nextSet, primary: itemIdx)
        } else if command {
            var nextSet = selectionState.selectedItemIndices
            let nextPrimary: UInt32?
            if nextSet.contains(itemIdx) {
                nextSet.remove(itemIdx)
                nextPrimary = selectionState.primarySelectedIndex
            } else {
                nextSet.insert(itemIdx)
                nextPrimary = itemIdx
            }
            setSelection(nextSet, primary: nextPrimary)
        } else {
            // Fast no-op when re-clicking an already-solely-selected item.
            if selectionState.selectedItemIndices.count == 1,
               selectionState.primarySelectedIndex == itemIdx,
               selectionState.selectedItemIndices.contains(itemIdx)
            {
                if inspector.selectedItemIdx != itemIdx || inspector.selectedDetail == nil {
                    loadPrimaryInspector(immediate: true)
                }
                return
            }
            setSelection([itemIdx], primary: itemIdx)
        }
    }

    func loadPrimaryInspector() {
        loadPrimaryInspector(immediate: false)
    }

    func loadPrimaryInspector(immediate: Bool) {
        inspectorLoadTask?.cancel()
        inspectorLoadTask = nil
        inspectorPreviewTask?.cancel()
        inspectorPreviewTask = nil
        inspectorLoadGeneration &+= 1
        let gen = inspectorLoadGeneration

        guard let lib = libHandle,
              let idx = selectionState.primarySelectedIndex,
              selectionState.selectedItemIndices.count <= 1
        else {
            if selectionState.selectedItemIndices.isEmpty || selectionState.primarySelectedIndex == nil {
                clearInspectorStateIfNeeded()
            }
            return
        }

        // Fail-closed Privacy Vault guard: locked vault items can NEVER load into Inspector.
        guard !isItemHiddenInLockedVault(itemIdx: idx) else {
            clearInspectorStateIfNeeded()
            return
        }

        let shouldDebounce = !immediate && inspector.selectedDetail != nil && inspector.selectedItemIdx != idx
        let libPathSnap = (libraryKind == .troveManaged) ? libraryPath : ""

        inspectorLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            if shouldDebounce {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled else { return }
            }
            let detail = lib.itemDetailDict(itemIdx: idx)
            let origPath = lib.originalPath(itemIdx: idx)
            let thumbPath = lib.thumbPath(itemIdx: idx)
            let itemIdSnap = (detail?["id"] as? String) ?? lib.itemId(itemIdx: idx) ?? ""
            guard !Task.isCancelled else { return }

            let needsPreview: Bool = await MainActor.run { [weak self] in
                guard let self,
                      self.inspectorLoadGeneration == gen,
                      self.libHandle === lib,
                      self.selectionState.primarySelectedIndex == idx,
                      self.selectionState.selectedItemIndices.count <= 1
                else { return false }

                guard !self.isItemHiddenInLockedVault(itemIdx: idx) else {
                    self.clearInspectorStateIfNeeded()
                    return false
                }

                // A write or requery can refresh this item while the user edits either field.
                let previous = self.inspector.selectedDetail
                let sameItem = !itemIdSnap.isEmpty && previous?["id"] as? String == itemIdSnap
                let editingNote = sameItem && self.inspector.annotationDraft != (previous?["annotation"] as? String ?? "")
                let editingURL = sameItem && self.inspector.urlDraft != (previous?["url"] as? String ?? "")
                self.inspector.selectedItemIdx = idx
                self.inspector.selectedDetail = detail
                self.inspector.selectedOriginalPath = origPath
                // Atomically clear any previous item's image before B's preview finishes decoding
                // so A's image can never leak under B's metadata, drag preview, or Lightbox Loupe.
                if self.inspector.previewLoadedForItemIdx != idx {
                    self.inspector.previewLoadedForItemIdx = nil
                    if self.inspector.selectedImage != nil {
                        self.inspector.selectedImage = nil
                    }
                }
                let nextAnn = (detail?["annotation"] as? String) ?? ""
                if !editingNote && self.inspector.annotationDraft != nextAnn {
                    self.inspector.annotationDraft = nextAnn
                }
                let nextURL = (detail?["url"] as? String) ?? ""
                if !editingURL && self.inspector.urlDraft != nextURL {
                    self.inspector.urlDraft = nextURL
                }
                if !self.inspector.isPresented {
                    self.inspector.previewLoadedForItemIdx = nil
                    if self.inspector.selectedImage != nil {
                        self.inspector.selectedImage = nil
                    }
                    return false
                }
                return true
            }

            guard needsPreview, !Task.isCancelled else { return }

            let img = Self.decodeInspectorPreview(
                thumbPath: thumbPath,
                origPath: origPath,
                libraryPath: libPathSnap,
                itemId: itemIdSnap
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.inspectorLoadGeneration == gen,
                      self.libHandle === lib,
                      self.selectionState.primarySelectedIndex == idx,
                      self.selectionState.selectedItemIndices.count <= 1,
                      self.inspector.isPresented,
                      !self.isItemHiddenInLockedVault(itemIdx: idx)
                else { return }
                self.inspector.selectedImage = img
                self.inspector.previewLoadedForItemIdx = idx
            }
        }
    }

    /// Lazily decodes the 800px Inspector preview when the Inspector panel opens for an item
    /// that was selected while the Inspector was collapsed.
    func ensureInspectorPreviewLoadedIfNeeded() {
        guard inspector.isPresented,
              let lib = libHandle,
              let idx = selectionState.primarySelectedIndex,
              selectionState.selectedItemIndices.count <= 1
        else { return }

        guard !isItemHiddenInLockedVault(itemIdx: idx) else {
            clearInspectorStateIfNeeded()
            return
        }

        if inspector.selectedItemIdx != idx || inspector.selectedDetail == nil {
            loadPrimaryInspector(immediate: true)
            return
        }
        guard inspector.previewLoadedForItemIdx != idx || inspector.selectedImage == nil else {
            return
        }
        if inspector.previewLoadedForItemIdx != idx {
            inspector.previewLoadedForItemIdx = nil
            if inspector.selectedImage != nil {
                inspector.selectedImage = nil
            }
        }

        inspectorPreviewTask?.cancel()
        let gen = inspectorLoadGeneration
        let libPathSnap = (libraryKind == .troveManaged) ? libraryPath : ""
        let itemIdSnap = (inspector.selectedDetail?["id"] as? String) ?? ""
        let origPathSnap = inspector.selectedOriginalPath

        inspectorPreviewTask = Task.detached(priority: .userInitiated) { [weak self] in
            let thumbPath = lib.thumbPath(itemIdx: idx)
            let origPath = origPathSnap ?? lib.originalPath(itemIdx: idx)
            let itemId = itemIdSnap.isEmpty ? (lib.itemId(itemIdx: idx) ?? "") : itemIdSnap
            let img = Self.decodeInspectorPreview(
                thumbPath: thumbPath,
                origPath: origPath,
                libraryPath: libPathSnap,
                itemId: itemId
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.inspectorLoadGeneration == gen,
                      self.libHandle === lib,
                      self.selectionState.primarySelectedIndex == idx,
                      self.inspector.isPresented
                else { return }
                self.inspector.selectedImage = img
                self.inspector.previewLoadedForItemIdx = idx
            }
        }
    }

    nonisolated private static func decodeInspectorPreview(
        thumbPath: String?,
        origPath: String?,
        libraryPath: String,
        itemId: String
    ) -> NSImage? {
        // Download-storm Gate 2: NEVER open SF_DATALESS / .icloud files passively on item selection.
        var candidates: [String] = []
        if let tp = thumbPath, !tp.isEmpty, !ICloudPlatformService.isDataless(path: tp) {
            candidates.append(tp)
        }
        if let op = origPath, !op.isEmpty, !ICloudPlatformService.isDataless(path: op) {
            candidates.append(op)
        }
        if candidates.isEmpty, !libraryPath.isEmpty, !itemId.isEmpty,
           let preview = ICloudPlatformService.existingLightweightPreviewPath(libraryPath: libraryPath, itemId: itemId)
        {
            candidates.append(preview)
        }
        for path in candidates {
            if let cg = MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: 800) {
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            if let img = NSImage(contentsOfFile: path) {
                return img
            }
        }
        if let op = origPath, !op.isEmpty, ICloudPlatformService.isDataless(path: op),
           let ql = ICloudPlatformService.nonMaterializingQuickLookThumbnail(atPath: op, maxPixelSize: 512)
        {
            return NSImage(cgImage: ql, size: NSSize(width: ql.width, height: ql.height))
        }
        return nil
    }

    // MARK: - Lightbox Control

    func openLightbox(itemIdx: UInt32, highlightPersonId: String? = nil) {
        if isItemHiddenInLockedVault(itemIdx: itemIdx) {
            showLockedVaultBlockedToast()
            return
        }
        if review.lightboxIDs == nil, lightboxItemIdx == nil, selectedItemIndices.count > 1,
           selectedItemIndices.contains(itemIdx), surveyItemIndices == nil, compareItemIndices == nil {
            review.lightboxIDs = selectedItemIds()
        }
        if review.lightboxIDs != nil {
            if review.lightboxFromStage { focusReviewItem(itemIdx) }
        } else if !selectionState.selectedItemIndices.contains(itemIdx) {
            handleItemClick(itemIdx: itemIdx, command: false, shift: false)
        } else if selectionState.primarySelectedIndex != itemIdx {
            setSelection(selectionState.selectedItemIndices, primary: itemIdx)
        } else if inspector.selectedItemIdx != itemIdx || inspector.selectedDetail == nil {
            loadPrimaryInspector(immediate: true)
        }
        if lightboxHighlightPersonId != highlightPersonId {
            lightboxHighlightPersonId = highlightPersonId
        }
        let wasAlreadyOpen = (lightboxItemIdx == itemIdx)
        if lightboxItemIdx != itemIdx {
            lightboxItemIdx = itemIdx
        }
        if let win = wallView?.window ?? listView?.window,
           let frView = win.firstResponder as? NSView,
           ((wallView.map { frView === $0 || frView.isDescendant(of: $0) } ?? false)
            || (listView.map { frView === $0 || frView.isDescendant(of: $0) } ?? false))
        {
            win.makeFirstResponder(win.contentView)
        }
        if let itemId = libHandle?.itemId(itemIdx: itemIdx),
           let matchedSec = semanticMatchedTimestamp(for: itemId),
           matchedSec.isFinite, matchedSec > 0.05
        {
            let info: [String: Any] = ["itemId": itemId, "seconds": matchedSec]
            NotificationCenter.default.post(name: Notification.Name("trove.lightboxSeekVideo"), object: nil, userInfo: info)
            if !wasAlreadyOpen {
                let targetIdx = itemIdx
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                    guard self?.lightboxItemIdx == targetIdx else { return }
                    NotificationCenter.default.post(name: Notification.Name("trove.lightboxSeekVideo"), object: nil, userInfo: info)
                }
            }
        }
    }

    func closeLightbox() {
        let closingIdx = lightboxItemIdx
        if lightboxItemIdx != nil {
            lightboxItemIdx = nil
        }
        if lightboxHighlightPersonId != nil {
            lightboxHighlightPersonId = nil
        }
        finishReviewLightbox()
        guard !isPeopleCanvas, surveyItemIndices == nil, compareItemIndices == nil else { return }
        if let closingIdx {
            wallView?.ensureItemVisible(closingIdx, smooth: true)
        }
        restoreCanvasFocus()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lightboxItemIdx == nil, !self.showQuickJump else { return }
            self.restoreCanvasFocus()
        }
    }

    /// Opens an asset directly in the Lightbox from People / Face Management sheets without
    /// clobbering `.people` or `.person(...)` scope or forcing a jump back to `.all`.
    func openItemInLightboxFromPeople(
        itemId: String,
        highlightPersonId: String? = nil
    ) {
        guard let idx = itemIndex(forItemId: itemId) else {
            showToast(TroveL10n.t("toast.item_not_found", fallback: "未在当前资源库中找到该素材"))
            return
        }
        if isItemHiddenInLockedVault(itemIdx: idx) {
            showLockedVaultBlockedToast()
            return
        }
        if isPeopleCanvas {
            review.lightboxIDs = [itemId]
        } else if !scope.isNonWallScope, queryHandle?.pos(for: idx) != nil {
            setSelection([idx], primary: idx)
            wallView?.ensureItemVisible(idx, smooth: true)
            listView?.syncState()
        }
        openLightbox(itemIdx: idx, highlightPersonId: highlightPersonId)
    }

    func canStepLightbox(_ delta: Int, from currentIdx: UInt32) -> Bool {
        if review.lightboxIDs != nil { return scopedLightboxStep(delta, from: currentIdx) != nil }
        guard !scope.isNonWallScope,
              let qh = queryHandle,
              let pos = qh.pos(for: currentIdx) else { return false }
        let next = pos + delta
        return next >= 0 && next < qh.total
    }

    func steppedLightboxItemIndex(_ delta: Int, from currentIdx: UInt32) -> UInt32? {
        if review.lightboxIDs != nil { return scopedLightboxStep(delta, from: currentIdx) }
        guard !scope.isNonWallScope,
              let qh = queryHandle,
              let pos = qh.pos(for: currentIdx) else { return nil }
        let nextPos = pos + delta
        guard nextPos >= 0 && nextPos < qh.total else { return nil }
        return qh.itemIdx(at: nextPos)
    }

    func lightboxPositionText(for currentIdx: UInt32) -> String {
        if let ids = review.lightboxIDs {
            guard let pos = reviewLightboxPosition(currentIdx) else { return "" }
            return "\(pos + 1) / \(ids.count)"
        }
        guard !scope.isNonWallScope,
              let qh = queryHandle,
              let pos = qh.pos(for: currentIdx) else { return "" }
        return "\(pos + 1) / \(qh.total)"
    }

    func canStepLightbox(_ delta: Int) -> Bool {
        guard let cur = lightboxItemIdx else { return false }
        return canStepLightbox(delta, from: cur)
    }

    func stepLightbox(_ delta: Int) {
        guard let cur = lightboxItemIdx,
              let nextIdx = steppedLightboxItemIndex(delta, from: cur) else { return }
        if !isPeopleCanvas && lightboxHighlightPersonId != nil {
            lightboxHighlightPersonId = nil
        }
        lightboxItemIdx = nextIdx
        if review.lightboxIDs != nil {
            if review.lightboxFromStage { focusReviewItem(nextIdx) }
        } else {
            handleItemClick(itemIdx: nextIdx, command: false, shift: false)
        }
    }

    func lightboxPositionText() -> String {
        guard let cur = lightboxItemIdx else { return "" }
        return lightboxPositionText(for: cur)
    }

    func neighborItemIndices(around itemIdx: UInt32) -> [UInt32] {
        guard let qh = queryHandle, let pos = qh.pos(for: itemIdx) else { return [] }
        var out: [UInt32] = []
        if pos + 1 < qh.total, let nxt = qh.itemIdx(at: pos + 1) {
            out.append(nxt)
        }
        if pos > 0, let prv = qh.itemIdx(at: pos - 1) {
            out.append(prv)
        }
        return out
    }

    // MARK: - Asset Open / Preview Trigger Dispatch

    func openAction(for trigger: AssetOpenTrigger) -> AssetOpenAction {
        switch trigger {
        case .space: return spaceOpenAction
        case .enter: return enterOpenAction
        case .doubleClick: return doubleClickOpenAction
        }
    }

    private func orderedQuickLookIndices(explicitIndices: [UInt32]?) -> [UInt32] {
        if let explicitIndices, !explicitIndices.isEmpty {
            return explicitIndices
        }
        var targets: [UInt32] = []
        if let primary = primarySelectedIndex, selectedItemIndices.contains(primary) {
            targets.append(primary)
            for idx in orderedSelectedIndices() where idx != primary {
                targets.append(idx)
            }
        } else if !selectedItemIndices.isEmpty {
            targets = orderedSelectedIndices()
        } else if let primary = primarySelectedIndex {
            targets = [primary]
        } else if let first = layoutHandle?.firstItemIdx ?? queryHandle?.itemIdx(at: 0) {
            targets = [first]
        }
        return targets
    }

    func toggleQuickLook(owner: AnyObject? = nil, itemIndices explicitIndices: [UInt32]? = nil) {
        guard !privacyVault.isPrivacyShieldActive else { return }
        guard let lib = libHandle else { return }
        let rawTargets = orderedQuickLookIndices(explicitIndices: explicitIndices)
        let targets = rawTargets.filter { !isItemHiddenInLockedVault(itemIdx: $0) }
        guard !targets.isEmpty else {
            if !rawTargets.isEmpty {
                showLockedVaultBlockedToast()
            }
            return
        }
        let resolvedOwner: AnyObject = owner ?? (wallView as AnyObject?) ?? (listView as AnyObject?) ?? self
        QuickLookPresenter.shared.toggle(owner: resolvedOwner, itemIndices: targets, lib: lib)
    }

    @discardableResult
    func performAssetOpenTrigger(
        _ trigger: AssetOpenTrigger,
        targetItemIdx: UInt32? = nil,
        quickLookOwner: AnyObject? = nil
    ) -> Bool {
        let action = openAction(for: trigger)
        switch action {
        case .none:
            return trigger != .doubleClick

        case .lightbox:
            if trigger == .space && lightboxItemIdx != nil && targetItemIdx == nil {
                closeLightbox()
                return true
            }
            let target: UInt32? = targetItemIdx
                ?? primarySelectedIndex
                ?? selectedItemIndices.first
                ?? (trigger == .space ? (layoutHandle?.firstItemIdx ?? queryHandle?.itemIdx(at: 0)) : nil)
            guard let target else { return false }
            openLightbox(itemIdx: target)
            return true

        case .quickLook:
            guard libHandle != nil else { return false }
            if let explicit = targetItemIdx {
                toggleQuickLook(owner: quickLookOwner, itemIndices: [explicit])
            } else {
                toggleQuickLook(owner: quickLookOwner)
            }
            return true

        case .defaultApp:
            if let explicit = targetItemIdx {
                openItemsInDefaultApp([explicit])
                return true
            }
            let targets = selectedItemIndices.isEmpty
                ? (primarySelectedIndex.map { [$0] } ?? [])
                : Array(selectedItemIndices.prefix(8))
            guard !targets.isEmpty else { return false }
            openItemsInDefaultApp(targets)
            return true

        case .revealInFinder:
            guard !privacyVault.isPrivacyShieldActive else { return false }
            guard let lib = libHandle else { return false }
            let target = targetItemIdx ?? primarySelectedIndex ?? selectedItemIndices.first
            guard let target else { return false }
            if isItemHiddenInLockedVault(itemIdx: target) {
                showLockedVaultBlockedToast()
                return false
            }
            if let orig = lib.originalPath(itemIdx: target), ApplePhotosURI.isApplePhotosPath(orig) {
                ApplePhotosBridge.shared.openApplePhotosApp()
                showToast(
                    TroveL10n.t("apple_photos.reveal.opened_photos", fallback: "已打开系统「照片」App（原位只读模式不直接暴露图库内部目录）")
                )
                return true
            }
            if !lib.revealItem(itemIdx: target) {
                showToast(TroveL10n.t("toast.no_local_file_for_action", fallback: "当前素材没有对应的本地文件"))
            }
            return true
        }
    }

    // MARK: - OS Integration Helpers

    func openSelectedInDefaultApp() {
        let targets = selectedItemIndices.isEmpty
            ? (primarySelectedIndex.map { [$0] } ?? [])
            : Array(selectedItemIndices.prefix(8))
        openItemsInDefaultApp(targets)
    }

    func openItemsInDefaultApp(_ targets: [UInt32]) {
        guard !privacyVault.isPrivacyShieldActive else { return }
        guard let lib = libHandle, !targets.isEmpty else { return }
        let visibleTargets = targets.filter { !isItemHiddenInLockedVault(itemIdx: $0) }
        guard !visibleTargets.isEmpty else {
            showLockedVaultBlockedToast()
            return
        }
        var pendingCloud: [(idx: UInt32, id: String, path: String)] = []
        var openedCount = 0
        for idx in visibleTargets {
            guard let path = lib.originalPath(itemIdx: idx) ?? lib.thumbPath(itemIdx: idx), !path.isEmpty else {
                continue
            }
            if ApplePhotosURI.isApplePhotosPath(path) {
                ApplePhotosBridge.shared.openApplePhotosApp()
                openedCount += 1
                break
            }
            if cloudProvider.isDataless(path: path), let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                pendingCloud.append((idx, iid, path))
            } else {
                ExternalEditWatcher.shared.watchOpenedAsset(appState: self, itemIdx: idx, lib: lib)
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
                openedCount += 1
            }
        }
        if !pendingCloud.isEmpty {
            showToast("正在从 iCloud 下载 \(pendingCloud.count) 项素材以便在默认应用中打开…")
            Task { @MainActor [weak self, weak lib] in
                guard let self, let lib, self.libHandle === lib else { return }
                for item in pendingCloud {
                    let ok = await self.hydrateItem(id: item.id)
                    if ok && self.libHandle === lib {
                        let resolvedIdx = self.itemIndex(forItemId: item.id) ?? item.idx
                        ExternalEditWatcher.shared.watchOpenedAsset(appState: self, itemIdx: resolvedIdx, lib: lib)
                        NSWorkspace.shared.open(URL(fileURLWithPath: item.path))
                    }
                }
            }
        } else if openedCount == 0 {
            showToast(TroveL10n.t("toast.no_local_file_for_action", fallback: "当前素材没有对应的本地文件"))
        }
    }

    func copySelectedFilePaths() {
        guard let lib = libHandle, !selectedItemIndices.isEmpty else { return }
        let paths = selectedItemIndices.compactMap { lib.originalPath(itemIdx: $0) ?? lib.thumbPath(itemIdx: $0) }
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
        showToast("已复制 \(paths.count) 个文件路径")
    }

    func copyFilePaths(forItemIds ids: [String]) {
        guard let lib = libHandle, !ids.isEmpty else { return }
        let paths = ids.compactMap { iid -> String? in
            guard let idx = itemIndex(forItemId: iid) else { return nil }
            return lib.originalPath(itemIdx: idx) ?? lib.thumbPath(itemIdx: idx)
        }
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
        showToast("已复制 \(paths.count) 个路径")
    }

    @discardableResult
    func copySelectedItems(pasteboard: NSPasteboard = .general) -> ClipboardCopyResult {
        ClipboardService.copySelection(from: self, pasteboard: pasteboard, showToast: true)
    }

    @discardableResult
    func pasteFromClipboard(
        pasteboard: NSPasteboard = .general,
        targetFolderId: String? = nil,
        allowSelfDuplicate: Bool = false
    ) async -> ClipboardPasteResult {
        await ClipboardService.paste(
            into: self,
            pasteboard: pasteboard,
            targetFolderId: targetFolderId,
            allowSelfDuplicate: allowSelfDuplicate,
            showToast: true
        )
    }

    func triggerPasteFromClipboard(allowSelfDuplicate: Bool = false) {
        ClipboardService.triggerPaste(into: self, allowSelfDuplicate: allowSelfDuplicate)
    }

    func revealAndSelectItem(itemId: String) {
        guard let idx = itemIndex(forItemId: itemId) else {
            showToast(TroveL10n.t("toast.item_not_found", fallback: "未在当前资源库中找到该素材"))
            return
        }
        if isItemHiddenInLockedVault(itemIdx: idx) {
            showLockedVaultBlockedToast()
            return
        }
        if scope.isNonWallScope || queryHandle?.pos(for: idx) == nil {
            if scope != .all || filters.isActive || !searchText.isEmpty {
                filters.clear()
                searchText = ""
                activeWhitelistIds = nil
                activeSimilarityBanner = nil
                if scope == .all { runQueryAndLayout() } else { setScope(.all) }
            } else {
                runQueryAndLayout()
            }
        }
        setSelection([idx], primary: idx)
        wallView?.ensureItemVisible(idx, smooth: true)
        listView?.syncState()
    }

    // MARK: - Workflows (Bulk ID Lookup, Triage, Shelf, Compare, Stacks, Painter, Similarity, Rules)

    func itemIndex(forItemId id: String) -> UInt32? {
        guard let lib = libHandle else { return nil }
        return itemIndexMap(for: lib)[id]
    }

    /// Use the renderer's live mapping synchronously. Only unbound sessions need their own index.
    func itemIndexMap(for lib: TroveLibraryHandle) -> [String: UInt32] {
        let revision = lib.rev
        if let mapping = mediaPipeline?.itemMapping(for: lib, revision: revision) {
            return mapping.indices
        }
        if itemIdToIndexRev != revision {
            itemIdToIndexRev = revision
            let allIds = lib.allItemIds()
            itemIdToIndexCache.removeAll(keepingCapacity: true)
            itemIdToIndexCache.reserveCapacity(allIds.count)
            for (i, iid) in allIds.enumerated() where !iid.isEmpty {
                itemIdToIndexCache[iid] = UInt32(i)
            }
        }
        return itemIdToIndexCache
    }

    func selectedItemIds(limit: Int = .max) -> [String] {
        guard let lib = libHandle else { return [] }
        let selected = orderedSelectedIndices(limit: limit)
        if let ids = mediaPipeline?.itemMapping(for: lib, revision: lib.rev)?.ids {
            return selected.compactMap { ids.indices.contains(Int($0)) ? ids[Int($0)] : nil }
        }
        return selected.compactMap { lib.itemId(itemIdx: $0) }
    }

    // MARK: - Moodboard Selection Preservation & Insertion

    func orderedSelectedIndices(limit: Int = .max) -> [UInt32] {
        orderedIndices(selectedItemIndices, limit: limit)
    }

    private func orderedIndices(_ selection: Set<UInt32>, limit: Int) -> [UInt32] {
        let count = min(limit, selection.count)
        guard count > 0 else { return [] }
        guard let query = queryHandle, selection.count > 1 else {
            if count == 1, let first = selection.min() { return [first] }
            return Array(selection.sorted().prefix(count))
        }
        // Scan dense selections in display order. A capped preview can stop at its last row.
        let total = query.total
        if selection.count * 2 >= total {
            var ordered: [UInt32] = []
            ordered.reserveCapacity(count)
            for position in 0..<total {
                if let idx = query.itemIdx(at: position), selection.contains(idx) {
                    ordered.append(idx)
                    if ordered.count == count { return ordered }
                }
            }
            let missing = selection.subtracting(ordered).sorted()
            ordered.append(contentsOf: missing.prefix(count - ordered.count))
            return ordered
        }
        // Sparse selections only need one FFI lookup per item, regardless of sort comparisons.
        if count == 1 {
            let first = selection.lazy.map { (query.pos(for: $0) ?? Int.max, $0) }.min(by: <)
            return first.map { [$0.1] } ?? []
        }
        var ranked = selection.map { (query.pos(for: $0) ?? Int.max, $0) }
        ranked.sort { $0 < $1 }
        return ranked.prefix(count).map { $0.1 }
    }

    func capturePreservedLibrarySelection() {
        guard let lib = libHandle, !selectedItemIndices.isEmpty else {
            preservedLibrarySelection = []
            preservedLibrarySelectionIds = []
            return
        }
        let ordered = orderedSelectedIndices()
        var indices: [Int] = []
        var ids: [String] = []
        indices.reserveCapacity(ordered.count)
        ids.reserveCapacity(ordered.count)
        for idx in ordered {
            if let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                indices.append(Int(idx))
                ids.append(iid)
            }
        }
        preservedLibrarySelection = indices
        preservedLibrarySelectionIds = ids
    }

    func clearPreservedLibrarySelection() {
        if !preservedLibrarySelection.isEmpty {
            preservedLibrarySelection = []
        }
        if !preservedLibrarySelectionIds.isEmpty {
            preservedLibrarySelectionIds = []
        }
    }

    var moodboardCandidateSelectionCount: Int {
        if scope == .moodboards {
            if !preservedLibrarySelectionIds.isEmpty {
                return preservedLibrarySelectionIds.count
            }
            if !preservedLibrarySelection.isEmpty {
                return preservedLibrarySelection.count
            }
        }
        return selectedItemIndices.count
    }

    var canAddSelectionToMoodboard: Bool {
        moodboardCandidateSelectionCount > 0
    }

    @discardableResult
    func addSelectedToMoodboard(boardId: String? = nil) -> Int {
        let candidateIds: [String]
        if scope == .moodboards {
            if !preservedLibrarySelectionIds.isEmpty {
                candidateIds = preservedLibrarySelectionIds
            } else if !preservedLibrarySelection.isEmpty {
                candidateIds = itemIds(forIndices: preservedLibrarySelection)
            } else {
                candidateIds = selectedItemIds()
            }
        } else {
            candidateIds = selectedItemIds()
        }
        return addItemIdsToMoodboard(candidateIds, boardId: boardId)
    }

    private func notifyReadOnlyIfExtendedMetaBlocked() {
        guardWritableForLibraryMutation()
    }

    private func commitExtendedMeta(_ op: () -> Bool) -> Bool {
        guard op() else {
            notifyReadOnlyIfExtendedMetaBlocked()
            return false
        }
        return true
    }

    private func mutateMoodboardNode(
        boardId: String,
        nodeId: String,
        mutate: (inout MoodboardDoc, Int) -> Void
    ) -> Bool {
        guard var board = extendedMeta.doc.moodboards.first(where: { $0.id == boardId }),
              let idx = board.items.firstIndex(where: { $0.id == nodeId })
        else { return false }
        guard !board.items[idx].locked else { return false }
        mutate(&board, idx)
        return commitExtendedMeta { extendedMeta.upsertMoodboard(board) }
    }

    @discardableResult
    func addItemsToMoodboard(_ itemIndices: [Int], boardId: String? = nil) -> Int {
        addItemIdsToMoodboard(itemIds(forIndices: itemIndices), boardId: boardId)
    }

    /// Moves explicit item IDs (e.g. dropped onto the Sidebar Trash row) to Trash / Hidden,
    /// strictly honoring the In-Place confirmation dialog iron law (`pendingInPlaceDeleteItems`).
    func moveItemIdsToTrash(_ itemIds: [String]) {
        guard let lib = libHandle else { return }
        var uniqueIds: [String] = []
        var seen = Set<String>()
        for iid in itemIds where !iid.isEmpty && seen.insert(iid).inserted {
            uniqueIds.append(iid)
        }
        guard !uniqueIds.isEmpty else { return }

        if libraryKind == .inPlaceFolder {
            let targets: [InPlaceDeleteItem] = uniqueIds.compactMap { iid in
                guard let idx = itemIndex(forItemId: iid) else { return nil }
                let name = lib.itemBrief(itemIdx: idx)?.name ?? iid
                let diskPath = lib.originalPath(itemIdx: idx)
                return InPlaceDeleteItem(id: iid, itemIdx: idx, name: name, diskPath: diskPath)
            }
            guard !targets.isEmpty else { return }
            if skipInPlaceHideConfirm {
                performInPlaceHide(items: targets, onConfirmed: nil)
                return
            }
            guard guardWritableForLibraryMutation() else { return }
            inPlaceDeleteErrorMessage = nil
            pendingInPlaceDeleteOnConfirmed = nil
            pendingInPlaceDeleteItems = targets
            return
        }

        updateItems(
            ids: uniqueIds,
            spec: ["isDeleted": true],
            successToast: TroveL10n.f("sidebar.drop.trashed_fmt", fallback: "已移入废纸篓（%lld 项）", uniqueIds.count)
        )
        clearSelection()
    }

    @discardableResult
    func addItemIdsToMoodboard(_ itemIds: [String], boardId: String? = nil) -> Int {
        var uniqueIds: [String] = []
        var seen = Set<String>()
        uniqueIds.reserveCapacity(itemIds.count)
        for iid in itemIds where !iid.isEmpty && seen.insert(iid).inserted {
            uniqueIds.append(iid)
        }
        guard !uniqueIds.isEmpty else {
            showToast(TroveL10n.t("moodboard.add.empty", fallback: "请先选择要加入情绪板的素材。"))
            return 0
        }

        let targetBoardId = boardId ?? activeMoodboardId
        let existingBoard = extendedMeta.destinationBoard(targetBoardId)
        guard targetBoardId == nil || existingBoard != nil else {
            showToast(TroveL10n.t("moodboard.add.missing", fallback: "目标情绪板已不存在，请重新选择。"), severity: .warning)
            return 0
        }
        let beforeCount = existingBoard?.items.count ?? 0

        let resolvedId = extendedMeta.addItemsToMoodboard(uniqueIds, boardId: targetBoardId)
        guard !resolvedId.isEmpty else {
            notifyReadOnlyIfExtendedMetaBlocked()
            return 0
        }
        activeMoodboardId = resolvedId

        let updatedBoard = extendedMeta.doc.moodboards.first { $0.id == resolvedId }
        let afterCount = updatedBoard?.items.count ?? beforeCount
        let added = max(0, afterCount - beforeCount)
        let boardName = updatedBoard?.name ?? TroveL10n.t("moodboard.default_name", fallback: "默认情绪板")
        let skipped = uniqueIds.count - added
        if added == 0 {
            showToast(TroveL10n.f("moodboard.add.already", fallback: "所选 %lld 项已在情绪板「%@」中。", uniqueIds.count, boardName))
        } else if skipped > 0 {
            showToast(TroveL10n.f("moodboard.add.some", fallback: "已添加 %lld 项到情绪板「%@」，跳过 %lld 项重复。", added, boardName, skipped))
        } else {
            showToast(TroveL10n.f("moodboard.add.done", fallback: "已添加 %lld 项到情绪板「%@」。", added, boardName))
        }
        return added
    }

    @discardableResult
    func addMoodboardItem(_ itemId: String, boardId: String? = nil, at point: CGPoint? = nil) -> Bool {
        guard !itemId.isEmpty else { return false }
        let targetBoardId = boardId ?? activeMoodboardId
        let destination = extendedMeta.destinationBoard(targetBoardId)
        guard targetBoardId == nil || destination != nil else {
            showToast(TroveL10n.t("moodboard.add.missing", fallback: "目标情绪板已不存在，请重新选择。"), severity: .warning)
            return false
        }
        var board = destination ?? MoodboardDoc(id: "mb_\(UUID().uuidString.prefix(8))", name: TroveL10n.t("moodboard.default_name", fallback: "默认情绪板"), items: [])

        if let existingIdx = board.items.firstIndex(where: { $0.itemId == itemId && $0.kind == .image }) {
            let maxZ = (board.items.map(\.zIndex).max() ?? 0) + 1
            guard !board.items[existingIdx].locked else { return false }
            if let point, board.items[existingIdx].canMove {
                board.items[existingIdx].x = Double(point.x)
                board.items[existingIdx].y = Double(point.y)
            }
            board.items[existingIdx].zIndex = maxZ
            guard commitExtendedMeta({ extendedMeta.upsertMoodboard(board) }) else { return false }
            activeMoodboardId = board.id
            return false
        }

        let col = board.items.count
        let defaultX = Double(col % 5) * 230.0 + 40.0
        let defaultY = Double(col / 5) * 230.0 + 40.0
        let px = point.map { Double($0.x) } ?? defaultX
        let py = point.map { Double($0.y) } ?? defaultY
        let maxZ = (board.items.map(\.zIndex).max() ?? 0) + 1
        board.items.append(MoodboardNode(
            id: "n_\(UUID().uuidString.prefix(8))",
            itemId: itemId,
            x: px,
            y: py,
            w: 200,
            h: 200,
            zIndex: maxZ,
            kind: .image
        ))
        guard commitExtendedMeta({ extendedMeta.upsertMoodboard(board) }) else { return false }
        activeMoodboardId = board.id
        return true
    }

    @discardableResult
    func resizeMoodboardNode(boardId: String, nodeId: String, width: Double, height: Double) -> Bool {
        mutateMoodboardNode(boardId: boardId, nodeId: nodeId) { board, idx in
            board.items[idx].w = min(1600.0, max(80.0, width))
            board.items[idx].h = min(1600.0, max(80.0, height))
        }
    }

    @discardableResult
    func setMoodboardNodeNote(boardId: String, nodeId: String, note: String) -> Bool {
        mutateMoodboardNode(boardId: boardId, nodeId: nodeId) { board, idx in
            board.items[idx].note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    @discardableResult
    func bringMoodboardNodeToFront(boardId: String, nodeId: String) -> Bool {
        mutateMoodboardNode(boardId: boardId, nodeId: nodeId) { board, idx in
            board.items[idx].zIndex = (board.items.map(\.zIndex).max() ?? 0) + 1
        }
    }

    @discardableResult
    func renameMoodboard(boardId: String, newName: String) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var board = extendedMeta.doc.moodboards.first(where: { $0.id == boardId })
        else { return false }
        board.name = trimmed
        return commitExtendedMeta { extendedMeta.upsertMoodboard(board) }
    }

    @discardableResult
    func deleteMoodboard(boardId: String) -> Bool {
        guard extendedMeta.doc.moodboards.contains(where: { $0.id == boardId }) else { return false }
        guard commitExtendedMeta({ extendedMeta.deleteMoodboard(id: boardId) }) else { return false }
        if activeMoodboardId == boardId {
            if let next = extendedMeta.doc.moodboards.first {
                activeMoodboardId = next.id
            } else {
                let fallback = extendedMeta.ensureDefaultMoodboard()
                activeMoodboardId = fallback.id
            }
        }
        return true
    }

    private func itemIds(forIndices indices: [Int]) -> [String] {
        guard let lib = libHandle else { return [] }
        return indices.compactMap { rawIdx in
            guard let idx = UInt32(exactly: rawIdx),
                  let iid = lib.itemId(itemIdx: idx),
                  !iid.isEmpty
            else { return nil }
            return iid
        }
    }

    @discardableResult
    func setTriage(_ flag: TriageFlag, forItemIds ids: [String]) -> Bool {
        let toast: String
        switch flag {
        case .none: toast = TroveL10n.t("toast.triage.cleared", fallback: "已清除审片标记")
        case .pick: toast = TroveL10n.t("toast.triage.picked", fallback: "已标记为精选")
        case .reject: toast = TroveL10n.t("toast.triage.rejected", fallback: "已标记为淘汰")
        }
        var changes: [String: TriageFlag] = [:]
        for id in ids where !id.isEmpty { changes[id] = flag }
        if ids.count == 1, let index = itemIndex(forItemId: ids[0]), !isItemHiddenInLockedVault(itemIdx: index),
           let name = libHandle?.itemBrief(itemIdx: index)?.name {
            return commitTriage(changes, message: "\(name) · \(toast)")
        }
        return commitTriage(changes, message: toast)
    }

    @discardableResult
    func pickReviewWinner(_ winner: UInt32, among shown: [UInt32], excluding reference: UInt32? = nil) -> Bool {
        guard winner != reference, shown.contains(winner), let lib = libHandle else { return false }
        var changes: [String: TriageFlag] = [:]
        for idx in shown where idx != reference {
            guard let id = lib.itemId(itemIdx: idx), !isItemHiddenInLockedVault(itemIdx: idx) else { return false }
            changes[id] = idx == winner ? .pick : .reject
        }
        let name = lib.itemBrief(itemIdx: winner)?.name ?? ""
        let message = TroveL10n.f("compare.cull.picked_winner_toast", fallback: "已精选「%@」并淘汰其余 %lld 项", name, changes.count - 1)
        return commitTriage(changes, message: message)
    }

    func commitTriage(_ changes: [String: TriageFlag], message: String, global: Bool = false) -> Bool {
        if !global && reviewingTask {
            guard changes.keys.allSatisfy({ !isItemHiddenInLockedVault(itemId: $0) }),
                  review.mark(changes, meta: extendedMeta) else { return false }
            if review.session?.filter != .all && review.lightboxIDs == nil { showReviewPage() }
            let key = review.session?.key
            showToast(message, undoable: true, onUndo: { [weak self] in
                guard let self, self.review.session?.key == key else { return }
                _ = self.stepTaskHistory(false)
            })
            return true
        }
        guard !changes.isEmpty, guardWritableForLibraryMutation(), let lib = libHandle else { return false }
        var previous: [String: TriageFlag] = [:]
        for (id, flag) in changes {
            let old = extendedMeta.triageFlag(for: id)
            if old != flag { previous[id] = old }
        }
        guard !previous.isEmpty else { return true }
        let label = ReviewText.t("triage")
        guard extendedMeta.setTriageMap(changes, label: label) else { return false }
        refreshTriage(previous)
        let cursor = extendedMeta.isSQLiteBacked ? lib.historyState()?.cursor : nil
        showToast(message, severity: .info, undoable: true, onUndo: { @MainActor [weak self, weak lib] in
            guard let self, let lib, self.libHandle === lib, self.guardWritableForLibraryMutation() else { return }
            if self.extendedMeta.isSQLiteBacked {
                guard let cursor, lib.historyState()?.cursor == cursor else {
                    self.showToast(ReviewText.t("historyChanged"), severity: .warning)
                    return
                }
                self.undoLast()
            } else if self.extendedMeta.setTriageMap(previous, label: label) {
                self.refreshTriage(changes)
                self.showToast(TroveL10n.t("toast.triage.undone", fallback: "已撤销审片标记"))
            }
        })
        return true
    }

    private func refreshTriage(_ previous: [String: TriageFlag]) {
        if review.session?.filter != .all { refreshReviewIfNeeded() }
        recomputeInboxCount()
        pendingScrollAnchor = captureActiveScrollAnchor()
        switch scope {
        case .inbox, .triagePick, .triageReject:
            runQueryAndLayout()
        default:
            recomputeLayoutOnly()
        }
    }

    @discardableResult
    func setTriageForSelection(_ flag: TriageFlag) -> Bool {
        setTriage(flag, forItemIds: selectedItemIds())
    }

    func toggleShelf(itemIdx: UInt32) {
        guard let id = libHandle?.itemId(itemIdx: itemIdx) else { return }
        toggleShelf(ids: [id])
    }

    func toggleShelfForSelection() {
        toggleShelf(ids: selectedItemIds())
    }

    var selectionOnShelf: Bool {
        guard !selectedItemIndices.isEmpty, selectedItemIndices.count <= shelfItemIds.count else { return false }
        let existing = Set(shelfItemIds)
        return selectedItemIndices.allSatisfy { idx in
            guard let id = libHandle?.itemId(itemIdx: idx) else { return false }
            return existing.contains(id)
        }
    }

    private func toggleShelf(ids: [String]) {
        guard !ids.isEmpty else { return }
        let snapshot = shelfItemIds
        let existing = Set(snapshot)
        let missing = ids.filter { !existing.contains($0) }
        let message: String
        if missing.isEmpty {
            let removed = Set(ids)
            shelfItemIds.removeAll { removed.contains($0) }
            message = TroveL10n.t("toast.shelf.removed", fallback: "已移出暂存架")
        } else {
            shelfItemIds.append(contentsOf: missing)
            showShelf = true
            message = TroveL10n.f("toast.shelf.added_count_fmt", fallback: "已加入暂存架（共 %lld 项）", shelfItemIds.count)
        }
        commitShelfChange(from: snapshot, message: message)
    }

    /// A toast can outlive a window's library or a subsequent shelf edit.
    private func commitShelfChange(from snapshot: [String], message: String) {
        persistShelfItemIds()
        let after = shelfItemIds
        showToast(message, severity: .info, undoable: true, onUndo: { @MainActor [weak self, weak lib = libHandle] in
            guard let self, let lib, self.libHandle === lib, !self.privacyVault.isPrivacyShieldActive else { return }
            guard self.shelfItemIds == after else {
                self.showToast(TroveL10n.t("toast.shelf.changed", fallback: "暂存架已有新变化，已保留当前内容。"), severity: .warning)
                return
            }
            let index = self.itemIndexMap(for: lib)
            guard snapshot.allSatisfy({ index[$0] != nil }), !self.containsLockedItems(snapshot) else {
                self.showToast(TroveL10n.t("toast.shelf.unavailable", fallback: "部分素材已不可用，暂存架保持原样。"), severity: .warning)
                return
            }
            self.restoreShelfSnapshot(snapshot)
        })
    }

    func containsLockedItems(_ ids: [String]) -> Bool {
        guard !ids.isEmpty, let lib = libHandle else { return false }
        let selection = OrderedItemIDs(self, library: lib)
        guard !selection.hidden.isEmpty else { return false }
        let index = itemIndexMap(for: lib)
        let indices = ids.compactMap { index[$0] }
        return indices.count != ids.count || selection.read(indices: indices) != ids
    }

    func addIdsToShelf(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let snapshot = shelfItemIds
        var existing = Set(snapshot)
        let additions = ids.filter { !$0.isEmpty && existing.insert($0).inserted }
        guard !additions.isEmpty else {
            showToast(TroveL10n.t("toast.shelf.already_added", fallback: "这些素材已在暂存架中。"))
            return
        }
        shelfItemIds.append(contentsOf: additions)
        showShelf = true
        commitShelfChange(from: snapshot, message: TroveL10n.f("toast.shelf.added_delta_fmt", fallback: "已加入暂存架（+%lld · 共 %lld 项）", additions.count, shelfItemIds.count))
    }

    func removeIdFromShelf(_ id: String) {
        guard let position = shelfItemIds.firstIndex(of: id) else { return }
        let snapshot = shelfItemIds
        shelfItemIds.remove(at: position)
        commitShelfChange(from: snapshot, message: TroveL10n.t("toast.shelf.removed", fallback: "已移出暂存架"))
    }

    func restoreShelfSnapshot(_ snapshot: [String]) {
        shelfItemIds = snapshot
        persistShelfItemIds()
        showShelf = true
        showToast(TroveL10n.f("toast.shelf.restored_fmt", fallback: "已还原暂存架中的 %lld 项素材", snapshot.count))
    }

    func clearShelf() {
        let snapshot = shelfItemIds
        guard !snapshot.isEmpty else { return }
        shelfItemIds.removeAll()
        commitShelfChange(from: snapshot, message: TroveL10n.f("toast.shelf.cleared_fmt", fallback: "已清空暂存架中的 %lld 项素材", snapshot.count))
    }

    func fileShelfToFolder(folderId: String, moveAndClear: Bool) {
        addItems(ids: shelfItemIds, toFolder: folderId, mode: moveAndClear ? .moveFromShelf : .add)
    }

    func openCompare(itemIds: [String]? = nil) {
        startReview(.compare, itemIds: itemIds, source: itemIds == nil ? .selection : .group)
    }

    func openSurvey(itemIds: [String]? = nil) {
        startReview(.survey, itemIds: itemIds, source: itemIds == nil ? .selection : .group)
    }

    func createStackFromSelection() {
        let ids = selectedItemIds()
        guard ids.count >= 2 else {
            showToast(TroveL10n.t("toast.stack.need_two", fallback: "请至少选中 2 项以创建叠放组"))
            return
        }
        // A range selection ends at its last member, even after choosing a winner in Compare.
        let picks = Array(ids.lazy.filter { self.extendedMeta.triageFlag(for: $0) == .pick }.prefix(2))
        let lead = picks.count == 1 ? picks.first : primarySelectedIndex.flatMap { libHandle?.itemId(itemIdx: $0) }
        guard let stk = extendedMeta.createStack(memberIds: ids, leadItemId: lead) else {
            guardWritableForLibraryMutation()
            return
        }
        if let index = itemIndex(forItemId: stk.leadItemId) {
            setSelection(selectedItemIndices, primary: index)
        }
        recomputeLayoutOnly()
        showToast(TroveL10n.f("toast.stack.created_fmt", fallback: "已创建叠放「%@」", stk.name))
    }

    func dissolveStackContainingSelection() {
        guard let p = primarySelectedIndex,
              let iid = libHandle?.itemId(itemIdx: p),
              let stk = extendedMeta.stack(containing: iid) else { return }
        guard extendedMeta.dissolveStack(id: stk.id) else {
            guardWritableForLibraryMutation()
            return
        }
        recomputeLayoutOnly()
        showToast(TroveL10n.t("toast.stack.dissolved", fallback: "已拆散叠放组"))
    }

    func togglePainterSource(itemIdx: UInt32?) {
        if let itemIdx {
            painterSourceItemIdx = (painterSourceItemIdx == itemIdx) ? nil : itemIdx
            if painterSourceItemIdx != nil {
                showToast(TroveL10n.t("painter.toast.enabled", fallback: "格式刷已启用 · 点按其他卡片应用评分与标签"))
            } else {
                showToast(TroveL10n.t("painter.toast.disabled", fallback: "已关闭格式刷"))
            }
        } else if painterSourceItemIdx != nil {
            painterSourceItemIdx = nil
            showToast(TroveL10n.t("painter.toast.disabled", fallback: "已关闭格式刷"))
        } else if let p = primarySelectedIndex {
            painterSourceItemIdx = p
            showToast(TroveL10n.t("painter.toast.picked", fallback: "已吸取当前选中项作为格式刷源"))
        } else {
            showToast(TroveL10n.t("painter.toast.need_selection", fallback: "先选中一张素材作为格式刷源"))
        }
    }

    func applyPainter(to targetIdx: UInt32) {
        guard let srcIdx = painterSourceItemIdx,
              srcIdx != targetIdx,
              let lib = libHandle,
              let srcDetail = lib.itemDetailDict(itemIdx: srcIdx),
              let targetId = lib.itemId(itemIdx: targetIdx),
              let srcId = lib.itemId(itemIdx: srcIdx) else { return }
        let tags = (srcDetail["tags"] as? [String]) ?? []
        let star = (srcDetail["star"] as? Int) ?? 0
        var spec: [String: Any] = ["star": star]
        if !tags.isEmpty { spec["addTags"] = tags }
        let tri = extendedMeta.triageFlag(for: srcId)
        updateItems(
            ids: [targetId],
            spec: spec,
            triage: tri == .none ? nil : tri,
            successToast: TroveL10n.f("toast.painter.applied_fmt", fallback: "格式刷已应用（★%d · %lld 个标签）", star, tags.count)
        )
    }

    func findColorSimilar(itemIdx: UInt32) {
        guard let lib = libHandle else { return }
        let hits = lib.oklabSimilar(itemIdx: itemIdx, limit: 48)
        guard !hits.isEmpty else {
            showToast(TroveL10n.t("toast.similar.no_palette", fallback: "该素材缺少可用调色板信息"))
            return
        }
        let targetId = lib.itemId(itemIdx: itemIdx)
        activeWhitelistIds = (targetId.map { [$0] } ?? []) + hits.map(\.id)
        activeSimilarityBanner = TroveL10n.f("banner.similar.color_fmt", fallback: "相近色调（共 %lld 项）", hits.count)
        activateRelevanceSort()
        runQueryAndLayout()
    }

    /// 1D-EMD photographic tonal curve similarity search (optionally decoupled from color when `lockColor == false`).
    func findSimilarTone(itemIdx: UInt32, lockColor: Bool = false) {
        guard let lib = libHandle else { return }
        let hits = lib.searchSimilarTone(
            itemIdx: itemIdx,
            limit: 120,
            lockColor: lockColor,
            maxDistance: lockColor ? 0.36 : 0.28
        )
        guard !hits.isEmpty else {
            showToast(TroveL10n.t("tone.similar.none_found", fallback: "未找到影调曲线相近的素材"))
            return
        }
        let targetId = lib.itemId(itemIdx: itemIdx)
        activeWhitelistIds = (targetId.map { [$0] } ?? []) + hits.map(\.itemId)
        if lockColor {
            activeSimilarityBanner = TroveL10n.f("tone.similar.banner_locked_fmt", fallback: "同影调 + 同色调（共 %lld 项）", hits.count)
        } else {
            activeSimilarityBanner = TroveL10n.f("tone.similar.banner_tone_fmt", fallback: "相近影调曲线 · 1D-EMD（共 %lld 项）", hits.count)
        }
        activateRelevanceSort()
        runQueryAndLayout()
    }

    /// Background incremental pixel-exact tone index backfill (`STATE_DIR/toneindex/`).
    /// Non-blocking, bounded batches, automatically stops if the library handle changes.
    func scheduleToneIndexBackfill(for handle: TroveLibraryHandle) {
        Task.detached(priority: .utility) { [weak self] in
            // Let initial frame & thumbnails settle first
            try? await Task.sleep(nanoseconds: 900_000_000)
            var rounds = 0
            while rounds < 64 {
                let stillActive = await MainActor.run { [weak self] in
                    self?.libHandle === handle
                }
                if !stillActive { break }
                guard let res = handle.pumpToneIndexBackfill(maxItems: 256) else { break }
                if res.remaining <= 0 || res.upgraded == 0 {
                    break
                }
                rounds += 1
                try? await Task.sleep(nanoseconds: 180_000_000)
            }
        }
    }

    func findVisualSimilar(itemIdx: UInt32) {
        guard let lib = libHandle else { return }
        let name = lib.itemBrief(itemIdx: itemIdx)?.name ?? TroveL10n.t("common.selected_asset", fallback: "所选素材")
        showToast(TroveL10n.t("toast.similar.searching", fallback: "正在查找相似画面…"))
        Task { [weak self] in
            guard let self else { return }
            let hits = await self.vision.findVisuallySimilar(itemIdx: itemIdx, appState: self, limit: 48)
            guard self.libHandle === lib else { return }
            let targetId = lib.itemId(itemIdx: itemIdx)
            if hits.isEmpty {
                self.showToast(TroveL10n.t("toast.similar.none_found", fallback: "未找到更多相似画面"))
                return
            }
            self.activeWhitelistIds = (targetId.map { [$0] } ?? []) + hits.map(\.id)
            self.activeSimilarityBanner = TroveL10n.f("banner.similar.visual_fmt", fallback: "与「%@」相似（共 %lld 项）", name, hits.count)
            self.activateRelevanceSort()
            self.runQueryAndLayout()
        }
    }

    func clearSimilarityMode() {
        activeWhitelistIds = nil
        activeSimilarityBanner = nil
        restorePreSimilaritySortIfNeeded()
        runQueryAndLayout()
    }

    enum AutoRuleTriggerKind {
        case ingest
        case watch
    }

    func applyEnabledAutoRules(trigger: AutoRuleTriggerKind, itemIds: [String]) {
        guard isWritable, !isSafeModeActive, let lib = libHandle, !itemIds.isEmpty else { return }
        let rules = extendedMeta.doc.autoTriageRules.filter { rule in
            rule.enabled && (trigger == .ingest ? rule.autoOnIngest : rule.autoOnWatch)
        }
        guard !rules.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self, self.libHandle === lib else { return }
            await self.applyAutomaticRules(rules, itemIDs: itemIds)
        }
    }

    // MARK: - v0.9.5 Action-First QuickJump, Selection Folder Move, Shelf 2.0 & Workspace Scene Presets

    func openQuickJump(mode: QuickJumpLaunchMode = .standard, itemIdx: UInt32? = nil) {
        guard !privacyVault.isPrivacyShieldActive, let lib = libHandle else { return }
        var itemID: String?
        if mode != .standard {
            guard guardWritableForLibraryMutation() else { return }
            if let itemIdx {
                guard !isItemHiddenInLockedVault(itemIdx: itemIdx), let id = lib.itemId(itemIdx: itemIdx) else { return }
                itemID = id
            }
            guard itemID != nil || !selectedItemIndices.isEmpty else {
                showToast(mode == .quickFileFolder
                    ? TroveL10n.t("quickjump.v095.toast.select_before_file", fallback: "请先选中素材，再按 M 快捷归档")
                    : TroveL10n.t("quickjump.v095.toast.select_before_tag", fallback: "请先选中素材，再按 T 快捷打标"))
                return
            }
        }
        sheetRouter.quickJumpItemID = itemID
        quickJumpLaunchMode = mode
        showQuickJump = true
    }

    @discardableResult
    func moveSelectedToFolder(folderId: String) -> Bool {
        addItems(ids: selectedItemIds(), toFolder: folderId, mode: .moveSelection)
    }

    func reorderShelfItem(id sourceId: String, before targetId: String) {
        guard sourceId != targetId,
              let fromIdx = shelfItemIds.firstIndex(of: sourceId),
              let toIdx = shelfItemIds.firstIndex(of: targetId)
        else { return }
        var next = shelfItemIds
        let item = next.remove(at: fromIdx)
        next.insert(item, at: fromIdx < toIdx ? toIdx - 1 : toIdx)
        if next != shelfItemIds {
            shelfItemIds = next
            persistShelfItemIds()
        }
    }

    func moveShelfItem(id itemId: String, offset: Int) {
        guard let idx = shelfItemIds.firstIndex(of: itemId) else { return }
        let dest = max(0, min(shelfItemIds.count - 1, idx + offset))
        guard dest != idx else { return }
        var next = shelfItemIds
        let moved = next.remove(at: idx)
        next.insert(moved, at: dest)
        shelfItemIds = next
        persistShelfItemIds()
    }

    /// Creates a new Moodboard laid out in exact item order (used by Drop-Shelf 2.0).
    @discardableResult
    func createMoodboardFromOrderedItemIds(_ itemIds: [String], suggestedName: String? = nil) -> MoodboardDoc? {
        guard guardWritableForLibraryMutation() else { return nil }
        var ordered: [String] = []
        var seen = Set<String>()
        for iid in itemIds where !iid.isEmpty && !isItemHiddenInLockedVault(itemId: iid) && seen.insert(iid).inserted {
            ordered.append(iid)
        }
        guard !ordered.isEmpty else { return nil }

        let baseName = suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String = (baseName?.isEmpty == false)
            ? baseName!
            : TroveL10n.f("shelf.v095.new_board_name", fallback: "暂存画板 %lld", extendedMeta.doc.moodboards.count + 1)

        let cols = max(1, min(4, Int(ceil(sqrt(Double(ordered.count))))))
        let cardW = 220.0
        let gap = 24.0
        var nodes: [MoodboardNode] = []
        nodes.reserveCapacity(ordered.count)
        var colBottomY = [Double](repeating: 48.0, count: cols)

        for (i, iid) in ordered.enumerated() {
            let col = i % cols
            var cardH = 180.0
            if let idx = itemIndex(forItemId: iid), let brief = libHandle?.itemBrief(itemIdx: idx),
               let bw = brief.width, let bh = brief.height, bw > 1, bh > 1
            {
                let ratio = max(0.45, min(2.2, bw / bh))
                cardH = max(110.0, min(320.0, cardW / ratio))
            }
            let x = 48.0 + Double(col) * (cardW + gap)
            let y = colBottomY[col]
            colBottomY[col] = y + cardH + gap
            nodes.append(MoodboardNode(
                id: "n_\(UUID().uuidString.prefix(8))",
                itemId: iid,
                x: x,
                y: y,
                w: cardW,
                h: cardH,
                zIndex: i + 1,
                kind: .image
            ))
        }

        let board = MoodboardDoc(
            id: "mb_\(UUID().uuidString.prefix(8))",
            name: resolvedName,
            items: nodes
        )
        guard commitExtendedMeta({ extendedMeta.upsertMoodboard(board) }) else { return nil }
        activeMoodboardId = board.id
        setScope(.moodboards)
        showToast(TroveL10n.f("shelf.v095.toast.board_created", fallback: "已按暂存架顺序创建情绪板「%@」（%lld 项）", resolvedName, nodes.count), severity: .success)
        return board
    }

    // MARK: - v0.9.5 Asset Link Helper (Lineage / LUT Reference)

    func createAssetLink(
        srcId: String,
        dstId: String,
        linkKind: String,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard !srcId.isEmpty, !dstId.isEmpty, srcId != dstId else {
            completion?(false)
            return
        }
        guard guardWritableForLibraryMutation() else {
            completion?(false)
            return
        }
        guard libraryKind != .eagleLegacy else {
            showToast(TroveL10n.t("inspector.v095.links.legacy_unsupported", fallback: "Eagle 经典库不支持双向血缘关联，请迁移至 .trovelib 资源库"), severity: .warning)
            completion?(false)
            return
        }
        guard let lib = libHandle else {
            completion?(false)
            return
        }
        let jdir = journalDir
        let wq = writeQueue
        wq.async { [weak self] in
            let res = lib.runAction(
                name: "asset.link",
                params: [
                    "src_id": srcId,
                    "dst_id": dstId,
                    "link_kind": linkKind,
                ],
                dryRun: false,
                journalDir: jdir
            )
            let ok = FFIJSON.isSuccess(res)
            DispatchQueue.main.async {
                guard let self, self.libHandle === lib else {
                    completion?(false)
                    return
                }
                if ok {
                    self.loadPrimaryInspector(immediate: true)
                }
                completion?(ok)
            }
        }
    }

    // MARK: - v0.9.5 Workspace Scene Presets (`workflow_kv` + Eagle Legacy UserDefaults Fallback)

    static var builtInWorkspacePresets: [WorkspaceScenePreset] {
        [
            WorkspaceScenePreset(
                id: "builtin.darkroom_culling",
                name: TroveL10n.t("preset.v095.darkroom_culling", fallback: "暗房挑片"),
                icon: "camera.aperture",
                lens: WorkspaceLens.mixedWall.rawValue,
                layoutMode: "masonry",
                sort: "btime_desc",
                groupBy: GroupByMode.none.rawValue,
                showSidebar: false,
                showInspector: true,
                cardMetaMode: "minimal",
                builtIn: true,
                updatedAtMs: 5
            ),
            WorkspaceScenePreset(
                id: "builtin.video_rough_cut",
                name: TroveL10n.t("preset.v095.video_rough_cut", fallback: "视频粗剪"),
                icon: "film.stack",
                lens: WorkspaceLens.videoWall.rawValue,
                layoutMode: "masonry",
                sort: "duration_desc",
                groupBy: GroupByMode.none.rawValue,
                showSidebar: true,
                showInspector: true,
                cardMetaMode: "detailed",
                builtIn: true,
                updatedAtMs: 4
            ),
            WorkspaceScenePreset(
                id: "builtin.font_selection",
                name: TroveL10n.t("preset.v095.font_selection", fallback: "字体选型"),
                icon: "textformat.size",
                lens: WorkspaceLens.fontTryoutWall.rawValue,
                layoutMode: "grid",
                sort: "name_asc",
                groupBy: GroupByMode.none.rawValue,
                showSidebar: true,
                showInspector: true,
                cardMetaMode: "standard",
                builtIn: true,
                updatedAtMs: 3
            ),
            WorkspaceScenePreset(
                id: "builtin.sfx_audition",
                name: TroveL10n.t("preset.v095.sfx_audition", fallback: "音效听审"),
                icon: "waveform.path.ecg",
                lens: WorkspaceLens.audioStrip.rawValue,
                layoutMode: "list",
                sort: "duration_asc",
                groupBy: GroupByMode.none.rawValue,
                showSidebar: true,
                showInspector: true,
                cardMetaMode: "standard",
                builtIn: true,
                updatedAtMs: 2
            ),
            WorkspaceScenePreset(
                id: "builtin.minimal_gallery",
                name: TroveL10n.t("preset.v095.minimal_gallery", fallback: "极简画廊"),
                icon: "rectangle.inset.filled",
                lens: WorkspaceLens.mixedWall.rawValue,
                layoutMode: "justified",
                sort: "btime_desc",
                groupBy: GroupByMode.none.rawValue,
                showSidebar: false,
                showInspector: false,
                cardMetaMode: "minimal",
                builtIn: true,
                updatedAtMs: 1
            ),
        ]
    }

    private var workspacePresetsDefaultsKey: String {
        let key: String
        if !extendedMeta.currentLibraryKey.isEmpty {
            key = extendedMeta.currentLibraryKey
        } else if !libraryPath.isEmpty {
            key = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
        } else {
            key = "global"
        }
        return "trove.workspace.presets.\(key)"
    }

    private func loadLegacyUserDefaultsPresets() -> [WorkspaceScenePreset] {
        guard let data = UserDefaults.standard.data(forKey: workspacePresetsDefaultsKey),
              let decoded = try? JSONDecoder().decode([WorkspaceScenePreset].self, from: data)
        else { return [] }
        return decoded.filter { !$0.builtIn }
    }

    private func saveLegacyUserDefaultsPresets(_ customPresets: [WorkspaceScenePreset]) {
        guard shouldPersistUserPreferences else { return }
        if let data = try? JSONEncoder().encode(customPresets.filter { !$0.builtIn }) {
            UserDefaults.standard.set(data, forKey: workspacePresetsDefaultsKey)
        }
    }

    func loadWorkspacePresetsForCurrentLibrary() {
        let builtIns = Self.builtInWorkspacePresets
        var customById: [String: WorkspaceScenePreset] = [:]
        if let lib = libHandle, libraryKind != .eagleLegacy,
           let fetched = lib.getWorkspacePresets()
        {
            for p in fetched where !p.builtIn {
                customById[p.id] = p
            }
            if !isWritable {
                for p in loadLegacyUserDefaultsPresets() where !p.builtIn && customById[p.id] == nil {
                    customById[p.id] = p
                }
            }
        } else {
            for p in loadLegacyUserDefaultsPresets() where !p.builtIn {
                customById[p.id] = p
            }
        }
        let sortedCustom = customById.values.sorted { lhs, rhs in
            if lhs.updatedAtMs != rhs.updatedAtMs { return lhs.updatedAtMs > rhs.updatedAtMs }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        let merged = builtIns + sortedCustom
        if workspacePresets != merged {
            workspacePresets = merged
        }
    }

    private static func layoutModeWireString(_ mode: WallLayoutMode) -> String {
        switch mode {
        case .masonry: return "masonry"
        case .grid: return "grid"
        case .justified: return "justified"
        case .list: return "list"
        }
    }

    private static func parseLayoutModeWireString(_ raw: String) -> WallLayoutMode {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "grid", "1": return .grid
        case "justified", "2": return .justified
        case "list", "3": return .list
        default: return .masonry
        }
    }

    var currentCardMetaModeWireString: String {
        if !displayOptions.showName && !displayOptions.showDimensions && !displayOptions.showFileSize {
            return "minimal"
        }
        if displayOptions.showDimensions || displayOptions.showFileSize {
            return "detailed"
        }
        return "standard"
    }

    func applyWorkspacePreset(_ preset: WorkspaceScenePreset) {
        let targetLayout = Self.parseLayoutModeWireString(preset.layoutMode)
        let targetLens = WorkspaceLens(rawValue: preset.lens) ?? .autoAdaptive
        let targetGroupBy = GroupByMode(rawValue: preset.groupBy) ?? .none

        var nextOpts = displayOptions
        nextOpts.layoutMode = targetLayout
        nextOpts.groupBy = targetGroupBy
        switch preset.cardMetaMode.lowercased() {
        case "minimal":
            nextOpts.showName = false
            nextOpts.showDimensions = false
            nextOpts.showFileSize = false
        case "detailed":
            nextOpts.showName = true
            nextOpts.showDimensions = true
            nextOpts.showFileSize = true
        default:
            nextOpts.showName = true
            nextOpts.showDimensions = false
            nextOpts.showFileSize = false
        }
        displayOptions = nextOpts
        saveDisplayOptionsIfAllowed()

        // Parse sort string (`<field>_<asc|desc>`)
        let sortParts = preset.sort.split(separator: "_").map(String.init)
        if sortParts.count >= 2,
           let dir = SortDirection(rawValue: sortParts.last ?? ""),
           let field = SortField(rawValue: sortParts.dropLast().joined(separator: "_"))
        {
            videoShuffleSeed = nil
            watchSortOverride = nil
            sortField = field
            sortDirection = dir
        }

        if scope.isNonWallScope {
            setScope(.all, pushHistory: true)
        }

        let prevResolved = lensState.resolvedLens
        lensState.setLens(targetLens, for: scope, fallbackLayoutMode: targetLayout, persist: shouldPersistUserPreferences)
        releaseLensCachesIfExited(from: prevResolved, to: lensState.resolvedLens)

        workbench.sidebarVisible = preset.showSidebar
        inspector.isPresented = preset.showInspector
        activeWorkspacePresetId = preset.id

        recordNavigationStateSnapshot(captureScrollAnchor: true)
        runQueryAndLayout()
        showToast(TroveL10n.f("preset.v095.toast.applied", fallback: "已切换至工作台场景「%@」", preset.name))
    }

    @discardableResult
    func saveCurrentWorkspaceAsPreset(name: String, icon: String, showSidebar: Bool) -> WorkspaceScenePreset? {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return nil }
        let preset = WorkspaceScenePreset(
            id: "custom.\(UUID().uuidString.prefix(8).lowercased())",
            name: cleanName,
            icon: icon.isEmpty ? "square.grid.2x2" : icon,
            lens: lensState.resolvedLens.rawValue,
            layoutMode: Self.layoutModeWireString(layoutMode),
            sort: "\(sortField.rawValue)_\(sortDirection.rawValue)",
            groupBy: displayOptions.groupBy.rawValue,
            showSidebar: showSidebar,
            showInspector: showInspector,
            cardMetaMode: currentCardMetaModeWireString,
            builtIn: false,
            updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
        )

        let builtIns = Self.builtInWorkspacePresets
        var nextCustom = workspacePresets.filter { !$0.builtIn && $0.id != preset.id }
        nextCustom.insert(preset, at: 0)
        workspacePresets = builtIns + nextCustom
        activeWorkspacePresetId = preset.id

        if let lib = libHandle, libraryKind != .eagleLegacy, isWritable {
            writeQueue.async { [weak self] in
                let ok = lib.setWorkspacePreset(preset)
                if !ok {
                    DispatchQueue.main.async {
                        guard let self else { return }
                        var existing = self.loadLegacyUserDefaultsPresets().filter { $0.id != preset.id }
                        existing.insert(preset, at: 0)
                        self.saveLegacyUserDefaultsPresets(existing)
                    }
                }
            }
        } else {
            var existing = loadLegacyUserDefaultsPresets().filter { $0.id != preset.id }
            existing.insert(preset, at: 0)
            saveLegacyUserDefaultsPresets(existing)
        }
        showToast(TroveL10n.f("preset.v095.toast.saved", fallback: "已保存工作台场景「%@」", cleanName), severity: .success)
        return preset
    }

    @discardableResult
    func deleteWorkspacePreset(id: String) -> Bool {
        guard let target = workspacePresets.first(where: { $0.id == id }), !target.builtIn else {
            return false
        }
        workspacePresets.removeAll { $0.id == id }
        if activeWorkspacePresetId == id {
            activeWorkspacePresetId = nil
        }

        // Also purge any local UserDefaults fallback entry with the same ID.
        let remainingLocal = loadLegacyUserDefaultsPresets().filter { $0.id != id }
        saveLegacyUserDefaultsPresets(remainingLocal)

        if let lib = libHandle, libraryKind != .eagleLegacy, isWritable {
            writeQueue.async {
                _ = lib.deleteWorkspacePreset(id: id)
            }
        }
        showToast(TroveL10n.f("preset.v095.toast.deleted", fallback: "已删除自定义场景「%@」", target.name))
        return true
    }
}
