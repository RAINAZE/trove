import SwiftUI

enum PeopleRecognitionStatus: Equatable {
    case install, installReplacement, download, start, update, rescan, scanning

    @MainActor
    init(engine: FaceRecognitionEngine, models: AIModelManager) {
        self.init(scanning: engine.isScanning,
                  downloading: models.downloadProgress.isActive && models.downloadProgress.packId == models.activeFacePackId,
                  ready: models.isFaceReady, mismatch: engine.isModelMismatch(activePackId: models.activeFacePackId),
                  hasIndex: engine.scannedItemsCount > 0 || engine.totalFaces > 0)
    }

    init(scanning: Bool, downloading: Bool, ready: Bool, mismatch: Bool, hasIndex: Bool) {
        if scanning { self = .scanning }
        else if downloading { self = .download }
        else if !ready { self = mismatch ? .installReplacement : .install }
        else if mismatch { self = .rescan }
        else if hasIndex { self = .update }
        else { self = .start }
    }

    var label: String {
        switch self {
        case .install: return PeopleText.t("action.install_model")
        case .installReplacement: return PeopleText.t("grid.install_new")
        case .download: return PeopleText.t("model.installing_title")
        case .start: return PeopleText.t("action.start_scan")
        case .update: return PeopleText.t("action.update_scan")
        case .rescan: return PeopleText.t("action.rescan")
        case .scanning: return PeopleText.t("scan.pause")
        }
    }
}

struct PeopleRecognitionControl: View {
    let appState: AppState
    @ObservedObject var engine: FaceRecognitionEngine
    @ObservedObject var models: AIModelManager
    var detailed = false
    @ViewState private var confirm = false

    var body: some View {
        let phase = PeopleRecognitionStatus(engine: engine, models: models)
        VStack(alignment: .leading, spacing: 6) {
            if detailed {
                Text(models.activeFaceSpec.displayName).font(.callout.weight(.medium))
                if phase == .installReplacement || phase == .rescan {
                    Text(PeopleText.t("grid.previous_index")).font(.caption).foregroundStyle(.secondary)
                } else if engine.scannedItemsCount > 0 {
                    Text(TroveL10n.f("inspector.people.scanned_summary", fallback: "已扫描 %@ 项素材", TroveFormat.count(engine.scannedItemsCount)))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 6) {
                if phase == .scanning || phase == .download {
                    let fraction = phase == .scanning ? engine.scanProgress : models.downloadProgress.fraction
                    ProgressView(value: fraction).controlSize(.small).frame(width: 48)
                    Text("\(Int(fraction * 100))%").monospacedDigit().font(.caption)
                    Button {
                        if phase == .scanning { engine.cancelScan() } else { models.cancelDownload() }
                    } label: {
                        Image(systemName: phase == .scanning ? "pause.circle" : "xmark.circle")
                    }.help(phase == .scanning ? phase.label : PeopleText.t("download.cancel_help"))
                } else if let task = engine.recovery, task.interrupted, models.isFaceReady {
                    Button {
                        engine.scanLibrary(appState: appState, forceRescan: task.stage != nil,
                                           limit: task.limit, resume: task)
                    } label: {
                        Label(AIRecoveryText.t("resume"), systemImage: "play.circle")
                    }.disabled(!engine.isLoaded)
                } else {
                    Button {
                        switch phase {
                        case .install, .installReplacement: appState.openAIStudio(tab: .models)
                        case .rescan: confirm = true
                        case .start, .update: engine.scanLibrary(appState: appState)
                        default: break
                        }
                    } label: {
                        Label(phase.label, systemImage: models.isFaceReady ? "person.crop.rectangle.stack" : "arrow.down.circle")
                    }
                    .disabled(appState.libHandle == nil).help(phase.label)
                }
            }
            .confirmationDialog(PeopleText.t("grid.rescan_warning"), isPresented: $confirm, titleVisibility: .visible) {
                Button(PeopleText.t("action.rescan")) { engine.scanLibrary(appState: appState, forceRescan: true) }
            }
        }
    }
}

struct PeopleEmptyView: View {
    let appState: AppState
    @ObservedObject var engine: FaceRecognitionEngine
    @ObservedObject var models: AIModelManager

