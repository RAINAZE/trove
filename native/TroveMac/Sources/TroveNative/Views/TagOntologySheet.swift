import SwiftUI

enum TagOntologySubTab: String, CaseIterable, Identifiable {
    case synonyms = "synonyms"
    case hierarchy = "hierarchy"
    case shadowTags = "shadowTags"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .synonyms: return TroveL10n.t("ontology.tab.synonyms", fallback: "同义词")
        case .hierarchy: return TroveL10n.t("ontology.tab.hierarchy", fallback: "层级树")
        case .shadowTags: return TroveL10n.t("ontology.tab.shadow_tags", fallback: "影子标签")
        }
    }
}

/// Standalone sheet retained for backward compatibility (`appState.showTagOntologySheet`);
/// shares its body with the unified `TagManagerSheet` workbench.
struct TagOntologySheet: View {
    let appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ViewState private var activeTab: TagOntologySubTab = .hierarchy

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(TroveL10n.t("ontology.sheet.title", fallback: "标签本体与层级树"))
                    .font(.headline)
                Spacer(minLength: 8)
                Picker(TroveL10n.t("ontology.picker.mode", fallback: "模式"), selection: $activeTab) {
                    ForEach(TagOntologySubTab.allCases) { tab in
                        Text(tab.label).tag(tab)
                    }
                }
                .labelsHidden()
                .troveTabPicker()
                .fixedSize()
                .accessibilityLabel(TroveL10n.t("ontology.a11y.switch_subtab", fallback: "切换标签本体子页"))
                Spacer(minLength: 8)
                Button(TroveL10n.t("common.done", fallback: "完成")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            TagOntologyWorkbenchView(
                appState: appState,
                activeTab: $activeTab,
                showInlineTabBar: false,
                onNavigateScope: { dismiss() }
            )
        }
        .frame(width: 620, height: 520)
    }
}

