import AppKit
import SwiftUI

extension SelectionSummary {
    @MainActor func select(_ indices: [UInt32], in appState: AppState) {
        guard let first = indices.first, isCurrent(in: appState) else { return }
        let subset = Set(indices)
        let primary = appState.primarySelectedIndex.flatMap { subset.contains($0) ? $0 : nil } ?? first
        appState.setSelection(subset, primary: primary)
        appState.wallView?.ensureItemVisible(primary, smooth: false)
    }

    @MainActor func isCurrent(in appState: AppState) -> Bool {
        guard let lib = appState.libHandle, ObjectIdentifier(lib) == library,
              revision == lib.rev, selection == appState.selectedItemIndices else {
            appState.showToast(TroveL10n.t("organize.changed", fallback: "素材已变化，请刷新后重试。"), severity: .warning)
            return false
        }
        return true
    }
}

struct BatchDistributionView: View {
    @ObservedObject var appState: AppState
    let summary: SelectionSummary

    private func score(_ index: Int) -> String {
        index == 0 ? TroveL10n.t("organize.unrated", fallback: "未评分") : "\(index) ★"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Menu {
                    ForEach(0..<6, id: \.self) { index in
                        let group = summary.stars[index]
                        Button("\(score(index))  ·  \(group.count)") { summary.select(group, in: appState) }
                            .disabled(group.isEmpty)
                    }
                } label: {
                    Text(TroveL10n.t("organize.scores", fallback: "按评分查看"))
                }
                Menu {
                    ForEach(TriageFlag.allCases) { flag in
                        let group = summary.flags[flag] ?? []
                        Button("\(InspectorTriagePicker.label(for: flag))  ·  \(group.count)") {
                            summary.select(group, in: appState)
                        }.disabled(group.isEmpty)
                    }
                } label: {
                    Text(TroveL10n.t("organize.flags", fallback: "按审片查看"))
                }
            }
            if !summary.stars[0].isEmpty {
                Menu {
                    ForEach(1...5, id: \.self) { rating in
                        Button(score(rating)) {
                            guard summary.isCurrent(in: appState) else { return }
                            appState.updateItems(ids: summary.itemIDs(summary.stars[0]), spec: ["star": rating])
                        }
                    }
                } label: {
                    Text(TroveL10n.f("organize.fill_scores", fallback: "只填写未评分的 %lld 项", summary.stars[0].count))
                }
                .disabled(!appState.isWritable)
            }
            if let unmarked = summary.flags[.none], !unmarked.isEmpty {
                Menu {
                    ForEach([TriageFlag.pick, .reject]) { flag in
                        Button(InspectorTriagePicker.label(for: flag)) {
                            guard summary.isCurrent(in: appState) else { return }
                            appState.setTriage(flag, forItemIds: summary.itemIDs(unmarked))
                        }
                    }
                } label: {
                    Text(TroveL10n.f("organize.fill_flags", fallback: "只标记未审的 %lld 项", unmarked.count))
                }
                .disabled(!appState.isWritable)
            }
        }
        .controlSize(.small)
        .font(.caption)
    }
}

struct BatchMembershipEditor: View {
    typealias Row = SelectionSummary.Membership
    @ObservedObject var appState: AppState
    let summary: SelectionSummary
    @Binding var draft: String

    private struct Change: Identifiable {
        let id = UUID()
        let revision: UInt64
        let details: String
        let apply: @MainActor () -> Void
    }

    @ViewState private var change: Change?
    @ViewState private var rename: Row?
    @ViewState private var destination = ""
    @ViewState private var search = ""
    @ViewState private var filter = 0
    @ViewState private var pinnedKeys: Set<Row.Key>?
    @ViewState private var expanded = false

    private var visibleRows: [Row] {
        summary.order.compactMap { key in
            guard let row = summary.rows[key],
                  search.isEmpty || row.name.localizedCaseInsensitiveContains(search) else { return nil }
            if let pinnedKeys, !pinnedKeys.contains(key) { return nil }
            return row
        }
    }

    private var common: [Row.Key] {
        summary.order.filter { summary.rows[$0]?.members.count == summary.count }
    }

