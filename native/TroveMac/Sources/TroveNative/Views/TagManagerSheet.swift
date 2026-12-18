import AppKit
import SwiftUI

private enum TagManagerTab: String, CaseIterable, Identifiable {
    case allTags = "allTags"
    case tagGroups = "tagGroups"
    case ontology = "ontology"
    case cleanup = "cleanup"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .allTags: return TroveL10n.t("tagmgr.tab.all", fallback: "全部标签")
        case .tagGroups: return TroveL10n.t("tagmgr.tab.groups", fallback: "标签组")
        case .ontology: return TroveL10n.t("tagmgr.tab.ontology", fallback: "本体与层级")
        case .cleanup: return TroveL10n.t("tagmgr.tab.cleanup", fallback: "清理与去重")
        }
    }
}

private enum TagSortMode: String, CaseIterable, Identifiable {
    case countDesc = "countDesc"
    case nameAsc = "nameAsc"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .countDesc: return TroveL10n.t("tagmgr.sort.count", fallback: "按使用次数")
        case .nameAsc: return TroveL10n.t("tagmgr.sort.name", fallback: "按名称")
        }
    }
}

struct TagManagerSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @ViewState private var activeTab: TagManagerTab = .allTags

    // All Tags tab state
    @ViewState private var searchText: String = ""
    @ViewState private var sortMode: TagSortMode = .countDesc
    @ViewState private var cachedFilteredTags: [SidebarTag] = []
    @ViewState private var cachedGroupsByTagLower: [String: [TagGroupItem]] = [:]
    @ViewState private var selectedTagsForMerge: Set<String> = []
    @ViewState private var renamingTag: String? = nil
    @ViewState private var renameDraft: String = ""
    @ViewState private var mergeSourceTags: [String] = []
    @ViewState private var showMergeSheet: Bool = false
    @ViewState private var mergeTargetDraft: String = ""
    @ViewState private var pendingDeleteTag: SidebarTag? = nil
    @ViewState private var pendingBatchDeleteTags: [SidebarTag] = []

    private enum PendingGroupSwitchTarget {
        case existing(TagGroupItem)
        case createNew
        case switchTab(TagManagerTab)
        case dismissSheet
    }

    // Tag Groups tab state
    @ViewState private var selectedGroupId: String? = nil
    @ViewState private var isCreatingNewGroup: Bool = false
    @ViewState private var groupNameDraft: String = ""
    @ViewState private var groupColorDraft: String = ""
    @ViewState private var groupTagsDraft: [String] = []
    @ViewState private var groupAddTagText: String = ""
    @ViewState private var pendingDeleteGroup: TagGroupItem? = nil
    @ViewState private var pendingGroupSwitch: PendingGroupSwitchTarget? = nil
    @ViewState private var pendingQuickMergeCluster: NearDuplicateCluster? = nil
    @ViewState private var canonicalOverrideByCluster: [String: String] = [:]

    // Shared feedback & busy state
    @ViewState private var isBusy: Bool = false
    @ViewState private var feedbackText: String? = nil
    @ViewState private var feedbackIsWarning: Bool = false
    @ViewState private var ontologySubTab: TagOntologySubTab = .hierarchy
    @ViewState private var cleanupSearch: String = ""

    private static let colorPalette: [(name: String, labelKey: String, labelFallback: String, color: Color?)] = [
        ("", "tagmgr.color.default", "默认", nil),
        ("red", "tagmgr.color.red", "红", .red),
        ("orange", "tagmgr.color.orange", "橙", .orange),
        ("yellow", "tagmgr.color.yellow", "黄", .yellow),
        ("green", "tagmgr.color.green", "绿", .green),
        ("teal", "tagmgr.color.teal", "青", .teal),
        ("blue", "tagmgr.color.blue", "蓝", .blue),
        ("purple", "tagmgr.color.purple", "紫", .purple),
        ("pink", "tagmgr.color.pink", "粉", .pink),
    ]

    private func recomputeFilteredTags() {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base: [SidebarTag]
        if q.isEmpty {
            base = appState.tags
        } else {
            base = appState.tags.filter { $0.name.lowercased().contains(q) }
        }
        switch sortMode {
        case .countDesc:
            cachedFilteredTags = base.sorted { a, b in
                if a.count != b.count { return a.count > b.count }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        case .nameAsc:
            cachedFilteredTags = base.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    private func recomputeGroupsByTagLower() {
        var map: [String: [TagGroupItem]] = [:]
        map.reserveCapacity(appState.tagGroups.count * 4)
        for g in appState.tagGroups {
            for t in g.tags {
                map[t.lowercased(), default: []].append(g)
            }
        }
        cachedGroupsByTagLower = map
    }

    private var selectedGroup: TagGroupItem? {
        guard let id = selectedGroupId else { return nil }
        return appState.tagGroups.first(where: { $0.id == id })
    }

    private var hasUnsavedGroupDraftChanges: Bool {
        let pendingAddTag = !groupAddTagText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isCreatingNewGroup {
            return !groupNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !groupTagsDraft.isEmpty
                || pendingAddTag
        }
        guard let grp = selectedGroup else { return false }
        return groupNameDraft != grp.name
            || groupColorDraft != (grp.color ?? "")
            || groupTagsDraft != grp.tags
            || pendingAddTag
    }

    var body: some View {
        Group {
            if showMergeSheet {
                mergeTagsStepView
            } else {
                VStack(spacing: 0) {
                    headerBar
                    Divider()

                    if !appState.isWritable {
                        AIWarningBanner(appState.readOnlyReasonMessage)
                            .padding(.horizontal, 20)
                            .padding(.top, 12)
                    }

                    if let msg = feedbackText {
                        feedbackBanner(msg, isWarning: feedbackIsWarning)
                            .padding(.horizontal, 20)
                            .padding(.top, 12)
                    }

                    switch activeTab {
                    case .allTags:
                        allTagsView
                    case .tagGroups:
                        tagGroupsView
                    case .ontology:
                        TagOntologyWorkbenchView(
                            appState: appState,
                            activeTab: $ontologySubTab,
                            showInlineTabBar: true,
                            onNavigateScope: { dismiss() }
                        )
                    case .cleanup:
                        cleanupTagsView
                    }
                }
            }
        }
        .frame(width: 820, height: 610)
        .onAppear {
            recomputeFilteredTags()
            recomputeGroupsByTagLower()
            if selectedGroupId == nil, let first = appState.tagGroups.first {
                selectGroup(first)
            }
        }
        .troveOnChange(of: appState.tags) { _, _ in
            recomputeFilteredTags()
        }
        .troveOnChange(of: searchText) { _, _ in
            recomputeFilteredTags()
        }
        .troveOnChange(of: sortMode) { _, _ in
            recomputeFilteredTags()
        }
        .troveOnChange(of: appState.tagGroups) { _, _ in
            recomputeGroupsByTagLower()
        }
        .alert(
            TroveL10n.t("tagmgr.alert.delete_tag.title", fallback: "确认删除标签？"),
            isPresented: Binding(
                get: { pendingDeleteTag != nil },
                set: { if !$0 { pendingDeleteTag = nil } }
            ),
            presenting: pendingDeleteTag
        ) { tag in
            Button(TroveL10n.t("tagmgr.alert.delete_tag.confirm", fallback: "删除标签"), role: .destructive) {
                pendingDeleteTag = nil
                performDeleteTag(tag)
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                pendingDeleteTag = nil
            }
        } message: { tag in
            Text(TroveL10n.f("tagmgr.alert.delete_tag.msg", fallback: "删除全局标签「#%@」将影响 %@ 个素材（从这些素材中移除该标签），操作可用 ⌘Z 撤销。", tag.name, TroveFormat.count(tag.count)))
        }
        .alert(
            TroveL10n.t("tagmgr.alert.delete_group.title", fallback: "确认删除标签组？"),
            isPresented: Binding(
                get: { pendingDeleteGroup != nil },
                set: { if !$0 { pendingDeleteGroup = nil } }
            ),
            presenting: pendingDeleteGroup
        ) { grp in
            Button(TroveL10n.t("tagmgr.alert.delete_group.confirm", fallback: "删除标签组"), role: .destructive) {
                pendingDeleteGroup = nil
                performDeleteGroup(grp)
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                pendingDeleteGroup = nil
            }
        } message: { grp in
            Text(TroveL10n.f("tagmgr.alert.delete_group.msg", fallback: "仅删除标签组「%@」的分组归类，不会从任何素材中移除这 %d 个标签。", grp.name, grp.tags.count))
        }
        .alert(
            TroveL10n.t("tagmgr.alert.batch_delete.title", fallback: "确认批量删除标签？"),
            isPresented: Binding(
                get: { !pendingBatchDeleteTags.isEmpty },
                set: { if !$0 { pendingBatchDeleteTags = [] } }
            )
        ) {
            Button(TroveL10n.f("tagmgr.alert.batch_delete.confirm", fallback: "批量删除 (%d 个)", pendingBatchDeleteTags.count), role: .destructive) {
                let toDelete = pendingBatchDeleteTags
                pendingBatchDeleteTags = []
                performBatchDeleteTags(toDelete)
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                pendingBatchDeleteTags = []
            }
        } message: {
            let sep = TroveL10n.t("common.list_separator", fallback: "、")
            let preview = pendingBatchDeleteTags.prefix(5).map { "#\($0.name)" }.joined(separator: sep)
            if pendingBatchDeleteTags.count > 5 {
                Text(TroveL10n.f("tagmgr.alert.batch_delete.msg_many", fallback: "将永久删除 %@ 等 %d 个标签（从所有包含这些标签的素材中移除），操作可用 ⌘Z 撤销。", preview, pendingBatchDeleteTags.count))
            } else {
                Text(TroveL10n.f("tagmgr.alert.batch_delete.msg", fallback: "将永久删除 %@（从所有包含这些标签的素材中移除），操作可用 ⌘Z 撤销。", preview))
            }
        }
        .alert(
            TroveL10n.t("tagmgr.alert.unsaved_group.title", fallback: "当前标签组有未保存的更改"),
            isPresented: Binding(
                get: { pendingGroupSwitch != nil },
                set: { if !$0 { pendingGroupSwitch = nil } }
            )
        ) {
            let canSaveCurrent = !groupNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && appState.isWritable
                && !isBusy
            if canSaveCurrent {
                Button(TroveL10n.t("tagmgr.alert.unsaved_group.save_switch", fallback: "保存并切换")) {
                    let target = pendingGroupSwitch
                    pendingGroupSwitch = nil
                    commitSaveGroup(thenSwitchTo: target)
                }
            }
            Button(TroveL10n.t("tagmgr.alert.unsaved_group.discard_switch", fallback: "放弃更改并切换"), role: .destructive) {
                let target = pendingGroupSwitch
                pendingGroupSwitch = nil
                if let target {
                    applyGroupSwitch(target)
                }
            }
            Button(TroveL10n.t("tagmgr.alert.unsaved_group.keep_editing", fallback: "继续编辑"), role: .cancel) {
                pendingGroupSwitch = nil
            }
        } message: {
            Text(TroveL10n.t("tagmgr.alert.unsaved_group.msg", fallback: "当前正在编辑的标签组草稿尚未保存，切换后未保存的修改将会丢失。"))
        }
        .alert(
            TroveL10n.t("tagmgr.alert.quick_merge.title", fallback: "确认一键归并重复标签？"),
            isPresented: Binding(
                get: { pendingQuickMergeCluster != nil },
                set: { if !$0 { pendingQuickMergeCluster = nil } }
            ),
            presenting: pendingQuickMergeCluster
        ) { cluster in
            Button(TroveL10n.f("tagmgr.alert.quick_merge.confirm", fallback: "确认归并 (%d 个变体)", cluster.variants.count), role: .destructive) {
                pendingQuickMergeCluster = nil
                quickMergeCluster(cluster)
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                pendingQuickMergeCluster = nil
            }
        } message: { cluster in
            let sep = TroveL10n.t("common.list_separator", fallback: "、")
            let names = cluster.variants.prefix(5).map { "#\($0.name)" }.joined(separator: sep)
            if cluster.variants.count > 5 {
                Text(TroveL10n.f("tagmgr.alert.quick_merge.msg_many", fallback: "将把 %@ 等 %d 个变体全部合并至规范标签「#%@」，操作可用 ⌘Z 撤销。", names, cluster.variants.count, cluster.canonical.name))
            } else {
                Text(TroveL10n.f("tagmgr.alert.quick_merge.msg", fallback: "将把 %@ 全部合并至规范标签「#%@」，操作可用 ⌘Z 撤销。", names, cluster.canonical.name))
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "tag.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .symbolRenderingMode(.hierarchical)
            Text(TroveL10n.termTagManager)
                .font(.headline)
                .fixedSize()
            Spacer(minLength: 8)
            Picker(
                TroveL10n.t("tagmgr.picker.mode", fallback: "管理模式"),
                selection: Binding(
                    get: { activeTab },
                    set: { nextTab in
                        guard nextTab != activeTab else { return }
                        if activeTab == .tagGroups && hasUnsavedGroupDraftChanges {
                            pendingGroupSwitch = .switchTab(nextTab)
                        } else {
                            activeTab = nextTab
                        }
                    }
                )
            ) {
                ForEach(TagManagerTab.allCases) { tab in
                    Text(tab.label).tag(tab)
                }
            }
            .labelsHidden()
            .troveTabPicker()
            .controlSize(.small)
            .accessibilityLabel(TroveL10n.t("tagmgr.a11y.switch_tab", fallback: "切换标签管理工作台分页"))
            Spacer(minLength: 8)
            Button(TroveL10n.t("common.done", fallback: "完成")) {
                if renamingTag != nil {
                    renamingTag = nil
                    renameDraft = ""
                } else if activeTab == .tagGroups && hasUnsavedGroupDraftChanges {
                    pendingGroupSwitch = .dismissSheet
                } else {
                    dismiss()
                }
            }
            .keyboardShortcut(.cancelAction)
            .fixedSize()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Tab 1: All Tags

    private var allTagsView: some View {
        let items = cachedFilteredTags
        let groupMap = cachedGroupsByTagLower

        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(TroveL10n.f("tagmgr.search.placeholder", fallback: "搜索全部 %d 个标签…", appState.tags.count), text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("tagmgr.search.clear", fallback: "清空搜索"))
                        .accessibilityLabel(TroveL10n.t("tagmgr.search.clear", fallback: "清空搜索"))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
                )

                Picker(TroveL10n.t("tagmgr.sort.picker", fallback: "排序"), selection: $sortMode) {
                    ForEach(TagSortMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                .labelsHidden()
                .frame(width: 118)

                if !selectedTagsForMerge.isEmpty {
                    Button {
                        mergeSourceTags = selectedTagsForMerge.sorted()
                        mergeTargetDraft = ""
                        showMergeSheet = true
                    } label: {
                        Label(TroveL10n.f("tagmgr.action.merge_selected", fallback: "合并已选 (%d)…", selectedTagsForMerge.count), systemImage: "arrow.triangle.merge")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!appState.isWritable || isBusy)

                    Button(role: .destructive) {
                        let selectedSet = selectedTagsForMerge
                        let matched = appState.tags.filter { selectedSet.contains($0.name) }
                        if !matched.isEmpty {
                            pendingBatchDeleteTags = matched
                        }
                    } label: {
                        Label(TroveL10n.f("tagmgr.action.delete_selected", fallback: "删除已选 (%d)…", selectedTagsForMerge.count), systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!appState.isWritable || isBusy)
                    .accessibilityLabel(TroveL10n.f("tagmgr.a11y.delete_selected", fallback: "批量删除已勾选的 %d 个标签", selectedTagsForMerge.count))

                    Button(TroveL10n.t("tagmgr.action.clear_selection", fallback: "清除勾选")) {
                        selectedTagsForMerge.removeAll()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider()

            if items.isEmpty {
                TroveEmptyStateView(
                    appState.tags.isEmpty
                        ? TroveL10n.t("tagmgr.empty.no_tags_title", fallback: "当前资源库暂无标签")
                        : TroveL10n.t("tagmgr.empty.no_match_title", fallback: "未找到匹配的标签"),
                    systemImage: "tag.slash",
                    description: Text(
                        appState.tags.isEmpty
                            ? TroveL10n.t("tagmgr.empty.no_tags_desc", fallback: "在右侧检查器为素材添加标签后，可在此统一重命名、合并与分组。")
                            : TroveL10n.t("tagmgr.empty.no_match_desc", fallback: "尝试更换搜索关键词。")
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(items) { tag in
                            tagRow(tag, groups: groupMap[tag.name.lowercased()] ?? [])
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
            }

            Divider()
            HStack {
                Text(TroveL10n.f("tagmgr.footer.counts", fallback: "共 %@ 个标签 · 当前显示 %@ 个", TroveFormat.count(appState.tags.count), TroveFormat.count(items.count)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text(TroveL10n.t("tagmgr.footer.hint", fallback: "勾选多个标签可批量合并或批量删除"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 9)
        }
    }

    private func tagRow(_ tag: SidebarTag, groups: [TagGroupItem]) -> some View {
        let isEditing = renamingTag == tag.name
        let isChecked = selectedTagsForMerge.contains(tag.name)
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)

        return HStack(spacing: 10) {
            Toggle(
                "",
                isOn: Binding(
                    get: { isChecked },
                    set: { checked in
                        if checked {
                            selectedTagsForMerge.insert(tag.name)
                        } else {
                            selectedTagsForMerge.remove(tag.name)
                        }
                    }
                )
            )
            .labelsHidden()
            .toggleStyle(.checkbox)
            .disabled(!appState.isWritable || isBusy)

            if isEditing {
                TextField(TroveL10n.t("tagmgr.rename.placeholder", fallback: "输入新标签名…"), text: $renameDraft)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(maxWidth: 240)
                    .onSubmit {
                        commitInlineRename(from: tag.name)
                    }
                    .onExitCommand {
                        renamingTag = nil
                        renameDraft = ""
                    }

                Button(TroveL10n.t("common.save", fallback: "保存")) {
                    commitInlineRename(from: tag.name)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)

                Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                    renamingTag = nil
                    renameDraft = ""
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()
            } else {
                Button {
                    appState.setScope(.tag(tag.name))
                    dismiss()
                } label: {
                    HStack(spacing: 6) {
                        Text("#\(tag.name)")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        AIStatusBadge(TroveL10n.f("tagmgr.badge.items_count", fallback: "%@ 项", TroveFormat.count(tag.count)), style: .neutral)
                    }
                }
                .buttonStyle(.plain)
                .help(TroveL10n.f("tagmgr.row.view_help", fallback: "在资源库中查看包含 #%@ 的素材", tag.name))

                if !groups.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(groups.prefix(3)) { g in
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(TroveFormat.colorFromName(g.color) ?? Color.accentColor)
                                    .frame(width: 6, height: 6)
                                Text(g.name)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.05), in: Capsule())
                        }
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    Button {
                        renamingTag = tag.name
                        renameDraft = tag.name
                    } label: {
                        Label(TroveL10n.t("tagmgr.action.rename", fallback: "重命名"), systemImage: "pencil")
                    }
                    .disabled(!appState.isWritable || isBusy)

                    Button {
                        mergeSourceTags = [tag.name]
                        mergeTargetDraft = ""
                        showMergeSheet = true
                    } label: {
                        Label(TroveL10n.t("tagmgr.action.merge_into", fallback: "合并到…"), systemImage: "arrow.triangle.merge")
                    }
                    .disabled(!appState.isWritable || isBusy)

                    Button(role: .destructive) {
                        pendingDeleteTag = tag
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(!appState.isWritable || isBusy)
                    .help(TroveL10n.f("tagmgr.row.delete_help", fallback: "删除标签（影响 %d 项素材）", tag.count))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            isChecked ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.03),
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                isChecked ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.07),
                lineWidth: 0.6
            )
        )
    }

    // MARK: - In-Sheet Merge Step (Flattened Depth-1)

    private var mergeTagsStepView: some View {
        let excludedSet = Set(mergeSourceTags)
        let suggestions = appState.tagAutocompleteSuggestions(
            for: mergeTargetDraft,
            excluding: excludedSet,
            limit: 8
        )
        let trimmedTarget = mergeTargetDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let canCommit = !trimmedTarget.isEmpty
            && !mergeSourceTags.isEmpty
            && !mergeSourceTags.allSatisfy { $0.lowercased() == trimmedTarget.lowercased() }

        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.merge")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .symbolRenderingMode(.hierarchical)
                Text(TroveL10n.t("tagmgr.merge.title", fallback: "合并标签到目标标签"))
                    .font(.headline)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        let sourceAssetCount = appState.tags
                            .filter { excludedSet.contains($0.name) }
                            .reduce(0) { $0 + $1.count }
                        HStack(spacing: 6) {
                            Text(TroveL10n.f("tagmgr.merge.sources_label", fallback: "将被合并的源标签（%d 个）：", mergeSourceTags.count))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if sourceAssetCount > 0 {
                                AIStatusBadge(
                                    TroveL10n.f("tagmgr.merge.impact_badge", fallback: "涉及约 %lld 项素材", sourceAssetCount),
                                    style: .accent
                                )
                            }
                        }
                        FlowLayout(spacing: 8, lineSpacing: 8) {
                            ForEach(mergeSourceTags, id: \.self) { src in
                                AIStatusBadge("#\(src)", style: .warning)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text(TroveL10n.t("tagmgr.merge.target_label", fallback: "目标规范标签"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        TextField(TroveL10n.t("tagmgr.merge.target_placeholder", fallback: "输入或选择已有目标标签…"), text: $mergeTargetDraft)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                if canCommit { commitMergeTags() }
                            }

                        if !suggestions.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(suggestions) { sug in
                                        Button {
                                            mergeTargetDraft = sug.name
                                        } label: {
                                            HStack(spacing: 4) {
                                                Text("#\(sug.name)")
                                                Text("\(sug.count)")
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                            .font(.caption)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .background(Color.primary.opacity(0.06), in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }

                    Text(TroveL10n.t("tagmgr.merge.hint", fallback: "源标签对应素材将全部归并至目标标签并自动去重，操作可用 ⌘Z 撤销。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: 520, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity)
            }

            Divider()

            HStack(spacing: 8) {
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                    showMergeSheet = false
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
                Button(TroveL10n.t("tagmgr.merge.confirm", fallback: "确认合并")) {
                    commitMergeTags()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canCommit || isBusy)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }

    // MARK: - Tab 2: Tag Groups

    private var tagGroupsView: some View {
        HStack(spacing: 0) {
            // Left column: group list
            VStack(spacing: 0) {
                HStack {
                    Text(TroveL10n.f("tagmgr.groups.header_count", fallback: "标签组 (%d)", appState.tagGroups.count))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        requestBeginCreateGroup()
                    } label: {
                        Label(TroveL10n.t("tagmgr.groups.action_new", fallback: "新建"), systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(!appState.isWritable || isBusy)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                Divider()

                if appState.tagGroups.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "square.grid.2x2")
                            .font(.title2)
                            .foregroundStyle(.tertiary)
                        Text(TroveL10n.t("tagmgr.groups.empty_title", fallback: "暂无标签组"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(TroveL10n.t("tagmgr.groups.empty_desc", fallback: "创建标签组后，可在侧栏按主题折叠管理常用标签。"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(appState.tagGroups) { grp in
                                let isSel = !isCreatingNewGroup && selectedGroupId == grp.id
                                Button {
                                    requestSelectGroup(grp)
                                } label: {
                                    HStack(spacing: 8) {
                                        Circle()
                                            .fill(TroveFormat.colorFromName(grp.color) ?? Color.accentColor)
                                            .frame(width: 9, height: 9)
                                        Text(grp.name)
                                            .font(.callout.weight(isSel ? .semibold : .regular))
                                            .lineLimit(1)
                                        Spacer()
                                        Text("\(grp.tags.count)")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(
                                        isSel ? Color.accentColor.opacity(0.14) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(10)
                    }
                }
            }
            .frame(width: 224)
            .background(Color.primary.opacity(0.02))

            Divider()

            // Right column: editor
            if isCreatingNewGroup || selectedGroup != nil {
                tagGroupEditorPane
            } else {
                TroveEmptyStateView {
                    Label(TroveL10n.t("tagmgr.groups.select_or_new_title", fallback: "选择或新建一个标签组"), systemImage: "tag.square")
                } description: {
                    Text(TroveL10n.t("tagmgr.groups.select_or_new_desc", fallback: "将相关标签归入同一分组（如「风格」「色彩」「项目阶段」），方便侧栏快速展开浏览。"))
                } actions: {
                    Button(TroveL10n.t("tagmgr.groups.create_btn", fallback: "新建标签组")) {
                        beginCreateGroup()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!appState.isWritable)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var tagGroupEditorPane: some View {
        let excludedSet = Set(groupTagsDraft)
        let suggestions = appState.tagAutocompleteSuggestions(
            for: groupAddTagText,
            excluding: excludedSet,
            limit: 10
        )
        let canSave = !groupNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && appState.isWritable && !isBusy

        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    AISurfaceCard {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 8) {
                                Text(
                                    isCreatingNewGroup
                                        ? TroveL10n.t("tagmgr.groups.create_btn", fallback: "新建标签组")
                                        : TroveL10n.t("tagmgr.groups.edit_title", fallback: "编辑标签组")
                                )
                                    .font(.subheadline.weight(.semibold))
                                if hasUnsavedGroupDraftChanges {
                                    AIStatusBadge(TroveL10n.t("tagmgr.groups.badge_unsaved", fallback: "未保存"), style: .warning)
                                }
                                Spacer()
                                if let grp = selectedGroup, !isCreatingNewGroup {
                                    Button(role: .destructive) {
                                        pendingDeleteGroup = grp
                                    } label: {
                                        Label(TroveL10n.t("tagmgr.groups.delete_btn", fallback: "删除分组"), systemImage: "trash")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(!appState.isWritable || isBusy)
                                }
                            }

                            VStack(alignment: .leading, spacing: 5) {
                                Text(TroveL10n.t("tagmgr.groups.name_label", fallback: "分组名称"))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                TextField(TroveL10n.t("tagmgr.groups.name_placeholder", fallback: "例如：设计风格、项目分类…"), text: $groupNameDraft)
                                    .textFieldStyle(.roundedBorder)
                                    .disabled(!appState.isWritable)
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                Text(TroveL10n.t("tagmgr.groups.color_label", fallback: "分组颜色"))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 8) {
                                    ForEach(Self.colorPalette, id: \.name) { item in
                                        let isSel = groupColorDraft.lowercased() == item.name
                                        let colorLabel = TroveL10n.t(item.labelKey, fallback: item.labelFallback)
                                        Button {
                                            groupColorDraft = item.name
                                        } label: {
                                            ZStack {
                                                if let c = item.color {
                                                    Circle()
                                                        .fill(c)
                                                        .frame(width: 20, height: 20)
                                                } else {
                                                    Circle()
                                                        .fill(Color.primary.opacity(0.08))
                                                        .frame(width: 20, height: 20)
                                                        .overlay(
                                                            Image(systemName: "slash.circle")
                                                                .font(.system(size: 11))
                                                                .foregroundStyle(.secondary)
                                                        )
                                                }
                                                if isSel {
                                                    Circle()
                                                        .strokeBorder(Color.accentColor, lineWidth: 2)
                                                        .frame(width: 25, height: 25)
                                                }
                                            }
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(!appState.isWritable)
                                        .help(colorLabel)
                                        .accessibilityLabel(TroveL10n.f("tagmgr.groups.color_a11y", fallback: "选择分组颜色：%@", colorLabel))
                                    }
                                }
                            }
                        }
                    }

                    AISurfaceCard {
                        VStack(alignment: .leading, spacing: 10) {
                            AISectionHeader(
                                TroveL10n.t("tagmgr.groups.tags_header", fallback: "组内标签"),
                                subtitle: TroveL10n.f("tagmgr.groups.tags_count", fallback: "%d 个", groupTagsDraft.count)
                            )

                            if groupTagsDraft.isEmpty {
                                Text(TroveL10n.t("tagmgr.groups.tags_empty", fallback: "暂未添加标签，可在下方输入并回车或点按建议快速加入。"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                FlowLayout(spacing: 6, lineSpacing: 6) {
                                    ForEach(groupTagsDraft, id: \.self) { tag in
                                        InspectorTokenPill(
                                            title: "#\(tag)",
                                            isDisabled: !appState.isWritable,
                                            onTap: {
                                                appState.setScope(.tag(tag))
                                                dismiss()
                                            },
                                            onRemove: appState.isWritable ? {
                                                groupTagsDraft.removeAll { $0.lowercased() == tag.lowercased() }
                                            } : nil
                                        )
                                    }
                                }
                            }

                            HStack(spacing: 6) {
                                TextField(TroveL10n.t("tagmgr.groups.add_tag_placeholder", fallback: "添加标签到该组（逗号分隔，回车加入）…"), text: $groupAddTagText)
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)
                                    .disabled(!appState.isWritable)
                                    .onSubmit {
                                        appendDraftGroupTags()
                                    }
                                Button(TroveL10n.t("tagmgr.groups.add_tag_btn", fallback: "加入")) {
                                    appendDraftGroupTags()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(!appState.isWritable || groupAddTagText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }

                            if !suggestions.isEmpty {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(TroveL10n.t("tagmgr.groups.quick_pick_header", fallback: "快速点选已有标签"))
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                    FlowLayout(spacing: 5, lineSpacing: 5) {
                                        ForEach(suggestions) { sug in
                                            Button {
                                                addSingleTagToGroupDraft(sug.name)
                                            } label: {
                                                HStack(spacing: 4) {
                                                    Image(systemName: "plus")
                                                        .font(.system(size: 8.5, weight: .bold))
                                                    Text(sug.name)
                                                    Text("\(sug.count)")
                                                        .font(.caption2.monospacedDigit())
                                                        .foregroundStyle(.secondary)
                                                }
                                                .font(.caption)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 3)
                                                .background(Color.primary.opacity(0.055), in: Capsule())
                                            }
                                            .buttonStyle(.plain)
                                            .disabled(!appState.isWritable)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(18)
            }

            Divider()

            HStack {
                if isCreatingNewGroup {
                    Button(TroveL10n.t("tagmgr.groups.cancel_create", fallback: "取消新建")) {
                        isCreatingNewGroup = false
                        if let first = appState.tagGroups.first {
                            selectGroup(first)
                        }
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                Button(
                    isCreatingNewGroup
                        ? TroveL10n.t("tagmgr.groups.confirm_create", fallback: "创建标签组")
                        : TroveL10n.t("tagmgr.groups.save_changes", fallback: "保存更改")
                ) {
                    commitSaveGroup()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSave)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
    }

    // MARK: - Tab 4: Orphan & Near-Duplicate Tag Cleanup

    private struct NearDuplicateCluster: Identifiable {
        let id: String
        let canonical: SidebarTag
        let variants: [SidebarTag]
    }

    /// Common English singular words/proper nouns ending in "s" that must never have trailing "s" stripped.
    private static let nonPluralSWords: Set<String> = [
        "canvas", "paris", "focus", "atlas", "alias", "bias", "chaos", "cosmos",
        "ethos", "pathos", "macos", "kudos", "lens", "news", "series", "species",
        "jeans", "windows", "texas", "vegas", "kansas", "dallas", "christmas",
        "adidas", "hermes", "tapas", "biceps", "triceps", "forceps", "corps",
    ]

    private static func normalizedClusterKey(_ raw: String) -> String {
        let lowered = raw.lowercased()
        let filtered = lowered.unicodeScalars.filter { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar.value > 0x7F
        }
        var key = String(String.UnicodeScalarView(filtered))
        // Collapse simple English plural ("photos" -> "photo") for ASCII words >= 5 chars,
        // while preserving singular words ending in -ss / -us / -is / -ics and common non-plural nouns (canvas, paris, focus, ...).
        if key.count >= 5,
           key.allSatisfy({ $0.isASCII && $0.isLetter }),
           key.hasSuffix("s"),
           !key.hasSuffix("ss"),
           !key.hasSuffix("us"),
           !key.hasSuffix("is"),
           !key.hasSuffix("ics"),
           !nonPluralSWords.contains(key)
        {
            key.removeLast()
        }
        return key
    }

    private var nearDuplicateClusters: [NearDuplicateCluster] {
        var buckets: [String: [SidebarTag]] = [:]
        for tag in appState.tags {
            let k = Self.normalizedClusterKey(tag.name)
            guard !k.isEmpty else { continue }
            buckets[k, default: []].append(tag)
        }
        var out: [NearDuplicateCluster] = []
        for (key, group) in buckets where group.count >= 2 {
            let sorted = group.sorted { a, b in
                if a.count != b.count { return a.count > b.count }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            let overrideName = canonicalOverrideByCluster[key]
            let lead = sorted.first(where: { $0.name == overrideName }) ?? sorted[0]
            let rest = sorted.filter { $0.name != lead.name }
            out.append(NearDuplicateCluster(id: key, canonical: lead, variants: rest))
        }
        return out.sorted { ($0.canonical.count + $0.variants.reduce(0) { $0 + $1.count }) > ($1.canonical.count + $1.variants.reduce(0) { $0 + $1.count }) }
    }

    private var singleUseOrphanTags: [SidebarTag] {
        let q = cleanupSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let singles = appState.tags.filter { $0.count <= 1 }
        if q.isEmpty {
            return singles.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        return singles
            .filter { $0.name.lowercased().contains(q) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var cleanupTagsView: some View {
        let clusters = nearDuplicateClusters
        let orphans = singleUseOrphanTags

        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                AISurfaceCard {
                    VStack(alignment: .leading, spacing: 10) {
                        AISectionHeader(
                            TroveL10n.t("tagmgr.cleanup.dup_header", fallback: "近义 / 大小写 / 标点重复候选"),
                            subtitle: clusters.isEmpty
                                ? TroveL10n.t("tagmgr.cleanup.dup_none_sub", fallback: "未检测到冲突")
                                : TroveL10n.f("tagmgr.cleanup.dup_count_sub", fallback: "%d 组", clusters.count)
                        )
                        if clusters.isEmpty {
                            Text(TroveL10n.t("tagmgr.cleanup.dup_empty", fallback: "当前标签库命名规范，未检测到大小写、连字符/下划线或单复数重复标签。"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(clusters) { cluster in
                                HStack(alignment: .center, spacing: 10) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(TroveL10n.f("tagmgr.cleanup.canonical_suggestion", fallback: "规范建议：#%@", cluster.canonical.name))
                                                .font(.callout.weight(.semibold))
                                            AIStatusBadge(TroveL10n.f("tagmgr.badge.items_count", fallback: "%@ 项", TroveFormat.count(cluster.canonical.count)), style: .accent)
                                        }
                                        FlowLayout(spacing: 5, lineSpacing: 5) {
                                            ForEach(cluster.variants) { variant in
                                                Button {
                                                    canonicalOverrideByCluster[cluster.id] = variant.name
                                                } label: {
                                                    Text("#\(variant.name) (\(variant.count))")
                                                        .font(.caption)
                                                        .padding(.horizontal, 7)
                                                        .padding(.vertical, 2.5)
                                                        .background(Color.orange.opacity(0.12), in: Capsule())
                                                }
                                                .buttonStyle(.plain)
                                                .help(TroveL10n.f("tagmgr.cleanup.promote_canonical_help", fallback: "点按将 #%@ 设为归并后的规范标签", variant.name))
                                            }
                                        }
                                    }
                                    Spacer()
                                    Button {
                                        pendingQuickMergeCluster = cluster
                                    } label: {
                                        Label(TroveL10n.t("tagmgr.cleanup.quick_merge", fallback: "一键归并"), systemImage: "arrow.triangle.merge")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(!appState.isWritable || isBusy)
                                    .accessibilityLabel(TroveL10n.f("tagmgr.cleanup.quick_merge_a11y", fallback: "合并 %d 个变体标签至 %@", cluster.variants.count, cluster.canonical.name))
                                }
                                .padding(10)
                                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                        }
                    }
                }

                AISurfaceCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            AISectionHeader(
                                TroveL10n.t("tagmgr.cleanup.orphan_header", fallback: "仅使用 1 次的低频孤立标签"),
                                subtitle: TroveL10n.f("tagmgr.groups.tags_count", fallback: "%d 个", orphans.count)
                            )
                            Spacer()
                            if !orphans.isEmpty {
                                Button(role: .destructive) {
                                    pendingBatchDeleteTags = orphans
                                } label: {
                                    Label(
                                        cleanupSearch.isEmpty
                                            ? TroveL10n.f("tagmgr.cleanup.delete_all_orphans", fallback: "批量删除全部 (%d)", orphans.count)
                                            : TroveL10n.f("tagmgr.cleanup.delete_filtered_orphans", fallback: "批量删除筛选 (%d)", orphans.count),
                                        systemImage: "trash"
                                    )
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(!appState.isWritable || isBusy)
                                .accessibilityLabel(TroveL10n.f("tagmgr.cleanup.delete_orphans_a11y", fallback: "批量删除 %d 个低频孤立标签", orphans.count))
                            }
                            TextField(TroveL10n.t("tagmgr.cleanup.filter_orphans_placeholder", fallback: "筛选孤立标签…"), text: $cleanupSearch)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .frame(width: 180)
                                .accessibilityLabel(TroveL10n.t("tagmgr.cleanup.filter_orphans_a11y", fallback: "筛选孤立标签"))
                        }

                        if orphans.isEmpty {
                            Text(
                                cleanupSearch.isEmpty
                                    ? TroveL10n.t("tagmgr.cleanup.orphan_empty", fallback: "暂无仅使用 1 次的孤立标签。")
                                    : TroveL10n.t("tagmgr.cleanup.orphan_no_match", fallback: "未找到匹配的孤立标签。")
                            )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            LazyVStack(spacing: 6) {
                                ForEach(orphans.prefix(120)) { tag in
                                    HStack(spacing: 8) {
                                        Button {
                                            appState.setScope(.tag(tag.name))
                                            dismiss()
                                        } label: {
                                            Text("#\(tag.name)")
                                                .font(.callout)
                                        }
                                        .buttonStyle(.plain)
                                        .help(TroveL10n.f("tagmgr.cleanup.view_tag_help", fallback: "查看包含 #%@ 的素材", tag.name))

                                        Spacer()

                                        Button(TroveL10n.t("tagmgr.action.merge_into", fallback: "合并到…")) {
                                            mergeSourceTags = [tag.name]
                                            mergeTargetDraft = ""
                                            showMergeSheet = true
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                        .disabled(!appState.isWritable || isBusy)

                                        Button(role: .destructive) {
                                            pendingDeleteTag = tag
                                        } label: {
                                            Image(systemName: "trash")
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                        .disabled(!appState.isWritable || isBusy)
                                        .accessibilityLabel(TroveL10n.f("tagmgr.cleanup.delete_orphan_a11y", fallback: "删除孤立标签 %@", tag.name))
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                }
                                if orphans.count > 120 {
                                    Text(TroveL10n.f("tagmgr.cleanup.orphan_more_hint", fallback: "还有 %d 个孤立标签，请通过上方搜索框缩小范围。", orphans.count - 120))
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .padding(.top, 4)
                                }
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    private func quickMergeCluster(_ cluster: NearDuplicateCluster) {
        let sources = cluster.variants.map(\.name)
        let target = cluster.canonical.name
        guard !sources.isEmpty else { return }
        isBusy = true
        Task { @MainActor in
            let ok = await appState.mergeGlobalTags(sources: sources, into: target)
            isBusy = false
            if ok {
                feedbackText = TroveL10n.f("tagmgr.feedback.quick_merge_ok", fallback: "已自动合并 %d 个重复变体至 #%@（可用 ⌘Z 撤销）", sources.count, target)
                feedbackIsWarning = false
            } else {
                feedbackText = TroveL10n.t("tagmgr.feedback.quick_merge_fail", fallback: "合并重复标签失败")
                feedbackIsWarning = true
            }
        }
    }

    private func feedbackBanner(_ message: String, isWarning: Bool) -> some View {
        TroveFeedbackBanner(message: message, isWarning: isWarning) {
            feedbackText = nil
        }
    }

    // MARK: - Actions

    private func commitInlineRename(from oldName: String) {
        let next = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty else { return }
        if next == oldName {
            renamingTag = nil
            return
        }
        isBusy = true
        Task { @MainActor in
            let ok = await appState.renameGlobalTag(from: oldName, to: next)
            isBusy = false
            renamingTag = nil
            renameDraft = ""
            if ok {
                selectedTagsForMerge.remove(oldName)
                feedbackText = TroveL10n.f("tagmgr.feedback.rename_ok", fallback: "已将 #%@ 重命名为 #%@", oldName, next)
                feedbackIsWarning = false
            } else {
                feedbackText = TroveL10n.f("tagmgr.feedback.rename_fail", fallback: "重命名 #%@ 失败", oldName)
                feedbackIsWarning = true
            }
        }
    }

    private func commitMergeTags() {
        let target = mergeTargetDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let sources = mergeSourceTags
        guard !target.isEmpty, !sources.isEmpty else { return }
        showMergeSheet = false
        isBusy = true
        Task { @MainActor in
            let ok = await appState.mergeGlobalTags(sources: sources, into: target)
            isBusy = false
            if ok {
                for s in sources { selectedTagsForMerge.remove(s) }
                feedbackText = TroveL10n.f("tagmgr.feedback.merge_ok", fallback: "已合并 %d 个标签至 #%@", sources.count, target)
                feedbackIsWarning = false
            } else {
                feedbackText = TroveL10n.t("tagmgr.feedback.merge_fail", fallback: "合并标签失败")
                feedbackIsWarning = true
            }
        }
    }

    private func performDeleteTag(_ tag: SidebarTag) {
        isBusy = true
        Task { @MainActor in
            let ok = await appState.deleteGlobalTag(tag.name)
            isBusy = false
            if ok {
                selectedTagsForMerge.remove(tag.name)
                feedbackText = TroveL10n.f("tagmgr.feedback.delete_ok", fallback: "已删除全局标签 #%@（影响 %d 项素材）", tag.name, tag.count)
                feedbackIsWarning = false
            } else {
                feedbackText = TroveL10n.f("tagmgr.feedback.delete_fail", fallback: "删除标签 #%@ 失败", tag.name)
                feedbackIsWarning = true
            }
        }
    }

    private func performBatchDeleteTags(_ tags: [SidebarTag]) {
        let names = tags.map(\.name)
        guard !names.isEmpty else { return }
        isBusy = true
        Task { @MainActor in
            let res = await appState.deleteGlobalTags(names)
            isBusy = false
            if res.deleted > 0 {
                for n in names {
                    selectedTagsForMerge.remove(n)
                }
                if res.failed == 0 {
                    feedbackText = TroveL10n.f("tagmgr.feedback.batch_delete_ok", fallback: "已批量删除 %d 个全局标签（可用 ⌘Z 撤销）", res.deleted)
                    feedbackIsWarning = false
                } else {
                    feedbackText = TroveL10n.f("tagmgr.feedback.batch_delete_partial", fallback: "已删除 %d 个标签，%d 个失败", res.deleted, res.failed)
                    feedbackIsWarning = true
                }
            } else {
                feedbackText = TroveL10n.t("tagmgr.feedback.batch_delete_fail", fallback: "批量删除标签失败")
                feedbackIsWarning = true
            }
        }
    }

    private func requestSelectGroup(_ grp: TagGroupItem) {
        if !isCreatingNewGroup && selectedGroupId == grp.id { return }
        if hasUnsavedGroupDraftChanges {
            pendingGroupSwitch = .existing(grp)
        } else {
            selectGroup(grp)
        }
    }

    private func requestBeginCreateGroup() {
        if isCreatingNewGroup { return }
        if hasUnsavedGroupDraftChanges {
            pendingGroupSwitch = .createNew
        } else {
            beginCreateGroup()
        }
    }

    private func applyGroupSwitch(_ target: PendingGroupSwitchTarget) {
        switch target {
        case .existing(let grp):
            selectGroup(grp)
        case .createNew:
            beginCreateGroup()
        case .switchTab(let nextTab):
            if let grp = selectedGroup {
                selectGroup(grp)
            } else {
                isCreatingNewGroup = false
                groupNameDraft = ""
                groupColorDraft = ""
                groupTagsDraft = []
                groupAddTagText = ""
            }
            activeTab = nextTab
        case .dismissSheet:
            dismiss()
        }
    }

    private func selectGroup(_ grp: TagGroupItem) {
        isCreatingNewGroup = false
        selectedGroupId = grp.id
        groupNameDraft = grp.name
        groupColorDraft = grp.color ?? ""
        groupTagsDraft = grp.tags
        groupAddTagText = ""
    }

    private func beginCreateGroup() {
        isCreatingNewGroup = true
        selectedGroupId = nil
        groupNameDraft = ""
        groupColorDraft = "blue"
        groupTagsDraft = []
        groupAddTagText = ""
    }

    private func appendDraftGroupTags() {
        let parsed = TroveFormat.parseTags(groupAddTagText)
        for t in parsed {
            addSingleTagToGroupDraft(t)
        }
        groupAddTagText = ""
    }

    private func addSingleTagToGroupDraft(_ tag: String) {
        let clean = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if !groupTagsDraft.contains(where: { $0.lowercased() == clean.lowercased() }) {
            groupTagsDraft.append(clean)
        }
    }

    private func commitSaveGroup(thenSwitchTo nextTarget: PendingGroupSwitchTarget? = nil) {
        let name = groupNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if !groupAddTagText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            appendDraftGroupTags()
        }
        let colorVal: String? = groupColorDraft.isEmpty ? nil : groupColorDraft
        let tags = groupTagsDraft
        isBusy = true

        if isCreatingNewGroup {
            Task { @MainActor in
                let created = await appState.createTagGroup(name: name, color: colorVal, tags: tags)
                isBusy = false
                if let created {
                    if let nextTarget {
                        applyGroupSwitch(nextTarget)
                    } else {
                        selectGroup(created)
                    }
                    feedbackText = TroveL10n.f("tagmgr.feedback.group_created", fallback: "已创建标签组「%@」", created.name)
                    feedbackIsWarning = false
                } else {
                    feedbackText = TroveL10n.t("tagmgr.feedback.group_create_fail", fallback: "创建标签组失败")
                    feedbackIsWarning = true
                }
            }
        } else if let gid = selectedGroupId {
            Task { @MainActor in
                let ok = await appState.updateTagGroup(id: gid, name: name, color: groupColorDraft, tags: tags)
                isBusy = false
                if ok {
                    if let nextTarget {
                        applyGroupSwitch(nextTarget)
                    } else if let refreshed = appState.tagGroups.first(where: { $0.id == gid }) {
                        selectGroup(refreshed)
                    }
                    feedbackText = TroveL10n.f("tagmgr.feedback.group_saved", fallback: "已保存标签组「%@」", name)
                    feedbackIsWarning = false
                } else {
                    feedbackText = TroveL10n.t("tagmgr.feedback.group_update_fail", fallback: "更新标签组失败")
                    feedbackIsWarning = true
                }
            }
        } else {
            isBusy = false
        }
    }

    private func performDeleteGroup(_ grp: TagGroupItem) {
        isBusy = true
        Task { @MainActor in
            let ok = await appState.deleteTagGroup(id: grp.id)
            isBusy = false
            if ok {
                if let next = appState.tagGroups.first {
                    selectGroup(next)
                } else {
                    selectedGroupId = nil
                    isCreatingNewGroup = false
                }
                feedbackText = TroveL10n.f("tagmgr.feedback.group_deleted", fallback: "已删除标签组「%@」", grp.name)
                feedbackIsWarning = false
            } else {
                feedbackText = TroveL10n.t("tagmgr.feedback.group_delete_fail", fallback: "删除标签组失败")
                feedbackIsWarning = true
            }
        }
    }
}
