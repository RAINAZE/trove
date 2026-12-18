import AppKit
import SwiftUI

struct SmartFolderEditorSheet: View {
    @ObservedObject var appState: AppState
    let editingId: String?
    var ruleConditions: [SmartFolderConditionGroup]? = nil
    var onSaveConditions: ((String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @ViewState private var nameDraft: String = ""
    @ViewState private var iconDraft: String = ""
    @ViewState private var iconColorDraft: String = "blue"
    @ViewState private var groups: [SmartFolderConditionGroup] = [
        SmartFolderConditionGroup(match: "AND", rules: [SmartFolderConditionRule.defaultRule(for: "rating")])
    ]
    @ViewState private var rawSetTexts: [UUID: String] = [:]
    @ViewState private var isSaving: Bool = false
    @ViewState private var showDeleteConfirm: Bool = false
    @ViewState private var errorMessage: String? = nil
    @ViewState private var liveMatchCount: Int? = nil

    private var livePreviewSignature: String {
        let arr = groups.filter { !$0.rules.isEmpty }.map { $0.toJSONObject() }
        guard let data = try? JSONSerialization.data(withJSONObject: arr, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8)
        else { return "" }
        return str
    }

    private static let colorOptions: [(id: String, color: Color)] = [
        ("blue", .blue),
        ("purple", .purple),
        ("pink", .pink),
        ("red", .red),
        ("orange", .orange),
        ("yellow", .yellow),
        ("green", .green),
        ("teal", .teal),
    ]

    private static var typeOptions: [(value: String, label: String)] {
        [
            ("image", TroveL10n.t("rename.s2.sf.type.image", fallback: "图片（全部）")),
            ("video", TroveL10n.t("rename.s2.sf.type.video", fallback: "视频（全部）")),
            ("audio", TroveL10n.t("rename.s2.sf.type.audio", fallback: "音频（全部）")),
            ("raw", TroveL10n.t("rename.s2.sf.type.raw", fallback: "RAW 原始格式")),
            ("office", TroveL10n.t("rename.s2.sf.type.office", fallback: "办公/PDF 文档")),
            ("font", TroveL10n.t("rename.s2.sf.type.font", fallback: "字体")),
            ("png", "PNG"),
            ("jpg", "JPG"),
            ("jpeg", "JPEG"),
            ("webp", "WebP"),
            ("gif", "GIF"),
            ("svg", "SVG"),
            ("psd", "PSD"),
            ("pdf", "PDF"),
            ("tif", "TIFF"),
            ("avif", "AVIF"),
        ]
    }

    private var isEditing: Bool {
        editingId != nil
    }

    private var canSave: Bool {
        (onSaveConditions != nil || !nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            && groups.contains(where: { !$0.rules.isEmpty })
            && appState.isWritable
            && !isSaving
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !appState.isWritable {
                        AIWarningBanner(appState.readOnlyReasonMessage)
                    }

                    if let err = errorMessage {
                        AIWarningBanner(err)
                    }

                    if onSaveConditions == nil { basicInfoCard }

                    ForEach(Array(groups.enumerated()), id: \.element.id) { gIdx, group in
                        conditionGroupCard(groupId: group.id, displayIndex: gIdx)
                    }

                    HStack {
                        Button {
                            groups.append(
                                SmartFolderConditionGroup(
                                    match: "AND",
                                    rules: [SmartFolderConditionRule.defaultRule(for: "tags")]
                                )
                            )
                        } label: {
                            Label(
                                TroveL10n.t("rename.s2.sf.add_group", fallback: "添加条件组（组间 AND 叠加）"),
                                systemImage: "plus.rectangle.on.rectangle"
                            )
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!appState.isWritable)

                        Spacer()
                    }
                }
                .padding(20)
            }

            Divider()
            footerBar
        }
        .frame(width: 740, height: 600)
        .onAppear {
            loadExistingIfNeeded()
        }
        .task(id: livePreviewSignature) {
            guard onSaveConditions == nil else { return }
            let json = livePreviewSignature
            guard !json.isEmpty, let lib = appState.libHandle else {
                liveMatchCount = nil
                return
            }
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let total = await Task.detached(priority: .userInitiated) {
                lib.queryMatchCount(conditionsJSON: json)
            }.value
            guard !Task.isCancelled else { return }
            liveMatchCount = total
        }
        .alert(TroveL10n.t("rename.s2.sf.delete_alert.title", fallback: "确认删除智能文件夹？"), isPresented: $showDeleteConfirm) {
            Button(TroveL10n.t("rename.s2.common.delete", fallback: "删除"), role: .destructive) {
                performDelete()
            }
            Button(TroveL10n.t("rename.s2.common.cancel", fallback: "取消"), role: .cancel) {}
        } message: {
            Text(TroveL10n.f(
                "rename.s2.sf.delete_alert.message",
                fallback: "仅删除智能文件夹「%@」本身，不会删除任何素材文件（可用 ⌘Z 撤销）。",
                nameDraft
            ))
        }
    }

    private func loadExistingIfNeeded() {
        let parsed: [SmartFolderConditionGroup]
        if let ruleConditions {
            parsed = ruleConditions
        } else {
            guard let editingId, let existing = appState.smartFolders.first(where: { $0.id == editingId }) else { return }
            nameDraft = existing.name
            iconDraft = existing.icon ?? ""
            iconColorDraft = existing.iconColor ?? "blue"
            parsed = existing.conditionGroups
        }
        if !parsed.isEmpty {
            groups = parsed
            var texts: [UUID: String] = [:]
            for g in parsed {
                for r in g.rules where SmartFolderConditionRule.isSetProperty(r.property) {
                    let initial = r.listValues.isEmpty ? r.stringValue : r.listValues.joined(separator: ", ")
                    texts[r.id] = initial
                }
            }
            rawSetTexts = texts
        }
    }

