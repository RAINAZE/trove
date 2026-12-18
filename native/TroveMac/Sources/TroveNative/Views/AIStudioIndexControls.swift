import SwiftUI

struct AIStudioIndexControls: View {
    @ObservedObject var app: AppState
    let face: Bool
    let task: AIIndexReceipt?
    @ViewState private var expanded = false
    @ViewState private var preparation: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if task?.interrupted != true {
                    scopeMenu(only: true)
                    scopeMenu(only: false)
                }
                if preparation != nil { ProgressView().controlSize(.small) }
                if let task {
                    if task.interrupted {
                        Button(AIRecoveryText.t("resume")) { resume(task) }
                            .buttonStyle(.borderedProminent)
                    }
                    if !task.failures.isEmpty {
                        Button(TroveL10n.f("semantic.scope.failureCount", fallback: "上次未完成 %d 项", task.failures.count)) {
                            expanded.toggle()
                        }
                    }
                    Spacer()
                    Button(AIRecoveryText.t("dismiss")) {
                        if face { app.faceEngine.dismissRecovery() } else { app.semanticEngine.dismissRecovery() }
                    }
                }
            }
            if let task {
                if task.interrupted {
                    if let total = task.total, let done = task.completed, total > 0 {
                        Text(TroveL10n.f("ai.recovery.processed", fallback: "上次处理 %d / %d 项", done, total)).monospacedDigit()
                    }
                    Text(task.error ?? AIRecoveryText.t(task.stage == nil ? "paused" : "retained"))
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if expanded && !task.failures.isEmpty {
                    List(task.failures.keys.sorted(), id: \.self) { id in
                        if let index = app.itemIndex(forItemId: id), app.isAIIndexingAllowed(itemIdx: index),
                           let library = app.libHandle,
                           !VaultCacheGate.shared.isVaultAsset(itemIdx: index, itemId: id, lib: library, libraryPath: app.libraryPath) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(app.workspaceTitle(id)).lineLimit(1)
                                    Text(task.failures[id] ?? "").lineLimit(2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if !task.interrupted {
                                    Button(SemanticText.label("retryOne")) { retry([id]) }.buttonStyle(.borderless)
                                }
                            }
                        }
                    }.listStyle(.plain).frame(height: 128)
                    if !task.interrupted {
                        Button(SemanticText.label("retryFailed")) { retry(Array(task.failures.keys)) }
                    }
                }
            }
        }.controlSize(.small).font(.caption)
        .onDisappear { preparation?.cancel() }
    }

    private func scopeMenu(only: Bool) -> some View {
        Menu(AIRecoveryText.t(only ? "only" : "priority")) {
            Button(AIRecoveryText.t("scope")) { prepare(only: only, raw: nil) }
                .disabled(VisibleQuery(app) == nil)
            Button(AIRecoveryText.t("selection")) { run(app.selectedItemIds(), only: only) }
            Button(AIRecoveryText.t("project")) { run(app.activeProjectIDs, only: only) }
            Button(AIRecoveryText.t("review")) { run(app.review.ids, only: only) }
            if !app.workbench.lists.isEmpty {
                Menu(AIRecoveryText.t("list")) {
                    ForEach(app.workbench.lists) { list in
                        Button(list.name) { run(list.assets.ids, only: only) }
                    }
                }
            }
            Divider()
            Button(AIRecoveryText.t("raw")) { prepare(only: only, raw: true) }
            Button(AIRecoveryText.t("image")) { prepare(only: only, raw: false) }
        }
        .fixedSize()
        .disabled(preparation != nil)
    }

    private func run(_ ids: [String], only: Bool) {
        guard !ids.isEmpty else {
            app.showToast(AIRecoveryText.t("empty"), severity: .warning)
            return
        }
        if only {
            retry(ids)
        } else if face {
            app.faceEngine.scanLibrary(appState: app, priority: ids)
        } else {
            app.semanticEngine.buildIndex(appState: app, packId: app.aiModels.activeSemanticPackId, priority: ids)
        }
    }

    private func prepare(only: Bool, raw: Bool?) {
        guard let library = app.libHandle else { return }
        let revision = library.rev
        let blocked = app.restrictedAIFolderIds()
        let path = app.libraryPath
        let visibility = app.privacyVault.stateRevision
        let results = raw == nil ? VisibleQuery(app) : nil
        let facesOnly = face
        let model = face ? app.aiModels.activeFacePackId : app.aiModels.activeSemanticPackId
        preparation = Task { @MainActor in
            defer { preparation = nil }
            do {
                let worker = Task.detached(priority: .utility) {
                    guard let raw else {
                        guard let results, let ids = results.ids.read(results.query) else {
                            throw WorkflowReadFailure(message: AIRecoveryText.t("scopeChanged"))
                        }
                        return ids
                    }
                    let scope = try SemanticIndexPlan.read(library: library, revision: revision, libraryPath: path,
                                                           blocked: blocked, targets: nil, limit: 0, facesOnly: facesOnly)
                    return scope.jobs.compactMap { job -> String? in
                        let ext = AICoreMLSupport.normalizedExtension(job.source.ext)
                        let isRaw = AssetTaxonomy.rawExts.contains(ext)
                        return raw ? (isRaw ? job.id : nil) : (!isRaw && AssetTaxonomy.imageExts.contains(ext) ? job.id : nil)
                    }
                }
                let ids = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled, app.libHandle === library, library.rev == revision,
                      app.privacyVault.stateRevision == visibility, app.restrictedAIFolderIds() == blocked,
                      results?.isCurrent(in: app) != false,
                      model == (face ? app.aiModels.activeFacePackId : app.aiModels.activeSemanticPackId) else { return }
                run(ids, only: only)
            } catch {
                if !Task.isCancelled, app.libHandle === library { app.showToast(error.localizedDescription, severity: .warning) }
            }
        }
    }

    private func retry(_ ids: [String]) {
        if face {
            app.faceEngine.scanLibrary(appState: app, targets: ids)
        } else {
            app.semanticEngine.buildIndex(appState: app, packId: app.aiModels.activeSemanticPackId,
                                           targetIDs: ids)
        }
    }

    private func resume(_ receipt: AIIndexReceipt) {
        if face {
            app.faceEngine.scanLibrary(appState: app, forceRescan: receipt.stage != nil, limit: receipt.limit, resume: receipt)
        } else {
            app.semanticEngine.buildIndex(appState: app, packId: app.aiModels.activeSemanticPackId,
                                           forceRebuild: receipt.stage != nil, mode: receipt.mode, limit: receipt.limit, resume: receipt)
        }
    }
}


