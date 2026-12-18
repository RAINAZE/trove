import SwiftUI

struct FaceEditRequest: Identifiable {
    enum Action { case split, move }
    let id = UUID()
    let action: Action
    let pid: String
    let faces: Set<String>
}

struct FaceEditSheet: View {
    @ObservedObject var appState: AppState
    let request: FaceEditRequest
    @Environment(\.dismiss) private var dismiss
    @ViewState private var name = ""

    private var duplicate: Bool {
        appState.faceEngine.existingPerson(matchingName: name) != nil
    }

    var body: some View {
        if request.action == .move {
            SearchablePersonPickerView(faceEngine: appState.faceEngine,
                title: TroveL10n.f("people.faces.move_title_fmt", fallback: "将 %d 张人脸移至…", request.faces.count),
                excludingPersonIds: [request.pid], actionLabel: PeopleText.t("faces.move_action"), width: nil,
                isItemHidden: { appState.isItemHiddenInLockedVault(itemId: $0) },
                onSelect: { target in commit(target: target.id) }, onCancel: { dismiss() })
                .frame(minWidth: 360)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                Text(PeopleText.t("faces.split_new")).font(.headline)
                TextField(PeopleText.t("faces.split_placeholder"), text: $name).textFieldStyle(.roundedBorder)
                if duplicate { Text(PeopleText.t("grid.duplicate")).font(.caption).foregroundStyle(.secondary) }
                HStack {
                    Spacer()
                    Button(TroveL10n.t("common.cancel", fallback: "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(PeopleText.t("faces.split_confirm")) { commit(target: nil) }
                        .disabled(duplicate).keyboardShortcut(.defaultAction)
                }
            }.padding(20).frame(width: 320)
        }
    }

    private func commit(target: String?) {
        let rows = appState.personFaces.filter { $0.personId == request.pid && request.faces.contains($0.stableID) }.map(\.row)
        defer { dismiss() }
        guard rows.count == request.faces.count else { return }
        if let target {
            guard appState.visiblePeopleCatalog.byID[target] != nil else { return }
            appState.faceEngine.moveFaces(fromPid: request.pid, faceRows: rows, toPid: target, appState: appState)
        } else {
            appState.faceEngine.splitFaces(fromPid: request.pid, faceRows: rows, newName: name, appState: appState)
        }
    }
}

struct FaceEditButtons: View {
    let appState: AppState
    let ids: Set<String>
    var body: some View {
        if let pid = appState.peopleBrowseState.facePersonID {
            Button { appState.faceEngine.confirmFaces(ids, appState: appState) } label: {
                Label(PeopleText.t("edit.confirm"), systemImage: "checkmark.circle")
            }.help(PeopleText.t("edit.confirm"))
                .disabled(appState.faceEngine.isScanning || !appState.personFaces.contains { ids.contains($0.stableID) && !$0.pinned })
            Button {
                appState.peopleWorkspace.faceAction = FaceEditRequest(action: .split, pid: pid, faces: ids)
            } label: { Label(PeopleText.t("faces.split_new_ellipsis"), systemImage: "person.badge.plus") }.help(PeopleText.t("faces.split_new_ellipsis"))
            if appState.visiblePeopleCatalog.people.count > 1 {
                Button {
                    appState.peopleWorkspace.faceAction = FaceEditRequest(action: .move, pid: pid, faces: ids)
                } label: { Label(PeopleText.t("faces.move_ellipsis"), systemImage: "arrow.right") }.help(PeopleText.t("faces.move_ellipsis"))
            }
            Button(role: .destructive) {
                let rows = appState.personFaces.filter { ids.contains($0.stableID) }.map(\.row)
                appState.faceEngine.ignoreFaces(faceRows: rows, appState: appState)
            } label: { Label(PeopleText.t("faces.ignore_false_positive"), systemImage: "person.crop.circle.badge.xmark") }.help(PeopleText.t("faces.ignore_false_positive"))
        }
    }
}

struct PersonMenuItems: View {
    let appState: AppState
    let person: FacePersonRecord
    var body: some View {
        Button(PeopleText.t(person.favorite == true ? "action.unfavorite" : "action.favorite")) {
            appState.faceEngine.toggleFavorite(pid: person.id, appState: appState)
        }
        if appState.visiblePeopleCatalog.people.count > 1 {
            Button(PeopleText.t("action.merge_ellipsis")) { appState.peopleWorkspace.mergeIDs = [person.id] }
        }
        Button(TroveL10n.f("people.action.write_tag_fmt", fallback: "将姓名写入素材标签 (#%@)", person.displayLabel)) {
            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return
            }
            appState.faceEngine.writePersonTagToLibrary(pid: person.id, appState: appState)
        }.disabled(!appState.isWritable)
        Divider()
        Button(PeopleText.t(person.hidden == true ? "action.unhide" : "action.hide")) {
            appState.faceEngine.toggleHidden(pid: person.id, appState: appState)
        }
    }
}

