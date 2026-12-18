import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension MoodboardCanvasView {
    // MARK: - Drag-in Drop & ⌘V Paste (Zero MainActor Scans, Zero Sleep Polling)

    func handleDrop(providers: [NSItemProvider], board: MoodboardDoc, viewportSize: CGSize) -> Bool {
        guard !providers.isEmpty else { return false }
        guard appState.guardWritableForLibraryMutation() else { return false }
        guard let lib = appState.libHandle else { return false }
        let boardId = board.id
        if providers.contains(where: AssetDrop.hasItemID) {
            return AssetDrop.receive(providers, in: appState) { ids in
                placeAssets(ids, on: boardId, label: TroveL10n.t("moodboard.undo.drop", fallback: "拖入素材"))
            }
        }
        let libPath = appState.libraryPath
        let isApplePhotos = appState.isApplePhotosLibrary
        let isInPlace = appState.isInPlaceLibrary

        Task { @MainActor in
            var directItemIds: [String] = []
            var seenDirect = Set<String>()
            var fileURLs: [URL] = []

            for p in providers {
                if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    if let url = await loadFileURL(from: p) {
                        if let apLocalId = ApplePhotosURI.localIdentifier(fromURL: url) {
                            let apId = ApplePhotosURI.deterministicAssetId(forLocalIdentifier: apLocalId)
                            if appState.itemIndex(forItemId: apId) != nil, seenDirect.insert(apId).inserted {
                                directItemIds.append(apId)
                                continue
                            }
                        }
                        if url.isFileURL {
                            fileURLs.append(url)
                        }
                    }
                } else if p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    if let text = await loadPlainText(from: p) {
                        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if appState.itemIndex(forItemId: clean) != nil, seenDirect.insert(clean).inserted {
                            directItemIds.append(clean)
                        }
                    }
                }
            }

            guard appState.libHandle === lib else { return }

            // Resolve existing library files off-MainActor via indexed stem lookup (zero MainActor O(500k) scans!)
            let resolution: (matchedIds: [String], externalURLs: [URL])
            if !fileURLs.isEmpty {
                resolution = await FloatingMoodboardController.resolveExistingLibraryItemIds(
                    for: fileURLs,
                    libraryPath: libPath,
                    lib: lib
                )
            } else {
                resolution = ([], [])
            }

            guard appState.libHandle === lib, !appState.privacyVault.isPrivacyShieldActive else { return }
            guard AssetDrop.validateResolution(resolution, in: appState) else { return }
            let matched = directItemIds + resolution.matchedIds.filter { !seenDirect.contains($0) }
            let externalURLs = resolution.externalURLs
            guard !externalURLs.isEmpty else {
                placeAssets(matched, on: boardId, label: TroveL10n.t("moodboard.undo.drop", fallback: "拖入素材"))
                return
            }

            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return
            }
            if isApplePhotos {
                placeAssets(matched, on: boardId, label: TroveL10n.t("moodboard.undo.drop", fallback: "拖入素材"))
                appState.showToast(TroveL10n.t("moodboard.apple_photos_no_external", fallback: "Apple 照片实时挂载库不支持导入外部磁盘文件，请直接拖入当前库内素材"), severity: .warning)
                return
            }

            // Await import completion directly and place summary.importedIds onto the board (zero 650ms sleep!)
            let summary: ImportJobSummary
            if isInPlace {
                summary = await appState.importExternalURLsIntoInPlace(
                    externalURLs,
                    targetFolderId: nil,
                    preserveFolderStructure: false,
                    reason: TroveL10n.t("moodboard.drop.import_reason", fallback: "拖入情绪板"),
                    showToastOnComplete: false
                )
            } else {
                summary = await appState.importController.importURLs(
                    externalURLs,
                    appState: appState,
                    preserveFolderStructure: false,
                    skipDuplicates: true,
                    showToastOnComplete: false
                )
            }

            guard appState.libHandle === lib, !appState.privacyVault.isPrivacyShieldActive else { return }
            if let error = summary.errors.first {
                appState.showToast(error, severity: .warning)
            } else if summary.importedIds.isEmpty && matched.isEmpty {
                appState.showToast(ImportPipelineController.formatSummaryToast(summary))
            }
            placeAssets(matched + summary.importedIds, on: boardId, label: TroveL10n.t("moodboard.undo.drop_external", fallback: "拖入外部素材"))
        }
        return true
    }

    func pasteOntoBoard(_ board: MoodboardDoc) {
        guard appState.guardWritableForLibraryMutation() else { return }
        let pb = NSPasteboard.general
        // 1. Check Trove internal copied item IDs first
        let copiedIds = (pb.pasteboardItems ?? []).compactMap { $0.string(forType: ClipboardService.itemIdType) }
        if !copiedIds.isEmpty {
            guard copiedIds.allSatisfy({ appState.itemIndex(forItemId: $0) != nil }) else {
                AssetDrop.reportIncomplete(in: appState)
                return
            }
            placeAssets(copiedIds, on: board.id, label: TroveL10n.t("moodboard.undo.paste", fallback: "粘贴素材"))
            return
        }

        // 2. Check plain text without image/file -> create sticky note
        let hasFileOrImage = pb.canReadObject(forClasses: [NSURL.self, NSImage.self], options: nil)
        if !hasFileOrImage, let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            var updated = board
            let center = viewportCanvasCenter()
            let maxZ = (updated.items.map(\.zIndex).max() ?? 0) + 1
            let note = MoodboardNode(
                id: "n_\(UUID().uuidString.prefix(8))",
                itemId: "",
                x: Double(center.x),
                y: Double(center.y),
                w: 240,
                h: 160,
                zIndex: maxZ,
                note: text,
                kind: .note,
                aspectLocked: false,
                colorHex: "#FEF08A",
                title: TroveL10n.t("moodboard.paste_note_title", fallback: "粘贴便签")
            )
            updated.items.append(note)
            guard saveBoardEdit(updated, label: TroveL10n.t("moodboard.undo.paste_note", fallback: "粘贴便签")) else { return }
            selectedNodeIds = [note.id]
            appState.showToast(TroveL10n.t("moodboard.toast.pasted_note", fallback: "已粘贴文本为画板便签"))
            return
        }

        // Use this import's receipt. Other windows and watchers can add files concurrently.
        let boardId = board.id
        guard let lib = appState.libHandle else { return }
        Task { @MainActor in
            guard appState.libHandle === lib else { return }
            let result = await ClipboardService.paste(into: appState, pasteboard: pb, showToast: false)
            guard appState.libHandle === lib, !appState.privacyVault.isPrivacyShieldActive else { return }
            if !result.importedIds.isEmpty {
                placeAssets(result.importedIds, on: boardId, label: TroveL10n.t("moodboard.undo.paste_import", fallback: "粘贴并导入素材"))
            } else if let message = result.message {
                appState.showToast(message)
            }
        }
    }

    func selectAllNodes(in board: MoodboardDoc) {
        let allIds = Set(MoodboardNodeCacheBuilder.canvasNodes(for: board, appState: appState).filter { !$0.locked }.map(\.id))
        guard !allIds.isEmpty else { return }
        selectedNodeIds = allIds
    }

    func duplicateSelectedNodes(in board: MoodboardDoc) {
        guard appState.guardWritableForLibraryMutation() else { return }
        let sources = board.items.filter { selectedNodeIds.contains($0.id) }
        guard !sources.isEmpty else { return }
        var updated = board
        var maxZ = (updated.items.map(\.zIndex).max() ?? 0) + 1
        var newIds: Set<String> = []
        for src in sources {
            var copy = src
            copy.id = "n_\(UUID().uuidString.prefix(8))"
            copy.x += 24.0
            copy.y += 24.0
            copy.locked = false
            copy.positionLocked = false
            if copy.kind != .frame {
                copy.zIndex = maxZ
                maxZ += 1
            }
            updated.items.append(copy)
            newIds.insert(copy.id)
        }
        guard saveBoardEdit(updated, label: TroveL10n.t("moodboard.undo.duplicate_nodes", fallback: "复制节点")) else { return }
        selectedNodeIds = newIds
    }

    func nudgeSelectedNodes(in board: MoodboardDoc, dx: Double, dy: Double) {
        guard appState.guardWritableForLibraryMutation() else { return }
        let moving = effectiveMovingNodeIds(board: board, baseSelection: selectedNodeIds)
        guard !moving.isEmpty else { return }
        var updated = board
        var movedAny = false
        for i in updated.items.indices {
            if moving.contains(updated.items[i].id) && updated.items[i].canMove {
                updated.items[i].x += dx
                updated.items[i].y += dy
                movedAny = true
            }
        }
        guard movedAny else { return }
        saveBoardEdit(updated, label: TroveL10n.t("moodboard.undo.nudge", fallback: "微调节点位置"))
    }

    private func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    cont.resume(returning: url)
                } else if let url = item as? URL {
                    cont.resume(returning: url)
                } else if let str = item as? String, let url = URL(string: str) {
                    cont.resume(returning: url)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    private func loadPlainText(from provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                if let str = item as? String {
                    cont.resume(returning: str)
                } else if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
                    cont.resume(returning: str)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }
}
