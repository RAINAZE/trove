import SwiftUI

struct PeopleRecognitionOptionsPopoverView: View {
    let appState: AppState
    @ObservedObject var faceEngine: FaceRecognitionEngine
    @ObservedObject var aiModels: AIModelManager
    @Binding var thresholdDraft: Float
    @Binding var showThresholdPopover: Bool
    @ViewState private var confirmRescan = false

    var body: some View {
        let installedFacePacks = AIModelManager.allPacks.filter {
            $0.capability == .face && aiModels.readyPackIds.contains($0.id)
        }
        let hasFaceData = !faceEngine.people.isEmpty || faceEngine.scannedItemsCount > 0 || faceEngine.totalFaces > 0

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(PeopleText.t("menu.options")).font(.headline)
                Spacer()
                Button(TroveL10n.t("common.done", fallback: "完成")) { showThresholdPopover = false }
                    .keyboardShortcut(.cancelAction)
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(TroveL10n.t("people.options.sensitivity", fallback: "聚类灵敏度"))
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Text(String(format: "%.2f", thresholdDraft))
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                }

                VStack(spacing: 4) {
                    Slider(value: $thresholdDraft, in: 0.36...0.64, step: 0.01)
                        .controlSize(.small)
                    HStack {
                        Text(TroveL10n.t("people.options.looser", fallback: "更宽松"))
                        Spacer()
                        Text(TroveL10n.t("people.options.stricter", fallback: "更严格"))
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }

                Text(TroveL10n.t("people.options.sensitivity_desc", fallback: "更宽松会将不同角度与光线归为同一人；更严格会细致区分相似面孔，且保留已命名人物。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Button(TroveL10n.t("people.options.reset_default", fallback: "恢复默认")) {
                        thresholdDraft = 0.48
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    Spacer()

                    Button(TroveL10n.t("people.options.recluster_now", fallback: "立即重聚类")) {
                        showThresholdPopover = false
                        faceEngine.recluster(threshold: thresholdDraft, appState: appState)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(faceEngine.people.isEmpty || faceEngine.isScanning)
                    .help(TroveL10n.t("people.options.recluster_help", fallback: "纯内存重新聚类，无需重新扫描图片"))
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(TroveL10n.t("people.options.min_quality", fallback: "最小人脸清晰度"))
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Text("\(Int((faceEngine.minQuality * 100).rounded()))%")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                }

                VStack(spacing: 4) {
                    Slider(value: $faceEngine.minQuality, in: 0.15...0.55, step: 0.01)
                        .controlSize(.small)
                    HStack {
                        Text(TroveL10n.t("people.options.keep_more", fallback: "保留更多"))
                        Spacer()
                        Text(TroveL10n.t("people.options.sharp_only", fallback: "仅清晰人像"))
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }

                Text(TroveL10n.t("people.options.min_quality_desc", fallback: "调整后在下次扫描或重新识别时生效。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(TroveL10n.t("people.options.model", fallback: "识别模型"))
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Button(TroveL10n.t("people.menu.manage_models", fallback: "管理模型…")) {
                        showThresholdPopover = false
                        appState.openAIStudio(tab: .models)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                }

                if installedFacePacks.count > 1 {
                    Picker(
                        TroveL10n.t("people.options.model", fallback: "识别模型"),
                        selection: Binding(
                            get: { aiModels.activeFacePackId },
                            set: { nextId in
                                guard nextId != aiModels.activeFacePackId else { return }
                                aiModels.activeFacePackId = nextId
                                if hasFaceData {
                                    let name = AIModelManager.spec(for: nextId)?.displayName ?? nextId
                                    appState.showToast(
                                        TroveL10n.f("aistudio.pack.switched_face", fallback: "已切换至「%@」，重新识别人物后生效", name)
                                    )
                                }
                            }
                        )
                    ) {
                        ForEach(installedFacePacks) { pack in
                            Text(pack.displayName).tag(pack.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                } else {
                    HStack(spacing: 6) {
                        if aiModels.isFaceReady {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 6, height: 6)
                            Text(aiModels.activeFaceSpec.displayName)
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        } else {
                            Text(TroveL10n.t("people.options.no_model", fallback: "尚未安装人物识别模型"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Button {
                    confirmRescan = true
                } label: {
                    Label(TroveL10n.t("aistudio.face.rescan_all", fallback: "重新全量识别"), systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!aiModels.isFaceReady || appState.libHandle == nil || faceEngine.isScanning)
            }
        }
        .padding(16)
        .frame(width: 336)
        .confirmationDialog(PeopleText.t(faceEngine.isModelMismatch(activePackId: aiModels.activeFacePackId)
            ? "grid.rescan_warning" : "grid.rebuild_warning"), isPresented: $confirmRescan, titleVisibility: .visible) {
            Button(PeopleText.t("action.rescan")) {
                showThresholdPopover = false
                faceEngine.scanLibrary(appState: appState, forceRescan: true)
            }
        }
    }
}

// MARK: - Ignored Faces Trash Recovery Sheet

struct IgnoredFacesTrashSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.appearsActive) private var appearsActive
    @ObservedObject var appState: AppState
    @ObservedObject var faceEngine: FaceRecognitionEngine

    @ViewState private var selectedRows: Set<Int> = []
    @ViewState private var showRestoreTargetPopover: Bool = false

    private var ignoredList: [FaceOverlayInfo] {
        faceEngine.ignoredFaces { appState.isItemHiddenInLockedVault(itemId: $0) }
    }

    private var selectionKeylineColor: Color {
        if !appearsActive {
            return Color.primary.opacity(0.38)
        }
        return colorSchemeContrast == .increased ? Color.primary : Color.primary.opacity(0.86)
    }

    private var selectionKeylineWidth: CGFloat {
        colorSchemeContrast == .increased ? 2.0 : 1.5
    }

    var body: some View {
        let list = ignoredList
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "person.crop.circle.badge.xmark")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(TroveL10n.t("people.trash.title", fallback: "已忽略人脸回收站"))
                        .font(.headline)
                    Text(TroveL10n.f("people.trash.subtitle_fmt", fallback: "共 %d 张被忽略的人脸 · 可随时恢复并自动归类或移入指定人物", list.count))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(TroveL10n.t("common.done", fallback: "完成")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                if !selectedRows.isEmpty {
                    HStack(spacing: 8) {
                        Text(TroveL10n.f("people.faces.selected_count_fmt", fallback: "已选 %d 张", selectedRows.count))
                            .font(.subheadline.weight(.medium).monospacedDigit())
                        Spacer()
                        Button(TroveL10n.t("people.trash.restore_auto", fallback: "恢复并自动归类")) {
                            faceEngine.restoreIgnoredFaces(faceRows: Array(selectedRows), targetPid: nil, appState: appState)
                            selectedRows.removeAll()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        if !faceEngine.people.isEmpty {
                            Button(TroveL10n.t("people.trash.restore_to", fallback: "恢复并移至…")) {
                                showRestoreTargetPopover = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .popover(isPresented: $showRestoreTargetPopover, arrowEdge: .bottom) {
                                SearchablePersonPickerView(
                                    faceEngine: faceEngine,
                                    title: TroveL10n.f("people.trash.restore_picker_title_fmt", fallback: "恢复 %d 张人脸到…", selectedRows.count),
                                    actionLabel: TroveL10n.t("people.trash.restore_picker_action", fallback: "恢复移入"),
                                    isItemHidden: { appState.isItemHiddenInLockedVault(itemId: $0) },
                                    onSelect: { target in
                                        faceEngine.restoreIgnoredFaces(
                                            faceRows: Array(selectedRows),
                                            targetPid: target.id,
                                            appState: appState
                                        )
                                        selectedRows.removeAll()
                                        showRestoreTargetPopover = false
                                    }
                                )
                            }
                        }

                        Button(TroveL10n.t("people.batch.clear_selection", fallback: "取消选择")) {
                            selectedRows.removeAll()
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .troveRecessedWell(cornerRadius: 10)
                }

                if list.isEmpty {
                    TroveEmptyStateView {
                        Label(TroveL10n.t("people.trash.empty_title", fallback: "已忽略人脸回收站为空"), systemImage: "checkmark.circle")
                    } description: {
                        Text(TroveL10n.t("people.trash.empty_desc", fallback: "你在人物管理中标记为「忽略误检」的人脸会暂存在此，随时可以恢复。"))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 96, maximum: 112), spacing: 12)],
                            spacing: 12
                        ) {
                            ForEach(list) { face in
                                let selected = selectedRows.contains(face.row)
                                let qualityPct = Int((face.quality * 100).rounded())
                                Button {
                                    if selected { selectedRows.remove(face.row) } else { selectedRows.insert(face.row) }
                                } label: {
                                    ZStack(alignment: .bottomTrailing) {
                                        PersonAvatarView(path: face.cropPath, size: 96, cornerRadius: 12)
                                        Group {
                                            if selected {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.system(size: 17, weight: .semibold))
                                                    .symbolRenderingMode(.palette)
                                                    .foregroundStyle(.primary, Color.accentColor)
                                            } else {
                                                Image(systemName: "circle")
                                                    .font(.system(size: 17, weight: .semibold))
                                                    .foregroundStyle(.primary.opacity(0.92))
                                                    .background(
                                                        Circle()
                                                            .fill(TroveGlassTokens.darkStageHoverFill)
                                                            .padding(2)
                                                    )
                                            }
                                        }
                                        .environment(\.colorScheme, .dark)
                                        .shadow(color: TroveGlassTokens.panelShadow, radius: 2, y: 1)
                                        .padding(6)
                                    }
                                    .frame(width: 96, height: 96)
                                    .overlay {
                                        if selected {
                                            let lw = selectionKeylineWidth
                                            let gap: CGFloat = 2.0
                                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                .strokeBorder(selectionKeylineColor, lineWidth: lw)
                                                .padding(-(gap + lw))
                                                .allowsHitTesting(false)
                                        }
                                    }
                                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .help(TroveL10n.f("people.trash.tile_help_fmt", fallback: "清晰度 %d%% · 点按选择，双击查看原图", qualityPct))
                                .accessibilityLabel(TroveL10n.f("people.trash.tile_a11y_fmt", fallback: "已忽略人脸，清晰度 %d%%", qualityPct))
                                .simultaneousGesture(
                                    TapGesture(count: 2).onEnded {
                                        dismiss()
                                        appState.openItemInLightboxFromPeople(itemId: face.itemId)
                                    }
                                )
                                .contextMenu {
                                    Button(TroveL10n.t("people.trash.restore_auto", fallback: "恢复并自动归类")) {
                                        faceEngine.restoreIgnoredFaces(faceRows: [face.row], targetPid: nil, appState: appState)
                                    }
                                    Button(TroveL10n.t("people.faces.view_in_lightbox", fallback: "在灯箱中查看原图")) {
                                        dismiss()
                                        appState.openItemInLightboxFromPeople(itemId: face.itemId)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 6)
                    }
                    .troveSoftTopScrollEdge()
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .troveOnChange(of: list.map(\.row)) { _, validRows in
            selectedRows.formIntersection(Set(validRows))
        }
        .frame(minWidth: 560, idealWidth: 640, minHeight: 420, idealHeight: 480)
    }
}