    // MARK: - ID-Based Safe Group & Rule Accessors

    private func group(for id: UUID) -> SmartFolderConditionGroup? {
        groups.first(where: { $0.id == id })
    }

    private func mutateGroup(_ id: UUID, _ body: (inout SmartFolderConditionGroup) -> Void) {
        guard let gi = groups.firstIndex(where: { $0.id == id }) else { return }
        body(&groups[gi])
    }

    private func rule(groupId: UUID, ruleId: UUID) -> SmartFolderConditionRule? {
        groups.first(where: { $0.id == groupId })?.rules.first(where: { $0.id == ruleId })
    }

    private func mutateRule(groupId: UUID, ruleId: UUID, _ body: (inout SmartFolderConditionRule) -> Void) {
        guard let gi = groups.firstIndex(where: { $0.id == groupId }),
              let ri = groups[gi].rules.firstIndex(where: { $0.id == ruleId })
        else { return }
        body(&groups[gi].rules[ri])
    }

    private static func defaultRuleForEditor(property prop: String) -> SmartFolderConditionRule {
        let p = SmartFolderConditionRule.canonicalProperty(prop)
        switch p {
        case "domain":
            return SmartFolderConditionRule(property: "domain", method: "equal", stringValue: AssetDomain.visual2d.wireKey)
        case "representation":
            return SmartFolderConditionRule(property: "representation", method: "equal", stringValue: AssetRepresentation.atomic.wireKey)
        case "compoundKind":
            return SmartFolderConditionRule(property: "compoundKind", method: "equal", stringValue: CompoundKind.rawJpgPair.wireKey)
        case "traits":
            return SmartFolderConditionRule(property: "traits", method: "union", listValues: [])
        case "memberCount":
            return SmartFolderConditionRule(property: "memberCount", method: ">=", numberValue: 2)
        default:
            return SmartFolderConditionRule.defaultRule(for: p)
        }
    }

