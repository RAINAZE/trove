import AppKit
import SwiftUI
import UniformTypeIdentifiers

private typealias Texts = DeliveryText

struct CustomerDeliveryView: View {
    @ObservedObject var app: AppState
    @ObservedObject private var vault = PrivacyVaultController.shared
    let ids: [String]
    let params: BackgroundExportController.FileExportParams?
    let export: (BackgroundExportController.FileExportParams) -> Void

    private enum Tab: String, CaseIterable { case review, responses, versions }
    @ViewState private var tab: Tab = .review
    @ViewState private var watermark = "Trove"
    @ViewState private var useProject = false
    @ViewState private var projectIDs: [String] = []
    @ViewState private var imported = false
    @ViewState private var status: String?
    @ViewState private var message: String?
    @ViewState private var completed = 0
    @ViewState private var job: Task<Void, Never>?
    @ViewState private var resultURL: URL?
    @ViewState private var preview: CustomerReviewPreview?
    @ViewState private var selected = Set<String>()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker(Texts.t("customer"), selection: $tab) {
                ForEach(Tab.allCases, id: \.rawValue) { Text(Texts.t($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().disabled(job != nil)
            if let message { AIWarningBanner(message) }
            switch tab {
            case .review: packagePanel
            case .responses: importPanel
            case .versions:
                if vault.isPrivacyShieldActive { Text(Texts.t("changed")) }
                else {
                    CustomerVersionsView(app: app, ids: ids, projectIDs: projectIDs, params: params, export: export)
                        .id(vault.stateRevision)
                }
            }
            if let status {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(status).foregroundStyle(.secondary)
                    Spacer()
                    Button(Texts.t("cancel")) { job?.cancel() }
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            projectIDs = app.activeProjectIDs
            if ids.isEmpty {
                useProject = !projectIDs.isEmpty
                if !useProject { tab = .responses }
            }
        }
        .troveOnChange(of: tab) { _, _ in message = nil }
        .onDisappear { job?.cancel() }
    }

    @ViewBuilder private var packagePanel: some View {
        let batch = useProject ? projectIDs : ids
        Label(Texts.t("packageTitle"), systemImage: "rectangle.stack.badge.person.crop")
            .font(.title3.bold())
        Text(Texts.t("privacy")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                if app.activeProjectID != nil {
                    Picker(Texts.t("source"), selection: $useProject) {
                        Text("\(Texts.t("selection")) · \(ids.count)").tag(false)
                        Text("\(Texts.t("project")) · \(projectIDs.count)").tag(true)
                    }
                } else {
                    Text("\(Texts.t("selection")) · \(ids.count)")
                }
                TextField(Texts.t("watermark"), text: $watermark).textFieldStyle(.roundedBorder)
                Text(Texts.t("optional")).font(.caption).foregroundStyle(.secondary)
            }
            .padding(10)
        }
        .disabled(job != nil)
        if job != nil {
            ProgressView(value: Double(completed), total: Double(max(1, batch.count)))
        }
        if let resultURL {
            Label(Texts.t("packageDone"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            Text(Texts.t("sendFolder")).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(Texts.t("open")) { NSWorkspace.shared.open(resultURL.appendingPathComponent("index.html")) }
                Button(Texts.t("reveal")) { NSWorkspace.shared.activateFileViewerSelecting([resultURL]) }
            }
        }
        Spacer()
        if batch.isEmpty { Text(Texts.t("empty")).foregroundStyle(.secondary) }
        HStack {
            Spacer()
            Button("\(Texts.t("build")) (\(batch.count))…") { build(batch) }
                .buttonStyle(.borderedProminent).disabled(batch.isEmpty || job != nil)
        }
    }

    private func build(_ batch: [String]) {
        guard let directory = TroveFilePanel.chooseDirectory(message: Texts.t("folder"), initialDirectory: params?.outDir) else { return }
        let url = directory.appendingPathComponent("Trove Review \(UUID().uuidString.prefix(8))", isDirectory: true)
        resultURL = nil
        completed = 0
        perform("building") {
            _ = try await app.createCustomerPackage(ids: batch, to: url, watermark: watermark) { amount in
                Task { @MainActor in completed = amount }
            }
            resultURL = url
        }
    }

    private func perform(_ label: String, _ work: @escaping @MainActor () async throws -> Void) {
        message = nil
        status = Texts.t(label)
        job = Task { @MainActor in
            defer { status = nil; job = nil }
            do { try await work() } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    @ViewBuilder private var importPanel: some View {
        HStack {
            Text(Texts.t("importTitle")).font(.title3.bold())
            Spacer()
            Button(Texts.t("chooseResponse")) {
                guard let url = TroveFilePanel.chooseFile(title: Texts.t("chooseResponse"), allowedContentTypes: [.json]) else { return }
                preview = nil
                imported = false
                perform("checking") {
                    let result = try await app.previewCustomerReview(url)
                    preview = result
                    selected = Set(result.rows.filter { $0.state == .ready || $0.state == .unchanged }.map(\.id))
                }
            }.disabled(job != nil)
        }
        if let preview {
            Text(preview.package.label).font(.headline)
            Text(Texts.t("conflictHelp")).font(.callout).foregroundStyle(.secondary)
            if preview.rows.isEmpty {
                Text(Texts.t("noChoices")).foregroundStyle(.secondary)
                Spacer()
            } else {
                List(preview.rows) { row in
                    Toggle(isOn: Binding(get: { selected.contains(row.id) }, set: { value in
                        if value { selected.insert(row.id) } else { selected.remove(row.id) }
                    })) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(String(format: "#%03d", row.number)).font(.body.monospacedDigit())
                                if let name = row.name { Text(name).lineLimit(1).truncationMode(.middle) }
                                Spacer()
                                Text(Texts.t(row.state.rawValue))
                                    .foregroundStyle(row.state == .conflict ? Color.orange : Color.secondary)
                            }
                            if let local = row.local {
                                let incoming = row.mark == .none ? Texts.t("noteOnly") : row.mark.label
                                Text("\(local.label)  →  \(incoming)").font(.caption).foregroundStyle(.secondary)
                                if !row.note.isEmpty { Text(row.note).fixedSize(horizontal: false, vertical: true) }
                            }
                        }
                    }.toggleStyle(.checkbox).disabled(row.state == .unavailable)
                }
                if !app.isWritable { AIWarningBanner(app.readOnlyReasonMessage) }
                HStack {
                    Spacer()
                    Button("\(Texts.t("apply")) (\(selected.count))") {
                        do {
                            try preview.apply(to: app, selected: selected)
                            self.preview = nil
                            imported = true
                            selected.removeAll()
                        } catch { message = error.localizedDescription }
                    }.buttonStyle(.borderedProminent).disabled(selected.isEmpty)
                }
            }
        } else {
            if imported { Label(Texts.t("imported"), systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            Text(Texts.t("importHelp")).foregroundStyle(.secondary)
            Spacer()
        }
    }
}

private struct CustomerVersionsView: View {
    @ObservedObject var app: AppState
    let ids: [String]
    let projectIDs: [String]
    let params: BackgroundExportController.FileExportParams?
    let export: (BackgroundExportController.FileExportParams) -> Void

    private enum Membership: String, CaseIterable { case selection, project, previous }
    private struct Key: Equatable {
        let id: String
        let source: Membership
        let original: Bool
    }
    @ViewState private var versions: [DeliveryVersion] = []
    @ViewState private var versionID = ""
    @ViewState private var membership: Membership = .previous
    @ViewState private var original = true
    @ViewState private var loaded = false
    @ViewState private var message: String?
    @ViewState private var rows: [DeliveryChange] = []
    @ViewState private var current: BackgroundExportController.FileExportParams?
    @ViewState private var sources: DeliveryManifest.Sources?
    @ViewState private var folder: URL?
    @ViewState private var trace: DeliveryChange?

    var body: some View {
        let key = Key(id: versionID, source: membership, original: original)
        VStack(alignment: .leading, spacing: 12) {
            if let message { AIWarningBanner(message) }
            if !loaded {
                ProgressView()
            } else if versions.isEmpty {
                Text(Texts.t("noVersions")).foregroundStyle(.secondary)
                Spacer()
            } else {
                Picker(Texts.t("baseline"), selection: $versionID) {
                    ForEach(versions) { Text($0.label).tag($0.id) }
                }
                Picker(Texts.t("source"), selection: $membership) {
                    if !ids.isEmpty { Text("\(Texts.t("selection")) · \(ids.count)").tag(Membership.selection) }
                    if !projectIDs.isEmpty {
                        Text("\(Texts.t("project")) · \(projectIDs.count)").tag(Membership.project)
                    }
                    Text(Texts.t("previous")).tag(Membership.previous)
                }
                Toggle(Texts.t("reuse"), isOn: $original)
                Text(Texts.t("changeHelp")).font(.caption).foregroundStyle(.secondary)
                if let version = versions.first(where: { $0.id == versionID }), let current {
                    versionRows(version, current)
                } else if message == nil { ProgressView() }
            }
        }
        .task {
            guard let db = app.workRecordDB else { return }
            do {
                let project = app.activeProjectID
                let all = try await Task.detached(priority: .userInitiated) { try DeliveryVersion.load(db) }.value
                guard db.library === app.libHandle, !Task.isCancelled else { return }
                versions = all.filter { project == nil || project == $0.projectID }
                if !ids.isEmpty { membership = .selection }
                else if !projectIDs.isEmpty { membership = .project }
                versionID = versions.first?.id ?? ""
            } catch { message = error.localizedDescription }
            loaded = true
        }
        .task(id: key) { await compare(key) }
    }

    @ViewBuilder private func versionRows(_ version: DeliveryVersion, _ options: BackgroundExportController.FileExportParams) -> some View {
        let counts = Dictionary(grouping: rows, by: \.state).mapValues(\.count)
        let changed = (counts[.added] ?? 0) + (counts[.modified] ?? 0) + (counts[.failed] ?? 0)
        HStack(spacing: 10) {
            ForEach([DeliveryChange.State.unchanged, .modified, .added, .failed, .removed, .unavailable], id: \.rawValue) { state in
                Text("\(Texts.t(state.rawValue)) \(counts[state] ?? 0)").font(.subheadline.monospacedDigit())
            }
        }
        List(rows) { row in
            HStack {
                Text(String(format: "#%03d", row.sequence)).font(.body.monospacedDigit())
                Text(row.name ?? "—").lineLimit(1).truncationMode(.middle)
                Spacer()
                if let reason = row.reason {
                    Text(Texts.t("failure." + reason.rawValue)).foregroundStyle(.orange)
                } else {
                    Text(Texts.t(row.state.rawValue)).foregroundStyle(.secondary)
                }
                if row.exportable && row.state != .added && row.state != .failed {
                    Button { trace = row } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                    .buttonStyle(.borderless)
                    .help(Texts.t("trace"))
                    .accessibilityLabel(Texts.t("trace"))
                }
            }
        }
        .sheet(item: $trace) { row in
            DeliveryBoardTraceView(app: app, version: version, versions: versions, row: row)
        }
        HStack {
            Text((folder ?? options.outDir).path).truncationMode(.middle).lineLimit(1).font(.caption)
            Spacer()
            Button(Texts.t("chooseFolder")) {
                if let url = TroveFilePanel.chooseDirectory(initialDirectory: folder ?? options.outDir) { folder = url }
            }
        }
        HStack {
            Spacer()
            Button(Texts.t("all")) { send(version, options, onlyChanges: false) }
                .disabled(rows.allSatisfy { !$0.exportable })
            Button("\(Texts.t("changes")) (\(changed))") { send(version, options, onlyChanges: true) }
                .buttonStyle(.borderedProminent).disabled(changed == 0)
        }
    }

    private func compare(_ key: Key) async {
        guard let lib = app.libHandle, let version = versions.first(where: { $0.id == key.id }) else { return }
        current = nil
        message = nil
        guard let params else { message = Texts.t("settings"); return }
        let selected: [String]
        switch key.source {
        case .selection: selected = ids
        case .project: selected = projectIDs
        case .previous: selected = version.orderedIDs
        }
        let scope = DeliveryManifest.Sources(app, lib: lib)
        do {
            let options = key.original ? version.originalOptions(to: params.outDir) : params
            let result = try await Task.detached(priority: .userInitiated) {
                try lib.compareDelivery(version: version, ids: selected, options: options, sources: scope)
            }.value
            guard !Task.isCancelled, scope.allowsCustomerDelivery(in: app, lib: lib) else { return }
            rows = result
            sources = scope
            current = options
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }

    private func send(_ version: DeliveryVersion, _ options: BackgroundExportController.FileExportParams, onlyChanges: Bool) {
        guard let lib = app.libHandle, sources?.allowsCustomerDelivery(in: app, lib: lib) == true else {
            message = Texts.t("changed")
            return
        }
        var result = options.redelivery(from: version, changes: rows, onlyChanges: onlyChanges)
        if let folder { result.outDir = folder }
        export(result)
    }
}
