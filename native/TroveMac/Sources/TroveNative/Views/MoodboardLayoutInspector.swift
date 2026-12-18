import SwiftUI

struct MoodboardLayoutInspector: View {
    let board: MoodboardDoc
    let selected: [MoodboardNode]
    let writable: Bool
    let edit: (MoodboardLayout.Field, Double) -> Bool
    let action: (MoodboardCanvasView.NodeAction) -> Void
    let align: (MoodboardLayout.Alignment) -> Void
    let makeList: (String) -> Void
    @ViewState private var listName = ""
    @ViewState private var invalid = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(TroveL10n.t("delivery.board.layout", fallback: "精确布局")).font(.headline)
            Group {
                if selected.count == 1, let node = selected.first {
                    HStack(spacing: 8) {
                        ForEach(MoodboardLayout.Field.allCases, id: \.rawValue) { field in
                            MoodboardNumericField(field: field, node: node) { value in
                                invalid = !edit(field, value)
                                return !invalid
                            }
                        }
                    }
                    if invalid { Text(TroveL10n.t("delivery.board.numeric", fallback: "请输入有效数字，最小尺寸为 80 × 60。")).font(.caption).foregroundStyle(.orange) }
                } else {
                    Text(TroveL10n.t("delivery.board.hint", fallback: "选中单张卡片即可编辑坐标与尺寸。")).foregroundStyle(.secondary)
                    alignmentButtons
                }
                Divider()
                HStack {
                    Toggle(TroveL10n.t("delivery.board.ratio", fallback: "锁定比例"), isOn: Binding(get: { selected.allSatisfy(\.aspectLocked) },
                                                       set: { _ in action(.toggleAspectLock) }))
                        .disabled(selected.allSatisfy(\.locked))
                    Toggle(TroveL10n.t("delivery.board.position", fallback: "锁定位置"), isOn: Binding(get: { selected.allSatisfy(\.positionLocked) },
                                                          set: { _ in action(.togglePositionLock) }))
                        .disabled(selected.allSatisfy(\.locked))
                    Toggle(TroveL10n.t("delivery.board.lock", fallback: "完全锁定"), isOn: Binding(get: { selected.allSatisfy(\.locked) },
                                                      set: { _ in action(.toggleLock) }))
                }
                Text(TroveL10n.t("delivery.board.lockHelp", fallback: "锁定位置后可调整尺寸。完全锁定后须先解锁才能编辑或移除。")).font(.caption).foregroundStyle(.secondary)
                Text(TroveL10n.t("delivery.board.instructions", fallback: "方向键微调 1 点，按住 ⇧ 移动 10 点。")).font(.caption).foregroundStyle(.secondary)
            }.disabled(!writable)

            if selected.contains(where: { !$0.itemId.isEmpty }) {
                Divider()
                Text(TroveL10n.t("delivery.board.selection", fallback: "选区转为清单")).font(.subheadline.bold())
                HStack {
                    TextField(TroveL10n.t("delivery.board.name", fallback: "清单名称"), text: $listName).textFieldStyle(.roundedBorder)
                    Button(TroveL10n.t("delivery.board.newList", fallback: "创建清单")) { makeList(listName.trimmingCharacters(in: .whitespacesAndNewlines)) }
                        .disabled(listName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(16).frame(width: 420)
        .onAppear { listName = board.name }
    }

    private var alignmentButtons: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(TroveL10n.t("delivery.board.align", fallback: "对齐与分布")).font(.subheadline.bold())
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                ForEach(MoodboardLayout.Alignment.allCases, id: \.self) { op in
                    Button { align(op) } label: {
                        Label(op.label, systemImage: op.icon)
                            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .disabled(selected.filter { op.accepts($0) }.count < op.minimum)
                }
            }
            Text(TroveL10n.t("delivery.board.sizeHint", fallback: "以最宽或最高的卡片为准，按各卡片的比例锁定设置调整。")).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct MoodboardNumericField: View {
    let field: MoodboardLayout.Field
    let node: MoodboardNode
    let commit: (Double) -> Bool
    @ViewState private var draft = ""
    @FocusState private var focused: Bool

    private var display: String {
        field.value(node).formatted(.number.grouping(.never).precision(.fractionLength(0...3)))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(field.rawValue).font(.caption.bold()).foregroundStyle(.secondary)
            TextField(field.label, text: $draft)
                .font(.body.monospacedDigit())
                .accessibilityLabel(field.label)
                .focused($focused)
                .onSubmit { apply() }
                .troveOnChange(of: focused) { _, now in if !now { apply() } }
                .troveOnChange(of: display) { _, value in draft = value }
                .onAppear { draft = display }
        }
        .help(field.label)
        .disabled(!field.editable(node))
    }

    private func apply() {
        guard draft != display else { return }
        let separator = Locale.current.decimalSeparator ?? "."
        let raw = draft.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: separator, with: ".")
        if !commit(Double(raw) ?? .nan) { draft = display }
    }
}
