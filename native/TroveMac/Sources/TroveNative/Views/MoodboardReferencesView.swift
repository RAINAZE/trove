import AppKit
import SwiftUI

extension MoodboardCanvasView {
    func referencePanel(board: MoodboardDoc, paths: [String: MoodboardResolvedImagePaths]) -> some View {
        MoodboardReferencesView(state: appState, board: board, selection: selectedNodeIds, paths: paths,
            startSemantic: startSemanticPreview, locate: locateNode, save: { updated, label in
                guard activeBoard == board, appState.guardWritableForLibraryMutation(),
                      saveBoardEdit(updated, label: label) else { return false }
                fitReferenceBoard(updated)
                return true
            }, search: { nodes, fill in
                findSimilarFromBoardCentroid(board: board, selectedOnly: true, source: nodes, fill: fill)
            }, select: { ids in
                selectedNodeIds = ids
            }, insert: addReferenceAssets)
    }

    func addReferenceAssets(_ boardID: String, _ ids: [String]) -> Bool {
        guard activeBoard.id == boardID, appState.guardWritableForLibraryMutation() else { return false }
        var board = activeBoard
        var existing = Set(board.items.map(\.itemId))
        let origin = board.items.map { $0.y + $0.h }.max().map { $0 + 36 } ?? 40
        let topZ = (board.items.map(\.zIndex).max() ?? 0) + 1
        var added = Set<String>()
        for id in ids where existing.insert(id).inserted && appState.usableAsset(id) {
            let node = MoodboardNode(id: "n_" + UUID().uuidString, itemId: id,
                x: 40 + Double(added.count % 5) * 220, y: origin + Double(added.count / 5) * 220,
                w: 200, h: 200, zIndex: topZ + added.count)
            board.items.append(node)
            added.insert(node.id)
        }
        guard !added.isEmpty else {
            appState.showToast(ReferenceText.t("noNew"), severity: .info)
            return false
        }
        guard saveBoardEdit(board, label: ReferenceText.t("addRefs")) else { return false }
        selectedNodeIds = added
        fitReferenceBoard(board)
        return true
    }
}

struct BoardAnnotationPins: View {
    let annotations: [MoodboardAnnotation]
    var body: some View {
        if !annotations.isEmpty {
            GeometryReader { bounds in
                ForEach(Array(annotations.enumerated()), id: \.element.id) { offset, pin in
                    Text(String(offset + 1))
                        .font(.caption2.bold()).foregroundStyle(.white)
                        .frame(width: 19, height: 19)
                        .background(Color.accentColor, in: Circle())
                        .overlay(Circle().stroke(.white, lineWidth: 1))
                        .position(x: bounds.size.width * pin.x, y: bounds.size.height * pin.y)
                        .accessibilityLabel(pin.text)
                }
            }
            .allowsHitTesting(false)
        }
    }
}