/// Reusable ontology editor (Synonyms, Visual Indented Hierarchy Tree, and Shadow Tags)
/// embedded inside `TagManagerSheet` and `TagOntologySheet`.
struct TagOntologyWorkbenchView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var selectionState: SelectionState
    @Binding var activeTab: TagOntologySubTab
    var showInlineTabBar: Bool = true
    var onNavigateScope: (() -> Void)? = nil

    init(
        appState: AppState,
        activeTab: Binding<TagOntologySubTab>,
        showInlineTabBar: Bool = true,
        onNavigateScope: (() -> Void)? = nil
    ) {
        self.appState = appState
        self._selectionState = ObservedObject(wrappedValue: appState.selectionState)
        self._activeTab = activeTab
        self.showInlineTabBar = showInlineTabBar
        self.onNavigateScope = onNavigateScope
    }

    @ViewState private var aliasDraft: String = ""
    @ViewState private var canonicalDraft: String = ""
    @ViewState private var childTagDraft: String = ""
    @ViewState private var parentTagDraft: String = ""
    @ViewState private var shadowTagDraft: String = ""

    private var selectedItemIds: [String] {
        let ids = appState.selectedItemIds()
        if !ids.isEmpty { return ids }
        if let idx = selectionState.primarySelectedIndex,
           let iid = appState.libHandle?.itemId(itemIdx: idx), !iid.isEmpty
        {
            return [iid]
        }
        return []
    }

    private var primaryItemName: String? {
        guard let idx = selectionState.primarySelectedIndex else { return nil }
        return appState.libHandle?.itemBrief(itemIdx: idx)?.name
    }

    private struct AggregatedShadowTag: Identifiable {
        var id: String { name.lowercased() }
        let name: String
        let count: Int
    }

    private func aggregatedShadowTags(for itemIds: [String]) -> [AggregatedShadowTag] {
        var counts: [String: Int] = [:]
        var displayNames: [String: String] = [:]
        for iid in itemIds {
            for tag in appState.extendedMeta.shadowTags(for: iid) {
                let low = tag.lowercased()
                counts[low, default: 0] += 1
                if displayNames[low] == nil {
                    displayNames[low] = tag
                }
            }
        }
        return counts.compactMap { low, count in
            guard let name = displayNames[low] else { return nil }
            return AggregatedShadowTag(name: name, count: count)
        }
        .sorted { a, b in
            if a.count != b.count { return a.count > b.count }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private var tagCountLookup: [String: Int] {
        var map: [String: Int] = [:]
        for t in appState.tags {
            map[t.name.lowercased()] = t.count
        }
        return map
    }

    var body: some View {
        VStack(spacing: 0) {
            if showInlineTabBar {
                HStack {
                    Picker(TroveL10n.t("ontology.picker.dimension", fallback: "本体维度"), selection: $activeTab) {
                        ForEach(TagOntologySubTab.allCases) { tab in
                            Text(tab.label).tag(tab)
                        }
                    }
                    .labelsHidden()
                    .troveTabPicker()
                    .fixedSize()
                    .accessibilityLabel(TroveL10n.t("ontology.a11y.switch_dimensions", fallback: "切换同义词、层级树与影子标签"))

                    Spacer()

                    Text(TroveL10n.f("ontology.summary.counts", fallback: "同义词 %d · 层级 %d", appState.extendedMeta.doc.tagSynonyms.count, appState.extendedMeta.doc.tagParents.count))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                Divider()
            }

            if !appState.isWritable {
                AIWarningBanner(appState.readOnlyReasonMessage)
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
            }

            switch activeTab {
            case .synonyms:
                synonymsForm
            case .hierarchy:
                hierarchyForm
            case .shadowTags:
                shadowTagsTab
            }
        }
    }

    // MARK: - Synonyms

    private var synonymsForm: some View {
        let pairs = appState.extendedMeta.doc.tagSynonyms.sorted { $0.key < $1.key }
        let canAdd = appState.isWritable
            && !aliasDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !canonicalDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return Form {
            Section {
                TextField(TroveL10n.t("ontology.syn.alias_label", fallback: "别名"), text: $aliasDraft, prompt: Text(TroveL10n.t("ontology.syn.alias_prompt", fallback: "例如：界面")))
                    .accessibilityLabel(TroveL10n.t("ontology.syn.alias_a11y", fallback: "同义词别名"))
                    .disabled(!appState.isWritable)
                TextField(TroveL10n.t("ontology.syn.canonical_label", fallback: "规范标签"), text: $canonicalDraft, prompt: Text(TroveL10n.t("ontology.syn.canonical_prompt", fallback: "例如：UI设计")))
                    .accessibilityLabel(TroveL10n.t("ontology.syn.canonical_a11y", fallback: "规范目标标签"))
                    .disabled(!appState.isWritable)
                    .onSubmit {
                        if canAdd { addSynonym() }
                    }

                if appState.isWritable {
                    TagAutocompleteSuggestionBar(
                        query: canonicalDraft,
                        allTags: appState.tags,
                        maxSuggestions: 8
                    ) { selected in
                        canonicalDraft = selected
                    }
                }

                HStack {
                    Spacer()
                    Button(TroveL10n.t("ontology.syn.add_action", fallback: "添加映射")) {
                        addSynonym()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!canAdd)
                }
            } header: {
                Text(TroveL10n.t("ontology.syn.new_header", fallback: "新建同义词"))
            } footer: {
                Text(TroveL10n.t("ontology.syn.new_footer", fallback: "搜索或使用别名标签时，将自动关联至对应的规范标签。"))
            }

            Section {
                if pairs.isEmpty {
                    TroveEmptyStateView(
                        TroveL10n.t("ontology.syn.empty_title", fallback: "暂无同义词映射"),
                        systemImage: "equal.square",
                        description: Text(TroveL10n.t("ontology.syn.empty_desc", fallback: "添加别名与规范标签的对应关系后，检索时会自动合并结果。"))
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                } else {
                    ForEach(pairs, id: \.key) { pair in
                        HStack(spacing: 8) {
                            Text("#\(pair.key)")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Image(systemName: "arrow.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                            Button {
                                appState.setScope(.tag(pair.value))
                                onNavigateScope?()
                            } label: {
                                Text("#\(pair.value)")
                                    .font(.callout.weight(.medium))
                            }
                            .buttonStyle(.plain)
                            Spacer()
                            Button(role: .destructive) {
                                if !appState.extendedMeta.removeTagSynonym(alias: pair.key), !appState.isWritable {
                                    appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .disabled(!appState.isWritable)
                            .help(TroveL10n.t("ontology.syn.remove_help", fallback: "删除映射"))
                            .accessibilityLabel(TroveL10n.f("ontology.syn.remove_a11y", fallback: "删除同义词映射 %@", pair.key))
                        }
                    }
                }
            } header: {
                Text(
                    pairs.isEmpty
                        ? TroveL10n.t("ontology.syn.list_header", fallback: "已配置的同义词")
                        : TroveL10n.f("ontology.syn.list_header_count", fallback: "已配置的同义词 (%d)", pairs.count)
                )
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Hierarchy & Visual Indented Tree

    private struct HierarchyTreeEntry: Identifiable {
        let id: String
        let tagName: String
        let parentName: String?
        let depth: Int
        let directChildrenCount: Int
    }

    private var hierarchyTreeEntries: [HierarchyTreeEntry] {
        let parentsByChild = appState.extendedMeta.doc.tagParents
        guard !parentsByChild.isEmpty else { return [] }

        // Build parentLower -> [childDisplay] and canonical casing lookup
        var childrenByParent: [String: [String]] = [:]
        var displayName: [String: String] = [:]
        for t in appState.tags {
            displayName[t.name.lowercased()] = t.name
        }

        var allNodes = Set<String>()
        var childNodes = Set<String>()

        for (childKey, parents) in parentsByChild {
            let childLow = childKey.lowercased()
            let childLabel = displayName[childLow] ?? childKey
            displayName[childLow] = childLabel
            allNodes.insert(childLow)
            childNodes.insert(childLow)

            for parent in parents {
                let pLow = parent.lowercased()
                if displayName[pLow] == nil { displayName[pLow] = parent }
                allNodes.insert(pLow)
                childrenByParent[pLow, default: []].append(childLow)
            }
        }

        for k in childrenByParent.keys {
            childrenByParent[k] = Array(Set(childrenByParent[k] ?? [])).sorted {
                (displayName[$0] ?? $0).localizedStandardCompare(displayName[$1] ?? $1) == .orderedAscending
            }
        }

        var roots = Array(allNodes.subtracting(childNodes)).sorted {
            (displayName[$0] ?? $0).localizedStandardCompare(displayName[$1] ?? $1) == .orderedAscending
        }
        if roots.isEmpty {
            // Cycle fallback: start from nodes that have children
            roots = Array(childrenByParent.keys).sorted()
        }

        var output: [HierarchyTreeEntry] = []
        func dfs(_ nodeLow: String, parentLabel: String?, depth: Int, path: Set<String>) {
            guard depth <= 5 else { return }
            let label = displayName[nodeLow] ?? nodeLow
            let children = childrenByParent[nodeLow] ?? []
            output.append(HierarchyTreeEntry(
                id: "\(depth)|\(parentLabel ?? "root")|\(nodeLow)|\(output.count)",
                tagName: label,
                parentName: parentLabel,
                depth: depth,
                directChildrenCount: children.count
            ))
            for childLow in children where !path.contains(childLow) {
                var nextPath = path
                nextPath.insert(childLow)
                dfs(childLow, parentLabel: label, depth: depth + 1, path: nextPath)
            }
        }

        for root in roots {
            dfs(root, parentLabel: nil, depth: 0, path: [root])
        }
        return output
    }

    private var hierarchyForm: some View {
        let rows = appState.extendedMeta.doc.tagParents.sorted { $0.key < $1.key }
        let treeEntries = hierarchyTreeEntries
        let counts = tagCountLookup
        let canAdd = appState.isWritable
            && !childTagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !parentTagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return Form {
            Section {
                TextField(TroveL10n.t("ontology.hier.child_label", fallback: "下级标签"), text: $childTagDraft, prompt: Text(TroveL10n.t("ontology.hier.child_prompt", fallback: "例如：柴犬")))
                    .accessibilityLabel(TroveL10n.t("ontology.hier.child_a11y", fallback: "下级子标签"))
                    .disabled(!appState.isWritable)
                if appState.isWritable {
                    TagAutocompleteSuggestionBar(
                        query: childTagDraft,
                        allTags: appState.tags,
                        maxSuggestions: 6
                    ) { selected in
                        childTagDraft = selected
                    }
                }

                TextField(TroveL10n.t("ontology.hier.parent_label", fallback: "上级标签"), text: $parentTagDraft, prompt: Text(TroveL10n.t("ontology.hier.parent_prompt", fallback: "例如：动物")))
                    .accessibilityLabel(TroveL10n.t("ontology.hier.parent_a11y", fallback: "上级父标签"))
                    .disabled(!appState.isWritable)
                    .onSubmit {
                        if canAdd { addHierarchy() }
                    }
                if appState.isWritable {
                    TagAutocompleteSuggestionBar(
                        query: parentTagDraft,
                        allTags: appState.tags,
                        excludedTags: childTagDraft.isEmpty ? [] : [childTagDraft],
                        maxSuggestions: 6
                    ) { selected in
                        parentTagDraft = selected
                    }
                }

                HStack {
                    Spacer()
                    Button(TroveL10n.t("ontology.hier.add_action", fallback: "建立关系")) {
                        addHierarchy()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!canAdd)
                }
            } header: {
                Text(TroveL10n.t("ontology.hier.new_header", fallback: "新建上下级关系"))
            } footer: {
                Text(TroveL10n.t("ontology.hier.new_footer", fallback: "筛选上级标签时，会自动包含其所有下级标签对应的素材。"))
            }

            if !treeEntries.isEmpty {
                Section {
                    ForEach(treeEntries) { entry in
                        HStack(spacing: 6) {
                            if entry.depth > 0 {
                                HStack(spacing: 0) {
                                    Color.clear.frame(width: CGFloat(entry.depth - 1) * 16)
                                    Image(systemName: "arrow.turn.down.right")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.tertiary)
                                        .frame(width: 16)
                                }
                            }
                            Image(systemName: entry.directChildrenCount > 0 ? "folder.badge.gearshape" : "tag")
                                .font(.caption)
                                .foregroundStyle(entry.depth == 0 ? Color.accentColor : Color.secondary)

                            Button {
                                appState.setScope(.tag(entry.tagName))
                                onNavigateScope?()
                            } label: {
                                Text("#\(entry.tagName)")
                                    .font(.callout.weight(entry.depth == 0 ? .semibold : .regular))
                            }
                            .buttonStyle(.plain)
                            .help(TroveL10n.f("ontology.hier.filter_tag_help", fallback: "在图库中筛选 #%@", entry.tagName))

                            if let c = counts[entry.tagName.lowercased()], c > 0 {
                                Text("\(c)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                            }

                            Spacer()

                            if let parent = entry.parentName {
                                Button(role: .destructive) {
                                    if !appState.extendedMeta.removeTagParent(child: entry.tagName, parent: parent), !appState.isWritable {
                                        appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                                    }
                                } label: {
                                    Image(systemName: "minus.circle")
                                        .symbolRenderingMode(.hierarchical)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                                .disabled(!appState.isWritable)
                                .help(TroveL10n.f("ontology.hier.unlink_help", fallback: "解除「%@」与上级「%@」的关联", entry.tagName, parent))
                                .accessibilityLabel(TroveL10n.f("ontology.hier.unlink_a11y", fallback: "解除 %@ 与 %@ 的层级关系", entry.tagName, parent))
                            }
                        }
                        .padding(.vertical, 1.5)
                    }
                } header: {
                    Text(TroveL10n.f("ontology.hier.tree_header", fallback: "本体层级树预览 (%d 节点)", treeEntries.count))
                }
            }

            Section {
                if rows.isEmpty {
                    TroveEmptyStateView(
                        TroveL10n.t("ontology.hier.empty_title", fallback: "暂无上下级关系"),
                        systemImage: "arrow.triangle.branch",
                        description: Text(TroveL10n.t("ontology.hier.empty_desc", fallback: "建立标签层级后，按上级标签筛选将自动涵盖下级标签。"))
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                } else {
                    ForEach(rows, id: \.key) { row in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("#\(row.key)")
                                .font(.callout.weight(.semibold))
                            FlowLayout(spacing: 6, lineSpacing: 6) {
                                ForEach(row.value, id: \.self) { parent in
                                    InspectorTokenPill(
                                        title: parent,
                                        systemImage: "arrow.turn.down.right",
                                        onRemove: appState.isWritable ? {
                                            if !appState.extendedMeta.removeTagParent(child: row.key, parent: parent), !appState.isWritable {
                                                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                                            }
                                        } : nil
                                    )
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, 3)
                    }
                }
            } header: {
                Text(
                    rows.isEmpty
                        ? TroveL10n.t("ontology.hier.details_header", fallback: "关系明细")
                        : TroveL10n.f("ontology.hier.details_header_count", fallback: "关系明细 (%d)", rows.count)
                )
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Shadow Tags

    @ViewBuilder
    private var shadowTagsTab: some View {
        let targetIds = selectedItemIds
        if !targetIds.isEmpty {
            let aggregated = aggregatedShadowTags(for: targetIds)
            let commonTags = Set(aggregated.filter { $0.count == targetIds.count }.map(\.name))
            let canAdd = appState.isWritable && !shadowTagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

            Form {
                Section {
                    if targetIds.count == 1 {
                        if let name = primaryItemName, !name.isEmpty {
                            LabeledContent(TroveL10n.t("ontology.shadow.current_asset", fallback: "当前素材")) {
                                Text(name)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    } else {
                        LabeledContent(TroveL10n.t("ontology.shadow.target_assets", fallback: "目标素材")) {
                            Text(TroveL10n.f("ontology.shadow.batch_selected", fallback: "已选中 %@ 项素材（批量应用）", TroveFormat.count(targetIds.count)))
                                .foregroundStyle(Color.accentColor)
                                .font(.callout.weight(.medium))
                        }
                    }

                    TextField(TroveL10n.t("ontology.shadow.add_label", fallback: "添加影子标签"), text: $shadowTagDraft, prompt: Text(TroveL10n.t("ontology.shadow.add_prompt", fallback: "输入标签，逗号分隔，回车确认")))
                        .accessibilityLabel(TroveL10n.t("ontology.shadow.add_a11y", fallback: "添加私有影子标签"))
                        .disabled(!appState.isWritable)
                        .onSubmit {
                            if canAdd { addShadow(to: targetIds) }
                        }

                    if appState.isWritable {
                        TagAutocompleteSuggestionBar(
                            query: shadowTagDraft,
                            allTags: appState.tags,
                            excludedTags: commonTags,
                            maxSuggestions: 8
                        ) { selected in
                            addShadowTags([selected], to: targetIds)
                        }
                    }

                    HStack {
                        Spacer()
                        Button(
                            targetIds.count > 1
                                ? TroveL10n.f("ontology.shadow.add_batch_action", fallback: "批量添加到 %d 项", targetIds.count)
                                : TroveL10n.t("ontology.shadow.add_action", fallback: "添加")
                        ) {
                            addShadow(to: targetIds)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!canAdd)
                    }
                } header: {
                    Text(TroveL10n.t("ontology.shadow.section_header", fallback: "私有影子标签"))
                } footer: {
                    Text(TroveL10n.t("ontology.shadow.section_footer", fallback: "仅在 Trove 中生效的私有标签，不会改动原资源库文件；多选时增删操作将作用于全部选中素材。"))
                }

                Section {
                    if aggregated.isEmpty {
                        TroveEmptyStateView(
                            TroveL10n.t("ontology.shadow.empty_title", fallback: "暂无影子标签"),
                            systemImage: "eye.slash",
                            description: Text(
                                targetIds.count > 1
                                    ? TroveL10n.f("ontology.shadow.empty_desc_multi", fallback: "当前选中的 %d 项素材均尚未添加私有标签。", targetIds.count)
                                    : TroveL10n.t("ontology.shadow.empty_desc_single", fallback: "当前选中素材尚未添加私有标签。")
                            )
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    } else {
                        FlowLayout(spacing: 6, lineSpacing: 6) {
                            ForEach(aggregated) { entry in
                                let isPartial = targetIds.count > 1 && entry.count < targetIds.count
                                let pillTitle = isPartial
                                    ? "#\(entry.name) (\(entry.count)/\(targetIds.count))"
                                    : "#\(entry.name)"
                                InspectorTokenPill(
                                    title: pillTitle,
                                    onTap: (isPartial && appState.isWritable) ? {
                                        addShadowTags([entry.name], to: targetIds)
                                    } : nil,
                                    onRemove: appState.isWritable ? {
                                        removeShadowTag(entry.name, from: targetIds)
                                    } : nil
                                )
                                .help(
                                    isPartial
                                        ? TroveL10n.f("ontology.shadow.pill_partial_help", fallback: "点按补齐到全部 %d 项选中素材，点按 × 从全部选中素材移除", targetIds.count)
                                        : (targetIds.count > 1
                                            ? TroveL10n.f("ontology.shadow.pill_remove_multi_help", fallback: "点按 × 从全部 %d 项选中素材移除", targetIds.count)
                                            : TroveL10n.t("ontology.shadow.pill_remove_single_help", fallback: "点按 × 从当前素材移除"))
                                )
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 2)
                    }
                } header: {
                    if targetIds.count == 1 {
                        Text(
                            aggregated.isEmpty
                                ? TroveL10n.t("ontology.shadow.list_single", fallback: "当前素材标签")
                                : TroveL10n.f("ontology.shadow.list_single_count", fallback: "当前素材标签 (%d)", aggregated.count)
                        )
                    } else {
                        Text(
                            aggregated.isEmpty
                                ? TroveL10n.t("ontology.shadow.list_multi", fallback: "已选素材影子标签")
                                : TroveL10n.f("ontology.shadow.list_multi_count", fallback: "已选 %d 项素材的影子标签 (%d)", targetIds.count, aggregated.count)
                        )
                    }
                }
            }
            .formStyle(.grouped)
        } else {
            TroveEmptyStateView(
                TroveL10n.t("ontology.shadow.no_selection_title", fallback: "未选中素材"),
                systemImage: "photo",
                description: Text(TroveL10n.t("ontology.shadow.no_selection_desc", fallback: "在画布中选中一个或多个素材后，即可在此管理它们的影子标签。"))
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Actions

    private func addSynonym() {
        if appState.extendedMeta.addTagSynonym(alias: aliasDraft, canonical: canonicalDraft) {
            aliasDraft = ""
            canonicalDraft = ""
        } else if !appState.isWritable {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
        }
    }

    private func addHierarchy() {
        if !appState.isWritable {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        if appState.extendedMeta.wouldCreateParentCycle(child: childTagDraft, parent: parentTagDraft) {
            appState.showToast(TroveL10n.t("ontology.hier.cycle_error", fallback: "无法建立循环层级关系（不能形成父子闭环）"), severity: .warning)
            return
        }
        if appState.extendedMeta.addTagParent(child: childTagDraft, parent: parentTagDraft) {
            childTagDraft = ""
            parentTagDraft = ""
        } else if !appState.isWritable {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
        }
    }

    private func addShadow(to itemIds: [String]) {
        let tags = TroveFormat.parseTags(shadowTagDraft)
        guard !tags.isEmpty, !itemIds.isEmpty else { return }
        if addShadowTags(tags, to: itemIds) {
            shadowTagDraft = ""
        }
    }

    @discardableResult
    private func addShadowTags(_ tags: [String], to itemIds: [String]) -> Bool {
        var anyOK = false
        for iid in itemIds {
            if appState.extendedMeta.addShadowTags(tags, for: iid) {
                anyOK = true
            }
        }
        if !anyOK && !appState.isWritable {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
        }
        return anyOK
    }

    private func removeShadowTag(_ tag: String, from itemIds: [String]) {
        var anyOK = false
        for iid in itemIds {
            if appState.extendedMeta.removeShadowTag(tag, from: iid) {
                anyOK = true
            }
        }
        if !anyOK && !appState.isWritable {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
        }
    }
}