struct PeopleActions: View {
    let appState: AppState
    @ObservedObject var store: PeopleWorkspace
    let inspector: Bool

    var body: some View {
        let ids = appState.isFaceGrid ? store.faces.ids : store.portraits.ids
        let count = appState.isFaceGrid
            ? TroveL10n.f("people.faces.selected_count_fmt", fallback: "已选 %d 张", ids.count)
            : (ids.count == 1 ? PeopleText.t("grid.one_selected") : TroveL10n.f("people.batch.selected_fmt", fallback: "已选 %d 位人物", ids.count))
        if inspector {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(count).font(.callout.weight(.medium))
                    Spacer()
                    clearSelection
                }
                buttons(ids)
            }.buttonStyle(.borderless)
        } else {
            HStack(spacing: 10) {
                Text(count).font(.callout.monospacedDigit())
                Divider().frame(height: 15)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { buttons(ids) }.labelStyle(.titleOnly).fixedSize()
                    HStack(spacing: 12) { buttons(ids) }.labelStyle(.iconOnly).fixedSize()
                }
                clearSelection
            }
            .lineLimit(1).buttonStyle(.borderless).padding(.horizontal, 14)
            .frame(height: 38).troveGlassCapsule(interactive: true)
        }
    }

    private var clearSelection: some View {
        Button {
            if appState.isFaceGrid { store.faces = PeopleSelection() } else { store.portraits = PeopleSelection() }
        } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                .frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .help(PeopleText.t("batch.clear_selection"))
        .accessibilityLabel(PeopleText.t("batch.clear_selection"))
    }

    @ViewBuilder private func buttons(_ ids: Set<String>) -> some View {
        if !appState.isFaceGrid, let primary = store.portraits.primary, ids.contains(primary) {
            Button {
                store.searchRequest = PeopleSelectionRequest(ids: store.order.filter(ids.contains),
                    primary: primary, model: appState.faceEngine.activeModelId)
            } label: { Label(PeopleText.t("find.title"), systemImage: "person.2") }
                .help(PeopleText.t("find.title"))
        }
        if appState.isFaceGrid {
            if ids.count == 1, let face = appState.personFaces.first(where: { ids.contains($0.stableID) }) {
                Button {
                    appState.faceEngine.setCoverFace(pid: face.personId, faceRow: face.row, appState: appState)
                } label: { Label(PeopleText.t("faces.set_cover"), systemImage: "star") }.help(PeopleText.t("faces.set_cover"))
            }
            FaceEditButtons(appState: appState, ids: ids)
        } else if ids.count == 1, let pid = ids.first, let person = appState.visiblePeopleCatalog.byID[pid] {
            Button { appState.setScope(.person(person.displayLabel)) } label: {
                Label(PeopleText.t("grid.view_assets"), systemImage: "square.grid.2x2")
            }.help(PeopleText.t("grid.view_assets"))
            Button { appState.enterFaceGrid(person) } label: {
                Label(PeopleText.t("action.manage_faces"), systemImage: "person.crop.square")
            }.help(PeopleText.t("action.manage_faces"))
            if !inspector {
                Button { store.renameID = pid } label: { Label(PeopleText.t("action.rename_short"), systemImage: "pencil") }.help(PeopleText.t("action.rename_short"))
            } else {
                PersonMenuItems(appState: appState, person: person)
            }
        } else if ids.count > 1 {
            let hidden = appState.peopleBrowseState.activeTab == .hidden
            Button { store.mergeIDs = store.order.filter(ids.contains) } label: {
                Label(PeopleText.t("batch.merge_selected"), systemImage: "arrow.triangle.merge")
            }.help(PeopleText.t("batch.merge_selected"))
            Button {
                appState.faceEngine.setHiddenBatch(pids: Array(ids), hidden: !hidden, appState: appState)
            } label: {
                Label(PeopleText.t(hidden ? "action.unhide" : "batch.hide_selected"), systemImage: hidden ? "eye" : "eye.slash")
            }.help(PeopleText.t(hidden ? "action.unhide" : "batch.hide_selected"))
        }
    }
}