private struct MoodboardReferencesView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var vault = PrivacyVaultController.shared
    let board: MoodboardDoc
    let selection: Set<String>
    let paths: [String: MoodboardResolvedImagePaths]
    let startSemantic: Bool
    let locate: (MoodboardNode) -> Void
    let save: (MoodboardDoc, String) -> Bool
    let search: ([MoodboardNode], Bool) -> Void
    let select: (Set<String>) -> Void
    let insert: (String, [String]) -> Bool
    @Environment(\.dismiss) private var dismiss
    @ViewState private var area = "all"
    @ViewState private var arrangement = BoardArrangement.original
    @ViewState private var name = ""
    @ViewState private var palette = [String]()
    @ViewState private var pinNode: String?
    @ViewState private var pinPoint = CGPoint(x: 0.5, y: 0.5)
    @ViewState private var comment = ""
    @ViewState private var errorText: String?
    @ViewState private var clusterPreview: BoardSemanticPreview?
    @ViewState private var clusterRevision: UInt64?
    @ViewState private var clusterMessage = ""

    private var t: (String) -> String { ReferenceText.t }

    var body: some View {
        let visible = MoodboardNodeCacheBuilder.sortedVisibleNodes(for: board, appState: state)
        let frames = BoardSections.ordered(visible)
        let frame = frames.first { $0.id == area }
        let nodes = BoardReferenceArea.visualNodes(in: BoardSections.projected(visible), selected: selection, section: area)
        let ids = OrderedAssetSet(nodes.map(\.itemId)).ids
        let preview = arrangement == .semantic ? (clusterPreview?.nodes ?? nodes) : arrangement.preview(nodes)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(t("panel")).font(.title3.bold())
                Spacer()
                Picker(t("scope"), selection: $area) {
                    Text(t("all")).tag("all")
                    if !selection.isEmpty { Text(t("selection")).tag("selection") }
                    ForEach(frames) { section in
                        Text((section.collapsed ? "▸ " : "") + (section.title.isEmpty ? section.id : section.title)).tag(section.id)
                    }
                }.frame(width: 260)
                Button(t("close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let frame { sectionNavigation(frame, frames: frames) }
            Divider()
            HStack(alignment: .top, spacing: 18) {
                VStack(spacing: 12) {
                    Picker(t("layout"), selection: $arrangement) {
                        ForEach(BoardArrangement.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden()
                    if arrangement == .semantic {
                        Text(clusterMessage).font(.caption).foregroundStyle(.secondary)
                    }
                    previewArea(preview)
                    HStack {
                        Text(t("pinHint")).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(t("apply")) {
                            let byID = Dictionary(uniqueKeysWithValues: preview.map { ($0.id, $0) })
                            var updated = board
                            if arrangement == .semantic {
                                guard let clusterPreview, clusterRevision == state.libHandle?.rev else {
                                    errorText = t("clusterChanged")
                                    return
                                }
                                updated = clusterPreview.applying(to: board, creatingFrames: area == "all")
                            } else {
                                updated.items = updated.items.map { byID[$0.id] ?? $0 }
                            }
                            if let frame {
                                updated = BoardReferenceArea.setSection(frame.title, wrapping: preview, in: updated, frameID: frame.id)
                            }
                            commit(updated, label: t("layout"))
                        }
                        .disabled(!state.isWritable || (arrangement == .semantic && clusterPreview == nil) || arrangement == .original || !nodes.contains(where: \.canMove) || frame?.canMove == false)
                    }
                    annotations(nodes)
                }
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        sectionTools(nodes: nodes, ids: ids, frame: frame)
                        Divider()
                        paletteTools(nodes)
                        Divider()
                        searchTools(nodes)
                        Divider()
                        projectTools()
                        BoardDeliveryHistory(app: state, boardID: board.id, ids: ids) { assets in
                            let matches = nodes.filter { assets.contains($0.itemId) }
                            select(Set(matches.map(\.id)))
                            dismiss()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 8)
                }.frame(width: 246)
            }
            if let errorText { Text(errorText).font(.caption).foregroundStyle(.red) }
        }
        .padding(22).frame(width: 872, height: 600)
        .onAppear {
            if startSemantic {
                arrangement = .semantic
                name = board.name
            } else if selection.count == 1, let section = frames.first(where: { selection.contains($0.id) }) {
                area = section.id
                name = section.title
            } else {
                area = selection.isEmpty ? "all" : "selection"
                name = selection.isEmpty ? board.name : ""
            }
        }
        .troveOnChange(of: area) { _, value in
            clusterPreview = nil
            pinNode = nil
            comment = ""
            arrangement = .original
            errorText = nil
            name = frames.first(where: { $0.id == value })?.title ?? (value == "all" ? board.name : "")
        }
        .troveOnChange(of: vault.stateRevision) { _, _ in dismiss() }
        .troveOnChange(of: state.libraryPath) { _, _ in dismiss() }
        .task(id: arrangement.rawValue + "|" + area + "|" + state.aiModels.activeSemanticPackId) {
            clusterPreview = nil
            if arrangement == .semantic { await prepareClusters(nodes) }
        }
        .task(id: ids) {
            palette = []
            guard !ids.isEmpty else { return }
            do { palette = try await state.boardColors(ids: ids).palette }
            catch is CancellationError { return }
            catch { errorText = error.localizedDescription }
        }
    }

    private func sectionNavigation(_ frame: MoodboardNode, frames: [MoodboardNode]) -> some View {
        let i = frames.firstIndex { $0.id == frame.id } ?? 0
        return HStack {
            Text("\(i + 1) / \(frames.count)").monospacedDigit()
            Button(t("locate")) { locate(frame); dismiss() }
            Spacer()
            Button(t(frame.collapsed ? "expand" : "fold")) {
                guard let index = board.items.firstIndex(where: { $0.id == frame.id }) else { return }
                var updated = board
                updated.items[index].collapsed.toggle()
                commit(updated, label: t(frame.collapsed ? "expand" : "fold"))
            }.disabled(!state.isWritable || frame.locked)
            ForEach([-1, 1], id: \.self) { step in
                Button(t(step < 0 ? "earlier" : "later")) {
                    let updated = BoardSections.moved(frame, by: step, in: board)
                    if updated != board { commit(updated, label: t("sectionOrder")) }
                }
                .disabled(!state.isWritable || !frame.canMove || !frames.indices.contains(i + step) || !frames[i + step].canMove)
            }
        }
    }

    @MainActor private func prepareClusters(_ nodes: [MoodboardNode]) async {
        guard let lib = state.libHandle else { return }
        let map = state.itemIndexMap(for: lib)
        let requested = OrderedAssetSet(nodes.filter(\.canMove).map(\.itemId)).ids.compactMap { map[$0] }
        let blocked = state.restrictedAIFolderIds()
        let entries = state.semanticEngine.scopeEntries()
        let libraryPath = state.libraryPath
        let revision = lib.rev
        let model = state.aiModels.activeSemanticPackId
        let privacy = state.privacyVault.stateRevision
        clusterMessage = t("clustering")
        do {
            let result = try await Task.detached(priority: .userInitiated) { () throws -> BoardSemanticPreview? in
                var uids = [UInt64]()
                let size = SelectionPageRequest.pageSize
                for start in stride(from: 0, to: requested.count, by: size) {
                    try Task.checkCancellation()
                    let indices = Array(requested[start..<min(start + size, requested.count)])
                    let page = SemanticCoverage.Page(revision: revision, indices: indices, hidden: [], ai_scope: blocked)
                    let rows: [SemanticCandidate] = try lib.readWorkflow("selection", payload: page)
                    uids += rows.filter { $0.isCurrent(in: entries) }.map { TroveLibraryHandle.itemUid(forId: $0.id) }
                }
                guard uids.count >= 2,
                      let index = MoodboardCanvasView.openExistingSemanticVecIndex(libraryPath: libraryPath, packId: model)
                else { throw WorkflowReadFailure(message: ReferenceText.t("needVectors")) }
                let clusters = index.clusterUids(uids, threshold: 0.68, maxClusters: 10).clusters
                return BoardSemanticPreview.arrange(nodes, clusters: clusters)
            }.value
            guard !Task.isCancelled, state.libHandle === lib, state.privacyVault.stateRevision == privacy,
                  state.aiModels.activeSemanticPackId == model else { return }
            guard lib.rev == revision else { clusterMessage = t("clusterChanged"); return }
            clusterRevision = revision
            clusterPreview = result
            if let result {
                clusterMessage = "\(t("clusterCount")) \(result.groups.count) · \(t("unchanged")) \(result.unchanged)"
            } else { clusterMessage = t("noCluster") }
        } catch {
            if !Task.isCancelled, state.libHandle === lib { clusterMessage = error.localizedDescription }
        }
    }

    private func commit(_ updated: MoodboardDoc, label: String) {
        if save(updated, label) { dismiss() }
        else { errorText = TroveL10n.t("delivery.board.fail", fallback: "无法保存画板，请核对权限和文件状态") }
    }

    private func previewArea(_ nodes: [MoodboardNode]) -> some View {
        GeometryReader { space in
            let box = BoardReferenceArea.bounds(nodes)
            let scale = min((space.size.width - 22) / max(1, box.width), (space.size.height - 22) / max(1, box.height))
            ZStack {
                if nodes.isEmpty {
                    Text(t("empty")).foregroundStyle(.secondary)
                }
                ForEach(nodes) { node in
                    let w = max(1, node.w * scale)
                    let h = max(1, node.h * scale)
                    let path = node.excerptImagePath ?? paths[node.itemId]?.preferredPath(forMaxPixel: 400)
                    AsyncItemThumbnailView(itemId: node.itemId, path: path, maxPixel: 400)
                        .frame(width: w, height: h)
                        .background(Color.secondary.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .overlay { BoardAnnotationPins(annotations: node.annotations) }
                        .overlay {
                            if node.id == pinNode {
                                RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor, lineWidth: 2)
                                Image(systemName: "plus.circle.fill").foregroundStyle(.white, Color.accentColor)
                                    .position(x: w * pinPoint.x, y: h * pinPoint.y)
                            }
                        }
                        .contentShape(Rectangle())
                        .gesture(SpatialTapGesture().onEnded { event in
                            pinNode = node.id
                            pinPoint = CGPoint(x: min(1, max(0, event.location.x / w)),
                                               y: min(1, max(0, event.location.y / h)))
                        })
                        .rotationEffect(.degrees(node.rotation))
                        .position(x: (node.x + node.w / 2 - box.midX) * scale + space.size.width / 2,
                                  y: (node.y + node.h / 2 - box.midY) * scale + space.size.height / 2)
                }
            }
            .frame(width: space.size.width, height: space.size.height)
        }
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .clipped()
    }

    private func annotations(_ nodes: [MoodboardNode]) -> some View {
        let node = nodes.first { $0.id == pinNode }
        let clean = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField(t("annotation"), text: $comment)
                Button(t("addNote")) {
                    guard let idx = board.items.firstIndex(where: { $0.id == node?.id }) else { return }
                    var updated = board
                    updated.items[idx].annotations.append(.init(x: pinPoint.x, y: pinPoint.y, text: clean))
                    commit(updated, label: t("addNote"))
                }.disabled(!state.isWritable || node?.locked != false || clean.isEmpty)
            }
            ScrollView {
                ForEach(Array((node?.annotations ?? []).enumerated()), id: \.element.id) { offset, pin in
                    HStack {
                        Text("\(offset + 1) · \(pin.text)").textSelection(.enabled)
                        Spacer()
                        Button {
                            guard let idx = board.items.firstIndex(where: { $0.id == node?.id }) else { return }
                            var updated = board
                            updated.items[idx].annotations.removeAll { $0.id == pin.id }
                            commit(updated, label: t("removeNote"))
                        } label: { Image(systemName: "trash") }
                        .help(t("removeNote")).disabled(!state.isWritable || node?.locked != false)
                    }
                }
            }.frame(height: 54)
        }
    }

    private func sectionTools(nodes: [MoodboardNode], ids: [String], frame: MoodboardNode?) -> some View {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 8) {
            Text(t("scope") + " · \(ids.count)").font(.headline)
            TextField(t("name"), text: $name)
            HStack {
                Button(frame == nil ? t("section") : t("rename")) {
                    var updated = board
                    if let frame, let idx = board.items.firstIndex(where: { $0.id == frame.id }) {
                        updated.items[idx].title = clean
                    } else {
                        updated = BoardReferenceArea.setSection(clean, wrapping: nodes, in: board)
                    }
                    commit(updated, label: t("section"))
                }.disabled(clean.isEmpty || !state.isWritable || nodes.isEmpty || frame?.locked == true)
                Button(t("select")) {
                    select(Set(nodes.map(\.id)))
                    dismiss()
                }.disabled(nodes.isEmpty)
            }
            Button(t("saveList")) {
                let available = ids.filter(state.usableAsset)
                guard state.workbench.addList(name: clean, ids: available) != nil else { errorText = t("empty"); return }
                state.showToast(TroveL10n.f("delivery.board.created", fallback: "已创建「%@」，含 %d 项", clean, available.count), severity: .success)
                dismiss()
            }.disabled(clean.isEmpty || ids.isEmpty)
        }
    }

    private func paletteTools(_ nodes: [MoodboardNode]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(t("swatch")).font(.headline)
            if palette.isEmpty { Text(t("noColors")).font(.caption).foregroundStyle(.secondary) }
            HStack(spacing: 4) {
                ForEach(Array(palette.prefix(6)), id: \.self) { hex in
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(hex, forType: .string)
                    } label: {
                        RoundedRectangle(cornerRadius: 5).fill(MoodboardCanvasView.colorFromHex(hex)).frame(height: 29)
                    }.buttonStyle(.plain).help(hex).accessibilityLabel(hex)
                }
            }
            Button(t("addSwatch")) {
                let box = BoardReferenceArea.bounds(nodes)
                let updated = BoardReferenceArea.addingColors(palette, title: name.isEmpty ? board.name : name,
                    position: CGPoint(x: box.minX, y: box.maxY + 40), to: board)
                commit(updated, label: t("swatch"))
            }.disabled(!state.isWritable || nodes.isEmpty || palette.isEmpty)
        }
    }

    private func searchTools(_ nodes: [MoodboardNode]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(t("visual")).font(.headline)
            Button(t("fill")) { dismiss(); search(nodes, true) }.disabled(!state.isWritable || nodes.isEmpty)
            Button(t("search")) { dismiss(); search(nodes, false) }.disabled(nodes.isEmpty)
        }
    }

    private func projectTools() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(t("sources")).font(.headline)
            Menu(t("reuse")) {
                ForEach(state.workbench.lists) { list in
                    Button(list.name) {
                        if insert(board.id, list.assets.ids) { dismiss() } else { errorText = t("noNew") }
                    }
                }
            }.disabled(!state.isWritable || state.workbench.lists.isEmpty)
            if let project = state.workbench.currentProject {
                Text(project.name).font(.caption).lineLimit(1)
                Button(t("linkProject")) {
                    state.linkBoardToActiveProject(board.id)
                    dismiss()
                }.disabled(project.boards.contains(board.id))
                Button(t("fromProject")) {
                    if insert(board.id, state.activeProjectIDs) { dismiss() }
                    else { errorText = t("noNew") }
                }.disabled(!state.isWritable)
            }
            ForEach(state.workbench.projects.filter { $0.boards.contains(board.id) }) { project in
                Label(project.name, systemImage: "link").font(.caption).lineLimit(1)
            }
        }
    }
}

