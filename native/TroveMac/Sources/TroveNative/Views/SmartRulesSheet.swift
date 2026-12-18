import SwiftUI

private enum SmartRulesTab: String, CaseIterable, Identifiable {
    case autoRules = "规则集"
    case exclusiveGroups = "互斥文件夹组"

    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .autoRules:
            return TroveL10n.t("smartrules.s2.tab.auto_rules", fallback: "规则集")
        case .exclusiveGroups:
            return TroveL10n.t("smartrules.s2.tab.exclusive_groups", fallback: "互斥文件夹组")
        }
    }
}

struct SmartRulesSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var libraryOps: LibraryOperationsController
    @ObservedObject private var workbench: WorkspaceTaskStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(appState: AppState) {
        self.appState = appState
        self._libraryOps = ObservedObject(wrappedValue: appState.libraryOps)
        self._workbench = ObservedObject(wrappedValue: appState.workbench)
    }

    @ViewState private var activeTab: SmartRulesTab = .autoRules

    // Rule builder drafts (supports create + edit existing rule)
    @ViewState private var review: RuleReviewTarget?
    @ViewState private var conditionsJSON: String?
    @ViewState private var editConditions = false
    @ViewState private var editingRuleId: String? = nil
    @ViewState private var ruleName: String = ""
    @ViewState private var ruleEnabled: Bool = true
    @ViewState private var extMatch: String = ""
    @ViewState private var minWidth: Int = 0
    @ViewState private var minStar: Int = 0
    @ViewState private var maxSizeMB: Double = 0
    @ViewState private var targetFolderId: String = ""
    @ViewState private var addTagsDraft: String = ""
    @ViewState private var targetTriage: TriageFlag = .none
    @ViewState private var autoOnIngest: Bool = false
    @ViewState private var autoOnWatch: Bool = false

    // Exclusive folder group drafts (supports create + edit existing group)
    @ViewState private var editingExGroupId: String? = nil
    @ViewState private var exGroupName: String = ""
    @ViewState private var exSelectedFolders: Set<String> = []
    @ViewState private var exFolderSearch: String = ""

    // Delete confirmation dialogs
    @ViewState private var pendingDeleteRule: AutoTriageRule? = nil
    @ViewState private var pendingDeleteExGroup: ExclusiveFolderGroup? = nil

    // Inline feedback banner & async apply state
    @ViewState private var feedbackText: String? = nil
    @ViewState private var feedbackIsWarning: Bool = false

    private var applyingRuleId: String? { libraryOps.applyingSmartRuleId }

    private var hasAtLeastOneAction: Bool {
        !targetFolderId.isEmpty
            || !TroveFormat.parseTags(addTagsDraft).isEmpty
            || targetTriage != .none
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if let msg = feedbackText {
                inlineFeedbackBanner(msg, isWarning: feedbackIsWarning)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                Divider()
            }

            switch activeTab {
            case .autoRules:
                autoRulesForm
            case .exclusiveGroups:
                exclusiveGroupsForm
            }
        }
        .troveAnimation(
            .easeOut(duration: 0.16),
            value: feedbackText,
            enabled: appState.displayOptions.enableAnimations,
            reduceMotion: reduceMotion
        )
        .frame(width: 720, height: 630)
        .sheet(item: $review) { target in
            RuleReviewSheet(appState: appState, target: target) { message, warning in
                setFeedback(message, isWarning: warning)
            }
        }
        .sheet(isPresented: $editConditions) {
            SmartFolderEditorSheet(
                appState: appState, editingId: nil, ruleConditions: conditionGroups(conditionsJSON),
                onSaveConditions: { conditionsJSON = $0 }
            )
        }
        .alert(
            TroveL10n.t("smartrules.s2.alert.delete_rule.title", fallback: "删除规则"),
            isPresented: Binding(
                get: { pendingDeleteRule != nil },
                set: { if !$0 { pendingDeleteRule = nil } }
            ),
            presenting: pendingDeleteRule
        ) { rule in
            Button(TroveL10n.t("smartrules.s2.common.delete", fallback: "删除"), role: .destructive) {
                if appState.extendedMeta.deleteAutoRule(id: rule.id) {
                    if editingRuleId == rule.id { resetDraft() }
                    setFeedback(
                        TroveL10n.f("smartrules.s2.feedback.rule_deleted", fallback: "已删除规则「%@」", rule.name),
                        isWarning: false
                    )
                } else {
                    setFeedback(appState.readOnlyReasonMessage, isWarning: true)
                }
                pendingDeleteRule = nil
            }
            Button(TroveL10n.t("smartrules.s2.common.cancel", fallback: "取消"), role: .cancel) {
                pendingDeleteRule = nil
            }
        } message: { rule in
            Text(TroveL10n.f(
                "smartrules.s2.alert.delete_rule.message",
                fallback: "确定要删除规则「%@」吗？删除后将不再参与手动或自动归类。",
                rule.name
            ))
        }
        .alert(
            TroveL10n.t("smartrules.s2.alert.delete_exgroup.title", fallback: "删除互斥文件夹组"),
            isPresented: Binding(
                get: { pendingDeleteExGroup != nil },
                set: { if !$0 { pendingDeleteExGroup = nil } }
            ),
            presenting: pendingDeleteExGroup
        ) { grp in
            Button(TroveL10n.t("smartrules.s2.common.delete", fallback: "删除"), role: .destructive) {
                if appState.extendedMeta.deleteExclusiveGroup(id: grp.id) {
                    if editingExGroupId == grp.id { resetExGroupDraft() }
                    setFeedback(
                        TroveL10n.f("smartrules.s2.feedback.exgroup_deleted", fallback: "已删除互斥组「%@」", grp.name),
                        isWarning: false
                    )
                } else {
                    setFeedback(appState.readOnlyReasonMessage, isWarning: true)
                }
                pendingDeleteExGroup = nil
            }
            Button(TroveL10n.t("smartrules.s2.common.cancel", fallback: "取消"), role: .cancel) {
                pendingDeleteExGroup = nil
            }
        } message: { grp in
            Text(TroveL10n.f(
                "smartrules.s2.alert.delete_exgroup.message",
                fallback: "确定要删除互斥文件夹组「%@」吗？不会删除其中的文件夹与素材，但移入操作将不再自动互斥。",
                grp.name
            ))
        }
    }

    private func setFeedback(_ text: String, isWarning: Bool = false) {
        feedbackText = text
        feedbackIsWarning = isWarning
    }

    private func inlineFeedbackBanner(_ message: String, isWarning: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(isWarning ? Color.orange : Color.accentColor)
            Text(message)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button {
                feedbackText = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("smartrules.s2.banner.dismiss", fallback: "关闭提示"))
            .help(TroveL10n.t("smartrules.s2.banner.dismiss", fallback: "关闭提示"))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(isWarning ? Color.orange.opacity(0.10) : Color.accentColor.opacity(0.09))
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack {
            Text(TroveL10n.f("smartrules.s2.header_title", fallback: "%@与互斥组", TroveL10n.termManualRules))
                .font(.headline)
            Spacer(minLength: 8)
            Picker(TroveL10n.t("smartrules.s2.header.mode_picker", fallback: "模式"), selection: $activeTab) {
                ForEach(SmartRulesTab.allCases) { tab in
                    Text(tab.displayTitle).tag(tab)
                }
            }
            .labelsHidden()
            .troveTabPicker()
            .fixedSize()
            .accessibilityLabel(TroveL10n.t("smartrules.s2.header.mode_a11y", fallback: "切换规则集与互斥文件夹组"))
            Spacer(minLength: 8)
            Button(TroveL10n.t("smartrules.s2.common.done", fallback: "完成")) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Tab 1: Manual & Triggered Rule Sets

    private func conditionGroups(_ json: String?) -> [SmartFolderConditionGroup] {
        guard let json, let objects = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]] else { return [] }
        return objects.compactMap(SmartFolderConditionGroup.init(dict:))
    }

    private var advancedConditions: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(TroveL10n.t("organize.conditions", fallback: "规则条件组"))
                Spacer()
                Button(TroveL10n.t("organize.import_filters", fallback: "使用当前筛选")) {
                    let snapshot = appState.currentSmartFolderConditions()
                    guard !snapshot.groups.isEmpty, snapshot.skipped.isEmpty else {
                        let warning = TroveL10n.t("organize.unsupported", fallback: "当前没有筛选，或包含无法保存的条件。原规则未改变。")
                        setFeedback(warning + " " + snapshot.skipped.joined(separator: ", "), isWarning: true)
                        return
                    }
                    conditionsJSON = FFIJSON.encode(snapshot.groups, context: "rule.conditions")
                }
                Button(TroveL10n.t("organize.edit_conditions", fallback: "编辑条件…")) { editConditions = true }
                if conditionsJSON != nil {
                    Button(TroveL10n.t("organize.clear_conditions", fallback: "清除")) { conditionsJSON = nil }
                }
            }
            .controlSize(.small)
            ForEach(conditionGroups(conditionsJSON)) { group in
                Text((group.negated ? "¬ " : "") + group.match + "  ·  " + group.rules.map { SmartFolderConditionRule.propertyLabel($0.property) }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(TroveL10n.t("organize.combine", fallback: "组内任选或全部匹配，可排除整组。每组均与上方条件叠加。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var pendingReviews: some View {
        let pending = workbench.receipts.filter { $0.kind == .rule && $0.needsAttention }
        if !pending.isEmpty {
            Section(TroveL10n.t("organize.pending", fallback: "待确认的规则修改")) {
                ForEach(pending) { receipt in
                    if let data = receipt.context, let rule = try? JSONDecoder().decode(AutoTriageRule.self, from: data) {
                        HStack {
                            Text(receipt.title).lineLimit(1)
                            Spacer()
                            Text(receipt.date, style: .date).foregroundStyle(.secondary)
                            Button(TroveL10n.f("organize.review_n", fallback: "核对 %lld 项…", receipt.entries.filter { $0.status.requiresAttention }.count)) {
                                review = RuleReviewTarget(rule: rule, receipt: receipt)
                            }
                            .disabled(applyingRuleId != nil)
                        }
                    }
                }
            }
        }
    }

    private var autoRulesForm: some View {
        let rules = appState.extendedMeta.doc.autoTriageRules
        let writable = appState.writableFolders
        let selectedFolderName = writable.first(where: { $0.id == targetFolderId })?.name
            ?? (targetFolderId.isEmpty
                ? TroveL10n.t("smartrules.s2.folder.none", fallback: "不归档")
                : TroveL10n.t("smartrules.s2.folder.physical_unavailable", fallback: "（原位物理目录不可归档）"))

        return Form {
            pendingReviews
            Section {
                TextField(
                    TroveL10n.t("smartrules.s2.field.rule_name", fallback: "规则名称"),
                    text: $ruleName,
                    prompt: Text(TroveL10n.t("smartrules.s2.field.rule_name_prompt", fallback: "例如：高清 PNG 精选"))
                )
                TextField(
                    TroveL10n.t("smartrules.s2.field.ext_match", fallback: "匹配格式"),
                    text: $extMatch,
                    prompt: Text(TroveL10n.t("smartrules.s2.field.ext_match_prompt", fallback: "如 png, jpg、raw（逗号分隔，raw 自动匹配常见 RAW）"))
                )

                LabeledContent(TroveL10n.t("smartrules.s2.field.min_width", fallback: "最小宽度")) {
                    HStack(spacing: 6) {
                        TextField("0", value: $minWidth, format: .number)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(width: 84)
                        Text("px")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                LabeledContent(TroveL10n.t("smartrules.s2.field.max_size", fallback: "文件上限")) {
                    HStack(spacing: 6) {
                        TextField("0", value: $maxSizeMB, format: .number)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(width: 84)
                        Text("MB")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Picker(TroveL10n.t("smartrules.s2.field.min_star", fallback: "最低评分"), selection: $minStar) {
                    Text(TroveL10n.t("smartrules.s2.field.min_star_any", fallback: "不限")).tag(0)
                    ForEach(1...5, id: \.self) { n in
                        Text(TroveL10n.f("smartrules.s2.field.min_star_n", fallback: "%lld 星及以上", n)).tag(n)
                    }
                }

                advancedConditions

                LabeledContent(TroveL10n.t("smartrules.s2.field.target_folder", fallback: "归入文件夹")) {
                    if writable.isEmpty && appState.isInPlaceLibrary {
                        Text(TroveL10n.t("smartrules.s2.folder.inplace_no_virtual", fallback: "原位库仅支持虚拟文件夹归档（暂无虚拟文件夹）"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        SearchableFolderPicker(
                            folders: writable,
                            checkedFolderIds: targetFolderId.isEmpty ? nil : [targetFolderId],
                            noneOptionTitle: TroveL10n.t("smartrules.s2.folder.none", fallback: "不归档"),
                            isNoneSelected: targetFolderId.isEmpty,
                            onSelectNone: { targetFolderId = "" }
                        ) { f in
                            targetFolderId = f.id
                        } label: {
                            HStack(spacing: 6) {
                                Text(selectedFolderName)
                                    .lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    TextField(
                        TroveL10n.t("smartrules.s2.field.add_tags", fallback: "追加标签"),
                        text: $addTagsDraft,
                        prompt: Text(TroveL10n.t("smartrules.s2.field.add_tags_prompt", fallback: "多个标签用逗号分隔"))
                    )
                    if !appState.tags.isEmpty {
                        TagAutocompleteSuggestionBar(
                            query: addTagsDraft,
                            allTags: appState.tags,
                            maxSuggestions: 6
                        ) { picked in
                            var parsed = TroveFormat.parseTags(addTagsDraft)
                            if !parsed.contains(where: { $0.lowercased() == picked.lowercased() }) {
                                parsed.append(picked)
                            }
                            addTagsDraft = parsed.joined(separator: ", ")
                        }
                    }
                }

                Picker(TroveL10n.t("smartrules.s2.field.triage", fallback: "审片标记"), selection: $targetTriage) {
                    ForEach(TriageFlag.allCases) { flag in
                        Text(triageLabel(flag)).tag(flag)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(TroveL10n.t("smartrules.s2.field.auto_triggers", fallback: "自动触发时机（可选）"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(TroveL10n.t("organize.automatic", fallback: "自动添加或填写空值。覆盖评分、审片标记、移出互斥文件夹及规则冲突会保留整项修改，等你确认。"))
                        .font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 16) {
                        Toggle(TroveL10n.t("smartrules.s2.field.auto_on_ingest", fallback: "新素材导入 / 采集入库时自动执行"), isOn: $autoOnIngest)
                            .toggleStyle(.checkbox)
                            .font(.caption)
                        Toggle(TroveL10n.t("smartrules.s2.field.auto_on_watch", fallback: "Watch 监控目录导入时自动执行"), isOn: $autoOnWatch)
                            .toggleStyle(.checkbox)
                            .font(.caption)
                    }
                }

                HStack {
                    if !hasAtLeastOneAction {
                        Text(TroveL10n.t("smartrules.s2.hint.need_action", fallback: "请至少配置一项动作（归入文件夹、追加标签或审片标记）"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else {
                        Text(TroveL10n.t("smartrules.s2.hint.zero_unlimited", fallback: "数值填 0 表示不限制该条件"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if editingRuleId != nil {
                        Button(TroveL10n.t("smartrules.s2.common.cancel_edit", fallback: "取消编辑")) {
                            resetDraft()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Button(editingRuleId == nil
                        ? TroveL10n.t("smartrules.s2.action.add_rule", fallback: "添加规则")
                        : TroveL10n.t("smartrules.s2.common.save_changes", fallback: "保存修改")) {
                        saveRule()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!hasAtLeastOneAction)
                }
            } header: {
                Text(editingRuleId == nil
                    ? TroveL10n.t("smartrules.s2.section.new_rule", fallback: "新建规则")
                    : TroveL10n.t("smartrules.s2.section.edit_rule", fallback: "编辑规则"))
            } footer: {
                Text(TroveL10n.t("smartrules.s2.section.rule_footer", fallback: "可随时点按「试运行」预览匹配数量，或「立即应用」作用于当前视图；开启自动触发后，所有新导入/采集或 Watch 导入的素材将自动归类。"))
            }

            Section {
                if rules.isEmpty {
                    TroveEmptyStateView(
                        TroveL10n.t("smartrules.s2.empty.rules_title", fallback: "暂无规则"),
                        systemImage: "wand.and.stars",
                        description: Text(TroveL10n.t("smartrules.s2.empty.rules_desc", fallback: "设置筛选条件与归类动作后，可试运行并立即应用，或配置为导入/采集与 Watch 自动触发。"))
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                } else {
                    ForEach(Array(rules.enumerated()), id: \.element.id) { ruleIdx, rule in
                        let isEditingThis = editingRuleId == rule.id
                        let isApplyingThis = applyingRuleId == rule.id

                        HStack(spacing: 10) {
                            Toggle(
                                "",
                                isOn: Binding(
                                    get: { rule.enabled },
                                    set: { next in
                                        var updated = rule
                                        updated.enabled = next
                                        if appState.extendedMeta.upsertAutoRule(updated) {
                                            setFeedback(
                                                next
                                                    ? TroveL10n.f("smartrules.s2.feedback.rule_enabled", fallback: "规则「%@」已启用", rule.name)
                                                    : TroveL10n.f("smartrules.s2.feedback.rule_disabled", fallback: "规则「%@」已停用", rule.name),
                                                isWarning: false
                                            )
                                        } else {
                                            setFeedback(appState.readOnlyReasonMessage, isWarning: true)
                                        }
                                    }
                                )
                            )
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .help(rule.enabled
                                ? TroveL10n.t("smartrules.s2.rule.enabled_tip", fallback: "已启用")
                                : TroveL10n.t("smartrules.s2.rule.disabled_tip", fallback: "已停用（不参与自动触发）"))
                            .accessibilityLabel(TroveL10n.f("smartrules.s2.rule.toggle_a11y", fallback: "启用或停用规则 %@", rule.name))

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(rule.name)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(rule.enabled ? .primary : .secondary)
                                    if isEditingThis {
                                        AIStatusBadge(TroveL10n.t("smartrules.s2.badge.editing", fallback: "编辑中"), style: .accent)
                                    }
                                    if rule.autoOnIngest {
                                        AIStatusBadge(TroveL10n.t("smartrules.s2.badge.auto_ingest", fallback: "入库自动"), style: .neutral)
                                    }
                                    if rule.autoOnWatch {
                                        AIStatusBadge(TroveL10n.t("smartrules.s2.badge.auto_watch", fallback: "Watch 自动"), style: .neutral)
                                    }
                                }
                                Text(ruleSummary(rule))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }

                            Spacer(minLength: 6)

                            if rules.count > 1 {
                                HStack(spacing: 2) {
                                    Button {
                                        if !appState.extendedMeta.moveAutoRule(id: rule.id, delta: -1) {
                                            setFeedback(appState.readOnlyReasonMessage, isWarning: true)
                                        }
                                    } label: {
                                        Image(systemName: "chevron.up")
                                            .font(.system(size: 10, weight: .semibold))
                                            .frame(minWidth: 24, minHeight: 24)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(ruleIdx == 0 || !appState.isWritable)
                                    .help(TroveL10n.t("smartrules.s2.rule.move_up_tip", fallback: "上移规则优先级"))
                                    .accessibilityLabel(TroveL10n.f("smartrules.s2.rule.move_up_a11y", fallback: "上移规则 %@", rule.name))

                                    Button {
                                        if !appState.extendedMeta.moveAutoRule(id: rule.id, delta: 1) {
                                            setFeedback(appState.readOnlyReasonMessage, isWarning: true)
                                        }
                                    } label: {
                                        Image(systemName: "chevron.down")
                                            .font(.system(size: 10, weight: .semibold))
                                            .frame(minWidth: 24, minHeight: 24).contentShape(Rectangle())
                                    }
                                    .buttonStyle(.borderless)
                                    .help(TroveL10n.t("smartrules.s2.rule.move_down_tip", fallback: "下移规则优先级"))
                                    .accessibilityLabel(TroveL10n.f("smartrules.s2.rule.move_down_a11y", fallback: "下移规则 %@", rule.name))
                                    .disabled(ruleIdx >= rules.count - 1 || !appState.isWritable)
                                }
                            }

                            Button {
                                beginEditing(rule)
                            } label: {
                                Image(systemName: "pencil")
                                    .frame(minWidth: 24, minHeight: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .help(TroveL10n.t("smartrules.s2.rule.edit_tip", fallback: "编辑此规则"))
                            .accessibilityLabel(TroveL10n.f("smartrules.s2.rule.edit_a11y", fallback: "编辑规则 %@", rule.name))

                            Button {
                                review = RuleReviewTarget(rule: rule)
                            } label: {
                                if isApplyingThis { ProgressView().controlSize(.mini) }
                                else { Text(TroveL10n.t("organize.dry_run", fallback: "试运行与核对…")) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(applyingRuleId != nil)

                            Button(role: .destructive) {
                                pendingDeleteRule = rule
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help(TroveL10n.t("smartrules.s2.alert.delete_rule.title", fallback: "删除规则"))
                            .accessibilityLabel(TroveL10n.f("smartrules.s2.rule.delete_a11y", fallback: "删除规则 %@", rule.name))
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                Text(rules.isEmpty
                    ? TroveL10n.termManualRules
                    : TroveL10n.f("smartrules.s2.section.rules_count", fallback: "%@（共 %lld 条）", TroveL10n.termManualRules, rules.count))
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 2: Exclusive Folder Groups

    private var exclusiveGroupsForm: some View {
        let groups = appState.extendedMeta.doc.exclusiveFolderGroups
        let writable = appState.writableFolders
        let folderNames = Dictionary(
            appState.flatFolders.map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        let folderQuery = exFolderSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filteredFolders = folderQuery.isEmpty
            ? writable
            : writable.filter { $0.name.lowercased().contains(folderQuery) }

        return Form {
            Section {
                TextField(
                    TroveL10n.t("smartrules.s2.exgroup.name_field", fallback: "组名称"),
                    text: $exGroupName,
                    prompt: Text(TroveL10n.t("smartrules.s2.exgroup.name_prompt", fallback: "例如：审稿状态"))
                )

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(TroveL10n.f("smartrules.s2.exgroup.pick_folders", fallback: "选择可写互斥文件夹（共 %lld 个）", writable.count))
                            .font(.callout)
                        Spacer()
                        if writable.count > 10 {
                            TextField(TroveL10n.t("smartrules.s2.exgroup.filter_folders", fallback: "筛选文件夹…"), text: $exFolderSearch)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .frame(width: 180)
                        }
                    }

                    if writable.isEmpty {
                        Text(appState.isInPlaceLibrary
                            ? TroveL10n.t("smartrules.s2.exgroup.empty_inplace", fallback: "原位库物理目录不可作为互斥组，请先在侧栏创建虚拟文件夹。")
                            : TroveL10n.t("smartrules.s2.exgroup.empty_library", fallback: "当前资源库暂无文件夹"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if filteredFolders.isEmpty {
                        Text(TroveL10n.f("smartrules.s2.exgroup.no_filter_match", fallback: "未找到匹配「%@」的文件夹", exFolderSearch))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            FlowLayout(spacing: 6, lineSpacing: 6) {
                                ForEach(filteredFolders) { folder in
                                    let picked = exSelectedFolders.contains(folder.id)
                                    Button {
                                        if picked {
                                            exSelectedFolders.remove(folder.id)
                                        } else {
                                            exSelectedFolders.insert(folder.id)
                                        }
                                    } label: {
                                        HStack(spacing: 4) {
                                            if picked {
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 9.5, weight: .semibold))
                                            }
                                            Text(folder.name)
                                                .font(.caption)
                                                .lineLimit(1)
                                        }
                                        .foregroundStyle(picked ? Color.accentColor : Color.primary)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(
                                            picked ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.055),
                                            in: Capsule()
                                        )
                                        .overlay(
                                            Capsule()
                                                .strokeBorder(
                                                    picked ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.10),
                                                    lineWidth: picked ? 1.0 : 0.5
                                                )
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 2)
                        }
                        .frame(maxHeight: 150)
                    }
                }
                .padding(.vertical, 2)

                HStack {
                    Text(TroveL10n.f("smartrules.s2.exgroup.selected_count", fallback: "已选 %lld 个文件夹（至少选择 2 个）", exSelectedFolders.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if editingExGroupId != nil {
                        Button(TroveL10n.t("smartrules.s2.common.cancel_edit", fallback: "取消编辑")) {
                            resetExGroupDraft()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Button(editingExGroupId == nil
                        ? TroveL10n.t("smartrules.s2.exgroup.create", fallback: "创建互斥组")
                        : TroveL10n.t("smartrules.s2.common.save_changes", fallback: "保存修改")) {
                        let trimmed = exGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let groupTitle = trimmed.isEmpty
                            ? TroveL10n.t("smartrules.s2.tab.exclusive_groups", fallback: "互斥文件夹组")
                            : trimmed
                        let isEditing = editingExGroupId != nil
                        let grp = ExclusiveFolderGroup(
                            id: editingExGroupId ?? "exg_\(UUID().uuidString.prefix(8))",
                            name: groupTitle,
                            folderIds: Array(exSelectedFolders)
                        )
                        if appState.extendedMeta.upsertExclusiveGroup(grp) {
                            resetExGroupDraft()
                            setFeedback(
                                isEditing
                                    ? TroveL10n.f("smartrules.s2.feedback.exgroup_updated", fallback: "已更新互斥文件夹组「%@」", groupTitle)
                                    : TroveL10n.f("smartrules.s2.feedback.exgroup_created", fallback: "已创建互斥文件夹组「%@」", groupTitle),
                                isWarning: false
                            )
                        } else {
                            setFeedback(appState.readOnlyReasonMessage, isWarning: true)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(exSelectedFolders.count < 2)
                }
            } header: {
                Text(editingExGroupId == nil
                    ? TroveL10n.t("smartrules.s2.exgroup.section_new", fallback: "新建互斥文件夹组")
                    : TroveL10n.t("smartrules.s2.exgroup.section_edit", fallback: "编辑互斥文件夹组"))
            } footer: {
                Text(TroveL10n.t("smartrules.s2.exgroup.footer", fallback: "素材归入组内任一文件夹时，会自动从同组其余文件夹移出，适合「待审 / 已定稿 / 废片」等状态流转。"))
            }

            Section {
                if groups.isEmpty {
                    TroveEmptyStateView(
                        TroveL10n.t("smartrules.s2.exgroup.empty_title", fallback: "暂无互斥文件夹组"),
                        systemImage: "arrow.left.arrow.right.square",
                        description: Text(TroveL10n.t("smartrules.s2.exgroup.empty_desc", fallback: "选择至少两个文件夹后，即可创建自动互斥的工作流状态组。"))
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                } else {
                    ForEach(groups) { grp in
                        let isEditingGrp = editingExGroupId == grp.id
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(grp.name)
                                        .font(.body.weight(.medium))
                                    if isEditingGrp {
                                        AIStatusBadge(TroveL10n.t("smartrules.s2.badge.editing", fallback: "编辑中"), style: .accent)
                                    }
                                }
                                Text(grp.folderIds.map { folderNames[$0] ?? $0 }.joined(separator: "  ⇄  "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer(minLength: 8)
                            Button {
                                beginEditingExGroup(grp)
                            } label: {
                                Image(systemName: "pencil")
                            }
                            .buttonStyle(.borderless)
                            .help(TroveL10n.t("smartrules.s2.exgroup.edit_tip", fallback: "编辑互斥组"))
                            .accessibilityLabel(TroveL10n.f("smartrules.s2.exgroup.edit_a11y", fallback: "编辑互斥组 %@", grp.name))

                            Button(role: .destructive) {
                                pendingDeleteExGroup = grp
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help(TroveL10n.t("smartrules.s2.exgroup.delete_tip", fallback: "删除互斥组"))
                            .accessibilityLabel(TroveL10n.f("smartrules.s2.exgroup.delete_a11y", fallback: "删除互斥组 %@", grp.name))
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                Text(groups.isEmpty
                    ? TroveL10n.t("smartrules.s2.exgroup.section_list", fallback: "已创建的互斥组")
                    : TroveL10n.f("smartrules.s2.exgroup.section_list_count", fallback: "已创建的互斥组 (%lld)", groups.count))
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Helpers

    private func beginEditingExGroup(_ grp: ExclusiveFolderGroup) {
        editingExGroupId = grp.id
        exGroupName = grp.name
        let validIds = Set(appState.writableFolders.map(\.id))
        exSelectedFolders = Set(grp.folderIds.filter { validIds.contains($0) })
        exFolderSearch = ""
    }

    private func resetExGroupDraft() {
        editingExGroupId = nil
        exGroupName = ""
        exSelectedFolders.removeAll()
        exFolderSearch = ""
    }

    private func beginEditing(_ rule: AutoTriageRule) {
        editingRuleId = rule.id
        ruleName = rule.name
        ruleEnabled = rule.enabled
        extMatch = rule.extMatch
        minWidth = rule.minWidth
        minStar = rule.minStar
        maxSizeMB = rule.maxSizeMB
        targetFolderId = appState.writableFolders.contains(where: { $0.id == rule.targetFolderId }) ? rule.targetFolderId : ""
        addTagsDraft = rule.addTags.joined(separator: ", ")
        targetTriage = rule.setTriage ?? .none
        autoOnIngest = rule.autoOnIngest
        autoOnWatch = rule.autoOnWatch
        conditionsJSON = rule.conditionsJSON
    }

    private func resetDraft() {
        editingRuleId = nil
        ruleName = ""
        ruleEnabled = true
        extMatch = ""
        minWidth = 0
        minStar = 0
        maxSizeMB = 0
        targetFolderId = ""
        addTagsDraft = ""
        targetTriage = .none
        autoOnIngest = false
        autoOnWatch = false
        conditionsJSON = nil
    }

    private func normalizedExtMatchDraft(_ raw: String) -> String {
        let seps = CharacterSet(charactersIn: ",，、;； ")
        var out: [String] = []
        var seen = Set<String>()
        for part in raw.components(separatedBy: seps) {
            let clean = part
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                .lowercased()
            if !clean.isEmpty && seen.insert(clean).inserted {
                out.append(clean)
            }
        }
        return out.joined(separator: ", ")
    }

    private func saveRule() {
        let tags = TroveFormat.parseTags(addTagsDraft)
        guard !targetFolderId.isEmpty || !tags.isEmpty || targetTriage != .none else {
            setFeedback(
                TroveL10n.t("smartrules.s2.feedback.need_action", fallback: "请至少配置一项归类动作（归入文件夹、追加标签或审片标记）"),
                isWarning: true
            )
            return
        }
        let trimmedName = ruleName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty ? TroveL10n.t("smartrules.s2.default_rule_name", fallback: "规则") : trimmedName
        let isEditing = editingRuleId != nil
        let rule = AutoTriageRule(
            id: editingRuleId ?? "rule_\(UUID().uuidString.prefix(8))",
            name: finalName,
            enabled: ruleEnabled,
            extMatch: normalizedExtMatchDraft(extMatch),
            minWidth: max(0, minWidth),
            maxSizeMB: max(0, maxSizeMB),
            minStar: minStar,
            targetFolderId: targetFolderId,
            addTags: tags,
            setTriage: targetTriage == .none ? nil : targetTriage,
            autoOnIngest: autoOnIngest,
            autoOnWatch: autoOnWatch,
            conditionsJSON: conditionsJSON
        )
        if appState.extendedMeta.upsertAutoRule(rule) {
            resetDraft()
            setFeedback(
                isEditing
                    ? TroveL10n.f("smartrules.s2.feedback.rule_updated", fallback: "已更新规则「%@」", finalName)
                    : TroveL10n.f("smartrules.s2.feedback.rule_added", fallback: "已添加规则「%@」", finalName),
                isWarning: false
            )
        } else {
            setFeedback(appState.readOnlyReasonMessage, isWarning: true)
        }
    }

    private func triageLabel(_ flag: TriageFlag) -> String {
        switch flag {
        case .none: return TroveL10n.t("smartrules.s2.triage.none", fallback: "不设置")
        case .pick: return TroveL10n.t("smartrules.s2.triage.pick", fallback: "精选")
        case .reject: return TroveL10n.t("smartrules.s2.triage.reject", fallback: "淘汰")
        }
    }

    private func formatMaxSizeMB(_ mb: Double) -> String {
        if mb < 1.0 {
            let kb = max(1, Int((mb * 1024.0).rounded()))
            let rawStr = String(format: "%.2f", mb)
                .replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\.$"#, with: "", options: .regularExpression)
            return TroveL10n.f("smartrules.s2.size_mb_approx_kb", fallback: "%@ MB（约 %lld KB）", rawStr, kb)
        }
        if abs(mb.rounded() - mb) < 0.005 {
            return "\(Int(mb.rounded())) MB"
        }
        let rawStr = String(format: "%.2f", mb)
            .replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\.$"#, with: "", options: .regularExpression)
        return "\(rawStr) MB"
    }

    private func ruleSummary(_ rule: AutoTriageRule) -> String {
        var conds: [String] = []
        if rule.conditionsJSON != nil {
            conds.append(TroveL10n.f("organize.groups", fallback: "%lld 组附加条件", conditionGroups(rule.conditionsJSON).count))
        }
        let displayExtTokens = normalizedExtMatchDraft(rule.extMatch)
        if !displayExtTokens.isEmpty {
            let formattedExts = displayExtTokens
                .split(separator: ",")
                .map { token -> String in
                    let t = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    return t == "raw" ? TroveL10n.t("smartrules.s2.summary.raw_formats", fallback: "RAW（常见原生格式）") : t.uppercased()
                }
                .joined(separator: " / ")
            conds.append(TroveL10n.f("smartrules.s2.summary.format", fallback: "格式 %@", formattedExts))
        }
        if rule.minWidth > 0 { conds.append(TroveL10n.f("smartrules.s2.summary.min_width", fallback: "宽度 ≥ %lld px", rule.minWidth)) }
        if rule.minStar > 0 { conds.append(TroveL10n.f("smartrules.s2.summary.min_star", fallback: "评分 ≥ %lld 星", rule.minStar)) }
        if rule.maxSizeMB > 0 { conds.append(TroveL10n.f("smartrules.s2.summary.max_size", fallback: "大小 ≤ %@", formatMaxSizeMB(rule.maxSizeMB))) }
        let lhs = conds.isEmpty ? TroveL10n.t("smartrules.s2.summary.all_assets", fallback: "全部素材") : conds.joined(separator: " · ")

        var acts: [String] = []
        if !rule.targetFolderId.isEmpty {
            let fn = appState.flatFolders.first { $0.id == rule.targetFolderId }?.name ?? rule.targetFolderId
            acts.append(TroveL10n.f("smartrules.s2.summary.put_folder", fallback: "归入「%@」", fn))
        }
        if !rule.addTags.isEmpty {
            acts.append(TroveL10n.f("smartrules.s2.summary.add_tags", fallback: "添加标签 %@", rule.addTags.map { "#\($0)" }.joined(separator: " ")))
        }
        if let t = rule.setTriage {
            acts.append(TroveL10n.f("smartrules.s2.summary.mark_triage", fallback: "标记为%@", triageLabel(t)))
        }
        let rhs = acts.isEmpty ? TroveL10n.t("smartrules.s2.summary.no_action", fallback: "无动作") : acts.joined(separator: " · ")
        return "\(lhs) → \(rhs)"
    }
}
