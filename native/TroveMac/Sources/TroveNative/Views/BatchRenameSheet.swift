import AppKit
import SwiftUI

private struct BatchRenameSavedPreset: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let modeRaw: String
    let prefix: String
    let suffix: String
    let findText: String
    let replaceText: String
    let useRegex: Bool
    let caseSensitive: Bool
    let enableNumbering: Bool
    let startNumber: Int
    let digits: Int
    let template: String
    let caseTransformRaw: String
    let renameDiskFile: Bool

    init(
        id: String,
        name: String,
        modeRaw: String,
        prefix: String,
        suffix: String,
        findText: String,
        replaceText: String,
        useRegex: Bool,
        caseSensitive: Bool = false,
        enableNumbering: Bool,
        startNumber: Int,
        digits: Int,
        template: String,
        caseTransformRaw: String,
        renameDiskFile: Bool = false
    ) {
        self.id = id
        self.name = name
        self.modeRaw = modeRaw
        self.prefix = prefix
        self.suffix = suffix
        self.findText = findText
        self.replaceText = replaceText
        self.useRegex = useRegex
        self.caseSensitive = caseSensitive
        self.enableNumbering = enableNumbering
        self.startNumber = startNumber
        self.digits = digits
        self.template = template
        self.caseTransformRaw = caseTransformRaw
        self.renameDiskFile = renameDiskFile
    }

    enum CodingKeys: String, CodingKey {
        case id, name, modeRaw, prefix, suffix, findText, replaceText, useRegex
        case caseSensitive, enableNumbering, startNumber, digits, template, caseTransformRaw, renameDiskFile
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        modeRaw = try c.decode(String.self, forKey: .modeRaw)
        prefix = try c.decode(String.self, forKey: .prefix)
        suffix = try c.decode(String.self, forKey: .suffix)
        findText = try c.decode(String.self, forKey: .findText)
        replaceText = try c.decode(String.self, forKey: .replaceText)
        useRegex = try c.decode(Bool.self, forKey: .useRegex)
        caseSensitive = (try? c.decodeIfPresent(Bool.self, forKey: .caseSensitive)) ?? false
        enableNumbering = try c.decode(Bool.self, forKey: .enableNumbering)
        startNumber = try c.decode(Int.self, forKey: .startNumber)
        digits = try c.decode(Int.self, forKey: .digits)
        template = try c.decode(String.self, forKey: .template)
        caseTransformRaw = try c.decode(String.self, forKey: .caseTransformRaw)
        renameDiskFile = (try? c.decodeIfPresent(Bool.self, forKey: .renameDiskFile)) ?? false
    }
}