struct BoardBackfill: Identifiable {
    let boardID: String
    let ids: [String]
    let libraryPath: String
    var id: String { boardID }
}

struct MoodboardBackfillView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var vault = PrivacyVaultController.shared
    let results: BoardBackfill
    let add: (String, [String]) -> Bool
    @ViewState private var selected = Set<String>()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let visible = results.ids.filter(state.usableAsset)
        VStack(alignment: .leading, spacing: 14) {
            Text(ReferenceText.t("fill")).font(.title3.bold())
            if visible.isEmpty { Text(ReferenceText.t("noNew")).foregroundStyle(.secondary) }
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5)) {
                    ForEach(visible, id: \.self) { id in
                        let path = state.itemIndex(forItemId: id).flatMap { state.libHandle?.thumbPath(itemIdx: $0) }
                        Button {
                            if !selected.insert(id).inserted { selected.remove(id) }
                        } label: {
                            AsyncItemThumbnailView(itemId: id, path: path, maxPixel: 260)
                                .frame(width: 112, height: 112).clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(alignment: .topTrailing) {
                                    if selected.contains(id) {
                                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, Color.accentColor)
                                            .padding(5)
                                    }
                                }
                        }.buttonStyle(.plain)
                    }
                }
            }
            HStack {
                Spacer()
                Button(ReferenceText.t("close")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(ReferenceText.t("addRefs") + " (\(selected.count))") {
                    if results.libraryPath == state.libraryPath,
                       add(results.boardID, visible.filter { selected.contains($0) }) { dismiss() }
                }.disabled(selected.isEmpty || !state.isWritable).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 680, height: 480)
        .troveOnChange(of: vault.stateRevision) { _, _ in dismiss() }
        .troveOnChange(of: state.libraryPath) { _, _ in dismiss() }
    }
}
