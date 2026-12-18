import SwiftUI

struct InboxDuplicateEvidence: View {
    let app: AppState
    @ObservedObject var controller: DuplicateScanController
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let result = controller.scanResult, controller.revision == app.libHandle?.rev,
               controller.vaultRevision == app.privacyVault.stateRevision, result.mode != "companions" {
                let ignored = DuplicateIgnoreWhitelistStore.load(for: app.libraryPath)
                let visible = result.groups.filter { !ignored.contains(DuplicateIgnoreWhitelistStore.signature(for: $0.items.map(\.id))) }
                Text(controller.mode.label + " · \(visible.count)").font(.headline)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(visible) { group in
                            HStack {
                                Text(group.items.prefix(3).map(\.name).joined(separator: " · ")).lineLimit(1)
                                Spacer()
                                Button(FilingText.t("view") + " (\(group.items.count))") {
                                    app.workbench.showStudio = false
                                    app.browseWorkIDs(group.items.map(\.id), title: controller.mode.label)
                                }
                            }
                            Divider()
                        }
                    }
                }
            } else {
                Text(FilingText.t("scanFirst")).foregroundStyle(.secondary)
                Spacer()
            }
            Button(FilingText.t("openDuplicates")) {
                app.workbench.showStudio = false
                if controller.mode == .companions { controller.mode = .exact; controller.startScan(appState: app) }
                app.openBatchSheet(.duplicates)
            }.disabled(controller.isScanning || controller.isMerging)
        }
    }
}

struct InboxPeopleEvidence: View {
    let app: AppState
    @ObservedObject var engine: FaceRecognitionEngine
    var body: some View {
        let catalog = app.visiblePeopleCatalog
        let pairs = catalog.suggestions(engine.mergeSuggestions)
        VStack(alignment: .leading, spacing: 10) {
            Text(PeopleText.t("review.title") + " · \(pairs.count)").font(.headline)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(pairs) { pair in
                        if let left = catalog.byID[pair.pidA], let right = catalog.byID[pair.pidB] {
                            HStack {
                                Text(left.displayLabel + " · " + right.displayLabel)
                                Spacer()
                                Text("\(Int((pair.similarity * 100).rounded()))%").monospacedDigit()
                            }
                            Divider()
                        }
                    }
                }
            }
            Button(PeopleText.t("review.title")) {
                app.workbench.showStudio = false
                app.setScope(.people)
                app.peopleBrowseState.reviewing = true
            }.disabled(pairs.isEmpty)
        }
    }
}

struct InboxIndexEvidence: View {
    let app: AppState
    @ObservedObject var semantic: SemanticSearchEngine
    @ObservedObject var faces: FaceRecognitionEngine
    @ViewState private var rows: [SemanticCandidate] = []
    @ViewState private var refresh = 0
    @ViewState private var message = ""
    @ViewState private var loading = false
    private func t(_ key: String) -> String { FilingText.t(key) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(t("indexing") + " · \(rows.count)").font(.headline)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button(t("reload")) { refresh += 1 }
            }
            if app.isInPlaceOfflineReadOnly { Text(t("offline")).foregroundStyle(.orange) }
            if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(rows) { item in
                        let cloud = cloudOnly(item.id)
                        let sem = semantic.indexFailures[item.id]
                        let face = faces.recovery?.failures[item.id]
                        VStack(alignment: .leading) {
                            Button(app.libHandle?.itemBrief(itemIdx: item.index)?.name ?? item.id) {
                                app.workbench.showStudio = false
                                app.browseWorkIDs([item.id], title: t("indexing"))
                            }
                            if let sem { Text(t("semantic") + " · " + sem).font(.caption) }
                            if let face { Text(t("face") + " · " + face).font(.caption) }
                            if cloud {
                                Button(t("download")) {
                                    Task { _ = await app.hydrateItems(ids: [item.id]); refresh += 1 }
                                }
                            } else if !app.isInPlaceOfflineReadOnly {
                                HStack {
                                    if sem != nil {
                                        Button(t("retrySearch")) {
                                            semantic.buildIndex(appState: app, packId: app.aiModels.activeSemanticPackId, targets: [item])
                                        }.disabled(semantic.isBuilding)
                                    }
                                    if face != nil {
                                        Button(t("retryFaces")) { faces.scanLibrary(appState: app, targets: [item.id]) }
                                            .disabled(faces.isScanning)
                                    }
                                }
                            }
                        }
                        Divider()
                    }
                }
            }
        }
        .task(id: "\(refresh)-\(semantic.indexFailures.count)-\(faces.recovery?.failures.count ?? 0)-\(app.privacyVault.stateRevision)") {
            guard let lib = app.libHandle else { return }
            loading = true
            rows = []
            message = ""
            let revision = lib.rev
            let blocked = app.restrictedAIFolderIds()
            let failures = semantic.indexFailures.merging(faces.recovery?.failures ?? [:]) { a, _ in a }
            let entries = semantic.scopeEntries()
            let cloud = app.cloudItemResidencyById
            let index = app.itemIndexMap(for: lib)
            do {
                let result = try await Task.detached(priority: .utility) {
                    let candidates = Set(failures.keys).union(cloud.compactMap { id, status -> String? in
                        if case .cloudOnly = status { return id }
                        return nil
                    })
                    return try SemanticCoverage.measure(library: lib, revision: revision, query: nil,
                        selected: candidates.compactMap { index[$0] }.sorted(), blocked: blocked, entries: entries, failures: failures)
                }.value
                guard !Task.isCancelled, app.libHandle === lib else { return }
                rows = result.failed + result.pending
            } catch { message = error.localizedDescription }
            loading = false
        }
    }

    private func cloudOnly(_ id: String) -> Bool {
        if case .cloudOnly = app.cloudItemResidencyById[id] { return true }
        return false
    }
}