struct BatchRenameSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var libraryOps: LibraryOperationsController
    @ObservedObject private var selection: SelectionState
    @Environment(\.dismiss) private var dismiss

    init(appState: AppState) {
        self.appState = appState
        self._libraryOps = ObservedObject(wrappedValue: appState.libraryOps)
        self._selection = ObservedObject(wrappedValue: appState.selectionState)
    }

    @ViewState private var mode: BatchRenameMode = .affixAndReplace
    @ViewState private var prefix: String = ""
    @ViewState private var suffix: String = ""
    @ViewState private var findText: String = ""
    @ViewState private var replaceText: String = ""
    @ViewState private var useRegex: Bool = false
    @ViewState private var caseSensitive: Bool = false
    @ViewState private var enableNumbering: Bool = false
    @ViewState private var startNumber: Int = 1
    @ViewState private var digits: Int = 3
    @ViewState private var template: String = "{name}_{n}"
    @ViewState private var caseTransform: BatchRenameCaseTransform = .none
    @ViewState private var renameDiskFile: Bool = false

    @ViewState private var savedPresets: [BatchRenameSavedPreset] = BatchRenameSheet.loadSavedPresets()
    @ViewState private var showSavePresetSheet: Bool = false
    @ViewState private var presetNameDraft: String = ""

    private enum PreviewFilter: String, CaseIterable, Identifiable {
        case all
        case changed
        case conflicts

        var id: String { rawValue }

        var label: String {
            switch self {
            case .all: return TroveL10n.t("rename.s2.filter.all", fallback: "全部")
            case .changed: return TroveL10n.t("rename.s2.filter.changed", fallback: "仅变更")
            case .conflicts: return TroveL10n.t("rename.s2.filter.conflicts", fallback: "冲突")
            }
        }
    }

    @ViewState private var previewRows: [BatchRenamePreviewRow] = []
    @ViewState private var previewFilter: PreviewFilter = .all
    @ViewState private var isPreviewing: Bool = false
    @ViewState private var errorMessage: String? = nil

    private var regexValidationError: String? {
        guard mode == .affixAndReplace && useRegex && !findText.isEmpty else { return nil }
        let opts: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
        do {
            _ = try NSRegularExpression(pattern: findText, options: opts)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var filteredPreviewRows: [BatchRenamePreviewRow] {
        switch previewFilter {
        case .all: return previewRows
        case .changed: return previewRows.filter { $0.changed }
        case .conflicts: return previewRows.filter { !$0.isValid || $0.conflict != nil }
        }
    }

    private func resetRenameRules() {
        prefix = ""
        suffix = ""
        findText = ""
        replaceText = ""
        useRegex = false
        caseSensitive = false
        enableNumbering = false
        startNumber = 1
        digits = 3
        template = "{name}_{n}"
        caseTransform = .none
        previewFilter = .all
    }

    private var isExecuting: Bool { libraryOps.isRunningBatchRename }

    private static let presetsKey = "trove.batchRename.presets"

    private static func loadSavedPresets() -> [BatchRenameSavedPreset] {
        guard let data = UserDefaults.standard.data(forKey: presetsKey),
              let list = try? JSONDecoder().decode([BatchRenameSavedPreset].self, from: data)
        else { return [] }
        return list
    }

    private func persistPresets(_ list: [BatchRenameSavedPreset]) {
        savedPresets = list
        if appState.shouldPersistUserPreferences,
           let data = try? JSONEncoder().encode(list)
        {
            UserDefaults.standard.set(data, forKey: Self.presetsKey)
        }
    }

    private func commitInlineSavePreset() {
        let clean = presetNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let p = BatchRenameSavedPreset(
            id: "br_\(UUID().uuidString.prefix(8))",
            name: clean,
            modeRaw: mode.rawValue,
            prefix: prefix,
            suffix: suffix,
            findText: findText,
            replaceText: replaceText,
            useRegex: useRegex,
            caseSensitive: caseSensitive,
            enableNumbering: enableNumbering,
            startNumber: startNumber,
            digits: digits,
            template: template,
            caseTransformRaw: caseTransform.rawValue,
            renameDiskFile: renameDiskFile
        )
        persistPresets(savedPresets + [p])
        presetNameDraft = ""
        showSavePresetSheet = false
    }

    private var targetCount: Int { selection.selectedItemIndices.count }

    private var currentRequest: BatchRenameRequest {
        let isTemplateMode = (mode == .sequenceTemplate)
        return BatchRenameRequest(
            mode: mode,
            prefix: isTemplateMode ? "" : prefix,
            suffix: isTemplateMode ? "" : suffix,
            findText: isTemplateMode ? "" : findText,
            replaceText: isTemplateMode ? "" : replaceText,
            useRegex: isTemplateMode ? false : useRegex,
            caseSensitive: isTemplateMode ? false : caseSensitive,
            enableNumbering: isTemplateMode ? true : enableNumbering,
            startNumber: startNumber,
            digits: digits,
            template: template,
            renameDiskFile: appState.isInPlaceLibrary ? renameDiskFile : false,
            caseTransform: caseTransform
        )
    }

    private static let previewRowCap: Int = 200

    private struct TargetKey: Equatable {
        let query: ObjectIdentifier?
        let selectionVersion: UInt64
    }

    private struct PreviewKey: Equatable {
        let targets: TargetKey
        let request: BatchRenameRequest
    }

    @ViewState private var previewTargets: (key: TargetKey, ids: [String])?

    private var changedCount: Int {
        previewRows.filter { $0.changed && $0.isValid }.count
    }

    private var conflictCount: Int {
        previewRows.filter { !$0.isValid }.count
    }

    var body: some View {
        let key = TargetKey(query: appState.queryHandle.map(ObjectIdentifier.init), selectionVersion: selection.selectionVersion)
        let request = currentRequest
        VStack(spacing: 0) {
            headerBar
            Divider()

            if targetCount == 0 {
                TroveEmptyStateView(
                    TroveL10n.t("rename.s2.empty.title", fallback: "未选中需要重命名的素材"),
                    systemImage: "character.cursor.ibeam",
                    description: Text(TroveL10n.t("rename.s2.empty.desc", fallback: "请先在画布中选中一个或多个素材后再使用批量重命名。"))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    if !appState.isWritable {
                        AIWarningBanner(appState.readOnlyReasonMessage)
                            .padding(.horizontal, 20)
                            .padding(.top, 10)
                    }

                    if let err = errorMessage {
                        AIWarningBanner(err)
                            .padding(.horizontal, 20)
                            .padding(.top, 10)
                    }

                    HSplitView {
                        controlsPane
                            .frame(minWidth: 310, idealWidth: 340, maxWidth: 380)
                        previewPane
                            .frame(minWidth: 380)
                    }
                }
            }

            Divider()
            footerBar
        }
        .frame(width: 840, height: 610)
        .task(id: PreviewKey(targets: key, request: request)) {
            guard targetCount > 0 else {
                previewRows = []
                isPreviewing = false
                return
            }
            isPreviewing = true
            try? await Task.sleep(nanoseconds: 90_000_000)
            guard !Task.isCancelled else { return }
            let ids: [String]
            if let snapshot = previewTargets, snapshot.key == key {
                ids = snapshot.ids
            } else {
                ids = appState.selectedItemIds(limit: Self.previewRowCap)
                previewTargets = (key, ids)
            }
            let rows = await appState.previewBatchRename(ids: ids, request: request)
            guard !Task.isCancelled else { return }
            previewRows = rows
            isPreviewing = false
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "pencil.and.list.clipboard")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .symbolRenderingMode(.hierarchical)

            VStack(alignment: .leading, spacing: 2) {
                Text(TroveL10n.t("rename.s2.header.title", fallback: "批量重命名"))
                    .font(.headline)
                Text(TroveL10n.f(
                    "rename.s2.header.subtitle",
                    fallback: "已选中 %@ 项素材 · 支持前后缀、正则替换与序号模板，应用后支持 ⌘Z 撤销",
                    TroveFormat.count(targetCount)
                ))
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

    private var controlsPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Picker(TroveL10n.t("rename.s2.mode.picker", fallback: "命名模式"), selection: $mode) {
                    ForEach(BatchRenameMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)

                if mode == .affixAndReplace {
                    AISurfaceCard {
                        VStack(alignment: .leading, spacing: 8) {
                            AISectionHeader(TroveL10n.t("rename.s2.affix.header", fallback: "前缀与后缀"))
                            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 8) {
                                GridRow {
                                    Text(TroveL10n.t("rename.s2.affix.prefix", fallback: "前缀"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    TextField(TroveL10n.t("rename.s2.affix.prefix_placeholder", fallback: "例如：2026_"), text: $prefix)
                                        .textFieldStyle(.roundedBorder)
                                        .controlSize(.small)
                                }
                                GridRow {
                                    Text(TroveL10n.t("rename.s2.affix.suffix", fallback: "后缀"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    TextField(TroveL10n.t("rename.s2.affix.suffix_placeholder", fallback: "例如：_final"), text: $suffix)
                                        .textFieldStyle(.roundedBorder)
                                        .controlSize(.small)
                                }
                            }
                        }
                    }

                    AISurfaceCard {
                        VStack(alignment: .leading, spacing: 8) {
                            AISectionHeader(TroveL10n.t("rename.s2.replace.header", fallback: "查找与替换"))
                            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 8) {
                                GridRow {
                                    Text(TroveL10n.t("rename.s2.replace.find", fallback: "查找"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    TextField(
                                        useRegex
                                            ? TroveL10n.t("rename.s2.replace.find_regex_placeholder", fallback: "正则表达式（如 ^IMG_(\\d+)）")
                                            : TroveL10n.t("rename.s2.replace.find_placeholder", fallback: "要替换的文本"),
                                        text: $findText
                                    )
                                        .textFieldStyle(.roundedBorder)
                                        .controlSize(.small)
                                }
                                GridRow {
                                    Text(TroveL10n.t("rename.s2.replace.replace", fallback: "替换"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    TextField(
                                        useRegex
                                            ? TroveL10n.t("rename.s2.replace.replace_regex_placeholder", fallback: "替换模板（支持 $1）")
                                            : TroveL10n.t("rename.s2.replace.replace_placeholder", fallback: "替换为（留空即删除）"),
                                        text: $replaceText
                                    )
                                        .textFieldStyle(.roundedBorder)
                                        .controlSize(.small)
                                }
                            }
                            HStack(spacing: 12) {
                                Toggle(TroveL10n.t("rename.s2.replace.regex", fallback: "正则表达式"), isOn: $useRegex)
                                    .toggleStyle(.checkbox)
                                    .font(.caption)
                                Toggle(TroveL10n.t("rename.s2.replace.case_sensitive", fallback: "区分大小写"), isOn: $caseSensitive)
                                    .toggleStyle(.checkbox)
                                    .font(.caption)
                                Spacer()
                                if !prefix.isEmpty || !suffix.isEmpty || !findText.isEmpty || !replaceText.isEmpty || enableNumbering || caseTransform != .none {
                                    Button(TroveL10n.t("rename.s2.rules.reset", fallback: "重置规则")) {
                                        resetRenameRules()
                                    }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                            }

                            if let regexErr = regexValidationError {
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                    Text(TroveL10n.f("rename.s2.replace.regex_invalid", fallback: "正则表达式语法错误：%@", regexErr))
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                        }
                    }
                }

                AISurfaceCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(mode == .sequenceTemplate
                                ? TroveL10n.t("rename.s2.seq.template_header", fallback: "序号模板编号")
                                : TroveL10n.t("rename.s2.seq.header", fallback: "序号编号"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if mode == .affixAndReplace {
                                Toggle(TroveL10n.t("rename.s2.seq.enable", fallback: "启用编号"), isOn: $enableNumbering)
                                    .toggleStyle(.switch)
                                    .controlSize(.mini)
                                    .labelsHidden()
                            } else {
                                AIStatusBadge(TroveL10n.t("rename.s2.seq.template_only_badge", fallback: "纯模板模式"), style: .accent)
                            }
                        }

                        if mode == .sequenceTemplate {
                            Text(TroveL10n.t("rename.s2.seq.template_desc", fallback: "直接按下方模板生成新名称（{name} 为原文件名，{n} 为递增序号）；如需保留前后缀或正则替换，请切回「前后缀与查找替换」。"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        if mode == .sequenceTemplate || enableNumbering {
                            HStack(spacing: 12) {
                                HStack(spacing: 6) {
                                    Text(TroveL10n.t("rename.s2.seq.start_number", fallback: "起始号"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    TextField("1", value: $startNumber, format: .number)
                                        .textFieldStyle(.roundedBorder)
                                        .controlSize(.small)
                                        .frame(width: 58)
                                }
                                Stepper(TroveL10n.f("rename.s2.seq.digits", fallback: "位数：%lld", digits), value: $digits, in: 1...6)
                                    .font(.caption)
                            }

                            VStack(alignment: .leading, spacing: 5) {
                                Text(TroveL10n.t("rename.s2.seq.template_hint", fallback: "命名模板（支持 {name} {n} {date} {camera} {w}x{h} {folder} {ext}）"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                TextField("{name}_{n}", text: $template)
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)
                                FlowLayout(spacing: 5, lineSpacing: 5) {
                                    templatePresetChip("{name}_{n}")
                                    templatePresetChip("{date}_{name}_{n}")
                                    templatePresetChip("{camera}_{date}_{n}")
                                    templatePresetChip("{folder}_{w}x{h}_{n}")
                                }
                                FlowLayout(spacing: 6, lineSpacing: 5) {
                                    Text(TroveL10n.t("rename.s2.seq.insert_token", fallback: "插入令牌:"))
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                    ForEach(["{name}", "{n}", "{date}", "{camera}", "{w}x{h}", "{folder}", "{ext}"], id: \.self) { tok in
                                        Button(tok) {
                                            template = template.isEmpty ? tok : "\(template)_\(tok)"
                                        }
                                        .buttonStyle(.borderless)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                        }
                    }
                }

                AISurfaceCard {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            AISectionHeader(TroveL10n.t("rename.s2.case.header", fallback: "大小写转换与预设"))
                            Spacer()
                            Button(TroveL10n.t("rename.s2.case.save_preset", fallback: "存为预设…")) {
                                presetNameDraft = ""
                                showSavePresetSheet = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .disabled(showSavePresetSheet)
                        }

                        if showSavePresetSheet {
                            VStack(alignment: .leading, spacing: 8) {
                                TextField(
                                    TroveL10n.t("rename.s2.save_preset.placeholder", fallback: "预设名称（如：日期_机型_序号）"),
                                    text: $presetNameDraft
                                )
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .onSubmit { commitInlineSavePreset() }
                                .onExitCommand {
                                    showSavePresetSheet = false
                                    presetNameDraft = ""
                                }

                                HStack(spacing: 8) {
                                    Button(TroveL10n.t("rename.s2.common.cancel", fallback: "取消")) {
                                        showSavePresetSheet = false
                                        presetNameDraft = ""
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    Spacer()
                                    Button(TroveL10n.t("rename.s2.common.save", fallback: "保存")) {
                                        commitInlineSavePreset()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(presetNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }
                            }
                        }

                        let transform = Picker(TroveL10n.t("rename.s2.case.picker", fallback: "大小写"), selection: $caseTransform) {
                            ForEach(BatchRenameCaseTransform.allCases) { opt in
                                Text(opt.label).tag(opt)
                            }
                        }
                        .labelsHidden()
                        .accessibilityLabel(TroveL10n.t("rename.s2.case.a11y", fallback: "批量重命名大小写转换"))
                        ViewThatFits(in: .horizontal) {
                            transform.pickerStyle(.segmented).fixedSize()
                            transform.pickerStyle(.menu)
                        }
                        .controlSize(.small)

                        if !savedPresets.isEmpty {
                            FlowLayout(spacing: 4, lineSpacing: 4) {
                                ForEach(savedPresets) { preset in
                                    HStack(spacing: 4) {
                                        Button(preset.name) {
                                            mode = BatchRenameMode(rawValue: preset.modeRaw) ?? .affixAndReplace
                                            prefix = preset.prefix
                                            suffix = preset.suffix
                                            findText = preset.findText
                                            replaceText = preset.replaceText
                                            useRegex = preset.useRegex
                                            caseSensitive = preset.caseSensitive
                                            enableNumbering = preset.enableNumbering
                                            startNumber = preset.startNumber
                                            digits = preset.digits
                                            template = preset.template
                                            caseTransform = BatchRenameCaseTransform(rawValue: preset.caseTransformRaw) ?? .none
                                            renameDiskFile = preset.renameDiskFile
                                        }
                                        .buttonStyle(.plain)
                                        .font(.caption2)
                                        Button(role: .destructive) {
                                            persistPresets(savedPresets.filter { $0.id != preset.id })
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 8))
                                                .foregroundStyle(.secondary)
                                                .frame(minWidth: 24, minHeight: 24)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(TroveL10n.f("rename.s2.preset.delete_a11y", fallback: "删除预设 %@", preset.name))
                                        .help(TroveL10n.f("rename.s2.preset.delete_a11y", fallback: "删除预设 %@", preset.name))
                                    }
                                    .padding(.leading, 8)
                                    .padding(.trailing, 2)
                                    .frame(minHeight: 24)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                }
                            }
                        }
                    }
                }

                if appState.isInPlaceLibrary {
                    AISurfaceCard {
                        VStack(alignment: .leading, spacing: 6) {
                            Toggle(TroveL10n.t("rename.s2.inplace.rename_disk", fallback: "同时重命名磁盘原文件"), isOn: $renameDiskFile)
                                .toggleStyle(.checkbox)
                                .font(.callout)
                            Text(TroveL10n.t("rename.s2.inplace.rename_disk_desc", fallback: "原位模式默认仅修改 Trove 显示标题（不动磁盘文件名）；勾选后将原子重命名物理文件并校验冲突。"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    private func templatePresetChip(_ tpl: String) -> some View {
        Button(tpl) {
            template = tpl
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
    }

    private var previewPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(TroveL10n.t("rename.s2.preview.header", fallback: "实时命名对照表"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if isPreviewing {
                    ProgressView()
                        .controlSize(.mini)
                }
                Picker("", selection: $previewFilter) {
                    ForEach(PreviewFilter.allCases) { f in
                        Text(f.label).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.mini)
                .frame(maxWidth: 165)

                Spacer()
                AIStatusBadge(
                    TroveL10n.f("rename.s2.preview.will_change", fallback: "将更改 %lld 项", changedCount),
                    style: changedCount > 0 ? .active : .neutral
                )
                if conflictCount > 0 {
                    AIStatusBadge(
                        TroveL10n.f("rename.s2.preview.conflicts", fallback: "冲突 %lld 项", conflictCount),
                        style: .warning
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.primary.opacity(0.025))

            Divider()

            if targetCount > Self.previewRowCap {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(TroveL10n.f(
                        "rename.s2.preview.cap_notice",
                        fallback: "已选中 %@ 项，实时对照表仅预览前 %lld 项；执行时将完整应用于全部选中项。",
                        TroveFormat.count(targetCount),
                        Self.previewRowCap
                    ))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.06))
                Divider()
            }

            ScrollView {
                let rows = filteredPreviewRows
                if rows.isEmpty {
                    Text(TroveL10n.t("rename.s2.preview.empty_filter", fallback: "当前筛选条件下暂无条目"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                } else {
                    LazyVStack(spacing: 5) {
                        ForEach(rows) { row in
                            HStack(spacing: 8) {
                                Text(row.oldName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                Image(systemName: "arrow.right")
                                    .font(.caption2)
                                    .foregroundStyle(row.changed ? Color.accentColor : Color.secondary.opacity(0.4))

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 4) {
                                        if row.newName.isEmpty {
                                            Text(TroveL10n.t("rename.s2.preview.empty_name", fallback: "（空）"))
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(Color.red)
                                        } else if !row.isValid {
                                            Text(row.newName)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(Color.red)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        } else if row.changed {
                                            Text(Self.highlightedRenameDiff(old: row.oldName, new: row.newName))
                                                .font(.caption)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        } else {
                                            Text(row.newName)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                        if !row.ext.isEmpty {
                                            Text(".\(row.ext)")
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    if let conflict = row.conflict {
                                        Text(conflict)
                                            .font(.caption2)
                                            .foregroundStyle(.red)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                !row.isValid
                                    ? Color.red.opacity(0.08)
                                    : (row.changed ? Color.accentColor.opacity(0.06) : Color.primary.opacity(0.02)),
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private static func highlightedRenameDiff(old: String, new: String) -> AttributedString {
        let oldChars = Array(old)
        let newChars = Array(new)
        var prefixLen = 0
        while prefixLen < oldChars.count && prefixLen < newChars.count && oldChars[prefixLen] == newChars[prefixLen] {
            prefixLen += 1
        }
        var suffixLen = 0
        while suffixLen < (oldChars.count - prefixLen)
            && suffixLen < (newChars.count - prefixLen)
            && oldChars[oldChars.count - 1 - suffixLen] == newChars[newChars.count - 1 - suffixLen]
        {
            suffixLen += 1
        }
        let head = String(newChars.prefix(prefixLen))
        let midEnd = max(prefixLen, newChars.count - suffixLen)
        let changedPart = String(newChars[prefixLen..<midEnd])
        let tail = String(newChars.suffix(suffixLen))

        var result = AttributedString(head)
        result.foregroundColor = .secondary
        if !changedPart.isEmpty {
            var midAttr = AttributedString(changedPart)
            midAttr.foregroundColor = .accentColor
            midAttr.inlinePresentationIntent = .stronglyEmphasized
            result.append(midAttr)
        }
        if !tail.isEmpty {
            var tailAttr = AttributedString(tail)
            tailAttr.foregroundColor = .secondary
            result.append(tailAttr)
        }
        return result
    }

    private var footerBar: some View {
        HStack {
            if conflictCount > 0 {
                Label(
                    TroveL10n.f("rename.s2.footer.conflict_warning", fallback: "存在 %lld 项命名冲突或非法名称，请先调整规则", conflictCount),
                    systemImage: "exclamationmark.triangle.fill"
                )
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                Text(TroveL10n.f("rename.s2.footer.summary", fallback: "共 %lld 项，其中 %lld 项将被重命名", previewRows.count, changedCount))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(TroveL10n.f("rename.s2.footer.apply", fallback: "应用重命名 (%lld)", changedCount)) {
                applyRename()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!appState.isWritable || isExecuting || isPreviewing || changedCount == 0 || conflictCount > 0)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func applyRename() {
        let ids = appState.selectedItemIds()
        guard !ids.isEmpty, !isExecuting else { return }
        errorMessage = nil
        let req = currentRequest
        libraryOps.runBatchRename(ids: ids, request: req, appState: appState) { ok in
            if ok {
                dismiss()
            } else {
                errorMessage = TroveL10n.t("rename.s2.error.incomplete", fallback: "批量重命名未完成，请检查校验提示或资源库写入权限。")
            }
        }
    }
}