struct AIStudioVideoRecovery: View {
    @ObservedObject var app: AppState
    @ObservedObject var engine: SemanticSearchEngine
    @ViewState private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(AIRecoveryText.t("videoTitle"), systemImage: "film")
                Spacer()
                if engine.isIndexingVideoKeyframes {
                    ProgressView().controlSize(.small)
                    Button(AIRecoveryText.t("videoPause")) { engine.cancelVideoKeyframeIndexing() }
                } else if let task = engine.videoRecovery {
                    if !task.failures.isEmpty {
                        Button(TroveL10n.f("semantic.scope.failureCount", fallback: "上次未完成 %d 项", task.failures.count)) {
                            expanded.toggle()
                        }
                    }
                    Button(task.interrupted ? AIRecoveryText.t("resume") : SemanticText.label("retryFailed")) {
                        engine.indexVideoKeyframes(appState: app, packId: app.aiModels.activeSemanticPackId, resume: task)
                    }
                    Button(AIRecoveryText.t("dismiss")) { engine.dismissVideoRecovery() }
                }
            }
            if let task = engine.videoRecovery, !engine.isIndexingVideoKeyframes {
                if task.interrupted, let done = task.completed, let total = task.total {
                    Text(TroveL10n.f("ai.recovery.processed", fallback: "上次处理 %d / %d 项", done, total))
                }
                if let error = task.error { Text(error).foregroundStyle(.secondary) }
                if expanded && !task.failures.isEmpty {
                    List(task.failures.keys.sorted(), id: \.self) { id in
                        if let index = app.itemIndex(forItemId: id), app.isAIIndexingAllowed(itemIdx: index),
                           let library = app.libHandle,
                           !VaultCacheGate.shared.isVaultAsset(itemIdx: index, itemId: id, lib: library, libraryPath: app.libraryPath) {
                            VStack(alignment: .leading) {
                                Text(app.workspaceTitle(id)).lineLimit(1)
                                Text(task.failures[id] ?? "").foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listStyle(.plain).frame(height: 100)
                }
            }
        }
        .font(.caption).controlSize(.small)
    }
}
