import SwiftUI

enum SemanticText {
    static func label(_ key: String) -> String {
        TroveL10n.t("semantic.scope." + key, fallback: key)
    }
}

struct SemanticEvidenceRow: View {
    let app: AppState
    let index: UInt32
    let id: String

    var body: some View {
        let sources = app.resultEvidence(index: index, id: id)
        if !sources.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Label(SemanticText.label("why"), systemImage: "magnifyingglass")
                    .font(.caption.weight(.medium))
                Text(sources.map(SemanticText.label).joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

struct SemanticScopeView: View {
    @ObservedObject var app: AppState
    @ObservedObject var engine: SemanticSearchEngine
    @ObservedObject var selection: SelectionState
    @ViewState private var expanded = false
    @ViewState private var selectedOnly = false
    @ViewState private var coverage: SemanticCoverage?
    @ViewState private var error: String?
    @ViewState private var showMissing = false
    @ViewState private var refresh = 0

    private struct Snapshot: Equatable {
        let library: String
        let revision: UInt64?
        let generation: UInt64
        let vault: UInt64
        let model: String
        let selected: Bool
        let selection: Set<UInt32>
        let refresh: Int
    }

    var body: some View {
        let useSelection = selectedOnly && !selection.selectedItemIndices.isEmpty
        let snapshot = Snapshot(library: app.workbench.libraryID, revision: app.libHandle?.rev,
                                generation: app.queryLifecycle.generation, vault: app.privacyVault.stateRevision,
                                model: engine.modelId, selected: useSelection,
                                selection: useSelection ? selection.selectedItemIndices : [], refresh: refresh)
        DisclosureGroup(isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if !selection.selectedItemIndices.isEmpty {
                        Picker(SemanticText.label("range"), selection: $selectedOnly) {
                            Text(SemanticText.label("scope")).tag(false)
                            Text(SemanticText.label("selected")).tag(true)
                        }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    }
                    if let error {
                        HStack {
                            Text(error).foregroundStyle(.secondary)
                            Button(SemanticText.label("refresh")) { refresh += 1 }
                        }
                    } else if let coverage {
                        summary(coverage)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .task(id: snapshot) {
                    coverage = nil
                    error = nil
                    showMissing = false
                    do {
                        let result = try await app.semanticCoverage(selectionOnly: useSelection)
                        if !Task.isCancelled { coverage = result }
                    } catch {
                        if !Task.isCancelled { self.error = error.localizedDescription }
                    }
                }
            }
        } label: {
            HStack {
                Text(SemanticText.label("coverage")).fontWeight(.medium)
                Text(app.currentScopeTitle).foregroundStyle(.secondary).lineLimit(1)
                if !engine.indexFailures.isEmpty {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                        .accessibilityLabel(SemanticText.label("failed"))
                }
            }
        }
        .font(.caption).controlSize(.small)
    }

    @ViewBuilder private func summary(_ result: SemanticCoverage) -> some View {
        HStack {
            Text(TroveL10n.f("semantic.scope.progress", fallback: "已索引 %@ / %@ 项，待补齐 %@ 项",
                             TroveFormat.count(result.indexed), TroveFormat.count(result.total),
                             TroveFormat.count(result.missing.count)))
                .monospacedDigit()
            Spacer()
            if !result.missing.isEmpty {
                Button(SemanticText.label("fill")) { run(result.missing) }
            }
        }
        if result.total > 0 {
            AICoverageMeter(current: result.indexed, total: result.total)
        }
        Text(SemanticText.label("scopeHelp"))
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if !result.failed.isEmpty {
            HStack {
                Text(TroveL10n.f("semantic.scope.failureCount", fallback: "上次未完成 %d 项", result.failed.count))
                Button(SemanticText.label("retryFailed")) { run(result.failed) }
            }
        }
        if !result.missing.isEmpty || !result.failed.isEmpty {
            Button(showMissing ? SemanticText.label("collapse") : SemanticText.label("review")) {
                showMissing.toggle()
            }
            .buttonStyle(.link)
            if showMissing {
                List {
                    ForEach(result.failed) { candidate in row(candidate, error: engine.indexFailures[candidate.id]) }
                    ForEach(result.pending) { candidate in row(candidate, error: nil) }
                }
                .frame(height: 164).listStyle(.plain)
            }
        }
    }

    @ViewBuilder private func row(_ candidate: SemanticCandidate, error: String?) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(app.workspaceTitle(candidate.id)).lineLimit(1)
                if let error {
                    Text(error).foregroundStyle(.secondary).lineLimit(2).help(error)
                }
            }
            Spacer()
            Button(error == nil ? SemanticText.label("indexOne") : SemanticText.label("retryOne")) {
                run([candidate])
            }.buttonStyle(.borderless)
        }
    }

    private func run(_ items: [SemanticCandidate]) {
        engine.buildIndex(appState: app, packId: app.aiModels.activeSemanticPackId, targets: items)
    }
}
