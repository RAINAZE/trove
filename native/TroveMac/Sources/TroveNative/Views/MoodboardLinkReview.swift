import SwiftUI

struct MoodboardLinkReview: Identifiable {
    enum Purpose { case check, png, pdf }
    let id = UUID()
    let boardID: String
    let missing: [MoodboardNode]
    let purpose: Purpose
}

struct MoodboardLinkReviewView: View {
    @ObservedObject var appState: AppState
    let review: MoodboardLinkReview
    let locate: (MoodboardNode) -> Void
    let replace: (MoodboardNode, String) -> Void
    let close: () -> Void
    let allowBlanks: () -> Void

    private struct Candidate: Identifiable {
        let id: String
        let title: String
        let path: String
    }
    @ViewState private var replacement: MoodboardNode?
    @ViewState private var query = ""
    @ViewState private var candidates: [Candidate] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let node = replacement {
                Text(TroveL10n.t("delivery.board.change", fallback: "选择替换图片")).font(.title2.bold())
                TextField(TroveL10n.t("delivery.board.find", fallback: "搜索当前库中的图片"), text: $query).textFieldStyle(.roundedBorder)
                List(candidates) { candidate in
                    if !appState.isItemHiddenInLockedVault(itemId: candidate.id) {
                        HStack {
                            AsyncItemThumbnailView(itemId: candidate.id, path: candidate.path, maxPixel: 96)
                                .frame(width: 46, height: 46).clipShape(RoundedRectangle(cornerRadius: 6))
                            Text(candidate.title).lineLimit(1)
                            Spacer()
                            Button(TroveL10n.t("delivery.board.replace", fallback: "替换引用")) { replace(node, candidate.id) }
                        }
                    }
                }
                .task(id: query) { await search() }
                Button(TroveL10n.t("common.cancel", fallback: "取消")) { replacement = nil }.keyboardShortcut(.cancelAction)
            } else {
                Text(TroveL10n.t("delivery.board.review", fallback: "处理缺失图片")).font(.title2.bold())
                Text(TroveL10n.f("delivery.board.missing", fallback: "%d 处图片引用不可用，未写入文件。", review.missing.count)).font(.headline)
                Text(TroveL10n.t("delivery.board.intro", fallback: "定位卡片，或从当前资源库选择替换图片。替换会保留位置、注释和连线。")).foregroundStyle(.secondary)
                List(review.missing) { node in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(node.title.isEmpty ? TroveL10n.f("delivery.board.id", fallback: "卡片 %@", node.id) : node.title).lineLimit(1)
                            Text(node.itemId).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Button(TroveL10n.t("delivery.board.locate", fallback: "定位")) { locate(node) }
                        Button(TroveL10n.t("delivery.board.replace", fallback: "替换引用")) { replacement = node }
                            .disabled(node.locked || !appState.isWritable)
                            .help(node.locked ? TroveL10n.t("delivery.board.locked", fallback: "先解锁卡片，再替换图片。") : (appState.isWritable ? TroveL10n.t("delivery.board.change", fallback: "选择替换图片") : appState.readOnlyReasonMessage))
                    }
                    .padding(.vertical, 6)
                }
                Text(TroveL10n.t("delivery.board.note", fallback: "空白占位卡和文字卡不计入缺失图片。")).font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(TroveL10n.t("delivery.board.return", fallback: "返回画板"), action: close).keyboardShortcut(.cancelAction)
                    Spacer()
                    if review.purpose != .check {
                        Button(TroveL10n.f("delivery.board.allow", fallback: "保留 %d 个空位并导出…", review.missing.count), action: allowBlanks)
                    }
                }
            }
        }.padding(20).frame(width: 600, height: 450)
    }

    private func search() async {
        guard let lib = appState.libHandle else { return }
        let hidden = appState.privacyVault.hiddenFolderIds(folderTree: appState.folderTree, libraryKey: appState.currentVaultLibraryKey)
        let clause = appState.vaultExclusionQueryClause(hiddenIds: hidden)
        let term = ["domain:visual_image", query, clause].joined(separator: " ")
        let result = await Task.detached(priority: .userInitiated) { () -> [Candidate] in
            guard let q = lib.runQueryV2(q: term) else { return [] }
            return (0..<min(q.total, 80)).compactMap { pos in
                guard let idx = q.itemIdx(at: pos), let brief = lib.itemBrief(itemIdx: idx),
                      hidden.isDisjoint(with: brief.folders),
                      let path = lib.originalPath(itemIdx: idx), DeliveryManifest.readable(path),
                      !ICloudPlatformService.isDataless(path: path) else { return nil }
                return Candidate(id: brief.id, title: brief.name, path: lib.thumbPath(itemIdx: idx) ?? path)
            }
        }.value
        guard !Task.isCancelled, appState.libHandle === lib else { return }
        candidates = result
    }
}