    private static func dateFromStoredTimestamp(_ raw: Double, fallback: Date = Date()) -> Date {
        guard raw >= 100_000_000_000 else {
            return fallback
        }
        return Date(timeIntervalSince1970: raw / 1000.0)
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(TroveFormat.colorFromName(iconColorDraft) ?? Color.accentColor)
                .symbolRenderingMode(.hierarchical)

            VStack(alignment: .leading, spacing: 2) {
                Text(onSaveConditions != nil ? TroveL10n.t("organize.conditions", fallback: "规则条件组") : isEditing
                    ? TroveL10n.t("rename.s2.sf.header.edit", fallback: "编辑智能文件夹")
                    : TroveL10n.t("rename.s2.sf.header.new", fallback: "新建智能文件夹"))
                    .font(.headline)
                Text(TroveL10n.t("rename.s2.sf.header.subtitle", fallback: "支持按标签、扩展名、评分、文件夹、注释、来源 URL 与相机 EXIF 参数动态筛选素材。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(TroveL10n.t("rename.s2.common.cancel", fallback: "取消")) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var basicInfoCard: some View {
        AISurfaceCard {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow {
                    Text(TroveL10n.t("rename.s2.sf.field.name", fallback: "名称"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextField(TroveL10n.t("rename.s2.sf.field.name_placeholder", fallback: "例如：5 星人像 RAW、近 30 天高感夜景…"), text: $nameDraft)
                        .textFieldStyle(.roundedBorder)
                        .disabled(!appState.isWritable)
                }

                GridRow {
                    Text(TroveL10n.t("rename.s2.sf.field.icon_color", fallback: "图标色"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        ForEach(Self.colorOptions, id: \.id) { opt in
                            let isSel = iconColorDraft.lowercased() == opt.id
                            Button {
                                iconColorDraft = opt.id
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(opt.color)
                                        .frame(width: 18, height: 18)
                                    if isSel {
                                        Circle()
                                            .strokeBorder(Color.primary, lineWidth: 1.8)
                                            .frame(width: 23, height: 23)
                                    }
                                }
                                .frame(width: 24, height: 24)
                                .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!appState.isWritable)
                        }
                        Spacer()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func conditionGroupCard(groupId: UUID, displayIndex: Int) -> some View {
        if let grp = group(for: groupId) {
            AISurfaceCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text(groups.count > 1
                            ? TroveL10n.f("rename.s2.sf.group.numbered", fallback: "条件组 #%lld", displayIndex + 1)
                            : TroveL10n.t("rename.s2.sf.group.single", fallback: "匹配条件"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        Picker(
                            TroveL10n.t("rename.s2.sf.group.logic_picker", fallback: "匹配逻辑"),
                            selection: Binding(
                                get: { group(for: groupId)?.match ?? "AND" },
                                set: { next in mutateGroup(groupId) { $0.match = next } }
                            )
                        ) {
                            Text(TroveL10n.t("rename.s2.sf.group.match_all", fallback: "满足全部条件 (AND)")).tag("AND")
                            Text(TroveL10n.t("rename.s2.sf.group.match_any", fallback: "满足任一条件 (OR)")).tag("OR")
                        }
                        .labelsHidden()
                        .frame(width: 175)
                        .disabled(!appState.isWritable)

                        Toggle(
                            TroveL10n.t("rename.s2.sf.group.negate", fallback: "取反 (排除)"),
                            isOn: Binding(
                                get: { group(for: groupId)?.negated ?? false },
                                set: { next in mutateGroup(groupId) { $0.negated = next } }
                            )
                        )
                        .toggleStyle(.checkbox)
                        .font(.caption)
                        .disabled(!appState.isWritable)

                        Spacer()

                        if groups.count > 1 {
                            Button(role: .destructive) {
                                let removedRuleIds = group(for: groupId)?.rules.map(\.id) ?? []
                                groups.removeAll { $0.id == groupId }
                                for rid in removedRuleIds {
                                    rawSetTexts.removeValue(forKey: rid)
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .disabled(!appState.isWritable)
                            .help(TroveL10n.t("rename.s2.sf.group.delete_tip", fallback: "删除此条件组"))
                        }
                    }

                    AISurfaceDivider(inset: 0)

                    VStack(spacing: 8) {
                        ForEach(grp.rules) { r in
                            conditionRuleRow(groupId: groupId, ruleId: r.id)
                        }
                    }

                    HStack {
                        Button {
                            mutateGroup(groupId) {
                                $0.rules.append(Self.defaultRuleForEditor(property: "tags"))
                            }
                        } label: {
                            Label(TroveL10n.t("rename.s2.sf.group.add_row", fallback: "添加条件行"), systemImage: "plus")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!appState.isWritable)
                        Spacer()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func conditionRuleRow(groupId: UUID, ruleId: UUID) -> some View {
        if let currentRule = rule(groupId: groupId, ruleId: ruleId) {
            let prop = SmartFolderConditionRule.canonicalProperty(currentRule.property)
            let methods = SmartFolderConditionRule.methods(for: prop)
            let isCustomProp = !SmartFolderConditionRule.supportedProperties.contains(prop)
            let ruleCount = group(for: groupId)?.rules.count ?? 0

            HStack(spacing: 8) {
                Picker(
                    TroveL10n.t("rename.s2.sf.rule.property", fallback: "属性"),
                    selection: Binding(
                        get: {
                            SmartFolderConditionRule.canonicalProperty(rule(groupId: groupId, ruleId: ruleId)?.property ?? prop)
                        },
                        set: { nextProp in
                            var replacement = Self.defaultRuleForEditor(property: nextProp)
                            replacement.id = ruleId
                            rawSetTexts.removeValue(forKey: ruleId)
                            mutateRule(groupId: groupId, ruleId: ruleId) { $0 = replacement }
                        }
                    )
                ) {
                    if isCustomProp {
                        Text(SmartFolderConditionRule.propertyLabel(prop)).tag(prop)
                        Divider()
                    }
                    ForEach(SmartFolderConditionRule.propertyGroups, id: \.title) { grp in
                        Section(grp.title) {
                            ForEach(grp.properties, id: \.self) { p in
                                Text(SmartFolderConditionRule.propertyLabel(p)).tag(p)
                            }
                        }
                    }
                }
                .labelsHidden()
                .frame(width: 142)
                .disabled(!appState.isWritable)

                Picker(
                    TroveL10n.t("rename.s2.sf.rule.operator", fallback: "运算"),
                    selection: Binding(
                        get: {
                            let curMethod = rule(groupId: groupId, ruleId: ruleId)?.method ?? currentRule.method
                            return methods.contains(curMethod) ? curMethod : (methods.first ?? "contain")
                        },
                        set: { nextMethod in
                            mutateRule(groupId: groupId, ruleId: ruleId) { r in
                                let oldMethod = r.method
                                r.method = nextMethod
                                if SmartFolderConditionRule.isDateProperty(prop) {
                                    let nowMs = Date().timeIntervalSince1970 * 1000.0
                                    let thirtyDaysAgoMs = Date().addingTimeInterval(-30.0 * 86400.0).timeIntervalSince1970 * 1000.0
                                    if nextMethod == "within" {
                                        if oldMethod != "within" || r.numberValue > 36500 || r.numberValue <= 0 {
                                            r.numberValue = 30
                                        }
                                        r.numberValueMax = 0
                                    } else if nextMethod == "between" {
                                        if oldMethod == "within" || r.numberValue < 100_000_000_000 {
                                            r.numberValue = thirtyDaysAgoMs
                                        }
                                        if r.numberValueMax < 100_000_000_000 || r.numberValueMax < r.numberValue {
                                            r.numberValueMax = max(r.numberValue, nowMs)
                                        }
                                    } else {
                                        if oldMethod == "within" || r.numberValue < 100_000_000_000 {
                                            r.numberValue = nowMs
                                        }
                                        r.numberValueMax = 0
                                    }
                                } else if SmartFolderConditionRule.isNumericProperty(prop),
                                          nextMethod == "between",
                                          r.numberValueMax < r.numberValue
                                {
                                    r.numberValueMax = r.numberValue
                                }
                            }
                        }
                    )
                ) {
                    ForEach(methods, id: \.self) { m in
                        Text(SmartFolderConditionRule.methodLabel(m)).tag(m)
                    }
                }
                .labelsHidden()
                .frame(width: 112)
                .disabled(!appState.isWritable)

                ruleValueEditor(groupId: groupId, ruleId: ruleId, prop: prop, method: currentRule.method)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    mutateGroup(groupId) { grp in
                        if grp.rules.count > 1 {
                            grp.rules.removeAll { $0.id == ruleId }
                        }
                    }
                    rawSetTexts.removeValue(forKey: ruleId)
                } label: {
                    Image(systemName: "minus.circle")
                        .font(.callout)
                        .foregroundStyle(ruleCount > 1 ? Color.secondary : Color.secondary.opacity(0.3))
                }
                .buttonStyle(.plain)
                .disabled(!appState.isWritable || ruleCount <= 1)
                .accessibilityLabel(TroveL10n.t("rename.s2.sf.rule.remove", fallback: "移除此条件"))
                .help(TroveL10n.t("rename.s2.sf.rule.remove", fallback: "移除此条件"))
            }
        }
    }

    @ViewBuilder
    private func ruleValueEditor(groupId: UUID, ruleId: UUID, prop: String, method: String) -> some View {
        if SmartFolderConditionRule.isNoValueMethod(method) {
            Text(TroveL10n.t("rename.s2.sf.val.no_value", fallback: "无需填写值"))
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else if prop == "rating" {
            Picker(
                TroveL10n.t("rename.s2.sf.val.rating", fallback: "评分"),
                selection: Binding(
                    get: {
                        let s = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? "5"
                        return ["none", "1", "2", "3", "4", "5"].contains(s) ? s : "5"
                    },
                    set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                )
            ) {
                Text(TroveL10n.t("rename.s2.sf.val.unrated", fallback: "未评分")).tag("none")
                Text("★1").tag("1")
                Text("★★2").tag("2")
                Text("★★★3").tag("3")
                Text("★★★★4").tag("4")
                Text("★★★★★5").tag("5")
            }
            .labelsHidden()
            .frame(width: 130)
            .disabled(!appState.isWritable)
        } else if prop == "domain" {
            let domainOptions: [AssetDomain] = AssetDomain.userFacingDomains + [.unknown]
            Picker(
                TroveL10n.t("rename.s2.sf.val.domain", fallback: "资产域"),
                selection: Binding(
                    get: {
                        let raw = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? ""
                        return AssetDomain(wireKey: raw)?.wireKey ?? AssetDomain.visual2d.wireKey
                    },
                    set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                )
            ) {
                ForEach(domainOptions) { dom in
                    Text(dom.displayName).tag(dom.wireKey)
                }
            }
            .labelsHidden()
            .frame(width: 165)
            .disabled(!appState.isWritable)
        } else if prop == "representation" {
            Picker(
                TroveL10n.t("rename.s2.sf.val.representation", fallback: "载体形态"),
                selection: Binding(
                    get: {
                        let raw = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? ""
                        return AssetRepresentation(wireKey: raw)?.wireKey ?? AssetRepresentation.atomic.wireKey
                    },
                    set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                )
            ) {
                ForEach(AssetRepresentation.allCases) { rep in
                    Text(rep.displayName).tag(rep.wireKey)
                }
            }
            .labelsHidden()
            .frame(width: 155)
            .disabled(!appState.isWritable)
        } else if prop == "compoundKind" {
            Picker(
                TroveL10n.t("rename.s2.sf.val.compound_kind", fallback: "复合资产类型"),
                selection: Binding(
                    get: {
                        let raw = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? ""
                        if let parsed = CompoundKind(wireKey: raw) {
                            return parsed.wireKey
                        }
                        return CompoundKind.rawJpgPair.wireKey
                    },
                    set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                )
            ) {
                ForEach(CompoundKind.allCases) { ck in
                    Text(ck == .none
                        ? TroveL10n.t("rename.s2.sf.val.compound_none", fallback: "无（非复合资产）")
                        : ck.displayName).tag(ck.wireKey)
                }
            }
            .labelsHidden()
            .frame(width: 175)
            .disabled(!appState.isWritable)
        } else if prop == "shape" {
            Picker(
                TroveL10n.t("rename.s2.sf.val.shape", fallback: "形状"),
                selection: Binding(
                    get: {
                        let s = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? "landscape"
                        return ShapeFilter(rawValue: s) != nil ? s : "landscape"
                    },
                    set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                )
            ) {
                ForEach(ShapeFilter.allCases) { sh in
                    Text(sh.label).tag(sh.rawValue)
                }
            }
            .labelsHidden()
            .frame(width: 150)
            .disabled(!appState.isWritable)
        } else if let enumOpts = SmartFolderConditionRule.enumOptions(for: prop) {
            Picker(
                SmartFolderConditionRule.propertyLabel(prop),
                selection: Binding(
                    get: {
                        let cur = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? ""
                        return enumOpts.contains(where: { $0.value == cur }) ? cur : (enumOpts.first?.value ?? "")
                    },
                    set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                )
            ) {
                ForEach(enumOpts, id: \.value) { opt in
                    Text(opt.label).tag(opt.value)
                }
            }
            .labelsHidden()
            .frame(width: 165)
            .disabled(!appState.isWritable)
        } else if prop == "traits" || prop == "pbrSlots" || prop == "linkKind" {
            let options: [(value: String, label: String)] = {
                switch prop {
                case "traits": return SmartFolderConditionRule.traitOptions
                case "pbrSlots": return SmartFolderConditionRule.pbrSlotOptions
                default: return SmartFolderConditionRule.linkKindOptions
                }
            }()
            let pickerSymbol: String = {
                switch prop {
                case "traits": return "sparkles"
                case "pbrSlots": return "cube.transparent"
                default: return "link"
                }
            }()
            let emptyLabel: String = {
                switch prop {
                case "traits":
                    return TroveL10n.t("rename.s2.sf.val.pick_traits", fallback: "选择能力特征…")
                case "pbrSlots":
                    return TroveL10n.t("rename.s2.sf.val.pick_pbr_slots", fallback: "选择 PBR 通道…")
                default:
                    return TroveL10n.t("rename.v095.sf.val.pick_link_kind", fallback: "选择血缘关联类型…")
                }
            }()
            let selected = rule(groupId: groupId, ruleId: ruleId)?.listValues ?? []
            let selectedSet = Set(selected.map { $0.lowercased() })
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Menu {
                        ForEach(options, id: \.value) { opt in
                            let isPicked = selectedSet.contains(opt.value.lowercased())
                            Button {
                                mutateRule(groupId: groupId, ruleId: ruleId) { r in
                                    if let idx = r.listValues.firstIndex(where: { $0.caseInsensitiveCompare(opt.value) == .orderedSame }) {
                                        r.listValues.remove(at: idx)
                                    } else {
                                        r.listValues.append(opt.value)
                                    }
                                    r.stringValue = r.listValues.joined(separator: ", ")
                                }
                            } label: {
                                if isPicked {
                                    Label(opt.label, systemImage: "checkmark")
                                } else {
                                    Text(opt.label)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: pickerSymbol)
                                .font(.caption)
                            Text(selected.isEmpty
                                ? emptyLabel
                                : TroveL10n.f("rename.s2.sf.val.selected_count", fallback: "已选 %lld 项", selected.count))
                                .font(.caption)
                        }
                    }
                    .controlSize(.small)
                    .fixedSize()

                    if !selected.isEmpty {
                        Button {
                            mutateRule(groupId: groupId, ruleId: ruleId) { r in
                                r.listValues = []
                                r.stringValue = ""
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(TroveL10n.t("rename.s2.sf.val.clear_selected", fallback: "清空已选"))
                        .help(TroveL10n.t("rename.s2.sf.val.clear_selected", fallback: "清空已选"))
                    }
                }

                if !selected.isEmpty {
                    FlowLayout(spacing: 4, lineSpacing: 4) {
                        ForEach(selected, id: \.self) { val in
                            let lbl = options.first(where: { $0.value.caseInsensitiveCompare(val) == .orderedSame })?.label ?? val
                            Button {
                                mutateRule(groupId: groupId, ruleId: ruleId) { r in
                                    r.listValues.removeAll { $0.caseInsensitiveCompare(val) == .orderedSame }
                                    r.stringValue = r.listValues.joined(separator: ", ")
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Text(lbl)
                                        .font(.caption2)
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8, weight: .bold))
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .disabled(!appState.isWritable)
        } else if prop == "type" {
            let curTypeVal = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? ""
            HStack(spacing: 6) {
                Menu {
                    ForEach(Self.typeOptions, id: \.value) { opt in
                        Button(opt.label) {
                            mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = opt.value }
                        }
                    }
                } label: {
                    Text(Self.typeOptions.first(where: { $0.value == curTypeVal.lowercased() })?.label
                        ?? TroveL10n.t("rename.s2.sf.val.preset", fallback: "预设"))
                        .font(.caption)
                }
                .controlSize(.small)
                .fixedSize()

                TextField(
                    TroveL10n.t("rename.s2.sf.val.type_placeholder", fallback: "扩展名或类型（如 png / video）"),
                    text: Binding(
                        get: { rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? "" },
                        set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
            }
            .disabled(!appState.isWritable)
        } else if prop == "folders" {
            let selectedIds = rule(groupId: groupId, ruleId: ruleId)?.listValues ?? []
            HStack(spacing: 6) {
                SearchableFolderPicker(
                    folders: appState.flatFolders,
                    checkedFolderIds: Set(selectedIds),
                    isDisabled: !appState.isWritable
                ) { folder in
                    mutateRule(groupId: groupId, ruleId: ruleId) { r in
                        if let idx = r.listValues.firstIndex(of: folder.id) {
                            r.listValues.remove(at: idx)
                        } else {
                            r.listValues.append(folder.id)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "folder")
                            .font(.caption)
                        if selectedIds.isEmpty {
                            Text(TroveL10n.t("rename.s2.sf.val.pick_folder", fallback: "选择文件夹…"))
                        } else {
                            let names = selectedIds.map { fid in
                                appState.flatFolders.first(where: { $0.id == fid })?.name ?? fid
                            }
                            Text(names.joined(separator: ", "))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if !selectedIds.isEmpty {
                    Button {
                        mutateRule(groupId: groupId, ruleId: ruleId) { $0.listValues = [] }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(TroveL10n.t("rename.s2.sf.val.clear_folders", fallback: "清空已选文件夹"))
                    .help(TroveL10n.t("rename.s2.sf.val.clear_folders", fallback: "清空已选文件夹"))
                }
            }
        } else if SmartFolderConditionRule.isSetProperty(prop) {
            let currentRule = rule(groupId: groupId, ruleId: ruleId)
            let rawText = rawSetTexts[ruleId] ?? {
                guard let r = currentRule else { return "" }
                return r.stringValue.isEmpty ? r.listValues.joined(separator: ", ") : r.stringValue
            }()
            VStack(alignment: .leading, spacing: 4) {
                TextField(
                    prop == "tags"
                        ? TroveL10n.t("rename.s2.sf.val.tags_placeholder", fallback: "多个标签用逗号分隔（如 人像, 夜景）")
                        : TroveL10n.t("rename.s2.sf.val.names_placeholder", fallback: "多个名称用逗号分隔"),
                    text: Binding(
                        get: {
                            if let cached = rawSetTexts[ruleId] { return cached }
                            guard let r = rule(groupId: groupId, ruleId: ruleId) else { return "" }
                            return r.stringValue.isEmpty ? r.listValues.joined(separator: ", ") : r.stringValue
                        },
                        set: { raw in
                            rawSetTexts[ruleId] = raw
                            let parsed = TroveFormat.parseTags(raw)
                            mutateRule(groupId: groupId, ruleId: ruleId) { r in
                                r.stringValue = raw
                                r.listValues = parsed
                            }
                        }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .disabled(!appState.isWritable)

                if prop == "tags" && appState.isWritable && !appState.tags.isEmpty {
                    let currentList = currentRule?.listValues ?? []
                    TagAutocompleteSuggestionBar(
                        query: rawText,
                        allTags: appState.tags,
                        excludedTags: Set(currentList),
                        maxSuggestions: 6
                    ) { picked in
                        let trimmedRaw = rawText.trimmingCharacters(in: .whitespaces)
                        let endsWithSep = trimmedRaw.hasSuffix(",") || trimmedRaw.hasSuffix("，")
                        var next: [String]
                        if endsWithSep {
                            next = TroveFormat.parseTags(rawText)
                        } else {
                            // Replace an incomplete trailing fragment if the user was mid-typing the picked tag.
                            var segments = rawText
                                .split(whereSeparator: { $0 == "," || $0 == "，" })
                                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                                .filter { !$0.isEmpty }
                            if let last = segments.last,
                               last.lowercased() != picked.lowercased(),
                               picked.lowercased().contains(last.lowercased())
                            {
                                segments.removeLast()
                            }
                            next = segments
                        }
                        if !next.contains(where: { $0.lowercased() == picked.lowercased() }) {
                            next.append(picked)
                        }
                        let joined = next.joined(separator: ", ")
                        rawSetTexts[ruleId] = joined
                        mutateRule(groupId: groupId, ruleId: ruleId) { r in
                            r.listValues = next
                            r.stringValue = joined
                        }
                    }
                }
            }
        } else if prop == "color" {
            let curHex = rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? "#007AFF"
            HStack(spacing: 6) {
                ColorPicker(
                    "",
                    selection: Binding(
                        get: {
                            SmartFolderColorCodec.swiftUIColor(fromHex: rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? "#007AFF")
                        },
                        set: { newColor in
                            if let hex = Self.hexString(from: newColor) {
                                mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = hex }
                            }
                        }
                    ),
                    supportsOpacity: false
                )
                .labelsHidden()
                .frame(width: 28)
                .accessibilityLabel(TroveL10n.t("rename.s2.sf.val.color_picker_a11y", fallback: "使用系统取色器选择筛选颜色"))

                ForEach(PaletteFilterPreset.presets.filter { !$0.isGrayscale }.prefix(6)) { p in
                    Button {
                        mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = p.hex }
                    } label: {
                        Circle()
                            .fill(p.color)
                            .frame(width: 14, height: 14)
                            .overlay(
                                Circle().strokeBorder(
                                    curHex.uppercased() == p.hex.uppercased()
                                        ? Color.primary
                                        : Color.primary.opacity(0.18),
                                    lineWidth: 1
                                )
                            )
                    }
                    .buttonStyle(.plain)
                }
                TextField(
                    "#007AFF",
                    text: Binding(
                        get: { rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? "" },
                        set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 82)
            }
            .disabled(!appState.isWritable)
        } else if prop == "shutter" {
            HStack(spacing: 6) {
                ShutterFractionField(
                    placeholder: TroveL10n.t("rename.s2.sf.val.shutter_placeholder", fallback: "如 1/250 或 0.5"),
                    seconds: Binding(
                        get: { rule(groupId: groupId, ruleId: ruleId)?.numberValue ?? 0 },
                        set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.numberValue = next } }
                    )
                )
                .frame(width: 96)
                .accessibilityLabel(TroveL10n.t("rename.s2.sf.val.shutter_a11y", fallback: "快门速度，支持分数如 1/250"))

                if method == "between" {
                    Text(TroveL10n.t("rename.s2.sf.val.range_to", fallback: "至"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ShutterFractionField(
                        placeholder: TroveL10n.t("rename.s2.sf.val.shutter_max_placeholder", fallback: "如 1/60"),
                        seconds: Binding(
                            get: { rule(groupId: groupId, ruleId: ruleId)?.numberValueMax ?? 0 },
                            set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.numberValueMax = next } }
                        )
                    )
                    .frame(width: 96)
                }
                Text(TroveL10n.t("rename.s2.sf.val.shutter_unit", fallback: "秒（支持 1/250）"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .disabled(!appState.isWritable)
        } else if SmartFolderConditionRule.isNumericProperty(prop) {
            HStack(spacing: 6) {
                TextField(
                    TroveL10n.t("rename.s2.sf.val.number_placeholder", fallback: "数值"),
                    value: Binding(
                        get: { rule(groupId: groupId, ruleId: ruleId)?.numberValue ?? 0 },
                        set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.numberValue = next } }
                    ),
                    format: .number
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 82)

                if method == "between" {
                    Text(TroveL10n.t("rename.s2.sf.val.range_to", fallback: "至"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(
                        TroveL10n.t("rename.s2.sf.val.max_placeholder", fallback: "上限"),
                        value: Binding(
                            get: { rule(groupId: groupId, ruleId: ruleId)?.numberValueMax ?? 0 },
                            set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.numberValueMax = next } }
                        ),
                        format: .number
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 82)
                }

                if prop == "fileSize" {
                    Picker(
                        TroveL10n.t("rename.s2.sf.val.unit", fallback: "单位"),
                        selection: Binding(
                            get: { rule(groupId: groupId, ruleId: ruleId)?.unit ?? "mb" },
                            set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.unit = next } }
                        )
                    ) {
                        Text("KB").tag("kb")
                        Text("MB").tag("mb")
                    }
                    .labelsHidden()
                    .frame(width: 64)
                } else if prop == "duration" {
                    Picker(
                        TroveL10n.t("rename.s2.sf.val.unit", fallback: "单位"),
                        selection: Binding(
                            get: { rule(groupId: groupId, ruleId: ruleId)?.unit ?? "s" },
                            set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.unit = next } }
                        )
                    ) {
                        Text(TroveL10n.t("rename.s2.sf.unit.sec", fallback: "秒")).tag("s")
                        Text(TroveL10n.t("rename.s2.sf.unit.min", fallback: "分")).tag("m")
                        Text(TroveL10n.t("rename.s2.sf.unit.hour", fallback: "时")).tag("h")
                    }
                    .labelsHidden()
                    .frame(width: 60)
                } else if prop == "videoBitrate" {
                    Picker(
                        TroveL10n.t("rename.s2.sf.val.unit", fallback: "单位"),
                        selection: Binding(
                            get: { rule(groupId: groupId, ruleId: ruleId)?.unit ?? "mbps" },
                            set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.unit = next } }
                        )
                    ) {
                        Text("Mbps").tag("mbps")
                        Text("Kbps").tag("kbps")
                    }
                    .labelsHidden()
                    .frame(width: 72)
                } else if prop == "focalLength" {
                    Text("mm").font(.caption).foregroundStyle(.secondary)
                } else if prop == "width" || prop == "height" {
                    Text("px").font(.caption).foregroundStyle(.secondary)
                } else if prop == "fps" {
                    Text("FPS").font(.caption).foregroundStyle(.secondary)
                } else if prop == "bpm" {
                    Text("BPM").font(.caption).foregroundStyle(.secondary)
                } else if prop == "audioLufs" {
                    Text("LUFS").font(.caption).foregroundStyle(.secondary)
                } else if prop == "lastViewedDays" {
                    Text(TroveL10n.t("rename.s2.sf.unit.days", fallback: "天")).font(.caption).foregroundStyle(.secondary)
                } else if prop == "pageCount" {
                    Text(TroveL10n.t("rename.s2.sf.unit.pages", fallback: "页")).font(.caption).foregroundStyle(.secondary)
                } else if prop == "meshTriangles" {
                    Text(TroveL10n.t("rename.s2.sf.unit.tris", fallback: "面")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(!appState.isWritable)
        } else if SmartFolderConditionRule.isDateProperty(prop) {
            if method == "within" {
                HStack(spacing: 6) {
                    TextField(
                        "30",
                        value: Binding(
                            get: { rule(groupId: groupId, ruleId: ruleId)?.numberValue ?? 30 },
                            set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.numberValue = next } }
                        ),
                        format: .number
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 74)
                    Text(TroveL10n.t("rename.s2.sf.unit.within_days", fallback: "天内"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .disabled(!appState.isWritable)
            } else if method == "between" {
                HStack(spacing: 6) {
                    DatePicker(
                        TroveL10n.t("rename.s2.sf.val.start_date", fallback: "起始日期"),
                        selection: Binding(
                            get: {
                                let ms = rule(groupId: groupId, ruleId: ruleId)?.numberValue ?? 0
                                return Self.dateFromStoredTimestamp(ms, fallback: Date().addingTimeInterval(-30.0 * 86400.0))
                            },
                            set: { dt in
                                let ms = dt.timeIntervalSince1970 * 1000.0
                                mutateRule(groupId: groupId, ruleId: ruleId) { r in
                                    r.numberValue = ms
                                    if r.numberValueMax < ms {
                                        r.numberValueMax = ms
                                    }
                                }
                            }
                        ),
                        displayedComponents: [.date]
                    )
                    .labelsHidden()
                    .controlSize(.small)

                    Text(TroveL10n.t("rename.s2.sf.val.range_to", fallback: "至"))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    DatePicker(
                        TroveL10n.t("rename.s2.sf.val.end_date", fallback: "结束日期"),
                        selection: Binding(
                            get: {
                                let r = rule(groupId: groupId, ruleId: ruleId)
                                let startDate = Self.dateFromStoredTimestamp(r?.numberValue ?? 0, fallback: Date())
                                return Self.dateFromStoredTimestamp(r?.numberValueMax ?? 0, fallback: max(startDate, Date()))
                            },
                            set: { dt in
                                let ms = dt.timeIntervalSince1970 * 1000.0
                                mutateRule(groupId: groupId, ruleId: ruleId) { r in
                                    r.numberValueMax = ms
                                    if r.numberValue > ms {
                                        r.numberValue = ms
                                    }
                                }
                            }
                        ),
                        displayedComponents: [.date]
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }
                .disabled(!appState.isWritable)
            } else {
                DatePicker(
                    "",
                    selection: Binding(
                        get: {
                            let ms = rule(groupId: groupId, ruleId: ruleId)?.numberValue ?? 0
                            return Self.dateFromStoredTimestamp(ms, fallback: Date())
                        },
                        set: { dt in
                            mutateRule(groupId: groupId, ruleId: ruleId) {
                                $0.numberValue = dt.timeIntervalSince1970 * 1000.0
                            }
                        }
                    ),
                    displayedComponents: [.date]
                )
                .labelsHidden()
                .controlSize(.small)
                .disabled(!appState.isWritable)
            }
        } else {
            TextField(
                prop == "camera"
                    ? TroveL10n.t("rename.s2.sf.val.camera_placeholder", fallback: "如 Sony A7M4 / Leica")
                    : (prop == "url"
                        ? TroveL10n.t("rename.s2.sf.val.url_placeholder", fallback: "如 behance.net")
                        : TroveL10n.t("rename.s2.sf.val.text_placeholder", fallback: "输入匹配内容…")),
                text: Binding(
                    get: { rule(groupId: groupId, ruleId: ruleId)?.stringValue ?? "" },
                    set: { next in mutateRule(groupId: groupId, ruleId: ruleId) { $0.stringValue = next } }
                )
            )
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
            .disabled(!appState.isWritable)
        }
    }

    private var footerBar: some View {
        HStack {
            if isEditing {
                Button(TroveL10n.t("rename.s2.sf.footer.delete", fallback: "删除智能文件夹"), role: .destructive) {
                    showDeleteConfirm = true
                }
                .buttonStyle(.bordered)
                .disabled(!appState.isWritable || isSaving)
            }

            if let count = liveMatchCount {
                AIStatusBadge(
                    TroveL10n.f("rename.s2.sf.footer.live_matches", fallback: "预计命中 %@ 项", TroveFormat.count(count)),
                    style: count > 0 ? .accent : .neutral
                )
            }

            Spacer()

            Button(onSaveConditions != nil ? TroveL10n.t("organize.use", fallback: "使用这些条件") : isEditing
                ? TroveL10n.t("rename.s2.sf.footer.save_changes", fallback: "保存修改")
                : TroveL10n.t("rename.s2.sf.footer.create", fallback: "创建智能文件夹")) {
                performSave()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!canSave)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private static func hexString(from color: Color) -> String? {
        guard let cg = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        let r = Int((cg.redComponent * 255.0).rounded())
        let g = Int((cg.greenComponent * 255.0).rounded())
        let b = Int((cg.blueComponent * 255.0).rounded())
        return String(format: "#%02X%02X%02X", max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b)))
    }

    private func performSave() {
        if let onSaveConditions {
            onSaveConditions(livePreviewSignature)
            dismiss()
            return
        }
        errorMessage = nil
        isSaving = true
        let name = nameDraft
        let conds = groups
        let icon = iconDraft
        let color = iconColorDraft
        Task { @MainActor in
            let ok = await appState.saveSmartFolder(
                editingId: editingId,
                name: name,
                conditions: conds,
                icon: icon,
                iconColor: color
            )
            isSaving = false
            if ok {
                dismiss()
            } else {
                errorMessage = TroveL10n.t("rename.s2.sf.error.save_failed", fallback: "保存智能文件夹失败，请检查条件格式是否完整。")
            }
        }
    }

    private func performDelete() {
        guard let editingId else { return }
        isSaving = true
        Task { @MainActor in
            let ok = await appState.deleteSmartFolder(id: editingId)
            isSaving = false
            if ok {
                dismiss()
            } else {
                errorMessage = TroveL10n.t("rename.s2.sf.error.delete_failed", fallback: "删除智能文件夹失败。")
            }
        }
    }
}

// MARK: - Shutter Fraction Input Field (Supports "1/250", "1/60", "0.5", "2")

private struct ShutterFractionField: View {
    let placeholder: String
    @Binding var seconds: Double
    @ViewState private var text: String = ""
    @ViewState private var didInit: Bool = false

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
            .onAppear {
                if !didInit {
                    didInit = true
                    text = Self.format(seconds)
                }
            }
            .troveOnChange(of: text) { _, next in
                if let parsed = Self.parse(next) {
                    seconds = parsed
                }
            }
            .onSubmit {
                if let parsed = Self.parse(text) {
                    seconds = parsed
                    text = Self.format(parsed)
                }
            }
    }

    private static func parse(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "s", with: "")
            .replacingOccurrences(of: "秒", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        if s.contains("/") {
            let parts = s.split(separator: "/").map { String($0).trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, let num = Double(parts[0]), let den = Double(parts[1]), den > 0, num > 0 {
                return num / den
            }
            return nil
        }
        if let v = Double(s), v > 0 { return v }
        return nil
    }

    private static func format(_ sec: Double) -> String {
        guard sec > 0 else { return "" }
        if sec < 0.5 {
            let denom = Int((1.0 / sec).rounded())
            if denom >= 2 { return "1/\(denom)" }
        }
        if abs(sec.rounded() - sec) < 0.01 { return "\(Int(sec.rounded()))" }
        return String(format: "%.3g", sec)
    }
}

private enum SmartFolderColorCodec {
    static func swiftUIColor(fromHex hex: String) -> Color {
        var clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("#") { clean.removeFirst() }
        guard clean.count == 6, let val = UInt64(clean, radix: 16) else { return .accentColor }
        return Color(
            red: Double((val >> 16) & 0xFF) / 255.0,
            green: Double((val >> 8) & 0xFF) / 255.0,
            blue: Double(val & 0xFF) / 255.0
        )
    }
}
