import SwiftUI

struct PeopleInspector: View {
    @ObservedObject var appState: AppState
    @ObservedObject var store: PeopleWorkspace
    @ObservedObject var engine: FaceRecognitionEngine
    @ObservedObject private var privacy = PrivacyVaultController.shared
    @ViewState private var name = ""

    var body: some View {
        let catalog = appState.visiblePeopleCatalog
        VStack(alignment: .leading, spacing: 14) {
            if appState.isFaceGrid, let id = appState.peopleBrowseState.facePersonID, let person = catalog.byID[id] {
                faceDetail(person)
            } else if appState.peopleBrowseState.reviewing {
                Label(PeopleText.t("review.title"), systemImage: "person.2").font(.headline)
                Text(PeopleText.t("review.hint")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if !store.portraits.ids.isEmpty {
                let people = store.portraits.ids.compactMap { catalog.byID[$0] }.sorted { $0.seq < $1.seq }
                if people.count == 1, let person = people.first {
                    PersonAvatarView(path: appState.peopleCover(person.id), size: 146, cornerRadius: 12, reloadToken: person.cover)
                        .frame(maxWidth: .infinity)
                    TextField(PeopleText.t("rename.placeholder"), text: $name)
                        .textFieldStyle(.roundedBorder)
                        .onAppear { name = person.name }
                        .troveOnChange(of: person) { _, next in name = next.name }
                        .onExitCommand { name = person.name }
                        .onSubmit {
                            let draft = name.trimmingCharacters(in: .whitespacesAndNewlines)
                            if draft.isEmpty { name = person.name; return }
                            if let target = engine.existingPerson(matchingName: draft, excludingPid: person.id) {
                                name = person.name
                                if catalog.byID[target.id] != nil { store.mergeIDs = [person.id, target.id] }
                                else { appState.showToast(PeopleText.t("grid.duplicate"), severity: .warning) }
                            } else { engine.renamePerson(pid: person.id, newName: draft, appState: appState) }
                        }
                    Text(PeopleText.faces(person.n))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 48))]) {
                        ForEach(people.prefix(8)) { p in
                            PersonAvatarView(path: appState.peopleCover(p.id), size: 48, reloadToken: p.cover)
                        }
                    }
                }
                TroveGlassDivider()
                PeopleActions(appState: appState, store: store, inspector: true)
            } else {
                overview(catalog)
            }
            if !appState.isWritable {
                Label(appState.readOnlyReasonMessage, systemImage: "lock")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func faceDetail(_ person: FacePersonRecord) -> some View {
        if store.faces.ids.isEmpty {
            PersonAvatarView(path: appState.peopleCover(person.id), size: 146, cornerRadius: 12, reloadToken: person.cover)
                .frame(maxWidth: .infinity)
            Text(person.displayLabel).font(.headline)
            Text(PeopleText.t("grid.face_hint")).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            if store.faces.ids.count == 1, let face = appState.personFaces.first(where: { store.faces.ids.contains($0.stableID) }) {
                PersonAvatarView(path: face.cropPath, size: 176, cornerRadius: 12)
                    .frame(maxWidth: .infinity)
                Text(person.displayLabel).font(.headline)
                Label(PeopleText.t(face.pinned ? "edit.manual" : "edit.automatic"),
                      systemImage: face.pinned ? "pin.fill" : "sparkles").font(.caption)
                Text(appState.itemIndex(forItemId: face.itemId).flatMap { appState.libHandle?.itemBrief(itemIdx: $0)?.name } ?? face.itemId)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                Button(PeopleText.t("faces.view_in_lightbox")) { appState.previewFace(face, in: appState.personFaces) }
            }
            PeopleActions(appState: appState, store: store, inspector: true)
        }
    }

    private func overview(_ catalog: PeopleCatalog) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            InspectorScopeHeaderView(symbol: "person.2", title: TroveL10n.t("scope.people", fallback: "人物"),
                                     subtitle: appState.currentScopeSubtitle)
            TroveGlassDivider()
            InspectorDisclosureSection(TroveL10n.t("inspector.people.stats_title", fallback: "人物统计"),
                                       initiallyExpanded: true, animationsEnabled: appState.displayOptions.enableAnimations) {
                VStack(spacing: 9) {
                    ForEach([PeopleFilterTab.named, .unnamed, .favorite, .single, .hidden]) { tab in
                        let active = appState.peopleBrowseState.activeTab == tab
                        Button {
                            appState.peopleBrowseState.activeTab = active ? .all : tab
                        } label: {
                            HStack {
                                Text(tab.label)
                                Spacer()
                                Text(TroveFormat.count(catalog.count(tab))).monospacedDigit()
                            }.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(active ? Color.accentColor : Color.primary)
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                    Button(TroveL10n.f("people.menu.ignored_trash_fmt", fallback: "已忽略人脸回收站 (%d)…", catalog.ignoredCount)) {
                        store.showIgnored = true
                    }.buttonStyle(.borderless).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            TroveGlassDivider()
            InspectorDisclosureSection(TroveL10n.t("inspector.people.recognition_title", fallback: "识别与管理"),
                                       initiallyExpanded: true, animationsEnabled: appState.displayOptions.enableAnimations) {
                VStack(alignment: .leading, spacing: 10) {
                    if !catalog.people.isEmpty {
                        PeopleRecognitionControl(appState: appState, engine: engine, models: appState.aiModels, detailed: true)
                    }
                    Button(PeopleText.t("menu.options")) { store.showOptions = true }
                    Button(PeopleText.t("menu.manage_models")) { appState.openAIStudio(tab: .models) }
                }.buttonStyle(.borderless)
            }
        }
    }
}