    var body: some View {
        let rows = visibleRows
        let shared = common
        let commonTags = shared.compactMap { key -> String? in
            if case .tag = key { return summary.rows[key]?.name }
            return nil
        }
        let commonFolders = shared.compactMap { key -> String? in
            if case .folder(let id) = key { return id }
            return nil
        }
        VStack(alignment: .leading, spacing: 8) {
            InspectorTagAutocompleteInput(
                appState: appState, text: $draft, excludingTags: Set(commonTags),
                placeholder: TroveL10n.t("inspector.s2.batch.add_tags_placeholder", fallback: "批量添加标签（回车确认）…"),
                isDisabled: !appState.isWritable,
                helpText: appState.isWritable
                    ? TroveL10n.t("inspector.s2.batch.add_tags_help", fallback: "输入标签后按回车批量添加（支持自动补全）")
                    : appState.readOnlyReasonMessage,
                onCommitTags: addTags
            )
            if !appState.writableFolders.isEmpty {
                FolderPickerMenu(
                    folders: appState.writableFolders, checkedFolderIds: Set(commonFolders),
                    isDisabled: !appState.isWritable
                ) { folder in
                    addFolder(folder.id)
                } label: {
                    Label(TroveL10n.t("organize.file", fallback: "补齐文件夹归属…"), systemImage: "folder.badge.plus")
                        .font(.caption).frame(maxWidth: .infinity, minHeight: 24)
                }
            }
            if !summary.order.isEmpty {
                TextField(TroveL10n.t("organize.search", fallback: "查找标签或文件夹"), text: $search)
                    .textFieldStyle(.roundedBorder).controlSize(.small)
                Picker("", selection: $filter) {
                    Text(TroveL10n.t("organize.all", fallback: "全部")).tag(0)
                    Text(TroveL10n.t("organize.partial", fallback: "部分")).tag(1)
                    Text(TroveL10n.t("organize.shared", fallback: "共有")).tag(2)
                }.pickerStyle(.segmented).labelsHidden().controlSize(.small)
                    .troveOnChange(of: filter) { _, mode in
                        // Freeze the visible cohort until the user changes the filter or refreshes.
                        pinnedKeys = mode == 0 ? nil : Set(summary.order.filter { key in
                            let isShared = summary.rows[key]?.members.count == summary.count
                            return mode == 2 ? isShared : !isShared
                        })
                    }
                Text(TroveL10n.t("organize.legend", fallback: "名称与数量可查看选区 · ＋ 补齐 · − 移除"))
                    .font(.caption2).foregroundStyle(.secondary)
                LazyVStack(spacing: 3) {
                    ForEach(expanded ? rows[...] : rows.prefix(8)) { row in
                        membershipRow(row)
                    }
                }
                if rows.count > 8 {
                    Button(expanded ? TroveL10n.t("organize.less", fallback: "收起")
                           : TroveL10n.f("organize.more", fallback: "展开全部 %lld 项", rows.count)) {
                        expanded.toggle()
                    }
                    .font(.caption).buttonStyle(.link)
                }
                if rows.isEmpty {
                    Text(TroveL10n.t("organize.no_matches", fallback: "没有符合条件的标签或文件夹"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .alert(TroveL10n.t("organize.preview", fallback: "核对本次修改"), isPresented: Binding(
            get: { change != nil }, set: { if !$0 { change = nil } }
        ), presenting: change) { pending in
            Button(TroveL10n.t("organize.apply", fallback: "应用修改")) {
                guard pending.revision == appState.extendedMeta.revision else {
                    appState.showToast(TroveL10n.t("organize.changed", fallback: "素材已变化，请刷新后重试。"), severity: .warning)
                    return
                }
                if summary.isCurrent(in: appState) { pending.apply() }
            }
            Button(TroveL10n.t("organize.cancel", fallback: "取消"), role: .cancel) {}
        } message: { pending in
            Text(pending.details)
        }
        .sheet(item: $rename) { row in
            TextInputSheet(
                title: TroveL10n.f("organize.rename_title", fallback: "仅在选区内替换「%@」· %lld 项", row.name, row.members.count),
                placeholder: TroveL10n.t("organize.target", fallback: "输入新标签或已有标签进行合并"),
                confirmTitle: TroveL10n.t("organize.replace", fallback: "替换"), text: $destination,
                onCancel: { rename = nil },
                onConfirm: {
                    defer { rename = nil }
                    let tags = appState.canonicalTags([destination])
                    guard summary.isCurrent(in: appState), let tag = tags.first, tag != row.name else { return }
                    appState.updateItems(ids: summary.itemIDs(row.members), spec: ["removeTags": [row.name], "addTags": tags])
                }
            )
        }
    }

    private func membershipRow(_ row: Row) -> some View {
        let active = row.members.count
        let missing = summary.count - active
        let folder: String? = {
            if case .folder(let id) = row.id { return id }
            return nil
        }()
        let writable = appState.isWritable && (folder.map {
            guard let f = appState.summary.folderById[$0] else { return false }
            return !(appState.isInPlaceLibrary && f.isPhysicalFS)
        } ?? true)
        let haveTitle = TroveL10n.f("organize.have", fallback: "查看已有的 %lld 项", active)
        let lackTitle = TroveL10n.f("organize.lack", fallback: "查看缺少的 %lld 项", missing)
        let fillTitle = TroveL10n.f("organize.fill", fallback: "补齐缺少的 %lld 项", missing)
        let removeTitle = TroveL10n.f("organize.remove", fallback: "仅从已有的 %lld 项移除", active)
        return HStack(spacing: 2) {
            Button { summary.select(row.members, in: appState) } label: {
                HStack(spacing: 4) {
                    Image(systemName: folder == nil ? "number" : "folder").foregroundStyle(.secondary)
                    Text(row.name).lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(active == 0).help(row.name + " · " + haveTitle)
            Menu {
                Button(haveTitle) { summary.select(row.members, in: appState) }.disabled(active == 0)
                Button(lackTitle) {
                    summary.select(Array(summary.selection.subtracting(row.members)), in: appState)
                }.disabled(missing == 0)
            } label: {
                Text("\(active)/\(summary.count)").monospacedDigit()
                    .foregroundStyle(missing == 0 ? Color.secondary : Color.accentColor)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(haveTitle + " · " + lackTitle)
            Button {
                if let folder { addFolder(folder) } else { addTags([row.name], clearDraft: false) }
            } label: { Image(systemName: "plus").frame(width: 23, height: 24).contentShape(Rectangle()) }
            .disabled(!writable || missing == 0)
            .help(fillTitle).accessibilityLabel(fillTitle)
            Button {
                guard summary.isCurrent(in: appState) else { return }
                let ids = summary.itemIDs(row.members)
                if let folder {
                    appState.updateItems(ids: ids, spec: ["removeFolders": [folder]])
                } else {
                    appState.removeTags([row.name], fromItemIds: ids)
                }
            } label: { Image(systemName: "minus").frame(width: 23, height: 24).contentShape(Rectangle()) }
            .disabled(!writable || active == 0)
            .help(removeTitle).accessibilityLabel(removeTitle)
            Menu {
                if folder == nil {
                    Button(TroveL10n.t("organize.rename", fallback: "在选区内重命名或合并…")) {
                        destination = row.name
                        rename = row
                    }.disabled(!writable || active == 0)
                }
                Button(TroveL10n.t("organize.copy", fallback: "复制名称")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.name, forType: .string)
                }
            } label: { Image(systemName: "ellipsis").frame(width: 20, height: 24) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .font(.caption).buttonStyle(.borderless)
    }

    private func addTags(_ values: [String]) { addTags(values, clearDraft: true) }

    private func addTags(_ values: [String], clearDraft: Bool) {
        guard summary.isCurrent(in: appState) else { return }
        let tags = appState.canonicalTags(values)
        var affected = Set<UInt32>()
        var details: [String] = []
        for tag in tags {
            let missing = summary.selection.subtracting(summary.rows[.tag(tag.lowercased())]?.members ?? [])
            affected.formUnion(missing)
            details.append("#\(tag)  +\(missing.count)")
        }
        guard !affected.isEmpty else {
            appState.showToast(TroveL10n.t("organize.unchanged", fallback: "所选素材均已具备，无需修改。"))
            return
        }
        let ids = summary.itemIDs(affected)
        let apply: @MainActor () -> Void = {
            if appState.appendTags(tags, toItemIds: ids), clearDraft { draft = "" }
        }
        if tags.count == 1 { apply() } else {
            change = Change(revision: appState.extendedMeta.revision, details: details.joined(separator: "\n"), apply: apply)
        }
    }

    private func addFolder(_ id: String) {
        guard summary.isCurrent(in: appState) else { return }
        let missing = summary.selection.subtracting(summary.rows[.folder(id)]?.members ?? [])
        guard !missing.isEmpty else {
            appState.showToast(TroveL10n.t("organize.unchanged", fallback: "所选素材均已具备，无需修改。"))
            return
        }
        let ids = summary.itemIDs(missing)
        var effects: [String] = []
        let meta = appState.extendedMeta
        for other in meta.siblingFolderIdsToRemove(whenAdding: id) {
            guard let row = summary.rows[.folder(other)] else { continue }
            let removed = missing.intersection(row.members).count
            if removed > 0 { effects.append("− \(row.name)  ·  \(removed)") }
        }
        if let blueprint = meta.blueprint(for: id) {
            for tag in appState.canonicalTags(blueprint.autoTags) {
                let affected = missing.subtracting(summary.rows[.tag(tag.lowercased())]?.members ?? []).count
                if affected > 0 { effects.append("＋ #\(tag)  ·  \(affected)") }
            }
            if let star = blueprint.autoStar, summary.stars.indices.contains(star) {
                let affected = missing.subtracting(summary.stars[star]).count
                if affected > 0 { effects.append("→ \(star) ★  ·  \(affected)") }
            }
            if let flag = blueprint.autoTriage {
                let affected = missing.subtracting(summary.flags[flag] ?? []).count
                if affected > 0 { effects.append("→ \(InspectorTriagePicker.label(for: flag))  ·  \(affected)") }
            }
        }
        if effects.isEmpty {
            appState.addItems(ids: ids, toFolder: id)
        } else {
            effects.insert("＋ \(appState.summary.folderById[id]?.name ?? id)  ·  \(ids.count)", at: 0)
            change = Change(revision: meta.revision, details: effects.joined(separator: "\n")) {
                appState.addItems(ids: ids, toFolder: id)
            }
        }
    }
}