struct PeopleMergeConfirmation: View {
    @ObservedObject var appState: AppState
    let ids: [String]
    @Environment(\.dismiss) private var dismiss
    @ViewState private var additionalID: String?
    @ViewState private var selected: String?

    var body: some View {
        let catalog = appState.visiblePeopleCatalog
        let all = (ids + [additionalID].compactMap { $0 }).compactMap { catalog.byID[$0] }
        let named = all.filter(\.isNamed)
        let targets = (named.isEmpty ? all : named).sorted { $0.n == $1.n ? $0.seq < $1.seq : $0.n > $1.n }
        let keep = selected ?? (named.count > 1 ? nil : targets.first?.id)
        if ids.count == 1 && additionalID == nil, let source = all.first {
            SearchablePersonPickerView(faceEngine: appState.faceEngine,
                title: TroveL10n.f("people.merge.title_fmt", fallback: "将「%@」(%d 张) 合并到…", source.displayLabel, source.n),
                excludingPersonIds: [source.id], actionLabel: PeopleText.t("picker.select"), width: nil,
                isItemHidden: { appState.isItemHiddenInLockedVault(itemId: $0) },
                onSelect: { additionalID = $0.id }, onCancel: { dismiss() })
                .frame(minWidth: 360)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                Text(PeopleText.t("grid.keep")).font(.headline)
                Text(all.map(\.displayLabel).joined(separator: " · ")).lineLimit(3).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(targets) { p in
                            Button { selected = p.id } label: {
                                HStack {
                                    PersonAvatarView(path: appState.peopleCover(p.id), size: 36)
                                    Text(p.displayLabel)
                                    Spacer()
                                    Image(systemName: keep == p.id ? "checkmark.circle.fill" : "circle")
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }.frame(height: min(220, CGFloat(targets.count) * 46))
                HStack {
                    Spacer()
                    Button(TroveL10n.t("common.cancel", fallback: "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(PeopleText.t("suggestions.merge")) {
                        guard let keep, all.count >= 2, targets.contains(where: { $0.id == keep }) else { return }
                        appState.faceEngine.mergePeople(sourcePids: all.map(\.id).filter { $0 != keep }, targetPid: keep, appState: appState)
                        dismiss()
                    }.buttonStyle(.borderedProminent).disabled(keep == nil || all.count < 2)
                }
            }.padding(20).frame(width: 368)
        }
    }
}

struct PeopleMergePresenter: View {
    let appState: AppState
    @ObservedObject var store: PeopleWorkspace
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
        .sheet(isPresented: Binding(get: { !store.mergeIDs.isEmpty }, set: { if !$0 { store.mergeIDs = [] } })) {
            PeopleMergeConfirmation(appState: appState, ids: store.mergeIDs)
        }
    }
}
