import AppKit
import SwiftUI

enum PeopleText {
    static func faces(_ count: Int) -> String {
        count == 1 ? t("grid.one_face") : TroveL10n.f("people.scope.faces_count", fallback: "%d 张人脸", count)
    }

    static func t(_ key: String) -> String { TroveL10n.t("people." + key, fallback: key) }
}

struct PeopleView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var store: PeopleWorkspace
    @ObservedObject private var privacy = PrivacyVaultController.shared
    @ViewState private var revision: UInt64 = 0
    @ViewState private var hasDock = AmbientAudioEngine.shared.currentAssetId != nil
    @ViewState private var threshold: Float = 0.48

    init(appState: AppState) {
        self.appState = appState
        store = appState.peopleWorkspace
    }

    var body: some View {
        let _ = revision // Refresh cached results only when the engine publishes a new catalog.
        let faceGrid = appState.isFaceGrid
        let catalog = appState.visiblePeopleCatalog
        let options = appState.peopleBrowseState
        Group {
            if options.reviewing {
                PeopleReviewView(appState: appState, engine: appState.faceEngine)
            } else if faceGrid {
                PeopleGrid(appState: appState, store: store, inspector: appState.inspector,
                           results: nil, faces: appState.personFaces, dock: hasDock)
                    .id(options.facePersonID)
            } else {
                VStack(spacing: 8) {
                    PeopleBar(appState: appState, engine: appState.faceEngine, models: appState.aiModels)
                        .padding(.horizontal, 14)
                    if catalog.people.isEmpty {
                        PeopleEmptyView(appState: appState, engine: appState.faceEngine, models: appState.aiModels)
                            .onAppear { store.setOrder([], sections: [], isFaces: false) }
                    } else {
                        PeopleGrid(appState: appState, store: store, inspector: appState.inspector,
                                   results: appState.peopleResults, faces: [], dock: hasDock)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            appState.faceEngine.retryPendingPortraitCropMigrationIfNeeded(appState: appState)
        }
        .onReceive(appState.faceEngine.$catalogRevision.removeDuplicates()) { revision = $0 }
        .onReceive(AmbientAudioEngine.shared.$currentAssetId.map { $0 != nil }.removeDuplicates()) { hasDock = $0 }
        .id(privacy.stateRevision)
        .sheet(isPresented: $store.showIgnored) {
            IgnoredFacesTrashSheet(appState: appState, faceEngine: appState.faceEngine)
        }
        .sheet(isPresented: $store.showOptions) {
            PeopleRecognitionOptionsPopoverView(appState: appState, faceEngine: appState.faceEngine,
                aiModels: appState.aiModels, thresholdDraft: $threshold, showThresholdPopover: $store.showOptions)
                .onAppear { threshold = appState.faceEngine.clusterThreshold }
        }
        .sheet(isPresented: Binding(get: { store.renameID != nil }, set: { if !$0 { store.renameID = nil } })) {
            if let pid = store.renameID, let person = catalog.byID[pid] {
                PersonRenameSheet(appState: appState, faceEngine: appState.faceEngine, person: person)
            }
        }
        .sheet(isPresented: Binding(get: { store.previewID != nil }, set: { if !$0 { store.previewID = nil } })) {
            if let pid = store.previewID, let person = catalog.byID[pid] {
                VStack(spacing: 12) {
                    PersonAvatarView(path: appState.peopleCover(pid), size: 256, cornerRadius: 14, reloadToken: person.cover)
                    Text(person.displayLabel).font(.headline)
                    Button(TroveL10n.t("common.done", fallback: "完成")) { store.previewID = nil }
                        .keyboardShortcut(.cancelAction)
                        .background(Button("") { store.previewID = nil }.keyboardShortcut(.space, modifiers: []).hidden())
                }.padding(18)
            }
        }
        .sheet(item: $store.searchRequest) { request in
            PeopleSearchSheet(appState: appState, engine: appState.faceEngine, request: request)
        }
        .sheet(isPresented: $store.showTransfer) {
            PeopleTransferSheet(appState: appState, engine: appState.faceEngine)
        }
        .sheet(item: $store.faceAction) { request in
            FaceEditSheet(appState: appState, request: request)
        }
    }
}

private struct PeopleGrid: View {
    @ObservedObject var appState: AppState
    @ObservedObject var store: PeopleWorkspace
    @ObservedObject var inspector: InspectorState
    let results: PeopleResults?
    let faces: [FaceOverlayInfo]
    let dock: Bool

    private var isFaces: Bool { results == nil }
    private var selection: PeopleSelection { isFaces ? store.faces : store.portraits }
    private var options: PeopleBrowseState { appState.peopleBrowseState }
    private var size: CGFloat { isFaces ? options.faceSize : options.portraitSize }
    private var anchor: PeopleScrollAnchor? { isFaces ? store.faceAnchor : store.portraitAnchor }
    private var visibleIDs: [String] { results?.order ?? faces.map(\.stableID) }

    var body: some View {
        GeometryReader { geo in
            let height = geo.size.height
            let width = max(80, geo.size.width - 32)
            let count = max(1, Int((width + 12) / (size + 12)))
            let side = min(176, floor((width - CGFloat(count - 1) * 12) / CGFloat(count)))
            let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: count)
            let ids = visibleIDs
            let savedAnchor = anchor
            let sizes = results?.sections.compactMap { $0.folded ? nil : $0.people.count } ?? [ids.count]
            ZStack(alignment: .bottom) {
                if ids.isEmpty {
                    empty
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 18) {
                                if let results {
                                    ForEach(results.sections) { section in
                                        sectionGrid(section, side: side, columns: columns, height: height)
                                    }
                                } else {
                                    LazyVGrid(columns: columns, spacing: 12) {
                                        ForEach(faces, id: \.stableID) { face in
                                            faceCard(face, size: side, height: height)
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 10)
                            .padding(.bottom, dock ? 132 : 72)
                            .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .topLeading)
                            .background {
                                Color.clear.contentShape(Rectangle()).onTapGesture {
                                    if isFaces { store.faces = PeopleSelection() } else { store.portraits = PeopleSelection() }
                                }
                            }
                            .onGeometryChange(for: Bool.self) { proxy in
                                proxy.frame(in: .named("people.viewport")).minY >= -1
                            } action: { atTop in
                                if atTop {
                                    if isFaces { store.faceAnchor = nil } else { store.portraitAnchor = nil }
                                }
                            }
                            .id("people.grid.top")
                        }
                        .coordinateSpace(name: "people.viewport")
                        .troveSoftTopScrollEdge()
                        .onAppear {
                            if let savedAnchor, savedAnchor.id != ids.first, ids.contains(savedAnchor.id) {
                                proxy.scrollTo(savedAnchor.id, anchor: UnitPoint(x: 0.5, y: savedAnchor.fraction))
                            }
                        }
                        .troveOnChange(of: store.revealID) { _, id in
                            if let id {
                                if !store.fullyVisibleIDs.contains(id) { proxy.scrollTo(id, anchor: .center) }
                                store.revealID = nil
                            }
                        }
                        .troveOnChange(of: count) { _, _ in
                            if let id = selection.primary { proxy.scrollTo(id, anchor: .center) }
                            else if let savedAnchor, savedAnchor.id != ids.first {
                                proxy.scrollTo(savedAnchor.id, anchor: UnitPoint(x: 0.5, y: savedAnchor.fraction))
                            }
                        }
                        .troveOnChange(of: options.activeTab) { _, _ in
                            proxy.scrollTo("people.grid.top", anchor: .top)
                        }
                        .troveOnChange(of: options.filterText) { _, _ in
                            proxy.scrollTo("people.grid.top", anchor: .top)
                        }
                    }
                    let showActions = !selection.ids.isEmpty && !inspector.isPresented
                    HStack {
                        if showActions {
                            PeopleActions(appState: appState, store: store, inspector: false)
                        }
                        Spacer(minLength: 4)
                        if !showActions || width > 650 {
                            PeopleZoom(appState: appState, columns: count)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, dock ? 72 : 14)
                }
            }
            .onAppear { updateOrder(ids, columns: count) }
            .troveOnChange(of: ids) { _, next in updateOrder(next, columns: count) }
            .troveOnChange(of: sizes) { _, next in store.sectionSizes = next }
            .troveOnChange(of: count) { _, next in store.columns = next }
        }
    }

    private func updateOrder(_ ids: [String], columns: Int) {
        store.columns = columns
        let sizes = results?.sections.compactMap { $0.folded ? nil : $0.people.count } ?? [ids.count]
        store.setOrder(ids, sections: sizes, isFaces: isFaces)
    }

    private var empty: some View {
        TroveEmptyStateView {
            Label(PeopleText.t(isFaces ? "faces.empty_title" : "grid.no_match"), systemImage: "person.crop.circle.badge.questionmark")
        } description: {
            Text(PeopleText.t(isFaces ? "faces.empty_desc" : "grid.no_match_hint"))
        } actions: {
            Button(PeopleText.t(isFaces ? "grid.assets" : "action.clear_filter")) {
                if isFaces { appState.leaveFaceGrid() }
                else {
                    appState.peopleBrowseState.filterText = ""
                    appState.peopleBrowseState.activeTab = .all
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sectionGrid(_ section: PeopleSection, side: CGFloat, columns: [GridItem], height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if section.id != .all {
                HStack(spacing: 6) {
                    if section.id == .single && results?.sections.count != 1 && options.filterText.isEmpty {
                        Button { appState.peopleBrowseState.expandSingletons.toggle() } label: {
                            Label(PeopleText.t("grid.unnamed_single"), systemImage: section.folded ? "chevron.right" : "chevron.down")
                        }.buttonStyle(.plain)
                    } else {
                        Text(section.id == .single ? PeopleText.t("grid.unnamed_single") : section.id.label)
                    }
                    Text(TroveFormat.count(section.people.count)).foregroundStyle(.secondary).monospacedDigit()
                }.font(.callout.weight(.semibold))
            }
            if !section.folded {
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(section.people) { person in
                        portrait(person, size: side, height: height)
                    }
                }
            }
        }
    }

    private func select(_ id: String) {
        let flags = NSEvent.modifierFlags
        if ClipboardService.isTextInputFirstResponder() { NSApp.keyWindow?.makeFirstResponder(nil) }
        var next = selection
        next.select(id, order: store.order, command: flags.contains(.command), shift: flags.contains(.shift))
        if isFaces { store.faces = next } else { store.portraits = next }
    }

    private func portrait(_ person: FacePersonRecord, size: CGFloat, height: CGFloat) -> some View {
        let selected = store.portraits.ids.contains(person.id)
        return VStack(spacing: 5) {
            PeopleCard(path: appState.peopleCover(person.id), size: size, token: person.cover,
                       selected: selected, badge: person.hidden == true ? "eye.slash.fill" : (person.favorite == true ? "heart.fill" : nil))
            Text(person.displayLabel).font(.callout.weight(.medium)).lineLimit(1)
                .foregroundStyle(person.isNamed ? .primary : .secondary)
            if options.showCounts {
                Text(PeopleText.faces(person.n))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(width: size)
        .contentShape(Rectangle())
        .onTapGesture { select(person.id) }
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            store.portraits.select(person.id, order: store.order)
            appState.setScope(.person(person.displayLabel))
        })
        .help(person.displayLabel + " · " + PeopleText.t("grid.portrait_help"))
        .contextMenu {
            Button(PeopleText.t("ctx.filter_assets")) { appState.setScope(.person(person.displayLabel)) }
            Button(PeopleText.t("grid.faces")) { appState.enterFaceGrid(person) }
            Divider()
            Button(PeopleText.t("action.rename_ellipsis")) { store.renameID = person.id }
            PersonMenuItems(appState: appState, person: person)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(person.displayLabel + " · " + PeopleText.faces(person.n))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { select(person.id) }
        .accessibilityAction(named: Text(PeopleText.t("grid.assets"))) { appState.setScope(.person(person.displayLabel)) }
        .accessibilityIdentifier("trove.people.card." + person.id)
        .modifier(PeopleAnchor(store: store, id: person.id, isFaces: false, height: height, dock: dock))
        .id(person.id)
    }

    private func faceCard(_ face: FaceOverlayInfo, size: CGFloat, height: CGFloat) -> some View {
        let selected = store.faces.ids.contains(face.stableID)
        let cover = appState.visiblePeopleCatalog.byID[face.personId]?.cover == face.row
        let badge = cover ? "star.fill" : (face.pinned ? "pin.fill" : nil)
        let similarity = face.centroidSimilarity.map { Int(($0 * 100).rounded()) }
        let hint = [
            TroveL10n.f("people.faces.tooltip_quality_fmt", fallback: "清晰度 %d%%", Int((face.quality * 100).rounded())),
            similarity.map { TroveL10n.f("people.faces.tooltip_similarity_fmt", fallback: "与这组人脸的相似度 %d%%", $0) },
            cover ? PeopleText.t("faces.tooltip_cover") : nil,
            PeopleText.t(face.pinned ? "edit.manual" : "edit.automatic"),
            PeopleText.t("faces.tooltip_actions")
        ].compactMap { $0 }.joined(separator: " · ")
        return PeopleCard(path: face.cropPath, size: size, token: face.row, selected: selected,
                          badge: options.showFaceBadges ? badge : nil)
            .overlay(alignment: .topTrailing) {
                if options.showFaceBadges, options.faceSort == .outlier, let similarity {
                    Text("\(similarity)%").font(.caption2.monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 3).background(.black.opacity(0.58), in: Capsule())
                        .padding(6)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { select(face.stableID) }
            .simultaneousGesture(TapGesture(count: 2).onEnded { appState.previewFace(face, in: faces) })
            .contextMenu {
                Button(PeopleText.t("faces.view_in_lightbox")) { appState.previewFace(face, in: faces) }
                Button(PeopleText.t("faces.set_cover")) {
                    appState.faceEngine.setCoverFace(pid: face.personId, faceRow: face.row, appState: appState)
                }
                FaceEditButtons(appState: appState, ids: selected ? store.faces.ids : [face.stableID])
            }
            .help(hint)
            .accessibilityLabel(face.personLabel + " · " + hint)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { select(face.stableID) }
            .accessibilityAction(named: Text(PeopleText.t("faces.view_in_lightbox"))) { appState.previewFace(face, in: faces) }
            .accessibilityIdentifier("trove.people.face." + face.stableID)
            .modifier(PeopleAnchor(store: store, id: face.stableID, isFaces: true, height: height, dock: dock))
            .id(face.stableID)
    }
}

private struct PeopleAnchor: ViewModifier {
    let store: PeopleWorkspace
    let id: String
    let isFaces: Bool
    let height: CGFloat
    let dock: Bool

    private struct Visibility: Equatable {
        let fraction: CGFloat?
        let fullyVisible: Bool
    }

    func body(content: Content) -> some View {
        content.onGeometryChange(for: Visibility.self) { proxy in
            let frame = proxy.frame(in: .named("people.viewport"))
            // ScrollViewReader aligns the same fraction of a card and its viewport.
            let spacing: CGFloat = isFaces ? 12 : 14
            let firstRow = frame.minX < 32 && frame.minY >= 0 && frame.minY < frame.height + spacing
            let fraction = firstRow ? min(1, frame.minY / max(1, height - frame.height)) : nil
            return Visibility(fraction: fraction,
                              fullyVisible: frame.minY >= 0 && frame.maxY <= height - (dock ? 128 : 60))
        } action: { visibility in
            if visibility.fullyVisible { store.fullyVisibleIDs.insert(id) } else { store.fullyVisibleIDs.remove(id) }
            if let fraction = visibility.fraction {
                let anchor = PeopleScrollAnchor(id: id, fraction: fraction)
                if isFaces { store.faceAnchor = anchor } else { store.portraitAnchor = anchor }
            }
        }
        .onDisappear { store.fullyVisibleIDs.remove(id) }
    }
}

struct PeopleCard: View {
    let path: String?
    let size: CGFloat
    let token: Int
    let selected: Bool
    let badge: String?
    @Environment(\.appearsActive) private var active
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewState private var hovering = false

    var body: some View {
        let radius = min(12, size * 0.1)
        PersonAvatarView(path: path, size: size, cornerRadius: radius, reloadToken: token)
            .overlay {
                if selected || hovering {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(selected ? (active ? Color.accentColor : Color.secondary) : Color.primary.opacity(0.32),
                                      lineWidth: selected ? (contrast == .increased ? 4 : 3) : 1)
                }
            }
            .overlay(alignment: .topLeading) {
                if let badge {
                    Image(systemName: badge).font(.caption2.weight(.semibold)).foregroundStyle(.white)
                        .padding(5).background(.black.opacity(0.52), in: Circle()).padding(6)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.accentColor).padding(7)
                }
            }
            .onHover { hovering = $0 }
    }
}