    var body: some View {
        let phase = PeopleRecognitionStatus(engine: engine, models: models)
        TroveEmptyStateView {
            Label(phase == .scanning ? PeopleText.t("grid.scanning") : PeopleText.t("empty.title"), systemImage: "person.2")
        } description: {
            if phase == .scanning {
                Text(PeopleText.t("scan.empty_desc"))
            } else {
                Text(PeopleText.t(models.isFaceReady ? "empty.desc" : "model.not_ready_desc"))
            }
        } actions: {
            PeopleRecognitionControl(appState: appState, engine: engine, models: models)
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PeopleBar: View {
    @ObservedObject var appState: AppState
    @ObservedObject var engine: FaceRecognitionEngine
    @ObservedObject var models: AIModelManager
    private var tabSize: ControlSize {
        if #available(macOS 14, *) { return .extraLarge }
        return .large
    }

    var body: some View {
        let catalog = appState.visiblePeopleCatalog
        let pending = catalog.suggestions(engine.mergeSuggestions).count
        let tab = appState.peopleBrowseState.activeTab
        TroveGlassContainer(spacing: 4) {
            HStack(spacing: 8) {
                if !catalog.people.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        if tab != .single && tab != .hidden {
                            Picker(PeopleText.t("filter.category_a11y"), selection: $appState.peopleBrowseState.activeTab) {
                                ForEach([PeopleFilterTab.all, .favorite, .named, .unnamed]) { t in
                                    Text(t.label).tag(t)
                                }
                            }
                            .troveTabPicker().labelsHidden().controlSize(tabSize).fixedSize()
                            .troveGlassCapsule()
                        }
                        Menu {
                            Picker(PeopleText.t("filter.category_a11y"), selection: $appState.peopleBrowseState.activeTab) {
                                ForEach(PeopleFilterTab.allCases) { t in Text(t.label).tag(t) }
                            }.pickerStyle(.inline)
                        } label: { Text(tab.label) }
                        .menuStyle(.borderlessButton).fixedSize().padding(.horizontal, 10)
                        .frame(height: 36).troveGlassCapsule()
                    }
                    if pending > 0 {
                        Button { appState.peopleBrowseState.reviewing = true } label: {
                            ViewThatFits(in: .horizontal) {
                                Text("\(PeopleText.t("review.title")) \(pending)").fixedSize()
                                Label("\(pending)", systemImage: "person.2.badge.gearshape").fixedSize()
                            }
                            .padding(.horizontal, 10).frame(height: 36)
                        }
                        .buttonStyle(.plain).troveGlassCapsule(interactive: true)
                        .accessibilityLabel("\(PeopleText.t("review.title")) \(pending)")
                        .accessibilityIdentifier("trove.people.review")
                    }
                }
                Spacer(minLength: 0)
                HStack(spacing: 10) {
                    if !catalog.people.isEmpty {
                        ViewThatFits(in: .horizontal) {
                            PeopleRecognitionControl(appState: appState, engine: engine, models: models)
                                .fixedSize()
                            PeopleRecognitionControl(appState: appState, engine: engine, models: models)
                                .labelStyle(.iconOnly).fixedSize()
                            EmptyView()
                        }
                        PeopleSortMenu(appState: appState)
                    }
                    Menu {
                        if let change = engine.lastCorrection, !catalog.locked {
                            Button(AIRecoveryText.t("undo") + " · " + PeopleText.t("edit." + change.kind.rawValue)) {
                                engine.undoCorrection(appState: appState)
                            }.disabled(engine.isScanning)
                        }
                        if !engine.recentEdits.isEmpty {
                            Menu(PeopleText.t("edit.recent")) {
                                ForEach(engine.recentEdits) { entry in
                                    Text(PeopleText.t("edit." + entry.kind.rawValue) + " · " + entry.date.formatted(date: .omitted, time: .standard))
                                }
                            }
                        }
                        if !catalog.people.isEmpty {
                            Button(PeopleText.t("transfer.open")) { appState.peopleWorkspace.showTransfer = true }
                                .disabled(engine.isScanning || catalog.locked)
                        }
                        Button(PeopleText.t("menu.options")) { appState.peopleWorkspace.showOptions = true }
                        Button(PeopleText.t("menu.manage_models")) { appState.openAIStudio(tab: .models) }
                        Divider()
                        Button(TroveL10n.f("people.menu.single_only_fmt", fallback: "仅看单张脸 (%d)", catalog.count(.single))) {
                            appState.peopleBrowseState.activeTab = tab == .single ? .all : .single
                        }
                        Button(TroveL10n.f("people.menu.view_hidden_fmt", fallback: "查看已隐藏人物 (%d)", catalog.count(.hidden))) {
                            appState.peopleBrowseState.activeTab = tab == .hidden ? .all : .hidden
                        }
                        Button(TroveL10n.f("people.menu.ignored_trash_fmt", fallback: "已忽略人脸回收站 (%d)…", catalog.ignoredCount)) {
                            appState.peopleWorkspace.showIgnored = true
                        }
                    } label: { Image(systemName: "ellipsis").frame(width: 24, height: 28) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help(PeopleText.t("menu.more_help"))
                }
                .buttonStyle(.borderless).padding(.horizontal, 10).frame(height: 36).troveGlassCapsule()
            }
        }
        .font(.callout).lineLimit(1).accessibilityIdentifier("trove.people.bar")
    }
}

struct PersonScopeContextStrip: View {
    @ObservedObject var appState: AppState
    @ObservedObject var faceEngine: FaceRecognitionEngine
    let personName: String
    let availableWidth: CGFloat

    var body: some View {
        let person = appState.visiblePeopleCatalog.person(named: personName)
        HStack(spacing: 8) {
            Button { appState.navigateToPeopleOverview() } label: {
                Label(PeopleText.t("action.all_people"), systemImage: "chevron.left")
                    .labelStyle(.iconOnly).frame(width: 22, height: 28)
            }.help(PeopleText.t("action.all_people"))
            if let person {
                if availableWidth > 460 {
                    PersonAvatarView(path: appState.peopleCover(person.id), size: 24, cornerRadius: 5, reloadToken: person.cover)
                }
                Text(person.displayLabel).font(.callout.weight(.medium)).lineLimit(1)
                Spacer(minLength: 0)
                Picker(PeopleText.t("grid.content"), selection: Binding(
                    get: { appState.isFaceGrid },
                    set: { faces in
                        if faces { appState.enterFaceGrid(person) } else { appState.leaveFaceGrid() }
                    }
                )) {
                    Text(PeopleText.t("grid.assets")).tag(false)
                    Text(PeopleText.t("grid.faces")).tag(true)
                }
                .troveTabPicker().labelsHidden().fixedSize().accessibilityIdentifier("trove.people.content")
                if availableWidth > 520 {
                    Button { openTimeline(person) } label: {
                        Image(systemName: "calendar")
                    }
                    .help(AIRecoveryText.t("timeline"))
                    .accessibilityLabel(AIRecoveryText.t("timeline"))
                }
                if appState.isFaceGrid {
                    PeopleSortMenu(appState: appState)
                    Button {
                        appState.selectUncertainFaces()
                    } label: { Image(systemName: "person.crop.circle.badge.questionmark") }
                        .help(PeopleText.t("edit.uncertain"))
                        .accessibilityLabel(PeopleText.t("edit.uncertain"))
                }
                Menu {
                    Button(AIRecoveryText.t("timeline")) { openTimeline(person) }
                    if appState.isFaceGrid {
                        Button(AIRecoveryText.t("tune")) { showCriteria = true }
                    }
                    Divider()
                    Button(PeopleText.t("action.rename_ellipsis")) { rename = person }
                    PersonMenuItems(appState: appState, person: person)
                } label: { Image(systemName: "ellipsis").frame(width: 24, height: 28) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(PeopleText.t("action.more"))
            } else {
                Text(PeopleText.t("scope.unavailable")).foregroundStyle(.secondary)
                Spacer()
            }
        }
        .buttonStyle(.borderless).padding(.horizontal, 10).frame(height: 36)
        .troveGlassCapsule()
        .sheet(item: $timeline) { request in
            PeopleSearchSheet(appState: appState, engine: faceEngine, request: request)
        }
        .sheet(isPresented: $showCriteria) {
            PeopleReviewCriteria(app: appState, engine: faceEngine)
        }
        .sheet(item: $rename) { person in
            PersonRenameSheet(appState: appState, faceEngine: faceEngine, person: person)
        }
    }

    @ViewState private var rename: FacePersonRecord?
    @ViewState private var timeline: PeopleSelectionRequest?
    @ViewState private var showCriteria = false

    private func openTimeline(_ person: FacePersonRecord) {
        timeline = PeopleSelectionRequest(ids: [person.id], primary: person.id, model: faceEngine.activeModelId)
    }
}

private struct PeopleReviewCriteria: View {
    @ObservedObject var app: AppState
    @ObservedObject var engine: FaceRecognitionEngine
    @Environment(\.dismiss) private var dismiss
    @ViewState private var quality: Float = 0
    @ViewState private var similarity: Float = 0

    var body: some View {
        let candidates = app.uncertainFaces(quality: quality, similarity: similarity)
        VStack(alignment: .leading, spacing: 12) {
            Text(AIRecoveryText.t("tune")).font(.headline)
            Text(AIRecoveryText.t("criteria")).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            threshold(AIRecoveryText.t("quality"), $quality)
            threshold(AIRecoveryText.t("similarity"), $similarity)
            if !candidates.isEmpty {
                HStack {
                    ForEach(candidates.prefix(6)) { face in
                        PersonAvatarView(path: face.cropPath, size: 46, reloadToken: face.row)
                    }
                }
            }
            HStack {
                Button(AIRecoveryText.t("defaults")) { reset() }
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(TroveL10n.f("ai.recovery.choose", fallback: "选中 %d 张", candidates.count)) {
                    app.selectUncertainFaces(quality: quality, similarity: similarity)
                    dismiss()
                }
                .disabled(candidates.isEmpty || engine.isScanning || !app.isFaceGrid)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 390)
        .onAppear { reset() }
    }

    private func threshold(_ title: String, _ binding: Binding<Float>) -> some View {
        HStack {
            Text(title)
            Slider(value: binding, in: 0...1, step: 0.01)
            Text(String(format: "%.2f", binding.wrappedValue)).monospacedDigit()
        }
    }

    private func reset() {
        quality = engine.minQuality
        similarity = engine.clusterThreshold
    }
}

private struct PeopleSortMenu: View {
    @ObservedObject var appState: AppState
    var body: some View {
        Menu {
            PeopleSortPicker(appState: appState).pickerStyle(.inline)
        } label: {
            Image(systemName: "arrow.up.arrow.down").frame(width: 24, height: 28)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(appState.isFaceGrid ? appState.peopleBrowseState.faceSort.label : appState.peopleBrowseState.sortMode.label)
        .accessibilityLabel(PeopleText.t("menu.sort"))
    }
}

private struct PeopleSortPicker: View {
    @ObservedObject var appState: AppState
    @ViewBuilder var body: some View {
        if appState.isFaceGrid {
            Picker(PeopleText.t("menu.sort"), selection: $appState.peopleBrowseState.faceSort) {
                ForEach(PersonFacesSortMode.allCases) { Text($0.label).tag($0) }
            }
        } else {
            Picker(PeopleText.t("menu.sort"), selection: $appState.peopleBrowseState.sortMode) {
                ForEach(PeopleSortMode.allCases) { Text($0.label).tag($0) }
            }
        }
    }
}

struct PeopleViewOptions: View {
    @ObservedObject var appState: AppState
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(PeopleText.t("grid.options")).font(.headline)
            PeopleSortPicker(appState: appState)
            if appState.isFaceGrid {
                Toggle(PeopleText.t("grid.badges"), isOn: $appState.peopleBrowseState.showFaceBadges)
            } else {
                Toggle(PeopleText.t("grid.grouped"), isOn: $appState.peopleBrowseState.grouped)
                    .disabled(appState.peopleBrowseState.activeTab != .all)
                Toggle(PeopleText.t("grid.counts"), isOn: $appState.peopleBrowseState.showCounts)
            }
            PeopleSizeSlider(appState: appState)
        }.padding(16).frame(width: 280)
    }
}

private struct PeopleSizeSlider: View {
    @ObservedObject var appState: AppState
    var body: some View {
        Slider(value: appState.isFaceGrid ? $appState.peopleBrowseState.faceSize : $appState.peopleBrowseState.portraitSize,
               in: 80...176, step: 4)
            .controlSize(.small).accessibilityLabel(PeopleText.t("grid.size"))
    }
}

struct PeopleZoom: View {
    @ObservedObject var appState: AppState
    let columns: Int
    var body: some View {
        HStack(spacing: 8) {
            Button { appState.changePeopleZoom(-12) } label: { Image(systemName: "minus") }
                .help(TroveL10n.t("menu.zoom_out_cards", fallback: "缩小卡片"))
            PeopleSizeSlider(appState: appState).frame(width: 100)
            Button { appState.changePeopleZoom(12) } label: { Image(systemName: "plus") }
                .help(TroveL10n.t("menu.zoom_in_cards", fallback: "放大卡片"))
            Button(TroveL10n.f("people.grid.columns", fallback: "%d 列", columns)) { appState.changePeopleZoom(0) }
                .monospacedDigit().help(TroveL10n.t("menu.reset_card_size", fallback: "重置卡片大小"))
        }
        .buttonStyle(.borderless).font(.caption).padding(.horizontal, 14)
        .frame(height: 36).troveGlassCapsule(interactive: true)
    }
}
