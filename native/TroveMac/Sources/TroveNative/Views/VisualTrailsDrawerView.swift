import AppKit
import SwiftUI

// MARK: - SP-1 Branchable Memex Visual Trails Drawer View

struct VisualTrailsDrawerView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var selectionState: SelectionState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var trailsStore: VisualTrailsStore
    @ObservedObject private var privacyVault = PrivacyVaultController.shared
    var onClose: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewState private var showNewTrailForm: Bool = false
    @ViewState private var newTrailNameDraft: String = ""
    @ViewState private var stepNoteDraft: String = ""
    @ViewState private var stepFilterText: String = ""
    @ViewState private var editingStepId: String? = nil
    @ViewState private var editingNoteDraft: String = ""
    @ViewState private var pendingDeleteTrailId: String? = nil
    @ViewState private var hostWindowId: ObjectIdentifier? = nil

    @MainActor
    init(
        appState: AppState,
        store: VisualTrailsStore? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.appState = appState
        self._selectionState = ObservedObject(wrappedValue: appState.selectionState)
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._trailsStore = ObservedObject(wrappedValue: store ?? VisualTrailsStore.store(for: appState))
        self.onClose = onClose
    }

    private var activeTrail: VisualTrailRecord? {
        trailsStore.activeTrail
    }

    private func dismissDrawer() {
        if let onClose {
            onClose()
        } else {
            appState.sheetRouter.showVisualTrailsDrawer = false
        }
    }

    var body: some View {
        let drawerShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let isDark = (colorScheme == .dark)

        VStack(alignment: .leading, spacing: 12) {
            headerBar
            if showNewTrailForm {
                newTrailInlineForm
            }
            recordActionStrip
            TroveGlassDivider()
            trailTreeContent
        }
        .padding(8)
        .frame(minWidth: 320, idealWidth: 360, maxWidth: 420)
        .scrollContentBackground(.hidden)
        .background {
            // High-legibility adaptive frosted/opaque drawer surface (fixes [V-P0-05] zero-backdrop text bleed!)
            if reduceTransparency {
                drawerShape.fill(Color(nsColor: .windowBackgroundColor))
            } else {
                ZStack {
                    drawerShape.fill(.thickMaterial)
                    drawerShape.fill(
                        Color(nsColor: .windowBackgroundColor)
                            .opacity(isDark ? 0.78 : 0.84)
                    )
                }
            }
        }
        .clipShape(drawerShape)
        .overlay(
            drawerShape
                .strokeBorder(
                    Color.primary.opacity(contrast == .increased ? 0.34 : (isDark ? 0.16 : 0.12)),
                    lineWidth: contrast == .increased ? 1.2 : 0.75
                )
                .allowsHitTesting(false)
        )
        .shadow(
            color: Color.black.opacity(isDark ? 0.45 : 0.16),
            radius: 18,
            x: 0,
            y: 8
        )
        .background(
            VisualTrailsWindowProbe { win in
                let nextId = win.map(ObjectIdentifier.init)
                if hostWindowId != nextId {
                    if let prev = hostWindowId {
                        MacroTerrainStateStore.shared.setVisualTrailsDrawerOpen(false, forWindow: prev)
                    }
                    hostWindowId = nextId
                    if let nextId {
                        MacroTerrainStateStore.shared.setVisualTrailsDrawerOpen(true, forWindow: nextId)
                    }
                }
            }
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
        )
        .task(id: "\(appState.libraryPath)|\(appState.libHandle?.rev ?? 0)") {
            stepFilterText = ""
            trailsStore.reload(for: appState, force: true)
        }
        .troveOnChange(of: trailsStore.activeTrailId) { _, _ in
            stepFilterText = ""
        }
        .onDisappear {
            if let wid = hostWindowId {
                MacroTerrainStateStore.shared.setVisualTrailsDrawerOpen(false, forWindow: wid)
            }
        }
        .confirmationDialog(
            TroveL10n.t("trails.delete.confirm_title", fallback: "删除当前视觉轨迹？"),
            isPresented: Binding(
                get: { pendingDeleteTrailId != nil },
                set: { if !$0 { pendingDeleteTrailId = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(TroveL10n.t("trails.delete.confirm_btn", fallback: "删除轨迹"), role: .destructive) {
                if let tid = pendingDeleteTrailId {
                    trailsStore.deleteTrail(id: tid, appState: appState)
                }
                pendingDeleteTrailId = nil
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                pendingDeleteTrailId = nil
            }
        } message: {
            Text(TroveL10n.t("trails.delete.confirm_msg", fallback: "仅删除轨迹记录与步骤批注，不会改动资源库中的原始素材。"))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(TroveL10n.t("trails.drawer.a11y", fallback: "视觉联想轨迹面板"))
        .troveOnKeyPress(.escape) {
            if editingStepId != nil {
                editingStepId = nil
                return .handled
            }
            if showNewTrailForm {
                showNewTrailForm = false
                newTrailNameDraft = ""
                return .handled
            }
            if !stepFilterText.isEmpty {
                stepFilterText = ""
                return .handled
            }
            dismissDrawer()
            return .handled
        }
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(trailsStore.trails) { trail in
                    Button {
                        trailsStore.activeTrailId = trail.id
                        trailsStore.branchParentStepId = trail.steps.last?.id
                    } label: {
                        HStack {
                            Text("\(trail.name) (\(trail.steps.count))")
                            if trail.id == activeTrail?.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                if !trailsStore.trails.isEmpty {
                    Divider()
                }
                Button {
                    newTrailNameDraft = ""
                    showNewTrailForm = true
                } label: {
                    Label(TroveL10n.t("trails.menu.new", fallback: "新建视觉轨迹…"), systemImage: "plus")
                }
                .disabled(!appState.isWritable)

                if let cur = activeTrail {
                    Button {
                        _ = trailsStore.openTrailAsAtlasBoard(trailId: cur.id, appState: appState)
                    } label: {
                        Label(TroveL10n.t("trails.menu.open_atlas", fallback: "展开为空间图集"), systemImage: "rectangle.3.group")
                    }
                    .disabled(!appState.isWritable || cur.steps.isEmpty)

                    Divider()

                    Button(role: .destructive) {
                        pendingDeleteTrailId = cur.id
                    } label: {
                        Label(TroveL10n.t("trails.menu.delete", fallback: "删除当前轨迹…"), systemImage: "trash")
                    }
                    .disabled(!appState.isWritable)
                }
            } label: {
                Label(
                    activeTrail?.name ?? TroveL10n.t("trails.title", fallback: "视觉轨迹"),
                    systemImage: "point.topleft.down.curvedto.point.bottomright.up"
                )
                .font(.headline)
                .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .help(TroveL10n.t("trails.menu.help", fallback: "切换、新建或将视觉轨迹展开为空间图集"))
            .accessibilityLabel(TroveL10n.t("trails.menu.a11y", fallback: "切换视觉轨迹"))

            Spacer(minLength: 4)

            // W11: Auto-Record Exploration Session toggle
            Button {
                trailsStore.isAutoRecording.toggle()
                if trailsStore.isAutoRecording {
                    appState.showToast(
                        TroveL10n.t("trails.toast.auto_record_on", fallback: "已开启自动录制探索轨迹（打开大图、检索与相似探索将自动记录）"),
                        severity: .info
                    )
                }
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(trailsStore.isAutoRecording ? Color.red : Color.secondary.opacity(0.45))
                        .frame(width: 6, height: 6)
                    Text(trailsStore.isAutoRecording
                        ? TroveL10n.t("trails.record.auto_on", fallback: "录制中")
                        : TroveL10n.t("trails.record.auto_off", fallback: "自动录制"))
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                }
                .foregroundStyle(trailsStore.isAutoRecording ? Color.red : Color.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    trailsStore.isAutoRecording ? Color.red.opacity(0.12) : TroveGlassTokens.recessedWellFill,
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .disabled(!appState.isWritable)
            .help(appState.isWritable
                ? TroveL10n.t("trails.record.auto_help", fallback: "开启后自动将查看大图、检索和相似探索记录为轨迹节点")
                : appState.readOnlyReasonMessage)
            .accessibilityLabel(TroveL10n.t("trails.record.auto_off", fallback: "自动录制"))

            if let cur = activeTrail, !cur.steps.isEmpty {
                let openAtlasTitle = TroveL10n.t("trails.menu.open_atlas", fallback: "展开为空间图集")
                Button {
                    _ = trailsStore.openTrailAsAtlasBoard(trailId: cur.id, appState: appState)
                } label: {
                    Label(openAtlasTitle, systemImage: "rectangle.3.group")
                        .labelStyle(.iconOnly)
                        .font(.caption.weight(.semibold))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!appState.isWritable)
                .accessibilityLabel(openAtlasTitle)
                .help(appState.isWritable ? openAtlasTitle : appState.readOnlyReasonMessage)
            }

            Button {
                newTrailNameDraft = ""
                showNewTrailForm.toggle()
            } label: {
                Image(systemName: "plus")
                    .font(.caption.weight(.semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!appState.isWritable)
            .help(appState.isWritable
                ? TroveL10n.t("trails.menu.new", fallback: "新建视觉轨迹")
                : appState.readOnlyReasonMessage)
            .accessibilityLabel(TroveL10n.t("trails.menu.new", fallback: "新建视觉轨迹"))

            if let onClose {
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("common.close", fallback: "关闭"))
                .accessibilityLabel(TroveL10n.t("trails.drawer.close_a11y", fallback: "关闭视觉轨迹面板"))
            }
        }
        .padding(.horizontal, 4)
    }

    // MARK: - Inline New Trail Form

    private var newTrailInlineForm: some View {
        HStack(spacing: 8) {
            TextField(
                TroveL10n.t("trails.new.placeholder", fallback: "输入轨迹主题（如：雨夜霓虹调研）"),
                text: $newTrailNameDraft
            )
            .textFieldStyle(.roundedBorder)
            .font(.caption)
            .onSubmit {
                commitNewTrail()
            }
            .onExitCommand {
                showNewTrailForm = false
                newTrailNameDraft = ""
            }
            .accessibilityLabel(TroveL10n.t("trails.new.a11y", fallback: "新视觉轨迹名称"))

            Button(TroveL10n.t("trails.new.create_btn", fallback: "创建")) {
                commitNewTrail()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!appState.isWritable)

            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                showNewTrailForm = false
                newTrailNameDraft = ""
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(8)
        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
    }

    private func commitNewTrail() {
        _ = trailsStore.createTrail(name: newTrailNameDraft, appState: appState)
        newTrailNameDraft = ""
        showNewTrailForm = false
    }

    // MARK: - Record Current Asset / Query Strip

    private var recordActionStrip: some View {
        let primaryIdx = selectionState.primarySelectedIndex ?? selectionState.selectedItemIndices.first
        let hasSelectedAsset = (primaryIdx != nil)
        let hasQuery = VisualTrailStep.buildQueryAnchorURI(from: appState) != nil

        return VStack(alignment: .leading, spacing: 8) {
            TextField(
                TroveL10n.t("trails.note.placeholder", fallback: "记录联想理由（可选）…"),
                text: $stepNoteDraft
            )
            .textFieldStyle(.roundedBorder)
            .font(.caption)
            .onExitCommand {
                dismissDrawer()
            }
            .accessibilityLabel(TroveL10n.t("trails.note.a11y", fallback: "步骤联想备注"))

            HStack(spacing: 8) {
                Button {
                    recordSelectedAsset()
                } label: {
                    Label(TroveL10n.t("trails.record.asset", fallback: "记录当前素材"), systemImage: "pin.fill")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!appState.isWritable || !hasSelectedAsset)
                .help(appState.isWritable
                    ? TroveL10n.t("trails.record.asset_help", fallback: "将当前选中的素材追加到活跃轨迹分支")
                    : appState.readOnlyReasonMessage)

                Button {
                    recordCurrentQuery()
                } label: {
                    Label(TroveL10n.t("trails.record.query", fallback: "记录当前检索"), systemImage: "magnifyingglass")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!appState.isWritable || !hasQuery)
                .help(appState.isWritable
                    ? TroveL10n.t("trails.record.query_help", fallback: "将当前搜索条件作为联想节点存入轨迹")
                    : appState.readOnlyReasonMessage)
            }

            if let branchParentId = trailsStore.branchParentStepId,
               let parentStep = activeTrail?.steps.first(where: { $0.id == branchParentId })
            {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                    Text(
                        TroveL10n.f(
                            "trails.branch.active_parent",
                            fallback: "下一节点将挂载在 #%lld 之后",
                            parentStep.sortOrder + 1
                        )
                    )
                    .font(.caption2)
                    .foregroundStyle(TroveGlassTokens.secondaryText(for: contrast))
                    Spacer()
                    Button(TroveL10n.t("trails.branch.reset_root", fallback: "从根新建分支")) {
                        trailsStore.branchParentStepId = nil
                    }
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    // MARK: - Inline Step Filter Bar (Concentric 8pt Radius, >=24pt Clear Target, LIFO Esc)

    private var stepFilterBar: some View {
        let secondaryInk = TroveGlassTokens.secondaryText(for: contrast)
        let fieldShape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
        let clearTitle = TroveL10n.t("trails.filter.clear", fallback: "清除筛选")

        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(secondaryInk)
                .accessibilityHidden(true)

            TextField(
                TroveL10n.t("trails.filter.placeholder", fallback: "筛选步骤或批注…"),
                text: $stepFilterText
            )
            .textFieldStyle(.plain)
            .font(.caption)
            .onExitCommand {
                if !stepFilterText.isEmpty {
                    stepFilterText = ""
                } else {
                    dismissDrawer()
                }
            }
            .accessibilityLabel(TroveL10n.t("trails.filter.a11y", fallback: "筛选轨迹步骤"))

            if !stepFilterText.isEmpty {
                Button {
                    stepFilterText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(secondaryInk)
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(clearTitle)
                .accessibilityLabel(clearTitle)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .frame(minHeight: 28)
        .background(TroveGlassTokens.inputWellFill, in: fieldShape)
        .overlay(
            fieldShape
                .strokeBorder(TroveGlassTokens.hairlineDivider, lineWidth: 0.75)
                .allowsHitTesting(false)
        )
    }

    // MARK: - Branching Tree List (Explicit 6/6 States: populated, empty, filtered_empty, loading, error, readonly)

    @ViewBuilder
    private var trailTreeContent: some View {
        let secondaryInk = TroveGlassTokens.secondaryText(for: contrast)
        let trimmedFilter = stepFilterText.trimmingCharacters(in: .whitespacesAndNewlines)

        if trailsStore.isLoading && (activeTrail?.steps.isEmpty ?? true) {
            VStack(alignment: .center, spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(TroveL10n.t("trails.loading.title", fallback: "正在载入视觉轨迹…"))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                Text(TroveL10n.t("trails.loading.desc", fallback: "正在读取资源库中的轨迹与步骤记录"))
                    .font(.caption)
                    .foregroundStyle(secondaryInk)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
            .padding(.horizontal, 12)
            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
            .accessibilityElement(children: .combine)
        } else if let errorMsg = trailsStore.lastError, !trailsStore.isLoading, (activeTrail?.steps.isEmpty ?? true) {
            trailsErrorCard(message: errorMsg, allowDismiss: false)
        } else if let trail = activeTrail, !trail.steps.isEmpty {
            let allRows = VisualTrailsStore.flattenedTreeRows(for: trail)
            let filteredRows = trimmedFilter.isEmpty
                ? allRows
                : allRows.filter { matchesStepFilter($0.step, query: trimmedFilter) }

            VStack(alignment: .leading, spacing: 8) {
                if trailsStore.isLoading {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 14, height: 14)
                        Text(TroveL10n.t("trails.loading.title", fallback: "正在载入视觉轨迹…"))
                            .font(.caption)
                            .foregroundStyle(secondaryInk)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                } else if let errorMsg = trailsStore.lastError {
                    trailsErrorCard(message: errorMsg, allowDismiss: true)
                }

                stepFilterBar

                if filteredRows.isEmpty && !trimmedFilter.isEmpty {
                    VStack(alignment: .center, spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.title3)
                            .foregroundStyle(secondaryInk)
                            .accessibilityHidden(true)
                        Text(TroveL10n.t("trails.filtered_empty.title", fallback: "没有匹配的轨迹步骤"))
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                        Text(
                            TroveL10n.f(
                                "trails.filtered_empty.desc",
                                fallback: "当前轨迹中没有包含「%@」的步骤或批注。",
                                trimmedFilter
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(secondaryInk)
                        .multilineTextAlignment(.center)
                        Button(TroveL10n.t("trails.filter.clear", fallback: "清除筛选")) {
                            stepFilterText = ""
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(minHeight: 24)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                    .padding(.horizontal, 12)
                    .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(filteredRows) { row in
                                trailStepRow(row: row, trail: trail)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(minHeight: 160, maxHeight: 420)
                }
            }
        } else {
            VStack(alignment: .center, spacing: 8) {
                Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                    .font(.title3)
                    .foregroundStyle(secondaryInk)
                    .accessibilityHidden(true)
                Text(TroveL10n.t("trails.empty.title", fallback: "尚未记录探索轨迹"))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                Text(TroveL10n.t("trails.empty.desc", fallback: "选中素材或输入检索词后点按上方按钮，保存可分叉的视觉研究脉络。"))
                    .font(.caption)
                    .foregroundStyle(secondaryInk)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        }
    }

    private func trailsErrorCard(message: String, allowDismiss: Bool) -> some View {
        let secondaryInk = TroveGlassTokens.secondaryText(for: contrast)
        let title = TroveL10n.t("trails.error.title", fallback: "视觉轨迹同步失败")

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if allowDismiss {
                    Button {
                        trailsStore.lastError = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(secondaryInk)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("common.close", fallback: "关闭"))
                    .accessibilityLabel(TroveL10n.t("common.close", fallback: "关闭"))
                }
            }

            if !message.isEmpty {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(secondaryInk)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button(TroveL10n.t("canvas.error.retry", fallback: "重试")) {
                    trailsStore.reload(for: appState, force: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(minHeight: 24)
                .help(TroveL10n.t("trails.error.retry_help", fallback: "重新载入当前资源库的视觉轨迹"))
                Spacer(minLength: 0)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius, tint: Color.orange.opacity(0.08))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private func matchesStepFilter(_ step: VisualTrailStep, query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        let isHiddenVault = step.assetId.map { appState.isItemHiddenInLockedVault(itemId: $0) } ?? false
        if isHiddenVault {
            return false
        }
        if resolvedStepTitle(step: step, isHiddenVault: false).lowercased().contains(q) {
            return true
        }
        if step.note.lowercased().contains(q) {
            return true
        }
        if let qAnchor = step.queryTextFromAnchor?.lowercased(), qAnchor.contains(q) {
            return true
        }
        return false
    }

    private func trailStepRow(row: VisualTrailTreeRow, trail: VisualTrailRecord) -> some View {
        let step = row.step
        let isHiddenVault = step.assetId.map { appState.isItemHiddenInLockedVault(itemId: $0) } ?? false
        let isBranchAnchor = (trailsStore.branchParentStepId == step.id)
        let indent = CGFloat(min(4, row.depth)) * 16.0
        let stepTitle = resolvedStepTitle(step: step, isHiddenVault: isHiddenVault)
        let thumbInfo = resolvedThumbVisual(step: step, isHiddenVault: isHiddenVault)

        return HStack(alignment: .top, spacing: 8) {
            if indent > 0 {
                Rectangle()
                    .fill(Color.accentColor.opacity(0.32))
                    .frame(width: 2)
                    .padding(.leading, max(0, indent - 8))
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Button {
                        jumpToStep(step, isHiddenVault: isHiddenVault)
                    } label: {
                        HStack(spacing: 8) {
                            VisualTrailThumbView(
                                thumbPath: thumbInfo.path,
                                swatchHexes: thumbInfo.swatchHexes,
                                fallbackSymbol: thumbInfo.fallbackSymbol,
                                isQuery: step.isQueryStep,
                                isLockedVault: isHiddenVault
                            )

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    if row.isBranchRoot {
                                        Image(systemName: "arrow.triangle.branch")
                                            .font(.caption2)
                                            .foregroundStyle(Color.purple)
                                    }
                                    Text(stepTitle)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                if !step.note.isEmpty && !isHiddenVault {
                                    Text(step.note)
                                        .font(.caption2)
                                        .foregroundStyle(TroveGlassTokens.secondaryText(for: contrast))
                                        .lineLimit(2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(isHiddenVault)
                    .help(isHiddenVault
                        ? TroveL10n.t("trails.vault_locked_help", fallback: "该素材位于已锁定的私密空间")
                        : TroveL10n.t("trails.step.jump_help", fallback: "跳转至该轨迹节点"))

                    HStack(spacing: 4) {
                        Button {
                            trailsStore.branchParentStepId = step.id
                        } label: {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(isBranchAnchor ? Color.accentColor : TroveGlassTokens.secondaryText(for: contrast))
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("trails.step.branch_help", fallback: "从此节点分叉记录后续步骤"))
                        .accessibilityLabel(TroveL10n.t("trails.step.branch_a11y", fallback: "从此节点分叉"))

                        Button {
                            editingStepId = (editingStepId == step.id) ? nil : step.id
                            editingNoteDraft = step.note
                        } label: {
                            Image(systemName: "pencil")
                                .font(.caption2)
                                .foregroundStyle(TroveGlassTokens.secondaryText(for: contrast))
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!appState.isWritable || isHiddenVault)
                        .help(TroveL10n.t("trails.step.edit_note_help", fallback: "编辑步骤批注"))
                        .accessibilityLabel(TroveL10n.t("trails.step.edit_note_help", fallback: "编辑步骤批注"))

                        Button(role: .destructive) {
                            trailsStore.deleteStep(trailId: trail.id, stepId: step.id, appState: appState)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                                .foregroundStyle(TroveGlassTokens.secondaryText(for: contrast))
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!appState.isWritable)
                        .help(TroveL10n.t("trails.step.delete_help", fallback: "移除此步骤"))
                        .accessibilityLabel(TroveL10n.t("trails.step.delete_help", fallback: "移除此步骤"))
                    }
                }

                if editingStepId == step.id {
                    HStack(spacing: 8) {
                        TextField(
                            TroveL10n.t("trails.note.placeholder", fallback: "记录联想理由（可选）…"),
                            text: $editingNoteDraft
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.caption2)
                        .onSubmit {
                            trailsStore.updateStepNote(trailId: trail.id, stepId: step.id, note: editingNoteDraft, appState: appState)
                            editingStepId = nil
                        }
                        .onExitCommand {
                            editingStepId = nil
                        }
                        Button(TroveL10n.t("common.save", fallback: "保存")) {
                            trailsStore.updateStepNote(trailId: trail.id, stepId: step.id, note: editingNoteDraft, appState: appState)
                            editingStepId = nil
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }
            .padding(8)
            .background(
                isBranchAnchor ? Color.accentColor.opacity(0.11) : TroveGlassTokens.recessedWellFill,
                in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                    .strokeBorder(
                        isBranchAnchor
                            ? Color.accentColor.opacity(contrast == .increased ? 0.85 : 0.45)
                            : Color.clear,
                        lineWidth: isBranchAnchor ? 1.0 : 0.0
                    )
            )
        }
    }

    // MARK: - Helpers

    private func recordSelectedAsset() {
        guard let idx = selectionState.primarySelectedIndex ?? selectionState.selectedItemIndices.first,
              let iid = appState.libHandle?.itemId(itemIdx: idx),
              !iid.isEmpty
        else { return }
        _ = trailsStore.addStep(assetId: iid, note: stepNoteDraft, appState: appState)
        stepNoteDraft = ""
    }

    private func recordCurrentQuery() {
        guard let uri = VisualTrailStep.buildQueryAnchorURI(from: appState) else { return }
        _ = trailsStore.addStep(
            assetId: nil,
            anchorUri: uri,
            note: stepNoteDraft,
            appState: appState
        )
        stepNoteDraft = ""
    }

    private func resolvedStepTitle(step: VisualTrailStep, isHiddenVault: Bool) -> String {
        if isHiddenVault {
            return TroveL10n.t("inspector.v095.lineage.vault_hidden", fallback: "私密空间关联项（已锁定）")
        }
        if let aid = step.assetId, !aid.isEmpty {
            if let idx = appState.itemIndex(forItemId: aid),
               let brief = appState.libHandle?.itemBrief(itemIdx: idx),
               !brief.name.isEmpty
            {
                return brief.name
            }
            return aid
        }
        if let q = step.queryTextFromAnchor, !q.isEmpty {
            return q
        }
        return step.anchorUri.isEmpty ? "#\(step.sortOrder + 1)" : step.anchorUri
    }

    private func resolvedThumbVisual(step: VisualTrailStep, isHiddenVault: Bool) -> (path: String?, swatchHexes: [String], fallbackSymbol: String) {
        guard !isHiddenVault,
              let aid = step.assetId,
              !aid.isEmpty,
              let idx = appState.itemIndex(forItemId: aid),
              let lib = appState.libHandle
        else { return (nil, [], "photo") }
        let path = AICoreMLSupport.preferredLocalAssetPath(
            primary: lib.thumbPath(itemIdx: idx),
            fallback: lib.originalPath(itemIdx: idx),
            skipDataless: true
        )
        var swatchHexes: [String] = []
        var symbol = "photo"
        if let brief = lib.itemBrief(itemIdx: idx), !brief.ext.isEmpty {
            symbol = TroveFormat.sfSymbol(forExt: brief.ext)
        }
        if path == nil, let detail = lib.itemDetailDict(itemIdx: idx) {
            if let payload = TroveLibraryHandle.parsePayload(from: detail) {
                swatchHexes = payload.swatchHexColors
                if let typed = payload.typedKind {
                    switch typed {
                    case .palette, .gradient: symbol = "paintpalette.fill"
                    case .promptTemplate: symbol = "sparkles"
                    case .markdownNote: symbol = "doc.text.fill"
                    case .codeSnippet: symbol = "chevron.left.forwardslash.chevron.right"
                    case .easingCurve: symbol = "waveform.path.ecg"
                    default: break
                    }
                }
            }
        }
        return (path, swatchHexes, symbol)
    }

    private func jumpToStep(_ step: VisualTrailStep, isHiddenVault: Bool) {
        guard !isHiddenVault else { return }
        if let aid = step.assetId, !aid.isEmpty, let idx = appState.itemIndex(forItemId: aid) {
            appState.setSelection([idx], primary: idx)
            appState.openLightbox(itemIdx: idx)
            return
        }
        if step.isQueryStep {
            trailsStore.replayQueryStep(step, on: appState)
        }
    }
}

private struct VisualTrailsWindowProbe: NSViewRepresentable {
    let onWindowChange: (NSWindow?) -> Void

    @MainActor
    final class Coordinator {
        var onWindowChange: ((NSWindow?) -> Void)?
        private var lastReportedWindowId: ObjectIdentifier?

        func report(window: NSWindow?) {
            let nextId = window.map(ObjectIdentifier.init)
            guard nextId != lastReportedWindowId else { return }
            lastReportedWindowId = nextId
            DispatchQueue.main.async { [weak self, weak window] in
                self?.onWindowChange?(window)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        let c = Coordinator()
        c.onWindowChange = onWindowChange
        return c
    }

    func makeNSView(context: Context) -> TroveSafeWindowObserverView {
        let v = TroveSafeWindowObserverView(frame: .zero)
        let coordinator = context.coordinator
        coordinator.onWindowChange = onWindowChange
        v.onWindowChanged = { [weak coordinator] win in
            coordinator?.report(window: win)
        }
        return v
    }

    func updateNSView(_ nsView: TroveSafeWindowObserverView, context: Context) {
        context.coordinator.onWindowChange = onWindowChange
        context.coordinator.report(window: nsView.liveWindow)
    }

    static func dismantleNSView(_ nsView: TroveSafeWindowObserverView, coordinator: Coordinator) {
        nsView.teardownObserver()
        coordinator.onWindowChange = nil
    }
}

private struct VisualTrailThumbView: View {
    let thumbPath: String?
    var swatchHexes: [String] = []
    var fallbackSymbol: String = "photo"
    let isQuery: Bool
    let isLockedVault: Bool
    @ViewState private var image: NSImage? = nil

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.primary.opacity(0.06))
            if isLockedVault {
                Image(systemName: "lock.shield.fill")
                    .font(.caption)
                    .foregroundStyle(TroveGlassTokens.secondaryText)
            } else if isQuery {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
            } else if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else if !swatchHexes.isEmpty {
                HStack(spacing: 0) {
                    ForEach(Array(swatchHexes.prefix(5).enumerated()), id: \.offset) { _, hex in
                        (TroveFormat.colorFromName(hex) ?? TroveGlassTokens.secondaryText)
                    }
                }
            } else {
                Image(systemName: fallbackSymbol)
                    .font(.caption)
                    .foregroundStyle(TroveGlassTokens.secondaryText)
            }
        }
        .frame(width: 28, height: 28)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
        .task(id: "\(thumbPath ?? "")|\(isLockedVault)") {
            guard !isLockedVault, !isQuery, let path = thumbPath, !path.isEmpty else {
                image = nil
                return
            }
            let decoded: NSImage? = await Task.detached(priority: .utility) {
                guard let cg = AICoreMLSupport.loadCGImage(path: path, maxSide: 64) else { return nil }
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }.value
            if !Task.isCancelled {
                image = decoded
            }
        }
    }
}
