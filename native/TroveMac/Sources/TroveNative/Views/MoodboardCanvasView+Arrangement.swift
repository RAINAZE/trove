import AppKit
import SwiftUI

extension MoodboardCanvasView {
    // MARK: - Moodboard 2.0 Semantic Engine (Semantic Auto-Cluster into Frames & Centroid Reverse Search)

    nonisolated static func openExistingSemanticVecIndex(libraryPath: String, packId: String = AIModelManager.selectedSemanticId) -> TroveVecIndexHandle? {
        guard !libraryPath.isEmpty else { return nil }
        let dir = SemanticSearchEngine.cacheDirectory(for: URL(fileURLWithPath: libraryPath), packId: packId)
        let indexJSONURL = dir.appendingPathComponent("index.json")
        let headerURL = dir.appendingPathComponent("header.bin")
        let fm = FileManager.default
        guard fm.fileExists(atPath: indexJSONURL.path),
              fm.fileExists(atPath: headerURL.path),
              let data = try? Data(contentsOf: indexJSONURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dimNum = obj["dim"] as? NSNumber
        else { return nil }
        let dim = dimNum.intValue
        guard dim > 0, let vec = TroveVecIndexHandle(indexDir: dir.path, dim: UInt32(dim)) else {
            return nil
        }
        guard (vec.stats()?.aliveCount ?? 0) > 0 else { return nil }
        return vec
    }

    func findSimilarFromBoardCentroid(board: MoodboardDoc, selectedOnly: Bool, source: [MoodboardNode]? = nil, fill: Bool = false) {
        guard let lib = appState.libHandle, !appState.libraryPath.isEmpty else { return }

        let vault = appState.privacyVault.stateRevision
        let sourceNodes: [MoodboardNode] = source ?? (selectedOnly
            ? selectedNodes
            : MoodboardNodeCacheBuilder.canvasNodes(for: board, appState: appState))
        let visualIds: [String] = sourceNodes.compactMap { node in
            guard (node.kind == .image || node.kind == .pageExcerpt),
                  !node.itemId.isEmpty,
                  !appState.isItemHiddenInLockedVault(itemId: node.itemId)
            else { return nil }
            return node.itemId
        }
        var uniqueIds: [String] = []
        var seen = Set<String>()
        for id in visualIds where seen.insert(id).inserted {
            uniqueIds.append(id)
        }
        guard !uniqueIds.isEmpty else {
            appState.showToast(
                TroveL10n.t("moodboard.v095.centroid.no_items", fallback: "未找到可用于质心反查的图片素材"),
                severity: .info
            )
            return
        }

        let terms: [TroveVecRecipeTerm] = uniqueIds.map {
            TroveVecRecipeTerm(itemUid: TroveLibraryHandle.itemUid(forId: $0), weight: 1.0)
        }
        let libPath = appState.libraryPath
        let boardName = board.name
        let refCount = uniqueIds.count

        isSemanticWorkbenchBusy = true
        semanticWorkbenchTask?.cancel()
        semanticWorkbenchTask = Task.detached(priority: .userInitiated) {
            guard let vec = Self.openExistingSemanticVecIndex(libraryPath: libPath) else {
                await MainActor.run {
                    guard !Task.isCancelled, self.appState.libHandle === lib else { return }
                    self.isSemanticWorkbenchBusy = false
                    self.appState.showToast(
                        TroveL10n.t("moodboard.v095.semantic.index_missing", fallback: "请先在「智能中心」建立语义索引"),
                        severity: .warning,
                        viewActionTitle: TroveL10n.t("quickjump.cmd.aistudio", fallback: "智能中心")
                    ) {
                        self.appState.openAIStudio(tab: .overview)
                    }
                }
                return
            }

            if Task.isCancelled { return }
            let searchRes = vec.recipeSearch(
                terms: terms,
                textVec: nil,
                textWeight: 0.0,
                excludeTermUids: true,
                topK: 80
            )
            if Task.isCancelled { return }

            guard !searchRes.hits.isEmpty else {
                await MainActor.run {
                    guard !Task.isCancelled, self.appState.libHandle === lib else { return }
                    self.isSemanticWorkbenchBusy = false
                    self.appState.showToast(
                        TroveL10n.t("moodboard.v095.centroid.no_hits", fallback: "未检索到与当前画板语义相近的其他素材（请确认这些素材已完成语义索引）"),
                        severity: .info
                    )
                }
                return
            }

            // Map hit UIDs -> itemId off-main
            let allIds = lib.allItemIds()
            let targetUids = Set(searchRes.hits.map(\.itemUid))
            var uidToId: [UInt64: String] = [:]
            uidToId.reserveCapacity(targetUids.count)
            for iid in allIds {
                let u = TroveLibraryHandle.itemUid(forId: iid)
                if targetUids.contains(u) {
                    uidToId[u] = iid
                    if uidToId.count == targetUids.count { break }
                }
            }
            let resolvedHits: [(id: String, score: Float)] = searchRes.hits.compactMap { hit in
                guard let iid = uidToId[hit.itemUid] else { return nil }
                return (iid, hit.score)
            }

            await MainActor.run {
                guard !Task.isCancelled, self.appState.libHandle === lib else { return }
                self.isSemanticWorkbenchBusy = false
                guard self.activeBoard == board, self.appState.privacyVault.stateRevision == vault else { return }

                // Strictly filter locked Private Vault items while preserving SigLIP 2 similarity rank order
                var scoreMap: [String: Float] = [:]
                var whitelist: [String] = []
                var seenIds = Set<String>()
                for entry in resolvedHits {
                    if self.appState.isItemHiddenInLockedVault(itemId: entry.id) { continue }
                    scoreMap[entry.id] = entry.score
                    if seenIds.insert(entry.id).inserted {
                        whitelist.append(entry.id)
                    }
                }

                guard !whitelist.isEmpty else {
                    self.appState.showToast(
                        TroveL10n.t("moodboard.v095.centroid.no_hits", fallback: "未检索到与当前画板语义相近的其他素材"),
                        severity: .info
                    )
                    return
                }

                if fill {
                    let existing = Set(board.items.map(\.itemId))
                    let hits = whitelist.filter { !existing.contains($0) && self.appState.usableAsset($0) }
                    self.backfill = BoardBackfill(boardID: board.id, ids: hits, libraryPath: self.appState.libraryPath)
                    return
                }
                self.appState.semanticScoreById = scoreMap
                self.appState.activeWhitelistIds = whitelist
                self.appState.activeSimilarityBanner = selectedOnly
                    ? TroveL10n.f("moodboard.v095.centroid.banner_selection", fallback: "画板选区质心反查（%d 项参考 → %d 项全库同类）", refCount, whitelist.count)
                    : TroveL10n.f("moodboard.v095.centroid.banner_board", fallback: "情绪板「%@」质心反查（%d 项全库同类）", boardName, whitelist.count)
                self.appState.activateRelevanceSort()
                self.appState.setScope(.all, pushHistory: true)
                self.appState.runQueryAndLayout()
                self.appState.recordNavigationStateSnapshot(captureScrollAnchor: true)
            }
        }
    }

    // MARK: - Hue × Lightness Auto Layout

    func arrangeByColorTone(board: MoodboardDoc) {
        let candidates = MoodboardNodeCacheBuilder.canvasNodes(for: board, appState: appState)
            .filter { $0.kind == .image && $0.canMove }
        let visibleIDs = Set(candidates.map(\.id))
        colorArrangeTask?.cancel()
        colorArrangeTask = Task { @MainActor in
            do {
                let colors = try await appState.boardColors(ids: candidates.map(\.itemId))
                guard activeBoard == board, appState.guardWritableForLibraryMutation() else { return }
                var updated = board
                var resolvedColors: [String: (Double, Double, Double)] = [:]
                for node in candidates {
                    guard let hex = colors.primary[node.itemId],
                          let rgb = Int(hex.dropFirst(), radix: 16) else { continue }
                    resolvedColors[node.id] = Self.rgbToColorSpace(r: rgb >> 16, g: (rgb >> 8) & 255, b: rgb & 255)
                }
                struct ColorEntry {
                    let idx: Int
                    let okL: Double
                    let okC: Double
                    let okH: Double
                }

                var chromatic: [ColorEntry] = []
                var achromatic: [ColorEntry] = []
                var uncolored: [Int] = []

                for i in updated.items.indices {
                    guard visibleIDs.contains(updated.items[i].id) else { continue }
                    if let (l, c, h) = resolvedColors[updated.items[i].id] {
                        let entry = ColorEntry(idx: i, okL: l, okC: c, okH: h)
                        if c >= 0.028 { chromatic.append(entry) } else { achromatic.append(entry) }
                    } else {
                        uncolored.append(i)
                    }
                }

                let originX: Double = 60.0
                let originY: Double = 84.0
                let gap: Double = 18.0
                var cursorX: Double = originX
                var maxColoredBottom: Double = originY

                if !chromatic.isEmpty {
                    chromatic.sort {
                        if abs($0.okH - $1.okH) > 0.001 { return $0.okH < $1.okH }
                        return $0.okL > $1.okL
                    }
                    let total = chromatic.count
                    let colCount = min(total, max(1, min(8, Int(ceil(sqrt(Double(total) * 1.35))))))
                    let basePerCol = total / colCount
                    let extraCols = total % colCount
                    var start = 0
                    for col in 0..<colCount {
                        let count = basePerCol + (col < extraCols ? 1 : 0)
                        guard count > 0 else { continue }
                        var slice = Array(chromatic[start..<(start + count)])
                        start += count
                        slice.sort { $0.okL > $1.okL }
                        var curY = originY
                        var colMaxW: Double = 0.0
                        for entry in slice {
                            let w = max(60.0, updated.items[entry.idx].w)
                            let h = max(60.0, updated.items[entry.idx].h)
                            updated.items[entry.idx].x = cursorX
                            updated.items[entry.idx].y = curY
                            updated.items[entry.idx].rotation = 0
                            colMaxW = max(colMaxW, w)
                            curY += h + gap
                        }
                        maxColoredBottom = max(maxColoredBottom, curY)
                        cursorX += colMaxW + gap
                    }
                }

                if !achromatic.isEmpty {
                    achromatic.sort { $0.okL > $1.okL }
                    let grayTargetPerCol = chromatic.isEmpty
                        ? max(1, Int(ceil(sqrt(Double(achromatic.count) / 1.35))))
                        : max(3, Int(ceil(Double(chromatic.count) / Double(max(1, min(8, Int(ceil(sqrt(Double(chromatic.count) * 1.35)))))))))
                    var offset = 0
                    while offset < achromatic.count {
                        let end = min(achromatic.count, offset + grayTargetPerCol)
                        var curY = originY
                        var colMaxW: Double = 0.0
                        for k in offset..<end {
                            let i = achromatic[k].idx
                            let w = max(60.0, updated.items[i].w)
                            let h = max(60.0, updated.items[i].h)
                            updated.items[i].x = cursorX
                            updated.items[i].y = curY
                            updated.items[i].rotation = 0
                            colMaxW = max(colMaxW, w)
                            curY += h + gap
                        }
                        maxColoredBottom = max(maxColoredBottom, curY)
                        cursorX += colMaxW + gap
                        offset = end
                    }
                }

                if !uncolored.isEmpty {
                    let rowWrapWidth = max(1200.0, cursorX - originX)
                    var curX = originX
                    var curY = maxColoredBottom > originY ? (maxColoredBottom + gap) : originY
                    var rowMaxH: Double = 0.0
                    for i in uncolored {
                        let w = max(60.0, updated.items[i].w)
                        let h = max(60.0, updated.items[i].h)
                        if curX > originX && (curX - originX + w) > rowWrapWidth {
                            curX = originX
                            curY += rowMaxH + gap
                            rowMaxH = 0.0
                        }
                        updated.items[i].x = curX
                        updated.items[i].y = curY
                        updated.items[i].rotation = 0
                        curX += w + gap
                        rowMaxH = max(rowMaxH, h)
                    }
                }

                guard saveBoardEdit(updated, label: TroveL10n.t("moodboard.s2.undo.arrange_color", fallback: "按色调排布")) else { return }
                fitReferenceBoard(updated)
                appState.showToast(TroveL10n.t("moodboard.s2.toast.arranged_color", fallback: "已按色相与明度无重叠排布画板图片"))
            } catch is CancellationError { return }
            catch { appState.showToast(error.localizedDescription, severity: .error) }
        }
    }

    private nonisolated static func rgbToColorSpace(r: Int, g: Int, b: Int) -> (Double, Double, Double) {
        func lin(_ c: Int) -> Double {
            let x = Double(max(0, min(255, c))) / 255.0
            return x <= 0.04045 ? (x / 12.92) : pow((x + 0.055) / 1.055, 2.4)
        }
        let lr = lin(r), lg = lin(g), lb = lin(b)
        let l = cbrt(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
        let m = cbrt(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
        let s = cbrt(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)
        let okL = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        let okA = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        let okB = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        let c = sqrt(okA * okA + okB * okB)
        var h = atan2(okB, okA) * 180.0 / .pi
        if h < 0 { h += 360.0 }
        return (okL, c, h)
    }
}
